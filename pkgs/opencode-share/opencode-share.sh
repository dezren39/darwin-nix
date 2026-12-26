#!/usr/bin/env bash
# opencode-share: Share .opencode across projects via bindfs, with per-project plans/
set -euo pipefail

PROG="opencode-share"
VERSION="1.0.0"

# Defaults
SOURCE="${OPENCODE_SHARE_SOURCE:-$HOME/.config/nix/.opencode}"
DRY_RUN=false
ACTION="mount" # mount | unmount | status
ACTION_SET=false # true once an action flag is given on the command line
SOURCE_SET=false # true once --source is given (SOURCE itself has a default)

# Colors (disabled if not a terminal, or when NO_COLOR is set --
# https://no-color.org; #1465)
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  BLUE='\033[0;34m'
  BOLD='\033[1m'
  NC='\033[0m'
else
  RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi

usage() {
  cat <<EOF
Usage: $PROG [OPTIONS] <dir> [dir...]

Share .opencode across git projects via bindfs mounts.
Each project gets the shared .opencode but keeps its own plans/ directory.

HOW IT WORKS:
  For each target directory, two bindfs mounts are created:

    1. SOURCE/.opencode  →  target/.opencode
       Shares all config, commands, instructions, plugins, themes, etc.

    2. target/plans/  →  target/.opencode/plans
       Shadows the shared plans/ with a project-local directory.

  This means target/.opencode/plans resolves to target/plans/ (the project's
  own plans), while everything else in .opencode is shared from the source.
  No absolute paths are baked into symlinks — bindfs mounts resolve correctly.

  If a target is already mounted from a DIFFERENT source than the one
  requested, the mount fails with an error naming both sources (exit
  non-zero) instead of silently keeping the old mount: unmount the
  target first, or re-run with --source naming the mounted source.

OPTIONS:
  --source DIR      Source .opencode directory
                    (default: \$OPENCODE_SHARE_SOURCE or ~/.config/nix/.opencode)
  --unmount, -u     Unmount and clean up (keeps plans/ safe)
  --status, -s      Show mount status for given directories
  --dry-run, -n     Show what would be done without doing it
                    (works even without macFUSE/bindfs installed)
  -h, --help        Show this help
  --version         Show version

UNMOUNT BEHAVIOR:
  Unmounting is safe and non-destructive:
    - Inner mount (plans/) is unmounted first, then outer (.opencode)
    - target/plans/ is NEVER deleted — your project plans are preserved
    - target/.opencode/ is removed only if empty after unmount
    - The source .opencode directory is never modified

REQUIREMENTS:
  macFUSE           macOS kernel extension providing FUSE support.
                    Installed as a homebrew cask. Requires a one-time reboot
                    and security approval after first install.
                    https://osxfuse.github.io/

  bindfs            FUSE filesystem that mirrors a directory at another location.
                    Installed via homebrew from the gromgit/fuse tap.
                    Depends on macFUSE being installed and loaded.
                    https://bindfs.org/

  Both are managed by nix-darwin in this repository.

FIRST-TIME SETUP:
  1. just switch                  # installs macfuse cask + bindfs brew
  2. Reboot your Mac              # required for macFUSE kernel extension
  3. System Settings              # Privacy & Security → Allow macFUSE
  4. just share ~/my-project      # start sharing

  After the one-time reboot, no further restarts are needed.

EXAMPLES:
  $PROG ~/operations-portal
  $PROG ~/operations-portal ~/other-project
  $PROG --unmount ~/operations-portal
  $PROG --dry-run ~/operations-portal ~/other-project
  $PROG --status ~/operations-portal
  $PROG --source /path/to/.opencode ~/project

JUST RECIPES (from the nix config repo):
  just share ~/project            # mount shared .opencode
  just unshare ~/project          # unmount (keeps plans/ safe)
  just share-status ~/project     # show what's mounted
  just share-dry ~/project        # preview without doing anything

NIX:
  nix run .#opencode-share -- ~/project           # run directly via flake app
  nix run .#opencode-share -- --help              # this help
  nix build .#packages.\$(nix eval --expr builtins.currentSystem --raw).opencode-share

ENVIRONMENT:
  OPENCODE_SHARE_SOURCE   Override default source .opencode directory
                          (default: ~/.config/nix/.opencode)
EOF
}

