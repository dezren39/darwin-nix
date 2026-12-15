#!/usr/bin/env bash
# Fixture test for opencode-db-guard.sh (2026-12-14 incident layers).
#
# Pins, against real WAL-mode SQLite fixtures with every side effect stubbed:
# - first check on a healthy database: exit 0, high-water mark recorded, the
#   log scan starts at the current end (old errors never trip it);
# - a new "database disk image is malformed" log line: exit 3, damaged files
#   cloned into backup/incident-*, snapshot taken, writers stopped, alerts
#   sent, QUARANTINE written; a second check makes no second incident;
# - gate refuses while quarantined; release needs --reason and clears it;
# - a session count collapse below the mark is an incident (the 22:40 blank
#   file); accept --reason lowers the mark deliberately;
# - a missing database is refused by gate once a mark exists, and allowed on
#   a fresh install (no mark);
# - single owner: a competing `opencode serve --service` holder is killed,
#   two servers raise the multiple-servers alert;
# - offsite: newest proven backup exported as a verified .tar.zst, re-runs
#   are idempotent, retention keeps --keep, state paths archived;
# - a truncated (rotated) log does not break the scan.
#
# Run: ./opencode-db-guard.test.sh
# It is run by the flake check `opencode-db-guard-tests`.
set -u

cd "$(dirname "$0")" || exit

# shellcheck source=lib/test-harness.sh
. ./lib/test-harness.sh
harness_init || exit 1

failures=0
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }
ok() { echo "ok: $1"; }

WORK="$HARNESS_ROOT/work"
mkdir -p "$WORK"
cleanup() {
  chmod -R u+rwx "$WORK" 2>/dev/null || true
  rm -rf "$WORK" "$HARNESS_ROOT"
}
trap cleanup EXIT

SQLITE3="$(command -v sqlite3)"
GUARD="$PWD/opencode-db-guard.sh"
BASH_BIN="$(command -v bash)"

# Stubs record their calls in $WORK/calls/<name>.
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
# lsof: print the pids listed in $WORK/holders (pid<TAB>command lines).
stub lsofstub '[ -f "$WORK/holders" ] && cut -f1 "$WORK/holders"; exit 0'
# ps -o command= -p PID: look the command up in the same file.
stub psstub 'pid="${@: -1}"; awk -F "\t" -v p="$pid" "\$1==p {print \$2}" "$WORK/holders"'

reset_env() { # case dir
  CASE="$WORK/$1"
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
  "$SQLITE3" "$DB" "PRAGMA journal_mode=WAL; CREATE TABLE session_v2(id TEXT PRIMARY KEY);" >/dev/null
  local i sql="BEGIN;"
  for i in $(seq 1 "$1"); do sql="$sql INSERT INTO session_v2 VALUES('s$i');"; done
  "$SQLITE3" "$DB" "$sql COMMIT;" >/dev/null
}

run_guard() { # args... ; sets rc, out
  out="$(env \
    WORK="$WORK" CALLS="$WORK/calls" \
    OPENCODE_DB_PATH="$DB" \
    OPENCODE_DB_GUARD_STATE="$CASE/state" \
    OPENCODE_DB_GUARD_LOG="$LOG" \
    OPENCODE_DB_SQLITE3="$SQLITE3" \
    OPENCODE_DB_CLONE_CP="cp" \
    OPENCODE_DB_GUARD_SNAPSHOT_CMD="$WORK/bin/snapshot" \
    OPENCODE_DB_GUARD_NOTIFY_CMD="$WORK/bin/notify" \
    OPENCODE_DB_GUARD_ALERT_CMD="$WORK/bin/alertcmd" \
    OPENCODE_DB_GUARD_EVENT_CMD="" \
    OPENCODE_DB_GUARD_LSOF="$WORK/bin/lsofstub" \
    OPENCODE_DB_GUARD_PS="$WORK/bin/psstub" \
    OPENCODE_DB_GUARD_STOP_CMD="$WORK/bin/stopcmd" \
    OPENCODE_DB_GUARD_KILL="$WORK/bin/killcmd" \
    OPENCODE_DB_GUARD_GATE_SLEEP=0 \
    OPENCODE_DB_GUARD_ALERT_REPEAT_S="${REPEAT_S:-0}" \
    bash "$GUARD" "$@" 2>&1)"
  rc=$?
}

incidents() { find "$CASE/share/backup" -maxdepth 1 -name 'incident-*' -type d 2>/dev/null | wc -l | tr -d ' '; }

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

