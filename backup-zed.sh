#!/usr/bin/env zsh

# This script takes no arguments (#1167): any argument was silently
# ignored and the full backup ran with exit 0. Reject the first
# argument by name, with usage on stderr and exit 2, before any
# copy -- the house argument contract (#1145 rules 1 and 8).
# --help prints usage and exits 0, with no side effects.
if [[ $# -gt 0 ]]; then
    case "$1" in
        -h|--help) if [[ $# -gt 1 ]]; then echo "backup-zed: unexpected argument: $2" >&2; echo "Usage: backup-zed.sh" >&2; exit 2; fi; echo "Usage: backup-zed.sh"; exit 0 ;;
        *) echo "backup-zed: unknown argument: $1" >&2; echo "Usage: backup-zed.sh" >&2; exit 2 ;;
    esac
fi

path=("$HOME/.nix-profile/bin" "/nix/var/nix/profiles/default/bin" "/run/current-system/sw/bin" "$path[@]")
set -exuo pipefail
# Get the directory of the script. `${BASH_SOURCE[0]}` does not exist under
# this zsh shebang: with `set -u` it errored inside the command substitution,
# script_dir came out empty and `cd ''` silently stayed in the caller's
# directory. Same fix as rebuild.sh/simple-rebuild.sh: :A resolves symlinks,
# :h takes the dirname.
script_dir="${0:A:h}"
# Git add for the script's directory
cd "${script_dir}" || exit 1
echo "entered: $script_dir"

# The snapshot directory must exist before the lock loop below (#2715):
# with .zed missing or a regular file, `mkdir ./.zed/.backup-zed.lock`
# can never succeed, the pid file is missing too, stale-lock
# reclamation has nothing to rename, and the unbounded wait loop spun
# forever without backing up or erroring. Create .zed when it is
# absent (a concurrent run may win that mkdir, which is fine); refuse
# promptly when something non-directory sits at the path.
# A symlinked .zed is not the snapshot directory (#2743): [[ -d ]]
# follows the link, so the lock, temps, and published snapshot would
# all land in the target outside the repo while the committed
# snapshot silently stayed stale. Refuse by name, write nothing.
if [[ -L ./.zed ]]; then
    echo "backup-zed: ./.zed is a symlink; refusing to write the snapshot through it" >&2
    exit 1
fi
if [[ ! -d ./.zed ]]; then
    if [[ -e ./.zed || -L ./.zed ]]; then
        echo "backup-zed: ./.zed exists but is not a directory; cannot write the snapshot there" >&2
        exit 1
    fi
    mkdir ./.zed 2>/dev/null || [[ -d ./.zed ]] || {
        echo "backup-zed: cannot create the snapshot directory ./.zed" >&2
        exit 1
    }
fi

# Serialize the whole snapshot generation and publish sequence. mkdir is an
# atomic lock primitive on both macOS and Linux, unlike platform-specific
# flock/lockf commands. A live owner keeps the lock until this process exits.
lock_dir="./.zed/.backup-zed.lock"
# Waiting on a live owner is intentionally unbounded (a backup may run
# for a long time), but it is never silent: the wait loop names the lock
# and its recorded pid/state on stderr, and a stale lock whose pid file
# is missing, empty, or malformed is reclaimed after a grace period
# (the owner writes its pid in a separate step right after mkdir, so a
# pid-less lock is only treated as stale once it has stayed pid-less —
# about 2 seconds — well past that write window; #2313).
# Print a lock directory's identity as device:inode, or nothing when
# stat cannot supply one. GNU and BSD stat take different flags for
# the same fields, so try both spellings (the first that succeeds
# wins). Identity is what makes stale-lock reclamation conditional
# (#2511): a pid can be re-verified and still be stale news by the
# time of the rename, but a replacement lock directory is a different
# directory and never shares the verified one's identity.
lock_identity() {
    stat -c '%d:%i' "$1" 2>/dev/null || stat -f '%d:%i' "$1" 2>/dev/null || echo ""
}

# try_reclaim <pid-state verified by the caller>: re-verify that the
# lock still holds exactly that pid state AND is still the directory
# the caller observed (lock_id), rename it away, then verify AGAIN
# that the directory actually moved is the verified one. If the moved
# directory is a newly acquired lock (a winning reclaimer re-acquired
# the path between this process's verify and rename), put it back
# untouched and report no reclaim: stealing it would let two backups
# run at once (#2511). Sets reclaimed=1 only on a true reclaim.
try_reclaim() {
    local expected_pid="$1"
    local verify_pid="" verify_id="" moved_id="" moved_pid=""
    local stale_dir="${lock_dir}.stale.$$.$lock_wait"
    if [[ -e "$lock_dir/pid" ]]; then
        read -r verify_pid < "$lock_dir/pid" || verify_pid=""
    fi
    [[ "$verify_pid" == "$expected_pid" ]] || return 0
    if [[ "$expected_pid" == <-> ]] && kill -0 "$expected_pid" 2>/dev/null; then
        return 0
    fi
    verify_id=$(lock_identity "$lock_dir")
    if [[ -n "$lock_id" && "$verify_id" != "$lock_id" ]]; then
        return 0
    fi
    mv "$lock_dir" "$stale_dir" 2>/dev/null || return 0
    moved_id=$(lock_identity "$stale_dir")
    if [[ -e "$stale_dir/pid" ]]; then
        read -r moved_pid < "$stale_dir/pid" || moved_pid=""
    fi
    if [[ ( -n "$lock_id" && "$moved_id" != "$lock_id" ) || "$moved_pid" != "$expected_pid" ]]; then
        # Moved a live owner's lock, not the stale one: restore it.
        # (If the path was re-taken in the same instant, the displaced
        # directory is left in place rather than nested into the new
        # lock; its owner addresses the lock by path, and the wait
        # loop keeps this process out either way.)
        if [[ ! -e "$lock_dir" ]]; then
            mv "$stale_dir" "$lock_dir" 2>/dev/null || true
        fi
        return 0
    fi
    rm -f "$stale_dir/pid"
    rmdir "$stale_dir" 2>/dev/null || true
    reclaimed=1
}

lock_wait=0
pidless_wait=0
while ! mkdir "$lock_dir" 2>/dev/null; do
    lock_pid=""
    lock_id=""
    lock_state="pid file missing"
    if [[ -e "$lock_dir/pid" ]]; then
        # Guard the read: an empty pid file makes read hit EOF and return
        # 1, which under `set -e` used to kill every later run silently
        # at this line (#2313).
        read -r lock_pid < "$lock_dir/pid" || lock_pid=""
        if [[ -n "$lock_pid" ]]; then
            lock_state="pid recorded"
        else
            lock_state="pid file empty"
        fi
    fi
    lock_id=$(lock_identity "$lock_dir")
    reclaimed=0
    if [[ "$lock_pid" == <-> ]] && ! kill -0 "$lock_pid" 2>/dev/null; then
        pidless_wait=0
        # Reclaim only a lock whose recorded process is definitely gone.
        # Re-verify the pid immediately before removal and rename the
        # stale dir away atomically, so a lock a new owner has since
        # acquired is never deleted out from under it (#2313).
        try_reclaim "$lock_pid"
    elif [[ "$lock_pid" != <-> ]]; then
        # Missing, empty, or malformed pid: no live owner can be named.
        # After the grace period, re-verify the pid file is unchanged
        # (still missing/empty/the same malformed value), then reclaim
        # via the same atomic rename-then-delete as the dead-pid case.
        pidless_wait=$((pidless_wait + 1))
        if [[ $pidless_wait -ge 20 ]]; then
            try_reclaim "$lock_pid"
            pidless_wait=0
        fi
    else
        pidless_wait=0
    fi
    if [[ $reclaimed -eq 0 ]]; then
        lock_wait=$((lock_wait + 1))
        if [[ $((lock_wait % 50)) -eq 1 ]]; then
            echo "backup-zed: waiting for lock $lock_dir (state: $lock_state, pid: ${lock_pid:-none}); if no backup is running, remove $lock_dir to clear a stale lock" >&2
        fi
        sleep 0.1
    fi
done
print -r -- "$$" > "$lock_dir/pid"
trap 'rm -f "${settings_tmp:-}" "${index_tmp:-}" "${installed_tmp:-}" "${settings_bak:-}" "${index_bak:-}" "${installed_bak:-}"; rm -f "$lock_dir/pid"; rmdir "$lock_dir" 2>/dev/null || true' EXIT

# Publish the three-file snapshot coherently (#1787). The copies used to
# land sequentially, so a failure midway (a missing index, a failed find)
# left a mixed old/new snapshot behind a nonzero exit. Now every output
# is staged to a temp file in ./.zed/ first (same directory, so each
# publish rename is atomic per file) and the snapshot is published only
# after all three stages succeed. Three renames are NOT atomic as a
# group, so publishing first copies each prior output aside and rolls
# the already-published files back if a rename fails, reporting the
# failure explicitly instead of leaving the mix in place.
settings_src="$HOME/.config/zed/settings.json"
index_src="$HOME/Library/Application Support/Zed/extensions/index.json"
installed_src="$HOME/Library/Application Support/Zed/extensions/installed"

settings_tmp=$(mktemp ./.zed/.settings.json.XXXXXX)
index_tmp=$(mktemp ./.zed/.index.json.XXXXXX)
installed_tmp=$(mktemp ./.zed/.installed.txt.XXXXXX)
settings_bak=$(mktemp ./.zed/.settings.json.bak.XXXXXX)
index_bak=$(mktemp ./.zed/.index.json.bak.XXXXXX)
installed_bak=$(mktemp ./.zed/.installed.txt.bak.XXXXXX)

cp -f "$settings_src" "$settings_tmp" || {
    echo "backup-zed: cannot read settings source: $settings_src" >&2
    exit 1
}
cp -f "$index_src" "$index_tmp" || {
    echo "backup-zed: cannot read extensions index source: $index_src" >&2
    exit 1
}
# Sort the list (#946): raw find order is readdir order, so the committed
# snapshot reshuffled between runs. LC_ALL=C sort makes regeneration
# byte-identical when nothing changed; pipefail makes a failed find fail
# the pipeline, so the enumeration failure is caught here and nothing
# publishes (the #860 guarantee, now extended to all three outputs).
# A non-directory installed source (#2762): find on a regular file
# with -mindepth 1 prints nothing and exits 0, so a replaced/corrupt
# extensions/installed published an empty installed.txt as a
# successful snapshot over the prior list. A missing directory
# already failed via find; a non-directory fails the same way.
if [[ ! -d "$installed_src" ]]; then
    echo "backup-zed: cannot enumerate installed extensions: $installed_src is not a directory" >&2
    exit 1
fi
find "$installed_src" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort > "$installed_tmp" || {
    echo "backup-zed: cannot enumerate installed extensions: $installed_src" >&2
    exit 1
}

# Copy the prior outputs aside for rollback. A destination that does not
# exist yet is recorded as absent, so rollback removes a first publish
# instead of resurrecting a stale backup copy.
had_settings=0
had_index=0
had_installed=0
if [[ -e ./.zed/settings.json ]]; then
    cp -f ./.zed/settings.json "$settings_bak" || {
        echo "backup-zed: cannot back up prior output: ./.zed/settings.json" >&2
        exit 1
    }
    had_settings=1
fi
if [[ -e ./.zed/index.json ]]; then
    cp -f ./.zed/index.json "$index_bak" || {
        echo "backup-zed: cannot back up prior output: ./.zed/index.json" >&2
        exit 1
    }
    had_index=1
fi
if [[ -e ./.zed/installed.txt ]]; then
    cp -f ./.zed/installed.txt "$installed_bak" || {
        echo "backup-zed: cannot back up prior output: ./.zed/installed.txt" >&2
        exit 1
    }
    had_installed=1
fi

published_settings=0
published_index=0
publish_failed=0
mv -f "$settings_tmp" ./.zed/settings.json || publish_failed=1
if [[ $publish_failed -eq 0 ]]; then
    published_settings=1
    mv -f "$index_tmp" ./.zed/index.json || publish_failed=1
fi
if [[ $publish_failed -eq 0 ]]; then
    published_index=1
    mv -f "$installed_tmp" ./.zed/installed.txt || publish_failed=1
fi

if [[ $publish_failed -ne 0 ]]; then
    # A publish rename failed partway: restore whichever outputs were
    # already replaced so the snapshot is the prior one, not a mix.
    restore_failed=0
    if [[ $published_settings -eq 1 ]]; then
        if [[ $had_settings -eq 1 ]]; then
            cp -f "$settings_bak" ./.zed/settings.json || {
                echo "backup-zed: inconsistent output: could not restore ./.zed/settings.json" >&2
                restore_failed=1
            }
        else
            rm -f ./.zed/settings.json || {
                echo "backup-zed: inconsistent output: could not remove new ./.zed/settings.json" >&2
                restore_failed=1
            }
        fi
    fi
    if [[ $published_index -eq 1 ]]; then
        if [[ $had_index -eq 1 ]]; then
            cp -f "$index_bak" ./.zed/index.json || {
                echo "backup-zed: inconsistent output: could not restore ./.zed/index.json" >&2
                restore_failed=1
            }
        else
            rm -f ./.zed/index.json || {
                echo "backup-zed: inconsistent output: could not remove new ./.zed/index.json" >&2
                restore_failed=1
            }
        fi
    fi
    if [[ $restore_failed -eq 0 ]]; then
        echo "backup-zed: publishing the snapshot failed; prior snapshot restored" >&2
    else
        echo "backup-zed: publishing the snapshot failed; prior snapshot was not fully restored" >&2
    fi
    exit 1
fi

rm -f "$settings_bak" "$index_bak" "$installed_bak"
