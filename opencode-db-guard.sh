#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# opencode-db-guard.sh -- detect, contain and survive damage to the live
# OpenCode database (~/.local/share/opencode/opencode.db).
#
# WHY THIS EXISTS (2026-12-15 incident, CAUSE.md)
#   At 2026-12-15T02:50:49Z an uncommitted OpenChamber handover test fake
#   inherited OPENCODE_DB pointing at the live 29 GB database and truncated
#   it in place via fs.writeFileSync(database, ''). That bypasses SQLite
#   locking completely. Nothing noticed for ~2 hours while the running
#   OpenCode logged thousands of malformed/I/O errors; a later server start
#   came up on a damaged/small file. Each subcommand below closes one gap:
#
#   check    (every 5 min, launchd) -- the detector.
#            * new "malformed" / "not a database" / "disk I/O error" lines in
#              opencode's log since the last check (streamed with awk to avoid
#              SIGPIPE on multi-MB error storms),
#            * the database file missing, empty, unreadable, or missing
#              session_v2, or holding 0 native sessions without explicit accept,
#            * session_v2 row count dropping more than MAX_DROP_PCT below the
#              high-water mark,
#            any of which is an INCIDENT: write QUARANTINE atomically FIRST
#            (before capture-dir creation, slow clone/snapshot/stop steps, and
#            before advancing the error log offset), preserve damaged files
#            best-effort by APFS clone into backup/incident-<ts>/, take an APFS
#            local snapshot, request containment of configured writers (SIGTERM
#            -- reported truthfully, not claimed to be a process freeze), and
#            alert loudly.
#            * Also reports process diagnostics (competing `--service` holders,
#              multiple servers, unknown holders) without auto-killing during
#              routine healthy checks.
#   gate     (OpenChamber's start script and optional Litestream job) -- always
#            checks the database even before any watermark exists: refuses
#            while QUARANTINE exists, or while the database is missing, 0-byte,
#            non-SQLite, missing session_v2, holds 0 native sessions without
#            explicit accept, or sits below the high-water mark. Seeds the
#            initial watermark atomically on first healthy positive-session run.
#   accept   -- after a deliberate bulk delete or deliberate older restore,
#            reset the high-water mark to the current session_v2 count.
#            Requires --reason; requires --allow-zero to accept 0 sessions.
#   release  -- clear QUARANTINE after a human has inspected or restored.
#            Requires --reason; refuses while unhealthy unless --force.
#            Updates log-offset BEFORE removing QUARANTINE, and NEVER lowers
#            the high-water mark (even with --force; use `accept` to lower it).
#   status   -- print state.
#   offsite  -- compress the newest proven UTC backup (backup/YYYYMMDDTHHMMSSZ
#            validated by the shared strict proof validator) into DEST (local
#            OneDrive folder -- local write only, not proof of remote upload),
#            enforcing free space >= source + 20 GiB reserve before staging,
#            verifying producer status + zstd -t + tar -tf before atomic
#            rename, and pruning only job-owned UTC archives on success.
#            Optional --state-path is explicit CLI opt-in only (not used by
#            scheduled job to avoid staging unencrypted local credentials).
#
# Test seams (opencode-db-guard.test.sh):
#   OPENCODE_DB_PATH                       database (default ~/.local/share/opencode/opencode.db)
#   OPENCODE_DB_GUARD_STATE                state dir (default ~/.local/state/opencode-db-guard)
#   OPENCODE_DB_GUARD_LOG                  opencode log (default ~/.local/share/opencode/log/opencode.log)
#   OPENCODE_DB_SQLITE3                    sqlite3 (prefers Nix sqlite3 over Apple /usr/bin/sqlite3)
#   OPENCODE_DB_GUARD_PYTHON               python3 (default: python3 on PATH)
#   OPENCODE_DB_GUARD_SNAPSHOT_HELPER      path to opencode-db-snapshot.py (shared lock/proof/statvfs)
#   OPENCODE_DB_CLONE_CP                   clone copy (default "/bin/cp -c"; word-split)
#   OPENCODE_DB_GUARD_SNAPSHOT_CMD         snapshot (default "/usr/bin/tmutil localsnapshot"; "" disables)
#   OPENCODE_DB_GUARD_NOTIFY_CMD           notifier, gets title and message as args
#   OPENCODE_DB_GUARD_ALERT_CMD            extra alert command, gets the message as $1 (optional)
#   OPENCODE_DB_GUARD_EVENT_CMD            service-event binary (optional)
#   OPENCODE_DB_GUARD_LSOF                 lsof (default /usr/sbin/lsof)
#   OPENCODE_DB_GUARD_PS                   ps (default /bin/ps)
#   OPENCODE_DB_GUARD_STOP_CMD             stops OpenChamber/Litestream on incident (word-split; "" disables)
#   OPENCODE_DB_GUARD_KILL                 kill (default /bin/kill)
#   OPENCODE_DB_GUARD_MAX_DROP_PCT         allowed session drop below the mark (default 10)
#   OPENCODE_DB_GUARD_ALERT_REPEAT_S       re-alert interval (default 900)
#   OPENCODE_DB_GUARD_GATE_SLEEP           seconds gate sleeps before refusing (default 60)
#   OPENCODE_DB_GUARD_GATE_FOR             service name in gate messages (default OpenChamber)
#   OPENCODE_DB_GUARD_ZSTD                 zstd (default: zstd on PATH)
#   OPENCODE_DB_GUARD_TAR                  tar (default: tar on PATH)
#   OPENCODE_DB_GUARD_LOCK_TIMEOUT_S       seconds to wait for fcntl.flock advisory lock (default 30)
#   OPENCODE_DB_OFFSITE_RESERVE_BYTES      operating reserve for offsite staging (default 20 GiB)
#   OPENCODE_DB_OFFSITE_AVAIL_BYTES_OVERRIDE  test seam for offsite free bytes
set -euo pipefail

