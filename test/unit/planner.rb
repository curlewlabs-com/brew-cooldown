# frozen_string_literal: true

require "digest"
require "time"
require_relative "../../lib/brew_cooldown/planner"
require_relative "../../lib/brew_cooldown/homebrew/build_order"
require_relative "../../lib/brew_cooldown/homebrew/compatibility"

def package(name)
  BrewCooldown::PackageId.new(kind: :formula, tap: "homebrew/core", name:)
end

def build(version, revision: 0)
  BrewCooldown::Build.new(version:, revision:, rebuild: 0, scheme: 0)
end

def requirement(name, version, cohort: nil, revision: 0)
  BrewCooldown::Requirement.new(package: package(name), build: build(version, revision:), compatibility_version: cohort)
end

def option(name, version, retained: false, dependencies: [], cohort: nil, status: :eligible,
           eligible_at: Time.iso8601("2026-09-01T00:00:00Z"), revision: 0)
  release = BrewCooldown::Release.new(package: package(name), build: build(version, revision:),
                                      identity: Digest::SHA256.hexdigest([name, version, revision, retained].join(":")),
                                      verified: true, published_at: nil, publication_source: nil)
  decision = BrewCooldown::Decision.new(status:, reason: "test decision", eligible_at:, delay_kind: :patch,
                                        age_source: :first_observation, fixed_advisories: [])
  BrewCooldown::Option.new(release:, decision:, dependencies:, compatibility_version: cohort, retained:)
end

def planner(budget: 100_000)
  BrewCooldown::Planner.new(compare_builds: BrewCooldown::HomebrewAdapter::BuildOrder, compatible: BrewCooldown::HomebrewAdapter::Compatibility,
                            max_assignments: budget)
end

def resolve(options, roots:, budget: 100_000)
  planner(budget:).plan(domains: options.group_by { |entry| entry.release.package }, roots: roots.map do |name|
    package(name)
  end)
end

def assert_version(result, name, version)
  actual = result.selected.fetch(package(name)).release.build.version
  raise "#{name}: expected #{version}, got #{actual}" unless actual == version
end

base_root = option("app", "1.0.0", retained: true, dependencies: [requirement("library", "1.0.0")])
base_library = option("library", "1.0.0", retained: true)
old_root = option("app", "1.0.1", dependencies: [requirement("library", "1.0.1")])
new_root = option("app", "1.0.2", dependencies: [requirement("library", "1.0.2")])
old_library = option("library", "1.0.1")
young_library = option("library", "1.0.2", status: :cooldown)

# Recipe-only changes share the package version but have independent clocks.
# Among mature recipes, publication order wins over arbitrary digest order.
earlier = old_root.with(dependencies: [],
                        release: old_root.release.with(identity: "a" * 64,
                                                       published_at: Time.iso8601("2026-08-01T00:00:00Z")))
later = earlier.with(release: earlier.release.with(identity: "f" * 64,
                                                   published_at: Time.iso8601("2026-08-02T00:00:00Z")))
result = resolve([base_root.with(dependencies: []), earlier, later], roots: ["app"]).first
unless result.selected.fetch(package("app")).release.identity == later.release.identity
  raise "Newest eligible recipe was not selected"
end

# Runtime package presence cannot override another consumer's bottle contract.
runtime_root = old_root.with(dependencies: [BrewCooldown::RuntimeRequirement.new(package: package("library"))])
result = resolve([base_root.with(dependencies: []), runtime_root], roots: ["app"]).first
raise "A missing cask runtime dependency became optional" unless result.status == :unchanged

result = resolve([base_root, base_library, runtime_root, old_library], roots: ["app"]).first
assert_version(result, "app", "1.0.1")
assert_version(result, "library", "1.0.0")
runtime_dependency = BrewCooldown::RuntimeRequirement.new(package: package("library"))
runtime_consumer = option("runtime-consumer", "1.0.0", retained: true, dependencies: [runtime_dependency])
bottle_consumer = option("bottle-consumer", "1.0.0", retained: true, dependencies: [requirement("library", "1.0.0")])
result = resolve([base_library, old_library, runtime_consumer, bottle_consumer], roots: ["library"]).first
assert_version(result, "library", "1.0.0")

# A newer root cannot strand an older eligible dependency closure.
result = resolve([base_root, base_library, old_root, new_root, old_library, young_library], roots: ["app"]).fetch(0)
raise "Historical closure did not resolve" unless result.status == :resolved

assert_version(result, "app", "1.0.1")
assert_version(result, "library", "1.0.1")
unless result.rejected_options.fetch(new_root.release.identity).include?("library")
  raise "Rejected newest candidate lacks explanation"
end

