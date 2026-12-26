#!/usr/bin/env bash
# Behaviour test for agy-auth-verify-unit.sh, the systemd unit wrapper
# for agy-auth-verify.sh (darwin-nix#2356, darwin-nix#2365).
#
# The wrapper judges the unit by the verdict line the verify run
# appends to $HOME/.local/state/fleet/agy-auth-verify.log. #2365: it
# used to read the log's last line unconditionally, so a run that died
# before appending (script missing, killed early) inherited the
# previous run's verdict — a stale " OK " line passed the unit even
# though the run verified nothing. The wrapper now snapshots the
# log's line count before the run and requires it to have grown.
#
# Each scenario drives the REAL wrapper with HOME pointed at a fresh
# temp dir and a stub verify script as $1:
#   A  no log yet, stub appends an OK verdict        -> exit 0
#   B  no log yet, stub appends nothing              -> exit 1 (no verdict)
#   C  no log yet, stub appends a FAIL verdict       -> exit 1 (not OK)
#   D  old log lines, stub appends an OK verdict     -> exit 0
#   E  stale OK last line, stub appends nothing      -> exit 1 (no verdict;
#                                                       the #2365 regression)
#   F  stale OK last line, stub appends a FAIL line  -> exit 1 (not OK)
#   G  missing verify script, stale OK last line     -> exit 1 (no verdict)
#   H  concurrent wrapper appends OK while this run's verifier
#      appends nothing (#2617)                       -> exit 1 (no verdict)
#   I  two lines appended during one run (interleaved writer)
#                                                       -> exit 1 (ambiguous)
#   J  FAIL verdict whose reason contains " OK " (#2737)
#                                                       -> exit 1 (not OK)
#   K  bare "OK" with no timestamp field (#2737)      -> exit 1 (not OK)
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SELF_DIR/agy-auth-verify-unit.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

failures=0

# run_wrapper <case-dir> <verify-script> ; sets rc, out, err
run_wrapper() {
  local home=$1 verify=$2
  mkdir -p "$home/.local/state/fleet"
  out=$(HOME="$home" bash "$SCRIPT" "$verify" 2>"$home/stderr")
  rc=$?
  err=$(cat "$home/stderr")
}

# stub_appending <path> <line> <exit-code> : a verify script that
# appends <line> to the log (when non-empty) and exits with the code.
stub_appending() {
  local path=$1 line=$2 code=$3
  cat >"$path" <<STUB
#!/bin/sh
log="\$HOME/.local/state/fleet/agy-auth-verify.log"
mkdir -p "\$(dirname "\$log")"
STUB
  if [ -n "$line" ]; then
    printf 'echo "%s" >>"$log"\n' "$line" >>"$path"
  fi
  printf 'exit %s\n' "$code" >>"$path"
  chmod +x "$path"
}

expect() {
  # expect <name> <want-rc> <stderr-needle-or-empty>
  local name=$1 want_rc=$2 needle=$3
  if [ "$rc" -ne "$want_rc" ]; then
    echo "FAIL: $name (exit $rc, want $want_rc; stderr: $err)" >&2
    failures=$((failures + 1))
    return
  fi
  if [ -n "$needle" ] && ! printf '%s' "$err" | grep -q "$needle"; then
    echo "FAIL: $name (stderr lacks '$needle'; stderr: $err)" >&2
    failures=$((failures + 1))
    return
  fi
  echo "PASS: $name"
}

TS="2026-11-29T00:00:00Z"

# A: no log yet, OK append -> pass
home="$TMP_ROOT/a"
stub_appending "$TMP_ROOT/a-verify.sh" "$TS OK login verified" 0
run_wrapper "$home" "$TMP_ROOT/a-verify.sh"
expect "A ok-append-no prior-log passes" 0 ""

# B: no log yet, no append -> fail, no verdict
home="$TMP_ROOT/b"
stub_appending "$TMP_ROOT/b-verify.sh" "" 0
run_wrapper "$home" "$TMP_ROOT/b-verify.sh"
expect "B no-append-no-prior-log fails" 1 "left no verdict"

# C: no log yet, FAIL append (script itself exits 1) -> fail, not OK
home="$TMP_ROOT/c"
stub_appending "$TMP_ROOT/c-verify.sh" "$TS FAIL login expired" 1
run_wrapper "$home" "$TMP_ROOT/c-verify.sh"
expect "C fail-append fails" 1 "is not OK"

# D: prior log lines, fresh OK append -> pass
home="$TMP_ROOT/d"
mkdir -p "$home/.local/state/fleet"
printf '%s FAIL login expired\n' "$TS" >"$home/.local/state/fleet/agy-auth-verify.log"
stub_appending "$TMP_ROOT/d-verify.sh" "$TS OK login verified" 0
run_wrapper "$home" "$TMP_ROOT/d-verify.sh"
expect "D fresh-ok-append passes" 0 ""

