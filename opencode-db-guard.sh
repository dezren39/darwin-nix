#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# opencode-db-guard.sh -- detect, contain and survive damage to the live
# OpenCode database (~/.local/share/opencode/opencode.db).
#
# WHY THIS EXISTS (2026-12-14 incident)
#   At 20:50:49 local a second opencode process claimed the live database
#   (opencode.db.owner.json, "continuity": "core") while OpenChamber's managed
#   server was writing to it, and the file became "database disk image is
#   malformed". Nothing noticed: the server logged 7,016 malformed errors and
#   297 disk I/O errors over two hours while every session looked alive but
#   persisted nothing. At 22:40 a restarted server bootstrapped an empty schema
#   over it. The only copy left was a 10:37 deploy backup, so roughly ten hours
#   of sessions were lost. Each subcommand below closes one of those gaps:
#
#   check    (every 5 min, launchd) -- the detector.
#            * new "malformed" / "not a database" / "disk I/O error" lines in
#              opencode's log since the last check,
#            * the database file missing, unreadable, or its session_v2 table
#              missing,
#            * session_v2 row count dropping more than MAX_DROP_PCT below the
#              high-water mark (the 22:40 failure: 32,781 -> 0),
#            any of which is an INCIDENT: clone db/-wal/-shm/owner.json into
#            backup/incident-<ts>/ immediately (APFS clonefile: instant, so the
#            damaged-but-recoverable file is preserved before anything can
#            bootstrap over it), take an APFS local snapshot, write the
#            QUARANTINE marker, stop the OpenChamber job and every opencode
#            process holding the file (so no more work goes into a file that
#            cannot persist it), and alert loudly (macOS notification + optional
#            alert command, e.g. the Lead Teams bridge). Repeats the alert every
#            ALERT_REPEAT_S while quarantined.
#            * Also enforces single ownership: any `opencode ... serve
#              --service` holding the file is terminated (the competing
#              service from commit 3e5ee9b6), and more than one opencode server,
#              or any unknown process, holding the file raises an alert.
#   gate     (OpenChamber's start script) -- refuses to start while
#            QUARANTINE exists, while the database is missing although a
#            high-water mark says one existed, or while it holds far fewer
#            sessions than the mark. This is what stops "start a server, let
#            it bootstrap an empty schema" from ever happening silently again.
#   accept   -- after a deliberate bulk delete (session prune / vacuum), reset
#            the high-water mark to the current count. Requires --reason.
#   release  -- clear QUARANTINE after a human has looked (or restored).
#            Requires --reason; refuses while the database is still unhealthy
#            unless --force.
#   status   -- print state.
#   offsite  -- compress the newest proven backup (backup/YYYYMMDDTHHMMSS from
#            opencode-db-backup.sh) plus small state directories into DEST
#            (OneDrive), verify the archive, publish atomically, keep --keep.
#
# Test seams (opencode-db-guard.test.sh):
#   OPENCODE_DB_PATH                database (default ~/.local/share/opencode/opencode.db)
#   OPENCODE_DB_GUARD_STATE         state dir (default ~/.local/state/opencode-db-guard)
#   OPENCODE_DB_GUARD_LOG           opencode log (default ~/.local/share/opencode/log/opencode.log)
#   OPENCODE_DB_SQLITE3             sqlite3 (default /usr/bin/sqlite3)
#   OPENCODE_DB_CLONE_CP            clone copy (default "/bin/cp -c"; word-split)
#   OPENCODE_DB_GUARD_SNAPSHOT_CMD  snapshot (default "/usr/bin/tmutil localsnapshot"; "" disables)
#   OPENCODE_DB_GUARD_NOTIFY_CMD    notifier, gets title and message as args
#                                   (default: osascript display notification)
#   OPENCODE_DB_GUARD_ALERT_CMD     extra alert command, gets the message as $1 (optional)
#   OPENCODE_DB_GUARD_EVENT_CMD     service-event binary (optional)
#   OPENCODE_DB_GUARD_LSOF          lsof (default /usr/sbin/lsof)
#   OPENCODE_DB_GUARD_PS            ps (default /bin/ps)
#   OPENCODE_DB_GUARD_STOP_CMD      stops OpenChamber on incident (word-split; "" disables)
#   OPENCODE_DB_GUARD_KILL          kill (default /bin/kill)
#   OPENCODE_DB_GUARD_MAX_DROP_PCT  allowed session drop below the mark (default 10)
#   OPENCODE_DB_GUARD_ALERT_REPEAT_S  re-alert interval (default 900)
#   OPENCODE_DB_GUARD_GATE_SLEEP    seconds gate sleeps before refusing (default 60;
#                                   KeepAlive would otherwise respawn every 5 s)
#   OPENCODE_DB_GUARD_GATE_FOR      service name in gate messages (default OpenChamber)
#   OPENCODE_DB_GUARD_ZSTD          zstd (default: zstd on PATH)
set -euo pipefail

