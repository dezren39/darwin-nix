#!/usr/bin/env bash
# Tests for the rebuild.sh / backup-zed.sh argument guards (#1190):
#   PR #1169 added the same no-argument guard to three scripts
#   (#1167), but full-clean.test.sh (removed 2026-12-08) pinned only the bash script. The
#   two zsh scripts' copies of the guard had no test at all, so a
#   future edit (or a zsh parsing quirk) could silently restore the
#   #1167 behaviour: --help / a typo'd flag runs the rebuild or the
#   backup and exits 0.
# This drives the REAL rebuild.sh and backup-zed.sh under zsh (their
# interpreter) in scratch dirs:
#   * rebuild.sh: git / nix are logging PATH stubs and
#     ./simple-rebuild.sh is a logging step stub beside the script.
#   * backup-zed.sh: the backup writes only inside the scratch work
#     dir from a fixture HOME, so its side effects are directly
#     observable (a copied settings.json / index.json / installed.txt
#     appears only when the script actually runs).
# It pins, for each script:
#   * --help and -h -> usage on stdout, exit 0, no side effects;
#   * any other argument -> exit 2, the argument named on stderr,
#     usage on stderr, no side effects;
#   * no argument -> the stubbed/fixture sequence runs and exits 0
#     (the control: the empty-log legs above pass only because the
#     guard stops the script, not because it cannot run).
# Stubs use #!/bin/sh: the nix build sandbox has no /usr/bin/env.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared environment harness (design #1473, #2418 batch 6).
# shellcheck source=lib/test-harness.sh
. "$SELF_DIR/lib/test-harness.sh"
harness_init
TMP_ROOT="$HARNESS_ROOT"
trap 'rm -rf "$TMP_ROOT"' EXIT


failures=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}
check() { # check <description> <command...>
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    echo "ok: $desc"
  else
    fail "$desc"
  fi
}

BIN="$TMP_ROOT/bin"
HOME_DIR="$TMP_ROOT/home"
LOG="$TMP_ROOT/steps.log"
REAL_CP="$(command -v cp)"
REAL_MV="$(command -v mv)"
REAL_RM="$(command -v rm)"
export REAL_CP REAL_MV REAL_RM
mkdir -p "$BIN" "$HOME_DIR"
: > "$LOG"

# PATH stubs for rebuild.sh: log every call, exit 0.
for cmd in git nix; do
  cat > "$BIN/$cmd" <<EOF
#!/bin/sh
echo "$cmd \$*" >> "$LOG"
exit 0
EOF
  chmod +x "$BIN/$cmd"
done
# rebuild.sh rewrites its path with HOME/.nix-profile/bin first, so
# the stubs must live there too or the system git/nix earlier in that
# list would win over $BIN in a non-sandbox run.
mkdir -p "$HOME_DIR/.nix-profile/bin"
cp "$BIN/git" "$BIN/nix" "$HOME_DIR/.nix-profile/bin/"
# Failure-injection wrappers for backup-zed.sh. Delegate all non-injected
# operations to the real commands so each regression exercises the script's
# ordinary filesystem behavior.
cat > "$HOME_DIR/.nix-profile/bin/cp" <<'EOF'
#!/bin/sh
if [ "${FAIL_BACKUP_CP:-0}" = 1 ] && [ "$2" = "./.zed/settings.json" ]; then
  case "$3" in ./.zed/.settings.json.bak.*) exit 1 ;; esac
fi
if [ "${FAIL_RESTORE_CP:-0}" = 1 ]; then
  case "$2:$3" in ./.zed/.settings.json.bak.*:./.zed/settings.json) exit 1 ;; esac
fi
if [ "${FAIL_RESTORE_INDEX_CP:-0}" = 1 ]; then
  case "$2:$3" in ./.zed/.index.json.bak.*:./.zed/index.json) exit 1 ;; esac
