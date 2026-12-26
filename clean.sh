#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# clean.sh — reclaim disk: caches, logs, build artifacts, then git maintenance.
#
# STRUCTURE
#   1. system/user caches (brew, nix, docker, package managers, macOS)
#   2. logs
#   3. per-repo work: .trash, build artifacts, Spotlight markers
#   4. git maintenance, last, because it is the slowest part
#
# Discovery for step 3/4 is shared with git-maintain-repos and
# spotlight-exclude-artifacts via ./git-discover-repos, and the directory-name
# lists come from lib/common.sh. None of the three keeps its own copy.

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Sourced up front (not at first use further down) because the argument
# parser below uses lib/common.sh's guard helpers (arg_die and friends).
# shellcheck source=lib/common.sh
. "$SELF_DIR/lib/common.sh"
ARG_PROGRAM="clean.sh"
outcome_init "$ARG_PROGRAM"
# Every idle probe runs `git status` in repositories and worktrees that live
# agent sessions are using. Without this, each status refreshes the index
# under index.lock, and a session's own `git add`/`commit` that lands in the
# same instant fails with "index.lock: File exists". Read-only probes must
# not take that lock (2026-12-08 review).
export GIT_OPTIONAL_LOCKS=0
# And no fsmonitor daemons left behind (see git_env_no_fsmonitor in
# lib/common.sh); as_user carries the setting across sudo.
git_env_no_fsmonitor

# ---------------------------------------------------------------------------
# Flags. Vocabulary matches git-maintain-repos and spotlight-exclude-artifacts.
# ---------------------------------------------------------------------------
SCOPE="auto"          # auto | system | no-system
AUTO_SET=0
SCOPE_SET=0
SYSTEM_SET=0
NO_SYSTEM_SET=0
DEPTH_SET=0
DOCKER_AGE_SET=0
FOLLOW_YES_SET=0
FOLLOW_NO_SET=0
RECURSIVE_YES_SET=0
RECURSIVE_NO_SET=0
TARGET_PATH=""
TARGET_SET=0
DEPTH_LIMIT=""
FOLLOW=""
DRY_RUN=0
DO_MAINTENANCE=1
MAINT_DEPTH="--deep"
REPO_FLAGS_USED=""
USE_SUDO=""          # empty = decide from --dry-run
CLEAN_TMPDIR="${CLEAN_TMPDIR:-0}"   # opt-in: wipe /private/var/folders
VAR_FOLDERS_ROOT="${VAR_FOLDERS_ROOT:-/private/var/folders}" # var-folders root for the --tmpdir sweep AND the opencode scratch sweep/discovery roots below (env seam so tests can point it at a fixture, #1346)
BREW_DRIFT_FAILURES=0  # incremented by brew_cask_drift_check when `brew list --cask` fails (#1918)
MAS_DRIFT_FAILURES=0   # incremented by mas_app_drift_check when `mas list` fails (#2018)
EVAL_CACHE_FAILURES=0  # incremented by sweep_eval_caches when the Tier-3 freshness `find` fails (#2167)
IDLE_PROBE_FAILURES=0  # incremented by fresh_probe when a freshness `find` fails (#2253, #2286)
EXPIRE_REFLOG="${EXPIRE_REFLOG:-0}" # opt-in: force reflog expiry during maintenance
DOCKER_AGE_DAYS="${DOCKER_AGE_DAYS:-}"  # set = age-scoped docker prune, VM preserved
PRUNE_UNKNOWN_SCRATCH="${PRUNE_UNKNOWN_SCRATCH:-0}" # opt-in: delete, not just flag, the name-blind catch-all
UNKNOWN_SCRATCH_MIN_MB="${UNKNOWN_SCRATCH_MIN_MB:-500}"
UNKNOWN_SCRATCH_STALE_DAYS="${UNKNOWN_SCRATCH_STALE_DAYS:-7}"
# --only-unknown-scratch: skip everything else in the script and just run
# that one sweep against both scratch roots, then exit. For trying it (with
# or without --prune-unknown-scratch) without paying for docker/brew/git
# maintenance/etc. first.
ONLY_UNKNOWN_SCRATCH="${ONLY_UNKNOWN_SCRATCH:-0}"
# --only-tmpdir: skip everything else in the script and just run the
# /private/var/folders sweep (run_tmpdir_sweep below), then exit with
# its result. The isolated form of --tmpdir, for trying the sweep (or
# driving it from tests) without paying for HALF 1's docker/brew/git
# maintenance first -- a plain `--system --tmpdir` test run would do
# real host cleanup outside any fixture before reaching the sweep.
ONLY_TMPDIR="${ONLY_TMPDIR:-0}"
# Opt-in: each of these destroys something the user, a running agent
# session or a test run may still depend on, so none runs by default.
# --empty-trash: ~/.Trash once held a 24 GiB database copy the user had not
# decided on. --package-caches: package-manager caches (bun, uv, npm, go,
# yarn, pip, ...). Venvs and node_modules are APFS clones of these caches,
# so a clean while agents run frees ~30% of it and they re-download all of
# it (measured 2026-12-08: `uv cache clean` freed 0.34 of 1.2 GiB, and the
# cache held 0.81 GiB again 20 minutes later).
EMPTY_TRASH=0
PACKAGE_CACHES=0
# Collects every name-blind catch-all hit (flagged or, with
# --prune-unknown-scratch, deleted) for the report printed at the very end.
# A plain array, not a file: this runs once per invocation, in one process,
# no subshell boundary separates the sweep from the final report.
UNKNOWN_SCRATCH_HITS=()

usage() {
  cat <<'EOF'
clean.sh — reclaim disk space

USAGE
  ./clean                          everything (default; same as --auto)
  ./clean --path DIR               per-repo work for DIR only
  ./clean --system                 caches/logs only, touch no repositories
  ./clean --no-system              repositories only, skip caches/logs
  ./clean --dry-run                report, change nothing

SCOPE (mutually exclusive; --auto names the default)
  --auto            Caches + logs + repositories. Passing it with --system or
                    --no-system is an error.
  --system          Caches, logs, package managers, colima. No repositories.
  --no-system       Repository half only: .trash, artifacts, markers, git
                    maintenance across the full discovered set.

DISCOVERY (shared with git-maintain-repos / spotlight-exclude-artifacts)
  --path DIR        Restrict repository work to DIR. Skips the cache/log half
                    and the global maintenance --system pass. Implies
                    --no-follow.
  --recursive       Descend without limit. Default.
  --no-recursive    Equivalent to --depth 1 (path + direct children).
  --depth N         Explicit find -maxdepth.
  --follow          Hop worktree -> real repo -> its other worktrees.
                    Default under --auto.
  --no-follow       Stay put. Default under --path.

MAINTENANCE
  --no-git-maintenance
                    Skip the git-maintain-repos pass entirely, leaving clean.sh
                    doing exactly what it did before maintenance was wired in.
                    Synonyms: --no-maintenance, --no-git.
  --quick           Run maintenance at --quick instead of --deep.
  --dry-run         Print what would happen; deletes nothing.

OPT-IN DESTRUCTION (all off by default)
  --tmpdir          Also wipe /private/var/folders, the live per-user temp
                    directory. ~350 MB here, and it takes $TMPDIR out from
                    under processes that are running right now. The OS sweeps
                    this path on its own anyway. Refused while an OpenCode
                    session's directory resolves to a place under it.
  --docker-age N    Age-scoped docker cleanup: remove images and build cache
                    unused for more than N days, and anonymous dangling
                    volumes older than that. Without it: unused images and
                    build cache, plus anonymous dangling volumes. Containers,
                    named volumes and the colima VM are never touched.
  --expire-reflog   Force `git reflog expire` during --deep maintenance.
                    Measured 0 MB of reclaim across the largest repos here:
                    almost nothing is held by reflog alone. Without it, gc
                    still expires at git's defaults (90d / 30d unreachable).
  --opencode-root-scratch
                    Also sweep ~/.local/share/opencode itself for stray
                    one-off dirs sessions sometimes drop there directly
                    (gated the same as tmp/opencode: idle age +
                    clean/pushed). Off by default: the protected-name list
                    this checks against can go stale as opencode adds new
                    top-level files, so this is opt-in and worth a --dry-run
                    first.
  --prune-unknown-scratch
                    Without this flag, large+old scratch entries that match
                    NO known name pattern (generic mktemp output, random
                    throwaway dirs) are only FLAGGED -- reported in a list at
                    the end, never deleted, because "looks generic and old"
                    is weaker evidence than a known tool's own naming
                    convention. Pass this to actually delete what the flagged
                    report would have listed (still gated on age, size, and
                    no open handle -- see UNKNOWN_SCRATCH_* below).
  --only-unknown-scratch
                    Run JUST the name-blind catch-all above, against both
                    scratch roots, then print the report and exit --
                    everything else in this script (docker, brew, uv/bun,
                    git maintenance, the named-pattern sweep, all of it) is
                    skipped. For trying the catch-all on its own, cheaply:
                    no sudo prompt (nothing it touches is root-owned),
                    combine with --dry-run or --prune-unknown-scratch the
                    same as a full run.
  --only-tmpdir     Run JUST the /private/var/folders sweep above, then
                    exit with its result (non-zero when the sweep reports
                    deletion failures) -- everything else in this script
                    is skipped. The isolated form of --tmpdir: no HALF 1
                    system cleanup runs first, so it is safe to point at
                    a fixture (see VAR_FOLDERS_ROOT) from tests.
  --empty-trash     Also empty ~/.Trash (and root's). Off by default: the
                    Trash is where the user parks things they have not
                    decided to lose yet.
  --package-caches  Also clear package-manager caches: bun, uv (prune), npm,
                    pnpm, yarn, go (build and module caches), cargo, pip,
                    deno, composer, nuget, and the language-cache dirs under
                    ~. Off by default: venvs and node_modules are APFS clones
                    of these caches, so a clean while agents run frees ~30%
                    and they re-download 100% (measured 2026-12-08). Even
                    with it, bun/go are skipped while a bun/go/gopls runs.

NEVER, IN ANY MODE
  Anything inside a tree an OpenCode session uses (live or archived), a
  locked git worktree, or a tree whose name the operators' notes mention
  (~/.local/share/opencode/lead, tmp/opencode/program); ~/Library/Caches or
  ~/Library/Logs wholesale; a docker container or named volume; a colima VM.

TUNABLES (environment)
  (validated at startup: a non-integer value — or 0 where 0 is not
  meaningful — is rejected with exit 2 before anything runs)
  ARTIFACT_STALE_DAYS       default 1   repo/worktree idle period before artifacts
                                        are removed (paired with a clean-tree check)
  HOME_ARTIFACT_STALE_DAYS  default 7   same, for artifact dirs directly in ~, where
                                        no repository gate applies
  OPENCODE_TMP_STALE_DAYS       default 7   age gate for loose entries in
                                        ~/.local/share/opencode/tmp/opencode,
                                        git-gated like HOME_ARTIFACT_STALE_DAYS
  OPENCODE_WORKTREE_STALE_DAYS  default 7   same, for
                                        ~/.local/share/opencode/worktree
  OPENCODE_ROOT_STALE_DAYS      default 7   same, for stray entries dropped
                                        directly in ~/.local/share/opencode
                                        (app's own files/dirs are protected;
                                        requires --opencode-root-scratch)
  CACHE_STALE_DAYS     default 3   age gate for nix caches / flake GC roots
  LOG_STALE_DAYS       default 0   0 = drop all logs, N = keep last N days
  SHORT_SCRATCH_STALE_HOURS default 8   age gate (hours) for tool-prefixed
                                        single-run fixture dirs in
                                        ~/.local/share/opencode/tmp AND
                                        /private/var/folders/*/*/T (always
                                        on, not behind --tmpdir)
  PG_SCRATCH_STALE_HOURS    default 8   age gate (hours) for ad hoc postgres
                                        data dirs (by PG_VERSION marker),
                                        found at the top of either scratch
                                        root above OR inside any discovered
                                        repo/worktree; paired with an lsof
                                        open-handle check either way, so a
                                        running cluster stays safe regardless
  ACTIVE_ARTIFACT_STALE_HOURS default 8 age gate (hours) for a cache artifact
                                        (.venv, node_modules, .cache, ...)
                                        inside a repo/worktree whose SOURCE
                                        is dirty or recently touched -- the
                                        repo being active no longer protects
                                        its build caches once they're this
                                        stale and nothing has them open
  UNKNOWN_SCRATCH_MIN_MB   default 500  size floor (MB) for the name-blind
                                        catch-all in the two scratch roots --
                                        below this, "generic and old" isn't
                                        worth a report entry
  UNKNOWN_SCRATCH_STALE_DAYS default 7  age floor (days, own mtime + no open
                                        handle) for that same catch-all;
                                        matches the worktree-removal window,
                                        not the 8h tool-fixture windows above,
                                        since a generic name carries no tool
                                        lifecycle evidence to lean on
EOF
}

# The parser below consumes "$@" (shift in the loop), so capture the
# original arguments first: the privilege block re-executes "$0" with
# these, so the root run re-parses the user's full CLI intent (#1313).
# Mirroring every parser-set variable into the carried env instead
# silently lost each flag nobody had mirrored yet.
ORIGINAL_ARGS=("$@")

while [ $# -gt 0 ]; do
  case "$1" in
    --auto)           AUTO_SET=1 ;;
    --system)         { arg_conflict --system --no-system "$NO_SYSTEM_SET"; SCOPE="system"; SCOPE_SET=1; SYSTEM_SET=1; } ;;
    --no-system)      { arg_conflict --system --no-system "$SYSTEM_SET"; SCOPE="no-system"; SCOPE_SET=1; NO_SYSTEM_SET=1; } ;;
    --path)           { arg_require_value "$1" "${2:-}"; [ "$TARGET_SET" -eq 0 ] || arg_die "unexpected argument: $1 (target already set to $TARGET_PATH)"; TARGET_PATH="$2"; TARGET_SET=1; arg_used REPO_FLAGS_USED --path; shift; } ;;
    --recursive|--walk) { arg_conflict --recursive --no-recursive "$RECURSIVE_NO_SET"; arg_conflict --depth --recursive "$DEPTH_SET"; arg_used REPO_FLAGS_USED --recursive; DEPTH_LIMIT=""; RECURSIVE_YES_SET=1; } ;;
    --no-recursive|--no-walk) { arg_conflict --recursive --no-recursive "$RECURSIVE_YES_SET"; arg_conflict --depth --no-recursive "$DEPTH_SET"; DEPTH_LIMIT=1; RECURSIVE_NO_SET=1; arg_used REPO_FLAGS_USED --no-recursive; } ;;
    --depth)          { arg_require_value "$1" "${2:-}"; arg_conflict --depth --recursive "$RECURSIVE_YES_SET"; arg_conflict --depth --no-recursive "$RECURSIVE_NO_SET"; arg_once "$1" DEPTH_SET; DEPTH_LIMIT="$2"; arg_used REPO_FLAGS_USED --depth; shift; } ;;
    --follow)         { arg_conflict --follow --no-follow "$FOLLOW_NO_SET"; FOLLOW=1; FOLLOW_YES_SET=1; arg_used REPO_FLAGS_USED --follow; } ;;
    --no-follow)      { arg_conflict --follow --no-follow "$FOLLOW_YES_SET"; FOLLOW=0; FOLLOW_NO_SET=1; arg_used REPO_FLAGS_USED --no-follow; } ;;
    --sudo)           USE_SUDO=1 ;;
    --tmpdir)         CLEAN_TMPDIR=1 ;;
    --expire-reflog)  { EXPIRE_REFLOG=1; arg_used REPO_FLAGS_USED --expire-reflog; } ;;
    --docker-age)     { arg_require_value "$1" "${2:-}"; arg_once "$1" DOCKER_AGE_SET; DOCKER_AGE_DAYS="$2"; shift; } ;;
    --opencode-root-scratch) CLEAN_OPENCODE_ROOT=1 ;;
    --prune-unknown-scratch) PRUNE_UNKNOWN_SCRATCH=1 ;;
    --only-unknown-scratch) ONLY_UNKNOWN_SCRATCH=1 ;;
    --only-tmpdir)    ONLY_TMPDIR=1 ;;
    --empty-trash)    EMPTY_TRASH=1 ;;
    --package-caches) PACKAGE_CACHES=1 ;;
    --no-sudo)        USE_SUDO=0 ;;
    --no-git-maintenance|--no-maintenance|--no-git) { DO_MAINTENANCE=0; arg_used REPO_FLAGS_USED "$1"; } ;;
    --quick)          { MAINT_DEPTH="--quick"; arg_used REPO_FLAGS_USED --quick; } ;;
    --dry-run)        DRY_RUN=1 ;;
    -h|--help)        { if [[ $# -gt 1 ]]; then arg_die "unexpected argument: $2"; fi; usage; exit 0; } ;;
    -*)               echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)                { [ -n "$1" ] || arg_die "empty positional argument (target must not be empty)"; [ "$TARGET_SET" -eq 0 ] || arg_die "unexpected argument: $1 (target already set to $TARGET_PATH)"; TARGET_PATH="$1"; TARGET_SET=1; } ;;
  esac
  shift
done

# --depth is forwarded verbatim to find -maxdepth (via git-discover-repos),
# where a non-numeric value fails mid-walk and 0 silently means "the path
# itself only". Judge it whole, at parse time, with the shared arg_decimal
# helper (lib/common.sh), like opencode-db-prune.sh judges
# --protect-days/--batch (#830); the INT_MAX range backstop is #858's.
# Empty means unbounded (--recursive). This judge is the same in all four
# discovery-vocabulary scripts.
if [ -n "$DEPTH_LIMIT" ]; then
  arg_decimal DEPTH_LIMIT --depth "$DEPTH_LIMIT" positive
fi

# --no-recursive (a depth-1 walk) + --follow is the combination
# git-discover-repos rejects at exit 2; an explicit --depth 1 with
# --follow is the same combination in discover's vocabulary. Judge it
# here, at parse time (#1276, mirroring #1268 in git-maintain-repos /
# spotlight-exclude-artifacts): forwarding it used to be invisible
# because the discovery pass discarded discover's stderr, so the run
# reported "0 repos" and exited 0 while the caches half ran.
if [ "$DEPTH_LIMIT" = "1" ] && [ "$FOLLOW" = "1" ]; then
  echo "clean.sh: --no-recursive conflicts with --follow" >&2
  echo "          (git-discover-repos rejects a depth-1 walk that follows symlinks; use --depth N with N>1 for a bounded walk plus following)" >&2
  exit 2
fi

# --docker-age is used only in bash arithmetic ($((DOCKER_AGE_DAYS * 24)) and
# the volume cutoff), where a bare word silently evaluates to 0 -- so
# `--docker-age abc` used to collapse the age filter to until=0h and prune
# EVERYTHING, and junk like 10junk/1.5 aborted mid-run with a raw arithmetic
# error (#829). Judge it whole, at parse time, with arg_decimal (which also
# normalises the judged form, #881, and caps at INT_MAX so the * 86400 use
# sites cannot wrap, #862). Covers the DOCKER_AGE_DAYS env var too.
if [ -n "$DOCKER_AGE_DAYS" ]; then
  arg_decimal DOCKER_AGE_DAYS --docker-age "$DOCKER_AGE_DAYS" positive
fi

# The numeric env tunables (see TUNABLES in usage) gate deletion — age,
# idle and size floors — and reach three kinds of use site, each of which
# fails differently on a junk value (#837): bash arithmetic silently
# evaluates a bare word to 0 (the age gate vanishes), a find -mtime/-mmin
# argument errors while the idle checks discard stderr and read the empty
# result as "nothing modified recently" (the idle gate inverts), and an
# integer test errors into the wrong branch. #829 judged DOCKER_AGE_DAYS
# alone; judge every remaining tunable the same way, here at parse time,
# before any sweep runs and before the sudo re-exec below forwards the
# values via --preserve-env. Most must be positive; 0 is meaningful for
# LOG_STALE_DAYS (documented "0 = drop all logs") and for the NIX_KEEP_*
# pair (NIX_KEEP_DAYS=0 is the documented scorched-earth nix GC mode, and
# NIX_KEEP_GENS=0 means the current generation alone satisfies the keep
# floor), so those are judged non-negative (#871). Unset or empty is fine
# and skips the check: the later
# ${VAR:-default} assignments supply a known-good literal, and an empty
# env value takes that default the same way.
_clean_positive_vars="ARTIFACT_STALE_DAYS HOME_ARTIFACT_STALE_DAYS CACHE_STALE_DAYS OPENCODE_TMP_STALE_DAYS OPENCODE_WORKTREE_STALE_DAYS OPENCODE_ROOT_STALE_DAYS SHORT_SCRATCH_STALE_HOURS PG_SCRATCH_STALE_HOURS ACTIVE_ARTIFACT_STALE_HOURS PYTEST_KEEP_HOURS UNKNOWN_SCRATCH_MIN_MB UNKNOWN_SCRATCH_STALE_DAYS"
for _v in $_clean_positive_vars; do
  _val="${!_v:-}"
  [ -n "$_val" ] || continue
  # arg_decimal judges digits/range (INT_MAX backstop, #862) and writes
  # back the normalised decimal (#881), naming the variable.
  arg_decimal "$_v" "$_v" "$_val" positive
done
unset _clean_positive_vars _v _val
# Non-negative tunables: 0 is a documented, meaningful value for each of
# these (see the header comment above), so they are judged like the
# positive tunables but without the -gt 0 test (#871).
_clean_nonnegative_vars="LOG_STALE_DAYS NIX_KEEP_DAYS NIX_KEEP_GENS"
for _v in $_clean_nonnegative_vars; do
  _val="${!_v:-}"
  [ -n "$_val" ] || continue
  # Same judge as the positive tunables, without the > 0 test (#871);
  # normalisation keeps the blessed NIX_KEEP_DAYS=000 scorched-earth
  # form: it becomes 0 and still selects that branch.
  arg_decimal "$_v" "$_v" "$_val" non-negative
done
unset _clean_nonnegative_vars _v _val

# --system touches no repositories, so repository-scoped flags are meaningless
# alongside it. Erroring beats silently ignoring them. The accumulator
# and the judge are the shared mode-effectiveness mechanism in
# lib/common.sh (design #1722, #1723); the parser arms above declare
# class membership with arg_used.
if [ "$SCOPE" = "system" ]; then
  arg_refuse_in_mode --system repository-scoped "$REPO_FLAGS_USED" "--system does caches/logs only and opens no repository"
fi

# --dry-run writes nothing, so it should not demand a password. --sudo forces
# escalation anyway; combined with --dry-run that is a no-op and says so.
# --only-unknown-scratch never touches a root-owned path either (both
# scratch roots are entirely user-owned), so it gets the same default.
if [ -z "$USE_SUDO" ]; then
  if [ "$DRY_RUN" = "1" ] || [ "${ONLY_UNKNOWN_SCRATCH:-0}" = "1" ]; then USE_SUDO=0; else USE_SUDO=1; fi
elif [ "$USE_SUDO" = "1" ] && [ "$DRY_RUN" = "1" ]; then
  echo "clean.sh: --sudo with --dry-run is a no-op (nothing is written either way)" >&2
fi

if [ "$AUTO_SET" = "1" ] && [ "$SCOPE_SET" = "1" ]; then
  echo "clean.sh: --auto conflicts with --system/--no-system" >&2
  echo "          (--auto just names the default: caches + logs + repositories)" >&2
  exit 2
fi
# --path is inherently repository-scoped.
[ -n "$TARGET_PATH" ] && [ "$SCOPE" = "auto" ] && SCOPE="no-system"

DO_CACHES=1; DO_REPOS=1
case "$SCOPE" in
  system)    DO_REPOS=0 ;;
  no-system) DO_CACHES=0 ;;
