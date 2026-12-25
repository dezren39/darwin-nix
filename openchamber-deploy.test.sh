#!/usr/bin/env bash
# Behavioral extraction tests for openchamber.nix and the shared launchd
# bootstrap. Executes the real scripts with local tool stubs:
#   1. launchd-wait-exec.sh (stock /bin/sh login entrypoint for openchamber,
#      skhd, JankyBorders and the APIM proxy, run as /bin/sh -c <file> PROGRAM
#      ARG...): ready, missing/late link, late store target, late shebang
#      interpreter, bounded failure, original argv preserved, compiled binary;
#      plus the configuration.nix wiring of the prefix onto the three jobs,
#      and the OpenChamber-only barrier guard in front of it.
#   2. openchamber-serve (start script): UI password guard (present, late,
#      never), OPENCODE_MCPX_DAEMON=0, no blocking mcpx health pre-wait, and
#      the one-shot rotate-next-start claim.
#   3. home.activation.openchamberDeploy: password guard, healthy unchanged
#      no-op, rotation/handover, bounded checked bootout/bootstrap recovery
#      for down, parked, and unloaded jobs (plus failure modes), and deferred
#      activation (defer-next-activation -> deferred-activation barrier,
#      pending key, refusals, DRY_RUN).
#   4. desktopLaunchBootstrap (retry-until-success /bin/sh desktop auto-open):
#      KeepAlive={SuccessfulExit=false} + ThrottleInterval=5, ready (401),
#      delayed server/app, timeout exit-1 retry then late-ready exit-0 success
#      (no repeat after manual quit), missing app, open failure, and explicit
#      attach-only --env flags.
set -u
# The rotation tests control these explicitly.
unset OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS OPENCHAMBER_INJECTED_ENV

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

def let_block(name):
    m = re.search(rf"\n  {name} = ''\n(.*?)\n  '';", src, re.S)
    return dedent_block(m.group(1).replace("''${", "${")) if m else None

# Deploy-control marker validation shared by the activation and the start
# script (interpolated as ${controlFns}); missing before the deferred mode.
control = let_block("controlFns")
open(os.path.join(work, "control.ok"), "w").write("1" if control else "0")

def with_control(text):
    if control is None:
        return text
    return re.sub(r"(?m)^[ \t]*\$\{controlFns\}[ \t]*$", lambda _: control, text)

# 1a. openchamberDeploy
m = re.search(
    r"home\.activation\.openchamberDeploy = .*?''\n(.*?)\n      '';",
    src,
    re.S,
)
if not m:
    sys.exit("could not extract openchamberDeploy activation script")
deploy = with_control(dedent_block(m.group(1).replace("''${", "${")))
for old, new in {
    "state='${state}'": 'state="$ROOT/state"',
    'job="gui/$(/usr/bin/id -u)/${label}"': 'job="gui/$(id -u)/org.nixos.openchamber"',
    'job="$domain/${label}"': 'job="$domain/org.nixos.openchamber"',
    'plist="$HOME/Library/LaunchAgents/${label}.plist"': 'plist="$HOME/Library/LaunchAgents/org.nixos.openchamber.plist"',
    "script='${start}'": 'script="$ROOT/start-script"',
    "target='${ocPkgs.opencode}/bin/opencode'": 'target="$ROOT/opencode-bin"',
    "${ocPkgs.service-events}/bin/service-event": "service-event",
    "${toString port}": "3000",
    "${serverUrl}": "http://127.0.0.1:3000",
}.items():
    deploy = deploy.replace(old, new)
for tool in ("id", "shasum", "awk", "readlink", "grep", "curl", "wc"):
    deploy = deploy.replace(f"/usr/bin/{tool}", tool)
for tool in ("lsof",):
    deploy = deploy.replace(f"/usr/sbin/{tool}", tool)
for tool in ("sleep", "launchctl", "mkdir", "ln", "cat", "sh", "ls", "mv", "chmod", "rm"):
    deploy = deploy.replace(f"/bin/{tool}", tool)
if control and "${controlFns}" in deploy:
    sys.exit("${controlFns} left unsubstituted in the deploy script")
open(os.path.join(work, "deploy.sh"), "w").write(deploy)

# 1b. openchamber-serve (start)
m = re.search(
    r'start = pkgs\.writeShellScript "openchamber-serve" \'\'\n(.*?)\n  \'\';',
    src,
    re.S,
)
if not m:
    sys.exit("could not extract the openchamber-serve start script")
start = with_control(dedent_block(m.group(1).replace("''${", "${")))
for old, new in {
    "exec ${openchamber}/bin/openchamber": 'exec "$ROOT/openchamber-stub"',
    "${openchamber}": "openchamber-pkg",
    "${state}": "$ROOT/state",
    "${config.environment.systemPath}": "$PATH",
    "${toString port}": "3000",
    "/run/current-system/sw/bin/service-event": "$ROOT/service-event",
    "/run/current-system/sw/bin/mcpx": "$ROOT/mcpx-stub",
    "/run/current-system/sw/bin/opencode-db-guard": "$ROOT/opencode-db-guard",
    "/bin/sleep": "sleep",
    "/bin/mv": "mv",
    "/bin/ls": "ls",
    "/usr/bin/wc": "wc",
    "/usr/bin/id": "id",
}.items():
    start = start.replace(old, new)
if re.search(r"\$\{(state|openchamber|config|toString|ocPkgs|controlFns|label|serverUrl)\b", start):
    sys.exit("unsubstituted Nix interpolation left in the start script")
open(os.path.join(work, "start.sh"), "w").write(start)

# 1c. Shared launchd-wait-exec.sh bootstrap, run exactly as launchd does:
# /bin/sh -c "<file>" PROGRAM ARG... (stock-tool paths mapped onto PATH stubs).
boot = open("launchd-wait-exec.sh").read()
if "/nix/store" in boot:
    sys.exit("launchd-wait-exec.sh must not reference /nix/store")
for old, new in {
    "/usr/bin/head": "head",
    "/usr/bin/readlink": "readlink",
    "/bin/sleep": "sleep",
}.items():
    boot = boot.replace(old, new)
open(os.path.join(work, "bootstrap.sh"), "w").write(boot)
# Two bytes before any line read, so a Mach-O binary is never line-read.
# Comments are skipped: the header mentions both.
code = "\n".join(l for l in boot.splitlines() if not l.lstrip().startswith("#"))
head_at = code.find("head -c 2")
read_at = code.find("read -r")
open(os.path.join(work, "boot-head.ok"), "w").write(
    "1" if 0 <= head_at < read_at else "0"
)
# Other launchd jobs share this file: it must not know OpenChamber's markers.
open(os.path.join(work, "boot-no-markers.ok"), "w").write(
    "0" if ("deploy-control" in boot or "deferred-activation" in boot) else "1"
)