fi
exec "$REAL_CP" "$@"
EOF
cat > "$HOME_DIR/.nix-profile/bin/mv" <<'EOF'
#!/bin/sh
if [ -n "${RECLAIM_GATE:-}" ] && [ "${BACKUP_GENERATION:-}" = B ] && [ "$1" = "./.zed/.backup-zed.lock" ]; then
  : > "$RECLAIM_GATE/b-paused"
  while [ ! -e "$RECLAIM_GATE/release-b" ]; do sleep 0.02; done
fi
if [ -n "${CONCURRENCY_GATE:-}" ] && [ "${BACKUP_GENERATION:-}" = A ] && [ "$3" = "./.zed/settings.json" ]; then
  : > "$CONCURRENCY_GATE/a-paused"
  while [ ! -e "$CONCURRENCY_GATE/release" ]; do sleep 0.02; done
fi
if [ "${FAIL_PUBLISH_MV:-0}" = 1 ] && [ "$3" = "./.zed/index.json" ]; then
  exit 1
fi
if [ "${FAIL_PUBLISH_INSTALLED_MV:-0}" = 1 ] && [ "$3" = "./.zed/installed.txt" ]; then
  exit 1
fi
exec "$REAL_MV" "$@"
EOF
cat > "$HOME_DIR/.nix-profile/bin/rm" <<'EOF'
#!/bin/sh
if [ "${FAIL_ROLLBACK_RM:-0}" = 1 ]; then
  for arg in "$@"; do
    case "$arg" in
      ./.zed/settings.json|./.zed/index.json) exit 1 ;;
    esac
  done
fi
exec "$REAL_RM" "$@"
EOF
chmod +x "$HOME_DIR/.nix-profile/bin/cp" "$HOME_DIR/.nix-profile/bin/mv" \
  "$HOME_DIR/.nix-profile/bin/rm"

# rebuild.sh now delegates to the Python controller. Its help, strict argument
# validation, update ordering and zero-side-effect dry run are covered by
# scripts/darwin_switch.test.py; retain all independent Zed backup tests here.

# --- backup-zed.sh fixture ----------------------------------------------------
BACKUP_WORK="$TMP_ROOT/backup"
mkdir -p "$BACKUP_WORK/.zed"
cp "$SELF_DIR/backup-zed.sh" "$BACKUP_WORK/backup-zed.sh"
mkdir -p "$HOME_DIR/.config/zed" \
  "$HOME_DIR/Library/Application Support/Zed/extensions/installed/ext-a" \
  "$HOME_DIR/Library/Application Support/Zed/extensions/installed/ext-b"
echo '{"fixture": "settings"}' > "$HOME_DIR/.config/zed/settings.json"
echo '{"fixture": "index"}' \
  > "$HOME_DIR/Library/Application Support/Zed/extensions/index.json"

RC=0
run_script() { # run_script <workdir> <script> [args...] — sets RC; out/err in $TMP_ROOT
  local work="$1" script="$2"; shift 2
  HOME="$HOME_DIR" PATH="$BIN:$PATH" \
    zsh "$work/$script" "$@" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
  RC=$?
}
expect_rc() { # expect_rc <desc> <want>
  if [ "$RC" -eq "$2" ]; then
    echo "ok: $1 (exit $2)"
  else
    fail "$1 — expected exit $2, got $RC; stderr: $(cat "$TMP_ROOT/err")"
  fi
}
expect_no_steps() { # expect_no_steps <desc>
  if [ ! -s "$LOG" ]; then
    echo "ok: $1 made no step calls"
  else
    fail "$1 made step calls — log: $(cat "$LOG")"
  fi
}

# --- backup-zed.sh: --help / -h ------------------------------------------------
for arg in --help -h; do
  run_script "$BACKUP_WORK" backup-zed.sh "$arg"
  expect_rc "backup-zed.sh $arg exits 0" 0
  check "backup-zed.sh $arg prints usage on stdout" \
    grep -q "Usage: backup-zed.sh" "$TMP_ROOT/out"
  check "backup-zed.sh $arg copies no settings" \
    test ! -e "$BACKUP_WORK/.zed/settings.json"