prog=opencode-db-guard
db="${OPENCODE_DB_PATH:-$HOME/.local/share/opencode/opencode.db}"
state="${OPENCODE_DB_GUARD_STATE:-$HOME/.local/state/opencode-db-guard}"
oclog="${OPENCODE_DB_GUARD_LOG:-$HOME/.local/share/opencode/log/opencode.log}"
sqlite3_bin="${OPENCODE_DB_SQLITE3:-/usr/bin/sqlite3}"
clone_cp="${OPENCODE_DB_CLONE_CP:-/bin/cp -c}"
snapshot_cmd="${OPENCODE_DB_GUARD_SNAPSHOT_CMD-/usr/bin/tmutil localsnapshot}"
notify_cmd="${OPENCODE_DB_GUARD_NOTIFY_CMD-}"
alert_cmd="${OPENCODE_DB_GUARD_ALERT_CMD-}"
event_cmd="${OPENCODE_DB_GUARD_EVENT_CMD-}"
lsof_bin="${OPENCODE_DB_GUARD_LSOF:-/usr/sbin/lsof}"
ps_bin="${OPENCODE_DB_GUARD_PS:-/bin/ps}"
stop_cmd="${OPENCODE_DB_GUARD_STOP_CMD-}"
kill_bin="${OPENCODE_DB_GUARD_KILL:-/bin/kill}"
max_drop_pct="${OPENCODE_DB_GUARD_MAX_DROP_PCT:-10}"
alert_repeat_s="${OPENCODE_DB_GUARD_ALERT_REPEAT_S:-900}"
gate_sleep="${OPENCODE_DB_GUARD_GATE_SLEEP:-60}"
gate_for="${OPENCODE_DB_GUARD_GATE_FOR:-OpenChamber}"
zstd_bin="${OPENCODE_DB_GUARD_ZSTD:-zstd}"

quarantine="$state/QUARANTINE"
mark="$state/watermark"
offset_file="$state/log-offset"
backup_root="$(dirname "$db")/backup"

# Log lines that mean the file itself is damaged. Not "database is locked"
# (contention, not damage).
damage_re='database disk image is malformed|file is not a database|disk I/O error|SQLITE_CORRUPT|SQLITE_NOTADB|SQLITE_IOERR'

usage() {
  cat <<'EOF'
usage: opencode-db-guard.sh check
       opencode-db-guard.sh gate
       opencode-db-guard.sh status
       opencode-db-guard.sh accept --reason TEXT
       opencode-db-guard.sh release --reason TEXT [--force]
       opencode-db-guard.sh offsite --dest DIR [--keep N] [--state-path PATH]...
EOF
}

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
epoch() { date +%s; }
say() { echo "$(now) $prog: $*"; }
die() { echo "$prog: $*" >&2; exit 2; }

event() {
  [ -n "$event_cmd" ] && [ -x "$event_cmd" ] || return 0
  "$event_cmd" opencode-db-guard "$@" >/dev/null 2>&1 || true
}

