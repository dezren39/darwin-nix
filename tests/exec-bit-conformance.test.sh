#!/usr/bin/env bash
# Regression tests for tests/exec-bit-conformance.sh (#2480).
#
# The guard's original manifest covered only *.sh files, so a dropped
# executable bit on an extensionless entry point (git-discover-repos)
# or an executable Python script passed silently. These fixtures pin:
#   A — a git checkout whose index and tree agree with the manifest
#       passes;
#   B — a dropped bit on the extensionless git-discover-repos (index
#       mode 100644, working tree non-executable) fails the guard and
#       names the path;
#   C — a tracked mode-100755 file missing from the manifest
#       (manifest drift) fails the guard and names the path;
#   D — a non-git tree (the flake source copy shape) with one
#       non-executable manifest file fails the guard and names it.
#
# The fixtures drive the REAL guard script: each fixture repo holds a
# copy of it plus one stub per manifest path, so the manifest under
# test is the one in the tree, not a copy pasted here.
#
# Run: ./tests/exec-bit-conformance.test.sh
# It is run by the flake check `exec-bit-conformance-tests`.
set -u

cd "$(dirname "$0")/.." || exit
REPO_ROOT="$PWD"
GUARD="$REPO_ROOT/tests/exec-bit-conformance.sh"

# Shared hermetic harness (design #1473): scratch HOME/TMPDIR/XDG
# under one root, removed by its EXIT trap.
# shellcheck source=lib/test-harness.sh
. ./lib/test-harness.sh
harness_init || exit 1

failures=0
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }
ok() { echo "ok: $1"; }

WORK="$HARNESS_ROOT/work"
mkdir -p "$WORK"

# The manifest paths, extracted from the real guard (the lines
# between its two EXEC_FILES markers).
manifest_paths() {
  awk "/<<'EXEC_FILES'/{in_list=1; next} /^EXEC_FILES\$/{in_list=0} in_list" "$GUARD"
}

GIT_ENV=(git -c user.name=exec-bit-test -c user.email=exec-bit-test@localhost)

# build_fixture <dir>: a git repo containing the real guard and one
# executable stub per manifest path, all committed at mode 100755.
build_fixture() {
  local dir="$1" path
  mkdir -p "$dir/tests"
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    mkdir -p "$dir/$(dirname "$path")"
    printf '#!/bin/sh\nexit 0\n' > "$dir/$path"
    chmod +x "$dir/$path"
  done < <(manifest_paths)
  cp "$GUARD" "$dir/tests/exec-bit-conformance.sh"
  chmod +x "$dir/tests/exec-bit-conformance.sh"
  git init -q -b main "$dir"
  "${GIT_ENV[@]}" -C "$dir" add -A
  "${GIT_ENV[@]}" -C "$dir" commit -q -m fixture
}

expect_guard() { # expect_guard <desc> <pass|fail> <name-in-output> <dir>
  local desc="$1" want="$2" needle="$3" dir="$4" out rc
  out="$(bash "$dir/tests/exec-bit-conformance.sh" "$dir" 2>&1)"
  rc=$?
  if [ "$want" = pass ]; then
    [ "$rc" -eq 0 ] || fail "$desc: guard exited $rc: $out"
  else
    [ "$rc" -ne 0 ] || fail "$desc: guard exited 0 on a bad tree"
    printf '%s' "$out" | grep -qF "$needle" \
      || fail "$desc: guard output does not name $needle: $out"
  fi
  [ "$failures" -eq "${before:-0}" ] || return 0
  ok "$desc"
}

# --- A: conforming git checkout passes --------------------------------
before=$failures
build_fixture "$WORK/a"
expect_guard "A: conforming fixture passes" pass "" "$WORK/a"

# --- B: dropped bit on an extensionless entry point fails ------------
before=$failures
build_fixture "$WORK/b"
"${GIT_ENV[@]}" -C "$WORK/b" update-index --chmod=-x git-discover-repos
"${GIT_ENV[@]}" -C "$WORK/b" commit -q -m drop-bit
chmod -x "$WORK/b/git-discover-repos"
expect_guard "B: dropped bit on git-discover-repos fails" fail "git-discover-repos" "$WORK/b"

# --- C: tracked executable missing from the manifest fails -----------
before=$failures
build_fixture "$WORK/c"
printf '#!/bin/sh\nexit 0\n' > "$WORK/c/newtool"
chmod +x "$WORK/c/newtool"
"${GIT_ENV[@]}" -C "$WORK/c" add newtool
"${GIT_ENV[@]}" -C "$WORK/c" commit -q -m add-newtool
expect_guard "C: unlisted tracked executable fails" fail "newtool" "$WORK/c"

# --- D: non-git tree with a non-executable manifest file fails -------
before=$failures
D="$WORK/d"
mkdir -p "$D/tests"
while IFS= read -r path; do
  [ -n "$path" ] || continue
  mkdir -p "$D/$(dirname "$path")"
  ln -s "$REPO_ROOT/$path" "$D/$path"
done < <(manifest_paths)
rm "$D/tests/exec-bit-conformance.sh" # a symlink to the real guard; do not copy through it
cp "$GUARD" "$D/tests/exec-bit-conformance.sh"
chmod +x "$D/tests/exec-bit-conformance.sh"
rm "$D/git-discover-repos"
printf '#!/bin/sh\nexit 0\n' > "$D/git-discover-repos"
chmod -x "$D/git-discover-repos"
expect_guard "D: non-git tree with a dropped bit fails" fail "git-discover-repos" "$D"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "all exec-bit-conformance tests passed"
harness_summary
