#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Fixture test for opencode-db-snapshot.py (read-only SQLite online backup +
# fcntl.flock serialization + strict proof.json commit-last + proof-only UTC
# retention + SIGTERM cleanup).
#
# Pins, against real WAL-mode SQLite fixtures:
# - missing source DB fails non-zero and stays absent (no implicit creation);
# - missing native tables (session_message/session_part) are refused;
# - 0 native sessions refused without --allow-zero;
# - WAL-only native session_v2, session_message, session_part rows (while
#   legacy session stays static) are backed up and independently proved;
# - source DB file inode/size/mtime are not modified (mode=ro, no live write);
# - an ACTUAL concurrent writer commits while the backup holds its read
#   snapshot: the writer is not blocked and the backup equals the exact
#   pre-writer source counts;
# - SIGTERM mid-backup exits 143 and leaves no .partial.* staging dir;
# - a held kernel advisory lock makes a second backup time out (serialized
#   capacity+backup+prune);
# - with-lock passes the lock FD to its worker: after the supervisor is
#   SIGKILLed, an active worker still holds the lock (contender refused) and
#   the lock is released only once the worker exits;
# - database path with %, ?, #, spaces, and quotes succeeds via URI escaping;
# - proof.json has exact source_counts, output_counts, byte sizes, quick_check,
#   and UTC capture time; permissions are 0700 (dir) and 0600 (files);
# - capacity gate refuses when free space < source + reserve, printing figures;
# - shared strict validator (validate-proof) and prune recognize ONLY
#   non-symlink UTC dirs with valid proof: 0-byte DB, size mismatch,
#   schema_version 12, mismatched counts, 0 sessions, missing proof, legacy
#   local names, and symlinks never evict proven backups.
#
# Run: env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT ./opencode-db-snapshot.test.sh
# It is run by the flake check `opencode-db-snapshot-tests`.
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

PYTHON3="$(command -v python3)"
SQLITE3="$(command -v sqlite3)"
SNAP="$PWD/opencode-db-snapshot.py"

run_snap() {
  out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT "$PYTHON3" -I "$SNAP" "$@" 2>&1)"
  rc=$?
}

mode_octal() {
  stat -c '%a' "$1" 2>/dev/null || /usr/bin/stat -f '%Lp' "$1" 2>/dev/null
}

make_wal_v2_db() { # dir
  local dir="$1" db="$1/opencode.db"
  mkdir -p "$dir"
  "$SQLITE3" "$db" "
    PRAGMA journal_mode=WAL;
    CREATE TABLE session(id TEXT PRIMARY KEY);
    CREATE TABLE migration(id TEXT PRIMARY KEY);
    CREATE TABLE session_v2(id TEXT PRIMARY KEY, title TEXT);
    CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT);
    CREATE TABLE session_part(id TEXT PRIMARY KEY, message_id TEXT);
    INSERT INTO session VALUES('legacy1');
    INSERT INTO migration VALUES('m001');
    INSERT INTO session_v2 VALUES('sv1', 'first');
    INSERT INTO session_message VALUES('sm1', 'sv1');
    INSERT INTO session_part VALUES('sp1', 'sm1');
  " >/dev/null
  mkfifo "$dir/.holder"
  "$SQLITE3" "$db" <"$dir/.holder" >/dev/null 2>&1 &
  local h=$!
  exec 8>"$dir/.holder"
  printf '%s\n' \
    "PRAGMA wal_autocheckpoint=0;" \
    "INSERT INTO session_v2 VALUES('sv2', 'wal-only-1');" \
    "INSERT INTO session_v2 VALUES('sv3', 'wal-only-2');" \
    "INSERT INTO session_message VALUES('sm2', 'sv2');" \
    "INSERT INTO session_message VALUES('sm3', 'sv3');" \
    "INSERT INTO session_part VALUES('sp2', 'sm2');" \
    "INSERT INTO session_part VALUES('sp3', 'sm3');" \
    "INSERT INTO session_part VALUES('sp4', 'sm3');" >&8
  local i
  for i in $(seq 1 50); do
    [ "$("$SQLITE3" -readonly "$db" "select count(*) from session_part" 2>/dev/null)" = "4" ] && break
    sleep 0.05
  done
  kill -9 "$h" 2>/dev/null || true
  exec 8>&-
  wait "$h" 2>/dev/null || true
  rm -f "$dir/.holder"
  [ -s "$db-wal" ] || fail "fixture: WAL not left uncheckpointed in $dir"
}

