#!/usr/bin/env bash
# Regression test for git-discover-repos's --path exit status (#940).
#
# seed_path() used to print "not a directory: <path>" for a bad --path and
# continue, and nothing recorded the failure, so the script exited 0: a
# caller checking the exit code (clean.sh's `|| warn "discovery failed"`)
# saw a successful empty scan instead of a bad argument, and a typo'd root
# in a mixed run was silently dropped from the scan set.
#
# The contract pinned here (exit 1, matching git-maintain-repos's
# non-directory root):
#   bad --path only        -> non-zero, path named on stderr, no stdout
#   mixed bad + valid      -> non-zero, valid repos still listed
#   a regular file as path -> non-zero (it is not a directory)
#   --count / --dry-run    -> same verdicts; valid input unchanged (exit 0)
#   all-valid --path       -> exit 0, output unchanged
#
# #1325 adds the enumeration-failure contract: a find that fails mid-walk
# (an unreadable subdirectory under an explicitly given --path) is named
# on stderr and the script exits non-zero, while the repos that were
# found are still printed. The --find artifact sweep surfaces its own
# enumeration failures the same way. --auto stays best-effort.
#
# #1343 adds the follow-loop contract: a failed `git worktree list`
# or `rev-parse --git-common-dir` in the --follow loop is named on
# stderr and the script exits non-zero, while the entries that were
# still determined are printed.
#
# This drives the REAL git-discover-repos (no pasted copies) against temp
# dirs. The fixture repo is a plain directory with a .git directory, which
# is all discovery's classify() looks for — no git binary needed.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SELF_DIR/git-discover-repos"
# Shared conformance probe matrix helpers (#1146, design #1145 phase 1).
# shellcheck source=lib/arg-probe.sh
. "$SELF_DIR/lib/arg-probe.sh"


# Shared hermetic harness (design #1473; #2418 batch 3): scratch
# HOME/TMPDIR/XDG under one root, removed by its EXIT trap.
# shellcheck source=lib/test-harness.sh
. "$SELF_DIR/lib/test-harness.sh"
harness_init
TMP_ROOT="$HARNESS_ROOT"
mkdir -p "$HOME"

failures=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

VALID="$TMP_ROOT/valid"
mkdir -p "$VALID/repo1/.git"
# The script canonicalises paths (pwd -P), so expect the canonical form.
VALID_CANON="$(cd "$VALID" && pwd -P)"
BAD="$TMP_ROOT/nonexistent-xyz"
NOTDIR="$TMP_ROOT/a-file"
printf 'x\n' > "$NOTDIR"

run() { # run <args...> — sets OUT, ERR, STATUS
  OUT="$("$SCRIPT" "$@" 2>"$TMP_ROOT/err")"; STATUS=$?
  ERR="$(cat "$TMP_ROOT/err")"
}

# ─── Bad path only ──────────────────────────────────────────────────────────
group_start=$failures
run --path "$BAD"
[ "$STATUS" -ne 0 ] || fail "bad --path exited 0"
case "$ERR" in *"not a directory: $BAD"*) echo "ok: bad path named on stderr" ;; *) fail "bad path not named on stderr (got: $ERR)" ;; esac
[ -z "$OUT" ] || fail "bad --path printed stdout: $OUT"
if [ "$failures" -eq "$group_start" ]; then
  echo "ok: bad --path exits $STATUS with no stdout"
fi

# ─── Mixed bad + valid ──────────────────────────────────────────────────────
run --path "$BAD" --path "$VALID"
[ "$STATUS" -ne 0 ] || fail "mixed bad+valid --path exited 0"
case "$OUT" in *"repo"$'\t'"$VALID_CANON/repo1"*) echo "ok: mixed run still lists the valid repo" ;; *) fail "mixed run did not list the valid repo (got: $OUT)" ;; esac
case "$ERR" in *"not a directory: $BAD"*) : ;; *) fail "mixed run did not name the bad path on stderr (got: $ERR)" ;; esac

# ─── A regular file is not a directory ──────────────────────────────────────
group_start=$failures
run --path "$NOTDIR"
[ "$STATUS" -ne 0 ] || fail "--path naming a regular file exited 0"
if [ "$failures" -eq "$group_start" ]; then
  echo "ok: regular-file --path exits $STATUS"
fi

# ─── All-valid control ──────────────────────────────────────────────────────
run --path "$VALID"
[ "$STATUS" -eq 0 ] || fail "all-valid --path exited $STATUS"
case "$OUT" in *"repo"$'\t'"$VALID_CANON/repo1"*) echo "ok: all-valid run lists the repo and exits 0" ;; *) fail "all-valid run output changed (got: $OUT)" ;; esac

# ─── --count follows the same verdict ───────────────────────────────────────
group_start=$failures
run --path "$VALID" --count
[ "$STATUS" -eq 0 ] || fail "--count on valid input exited $STATUS"
run --path "$BAD" --count
[ "$STATUS" -ne 0 ] || fail "--count on a bad --path exited 0"
if [ "$failures" -eq "$group_start" ]; then
  echo "ok: --count valid exits 0, bad exits non-zero"
fi

# ─── --dry-run follows the same verdict ─────────────────────────────────────
group_start=$failures
run --path "$VALID" --dry-run
[ "$STATUS" -eq 0 ] || fail "--dry-run on valid input exited $STATUS"
run --path "$BAD" --dry-run
[ "$STATUS" -ne 0 ] || fail "--dry-run on a bad --path exited 0"
if [ "$failures" -eq "$group_start" ]; then
  echo "ok: --dry-run valid exits 0, bad exits non-zero"
fi

# ─── Flag-shaped values are rejected at parse time (#951) ──────────────
# PR #939 made the value-taking options reject a flag-shaped next token
# (--path --dry-run used to print "not a directory: --dry-run" and exit
# per the bad-path rules above instead of failing at parse time), but
# added no test for it. Each option must exit 2 naming itself.
for opt in --path --depth --find --user; do
  run "$opt" --dry-run
  [ "$STATUS" -eq 2 ] || fail "$opt --dry-run exited $STATUS (want 2)"
  case "$ERR" in
    *"git-discover-repos: $opt requires a value"*) echo "ok: $opt --dry-run rejected, option named" ;;
    *) fail "$opt --dry-run did not name the option on stderr (got: $ERR)" ;;
  esac
done

SNAP_BEFORE="$(find "$TMP_ROOT" | sort)"
# ─── Missing values are rejected at parse time (#970) ──────────
# PR #921 made the value-taking options reject a missing value (option
# last, or an empty string) with exit 2, but no suite pinned that branch:
# a refactor dropping the -n check would pass the flag-shaped runs above
# while a trailing option silently took an empty value. Each option must
# exit 2 naming itself for both shapes.
for opt in --path --depth --find --user; do
  run "$opt"
  [ "$STATUS" -eq 2 ] || fail "$opt (trailing, no value) exited $STATUS (want 2)"
  case "$ERR" in
    *"git-discover-repos: $opt requires a value"*) echo "ok: $opt trailing rejected, option named" ;;
    *) fail "$opt (trailing, no value) did not name the option on stderr (got: $ERR)" ;;
  esac
  run "$opt" ""
  [ "$STATUS" -eq 2 ] || fail "$opt (empty value) exited $STATUS (want 2)"
  case "$ERR" in
    *"git-discover-repos: $opt requires a value"*) echo "ok: $opt empty value rejected, option named" ;;
    *) fail "$opt (empty value) did not name the option on stderr (got: $ERR)" ;;
  esac
done

if [ "$(find "$TMP_ROOT" | sort)" = "$SNAP_BEFORE" ]; then
  echo "ok: missing-value runs left the fixture tree unchanged"
else
  fail "missing-value runs changed the fixture tree"
fi

# ─── Repeated value options are rejected at parse time (#1120) ─────
# --depth/--find/--user used to assign unconditionally, so a repeat
# silently discarded the first value (a duplicated --user scanned a
# different home; a duplicated --find dropped a spec). Each repeat must
# exit 2 naming the option, adopt #1103 style. --path stays multi-valued.
for opt in --depth --find --user; do
  case "$opt" in
    --user) run --path "$VALID" --dry-run --user hatch --user root ;;
    *)      run --path "$VALID" --dry-run "$opt" 2 "$opt" 5 ;;
  esac
  [ "$STATUS" -eq 2 ] || fail "repeated $opt exited $STATUS (want 2)"
  case "$ERR" in
    *"git-discover-repos: $opt may be given only once"*) echo "ok: repeated $opt rejected, option named" ;;
    *) fail "repeated $opt did not name the option on stderr (got: $ERR)" ;;
  esac
done
run --path "$VALID" --path "$VALID" --dry-run
[ "$STATUS" -eq 0 ] || fail "repeated --path (multi-valued by design) exited $STATUS (want 0)"
echo "ok: repeated --path still accepted"

# ─── Conflicting filter flags are rejected at parse time (#1120) ────
# --repos-only/--worktrees-only/--both/--bare-only all assigned FILTER
# unconditionally, so any combination silently last-won.
for pair in "--repos-only --worktrees-only" "--worktrees-only --bare-only" "--both --repos-only" "--repos-only --repos-only"; do
  # shellcheck disable=SC2086
  run --path "$VALID" --dry-run $pair
  [ "$STATUS" -eq 2 ] || fail "filter pair '$pair' exited $STATUS (want 2)"
  case "$ERR" in
    *"may not be combined with"*) echo "ok: filter pair '$pair' rejected as a conflict" ;;
    *) fail "filter pair '$pair' was not named as a conflict on stderr (got: $ERR)" ;;
  esac