done

# --- backup-zed.sh: unknown argument -------------------------------------------
run_script "$BACKUP_WORK" backup-zed.sh --bogus
expect_rc "backup-zed.sh --bogus exits 2" 2
check "backup-zed.sh --bogus is named on stderr" \
  grep -q -- "--bogus" "$TMP_ROOT/err"
check "backup-zed.sh --bogus prints usage on stderr" \
  grep -q "Usage: backup-zed.sh" "$TMP_ROOT/err"
check "backup-zed.sh --bogus copies no settings" \
  test ! -e "$BACKUP_WORK/.zed/settings.json"

# --- backup-zed.sh: no-argument control -----------------------------------------
run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh no argument exits 0" 0
check "backup-zed.sh no argument copies settings" \
  grep -q '"fixture": "settings"' "$BACKUP_WORK/.zed/settings.json"
check "backup-zed.sh no argument copies the extensions index" \
  grep -q '"fixture": "index"' "$BACKUP_WORK/.zed/index.json"
check "backup-zed.sh no argument lists installed extensions sorted" \
  grep -qx "ext-a" "$BACKUP_WORK/.zed/installed.txt"
check "backup-zed.sh no argument lists ext-b" \
  grep -qx "ext-b" "$BACKUP_WORK/.zed/installed.txt"


# --- backup-zed.sh: snapshot coherence on failure (#1787) ----------------------
# Seed a prior snapshot, then break one stage at a time: every failure
# must preserve all three prior outputs and exit nonzero, and the
# success path must publish all three new outputs with no temp files
# left behind.
ZED_OUT="$BACKUP_WORK/.zed"
ZED_SETTINGS_SRC="$HOME_DIR/.config/zed/settings.json"
ZED_INDEX_SRC="$HOME_DIR/Library/Application Support/Zed/extensions/index.json"
ZED_INSTALLED_SRC="$HOME_DIR/Library/Application Support/Zed/extensions/installed"

seed_prior_snapshot() {
  echo 'OLD settings' > "$ZED_OUT/settings.json"
  echo 'OLD index' > "$ZED_OUT/index.json"
  echo 'old-ext' > "$ZED_OUT/installed.txt"
}
check_prior_snapshot() { # check_prior_snapshot <desc-prefix>
  check "$1: settings preserved" grep -qx 'OLD settings' "$ZED_OUT/settings.json"
  check "$1: index preserved" grep -qx 'OLD index' "$ZED_OUT/index.json"
  check "$1: installed list preserved" grep -qx 'old-ext' "$ZED_OUT/installed.txt"
}
check_no_zed_leftovers() { # check_no_zed_leftovers <desc>
  check "$1" test "$(ls -A "$ZED_OUT" | LC_ALL=C sort | tr '\n' ' ')" = "index.json installed.txt settings.json "
}

# A failed backup copy must stop before publishing, leaving the pre-existing
# output (and the rest of the snapshot) untouched.
seed_prior_snapshot
FAIL_BACKUP_CP=1 run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh failed backup cp exits nonzero" 1
check "backup-zed.sh failed backup cp names the prior output" \
  grep -q "cannot back up prior output: ./.zed/settings.json" "$TMP_ROOT/err"
check_prior_snapshot "backup-zed.sh failed backup cp"
check_no_zed_leftovers "backup-zed.sh failed backup cp leaves no temp files"

# A failed publish rename restores every already-published output.
seed_prior_snapshot
FAIL_PUBLISH_MV=1 run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh failed publish mv exits nonzero" 1
check "backup-zed.sh failed publish mv reports successful rollback" \
  grep -q "prior snapshot restored" "$TMP_ROOT/err"
check_prior_snapshot "backup-zed.sh failed publish mv"
check_no_zed_leftovers "backup-zed.sh failed publish mv leaves no temp files"