notify() { # title message
  if [ -n "$notify_cmd" ]; then
    $notify_cmd "$1" "$2" >/dev/null 2>&1 || true
  elif [ -x /usr/bin/osascript ]; then
    # Pass text as argv so quotes in the message cannot break the script.
    /usr/bin/osascript -e 'on run argv' \
      -e 'display notification (item 2 of argv) with title (item 1 of argv) sound name "Basso"' \
      -e 'end run' "$1" "$2" >/dev/null 2>&1 || true
  fi
}

alert() { # key message -- rate limited per key
  local key="$1" msg="$2" f="$state/alert-$1" last=0
  [ -f "$f" ] && last="$(cat "$f" 2>/dev/null || echo 0)"
  case "$last" in '' | *[!0-9]*) last=0 ;; esac
  if [ $(($(epoch) - last)) -lt "$alert_repeat_s" ]; then
    say "alert suppressed (repeat window): $msg"
    return 0
  fi
  epoch >"$f"
  say "ALERT: $msg"
  notify "OpenCode database guard" "$msg"
  if [ -n "$alert_cmd" ] && [ -x "${alert_cmd%% *}" ]; then
    $alert_cmd "OpenCode database guard: $msg" >/dev/null 2>&1 || true
  fi
  event "alert.$key"
}

# session_v2 count, or non-zero with the sqlite error on stdout.
session_count() {
  "$sqlite3_bin" -readonly -cmd '.timeout 15000' "$db" \
    'select count(*) from session_v2;' 2>&1
}

read_mark() { # sets mark_sessions (empty when no mark)
  mark_sessions=""
  [ -f "$mark" ] || return 0
  mark_sessions="$(sed -n 's/^sessions=//p' "$mark" | head -n 1)"
  case "$mark_sessions" in '' | *[!0-9]*) mark_sessions="" ;; esac
}

write_mark() { # sessions reason
  mkdir -p "$state"
  printf 'sessions=%s\nupdated=%s\nreason=%s\n' "$1" "$(now)" "$2" >"$mark.tmp"
  mv -f "$mark.tmp" "$mark"
}

# Health of the file right now. Sets health_ok (1/0), health_reason, sessions.
assess() {
  health_ok=1 health_reason="" sessions=""
  read_mark
  if [ ! -e "$db" ]; then
    health_ok=0 health_reason="database file $db is missing"
    return 0
  fi
  local out
  if ! out="$(session_count)"; then
    health_ok=0 health_reason="database unreadable: $(printf '%s' "$out" | head -n 1)"
    return 0
  fi
  case "$out" in '' | *[!0-9]*)
    health_ok=0 health_reason="unexpected session count output: $(printf '%s' "$out" | head -n 1)"
    return 0 ;;
  esac
  sessions="$out"
  if [ -n "$mark_sessions" ] && [ "$mark_sessions" -gt 0 ]; then
    local floor=$((mark_sessions - mark_sessions * max_drop_pct / 100))
    if [ "$sessions" -lt "$floor" ]; then
      health_ok=0
      health_reason="session count fell from high-water mark $mark_sessions to $sessions (more than ${max_drop_pct}%)"
    fi
  fi
}

# New damage lines in opencode's log since the last check. First run starts at
# the end of the log so old, already-handled errors do not trip it.
scan_log() { # sets log_hits, log_sample
  log_hits=0 log_sample=""
  [ -f "$oclog" ] || return 0
  local size off=""
  size="$(wc -c <"$oclog" | tr -d ' ')"
  [ -f "$offset_file" ] && off="$(cat "$offset_file" 2>/dev/null || true)"
  case "$off" in '' | *[!0-9]*)
    mkdir -p "$state"
    echo "$size" >"$offset_file"
    return 0 ;;
  esac
  [ "$size" -lt "$off" ] && off=0 # rotated or truncated
  if [ "$size" -gt "$off" ]; then
    local chunk
    chunk="$(tail -c +"$((off + 1))" "$oclog" | head -c "$((size - off))" | LC_ALL=C grep -E "$damage_re" || true)"
    if [ -n "$chunk" ]; then
      log_hits="$(printf '%s\n' "$chunk" | wc -l | tr -d ' ')"
      log_sample="$(printf '%s\n' "$chunk" | head -n 1 | cut -c1-300)"
    fi
  fi
  echo "$size" >"$offset_file"
}

