#!/usr/bin/env bash
# Fixture-DB test for opencode-db-vacuum.sh's real VACUUM INTO + verify +
# swap core (#1088).
#
# The args suite pins the argument parser, the pids suite pins the
# opencode_pids() guard, and the args suite's only full runs are a
# --dry-run (exits before any vacuum) and the #1051 preflight refusal
# (refuses before VACUUM INTO runs). Nothing let the real script reach
# step 5: VACUUM INTO a compacted copy, verify integrity + per-table row
# counts, then swap it in (original kept as ${DB}.old, -wal/-shm
# removed). A swap or row-count regression would pass every other check
# and surface as a damaged or un-shrunk live database -- the step
# full-clean.sh used to run unattended (removed 2026-12-08). This suite drives the real script
# against hand-built fixture SQLite DBs and pins that core, following
# the #1050 prune suite's precedent. Its --auto-vacuum case caught a
# real bug: the script set PRAGMA auto_vacuum in its own sqlite3
# connection, where the setting is lost on disconnect, so the flag was
# a no-op on any non-empty DB; the script now applies the pragma in
# the same connection as its VACUUM INTO.
#
# Hermetic: lib/test-harness.sh supplies the scratch environment and the
# scoped `ps` double (no processes, so vacuum's running-process guard
# sees a stopped opencode on any machine). Fixture DBs only -- never a
# real user database.
#
# Run: ./opencode-db-vacuum.test.sh
# It is run by the flake check `opencode-db-vacuum-tests`.
set -u

cd "$(dirname "$0")" || exit

# shellcheck source=lib/test-harness.sh
. ./lib/test-harness.sh
harness_init || exit 1

failures=0
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }
ok() { echo "ok: $1"; }
# ok_if_clean <failures-before> <message>: print ok only if the case
# added no failures.
ok_if_clean() { [ "$failures" -eq "$1" ] && ok "$2"; return 0; }

command -v sqlite3 >/dev/null || { echo "sqlite3 required" >&2; exit 1; }

# Stub ps: no processes at all, so opencode_pids() finds nothing running.
harness_ps_double_begin || exit 1

VACUUM=./opencode-db-vacuum.sh

# Fixture layout: the four tables vacuum's verification counts.
# session/message/part hold 500 rows each. event holds 500 rows with
# ~512-char payloads, 490 of them deleted before the run, leaving 10
# rows and a real freelist -- so a real run has something to reclaim
# (freelist_count 0 makes the script stop before vacuuming) and the
# swapped file must be measurably smaller. Expected counts after any
# successful vacuum: 500/500/500/10.
mk_fixture() { # $1 = db path
  sqlite3 "$1" <<'SQL'
CREATE TABLE session(id TEXT PRIMARY KEY);
CREATE TABLE message(id TEXT PRIMARY KEY);
CREATE TABLE part(id TEXT PRIMARY KEY);
CREATE TABLE event(id TEXT PRIMARY KEY, data TEXT);
WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 500)
INSERT INTO session SELECT 'ses_' || n FROM c;
WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 500)
INSERT INTO message SELECT 'msg_' || n FROM c;
WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 500)
INSERT INTO part SELECT 'prt_' || n FROM c;
WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 500)
INSERT INTO event SELECT 'ev_' || n, hex(randomblob(256)) FROM c;
DELETE FROM event WHERE CAST(substr(id, 4) AS INTEGER) > 10;
SQL
}

count_of() { sqlite3 "$1" "SELECT COUNT(*) FROM $2;"; }
size_of() { wc -c <"$1" | tr -d ' '; }
counts_ok() { # $1 = db path
  [ "$(count_of "$1" session)" = "500" ] && [ "$(count_of "$1" message)" = "500" ] \
    && [ "$(count_of "$1" part)" = "500" ] && [ "$(count_of "$1" event)" = "10" ]
}
freelist_of() { sqlite3 "$1" 'PRAGMA freelist_count;'; }

fx="$HOME/fx"; mkdir -p "$fx"

# Fixture sanity: the freelist must be non-trivial, or every case below
# would silently exercise the script's nothing-to-reclaim early exit.
db="$fx/sanity.db"; mk_fixture "$db"
[ "$(freelist_of "$db")" -gt 0 ] || fail "fixture freelist_count is 0; real-vacuum cases would not run"
counts_ok "$db" || fail "fixture counts are not 500/500/500/10 before any run"
ok_if_clean 0 "fixture has a real freelist and counts 500/500/500/10"

