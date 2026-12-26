#!/usr/bin/env bash
# Test for the /private/var/folders sweep clean.sh runs with --tmpdir.
#
# This drives the REAL sweep — var-folders-clean.sh, the script
# clean.sh calls — against a mock root (#557: the original version
# pasted a copy of the loops into itself, so it passed even when the
# shipped logic regressed, and its failure branch ended in
# `return 1 2>/dev/null || true` at top level, exiting 0 on failure).
# It is run by the flake check `var-folders-clean-tests`.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$SELF_DIR/var-folders-clean.sh"

# Shared environment harness (design #1473, #2418 batch 2).
# shellcheck source=lib/test-harness.sh
. "$SELF_DIR/lib/test-harness.sh"
harness_init
TMP_ROOT="$HARNESS_ROOT"
trap 'rm -rf "$TMP_ROOT"' EXIT

failures=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

mock_folders="$TMP_ROOT/folders"
mkdir -p "$mock_folders/aa" "$mock_folders/bb" "$mock_folders/zz/sub1" "$mock_folders/zz/sub2"
touch "$mock_folders/aa/file1" "$mock_folders/zz/file2" "$mock_folders/zz/sub1/file3"

bash "$HELPER" "$mock_folders"

# Non-zz folders are deleted
if [ -e "$mock_folders/aa" ] || [ -e "$mock_folders/bb" ]; then
  fail "non-zz folders were not removed"
fi

# The zz directory itself is kept
if [ ! -d "$mock_folders/zz" ]; then
  fail "zz directory was deleted"
fi

# Contents of zz are deleted
zz_contents=$(find "$mock_folders/zz" -mindepth 1 2>/dev/null | wc -l)
if [ "$zz_contents" -ne 0 ]; then
  fail "zz directory contents were not cleared"
fi

# Edge case: missing zz directory — the rest is still swept, no error
rm -rf "$mock_folders/zz"
mkdir -p "$mock_folders/cc"
bash "$HELPER" "$mock_folders"
if [ -e "$mock_folders/cc" ]; then
  fail "folders were not removed when zz is missing"
fi

# Edge case: missing root entirely — a no-op, not an error
bash "$HELPER" "$TMP_ROOT/does-not-exist"

# Argument guard (#1157): a second positional exits 2 naming it, and
# neither root is swept.
root1="$TMP_ROOT/root1"; root2="$TMP_ROOT/root2"
mkdir -p "$root1/aa" "$root2/aa"
rc=0
bash "$HELPER" "$root1" "$root2" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -ne 2 ]; then fail "two roots: expected exit 2, got $rc"; fi
if ! grep -qF "$root2" "$TMP_ROOT/err"; then fail "two roots: second root not named on stderr"; fi
if ! grep -q "usage: var-folders-clean.sh" "$TMP_ROOT/err"; then fail "two roots: usage not on stderr"; fi
if [ ! -e "$root1/aa" ] || [ ! -e "$root2/aa" ]; then fail "two roots: a root was swept despite the rejection"; fi

# Argument guard (#1157): a flag-shaped first argument is not a silent
# no-op — exit 2 naming it, with usage on stderr.
rc=0
bash "$HELPER" --bogus >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -ne 2 ]; then fail "--bogus: expected exit 2, got $rc"; fi
if ! grep -q -- "--bogus" "$TMP_ROOT/err"; then fail "--bogus: argument not named on stderr"; fi
if ! grep -q "usage: var-folders-clean.sh" "$TMP_ROOT/err"; then fail "--bogus: usage not on stderr"; fi

# --help prints usage and exits 0.
rc=0
bash "$HELPER" --help >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -ne 0 ]; then fail "--help: expected exit 0, got $rc"; fi
if ! grep -q "usage: var-folders-clean.sh" "$TMP_ROOT/out"; then fail "--help: usage not printed"; fi

# Deletion failure (#1262): an rm shim on PATH fails only for the aa
# entry, regardless of the privileges the suite runs with (a read-only
# fixture dir does not stop root — the #1257 lesson). aa is not the
# last thing swept: the zz contents are removed after it, so a final-
# command accident cannot leak the failure out as the exit code. The
# script must exit non-zero, name aa on stderr, leave aa in place,
# and still sweep everything else.
shim_dir="$TMP_ROOT/rm-shim"
mkdir -p "$shim_dir"
# Resolve the real rm before the shim shadows it: there is no
# portable absolute path (/bin/rm does not exist on NixOS).
real_rm="$(command -v rm)"
cat > "$shim_dir/rm" <<SHIM_EOF
#!/bin/sh
for arg in "\$@"; do
  case "\$arg" in
    */aa) echo "rm: cannot remove (shimmed failure)" >&2; exit 1 ;;
  esac
