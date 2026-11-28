# frozen_string_literal: true

require "json"
require "open3"
require "tmpdir"
require_relative "../../lib/brew_cooldown/runtime_decision"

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

def expect_ancestry_error(checkout, upstream, qualified, environment, status, expected:,
                          headers: [], body: "", diagnostic: "unexpected EOF", private_values: [])
  response = ["HTTP/2.0 #{status}", *headers, "", ""].join("\r\n")
  settings = environment.merge("FIXTURE_HEADERS" => response, "FIXTURE_BODY" => body,
                               "FIXTURE_DIAGNOSTIC" => diagnostic)
  failure = decide(checkout, upstream, qualified, environment: settings)
  error = "Official Homebrew ancestry unavailable: #{expected.fetch("error")}"
  stderr = expect_refusal(error, failure)
  raise "Upstream response data leaked to stderr" if private_values.any? { |value| stderr.include?(value) }

  event = JSON.parse(stderr.lines.last)
  expected_event = expected.merge("error" => error)
  return if event.values_at(*expected_event.keys) == expected_event.values

  raise "Unexpected GitHub failure event: #{event.inspect}"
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

  result = decide(checkout, upstream, qualified)
  expect_decision("update", result)
  evidence = result.fetch(1).lines.map { |line| JSON.parse(line) }.find { |event| event["phase"] == "assessed" }
  unless evidence && evidence.values_at("latest_release", "latest_commit") == ["7.0.9", qualified]
    raise "Decision omitted the official release tag and peeled commit: #{evidence.inspect}"
  end

  git(checkout, "checkout", "--quiet", "--detach", ancestor)
  expect_decision("update", decide(checkout, upstream, qualified))
  expect_refusal("Inspect the resulting checkout", decide(checkout, upstream, qualified, arguments: ["--verify"]))
  git(checkout, "checkout", "--quiet", "--detach", qualified)
  unavailable = File.join(root, "unavailable-upstream")
  expect_decision("keep", decide(checkout, unavailable, qualified, arguments: ["--verify"]))
  diagnostic = expect_refusal("release refs unavailable", decide(checkout, unavailable, qualified))
  raise "Missing upstream was marked retryable" unless JSON.parse(diagnostic).fetch("retryable") == false

  # A checkout cloned before qualification can rely on upstream ancestry
  # without fetching the missing qualified object into its repository.
  expect_decision("update", decide(older, upstream, qualified, upstream_comparison: true))
  _, status = Open3.capture2e("git", "-C", older, "cat-file", "-e", qualified)
  raise "Decision fetched the qualified object" if status.success?

  # gh emits the HTTP envelope only when the real caller asks for headers.
  gh = File.join(root, "gh")
  File.write(gh, <<~'SH')
    #!/bin/sh
    set -eu
    test "${NO_COLOR:-}" = 1
    test -z "${CLICOLOR_FORCE:-}${GH_FORCE_TTY:-}"
    for argument do
      if [ "$argument" = "--include" ]; then
        printf '%s' "$FIXTURE_HEADERS"
        break
      fi
    done
    printf '%s' "$FIXTURE_BODY"
    printf '%s\n' "$FIXTURE_DIAGNOSTIC" >&2
    exit 1
  SH
  File.chmod(0o755, gh)
  styled_environment = { "PATH" => "#{root}:#{ENV.fetch("PATH")}", "GH_FORCE_TTY" => "80", "CLICOLOR_FORCE" => "1" }
  # Interrupted bodies must keep their retry signal even after HTTP headers.
  ["200 OK", "403 Forbidden"].each do |status|
    expect_ancestry_error(older, upstream, qualified, styled_environment, status,
                          expected: { "error" => "connection failed", "retryable" => true })
  end
  expect_ancestry_error(older, upstream, qualified, styled_environment, "403 Forbidden",
                        headers: ["Retry-After: 45"],
                        expected: { "error" => "HTTP 403", "retryable" => true, "retry_after_seconds" => 45 })
  # An opaque header byte must not hide the exhausted-quota headers.
  private_header = "private-header-sentinel"
  private_body = "private-body-sentinel"
  private_diagnostic = "private-diagnostic-sentinel"
  expect_ancestry_error(older, upstream, qualified, styled_environment, "403 Forbidden",
                        headers: ["X-Opaque: \xFF #{private_header}".b,
                                  "X-RateLimit-Remaining: 0", "X-RateLimit-Reset: 1800000000"],
                        body: JSON.generate(message: private_body), diagnostic: "gh: #{private_diagnostic} (HTTP 403)",
                        private_values: [private_header, private_body, private_diagnostic],
                        expected: { "error" => "HTTP 403", "retryable" => true, "retry_at" => 1_800_000_000 })
  expect_ancestry_error(older, upstream, qualified, styled_environment, "403 Forbidden",
                        headers: ["X-RateLimit-Remaining: 42"], body: '{"message":"permission denied"}',
                        diagnostic: "gh: private detail (HTTP 403)",
                        expected: { "error" => "HTTP 403", "retryable" => false, "retry_at" => nil })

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

  # A clean rebase pause is still a pending operation.
  _, status = Open3.capture2e("git", "-C", checkout, "rebase", "--exec", "false", ancestor)
  paused = File.directory?(File.join(checkout, ".git", "rebase-merge"))
  raise "Fixture did not pause a rebase" if status.success? || !paused
  raise "Fixture was not clean during rebase" unless git(checkout, "status", "--porcelain").empty?

  expect_refusal("unfinished Git operation", decide(checkout, upstream, qualified, arguments: ["--verify"]))
  git(checkout, "rebase", "--abort")

  # Worktree verification needs the real executable bit, even when the local
  # Git configuration ignores mode changes.
  brew = File.join(checkout, "brew.sh")
  git(checkout, "config", "core.fileMode", "false")
  File.chmod(0o755, brew)
  expect_refusal("local changes", decide(checkout, upstream, qualified, arguments: ["--verify"]))
  File.chmod(0o644, brew)

  # A clean filter runs during ordinary status on a modified tracked file.
  attributes = File.join(checkout, ".git/info/attributes")
  marker = File.join(checkout, ".git/runtime-test-clean-ran")
  File.write(attributes, "brew.sh filter=runtime-test\n")
  git(checkout, "config", "filter.runtime-test.clean", "touch .git/runtime-test-clean-ran && cat")
  File.write(brew, "changed\n")
  expect_refusal("local changes", decide(checkout, upstream, qualified, arguments: ["--verify"]))
  raise "Decision invoked a clean filter" if File.exist?(marker)

  git(checkout, "status", "--porcelain")
  raise "Fixture did not exercise a clean filter" unless File.exist?(marker)

  File.unlink(attributes)
  git(checkout, "restore", "brew.sh")

  # Status can enter a submodule with its own executable filter settings.
  git(checkout, "update-index", "--add", "--cacheinfo", "160000,#{qualified},local-submodule")
  expect_refusal("containing submodules", decide(checkout, upstream, qualified, arguments: ["--verify"]))
  git(checkout, "update-index", "--force-remove", "local-submodule")

  # Git refreshes the backing index's mtime even without optional locks.
  git(checkout, "update-index", "--split-index")
  shared_index = Dir.glob(File.join(checkout, ".git", "sharedindex.*")).fetch(0)
  old = Time.utc(2020, 1, 1)
  File.utime(old, old, shared_index)
  expect_refusal("split index", decide(checkout, upstream, qualified, arguments: ["--verify"]))
  raise "Decision touched the shared index" unless File.mtime(shared_index) == old