# --- Real run: VACUUM INTO + verify + swap, backup kept. ---------------
before=$failures
db="$fx/happy.db"; mk_fixture "$db"
orig_size="$(size_of "$db")"
out="$(bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "real run exited $rc: $out"
else
  new_size="$(size_of "$db")"
  [ "$new_size" -lt "$orig_size" ] || fail "swapped DB did not shrink: $orig_size -> $new_size"
  counts_ok "$db" || fail "row counts after swap are not 500/500/500/10"
  [ -f "${db}.old" ] || fail "backup ${db}.old missing after swap"
  [ -f "${db}.old" ] && [ "$(size_of "${db}.old")" = "$orig_size" ] \
    || fail "backup ${db}.old size $(size_of "${db}.old" 2>/dev/null), expected original $orig_size"
  integ="$(sqlite3 "$db" 'PRAGMA integrity_check;')"
  [ "$integ" = "ok" ] || fail "integrity_check after swap: $integ"
  [ ! -e "${db}.compact" ] || fail "compacted copy left behind after swap"
  ok_if_clean "$before" "real run shrinks the DB, preserves 500/500/500/10, keeps .old at the original size, integrity ok"
fi

# --- Existing .old refusal leaves the DB byte-identical. ---------------
before=$failures
db="$fx/old.db"; mk_fixture "$db"
cp "$db" "$fx/old.before"
touch "${db}.old"
out="$(bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "existing-.old run exited 0, expected refusal: $out"
cmp -s "$db" "$fx/old.before" || fail "existing-.old refusal changed the DB"
[ ! -e "${db}.compact" ] || fail "existing-.old refusal created a compacted copy"
ok_if_clean "$before" "existing .old refuses, DB byte-identical, no compacted copy created"

# --- Existing .compact refusal leaves the DB byte-identical. -----------
before=$failures
db="$fx/compact.db"; mk_fixture "$db"
cp "$db" "$fx/compact.before"
printf 'sentinel\n' >"${db}.compact"
out="$(bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "existing-.compact run exited 0, expected refusal: $out"
cmp -s "$db" "$fx/compact.before" || fail "existing-.compact refusal changed the DB"
[ "$(cat "${db}.compact")" = "sentinel" ] || fail "existing-.compact refusal overwrote the placeholder"
ok_if_clean "$before" "existing .compact refuses, DB byte-identical, placeholder untouched"

# --- --no-backup removes .old after the swap. ---------------------------
before=$failures
db="$fx/nobackup.db"; mk_fixture "$db"
orig_size="$(size_of "$db")"
out="$(bash "$VACUUM" --db "$db" -y --no-backup 2>&1)"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "--no-backup run exited $rc: $out"
else
  [ ! -e "${db}.old" ] || fail "--no-backup left ${db}.old behind"
  counts_ok "$db" || fail "row counts after --no-backup swap are not 500/500/500/10"
  [ "$(size_of "$db")" -lt "$orig_size" ] || fail "--no-backup swap did not shrink the DB"
  ok_if_clean "$before" "--no-backup swaps, shrinks, preserves counts, and removes .old"
fi

# --- Custom --into path is the copy that gets swapped in. ---------------
before=$failures
db="$fx/custom.db"; mk_fixture "$db"
into="$fx/custom.compact"
out="$(bash "$VACUUM" --db "$db" -y --into "$into" 2>&1)"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "custom --into run exited $rc: $out"
else
  counts_ok "$db" || fail "row counts after custom --into swap are not 500/500/500/10"
  [ -f "${db}.old" ] || fail "custom --into run missing backup ${db}.old"
  [ ! -e "$into" ] || fail "custom --into copy was not moved into place"
  [ ! -e "${db}.compact" ] || fail "custom --into run also wrote the default .compact path"
  ok_if_clean "$before" "custom --into copy is verified and swapped in; default .compact path unused"
fi

# --- --auto-vacuum reads back as INCREMENTAL on the swapped DB. ---------
before=$failures
db="$fx/autovac.db"; mk_fixture "$db"
out="$(bash "$VACUUM" --db "$db" -y --auto-vacuum 2>&1)"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "--auto-vacuum run exited $rc: $out"
else
  av="$(sqlite3 "$db" 'PRAGMA auto_vacuum;')"
  [ "$av" = "2" ] || fail "auto_vacuum on swapped DB is $av, expected 2 (INCREMENTAL)"
  counts_ok "$db" || fail "row counts after --auto-vacuum swap are not 500/500/500/10"
  ok_if_clean "$before" "--auto-vacuum bakes INCREMENTAL (2) into the swapped DB, counts preserved"
fi
# --- freelist 0 + --auto-vacuum still applies the pragma (#1920). ------
# The nothing-to-reclaim early exit used to swallow --auto-vacuum: the
# run exited 0 with auto_vacuum still NONE. The pragma only persists
# when set in the same connection as a VACUUM (#1088), so the script
# now vacuums anyway when the flag is set. The no-flag run on the same
# fixture must keep the early exit (and change nothing).
before=$failures
db="$fx/freelist0.db"
sqlite3 "$db" "CREATE TABLE session(id TEXT); CREATE TABLE message(id TEXT); CREATE TABLE part(id TEXT); CREATE TABLE event(id TEXT); INSERT INTO session VALUES('a'); INSERT INTO message VALUES('a'); INSERT INTO part VALUES('a'); INSERT INTO event VALUES('a');"
[ "$(freelist_of "$db")" = "0" ] || fail "freelist-0 fixture actually has a nonzero freelist"
out="$(bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "freelist-0 no-flag run exited $rc: $out"
else
  printf '%s' "$out" | grep -q 'Nothing to reclaim' || fail "freelist-0 no-flag run lost the early exit: $out"
  [ "$(sqlite3 "$db" 'PRAGMA auto_vacuum;')" = "0" ] || fail "freelist-0 no-flag run changed auto_vacuum"
  [ ! -e "${db}.old" ] || fail "freelist-0 no-flag run swapped the DB"
