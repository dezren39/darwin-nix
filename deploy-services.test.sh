#!/usr/bin/env bash
# Behaviour test for the option-(c) deploy core (dezren39/darwin-nix#1393).
#
# It drives the REAL pkgs/deploy-services/deploy-service.sh with
# systemctl and curl stubbed into a temp bin dir and a fake HOME, and
# pins the deploy contract from developing-today/code#14187:
#
#   - a bad target fails the deploy before anything is touched;
#   - an unchanged entrypoint is a health-verified no-op (no restart
#     of a healthy service);
#   - a changed entrypoint is repointed atomically, the unit is
#     restarted exactly once, and health is verified;
#   - a new build that never becomes healthy rolls the entrypoint
#     back to the previous target and restarts again;
#   - a second deploy of the same entrypoint while one holds the
#     per-link lock fails closed without touching the link (#2307);
#   - the mcpx health check asks through the config path the unit
#     itself was started with (read back from ExecStart), because
#     the daemon's socket name derives from that path;
#   - every systemctl call carries a deadline (#2268): a stubbed
#     systemctl that never answers must fail the probe / the restart
#     in bounded time, never hang the deploy;
#   - the timeout knobs themselves are validated at startup (#2339):
#     a 0 or non-numeric DEPLOY_SYSTEMCTL_TIMEOUT /
#     DEPLOY_HEALTH_TIMEOUT fails fast naming the variable, because
#     GNU timeout treats 0 as "no deadline";
#   - a mcpx config path containing spaces arrives quoted in
#     ExecStart and must be parsed whole, not truncated at the
#     first space;
#   - the mcpx health probe is bounded (DEPLOY_HEALTH_TIMEOUT), so
#     a wedged daemon fails the attempt instead of hanging the
#     deploy past its rollback budget (#2258);
#   - a DEPLOY_TARGET outside /nix/store is refused unless the
#     caller explicitly opts in (#2352): the deploy apps only ever
#     deploy store targets, and a hand-pointed core once repointed
#     the live openchamber entrypoint into a deleted /tmp fixture
#     (the harness opts in for its own fixtures);
#   - an openchamber deploy refuses to run when the live opencode
#     config carries unresolved merge-conflict markers (#2352,
#     code#16546): the markers silently disable every route model
#     defined after them;
#   - every invocation pins XDG_STATE_HOME / XDG_CONFIG_HOME inside
#     the fake home, and the verdict asserts the real state home's
#     entrypoints are untouched: the script resolves both from the
#     ambient XDG variables before $HOME, so a test run on a machine
#     that sets them repointed the LIVE openchamber/mcpx entrypoints
#     into this test's temp dir (code#20475, recurrence of #16546).
#
# Usage: deploy-services.test.sh <path-to-deploy-service.sh>
set -euo pipefail

script=$1
tmp=$(mktemp -d "${TMPDIR:-/tmp}/deploy-services-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
failures=0

export STUB_DIR="$tmp/stub"
export STUB_LOG="$tmp/calls.log"
mkdir -p "$STUB_DIR" "$tmp/bin" "$tmp/home"
: >"$STUB_LOG"

# The real state home this test must never touch (code#20475): if an
# ambient XDG_STATE_HOME (or, with it unset, the real $HOME) ever
# leaks into the script under test, the deploy writes its fixture
# targets into the LIVE state home. Snapshot the live entrypoints
# now; the verdict section asserts they are unchanged.
real_state_home="${XDG_STATE_HOME:-$HOME/.local/state}"
real_oc_before=$(readlink "$real_state_home/openchamber/start" 2>/dev/null || true)
real_mcpx_before=$(readlink "$real_state_home/mcpx/bin/mcpx" 2>/dev/null || true)

check() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    echo "PASS: $name"
  else
    echo "FAIL: $name" >&2
    failures=$((failures + 1))
  fi
}

# --- stubs ---------------------------------------------------------------
#
# Stub shebangs name bash by the absolute path resolved HERE, not
# /usr/bin/env: the nix build sandbox has no /usr/bin, so an env
# shebang fails to exec at all there (the mcpx-agent-restart.test.sh
# stubs do the same). The deploy script's `command -v` validation
# still finds the stubs — it is the exec that would die.

