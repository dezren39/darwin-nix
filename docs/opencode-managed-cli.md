# OpenCode Managed CLI Single-Server Attach (`opencode-managed-cli.mjs`)

## Why this wrapper exists

On this host, OpenChamber owns the single standing OpenCode server
(`opencode serve --hostname 127.0.0.1 --port <ephemeral>`), recording its live
generation in `~/.config/openchamber/managed-opencode/store.json` (`schema_version: 2`).
Both OpenChamber and the installed `opencode` CLI share the forced SQLite database
`~/.local/share/opencode/opencode.db` (`flake.nix`, `opencode` package wrapper).

In installed OpenCode `dbee52db7c3544ad5f54e4e4854ea8d36ea4bc34`:

1. `packages/cli/src/env.ts:10-13` and `packages/cli/src/services/server-connection.ts:27-63`
   recognize `OPENCODE_PASSWORD` (fallback `OPENCODE_SERVER_PASSWORD`) for Basic auth,
   but recognize **no** server-URL environment variable — explicit attachment is `--server <url>` only.
2. Any bare server-connecting CLI invocation (for example `opencode api get /api/info`)
   falls through to `Service.ensure()` (`packages/client/src/effect/service.ts:52-130`),
   which spawns a competing `.opencode-wrapped serve --service` bound to `:13420`
   (`~/.local/state/opencode/service-prod.json`).
3. Because `mode === "service"` passes `lifecycle` (`packages/cli/src/server-process.ts:134,259-273`),
   `packages/server/src/process.ts:165-169` forks `SessionRestart.resumeSuspendedSessions`
   (`packages/core/src/session/execution/restart.ts:797-1052`), which assumes all execution claims
   in `opencode.db` belong to a dead server and resumes duplicate turns on OpenChamber's live
   busy sessions.

`opencode-managed-cli.mjs` prevents that split-brain at the consumer Nix wrapper layer
(`flake.nix`, `opencode` derivation) by dynamically attaching bare client invocations to
OpenChamber's verified live managed server and handing off in place via Node 24's POSIX
`process.execve` (preserving PID and direct signal delivery).

## Command classification and flag placement

Bypass flags (`--server`, `--server=*`, `--standalone`, `-h`, `--help`, `-v`, `--version`,
`--completions`, `--completions=*`) are inspected **only before the first `--` separator**,
so literal flags inside prompt text (such as `opencode run -- --standalone`) never bypass
managed attachment.

Because `quota` and `msg <subcmd>` declare `--server` only in subcommand `params` (not
`globalFlags`) and `run` treats all tokens after `--` as prompt text, `--server <url>` is
inserted immediately after the matched command token(s) and before `--`:

- **Attach at index 0 (Root TUI)**: no subcommand or `<directory>` positional.
- **Attach after token 1**: `api`, `login`, `models`, `stats`, `quota`, `mini`, `run`, `reload`.
- **Attach after token 2**:
  - `auth` (`list|login|logout|export|import|switch`)
  - `debug` (`agents|config|heap-dump`)
  - `mcp` (`list|auth|logout`)
  - `plugin` (`list|check|update`)
  - `session` (`list|delete|export|import|chain|log`)
  - `msg` (`send|read|search|inbox|topics|model`)
  - `machine` (`add|list|remove|update`)
