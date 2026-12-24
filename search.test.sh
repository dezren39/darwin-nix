#!/usr/bin/env bash
# Tests for search.sh (#983):
#   PR #959 fixed #957 — a failed `brew list --cask` used to be hidden
#   by process substitutions (status invisible, stderr discarded), so
#   brew breakage looked like "no casks installed" and every app was
#   reported as not brew-installed with exit 0. The fix captures the
#   list once with its status checked and exits 1 naming the step —
#   but shipped with no test suite and no flake check; its only
#   verification was a one-off manual stub-brew run.
# This drives the REAL search.sh with a stub brew and scratch app
# dirs, and pins:
#   * failing `brew list` -> exit 1, the step named on stderr, and
#     no findings reported;
#   * missing brew -> the same exit-1 path;
#   * working brew -> only apps not in the cask list are reported;
#   * empty successful list -> all apps reported, exit 0;
#   * `brew list` runs exactly once per invocation (the stub logs
#     every call; no per-app `brew search` runs at all (#1617): the similar-packages
#     block shelled out per reported app and discarded its result, so it
#     was removed -- the stub has no search branch and errors on one,
#     a scenario below counts search calls in the stub log, and the
#     working scenario pins the reported output byte-for-byte);
#   * an unknown argument -> exit 2 naming it, usage on stderr, and
#     no brew call at all; --help -> usage, exit 0, no brew call (#1158);
#   * a missing first-leg directory -> a "does not exist" notice,
#     exit 0, no raw find error, and the ~/Applications leg still runs (#1255);
#   * cask app artifacts, not tokens, decide what is managed (#1779):
#     `iterm2` manages iTerm.app, a multi-artifact cask manages every
#     artifact, a `target` rename manages the target bundle (not the
#     source name), an unrelated app is still reported, and a failed
#     or unparseable `brew info` exits 1 naming the step with no
#     findings -- enumeration failures are never a silent inventory;
#   * membership is exact whole-name equality (#1898): an unmanaged
#     app whose name is a token subsequence of a managed multi-word
#     bundle (Google Chrome vs managed Google Chrome Canary;
#     Visual Studio Code vs managed Visual Studio Code - Insiders)
#     is still reported, while the managed bundles are not;
#   * an artifact bundle name containing the old artifact-list
#     delimiter is preserved whole (#1875): Odd|Name.app is
#     brew-managed and not reported, an unrelated app still is,
#     and `brew info` still runs exactly once.
# The first leg's /Applications is redirected with the script's
# SEARCH_APPLICATIONS_DIR seam (#983); the second leg uses the
# scratch HOME's ~/Applications. Stubs use #!/bin/sh: the nix build
# sandbox has no /usr/bin/env.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SELF_DIR/search.sh"

# Shared environment harness (design #1473, #2418 batch 5).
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
check() { # check <description> <command...>
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    echo "ok: $desc"
  else
    fail "$desc"
  fi
}

BIN="$TMP_ROOT/bin"
HOME_DIR="$TMP_ROOT/home"
APPS="$TMP_ROOT/Applications"
mkdir -p "$BIN" "$HOME_DIR/Applications" "$APPS/Foo.app" "$APPS/Bar.app" "$HOME_DIR/Applications/Bar.app"
LOG="$TMP_ROOT/brew.log"
: > "$LOG"

# Equivalent compatibility harness for stock macOS Bash 3.2: mask Bash 4+'s
# mapfile builtin so any use fails immediately. The script must work without
# relying on that builtin for both non-empty and empty cask lists.
MAPFILE_GUARD="$TMP_ROOT/no-mapfile.bash"
cat > "$MAPFILE_GUARD" <<'EOF'
mapfile() {
  echo "mapfile is unavailable in this compatibility harness" >&2
  return 127
}
EOF