# pid<TAB>command for every process holding the database or its WAL open.
holders() {
  local pids p
  pids="$("$lsof_bin" -t -- "$db" "$db-wal" 2>/dev/null | sort -u || true)"
  for p in $pids; do
    [ "$p" = "$$" ] && continue
    printf '%s\t%s\n' "$p" "$("$ps_bin" -o command= -p "$p" 2>/dev/null || true)"
  done
}

is_opencode_server() { case "$1" in *opencode*" serve"*) return 0 ;; esac; return 1; }
is_service() { case "$1" in *opencode*" serve"*--service*) return 0 ;; esac; return 1; }
is_known_reader() { case "$1" in *litestream*|*sqlite3*|*opencode-db-guard*|*opencode-db-backup*) return 0 ;; esac; return 1; }

enforce_single_owner() {
  local pid cmd servers=0 unknown=""
  while IFS=$'\t' read -r pid cmd; do
    [ -n "$pid" ] || continue
    if is_service "$cmd"; then
      say "terminating competing opencode service pid $pid: $cmd"
      "$kill_bin" -TERM "$pid" 2>/dev/null || true
      alert "competing-service" "Stopped a competing 'opencode serve --service' (pid $pid) that had the live database open. Only OpenChamber's managed server may own it."
      event competing-service.killed pid="$pid"
    elif is_opencode_server "$cmd"; then
      servers=$((servers + 1))
    elif ! is_known_reader "$cmd"; then
      unknown="$unknown pid $pid (${cmd:0:120});"
    fi
  done < <(holders)
  if [ "$servers" -gt 1 ]; then
    alert "multiple-servers" "$servers opencode servers have the live database open at once. This is how the 2026-12-14 corruption started; stop all but OpenChamber's."
  fi
  if [ -n "$unknown" ]; then
    alert "unknown-holder" "Unexpected process has the live database open:$unknown"
  fi
}

stop_writers() {
  if [ -n "$stop_cmd" ]; then
    say "stopping OpenChamber: $stop_cmd"
    $stop_cmd >/dev/null 2>&1 || true
  fi
  local pid cmd
  while IFS=$'\t' read -r pid cmd; do
    [ -n "$pid" ] || continue
    if is_opencode_server "$cmd"; then
      say "terminating opencode writer pid $pid"
      "$kill_bin" -TERM "$pid" 2>/dev/null || true
    fi
  done < <(holders)
}

incident() { # reason
  local reason="$1" ts dir f
  mkdir -p "$state"
  if [ -f "$quarantine" ]; then
    alert "quarantined" "Still quarantined: $(sed -n 's/^reason=//p' "$quarantine" | head -n 1). Restore or inspect, then run: opencode-db-guard release --reason '...'"
    return 0
  fi
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  dir="$backup_root/incident-$ts"
  mkdir -p "$dir"
  # Preserve first, ask questions later: clonefile is instant and shares
  # blocks, so this costs nothing until the live file changes.
  for f in "$db" "$db-wal" "$db-shm" "$db.owner.json"; do
    if [ -e "$f" ]; then
      $clone_cp "$f" "$dir/" 2>>"$dir/clone-errors.txt" || say "clone of $f failed"
    fi
  done
  printf 'time=%s\nreason=%s\n' "$(now)" "$reason" >"$dir/reason.txt"
  [ -f "$oclog" ] && tail -n 400 "$oclog" >"$dir/opencode.log.tail" 2>/dev/null || true
  holders >"$dir/holders.txt" 2>/dev/null || true
  if [ -n "$snapshot_cmd" ]; then
    $snapshot_cmd >>"$dir/snapshot.txt" 2>&1 || say "snapshot failed"
  fi
  printf 'time=%s\nreason=%s\nincident=%s\n' "$(now)" "$reason" "$dir" >"$quarantine"
  stop_writers
  event incident reason="$reason" dir="$dir"
  alert "quarantined" "INCIDENT: $reason. Damaged files preserved in $dir. OpenChamber stopped and will refuse to start until: opencode-db-guard release --reason '...'"
  say "incident recorded in $dir"
}

