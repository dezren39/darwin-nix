Canonical: https://github.com/developing-today/code/blob/main/doc/fleet/services.md

# The long-running services: OpenChamber, OpenCode, mcpx

How the three services this flake keeps running are started, replaced on a
switch, checked and debugged on this Mac. This page describes mechanisms, which
change only when the code does. Point-in-time findings, with their dates, are in
[`2026-10-19-reliability-review.md`](2026-10-19-reliability-review.md); the MCP
servers behind mcpx are in [`mcp.md`](mcp.md).

Written 2026-10-19. Upstream file:line references are to the revisions pinned in
`flake.lock` then: developing-today/openchamber `94b7e56f9`, developing-today/opencode
`f9aa962`, developing-today/code (`mcpx-src`) `7274889`.

Note (2026-11-03, #1388): the `mcpx-src` input no longer exists; mcpx
now arrives through the openchamber -> opencode chain. The 2026-10-19
pins above are kept as the record of what this page was written against.

Note (2026-11-25, #1393): on the Linux laptop, the OpenChamber and
mcpx systemd user units no longer need a Home Manager switch to
deploy a new build. Their units exec the stable entrypoints
(`~/.local/state/openchamber/start`, `~/.local/state/mcpx/bin/mcpx`;
contract in developing-today/code#14187 and the canonical page's
"Stable deploy entrypoints" section), and this flake's deploy apps
move a service onto this flake's pinned build through them:

    nix run .#deploy-openchamber
    nix run .#deploy-mcpx

Each validates the target, repoints the entrypoint atomically,
restarts the unit only when the entrypoint moved, health-checks,
and rolls back if the new build does not come up. The unit files
stay Home Manager-owned. This page's switch-based account below is
the Mac's deploy path, which is unchanged.

## What runs

| Service | launchd label | Program | Listens | Logs |
|---|---|---|---|---|
| OpenChamber | `org.nixos.openchamber` (`openchamber.nix`) | Stock `/bin/sh -c` running an OpenChamber-only barrier guard (see [Deferred activation](#deferred-activation)) and then the shared `launchd-wait-exec.sh` with `~/.local/state/openchamber/start` as `$0`: waits for it, its store target and its `#!` interpreter, then `exec`s it | `127.0.0.1:3000` | `~/Library/Logs/openchamber.log` |
| OpenChamber desktop auto-open | `org.nixos.openchamber-desktop` (`openchamber.nix`, `RunAtLoad = true`, `KeepAlive = { SuccessfulExit = false; }`, `ThrottleInterval = 5`) | Stock `/bin/sh -c` launcher that waits for `/Applications/Nix Apps/OpenChamber.app` and `http://127.0.0.1:3000/`, retrying on failure until `/usr/bin/open --env` succeeds and exits `0` | nothing | `~/Library/Logs/openchamber-desktop-launch.log` |
| OpenCode (the one OpenChamber manages) | none: a child of OpenChamber, left running across OpenChamber restarts (`AbandonProcessGroup = true`) | `~/.local/state/openchamber/bin/opencode`, a link to the wrapped fork build | a random `127.0.0.1` port | `~/.local/share/opencode/log/` |
| mcpx | `org.nixos.mcpx` (canonical darwin module, program overridden in `mcpx-agent.nix`) | `/usr/local/libexec/mcpx-user/mcpx`, a root-owned copy of a store wrapper refreshed at activation (fixed path, so macOS lists it as "mcpx"; activation restarts the agent when it or the module's copy changes), that runs `mcpx --config ~/.config/mcpx/config.json stop`, then `exec mcpx daemon --config ~/.config/mcpx/config.json` | a unix socket `~/.local/state/mcpx/daemon-<hash>.sock`, plus a loopback HTTP port | `~/Library/Logs/mcpx.log` (was `/tmp/mcpx.err.log`, emptied at boot), `~/.local/state/mcpx/logs/mcpx-<date>.jsonl` |
| service-monitor | `org.nixos.service-events` (`configuration.nix`) | `service-monitor` from `pkgs/service-events` | nothing | `~/Library/Logs/nix-services/events.jsonl` (see [the service event log](#the-service-event-log)) |

The desktop app (`/Applications/Nix Apps/OpenChamber.app`) is meant to be only a
window onto the server at port 3000. It decides that from
`OPENCHAMBER_SERVER_URL` and `OPENCHAMBER_SKIP_LOCAL_SERVER=1`, which it reads
from its own environment first and fills in from the **login shell's**
environment only when unset (`packages/electron/main.mjs`, `inheritUserShellEnv`,
then `shouldSkipLocalServer`). At login, `org.nixos.openchamber-desktop` waits
until `127.0.0.1:3000` answers HTTP and launches the app via stock
`/usr/bin/open --env` with both variables set explicitly, so login auto-open
does not rely on store-backed shell initialization; `KeepAlive = {
SuccessfulExit = false; }` with `ThrottleInterval = 5` retries across slow cold
boots until the open succeeds with exit `0`, after which launchd ends the job
so quitting the app manually stays quit until the next login (or a switch whose
`org.nixos.openchamber-desktop` plist changes and reloads once with
`RunAtLoad`). For interactive launches (Spotlight, Dock, Finder), both variables
are also set in `environment.variables`; `launchd.user.envVariables` alone is
applied by `launchctl setenv` during activation and is gone after every reboot.
Without them the app runs its own server (`0.0.0.0:<random port>`, reachable from
the LAN) and its own OpenCode beside the agent's. Both OpenChamber servers then
share `~/.config/openchamber/managed-opencode`. Before developing-today-forks/openchamber
`93eecbf7b` they killed each other's OpenCode every 30 minutes; see
[What a deploy does to connections](#what-a-deploy-does-to-connections).
Check which you have: `lsof -nP -a -p $(ps -axo pid=,comm= | awk '/MacOS\/OpenChamber$/ {print $1}') -iTCP -sTCP:LISTEN`
should list nothing.

A second app at `/Applications/OpenChamber.app` (version 2.1.0, installed by hand)
is not managed by nix and goes stale.

Terminal clients use the same managed server: since dezren39/darwin-nix#2558
the default `opencode` CLI attaches to the OpenCode that OpenChamber
manages instead of starting a separate shared service; see
[`opencode-managed-cli.md`](opencode-managed-cli.md). Every OpenCode here opens
the one database `~/.local/share/opencode/opencode.db` (`OPENCODE_DB`, forced by
the wrapper in `flake.nix`).

**Which OpenCode config is live.** `~/.config/opencode` links through
`~/nix/.opencode` and `~/Documents/.opencode` to `~/.opencode`, so every OpenCode
here reads `~/.opencode/opencode.jsonc`. That is a plain file that OpenChamber
owns. Its settings UI and the `opencode.config.set` action rewrite it in place
(a temporary file renamed over the resolved target, `atomic-write.js`), so it
cannot be a home-manager link into the read-only store. The repo's
`opencode-global.jsonc` is the reference, not the live file; `just` recipes
link it only on demand. Change the live file through OpenChamber, which keeps
its comments; OpenCode picks the change up by itself.
v2 still reads v1's `small_model` and turns it into the `title` agent's model
(`packages/core/src/config/normalize.ts`), so a `small_model` left in the live
file makes the premium model write every session title. Leave it out, as the
repo file does, and Copilot titles sessions with its free utility model
(dezren39/darwin-nix#661).

## How a switch reaches each one

`just switch` builds as you, activates as root, then checks the services
(`simple-rebuild.sh`). Inside activation, order matters:

1. **nix-darwin's launchd step** (about line 862 of the activate script):
   for each user agent whose generated plist differs from the installed one, it
   runs `launchctl unload`, copies the new plist and `launchctl load -w`
   (nix-darwin `modules/system/launchd.nix`). Agents that are no longer defined
   are unloaded and their plists deleted.
2. **home-manager** (about line 1100) re-links the files it manages, then runs
   its activation steps in DAG order.

So an agent whose plist changed is restarted *before* home-manager updates its
files. Anything an agent reads from a home-manager link is still the previous
generation's at that moment.

### OpenChamber

Its plist runs stock `/bin/sh -c` on the shared bootstrap `launchd-wait-exec.sh`
with `~/.local/state/openchamber/start` as its `$0`; the bootstrap waits for
`start` (and its `#!` interpreter) to become executable before `exec`ing it, so
nix-darwin almost never restarts it and launchd does not fail pre-exec with
`EX_CONFIG` (78) if `/nix/store` or the link is unavailable at login. A plist
change (as when `ExitTimeOut` or the bootstrap itself changes) restarts it once.
`home.activation.openchamberDeploy` decides on every switch instead:

- The **deploy key** is `<start script store path>:<sha256 of the UI password
  file>`, compared with `~/.local/state/openchamber/deployed`.
- Key changed while running (new OpenChamber, new start script, or new
  password): `launchctl kickstart -k`. OpenChamber restarts and adopts the
  running OpenCode.
- Key changed while down/parked/unloaded, or key unchanged while
  down/parked/unloaded: bounded, checked recovery via `launchctl bootout` (only
  when loaded, waiting for unload) and `launchctl bootstrap` through
  `~/Library/LaunchAgents/org.nixos.openchamber.plist`. This avoids `launchctl
  kickstart` hanging on jobs launchd parked after `EX_CONFIG` (78) and prevents
  a down job from staying stopped behind `deploy.unchanged running=0`.
- After every start, restart, or recovery — before emitting `deploy.restart` /
  `deploy.recover` or writing `~/.local/state/openchamber/deployed` — a bounded
  readiness gate verifies that launchd's tracked job
  `pid` (different from the previous `pid` on restart) owns TCP `LISTEN` port
  `3000` via `/usr/sbin/lsof` (in-process `startWebUiServer`,
  `commands-serve.ts:221-300`) **and** `http://127.0.0.1:3000/` answers HTTP
  (`401` counts as up). If an unrelated process holds port `3000`, activation
  never kills it: it fails naming the job PID and actual port owner so the
  deploy operator handles transition explicitly. The gate is an attempt bound,
  not a wall-clock deadline: up to 151 attempts 0.2 s apart (at least 30 s of
  sleeping), each running `launchctl print` and `lsof` (no timeout of their
  own) and, only once the job PID owns the port, one `curl` capped at 2 s.
- Key unchanged while running and the OpenCode link target changed: `launchctl
  kill SIGHUP`, and OpenChamber hands its OpenCode over to the new binary in
  place.
- Key unchanged while running and OpenCode unchanged: no-op
  (`deploy.unchanged running=1`).
- After linking, it checks that `start` resolves to an executable and fails the
  activation otherwise, so a broken link never reaches runtime silently.

The start script names mcpx, git and openssh through `/run/current-system/sw/bin`,
not their store paths, so updating them no longer changes the deploy key. Before
dezren39/darwin-nix#663 every mcpx update restarted OpenChamber.

### Deferred activation

A controlled switch (an external controller that stops the running services,
activates a built system with `darwin-rebuild activate`, then starts the new
OpenChamber itself) can tell this module to update everything but start
nothing. It talks to the module through marker files in
`~/.local/state/openchamber/deploy-control`: a real directory, mode 0700, owned
by the user; each marker a regular file (not a symlink), mode 0600, owned by
the user, holding exactly a 32-character lowercase hex nonce and a newline. The
contents are data: never sourced, evaluated or printed beyond the nonce.

| Marker | Written by | Meaning |
|---|---|---|
| `defer-next-activation` | controller | defer the next activation |
| `deferred-activation` | activation (atomic rename of the request) | the deferral happened; still a start barrier, not proof the service is up |
| `deployed-key-<nonce>` | activation | the module's deploy key for the new build, mode 0600, never logged; the controller promotes it to `state/deployed` after its own checks |
| `rotate-next-start` | controller | rotate the managed OpenCode credentials on the next start |
| `rotate-consumed-<nonce>` | start script (atomic rename of the request) | audit record that one start claimed the rotation |

- **Bootstrap guard.** The `org.nixos.openchamber` argv runs a guard before the
  shared wait-exec bootstrap: while either `defer-next-activation` or
  `deferred-activation` exists in any form (even empty, a directory or a
  dangling symlink) it exits 1 without starting anything. It uses shell
  builtins only. This also covers nix-darwin's launchd step, whose `load -w`
  re-enables and starts a changed agent before Home Manager runs. skhd,
  JankyBorders and the APIM proxy use the shared bootstrap without the guard.
- **Activation with a valid request**: refuses first (exit 1, `deploy.defer-refused`,
  no link or launchd change) if the directory or the request is invalid, if
  the directory holds anything other than the request and earlier
  `rotate-consumed-<nonce>` files (a barrier, a pending key, a rotation request
  or a temporary file all count as stale), or, with no request, if a barrier
  exists (an interrupted switch). Otherwise it updates `state/start` and
  `state/bin/opencode` as usual, runs `launchctl disable`, boots the job out if
  it is loaded and waits (bounded) for it to unload, writes
  `deployed-key-<nonce>`, renames the request to `deferred-activation` (the
  request or the barrier exists at every instant), and records
  `deploy.deferred nonce=<nonce>`. It does not start or restart the job, send
  SIGHUP, run the readiness gate, or write `state/deployed`. A failure in any of
  those steps records `deploy.defer-failed` and leaves the request in place.
  Under `DRY_RUN` it only reports what it would do.
  - The unload wait is short (50 checks 0.1 s apart, about 5 s) because the
    controller is expected to have stopped OpenChamber already; a job that
    takes longer to exit makes the deferral fail safe (request kept, nothing
    started), as does a non-zero `launchctl bootout` exit.
  - A failure after `deployed-key-<nonce>` was written leaves that file
    behind, and the next deferral refuses it as stale. Before retrying, the
    operator must inspect the control directory and remove or promote that
    key deliberately; do not simply rerun the activation.
- **Without a request or barrier** activation is unchanged.
- **Rotation.** The pinned fork's runtime reads
  `OPENCHAMBER_ROTATE_MANAGED_CREDENTIALS=true` once at boot and deletes it
  (`packages/web/server/runtime.ts:946-947`); `serve --foreground` first
  deletes every name listed in `OPENCHAMBER_INJECTED_ENV`
  (`bin/lib/commands-serve.ts:233`). The start script therefore unsets any
  inherited flag, strips only that name from `OPENCHAMBER_INJECTED_ENV`, and,
  just before `exec`, renames a valid `rotate-next-start` to
  `rotate-consumed-<nonce>` (never over an existing claim, verified after the
  rename) and exports the flag to that one process (`agent.rotate-claimed`).
  An invalid request, one whose claim already exists, or a malformed
  `OPENCHAMBER_INJECTED_ENV` makes the start exit 1 with the request left in
  place (`agent.rotate-refused`). A later start finds no request and does not
  rotate.

### OpenCode (handover)

When OpenChamber starts or reloads, it decides between adopting the recorded
OpenCode and handing over to a new one, using the managed store
`~/.config/openchamber/managed-opencode/store.json`: one document
`{ schema_version: 2, generations: [...], handoffs: [...] }`. Each generation
records `generation_id`, `pid`, `port`, `binary`, `args`, `fingerprint`,
`state` (`starting`, `active`, `draining`, `closed`), the launch credentials
(`password`, `agent_tool_token`) and `instance_dir`; closing a generation
scrubs its credentials. `state.json` (and `draining.json`) are the retired v1
files, read only once to migrate an older installation into the store
(`managed-opencode-state.js` in the pinned fork). On a handover it starts the
new OpenCode on its own port, sends new work there once it is healthy, and lets
the old one finish running turns and event streams for up to 30 minutes
(`DEFAULT_OPENCODE_DRAIN_GRACE_MS`, `draining-opencode.js`). If the new one
fails its health check, the old one keeps serving.

`openchamber.log` records why: `managed launch: handoff (binary-changed)`,
`handoff (config-refresh)` (OpenChamber rewrote OpenCode's config, for example
after model routes were saved) and `start (no-state)`.

### mcpx

- **The daemon's config** is `~/.config/mcpx/config.json`, the same path
  every client names: `mcpx-agent.nix` overrides the canonical module's agent
  program (`/usr/local/libexec/mcpx-user/mcpx`) to run on it, because mcpx keys
  its socket on the config path **as given**, not its content and not its
  symlink target. Measured 2026-11-22 against a daemon started on the module's
  store file: `--config <store path>` reached it; `--config <symlink to the
  same store path>` and `--config ~/.config/mcpx/config.json` (same bytes) did
  not. The check `mcpx-client-config-path` pins both the rule (against the real
  binary) and this host's paths.
- **The file** is a real file written by `home.activation.mcpxConfig`
  (`homeUser.nix`), replaced when its content differs. A running daemon picks a
  change up in place (`daemon.watchConfig`, polled each `daemon.reapInterval`,
  30 s).
- **Restarts:** the module still installs its own wrapper copy, and its
  restart marker (set whenever the mcpx build or the rendered config changes,
  and by `mcpx-agent.nix` when its own wrapper changes) restarts the agent in
  postActivation. There is no in-place upgrade on macOS (see below).
- **`MCPX_CONFIG`** names the same path in launchd, login shells
  (`environment.variables`; `launchctl setenv` is gone after a reboot) and
  OpenChamber's start script.

### At login

`org.nixos.openchamber`, `org.nixos.mcpx`, and `org.nixos.openchamber-desktop`
are user LaunchAgents (`RunAtLoad`), so they start when the user logs in, not at
boot before login; with FileVault on, the first login is also the unlock.
launchd does not order agents, and `/nix/store` or deploy links can briefly be
unavailable right at login. When launchd execs a program it cannot reach, it
fails with `EX_CONFIG` (78) before any code runs and parks the job:

- **Shared bootstrap `launchd-wait-exec.sh`.** `org.nixos.openchamber`,
  `org.nixos.skhd`, `org.nixos.jankyborders` and
  `org.nixos.cai-claude-apim-proxy` (all `KeepAlive = true`) run
  `/bin/sh -c <launchd-wait-exec.sh> PROGRAM ARG...`: stock `/bin/sh` gets the
  original program as `$0` and its arguments as `"$@"`, waits until the
  program is an executable file and, when its first two bytes are `#!`, until
  the interpreter it names is executable, then `exec`s the original argv
  unchanged. It makes up to 120 checks 0.5 s apart (about 60 s; each check is
  a stat plus, for a script, `/usr/bin/head -c 2` and one line read), then
  exits 1 (never 78) so `KeepAlive` retries instead of parking the job. The
  bootstrap holds no store path; the program path stays in the plist as an
  argument. `configuration.nix` writes the prefix inline for the APIM proxy
  and adds it with `lib.mkBefore` in front of nix-darwin's own skhd and
  JankyBorders `ProgramArguments`, so their binaries and flags are unchanged.
  It checks only the program and its interpreter, not libraries or programs
  they start later, which live on the same `/nix` volume.
- `org.nixos.openchamber` uses `ThrottleInterval = 5`, so a timed-out
  bootstrap retries every 5 s.
- Inside `openchamber-serve`, the UI password wait (sops-nix, up to 300 x 0.1 s)
  is fatal (`exit 1` and `agent.no-ui-password`) so OpenChamber never serves
  without a password.
- `openchamber-serve` exports `OPENCODE_MCPX_DAEMON=0` so launchd solely owns
  the mcpx gateway regardless of agent start order, with no `mcpx health`
  startup precondition (avoiding `mcpx health`'s `autostart.pingTimeout = 2s`
  and `http.requestTimeout = 10m` blocking startup against a wedged daemon).
  OpenChamber starts even if mcpx is down, and the UI surfaces mcpx
  unavailability directly.
- `org.nixos.openchamber-desktop` (`RunAtLoad = true`,
  `KeepAlive = { SuccessfulExit = false; }`, `ThrottleInterval = 5`) starts via
  stock `/bin/sh`; each attempt makes up to 180 checks 0.5 s apart for
  `/Applications/Nix Apps/OpenChamber.app/Contents/MacOS/OpenChamber` and an
  HTTP response from `http://127.0.0.1:3000/` (any status, including `401`;
  each probe capped by curl at 2 s, so an attempt lasts at most about 7.5
  minutes), then exits `1` so launchd retries across slower cold boots (e.g. store/daemon
  becoming ready minutes after GUI login). Once ready it opens the app via
  `/usr/bin/open --env` with `OPENCHAMBER_SERVER_URL` and
  `OPENCHAMBER_SKIP_LOCAL_SERVER=1` and exits `0`, ending the job so quitting
  the app manually stays quit until the next login (or a switch whose
  `org.nixos.openchamber-desktop` plist changes and triggers `RunAtLoad` once).

## Only one of each

- **mcpx.** Only the launchd agent should run a daemon for the user config.
  - `daemon.autostart = false` in `mcpx.config.nix`. With it on, any command
    that found no daemon started a detached one (`daemon --detached --idle-exit
    4h`) that could hold the socket for hours. Now such a command fails with
    "disabled by daemon.autostart" and works again once the agent is up. It is a
    client setting, read by every CLI from the user config. A project
    `.mcpx.json` could turn it back on; there are none today.
  - The OpenCode fork's mcpx plugin checks `OPENCODE_MCPX_DAEMON` first
    (`daemonAutostartEnabled`, `packages/core/src/tool/plugin/mcpx.ts:86-91,353`
    at opencode `dbee52d`) and then queries `mcpx settings get daemon.autostart`
    (`mcpxDaemonAutostart`, `:115-132,362`). Caveat: when `mcpx settings get
    daemon.autostart` fails, times out (5 s), or prints an unparseable answer,
    `mcpxDaemonAutostart` falls back to `true` (allowing autostart).
    `openchamber-serve` therefore exports `OPENCODE_MCPX_DAEMON=0` so launchd
    (`org.nixos.mcpx`) remains the sole gateway owner even while mcpx is down or
    `mcpx settings` fails.
  - So the agent's wrapper stops whatever answers on its socket before starting.
    launchd never runs two copies of one job, so that process is a stray.
  - A daemon that finds its socket held exits 1, "a daemon is already
    listening", and launchd respawns it every 10 s. That is the loop of
    2026-10-19.
- **OpenChamber** refuses to start when port 3000 is taken.
- **OpenCode.** OpenChamber manages exactly one OpenCode and adopts it across
  restarts. A stray OpenCode is not cleaned up by anything.

## Shutdown and launchd's exit timeout

launchd gives these agents 5 s between SIGTERM and SIGKILL by default
(`launchctl print` shows `exit timeout = 5`). That was shorter than both stops,
so both are now set explicitly:

| Agent | Stop takes up to | `ExitTimeOut` |
|---|---|---|
| mcpx | 10 s: HTTP drain (`http.shutdownGrace`, 5 s) and MCP server shutdown, both inside `limits.execDrainTimeout` (10 s; `stopServing`, `internal/daemon/server.go`) | 20 |
| OpenChamber | 10 s (`SHUTDOWN_TIMEOUT`, `packages/web/server/index.js:185`); OpenCode is left running | 15 |

## Graceful replacement, and how developing-today/code does it with systemd

| Service | When a switch changes it | Graceful here? |
|---|---|---|
| OpenCode | Handover through OpenChamber (above) | Yes, running turns finish |
| OpenChamber | Restarted; it adopts the running OpenCode | Partly. Sessions survive. Browser, desktop and terminal connections drop, and port 3000 is closed for about 10 s |
| mcpx | Restarted; every MCP server process restarts | No. Stateful servers, such as browser sessions, are lost. Config-only changes are reloaded in place |

developing-today/code's home-manager config (`home/common/default.nix`) runs the
same services as systemd user units. A review of it on 2026-10-19 (not
re-checked line by line since) found these differences:

| Mechanism there | What it buys | Here |
|---|---|---|
| `openchamber.socket` (socket activation; OpenChamber reads `LISTEN_FDS`) | Port 3000 stays open across restarts; connections wait instead of being refused | Absent. launchd's `Sockets` would need a small shim that calls `launch_activate_socket` and passes the fd as `LISTEN_FDS`. Not built |
| mcpx `Type=notify`, `NotifyAccess=all`; `ExecReload` runs `mcpx upgrade` | New binary with no dropped call: sockets, connections and MCP server processes are passed to a successor that takes over systemd's main PID | Not possible as is. launchd cannot adopt a new main PID, and the handover code reads Linux's `/proc/<pid>/stat` (`mcpclient/handoff.go`). On macOS all 12 takeover tests fail (7 on `/proc`, 5 "takeover: EOF"). See `flake.nix` |
| `X-RestartIfChanged=false` plus a deploy key for mcpx | A switch touches mcpx only when its binary or environment changed | Partly: a plist change restarts it; config changes reload in place |
| OpenChamber self-handoff (SIGURG) | OpenChamber restart with no gap | Off (`OPENCHAMBER_SELF_HANDOFF=0`): the successor would outlive the pid launchd tracks, and KeepAlive would start a second server |
| `KillMode=process` | Stopping OpenChamber leaves OpenCode running | Same, via `AbandonProcessGroup = true` |
| Deploy key for OpenChamber (restart vs reload vs nothing) | — | Same pattern; here it also covers the UI password |

A truly graceful mcpx upgrade on macOS needs work in developing-today/code. Replace
the `/proc` start-time check (for example with `sysctl kern.proc.pid`), then make
an exec-in-place upgrade keep the sockets and server pipes so launchd's pid
survives.

## The post-switch health check

`check_services` in `simple-rebuild.sh` runs last in `phase_activate`, after the
generation is recorded. For each entry in `health_services`, the agent must keep
the same pid across two samples 3 s apart, and its check must pass:

- `org.nixos.openchamber`: `http://127.0.0.1:3000/` answers with any status. 401
  counts as up, since the UI password is required.
- `org.nixos.mcpx`: `cd ~ && mcpx ls` exits 0. With autostart off this succeeds
  only if a daemon is on the socket the CLI computes, so a daemon on a stale
  socket fails it.

All agents share `HEALTH_TIMEOUT` seconds (default 60). On failure it prints
launchd's state, program and last exit code plus the tail of the agent's stderr
log, and `just switch` exits non-zero. Rollbacks skip it. One-shot agents
(`KeepAlive = false`, such as colima) do not belong in the list.

A passing `just build` tests none of this. Activation scripts, launchd agents and
this check only run on `just switch`, which needs sudo and the user.

## What a deploy does to connections

Investigated 2026-10-22 (dezren39/darwin-nix#670) from `~/Library/Logs/OpenChamber/main.log`,
`~/Library/Logs/openchamber.log`, `~/.local/share/opencode/log/opencode.log` and
the process table.

- **Two services, not one.**
  - The boot service is the launchd agent `org.nixos.openchamber` (RunAtLoad,
    KeepAlive): `openchamber serve` on `127.0.0.1:3000`, plus the OpenCode it
    manages.
  - The desktop app should only be a window onto it. But when it starts without
    `OPENCHAMBER_SKIP_LOCAL_SERVER`, it runs a second OpenChamber server inside
    the app, with its own OpenCode, and the UI uses that one. This is what
    happened from the 2026-10-21 reboot onward, because the variable was only in
    `launchctl setenv`.
- **A deploy replaces the boot service only when its deploy key changes:** a new
  OpenChamber, a new start script, or a new UI password, through `launchctl
  kickstart -k`.
  - Before #663, every mcpx, git or openssh update counted as a new start script.
  - A new OpenCode alone is handed over in place (SIGHUP).
  - A changed plist restarts the agent from nix-darwin's launchd step, which
    runs before home-manager.
  - The desktop app is never restarted by a switch. Its bundle in
    `/Applications/Nix Apps` is replaced underneath it.
- **What dropped the connections:**
  - Mostly not the deploys. The two servers shared
    `~/.config/openchamber/managed-opencode`. Each read the other's OpenCode as
    its own predecessor, logged `handoff (binary-changed)` because their
    binaries differ, and drained it 30 minutes later.
  - The other server's health check then saw its OpenCode exit (exit 130) and
    started a new one, and the cycle repeated.
  - Every hour at about :15, the desktop app's OpenCode was stopped with its
    busy sessions in it: 6 at 12:15 on 2026-10-22. For about 5 s every request
    failed with `ECONNREFUSED`.
- **Why they did not resume:** the turns running in that OpenCode were
  interrupted ("shutdown ended with sessions or requests still running;
  interrupting them"), not paused. The clients reconnected to the new OpenCode
  within seconds, but the work in flight was gone.
- **Fixes:**
  - The login-shell variables (`configuration.nix`), so the app attaches to the
    agent.
  - developing-today-forks/openchamber `93eecbf7b` and follow-ups (pinned here from
    `b4c7ec9`): a server never adopts, hands over from or drains an OpenCode
    another live server owns.
  - #663: mcpx updates no longer restart OpenChamber.
- **Separately, every idle event stream was reopened every 10.25 s.**
  OpenChamber's 10 s stall window was shorter than OpenCode's 15 s heartbeat.
  This is the `[PushWatcher] connected` line that made up about 80% of both logs
  (#668).

## Protecting the OpenCode database

On 2026-12-14 the live `~/.local/share/opencode/opencode.db` (29 GB) was
corrupted at 20:50 when a second opencode process opened it while
OpenChamber's managed server was writing. Nothing noticed for two hours; a
restart at 22:40 came up on a blank file, OpenChamber then purged its search
index, and the only surviving copy was a 10:37 deploy backup. The layers in
`opencode-db-protection.nix` each close one gap:

| Layer | Job / where | Protects against |
|---|---|---|
| Detector | `org.nixos.opencode-db-guard-watch`, every 5 min (`opencode-db-guard check`) | silent corruption: new `malformed` / `not a database` / `disk I/O error` log lines, an unreadable or missing file, the session count collapsing below its high-water mark |
| Preserve + freeze | same, on incident | the damaged file being overwritten: APFS clone of db/-wal/-shm/owner.json into `backup/incident-<ts>/`, APFS snapshot, Litestream and OpenChamber stopped (a final WAL checkpoint is the suspected way the file went blank), `QUARANTINE` written, notification + Lead Teams message |
| Single owner | same, every run | two writers: a holder running `opencode serve --service` is terminated; a second server or unknown holder raises an alert |
| Start gate | OpenChamber start script and the Litestream job (`opencode-db-guard gate`) | a server bootstrapping a blank schema over lost data: no start while quarantined or while the database is missing or far below its mark |
| Litestream | `org.nixos.opencode-litestream`, continuous | losing hours of work: every transaction streamed to OneDrive (`opencode-backup/litestream`), 7 days of history, restore to any second |
| Hourly proven backup | `org.nixos.opencode-db-backup-hourly` | logical damage (bad prune, migration, wipe): `opencode-db-backup.sh` with its content proof, newest 6 kept; skipped during an incident or with < 20 GiB free |
| APFS snapshots | `org.nixos.apfs-snapshot-hourly` | anything else on the Data volume (Teams bridge state, configs); macOS purges them after ~24 h |
| Offsite export | `org.nixos.opencode-db-offsite`, every 6 h | this disk failing: newest proven backup + small state dirs, zstd-verified, to OneDrive `opencode-backup/{db,state}`, newest 28 kept |

### When the guard fires

1. Don't restart anything. The incident directory named in the alert holds the
   damaged files as they were at detection; `~/Library/Logs/opencode-db-guard-watch.log`
   says why.
2. `opencode-db-guard status` shows health, the high-water mark and the newest
   proven backup.
3. Recover, best source first:
   - Litestream, to just before the damage (time in the alert):
     `opencode-litestream restore -timestamp 2026-12-14T20:50:00-06:00 -o /tmp/restored.db ~/.local/share/opencode/opencode.db`
     (`opencode-litestream ltx ~/.local/share/opencode/opencode.db` lists what is available)
     then check it (`sqlite3 /tmp/restored.db 'pragma quick_check; select count(*) from session_v2'`).
   - The newest `backup/YYYYMMDDTHHMMSS/` (hourly, proven).
   - `sqlite3 <incident>/opencode.db .recover` on the preserved damaged copy.
   - The OneDrive `opencode-backup/db/*.tar.zst` exports.
4. With OpenChamber stopped, move the bad file aside (never delete it), put the
   restored one in place, then `opencode-db-guard release --reason '...'`.
   OpenChamber starts on its next KeepAlive retry.

After a deliberate bulk delete (`opencode session delete`, prune), the session
count falls below the mark and the guard would call it an incident; run
`opencode-db-guard accept --reason '...'` right after.

## The service event log

`~/Library/Logs/nix-services/events.jsonl`, one JSON object per line, written by
the `org.nixos.service-events` agent (`pkgs/service-events/monitor.py`, sampling
every 5 s) and by `service-event` calls in scripts. Read it with `just
service-events` (the last 50) or `just service-events 500`. It records names,
pids, ports, exit codes and store paths, never secrets.

| source | event | means |
|---|---|---|
| service-monitor | `monitor.start` | the monitor started (`interval_s`, `pid`) |
| service-monitor | `monitor.error` | a sampling tick failed (`error`, the exception representation truncated to 300 characters) |
| service-monitor | `service.start`, `service.exit` | a watched launchd job got a new pid or lost one (`label`, `pid`, `previous_pid`, `last_exit_status`) |
| service-monitor | `service.running`, `process.running` | what was already running when the monitor started |
| service-monitor | `process.start`, `process.exit` | an OpenChamber server (`openchamber-server`, `openchamber-desktop`, `openchamber-dev`), an `opencode` or `opencode-service`, or an `mcpx-daemon` started or exited, with its parent's role |
| service-monitor | `conn.drop` | a server exited while clients were connected (`count`, `ports`, `cause: server-exit`) |
| service-monitor | `conn.reconnect` | a replacement (same role, same parent) took new connections after a drop (`gap_s`) |
| service-monitor | `conn.close` | connections open 30 s or longer (streams, sockets) closed while the server stayed up |
| service-monitor | `conn.stats` | every 5 minutes per server: connections opened and closed |
| service-monitor | `log.rotate` | an agent log passed 20 MB and was rotated (copy, then truncate; 3 kept) |
| rebuild | `switch.begin`, `switch.activated`, `switch.fail`, `switch.incomplete`, `switch.recorded` | a `just switch`. Activation output goes to `~/Library/Logs/nix-services/switch-<time>.log`; `switch.incomplete` means `/run/current-system` did not move (#656) |
| openchamber-deploy | `deploy.restart`, `deploy.start-failed`, `deploy.recover`, `deploy.recover-failed`, `deploy.opencode-handover`, `deploy.unchanged` | what the switch decided for OpenChamber, with `cause` (`first-deploy`, `start-script-changed`, `ui-password-changed`, `opencode-changed`, or for down-job recovery `not-running`, `parked`, `unloaded`); `deploy.start-failed` means the start failed, the deployed marker was not updated, and the next activation retries |
| openchamber-deploy | `deploy.deferred`, `deploy.defer-refused`, `deploy.defer-failed` | a [deferred activation](#deferred-activation) completed (`nonce`), was refused before any change (`cause`: `invalid-control-dir`, `invalid-request`, `stale-markers`, `interrupted`), or failed part-way with the request left in place (`cause`: `disable`, `bootout`, `pending-key`, `barrier`) |
| openchamber-agent, mcpx-agent | `agent.start`, `agent.no-ui-password` | the agent's start script ran (`pid`, store path), or exited waiting for sops-nix UI password |
| openchamber-agent | `agent.rotate-claimed`, `agent.rotate-refused` | the start script claimed a credential-rotation request (`nonce`), or refused to start because the request was invalid or already claimed, or `OPENCHAMBER_INJECTED_ENV` was malformed |

Limits:
- It samples, so a connection shorter than about 5 s may never be seen.
- It cannot see inside a connection. Whether a client re-subscribed is in the
  apps' own logs.
- It starts with the first switch that includes it.

## Debugging

- **Monitor health:** in `just service-events 500`, frequent `monitor.start`
  events with different `pid` values can indicate a restart loop. Repeated
  `monitor.error` events indicate failing sampling ticks; inspect their `error`
  values even if the monitor process is still running.
- **Read launchd's view first:** `launchctl print gui/$(id -u)/<label>` (state,
  program, runs, last exit code), then the agent's stderr log, then the app's log.
- **Exit 78 (`EX_CONFIG`) and nothing new in the app log:** launchd could not run
  the program, usually because the path in `program =` does not exist. launchd then
  parks the job until the file appears (an `event triggers … Executable` block in
  the print), and `launchctl kickstart` hangs. Fix the path, then `launchctl
  bootout gui/$(id -u)/<label>` and `launchctl bootstrap gui/$(id -u)
  ~/Library/LaunchAgents/<label>.plist`.
- **mcpx exiting 1 every ~10 s with "a daemon is already listening on …sock":**
  another process holds the socket. `lsof -t <socket>` shows it. `cd ~ && mcpx
  stop`, then `launchctl kickstart gui/$(id -u)/org.nixos.mcpx`. After the
  wrapper change the next agent start clears it by itself.
- **The CLI says no daemon while the agent is running:** the agent is on a
  different socket than the CLI computes. Compare `lsof -p <agent pid> | grep
  sock` with the name the CLI reports (`mcpx status`). `mcpx status` exits 0 even
  with no daemon; `mcpx ls` does not.
- **OpenChamber "Unreachable" / connection refused on 3000:** the agent is not
  running; start with `launchctl print`. 401s are the UI password, not a fault.
- **Sessions interrupted, or "OpenCode restarted while a response was still
  running":** `just service-events 500` and look for `process.exit` of `opencode`
  next to `conn.drop`. Then check that the desktop app runs no server of its own
  ([What runs](#what-runs)).
- **A switch that did not finish:** the newest
  `~/Library/Logs/nix-services/switch-*.log` has the activation's output. It ends
  where activation stopped.

## Credentials these services hold

- **OpenChamber UI password:** sops (`secrets/openchamber.yaml`), decrypted by
  sops-nix to `~/.config/openchamber/ui-password`. It is required before
  OpenChamber will serve a public tunnel, and every client signs in once. It has
  no trailing newline, so zsh prints a `%` after it; copy it with `sops -d
  --extract '["openchamber_ui_password"]' secrets/openchamber.yaml | pbcopy`.
  Changing it restarts OpenChamber (deploy key).
- **Managed OpenCode password and OpenChamber's agent tool token:** in the
  active generation of `~/.config/openchamber/managed-opencode/store.json`
  ([OpenCode (handover)](#opencode-handover)). The server only listens on
  loopback, and the token is only accepted from same-machine addresses
  (`agent-tool/runtime.js`). Both are **reused** across OpenChamber restarts on
  purpose, so the running OpenCode can be adopted
  (`ensureLocalOpenCodeServerPassword({ reusePassword })` in
  `auth-state-runtime.js`; `createChildEnv({ reuseToken })` in
  `agent-tool/runtime.js`). A restart does not rotate them.
  - To rotate them on the running agent, with the operator's approval to
    interrupt running turns: `openchamber rotate-credentials --port 3000`. For
    this foreground instance it stops the server, and launchd (`KeepAlive`)
    starts it again with fresh credentials
    (`bin/lib/commands-lifecycle.ts:580-706` in the pinned fork). It rotates
    nothing when no instance is running ("No running OpenChamber instances"),
    so it cannot rotate a stopped agent.
  - During a controlled switch, rotation goes through the
    [deferred activation](#deferred-activation) markers (`rotate-next-start`)
    instead.
  - Do not delete or edit the store, or the retired `state.json`, by hand.
    Never print either file. Read only its key names.