cat > "$BIN/brew" <<'EOF'
#!/bin/sh
# brew stub: modes via STUB_BREW_MODE (working|all-managed|empty|failing);
# every invocation is appended to $STUB_BREW_LOG.
echo "$1" >> "$STUB_BREW_LOG"
case "$1" in
  list)
    case "$STUB_BREW_MODE" in
      working) echo "foo" ;;
      all-managed) printf 'foo\nbar\n' ;;
      artifacts) printf 'iterm2\nsuite\n' ;;
      subsequence) printf 'google-chrome-canary\nvisual-studio-code-insiders\n' ;;
      pipe-artifact) printf 'alpha\n' ;;
      info-fail|info-garbage) echo "foo" ;;
      info-partial) printf 'foo\nbar\n' ;;
      info-malformed|info-malformed-target) echo "foo" ;;
      empty) : ;;
      failing) echo "Error: brew is broken" >&2; exit 1 ;;
    esac
    ;;
  info)
    case "$STUB_BREW_MODE" in
      working) printf '%s' '{"casks":[{"token":"foo","artifacts":[{"app":["Foo.app"]}]}]}' ;;
      all-managed) printf '%s' '{"casks":[{"token":"foo","artifacts":[{"app":["Foo.app"]}]},{"token":"bar","artifacts":[{"app":["Bar.app"]}]}]}' ;;
      artifacts) printf '%s' '{"casks":[{"token":"iterm2","artifacts":[{"app":["iTerm.app"]}]},{"token":"suite","artifacts":[{"app":["Multi.app"]},{"app":["Helper.app",{"target":"Renamed Helper.app"}]}]}]}' ;;
      pipe-artifact) printf '%s' '{"casks":[{"token":"alpha","artifacts":[{"app":["Odd|Name.app"]}]}]}' ;;
      subsequence) printf '%s' '{"casks":[{"token":"google-chrome-canary","artifacts":[{"app":["Google Chrome Canary.app"]}]},{"token":"visual-studio-code-insiders","artifacts":[{"app":["Visual Studio Code - Insiders.app"]}]}]}' ;;
      info-fail) echo "Error: brew info is broken" >&2; exit 1 ;;
      info-garbage) printf '%s' 'this is not json' ;;
      info-partial) printf '%s' '{"casks":[{"token":"foo","artifacts":[{"app":["Foo.app"]}]}]}' ;;
      info-malformed) printf '%s' '{"casks":[{"token":"foo","artifacts":"Foo.app"}]}' ;;
      info-malformed-target) printf '%s' '{"casks":[{"token":"foo","artifacts":[{"app":["Foo.app",{"target":"/"}]}]}]}' ;;
      *) echo "brew stub: info must not run in mode $STUB_BREW_MODE" >&2; exit 1 ;;
    esac
    ;;
  *)
    echo "brew stub: unexpected command: $1" >&2
    exit 1
    ;;
esac
exit 0
EOF
chmod +x "$BIN/brew"

RC=0
run_search() { # run_search <mode|missing> — sets RC; out/err under $TMP_ROOT
  local mode="$1"
  : > "$LOG"
  if [ "$mode" = "missing" ]; then
    # no brew stub, and neither test environment (laptop, nix sandbox) has a real brew on PATH
    HOME="$HOME_DIR" BASH_ENV="$MAPFILE_GUARD" SEARCH_APPLICATIONS_DIR="$APPS" STUB_BREW_LOG="$LOG" \
      bash "$SCRIPT" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
  else
    HOME="$HOME_DIR" BASH_ENV="$MAPFILE_GUARD" SEARCH_APPLICATIONS_DIR="$APPS" STUB_BREW_LOG="$LOG" \
      STUB_BREW_MODE="$mode" PATH="$BIN:$PATH" \
      bash "$SCRIPT" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
  fi
  RC=$?
}
expect_rc() { # expect_rc <desc> <want>
  if [ "$RC" -eq "$2" ]; then
    echo "ok: $1 (exit $2)"
  else
    fail "$1 — expected exit $2, got $RC; stderr: $(cat "$TMP_ROOT/err")"
  fi
}
list_calls() { grep -c '^list$' "$LOG" || true; }
info_calls() { grep -c '^info$' "$LOG" || true; }
search_calls() { grep -c '^search$' "$LOG" || true; }

