#!/usr/bin/env bash
# failing-jobs.sh [--json] <repo> <run-id>
#
# Prints the sorted, comma-joined names of a workflow run's failed or
# timed-out jobs, across ALL pages of the jobs API (empty output when
# none). Consumed by .github/workflows/main-broken-watcher.yml, whose
# issue title is built from this list.
#
# Duplicate names collapse in both forms (#2738): the output is a
# set, so multiplicity in the jobs API must not change the encoding.
# With --json, prints instead the same sorted set as a compact JSON
# array of names. The watcher hashes THIS encoding into the
# Breakage-ID (#2494): the comma-joined form is ambiguous because job
# names can themselves contain commas — ("alpha,beta", "gamma") and
# ("alpha", "beta,gamma") join to the same string and used to hash to
# the same Breakage-ID, so one failure set was appended to the other's
# issue. A JSON array is unambiguous, and jq's sort makes it stable
# under ordering-only differences.
#
# #1887: the watcher used to read only the first jobs page (the API
# default page size is 30) and substitute a "(no failed jobs reported)"
# sentinel, so real matrix failures on later pages were lost and
# distinct breakages collapsed onto one Breakage-ID. --paginate (with
# per_page=100) makes truncation impossible rather than moving the cap.
set -euo pipefail

mode="csv"
if [[ "${1:-}" == "--json" ]]; then
  mode="json"
  shift
fi

# Argument contract (#2780): exactly [--json] <owner/repo> <run-id>.
# Extra arguments used to be silently dropped, and repo/run-id were
# interpolated into the API path unvalidated, so a run-id like ../../..
# queried a different endpoint than the caller named. Bad arguments exit
# 2 naming the offender, before any gh call.
if [[ $# -ne 2 ]]; then
  echo "failing-jobs.sh: expected exactly <repo> <run-id>, got $# argument(s): $*" >&2
  echo "usage: failing-jobs.sh [--json] <repo> <run-id>" >&2
  exit 2
fi
repo="$1"
run_id="$2"
# A single-dot segment is a path operator too (#2836): "./name" and
# "owner/." pass the character class and contain no "..", but the
# interpolated API path normalizes the "." away and queries a
# different endpoint than the caller named. Only the exact "."
# segment is refused -- a repo literally named ".github" stays valid.
if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ || "$repo" == *".."* || "$repo" == ./* || "$repo" == */. ]]; then
  echo "failing-jobs.sh: invalid repo '$repo': expected <owner>/<name>" >&2
  exit 2
fi
if [[ ! "$run_id" =~ ^[0-9]+$ ]]; then
  echo "failing-jobs.sh: invalid run-id '$run_id': expected a numeric workflow run id" >&2
  exit 2
fi

if [[ "$mode" == "json" ]]; then
  # @json encodes each name as a JSON string; jq -s collects the
  # per-page values into one array, sort canonicalises the order, and
  # -c prints the compact array (empty set prints "[]").
  gh api --paginate "repos/$repo/actions/runs/$run_id/jobs?per_page=100" \
    --jq '.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out") | .name | @json' \
    | jq -s -c 'sort | unique'
else
  gh api --paginate "repos/$repo/actions/runs/$run_id/jobs?per_page=100" \
    --jq '.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out") | .name' \
    | LC_ALL=C sort -u | paste -sd, -
fi