# 1c'. OpenChamber-only barrier guard, prepended to the shared helper in the
# openchamber agent's argv. Stock sh builtins only, no store path.
guard = let_block("openchamberGuard")
guard_ok = False
if guard:
    guard_code = "\n".join(l for l in guard.splitlines() if not l.lstrip().startswith("#"))
    guard_ok = (
        "/nix/store" not in guard_code
        and not re.search(r"(?<![\w$])/(usr/)?s?bin/", guard_code)
        and "defer-next-activation" in guard_code
        and "deferred-activation" in guard_code
    )
    open(os.path.join(work, "guard.sh"), "w").write(guard.replace("${state}", "$ROOT/state") + boot)
open(os.path.join(work, "guard.ok"), "w").write("1" if guard_ok else "0")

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

# 1e. Plist structural checks. openchamber: stock /bin/sh runs the
# OpenChamber-only barrier guard followed by the shared helper, with the
# stable start link as $0 (no store path in the plist).
m_oc = re.search(
    r"launchd\.user\.agents\.openchamber\.serviceConfig = \{(.*?)\n  \};",
    src,
    re.S,
)
oc_ok = bool(
    m_oc
    and re.search(r'waitExec = builtins\.readFile \./launchd-wait-exec\.sh;', src)
    and re.search(
        r'ProgramArguments = \[\s*"/bin/sh"\s*"-c"\s*\(openchamberGuard \+ waitExec\)\s*"\$\{state\}/start"\s*\];',
        m_oc.group(1),
    )
    and "KeepAlive = true;" in m_oc.group(1)
)
open(os.path.join(work, "oc-plist.ok"), "w").write("1" if oc_ok else "0")

# configuration.nix: the same prefix on the APIM proxy (inline, before its own
# two arguments) and, via lib.mkBefore, in front of nix-darwin's own skhd and
# JankyBorders ProgramArguments. The evaluated argv is checked by `nix eval`
# (docs/services.md); this pins the source wiring the evaluation relies on.
cfg_ok = {"prefix": False, "proxy": False, "skhd": False, "jankyborders": False}
try:
    cfg = open("configuration.nix").read()
except OSError:
    cfg = ""
cfg_ok["prefix"] = bool(re.search(
    r'launchdWaitExec = \[\s*"/bin/sh"\s*"-c"\s*\(builtins\.readFile \./launchd-wait-exec\.sh\)\s*\];',
    cfg,
))
m_px = re.search(r"\n    cai-claude-apim-proxy = \{(.*?)\n    \};", cfg, re.S)
cfg_ok["proxy"] = bool(
    m_px
    and re.search(
        r'ProgramArguments = launchdWaitExec \+\+ \[\s*"\$\{inputs\.self\.packages\.\$\{system\}\.cai-claude-apim-proxy\}/bin/cai-claude-apim-proxy"\s*"run"\s*\];',
        m_px.group(1),
    )
    and "KeepAlive = true;" in m_px.group(1)
)
for job in ("skhd", "jankyborders"):
    cfg_ok[job] = bool(re.search(
        rf"\n    {job}\.serviceConfig\.ProgramArguments = lib\.mkBefore launchdWaitExec;", cfg
    ))
for name, ok in cfg_ok.items():
    open(os.path.join(work, f"cfg-{name}.ok"), "w").write("1" if ok else "0")

m_desk = re.search(
    r"launchd\.user\.agents\.openchamber-desktop\.serviceConfig = \{(.*?)\n  \};",
    src,
    re.S,
)
desk_body = m_desk.group(1) if m_desk else ""
desk_ok = bool(
    m_desk
    and '"/bin/sh"' in desk_body
    and '"-c"' in desk_body
    and "desktopLaunchBootstrap" in desk_body
    and "RunAtLoad = true;" in desk_body
    and re.search(r"KeepAlive\s*=\s*\{\s*SuccessfulExit\s*=\s*false;\s*\};", desk_body, re.S)
    and "KeepAlive = false;" not in desk_body
    and "KeepAlive = true;" not in desk_body
    and "ThrottleInterval = 5;" in desk_body
    and "OPENCHAMBER_SERVER_URL" in desk_body
    and "OPENCHAMBER_SKIP_LOCAL_SERVER" in desk_body
)
open(os.path.join(work, "desk-plist.ok"), "w").write("1" if desk_ok else "0")
PYEOF

[ -s "$work/deploy.sh" ]; check "deploy script extracted from the Nix module" $?
[ -s "$work/start.sh" ]; check "start script extracted from the Nix module" $?
[ -s "$work/bootstrap.sh" ]; check "shared launchd-wait-exec.sh bootstrap loaded (no Nix store path in it)" $?
[ -s "$work/desktop-launch.sh" ]; check "desktop launch script extracted from the Nix module" $?
[ "$(cat "$work/boot-head.ok" 2>/dev/null)" = 1 ]
check "bootstrap: checks the first two bytes before line-reading the program" $?
[ "$(cat "$work/oc-plist.ok" 2>/dev/null)" = 1 ]
check "openchamber agent: /bin/sh -c <OpenChamber guard + shared bootstrap> with the start link as \$0, KeepAlive=true" $?
[ "$(cat "$work/guard.ok" 2>/dev/null)" = 1 ]
check "openchamber guard: checks both defer marker names with sh builtins only (no store path or tool)" $?
[ "$(cat "$work/boot-no-markers.ok" 2>/dev/null)" = 1 ]
check "shared bootstrap (proxy/skhd/JankyBorders) does not consult OpenChamber's markers" $?
[ "$(cat "$work/control.ok" 2>/dev/null)" = 1 ]
check "deploy-control marker validation (controlFns) extracted from the Nix module" $?
[ "$(cat "$work/cfg-prefix.ok" 2>/dev/null)" = 1 ]
check "configuration.nix: launchdWaitExec is /bin/sh -c <launchd-wait-exec.sh>" $?
[ "$(cat "$work/cfg-proxy.ok" 2>/dev/null)" = 1 ]
check "configuration.nix: APIM proxy argv is the prefix plus its original program and \"run\", KeepAlive=true" $?
[ "$(cat "$work/cfg-skhd.ok" 2>/dev/null)" = 1 ]
check "configuration.nix: skhd ProgramArguments get lib.mkBefore launchdWaitExec" $?
[ "$(cat "$work/cfg-jankyborders.ok" 2>/dev/null)" = 1 ]
check "configuration.nix: jankyborders ProgramArguments get lib.mkBefore launchdWaitExec" $?
[ "$(cat "$work/desk-plist.ok" 2>/dev/null)" = 1 ]
check "openchamber-desktop agent retries until exit 0 (RunAtLoad=true, KeepAlive.SuccessfulExit=false, ThrottleInterval=5) with attach-only env" $?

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
if [ -n "${INTERP_AFTER:-}" ] && [ "$n" -ge "$INTERP_AFTER" ] && [ ! -x "$ROOT/store-interp/sh" ]; then
  mkdir -p "$ROOT/store-interp"
  ln -sfn /bin/sh "$ROOT/store-interp/sh"
fi
EOF
chmod +x "$work/bootbin/sleep"

