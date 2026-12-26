#!/usr/bin/env bash
# Hermetic regression for #1887: the main-broken watcher's failing-jobs
# extraction must read ALL pages of the jobs API. The old inline query
# read only the first page (API default 30) and substituted a
# "(no failed jobs reported)" sentinel, losing real matrix failures and
# collapsing distinct breakages onto one Breakage-ID.
#
# Drives the real .github/scripts/failing-jobs.sh against a stub `gh`
# that serves saved jobs-JSON pages and applies the caller's --jq
# program per page with real jq, exactly as `gh api --paginate --jq`
# does. The stub also records its arguments: if the script ever drops
# --paginate, the two-page case fails.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin" "$work/fixtures"

# Build a jobs page: page_jobs <first-index> <count> -- ["<idx> <conclusion> <name>" ...]
# Job names default to "job-NN" with conclusion "success"; each triple
# overrides one position (the name is the rest of the triple, spaces kept).
page_jobs() {
  local first="$1" count="$2"
  shift 2
  [[ "${1:-}" == "--" ]] && shift
  local triples=("$@")
  local i n name conclusion triple tidx tconclusion tname out
  out='{"total_count": '"$TOTAL_JOBS"', "jobs": ['
  for ((i = 0; i < count; i++)); do
    n=$((first + i))
    name="job-$n"
    conclusion="success"
    for triple in "${triples[@]}"; do
      read -r tidx tconclusion tname <<<"$triple"
      if [[ "$tidx" == "$n" ]]; then
        name="$tname"
        conclusion="$tconclusion"
      fi
    done
    [[ $i -gt 0 ]] && out+=","
    out+="{\"name\": \"$name\", \"conclusion\": \"$conclusion\"}"
  done
  out+="]}"
  printf '%s' "$out"
}

# Stub gh: emulates `gh api --paginate <jobs-path> --jq <prog>` over
# $FIXTURE_DIR/page*.json (one file per API page, in order), applying
# the caller's jq program to each page separately, as real gh does.
cat > "$work/bin/gh" <<EOF
#!$(command -v bash)
echo "gh \$*" >> "$work/gh-args.log"
jq_prog=""
prev=""
for a in "\$@"; do
  if [ "\$prev" = "--jq" ]; then jq_prog="\$a"; fi
  prev="\$a"
done
for page in "$work/fixtures"/page*.json; do
  jq -r "\$jq_prog" "\$page"
done
EOF
chmod +x "$work/bin/gh"

run_extraction() {
  PATH="$work/bin:$PATH" bash "$repo/.github/scripts/failing-jobs.sh" "dezren39/darwin-nix" "42056207854"
}

run_extraction_json() {
  PATH="$work/bin:$PATH" bash "$repo/.github/scripts/failing-jobs.sh" --json "dezren39/darwin-nix" "42056207854"
}

fail() { echo "FAIL: $1" >&2; exit 1; }

# ─── Case 1 (#1887 production shape): 41 jobs over two pages, the only
# failures at positions 32 and 37 — both beyond the first page of 30.
TOTAL_JOBS=41
page_jobs 1 30 -- > "$work/fixtures/page1.json"
page_jobs 31 11 -- "32 failure nix build laptop-agent-tests" "37 failure nix build clean-tests" > "$work/fixtures/page2.json"
: > "$work/gh-args.log"
got="$(run_extraction)"
[[ "$got" == "nix build clean-tests,nix build laptop-agent-tests" ]] ||
  fail "case 1: expected both page-2 failures named, got '$got'"
grep -q -- "--paginate" "$work/gh-args.log" ||
  fail "case 1: the extraction did not pass --paginate (pagination regression)"

# ─── Case 2 (control): failures inside the first page, incl. timed_out.
TOTAL_JOBS=3
page_jobs 1 3 -- "2 failure alpha job" "3 timed_out beta job" > "$work/fixtures/page1.json"
rm -f "$work/fixtures/page2.json"
got="$(run_extraction)"
[[ "$got" == "alpha job,beta job" ]] ||
  fail "case 2: expected 'alpha job,beta job', got '$got'"

# ─── Case 3: a failed run with no failed/timed-out job extracts empty
# (the watcher files nothing instead of a sentinel-titled issue).
TOTAL_JOBS=2
page_jobs 1 2 -- > "$work/fixtures/page1.json"
got="$(run_extraction)"
[[ -z "$got" ]] || fail "case 3: expected empty extraction, got '$got'"
got_json="$(run_extraction_json)"
[[ "$got_json" == "[]" ]] || fail "case 3: expected empty JSON set '[]', got '$got_json'"

