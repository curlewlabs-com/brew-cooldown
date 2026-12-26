# frozen_string_literal: true

require "resource"
require "cask/cask_loader"
require "cask/download"
require "digest"
require_relative "errors"
require_relative "recipe_source"

module BrewCooldown
  module Executor
    # An official historical recipe and its native cask download. The payload
    # cache remains owned by Homebrew, including native checksum checks; so
    # does the source cache when the recipe has to be fetched.
    class CaskCandidate
      attr_reader :cask, :download, :record

      def initialize(record)
        @record = record
        name, commit, path = record.values_at("name", "commit", "source_path")
        unless name.is_a?(String) && name.match?(/\A[a-z0-9][a-z0-9+@._-]*\z/) && !name.include?("..")
          raise Refused,
                "invalid cask name"
        end
        raise Refused, "invalid cask commit" unless commit.is_a?(String) && commit.match?(/\A[0-9a-f]{40}\z/)
        raise Refused, "invalid official cask path" unless path == "Casks/#{name[0]}/#{name}.rb"
        raise Refused, "invalid cask source checksum" unless record.fetch("source_sha256").match?(/\A[0-9a-f]{64}\z/)
      end

      # A caller holding the recipe's verified bytes passes them, and nothing
      # is requested (RecipeSource.private_file).
      def load_recipe(bytes = nil)
        path = if bytes
                 RecipeSource.private_file(record.fetch("source_sha256"), record.fetch("name"), bytes)
               else
                 fetched_source
               end
        @cask = SourceLoader.new(path, name: record.fetch("name"), commit: record.fetch("commit")).load(config: nil)
        unless cask.token == record.fetch("name") && cask.tap&.name == "homebrew/cask" &&
               (!record.key?("version") || cask.version.to_s == record.fetch("version"))
          raise Refused, "historical cask identity differs"
        end

        @record = record.merge("version" => cask.version.to_s).freeze
        self
      end

      # The strategy validates the recipe's `using:` option before any fetch.
      def recipe_download
        checksum = cask.sha256
        if cask.version.latest? || !checksum.is_a?(Checksum) || !checksum.hexdigest.match?(/\A[0-9a-f]{64}\z/)
          raise Refused,
                "cask needs a concrete version and checksum"
        end
        raise Refused, "cask needs a download URL" if cask.url.to_s.empty?
        raise Refused, "self-updating cask is outside cooldown control" if cask.auto_updates

        allowed = [Cask::Artifact::Binary, Cask::Artifact::GeneratedCompletion, Cask::Artifact::Zap]
        unsupported = cask.artifacts.reject { |artifact| allowed.include?(artifact.class) }
        unless unsupported.empty?
          raise Refused, "unvalidated cask artifacts: #{unsupported.map do |artifact|
            artifact.class.name
          end.join(", ")}"
        end

        Cask::Download.new(cask, require_sha: true).tap(&:download_strategy)
      end

      def prepare
        load_recipe unless @cask
        @download = recipe_download
        cask.download = download.fetch
        @contract = installation_contract
        self
      end

      def verify!
        unless installation_contract == @contract
          raise Refused,
                "#{cask.token}: evaluated cask changed after preparation"
        end

        download.verify_download_integrity(cask.download)
        raise Refused, "#{cask.token}: cask is pinned" if cask.pinned?
      end

      def install? = true

      private

      def fetched_source
        source = Resource.new("cooldown-cask-source-#{record.fetch("name")}")
        source.url("https://raw.githubusercontent.com/Homebrew/homebrew-cask/#{record.fetch("commit")}/#{record.fetch("source_path")}")
        source.sha256(record.fetch("source_sha256"))
        source.fetch
        source.verify_download_integrity(source.cached_download)
        source.cached_download
      end

      def installation_contract
        JSON.generate(token: cask.full_name, version: cask.version.to_s, url: cask.url.to_s,
                      sha256: cask.sha256.to_s, formula_dependencies: cask.depends_on.formula,
                      cask_dependencies: cask.depends_on.cask, artifacts: cask.artifacts_list)
      end

      class SourceLoader < Cask::CaskLoader::FromPathLoader
        def initialize(path, name:, commit:)
          # Native cached-file evaluation preserves historical DSL support and
          # accurate source locations. The cache filename is not a cask token.
          super(path)
          @name = name
          @commit = commit
        end

        def token = @name
        def tap = CoreCaskTap.instance

        private

        def cask(token, **, &)
          loaded = super
          # The official tap may be API-only on this machine. Bind native
          # receipt provenance to the verified source commit, not a local tap.
          commit = @commit
          loaded.define_singleton_method(:tap_git_head) { commit }
          loaded
        end
      end
    end
  end
end
