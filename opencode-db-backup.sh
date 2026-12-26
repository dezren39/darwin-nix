#!/usr/bin/env bash
# Back up the OpenCode database with a completion proof (#1758).
#
# `just opencode-db-backup` is the only backup of the live OpenCode
# database, and the safety net the prune/vacuum recipes run behind.
# The pre-#1758 recipe proved neither of the two things its success
# line claimed:
#
# 1. That both clones landed. The copies ran as sqlite3 `.shell`
#    commands, and sqlite3 exits 0 even when a `.shell` command fails,
#    so a failed WAL clone still reached `echo "backup: ..."`. This
#    script has each `.shell` clone touch a sentinel file on success
#    and refuses to publish unless every sentinel is present.
# 2. That the copy's content matches the live database. The old
#    opencode-db-check only counted the copy's own rows, so a copy
#    missing its WAL passed. This script records the live
#    session/migration counts inside the same BEGIN IMMEDIATE lock
#    the clones are taken under, and compares the staged copy against
#    them before publishing; any difference fails the run.
#
# The copy is staged in a unique per-invocation directory under
# backup/ (mktemp -d backup/.partial.XXXXXX) — a name
# opencode-db-backup-prune.sh does not count as a backup — and is
# published into backup/<ts> only after both proofs pass, so a failed
# run is invisible to retention by construction and leaves no
# timestamp-named directory behind (the staging dir is removed on
# failure). Staging is unique per invocation (#2065): two runs started
# in the same second never share it, and the EXIT trap only ever
# removes the run's own staging.
#
# Test seams (used by opencode-db-backup.test.sh):
#   OPENCODE_DB_PATH     database to back up
#                        (default ~/.local/share/opencode/opencode.db)
#   OPENCODE_DB_SQLITE3  sqlite3 binary (default /usr/bin/sqlite3)
#   OPENCODE_DB_CLONE_CP clone command (default "/bin/cp -c", the
#                        macOS clonefile copy the recipe has always
#                        used; word-split on purpose)
#
# Run: ./opencode-db-backup.sh (takes no arguments; --help prints usage)
# It is run by the flake check `opencode-db-backup-tests`
# (via opencode-db-backup.test.sh) and by the just recipe
# `opencode-db-backup`.
set -euo pipefail

die() { echo "opencode-db-backup: $1" >&2; exit 1; }

usage() { echo "usage: opencode-db-backup.sh"; }

# Argument contract: this script takes no arguments (#2063). Any
# argument — a typo, or --help with trailing words — is rejected by
# name, with usage on stderr and exit 2, before any staging directory
# or sqlite work. Bare -h/--help prints usage and exits 0 with no
# side effects. `just opencode-db-backup` passes nothing, so strict
# parsing changes no valid invocation.
if [ $# -gt 0 ]; then
  case "$1" in
    -h | --help)
      if [ $# -gt 1 ]; then
        echo "opencode-db-backup: unexpected argument: $2" >&2
        usage >&2
        exit 2
      fi
      usage
      exit 0
      ;;
    *)
      echo "opencode-db-backup: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
fi

db="${OPENCODE_DB_PATH:-$HOME/.local/share/opencode/opencode.db}"
sqlite3_bin="${OPENCODE_DB_SQLITE3:-/usr/bin/sqlite3}"
clone_cp="${OPENCODE_DB_CLONE_CP:-/bin/cp -c}"
root="$(dirname "$db")/backup"

[ -f "$db" ] || die "no database at $db"
mkdir -p "$root"

# Unique staging per invocation (#2065): a second-resolution timestamp
# name is shared by every run started in the same second, so one run's
# EXIT trap could delete another run's in-progress staging. mktemp -d
# gives each run its own staging dir; the trap below only ever names
# this run's.
staging="$(mktemp -d "$root/.partial.XXXXXX")"
dest=""
claimed=0
published=0
lock_pid=""
cleanup() {
  if [ -n "$lock_pid" ]; then kill "$lock_pid" 2>/dev/null || true; fi
  if [ "$published" -ne 1 ]; then
    rm -rf "$staging"
    # A claimed-but-unpublished dest is this run's own directory (the
    # mkdir claim below is atomic); no other run can hold the name.
    if [ "$claimed" -eq 1 ]; then rm -rf "$dest"; fi
  fi
}
trap cleanup EXIT

# BEGIN IMMEDIATE takes SQLite's write lock: no commit lands and the
# WAL cannot be reset while it is held. A checkpoint can still copy
# WAL frames into the main file between the two clones, which is
# harmless: the WAL clone still holds every frame and replays them on
# open. cp -c is clonefile(2): atomic, and no extra disk until the
# files diverge. The expected counts are written by the locked
# session itself, so they describe exactly the database the clones
# are taken from.
#
# No filesystem path is ever interpolated into sqlite input (#2491):
# the locked session is driven over a FIFO and its counts are read
# back from its stdout, the clones run as ordinary shell commands
# with the paths as separate argv entries, and the staged copy is
# re-read with sqlite3's -readonly flag instead of a file: URI. A
# database path containing a double quote or shell metacharacters
# therefore cannot break out into a dot-command or a .shell line,
# because no such line carries a path.
# Drive the locked session over a FIFO (#2491): the SQL text below is
# constant, so a hostile path cannot inject into it. The session's
# stdout is the counts file; the trailing marker line proves both
# selects executed, and the session is then blocked reading the FIFO
# with the write lock still held while the clones are taken.
counts="$staging/.counts"
lock_fifo="$staging/.lock-fifo"
mkfifo "$lock_fifo" \
  || die "cannot create the locked session FIFO at $lock_fifo; backup not published"
