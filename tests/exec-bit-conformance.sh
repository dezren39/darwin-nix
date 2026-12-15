#!/usr/bin/env bash
# Exec-bit conformance guard (#2444; precedent #2338).
#
# PRs authored through routes that do not preserve file mode (the
# Git-API contents route) have repeatedly dropped mode 100755 ->
# 100644 from tracked shell scripts as an invisible side effect:
# #2338 lost it on symlinker.sh, and PRs #2423/#2424/#2431 lost it
# on eight more scripts in one morning. A normal diff read does not
# show the loss, so this guard pins the set of tracked *.sh files
# that are executable: every path below must be executable in the
# tree this script is run against (a git checkout, or the flake
# source copy, which preserves the executable bit). A new
# executable script must be added to the list in the same change
# that adds it; a script that stops being a directly-run entry
# point must be removed from the list deliberately, in the open.
#
# Usage: bash tests/exec-bit-conformance.sh [repo-root]
set -u
root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
failures=0
while IFS= read -r path; do
  [ -n "$path" ] || continue
  if [ ! -x "$root/$path" ]; then
    echo "exec-bit-conformance: $path is not executable (expected mode 100755)" >&2
    failures=$((failures + 1))
  fi
done <<'EXEC_FILES'
.github/scripts/failing-jobs.sh
.github/scripts/pm-dispatch-launch.sh
.github/scripts/pm-dispatch-launch.test.sh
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
git-discover-repos.test.sh
git-safe-directory.test.sh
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
opencode-db-snapshot.test.sh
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
pkgs/opencode-share/opencode-share.sh
pkgs/opencode-share/opencode-share.test.sh
rebuild-backup-zed.test.sh
rebuild-staging.test.sh
rebuild.sh
search.sh
search.test.sh
scripts/controlup-memory-kick.sh
simple-rebuild-phase-build.test.sh
simple-rebuild-token-race.test.sh
simple-rebuild.sh
simple-rebuild.test.sh
spotlight-exclude-artifacts.test.sh
symlink-scripts.test.sh
symlinker.sh
tests/controlup-memory-kick.sh
tests/failing-jobs-extraction.sh
tests/fmt-tidy-propagation.sh
tests/plannotator-setup-digest.sh
tests/workflow-dispatch-timeouts.sh
tmux-navigator.test.sh
var-folders-clean.sh
var-folders-clean.test.sh
EXEC_FILES
if [ "$failures" -gt 0 ]; then
  echo "exec-bit-conformance: $failures file(s) lost their executable bit" >&2
  exit 1
fi
echo "exec-bit-conformance: all tracked executable scripts are executable"