bash_path=$(command -v bash)

{
  printf '#!%s\n' "$bash_path"
  cat <<'STUB'
echo "systemctl $*" >>"$STUB_LOG"
# A wedged user manager never answers at all (#2268): hang-all makes
# every call sleep past any deadline the deploy sets.
[ -f "$STUB_DIR/hang-all" ] && exec sleep 60
case "$*" in
  *is-active*)
    [ -f "$STUB_DIR/not-active" ] && exit 1
    exit 0
    ;;
  *show*)
    if [ -f "$STUB_DIR/exec-start-spaced" ]; then
      printf '{ path=stub ; argv[]=stub daemon --config "%s" ; }\n' "$STUB_DIR/spaced home/config.json"
    else
      printf '{ path=stub ; argv[]=stub daemon --config %s ; }\n' "$STUB_DIR/rendered.json"
    fi
    exit 0
    ;;
  *restart*)
    n=$(cat "$STUB_DIR/restart-count" 2>/dev/null || echo 0)
    n=$((n + 1))
    echo "$n" >"$STUB_DIR/restart-count"
    if [ "${RESTART_FAILS_AT:-0}" = "$n" ]; then
      echo "stub: restart $n fails" >&2
      exit 1
    fi
    if [ "${RESTART_CLEARS_AT:-0}" = "$n" ]; then
      rm -f "$STUB_DIR/curl-fail"
    fi
    # hang-restart-from holds a restart count: that restart and
    # later ones never answer (the rollback-restart hang, #2268).
    if [ -f "$STUB_DIR/hang-restart-from" ] &&
      [ "$n" -ge "$(cat "$STUB_DIR/hang-restart-from")" ]; then
      exec sleep 60
    fi
    exit 0
    ;;
esac
exit 0
STUB
} >"$tmp/bin/systemctl"

{
  printf '#!%s\n' "$bash_path"
  cat <<'STUB'
echo "curl $*" >>"$STUB_LOG"
[ -f "$STUB_DIR/curl-fail" ] && exit 22
exit 0
STUB
} >"$tmp/bin/curl"
chmod +x "$tmp/bin/systemctl" "$tmp/bin/curl"

# --- fixtures --------------------------------------------------------------

make_target() {
  # make_target <name>: an executable fixture "service build" that
  # logs its invocations and fails while $STUB_DIR/fail-<name> exists.
  # Absolute bash shebang, like the stubs: no /usr/bin/env in the
  # nix build sandbox.
  local dir="$tmp/targets/$1"
  mkdir -p "$dir"
  cat >"$dir/bin" <<EOF
#!$bash_path
echo "target-$1 \$*" >>"\$STUB_LOG"
[ -f "\$STUB_DIR/fail-$1" ] && exit 1
exit 0
EOF
  chmod +x "$dir/bin"
  printf '%s' "$dir/bin"
}

old_target=$(make_target old)
new_target=$(make_target new)

state_home="$tmp/home/.local/state"
oc_link="$state_home/openchamber/start"
mcpx_link="$state_home/mcpx/bin/mcpx"

reset_state() {
  rm -rf "$tmp/home/.local" "$tmp/home/.config"
  rm -f "$STUB_DIR/curl-fail" "$STUB_DIR/not-active" \
    "$STUB_DIR/fail-old" "$STUB_DIR/fail-new" "$STUB_DIR/restart-count" \
    "$STUB_DIR/hang-all" "$STUB_DIR/hang-restart-from" \
    "$STUB_DIR/exec-start-spaced"
  : >"$STUB_LOG"
  export RESTART_CLEARS_AT=0
  export RESTART_FAILS_AT=0
  unset TEST_SYSTEMCTL_TIMEOUT
}

restart_count() {
  grep -c 'systemctl .* restart' "$STUB_LOG" || true
}