prog=opencode-db-guard
self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
db="${OPENCODE_DB_PATH:-$HOME/.local/share/opencode/opencode.db}"
state="${OPENCODE_DB_GUARD_STATE:-$HOME/.local/state/opencode-db-guard}"
oclog="${OPENCODE_DB_GUARD_LOG:-$HOME/.local/share/opencode/log/opencode.log}"

# Prefer Nix sqlite3 over Apple's /usr/bin/sqlite3: Apple's sqlite3 -readonly
# fails with exit 1 (SQLITE_CANTOPEN) on cleanly closed idle WAL-mode DBs
# without an existing -shm file.
if [ -n "${OPENCODE_DB_SQLITE3:-}" ]; then
  sqlite3_bin="$OPENCODE_DB_SQLITE3"
elif [ -x /run/current-system/sw/bin/sqlite3 ]; then
  sqlite3_bin="/run/current-system/sw/bin/sqlite3"
else
  sqlite3_bin="$(command -v sqlite3 2>/dev/null || echo /usr/bin/sqlite3)"
fi

python_bin="${OPENCODE_DB_GUARD_PYTHON:-python3}"
snapshot_helper="${OPENCODE_DB_GUARD_SNAPSHOT_HELPER:-$self_dir/opencode-db-snapshot.py}"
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
tar_bin="${OPENCODE_DB_GUARD_TAR:-tar}"
lock_timeout_s="${OPENCODE_DB_GUARD_LOCK_TIMEOUT_S:-30}"
offsite_reserve_bytes="${OPENCODE_DB_OFFSITE_RESERVE_BYTES:-$((20 * 1024 * 1024 * 1024))}"
offsite_avail_override="${OPENCODE_DB_OFFSITE_AVAIL_BYTES_OVERRIDE:-}"

quarantine="$state/QUARANTINE"
mark="$state/watermark"
offset_file="$state/log-offset"
backup_root="$(dirname "$db")/backup"

# Log lines that mean the file itself is damaged. Not "database is locked"
# (contention, not damage).
damage_re='database disk image is malformed|file is not a database|disk I/O error|SQLITE_CORRUPT|SQLITE_NOTADB|SQLITE_IOERR'

# Active partial file tracked for cleanup on exit.
active_partial=""

cleanup_resources() {
  if [ -n "$active_partial" ] && [ -e "$active_partial" ]; then
    rm -f -- "$active_partial" 2>/dev/null || true
  fi
}
trap cleanup_resources EXIT

usage() {
  cat <<'EOF'
usage: opencode-db-guard.sh check
       opencode-db-guard.sh gate
       opencode-db-guard.sh status
       opencode-db-guard.sh accept --reason TEXT [--allow-zero]
       opencode-db-guard.sh release --reason TEXT [--force]
       opencode-db-guard.sh offsite --dest DIR [--keep N] [--state-path PATH]...
EOF
}

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
epoch() { date +%s; }
say() { echo "$(now) $prog: $*"; }
die() { echo "$prog: $*" >&2; exit 2; }

ensure_state_dir() {
  mkdir -p "$state"
  chmod 700 "$state" 2>/dev/null || true
}

# Atomic private file write in $state (mode 0600, unique temp file + mv).
atomic_write_state() { # target_path content
  local target="$1" content="$2" tmp
  ensure_state_dir
  tmp="$(umask 077 && mktemp "$state/.tmp.XXXXXX")"
  chmod 600 "$tmp" 2>/dev/null || true
  printf '%s' "$content" >"$tmp"
  mv -f "$tmp" "$target"
}

# Re-exec this script under a kernel-enforced fcntl.flock advisory lock
# (provided by opencode-db-snapshot.py with-lock). The kernel releases the lock
# automatically on exit, crash, or SIGKILL -- zero stale-lock races or wedges.
ensure_locked_reexec() { # lockfile_name subcommand args...
  local lockname="$1"
  shift
  if [ "${_OPENCODE_DB_GUARD_LOCKED:-}" = "$lockname" ]; then
    # Lock held by our with-lock parent; do not leak the marker to children.
    unset _OPENCODE_DB_GUARD_LOCKED
    return 0
  fi
  ensure_state_dir
  local lockfile="$state/$lockname"
  _OPENCODE_DB_GUARD_LOCKED="$lockname" exec "$python_bin" -I "$snapshot_helper" \
    with-lock --lockfile "$lockfile" --timeout "$lock_timeout_s" \
    -- "$BASH" "$0" "$@"
}

