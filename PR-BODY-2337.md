## Root cause

#2307 (commit e4329c4) added a per-link `flock` gate to
`pkgs/deploy-services/deploy-service.sh` — the script now refuses to
run without flock (`flock not found: cannot serialize deploys`) —
and added scenario 18 to `deploy-services.test.sh`, which drives
`flock` directly. The runtime wrapper in
`pkgs/deploy-services/default.nix` got `util-linux` for it, but the
`deploy-services-tests` flake check kept its old input set
(bash, coreutils, gnugrep). Inside the nix build sandbox there is
no flock on PATH, so every deploy under test dies at the lock step.

## Evidence

Failed run 46216210228 on main @ f840c42 (#2337): the
deploy-services-tests job log shows **64 scenario failures** on
aarch64-darwin, and the x86_64 check failed identically. The
pattern is exact: every scenario that needs a deploy to proceed
past the lock step fails (unchanged+healthy, changed+healthy,
rollback, mcpx, the hung-systemctl timeouts), while the fail-fast
scenarios (missing target, invalid env, non-symlink entrypoint)
pass — the env-validation scenarios pass because that validation
runs before the lock step in the script.

## Fix

Add `pkgs.flock` to the check's `nativeBuildInputs`. At this
flake's pinned nixpkgs rev, `pkgs.flock` is the discoteq flock
0.4.0 — "Cross-platform version of flock(1)",
`meta.platforms = lib.platforms.all` — so the single input serves
both the Linux and the Darwin checks (util-linux, the runtime
wrapper's source, does not build for Darwin).

## Verification

Remote dispatch via the fleet-command fallback, building the
actual check at this PR's exact head (result recorded in a PR
comment when the run concludes).

Closes #2337
