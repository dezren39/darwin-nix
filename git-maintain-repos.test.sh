#!/usr/bin/env bash
# Regression test for git-maintain-repos's flag-shaped-value guards (#951).
#
# PR #939 (fix for #930) made git-maintain-repos's value-taking options
# reject a flag-shaped next token — `--path --dry-run` used to swallow
# --dry-run as the root and fail later as "not a directory" (or worse,
# proceed) — but added no test for git-maintain-repos, so the guards
# could regress silently.
#
# The contract pinned here, for --path, --depth, --jobs, --pack-threads,
# and --reflog-expire:
#   <option> --dry-run  -> exit 2, "<option> requires a value" on
#                          stderr, and no side effects
#   valid values        -> accepted: the --dry-run control run below
#                          parses all five options with real values,
#                          discovers the fixture repo, and exits 0
#
# This drives the REAL git-maintain-repos (no pasted copies) against
# temp dirs. The fixture repo is a plain directory with a .git
# directory, which is all discovery looks for. git-maintain-repos
# shells out to the sibling git-discover-repos, so the suite must run
# from a tree that has both scripts and lib/common.sh (the repo root,
# or the flake check's copies).
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SELF_DIR/git-maintain-repos"
# Shared conformance probe matrix helpers (#1146, design #1145 phase 1).
# shellcheck source=lib/arg-probe.sh
. "$SELF_DIR/lib/arg-probe.sh"


# Shared hermetic harness (design #1473; #2418 batch 3): scratch
# HOME/TMPDIR/XDG under one root, removed by its EXIT trap.
# shellcheck source=lib/test-harness.sh
. "$SELF_DIR/lib/test-harness.sh"
harness_init
TMP_ROOT="$HARNESS_ROOT"
export XDG_CONFIG_HOME="$TMP_ROOT/xdg/config"
export XDG_CACHE_HOME="$TMP_ROOT/xdg/cache"
export XDG_DATA_HOME="$TMP_ROOT/xdg/data"
export XDG_STATE_HOME="$TMP_ROOT/xdg/state"
mkdir -p "$HOME" "$XDG_CONFIG_HOME/git" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
# git chooses the --global write target by existence: the XDG config
# file when it exists, else $HOME/.gitconfig. Create the fixture file
# so registrations land in the fixture config even after the suite
# redirects HOME again below (#1999).
: > "$XDG_CONFIG_HOME/git/config"
unset JOBS PACK_THREADS REFLOG_EXPIRE DEPTH SCOPE

failures=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

VALID="$TMP_ROOT/valid"
mkdir -p "$VALID"
git init -q "$VALID/repo1"

run() { # run <args...> — sets OUT, ERR, STATUS
  OUT="$(bash "$SCRIPT" "$@" 2>"$TMP_ROOT/err")"; STATUS=$?
  ERR="$(cat "$TMP_ROOT/err")"
}

snapshot() { find "$VALID" "$HOME" | sort; }

# ─── git stub for the scheduler install step (#1402) ───────────────
# `git maintenance start` is platform machinery (launchd on macOS,
# systemd/cron elsewhere) and fails outright in some test environments
# (e.g. outside a repo, or with no user scheduler) -- an environment
# fact, not a driver fact. A stub on PATH controls just that one step
# for the whole suite: it succeeds unless GIT_STUB_MAINT_START_RC says
# otherwise, and delegates every other git call to the real git.
STUB_DIR="$TMP_ROOT/git-stub"
mkdir -p "$STUB_DIR"
REAL_GIT="$(command -v git)"
# The shebang must name a real interpreter: /usr/bin/env does not exist in
# the nix build sandbox (#1404), so the stub failed with "bad interpreter"
# and every git call -- including the reflog-expire parse probe -- took the
# stub down with it.
# The driver runs \`git -C <repo> maintenance start\`, so the stub looks
# past one leading -C pair and logs the directory it was given.
cat > "$STUB_DIR/git" <<EOF
#!$(command -v bash)
stub_dir=""
if [ "\${1:-}" = "-C" ]; then stub_dir="\${2:-}"; set -- "\${@:3}"; fi
if [ "\${1:-}" = "maintenance" ] && [ "\${2:-}" = "start" ]; then
  [ -n "\${GIT_STUB_MAINT_START_LOG:-}" ] && echo "maintenance start \$stub_dir" >> "\$GIT_STUB_MAINT_START_LOG"
  if [ "\${GIT_STUB_MAINT_START_RC:-0}" != "0" ]; then
    echo "stub git: maintenance start failed" >&2
    exit "\$GIT_STUB_MAINT_START_RC"
  fi
  exit 0
fi
if [ -n "\$stub_dir" ]; then exec "$REAL_GIT" -C "\$stub_dir" "\$@"; fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$STUB_DIR/git"
export PATH="$STUB_DIR:$PATH"

BEFORE="$(snapshot)"

# ─── Flag-shaped values are rejected at parse time ─────────────────────
for opt in --path --depth --jobs --pack-threads --reflog-expire; do
  run "$opt" --dry-run
  [ "$STATUS" -eq 2 ] || fail "$opt --dry-run exited $STATUS (want 2)"
  case "$ERR" in
    *"git-maintain-repos: $opt requires a value"*) echo "ok: $opt --dry-run rejected, option named" ;;
    *) fail "$opt --dry-run did not name the option on stderr (got: $ERR)" ;;
  esac
done