# If restoration itself fails, the script must identify the inconsistent file
# and must not claim that the prior snapshot was restored.
seed_prior_snapshot
FAIL_PUBLISH_MV=1 FAIL_RESTORE_CP=1 run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh failed restore cp exits nonzero" 1
check "backup-zed.sh failed restore cp names inconsistent settings output" \
  grep -q "inconsistent output: could not restore ./.zed/settings.json" "$TMP_ROOT/err"
check "backup-zed.sh failed restore cp does not claim prior snapshot restored" \
  test "$(grep -c "prior snapshot restored" "$TMP_ROOT/err" || true)" -eq 0
check "backup-zed.sh failed restore cp preserves unaffected outputs" \
  grep -qx 'OLD index' "$ZED_OUT/index.json"
check_no_zed_leftovers "backup-zed.sh failed restore cp leaves no temp files"

# First publish (no prior snapshot) plus a publish failure: rollback must
# REMOVE the already-published outputs, not restore them (#2191). If the
# removal itself fails, the script must name the file it could not remove
# and report that the prior snapshot was not fully restored.
rm -f "$ZED_OUT/settings.json" "$ZED_OUT/index.json" "$ZED_OUT/installed.txt"
FAIL_PUBLISH_MV=1 FAIL_ROLLBACK_RM=1 run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh first-publish failed rollback rm exits nonzero" 1
check "backup-zed.sh first-publish failed rollback rm names the new settings output" \
  grep -q "could not remove new ./.zed/settings.json" "$TMP_ROOT/err"
check "backup-zed.sh first-publish failed rollback rm reports not fully restored" \
  grep -q "was not fully restored" "$TMP_ROOT/err"
check "backup-zed.sh first-publish failed rollback rm leaves the new settings in place" \
  grep -q '"fixture": "settings"' "$ZED_OUT/settings.json"
check "backup-zed.sh first-publish failed rollback rm publishes no index" \
  test ! -e "$ZED_OUT/index.json"
check "backup-zed.sh first-publish failed rollback rm publishes no installed list" \
  test ! -e "$ZED_OUT/installed.txt"

# Same first-publish rollback one publish step later: settings and index
# both published, the installed rename fails, and both removals fail —
# the index rm branch is named as well.
rm -f "$ZED_OUT/settings.json" "$ZED_OUT/index.json" "$ZED_OUT/installed.txt"
FAIL_PUBLISH_INSTALLED_MV=1 FAIL_ROLLBACK_RM=1 run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh first-publish late failure exits nonzero" 1
check "backup-zed.sh first-publish late failure names the new settings output" \
  grep -q "could not remove new ./.zed/settings.json" "$TMP_ROOT/err"
check "backup-zed.sh first-publish late failure names the new index output" \
  grep -q "could not remove new ./.zed/index.json" "$TMP_ROOT/err"
check "backup-zed.sh first-publish late failure reports not fully restored" \
  grep -q "was not fully restored" "$TMP_ROOT/err"
check "backup-zed.sh first-publish late failure leaves the new index in place" \
  grep -q '"fixture": "index"' "$ZED_OUT/index.json"
check "backup-zed.sh first-publish late failure publishes no installed list" \
  test ! -e "$ZED_OUT/installed.txt"

# A failed restore of the index (the last publish step fails after the
# index was already replaced) must name the index output, while the
# settings restore still succeeds (#2191).
seed_prior_snapshot
FAIL_PUBLISH_INSTALLED_MV=1 FAIL_RESTORE_INDEX_CP=1 run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh failed index restore cp exits nonzero" 1
check "backup-zed.sh failed index restore cp names the index output" \
  grep -q "could not restore ./.zed/index.json" "$TMP_ROOT/err"
check "backup-zed.sh failed index restore cp reports not fully restored" \
  grep -q "was not fully restored" "$TMP_ROOT/err"
check "backup-zed.sh failed index restore cp still restores settings" \
  grep -qx 'OLD settings' "$ZED_OUT/settings.json"
