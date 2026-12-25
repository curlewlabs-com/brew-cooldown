# frozen_string_literal: true

require "formula_installer"
require "attestation"
require "digest"
require "tempfile"
require "utils/curl"
require "uri"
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
        # Planning is allowed before the qualified runtime is installed. Keep
        # the prior verifier and its no-implicit-install guard on older brew.
        legacy = Homebrew::Attestation.respond_to?(:check_core_attestation)
        if legacy && !(HOMEBREW_PREFIX/"opt/gh/bin/gh").executable?
          raise Refused, "Homebrew's gh formula is needed to verify bottle attestations; run `brew install gh`"
        end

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
        checksums = { cellar: HOMEBREW_CELLAR.to_s, tag.to_sym => digest }
        checksums[:manifest_sha256] = manifest_digest unless legacy
        specification.sha256(checksums)
        staged = Bottle.new(nil, specification, tag,
                            name: @name, pkg_version: PkgVersion.parse(@version))
        staged.fetch
        # Verify before evaluating the recipe; a matching registry hash alone
        # does not establish that Homebrew's builders produced these bytes.
        if legacy
          Homebrew::Attestation.check_core_attestation(staged)
        else
          bundle = verified_bundle(staged, annotations)
        end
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
        formula.bottle_specification.sha256(checksums)
        @bottle = formula.bottle
        raise Refused, "bottle incompatible with this machine" unless bottle
        raise Refused, "native bottle selection differs from evaluated platform" unless bottle.tag == tag

        # On the prior runtime the native manifest reader is the index reader.
        # The new runtime can bind directly to the verified platform manifest.
        resource = bottle.github_packages_manifest_resource
        if legacy
          resource.url("#{DOMAIN}/#{GitHubPackages.image_formula_name(@name)}/manifests/sha256:#{@index_sha256}",
                       using: CurlGitHubPackagesDownloadStrategy,
                       headers: ["Accept: application/vnd.oci.image.index.v1+json"])
        end
        resource.fetch
        verify_digest(resource.cached_download, legacy ? @index_sha256 : manifest_digest)
        # Historical manifests may predate embedded bundles. Supply the verified
        # bundle to this exact candidate so the native installer still performs
        # its own signature and subject verification.
        unless legacy || annotations.key?(GitHubPackages::ATTESTATION_ANNOTATION)
          bottle.define_singleton_method(:attestation_bundle) { bundle }
        end
        unless bottle.tab_attributes.fetch("runtime_dependencies") == runtime_dependencies
          raise Refused, "runtime metadata differs"
        end

        # Native installers may reuse cached downloads without reattesting.
        # This explicit check therefore applies even to a warm cache.
        if legacy
          Utils::Attestation.check_attestation(bottle)
        else
          Homebrew::Attestation.check_formula_attestation(bottle)
        end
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

      def verified_bundle(bottle, annotations)
        if annotations.key?(GitHubPackages::ATTESTATION_ANNOTATION)
          embedded = annotations.fetch(GitHubPackages::ATTESTATION_ANNOTATION)
          unless embedded.is_a?(String) && !embedded.empty?
            raise Refused, "Invalid embedded attestation for #{bottle.filename}"
          end

          return Homebrew::Attestation.verify_core_bottle_bundles([embedded], bottle).first
        end

        # Historic manifests lack embedded bundles. GitHub retains the signed
        # records; the native verifier still decides if they name this bottle.
        bundles = download_bundles(bottle, Homebrew::Attestation::HOMEBREW_CORE_REPO)
        bundles = download_bundles(bottle, Homebrew::Attestation::BACKFILL_REPO) if bundles.empty?
        Homebrew::Attestation.verify_core_bottle_bundles(bundles, bottle).first
      end

      def download_bundles(bottle, repo)
        credentials = GitHub::API.credentials
        raise Refused, "Historical bottle attestation requires GitHub credentials" if credentials.blank?

        digest = bottle.resource.checksum.hexdigest
        bundles = []
        page = 1
        loop do
          url = "https://api.github.com/repos/#{repo}/attestations/sha256:#{digest}?per_page=100&page=#{page}"
          response = attestation_json(url, credentials:)
          return bundles if response.nil?

          rows = attestation_rows(response)
          rows.each do |row|
            bundle = row["bundle"]
            bundle = attestation_json(row.fetch("bundle_url")) if bundle.nil?
            unless bundle.is_a?(Hash) && !bundle.empty?
              raise Refused, "Invalid historical attestation bundle for #{bottle.filename}"
            end

            bundles << JSON.generate(bundle)
          end
          return bundles if rows.length < 100

          page += 1
        end
      end

      def attestation_rows(response)
        rows = response["attestations"] if response.is_a?(Hash)
        unless rows.is_a?(Array) && rows.all? do |row|
          row.is_a?(Hash) && (row["bundle"].is_a?(Hash) ||
            (row["bundle"].nil? && row["bundle_url"].is_a?(String)))
        end
          raise Refused, "Invalid historical attestation response for #{@name}"
        end

        rows
      end

      def attestation_json(url, credentials: nil)
        raise Refused, "Invalid historical attestation endpoint" unless url.is_a?(String)

        uri = URI.parse(url)
        unless uri.scheme == "https" && uri.userinfo.nil? && uri.host && uri.fragment.nil?
          raise Refused, "Invalid historical attestation endpoint"
        end

        headers = credentials ? ["--header", "Authorization: Bearer #{credentials}"] : []
        # Curl retries transport failures and transient HTTP responses, including
        # Retry-After, inside its overall request budget. Do not log signed URLs.
        Tempfile.create("brew-cooldown-attestation-") do |response|
          Tempfile.create("brew-cooldown-headers-") do |response_headers|
            result = Utils::Curl.curl_output("--location", "--proto", "=https", "--proto-redir", "=https",
                                             "--retry-all-errors", "--retry-connrefused", "--write-out", "%{http_code}", # rubocop:disable Style/FormatStringToken
                                             "--header", "Accept: application/vnd.github+json", *headers, url,
                                             "--output", response.path, "--dump-header", response_headers.path,
                                             secrets: [url, credentials].compact, retries: 2,
                                             connect_timeout: 5, max_time: 20, retry_max_time: 50, timeout: 60)
            status = result.stdout
            return nil if result.success? && status == "404"

            unless result.success? && status == "200"
              fields = Utils::Curl.parse_curl_output(response_headers.read).fetch(:responses).last&.fetch(:headers) || {}
              guidance = %w[retry-after x-ratelimit-reset].filter_map do |header|
                value = Array(fields[header]).last
                "#{header}=#{value}" if value&.match?(/\A\d+\z/)
              end
              raise Refused, "Historical attestation request failed for #{@name}: HTTP #{status}, " \
                             "curl #{result.exit_status} #{guidance.join(" ")}"
            end

            decoded = JSON.parse(response.read)
            raise Refused, "Invalid historical attestation JSON for #{@name}" unless decoded.is_a?(Hash)

            decoded
          end
        end
      rescue URI::InvalidURIError, JSON::ParserError
        raise Refused, "Invalid historical attestation response for #{@name}", cause: nil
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
