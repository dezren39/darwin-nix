# SPDX-License-Identifier: MIT OR Apache-2.0
#
# OpenChamber as a standing local server, and the desktop app as its client.
#
# Ported from developing-today/code (home/common/default.nix), where the same
# model runs as systemd user units; launchd stands in for systemd here:
#
#   * `openchamber serve --foreground` runs as a launchd agent at login and is
#     kept alive. It manages one OpenCode (`opencode serve`) and adopts the
#     OpenCode a previous OpenChamber left running, so sessions survive an
#     OpenChamber restart or crash. AbandonProcessGroup stops launchd from
#     killing that OpenCode along with OpenChamber; SIGTERM (launchd's stop)
#     drains HTTP and deliberately leaves OpenCode up for the next start.
#
#   * OpenCode is reached through a link, ~/.local/state/openchamber/bin/opencode.
#     A switch that only changes OpenCode re-points the link and sends SIGHUP,
#     and OpenChamber hands its OpenCode over to the new binary in place. A
#     switch that changes OpenChamber itself restarts the agent. Which one
#     happens is decided by comparing the start script's store path with the
#     one recorded at the last deploy (the code repo's "deploy key").
#
#   * The agent's ProgramArguments run stock `/bin/sh -c` on the shared
#     bootstrap `launchd-wait-exec.sh` with `~/.local/state/openchamber/start`
#     as its `$0`: it waits until `start`, its target in `/nix/store`, and any
#     shebang interpreter are executable before `exec`ing `start`. That
#     prevents launchd from failing pre-exec with `EX_CONFIG` (78) and parking
#     the job when `/nix/store` or the deploy link is not yet ready at login,
#     while keeping the plist independent of store paths so activation alone
#     decides between restart, reload, recovery, and nothing.
#
# Differences from the systemd version, because launchd cannot do them:
#   * No socket activation (launchd's socket handoff is not the LISTEN_FDS
#     protocol OpenChamber speaks), so the port is briefly closed during a
#     restart. A reload (the common case) keeps it open.
#   * No self-handoff (OPENCHAMBER_SELF_HANDOFF=0). A self-handoff successor
#     outlives the process launchd tracks; launchd would then see its job exit
#     and, with KeepAlive, start a second server that collides on the port.
#     systemd's MAINPID adoption has no launchd equivalent -- but it is not
#     sufficient there either: with KillMode=process, a predecessor systemd
#     has stopped tracking can survive a stop still holding the
#     socket-activated listen socket, and the next start hands the same
#     socket to a second server (dezren39/darwin-nix#1117, 2026-10-29). The systemd
#     model therefore also reaps leftover servers in its start script
#     (developing-today/code#2465).
#
# A separate login LaunchAgent (`org.nixos.openchamber-desktop`,
# `RunAtLoad = true`, `KeepAlive = { SuccessfulExit = false; }`,
# `ThrottleInterval = 5`) waits for `127.0.0.1:3000` to answer at login and
# opens `/Applications/Nix Apps/OpenChamber.app` once via `/usr/bin/open` with
# explicit `--env` attach-only variables (`OPENCHAMBER_SERVER_URL` and
# `OPENCHAMBER_SKIP_LOCAL_SERVER=1`), so early login does not depend on
# store-backed shell initialization. Non-zero exit retries across slow cold
# boots (e.g. store/daemon becoming ready minutes after GUI login), while exit 0 after
# opening ends the job so quitting the app manually stays quit until the next
# login (or a switch whose `org.nixos.openchamber-desktop` plist changes and
# triggers `RunAtLoad` once). Interactive launches also read the same variables
# from the login shell (`environment.variables` in `configuration.nix`);
# `launchd.user.envVariables` alone is lost at reboot.
{
  config,
  lib,
  pkgs,
  inputs,
  system,
  ...
}:
let
  user = config.system.primaryUser;
  home = config.users.users.${user}.home;
  ocPkgs = inputs.self.packages.${system};
  label = "org.nixos.openchamber";
  desktopLabel = "org.nixos.openchamber-desktop";
  port = 3000;
  serverUrl = "http://127.0.0.1:${toString port}";
  desktopApp = "/Applications/Nix Apps/OpenChamber.app";
  state = "${home}/.local/state/openchamber";

  # Shared stock /bin/sh bootstrap (launchd-wait-exec.sh; configuration.nix
  # uses the same file for skhd, JankyBorders and the APIM proxy). It contains
  # no /nix/store path, so with `${state}/start` as $0 the plist stays the same
  # across switches.
  waitExec = builtins.readFile ./launchd-wait-exec.sh;

  # OpenChamber only, prepended to waitExec in the agent's argv: while a
  # controlled switch (docs/services.md, "Deferred activation") holds either
  # defer marker -- in any form, even malformed -- the agent must not start,
  # including when nix-darwin's launchd step reloads it with `load -w` before
  # Home Manager runs. Shell builtins only, so it works before /nix is up.
  # The other jobs that share waitExec do not consult these markers.
  openchamberGuard = ''
    oc_ctl="${state}/deploy-control"
    for oc_marker in defer-next-activation deferred-activation; do
      if [ -e "$oc_ctl/$oc_marker" ] || [ -L "$oc_ctl/$oc_marker" ]; then
        echo "openchamber-bootstrap: $oc_ctl/$oc_marker exists (controlled switch in progress); not starting OpenChamber" >&2
        exit 1
      fi
    done
  '';

  # Deploy-control marker checks shared by the activation and the start
  # script. Markers are data, never sourced: a real 0700 directory and 0600
  # regular files owned by the user running this ([ -O ]), each holding
  # exactly a 32-character lowercase hex nonce and a newline (33 bytes).
  # Modes come from the first ten characters of `ls -ld`. On failure oc_why
  # says why; oc_ctl_nonce sets oc_nonce on success.
  controlFns = ''
    oc_ctl_perms() {
      local line
      line="$(/bin/ls -ld -- "$1" 2>/dev/null)" || return 1
      printf '%s\n' "''${line:0:10}"
    }
    oc_ctl_dir_ok() {
      if [ -L "$1" ] || [ ! -d "$1" ] || [ ! -O "$1" ]; then
        oc_why="$1 is not a real directory owned by uid $(/usr/bin/id -u)"
        return 1
      fi
      if [ "$(oc_ctl_perms "$1")" != drwx------ ]; then
        oc_why="$1 is not mode 0700"
        return 1
      fi
    }
    oc_ctl_nonce() {
      local size line=""
      oc_nonce=""
      if [ -L "$1" ] || [ ! -f "$1" ] || [ ! -O "$1" ]; then
        oc_why="$1 is not a regular file owned by uid $(/usr/bin/id -u)"
        return 1
      fi
      if [ "$(oc_ctl_perms "$1")" != -rw------- ]; then
        oc_why="$1 is not mode 0600"
        return 1
      fi
      size="$(/usr/bin/wc -c < "$1")"
      # read must succeed: it fails without a terminating newline, and bash
      # drops NUL bytes, so "32 hex + NUL" would otherwise pass as 33 bytes.
      if ! IFS= read -r line < "$1" || [ "$((size))" -ne 33 ] || [[ ! "$line" =~ ^[0-9a-f]{32}$ ]]; then
        oc_why="$1 is not exactly a 32-character lowercase hex nonce and a newline"
        return 1
      fi
      oc_nonce="$line"
    }
  '';

  # Stock /bin/sh login launcher for the OpenChamber desktop client.
  # Each attempt makes up to 180 checks 0.5 s apart, shared between waiting
  # for the app bundle and for the local OpenChamber server to answer HTTP
  # (including 401 when UI password auth is enabled); each HTTP probe is
  # capped by curl at 2 s, so one attempt lasts at most about 7.5 minutes
  # (180 x (0.5 s + 2 s)). It exits 1 on timeout so launchd
  # (`KeepAlive.SuccessfulExit = false`, `ThrottleInterval = 5`) keeps retrying
  # across slow cold boots when `/nix/store` or the Nix daemon takes minutes
  # after GUI login. Once ready, it
  # opens the app once with attach-only variables passed both in the process
  # environment and via `/usr/bin/open --env` and exits 0, ending the job so
  # quitting the app manually stays quit until the next login (or a switch that
  # changes this agent's plist and reloads it once with RunAtLoad).
  desktopLaunchBootstrap = ''
    app='${desktopApp}'
    server_url='${serverUrl}'
    export OPENCHAMBER_SERVER_URL="$server_url"
    export OPENCHAMBER_SKIP_LOCAL_SERVER=1
    waited=0
    while [ ! -x "$app/Contents/MacOS/OpenChamber" ]; do
      if [ "$waited" -eq 0 ]; then
        echo "openchamber-desktop-launch: waiting for $app and $server_url/" >&2
      fi
      if [ "$waited" -ge 180 ]; then
        echo "openchamber-desktop-launch: $app/Contents/MacOS/OpenChamber is not executable after $waited polls; exiting 1 so launchd retries" >&2
        exit 1
      fi
      /bin/sleep 0.5
      waited=$((waited + 1))
    done
    while :; do
      code="$(/usr/bin/curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 "$server_url/" 2>/dev/null || true)"
      case "$code" in
        [1-5][0-9][0-9]) break ;;
      esac
      if [ "$waited" -eq 0 ]; then
        echo "openchamber-desktop-launch: waiting for server $server_url/" >&2
      fi
      if [ "$waited" -ge 180 ]; then
        echo "openchamber-desktop-launch: server $server_url/ did not answer after $waited polls (last http_code=''${code:-none}); exiting 1 so launchd retries" >&2
        exit 1
      fi
      /bin/sleep 0.5
      waited=$((waited + 1))
    done
    if ! /usr/bin/open \
      --env "OPENCHAMBER_SERVER_URL=$server_url" \
      --env "OPENCHAMBER_SKIP_LOCAL_SERVER=1" \
      -a "$app"; then
      echo "openchamber-desktop-launch: /usr/bin/open failed for $app" >&2
      exit 1
    fi
    echo "openchamber-desktop-launch: opened $app attached to $server_url after $waited polls" >&2
  '';

  # What OpenChamber gets as `opencode`: the deploy link, not a store path.
  # Keeps the OpenChamber build independent of the OpenCode build, so a new
  # OpenCode is a reload and not a restart (see above).
  opencodeLink = pkgs.runCommandLocal "opencode-deploy-link" { } ''
    mkdir -p $out/bin
    ln -s ${state}/bin/opencode $out/bin/opencode
  '';
  # Use this flake's package so the aarch64-darwin nodeModulesHash
  # correction in flake.nix is preserved. Calling the raw input here
  # bypassed that override and made this module's activation build use
  # the stale upstream hash (#2229).
  openchamber = ocPkgs.openchamber.override {
    opencode = opencodeLink;
  };
  # The app's bundled opencode-cli is unused while it attaches to the agent's
  # server, but the desktop package still `ln -s`s it into the app bundle at
  # build time (nix/desktop-darwin.nix: opencode-cli/opencode), and nix-darwin's
  # system activation resolves that symlink with rsync --copy-unsafe-links
  # before home-manager's activation has ever pointed opencodeLink's target
  # (${state}/bin/opencode) at anything -- a dangling symlink there aborts the
  # whole `/Applications/Nix Apps` rsync (rsync: "symlink has no referent",
  # exit 23) on any machine where that state link does not already exist, e.g.
  # a first activation or one after `~/.local/state/openchamber` was cleared.
  # The real opencode package is always a real store path, so bundling it
  # instead sidesteps the ordering hazard entirely; which build it is does
  # not matter since the desktop app never runs it.
  openchamber-desktop = inputs.openchamber.packages.${system}.openchamber-desktop.override {
    opencode = ocPkgs.opencode;
  };

  start = pkgs.writeShellScript "openchamber-serve" ''
    # The service event log (dezren39/darwin-nix#670). By its stable profile path:
    # a store path here would make every service-events change restart
    # OpenChamber (see PATH below).
    if [ -x /run/current-system/sw/bin/service-event ]; then
      /run/current-system/sw/bin/service-event openchamber-agent agent.start pid=$$ \
        openchamber=${openchamber} || true
    fi
    # OPENCHAMBER_UI_PASSWORD, from sops (see home-manager.users below):
    # required before OpenChamber will serve a public tunnel. Loopback-only
    # either way, so this is defence in depth, not what keeps it private.
    #
    # sops-nix decrypts it into the per-user temp directory from its own
    # RunAtLoad agent, and after a reboot that can finish after this agent
    # starts: on 2026-11-22 this agent started at 02:40:34 and sops-nix created
    # its secrets directory at 02:40:41. Reading the file only `if [ -r ]`
    # then served the UI with no password, silently, until the next restart.
    # So wait for it, and if it never appears exit instead: KeepAlive retries
    # every ThrottleInterval, so OpenChamber starts once the decrypt lands and
    # never runs without its password. openchamberDeploy refuses the same way
    # (#1438).
    pw="$HOME/.config/openchamber/ui-password"
    waited=0
    while [ ! -r "$pw" ] && [ "$waited" -lt 300 ]; do
      /bin/sleep 0.1
      waited=$((waited + 1))
    done
    if [ ! -r "$pw" ]; then
      echo "openchamber-serve: UI password file $pw is not readable after $waited polls; exiting so launchd retries" >&2
      if [ -x /run/current-system/sw/bin/service-event ]; then
        /run/current-system/sw/bin/service-event openchamber-agent agent.no-ui-password \
          pid=$$ polls="$waited" || true
      fi
      exit 1
    fi
    OPENCHAMBER_UI_PASSWORD="$(< "$pw")"
    export OPENCHAMBER_UI_PASSWORD
    export OPENCODE_BINARY="${state}/bin/opencode"
    export OPENCODE_DB="$HOME/.local/share/opencode/opencode.db"
    # launchctl setenv is lost at reboot. Use the stable client file here,
    # not the generation's store path: a running OpenChamber then follows
    # mcpx config changes without needing an unrelated OpenChamber restart.
    export MCPX_CONFIG="$HOME/.config/mcpx/config.json"
    # Keep launchd (org.nixos.mcpx) as the sole gateway owner regardless of
    # agent start order, even if mcpx is down or `mcpx settings get
    # daemon.autostart` fails/times out (which otherwise falls back to true in
    # opencode dbee52d packages/core/src/tool/plugin/mcpx.ts:86-91,115-132,353-365).
    # With OPENCODE_MCPX_DAEMON=0 set, OpenChamber has no mcpx startup
    # precondition: polling `mcpx health` here is unnecessary and unsafe against
    # a wedged daemon (`mcpx health` runs through `runOp` with
    # `autostart.pingTimeout=2s` and `http.requestTimeout=10m` in
    # developing-today/code 9dd0c95 internal/cli/client.go:257,264,562-567 and
    # internal/defaults/defaults.json:92,224). The UI owns surfacing mcpx
    # unavailability directly.
    export OPENCODE_MCPX_DAEMON=0
    export OPENCHAMBER_SELF_HANDOFF=0
    # OpenChamber's terminals and git run with this PATH, so it is the full
    # system path, with the OpenCode link and the system profile's bin (mcpx,
    # git, openssh) ahead of it. The system profile, not store paths: this
    # script's store path is OpenChamber's deploy key, so naming
    # mcpx/git/openssh by store path restarted OpenChamber, and dropped every
    # client connection, whenever any of them changed (dezren39/darwin-nix#663).
    export PATH="${state}/bin:/run/current-system/sw/bin:${config.environment.systemPath}"
    # Database start gate (opencode-db-protection.nix, 2026-12-15 incident):
    # never start OpenChamber -- and with it a managed `opencode serve` that
    # bootstraps whatever file it finds -- while opencode-db-guard holds a
    # quarantine, or while the database is missing, 0-byte, unreadable,
    # 0-session, or far below its high-water mark. Runs BEFORE claiming any
    # one-shot rotate-next-start request so a refused start never consumes
    # credential rotation. Fails closed if the guard binary is missing.
    # The gate sleeps before exiting so KeepAlive does not spin. By its stable
    # profile path, like service-event above, so guard changes do not change
    # this script (OpenChamber's deploy key).
    if [ ! -x /run/current-system/sw/bin/opencode-db-guard ]; then
      echo "openchamber-serve: refusing to start: /run/current-system/sw/bin/opencode-db-guard is missing or not executable" >&2
      if [ -x /run/current-system/sw/bin/service-event ]; then
        /run/current-system/sw/bin/service-event openchamber-agent agent.db-guard-missing pid=$$ || true
      fi
      exit 1
    fi
    /run/current-system/sw/bin/opencode-db-guard gate || exit 1
    # One-shot managed-credential rotation (docs/services.md, "Deferred
    # activation"). The pinned fork's runtime reads
    # OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS=true once at boot and deletes it
    # (packages/web/server/runtime.ts:946-947); `serve --foreground` first
    # deletes every name listed in OPENCHAMBER_INJECTED_ENV
    # (bin/lib/commands-serve.ts:233) and leaves the flag alone when
    # --rotate-credentials is absent (injected-env.ts:27-38). So: never pass
    # an inherited flag on, strip only that name from the injected record, and
    # export it for this one process only after atomically claiming the
    # controller's rotate-next-start request as rotate-consumed-<nonce>. A
    # later start (a launchd retry) finds no request and does not rotate.
    ${controlFns}
    unset OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS
    injected_orig="''${OPENCHAMBER_INJECTED_ENV-}"
    if [ -n "''${OPENCHAMBER_INJECTED_ENV-}" ]; then
      injected=",$OPENCHAMBER_INJECTED_ENV,"
      while [[ "$injected" == *,OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS,* ]]; do
        injected="''${injected//,OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS,/,}"
      done
      injected="''${injected#,}"
      injected="''${injected%,}"
      if [ -n "$injected" ]; then
        export OPENCHAMBER_INJECTED_ENV="$injected"
      else
        unset OPENCHAMBER_INJECTED_ENV
      fi
    fi
    ctl="${state}/deploy-control"
    rotate="$ctl/rotate-next-start"
    rotate_refused() {
      echo "openchamber-serve: refusing to start: $1; rotation request left in place" >&2
      if [ -x /run/current-system/sw/bin/service-event ]; then
        /run/current-system/sw/bin/service-event openchamber-agent agent.rotate-refused pid=$$ || true
      fi
      exit 1
    }
    if [ -e "$rotate" ] || [ -L "$rotate" ]; then
      oc_ctl_dir_ok "$ctl" || rotate_refused "$oc_why"
      oc_ctl_nonce "$rotate" || rotate_refused "$oc_why"
      # A rotation needs the injected-name record to be a plain list of
      # variable names, so stripping one name above is known to be exact.
      # Normal starts (no request) keep tolerating whatever is there.
      if [ -n "$injected_orig" ] && [[ ! "$injected_orig" =~ ^[A-Za-z_][A-Za-z0-9_]*(,[A-Za-z_][A-Za-z0-9_]*)*$ ]]; then
        rotate_refused "OPENCHAMBER_INJECTED_ENV is not a comma-separated list of variable names"
      fi
      claimed="$ctl/rotate-consumed-$oc_nonce"
      if [ -e "$claimed" ] || [ -L "$claimed" ]; then
        rotate_refused "$claimed already exists"
      fi
      # mv -n never replaces an existing claim; the checks after it confirm
      # the rename really happened before anything is exported.
      if ! /bin/mv -n "$rotate" "$claimed" || [ -e "$rotate" ] || [ -L "$rotate" ] \
        || [ -L "$claimed" ] || [ "$(< "$claimed")" != "$oc_nonce" ]; then
        rotate_refused "could not claim $rotate as $claimed"
      fi
      export OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS=true
      echo "openchamber-serve: claimed rotation request $oc_nonce; this start rotates the managed OpenCode credentials" >&2
      if [ -x /run/current-system/sw/bin/service-event ]; then
        /run/current-system/sw/bin/service-event openchamber-agent agent.rotate-claimed \
          nonce="$oc_nonce" pid=$$ || true
      fi
    fi
    exec ${openchamber}/bin/openchamber serve --foreground \
      --port ${toString port} --host 127.0.0.1
  '';
