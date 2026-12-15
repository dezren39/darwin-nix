#!/usr/bin/env bash
# Exec-bit conformance guard (#2444; precedent #2338; extended #2480).
#
# PRs authored through routes that do not preserve file mode (the
# Git-API contents route) have repeatedly dropped mode 100755 ->
# 100644 from tracked scripts as an invisible side effect: #2338
# lost it on symlinker.sh, and PRs #2423/#2424/#2431 lost it on
# eight more scripts in one morning. A normal diff read does not
# show the loss, so this guard pins the set of tracked executable
# files: every path in the manifest below must be executable in the
# tree this script is run against (a git checkout, or the flake
# source copy, which preserves the executable bit).
#
# #2480: the original manifest covered only *.sh files, so the
# extensionless entry points the repo runs directly (./adopt,
# ./git-discover-repos, ./symlink-commands, ...) and the executable
# Python scripts were exactly the files the guard could not see
# losing their bit. The manifest now covers every tracked mode-
# 100755 file, and when the tree is a git checkout the guard also
# derives the executable set from `git ls-files -s` and fails on
# drift in either direction:
#   - a tracked 100755 file missing from the manifest (a new entry
#     point landed without updating the list), and
#   - a manifest path whose index mode is not 100755 (the committed
#     bit dropped even if the working-tree bit was restored).
# A new executable file must be added to the manifest in the same
# change that adds it; a file that stops being a directly-run entry
# point must be removed from the manifest deliberately, in the open.
# A tracked 100755 file that is deliberately not a directly-run
# entry point belongs in the EXCEPTIONS list instead, with a reason.
#
# Usage: bash tests/exec-bit-conformance.sh [repo-root]
set -u
root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
failures=0

manifest="$(cat <<'EXEC_FILES'
.github/scripts/failing-jobs.sh
.github/scripts/pm-dispatch-launch.sh
.github/scripts/pm-dispatch-launch.test.sh
adopt
archive/tool-definitions-check.sh
backup-zed.sh
brew-adopt-unmanaged.sh
brew-adopt-unmanaged.test.sh
chromium-family-cdp.test.sh
clean.sh
code-install-extensions.sh
code-install-extensions.test.sh
context7-login.test.sh
gc-root-activation.test.sh
git-discover-repos
git-discover-repos.test.sh
git-maintain-repos
git-safe-directory.test.sh
install-determinate-nix
install-determinate-nix.test.sh
install-vscode-patch-agent.sh
install-vscode-patch-agent.test.sh
mcpx-agent-restart.test.sh
openchamber-deploy.test.sh
opencode-db-args.test.sh
opencode-db-backup-prune.sh
opencode-db-backup-prune.test.sh
opencode-db-backup.sh
opencode-db-backup.test.sh
opencode-db-guard.sh
opencode-db-guard.test.sh
opencode-db-pause-wrapper.sh
opencode-db-pids.test.sh
opencode-db-prune.sh
opencode-db-prune.test.sh
opencode-db-snapshot.py
opencode-db-snapshot.test.sh
opencode-db-switch-barrier.py
opencode-db-switch-barrier.test.sh
opencode-db-vacuum.sh
opencode-db-vacuum.test.sh
opencode-litestream-cli.sh
opencode-litestream-drill.test.sh
opencode-litestream-preflight.sh
opencode-notifier-deploy.test.sh
opencode-prune-report.test.sh
opencode-tmp-guard.test.sh
patch-vscode-insiders.sh
patch-vscode-insiders.test.sh
pkgs/adopt/adopt.sh
pkgs/adopt/adopt.test.sh
pkgs/agy-acp-units/agy-auth-verify-unit.sh
pkgs/agy-acp-units/agy-auth-verify-unit.test.sh
pkgs/alt-tab-debug.test.sh
pkgs/brew-repair/brew-repair.sh
pkgs/brew-repair/brew-repair.test.sh
pkgs/bun-bin/check-pin-sync.py
pkgs/bun-bin/check-pin-sync.test.py
pkgs/opencode-share/opencode-share.sh
pkgs/opencode-share/opencode-share.test.sh
pkgs/rustdesk-units/rd-picker-autogrant.py
rebuild-backup-zed.test.sh
rebuild-staging.test.sh
rebuild.sh
scripts/controlup-memory-kick.sh
search.sh
search.test.sh
simple-rebuild-phase-build.test.sh
simple-rebuild-token-race.test.sh
simple-rebuild.sh
simple-rebuild.test.sh
spotlight-exclude-artifacts
spotlight-exclude-artifacts.test.sh
symlink-commands
symlink-plugins
symlink-scripts.test.sh
symlinker.sh
tests/controlup-memory-kick.sh
tests/exec-bit-conformance.sh
tests/exec-bit-conformance.test.sh
tests/failing-jobs-extraction.sh
tests/fmt-tidy-propagation.sh
tests/plannotator-setup-digest.sh
tests/workflow-dispatch-timeouts.sh
tmux-navigator.test.sh
var-folders-clean.sh
var-folders-clean.test.sh
EXEC_FILES
)"

# Tracked mode-100755 files deliberately NOT required to be
# executable entry points. Empty today: every tracked executable is
# a directly-run script. Add a path here — with a reason in the
# commit that adds it — instead of silently leaving it out of the
# manifest.
exceptions="$(cat <<'EXEC_EXCEPTIONS'
EXEC_EXCEPTIONS
)"

declare -A in_manifest=() in_exceptions=()
while IFS= read -r path; do
  [ -n "$path" ] && in_manifest["$path"]=1
done <<< "$manifest"
while IFS= read -r path; do
  [ -n "$path" ] && in_exceptions["$path"]=1
done <<< "$exceptions"

# Check 1: every manifest path is executable in this tree. This is
# the only check available against the flake source copy, which has
# no .git but preserves the bit.
while IFS= read -r path; do
  [ -n "$path" ] || continue
  if [ ! -x "$root/$path" ]; then
    echo "exec-bit-conformance: $path is not executable (expected mode 100755)" >&2
    failures=$((failures + 1))
  fi
done <<< "$manifest"

# Check 2 (git checkouts only): the manifest must agree with the
# index. `git ls-files -s -z` gives "<mode> <sha> <stage>\t<path>"
# records, NUL-delimited so paths containing newlines survive.
if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  declare -A index_mode=()
  while IFS= read -r -d '' record; do
    meta="${record%%$'\t'*}"
    path="${record#*$'\t'}"
    index_mode["$path"]="${meta%% *}"
  done < <(git -C "$root" ls-files -s -z)
  for path in "${!index_mode[@]}"; do
    if [ "${index_mode[$path]}" = "100755" ] \
      && [ -z "${in_manifest[$path]:-}" ] \
      && [ -z "${in_exceptions[$path]:-}" ]; then
      echo "exec-bit-conformance: $path is tracked mode 100755 but is missing from the exec-bit manifest" >&2
      failures=$((failures + 1))
    fi
  done
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ -n "${index_mode[$path]:-}" ] && [ "${index_mode[$path]}" != "100755" ]; then
      echo "exec-bit-conformance: $path is tracked mode ${index_mode[$path]}, not 100755 (executable bit dropped in the index)" >&2
      failures=$((failures + 1))
    fi
  done <<< "$manifest"
fi

if [ "$failures" -gt 0 ]; then
  echo "exec-bit-conformance: $failures exec-bit conformance failure(s)" >&2
  exit 1
fi
echo "exec-bit-conformance: all tracked executable files are executable and listed"