# An unavailable optional dependency must not become a mandatory graph node
# after the solver falls back to a candidate that never needed it.
optional = option("app", "1.0.3", dependencies: [requirement("missing", "1.0.0")])
result = resolve([base_root, base_library, old_root, old_library, optional], roots: ["app"]).fetch(0)
assert_version(result, "app", "1.0.1")
raise "Unused absent dependency selected" if result.selected.key?(package("missing"))

# Missing upper ABI evidence protects a fixed consumer outside the root scope.
consumer = option("outside", "5.0.0", retained: true, dependencies: [requirement("library", "1.0.0")])
result = resolve([base_root, base_library, old_root, old_library, consumer], roots: ["app"]).fetch(0)
raise "Incompatible shared dependency changed" unless result.status == :unchanged

assert_version(result, "outside", "5.0.0")

# Matching native compatibility cohorts allow a dependency to advance while
# the consumer remains fixed; a minimum version alone is insufficient.
consumer = consumer.with(dependencies: [requirement("library", "1.0.0", cohort: 1)])
result = resolve([base_root, base_library, old_root, old_library.with(compatibility_version: 1), consumer],
                 roots: ["app"]).fetch(0)
assert_version(result, "app", "1.0.1")
assert_version(result, "outside", "5.0.0")

# A retained dependency at the recorded package version satisfies Homebrew's
# native requirement without claiming to know its installed bottle rebuild.
unknown_build = base_library.release.build.with(rebuild: nil)
unknown_library = base_library.with(release: base_library.release.with(build: unknown_build))
exact_root = old_root.with(dependencies: [requirement("library", "1.0.0")])
result = resolve([base_root, unknown_library, exact_root], roots: ["app"]).fetch(0)
assert_version(result, "app", "1.0.1")
zero_required = requirement("library", "1.0.0", cohort: 0)
unless BrewCooldown::HomebrewAdapter::Compatibility.call(zero_required,
                                                         unknown_library.with(compatibility_version: 0))
  raise "Explicit cohort lost to unknown rebuild"
end

# Native compatibility identifiers are explicit integers, not positive counts.
# Treating zero as absent would needlessly hold a compatible shared dependency.
zero_consumer = consumer.with(dependencies: [requirement("library", "1.0.0", cohort: 0)])
result = resolve([base_root, base_library, old_root, old_library.with(compatibility_version: 0), zero_consumer],
                 roots: ["app"]).fetch(0)
assert_version(result, "app", "1.0.1")
assert_version(result, "outside", "5.0.0")

# Among compatible dependencies, preserve the installed choice before doing
# unnecessary work simply because a newer compatible release exists.
cohort_root = old_root.with(dependencies: [requirement("library", "1.0.0", cohort: 1)])
result = resolve([base_root, base_library.with(compatibility_version: 1), cohort_root,
                  old_library.with(compatibility_version: 1)], roots: ["app"]).fetch(0)
assert_version(result, "app", "1.0.1")
assert_version(result, "library", "1.0.0")

# A cohort covers releases after the consumer's recorded build, never before.
# A node bottle built against simdutf 9.2.0_1 failed to load beside an
# installed 9.2.0 of the same cohort, whose revision lacked symbols it used.
installed_library = base_library.with(compatibility_version: 1)
rebuilt_library = option("library", "1.0.0", revision: 1, cohort: 1, status: :cooldown)
rebuilt_root = old_root.with(dependencies: [requirement("library", "1.0.0", cohort: 1, revision: 1)])
if BrewCooldown::HomebrewAdapter::Compatibility.call(rebuilt_root.dependencies.first, installed_library)
  raise "An older build of the cohort satisfied a consumer built with a later one"
end

result = resolve([base_root, installed_library, rebuilt_root, rebuilt_library], roots: ["app"]).fetch(0)
raise "Consumer advanced without the dependency build it records" unless result.status == :unchanged
unless result.rejected_options.fetch(rebuilt_root.release.identity).include?("compatible with 1.0.0 (revision 1)")
  raise "Rejected consumer does not name the dependency revision it needs"
end

eligible_rebuild = rebuilt_library.with(decision: rebuilt_library.decision.with(status: :eligible))
result = resolve([base_root, installed_library, rebuilt_root, eligible_rebuild], roots: ["app"]).fetch(0)
assert_version(result, "app", "1.0.1")
unless result.selected.fetch(package("library")).release.build.revision == 1
  raise "Recorded dependency build was not selected"
end

# An unrelated broken component must leave another root free to advance.
broken = option("broken", "2.0.0", dependencies: [requirement("absent", "2.0.0")])
independent = option("independent", "2.0.0")
results = resolve([broken, independent], roots: %w[broken independent])
raise "Independent components were coupled" unless results.map(&:status).sort == %i[no_compatible_solution
                                                                                    resolved].sort