done
run --path "$VALID" --dry-run --repos-only
[ "$STATUS" -eq 0 ] || fail "single --repos-only exited $STATUS (want 0)"
echo "ok: single filter flag still accepted"

# --- --bare-only with --no-bare is rejected at parse time (#1589) ----
# --bare-only assigned FILTER through the shared filter guard, but
# --no-bare was a bare INCLUDE_BARE=0 assignment with no record it was
# given, so the contradictory pair silently resolved at runtime:
# consider() dropped every bare repo under --no-bare before
# --bare-only's filter ever saw one -- empty output at exit 0,
# indistinguishable from "no bare repos here". Both orders must exit 2
# naming both flags; each flag alone (and --no-bare repeated, which is
# idempotent like the parser's other boolean flags) still parses.
for pair in "--bare-only --no-bare" "--no-bare --bare-only"; do
  # shellcheck disable=SC2086
  run --path "$VALID" --dry-run $pair
  [ "$STATUS" -eq 2 ] || fail "bare pair '$pair' exited $STATUS (want 2)"
  case "$ERR" in
    *"git-discover-repos: --bare-only and --no-bare may not be combined"*) echo "ok: bare pair '$pair' rejected as a conflict" ;;
    *) fail "bare pair '$pair' was not named as a conflict on stderr (got: $ERR)" ;;
  esac
done
run --path "$VALID" --dry-run --no-bare --no-bare
[ "$STATUS" -eq 0 ] || fail "repeated --no-bare exited $STATUS (want 0)"
echo "ok: repeated --no-bare still accepted"

# ─── --follow with --no-follow is rejected at parse time (#1120) ────
# FOLLOW_SET was written but never read, so the pair silently resolved
# by order. Both orders must exit 2; each flag alone still parses.
for pair in "--follow --no-follow" "--no-follow --follow"; do
  # shellcheck disable=SC2086
  run --path "$VALID" --dry-run $pair
  [ "$STATUS" -eq 2 ] || fail "follow pair '$pair' exited $STATUS (want 2)"
  case "$ERR" in
    *"git-discover-repos: --follow and --no-follow may not be combined"*) echo "ok: follow pair '$pair' rejected as a conflict" ;;
    *) fail "follow pair '$pair' was not named as a conflict on stderr (got: $ERR)" ;;
  esac
done
run --path "$VALID" --dry-run --follow
[ "$STATUS" -eq 0 ] || fail "single --follow exited $STATUS (want 0)"
run --path "$VALID" --dry-run --no-follow
[ "$STATUS" -eq 0 ] || fail "single --no-follow exited $STATUS (want 0)"
echo "ok: single --follow / --no-follow still accepted"

# ─── --auto with --path/positional is rejected at parse time (#1584) ────
# Usage documents --auto as "Conflicts with --path", but the parser set
# MODE unconditionally, so the pair silently resolved by last-win: the
# --path-then---auto order discarded the named path and scanned the
# whole machine at exit 0. All three orders must exit 2 naming both
# flags, before any discovery (probed here under --dry-run, which must
# fail the same way instead of printing a plan); single-mode controls
# are unchanged.
run --path "$VALID" --dry-run --auto
[ "$STATUS" -eq 2 ] || fail "--path then --auto exited $STATUS (want 2)"
case "$ERR" in
  *"git-discover-repos: --auto and --path may not be combined"*) echo "ok: --path then --auto rejected as a conflict" ;;
  *) fail "--path then --auto did not name both flags on stderr (got: $ERR)" ;;
esac
run --auto --path "$VALID" --dry-run
[ "$STATUS" -eq 2 ] || fail "--auto then --path exited $STATUS (want 2)"
case "$ERR" in
  *"git-discover-repos: --auto and --path may not be combined"*) echo "ok: --auto then --path rejected as a conflict" ;;
  *) fail "--auto then --path did not name both flags on stderr (got: $ERR)" ;;
esac
run "$VALID" --auto --dry-run
[ "$STATUS" -eq 2 ] || fail "positional then --auto exited $STATUS (want 2)"
case "$ERR" in
  *"git-discover-repos: --auto and --path may not be combined"*) echo "ok: positional then --auto rejected as a conflict" ;;
  *) fail "positional then --auto did not name both flags on stderr (got: $ERR)" ;;
esac
run --auto "$VALID" --dry-run
[ "$STATUS" -eq 2 ] || fail "--auto then positional exited $STATUS (want 2)"
case "$ERR" in
  *"git-discover-repos: --auto and --path may not be combined"*) echo "ok: --auto then positional rejected as a conflict" ;;
  *) fail "--auto then positional did not name both flags on stderr (got: $ERR)" ;;
esac
run --auto --dry-run
[ "$STATUS" -eq 0 ] || fail "single --auto exited $STATUS (want 0)"
case "$OUT" in *"mode:       auto"*) echo "ok: single --auto still accepted" ;; *) fail "single --auto plan changed (got: $OUT)" ;; esac
run "$VALID" --dry-run
[ "$STATUS" -eq 0 ] || fail "single positional path exited $STATUS (want 0)"
echo "ok: single positional path still accepted"

# ─── Enumeration failure under --path is not swallowed (#1325) ─────
# A find shim fails only for one named scan root, regardless of the
# privileges the suite runs with (a chmod 000 fixture does not stop
# root — the #1257 lesson, same pattern as var-folders-clean's #1321
# shim). The shim first emits the real find's partial output and only
# then fails, like a real find that walked part of the tree before
# hitting the unreadable directory.
PARTIAL="$TMP_ROOT/partial"
mkdir -p "$PARTIAL/repoA/.git" "$PARTIAL/locked/repoB/.git"
PARTIAL_CANON="$(cd "$PARTIAL" && pwd -P)"
find_shim_dir="$TMP_ROOT/find-shim"
mkdir -p "$find_shim_dir"
real_find="$(command -v find)"
make_find_shim() {
  # $1 = the exact path argument the shimmed find fails on
  cat > "$find_shim_dir/find" <<SHIM_EOF
#!/bin/sh
for arg in "\$@"; do
  if [ "\$arg" = "$1" ]; then
    $real_find "\$@" 2>/dev/null
    echo "find: $1/locked: Permission denied (shimmed failure)" >&2
    exit 1
  fi
done
exec $real_find "\$@"
SHIM_EOF
  chmod +x "$find_shim_dir/find"
}

make_find_shim "$PARTIAL_CANON"
OUT="$(PATH="$find_shim_dir:$PATH" "$SCRIPT" --path "$PARTIAL" 2>"$TMP_ROOT/err")"; STATUS=$?
ERR="$(cat "$TMP_ROOT/err")"
[ "$STATUS" -ne 0 ] || fail "enumeration failure under --path exited 0 (#1325)"
case "$ERR" in *"failed to enumerate: $PARTIAL_CANON"*) echo "ok: enumeration failure named on stderr" ;; *) fail "enumeration failure not named on stderr (got: $ERR)" ;; esac
case "$OUT" in *"repo"$'\t'"$PARTIAL_CANON/repoA"*) echo "ok: repos found before the failure still printed" ;; *) fail "partial run did not list repoA (got: $OUT)" ;; esac

# ─── --find sweep surfaces its own enumeration failures (#1325) ─────
# Same shim, keyed on the discovered repo's path — the only find the
# sweep runs is on each discovered location, so a failure there is the
# sweep's own, not seeding's.
SWEEP="$TMP_ROOT/sweep"
mkdir -p "$SWEEP/repoA/.git" "$SWEEP/repoA/.trash"
SWEEP_CANON="$(cd "$SWEEP" && pwd -P)"
make_find_shim "$SWEEP_CANON/repoA"
OUT="$(PATH="$find_shim_dir:$PATH" "$SCRIPT" --path "$SWEEP" --find trash 2>"$TMP_ROOT/err")"; STATUS=$?
ERR="$(cat "$TMP_ROOT/err")"
[ "$STATUS" -ne 0 ] || fail "--find sweep enumeration failure exited 0 (#1325)"
case "$ERR" in *"failed to enumerate artifacts under: $SWEEP_CANON/repoA"*) echo "ok: sweep enumeration failure named on stderr" ;; *) fail "sweep enumeration failure not named on stderr (got: $ERR)" ;; esac
case "$OUT" in *"FOUND"$'\t'"trash"*) echo "ok: sweep hits found before the failure still printed" ;; *) fail "sweep partial run did not print its FOUND hit (got: $OUT)" ;; esac
rm -f "$find_shim_dir/find"

# ─── Real unreadable subdirectory (the #1325 probe, non-root only) ──
# chmod 000 does not stop root, so this real-fixture check runs only
# for a non-root suite; the shim cases above pin the contract either
# way.
if [ "$(id -u)" -ne 0 ]; then
  LOCKED="$TMP_ROOT/locked"
  mkdir -p "$LOCKED/repoA/.git" "$LOCKED/locked/repoB/.git"
  LOCKED_CANON="$(cd "$LOCKED" && pwd -P)"
  chmod 000 "$LOCKED/locked"
  run --path "$LOCKED"
  chmod 755 "$LOCKED/locked"
  [ "$STATUS" -ne 0 ] || fail "unreadable subdirectory under --path exited 0 (#1325)"
  case "$ERR" in *"$LOCKED_CANON/locked"*) echo "ok: unreadable directory named on stderr" ;; *) fail "unreadable directory not named on stderr (got: $ERR)" ;; esac
  case "$OUT" in *"repo"$'\t'"$LOCKED_CANON/repoA"*) echo "ok: readable repo still listed beside the unreadable directory" ;; *) fail "unreadable-dir run did not list repoA (got: $OUT)" ;; esac
