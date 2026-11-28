# frozen_string_literal: true

require "open3"
require_relative "validated_homebrew"
require_relative "executor/errors"

module BrewCooldown
  # Checks the Homebrew checkout the installer adapter was qualified on.
  # The scheduler also uses this reader under macOS's system Ruby.
  class HomebrewCheckout
    RELEASE_TAG = /\A\d+\.\d+\.\d+\z/

    def self.clean_git_environment
      ENV.keys.grep(/\AGIT_/).to_h { |name| [name, nil] }
    end

    def initialize(repository, read_only: false)
      @repository = repository
      @read_only = read_only
    end

    def read(arguments)
      return Open3.capture3("git", "-C", @repository, *arguments) unless @read_only

      # The scheduler's decision binds to this checkout even inside another
      # Git command, and cannot refresh the index or fill a partial clone.
      Open3.capture3(self.class.clean_git_environment, "git", "--no-optional-locks", "--no-lazy-fetch",
                     "-C", @repository, "--git-dir=.git", "--work-tree=.", "-c", "core.fsmonitor=false", *arguments)
    end

    def head
      commit, _, status = read(%w[rev-parse HEAD])
      raise Executor::Refused, "Homebrew checkout identity unavailable" unless status.success?

      commit.strip
    end

    def check_clean!(include_untracked: false)
      untracked = include_untracked ? "normal" : "no"
      check_read_only_checkout! if @read_only
      changes, diagnostic, status = read(["status", "--porcelain", "--untracked-files=#{untracked}"])
      if @read_only && (!status.success? || !diagnostic.empty?)
        raise Executor::Refused, "Cannot verify Homebrew checkout cleanliness: #{diagnostic.scrub.strip}"
      end

      reason = include_untracked ? "Homebrew has local changes or untracked files" : "Homebrew checkout changed"
      raise Executor::Refused, reason unless status.success? && changes.empty?
    end

    def check!(validated: VALIDATED_HOMEBREW_COMMIT)
      commit = head
      raise Executor::Refused, unqualified_checkout(commit, validated) unless commit == validated

      check_clean!
    end

    # Developer mode can leave Homebrew between releases, where it is never
    # qualified. The scheduler needs the diagnosis without a blind update.
    def unqualified_checkout(commit, validated, repair: true)
      refusal = "is not the commit the installer adapter was qualified on (#{validated}); " \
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

    def check_read_only_checkout!
      metadata = File.join(@repository, ".git")
      if File.exist?(File.join(metadata, "commondir"))
        raise Executor::Refused, "Runtime decision needs a standard Homebrew Git directory"
      end
      if Dir.children(metadata).any? { |entry| entry.start_with?("sharedindex.") }
        # Even an optional-lock-free Git read refreshes a shared index's mtime.
        raise Executor::Refused, "Cannot inspect Homebrew without touching its split index"
      end

      replacements, _, status = read(%w[for-each-ref --count=1 refs/replace])
      unless status.success? && replacements.empty? && !File.exist?(File.join(metadata, "info", "grafts"))
        raise Executor::Refused, "Cannot verify Homebrew history with replacement refs or grafts"
      end

      flags, diagnostic, status = read(%w[ls-files -v -z])
      unless status.success? && diagnostic.empty?
        raise Executor::Refused, "Cannot read Homebrew's Git index: #{diagnostic.scrub.strip}"
      end
      return unless flags.b.split("\0").any? { |entry| entry.match?(/\A[Sa-z]/) }

      raise Executor::Refused, "Cannot verify Homebrew files marked skip-worktree or assume-unchanged"
    end
  end
end