event() {
  [ -n "$event_cmd" ] && [ -x "$event_cmd" ] || return 0
  "$event_cmd" opencode-db-guard "$@" >/dev/null 2>&1 || true
}

notify() { # title message
  if [ -n "$notify_cmd" ]; then
    $notify_cmd "$1" "$2" >/dev/null 2>&1 || true
  elif [ -x /usr/bin/osascript ]; then
    /usr/bin/osascript -e 'on run argv' \
      -e 'display notification (item 2 of argv) with title (item 1 of argv) sound name "Basso"' \
      -e 'end run' "$1" "$2" >/dev/null 2>&1 || true
  fi
}

alert() { # key message -- rate limited per key
  local key="$1" msg="$2" f="$state/alert-$1" last=0
  ensure_state_dir
  [ -f "$f" ] && last="$(cat "$f" 2>/dev/null || echo 0)"
  case "$last" in '' | *[!0-9]*) last=0 ;; esac
  if [ $(($(epoch) - last)) -lt "$alert_repeat_s" ]; then
    say "alert suppressed (repeat window): $msg"
    return 0
  fi
  atomic_write_state "$f" "$(epoch)"$'\n'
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
  local body
  body="$(printf 'sessions=%s\nupdated=%s\nreason=%s\n' "$1" "$(now)" "$2")"
  atomic_write_state "$mark" "$body"$'\n'
}

write_offset() { # byte_offset
  atomic_write_state "$offset_file" "$1"$'\n'
}

# Health of the file right now. Sets health_ok (1/0), health_reason, sessions.
# Refuses missing, 0-byte, non-SQLite, schema-less, and 0-native-session DBs
# even when no watermark exists (zero sessions is only accepted when an
# explicit watermark of 0 was recorded via `accept --allow-zero`).
assess() {
  health_ok=1 health_reason="" sessions=""
  read_mark
  if [ ! -e "$db" ]; then
    health_ok=0 health_reason="database file $db is missing"
    return 0
  fi
  if [ ! -f "$db" ]; then
    health_ok=0 health_reason="database path $db is not a regular file"
    return 0
  fi
  if [ ! -s "$db" ]; then
    health_ok=0 health_reason="database file $db is empty (0 bytes)"
    return 0
  fi
  local out first_line
  if ! out="$(session_count)"; then
    first_line="${out%%$'\n'*}"
    health_ok=0 health_reason="database unreadable: ${first_line:0:300}"
    return 0
  fi
  case "$out" in '' | *[!0-9]*)
    first_line="${out%%$'\n'*}"
    health_ok=0 health_reason="unexpected session count output: ${first_line:0:300}"
    return 0 ;;
  esac
  sessions="$out"
  if [ "$sessions" -eq 0 ]; then
    if [ "$mark_sessions" != "0" ]; then
      health_ok=0
      health_reason="database has 0 native sessions in session_v2 (refusing blank schema; use 'accept --reason ... --allow-zero' only if intentional)"
      return 0
    fi
  fi
  if [ -n "$mark_sessions" ] && [ "$mark_sessions" -gt 0 ]; then
    local floor=$((mark_sessions - mark_sessions * max_drop_pct / 100))
    if [ "$sessions" -lt "$floor" ]; then
      health_ok=0
      health_reason="session count fell from high-water mark $mark_sessions to $sessions (more than ${max_drop_pct}%)"
    fi
  fi
}

# Scan new damage lines in opencode's log since the last check.
# Does NOT advance $offset_file directly: callers commit $log_new_offset only
# after QUARANTINE is durably written (on incident) or health passes.
# Streams through awk so multi-MB error bursts never trigger SIGPIPE.
scan_log() { # sets log_hits, log_sample, log_new_offset, log_needs_offset_write
  log_hits=0 log_sample="" log_new_offset="" log_needs_offset_write=0
  [ -f "$oclog" ] || return 0
  local size off=""
  size="$(wc -c <"$oclog" | tr -d ' ')"
  log_new_offset="$size"
  log_needs_offset_write=1
  [ -f "$offset_file" ] && off="$(cat "$offset_file" 2>/dev/null || true)"
  case "$off" in '' | *[!0-9]*)
    return 0 ;;
  esac
  [ "$size" -lt "$off" ] && off=0 # rotated or truncated
  if [ "$size" -gt "$off" ]; then
    local res
    res="$((tail -c +"$((off + 1))" "$oclog" 2>/dev/null | head -c "$((size - off))" || true) \
      | LC_ALL=C awk -v re="$damage_re" '
          $0 ~ re {
            n++
            if (n == 1) sample = substr($0, 1, 300)
          }
          END {
            printf "%d\t%s\n", n + 0, sample
          }
        ')"
    log_hits="${res%%$'\t'*}"
    log_sample="${res#*$'\t'}"
    case "$log_hits" in '' | *[!0-9]*) log_hits=0 ;; esac
  fi
}

