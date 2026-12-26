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
mkdir -p "$(dirname "$log")"

# Invocation association (darwin-nix#2617): the verdict log is shared,
# so line-count growth alone let a CONCURRENT invocation's OK line
# satisfy a run that left no verdict of its own. Hold an exclusive
# lock across snapshot -> verifier -> verdict read, so wrapper runs
# serialize and the snapshot is taken only after any peer's verdict
# is already in the log. Fail closed if flock is unavailable rather
# than judging by an unassociated line. Exactly one appended line is
# also required below: extra lines mean another writer interleaved,
# which is ambiguous evidence, not proof.
flock_bin="$(command -v flock || true)"
if [ -z "$flock_bin" ] && [ -x /run/current-system/sw/bin/flock ]; then
  flock_bin=/run/current-system/sw/bin/flock
fi
if [ -z "$flock_bin" ]; then
  echo "agy-auth-verify: flock not found; refusing to judge by an unassociated verdict line" >&2
  exit 1
fi
exec 9>"$log.lock"
if ! "$flock_bin" 9; then
  echo "agy-auth-verify: could not lock $log.lock; refusing to judge by an unassociated verdict line" >&2
  exit 1
fi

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

if [ "$lines_after" -ne $((lines_before + 1)) ]; then
  echo "agy-auth-verify: $((lines_after - lines_before)) verdict lines appended during the run, expected exactly 1; another writer interleaved, refusing to judge by an unassociated verdict" >&2
  exit 1
fi

last="$(tail -n 1 "$log")"
# Judge only the verdict field (#2737): the format is "<ts> OK ..." /
# "<ts> FAIL ...", so the verdict is the second field. A substring
# match for " OK " passed a FAIL verdict whose reason mentioned OK
# ("FAIL login not OK: token expired") -- a dead login passing the
# unit. A line with no timestamp field has no verdict at all.
verdict=""
case "$last" in
  *" "*) verdict="${last#* }" ;;
esac
case "$verdict" in
  OK|OK\ *) exit 0 ;;
  *) echo "agy-auth-verify: last verdict is not OK: $last" >&2; exit 1 ;;
esac