# ─── Missing values are rejected at parse time (#970) ──────────
# PR #921 made the value-taking options reject a missing value (option
# last, or an empty string) with exit 2, but no suite pinned that branch:
# a refactor dropping the -n check would pass the flag-shaped runs above
# while a trailing option silently took an empty value. Each option must
# exit 2 naming itself for both shapes.
for opt in --path --depth --jobs --pack-threads --reflog-expire; do
  run "$opt"
  [ "$STATUS" -eq 2 ] || fail "$opt (trailing, no value) exited $STATUS (want 2)"
  case "$ERR" in
    *"git-maintain-repos: $opt requires a value"*) echo "ok: $opt trailing rejected, option named" ;;
    *) fail "$opt (trailing, no value) did not name the option on stderr (got: $ERR)" ;;
  esac
  run "$opt" ""
  [ "$STATUS" -eq 2 ] || fail "$opt (empty value) exited $STATUS (want 2)"
  case "$ERR" in
    *"git-maintain-repos: $opt requires a value"*) echo "ok: $opt empty value rejected, option named" ;;
    *) fail "$opt (empty value) did not name the option on stderr (got: $ERR)" ;;
  esac
done

# ─── No side effects from the rejected runs ────────────────────────────
if [ "$(snapshot)" = "$BEFORE" ]; then
  echo "ok: rejected runs left the fixture tree unchanged"
else
  fail "rejected runs changed the fixture tree"
fi

# ─── Valid-value control ───────────────────────────────────────────────
run --path "$VALID" --depth 2 --jobs 1 --pack-threads 1 --reflog-expire 1.day.ago --dry-run
[ "$STATUS" -eq 0 ] || fail "valid-value control exited $STATUS (stderr: $ERR)"
case "$OUT" in
  *"1 repos"*) echo "ok: valid values parse, fixture repo discovered, exits 0" ;;
  *) fail "valid-value control did not report 1 repo (got: $OUT)" ;;
esac

# ─── Second target is rejected at parse time (#1121) ───────────────
# --path used to assign ROOT unconditionally, so a second target in any
# form silently discarded the first (the positional branch already
# guarded this; --path did not). Every shape must exit 2 naming the
# unexpected argument, #1111 style.
OTHER="$TMP_ROOT/other"
mkdir -p "$OTHER"
run --dry-run --path "$VALID" --path "$OTHER"
[ "$STATUS" -eq 2 ] || fail "repeated --path exited $STATUS (want 2)"
case "$ERR" in
  *"unexpected argument: --path"*) echo "ok: repeated --path rejected, option named" ;;
  *) fail "repeated --path did not name the option on stderr (got: $ERR)" ;;
esac
run --dry-run "$VALID" --path "$OTHER"
[ "$STATUS" -eq 2 ] || fail "positional then --path exited $STATUS (want 2)"
case "$ERR" in
  *"unexpected argument: --path"*) echo "ok: --path after positional rejected, option named" ;;
  *) fail "--path after positional did not name the option on stderr (got: $ERR)" ;;
esac
run --dry-run --path "$VALID" "$OTHER"
[ "$STATUS" -eq 2 ] || fail "--path then positional exited $STATUS (want 2)"
case "$ERR" in
  *"unexpected argument: $OTHER"*) echo "ok: positional after --path rejected, argument named" ;;
  *) fail "positional after --path did not name the argument on stderr (got: $ERR)" ;;
esac

# ─── Mode-flag conflicts are rejected at parse time (#1121) ────────
# --quick/--safe/--deep used to overwrite DEPTH unconditionally, so
# --quick --deep silently escalated to the destructive deep pass.
for pair in "--quick --deep" "--deep --quick" "--safe --deep" "--quick --quick"; do
  # shellcheck disable=SC2086
  run --dry-run --path "$VALID" $pair
  [ "$STATUS" -eq 2 ] || fail "mode pair '$pair' exited $STATUS (want 2)"
  case "$ERR" in
    *"may not be combined with"*) echo "ok: mode pair '$pair' rejected as a conflict" ;;
    *) fail "mode pair '$pair' was not named as a conflict on stderr (got: $ERR)" ;;
  esac
done
run --dry-run --path "$VALID" --quick
[ "$STATUS" -eq 0 ] || fail "single --quick exited $STATUS (want 0)"
echo "ok: single mode flag still accepted"

# ─── Repeated value options are rejected at parse time (#1121) ─────
for opt in --depth --jobs --pack-threads --reflog-expire; do
  case "$opt" in
    --reflog-expire) run --dry-run --path "$VALID" "$opt" 1.day.ago "$opt" 2.days.ago ;;
    *)               run --dry-run --path "$VALID" "$opt" 1 "$opt" 2 ;;
  esac
  [ "$STATUS" -eq 2 ] || fail "repeated $opt exited $STATUS (want 2)"
  case "$ERR" in
    *"git-maintain-repos: $opt may be given only once"*) echo "ok: repeated $opt rejected, option named" ;;
    *) fail "repeated $opt did not name the option on stderr (got: $ERR)" ;;
  esac
done

# ─── --system with --no-system is rejected at parse time (#1121) ───
for pair in "--system --no-system" "--no-system --system"; do
  # shellcheck disable=SC2086
  run --dry-run --path "$VALID" $pair
  [ "$STATUS" -eq 2 ] || fail "scope pair '$pair' exited $STATUS (want 2)"
  case "$ERR" in
    *"git-maintain-repos: --system and --no-system may not be combined"*) echo "ok: scope pair '$pair' rejected as a conflict" ;;
    *) fail "scope pair '$pair' was not named as a conflict on stderr (got: $ERR)" ;;
  esac