run_boot() { # $1 root; $2 program ($0, default $1/state/start); rest: original args
  local root=$1 prog=${2:-$1/state/start}
  shift
  [ "$#" -gt 0 ] && shift
  if [ ! -s "$work/bootstrap.sh" ]; then
    echo 99
    return
  fi
  # Exactly launchd's argv: /bin/sh -c <bootstrap> PROGRAM ARG...
  ROOT="$root" PATH="$work/bootbin:$PATH" /bin/sh -c "$(cat "$work/bootstrap.sh")" "$prog" "$@" > "$root/out" 2>&1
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
# Keep basename "sh": in Linux's Nix sandbox /bin/sh is BusyBox, a multi-call
# binary that dispatches on argv[0] (same pitfall as 2i's true).
b_late_interp="$work/boot-late-interp"
mkdir -p "$b_late_interp/state"
printf '#!%s\necho ran-target > "$ROOT/ran.log"\n' "$b_late_interp/store-interp/sh" > "$b_late_interp/store-start"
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

# 2g. Original argv reaches the program unchanged: flags, an empty argument,
# spaces, glob characters and an embedded newline (skhd's -c /etc/skhdrc and
# JankyBorders' key=value list are the real cases).
b_argv="$work/boot-argv"
mkdir -p "$b_argv"
cat > "$b_argv/prog" <<'EOF'
#!/bin/sh
printf '%s\n' "$#" > "$ROOT/argv.log"
for a in "$@"; do printf '<%s>\n' "$a" >> "$ROOT/argv.log"; done
EOF
chmod +x "$b_argv/prog"
rc=$(run_boot "$b_argv" "$b_argv/prog" -c /etc/skhdrc "" "two words" 'width=5.000000' '*' "$(printf 'a\nb')")
printf '7\n<-c>\n</etc/skhdrc>\n<>\n<two words>\n<width=5.000000>\n<*>\n<a\nb>\n' > "$b_argv/expected"
[ "$rc" -eq 0 ] && cmp -s "$b_argv/expected" "$b_argv/argv.log" && [ ! -e "$b_argv/sleeps" ]
check "bootstrap: execs the program with the original argv unchanged" $?

# 2h. A late program receives the same argv once it appears (the store
# volume mounting after login).
b_argv_late="$work/boot-argv-late"
mkdir -p "$b_argv_late/state"
cp "$b_argv/prog" "$b_argv_late/store-start"
chmod +x "$b_argv_late/store-start"
rc=$(LINK_AFTER=2 run_boot "$b_argv_late" "$b_argv_late/state/start" run)
[ "$rc" -eq 0 ] && [ "$(cat "$b_argv_late/argv.log" 2>/dev/null)" = "$(printf '1\n<run>')" ] \
  && [ "$(cat "$b_argv_late/sleeps" 2>/dev/null)" = 2 ]
check "bootstrap: late program still gets its original argv" $?

# 2i. A compiled binary (no "#!") is exec'd at once; true is a real Mach-O
# on the Mac and ELF in the Linux check sandbox. The link keeps the name
# "true": Nix's coreutils is a multi-call binary that dispatches on argv[0].
b_bin="$work/boot-bin"
mkdir -p "$b_bin"
true_bin=$(type -P true)
ln -sfn "$true_bin" "$b_bin/true"
[ -n "$true_bin" ] && [ "$(head -c 2 "$b_bin/true")" != '#!' ] && rc=$(run_boot "$b_bin" "$b_bin/true" -c /etc/skhdrc) \
  && [ "$rc" -eq 0 ] && [ ! -e "$b_bin/sleeps" ]
check "bootstrap: compiled binary without a shebang is exec'd without waiting" $?

# 2i-env. An env shebang is judged on the command env would exec, not on
# env itself (#2747): a missing real interpreter waits boundedly and
# exits 1 without running; a present one (past a VAR=value assignment)
# runs immediately.
env_bin=$(command -v env)
b_env_missing="$work/boot-env-missing"
mkdir -p "$b_env_missing/state"
# Resolve env from PATH; Nix sandboxes do not guarantee host /usr/bin/env.
printf '#!%s %s\necho ran-target > "$ROOT/ran.log"\n' "$env_bin" "$b_env_missing/missing-store-interp" > "$b_env_missing/store-start"
chmod +x "$b_env_missing/store-start"
ln -sfn "$b_env_missing/store-start" "$b_env_missing/state/start"
rc=$(run_boot "$b_env_missing")
[ "$rc" -eq 1 ] && [ ! -e "$b_env_missing/ran.log" ] && [ "$(cat "$b_env_missing/sleeps" 2>/dev/null)" = 120 ]
check "bootstrap: env shebang waits for the real interpreter, not env itself" $?
b_env_ready="$work/boot-env-ready"
mkdir -p "$b_env_ready/state"
# The Linux Nix sandbox has coreutils env on PATH but not necessarily at
# /usr/bin/env. Use the resolved executable so this fixture tests env -S
# parsing and execution without depending on a host filesystem path.
printf '#!%s -S BOOT_ENV_MARKER=present /bin/sh\necho "$BOOT_ENV_MARKER" > "$ROOT/ran.log"\n' "$env_bin" > "$b_env_ready/store-start"
chmod +x "$b_env_ready/store-start"
ln -sfn "$b_env_ready/store-start" "$b_env_ready/state/start"
rc=$(run_boot "$b_env_ready")
[ "$rc" -eq 0 ] && [ "$(cat "$b_env_ready/ran.log" 2>/dev/null)" = present ] && [ ! -e "$b_env_ready/sleeps" ]
check "bootstrap: env shebang with a present interpreter runs immediately" $?

# 2j. OpenChamber-only barrier guard + shared bootstrap (the openchamber
# agent's exact argv). Either defer marker in any form blocks the start.
new_nonce() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }
run_guard() { # $1 root; echoes exit status
  if [ ! -s "$work/guard.sh" ]; then
    echo 99
    return
  fi
  ROOT="$1" PATH="$work/bootbin:$PATH" /bin/sh -c "$(cat "$work/guard.sh")" "$1/state/start" > "$1/out" 2>&1
  echo $?
}
guard_case() { # $1 root; prepares a ready start script and an owned 0700 control dir
  mkdir -p "$1/state/deploy-control"
  chmod 700 "$1/state/deploy-control"
  printf '#!/bin/sh\necho ran-target > "$ROOT/ran.log"\n' > "$1/store-start"
  chmod +x "$1/store-start"
  ln -sfn "$1/store-start" "$1/state/start"
}
g_none="$work/guard-none"
guard_case "$g_none"
rc=$(run_guard "$g_none")
[ "$rc" -eq 0 ] && [ "$(cat "$g_none/ran.log" 2>/dev/null)" = ran-target ]
check "guard: no defer markers -> OpenChamber starts normally" $?
for form in request barrier-empty barrier-dir barrier-dangling request-garbage; do
  g="$work/guard-$form"
  guard_case "$g"
  ctl="$g/state/deploy-control"
  case $form in
    request) new_nonce > "$ctl/defer-next-activation" ;;
    request-garbage) printf 'not a nonce' > "$ctl/defer-next-activation" ;;
    barrier-empty) : > "$ctl/deferred-activation" ;;
    barrier-dir) mkdir "$ctl/deferred-activation" ;;
    barrier-dangling) ln -s "$g/nowhere" "$ctl/deferred-activation" ;;
  esac
  rc=$(run_guard "$g")
  [ "$rc" -eq 1 ] && [ ! -e "$g/ran.log" ] && grep -Fq "$ctl/" "$g/out" && [ ! -e "$g/sleeps" ]
  check "guard: $form blocks the OpenChamber start before wait/exec" $?