log()  { echo -e "${GREEN}[ok]${NC} $*"; }
warn() { echo -e "${YELLOW}[!!]${NC} $*"; }
err()  { echo -e "${RED}[er]${NC} $*" >&2; }
info() { echo -e "${BLUE}[..]${NC} $*"; }
dry()  { echo -e "${BLUE}[dry-run]${NC} $*"; }

run() {
  if $DRY_RUN; then
    dry "$*"
  else
    "$@"
  fi
}

is_mounted() {
  # NOTE (#1455): no grep -q here. Under pipefail, -q exits on the first
  # match; when the match is early and mount is still writing, mount dies
  # with SIGPIPE (141) and pipefail turns the pipeline into a failure, so
  # a present mount reads as not mounted. A full-read grep consumes the
  # whole stream, so mount always exits normally; mount output is small.
  mount | grep -F " on $1 (" >/dev/null 2>&1
}

mount_source() {
  # The source of the live mount at $1 (#2244). A mount line is
  # "<source> on <target> (<options>)"; the source is everything before
  # the fixed " on $1 (" delimiter, NOT the first whitespace field —
  # a source path containing spaces was truncated at its first space
  # and a valid same-source mount then read as a different source
  # (#2249). awk without exit reads the whole stream (the #1455
  # SIGPIPE reason a grep -q / head form would reintroduce) and only
  # the first matching line is printed.
  # The delimiter reaches awk through the environment, NOT -v: -v
  # values get awk escape processing, so a target path containing a
  # literal backslash followed by an escape letter (the two bytes
  # backslash + n in a directory name, not a newline) was rewritten
  # before matching, the delimiter never matched, and the source read
  # back empty -- the #2244 foreign-source guard, which only rejects a
  # non-empty source, then failed open (#2495). ENVIRON values reach
  # awk byte-for-byte.
  mount | OPENCODE_SHARE_DELIM=" on $1 (" awk '
    BEGIN { delim = ENVIRON["OPENCODE_SHARE_DELIM"] }
    !found && index($0, delim) { print substr($0, 1, index($0, delim) - 1); found = 1 }
  '
}