# --- working brew: foo is a cask, bar is not --------------------------------
run_search working
expect_rc "working brew exits 0" 0
check "working brew does not report the cask app (foo)" \
  bash -c "! grep -qx foo '$TMP_ROOT/out'"
check "working brew reports the non-cask app (bar)" \
  grep -qx bar "$TMP_ROOT/out"
check "working brew does not show the empty-result message" \
  bash -c "! grep -qx 'No non-Homebrew apps found.' '$TMP_ROOT/out'"
if [ "$(list_calls)" = "1" ]; then
  echo "ok: brew list ran exactly once (working)"
else
  fail "brew list ran exactly once (working) — got $(list_calls)"
fi

# --- #1617: no brew search runs, and the report is unchanged ---------------
if [ "$(search_calls)" = "0" ]; then
  echo "ok: no brew search calls (working)"
else
  fail "no brew search calls (working) -- got $(search_calls)"
fi
printf 'Checking %s...\nbar\nChecking ~/Applications...\nFound 1 app(s) not installed via Homebrew.\nTo bring one under management, add its cask to casks.nix (see the adoption notes there).\n' "$APPS" > "$TMP_ROOT/expected"
check "working brew report includes summary after #1617 cleanup" \
  cmp -s "$TMP_ROOT/expected" "$TMP_ROOT/out"
check "working brew report points at casks.nix for the next step" \
  grep -q "casks.nix" "$TMP_ROOT/out"
# --- #1897: the same app in both scan legs is listed and counted once ------
# (The working fixture puts Bar.app in both $APPS and ~/Applications; the
# pinned report above already shows bar once with a count of 1.)
if [ "$(grep -c '^bar$' "$TMP_ROOT/out")" = "1" ]; then
  echo "ok: app present in both legs is listed once (#1897)"
else
  fail "app present in both legs is listed once (#1897) — got $(grep -c '^bar$' "$TMP_ROOT/out") bar lines"
fi

# --- no unmatched apps: make the empty result explicit -----------------------
run_search all-managed
expect_rc "all-managed apps exits 0" 0
check "all-managed apps reports a clear empty result" \
  grep -qx "No non-Homebrew apps found." "$TMP_ROOT/out"
check "all-managed apps does not report app names" \
  bash -c "! grep -qx -e foo -e bar '$TMP_ROOT/out'"

# --- empty successful list: everything is reported ---------------------------
run_search empty
expect_rc "empty brew list exits 0" 0
check "empty list reports foo" grep -qx foo "$TMP_ROOT/out"
check "empty list reports bar" grep -qx bar "$TMP_ROOT/out"
if [ "$(list_calls)" = "1" ]; then
  echo "ok: brew list ran exactly once (empty)"
else
  fail "brew list ran exactly once (empty) — got $(list_calls)"
fi
if [ "$(info_calls)" = "0" ]; then
  echo "ok: brew info does not run for an empty cask list"
else
  fail "brew info does not run for an empty cask list — got $(info_calls)"
fi

# --- failing brew list: loud exit 1, no findings -----------------------------
run_search failing
expect_rc "failing brew list exits 1" 1
check "failing brew list names the step on stderr" \
  grep -q "brew list --cask" "$TMP_ROOT/err"
check "failing brew list surfaces brew's own stderr" \
  grep -q "brew is broken" "$TMP_ROOT/err"
check "failing brew list reports no findings" \
  bash -c "! grep -qx -e foo -e bar '$TMP_ROOT/out'"

# --- unknown argument: exit 2, named, before any brew call (#1158) -----------
: > "$LOG"
HOME="$HOME_DIR" SEARCH_APPLICATIONS_DIR="$APPS" STUB_BREW_LOG="$LOG" \
  STUB_BREW_MODE=working PATH="$BIN:$PATH" \
  bash "$SCRIPT" --bogus > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