fi

# ─── --follow git failures are not swallowed (#1343) ─────────────
# The follow loop's two git calls used to discard status and stderr
# (rev-parse with 2>/dev/null; worktree list inside a process
# substitution, whose status cannot reach the script), so a failed
# enumeration read as "no links": linked worktrees vanished and the
# run exited 0. A git shim that delegates everything except one named
# subcommand pins the contract: the failure is named on stderr (the
# directory and git's own error), the run exits non-zero, and the
# entries that were still determined are printed. This section needs
# real repositories (following speaks real git), unlike the fake .git
# fixtures above.
FOLLOWED="$TMP_ROOT/followed"
mkdir -p "$FOLLOWED"
real_git="$(command -v git)"
"$real_git" init -q "$FOLLOWED/repo"
printf 'x\n' > "$FOLLOWED/repo/file"
"$real_git" -C "$FOLLOWED/repo" add file
"$real_git" -C "$FOLLOWED/repo" -c user.name=Test -c user.email=test@example.com commit -qm init
"$real_git" -C "$FOLLOWED/repo" worktree add -q "$FOLLOWED/linked"
# Git permits a linked worktree checkout inside .git; discovery deliberately
# traverses .git trees so these worktrees remain visible. (Fixture lifted
# from PR #1596 during the #1618 consolidation.)
"$real_git" -C "$FOLLOWED/repo" worktree add -q "$FOLLOWED/repo/.git/embedded"
FOLLOWED_CANON="$(cd "$FOLLOWED" && pwd -P)"

run --path "$FOLLOWED/repo"
[ "$STATUS" -eq 0 ] || fail "plain scan with an embedded worktree exited $STATUS"
case "$OUT" in *"worktree"$'\t'"$FOLLOWED_CANON/repo/.git/embedded"*) echo "ok: plain scan discovers the worktree embedded in .git" ;; *) fail "plain scan missed the worktree embedded in .git (got: $OUT)" ;; esac

run --path "$FOLLOWED/repo" --follow
[ "$STATUS" -eq 0 ] || fail "healthy --follow exited $STATUS (#1343)"
case "$OUT" in *"repo"$'\t'"$FOLLOWED_CANON/repo"*) echo "ok: healthy --follow lists the repo" ;; *) fail "healthy --follow did not list the repo (got: $OUT)" ;; esac
case "$OUT" in *"worktree"$'\t'"$FOLLOWED_CANON/linked"*) echo "ok: healthy --follow lists the linked worktree" ;; *) fail "healthy --follow did not list the linked worktree (got: $OUT)" ;; esac
case "$OUT" in *"worktree"$'\t'"$FOLLOWED_CANON/repo/.git/embedded"*) echo "ok: healthy --follow lists the worktree embedded in .git" ;; *) fail "healthy --follow missed the worktree embedded in .git (got: $OUT)" ;; esac
# The embedded worktree has pinned what it exists for; remove it so the
# later sections reusing this fixture (notably the #1628 --count pins,
# which count this repo's worktrees exactly) see the original shape.
"$real_git" -C "$FOLLOWED/repo" worktree remove --force "$FOLLOWED/repo/.git/embedded"

git_shim_dir="$TMP_ROOT/git-shim"
mkdir -p "$git_shim_dir"
make_git_shim() {
  # $1 = the subcommand words the shimmed git fails, e.g. "worktree list"
  cat > "$git_shim_dir/git" <<SHIM_EOF
#!/bin/sh
case " \$* " in
  *" $1 "*) echo "fatal: stubbed $1 failure" >&2; exit 128 ;;
esac
exec $real_git "\$@"
SHIM_EOF
  chmod +x "$git_shim_dir/git"
}

make_git_shim "worktree list"
OUT="$(PATH="$git_shim_dir:$PATH" "$SCRIPT" --path "$FOLLOWED/repo" --follow 2>"$TMP_ROOT/err")"; STATUS=$?
ERR="$(cat "$TMP_ROOT/err")"
[ "$STATUS" -ne 0 ] || fail "failed worktree list under --follow exited 0 (#1343)"
case "$ERR" in *"failed to list worktrees for: $FOLLOWED_CANON/repo"*) echo "ok: worktree-list failure named on stderr" ;; *) fail "worktree-list failure not named on stderr (got: $ERR)" ;; esac
case "$ERR" in *"fatal: stubbed worktree list failure"*) echo "ok: git's own worktree-list error surfaced on stderr" ;; *) fail "git's own worktree-list error not surfaced (got: $ERR)" ;; esac
case "$OUT" in *"repo"$'\t'"$FOLLOWED_CANON/repo"*) echo "ok: repo still printed when worktree list fails" ;; *) fail "worktree-list failure run did not list the repo (got: $OUT)" ;; esac

make_git_shim "rev-parse"
OUT="$(PATH="$git_shim_dir:$PATH" "$SCRIPT" --path "$FOLLOWED/repo" --follow 2>"$TMP_ROOT/err")"; STATUS=$?
ERR="$(cat "$TMP_ROOT/err")"
[ "$STATUS" -ne 0 ] || fail "failed rev-parse under --follow exited 0 (#1343)"
case "$ERR" in *"failed to resolve git common dir for: $FOLLOWED_CANON/repo"*) echo "ok: rev-parse failure named on stderr" ;; *) fail "rev-parse failure not named on stderr (got: $ERR)" ;; esac
case "$OUT" in *"worktree"$'\t'"$FOLLOWED_CANON/linked"*) echo "ok: linked worktree still printed when rev-parse fails" ;; *) fail "rev-parse failure run did not list the linked worktree (got: $OUT)" ;; esac
rm -f "$git_shim_dir/git"

# ─── Submodule classification (#1511) ─────────────────────────────
# A submodule checkout has a .git FILE just like a linked worktree,
# but its gitdir pointer targets <super>/.git/modules/<name> and it
# owns an independent object store. classify() used to call every
# .git file a worktree, so --path mode never maintained the
# submodule's store, and the --follow hop followed the common dir
# into .git/modules and emitted a repo record inside another repo's
# .git. Pinned here with a real superproject + submodule fixture:
# the checkout is a repo exactly once in both modes, no record
# points inside .git, and the linked-worktree section above pins
# that real worktrees are unchanged.
SUBM="$TMP_ROOT/submod"
mkdir -p "$SUBM"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always
"$real_git" init -q "$SUBM/sub-src"
printf 'x\n' > "$SUBM/sub-src/file"
"$real_git" -C "$SUBM/sub-src" add file
"$real_git" -C "$SUBM/sub-src" -c user.name=Test -c user.email=test@example.com commit -qm init
"$real_git" init -q "$SUBM/super"
"$real_git" -C "$SUBM/super" submodule add -q ../sub-src sub
"$real_git" -C "$SUBM/super" add .gitmodules sub
"$real_git" -C "$SUBM/super" -c user.name=Test -c user.email=test@example.com commit -qm add-sub
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
SUBM_CANON="$(cd "$SUBM" && pwd -P)"

run --path "$SUBM/super"
[ "$STATUS" -eq 0 ] || fail "submodule --path exited $STATUS (#1511)"
case "$OUT" in *"repo"$'\t'"$SUBM_CANON/super"*) echo "ok: --path lists the superproject as a repo" ;; *) fail "--path did not list the superproject as a repo (got: $OUT)" ;; esac
case "$OUT" in *"repo"$'\t'"$SUBM_CANON/super/sub"*) echo "ok: --path lists the submodule checkout as a repo (#1511)" ;; *) fail "--path did not list the submodule checkout as a repo (got: $OUT)" ;; esac
case "$OUT" in *"worktree"*) fail "--path labelled the submodule a worktree (got: $OUT)" ;; *) echo "ok: --path emits no worktree record for the submodule" ;; esac
case "$OUT" in *".git/modules"*) fail "--path emitted a record inside .git/modules (got: $OUT)" ;; *) echo "ok: --path emits no record inside .git" ;; esac

run --path "$SUBM/super" --follow
[ "$STATUS" -eq 0 ] || fail "submodule --follow exited $STATUS (#1511)"
case "$OUT" in *"repo"$'\t'"$SUBM_CANON/super/sub"*) echo "ok: --follow lists the submodule checkout as a repo (#1511)" ;; *) fail "--follow did not list the submodule checkout as a repo (got: $OUT)" ;; esac
case "$OUT" in *".git/modules"*) fail "--follow emitted a record inside .git/modules (got: $OUT)" ;; *) echo "ok: --follow emits no record inside .git" ;; esac
case "$OUT" in *"worktree"*) fail "--follow labelled the submodule a worktree (got: $OUT)" ;; *) echo "ok: --follow emits no worktree record for the submodule" ;; esac

# ─── Repositories nested inside .git stay discoverable (#1598) ───────
# A .git directory has the same HEAD/objects/refs shape as a bare repo.
# It must not be pruned by the bare-repo branch, because repositories can
# be nested inside it and the later -name .git branch only prints the marker.
NESTED_GIT_SCAN="$TMP_ROOT/nested-git-scan"
NESTED_MAIN="$NESTED_GIT_SCAN/main"
NESTED_INNER="$NESTED_MAIN/.git/inner"
NESTED_BARE="$NESTED_GIT_SCAN/other.git"
mkdir -p "$NESTED_MAIN"
git init -q "$NESTED_MAIN"
git init -q "$NESTED_INNER"
git init --bare -q "$NESTED_BARE"
NESTED_GIT_SCAN_CANON="$(cd "$NESTED_GIT_SCAN" && pwd -P)"
NESTED_MAIN_CANON="$NESTED_GIT_SCAN_CANON/main"
NESTED_INNER_CANON="$NESTED_MAIN_CANON/.git/inner"
NESTED_BARE_CANON="$NESTED_GIT_SCAN_CANON/other.git"