- **Pass through untouched (no `store.json` read)**:
  - `serve` (OpenChamber's managed server launches and manual `serve`)
  - `-h`, `--help`, `-v`, `--version`, `--completions`, `--completions=*` before `--` (including Nix build-time shell completion generation and OpenChamber's `--version` preflight)
  - Explicit `--server` / `--server=*` / `--standalone` before `--`
  - Local-only commands: `upgrade`, `update`, `uninstall`, `debug paths`, `mcp add`, `plugin add`, `plugin remove`
  - Safe service commands: `service status`, `service stop`, `service get`, `service set`, `service unset`
  - Bare parent groups without a subcommand (`auth`, `debug`, `mcp`, `plugin`, `session`, `msg`, `machine`, `service`)
- **Refuse by default (exit 2, no child exec)**:
  - `service start`, `service restart`, `pair`, `acp` — all spawn an unmanaged server on the shared DB without accepting `--server`. Override only when intentionally wanted with `OPENCODE_ALLOW_SHARED_SERVICE=1`.

## Dynamic state resolution and fail-closed checks

Before executing a client command, the helper:

1. Opens `${OPENCHAMBER_DATA_DIR:-$HOME/.config/openchamber}/managed-opencode/store.json`
   with `O_NOFOLLOW` after `lstatSync` confirms a regular file <= 256 KiB (refuses symlinks).
2. Validates `schema_version === 2` and selects entries in `generations` with
   `state` in `("active", "starting")`.
3. Fails closed if there are zero candidates (missing/stale/only `closed`/`draining`),
   **more than one** candidate (ambiguous active/starting state), invalid `pid`/`port`,
   or missing/empty `password`.
4. Verifies live process identity via `OPENCODE_MANAGED_PS_BIN` (`/bin/ps` on Darwin,
   `${pkgs.procps}/bin/ps` on Linux in the Nix wrapper; falls back to `/bin/ps` or `ps`
   on `PATH` when unset — never `pgrep`) using `-p <pid> -o args=`: must exit `0`,
   contain `opencode` (case-insensitive), `serve`, and `--port <port>` (or `--port=<port>`),
   and must **not** contain `--service`. Mismatch errors report only PID and expected port
   (never echoing the observed command line of a reused PID).
5. Exports `OPENCODE_PASSWORD` only in the child environment (clearing legacy
   `OPENCODE_SERVER_PASSWORD`), never placing credentials in argv, stdout, or stderr,
   and replaces itself via `process.execve`.

## Environment controls

- `OPENCODE_MANAGED_CLI_TARGET`: required path to the real unwrapped `opencode` binary (set by the Nix wrapper / live shim; stripped before exec).
- `OPENCODE_MANAGED_PS_BIN`: path to `ps` binary (pinned to `/bin/ps` on Darwin and `${pkgs.procps}/bin/ps` on Linux by the Nix wrapper; stripped before exec).
- `OPENCODE_MANAGED_STORE`: optional explicit path to `store.json` (defaults to `${OPENCHAMBER_DATA_DIR:-$HOME/.config/openchamber}/managed-opencode/store.json`; stripped before exec).
- `OPENCODE_ALLOW_SHARED_SERVICE=1`: explicit opt-in to run refused server-spawning commands (`service start`, `service restart`, `pair`, `acp`).

There is intentionally no blanket wrapper-bypass environment variable: `serve`, explicit `--server`/`--standalone`, meta flags, local-only commands, and safe `service` subcommands pass through directly.

## Temporary live shim (before the next Nix switch)

Because interactive shells prepend `~/.local/bin` ahead of `/run/current-system/sw/bin`
(`homePrograms.nix`), whereas OpenChamber's launchd environment resolves OpenCode through
`~/.local/state/openchamber/bin/opencode` without `~/.local/bin` (`openchamber.nix`), a
temporary live shim at `~/.local/bin/opencode` protects interactive and agent shells
immediately without affecting OpenChamber:

```sh
#!/bin/sh
export OPENCODE_MANAGED_CLI_TARGET="/run/current-system/sw/bin/opencode"
exec /run/current-system/sw/bin/node /Users/drewry.pope/.config/nix/opencode-managed-cli.mjs "$@"
```

Once a Nix switch installs the updated `flake.nix` `opencode` wrapper at
`/run/current-system/sw/bin/opencode`, remove `~/.local/bin/opencode` (`rm ~/.local/bin/opencode`)
so `/run/current-system/sw/bin/opencode` is the single authoritative entrypoint.

## Verification

```sh
node --check opencode-managed-cli.mjs
node --test opencode-managed-cli.test.mjs
nix-instantiate --parse flake.nix >/dev/null
```

Note: wiring `opencode-managed-cli.test.mjs` into `flake.nix`'s `orphaned-node-suites-tests`
check and `lib/test-suite-inventory.tsv` lives outside the `opencode` wrapper hunk and should
be added in a follow-up once `flake.nix` check ownership is open.
