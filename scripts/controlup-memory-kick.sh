#!/bin/bash
# Restarts ControlUp Edge DX's CoreAgent when its memory footprint passes a
# threshold. Drewry, 2026-12-15: CoreAgent leaked to 58-62 GB (mostly
# compressed) in about 20 hours and pushed swap to 22 GB; a restart dropped it
# to 30 MB. Run by the launchd daemon org.nixos.controlup-memory-kick.
#
# The reading is top's MEM column, the physical footprint, which counts
# compressed pages (RSS does not). Only CoreAgent's own launchd job is
# restarted; nothing else is touched. Each kick is logged with time and size.
#
# Overrides, for tests only: CONTROLUP_KICK_READING (a MEM string such as
# "5G" instead of reading top), CONTROLUP_KICK_LAUNCHCTL (a stand-in for
# launchctl), CONTROLUP_KICK_LOG, CONTROLUP_KICK_THRESHOLD_BYTES.
set -u
PATH=/usr/bin:/bin:$PATH
agent_path=/usr/local/com.controlup.edgedx.agent/Bin/CoreAgent
label=system/com.controlup.edgedx.agent
threshold=${CONTROLUP_KICK_THRESHOLD_BYTES:-4294967296}
log=${CONTROLUP_KICK_LOG:-/var/log/controlup-kick.log}
launchctl=${CONTROLUP_KICK_LAUNCHCTL:-/bin/launchctl}

# The threshold feeds a bash arithmetic comparison, where a
# non-numeric value is read as a variable name (unset = 0): an
# unvalidated CONTROLUP_KICK_THRESHOLD_BYTES=abc would make every
# positive footprint "exceed" it and kick CoreAgent (#2711).
# Reject anything but a plain decimal of at most 18 digits before
# any reading or kick.
if [[ ! $threshold =~ ^[0-9]{1,18}$ ]]; then
  echo "controlup-memory-kick: invalid CONTROLUP_KICK_THRESHOLD_BYTES '${threshold}'; not kicked" >&2
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) invalid threshold '${threshold}'; not kicked" >>"$log"
  exit 1
fi

# "28M", "7008K", "61G", "1024B", "3.5G+" -> bytes; empty on anything else.
to_bytes() {
  local value=${1%[+-]}
  local number=${value%[BKMGT]} unit=${value: -1}
  [[ $number =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
  local scale
  case $unit in
    B) scale=1 ;;
    K) scale=1024 ;;
    M) scale=1048576 ;;
    G) scale=1073741824 ;;
    T) scale=1099511627776 ;;
    *) return 1 ;;
  esac
  # Cap below 2^63 (#2818): an uncapped conversion of an absurd
  # reading (8388608T is exactly 2^63 bytes) wraps negative/zero in
  # the bash arithmetic comparison below and the kick is skipped.
  awk -v n="$number" -v s="$scale" 'BEGIN { b = n * s; if (b > 9000000000000000000) b = 9000000000000000000; printf "%.0f\n", b }'
}

if [[ -n ${CONTROLUP_KICK_READING:-} ]]; then
  pid=test
  reading=$CONTROLUP_KICK_READING
else
  pid=$(/usr/bin/pgrep -f "^${agent_path} " | /usr/bin/head -n 1)
  [[ -n $pid ]] || exit 0
  reading=$(/usr/bin/top -l 1 -pid "$pid" -stats mem | /usr/bin/tail -n 1 | /usr/bin/tr -d ' ')
fi

bytes=$(to_bytes "$reading") || {
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) unreadable footprint '${reading}' for pid ${pid}; not kicked" >>"$log"
  exit 0
}

if ((bytes > threshold)); then
  if "$launchctl" kickstart -k "$label"; then
    result=kicked
  else
    result="kick failed ($?)"
  fi
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) ${result} ${label} pid ${pid} footprint ${reading} (${bytes} bytes > ${threshold})" >>"$log"
fi