raise "Missing dependency was hidden" unless results.find do |entry|
  entry.status == :no_compatible_solution
end.reason.include?("absent")

# Oldest eligible roots win shared-library tradeoffs. A security fix takes
# priority over that waiting order, without waiving the dependency's policy.
a_old = option("a", "1.0.0", retained: true, dependencies: [requirement("library", "1.0.0", cohort: 1)])
b_old = option("b", "1.0.0", retained: true, dependencies: [requirement("library", "1.0.0", cohort: 1)])
a_new = option("a", "1.0.1", dependencies: [requirement("library", "1.0.1")])
b_new = option("b", "1.0.1", dependencies: [requirement("library", "1.0.0")],
                             eligible_at: Time.iso8601("2026-08-01T00:00:00Z"))
choices = [a_old, b_old, a_new, b_new, base_library.with(compatibility_version: 1),
           old_library.with(compatibility_version: 1)]
result = resolve(choices, roots: %w[a b]).fetch(0)
assert_version(result, "b", "1.0.1")
assert_version(result, "a", "1.0.0")
result = resolve(choices.map do |entry|
  entry == a_new ? entry.with(decision: entry.decision.with(status: :security_fix)) : entry
end, roots: %w[a b]).fetch(0)
assert_version(result, "a", "1.0.1")
assert_version(result, "b", "1.0.0")
assert_version(result, "library", "1.0.1")

# A statically compatible cycle still lacks an executable dependency order.
cycle_a = option("cycle-a", "1.0.1", dependencies: [requirement("cycle-b", "1.0.1")])
cycle_b = option("cycle-b", "1.0.1", dependencies: [requirement("cycle-a", "1.0.1")])
result = resolve([cycle_a, cycle_b], roots: ["cycle-a"]).fetch(0)
unless result.status == :no_compatible_solution && result.reason.include?("circular")
  raise "Unexecutable cycle accepted"
end

# A shared library upgraded before its consumers is the installed shape that
# exhausted the budget: the consumer that cannot accept the new library comes
# last in priority order, so chronological backtracking retried every
# combination of the independent roots in between before revisiting the
# library. Forward checking rejects the library build when it is chosen.
early = Time.iso8601("2026-08-01T00:00:00Z")
late = Time.iso8601("2026-08-20T00:00:00Z")
shared_upgrade = option("shared-lib", "1.1.0", eligible_at: early)
shared_installed = option("shared-lib", "1.0.0", retained: true)
tools = (1..12).flat_map do |index|
  name = format("tool-%02d", index)
  edge = BrewCooldown::RuntimeRequirement.new(package: package("shared-lib"))
  [option(name, "1.0.1", dependencies: [edge], eligible_at: Time.iso8601("2026-08-10T00:00:00Z")),
   option(name, "1.0.0", retained: true, dependencies: [edge])]
end
holdout_installed = option("holdout", "1.0.0", retained: true, dependencies: [requirement("shared-lib", "1.0.0")])
holdout_upgrade = option("holdout", "1.0.1", eligible_at: late, dependencies: [requirement("shared-lib", "1.0.0")])
names = ["shared-lib", "holdout", *(1..12).map { |index| format("tool-%02d", index) }]
result = resolve([shared_upgrade, shared_installed, *tools, holdout_installed, holdout_upgrade],
                 roots: names, budget: 200).fetch(0)
unless result.status == :resolved
  raise "Library left without a compatible consumer exhausted the search: #{result.status}"
end

assert_version(result, "shared-lib", "1.0.0")
assert_version(result, "holdout", "1.0.1")
assert_version(result, "tool-12", "1.0.1")
reason = result.rejected_options.fetch(shared_upgrade.release.identity)
unless reason.include?("formula/homebrew/core/holdout 1.0.1 requires " \
                       "formula/homebrew/core/shared-lib compatible with 1.0.0 (revision 0)")
  raise "Rejected library build does not name the requirement it left unmet: #{reason}"
end

result = resolve([old_root, old_library], roots: ["app"], budget: 1).fetch(0)
raise "Search limit misreported as incompatibility" unless result.status == :resolution_limit
raise "Budget exposed a partial assignment" unless result.selected.empty?

# Formula and cask tokens do not connect merely because their names match.
cask = independent.with(release: independent.release.with(package: package("independent").with(kind: :cask)))
domains = [independent, cask].group_by { |entry| entry.release.package }
results = planner.plan(domains:, roots: domains.keys)
raise "Formula/cask namespaces collided" unless results.length == 2 && results.all? do |entry|
  entry.status == :resolved
end

puts "PASS: historical closure, shared consumers, backtracking, independent components and search limits"