done
exec $real_rm "\$@"
SHIM_EOF
chmod +x "$shim_dir/rm"
fail_root="$TMP_ROOT/failfolders"
mkdir -p "$fail_root/aa" "$fail_root/zz"
touch "$fail_root/aa/file" "$fail_root/zz/file2"
rc=0
PATH="$shim_dir:$PATH" bash "$HELPER" "$fail_root" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "rm failure: expected non-zero exit, got 0"; fi
if ! grep -qF "$fail_root/aa" "$TMP_ROOT/err"; then fail "rm failure: failed entry not named on stderr"; fi
if [ ! -e "$fail_root/aa/file" ]; then fail "rm failure: shimmed entry was removed anyway"; fi
if [ -e "$fail_root/zz/file2" ]; then fail "rm failure: zz contents were not swept after the failure"; fi

# Enumeration failure (#1321): a find shim on PATH fails only for one
# named directory, regardless of the privileges the suite runs with
# (a chmod 000 fixture does not stop root — the #1257 lesson, same
# pattern as the #1262 rm shim above). The script must exit non-zero
# and name the directory it could not enumerate on stderr, with one
# clean line — find's own raw stderr stays suppressed.
find_shim_dir="$TMP_ROOT/find-shim"
mkdir -p "$find_shim_dir"
# Resolve the real find before the shim shadows it.
real_find="$(command -v find)"
make_find_shim() {
  # $1 = the exact path argument the shimmed find fails on
  cat > "$find_shim_dir/find" <<SHIM_EOF
#!/bin/sh
for arg in "\$@"; do
  if [ "\$arg" = "$1" ]; then
    echo "find: $1: Permission denied (shimmed failure)" >&2
    exit 1
  fi
done
exec $real_find "\$@"
SHIM_EOF
  chmod +x "$find_shim_dir/find"
}

# Case 1: enumerating the folders root fails — non-zero exit, the
# root named on stderr, and every entry (top-level and zz contents)
# left in place.
enum_root="$TMP_ROOT/enumfolders"
mkdir -p "$enum_root/aa" "$enum_root/zz/inner"
touch "$enum_root/aa/f" "$enum_root/topfile" "$enum_root/zz/inner/g"
make_find_shim "$enum_root"
rc=0
PATH="$find_shim_dir:$PATH" bash "$HELPER" "$enum_root" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "find failure (root): expected non-zero exit, got 0"; fi
if ! grep -qF "failed to enumerate: $enum_root" "$TMP_ROOT/err"; then fail "find failure (root): failed root not named on stderr"; fi
if [ ! -e "$enum_root/aa/f" ] || [ ! -e "$enum_root/topfile" ] || [ ! -e "$enum_root/zz/inner/g" ]; then fail "find failure (root): entries were swept despite the failed enumeration"; fi

# Case 2: enumerating zz/ fails — non-zero exit and zz named on
# stderr even though the top-level sweep still ran (the sibling is
# deleted, zz contents remain).
enum_zz="$TMP_ROOT/enumzz"
mkdir -p "$enum_zz/aa" "$enum_zz/zz"
touch "$enum_zz/aa/f" "$enum_zz/zz/keepme"
make_find_shim "$enum_zz/zz"
rc=0
PATH="$find_shim_dir:$PATH" bash "$HELPER" "$enum_zz" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "find failure (zz): expected non-zero exit, got 0"; fi
if ! grep -qF "failed to enumerate: $enum_zz/zz" "$TMP_ROOT/err"; then fail "find failure (zz): failed zz not named on stderr"; fi
if [ -e "$enum_zz/aa" ]; then fail "find failure (zz): top-level sweep did not run"; fi
if [ ! -e "$enum_zz/zz/keepme" ]; then fail "find failure (zz): zz contents were removed anyway"; fi

