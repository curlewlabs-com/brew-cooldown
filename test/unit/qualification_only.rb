# frozen_string_literal: true

require "json"
require "open3"

# The Homebrew release workflow publishes an immutable release, with no one
# reviewing it, for any commit script/qualification-only passes. A comparison
# it wrongly passes would ship a change in what runs under notes that say only
# Homebrew moved.
#
# The fixtures are GitHub's compare responses for this repository, retrieved on
# 2026-12-29 and trimmed with jq to the fields the script reads; the patches of
# files other than the record are dropped.
project = File.expand_path("../..", __dir__)
script = File.join(project, "script/qualification-only")
fixtures = File.join(project, "test/fixtures/release_comparisons")

def verdict(script, fixture)
  judge(script, File.read(fixture))
end

def judge(script, comparison)
  output, status = Open3.capture2(script, stdin_data: comparison)
  [status.success?, output.strip]
end

# v0.5.8...6850842: the Homebrew 7.0.23 qualification, released as v0.5.9.
released, reason = verdict(script, File.join(fixtures, "qualification_only.json"))
raise "The record alone was refused: #{reason}" unless released

# v0.5.5...8e4dffc: the Homebrew 7.0.21 qualification after a CI pin bump,
# released as v0.5.6 with qualification-only notes. A workflow is not what runs.
released, reason = verdict(script, File.join(fixtures, "qualification_beside_ci_pin.json"))
raise "A CI pin bump beside the record was counted as a change in what runs: #{reason}" unless released

# v0.5.7...v0.5.8: cask discovery changes in lib/, a release that needed notes
# of its own.
released, reason = verdict(script, File.join(fixtures, "code_change.json"))
raise "A change under lib/ passed as qualification-only" if released
raise "The refusal did not name the lib/ changes: #{reason}" unless reason.include?("lib/brew_cooldown/policy.rb")

# The two ways a predicate that only looked for the record would go wrong, made
# from the 7.0.23 comparison: the move beside a change in what runs, and a
# +1/-1 edit to another line of the record.
recorded = JSON.parse(File.read(File.join(fixtures, "qualification_only.json")))
beside_code = JSON.parse(JSON.generate(recorded))
beside_code["files"] << { "filename" => "lib/brew_cooldown/policy.rb", "status" => "modified",
                          "additions" => 1, "deletions" => 1 }
released, reason = judge(script, JSON.generate(beside_code))
raise "The record beside a change under lib/ passed as qualification-only" if released
raise "The refusal did not name the lib/ change: #{reason}" unless reason.include?("lib/brew_cooldown/policy.rb")

other_line = JSON.parse(JSON.generate(recorded))
record = other_line["files"].first
record["patch"] = record["patch"].sub(/^-  QUALIFIED_HOMEBREW_COMMIT = .*$/, "-  # executor enforces.")
                                 .sub(/^\+  QUALIFIED_HOMEBREW_COMMIT = .*$/, "+  # executor enforces it.")
original = recorded["files"].first["patch"]
raise "The record's patch lost the lines this case replaces" if record["patch"] == original

released, reason = judge(script, JSON.generate(other_line))
raise "An edit to another line of the record passed as qualification-only" if released
raise "The refusal did not name the record: #{reason}" unless reason.include?("changes more than QUALIFIED_")

# A comparison that arrives empty proves nothing, so it must not read as one
# with nothing to object to.
released, reason = judge(script, "")
raise "An empty comparison passed as qualification-only" if released
raise "The refusal did not say the comparison was unreadable: #{reason}" unless reason.include?("could not be read")

# v0.5.8...v0.5.7: the tag is ahead of the commit, so the files list nothing
# the commit added.
released, = verdict(script, File.join(fixtures, "tag_ahead_of_commit.json"))
raise "A commit behind the tag passed as qualification-only" if released

puts "PASS: only a move of the qualified Homebrew commit in what runs releases by itself"
