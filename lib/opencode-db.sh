#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# opencode-db.sh -- shared library for opencode-db-prune.sh and
# opencode-db-vacuum.sh.
#
# Sourced, never executed (the lib/common.sh pattern). Holds everything
# the two destructive opencode-db tools must agree on: the writer
# detection that decides whether a write path may run while OpenCode
# holds the database (opencode_pids / opencode_list /
# opencode_running_count), the SQLite URI path escaping, and the small
# output helpers both tools print with (die / note / step / gb).
#
# Before #2456 each tool carried its own byte-identical copy of these
# helpers, so every writer-detection fix (#467, #828, #1816) had to land
# twice; a fix applied to one copy left the other tool with the old,
# weaker verdict while its own tests still passed.
#
# die() prefixes its message with $OPENCODE_DB_PROG, which the sourcing
# script sets before sourcing this file (each tool keeps its own name
# in its error output); it defaults to "opencode-db" when unset.

die() { printf '%s: %s\n' "${OPENCODE_DB_PROG:-opencode-db}" "$*" >&2; exit 1; }
note() { printf '  %s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
gb() { awk -v b="$1" 'BEGIN{ printf "%.2f GB", b/1073741824 }'; }

# Percent-encode the characters SQLite's URI parser treats specially
# in a path (% first, then ? and #), so a --db/--into path containing
# them opens the file actually named (#890). For sqlite3 CLI "file:"
# arguments, which are URIs, not SQL literals -- a single quote needs
# no escaping there.
uri_escape_path() {
  printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/?/%3f/g' -e 's/#/%23/g'
}

# Pids of opencode processes other than this script, the invocation
# chain that launched it, and its own children.
# Matching full cmdlines for opencode also matches this script: it is
# invoked as
# "bash ./opencode-db-prune.sh ..." / "bash ./opencode-db-vacuum.sh ..." -- "/opencode" appears in its own
# cmdline, and every command-substitution subshell inherits it, so a raw
# count includes the script itself (typically 2) and can never be 0
# (#465). Resolve each candidate's ancestry and drop any process that is this
# script ($$), is an ancestor of it (the launching shell/sudo/timeout --
# their cmdlines name this script too), or descends from it. $$ is the main
# script's pid even inside
# subshells (unlike $BASHPID), so the check holds from any call depth.
opencode_pids() {
  # One consistent snapshot of the process table, filtered in awk: with
  # pgrep + per-pid ps walks, the script's own forked-but-not-yet-exec'd
  # subshell images match during the snapshot and vanish before their
  # ancestry can be checked, leaking through as phantom processes.
  ps -eo pid=,ppid=,args= 2>/dev/null | awk -v self="$$" '
    {
      pid = $1 + 0; ppid = $2 + 0
      parent[pid] = ppid
      $1 = ""; $2 = ""
      # Clearing $1/$2 rebuilds $0 joined by OFS, so the stored cmdline
      # starts with spaces and the "(^|/)opencode" test below can never
      # anchor ^ at the real argv[0] -- a process started as a bare
      # "opencode" (the normal PATH invocation) was missed entirely
      # (#467). Trim the padding so cmd holds the true cmdline. The
      # match itself requires a boundary after the name ($ or space),
      # so argv[0]s that merely start with "opencode" (opencode-share,
      # opencode-server, opencodefoo) are not counted (#828).
      cmd[pid] = $0
      sub(/^ +/, "", cmd[pid])
      order[++n] = pid
    }
    END {
      # The invocation chain: self plus every ancestor of self.
      c = self
      for (d = 0; d < 32; d++) {
        chain[c] = 1
        if (!(c in parent)) break
        c = parent[c]
      }
      for (i = 1; i <= n; i++) {
        pid = order[i]
        if (cmd[pid] !~ "(^|/)opencode($| )") continue
        if (pid in chain) continue
        # Descendants of self (subshells, pipelines) are self too.
        c = pid; isself = 0
        for (d = 0; d < 32; d++) {
          if (c == self) { isself = 1; break }
          if (!(c in parent)) break
          c = parent[c]
        }
        if (isself) continue
        print pid
      }
    }'
  local -a _snap_status=("${PIPESTATUS[@]}")
  # A failed ps (or awk) means the snapshot is UNKNOWN, not empty
  # (#1816): propagate the failure so write-mode callers refuse instead
  # of reading silence as "no writer". PIPESTATUS is read explicitly so
  # the verdict does not depend on the caller's pipefail setting.
  [ "${_snap_status[0]}" -eq 0 ] && [ "${_snap_status[1]}" -eq 0 ]
}
opencode_list() {
  local pid
  for pid in $(opencode_pids); do
    ps -o pid=,args= -p "$pid" 2>/dev/null || printf '%s\n' "$pid"
  done
}

# Prints the count of candidate opencode processes, or "unknown" when
# the process snapshot failed (#1816). A failed or incomplete snapshot
# must never read as zero: zero is the one answer that licenses writes.
opencode_running_count() {
  local pids
  if ! pids="$(opencode_pids)"; then
    printf 'unknown\n'
    return 0
  fi
  if [ -z "$pids" ]; then
    printf '0\n'
  else
    printf '%s\n' "$pids" | wc -l | tr -d ' '
  fi
}
