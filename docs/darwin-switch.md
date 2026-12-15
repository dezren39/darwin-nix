# Python Mac switch

`./s` and `./r` remain the entry points. They delegate to
`scripts/darwin_switch.py`; `./r` adds `--update`. Run on the Mac being managed,
as the normal user. Host selection uses `scutil --get LocalHostName`, not a
username, UID, or a hardcoded laptop. Both `MGM9JJ4V3R` and `YW20NCW40V` have host
entries; other Macs can use `./adopt` before their first build.

**Operational qualifications (2026-12-15 review):**

- **Activation is not transactional.** A failure can leave profile/current-system
  different; the controller detects/reports partial state and refuses the next
  inconsistent baseline. It does not make Darwin activation atomic.
- **The literal PR/default-main checkout differs from generation 326**, including
  Core (`dbee52d` target versus `33c8e88` installed) and the actual overridden
  Chamber/start/desktop identities. `flake.lock` is unchanged by this PR. Thus
  the next switch of that checkout **will refuse as a replacement**, before
  approval/registration. Reconcile/deploy the intended identities through a
  **new reviewed deploy-lane packet**, never replay the consumed Dec-15 campaign.
  This does not block a genuinely unchanged ordinary target on a legacy system.

```sh
./s --dry-run                         # no controller subprocesses/writes/locks
./s --build-only --no-commit           # no sudo or activation
./s --activate-only --no-commit        # exact ./result; your Terminal + Touch ID
./s                                  # build, then activate, then postwork
./r                                  # refresh token, update inputs, then ./s flow
./r --build-only                      # update + build, without activating
./s --activate-only 326               # retained generation; no rebuild/postwork
```

`--hostname NAME` selects an explicit configured host. It does not silently
substitute this Mac's configuration for a missing host. `--repo PATH` makes
source-only reuse possible from another repository. Every invocation validates
the entire CLI before token access, logging, locking, building or sudo.

## Logs and output

One private `0600` log per real run lives in `~/Library/Logs/darwin-switch/`
(directory `0700`). Each phase has a name, elapsed time, command and original
exit status. `nom --json` formats Nix's internal-json stream when installed;
otherwise raw Nix output remains visible. **Both Nix and nom must succeed**.
The package and next system include nix-output-monitor. Animated nom output is
used only for an interactive terminal; the log records readable Nix input events,
not screen-redraw escape sequences. Batch/agent runs use plain Nix build logs.
Build children share the controller's signal group, so cancellation/deadlines
also stop its build client/formatter; only approved activation is isolated from
terminal interrupts inside the already-privileged root worker. The `sudo -n`
launch itself retains the same Terminal/session as `sudo -v` so the per-terminal
approval remains valid; controller/root signal deferral is unchanged.

Every build gets a unique out-link beside its log. Only a link produced by this
invocation can become `./result`; failed/zero-exit-without-output builds never
fall through to an old result. Links retain their closures for deliberate
inspection; this tool does not garbage-collect logs, results or generations.

Token refresh, Brew upgrade and Xcode remain **on by default**, separately timed
and logged. Use `--skip-token-refresh`, `--skip-brew-upgrade`, `--skip-xcode`,
`--skip-rosetta` or `--skip-health` explicitly. Token/upgrade/Xcode/Rosetta
failures warn; they cannot undo a switch already completed. A failed final
service-health check exits nonzero and says that the switch is already current.
Warnings are summarized at completion. Raw activation/Brew output is private,
not guaranteed secret-free; do not publish entire logs without reviewing them.
Token values themselves are never printed or placed in argv/environment.

## Safety boundary (v1)

- No build fallback to root; build-only never invokes sudo, including for Xcode.
- No git staging, ownership rewrites, commits, hook skipping, pruning or DB I/O.
  New flake files must be added explicitly by their owner before Nix sees them.
- A per-user lock covers update/build/activation/postwork. The immutable root
  worker also shares `/Library/Logs/opencode-deploy/activation.lock` with the
  reviewed deploy controller, including across user accounts. Locks are never
  unlinked to force progress.
- Profile and `/run/current-system` must agree before privilege, and the worker
  rechecks the exact previous system and generation after approval. Root Python
  and the worker must be immutable Nix-store paths. The selected closure is
  registered with `nix-env --set`, then **that closure's** darwin-rebuild activates
  it; root never rebuilds or re-evaluates the checkout.
- Touch ID/PAM approval happens before switch effects; no cached approval is
  silently reused. The subsequent privileged launch stays in the approved
  Terminal/session; isolation happens only after authentication in the root
  worker. Neither worker times out/kills/retries a partial activation.
  Interrupts are deferred while activation runs. The exact current target is
  checked afterwards. No automatic rollback or service wake occurs.
- **Darwin activation is not transactional.** A command failure can still leave
  profile and current-system different. The tool fails visibly and preserves
  previous generations and the log; it does not claim that a failed activation
  had no effects. Inspect both links and the log before a deliberate recovery.
- **OpenCode or OpenChamber package addition/removal/change refuses before
  approval/registration in both forward and generation-selection modes.** v1
  deliberately does not implement a second stop/DB-holder/credential protocol.
  Use the reviewed deploy lane, which owns those checks, only for replacements.
  Reference packet:
  `~/.local/state/opencode-deploy/2026-12-15/candidate-33c8-5ec-d159/RUN-PACKET-IDENTITY-CORRECTED.md`.
  Ask that lane for a **new** reviewed packet for your target. The referenced
  successful campaign is consumed: **do not rerun its launcher/manifest**.
  Unknown/dangling package identity also refuses. When either system predates
  the new immutable identity manifest, a bounded, strict adapter follows only
  the immutable system activation -> Home Manager wrapper -> generation chain.
  It compares the actual Chamber deployment section, service/start/Core paths,
  Chamber/desktop plists, secret-source launchd plist, desktop app target and
  normalized wrapper. Unrelated Home Manager changes can therefore proceed on
  the current generation **without** a manifest. Missing/ambiguous layouts or
  any relevant change refuse; no live HOME/credential files are opened. Once
  both systems have manifests, their versioned service/start/deploy/plist/source
  identities are compared exactly in both user and root checks.
  Ordinary switches retain the
  target's existing all-switch backup-barrier activation; no DB check is added
  to unrelated builds or dry runs.

