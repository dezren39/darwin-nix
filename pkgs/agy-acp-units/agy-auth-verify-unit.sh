#!/usr/bin/env bash
# agy-auth-verify-unit: the systemd unit wrapper for agy-auth-verify.sh,
# consumed by home-module.nix via pkgs.writeShellScript (readFile) and
# exercised directly by agy-auth-verify-unit.test.sh.
#
# The tracked agy-auth-verify.sh appends exactly one verdict line
# ("<ts> OK ..." / "<ts> FAIL ...") to its log per run and itself
# exits 1 on a FAIL verdict. This wrapper judges the unit by the
# verdict line the run that just executed actually left, so a failed
# login fails the unit — visible in `systemctl --user status` —
# instead of passing silently while lanes launch against a dead login
# (darwin-nix#2356).
#
# Freshness (darwin-nix#2365): the verdict must have been appended by
# THIS run. The wrapper snapshots the log's line count before invoking
# the script and requires the count to have grown afterwards; a run
# that dies before appending (script missing, node/shell failure,
# killed early) leaves the count unchanged and fails the unit with a
# "left no verdict" message, instead of inheriting the previous run's
# verdict — the stale-OK silent pass this guard exists to prevent.
#
# The script path arrives as $1 so systemd expands %h in scriptDir
# before exec.

log="$HOME/.local/state/fleet/agy-auth-verify.log"

lines_before=0
if [ -f "$log" ]; then
  lines_before=$(grep -c '' "$log" || true)
fi

"$1" || true

lines_after=0
if [ -f "$log" ]; then
  lines_after=$(grep -c '' "$log" || true)
fi

if [ "$lines_after" -le "$lines_before" ]; then
  echo "agy-auth-verify: the verify run left no verdict in $log (log lines $lines_before -> $lines_after); refusing to judge by an earlier run's verdict" >&2
  exit 1
fi

last="$(tail -n 1 "$log")"
case "$last" in
  *" OK "*) exit 0 ;;
  *) echo "agy-auth-verify: last verdict is not OK: $last" >&2; exit 1 ;;
esac