# Sweep-run enumeration failure (#2189): the probe-then-repeat form
# reads only the probe's status, so a failure that strikes only the
# run feeding the delete loop (per-root invocation counting: probe
# succeeds, sweep fails) used to exit 0 on a partial sweep. The
# shim below counts invocations per start path in $FIND_SHIM_STATE
# and fails the second invocation for the path named by
# $FIND_SHIM_FAIL_SECOND.
sweep_shim_dir="$TMP_ROOT/find-sweep-shim"
mkdir -p "$sweep_shim_dir"
cat > "$sweep_shim_dir/find" <<SHIM_EOF
#!/bin/sh
count_file="\$FIND_SHIM_STATE/\$(printf '%s' "\$1" | tr '/' '_')"
count=0
if [ -f "\$count_file" ]; then count=\$(cat "\$count_file"); fi
count=\$((count + 1))
printf '%s\n' "\$count" > "\$count_file"
if [ "\$1" = "\$FIND_SHIM_FAIL_SECOND" ] && [ "\$count" -eq 2 ]; then
  echo "find: \$1: Permission denied (shimmed sweep failure)" >&2
  exit 1
fi
exec $real_find "\$@"
SHIM_EOF
chmod +x "$sweep_shim_dir/find"

# Case 3: the root sweep enumeration fails after a successful probe
# — non-zero exit, the root named on stderr, and the top-level
# entries the failed enumeration would have fed left in place.
sweepfail_root="$TMP_ROOT/sweepfailfolders"
mkdir -p "$sweepfail_root/aa" "$sweepfail_root/zz/inner"
touch "$sweepfail_root/aa/f" "$sweepfail_root/topfile" "$sweepfail_root/zz/inner/g"
mkdir -p "$TMP_ROOT/sweep-counts-root"
rc=0
PATH="$sweep_shim_dir:$PATH" FIND_SHIM_STATE="$TMP_ROOT/sweep-counts-root" FIND_SHIM_FAIL_SECOND="$sweepfail_root" bash "$HELPER" "$sweepfail_root" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "sweep find failure (root): expected non-zero exit, got 0"; fi
if ! grep -qF "failed to enumerate: $sweepfail_root" "$TMP_ROOT/err"; then fail "sweep find failure (root): failed root not named on stderr"; fi
if [ ! -e "$sweepfail_root/aa/f" ] || [ ! -e "$sweepfail_root/topfile" ]; then fail "sweep find failure (root): top-level entries were swept despite the failed sweep enumeration"; fi

# Case 4: the zz sweep enumeration fails after a successful probe —
# non-zero exit and zz named on stderr; the top-level sweep still
# ran, zz contents remain.
sweepfail_zz="$TMP_ROOT/sweepfailzz"
mkdir -p "$sweepfail_zz/aa" "$sweepfail_zz/zz"
touch "$sweepfail_zz/aa/f" "$sweepfail_zz/zz/keepme"
mkdir -p "$TMP_ROOT/sweep-counts-zz"
rc=0
PATH="$sweep_shim_dir:$PATH" FIND_SHIM_STATE="$TMP_ROOT/sweep-counts-zz" FIND_SHIM_FAIL_SECOND="$sweepfail_zz/zz" bash "$HELPER" "$sweepfail_zz" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "sweep find failure (zz): expected non-zero exit, got 0"; fi
if ! grep -qF "failed to enumerate: $sweepfail_zz/zz" "$TMP_ROOT/err"; then fail "sweep find failure (zz): failed zz not named on stderr"; fi
if [ -e "$sweepfail_zz/aa" ]; then fail "sweep find failure (zz): top-level sweep did not run"; fi
if [ ! -e "$sweepfail_zz/zz/keepme" ]; then fail "sweep find failure (zz): zz contents were removed anyway"; fi

# TMPDIR inside the swept root (Codex P1 on PR #1322): on the real
# macOS layout the caller's TMPDIR lives under a top-level entry of
# the root, so any enumeration state the script stores via mktemp
# there is deleted by its own first pass and the zz pass then fails
# spuriously. The sweep must not depend on TMPDIR at all: with
# TMPDIR pointed inside the root, a normal sweep still exits 0 and
# clears zz.
tmpdir_root="$TMP_ROOT/tmpdirfolders"
mkdir -p "$tmpdir_root/aa/user/T" "$tmpdir_root/zz"
touch "$tmpdir_root/aa/user/T/scratch" "$tmpdir_root/zz/keepme"
rc=0
TMPDIR="$tmpdir_root/aa/user/T" bash "$HELPER" "$tmpdir_root" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -ne 0 ]; then fail "TMPDIR inside root: expected exit 0, got $rc"; fi
if [ -e "$tmpdir_root/aa" ]; then fail "TMPDIR inside root: top-level entries were not swept"; fi
if [ -e "$tmpdir_root/zz/keepme" ]; then fail "TMPDIR inside root: zz contents were not swept"; fi

