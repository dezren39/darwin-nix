#!/usr/bin/env bash
# Regression test for opencode-tmp-guard (#453).
#
# #453: the guard embedded in opencode-tmp-guard.nix scanned for repos
# with `find "$T" -maxdepth 4`, so a worktree's .git pointer file in a
# nested layout and any repo at depth >= 5 never had its .git metadata
# refreshed -- exactly the files macOS dirhelper sweeps first (#377).
# And a regular file at $TMPDIR/opencode matched none of the
# link-maintenance branches, so every run was a silent no-op.
#
# This test extracts the REAL guard script from opencode-tmp-guard.nix
# (unescaping the nix ''${...} sequences), strips the absolute macOS
# tool paths so tools resolve from PATH, stubs `getconf` to point
# DARWIN_USER_TEMP_DIR at a fixture tree, and drives the real script:
#   direct repo:   $T/repo/.git/HEAD                       -> refreshed
#   worktree ptr:  $T/work/repo/.worktrees/wt1/.git (file) -> refreshed
#   deep repo:     $T/a/b/c/deeprepo/.git/HEAD             -> refreshed
#   node_modules:  $T/nmhost/node_modules/dep/.git/HEAD    -> NOT refreshed (pruned)
#   regular file:  $T/opencode is a regular file           -> WARN logged, file kept
#   missing link:  $T/opencode absent                      -> symlink created
#   recreated dir: $T/opencode is a real directory again   -> contents folded
#                  into the durable directory, a clashing entry kept as
#                  <name>.from-tmpdir-<stamp>, then relinked (#1456)
#   wrong target:  $T/opencode symlinks elsewhere          -> WARN naming the
#                  actual target, link left in place (#1456)
#   working files: $T/wrepo has recent ordinary files plus nested
#                  node_modules trees (#1843)               -> ordinary files
#                  refreshed, node_modules entries NOT refreshed; a repo
#                  whose only recent files are inside node_modules is not
#                  counted as changed by the freshness probe
#   discovery err: the repo-discovery find fails (#2042)    -> WARN naming
#                  the scan root, and no clean refresh is reported
#   touch error:   a repo's .git metadata refresh fails
#                  (#2042)                                  -> WARN naming
#                  the repo, the repo is not counted as refreshed, and
#                  the run reports protection is incomplete
#   working error: a repo's working-files refresh fails
#                  (#2282)                                  -> WARN naming
#                  the repo, the repo is not counted in working files, and
#                  the run reports protection is incomplete
#   probe error:   the working-file freshness probe find
#                  fails (#2288)                            -> WARN naming
#                  the repo, the repo is not counted as changed, and the
#                  run reports protection is incomplete
#
# Run: bash opencode-tmp-guard.test.sh (exit 0 = all passed)
set -u

cd "$(dirname "$0")" || exit 1
failures=0