# --- 1. Missing source stays absent ------------------------------------------
D="$WORK/missing"
mkdir -p "$D"
run_snap backup --db "$D/opencode.db" --reserve-bytes 0
[ "$rc" -ne 0 ] && [ ! -e "$D/opencode.db" ] && [ ! -e "$D/backup" ] \
  && ok "missing source fails non-zero and stays absent (no implicit creation)" \
  || fail "missing source rc=$rc: $out"

# --- 2. 0-byte source refused ------------------------------------------------
D="$WORK/empty"
mkdir -p "$D"
: >"$D/opencode.db"
run_snap backup --db "$D/opencode.db" --reserve-bytes 0
[ "$rc" -ne 0 ] && ok "0-byte source refused" || fail "0-byte source rc=$rc: $out"

# --- 3. Missing native tables refused ----------------------------------------
D="$WORK/no-native"
mkdir -p "$D"
"$SQLITE3" "$D/opencode.db" "CREATE TABLE session_v2(id TEXT PRIMARY KEY); INSERT INTO session_v2 VALUES('a');" >/dev/null
run_snap backup --db "$D/opencode.db" --reserve-bytes 0
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'session_message' && [ -z "$(ls -A "$D/backup" 2>/dev/null | grep -v '^\.snapshot\.lock$')" ] \
  && ok "missing native tables (session_message/session_part) refused; nothing published" || fail "missing native rc=$rc: $out"

# --- 4. 0 sessions refused without --allow-zero ------------------------------
D="$WORK/zero"
mkdir -p "$D"
"$SQLITE3" "$D/opencode.db" "CREATE TABLE session_v2(id TEXT PRIMARY KEY); CREATE TABLE session_message(id TEXT); CREATE TABLE session_part(id TEXT);" >/dev/null
run_snap backup --db "$D/opencode.db" --reserve-bytes 0
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '0 native sessions' && ok "0-session source refused without --allow-zero" || fail "zero sessions rc=$rc: $out"
run_snap backup --db "$D/opencode.db" --reserve-bytes 0 --allow-zero
[ "$rc" -eq 0 ] && ok "explicit --allow-zero backs up a 0-session source" || fail "allow-zero rc=$rc: $out"

# --- 5. WAL-only native v2 rows captured, read-only source, proof.json -------
D="$WORK/walv2"
make_wal_v2_db "$D"
before_meta="$("$PYTHON3" -I -c 'import os,sys; s=os.stat(sys.argv[1]); print(s.st_ino, s.st_size, s.st_mtime_ns)' "$D/opencode.db")"
run_snap backup --db "$D/opencode.db" --reserve-bytes 0
[ "$rc" -eq 0 ] && ok "WAL-only native v2 backup exits 0" || fail "walv2 backup rc=$rc: $out"
after_meta="$("$PYTHON3" -I -c 'import os,sys; s=os.stat(sys.argv[1]); print(s.st_ino, s.st_size, s.st_mtime_ns)' "$D/opencode.db")"
[ "$before_meta" = "$after_meta" ] && ok "source opencode.db untouched (inode/size/mtime unchanged)" || fail "source mutated: before=[$before_meta] after=[$after_meta]"

pub="$(printf '%s\n' "$out" | sed -n 's/^backup: //p' | head -n 1)"
case "$(basename "$pub")" in
  [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) ok "published dir uses UTC timestamp name ($(basename "$pub"))" ;;
  *) fail "published dir name not UTC: $pub" ;;
esac
[ "$(mode_octal "$pub")" = "700" ] && [ "$(mode_octal "$pub/opencode.db")" = "600" ] && [ "$(mode_octal "$pub/proof.json")" = "600" ] \
  && ok "private permissions enforced (dir=0700, files=0600)" \
  || fail "bad modes: dir=$(mode_octal "$pub") db=$(mode_octal "$pub/opencode.db") proof=$(mode_octal "$pub/proof.json")"

if "$PYTHON3" -I - "$pub/opencode.db" "$pub/proof.json" <<'PY'
import json, os, sqlite3, sys, urllib.parse
db_path, proof_path = sys.argv[1], sys.argv[2]
proof = json.load(open(proof_path, encoding="utf-8"))
assert proof["schema_version"] == 1
assert proof["method"] == "sqlite-online-backup-ro"
assert proof["quick_check"] == "ok"
assert proof["captured_at_utc"].endswith("Z")
assert proof["source_wal_bytes"] > 0
assert proof["output_db_bytes"] == os.path.getsize(db_path) > 0
expected = {"session_v2": 3, "session_message": 3, "session_part": 4, "session": 1, "migration": 1, "migration_max_id": "m001"}
assert proof["source_counts"] == expected, f"source_counts={proof['source_counts']}"
assert proof["output_counts"] == expected, f"output_counts={proof['output_counts']}"
conn = sqlite3.connect("file:" + urllib.parse.quote(db_path, safe="/") + "?mode=ro&immutable=1", uri=True)
assert conn.execute("PRAGMA quick_check").fetchall() == [("ok",)]
assert conn.execute("SELECT count(*) FROM session_v2").fetchone()[0] == 3
assert conn.execute("SELECT count(*) FROM session_message").fetchone()[0] == 3
assert conn.execute("SELECT count(*) FROM session_part").fetchone()[0] == 4
conn.close()
PY
then
  ok "proof.json and independent read-only reopen match exact literal WAL-only counts (3/3/4) and output_db_bytes"