# ─── Case 4 (#2494): comma-bearing job names. The two distinct failure
# sets ("alpha,beta", "gamma") and ("alpha", "beta,gamma") produce the
# SAME comma-joined string — that collision is why the watcher no
# longer hashes the CSV form. Their --json encodings (the hashed form)
# must differ, and each must be stable under ordering-only differences
# (the set is sorted before encoding).
TOTAL_JOBS=2
page_jobs 1 2 -- "1 failure alpha,beta" "2 failure gamma" > "$work/fixtures/page1.json"
csv_a="$(run_extraction)"
json_a="$(run_extraction_json)"
page_jobs 1 2 -- "1 failure alpha" "2 failure beta,gamma" > "$work/fixtures/page1.json"
csv_b="$(run_extraction)"
json_b="$(run_extraction_json)"
[[ "$csv_a" == "$csv_b" ]] ||
  fail "case 4: fixture sets were expected to collide in CSV form ('$csv_a' vs '$csv_b')"
[[ "$json_a" == '["alpha,beta","gamma"]' ]] ||
  fail "case 4: expected JSON set A '[\"alpha,beta\",\"gamma\"]', got '$json_a'"
[[ "$json_b" == '["alpha","beta,gamma"]' ]] ||
  fail "case 4: expected JSON set B '[\"alpha\",\"beta,gamma\"]', got '$json_b'"
[[ "$json_a" != "$json_b" ]] ||
  fail "case 4: distinct failure sets encoded identically in JSON form: '$json_a'"
page_jobs 1 2 -- "1 failure gamma" "2 failure alpha,beta" > "$work/fixtures/page1.json"
json_a_reordered="$(run_extraction_json)"
[[ "$json_a_reordered" == "$json_a" ]] ||
  fail "case 4: ordering-only difference changed the JSON encoding ('$json_a' vs '$json_a_reordered')"

# ─── Case 5 (#2738): duplicate failed job names collapse. The output is
# a set; the same name returned twice (across pages) must encode exactly
# like once, in both forms, or one breakage splits across Breakage-IDs.
TOTAL_JOBS=4
page_jobs 1 2 -- "1 failure alpha" "2 failure beta" > "$work/fixtures/page1.json"
page_jobs 3 2 -- "3 failure alpha" > "$work/fixtures/page2.json"
got="$(run_extraction)"
[[ "$got" == "alpha,beta" ]] ||
  fail "case 5: expected duplicates collapsed to 'alpha,beta', got '$got'"
got_json="$(run_extraction_json)"
[[ "$got_json" == '["alpha","beta"]' ]] ||
  fail "case 5: expected duplicates collapsed to '[\"alpha\",\"beta\"]', got '$got_json'"

# ─── Case 6 (#2780): argument contract. Extra arguments, a repo that is
# not exactly <owner>/<name>, and a non-numeric run-id (path traversal
# included) exit 2 naming the offender, before any gh call.
: > "$work/gh-args.log"
for bad in \
  "dezren39/darwin-nix 42056207854 extra" \
  "darwin-nix 42056207854" \
  "../darwin-nix 42056207854" \
  "./darwin-nix 42056207854" \
  "dezren39/. 42056207854" \
  "dezren39/darwin-nix ../../actions/runs/1" \
  "dezren39/darwin-nix abc" \
  "dezren39/darwin-nix"; do
  # shellcheck disable=SC2086
  if PATH="$work/bin:$PATH" bash "$repo/.github/scripts/failing-jobs.sh" $bad \
      >"$work/bad.out" 2>"$work/bad.err"; then
    fail "case 6: bad arguments '$bad' were accepted"
  else
    [[ $? -eq 2 ]] || fail "case 6: bad arguments '$bad' exited $?, want 2"
  fi
  [[ -s "$work/bad.err" ]] || fail "case 6: bad arguments '$bad' named nothing on stderr"
done
[[ ! -s "$work/gh-args.log" ]] ||
  fail "case 6: gh was called despite bad arguments"

echo "PASS: failing-jobs extraction reads all pages, includes timed_out, is empty when nothing failed, and encodes comma-bearing sets unambiguously as JSON"
