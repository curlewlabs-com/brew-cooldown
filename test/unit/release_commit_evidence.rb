# frozen_string_literal: true

require "json"
require "open3"

# The Homebrew release workflow publishes an immutable release of main's head,
# a commit its proposal's runs did not test, with no one reviewing it, once
# script/release-commit-evidence says CI and CodeQL passed on that commit
# itself. It dispatches CI whenever the script says none ran there, and reruns
# the failed jobs of a run it dispatched when the script says so and GitHub
# never gave them a runner. A verdict it gets wrong would release an untested
# or failed commit, dispatch CI on every pass, or rerun a run someone else
# started.
#
# The fixture is GitHub's list of workflow runs on the Homebrew 7.0.25
# qualification's merge, retrieved on 2027-01-01 and trimmed with jq to the
# fields the script reads: the release workflow's passes, the CI run a person
# dispatched, and CodeQL's push run.
project = File.expand_path("../..", __dir__)
script = File.join(project, "script/release-commit-evidence")
commit = "d535120cce4270612d14904310b23e2c8677ba44"
recorded = JSON.parse(File.read(File.join(project, "test/fixtures/merge_commit_runs.json")))["workflow_runs"]
ci = recorded.find { |run| run["path"] == ".github/workflows/ci.yml" }
codeql = recorded.find { |run| run["path"] == "dynamic/github-code-scanning/codeql" }
raise "The fixture lost its CI or CodeQL run" unless ci && codeql

def judge(script, input)
  output, status = Open3.capture2(script, stdin_data: input.is_a?(String) ? input : JSON.generate(input))
  raise "script/release-commit-evidence failed" unless status.success?

  output.strip
end

def without(runs, gone)
  runs.reject { |run| run["id"] == gone["id"] }
end

def bot_dispatch(run, changes = {})
  run.merge("event" => "workflow_dispatch", "actor" => { "login" => "github-actions[bot]" }).merge(changes)
end

def listing(runs)
  { "total_count" => runs.length, "workflow_runs" => runs }
end

# The input as script/release-qualified-homebrew builds it, from GitHub's
# listing of CI runs and its listing of CodeQL runs on the commit, each whole.
def evidence(commit, runs)
  codeql_path = "dynamic/github-code-scanning/codeql"
  { "commit" => commit, "ci" => listing(runs.reject { |run| run["path"] == codeql_path }),
    "codeql" => listing(runs.select { |run| run["path"] == codeql_path }) }
end

def released(ci_run, codeql_run)
  "release #{ci_run["html_url"]}/attempts/#{ci_run["run_attempt"]} " \
    "#{codeql_run["html_url"]}/attempts/#{codeql_run["run_attempt"]}"
end

# v0.5.11's evidence: CI and CodeQL passed on the merge.
verdict = judge(script, evidence(commit, recorded))
raise "Passing CI and CodeQL on the commit did not release: #{verdict}" unless
  verdict == released(ci, codeql)

# No CI on the commit: the one case that dispatches.
no_ci = without(recorded, ci)
verdict = judge(script, evidence(commit, no_ci))
raise "A commit with no CI was not dispatched: #{verdict}" unless verdict == "dispatch"

# A CI run on another commit says nothing about this one, however it was
# started, and a run this workflow dispatched that landed on a newer head is
# that head's to count.
other_commit = ci.merge("head_sha" => "0" * 40)
verdict = judge(script, evidence(commit, no_ci + [other_commit, bot_dispatch(other_commit)]))
raise "A CI run on another commit counted for this one: #{verdict}" unless verdict == "dispatch"

# A pull request's runs are listed under its head commit too, and test
# GitHub's merge of the pull request rather than that commit, so only runs on
# main count: a pull request's CI, and CodeQL's scan of it, which names the
# pull request's ref, neither release nor hold back a release.
pr_ci = ci.merge("id" => ci["id"] + 10, "event" => "pull_request", "head_branch" => "homebrew/7.0.25",
                 "created_at" => "2027-01-01T03:00:00Z")
pr_codeql = codeql.merge("id" => codeql["id"] + 10, "head_branch" => "refs/pull/135/head",
                         "created_at" => "2027-01-01T03:00:00Z")
verdict = judge(script, evidence(commit, without(without(recorded, ci), codeql) + [pr_ci, pr_codeql]))
raise "A pull request's runs counted for main's head: #{verdict}" unless verdict == "dispatch"

# A fork's pull request from its own main names that branch main too, so the
# event says whose run it is.
fork_ci = pr_ci.merge("head_branch" => "main")
verdict = judge(script, evidence(commit, without(recorded, ci) + [fork_ci]))
raise "A fork's pull request run from its main counted for main's head: #{verdict}" unless verdict == "dispatch"

