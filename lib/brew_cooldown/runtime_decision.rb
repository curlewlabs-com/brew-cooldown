# frozen_string_literal: true

require "open3"
require "optparse"
require_relative "event_log"
require_relative "github_comparison_response"
require_relative "homebrew_checkout"

module BrewCooldown
  # Answers whether the scheduler should keep or update Homebrew. System Ruby
  # runs it before any unqualified Homebrew code can run.
  class RuntimeDecision
    REPOSITORY = "/opt/homebrew"
    UPSTREAM = "https://github.com/Homebrew/brew"

    class UpstreamError < Executor::Refused
      attr_reader :retryable, :retry_timing

      def initialize(operation, diagnostic, http: nil, retry_timing: {})
        @retry_timing = retry_timing
        # gh can fail while streaming the body after successful headers.
        http = nil unless http&.match?(/\A[45]\d\d\z/)
        http ||= diagnostic[/(?:\bHTTP\s+|returned error:\s+)([45]\d\d)\b/i, 1]
        if http
          cause = "HTTP #{http}"
          @retryable = !retry_timing.empty? || http == "429" || http.start_with?("5")
        elsif diagnostic.match?(/timed? out|timeout/i)
          cause = "connection timed out"
          @retryable = true
        elsif diagnostic.match?(/could not resolve|no such host|temporary failure in name resolution/i)
          cause = "name resolution failed"
          @retryable = true
        elsif diagnostic.match?(/failed to connect|connection (?:refused|reset)|unexpected EOF|TLS handshake/i)
          cause = "connection failed"
          @retryable = true
        else
          cause = "request failed"
          @retryable = false
        end
        super("#{operation}: #{cause}")
      end
    end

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
      # The implicit version handler can abort before the JSON error handler.
      parser.base.long.delete("version")
      parser.parse!(arguments)
      raise ArgumentError, "Unexpected arguments: #{arguments.join(" ")}" unless arguments.empty?

      decision = reader.call(verify: verify, log: log)
      log.call(operation: "runtime_decision", status: decision)
      output.puts(decision)
      0
    rescue StandardError => e
      event = { operation: "runtime_decision", status: "error", error: e.message,
                error_class: e.class.name, backtrace: e.backtrace }
      event.merge!(e.retry_timing, retryable: e.retryable) if e.is_a?(UpstreamError)
      log.call(**event)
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
        "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL,
        "GIT_TERMINAL_PROMPT" => "0", "LC_ALL" => "C"
      )
      refs, diagnostic, status = Open3.capture3(env, "git", "ls-remote", "--tags", "--sort=-version:refname", @upstream,
                                                chdir: "/")
      raise UpstreamError.new("Official Homebrew release refs unavailable", diagnostic.scrub) unless status.success?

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
      environment = { "LC_ALL" => "C", "NO_COLOR" => "1", "CLICOLOR_FORCE" => nil, "GH_FORCE_TTY" => nil }
      if ENV["GH_TOKEN"].to_s.empty? && ENV["GITHUB_TOKEN"].to_s.empty? && ENV["HOMEBREW_GITHUB_API_TOKEN"]
        environment["GH_TOKEN"] = ENV["HOMEBREW_GITHUB_API_TOKEN"]
      end
      path = "repos/Homebrew/brew/compare/#{current}...#{qualified}"
      output, diagnostic, status = Open3.capture3(environment, "gh", "api", "--hostname", "github.com", "--include",
                                                  path, "--jq", ".status")
      response = GitHubComparisonResponse.new(output)
      unless status.success?
        timing = response.retry_timing
        http = response.code
        # Bare 403 headers cannot rule out a throttle when the body read fails.
        http = nil if http == "403" && timing.empty? && response.relation.empty?
        raise UpstreamError.new("Official Homebrew ancestry unavailable", diagnostic.scrub,
                                http: http, retry_timing: timing)
      end

      relation = response.relation
      return true if relation == "ahead"
      return false if %w[behind diverged identical].include?(relation)

      raise Executor::Refused, "Official Homebrew ancestry response has no recognized comparison"
    end

    def refuse(current, reason)
      raise Executor::Refused, "#{@checkout.unqualified_checkout(current, @qualified, repair: false)}. #{reason}"
    end
  end
end

exit BrewCooldown::RuntimeDecision.run(ARGV) if $PROGRAM_NAME == __FILE__
