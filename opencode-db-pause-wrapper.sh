#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# opencode-db-pause-wrapper.sh -- dependency-free entry barrier for the three
# timed OpenCode backup/guard LaunchAgents:
#   - org.nixos.opencode-db-guard-watch
#   - org.nixos.opencode-db-backup-hourly
#   - org.nixos.opencode-db-offsite
#
# Deliberately has ZERO reference to the switch-barrier manager package or
# canonical plist bundle so the Nix dependency graph stays strictly acyclic:
#   pause-wrapper -> job plists -> canonicalPlistBundle -> barrierManager.
#
# Fail-closed contract:
#   - Checks ${OPENCODE_DB_BARRIER_STATE:-$HOME/.local/state/opencode-db-guard/deploy-control}
#     (under Core's protected ~/.local/state/opencode-db-guard root) and
#     $state/PAUSED BEFORE running any guard, SQLite, snapshot, or export command.
#   - If parent dir or $state exists and is a symlink, not a real directory, not
#     owned by the current uid, or ($state) not mode 0700 -> fail closed (exit 0
#     without opening DB).
#   - If $state/PAUSED exists in ANY form (valid, empty, malformed, directory,
#     or symlink) -> fail closed (exit 0 without opening DB). Marker data is
#     NEVER sourced.
#   - Synchronous OpenChamber start gate (`opencode-db-guard gate`) is NOT
#     wrapped by this script and remains active before credential rotation.
set -eu

if [ $# -lt 1 ]; then
  echo "opencode-db-pause-wrapper: usage: opencode-db-pause-wrapper.sh CMD [ARGS...]" >&2
  exit 2
fi

barrier_dir="${OPENCODE_DB_BARRIER_STATE:-$HOME/.local/state/opencode-db-guard/deploy-control}"
barrier_parent="$(dirname "$barrier_dir")"
marker="$barrier_dir/PAUSED"

# The checked-in script is also run directly by developers and its fixture
# test. In the Nix package these paths are substituted to store paths; outside
# that build, resolve the host tools from PATH instead of invoking a literal
# @coreutils@ token (which used to silently break the permission probe).
coreutils_date='@coreutils@/bin/date'
coreutils_ls='@coreutils@/bin/ls'
if [ ! -x "$coreutils_date" ] || [ ! -x "$coreutils_ls" ]; then
  coreutils_date="$(command -v date || true)"
  coreutils_ls="$(command -v ls || true)"
  if [ -z "$coreutils_date" ] || [ -z "$coreutils_ls" ]; then
    echo "opencode-db-pause-wrapper: @coreutils@ substitution is missing and date/ls are unavailable on PATH" >&2
    exit 1
  fi
fi

log_skip() {
  echo "$("$coreutils_date" -u +%Y-%m-%dT%H:%M:%SZ) opencode-db-pause-wrapper: $1; skipping $2 without opening database" >&2
}

if [ -e "$barrier_parent" ] || [ -L "$barrier_parent" ]; then
  # The contract covers the parent too (#2760): a parent that exists as
  # a regular file (or another uid's directory) means $barrier_dir can
  # never exist under it, so checking only the state dir would skip
  # every guard and run the command fail-open.
  if [ -L "$barrier_parent" ] || [ ! -d "$barrier_parent" ] || [ ! -O "$barrier_parent" ]; then
    log_skip "barrier parent $barrier_parent is invalid (symlink, non-dir, or wrong owner); failing closed" "$1"
    exit 0
  fi
fi

if [ -e "$barrier_dir" ] || [ -L "$barrier_dir" ]; then
  if [ -L "$barrier_dir" ] || [ ! -d "$barrier_dir" ] || [ ! -O "$barrier_dir" ]; then
    log_skip "barrier dir $barrier_dir is invalid (symlink, non-dir, or wrong owner); failing closed" "$1"
    exit 0
  fi
  ls_line="$("$coreutils_ls" -ld -- "$barrier_dir" 2>/dev/null || true)"
  perms="${ls_line%"${ls_line#??????????}"}"
  if [ "$perms" != "drwx------" ]; then
    log_skip "barrier dir $barrier_dir has mode '$perms' (expected drwx------); failing closed" "$1"
    exit 0
  fi
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    log_skip "switch barrier marker $marker is present" "$1"
    exit 0
  fi
fi

exec "$@"