cmd_check() {
  [ $# -eq 0 ] || { usage >&2; exit 2; }
  mkdir -p "$state"
  scan_log
  assess
  local problem=""
  if [ "$log_hits" -gt 0 ]; then
    problem="opencode logged $log_hits database-damage error(s), e.g. $log_sample"
  elif [ "$health_ok" -ne 1 ]; then
    problem="$health_reason"
  fi
  if [ -n "$problem" ]; then
    incident "$problem"
    exit 3
  fi
  if [ -f "$quarantine" ]; then
    incident "(already quarantined)"
    exit 3
  fi
  enforce_single_owner
  read_mark
  if [ -z "$mark_sessions" ] || [ "$sessions" -gt "$mark_sessions" ]; then
    write_mark "$sessions" "check ratchet"
  fi
  say "ok: $sessions sessions (high-water ${mark_sessions:-$sessions})"
}

cmd_gate() {
  [ $# -eq 0 ] || { usage >&2; exit 2; }
  local why=""
  if [ -f "$quarantine" ]; then
    why="quarantined ($(sed -n 's/^reason=//p' "$quarantine" | head -n 1))"
  else
    read_mark
    if [ -n "$mark_sessions" ]; then
      assess
      [ "$health_ok" -eq 1 ] || why="$health_reason"
    fi
  fi
  if [ -n "$why" ]; then
    echo "$prog: refusing to start ${gate_for}: $why" >&2
    echo "$prog: inspect, restore if needed, then: opencode-db-guard release --reason '...' (or accept, after a deliberate bulk delete)" >&2
    event gate.refused reason="$why"
    alert "gate" "Refused to start ${gate_for}: $why"
    sleep "$gate_sleep"
    exit 1
  fi
}

need_reason() { [ -n "$1" ] || die "$2 requires --reason TEXT"; }

cmd_accept() {
  local reason=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --reason) [ $# -ge 2 ] || die "--reason needs a value"; reason="$2"; shift 2 ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  need_reason "$reason" accept
  local out
  out="$(session_count)" || die "database unreadable: $out"
  case "$out" in '' | *[!0-9]*) die "unexpected session count: $out" ;; esac
  write_mark "$out" "accept: $reason"
  event accept sessions="$out"
  say "high-water mark set to $out sessions ($reason)"
}

cmd_release() {
  local reason="" force=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --reason) [ $# -ge 2 ] || die "--reason needs a value"; reason="$2"; shift 2 ;;
      --force) force=1; shift ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  need_reason "$reason" release
  [ -f "$quarantine" ] || { say "not quarantined"; return 0; }
  assess
  if [ "$health_ok" -ne 1 ] && [ "$force" -ne 1 ]; then
    die "database still unhealthy ($health_reason); restore it first, or pass --force"
  fi
  mkdir -p "$state/history"
  { cat "$quarantine"; printf 'released=%s\nrelease_reason=%s\n' "$(now)" "$reason"; } \
    >"$state/history/quarantine-$(date -u +%Y%m%dT%H%M%SZ)"
  rm -f "$quarantine" "$state"/alert-*
  # Restart the log scan at the current end so the errors that caused this
  # incident do not immediately cause another one.
  [ -f "$oclog" ] && wc -c <"$oclog" | tr -d ' ' >"$offset_file"
  [ -n "$sessions" ] && write_mark "$sessions" "release: $reason"
  event release
  say "quarantine released ($reason)"
}

