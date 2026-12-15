#!/usr/bin/env bash
# Tests scripts/controlup-memory-kick.sh with fake footprint readings and a
# stand-in launchctl that records its arguments instead of restarting anything.
# Oracle: the 4 GiB threshold (4294967296 bytes) and top's K/M/G units.
#
# Usage: bash tests/controlup-memory-kick.sh [repo-root]
set -u
root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
script="$root/scripts/controlup-memory-kick.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
{
  echo "#!$(command -v bash)"
  echo 'echo "$*" >>"$STUB_CALLS"'
} >"$work/launchctl"
chmod +x "$work/launchctl"
failures=0

check() {
  local reading=$1 want=$2
  : >"$work/calls"
  : >"$work/log"
  STUB_CALLS="$work/calls" CONTROLUP_KICK_READING="$reading" CONTROLUP_KICK_LAUNCHCTL="$work/launchctl" \
    CONTROLUP_KICK_LOG="$work/log" bash "$script"
  local got=skip
  [ -s "$work/calls" ] && got=kick
  if [ "$got" != "$want" ]; then
    echo "FAIL reading=$reading want=$want got=$got" >&2
    failures=$((failures + 1))
    return
  fi
  if [ "$want" = kick ]; then
    if [ "$(cat "$work/calls")" != "kickstart -k system/com.controlup.edgedx.agent" ]; then
      echo "FAIL reading=$reading launchctl called with: $(cat "$work/calls")" >&2
      failures=$((failures + 1))
    fi
    if ! grep -q "kicked system/com.controlup.edgedx.agent pid test footprint $reading" "$work/log"; then
      echo "FAIL reading=$reading log missing kick line: $(cat "$work/log")" >&2
      failures=$((failures + 1))
    fi
  elif [ -s "$work/log" ] && ! grep -q "unreadable" "$work/log"; then
    echo "FAIL reading=$reading logged without a kick: $(cat "$work/log")" >&2
    failures=$((failures + 1))
  fi
}

check 30M skip
check 7008K skip
check 3G skip
check 4G skip # exactly the threshold is not over it
check 4096M skip
check 4097M kick
check 4.5G kick
check 61G kick
check 61G+ kick
check 2G- skip
check 4194305K kick
check 1T kick
check garbage skip
check 5X skip

: >"$work/log"
CONTROLUP_KICK_READING=junk CONTROLUP_KICK_LAUNCHCTL="$work/launchctl" CONTROLUP_KICK_LOG="$work/log" bash "$script"
grep -q "unreadable footprint 'junk'" "$work/log" || {
  echo "FAIL an unreadable reading is not logged" >&2
  failures=$((failures + 1))
}

if [ "$failures" -gt 0 ]; then
  echo "controlup-memory-kick: $failures failure(s)" >&2
  exit 1
fi
echo "controlup-memory-kick: all cases pass"