run --path "$NESTED_GIT_SCAN"
[ "$STATUS" -eq 0 ] || fail "nested-inside-.git scan exited $STATUS (#1598)"
case "$OUT" in *$'repo\t'"$NESTED_MAIN_CANON"*) echo "ok: nested .git scan still lists the outer repo" ;; *) fail "nested .git scan missed the outer repo (got: $OUT)" ;; esac
case "$OUT" in *$'repo\t'"$NESTED_INNER_CANON"*) echo "ok: nested .git scan lists the repo inside .git (#1598)" ;; *) fail "nested .git scan missed the inner repo (got: $OUT)" ;; esac
case "$OUT" in *$'repo\t'"$NESTED_BARE_CANON"*) echo "ok: nested .git scan still lists the genuine bare repo" ;; *) fail "nested .git scan missed the genuine bare repo (got: $OUT)" ;; esac
nested_inner_count="$(printf '%s\n' "$OUT" | grep -Fxc $'repo\t'"$NESTED_INNER_CANON" || true)"
[ "$nested_inner_count" -eq 1 ] || fail "nested-inside-.git repo emitted $nested_inner_count times (want 1)"
nested_bare_count="$(printf '%s\n' "$OUT" | grep -Fxc $'repo\t'"$NESTED_BARE_CANON" || true)"
[ "$nested_bare_count" -eq 1 ] || fail "genuine bare repo emitted $nested_bare_count times (want 1)"
case "$OUT" in *"$NESTED_BARE_CANON/objects"*) fail "nested .git scan descended into the genuine bare repo object store (got: $OUT)" ;; *) echo "ok: nested .git scan still prunes the bare object store" ;; esac

# ─── Nested bare repositories are found and pruned (#1587) ──────────
# Bare repositories have no .git marker: the repository directory itself
# has HEAD, objects/, and refs/. The scan must report that directory and
# prune it before walking the object store.
BARE_SCAN="$TMP_ROOT/bare-scan"
BARE_REPO="$BARE_SCAN/bare.git"
NORMAL_REPO="$BARE_SCAN/normal"
DEEP_BARE="$BARE_SCAN/nested/deep.git"
DECOY="$BARE_SCAN/not-bare"
mkdir -p "$NORMAL_REPO/.git" "$BARE_SCAN/nested" "$DECOY"
git init --bare -q "$BARE_REPO"
git init --bare -q "$DEEP_BARE"
# A repo-shaped marker inside the object store must not become a result.
mkdir -p "$BARE_REPO/objects/probe/.git"
# Names alone are not enough: objects/ and refs/ must be directories.
printf 'not a bare repo\n' > "$DECOY/HEAD"
printf 'not a directory\n' > "$DECOY/objects"
printf 'not a directory\n' > "$DECOY/refs"
BARE_SCAN_CANON="$(cd "$BARE_SCAN" && pwd -P)"
BARE_REPO_CANON="$BARE_SCAN_CANON/bare.git"
NORMAL_REPO_CANON="$BARE_SCAN_CANON/normal"
DEEP_BARE_CANON="$BARE_SCAN_CANON/nested/deep.git"

run --path "$BARE_SCAN"
[ "$STATUS" -eq 0 ] || fail "nested-bare plain scan exited $STATUS (#1587)"
case "$OUT" in *$'repo\t'"$BARE_REPO_CANON"*) echo "ok: plain scan lists the nested bare repo (#1587)" ;; *) fail "plain scan missed the nested bare repo (got: $OUT)" ;; esac
case "$OUT" in *$'repo\t'"$NORMAL_REPO_CANON"*) echo "ok: plain scan still lists a normal repo beside the bare repo" ;; *) fail "plain scan missed the normal repo (got: $OUT)" ;; esac
case "$OUT" in *"$BARE_REPO_CANON/objects/probe"*) fail "plain scan descended into the bare repo object store (got: $OUT)" ;; *) echo "ok: plain scan prunes the bare repo object store" ;; esac
case "$OUT" in *"$DECOY"*) fail "plain scan mistook marker names without the bare-repo shape (got: $OUT)" ;; *) echo "ok: marker names without the bare-repo shape are ignored" ;; esac
bare_record_count="$(printf '%s\n' "$OUT" | grep -Fxc $'repo\t'"$BARE_REPO_CANON" || true)"
[ "$bare_record_count" -eq 1 ] || fail "plain scan emitted the direct bare repo $bare_record_count times (want 1)"

run --path "$BARE_SCAN" --bare-only
[ "$STATUS" -eq 0 ] || fail "nested-bare --bare-only scan exited $STATUS (#1587)"
expected_bare_only="$(printf 'repo\t%s\nrepo\t%s' "$BARE_REPO_CANON" "$DEEP_BARE_CANON")"
[ "$OUT" = "$expected_bare_only" ] || fail "--bare-only did not list exactly the two nested bare repos (got: $OUT)"

run --path "$BARE_SCAN" --no-bare
[ "$STATUS" -eq 0 ] || fail "nested-bare --no-bare scan exited $STATUS (#1587)"
[ "$OUT" = $'repo\t'"$NORMAL_REPO_CANON" ] || fail "--no-bare did not list only the normal repo (got: $OUT)"

run --path "$BARE_SCAN" --depth 1 --bare-only
[ "$STATUS" -eq 0 ] || fail "nested-bare --depth 1 scan exited $STATUS (#1587)"
[ "$OUT" = $'repo\t'"$BARE_REPO_CANON" ] || fail "--depth 1 did not limit discovery to the direct-child bare repo (got: $OUT)"
run --path "$BARE_SCAN" --depth 2 --bare-only
[ "$STATUS" -eq 0 ] || fail "nested-bare --depth 2 scan exited $STATUS (#1587)"
[ "$OUT" = "$expected_bare_only" ] || fail "--depth 2 did not include the deeper bare repo (got: $OUT)"
run --path "$BARE_SCAN" --depth 2147483647 --bare-only
[ "$STATUS" -eq 0 ] || fail "nested-bare maximum --depth scan exited $STATUS (#1587)"
[ "$OUT" = "$expected_bare_only" ] || fail "maximum --depth lost the nested bare repos (got: $OUT)"

# The bare-candidate search must not fail a scan on directories the discovery
# walk itself never enters (#1637 review): an unreadable direct child is
# outside a --depth 1 scan, and a bare repo's interior is pruned from
# discovery, so neither may change the exit status. Non-root only: chmod 000
# does not stop root.
if [ "$(id -u)" -ne 0 ]; then
  BOUNDARY="$TMP_ROOT/boundary"
  mkdir -p "$BOUNDARY/locked"
  "$real_git" init -q --bare "$BOUNDARY/b.git"
  chmod 000 "$BOUNDARY/locked"
  run --path "$BOUNDARY" --depth 1
  chmod 755 "$BOUNDARY/locked"
  [ "$STATUS" -eq 0 ] || fail "--depth 1 scan with an unreadable direct child exited $STATUS (#1637)"
  BOUNDARY_CANON="$(cd "$BOUNDARY" && pwd -P)"
  case "$OUT" in *"repo"$'\t'"$BOUNDARY_CANON/b.git"*) echo "ok: --depth 1 ignores the unreadable direct child" ;; *) fail "--depth 1 boundary scan missed the depth-1 bare repo (got: $OUT)" ;; esac

  BARE_LOCKED="$TMP_ROOT/bare-locked"
  "$real_git" init -q --bare "$BARE_LOCKED/b.git"
  "$real_git" init -q "$BARE_LOCKED/normal"
  chmod 000 "$BARE_LOCKED/b.git/refs"
  run --path "$BARE_LOCKED"
  chmod 755 "$BARE_LOCKED/b.git/refs"
  [ "$STATUS" -eq 0 ] || fail "scan with unreadable refs inside a bare repo exited $STATUS (#1637)"
  BARE_LOCKED_CANON="$(cd "$BARE_LOCKED" && pwd -P)"
  case "$OUT" in *"repo"$'\t'"$BARE_LOCKED_CANON/b.git"*) echo "ok: bare repo listed despite unreadable refs inside it" ;; *) fail "bare-locked scan missed the bare repo (got: $OUT)" ;; esac
fi

# A sibling that sorts between a bare root and its descendants (a.git-other
# vs a.git/embedded) must not end interior suppression (#1637 review).
INTERLEAVE="$TMP_ROOT/interleave"
"$real_git" init -q --bare "$INTERLEAVE/a.git"
"$real_git" init -q "$INTERLEAVE/a.git/embedded"
"$real_git" init -q --bare "$INTERLEAVE/a.git-other"
run --path "$INTERLEAVE"
[ "$STATUS" -eq 0 ] || fail "interleaved-sibling scan exited $STATUS (#1637)"
INTERLEAVE_CANON="$(cd "$INTERLEAVE" && pwd -P)"
expected_interleave="$(printf 'repo\t%s\nrepo\t%s' "$INTERLEAVE_CANON/a.git" "$INTERLEAVE_CANON/a.git-other")"
[ "$OUT" = "$expected_interleave" ] || fail "interleaved siblings reported wrong repos (got: $OUT)"

