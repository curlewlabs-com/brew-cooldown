# frozen_string_literal: true

require "open3"
require_relative "qualified_homebrew"
require_relative "executor/errors"

module BrewCooldown
  # Checks the Homebrew checkout the installer adapter was qualified on.
  # The scheduler also uses this reader under macOS's system Ruby.
  class HomebrewCheckout
    RELEASE_TAG = /\A\d+\.\d+\.\d+\z/
    GIT_OPERATIONS = %w[MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD REBASE_HEAD rebase-apply rebase-merge
                        BISECT_START sequencer].freeze

    def self.clean_git_environment
      ENV.keys.grep(/\AGIT_/).to_h { |name| [name, nil] }
    end

    def initialize(repository, read_only: false)
      @repository = repository
      @read_only = read_only
    end

    def read(arguments, config: [])
      unless @read_only
        output, status = Open3.capture2("git", "-C", @repository, *arguments)
        return [output, "", status]
      end

      # The scheduler's decision binds to this checkout even inside another
      # Git command, and cannot refresh the index or fill a partial clone.
      Open3.capture3(self.class.clean_git_environment, "git", "--no-optional-locks", "--no-lazy-fetch",
                     "-C", @repository, "--git-dir=.git", "--work-tree=.", "-c", "core.fsmonitor=false",
                     *config, *arguments)
    end

    def head
      commit, _, status = read(%w[rev-parse HEAD])
      raise Executor::Refused, "Homebrew checkout identity unavailable" unless status.success?

      commit.strip
    end

    def check_clean!(include_untracked: false)
      untracked = include_untracked ? "normal" : "no"
      config = @read_only ? status_config : []
      changes, diagnostic, status = read(["status", "--porcelain", "--untracked-files=#{untracked}"], config: config)
      if @read_only && (!status.success? || !diagnostic.empty?)
        raise Executor::Refused, "Cannot verify Homebrew checkout cleanliness: #{diagnostic.scrub.strip}"
      end

      reason = include_untracked ? "Homebrew has local changes or untracked files" : "Homebrew checkout changed"
      raise Executor::Refused, reason unless status.success? && changes.empty?
    end

    def check!(qualified: QUALIFIED_HOMEBREW_COMMIT)
      commit = head
      raise Executor::Refused, unqualified_checkout(commit, qualified) unless commit == qualified

      check_clean!
    end

    # Developer mode can leave Homebrew between releases, where it is never
    # qualified. The scheduler needs the diagnosis without a blind update.
    def unqualified_checkout(commit, qualified, repair: true)
      refusal = "is not the commit the installer adapter was qualified on (#{qualified}); " \
                "plan and explain still work, upgrade does not"
      return "Homebrew checkout #{commit} #{refusal}" unless non_release?(commit)

      described, _, status = read(["describe", "--tags", commit])
      identity = status.success? ? "#{commit} (#{described.strip})" : commit
      message = "Homebrew checkout #{identity} is not a Homebrew release and #{refusal}. Homebrew follows its main " \
                "branch while developer mode is on"
      return message unless repair

      # --force makes update leave main's unchanged tip, and the tag setting
      # takes effect even while developer mode is on.
      # https://github.com/Homebrew/brew/blob/cdc1ca503231b9a96da64526774915d913c3ec9f/Library/Homebrew/cmd/update.sh#L1041-L1049
      # brew developer off still respects an exported HOMEBREW_DEVELOPER.
      # https://github.com/Homebrew/brew/blob/c6069d2a943b71b0a90d91fc1ac93cb9c1634dcc/Library/Homebrew/developer/subcommand/off.rb#L23-L26
      "#{message}; run `HOMEBREW_UPDATE_TO_TAG=1 brew update --force` to return to " \
        "the latest release, then `brew developer off`, and unset HOMEBREW_DEVELOPER if " \
        "`brew developer state` still reports developer mode"
    end

    def non_release?(commit)
      tags, _, status = read(["tag", "--points-at", commit])
      # Homebrew's update selects tags of this shape.
      # https://github.com/Homebrew/brew/blob/cdc1ca503231b9a96da64526774915d913c3ec9f/Library/Homebrew/cmd/update.sh#L263-L266
      status.success? && tags.lines.none? { |tag| tag.strip.match?(RELEASE_TAG) }
    end

    private

    def status_config
      check_read_only_checkout!
      keys, diagnostic, status = read(%w[config --null --name-only --get-regexp ^filter\..*\.(clean|process)$])
      unless [0, 1].include?(status.exitstatus) && diagnostic.empty?
        raise Executor::Refused, "Cannot read Homebrew's Git filter configuration"
      end

      # Status normally runs clean filters to compare changed files. Disable
      # their programs for this probe so they cannot cache data in the prefix.
      overrides = keys.split("\0").flat_map do |key|
        raise Executor::Refused, "Cannot safely disable a Git filter for Homebrew" if key.include?("=")

        ["-c", "#{key}="]
      end
      ["-c", "core.fileMode=true", "-c", "core.symlinks=true", *overrides]
    end

    def check_read_only_checkout!
      metadata = File.join(@repository, ".git")
      if File.exist?(File.join(metadata, "commondir"))
        raise Executor::Refused, "Runtime decision needs a standard Homebrew Git directory"
      end
      if Dir.children(metadata).any? { |entry| entry.start_with?("sharedindex.") }
        # Even an optional-lock-free Git read refreshes a shared index's mtime.
        raise Executor::Refused, "Cannot inspect Homebrew without touching its split index"
      end
      if GIT_OPERATIONS.any? { |entry| File.exist?(File.join(metadata, entry)) }
        raise Executor::Refused, "Homebrew has an unfinished Git operation"
      end

      replacements, diagnostic, status = read(%w[for-each-ref --count=1 refs/replace])
      raise Executor::Refused, "Cannot inspect Homebrew Git history: #{diagnostic.scrub.strip}" unless status.success?

      unless replacements.empty? && !File.exist?(File.join(metadata, "info", "grafts"))
        raise Executor::Refused, "Cannot verify Homebrew history with replacement refs or grafts"
      end

      index, diagnostic, status = read(%w[ls-files -v --stage -z])
      unless status.success? && diagnostic.empty?
        raise Executor::Refused, "Cannot read Homebrew's Git index: #{diagnostic.scrub.strip}"
      end

      entries = index.b.split("\0")
      # A submodule scan could run a filter from its own uninspected config.
      if entries.any? { |entry| entry.byteslice(2, 7) == "160000 " }
        raise Executor::Refused, "Cannot inspect a Homebrew checkout containing submodules"
      end

      return unless entries.any? { |entry| entry.match?(/\A[Sa-z]/) }

      raise Executor::Refused, "Cannot verify Homebrew files marked skip-worktree or assume-unchanged"
    end
  end
end