# pid<TAB>command for every live process holding the database or its WAL open.
# Skips PIDs that exited between lsof and ps (empty command).
holders() {
  local pids p cmd
  pids="$("$lsof_bin" -t -- "$db" "$db-wal" 2>/dev/null | sort -u || true)"
  for p in $pids; do
    [ "$p" = "$$" ] && continue
    cmd="$("$ps_bin" -o command= -p "$p" 2>/dev/null || true)"
    [ -n "$cmd" ] || continue
    printf '%s\t%s\n' "$p" "$cmd"
  done
}

is_opencode_server() { case "$1" in *opencode*" serve"*) return 0 ;; esac; return 1; }
is_service() { case "$1" in *opencode*" serve"*--service*) return 0 ;; esac; return 1; }

# Match only known reader executables (argv[0] basename, or argv[1] basename
# when invoked via bash/sh/python3) -- never an unanchored substring in args.
is_known_reader() {
  local cmd="$1" a0 a1 rest b0 b1
  a0="${cmd%% *}"
  b0="${a0##*/}"
  case "$b0" in
    litestream | sqlite3 | opencode-db-guard | opencode-db-guard.sh | opencode-db-snapshot | opencode-db-snapshot.py | opencode-db-backup | opencode-db-backup.sh)
      return 0
      ;;
    bash | sh | python | python3 | python3.*)
      if [ "$cmd" != "$a0" ]; then
        rest="${cmd#* }"
        while :; do
          case "$rest" in
            ' '*) rest="${rest# }" ;;
            *) break ;;
          esac
        done
        a1="${rest%% *}"
        case "$a1" in
          -*)
            if [ "$rest" != "$a1" ]; then
              rest="${rest#* }"
              while :; do
                case "$rest" in
                  ' '*) rest="${rest# }" ;;
                  *) break ;;
                esac
              done
              a1="${rest%% *}"
            fi
            ;;
        esac
        b1="${a1##*/}"
        case "$b1" in
          opencode-db-guard | opencode-db-guard.sh | opencode-db-snapshot | opencode-db-snapshot.py | opencode-db-backup | opencode-db-backup.sh)
            return 0
            ;;
        esac
      fi
      ;;
  esac
  return 1
}

# Diagnostic process audit on healthy checks: NEVER auto-kills processes based
# on ps substrings. Reports competing --service holders, overlapping servers
# (noting normal OpenCode handover drains), and unknown holders.
enforce_single_owner() {
  local pid cmd servers=0 service_pids="" unknown=""
  while IFS=$'\t' read -r pid cmd; do
    [ -n "$pid" ] || continue
    if is_service "$cmd"; then
      say "detected competing opencode --service holder pid $pid (not auto-killed): $cmd"
      service_pids="$service_pids $pid"
      event competing-service.detected pid="$pid"
    elif is_opencode_server "$cmd"; then
      servers=$((servers + 1))
    elif ! is_known_reader "$cmd"; then
      unknown="$unknown pid $pid (${cmd:0:120});"
    fi
  done < <(holders)
  if [ -n "$service_pids" ]; then
    alert "competing-service" "Competing 'opencode serve --service' holder(s) detected on live database (pid(s):${service_pids}). Diagnostic alert only (not auto-killed); inspect and stop if unintended."
  fi
  if [ "$servers" -gt 1 ]; then
    alert "multiple-servers" "$servers opencode servers have the live database open simultaneously. Note: up to 2 servers can legitimately overlap during an OpenCode binary handover drain (up to 30 min); verify ownership if no deploy is in progress."
  fi
  if [ -n "$unknown" ]; then
    alert "unknown-holder" "Unexpected process has the live database open:$unknown"
  fi
}

# Narrow configured containment on a genuine incident. Reports outcomes
# truthfully: SIGTERM requests graceful shutdown (which may allow SQLite
# close/checkpoint or Litestream shutdown flush); cloning + APFS snapshot run
# first to preserve pre-shutdown state.
stop_writers() { # sets stop_summary
  stop_summary=""
  local stop_rc=0 signaled="" kill_failed=""
  if [ -n "$stop_cmd" ]; then
    say "requesting shutdown via configured stop command: $stop_cmd"
    if $stop_cmd >/dev/null 2>&1; then
      stop_summary="stop_cmd ok"
    else
      stop_rc=$?
      say "configured stop command failed (rc=$stop_rc): $stop_cmd"
      stop_summary="stop_cmd failed (rc=$stop_rc)"
    fi
  else
    stop_summary="stop_cmd not configured"
  fi
  local pid cmd
  while IFS=$'\t' read -r pid cmd; do
    [ -n "$pid" ] || continue
    if is_opencode_server "$cmd"; then
      say "sending SIGTERM to opencode server holder pid $pid"
      if "$kill_bin" -TERM "$pid" 2>/dev/null; then
        signaled="$signaled $pid"
      else
        say "failed to send SIGTERM to pid $pid"
        kill_failed="$kill_failed $pid"
      fi
    fi
  done < <(holders)
  if [ -n "$signaled" ]; then
    stop_summary="$stop_summary; SIGTERM sent to opencode pid(s):$signaled"
  fi
  if [ -n "$kill_failed" ]; then
    stop_summary="$stop_summary; SIGTERM FAILED for pid(s):$kill_failed"
  fi
}