# An artifact-named directory with the bare shape is a repository, not an
# artifact: the old loop's is_bare_repo re-check reported it (#1637 review).
ARTIBARE="$TMP_ROOT/artibare"
mkdir -p "$ARTIBARE/build/objects" "$ARTIBARE/build/refs"
printf 'ref: refs/heads/main\n' > "$ARTIBARE/build/HEAD"
run --path "$ARTIBARE" --bare-only
[ "$STATUS" -eq 0 ] || fail "artifact-named bare scan exited $STATUS (#1637)"
ARTIBARE_CANON="$(cd "$ARTIBARE" && pwd -P)"
[ "$OUT" = "repo"$'\t'"$ARTIBARE_CANON/build" ] || fail "artifact-named bare repo not reported (got: $OUT)"
echo "ok: artifact-named bare repo still reported"

# Error suppression applies to bare interiors only: an unreadable sibling
# whose name merely starts with a bare root's name stays a named failure
# (#1637 review). Non-root only.
if [ "$(id -u)" -ne 0 ]; then
  SIBLOCK="$TMP_ROOT/siblock"
  "$real_git" init -q --bare "$SIBLOCK/a.git"
  mkdir -p "$SIBLOCK/a.git-locked"
  chmod 000 "$SIBLOCK/a.git-locked"
  run --path "$SIBLOCK"
  chmod 755 "$SIBLOCK/a.git-locked"
  [ "$STATUS" -ne 0 ] || fail "unreadable sibling of a bare root exited 0 (#1637)"
  case "$ERR" in *"a.git-locked"*) echo "ok: unreadable sibling of a bare root named on stderr" ;; *) fail "unreadable sibling not named on stderr (got: $ERR)" ;; esac
fi

# A bare repo that is also an explicit seed and a --follow target is emitted
# once, just like a nested bare repo reached by the recursive scan.
run --path "$BARE_REPO" --path "$BARE_REPO" --follow --bare-only
[ "$STATUS" -eq 0 ] || fail "direct bare-repo --follow control exited $STATUS (#1587)"
bare_record_count="$(printf '%s\n' "$OUT" | grep -Fxc $'repo\t'"$BARE_REPO_CANON" || true)"
[ "$bare_record_count" -eq 1 ] || fail "direct/follow bare repo emitted $bare_record_count times (want 1; got: $OUT)"

run --path "$BARE_REPO"
[ "$STATUS" -eq 0 ] || fail "direct --path bare control exited $STATUS (#1587)"
[ "$OUT" = $'repo\t'"$BARE_REPO_CANON" ] || fail "direct --path bare output changed (got: $OUT)"
run --path "$BARE_REPO" --bare-only
[ "$STATUS" -eq 0 ] || fail "direct --path bare --bare-only control exited $STATUS (#1587)"
[ "$OUT" = $'repo\t'"$BARE_REPO_CANON" ] || fail "direct --path bare --bare-only changed (got: $OUT)"
run --path "$BARE_REPO" --no-bare
[ "$STATUS" -eq 0 ] || fail "direct --path bare --no-bare control exited $STATUS (#1587)"
[ -z "$OUT" ] || fail "direct --path bare --no-bare printed a result (got: $OUT)"
echo "ok: nested and direct bare-repository discovery filters and pruning (#1587)"

# ─── --count respects the record filter; --count + --find rejected (#1590) ───
# The --count branch used to count the raw unfiltered OUT_FILE and exit
# before the --find sweep, so --repos-only/--worktrees-only/--bare-only
# counts reported the unfiltered totals and --find trash --count silently
# dropped the sweep at exit 0. The contract pinned here: --count counts
# exactly the records the same invocation would print without --count,
# and --count combined with --find is rejected at parse time (exit 2,
# both flags named, house arg_conflict style, including under --dry-run).
# This section needs real repositories (a linked worktree and a bare
# repo), like the --follow section above.
COUNT_SCAN="$TMP_ROOT/count-scan"
mkdir -p "$COUNT_SCAN"
count_git="$(command -v git)"
"$count_git" init -q "$COUNT_SCAN/mainrepo"
printf 'x\n' > "$COUNT_SCAN/mainrepo/file"
"$count_git" -C "$COUNT_SCAN/mainrepo" add file
"$count_git" -C "$COUNT_SCAN/mainrepo" -c user.name=Test -c user.email=test@example.com commit -qm init
"$count_git" -C "$COUNT_SCAN/mainrepo" worktree add -q "$COUNT_SCAN/wt1"
"$count_git" init --bare -q "$COUNT_SCAN/bare.git"
mkdir -p "$COUNT_SCAN/mainrepo/.trash"

run --path "$COUNT_SCAN" --count
[ "$STATUS" -eq 0 ] || fail "--count plain exited $STATUS (#1590)"
[ "$OUT" = "repos=2 worktrees=1 total=3" ] || fail "plain --count changed (got: $OUT) (#1590)"
echo "ok: plain --count unchanged (repos=2 worktrees=1 total=3)"

run --path "$COUNT_SCAN" --repos-only --count
[ "$OUT" = "repos=2 worktrees=0 total=2" ] || fail "--repos-only --count did not exclude the worktree (got: $OUT) (#1590)"
echo "ok: --repos-only --count counts only repos"

run --path "$COUNT_SCAN" --worktrees-only --count
[ "$OUT" = "repos=0 worktrees=1 total=1" ] || fail "--worktrees-only --count did not exclude the repos (got: $OUT) (#1590)"
echo "ok: --worktrees-only --count counts only worktrees"

run --path "$COUNT_SCAN" --both --count
[ "$OUT" = "repos=2 worktrees=1 total=3" ] || fail "--both --count changed (got: $OUT) (#1590)"
echo "ok: --both --count matches the plain count"

run --path "$COUNT_SCAN" --bare-only --count
[ "$OUT" = "repos=1 worktrees=0 total=1" ] || fail "--bare-only --count did not count only the bare repo (got: $OUT) (#1590)"
echo "ok: --bare-only --count counts only bare repos"

run --path "$COUNT_SCAN/mainrepo" --bare-only --count
[ "$OUT" = "repos=0 worktrees=0 total=0" ] || fail "--bare-only --count over a non-bare repo did not total 0 (got: $OUT) (#1590)"
echo "ok: --bare-only --count over a non-bare repo totals 0"

for pair in "--find trash --count" "--count --find trash" "--dry-run --find trash --count" "--dry-run --count --find trash"; do
  # shellcheck disable=SC2086
  run --path "$COUNT_SCAN" $pair
  [ "$STATUS" -eq 2 ] || fail "--count/--find pair '$pair' exited $STATUS (want 2) (#1590)"
  case "$ERR" in
    *"git-discover-repos: --count and --find may not be combined"*) echo "ok: pair '$pair' rejected as a conflict" ;;
    *) fail "pair '$pair' was not named as a conflict on stderr (got: $ERR) (#1590)" ;;
  esac
  [ -z "$OUT" ] || fail "pair '$pair' printed stdout: $OUT (#1590)"
done

run --path "$COUNT_SCAN" --find trash
[ "$STATUS" -eq 0 ] || fail "--find trash alone exited $STATUS (#1590)"
case "$OUT" in *"FOUND"$'\t'"trash"*) echo "ok: --find alone still emits FOUND records" ;; *) fail "--find alone lost its FOUND record (got: $OUT) (#1590)" ;; esac

# ─── --find malformed tokens are judged at parse time (#2489) ───
# Empty tokens (",", ",,", a trailing comma) and whitespace-only or
# whitespace-padded tokens used to become -name '' terms that never
# match: the sweep exited 0 with zero FOUND records and no stderr, so
# a spec built from a variable silently degraded to a no-op. Each
# malformed shape must now exit 2, name the token on stderr, and print
# no records; the documented valid specs keep working unchanged.
for bad_spec in "," ",," "node_modules," ",node_modules" " " " ,node_modules" "node_modules, " "cache,,trash"; do
  run --path "$COUNT_SCAN" --find "$bad_spec"
  [ "$STATUS" -eq 2 ] || fail "--find '$bad_spec' exited $STATUS (want 2) (#2489)"
  case "$ERR" in
    *"git-discover-repos: invalid --find token:"*) echo "ok: --find '$bad_spec' rejected naming the token" ;;
    *) fail "--find '$bad_spec' was not named as an invalid token on stderr (got: $ERR) (#2489)" ;;
  esac
  [ -z "$OUT" ] || fail "--find '$bad_spec' printed stdout: $OUT (#2489)"
done

run --path "$COUNT_SCAN" --find cache,risky,trash
[ "$STATUS" -eq 0 ] || fail "--find cache,risky,trash exited $STATUS (#2489)"
case "$OUT" in *"FOUND"*) echo "ok: --find cache,risky,trash still emits FOUND records" ;; *) fail "--find cache,risky,trash lost its FOUND records (got: $OUT) (#2489)" ;; esac

run --path "$COUNT_SCAN" --find all
[ "$STATUS" -eq 0 ] || fail "--find all exited $STATUS (#2489)"

# ─── --status without --find is judged, not silently ignored (#1657) ───
# --status only annotates --find hits (status_for runs solely from the
# find sweep), so without --find the flag was never read: the run exited
# 0 with output byte-identical to not asking. The pair is now judged
# after parsing (exit 2, both flags named) in either order; the paired
# form keeps its real status column and the unpaired find keeps "-".
run --path "$COUNT_SCAN" --status
[ "$STATUS" -eq 2 ] || fail "--status without --find exited $STATUS (want 2) (#1657)"
case "$ERR" in *"git-discover-repos: --status requires --find"*) echo "ok: --status without --find rejected, both flags named" ;; *) fail "--status without --find was not named on stderr (got: $ERR) (#1657)" ;; esac
[ -z "$OUT" ] || fail "--status without --find printed stdout: $OUT (#1657)"