fi
out="$(bash "$VACUUM" --db "$db" -y --auto-vacuum 2>&1)"; rc=$?
if [ "$rc" -ne 0 ]; then
  fail "freelist-0 --auto-vacuum run exited $rc: $out"
else
  av="$(sqlite3 "$db" 'PRAGMA auto_vacuum;')"
  [ "$av" = "2" ] || fail "freelist-0 --auto-vacuum left auto_vacuum at $av, expected 2 (INCREMENTAL)"
  [ "$(count_of "$db" session)" = "1" ] && [ "$(count_of "$db" event)" = "1" ] || fail "freelist-0 --auto-vacuum run changed row counts"
  ok_if_clean "$before" "freelist 0: no-flag run early-exits unchanged; --auto-vacuum vacuums and bakes INCREMENTAL (2)"
fi


# --- Failed row-count queries abort before the swap (#1386). ----------
# The verify loop used to turn a failed COUNT(*) on the original into
# "skip" and continue silently: if all four counts failed, zero row
# counts were verified and the swap proceeded at exit 0 (a failed count
# on the compacted copy already died, via the mismatch check). A shim
# sqlite3 that fails only COUNT(*) queries against one side's
# read-only URI pins the fix: either side failing must abort before
# the swap, naming the table and the side, with the original untouched.
real_sqlite3="$(command -v sqlite3)"
mk_count_fail_shim() { # $1 = shim dir, $2 = URI fragment whose COUNTs fail
  mkdir -p "$1"
  # The shebang must name a real interpreter: /usr/bin/env does not exist in
  # the nix build sandbox (#978, #1408), so the shim died with "bad
  # interpreter" and both count-failure scenarios failed for the wrong
  # reason. patchShebangs cannot help here because the file only exists at
  # run time. Expand bash's resolved path when the shim is generated.
  cat >"$1/sqlite3" <<EOF
#!$(command -v bash)
for a in "\$@"; do
  case "\$a" in
    *"SELECT COUNT(*) FROM"*)
      for b in "\$@"; do
        case "\$b" in
          *"$2"*) echo 'Error: simulated count failure' >&2; exit 1 ;;
        esac
      done
      ;;
  esac
done
exec $real_sqlite3 "\$@"
EOF
  chmod +x "$1/sqlite3"
}

before=$failures
db="$fx/countfail-orig.db"; mk_fixture "$db"
cp "$db" "$fx/countfail-orig.before"
shimdir="$HOME/countfail-orig-shim"
mk_count_fail_shim "$shimdir" "$(basename "$db")?mode=ro"
out="$(PATH="$shimdir:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "original-side count failure exited 0, expected abort before swap: $out"
case "$out" in
  *"row count query failed for session on the original"*) ;;
  *) fail "original-side count failure did not name table and side: $out" ;;
esac
cmp -s "$db" "$fx/countfail-orig.before" || fail "original-side count failure changed the DB (swap happened?)"
[ ! -e "${db}.old" ] || fail "original-side count failure created ${db}.old (swap happened)"
ok_if_clean "$before" "failed COUNT(*) on the original aborts before the swap, naming table and side, original untouched"

before=$failures
db="$fx/countfail-compact.db"; mk_fixture "$db"
cp "$db" "$fx/countfail-compact.before"
shimdir="$HOME/countfail-compact-shim"
mk_count_fail_shim "$shimdir" ".compact?mode=ro"
out="$(PATH="$shimdir:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "compacted-side count failure exited 0, expected abort before swap: $out"
case "$out" in
  *"row count query failed for session on the compacted copy"*) ;;
  *) fail "compacted-side count failure did not name table and side: $out" ;;
esac
cmp -s "$db" "$fx/countfail-compact.before" || fail "compacted-side count failure changed the DB (swap happened?)"
[ ! -e "${db}.old" ] || fail "compacted-side count failure created ${db}.old (swap happened)"
ok_if_clean "$before" "failed COUNT(*) on the compacted copy aborts before the swap, naming table and side, original untouched"