done
# --- --system judges repository-scoped flags at parse time (#1718) ---
# The system branch used to exit via ensure_scheduler before DRY_RUN was
# ever read, and never consulted the repository flags, so every such
# combination exited 0 silently ignored -- and --system --dry-run ran the
# real `git maintenance start`. Each flag class is judged in both orders.
STUB_LOG="$TMP_ROOT/maint-start.log"
export GIT_STUB_MAINT_START_LOG="$STUB_LOG"
for pair in \
  "--quick" "--deep" "--safe" \
  "--fsck" "--clean-orphans" "--expire-reflog" \
  "--jobs 2" "--pack-threads 2" "--reflog-expire 2weeks.ago" \
  "--path $VALID" "$VALID" \
  "--recursive" "--no-recursive" "--depth 2" \
  "--follow" "--no-follow" "--repos-only" "--worktrees-only" \
  "--no-register"; do
  for order in "before" "after"; do
    if [ "$order" = "before" ]; then
      # shellcheck disable=SC2086
      run --system $pair
    else
      # shellcheck disable=SC2086
      run $pair --system
    fi
    [ "$STATUS" -eq 2 ] || fail "--system $pair ($order) exited $STATUS (want 2)"
    case "$ERR" in
      *"git-maintain-repos: --system conflicts with repository-scoped flags:"*) echo "ok: --system $pair ($order) judged at parse time" ;;
      *) fail "--system $pair ($order) was not judged on stderr (got: $ERR)" ;;
    esac
    # #1926: a parse-time refusal must not leak into stdout, and its explanatory
    # hint must be on stderr and indented under the "git-maintain-repos: " prefix
    # (20 columns) like the sibling continuation lines, not one short.
    [ -z "$OUT" ] || fail "--system $pair ($order) wrote to stdout: $OUT"
    case "$ERR" in
      *$'\n                    (--system installs the machine-wide scheduler and opens no repository)'*)
        echo "ok: --system $pair ($order) hint is on stderr, aligned under the prefix" ;;
      *) fail "--system $pair ($order) hint missing/misaligned on stderr (got: $ERR)" ;;
    esac
  done
done
if [ -s "$STUB_LOG" ]; then
  fail "judged --system runs still installed the scheduler (log: $(cat "$STUB_LOG"))"
else
  echo "ok: judged --system runs performed no scheduler install"
fi

# --- --system --dry-run performs no install (#1718) ---
DRY_RUN_HOME="$TMP_ROOT/system-dry-run-home"
mkdir -p "$DRY_RUN_HOME"
export HOME="$DRY_RUN_HOME"
run --system --dry-run
[ "$STATUS" -eq 0 ] || fail "--system --dry-run exited $STATUS (want 0)"
if [ -s "$STUB_LOG" ]; then
  fail "--system --dry-run installed the scheduler (log: $(cat "$STUB_LOG"))"
else
  echo "ok: --system --dry-run performed no scheduler install"
fi
case "$OUT" in
  *"dry-run: would run git maintenance start"*) echo "ok: --system --dry-run reports the skipped install" ;;
  *) fail "--system --dry-run did not report the skipped install (got: $OUT)" ;;
esac
if [ "$(find "$HOME" -mindepth 1 -print -quit)" ]; then
  fail "--system --dry-run changed fresh HOME: $(find "$HOME" -mindepth 1 -print | sort | tr '\n' ' ')"
else
  echo "ok: --system --dry-run left fresh HOME unchanged"
fi
case "$OUT" in
  *"dry-run: would create $HOME/.config/git/maintenance.config"*) echo "ok: --system --dry-run reports the skipped config creation" ;;
  *) fail "--system --dry-run did not report the skipped config creation (got: $OUT)" ;;
esac

# --- plain --system still installs (#1718) ---
# From inside a fixture repository: the install step needs one (it runs
# where it is, or from a registered repository), and the suite's own cwd
# is not a repository in the nix build sandbox.
(cd "$VALID/repo1" && bash "$SCRIPT" --system >"$TMP_ROOT/out" 2>"$TMP_ROOT/err"); STATUS=$?
OUT="$(cat "$TMP_ROOT/out")"; ERR="$(cat "$TMP_ROOT/err")"
[ "$STATUS" -eq 0 ] || fail "plain --system exited $STATUS (want 0)"
[ -f "$HOME/.config/git/maintenance.config" ] || fail "plain --system did not create maintenance.config"
if [ -s "$STUB_LOG" ]; then
  echo "ok: plain --system still installs the scheduler"
else
  fail "plain --system did not install the scheduler"
fi
unset GIT_STUB_MAINT_START_LOG

# --- --follow/filter pairs are rejected at parse time (#1135) ---
# git-discover-repos rejected these in #1123, but git-maintain-repos
# assigned FOLLOW and FILTER unconditionally, so the last flag silently
# won (the filter decides which repos get gc'd).
for pair in "--follow --no-follow" "--no-follow --follow"; do
  # shellcheck disable=SC2086
  run --dry-run --path "$VALID" $pair
  [ "$STATUS" -eq 2 ] || fail "follow pair '$pair' exited $STATUS (want 2)"
  case "$ERR" in
    *"git-maintain-repos: --follow and --no-follow may not be combined"*) echo "ok: follow pair '$pair' rejected as a conflict" ;;
    *) fail "follow pair '$pair' was not named as a conflict on stderr (got: $ERR)" ;;
  esac
done
for pair in "--repos-only --worktrees-only" "--worktrees-only --repos-only"; do
  # shellcheck disable=SC2086
  run --dry-run --path "$VALID" $pair
  [ "$STATUS" -eq 2 ] || fail "filter pair '$pair' exited $STATUS (want 2)"
  case "$ERR" in
    *"may not be combined with"*"only one filter option may be given"*) echo "ok: filter pair '$pair' rejected as a conflict" ;;
    *) fail "filter pair '$pair' was not named as a conflict on stderr (got: $ERR)" ;;
  esac
done
for flag in --follow --no-follow --repos-only --worktrees-only; do
  run --dry-run --path "$VALID" "$flag"
  [ "$STATUS" -eq 0 ] || fail "single $flag exited $STATUS (want 0)"
  echo "ok: single $flag still accepted"
done

# ─── --no-recursive --follow is rejected at parse time (#1268) ─────
# git-discover-repos rejects this pair at exit 2, but maintain used to
# forward both and read discovery through a process substitution with
# stderr discarded, so the failure looked like an empty tree:
# "0 repos" at exit 0. Both orders must now exit 2 naming the pair.
for pair in "--no-recursive --follow" "--follow --no-recursive"; do
  # shellcheck disable=SC2086
  run --dry-run --path "$VALID" $pair
  [ "$STATUS" -eq 2 ] || fail "no-recursive/follow pair '$pair' exited $STATUS (want 2)"
  case "$ERR" in
    *"git-maintain-repos: --no-recursive conflicts with --follow"*) echo "ok: pair '$pair' rejected as a conflict" ;;
    *) fail "pair '$pair' was not named as a conflict on stderr (got: $ERR)" ;;
  esac
