#!/usr/bin/env bash
# Behavioral extraction tests for openchamber.nix.
# Extracts and executes the real scripts from openchamber.nix with local tool
# stubs:
#   1. openchamberBootstrap (/bin/sh login entrypoint): ready, missing/late
#      symlink, late store target, late shebang interpreter, bounded failure.
#   2. openchamber-serve (start script): UI password guard (present, late,
#      never), OPENCODE_MCPX_DAEMON=0, and bounded nonfatal mcpx readiness wait
#      (healthy, late, unavailable -> degraded UI startup).
#   3. home.activation.openchamberDeploy: password guard, healthy unchanged
#      no-op, rotation/handover, and bounded checked bootout/bootstrap recovery
#      for down, parked, and unloaded jobs (plus failure modes).
#   4. desktopLaunchBootstrap (one-shot /bin/sh desktop auto-open): ready (401),
#      delayed server/app, server timeout, missing app, open failure, and
#      explicit attach-only --env flags with KeepAlive = false.
set -u

cd "$(dirname "$0")" || exit 1
failures=0

check() { # $1 name, $2 condition-result (0 = pass)
  if [ "$2" -eq 0 ]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1"
    failures=$((failures + 1))
  fi
}

work=$(mktemp -d)
if [ "${KEEP_TMP:-0}" = 1 ]; then
  echo "fixture retained: $work"
else
  trap 'rm -rf "$work"' EXIT
fi
mkdir -p "$work/bin"

# ---------------------------------------------------------------------------
# 1. Extract every real script from openchamber.nix and pin plist invariants
# ---------------------------------------------------------------------------
python3 - "$work" <<'PYEOF'
import os, re, sys

work = sys.argv[1]
src = open("openchamber.nix").read()

def dedent_block(text):
    lines = text.split("\n")
    non_empty = [line for line in lines if line.strip()]
    indent = min(len(line) - len(line.lstrip(" ")) for line in non_empty) if non_empty else 0
    return "\n".join(
        line[indent:] if line.startswith(" " * indent) else line for line in lines
    ) + "\n"

# 1a. openchamberDeploy
m = re.search(
    r"home\.activation\.openchamberDeploy = .*?''\n(.*?)\n      '';",
    src,
    re.S,
)
if not m:
    sys.exit("could not extract openchamberDeploy activation script")
deploy = m.group(1).replace("''${", "${")
for old, new in {
    "state='${state}'": 'state="$ROOT/state"',
    'job="gui/$(/usr/bin/id -u)/${label}"': 'job="gui/$(id -u)/org.nixos.openchamber"',
    'job="$domain/${label}"': 'job="$domain/org.nixos.openchamber"',
    'plist="$HOME/Library/LaunchAgents/${label}.plist"': 'plist="$HOME/Library/LaunchAgents/org.nixos.openchamber.plist"',
    "script='${start}'": 'script="$ROOT/start-script"',
    "target='${ocPkgs.opencode}/bin/opencode'": 'target="$ROOT/opencode-bin"',
    "${ocPkgs.service-events}/bin/service-event": "service-event",
}.items():
    deploy = deploy.replace(old, new)
for tool in ("id", "shasum", "awk", "readlink", "grep"):
    deploy = deploy.replace(f"/usr/bin/{tool}", tool)
for tool in ("sleep", "launchctl", "mkdir", "ln", "cat", "sh"):
    deploy = deploy.replace(f"/bin/{tool}", tool)
open(os.path.join(work, "deploy.sh"), "w").write(dedent_block(deploy))

# 1b. openchamber-serve (start)
m = re.search(
    r'start = pkgs\.writeShellScript "openchamber-serve" \'\'\n(.*?)\n  \'\';',
    src,
    re.S,
)
if not m:
    sys.exit("could not extract the openchamber-serve start script")
start = m.group(1).replace("''${", "${")
for old, new in {
    "exec ${openchamber}/bin/openchamber": 'exec "$ROOT/openchamber-stub"',
    "${openchamber}": "openchamber-pkg",
    "${state}": "$ROOT/state",
    "${config.environment.systemPath}": "$PATH",
    "${toString port}": "3000",
    "/run/current-system/sw/bin/service-event": "$ROOT/service-event",
    "/run/current-system/sw/bin/mcpx": "$ROOT/mcpx-stub",
    "/bin/sleep": "sleep",
}.items():
    start = start.replace(old, new)
if "${" in start.replace("${OPENCHAMBER", ""):
    sys.exit("unsubstituted Nix interpolation left in the start script")
open(os.path.join(work, "start.sh"), "w").write(dedent_block(start))

# 1c. openchamberBootstrap (/bin/sh login entrypoint)
m = re.search(
    r"openchamberBootstrap = ''\n(.*?)\n  '';",
    src,
    re.S,
)
if m:
    boot = m.group(1).replace("''${", "${")
    if "/nix/store" in boot:
        sys.exit("openchamberBootstrap must not reference /nix/store")
    for old, new in {
        "start='${state}/start'": 'start="$ROOT/state/start"',
        "/usr/bin/readlink": "readlink",
        "/bin/sleep": "sleep",
    }.items():
        boot = boot.replace(old, new)
    open(os.path.join(work, "bootstrap.sh"), "w").write(dedent_block(boot))