# --- Many-line integrity_check must not SIGPIPE the capture (#1460). --
# Both integrity captures used to read through `| head -1` under
# pipefail: integrity_check emits one line per problem, so on a damaged
# DB the output exceeds the pipe buffer, head exits, sqlite3 dies with
# SIGPIPE, and the script aborted with exit 141 and no verdict. A shim
# sqlite3 that floods integrity_check with 5000 lines pins the fix
# (full capture + in-shell first line): each gate must reach its die
# message at exit 1. real_sqlite3 is defined by the #1386 section above.
mk_integrity_flood_shim() { # $1 = shim dir, $2 = all | compact
  mkdir -p "$1"
  cat >"$1/sqlite3" <<EOF
#!$(command -v bash)
for a in "\$@"; do
  case "\$a" in
    *integrity_check*)
      if [ "$2" = compact ]; then
        hit=0
        for b in "\$@"; do case "\$b" in *.compact*) hit=1 ;; esac; done
        [ "\$hit" -eq 1 ] || exec $real_sqlite3 "\$@"
      fi
      i=1; while [ \$i -le 5000 ]; do echo "row 999\$i missing from index idx_corrupt"; i=\$((i + 1)); done
      exit 0 ;;
  esac
done
exec $real_sqlite3 "\$@"
EOF
  chmod +x "$1/sqlite3"
}

before=$failures
db="$fx/icflood-pre.db"; mk_fixture "$db"
cp "$db" "$fx/icflood-pre.before"
shimdir="$HOME/icflood-pre-shim"
mk_integrity_flood_shim "$shimdir" all
out="$(PATH="$shimdir:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -eq 1 ] || fail "pre-vacuum integrity flood exited $rc, expected 1 (141 is the SIGPIPE bug): $out"
case "$out" in
  *"integrity check failed -- do NOT vacuum"*) ;;
  *) fail "pre-vacuum integrity flood did not print the corruption verdict: $out" ;;
esac
cmp -s "$db" "$fx/icflood-pre.before" || fail "pre-vacuum integrity flood changed the DB"
[ ! -e "${db}.compact" ] || fail "pre-vacuum integrity flood created a compacted copy"
ok_if_clean "$before" "many-line integrity_check at the pre-vacuum gate dies at exit 1 with the corruption verdict, DB untouched"

before=$failures
db="$fx/icflood-compact.db"; mk_fixture "$db"
cp "$db" "$fx/icflood-compact.before"
shimdir="$HOME/icflood-compact-shim"
mk_integrity_flood_shim "$shimdir" compact
out="$(PATH="$shimdir:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -eq 1 ] || fail "compacted-copy integrity flood exited $rc, expected 1 (141 is the SIGPIPE bug): $out"
case "$out" in
  *"compacted copy failed integrity check"*) ;;
  *) fail "compacted-copy integrity flood did not print the verification verdict: $out" ;;
esac
cmp -s "$db" "$fx/icflood-compact.before" || fail "compacted-copy integrity flood changed the original DB (swap happened?)"
[ ! -e "${db}.old" ] || fail "compacted-copy integrity flood created ${db}.old (swap happened)"
ok_if_clean "$before" "many-line integrity_check on the compacted copy dies at exit 1 with the verification verdict, original untouched"

# --- Swap failure must restore the original at the active path (#1780).
# The swap used to be `mv "$DB" "${DB}.old"` then `mv "$COMPACT" "$DB"`:
# with --into on another volume the second mv is a copy onto the database
# volume, and a failure there (ENOSPC on the volume the user said was
# tight) exited under `set -e` with the active path missing. The script
# now puts the verified copy on the database's filesystem before any
# rename -- a byte-compared staging copy when --into is on another
# filesystem, the copy itself (renamed in) when it already shares the
# database's filesystem -- then swaps with two same-filesystem renames
# and an explicit rollback. PATH shims inject the failure points,
# following
# the count-fail shim precedent above: an mv that fails only when its
# source is the staging file (the swap-in rename), and a cp that fails
# only when its destination is the staging file (the staging copy).
real_mv="$(command -v mv)"
real_cp="$(command -v cp)"

mk_swap_mv_fail_shim() { # $1 = shim dir
  mkdir -p "$1"
  cat >"$1/mv" <<EOF
#!/bin/sh
for a in "\$@"; do
  case "\$a" in
    *.staging|*.compact) echo "mv: No space left on device (simulated swap failure)" >&2; exit 1 ;;
  esac
done
exec $real_mv "\$@"
EOF
  chmod +x "$1/mv"
}

mk_stage_cp_fail_shim() { # $1 = shim dir
  mkdir -p "$1"
  cat >"$1/cp" <<EOF
#!/bin/sh
last=""
for a in "\$@"; do last="\$a"; done
case "\$last" in
  *.staging) echo "cp: No space left on device (simulated staging failure)" >&2; exit 1 ;;
esac
exec $real_cp "\$@"
EOF
  chmod +x "$1/cp"
}