end

# Scheduler retry hints expose the failure class without logging proxy or
# credential details from the child process.
error_class = BrewCooldown::RuntimeDecision::UpstreamError
transient = error_class.new("lookup", "sensitive detail: The requested URL returned error: 503")
terminal = error_class.new("lookup", "sensitive detail: gh failed (HTTP 401)")
raise "Transient upstream failure was not retryable" unless transient.retryable
raise "Upstream failure logged raw diagnostics" unless transient.message == "lookup: HTTP 503"
raise "Terminal upstream failure was marked retryable" if terminal.retryable

launcher = File.expand_path("../../bin/brew-cooldown", __dir__)
help, status = Open3.capture2e({ "HOMEBREW_BREW_FILE" => "/dev/null" }, launcher, "runtime-decision", "--help")
raise "Launcher entered Homebrew before deciding: #{help}" unless
  status.success? && help.start_with?("Usage: brew-cooldown runtime-decision")

# OptionParser's implicit version handler can bypass the JSON refusal.
output, diagnostic, status = Open3.capture3(launcher, "runtime-decision", "--version")
unless status.exitstatus == 1 && output.empty? && JSON.parse(diagnostic).fetch("error").include?("--version")
  raise "Unsupported option did not follow the refusal contract: #{output.inspect} #{diagnostic}"
end

puts "PASS: runtime decisions and verification read the intended checkout without updating it"
