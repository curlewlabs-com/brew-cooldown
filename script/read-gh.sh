# shellcheck shell=sh
# read_gh, the Homebrew release workflow's retried read of GitHub, and the retry
# budget one pass shares: for script/merge-homebrew-release and
# script/release-qualified-homebrew, and for the rerun both of them source
# (script/rerun-lost-runners.sh). Each pass sources this after setting `work`,
# its scratch directory, where the budget lives.
work=${work:?set work before sourcing script/read-gh.sh}

# A read, re-issued while GitHub fails to serve it - no answer, a timeout,
# 429 or 5xx - and failed at once on any answer
# (curlewlabs-com/gh-transient, which the workflow puts on PYTHONPATH). A read
# GitHub keeps failing still fails the pass. Each retry's warning, and the
# failure, carry the read's label ($1). The whole pass shares the budget, so a
# read per job of a wide attempt cannot each spend a ladder: at most 60
# seconds' wait and a 30-second attempt a retry, about five minutes in all,
# inside the merge job's 360-minute default timeout.
echo 3 >"$work/retries"
read_gh() {
  label=$1
  shift
  if python3 -m gh_transient read --budget-file "$work/retries" -- "$@" 2>"$work/read_gh.err"; then
    read_status=0
  else
    read_status=$?
  fi
  awk -v label="$label" '{
    prefix = match($0, /^::[a-z]+::/) ? substr($0, 1, RLENGTH) : ""
    print prefix label ": " substr($0, length(prefix) + 1)
  }' "$work/read_gh.err" >&2
  return "$read_status"
}
