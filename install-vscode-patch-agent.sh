#!/bin/bash
# Install the launchd agent for auto-patching VSCode Insiders
# Usage: bash ~/nix/install-vscode-patch-agent.sh

usage() {
    echo "Usage: bash ~/nix/install-vscode-patch-agent.sh"
}

# This script takes no arguments (#1177): any argument was silently
# ignored and the full install (chmod, plist write, launchctl load)
# ran with exit 0. Reject the first argument by name, with usage on
# stderr and exit 2, before any install step -- the house argument
# contract (#1167 / #1145 rules 1 and 8). --help prints usage and
# exits 0 with no side effects.
if [[ $# -gt 0 ]]; then
    case "$1" in
        -h|--help) if [[ $# -gt 1 ]]; then echo "install-vscode-patch-agent: unexpected argument: $2" >&2; usage >&2; exit 2; fi; usage; exit 0 ;;
        *) echo "install-vscode-patch-agent: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
fi

PLIST_PATH="$HOME/Library/LaunchAgents/com.drewry.patch-vscode-insiders.plist"
PATCH_SCRIPT="$HOME/nix/patch-vscode-insiders.sh"

# Ensure patch script exists and is executable
if [ ! -f "$PATCH_SCRIPT" ]; then
  echo "ERROR: Patch script not found at $PATCH_SCRIPT"
  exit 1
fi
chmod +x "$PATCH_SCRIPT"

# Preserve the loaded agent across a failed update (#2151): until now
# the script unloaded the existing agent before it knew the directory
# could be created or the replacement plist written, so a transient
# failure left a working agent stopped. Instead: snapshot the current
# plist, stage and validate the replacement, and only then unload and
# swap. If the new load fails, restore the snapshot and reload it.
PLIST_DIR="$(dirname "$PLIST_PATH")"
PLIST_TMP=""
PREV_PLIST=""

cleanup_staging() {
  if [ -n "$PLIST_TMP" ]; then
    rm -f "$PLIST_TMP"
  fi
  if [ -n "$PREV_PLIST" ]; then
    rm -f "$PREV_PLIST"
  fi
}
trap cleanup_staging EXIT

if [ -f "$PLIST_PATH" ]; then
  if ! PREV_PLIST=$(mktemp "${TMPDIR:-/tmp}/install-vscode-patch-agent-prev.XXXXXX"); then
    echo "ERROR: Could not create a temporary snapshot of the existing plist" >&2
    exit 1
  fi
  if ! cp "$PLIST_PATH" "$PREV_PLIST"; then
    echo "ERROR: Could not snapshot the existing plist at $PLIST_PATH" >&2
    exit 1
  fi
fi

# Create the LaunchAgents directory when it is missing (a fresh account
# may not have one yet); without this the write below fails -- and until
# #945 the failure was invisible, because the script still printed the
# success banner and exited 0.
# launchd does not create StandardOutPath directories; the agent log lives
# under ~/Library/Logs (never a fixed /tmp name, dezren39/darwin-nix#2416).
# Checked (#2493): ignoring this mkdir let the installer write a plist
# pointing both log streams at a missing directory and still report
# success. Fail here, before any unload or plist replacement, naming
# the directory that could not be created.
if ! mkdir -p "$HOME/Library/Logs"; then
  echo "ERROR: Could not create log directory $HOME/Library/Logs" >&2
  exit 1
fi

if ! mkdir -p "$PLIST_DIR"; then
  echo "ERROR: Could not create LaunchAgents directory $PLIST_DIR" >&2
  exit 1
fi

# Stage through mktemp in the same directory (#2759): the old staging
# name was the predictable "$PLIST_PATH.new.$$", and writing it with
# cat > follows a planted symlink at that path, truncating its target
# outside LaunchAgents before the swap moves the link itself in.
# mktemp creates a unique real file (0600; restored to the usual plist
# mode below) that no planted link can pre-claim.
if ! PLIST_TMP=$(mktemp "$PLIST_DIR/.com.drewry.patch-vscode-insiders.plist.XXXXXX"); then
  echo "ERROR: Could not create a staging plist in $PLIST_DIR" >&2
  exit 1
fi
if ! chmod 644 "$PLIST_TMP"; then
  echo "ERROR: Could not set permissions on the staging plist in $PLIST_DIR" >&2
  exit 1
fi

# XML-escape a value interpolated into the plist (#2522): a legal
# filesystem path can contain &, < or >, and substituted raw it makes
# the plist malformed -- installable-looking on hosts without plutil,
# unloadable on macOS. Escape the five XML metacharacters; & first so
# the escapes themselves are not re-escaped.
xml_escape() {
  # Character-by-character, not ${value//.../...} substitution: with
  # bash 5.2's patsub_replacement, an unescaped & in a substitution
  # replacement expands to the matched text (so &lt; came out as <lt;),
  # and \& means different things on the bash 3.2 macOS ships.
  local value="$1" out="" ch i
  for (( i = 0; i < ${#value}; i++ )); do
    ch="${value:i:1}"
    case "$ch" in
      '&') out+='&amp;' ;;
      '<') out+='&lt;' ;;
      '>') out+='&gt;' ;;
      '"') out+='&quot;' ;;
      "'") out+='&apos;' ;;
      *) out+="$ch" ;;
    esac
  done
  printf '%s' "$out"
}
PATCH_SCRIPT_XML="$(xml_escape "$PATCH_SCRIPT")"
LOG_PATH_XML="$(xml_escape "$HOME/Library/Logs/patch-vscode-insiders.log")"