done
# Control: --no-recursive alone still discovers the fixture repo
# (depth 1 matches the repo at the path itself).
run --dry-run --path "$VALID/repo1" --no-recursive
[ "$STATUS" -eq 0 ] || fail "--no-recursive control exited $STATUS (want 0)"
case "$OUT" in
  *"1 repos"*) echo "ok: --no-recursive control discovers the fixture repo" ;;
  *) fail "--no-recursive control did not report 1 repo (got: $OUT)" ;;
esac

# ─── Shared conformance probe matrix (#1146, design #1145) ─────────
# The matrix rows for git-maintain-repos, driven through
# lib/arg-probe.sh (the same helper every discovery suite uses):
# unknown, missing/flag-shaped (also pinned per-option above), repeat,
# both conflict orders, extra positional, and bad numbers -- abc, 0,
# oversized -- for --depth/--jobs. --pack-threads takes the same rows
# except 0, which is legal there (git auto-detect), so 0 is probed as
# accepted; 08 is probed as accepted decimal 8 (rule 6, #881).
probe_rejected "unknown option: --bogus" --bogus
# #1893: --help is honored only as the sole argument.
probe_rejected "unexpected-extra-arg" --help unexpected-extra-arg
probe_rejected "--bogus" -h --bogus
probe_rejected "git-maintain-repos: --jobs requires a value" --jobs
probe_rejected "git-maintain-repos: --jobs requires a value" --jobs --dry-run
probe_rejected "git-maintain-repos: --jobs may be given only once" --dry-run --path "$VALID" --jobs 1 --jobs 2
probe_rejected "may not be combined with" --dry-run --path "$VALID" --quick --deep
probe_rejected "may not be combined with" --dry-run --path "$VALID" --deep --quick
probe_rejected "git-maintain-repos: --system and --no-system may not be combined" --dry-run --path "$VALID" --system --no-system
probe_rejected "git-maintain-repos: --system and --no-system may not be combined" --dry-run --path "$VALID" --no-system --system
# Recursive pair + --depth judged at parse time (#1609), mirrored from
# git-discover-repos: any two of the three depth spellings exit 2 in
# both orders; same-side repeats stay accepted.
probe_rejected "git-maintain-repos: --recursive and --no-recursive may not be combined" --dry-run --path "$VALID" --recursive --no-recursive
probe_rejected "git-maintain-repos: --recursive and --no-recursive may not be combined" --dry-run --path "$VALID" --no-walk --walk
probe_rejected "git-maintain-repos: --depth and --recursive may not be combined" --dry-run --path "$VALID" --depth 3 --walk
probe_rejected "git-maintain-repos: --depth and --recursive may not be combined" --dry-run --path "$VALID" --recursive --depth 3
probe_rejected "git-maintain-repos: --depth and --no-recursive may not be combined" --dry-run --path "$VALID" --depth 3 --no-recursive
probe_rejected "git-maintain-repos: --depth and --no-recursive may not be combined" --dry-run --path "$VALID" --no-walk --depth 3
probe_accepted --dry-run --path "$VALID" --recursive --walk
probe_accepted --dry-run --path "$VALID" --no-recursive --no-walk
probe_rejected "unexpected argument: $OTHER" --dry-run "$VALID" "$OTHER"
probe_rejected "git-maintain-repos: empty positional argument (target must not be empty)" --dry-run ""
for bad in abc 0 2147483648 99999999999999999999999999; do
  probe_rejected "git-maintain-repos: --depth must be a positive integer" --dry-run --path "$VALID" --depth "$bad"
  probe_rejected "git-maintain-repos: --jobs must be a positive integer" --dry-run --path "$VALID" --jobs "$bad"
done
for bad in abc 2147483648 99999999999999999999999999; do
  probe_rejected "git-maintain-repos: --pack-threads must be a non-negative integer" --dry-run --path "$VALID" --pack-threads "$bad"
done
probe_accepted --dry-run --path "$VALID" --pack-threads 0
probe_accepted --dry-run --path "$VALID" --jobs 08 --depth 08

# ─── Per-repo registration happens in a real run (#1327) ─────────
# Usage and --dry-run always promised `git maintenance register` +
# gc.auto 0 + maintenance.auto false per repo, but the real run never
# did them. Registration is serial in the driver (one shared
# maintenance.config), so a real run over two repos under the default
# fan-out must register both, and --no-register must write nothing.
REG="$TMP_ROOT/reg"
for r in r1 r2; do
  mkdir -p "$REG/$r"
  git init -q "$REG/$r"
  git -C "$REG/$r" config user.email test@example.invalid
  git -C "$REG/$r" config user.name test
  echo x > "$REG/$r/file"
  git -C "$REG/$r" add file
  git -C "$REG/$r" commit -qm init
done
run --no-system --path "$REG" --quick
[ "$STATUS" -eq 0 ] || fail "registration run exited $STATUS (stderr: $ERR)"
MC="$HOME/.config/git/maintenance.config"
[ -f "$MC" ] || fail "registration run did not create maintenance.config"
registered="$(git config --file "$MC" --get-all maintenance.repo 2>/dev/null)"
for r in r1 r2; do
  case "$registered" in
    *"$REG/$r"*) echo "ok: $r registered in maintenance.config" ;;
    *) fail "$r not in maintenance.repo (got: $registered)" ;;
  esac
  [ "$(git -C "$REG/$r" config --get gc.auto 2>/dev/null)" = "0" ] \
    || fail "$r gc.auto not set to 0"
  [ "$(git -C "$REG/$r" config --get maintenance.auto 2>/dev/null)" = "false" ] \
    || fail "$r maintenance.auto not set to false"