check() { # $1 name, $2 condition-result (0 = pass)
  if [ "$2" -eq 0 ]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1"
    failures=$((failures + 1))
  fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Extract the guard script body from the nix module.
python3 - "$work/guard.sh" <<'PYEOF'
import re, sys
src = open("opencode-tmp-guard.nix").read()
m = re.search(r'writeShellScript "opencode-tmp-guard" +\'\'\n(.*?)\n  \'\'', src, re.S)
if not m:
    sys.exit("could not extract guard script from opencode-tmp-guard.nix")
body = m.group(1).replace("''${", "${")
# Nix indented strings strip the common leading indentation from every
# line; the built script is de-indented (its heredoc delimiters sit at
# column 0), so extraction must do the same.
lines = body.split("\n")
indent = min(len(l) - len(l.lstrip(" ")) for l in lines if l.strip())
body = "\n".join(l[indent:] if l.startswith(" " * indent) else l for l in lines)
body = body.replace("/usr/bin/", "").replace("/bin/", "")
open(sys.argv[1], "w").write(body + "\n")
PYEOF
[ -s "$work/guard.sh" ]; check "453 guard script extracted from the nix module" $?
grep -q "maxdepth" "$work/guard.sh"; [ $? -ne 0 ]; check "453 repo scan has no depth cap" $?

# Stub getconf: DARWIN_USER_TEMP_DIR -> $GUARD_TEST_T.
mkdir -p "$work/bin"
cat > "$work/bin/getconf" <<'EOF'
#!/bin/sh
if [ "$1" = "DARWIN_USER_TEMP_DIR" ]; then printf '%s\n' "$GUARD_TEST_T"; exit 0; fi
exit 1
EOF
chmod +x "$work/bin/getconf"

OLD_T=202001010000 # atime far past dirhelper's 3-day window

seed_gitdir() { # $1 = .git directory; seeds a HEAD with an old atime
  mkdir -p "$1"
  printf 'ref: refs/heads/main\n' > "$1/HEAD"
  touch -a -t $OLD_T "$1/HEAD"
}

refreshed() { # $1 = file; 0 if its atime is newer than the reference marker
  [ -n "$(find "$1" -anewer "$work/ref" 2>/dev/null)" ]
}

run_guard() { # $1 = T dir, $2 = HOME dir, $3 = output file; prints exit code
  GUARD_TEST_T="$1" HOME="$2" PATH="$work/bin:$PATH" bash "$work/guard.sh" > "$3" 2>&1
  echo $?
}

# --- Scenario 1: repo scan depths + missing link -------------------
T1="$work/T1"
HOME1="$work/home1"
mkdir -p "$T1" "$HOME1"
seed_gitdir "$T1/repo/.git"
mkdir -p "$T1/work/repo/.worktrees/wt1"
printf 'gitdir: %s\n' "$T1/work/repo/.git/worktrees/wt1" > "$T1/work/repo/.worktrees/wt1/.git"
touch -a -t $OLD_T "$T1/work/repo/.worktrees/wt1/.git"
seed_gitdir "$T1/a/b/c/deeprepo/.git"
seed_gitdir "$T1/nmhost/node_modules/dep/.git"
touch "$work/ref"

rc=$(run_guard "$T1" "$HOME1" "$work/out1")
[ "$rc" -eq 0 ]; check "453 scan run exits 0" $?
[ -L "$T1/opencode" ]; check "453 missing link: symlink created" $?
[ "$(readlink "$T1/opencode")" = "$HOME1/.local/share/opencode/tmp/opencode" ]
check "453 missing link: symlink points at the durable directory" $?
refreshed "$T1/repo/.git/HEAD"; check "453 direct repo .git refreshed" $?
refreshed "$T1/work/repo/.worktrees/wt1/.git"; check "453 worktree pointer file refreshed" $?
refreshed "$T1/a/b/c/deeprepo/.git/HEAD"; check "453 deep repo (depth 5) .git refreshed" $?
refreshed "$T1/nmhost/node_modules/dep/.git/HEAD"; [ $? -ne 0 ]
check "453 node_modules .git NOT refreshed (pruned)" $?
grep -q "refreshed .git metadata in 3 repo(s)" "$work/out1"
check "453 scan run reports exactly the 3 real repos" $?

# --- Scenario 2: regular file at $TMPDIR/opencode ------------------
T2="$work/T2"
HOME2="$work/home2"
mkdir -p "$T2" "$HOME2"
printf 'user data, not a directory\n' > "$T2/opencode"

rc=$(run_guard "$T2" "$HOME2" "$work/out2")
[ "$rc" -eq 0 ]; check "453 regular-file run exits 0" $?
grep -q "WARN" "$work/out2"; check "453 regular file: WARN logged" $?
grep -q "$T2/opencode" "$work/out2"; check "453 regular file: WARN names the path" $?
[ ! -L "$T2/opencode" ] && [ "$(cat "$T2/opencode")" = "user data, not a directory" ]
check "453 regular file: left in place, content untouched" $?

# --- Scenario 3: recreated real directory is folded (#1456) --------
# The fold is the guard's only data-moving branch (opencode-tmp-guard.nix:
# a real directory at $TMPDIR/opencode has every entry moved into the
# durable directory, clashes preserved under a .from-tmpdir-<stamp> name,
# then the path is relinked). #453 pinned the scan, the missing link and
# the regular file; the fold itself was driven by nothing.
T3="$work/T3"
HOME3="$work/home3"
D3="$HOME3/.local/share/opencode/tmp/opencode"
mkdir -p "$T3/opencode/sub" "$D3"
printf 'durable clash\n' > "$D3/clash.txt"
printf 'incoming clash\n' > "$T3/opencode/clash.txt"
printf 'unique\n' > "$T3/opencode/unique.txt"
printf 'hidden\n' > "$T3/opencode/.hiddenfile"
printf 'nested\n' > "$T3/opencode/sub/nested.txt"

rc=$(run_guard "$T3" "$HOME3" "$work/out3")
[ "$rc" -eq 0 ]; check "1456 fold run exits 0" $?
[ -L "$T3/opencode" ]; check "1456 fold: recreated directory relinked as a symlink" $?
[ "$(readlink "$T3/opencode")" = "$D3" ]
check "1456 fold: symlink points at the durable directory" $?
grep -q "relinked" "$work/out3"; check "1456 fold: relink logged" $?
[ "$(cat "$D3/clash.txt")" = "durable clash" ]
check "1456 fold: durable clash copy untouched" $?
folded=$(echo "$D3"/clash.txt.from-tmpdir-*)
[ -f "$folded" ] && [ "$(cat "$folded")" = "incoming clash" ]
check "1456 fold: incoming clash preserved as .from-tmpdir-<stamp>" $?
[ "$(cat "$D3/unique.txt")" = "unique" ]; check "1456 fold: plain entry folded" $?
[ "$(cat "$D3/.hiddenfile")" = "hidden" ]; check "1456 fold: dotfile folded" $?
[ "$(cat "$D3/sub/nested.txt")" = "nested" ]; check "1456 fold: nested directory folded" $?

# --- Scenario 4: wrong-target symlink is left alone (#1456) --------
T4="$work/T4"
HOME4="$work/home4"
mkdir -p "$T4/elsewhere" "$HOME4"
ln -s "$T4/elsewhere" "$T4/opencode"

rc=$(run_guard "$T4" "$HOME4" "$work/out4")
[ "$rc" -eq 0 ]; check "1456 wrong-target run exits 0" $?
grep -q "WARN" "$work/out4"; check "1456 wrong target: WARN logged" $?
grep -q "points at $T4/elsewhere, not" "$work/out4"
check "1456 wrong target: WARN names the actual target" $?
[ "$(readlink "$T4/opencode")" = "$T4/elsewhere" ]
check "1456 wrong target: symlink left in place" $?

# --- Scenario 5: working-file refresh prunes node_modules (#1843) --
# The repo-discovery scan prunes node_modules, but the working-file
# freshness probe (-mtime -14) and the atime-refresh touch pass did
# not, so dependency trees were walked and kept alive every run.
T5="$work/T5"
HOME5="$work/home5"
mkdir -p "$T5/wrepo/node_modules/pkg/deep" "$T5/wrepo/sub/node_modules/lib" "$T5/wrepo/sub" \
  "$T5/nmrepo/node_modules/pkg" "$HOME5"
seed_gitdir "$T5/wrepo/.git"
printf 'app\n' > "$T5/wrepo/app.js"
printf 'dep\n' > "$T5/wrepo/node_modules/pkg/deep/index.js"
printf 'nested dep\n' > "$T5/wrepo/sub/node_modules/lib/x.js"
printf 'ordinary nested\n' > "$T5/wrepo/sub/ordinary.js"
for f in "$T5/wrepo/app.js" "$T5/wrepo/node_modules/pkg/deep/index.js" \
  "$T5/wrepo/sub/node_modules/lib/x.js" "$T5/wrepo/sub/ordinary.js"; do
  touch -a -t $OLD_T "$f"
done
# nmrepo: only its node_modules file is recent; everything else is old
# in both atime and mtime, so a pruning probe finds nothing recent.
seed_gitdir "$T5/nmrepo/.git"
printf 'stale\n' > "$T5/nmrepo/stale.js"
printf 'dep\n' > "$T5/nmrepo/node_modules/pkg/index.js"
touch -a -m -t $OLD_T "$T5/nmrepo/.git/HEAD" "$T5/nmrepo/stale.js"
touch -m -t $OLD_T "$T5/nmrepo" "$T5/nmrepo/.git"
touch -a -t $OLD_T "$T5/nmrepo/node_modules/pkg/index.js"
touch "$work/ref5"

rc=$(GUARD_TEST_T="$T5" HOME="$HOME5" PATH="$work/bin:$PATH" bash "$work/guard.sh" > "$work/out5" 2>&1; echo $?)
[ "$rc" -eq 0 ]; check "1843 working-file run exits 0" $?
refreshed5() { # $1 = file; 0 if its atime is newer than the scenario-5 marker
  [ -n "$(find "$1" -anewer "$work/ref5" 2>/dev/null)" ]
}
refreshed5 "$T5/wrepo/app.js"; check "1843 recent ordinary working file refreshed" $?
refreshed5 "$T5/wrepo/sub/ordinary.js"; check "1843 nested ordinary working file refreshed" $?
refreshed5 "$T5/wrepo/node_modules/pkg/deep/index.js"; [ $? -ne 0 ]
check "1843 node_modules file NOT refreshed by the touch pass" $?
refreshed5 "$T5/wrepo/sub/node_modules/lib/x.js"; [ $? -ne 0 ]
check "1843 nested node_modules file NOT refreshed by the touch pass" $?
refreshed5 "$T5/nmrepo/stale.js"; [ $? -ne 0 ]
check "1843 probe prunes node_modules: repo recent only in node_modules NOT refreshed" $?
refreshed5 "$T5/nmrepo/node_modules/pkg/index.js"; [ $? -ne 0 ]
check "1843 node_modules-only repo: dependency file NOT refreshed" $?
grep -q "working files in 1 (changed <14d)" "$work/out5"
check "1843 run reports exactly 1 repo with recent working files" $?

# --- Scenario 6: discovery failure is visible (#2042) ---------------
# The discovery find's exit status was never checked and its stderr was
# discarded, so a traversal error produced a partial or empty repo list
# that the run then reported as a clean no-op.
T6="$work/T6"
HOME6="$work/home6"
mkdir -p "$T6" "$HOME6" "$work/bin6"
cat > "$work/bin6/find" <<'EOF'
#!/bin/sh
# Fail only the repository-discovery scan (the find over the temp root
# that prints .git paths); delegate everything else to the real find.
if [ "$1" = "$GUARD_TEST_T" ]; then
  case " $* " in
    *" -name .git -prune -print"*) exit 1 ;;
  esac