in
{
  # Global sw/bin/openchamber is NOT this overridden service package. Export
  # immutable restart/replacement identities so the generic switch controller
  # cannot mistake unchanged CLI wrappers for an unchanged running service.
  # Older generations use a strict immutable-artifact comparison instead;
  # missing/ambiguous evidence deliberately requires the reviewed deploy lane.
  environment.etc."darwin-switch-identities.json".text = builtins.toJSON {
    schema = 1;
    servicePackage = toString openchamber;
    startScript = toString start;
    opencodePackage = toString ocPkgs.opencode;
    desktopPackage = toString openchamber-desktop;
    statePath = state;
    deployHash =
      builtins.hashString "sha256"
        config.home-manager.users.${user}.home.activation.openchamberDeploy.data;
    launchdHash = builtins.hashString "sha256" (
      builtins.toJSON config.launchd.user.agents.openchamber.serviceConfig
    );
    desktopLaunchdHash = builtins.hashString "sha256" (
      builtins.toJSON config.launchd.user.agents.openchamber-desktop.serviceConfig
    );
    # Hash the EFFECTIVE secret configuration, not this repo's default source
    # file: host overrides can select a different encrypted input/key/job.
    effectiveSecretHash = builtins.hashString "sha256" (
      builtins.toJSON config.home-manager.users.${user}.sops.secrets.openchamber_ui_password
    );
    sopsLaunchdHash =
      let
        jobs = lib.filterAttrs (
          name: _: lib.hasInfix "sops" name
        ) config.home-manager.users.${user}.launchd.agents;
      in
      assert builtins.attrNames jobs != [ ];
      builtins.hashString "sha256" (builtins.toJSON jobs);
  };

  # nix-darwin links it into /Applications/Nix Apps; mac-app-util adds the
  # Launchpad/Spotlight trampoline. At login, org.nixos.openchamber-desktop
  # opens it once after the server answers, supplying attach-only variables via
  # /usr/bin/open --env; manual launches also inherit them from the login shell
  # (configuration.nix). It attaches as a local (desktop-local) client and
  # starts no server or OpenCode of its own.
  environment.systemPackages = [ openchamber-desktop ];

  launchd.user.agents.openchamber.serviceConfig = {
    Label = label;
    ProgramArguments = [
      "/bin/sh"
      "-c"
      (openchamberGuard + waitExec)
      "${state}/start"
    ];
    EnvironmentVariables.HOME = home;
    RunAtLoad = true;
    KeepAlive = true;
    # If the bootstrap times out waiting for the store or deploy link, or the
    # start script exits waiting for sops-nix, retry every 5 s rather than
    # launchd's default 10.
    ThrottleInterval = 5;
    AbandonProcessGroup = true;
    # OpenChamber drains for up to 10 s on SIGTERM (server/index.js), but
    # launchd's default here is 5 s before SIGKILL, which cut every restart
    # short. OpenCode is unaffected either way (AbandonProcessGroup).
    ExitTimeOut = 15;
    ProcessType = "Interactive";
    StandardOutPath = "${home}/Library/Logs/openchamber.log";
    StandardErrorPath = "${home}/Library/Logs/openchamber.log";
  };

  launchd.user.agents.openchamber-desktop.serviceConfig = {
    Label = desktopLabel;
    ProgramArguments = [
      "/bin/sh"
      "-c"
      desktopLaunchBootstrap
    ];
    EnvironmentVariables = {
      HOME = home;
      OPENCHAMBER_SERVER_URL = serverUrl;
      OPENCHAMBER_SKIP_LOCAL_SERVER = "1";
    };
    RunAtLoad = true;
    KeepAlive = {
      SuccessfulExit = false;
    };
    ThrottleInterval = 5;
    ProcessType = "Interactive";
    StandardOutPath = "${home}/Library/Logs/openchamber-desktop-launch.log";
    StandardErrorPath = "${home}/Library/Logs/openchamber-desktop-launch.log";
  };

  # A function module, so `lib` is home-manager's (lib.hm is not in nix-darwin's).
  home-manager.users.${user} =
    { lib, config, ... }:
    {
      # Decrypted by sops-nix's own launchd agent (org.nix-community.home.sops-nix,
      # RunAtLoad, rebootstrapped on every activation below) straight to the path
      # the start script above reads -- no activation wiring of our own needed for
      # the decrypt itself. The age identity is generated and kept out of the repo
      # (see .sops.yaml's comment); only the encrypted secrets/openchamber.yaml is
      # tracked.
      #
      # Reading the password back (to sign in, or to store it in a password
      # manager): it has no trailing newline, so printing it in zsh leaves a
      # reverse-video `%` after it -- zsh's PROMPT_EOL_MARK for an unterminated
      # line, not part of the password (the stored value ends in neither `%`
      # nor a newline; checked 2026-10-19 after a sign-in only worked with the
      # `%` dropped). Copy it without going through the terminal instead:
      #   sops -d --extract '["openchamber_ui_password"]' secrets/openchamber.yaml | pbcopy
      # The start script reads it with "$(< "$pw")", which keeps every byte
      # except trailing newlines, so a newline added when rotating it is
      # harmless; a stray `%` copied from the terminal is not.
      sops = {
        age.keyFile = "${config.home.homeDirectory}/Library/Application Support/sops/age/keys.txt";
        defaultSopsFile = ./secrets/openchamber.yaml;
        secrets.openchamber_ui_password = {
          path = "${home}/.config/openchamber/ui-password";
          mode = "0600";
        };
      };

      # sops-nix's own activation entry (modules/home-manager/sops.nix) does
      # `launchctl bootout` (tolerated: `&& true`) then `launchctl bootstrap`
      # with no failure tolerance, and no ordering against home-manager's own
      # `setupLaunchAgents` (which is what actually writes
      # ~/Library/LaunchAgents/org.nix-community.home.sops-nix.plist). On a
      # from-scratch activation -- this secret's first one, or any time the
      # plist did not already exist -- bootstrap can run before the plist is
      # on disk and fail with an I/O error, which aborted the whole
      # `darwin-rebuild switch` (exit 5), not just the secret decrypt
      # (nix-community/home-manager#6536 is the same symptom). Override with
      # the ordering and the same `|| true` tolerance bootout already gets:
      # the decrypt itself does not depend on this manual re-bootstrap
      # succeeding, since a first-time agent is already loaded by
      # setupLaunchAgents's own RunAtLoad.
      home.activation.sops-nix = lib.mkForce (
        lib.hm.dag.entryAfter [ "writeBoundary" "setupLaunchAgents" ] (
          let
            domainTarget = "gui/$(/usr/bin/id -u ${config.home.username})";
          in
          ''
            /bin/launchctl bootout ${domainTarget}/org.nix-community.home.sops-nix 2>/dev/null || true
            /bin/launchctl bootstrap ${domainTarget} ${config.home.homeDirectory}/Library/LaunchAgents/org.nix-community.home.sops-nix.plist || true
          ''
        )
      );

      home.activation.openchamberDeploy = lib.hm.dag.entryAfter [ "writeBoundary" "sops-nix" ] ''
        state='${state}'
        uid="$(/usr/bin/id -u)"
        domain="gui/$uid"
        job="$domain/${label}"
        plist="$HOME/Library/LaunchAgents/${label}.plist"
        pw="$HOME/.config/openchamber/ui-password"
        # sops-nix's own activation entry (just above us) only *starts* its
        # launchd agent (RunAtLoad, async); it does not wait for the
        # decrypt to finish. Poll briefly rather than hashing a file that
        # may not exist yet on a from-scratch activation.
        waited=0
        while [ ! -r "$pw" ] && [ "$waited" -lt 50 ]; do
          /bin/sleep 0.1
          waited=$((waited + 1))
        done
        if [ ! -r "$pw" ]; then
          echo "openchamberDeploy: UI password file $pw is not readable after $waited polls; refusing to deploy" >&2
          exit 1
        fi
        # Folds the password's content into the deploy key so a password
        # rotation (secrets/openchamber.yaml changing, with nothing else
        # about OpenChamber touched) gets the same full restart as a new
        # OpenChamber build, instead of silently sitting unread until some
        # unrelated change happens to restart the agent too.
        #
        # The key is only ever compared with $state/deployed. The start link
        # must name the script alone: when the hash was added it was still
        # linked to "$key", i.e. "<script>:<hash>", a file that does not
        # exist, so launchd failed every spawn with exit 78 (EX_CONFIG) and
        # the server stayed down until the link was repaired (2026-10-19).
        script='${start}'
        key="$script:$(/usr/bin/shasum -a 256 "$pw" 2>/dev/null | /usr/bin/awk '{print $1}')"
        target='${ocPkgs.opencode}/bin/opencode'
        previous="$(/usr/bin/readlink "$state/bin/opencode" 2>/dev/null || true)"
        loaded=0
        running=0
        parked=0
        old_pid=""
        print_out=""
        if print_out="$(/bin/launchctl print "$job" 2>/dev/null)"; then
          loaded=1
          if printf '%s\n' "$print_out" | /usr/bin/grep -q 'state = running'; then
            running=1
          fi
          old_pid="$(printf '%s\n' "$print_out" | /usr/bin/awk -F' = ' '/^[[:space:]]*pid = [0-9]+$/ { print $2; exit }')"
          if printf '%s\n' "$print_out" | /usr/bin/grep -Eq 'event triggers|last exit code = 78'; then
            parked=1
          fi
        fi
        # Recorded in the service event log (dezren39/darwin-nix#670): what this
        # switch decided and why. Names which part of the key changed, never
        # the password or its hash.
        event() {
          [[ -v DRY_RUN ]] || ${ocPkgs.service-events}/bin/service-event openchamber-deploy "$@" || true
        }
        # Deferred activation (docs/services.md; the controlled-switch
        # contract). A valid defer-next-activation request in $ctl makes this
        # activation update the links, disable and stop the job, record the
        # pending key and rename the request to the deferred-activation
        # barrier, and nothing else. Anything invalid, stale or unknown in
        # $ctl, or a barrier with no request (an interrupted switch), is
        # refused here, before any link or launchd change.
        ${controlFns}
        ctl="$state/deploy-control"
        request="$ctl/defer-next-activation"
        barrier="$ctl/deferred-activation"
        defer=0
        defer_nonce=""
        defer_refuse() { # $1 cause; $2 detail
          event deploy.defer-refused cause="$1"
          echo "openchamberDeploy: refusing to activate OpenChamber: $2" >&2
          exit 1
        }
        if [ -e "$request" ] || [ -L "$request" ]; then
          oc_ctl_dir_ok "$ctl" || defer_refuse invalid-control-dir "$oc_why"
          oc_ctl_nonce "$request" || defer_refuse invalid-request "$oc_why"
          defer_nonce="$oc_nonce"
          stale=""
          for entry in "$ctl"/* "$ctl"/.[!.]* "$ctl"/..?*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            name="''${entry##*/}"
            if [ "$name" = defer-next-activation ] || [[ "$name" =~ ^rotate-consumed-[0-9a-f]{32}$ ]]; then
              continue
            fi
            stale="$stale $name"
          done
          if [ -n "$stale" ]; then
            defer_refuse stale-markers "$ctl holds stale or unknown entries:$stale"
          fi
          defer=1
        elif [ -e "$barrier" ] || [ -L "$barrier" ]; then
          defer_refuse interrupted "$barrier exists without a defer-next-activation request: an interrupted controlled switch, not a normal activation"
        fi
        run /bin/mkdir -p "$state/bin"
        run /bin/ln -sfn "$target" "$state/bin/opencode"
        run /bin/ln -sfn "$script" "$state/start"
        # Check that $state/start resolves to an executable here so a broken
        # deploy link fails activation loudly instead of looping at runtime.
        if [[ ! -v DRY_RUN ]] && [ ! -x "$state/start" ]; then
          echo "openchamberDeploy: $state/start -> $(/usr/bin/readlink "$state/start") is not an executable; launchd cannot start OpenChamber" >&2
          exit 1
        fi
        # Bounded readiness gate run after every start, restart, or recovery
        # before recording success or updating $state/deployed. Because
        # org.nixos.openchamber execs `/bin/sh -> start -> openchamber serve
        # --foreground` (in-process `startWebUiServer`, commands-serve.ts:221-300),
        # launchd's `state = running` alone only proves the bootstrap shell
        # spawned, and HTTP alone can be answered by an unrelated manual server
        # holding port 3000. Require launchd's tracked job PID (distinct from
        # $exclude_pid on restart) to own TCP LISTEN port 3000 via
        # /usr/sbin/lsof AND http://127.0.0.1:3000/ to answer HTTP (401 counts).
        # Never kill unrelated processes here: fail naming the port owner and
        # leave transition to the deploy operator.
        # Bounds: up to 151 attempts 0.2 s apart. Each attempt runs launchctl
        # print and lsof (local queries with no timeout of their own) and, only
        # when the job PID owns the port, one curl capped at 2 s, so the wait is
        # at least 30 s and at most about 151 x 2.2 s plus the local queries.
        # This is an attempt bound, not a wall-clock deadline.
        wait_for_job_ready() {
          local exclude_pid="''${1:-}"
          if [[ -v DRY_RUN ]]; then
            return 0
          fi
          local waited=0 last_pid=none last_owners=none last_code=none
          local p cur_pid owners owners_csv code
          while :; do
            last_pid=none
            last_owners=none
            last_code=none
            p="$(/bin/launchctl print "$job" 2>/dev/null || true)"
            cur_pid=""
            if printf '%s\n' "$p" | /usr/bin/grep -q 'state = running'; then
              cur_pid="$(printf '%s\n' "$p" | /usr/bin/awk -F' = ' '/^[[:space:]]*pid = [0-9]+$/ { print $2; exit }')"
              if [ -n "$cur_pid" ]; then
                last_pid="$cur_pid"
              fi
            fi
            owners="$(/usr/sbin/lsof -nP -iTCP:${toString port} -sTCP:LISTEN -t 2>/dev/null || true)"
            if [ -n "$owners" ]; then
              owners_csv="$(printf '%s\n' "$owners" | /usr/bin/awk 'NR == 1 { s = $1 } NR > 1 { s = s "," $1 } END { print s }')"
              last_owners="$owners_csv"
            fi
            if [ -n "$cur_pid" ] && [ "$cur_pid" != "$exclude_pid" ] \
              && [ -n "$owners" ] && printf '%s\n' "$owners" | /usr/bin/grep -qx "$cur_pid"; then
              code="$(/usr/bin/curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 '${serverUrl}/' 2>/dev/null || true)"
              if [ -n "$code" ]; then
                last_code="$code"
              fi
              case "$code" in
                [1-5][0-9][0-9]) return 0 ;;
              esac
            fi
            if [ "$waited" -ge 150 ]; then
              echo "openchamberDeploy: $job did not own port ${toString port} and answer HTTP after $waited polls (job_pid=$last_pid, port_${toString port}_owners=$last_owners, http_code=$last_code)" >&2
              return 1
            fi
            /bin/sleep 0.2
            waited=$((waited + 1))
          done
        }
        # Safe bounded recovery for a down, parked, or unloaded job:
        # `launchctl kickstart` hangs on jobs launchd parked after EX_CONFIG
        # (78) on a missing executable (docs/services.md) and fails when the
        # job is unloaded. Booting out (only if loaded), waiting for unload,
        # bootstrapping the installed plist, and verifying port ownership +
        # HTTP readiness handles all three without touching a healthy running job.
        recover_down_job() {
          if [[ ! -v DRY_RUN ]] && [ ! -r "$plist" ]; then
            echo "openchamberDeploy: installed plist $plist is not readable; cannot recover $job" >&2
            return 1
          fi
          if [ "$loaded" = 1 ]; then
            run /bin/launchctl bootout "$job" 2>/dev/null || true
            if [[ ! -v DRY_RUN ]]; then
              waited=0
              while /bin/launchctl print "$job" >/dev/null 2>&1; do
                if [ "$waited" -ge 50 ]; then
                  echo "openchamberDeploy: $job did not unload after bootout ($waited polls)" >&2
                  return 1
                fi
                /bin/sleep 0.1
                waited=$((waited + 1))
              done
            fi
          fi
          if ! run /bin/launchctl bootstrap "$domain" "$plist"; then
            return 1
          fi
          wait_for_job_ready ""
        }
        deployed="$(/bin/cat "$state/deployed" 2>/dev/null || true)"
        if [ -z "$deployed" ]; then
          why=first-deploy
        elif [ "''${deployed%%:*}" != "$script" ]; then
          why=start-script-changed
        else
          why=ui-password-changed
        fi
        if [ "$defer" = 1 ]; then
          # Deferred: the controller starts the new job itself after its own
          # checks, then promotes the pending key to $state/deployed. No
          # start, restart, SIGHUP, readiness gate or success marker here.
          if [[ -v DRY_RUN ]]; then
            echo "openchamberDeploy: dry run: would defer OpenChamber for campaign $defer_nonce (disable and stop $job, write the pending key, rename $request to $barrier)"
          else
            defer_fail() { # $1 cause; $2 detail
              event deploy.defer-failed cause="$1" nonce="$defer_nonce"
              echo "openchamberDeploy: deferred activation failed: $2; $request left in place" >&2
              exit 1
            }
            /bin/launchctl disable "$job" || defer_fail disable "launchctl disable $job failed"
            if /bin/launchctl print "$job" >/dev/null 2>&1; then
              bootout_rc=0
              /bin/launchctl bootout "$job" 2>/dev/null || bootout_rc=$?
              waited=0
              while /bin/launchctl print "$job" >/dev/null 2>&1; do
                if [ "$waited" -ge 50 ]; then
                  defer_fail bootout "$job is still loaded after bootout (exit $bootout_rc, $waited polls)"
                fi
                /bin/sleep 0.1
                waited=$((waited + 1))
              done
              # A loaded job's bootout error is reported even if the job is
              # gone by now: it is not turned into a quiet success.
              if [ "$bootout_rc" -ne 0 ]; then
                defer_fail bootout "launchctl bootout $job exited $bootout_rc"
              fi
            fi
            # The module's own key, never printed: written 0600 beside the
            # request and renamed into place.
            pending="$ctl/deployed-key-$defer_nonce"
            pending_tmp="$ctl/.deployed-key-$defer_nonce.tmp"
            if ! (umask 077 && printf '%s\n' "$key" > "$pending_tmp") \
              || ! /bin/mv -n "$pending_tmp" "$pending" || [ -e "$pending_tmp" ] \
              || [ -L "$pending" ] || [ "$(< "$pending")" != "$key" ]; then
              /bin/rm -f "$pending_tmp"
              defer_fail pending-key "could not write $pending"
            fi
            # Atomic rename in one directory: the request or the barrier
            # exists at every instant, so the bootstrap guard never lapses.
            if ! /bin/mv -n "$request" "$barrier" || [ -e "$request" ] || [ -L "$request" ] \
              || ! oc_ctl_nonce "$barrier" || [ "$oc_nonce" != "$defer_nonce" ]; then
              defer_fail barrier "could not rename $request to $barrier"
            fi
            event deploy.deferred nonce="$defer_nonce"
            echo "openchamberDeploy: OpenChamber deferred for campaign $defer_nonce: links updated, job disabled and stopped, pending key written, nothing started" >&2
          fi
        elif [ "$deployed" != "$key" ]; then
          # New OpenChamber (or start script, or UI password): restart.
          # SIGTERM leaves the managed OpenCode running and the new process
          # adopts it.
          # Only record the deploy (event + marker) after the new job PID
          # owns port 3000 and answers HTTP: writing $state/deployed on a
          # failed start or port conflict made the next activation take the
          # deploy.unchanged branch and never retry (#2000).
          if [ "$running" = 1 ]; then
            start_cmd="/bin/launchctl kickstart -k $job"
            if ! run /bin/launchctl kickstart -k "$job" || ! wait_for_job_ready "$old_pid"; then
              event deploy.start-failed cause="$why" running="$running" \
                previous_script="''${deployed%%:*}" script="$script"
              echo "openchamberDeploy: failed to restart OpenChamber ($start_cmd); deployed marker not updated, will retry on next activation" >&2
              exit 1
            fi
          else
            if ! recover_down_job; then
              event deploy.start-failed cause="$why" running="$running" \
                previous_script="''${deployed%%:*}" script="$script"
              echo "openchamberDeploy: failed to start OpenChamber via bootout/bootstrap ($plist); deployed marker not updated, will retry on next activation" >&2
              exit 1
            fi
          fi
          event deploy.restart cause="$why" running="$running" \
            previous_script="''${deployed%%:*}" script="$script"
          run /bin/sh -c 'printf "%s\n" "$1" > "$2"' _ "$key" "$state/deployed"
        elif [ "$running" = 0 ]; then
          # Same deploy key, but the agent is down, parked, or unloaded:
          # recover through the installed plist rather than recording
          # deploy.unchanged running=0 and leaving the server stopped.
          if [ "$loaded" = 0 ]; then
            recover_why=unloaded
          elif [ "$parked" = 1 ]; then
            recover_why=parked
          else
            recover_why=not-running
          fi
          if ! recover_down_job; then
            event deploy.recover-failed cause="$recover_why" running="$running" script="$script"
            echo "openchamberDeploy: failed to recover down OpenChamber ($recover_why) via bootout/bootstrap ($plist)" >&2
            exit 1
          fi
          event deploy.recover cause="$recover_why" running="$running" script="$script"
        elif [ "$previous" != "$target" ]; then
          # Same OpenChamber, new OpenCode: hand over in place.
          event deploy.opencode-handover cause=opencode-changed previous="$previous" opencode="$target"
          run /bin/launchctl kill SIGHUP "$job"
        else
          event deploy.unchanged running="$running"
        fi
      '';
    };
}