done
echo "ok: registration run sets gc.auto/maintenance.auto in both repos"

# --no-register: no writes at all, in a fresh HOME where the config
# file's directory does not exist yet either.
OLD_HOME="$HOME"
export HOME="$TMP_ROOT/home-noreg"
mkdir -p "$HOME"
REGNR="$TMP_ROOT/reg-noreg"
mkdir -p "$REGNR/r1"
cp -R "$REG/r1/." "$REGNR/r1/"
git -C "$REGNR/r1" config --unset gc.auto
git -C "$REGNR/r1" config --unset maintenance.auto
run --no-system --path "$REGNR" --quick --no-register
[ "$STATUS" -eq 0 ] || fail "--no-register run exited $STATUS (stderr: $ERR)"
[ ! -e "$HOME/.config/git/maintenance.config" ] \
  || fail "--no-register created maintenance.config"
[ -z "$(git -C "$REGNR/r1" config --get gc.auto 2>/dev/null)" ] \
  || fail "--no-register set gc.auto"
[ -z "$(git -C "$REGNR/r1" config --get maintenance.auto 2>/dev/null)" ] \
  || fail "--no-register set maintenance.auto"
echo "ok: --no-register performs no registration writes"
export HOME="$OLD_HOME"

# A registration failure is named and changes the exit status: the
# maintenance.config path is a directory, so register cannot write it.
# The run's TMPDIR is isolated so the #1437 leak check below can see
# every temp dir the driver creates.
export HOME="$TMP_ROOT/home-regfail"
mkdir -p "$HOME/.config/git/maintenance.config"
OLD_TMPDIR="${TMPDIR:-}"
export TMPDIR="$TMP_ROOT/regfail-tmp"
mkdir -p "$TMPDIR"
run --no-system --path "$REG" --quick
[ "$STATUS" -ne 0 ] || fail "registration-failure run exited 0"
case "$ERR" in
  *"registration failed for $REG/r1"*) echo "ok: registration failure names the repo on stderr" ;;
  *) fail "registration failure did not name the repo on stderr (got: $ERR)" ;;
esac
# #1437: the driver deletes its outcome fail dir after the fan-out
# merge; registration outcome_fail calls must not recreate it (the
# records would be read by nobody and the temp dir would leak).
if compgen -G "$TMPDIR/git-maintain-repos-failures.*" > /dev/null; then
  fail "registration-failure run leaked an outcome fail dir in TMPDIR"
else
  echo "ok: registration failure leaves no outcome fail dir in TMPDIR (#1437)"
fi
if [ -n "$OLD_TMPDIR" ]; then export TMPDIR="$OLD_TMPDIR"; else unset TMPDIR; fi
export HOME="$OLD_HOME"

# ─── Per-repo maintenance failures reach the exit code (#1331) ────
# A corrupt blob makes gc fail at run time. On the old code the worker
# captured fsck_rc only to gate orphan cleanup and ended `exit 0`, the
# gc pipe never captured PIPESTATUS, the quick tasks discarded
# stderr+status, and the driver never checked the xargs fan-out -- a
# corrupt repo reported a clean run at exit 0.
FAILROOT="$TMP_ROOT/failrepos"
for r in good bad; do
  mkdir -p "$FAILROOT/$r"
  git init -q "$FAILROOT/$r"
  git -C "$FAILROOT/$r" config user.email test@example.invalid
  git -C "$FAILROOT/$r" config user.name test
  echo x > "$FAILROOT/$r/file"
  git -C "$FAILROOT/$r" add file
  git -C "$FAILROOT/$r" commit -qm init
done
blob="$(git -C "$FAILROOT/bad" rev-parse HEAD:file)"
obj="$FAILROOT/bad/.git/objects/${blob:0:2}/${blob:2}"
chmod +w "$obj"
printf garbage > "$obj"

# Worker directly, deep pass: gc on the corrupt repo fails, so the
# worker must exit non-zero and name the repo + the failed step.
WERR="$TMP_ROOT/worker.err"
GMR_ONE=1 DEPTH=deep FSCK=1 bash "$SCRIPT" --one "$FAILROOT/bad" >"$TMP_ROOT/worker.out" 2>"$WERR"; WSTATUS=$?
[ "$WSTATUS" -ne 0 ] || fail "worker (deep) on corrupt repo exited 0"
case "$(cat "$WERR")" in
  *"maintenance failed for $FAILROOT/bad: git gc"*) echo "ok: worker names repo + gc step on stderr and exits non-zero" ;;
  *) fail "worker stderr did not name repo+gc step (got: $(cat "$WERR"))" ;;
esac

# Worker on the healthy control still exits 0.
GMR_ONE=1 DEPTH=quick FSCK=1 bash "$SCRIPT" --one "$FAILROOT/good" >/dev/null 2>&1; WSTATUS=$?
[ "$WSTATUS" -eq 0 ] || fail "worker on healthy repo exited $WSTATUS (want 0)"
echo "ok: worker on healthy repo exits 0"

# Driver over both repos: the healthy repo is still processed, the
# exit is non-zero, and the summary names the failed repo.
run --no-system --path "$FAILROOT" --deep --no-register
[ "$STATUS" -ne 0 ] || fail "driver on corrupt repo exited 0"
case "$ERR" in
  *"maintenance failed for 1 of 2 repo(s)"*"$FAILROOT/bad"*) echo "ok: driver aggregates the worker failure, names the repo, exits non-zero" ;;
  *) fail "driver did not summarise the failed repo (stderr: $ERR)" ;;
esac
case "$OUT" in
  *"good"*) echo "ok: driver still processed the healthy repo" ;;
  *) fail "driver output did not include the healthy repo (got: $OUT)" ;;
esac

# Driver on the healthy repo alone is unchanged: exit 0.
run --no-system --path "$FAILROOT/good" --quick --no-register
[ "$STATUS" -eq 0 ] || fail "driver on healthy repo exited $STATUS (stderr: $ERR)"
echo "ok: driver on healthy repo exits 0"