else
  fail "independent proof/DB count check failed"
fi
run_snap validate-proof "$pub"
[ "$rc" -eq 0 ] && ok "shared validator accepts the real published backup" || fail "validate-proof rejected real backup: $out"

# --- 6. ACTUAL concurrent writer during read snapshot ------------------------
D="$WORK/conc-writer"
make_wal_v2_db "$D"
READY="$D/ready"
GO="$D/go"
env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
  OPENCODE_DB_SNAPSHOT_TEST_READY_FILE="$READY" OPENCODE_DB_SNAPSHOT_TEST_GO_FILE="$GO" \
  "$PYTHON3" -I "$SNAP" backup --db "$D/opencode.db" --reserve-bytes 0 >"$D/backup.out" 2>&1 &
bp=$!
BG_PIDS="$BG_PIDS $bp"
for _ in $(seq 1 200); do [ -f "$READY" ] && break; sleep 0.05; done
"$SQLITE3" -cmd '.timeout 5000' "$D/opencode.db" "INSERT INTO session_v2 VALUES('svW1','writer'); INSERT INTO session_v2 VALUES('svW2','writer'); INSERT INTO session_message VALUES('smW','svW1');" >/dev/null
w_rc=$?
writer_still_running="$(kill -0 "$bp" 2>/dev/null && echo yes || echo no)"
: >"$GO"
wait "$bp"
b_rc=$?
cpub="$(sed -n 's/^backup: //p' "$D/backup.out" | head -n 1)"
live_v2="$("$SQLITE3" -readonly "$D/opencode.db" 'select count(*) from session_v2')"
if [ "$w_rc" -eq 0 ] && [ "$b_rc" -eq 0 ] && [ "$writer_still_running" = yes ] && [ "$live_v2" = "5" ] \
  && "$PYTHON3" -I - "$cpub/proof.json" <<'PY'
import json, sys
p = json.load(open(sys.argv[1]))
assert p["source_counts"]["session_v2"] == 3 and p["output_counts"]["session_v2"] == 3, p
assert p["source_counts"]["session_message"] == 3, p
PY
then
  ok "actual concurrent writer committed (not blocked) during read snapshot; backup equals exact pre-writer counts (live=5, backup=3)"
else
  fail "concurrent writer: w_rc=$w_rc b_rc=$b_rc during=$writer_still_running live_v2=$live_v2 out=$(cat "$D/backup.out")"
fi

# --- 7. SIGTERM mid-backup cleans .partial.* ---------------------------------
D="$WORK/sigterm"
make_wal_v2_db "$D"
READY="$D/ready"
env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
  OPENCODE_DB_SNAPSHOT_TEST_READY_FILE="$READY" OPENCODE_DB_SNAPSHOT_TEST_PAUSE_S=30 \
  "$PYTHON3" -I "$SNAP" backup --db "$D/opencode.db" --reserve-bytes 0 >"$D/backup.out" 2>&1 &
sp=$!
BG_PIDS="$BG_PIDS $sp"
for _ in $(seq 1 100); do [ -f "$READY" ] && break; sleep 0.05; done
partial_during="$(ls -a "$D/backup" 2>/dev/null | grep -c '^\.partial\.' || true)"
kill -TERM "$sp"
wait "$sp"
s_rc=$?
partial_after="$(ls -a "$D/backup" 2>/dev/null | grep -c '^\.partial\.' || true)"
published_after="$(ls "$D/backup" 2>/dev/null | grep -c 'Z$' || true)"
[ "$partial_during" -ge 1 ] && [ "$s_rc" -eq 143 ] && [ "$partial_after" -eq 0 ] && [ "$published_after" -eq 0 ] \
  && ok "SIGTERM mid-backup exits 143 and removes .partial.* staging (during=$partial_during after=$partial_after)" \
  || fail "SIGTERM: rc=$s_rc during=$partial_during after=$partial_after published=$published_after"

