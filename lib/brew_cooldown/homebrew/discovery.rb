# frozen_string_literal: true

# Discovers candidate domains and records the policy decisions behind them.

require_relative "registry"
require_relative "advisories"
require_relative "candidate_evidence"
require_relative "current_formula"
require_relative "cask_history"
require_relative "cask_evidence"
require_relative "tap_history"
require_relative "tap_evidence"
require_relative "installed_inventory"
require_relative "compatibility"
require_relative "build_order"
require_relative "../observations"

module BrewCooldown
  module HomebrewAdapter
    DiscoveryResult = Data.define(:domains, :prepared, :decisions, :errors, :diagnostics, :self_managed)

    class Discovery
      class UnknownInstalledBuild < StandardError; end

      def initialize(inventory:, config:, advisories:, observations:, now:, log:,
                     registry: Registry.new(transport: RegistryTransport.new(log:)), current_formulae: CurrentFormula)
        @inventory = inventory
        @config = config
        @advisories = advisories
        @observations = observations
        @now = now
        @log = log
        @registry = registry
        @current_formulae = current_formulae
        @current = {}
        @domains = {}
        @prepared = {}
        @decisions = []
        @errors = []
        @diagnostics = []
        @self_managed = {}
        @installed_security = {}
        inventory.records.each do |package, record|
          release = Release.new(package:, build: record.installed.build, identity: record.identity, verified: true,
                                published_at: nil, publication_source: nil)
          decision = Decision.new(status: :retained, reason: "Keep the active installation", eligible_at: nil,
                                  delay_kind: nil, age_source: nil, fixed_advisories: [])
          @domains[package] = [Option.new(release:, decision:, dependencies: record.dependencies,
                                          compatibility_version: record.compatibility_version, retained: true)]
          @prepared[release.identity] = record.retained if record.retained
        end
      end

      def collect(roots)
        @observations.remember_clock(now: @now)
        read_current_formulae(roots)
        pending = roots.dup
        visited = Set.new
        until pending.empty?
          package = pending.shift
          next unless visited.add?(package)

          next if @inventory.records[package]&.installed&.pinned

          if package.kind == :formula && package.tap != "homebrew/core" && @config.trusted_tap?(package.tap)
            collect_tap(package, pending)
            next
          end
          if package.kind == :cask && package.tap == "homebrew/cask"
            collect_cask(package, pending)
            next
          end
          unless core_formula?(package)
            record_error(package, "discover",
                         ArgumentError.new("Exact bottled core execution is unavailable for this package"))
            next
          end
          baseline = @inventory.records[package]&.installed
          next if baseline&.pinned

          begin
            current = current_formula(package.name)
            # Homebrew's current build bounds every candidate. With it
            # installed no registry tag can advance the package, so its tag
            # list and per-tag metadata would be requests without an outcome.
            if baseline && CurrentFormula.installed?(current, baseline.build)
              note_current_rebuild(package, current)
              next
            end
            tags = @registry.tags(package.name)
          rescue StandardError => e
            record_error(package, "discover_history", e)
            next
          end
          scheme_floor = nil
          tags.sort_by { |tag| Version.new(tag) }.reverse_each do |tag|
            # Homebrew increments the scheme when ordinary version ordering
            # changes. Fresh current metadata bounds the historical schemes;
            # when it changed, inspect old-looking version strings too.
            next unless possible_advance?(tag, baseline, current.fetch("version_scheme"))

            begin
              metadata = @registry.resolve(package.name, tag)
              next unless metadata_advances?(metadata, baseline, current.fetch("version_scheme"), scheme_floor)
              next if defer(package, metadata, baseline, current)

              # Preparing logs nothing of its own and is the costliest step.
              @log.call(operation: "prepare_candidate", package: package.to_h, tag:)
              candidate = prepare(metadata)
              scheme_floor = next_scheme_floor(scheme_floor, candidate, metadata, baseline)
              option = evaluate(package, candidate, metadata, baseline, current)
              @domains[package] ||= []
              @domains[package] << option
              @prepared[option.release.identity] = candidate
              next unless option.decision.eligible?

              option.dependencies.each do |requirement|
                retained = @domains.fetch(requirement.package, []).find(&:retained)
                pending << requirement.package unless retained && Compatibility.call(requirement, retained)
              end
            rescue UnknownInstalledBuild => e
              note_unknown_build(package, tag:, reason: e.message)
            rescue CurrentFormula::AheadOfCurrent => e
              details = { operation: "exclude_candidate", status: "ahead_of_current", package: package.to_h,
                          tag:, reason: e.message }
              @diagnostics << details
              @log.call(**details)
            rescue StandardError => e
              record_error(package, "prepare_candidate", e, tag:)
            end
          end
        end
        DiscoveryResult.new(domains: @domains, prepared: @prepared, decisions: @decisions, errors: @errors,
                            diagnostics: @diagnostics, self_managed: @self_managed)
      end

      private

      def core_formula?(package)
        package.kind == :formula && package.tap == "homebrew/core"
      end

      # The scope is known before the walk starts, so its current metadata can
      # be read together. Dependencies that only a candidate introduces are
      # read when the walk reaches them.
      def read_current_formulae(roots)
        names = roots.select do |package|
          core_formula?(package) && !@inventory.records[package]&.installed&.pinned
        end.map(&:name)
        @current = @current_formulae.fetch_all(names, log: @log)
      rescue StandardError => e
        # Each package then reports its own failed read instead of the whole
        # assessment failing for a reason that names none of them.
        @log.call(operation: "read_current_formulae", error: e.message, error_class: e.class.name)
        @current = {}
      end

      def current_formula(name)
        current = @current.fetch(name) { @current_formulae.fetch(name, log: @log) }
        raise current if current.is_a?(Exception)

        current
      end

      # The registry walk this replaces reported each rebuild-only tag of the
      # installed version. Homebrew's current rebuild is the one it would pour.
      def note_current_rebuild(package, current)
        rebuild = CurrentFormula.rebuild(current)
        return if rebuild.zero?

        version = PkgVersion.new(Version.new(current.fetch("versions").fetch("stable")), current.fetch("revision")).to_s
        note_unknown_build(package, tag: "#{version}-#{rebuild}",
                                    reason: unknown_build_reason(package.name, version, rebuild))
      end

      def note_unknown_build(package, tag:, reason:)
        details = { operation: "inspect_installed_artifact", status: "unknown_installed_build",
                    package: package.to_h, reason:, tag:,
                    recovery: Executor::Recovery.commands(package.name) }
        @diagnostics << details
        @log.call(**details)
      end

      def unknown_build_reason(name, version, rebuild)
        "#{name} #{version}: this version and revision are already installed; " \
          "Homebrew does not record the installed bottle rebuild, so registry rebuild #{rebuild} " \
          "cannot establish an upgrade. No rebuild-only replacement is selected"
      end

      def collect_cask(package, pending)
        baseline = @inventory.records[package]&.installed
        return if baseline&.pinned

        current = CurrentCask.fetch(package.name, log: @log)
        installed_cask = @inventory.records[package]&.retained&.cask
        if current.fetch("auto_updates") == true || installed_cask&.auto_updates == true
          reason = CurrentCask.self_managed_reason
          @self_managed[package] = reason
          # The receipt still constrains managed dependencies, but retaining
          # it cannot promise to retain the independently updated application.
          @domains[package] = @domains.fetch(package, []).map do |option|
            option.with(decision: option.decision.with(reason:))
          end
          @log.call(operation: "classify_cask", package: package.to_h, status: :self_managed, reason:)
          return
        end
        history = CaskHistory.new(current:, log: @log)
        policy = Policy.new(compare_builds: BuildOrder, delays: @config.delays(package))
        history.entries.each do |entry|
          candidate = history.candidate(entry)
          version = Version.new(candidate.cask.version.to_s)
          # History is newest first, so everything older was superseded
          # before this installation. A higher version further back is one
          # Homebrew later rolled back, and must not return as a candidate.
          break if baseline && version <= Version.new(baseline.build.version)

          CurrentCask.verify_candidate!(current, version.to_s)

          dependencies = CaskEvidence.requirements(candidate.cask)
          release = CaskEvidence.release(package, candidate, published_at: entry.published_at, verified: false)
          next if defer_cask(candidate, release, baseline, policy)

          candidate.prepare
          release = release.with(verified: true)
          first_seen = @observations.first_seen(release, now: @now) unless release.published_at
          assessment = @advisories.assess(release:, installed: baseline)
          decision = policy.evaluate(release:, installed: baseline, now: @now, security: assessment.evidence,
                                     first_seen:)
          @domains[package] ||= []
          @domains[package] << Option.new(release:, decision:, dependencies:, compatibility_version: nil,
                                          retained: false)
          @prepared[release.identity] = candidate
          @decisions << { package: package.to_h, build: release.build.to_h, identity: release.identity,
                          decision: decision.to_h,
                          security: { coverage: assessment.coverage, evidence: assessment.evidence.to_h,
                                      advisories: [] } }
          next unless decision.eligible?

          dependencies.each do |requirement|
            pending << requirement.package unless @domains.fetch(requirement.package, []).any?(&:retained)
          end
        rescue GitHub::API::RateLimitExceededError, GitHub::API::AuthenticationFailedError, GitHub::API::MissingAuthenticationError
          raise
        rescue StandardError => e
          record_error(package, "prepare_cask_candidate", e, commit: entry.commit)
        end
      rescue StandardError => e
        record_error(package, "discover_cask_history", e)
      end

      def defer_cask(candidate, release, baseline, policy) # rubocop:disable Naming/PredicateMethod
        decision = policy.unverified_cooldown(build: release.build, installed: baseline,
                                              published_at: release.published_at,
                                              publication_source: release.publication_source, now: @now,
                                              security: baseline && installed_security(release.package, baseline))
        return false unless decision

        candidate.recipe_download
        record_deferral(release.package, build: release.build, identity: release.identity, decision:)
        true
      end

      def collect_tap(package, pending)
        baseline = @inventory.records[package]&.installed
        history = TapHistory.new(package:, log: @log, now: @now).refresh
        installed_build = baseline&.build&.with(rebuild: 0)
        return if installed_build && BuildOrder.call(history.current.build, installed_build) <= 0

        identities = Set.new
        history.entries.each do |entry|
          candidate = history.candidate(entry)
          # Earlier superseded recipes cannot justify advancing this retained
          # build, and their availability cannot invalidate its assessment.
          break if installed_build && BuildOrder.call(candidate.build, installed_build) <= 0

          history.verify_candidate!(candidate)
          candidate.prepare
          release = TapEvidence.release(package, candidate, published_at: history.publication(candidate, entry))
          next unless identities.add?(release.identity)

          first_seen = @observations.first_seen(release, now: @now) unless release.published_at
          assessment = @advisories.assess(release:, installed: baseline)
          decision = Policy.new(compare_builds: BuildOrder, delays: @config.delays(package))
                           .evaluate(release:, installed: baseline, now: @now, security: assessment.evidence,
                                     first_seen:)
          dependencies = candidate.runtime_dependencies.map do |row|
            RuntimeRequirement.new(package: InstalledInventory.package(row.fetch("full_name")))
          end
          @domains[package] ||= []
          @domains[package] << Option.new(release:, decision:, dependencies:, compatibility_version: nil,
                                          retained: false)
          @prepared[release.identity] = candidate
          @decisions << { package: package.to_h, build: release.build.to_h, identity: release.identity,
                          decision: decision.to_h,
                          security: { coverage: assessment.coverage, evidence: assessment.evidence.to_h,
                                      advisories: [] } }
          next unless decision.eligible?

          dependencies.each do |requirement|
            pending << requirement.package unless @domains.fetch(requirement.package, []).any?(&:retained)
          end
        rescue GitHub::API::RateLimitExceededError, GitHub::API::AuthenticationFailedError, GitHub::API::MissingAuthenticationError
          raise
        rescue StandardError => e
          record_error(package, "prepare_tap_candidate", e, commit: entry.commit)
        end
      rescue StandardError => e
        record_error(package, "discover_tap_history", e)
      end

      def possible_advance?(tag, baseline, current_scheme)
        return true unless baseline && current_scheme == baseline.build.scheme

        # A trailing integer may be an upstream version or an OCI rebuild.
        # Considering both interpretations only adds metadata work; discarding
        # one could hide a real candidate before its index disambiguates it.
        versions = [tag, tag.sub(/-[0-9]+\z/, "")].uniq.map { |value| PkgVersion.parse(value) }
        before = PkgVersion.new(Version.new(baseline.build.version), baseline.build.revision)
        versions.any? { |version| version >= before }
      end

      def metadata_advances?(metadata, baseline, current_scheme, scheme_floor)
        return true unless baseline

        version_ordered = current_scheme == baseline.build.scheme ||
                          (scheme_floor && metadata.latest_publication && metadata.latest_publication < scheme_floor)
        return true unless version_ordered

        before = PkgVersion.new(Version.new(baseline.build.version), baseline.build.revision)
        comparison = PkgVersion.parse(metadata.pkg_version) <=> before
        if comparison.zero? && baseline.build.rebuild.nil?
          return false if metadata.rebuild.zero?

          raise UnknownInstalledBuild, unknown_build_reason(metadata.name, metadata.pkg_version, metadata.rebuild)
        end
        comparison.positive? || (comparison.zero? && metadata.rebuild > baseline.build.rebuild)
      end

      # Bottles publish as their recipe changes merge, and Homebrew's audit
      # forbids lowering a formula's version scheme. A bottle published before
      # a verified build of at most the installed scheme therefore carries at
      # most that scheme too, and ordinary version order decides whether it
      # advances. Without this bound a scheme change prepares the package's
      # whole history, and bottles older than Homebrew's attestations fail
      # verification on every run.
      def next_scheme_floor(floor, candidate, metadata, baseline)
        unless baseline && metadata.published_at && candidate.formula.version_scheme <= baseline.build.scheme
          return floor
        end

        [floor, metadata.published_at].compact.max
      end

      # Preparing downloads and attests a bottle, the costliest step of a run,
      # and most candidates are still cooling down. Policy#unverified_cooldown
      # holds those from registry metadata alone, and the run that could select
      # one prepares it. Only version-ordered history qualifies: across a scheme
      # change, ordering needs each recipe's own scheme.
      # A command that records the deferral and reports whether it made one,
      # not a question, so it keeps a command's name.
      def defer(package, metadata, baseline, current) # rubocop:disable Naming/PredicateMethod
        return false unless baseline && current.fetch("version_scheme") == baseline.build.scheme

        version = PkgVersion.parse(metadata.pkg_version)
        build = Build.new(version: version.version.to_s, revision: version.revision, rebuild: metadata.rebuild,
                          scheme: baseline.build.scheme)
        CurrentFormula.verify_candidate!(current, build, log: @log)
        policy = Policy.new(compare_builds: BuildOrder, delays: @config.delays(package))
        decision = policy.unverified_cooldown(build:, installed: baseline, published_at: metadata.published_at,
                                              publication_source: metadata.published_at && :platform_manifest,
                                              now: @now, security: installed_security(package, baseline))
        return false unless decision

        record_deferral(package, build:, identity: metadata.platform_sha256, decision:)
        true
      end

      def record_deferral(package, build:, identity:, decision:)
        @decisions << { package: package.to_h, build: build.to_h, identity:,
                        decision: decision.to_h, security: { coverage: :not_assessed } }
      end

      def installed_security(package, baseline)
        @installed_security[package] ||= begin
          formula = @inventory.records[package]&.retained&.formula if package.kind == :formula
          patches = formula ? Advisories.patch_identifiers(formula) : []
          release = @domains.fetch(package).find(&:retained).release
          @advisories.assess(release:, installed: baseline, candidate_patches: patches,
                             installed_patches: patches).evidence
        end
      end

      def prepare(metadata)
        candidate = Executor::Candidate.new("name" => metadata.name, "version" => metadata.pkg_version,
                                            "index_sha256" => metadata.index_sha256, "rebuild" => metadata.rebuild,
                                            "platform" => metadata.platform).prepare(allow_hooks: true)
        unless candidate.bottle.resource.checksum.hexdigest == metadata.bottle_sha256 &&
               candidate.runtime_dependencies == metadata.runtime_dependencies
          raise Executor::Refused, "Prepared artifact differs from discovered metadata"
        end

        candidate
      end

      def evaluate(package, candidate, metadata, baseline, current)
        formula = candidate.formula
        release = CandidateEvidence.release(package, candidate, metadata)
        CurrentFormula.verify_candidate!(current, release.build, log: @log)
        first_seen = @observations.first_seen(release, now: @now) unless metadata.published_at
        installed_formula = @inventory.records[package]&.retained&.formula
        installed_patches = installed_formula ? Advisories.patch_identifiers(installed_formula) : []
        assessment = @advisories.assess(release:, installed: baseline,
                                        candidate_patches: Advisories.patch_identifiers(formula), installed_patches:)
        policy = Policy.new(compare_builds: BuildOrder, delays: @config.delays(package))
        decision = policy.evaluate(release:, installed: baseline, now: @now, security: assessment.evidence, first_seen:)
        @decisions << { package: package.to_h, build: release.build.to_h, identity: release.identity,
                        decision: decision.to_h,
                        security: { coverage: assessment.coverage, evidence: assessment.evidence.to_h,
                                    advisories: assessment.advisories.map(&:to_h) } }
        Option.new(release:, decision:, dependencies: InstalledInventory.requirements(candidate.runtime_dependencies),
                   compatibility_version: candidate.compatibility_version, retained: false)
      end

      def record_error(package, operation, error, **context)
        details = { operation:, package: package.to_h, error: error.message, error_class: error.class.name,
                    backtrace: error.backtrace, recovery: Executor::Recovery.commands("#{package.tap}/#{package.name}", kind: package.kind.to_s), **context }
        @errors << details
        @log.call(**details)
      end
    end
  end
end