run_deploy() {
  # run_deploy <health> <unit> <link-rel> <target>; sets rc, out.
  local health=$1 unit=$2 link_rel=$3 target=$4
  out="$tmp/last-out"
  DEPLOY_NAME="deploy-test" \
    DEPLOY_UNIT="$unit" \
    DEPLOY_LINK_REL="$link_rel" \
    DEPLOY_TARGET="$target" \
    DEPLOY_HEALTH="$health" \
    DEPLOY_HEALTH_TRIES=3 \
    DEPLOY_HEALTH_DELAY=0.1 \
    DEPLOY_ALLOW_NON_STORE_TARGET="${TEST_ALLOW_NON_STORE:-1}" \
    DEPLOY_SYSTEMCTL_TIMEOUT="${TEST_SYSTEMCTL_TIMEOUT:-5}" \
    DEPLOY_HEALTH_TIMEOUT="${TEST_HEALTH_TIMEOUT:-5}" \
    XDG_STATE_HOME="$tmp/home/.local/state" \
    XDG_CONFIG_HOME="$tmp/home/.config" \
    HOME="$tmp/home" \
    PATH="$tmp/bin:$PATH" \
    bash "$script" >"$out" 2>&1 && rc=0 || rc=$?
}

link_is() {
  [ "$(readlink "$1" 2>/dev/null || true)" = "$2" ]
}

no_healthy_line() {
  ! grep -q 'is healthy' "$1"
}

# --- scenario 1: unchanged entrypoint, healthy service = no-op -------------

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$new_target" "$oc_link"
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "unchanged+healthy exits 0" test "$rc" -eq 0
check "unchanged+healthy does not restart" test "$(restart_count)" -eq 0
check "unchanged+healthy still health-checks" grep -q 'curl ' "$STUB_LOG"
check "health-check curl carries a deadline (-m 5)" grep -q 'curl -fsS -m 5 ' "$STUB_LOG"
check "unchanged+healthy says what it did" grep -q 'already points' "$out"

# --- scenario 2: changed entrypoint, healthy new build = one restart -------

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "changed+healthy exits 0" test "$rc" -eq 0
check "changed+healthy repoints the link" link_is "$oc_link" "$new_target"
check "changed+healthy restarts exactly once" test "$(restart_count)" -eq 1

# --- scenario 3: missing target fails before touching anything -------------

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
run_deploy openchamber openchamber.service openchamber/start "$tmp/targets/ghost/bin"
check "missing target exits non-zero" test "$rc" -ne 0
check "missing target leaves the link alone" link_is "$oc_link" "$old_target"
check "missing target does not restart" test "$(restart_count)" -eq 0

# --- scenario 4: new build never healthy = rollback + second restart -------

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
touch "$STUB_DIR/curl-fail"
export RESTART_CLEARS_AT=2
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "unhealthy new build exits non-zero" test "$rc" -ne 0
check "unhealthy new build rolls the link back" link_is "$oc_link" "$old_target"
check "rollback restarts a second time" test "$(restart_count)" -eq 2
check "rollback is reported" grep -q 'rolled back' "$out"
check "health wait announces itself" grep -q 'waiting for openchamber.service to become healthy' "$out"

# --- scenario 5: clean state (no link yet) installs -------------------------

reset_state
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "clean state exits 0" test "$rc" -eq 0
check "clean state creates the link" link_is "$oc_link" "$new_target"
check "clean state restarts once" test "$(restart_count)" -eq 1

# --- scenario 6: unchanged entrypoint, unhealthy service = restart it -------

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$new_target" "$oc_link"
touch "$STUB_DIR/curl-fail"
export RESTART_CLEARS_AT=1
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "unchanged+unhealthy exits 0 after restart" test "$rc" -eq 0
check "unchanged+unhealthy restarts once" test "$(restart_count)" -eq 1
check "unchanged+unhealthy keeps the link" link_is "$oc_link" "$new_target"

# --- scenario 7: mcpx health asks through the unit's own config path --------

reset_state
mkdir -p "$(dirname "$mcpx_link")"
ln -s "$old_target" "$mcpx_link"
run_deploy mcpx mcpx.service mcpx/bin/mcpx "$new_target"
check "mcpx changed+healthy exits 0" test "$rc" -eq 0
check "mcpx repoints the link" link_is "$mcpx_link" "$new_target"
check "mcpx restarts exactly once" test "$(restart_count)" -eq 1
check "mcpx health uses the ExecStart config path" \
  grep -q "target-new --config $STUB_DIR/rendered.json health" "$STUB_LOG"