esac

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# Gate each color by the stream its helper writes to: warn is stderr, info is
# stdout. NO_COLOR disables both (https://no-color.org) -- Palette (#1465).
set_output_colors() {
  C_WARN=''; C_WARN_OFF=''; C_INFO=''; C_INFO_OFF=''
  if [[ -z "${NO_COLOR:-}" && -t 2 ]]; then
    C_WARN=$'\033[1;33m'; C_WARN_OFF=$'\033[0m'
  fi
  if [[ -z "${NO_COLOR:-}" && -t 1 ]]; then
    C_INFO=$'\033[0;36m'; C_INFO_OFF=$'\033[0m'
  fi
}
set_output_colors
warn() { printf '%s⚠️  %s%s\n' "$C_WARN" "$*" "$C_WARN_OFF" >&2; }
info() { printf '%sℹ️  %s%s\n' "$C_INFO" "$*" "$C_INFO_OFF"; }

get_free_bytes() { df -k / | awk 'NR==2 {print $4 * 1024}'; }

# On Apple Silicon the real prefix is /opt/homebrew. A stale /usr/local/bin/brew
# can shadow it on PATH -- it did here, so `brew cleanup` was running against an
# almost-empty prefix (1 cask) while the actual install had 71. Always resolve
# the prefix with the most casks rather than trusting PATH.
real_brew() {
  local best="" bestn=-1 p n
  # CLEAN_BREW is a test seam (same pattern as CLEAN_APPS_DIR below):
  # production leaves it unset and the search below picks the prefix.
  if [ -n "${CLEAN_BREW:-}" ]; then printf '%s' "$CLEAN_BREW"; return; fi
  for p in /opt/homebrew/bin/brew /usr/local/bin/brew "$(command -v brew 2>/dev/null)"; do
    [ -x "$p" ] || continue
    n=$(ls "$("$p" --prefix 2>/dev/null)/Caskroom" 2>/dev/null | wc -l | tr -d ' ')
    [ "${n:-0}" -gt "$bestn" ] && { bestn="${n:-0}"; best="$p"; }
  done
  printf '%s' "$best"
}
brew_cleanup() {
  local b; b="$(real_brew)"
  if [ -z "$b" ]; then info "brew not installed, skipping"; return 0; fi
  echo "🍺 brew cleanup ($b, prefix $("$b" --prefix 2>/dev/null))"
  "$b" cleanup --prune=all || warn "brew cleanup failed"
}

human_size() {
  local bytes=$1
  if (( bytes >= 1073741824 )); then printf "%.2f GB" "$(echo "scale=2; $bytes / 1073741824" | bc)"
  elif (( bytes >= 1048576 )); then printf "%.2f MB" "$(echo "scale=2; $bytes / 1048576" | bc)"
  else printf "%d KB" "$(( bytes / 1024 ))"; fi
}

# Portable stat helpers (#1068). clean.sh targets macOS, where stat is
# BSD: GNU-only `stat -c` fails there ("illegal option -- c"), and with
# 2>/dev/null on the call the failure silently emptied the value. Try the
# BSD form first and validate its shape -- GNU stat also accepts -f but
# with file-system semantics, so an unvalidated BSD attempt can return
# plausible-looking garbage there -- then fall back to GNU.
stat_mtime_epoch() { # <path> -> mtime as epoch seconds (empty on failure)
  local _v
  _v="$(stat -f '%m' "$1" 2>/dev/null)" && case "$_v" in ''|*[!0-9]*) ;; *) printf '%s' "$_v"; return 0 ;; esac
  stat -c '%Y' "$1" 2>/dev/null # GNU fallback (BSD form above is primary)
}
stat_birth_time() { # <path> -> birth time "YYYY-MM-DD HH:MM:SS" (empty if unknown)
  local _v
  _v="$(stat -f '%SB' -t '%Y-%m-%d %H:%M:%S' "$1" 2>/dev/null)" && case "$_v" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' '[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) printf '%s' "$_v"; return 0 ;; esac
  _v="$(stat -c '%w' "$1" 2>/dev/null)"; [ "$_v" = "-" ] && _v=""
  printf '%s' "${_v%%.*}"
}
stat_mtime_time() { # <path> -> mtime as "YYYY-MM-DD HH:MM:SS" (empty on failure)
  local _v
  _v="$(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$1" 2>/dev/null)" && case "$_v" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' '[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) printf '%s' "$_v"; return 0 ;; esac
  _v="$(stat -c '%y' "$1" 2>/dev/null)"
  printf '%s' "${_v%%.*}"
}

# Every destructive action funnels through these so --dry-run is honoured
# uniformly and a missing tool warns instead of aborting the run.
run() {
  if [ "$DRY_RUN" = "1" ]; then echo "  would run: $*"; return 0; fi
  "$@"
}
del() {
  local p
  for p in "$@"; do
    [ -e "$p" ] || [ -L "$p" ] || continue
    if [ "$DRY_RUN" = "1" ]; then echo "  would delete: ${p/#$HOME/\~}"; continue; fi
    chmod -R u+w "$p" 2>/dev/null
    rm -rf "$p" 2>/dev/null || warn "could not fully remove $p"
  done
}

# git_checkout_keep_reason <dir> -- guard for deleting a git checkout
# wholesale (#2040): prints WHY the checkout must be kept and returns 0
# when it holds work that exists nowhere else (uncommitted changes, stash
# entries, or commits no remote has); returns 1 silently when deletion is
# safe (path absent, not a git work tree, or clean with every commit on
# some remote). Like dir_has_open_handles (#1803) it fails CLOSED: when
# git cannot answer, the reason is the failure itself, so an unverifiable
# checkout is kept, never deleted on a guess.
git_checkout_keep_reason() {
  local dir="$1"
  [ -d "$dir" ] || return 1
  [ -e "$dir/.git" ] || return 1
  if ! have git; then echo "git is unavailable, so its state cannot be verified"; return 0; fi
  local porcelain
  if ! porcelain="$(as_user git -C "$dir" status --porcelain 2>/dev/null)"; then
    echo "git status failed, so its state cannot be verified"; return 0
  fi
  if [ -n "$porcelain" ]; then echo "it has uncommitted changes"; return 0; fi
  local stash_entries
  if ! stash_entries="$(as_user git -C "$dir" stash list 2>/dev/null)"; then
    echo "git stash list failed, so its stash state cannot be verified"; return 0
  fi
  if [ -n "$stash_entries" ]; then echo "it has stash entries"; return 0; fi
  # The rev-list probe below can never see stash commits (it starts from
  # branches/HEAD, and refs/stash is neither), so this probe is the only
  # protection stashed work has. A surviving stash ref with an empty list,
  # or a damaged ref whose reflog remains (#2110), still means stashed
  # work may exist nowhere else -- keep on either trace.
  if as_user git -C "$dir" rev-parse --verify -q refs/stash >/dev/null 2>&1; then
    echo "it has a stash ref"; return 0
  fi
  local git_dir=""
  if git_dir="$(as_user git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null)" \
    && [ -s "$git_dir/logs/refs/stash" ]; then
    echo "it has a stash reflog"; return 0
  fi
  if as_user git -C "$dir" rev-parse --verify -q HEAD >/dev/null 2>&1; then
    local unpushed
    if ! unpushed="$(as_user git -C "$dir" rev-list --branches HEAD --not --remotes 2>/dev/null)"; then
      echo "its pushed state cannot be verified"; return 0
    fi
    if [ -n "$unpushed" ]; then echo "it has commits not pushed to any remote"; return 0; fi
  fi
  return 1
}
# have CMD -- true if runnable. Missing tools are informational, never fatal.
have() { command -v "$1" >/dev/null 2>&1; }

# dir_has_open_handles <path> -- three-outcome open-handle guard (#1803):
#   0 = held (some process has <path>, or something under it, open)
#   1 = not held (lsof ran and reported no holder)
#   2 = unknown (lsof is unavailable, or failed in a way that is not its
#       no-match exit) -- callers must fail CLOSED (keep) on unknown: an
#       lsof that cannot run used to read as "nothing has it open" at
#       five deletion sites, silently disabling the in-use guard.
# One snapshot of every open file (`lsof -nP -Fn`, under a second here)
# serves every caller and is retaken when older than 5 minutes. A per-path
# `lsof +D` walks every process each time: hundreds of candidates made the
# dry run the heaviest kernel load on the machine (2026-12-08). Candidates
# are idle by mtime for hours or days, so a 5-minute-old view is fair. The
# snapshot lives in a file ($LSOF_SNAPSHOT, created in the main shell) so
# that callers inside $(...) subshells share it too.
# lsof exits 1 when it lists nothing, so nonzero alone is NOT unknown.
# Exit 1 is a clean empty listing ONLY when stderr is empty (#2236): lsof
# can also exit 1 after an operational diagnostic, which means the scan was
# incomplete -- that is unknown, not "not held".
LSOF_SNAPSHOT=""
dir_has_open_handles() {
  local path="${1%/}" cand phys lp hdr rc err_file maxage out
  # Explicit /tmp templates, never bare mktemp: this helper is extracted
  # into harnesses whose TMPDIR can point at an already-removed scratch
  # dir, and a bare mktemp failure there would misread idle as unknown.
  # (One function, and ${LSOF_SNAPSHOT:-}, for the same reason: the tests
  # extract it alone and run it under `set -u`.)
  command -v lsof >/dev/null 2>&1 || return 2
  # lsof names physical paths; compare the path as given and resolved (for
  # a file, through its parent directory).
  phys=""
  if [ -d "$path" ]; then
    phys="$(cd -P "$path" 2>/dev/null && pwd -P)"
  elif [ -d "${path%/*}" ]; then
    phys="$(cd -P "${path%/*}" 2>/dev/null && pwd -P)/${path##*/}"
  fi
  # lsof escapes bytes outside printable ASCII (\xc3\xa9) unless the locale
  # says otherwise, so a path (given or resolved) with such bytes would
  # never match the snapshot: ask lsof about it directly (the old, slow way).
  if (LC_ALL=C; case "$path$phys" in *[!\ -~]*) exit 0 ;; esac; exit 1); then
    err_file="$(mktemp /tmp/clean-lsof-err.XXXXXX)" || return 2
    if [ -d "$path" ]; then out="$(lsof +D "${phys:-$path}" 2>"$err_file")"; rc=$?
    else out="$(lsof -- "${phys:-$path}" 2>"$err_file")"; rc=$?; fi
    [ -s "$err_file" ] && rc=2
    rm -f "$err_file"
    [ -n "$out" ] && return 0
    [ "$rc" -le 1 ] && return 1
    return 2
  fi
  if [ -z "${LSOF_SNAPSHOT:-}" ]; then LSOF_SNAPSHOT="$(mktemp /tmp/clean-lsof-snap.XXXXXX)" || return 2; fi
  # The first line records the outcome and which lsof took it ("#ok <path>"
  # or "#unknown <path>"): a different lsof on PATH retakes it. A dry run
  # reuses it for 5 minutes; a run that deletes, for 1 (a holder that starts
  # after the snapshot is missed until the retake).
  maxage=1; [ "${DRY_RUN:-0}" = "1" ] && maxage=5
  lp="$(command -v lsof 2>/dev/null)"
  hdr="$(head -1 "$LSOF_SNAPSHOT" 2>/dev/null)"
  if [ "${hdr#* }" != "$lp" ] || [ -z "$(find "$LSOF_SNAPSHOT" -mmin "-$maxage" 2>/dev/null)" ]; then
    if ! err_file="$(mktemp /tmp/clean-lsof-err.XXXXXX)"; then
      printf '#unknown %s\n' "$lp" >"$LSOF_SNAPSHOT"
    else
      "$lp" -nP -Fn >"$LSOF_SNAPSHOT.raw" 2>"$err_file"; rc=$?
      # Complete only when lsof said nothing on stderr: a diagnostic, with
      # exit 0 or 1, means some process or file was not read (#2236).
      if { [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ]; } && [ ! -s "$err_file" ]; then
        { printf '#ok %s\n' "$lp"; sed -n 's/^n//p' "$LSOF_SNAPSHOT.raw"; } >"$LSOF_SNAPSHOT"
      else
        printf '#unknown %s\n' "$lp" >"$LSOF_SNAPSHOT"
      fi
      rm -f "$LSOF_SNAPSHOT.raw" "$err_file"
    fi
    hdr="$(head -1 "$LSOF_SNAPSHOT" 2>/dev/null)"
  fi
  [ "${hdr%% *}" = "#ok" ] || return 2
  for cand in "$path" "$phys"; do
    [ -n "$cand" ] || continue
    if grep -qxF -- "$cand" "$LSOF_SNAPSHOT" || grep -qF -- "$cand/" "$LSOF_SNAPSHOT"; then
      return 0
    fi
  done
  return 1
}

# --- live-work guard ---------------------------------------------------------
# This machine runs 20-30 agent sessions at once, each in a worktree under
# ~/.local/share/opencode/worktree with its own .venv and node_modules, and
# keeps its operators' notes in ~/.local/share/opencode/lead and
# tmp/opencode/program. Idle-by-mtime and clean-by-git do not mean unused
# there: a session between turns touches nothing for hours. So no step
# deletes anything in or under a tree when (2026-12-08 review):
#   * an OpenCode session's directory (live or archived: archived sessions
#     are unarchived to resume) is that tree, inside it, or above it --
#     except the broad roots ($HOME, ~/git, the opencode share, tmp,
#     tmp/opencode, worktree), which hold everything. Paths are compared
#     as recorded AND with symlinks resolved: sessions recorded under the
#     /private/var/folders/.../T/opencode symlink live in tmp/opencode;
#   * the tree is a locked git worktree;
#   * the tree's name appears in the notes (paths the operators cite), or
#     the tree is or holds a notes folder;
#   * a process holds something under it open (callers that delete).
# Every check fails closed: when one cannot answer, the tree is kept.
OC_SHARE_DIR="" # set once CALLER_USER_HOME is known (oc_load_session_dirs)
OC_HOME_PHYS=""  # CALLER_USER_HOME with symlinks resolved (oc_path_protected)
OC_SESSION_DIRS_FILE=""      # session directories, minus the broad roots
OC_SESSION_ANCESTORS_FILE="" # every session directory and all its ancestors
OC_SESSION_DIRS_OK=0
OC_NAMED_ASKED=""            # names already searched for in the notes
OC_NAMED_HITS=""             # those of them the notes mention
OC_ONE_BY_ONE_LOG=""         # names the batch did not settle, searched singly (a file:
                             # most guard calls run in $(...) subshells, so a
                             # shell counter would always read 0)
