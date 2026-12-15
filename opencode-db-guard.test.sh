#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Fixture test for opencode-db-guard.sh (2026-12-15 incident layers).
#
# Pins, against real WAL-mode SQLite fixtures with every side effect stubbed:
# - first-run gate with no watermark/state: refuses missing, 0-byte,
#   non-SQLite, schema-less, and 0-native-session DBs; creates private state
#   before alerts and does not skip backoff; allows healthy positive native
#   sessions and seeds the first watermark atomically;
# - large (>128 KB) malformed-DB log storm: exits 3 (no SIGPIPE 141),
#   writes QUARANTINE BEFORE slow snapshot/capture steps, blocks a concurrent
#   check from passing (kernel fcntl.flock serialization);
# - kernel advisory lock: released automatically after SIGKILL of a holder
#   (no stale-lock wedge) and enforces mutual exclusion between contenders;
# - release updates log-offset BEFORE removing QUARANTINE, and NEVER lowers
#   the watermark (even with --force), so a 0-session DB stays refused;
# - QUARANTINE + containment + alert still happen when backup_root is
#   unwritable (capture-dir creation fails);
# - session collapse + accept (--reason required, --allow-zero required for 0);
# - process diagnostics: competing --service is alerted (NOT auto-killed),
#   exited PID between lsof and ps causes no false unknown-holder alert,
#   unanchored *sqlite3* in an unrelated command IS flagged;
# - incident containment reports clone/stop failures truthfully;
# - offsite: selects ONLY strict shared-validator proven UTC dirs (rejects
#   schema_version 12, mismatched counts, 0-byte DB, size mismatch, symlink,
#   no proof); free-space reserve preflight refuses with no partial/no prune;
#   failing tar producer, tar producer exiting 0 with corrupt bytes, and
#   failing zstd -t all publish NO archive, leave NO partial, keep prior
#   archives; retry succeeds; source pruned mid-export fails cleanly; 0-byte
#   staged archive is not "already staged"; retention ignores symlinks,
#   invalid timestamps, and unrelated names; explicit opt-in --state-path
#   excludes *.db* and *.sqlite*.
#
# Run: env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT ./opencode-db-guard.test.sh
# It is run by the flake check `opencode-db-guard-tests`.
set -u

unset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT

cd "$(dirname "$0")" || exit

# shellcheck source=lib/test-harness.sh
. ./lib/test-harness.sh
harness_init || exit 1
export XDG_CONFIG_DIRS="$HARNESS_ROOT/xdg/config-dirs"
export XDG_DATA_DIRS="$HARNESS_ROOT/xdg/data-dirs"
mkdir -p "$XDG_CONFIG_DIRS" "$XDG_DATA_DIRS"

failures=0
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }
ok() { echo "ok: $1"; }

WORK="$HARNESS_ROOT/work"
mkdir -p "$WORK"
BG_PIDS=""
cleanup() {
  for p in $BG_PIDS; do
    kill -KILL "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  chmod -R u+rwx "$WORK" 2>/dev/null || true
  rm -rf "$WORK" "$HARNESS_ROOT"
}
trap cleanup EXIT

SQLITE3="$(command -v sqlite3)"
PYTHON3="$(command -v python3)"
GUARD="$PWD/opencode-db-guard.sh"
SNAP_HELPER="$PWD/opencode-db-snapshot.py"
BASH_BIN="$(command -v bash)"
REAL_TAR="$(command -v tar)"
REAL_ZSTD="$(command -v zstd || true)"

mkdir -p "$WORK/bin" "$WORK/calls"
stub() { # name body
  printf '#!%s\n%s\n' "$BASH_BIN" "$2" >"$WORK/bin/$1"
  chmod +x "$WORK/bin/$1"
}
stub snapshot 'echo snapshot >>"$CALLS/snapshot"'
stub notify 'printf "%s|%s\n" "$1" "$2" >>"$CALLS/notify"'
stub alertcmd 'printf "%s\n" "$1" >>"$CALLS/alertcmd"'
stub stopcmd 'echo stop >>"$CALLS/stop"'
stub killcmd 'echo "$*" >>"$CALLS/kill"'
stub lsofstub '[ -f "$WORK/holders" ] && cut -f1 "$WORK/holders"; exit 0'
stub psstub 'pid="${@: -1}"; awk -F "\t" -v p="$pid" "\$1==p {print \$2}" "$WORK/holders"'

reset_env() { # case dir
  CASE="$WORK/$1"
  chmod -R u+rwx "$CASE" 2>/dev/null || true
  rm -rf "$CASE"
  mkdir -p "$CASE/share/log" "$CASE/state"
  rm -rf "$WORK/calls"
  mkdir -p "$WORK/calls"
  rm -f "$WORK/holders"
  DB="$CASE/share/opencode.db"
  LOG="$CASE/share/log/opencode.log"
  : >"$LOG"
}