fi
exec "$REAL_FIND" "$@"
EOF
chmod +x "$work/bin6/find"

rc=$(REAL_FIND=$(command -v find) GUARD_TEST_T="$T6" HOME="$HOME6" PATH="$work/bin6:$work/bin:$PATH" bash "$work/guard.sh" > "$work/out6" 2>&1; echo $?)
[ "$rc" -eq 0 ]; check "2042 discovery-failure run still completes (exit 0)" $?
grep -q "WARN" "$work/out6"; check "2042 discovery failure: WARN logged" $?
grep -q "discovery under $T6 failed" "$work/out6"
check "2042 discovery failure: WARN names the scan root" $?
grep -q "refreshed .git metadata in" "$work/out6"; [ $? -ne 0 ]
check "2042 discovery failure: run does not report a clean refresh" $?

# --- Scenario 7: metadata-touch failure is visible (#2042) ----------
# The per-repo refresh counted every repo as refreshed whether or not
# its find/touch pass succeeded, and discarded the error.
T7="$work/T7"
HOME7="$work/home7"
mkdir -p "$T7" "$HOME7" "$work/bin7"
seed_gitdir "$T7/repo/.git"
# Age the repo in mtime as well as atime: the working-file pass walks
# the whole repo tree (.git included), so a recently-modified repo
# would have its metadata refreshed by that pass and mask the failure
# this scenario injects into the metadata pass.
touch -a -m -t $OLD_T "$T7/repo/.git/HEAD" "$T7/repo/.git" "$T7/repo"
cat > "$work/bin7/find" <<'EOF'
#!/bin/sh
# Fail only the .git metadata refresh pass (find rooted at a .git
# path); delegate discovery and the working-file passes.
case "$1" in
  */.git) exit 1 ;;