failed_pr_runs = [pr_ci, pr_codeql, fork_ci].map { |run| run.merge("conclusion" => "failure") }
verdict = judge(script, evidence(commit, recorded + failed_pr_runs))
raise "A pull request's failed runs held back main's head: #{verdict}" unless
  verdict == released(ci, codeql)

# A dispatched run that is queued is waited for, and one GitHub has not
# started says so; neither dispatches again.
queued = bot_dispatch(ci, "status" => "queued", "conclusion" => nil)
verdict = judge(script, evidence(commit, no_ci + [queued]))
raise "A queued dispatched run was not waited for: #{verdict}" unless
  verdict.start_with?("wait ") && verdict.include?("dispatched by an earlier pass") && verdict.include?("queued")

held = bot_dispatch(ci, "status" => "waiting", "conclusion" => nil)
verdict = judge(script, evidence(commit, no_ci + [held]))
raise "A dispatched run that never started did not say so: #{verdict}" unless
  verdict.start_with?("wait ") && verdict.include?("has not started")

# A rerun this workflow requested keeps its run and its place as the newest,
# and is waited for under its new attempt.
rerunning = bot_dispatch(ci, "status" => "in_progress", "conclusion" => nil, "run_attempt" => 2)
verdict = judge(script, evidence(commit, no_ci + [rerunning]))
raise "A dispatched run's rerun was not waited for: #{verdict}" unless
  verdict.start_with?("wait ") && verdict.include?("attempt 2")

# Once that rerun passes, the release names its attempt, not the run: the run's
# URL is the same across attempts, so a verdict by URL alone would read the
# same before and after a rerun, and the notes would open whichever attempt
# is newest when a reader follows them.
rerun_passed = bot_dispatch(ci, "run_attempt" => 2)
verdict = judge(script, evidence(commit, no_ci + [rerun_passed]))
raise "A passed rerun was not named by its attempt: #{verdict}" unless
  verdict == released(rerun_passed, codeql) && verdict != released(bot_dispatch(ci), codeql)

# A failed run this workflow dispatched goes to the rerun, which reruns it only
# if GitHub never gave its jobs a runner. A person's rerun of it changes the
# triggering actor and not its actor, so it is still this workflow's.
dispatched_failed = bot_dispatch(ci, "conclusion" => "failure", "triggering_actor" => { "login" => "someone" })
verdict = judge(script, evidence(commit, no_ci + [dispatched_failed]))
raise "A failed dispatched run did not go to the rerun: #{verdict}" unless verdict == "rerun #{ci["id"]}"

# A failed run anyone else started is for a person: a push's, a person's
# dispatch, and the fixture's own run, which a person dispatched.
[ci.merge("event" => "push"), ci].each do |run|
  verdict = judge(script, evidence(commit, no_ci + [run.merge("conclusion" => "failure")]))
  raise "A failed #{run["event"]} run not this workflow's went to the rerun: #{verdict}" unless
    verdict.start_with?("refuse ") && verdict.include?("failure")
end

# Only a failure can be runners GitHub never gave; a cancelled dispatched run,
# as a newer run in CI's concurrency group leaves one, is for a person.
verdict = judge(script, evidence(commit, no_ci + [bot_dispatch(ci, "conclusion" => "cancelled")]))
raise "A cancelled dispatched run went to the rerun: #{verdict}" unless
  verdict.start_with?("refuse ") && verdict.include?("cancelled")

# CI that finished anything but success is for a person, and the newest run is
# the verdict even when an older one passed.
failed = ci.merge("id" => ci["id"] + 1, "conclusion" => "failure", "created_at" => "2027-01-01T03:00:00Z")
verdict = judge(script, evidence(commit, recorded + [failed]))
raise "Failed CI on the commit did not refuse: #{verdict}" unless
  verdict.start_with?("refuse ") && verdict.include?("failure")

# Two runs of one workflow created in the same second are ordered by
# run_number, which GitHub documents as incrementing per workflow; a run's id
# is documented only as unique. The listing comes newest first, so ordering by
# time alone would keep the older, cancelled run as the verdict after the newer
# one passed. The newer run here has the lower id, so an order by id fails too.
same_second = ci["created_at"]
older_cancelled = bot_dispatch(ci, "conclusion" => "cancelled", "created_at" => same_second)
newer_passed = bot_dispatch(ci, "id" => ci["id"] - 1, "run_number" => ci["run_number"] + 1,
                                "created_at" => same_second)
verdict = judge(script, evidence(commit, [newer_passed, older_cancelled] + no_ci))
raise "The older of two same-second runs was taken as the verdict: #{verdict}" unless
  verdict == released(newer_passed, codeql)