# E: stale OK last line, no append -> fail, no verdict (#2365)
home="$TMP_ROOT/e"
mkdir -p "$home/.local/state/fleet"
printf '%s OK login verified\n' "$TS" >"$home/.local/state/fleet/agy-auth-verify.log"
stub_appending "$TMP_ROOT/e-verify.sh" "" 0
run_wrapper "$home" "$TMP_ROOT/e-verify.sh"
expect "E stale-ok-no-append fails" 1 "left no verdict"

# F: stale OK last line, FAIL append -> fail, not OK
home="$TMP_ROOT/f"
mkdir -p "$home/.local/state/fleet"
printf '%s OK login verified\n' "$TS" >"$home/.local/state/fleet/agy-auth-verify.log"
stub_appending "$TMP_ROOT/f-verify.sh" "$TS FAIL login expired" 1
run_wrapper "$home" "$TMP_ROOT/f-verify.sh"
expect "F stale-ok-fail-append fails" 1 "is not OK"

# G: verify script missing entirely, stale OK last line -> fail
home="$TMP_ROOT/g"
mkdir -p "$home/.local/state/fleet"
printf '%s OK login verified\n' "$TS" >"$home/.local/state/fleet/agy-auth-verify.log"
run_wrapper "$home" "$TMP_ROOT/no-such-verify.sh"
expect "G missing-script fails" 1 "left no verdict"

# H: concurrent invocation's verdict must not satisfy this run (#2617).
# First wrapper: verifier sleeps, then appends OK. Second wrapper
# started during that sleep: its verifier appends nothing. Without
# the lock the second run snapshots before the OK lands and passes
# on the first run's line; with it, the second run waits, snapshots
# after, and fails with no verdict of its own.
home="$TMP_ROOT/h"
mkdir -p "$home/.local/state/fleet"
cat >"$TMP_ROOT/h-slow-ok.sh" <<'STUB'
#!/bin/sh
sleep 2
echo "2026-11-29T00:00:00Z OK concurrent invocation" >>"$HOME/.local/state/fleet/agy-auth-verify.log"
exit 0
STUB
chmod +x "$TMP_ROOT/h-slow-ok.sh"
stub_appending "$TMP_ROOT/h-none.sh" "" 0
HOME="$home" bash "$SCRIPT" "$TMP_ROOT/h-slow-ok.sh" >"$home/out1" 2>"$home/err1" &
first_pid=$!
sleep 1
run_wrapper "$home" "$TMP_ROOT/h-none.sh"
expect "H concurrent-ok-does-not-satisfy-verdictless-run fails" 1 "left no verdict"
wait "$first_pid"; first_rc=$?
[ "$first_rc" -eq 0 ]; check_h=$?
if [ "$check_h" -ne 0 ]; then
  echo "FAIL: H first concurrent run should pass on its own OK (exit $first_rc)" >&2
  failures=$((failures + 1))
else
  echo "PASS: H first concurrent run passes on its own OK"
fi

# I: interleaved writer appends alongside this run's verdict.
home="$TMP_ROOT/i"
mkdir -p "$home/.local/state/fleet"
cat >"$TMP_ROOT/i-two.sh" <<'STUB'
#!/bin/sh
log="$HOME/.local/state/fleet/agy-auth-verify.log"
echo "2026-11-29T00:00:00Z OK other writer" >>"$log"
echo "2026-11-29T00:00:01Z OK own verdict" >>"$log"
exit 0
STUB
chmod +x "$TMP_ROOT/i-two.sh"
run_wrapper "$home" "$TMP_ROOT/i-two.sh"
expect "I two-appended-lines-is-ambiguous fails" 1 "expected exactly 1"

# J: FAIL verdict mentioning OK in its reason must not pass (#2737).
# The old substring match for " OK " exited 0 on this line.
home="$TMP_ROOT/j"
stub_appending "$TMP_ROOT/j-verify.sh" "$TS FAIL login not OK: token expired" 1
run_wrapper "$home" "$TMP_ROOT/j-verify.sh"
expect "J fail-verdict-mentioning-ok fails" 1 "is not OK"

# K: bare OK with no timestamp field is not a verdict line (#2737).
home="$TMP_ROOT/k"
stub_appending "$TMP_ROOT/k-verify.sh" "OK" 0
run_wrapper "$home" "$TMP_ROOT/k-verify.sh"
expect "K bare-ok-no-timestamp fails" 1 "is not OK"

if [ "$failures" -gt 0 ]; then
  echo "agy-auth-verify-unit.test.sh: $failures scenario(s) failed" >&2
  exit 1
fi
echo "agy-auth-verify-unit.test.sh: all scenarios passed"