esac
exec "$REAL_FIND" "$@"
EOF
chmod +x "$work/bin7/find"
touch "$work/ref7"

rc=$(REAL_FIND=$(command -v find) GUARD_TEST_T="$T7" HOME="$HOME7" PATH="$work/bin7:$work/bin:$PATH" bash "$work/guard.sh" > "$work/out7" 2>&1; echo $?)
[ "$rc" -eq 0 ]; check "2042 touch-failure run still completes (exit 0)" $?
grep -q "WARN" "$work/out7"; check "2042 touch failure: WARN logged" $?
grep -q "metadata refresh failed for $T7/repo/.git" "$work/out7"
check "2042 touch failure: WARN names the repo" $?
grep -q "refreshed .git metadata in 1 repo(s)" "$work/out7"; [ $? -ne 0 ]
check "2042 touch failure: failed repo not counted as refreshed" $?
grep -q "protection is incomplete" "$work/out7"
check "2042 touch failure: run reports protection incomplete" $?
[ -n "$(find "$T7/repo/.git/HEAD" -anewer "$work/ref7" 2>/dev/null)" ]; [ $? -ne 0 ]
check "2042 touch failure: .git metadata indeed not refreshed" $?

# --- Scenario 8: working-files refresh failure is visible (#2282) ---
# The working-files loop counted every recently-changed repo as
# refreshed whether or not its find/touch pass succeeded, and discarded
# the error -- the metadata loop above it (#2042 scenario 7) checks.
T8="$work/T8"
HOME8="$work/home8"
mkdir -p "$T8" "$HOME8" "$work/bin8"
seed_gitdir "$T8/repo/.git"
printf 'recent\n' > "$T8/repo/app.js"
touch -a -t $OLD_T "$T8/repo/app.js"
cat > "$work/bin8/find" <<'EOF'
#!/bin/sh
# Fail only the working-files refresh pass (the one find shape that
# combines -prune with -exec); delegate discovery, the freshness probe
# (-prune, no -exec) and the metadata pass (-exec, no -prune).
case " $* " in
  *" -prune "*" -exec "*) exit 1 ;;
