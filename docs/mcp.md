Canonical: https://github.com/developing-today/code/blob/main/doc/fleet/mcp.md

# MCP servers

Every MCP server on this machine runs under mcpx, the gateway daemon described in
[`services.md`](services.md). This page covers how the servers are wired, how they
authenticate, and an inventory of each one. The inventory states facts as of the
date in its heading; re-run its checks before relying on them.

## How it is wired

- **One list.** `mcpx.config.nix` defines every server and how mcpx pools it.
  `homeUser.nix` (`home.activation.mcpxConfig`) writes it to
  `~/.config/mcpx/config.json` as a real file. See `services.md` for why it is not a
  home-manager link.
- **Absolute commands.** Every stdio server is started by its
  `/run/current-system/sw/bin/...` path. A daemon inherits the PATH of whatever
  started it, and a bare name could fail with "executable file not found" under
  another PATH. A server that runs other programs gets its own `env.PATH`
  (`azure` runs `az`; `kubernetes`' kubeconfig runs `kubelogin`).
- **npm-only servers.** `mcp-remote` and `chrome-devtools-mcp` are built from a
  committed lockfile (`pkgs/npm-mcp-servers`, `importNpmLock`; versions pinned in
  its `package.json`). No package in the lockfile has an install
  script, and `npm rebuild` runs with `--ignore-scripts`. To update, change
  `package.json`, run `npm install --package-lock-only --ignore-scripts` there, and
  rebuild.
- **Prebuilt release servers.** `azure` (`pkgs/azure-mcp`, Microsoft's `azmcp`)
  and `kubernetes` (`pkgs/kubernetes-mcp-server`) are the vendors' per-platform
  binaries, fetched from npm by hash (`hashes.json` in each package says how to
  update). `azmcp` is a self-contained single-file .NET app, so no .NET SDK or
  runtime is installed; nixpkgs has only a 3.0.0 beta of it and no
  kubernetes-mcp-server.
- **Pooling** (`mcpx` block per server):
  - `chrome-devtools`, `chrome-live`, `helium-live`, `safari` and `playwright`
    get one process per agent session (`sharing = "exclusive"`,
    `scope = "session"`); browser state must not be shared.
  - `aws` gets `startTimeout = "180s"`, because `uvx` downloads the proxy on its
    first start.
  - `github` hides `create_repository`, `fork_repository`, `delete_repository`,
    `push_files`, `create_or_update_file`, `delete_file` and `merge_pull_request`;
    `datadog` hides `delete_*`, `execute_code`, `execute_datadog_workflow` and the
    tools that change live monitors, dashboards and workflows (`excludeTools`,
    dezren39/darwin-nix#664). Issue and PR tools stay.
  - **No confirmations from mcpx** (Drewry, 2026-12-04T20:03:48Z: "there
    shouldn't be any confirmations needed from mcpx. you are authorized to do
    whatever you need to"). `policy.write = "allow"` and
    `elicit.confirmDestructive = false` daemon-wide, and every server gets
    `mcpx.writePolicy = "allow"`. The reason: under mcpx's default
    `policy.write=ask`, a tool its server does not mark read-only counts as a
    possible write, and a caller nobody answers (a script, an unattended agent)
    waits `elicit.askTimeout` (45 s) and is refused with "may be destructive and
    was not confirmed" (measured 2026-11-24: nixos, deepwiki and markitdown
    calls; every browser navigation). This includes the live browsers
    (`chrome-live`, `helium-live`, `safari`), which act in the user's signed-in
    sessions. The daemon-wide keys are read only at daemon startup; the
    per-server ones apply on reload, so a switch stops the questions without a
    restart. What stays refused is removal, not a question: the `excludeTools`
    above, azure's `--read-only` and kubernetes' read-only config. The
    `readOnlyTools` declarations (nixos, deepwiki, markitdown) no longer gate
    anything but stay true. `nix build .#checks.aarch64-darwin.mcpx-config-write-policy`
    fails if the rendered config has a server that is not allowed, either
    daemon-wide key regresses, or a github/datadog exclusion is dropped.
- **Only the launchd agent starts a daemon** (`daemon.autostart = false`). See
  `services.md`.
- **Smoke test.** `just mcpx-check` lists every server's state and calls one tool
  each on codedb, fff, chrome-devtools, context7, nixos and kubernetes (azure
  needs `az login`, so the recipe prints the command instead).

## Scripts the daemon runs

OpenCode's `mcpx_exec` sends a script to the daemon (`POST /v1/exec` on its socket),
so it runs as the daemon does: as this user, in the agent's `WorkingDirectory`
(`$HOME`), with the agent's environment (`SHELL=/bin/zsh`, the launchd `TMPDIR`)
and the agent's PATH plus mcpx's own git, deno, bun and node. `mcpx exec` and
`mcpx run` from a shell run the script locally instead, in the caller's directory
with the caller's environment (`script.cwd = caller`). Measured 2026-11-24.

The agent's PATH (`services.mcpx.environment.PATH`, `configuration.nix`) used to
end at `/usr/bin:/bin`, so a daemon-run script could not spawn `gh`, `az`,
`kubectl` or `nix` (`entity not found`), and found Apple's `jq` and `git`. It now
appends `/usr/sbin`, `/sbin`, the system and per-user Nix profiles, the default
Nix profile, `/opt/homebrew/bin` and `~/.local/bin`, after `/usr/bin:/bin`, so no
name that resolved before resolves differently. That reaches launchd at the next
`just switch`; `just mcpx-exec-env` prints what a daemon-run script sees.

The HTTP API accepts per-run `options.cwd` and `options.env` too. Tested against
the running daemon without a restart: supplying this worktree as `options.cwd`
and the built plist's PATH as `options.env.PATH` ran as the same user in that
worktree and found `gh`. The native `mcpx_exec` tool only accepts `source` and
does not forward the caller's working directory; no global default can infer a
different directory for each caller. Use `mcpx run` from the intended directory,
`Deno.Command(..., { cwd: "/explicit/path" })`, or the supported HTTP options.
`SHELL=/bin/zsh` is just an environment value: `Deno.Command` executes the named
program directly and does not source interactive/login shell startup files.

`tools.comms` (cross-session messaging) is not available in these scripts,
although `mcpx_discover` and the `mcpx_exec` description say it is: it belongs to
OpenCode's messaging plugin, and the daemon has no such namespace. Use it from
OpenCode's Code Mode (`execute`).

## OAuth for the remote servers

atlassian, context7 and datadog run through `mcp-remote`, which does the OAuth
sign-in in a browser and stores tokens itself:

- **Where tokens live:** `~/.mcp-auth/mcp-remote-v1/`, in files named after an MD5
  hash of the server URL (`<hash>_tokens.json`, `_client_info.json` and so on).
  `v1` is mcp-remote's `CONFIG_STORE_VERSION`. `MCP_REMOTE_CONFIG_DIR` moves the
  base directory.
- **The URL is the identity.** Changing a server's URL, including its query
  string (Datadog's `toolsets` and `omit_tools`), needs a new sign-in.
- **Signing in:** `just mcp-login <name>`, and press Ctrl-C once it reports it is
  connected. Context7's sign-in is optional and only raises its rate limit
  (`just context7-login`).
- **Old tokens:** token files for two earlier Datadog URLs are still in that
  directory. They are expired and unused.

github uses `gh`'s token: the `github-mcp` wrapper in `systemPackages.nix` reads
`gh auth token` from the login keychain at start, so no token is stored in the
repo or the nix store.

The mcpx auth block for github also accepts an identity **failover list**
(#7948, `pkgs/mcpx/internal/mcpauth`): an ordered list of identities, each
named by secret name only -- GitHub App identities (App ID + installation ID
in config; the PEM private key lives in the secret store and mcpx mints
short-lived installation tokens from it) with the single user token last as
the fallback. A call that hits a soft block (HTTP 429, or a 403 carrying
rate-limit markers such as the secondary-limit "submitted too quickly")
rotates to the next identity; a hard block (401, a marker-less 403, 404, 422)
surfaces immediately and never rotates. Rotation state (current identity +
cooldowns) persists in the configured state file across server restarts, and
every rotation is logged with the identity name and the soft-block reason.
The pool resolves the current identity's credential at connection start; since
#8017 the daemon call path also runs each tools/call through the rotator: an
error result carrying a soft block is translated to an APIError, the identity
rotates, the github instance is respawned on the rotated credential, and the
call is retried, so the calling session never sees the soft block. Hard blocks
surface unchanged. The session-facing tool surface is unchanged. This Mac's
`github` server has no auth block (checked 2026-11-24 in `mcpx.config.nix`), so
it runs on the one `gh` token above and never rotates.

aws signs requests (SigV4) using `~/.aws/config` profiles
(with `--skip-auth` so its 8 tools load even when logged out, and `--profile`
populated dynamically from `aws configure list-profiles` so callers can switch
accounts per call via the `aws_profile` tool parameter).

azure and kubernetes use the Azure CLI's login (`az login`; account
Drewry.Pope@Vertexinc.Com on 2026-11-24). `azure` sets
`AZURE_TOKEN_CREDENTIALS=AzureCliCredential`, which tries that credential alone,
so a daemon nobody watches never falls back to opening a browser; it also sets
`AZURE_MCP_COLLECT_TELEMETRY=false`. `kubernetes` reads `~/.kube/config`, whose
two AKS users (corptoolsdev01 in Central US, corptoolsprd01 in East US 2) run
`kubelogin get-token --login azurecli`. Their API servers are private
(corptoolsdev01 resolves to 10.253.52.4), so cluster calls need the VPN: on
2026-11-24, off VPN, `configuration_contexts_list` answered and `namespaces_list`
timed out exactly as `kubectl get ns` did.

## Inventory (2026-10-20)

Tool counts are from `mcpx ls` on 2026-10-20. Credential details come from token
file metadata, `gh auth status`, and `aws configure list-profiles`. No secret
values were read for this page.

| Server              | What it does                                                              | Transport                                                                                                                           | Auth                                                                                                                                                             | Credential (2026-10-20)                                                                                                                                       | Tools | Notable risks                                                                                                                                                                                            |
| ------------------- | ------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| atlassian           | Jira, Confluence, Loom                                                    | `mcp-remote` → `mcp.atlassian.com/v2/mcp?tools=all` (`--static-oauth-client-metadata` pinning 20 read/search scopes)                | OAuth                                                                                                                                                            | Present; access token refreshed (8h TTL), 90-day refresh token (`exp` 2027-01-18); scope pinned so `.well-known` changes or timeouts never wipe `tokens.json` | 108   | Read/search only (pinning the 20 granted scopes hides the 82 ungranted write/delete tools so calls never trigger 403 step-up browser re-auth)                                                            |
| aws                 | AWS APIs & docs                                                           | `uvx mcp-proxy-for-aws-cli@1.7.0` → `aws-mcp.us-east-1.api.aws/mcp` (`--skip-auth`, `--profile` from `aws configure list-profiles`) | SigV4, per-call `aws_profile` switching                                                                                                                          | `~/.aws/config` role-switch profiles (`source_profile = mfa`); sign in via `aws login` / `aws-login-auto`                                                     | 8     | `aws___run_script` can execute AWS API calls in whichever profile is passed in `aws_profile` (use `-read-only` profiles for read-only work)                                                              |
| aws-knowledge       | AWS documentation                                                         | HTTP `knowledge-mcp.global.api.aws`                                                                                                 | None                                                                                                                                                             | —                                                                                                                                                             | 5     | —                                                                                                                                                                                                        |
| chrome-devtools     | Headless Chrome, one per session                                          | stdio `chrome-devtools-mcp`                                                                                                         | None                                                                                                                                                             | —                                                                                                                                                             | 27    | `evaluate_script`, `upload_file`                                                                                                                                                                         |
| chrome-live         | Live user Chrome profile (`--autoConnect` via `Local State` toggle)       | stdio `chrome-devtools-mcp --autoConnect`                                                                                           | Chrome per-connection approval prompt                                                                                                                            | `devtools.remote_debugging.user-enabled = true` asserted in `Local State` by `home.activation.browserRemoteDebug`                                             | 27    | Full access to signed-in Chrome tabs (`evaluate_script`, `upload_file`) once user clicks Allow                                                                                                           |
| helium-live         | Helium CDP session via the `helium-cdp` launcher on loopback CDP `:19222` | stdio `chrome-devtools-mcp --browserUrl=http://127.0.0.1:19222`                                                                     | Loopback (`helium-cdp` launcher only; a normally launched Helium serves approval-gated CDP on `:9222` via the `Local State` toggle, the DevToolsActivePort path) | —                                                                                                                                                             | 27    | Full access to the tabs of the Helium session the launcher started (`evaluate_script`, `upload_file`)                                                                                                    |
| codebase-memory     | Code call graph and impact                                                | stdio `codebase-memory-mcp`                                                                                                         | None                                                                                                                                                             | —                                                                                                                                                             | 17    | `delete_project` (local index only)                                                                                                                                                                      |
| codedb              | Code search (symbols, callers)                                            | stdio `codedb mcp`                                                                                                                  | None                                                                                                                                                             | —                                                                                                                                                             | 5     | —                                                                                                                                                                                                        |
| context7            | Library documentation                                                     | `mcp-remote` → `mcp.context7.com/mcp`                                                                                               | OAuth, optional                                                                                                                                                  | Not signed in; runs anonymously at a lower rate limit                                                                                                         | 2     | —                                                                                                                                                                                                        |
| datadog             | Logs, metrics, traces, monitors, dashboards, notebooks, workflows (US1)   | `mcp-remote` → `mcp.datadoghq.com/v1/mcp?toolsets=core,workflows,alerting&omit_tools=delete_datadog_workflow`                       | OAuth                                                                                                                                                            | Present, refreshed that day                                                                                                                                   | 63    | `execute_datadog_workflow` (does whatever the workflow does), `update_datadog_monitor`, `upsert_datadog_dashboard`, `delete_datadog_notebook`; the token carries 173 scopes, including `api_keys_delete` |
| deepwiki            | Wikis for public GitHub repos                                             | HTTP `mcp.deepwiki.com/mcp`                                                                                                         | None                                                                                                                                                             | —                                                                                                                                                             | 3     | —                                                                                                                                                                                                        |
| fff                 | File and content search over `~/git`                                      | stdio `fff-mcp`                                                                                                                     | None                                                                                                                                                             | —                                                                                                                                                             | 3     | —                                                                                                                                                                                                        |
| fff-nix             | Same, over this repo                                                      | stdio `fff-mcp`                                                                                                                     | None                                                                                                                                                             | —                                                                                                                                                             | 3     | —                                                                                                                                                                                                        |
| fff-worktree        | Same, over `~/.local/share/opencode/worktree`                             | stdio `fff-mcp`                                                                                                                     | None                                                                                                                                                             | —                                                                                                                                                             | 3     | —                                                                                                                                                                                                        |
| github              | GitHub                                                                    | stdio `github-mcp` → `github-mcp-server stdio`                                                                                      | `gh` token (account dezren39; scopes `repo`, `workflow`, `gist`, `read:org`, `admin:public_key`, `admin:ssh_signing_key`)                                        | Present                                                                                                                                                       | 43    | `push_files`, `delete_file`, `merge_pull_request`, issue and PR writes (#371). With `workflow` scope a push can change Actions workflows                                                                 |
| markitdown          | Converts a URL or file to Markdown                                        | stdio `markitdown-mcp`                                                                                                              | None                                                                                                                                                             | —                                                                                                                                                             | 1     | Can read local `file:` URIs                                                                                                                                                                              |
| nixos               | Nix packages, options, NixOS wiki                                         | stdio `mcp-nixos`                                                                                                                   | None                                                                                                                                                             | —                                                                                                                                                             | 2     | —                                                                                                                                                                                                        |
| playwright          | Headless browser, one per session                                         | stdio `playwright-mcp`                                                                                                              | None                                                                                                                                                             | —                                                                                                                                                             | 25    | `browser_run_code_unsafe`, `browser_file_upload`                                                                                                                                                         |
| safari              | Live user Safari session (Apple native MCP)                               | stdio `/usr/bin/safaridriver --mcp`                                                                                                 | `safaridriver --enable` (asserted in `postActivation`) + one-time Safari > Settings > Developer > Allow remote automation                                        | —                                                                                                                                                             | 17    | Full access to Safari tabs (`evaluate_javascript`, `page_interactions`)                                                                                                                                  |
| sequential-thinking | Step-by-step reasoning scratchpad                                         | stdio `mcp-server-sequential-thinking`                                                                                              | None                                                                                                                                                             | —                                                                                                                                                             | 1     | —                                                                                                                                                                                                        |
| terraform           | Public Terraform registry lookups                                         | stdio `terraform-mcp-server stdio --toolsets=registry`                                                                              | None                                                                                                                                                             | —                                                                                                                                                             | 9     | —                                                                                                                                                                                                        |

Configured 2026-11-24 (tool counts from the servers' own `tools/list` that day).
Both packages and the full system built successfully; temporary daemon
configuration proved Azure authentication and Kubernetes context discovery,
then the original live config was restored. The definitions below become live
at `just switch` (needs sudo). The offline check
`nix build .#checks.aarch64-darwin.agent-tooling` verifies initialization and
Kubernetes Secret refusal against a fake API without cloud credentials or VPN:

| Server     | What it does                                            | Transport                                                    | Auth                                               | Credential (2026-11-24)                        | Tools | Notable risks                                                                                                                                                                                             |
| ---------- | ------------------------------------------------------- | ------------------------------------------------------------ | -------------------------------------------------- | ---------------------------------------------- | ----- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| azure      | Azure resources and services (Microsoft's server)       | stdio `azmcp server start --read-only` (3.0.0)               | Azure CLI login only                               | `az login` present (Drewry.Pope@Vertexinc.Com) | 67    | One tool per Azure service, unannotated; the server refuses writes itself (`--read-only`). Reads whatever the signed-in account may read; Key Vault secret reads ask first (the server's own elicitation) |
| kubernetes | Kubernetes API for the AKS clusters in `~/.kube/config` | stdio `kubernetes-mcp-server --config …/config.toml` (0.1.3) | kubelogin (`--login azurecli`) per kubeconfig user | Same `az login`; the clusters need the VPN     | 17    | Read-only toolsets (config, core, helm) and Secrets refused by the server's config; it can still read logs and every other object the account may read, in production too                                 |

mcpx asks no questions (`policy.write = "allow"`, every server's `writePolicy =
"allow"`, `elicit.confirmDestructive = false`; see above, 2026-12-04). Before
that, the default `policy.write=ask` refused a possible write with nobody to
answer after the deadline rather than running it; the old claim here that it
proceeds after waiting was wrong for the installed daemon. Destructive
GitHub/Datadog tools are hidden (above); the 2026-10-20 inventory is
historical, not a current allowlist. Re-discover the tool surface before using
it.

## Other MCP clients: mcpx only (2026-10-22)

Every other MCP client gets one MCP server, mcpx, as
`/run/current-system/sw/bin/mcpx --config ~/.config/mcpx/config.json serve`
(stdio). `mcp-clients.py`, run by home-manager on every switch
(`home.activation.mcpClients`), sets it and changes nothing else in each file.
The first time it changes a file, it keeps a copy in
`~/.local/state/mcp-clients/backup/`. The `--config` matters: without it mcpx
searches upward from the client's working directory, a repository's
`.mcp.json` changes which daemon it looks for, and with autostart off none is
there.

A client sees mcpx's gateway, not the 18 servers' tools by name: about 80
`mcpx_*` tools (`mcpx_search`, `mcpx_types`, `mcpx_call`, `mcpx_exec`, ...).
`mcpx_call {namespace, tool, arguments}` reaches any server; namespaces use `_`
for `-` (`chrome_devtools`). The daemon also serves MCP over HTTP at `/mcp` on
its loopback port, but that port is chosen at random on each start, so the
clients use stdio.

| Client      | Installed      | Config                                            | Before                                                                                               | Now                                                                                                                                                                                                        |
| ----------- | -------------- | ------------------------------------------------- | ---------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Copilot CLI | yes (Homebrew) | `~/.copilot/mcp-config.json`                      | codedb (`~/bin/codedb`), deepwiki, plus its built-in GitHub server                                   | mcpx. The built-in server has no config key; the `copilot` shell alias passes `--disable-builtin-mcps`. Checked: `copilot --model gpt-6-luna -p` called `mcpx_namespaces` through it and got 18 namespaces |
| Zed         | yes            | `~/.config/zed/settings.json` (`context_servers`) | GitHub, Context7 and Postgres extensions (Postgres had no `database_url` and errored at every start) | mcpx. Zed started `mcpx ... serve` itself on the settings change. The three extensions were moved to `~/.local/state/mcp-clients/backup/zed-extensions/`, and Zed unloaded them                            |
| Claude Code | no             | `~/.claude.json` (`mcpServers`)                   | codedb, deepwiki                                                                                     | mcpx                                                                                                                                                                                                       |
| Codex       | no             | `~/.codex/config.toml` (`[mcp_servers.*]`)        | codedb, deepwiki                                                                                     | mcpx                                                                                                                                                                                                       |
| OpenCode    | yes            | none needed                                       | the fork's built-in mcpx plugin                                                                      | unchanged; an `mcp` entry would list the tools twice                                                                                                                                                       |
| OpenChamber | yes            | none                                              | drives OpenCode                                                                                      | unchanged                                                                                                                                                                                                  |

No config was found for VS Code (application data left, app removed), Cursor (a
dangling `/usr/local/bin/cursor` link), Windsurf, Claude Desktop or Gemini CLI.
A client added later needs an entry in `mcp-clients.py`.

## Tool namespaces that are not MCP servers

Agents in OpenCode also see these plugins:

- **`github`:** built into the OpenCode fork; uses the `gh` token. It lists 45 tools
  and hides 33 administrative ones, such as `secret_set`, which the model can turn
  on itself. Its `api` tool accepts any HTTP method. Write actions are allowed by
  default (#371).
- **`opencode` and `mcpx_*`:** built in. The `mcpx_*` tools talk to the mcpx daemon.
- **`tokenscope`:** not a plugin — a command, installed from
  `commands/tokenscope.md` by `./symlink-commands`; it invokes the tokenscope
  tool.
- **`openchamber*`:** four tools, added through OpenChamber's
  `opencode.managed.json`.

## Search and repository retrieval (measured 2026-12-14)

### Which search is which

- **Code Mode `search(...)`:** field-weighted BM25, exact-path lookup,
  camel-case splitting, plural stemming and prefix matches. No embedding model.
  Source: OpenCode `packages/codemode/src/codemode/tool-runtime.ts`.
- **`mcpx_discover`:** enumerates namespaces and renders signatures; it is not a
  ranker. **`mcpx search`:** name/prefix/tag/description tiers, stemming and
  typo-near-miss matching, not BM25. Optional `--semantic` mixes lexical scores
  with vectors. The installed `auto` backend uses feature-hashed words/trigrams
  and hand-written semantic clusters, not a trained language model. Its index
  hardcodes **384 dimensions** (`pkgs/mcpx/internal/catalog/vector.go`); an Arctic
  vector of another width falls back to the hashed backend with a log warning.
  Do not label that fallback “Snowflake embeddings.”
- **Skills:** the primary chat model chooses from the loaded skill descriptions;
  there is no automatic BM25 or dense skill selector.
- **Comms:** trigram fuzzy relevance plus cached cosine semantic search, with
  reciprocal-rank fusion in hybrid mode. `tools.comms.msg({mode:"model"})` reported
  Qwen3-Embedding-0.6B Q8_0 ready, not Arctic, in this run.
- **CodeDB:** local BM25/trigram/symbol/graph retrieval. Its upstream default
  hybrid mode can send bounded source snippets to its embedding provider
  (the hosted model is version-dependent; no production hosted model was
  measured here). Telemetry-off does **not** make that local. The wrapper below defaults to
  `semantic=local`; hosted retrieval requires explicit `semantic=hybrid`.

### Measurement and decision

These are frozen run results, also saved in
`scripts/retrieval-results-2026-12-14.json`, not a live status inventory. The
retrieval fixture was measured before this report section was appended; a new
run also indexes changed documentation and may produce different ranks. These
small results are preliminary: the user requested a larger independent-gold,
weight-swept comparison with confidence intervals, queued after the native
backend's remaining deployment-hash gate.

`ARCTIC_RUNTIME_DIR=<locked Darwin runtime> node scripts/retrieval-bench.mjs`
compared ten literal queries captured from the Lead and search lane logs:
Code Mode **8/10** top-three hits, Arctic dense **7/10**, rank fusion **8/10**.
The experiment embedded all **65** current Code Mode tools, **516** mcpx tools,
and tracked local instruction/skill/doc/JSON/code chunks. Tool vectors used
names/paths and descriptions, not full input schemas; global skills/commands
outside this repository were not scored. The expanded dense
catalog includes unprojected mcpx tools, so finding Datadog also reflects a
larger discovery surface, not just a better ranker. Bare `wait` and native model
switching accept their documented native tools; an earlier overly narrow
oracle was corrected before the final comparison. No automatic dense tool or
skill ranker is justified by this small test; mcpx's dimensional fallback was
therefore not changed.

For document/JSON/frequently-read-code probes, both rankers searched the same
**29-file** durable fixture: CodeDB local **2/3**, Arctic **3/3** top-three hits.
A preliminary comparison against the entire repository was discarded because
this benchmark's own query strings contaminated its candidates. This modest
result supports the opt-in local document command, not indexing all of `~/git`:

```sh
node scripts/retrieval-bench.mjs query "your question about this repo's docs"
```

It caches vectors by model/dimension/content hash, retains all text in bounded
chunks, and exits each inference subprocess; no embedding server persists.
The first unbounded long-description batch reset the standalone server; bounded
chunks succeeded. Generated vectors are ignored, never committed, and were
removed during the operator's low-disk incident. Re-running regenerates them.
`CODEMODE_RUNTIME_SOURCE=<tool-runtime.ts> /run/current-system/sw/bin/bun
scripts/tool-keyword-bench.mjs` measures the other lane's description-only action
keywords: **8/10 → 9/10** in an isolated path/description BM25 comparison. That is
not a live-server after receipt; schema-name fields are omitted.

The context-diet lane also found invalid UTF-8 in the text catalog. A Python
strict-decode capture of `mcpx catalog --budget1000000` independently reproduced
exit zero but a decode error at byte **30,508** (151,443 output bytes). Source
`pkgs/mcpx/internal/codegen/catalog.go` cuts descriptions by bytes. This is a
reachable discovery-boundary defect, not an empty catalog; the context-diet lane
owns its fix. It does not invalidate the JSON search corpus used above.

### CodeDB lifecycle and privacy

Previously, `mcpx --json call codedb.codedb_status
'{"project":"/Users/drewry.pope/git/opencode"}'` returned `SnapshotLoadFailed`.
The project had never been indexed. `codedb <repo> reindex` made the same call
work; its output measured **4.7 s / 13,584 files**. The gateway's shared default
cwd is HOME, which cannot identify each caller's repository.

`codedb-mcp-auto` now resolves an explicit `project` (or a Git cwd), builds a
missing repository index on its first code request, and shares bounded
per-repository workers. Catalog discovery uses CodeDB's lazy mode and does not
index HOME. Workers stop after **300,000 ms** of inactivity; the setting is
`CODEDB_IDLE_MS` in `mcpx.config.nix`, and disk snapshots are reused. At most two
workers are resident; active requests are never evicted. A caller from the
shared HOME gateway still supplies `project` rather than silently searching the
wrong tree. No whole-`~/git` CodeDB index was built or claimed to be faster.

`node --test pkgs/codedb/auto-mcp.test.mjs` verifies the lifecycle and default
local-only arguments. The actual HTTP privacy oracle is opt-in against a durable
repository, with a controlled custom embedding endpoint:

```sh
CODEDB_TEST_BIN=/run/current-system/sw/bin/codedb CODEDB_TEST_PROJECT="$PWD" \
  node --test --test-name-pattern='privacy|context defaults' pkgs/codedb/auto-mcp.test.mjs
```

Default retrieval sent zero embedding requests; explicit hybrid reached the
stub (positive control). Removing the local-default line made both tests fail.
The pinned CodeDB refuses the temporary Nix build root, so native integration is
not silently treated as a passing sandbox test. The older installed binary's
scratch integration passed, and the durable-repo context test found this
wrapper on cold and warm calls (**143 ms / 1 ms**, the lane's recorded Node pool
command). Source tests and package builds are distinguished in the handoff.

`python3 -I scripts/codedb-history-audit.py` reads only retained call metadata
and literal CodeDB invocations, not source or credentials. The retained ledger
files for December 8–14 contain four directory-list calls on December 11 and two
status calls on December 14, no context calls. A 720-hour `session_part` scan
found only the search lane's literal local-only context call. This is no evidence
of work-repository hybrid use in that scope, **not proof that externally run or
dynamically constructed CLI calls never used it**. mcpx transport `ok=true`
contradicts ledger `outcome=error` for the directory calls; they are not reported
as successful retrievals.

### Arctic packaging and activation

`/v1/embeddings` is a separate native Snowflake API, not the comms or tool-search
model. Follow-up fork work now runs it in a supervised local stdio process:
ten idle minutes (`LOCAL_EMBED_IDLE_MS`) terminate that worker, while active calls
are protected and the next concurrent calls share one reload. No HTTP sidecar
or hosted provider is added. The original in-process release and disabled CPU
arena/pattern options both left roughly a gigabyte resident, so neither was
called a memory-reclamation fix.

The source-only `NODE_PATH=<existing deps> bun test/embeddings-idle-memory.ts
<snapshot>` harness uses independent `/bin/ps` RSS for parent plus model child.
Its fork fixture `packages/core/test/fixtures/embeddings-idle-memory.json`
records (Python conversion of byte RSS by 1,048,576) 19.2 MiB baseline,
1073.3 MiB loaded, 20.9 MiB after
first idle, 1083.9 MiB during concurrent reload (one worker), and 21.4 MiB after
second idle (zero workers). These are isolated source-harness measurements, not
whole managed-server RSS; the fresh compiled-worker build still needs the
operator's approval. Clock tests and a failing-expiry mutation cover the
production resource path, and the CLI bootstrap oracle excludes normal CLI/TUI
startup from the private worker.

The running build first lacked its HF snapshot, then failed loading
`@rpath/libonnxruntime.1.dylib`. The locked Node dependency already contains the
library; OpenCode's Nix derivation copied the Linux `.so` only. The fork fix
ships the Darwin dylib and adds its loader directory. Its regression probe
copies the native addon without a sibling library, reproducing Bun extraction;
the installed wrapper failed while the fixed built wrapper loaded it.

`arctic-snapshot` packages official, revision-pinned Snowflake assets with
content hashes; the outer wrapper defaults `LOCAL_EMBED_SNAPSHOT` to that store
path instead of relying on a user's mutable cache. No model code is executed.
The snapshot and CodeDB packages built before the disk incident. The exact
Darwin packaging fix also built against the installed locked source and
passed its native-addon probe. The latest fork's new dependency build timed out;
the full laptop build was canceled on the Lead's low-disk instruction. The
historical first fork push lacked the generated `.husky/_` wrapper; it was not
a root-typecheck pass. After the main repair, a normal `origin/main` merge and
read-only reuse of the permission-zero dependency store, the real executable
`.husky/pre-push` passed: 38 successful / 38 total, using
`PATH=/run/current-system/sw/bin:$PATH git push origin arctic-darwin`. The exact
footer is posted on OpenCode PR #3184. The user approved keeping the packaging
and worker parts combined. Review then caught an undeclared CLI Core dependency
and a root-linked test that masked it; head `904899842c` fixes the manifest,
lock and clean CLI-only resolution oracle (old manifest red, fixed green), with
a new real-hook 38/38 pass. Merge remains blocked on a real node_modules FOD hash,
whose build is allowed only after the deploy lane finishes.

Determinate Nix automatic low-disk GC reclaimed the unrooted model snapshot.
The narrowly approved `nix build .#arctic-snapshot --out-link
result-arctic-snapshot` re-fetched only fixed assets and copy assembly, no
compile. Python file-size sum and `nix-store -q --roots` verify 328,001,380 bytes
in four files and an owned persistent GC root. The memory repeat used that root.
No agent-triggered switch, OpenCode/OpenChamber restart, dependency install, or
Nix GC was performed. Merge/re-pin the fork fix before activating the model
default. Final compiled/system builds and activation remain the operator's
decision.
