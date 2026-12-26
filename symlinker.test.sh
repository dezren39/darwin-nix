#!/usr/bin/env bash
# Tests for symlinker.sh's undo safety net:
#   #883 — BACKUP: undo records were colon-separated and split at the first
#          colon, so a conflict whose filename contains a colon could never
#          be restored (the original was stranded under its .bak.<ts> name
#          while undo exited 0). v3 records are tab-separated; v2 colon
#          records still parse for colon-free paths.
#   #889 — undo-of-undo files list RELINK before the swapped BACKUP record
#          that frees the link path, so in written order the relink always
#          failed "already exists" and the original was stranded under
#          .bak.<ts> with no symlink recreated. RELINK records are now
#          processed after the BACKUP restores.
#   #886 — RUN_TIMESTAMP has one-second resolution, so a run and its undo
#          started in the same second shared an id and the undo's
#          undo-of-undo header truncated the source undo file before it was
#          read ("0 unlinked", exit 0, records destroyed). Run ids now bump
#          to the next free digits-only value when artifacts already exist.
#   #1092 — the type filter classified symlink targets with GNU-only
#          readlink -f; stock macOS readlink has no -f, its error was
#          swallowed, and --only-dirs silently dropped symlinks to
#          directories (exit 0). -f/-d tests follow symlinks portably;
#          scenario H pins both type filters, incl. a BSD-readlink shim.
#   #1126 — the value options --input-dir/--output-dir/--backup-suffix/
#          --undo assigned unconditionally, so a repeat silently last-won
#          and the first tree (or undo target) was never mentioned. They
#          now reject a repeat at parse time; accumulate flags stay
#          repeatable. Scenario I pins this.
#   #912 — the name-filter flags' empty-occurrence guard tested the
#          cumulative FILTER_* array, so a repeated flag with no values
#          (--exact foo --exact) passed silently; the guard now compares
#          against the count before that occurrence consumed values.
#   #1274 — --backup-suffix accepted a value containing '/', but the
#          suffix is spliced onto the conflict path, so a slash suffix
#          moved --force backups outside the output dir (and aimed the
#          --skip-backup rm -rf there too). It is now rejected at parse
#          time. Scenario K pins this.
#   #1280 — a broken symlink in --input-dir failed realpath in the
#          forward scan and the bare `|| continue` dropped it uncounted:
#          a mixed input summary omitted it entirely and a broken-only
#          input reported "Nothing found". Unresolvable entries are now
#          named in an Unresolvable report and counted in the summary;
#          they are still never linked. Scenario L pins this.
#   #1335 — the forward scan read its input find enumeration from a
#          process substitution, whose exit status cannot reach the
#          script, so a failed enumeration (an execute-only input dir
#          passes the cd validation but cannot be listed) ran the loop
#          zero times and reported "Nothing found" at exit 0. The
#          enumeration is now captured to a file and its status
#          checked (#1325 pattern): a failure exits non-zero with
#          symlinker's own stderr error. Scenario M pins this.
#   #1730 — forward-only options (--input-dir, --exclude, filters, ...)
#          were accepted alongside --undo and silently ignored, so a
#          caller could believe a path/filter constrained an undo that
#          can unlink unrelated symlinks. They now reject at parse time
#          (exit 2, naming the flag and --undo mode) in either argument
#          order; undo-valid controls stay accepted. Scenario O pins
#          this, and earlier undo scenarios no longer pass --no-input
#          (a forward-only flag) to undo runs.
#   #1738 -- --simple was left out of the #1730 refusal list: it is only
#          consumed by describe() on the forward path, so --undo --simple
#          was silently byte-identical, and the usage UNDO list still
#          claimed --simple and --no-input/--yes for undo. --simple now
#          rejects in undo like the other forward-only flags, and the
#          usage UNDO list no longer claims either. Scenario P pins this.
#   #1750 -- --skip-restore is undo-only (its only consumer is the undo
#          branch's BACKUP-record restore handling), but it was accepted
#          in forward mode and silently ignored at exit 0 -- the mirror
#          of #1730/#1738. It now rejects at parse time (exit 2, naming
#          the flag and that it is undo-only) when no --undo is given,
#          in either argument order; --undo <ts> --skip-restore and
#          --skip-restore --undo <ts> stay valid. Scenario Q pins this.
#   #2016 — the v3 undo header wrote skip-conflict/strict but the undo
#          reader never parsed them, and it parsed input-dir/output-dir/
#          force into variables nothing consumed. The contract is now
#          recorded in symlinker.sh: all header keys are audit metadata
#          (parsed + logged on undo, never behaviour inputs; undo is
#          governed only by the undo invocation's own flags, with
#          skip-backup keeping its DELETE-diagnostic effect). Scenario
#          T pins the writer/reader round-trip, including undo-of-undo
#          and a hand-written header whose strict=true is not adopted.
#   #2303 — the LOG_DIR mkdir was unchecked (no set -e), so a failed
#          mkdir (XDG_CACHE_HOME a file / read-only / full) let the
#          destructive forward path run with no undo/log artifacts at
#          all, reporting success. It now fails closed before any
#          mutation. Scenario U pins this.
#   #2338 — PR #2304 silently dropped symlinker.sh's executable bit
#          (100755 -> 100644). The suite drives the script via
#          `bash "$SCRIPT"`, so the direct-execution path broke
#          silently. The bit is restored, and the mode check below
#          (before Scenario A) pins it.
# This drives the REAL symlinker.sh (no pasted copies) against temp dirs.
# The #886 scenario stubs `date` so every invocation lands in the same
# "second" deterministically.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SELF_DIR/symlinker.sh"

# Shared hermetic harness (design #1473; #2418 batch 5): scratch
# HOME/TMPDIR/XDG under one root, removed by its EXIT trap.
# shellcheck source=lib/test-harness.sh
. "$SELF_DIR/lib/test-harness.sh"
harness_init
TMP_ROOT="$HARNESS_ROOT"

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

# ─── Mode pin (#2338): symlinker.sh is a directly-invoked operator script ──
# Its executable bit is part of the contract: `./symlinker.sh` must work
# without a `bash` prefix. Pin it so a future mode drop fails here instead
# of shipping silently (this suite itself cannot see the drop — it drives
# the script via `bash "$SCRIPT"`).
#   #2398 — v3 undo records wrote path fields raw, tab-separated, so a
#          tab inside a filename was read back as the field separator:
#          undo reported the wrong paths ("Already gone: .../a",
#          "Backup gone: b<TAB>...") and left the replacement symlink
#          and backup in place. v4 escapes every path field (backslash,
#          tab, newline, CR) so the separator is unambiguous; v1/v2/v3
#          files keep their historical parsing. Scenario W pins the
#          tab-filename round-trip, including undo-of-undo.
#   #2389 — undo's BACKUP existence checks used [[ -e "$backup" ]], which
#          follows the link target, so a backup that is itself a dangling
#          symlink (preserved by --force from a dangling destination) was
#          reported "Backup gone" and never restored. The checks now
#          accept -e or -L, like the forward path already did. Scenario V
#          pins the dangling-backup round-trip (dry-run + real undo).
check "mode: symlinker.sh is directly executable (#2338)" test -x "$SCRIPT"

undo_ts_of() { # undo_ts_of <cache-dir> — basename of the single .undo file
  local f
  f="$(ls "$1"/symlinker/*.undo 2>/dev/null | head -1)"
  [[ -n "$f" ]] && basename "$f" .undo
}

# ─── Scenario A (#883): colon + plain conflicts round-trip ──────────────────
A="$TMP_ROOT/a"; mkdir -p "$A/in" "$A/out" "$A/cache"
printf 'new\n' > "$A/in/a:b.txt";  printf 'old-colon\n' > "$A/out/a:b.txt"
printf 'new\n' > "$A/in/plain.txt"; printf 'old-plain\n' > "$A/out/plain.txt"

XDG_CACHE_HOME="$A/cache" bash "$SCRIPT" --input-dir "$A/in" --output-dir "$A/out" \
  --force --no-input >"$A/run.log" 2>&1 || fail "A: link run exited non-zero"
ts_a="$(undo_ts_of "$A/cache")"
[[ -n "$ts_a" ]] || fail "A: no undo file written"

# v3 BACKUP records are tab-separated (a literal tab between the two paths)
if grep -q $'^BACKUP:.*\t' "$A/cache/symlinker/$ts_a.undo" 2>/dev/null; then
  echo "ok: A: BACKUP records are tab-separated"
else
  fail "A: BACKUP records are not tab-separated"
fi

XDG_CACHE_HOME="$A/cache" bash "$SCRIPT" --undo "$ts_a" >"$A/undo.log" 2>&1 \
  || fail "A: undo of a fully restorable run exited non-zero"