run --path "$COUNT_SCAN" --find trash
case "$OUT" in *"FOUND"$'\t'"trash"$'\t'"-"$'\t'*) echo "ok: --find without --status keeps the '-' status field" ;; *) fail "--find without --status lost the '-' status field (got: $OUT) (#1657)" ;; esac

run --path "$COUNT_SCAN" --find trash --status
[ "$STATUS" -eq 0 ] || fail "--find trash --status exited $STATUS (#1657)"
case "$OUT" in *"FOUND"$'\t'"trash"$'\t'"-"$'\t'*) fail "--find trash --status kept the '-' status field (got: $OUT) (#1657)" ;; *"FOUND"$'\t'"trash"$'\t'*) echo "ok: --find with --status emits a real status field" ;; *) fail "--find trash --status lost its FOUND record (got: $OUT) (#1657)" ;; esac

# ─── --status pins the four happy-path classifications (#1917) ───
# PR #1912 rewrote status_for() to classify --find --status hits from
# git exit codes (ls-files --error-unmatch -> tracked; diff --cached
# --quiet exit 1 -> staged; ls-files --others --error-unmatch ->
# untracked; fallthrough -> ignored), but no test pinned any specific
# value: the #1657 cases above assert only a non-'-' field. The oracle
# is the pre-#1912 output-capture semantics, verified identical to the
# exit-code version on exactly these fixtures (pr-diff-review,
# 2026-11-16). One fixture repo per status, each with a vendor
# (risky) hit:
#   tracked   vendor/keep committed
#   staged    vendor/keep committed, then git rm --cached (a staged
#             removal: absent from the index, index differs from HEAD)
#   untracked vendor/keep present, never added, not ignored
#   ignored   vendor/ named in a committed .gitignore
# Inverting or dropping any single classification branch changes
# exactly one expected line below and fails the suite.
STATUS_SCAN="$TMP_ROOT/status-scan"
mkdir -p "$STATUS_SCAN"
status_git="$(command -v git)"
for r in st-tracked st-staged st-untracked st-ignored; do
  "$status_git" init -q "$STATUS_SCAN/$r"
  mkdir -p "$STATUS_SCAN/$r/vendor"
  printf 'x\n' > "$STATUS_SCAN/$r/vendor/keep"
done
"$status_git" -C "$STATUS_SCAN/st-tracked" add vendor/keep
"$status_git" -C "$STATUS_SCAN/st-tracked" -c user.name=Test -c user.email=test@example.com commit -qm init
"$status_git" -C "$STATUS_SCAN/st-staged" add vendor/keep
"$status_git" -C "$STATUS_SCAN/st-staged" -c user.name=Test -c user.email=test@example.com commit -qm init
"$status_git" -C "$STATUS_SCAN/st-staged" rm -q --cached vendor/keep
printf 'vendor/\n' > "$STATUS_SCAN/st-ignored/.gitignore"
"$status_git" -C "$STATUS_SCAN/st-ignored" add .gitignore
"$status_git" -C "$STATUS_SCAN/st-ignored" -c user.name=Test -c user.email=test@example.com commit -qm init
STATUS_SCAN_CANON="$(cd "$STATUS_SCAN" && pwd -P)"

run --path "$STATUS_SCAN" --find vendor --status
[ "$STATUS" -eq 0 ] || fail "--find vendor --status over the classification fixtures exited $STATUS (#1917)"
for want in tracked staged untracked ignored; do
  case "$want" in
    tracked)   repo_name=st-tracked ;;
    staged)    repo_name=st-staged ;;
    untracked) repo_name=st-untracked ;;
    ignored)   repo_name=st-ignored ;;
  esac
  case "$OUT" in
    *"FOUND"$'\t'"risky"$'\t'"$want"$'\t'"$STATUS_SCAN_CANON/$repo_name/vendor"*) echo "ok: --status classifies $repo_name/vendor as $want (#1917)" ;;
    *) fail "--status did not classify $repo_name/vendor as $want (got: $OUT) (#1917)" ;;
  esac
done

# ─── --status fails closed when git cannot answer (#1900) ───
# The #1917 pins above cover the happy path: every probe answering.
# status_for() classifies from exit codes, but only 0/1 are answers --
# a probe that fails outright (ls-files exits 128 on a corrupt index)
# used to fall through all three probes to `ignored`, and clean.sh
# deletes `ignored` risky dirs: committed files under a broken index
# were reported disposable. A failing probe must yield `unknown`
# (which clean.sh only marks). Control first: the healthy fixture
# reports `tracked`; after the index is corrupted the same tree must
# report `unknown`, never `ignored`.
FAIL_SCAN="$TMP_ROOT/status-fail-scan"
mkdir -p "$FAIL_SCAN/st-corrupt/vendor"
printf 'x\n' > "$FAIL_SCAN/st-corrupt/vendor/keep"
"$status_git" init -q "$FAIL_SCAN/st-corrupt"
"$status_git" -C "$FAIL_SCAN/st-corrupt" add vendor/keep
"$status_git" -C "$FAIL_SCAN/st-corrupt" -c user.name=Test -c user.email=test@example.com commit -qm init
FAIL_SCAN_CANON="$(cd "$FAIL_SCAN" && pwd -P)"
run --path "$FAIL_SCAN" --find vendor --status
[ "$STATUS" -eq 0 ] || fail "--find vendor --status over the healthy corrupt-index control exited $STATUS (#1900)"
case "$OUT" in
  *"FOUND"$'\t'"risky"$'\t'"tracked"$'\t'"$FAIL_SCAN_CANON/st-corrupt/vendor"*) echo "ok: healthy-index control classifies st-corrupt/vendor as tracked (#1900)" ;;
  *) fail "healthy-index control did not classify st-corrupt/vendor as tracked (got: $OUT) (#1900)" ;;
esac
printf garbage > "$FAIL_SCAN/st-corrupt/.git/index"
run --path "$FAIL_SCAN" --find vendor --status
[ "$STATUS" -eq 0 ] || fail "--find vendor --status over the corrupt-index fixture exited $STATUS (#1900)"
case "$OUT" in
  *"FOUND"$'\t'"risky"$'\t'"ignored"$'\t'"$FAIL_SCAN_CANON/st-corrupt/vendor"*) fail "corrupt-index fixture classified st-corrupt/vendor as ignored -- clean.sh would delete committed files (#1900)" ;;
  *"FOUND"$'\t'"risky"$'\t'"unknown"$'\t'"$FAIL_SCAN_CANON/st-corrupt/vendor"*) echo "ok: corrupt-index fixture classifies st-corrupt/vendor as unknown (#1900)" ;;
  *) fail "corrupt-index fixture did not classify st-corrupt/vendor as unknown (got: $OUT) (#1900)" ;;
esac

# ─── --user with --path is judged, not silently ignored (#1710) ───
# --user only resolves SCAN_HOME, which seed_auto() alone consumes;
# seed_path() never read it, so --path DIR --user USER exited 0 with
# output byte-identical to not asking, and --dry-run printed the
# ignored home as the plan. The pair is now judged after parsing
# (exit 2, both flags named) in either order and for a positional
# path; --user alone (with --auto) is unchanged.
for pair in "--path $VALID --user alice" "--user alice --path $VALID" "$VALID --user alice" "--user alice $VALID" "--path $VALID --dry-run --user alice"; do
  # shellcheck disable=SC2086
  run $pair
  [ "$STATUS" -eq 2 ] || fail "--user/--path pair '$pair' exited $STATUS (want 2) (#1710)"
  case "$ERR" in
    *"git-discover-repos: --user may not be combined with --path"*) echo "ok: pair '$pair' rejected, both flags named" ;;
    *) fail "pair '$pair' was not named on stderr (got: $ERR) (#1710)" ;;
  esac
  [ -z "$OUT" ] || fail "pair '$pair' printed stdout: $OUT (#1710)"
done

# --user alone control: the --auto form still works and the dry-run
# plan still names the resolved home.
control_user="$(id -un)"
control_home="$(eval echo "~$control_user")"
run --dry-run --user "$control_user"
[ "$STATUS" -eq 0 ] || fail "--user alone (dry-run) exited $STATUS (#1710)"
case "$OUT" in *"home:       $control_home"*) echo "ok: --user alone still resolves its home in the plan" ;; *) fail "--user alone dry-run plan changed (got: $OUT) (#1710)" ;; esac
run --auto --user "$control_user" --dry-run
[ "$STATUS" -eq 0 ] || fail "--auto --user (dry-run) exited $STATUS (#1710)"
echo "ok: --auto --user still accepted"

# ─── --count with --no-bare / --follow is pinned (#1628) ───────────
# The count section above pins the record filters, but two flags the
# count branch does not implement itself went untested: --no-bare is
# honoured only because consider() pre-filters OUT_FILE (filter_out
# has no bare case), and --follow's verdict reaches the count branch
# through an exit block duplicated from the non-count tail. Both are
# correct today; these runs pin them so a refactor of either spot
# fails loudly instead of silently miscounting.
run --path "$COUNT_SCAN" --no-bare --count
[ "$STATUS" -eq 0 ] || fail "--no-bare --count exited $STATUS (#1628)"
[ "$OUT" = "repos=1 worktrees=1 total=2" ] || fail "--no-bare --count did not exclude the bare repo (got: $OUT) (#1628)"
echo "ok: --no-bare --count excludes the bare repo"