# --- scenario 8: non-executable mcpx target fails first ----------------------

reset_state
mkdir -p "$(dirname "$mcpx_link")"
ln -s "$old_target" "$mcpx_link"
chmod -x "$new_target"
run_deploy mcpx mcpx.service mcpx/bin/mcpx "$new_target"
check "non-executable target exits non-zero" test "$rc" -ne 0
check "non-executable target leaves the link alone" link_is "$mcpx_link" "$old_target"
check "non-executable target does not restart" test "$(restart_count)" -eq 0
chmod +x "$new_target"

# --- scenario 9: entrypoint that is not a symlink is refused -----------------

reset_state
mkdir -p "$(dirname "$oc_link")"
printf 'hand-maintained\n' >"$oc_link"
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "non-symlink entrypoint exits non-zero" test "$rc" -ne 0
check "non-symlink entrypoint is left untouched" grep -q 'hand-maintained' "$oc_link"
check "non-symlink entrypoint does not restart" test "$(restart_count)" -eq 0

# --- scenario 10: rollback restart itself fails = named restart failure -----

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
touch "$STUB_DIR/curl-fail"
export RESTART_FAILS_AT=2
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "failed rollback restart exits non-zero" test "$rc" -ne 0
check "failed rollback restart still rolls the link back" link_is "$oc_link" "$old_target"
check "failed rollback restart was attempted" test "$(restart_count)" -eq 2
check "failed rollback restart is named as the cause" \
  grep -q 'systemctl --user restart openchamber.service failed' "$out"
check "failed rollback restart is not reported as merely unhealthy" \
  bash -c '! grep -q "still not healthy" "$1"' _ "$out"

# --- scenario 11: hung systemctl, mcpx health probe times out ---------------

reset_state
mkdir -p "$(dirname "$mcpx_link")"
ln -s "$new_target" "$mcpx_link"
touch "$STUB_DIR/hang-all"
TEST_SYSTEMCTL_TIMEOUT=1
start=$SECONDS
run_deploy mcpx mcpx.service mcpx/bin/mcpx "$new_target"
check "hung probe exits non-zero" test "$rc" -ne 0
check "hung probe is named as a timeout" grep -q 'timed out after 1s' "$out"
check "hung probe still advances the retry budget" \
  test "$(grep -c 'is-active' "$STUB_LOG")" -ge 3
check "hung probe deploy finishes in bounded time" \
  test $((SECONDS - start)) -lt 30

# --- scenario 12: hung systemctl, forward restart times out -----------------

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
touch "$STUB_DIR/hang-all"
TEST_SYSTEMCTL_TIMEOUT=1
start=$SECONDS
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "hung restart exits non-zero" test "$rc" -ne 0
check "hung restart is named as a timeout" grep -q 'timed out after 1s' "$out"
check "hung restart fails the deploy" grep -q 'restart openchamber.service failed' "$out"
check "hung restart deploy finishes in bounded time" \
  test $((SECONDS - start)) -lt 30

# --- scenario 13: hung systemctl, rollback restart times out ----------------
# Consolidated semantics (#2317): the rollback restart is bounded AND
# failure-named — it goes through restart(), so a hung rollback restart
# fails the deploy naming the restart, exactly like scenario 10's failed
# one. (PR #2271's original scenario 12 expected the old swallowed
# semantics, ending in a "rolled back" report; that expectation is
# superseded by #2265's fail-hard semantics.)

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
touch "$STUB_DIR/curl-fail"
export RESTART_CLEARS_AT=2
echo 2 >"$STUB_DIR/hang-restart-from"
TEST_SYSTEMCTL_TIMEOUT=1
start=$SECONDS
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "hung rollback restart exits non-zero" test "$rc" -ne 0
check "hung rollback restart is named as a timeout" \
  grep -q 'timed out after 1s' "$out"
check "hung rollback restart still rolls the link back" \
  link_is "$oc_link" "$old_target"
check "hung rollback restart is named as the cause" \
  grep -q 'systemctl --user restart openchamber.service failed' "$out"