OC_NOTES_ROOTS=()
oc_resolve_dir() { # <path> -> physical path of an existing directory (status 1 otherwise)
  [ -d "$1" ] || return 1
  (cd -P "$1" 2>/dev/null && pwd -P)
}
oc_load_session_dirs() {
  local db d r a broad found_db=0 tables t query
  [ -n "$OC_SESSION_DIRS_FILE" ] && return 0
  OC_SHARE_DIR="$CALLER_USER_HOME/.local/share/opencode"
  OC_HOME_PHYS="$(oc_resolve_dir "$CALLER_USER_HOME" 2>/dev/null)" || OC_HOME_PHYS="$CALLER_USER_HOME"
  OC_NOTES_ROOTS=()
  [ -d "$OC_SHARE_DIR/lead" ] && OC_NOTES_ROOTS+=("$OC_SHARE_DIR/lead")
  [ -d "$OC_SHARE_DIR/tmp/opencode/program" ] && OC_NOTES_ROOTS+=("$OC_SHARE_DIR/tmp/opencode/program")
  OC_SESSION_DIRS_FILE="$(mktemp /tmp/clean-session-dirs.XXXXXX)" || return 1
  OC_SESSION_ANCESTORS_FILE="$(mktemp /tmp/clean-session-ancestors.XXXXXX)" || return 1
  OC_ONE_BY_ONE_LOG="$(mktemp /tmp/clean-named-singly.XXXXXX)" || return 1
  # Created here, in the main shell, so every guard call shares one lsof
  # snapshot (see dir_has_open_handles).
  [ -n "$LSOF_SNAPSHOT" ] || LSOF_SNAPSHOT="$(mktemp /tmp/clean-lsof-snap.XXXXXX)" || return 1
  trap 'oc_cleanup_tmpfiles; rm -f "$OC_SESSION_DIRS_FILE.raw"' EXIT   # the repository half widens this trap
  : >"$OC_SESSION_DIRS_FILE.raw"
  # OpenCode keeps sessions in opencode.db (and opencode-v2/-next.db on
  # other channels), in `session` and/or `session_v2` depending on its
  # version. Read every one that exists, read-only (mode=ro: the database
  # is live and must never be written), and fail closed on any error.
  for db in "$OC_SHARE_DIR/opencode.db" "$OC_SHARE_DIR/opencode-v2.db" "$OC_SHARE_DIR/opencode-next.db"; do
    [ -f "$db" ] || continue
    found_db=1
    if ! have sqlite3; then
      warn "sqlite3 not found: OpenCode session directories unknown, keeping every candidate"
      rm -f "$OC_SESSION_DIRS_FILE.raw"; return 1
    fi
    if ! tables="$(sqlite3 -readonly -cmd '.timeout 5000' "file:$db?mode=ro" \
        "select name from sqlite_master where type='table' and name in ('session','session_v2');" 2>/dev/null)" \
      || [ -z "$tables" ]; then
      warn "could not find OpenCode's session table in $db: keeping every candidate"
      rm -f "$OC_SESSION_DIRS_FILE.raw"; return 1
    fi
    query=""
    for t in $tables; do query="${query:+$query union }select directory from $t"; done
    if ! sqlite3 -readonly -cmd '.timeout 5000' "file:$db?mode=ro" "$query;" >>"$OC_SESSION_DIRS_FILE.raw" 2>/dev/null; then
      warn "could not read session directories from $db: keeping every candidate"
      rm -f "$OC_SESSION_DIRS_FILE.raw"; return 1
    fi
  done
  if [ "$found_db" = "0" ] && [ -d "$OC_SHARE_DIR/worktree" ]; then
    # Worktrees exist but no database does: sessions are unknown, not absent.
    warn "no OpenCode database in $OC_SHARE_DIR although worktree/ exists: keeping every candidate"
    rm -f "$OC_SESSION_DIRS_FILE.raw"; return 1
  fi
  broad=" $CALLER_USER_HOME $CALLER_USER_HOME/git $OC_SHARE_DIR $OC_SHARE_DIR/tmp $OC_SHARE_DIR/tmp/opencode $OC_SHARE_DIR/worktree / "
  r="$(oc_resolve_dir "$CALLER_USER_HOME")" && broad="$broad$r $r/git $r/.local/share/opencode $r/.local/share/opencode/tmp $r/.local/share/opencode/tmp/opencode $r/.local/share/opencode/worktree "
  while IFS= read -r d; do
    d="${d%/}"
    case "$d" in /*) ;; *) continue ;; esac   # only absolute paths mean anything here
    for a in "$d" "$(oc_resolve_dir "$d" 2>/dev/null)"; do
      [ -n "$a" ] || continue
      case "$broad" in *" $a "*) ;; *) printf '%s\n' "$a" >>"$OC_SESSION_DIRS_FILE" ;; esac
      while [ -n "$a" ]; do printf '%s\n' "$a"; a="${a%/*}"; done >>"$OC_SESSION_ANCESTORS_FILE"
    done
  done <"$OC_SESSION_DIRS_FILE.raw"
  rm -f "$OC_SESSION_DIRS_FILE.raw"
  OC_SESSION_DIRS_OK=1
}
oc_worktree_locked() { # <path> -> 0 when locked OR when that cannot be read
  local gd
  [ -f "$1/.git" ] || return 1
  gd="$(sed -n 's/^gitdir: //p' "$1/.git" 2>/dev/null)" || return 0
  [ -n "$gd" ] || return 0
  case "$gd" in /*) ;; *) gd="$1/$gd" ;; esac
  [ -e "$gd/locked" ]
}
# oc_notes_search <patterns-file> -- every literal pattern occurrence in the
# notes, one per line (status 0 found, 1 none, >1 failed). lead/worktrees,
# lead/inventory and lead/backup list every tree on the machine, so they are
# left out, as the operators' own name check does. The `**/` form matters:
# rg's `-g '!backup/**'` does not exclude a nested lead/backup. --no-config
# and -s keep a user's ripgrep config (say --ignore-case) out of it; -I
# keeps grep's "Binary file ... matches" lines out of the -o stream.
oc_notes_search() {
  if have rg; then
    rg --no-config -s -o -N --no-filename -F --no-ignore --hidden \
      -g '!**/worktrees/**' -g '!**/inventory/**' -g '!**/backup/**' \
      -f "$1" -- "${OC_NOTES_ROOTS[@]}" 2>/dev/null
  else
    grep -rhoIF --exclude-dir=worktrees --exclude-dir=inventory --exclude-dir=backup \
      -f "$1" -- "${OC_NOTES_ROOTS[@]}" 2>/dev/null
  fi
}
# oc_prepare_named <names-file> -- one name per line. Searches the notes for
# all of them at once instead of one ~9 s scan per name (measured: 10,425
# names in 4 passes, 41 s). One pass with -o can hide a name that overlaps
# an earlier match ("abc" in "abcd" when "abcd" matched first), so found
# names are dropped and the rest searched again until a pass finds none --
# then no remaining name occurs anywhere. A pass whose output is not a
# subset of the names searched (a config, a binary-file notice) leaves the
# names unsettled; oc_named_in_notes then keeps each one (fail closed).
# Names shorter than 3 characters are not searched; they count as named.
# Called with a file, not on a pipe: a function on the right of a pipe runs
# in a subshell, and the batch's results would be lost (they were, once).
oc_prepare_named() {
  local todo hits all rc
  [ "${#OC_NOTES_ROOTS[@]}" -gt 0 ] || return 0
  if [ -z "$OC_NAMED_ASKED" ]; then
    OC_NAMED_ASKED="$(mktemp /tmp/clean-named-asked.XXXXXX)" || return 0
    OC_NAMED_HITS="$(mktemp /tmp/clean-named-hits.XXXXXX)" || return 0
  fi
  all="$(mktemp /tmp/clean-named-all.XXXXXX)" || return 0
  todo="$(mktemp /tmp/clean-named-todo.XXXXXX)" || { rm -f "$all"; return 0; }
  hits="$(mktemp /tmp/clean-named-pass.XXXXXX)" || { rm -f "$all" "$todo"; return 0; }
  awk 'length($0) >= 3' "$1" | LC_ALL=C sort -u >"$all"
  LC_ALL=C comm -23 "$all" <(LC_ALL=C sort -u "$OC_NAMED_ASKED") >"$todo"
  cp "$todo" "$all"
  while [ -s "$todo" ]; do
    oc_notes_search "$todo" | awk '!seen[$0]++' | LC_ALL=C sort >"$hits"
    rc="${PIPESTATUS[0]}"
    if [ "$rc" -gt 1 ] || [ -n "$(LC_ALL=C comm -13 "$todo" "$hits" | head -1)" ]; then
      # Failed, or printed something that is not one of the names: the
      # remaining names stay unsettled, and oc_named_in_notes keeps them.
      LC_ALL=C comm -23 "$all" "$todo" >"$all.settled"
      mv "$all.settled" "$all"
      break
    fi
    [ -s "$hits" ] || break
    cat "$hits" >>"$OC_NAMED_HITS"
    LC_ALL=C comm -23 "$todo" "$hits" >"$todo.next" && mv "$todo.next" "$todo"
  done
  cat "$all" >>"$OC_NAMED_ASKED"
  rm -f "$all" "$todo" "$hits"
}
oc_named_in_notes() { # <name> -> 0 when named (or unverifiable), 1 when not
  local rc
  [ "${#OC_NOTES_ROOTS[@]}" -gt 0 ] || return 1
  [ "${#1}" -ge 3 ] || return 0
  case "$1" in *$'\n'*) return 0 ;; esac
  if [ -n "$OC_NAMED_ASKED" ] && grep -qxF -- "$1" "$OC_NAMED_ASKED" 2>/dev/null; then
    grep -qxF -- "$1" "$OC_NAMED_HITS" 2>/dev/null; rc=$?
    [ "$rc" -eq 1 ] && return 1
    return 0
  fi
  # Not settled by a batched search: kept as named, never scanned on its
  # own (one scan of ~9 GB of notes per name made the dry run the heaviest
  # load on the machine). Each half's batch lists every name its sweeps
  # ask about, so this should stay empty; the count is printed at the end.
  [ -n "$OC_ONE_BY_ONE_LOG" ] && printf '%s\n' "$1" >>"$OC_ONE_BY_ONE_LOG"
  return 0
}
# oc_session_reason <path> -- the session rule alone (no lock/notes/lsof).
oc_session_reason() {
  local path="$1" p rc a
  local -a ancs=()
  for p in "$path" "$(oc_resolve_dir "$path" 2>/dev/null)"; do
    [ -n "$p" ] || continue
    # A session directory at or inside <path>: <path> is one of its ancestors.
    grep -qxF -- "$p" "$OC_SESSION_ANCESTORS_FILE" 2>/dev/null; rc=$?
    [ "$rc" -eq 0 ] && { echo "an OpenCode session uses it or a directory inside it"; return 0; }
    [ "$rc" -eq 1 ] || { echo "session directories could not be checked"; return 0; }
    # A session directory above <path> (broad roots excluded).
    ancs=(); a="$p"
    while :; do a="${a%/*}"; [ -n "$a" ] || break; ancs+=("$a"); done
    if [ "${#ancs[@]}" -gt 0 ] && [ -s "$OC_SESSION_DIRS_FILE" ]; then
      printf '%s\n' "${ancs[@]}" | grep -qxFf - "$OC_SESSION_DIRS_FILE" 2>/dev/null; rc=$?
      [ "$rc" -eq 0 ] && { echo "it is inside an OpenCode session's directory"; return 0; }
      [ "$rc" -eq 1 ] || { echo "session directories could not be checked"; return 0; }
    fi
  done
  return 1
}
# oc_protected_reason <path> [nolsof] -- prints why nothing in or under
# <path> may be deleted and returns 0, or returns 1 when no rule applies.
# nolsof skips the open-handle check, for callers that run their own.
oc_protected_reason() {
  local path="${1%/}" mode="${2:-}" r handles_rc
  if [ "$OC_SESSION_DIRS_OK" != "1" ]; then echo "session directories could not be read"; return 0; fi
  oc_session_reason "$path" && return 0
  for r in "${OC_NOTES_ROOTS[@]}"; do
    case "$r" in "$path"|"$path"/*) echo "it is or holds the operators' notes"; return 0 ;; esac
  done
  if oc_worktree_locked "$path"; then echo "it is a locked git worktree (or its lock cannot be read)"; return 0; fi
  if oc_named_in_notes "${path##*/}"; then echo "its name appears in the lead or program notes"; return 0; fi
  [ "$mode" = "nolsof" ] && return 1
  dir_has_open_handles "$path"; handles_rc=$?
  [ "$handles_rc" -eq 0 ] && { echo "a process has it open"; return 0; }
  [ "$handles_rc" -eq 2 ] && { echo "open handles cannot be verified"; return 0; }
  return 1
}
# oc_path_protected <path> [nolsof] -- oc_protected_reason for <path> and for
# every directory between it and the nearest broad root, so a tree inside a
# named or locked tree (a nested repo, a review copy's src/) is covered too.
# The session rule already covers ancestors; this adds locks and names.
# Locks are checked all the way up. Names only inside the caller's home
# (the notes cite trees there; outside it a walk through
# /private/var/folders or /tmp meets names like "T" and "tmp" and would
# keep everything) and only of 3+ characters (~/go would otherwise protect
# every tree below it). The walk stops at the broad roots and at an
# OpenChamber project-ID directory (worktree/<id>/, which the notes cite as
# a whole) -- but not at a flat worktree directly under worktree/, whose
# own lock and name still protect the repos nested in it. (In a `case`
# pattern `*` also matches `/`, hence the explicit .git test.)
oc_path_protected() {
  local path="${1%/}" mode="${2:-}" a stop name in_home=0 h hs
  oc_protected_reason "$path" "$mode" && return 0
  # The candidate is compared resolved, so the home and the opencode share
  # are too: a home reached through a symlink (a root run's ~user, a fixture
  # under /tmp) would otherwise match nothing below.
  [ -n "$OC_HOME_PHYS" ] || OC_HOME_PHYS="$(oc_resolve_dir "$CALLER_USER_HOME" 2>/dev/null)" || OC_HOME_PHYS="$CALLER_USER_HOME"
  a="$(oc_resolve_dir "$path" 2>/dev/null)" || a="$path"
  stop=" / "
  for h in "$CALLER_USER_HOME" "$OC_HOME_PHYS"; do
    case "$a" in "$h"/*) in_home=1 ;; esac
    hs="$h/.local/share/opencode"
    stop="$stop$h $h/git $hs $hs/tmp $hs/tmp/opencode $hs/worktree "
  done
  while :; do
    a="${a%/*}"
    [ -n "$a" ] || return 1
    case "$stop" in *" $a "*) return 1 ;; esac
    for h in "$CALLER_USER_HOME" "$OC_HOME_PHYS"; do
      case "$a" in
        "$h/.local/share/opencode/worktree"/*/*) ;;
        "$h/.local/share/opencode/worktree"/*) [ -e "$a/.git" ] || return 1 ;;
      esac
    done
    if oc_worktree_locked "$a"; then echo "it is inside a locked git worktree ($a)"; return 0; fi
    [ "$in_home" = "1" ] || continue
    name="${a##*/}"
    [ "${#name}" -ge 3 ] || continue
    if oc_named_in_notes "$name"; then echo "it is inside a tree the notes name ($a)"; return 0; fi
  done
}
oc_cleanup_tmpfiles() {
  rm -f "$OC_SESSION_DIRS_FILE" "$OC_SESSION_ANCESTORS_FILE" "$OC_NAMED_ASKED" "$OC_NAMED_HITS" "$OC_ONE_BY_ONE_LOG" "$LSOF_SNAPSHOT"
}

# ---------------------------------------------------------------------------
# Privilege handling
# ---------------------------------------------------------------------------
if [ "$EUID" -ne 0 ]; then
  DISK_FREE_START="$(get_free_bytes)"
  echo "📏 Free disk before clean: $(human_size "$DISK_FREE_START")"
  # Root-only paths simply report as inaccessible when unprivileged.
  if [ "$USE_SUDO" = "0" ]; then
    info "no-sudo: staying unprivileged; root-owned paths will be skipped"
    export CALLER_USER_HOME="$(realpath ~)"
  else
    # --sudo --dry-run is a no-op (see the message printed above): never
    # re-exec, and never run the pre-sudo brew cleanup below -- both
    # write. Exit before either happens (#1313).
    if [ "$DRY_RUN" = "1" ]; then
      info "sudo dry-run: staying unprivileged; no re-exec, nothing is written"
      exit 0
    fi
    # --only-tmpdir is an isolated mode: skip the unrelated pre-sudo brew
    # maintenance, and carry ONLY_TMPDIR through the re-exec below (the
    # original arguments are re-passed there, and the env seam also
    # carries the env-set form the privileged invocation must learn).
    if [ "$DO_CACHES" = "1" ] && [ "$ONLY_TMPDIR" != "1" ]; then brew_cleanup; fi
    CALLER_USER_HOME="$(realpath ~)" DISK_FREE_START="$DISK_FREE_START" \
      ARTIFACT_STALE_DAYS="${ARTIFACT_STALE_DAYS:-1}" LOG_STALE_DAYS="${LOG_STALE_DAYS:-0}" \
      CACHE_STALE_DAYS="${CACHE_STALE_DAYS:-3}" \
      HOME_ARTIFACT_STALE_DAYS="${HOME_ARTIFACT_STALE_DAYS:-7}" \
      OPENCODE_TMP_STALE_DAYS="${OPENCODE_TMP_STALE_DAYS:-7}" \
      OPENCODE_WORKTREE_STALE_DAYS="${OPENCODE_WORKTREE_STALE_DAYS:-7}" \
      OPENCODE_ROOT_STALE_DAYS="${OPENCODE_ROOT_STALE_DAYS:-7}" \
      NIX_KEEP_DAYS="${NIX_KEEP_DAYS:-7}" NIX_KEEP_GENS="${NIX_KEEP_GENS:-5}" \
      SHORT_SCRATCH_STALE_HOURS="${SHORT_SCRATCH_STALE_HOURS:-8}" \
      PG_SCRATCH_STALE_HOURS="${PG_SCRATCH_STALE_HOURS:-8}" \
      ACTIVE_ARTIFACT_STALE_HOURS="${ACTIVE_ARTIFACT_STALE_HOURS:-8}" \
      PYTEST_KEEP_HOURS="${PYTEST_KEEP_HOURS:-4}" \
      UNKNOWN_SCRATCH_MIN_MB="$UNKNOWN_SCRATCH_MIN_MB" \
      UNKNOWN_SCRATCH_STALE_DAYS="$UNKNOWN_SCRATCH_STALE_DAYS" \
      VSCODE_PRUNE_HEAVY="${VSCODE_PRUNE_HEAVY:-0}" \
      CLEAN_TMPDIR="$CLEAN_TMPDIR" EXPIRE_REFLOG="$EXPIRE_REFLOG" DOCKER_AGE_DAYS="$DOCKER_AGE_DAYS" ONLY_TMPDIR="$ONLY_TMPDIR" PRUNE_UNKNOWN_SCRATCH="$PRUNE_UNKNOWN_SCRATCH" ONLY_UNKNOWN_SCRATCH="$ONLY_UNKNOWN_SCRATCH" \
      CLEAN_OPENCODE_ROOT="$CLEAN_OPENCODE_ROOT" VAR_FOLDERS_ROOT="$VAR_FOLDERS_ROOT" \
      sudo --preserve-env=CALLER_USER_HOME,DISK_FREE_START,ARTIFACT_STALE_DAYS,LOG_STALE_DAYS,CACHE_STALE_DAYS,HOME_ARTIFACT_STALE_DAYS,OPENCODE_TMP_STALE_DAYS,OPENCODE_WORKTREE_STALE_DAYS,OPENCODE_ROOT_STALE_DAYS,CLEAN_TMPDIR,EXPIRE_REFLOG,DOCKER_AGE_DAYS,CLEAN_OPENCODE_ROOT,VAR_FOLDERS_ROOT,ONLY_TMPDIR,PRUNE_UNKNOWN_SCRATCH,ONLY_UNKNOWN_SCRATCH,NIX_KEEP_DAYS,NIX_KEEP_GENS,SHORT_SCRATCH_STALE_HOURS,PG_SCRATCH_STALE_HOURS,ACTIVE_ARTIFACT_STALE_HOURS,PYTEST_KEEP_HOURS,UNKNOWN_SCRATCH_MIN_MB,UNKNOWN_SCRATCH_STALE_DAYS,VSCODE_PRUNE_HEAVY \
        "$0" "${ORIGINAL_ARGS[@]}"
    exit $?
  fi
fi

ROOT_HOME="$(realpath ~)"
if [ -z "${CALLER_USER_HOME:-}" ]; then
  # The tilde expansion goes through eval, so only evaluate a SUDO_USER that
  # is a plain username (#875, same gate as git-discover-repos --user);
  # anything else is treated as unset and falls back to ROOT_HOME.
  _sudo_user_ok=0
  case "${SUDO_USER:-}" in
    -*|'~'*|*[!A-Za-z0-9._-]*) ;;
    ?*) _sudo_user_ok=1 ;;
  esac
  if [ "$_sudo_user_ok" = "1" ]; then CALLER_USER_HOME="$(eval echo "~$SUDO_USER")"
  else CALLER_USER_HOME="$ROOT_HOME"; SUDO_USER=""; fi
  unset _sudo_user_ok
fi
CALLER_USER="${SUDO_USER:-$(basename "$CALLER_USER_HOME")}"

# Anything that CREATES files must run as the caller. A previous root run left
# ~330 MB of root-owned files in ~/.cache that the user could not delete.
# Only root can (and must) switch to the caller; any other run already is
# the caller (--dry-run, --no-sudo, the scheduled report) and runs commands
# directly -- `sudo -u <self>` needs a password or a tty that launchd does
# not have, and a failed probe read as "tool not installed". Decided once.
if [ "$(id -u)" -ne 0 ] || [ "$(id -un)" = "$CALLER_USER" ]; then AS_USER_DIRECT=1; else AS_USER_DIRECT=0; fi
as_user() {
  if [ "$AS_USER_DIRECT" = "1" ]; then env HOME="$CALLER_USER_HOME" "$@"; return; fi
  # sudo resets the environment: carry the git settings made above across.
  sudo -u "$CALLER_USER" env HOME="$CALLER_USER_HOME" GIT_OPTIONAL_LOCKS=0 \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=false "$@"
}
as_user_have() {
  if [ "$AS_USER_DIRECT" = "1" ]; then command -v "$1" >/dev/null 2>&1; return; fi
  sudo -u "$CALLER_USER" env HOME="$CALLER_USER_HOME" sh -c "command -v $1 >/dev/null 2>&1"
}

# 1 day, not 7: the clean-working-tree gate in repo_is_idle now carries the
# "someone is mid-task" signal, so mtime only has to catch a tree edited very
# recently. Artifacts pruned here are all regenerable and all gitignored.
ARTIFACT_STALE_DAYS="${ARTIFACT_STALE_DAYS:-1}"
# Scope-independent (not just inside DO_CACHES): the per-repo postgres-dir
# sweep in HALF 2 needs this too, and --no-system runs HALF 2 without ever
# entering HALF 1. Left unset there, the arithmetic below would silently
# evaluate to 0 -- `-mmin -0` matches nothing, which reads as "stale" and
# would prune every postgres dir found regardless of real activity.
PG_SCRATCH_STALE_HOURS="${PG_SCRATCH_STALE_HOURS:-8}"
# Artifact dirs sitting directly in ~ are NOT inside any repo, so no git gate
# applies and mtime is the only evidence available. Keeps the old 7 days.
HOME_ARTIFACT_STALE_DAYS="${HOME_ARTIFACT_STALE_DAYS:-7}"
CACHE_STALE_DAYS="${CACHE_STALE_DAYS:-3}"
LOG_STALE_DAYS="${LOG_STALE_DAYS:-0}"
# A stopped, non-default colima VM whose disk has not been written to in this
# long is reclaimed on mtime alone -- see the colima block below for why that
# is sound even without a live daemon to ask.
COLIMA_STOPPED_STALE_DAYS="${COLIMA_STOPPED_STALE_DAYS:-10}"

build_name_expr CACHE_EXPR "${CACHE_NAMES[@]}"
build_name_expr RISK_EXPR  "${RISKY_NAMES[@]}"
build_name_expr TRASH_EXPR "${TRASH_NAMES[@]}"

# Name-blind-vs-known-pattern scratch matching. Defined here (scope-
# independent, before either HALF runs) rather than inline in HALF 1,
# specifically so --only-unknown-scratch can call sweep_unknown_large_scratch
# without running docker/brew/uv/the named-pattern sweep/anything else first.
SHORT_SCRATCH_GLOBS=(
  'mcpx-fake-*' 'mcpx-inline-*' 'mcpx-task-*' 'mcpx-run-*' 'mcpx-keep-*' 'mcpx-bin-*'
  'mw_ctrl_test_*' 'telemetry_test_*' 'telemetry_init_*'
  'playwright-artifacts-*' 'playwright_chromiumdev_profile-*' 'puppeteer_dev_chrome_profile-*'
  'chrome-*-profile' 'sbm-*' 'openchamber-*'
  'e2e_*' 'integration_*' 'opencode-*' 'v8-compile-cache-*'
  'go-build*' 'node-compile-cache' 'bunx-*'
  'nix-shell.*' 'nix-develop-*'
)

# `keep` in the name is a deliberate do-not-touch signal (e.g. a one-off
# someone named mcpx-keep-run to hold onto on purpose), EXCEPT
# mcpx-keep-<digits> itself: despite the name, that is the same disposable
# fixture as mcpx-fake/-task/-run under a different label.
short_scratch_is_kept() {
  case "$1" in
    mcpx-keep-[0-9]*) return 1 ;; # not actually protected
    *keep*) return 0 ;;           # protected
    *) return 1 ;;
  esac
}

# Fail-closed freshness probe (#2253, #2286): run `find` with the caller's args
# and leave the first match in FRESH_PROBE_RESULT, exactly like the inline
# probes this replaces -- but capture find's exit status (temp-file
# stderr, not a pipe, so the status survives; same shape as #2167). A
# failed scan (I/O error, permission denied mid-traversal, bad path) also
# yields empty output, and the idleness callers read empty as "nothing
# fresh" = idle = deletable. On failure: warn naming the probed path,
# surface find's stderr, count the failure in IDLE_PROBE_FAILURES so the
# run exits non-zero at the end, and return 1 -- callers treat that as
# "active" (keep). The result travels in a variable, not stdout, because
# a command substitution would run the probe in a subshell and lose the
# counter increment.
FRESH_PROBE_RESULT=""
fresh_probe() {
  local _label="$1" _path="$2"; shift 2
  local _err
  # Explicit /tmp template, never bare mktemp -- same lesson as
  # dir_has_open_handles: extraction harnesses can carry a TMPDIR that
  # points at an already-removed scratch dir, and a bare-mktemp failure
  # there would misread every probe as failed (keeping everything and
  # failing the run) in exactly the harnesses that test the keeping.
  _err=$(mktemp /tmp/clean-fresh-probe-err.XXXXXX)
  FRESH_PROBE_RESULT="$(find "$@" 2>"$_err")"
  if [ $? -ne 0 ]; then
    warn "$_label freshness probe failed for $_path -- idleness unverifiable; treating as active (keeping)"
    [ -s "$_err" ] && sed 's/^/     /' "$_err" >&2
    rm -f "$_err"
    IDLE_PROBE_FAILURES=$((IDLE_PROBE_FAILURES + 1))
    return 1
  fi
  rm -f "$_err"
  return 0
}

# Defined before the sweeps that call it: the unknown-scratch,
# ad-hoc postgres, in-repo postgres, and home-artifact sweeps (#2286)
# run earlier in this file than the idleness callers below.

# Name-blind catch-all: generic mktemp output (tmp.XXXXXXXX), random
# throwaway dirs (oc-XXXXXX), anything SHORT_SCRATCH_GLOBS above doesn't
# recognize. FLAGGED ONLY by default -- a known tool's own naming convention
# is real evidence an entry is disposable; "big and old" alone is weaker
# evidence, so this reports instead of deleting unless
# --prune-unknown-scratch says otherwise. Gated on size
# (UNKNOWN_SCRATCH_MIN_MB) + age (UNKNOWN_SCRATCH_STALE_DAYS -- deliberately
# the slower, days-based window shared with whole-worktree removal, not the
# hours-based windows above: a nameless entry carries no tool-lifecycle
# evidence to justify a short fuse) + no open handle, same discipline as
# every other sweep in this file. Every hit, flagged or deleted, is recorded
# for the report printed at the very end.
unknown_scratch_is_known() {
  local name="$1" g
  short_scratch_is_kept "$name" && return 0   # mcpx-keep-style: not ours to judge
  for g in "${SHORT_SCRATCH_GLOBS[@]}"; do
    # shellcheck disable=SC2053
    [[ "$name" == $g ]] && return 0
  done
  return 1
}
sweep_unknown_large_scratch() {
  local base="$1" entry name size_kb size_mb age_cutoff_min created modified status handles_rc
  [ -d "$base" ] || return 0
  age_cutoff_min=$((UNKNOWN_SCRATCH_STALE_DAYS * 1440))
  for entry in "$base"/*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name="${entry##*/}"
    [ "$name" = "opencode" ] && continue   # owned by the guarded opencode scratch sweep, not this
    unknown_scratch_is_known "$name" && continue
    size_kb=$(du -sk "$entry" 2>/dev/null | cut -f1); size_kb=${size_kb:-0}
    size_mb=$((size_kb / 1024))
    [ "$size_mb" -ge "$UNKNOWN_SCRATCH_MIN_MB" ] || continue
    fresh_probe unknown-scratch "$entry" "$entry" -maxdepth 0 -mmin "-${age_cutoff_min}" -print || continue  # freshness unverifiable (#2286): keep
    [ -n "$FRESH_PROBE_RESULT" ] && continue  # too fresh
    dir_has_open_handles "$entry"; handles_rc=$?
    [ "$handles_rc" -eq 0 ] && continue  # something has it open
    if [ "$handles_rc" -eq 2 ]; then echo "  keeping (cannot verify open handles; lsof unavailable): ${entry/#$CALLER_USER_HOME/\~}"; continue; fi
    created="$(stat_birth_time "$entry")"
    modified="$(stat_mtime_time "$entry")"
    if [ "$PRUNE_UNKNOWN_SCRATCH" = "1" ] && _sp="$(oc_protected_reason "$entry" nolsof)"; then
      echo "  keeping ($_sp): ${entry/#$CALLER_USER_HOME/\~}"   # live-work guard
      status="kept: $_sp"
    elif [ "$PRUNE_UNKNOWN_SCRATCH" = "1" ]; then
      status="deleted"
      if [ "$DRY_RUN" = "1" ]; then echo "  would remove (unknown, ${size_mb} MB, >${UNKNOWN_SCRATCH_STALE_DAYS}d): ${entry/#$CALLER_USER_HOME/\~}"; status="would delete"
      else del "$entry"; fi
    else
      status="flagged only"
    fi
    UNKNOWN_SCRATCH_HITS+=("$entry"$'\t'"${size_mb} MB"$'\t'"${created:-unknown}"$'\t'"${modified:-unknown}"$'\t'"$status")
  done
}
print_unknown_scratch_report() {
  [ "${#UNKNOWN_SCRATCH_HITS[@]}" -gt 0 ] || return 0
  echo ""
  if [ "$PRUNE_UNKNOWN_SCRATCH" = "1" ]; then
    echo "🗒️  Unknown-scratch catch-all -- deleted (name matched no known pattern):"
  else
    echo "🗒️  Unknown-scratch catch-all -- FLAGGED ONLY, not deleted (pass --prune-unknown-scratch to delete):"
  fi
  printf '%-10s  %-20s  %-20s  %s\n' "SIZE" "CREATED" "MODIFIED" "PATH"
  local _hit _h_path _h_size _h_created _h_modified _h_status
  for _hit in "${UNKNOWN_SCRATCH_HITS[@]}"; do
    IFS=$'\t' read -r _h_path _h_size _h_created _h_modified _h_status <<<"$_hit"
    printf '%-10s  %-20s  %-20s  %s  [%s]\n' "$_h_size" "$_h_created" "$_h_modified" "${_h_path/#$CALLER_USER_HOME/\~}" "$_h_status"
  done
}

# The --tmpdir sweep itself, shared by HALF 1 and --only-tmpdir: the
# sweep lives in var-folders-clean.sh so its test
# (var-folders-clean.test.sh, run by the flake check) exercises the
# shipped logic instead of a pasted copy (#557). The helper exits 1
# naming any deletions that failed (#1262); that signal must not die at
# this, its only, call site (#1270): warn now and record the failure.
# --only-tmpdir exits immediately; a full run exits after the remaining sweeps
# and final report.
# tmpdir_sweep_refusal -- prints why --tmpdir must not run and returns 0,
# or returns 1. --tmpdir empties every per-user temp dir, where no other
# guard can see: refuse while an OpenCode session directory resolves under
# it, or while a real (non-symlink) T/opencode there holds a git worktree.
tmpdir_sweep_refusal() {
  local _d _r _vf _oc
  oc_load_session_dirs
  if [ "$OC_SESSION_DIRS_OK" != "1" ]; then echo "OpenCode session directories could not be read"; return 0; fi
  _vf="$(oc_resolve_dir "$VAR_FOLDERS_ROOT")" || _vf="$VAR_FOLDERS_ROOT"
  while IFS= read -r _d; do
    _r="$(oc_resolve_dir "$_d")" || continue
    case "$_r" in "$_vf"/*) echo "an OpenCode session works in $_r"; return 0 ;; esac
  done <"$OC_SESSION_DIRS_FILE"
  for _oc in "$VAR_FOLDERS_ROOT"/*/*/T/opencode; do
    [ -d "$_oc" ] && [ ! -L "$_oc" ] || continue
    if [ -n "$(find "$_oc" -maxdepth 3 -name .git -print -quit 2>/dev/null)" ]; then
      echo "$_oc holds a git worktree"; return 0
    fi
  done
  return 1
}
run_tmpdir_sweep() {
  local _tmpdir_status=0 _why
  if _why="$(tmpdir_sweep_refusal)"; then
    warn "/private/var/folders sweep refused: $_why"
    outcome_fail "var-folders-sweep" "live-work guard" "$VAR_FOLDERS_ROOT" 1 "$_why"
    return 0
  fi
  bash "$SELF_DIR/var-folders-clean.sh" "$VAR_FOLDERS_ROOT" || _tmpdir_status=$?
  if [ "$_tmpdir_status" -ne 0 ]; then
    warn "/private/var/folders sweep failed: var-folders-clean.sh could not delete everything (see above)"
    outcome_fail "var-folders-sweep" "var-folders-clean.sh" "$VAR_FOLDERS_ROOT" \
      "$_tmpdir_status" "could not delete everything (see above)"
  fi
}

if [ "$ONLY_UNKNOWN_SCRATCH" = "1" ]; then
  echo "🗒️  --only-unknown-scratch: running just the name-blind catch-all"
  # The live-work guard (with --prune-unknown-scratch) needs the session
  # directories and the entries' names, searched in one batch.
  oc_load_session_dirs
  NAMES_FILE="$(mktemp /tmp/clean-names.XXXXXX)"
  { ls -A "$CALLER_USER_HOME/.local/share/opencode/tmp" 2>/dev/null
    for _vf_t in "$VAR_FOLDERS_ROOT"/*/*/T; do [ -d "$_vf_t" ] && ls -A "$_vf_t" 2>/dev/null; done
  } >"$NAMES_FILE"
  oc_prepare_named "$NAMES_FILE"
  rm -f "$NAMES_FILE"
  sweep_unknown_large_scratch "$CALLER_USER_HOME/.local/share/opencode/tmp"
  for _vf_t in "$VAR_FOLDERS_ROOT"/*/*/T; do
    [ -d "$_vf_t" ] || continue
    sweep_unknown_large_scratch "$_vf_t"
  done
  if [ "${#UNKNOWN_SCRATCH_HITS[@]}" -eq 0 ]; then
    echo "nothing >=${UNKNOWN_SCRATCH_MIN_MB}MB and >${UNKNOWN_SCRATCH_STALE_DAYS}d old in either scratch root"
  else
    print_unknown_scratch_report
  fi
  [ -n "$OC_ONE_BY_ONE_LOG" ] && info "notes check: $(LC_ALL=C sort -u "$OC_ONE_BY_ONE_LOG" 2>/dev/null | awk 'END { print NR }') names kept without a batched search"
  exit 0
fi

if [ "$ONLY_TMPDIR" = "1" ]; then
  echo "🧻 --only-tmpdir: running just the /private/var/folders sweep"
  if [ "$DRY_RUN" = "1" ]; then
    if _why="$(tmpdir_sweep_refusal)"; then
      warn "/private/var/folders sweep would be refused: $_why"
      outcome_fail "var-folders-sweep" "live-work guard" "$VAR_FOLDERS_ROOT" 1 "$_why"
      outcome_finish
    fi
    echo "  would clear /private/var/folders (keeping zz)"
    exit 0
  fi
  run_tmpdir_sweep
  outcome_finish
fi

#############################################################################
# HALF 1 — caches, logs, package managers
#############################################################################
if [ "$DO_CACHES" = "1" ]; then

# The live-work guard (oc_protected_reason) needs the session directories,
# and the names the sweeps below may ask about, searched in one batch: the
# entries of opencode's tmp and of every var-folders T, and the projects
# that hold flake GC roots.
oc_load_session_dirs
trap oc_cleanup_tmpfiles EXIT
NAMES_FILE="$(mktemp /tmp/clean-names.XXXXXX)"
{
  ls -A "$OC_SHARE_DIR/tmp" 2>/dev/null
  for _vf_t in "$VAR_FOLDERS_ROOT"/*/*/T; do [ -d "$_vf_t" ] && ls -A "$_vf_t" 2>/dev/null; done
  for _gl in /nix/var/nix/gcroots/auto/*; do
    _gt="$(readlink "$_gl" 2>/dev/null)" || continue
    printf '%s\n' "${_gt%%/.direnv/*}" | awk -F/ '{for (i = 1; i <= NF; i++) print $i}'
  done
  # Postgres clusters the ad hoc sweep may judge (two levels deep), and the
  # oseries checkout.
  find "$OC_SHARE_DIR/tmp" "$VAR_FOLDERS_ROOT"/*/*/T -maxdepth 2 -name PG_VERSION 2>/dev/null \
    | awk -F/ '{for (i = 1; i < NF; i++) print $i}'
  echo oseries
} >"$NAMES_FILE"
oc_prepare_named "$NAMES_FILE"
rm -f "$NAMES_FILE"

echo "🐳 docker"
# Images and build cache, plus ANONYMOUS dangling volumes -- nothing else.
# Never `container prune`: it removes a stopped project container, such as
# the local test Postgres (`op-postgres`) while it is down. Never
# `system prune --volumes`, and never a NAMED volume: a named volume with no
# container is a stopped project's data (ops_operations-portal-postgres-17,
# 8.2 GB, on 2026-12-08). `image prune --all` keeps every image any
# container, stopped or running, still uses. All of this frees space inside
# the colima VM; the VM's sparse disk file on the host does not shrink.
docker_anonymous_volume() { # <name> -> 0 for an anonymous (64-hex) volume
  case "$1" in *[!0-9a-f]*) return 1 ;; esac
  [ "${#1}" -eq 64 ]
}
if have docker; then
  if ! docker info >/dev/null 2>&1; then
    info "docker daemon not reachable -- skipping docker prune"
  else
    _vol_cut=0
    if [ -n "$DOCKER_AGE_DAYS" ]; then
      _h=$((DOCKER_AGE_DAYS * 24))
      echo "   age-scoped: images and build cache unused for >${DOCKER_AGE_DAYS}d"
      run docker image prune --all --force --filter "until=${_h}h" || warn "image prune failed"
      run docker builder prune --force --filter "until=${_h}h"     || warn "builder prune failed"
      _vol_cut=$(( $(date +%s) - DOCKER_AGE_DAYS * 86400 ))
    else
      run docker image prune --all --force || warn "docker image prune failed"
      run docker builder prune --force     || warn "docker builder prune failed"
    fi
    _dangling_removed=0
    while IFS= read -r _v; do
      [ -n "$_v" ] || continue
      docker_anonymous_volume "$_v" || continue
      if [ "$_vol_cut" -gt 0 ]; then
        _c=$(docker volume inspect "$_v" --format '{{.CreatedAt}}' 2>/dev/null)
        _ts=$(date -j -f "%Y-%m-%dT%H:%M:%S" "${_c%%Z*}" +%s 2>/dev/null || echo 0)
        { [ "${_ts:-0}" -gt 0 ] && [ "$_ts" -lt "$_vol_cut" ]; } || continue
      fi
      if [ "$DRY_RUN" = "1" ]; then echo "  would run: docker volume rm $_v"
      elif docker volume rm "$_v" >/dev/null 2>&1; then _dangling_removed=$((_dangling_removed + 1))
      fi
    done < <(docker volume ls -q -f dangling=true 2>/dev/null)
    [ "$_dangling_removed" -gt 0 ] && info "docker: removed $_dangling_removed anonymous dangling volume(s)"
  fi
else
  info "docker not installed, skipping"
fi

# --- colima -----------------------------------------------------------------
# Report only. The VM's sparse disk never shrinks, and the only way to
# reclaim it is to delete and recreate the VM, which takes the local test
# database and every session's containers with it. That is a person's
# decision, not a cleanup step: the size is printed so they can make it.
# (An earlier version recreated a VM that listed 0 containers and 0 volumes,
# and deleted stopped non-default profiles on disk age alone.)
#   profile `default` -> lima instance `colima`,     disk _lima/_disks/colima
#   profile `foo`     -> lima instance `colima-foo`, disk _lima/_disks/colima-foo
colima_profiles() {
  local d b
  for d in "$CALLER_USER_HOME"/.colima/*/; do
    [ -d "$d" ] || continue
    b="$(basename "$d")"
    case "$b" in _lima|_store|_templates) continue ;; esac
    printf '%s\n' "$b"
  done
}

if have colima; then
  _any_profile=0
  while IFS= read -r prof; do
    [ -n "$prof" ] || continue
    _any_profile=1
    if [ "$prof" = "default" ]; then inst="colima"; else inst="colima-$prof"; fi
    disk="$CALLER_USER_HOME/.colima/_lima/_disks/$inst"
    [ -d "$disk" ] || disk="$CALLER_USER_HOME/.colima/_lima/$inst"
    size_kb="$(du -sk "$disk" 2>/dev/null | cut -f1)"; size_kb="${size_kb:-0}"
    info "colima[$prof]: disk $(human_size $((size_kb * 1024))) -- left alone (clean.sh never stops, deletes or recreates a VM)"
  done < <(colima_profiles)
  [ "$_any_profile" = "0" ] && info "colima: no profiles provisioned"
fi

# --- Tier 1: purely derived, no network state -------------------------------
echo "🧽 Tier 1 caches"
del "$CALLER_USER_HOME/Library/Developer/Xcode/DerivedData"
del "$CALLER_USER_HOME/.cache/gh" "$CALLER_USER_HOME/.cache/zig" \
    "$CALLER_USER_HOME/.cache/cmux" "$CALLER_USER_HOME/.cache/huggingface" \
    "$CALLER_USER_HOME/.cache/opencode.bak"
for _l in "$CALLER_USER_HOME"/.cache/fff_mcp*.log; do [ -e "$_l" ] && del "$_l"; done
del "$CALLER_USER_HOME/Library/Application Support/Code/Cache" \
    "$CALLER_USER_HOME/Library/Application Support/Code/CachedData" \
    "$CALLER_USER_HOME/Library/Application Support/Cursor/Cache" \
    "$CALLER_USER_HOME/Library/Application Support/Cursor/CachedData"
# .m2 may hold internal Artifactory artifacts that are gone upstream. Included
# deliberately: if the registry dropped them, they are not wanted either.
del "$CALLER_USER_HOME/.m2"
del "$CALLER_USER_HOME/.copilot/pkg" "$CALLER_USER_HOME/.copilot/logs"
del "$CALLER_USER_HOME/.codedb/projects"
del "$CALLER_USER_HOME/Library/Application Support/rancher-desktop"
# ~/Library/Caches is NOT one cache: it holds the Playwright browsers that
# running E2E suites launch (ms-playwright), package-manager caches that
# venvs and node_modules clone from, and the live caches of running apps.
# Deleting the directory wholesale broke all of them (2026-12-08 review), so
# only the NAMED caches below go, each one only when nothing holds a file in
# it open (lsof; kept when lsof cannot answer). All of them refill.
#   browsers:  net.imput.helium (1.15 GiB), zen (0.91 GiB) -- kept while running
#   linters:   golangci-lint, staticcheck
#   downloads: electron, node-gyp, typescript, JetBrains
# Package-manager caches in here (pip, Yarn, deno, pnpm, bun, go-build) are
# --package-caches only, below.
LIBRARY_CACHES_NAMED=(net.imput.helium zen golangci-lint staticcheck electron node-gyp typescript JetBrains)
LIBRARY_CACHES_PACKAGES=(pip Yarn deno pnpm)
sweep_named_library_caches() { # <Library/Caches dir> <name>...
  local dir="$1" name entry handles_rc
  shift
  [ -d "$dir" ] || return 0
  for name in "$@"; do
    entry="$dir/$name"
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    dir_has_open_handles "$entry"; handles_rc=$?
    if [ "$handles_rc" -ne 1 ]; then
      info "kept ${entry/#$CALLER_USER_HOME/\~}: $([ "$handles_rc" -eq 0 ] && echo "a process has it open" || echo "open handles cannot be verified")"
      continue
    fi
    del "$entry"
  done
}
sweep_named_library_caches "$CALLER_USER_HOME/Library/Caches" "${LIBRARY_CACHES_NAMED[@]}"
# ~/Library/Logs: never wholesale. It holds logs launchd agents are writing
# and logs the operators read (OpenChamber/main.log, DiagnosticReports).
# Only the named log dirs below lose LOG files (by extension) older than a
# week: OneDrive keeps keystores and settings beside its logs there
# (general.keystore, collector-url.txt), and those are not logs.
LIBRARY_LOG_DIRS=(OneDrive)
LIBRARY_LOG_STALE_DAYS=7
for _ld in "${LIBRARY_LOG_DIRS[@]}"; do
  _ld="$CALLER_USER_HOME/Library/Logs/$_ld"
  [ -d "$_ld" ] || continue
  if [ "$DRY_RUN" = "1" ]; then
    find "$_ld" -type f \( -name '*.odl' -o -name '*.odlgz' -o -name '*.odlsent' -o -name '*.aodl' -o -name '*.log' \) \
      -mtime "+${LIBRARY_LOG_STALE_DAYS}" -print 2>/dev/null | sed "s|^$CALLER_USER_HOME|~|; s|^|  would delete: |"
  else
    find "$_ld" -type f \( -name '*.odl' -o -name '*.odlgz' -o -name '*.odlsent' -o -name '*.aodl' -o -name '*.log' \) \
      -mtime "+${LIBRARY_LOG_STALE_DAYS}" -delete 2>/dev/null
  fi
done
# Not here on purpose: /var/vm/sleepimage (macOS writes it again at the next
# sleep, so deleting it frees nothing that lasts) and /Library/Caches/Homebrew
# (brew cleanup below prunes it).

# --- Tier 2: package-manager caches (--package-caches only) ------------------
# Venvs and node_modules are APFS clones of these caches: clearing one while
# agents run frees ~30% of it, and the agents then re-download all of it
# (2026-12-08: `uv cache clean` freed 0.34 of 1.2 GiB; 20 minutes later the
# cache held 0.81 GiB again; `uv cache prune` freed 896 KiB of `df`). So
# none of this runs unless asked. Native prune commands, never rm -rf:
# blanket removal would, for pnpm, break hardlinked node_modules on disk.
prune_with() {
  local label="$1"; shift
  local bin="$1"
  if as_user_have "$bin"; then
    run as_user "$@" || warn "$label prune failed"
  else
    info "$label not installed, skipping"
  fi
}
user_runs() { # <name>... -> 0 when the caller runs a process with any of these names
  local n
  for n in "$@"; do pgrep -u "$CALLER_USER" -x "$n" >/dev/null 2>&1 && return 0; done
  return 1
}
if [ "$PACKAGE_CACHES" != "1" ]; then
  echo "🧽 package-manager caches: kept (pass --package-caches to clear them)"
else
  echo "🧽 package-manager caches (--package-caches)"
  prune_with npm   npm cache verify
  # uv: bounded wait for the cache lock. Every `uv run` holds a shared lock
  # on ~/.cache/uv for as long as its program runs, and `uv cache prune`
  # waits for all of them. UV_LOCK_TIMEOUT makes uv give up instead
  # (verified: exits 2 after the timeout). Not --force: that prunes without
  # the lock, underneath whatever is running.
  if as_user_have uv; then
    run as_user env UV_LOCK_TIMEOUT=30 uv cache prune ||
      warn "uv prune skipped: cache still locked after 30s by a running uv process (pgrep -fl 'uv run')"
  else
    info "uv not installed, skipping"
  fi
  prune_with pnpm  pnpm store prune      # NEVER rm -rf: breaks hardlinked node_modules in place
  prune_with yarn  yarn cache clean
  # Go: build and module caches, only while no go/gopls of the caller runs
  # (a _nixbld builder's go uses its own cache).
  if ! as_user_have go; then
    info "go not installed, skipping"
  elif user_runs go gopls; then
    info "go: a go/gopls process is running -- caches kept"
  else
    run as_user go clean -cache    || warn "go clean -cache failed"
    run as_user go clean -modcache || warn "go clean -modcache failed"
  fi
  prune_with cargo-cache cargo cache -r all   # consider --autoclean-expensive for a gentler pass
  prune_with pip   pip cache purge
  prune_with pip3  pip3 cache purge
  prune_with deno  deno clean
  prune_with composer composer clear-cache
  prune_with nuget dotnet nuget locals all --clear
  sweep_named_library_caches "$CALLER_USER_HOME/Library/Caches" "${LIBRARY_CACHES_PACKAGES[@]}"
  # bun refuses to run outside a project, so hand it a throwaway one.
  if user_runs bun; then
    info "bun: a bun process is running -- cache kept"
  elif as_user_have bun; then
    if [ "$DRY_RUN" = "1" ]; then echo "  would run: bun pm cache rm"
    else
      BUN_TMP="$(mktemp -d)"; chown "$CALLER_USER" "$BUN_TMP"
      as_user sh -c "cd '$BUN_TMP' && printf '{\"name\":\"t\",\"version\":\"1.0.0\"}' > package.json && bun pm cache rm" \
        || warn "bun cache prune failed"
      rm -rf "$BUN_TMP"
    fi
  else
    info "bun not installed, skipping"
  fi
fi

# Old Homebrew versions (kegs) and downloads: they stay freed, and nothing
# running uses a superseded keg. Both prefixes: nix-homebrew with
# enableRosetta=true provisions an arm64 prefix (/opt/homebrew) AND an
# x86_64 Rosetta prefix (/usr/local).
for _bp in /opt/homebrew/bin/brew /usr/local/bin/brew; do
  [ -x "$_bp" ] || continue
  echo "🍺 brew cleanup: $("$_bp" --prefix 2>/dev/null)"
  run as_user "$_bp" cleanup --prune=all || warn "brew cleanup failed for $_bp"
done

# --- VS Code extensions -----------------------------------------------------
# There is no `code --prune`: the CLI only offers --list/--install/--uninstall,
# so superseded versions accumulate forever. Measured here: azureterraform had
# 0.7.0 AND 0.9.0 (1.7 GB), sonarlint two copies (739 MB) -- 1.62 GB total.
#
# Superseded versions are always removed: VS Code never re-creates an old
# version, so this is a one-way win.
#
# VSCODE_PRUNE_HEAVY additionally deletes the big extensions outright. It is
# OFF by default on purpose: VS Code re-downloads them on next launch, so a
# clean run would delete them again next time -- a perpetual redownload loop
# rather than a saving. Set VSCODE_PRUNE_HEAVY=1 for a one-off reclaim.
VSCODE_EXT_DIRS=(
  "$CALLER_USER_HOME/.vscode/extensions"
  "$CALLER_USER_HOME/.vscode-insiders/extensions"
  "$CALLER_USER_HOME/.cursor/extensions"
)
VSCODE_HEAVY_GLOBS=(
  'ms-*terraform-*' 'ms-dotnettools.*' 'ms-azuretools.*'
  'codestream.codestream-*' 'sonarsource.*' 'asf.*' 'redhat.*'
)
prune_vscode_extensions() {
  local dir="$1" base old freed=0 k
  [ -d "$dir" ] || return 0
  # Superseded versions: strip the trailing -X.Y.Z[-platform] to group, keep
  # the highest by version sort.
  while IFS= read -r base; do
    local vers=(); while IFS= read -r v; do vers+=("$v"); done \
      < <(ls -1d "$dir/$base"-* 2>/dev/null | sort -V)
    [ ${#vers[@]} -lt 2 ] && continue
    for old in "${vers[@]:0:$((${#vers[@]}-1))}"; do
      k=$(du -sk "$old" 2>/dev/null | cut -f1); freed=$((freed + ${k:-0}))
      del "$old"
    done
  done < <(ls -1 "$dir" 2>/dev/null | sed -E 's/-[0-9]+\.[0-9]+\.[0-9]+(-.*)?$//' | sort | uniq -d)
  info "$(basename "$(dirname "$dir")"): superseded versions freed $((freed / 1024)) MB"

  if [ "${VSCODE_PRUNE_HEAVY:-0}" = "1" ]; then
    local g
    for g in "${VSCODE_HEAVY_GLOBS[@]}"; do
      for old in "$dir"/$g; do [ -d "$old" ] && del "$old"; done
    done
    info "$(basename "$(dirname "$dir")"): heavy globs removed (will redownload)"
  fi
}
echo "🧩 VS Code extensions"
for _d in "${VSCODE_EXT_DIRS[@]}"; do prune_vscode_extensions "$_d"; done

# --- orphaned brew casks / mas apps -----------------------------------------
# Casks present on disk but absent from casks.nix are drift: usually a rename
# (handbrake vs handbrake-app) leaving BOTH installed, or something commented
# out that was never uninstalled because homebrew.onActivation.cleanup="none".
# Reported, never auto-removed: deleting an app is not a cache operation.
brew_cask_drift_check() {
  local _b _brew_err _cask_list _orphans _dead _c _app _brew_info_err _brew_info_out
  _b="$(real_brew)"
  [ -n "$_b" ] || return 0
  [ -f "$SELF_DIR/casks.nix" ] || return 0
  # Enumerate the installed casks ONCE, with the exit status and stderr
  # preserved (#1918): both checks below used to re-run `brew list --cask`
  # inside process substitutions / command substitutions with 2>/dev/null,
  # so a present-but-failing brew silently produced empty results and the
  # run claimed "no drift" at exit 0. Fail closed instead, like search.sh's
  # list failure (#957): name the step, surface brew's own stderr, and
  # record the failure in BREW_DRIFT_FAILURES so the run exits non-zero
  # at the end (the #1337 tidy pattern). A genuinely empty successful
  # list keeps the normal path.
  _brew_err=$(mktemp)
  if ! _cask_list=$(as_user "$_b" list --cask 2>"$_brew_err"); then
    warn "brew list --cask failed -- orphan/dead-cask drift checks cannot run; a broken brew is not 'no drift'"
    [ -s "$_brew_err" ] && sed 's/^/     /' "$_brew_err" >&2
    rm -f "$_brew_err"
    BREW_DRIFT_FAILURES=$((BREW_DRIFT_FAILURES + 1))
    return 0
  fi
  rm -f "$_brew_err"
  # `brew list --cask` prints BARE names (docker-desktop) while casks.nix may
  # declare them tap-qualified (homebrew/cask/docker-desktop). Comparing the two
  # verbatim reported declared casks as orphans -- which is not a cosmetic bug,
  # it is an instruction to uninstall something the config asks for. Strip the
  # tap prefix from the declared side before comparing. Same shape as the
  # tap-qualified entries in brews.nix (gromgit/fuse/bindfs-mac).
  _orphans=$(comm -23 \
    <(printf '%s\n' "$_cask_list" | sort) \
    <(grep -oE '^[[:space:]]*"[^"]+"' "$SELF_DIR/casks.nix" | tr -d ' "' | sed 's|.*/||' | sort) 2>/dev/null)
  if [ -n "$_orphans" ]; then
    warn "casks installed but not in casks.nix (uninstall with: $_b uninstall --cask <name>)"
    printf '     %s\n' $_orphans
  fi
  # Casks whose app bundle is gone: the cask is registered but there is nothing
  # installed. Reported, never auto-removed -- an app can legitimately live
  # outside /Applications. Deliberately NOT wired to an --uninstall-orphans
  # flag: the test is "absent from casks.nix", and a temporarily commented-out
  # entry would then delete a working app. visual-studio-code is exactly that
  # case today.
  _dead=""
  # CLEAN_APPS_DIR is a test seam (same pattern as VSCODE_INSIDERS_APP_DIR in
  # patch-vscode-insiders.sh): production always uses the /Applications
  # default. The extraction must span spaces -- the old [^ ]* class could not
  # match a multi-word bundle name (Visual Studio Code.app), so those casks
  # extracted empty and were silently skipped by the MISSING check (#1902).
  # The grep is greedy -- .* extends to the LAST .app on the line -- so the
  # sed below truncates the match at the FIRST .app: a brew info line naming
  # a second bundle after the path (source and target artifacts) otherwise
  # extracts a non-path and falsely flags a present cask MISSING (#2190).
  _apps_dir="${CLEAN_APPS_DIR:-/Applications}"
  for _c in $_cask_list; do
    # Per-cask enumeration fails closed (#2066): a failing `brew info
    # --cask` used to produce an empty app path through a 2>/dev/null
    # pipeline (whose status is head's, not brew's), so the [ -n "$_app" ]
    # guard skipped the cask and the run claimed "no dead casks" at exit
    # 0. Name the cask and the step, surface brew's stderr, and record
    # the failure in BREW_DRIFT_FAILURES like the list-level check (#1918).
    _brew_info_err=$(mktemp)
    if ! _brew_info_out=$(as_user "$_b" info --cask "$_c" 2>"$_brew_info_err"); then
      warn "brew info --cask $_c failed -- dead-cask check cannot verify $_c; a broken brew query is not 'no dead casks'"
      [ -s "$_brew_info_err" ] && sed 's/^/     /' "$_brew_info_err" >&2
      rm -f "$_brew_info_err"
      BREW_DRIFT_FAILURES=$((BREW_DRIFT_FAILURES + 1))
      continue
    fi
    rm -f "$_brew_info_err"
    _app=$(printf '%s\n' "$_brew_info_out" | grep -oE "$_apps_dir/.*\.app" | head -1 | sed 's/\(\.app\).*/\1/' || true)
    [ -n "$_app" ] && [ ! -d "$_app" ] && _dead="$_dead $_c"
  done
  [ -n "$_dead" ] && { warn "casks installed but the app is MISSING from disk:"; printf '     %s\n' $_dead; }
  return 0
}
brew_cask_drift_check
mas_app_drift_check() {
  local _mas_err _mas_list _masorph
  have mas || return 0
  [ -f "$SELF_DIR/masApps.nix" ] || return 0
  # Enumerate the installed App Store apps ONCE, with the exit status and
  # stderr preserved (#2018): this check used to run `as_user mas list`
  # inside a process substitution with 2>/dev/null, so a present-but-
  # failing mas (signed out, StoreKit/network failure) silently produced
  # an empty stream indistinguishable from a successful empty listing and
  # the run claimed "no orphans". Fail closed like brew_cask_drift_check
  # (#1918): name the step, surface mas's own stderr, and record the
  # failure in MAS_DRIFT_FAILURES so the run exits non-zero at the end.
  _mas_err=$(mktemp)
  if ! _mas_list=$(as_user mas list 2>"$_mas_err"); then
    warn "mas list failed -- App Store drift check cannot run; a broken mas is not 'no orphans'"
    [ -s "$_mas_err" ] && sed 's/^/     /' "$_mas_err" >&2
    rm -f "$_mas_err"
    MAS_DRIFT_FAILURES=$((MAS_DRIFT_FAILURES + 1))
    return 0
  fi
  rm -f "$_mas_err"
  _masorph=$(comm -23 \
    <(printf '%s\n' "$_mas_list" | awk '{$1=""; sub(/ *\([^)]*\)$/,""); sub(/^ /,""); print}' | sort) \
    <(grep -oE '"[^"]+" = [0-9]+' "$SELF_DIR/masApps.nix" | sed -E 's/" = .*//; s/^"//' | sort) 2>/dev/null)
  [ -n "$_masorph" ] && { warn "App Store apps not in masApps.nix:"; printf '%s\n' "$_masorph" | sed 's/^/     /'; }
  return 0
}
mas_app_drift_check