done
g_other="$work/guard-other-job"
guard_case "$g_other"
new_nonce > "$g_other/state/deploy-control/defer-next-activation"
rc=$(run_boot "$g_other")
[ "$rc" -eq 0 ] && [ "$(cat "$g_other/ran.log" 2>/dev/null)" = ran-target ]
check "guard: shared bootstrap alone (proxy/skhd/JankyBorders) ignores OpenChamber's markers" $?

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

# Stateful launchctl + lsof + curl stubs for openchamberDeploy:
#   INITIAL_STATE: running | not-running | parked | unloaded
#   INITIAL_PID: initial job pid when running (default 4100)
#   NEW_PID: job pid assigned on kickstart -k / bootstrap (default 4200)
#   KICKSTART_RC: exit code for kickstart (default 0)
#   BOOTSTRAP_RC: exit code for bootstrap (default 0)
#   STUCK_LOADED: 1 keeps job loaded after bootout
#   NEVER_RUNNING: 1 keeps job not-running after bootstrap
#   RUN_AFTER_POLLS: transitions to running on Nth print after start (default 1)
#   PORT_OWNER_MODE: job (NEW_PID owns port once running) | none | foreign (FOREIGN_PID) | old (INITIAL_PID)
#   FOREIGN_PID: unrelated pid owning port 3000 when PORT_OWNER_MODE=foreign (default 22457)
#   DEPLOY_HTTP_CODE: HTTP status returned by curl once port has an owner (default 401; 000 simulates unresponsive)
#   DISABLE_RC: exit code for launchctl disable/enable (default 0)
#   BOOTOUT_RC: exit code for launchctl bootout, which still unloads (default 0)
#   DEPLOY_DRY_RUN: 1 sets DRY_RUN and makes run() print instead of execute
run_deploy_state() { # $1 root; $2 out file; $3 initial state
  local root=$1 out=$2 init_state=$3
  printf '%s\n' "$init_state" > "$root/job-state"
  if [ "$init_state" = running ]; then
    printf '%s\n' "${INITIAL_PID:-4100}" > "$root/job-pid"
  else
    rm -f "$root/job-pid"
  fi
  ROOT="$root" HOME="$root/home" PATH="$work/bin:$PATH" \
    DEPLOY_SCRIPT="$work/deploy.sh" \
    INITIAL_PID="${INITIAL_PID:-4100}" \
    NEW_PID="${NEW_PID:-4200}" \
    KICKSTART_RC="${KICKSTART_RC:-0}" \
    BOOTSTRAP_RC="${BOOTSTRAP_RC:-0}" \
    STUCK_LOADED="${STUCK_LOADED:-0}" \
    NEVER_RUNNING="${NEVER_RUNNING:-0}" \
    RUN_AFTER_POLLS="${RUN_AFTER_POLLS:-1}" \
    PORT_OWNER_MODE="${PORT_OWNER_MODE:-job}" \
    FOREIGN_PID="${FOREIGN_PID:-22457}" \
    DEPLOY_HTTP_CODE="${DEPLOY_HTTP_CODE:-401}" \
    DISABLE_RC="${DISABLE_RC:-0}" \
    BOOTOUT_RC="${BOOTOUT_RC:-0}" \
    DEPLOY_DRY_RUN="${DEPLOY_DRY_RUN:-0}" \
    bash -c '
      set -u
      launchctl() {
        local cmd=$1
        if [ "$cmd" = print ]; then
          local st cur_pid
          st=$(cat "$ROOT/job-state" 2>/dev/null || echo unloaded)
          case "$st" in
            running)
              cur_pid=$(cat "$ROOT/job-pid" 2>/dev/null || echo "$INITIAL_PID")
              printf "\tstate = running\n\tpid = %s\n" "$cur_pid"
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
                echo "$NEW_PID" > "$ROOT/job-pid"
                printf "\tstate = running\n\tpid = %s\n" "$NEW_PID"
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
            if [ "$KICKSTART_RC" -eq 0 ]; then
              echo starting > "$ROOT/job-state"
              rm -f "$ROOT/post-boot-prints"
            fi
            return "$KICKSTART_RC"
            ;;
          bootout)
            if [ "$STUCK_LOADED" != 1 ]; then
              echo unloaded > "$ROOT/job-state"
              rm -f "$ROOT/job-pid"
            fi
            return "$BOOTOUT_RC"
            ;;
          bootstrap)
            if [ "$BOOTSTRAP_RC" -eq 0 ]; then
              echo starting > "$ROOT/job-state"
              rm -f "$ROOT/post-boot-prints"
            fi
            return "$BOOTSTRAP_RC"
            ;;
          kill)
            return 0
            ;;
          disable|enable)
            return "$DISABLE_RC"
            ;;
        esac
        return 0
      }
      lsof() {
        echo lsof >> "$ROOT/probes.log"
        local st cur_pid
        st=$(cat "$ROOT/job-state" 2>/dev/null || echo unloaded)
        cur_pid=$(cat "$ROOT/job-pid" 2>/dev/null || echo "")
        case "$PORT_OWNER_MODE" in
          job)
            if [ "$st" = running ] && [ -n "$cur_pid" ]; then
              echo "$cur_pid"
              return 0
            fi
            return 1
            ;;
          foreign)
            echo "$FOREIGN_PID"
            return 0
            ;;
          old)
            echo "$INITIAL_PID"
            return 0
            ;;
          none)
            return 1
            ;;
        esac
      }
      curl() {
        echo curl >> "$ROOT/probes.log"
        if [ "$DEPLOY_HTTP_CODE" = 000 ]; then
          printf "000"
          return 7
        fi
        if [ "$PORT_OWNER_MODE" = none ]; then
          printf "000"
          return 7
        fi
        printf "%s" "$DEPLOY_HTTP_CODE"
        return 0
      }
      # Home Manager semantics: under DRY_RUN, run only prints.
      run() {
        if [ "$DEPLOY_DRY_RUN" = 1 ]; then echo "dry: $*"; else "$@"; fi
      }
      if [ "$DEPLOY_DRY_RUN" = 1 ]; then DRY_RUN=1; fi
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
  && [ "$(cat "$recover_never_runs/sleeps" 2>/dev/null)" = 150 ]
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

# 3o. Running /bin/sh bootstrap with NO port-3000 listener must NOT false-pass recovery!
recover_shell_only="$work/recover-shell-only"
prepare_case "$recover_shell_only" hunter2 "$recover_shell_only/start-script:$real_hash"
rc=$(PORT_OWNER_MODE=none NEW_PID=4301 run_deploy_state "$recover_shell_only" "$work/recover-shell-only.out" not-running)
[ "$rc" -eq 1 ] && grep -q 'deploy.recover-failed cause=not-running' "$recover_shell_only/events.log" 2>/dev/null \
  && ! grep -q 'deploy.recover ' "$recover_shell_only/events.log" 2>/dev/null \
  && grep -Fq 'job_pid=4301' "$work/recover-shell-only.out" \
  && grep -Fq 'port_3000_owners=none' "$work/recover-shell-only.out"