esac
exec "$REAL_FIND" "$@"
EOF
chmod +x "$work/bin8/find"
touch "$work/ref8"

rc=$(REAL_FIND=$(command -v find) GUARD_TEST_T="$T8" HOME="$HOME8" PATH="$work/bin8:$work/bin:$PATH" bash "$work/guard.sh" > "$work/out8" 2>&1; echo $?)
[ "$rc" -eq 0 ]; check "2282 working-failure run still completes (exit 0)" $?
grep -q "WARN" "$work/out8"; check "2282 working failure: WARN logged" $?
grep -q "working-files refresh failed for $T8/repo" "$work/out8"
check "2282 working failure: WARN names the repo" $?
grep -q "working files in 0 (changed <14d)" "$work/out8"
check "2282 working failure: failed repo not counted in working files" $?
grep -q "working files in 1" "$work/out8"; [ $? -ne 0 ]
check "2282 working failure: run does not claim 1 refreshed repo" $?
grep -q "protection is incomplete" "$work/out8"
check "2282 working failure: run reports protection incomplete" $?
[ -n "$(find "$T8/repo/app.js" -anewer "$work/ref8" 2>/dev/null)" ]; [ $? -ne 0 ]
check "2282 working failure: working file indeed not refreshed" $?

# --- Scenario 9: freshness-probe failure is visible (#2288) ---------
# The 14-day change probe discarded find's stderr, ignored its exit
# status, and piped through head -1, so a failed scan produced empty
# output that read as "nothing changed in 14 days": the repo was
# silently skipped -- no WARN, no counter, a clean success summary.
T9="$work/T9"
HOME9="$work/home9"
mkdir -p "$T9" "$HOME9" "$work/bin9"
seed_gitdir "$T9/repo/.git"
printf 'recent work\n' > "$T9/repo/app.js"
# Recent in mtime (a working probe would count the repo as changed)
# but old in atime, so a working-file refresh would be observable.
touch -a -t $OLD_T "$T9/repo/app.js"
cat > "$work/bin9/find" <<'EOF'
#!/bin/sh
# Fail only the working-file freshness probe (the -mtime -14 scan);
# delegate discovery, the metadata pass, and the refresh pass.
case " $* " in
  *" -mtime -14 "*) echo "find: stub: I/O error" >&2; exit 1 ;;
esac
exec "$REAL_FIND" "$@"
EOF
chmod +x "$work/bin9/find"
touch "$work/ref9"

rc=$(REAL_FIND=$(command -v find) GUARD_TEST_T="$T9" HOME="$HOME9" PATH="$work/bin9:$work/bin:$PATH" bash "$work/guard.sh" > "$work/out9" 2>&1; echo $?)
[ "$rc" -eq 0 ]; check "2288 probe-failure run still completes (exit 0)" $?
grep -q "WARN" "$work/out9"; check "2288 probe failure: WARN logged" $?
grep -q "freshness probe failed for $T9/repo" "$work/out9"
check "2288 probe failure: WARN names the repo" $?
grep -q "working files in 0 (changed <14d)" "$work/out9"
check "2288 probe failure: repo not counted as changed" $?
grep -q "protection is incomplete" "$work/out9"
check "2288 probe failure: run reports protection incomplete" $?
[ -n "$(find "$T9/repo/app.js" -anewer "$work/ref9" 2>/dev/null)" ]; [ $? -ne 0 ]
check "2288 probe failure: working files indeed not refreshed" $?


if [ "$failures" -gt 0 ]; then
  echo "FAILURES: $failures"
  exit 1
fi
echo "ALL PASS"