before=$failures
db="$fx/swapfail.db"; mk_fixture "$db"
cp "$db" "$fx/swapfail.before"
shimdir="$HOME/swapfail-shim"
mk_swap_mv_fail_shim "$shimdir"
out="$(PATH="$shimdir:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "swap-in mv failure exited 0, expected rollback + failure: $out"
case "$out" in
  *"swap failed; the original database has been restored"*) ;;
  *) fail "swap-in mv failure did not report the restore: $out" ;;
esac
cmp -s "$db" "$fx/swapfail.before" || fail "swap-in mv failure left the active path missing or changed"
counts_ok "$db" || fail "row counts after swap-in mv rollback are not 500/500/500/10"
[ ! -e "${db}.old" ] || fail "swap-in mv rollback left ${db}.old behind (original not restored?)"
[ ! -e "${db}.staging" ] || fail "swap-in mv rollback left the staging file behind"
ok_if_clean "$before" "injected swap-in mv failure rolls back: original restored byte-identical at the active path, no .old or .staging left"

# A second filesystem for the cross-filesystem cases below. Nix's Darwin
# builder has no /dev/shm, so its check injects a second-volume path and a
# stat double that gives it a distinct device identity. The files remain
# inside the fixture HOME; this drives the same cross-filesystem code path
# deterministically without requiring a mounted volume.
xdir=""
statshim=""
statshim_prefix=""
if [ -n "${VACUUM_TEST_SECOND_FS_DIR:-}" ]; then
  xdir="$VACUUM_TEST_SECOND_FS_DIR"
  mkdir -p "$xdir"
  real_stat="$(command -v stat)"
  statshim="$HOME/second-fs-stat-shim"
  mkdir -p "$statshim"
  cat >"$statshim/stat" <<EOF
#!/bin/sh
path=""
follow=0
for arg in "\$@"; do
  path="\$arg"
  [ "\$arg" = "-L" ] && follow=1