check "deploy: running shell without port-3000 ownership fails recovery clearly" $?

# 3p. Unrelated/manual server (e.g. PID 22457) owns port 3000 and answers HTTP 401:
# recovery must fail naming the foreign port owner instead of false-passing!
recover_foreign="$work/recover-foreign"
prepare_case "$recover_foreign" hunter2 "$recover_foreign/start-script:$real_hash"
rc=$(PORT_OWNER_MODE=foreign FOREIGN_PID=22457 NEW_PID=4401 DEPLOY_HTTP_CODE=401 run_deploy_state "$recover_foreign" "$work/recover-foreign.out" parked)
[ "$rc" -eq 1 ] && grep -q 'deploy.recover-failed cause=parked' "$recover_foreign/events.log" 2>/dev/null \
  && ! grep -q 'deploy.recover ' "$recover_foreign/events.log" 2>/dev/null \
  && grep -Fq 'job_pid=4401' "$work/recover-foreign.out" \
  && grep -Fq 'port_3000_owners=22457' "$work/recover-foreign.out"
check "deploy: unrelated port-3000 owner answering HTTP 401 fails recovery naming owner PID" $?

# 3q. Key changed + down job with unrelated port-3000 owner: must NOT write deployed marker!
start_foreign="$work/start-foreign"
prepare_case "$start_foreign" hunter2 "$start_foreign/start-script:$old_hash"
rc=$(PORT_OWNER_MODE=foreign FOREIGN_PID=22457 NEW_PID=4402 DEPLOY_HTTP_CODE=401 run_deploy_state "$start_foreign" "$work/start-foreign.out" not-running)
[ "$rc" -eq 1 ] && grep -q 'deploy.start-failed cause=ui-password-changed' "$start_foreign/events.log" 2>/dev/null \
  && ! grep -q 'deploy.restart' "$start_foreign/events.log" 2>/dev/null \
  && [ "$(cat "$start_foreign/state/deployed")" = "$start_foreign/start-script:$old_hash" ] \
  && grep -Fq 'port_3000_owners=22457' "$work/start-foreign.out"
check "deploy: key-changed start fails without writing marker when foreign PID owns port 3000" $?

# 3r. Key changed + running job kickstart -k where foreign/old PID still owns port 3000:
# must NOT write deployed marker!
restart_foreign="$work/restart-foreign"
prepare_case "$restart_foreign" hunter2 "$restart_foreign/start-script:$old_hash"
rc=$(PORT_OWNER_MODE=foreign FOREIGN_PID=22457 INITIAL_PID=4100 NEW_PID=4403 DEPLOY_HTTP_CODE=401 run_deploy_state "$restart_foreign" "$work/restart-foreign.out" running)
[ "$rc" -eq 1 ] && grep -q 'deploy.start-failed cause=ui-password-changed' "$restart_foreign/events.log" 2>/dev/null \
  && ! grep -q 'deploy.restart' "$restart_foreign/events.log" 2>/dev/null \
  && [ "$(cat "$restart_foreign/state/deployed")" = "$restart_foreign/start-script:$old_hash" ] \
  && grep -Fq 'port_3000_owners=22457' "$work/restart-foreign.out"
check "deploy: kickstart -k restart fails without writing marker when foreign PID owns port 3000" $?

# 3s. True job PID owns port 3000, but HTTP never answers (000) -> fails cleanly!
recover_no_http="$work/recover-no-http"
prepare_case "$recover_no_http" hunter2 "$recover_no_http/start-script:$real_hash"
rc=$(PORT_OWNER_MODE=job NEW_PID=4501 DEPLOY_HTTP_CODE=000 run_deploy_state "$recover_no_http" "$work/recover-no-http.out" not-running)
[ "$rc" -eq 1 ] && grep -q 'deploy.recover-failed cause=not-running' "$recover_no_http/events.log" 2>/dev/null \
  && grep -Fq 'job_pid=4501' "$work/recover-no-http.out" \
  && grep -Fq 'http_code=000' "$work/recover-no-http.out"
check "deploy: job owning port 3000 without HTTP response fails readiness gate" $?

# ---------------------------------------------------------------------------
# 3t. Deferred activation (SWITCH-CONTRACT.md): defer-next-activation in
# $state/deploy-control turns this activation into "update links, stop and
# disable the job, record the pending key, rename the request to the
# continuing barrier" -- and nothing that starts, signals or health-checks
# OpenChamber, or writes $state/deployed.
# ---------------------------------------------------------------------------
perms_of() { ls -ld -- "$1" | cut -c1-10; }
make_ctl() { # $1 root; creates an owned 0700 control dir, prints its path
  mkdir -p "$1/state/deploy-control"
  chmod 700 "$1/state/deploy-control"
  printf '%s\n' "$1/state/deploy-control"
}
make_marker() { # $1 path; $2 content (printf %s); mode 0600
  (umask 077 && printf '%s' "$2" > "$1")
  chmod 600 "$1"
}
no_secret_in() { # $1 file: neither the password nor its hash appear
  ! grep -Fq -e hunter2 -e "$real_hash" "$1"
}

# D1. Valid request, job loaded and running the old build, key changed:
# the normal path would kickstart -k; deferral stops it instead.
d1="$work/defer-running"
prepare_case "$d1" hunter2 "$d1/start-script:$old_hash"
ctl=$(make_ctl "$d1"); n1=$(new_nonce)
make_marker "$ctl/defer-next-activation" "$n1
"
rc=$(run_deploy_state "$d1" "$work/defer-running.out" running)
[ "$rc" -eq 0 ]; check "defer: valid request activation succeeds" $?
[ "$(readlink "$d1/state/start")" = "$d1/start-script" ] && [ "$(readlink "$d1/state/bin/opencode")" = "$d1/opencode-bin" ]
check "defer: start and opencode links are updated as usual" $?
grep -qx "disable gui/[0-9]*/org.nixos.openchamber" "$d1/calls.log" && grep -qx "bootout gui/[0-9]*/org.nixos.openchamber" "$d1/calls.log" \
  && [ "$(cat "$d1/job-state")" = unloaded ]
check "defer: job is disabled and booted out" $?
! grep -Eq '^(kickstart|bootstrap|kill|enable)' "$d1/calls.log"
check "defer: no kickstart, bootstrap, SIGHUP or enable" $?
[ ! -e "$d1/probes.log" ]; check "defer: readiness gate (lsof/curl) is not run" $?
[ "$(cat "$d1/state/deployed")" = "$d1/start-script:$old_hash" ]
check "defer: state/deployed is not updated" $?
[ "$(cat "$ctl/deployed-key-$n1" 2>/dev/null)" = "$d1/start-script:$real_hash" ] \
  && [ "$(perms_of "$ctl/deployed-key-$n1")" = "-rw-------" ] && [ ! -L "$ctl/deployed-key-$n1" ]