# --- Other language/tool caches (--package-caches only) ----------------------
# Present-but-unlisted tools get cleaned; absent ones are informational only.
# Not here on purpose: ~/.cache/ms-playwright and ~/.cache/puppeteer (browser
# builds test runs launch) and /Library/Caches as a whole (every system
# daemon's cache).
if [ "$PACKAGE_CACHES" = "1" ]; then
  echo "🧽 Language/tool caches"
  for _rel in \
    .gradle/caches .nuget/packages .dotnet .gem .bundle .cache/pip .ivy2/cache \
    .sbt .stack-work .cocoapods/repos .pub-cache .deno .cache/yarn .cache/Homebrew \
    .rustup/toolchains/.tmp .cache/electron \
    .cache/node-gyp .cache/typescript .cache/deno .cache/prisma .cache/JetBrains
  do
    for _base in "$CALLER_USER_HOME" "$ROOT_HOME"; do
      [ -d "$_base/$_rel" ] && del "$_base/$_rel"
    done
  done
fi
[ -d /Library/Caches/com.apple.dt.Xcode ] && del /Library/Caches/com.apple.dt.Xcode

# --- Tier 3: stale-gated nix caches -----------------------------------------
# nix-collect-garbage manages /nix/store only; it never touches ~/.cache/nix,
# so this grows without bound.
echo "🧽 Tier 3 caches (older than ${CACHE_STALE_DAYS}d)"
sweep_eval_caches() {
  local home_dir="${1:-$CALLER_USER_HOME}"
  local _c _fresh _fresh_status _find_err
  for _c in "$home_dir"/.cache/nix/eval-cache-*; do
    [ -d "$_c" ] || continue
    # Check the find status separately from its output (#2167): a failed
    # probe (permission denied, I/O error, missing helper) also yields
    # empty output, and treating that as staleness would delete a cache
    # on no evidence -- the fail-open shape fixed for the brew checks in
    # #1918/#2066. Fail closed instead: name the entry and the step,
    # surface find's stderr, record the failure in EVAL_CACHE_FAILURES
    # so the run exits non-zero at the end, and keep the entry. A
    # genuinely stale cache (find succeeds, no recent files) is still
    # deleted; a fresh one is still kept.
    _find_err=$(mktemp)
    _fresh="$(find "$_c" -type f -mtime "-${CACHE_STALE_DAYS}" -print -quit 2>"$_find_err")"
    _fresh_status=$?
    if [ "$_fresh_status" -ne 0 ]; then
      warn "eval-cache freshness probe failed for $_c -- staleness unverifiable; keeping the cache"
      [ -s "$_find_err" ] && sed 's/^/     /' "$_find_err" >&2
      rm -f "$_find_err"
      EVAL_CACHE_FAILURES=$((EVAL_CACHE_FAILURES + 1))
      continue
    fi
    rm -f "$_find_err"
    [ -z "$_fresh" ] && del "$_c"
  done
}
sweep_eval_caches