run --path "$FOLLOWED/repo" --follow --count
[ "$STATUS" -eq 0 ] || fail "--follow --count exited $STATUS (#1628)"
[ "$OUT" = "repos=1 worktrees=1 total=2" ] || fail "--follow --count did not count the followed worktree (got: $OUT) (#1628)"
echo "ok: --follow --count counts the followed worktree"

make_git_shim "worktree list"
OUT="$(PATH="$git_shim_dir:$PATH" "$SCRIPT" --path "$FOLLOWED/repo" --follow --count 2>"$TMP_ROOT/err")"; STATUS=$?
ERR="$(cat "$TMP_ROOT/err")"
[ "$STATUS" -ne 0 ] || fail "failed worktree list under --follow --count exited 0 (#1628)"
case "$OUT" in "repos=1 worktrees=0 total=1") echo "ok: --follow --count still prints the count when follow fails" ;; *) fail "--follow --count did not print the seed count when follow failed (got: $OUT) (#1628)" ;; esac
case "$ERR" in *"failed to list worktrees for: $FOLLOWED_CANON/repo"*) echo "ok: follow failure under --count named on stderr" ;; *) fail "follow failure under --count not named on stderr (got: $ERR) (#1628)" ;; esac
rm -f "$git_shim_dir/git"

# ─── --count + --paths-only / --print0 rejected; shaping alone works (#1625) ───
# PR #1614 judged --count + --find at parse time but not the two
# output-shaping flags: both pairs were silently accepted and the
# shaping flag never consulted (the count branch bypasses the emit
# pipeline), so a --paths-only consumer piping into xargs received
# the summary line as if it were a path, and --print0 got a
# newline-terminated line. The pairs now get the same parse-time
# rejection as --count + --find, in both orders, including --dry-run.
for pair in "--paths-only --count" "--count --paths-only" "--dry-run --paths-only --count" "--dry-run --count --paths-only" "--print0 --count" "--count --print0" "--dry-run --print0 --count" "--dry-run --count --print0"; do
  # shellcheck disable=SC2086
  run --path "$COUNT_SCAN" $pair
  [ "$STATUS" -eq 2 ] || fail "--count shaping pair '$pair' exited $STATUS (want 2) (#1625)"
  case "$pair" in
    *paths-only*) want="git-discover-repos: --count and --paths-only may not be combined" ;;
    *) want="git-discover-repos: --count and --print0 may not be combined" ;;
  esac
  case "$ERR" in
    *"$want"*) echo "ok: pair '$pair' rejected as a conflict" ;;
    *) fail "pair '$pair' was not named as a conflict on stderr (got: $ERR) (#1625)" ;;
  esac
  [ -z "$OUT" ] || fail "pair '$pair' printed stdout: $OUT (#1625)"
done

# The shaping flags alone still work as documented: --paths-only
# prints bare canonical paths with no TYPE column, and --print0
# NUL-separates the same records.
COUNT_SCAN_CANON="$(cd "$COUNT_SCAN" && pwd -P)"
run --path "$COUNT_SCAN" --paths-only
[ "$STATUS" -eq 0 ] || fail "--paths-only alone exited $STATUS (#1625)"
paths_only_sorted="$(printf '%s\n' "$OUT" | sort)"
expected_paths="$(printf '%s\n' "$COUNT_SCAN_CANON/mainrepo" "$COUNT_SCAN_CANON/wt1" "$COUNT_SCAN_CANON/bare.git" | sort)"
[ "$paths_only_sorted" = "$expected_paths" ] || fail "--paths-only alone printed unexpected records (got: $OUT) (#1625)"
case "$OUT" in *$'\t'*) fail "--paths-only alone kept a TYPE column (got: $OUT) (#1625)" ;; *) echo "ok: --paths-only alone prints bare paths" ;; esac
bash "$SCRIPT" --path "$COUNT_SCAN" --print0 > "$TMP_ROOT/print0.out" 2> "$TMP_ROOT/print0.err"
print0_sorted="$(tr '\0' '\n' < "$TMP_ROOT/print0.out" | grep -v '^$' | sort)"
expected_print0="$(printf 'repo\t%s\nworktree\t%s\nrepo\t%s\n' "$COUNT_SCAN_CANON/mainrepo" "$COUNT_SCAN_CANON/wt1" "$COUNT_SCAN_CANON/bare.git" | sort)"
[ "$print0_sorted" = "$expected_print0" ] || fail "--print0 alone printed unexpected records (got: $(tr '\0' '\n' < "$TMP_ROOT/print0.out")) (#1625)"
od -An -c "$TMP_ROOT/print0.out" | grep -q '\\0' || fail "--print0 alone emitted no NUL separators (#1625)"
echo "ok: --print0 alone NUL-separates the same records"

# ─── --find + --paths-only / --print0 rejected, not reshaped (#1734) ───
# The find sweep prints FOUND records directly, bypassing the emit
# pipeline that honours --paths-only / --print0 for repo/worktree
# records, so a combined run exited 0 with mixed-format output: bare
# repo paths beside 4-column FOUND records, or NUL-separated repo
# records beside newline-terminated FOUND records. Reshaping FOUND is
# triaged out (#1722 rule 5; a bare-path FOUND record is
# indistinguishable from a repo path), so both pairs are judged after
# parsing (exit 2, both flags named, no records) in both orders,
# including under --dry-run.
for pair in "--find trash --paths-only" "--paths-only --find trash" "--dry-run --find trash --paths-only" "--find trash --print0" "--print0 --find trash" "--dry-run --print0 --find trash"; do
  # shellcheck disable=SC2086
  run --path "$COUNT_SCAN" $pair
  [ "$STATUS" -eq 2 ] || fail "--find shaping pair '$pair' exited $STATUS (want 2) (#1734)"
  case "$pair" in
    *paths-only*) want="git-discover-repos: --find and --paths-only may not be combined" ;;
    *) want="git-discover-repos: --find and --print0 may not be combined" ;;
  esac
  case "$ERR" in
    *"$want"*) echo "ok: pair '$pair' rejected as a conflict" ;;
    *) fail "pair '$pair' was not named as a conflict on stderr (got: $ERR) (#1734)" ;;
  esac
  [ -z "$OUT" ] || fail "pair '$pair' printed stdout: $OUT (#1734)"
done

# A plain --find run is unchanged by the new judges.
run --path "$COUNT_SCAN" --find trash
[ "$STATUS" -eq 0 ] || fail "--find trash alone exited $STATUS after #1734 judges"
case "$OUT" in *"FOUND"$'\t'"trash"*) echo "ok: --find alone still emits FOUND records after #1734" ;; *) fail "--find alone lost its FOUND record after #1734 (got: $OUT)" ;; esac

# ─── Shared conformance probe matrix (#1146, design #1145) ─────────
# The matrix rows for git-discover-repos, driven through
# lib/arg-probe.sh (the same helper every discovery suite uses):
# unknown, missing/flag-shaped (also pinned per-option above), repeat,
# both conflict orders, and bad numbers -- abc, 0, oversized -- for
# --depth. Extra positionals are not a row here by design: positional
# paths are this script'''s declared repeatable input and accumulate.
# 08 is probed as accepted decimal 8 (rule 6, #881).
probe_rejected "unknown option: --bogus" --bogus
# #1893: --help is honored only as the sole argument.
probe_rejected "unexpected-extra-arg" --help unexpected-extra-arg
probe_rejected "--bogus" -h --bogus
probe_rejected "git-discover-repos: --find requires a value" --find
probe_rejected "git-discover-repos: --find requires a value" --find --dry-run
probe_rejected "git-discover-repos: --depth may be given only once" --path "$VALID" --dry-run --depth 2 --depth 5
probe_rejected "git-discover-repos: --follow and --no-follow may not be combined" --path "$VALID" --dry-run --follow --no-follow
probe_rejected "git-discover-repos: --follow and --no-follow may not be combined" --path "$VALID" --dry-run --no-follow --follow
# Recursive pair + --depth judged at parse time (#1609): both poles and
# any explicit --depth are three spellings of one depth choice, so any
# two of them together exit 2 in both orders; same-side repeats of one
# spelling stay accepted.
probe_rejected "git-discover-repos: --recursive and --no-recursive may not be combined" --path "$VALID" --dry-run --recursive --no-recursive
probe_rejected "git-discover-repos: --recursive and --no-recursive may not be combined" --path "$VALID" --dry-run --no-walk --walk
probe_rejected "git-discover-repos: --depth and --recursive may not be combined" --path "$VALID" --dry-run --depth 3 --walk
probe_rejected "git-discover-repos: --depth and --recursive may not be combined" --path "$VALID" --dry-run --recursive --depth 3
probe_rejected "git-discover-repos: --depth and --no-recursive may not be combined" --path "$VALID" --dry-run --depth 3 --no-recursive
probe_rejected "git-discover-repos: --depth and --no-recursive may not be combined" --path "$VALID" --dry-run --no-walk --depth 3
probe_accepted --path "$VALID" --dry-run --recursive --walk
probe_accepted --path "$VALID" --dry-run --no-recursive --no-walk
probe_accepted --path "$VALID" --dry-run --depth 3
probe_rejected "may not be combined with" --path "$VALID" --dry-run --repos-only --worktrees-only
probe_rejected "may not be combined with" --path "$VALID" --dry-run --worktrees-only --repos-only
probe_rejected "git-discover-repos: --auto and --path may not be combined" --path "$VALID" --auto
probe_rejected "git-discover-repos: --auto and --path may not be combined" --auto --path "$VALID"
probe_rejected "git-discover-repos: --auto and --path may not be combined" "$VALID" --auto
probe_rejected "git-discover-repos: --bare-only and --no-bare may not be combined" --path "$VALID" --dry-run --bare-only --no-bare
probe_rejected "git-discover-repos: --bare-only and --no-bare may not be combined" --path "$VALID" --dry-run --no-bare --bare-only
probe_accepted --path "$VALID" --dry-run --no-bare --no-bare
probe_accepted --auto --dry-run
probe_accepted "$VALID" --dry-run
for bad in abc 0 2147483648 99999999999999999999999999; do
  probe_rejected "git-discover-repos: --depth must be a positive integer" --path "$VALID" --dry-run --depth "$bad"