check "hung rollback restart is not reported as a successful rollback" \
  bash -c '! grep -q "rolled back" "$1"' _ "$out"
check "hung rollback deploy finishes in bounded time" \
  test $((SECONDS - start)) -lt 30

# --- scenarios 14-16: invalid health budget env fails fast ------------------
#
# DEPLOY_HEALTH_TRIES / DEPLOY_HEALTH_DELAY come purely from the
# ambient environment; an invalid value must fail before step 1,
# naming the variable, with no repoint and no restart (#2274).

run_deploy_bad_env() {
  # run_deploy_bad_env <tries> <delay>; sets rc, out.
  out="$tmp/last-out"
  DEPLOY_NAME="deploy-test" \
    DEPLOY_UNIT="openchamber.service" \
    DEPLOY_LINK_REL="openchamber/start" \
    DEPLOY_TARGET="$new_target" \
    DEPLOY_HEALTH="openchamber" \
    DEPLOY_HEALTH_TRIES="$1" \
    DEPLOY_HEALTH_DELAY="$2" \
    XDG_STATE_HOME="$tmp/home/.local/state" \
    XDG_CONFIG_HOME="$tmp/home/.config" \
    HOME="$tmp/home" \
    PATH="$tmp/bin:$PATH" \
    bash "$script" >"$out" 2>&1 && rc=0 || rc=$?
}

for case_name in tries-zero tries-alpha delay-bogus; do
  reset_state
  mkdir -p "$(dirname "$oc_link")"
  ln -s "$old_target" "$oc_link"
  case "$case_name" in
    tries-zero) run_deploy_bad_env 0 0.1; var=DEPLOY_HEALTH_TRIES ;;
    tries-alpha) run_deploy_bad_env abc 0.1; var=DEPLOY_HEALTH_TRIES ;;
    delay-bogus) run_deploy_bad_env 3 bogus; var=DEPLOY_HEALTH_DELAY ;;
  esac
  check "$case_name exits non-zero" test "$rc" -ne 0
  check "$case_name names the offending variable" grep -q "$var" "$out"
  check "$case_name leaves the link alone" link_is "$oc_link" "$old_target"
  check "$case_name does not restart" test "$(restart_count)" -eq 0
done

# --- scenario 17: mcpx health parses a quoted, spaced --config path ---------

reset_state
mkdir -p "$(dirname "$mcpx_link")"
ln -s "$old_target" "$mcpx_link"
touch "$STUB_DIR/exec-start-spaced"
run_deploy mcpx mcpx.service mcpx/bin/mcpx "$new_target"
check "mcpx spaced config exits 0" test "$rc" -eq 0
check "mcpx health uses the full quoted spaced config path" \
  grep -qF "target-new --config $STUB_DIR/spaced home/config.json health" "$STUB_LOG"

# --- scenario 18: a held deploy lock fails a contender closed (#2307) -------
reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
exec 8>"$oc_link.lock"
flock -n 8
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "locked contender exits non-zero" test "$rc" -ne 0
check "locked contender names the race" grep -q 'already in progress' "$out"
check "locked contender leaves the link alone" link_is "$oc_link" "$old_target"
check "locked contender does not restart" test "$(restart_count)" -eq 0
check "locked contender prints no healthy line" no_healthy_line "$out"
flock -u 8
exec 8>&-
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "after release the same deploy succeeds" test "$rc" -eq 0
check "after release the link is repointed" link_is "$oc_link" "$new_target"
# --- scenario 19: directory target is refused before anything is touched ---
# A directory passes the existence and executable (searchable) tests,
# so without a regular-file check it sails through validation, the
# entrypoint gets pointed at it, and rollback cannot restore the link
# (#2287). It must fail at validation, mirroring scenarios 3/8.

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
mkdir -p "$tmp/targets/dir-target"
run_deploy openchamber openchamber.service openchamber/start "$tmp/targets/dir-target"
check "directory target exits non-zero" test "$rc" -ne 0
check "directory target is named as not a regular file" \
  grep -q 'not a regular file' "$out"
check "directory target leaves the link alone" link_is "$oc_link" "$old_target"
check "directory target does not restart" test "$(restart_count)" -eq 0