# --- 8. Held advisory lock serializes a second backup -------------------------
D="$WORK/lockwait"
make_wal_v2_db "$D"
mkdir -p "$D/backup"
"$PYTHON3" -I -c '
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").write("held\n")
time.sleep(60)
' "$D/backup/.snapshot.lock" "$D/held" &
lh=$!
BG_PIDS="$BG_PIDS $lh"
for _ in $(seq 1 100); do [ -f "$D/held" ] && break; sleep 0.05; done
run_snap backup --db "$D/opencode.db" --reserve-bytes 0 --lock-timeout 1
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'timed out' && [ -z "$(ls "$D/backup" | grep 'Z$')" ] \
  && ok "held kernel advisory lock serializes backups (second times out, publishes nothing)" || fail "lock serialization rc=$rc: $out"
kill -KILL "$lh" 2>/dev/null || true
wait "$lh" 2>/dev/null || true
run_snap backup --db "$D/opencode.db" --reserve-bytes 0 --lock-timeout 1
[ "$rc" -eq 0 ] && ok "after SIGKILL of lock holder, kernel released lock and backup succeeds" || fail "post-kill backup rc=$rc: $out"

# --- 8b. with-lock worker co-owns the lock across supervisor SIGKILL ---------
# The lock must protect the ACTUAL critical work, not just the supervisor PID:
# while the worker is still active after its supervisor is SIGKILLed, a
# contender must not enter; after the worker finishes, the lock is released.
D="$WORK/lock-worker"
mkdir -p "$D"
LK="$D/guard.flock"
mkfifo "$D/release"
env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
  "$PYTHON3" -I "$SNAP" with-lock --lockfile "$LK" --timeout 0 -- \
  "$PYTHON3" -I -c 'import os,sys; open(sys.argv[1],"w").write(str(os.getpid())); open(sys.argv[2]).read(); open(sys.argv[3],"w").write("DONE\n")' \
  "$D/worker.pid" "$D/release" "$D/worker.done" >/dev/null 2>&1 &
sup=$!
BG_PIDS="$BG_PIDS $sup"
for _ in $(seq 1 200); do [ -s "$D/worker.pid" ] && break; sleep 0.05; done
wpid="$(cat "$D/worker.pid" 2>/dev/null || echo)"
contend() {
  env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
    "$PYTHON3" -I "$SNAP" with-lock --lockfile "$LK" --timeout 0 -- \
    "$BASH" -c 'echo CONTENDER_ENTERED >>"$1"' _ "$D/entered" >/dev/null 2>&1
}
contend; c_before=$?
kill -KILL "$sup" 2>/dev/null || true
wait "$sup" 2>/dev/null || true
w_alive_after_kill="$(kill -0 "$wpid" 2>/dev/null && echo yes || echo no)"
contend; c_during=$?
entered_during="$([ -e "$D/entered" ] && echo yes || echo no)"
# Release the worker (EOF on its fifo) and wait boundedly for it to exit.
: >"$D/release"
for _ in $(seq 1 200); do kill -0 "$wpid" 2>/dev/null || break; sleep 0.05; done
w_alive_end="$(kill -0 "$wpid" 2>/dev/null && echo yes || echo no)"
contend; c_after=$?
if [ -n "$wpid" ] && [ "$c_before" -eq 1 ] && [ "$w_alive_after_kill" = yes ] && [ "$c_during" -eq 1 ] \
  && [ "$entered_during" = no ] && [ "$w_alive_end" = no ] && [ -s "$D/worker.done" ] \
  && [ "$c_after" -eq 0 ] && grep -qx CONTENDER_ENTERED "$D/entered"; then
  ok "with-lock: active worker keeps lock after supervisor SIGKILL (contender refused), lock released only after worker exits, no stranded worker"
else
  fail "with-lock worker lifetime: wpid=$wpid before=$c_before alive_after_kill=$w_alive_after_kill during=$c_during entered_during=$entered_during alive_end=$w_alive_end done=$([ -s "$D/worker.done" ] && echo yes || echo no) after=$c_after"
fi
[ -n "$wpid" ] && kill -KILL "$wpid" 2>/dev/null || true

# --- 9. Special characters in DB path ----------------------------------------
D="$WORK/weird%20name?q=1#frag \"quoted\""
make_wal_v2_db "$D"
run_snap backup --db "$D/opencode.db" --reserve-bytes 0
[ "$rc" -eq 0 ] && ok "URI escaping handles %, ?, #, space, and quotes in source path" || fail "special path rc=$rc: $out"