check_deps() {
  local missing=()

  if ! command -v bindfs &>/dev/null; then
    missing+=("bindfs — install via: brew install gromgit/fuse/bindfs-mac")
  fi

  # Check macFUSE is installed (kext or system extension)
  local macfuse_found=false
  [[ -d "/Library/Filesystems/macfuse.fs" ]] && macfuse_found=true
  [[ -f "/usr/local/lib/libfuse.dylib" ]] && macfuse_found=true
  [[ -f "/opt/homebrew/lib/libfuse.dylib" ]] && macfuse_found=true
  # Test-only seam for environments that cannot create one of the real
  # absolute-path markers. With the variable unset, production checks above
  # remain unchanged.
  local test_marker="${OPENCODE_SHARE_TEST_MACFUSE_MARKER:-}"
  [[ -n "$test_marker" && -e "$test_marker" ]] && macfuse_found=true
  if ! $macfuse_found; then
    missing+=("macFUSE — install via: brew install --cask macfuse (reboot required)")
  fi

  if [[ ${#missing[@]} -gt 0 ]]; then
    err "Missing dependencies:"
    for dep in "${missing[@]}"; do
      err "  - $dep"
    done
    err ""
    err "If using nix-darwin, run: just switch"
    exit 1
  fi
}

do_mount() {
  local target="$1"
  local target_opencode="$target/.opencode"
  local target_plans="$target/plans"

  echo ""
  info "${BOLD}Mounting:${NC} $target"

  # Validate source
  if [[ ! -d "$SOURCE" ]]; then
    err "Source .opencode not found: $SOURCE"
    return 1
  fi

  # Validate target
  if [[ ! -d "$target" ]]; then
    err "Target directory not found: $target"
    return 1
  fi

  # If .opencode is a symlink, unlink it first
  if [[ -L "$target_opencode" ]]; then
    warn "Unlinking existing symlink: $target_opencode"
    run unlink "$target_opencode"
  fi

  # NOTE (#2244): a live base mount serving a DIFFERENT source than the
  # requested $SOURCE must not be silently kept. Both paths below used
  # to proceed on any base mount: the fully-mounted path logged
  # "Already fully mounted" and returned 0, and the partially-mounted
  # path overlaid plans on the foreign mount and created $SOURCE/plans
  # based on probes through the foreign source's tree -- the run
  # reported success for a source the filesystem was not serving.
  # Documented behavior: error naming both sources, return non-zero so
  # the target counts in the dispatch summary; the operator unmounts
  # and remounts, or re-runs with the mounted source.
  if is_mounted "$target_opencode"; then
    local live_source
    live_source="$(mount_source "$target_opencode")"
    if [[ -n "$live_source" && "$live_source" != "$SOURCE" ]]; then
      err "Base mount at $target_opencode serves a different source: mounted source is $live_source, requested source is $SOURCE (unmount it first with: $PROG --unmount $target, or re-run with --source $live_source)"
      return 1
    fi
  fi

  # NOTE (#2730): the plans overlay gets the same foreign-source guard
  # as the base mount (#2244). An overlay already mounted from some
  # other directory (stale overlay, manual bindfs) used to be kept
  # silently: "Already fully mounted" / exit 0 while plans resolved
  # to the foreign directory, not $target_plans. Error naming both,
  # before any overlay or source mutation. An empty/unparseable live
  # source stays fail-open, mirroring the base guard.
  if is_mounted "$target_opencode/plans"; then
    local live_plans_source
    live_plans_source="$(mount_source "$target_opencode/plans")"
    if [[ -n "$live_plans_source" && "$live_plans_source" != "$target_plans" ]]; then
      err "Plans overlay at $target_opencode/plans serves a different directory: mounted source is $live_plans_source, expected project plans at $target_plans (unmount it first with: $PROG --unmount $target)"
      return 1
    fi
  fi

  # If already fully mounted, skip
  if is_mounted "$target_opencode" && is_mounted "$target_opencode/plans"; then
    log "Already fully mounted: $target_opencode (skipping)"
    return 0
  fi

  # Mount the base .opencode if not already mounted
  if ! is_mounted "$target_opencode"; then
    # Create mount point
    if [[ ! -d "$target_opencode" ]]; then
      info "Creating mount point: $target_opencode"
      run mkdir -p "$target_opencode"
    fi

    # Mount shared .opencode via bindfs
    info "bindfs $SOURCE $target_opencode"
    run bindfs "$SOURCE" "$target_opencode"

    if ! $DRY_RUN && ! is_mounted "$target_opencode"; then
      err "Failed to mount $target_opencode"
      return 1
    fi
  else
    info "Base mount already exists, checking plans..."
  fi

  # Ensure plans/ exists in source (needed as mount point inside bindfs)
  # NOTE (#2296): this mkdir used to be the only unchecked setup step in
  # do_mount. On a read-only source it failed silently and the run went
  # on to blame the plans overlay (or even report success); name the
  # source plans dir and return non-zero, per the #1323 rule.
  if ! $DRY_RUN && [[ ! -d "$target_opencode/plans" ]]; then
    info "Creating plans/ in source .opencode"
    mkdir -p "$SOURCE/plans" || { err "Cannot create plans/ in source .opencode: $SOURCE/plans"; return 1; }
  fi

  # Create project-local plans directory
  if [[ ! -d "$target_plans" ]]; then
    info "Creating project-local plans: $target_plans"
    run mkdir -p "$target_plans"
  fi

  # Shadow .opencode/plans with project-local plans via bindfs
  if ! is_mounted "$target_opencode/plans"; then
    info "bindfs $target_plans $target_opencode/plans"
    run bindfs "$target_plans" "$target_opencode/plans"

    if ! $DRY_RUN && ! is_mounted "$target_opencode/plans"; then
      err "Failed to mount plans overlay at $target_opencode/plans"
      return 1
    fi
  fi

  log "Shared .opencode mounted at $target_opencode"
  log "Project plans: $target_plans <-> $target_opencode/plans"
}

do_unmount() {
  local target="$1"
  local target_opencode="$target/.opencode"
  local target_plans="$target/plans"
  # NOTE (#1323): a failed umount used to be silently swallowed -- both
  # umount calls ran through `run` unchecked and the function ended with
  # a successful `log`, so the dispatch never counted an error and the
  # run reported "Unmounted" / exit 0 with both mounts still up.
  # Mirror do_mount: check each umount result AND re-check is_mounted
  # afterwards, name any failure on stderr, and return non-zero so the
  # target counts in the dispatch summary.
  local failed=0

  echo ""
  info "${BOLD}Unmounting:${NC} $target"

  # Unmount plans overlay first (inner mount must go before outer)
  if is_mounted "$target_opencode/plans"; then
    info "Unmounting plans overlay: $target_opencode/plans"
    if ! run umount "$target_opencode/plans"; then
      err "Failed to unmount plans overlay: $target_opencode/plans"
      failed=1
    elif ! $DRY_RUN && is_mounted "$target_opencode/plans"; then
      err "Failed to unmount plans overlay (still mounted): $target_opencode/plans"
      failed=1
    fi
  else
    info "Plans overlay not mounted (skipping)"
  fi

  # Unmount .opencode (outer mount)
  if is_mounted "$target_opencode"; then
    info "Unmounting .opencode: $target_opencode"
    if ! run umount "$target_opencode"; then
      err "Failed to unmount .opencode: $target_opencode"
      failed=1
    elif ! $DRY_RUN && is_mounted "$target_opencode"; then
      err "Failed to unmount .opencode (still mounted): $target_opencode"
      failed=1
    fi
  else
    info ".opencode not mounted (skipping)"
  fi

  # Clean up the mount point itself. A symlinked .opencode is unlinked,
  # never rmdir'd (#1759): rmdir refuses a symlink with ENOTDIR, [[ -d ]]
  # follows the link so a live symlink landed in the rmdir branch, and a
  # dangling symlink failed [[ -d ]] and was skipped with no message at
  # all -- both then reported "Unmounted" / exit 0 with the symlink still
  # in place. Mount mode removes the same state with unlink (do_mount).
  # Both removals are result-checked per the #1323 rule above: a failed
  # cleanup is named on stderr and counted, never reported as success.
  if [[ -L "$target_opencode" ]]; then
    info "Removing symlinked .opencode: $target_opencode"
    if ! run unlink "$target_opencode"; then
      err "Failed to remove symlinked .opencode: $target_opencode"
      failed=1
    fi
  elif [[ -d "$target_opencode" ]]; then
    # Empty mount point directory (only if empty and not still mounted --
    # rmdir must never run against a live mount point)
    if ! $DRY_RUN && is_mounted "$target_opencode"; then
      warn "Still mounted, leaving mount point: $target_opencode"
    elif [[ -z "$(ls -A "$target_opencode" 2>/dev/null)" ]]; then
      info "Removing empty mount point: $target_opencode"
      if ! run rmdir "$target_opencode"; then
        err "Failed to remove empty mount point: $target_opencode"
        failed=1
      fi
    else
      warn "Mount point not empty, leaving: $target_opencode"
    fi
  fi

  # Plans dir is always preserved
  if [[ -d "$target_plans" ]]; then
    local plan_count
    plan_count=$(find "$target_plans" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')
    log "Project plans preserved: $target_plans ($plan_count files)"
  fi

  if [[ $failed -ne 0 ]]; then
    err "Failed to unmount .opencode from $target"
    return 1
  fi

  log "Unmounted .opencode from $target"
}

do_status() {
  local target="$1"
  local target_opencode="$target/.opencode"

  echo ""
  echo -e "${BOLD}$target${NC}"

  if [[ -L "$target_opencode" ]]; then
    local link_target
    link_target=$(readlink "$target_opencode")
    warn ".opencode is a symlink -> $link_target (not a bindfs mount)"
  elif is_mounted "$target_opencode"; then
    local mount_src
    mount_src=$(mount_source "$target_opencode")
    log ".opencode: mounted (source: $mount_src)"

    if is_mounted "$target_opencode/plans"; then
      mount_src=$(mount_source "$target_opencode/plans")
      log "plans/:   mounted (source: $mount_src)"
    else
      warn "plans/:   NOT mounted (using shared plans from source)"
    fi
  elif [[ -d "$target_opencode" ]]; then
    info ".opencode: directory exists but not mounted"
  else
    info ".opencode: not present"
  fi

  if [[ -d "$target/plans" ]]; then
    local plan_count
    plan_count=$(find "$target/plans" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')
    log "plans/:   $plan_count project-local plan files"
  else
    info "plans/:   no project-local plans directory"
  fi
}

# ─── Help/version are sole-argument only (#1894) ─────────────────────
# The house argument contract (#1830): --help/-h/--version print and
# exit 0 only when they are the SOLE argument. With anything after
# them, the trailing argument is unaccounted: name it, usage, exit 1 —
# the same shape as the unknown-option branch below. A help/version
# flag reached later in the parse loop (after other arguments were
# consumed) is rejected by the loop cases for the same reason.
if [[ $# -gt 0 ]]; then
  case "$1" in
    --help | -h)
      if [[ $# -gt 1 ]]; then
        err "unknown argument: $2"
        echo ""
        usage
        exit 1
      fi
      usage
      exit 0
      ;;
    --version)
      if [[ $# -gt 1 ]]; then
        err "unknown argument: $2"
        echo ""
        usage
        exit 1
      fi
      echo "$PROG $VERSION"
      exit 0
      ;;
  esac
fi

# ─── Parse arguments ─────────────────────────────────────────────────────────

TARGETS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --source)
      # NOTE (#908/#930): guard the missing-value case — under `set -u` a
      # trailing --source otherwise dies on unbound $2 with no usage, and a
      # flag-shaped value (--source --dry-run) was swallowed as the source,
      # discarding the flag and running the mount for real.
      # NOTE (#1220): an empty value (--source "") also slips past the
      # flag-shaped check, so reject it with the same parse error.
      if [[ $# -lt 2 || -z "${2:-}" || "$2" == -* ]]; then
        err "--source requires a directory argument"
        echo ""
        usage
        exit 1
      fi
      # NOTE (#1106): a repeated --source used to silently discard the
      # first value (the #1103 shape). Reject it at parse time.
      if [[ "$SOURCE_SET" == true ]]; then
        err "--source may be given only once (repeated --source)"
        echo ""
        usage
        exit 1
      fi
      SOURCE="$2"
      SOURCE_SET=true
      shift 2
      ;;
    --unmount | --umount | -u)
      # NOTE (#1106): a different action flag already given is a conflict,
      # not a last-win override -- --unmount --status used to run status
      # and exit 0, leaving the mounts up under a success report.
      # Repeating the SAME action (any spelling) is accepted idempotently.
      if [[ "$ACTION_SET" == true && "$ACTION" != "unmount" ]]; then
        err "conflicting action flags: $1 conflicts with --$ACTION already given"
        echo ""
        usage
        exit 1
      fi
      ACTION="unmount"
      ACTION_SET=true
      shift
      ;;
    --status | -s)
      if [[ "$ACTION_SET" == true && "$ACTION" != "status" ]]; then
        err "conflicting action flags: $1 conflicts with --$ACTION already given"
        echo ""
        usage
        exit 1
      fi
      ACTION="status"
      ACTION_SET=true
      shift
      ;;
    --dry-run | -n)
      DRY_RUN=true
      shift
      ;;
    --help | -h | --version)
      # Sole-argument help/version was handled before the loop (#1894);
      # reaching this case means other arguments were already consumed,
      # so the flag is not the sole argument: usage error, exit 1.
      err "$1 must be the sole argument"
      echo ""
      usage
      exit 1
      ;;
    --)
      shift
      # Everything after -- is a target
      # NOTE (#1223): an empty target ("") must be rejected here too --
      # cd "" succeeds and resolves to the caller's cwd, so without this
      # guard the cwd would be reported on / mounted as if named.
      for arg in "$@"; do
        if [[ -z "$arg" ]]; then
          err "empty target argument (target must not be empty)"
          echo ""
          usage
          exit 1
        fi
        TARGETS+=("$(cd "$arg" 2>/dev/null && pwd -P || echo "$arg")")
      done
      break
      ;;
    -*)
      err "Unknown option: $1"
      echo ""
      usage
      exit 1
      ;;
    *)
      # NOTE (#1223): reject an empty target at parse time -- cd ""
      # succeeds in the resolution subshell and yields the caller's cwd,
      # so an empty target would silently report on / mount the cwd.
      if [[ -z "$1" ]]; then
        err "empty target argument (target must not be empty)"
        echo ""
        usage
        exit 1
      fi
      # Resolve to absolute physical path
      TARGETS+=("$(cd "$1" 2>/dev/null && pwd -P || echo "$1")")
      shift
      ;;
  esac
done

# Mode-effectiveness judge (#1772, #1722 contract rule 4): --dry-run is
# consumed only by the mount/unmount paths; do_status never reads it, so
# in status mode it was parsed and silently dropped -- refuse it
# post-parse, naming the flag and the mode, exit 2. Message shape mirrors
# lib/common.sh arg_refuse_in_mode (this tool is packaged standalone and
# cannot source it). --source is deliberately NOT judged here: it is a
# global option the test corpus passes with every action (scenarios K,
# L, N), so it stays accepted in all modes; see #1772.
if [[ "$ACTION" == "status" ]] && $DRY_RUN; then
  echo "$PROG: --status conflicts with mode flags: --dry-run (--status changes nothing, so there is nothing to preview)" >&2
  exit 2
fi

if [[ ${#TARGETS[@]} -eq 0 ]]; then
  err "No target directories specified"
  echo ""
  usage
  exit 1
fi

# Check dependencies (skip for status and dry-run)
if [[ "$ACTION" != "status" ]] && ! $DRY_RUN; then
  check_deps
elif $DRY_RUN; then
  # Warn but don't fail on dry-run
  if ! command -v bindfs &>/dev/null; then
    warn "bindfs not installed (dry-run will proceed anyway)"
  fi
fi

# Resolve source to absolute physical path
SOURCE="$(cd "$SOURCE" 2>/dev/null && pwd -P || echo "$SOURCE")"

if [[ "$ACTION" == "mount" ]]; then
  info "Source: $SOURCE"
fi

# ─── Process each target ─────────────────────────────────────────────────────

ERRORS=0
for target in "${TARGETS[@]}"; do
  case "$ACTION" in
    # NOTE (#907): do not use a post-increment for ERRORS here — it
    # evaluates to 0 when ERRORS=0, so the compound returns status 1 and
    # `set -e` aborts the whole run at the first failing target.
    mount) do_mount "$target" || ERRORS=$((ERRORS + 1)) ;;
    unmount) do_unmount "$target" || ERRORS=$((ERRORS + 1)) ;;
    status) do_status "$target" || ERRORS=$((ERRORS + 1)) ;;
  esac
done

echo ""
if [[ $ERRORS -gt 0 ]]; then
  err "$ERRORS target(s) had errors"
  exit 1
else
  log "Done ($ACTION ${#TARGETS[@]} target(s))"
fi