# --- scenario 20: repoint over a directory-pointing entrypoint restores -----
# The wedged state #2287 leaves behind: the entrypoint symlink points
# at a directory. A fresh deploy of a healthy build must replace the
# symlink itself (mv -T), not drop the temp symlink inside the
# directory it points at.

reset_state
mkdir -p "$(dirname "$oc_link")"
mkdir -p "$tmp/targets/bad-dir"
ln -s "$tmp/targets/bad-dir" "$oc_link"
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "directory-pointing entrypoint deploy exits 0" test "$rc" -eq 0
check "directory-pointing entrypoint is repointed" link_is "$oc_link" "$new_target"
check "directory-pointing entrypoint restarts once" test "$(restart_count)" -eq 1
check "no temp-symlink litter inside the old directory target" \
  bash -c 'test -z "$(find "$1" -name "*.tmp.*")"' _ "$tmp/targets/bad-dir"

# --- scenario 19: wedged mcpx daemon fails within the bound, rolls back -----

reset_state
mkdir -p "$(dirname "$mcpx_link")"
ln -s "$old_target" "$mcpx_link"
wedge_dir="$tmp/targets/wedge"
mkdir -p "$wedge_dir"
cat >"$wedge_dir/bin" <<EOF
#!$bash_path
echo "target-wedge \$*" >>"\$STUB_LOG"
sleep 30
EOF
chmod +x "$wedge_dir/bin"
export TEST_HEALTH_TIMEOUT=1
start=$SECONDS
run_deploy mcpx mcpx.service mcpx/bin/mcpx "$wedge_dir/bin"
elapsed=$((SECONDS - start))
export TEST_HEALTH_TIMEOUT=5
check "wedged mcpx exits non-zero" test "$rc" -ne 0
check "wedged mcpx health attempt is bounded (<25s, not the 30s sleep)" test "$elapsed" -lt 25
check "wedged mcpx rolls the link back" link_is "$mcpx_link" "$old_target"
check "wedged mcpx rollback restarts a second time" test "$(restart_count)" -eq 2
check "wedged mcpx rollback is reported" grep -q 'rolled back' "$out"

# --- scenario 24: TERM-resistant mcpx probe is KILLed, rolls back (#2404) ---
# Scenario 19's wedge exits on SIGTERM, so timeout returns at the
# deadline. A probe that traps TERM would keep timeout waiting
# forever — deploy hung, lock held, rollback unreachable — without
# the --kill-after follow-up KILL.

reset_state
mkdir -p "$(dirname "$mcpx_link")"
ln -s "$old_target" "$mcpx_link"
stubborn_dir="$tmp/targets/stubborn"
mkdir -p "$stubborn_dir"
cat >"$stubborn_dir/bin" <<EOF
#!$bash_path
echo "target-stubborn \$*" >>"\$STUB_LOG"
trap "" TERM
while :; do sleep 0.1; done
EOF
chmod +x "$stubborn_dir/bin"
export TEST_HEALTH_TIMEOUT=1
start=$SECONDS
run_deploy mcpx mcpx.service mcpx/bin/mcpx "$stubborn_dir/bin"
elapsed=$((SECONDS - start))
export TEST_HEALTH_TIMEOUT=5
check "TERM-resistant mcpx exits non-zero" test "$rc" -ne 0
check "TERM-resistant mcpx is bounded (<25s, not a hang)" test "$elapsed" -lt 25
check "TERM-resistant mcpx rolls the link back" link_is "$mcpx_link" "$old_target"
check "TERM-resistant mcpx rollback restarts a second time" test "$(restart_count)" -eq 2
check "TERM-resistant mcpx rollback is reported" grep -q 'rolled back' "$out"

# --- scenario 25: failed initial restart rolls back (#2401) ------------------
# The health-check rollback only runs when the initial restart
# returns; restart() used to fail() straight out of step 3, leaving
# the entrypoint on the build that failed to start. The first restart
# failing must restore the previous target and restart again.

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
export RESTART_FAILS_AT=1
run_deploy openchamber openchamber.service openchamber/start "$new_target"
export RESTART_FAILS_AT=0
check "failed initial restart exits non-zero" test "$rc" -ne 0
check "failed initial restart rolls the link back" link_is "$oc_link" "$old_target"
check "failed initial restart restarts a second time" test "$(restart_count)" -eq 2
check "failed initial restart is named as the cause" \
  grep -q 'failed to restart on' "$out"