If Xcode reports a genuinely pending license, explicitly run
`sudo xcodebuild -license accept` in Terminal and retry. A CLT-only xcodebuild
shim is not interpreted as a pending Xcode license. If the target requires
bindfs-mac, existing Homebrew must install macFUSE successfully **before** profile
registration. Fresh Macs without Homebrew must bootstrap it first; v1 does not
attempt the old fail-activation/install/retry sequence. A regular unmanaged
`/etc/nix/nix.custom.conf` is a preflight refusal, not an automatic deletion.

## Behavior changes from the previous ./s and ./r

| Area | Previous | Python v1 |
|---|---|---|
| Entry points | zsh implementations, s/r symlinks | same s/r and just recipes; tiny POSIX launchers + Python |
| Flags | s split modes/no-commit; r no flags | same s flags; r also accepts build-only/dry-run/skip flags; update+activate-only refused |
| Host | hostname -s | LocalHostName; explicit --hostname; next Mac registered |
| Logs | shell trace; separate activation tee | one private timed log for each run, no shell trace |
| Build output | plain nix in this repo | nom when present, raw Nix fallback, both exit codes checked |
| Fresh result | unlink shared ./result before build | unique rooted per-run output; atomically publish only validated success |
| Concurrent runs | no common script lock | user flow lock plus shared reviewed-controller root lock |
| Git | temporary intent-to-add + empty marker commits with --no-verify | no index/commit operations; --no-commit compatibility no-op; logs are receipts |
| New input files | heuristically auto-register | owner explicitly git-adds relevant files; unrelated work never staged |
| Ownership | enumerate/reclaim all non-user files including .git with sudo | no ownership repair; permission errors name the failed phase for scoped operator repair |
| Token | atomic gh-token refresh on every run | same default; private atomic write; explicit skip; value withheld |
| Xcode license | conditional sudo before build, even build-only | pending real Xcode license refuses with explicit operator command; CLT shim ignored |
| Approval | sudo when first needed, timestamp reuse | fresh interactive PAM once before activation; no agent activation |
| Activation | set profile then activate; possible macFUSE retry | same exact-build order, sealed worker, baseline/postcondition checks, never activation retry |
| OpenCode replacement | generic activation/handover | explicit refusal + new reviewed deploy packet; no competing DB/credential/stop implementation |
| Legacy identity | no preflight identity comparison | unchanged immutable service artifacts permit ordinary pre-manifest switches; changed/unknown artifacts refuse; future exact manifest |
| macFUSE/bootstrap | install before activation if possible; retry activation after first install | install prerequisite before registration; missing Homebrew or failed install refuses |
| nix.custom.conf | delete comment-only regular file | preserve and refuse; operator reviews/moves explicitly |
| Rosetta | best effort on by default | same, separately logged; --skip-rosetta available |
| Brew upgrades | on; retry postwork once; not activation | same default and one postwork retry; --skip-brew-upgrade available |
| Xcode App Store/postwork | on; install/upgrade then select/license/first-launch | same default and warning policy; --skip-xcode available |
| Service health | stable PID for 3s + HTTP/mcpx within shared HEALTH_TIMEOUT; automatic stderr tail | same health contract; bounded probes, explicit no-autostart mcpx from HOME; failed job/inspection command instead of automatic stderr tail; --skip-health available |
| Retained generation | installed darwin-rebuild -G; skip postwork | exact retained closure via nix-env --switch-generation (preserves N), same root worker/guards; skip postwork; no credential/schema rollback implied |
| Events | service-event JSONL best effort + git markers | per-run log replaces script-level events/markers; service-owned events unchanged |
| Cleanup | temporary input registrations removed | no registrations; retain logs/result roots for explicit operator cleanup |

## Reuse without a circular dependency

`nix run .#darwin-switch -- --repo "$PWD" --build-only` provides an app with a
Nix-store Python and nom. `pkgs/darwin-switch/default.nix` is a **source-only**
function taking the consumer's `pkgs`; it never imports this flake or its inputs.
Another repo can import it from a pinned, non-flake source (or use an existing
local source checkout). Do not add a full darwin-nix flake input to code:

`darwin-nix -> OpenChamber -> OpenCode -> code (mcpx)` already exists. Importing
this standalone package from source does not traverse that chain back into code.
The minimal code-repo recipe uses the local source controller, not a second copy
or a remote dependency pin. Linux deployment recipes remain untouched.

## Verification

Offline suite: `python3 -I scripts/darwin_switch.test.py` (stdlib only), also wired
as `checks.<system>.darwin-switch-tests`. It checks strict CLI, no-effect dry-run,
privilege ordering, stale results, package identity/refusal, locks, token privacy,
both pipeline statuses, root registration/activation order and partial-failure
postconditions, plus real launchers from another working directory. Replaces
shell tests that extracted functions no longer shipped; independent Zed backup
tests remain. No test invokes sudo, activation, real credentials or a database.

A build never tests activation, Touch ID, actual service shutdown/start, Brew,
Rosetta or App Store changes. Those remain explicitly unverified until the
operator's first approved use. Run local heavy checks/builds under
`lead/tooling/heavy-lock`; it is not embedded as a machine-specific dependency
inside this portable tool.
