#!/usr/bin/env bash
# brew-repair: Find and fix broken Homebrew cask installations
# Checks each installed cask's expected app artifacts against /Applications
# and selectively reinstalls only the broken ones.
set -uo pipefail

# Colors only on a terminal, and never when NO_COLOR is set
# (https://no-color.org) -- Palette (#1465). Piped or logged output stays
# plain text: raw escapes corrupt log files and are noise to screen
# readers. Same gate opencode-share already used for its tty half.
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[0;33m'
  BLUE='\033[0;34m'
  BOLD='\033[1m'
  NC='\033[0m'
else
  RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
fi

DRY_RUN=false
QUIET=false
SKIP_LIST=()

usage() {
  cat <<EOF
Usage: brew-repair [OPTIONS]

Find and reinstall broken Homebrew cask apps.

A cask is "broken" when brew thinks it's installed but the .app bundle
is missing from /Applications (or ~/Applications).

Options:
  -n, --dry-run     Show what would be reinstalled without doing it
  -q, --quiet       Only show broken casks (no healthy ones)
  -s, --skip CASK   Skip a cask (can be repeated, e.g. -s 1password -s docker)
  -h, --help        Show this help

Examples:
  brew-repair                     # Find and fix all broken casks
  brew-repair -n                  # Preview what's broken (no changes)
  brew-repair -s 1password        # Fix everything except 1password
  brew-repair -q -n               # Quietly list only broken casks
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--dry-run) DRY_RUN=true; shift ;;
    -q|--quiet) QUIET=true; shift ;;
    -s|--skip)
      # NOTE (#1220): an empty value (-s "" / --skip "") is not a cask
      # name either; reject it with the same parse error.
      if [[ $# -lt 2 || -z "${2:-}" || "$2" == -* ]]; then
        echo "brew-repair: $1 requires a cask name" >&2
        usage >&2
        exit 2
      fi
      SKIP_LIST+=("$2"); shift 2 ;;
    -h|--help) if [[ $# -gt 1 ]]; then echo "brew-repair: unexpected argument: $2" >&2; usage >&2; exit 2; fi; usage; exit 0 ;;
    *) echo "brew-repair: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

is_skipped() {
  local cask="$1"
  for s in "${SKIP_LIST[@]+"${SKIP_LIST[@]}"}"; do
    [[ "$cask" == "$s" ]] && return 0
  done
  return 1
}

echo -e "${BOLD}${BLUE}brew-repair${NC} — scanning installed casks..."
echo ""

# Get all installed casks. Capture the output with its exit status
# preserved (#949): the old process substitution hid a failed
# `brew list` — its status was invisible and its stderr discarded —
# so brew breakage looked exactly like an empty machine and the run
# printed "No casks installed." with exit 0. Mirror the #926 handling
# below: name the failing step on stderr, surface brew's own stderr,
# and exit 1. A genuinely empty successful list keeps the path below.
LISTFILE=$(mktemp)
LISTERR=$(mktemp)
trap 'rm -f "$LISTFILE" "$LISTERR"' EXIT

if ! brew list --cask > "$LISTFILE" 2> "$LISTERR"; then
  echo "brew-repair: error: 'brew list' failed — installed casks could not be enumerated" >&2
  [[ -s "$LISTERR" ]] && sed 's/^/  /' "$LISTERR" >&2
  exit 1
fi

# Bash 3.2 has no Bash 4 array-reading builtin (#1886): fill CASKS
# with a read loop, the shape search.sh already uses for this reason.
CASKS=()
while IFS= read -r _cask || [[ -n "$_cask" ]]; do
  CASKS+=("$_cask")
done < "$LISTFILE"

if [[ ${#CASKS[@]} -eq 0 ]]; then
  echo "No casks installed."
  exit 0
fi

echo -e "  Found ${#CASKS[@]} installed casks, querying artifacts..."
echo ""

# Build cask→app mapping from brew JSON in one shot
# brew info may return different token names (e.g. docker→docker-desktop)
# so we also track the original installed name→actual token mapping
TMPFILE=$(mktemp)
INFOFILE=$(mktemp)
ERRFILE=$(mktemp)
RENAMEFILE=$(mktemp)
trap 'rm -f "$TMPFILE" "$INFOFILE" "$ERRFILE" "$RENAMEFILE" "$LISTFILE" "$LISTERR"' EXIT

# The healthy/broken verdict is only sound if this scan actually ran, so
# neither step may fail silently (#926): a failed `brew info` or unparseable
# output used to leave $TMPFILE empty, and the run still printed
# "All cask apps are healthy!" with exit 0 after checking zero casks.
if ! brew info --json=v2 --cask "${CASKS[@]}" > "$INFOFILE" 2> "$ERRFILE"; then
  echo "brew-repair: error: 'brew info' failed — no casks could be verified" >&2
  [[ -s "$ERRFILE" ]] && sed 's/^/  /' "$ERRFILE" >&2
  exit 1
fi

if ! BREW_REPAIR_RENAMES="$RENAMEFILE" python3 -c "
import json, os, sys
data = json.load(sys.stdin)
casks = data.get('casks', [])
for c in casks:
    apps = []
    for a in c.get('artifacts', []):
        if isinstance(a, dict) and 'app' in a:
            # An app artifact's list is [source, ..., {options}]: a
            # 'target' option renames the installed bundle, so the
            # target's basename is the app that exists on disk -- the
            # source name does not (#1497). Without a target, every
            # string element is an app to check. A non-string element
            # is an options dict, never an app name: joining one
            # crashed the scan (TypeError) on completely valid JSON.
            elements = a['app'] if isinstance(a['app'], list) else [a['app']]
            targets = [os.path.basename(e['target']) for e in elements
                       if isinstance(e, dict) and isinstance(e.get('target'), str)]
            if targets:
                found = targets
            else:
                # A plain app string is a staged source path
                # ("Nested/Foo.app"); Homebrew installs its
                # basename, so check that -- the verbatim path
                # under /Applications never exists (#2753), and a
                # "../" source would escape the checked roots.
                found = [os.path.basename(e) for e in elements
                         if isinstance(e, str)]
            # An app artifact with no usable name (#2716) -- an empty
            # string element, an empty target basename, or no string
            # elements at all -- must fail the scan, not verify zero
            # bundles: the shell side skips empty names, so such a
            # cask used to count as healthy with nothing checked (the
            # #926 false-healthy class).
            if not found or any(not app for app in found):
                raise SystemExit(
                    'brew-repair: cask %r has an app artifact with no '
                    'usable app name' % (c.get('token'),))
            apps.extend(found)
    # Marker framing, one value per line (#1847): '@' opens a cask record
    # (token verbatim after the marker), each '+' line is one app name
    # (verbatim after the marker). Name contents are never split, so an
    # app named 'Odd|Name.app' survives the round trip -- the old
    # '|'-delimited record read it as two names.
    print('@' + c['token'])
    for app in apps:
        print('+' + app)
# Rename evidence (#1552): a cask object's old_tokens names its
# previous tokens, so record old|new pairs for the shell side. This
# replaces the substring name-shape guess: docker->docker-desktop is
# a real rename while 1password vs 1password-cli are unrelated casks,
# and both pairs share the same substring/prefix shape.
renames_path = os.environ.get('BREW_REPAIR_RENAMES')
if renames_path:
    with open(renames_path, 'w') as rf:
        for c in casks:
            for old in c.get('old_tokens') or []:
                if isinstance(old, str):
                    rf.write(old + '|' + c['token'] + '\n')
" < "$INFOFILE" > "$TMPFILE" 2> "$ERRFILE"; then
  echo "brew-repair: error: could not parse 'brew info' output as JSON — no casks could be verified" >&2
  [[ -s "$ERRFILE" ]] && sed 's/^/  /' "$ERRFILE" >&2
  exit 1
fi

if [[ ! -s "$TMPFILE" ]]; then
  echo "brew-repair: error: 'brew info' returned no cask data for ${#CASKS[@]} installed cask(s) — scan failed, no casks could be verified" >&2
  exit 1
fi

# Token maps. Bash 3.2 has no associative arrays (a Bash 4 feature,
# #1886) and this script targets stock macOS /bin/bash, so the maps
# are parallel indexed arrays with linear lookup -- the shape
# lib/common.sh's outcome accumulator already uses. Cask counts are
# small, so the linear scans cost nothing measurable. A put on an
# existing key overwrites it, matching associative assignment.
TOKEN_TO_ORIGINAL_KEYS=()
TOKEN_TO_ORIGINAL_VALS=()
TOKEN_TO_ORIGINAL_RESULT=""
token_to_original_put() {
  local _i=0 _k
  for _k in "${TOKEN_TO_ORIGINAL_KEYS[@]+"${TOKEN_TO_ORIGINAL_KEYS[@]}"}"; do
    if [[ "$_k" == "$1" ]]; then
      TOKEN_TO_ORIGINAL_VALS[$_i]="$2"
      return
    fi
    _i=$((_i + 1))
  done
  TOKEN_TO_ORIGINAL_KEYS+=("$1")
  TOKEN_TO_ORIGINAL_VALS+=("$2")
}
token_to_original_get() {
  TOKEN_TO_ORIGINAL_RESULT=""
  local _i=0 _k
  for _k in "${TOKEN_TO_ORIGINAL_KEYS[@]+"${TOKEN_TO_ORIGINAL_KEYS[@]}"}"; do
    if [[ "$_k" == "$1" ]]; then
      TOKEN_TO_ORIGINAL_RESULT="${TOKEN_TO_ORIGINAL_VALS[$_i]}"
      return
    fi
    _i=$((_i + 1))
  done
}
RENAMED_TO_NEW_KEYS=()
RENAMED_TO_NEW_VALS=()
RENAMED_TO_NEW_RESULT=""
renamed_to_new_put() {
  local _i=0 _k
  for _k in "${RENAMED_TO_NEW_KEYS[@]+"${RENAMED_TO_NEW_KEYS[@]}"}"; do
    if [[ "$_k" == "$1" ]]; then
      RENAMED_TO_NEW_VALS[$_i]="$2"
      return
    fi
    _i=$((_i + 1))
  done
  RENAMED_TO_NEW_KEYS+=("$1")
  RENAMED_TO_NEW_VALS+=("$2")
}
renamed_to_new_get() {
  RENAMED_TO_NEW_RESULT=""
  local _i=0 _k
  for _k in "${RENAMED_TO_NEW_KEYS[@]+"${RENAMED_TO_NEW_KEYS[@]}"}"; do
    if [[ "$_k" == "$1" ]]; then
      RENAMED_TO_NEW_RESULT="${RENAMED_TO_NEW_VALS[$_i]}"
      return
    fi
    _i=$((_i + 1))
  done
}
is_seen_token() {
  local _t
  for _t in "${SEEN_TOKENS[@]+"${SEEN_TOKENS[@]}"}"; do
    [[ "$_t" == "$1" ]] && return 0
  done
  return 1
}

# Also build a map of original cask name → token returned by brew info
# (handles renames like docker→docker-desktop, handbrake→handbrake-app, etc.)
for cask in "${CASKS[@]}"; do
  token_to_original_put "$cask" "$cask"
done

# Rename evidence from brew itself (#1552): map each old token to the
# token that replaced it, and record the original (installed) name for
# the returned token so broken-cask reporting can name both.
if [[ -s "$RENAMEFILE" ]]; then
  while IFS='|' read -r old_token new_token; do
    [[ -z "$old_token" ]] && continue
    renamed_to_new_put "$old_token" "$new_token"
    token_to_original_put "$new_token" "$old_token"
  done < "$RENAMEFILE"
fi

BROKEN=()
BROKEN_ORIGINAL=()
HEALTHY=0
SKIPPED=0
FONT_OR_NOAPP=0

# Marker-framed records (#1847): an '@' line opens a cask (token is the
# rest of the line, verbatim), each following '+' line is one app name
# (verbatim after the marker). Contents are never split on a delimiter.
CURRENT_CASK=""
CURRENT_APPS=()

check_current_cask() {
  [[ -z "$CURRENT_CASK" ]] && return
  local cask="$CURRENT_CASK"

  # Find original cask name — may differ from token
  token_to_original_get "$cask"
  local original="${TOKEN_TO_ORIGINAL_RESULT:-$cask}"

  if is_skipped "$cask" || is_skipped "$original"; then
    SKIPPED=$((SKIPPED + 1))
    [[ "$QUIET" == false ]] && echo -e "  ${YELLOW}⏭${NC}  $cask (skipped)"
    return
  fi

  # No app artifacts = font, plugin, CLI-only, etc.
  if [[ ${#CURRENT_APPS[@]} -eq 0 ]]; then
    FONT_OR_NOAPP=$((FONT_OR_NOAPP + 1))
    [[ "$QUIET" == false ]] && echo -e "  ${BLUE}—${NC}  $cask (no .app — font/plugin/CLI)"
    return
  fi

  # Check if ALL expected apps exist
  local ALL_FOUND=true
  local MISSING_APP=""
  local app
  for app in "${CURRENT_APPS[@]}"; do
    [[ -z "$app" ]] && continue
    if [[ ! -d "/Applications/$app" ]] && [[ ! -d "$HOME/Applications/$app" ]]; then
      ALL_FOUND=false
      MISSING_APP="$app"
      break
    fi
  done

  if [[ "$ALL_FOUND" == true ]]; then
    HEALTHY=$((HEALTHY + 1))
    [[ "$QUIET" == false ]] && echo -e "  ${GREEN}✅${NC} $cask"
  else
    BROKEN+=("$cask")
    BROKEN_ORIGINAL+=("$original")
    echo -e "  ${RED}❌${NC} $cask ${RED}→ missing ${MISSING_APP}${NC}"
  fi
}

while IFS= read -r line; do
  case "$line" in
    @*) check_current_cask; CURRENT_CASK="${line:1}"; CURRENT_APPS=() ;;
    +*) CURRENT_APPS+=("${line:1}") ;;
  esac
done < "$TMPFILE"
check_current_cask

# Check for installed casks that weren't in the JSON output (removed/renamed upstream)
SEEN_TOKENS=()
while IFS= read -r line; do
  case "$line" in
    @*) SEEN_TOKENS+=("${line:1}") ;;
  esac
done < "$TMPFILE"

UNCHECKED=0
for cask in "${CASKS[@]}"; do
  if ! is_seen_token "$cask"; then
    # This cask wasn't in JSON output — it may have been renamed or
    # removed upstream. A rename excuse needs brew's own evidence: a
    # returned cask listing this cask in old_tokens (#1552). A name
    # shape proves nothing — docker→docker-desktop is a real rename
    # while 1password vs 1password-cli are unrelated casks, and both
    # pairs share the same substring/prefix shape — so the old
    # substring match excused a cask that was never verified and
    # folded it into the healthy verdict.
    renamed_to_new_get "$cask"
    if [[ -n "$RENAMED_TO_NEW_RESULT" ]]; then
      [[ "$QUIET" == false ]] && echo -e "  ℹ️  $cask (renamed to $RENAMED_TO_NEW_RESULT — verified under its new token)"
    elif ! is_skipped "$cask"; then
      # Absent from a *successful* scan: not verified, so it counts as
      # unchecked and must not fold into a "healthy" verdict (#926).
      UNCHECKED=$((UNCHECKED + 1))
      echo -e "  ${YELLOW}⚠️${NC}  $cask (installed but unknown to brew — may be renamed/removed)"
    fi
  fi
done

echo ""
echo -e "${BOLD}Summary:${NC} ${GREEN}${HEALTHY} healthy${NC}, ${RED}${#BROKEN[@]} broken${NC}, ${SKIPPED} skipped, ${FONT_OR_NOAPP} non-app (fonts/plugins/CLIs), ${UNCHECKED} unchecked"

if [[ ${#BROKEN[@]} -eq 0 && $UNCHECKED -eq 0 ]]; then
  echo -e "\n${GREEN}${BOLD}All cask apps are healthy!${NC}"
  exit 0
fi

if [[ ${#BROKEN[@]} -eq 0 ]]; then
  echo -e "\n${YELLOW}${BOLD}${UNCHECKED} cask(s) could not be verified (unknown to brew — may be renamed/removed); not declaring all healthy.${NC}"
  exit 1
fi

echo ""
if [[ "$DRY_RUN" == true ]]; then
  echo -e "${YELLOW}${BOLD}Dry run — would reinstall:${NC}"
  for i in "${!BROKEN[@]}"; do
    cask="${BROKEN[$i]}"
    original="${BROKEN_ORIGINAL[$i]}"
    if [[ "$cask" != "$original" ]]; then
      echo "  brew reinstall --cask $original  (now: $cask)"
    else
      echo "  brew reinstall --cask $cask"
    fi
  done
  echo ""
  echo "Run without -n to fix these."
  if [[ $UNCHECKED -gt 0 ]]; then
    echo -e "\n${YELLOW}${BOLD}${UNCHECKED} cask(s) could not be verified (unknown to brew — may be renamed/removed); not declaring success.${NC}"
    exit 1
  fi
  exit 0
fi

echo -e "${BOLD}Reinstalling ${#BROKEN[@]} broken cask(s)...${NC}"
echo ""

FIXED=0
FAILED=0
FAILED_LIST=()

for i in "${!BROKEN[@]}"; do
  cask="${BROKEN[$i]}"
  original="${BROKEN_ORIGINAL[$i]}"
  echo -e "${BLUE}→${NC} Reinstalling ${BOLD}$original${NC}..."
  if brew reinstall --cask "$original" 2>&1; then
    echo -e "  ${GREEN}✅ $original reinstalled${NC}"
    FIXED=$((FIXED + 1))
  else
    echo -e "  ${RED}⚠️  $original failed (see Homebrew error above)${NC}"
    FAILED=$((FAILED + 1))
    FAILED_LIST+=("$original")
  fi
  echo ""
done

echo -e "${BOLD}Results:${NC} ${GREEN}${FIXED} fixed${NC}, ${RED}${FAILED} failed${NC}"

if [[ ${#FAILED_LIST[@]} -gt 0 ]]; then
  echo ""
  echo -e "${YELLOW}Retry these commands manually; check Homebrew's error above first:${NC}"
  for cask in "${FAILED_LIST[@]}"; do
    echo "  brew reinstall --cask $cask"
  done
fi

if [[ $UNCHECKED -gt 0 ]]; then
  echo ""
  echo -e "${YELLOW}${BOLD}${UNCHECKED} cask(s) could not be verified (unknown to brew — may be renamed/removed); not declaring success.${NC}"
fi

if [[ $FAILED -gt 0 || $UNCHECKED -gt 0 ]]; then
  exit 1
fi