# ─── Scheduler install failure is named and changes the exit (#1402) ──
# ensure_scheduler used to run `git maintenance start 2>/dev/null` and
# return 0 unconditionally, so a failed scheduler install looked exactly
# like success in both --system and full scopes. A git stub on PATH
# controls that one step: every other git call delegates to the real git.
# Uses the git stub installed near the top of this suite (see #1402
# stub block): GIT_STUB_MAINT_START_RC controls the install step.
export HOME="$TMP_ROOT/home-sched"
mkdir -p "$HOME"
# Activation runs the driver from /, outside any repository; run these
# from a directory that is not one, and register the fixture repo so the
# install step has a repository to run from.
NONREPO="$TMP_ROOT/not-a-repo"
mkdir -p "$NONREPO"
SUITE_CWD=$(pwd)
cd "$NONREPO"

# No repository registered and none at the cwd: nothing to install timers
# for, so the step is skipped (not failed) and maintenance start never runs.
export GIT_STUB_MAINT_START_LOG="$TMP_ROOT/maint-start.log"
rm -f "$GIT_STUB_MAINT_START_LOG"
export GIT_STUB_MAINT_START_RC=0
run --system
[ "$STATUS" -eq 0 ] || fail "no-registered-repo --system run exited $STATUS (stderr: $ERR)"
case "$OUT" in
  *"no registered repository to install timers from"*) echo "ok: no registered repo outside a repo skips the scheduler install" ;;
  *) fail "no-registered-repo run did not report the skipped install (got: $OUT)" ;;
esac
[ ! -s "$GIT_STUB_MAINT_START_LOG" ] || fail "maintenance start ran with nothing registered"

"$REAL_GIT" config --global --add maintenance.repo "$REG/r1"

# A registered repository, cwd outside any repository (as in activation):
# maintenance start runs from the registered repository.
rm -f "$GIT_STUB_MAINT_START_LOG"
run --system
[ "$STATUS" -eq 0 ] || fail "registered-repo --system run from a non-repo cwd exited $STATUS (stderr: $ERR)"
if grep -qx "maintenance start $REG/r1" "$GIT_STUB_MAINT_START_LOG" 2>/dev/null; then
  echo "ok: maintenance start runs from the registered repo when the cwd is not a repo"
else
  fail "maintenance start did not run from the registered repo (log: $(cat "$GIT_STUB_MAINT_START_LOG" 2>/dev/null))"
fi
unset GIT_STUB_MAINT_START_LOG

# Failing stub, --system: git's own error is not discarded, the step is
# named on stderr, and the run exits non-zero.
export GIT_STUB_MAINT_START_RC=128
run --system
[ "$STATUS" -ne 0 ] || fail "scheduler-failure --system run exited 0"
case "$ERR" in
  *"stub git: maintenance start failed"*"scheduler install failed: git maintenance start"*) echo "ok: failed maintenance start named on stderr, git error preserved" ;;
  *) fail "scheduler failure did not name the step on stderr (got: $ERR)" ;;
esac
case "$OUT" in
  *"scheduler:"*) echo "ok: scheduler report still printed on the failure path" ;;
  *) fail "scheduler failure run did not print the scheduler report (got: $OUT)" ;;
esac

# Succeeding stub, --system: unchanged control output, exit 0.
export GIT_STUB_MAINT_START_RC=0
run --system
[ "$STATUS" -eq 0 ] || fail "scheduler-success --system run exited $STATUS (stderr: $ERR)"
case "$OUT" in
  *"scheduler: 0 launchd agents, 1 repos registered"*) echo "ok: successful maintenance start keeps the unchanged scheduler line, exits 0" ;;
  *) fail "scheduler success run changed the scheduler line (got: $OUT)" ;;
esac

cd "$SUITE_CWD"

# Full scope: a failing scheduler install drives a non-zero exit even
# when registration and per-repo maintenance over the fixture succeed.
export HOME="$TMP_ROOT/home"
export GIT_STUB_MAINT_START_RC=128
run --path "$REG" --quick
[ "$STATUS" -ne 0 ] || fail "full-scope run with failing maintenance start exited 0"
case "$ERR" in
  *"scheduler install failed: git maintenance start"*) echo "ok: full-scope scheduler failure named and exits non-zero" ;;
  *) fail "full-scope scheduler failure did not name the step on stderr (got: $ERR)" ;;
esac
export GIT_STUB_MAINT_START_RC=0
run --path "$REG" --quick
[ "$STATUS" -eq 0 ] || fail "full-scope control run exited $STATUS (stderr: $ERR)"
echo "ok: full-scope control run exits 0"
unset GIT_STUB_MAINT_START_RC