done
probe_rejected "git-discover-repos: --count and --find may not be combined" --path "$VALID" --dry-run --count --find trash
probe_rejected "git-discover-repos: --count and --find may not be combined" --path "$VALID" --dry-run --find trash --count
probe_rejected "git-discover-repos: --count and --paths-only may not be combined" --path "$VALID" --dry-run --count --paths-only
probe_rejected "git-discover-repos: --count and --paths-only may not be combined" --path "$VALID" --dry-run --paths-only --count
probe_rejected "git-discover-repos: --count and --print0 may not be combined" --path "$VALID" --dry-run --count --print0
probe_rejected "git-discover-repos: --count and --print0 may not be combined" --path "$VALID" --dry-run --print0 --count
probe_accepted --path "$VALID" --dry-run --paths-only
probe_accepted --path "$VALID" --dry-run --print0
probe_rejected "git-discover-repos: --find and --paths-only may not be combined" --path "$VALID" --dry-run --find trash --paths-only
probe_rejected "git-discover-repos: --find and --paths-only may not be combined" --path "$VALID" --dry-run --paths-only --find trash
probe_rejected "git-discover-repos: --find and --print0 may not be combined" --path "$VALID" --dry-run --find trash --print0
probe_rejected "git-discover-repos: --find and --print0 may not be combined" --path "$VALID" --dry-run --print0 --find trash
probe_rejected "git-discover-repos: --status requires --find" --path "$VALID" --dry-run --status
probe_rejected "git-discover-repos: --status requires --find" --status --dry-run
probe_accepted --path "$VALID" --dry-run --find trash --status
probe_accepted --path "$VALID" --dry-run --status --find trash
probe_accepted --path "$VALID" --dry-run --depth 08

# ─── Bare repo under a spaced path: reported once, interior pruned (#2459) ───
# The open-set rebuild carried bare-root paths through unquoted array
# expansions, so a root whose path contains a space word-split into
# fragments and no fragment matched the interior-suppression test:
# directories inside that bare repo were reported as separate repos.
SPACED_SCAN="$TMP_ROOT/spaced-scan"
SPACED_BARE="$SPACED_SCAN/my repo.git"
mkdir -p "$SPACED_SCAN"
git init --bare -q "$SPACED_BARE"
# A repo-shaped interior directory must be pruned, not reported.
git init -q "$SPACED_BARE/embedded"
SPACED_SCAN_CANON="$(cd "$SPACED_SCAN" && pwd -P)"
SPACED_BARE_CANON="$SPACED_SCAN_CANON/my repo.git"
run --path "$SPACED_SCAN"
[ "$STATUS" -eq 0 ] || fail "spaced bare-root scan exited $STATUS (#2459)"
case "$OUT" in *$'repo\t'"$SPACED_BARE_CANON"*) echo "ok: spaced bare repo is listed (#2459)" ;; *) fail "spaced bare repo missing from scan (got: $OUT) (#2459)" ;; esac
spaced_bare_count="$(printf '%s\n' "$OUT" | grep -Fxc $'repo\t'"$SPACED_BARE_CANON" || true)"
[ "$spaced_bare_count" -eq 1 ] || fail "spaced bare repo emitted $spaced_bare_count times (want 1) (#2459)"
case "$OUT" in *"$SPACED_BARE_CANON/embedded"*) fail "spaced bare repo interior reported separately (got: $OUT) (#2459)" ;; *) echo "ok: spaced bare repo interior is pruned (#2459)" ;; esac

# ─── Tab-containing paths survive --paths-only (#1921) ─────────────
# Records are kind<TAB>path, and the --paths-only emit used cut -f2,
# so a literal tab inside a valid repository path truncated the path
# at the tab while the run still exited 0 -- including under --print0,
# which only changes the terminator afterwards. The contract pinned
# here: tab-containing paths are preserved exactly (they are valid
# git/filesystem paths), never truncated and never rejected.
TAB_SCAN="$TMP_ROOT/tabscan"
TAB_REPO="$TAB_SCAN/repo	name"
mkdir -p "$TAB_REPO/.git"
TAB_SCAN_CANON="$(cd "$TAB_SCAN" && pwd -P)"
TAB_WANT="$TAB_SCAN_CANON/repo	name"
run --path "$TAB_SCAN" --paths-only
[ "$STATUS" -eq 0 ] || fail "--paths-only on a tab-containing path exited $STATUS (#1921)"
[ "$OUT" = "$TAB_WANT" ] || fail "--paths-only truncated a tab-containing path (got: $OUT) (#1921)"
[ "$OUT" = "$TAB_WANT" ] && echo "ok: --paths-only preserves a tab-containing path exactly (#1921)"
run --path "$TAB_SCAN" --repos-only --paths-only
[ "$OUT" = "$TAB_WANT" ] || fail "--repos-only --paths-only truncated a tab-containing path (got: $OUT) (#1921)"
bash "$SCRIPT" --path "$TAB_SCAN" --paths-only --print0 > "$TMP_ROOT/tab0.out" 2> "$TMP_ROOT/tab0.err"
tab0_status=$?
[ "$tab0_status" -eq 0 ] || fail "--paths-only --print0 on a tab-containing path exited $tab0_status (#1921)"
printf '%s\0' "$TAB_WANT" > "$TMP_ROOT/tab0.want"
cmp -s "$TMP_ROOT/tab0.out" "$TMP_ROOT/tab0.want" || fail "--paths-only --print0 output bytes differ for a tab-containing path (got: $(od -An -c "$TMP_ROOT/tab0.out")) (#1921)"
cmp -s "$TMP_ROOT/tab0.out" "$TMP_ROOT/tab0.want" && echo "ok: --paths-only --print0 preserves a tab-containing path byte-for-byte (#1921)"
run --path "$TAB_SCAN"
case "$OUT" in *"repo"$'\t'"$TAB_WANT"*) echo "ok: default output retains the full tab-containing path (#1921)" ;; *) fail "default output lost a tab-containing path (got: $OUT) (#1921)" ;; esac
run --path "$TAB_SCAN" --count
[ "$OUT" = "repos=1 worktrees=0 total=1" ] || fail "--count miscounted a tab-containing path (got: $OUT) (#1921)"

# ─── Newline-containing paths survive discovery (#2479) ────────────
# Internal stages used to be newline-delimited, so a repository whose
# name contains a newline (valid on Unix) was silently omitted: the run
# exited 0 and --count reported 0. The contract pinned here: such paths
# are preserved through enumeration, sorting, filtering and queueing,
# and --print0 emits their exact bytes.
NL_SCAN="$TMP_ROOT/nlscan"
NL_NAME=$'repo\nname'
mkdir -p "$NL_SCAN/$NL_NAME/.git"
NL_SCAN_CANON="$(cd "$NL_SCAN" && pwd -P)"
NL_WANT="$NL_SCAN_CANON/$NL_NAME"
bash "$SCRIPT" --path "$NL_SCAN" --repos-only --paths-only --print0 > "$TMP_ROOT/nl0.out" 2> "$TMP_ROOT/nl0.err"
nl_status=$?
[ "$nl_status" -eq 0 ] || fail "--print0 parent scan of a newline-named repo exited $nl_status (#2479)"
printf '%s\0' "$NL_WANT" > "$TMP_ROOT/nl0.want"
cmp -s "$TMP_ROOT/nl0.out" "$TMP_ROOT/nl0.want" || fail "--print0 parent scan lost a newline-named repo (got: $(od -An -c "$TMP_ROOT/nl0.out")) (#2479)"
cmp -s "$TMP_ROOT/nl0.out" "$TMP_ROOT/nl0.want" && echo "ok: --print0 preserves a newline-named repo byte-for-byte (#2479)"
run --path "$NL_SCAN" --count
[ "$OUT" = "repos=1 worktrees=0 total=1" ] || fail "--count miscounted a newline-named repo (got: $OUT) (#2479)"
run --path "$NL_SCAN/$NL_NAME"
[ "$STATUS" -eq 0 ] || fail "newline-containing scan root exited $STATUS (#2479)"
case "$OUT" in *"repo"$'\t'"$NL_WANT"*) echo "ok: newline-containing scan root is discovered (#2479)" ;; *) fail "newline-containing scan root omitted (got: $OUT) (#2479)" ;; esac
run --path "$NL_SCAN"
case "$OUT" in *"repo"$'\t'"$NL_WANT"*) echo "ok: default output retains the full newline-containing path (#2479)" ;; *) fail "default output lost a newline-containing path (got: $OUT) (#2479)" ;; esac

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "all git-discover-repos --path exit-status checks passed"
harness_summary