RC=$?
expect_rc "unknown argument exits 2" 2
check "unknown argument is named on stderr" \
  grep -q -- "--bogus" "$TMP_ROOT/err"
check "unknown argument prints usage on stderr" \
  grep -q "Usage: search.sh" "$TMP_ROOT/err"
check "unknown argument reports no findings" \
  bash -c "! grep -qx -e foo -e bar '$TMP_ROOT/out'"
if [ ! -s "$LOG" ]; then
  echo "ok: unknown argument made no brew calls"
else
  fail "unknown argument made no brew calls -- log: $(cat "$LOG")"
fi

# --- --help: usage, exit 0, no brew calls -------------------------------------
: > "$LOG"
HOME="$HOME_DIR" SEARCH_APPLICATIONS_DIR="$APPS" STUB_BREW_LOG="$LOG" \
  STUB_BREW_MODE=working PATH="$BIN:$PATH" \
  bash "$SCRIPT" --help > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
RC=$?
expect_rc "--help exits 0" 0
check "--help prints usage" grep -q "Usage: search.sh" "$TMP_ROOT/out"
if [ ! -s "$LOG" ]; then
  echo "ok: --help made no brew calls"
else
  fail "--help made no brew calls -- log: $(cat "$LOG")"
fi

# --- missing first-leg directory: notice, exit 0, second leg still runs (#1255)
: > "$LOG"
HOME="$HOME_DIR" SEARCH_APPLICATIONS_DIR="$TMP_ROOT/does-not-exist" STUB_BREW_LOG="$LOG" \
  STUB_BREW_MODE=working PATH="$BIN:$PATH" \
  bash "$SCRIPT" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
RC=$?
expect_rc "missing applications directory exits 0" 0
check "missing applications directory prints the does-not-exist notice" \
  grep -q "does-not-exist directory does not exist" "$TMP_ROOT/out"
check "missing applications directory emits no raw find error" \
  bash -c "! grep -q 'find:' '$TMP_ROOT/err'"
check "second leg still runs after a missing first-leg directory" \
  grep -q "Checking ~/Applications" "$TMP_ROOT/out"
check "second leg still reports its non-cask app (bar)" \
  grep -qx bar "$TMP_ROOT/out"
if [ "$(list_calls)" = "1" ]; then
  echo "ok: brew list ran exactly once (missing dir)"
else
  fail "brew list ran exactly once (missing dir) — got $(list_calls)"
fi

# --- #1779: artifacts, not tokens, decide what is managed -------------------
APPS2="$TMP_ROOT/Applications2"
mkdir -p "$APPS2/iTerm.app" "$APPS2/Multi.app" "$APPS2/Renamed Helper.app" "$APPS2/Unrelated.app"
: > "$LOG"
HOME="$HOME_DIR" BASH_ENV="$MAPFILE_GUARD" SEARCH_APPLICATIONS_DIR="$APPS2" STUB_BREW_LOG="$LOG" \
  STUB_BREW_MODE=artifacts PATH="$BIN:$PATH" \
  bash "$SCRIPT" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
RC=$?
expect_rc "artifact-matching brew exits 0" 0
check "renamed bundle iTerm.app (cask iterm2) is not reported" \
  bash -c "! grep -qx iterm '$TMP_ROOT/out'"
check "first artifact of a multi-artifact cask (Multi.app) is not reported" \
  bash -c "! grep -qx multi '$TMP_ROOT/out'"
check "target-renamed artifact (Renamed Helper.app) is not reported" \
  bash -c "! grep -qx renamed-helper '$TMP_ROOT/out'"
check "artifact source name replaced by its target (Helper.app) is not resurrected" \
  bash -c "! grep -qx helper '$TMP_ROOT/out'"
check "unrelated app is still reported (artifacts)" \
  grep -qx unrelated "$TMP_ROOT/out"
check "second leg still reports its non-cask app (artifacts)" \
  grep -qx bar "$TMP_ROOT/out"