# 1d. desktopLaunchBootstrap (one-shot /bin/sh desktop auto-open)
m = re.search(
    r"desktopLaunchBootstrap = ''\n(.*?)\n  '';",
    src,
    re.S,
)
if m:
    desk = m.group(1).replace("''${", "${")
    if "/nix/store" in desk:
        sys.exit("desktopLaunchBootstrap must not reference /nix/store")
    for old, new in {
        "app='${desktopApp}'": 'app="$ROOT/OpenChamber.app"',
        "server_url='${serverUrl}'": 'server_url="http://127.0.0.1:3000"',
        "/usr/bin/curl": "curl",
        "if ! /usr/bin/open": "if ! open",
        "/bin/sleep": "sleep",
    }.items():
        desk = desk.replace(old, new)
    open(os.path.join(work, "desktop-launch.sh"), "w").write(dedent_block(desk))

# 1e. Plist structural checks (no store path in ProgramArguments, KeepAlive=false for desktop)
m_oc = re.search(
    r"launchd\.user\.agents\.openchamber\.serviceConfig = \{(.*?)\n  \};",
    src,
    re.S,
)
oc_ok = bool(
    m_oc
    and '"/bin/sh"' in m_oc.group(1)
    and '"-c"' in m_oc.group(1)
    and "openchamberBootstrap" in m_oc.group(1)
    and '"${state}/start"' not in m_oc.group(1)
)
open(os.path.join(work, "oc-plist.ok"), "w").write("1" if oc_ok else "0")

m_desk = re.search(
    r"launchd\.user\.agents\.openchamber-desktop\.serviceConfig = \{(.*?)\n  \};",
    src,
    re.S,
)
desk_ok = bool(
    m_desk
    and '"/bin/sh"' in m_desk.group(1)
    and '"-c"' in m_desk.group(1)
    and "desktopLaunchBootstrap" in m_desk.group(1)
    and "RunAtLoad = true;" in m_desk.group(1)
    and "KeepAlive = false;" in m_desk.group(1)
    and "OPENCHAMBER_SERVER_URL" in m_desk.group(1)
    and "OPENCHAMBER_SKIP_LOCAL_SERVER" in m_desk.group(1)
)
open(os.path.join(work, "desk-plist.ok"), "w").write("1" if desk_ok else "0")
PYEOF

[ -s "$work/deploy.sh" ]; check "deploy script extracted from the Nix module" $?
[ -s "$work/start.sh" ]; check "start script extracted from the Nix module" $?
[ -s "$work/bootstrap.sh" ]; check "bootstrap script extracted from the Nix module" $?
[ -s "$work/desktop-launch.sh" ]; check "desktop launch script extracted from the Nix module" $?
[ "$(cat "$work/oc-plist.ok" 2>/dev/null)" = 1 ]
check "openchamber agent uses stock /bin/sh bootstrap instead of direct state/start symlink" $?
[ "$(cat "$work/desk-plist.ok" 2>/dev/null)" = 1 ]
check "openchamber-desktop agent is one-shot (RunAtLoad=true, KeepAlive=false) /bin/sh with attach-only env" $?