# Write the replacement plist to a staging file in the same directory
# (so the swap below is a same-filesystem rename). The heredoc is
# unquoted so $PATCH_SCRIPT_XML expands: the plist must name the exact
# script existence-checked and chmod'd above - a hardcoded absolute
# path here once pointed the agent at a different user's home
# regardless of $HOME (#1366).
if ! cat > "$PLIST_TMP" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.drewry.patch-vscode-insiders</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$PATCH_SCRIPT_XML</string>
    </array>
    <key>WatchPaths</key>
    <array>
        <string>/Applications/Visual Studio Code - Insiders.app/Contents/Resources/app/out/vs/workbench/workbench.desktop.main.js</string>
        <string>/Applications/Visual Studio Code - Insiders.app/Contents/Resources/app/out/vs/workbench/workbench.desktop.main.css</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$LOG_PATH_XML</string>
    <key>StandardErrorPath</key>
    <string>$LOG_PATH_XML</string>
</dict>
</plist>
EOF
then
  echo "ERROR: Could not write plist to $PLIST_PATH" >&2
  exit 1
fi

# Validate the staged plist before disturbing the running agent: it
# must be non-empty and name this agent's label (and pass plutil where
# available, i.e. on the macOS hosts this installer targets).
if [ ! -s "$PLIST_TMP" ] || ! grep -q "<string>com.drewry.patch-vscode-insiders</string>" "$PLIST_TMP"; then
  echo "ERROR: Staged plist for $PLIST_PATH failed validation" >&2
  exit 1
fi
if command -v plutil >/dev/null 2>&1 && ! plutil -lint "$PLIST_TMP" >/dev/null; then
  echo "ERROR: Staged plist for $PLIST_PATH failed plutil validation" >&2
  exit 1
fi
# Without plutil (non-macOS hosts), still reject a malformed staged
# plist (#2522): the checks above only prove the file is non-empty and
# carries the label, so an unescaped path once passed them and the
# installer reported success for XML no parser accepts. python3's
# plistlib is a real parser; when neither tool exists the structural
# checks above are all that can run.
if ! command -v plutil >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  if ! python3 -c 'import plistlib, sys
with open(sys.argv[1], "rb") as fh:
    plistlib.load(fh)' "$PLIST_TMP" >/dev/null 2>&1; then
    echo "ERROR: Staged plist for $PLIST_PATH failed XML validation" >&2
    exit 1
  fi
fi

# The replacement is staged and validated; only now unload the current
# agent and swap the plist in.
launchctl unload "$PLIST_PATH" 2>/dev/null

if ! mv "$PLIST_TMP" "$PLIST_PATH"; then
  echo "ERROR: Could not install the staged plist to $PLIST_PATH" >&2
  if [ -n "$PREV_PLIST" ]; then
    # The previous plist is still in place (the rename failed); reload
    # the agent this update unloaded.
    if launchctl load "$PLIST_PATH"; then
      echo "ERROR: Previous agent reloaded; it was left as it was before this update" >&2
    else
      echo "ERROR: Reloading the previous agent also failed; reinstall once the filesystem problem is fixed" >&2
    fi
  fi
  exit 1
fi

# Load the agent; a failed load must not be reported as success (#945).
if ! launchctl load "$PLIST_PATH"; then
  echo "ERROR: launchctl load failed for $PLIST_PATH" >&2
  if [ -n "$PREV_PLIST" ]; then
    # Roll back: restore the previous plist and reload the agent that
    # was working before this update.
    if cp "$PREV_PLIST" "$PLIST_PATH" && launchctl load "$PLIST_PATH"; then
      echo "ERROR: Restored and reloaded the previous agent; the new plist was not installed" >&2
    else
      echo "ERROR: Rollback failed: the previous agent could not be restored and reloaded" >&2
    fi
  fi
  exit 1
fi

echo "✓ Installed and loaded com.drewry.patch-vscode-insiders"
echo "  Patch script: $PATCH_SCRIPT"
echo "  Plist: $PLIST_PATH"
echo "  Log: $HOME/Library/Logs/patch-vscode-insiders.log"
echo ""
echo "The agent will:"
echo "  - Run at login"
echo "  - Re-patch whenever VSCode Insiders updates its JS/CSS files"