if [ "$(list_calls)" = "1" ]; then
  echo "ok: brew list ran exactly once (artifacts)"
else
  fail "brew list ran exactly once (artifacts) — got $(list_calls)"
fi
if [ "$(info_calls)" = "1" ]; then
  echo "ok: brew info ran exactly once (artifacts)"
else
  fail "brew info ran exactly once (artifacts) — got $(info_calls)"
fi

# --- #1779: a failed brew info is a loud enumeration failure ------------------
run_search info-fail
expect_rc "failing brew info exits 1" 1
check "failing brew info names the step on stderr" \
  grep -q "brew info" "$TMP_ROOT/err"
check "failing brew info surfaces brew's own stderr" \
  grep -q "brew info is broken" "$TMP_ROOT/err"
check "failing brew info reports no findings" \
  bash -c "! grep -qx -e foo -e bar '$TMP_ROOT/out'"

# --- #1779: unparseable brew info is a loud enumeration failure ---------------
run_search info-garbage
expect_rc "unparseable brew info exits 1" 1
check "unparseable brew info names the step on stderr" \
  grep -q "brew info" "$TMP_ROOT/err"
check "unparseable brew info reports no findings" \
  bash -c "! grep -qx -e foo -e bar '$TMP_ROOT/out'"

# --- #2720: partial brew info is a loud enumeration failure ------------------
run_search info-partial
expect_rc "partial brew info exits 1" 1
check "partial brew info names the step on stderr" \
  grep -q "brew info" "$TMP_ROOT/err"
check "partial brew info reports no findings" \
  bash -c "! grep -qx -e foo -e bar '$TMP_ROOT/out'"

# --- missing brew: same exit-1 path ------------------------------------------
run_search missing
expect_rc "missing brew exits 1" 1
check "missing brew names the step on stderr" \
  grep -q "brew list --cask" "$TMP_ROOT/err"
check "missing brew reports no findings" \
  bash -c "! grep -qx -e foo -e bar '$TMP_ROOT/out'"


# --- #2768: malformed artifacts are a loud enumeration failure ---------------
for mode in info-malformed info-malformed-target; do
  run_search "$mode"
  expect_rc "malformed brew info ($mode) exits 1" 1
  check "malformed brew info ($mode) names the step on stderr" \
    grep -q "brew info" "$TMP_ROOT/err"
  check "malformed brew info ($mode) reports no findings" \
    bash -c "! grep -qx -e foo -e bar '$TMP_ROOT/out'"
done

# --- #1875: a bundle name containing the old delimiter is preserved ---------
APPS3="$TMP_ROOT/Applications3"
mkdir -p "$APPS3/Odd|Name.app" "$APPS3/Unrelated.app"
: > "$LOG"
HOME="$HOME_DIR" BASH_ENV="$MAPFILE_GUARD" SEARCH_APPLICATIONS_DIR="$APPS3" STUB_BREW_LOG="$LOG"   STUB_BREW_MODE=pipe-artifact PATH="$BIN:$PATH"   bash "$SCRIPT" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
RC=$?
expect_rc "delimiter-name artifact brew exits 0" 0
check "delimiter-containing artifact (Odd|Name.app) is not reported under its full name"   bash -c "! grep -qx 'odd|name' '$TMP_ROOT/out'"
check "delimiter-containing artifact (Odd|Name.app) is not reported under a split fragment"   bash -c "! grep -qx odd '$TMP_ROOT/out'"
check "unrelated app is still reported (delimiter-name artifacts)"   grep -qx unrelated "$TMP_ROOT/out"
if [ "$(list_calls)" = "1" ]; then
  echo "ok: brew list ran exactly once (delimiter-name artifacts)"
else
  fail "brew list ran exactly once (delimiter-name artifacts) — got $(list_calls)"
fi
if [ "$(info_calls)" = "1" ]; then
  echo "ok: brew info ran exactly once (delimiter-name artifacts)"