check "backup-zed.sh failed index restore cp leaves the new index in place" \
  grep -q '"fixture": "index"' "$ZED_OUT/index.json"
check "backup-zed.sh failed index restore cp preserves the installed list" \
  grep -qx 'old-ext' "$ZED_OUT/installed.txt"

# Missing source index: settings source is NEW, the index copy fails.
seed_prior_snapshot
echo 'NEW settings' > "$ZED_SETTINGS_SRC"
mv "$ZED_INDEX_SRC" "$ZED_INDEX_SRC.away"
run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh missing index exits nonzero" 1
check "backup-zed.sh missing index names the index source on stderr" \
  grep -q "extensions index source" "$TMP_ROOT/err"
check_prior_snapshot "backup-zed.sh missing index"
check_no_zed_leftovers "backup-zed.sh missing index leaves no temp files"
mv "$ZED_INDEX_SRC.away" "$ZED_INDEX_SRC"
echo 'NEW index' > "$ZED_INDEX_SRC"

# Failed enumeration: the installed-extensions dir is gone, find fails.
mv "$ZED_INSTALLED_SRC" "$ZED_INSTALLED_SRC.away"
run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh failed enumeration exits nonzero" 1
check "backup-zed.sh failed enumeration names the enumeration on stderr" \
  grep -q "cannot enumerate installed extensions" "$TMP_ROOT/err"
check_prior_snapshot "backup-zed.sh failed enumeration"
check_no_zed_leftovers "backup-zed.sh failed enumeration leaves no temp files"

# Installed source replaced by a regular file (#2762): find on a file
# with -mindepth 1 exits 0 printing nothing, so this used to publish
# an empty installed.txt as a successful snapshot. It must fail like
# the missing-directory case, preserving the prior snapshot.
echo "not a directory" > "$ZED_INSTALLED_SRC"
run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh installed source a regular file exits nonzero" 1
check "backup-zed.sh installed source a regular file names the enumeration on stderr" \
  grep -q "cannot enumerate installed extensions" "$TMP_ROOT/err"
check_prior_snapshot "backup-zed.sh installed source a regular file"
check_no_zed_leftovers "backup-zed.sh installed source a regular file leaves no temp files"
rm "$ZED_INSTALLED_SRC"
mv "$ZED_INSTALLED_SRC.away" "$ZED_INSTALLED_SRC"

# Success: all three outputs publish the new backup, temps cleaned up.
run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh success exits 0" 0
check "backup-zed.sh success publishes new settings" \
  grep -qx 'NEW settings' "$ZED_OUT/settings.json"
check "backup-zed.sh success publishes new index" \
  grep -qx 'NEW index' "$ZED_OUT/index.json"
check "backup-zed.sh success publishes new installed list" \
  grep -qx "ext-a" "$ZED_OUT/installed.txt"
check "backup-zed.sh success installed list has ext-b" \
  grep -qx "ext-b" "$ZED_OUT/installed.txt"
check_no_zed_leftovers "backup-zed.sh success leaves no temp files"

# --- backup-zed.sh: stale lock reclaim (#2313) --------------------------------
# PR #2242's mkdir lock could only reclaim a lock whose pid file held a
# dead numeric pid. An owner killed between mkdir and writing its pid
# left a lock with a missing pid file (later runs hung forever, silently)
# or an empty pid file (later runs died at the read under `set -e`).
# Each stale shape below must be reclaimed so the run proceeds, and the
# wait must name the lock on stderr.
LOCK_DIR="$BACKUP_WORK/.zed/.backup-zed.lock"

rm -rf "$LOCK_DIR"; mkdir -p "$LOCK_DIR"
run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh stale lock with no pid file is reclaimed and exits 0" 0
check "backup-zed.sh stale lock with no pid file names the lock on stderr" \
  grep -q "waiting for lock ./.zed/.backup-zed.lock" "$TMP_ROOT/err"
check "backup-zed.sh stale lock with no pid file still publishes settings" \
  grep -qx 'NEW settings' "$ZED_OUT/settings.json"