# --- 10. Capacity gate --------------------------------------------------------
D="$WORK/cap"
make_wal_v2_db "$D"
run_snap backup --db "$D/opencode.db" --reserve-bytes 112589990684262400
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'insufficient free space' \
  && printf '%s' "$out" | grep -q 'required=' && [ ! -e "$D/backup" ] \
  && ok "capacity gate refuses with free/required figures and creates no backup dir" \
  || fail "capacity gate rc=$rc: $out"

# --- 11. Strict proof-only retention ------------------------------------------
D="$WORK/ret"
mkdir -p "$D/backup"
make_proven() {
  mkdir -p "$D/backup/$1"
  cp "$pub/opencode.db" "$D/backup/$1/opencode.db"
  cp "$pub/proof.json" "$D/backup/$1/proof.json"
}
mutate_proof() { # dir python-expr-on-p
  "$PYTHON3" -I - "$D/backup/$1/proof.json" "$2" <<'PY'
import json, sys
p = json.load(open(sys.argv[1]))
exec(sys.argv[2])
json.dump(p, open(sys.argv[1], "w"))
PY
}
make_proven "20261215T010000Z"
make_proven "20261215T020000Z"
make_proven "20261215T030000Z"
mkdir -p "$D/backup/20261215T040000Z"; cp "$pub/opencode.db" "$D/backup/20261215T040000Z/opencode.db"   # no proof
make_proven "20261215T050000Z"; : >"$D/backup/20261215T050000Z/opencode.db"                             # 0-byte DB
make_proven "20261215T051000Z"; mutate_proof 20261215T051000Z 'p["output_db_bytes"] += 1'                # size mismatch
make_proven "20261215T052000Z"; mutate_proof 20261215T052000Z 'p["schema_version"] = 12'                 # schema 12
make_proven "20261215T053000Z"; mutate_proof 20261215T053000Z 'p["output_counts"]["session_v2"] = 2'     # mismatched counts
make_proven "20261215T054000Z"; mutate_proof 20261215T054000Z 'p["source_counts"]["session_v2"] = 0; p["output_counts"]["session_v2"] = 0'  # 0 sessions
make_proven "20261215T055000Z"; mutate_proof 20261215T055000Z 'p["quick_check"] = "corrupt"'
make_proven "20261215T056000Z"
"$PYTHON3" -I - "$D/backup/20261215T056000Z/proof.json" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
# Duplicate key: corrupt first, ok last — last-value-wins must not validate.
open(path, "w", encoding="utf-8").write('{"quick_check": "corrupt", ' + text.lstrip("{ \n"))
PY
mkdir -p "$D/backup/20261215T060000"; cp "$pub/opencode.db" "$D/backup/20261215T060000/opencode.db"     # legacy local
ln -s "$D/backup/20261215T030000Z" "$D/backup/20261215T070000Z"                                         # symlink

invalid_ok=1
for bad in 20261215T040000Z 20261215T050000Z 20261215T051000Z 20261215T052000Z 20261215T053000Z 20261215T054000Z 20261215T055000Z 20261215T056000Z 20261215T060000 20261215T070000Z; do
  run_snap validate-proof "$D/backup/$bad"
  if [ "$rc" -eq 0 ]; then invalid_ok=0; echo "validator wrongly accepted $bad" >&2; fi
done
[ "$invalid_ok" -eq 1 ] && ok "shared validator rejects no-proof, 0-byte, size-mismatch, schema 12, count-mismatch, 0-session, bad quick_check, duplicate proof key, legacy, symlink" || fail "validator accepted an invalid backup"

run_snap prune --dir "$D/backup" --keep 2 --apply
[ "$rc" -eq 0 ] \
  && [ ! -e "$D/backup/20261215T010000Z" ] \
  && [ -d "$D/backup/20261215T020000Z" ] \
  && [ -d "$D/backup/20261215T030000Z" ] \
  && [ -d "$D/backup/20261215T040000Z" ] \
  && [ -d "$D/backup/20261215T050000Z" ] \
  && [ -d "$D/backup/20261215T054000Z" ] \
  && [ -d "$D/backup/20261215T060000" ] \
  && [ -L "$D/backup/20261215T070000Z" ] \
  && ok "prune keeps newest 2 proven UTC backups; invalid/0-byte/unproven/legacy/symlink never evict proven ones or get deleted" \
  || fail "prune wrong rc=$rc dirs=$(ls "$D/backup"): $out"

# --- 12. Argument contract ----------------------------------------------------
run_snap --help extra
[ "$rc" -eq 2 ] && ok "--help extra rejected" || fail "--help extra rc=$rc"
run_snap backup --apply
[ "$rc" -eq 2 ] && ok "backup --apply without --keep rejected" || fail "backup --apply rc=$rc"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "ALL PASS"
harness_summary