# (A tarball-cache step used to run here: it expired refs in
# ~/.cache/nix/tarball-cache, then repacked it. Current nix writes
# tarball-cache-v2 instead, which keeps no refs at all -- measured 2026-12-08:
# 0 refs, 449 packs, 583 MiB -- so the step freed nothing, and pointing it at
# v2 would make `gc --prune=now` drop every object. Removed.)

# Stale flake GC roots: a `nix build` result symlink or direnv profile in a
# directory nobody has touched pins its whole closure in /nix/store. Dropping
# the root lets the next nix-collect-garbage reclaim it.
echo "🧽 Stale flake GC roots (>${CACHE_STALE_DAYS}d)"
sweep_stale_flake_gc_roots() {
  local gcroot_dir="${1:-/nix/var/nix/gcroots/auto}"
  [ -d "$gcroot_dir" ] || return 0
  local freed=0
  local link target owner_dir fresh fresh_status
  while IFS= read -r link; do
    target="$(readlink "$link" 2>/dev/null)" || continue
    [ -n "$target" ] || continue
    # The root points at a result symlink / .direnv profile inside a project.
    if [ ! -e "$target" ]; then
      del "$link"; freed=$((freed + 1)); continue
    fi
    # Probe the PROJECT, not the directory the symlink happens to sit in.
    #
    # nix-direnv lays out two kinds of root: .direnv/flake-profile-<hash> (the
    # devShell closure) and .direnv/flake-inputs/<hash>-source (one per flake
    # input). Taking dirname of the latter lands on flake-inputs/, which holds
    # nothing but symlinks -- and `find -type f` cannot see a symlink, so the
    # probe returned empty and the root read as stale no matter how active the
    # project was. Measured here: 44 of 50 direnv roots were being released
    # "stale by default" rather than on evidence.
    #
    # Walking up to the directory CONTAINING .direnv gives both kinds the same
    # owner and probes real source files. Cost of a wrong release is only a
    # `direnv reload`, but the decision should still be evidence-based.
    case "$target" in
      */.direnv/*) owner_dir="${target%%/.direnv/*}" ;;
      *)           owner_dir="$(dirname "$target")" ;;
    esac
    case "$target" in
      */.direnv/*|*/result|*/result-*)
        # Check the find status separately from its output (#1859): a
        # failed scan (I/O or permission error) also yields empty output,
        # and treating that as staleness would delete both the GC-root
        # link and the result symlink without freshness evidence. Warn
        # and preserve both paths on scan failure.
        fresh="$(find "$owner_dir" -maxdepth 2 -type f -mtime "-${CACHE_STALE_DAYS}" -print -quit 2>/dev/null)"
        fresh_status=$?
        if [ "$fresh_status" -ne 0 ]; then
          warn "flake GC root freshness scan failed for $owner_dir; preserving $link and $target"
        elif [ -z "$fresh" ] && _sp="$(oc_path_protected "$owner_dir" nolsof)"; then
          info "keeping the flake GC root of ${owner_dir/#$CALLER_USER_HOME/\~}: $_sp"   # live-work guard
        elif [ -z "$fresh" ]; then
          del "$link" "$target"; freed=$((freed + 1))
        fi
        ;;
    esac
  done < <(find "$gcroot_dir" -maxdepth 1 -type l 2>/dev/null)
  info "flake GC roots released: $freed"
}
sweep_stale_flake_gc_roots

# nix garbage collection runs LAST of the nix work, deliberately: expiring
# tarball-cache refs and releasing stale flake GC roots above is what makes
# paths collectable, and doing this first would defer every one of those
# reclaims to the NEXT run.
#
# nix-collect-garbage vs `nix store gc`: same collector underneath. The old CLI
# additionally understands -d (delete old profile generations), which is where
# most reclaimable space actually comes from; `nix store gc` is still flagged
# experimental and has no generation handling. Use both -- -d for generations,
# then a plain sweep for anything left unreferenced.
# -d deletes EVERY old generation, so the only rollback target left is the one
# currently active -- a bad switch then has nowhere to go back to. Keeping a
# window costs little (generations share almost all their store paths) and
# preserves rollback. NIX_KEEP_DAYS=0 restores the old scorched-earth -d.
# nix has no single flag for "newer than N days AND at least M generations":
# --delete-older-than is purely age-based, so a quiet fortnight would leave the
# current generation as the only rollback target. Widen the age window until at
# least NIX_KEEP_GENS old generations survive, then hand that to nix.
# NIX_KEEP_DAYS=0 restores the old scorched-earth -d.
NIX_KEEP_DAYS="${NIX_KEEP_DAYS:-7}"
NIX_KEEP_GENS="${NIX_KEEP_GENS:-5}"

nix_keep_window() {
  local profile="$1" days="$NIX_KEEP_DAYS" kept
  local now cutoff
  now=$(date +%s)
  while [ "$days" -lt 3650 ]; do
    cutoff=$(( now - days * 86400 ))
    kept=0
    while IFS= read -r line; do
      # "  42   2026-08-01 12:00:00   (current)"
      local gdate; gdate=$(echo "$line" | awk '{print $2" "$3}')
      local gts; gts=$(date -j -f "%Y-%m-%d %H:%M:%S" "$gdate" +%s 2>/dev/null) || continue
      [ "$gts" -ge "$cutoff" ] && kept=$((kept + 1))
    done < <(nix-env --list-generations --profile "$profile" 2>/dev/null)
    # kept includes the current generation, so require KEEP_GENS + 1
    [ "$kept" -ge $(( NIX_KEEP_GENS + 1 )) ] && break
    days=$(( days * 2 ))
  done
  printf '%s' "$days"
}

# Arithmetic -eq, not a string test: a zero written with leading zeros
# (000) also selects scorched-earth; as days=0 in nix_keep_window it would
# double 0 forever and never widen (#871).
if [ "$NIX_KEEP_DAYS" -eq 0 ]; then
  echo "🧊 nix store garbage collection (deleting ALL old generations)"
  run nix-collect-garbage -d || warn "nix-collect-garbage failed"
else
  _win="$(nix_keep_window /nix/var/nix/profiles/system)"
  if [ "$_win" != "$NIX_KEEP_DAYS" ]; then
    info "widened generation window ${NIX_KEEP_DAYS}d -> ${_win}d to keep >=${NIX_KEEP_GENS} generations"
  fi
  echo "🧊 nix store garbage collection (keeping last ${_win}d / >=${NIX_KEEP_GENS} generations)"
  run nix-collect-garbage --delete-older-than "${_win}d" \
    || warn "nix-collect-garbage --delete-older-than failed"
fi
run nix-store --gc || warn "nix-store --gc failed"

# --- Deliberately left alone ------------------------------------------------
# ~/.cache/opencode  - live runtime package cache (~420 MB) for the editor in
#                      daily use; removing it mid-session is not worth it.
# ~/.whisper/models  - static ASR weights (~6.2 GB). Artifacts, not a cache:
#                      mtime never advances on load, so staleness cannot tell
#                      "unused" from "loaded right now". If space is ever
#                      needed, gate on a long window (180d+) or delete a
#                      specific model by name; they refetch from HuggingFace at
#                      multi-GB cost.
# ~/.m2 corporate    - see note above; included by explicit request.
# ~/.cargo/git       - a force-pushed or deleted git dependency cannot come back.
# ~/.local/share/opencode/opencode.db - session database, not a cache.