check "backup-zed.sh stale lock with no pid file leaves no lock behind" \
  test ! -e "$LOCK_DIR"

rm -rf "$LOCK_DIR"; mkdir -p "$LOCK_DIR"; : > "$LOCK_DIR/pid"
run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh stale lock with empty pid file is reclaimed and exits 0" 0
check "backup-zed.sh stale lock with empty pid file names the lock on stderr" \
  grep -q "waiting for lock ./.zed/.backup-zed.lock" "$TMP_ROOT/err"
check "backup-zed.sh stale lock with empty pid file still publishes settings" \
  grep -qx 'NEW settings' "$ZED_OUT/settings.json"
check "backup-zed.sh stale lock with empty pid file leaves no lock behind" \
  test ! -e "$LOCK_DIR"

rm -rf "$LOCK_DIR"; mkdir -p "$LOCK_DIR"; echo 999999 > "$LOCK_DIR/pid"
run_script "$BACKUP_WORK" backup-zed.sh
expect_rc "backup-zed.sh stale lock with dead pid is reclaimed and exits 0" 0
check "backup-zed.sh stale lock with dead pid still publishes settings" \
  grep -qx 'NEW settings' "$ZED_OUT/settings.json"
check "backup-zed.sh stale lock with dead pid leaves no lock behind" \
  test ! -e "$LOCK_DIR"

# --- backup-zed.sh: two reclaimers racing one stale lock (#2511) -------------
# B verifies the stale lock and pauses inside its reclaim rename; A
# then reclaims the same stale lock, acquires the path and pauses at
# its publish rename holding a LIVE lock. Releasing B makes its rename
# land on A's lock instead of the stale one. Oracle: B must put A's
# lock back (the lock still stands, with A's pid, while A is paused),
# wait for A, and only then run: both exit 0 and the final snapshot is
# B's generation, whole. Run for both stale shapes: dead pid (fast
# path) and pid-less (grace-period path).
RACE_HOME_A="$TMP_ROOT/race-home-a"
RACE_HOME_B="$TMP_ROOT/race-home-b"
for race_home in "$RACE_HOME_A" "$RACE_HOME_B"; do
  mkdir -p "$race_home/.config/zed" \
    "$race_home/Library/Application Support/Zed/extensions/installed" \
    "$race_home/.nix-profile/bin"
  cp "$HOME_DIR/.nix-profile/bin/mv" "$race_home/.nix-profile/bin/mv"
done
mkdir -p "$RACE_HOME_A/Library/Application Support/Zed/extensions/installed/a-ext" \
  "$RACE_HOME_B/Library/Application Support/Zed/extensions/installed/b-ext"
echo 'race A settings' > "$RACE_HOME_A/.config/zed/settings.json"
echo 'race A index' > "$RACE_HOME_A/Library/Application Support/Zed/extensions/index.json"
echo 'race B settings' > "$RACE_HOME_B/.config/zed/settings.json"
echo 'race B index' > "$RACE_HOME_B/Library/Application Support/Zed/extensions/index.json"