check "defer: pending deployed-key-<nonce> holds the real new key, mode 0600" $?
[ ! -e "$ctl/defer-next-activation" ] && [ "$(cat "$ctl/deferred-activation" 2>/dev/null)" = "$n1" ] \
  && [ "$(perms_of "$ctl/deferred-activation")" = "-rw-------" ]
check "defer: request renamed to the deferred-activation barrier (same nonce)" $?
[ "$(ls -A "$ctl" | sort | tr '\n' ' ')" = "deferred-activation deployed-key-$n1 " ]
check "defer: control dir holds only the barrier and the pending key (no temp files)" $?
grep -qx "openchamber-deploy deploy.deferred nonce=$n1" "$d1/events.log" \
  && ! grep -Eq 'deploy\.(restart|recover|unchanged|opencode-handover|start-failed)' "$d1/events.log"
check "defer: only deploy.deferred nonce=<nonce> is recorded" $?
no_secret_in "$work/defer-running.out" && no_secret_in "$d1/events.log"
check "defer: neither password nor key hash is printed or logged" $?

# D2. Valid request, job not loaded: disable only, still deferred.
d2="$work/defer-unloaded"
prepare_case "$d2" hunter2 "$d2/start-script:$real_hash"
ctl=$(make_ctl "$d2"); n2=$(new_nonce)
make_marker "$ctl/defer-next-activation" "$n2
"
rc=$(run_deploy_state "$d2" "$work/defer-unloaded.out" unloaded)
[ "$rc" -eq 0 ] && grep -qx "disable gui/[0-9]*/org.nixos.openchamber" "$d2/calls.log" \
  && ! grep -q '^bootout' "$d2/calls.log" && ! grep -q '^bootstrap' "$d2/calls.log" \
  && [ "$(cat "$ctl/deferred-activation" 2>/dev/null)" = "$n2" ] \
  && grep -qx "openchamber-deploy deploy.deferred nonce=$n2" "$d2/events.log" && ! grep -q 'deploy.recover' "$d2/events.log"
check "defer: unloaded job is disabled, not bootstrapped or recovered" $?

# D3. Bootout cannot unload the job: fail, keep the request (barrier stays
# continuous), no pending key.
d3="$work/defer-stuck"
prepare_case "$d3" hunter2 "$d3/start-script:$old_hash"
ctl=$(make_ctl "$d3"); n3=$(new_nonce)
make_marker "$ctl/defer-next-activation" "$n3
"
rc=$(STUCK_LOADED=1 run_deploy_state "$d3" "$work/defer-stuck.out" running)
[ "$rc" -eq 1 ] && [ "$(cat "$ctl/defer-next-activation" 2>/dev/null)" = "$n3" ] \
  && [ ! -e "$ctl/deferred-activation" ] && [ ! -e "$ctl/deployed-key-$n3" ] \
  && [ "$(cat "$d3/state/deployed")" = "$d3/start-script:$old_hash" ] \
  && grep -q 'deploy.defer-failed' "$d3/events.log" && ! grep -q 'deploy.deferred' "$d3/events.log"
check "defer: bootout failure fails loudly and preserves the request" $?

# D3b. Bootout unloads the job but exits non-zero: reported, not a quiet
# success; request preserved.
d3b="$work/defer-bootout-rc"
prepare_case "$d3b" hunter2 "$d3b/start-script:$old_hash"
ctl=$(make_ctl "$d3b"); n3b=$(new_nonce)
make_marker "$ctl/defer-next-activation" "$n3b
"
rc=$(BOOTOUT_RC=5 run_deploy_state "$d3b" "$work/defer-bootout-rc.out" running)
[ "$rc" -eq 1 ] && [ "$(cat "$d3b/job-state")" = unloaded ] \
  && [ "$(cat "$ctl/defer-next-activation" 2>/dev/null)" = "$n3b" ] && [ ! -e "$ctl/deferred-activation" ] \
  && [ ! -e "$ctl/deployed-key-$n3b" ] && grep -q 'deploy.defer-failed cause=bootout' "$d3b/events.log" \
  && grep -q 'exited 5' "$work/defer-bootout-rc.out"
check "defer: non-zero bootout of a loaded job fails even after it unloads" $?

# D4. launchctl disable fails: same.
d4="$work/defer-disable-fails"
prepare_case "$d4" hunter2 "$d4/start-script:$old_hash"
ctl=$(make_ctl "$d4"); n4=$(new_nonce)
make_marker "$ctl/defer-next-activation" "$n4
"
rc=$(DISABLE_RC=1 run_deploy_state "$d4" "$work/defer-disable-fails.out" running)
[ "$rc" -eq 1 ] && [ "$(cat "$ctl/defer-next-activation" 2>/dev/null)" = "$n4" ] \
  && [ ! -e "$ctl/deferred-activation" ] && [ ! -e "$ctl/deployed-key-$n4" ] \
  && ! grep -Eq '^(kickstart|bootstrap)' "$d4/calls.log"
check "defer: disable failure fails loudly and preserves the request" $?

