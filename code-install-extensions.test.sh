#!/usr/bin/env bash
# Regression test for code-install-extensions.sh's failure reporting
# (#1287).
#
# The script used to be 691 bare `code --install-extension <id> --force`
# lines with no failure handling, so its exit status was the last
# line's alone: a failed install exited 0 unless it happened to be the
# last line, and nothing named or counted the failures.
#
# This drives the REAL code-install-extensions.sh with a stub `code`
# binary on PATH (the repo's stub-binary style) and pins:
#   all succeed           -> exit 0, success summary, every extension
#                            attempted, in list order, with --force,
#                            in batched invocations: far fewer `code`
#                            processes than extensions (#2324)
#   middle-of-list failure -> non-zero exit, the failed extension named
#                            and counted in the summary, and every later
#                            extension still attempted
#   last-line failure      -> non-zero exit, the failed extension named
#   two failures           -> non-zero exit, both named, count is 2
#   -h / --help (#1319)    -> usage on stdout, exit 0, zero installs
#   any other argument     -> the argument named on stderr, usage on
#                            stderr, exit 2, zero installs attempted
#   list drift (#1547)     -> the extension list exists in three copies
#                            (the script's install lines, config.toml's
#                            extensions array, vsc-extensions.txt); all
#                            three must be identical in set and order,
#                            and any divergence fails naming the
#                            differing entries. The script installs
#                            from its own lines -- it never reads
#                            config.toml -- so this check is the only
#                            thing keeping the copies in sync.
#
# Run: ./code-install-extensions.test.sh
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SELF_DIR/code-install-extensions.sh"

# Shared environment harness (design #1473, #2418 batch).
# shellcheck source=lib/test-harness.sh
. "$SELF_DIR/lib/test-harness.sh"
harness_init
TMP_ROOT="$HARNESS_ROOT"
trap 'rm -rf "$TMP_ROOT"' EXIT

failures=0
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }
ok() { echo "ok: $1"; }

# The expected list, read from the real script itself: if the list
# changes, this test follows it instead of pinning a stale copy.
EXPECTED_LOG="$TMP_ROOT/expected.log"
grep '^code --install-extension ' "$SCRIPT" | sed 's/^code //' >"$EXPECTED_LOG"
EXPECTED_COUNT="$(wc -l <"$EXPECTED_LOG" | tr -d ' ')"
[ "$EXPECTED_COUNT" -gt 0 ] || { echo "no install lines found in $SCRIPT" >&2; exit 1; }
FIRST_EXT="$(head -1 "$EXPECTED_LOG" | awk '{print $2}')"
LAST_EXT="$(tail -1 "$EXPECTED_LOG" | awk '{print $2}')"

# Stub `code`: understands both call shapes the script makes --
# batched (repeated --install-extension flags in one invocation,
# #2324) and per-extension. For each requested extension it logs one
# canonical "--install-extension <id> --force" line to $CODE_STUB_LOG
# (so the attempted-set checks below read the same shape whichever
# shape the script used), appends the raw "$*" line to
# $CODE_STUB_CALLS (one line per process, for the batching check),
# and fails the whole invocation (exit 1) if any requested id is in
# the space-separated $FAIL_EXTENSIONS, naming each failed id.
# The shebang must name a real interpreter: /usr/bin/env does not
# exist in the nix build sandbox. Resolved bash works in both the
# sandbox and direct runs.
STUB_DIR="$TMP_ROOT/stub"
mkdir -p "$STUB_DIR"
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'STUB_EOF'
printf '%s\n' "$*" >>"$CODE_STUB_CALLS"
_stub_failed=0
while [ $# -gt 0 ]; do
  if [ "$1" = "--install-extension" ]; then
    shift
    printf '%s\n' "--install-extension ${1:-} --force" >>"$CODE_STUB_LOG"
    for _ext in ${FAIL_EXTENSIONS:-}; do
      if [ "${1:-}" = "$_ext" ]; then
        echo "stub code: install failed for ${1:-}" >&2
        _stub_failed=1
      fi
    done
  fi
  shift
done
exit "$_stub_failed"
STUB_EOF
} >"$STUB_DIR/code"
chmod +x "$STUB_DIR/code"

