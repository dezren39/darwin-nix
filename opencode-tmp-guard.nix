# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Keep work out of reach of macOS's temp-directory sweep.
#
# com.apple.bsd.dirhelper runs daily at 03:35 (CLEAN_FILES_OLDER_THAN_DAYS=3)
# and deletes files in the per-user /private/var/folders/*/T that have not been
# ACCESSED for three days. Write-once, rarely-read files go first: a git repo's
# HEAD and config, a worktree's .git pointer file. On 2026-10-17 it broke 9
# clones and 2 worktrees that agents had put in $TMPDIR/opencode, because
# opencode advertises os.tmpdir()/opencode as approved scratch space
# (dezren39/darwin-nix#377). Its plist is under SIP and the same service creates the
# per-user temp directories, so it is worked around rather than disabled.
#
# The real fix is the opencode wrapper in flake.nix (TMPDIR defaults to
# ~/.local/share/opencode/tmp, so opencode's scratch becomes
# ~/.local/share/opencode/tmp/opencode). Until every opencode on the machine is
# that wrapper, $TMPDIR/opencode is a symlink to the durable directory, and
# this agent keeps it that way:
#
#   * symlink missing -> recreate it.
#   * a real directory reappeared in its place (something wrote there after the
#     link was swept) -> fold its contents into the durable directory, keeping
#     both copies on a name clash, then relink.
#   * symlink present -> refresh its access time, so the sweep never takes it.
#   * anything else sits at that path (a regular file, a fifo, ...) -> log a
#     WARN naming it and leave it alone: removing a user's file automatically
#     is a policy call, and a silent no-op run is how #453's second gap hid.
#
# Every git repo or worktree still under $TMPDIR has its .git metadata (the
# folder, or a worktree's pointer file) refreshed on every run, whatever its
# age: it is small, and it is what the sweep takes first. Working files are
# refreshed only if something in the repo changed in the last 14 days, so
# abandoned test repos still age out; ordinary temp files are left to the
# sweep.
#
# A discovery scan, metadata refresh, or working-files refresh that fails
# is never silent (#2042, #2282): the scan's exit status is checked and a
# failure logs a WARN naming the scan root (the repo list may be partial),
# and a repo counts as refreshed only when its refresh pass succeeds -- a
# failed one logs a WARN naming the repo and the run ends by reporting
# that protection is incomplete.
# The working-file freshness probe is under the same contract (#2288):
# its exit status is checked (no head pipe to mask it), and a failed probe
# logs a WARN naming the repo and counts toward incomplete protection --
# an unverifiable repo is skipped, never silently read as unchanged.
#
# The guard also keeps OpenCode's agent trees (`~/.local/share/opencode/worktree`
# and `~/.local/share/opencode/tmp`) in macOS Spotlight's Search Privacy
# exclusion list via `spotlight-privacy-exclude.py` (CoreServices
# `_MDCopyExclusionList` / `_MDSetExclusion`). `.metadata_never_index` inside
# subdirectories does not stop `mds` on modern macOS (verified on macOS 27.0.1);
# although `~/.local` is dot-prefixed, explicit Search Privacy entries provide
# defense in depth independent of dot-prefix behavior, work non-root, preserve
# unrelated entries, and are re-asserted after temp-sweep protection on every
# login and 6-hour tick (in addition to `just switch` activation in
# configuration.nix). Unsupported symbols or API/readback errors are logged
# visibly with WARN and reported as incomplete protection.
#
# clean.sh is unaffected: touch -a changes access time (and ctime) only, and
# every age test in clean.sh reads modification time (-mtime, -mmin, date -r,
# stat %y/%Y); git-maintain-repos and git-discover-repos use no timestamps.
{ config, pkgs, ... }:
let
  user = config.system.primaryUser;
  home = config.users.users.${user}.home;
  spotlightExclude = pkgs.writeShellScript "spotlight-privacy-exclude" ''
    exec ${pkgs.python3}/bin/python3 -I ${./spotlight-privacy-exclude.py} "$@"
  '';
  guard = pkgs.writeShellScript "opencode-tmp-guard" ''
    set -u
    log() { echo "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }
    T=$(/usr/bin/getconf DARWIN_USER_TEMP_DIR) || exit 1
    T=''${T%/}
    OC_DIR="$HOME/.local/share/opencode"
    D="$OC_DIR/tmp/opencode"
    L="$T/opencode"
    /bin/mkdir -p "$D"

    if [ -L "$L" ]; then
      target=$(/usr/bin/readlink "$L")
      [ "$target" = "$D" ] || log "WARN $L points at $target, not $D; leaving it"
      /usr/bin/touch -a -h "$L"
    elif [ -d "$L" ]; then
      stamp=$(/bin/date -u +%Y%m%dT%H%M%SZ)
      for e in "$L"/* "$L"/.[!.]* "$L"/..?*; do
        [ -e "$e" ] || [ -L "$e" ] || continue
        n=''${e##*/}
        if [ -e "$D/$n" ] || [ -L "$D/$n" ]; then
          /bin/mv "$e" "$D/$n.from-tmpdir-$stamp"
        else
          /bin/mv "$e" "$D/"
        fi
      done
      if /bin/rmdir "$L" 2>/dev/null; then
        /bin/ln -s "$D" "$L" && log "relinked $L -> $D (folded a recreated directory into it)"
      else
        log "WARN $L still not empty (written during the move); next run retries"
      fi
    elif [ -e "$L" ]; then
      log "WARN $L exists but is not a directory or symlink; leaving it in place (durable directory is $D)"
    elif [ ! -e "$L" ]; then
      /bin/ln -s "$D" "$L" && log "created $L -> $D"
    fi

    # No depth cap (#453): a worktree's .git pointer file under
    # <repo>/.worktrees/<name>/ and repos nested deeper than 4 levels were
    # never refreshed, which is exactly the metadata the sweep takes first.
    # Cost stays bounded by pruning: .git itself is never descended into,
    # and node_modules trees are skipped whole.
    repos=$(/usr/bin/find "$T" -name node_modules -prune -o -name .git -prune -print 2>/dev/null) || log "WARN repository discovery under $T failed (find exited $?); the repo list may be partial, so some repos may be unprotected"

    # .git metadata, every repo, every run, regardless of age. It is tiny, and
    # it is what the sweep took first (HEAD, config, loose refs, info/exclude,
    # a worktree's .git pointer file); without it git no longer recognises the
    # repo at all. -h so a symlink's own atime is refreshed, not its target's.
    meta=0
    meta_failed=0
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      if /usr/bin/find "$g" -exec /usr/bin/touch -a -h {} + 2>/dev/null; then
        meta=$((meta + 1))
      else
        meta_failed=$((meta_failed + 1))
        log "WARN .git metadata refresh failed for $g; that repo may be unprotected"
      fi
    done <<EOF
    $repos
    EOF

    # Working files only for repos changed in the last 14 days, so abandoned
    # ones (test fixtures, finished scratch clones) still age out. Both
    # traversals prune node_modules (#1843), like the repo-discovery scan
    # above: dependency trees are neither probed nor kept alive.
    refreshed=0
    working_failed=0
    probe_failed=0
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      r=''${g%/.git}
      # Fail closed (#2288): read the probe's full output and check find's
      # own exit status -- piping through head would report head's status
      # and read a failed scan's empty output as "unchanged in 14 days".
      changed=$(/usr/bin/find "$r" -name node_modules -prune -o -mtime -14 -print 2>/dev/null)
      if [ $? -ne 0 ]; then
        probe_failed=$((probe_failed + 1))
        log "WARN working-file freshness probe failed for $r; skipping its working-file refresh, so that repo may be unprotected"
        continue
      fi
      [ -n "$changed" ] || continue
      if /usr/bin/find "$r" -name node_modules -prune -o -exec /usr/bin/touch -a -h {} + 2>/dev/null; then
        refreshed=$((refreshed + 1))
      else
        working_failed=$((working_failed + 1))
        log "WARN working-files refresh failed for $r; that repo may be unprotected"
      fi
    done <<EOF
    $repos
    EOF
    [ "$meta" -eq 0 ] || log "refreshed .git metadata in $meta repo(s), working files in $refreshed (changed <14d), under $T"
    [ "$meta_failed" -eq 0 ] || log "WARN .git metadata refresh failed for $meta_failed repo(s) under $T; protection is incomplete"
    [ "$working_failed" -eq 0 ] || log "WARN working-files refresh failed for $working_failed repo(s) under $T; protection is incomplete"
    [ "$probe_failed" -eq 0 ] || log "WARN working-file freshness probe failed for $probe_failed repo(s) under $T; protection is incomplete"

    # Run Spotlight Search Privacy reconciliation after temp-sweep protection
    # so a slow mds IPC timeout can never delay $T/opencode or atime refresh.
    # Unrelated Search Privacy entries are preserved; unsupported native
    # symbols or API/readback failures log WARN and mark protection incomplete.
    /bin/mkdir -p "$OC_DIR/worktree"
    spotlight_cmd="''${OPENCODE_SPOTLIGHT_EXCLUDE:-${spotlightExclude}}"
    spotlight_out=$("$spotlight_cmd" "$OC_DIR/worktree" "$OC_DIR/tmp" 2>&1)
    spotlight_rc=$?
    if [ "$spotlight_rc" -eq 0 ]; then
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        log "Spotlight privacy: $line"
      done <<EOF
    $spotlight_out
    EOF
    else
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        log "WARN Spotlight privacy: $line"
      done <<EOF
    $spotlight_out
    EOF
      log "WARN Spotlight Search Privacy exclusion failed (exit $spotlight_rc) for $OC_DIR/worktree and $OC_DIR/tmp; protection is incomplete"
    fi
  '';
in
{
  launchd.user.agents.opencode-tmp-guard.serviceConfig = {
    Label = "org.nixos.opencode-tmp-guard";
    ProgramArguments = [ "${guard}" ];
    EnvironmentVariables.HOME = home;
    RunAtLoad = true;
    # Every 6 hours: well inside dirhelper's 3-day access window.
    StartInterval = 21600;
    ProcessType = "Background";
    LowPriorityIO = true;
    StandardOutPath = "${home}/Library/Logs/opencode-tmp-guard.log";
    StandardErrorPath = "${home}/Library/Logs/opencode-tmp-guard.log";
  };
}