run_reclaim_race() { # run_reclaim_race <shape: deadpid|pidless>
  local shape="$1"
  local gate="$TMP_ROOT/reclaim-gate-$shape"
  local pubgate="$TMP_ROOT/reclaim-pub-$shape"
  mkdir -p "$gate" "$pubgate"
  rm -rf "$LOCK_DIR"
  mkdir -p "$LOCK_DIR"
  if [ "$shape" = deadpid ]; then echo 999999 > "$LOCK_DIR/pid"; fi
  RECLAIM_GATE="$gate" BACKUP_GENERATION=B HOME="$RACE_HOME_B" PATH="$BIN:$PATH" \
    zsh "$BACKUP_WORK/backup-zed.sh" > "$TMP_ROOT/race-b-$shape.out" 2>&1 &
  local pid_b=$!
  local i
  for i in $(seq 1 600); do [ -e "$gate/b-paused" ] && break; sleep 0.02; done
  if [ ! -e "$gate/b-paused" ]; then
    fail "reclaim race ($shape): B reached the controlled reclaim pause"
    : > "$gate/release-b"; : > "$pubgate/release"
    wait "$pid_b" 2>/dev/null || true
    return
  fi
  RECLAIM_GATE="$gate" CONCURRENCY_GATE="$pubgate" BACKUP_GENERATION=A \
    HOME="$RACE_HOME_A" PATH="$BIN:$PATH" \
    zsh "$BACKUP_WORK/backup-zed.sh" > "$TMP_ROOT/race-a-$shape.out" 2>&1 &
  local pid_a=$!
  for i in $(seq 1 600); do [ -e "$pubgate/a-paused" ] && break; sleep 0.02; done
  if [ ! -e "$pubgate/a-paused" ]; then
    fail "reclaim race ($shape): A reclaimed, acquired and reached the publish pause"
    : > "$gate/release-b"; : > "$pubgate/release"
    wait "$pid_a" 2>/dev/null || true; wait "$pid_b" 2>/dev/null || true
    return
  fi
  : > "$gate/release-b"
  sleep 1
  check "reclaim race ($shape): A's lock still stands after B's rename" \
    test -d "$LOCK_DIR"
  check "reclaim race ($shape): the standing lock is A's" \
    test "$(cat "$LOCK_DIR/pid" 2>/dev/null)" = "$pid_a"
  : > "$pubgate/release"
  wait "$pid_a" || fail "reclaim race ($shape): A exits successfully"
  wait "$pid_b" || fail "reclaim race ($shape): B exits successfully"
  check "reclaim race ($shape): final settings belong to B" \
    grep -qx 'race B settings' "$ZED_OUT/settings.json"
  check "reclaim race ($shape): final index belongs to B" \
    grep -qx 'race B index' "$ZED_OUT/index.json"
  check "reclaim race ($shape): final installed list belongs to B" \
    grep -qx 'b-ext' "$ZED_OUT/installed.txt"
  check_no_zed_leftovers "reclaim race ($shape): no lock or stale dirs left behind"
}
run_reclaim_race deadpid
run_reclaim_race pidless

# Deterministic concurrent publish: A pauses at its first rename, B starts,
# then A resumes. Without a whole-run lock B publishes between A's renames,
# producing a mixed snapshot. Oracle: all three final outputs match one source
# generation (the later serialized run, B).
HOME_A="$TMP_ROOT/home-a"
HOME_B="$TMP_ROOT/home-b"
GATE="$TMP_ROOT/concurrency-gate"
mkdir -p "$GATE" "$HOME_A/.config/zed" "$HOME_A/Library/Application Support/Zed/extensions/installed/a-ext" \
  "$HOME_B/.config/zed" "$HOME_B/Library/Application Support/Zed/extensions/installed/b-ext" \
  "$HOME_A/.nix-profile/bin" "$HOME_B/.nix-profile/bin"
cp "$HOME_DIR/.nix-profile/bin/mv" "$HOME_A/.nix-profile/bin/mv"
cp "$HOME_DIR/.nix-profile/bin/mv" "$HOME_B/.nix-profile/bin/mv"
echo 'A settings' > "$HOME_A/.config/zed/settings.json"
echo 'A index' > "$HOME_A/Library/Application Support/Zed/extensions/index.json"
echo 'B settings' > "$HOME_B/.config/zed/settings.json"
echo 'B index' > "$HOME_B/Library/Application Support/Zed/extensions/index.json"
CONCURRENCY_GATE="$GATE" BACKUP_GENERATION=A HOME="$HOME_A" PATH="$BIN:$PATH" \
  zsh "$BACKUP_WORK/backup-zed.sh" > "$TMP_ROOT/concurrent-a.out" 2>&1 &
PID_A=$!
for _ in $(seq 1 200); do [ -e "$GATE/a-paused" ] && break; sleep 0.02; done
if [ ! -e "$GATE/a-paused" ]; then
  fail "concurrent run A reached the controlled publish pause"
  kill "$PID_A" 2>/dev/null || true