run() { # run <fail-extensions> — sets OUT, ERR, STATUS, CALL_LOG, RAW_CALLS
  CALL_LOG="$TMP_ROOT/calls.log"
  RAW_CALLS="$TMP_ROOT/raw-calls.log"
  : >"$CALL_LOG"; : >"$RAW_CALLS"
  OUT="$(FAIL_EXTENSIONS="$1" CODE_STUB_LOG="$CALL_LOG" CODE_STUB_CALLS="$RAW_CALLS" PATH="$STUB_DIR:$PATH" bash "$SCRIPT" 2>"$TMP_ROOT/err")"; STATUS=$?
  ERR="$(cat "$TMP_ROOT/err")"
}

run_args() { # run_args <arg> -- sets OUT, ERR, STATUS, CALL_LOG, RAW_CALLS
  CALL_LOG="$TMP_ROOT/calls.log"
  RAW_CALLS="$TMP_ROOT/raw-calls.log"
  : >"$CALL_LOG"; : >"$RAW_CALLS"
  OUT="$(FAIL_EXTENSIONS="" CODE_STUB_LOG="$CALL_LOG" CODE_STUB_CALLS="$RAW_CALLS" PATH="$STUB_DIR:$PATH" bash "$SCRIPT" "$1" 2>"$TMP_ROOT/err")"; STATUS=$?
  ERR="$(cat "$TMP_ROOT/err")"
}

check_no_attempts() { # check_no_attempts <label>
  if [ ! -s "$CALL_LOG" ]; then
    ok "$1: zero installs attempted"
  else
    fail "$1: installs were attempted for a non-install invocation"
  fi
}

check_all_attempted() { # check_all_attempted <label>
  # First attempts, in order, must be exactly the script's list. A
  # failed batched chunk is retried per extension (#2324), so the raw
  # log may contain later duplicates; dedupe keeping first occurrence.
  if [ "$(awk '!seen[$0]++' "$CALL_LOG")" = "$(cat "$EXPECTED_LOG")" ]; then
    ok "$1: all $EXPECTED_COUNT extensions attempted in order with --force"
  else
    fail "$1: attempted calls differ from the script's list/order"
  fi
}

# ─── All succeed ─────────────────────────────────────────────────────
run ""
[ "$STATUS" -eq 0 ] || fail "all-succeed exited $STATUS (want 0, stderr: $ERR)"
case "$OUT" in
  *"all $EXPECTED_COUNT extensions installed successfully"*) ok "all-succeed: success summary names the count" ;;
  *) fail "all-succeed: success summary missing (got: $OUT)" ;;
esac
check_all_attempted "all-succeed"
# Batching (#2324): the all-succeed run must spawn far fewer `code`
# processes than there are extensions -- one per chunk, not one per
# extension (691 sequential processes was the defect).
RAW_COUNT="$(wc -l <"$RAW_CALLS" | tr -d ' ')"
if [ "$RAW_COUNT" -gt 0 ] && [ "$RAW_COUNT" -le 20 ] && [ "$RAW_COUNT" -lt "$EXPECTED_COUNT" ]; then
  ok "batching: all-succeed used $RAW_COUNT code processes for $EXPECTED_COUNT extensions (want <= 20)"
else
  fail "batching: all-succeed used $RAW_COUNT code processes for $EXPECTED_COUNT extensions (want <= 20)"
fi

# ─── Middle-of-list failure ──────────────────────────────────────────
# vscode.go is line 22 of the list — well before the end, so the old
# script exited 0 for exactly this shape.
run "vscode.go"
[ "$STATUS" -ne 0 ] || fail "middle failure (vscode.go) exited 0 (want non-zero)"
case "$ERR" in
  *"1 of $EXPECTED_COUNT extension(s) failed"*"failed: vscode.go"*) ok "middle failure: summary counts 1 and names vscode.go" ;;
  *) fail "middle failure: summary did not count/name vscode.go (got: $ERR)" ;;