check "A: colon file restored byte-for-byte" cmp -s "$A/out/a:b.txt" <(printf 'old-colon\n')
check "A: plain file restored byte-for-byte" cmp -s "$A/out/plain.txt" <(printf 'old-plain\n')
[[ ! -L "$A/out/a:b.txt" ]] || fail "A: colon file is still a symlink after undo"
[[ ! -e "$A/out/a:b.txt.bak.$ts_a" ]] || fail "A: colon backup left stranded after undo"

# ─── Scenario B (#883): legacy v2 colon-format undo file still parses ───────
B="$TMP_ROOT/b"; mkdir -p "$B/in" "$B/out" "$B/cache/symlinker"
printf 'new\n' > "$B/in/legacy.txt"
ln -s "$B/in/legacy.txt" "$B/out/legacy.txt"
printf 'old-legacy\n' > "$B/out/legacy.txt.bak.1600000000"
{
  echo "# UNDO_VERSION:2"
  echo "# symlinker undo — 1600000000"
  printf 'SYMLINK:%s\t%s\n' "$B/out/legacy.txt" "$B/in/legacy.txt"
  echo "BACKUP:$B/out/legacy.txt:$B/out/legacy.txt.bak.1600000000"
} > "$B/cache/symlinker/1600000000.undo"

XDG_CACHE_HOME="$B/cache" bash "$SCRIPT" --undo 1600000000 >"$B/undo.log" 2>&1 \
  || fail "B: undo of a legacy v2 file exited non-zero"
check "B: legacy colon-format backup restored" cmp -s "$B/out/legacy.txt" <(printf 'old-legacy\n')

# ─── Scenario C (#883): an irrecoverable undo exits non-zero ────────────────
C="$TMP_ROOT/c"; mkdir -p "$C/in" "$C/out" "$C/cache"
printf 'new\n' > "$C/in/gone.txt"; printf 'old-gone\n' > "$C/out/gone.txt"
XDG_CACHE_HOME="$C/cache" bash "$SCRIPT" --input-dir "$C/in" --output-dir "$C/out" \
  --force --no-input >"$C/run.log" 2>&1 || fail "C: link run exited non-zero"
ts_c="$(undo_ts_of "$C/cache")"
rm -f "$C/out/gone.txt.bak.$ts_c" # the backup is lost before the undo runs
if XDG_CACHE_HOME="$C/cache" bash "$SCRIPT" --undo "$ts_c" >"$C/undo.log" 2>&1; then
  fail "C: undo with an irrecoverable restore exited 0"
else
  echo "ok: C: undo with an irrecoverable restore exits non-zero"
fi
grep -q "irrecoverable" "$C/undo.log" || fail "C: undo did not report the irrecoverable restore"

# ─── Scenario D (#886): same-second runs/undo keep separate artifacts ───────
D="$TMP_ROOT/d"; mkdir -p "$D/bin" "$D/cache"
REAL_DATE="$(command -v date)"
{
  # The stub is executed by name via PATH (symlinker.sh's `date +%s`),
  # so its shebang must name an interpreter that exists in every
  # environment the suite runs in: /usr/bin/env does NOT exist inside
  # the nix build sandbox, which made this stub die with "bad
  # interpreter" there and failed all of Scenario D in the flake
  # check while the direct run passed (#1094). The resolved bash
  # path works in both (store bash in the sandbox, system bash out).
  echo "#!$(command -v bash)"
  echo 'if [[ "$*" == "+%s" ]]; then echo 1700000000; else exec "'"$REAL_DATE"'" "$@"; fi'
} > "$D/bin/date"
chmod +x "$D/bin/date"
run_stubbed() { PATH="$D/bin:$PATH" XDG_CACHE_HOME="$D/cache" bash "$SCRIPT" "$@"; }

mkdir -p "$D/in1" "$D/out1" "$D/in2" "$D/out2"
printf 'new1\n' > "$D/in1/f.txt"; printf 'old1\n' > "$D/out1/f.txt"
printf 'new2\n' > "$D/in2/f.txt"; printf 'old2\n' > "$D/out2/f.txt"

run_stubbed --input-dir "$D/in1" --output-dir "$D/out1" --force --no-input >"$D/run1.log" 2>&1 \
  || fail "D: first run exited non-zero"
run_stubbed --input-dir "$D/in2" --output-dir "$D/out2" --force --no-input >"$D/run2.log" 2>&1 \
  || fail "D: second run exited non-zero"

check "D: first run kept its undo file" test -f "$D/cache/symlinker/1700000000.undo"
check "D: second run got the bumped id" test -f "$D/cache/symlinker/1700000001.undo"
grep -q "SYMLINK:$D/out1/f.txt" "$D/cache/symlinker/1700000000.undo" \
  || fail "D: first run's undo records were overwritten by the second run"
grep -q "SYMLINK:$D/out2/f.txt" "$D/cache/symlinker/1700000001.undo" \
  || fail "D: second run's undo records missing from its bumped undo file"

# The undo runs in the same "second" too: it must not truncate its source.
run_stubbed --undo 1700000000 >"$D/undo1.log" 2>&1 \
  || fail "D: same-second undo exited non-zero"
check "D: same-second undo restored the original" cmp -s "$D/out1/f.txt" <(printf 'old1\n')
[[ ! -L "$D/out1/f.txt" ]] || fail "D: same-second undo left the symlink in place"
grep -q "SYMLINK:$D/out1/f.txt" "$D/cache/symlinker/1700000000.undo" \
  || fail "D: same-second undo destroyed the source undo file"

# ─── Scenario E (#889): run → undo → undo-of-undo round-trip ───────────────
E="$TMP_ROOT/e"; mkdir -p "$E/in" "$E/out" "$E/cache"
printf 'new\n' > "$E/in/plain.txt"; printf 'old\n' > "$E/out/plain.txt"

XDG_CACHE_HOME="$E/cache" bash "$SCRIPT" --input-dir "$E/in" --output-dir "$E/out" \
  --force --no-input >"$E/run.log" 2>&1 || fail "E: link run exited non-zero"
ts_e="$(undo_ts_of "$E/cache")"
[[ -n "$ts_e" ]] || fail "E: no undo file written"
sleep 1

XDG_CACHE_HOME="$E/cache" bash "$SCRIPT" --undo "$ts_e" >"$E/undo.log" 2>&1 \
  || fail "E: undo exited non-zero"
check "E: undo restored the original" cmp -s "$E/out/plain.txt" <(printf 'old\n')
sleep 1