else
  fail "brew info ran exactly once (delimiter-name artifacts) — got $(info_calls)"
fi

# --- #1898: token-subsequence names are not membership -----------------------
APPS4="$TMP_ROOT/Applications4"
mkdir -p "$APPS4/Google Chrome.app" "$APPS4/Google Chrome Canary.app" "$APPS4/Visual Studio Code.app" "$APPS4/Visual Studio Code - Insiders.app" "$APPS4/Unrelated.app"
: > "$LOG"
HOME="$HOME_DIR" BASH_ENV="$MAPFILE_GUARD" SEARCH_APPLICATIONS_DIR="$APPS4" STUB_BREW_LOG="$LOG" \
  STUB_BREW_MODE=subsequence PATH="$BIN:$PATH" \
  bash "$SCRIPT" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
RC=$?
expect_rc "subsequence brew exits 0" 0
check "unmanaged token-subsequence app (Google Chrome) is reported" \
  grep -qx google-chrome "$TMP_ROOT/out"
check "unmanaged token-subsequence app (Visual Studio Code) is reported" \
  grep -qx visual-studio-code "$TMP_ROOT/out"
check "managed multi-word bundle (Google Chrome Canary) is not reported" \
  bash -c "! grep -qx google-chrome-canary '$TMP_ROOT/out'"
check "managed multi-word bundle (Visual Studio Code - Insiders) is not reported" \
  bash -c "! grep -qx visual-studio-code---insiders '$TMP_ROOT/out'"
check "unrelated app is still reported (subsequence)" \
  grep -qx unrelated "$TMP_ROOT/out"
if [ "$(list_calls)" = "1" ]; then
  echo "ok: brew list ran exactly once (subsequence)"
else
  fail "brew list ran exactly once (subsequence) — got $(list_calls)"
fi
if [ "$(info_calls)" = "1" ]; then
  echo "ok: brew info ran exactly once (subsequence)"
else
  fail "brew info ran exactly once (subsequence) — got $(info_calls)"
fi

# --- #2834: a leg that cannot be enumerated is named, the other leg
# still runs, and the report exits 1 without claiming completeness.
APPS5="$TMP_ROOT/Applications5"
mkdir -p "$APPS5/Hidden.app"
FINDBIN="$TMP_ROOT/findbin"
mkdir -p "$FINDBIN"
REAL_FIND="$(command -v find)"
cat > "$FINDBIN/find" <<EOF
#!/bin/sh
if [ "\$1" = "$APPS5" ]; then
  echo "find: $APPS5: Permission denied" >&2
  exit 1
fi
exec "$REAL_FIND" "\$@"
EOF
chmod +x "$FINDBIN/find"
: > "$LOG"
HOME="$HOME_DIR" BASH_ENV="$MAPFILE_GUARD" SEARCH_APPLICATIONS_DIR="$APPS5" STUB_BREW_LOG="$LOG" \
  STUB_BREW_MODE=working PATH="$FINDBIN:$BIN:$PATH" \
  bash "$SCRIPT" > "$TMP_ROOT/out" 2> "$TMP_ROOT/err"
RC=$?
expect_rc "unenumerable first leg exits 1" 1
check "unenumerable first leg names the directory on stderr" \
  grep -q "could not enumerate $APPS5" "$TMP_ROOT/err"
check "unenumerable first leg surfaces find's own stderr" \
  grep -q "Permission denied" "$TMP_ROOT/err"
check "second leg still runs after an unenumerable first leg" \
  grep -q "Checking ~/Applications" "$TMP_ROOT/out"
check "second leg still reports its non-cask app (unenumerable first leg)" \
  grep -qx bar "$TMP_ROOT/out"
check "incomplete inventory is named, not claimed complete" \
  grep -q "inventory incomplete" "$TMP_ROOT/err"
check "incomplete inventory does not claim the empty result" \
  bash -c "! grep -qx 'No non-Homebrew apps found.' '$TMP_ROOT/out'"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "all search.sh checks passed"
harness_summary