esac
check_all_attempted "middle failure"

# ─── Last-line failure ───────────────────────────────────────────────
run "$LAST_EXT"
[ "$STATUS" -ne 0 ] || fail "last-line failure ($LAST_EXT) exited 0 (want non-zero)"
case "$ERR" in
  *"failed: $LAST_EXT"*) ok "last-line failure: summary names $LAST_EXT" ;;
  *) fail "last-line failure: summary did not name $LAST_EXT (got: $ERR)" ;;
esac
check_all_attempted "last-line failure"

# ─── Two failures are both named and counted ─────────────────────────
run "$FIRST_EXT vscode.go"
[ "$STATUS" -ne 0 ] || fail "two failures exited 0 (want non-zero)"
case "$ERR" in
  *"2 of $EXPECTED_COUNT extension(s) failed"*"failed: $FIRST_EXT"*"failed: vscode.go"*) ok "two failures: summary counts 2 and names both" ;;
  *) fail "two failures: summary did not count/name both (got: $ERR)" ;;
esac
check_all_attempted "two failures"

# ─── Missing VS Code CLI fails fast (#2523) ──────────────────────────
# No `code` executable on PATH: one actionable diagnostic, non-zero
# exit, no per-extension failure summary, and zero install attempts
# (pre-fix this emitted 705 "command not found" errors and reported
# all 691 extensions as failed).
NO_CODE_DIR="$TMP_ROOT/no-code-bin"
mkdir -p "$NO_CODE_DIR"
CALL_LOG="$TMP_ROOT/calls.log"; RAW_CALLS="$TMP_ROOT/raw-calls.log"
: >"$CALL_LOG"; : >"$RAW_CALLS"
OUT="$(CODE_STUB_LOG="$CALL_LOG" CODE_STUB_CALLS="$RAW_CALLS" PATH="$NO_CODE_DIR" "$(command -v bash)" "$SCRIPT" 2>"$TMP_ROOT/err")"; STATUS=$?
ERR="$(cat "$TMP_ROOT/err")"
[ "$STATUS" -ne 0 ] || fail "missing CLI exited 0 (want non-zero)"
case "$ERR" in
  *"VS Code CLI 'code' not found on PATH"*) ok "missing CLI: one actionable diagnostic names the missing 'code' CLI" ;;
  *) fail "missing CLI: diagnostic missing (got: $ERR)" ;;
esac
case "$ERR" in
  *"extension(s) failed to install"*) fail "missing CLI: per-extension failure summary was emitted" ;;
  *) ok "missing CLI: no per-extension failure summary" ;;
esac
[ "$(wc -l <"$TMP_ROOT/err" | tr -d ' ')" = 1 ] || fail "missing CLI: expected exactly 1 stderr line (got: $ERR)"
check_no_attempts "missing CLI"

# ─── --help prints usage and installs nothing (#1319) ────────────────
run_args --help
[ "$STATUS" -eq 0 ] || fail "--help exited $STATUS (want 0, stderr: $ERR)"
case "$OUT" in
  *"Usage: code-install-extensions.sh"*) ok "--help: usage printed" ;;
  *) fail "--help: usage missing from stdout (got: $OUT)" ;;
esac
check_no_attempts "--help"

# ─── -h prints usage and installs nothing (#1319) ────────────────────
run_args -h
[ "$STATUS" -eq 0 ] || fail "-h exited $STATUS (want 0, stderr: $ERR)"
case "$OUT" in
  *"Usage: code-install-extensions.sh"*) ok "-h: usage printed" ;;
  *) fail "-h: usage missing from stdout (got: $OUT)" ;;
esac
check_no_attempts "-h"

# ─── Unknown argument is named, exits 2, installs nothing (#1319) ────
run_args --bogus
[ "$STATUS" -eq 2 ] || fail "unknown argument exited $STATUS (want 2, stderr: $ERR)"
case "$ERR" in
  *"unknown argument: --bogus"*"Usage: code-install-extensions.sh"*) ok "unknown argument: named on stderr with usage" ;;
  *) fail "unknown argument: not named with usage on stderr (got: $ERR)" ;;
