# frozen_string_literal: true

# Build the plan from installed inventory, discovery, and solver decisions.

require_relative "config"
require_relative "runtime_scope"
require_relative "homebrew/scope"
require_relative "homebrew/discovery"
require_relative "homebrew/advisories"

module BrewCooldown
  class Planning
    attr_reader :inventory, :discovery, :resolutions

    def initialize(config:, scope:, now:, log:, state_directory:)
      @config = config
      @scope = scope
      @now = now
      @log = log
      @state_directory = state_directory
    end

    # Phase events mark the steps that log nothing of their own, so a run's
    # timeline can attribute every stretch of it.
    def call
      @log.call(operation: "phase", phase: "read_inventory")
      @inventory = HomebrewAdapter::InstalledInventory.capture(log: @log)
      entries = HomebrewAdapter::Scope.read(@scope, installed: inventory.records.keys)
      scope_results = entries.map { |entry| resolve_entry(entry, inventory) }
      roots = scope_results.filter_map { |entry| entry[:package] if %i[selected pinned].include?(entry[:status]) }.uniq
      dependencies = RuntimeScope.expand(roots:, dependencies: inventory.records.transform_values(&:dependencies))
      dependencies.each do |package, required_by|
        next if scope_results.any? { |entry| entry[:package] == package }

        entry = HomebrewAdapter::ScopeEntry.new(kind: package.kind, name: "#{package.tap}/#{package.name}", options: {})
        result = resolve_entry(entry, inventory).merge(origin: :runtime_dependency,
                                                       required_by: required_by.map(&:to_h))
        if result[:status] == :missing
          result[:reason] =
            "Required runtime dependency is absent from readable installed inventory"
        end
        result[:reason] ||= "Runtime dependency of #{required_by.map do |consumer|
          "#{consumer.kind}:#{consumer.tap}/#{consumer.name}"
        end.join(", ")}"
        scope_results << result
        roots << package if %i[selected pinned].include?(result[:status])
      end
      errors = inventory.errors.dup
      errors.concat(scope_results.select do |entry|
        %i[missing unsupported_executor ambiguous].include?(entry[:status])
      end)
      advisory = HomebrewAdapter::Advisories.refresh(now: @now, log: @log)
      observations = Observations.new(@state_directory, prefix: HOMEBREW_PREFIX)
      @log.call(operation: "phase", phase: "discover")
      @discovery = HomebrewAdapter::Discovery.new(inventory:, config: @config, advisories: advisory,
                                                  observations:, now: @now, log: @log).collect(roots)
      errors.concat(discovery.errors)
      scope_results.each do |entry|
        reason = discovery.self_managed[entry[:package]]
        next unless reason

        entry.merge!(status: :self_managed, reason:,
                     recorded_version: inventory.records.fetch(entry.fetch(:package)).installed.build.version)
      end
      assessment_roots = roots.dup
      roots -= discovery.self_managed.keys
      planner = Planner.new(compare_builds: HomebrewAdapter::BuildOrder, compatible: HomebrewAdapter::Compatibility,
                            max_assignments: @config.max_assignments)
      @log.call(operation: "phase", phase: "resolve")
      @resolutions = planner.plan(domains: discovery.domains, roots:)
      errors.concat(resolutions.filter_map do |resolution|
        case resolution.status
        when :resolution_limit
          { operation: "resolve", error: resolution.reason, roots: resolution.roots.map(&:to_h),
            attempts: resolution.attempts }
        when :no_compatible_solution
          { operation: "resolve", error: resolution.reason }
        end
      end)
      warnings = []
      @log.call(operation: "phase", phase: "assess_installed")
      installed_security = assessment_roots.map do |package|
        baseline = inventory.records.fetch(package).installed
        retained = discovery.domains.fetch(package).find(&:retained)
        formula = package.kind == :formula ? inventory.records.fetch(package).retained&.formula : nil
        patches = formula ? HomebrewAdapter::Advisories.patch_identifiers(formula) : []
        assessment = advisory.assess(release: retained.release, installed: baseline,
                                     candidate_patches: patches, installed_patches: patches)
        selected = resolutions.filter_map { |result| result.selected[package] }.first
        candidates = discovery.domains.fetch(package).reject(&:retained)
        if (finding = Planning.security_finding(package:, assessment:, selected:, candidates:))
          (finding.key?(:warning) ? warnings : errors) << finding
        end
        { package: package.to_h, pinned: baseline.pinned, coverage: assessment.coverage,
          evidence: assessment.evidence.to_h, diagnostics: assessment.diagnostics }
      end
      @log.call(operation: "phase", phase: "recheck_inventory")
      current = HomebrewAdapter::InstalledInventory.capture(log: @log)
      if current.fingerprint != inventory.fingerprint
        errors << { operation: "inventory_drift",
                    error: "Installed state changed during planning; rerun after package operations finish",
                    changes: Executor::Inventory.differences(inventory.fingerprint, current.fingerprint),
                    recovery: roots.to_h do |package|
                      name = "#{package.tap}/#{package.name}"
                      ["#{package.kind}/#{name}", Executor::Recovery.commands(name, kind: package.kind.to_s)]
                    end }
      end
      errors.concat(current.errors)
      {
        schema: 1, command: "plan", status: errors.empty? ? "assessed" : "incomplete", evaluated_at: @now.iso8601,
        prefix: HOMEBREW_PREFIX.to_s, configuration_digest: @config.digest,
        inventory_digest: Digest::SHA256.hexdigest(JSON.generate(inventory.fingerprint)),
        scope: scope_results.map { |entry| entry.merge(package: entry[:package]&.to_h) },
        components: resolutions.map { |resolution| render_resolution(resolution) },
        candidates: discovery.decisions, installed_security:, diagnostics: discovery.diagnostics, warnings:, errors:
      }
    end

    # No run can install a fix nobody has published, so failing on one only
    # hides the run's other results until upstream ships it; it is reported
    # instead. Any other candidate state is a fix the plan did not take, or a
    # release whose advisory evidence was never reached, and stays an error.
    def self.security_finding(package:, assessment:, selected:, candidates:)
      return unless assessment.evidence.installed_affected && (!selected || selected.retained)

      unless candidates.all? { |option| option.decision.status == :affected }
        return { operation: "security", package: package.to_h,
                 error: "Installed version has known advisory evidence without an actionable selected upgrade" }
      end

      advisories = assessment.advisories.select { |entry| entry.installed_state == :affected }.map(&:id).uniq
      { operation: "security", status: "unfixed_advisory", package: package.to_h, advisories:,
        warning: "Installed version is affected by #{advisories.join(", ")}, and no published candidate fixes it yet" }
    end

    private

    def resolve_entry(entry, inventory)
      unless %i[formula cask].include?(entry.kind)
        return { requested: entry.name, kind: entry.kind, status: :outside_scope,
                 reason: "This Brewfile entry does not name a Homebrew package" }
      end
      if entry.name.include?("/")
        package = HomebrewAdapter::InstalledInventory.package(entry.name, kind: entry.kind)
        matches = inventory.records.keys.select { |installed| installed == package }
      else
        matches = inventory.records.keys.select do |installed|
          installed.kind == entry.kind && installed.name == entry.name
        end
        if matches.empty? && entry.kind == :formula
          opt = HOMEBREW_PREFIX/"opt"/entry.name
          if opt.symlink? && opt.exist?
            canonical_name = opt.realpath.parent.basename.to_s
            matches = inventory.records.keys.select do |installed|
              installed.kind == :formula && installed.name == canonical_name
            end
          end
        end
        default_tap = entry.kind == :cask ? "homebrew/cask" : "homebrew/core"
        package = matches.first ||
                  HomebrewAdapter::InstalledInventory.package(entry.name, kind: entry.kind, default_tap:)
      end
      status, reason = if matches.length > 1
                         [:ambiguous, "More than one installed package matches this name; qualify the tap"]
                       elsif matches.empty?
                         [:missing, "Root package is not installed; scope does not install missing roots"]
                       elsif inventory.records.fetch(package).installed.pinned
                         [:pinned, "Explicit Homebrew pin"]
                       elsif !executable?(package)
                         [:unsupported_executor,
                          "Historical execution needs a supported package type and an explicitly trusted tap " \
                          "(trusted_taps)"]
                       else
                         [:selected, nil]
                       end
      { requested: entry.name, package:, status:, reason: }
    end

    # Historical execution supports core and trusted-tap formulae and core casks.
    def executable?(package)
      if package.kind == :formula
        package.tap == "homebrew/core" || @config.trusted_tap?(package.tap)
      else
        package.kind == :cask && package.tap == "homebrew/cask"
      end
    end

    def render_resolution(resolution)
      { roots: resolution.roots.map(&:to_h), status: resolution.status, reason: resolution.reason,
        attempts: resolution.attempts, rejected_options: resolution.rejected_options,
        selected: resolution.selected.map do |package, option|
          { package: package.to_h, build: option.release.build.to_h, identity: option.release.identity,
            operation: option.retained ? "retain" : "upgrade", decision: option.decision.to_h }
        end }
    end
  end
end