#############################################################################
# HALF 1b — logs
#############################################################################
echo "🧻 logs"
# --- pytest tmp_path factory runs -------------------------------------------
# pytest's tmp_path/tmpdir fixtures create $TMPDIR/pytest-of-<user>/pytest-<N>/
# and keep only the last few (tmp_path_retention_count, default 3). They are
# therefore self-limiting at rest -- measured 16-20 MB here across 7 runs. But
# a suite IN FLIGHT can hold gigabytes: this directory was 2.0 GB mid-run and
# 16 MB a minute later.
#
# That is why the rule is age-based and NOT "keep only the newest". Deleting
# every run but the newest would destroy the tmpdir of any suite running
# concurrently -- including a second suite started moments ago -- and pytest
# gives no lock to detect that. Anything older than PYTEST_KEEP_HOURS cannot
# belong to a live run, so that window is the safe equivalent. The newest run
# is additionally always kept, so `pytest-current` never dangles.
PYTEST_KEEP_HOURS="${PYTEST_KEEP_HOURS:-4}"
_pt_removed=0
_pt_seen=" "
for _ptbase in "$CALLER_USER_HOME/.local/share/opencode/tmp" "${TMPDIR:-/tmp}" /tmp "$VAR_FOLDERS_ROOT"/*/*/T; do
  [ -d "$_ptbase" ] || continue
  # $TMPDIR is often one of the other bases (here it is opencode's tmp), and
  # visiting a base twice counted and listed its runs twice.
  _pt_real="$(cd "$_ptbase" 2>/dev/null && pwd -P)" || continue
  case "$_pt_seen" in *" $_pt_real "*) continue ;; esac
  _pt_seen="$_pt_seen$_pt_real "
  for _ptdir in "$_ptbase"/pytest-of-*; do
    [ -d "$_ptdir" ] || continue
    # Newest real run (ignore the pytest-current symlink) is always preserved.
    # Computed with the portable stat helper (#1068): the old GNU-only
    # `stat -c` pipeline silently yielded "" on macOS, disabling this guard.
    _newest=""; _newest_mtime=-1
    for _cand in "$_ptdir"/pytest-*; do
      [ -d "$_cand" ] && [ ! -L "$_cand" ] || continue
      _cand_mtime="$(stat_mtime_epoch "$_cand")"
      case "$_cand_mtime" in ''|*[!0-9]*) continue ;; esac
      if [ "$_cand_mtime" -gt "$_newest_mtime" ]; then _newest="$_cand"; _newest_mtime="$_cand_mtime"; fi
    done
    unset _cand _cand_mtime _newest_mtime
    while IFS= read -r _run; do
      [ -n "$_run" ] || continue
      [ "$_run" = "$_newest" ] && continue
      del "$_run"; _pt_removed=$((_pt_removed + 1))
    done < <(find "$_ptdir" -maxdepth 1 -mindepth 1 -type d -name 'pytest-*' \
               -mmin "+$((PYTEST_KEEP_HOURS * 60))" 2>/dev/null)
    # A pytest-current symlink whose target we just removed is dead weight.
    [ -L "$_ptdir/pytest-current" ] && [ ! -e "$_ptdir/pytest-current" ] && del "$_ptdir/pytest-current"
    [ "$DRY_RUN" = "1" ] || rmdir "$_ptdir" 2>/dev/null   # only succeeds if it is now empty; never in --dry-run
  done
done
[ "$_pt_removed" -gt 0 ] && info "pytest: removed $_pt_removed run dirs older than ${PYTEST_KEEP_HOURS}h"

# The oseries checkout is a real working repo, not scratch: delete it
# only when it holds no work that exists nowhere else (#2040).
OSERIES_DIR="$CALLER_USER_HOME/git/oseries"
if _oseries_reason="$(git_checkout_keep_reason "$OSERIES_DIR")"; then
  warn "keeping ${OSERIES_DIR/#$HOME/\~}: $_oseries_reason"
elif [ -d "$OSERIES_DIR" ] && _oseries_reason="$(oc_protected_reason "$OSERIES_DIR")"; then
  warn "keeping ${OSERIES_DIR/#$HOME/\~}: $_oseries_reason"   # live-work rule
else
  del "$OSERIES_DIR"
fi
unset _oseries_reason
OPS_LOG_DIR="$CALLER_USER_HOME/.cache/operations-portal/logs"
if [ -d "$OPS_LOG_DIR" ]; then
  # operations-portal rotates daily but never prunes: retention_days is defined
  # in config yet never read by app/utils/logging.py, so rotated logs accumulate
  # forever. With a DEBUG default level this reached 60 GB.
  if [ "$LOG_STALE_DAYS" -eq 0 ]; then
    del "$OPS_LOG_DIR"
  else
    if [ "$DRY_RUN" = "1" ]; then echo "  would delete logs older than ${LOG_STALE_DAYS}d in $OPS_LOG_DIR"
    else
      find "$OPS_LOG_DIR" -type f -mtime "+${LOG_STALE_DAYS}" -delete 2>/dev/null
      find "$OPS_LOG_DIR" -mindepth 1 -type d -empty -delete 2>/dev/null
    fi
  fi
fi

echo "🧹 short-lived scratch (tool-prefixed single-run dirs, 2 locations)"
# Same junk, two unrelated locations: ~/.local/share/opencode/tmp (opencode's
# own scratch convention) and /private/var/folders/*/*/T (the real $TMPDIR,
# otherwise reached only by the opt-in --tmpdir wipe below). Whichever TMPDIR
# a given subprocess inherits decides which pile it lands in, so both need
# the same sweep. Hundreds of single-run fixture/profile/build dirs
# accumulate in each (mcpx-fake-NNNN, mw_ctrl_test_XXXXXXXX,
# telemetry_test_XXXXXXXX, playwright-artifacts-XXXXXX,
# openchamber-*-XXXXXX...), each named by a tool whose own lifecycle is
# "create at process start, delete at process end" -- a Go t.TempDir(), a
# Python tempfile.mkdtemp(), a Playwright/OpenChamber artifact dir. One
# surviving past a few hours means the process that made it crashed or was
# killed before its own cleanup ran; nothing legitimate holds these open for
# half a day. That is what makes an ON-BY-DEFAULT short TTL safe here, unlike
# --tmpdir (which cannot tell a crashed process's leftovers from a live one's
# and so stays opt-in and all-or-nothing).
#
# Matched by NAME PREFIX only. Generic mktemp output (tmp.XXXXXXXX,
# tmpXXXXXXXX) and short/generic prefixes (oc-XXXXXX, seen holding what looks
# like a sandboxed throwaway $HOME) carry no reliably-unique tool identity,
# so "safe to delete" cannot be inferred from the name alone -- those are
# left for --tmpdir / manual review rather than risking a false match.
SHORT_SCRATCH_STALE_HOURS="${SHORT_SCRATCH_STALE_HOURS:-8}"

# sweep_short_lived_scratch BASE -- stale by TOP-LEVEL mtime only, in ONE find
# pass across the whole directory, not a `find` per entry. Measured at
# ~/.local/share/opencode/tmp: >12,000 entries, and a per-entry `find -mmin
# -quit` subprocess (cheap on its own) turned into minutes of pure fork
# overhead at that count. A single pass costs under a tenth of a second for
# the same answer: which top-level names were touched inside the window,
# checked once, then looked up in bash for every glob match.
#
# Own-mtime, not contents: these fixtures are written once at creation and
# abandoned, not rewritten in place, so a directory's own mtime (bumped by
# adding/removing/renaming entries inside it) is sufficient evidence here.
# The postgres-cluster sweep below needs the stronger contents-aware check
# instead, because postgres rewrites existing files without renaming them.
#
# Staleness only nominates an entry: before any del, the #1803 open-handle
# guard must clear it -- a held entry, or one whose handles cannot be
# verified, is kept (#2035), exactly as in the sibling sweeps.
_ss_total_removed=0
sweep_short_lived_scratch() {
  local base="$1" removed=0 handles_rc
  [ -d "$base" ] || return 0
  local -a fresh_names=()
  local f entry name g match fresh_list fresh_name is_fresh
  if ! fresh_list=$(mktemp "${TMPDIR:-/tmp}/clean-short-scratch.XXXXXX"); then
    warn "short-lived scratch ($base): cannot create freshness-scan file; skipping this base"
    return 0
  fi
  if ! find "$base" -maxdepth 1 -mindepth 1 -mmin "-$((SHORT_SCRATCH_STALE_HOURS * 60))" -print0 > "$fresh_list" 2>/dev/null; then
    rm -f "$fresh_list"
    warn "short-lived scratch ($base): freshness scan failed; skipping this base"
    return 0
  fi
  while IFS= read -r -d '' f; do
    fresh_names+=("${f##*/}")
  done < "$fresh_list"
  rm -f "$fresh_list"
  for entry in "$base"/*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name="${entry##*/}"
    short_scratch_is_kept "$name" && continue
    is_fresh=0
    for fresh_name in "${fresh_names[@]}"; do
      [ "$fresh_name" = "$name" ] && { is_fresh=1; break; }
    done
    [ "$is_fresh" = 1 ] && continue   # touched inside the window: keep
    match=0
    for g in "${SHORT_SCRATCH_GLOBS[@]}"; do
      # shellcheck disable=SC2053
      [[ "$name" == $g ]] && { match=1; break; }
    done
    [ "$match" = 1 ] || continue
    dir_has_open_handles "$entry"; handles_rc=$?
    [ "$handles_rc" -eq 0 ] && continue  # something has it open
    if [ "$handles_rc" -eq 2 ]; then echo "  keeping (cannot verify open handles; lsof unavailable): ${entry/#$CALLER_USER_HOME/\~}"; continue; fi
    if _sp="$(oc_protected_reason "$entry" nolsof)"; then  # live-work guard
      echo "  keeping ($_sp): ${entry/#$CALLER_USER_HOME/\~}"; continue
    fi
    del "$entry"; removed=$((removed + 1))
  done
  # Stale uv cache locks: a crashed `uv` leaves one of these behind, which is
  # exactly what makes the `uv cache prune` tier above wait out its own
  # UV_LOCK_TIMEOUT instead of running. Same open-handle guard as the entries
  # above (#2035): a lock whose handles are held or cannot be verified is
  # kept -- deleting a live lock file would let a second uv run concurrently.
  while IFS= read -r lock; do
    dir_has_open_handles "$lock"; handles_rc=$?
    [ "$handles_rc" -eq 0 ] && continue  # something has it open
    if [ "$handles_rc" -eq 2 ]; then echo "  keeping (cannot verify open handles; lsof unavailable): ${lock/#$CALLER_USER_HOME/\~}"; continue; fi
    if _sp="$(oc_protected_reason "$lock" nolsof)"; then  # live-work guard
      echo "  keeping ($_sp): ${lock/#$CALLER_USER_HOME/\~}"; continue
    fi
    del "$lock"; removed=$((removed + 1))
  done < <(find "$base" -maxdepth 1 -name 'uv-*.lock' -mmin "+$((SHORT_SCRATCH_STALE_HOURS * 60))" 2>/dev/null)
  _ss_total_removed=$((_ss_total_removed + removed))
  [ "$removed" -gt 0 ] && info "short-lived scratch (${base/#$CALLER_USER_HOME/\~}): removed $removed entries older than ${SHORT_SCRATCH_STALE_HOURS}h"
}
sweep_short_lived_scratch "$CALLER_USER_HOME/.local/share/opencode/tmp"
for _vf_t in "$VAR_FOLDERS_ROOT"/*/*/T; do
  [ -d "$_vf_t" ] || continue
  sweep_short_lived_scratch "$_vf_t"
done
[ "$_ss_total_removed" -eq 0 ] && info "short-lived scratch: nothing older than ${SHORT_SCRATCH_STALE_HOURS}h in either location"

# unknown_scratch_is_known() / sweep_unknown_large_scratch() are defined
# earlier (scope-independent, alongside SHORT_SCRATCH_GLOBS) so
# --only-unknown-scratch can call them without running anything above first.
sweep_unknown_large_scratch "$CALLER_USER_HOME/.local/share/opencode/tmp"
for _vf_t in "$VAR_FOLDERS_ROOT"/*/*/T; do
  [ -d "$_vf_t" ] || continue
  sweep_unknown_large_scratch "$_vf_t"
done
[ "${#UNKNOWN_SCRATCH_HITS[@]}" -gt 0 ] && info "unknown-scratch catch-all: ${#UNKNOWN_SCRATCH_HITS[@]} entries >=${UNKNOWN_SCRATCH_MIN_MB}MB and >${UNKNOWN_SCRATCH_STALE_DAYS}d old (see report at the end)$([ "$PRUNE_UNKNOWN_SCRATCH" != "1" ] && echo " -- flagged only, pass --prune-unknown-scratch to delete")"