incident() { # reason
  local reason="$1" ts dir f clone_failures=0 clone_ok=0 snapshot_note="skipped" capture_dir_ok=0
  ensure_state_dir
  if [ -f "$quarantine" ]; then
    alert "quarantined" "Still quarantined: $(sed -n 's/^reason=//p' "$quarantine" | head -n 1). Restore or inspect, then run: opencode-db-guard release --reason '...'"
    return 0
  fi
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  dir="$backup_root/incident-$ts"
  if [ -e "$dir" ]; then
    dir="$backup_root/incident-${ts}-$$"
  fi

  # Write QUARANTINE atomically FIRST -- BEFORE creating $backup_root/incident-*
  # or running slow clone/snapshot/stop steps -- so an unwritable backup_root
  # can never abort quarantine, containment, or alerting.
  local qbody
  qbody="$(printf 'time=%s\nreason=%s\nincident=%s\n' "$(now)" "$reason" "$dir")"
  atomic_write_state "$quarantine" "$qbody"$'\n'

  # Advance log-offset only AFTER QUARANTINE is durably written.
  if [ "${log_needs_offset_write:-0}" -eq 1 ] && [ -n "${log_new_offset:-}" ]; then
    write_offset "$log_new_offset"
  fi

  # Best-effort capture dir creation and file cloning.
  if mkdir -p "$dir" 2>/dev/null; then
    chmod 700 "$dir" 2>/dev/null || true
    if printf 'time=%s\nreason=%s\n' "$(now)" "$reason" >"$dir/reason.txt" 2>/dev/null; then
      chmod 600 "$dir/reason.txt" 2>/dev/null || true
      capture_dir_ok=1
    fi
  fi

  if [ "$capture_dir_ok" -eq 1 ]; then
    for f in "$db" "$db-wal" "$db-shm" "$db-journal" "$db.owner.json"; do
      if [ -e "$f" ]; then
        if $clone_cp "$f" "$dir/" 2>>"$dir/clone-errors.txt"; then
          clone_ok=$((clone_ok + 1))
        else
          clone_failures=$((clone_failures + 1))
          say "clone of $f failed (see $dir/clone-errors.txt)"
        fi
      fi
    done
    [ -f "$oclog" ] && tail -n 400 "$oclog" >"$dir/opencode.log.tail" 2>/dev/null || true
    holders >"$dir/holders.txt" 2>/dev/null || true
  else
    say "WARNING: could not create or write incident capture dir $dir; proceeding with snapshot, containment, and alert"
  fi

  if [ -n "$snapshot_cmd" ]; then
    if [ "$capture_dir_ok" -eq 1 ]; then
      if $snapshot_cmd >>"$dir/snapshot.txt" 2>&1; then
        snapshot_note="ok"
      else
        snapshot_note="FAILED"
        say "snapshot command failed (see $dir/snapshot.txt)"
      fi
    else
      if $snapshot_cmd >/dev/null 2>&1; then
        snapshot_note="ok"
      else
        snapshot_note="FAILED"
        say "snapshot command failed"
      fi
    fi
  fi

  stop_writers

  if [ "$capture_dir_ok" -eq 1 ]; then
    printf 'capture_dir_ok=1\nclone_ok=%s\nclone_failures=%s\nsnapshot=%s\ncontainment=%s\n' \
      "$clone_ok" "$clone_failures" "$snapshot_note" "$stop_summary" >"$dir/capture-status.txt" 2>/dev/null || true
    chmod 600 "$dir/capture-status.txt" 2>/dev/null || true
  fi

  event incident reason="$reason" dir="$dir" capture_dir_ok="$capture_dir_ok" clone_failures="$clone_failures" snapshot="$snapshot_note"
  local preserve_msg
  if [ "$capture_dir_ok" -ne 1 ]; then
    preserve_msg="WARNING: capture dir FAILED ($dir)"
  else
    preserve_msg="Preserved $clone_ok file(s) in $dir"
    if [ "$clone_failures" -gt 0 ]; then
      preserve_msg="$preserve_msg (WARNING: $clone_failures clone(s) FAILED)"
    fi
  fi
  alert "quarantined" "INCIDENT: $reason. $preserve_msg; snapshot=$snapshot_note; containment: $stop_summary. QUARANTINE active until: opencode-db-guard release --reason '...'"
  say "incident recorded (dir=$dir capture_dir_ok=$capture_dir_ok clone_ok=$clone_ok clone_failures=$clone_failures snapshot=$snapshot_note; $stop_summary)"
}