# ---------------------------------------------------------------------------
# 2. openchamberBootstrap (/bin/sh login entrypoint) behavioral tests
# ---------------------------------------------------------------------------
mkdir -p "$work/bootbin"
cat > "$work/bootbin/sleep" <<'EOF'
#!/bin/sh
n=$(( $(cat "$ROOT/sleeps" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$ROOT/sleeps"
if [ -n "${LINK_AFTER:-}" ] && [ "$n" -ge "$LINK_AFTER" ] && [ ! -L "$ROOT/state/start" ]; then
  ln -sfn "$ROOT/store-start" "$ROOT/state/start"
fi
if [ -n "${TARGET_AFTER:-}" ] && [ "$n" -ge "$TARGET_AFTER" ] && [ ! -x "$ROOT/store-start" ]; then
  printf '#!%s\necho ran-target > "$ROOT/ran.log"\n' "${INTERP_PATH:-/bin/sh}" > "$ROOT/store-start"
  chmod +x "$ROOT/store-start"
fi
if [ -n "${INTERP_AFTER:-}" ] && [ "$n" -ge "$INTERP_AFTER" ] && [ ! -x "$ROOT/store-interp" ]; then
  ln -sfn /bin/sh "$ROOT/store-interp"
fi
EOF
chmod +x "$work/bootbin/sleep"

run_boot() { # $1 root
  if [ ! -s "$work/bootstrap.sh" ]; then
    echo 99
    return
  fi
  ROOT="$1" PATH="$work/bootbin:$PATH" /bin/sh "$work/bootstrap.sh" > "$1/out" 2>&1
  echo $?
}

# 2a. Already executable start link + interpreter runs immediately with 0 sleeps.
b_ready="$work/boot-ready"
mkdir -p "$b_ready/state"
printf '#!/bin/sh\necho ran-target > "$ROOT/ran.log"\n' > "$b_ready/store-start"
chmod +x "$b_ready/store-start"
ln -sfn "$b_ready/store-start" "$b_ready/state/start"
rc=$(run_boot "$b_ready")
[ "$rc" -eq 0 ] && [ "$(cat "$b_ready/ran.log" 2>/dev/null)" = "ran-target" ] && [ ! -e "$b_ready/sleeps" ]
check "bootstrap: ready start script executes immediately without waiting" $?

# 2b. Missing state/start symlink (ENOENT) arrives late -> waits, then execs.
b_late_link="$work/boot-late-link"
mkdir -p "$b_late_link/state"
printf '#!/bin/sh\necho ran-target > "$ROOT/ran.log"\n' > "$b_late_link/store-start"
chmod +x "$b_late_link/store-start"
rc=$(LINK_AFTER=4 run_boot "$b_late_link")
[ "$rc" -eq 0 ] && [ "$(cat "$b_late_link/ran.log" 2>/dev/null)" = "ran-target" ] && [ "$(cat "$b_late_link/sleeps" 2>/dev/null)" = 4 ]
check "bootstrap: waits for missing state/start symlink and executes once present" $?

# 2c. Dangling symlink (store not mounted yet) -> waits until target appears, then execs.
b_late_target="$work/boot-late-target"
mkdir -p "$b_late_target/state"
ln -sfn "$b_late_target/store-start" "$b_late_target/state/start"
rc=$(TARGET_AFTER=3 run_boot "$b_late_target")
[ "$rc" -eq 0 ] && [ "$(cat "$b_late_target/ran.log" 2>/dev/null)" = "ran-target" ] && [ "$(cat "$b_late_target/sleeps" 2>/dev/null)" = 3 ]
check "bootstrap: waits for dangling store symlink target and executes once mounted" $?

# 2d. Executable start script whose store shebang interpreter arrives late -> waits for interpreter!
b_late_interp="$work/boot-late-interp"
mkdir -p "$b_late_interp/state"
printf '#!%s\necho ran-target > "$ROOT/ran.log"\n' "$b_late_interp/store-interp" > "$b_late_interp/store-start"
chmod +x "$b_late_interp/store-start"
ln -sfn "$b_late_interp/store-start" "$b_late_interp/state/start"
rc=$(INTERP_AFTER=5 run_boot "$b_late_interp")
[ "$rc" -eq 0 ] && [ "$(cat "$b_late_interp/ran.log" 2>/dev/null)" = "ran-target" ] \
  && [ "$(cat "$b_late_interp/sleeps" 2>/dev/null)" = 5 ]
check "bootstrap: waits for store shebang interpreter readiness before exec" $?

# 2e. Executable start script whose shebang interpreter never appears -> bounded wait, exits 1.
b_no_interp="$work/boot-no-interp"
mkdir -p "$b_no_interp/state"
printf '#!%s\necho ran-target > "$ROOT/ran.log"\n' "$b_no_interp/missing-store-interp" > "$b_no_interp/store-start"
chmod +x "$b_no_interp/store-start"
ln -sfn "$b_no_interp/store-start" "$b_no_interp/state/start"
rc=$(run_boot "$b_no_interp")
[ "$rc" -eq 1 ] && [ ! -e "$b_no_interp/ran.log" ] && [ "$(cat "$b_no_interp/sleeps" 2>/dev/null)" = 120 ]
check "bootstrap: bounds wait when store shebang interpreter never becomes executable" $?

# 2f. Permanently missing executable -> bounded wait, exits 1 (not 78), logs path.
b_never="$work/boot-never"
mkdir -p "$b_never/state"
rc=$(run_boot "$b_never")
[ "$rc" -eq 1 ] && [ ! -e "$b_never/ran.log" ] && [ "$(cat "$b_never/sleeps" 2>/dev/null)" = 120 ]
check "bootstrap: bounds wait for missing executable and exits 1 for launchd retry" $?
grep -Fq "$b_never/state/start" "$b_never/out" 2>/dev/null
check "bootstrap: timeout log names the unready start path" $?

# ---------------------------------------------------------------------------
# 3. home.activation.openchamberDeploy behavioral tests
# ---------------------------------------------------------------------------
cat > "$work/bin/shasum" <<'EOF'
#!/bin/sh
if [ "$1" = "-a" ] && [ "$2" = "256" ]; then shift 2; fi
printf '%s\n' "$1" >> "$ROOT/shasum.log"
sha256sum "$1"
EOF
cat > "$work/bin/service-event" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$ROOT/events.log"
EOF
chmod +x "$work/bin/shasum" "$work/bin/service-event"

prepare_case() { # $1 fixture root; $2 password text or missing; $3 previous marker; $4 plist present|missing (default present)
  local root=$1 password=$2 deployed=$3 plist_mode=${4:-present}
  mkdir -p "$root/home/.config/openchamber" "$root/home/Library/LaunchAgents" "$root/state/bin"
  printf '#!/bin/sh\nexit 0\n' > "$root/start-script"
  chmod +x "$root/start-script"
  printf 'binary\n' > "$root/opencode-bin"
  chmod +x "$root/opencode-bin"
  ln -sfn "$root/opencode-bin" "$root/state/bin/opencode"
  printf '%s\n' "$deployed" > "$root/state/deployed"
  if [ "$password" != missing ]; then
    printf '%s' "$password" > "$root/home/.config/openchamber/ui-password"
  fi
  if [ "$plist_mode" = present ]; then
    printf '<plist/>\n' > "$root/home/Library/LaunchAgents/org.nixos.openchamber.plist"
  fi
}

# Stateful launchctl stub:
#   INITIAL_STATE: running | not-running | parked | unloaded
#   KICKSTART_RC: exit code for kickstart (default 0)
#   BOOTSTRAP_RC: exit code for bootstrap (default 0)
#   STUCK_LOADED: 1 keeps job loaded after bootout
#   NEVER_RUNNING: 1 keeps job not-running after bootstrap
#   RUN_AFTER_POLLS: transitions to running on Nth print after bootstrap (default 1)
run_deploy_state() { # $1 root; $2 out file; $3 initial state
  local root=$1 out=$2 init_state=$3
  printf '%s\n' "$init_state" > "$root/job-state"
  ROOT="$root" HOME="$root/home" PATH="$work/bin:$PATH" \
    DEPLOY_SCRIPT="$work/deploy.sh" \
    KICKSTART_RC="${KICKSTART_RC:-0}" \
    BOOTSTRAP_RC="${BOOTSTRAP_RC:-0}" \
    STUCK_LOADED="${STUCK_LOADED:-0}" \
    NEVER_RUNNING="${NEVER_RUNNING:-0}" \
    RUN_AFTER_POLLS="${RUN_AFTER_POLLS:-1}" \
    bash -c '
      set -u
      launchctl() {
        local cmd=$1
        if [ "$cmd" = print ]; then
          local st
          st=$(cat "$ROOT/job-state" 2>/dev/null || echo unloaded)
          case "$st" in
            running)
              echo "state = running"
              return 0
              ;;
            not-running)
              echo "state = not running"
              return 0
              ;;
            parked)
              printf "state = not running\n\tlast exit code = 78\n\tevent triggers = {\n\t\tExecutable\n\t}\n"
              return 0
              ;;
            starting)
              local p
              p=$(( $(cat "$ROOT/post-boot-prints" 2>/dev/null || echo 0) + 1 ))
              echo "$p" > "$ROOT/post-boot-prints"
              if [ "$NEVER_RUNNING" != 1 ] && [ "$p" -ge "$RUN_AFTER_POLLS" ]; then
                echo running > "$ROOT/job-state"
                echo "state = running"
              else
                echo "state = spawn scheduled"
              fi
              return 0
              ;;
            unloaded)
              return 113
              ;;
          esac
        fi
        printf "%s\n" "$*" >> "$ROOT/calls.log"
        case "$cmd" in
          kickstart)
            return "$KICKSTART_RC"
            ;;
          bootout)
            if [ "$STUCK_LOADED" != 1 ]; then
              echo unloaded > "$ROOT/job-state"
            fi
            return 0
            ;;
          bootstrap)
            if [ "$BOOTSTRAP_RC" -eq 0 ]; then
              echo starting > "$ROOT/job-state"
            fi
            return "$BOOTSTRAP_RC"
            ;;
          kill)
            return 0
            ;;
        esac
        return 0
      }
      run() { "$@"; }
      sleep() {
        local n
        n=$(( $(cat "$ROOT/sleeps" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$ROOT/sleeps"
      }
      source "$DEPLOY_SCRIPT"
    ' > "$out" 2>&1
  local status=$?
  if [ "$status" -ne 0 ]; then cat "$out" >&2; fi
  echo "$status"
}

hash_text() { printf '%s' "$1" | sha256sum | awk '{print $1}'; }
real_hash=$(hash_text hunter2)
old_hash=$(hash_text old-password)

# 3a. Missing password after all 50 polls fails before hashing or changing service state.
missing="$work/missing"
prepare_case "$missing" missing "$missing/start-script:$real_hash"
rc=$(run_deploy_state "$missing" "$work/missing.out" running)
[ "$rc" -eq 1 ]; check "deploy: missing password fails activation" $?
grep -Fq "$missing/home/.config/openchamber/ui-password" "$work/missing.out"
check "deploy: failure names the unreadable password path" $?
[ "$(cat "$missing/state/deployed")" = "$missing/start-script:$real_hash" ]
check "deploy: missing password preserves deployed marker" $?
[ ! -s "$missing/shasum.log" ]; check "deploy: missing password is not hashed" $?
[ ! -s "$missing/calls.log" ]; check "deploy: missing password does not call launchctl" $?
[ ! -s "$missing/events.log" ]; check "deploy: missing password emits no service event" $?

# 3b. Healthy running + unchanged key remains a pure no-op (no restart/bootout).
unchanged="$work/unchanged"
prepare_case "$unchanged" hunter2 "$unchanged/start-script:$real_hash"
rc=$(run_deploy_state "$unchanged" "$work/unchanged.out" running)
[ "$rc" -eq 0 ]; check "deploy: healthy unchanged activation succeeds" $?
grep -q 'deploy.unchanged running=1' "$unchanged/events.log"
check "deploy: healthy unchanged reports deploy.unchanged running=1" $?
[ ! -s "$unchanged/calls.log" ]; check "deploy: healthy unchanged does not restart or bootout" $?
[ "$(cat "$unchanged/state/deployed")" = "$unchanged/start-script:$real_hash" ]
check "deploy: healthy unchanged preserves deployed marker" $?

# 3c. Healthy running + rotated password takes kickstart -k and records new hash.
rotation="$work/rotation"
prepare_case "$rotation" hunter2 "$rotation/start-script:$old_hash"
rc=$(run_deploy_state "$rotation" "$work/rotation.out" running)
[ "$rc" -eq 0 ]; check "deploy: rotated password activation succeeds" $?
grep -q 'deploy.restart cause=ui-password-changed' "$rotation/events.log"
check "deploy: real password rotation retains its restart cause" $?
grep -q 'kickstart -k' "$rotation/calls.log"
check "deploy: real password rotation restarts running service with kickstart -k" $?
[ "$(cat "$rotation/state/deployed")" = "$rotation/start-script:$real_hash" ]
check "deploy: rotation stores the real password hash" $?

# 3d. Healthy running + unchanged key + changed opencode sends SIGHUP handover.
handover="$work/handover"
prepare_case "$handover" hunter2 "$handover/start-script:$real_hash"
printf 'old\n' > "$handover/old-opencode"
ln -sfn "$handover/old-opencode" "$handover/state/bin/opencode"
rc=$(run_deploy_state "$handover" "$work/handover.out" running)
[ "$rc" -eq 0 ] && grep -q 'kill SIGHUP' "$handover/calls.log" 2>/dev/null \
  && grep -q 'deploy.opencode-handover' "$handover/events.log" 2>/dev/null
check "deploy: healthy running new opencode triggers SIGHUP handover" $?

# 3e. Key changed + not-running service: failed bootstrap must not update marker.
failed_start="$work/failed-start"
prepare_case "$failed_start" hunter2 "$failed_start/start-script:$old_hash"
rc=$(BOOTSTRAP_RC=1 run_deploy_state "$failed_start" "$work/failed-start.out" not-running)
[ "$rc" -eq 1 ]; check "deploy: failed not-running bootstrap fails activation" $?
grep -q 'deploy.start-failed cause=ui-password-changed' "$failed_start/events.log"
check "deploy: failed not-running start emits deploy.start-failed" $?
! grep -q 'deploy.restart' "$failed_start/events.log"
check "deploy: failed not-running start does not emit deploy.restart" $?
grep -q 'bootout gui/' "$failed_start/calls.log" 2>/dev/null \
  && grep -q "bootstrap gui/.*org.nixos.openchamber.plist" "$failed_start/calls.log" 2>/dev/null \
  && ! grep -q 'kickstart' "$failed_start/calls.log" 2>/dev/null
check "deploy: not-running start uses bootout+bootstrap instead of kickstart" $?
[ "$(cat "$failed_start/state/deployed")" = "$failed_start/start-script:$old_hash" ]
check "deploy: failed not-running start leaves deployed marker unchanged" $?

# 3f. Key changed + not-running service: successful bootout+bootstrap writes marker.
ok_start="$work/ok-start"
prepare_case "$ok_start" hunter2 "$ok_start/start-script:$old_hash"
rc=$(RUN_AFTER_POLLS=3 run_deploy_state "$ok_start" "$work/ok-start.out" not-running)
[ "$rc" -eq 0 ]; check "deploy: successful not-running bootout+bootstrap succeeds" $?
grep -q 'deploy.restart cause=ui-password-changed' "$ok_start/events.log"
check "deploy: successful not-running start emits deploy.restart" $?
[ "$(cat "$ok_start/job-state")" = running ]
check "deploy: not-running start verifies job reached running state" $?
[ "$(cat "$ok_start/state/deployed")" = "$ok_start/start-script:$real_hash" ]
check "deploy: successful not-running start writes deployed marker" $?

# 3g. Healthy running + failed kickstart -k must not update marker.
failed_restart="$work/failed-restart"
prepare_case "$failed_restart" hunter2 "$failed_restart/start-script:$old_hash"
rc=$(KICKSTART_RC=1 run_deploy_state "$failed_restart" "$work/failed-restart.out" running)
[ "$rc" -eq 1 ]; check "deploy: failed running kickstart -k fails activation" $?
grep -q 'deploy.start-failed cause=ui-password-changed' "$failed_restart/events.log"
check "deploy: failed running kickstart emits deploy.start-failed" $?
! grep -q 'deploy.restart' "$failed_restart/events.log"
check "deploy: failed running kickstart does not emit deploy.restart" $?
grep -q 'kickstart -k' "$failed_restart/calls.log"
check "deploy: failed running kickstart was attempted with -k" $?
[ "$(cat "$failed_restart/state/deployed")" = "$failed_restart/start-script:$old_hash" ]
check "deploy: failed running kickstart leaves deployed marker unchanged" $?

# 3h. Unchanged key + down (not-running) job: recovers via bootout+bootstrap instead of deploy.unchanged running=0!
recover_down="$work/recover-down"
prepare_case "$recover_down" hunter2 "$recover_down/start-script:$real_hash"
rc=$(RUN_AFTER_POLLS=2 run_deploy_state "$recover_down" "$work/recover-down.out" not-running)
[ "$rc" -eq 0 ] && [ "$(cat "$recover_down/job-state")" = running ]
check "deploy: unchanged key with down job recovers to running" $?
grep -q 'deploy.recover cause=not-running running=0' "$recover_down/events.log" 2>/dev/null \
  && ! grep -q 'deploy.unchanged' "$recover_down/events.log" 2>/dev/null
check "deploy: unchanged down job emits deploy.recover instead of deploy.unchanged running=0" $?
grep -q 'bootout gui/' "$recover_down/calls.log" 2>/dev/null \
  && grep -q "bootstrap gui/.*org.nixos.openchamber.plist" "$recover_down/calls.log" 2>/dev/null \
  && ! grep -q 'kickstart' "$recover_down/calls.log" 2>/dev/null
check "deploy: unchanged down recovery uses bootout+bootstrap through installed plist (never kickstart)" $?

# 3i. Unchanged key + parked (EX_CONFIG 78 / event triggers) job: recovers via bootout+bootstrap!
recover_parked="$work/recover-parked"
prepare_case "$recover_parked" hunter2 "$recover_parked/start-script:$real_hash"
rc=$(run_deploy_state "$recover_parked" "$work/recover-parked.out" parked)
[ "$rc" -eq 0 ] && [ "$(cat "$recover_parked/job-state")" = running ] \
  && grep -q 'deploy.recover cause=parked running=0' "$recover_parked/events.log" 2>/dev/null \
  && ! grep -q 'kickstart' "$recover_parked/calls.log" 2>/dev/null
check "deploy: unchanged parked job recovers via bootout+bootstrap without hanging on kickstart" $?

# 3j. Unchanged key + unloaded job: bootstraps directly without spurious bootout!
recover_unloaded="$work/recover-unloaded"
prepare_case "$recover_unloaded" hunter2 "$recover_unloaded/start-script:$real_hash"
rc=$(run_deploy_state "$recover_unloaded" "$work/recover-unloaded.out" unloaded)
[ "$rc" -eq 0 ] && [ "$(cat "$recover_unloaded/job-state")" = running ] \
  && grep -q 'deploy.recover cause=unloaded running=0' "$recover_unloaded/events.log" 2>/dev/null \
  && ! grep -q 'bootout' "$recover_unloaded/calls.log" 2>/dev/null \
  && grep -q "bootstrap gui/.*org.nixos.openchamber.plist" "$recover_unloaded/calls.log" 2>/dev/null
check "deploy: unchanged unloaded job bootstraps installed plist directly" $?

# 3k. Unchanged key + down job recovery failure (bootstrap returns error).
recover_boot_fail="$work/recover-boot-fail"
prepare_case "$recover_boot_fail" hunter2 "$recover_boot_fail/start-script:$real_hash"
rc=$(BOOTSTRAP_RC=5 run_deploy_state "$recover_boot_fail" "$work/recover-boot-fail.out" parked)
[ "$rc" -eq 1 ] && grep -q 'deploy.recover-failed cause=parked' "$recover_boot_fail/events.log" 2>/dev/null \
  && ! grep -q 'deploy.recover ' "$recover_boot_fail/events.log" 2>/dev/null
check "deploy: failed bootstrap during down-job recovery fails activation and emits deploy.recover-failed" $?

# 3l. Unchanged key + down job recovery failure (bootstrap succeeds, never reaches running).
recover_never_runs="$work/recover-never-runs"
prepare_case "$recover_never_runs" hunter2 "$recover_never_runs/start-script:$real_hash"
rc=$(NEVER_RUNNING=1 run_deploy_state "$recover_never_runs" "$work/recover-never-runs.out" not-running)
[ "$rc" -eq 1 ] && grep -q 'deploy.recover-failed cause=not-running' "$recover_never_runs/events.log" 2>/dev/null \
  && [ "$(cat "$recover_never_runs/sleeps" 2>/dev/null)" = 50 ]
check "deploy: recovery fails cleanly after bounded polls if job never reaches running" $?

# 3m. Unchanged key + down job with missing plist fails loudly before mutating launchd.
recover_no_plist="$work/recover-no-plist"
prepare_case "$recover_no_plist" hunter2 "$recover_no_plist/start-script:$real_hash" missing
rc=$(run_deploy_state "$recover_no_plist" "$work/recover-no-plist.out" not-running)
[ "$rc" -eq 1 ] && [ ! -s "$recover_no_plist/calls.log" ] \
  && grep -q 'deploy.recover-failed cause=not-running' "$recover_no_plist/events.log" 2>/dev/null \
  && grep -Fq "org.nixos.openchamber.plist" "$work/recover-no-plist.out"
check "deploy: missing installed plist aborts down-job recovery without calling launchctl" $?

# 3n. Unchanged key + down job where bootout fails to unload within 50 polls aborts before bootstrap.
recover_stuck="$work/recover-stuck"
prepare_case "$recover_stuck" hunter2 "$recover_stuck/start-script:$real_hash"
rc=$(STUCK_LOADED=1 run_deploy_state "$recover_stuck" "$work/recover-stuck.out" parked)
[ "$rc" -eq 1 ] && grep -q 'deploy.recover-failed cause=parked' "$recover_stuck/events.log" 2>/dev/null \
  && ! grep -q 'bootstrap' "$recover_stuck/calls.log" 2>/dev/null \
  && [ "$(cat "$recover_stuck/sleeps" 2>/dev/null)" = 50 ]
check "deploy: stuck-loaded job after bootout aborts recovery cleanly without racing bootstrap" $?

# ---------------------------------------------------------------------------
# 4. openchamber-serve (start script) behavioral tests
# ---------------------------------------------------------------------------
mkdir -p "$work/startbin"
# Counts polls; with LATE_AFTER set, writes the password on that poll, the
# way sops-nix's agent lands it mid-wait after a reboot.
cat > "$work/startbin/sleep" <<'EOF'
#!/bin/sh
n=$(( $(cat "$ROOT/sleeps" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$ROOT/sleeps"
if [ -n "${LATE_AFTER:-}" ] && [ "$n" -ge "$LATE_AFTER" ]; then
  printf '%s' hunter2 > "$HOME/.config/openchamber/ui-password"
fi
EOF
chmod +x "$work/startbin/sleep"

prepare_start() { # $1 fixture root; $2 password text or missing
  local root=$1
  mkdir -p "$root/home/.config/openchamber" "$root/state/bin"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$ROOT/events.log"\n' > "$root/service-event"
  cat > "$root/openchamber-stub" <<'EOF'
#!/bin/sh
printf 'password=%s\n' "${OPENCHAMBER_UI_PASSWORD-<unset>}" > "$ROOT/exec.log"
printf 'mcpx=%s\n' "${MCPX_CONFIG-<unset>}" >> "$ROOT/exec.log"
printf 'opencode_mcpx_daemon=%s\n' "${OPENCODE_MCPX_DAEMON-<unset>}" >> "$ROOT/exec.log"
EOF
  # The oracle is readiness, independent of the implementation: a stub
  # gateway reports failure until the specified check (or forever).
  cat > "$root/mcpx-stub" <<'EOF'
#!/bin/sh
[ "$1" = --config ] && [ "$2" = "$HOME/.config/mcpx/config.json" ] && [ "$3" = health ] || exit 2
n=$(( $(cat "$ROOT/health-checks" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$ROOT/health-checks"
[ "${MCPX_READY_AFTER:-1}" != never ] && [ "$n" -ge "${MCPX_READY_AFTER:-1}" ]
EOF
  chmod +x "$root/service-event" "$root/openchamber-stub" "$root/mcpx-stub"
  if [ "$2" != missing ]; then
    printf '%s' "$2" > "$root/home/.config/openchamber/ui-password"
  fi
}

run_start() { # $1 fixture root; $2 LATE_AFTER or empty; echoes exit status
  local root=$1
  ROOT="$root" HOME="$root/home" LATE_AFTER="$2" PATH="$work/startbin:$PATH" \
    bash "$work/start.sh" > "$root/out" 2>&1
  echo $?
}

present="$work/start-present"
prepare_start "$present" hunter2
rc=$(run_start "$present" "")
[ "$rc" -eq 0 ]; check "start: present password starts OpenChamber" $?
grep -qx 'password=hunter2' "$present/exec.log" 2>/dev/null
check "start: present password is passed to OpenChamber" $?
[ ! -e "$present/sleeps" ]; check "start: present password does not wait" $?
grep -Fxq "mcpx=$present/home/.config/mcpx/config.json" "$present/exec.log"
check "start: passes the stable mcpx config even without launchctl's environment" $?
grep -qx 'opencode_mcpx_daemon=0' "$present/exec.log" 2>/dev/null
check "start: sets OPENCODE_MCPX_DAEMON=0 so launchd solely owns gateway" $?
[ "$(cat "$present/health-checks")" = 1 ]; check "start: checks mcpx readiness before launch" $?

gateway_late="$work/gateway-late"
prepare_start "$gateway_late" hunter2
rc=$(MCPX_READY_AFTER=5 run_start "$gateway_late" "")
[ "$rc" -eq 0 ] && [ -e "$gateway_late/exec.log" ] && [ "$(cat "$gateway_late/health-checks")" = 5 ] \
  && ! grep -q 'agent.mcpx-degraded' "$gateway_late/events.log" 2>/dev/null
check "start: waits for a late gateway, then starts OpenChamber without degraded event" $?

gateway_never="$work/gateway-never"
prepare_start "$gateway_never" hunter2
rc=$(MCPX_READY_AFTER=never run_start "$gateway_never" "")
[ "$rc" -eq 0 ] && [ -e "$gateway_never/exec.log" ]
check "start: unavailable mcpx degrades gracefully and still starts OpenChamber UI" $?
[ "$(cat "$gateway_never/health-checks")" = 101 ]
check "start: bounds gateway readiness grace period before degraded launch" $?
grep -qx 'opencode_mcpx_daemon=0' "$gateway_never/exec.log" 2>/dev/null
check "start: degraded launch still exports OPENCODE_MCPX_DAEMON=0" $?
grep -qi 'degraded' "$gateway_never/out" 2>/dev/null \
  && grep -q 'agent.mcpx-degraded' "$gateway_never/events.log" 2>/dev/null
check "start: degraded launch logs degraded mode and records agent.mcpx-degraded" $?

late="$work/start-late"
prepare_start "$late" missing
rc=$(run_start "$late" 5)
[ "$rc" -eq 0 ]; check "start: late password still starts OpenChamber" $?
grep -qx 'password=hunter2' "$late/exec.log" 2>/dev/null
check "start: late password is waited for, not skipped" $?

never="$work/start-never"
prepare_start "$never" missing
rc=$(run_start "$never" "")
[ "$rc" -eq 1 ]; check "start: password that never arrives exits for launchd to retry" $?
[ ! -e "$never/exec.log" ]; check "start: OpenChamber never starts without its password" $?
grep -q 'agent.no-ui-password' "$never/events.log" 2>/dev/null
check "start: missing password is recorded in the service event log" $?
grep -Fq "$never/home/.config/openchamber/ui-password" "$never/out"
check "start: failure names the unreadable password path" $?

# ---------------------------------------------------------------------------
# 5. desktopLaunchBootstrap (one-shot /bin/sh login auto-open) behavioral tests
# ---------------------------------------------------------------------------
mkdir -p "$work/deskbin"
cat > "$work/deskbin/sleep" <<'EOF'
#!/bin/sh
n=$(( $(cat "$ROOT/sleeps" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$ROOT/sleeps"
if [ -n "${APP_READY_AFTER:-}" ] && [ "$n" -ge "$APP_READY_AFTER" ] && [ ! -x "$ROOT/OpenChamber.app/Contents/MacOS/OpenChamber" ]; then
  mkdir -p "$ROOT/OpenChamber.app/Contents/MacOS"
  printf '#!/bin/sh\nexit 0\n' > "$ROOT/OpenChamber.app/Contents/MacOS/OpenChamber"
  chmod +x "$ROOT/OpenChamber.app/Contents/MacOS/OpenChamber"
fi
EOF
cat > "$work/deskbin/curl" <<'EOF'
#!/bin/sh
n=$(( $(cat "$ROOT/curl-calls" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$ROOT/curl-calls"
printf '%s\n' "$*" >> "$ROOT/curl.log"
if [ "${SERVER_READY_AFTER:-1}" != never ] && [ "$n" -ge "${SERVER_READY_AFTER:-1}" ]; then
  printf '%s' "${HTTP_CODE:-401}"
  exit 0
fi
printf '000'
exit 7
EOF
cat > "$work/deskbin/open" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$ROOT/open.argv"
printf 'OPENCHAMBER_SERVER_URL=%s\nOPENCHAMBER_SKIP_LOCAL_SERVER=%s\n' \
  "${OPENCHAMBER_SERVER_URL-<unset>}" "${OPENCHAMBER_SKIP_LOCAL_SERVER-<unset>}" > "$ROOT/open.env"
exit "${OPEN_RC:-0}"
EOF
chmod +x "$work/deskbin/sleep" "$work/deskbin/curl" "$work/deskbin/open"

make_app() { # $1 root
  mkdir -p "$1/OpenChamber.app/Contents/MacOS"
  printf '#!/bin/sh\nexit 0\n' > "$1/OpenChamber.app/Contents/MacOS/OpenChamber"
  chmod +x "$1/OpenChamber.app/Contents/MacOS/OpenChamber"
}

run_desktop() { # $1 root
  if [ ! -s "$work/desktop-launch.sh" ]; then
    echo 99
    return
  fi
  env -i HOME="$1/home" ROOT="$1" PATH="$work/deskbin:$PATH" \
    SERVER_READY_AFTER="${SERVER_READY_AFTER:-1}" \
    APP_READY_AFTER="${APP_READY_AFTER:-}" \
    HTTP_CODE="${HTTP_CODE:-401}" \
    OPEN_RC="${OPEN_RC:-0}" \
    /bin/sh "$work/desktop-launch.sh" > "$1/out" 2>&1
  echo $?
}

# 5a. Server immediately answers HTTP 401 (password-protected UI) + app ready -> opens attach-only.
d_ready="$work/desk-ready"
mkdir -p "$d_ready/home"
make_app "$d_ready"
rc=$(HTTP_CODE=401 SERVER_READY_AFTER=1 run_desktop "$d_ready")
[ "$rc" -eq 0 ] && [ ! -e "$d_ready/sleeps" ]
check "desktop: ready server (HTTP 401) opens desktop app immediately" $?
grep -Fxq -- "--env" "$d_ready/open.argv" 2>/dev/null \
  && grep -Fxq "OPENCHAMBER_SERVER_URL=http://127.0.0.1:3000" "$d_ready/open.argv" 2>/dev/null \
  && grep -Fxq "OPENCHAMBER_SKIP_LOCAL_SERVER=1" "$d_ready/open.argv" 2>/dev/null \
  && grep -Fxq -- "-a" "$d_ready/open.argv" 2>/dev/null \
  && grep -Fxq "$d_ready/OpenChamber.app" "$d_ready/open.argv" 2>/dev/null \
  && ! grep -Fxq -- "-n" "$d_ready/open.argv" 2>/dev/null
check "desktop: invokes /usr/bin/open with explicit attach-only --env flags and no -n" $?
grep -qx 'OPENCHAMBER_SERVER_URL=http://127.0.0.1:3000' "$d_ready/open.env" 2>/dev/null \
  && grep -qx 'OPENCHAMBER_SKIP_LOCAL_SERVER=1' "$d_ready/open.env" 2>/dev/null
check "desktop: supplies attach-only env vars without relying on login shell init" $?

# 5b. Delayed app bundle + delayed server readiness -> waits for both, then opens once.
d_delayed="$work/desk-delayed"
mkdir -p "$d_delayed/home"
rc=$(APP_READY_AFTER=3 SERVER_READY_AFTER=4 HTTP_CODE=200 run_desktop "$d_delayed")
[ "$rc" -eq 0 ] && [ -e "$d_delayed/open.argv" ] \
  && [ "$(cat "$d_delayed/curl-calls" 2>/dev/null)" = 4 ] \
  && [ "$(cat "$d_delayed/sleeps" 2>/dev/null)" = 6 ]
check "desktop: waits for delayed app bundle and delayed server before opening" $?

# 5c. Server never answers HTTP -> bounded wait, exits 1, never calls open.
d_timeout="$work/desk-timeout"
mkdir -p "$d_timeout/home"
make_app "$d_timeout"
rc=$(SERVER_READY_AFTER=never run_desktop "$d_timeout")
[ "$rc" -eq 1 ] && [ ! -e "$d_timeout/open.argv" ] && [ "$(cat "$d_timeout/sleeps" 2>/dev/null)" = 180 ]
check "desktop: never opens desktop app when server fails to become ready" $?
grep -Fq "http://127.0.0.1:3000/" "$d_timeout/out" 2>/dev/null
check "desktop: server readiness timeout logs server URL" $?

# 5d. App bundle missing -> bounded wait, exits 1, never calls curl or open.
d_noapp="$work/desk-noapp"
mkdir -p "$d_noapp/home"
rc=$(SERVER_READY_AFTER=1 run_desktop "$d_noapp")
[ "$rc" -eq 1 ] && [ ! -e "$d_noapp/open.argv" ] && [ ! -e "$d_noapp/curl-calls" ] \
  && [ "$(cat "$d_noapp/sleeps" 2>/dev/null)" = 180 ]
check "desktop: missing app bundle times out without calling open" $?

# 5e. /usr/bin/open fails -> propagates non-zero exit with diagnostic.
d_openfail="$work/desk-openfail"
mkdir -p "$d_openfail/home"
make_app "$d_openfail"
rc=$(SERVER_READY_AFTER=1 OPEN_RC=1 run_desktop "$d_openfail")
[ "$rc" -eq 1 ] && [ -e "$d_openfail/open.argv" ] && grep -Fq "/usr/bin/open failed" "$d_openfail/out" 2>/dev/null
check "desktop: propagates /usr/bin/open failure clearly" $?

if [ "$failures" -gt 0 ]; then
  echo "FAILURES: $failures"
  exit 1
fi
echo "ALL PASS"
