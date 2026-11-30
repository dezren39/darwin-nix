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
#!/usr/bin/env bash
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

if [ "$failures" -gt 0 ]; then
  echo "agy-auth-verify-unit.test.sh: $failures scenario(s) failed" >&2
  exit 1
fi
echo "agy-auth-verify-unit.test.sh: all scenarios passed"