"$sqlite3_bin" "$db" <"$lock_fifo" >"$counts" &
lock_pid=$!
# Open the FIFO read-write, not write-only (#2496): a write-only open
# blocks until a reader appears, and the only reader is the session
# above — if sqlite3 exits before opening it (a binary that fails to
# exec, a crash on startup), the script would hang in this open
# forever, before the liveness check in the counts loop or the cleanup
# trap could fire. A read-write open never blocks, so a session that
# never starts is caught promptly by that liveness check instead; and
# closing fd 9 still delivers EOF to the session, because this shell
# is the only writer.
exec 9<>"$lock_fifo"
# .bail on (#2749): without it a SQL error in this session (BEGIN
# IMMEDIATE failing after the busy timeout, a count select failing on
# schema drift) does not stop sqlite3 — the remaining statements run,
# counts-done is still printed, and the clones are taken and compared
# against partial counts with no lock held. With bail, the first
# error ends the session and the liveness check below fails the run
# unpublished.
printf '%s\n' \
  ".bail on" \
  ".timeout 120000" \
  "BEGIN IMMEDIATE;" \
  "select 'sessions', count(*) from session;" \
  "select 'migrations', count(*), max(id) from migration;" \
  "select 'counts-done';" >&9
lock_waited=0
while ! grep -qx 'counts-done' "$counts" 2>/dev/null; do
  kill -0 "$lock_pid" 2>/dev/null \
    || die "locked session exited before recording the live counts; backup not published"
  [ "$lock_waited" -lt 1800 ] \
    || die "timed out waiting for the locked session to record the live counts; backup not published"
  lock_waited=$((lock_waited + 1))
  sleep 0.1
done

# The clones are ordinary shell commands now, not sqlite .shell lines:
# the clone command is word-split on purpose (see the header), and
# each path travels as its own argv entry, safe for any valid name.
# shellcheck disable=SC2206
clone_cmd=($clone_cp)
"${clone_cmd[@]}" "$db" "$staging/opencode.db" && touch "$staging/.db-cloned" || true
if [ -f "$db-wal" ]; then
  "${clone_cmd[@]}" "$db-wal" "$staging/opencode.db-wal" && touch "$staging/.wal-cloned" || true
else
  touch "$staging/.wal-absent"
fi

printf '%s\n' "ROLLBACK;" ".quit" >&9
exec 9>&-
if ! wait "$lock_pid"; then
  lock_pid=""
  die "locked session failed; backup not published"
fi
lock_pid=""

[ -f "$staging/.db-cloned" ] || die "clone of opencode.db failed; backup not published"
if [ -f "$staging/.wal-cloned" ] && [ -f "$staging/.wal-absent" ]; then
  die "clone sentinels inconsistent; backup not published"
fi
if [ ! -f "$staging/.wal-cloned" ] && [ ! -f "$staging/.wal-absent" ]; then
  die "clone of opencode.db-wal failed; backup not published"
fi

actual="$("$sqlite3_bin" -readonly "$staging/opencode.db" \
  "select 'sessions', count(*) from session;" \
  "select 'migrations', count(*), max(id) from migration;")"
expected="$(grep -vx 'counts-done' "$counts")"
[ "$actual" = "$expected" ] \
  || die "backup content differs from the live database (expected [$expected], got [$actual]); backup not published"

rm -f "$staging/.counts" "$staging/.lock-fifo" "$staging/.db-cloned" "$staging/.wal-cloned" "$staging/.wal-absent"
chmod 600 "$staging"/opencode.db*
# Final re-read of the staged copy (#2032): this runs BEFORE the mv,
# published=1, and the success line, so if it fails the run exits
# non-zero with nothing published and no success line printed —
# exit status and output cannot disagree, and the header invariant
# (a failed run leaves no timestamp-named directory) holds.
"$sqlite3_bin" -readonly "$staging/opencode.db" \
  "select 'sessions', count(*) from session;" \
  "select 'migrations', count(*), max(id) from migration;"

# Publish: claim the destination name atomically with mkdir. If this
# second's name is already taken (a backup published by a concurrent
# or just-finished run), wait for the clock to tick and retry with
# the new timestamp instead of dying (#2065). The name stays a plain
# timestamp so opencode-db-backup-prune.sh keeps counting it.
attempts=0
while :; do
  ts="$(date +%Y%m%dT%H%M%S)"
  dest="$root/$ts"
  if mkdir "$dest" 2>/dev/null; then
    claimed=1
    break
  fi
  attempts=$((attempts + 1))
  [ "$attempts" -lt 50 ] || die "could not claim a free backup timestamp after $attempts attempts"
  sleep 0.2
done
mv "$staging"/opencode.db* "$dest"/
rmdir "$staging"
published=1
echo "backup: $dest"