cmd_status() {
  assess
  echo "database: $db"
  echo "healthy: $([ "$health_ok" -eq 1 ] && echo yes || echo "no ($health_reason)")"
  echo "sessions: ${sessions:-?}  high-water: ${mark_sessions:-none}"
  if [ -f "$quarantine" ]; then echo "QUARANTINED:"; sed 's/^/  /' "$quarantine"; else echo "quarantine: none"; fi
  local newest
  newest="$(newest_backup || true)"
  echo "newest proven backup: ${newest:-none}"
}

newest_backup() {
  [ -d "$backup_root" ] || return 1
  local d best=""
  for d in "$backup_root"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]; do
    [ -f "$d/opencode.db" ] || continue
    best="$d"
  done
  [ -n "$best" ] && echo "$best"
}

prune_keep() { # dir glob keep
  local dir="$1" glob="$2" keep="$3" n=0 f
  # Newest first by name (names embed UTC timestamps).
  for f in $(cd "$dir" && ls -1 $glob 2>/dev/null | sort -r); do
    n=$((n + 1))
    if [ "$n" -gt "$keep" ]; then
      say "offsite retention: removing $dir/$f"
      rm -f -- "${dir:?}/$f"
    fi
  done
}

publish_archive() { # dest name (stdin = tar stream)
  local dest="$1" name="$2" part="$1/.$2.partial"
  "$zstd_bin" -q -T0 -6 -f -o "$part" || { rm -f "$part"; return 1; }
  "$zstd_bin" -q -t "$part" || { rm -f "$part"; return 1; }
  mv -f "$part" "$dest/$name"
  say "offsite: published $dest/$name"
}

cmd_offsite() {
  local dest="" keep=28 paths=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --dest) [ $# -ge 2 ] || die "--dest needs a value"; dest="$2"; shift 2 ;;
      --keep) [ $# -ge 2 ] || die "--keep needs a value"; keep="$2"; shift 2 ;;
      --state-path) [ $# -ge 2 ] || die "--state-path needs a value"; paths+=("$2"); shift 2 ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  [ -n "$dest" ] || die "offsite requires --dest DIR"
  case "$keep" in '' | *[!0-9]* | 0) die "--keep must be a positive integer" ;; esac
  [ -d "$(dirname "$dest")" ] || die "destination parent $(dirname "$dest") does not exist (is OneDrive running?)"
  mkdir -p "$dest/db" "$dest/state"
  local rc=0 src name ts
  if src="$(newest_backup)"; then
    name="opencode-$(basename "$src").tar.zst"
    if [ -f "$dest/db/$name" ]; then
      say "offsite: $name already exported"
    else
      (cd "$src" && tar -cf - .) | publish_archive "$dest/db" "$name" || { say "offsite: export of $src failed"; rc=1; }
    fi
    prune_keep "$dest/db" 'opencode-*.tar.zst' "$keep"
  else
    say "offsite: no proven backup under $backup_root yet"
    rc=1
  fi
  if [ "${#paths[@]}" -gt 0 ]; then
    local existing=() p
    for p in "${paths[@]}"; do [ -e "$p" ] && existing+=("$p"); done
    if [ "${#existing[@]}" -gt 0 ]; then
      ts="$(date -u +%Y%m%dT%H%M%SZ)"
      # Large local caches are rebuilt by their owners; skip them.
      tar -cf - --exclude '*.sqlite' --exclude '*.sqlite-wal' --exclude '*.sqlite-shm' \
        --exclude 'node_modules' "${existing[@]}" 2>/dev/null \
        | publish_archive "$dest/state" "state-$ts.tar.zst" || { say "offsite: state export failed"; rc=1; }
      prune_keep "$dest/state" 'state-*.tar.zst' "$keep"
    fi
  fi
  return "$rc"
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
sub="$1"
shift
case "$sub" in
  check) cmd_check "$@" ;;
  gate) cmd_gate "$@" ;;
  accept) cmd_accept "$@" ;;
  release) cmd_release "$@" ;;
  status) cmd_status "$@" ;;
  offsite) cmd_offsite "$@" ;;
  -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
