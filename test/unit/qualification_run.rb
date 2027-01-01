# frozen_string_literal: true

require "json"
require "open3"

# The Homebrew release workflow reruns the failed jobs of whatever run
# script/qualification-run picks for a proposal. A run it wrongly picks would
# be rerun for someone else: another pull request's, a fork's, or a manual
# dispatch someone started on purpose.
#
# The fixture is GitHub's list of Qualify runs on the Homebrew 7.0.25
# proposal's head, retrieved on 2027-01-01 and trimmed with jq to the fields
# the scripts read.
project = File.expand_path("../..", __dir__)
script = File.join(project, "script/qualification-run")
repository = "curlewlabs-com/brew-cooldown"
branch = "homebrew/7.0.25"
recorded = JSON.parse(File.read(File.join(project, "test/fixtures/qualify_runs.json")))
own = recorded["workflow_runs"].first

def pick(script, repository, branch, runs)
  output, status = Open3.capture2(script, repository, branch, stdin_data: JSON.generate(runs))
  raise "script/qualification-run failed" unless status.success?

  output.strip.empty? ? nil : JSON.parse(output)
end

def newer(run, id, changes)
  run.merge("id" => id, "created_at" => "2027-01-01T00:00:00Z").merge(changes)
end

picked = pick(script, repository, branch, recorded)
raise "The proposal's own run was not picked" unless picked && picked["id"] == own["id"]

# Each of these shares the proposal's head and is newer than its run, so a
# pick by head or by age alone would take it.
strangers = {
  "another branch of this repository" => { "head_branch" => "fix/homebrew-7.0.25" },
  "a fork's branch of the same name" => { "head_repository" => { "full_name" => "someone/brew-cooldown" } },
  "a manual dispatch" => { "event" => "workflow_dispatch" }
}
strangers.each_with_index do |(what, changes), index|
  runs = { "workflow_runs" => recorded["workflow_runs"] + [newer(own, index + 1, changes)] }
  picked = pick(script, repository, branch, runs)
  raise "The run of #{what} was picked over the proposal's own" unless picked && picked["id"] == own["id"]
end

# Of the proposal's own runs, a push's newer one is the one that counts.
runs = { "workflow_runs" => recorded["workflow_runs"] + [newer(own, 99, {})] }
picked = pick(script, repository, branch, runs)
raise "An older run of the proposal was picked over its newest" unless picked && picked["id"] == 99

# A head with no run of the proposal's own has nothing to rerun.
only_strangers = { "workflow_runs" => [newer(own, 1, "event" => "workflow_dispatch")] }
raise "A run was picked where the proposal has none" unless pick(script, repository, branch, only_strangers).nil?

puts "PASS: only the proposal's own newest pull request run is picked for a rerun"