cmd_check() {
  [ $# -eq 0 ] || { usage >&2; exit 2; }
  ensure_locked_reexec .guard.flock check
  if [ -f "$quarantine" ]; then
    incident "(already quarantined)"
    exit 3
  fi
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
  if [ "$log_needs_offset_write" -eq 1 ] && [ -n "$log_new_offset" ]; then
    write_offset "$log_new_offset"
  fi
  enforce_single_owner
  read_mark
  if [ -z "$mark_sessions" ] || [ "$sessions" -gt "$mark_sessions" ]; then
    write_mark "$sessions" "check ratchet"
  fi
  say "ok: $sessions sessions (high-water ${mark_sessions:-$sessions})"
}

# Internal locked critical section for `gate`; releases .guard.flock immediately
# on return so `gate`'s backoff sleep never holds the lock.
cmd_gate_eval() {
  ensure_locked_reexec .guard.flock __gate-eval
  if [ -f "$quarantine" ]; then
    printf 'REFUSE:quarantined (%s)\n' "$(sed -n 's/^reason=//p' "$quarantine" | head -n 1)"
    exit 1
  fi
  assess
  if [ "$health_ok" -ne 1 ]; then
    printf 'REFUSE:%s\n' "$health_reason"
    exit 1
  fi
  if [ -z "$mark_sessions" ] && [ -n "$sessions" ] && [ "$sessions" -gt 0 ]; then
    write_mark "$sessions" "gate first-seed"
  fi
  printf 'OK\n'
  exit 0
}

cmd_gate() {
  [ $# -eq 0 ] || { usage >&2; exit 2; }
  ensure_state_dir
  local eval_out="" eval_rc=0 why="" last_line
  eval_out="$("$BASH" "$0" __gate-eval 2>&1)" || eval_rc=$?
  if [ "$eval_rc" -eq 0 ]; then
    return 0
  fi
  last_line="${eval_out##*$'\n'}"
  case "$last_line" in
    REFUSE:*) why="${last_line#REFUSE:}" ;;
    *) why="guard check failed (${last_line:0:300})" ;;
  esac
  echo "$prog: refusing to start ${gate_for}: $why" >&2
  echo "$prog: inspect, restore into a separate private dir if needed, then: opencode-db-guard release --reason '...' (or accept --reason '...')" >&2
  event gate.refused reason="$why"
  alert "gate" "Refused to start ${gate_for}: $why" || true
  sleep "$gate_sleep"
  exit 1
}

need_reason() { [ -n "$1" ] || die "$2 requires --reason TEXT"; }

cmd_accept() {
  local reason="" allow_zero=0 orig_args=("$@")
  while [ $# -gt 0 ]; do
    case "$1" in
      --reason) [ $# -ge 2 ] || die "--reason needs a value"; reason="$2"; shift 2 ;;
      --allow-zero) allow_zero=1; shift ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  need_reason "$reason" accept
  ensure_locked_reexec .guard.flock accept "${orig_args[@]}"
  if [ ! -f "$db" ] || [ ! -s "$db" ]; then
    die "database missing or empty at $db"
  fi
  local out
  out="$(session_count)" || die "database unreadable: ${out%%$'\n'*}"
  case "$out" in '' | *[!0-9]*) die "unexpected session count: ${out%%$'\n'*}" ;; esac
  if [ "$out" -eq 0 ] && [ "$allow_zero" -ne 1 ]; then
    die "refusing to accept 0 sessions without explicit --allow-zero"
  fi
  write_mark "$out" "accept: $reason"
  event accept sessions="$out"
  say "high-water mark set to $out sessions ($reason)"
}

cmd_release() {
  local reason="" force=0 orig_args=("$@")
  while [ $# -gt 0 ]; do
    case "$1" in
      --reason) [ $# -ge 2 ] || die "--reason needs a value"; reason="$2"; shift 2 ;;
      --force) force=1; shift ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  need_reason "$reason" release
  ensure_locked_reexec .guard.flock release "${orig_args[@]}"
  [ -f "$quarantine" ] || { say "not quarantined"; return 0; }
  assess
  if [ "$health_ok" -ne 1 ] && [ "$force" -ne 1 ]; then
    die "database still unhealthy ($health_reason); restore it first (or run accept for an intentional older restore), or pass --force"
  fi
  mkdir -p "$state/history"
  chmod 700 "$state/history" 2>/dev/null || true
  local hist="$state/history/quarantine-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  { cat "$quarantine"; printf 'released=%s\nrelease_reason=%s\n' "$(now)" "$reason"; } >"$hist"
  chmod 600 "$hist" 2>/dev/null || true

  # Update log-offset BEFORE removing QUARANTINE so concurrent readers never
  # see unquarantined state with a stale error offset.
  if [ -f "$oclog" ]; then
    write_offset "$(wc -c <"$oclog" | tr -d ' ')"
  fi
  # NEVER lower watermark on release (even with --force) and NEVER write 0:
  # lowering watermark or allowing 0 sessions requires explicit `accept`.
  if [ "$health_ok" -eq 1 ] && [ -n "$sessions" ] && [ "$sessions" -gt 0 ]; then
    if [ -z "$mark_sessions" ] || [ "$sessions" -gt "$mark_sessions" ]; then
      write_mark "$sessions" "release ratchet: $reason"
    fi
  fi
  rm -f "$quarantine" "$state"/alert-*
  event release
  say "quarantine released ($reason)"
}