# D5-D11. Invalid or stale markers: loud refusal before any link or launchd
# change; markers left exactly as found.
refusal_case() { # $1 name; $2 setup function; $3 initial state
  local r="$work/refuse-$1"
  prepare_case "$r" hunter2 "$r/start-script:$old_hash"
  local c
  c=$(make_ctl "$r")
  "$2" "$c" "$r"
  local before
  before=$(cd "$c" && ls -A | sort | tr '\n' ' ')
  rc=$(run_deploy_state "$r" "$work/refuse-$1.out" "$3")
  [ "$rc" -eq 1 ] && [ ! -e "$r/state/start" ] && [ ! -s "$r/calls.log" ] && [ ! -e "$r/probes.log" ] \
    && [ "$(cat "$r/state/deployed")" = "$r/start-script:$old_hash" ] \
    && [ "$(cd "$c" && ls -A | sort | tr '\n' ' ')" = "$before" ] \
    && grep -q 'deploy.defer-refused' "$r/events.log" && ! grep -Eq 'deploy\.(deferred|restart|recover|unchanged)' "$r/events.log" \
    && grep -q 'refus' "$work/refuse-$1.out"
}
setup_bad_nonce() { make_marker "$1/defer-next-activation" "NOT-A-NONCE
"; }
setup_short_nonce() { make_marker "$1/defer-next-activation" "abc123
"; }
setup_extra_line() { make_marker "$1/defer-next-activation" "$(new_nonce)
extra
"; }
setup_no_newline() { make_marker "$1/defer-next-activation" "$(new_nonce)"; }
setup_nul_no_lf() { (umask 077 && printf '%s\0' "$(new_nonce)" > "$1/defer-next-activation"); }
setup_mode_0644() { make_marker "$1/defer-next-activation" "$(new_nonce)
"; chmod 644 "$1/defer-next-activation"; }
setup_symlink() { make_marker "$2/elsewhere" "$(new_nonce)
"; ln -s "$2/elsewhere" "$1/defer-next-activation"; }
setup_dir_0755() { make_marker "$1/defer-next-activation" "$(new_nonce)
"; chmod 755 "$1"; }
setup_both() { local n; n=$(new_nonce); make_marker "$1/defer-next-activation" "$n
"; make_marker "$1/deferred-activation" "$n
"; }
setup_stale_key() { make_marker "$1/defer-next-activation" "$(new_nonce)
"; make_marker "$1/deployed-key-$(new_nonce)" "x
"; }
setup_stale_rotate() { make_marker "$1/defer-next-activation" "$(new_nonce)
"; make_marker "$1/rotate-next-start" "$(new_nonce)
"; }
setup_barrier_only() { make_marker "$1/deferred-activation" "$(new_nonce)
"; }
for kind in bad_nonce short_nonce extra_line no_newline nul_no_lf mode_0644 symlink dir_0755 both stale_key stale_rotate barrier_only; do
  refusal_case "$kind" "setup_$kind" running
  check "defer: refuses ($kind) before touching links, launchd or markers" $?
done
grep -q 'interrupted' "$work/refuse-barrier_only.out"
check "defer: barrier without a request is reported as an interrupted controlled switch" $?

# D12. An audit claim from an earlier campaign does not block a new request.
d12="$work/defer-old-claim"
prepare_case "$d12" hunter2 "$d12/start-script:$old_hash"
ctl=$(make_ctl "$d12"); n12=$(new_nonce)
make_marker "$ctl/rotate-consumed-$(new_nonce)" "$(new_nonce)
"
make_marker "$ctl/defer-next-activation" "$n12
"
rc=$(run_deploy_state "$d12" "$work/defer-old-claim.out" running)
[ "$rc" -eq 0 ] && [ "$(cat "$ctl/deferred-activation" 2>/dev/null)" = "$n12" ]
check "defer: an earlier rotate-consumed-<nonce> audit file is allowed" $?

# D13. DRY_RUN with a valid request: report only -- no disable, bootout,
# pending key or rename.
d13="$work/defer-dry-run"
prepare_case "$d13" hunter2 "$d13/start-script:$old_hash"
ctl=$(make_ctl "$d13"); n13=$(new_nonce)
make_marker "$ctl/defer-next-activation" "$n13
"
rc=$(DEPLOY_DRY_RUN=1 run_deploy_state "$d13" "$work/defer-dry-run.out" running)
[ "$rc" -eq 0 ] && [ ! -s "$d13/calls.log" ] && [ "$(cat "$ctl/defer-next-activation")" = "$n13" ] \
  && [ ! -e "$ctl/deferred-activation" ] && [ "$(ls -A "$ctl")" = defer-next-activation ] \
  && [ "$(cat "$d13/job-state")" = running ] && grep -q "$n13" "$work/defer-dry-run.out" \
  && no_secret_in "$work/defer-dry-run.out"
check "defer: DRY_RUN consumes, writes and controls nothing" $?

# D14. Normal activation is unchanged when the control dir exists but holds
# no defer marker.
d14="$work/defer-none"
prepare_case "$d14" hunter2 "$d14/start-script:$real_hash"
ctl=$(make_ctl "$d14")
rc=$(run_deploy_state "$d14" "$work/defer-none.out" running)
[ "$rc" -eq 0 ] && grep -q 'deploy.unchanged running=1' "$d14/events.log" && [ ! -s "$d14/calls.log" ] \
  && [ -z "$(ls -A "$ctl")" ]
check "defer: no marker -> normal activation, control dir untouched" $?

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
printf 'rotate=%s\n' "${OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS-<unset>}" >> "$ROOT/exec.log"
printf 'injected=%s\n' "${OPENCHAMBER_INJECTED_ENV-<unset>}" >> "$ROOT/exec.log"
EOF
  # Poison stub: openchamber-serve must NOT invoke mcpx health as a startup
  # precondition (mcpx health uses http.requestTimeout=10m and hard
  # OPENCODE_MCPX_DAEMON=0 already prevents competing daemon spawns).
  cat > "$root/mcpx-stub" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$ROOT/mcpx-called.log"
exit 99
EOF
  cat > "$root/opencode-db-guard" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$ROOT/guard.log"
exit 0
EOF
  chmod +x "$root/service-event" "$root/openchamber-stub" "$root/mcpx-stub" "$root/opencode-db-guard"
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
[ ! -e "$present/mcpx-called.log" ] && ! grep -v '^[[:space:]]*#' "$work/start.sh" | grep -q 'mcpx.*health'
check "start: does not block startup on an mcpx health precondition" $?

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

# 4b. One-shot credential rotation (SWITCH-CONTRACT.md step 8). The start
# script claims rotate-next-start atomically just before exec and exports
# OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS=true to that one process; the pinned
# runtime consumes it at boot (runtime.ts:946-947). It must not be listed in
# OPENCHAMBER_INJECTED_ENV, which the foreground CLI deletes first
# (commands-serve.ts:233).
grep -qx 'rotate=<unset>' "$present/exec.log" 2>/dev/null
check "rotate: a normal start exports no rotation flag" $?

inherited="$work/rotate-inherited"
prepare_start "$inherited" hunter2
rc=$(OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS=true run_start "$inherited" "")
[ "$rc" -eq 0 ] && grep -qx 'rotate=<unset>' "$inherited/exec.log"
check "rotate: an inherited flag without a claimed request is dropped" $?

r1="$work/rotate-once"
prepare_start "$r1" hunter2
ctl=$(make_ctl "$r1"); rn=$(new_nonce)
make_marker "$ctl/rotate-next-start" "$rn
"
rc=$(run_start "$r1" "")
[ "$rc" -eq 0 ] && grep -qx 'rotate=true' "$r1/exec.log" \
  && [ ! -e "$ctl/rotate-next-start" ] && [ "$(cat "$ctl/rotate-consumed-$rn" 2>/dev/null)" = "$rn" ]
check "rotate: valid request is claimed as rotate-consumed-<nonce> and exported as true" $?
grep -q "agent.rotate-claimed nonce=$rn" "$r1/events.log" && no_secret_in "$r1/out"
check "rotate: claim is recorded with the nonce only" $?
rc=$(run_start "$r1" "")
[ "$rc" -eq 0 ] && grep -qx 'rotate=<unset>' "$r1/exec.log" && [ -e "$ctl/rotate-consumed-$rn" ]
check "rotate: the next start (launchd retry) does not rotate again" $?

r2="$work/rotate-injected"
prepare_start "$r2" hunter2
ctl=$(make_ctl "$r2"); make_marker "$ctl/rotate-next-start" "$(new_nonce)
"
rc=$(OPENCHAMBER_INJECTED_ENV=FOO,OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS,BAR,OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS run_start "$r2" "")
[ "$rc" -eq 0 ] && grep -qx 'rotate=true' "$r2/exec.log" && grep -qx 'injected=FOO,BAR' "$r2/exec.log"
check "rotate: only the rotation name is stripped from OPENCHAMBER_INJECTED_ENV" $?
r3="$work/rotate-injected-only"
prepare_start "$r3" hunter2
rc=$(OPENCHAMBER_INJECTED_ENV=OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS run_start "$r3" "")
[ "$rc" -eq 0 ] && grep -qx 'injected=<unset>' "$r3/exec.log"
check "rotate: an injected list holding only the rotation name is removed" $?

rotate_refusal() { # $1 name; $2 setup function
  local r="$work/rotate-bad-$1" c
  prepare_start "$r" hunter2
  c=$(make_ctl "$r")
  "$2" "$c" "$r"
  local before
  before=$(cd "$c" && ls -A | sort | tr '\n' ' ')
  rc=$(run_start "$r" "")
  [ "$rc" -eq 1 ] && [ ! -e "$r/exec.log" ] && [ "$(cd "$c" && ls -A | sort | tr '\n' ' ')" = "$before" ] \
    && grep -q 'agent.rotate-refused' "$r/events.log" && grep -q 'refus' "$r/out"
}
rsetup_bad_nonce() { make_marker "$1/rotate-next-start" "XYZ
"; }
rsetup_symlink() { make_marker "$2/elsewhere" "$(new_nonce)
"; ln -s "$2/elsewhere" "$1/rotate-next-start"; }
rsetup_nul_no_lf() { (umask 077 && printf '%s\0' "$(new_nonce)" > "$1/rotate-next-start"); }
rsetup_mode_0644() { make_marker "$1/rotate-next-start" "$(new_nonce)
"; chmod 644 "$1/rotate-next-start"; }
rsetup_claim_exists() { local n; n=$(new_nonce); make_marker "$1/rotate-next-start" "$n
"; make_marker "$1/rotate-consumed-$n" "$n
"; }
for kind in bad_nonce nul_no_lf symlink mode_0644 claim_exists; do
  rotate_refusal "$kind" "rsetup_$kind"
  check "rotate: refuses to start ($kind), request left in place" $?
done

for record in 'FOO,,BAR' 'FOO,bad-name' ',FOO' 'FOO,'; do
  r="$work/rotate-injected-bad-$(printf '%s' "$record" | tr -c 'A-Za-z' _)"
  prepare_start "$r" hunter2
  ctl=$(make_ctl "$r"); rn=$(new_nonce)
  make_marker "$ctl/rotate-next-start" "$rn
"
  rc=$(OPENCHAMBER_INJECTED_ENV="$record" run_start "$r" "")
  [ "$rc" -eq 1 ] && [ ! -e "$r/exec.log" ] && [ "$(cat "$ctl/rotate-next-start" 2>/dev/null)" = "$rn" ] \
    && [ ! -e "$ctl/rotate-consumed-$rn" ] && grep -q 'OPENCHAMBER_INJECTED_ENV' "$r/out"
  check "rotate: malformed OPENCHAMBER_INJECTED_ENV ($record) refuses before the claim" $?
done
r="$work/rotate-injected-bad-normal"
prepare_start "$r" hunter2
rc=$(OPENCHAMBER_INJECTED_ENV='FOO,,bad-name' run_start "$r" "")
[ "$rc" -eq 0 ] && grep -qx 'rotate=<unset>' "$r/exec.log"
check "rotate: a malformed record does not block a normal start (no request)" $?

# 4c. Database start gate wiring: fail closed when guard binary is missing,
# block exec when gate refuses, and run gate BEFORE claiming rotate-next-start
# so a refused start never consumes one-shot credential rotation.
gm="$work/gate-missing"
prepare_start "$gm" hunter2
rm -f "$gm/opencode-db-guard"
rc=$(run_start "$gm" "")
[ "$rc" -eq 1 ] && [ ! -e "$gm/exec.log" ] \
  && grep -q 'agent.db-guard-missing' "$gm/events.log" \
  && grep -q 'opencode-db-guard' "$gm/out"
check "gate: missing opencode-db-guard binary fails closed without exec" $?

gr="$work/gate-refused"
prepare_start "$gr" hunter2
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$ROOT/guard.log"\necho "stub guard: refused" >&2\nexit 1\n' > "$gr/opencode-db-guard"
chmod +x "$gr/opencode-db-guard"
ctl=$(make_ctl "$gr"); rn=$(new_nonce)
make_marker "$ctl/rotate-next-start" "$rn
"
rc=$(run_start "$gr" "")
[ "$rc" -eq 1 ] && [ ! -e "$gr/exec.log" ] \
  && grep -qx 'gate' "$gr/guard.log" \
  && [ "$(cat "$ctl/rotate-next-start" 2>/dev/null)" = "$rn" ] \
  && [ ! -e "$ctl/rotate-consumed-$rn" ]
check "gate: refusing gate blocks exec and leaves rotate-next-start unconsumed" $?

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

# 5c. Server slow past one 90s window -> exits 1 (launchd retries under
# KeepAlive.SuccessfulExit=false); retry once server is ready exits 0 (ends
# job so manual app quit does not reopen).
d_timeout="$work/desk-timeout"
mkdir -p "$d_timeout/home"
make_app "$d_timeout"
rc=$(SERVER_READY_AFTER=never run_desktop "$d_timeout")
[ "$rc" -eq 1 ] && [ ! -e "$d_timeout/open.argv" ] && [ "$(cat "$d_timeout/sleeps" 2>/dev/null)" = 180 ]
check "desktop: exits 1 without opening when server not ready within poll window" $?
grep -Fq "http://127.0.0.1:3000/" "$d_timeout/out" 2>/dev/null \
  && grep -Fq "exiting 1 so launchd retries" "$d_timeout/out" 2>/dev/null
check "desktop: server readiness timeout logs server URL and retryable exit" $?
rm -f "$d_timeout/sleeps" "$d_timeout/curl-calls"
rc=$(SERVER_READY_AFTER=3 HTTP_CODE=401 run_desktop "$d_timeout")
[ "$rc" -eq 0 ] && [ -e "$d_timeout/open.argv" ] \
  && grep -Fxq "OPENCHAMBER_SERVER_URL=http://127.0.0.1:3000" "$d_timeout/open.argv" 2>/dev/null \
  && grep -Fxq "OPENCHAMBER_SKIP_LOCAL_SERVER=1" "$d_timeout/open.argv" 2>/dev/null
check "desktop: retry after slow boot succeeds with exit 0 (ends KeepAlive.SuccessfulExit=false job)" $?

# 5d. App bundle missing -> bounded wait, exits 1 for retry, never calls curl or open.
d_noapp="$work/desk-noapp"
mkdir -p "$d_noapp/home"
rc=$(SERVER_READY_AFTER=1 run_desktop "$d_noapp")
[ "$rc" -eq 1 ] && [ ! -e "$d_noapp/open.argv" ] && [ ! -e "$d_noapp/curl-calls" ] \
  && [ "$(cat "$d_noapp/sleeps" 2>/dev/null)" = 180 ] \
  && grep -Fq "exiting 1 so launchd retries" "$d_noapp/out" 2>/dev/null
check "desktop: missing app bundle exits 1 for launchd retry without calling open" $?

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
