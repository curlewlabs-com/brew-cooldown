# frozen_string_literal: true

require "open3"
require "tmpdir"

def git(directory, *arguments)
  output, status = Open3.capture2e("git", "-C", directory, "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false",
                                   "-c", "core.hooksPath=/dev/null", "-c", "user.name=test",
                                   "-c", "user.email=test@example.invalid", *arguments)
  raise "git #{arguments.join(" ")} failed: #{output}" unless status.success?

  output.strip
end

def release(repository, tag)
  git(repository, "commit", "--quiet", "--allow-empty", "-m", tag)
  git(repository, "tag", "-a", tag, "-m", tag)
  git(repository, "rev-parse", "HEAD")
end

def decide(checkout, upstream, qualified, arguments: [], environment: {}, upstream_comparison: false)
  library = File.expand_path("../../lib/brew_cooldown/runtime_decision.rb", __dir__)
  script = <<~RUBY
    checkout, upstream, qualified, compare = ARGV.shift(4)
    options = { repository: checkout, upstream: upstream, qualified: qualified }
    if compare == "true"
      options[:compare] = lambda do |base, head|
        system("git", "-C", upstream, "merge-base", "--is-ancestor", base, head)
      end
    end
    exit BrewCooldown::RuntimeDecision.run(ARGV, reader: BrewCooldown::RuntimeDecision.new(**options))
  RUBY
  Open3.capture3(environment, "/usr/bin/ruby", "-r", library, "-e", script, "--",
                 checkout, upstream, qualified, upstream_comparison.to_s, *arguments)
end

def expect_decision(expected, result)
  output, diagnostic, status = result
  raise "Expected #{expected}, got #{output.inspect}: #{diagnostic}" unless status.success? && output == "#{expected}\n"
end

def expect_refusal(reason, result)
  output, diagnostic, status = result
  raise "Expected refusal for #{reason}: #{output.inspect} #{diagnostic}" unless
    status.exitstatus == 1 && output.empty? && diagnostic.include?(reason)

  diagnostic
end

Dir.mktmpdir("cooldown-runtime-decision-") do |root|
  upstream = File.join(root, "upstream")
  checkout = File.join(root, "homebrew")
  git(root, "init", "--quiet", upstream)
  File.write(File.join(upstream, "brew.sh"), "release\n")
  git(upstream, "add", "brew.sh")
  ancestor = release(upstream, "7.0.8")
  older = File.join(root, "older")
  git(root, "clone", "--quiet", upstream, older)
  qualified = release(upstream, "7.0.9")
  git(root, "clone", "--quiet", upstream, checkout)

  expect_decision("update", decide(checkout, upstream, qualified))
  git(checkout, "checkout", "--quiet", "--detach", ancestor)
  expect_decision("update", decide(checkout, upstream, qualified))
  expect_refusal("Inspect the resulting checkout", decide(checkout, upstream, qualified, arguments: ["--verify"]))
  git(checkout, "checkout", "--quiet", "--detach", qualified)
  expect_decision("keep", decide(checkout, upstream, qualified, arguments: ["--verify"]))

  # A checkout cloned before qualification can rely on upstream ancestry
  # without fetching the missing qualified object into its repository.
  expect_decision("update", decide(older, upstream, qualified, upstream_comparison: true))
  _, status = Open3.capture2e("git", "-C", older, "cat-file", "-e", qualified)
  raise "Decision fetched the qualified object" if status.success?

  # A different clean repository cannot attest the runtime of a dirty one.
  alternate = File.join(root, "alternate")
  git(root, "clone", "--quiet", upstream, alternate)
  env = { "GIT_DIR" => File.join(alternate, ".git"), "GIT_WORK_TREE" => alternate }
  File.write(File.join(checkout, "brew.sh"), "edited\n")
  index = File.binread(File.join(checkout, ".git", "index"))
  expect_refusal("local changes", decide(checkout, upstream, qualified, environment: env))
  expect_refusal("local changes", decide(checkout, upstream, qualified, arguments: ["--verify"], environment: env))
  raise "Decision refreshed the runtime's Git index" unless index == File.binread(File.join(checkout, ".git", "index"))

  git(checkout, "restore", "brew.sh")
  notes = File.join(checkout, "local-notes")
  File.write(notes, "keep this\n")
  expect_refusal("untracked files", decide(checkout, upstream, qualified))
  raise "Decision changed untracked data" unless File.read(notes) == "keep this\n"

  File.unlink(notes)
  git(checkout, "commit", "--quiet", "--allow-empty", "-m", "between releases")
  diagnostic = expect_refusal("ahead of or unrelated", decide(checkout, upstream, qualified))
  raise "Refusal omitted the non-release diagnosis" unless diagnostic.include?("not a Homebrew release")
  raise "Refusal suggested a blind update" if diagnostic.include?("brew update --force")

  git(checkout, "checkout", "--quiet", "--orphan", "unrelated")
  git(checkout, "commit", "--quiet", "-m", "unrelated")
  expect_refusal("ahead of or unrelated", decide(checkout, upstream, qualified))

  # The upstream release appears after cloning. A higher local-only tag at
  # qualification must not turn that newer unqualified release into update.
  git(checkout, "checkout", "--quiet", "--detach", qualified)
  git(checkout, "tag", "9.0.0")
  release(upstream, "7.0.10")
  refs = git(checkout, "show-ref")
  expect_decision("keep", decide(checkout, upstream, qualified))
  raise "Decision fetched into the Homebrew checkout" unless git(checkout, "show-ref") == refs

  git(checkout, "checkout", "--quiet", "--detach", ancestor)
  expect_refusal("7.0.10 awaits qualification", decide(checkout, upstream, qualified))

  # Modified files hidden from Git status must not attest a clean checkout.
  git(checkout, "checkout", "--quiet", "--detach", qualified)
  %w[assume-unchanged skip-worktree].each do |flag|
    git(checkout, "update-index", "--#{flag}", "brew.sh")
    File.write(File.join(checkout, "brew.sh"), "hidden edit\n")
    expect_refusal(flag, decide(checkout, upstream, qualified, arguments: ["--verify"]))
    git(checkout, "update-index", "--no-#{flag}", "brew.sh")
    git(checkout, "restore", "brew.sh")
  end

  # A replacement ref could otherwise keep the qualified SHA and lie about
  # what it contains.
  git(checkout, "replace", qualified, ancestor)
  expect_refusal("replacement refs", decide(checkout, upstream, qualified, arguments: ["--verify"]))
  git(checkout, "replace", "-d", qualified)

  # Git refreshes the backing index's mtime even without optional locks.
  git(checkout, "update-index", "--split-index")
  shared_index = Dir.glob(File.join(checkout, ".git", "sharedindex.*")).fetch(0)
  old = Time.utc(2020, 1, 1)
  File.utime(old, old, shared_index)
  expect_refusal("split index", decide(checkout, upstream, qualified, arguments: ["--verify"]))
  raise "Decision touched the shared index" unless File.mtime(shared_index) == old
end

launcher = File.expand_path("../../bin/brew-cooldown", __dir__)
help, status = Open3.capture2e({ "HOMEBREW_BREW_FILE" => "/dev/null" }, launcher, "runtime-decision", "--help")
raise "Launcher entered Homebrew before deciding: #{help}" unless
  status.success? && help.start_with?("Usage: brew-cooldown runtime-decision")

puts "PASS: runtime decisions and verification read the intended checkout without updating it"