# ─── Scheduler registration lands in the fixture config (#1999) ────
# The harness pointed XDG_CONFIG_HOME at a per-run temp dir at startup
# and created its git/config, so git's --global writes land there (the
# XDG file wins by existence; see the setup block) instead of in
# whichever $HOME/.gitconfig is current. A caller-inherited
# XDG_CONFIG_HOME (read-only in some CI sandboxes) can therefore
# neither break the registration above nor receive its writes: the
# registration must have landed in the fixture config even though HOME
# changed twice since the exports. The flake check's second run starts
# the whole suite with an external read-only XDG_CONFIG_HOME and
# asserts that config is left untouched.
case "${XDG_CONFIG_HOME:-}" in
  "$TMP_ROOT"/*) echo "ok: harness XDG_CONFIG_HOME is a per-run temp dir (#1999)" ;;
  *) fail "harness XDG_CONFIG_HOME is not under the temp root (got: ${XDG_CONFIG_HOME:-unset})" ;;
esac
REG_ORIGINS="$("$REAL_GIT" config --global --show-origin --get-all maintenance.repo 2>/dev/null)"
case "$REG_ORIGINS" in
  *"file:$XDG_CONFIG_HOME/git/config"*) echo "ok: scheduler registration resolved into the fixture config (#1999)" ;;
  *) fail "scheduler registration did not resolve into the fixture config (origins: $REG_ORIGINS)" ;;
esac

# ─── Bash 3.2 compatibility: no Bash 4-only constructs (#1834) ────
# git-maintain-repos is invoked directly by the just git-maintain /
# git-maintain-quick recipes via `#!/usr/bin/env bash`, which on macOS
# can resolve to the stock Bash 3.2. It used the Bash 4-only mapfile
# builtin at the discovery and failed-repo dedupe sites, and the
# lib/common.sh outcome accumulator it sources kept its failures in a
# Bash 4-only associative array -- all invisible to this suite because
# it always runs under a modern Nix Bash (the search.sh fix for #1825
# is the precedent). Two guards pin the contract:
#   1. a static scan rejects the Bash 4-only constructs in the two
#      files git-maintain-repos exercises;
#   2. a runtime harness in the style of search.test.sh masks the
#      mapfile/readarray builtins through BASH_ENV, so any use fails
#      with 127, and drives both a discovery run and a two-failed-repo
#      run (the dedupe/sort path) under the mask.
BASH32_GUARD="$TMP_ROOT/no-bash4.bash"
cat > "$BASH32_GUARD" <<'EOF'
mapfile() {
  echo "mapfile is unavailable in this compatibility harness" >&2
  return 127
}
readarray() {
  echo "readarray is unavailable in this compatibility harness" >&2
  return 127
}
EOF

if grep -nE '(^|[[:space:];])mapfile[[:space:]]|(^|[[:space:];])readarray[[:space:]]|declare +-[a-zA-Z]*[Ag]([[:space:]]|$)|(local|declare|typeset) +-[a-zA-Z]*n([[:space:]]|$)' "$SCRIPT" "$SELF_DIR/lib/common.sh" > "$TMP_ROOT/bash4-scan.out"; then
  fail "Bash 4-only construct(s) in git-maintain-repos / lib/common.sh: $(cat "$TMP_ROOT/bash4-scan.out")"
else
  echo "ok: no Bash 4-only constructs in git-maintain-repos or lib/common.sh (#1834)"
fi

# The scan must actually catch the nameref forms (#1874): plant both
# spellings in a scratch file and require the same pattern to match.
printf 'local -n _x="$1"\n' > "$TMP_ROOT/nameref-local.sh"
printf 'declare -n _y="$1"\n' > "$TMP_ROOT/nameref-declare.sh"
if grep -nE '(local|declare|typeset) +-[a-zA-Z]*n([[:space:]]|$)' "$TMP_ROOT/nameref-local.sh" "$TMP_ROOT/nameref-declare.sh" > /dev/null; then
  echo "ok: Bash 4-only scan catches local -n / declare -n namerefs (#1874)"
else
  fail "Bash 4-only scan does not catch planted nameref declarations (#1874)"
fi

# Helper behavior after the nameref removal (#1874): the three
# write-through-name helpers in lib/common.sh must behave exactly as
# they did through namerefs -- array fill with -o separators, the
# arg_once seen-flag (first use marks, a repeat dies), and the
# arg_used accumulator in invocation order.
(
  source "$SELF_DIR/lib/common.sh"
  usage() { :; }
  ARG_PROGRAM=bash32-helpers
  build_name_expr T_EXPR alpha beta gamma
  [ "${T_EXPR[*]}" = "-name alpha -o -name beta -o -name gamma" ] || exit 11
  build_name_expr T_EXPR2 solo
  [ "${T_EXPR2[*]}" = "-name solo" ] || exit 12
  T_SEEN=0
  arg_once --depth T_SEEN || exit 13
  [ "$T_SEEN" -eq 1 ] || exit 14
  ( arg_once --depth T_SEEN ) 2>/dev/null && exit 15
  T_USED=""
  arg_used T_USED --path
  arg_used T_USED --depth
  [ "$T_USED" = "--path --depth" ] || exit 16
  exit 0
)
[ $? -eq 0 ] && echo "ok: common.sh helpers behave identically without namerefs (#1874)" \
  || fail "common.sh helper behavior changed after nameref removal (#1874)"

run_bash32() { # run_bash32 <args...> — like run(), under the builtin mask
  OUT="$(BASH_ENV="$BASH32_GUARD" bash "$SCRIPT" "$@" 2>"$TMP_ROOT/err")"; STATUS=$?
  ERR="$(cat "$TMP_ROOT/err")"
}

# Discovery path (the former mapfile at the discovery site): a dry run
# over the fixture must still find its repo under the mask.
run_bash32 --dry-run --path "$VALID"
[ "$STATUS" -eq 0 ] || fail "Bash 3.2 harness dry-run exited $STATUS (stderr: $ERR)"
case "$OUT" in
  *"1 repos"*) echo "ok: Bash 3.2 harness dry-run discovers the fixture repo" ;;
  *) fail "Bash 3.2 harness dry-run did not report 1 repo (got: $OUT)" ;;
esac

# Failed-repo dedupe path (the former mapfile at the dedupe site): two
# corrupt repos fail, and the driver must aggregate both exactly once.
B32ROOT="$TMP_ROOT/bash32-failrepos"
for r in bad1 bad2; do
  mkdir -p "$B32ROOT/$r"
  git init -q "$B32ROOT/$r"
  git -C "$B32ROOT/$r" config user.email test@example.invalid
  git -C "$B32ROOT/$r" config user.name test
  echo x > "$B32ROOT/$r/file"
  git -C "$B32ROOT/$r" add file
  git -C "$B32ROOT/$r" commit -qm init
  b32blob="$(git -C "$B32ROOT/$r" rev-parse HEAD:file)"
  b32obj="$B32ROOT/$r/.git/objects/${b32blob:0:2}/${b32blob:2}"
  chmod +w "$b32obj"
  printf garbage > "$b32obj"
done
run_bash32 --no-system --path "$B32ROOT" --deep --no-register
[ "$STATUS" -ne 0 ] || fail "Bash 3.2 harness run over two corrupt repos exited 0"
case "$ERR" in
  *"maintenance failed for 2 of 2 repo(s)"*) echo "ok: Bash 3.2 harness aggregates both failed repos" ;;
  *) fail "Bash 3.2 harness did not aggregate both failed repos (stderr: $ERR)" ;;
esac
for r in bad1 bad2; do
  if [ "$(printf '%s\n' "$ERR" | grep -c "failed repo: $B32ROOT/$r\$")" -eq 1 ]; then
    echo "ok: Bash 3.2 harness summary names $r exactly once"
  else
    fail "Bash 3.2 harness summary does not name $r exactly once (stderr: $ERR)"
  fi
done


# ─── --deep downgrades to --safe on a worktree-shared store (#2405) ───
# The help promises the downgrade, but the worker dispatched only on
# DEPTH and ran `gc --prune=now` unconditionally: a fresh unreferenced
# object written from a linked worktree (the window between writing an
# object and recording its ref/index entry) was collected by a direct
# --deep run. Hermetic real-Git fixtures: deep over a linked-worktree
# repo must report the downgrade and preserve the blob; explicit --safe
# preserves it too (control); deep over a single-worktree repo still
# follows the documented deep policy and prunes it (control).
gmr_fixture() { # gmr_fixture <root> [linked] — sets OID_<root-basename> via echo
  local root="$1" linked="${2:-}"
  mkdir -p "$root"
  git init -q "$root/repo"
  git -C "$root/repo" config user.email test@example.invalid
  git -C "$root/repo" config user.name test
  git -C "$root/repo" commit -q --allow-empty -m init
  if [ -n "$linked" ]; then
    git -C "$root/repo" worktree add -q -b fixture "$root/linked" >/dev/null 2>&1
    printf 'fresh unreferenced fixture object' | git -C "$root/linked" hash-object -w --stdin
  else
    printf 'fresh unreferenced fixture object' | git -C "$root/repo" hash-object -w --stdin
  fi
}

WTDEEP="$TMP_ROOT/wt-deep"
wt_oid="$(gmr_fixture "$WTDEEP" linked)"
run --no-system --path "$WTDEEP" --deep --no-follow --no-register --jobs 1
[ "$STATUS" -eq 0 ] || fail "#2405 deep-over-linked run exited $STATUS (stderr: $ERR)"
case "$OUT" in
  *"--deep downgraded to --safe: linked worktrees share this object store"*) echo "ok: #2405 deep over a linked-worktree repo reports the downgrade" ;;
  *) fail "#2405 deep over a linked-worktree repo did not report the downgrade (got: $OUT)" ;;
esac
if git -C "$WTDEEP/linked" cat-file -e "$wt_oid" 2>/dev/null; then
  echo "ok: #2405 fresh blob survives a downgraded deep run"
else
  fail "#2405 fresh blob was pruned despite the linked worktree"
fi

WTSAFE="$TMP_ROOT/wt-safe"
safe_oid="$(gmr_fixture "$WTSAFE" linked)"
run --no-system --path "$WTSAFE" --safe --no-follow --no-register --jobs 1
[ "$STATUS" -eq 0 ] || fail "#2405 safe control run exited $STATUS (stderr: $ERR)"
if git -C "$WTSAFE/linked" cat-file -e "$safe_oid" 2>/dev/null; then
  echo "ok: #2405 fresh blob survives the explicit safe control"
else
  fail "#2405 fresh blob was pruned by the explicit safe control"
fi

WTDEEPC="$TMP_ROOT/wt-deep-control"
deep_oid="$(gmr_fixture "$WTDEEPC")"
run --no-system --path "$WTDEEPC" --deep --no-follow --no-register --jobs 1
[ "$STATUS" -eq 0 ] || fail "#2405 deep control run exited $STATUS (stderr: $ERR)"
case "$OUT" in
  *"downgraded to --safe"*) fail "#2405 single-worktree deep run reported a downgrade (got: $OUT)" ;;
  *) echo "ok: #2405 single-worktree deep run is not downgraded" ;;
esac
if git -C "$WTDEEPC/repo" cat-file -e "$deep_oid" 2>/dev/null; then
  fail "#2405 fresh blob survived the single-worktree deep control (documented deep policy prunes it)"
else
  echo "ok: #2405 fresh blob is pruned by the single-worktree deep control"
fi

# ─── Tab in a repository path survives discovery parsing (#2490) ──────
# git-discover-repos guarantees a tab-containing path byte-for-byte
# (#1921), but the consumer split the record with `cut -f2`, so the
# tab repo was planned under its truncated, nonexistent prefix and
# silently never maintained. The record's path is the remainder after
# the kind field; the dry-run plan must list both repos exactly.
TABSCAN="$TMP_ROOT/tabscan"
tab_repo="$TABSCAN/repo"$'\t'"tab"
mkdir -p "$TABSCAN/plain" "$tab_repo"
git init -q "$TABSCAN/plain"
git init -q "$tab_repo"
run --no-system --path "$TABSCAN" --dry-run
[ "$STATUS" -eq 0 ] || fail "#2490 dry-run exited $STATUS (stderr: $ERR)"
case "$OUT" in
  *"2 repos"*) echo "ok: #2490 dry-run counts both repos" ;;
  *) fail "#2490 dry-run did not count 2 repos (got: $OUT)" ;;
esac
if printf '%s\n' "$OUT" | grep -qF "    $tab_repo"; then
  echo "ok: #2490 dry-run plan lists the tab repo under its exact path"
else
  fail "#2490 dry-run plan does not list the exact tab path (got: $OUT)"
fi
if printf '%s\n' "$OUT" | grep -qF "    $TABSCAN/plain"; then
  echo "ok: #2490 dry-run plan lists the plain repo"
else
  fail "#2490 dry-run plan does not list the plain repo (got: $OUT)"
fi

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "all git-maintain-repos flag-shaped-value checks passed"
harness_summary