make_db() { # sessions
  "$SQLITE3" "$DB" "PRAGMA journal_mode=WAL; CREATE TABLE session_v2(id TEXT PRIMARY KEY); CREATE TABLE session_message(id TEXT PRIMARY KEY); CREATE TABLE session_part(id TEXT PRIMARY KEY);" >/dev/null
  if [ "$1" -gt 0 ]; then
    local i sql="BEGIN;"
    for i in $(seq 1 "$1"); do sql="$sql INSERT INTO session_v2 VALUES('s$i');"; done
    "$SQLITE3" "$DB" "$sql COMMIT;" >/dev/null
  fi
}

# A strictly valid proven backup per the shared validator.
make_proven_backup() { # dir sessions [schema_version] [out_sessions] [allow_size_mismatch]
  local d="$1" s="$2" sv="${3:-1}" os="${4:-$2}" mismatch="${5:-0}" size
  mkdir -p "$d"
  cp "$DB" "$d/opencode.db"
  size="$(wc -c <"$d/opencode.db" | tr -d ' ')"
  [ "$mismatch" -eq 1 ] && size=$((size + 1))
  cat >"$d/proof.json" <<EOF
{
  "schema_version": $sv,
  "method": "sqlite-online-backup-ro",
  "captured_at_utc": "2026-12-15T10:00:00Z",
  "quick_check": "ok",
  "output_db_bytes": $size,
  "source_counts": {"session_v2": $s, "session_message": 0, "session_part": 0},
  "output_counts": {"session_v2": $os, "session_message": 0, "session_part": 0}
}
EOF
}

run_guard() { # args... ; sets rc, out
  out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
    WORK="$WORK" CALLS="$WORK/calls" \
    OPENCODE_DB_PATH="$DB" \
    OPENCODE_DB_GUARD_STATE="${STATE_OVERRIDE:-$CASE/state}" \
    OPENCODE_DB_GUARD_LOG="$LOG" \
    OPENCODE_DB_SQLITE3="$SQLITE3" \
    OPENCODE_DB_GUARD_PYTHON="$PYTHON3" \
    OPENCODE_DB_GUARD_SNAPSHOT_HELPER="$SNAP_HELPER" \
    OPENCODE_DB_CLONE_CP="${CLONE_OVERRIDE:-cp}" \
    OPENCODE_DB_GUARD_SNAPSHOT_CMD="${SNAP_OVERRIDE:-$WORK/bin/snapshot}" \
    OPENCODE_DB_GUARD_NOTIFY_CMD="$WORK/bin/notify" \
    OPENCODE_DB_GUARD_ALERT_CMD="$WORK/bin/alertcmd" \
    OPENCODE_DB_GUARD_EVENT_CMD="" \
    OPENCODE_DB_GUARD_LSOF="$WORK/bin/lsofstub" \
    OPENCODE_DB_GUARD_PS="$WORK/bin/psstub" \
    OPENCODE_DB_GUARD_STOP_CMD="${STOP_OVERRIDE:-$WORK/bin/stopcmd}" \
    OPENCODE_DB_GUARD_KILL="$WORK/bin/killcmd" \
    OPENCODE_DB_GUARD_GATE_SLEEP="${GATE_SLEEP_OVERRIDE:-0}" \
    OPENCODE_DB_GUARD_ALERT_REPEAT_S="${REPEAT_S:-0}" \
    OPENCODE_DB_GUARD_LOCK_TIMEOUT_S="${LOCK_TIMEOUT_OVERRIDE:-30}" \
    OPENCODE_DB_GUARD_TAR="${TAR_OVERRIDE:-$REAL_TAR}" \
    OPENCODE_DB_GUARD_ZSTD="${ZSTD_OVERRIDE:-${REAL_ZSTD:-zstd}}" \
    OPENCODE_DB_OFFSITE_RESERVE_BYTES="${OFFSITE_RESERVE_OVERRIDE:-0}" \
    OPENCODE_DB_OFFSITE_AVAIL_BYTES_OVERRIDE="${OFFSITE_AVAIL_OVERRIDE:-}" \
    "$BASH_BIN" "$GUARD" "$@" 2>&1)"
  rc=$?
}

incidents() { find "$CASE/share/backup" -maxdepth 1 -name 'incident-*' -type d 2>/dev/null | wc -l | tr -d ' '; }

# --- first-run gate with NO watermark / NO state dir -------------------------
reset_env first-gate-missing
rm -rf "$CASE/state"
run_guard gate
[ "$rc" -eq 1 ] && [ -d "$CASE/state" ] && ok "first-run gate refuses missing DB even without state/watermark and creates state" || fail "first-gate missing rc=$rc: $out"