valid_utc_timestamp() { # YYYYMMDDTHHMMSSZ
  local name="$1"
  case "$name" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) ;;
    *) return 1 ;;
  esac
  local year=$((10#${name:0:4})) month=$((10#${name:4:2})) day=$((10#${name:6:2}))
  local hour=$((10#${name:9:2})) minute=$((10#${name:11:2})) second=$((10#${name:13:2}))
  local days_in_month
  [ "$month" -ge 1 ] && [ "$month" -le 12 ] || return 1
  [ "$hour" -le 23 ] && [ "$minute" -le 59 ] && [ "$second" -le 59 ] || return 1
  case "$month" in
    1 | 3 | 5 | 7 | 8 | 10 | 12) days_in_month=31 ;;
    4 | 6 | 9 | 11) days_in_month=30 ;;
    2)
      days_in_month=28
      if { [ $((year % 4)) -eq 0 ] && [ $((year % 100)) -ne 0 ]; } || [ $((year % 400)) -eq 0 ]; then
        days_in_month=29
      fi
      ;;
  esac
  [ "$day" -ge 1 ] && [ "$day" -le "$days_in_month" ]
}

# Delegates to the shared strict validator in opencode-db-snapshot.py (checks
# non-symlink dir, valid UTC name, non-symlink nonzero opencode.db matching
# proof.json output_db_bytes, exact schema_version==1, quick_check=="ok",
# required native tables, source_counts==output_counts, positive session_v2).
valid_proven_backup_dir() { # dir
  "$python_bin" -I "$snapshot_helper" validate-proof "$1" >/dev/null 2>&1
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
  for d in "$backup_root"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z; do
    valid_proven_backup_dir "$d" || continue
    best="$d"
  done
  [ -n "$best" ] && echo "$best"
}

# Remove only regular, non-symlink, non-empty archives with valid UTC timestamps
# strictly matching this job's prefix (<prefix>-YYYYMMDDTHHMMSSZ.tar.zst).
prune_keep() { # dir prefix keep
  local dir="$1" prefix="$2" keep="$3" n=0 f ts
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ -f "$dir/$f" ] && [ ! -L "$dir/$f" ] && [ -s "$dir/$f" ] || continue
    ts="${f#"${prefix}-"}"
    ts="${ts%.tar.zst}"
    valid_utc_timestamp "$ts" || continue
    n=$((n + 1))
    if [ "$n" -gt "$keep" ]; then
      say "offsite retention: removing $dir/$f"
      rm -f -- "${dir:?}/$f"
    fi
  done < <(cd "$dir" && ls -1 2>/dev/null | LC_ALL=C grep -E "^${prefix}-[0-9]{8}T[0-9]{6}Z\.tar\.zst$" | LC_ALL=C sort -r || true)
}

# Free-space preflight before staging any archive into local destination.
check_offsite_space() { # dest_dir source_bytes label
  local dest_dir="$1" src_bytes="$2" label="$3" avail required
  case "$offsite_reserve_bytes" in '' | *[!0-9]*) die "invalid OPENCODE_DB_OFFSITE_RESERVE_BYTES: $offsite_reserve_bytes" ;; esac
  if [ -n "$offsite_avail_override" ]; then
    case "$offsite_avail_override" in '' | *[!0-9]*) die "invalid OPENCODE_DB_OFFSITE_AVAIL_BYTES_OVERRIDE: $offsite_avail_override" ;; esac
    avail="$offsite_avail_override"
  else
    avail="$("$python_bin" -I "$snapshot_helper" statvfs "$dest_dir")" || {
      say "offsite ($label): could not determine free space for $dest_dir"
      return 1
    }
  fi
  required=$((src_bytes + offsite_reserve_bytes))
  if [ "$avail" -lt "$required" ]; then
    say "offsite ($label): refusing export -- insufficient free space: free=$avail bytes, required=$required bytes [source=$src_bytes + reserve=$offsite_reserve_bytes]"
    return 1
  fi
  return 0
}

dir_bytes() { # paths...
  "$python_bin" -I - "$@" <<'PY'
import os, sys
total = 0
for p in sys.argv[1:]:
    if os.path.isfile(p) and not os.path.islink(p):
        try:
            total += os.path.getsize(p)
        except OSError:
            pass
    elif os.path.isdir(p) and not os.path.islink(p):
        for root, dirs, files in os.walk(p):
            dirs[:] = [d for d in dirs if d != "node_modules"]
            for fn in files:
                if fn.endswith((".sqlite", ".sqlite-wal", ".sqlite-shm", ".sqlite-journal", ".db", ".db-wal", ".db-shm", ".db-journal")):
                    continue
                fp = os.path.join(root, fn)
                if not os.path.islink(fp):
                    try:
                        total += os.path.getsize(fp)
                    except OSError:
                        pass
print(total)
PY
}

backup_dir_bytes() { # proven_backup_dir
  "$python_bin" -I - "$1" <<'PY'
import os, sys
total = 0
for root, _dirs, files in os.walk(sys.argv[1]):
    for fn in files:
        fp = os.path.join(root, fn)
        if not os.path.islink(fp):
            try:
                total += os.path.getsize(fp)
            except OSError:
                pass
print(total)
PY
}