done
case "\$path" in
  "$xdir"|"$xdir"/*|"$fx"/xlink-parent/*) echo second-device; exit 0 ;;
  "$fx"/xlink-parent)
    if [ "\$follow" -eq 1 ]; then echo second-device; else echo database-device; fi
    exit 0 ;;
  "$fx"|"$fx"/*) echo database-device; exit 0 ;;
esac
exec "$real_stat" "\$@"
EOF
  chmod +x "$statshim/stat"
  statshim_prefix="$statshim:"
elif [ -d /dev/shm ] && [ -w /dev/shm ]; then
  dev_of() { stat -c %d "$1" 2>/dev/null || df -P "$1" | awk 'NR==2 {print $1}'; }
  if [ "$(dev_of "$fx")" != "$(dev_of /dev/shm)" ]; then xdir="/dev/shm"; fi
fi

# The staging copy exists only on the cross-filesystem path (a
# same-filesystem copy is renamed in, never copied), so the staging
# failure is injected with --into on the second filesystem.
if [ -n "$xdir" ]; then
before=$failures
db="$fx/stagefail.db"; mk_fixture "$db"
cp "$db" "$fx/stagefail.before"
shimdir="$HOME/stagefail-shim"
mk_stage_cp_fail_shim "$shimdir"
out="$(PATH="$shimdir:$statshim_prefix$PATH" bash "$VACUUM" --db "$db" --into "$xdir/stagefail-$$.compact" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "staging cp failure exited 0, expected failure before any rename: $out"
case "$out" in
  *"could not stage the compacted copy"*) ;;
  *) fail "staging cp failure did not name the staging failure: $out" ;;
esac
cmp -s "$db" "$fx/stagefail.before" || fail "staging cp failure changed the DB (a rename happened?)"
[ ! -e "${db}.old" ] || fail "staging cp failure created ${db}.old (a rename happened?)"
[ ! -e "${db}.staging" ] || fail "staging cp failure left a partial staging file behind"
rm -f "$xdir/stagefail-$$.compact"
ok_if_clean "$before" "injected staging cp failure (cross-filesystem --into) aborts before any rename, original untouched, no partial staging file"
else
  harness_environment_waiver "second-filesystem" "staging copy failure" "no second filesystem available on this runner"
fi

# --- Same-filesystem swap never copies (Codex review on #1781).
# The preflight used to budget one compacted copy while the swap then
# made a second one beside the database, so a volume with room for
# exactly one copy passed preflight and failed staging with ENOSPC
# after the expensive vacuum. The swap now renames the verified copy
# in when it already shares the database's filesystem. A cp shim that
# fails EVERY cp proves no copy is attempted on that path: the run
# must still succeed end to end.
mk_no_cp_shim() { # $1 = shim dir
  mkdir -p "$1"
  cat >"$1/cp" <<EOF
#!/bin/sh
echo "cp: No space left on device (simulated: no copy may happen here)" >&2; exit 1
EOF
  chmod +x "$1/cp"
}

before=$failures
db="$fx/renamein.db"; mk_fixture "$db"
orig_size="$(size_of "$db")"
shimdir="$HOME/renamein-shim"
mk_no_cp_shim "$shimdir"
out="$(PATH="$shimdir:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || fail "same-filesystem run with cp disabled exited $rc (a staging copy was attempted?): $out"
[ "$(size_of "$db")" -lt "$orig_size" ] || fail "same-filesystem rename-in swap did not shrink the DB"
counts_ok "$db" || fail "row counts after rename-in swap are not 500/500/500/10"
[ -f "${db}.old" ] || fail "rename-in swap missing backup ${db}.old"
[ ! -e "${db}.staging" ] || fail "rename-in swap left a staging file behind"
[ ! -e "${db}.compact" ] || fail "rename-in swap left the compact copy behind (it should BE the active DB now)"
ok_if_clean "$before" "same-filesystem swap renames the verified copy in with cp disabled entirely: no second copy is ever made"

# --- Symlinked --into parent on another filesystem is cross-filesystem
# (Codex review on #1781). fs_id stat'ed the --into parent without
# dereferencing, so a parent directory that is a symlink onto another
# filesystem reported the link's own device and read as same-filesystem:
# the swap then renamed the original away and copied the compacted copy
# in, skipping both the database-volume space check and safe staging.
# The run must take the staging path instead.
if [ -n "$xdir" ]; then
  before=$failures
  db="$fx/xlink.db"; mk_fixture "$db"
  orig_size="$(size_of "$db")"
  mkdir -p "$xdir/vacuum-xlink-$$"
  ln -s "$xdir/vacuum-xlink-$$" "$fx/xlink-parent"
  into="$fx/xlink-parent/xlink.compact"
  out="$(PATH="$statshim_prefix$PATH" bash "$VACUUM" --db "$db" --into "$into" --force -y 2>&1)"; rc=$?
  [ "$rc" -eq 0 ] || fail "symlinked cross-filesystem --into exited $rc: $out"
  case "$out" in
    *"staging the verified copy beside the database"*) ;;
    *) fail "symlinked cross-filesystem --into did not take the staging path: $out" ;;
  esac
  case "$out" in
    *"already on the database filesystem"*) fail "symlinked cross-filesystem --into was misread as same-filesystem: $out" ;;
  esac
  [ "$(size_of "$db")" -lt "$orig_size" ] || fail "symlinked cross-filesystem swap did not shrink the DB"
  counts_ok "$db" || fail "row counts after symlinked cross-filesystem swap are not 500/500/500/10"
  [ -f "${db}.old" ] || fail "symlinked cross-filesystem swap missing backup ${db}.old"
  [ ! -e "$into" ] || fail "symlinked cross-filesystem --into copy was left behind after the swap"
  [ ! -e "${db}.staging" ] || fail "symlinked cross-filesystem swap left a staging file behind"
  rm -rf "$xdir/vacuum-xlink-$$"
  ok_if_clean "$before" "symlinked --into parent on another filesystem is treated as cross-filesystem: staged swap, DB shrunk, counts intact, no leftovers"
else
  harness_environment_waiver "second-filesystem" "symlinked cross-filesystem --into" "no second filesystem available on this runner"
fi

# --- Cross-filesystem --into succeeds through the staging swap (#1780).
# The documented low-space route: compacted copy written to another
# volume, staged back beside the database, swapped in by rename. Runs
# only when a genuinely different filesystem is available; /dev/shm is
# the usual second filesystem on Linux, and the device numbers must
# actually differ or the case would silently be same-filesystem.
if [ -n "$xdir" ]; then
  before=$failures
  db="$fx/xfs.db"; mk_fixture "$db"
  orig_size="$(size_of "$db")"
  into="$xdir/vacuum-xfs-$$.compact"
  out="$(PATH="$statshim_prefix$PATH" bash "$VACUUM" --db "$db" --into "$into" --force -y 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ]; then
    fail "cross-filesystem --into run exited $rc: $out"
  else
    [ "$(size_of "$db")" -lt "$orig_size" ] || fail "cross-filesystem swap did not shrink the DB"
    counts_ok "$db" || fail "row counts after cross-filesystem swap are not 500/500/500/10"
    [ -f "${db}.old" ] || fail "cross-filesystem swap missing backup ${db}.old"
    [ ! -e "$into" ] || fail "cross-filesystem --into copy was left behind after the swap"
    [ ! -e "${db}.staging" ] || fail "cross-filesystem swap left the staging file behind"
  fi
  rm -f "$into"
  ok_if_clean "$before" "cross-filesystem --into (DB on one volume, copy on /dev/shm) swaps in via staging, backup kept, no leftovers"
else
  harness_environment_waiver "second-filesystem" "cross-filesystem --into" "no second filesystem available on this runner"
fi

# --- Failing ps snapshot: real run refuses, DB byte-identical (#1816). -
# The guard used to count a failed ps as zero processes, so a real run
# swapped the DB under an unknown writer state. The valid-empty
# counterpart is the exit-0 stub ps the whole suite above runs under.
before=$failures
failbin="$HOME/failbin"; mkdir -p "$failbin"
printf '#!/bin/sh\necho "ps: simulated snapshot failure" >&2\nexit 1\n' >"$failbin/ps"; chmod +x "$failbin/ps"
db="$fx/psfail.db"; mk_fixture "$db"
cp "$db" "$fx/psfail.before"
out="$(PATH="$failbin:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "failing ps: real run exited 0, expected refusal: $out"
case "$out" in *"ps snapshot failed"*) ;; *) fail "failing ps: refusal does not name the failed snapshot: $out" ;; esac
cmp -s "$db" "$fx/psfail.before" || fail "failing ps: real run mutated the fixture DB"
[ ! -e "${db}.old" ] || fail "failing ps: real run left a .old backup behind"
ok_if_clean "$before" "failing ps snapshot: real vacuum refuses, fixture DB byte-identical, no .old"

# --- Failing ps snapshot: dry run reports UNKNOWN, changes nothing. ----
before=$failures
out="$(PATH="$failbin:$PATH" bash "$VACUUM" --db "$db" --dry-run 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || fail "failing ps: dry run exited $rc, expected 0: $out"
case "$out" in *UNKNOWN*) ;; *) fail "failing ps: dry run does not report the unknown guard state: $out" ;; esac
cmp -s "$db" "$fx/psfail.before" || fail "failing ps: dry run mutated the fixture DB"
ok_if_clean "$before" "failing ps snapshot: dry run reports UNKNOWN and changes nothing"

# --- lsof failure is unknown, not an empty holder result. ----------------
# Report an OpenCode process so the database-specific holder query is made.
processbin="$HOME/processbin"; mkdir -p "$processbin"
cat >"$processbin/ps" <<'EOF'
#!/bin/sh
case "$*" in
  *"-eo pid=,ppid=,args="*) printf '424242 1 opencode\n' ;;
  *"-o pid=,args="*) printf '424242 opencode\n' ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$processbin/ps"
mk_lsof() { # $1 = dir, $2 = behavior: fail | empty | holder
  mkdir -p "$1"
  case "$2" in
    fail) printf '#!/bin/sh\necho "lsof: simulated failure" >&2\nexit 1\n' >"$1/lsof" ;;
    empty) printf '#!/bin/sh\nexit 1\n' >"$1/lsof" ;;
    badstatus) printf '#!/bin/sh\nexit 2\n' >"$1/lsof" ;;
    holder) printf '#!/bin/sh\nprintf "424242\\n"\nexit 0\n' >"$1/lsof" ;;
  esac
  chmod +x "$1/lsof"
}

before=$failures
db="$fx/lsoffail.db"; mk_fixture "$db"; cp "$db" "$fx/lsoffail.before"
shimdir="$HOME/lsof-fail"; mk_lsof "$shimdir" fail
out="$(PATH="$shimdir:$processbin:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "failed lsof: real run exited 0, expected refusal: $out"
case "$out" in *"holder state is unknown"*) ;; *) fail "failed lsof: real run did not report unknown holder state: $out" ;; esac
cmp -s "$db" "$fx/lsoffail.before" || fail "failed lsof: real run mutated fixture DB"
[ ! -e "${db}.old" ] || fail "failed lsof: real run created .old"
out="$(PATH="$shimdir:$processbin:$PATH" bash "$VACUUM" --db "$db" --dry-run 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || fail "failed lsof: dry run exited $rc: $out"
case "$out" in *"holder state"*UNKNOWN*) ;; *) fail "failed lsof: dry run did not clearly report UNKNOWN: $out" ;; esac
cmp -s "$db" "$fx/lsoffail.before" || fail "failed lsof: dry run mutated fixture DB"
ok_if_clean "$before" "failed lsof with reported OpenCode process: real vacuum refuses and dry run reports UNKNOWN; DB unchanged"

before=$failures
db="$fx/lsofempty.db"; mk_fixture "$db"
shimdir="$HOME/lsof-empty"; mk_lsof "$shimdir" empty
out="$(PATH="$shimdir:$processbin:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -eq 0 ] || fail "successful empty lsof: real run exited $rc: $out"
counts_ok "$db" || fail "successful empty lsof: normal vacuum did not preserve row counts"
[ -f "${db}.old" ] || fail "successful empty lsof: expected normal vacuum backup"
ok_if_clean "$before" "real lsof no-match (silent exit 1, no holders) preserves behavior: vacuum completes and keeps backup"

before=$failures
db="$fx/lsofbad.db"; mk_fixture "$db"; cp "$db" "$fx/lsofbad.before"
shimdir="$HOME/lsof-badstatus"; mk_lsof "$shimdir" badstatus
out="$(PATH="$shimdir:$processbin:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "silent exit-2 lsof: real run exited 0, expected refusal: $out"
case "$out" in *"holder state is unknown"*) ;; *) fail "silent exit-2 lsof: real run did not report unknown holder state: $out" ;; esac
cmp -s "$db" "$fx/lsofbad.before" || fail "silent exit-2 lsof: real run mutated fixture DB"
[ ! -e "${db}.old" ] || fail "silent exit-2 lsof: real run created .old"
ok_if_clean "$before" "silent exit-2 lsof is UNKNOWN: real vacuum refuses; DB unchanged"

before=$failures
db="$fx/lsofholder.db"; mk_fixture "$db"; cp "$db" "$fx/lsofholder.before"
shimdir="$HOME/lsof-holder"; mk_lsof "$shimdir" holder
out="$(PATH="$shimdir:$processbin:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "positive-holder lsof: real run exited 0, expected refusal: $out"
cmp -s "$db" "$fx/lsofholder.before" || fail "positive-holder lsof: real run mutated fixture DB"
[ ! -e "${db}.old" ] || fail "positive-holder lsof: real run created .old"
ok_if_clean "$before" "successful positive lsof result preserves behavior: real vacuum refuses and DB is unchanged"

# --- Writer appearing after the first guard aborts before swap (#2251).
# The preflight guard ran once, minutes before the swap; a writer that
# starts after it (during VACUUM INTO, verification, or the prompt) had
# its writes silently discarded by the renames. A ps double that reports
# no processes on its first snapshot and an opencode process on every
# later snapshot, plus an lsof double reporting that process as holding
# the DB, pins the pre-swap re-check: the run must refuse, naming the
# late writer, with the original byte-identical and no .old created.
before=$failures
db="$fx/latewriter.db"; mk_fixture "$db"; cp "$db" "$fx/latewriter.before"
latebin="$HOME/latewriterbin"; mkdir -p "$latebin"
cat >"$latebin/ps" <<EOF
#!$(command -v bash)
case "\$*" in
  *"-eo pid=,ppid=,args="*)
    if [ -e "$latebin/seen" ]; then printf '424243 1 opencode\n'; else : >"$latebin/seen"; fi ;;
  *"-o pid=,args="*) printf '424243 opencode\n' ;;
esac
exit 0
EOF
chmod +x "$latebin/ps"
printf '#!/bin/sh\nprintf "424243\\n"\nexit 0\n' >"$latebin/lsof"; chmod +x "$latebin/lsof"
out="$(PATH="$latebin:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "late writer: real run exited 0, expected pre-swap refusal: $out"
case "$out" in *"started after the first check"*) ;; *) fail "late writer: refusal does not name the late writer: $out" ;; esac
cmp -s "$db" "$fx/latewriter.before" || fail "late writer: real run mutated the fixture DB (swap happened?)"
[ ! -e "${db}.old" ] || fail "late writer: real run created ${db}.old (swap happened?)"
ok_if_clean "$before" "writer appearing after the first guard: pre-swap re-check refuses, original byte-identical, no .old"

# --- Row drift after verification aborts before the swap (#2251). -----
# Same window, caught by the count axis instead of the process axis: a
# sqlite3 double that lets the first verification pass (8 COUNT queries:
# original + compacted for 4 tables) through, then inserts a row into
# the original just before the 9th COUNT, pins the pre-swap row-count
# re-verification. The run must die on the mismatch with no swap: the
# active DB keeps the late row and no .old is created.
before=$failures
db="$fx/latedrift.db"; mk_fixture "$db"
driftbin="$HOME/latedriftbin"; mkdir -p "$driftbin"
cat >"$driftbin/sqlite3" <<EOF
#!$(command -v bash)
for a in "\$@"; do
  case "\$a" in
    *"SELECT COUNT(*) FROM"*)
      n=0; [ -f "$driftbin/count" ] && n="\$(cat "$driftbin/count")"
      n=\$((n + 1)); printf '%s' "\$n" >"$driftbin/count"
      if [ "\$n" -eq 9 ]; then $real_sqlite3 "$db" "INSERT INTO session VALUES('late_write');" || exit 1; fi
      ;;
  esac
done
exec $real_sqlite3 "\$@"
EOF
chmod +x "$driftbin/sqlite3"
out="$(PATH="$driftbin:$PATH" bash "$VACUUM" --db "$db" -y 2>&1)"; rc=$?
[ "$rc" -ne 0 ] || fail "late row drift: real run exited 0, expected pre-swap refusal: $out"
case "$out" in *"row count mismatch in session"*) ;; *) fail "late row drift: refusal does not name the drifted table: $out" ;; esac
[ "$(count_of "$db" session)" = "501" ] || fail "late row drift: active DB does not hold the late row (swap discarded it?)"
[ ! -e "${db}.old" ] || fail "late row drift: real run created ${db}.old (swap happened?)"
ok_if_clean "$before" "row drift after verification: pre-swap re-verification refuses on the mismatch, late row preserved, no .old"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "all opencode-db-vacuum core checks passed"
harness_ps_double_end
harness_summary