# The undo-of-undo file is the .undo file that is not the run's own.
ts_eu=""
for f in "$E/cache"/symlinker/*.undo; do
  b="$(basename "$f" .undo)"
  [[ "$b" != "$ts_e" ]] && ts_eu="$b"
done
[[ -n "$ts_eu" ]] || fail "E: no undo-of-undo file written"

XDG_CACHE_HOME="$E/cache" bash "$SCRIPT" --undo "$ts_eu" >"$E/undo2.log" 2>&1 \
  || fail "E: undo-of-undo of a --force run exited non-zero"
check "E: undo-of-undo recreated the symlink" test -L "$E/out/plain.txt"
if [[ -L "$E/out/plain.txt" && "$(readlink "$E/out/plain.txt")" == "$E/in/plain.txt" ]]; then
  echo "ok: E: recreated symlink points at the input file"
else
  fail "E: recreated symlink does not point at the input file"
fi
check "E: original left under its .bak.<run-ts> name" \
  cmp -s "$E/out/plain.txt.bak.$ts_e" <(printf 'old\n')

# ─── Scenario F (#912): repeated filter flag with no values errors ──────────
# The empty-occurrence guard used to test the cumulative FILTER_* array, so
# `--exact foo --exact` passed silently. Each occurrence must consume at
# least one value of its own.
F="$TMP_ROOT/f"; mkdir -p "$F/in" "$F/out" "$F/cache"
printf 'x\n' > "$F/in/foo"; printf 'x\n' > "$F/in/bar"
f_run() { XDG_CACHE_HOME="$F/cache" bash "$SCRIPT" --input-dir "$F/in" --output-dir "$F/out" --dry-run "$@" >/dev/null 2>"$F/err"; }
f_expect_error() { # f_expect_error <desc> <message> <args...>
  local desc="$1" msg="$2"; shift 2
  if f_run "$@"; then
    fail "F: $desc — expected exit 1, got 0"
  elif grep -qF -- "$msg" "$F/err"; then
    echo "ok: F: $desc"
  else
    fail "F: $desc — expected error '$msg', got: $(cat "$F/err")"
  fi
}
f_expect_error "repeated --exact with no values errors" "--exact requires at least one value" --exact foo --exact
f_expect_error "repeated --prefix with no values errors" "--prefix/--starts-with requires at least one value" --prefix f --prefix
f_expect_error "repeated --suffix with no values errors" "--suffix/--ends-with requires at least one value" --suffix o --suffix
f_expect_error "repeated --regex with no values errors" "--regex requires at least one value" --regex 'f.o' --regex
f_expect_error "repeated --match with no values errors" "--match requires at least one value" --match o --match --force
f_expect_error "first-use empty --exact still errors" "--exact requires at least one value" --exact
if f_run --exact foo --exact bar; then
  echo "ok: F: repeated --exact with values on both occurrences still passes"
else
  fail "F: repeated --exact with values on both occurrences should pass"
fi

# ─── Scenario G (#930): flag-shaped values for value-taking options error ──
# --input-dir --dry-run used to swallow --dry-run as the input dir, so the
# preview flag was discarded. Every value-taking option must reject a
# following token starting with '-' in its missing-value error shape.
G="$TMP_ROOT/g"; mkdir -p "$G/in" "$G/out" "$G/cache"
printf 'x\n' > "$G/in/foo"
g_run() { XDG_CACHE_HOME="$G/cache" bash "$SCRIPT" "$@" >/dev/null 2>"$G/err"; }
g_expect_error() { # g_expect_error <desc> <message> <args...>
  local desc="$1" msg="$2"; shift 2
  if g_run "$@"; then
    fail "G: $desc — expected exit 1, got 0"
  elif grep -qF -- "$msg" "$G/err"; then
    echo "ok: G: $desc"
  else
    fail "G: $desc — expected error '$msg', got: $(cat "$G/err")"
  fi
}
g_expect_error "--input-dir --dry-run errors" "Error: --input-dir requires a value" --input-dir --dry-run
g_expect_error "--output-dir --force errors" "Error: --output-dir requires a value" --input-dir "$G/in" --output-dir --force
g_expect_error "--backup-suffix --dry-run errors" "Error: --backup-suffix requires a value" --input-dir "$G/in" --output-dir "$G/out" --backup-suffix --dry-run
g_expect_error "--undo --dry-run errors" "Error: --undo requires a timestamp" --input-dir "$G/in" --output-dir "$G/out" --undo --dry-run
g_expect_error "--exclude --dry-run errors" "Error: --exclude requires a value" --input-dir "$G/in" --output-dir "$G/out" --exclude --dry-run
check "G: error runs wrote no links" test -z "$(ls -A "$G/out")"
if g_run --input-dir "$G/in" --output-dir "$G/out" --dry-run; then
  echo "ok: G: valid values still parse (--dry-run run passes)"
else
  fail "G: valid --input-dir/--output-dir values should still pass"
fi


# ─── Scenario H (#1092): type filters classify symlinks portably ───────────
# Fixture: real dir, plain file, symlink-to-dir, symlink-to-file, broken
# symlink. --only-dirs must link realdir + linkdir; --only-files must link
# plain.txt + linkfile; the broken symlink matches neither. The same
# expectations must hold under a BSD-readlink shim (rejects -f), which is
# what stock macOS does to the old readlink -f classification.
H="$TMP_ROOT/h"; mkdir -p "$H/in/realdir" "$H/bin" "$H/cache"
printf 'x\n' > "$H/in/plain.txt"
ln -s "$H/in/realdir"   "$H/in/linkdir"
ln -s "$H/in/plain.txt" "$H/in/linkfile"
ln -s "$H/in/missing"   "$H/in/broken"
REAL_READLINK="$(command -v readlink)"
{
  echo "#!$(command -v bash)"
  echo 'for a in "$@"; do if [[ "$a" == "-f" ]]; then echo "readlink: illegal option -- f" >&2; exit 1; fi; done'
  echo 'exec "'"$REAL_READLINK"'" "$@"'
} > "$H/bin/readlink"
chmod +x "$H/bin/readlink"
h_run() { # h_run <outdir> <filter> [extra PATH prefix]
  local out="$1" filter="$2" prefix="${3:-}"
  mkdir -p "$out"
  if [[ -n "$prefix" ]]; then
    PATH="$prefix:$PATH" XDG_CACHE_HOME="$H/cache" bash "$SCRIPT" --input-dir "$H/in" --output-dir "$out" "$filter" --no-input >"$out.log" 2>&1
  else
    XDG_CACHE_HOME="$H/cache" bash "$SCRIPT" --input-dir "$H/in" --output-dir "$out" "$filter" --no-input >"$out.log" 2>&1
  fi
}
h_expect_dirs() { # h_expect_dirs <desc> <outdir>
  check "H: $1 links the real dir"   test -L "$2/realdir"
  check "H: $1 links symlink-to-dir" test -L "$2/linkdir"
  [[ ! -e "$2/plain.txt" && ! -L "$2/plain.txt" ]] || fail "H: $1 --only-dirs linked a plain file"
  [[ ! -e "$2/linkfile" && ! -L "$2/linkfile" ]] || fail "H: $1 --only-dirs linked a symlink-to-file"
  [[ ! -e "$2/broken" && ! -L "$2/broken" ]] || fail "H: $1 --only-dirs linked a broken symlink"
}
h_expect_files() { # h_expect_files <desc> <outdir>
  check "H: $1 links the plain file"   test -L "$2/plain.txt"
  check "H: $1 links symlink-to-file"  test -L "$2/linkfile"
  [[ ! -e "$2/realdir" && ! -L "$2/realdir" ]] || fail "H: $1 --only-files linked a real dir"
  [[ ! -e "$2/linkdir" && ! -L "$2/linkdir" ]] || fail "H: $1 --only-files linked a symlink-to-dir"
  [[ ! -e "$2/broken" && ! -L "$2/broken" ]] || fail "H: $1 --only-files linked a broken symlink"
}
h_run "$H/out-dirs" --only-dirs || fail "H: GNU --only-dirs run exited non-zero"
h_expect_dirs "GNU --only-dirs" "$H/out-dirs"
h_run "$H/out-dirs-bsd" --only-dirs "$H/bin" || fail "H: BSD-shim --only-dirs run exited non-zero"
h_expect_dirs "BSD-shim --only-dirs" "$H/out-dirs-bsd"
h_run "$H/out-files" --only-files || fail "H: GNU --only-files run exited non-zero"
h_expect_files "GNU --only-files" "$H/out-files"
h_run "$H/out-files-bsd" --only-files "$H/bin" || fail "H: BSD-shim --only-files run exited non-zero"
h_expect_files "BSD-shim --only-files" "$H/out-files-bsd"

# ─── Scenario I (#1126): repeated value options rejected at parse time ───
# --input-dir/--output-dir/--backup-suffix/--undo each assigned
# unconditionally, so a repeat silently discarded the first value: a
# duplicated --input-dir linked the second tree only, and a duplicated
# --undo undid the second run instead of the first. Each repeat must now
# fail at parse time (exit 1, naming the option and the only-once rule),
# before any linking or undo work; accumulate flags stay repeatable.
I="$TMP_ROOT/i"; mkdir -p "$I/in" "$I/in2" "$I/out" "$I/cache"
printf 'x\n' > "$I/in/foo"; printf 'y\n' > "$I/in2/bar"
i_run() { XDG_CACHE_HOME="$I/cache" bash "$SCRIPT" "$@" >/dev/null 2>"$I/err"; }
i_expect_error() { # i_expect_error <desc> <message> <args...>
  local desc="$1" msg="$2"; shift 2
  if i_run "$@"; then
    fail "I: $desc — expected exit 1, got 0"
  elif grep -qF -- "$msg" "$I/err"; then
    echo "ok: I: $desc"
  else
    fail "I: $desc — expected error '$msg', got: $(cat "$I/err")"
  fi
}
i_expect_error "repeated --input-dir errors" "Error: --input-dir may be given only once" --input-dir "$I/in" --input-dir "$I/in2" --output-dir "$I/out" --dry-run
i_expect_error "repeated --output-dir errors" "Error: --output-dir may be given only once" --input-dir "$I/in" --output-dir "$I/out" --output-dir "$I/out"
i_expect_error "repeated --backup-suffix errors" "Error: --backup-suffix may be given only once" --input-dir "$I/in" --output-dir "$I/out" --backup-suffix .bak.one --backup-suffix .bak.two
i_expect_error "repeated --undo errors" "Error: --undo may be given only once" --undo 1111111111 --undo 2222222222 --dry-run
check "I: rejected repeats wrote no links" test -z "$(ls -A "$I/out")"
if i_run --input-dir "$I/in" --output-dir "$I/out" --dry-run --exclude foo --exclude bar --exact foo --exact foo; then
  echo "ok: I: accumulate flags (--exclude/--exact) still repeat"
else
  fail "I: accumulate flags (--exclude/--exact) should still repeat: $(cat "$I/err")"
fi

# ─── Scenario J (#1220): empty multi-value filter values error ────────────
# --prefix "" used to count as a value for the #912 guard and then plan an
# unfiltered run. Every multi-value collector must reject an empty value
# at parse time naming the option.
J="$TMP_ROOT/j"; mkdir -p "$J/in" "$J/out" "$J/cache"
printf 'x\n' > "$J/in/foo"; printf 'x\n' > "$J/in/bar"
j_run() { XDG_CACHE_HOME="$J/cache" bash "$SCRIPT" --input-dir "$J/in" --output-dir "$J/out" --dry-run "$@" >/dev/null 2>"$J/err"; }
j_expect_error() { # j_expect_error <desc> <message> <args...>
  local desc="$1" msg="$2"; shift 2
  if j_run "$@"; then
    fail "J: $desc — expected exit 1, got 0"
  elif grep -qF -- "$msg" "$J/err"; then
    echo "ok: J: $desc"
  else
    fail "J: $desc — expected error '$msg', got: $(cat "$J/err")"
  fi
}
j_expect_error "empty --prefix errors" "--prefix/--starts-with requires a non-empty value" --prefix ''
j_expect_error "empty --starts-with errors" "--prefix/--starts-with requires a non-empty value" --starts-with ''
j_expect_error "empty --suffix errors" "--suffix/--ends-with requires a non-empty value" --suffix ''
j_expect_error "empty --ends-with errors" "--suffix/--ends-with requires a non-empty value" --ends-with ''
j_expect_error "empty --exact errors" "--exact requires a non-empty value" --exact ''
j_expect_error "empty --regex errors" "--regex requires a non-empty value" --regex ''
j_expect_error "empty --match errors" "--match requires a non-empty value" --match ''
j_expect_error "empty value after a real --prefix value errors" "--prefix/--starts-with requires a non-empty value" --prefix f ''
check "J: rejected empty filters wrote no links" test -z "$(ls -A "$J/out")"

# ─── Scenario K (#1274): slash in --backup-suffix rejected at parse time ──
# The suffix is concatenated onto the conflict path (bak="${lnk}<suffix>")
# and handed to mv (and, with --skip-backup, to rm -rf), so '/../x' used
# to move the backup outside the output dir at exit 0. Any '/' in the
# value must fail at parse time, before any work: error naming the
# option, exit 1, no symlink created, conflict untouched. A normal
# suffix (.old) must still back up alongside the link as today.
K="$TMP_ROOT/k"; mkdir -p "$K/in/tool" "$K/out/tool" "$K/cache"
printf 'original\n' > "$K/out/tool/keep.txt"
printf 'new\n' > "$K/in/tool/new.txt"
k_run() { XDG_CACHE_HOME="$K/cache" bash "$SCRIPT" --input-dir "$K/in" --output-dir "$K/out" --force --yes "$@" >"$K/log" 2>"$K/err"; }
if k_run --backup-suffix '/../x'; then
  fail "K: slash --backup-suffix should exit 1, got 0"
elif grep -qF "Error: --backup-suffix must not contain '/'" "$K/err"; then
  echo "ok: K: slash --backup-suffix rejected at parse time naming the option"
else
  fail "K: slash --backup-suffix — expected parse error naming --backup-suffix, got: $(cat "$K/err")"
fi
check "K: rejected run created no symlink" test ! -L "$K/out/tool"
check "K: rejected run left the conflict dir in place" test -d "$K/out/tool"
check "K: rejected run left conflict contents untouched" grep -qx original "$K/out/tool/keep.txt"
[[ ! -e "$TMP_ROOT/x" && ! -e "$K/x" ]] || fail "K: rejected run created an escaped backup path"
if k_run --backup-suffix '/../../escape/moved'; then
  fail "K: multi-step slash --backup-suffix should exit 1, got 0"
else
  echo "ok: K: multi-step slash --backup-suffix also rejected"
fi
check "K: conflict still untouched after second rejection" grep -qx original "$K/out/tool/keep.txt"
if k_run --backup-suffix .old; then
  echo "ok: K: normal --backup-suffix .old run passes"
else
  fail "K: normal --backup-suffix .old should pass: $(cat "$K/err") $(cat "$K/log")"
fi
check "K: normal suffix created the symlink" test -L "$K/out/tool"
check "K: normal suffix backed up alongside the link" test -d "$K/out/tool.old"
check "K: normal suffix backup kept the conflict contents" grep -qx original "$K/out/tool.old/keep.txt"

# ─── Scenario L (#1280): broken symlink in --input-dir is accounted for ──
# The unfiltered forward scan resolved each entry with
# `realpath "$entry" || continue`; a broken symlink fails realpath, so it
# was dropped with no counter, no name, and — when it was the only
# entry — a false "Nothing found" at exit 0. It must be named in an
# Unresolvable report, counted in the summary, and never linked.
L="$TMP_ROOT/l"; mkdir -p "$L/in" "$L/in2" "$L/out" "$L/out2" "$L/cache"
printf 'x\n' > "$L/in/real.txt"
ln -s "$L/missing-target" "$L/in/broken.txt"
ln -s "$L/missing-target" "$L/in2/broken.txt"
l_run() { XDG_CACHE_HOME="$L/cache" bash "$SCRIPT" "$@"; }
if l_run --input-dir "$L/in" --output-dir "$L/out" --dry-run --no-input >"$L/mixed.log" 2>&1; then
  echo "ok: L: mixed dry-run exits 0"
else
  fail "L: mixed dry-run should exit 0: $(cat "$L/mixed.log")"
fi
grep -q "broken.txt" "$L/mixed.log" || fail "L: mixed output does not name the broken symlink"
grep -q "1 to create" "$L/mixed.log" || fail "L: mixed output lost the resolvable entry"
grep -q "1 unresolvable" "$L/mixed.log" || fail "L: mixed summary does not count 1 unresolvable: $(cat "$L/mixed.log")"
if l_run --input-dir "$L/in" --output-dir "$L/out" --no-input >"$L/real.log" 2>&1; then
  echo "ok: L: mixed real run exits 0"
else
  fail "L: mixed real run should exit 0: $(cat "$L/real.log")"
fi
check "L: mixed real run links the resolvable entry" test -L "$L/out/real.txt"
[[ ! -e "$L/out/broken.txt" && ! -L "$L/out/broken.txt" ]] || fail "L: broken symlink was linked"
grep -q "1 unresolvable" "$L/real.log" || fail "L: mixed real-run summary does not count 1 unresolvable"
if l_run --input-dir "$L/in2" --output-dir "$L/out2" --dry-run --no-input >"$L/only.log" 2>&1; then
  echo "ok: L: broken-only dry-run exits 0"
else
  fail "L: broken-only dry-run should exit 0: $(cat "$L/only.log")"
fi
grep -q "broken.txt" "$L/only.log" || fail "L: broken-only output does not name the broken symlink"
grep -q "1 unresolvable" "$L/only.log" || fail "L: broken-only summary does not count 1 unresolvable: $(cat "$L/only.log")"
if grep -q "Nothing found" "$L/only.log"; then
  fail "L: broken-only output still prints Nothing found"
else
  echo "ok: L: broken-only output does not print Nothing found"
fi
check "L: broken-only run linked nothing" test -z "$(ls -A "$L/out2")"

# ─── Scenario M (#1335): failed find enumeration is not "Nothing found" ──
# The scan loop fed from a process substitution carrying find's output,
# so a failed enumeration reached neither the exit code nor the
# report: an execute-only --input-dir (cd-able, not listable) printed
# "Nothing found" and exited 0. A find shim fails only for the exact
# canonical input path, regardless of the privileges the suite runs
# with (a chmod fixture does not stop root — the #1257 lesson, same
# pattern as git-discover-repos' #1325 shim); a real execute-only
# fixture pins the probe case for non-root suites.
M="$TMP_ROOT/m"; mkdir -p "$M/in" "$M/empty" "$M/out" "$M/out2" "$M/cache"
printf 'x\n' > "$M/in/alpha"
printf 'y\n' > "$M/in/beta"
M_CANON="$(cd "$M/in" && pwd -P)"
m_run() { XDG_CACHE_HOME="$M/cache" bash "$SCRIPT" "$@"; }
m_find_shim_dir="$TMP_ROOT/m-find-shim"; mkdir -p "$m_find_shim_dir"
m_real_find="$(command -v find)"
cat > "$m_find_shim_dir/find" <<SHIM_EOF
#!/bin/sh
for arg in "\$@"; do
  if [ "\$arg" = "$M_CANON" ]; then
    echo "find: $M_CANON: Permission denied (shimmed failure)" >&2
    exit 1
  fi
done
exec $m_real_find "\$@"
SHIM_EOF
chmod +x "$m_find_shim_dir/find"
if PATH="$m_find_shim_dir:$PATH" XDG_CACHE_HOME="$M/cache" bash "$SCRIPT" --input-dir "$M/in" --output-dir "$M/out" --dry-run --no-input >"$M/fail.log" 2>"$M/fail.err"; then
  fail "M: failed enumeration should exit non-zero: $(cat "$M/fail.log")"
else
  echo "ok: M: failed enumeration exits non-zero"
fi
grep -q "failed to enumerate: $M_CANON" "$M/fail.err" || fail "M: failed enumeration not named as symlinker's own error on stderr: $(cat "$M/fail.err")"
if grep -q "Nothing found" "$M/fail.log"; then
  fail "M: failed enumeration still prints Nothing found"
else
  echo "ok: M: failed enumeration does not print Nothing found"
fi
check "M: failed enumeration linked nothing" test -z "$(ls -A "$M/out")"
rm -f "$m_find_shim_dir/find"
if [ "$(id -u)" -ne 0 ]; then
  chmod 111 "$M/in"
  if m_run --input-dir "$M/in" --output-dir "$M/out" --dry-run --no-input >"$M/real.log" 2>"$M/real.err"; then
    fail "M: execute-only input should exit non-zero: $(cat "$M/real.log")"
  else
    echo "ok: M: execute-only input exits non-zero"
  fi
  chmod 755 "$M/in"
  grep -q "failed to enumerate:" "$M/real.err" || fail "M: execute-only failure not named on stderr: $(cat "$M/real.err")"
  if grep -q "Nothing found" "$M/real.log"; then
    fail "M: execute-only run still prints Nothing found"
  fi
fi
if m_run --input-dir "$M/empty" --output-dir "$M/out2" --dry-run --no-input >"$M/empty.log" 2>&1; then
  echo "ok: M: empty input exits 0"
else
  fail "M: empty input should exit 0: $(cat "$M/empty.log")"
fi
grep -q "Nothing found" "$M/empty.log" || fail "M: empty input no longer prints Nothing found"
if m_run --input-dir "$M/in" --output-dir "$M/out" --dry-run --no-input >"$M/ok.log" 2>&1; then
  echo "ok: M: readable input exits 0"
else
  fail "M: readable input should exit 0: $(cat "$M/ok.log")"
fi
grep -q "2 to create" "$M/ok.log" || fail "M: readable input no longer scans both entries: $(cat "$M/ok.log")"

# ─── Scenario N (#1254): invalid --regex pattern errors at parse time ───
# An invalid ERE used to collapse into "no match" in name_matches_filters
# (bash =~ status 2), so `--regex '['` reported "Nothing matched" and
# exited 0, indistinguishable from a valid pattern matching nothing.
N="$TMP_ROOT/n"; mkdir -p "$N/in" "$N/out" "$N/cache"
printf 'x\n' > "$N/in/alpha"; printf 'x\n' > "$N/in/beta"
n_run() { XDG_CACHE_HOME="$N/cache" bash "$SCRIPT" --input-dir "$N/in" --output-dir "$N/out" --dry-run --no-input "$@" >"$N/out.log" 2>"$N/err"; }
n_expect_error() { # n_expect_error <desc> <pattern> <args...>
  local desc="$1" pat="$2"; shift 2
  if n_run "$@"; then
    fail "N: $desc — expected non-zero exit, got 0"
  elif grep -qF -- "$pat" "$N/err"; then
    echo "ok: N: $desc"
  else
    fail "N: $desc — expected stderr naming '$pat', got: $(cat "$N/err")"
  fi
}
n_expect_error "invalid --regex '[' errors naming the pattern" "[" --regex '['
n_expect_error "invalid --regex '(' errors naming the pattern" "(" --regex '('
n_expect_error "invalid --regex 'a{2,1}' errors naming the pattern" "a{2,1}" --regex 'a{2,1}'
n_expect_error "invalid second --regex value errors naming that pattern" "[" --regex '^alpha' '['
check "N: rejected invalid patterns wrote no links" test -z "$(ls -A "$N/out")"
if n_run --regex '^zzz'; then
  echo "ok: N: valid no-match --regex still exits 0"
else
  fail "N: valid no-match --regex should exit 0: $(cat "$N/err")"
fi
grep -q "Nothing matched" "$N/out.log" || fail "N: valid no-match no longer prints Nothing matched: $(cat "$N/out.log")"
if n_run --regex '^alpha'; then
  echo "ok: N: valid matching --regex still exits 0"
else
  fail "N: valid matching --regex should exit 0: $(cat "$N/err")"
fi
grep -q "1 to create" "$N/out.log" || fail "N: valid matching --regex no longer plans 1 link: $(cat "$N/out.log")"


# ─── Scenario O (#1730): forward-only flags rejected in --undo mode ───────
# --undo accepted forward-path/filter options and silently ignored them:
# `--undo <ts> --dry-run --input-dir /nonexistent --exclude example.txt`
# exited 0 and printed "Would unlink". Every forward-only option must now
# reject at parse time — exit 2, error naming the flag and --undo mode,
# in either argument order, with no undo action performed. The undo-valid
# controls (--dry-run/--force/--verbose/--strict/--skip-restore) and
# --help stay accepted.
O="$TMP_ROOT/o"; mkdir -p "$O/in" "$O/out" "$O/cache"
printf 'new\n' > "$O/in/example.txt"
XDG_CACHE_HOME="$O/cache" bash "$SCRIPT" --input-dir "$O/in" --output-dir "$O/out" \
  --no-input >"$O/run.log" 2>&1 || fail "O: link run exited non-zero"
ts_o="$(undo_ts_of "$O/cache")"
[[ -n "$ts_o" ]] || fail "O: no undo file written"
check "O: link run created the symlink" test -L "$O/out/example.txt"
o_reject() { # o_reject <flag-as-given> <args...>
  local flag="$1"; shift
  local rc=0
  XDG_CACHE_HOME="$O/cache" bash "$SCRIPT" "$@" >"$O/reject.log" 2>"$O/reject.err" || rc=$?
  if [[ $rc -ne 2 ]]; then
    fail "O: $flag with --undo — expected exit 2, got $rc: $(cat "$O/reject.err")"
  elif ! grep -qF -- "$flag" "$O/reject.err"; then
    fail "O: $flag with --undo — error does not name the flag: $(cat "$O/reject.err")"
  elif ! grep -qF -- "--undo" "$O/reject.err"; then
    fail "O: $flag with --undo — error does not name --undo mode: $(cat "$O/reject.err")"
  else
    echo "ok: O: $flag rejected in --undo mode (exit 2)"
  fi
  [[ -L "$O/out/example.txt" ]] || fail "O: rejected $flag invocation performed the undo (symlink gone)"
}
# --input-dir and --exclude in BOTH argument orders
o_reject "--input-dir" --undo "$ts_o" --dry-run --input-dir /definitely/nonexistent --exclude example.txt
o_reject "--input-dir" --input-dir /definitely/nonexistent --undo "$ts_o" --dry-run
o_reject "--exclude" --undo "$ts_o" --exclude example.txt
o_reject "--exclude" --exclude example.txt --undo "$ts_o"
# The remaining forward-only options (after --undo), plus one before-order boolean
o_reject "--output-dir" --undo "$ts_o" --output-dir "$O/out"
o_reject "--backup-suffix" --undo "$ts_o" --backup-suffix .x
o_reject "--no-input" --undo "$ts_o" --no-input
o_reject "--yes" --undo "$ts_o" --yes
o_reject "-y" --undo "$ts_o" -y
o_reject "--skip-backup" --undo "$ts_o" --skip-backup
o_reject "--skip-conflict" --undo "$ts_o" --skip-conflict
o_reject "--only-files" --undo "$ts_o" --only-files
o_reject "--only-dirs" --only-dirs --undo "$ts_o"
o_reject "--exact" --undo "$ts_o" --exact example.txt
o_reject "--prefix" --undo "$ts_o" --prefix ex
o_reject "--starts-with" --undo "$ts_o" --starts-with ex
o_reject "--suffix" --undo "$ts_o" --suffix .txt
o_reject "--ends-with" --undo "$ts_o" --ends-with .txt
o_reject "--regex" --undo "$ts_o" --regex '^ex'
o_reject "--match" --undo "$ts_o" --match examp
# Undo-valid controls stay accepted: a dry-run undo with all of them exits 0
# and changes nothing; --help stays mode-independent.
if XDG_CACHE_HOME="$O/cache" bash "$SCRIPT" --undo "$ts_o" --dry-run --force --verbose --strict --skip-restore >"$O/dry.log" 2>&1; then
  echo "ok: O: undo-valid controls accepted in --undo mode"
else
  fail "O: undo with --dry-run/--force/--verbose/--strict/--skip-restore exited non-zero: $(cat "$O/dry.log")"
fi
check "O: dry-run undo left the symlink in place" test -L "$O/out/example.txt"
if XDG_CACHE_HOME="$O/cache" bash "$SCRIPT" --undo "$ts_o" --help >"$O/help.log" 2>&1; then
  echo "ok: O: --help accepted alongside --undo"
else
  fail "O: --help alongside --undo exited non-zero"
fi
# A plain undo (no forward-only flags) still performs the undo.
if XDG_CACHE_HOME="$O/cache" bash "$SCRIPT" --undo "$ts_o" --force --verbose --strict >"$O/undo.log" 2>&1; then
  echo "ok: O: plain undo still exits 0"
else
  fail "O: plain undo exited non-zero: $(cat "$O/undo.log")"
fi
check "O: plain undo removed the symlink" test ! -L "$O/out/example.txt"


# --- Scenario P (#1738): --simple rejected in --undo mode ---
# --simple only shapes forward-path describe() output; the undo branch
# never calls describe(), so --undo <ts> --simple was byte-identical to
# --undo <ts> at exit 0. It must now reject at parse time -- exit 2, error
# naming --simple and --undo mode, in either argument order -- and the
# usage UNDO list must not claim --simple or --no-input/--yes.
P="$TMP_ROOT/p"; mkdir -p "$P/in" "$P/out" "$P/cache"
printf 'new\n' > "$P/in/example.txt"
XDG_CACHE_HOME="$P/cache" bash "$SCRIPT" --input-dir "$P/in" --output-dir "$P/out" \
  --no-input >"$P/run.log" 2>&1 || fail "P: link run exited non-zero"
ts_p="$(undo_ts_of "$P/cache")"
[[ -n "$ts_p" ]] || fail "P: no undo file written"
p_reject() {
  local rc=0
  XDG_CACHE_HOME="$P/cache" bash "$SCRIPT" "$@" >"$P/reject.log" 2>"$P/reject.err" || rc=$?
  if [[ $rc -ne 2 ]]; then
    fail "P: --simple with --undo ($*) - expected exit 2, got $rc: $(cat "$P/reject.err")"
  elif ! grep -qF -- "--simple" "$P/reject.err"; then
    fail "P: --simple with --undo - error does not name --simple: $(cat "$P/reject.err")"
  elif ! grep -qF -- "--undo" "$P/reject.err"; then
    fail "P: --simple with --undo - error does not name --undo mode: $(cat "$P/reject.err")"
  else
    echo "ok: P: --simple rejected in --undo mode (exit 2, order: $*)"
  fi
  [[ -L "$P/out/example.txt" ]] || fail "P: rejected --simple invocation performed the undo (symlink gone)"
}
p_reject --undo "$ts_p" --dry-run --simple
p_reject --simple --undo "$ts_p" --dry-run
p_reject --undo "$ts_p" --simple
bash "$SCRIPT" --help >"$P/help.log" 2>&1 || fail "P: --help exited non-zero"
undo_list="$(sed -n "/Undo supports the same flags/,/^$/p" "$P/help.log")"
if grep -qF -- "--simple" <<<"$undo_list"; then fail "P: usage UNDO list still claims --simple"; else echo "ok: P: usage UNDO list omits --simple"; fi
if grep -qF -- "--no-input" <<<"$undo_list"; then fail "P: usage UNDO list still claims --no-input"; else echo "ok: P: usage UNDO list omits --no-input/--yes"; fi
if XDG_CACHE_HOME="$P/cache" bash "$SCRIPT" --input-dir "$P/in" --output-dir "$P/out" --dry-run --simple >"$P/fwd.log" 2>&1; then
  echo "ok: P: forward --simple still accepted"
else
  fail "P: forward --simple exited non-zero: $(cat "$P/fwd.log")"
fi


# --- Scenario Q (#1750): --skip-restore rejected in forward mode ---
# --skip-restore is undo-only: its only consumer is the undo branch's
# BACKUP-record restore handling, so a forward run carrying it exited 0
# and linked identically to one without it. It must now reject at parse
# time -- exit 2, error naming --skip-restore and that it is undo-only,
# in either argument order (flag before other forward options and flag
# after them), before any linking is performed. Both --undo orders stay
# valid (Scenario O's undo control also covers the after---undo order).
Q="$TMP_ROOT/q"; mkdir -p "$Q/in" "$Q/out" "$Q/cache"
printf 'new\n' > "$Q/in/example.txt"
q_reject() { # q_reject <label> <args...>
  local label="$1"; shift
  local rc=0
  XDG_CACHE_HOME="$Q/cache" bash "$SCRIPT" --input-dir "$Q/in" --output-dir "$Q/out" "$@" >"$Q/reject.log" 2>"$Q/reject.err" || rc=$?
  if [[ $rc -ne 2 ]]; then
    fail "Q: --skip-restore forward ($label) - expected exit 2, got $rc: $(cat "$Q/reject.err")"
  elif ! grep -qF -- "--skip-restore" "$Q/reject.err"; then
    fail "Q: --skip-restore forward ($label) - error does not name --skip-restore: $(cat "$Q/reject.err")"
  elif ! grep -qF -- "undo-only" "$Q/reject.err"; then
    fail "Q: --skip-restore forward ($label) - error does not name it undo-only: $(cat "$Q/reject.err")"
  else
    echo "ok: Q: --skip-restore rejected in forward mode (exit 2, $label)"
  fi
  [[ ! -e "$Q/out/example.txt" && ! -L "$Q/out/example.txt" ]] || fail "Q: rejected --skip-restore invocation ($label) performed linking"
}
q_reject "flag last" --skip-restore
q_reject "flag first" --skip-restore --no-input
# Flag-before---undo stays valid: a real forward run, then
# --skip-restore --undo <ts> performs the undo exactly like Scenario O's
# --undo <ts> --skip-restore control.
XDG_CACHE_HOME="$Q/cache" bash "$SCRIPT" --input-dir "$Q/in" --output-dir "$Q/out" \
  --no-input >"$Q/run.log" 2>&1 || fail "Q: link run exited non-zero"
ts_q="$(undo_ts_of "$Q/cache")"
[[ -n "$ts_q" ]] || fail "Q: no undo file written"
check "Q: link run created the symlink" test -L "$Q/out/example.txt"
if XDG_CACHE_HOME="$Q/cache" bash "$SCRIPT" --skip-restore --undo "$ts_q" >"$Q/undo.log" 2>&1; then
  echo "ok: Q: --skip-restore before --undo accepted"
else
  fail "Q: --skip-restore --undo exited non-zero: $(cat "$Q/undo.log")"
fi
check "Q: flag-before---undo undo removed the symlink" test ! -L "$Q/out/example.txt"


# --- Scenario R (#1811): --force refuses an occupied backup destination ---
# With a fixed --backup-suffix, the backup destination <conflict><suffix>
# may already hold a previous backup; the Execute loop's mv used to
# overwrite it silently, destroying the earlier backup. The run must
# refuse that destination: exit 1 with an error naming the destination,
# the previous backup byte-identical, and the conflict left in place
# (no symlink created over it). A following run whose destination is
# free must still back up and link normally.
R="$TMP_ROOT/r"; mkdir -p "$R/in" "$R/out" "$R/cache"
printf 'conflict\n' > "$R/out/item"
printf 'previous-backup\n' > "$R/out/item.old"
printf 'incoming\n' > "$R/in/item"
r_run() { XDG_CACHE_HOME="$R/cache" bash "$SCRIPT" --input-dir "$R/in" --output-dir "$R/out" --force --yes --backup-suffix .old >"$R/log" 2>"$R/err"; }
if r_run; then
  fail "R: occupied backup destination should exit 1, got 0"
else
  echo "ok: R: occupied backup destination exits 1"
fi
grep -qF "backup destination already exists" "$R/log" "$R/err" || fail "R: output does not name the refusal: $(cat "$R/log" "$R/err")"
check "R: previous backup contents preserved" grep -qx previous-backup "$R/out/item.old"
check "R: conflict left in place (not moved, not linked over)" grep -qx conflict "$R/out/item"
[[ ! -L "$R/out/item" ]] || fail "R: conflict was replaced by a symlink despite the refusal"
# Free the destination: the same run must now succeed end to end.
mv "$R/out/item.old" "$R/saved.old"
if r_run; then
  echo "ok: R: run with a free backup destination passes"
else
  fail "R: run with a free backup destination should pass: $(cat "$R/err") $(cat "$R/log")"
fi
check "R: free-destination run created the symlink" test -L "$R/out/item"
check "R: free-destination run backed up the conflict" grep -qx conflict "$R/out/item.old"

# --- Scenario R2 (#1908): dry-run --skip-backup must not simulate deleting
# a refused occupied backup destination. PR #1906's dry-run loop logs
# REFUSE for an occupied destination, but the --skip-backup simulation
# then unconditionally logged rm -rf for it and counted it under
# "Would delete", claiming a protected previous backup would be deleted.
# The execute path is correct: only backups this run created are deleted.
RD="$R/dry"; mkdir -p "$RD/in" "$RD/out" "$RD/cache"
printf 'conflict\n' > "$RD/out/item"
printf 'previous-backup\n' > "$RD/out/item.old"
printf 'incoming\n' > "$RD/in/item"
printf 'conflict2\n' > "$RD/out/free"
printf 'incoming2\n' > "$RD/in/free"
if XDG_CACHE_HOME="$RD/cache" bash "$SCRIPT" --input-dir "$RD/in" --output-dir "$RD/out" --dry-run --force --yes --skip-backup --backup-suffix .old --no-input >"$RD/log" 2>"$RD/err"; then
  echo "ok: R2: dry-run --skip-backup exits 0"
else
  fail "R2: dry-run --skip-backup should exit 0: $(cat "$RD/log" "$RD/err")"
fi
check "R2: dry-run logs the refusal" grep -qF "REFUSE mv out/item out/item.old" "$RD/log"
if grep -qF "rm -rf out/item.old" "$RD/log"; then
  fail "R2: dry-run simulated deleting the refused occupied backup destination"
else
  echo "ok: R2: dry-run does not simulate deleting the refused destination"
fi
check "R2: dry-run still simulates deleting a free destination backup" grep -qF "rm -rf out/free.old" "$RD/log"
if grep -A2 "Would delete" "$RD/log" | grep -qF "out/item.old"; then
  fail "R2: dry-run Would delete lists the refused occupied backup destination"
else
  echo "ok: R2: dry-run Would delete omits the refused destination"
fi
grep -A2 "Would delete" "$RD/log" | grep -qF "out/free.old" || fail "R2: dry-run Would delete does not list the free destination backup"
check "R2: dry-run counts exactly one deletion" grep -qF "1 deleted" "$RD/log"
check "R2: dry-run left the previous backup untouched" grep -qx previous-backup "$RD/out/item.old"
check "R2: dry-run left the conflict untouched" grep -qx conflict "$RD/out/item"


# ─── Scenario T (#2016): undo-header metadata round-trip ─────────────────
# Contract: every v3 header key (ORIGINAL_CMD, input-dir, output-dir,
# force, skip-backup, skip-conflict, strict) is audit metadata. The
# writer emits all of them, the undo reader parses and logs all of
# them, and none of them changes undo behaviour — undo is governed
# only by the undo invocation's own flags (skip-backup's one defined
# effect is the DELETE-record diagnostic reason). Before this, the
# reader never parsed skip-conflict/strict and silently dropped the
# parsed input-dir/output-dir/force values.
T="$TMP_ROOT/t"; mkdir -p "$T/in" "$T/out" "$T/cache"
printf 'new\n' > "$T/in/plain.txt"
printf 'new\n' > "$T/in/conflict.txt"; printf 'old\n' > "$T/out/conflict.txt"
XDG_CACHE_HOME="$T/cache" bash "$SCRIPT" --input-dir "$T/in" --output-dir "$T/out" \
  --force --strict --no-input >"$T/run.log" 2>&1 || fail "T: link run exited non-zero"
ts_t="$(undo_ts_of "$T/cache")"
[[ -n "$ts_t" ]] || fail "T: no undo file written"
for key in "# ORIGINAL_CMD:" "# input-dir: $T/in" "# output-dir: $T/out" \
           "# force: true" "# skip-backup: false" "# skip-conflict: false" "# strict: true"; do
  grep -qF -- "$key" "$T/cache/symlinker/$ts_t.undo" \
    || fail "T: undo header missing key: $key"
done
echo "ok: T: writer emits every v3 header key"
sleep 1
# Undo WITHOUT --force/--strict: the header's force=true/strict=true
# must not be adopted; the restore needs no force (the link path is
# freed by unlinking first) and must succeed.
XDG_CACHE_HOME="$T/cache" bash "$SCRIPT" --undo "$ts_t" >"$T/undo.log" 2>&1 \
  || fail "T: undo exited non-zero"
check "T: undo restored the conflict original" cmp -s "$T/out/conflict.txt" <(printf 'old\n')
grep -qF "Original input-dir: $T/in" "$T/undo.log" || fail "T: undo log does not show original input-dir"
grep -qF "Original output-dir: $T/out" "$T/undo.log" || fail "T: undo log does not show original output-dir"
grep -qF "Original flags (audit only): force=true skip-backup=false skip-conflict=false strict=true" "$T/undo.log" \
  || fail "T: undo log does not show the full original flags audit line: $(cat "$T/undo.log")"
sleep 1
# Undo-of-undo round-trip: its file is a minimal v3 header (no flag
# keys); the reader must default them and still reverse the undo.
ts_tu=""
for f in "$T/cache"/symlinker/*.undo; do
  b="$(basename "$f" .undo)"
  [[ "$b" != "$ts_t" ]] && ts_tu="$b"
done
[[ -n "$ts_tu" ]] || fail "T: no undo-of-undo file written"
XDG_CACHE_HOME="$T/cache" bash "$SCRIPT" --undo "$ts_tu" >"$T/undo2.log" 2>&1 \
  || fail "T: undo-of-undo exited non-zero"
check "T: undo-of-undo recreated the symlink" test -L "$T/out/plain.txt"
grep -qF "Original flags (audit only): force=false skip-backup=false skip-conflict=false strict=false" "$T/undo2.log" \
  || fail "T: undo-of-undo log does not show defaulted audit flags"
# Hand-written v3 file with skip-conflict/strict set: strict=true in
# the header must NOT make this undo stop at the first error — the
# later BACKUP restore must still run (undo exits non-zero for the
# failed record, which is the non-strict outcome).
T2="$TMP_ROOT/t2"; mkdir -p "$T2/out" "$T2/cache/symlinker"
printf 'blocker\n' > "$T2/out/blocked.txt"
printf 'restored\n' > "$T2/out/restore.txt.bak.1600000001"
{
  echo "# UNDO_VERSION:3"
  echo "# symlinker undo — 1600000001"
  echo "# ORIGINAL_CMD: symlinker.sh --force --skip-conflict --strict"
  echo "# input-dir: $T2/in"
  echo "# output-dir: $T2/out"
  echo "# force: true"
  echo "# skip-backup: false"
  echo "# skip-conflict: true"
  echo "# strict: true"
  printf 'SYMLINK:%s\t%s\n' "$T2/out/blocked.txt" "$T2/in/blocked.txt"
  printf 'BACKUP:%s\t%s\n' "$T2/out/restore.txt" "$T2/out/restore.txt.bak.1600000001"
} > "$T2/cache/symlinker/1600000001.undo"
if XDG_CACHE_HOME="$T2/cache" bash "$SCRIPT" --undo 1600000001 >"$T2/undo.log" 2>&1; then
  fail "T: hand-written undo with a failing record should exit non-zero"
else
  echo "ok: T: hand-written undo exits non-zero for the failing record"
fi
check "T: header strict=true not adopted — restore after the error still ran" \
  cmp -s "$T2/out/restore.txt" <(printf 'restored\n')
grep -qF "Original flags (audit only): force=true skip-backup=false skip-conflict=true strict=true" "$T2/undo.log" \
  || fail "T: hand-written header audit line not logged (skip-conflict/strict not parsed?): $(cat "$T2/undo.log")"

# ─── Scenario S (#1836): the Bash version guard refuses Bash < 4 ────────────
# CI only has a modern Bash, so the guard's decision is exercised by
# extracting the real guard block from the script (markers in
# symlinker.sh) and calling it with the major versions it will meet:
# 3 (stock macOS Bash 3.2) must refuse with exit 2 and the actionable
# invocation paths, 5 must pass silently. A full run under the real
# interpreter is the control: --help still exits 0.
S="$TMP_ROOT/s"; mkdir -p "$S"
sed -n '/# symlinker-bash-guard:start/,/# symlinker-bash-guard:end/p' "$SCRIPT" > "$S/guard.sh"
grep -q "symlinker_require_bash" "$S/guard.sh" || fail "S: guard block not found in symlinker.sh"

( source "$S/guard.sh"; symlinker_require_bash 3 ) >"$S/old.log" 2>&1
rc_old=$?
[[ $rc_old -eq 2 ]] || fail "S: guard with major 3 exited $rc_old, want 2"
check "S: guard names the Bash 4 requirement" grep -q "requires Bash 4 or newer" "$S/old.log"
check "S: guard names the found version" grep -q "found:" "$S/old.log"
check "S: guard offers the packaged wrapper" grep -q "nix run .#symlinker" "$S/old.log"

( source "$S/guard.sh"; symlinker_require_bash 5 ) >"$S/new.log" 2>&1
rc_new=$?
[[ $rc_new -eq 0 ]] || fail "S: guard with major 5 exited $rc_new, want 0"
check "S: guard is silent for a modern Bash" test ! -s "$S/new.log"

( source "$S/guard.sh"; symlinker_require_bash "" ) >"$S/none.log" 2>&1
rc_none=$?
[[ $rc_none -eq 2 ]] || fail "S: guard with no version exited $rc_none, want 2"

bash "$SCRIPT" --help >"$S/help.log" 2>&1 || fail "S: --help under the real interpreter exited non-zero"
check "S: --help still prints usage" grep -q "USAGE" "$S/help.log"

# ─── Scenario U (#2303): failed LOG_DIR mkdir fails closed ───────────────
# XDG_CACHE_HOME points at a regular file, so $XDG_CACHE_HOME/symlinker
# can never be created. The run must exit non-zero naming the log dir,
# and the output tree must be untouched (no symlink, original intact).
U="$TMP_ROOT/u"; mkdir -p "$U/in" "$U/out"
printf 'new\n' > "$U/in/item.txt"
printf 'old\n' > "$U/out/item.txt"
printf 'not-a-dir\n' > "$U/cachefile"
if XDG_CACHE_HOME="$U/cachefile" bash "$SCRIPT" --input-dir "$U/in" --output-dir "$U/out" \
  --force --no-input >"$U/run.log" 2>&1; then
  fail "U: run with uncreatable LOG_DIR exited zero"
else
  echo "ok: U: run with uncreatable LOG_DIR exits non-zero"
fi
check "U: error names the log directory" grep -qF "cannot create log directory: $U/cachefile/symlinker" "$U/run.log"
check "U: output original untouched (no mutation)" grep -qx old "$U/out/item.txt"
check "U: no symlink created" test ! -L "$U/out/item.txt"

# ─── Scenario V (#2389): undo restores a dangling-symlink backup ──────────
# --force preserves an existing dangling destination symlink as the backup,
# but the undo BACKUP checks used [[ -e "$backup" ]], which follows the
# target and is false for a dangling link — undo removed the replacement,
# then reported the still-present backup "gone" and left the original path
# absent. The checks now accept -e or -L, matching the rest of the script.
V="$TMP_ROOT/v"; mkdir -p "$V/in" "$V/out" "$V/cache"
printf 'source\n' > "$V/in/item"
ln -s "$V/missing-target" "$V/out/item"
XDG_CACHE_HOME="$V/cache" bash "$SCRIPT" --input-dir "$V/in" --output-dir "$V/out" \
  --force --yes --backup-suffix .saved >"$V/run.log" 2>&1 \
  || fail "V: force run over a dangling destination exited non-zero"
check "V: backup is the original dangling symlink" test -L "$V/out/item.saved"
ts_v="$(undo_ts_of "$V/cache")"
[[ -n "$ts_v" ]] || fail "V: no undo file written"
XDG_CACHE_HOME="$V/cache" bash "$SCRIPT" --undo "$ts_v" --dry-run >"$V/dry.log" 2>&1 \
  || fail "V: undo dry-run of a dangling-symlink backup exited non-zero"
if grep -q "Backup gone" "$V/dry.log"; then
  fail "V: undo dry-run reports the dangling backup as gone"
else
  echo "ok: V: undo dry-run sees the dangling backup"
fi
XDG_CACHE_HOME="$V/cache" bash "$SCRIPT" --undo "$ts_v" >"$V/undo.log" 2>&1 \
  || fail "V: undo of a dangling-symlink backup exited non-zero"
check "V: original dangling symlink restored" test -L "$V/out/item"
[[ "$(readlink "$V/out/item")" == "$V/missing-target" ]] \
  || fail "V: restored link target differs from the original"
check "V: backup consumed by the restore" test ! -L "$V/out/item.saved"


# ─── Scenario W (#2398): tab in a filename round-trips through undo ───────
# The forward run must record the tab-bearing paths escaped (v4), the
# undo must restore the original file and consume the backup, and the
# undo-of-undo must recreate the symlink at the same tab-bearing path.
W="$TMP_ROOT/w"; mkdir -p "$W/in" "$W/out" "$W/cache"
tab_name="a	b.txt"
printf 'new\n' > "$W/in/$tab_name"
printf 'old-tab\n' > "$W/out/$tab_name"
XDG_CACHE_HOME="$W/cache" bash "$SCRIPT" --input-dir "$W/in" --output-dir "$W/out" \
  --force --yes >"$W/run.log" 2>&1 || fail "W: force run with a tab filename exited non-zero"
check "W: forward run created the symlink" test -L "$W/out/$tab_name"
ts_w="$(undo_ts_of "$W/cache")"
[[ -n "$ts_w" ]] || fail "W: no undo file written"
grep -q "# UNDO_VERSION:4" "$W/cache/symlinker/$ts_w.undo" \
  || fail "W: undo file is not v4"
# The recorded paths must contain the escaped tab (backslash-t), never a
# raw tab inside a field: exactly one raw tab per record line.
if awk -F'\t' '!/^#/ && NF != 2 { bad=1 } END { exit bad }' "$W/cache/symlinker/$ts_w.undo"; then
  echo "ok: W: every v4 record has exactly one raw tab separator"
else
  fail "W: a v4 record contains a raw tab inside a field"
fi
grep -qF "a\\tb.txt" "$W/cache/symlinker/$ts_w.undo" \
  || fail "W: undo file does not contain the escaped tab path"
sleep 1
XDG_CACHE_HOME="$W/cache" bash "$SCRIPT" --undo "$ts_w" --force >"$W/undo.log" 2>&1 \
  || fail "W: undo of a tab-filename run exited non-zero: $(cat "$W/undo.log")"
check "W: undo restored the original tab file" cmp -s "$W/out/$tab_name" <(printf 'old-tab\n')
check "W: replacement symlink removed by undo" test ! -L "$W/out/$tab_name"
check "W: backup consumed by undo" test ! -e "$W/out/$tab_name.bak.$ts_w"
sleep 1
ts_wu=""
for f in "$W/cache"/symlinker/*.undo; do
  b="$(basename "$f" .undo)"
  [[ "$b" != "$ts_w" ]] && ts_wu="$b"
done
[[ -n "$ts_wu" ]] || fail "W: no undo-of-undo file written"
XDG_CACHE_HOME="$W/cache" bash "$SCRIPT" --undo "$ts_wu" --force >"$W/undo2.log" 2>&1 \
  || fail "W: undo-of-undo of a tab-filename run exited non-zero: $(cat "$W/undo2.log")"
check "W: undo-of-undo recreated the symlink at the tab path" test -L "$W/out/$tab_name"
[[ "$(readlink "$W/out/$tab_name")" == "$W/in/$tab_name" ]] \
  || fail "W: undo-of-undo symlink target differs"

# ─── Scenario X (#2487): trailing newline in a filename is preserved ───────
# The forward scan derived the basename and the resolved target through
# command substitution, which strips trailing newlines: a file named
# `report\n` was linked as `report` pointing at a nonexistent target,
# and `report` + `report\n` collapsed onto one output path. The scan
# now derives the name by prefix removal and captures resolved paths
# with a sentinel (capture_line), so the exact bytes survive forward,
# undo, and redo.
X="$TMP_ROOT/x"; mkdir -p "$X/in" "$X/out" "$X/cache"
nl_name=$'report\n'
printf 'payload-plain\n' > "$X/in/report"
printf 'payload-newline\n' > "$X/in/$nl_name"
XDG_CACHE_HOME="$X/cache" bash "$SCRIPT" --input-dir "$X/in" --output-dir "$X/out" \
  --no-input >"$X/run.log" 2>&1 || fail "X: forward run exited non-zero: $(cat "$X/run.log")"
check "X: plain entry linked" test -L "$X/out/report"
check "X: newline entry linked under its exact name" test -L "$X/out/$nl_name"
check "X: newline link resolves to the payload" cmp -s "$X/out/$nl_name" <(printf 'payload-newline\n')
check "X: plain link resolves to its own payload" cmp -s "$X/out/report" <(printf 'payload-plain\n')
t="$(readlink "$X/out/$nl_name"; printf x)"
[[ "$t" == "$X/in/$nl_name"$'\n'"x" ]] \
  || fail "X: newline link target bytes differ: $(printf '%q' "$t")"
ts_x="$(undo_ts_of "$X/cache")"
[[ -n "$ts_x" ]] || fail "X: no undo file written"
sleep 1
XDG_CACHE_HOME="$X/cache" bash "$SCRIPT" --undo "$ts_x" >"$X/undo.log" 2>&1 \
  || fail "X: undo exited non-zero: $(cat "$X/undo.log")"
check "X: undo removed the newline link" test ! -L "$X/out/$nl_name"
check "X: undo removed the plain link" test ! -L "$X/out/report"
sleep 1
ts_xu=""
for f in "$X/cache"/symlinker/*.undo; do
  b="$(basename "$f" .undo)"
  [[ "$b" != "$ts_x" ]] && ts_xu="$b"
done
[[ -n "$ts_xu" ]] || fail "X: no undo-of-undo file written"
XDG_CACHE_HOME="$X/cache" bash "$SCRIPT" --undo "$ts_xu" >"$X/undo2.log" 2>&1 \
  || fail "X: undo-of-undo exited non-zero: $(cat "$X/undo2.log")"
check "X: redo recreated the newline link" test -L "$X/out/$nl_name"
t="$(readlink "$X/out/$nl_name"; printf x)"
[[ "$t" == "$X/in/$nl_name"$'\n'"x" ]] \
  || fail "X: redo link target bytes differ: $(printf '%q' "$t")"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "symlinker tests: all passed"
harness_summary