# --- malformed log line -> incident ------------------------------------------
echo "level=ERROR cause=SQLiteError: database disk image is malformed" >>"$LOG"
run_guard check
[ "$rc" -eq 3 ] && ok "malformed log line is an incident (exit 3)" || fail "malformed rc=$rc: $out"
[ -f "$CASE/state/QUARANTINE" ] && ok "QUARANTINE written" || fail "no QUARANTINE"
[ "$(incidents)" -eq 1 ] && ok "one incident dir" || fail "incident dirs: $(incidents)"
inc="$(find "$CASE/share/backup" -maxdepth 1 -name 'incident-*' -type d | head -n 1)"
[ -f "$inc/opencode.db" ] && [ -f "$inc/reason.txt" ] && ok "damaged db preserved with reason" || fail "incident dir incomplete: $(ls "$inc")"
[ -s "$WORK/calls/snapshot" ] && ok "snapshot taken" || fail "no snapshot"
[ -s "$WORK/calls/stop" ] && ok "writers stopped" || fail "stop not called"
grep -q 'INCIDENT' "$WORK/calls/notify" 2>/dev/null && ok "notification sent" || fail "no notification"
grep -q 'INCIDENT' "$WORK/calls/alertcmd" 2>/dev/null && ok "alert command sent" || fail "no alert command"
run_guard check
[ "$rc" -eq 3 ] && [ "$(incidents)" -eq 1 ] && ok "re-check stays quarantined without a second incident" || fail "re-check rc=$rc incidents=$(incidents)"

# --- gate / release ------------------------------------------------------------
run_guard gate
[ "$rc" -eq 1 ] && ok "gate refuses while quarantined" || fail "gate rc=$rc while quarantined"
run_guard release
[ "$rc" -eq 2 ] && [ -f "$CASE/state/QUARANTINE" ] && ok "release without --reason refused" || fail "release w/o reason rc=$rc"
run_guard release --reason "inspected fixture"
[ "$rc" -eq 0 ] && [ ! -f "$CASE/state/QUARANTINE" ] && ok "release --reason clears quarantine" || fail "release rc=$rc: $out"
ls "$CASE/state/history"/quarantine-* >/dev/null 2>&1 && ok "quarantine archived to history" || fail "no history"
run_guard check
[ "$rc" -eq 0 ] && ok "check after release does not re-trip on the old error" || fail "post-release check rc=$rc: $out"
run_guard gate
[ "$rc" -eq 0 ] && ok "gate passes after release" || fail "gate after release rc=$rc"

# --- session collapse -------------------------------------------------------
reset_env collapse
make_db 20
run_guard check
"$SQLITE3" "$DB" "DELETE FROM session_v2 WHERE rowid > 5;" >/dev/null
run_guard gate
[ "$rc" -eq 1 ] && ok "gate refuses a database far below its mark" || fail "gate on collapse rc=$rc"
run_guard check
[ "$rc" -eq 3 ] && printf '%s' "$out" | grep -q 'high-water' && ok "collapse is an incident naming the mark" || fail "collapse rc=$rc: $out"
# Small drops inside the tolerance are fine.
reset_env smalldrop
make_db 20
run_guard check
"$SQLITE3" "$DB" "DELETE FROM session_v2 WHERE rowid = 1;" >/dev/null
run_guard check
[ "$rc" -eq 0 ] && grep -q '^sessions=20$' "$CASE/state/watermark" && ok "small drop tolerated, mark not lowered" || fail "small drop rc=$rc: $out"
# accept lowers the mark deliberately.
"$SQLITE3" "$DB" "DELETE FROM session_v2 WHERE rowid > 5;" >/dev/null
run_guard accept
[ "$rc" -eq 2 ] && ok "accept without --reason refused" || fail "accept w/o reason rc=$rc"
run_guard accept --reason "pruned old sessions"
[ "$rc" -eq 0 ] && grep -q '^sessions=4$' "$CASE/state/watermark" && ok "accept sets the mark to the current count" || fail "accept rc=$rc mark=$(cat "$CASE/state/watermark")"
run_guard check
[ "$rc" -eq 0 ] && ok "check passes after accept" || fail "check after accept rc=$rc: $out"