# A run the verdict cannot place, missing a field it picks or names runs by,
# could be the newest or a failure, so it refuses rather than being skipped:
# skipped, a CI run with no path reads as no CI and is dispatched for, and a
# failed CodeQL run with none leaves an older success in charge.
%w[path head_branch created_at id run_attempt run_number html_url].each do |field|
  unplaceable = ci.except(field)
  verdict = judge(script, evidence(commit, no_ci + [unplaceable]))
  raise "A CI run with no #{field} did not refuse: #{verdict}" unless verdict.start_with?("refuse ")
end
# The failed CodeQL run stays in GitHub's CodeQL listing, where it came from,
# beside an older success that would release on its own.
older_codeql = codeql.merge("id" => codeql["id"] - 1, "run_number" => codeql["run_number"] - 1,
                            "created_at" => "2026-01-01T00:00:00Z")
codeql_failed_newer = codeql.merge("conclusion" => "failure")
with_codeql = lambda do |codeql_runs|
  { "commit" => commit, "ci" => listing(without(recorded, codeql)), "codeql" => listing(codeql_runs) }
end
raise "The older CodeQL success alone did not release" unless
  judge(script, with_codeql.call([older_codeql])) == released(ci, older_codeql)

verdict = judge(script, with_codeql.call([older_codeql, codeql_failed_newer]))
raise "A newer failed CodeQL run did not refuse: #{verdict}" unless verdict.start_with?("refuse CodeQL run ")

verdict = judge(script, with_codeql.call([older_codeql, codeql_failed_newer.except("path")]))
raise "A failed CodeQL run with no path was skipped: #{verdict}" unless
  verdict == "refuse a listed run on #{commit} lacks a field its verdict reads"

# Only a listing that holds every run it counts is evidence. Each case below
# is one whose visible runs would otherwise decide: release on the recorded
# runs, dispatch with no CI run visible, or rerun a failed dispatch. A body
# with no list is not a commit with no runs, and a run a page leaves out could
# be the newer one the verdict turns on.
[["release", recorded], ["dispatch", no_ci], ["rerun", no_ci + [dispatched_failed]]].each do |decides, runs|
  whole = evidence(commit, runs)
  %w[ci codeql].each do |which|
    name = which == "ci" ? "CI" : "CodeQL"
    no_list = whole.merge(which => { "total_count" => 0 })
    not_a_list = whole.merge(which => { "total_count" => 1, "workflow_runs" => "not a list" })
    short = whole.merge(which => whole[which].merge("total_count" => whole[which]["total_count"] + 1))
    [["no list", no_list], ["a list that is not one", not_a_list], ["a short page", short]].each do |what, input|
      verdict = judge(script, input)
      raise "A #{name} listing with #{what} did not refuse where the runs would #{decides}: #{verdict}" unless
        verdict == "refuse the listing of #{name} runs on #{commit} is incomplete"
    end
  end
  raise "The whole listings no longer #{decides}" unless judge(script, whole).start_with?(decides)
end

# CodeQL must have passed on the commit too.
verdict = judge(script, evidence(commit, without(recorded, codeql)))
raise "A commit with no CodeQL run was released: #{verdict}" unless verdict.start_with?("wait ")

codeql_failed = recorded.map { |run| run["id"] == codeql["id"] ? run.merge("conclusion" => "failure") : run }
verdict = judge(script, evidence(commit, codeql_failed))
raise "Failed CodeQL on the commit did not refuse: #{verdict}" unless verdict.start_with?("refuse ")

# A commit CodeQL has already failed is not released whatever CI does, so it
# is neither dispatched for, rerun, nor waited on.
verdict = judge(script, evidence(commit, without(codeql_failed, ci)))
raise "CI was dispatched for a commit CodeQL failed: #{verdict}" unless verdict.start_with?("refuse ")

verdict = judge(script, evidence(commit, without(codeql_failed, ci) + [queued]))
raise "A commit CodeQL failed waited on CI: #{verdict}" unless
  verdict.start_with?("refuse ") && verdict.include?("CodeQL")

verdict = judge(script, evidence(commit, without(codeql_failed, ci) + [dispatched_failed]))
raise "A commit CodeQL failed reran CI: #{verdict}" unless
  verdict.start_with?("refuse ") && verdict.include?("CodeQL")

# Input that arrives empty proves nothing.
verdict = judge(script, "")
raise "Empty input did not refuse: #{verdict}" unless verdict.start_with?("refuse ")

puts "PASS: main's head releases only on CI and CodeQL that passed on it, and reruns only its own dispatch"