esac
check_no_attempts "unknown argument"

# ─── The three copies of the list agree (#1547) ──────────────────────
# The script list, in install order.
SCRIPT_LIST="$TMP_ROOT/script-list.txt"
awk '{print $2}' "$EXPECTED_LOG" >"$SCRIPT_LIST"
# config.toml's extensions array: the quoted strings between the
# `extensions = [` line and its closing `]`.
CONFIG_LIST="$TMP_ROOT/config-list.txt"
if [ -f "$SELF_DIR/config.toml" ]; then
  sed -n '/^extensions = \[/,/^\]/p' "$SELF_DIR/config.toml" \
    | grep -o '"[^"]*"' | tr -d '"' >"$CONFIG_LIST"
else
  : >"$CONFIG_LIST"
fi
# vsc-extensions.txt: one id per line.
TXT_LIST="$TMP_ROOT/txt-list.txt"
if [ -f "$SELF_DIR/vsc-extensions.txt" ]; then
  grep -v '^[[:space:]]*$' "$SELF_DIR/vsc-extensions.txt" >"$TXT_LIST"
else
  : >"$TXT_LIST"
fi

# lists_agree <list-a> <list-b> <diff-file>: the one list-diff the
# drift check is built on. Returns diff status (0 = the lists agree)
# and leaves the unified diff in <diff-file> for the caller to quote.
# check_copy and the mutation cases below both go through this, so a
# broken diff cannot pass the mutation cases silently (#1740).
lists_agree() { # lists_agree <list-a> <list-b> <diff-file>
  diff -u "$1" "$2" >"$3"
}

check_copy() { # check_copy <label> <list-file>
  if [ ! -f "$2" ] && [ "$1" != "script" ]; then
    fail "drift: $1 list file is missing"
    return
  fi
  if lists_agree "$SCRIPT_LIST" "$2" "$TMP_ROOT/drift-$1.diff"; then
    ok "drift: $1 list matches the script's list ($(wc -l <"$2" | tr -d ' ') entries, set and order)"
  else
    fail "drift: $1 list differs from the script's list (lines starting - are only in the script, + only in $1): $(grep '^[+-]' "$TMP_ROOT/drift-$1.diff" | grep -v '^[+-][+-]' | tr '\n' ' ')"
  fi
}
[ -f "$SELF_DIR/config.toml" ] || fail "drift: config.toml is missing next to the test (it is one of the three copies of the list)"
[ -f "$SELF_DIR/vsc-extensions.txt" ] || fail "drift: vsc-extensions.txt is missing next to the test (it is one of the three copies of the list)"
check_copy "config.toml" "$CONFIG_LIST"
check_copy "vsc-extensions.txt" "$TXT_LIST"

# --- The drift check detects a mutated copy (#1740) ----------------
# One mutation per copy of the list: append queue.test-drift to a
# mutated copy and assert the same lists_agree diff check_copy uses
# refuses it and names queue.test-drift. Detection is the success
# case here, so it must not increment the suite failure count.
check_mutation() { # check_mutation <label> <list-file>
  mut="$TMP_ROOT/mutant-$1.txt"
  mut_diff="$TMP_ROOT/mutant-$1.diff"
  cp "$2" "$mut"
  echo "queue.test-drift" >>"$mut"
  if lists_agree "$SCRIPT_LIST" "$mut" "$mut_diff"; then
    fail "drift mutation: $1 list with queue.test-drift appended was not detected"
  elif grep -q "queue.test-drift" "$mut_diff"; then
    ok "drift mutation: $1 list with queue.test-drift appended is detected and names queue.test-drift"
  else
    fail "drift mutation: $1 drift was detected but the diff does not name queue.test-drift"
  fi
}
check_mutation "script" "$SCRIPT_LIST"
check_mutation "config.toml" "$CONFIG_LIST"
check_mutation "vsc-extensions.txt" "$TXT_LIST"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "all code-install-extensions checks passed"
harness_summary
