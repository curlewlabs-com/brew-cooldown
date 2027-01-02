# shellcheck shell=sh
# The rerun of a run's failed jobs when GitHub never gave them a runner, shared
# by the two passes of the Homebrew release workflow:
# script/merge-homebrew-release for a proposal's own Qualify or CI run, and
# script/release-qualified-homebrew for the CI run it dispatched on the commit
# it releases. Each sources script/read-gh.sh and then this, after setting
# `repository` and `work`, and sets `number` before a rerun; a pass that
# forgets one stops here rather than running with it empty.
repository=${repository:?set repository before sourcing script/rerun-lost-runners.sh}
work=${work:?set work before sourcing script/rerun-lost-runners.sh}

# GitHub cancels a macOS job it cannot find a runner for once it has queued a
# while, often several Qualify tracks of one attempt, or CI's unit tests, and
# a rerun of the failed jobs then passes. That rerun needs no one, but only for
# an attempt whose every failed job was lost that way (script/lost-runners): a
# job that ran and failed is a verdict for a person. The bound covers the
# longest streak of lost attempts a qualification here has met, and caps what
# a lasting outage costs.
last_attempt=8

# The newest check of one name GitHub Actions wrote on a commit, in the check
# runs GET repos/OWNER/REPO/commits/SHA/check-runs?check_name=NAME returns.
newest_check='[.check_runs[] | select(.app.slug == "github-actions")] | sort_by(.started_at) | last'

# Rerun the failed jobs of one run ($3, a line of JSON of the run) of a
# workflow ($1) on a commit ($2), whose newest verdict check ($4, check runs
# of the name of its verdict job, $5) failed, for $number. What a push changes
# under the run ($6, "the proposal" or "main") is read again, last, by a
# function ($7) that returns 0 when it is as this pass read it, 1 when it
# changed, and 2 when it could not be read.
rerun_lost_runners() {
  number=${number:?set number before rerun_lost_runners}
  if [ ! -s "$3" ]; then
    echo "#$number: $1 concluded failure on $2; leaving it for a person"
    return
  fi
  run_fields=$(jq -r '"\(.id) \(.run_attempt) \(.conclusion)"' "$3")
  read -r run_id attempt conclusion <<EOF
$run_fields
EOF
  if [ "$conclusion" = action_required ]; then
    if [ "$attempt" -gt 1 ]; then
      # Where a rerun this job requested would wait if GitHub holds it for
      # approval, as it holds the runs of a pull request the job token opens.
      echo "#$number: rerun requested but not started: $1 run $run_id attempt $attempt waits for approval by someone with write access; leaving it for a person"
    else
      echo "#$number: $1 run $run_id waits for approval by someone with write access; leaving it for a person"
    fi
    return
  fi
  if [ "$conclusion" != failure ]; then
    echo "#$number: $1 concluded failure on $2, and $1 run $run_id attempt $attempt $conclusion; leaving it for a person"
    return
  fi

  # Each job reduced to what the decision reads. Only a job cancelled before
  # it had a runner can have been lost, so only such a job's check run
  # annotations, where GitHub says why it cancelled one in the queue, are
  # read; any other failed job refuses the rerun as it stands.
  read_gh "$1 jobs" api --paginate "repos/$repository/actions/runs/$run_id/attempts/$attempt/jobs?per_page=100" \
    --jq '.jobs[] | {id, name, conclusion, runner_id, steps: (.steps | length)}' >"$work/jobs"
  : >"$work/attempt"
  while read -r job <&4; do
    if printf '%s' "$job" | jq -e '.conclusion == "cancelled" and (.runner_id // 0) == 0 and .steps == 0' >/dev/null; then
      job_id=$(printf '%s' "$job" | jq .id)
      read_gh "$1 annotations" api "repos/$repository/check-runs/$job_id/annotations" >"$work/annotations.json"
      jq -c --argjson job "$job" '$job + {annotations: [.[] | {annotation_level, message}]}' \
        "$work/annotations.json" >>"$work/attempt"
    else
      printf '%s\n' "$job" >>"$work/attempt"
    fi
  done 4<"$work/jobs"
  jq --slurpfile jobs "$work/attempt" --arg verdict_job "$5" \
    "$newest_check"' | {verdict_job: $verdict_job, verdict_check: .id, jobs: $jobs}' "$4" >"$work/attempt.json"
  if ! lost=$(script/lost-runners <"$work/attempt.json"); then
    echo "#$number: $1 concluded failure on $2 ($lost); leaving it for a person"
    return
  fi
  if [ "$attempt" -ge "$last_attempt" ]; then
    echo "#$number: $1 run $run_id attempt $attempt lost its runners for $lost, and $last_attempt is the last attempt this workflow requests; gave up, leaving it for a person"
    return
  fi

  # The request names only the run, and GitHub reruns whatever its current
  # attempt failed; a rerun also joins its workflow's concurrency group for the
  # run's ref, where it would cancel a run a push started. So the request goes
  # only while $6 and the run are still as this pass read them. What changes
  # in the seconds between this read and the request is not covered, which is
  # why $6, the one a push changes, is read last. These two reads are made
  # once, not through read_gh: a retry's wait would let $6 change behind an
  # answer already read, and a read that fails sends no request, so the next
  # pass is their retry.
  if run_now=$(gh api "repos/$repository/actions/runs/$run_id" --jq '"\(.run_attempt) \(.status) \(.conclusion)"'); then
    watched=0
    "$7" || watched=$?
  else
    watched=2
  fi
  if [ "$watched" -ge 2 ]; then
    echo "#$number: could not read $6 or $1 run $run_id again before the rerun; the next pass reads it again"
    return
  fi
  if [ "$watched" != 0 ] || [ "$run_now" != "$attempt completed failure" ]; then
    echo "#$number: $6 or $1 run $run_id changed while this pass read it; the next pass reads it again"
    return
  fi
  # GitHub refuses a rerun for reasons of its own - a run past its rerun
  # window, its attempt limit, a disabled workflow - with its answer in the log
  # above this line, and a request can also fail after GitHub accepted it.
  # Nothing records the failure: the next pass finds the rerun running if
  # GitHub took it, and otherwise asks again until a person acts.
  if ! gh api --method POST "repos/$repository/actions/runs/$run_id/rerun-failed-jobs" >/dev/null; then
    echo "#$number: the request to rerun the failed jobs of $1 run $run_id attempt $attempt, lost for $lost, failed: GitHub refused it or its answer was lost; leaving it for a person, and the next pass reads the run again"
    return
  fi
  # What GitHub did with the request, read back at once. A rerun that is not
  # there yet is reported as only that; the next pass reads the run again.
  after_fields=$(read_gh "$1 rerun read-back" api "repos/$repository/actions/runs/$run_id" --jq '"\(.run_attempt) \(.status)"')
  read -r after_attempt after_status <<EOF
$after_fields
EOF
  if [ "$after_attempt" -gt "$attempt" ]; then
    echo "#$number: rerun requested: attempt $attempt of $1 run $run_id lost its runners for $lost; attempt $after_attempt is $after_status"
  else
    echo "#$number: rerun of $1 run $run_id requested for $lost; read back at once, GitHub still reports attempt $attempt $after_status, so it is requested but not started as far as this pass can see, and the next pass reads it again"
  fi
}