check "failed initial restart rollback is reported" grep -q 'rolled back' "$out"

# --- scenario 26: timed-out initial restart rolls back (#2401, restored) -----
# Deadline expiry is an unsuccessful initial restart too: the first
# restart hangs past its bound, the rollback restart hangs the same
# way and is named as the cause, and the deploy stays bounded.
# (Restored by #2445: PR #2430 added this scenario and PR #2433
# deleted it minutes later while replacing the implementation.)

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
echo 1 >"$STUB_DIR/hang-restart-from"
TEST_SYSTEMCTL_TIMEOUT=1
start=$SECONDS
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "timed-out initial restart exits non-zero" test "$rc" -ne 0
check "timed-out initial restart is named as a timeout" \
  grep -q 'timed out after 1s' "$out"
check "timed-out initial restart rolls the link back" link_is "$oc_link" "$old_target"
check "timed-out initial restart deploy finishes in bounded time" \
  test $((SECONDS - start)) -lt 30

# --- scenario 27: failed initial restart, no previous target (#2401) --------
# Clean state: there is nothing to roll back to, so the deploy fails
# after the single failed restart, naming the restart and the
# missing rollback target, and does not attempt a second restart.
# (Restored by #2445, as above.)

reset_state
export RESTART_FAILS_AT=1
run_deploy openchamber openchamber.service openchamber/start "$new_target"
export RESTART_FAILS_AT=0
check "failed first-ever restart exits non-zero" test "$rc" -ne 0
check "failed first-ever restart is named" \
  grep -q 'systemctl --user restart openchamber.service failed' "$out"
check "failed first-ever restart names the missing rollback target" \
  grep -q 'no previous target to roll back to' "$out"
check "failed first-ever restart attempts no rollback restart" \
  test "$(restart_count)" -eq 1

# --- scenarios 20-23: invalid timeout env fails fast (#2339) ----------------
#
# DEPLOY_SYSTEMCTL_TIMEOUT / DEPLOY_HEALTH_TIMEOUT feed GNU timeout(1),
# which treats 0 as "no deadline" and exits 125 on a non-numeric value;
# both come purely from the ambient environment, so an invalid value
# must fail before step 1, naming the variable, with no repoint and no
# restart — parallel to scenarios 14-16.

run_deploy_bad_timeout() {
  # run_deploy_bad_timeout <systemctl-timeout> <health-timeout>; sets rc, out.
  out="$tmp/last-out"
  DEPLOY_NAME="deploy-test" \
    DEPLOY_UNIT="openchamber.service" \
    DEPLOY_LINK_REL="openchamber/start" \
    DEPLOY_TARGET="$new_target" \
    DEPLOY_HEALTH="openchamber" \
    DEPLOY_HEALTH_TRIES=3 \
    DEPLOY_HEALTH_DELAY=0.1 \
    DEPLOY_SYSTEMCTL_TIMEOUT="$1" \
    DEPLOY_HEALTH_TIMEOUT="$2" \
    XDG_STATE_HOME="$tmp/home/.local/state" \
    XDG_CONFIG_HOME="$tmp/home/.config" \
    HOME="$tmp/home" \
    PATH="$tmp/bin:$PATH" \
    bash "$script" >"$out" 2>&1 && rc=0 || rc=$?
}

for case_name in systemctl-zero systemctl-alpha health-zero health-alpha; do
  reset_state
  mkdir -p "$(dirname "$oc_link")"
  ln -s "$old_target" "$oc_link"
  case "$case_name" in
    systemctl-zero) run_deploy_bad_timeout 0 5; var=DEPLOY_SYSTEMCTL_TIMEOUT ;;
    systemctl-alpha) run_deploy_bad_timeout abc 5; var=DEPLOY_SYSTEMCTL_TIMEOUT ;;
    health-zero) run_deploy_bad_timeout 5 0; var=DEPLOY_HEALTH_TIMEOUT ;;
    health-alpha) run_deploy_bad_timeout 5 abc; var=DEPLOY_HEALTH_TIMEOUT ;;
  esac
  check "$case_name exits non-zero" test "$rc" -ne 0
  check "$case_name names the offending variable" grep -q "$var" "$out"
  check "$case_name leaves the link alone" link_is "$oc_link" "$old_target"
  check "$case_name does not restart" test "$(restart_count)" -eq 0
