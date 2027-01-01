# frozen_string_literal: true

require "json"
require "open3"

# The Homebrew release workflow reruns a proposal's failed Qualify or CI jobs,
# with no one looking, whenever script/lost-runners passes the attempt. An
# attempt it wrongly passes would rerun a job that ran and failed until it
# happened to pass, and merge a Homebrew commit on that luck.
#
# The fixtures are real attempts of this repository's Qualify and CI runs,
# retrieved on 2027-01-01 and reduced by the same jq as
# script/merge-homebrew-release.
# Each verdict_check is the attempt's own qualified job, the newest qualified
# check on its head until a later attempt replaced it.
project = File.expand_path("../..", __dir__)
script = File.join(project, "script/lost-runners")
fixtures = File.join(project, "test/fixtures/qualify_attempts")

def judge(script, attempt)
  output, status = Open3.capture2(script, stdin_data: attempt)
  [status.success?, output.strip]
end

def fixture(fixtures, name)
  File.read(File.join(fixtures, "#{name}.json"))
end

# The Homebrew 7.0.25 qualification: every track ran except probes, which
# GitHub cancelled in the queue.
rerun, tracks = judge(script, fixture(fixtures, "lost_one_track"))
raise "A lone lost track was not rerun: #{tracks}" unless rerun
raise "The lost track was not named: #{tracks}" unless tracks == "probes"

# The Homebrew 7.0.24 qualification's first attempt lost twelve tracks.
rerun, tracks = judge(script, fixture(fixtures, "lost_many_tracks"))
raise "Twelve lost tracks were not rerun: #{tracks}" unless rerun
raise "Not every lost track was named: #{tracks}" unless tracks.split.length == 12

# The first Homebrew 7.0.22 proposal: tracks ran and failed against a Homebrew
# method that release removed, beside tracks that were lost. The failures are
# the evidence a person must read; a rerun would only repeat them.
rerun, reason = judge(script, fixture(fixtures, "lost_beside_failures"))
raise "Tracks that ran and failed were rerun beside lost ones" if rerun
raise "The refusal did not name a track that failed: #{reason}" unless reason.include?("interpreter (failure)")

# One track ran and failed on its own, on a rate-limited download.
rerun, reason = judge(script, fixture(fixtures, "ran_and_failed"))
raise "A track that ran and failed was rerun" if rerun
raise "The refusal did not name the track: #{reason}" unless reason.include?("brewfile (failure)")

# A newer push cancelled every queued track: they never had a runner, like a
# lost track, but the annotation says why, and the newer run is the one to read.
rerun, = judge(script, fixture(fixtures, "superseded"))
raise "Tracks a newer run cancelled were rerun" if rerun

# A person who cancels queued tracks leaves them as a lost track looks, less
# GitHub's annotation. So does GitHub rewording that annotation, which must
# leave the attempt for a person rather than rerun whatever it reports.
lost = JSON.parse(fixture(fixtures, "lost_one_track"))
probes = lost["jobs"].find { |job| job["name"] == "probes" }
raise "The fixture lost its probes track" unless probes

cancelled = JSON.parse(JSON.generate(lost))
cancelled["jobs"].find { |job| job["name"] == "probes" }["annotations"] = []
rerun, = judge(script, JSON.generate(cancelled))
raise "A track cancelled without GitHub's annotation was rerun" if rerun

reworded = JSON.parse(JSON.generate(lost))
reworded["jobs"].find { |job| job["name"] == "probes" }["annotations"].each do |annotation|
  annotation["message"] = annotation["message"].sub("not acquired by Runner", "not picked up by a runner")
end
rerun, = judge(script, JSON.generate(reworded))
raise "A track was rerun on an annotation the script does not know" if rerun

# A job that had a runner ran, whatever GitHub annotated on it.
started = JSON.parse(JSON.generate(lost))
started["jobs"].find { |job| job["name"] == "probes" }.merge!("runner_id" => 1, "steps" => 2)
rerun, = judge(script, JSON.generate(started))
raise "A track that reached a runner was rerun as lost" if rerun

# A manual Qualify dispatch, or another pull request on the same commit,
# writes its own qualified check on the head. A failure that is not this
# attempt's says nothing about this attempt's tracks, so it reruns nothing,
# and neither does input that names no failure at all.
elsewhere = JSON.parse(JSON.generate(lost))
elsewhere["verdict_check"] += 1
rerun, reason = judge(script, JSON.generate(elsewhere))
raise "An attempt was rerun on another run's failed qualified check" if rerun
raise "The refusal did not say whose check failed: #{reason}" unless reason.include?("not the qualified job")

unnamed = JSON.parse(JSON.generate(lost))
unnamed.delete("verdict_check")
rerun, = judge(script, JSON.generate(unnamed))
raise "An attempt was rerun with no failed check named" if rerun

# Which job reports the run's result is part of the input, and without it no
# job can be set aside as the verdict.
no_verdict_job = JSON.parse(JSON.generate(lost))
no_verdict_job.delete("verdict_job")
rerun, = judge(script, JSON.generate(no_verdict_job))
raise "An attempt was rerun with no verdict job named" if rerun

# The Homebrew 7.0.20 proposal's CI: its macOS unit-test job was lost, and
# the required conclusion check failed with it. Judged against Qualify's
# verdict job instead, that conclusion job ran and failed, so nothing reruns.
ci_lost = File.read(File.join(project, "test/fixtures/ci_attempts/lost_unit_test.json"))
rerun, jobs = judge(script, ci_lost)
raise "A proposal's lost CI job was not rerun: #{jobs}" unless rerun && jobs == "unit-test"

misjudged = JSON.parse(ci_lost).merge("verdict_job" => "qualified")
rerun, = judge(script, JSON.generate(misjudged))
raise "A CI attempt was rerun against another workflow's verdict job" if rerun

# A passing attempt has nothing to rerun, and neither has one whose only
# failure is qualified itself.
rerun, = judge(script, fixture(fixtures, "passed"))
raise "A passing attempt was rerun" if rerun

only_verdict = JSON.parse(fixture(fixtures, "passed"))
only_verdict["jobs"].find { |job| job["name"] == "qualified" }["conclusion"] = "failure"
rerun, = judge(script, JSON.generate(only_verdict))
raise "An attempt with no failed track was rerun" if rerun

# Input that arrives empty proves nothing.
rerun, reason = judge(script, "")
raise "An empty attempt was rerun" if rerun
raise "The refusal did not say the jobs were unreadable: #{reason}" unless reason.include?("could not be read")

puts "PASS: only an attempt whose every failed job lost its runner is rerun"
