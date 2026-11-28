# frozen_string_literal: true

require "open3"
require "optparse"
require_relative "event_log"
require_relative "homebrew_checkout"

module BrewCooldown
  # Answers whether the scheduler should keep or update Homebrew. System Ruby
  # runs it before any unqualified Homebrew code can run.
  class RuntimeDecision
    REPOSITORY = "/opt/homebrew"
    UPSTREAM = "https://github.com/Homebrew/brew"

    def self.run(arguments, reader: new, output: $stdout, log: EventLog.new)
      verify = false
      parser = OptionParser.new do |options|
        options.banner = "Usage: brew-cooldown runtime-decision [--verify]"
        options.on("--verify", "Verify the resulting checkout before upgrade") { verify = true }
        options.on("-h", "--help", "Show command options") do
          output.puts(options)
          return 0
        end
      end
      parser.parse!(arguments)
      raise ArgumentError, "Unexpected arguments: #{arguments.join(" ")}" unless arguments.empty?

      decision = reader.call(verify: verify, log: log)
      log.call(operation: "runtime_decision", status: decision)
      output.puts(decision)
      0
    rescue StandardError => e
      log.call(operation: "runtime_decision", status: "error", error: e.message,
               error_class: e.class.name, backtrace: e.backtrace)
      1
    end

    def initialize(repository: REPOSITORY, qualified: VALIDATED_HOMEBREW_COMMIT, upstream: UPSTREAM,
                   compare: method(:upstream_ancestor?))
      @checkout = HomebrewCheckout.new(repository, read_only: true)
      @qualified = qualified
      @upstream = upstream
      @compare = compare
    end

    def call(verify:, log:)
      @checkout.check_clean!(include_untracked: true)
      current = @checkout.head
      if verify
        return "keep" if current == @qualified

        refuse(current, "Inspect the resulting checkout before retrying")
      end

      tag, latest = latest_release
      log.call(operation: "runtime_decision", phase: "assessed", current: current, qualified: @qualified,
               latest_release: tag, latest_commit: latest)
      return "keep" if current == @qualified && latest != @qualified

      refuse(current, "Official Homebrew release #{tag} awaits qualification") if latest != @qualified

      return "update" if current == @qualified || ancestor?(current)

      refuse(current, "The checkout is ahead of or unrelated to the qualified commit")
    end

    private

    def latest_release
      # Local tags and URL rewrites cannot decide what upstream has published.
      env = HomebrewCheckout.clean_git_environment.merge(
        "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL, "GIT_TERMINAL_PROMPT" => "0"
      )
      refs, _, status = Open3.capture3(env, "git", "ls-remote", "--tags", "--sort=-version:refname", @upstream,
                                       chdir: "/")
      raise Executor::Refused, "Official Homebrew release refs unavailable" unless status.success?

      entries = refs.lines.map { |line| line.chomp.split("\t", 2) }
      commit, ref = entries.find { |_, name| name&.delete_prefix("refs/tags/")&.match?(HomebrewCheckout::RELEASE_TAG) }
      raise Executor::Refused, "No official Homebrew release tag found" unless ref

      peeled, = entries.find { |_, name| name == "#{ref}^{}" }
      [ref.delete_prefix("refs/tags/"), peeled || commit]
    end

    def ancestor?(current)
      _, _, present = @checkout.read(["cat-file", "-e", "#{@qualified}^{commit}"])
      return @compare.call(current, @qualified) unless present.success?

      _, _, relation = @checkout.read(["merge-base", "--is-ancestor", current, @qualified])
      return true if relation.success?
      raise Executor::Refused, "Homebrew checkout ancestry unavailable" unless relation.exitstatus == 1

      shallow, _, status = @checkout.read(%w[rev-parse --is-shallow-repository])
      raise Executor::Refused, "Homebrew checkout ancestry unavailable" unless status.success?

      shallow.strip == "true" && @compare.call(current, @qualified)
    end

    # An older checkout may not hold the qualified object yet. The same
    # upstream comparison used to propose qualification avoids a local fetch.
    def upstream_ancestor?(current, qualified)
      environment = {}
      if ENV["GH_TOKEN"].to_s.empty? && ENV["GITHUB_TOKEN"].to_s.empty? && ENV["HOMEBREW_GITHUB_API_TOKEN"]
        environment["GH_TOKEN"] = ENV["HOMEBREW_GITHUB_API_TOKEN"]
      end
      path = "repos/Homebrew/brew/compare/#{current}...#{qualified}"
      relation, _, status = Open3.capture3(environment, "gh", "api", "--hostname", "github.com", path,
                                           "--jq", ".status")
      raise Executor::Refused, "Official Homebrew ancestry unavailable" unless status.success?

      relation.strip == "ahead"
    end

    def refuse(current, reason)
      raise Executor::Refused, "#{@checkout.unqualified_checkout(current, @qualified, repair: false)}. #{reason}"
    end
  end
end

exit BrewCooldown::RuntimeDecision.run(ARGV) if $PROGRAM_NAME == __FILE__
