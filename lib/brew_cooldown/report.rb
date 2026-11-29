# frozen_string_literal: true

# Render command results for the terminal and JSON output.

require "time"
require_relative "explanation"

module BrewCooldown
  module Report
    def self.print_explanation(result, output)
      explanation = result.fetch(:explanation)
      output.puts("Explanation for #{explanation.fetch(:requested)}: #{explanation.fetch(:status)}")
      output.puts(explanation[:reason]) if explanation[:reason]
      package = explanation[:package]
      if (baseline = explanation[:installed])
        build = baseline.fetch(:build).to_h
        label = explanation[:version_source] == :homebrew_receipt ? "Homebrew-recorded version" : "Installed"
        output.puts("#{label}: #{build.fetch(:version)} " \
                    "(revision #{build.fetch(:revision)}, rebuild #{build[:rebuild] || "unknown"})")
      end
      result.fetch(:candidates).select { |entry| entry.fetch(:package) == package }.each do |candidate|
        decision = candidate.fetch(:decision)
        output.puts("Candidate #{candidate.fetch(:build).fetch(:version)} [#{candidate.fetch(:identity)}]: " \
                    "#{decision.fetch(:status)} - #{decision.fetch(:reason)}")
        output.puts("  Cooldown class: #{decision[:delay_kind]}; age source: #{decision[:age_source]}")
        output.puts("  Eligible at: #{decision[:eligible_at].getutc.iso8601}") if decision[:eligible_at]
        fixes = decision.fetch(:fixed_advisories)
        output.puts("  Fixed advisories: #{fixes.join(", ")}") unless fixes.empty?
        output.puts("  Security coverage: #{candidate.fetch(:security).fetch(:coverage)}")
      end
      components = result.fetch(:components).select do |component|
        component.fetch(:roots).include?(package) || component.fetch(:selected).any? do |entry|
          entry.fetch(:package) == package
        end
      end
      components.each do |component|
        reason = component[:reason] ? " - #{component[:reason]}" : ""
        output.puts("Dependency component: #{component.fetch(:status)}#{reason}")
      end
      identities = components.flat_map { |component| component.fetch(:rejected_options).keys }
      # Preserve errors for the full assessment even when narrowing its display;
      # unrelated failures must not become successful package explanations.
      focused = result.merge(
        scope: result.fetch(:scope).select { |entry| package && entry[:package] == package },
        components:,
        candidates: result.fetch(:candidates).select { |entry| identities.include?(entry.fetch(:identity)) },
        installed_security: result.fetch(:installed_security).select { |entry| entry.fetch(:package) == package },
        diagnostics: Array(result[:diagnostics]).select { |entry| !entry[:package] || entry[:package] == package },
        warnings: Array(result[:warnings]).select { |entry| entry[:package] == package }
      )
      print_human(focused, output, heading: "Scope assessment")
    end

    def self.print_upgrade(result, output)
      if result[:scope]
        print_human(result, output, heading: "Homebrew cooldown upgrade", show_proposals: false)
      else
        output.puts("Homebrew cooldown upgrade: #{result.fetch(:status)}")
      end
      Array(result[:execution]).each do |component|
        output.puts("Component: #{component.fetch("status")}")
        # A component reuses the journal's operation layout. Its status line
        # is already printed, and a completed upgrade is not a recovery.
        print_recovery(component.transform_keys(&:to_sym), output, heading: nil)
        component.fetch("recovery", {}).each_value do |choices|
          choices.each { |choice| output.puts("#{choice.fetch("purpose")}:\n  #{choice.fetch("command")}") }
        end
      end
      Array(result[:errors]).each { |error| output.puts(error_line(error)) } unless result[:scope]
      if Array(result[:execution]).any? do |component|
        component["status"] != "completed"
      end || result[:status] == "needs_reconciliation"
        output.puts("Inspect unfinished work with brew-cooldown recover.")
      end
    end

    def self.print_recovery(result, output, heading: "Homebrew cooldown recovery")
      output.puts("#{heading}: #{result.fetch(:status)}") if heading
      output.puts(result[:message]) if result[:message]
      output.puts("Error: #{result[:error]}") if result[:error]
      output.puts("Journal: #{result[:journal]}") if result[:journal]
      Array(result[:journals]).each { |path| output.puts("Journal: #{path}") }
      Array(result[:unverified]).each { |message| output.puts("Unverified: #{message}") }
      Array(result[:drift] || result[:changes]).each do |change|
        output.puts("Changed #{change.fetch("path")}: expected #{change["expected"].inspect}, " \
                    "observed #{change["observed"].inspect}")
      end
      Array(result[:operations]).each do |operation|
        output.puts("#{operation.fetch("kind", "formula")}/#{operation.fetch("name")} " \
                    "#{operation.fetch("version")}: #{operation.fetch("status")}")
        output.puts("  Previous keg: #{operation["previous_keg"]}") if operation["previous_keg"]
        output.puts("  Previous version: #{operation["previous_version"]}") if operation["previous_version"]
        output.puts("  Error: #{operation["error"]}") if operation["error"]
        Array(operation["recovery"]).each do |choice|
          output.puts("  #{choice.fetch("purpose")}:\n    #{choice.fetch("command")}")
        end
      end
      if (choice = result[:accept_current])
        output.puts("#{choice.fetch("purpose")}:\n  #{choice.fetch("command")}")
      end
    end

    def self.print_human(result, output, heading: "Homebrew cooldown plan", show_proposals: true)
      output.puts("#{heading}: #{result.fetch(:status)}")
      result.fetch(:scope).each do |entry|
        output.puts("#{entry.fetch(:requested)}: #{entry.fetch(:status)}#{" - #{entry[:reason]}" if entry[:reason]}")
        output.puts("  Homebrew-recorded version: #{entry[:recorded_version]}") if entry[:recorded_version]
      end
      result.fetch(:components).each do |component|
        component.fetch(:selected).each do |selection|
          next if !show_proposals || selection.fetch(:operation) == "retain"

          build = selection.fetch(:build)
          output.puts("Upgrade #{selection.fetch(:package).fetch(:name)} to #{build.fetch(:version)} " \
                      "(revision #{build.fetch(:revision)}, rebuild #{build.fetch(:rebuild)}): " \
                      "#{selection.fetch(:decision).fetch(:reason)}")
        end
        component.fetch(:rejected_options).each do |identity, reason|
          candidate = result.fetch(:candidates).find { |entry| entry.fetch(:identity) == identity }
          label = if candidate
                    "#{candidate.fetch(:package).fetch(:name)} #{candidate.fetch(:build).fetch(:version)}"
                  else
                    identity
                  end
          output.puts("#{label}: #{reason}")
        end
      end
      held = result.fetch(:candidates).reject do |entry|
        %i[eligible security_fix].include?(entry.fetch(:decision).fetch(:status))
      end
      held.each do |entry|
        decision = entry.fetch(:decision)
        output.puts("#{entry.fetch(:package).fetch(:name)} #{entry.fetch(:build).fetch(:version)}: " \
                    "#{decision.fetch(:reason)}" \
                    "#{" (eligible #{decision[:eligible_at].utc.iso8601})" if decision[:eligible_at]}")
      end
      result.fetch(:installed_security).each do |assessment|
        output.puts("Security coverage for #{assessment.fetch(:package).fetch(:name)}: #{assessment.fetch(:coverage)}")
      end
      diagnostics = Array(result[:diagnostics])
      # Homebrew records no installed bottle rebuild, so every package sitting
      # on a version it has since rebuilt reports this in the same assessment.
      # The entries differ only in the package name, and printing each one with
      # its repair commands left the rest of the report outnumbered. Name them
      # together instead; `explain PACKAGE` narrows to a single entry and still
      # renders it in full, and the JSON diagnostics stay one per package.
      unknown_rebuild = diagnostics.select { |entry| entry[:status] == "unknown_installed_build" }
      names = unknown_rebuild.filter_map { |entry| entry.dig(:package, :name) }.sort
      # A summary that cannot name every package it stands for would say less
      # than the entries it replaces, so that case keeps rendering them singly.
      summarize = names.length > 1 && names.length == unknown_rebuild.length
      diagnostics.each do |entry|
        next if summarize && entry[:status] == "unknown_installed_build"

        output.puts("Note: #{entry.fetch(:reason)}")
        Array(entry[:recovery]).each do |choice|
          output.puts("  #{choice.fetch("purpose")}:\n    #{choice.fetch("command")}")
        end
      end
      if summarize
        output.puts("Note: Homebrew does not record which bottle rebuild is installed, so no rebuild-only " \
                    "replacement is selected for #{names.join(", ")}")
        output.puts("  Inspect one package and its repair commands:\n    brew-cooldown explain #{names.first}")
      end
      Array(result[:warnings]).each { |entry| output.puts(error_line(entry, label: "Warning")) }
      result.fetch(:errors).each do |entry|
        output.puts(error_line(entry))
        recoveries = entry[:recovery]
        recoveries = recoveries.values.flatten if recoveries.is_a?(Hash)
        Array(recoveries).each do |recovery|
          next unless recovery.is_a?(Hash) && recovery["command"]

          output.puts("  #{recovery.fetch("purpose")}:\n    #{recovery.fetch("command")}")
        end
      end
    end

    # Warnings and errors print after every per-package line, so they are what
    # the end of a report or a captured log tail shows. Each must name the
    # package it is about, or that tail cannot be acted on without the full
    # report. A scope entry is named as its scope line names it; a candidate
    # error also carries the tag that failed, since several releases of one
    # package can fail the same way.
    def self.error_line(entry, label: "Error")
      if (roots = entry[:roots])
        names = roots.map { |root| Explanation.canonical(root) }
        return "#{label}: #{entry.fetch(:error)} (assignments attempted: #{entry.fetch(:attempts)}; " \
               "roots: #{names.join(", ")})"
      end

      package = entry[:package]
      name = entry[:requested] || case package
                                  when String then package
                                  when Hash, Data then package.to_h[:name]
                                  end
      message = entry[:error] || entry[:warning] || entry[:reason]
      name ? "#{label}: #{[name, entry[:tag]].compact.join(" ")}: #{message}" : "#{label}: #{message}"
    end

    def self.json_value(value)
      case value
      when Time then value.getutc.iso8601(9)
      when Data then json_value(value.to_h)
      when Hash then value.transform_values { |entry| json_value(entry) }
      when Array then value.map { |entry| json_value(entry) }
      else value
      end
    end
  end
end