else
  HOME="$HOME_B" PATH="$BIN:$PATH" zsh "$BACKUP_WORK/backup-zed.sh" > "$TMP_ROOT/concurrent-b.out" 2>&1 &
  PID_B=$!
  sleep 0.1
  : > "$GATE/release"
  wait "$PID_A" || fail "concurrent run A exits successfully"
  wait "$PID_B" || fail "concurrent run B exits successfully"
  check "concurrent snapshot settings belong to B" grep -qx 'B settings' "$ZED_OUT/settings.json"
  check "concurrent snapshot index belongs to B" grep -qx 'B index' "$ZED_OUT/index.json"
  check "concurrent snapshot installed list belongs to B" grep -qx 'b-ext' "$ZED_OUT/installed.txt"
  check_no_zed_leftovers "concurrent runs leave no lock or temporary files"
fi

# --- backup-zed.sh: missing / non-directory .zed (#2715) ---------------------
# The lock mkdir can never succeed when .zed is absent or a regular
# file, and the wait loop is unbounded, so both shapes used to hang
# forever. Missing .zed is created and the backup proceeds; a regular
# file at .zed exits 1 promptly, naming the path.
MISSING_WORK="$TMP_ROOT/backup-missing-zed"
mkdir -p "$MISSING_WORK"
cp "$SELF_DIR/backup-zed.sh" "$MISSING_WORK/backup-zed.sh"
run_script "$MISSING_WORK" backup-zed.sh
expect_rc "backup-zed.sh with missing .zed exits 0" 0
check "backup-zed.sh with missing .zed creates it and copies settings" \
  cmp -s "$HOME_DIR/.config/zed/settings.json" "$MISSING_WORK/.zed/settings.json"
check "backup-zed.sh with missing .zed lists installed extensions" \
  grep -qx "ext-a" "$MISSING_WORK/.zed/installed.txt"

FILE_WORK="$TMP_ROOT/backup-file-zed"
mkdir -p "$FILE_WORK"
cp "$SELF_DIR/backup-zed.sh" "$FILE_WORK/backup-zed.sh"
echo "not a directory" > "$FILE_WORK/.zed"
run_script "$FILE_WORK" backup-zed.sh
expect_rc "backup-zed.sh with .zed a regular file exits 1" 1
check "backup-zed.sh with .zed a regular file names the problem" \
  grep -q ".zed exists but is not a directory" "$TMP_ROOT/err"
check "backup-zed.sh with .zed a regular file leaves it untouched" \
  grep -qx "not a directory" "$FILE_WORK/.zed"

# Symlinked .zed (#2743): refused by name, target untouched, link
# intact -- the snapshot must not be written through the link.
LINK_WORK="$TMP_ROOT/backup-link-zed"
LINK_TARGET="$TMP_ROOT/backup-link-target"
mkdir -p "$LINK_WORK" "$LINK_TARGET"
cp "$SELF_DIR/backup-zed.sh" "$LINK_WORK/backup-zed.sh"
echo "keep me" > "$LINK_TARGET/keep-me"
ln -s "$LINK_TARGET" "$LINK_WORK/.zed"
run_script "$LINK_WORK" backup-zed.sh
expect_rc "backup-zed.sh with symlinked .zed exits 1" 1
check "backup-zed.sh with symlinked .zed names the problem" \
  grep -q ".zed is a symlink" "$TMP_ROOT/err"
check "backup-zed.sh with symlinked .zed writes nothing into the target" \
  test ! -e "$LINK_TARGET/settings.json"
check "backup-zed.sh with symlinked .zed leaves target contents intact" \
  grep -qx "keep me" "$LINK_TARGET/keep-me"
check "backup-zed.sh with symlinked .zed leaves the link intact" \
  test -L "$LINK_WORK/.zed"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "all rebuild/backup-zed tests passed"
harness_summary
