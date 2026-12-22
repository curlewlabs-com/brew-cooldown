# frozen_string_literal: true

require "formula_installer"
require "attestation"
require "digest"
require "tmpdir"
require "utils/github"
require_relative "errors"
require_relative "recipe_source"

module BrewCooldown
  module Executor
    # An exact official bottle used by Homebrew's historical installer adapter.
    # Registry responses stay in Homebrew's cache, not in a project catalog.
    class Candidate
      DOMAIN = "https://ghcr.io/v2/homebrew/core"
      TAG = :arm64_tahoe

      attr_reader :formula, :bottle, :runtime_dependencies, :rebuild, :tag

      def initialize(record)
        @name = record.fetch("name")
        @version = record.fetch("version")
        @rebuild = record.fetch("rebuild", 0)
        @tag = Utils::Bottles::Tag.from_symbol(record.fetch("platform", TAG).to_sym)
        @index_sha256 = record.fetch("index_sha256")
        unless @name.is_a?(String) && @name.match?(/\A[a-z0-9][a-z0-9+@._-]*\z/) && !@name.include?("..")
          raise Refused, "expected canonical core formula name"
        end
        raise Refused, "invalid package version" unless @version.is_a?(String) && !@version.empty?
        raise Refused, "invalid index digest" unless @index_sha256.match?(/\A[0-9a-f]{64}\z/)
        raise Refused, "invalid bottle rebuild" unless rebuild.is_a?(Integer) && rebuild >= 0
      end

      def prepare(allow_hooks: false)
        index = registry_json("manifests", @index_sha256)
        reference = "#{@version}.#{tag}"
        reference += ".#{rebuild}" if rebuild.positive?
        descriptors = index.fetch("manifests").select do |entry|
          entry.fetch("annotations").fetch("org.opencontainers.image.ref.name") == reference
        end
        raise Refused, "ambiguous or missing platform" unless descriptors.length == 1

        descriptor = descriptors.fetch(0)
        manifest_digest = descriptor.fetch("digest").delete_prefix("sha256:")
        manifest = registry_json("manifests", manifest_digest)
        annotations = manifest.fetch("annotations")
        unless annotations.fetch("org.opencontainers.image.ref.name") == reference
          raise Refused, "platform identity differs"
        end

        layers = manifest.fetch("layers")
        raise Refused, "unexpected bottle layers" unless layers.length == 1

        digest = annotations.fetch("sh.brew.bottle.digest")
        raise Refused, "layer digest differs" unless layers.fetch(0).fetch("digest") == "sha256:#{digest}"

        @runtime_dependencies = JSON.parse(annotations.fetch("sh.brew.tab")).fetch("runtime_dependencies")
        specification = BottleSpecification.new
        specification.root_url(DOMAIN)
        specification.rebuild(rebuild)
        specification.sha256(cellar: HOMEBREW_CELLAR.to_s, manifest_sha256: manifest_digest, tag.to_sym => digest)
        staged = Bottle.new(nil, specification, tag,
                            name: @name, pkg_version: PkgVersion.parse(@version))
        staged.fetch
        # Verify before evaluating the recipe; a matching registry hash alone
        # does not establish that Homebrew's builders produced these bytes.
        bundle = verified_bundle(staged, annotations[GitHubPackages::ATTESTATION_ANNOTATION])
        staged.with_verified_snapshot(staged.cached_download) do |snapshot|
          @contents = RecipeSource.from_bytes(Utils::Bottles.formula_contents(snapshot, name: @name))
          @formula = Formulary.from_contents(
            @name, HOMEBREW_CELLAR/@name/@version/".brew/#{@name}.rb", @contents,
            tap: CoreTap.instance, from_metadata: true
          )
        end
        unless formula.full_name == @name && formula.pkg_version.to_s == @version
          raise Refused, "recipe identity differs"
        end
        if !allow_hooks && (formula.post_install_defined? || formula.post_install_steps_defined?)
          raise Refused, "#{@name}: recipe defines a post-install hook and the hook worker was not requested"
        end

        formula.bottle_specification.root_url(DOMAIN)
        formula.bottle_specification.rebuild(rebuild)
        formula.bottle_specification.sha256(cellar: HOMEBREW_CELLAR.to_s, manifest_sha256: manifest_digest, tag.to_sym => digest)
        @bottle = formula.bottle
        raise Refused, "bottle incompatible with this machine" unless bottle
        raise Refused, "native bottle selection differs from evaluated platform" unless bottle.tag == tag

        # The exact platform digest also lets native installation re-fetch and
        # verify the same manifest rather than resolving a moving tag.
        resource = bottle.github_packages_manifest_resource
        resource.fetch
        verify_digest(resource.cached_download, manifest_digest)
        # Historical manifests may predate embedded bundles. Supply the verified
        # bundle to this exact candidate so the native installer still performs
        # its own signature and subject verification.
        unless annotations[GitHubPackages::ATTESTATION_ANNOTATION]
          bottle.define_singleton_method(:attestation_bundle) { bundle }
        end
        unless bottle.tab_attributes.fetch("runtime_dependencies") == runtime_dependencies
          raise Refused, "runtime metadata differs"
        end

        # Native installers may reuse cached downloads without reattesting.
        # This explicit check therefore applies even to a warm cache.
        Homebrew::Attestation.check_formula_attestation(bottle)
        puts "Prepared #{@name} #{@version}: verified official bottle and recipe"
        self
      end

      def worker_record
        {
          "name" => @name, "version" => @version, "path" => formula.path.to_s,
          "recipe" => @contents, "recipe_sha256" => Digest::SHA256.hexdigest(@contents)
        }
      end

      def install?
        true
      end

      def compatibility_version
        formula.compatibility_version
      end

      def identity
        { "name" => @name, "version" => @version, "rebuild" => rebuild,
          "platform" => tag.to_s, "index_sha256" => @index_sha256,
          "bottle_sha256" => bottle.resource.checksum.hexdigest }
      end

      private

      def verified_bundle(bottle, embedded)
        return Homebrew::Attestation.verify_core_bottle_bundles([embedded], bottle).first if embedded

        # Historic manifests lack the embedded bundle. Use GitHub's artifact
        # client to obtain the signatures, then apply Homebrew's native policy.
        bundles = download_bundles(bottle, Homebrew::Attestation::HOMEBREW_CORE_REPO)
        bundles = download_bundles(bottle, Homebrew::Attestation::BACKFILL_REPO) if bundles.empty?
        Homebrew::Attestation.verify_core_bottle_bundles(bundles, bottle).first
      end

      def download_bundles(bottle, repo)
        gh = HOMEBREW_PREFIX/"opt/gh/bin/gh"
        raise Refused, "Historical bottle attestation requires `brew install gh`" unless gh.executable?

        credentials = GitHub::API.credentials
        raise Refused, "Historical bottle attestation requires GitHub credentials" if credentials.blank?

        Dir.mktmpdir("brew-cooldown-attestation-") do |directory|
          result = SystemCommand.run(gh, args: ["attestation", "download", bottle.cached_download, "--repo", repo],
                                     env: { "GH_TOKEN" => credentials, "GH_HOST" => "github.com" },
                                     secrets: [credentials], print_stderr: false, chdir: directory)
          if !result.success? && result.stderr.match?(/HTTP 404: Not Found|no attestations found/i)
            return []
          end

          result.assert_success!
          digest = bottle.resource.checksum.hexdigest
          File.readlines(File.join(directory, "sha256:#{digest}.jsonl"))
        end
      end

      def registry_json(kind, digest)
        raise Refused, "invalid registry digest" unless digest.match?(/\A[0-9a-f]{64}\z/)

        resource = Resource.new("#{@name}-#{digest}")
        resource.url("#{DOMAIN}/#{GitHubPackages.image_formula_name(@name)}/#{kind}/sha256:#{digest}",
                     using: CurlGitHubPackagesDownloadStrategy,
                     headers: ["Accept: application/vnd.oci.image.index.v1+json, " \
                               "application/vnd.oci.image.manifest.v1+json"])
        resource.version(@version)
        resource.checksum = Checksum.new(digest)
        path = resource.fetch
        verify_digest(path, digest)
        JSON.parse(path.read)
      end

      def verify_digest(path, expected)
        raise Refused, "registry content digest differs" unless Digest::SHA256.file(path).hexdigest == expected
      end
    end
  end
end