# Bash 3.2 failure accounting (#1896): macOS's stock bash has no
# Bash 4.2+ pipeline option to keep a piped while loop in the
# current shell, so a helper that counts failures inside pipeline
# loops loses every count there and exits 0. Two guards:
# (a) the helper must not reference that option at all — the
# accounting construct has to be one every Bash version runs in
# the parent shell (process substitution, per the helper header);
# (b) behavior under a simulated 3.2 shell, where setting that
# option is a silent no-op (a BASH_ENV function shadowing the
# shopt builtin reproduces exactly that state on a modern bash):
# the deletion-failure and enumeration-failure cases above must
# behave identically — non-zero exit, failure named on stderr.
if grep -q 'lastpipe' "$HELPER"; then
  fail "bash 3.2: helper still references lastpipe (failure accounting would be lost on macOS stock bash)"
fi
bash32_env="$TMP_ROOT/bash32-env.sh"
cat > "$bash32_env" <<'BASH32_EOF'
shopt() { return 0; }
BASH32_EOF

fail_root32="$TMP_ROOT/failfolders32"
mkdir -p "$fail_root32/aa" "$fail_root32/zz"
touch "$fail_root32/aa/file" "$fail_root32/zz/file2"
rc=0
PATH="$shim_dir:$PATH" BASH_ENV="$bash32_env" bash "$HELPER" "$fail_root32" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "bash 3.2 rm failure: expected non-zero exit, got 0"; fi
if ! grep -qF "$fail_root32/aa" "$TMP_ROOT/err"; then fail "bash 3.2 rm failure: failed entry not named on stderr"; fi
if [ ! -e "$fail_root32/aa/file" ]; then fail "bash 3.2 rm failure: shimmed entry was removed anyway"; fi
if [ -e "$fail_root32/zz/file2" ]; then fail "bash 3.2 rm failure: zz contents were not swept after the failure"; fi

enum_root32="$TMP_ROOT/enumfolders32"
mkdir -p "$enum_root32/aa" "$enum_root32/zz/inner"
touch "$enum_root32/aa/f" "$enum_root32/topfile" "$enum_root32/zz/inner/g"
make_find_shim "$enum_root32"
rc=0
PATH="$find_shim_dir:$PATH" BASH_ENV="$bash32_env" bash "$HELPER" "$enum_root32" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "bash 3.2 find failure (root): expected non-zero exit, got 0"; fi
if ! grep -qF "failed to enumerate: $enum_root32" "$TMP_ROOT/err"; then fail "bash 3.2 find failure (root): failed root not named on stderr"; fi
if [ ! -e "$enum_root32/aa/f" ] || [ ! -e "$enum_root32/topfile" ] || [ ! -e "$enum_root32/zz/inner/g" ]; then fail "bash 3.2 find failure (root): entries were swept despite the failed enumeration"; fi

sweepfail_root32="$TMP_ROOT/sweepfailfolders32"
mkdir -p "$sweepfail_root32/aa" "$sweepfail_root32/zz/inner"
touch "$sweepfail_root32/aa/f" "$sweepfail_root32/topfile" "$sweepfail_root32/zz/inner/g"
mkdir -p "$TMP_ROOT/sweep-counts-root32"
rc=0
PATH="$sweep_shim_dir:$PATH" FIND_SHIM_STATE="$TMP_ROOT/sweep-counts-root32" FIND_SHIM_FAIL_SECOND="$sweepfail_root32" BASH_ENV="$bash32_env" bash "$HELPER" "$sweepfail_root32" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "bash 3.2 sweep find failure (root): expected non-zero exit, got 0"; fi
if ! grep -qF "failed to enumerate: $sweepfail_root32" "$TMP_ROOT/err"; then fail "bash 3.2 sweep find failure (root): failed root not named on stderr"; fi
if [ ! -e "$sweepfail_root32/aa/f" ] || [ ! -e "$sweepfail_root32/topfile" ]; then fail "bash 3.2 sweep find failure (root): top-level entries were swept despite the failed sweep enumeration"; fi