# Ad hoc postgres data dirs (by PG_VERSION marker -- same signal
# the per-repo sweep below uses) landing directly in either
# scratch root above, e.g. a stray `heron-once-pg`. Same 8h window as the
# test fixtures above, by request -- not left at a longer "idle overnight"
# default, on the theory that a RUNNING postgres keeps this safe regardless:
# checkpointer writes WAL/data files every few minutes by default even with
# zero query traffic, so a live cluster's own mtime almost never goes 8h
# stale in the first place, and the lsof open-handle check below catches the# rest (the listening socket file alone counts as an open handle). The
# window only bites a cluster whose postgres process is actually gone.
# Checked recursively, unlike the sweep above: postgres rewrites existing
# files (WAL, data pages) without renaming them, so the cluster directory's
# own mtime can go stale while writes are still landing inside it. There are
# at most a handful of these on a whole machine, so a `find` + `lsof` per
# match costs nothing.
PG_SCRATCH_STALE_HOURS="${PG_SCRATCH_STALE_HOURS:-8}"
sweep_ad_hoc_postgres_dirs() {
  local base="$1" marker pgdir handles_rc
  [ -d "$base" ] || return 0
  while IFS= read -r marker; do
    pgdir="$(dirname "$marker")"
    case "$pgdir" in "$base/opencode"/*) continue ;; esac # owned by the guarded opencode scratch sweep, not here
    fresh_probe ad-hoc-postgres "$pgdir" "$pgdir" -type f -not -name "$SPOTLIGHT_MARKER" -mmin "-$((PG_SCRATCH_STALE_HOURS * 60))" -print -quit || continue  # freshness unverifiable (#2286): keep
    if [ -z "$FRESH_PROBE_RESULT" ]; then
      dir_has_open_handles "$pgdir"; handles_rc=$?
      if [ "$handles_rc" -eq 2 ]; then
        echo "  keeping (cannot verify open handles; lsof unavailable): ${pgdir/#$CALLER_USER_HOME/\~}"
      elif [ "$handles_rc" -eq 1 ] && _sp="$(oc_path_protected "$pgdir" nolsof)"; then
        echo "  keeping ($_sp): ${pgdir/#$CALLER_USER_HOME/\~}"   # live-work guard
      elif [ "$handles_rc" -eq 1 ]; then
        if [ "$DRY_RUN" = "1" ]; then echo "  would remove (postgres data dir, idle >${PG_SCRATCH_STALE_HOURS}h): ${pgdir/#$CALLER_USER_HOME/\~}"
        else echo "  removing (postgres data dir, idle >${PG_SCRATCH_STALE_HOURS}h): ${pgdir/#$CALLER_USER_HOME/\~}"; del "$pgdir"; fi
      fi
    fi
  done < <(find "$base" -maxdepth 2 -name PG_VERSION -type f 2>/dev/null)
}
sweep_ad_hoc_postgres_dirs "$CALLER_USER_HOME/.local/share/opencode/tmp"
for _vf_t in "$VAR_FOLDERS_ROOT"/*/*/T; do
  [ -d "$_vf_t" ] || continue
  sweep_ad_hoc_postgres_dirs "$_vf_t"
done

echo "🧻 /private/var/folders"
# OPT-IN (--tmpdir). This is the LIVE per-user temp directory: $TMPDIR resolves
# into it, and processes running right now hold state there. Measured 349 MB
# here against 42 GB free -- not worth taking out from under a running session.
#
# It is also where scratch git worktrees end up when something ignores the
# durable worktree root, and the OS sweeps this path on its own schedule, so
# anything here is already living on borrowed time. Wiping it by hand just
# makes the loss immediate instead of eventual.
if [ "$CLEAN_TMPDIR" != "1" ]; then
  info "/private/var/folders skipped (pass --tmpdir to clear it; ~350 MB, wipes live \$TMPDIR)"
elif [ "$DRY_RUN" = "1" ]; then
  if _why="$(tmpdir_sweep_refusal)"; then
    warn "/private/var/folders sweep would be refused: $_why"
    outcome_fail "var-folders-sweep" "live-work guard" "$VAR_FOLDERS_ROOT" 1 "$_why"
  else
    echo "  would clear /private/var/folders (keeping zz)"
  fi
else
  # Shared with --only-tmpdir (see run_tmpdir_sweep above): a failure
  # here is remembered and the run exits non-zero at the very end,
  # once the remaining sweeps and the final report have run (#1270).
  run_tmpdir_sweep
fi

if [ "$EMPTY_TRASH" = "1" ]; then
  del "$CALLER_USER_HOME/.Trash/"* "$ROOT_HOME/.Trash/"*
else
  info "Trash kept (pass --empty-trash to empty it)"
fi

fi  # DO_CACHES

#############################################################################
# HALF 2 — per-repo work, then maintenance
#############################################################################
if [ "$DO_REPOS" = "1" ]; then

DARGS=()
if [ -n "$TARGET_PATH" ]; then
  DARGS+=(--path "$TARGET_PATH")
elif [ "$(realpath ~)" = "$CALLER_USER_HOME" ]; then
  # This process's HOME already IS the caller's home, so let
  # git-discover-repos use $HOME (its default when no --user is
  # passed). Passing --user here would resolve the account's passwd home instead,
  # bypassing an overridden HOME -- a test fixture HOME named after a
  # real user would then scan (and clean) that user's REAL home
  # (Codex P1 on PR #1342).
  DARGS+=(--auto)
else
  # Root after the sudo re-exec: HOME is root's, so name the caller.
  DARGS+=(--auto --user "$CALLER_USER")
fi
[ -n "$DEPTH_LIMIT" ] && DARGS+=(--depth "$DEPTH_LIMIT")
[ -n "$FOLLOW" ] && { [ "$FOLLOW" = "1" ] && DARGS+=(--follow) || DARGS+=(--no-follow); }

# In auto/full mode, assert the global git scheduler first. Basically a no-op
# when already configured. Skipped for --path, which is single-repo scoped.
if [ "$DO_MAINTENANCE" = "1" ] && [ -z "$TARGET_PATH" ]; then
  echo "🔧 git maintenance: system"
  run "$SELF_DIR/git-maintain-repos" --system || warn "maintenance --system failed"
fi

DISCOVERY_FILE="$(mktemp)"
REPOS_ONLY_FILE="$(mktemp)"
OWNERS_FILE="$(mktemp)"
DISCOVER_ERR="$(mktemp)"
oc_load_session_dirs
trap 'rm -f "$DISCOVERY_FILE" "$REPOS_ONLY_FILE" "$OWNERS_FILE" "$DISCOVER_ERR"; oc_cleanup_tmpfiles' EXIT

# ONE discovery pass feeds everything below: .trash removal, artifact pruning,
# Spotlight markers and the maintenance repo list.
#
# Discovery failure must be loud (#1276, mirroring #1268): the old call
# discarded discover's stderr and only warned, so a git-discover-repos
# failure looked exactly like an empty tree -- "0 repos" at exit 0 while
# the caches half had already run. Capture stderr, surface it, and fail
# the run with discover's exit code.
echo "🔎 discovering repositories and artifacts"
# As the caller, never as root: git run as root in the user's repos leaves
# root-owned files there (fsmonitor sockets, index refreshes). VAR_FOLDERS_ROOT
# is passed explicitly because sudo resets the environment.
as_user env VAR_FOLDERS_ROOT="$VAR_FOLDERS_ROOT" "$SELF_DIR/git-discover-repos" "${DARGS[@]}" --find all --status > "$DISCOVERY_FILE" 2>"$DISCOVER_ERR"
discover_rc=$?
if [ "$discover_rc" -ne 0 ]; then
  echo "clean.sh: git-discover-repos failed with exit $discover_rc" >&2
  [ -s "$DISCOVER_ERR" ] && cat "$DISCOVER_ERR" >&2
  exit "$discover_rc"
fi
# Discovery records are kind<TAB>path (or FOUND<TAB>reason<TAB>status<TAB>path):
# the path is the remainder after the leading field(s), never a split
# field — a path containing a tab must survive byte-for-byte (#2490,
# #1921's guarantee), so these filters cut at the first tab(s) with
# index/substr instead of printing $2/$4.
awk -F'\t' '$1=="repo"{i=index($0,"\t"); print substr($0,i+1)}' "$DISCOVERY_FILE" > "$REPOS_ONLY_FILE"
# Artifact ownership is resolved against repos AND worktrees, while maintenance
# still runs against REPOS_ONLY_FILE alone. Keeping these separate matters: a
# linked worktree has no real repo as a path prefix, so resolving ownership from
# the repo list alone never matched anything under one. Every artifact dir in
# every worktree was therefore only Spotlight-marked and never pruned -- 32 GB
# of .venv/node_modules here, 28 GB of it under a single nested container.
# Worktrees must NOT enter the maintenance loop: they share the parent's object
# store, so maintaining each would repeat identical work N times.
awk -F'\t' '$1=="repo"||$1=="worktree"{i=index($0,"\t"); print substr($0,i+1)}' "$DISCOVERY_FILE" > "$OWNERS_FILE"
n_repos=$(wc -l < "$REPOS_ONLY_FILE" | tr -d ' ')
n_wt=$(awk -F'\t' '$1=="worktree"' "$DISCOVERY_FILE" | wc -l | tr -d ' ')
n_found=$(awk -F'\t' '$1=="FOUND"' "$DISCOVERY_FILE" | wc -l | tr -d ' ')
echo "   $n_repos repos, $n_wt worktrees, $n_found artifact dirs"

# Every name the live-work guard may be asked about in this half, searched
# for in the notes in one batch: the owning trees, the parents of artifacts
# outside any tree, and the entries of the opencode scratch roots.
echo "📝 checking which trees the operators' notes name"
# Every path component of every tree and artifact parent (the guard also
# checks the trees above a tree, up to the nearest broad root), plus the
# entries of the opencode scratch roots.
NAMES_FILE="$(mktemp /tmp/clean-names.XXXXXX)"
{
  awk -F'\t' '$1=="repo"||$1=="worktree"{i=index($0,"\t"); print substr($0,i+1)} $1=="FOUND"{p=$0; for(k=0;k<3;k++){i=index(p,"\t"); p=substr(p,i+1)} print p}' "$DISCOVERY_FILE" \
    | awk -F/ '{for (i = 1; i <= NF; i++) print $i}'
  if [ -z "$TARGET_PATH" ]; then
    for _ocd in "$OC_SHARE_DIR/tmp/opencode" "$OC_SHARE_DIR/worktree" "$OC_SHARE_DIR" "$VAR_FOLDERS_ROOT"/*/*/T/opencode; do
      [ -d "$_ocd" ] && ls -A "$_ocd" 2>/dev/null
    done
  fi
} >"$NAMES_FILE"
oc_prepare_named "$NAMES_FILE"
rm -f "$NAMES_FILE"

# Is a repo/worktree safe to prune artifacts from? Two independent gates.
#
# 1. mtime: no source file modified within ARTIFACT_STALE_DAYS. Artifact dirs,
#    .git and .worktrees are excluded from the probe; nested repos are evaluated
#    as their own units.
#
# 2. clean working tree. This is an ACTIVITY proxy, not a safety gate -- every
#    .venv/node_modules here is gitignored (measured: 0 of 74 git-tracked), so
#    removing one cannot destroy tracked work, committed or otherwise. It is
#    here because mtime alone is not a usable activity signal for worktrees:
#    `git worktree add`, `checkout` and rebase stamp EVERY file they write with
#    the current time, so a tree that was merely materialised looks identical to
#    one being actively edited. Measured here: one worktree had all 7846 of its
#    files inside a single 60-second window. Uncommitted changes are the part
#    that reliably means "someone is mid-task".
#
# Deliberately NOT gated on unpushed commits: 29 of 50 worktrees here have no
# upstream at all and 5 are detached, so `log @{u}..HEAD` cannot be evaluated
# for most of them -- it silently reports 0 and reads as a safety signal it is
# not. Irrelevant to artifact deletion in any case, per the note above.
git_tree_is_clean() {
  [ -e "$1/.git" ] || return 0     # not a repo/worktree: nothing git can say
  # Fail closed on a failed status scan (#2250): a corrupt index, an
  # unreadable object store, a broken worktree .git pointer or a
  # transient git failure makes `git status` exit non-zero with empty
  # output, which the old piped one-liner read as "clean" -- and this
  # gate guards deletion paths. Same fail-closed shape as #1861:
  # capture the output without a pipe (a pipe would mask git's exit
  # status), warn, and read "could not check" as not clean. (Plain
  # assignment, not local: local would mask the substitution's exit
  # status.)
  local status_out
  status_out="$(as_user git -C "$1" status --porcelain 2>/dev/null)"
  if [ $? -ne 0 ]; then
    echo "  warning: git status failed for $1; treating tree as not clean (fail closed)" >&2
    return 1
  fi
  [ -z "$status_out" ]
}

repo_is_idle() {
  git_tree_is_clean "$1" || return 1
  fresh_probe repo-idle "$1" "$1" \
      \( "${CACHE_EXPR[@]}" -o "${RISK_EXPR[@]}" -o -name .git -o -name .worktrees \) -prune -o \
      -type f -mtime "-${ARTIFACT_STALE_DAYS}" -print -quit || return 1
  [ -z "$FRESH_PROBE_RESULT" ]
}

# Non-git analogue of repo_is_idle for the artifact loop's parent probe:
# same freshness expression, same fail-closed probe (#2253). Mtime is the
# only evidence for a plain directory tree, so a failed scan must read as
# active, never as idle.
parent_is_idle() {
  fresh_probe artifact-parent "$1" "$1" \
      \( "${CACHE_EXPR[@]}" -o "${RISK_EXPR[@]}" -o -name .git -o -name .worktrees \) -prune -o \
      -type f -mtime "-${ARTIFACT_STALE_DAYS}" -print -quit || return 1
  [ -z "$FRESH_PROBE_RESULT" ]
}

# A dirty/active OWNING repo still protects its SOURCE from repo_is_idle, but
# a cache-type artifact (.venv, node_modules, __pycache__, ...) is never
# source -- it is what repo_is_idle's own comment already says, gitignored
# and incapable of holding tracked work. So an artifact gets a second,
# independent path to deletion even when its owning repo reads as active:
# its OWN contents are stale, AND nothing has it open right now.
#
# Deliberately its OWN window, not ARTIFACT_STALE_DAYS: that one also decides
# whether the REPO is idle (gates the --deep git-maintenance downgrade and
# the fully-idle artifact path), a slower-moving signal worth keeping at a
# day. A build cache sitting untouched in an otherwise-dirty repo is safe to
# reclaim much sooner than that -- hours, not days.
ACTIVE_ARTIFACT_STALE_HOURS="${ACTIVE_ARTIFACT_STALE_HOURS:-8}"
#
# The second check matters specifically because staleness alone is not
# enough evidence for .venv/node_modules the way it is for source files: a
# long-running `uv run` dev server can hold a venv open for days without ever
# touching a file inside it, so an mtime check alone would delete out from
# under a live process. lsof's cost is proportional to system-wide open
# files, not the target directory's size, so this stays cheap whether the
# artifact is a two-file cache or a 50,000-file venv.
#
# Excludes the Spotlight marker itself from the staleness check: the first
# time this artifact was judged not-yet-prunable, mark_dir() touched
# .metadata_never_index inside it -- a file this script wrote, not evidence
# of anyone using the artifact. Without the exclusion, that one touch would
# make the directory look "recently modified" for a full
# ACTIVE_ARTIFACT_STALE_HOURS after every mark, purely because of the
# bookkeeping file clean.sh itself left behind. Verified against a real
# worktree's .venv: its only file inside the window was its own marker.
artifact_is_prunable() {
  local path="$1" handles_rc
  # Fail closed on a failed freshness scan (#1861): an empty result is
  # only evidence of staleness when find actually ran. Its exit status
  # used to be discarded, so a failed scan (bad path, partial traversal)
  # read as "no fresh files" and the caller deleted the artifact. Same
  # fail-closed shape as the #1853 scratch sweep. (Plain assignment, not
  # local: local would mask the substitution exit status.)
  local fresh
  fresh="$(find "$path" -type f -not -name "$SPOTLIGHT_MARKER" -mmin "-$((ACTIVE_ARTIFACT_STALE_HOURS * 60))" -print -quit 2>/dev/null)"
  if [ $? -ne 0 ]; then
    echo "  warning: freshness scan failed for $path; keeping artifact (fail closed)" >&2
    return 1
  fi
  [ -n "$fresh" ] && return 1
  dir_has_open_handles "$path"; handles_rc=$?
  [ "$handles_rc" -eq 0 ] && return 1
  if [ "$handles_rc" -eq 2 ]; then
    echo "  warning: cannot verify open handles for $path (lsof unavailable); keeping artifact (fail closed)" >&2
    return 1
  fi
  return 0
}

# Spotlight markers are non-destructive and reversible, so they are applied
# regardless of staleness -- and re-applied to the empty stub left behind after
# a delete, so the directory is already excluded when a build regenerates it.
mark_dir() {
  local d="$1"
  [ -d "$d" ] || return 0
  # App static trees may be committed or feed flat-static manifests. Never add
  # an untracked Spotlight marker to them.
  [ "${d##*/}" = "static" ] && return 0
  # A symlinked marker is never followed (#1586): warn distinctly and
  # skip -- the [ -e ] check below would count a live symlink as
  # already present, and spotlight_mark would refuse it anyway.
  if [ -L "$d/$SPOTLIGHT_MARKER" ]; then
    echo "  warning: cannot write $d/$SPOTLIGHT_MARKER (symlink; not followed)" >&2
    return 0
  fi
  if [ -e "$d/$SPOTLIGHT_MARKER" ]; then
    # Existing marker: not a new mark, but ownership is re-asserted
    # (and a non-regular marker named) via spotlight_mark (#2775) --
    # an early return here left a root-created marker wrongly owned
    # in the caller's tree forever, invisibly.
    [ "$DRY_RUN" = "1" ] || spotlight_mark "$d" "$CALLER_USER" >/dev/null
    return 0
  fi
  if [ "$DRY_RUN" = "1" ]; then echo "  would mark: ${d/#$HOME/\~}"; MARKED=$((MARKED + 1)); return 0; fi
  spotlight_mark "$d" "$CALLER_USER" && MARKED=$((MARKED + 1))
}
# rm -rf then recreate is FASTER than emptying in place: `find -delete` stats and
# traverses every entry, while rm -rf uses the bulk unlink path. The stub costs
# two syscalls.
#
# Except virtualenvs, which are deleted outright with no stub. uv (and venv
# tooling generally) treats an existing .venv without pyvenv.cfg as a broken
# environment and refuses to use or replace it, so the empty stub, marker and
# all, made every cleaned project fail until the directory was removed by hand.
# They lose the Spotlight marker until the next clean re-marks the new one.
NO_STUB_NAMES=(.venv venv)
del_and_stub() {
  del "$1"
  local _n
  for _n in "${NO_STUB_NAMES[@]}"; do
    [ "${1##*/}" = "$_n" ] && return 0
  done
  if [ "$DRY_RUN" != "1" ]; then
    mkdir -p "$1" 2>/dev/null && chown "$CALLER_USER" "$1" 2>/dev/null
  fi
  mark_dir "$1"
}

MARKED=0; TRASHED=0; PRUNED=0; SKIPPED_TRACKED=0; NONGIT=0; PROTECTED=0
# IDLE_CACHE maps a repo/parent path to its idle verdict (idle|active).
# Parallel indexed arrays rather than an associative array: that
# declaration needs Bash 4+, but the supported entrypoints (./clean.sh via its
# /usr/bin/env bash shebang, just clean) can resolve to the Bash 3.2
# macOS ships at /bin/bash (#1829). Lookup is linear; the cache holds
# one entry per distinct repo/parent in a single walk, so it stays tiny.
IDLE_CACHE_KEYS=()
IDLE_CACHE_VALUES=()
idle_cache_get() { # idle_cache_get <path> - sets IDLE_CACHE_VALUE; returns 1 on a miss
  local _i
  IDLE_CACHE_VALUE=""
  for (( _i = 0; _i < ${#IDLE_CACHE_KEYS[@]}; _i++ )); do
    if [ "${IDLE_CACHE_KEYS[$_i]}" = "$1" ]; then
      IDLE_CACHE_VALUE="${IDLE_CACHE_VALUES[$_i]}"
      return 0
    fi
  done
  return 1
}
idle_cache_set() { # idle_cache_set <path> <idle|active>
  local _i
  for (( _i = 0; _i < ${#IDLE_CACHE_KEYS[@]}; _i++ )); do
    if [ "${IDLE_CACHE_KEYS[$_i]}" = "$1" ]; then
      IDLE_CACHE_VALUES[$_i]="$2"
      return 0
    fi
  done
  IDLE_CACHE_KEYS+=("$1")
  IDLE_CACHE_VALUES+=("$2")
}

# artifact_owner <path> -- sets ARTIFACT_OWNER to the longest repo or
# worktree that contains <path> (empty when none does).
artifact_owner() {
  local r
  ARTIFACT_OWNER=""
  while IFS= read -r r; do
    case "$1" in "$r"/*) [ ${#r} -gt ${#ARTIFACT_OWNER} ] && ARTIFACT_OWNER="$r" ;; esac
  done < "$OWNERS_FILE"
}
# unit_protection <tree> -- sets UNIT_PROT to the live-work reason that
# protects everything in <tree>, or to empty. Cached per tree.
unit_protection() {
  if ! idle_cache_get "prot:$1"; then
    idle_cache_set "prot:$1" "$(oc_path_protected "$1" nolsof)"
    idle_cache_get "prot:$1"
  fi
  UNIT_PROT="$IDLE_CACHE_VALUE"
}

echo "🗑  .trash, artifacts, Spotlight markers"
while IFS=$'\t' read -r tag reason status path; do
  [ "$tag" = "FOUND" ] || continue
  artifact_owner "$path"
  owner_repo="$ARTIFACT_OWNER"
  # Live-work rule first (see oc_protected_reason): nothing is deleted in a
  # tree a session uses, a locked worktree or a tree the notes name. With no
  # owning repo/worktree, the artifact's parent directory is the tree.
  if [ -n "$owner_repo" ]; then unit_protection "$owner_repo"; else unit_protection "$(dirname "$path")"; fi
  _prot="$UNIT_PROT"
  case "$reason" in
    trash)
      # Discard piles go regardless of staleness -- but not in a protected tree.
      if [ -n "$_prot" ]; then
        PROTECTED=$((PROTECTED + 1))
      else
        del "$path"; TRASHED=$((TRASHED + 1))
      fi
      ;;
    cache)
      if [ -n "$_prot" ]; then
        mark_dir "$path"; PROTECTED=$((PROTECTED + 1))  # protected tree: mark, never delete
      elif [ -n "$owner_repo" ]; then
        if ! idle_cache_get "$owner_repo"; then
          if repo_is_idle "$owner_repo"; then idle_cache_set "$owner_repo" idle; else idle_cache_set "$owner_repo" active; fi
          idle_cache_get "$owner_repo"
        fi
        if [ "$IDLE_CACHE_VALUE" = "idle" ]; then
          # Idle tree, but a process may still hold this artifact (a dev
          # server's .venv touches nothing for days): keep it then, and when
          # lsof cannot answer.
          dir_has_open_handles "$path"; _art_rc=$?
          if [ "$_art_rc" -eq 1 ]; then
            del_and_stub "$path"; PRUNED=$((PRUNED + 1))
          else
            mark_dir "$path"
          fi
        elif artifact_is_prunable "$path"; then
          # Repo is dirty or recently touched, but THIS artifact (not source)
          # is independently stale and nothing has it open: uncommitted work
          # in the repo is not a reason to keep its .venv/node_modules too.
          del_and_stub "$path"; PRUNED=$((PRUNED + 1))
        else
          mark_dir "$path"       # active repo, artifact itself not safely prunable: mark but never delete
        fi
      else
        # No owning repo/worktree: a plain directory tree. There is no git
        # state to consult, so mtime is the only evidence available.
        # Judged against its own parent, using the same staleness window.
        parent="$(dirname "$path")"
        if ! idle_cache_get "$parent"; then
          if parent_is_idle "$parent"; then
            idle_cache_set "$parent" idle
          else idle_cache_set "$parent" active; fi
          idle_cache_get "$parent"
        fi
        _art_rc=0
        [ "$IDLE_CACHE_VALUE" = "idle" ] && { dir_has_open_handles "$path"; _art_rc=$?; }
        if [ "$IDLE_CACHE_VALUE" = "idle" ] && [ "$_art_rc" -eq 1 ]; then
          del_and_stub "$path"; PRUNED=$((PRUNED + 1)); NONGIT=$((NONGIT + 1))
        else
          mark_dir "$path"
        fi
      fi
      ;;
    risky)
      # Only removable when git proves the whole dir is ignored. Tracked dirs
      # are not even marked: an untracked marker inside a committed vendor/
      # would show up in every `git status`.
      if [ "$status" = "tracked" ] || [ "$status" = "staged" ]; then
        SKIPPED_TRACKED=$((SKIPPED_TRACKED + 1))
      elif [ -n "$_prot" ]; then
        mark_dir "$path"; PROTECTED=$((PROTECTED + 1))  # protected tree: its build output stays
      elif [ "$status" = "ignored" ]; then
        del_and_stub "$path"; PRUNED=$((PRUNED + 1))
      else
        mark_dir "$path"
      fi
      ;;
  esac
done < "$DISCOVERY_FILE"

# Mark every discovered object store too.
while IFS=$'\t' read -r kind path; do
  case "$kind" in repo|worktree) mark_dir "$path/.git" ;; esac
done < <(awk -F'\t' '$1=="repo"||$1=="worktree"{i=index($0,"\t"); print $1"\t"substr($0,i+1)}' "$DISCOVERY_FILE")

echo "   $TRASHED .trash removed, $PRUNED artifact dirs pruned ($NONGIT outside any repo), $PROTECTED kept in protected trees, $MARKED marked, $SKIPPED_TRACKED tracked skipped"

# Ad hoc postgres data dirs INSIDE a discovered repo or worktree (by
# PG_VERSION marker, same signal as the top-level scratch sweep above). Not
# name-based like CACHE_NAMES -- there is no one conventional name (seen:
# heron-once-pg, pgnative/data, pgdata), only the marker file every initdb
# cluster writes -- so this is its own pass over $OWNERS_FILE rather than
# something git-discover-repos's name list can express. Gated the same way
# the main artifact loop now is: the repo being dirty is not a reason to keep
# a postgres cluster nobody has touched in PG_SCRATCH_STALE_HOURS and nothing
# has open. The search is NOT depth-bounded (#375): a cluster nested deeper
# than the old maxdepth 4 inside a worktree (e.g. services/api/.data/pgdata)
# was silently missed. Cost is bounded by pruning instead: .git and
# node_modules -- the two trees that dominate a worktree walk -- are never
# descended into. .worktrees is pruned too (#411): every linked worktree is
# its own line in $OWNERS_FILE, so descending into it from the repo root
# only walked (and idle-checked) the same tree a second time; the sibling
# artifact passes above prune it for the same reason. The -d guard covers
# a marker whose cluster was already removed as part of an enclosing
# cluster earlier in this same pass.
_repo_pg_removed=0
sweep_repo_postgres_dirs() {
  local _owner _marker _pgdir _handles_rc
  while IFS= read -r _owner; do
    [ -d "$_owner" ] || continue
    unit_protection "$_owner"
    [ -z "$UNIT_PROT" ] || continue   # live-work rule: a protected tree keeps its clusters
    while IFS= read -r _marker; do
      _pgdir="$(dirname "$_marker")"
      [ -d "$_pgdir" ] || continue
      fresh_probe repo-postgres "$_pgdir" "$_pgdir" -type f -not -name "$SPOTLIGHT_MARKER" -mmin "-$((PG_SCRATCH_STALE_HOURS * 60))" -print -quit || continue  # freshness unverifiable (#2286): keep
      if [ -z "$FRESH_PROBE_RESULT" ]; then
        dir_has_open_handles "$_pgdir"; _handles_rc=$?
        # The innermost tree holding the cluster may be a protected nested
        # repo inside this unprotected one.
        artifact_owner "$_pgdir"; unit_protection "${ARTIFACT_OWNER:-$_owner}"
        if [ "$_handles_rc" -eq 2 ]; then
          echo "  keeping (cannot verify open handles; lsof unavailable): ${_pgdir/#$CALLER_USER_HOME/\~}"
        elif [ -n "$UNIT_PROT" ]; then
          echo "  keeping ($UNIT_PROT): ${_pgdir/#$CALLER_USER_HOME/\~}"   # live-work guard
        elif [ "$_handles_rc" -eq 1 ]; then
          if [ "$DRY_RUN" = "1" ]; then echo "  would remove (postgres data dir in repo, idle >${PG_SCRATCH_STALE_HOURS}h): ${_pgdir/#$CALLER_USER_HOME/\~}"
          else echo "  removing (postgres data dir in repo, idle >${PG_SCRATCH_STALE_HOURS}h): ${_pgdir/#$CALLER_USER_HOME/\~}"; del "$_pgdir"; fi
          _repo_pg_removed=$((_repo_pg_removed + 1))
        fi
      fi
    done < <(find "$_owner" \( -type d \( -name .git -o -name node_modules -o -name .worktrees \) -prune \) -o -name PG_VERSION -type f -print 2>/dev/null)
  done < "$OWNERS_FILE"
}
sweep_repo_postgres_dirs
[ "$_repo_pg_removed" -gt 0 ] && info "postgres data dirs inside repos/worktrees: removed $_repo_pg_removed"

# --- Artifact dirs directly in ~, outside any repo --------------------------
# ~/.cache is deliberately skipped: it is the shared XDG cache (uv, nix, gh,
# huggingface, opencode) with its own policy above, not a build artifact.
sweep_home_artifact_dirs() {
  local _n _d _skip _s
  HOME_ARTIFACT_SKIP=(.cache)
  for _n in "${CACHE_NAMES[@]}"; do
    _d="$CALLER_USER_HOME/$_n"
    [ -d "$_d" ] || continue
    _skip=0
    for _s in "${HOME_ARTIFACT_SKIP[@]}"; do [ "$_n" = "$_s" ] && _skip=1; done
    [ "$_skip" = "1" ] && { info "~/$_n skipped by policy"; continue; }
    if ! fresh_probe home-artifact "$_d" "$_d" -type f -mtime "-${HOME_ARTIFACT_STALE_DAYS}" -print -quit; then
      continue  # freshness unverifiable (#2286): keep, do not even mark
    elif [ -z "$FRESH_PROBE_RESULT" ]; then
      del_and_stub "$_d"
    else
      mark_dir "$_d"
    fi
  done
}
if [ -z "$TARGET_PATH" ]; then
  echo "🏠 artifact dirs directly in ~"
  sweep_home_artifact_dirs
fi

# --- opencode scratch dirs: tmp/opencode entries & worktree/ ---------------
# ~/.local/share/opencode/tmp/opencode is a flat scratch space every session
# writes loose files and directories into (probe scripts, screenshots, ad hoc
# `initdb` postgres clusters, source checkouts...) with nothing to prune it.
# ~/.local/share/opencode/worktree holds one directory per git worktree a
# session created; sessions end without removing them. Measured here: 231
# worktree dirs (59 GB) and 678 tmp/opencode entries (45 GB), almost none
# touched by any automated cleanup before this.
#
# Both are gated the same way repo_is_idle gates artifact dirs: a dirty
# working tree or commits not yet pushed upstream mean "someone is mid-task"
# and must block deletion regardless of age. Only entries that are git repos
# get that check -- most tmp/opencode entries are plain scratch files with no
# .git, where mtime is the only signal available. Age is checked last, and
# deliberately on its own env vars: these are session work products a user
# might still want to reference, not pure build cache, so the default window
# is wider than ARTIFACT_STALE_DAYS.
OPENCODE_TMP_STALE_DAYS="${OPENCODE_TMP_STALE_DAYS:-7}"
OPENCODE_WORKTREE_STALE_DAYS="${OPENCODE_WORKTREE_STALE_DAYS:-7}"

opencode_entry_is_idle() {
  local path="$1" days="$2" unpushed
  if [ -e "$path/.git" ]; then
    git_tree_is_clean "$path" || return 1
    # Commits reachable from HEAD that no remote has, with or without an
    # upstream. The old `@{u}..HEAD` form skipped the check whenever the
    # branch had no upstream -- every agent branch before its first push,
    # and every detached HEAD -- and read a failed as_user call as "no
    # upstream" too. (Plain assignment, not local: local would mask the
    # substitution's exit status.)
    unpushed="$(as_user git -C "$path" rev-list -n 1 HEAD --not --remotes 2>/dev/null)"
    if [ $? -ne 0 ]; then
      echo "  warning: git rev-list HEAD --not --remotes failed for $path; treating entry as not idle (fail closed)" >&2
      return 1
    fi
    [ -z "$unpushed" ] || return 1
  fi
  if [ -d "$path" ]; then
    fresh_probe opencode-idle "$path" "$path" -mindepth 1 \( "${CACHE_EXPR[@]}" -o "${RISK_EXPR[@]}" -o -name .git \) -prune -o \
        -type f -mtime "-${days}" -print -quit || return 1
  else
    fresh_probe opencode-idle "$path" "$path" -maxdepth 0 -mtime "-${days}" -print -quit || return 1
  fi
  [ -z "$FRESH_PROBE_RESULT" ]
}

# A caller-new worktree or tmp entry is never at risk: `git worktree add` /
# `git checkout` stamp every file they write with the CURRENT time (noted
# above repo_is_idle), so a tree materialised minutes ago has nothing older
# than the staleness window and opencode_entry_is_idle's mtime probe finds
# that immediately and blocks it -- regardless of how clean or "even with
# main" it is. Age is necessary as well as git-clean for exactly this reason.
#
# Every deletion is logged by path (not just counted) so a run is auditable
# after the fact: `grep '^  removing:' <clean output>`.
clean_opencode_scratch_dir() {
  local base="$1" days="$2" label="$3" n=0 freed_kb=0 entry k
  [ -d "$base" ] || return 0
  for entry in "$base"/*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    if opencode_entry_is_idle "$entry" "$days"; then
      # A plain directory holding worktrees (OpenChamber's <project id>/
      # layout) would otherwise be judged by mtime alone, skipping every
      # git check for the trees inside it. Keep it; judge its trees with
      # --path or by hand.
      if [ -d "$entry" ] && [ ! -e "$entry/.git" ] \
        && [ -n "$(find "$entry" -mindepth 2 -maxdepth 3 -name .git -print -quit 2>/dev/null)" ]; then
        echo "  keeping (holds git worktrees): ${entry/#$CALLER_USER_HOME/\~}"
        continue
      fi
      if _prot="$(oc_protected_reason "$entry")"; then
        echo "  keeping ($_prot): ${entry/#$CALLER_USER_HOME/\~}"
        continue
      fi
      k="$(du -sk "$entry" 2>/dev/null | cut -f1)"
      if [ "$DRY_RUN" = "1" ]; then echo "  would remove: ${entry/#$CALLER_USER_HOME/\~} ($(( ${k:-0} / 1024 )) MB)"
      else echo "  removing: ${entry/#$CALLER_USER_HOME/\~} ($(( ${k:-0} / 1024 )) MB)"; del "$entry"; fi
      n=$((n + 1)); freed_kb=$((freed_kb + ${k:-0}))
    fi
  done
  info "$label: removed $n entries older than ${days}d ($((freed_kb / 1024)) MB)"
}

# Stray one-off dirs sessions sometimes drop directly in opencode/ itself
# (ad hoc postgres clusters, recovery dumps...) rather than under tmp/ --
# same idle gate, scoped away from the app's own structural files/dirs so a
# future opencode release adding a new top-level file is never swept blind.
OPENCODE_ROOT_STALE_DAYS="${OPENCODE_ROOT_STALE_DAYS:-7}"
OPENCODE_ROOT_PROTECTED=(
  .DS_Store "$SPOTLIGHT_MARKER" .opencode
  account.json auth.json backups
  opencode.db opencode.db-shm opencode.db-wal
  opencode-v2.db opencode-v2.db-shm opencode-v2.db-wal
  opencode-next.db opencode-next.db-shm opencode-next.db-wal
  log repos shell snapshot storage tmp tool-output worktree
)
clean_opencode_root_scratch() {
  local base="$1" days="$2" n=0 freed_kb=0 entry name p skip k
  [ -d "$base" ] || return 0
  for entry in "$base"/*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name="$(basename "$entry")"
    skip=0
    for p in "${OPENCODE_ROOT_PROTECTED[@]}"; do [ "$name" = "$p" ] && skip=1 && break; done
    [ "$skip" = "1" ] && continue
    if opencode_entry_is_idle "$entry" "$days"; then
      if _prot="$(oc_protected_reason "$entry")"; then
        echo "  keeping ($_prot): ${entry/#$CALLER_USER_HOME/\~}"
        continue
      fi
      k="$(du -sk "$entry" 2>/dev/null | cut -f1)"
      if [ "$DRY_RUN" = "1" ]; then echo "  would remove: ${entry/#$CALLER_USER_HOME/\~} ($(( ${k:-0} / 1024 )) MB)"
      else echo "  removing: ${entry/#$CALLER_USER_HOME/\~} ($(( ${k:-0} / 1024 )) MB)"; del "$entry"; fi
      n=$((n + 1)); freed_kb=$((freed_kb + ${k:-0}))
    fi
  done
  info "opencode/ root: removed $n stray entries older than ${days}d ($((freed_kb / 1024)) MB)"
}

# (A "tidy" pass used to run here: it moved every loose file in
# tmp/opencode -- with no age gate -- and every idle directory into
# _loose/<year>/<month>/, deleting their large children first. Moving frees
# nothing, and it broke the paths sessions were writing and the operators'
# notes cite. Removed 2026-12-08; the sweep above is the only deletion.)

if [ -z "$TARGET_PATH" ]; then
  echo "🗂  opencode scratch dirs (tmp/opencode >${OPENCODE_TMP_STALE_DAYS}d, worktree >${OPENCODE_WORKTREE_STALE_DAYS}d)"
  OC_SHARE="$CALLER_USER_HOME/.local/share/opencode"
  clean_opencode_scratch_dir "$OC_SHARE/tmp/opencode" "$OPENCODE_TMP_STALE_DAYS" "tmp/opencode"
  clean_opencode_scratch_dir "$OC_SHARE/worktree" "$OPENCODE_WORKTREE_STALE_DAYS" "worktree"

  # Second junk drawer: some sandboxed contexts default opencode's scratch
  # root to $TMPDIR instead of ~/.local/share/opencode, so the SAME pattern --
  # loose probe scripts, patches, dumped JSON, and live git worktrees -- piles
  # up again at /private/var/folders/*/*/T/opencode. It gets the same guarded
  # sweep: clean_opencode_scratch_dir's idle check (clean tree, nothing
  # unpushed, past the age window) plus the live-work guard decide.
  for _vf_oc in "$VAR_FOLDERS_ROOT"/*/*/T/opencode; do
    # opencode-tmp-guard makes this a symlink to tmp/opencode above; [ -d ]
    # follows it, so the same tree was swept a second time.
    [ -L "$_vf_oc" ] && continue
    [ -d "$_vf_oc" ] || continue
    clean_opencode_scratch_dir "$_vf_oc" "$OPENCODE_TMP_STALE_DAYS" "/private/var/folders T/opencode"
  done

  if [ "${CLEAN_OPENCODE_ROOT:-0}" = "1" ]; then
    echo "🗂  opencode/ root scratch (--opencode-root-scratch, >${OPENCODE_ROOT_STALE_DAYS}d)"
    clean_opencode_root_scratch "$OC_SHARE" "$OPENCODE_ROOT_STALE_DAYS"
  else
    info "opencode/ root scratch skipped (pass --opencode-root-scratch to sweep it, --dry-run first recommended)"
  fi
fi


# Recovery only: caller-repository maintenance runs as CALLER_USER, so this
# should be redundant. Limit any repair to Git metadata, never source trees.
git_metadata_needs_repair() {
  [ -n "$(find "$1" ! -user "$CALLER_USER" -print -quit 2>/dev/null)" ]
}

repair_git_ownership() {
  local kind path git_dir pointer caller_uid repaired=0
  caller_uid="$(id -u "$CALLER_USER")"
  # Scoped cross-user override (dezren39/darwin-nix#2012): the old star
  # wildcard trusted every path on the machine. The trusted-roots twin
  # (lib/git-trusted-roots.sh, mirroring gitSettings.nix) covers exactly
  # the development roots; anything outside them warns and is skipped,
  # never repaired. (Nothing here runs git any more; GIT_TRUSTED_C_ARGS is
  # still reset and filled by git_trusted_c_args below, as before.)
  # shellcheck disable=SC2034
  GIT_TRUSTED_C_ARGS=()
  if [ -f "$SELF_DIR/lib/git-trusted-roots.sh" ]; then
    # shellcheck source=lib/git-trusted-roots.sh
    . "$SELF_DIR/lib/git-trusted-roots.sh"
    git_trusted_c_args
  else
    warn "trusted-root policy unavailable; skipping Git ownership repair"
    return 0
  fi
  while IFS=$'\t' read -r kind path; do
    pointer=""
    [ -d "$path" ] || continue
    if ! git_trusted_path "$path"; then
      warn "outside trusted roots; skipping Git ownership repair: $path"
      continue
    fi
    if [ -f "$path/HEAD" ] && [ -d "$path/objects" ] && [ -d "$path/refs" ]; then
      git_dir="$path"
    elif [ -f "$path/.git" ]; then
      pointer="$path/.git"
      # Read the pointer, do not run git: as root git would touch the
      # caller's repo, and as the caller it cannot read a root-owned 0600
      # pointer -- the very case this repair exists for.
      git_dir="$(tr -d '\r' <"$path/.git" 2>/dev/null | sed -n 's/^gitdir: //p' | head -1)"
      case "$git_dir" in ''|/*) ;; *) git_dir="$path/$git_dir" ;; esac
      [ -n "$git_dir" ] && git_dir="$(cd -P "$git_dir" 2>/dev/null && pwd -P)"
      [ -n "$git_dir" ] || { warn "could not resolve gitdir for $path"; continue; }
    elif [ -d "$path/.git" ]; then
      git_dir="$path/.git"
    else
      continue
    fi
    [ -d "$git_dir" ] || continue
    if ! git_trusted_path "$git_dir"; then
      warn "Git metadata outside trusted roots; skipping ownership repair: $git_dir"
      continue
    fi
    if { [ -n "${pointer:-}" ] && [ "$(stat -f '%u' "$pointer" 2>/dev/null)" != "$caller_uid" ]; } || git_metadata_needs_repair "$git_dir"; then
      if [ "$DRY_RUN" = "1" ]; then
        echo "  would repair Git ownership: ${git_dir/#$CALLER_USER_HOME/\~}"
      else
        [ -z "${pointer:-}" ] || chown -h "$CALLER_USER" "$pointer" 2>/dev/null || warn "could not repair $pointer"
        chown -R -h -P "$CALLER_USER" "$git_dir" 2>/dev/null || warn "could not repair $git_dir"
      fi
      repaired=$((repaired + 1))
    fi
    pointer=""
  done < <(awk -F'\t' '$1=="repo"||$1=="worktree"{i=index($0,"\t"); print $1"\t"substr($0,i+1)}' "$DISCOVERY_FILE")
  [ "$repaired" -gt 0 ] && echo "   $repaired Git metadata directories ownership repaired"
}

# Match the scope of the CHECK to the scope of the ACTION.
#
# Artifact deletion above is per-directory, so it is judged per repo/worktree:
# pruning one worktree's .venv cannot affect any other tree.
#
# `--deep` is different. It runs `gc --prune=now` against the object store,
# which a repo SHARES with every one of its linked worktrees -- 54 live ones on
# operations-portal here. Normal gc leaves a 2-week grace period on unreachable
# objects precisely so a concurrent writer cannot have an object pruned out from
# under it; `--prune=now` removes that grace entirely. So a deep pass is only
# safe when the repo AND every live worktree hanging off it are quiescent.
#
# When one is active the repo is DOWNGRADED to --safe, not skipped and not
# --quick: --safe still does the full repack, and only gives up the `--prune=now`
# grace-window removal, which is the single part of --deep that is unsafe next to
# a live worktree. --quick rewrites no packs at all, so the 24 repos downgraded
# on the last run reclaimed nothing; --safe reclaims almost all of it.
repo_tree_group_is_idle() {
  local repo="$1" wt wt_list
  repo_is_idle "$repo" || return 1
  # A repo, or a worktree of it, that the live-work guard protects (a
  # session uses it, it is locked or the notes name it) never gets the
  # grace-free `gc --prune=now`: downgrade, exactly as for an active one.
  unit_protection "$repo"; [ -z "$UNIT_PROT" ] || return 1
  # Fail closed on a failed worktree list (#2250): the process-
  # substitution feed used to drop git's exit status, so a failed
  # list read as "no worktrees" and the group read as idle even when
  # a registered worktree held unprotected work. (Plain assignment,
  # not local: local would mask the substitution's exit status.)
  wt_list="$(as_user git -C "$repo" worktree list --porcelain 2>/dev/null)"
  if [ $? -ne 0 ]; then
    echo "  warning: git worktree list failed for $repo; treating group as not idle (fail closed)" >&2
    return 1
  fi
  while IFS= read -r wt; do
    [ -d "$wt" ] || continue          # registered but swept: nothing to check
    [ "$wt" = "$repo" ] && continue
    repo_is_idle "$wt" || return 1
    unit_protection "$wt"; [ -z "$UNIT_PROT" ] || return 1
  done < <(printf '%s\n' "$wt_list" |
             awk '/^worktree /{p=substr($0,10)} /^prunable/{p=""} /^$/{if(p!="")print p; p=""} END{if(p!="")print p}')
  return 0
}

# --- git maintenance, last: it is the slowest step --------------------------
if [ "$DO_MAINTENANCE" = "1" ] && [ "$n_repos" -gt 0 ]; then
  repair_git_ownership
  echo "🔧 git maintenance ($MAINT_DEPTH) across $n_repos repos"
  MAINT_EXTRA=()
  [ "$EXPIRE_REFLOG" = "1" ] && MAINT_EXTRA+=(--expire-reflog)
  DOWNGRADED=0
  while IFS= read -r repo; do
    [ -d "$repo" ] || continue
    # Stale worktree ADMIN entries (the worktree's own directory is gone, but
    # its registration under .git/worktrees/ survives) are invisible to
    # everything above -- they are not a repo, not a worktree with a living
    # directory, just dead metadata that accumulates forever otherwise.
    # Surfaced here as "could not resolve gitdir" warnings from
    # repair_git_ownership before this fix. Safe by git's own default: it
    # only removes an entry whose working directory is confirmably gone.
    if [ "$DRY_RUN" = "1" ]; then
      _wtp_out="$(as_user git -C "$repo" worktree prune -n -v 2>&1)"
      [ -n "$_wtp_out" ] && echo "  would prune worktree admin entries in ${repo/#$CALLER_USER_HOME/\~}:"$'\n'"$_wtp_out"
    else
      _wtp_out="$(as_user git -C "$repo" worktree prune -v 2>&1)"
      [ -n "$_wtp_out" ] && info "${repo/#$CALLER_USER_HOME/\~}: $_wtp_out"
    fi
    depth="$MAINT_DEPTH"
    if [ "$depth" = "--deep" ] && ! repo_tree_group_is_idle "$repo"; then
      depth="--safe"; DOWNGRADED=$((DOWNGRADED + 1))
      info "${repo/#$CALLER_USER_HOME/\~}: active repo or worktree -- --deep downgraded to --safe"
    fi
    run as_user "$SELF_DIR/git-maintain-repos" --path "$repo" --no-recursive --no-system \
      "$depth" "${MAINT_EXTRA[@]+"${MAINT_EXTRA[@]}"}" || warn "maintenance failed for $repo"
  done < "$REPOS_ONLY_FILE"
  [ "$DOWNGRADED" -gt 0 ] && echo "   $DOWNGRADED repos downgraded to --safe (shared object store in use)"
fi

# --- root's own repositories ------------------------------------------------
# Root cannot have the git scheduler installed (launchd *agents* need a GUI
# session), so this is repo cleanup and config only.
if [ -z "$TARGET_PATH" ] && [ -d "$ROOT_HOME" ] && [ "$ROOT_HOME" != "$CALLER_USER_HOME" ]; then
  echo "🔧 root-owned repositories"
  root_repos=$("$SELF_DIR/git-discover-repos" --auto --repos-only --user root 2>/dev/null | cut -f2-)
  if [ -n "$root_repos" ]; then
    while IFS= read -r repo; do
      [ -d "$repo" ] || continue
      run "$SELF_DIR/git-maintain-repos" --path "$repo" --no-recursive --no-system "$MAINT_DEPTH" \
        || warn "root maintenance failed for $repo"
    done <<< "$root_repos"
  else
    info "no repositories under root's home"
  fi
fi

fi  # DO_REPOS

# ---------------------------------------------------------------------------
# Every name the live-work guard asked about should have been settled by a
# batched search; a nonzero count means names were kept unsearched.
[ -n "$OC_ONE_BY_ONE_LOG" ] && info "notes check: $(LC_ALL=C sort -u "$OC_ONE_BY_ONE_LOG" 2>/dev/null | awk 'END { print NR }') names kept without a batched search"
DISK_FREE_END="$(get_free_bytes)"
echo ""
echo "📏 Free disk before clean: $(human_size "${DISK_FREE_START:-0}")"
echo "📏 Free disk after clean:  $(human_size "$DISK_FREE_END")"
RECLAIMED=$(( DISK_FREE_END - ${DISK_FREE_START:-0} ))
if [ "$DRY_RUN" = "1" ]; then echo "ℹ️  dry run: nothing was deleted, so any change above is other activity on the disk"
elif (( RECLAIMED > 0 )); then echo "✅ Reclaimed: $(human_size "$RECLAIMED")"
else echo "⚠️  No net disk reclaimed ($(human_size $(( -RECLAIMED ))) more used)"; fi

# --- Unknown-scratch catch-all report, always last -------------------------
# print_unknown_scratch_report() is defined earlier (scope-independent,
# alongside sweep_unknown_large_scratch) so --only-unknown-scratch's
# short-circuit can print the identical report without duplicating it.
# Printed regardless of --prune-unknown-scratch: without it these are the
# candidates nobody has acted on yet; with it, this is the record of what
# just got deleted (size/dates captured before the delete, since the path is
# gone by the time this prints).
print_unknown_scratch_report

# A failed --tmpdir sweep fails the run (#1270): its status is recorded at
# the call site above and lands here, after every other sweep and the final
# report, so a partially failed sweep no longer ends at exit 0.
if outcome_has_failures; then
  warn "/private/var/folders sweep failed -- clean.sh exiting non-zero"
fi


# A failed brew cask enumeration fails the run (#1918): the drift checks
# recorded it in BREW_DRIFT_FAILURES at the call site above, so a broken
# brew no longer ends at exit 0 looking exactly like "no drift".
if [ "$BREW_DRIFT_FAILURES" -gt 0 ]; then
  warn "brew cask drift checks: $BREW_DRIFT_FAILURES enumeration failure(s) -- clean.sh exiting non-zero"
  exit 1
fi

# A failed App Store enumeration fails the run (#2018), same convention.
if [ "$MAS_DRIFT_FAILURES" -gt 0 ]; then
  warn "App Store drift check: $MAS_DRIFT_FAILURES enumeration failure(s) -- clean.sh exiting non-zero"
  exit 1
fi

# A failed eval-cache freshness probe fails the run (#2167), same
# convention: the sweep kept the unverifiable cache and recorded the
# failure in EVAL_CACHE_FAILURES at the probe site above.
if [ "$EVAL_CACHE_FAILURES" -gt 0 ]; then
  warn "Tier 3 eval-cache sweep: $EVAL_CACHE_FAILURES freshness probe failure(s) -- clean.sh exiting non-zero"
  exit 1
fi

# A failed freshness probe fails the run (#2253, #2286), same
# convention: fresh_probe kept the unverifiable entries (read them as
# active) and recorded the failures in IDLE_PROBE_FAILURES at the probe
# sites above.
if [ "$IDLE_PROBE_FAILURES" -gt 0 ]; then
  warn "freshness probes: $IDLE_PROBE_FAILURES freshness probe failure(s) -- clean.sh exiting non-zero"
  exit 1
fi
outcome_finish