verify_and_commit_partial() { # dest name part require_db_members(1/0)
  local dest="$1" name="$2" part="$3" require_db="$4" listing
  if ! "$zstd_bin" -q -t "$part"; then
    say "offsite: zstd integrity check failed for $part"
    rm -f -- "$part"
    active_partial=""
    return 1
  fi
  if ! listing="$("$zstd_bin" -q -dc "$part" | "$tar_bin" -tf -)"; then
    say "offsite: tar listing verification failed for $part"
    rm -f -- "$part"
    active_partial=""
    return 1
  fi
  if [ "$require_db" -eq 1 ]; then
    if ! printf '%s\n' "$listing" | grep -Eq '(^|\./)opencode\.db$' \
      || ! printf '%s\n' "$listing" | grep -Eq '(^|\./)proof\.json$'; then
      say "offsite: verified archive $part missing opencode.db or proof.json"
      rm -f -- "$part"
      active_partial=""
      return 1
    fi
  fi
  mv -f "$part" "$dest/$name"
  active_partial=""
  say "offsite: staged locally at $dest/$name (local directory write only; remote upload not verified)"
}

cmd_offsite() {
  local dest="" keep=28 paths=() orig_args=("$@")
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
  [ -d "$(dirname "$dest")" ] || die "destination parent $(dirname "$dest") does not exist (is local OneDrive folder mounted?)"

  # Separate kernel advisory lock from .guard.flock so compression never blocks check/gate.
  ensure_locked_reexec .offsite.flock offsite "${orig_args[@]}"

  mkdir -p "$dest/db"
  chmod 700 "$dest" "$dest/db" 2>/dev/null || true
  local rc=0 src name ts part pipe_rc db_ok=0 state_ok=0 src_bytes

  if src="$(newest_backup)"; then
    name="opencode-$(basename "$src").tar.zst"
    if [ -s "$dest/db/$name" ] && [ ! -L "$dest/db/$name" ]; then
      say "offsite: $name already staged locally"
      db_ok=1
    else
      src_bytes="$(backup_dir_bytes "$src")"
      if ! check_offsite_space "$dest/db" "$src_bytes" "db"; then
        rc=1
      else
        part="$(umask 077 && mktemp "$dest/db/.${name}.partial.XXXXXX")"
        chmod 600 "$part" 2>/dev/null || true
        active_partial="$part"
        pipe_rc=0
        (cd "$src" && "$tar_bin" -cf - .) | "$zstd_bin" -q -T0 -6 -f -o "$part" || pipe_rc=$?
        if [ "$pipe_rc" -ne 0 ]; then
          say "offsite: export of $src failed (pipeline rc=$pipe_rc)"
          rm -f -- "$part"
          active_partial=""
          rc=1
        elif verify_and_commit_partial "$dest/db" "$name" "$part" 1; then
          db_ok=1
        else
          rc=1
        fi
      fi
    fi
    if [ "$db_ok" -eq 1 ]; then
      prune_keep "$dest/db" "opencode" "$keep"
    fi
  else
    say "offsite: no proven UTC backup (with valid proof.json) under $backup_root yet"
    rc=1
  fi

  if [ "${#paths[@]}" -gt 0 ]; then
    local existing=() rel_paths=() p abs state_bytes
    for p in "${paths[@]}"; do
      if [ -e "$p" ]; then
        case "$p" in
          /*) abs="$p" ;;
          *) abs="$PWD/$p" ;;
        esac
        existing+=("$abs")
        rel_paths+=("${abs#/}")
      fi
    done
    if [ "${#existing[@]}" -gt 0 ]; then
      mkdir -p "$dest/state"
      chmod 700 "$dest/state" 2>/dev/null || true
      state_bytes="$(dir_bytes "${existing[@]}")"
      if ! check_offsite_space "$dest/state" "$state_bytes" "state"; then
        rc=1
      else
        ts="$(date -u +%Y%m%dT%H%M%SZ)"
        name="state-$ts.tar.zst"
        part="$(umask 077 && mktemp "$dest/state/.${name}.partial.XXXXXX")"
        chmod 600 "$part" 2>/dev/null || true
        active_partial="$part"
        pipe_rc=0
        "$tar_bin" -cf - \
          --exclude '*.sqlite' --exclude '*.sqlite-wal' --exclude '*.sqlite-shm' --exclude '*.sqlite-journal' \
          --exclude '*.db' --exclude '*.db-wal' --exclude '*.db-shm' --exclude '*.db-journal' \
          --exclude 'node_modules' \
          -C / "${rel_paths[@]}" \
          | "$zstd_bin" -q -T0 -6 -f -o "$part" || pipe_rc=$?
        if [ "$pipe_rc" -ne 0 ]; then
          say "offsite: state export failed (pipeline rc=$pipe_rc)"
          rm -f -- "$part"
          active_partial=""
          rc=1
        elif verify_and_commit_partial "$dest/state" "$name" "$part" 0; then
          state_ok=1
        else
          rc=1
        fi
        if [ "$state_ok" -eq 1 ]; then
          prune_keep "$dest/state" "state" "$keep"
        fi
      fi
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
  __gate-eval) cmd_gate_eval "$@" ;;
  accept) cmd_accept "$@" ;;
  release) cmd_release "$@" ;;
  status) cmd_status "$@" ;;
  offsite) cmd_offsite "$@" ;;
  -h | --help)
    [ $# -eq 0 ] || { usage >&2; exit 2; }
    usage
    ;;
  *) usage >&2; exit 2 ;;
esac