# And the plain success case under the simulated 3.2 shell.
ok_root32="$TMP_ROOT/okfolders32"
mkdir -p "$ok_root32/aa" "$ok_root32/zz/sub"
touch "$ok_root32/aa/file1" "$ok_root32/zz/file2"
rc=0
BASH_ENV="$bash32_env" bash "$HELPER" "$ok_root32" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -ne 0 ]; then fail "bash 3.2 success sweep: expected exit 0, got $rc"; fi
if [ -e "$ok_root32/aa" ] || [ -e "$ok_root32/zz/file2" ] || [ ! -d "$ok_root32/zz" ]; then fail "bash 3.2 success sweep: sweep incomplete"; fi

# Symlinked zz (#2712): the link is removed, its target outside the
# root is never emptied.
link_root="$TMP_ROOT/linkfolders"; outside="$TMP_ROOT/outside"
mkdir -p "$link_root/aa" "$outside"
touch "$outside/keep-me" "$link_root/aa/file1"
ln -s "$outside" "$link_root/zz"
rc=0
bash "$HELPER" "$link_root" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -ne 0 ]; then fail "symlinked zz: expected exit 0, got $rc: $(cat "$TMP_ROOT/err")"; fi
if [ ! -e "$outside/keep-me" ]; then fail "symlinked zz: target contents were deleted"; fi
if [ -L "$link_root/zz" ] || [ -e "$link_root/zz" ]; then fail "symlinked zz: link was kept"; fi
if [ -e "$link_root/aa" ]; then fail "symlinked zz: non-zz entries were not swept"; fi

# Regular-file zz (#2837): not the zz directory -- removed like any
# other top-level entry, not kept behind an exit-0 sweep.
filezz_root="$TMP_ROOT/filezzfolders"
mkdir -p "$filezz_root/aa"
touch "$filezz_root/aa/file1" "$filezz_root/zz"
rc=0
bash "$HELPER" "$filezz_root" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -ne 0 ]; then fail "regular-file zz: expected exit 0, got $rc: $(cat "$TMP_ROOT/err")"; fi
if [ -e "$filezz_root/zz" ]; then fail "regular-file zz: file was kept"; fi
if [ -e "$filezz_root/aa" ]; then fail "regular-file zz: non-zz entries were not swept"; fi

# Symlinked root (#2742): refused by name, target never emptied,
# link left intact.
linkroot_target="$TMP_ROOT/linkroot-target"
mkdir -p "$linkroot_target/zz"
touch "$linkroot_target/keep-me" "$linkroot_target/zz/keep-me-too"
ln -s "$linkroot_target" "$TMP_ROOT/linkroot"
rc=0
bash "$HELPER" "$TMP_ROOT/linkroot" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "symlinked root: expected non-zero exit, got 0"; fi
if ! grep -qF "refusing to sweep symlinked root: $TMP_ROOT/linkroot" "$TMP_ROOT/err"; then fail "symlinked root: refusal not named on stderr"; fi
if [ ! -e "$linkroot_target/keep-me" ] || [ ! -e "$linkroot_target/zz/keep-me-too" ]; then fail "symlinked root: target contents were deleted"; fi
if [ ! -L "$TMP_ROOT/linkroot" ]; then fail "symlinked root: link was removed"; fi

# Filesystem root (#2767): "/" (or a path resolving to it) is not a
# var/folders root -- sweeping it would rm -rf every top-level entry
# except zz. Refused by name, non-zero, before any deletion. The
# refusal is checked against the real "/" only for the message and
# exit code; nothing is deleted because the guard runs first.
rc=0
bash "$HELPER" / >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "filesystem root: expected non-zero exit, got 0"; fi
if ! grep -qF "refusing to sweep filesystem root: /" "$TMP_ROOT/err"; then fail "filesystem root: refusal not named on stderr"; fi
# A ".." path that resolves to "/" is refused too. Only invoke it
# when it really resolves to "/" -- invoking a non-root ancestor
# would sweep that ancestor.
dotdot="$TMP_ROOT"
while [ "$(cd "$dotdot/.." && pwd -P)" != "/" ]; do dotdot="$dotdot/.."; done
dotdot="$dotdot/.."
rc=0
bash "$HELPER" "$dotdot" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
if [ "$rc" -eq 0 ]; then fail "filesystem root via ..: expected non-zero exit, got 0"; fi
if ! grep -qF "refusing to sweep filesystem root:" "$TMP_ROOT/err"; then fail "filesystem root via ..: refusal not named on stderr"; fi

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "PASS: /private/var/folders cleaning logic verified successfully."
harness_summary

