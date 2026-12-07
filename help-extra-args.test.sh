#!/usr/bin/env bash
# Tests for the operator-script help contract (#1892, extended to the
# remaining three scripts from #1893): -h|--help is
# honored only as the sole argument. Every script below used to exit 0
# on `$1 == -h|--help` without looking at the rest of the command line,
# so `--help extra` and `-h --bogus` reported success while silently
# ignoring unaccounted input -- the same class #1830 (rebuild.sh) and
# #1888 (simple-rebuild.sh) fixed for their own parsers.
#
# Oracle per script (decidable, output + exit status):
#   <script> --help extra   -> exit 2, the extra argument is named
#   <script> -h --bogus     -> exit 2, --bogus is named
#   <script> --help         -> exit 0, usage printed
#   <script> -h             -> exit 0
# Help paths exit inside the argument parser, before any side effect;
# HOME is a scratch dir regardless.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared hermetic harness (design #1473; #2418 batch): scratch
# HOME/TMPDIR/XDG under one root, removed by its EXIT trap.
# shellcheck source=lib/test-harness.sh
. "$SELF_DIR/lib/test-harness.sh"
harness_init
TMP_ROOT="$HARNESS_ROOT"

failures=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}
ok() { echo "ok: $1"; }

SCRIPTS=(
  search.sh
  patch-vscode-insiders.sh
  install-vscode-patch-agent.sh
  var-folders-clean.sh
  backup-zed.sh
  code-install-extensions.sh
  full-clean.sh
  clean.sh
  symlinker.sh
  opencode-db-backup-prune.sh
  opencode-db-prune.sh
  opencode-db-vacuum.sh
  pkgs/brew-repair/brew-repair.sh
  pkgs/adopt/adopt.sh
  git-discover-repos
  git-maintain-repos
  spotlight-exclude-artifacts
)

for rel in "${SCRIPTS[@]}"; do
  script="$SELF_DIR/$rel"
  start=$failures

  out="$(bash "$script" --help extra 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || fail "$rel: --help extra expected exit 2, got $rc"
  grep -q "extra" <<<"$out" || fail "$rel: --help extra did not name the unaccounted argument"

  out="$(bash "$script" -h --bogus 2>&1)"; rc=$?
  [[ $rc -eq 2 ]] || fail "$rel: -h --bogus expected exit 2, got $rc"
  grep -q -- "--bogus" <<<"$out" || fail "$rel: -h --bogus did not name the unaccounted argument"

  out="$(bash "$script" --help 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || fail "$rel: --help alone expected exit 0, got $rc"
  [[ -n "$out" ]] || fail "$rel: --help alone printed no usage"

  out="$(bash "$script" -h 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] || fail "$rel: -h alone expected exit 0, got $rc"

  [[ $failures -eq $start ]] && ok "$rel: help honored only as the sole argument"
done

HARNESS_FAILURES="$failures"
[[ $failures -eq 0 ]] && echo "all help-extra-args tests passed"
harness_summary