# --- missing database --------------------------------------------------------
reset_env missing-fresh
run_guard gate
[ "$rc" -eq 0 ] && ok "gate allows a fresh install (no db, no mark)" || fail "fresh gate rc=$rc: $out"
reset_env missing
make_db 3
run_guard check
rm -f "$DB" "$DB-wal" "$DB-shm"
run_guard gate
[ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'missing' && ok "gate refuses a vanished database" || fail "vanished gate rc=$rc: $out"
run_guard check
[ "$rc" -eq 3 ] && [ -f "$CASE/state/QUARANTINE" ] && ok "vanished database is an incident" || fail "vanished check rc=$rc"

# --- unreadable database -----------------------------------------------------
reset_env garbage
make_db 3
run_guard check
rm -f "$DB-wal" "$DB-shm"
printf 'this is not a database at all, just bytes................................................................' >"$DB"
run_guard check
[ "$rc" -eq 3 ] && ok "unreadable database is an incident" || fail "garbage rc=$rc: $out"

# --- single owner -------------------------------------------------------------
reset_env owner
make_db 3
printf '111\t/nix/store/x-opencode/bin/opencode serve --hostname 127.0.0.1 --port 5000\n222\t/nix/store/x-opencode/bin/.opencode-wrapped serve --service\n' >"$WORK/holders"
run_guard check
[ "$rc" -eq 0 ] && ok "check with a competing service still exits 0" || fail "owner rc=$rc: $out"
grep -q -- '-TERM 222' "$WORK/calls/kill" 2>/dev/null && ok "competing --service holder killed" || fail "service not killed: $(cat "$WORK/calls/kill" 2>/dev/null)"
grep -q -- '111' "$WORK/calls/kill" 2>/dev/null && fail "managed server was killed" || ok "managed server left alone"
printf '111\t/x/opencode serve --port 5000\n333\t/x/opencode serve --port 6000\n444\t/usr/bin/python3 evil.py\n' >"$WORK/holders"
: >"$WORK/calls/notify"
run_guard check
grep -q 'servers have the live database open' "$WORK/calls/notify" && ok "two servers raise an alert" || fail "no multiple-servers alert: $(cat "$WORK/calls/notify")"
grep -q 'Unexpected process' "$WORK/calls/notify" && ok "unknown holder raises an alert" || fail "no unknown-holder alert"
printf '555\t/nix/store/y-litestream/bin/litestream replicate -config x\n' >"$WORK/holders"
: >"$WORK/calls/notify"
run_guard check
[ ! -s "$WORK/calls/notify" ] && ok "litestream holder is expected" || fail "litestream flagged: $(cat "$WORK/calls/notify")"
# Rate limiting: same alert key twice inside the window -> one notification.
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

# --- offsite -------------------------------------------------------------------
if command -v zstd >/dev/null 2>&1; then
  reset_env offsite
  make_db 3
  DEST="$CASE/onedrive/opencode-backup"
  mkdir -p "$CASE/onedrive" "$CASE/statedir"
  echo "teams" >"$CASE/statedir/messages.jsonl"
  echo "big" >"$CASE/statedir/cache.sqlite"
  for ts in 20261214T100000 20261214T110000; do
    mkdir -p "$CASE/share/backup/$ts"
    cp "$DB" "$CASE/share/backup/$ts/opencode.db"
  done
  mkdir -p "$CASE/share/backup/incident-20261214T120000Z"
  cp "$DB" "$CASE/share/backup/incident-20261214T120000Z/opencode.db"
  run_guard offsite --dest "$DEST" --keep 1 --state-path "$CASE/statedir"
  [ "$rc" -eq 0 ] && ok "offsite exits 0" || fail "offsite rc=$rc: $out"
  [ -f "$DEST/db/opencode-20261214T110000.tar.zst" ] && ok "newest proven backup exported (not the incident dir)" || fail "export missing: $(ls "$DEST/db" 2>/dev/null)"
  zstd -q -t "$DEST/db/opencode-20261214T110000.tar.zst" && ok "export verifies" || fail "export corrupt"
  zstd -q -dc "$DEST/db/opencode-20261214T110000.tar.zst" | tar -tf - | grep -q 'opencode.db' && ok "export contains opencode.db" || fail "export lacks db"
  ls "$DEST/db"/.*.partial >/dev/null 2>&1 && fail "partial file left behind" || ok "no partial left"
  st="$(ls "$DEST/state"/state-*.tar.zst 2>/dev/null | head -n 1)"
  if [ -n "$st" ] && zstd -q -dc "$st" | tar -tf - | grep -q 'messages.jsonl'; then ok "state archived"; else fail "state archive missing"; fi
  zstd -q -dc "$st" | tar -tf - | grep -q 'cache.sqlite' && fail "sqlite cache archived" || ok "sqlite caches excluded from state"
  run_guard offsite --dest "$DEST" --keep 1
  printf '%s' "$out" | grep -q 'already exported' && ok "re-run is idempotent" || fail "re-run: $out"
  mkdir -p "$CASE/share/backup/20261214T130000"
  cp "$DB" "$CASE/share/backup/20261214T130000/opencode.db"
  run_guard offsite --dest "$DEST" --keep 1
  [ "$(find "$DEST/db" -maxdepth 1 -name '*.tar.zst' | wc -l | tr -d ' ')" -eq 1 ] && [ -f "$DEST/db/opencode-20261214T130000.tar.zst" ] && ok "retention keeps --keep newest" || fail "retention: $(ls "$DEST/db")"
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

if [ "$failures" -ne 0 ]; then
  echo "$failures failure(s)" >&2
  exit 1
fi
echo "ALL PASS"
