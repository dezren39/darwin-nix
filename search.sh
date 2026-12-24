#!/usr/bin/env bash

# Find applications that weren't installed through Homebrew
# Compares /Applications and ~/Applications against brew list
# Outputs applications that don't match any Homebrew installation

set -euo pipefail

usage() {
    echo "Usage: search.sh"
}

# This script takes no arguments (#1158): any argument was silently
# ignored and the full scan ran with exit 0. Reject the first argument
# by name, with usage on stderr and exit 2, before any brew call --
# the house argument contract. --help prints usage and exits 0.
if [[ $# -gt 0 ]]; then
    case "$1" in
        -h|--help) if [[ $# -gt 1 ]]; then echo "search: unexpected argument: $2" >&2; usage >&2; exit 2; fi; usage; exit 0 ;;
        *) echo "search: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
fi

# Get list of all Homebrew-installed apps. Capture `brew list --cask`
# once, with its exit status checked (#957): the old process
# substitutions hid a failed `brew list` — its status was invisible
# and its stderr discarded by 2>/dev/null — so brew breakage (or a
# missing brew) looked exactly like "no casks installed" and every
# app was reported as not brew-installed, with exit 0. Name the
# failing step on stderr, surface brew's own stderr, and exit 1.
# A genuinely empty successful list keeps the normal path below.
BREW_ERR=$(mktemp)
INFO_ERR=$(mktemp)
UNMANAGED_APPS_FILE=$(mktemp)
trap 'rm -f "$BREW_ERR" "$INFO_ERR" "$UNMANAGED_APPS_FILE"' EXIT

if ! BREW_LIST=$(brew list --cask 2>"$BREW_ERR"); then
    echo "search: error: 'brew list --cask' failed — installed casks could not be enumerated" >&2
    if [[ -s "$BREW_ERR" ]]; then
        sed 's/^/  /' "$BREW_ERR" >&2
    fi
    exit 1
fi

# The token list alone cannot say which apps are brew-installed
# (#1779): a cask token need not equal its installed bundle name
# (`iterm2` installs `iTerm.app`), so comparing tokens with bundle
# names both misses renamed bundles and falsely clears unrelated
# bundles that happen to match a token. Ask brew for the installed
# casks' actual app artifacts instead -- `brew info --json=v2
# --cask`, the same one-shot scan brew-repair uses -- and compare
# against those. The scan is part of the enumeration, so it gets
# the #957 treatment too: a failed `brew info`, unparseable output,
# or no cask data for a non-empty token list names the step on
# stderr and exits 1 rather than silently claiming a complete
# inventory. An empty token list skips the scan entirely (the
# empty-list behaviour below is unchanged: everything found is
# reported).
BREW_APPS=()
BREW_NAMES=()
if [[ -n "$BREW_LIST" ]]; then
    TOKENS=()
    while IFS= read -r token; do
        TOKENS+=("$token")
    done < <(printf '%s\n' "$BREW_LIST")

    if ! BREW_INFO=$(brew info --json=v2 --cask "${TOKENS[@]}" 2>"$INFO_ERR"); then
        echo "search: error: 'brew info --cask' failed -- installed cask artifacts could not be enumerated" >&2
        if [[ -s "$INFO_ERR" ]]; then
            sed 's/^/  /' "$INFO_ERR" >&2
        fi
        exit 1
    fi

    # One line per installed app artifact: the lower-cased bundle
    # name alone. The normalized form check_if_brew_installed
    # compares against is derived in bash below with the same
    # tr ' .' '-' it applies to on-disk names, so a bundle name is
    # never split on a character it may itself contain (#1875:
    # the old "<lower>|<normalized>" form split Odd|Name.app). An
    # app artifact's list is [source, ..., {options}]: a 'target'
    # option renames the installed bundle, so the target's basename
    # is the app that exists on disk -- the source name does not
    # (#1497). Without a target, every string element is an
    # installed app. Exit 2 from the parser means brew returned no
    # cask data at all for a non-empty token list: an enumeration
    # failure, reported like the others, never an empty inventory.
    if ! ARTIFACT_NAMES=$(printf '%s' "$BREW_INFO" | python3 -c "
import json, os, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
casks = data.get('casks') if isinstance(data, dict) else None
if not isinstance(casks, list) or not casks:
    sys.exit(2)
# Partial output is not a complete inventory (#2720): every requested
# token must be accounted for, or its apps would be falsely reported
# as not brew-installed. Duplicate requested tokens collapse in the set.
returned = [c.get('token') if isinstance(c, dict) else None for c in casks]
if set(returned) != set(sys.argv[1:]):
    sys.exit(2)
for c in casks:
    # Malformed artifact shapes are a partial inventory, not an empty
    # one (#2768): artifacts as a string/dict/null, an app value that
    # is neither string nor list, non-string/non-options elements, or
    # a target with no basename used to be silently skipped while the
    # cask still counted as accounted for, so its real app was falsely
    # reported as not brew-installed. Fail closed like #2720.
    artifacts = c.get('artifacts', [])
    if not isinstance(artifacts, list):
        sys.exit(2)
    for a in artifacts:
        if isinstance(a, dict) and 'app' in a:
            if isinstance(a['app'], str):
                elements = [a['app']]
            elif isinstance(a['app'], list):
                elements = a['app']
            else:
                sys.exit(2)
            for e in elements:
                if isinstance(e, str):
                    if not e:
                        sys.exit(2)
                elif isinstance(e, dict):
                    if 'target' in e and (not isinstance(e['target'], str)
                                          or not os.path.basename(e['target'])):
                        sys.exit(2)
                else:
                    sys.exit(2)
            targets = [os.path.basename(e['target']) for e in elements
                       if isinstance(e, dict) and isinstance(e.get('target'), str)]
            apps = targets if targets else [e for e in elements if isinstance(e, str)]
            for app in apps:
                base = os.path.basename(app)
                if base.lower().endswith('.app'):
                    base = base[:-4]
                lower = base.lower()
                if not lower:
                    sys.exit(2)
                print(lower)
" "${TOKENS[@]}"); then
        echo "search: error: could not parse 'brew info --cask' output -- installed cask artifacts could not be enumerated" >&2
        exit 1
    fi

    # Read into arrays with Bash 3.2-compatible loops. `mapfile` was added
    # in Bash 4, while macOS's system `/usr/bin/env bash` is still 3.2.
    # The normalized form is folded with expansions, not tr: one fork
    # per artifact for `printf | tr` adds up over hundreds of installed
    # casks, and the two ${var//old/new} folds are exactly what
    # `tr ' .' '-'` does (both characters map to '-'). Output stays
    # pinned byte-for-byte by the scenarios in search.test.sh.
    if [[ -n "$ARTIFACT_NAMES" ]]; then
        while IFS= read -r lower; do
            BREW_APPS+=("$lower")
            brew_normalized="${lower// /-}"
            BREW_NAMES+=("${brew_normalized//./-}")
        done < <(printf '%s\n' "$ARTIFACT_NAMES")
    fi
fi

check_if_brew_installed() {
    local app_path="$1"
    local app_name
    local normalized_name
    local base
    local stripped

    # Skip if not an app
    if [[ ! "$app_path" =~ \.app$ ]]; then
        return
    fi

    # Get the app name without .app extension. ${path##*/} matches
    # basename here (find -print0 never emits a trailing slash) and
    # ${base%.app} matches basename's suffix strip, including its
    # refuse-to-return-empty rule (a bundle literally named `.app`
    # keeps its name under both forms). The old form spent three
    # forks per scanned app (basename + two tr pipes); this spends
    # one tr for the lower-casing -- expansions have no case-fold
    # equivalent -- and folds the two separators to '-' with ${var//}
    # (byte-identical to `tr ' .' '-'` for single characters).
    base="${app_path##*/}"
    stripped="${base%.app}"
    if [[ -z "$stripped" ]]; then
        stripped="$base"
    fi
    app_name=$(printf '%s' "$stripped" | tr '[:upper:]' '[:lower:]')
    normalized_name="${app_name// /-}"
    normalized_name="${normalized_name//./-}"

    # Check if app exists in brew list: exact whole-name membership
    # in either form. The old space-joined substring test
    # (" ${BREW_APPS[*]} " =~ " ${app_name} ") treated an unmanaged
    # app as managed whenever its name was a token subsequence of a
    # managed multi-word bundle (#1898): the padding space after
    # "google chrome" also occurs inside "google chrome canary", so
    # Google Chrome was suppressed by a Canary install (likewise
    # Visual Studio Code by a Code - Insiders install). Compare whole
    # array elements instead. The count guards keep the expansions
    # safe under `set -u` on Bash 3.2, where ${arr[@]} on an empty
    # array is an unbound-variable error.
    local candidate
    local is_managed=0
    if [[ ${#BREW_APPS[@]} -gt 0 ]]; then
        for candidate in "${BREW_APPS[@]}"; do
            if [[ $candidate == "$app_name" ]]; then
                is_managed=1
                break
            fi
        done
    fi
    if [[ $is_managed -eq 0 && ${#BREW_NAMES[@]} -gt 0 ]]; then
        for candidate in "${BREW_NAMES[@]}"; do
            if [[ $candidate == "$normalized_name" ]]; then
                is_managed=1
                break
            fi
        done
    fi
    if [[ $is_managed -eq 0 ]]; then
        # The same app can be present in both scan legs (/Applications
        # and ~/Applications); record each normalized name once so the
        # listing and the summary count agree with the distinct-app
        # reality (#1897). The temp file is the dedupe state: the scan
        # legs run in pipeline subshells, so shell variables set in one
        # leg would not survive into the other.
        if grep -qxF -e "$normalized_name" "$UNMANAGED_APPS_FILE" 2>/dev/null; then
            return
        fi
        # echo "${app_path}"
        echo "${normalized_name}"
        printf '%s\n' "$normalized_name" >> "$UNMANAGED_APPS_FILE"

        # echo
    fi
}

# First leg scans /Applications; SEARCH_APPLICATIONS_DIR overrides the
# directory for tests (#983) — the default behaviour is unchanged.
# A missing first-leg directory is NOT fatal (#1255): it gets the same
# treatment as the ~/Applications leg below — a plain "does not exist"
# notice, then the remaining leg still runs and the script exits 0.
# (Contrast #957 above: a failed `brew list` is fatal because without
# it no comparison is possible at all; a missing scan directory only
# empties one of the two scan sources.)
APPLICATIONS_DIR="${SEARCH_APPLICATIONS_DIR:-/Applications}"

# A leg that exists but cannot be enumerated is not an empty leg
# (#2834): the old `find | while` pipeline under pipefail + set -e
# aborted the whole report on find's raw stderr -- the other leg
# never ran and no summary distinguished partial from complete.
# Capture each leg's enumeration with its status checked (the #957
# treatment), name a failure, still run the other leg, and exit 1
# at the end without claiming a complete inventory.
SCAN_FAILED=0
scan_applications() { # scan_applications <dir> <label>
    local dir="$1" label="$2"
    echo "Checking $label..."
    if [ ! -d "$dir" ]; then
        echo "$label directory does not exist"
        return
    fi
    local list_file err_file app
    list_file=$(mktemp)
    err_file=$(mktemp)
    if ! find "$dir" -maxdepth 1 -name "*.app" -print0 >"$list_file" 2>"$err_file"; then
        echo "search: error: could not enumerate $dir -- its apps could not be inventoried" >&2
        if [[ -s "$err_file" ]]; then
            sed 's/^/  /' "$err_file" >&2
        fi
        SCAN_FAILED=1
    fi
    while IFS= read -r -d '' app; do
        check_if_brew_installed "$app"
    done < "$list_file"
    rm -f "$list_file" "$err_file"
}
scan_applications "$APPLICATIONS_DIR" "$APPLICATIONS_DIR"
scan_applications ~/Applications "~/Applications"

if [[ "$SCAN_FAILED" -ne 0 ]]; then
    count=$(wc -l < "$UNMANAGED_APPS_FILE" | tr -d ' ')
    echo "search: error: inventory incomplete -- at least one directory could not be enumerated" >&2
    echo "Found ${count} app(s) not installed via Homebrew in the directories that could be enumerated."
    exit 1
fi

if [[ ! -s "$UNMANAGED_APPS_FILE" ]]; then
    echo "No non-Homebrew apps found."
else
    count=$(wc -l < "$UNMANAGED_APPS_FILE" | tr -d ' ')
    echo "Found ${count} app(s) not installed via Homebrew."
    echo "To bring one under management, add its cask to casks.nix (see the adoption notes there)."
fi