done

# --- scenario: non-store target refused without the opt-in (#2352) -----------
#
# The deploy apps only ever deploy /nix/store targets; the harness
# opts in for its $tmp fixtures (run_deploy). Without the opt-in a
# non-store target must fail before anything is touched, naming the
# target, with no repoint and no restart — the 2026-11-28 rehearsal
# failure that repointed the live entrypoint into a deleted fixture.

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
TEST_ALLOW_NON_STORE=0 run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "non-store target without opt-in exits non-zero" test "$rc" -ne 0
check "non-store refusal names the target" grep -q "$new_target" "$out"
check "non-store refusal leaves the link alone" link_is "$oc_link" "$old_target"
check "non-store refusal does not restart" test "$(restart_count)" -eq 0

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "non-store target with opt-in exits 0" test "$rc" -eq 0
check "non-store target with opt-in repoints the link" link_is "$oc_link" "$new_target"
check "non-store target with opt-in restarts once" test "$(restart_count)" -eq 1

# A traversal spelling must not sneak past the store guard (#2732):
# /nix/store/../../..$new_target passes the bare prefix check and
# resolves to the fixture outside the store. Without the opt-in it is
# refused before anything is touched, like any non-store target.
reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
TEST_ALLOW_NON_STORE=0 run_deploy openchamber openchamber.service openchamber/start "/nix/store/../../..$new_target"
check "traversal target without opt-in exits non-zero" test "$rc" -ne 0
check "traversal refusal names the '..' component" grep -q "'\.\.' component" "$out"
check "traversal refusal leaves the link alone" link_is "$oc_link" "$old_target"
check "traversal refusal does not restart" test "$(restart_count)" -eq 0

# --- scenario: marked opencode config refuses an openchamber deploy (#2352) --
#
# A live opencode.jsonc carrying conflict markers silently disables
# the route models after them (code#16546); the deploy must refuse
# before touching anything. An absent config is fine — every other
# openchamber scenario in this file runs without one.

reset_state
mkdir -p "$(dirname "$oc_link")"
ln -s "$old_target" "$oc_link"
config_home="$tmp/home/.config"
mkdir -p "$config_home/opencode"
cat >"$config_home/opencode/opencode.jsonc" <<'JSONC'
{
  "plugin": [
<<<<<<< Updated upstream
    "/abs/path/mcpx.js"
=======
    "opencode-route"
>>>>>>> Stashed changes
  ]
}
JSONC
run_deploy openchamber openchamber.service openchamber/start "$new_target"
check "marked opencode config exits non-zero" test "$rc" -ne 0
check "marked opencode config is named" grep -q "opencode.jsonc" "$out"
check "marked opencode config leaves the link alone" link_is "$oc_link" "$old_target"
check "marked opencode config does not restart" test "$(restart_count)" -eq 0
rm -rf "$config_home/opencode"

# --- the real state home is untouched (code#20475) ---------------------------
#
# Whatever the scenarios did inside the fake home, the live
# entrypoints snapshotted at startup must still point where they
# pointed then (or still not exist, in a sandbox).

check "real state home openchamber entrypoint untouched" \
  test "$(readlink "$real_state_home/openchamber/start" 2>/dev/null || true)" = "$real_oc_before"
check "real state home mcpx entrypoint untouched" \
  test "$(readlink "$real_state_home/mcpx/bin/mcpx" 2>/dev/null || true)" = "$real_mcpx_before"

# --- verdict -----------------------------------------------------------------

if [ "$failures" -gt 0 ]; then
  echo "deploy-services.test.sh: $failures failure(s)" >&2
  exit 1
fi
echo "deploy-services.test.sh: all scenarios passed"