reset_env first-gate-empty
rm -rf "$CASE/state"
: >"$DB"
run_guard gate
[ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'empty' && ok "first-run gate refuses 0-byte DB without watermark" || fail "first-gate 0-byte rc=$rc: $out"

reset_env first-gate-nonsqlite
rm -rf "$CASE/state"
printf 'not a SQLite database\n' >"$DB"
run_guard gate
[ "$rc" -eq 1 ] && ok "first-run gate refuses non-SQLite DB without watermark" || fail "first-gate non-sqlite rc=$rc: $out"

reset_env first-gate-schemaless
rm -rf "$CASE/state"
"$SQLITE3" "$DB" "CREATE TABLE unrelated(x INT);" >/dev/null
run_guard gate
[ "$rc" -eq 1 ] && ok "first-run gate refuses schema-less DB (missing session_v2) without watermark" || fail "first-gate schemaless rc=$rc: $out"

reset_env first-gate-zero
rm -rf "$CASE/state"
make_db 0
run_guard gate
[ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q '0 native sessions' && ok "first-run gate refuses 0-session DB without watermark" || fail "first-gate zero rc=$rc: $out"

reset_env first-gate-healthy
rm -rf "$CASE/state"
make_db 7
run_guard gate
[ "$rc" -eq 0 ] && grep -q '^sessions=7$' "$CASE/state/watermark" && ok "first-run gate admits positive native sessions and seeds watermark atomically" || fail "first-gate healthy rc=$rc: $out"
[ "$(stat -c '%a' "$CASE/state" 2>/dev/null || /usr/bin/stat -f '%Lp' "$CASE/state")" = "700" ] && ok "guard state dir is private (0700)" || fail "state dir mode wrong"

reset_env gate-backoff
rm -rf "$CASE/state"
printf 'bad' >"$DB"
start_s="$(date +%s)"
GATE_SLEEP_OVERRIDE=1 run_guard gate
end_s="$(date +%s)"
[ "$rc" -eq 1 ] && [ -s "$WORK/calls/notify" ] && [ $((end_s - start_s)) -ge 1 ] && ok "gate creates state dir, sends alert, and completes backoff sleep (not skipped)" || fail "gate backoff rc=$rc elapsed=$((end_s - start_s)): $out"

# --- kernel advisory lock (fcntl.flock) --------------------------------------
reset_env lock-sigkill
make_db 3
# Holder acquires the real guard lockfile then gets SIGKILLed: kernel must release it.
"$PYTHON3" -I -c '
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").write("held\n")
time.sleep(60)
' "$CASE/state/.guard.flock" "$CASE/held" &
holder=$!
BG_PIDS="$BG_PIDS $holder"
for _ in $(seq 1 100); do [ -f "$CASE/held" ] && break; sleep 0.05; done
LOCK_TIMEOUT_OVERRIDE=1 run_guard gate
[ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'timed out' && ok "gate refuses (bounded timeout) while a live process holds the kernel lock" || fail "live lock holder rc=$rc: $out"
kill -KILL "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
LOCK_TIMEOUT_OVERRIDE=1 run_guard gate
[ "$rc" -eq 0 ] && ok "kernel releases lock after SIGKILL of holder (no stale-lock wedge)" || fail "post-SIGKILL gate rc=$rc: $out"

# Mutual exclusion between two concurrent with-lock contenders.
LOCKF="$CASE/state/.mutex.flock"
for n in a b c; do
  "$PYTHON3" -I "$SNAP_HELPER" with-lock --lockfile "$LOCKF" --timeout 10 -- \
    "$BASH_BIN" -c 'echo "start $1 $(date +%s%N 2>/dev/null || python3 -c "import time;print(time.time_ns())")" >>"$2"; sleep 0.3; echo "end $1 $(date +%s%N 2>/dev/null || python3 -c "import time;print(time.time_ns())")" >>"$2"' _ "$n" "$CASE/mutex.log" &
  BG_PIDS="$BG_PIDS $!"
done
wait
"$PYTHON3" -I - "$CASE/mutex.log" <<'PY' && ok "fcntl.flock with-lock enforces mutual exclusion (no overlapping critical sections)" || fail "mutual exclusion violated: $(cat "$CASE/mutex.log")"
import sys
lines = [l.split() for l in open(sys.argv[1]) if l.strip()]
assert len(lines) == 6, lines
# Each start must be immediately followed by its own end.
for i in range(0, 6, 2):
    assert lines[i][0] == "start" and lines[i + 1][0] == "end" and lines[i][1] == lines[i + 1][1], lines
PY

# --- healthy first check ------------------------------------------------
reset_env healthy
make_db 10
echo "old: database disk image is malformed" >>"$LOG"
run_guard check
[ "$rc" -eq 0 ] && ok "healthy first check exits 0" || fail "healthy first check rc=$rc: $out"
grep -q '^sessions=10$' "$CASE/state/watermark" && ok "high-water mark recorded" || fail "no watermark: $(cat "$CASE/state/watermark" 2>/dev/null)"
[ "$(incidents)" -eq 0 ] && ok "pre-existing log errors ignored on first run" || fail "first run tripped on old log lines"
run_guard gate
[ "$rc" -eq 0 ] && ok "gate passes on healthy database" || fail "gate refused healthy db: $out"

# --- large (>128 KB) malformed log storm -> NO SIGPIPE 141 -------------------
i=0
while [ "$i" -lt 2500 ]; do
  printf 'level=ERROR cause=SQLiteError: database disk image is malformed page=%d\n' "$i"
  i=$((i + 1))
done >>"$LOG"
run_guard check
[ "$rc" -eq 3 ] && ok "large >128 KB error storm is an incident (exit 3, no SIGPIPE 141)" || fail "storm rc=$rc: $out"
[ -f "$CASE/state/QUARANTINE" ] && ok "QUARANTINE written on error storm" || fail "no QUARANTINE on storm"
[ "$(incidents)" -eq 1 ] && ok "one incident dir" || fail "incident dirs: $(incidents)"
inc="$(find "$CASE/share/backup" -maxdepth 1 -name 'incident-*' -type d | head -n 1)"
[ -f "$inc/opencode.db" ] && [ -f "$inc/reason.txt" ] && [ -f "$inc/capture-status.txt" ] && ok "damaged db preserved with reason and capture-status" || fail "incident dir incomplete: $(ls "$inc")"
[ -s "$WORK/calls/snapshot" ] && ok "snapshot taken" || fail "no snapshot"
[ -s "$WORK/calls/stop" ] && ok "writers stop requested" || fail "stop not called"
grep -q 'INCIDENT' "$WORK/calls/notify" 2>/dev/null && ok "notification sent" || fail "no notification"
grep -q 'INCIDENT' "$WORK/calls/alertcmd" 2>/dev/null && ok "alert command sent" || fail "no alert command"
run_guard check
[ "$rc" -eq 3 ] && [ "$(incidents)" -eq 1 ] && ok "re-check stays quarantined without a second incident" || fail "re-check rc=$rc incidents=$(incidents)"

# --- gate / release + log-offset updated BEFORE quarantine removal -----------
run_guard gate
[ "$rc" -eq 1 ] && ok "gate refuses while quarantined" || fail "gate rc=$rc while quarantined"
run_guard release
[ "$rc" -eq 2 ] && [ -f "$CASE/state/QUARANTINE" ] && ok "release without --reason refused" || fail "release w/o reason rc=$rc"
echo "SQLiteError: database disk image is malformed (pre-release)" >>"$LOG"
expected_off="$(wc -c <"$LOG" | tr -d ' ')"
run_guard release --reason "inspected fixture"
[ "$rc" -eq 0 ] && [ ! -f "$CASE/state/QUARANTINE" ] && ok "release --reason clears quarantine" || fail "release rc=$rc: $out"
[ "$(cat "$CASE/state/log-offset" 2>/dev/null)" = "$expected_off" ] && ok "release updated log-offset to current EOF" || fail "release offset=$(cat "$CASE/state/log-offset" 2>/dev/null) want=$expected_off"
ls "$CASE/state/history"/quarantine-* >/dev/null 2>&1 && ok "quarantine archived to history" || fail "no history"
run_guard check
[ "$rc" -eq 0 ] && ok "check after release does not re-trip on the old error" || fail "post-release check rc=$rc: $out"
run_guard gate
[ "$rc" -eq 0 ] && ok "gate passes after release" || fail "gate after release rc=$rc"

# --- P2: release --force NEVER lowers watermark / never admits 0 sessions ----
reset_env release-force-zero
make_db 2
run_guard check
"$SQLITE3" "$DB" "DELETE FROM session_v2;" >/dev/null
run_guard check
[ "$rc" -eq 3 ] && ok "collapse 2 -> 0 quarantines" || fail "collapse to 0 rc=$rc: $out"
run_guard release --reason "forced test" --force
[ "$rc" -eq 0 ] && grep -q '^sessions=2$' "$CASE/state/watermark" && ok "release --force keeps watermark at 2 (never lowered, never 0)" || fail "release --force watermark=$(cat "$CASE/state/watermark"): $out"
run_guard gate
[ "$rc" -eq 1 ] && ok "gate still refuses 0-session DB after release --force (accept --allow-zero required)" || fail "gate admitted 0 sessions after release --force: $out"

reset_env release-no-lower
make_db 20
run_guard check
"$SQLITE3" "$DB" "DELETE FROM session_v2 WHERE rowid <= 1;" >/dev/null
echo "SQLiteError: disk I/O error" >>"$LOG"
run_guard check
run_guard release --reason "log blip"
[ "$rc" -eq 0 ] && grep -q '^sessions=20$' "$CASE/state/watermark" && ok "release within tolerance does not lower watermark (20 kept, current 19)" || fail "release lowered watermark: $(cat "$CASE/state/watermark")"

# --- quarantine visible BEFORE slow snapshot + concurrent check blocked ------
reset_env conc-incident
make_db 5
run_guard check
echo "SQLiteError: database disk image is malformed" >>"$LOG"
stub slowsnap '
  [ -f "'"$CASE"'/state/QUARANTINE" ] && echo "quarantine-first=yes" >"'"$CASE"'/snap-saw" || echo "quarantine-first=no" >"'"$CASE"'/snap-saw"
  sleep 0.5
'
(
  SNAP_OVERRIDE="$WORK/bin/slowsnap" run_guard check
  echo "$rc" >"$CASE/check1.rc"
) &
p1=$!
BG_PIDS="$BG_PIDS $p1"
for _ in $(seq 1 60); do
  [ -f "$CASE/snap-saw" ] && break
  sleep 0.05
done
run_guard check
rc2=$rc
wait "$p1"
rc1="$(cat "$CASE/check1.rc" 2>/dev/null || echo missing)"
[ "$(cat "$CASE/snap-saw" 2>/dev/null)" = "quarantine-first=yes" ] && ok "QUARANTINE is durably written BEFORE slow snapshot step" || fail "quarantine not visible before snapshot: $(cat "$CASE/snap-saw" 2>/dev/null)"
[ "$rc1" = "3" ] && [ "$rc2" -eq 3 ] && ok "concurrent check during incident is serialized and never exits 0 (rc1=$rc1 rc2=$rc2)" || fail "concurrent check race rc1=$rc1 rc2=$rc2"

# --- P6: QUARANTINE still written when capture dir creation fails ------------
reset_env capture-dir-fail
make_db 4
run_guard check
mkdir -p "$CASE/share/backup"
chmod 500 "$CASE/share/backup"
echo "SQLiteError: database disk image is malformed" >>"$LOG"
run_guard check
chmod 700 "$CASE/share/backup"
[ "$rc" -eq 3 ] && [ -f "$CASE/state/QUARANTINE" ] && [ -s "$WORK/calls/stop" ] && grep -q 'capture dir FAILED' "$WORK/calls/notify" \
  && ok "unwritable backup_root still yields QUARANTINE, containment, and truthful alert" || fail "capture-dir failure rc=$rc: $out"

# --- truthful clone / stop failure reporting ---------------------------------
reset_env fail-capture
make_db 4
run_guard check
echo "SQLiteError: disk I/O error" >>"$LOG"
stub failcp 'exit 1'
stub failstop 'exit 7'
CLONE_OVERRIDE="$WORK/bin/failcp" STOP_OVERRIDE="$WORK/bin/failstop" run_guard check
[ "$rc" -eq 3 ] && printf '%s' "$out" | grep -q 'clone(s) FAILED' && printf '%s' "$out" | grep -q 'stop_cmd failed (rc=7)' \
  && ok "incident reports clone and stop failures truthfully" || fail "failure reporting rc=$rc: $out"

# --- session collapse + accept (--allow-zero contract) -----------------------
reset_env collapse
make_db 20
run_guard check
"$SQLITE3" "$DB" "DELETE FROM session_v2 WHERE rowid > 5;" >/dev/null
run_guard gate
[ "$rc" -eq 1 ] && ok "gate refuses a database far below its mark" || fail "gate on collapse rc=$rc"
run_guard check
[ "$rc" -eq 3 ] && printf '%s' "$out" | grep -q 'high-water' && ok "collapse is an incident naming the mark" || fail "collapse rc=$rc: $out"

reset_env smalldrop
make_db 20
run_guard check
"$SQLITE3" "$DB" "DELETE FROM session_v2 WHERE rowid = 1;" >/dev/null
run_guard check
[ "$rc" -eq 0 ] && grep -q '^sessions=20$' "$CASE/state/watermark" && ok "small drop tolerated, mark not lowered" || fail "small drop rc=$rc: $out"
"$SQLITE3" "$DB" "DELETE FROM session_v2 WHERE rowid > 5;" >/dev/null
run_guard accept
[ "$rc" -eq 2 ] && ok "accept without --reason refused" || fail "accept w/o reason rc=$rc"
run_guard accept --reason "pruned old sessions"
[ "$rc" -eq 0 ] && grep -q '^sessions=4$' "$CASE/state/watermark" && ok "accept sets the mark to the current count" || fail "accept rc=$rc mark=$(cat "$CASE/state/watermark")"
run_guard check
[ "$rc" -eq 0 ] && ok "check passes after accept" || fail "check after accept rc=$rc: $out"
"$SQLITE3" "$DB" "DELETE FROM session_v2;" >/dev/null
run_guard accept --reason "wiped everything"
[ "$rc" -eq 2 ] && ok "accept refuses 0 sessions without --allow-zero" || fail "accept 0 without --allow-zero rc=$rc: $out"
run_guard accept --reason "deliberate empty reset" --allow-zero
[ "$rc" -eq 0 ] && grep -q '^sessions=0$' "$CASE/state/watermark" && ok "accept --allow-zero explicitly records 0 watermark" || fail "accept --allow-zero rc=$rc: $out"
run_guard gate
[ "$rc" -eq 0 ] && ok "gate allows 0 sessions only after explicit accept --allow-zero" || fail "gate after allow-zero rc=$rc: $out"

# --- missing / unreadable database after mark --------------------------------
reset_env missing
make_db 3
run_guard check
rm -f "$DB" "$DB-wal" "$DB-shm"
run_guard gate
[ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'missing' && ok "gate refuses a vanished database" || fail "vanished gate rc=$rc: $out"
run_guard check
[ "$rc" -eq 3 ] && [ -f "$CASE/state/QUARANTINE" ] && ok "vanished database is an incident" || fail "vanished check rc=$rc"

reset_env garbage
make_db 3
run_guard check
rm -f "$DB-wal" "$DB-shm"
printf 'this is not a database at all, just bytes................................................................' >"$DB"
run_guard check
[ "$rc" -eq 3 ] && ok "unreadable database is an incident" || fail "garbage rc=$rc: $out"

# --- process diagnostics (NO auto-kill on healthy check) ---------------------
reset_env owner
make_db 3
printf '111\t/nix/store/x-opencode/bin/opencode serve --hostname 127.0.0.1 --port 5000\n222\t/nix/store/x-opencode/bin/.opencode-wrapped serve --service\n' >"$WORK/holders"
run_guard check
[ "$rc" -eq 0 ] && ok "check with a competing service exits 0" || fail "owner rc=$rc: $out"
[ ! -s "$WORK/calls/kill" ] && ok "competing --service holder is NOT auto-killed during healthy check" || fail "unexpected kill during healthy check: $(cat "$WORK/calls/kill")"
grep -q 'Competing' "$WORK/calls/notify" 2>/dev/null && ok "competing --service raises diagnostic alert" || fail "no competing-service alert: $(cat "$WORK/calls/notify" 2>/dev/null)"

printf '999\t\n' >"$WORK/holders"
: >"$WORK/calls/notify"
run_guard check
[ ! -s "$WORK/calls/notify" ] && ok "exited PID with empty ps output causes no false unknown-holder alert" || fail "false alert on exited PID: $(cat "$WORK/calls/notify")"

printf '111\t/x/opencode serve --port 5000\n333\t/x/opencode serve --port 6000\n444\t/usr/bin/python3 evil.py --sqlite3\n' >"$WORK/holders"
: >"$WORK/calls/notify"
run_guard check
grep -q 'servers have the live database open' "$WORK/calls/notify" && ! grep -q '2026-12-14 corruption started' "$WORK/calls/notify" \
  && ok "two servers raise truthful overlap diagnostic (no false 2026-12-14 two-server claim)" || fail "multiple-servers alert: $(cat "$WORK/calls/notify")"
grep -q 'Unexpected process' "$WORK/calls/notify" && ok "unrelated process with --sqlite3 arg is flagged as unknown holder" || fail "unknown holder missed: $(cat "$WORK/calls/notify")"

printf '555\t/nix/store/y-litestream/bin/litestream replicate -config x\n666\t/nix/store/z-python/bin/python3 -I /nix/store/a/opencode-db-snapshot.py backup\n' >"$WORK/holders"
: >"$WORK/calls/notify"
run_guard check
[ ! -s "$WORK/calls/notify" ] && ok "litestream and opencode-db-snapshot are recognized known readers" || fail "known reader flagged: $(cat "$WORK/calls/notify")"

printf '111\t/x/opencode serve --port 5000\n333\t/x/opencode serve --port 6000\n' >"$WORK/holders"
: >"$WORK/calls/notify"
rm -f "$CASE/state"/alert-*
REPEAT_S=3600 run_guard check
REPEAT_S=3600 run_guard check
[ "$(grep -c 'servers have' "$WORK/calls/notify")" -eq 1 ] && ok "repeat alerts are rate limited" || fail "rate limit: $(cat "$WORK/calls/notify")"
rm -f "$WORK/holders"

# --- log rotation ------------------------------------------------------------
reset_env rotate
make_db 3
printf 'line one\nline two\nline three\n' >"$LOG"
run_guard check
: >"$LOG"
run_guard check
[ "$rc" -eq 0 ] && ok "truncated log handled" || fail "rotation rc=$rc: $out"
echo "SQLiteError: file is not a database" >>"$LOG"
run_guard check
[ "$rc" -eq 3 ] && ok "error after rotation is still caught" || fail "post-rotation rc=$rc: $out"

# --- offsite: strict proof selection, reserve preflight, transactional export -
if [ -n "$REAL_ZSTD" ]; then
  reset_env offsite
  make_db 3
  DEST="$CASE/onedrive/opencode-backup"
  mkdir -p "$CASE/onedrive" "$CASE/statedir/recovery"
  echo "teams" >"$CASE/statedir/messages.jsonl"
  echo "big" >"$CASE/statedir/cache.sqlite"
  echo "forensic" >"$CASE/statedir/recovery/forensic.db"
  echo "forensic-wal" >"$CASE/statedir/recovery/forensic.db-wal"

  B="$CASE/share/backup"
  make_proven_backup "$B/20261214T100000Z" 3
  make_proven_backup "$B/20261214T110000Z" 3
  mkdir -p "$B/20261214T120000Z"; cp "$DB" "$B/20261214T120000Z/opencode.db"          # no proof.json
  mkdir -p "$B/20261214T123000"; cp "$DB" "$B/20261214T123000/opencode.db"            # legacy local name
  ln -s "$B/20261214T110000Z" "$B/20261214T124500Z"                                   # symlink
  mkdir -p "$B/incident-20261214T125000Z"; cp "$DB" "$B/incident-20261214T125000Z/opencode.db"
  make_proven_backup "$B/20261214T130000Z" 3 12                                       # schema_version 12
  make_proven_backup "$B/20261214T131000Z" 3 1 2                                      # mismatched counts
  make_proven_backup "$B/20261214T132000Z" 3 1 3 1                                    # size mismatch
  make_proven_backup "$B/20261214T133000Z" 3; : >"$B/20261214T133000Z/opencode.db"    # 0-byte DB
  make_proven_backup "$B/20261214T134000Z" 0                                          # 0 sessions

  mkdir -p "$DEST/db"
  printf 'pre-existing-operator-archive' >"$DEST/db/opencode-manual-legacy.tar.zst"

  run_guard offsite --dest "$DEST" --keep 1 --state-path "$CASE/statedir"
  [ "$rc" -eq 0 ] && ok "offsite exits 0" || fail "offsite rc=$rc: $out"
  [ -f "$DEST/db/opencode-20261214T110000Z.tar.zst" ] && [ "$(ls "$DEST/db" | grep -c '^opencode-2026')" -eq 1 ] \
    && ok "only strictly valid proven backup exported (rejects no-proof, legacy, symlink, incident, schema 12, count/size mismatch, 0-byte, 0-session)" \
    || fail "export selection wrong: $(ls "$DEST/db" 2>/dev/null)"
  [ -f "$DEST/db/opencode-manual-legacy.tar.zst" ] && ok "retention preserved unrelated operator archive" || fail "unrelated archive deleted!"
  "$REAL_ZSTD" -q -t "$DEST/db/opencode-20261214T110000Z.tar.zst" && ok "export verifies with zstd -t" || fail "export corrupt"
  "$REAL_ZSTD" -q -dc "$DEST/db/opencode-20261214T110000Z.tar.zst" | "$REAL_TAR" -tf - | grep -q 'proof\.json' && ok "export contains proof.json" || fail "export lacks proof.json"
  ls "$DEST/db"/.*.partial* >/dev/null 2>&1 && fail "partial file left behind" || ok "no partial left"
  st="$(ls "$DEST/state"/state-*.tar.zst 2>/dev/null | head -n 1)"
  if [ -n "$st" ] && "$REAL_ZSTD" -q -dc "$st" | "$REAL_TAR" -tf - | grep -q 'messages.jsonl'; then ok "explicit opt-in state archived"; else fail "state archive missing"; fi
  "$REAL_ZSTD" -q -dc "$st" | "$REAL_TAR" -tf - | grep -Eq 'cache\.sqlite|forensic\.db' && fail "db/sqlite artifact leaked into state archive" || ok "both *.sqlite* and *.db* excluded from state archive"

  run_guard offsite --dest "$DEST" --keep 1
  printf '%s' "$out" | grep -q 'already staged' && ok "re-run is idempotent" || fail "re-run: $out"

  # 0-byte final archive is NOT treated as already staged.
  : >"$DEST/db/opencode-20261214T110000Z.tar.zst"
  run_guard offsite --dest "$DEST" --keep 1
  [ "$rc" -eq 0 ] && [ -s "$DEST/db/opencode-20261214T110000Z.tar.zst" ] && ok "0-byte final archive is re-exported (not 'already staged')" || fail "0-byte archive handling rc=$rc: $out"

  # Retention ignores symlinks and invalid timestamps.
  ln -s "$DEST/db/opencode-20261214T110000Z.tar.zst" "$DEST/db/opencode-20991231T235959Z.tar.zst"
  printf 'bogus' >"$DEST/db/opencode-20261399T999999Z.tar.zst"

  # P1: insufficient free space refuses before any partial, keeps prior archives.
  make_proven_backup "$B/20261214T140000Z" 3
  OFFSITE_RESERVE_OVERRIDE=1000000 OFFSITE_AVAIL_OVERRIDE=1000 run_guard offsite --dest "$DEST" --keep 1
  [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'insufficient free space' && [ ! -e "$DEST/db/opencode-20261214T140000Z.tar.zst" ] \
    && [ -f "$DEST/db/opencode-20261214T110000Z.tar.zst" ] && ! ls "$DEST/db"/.*.partial* >/dev/null 2>&1 \
    && ok "offsite reserve preflight refuses (free < source + reserve), no partial, prior archive kept" \
    || fail "offsite reserve rc=$rc files=$(ls -a "$DEST/db"): $out"

  # Failing tar producer (exit 1)
  stub failtar 'printf "partial-corrupt-bytes-not-a-tar"; exit 1'
  TAR_OVERRIDE="$WORK/bin/failtar" run_guard offsite --dest "$DEST" --keep 1
  [ "$rc" -ne 0 ] && [ ! -e "$DEST/db/opencode-20261214T140000Z.tar.zst" ] && [ -f "$DEST/db/opencode-20261214T110000Z.tar.zst" ] \
    && ! ls "$DEST/db"/.*.partial* >/dev/null 2>&1 \
    && ok "failing tar producer publishes nothing, cleans partial, and skips retention" \
    || fail "failed tar handling rc=$rc files=$(ls -a "$DEST/db")"

  # P8: tar producer exits 0 with corrupt bytes in a valid zstd stream -> tar -tf rejects.
  stub badtar0 'if [ "$1" = "-cf" ]; then printf "corrupt-bytes-exit-0-not-a-tar-archive"; exit 0; fi; exec "'"$REAL_TAR"'" "$@"'
  TAR_OVERRIDE="$WORK/bin/badtar0" run_guard offsite --dest "$DEST" --keep 1
  [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'tar listing verification failed' && [ ! -e "$DEST/db/opencode-20261214T140000Z.tar.zst" ] \
    && [ -f "$DEST/db/opencode-20261214T110000Z.tar.zst" ] && ! ls "$DEST/db"/.*.partial* >/dev/null 2>&1 \
    && ok "tar producer exiting 0 with corrupt bytes is rejected by tar -tf (zstd -t alone not trusted)" \
    || fail "bad tar exit 0 rc=$rc: $out"

  # P8: zstd -t failure -> nothing published.
  stub failzstdt 'for a in "$@"; do [ "$a" = "-t" ] && exit 1; done; exec "'"$REAL_ZSTD"'" "$@"'
  ZSTD_OVERRIDE="$WORK/bin/failzstdt" run_guard offsite --dest "$DEST" --keep 1
  [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'zstd integrity check failed' && [ ! -e "$DEST/db/opencode-20261214T140000Z.tar.zst" ] \
    && [ -f "$DEST/db/opencode-20261214T110000Z.tar.zst" ] && ! ls "$DEST/db"/.*.partial* >/dev/null 2>&1 \
    && ok "zstd -t failure publishes nothing and keeps prior archive" \
    || fail "zstd -t failure rc=$rc: $out"

  # Retry with real tools after failures succeeds; retention prunes only job-owned valid UTC archives.
  run_guard offsite --dest "$DEST" --keep 1
  [ "$rc" -eq 0 ] && [ -f "$DEST/db/opencode-20261214T140000Z.tar.zst" ] \
    && [ ! -e "$DEST/db/opencode-20261214T110000Z.tar.zst" ] \
    && [ -L "$DEST/db/opencode-20991231T235959Z.tar.zst" ] \
    && [ -f "$DEST/db/opencode-20261399T999999Z.tar.zst" ] \
    && [ -f "$DEST/db/opencode-manual-legacy.tar.zst" ] \
    && ok "retry publishes; retention prunes only regular valid-UTC job archives (symlink/invalid-ts/unrelated kept)" \
    || fail "retry/retention rc=$rc files=$(ls "$DEST/db")"

  # Source pruned mid-export fails cleanly without final archive.
  make_proven_backup "$B/20261214T150000Z" 3
  stub vanish_tar '
    if [ "$1" = "-cf" ]; then
      rm -rf "'"$B"'/20261214T150000Z"
      exec "'"$REAL_TAR"'" "$@"
    fi
    exec "'"$REAL_TAR"'" "$@"
  '
  TAR_OVERRIDE="$WORK/bin/vanish_tar" run_guard offsite --dest "$DEST" --keep 1
  [ "$rc" -ne 0 ] && [ ! -e "$DEST/db/opencode-20261214T150000Z.tar.zst" ] \
    && [ -f "$DEST/db/opencode-20261214T140000Z.tar.zst" ] \
    && ok "source pruned mid-export fails without publishing or deleting prior good archive" \
    || fail "vanished source rc=$rc files=$(ls "$DEST/db")"

  run_guard offsite --dest "$CASE/nowhere/x"
  [ "$rc" -eq 2 ] && ok "offsite refuses a missing destination parent" || fail "missing dest rc=$rc"
else
  fail "zstd not on PATH; offsite cases not run"
fi

# --- argument contract ---------------------------------------------------------
reset_env args
run_guard bogus
[ "$rc" -eq 2 ] && ok "unknown subcommand exits 2" || fail "bogus rc=$rc"
run_guard check extra
[ "$rc" -eq 2 ] && ok "check rejects arguments" || fail "check extra rc=$rc"
run_guard --help extra
[ "$rc" -eq 2 ] && ok "--help extra rejected" || fail "--help extra rc=$rc"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "ALL PASS"
harness_summary
