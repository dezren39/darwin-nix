#!/usr/bin/env bash
# Tests for opencode-share.sh's multi-target dispatch (#907):
#   ((ERRORS++)) post-increment evaluates to 0 when ERRORS=0, so as the
#   command after the final `||` it returned status 1 and `set -e`
#   aborted the whole run at the first failing target — later targets
#   were never processed and the "N target(s) had errors" summary never
#   printed. The dispatch now uses ERRORS=$((ERRORS + 1)).
# This drives the REAL opencode-share.sh in --dry-run mode (no bindfs /
# macFUSE needed) against temp dirs.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared environment harness (design #1473, #2418 batch 7).
# shellcheck source=../../lib/test-harness.sh
. "$SELF_DIR/../../lib/test-harness.sh"
harness_init
TMP_ROOT="$HARNESS_ROOT"
trap 'rm -rf "$TMP_ROOT"' EXIT
SCRIPT="$SELF_DIR/opencode-share.sh"


failures=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}
ok() { echo "ok: $1"; }

SRC="$TMP_ROOT/src"; mkdir -p "$SRC"
GOOD1="$TMP_ROOT/good1"; mkdir -p "$GOOD1"
GOOD2="$TMP_ROOT/good2"; mkdir -p "$GOOD2"
MISSING="$TMP_ROOT/missing"
MISSING2="$TMP_ROOT/missing2"

# ─── Scenario A (#907): [good, missing, good] processes all three ───────────
start=$failures
out_a="$(bash "$SCRIPT" --dry-run --source "$SRC" "$GOOD1" "$MISSING" "$GOOD2" 2>&1)"
rc_a=$?
[[ $rc_a -eq 1 ]] || fail "A: expected exit 1, got $rc_a"
grep -q "Mounting: $GOOD1" <<<"$out_a" || fail "A: good1 not processed"
grep -q "Mounting: $MISSING" <<<"$out_a" || fail "A: missing target not processed"
grep -q "Mounting: $GOOD2" <<<"$out_a" || fail "A: good2 after the failing target was never processed (regression)"
grep -q "1 target(s) had errors" <<<"$out_a" || fail "A: error summary never printed"
[[ $failures -eq $start ]] && ok "A: [good, missing, good] all processed, summary prints, exit 1"

# ─── Scenario B: all-good run still exits 0 with the Done line ──────────────
start=$failures
out_b="$(bash "$SCRIPT" --dry-run --source "$SRC" "$GOOD1" "$GOOD2" 2>&1)"
rc_b=$?
[[ $rc_b -eq 0 ]] || fail "B: expected exit 0, got $rc_b"
grep -q "Done (mount 2 target(s))" <<<"$out_b" || fail "B: Done line missing"
[[ $failures -eq $start ]] && ok "B: all-good exits 0"

# ─── Scenario C: all-fail run reports the full count ────────────────────────
start=$failures
out_c="$(bash "$SCRIPT" --dry-run --source "$SRC" "$MISSING" "$MISSING2" 2>&1)"
rc_c=$?
[[ $rc_c -eq 1 ]] || fail "C: expected exit 1, got $rc_c"
grep -q "Mounting: $MISSING2" <<<"$out_c" || fail "C: second failing target never processed"
grep -q "2 target(s) had errors" <<<"$out_c" || fail "C: summary did not report both failures"
[[ $failures -eq $start ]] && ok "C: all-fail reports the full count, exit 1"

# ─── Scenario D: no ((x++)) post-increment traps remain in the script ───────
start=$failures
if grep -q '((.*++))' "$SCRIPT"; then
  fail "D: a ((x++)) post-increment remains in opencode-share.sh"
else
  [[ $failures -eq $start ]] && ok "D: no ((x++)) post-increment traps remain"
fi

# ─── Scenario E (#908): --source with no value errors cleanly ───────────────
start=$failures
out_e="$(bash "$SCRIPT" --source 2>&1)"
rc_e=$?
[[ $rc_e -eq 1 ]] || fail "E: expected exit 1, got $rc_e"
grep -q -- "--source requires a directory argument" <<<"$out_e" || fail "E: missing-value error not printed"
grep -q "Usage:" <<<"$out_e" || fail "E: usage not printed"
if grep -q "unbound variable" <<<"$out_e"; then
  fail "E: still crashes on unbound variable (regression)"
fi
[[ $failures -eq $start ]] && ok "E: --source with no value prints error + usage, exit 1"

# ─── Scenario F (#930): --source with a flag-shaped value errors ────────────
# --source --dry-run used to swallow --dry-run as the source directory, so
# the "preview" ran the real mount path (check_deps and beyond).
start=$failures
out_f="$(bash "$SCRIPT" --source --dry-run "$GOOD1" 2>&1)"
rc_f=$?
[[ $rc_f -eq 1 ]] || fail "F: expected exit 1, got $rc_f"
grep -q -- "--source requires a directory argument" <<<"$out_f" || fail "F: flag-shaped value not rejected with the missing-value error"
if grep -q "Missing dependencies" <<<"$out_f"; then
  fail "F: entered the real-mount check_deps path (regression)"
fi
if grep -q "Mounting:" <<<"$out_f"; then
  fail "F: a mount was attempted (regression)"
fi
[[ $failures -eq $start ]] && ok "F: --source --dry-run errors at parse time, no mount attempted"

# ─── Scenario G (#1106): conflicting action flags error at parse time ──────
# --unmount --status used to run the status report and exit 0 (the unmount
# was silently ignored); --status --unmount proceeded down the unmount path.
# Both orders must exit non-zero naming the conflict, before any work.
# Repeating the SAME action flag is accepted idempotently (pinned here).
start=$failures
out_g1="$(bash "$SCRIPT" --unmount --status "$GOOD1" 2>&1)"
rc_g1=$?
[[ $rc_g1 -ne 0 ]] || fail "G: --unmount --status expected non-zero exit, got $rc_g1"
grep -q "conflicting action flags" <<<"$out_g1" || fail "G: --unmount --status did not name the conflict"
if grep -q "Done (status" <<<"$out_g1"; then
  fail "G: --unmount --status ran the status report anyway (regression)"
fi
out_g2="$(bash "$SCRIPT" --status --unmount "$GOOD1" 2>&1)"
rc_g2=$?
[[ $rc_g2 -ne 0 ]] || fail "G: --status --unmount expected non-zero exit, got $rc_g2"
grep -q "conflicting action flags" <<<"$out_g2" || fail "G: --status --unmount did not name the conflict"
if grep -q "Missing dependencies" <<<"$out_g2"; then
  fail "G: --status --unmount reached the unmount dependency check (regression)"
fi
out_g3="$(bash "$SCRIPT" -u -s "$GOOD1" 2>&1)"
rc_g3=$?
[[ $rc_g3 -ne 0 ]] || fail "G: -u -s expected non-zero exit, got $rc_g3"
grep -q "conflicting action flags" <<<"$out_g3" || fail "G: -u -s did not name the conflict"
out_g4="$(bash "$SCRIPT" --status --status "$GOOD1" 2>&1)"
rc_g4=$?
[[ $rc_g4 -eq 0 ]] || fail "G: repeated same action --status --status expected exit 0 (idempotent), got $rc_g4"
grep -q "Done (status 1 target(s))" <<<"$out_g4" || fail "G: repeated --status did not run the status report"
[[ $failures -eq $start ]] && ok "G: conflicting action flags exit non-zero naming the conflict; same action repeats idempotently"

# ─── Scenario H (#1106): repeated --source errors at parse time ────────────
# --source A --source B used to silently discard A (the #1103 shape).
start=$failures
out_h="$(bash "$SCRIPT" --source "$SRC" --source "$GOOD1" --dry-run "$GOOD1" 2>&1)"
rc_h=$?
[[ $rc_h -ne 0 ]] || fail "H: repeated --source expected non-zero exit, got $rc_h"
grep -q -- "--source may be given only once" <<<"$out_h" || fail "H: repeated --source did not name the repetition"
if grep -q "Mounting:" <<<"$out_h"; then
  fail "H: a mount was attempted after repeated --source (regression)"
fi
[[ $failures -eq $start ]] && ok "H: repeated --source exits non-zero naming the repetition, no mount attempted"

# ─── Scenario I (#1220): --source with an empty value errors ─────────────
# --source "" used to be accepted (blank Source, late failure / a status
# run that exited 0). It must hit the same parse error as a missing value.
start=$failures
out_i="$(bash "$SCRIPT" --source '' --status "$GOOD1" 2>&1)"
rc_i=$?
[[ $rc_i -eq 1 ]] || fail "I: expected exit 1, got $rc_i"
grep -q -- "--source requires a directory argument" <<<"$out_i" || fail "I: empty-value error not printed"
grep -q "Usage:" <<<"$out_i" || fail "I: usage not printed"
if grep -q "Done (status" <<<"$out_i"; then
  fail "I: status report ran with an empty --source (regression)"
fi
[[ $failures -eq $start ]] && ok "I: --source '' prints error + usage, exit 1, no status work"

# ─── Scenario J (#1223): empty target argument errors ─────────────
# An empty target ("") used to resolve to the caller's cwd (cd "" succeeds
# in the resolution subshell), so --status '' reported on the cwd at exit 0
# and the default mount action would have mounted it. Both spellings --
# plain and after -- -- must be rejected at parse time.
start=$failures
out_j="$(bash "$SCRIPT" --status '' 2>&1)"
rc_j=$?
[[ $rc_j -eq 1 ]] || fail "J: expected exit 1 for empty target, got $rc_j"
grep -q -- "empty target argument" <<<"$out_j" || fail "J: empty-target error not printed"
grep -q "Usage:" <<<"$out_j" || fail "J: usage not printed"
if grep -q "Done (status" <<<"$out_j"; then
  fail "J: status report ran for an empty target (cwd regression)"
fi
out_j2="$(bash "$SCRIPT" --status -- '' 2>&1)"
rc_j2=$?
[[ $rc_j2 -eq 1 ]] || fail "J: expected exit 1 for empty target after --, got $rc_j2"
grep -q -- "empty target argument" <<<"$out_j2" || fail "J: empty-target error not printed after --"
grep -q "Usage:" <<<"$out_j2" || fail "J: usage not printed after --"
if grep -q "Done (status" <<<"$out_j2"; then
  fail "J: status report ran for an empty target after -- (cwd regression)"
fi
[[ $failures -eq $start ]] && ok "J: empty target (plain and after --) prints error + usage, exit 1, no status work"

# ─── Scenario K (#1323): a failing umount must not report success ──────────
# do_unmount used to run both umount calls unchecked and end with a
# successful log, so a failed unmount printed "Unmounted", counted no
# error, and exited 0 with both mounts still up (verified with stub
# mount/umount on main). This scenario drives the REAL (non-dry-run)
# --unmount path with stateful stubs: stub `mount` reports the mounts
# listed in $MOUNT_STATE, stub `umount` removes a mountpoint from that
# state only when it succeeds, stub `rmdir` only logs its calls.
# check_deps normally needs a macFUSE marker at an absolute path. The
# test-only marker override keeps this scenario runnable in the Nix sandbox;
# real-marker and user+mount-namespace paths remain usable on developer hosts.
start=$failures
STUB_BIN="$TMP_ROOT/stub-bin"; mkdir -p "$STUB_BIN"
UMOUNT_TARGET="$TMP_ROOT/umount-target"
mkdir -p "$UMOUNT_TARGET/.opencode" "$UMOUNT_TARGET/plans"
touch "$UMOUNT_TARGET/plans/keep.md"
export MOUNT_STATE="$TMP_ROOT/mount-state"
export UMOUNT_LOG="$TMP_ROOT/umount-calls.log"
export RMDIR_LOG="$TMP_ROOT/rmdir-calls.log"
BASH_BIN="$(command -v bash)"
write_bash_stub() {
  local path="$1"
  printf '#!%s\n' "$BASH_BIN" > "$path"
  cat >> "$path"
}
write_bash_stub "$STUB_BIN/mount" <<'STUB'
mount_output=""
while IFS= read -r mp; do
  [[ -n "$mp" ]] && mount_output+="bindfs on $mp (fuse, local)"$'\n'
done < "$MOUNT_STATE"
printf '%s' "$mount_output"
STUB
write_bash_stub "$STUB_BIN/umount" <<'STUB'
echo "umount $*" >> "$UMOUNT_LOG"
if [[ "${UMOUNT_RC:-0}" != "0" ]]; then
  exit "$UMOUNT_RC"
fi
grep -v -F -x -- "$1" "$MOUNT_STATE" > "$MOUNT_STATE.tmp" || true
mv "$MOUNT_STATE.tmp" "$MOUNT_STATE"
exit 0
STUB
write_bash_stub "$STUB_BIN/bindfs" <<'STUB'
exit 0
STUB
write_bash_stub "$STUB_BIN/rmdir" <<'STUB'
echo "rmdir $*" >> "$RMDIR_LOG"
if [[ "${RMDIR_RC:-0}" != "0" ]]; then
  exit "$RMDIR_RC"
fi
exit 0
STUB
chmod +x "$STUB_BIN/mount" "$STUB_BIN/umount" "$STUB_BIN/bindfs" "$STUB_BIN/rmdir"
write_bash_stub "$TMP_ROOT/fake-macfuse.sh" <<'STUB'
set -e
mount -t overlay overlay -o lowerdir=/usr,upperdir="$1",workdir="$2" /usr
mkdir -p /usr/local/lib
touch /usr/local/lib/libfuse.dylib
shift 2
exec "$@"
STUB
chmod +x "$TMP_ROOT/fake-macfuse.sh"
k_mode=""
if [[ -d "/Library/Filesystems/macfuse.fs" || -f "/usr/local/lib/libfuse.dylib" || -f "/opt/homebrew/lib/libfuse.dylib" ]]; then
  k_mode="direct"
else
  FAKE_MACFUSE_MARKER="$TMP_ROOT/fake-macfuse-marker"
  : > "$FAKE_MACFUSE_MARKER"
  mkdir -p "$TMP_ROOT/ov-probe-up" "$TMP_ROOT/ov-probe-work"
  if unshare -rm bash "$TMP_ROOT/fake-macfuse.sh" "$TMP_ROOT/ov-probe-up" "$TMP_ROOT/ov-probe-work" true 2>/dev/null; then
    k_mode="namespace"
  else
    k_mode="injected"
  fi
fi
run_k() {
  export UMOUNT_RC="$1"
  printf '%s\n%s\n' "$UMOUNT_TARGET/.opencode" "$UMOUNT_TARGET/.opencode/plans" > "$MOUNT_STATE"
  : > "$UMOUNT_LOG"; : > "$RMDIR_LOG"
  mkdir -p "$UMOUNT_TARGET/.opencode"
  if [[ "$k_mode" == "direct" ]]; then
    env -u OPENCODE_SHARE_TEST_MACFUSE_MARKER PATH="$STUB_BIN:$PATH" \
      bash "$SCRIPT" --unmount --source "$SRC" "$UMOUNT_TARGET" 2>&1
  elif [[ "$k_mode" == "namespace" ]]; then
    local up="$TMP_ROOT/ov-up-$1-$RANDOM" work="$TMP_ROOT/ov-work-$1-$RANDOM"
    mkdir -p "$up" "$work"
    unshare -rm bash "$TMP_ROOT/fake-macfuse.sh" "$up" "$work" \
      env -u OPENCODE_SHARE_TEST_MACFUSE_MARKER PATH="$STUB_BIN:$PATH" \
      bash "$SCRIPT" --unmount --source "$SRC" "$UMOUNT_TARGET" 2>&1
  else
    OPENCODE_SHARE_TEST_MACFUSE_MARKER="$FAKE_MACFUSE_MARKER" \
      PATH="$STUB_BIN:$PATH" bash "$SCRIPT" --unmount --source "$SRC" "$UMOUNT_TARGET" 2>&1
  fi
}
if [[ "$k_mode" != "direct" ]]; then
  out_k_negative="$(env -u OPENCODE_SHARE_TEST_MACFUSE_MARKER PATH="$STUB_BIN:$PATH" \
    bash "$SCRIPT" --unmount --source "$SRC" "$UMOUNT_TARGET" 2>&1)"
  rc_k_negative=$?
  [[ $rc_k_negative -ne 0 ]] || fail "K: without a real or injected marker, check_deps expected failure"
  grep -q "macFUSE — install via:" <<<"$out_k_negative" || fail "K: negative control did not name missing macFUSE"
fi

out_k="$(run_k 1)"; rc_k=$?
[[ $rc_k -ne 0 ]] || fail "K: failing umount expected non-zero exit, got $rc_k"
grep -q "Failed to unmount plans overlay: $UMOUNT_TARGET/.opencode/plans" <<<"$out_k" || fail "K: plans-overlay failure not named on stderr"
grep -q "Failed to unmount .opencode: $UMOUNT_TARGET/.opencode" <<<"$out_k" || fail "K: outer-mount failure not named on stderr; output: $out_k"
grep -q "1 target(s) had errors" <<<"$out_k" || fail "K: target not counted as an error in the summary"
if grep -q "Unmounted .opencode from" <<<"$out_k"; then
  fail "K: still-mounted target reported as Unmounted (regression)"
fi
if grep -q "Done (unmount" <<<"$out_k"; then
  fail "K: success Done line printed for a failed unmount (regression)"
fi
grep -q "umount $UMOUNT_TARGET/.opencode/plans" "$UMOUNT_LOG" || fail "K: plans umount was never attempted"
grep -q "umount $UMOUNT_TARGET/.opencode" "$UMOUNT_LOG" || fail "K: outer umount was never attempted"
if [[ -s "$RMDIR_LOG" ]]; then
  fail "K: rmdir ran against a still-mounted directory (regression)"
fi
grep -q "Project plans preserved" <<<"$out_k" || fail "K: plans-preserved line missing on the failure path"
out_k2="$(run_k 0)"; rc_k2=$?
[[ $rc_k2 -eq 0 ]] || fail "K: successful umount control expected exit 0, got $rc_k2"
grep -q "Unmounted .opencode from $UMOUNT_TARGET" <<<"$out_k2" || fail "K: successful control did not report Unmounted"
grep -q "Done (unmount 1 target(s))" <<<"$out_k2" || fail "K: successful control missing the Done line"
[[ -s "$RMDIR_LOG" ]] || fail "K: successful control did not rmdir the empty, unmounted mount point"
[[ $failures -eq $start ]] && ok "K: failing umount exits non-zero, names both failures, counts the target, no Unmounted/rmdir; successful control unchanged"

# ─── Scenario L (#1455): is_mounted must not lose an early match to SIGPIPE ─
# is_mounted was `mount | grep -qF ...` under `set -euo pipefail`: grep -q
# exits on the first match, mount takes SIGPIPE while still writing, and
# pipefail reports the pipeline as failed -- a mounted share read as not
# mounted whenever the match came early in a large mount table (the suite
# failed scenario K in 8/20 runs this way). This scenario drives the REAL
# --status path (which skips check_deps) with a stub `mount` that prints
# the target lines FIRST and then 5000 filler lines (far more than the
# pipe buffer), plus a negative control with the same large output but
# no target lines.
start=$failures
STUB_BIN_L="$TMP_ROOT/stub-bin-l"; mkdir -p "$STUB_BIN_L"
write_bash_stub "$STUB_BIN_L/mount" <<'STUB'
if [[ -n "${MOUNT_BIG_TARGET:-}" ]]; then
  printf 'bindfs on %s (fuse, local)\n' "$MOUNT_BIG_TARGET"
  printf 'bindfs on %s (fuse, local)\n' "$MOUNT_BIG_TARGET/plans"
fi
i=0
while [[ $i -lt 5000 ]]; do
  printf 'fillerfs on /nonexistent/filler-%s (fuse, local)\n' "$i"
  i=$((i + 1))
done
STUB
chmod +x "$STUB_BIN_L/mount"
run_l() {
  MOUNT_BIG_TARGET="$1" PATH="$STUB_BIN_L:$PATH" \
    bash "$SCRIPT" --status --source "$SRC" "$UMOUNT_TARGET" 2>&1
}
out_l="$(run_l "$UMOUNT_TARGET/.opencode")"; rc_l=$?
[[ $rc_l -eq 0 ]] || fail "L: status with early-match large mount output expected exit 0, got $rc_l"
grep -q ".opencode: mounted (source: bindfs)" <<<"$out_l" || fail "L: early match in large mount output reported as not mounted (SIGPIPE/pipefail regression); output: $out_l"
grep -q "plans/:   mounted (source: bindfs)" <<<"$out_l" || fail "L: plans early match in large mount output reported as not mounted; output: $out_l"
out_l2="$(run_l "")"; rc_l2=$?
[[ $rc_l2 -eq 0 ]] || fail "L: negative control expected exit 0, got $rc_l2"
grep -q ".opencode: directory exists but not mounted" <<<"$out_l2" || fail "L: negative control (no target lines) did not report not mounted; output: $out_l2"
if grep -q ".opencode: mounted" <<<"$out_l2"; then
  fail "L: negative control reported a genuinely unmounted target as mounted (regression)"
fi
grep -q "^set -euo pipefail$" "$SCRIPT" || fail "L: script no longer runs under set -euo pipefail (fix must not disable pipefail)"
[[ $failures -eq $start ]] && ok "L: early match in large mount output reports mounted for .opencode and plans; no-target control still reports not mounted; pipefail intact"

# ─── Scenario M (#1465): the color gate honours NO_COLOR ─────────────────
# The tty half of the gate predates this; NO_COLOR (https://no-color.org)
# is the half a terminal user sets explicitly. A pty-driven run is not
# portable across the test environments, so pin the gate's shape (the
# Scenario D precedent) and the plain captured output together.
start=$failures
grep -q 'NO_COLOR' "$SCRIPT" || fail "M: opencode-share.sh does not consult NO_COLOR"
grep -q '\-t 1' "$SCRIPT" || fail "M: opencode-share.sh lost its not-a-terminal color gate"
out_m="$(bash "$SCRIPT" --dry-run --source "$SRC" "$GOOD1" 2>&1)"
if [[ "$out_m" == *$'\033'* ]]; then
  fail "M: captured (non-terminal) output contains ANSI escape bytes"
fi
[[ $failures -eq $start ]] && ok "M: color gate consults NO_COLOR and the tty; captured output is plain"


# ─── Scenario N (#1559): --status source extraction is fixed-string ───────
# do_status used a plain regex grep to extract the mount source, so a
# sibling mount whose path differs from the target at a '.' position
# (projXect vs proj.ect) matched the target's pattern and its source was
# reported (newline-joined) as the target's source. This scenario drives
# the REAL --status path with a stub `mount` listing the sibling FIRST.
start=$failures
STUB_BIN_N="$TMP_ROOT/stub-bin-n"; mkdir -p "$STUB_BIN_N"
STATUS_TARGET="$TMP_ROOT/proj.ect"
mkdir -p "$STATUS_TARGET/.opencode"
write_bash_stub "$STUB_BIN_N/mount" <<'STUB'
printf 'wrongsrce on %s (fuse, local)\n' "$STATUS_SIBLING/.opencode"
printf 'rightsrc on %s (fuse, local)\n' "$STATUS_TARGET_DIR/.opencode"
printf 'rightsrc on %s (fuse, local)\n' "$STATUS_TARGET_DIR/.opencode/plans"
STUB
chmod +x "$STUB_BIN_N/mount"
out_n="$(STATUS_SIBLING="$TMP_ROOT/projXect" STATUS_TARGET_DIR="$STATUS_TARGET" PATH="$STUB_BIN_N:$PATH" bash "$SCRIPT" --status --source "$SRC" "$STATUS_TARGET" 2>&1)"; rc_n=$?
[[ $rc_n -eq 0 ]] || fail "N: status expected exit 0, got $rc_n; output: $out_n"
grep -qF ".opencode: mounted (source: rightsrc)" <<<"$out_n" || fail "N: --status did not report only the target's own source; output: $out_n"
grep -qF "plans/:   mounted (source: rightsrc)" <<<"$out_n" || fail "N: plans --status did not report only the target's own source; output: $out_n"
if grep -q "wrongsrce" <<<"$out_n"; then
  fail "N: sibling mount source reported as the target's source (regression)"
fi
[[ $failures -eq $start ]] && ok "N: sibling mount differing at a '.' position listed first; --status reports only the target's own source"

# ─── Scenario O (#1772): mode-effectiveness refusal ───────────────────────
# --dry-run has no consumer in status mode (do_status never reads it), so
# it now refuses post-parse at exit 2, naming the flag and the mode (both
# orders). --source is pinned as accepted with --status here too: it is a
# global option (scenarios K/L/N pass it with unmount/status controls).
start=$failures
out_o4="$(bash "$SCRIPT" --status --dry-run "$GOOD1" 2>&1)"; rc_o4=$?
[[ $rc_o4 -eq 2 ]] || fail "O: --status --dry-run expected exit 2, got $rc_o4"
grep -q -- "--status conflicts with mode flags: --dry-run" <<<"$out_o4" || fail "O: --status --dry-run did not name flag and mode"
out_o5="$(bash "$SCRIPT" --dry-run --status "$GOOD1" 2>&1)"; rc_o5=$?
[[ $rc_o5 -eq 2 ]] || fail "O: --dry-run --status expected exit 2, got $rc_o5"
grep -q -- "--status conflicts with mode flags: --dry-run" <<<"$out_o5" || fail "O: --dry-run --status did not name flag and mode"
# Controls: the judged mode still works without the dead flag, --dry-run
# stays effective where it has a consumer, --source stays accepted.
out_o6="$(bash "$SCRIPT" --status "$GOOD1" 2>&1)"; rc_o6=$?
[[ $rc_o6 -eq 0 ]] || fail "O: plain --status expected exit 0, got $rc_o6"
out_o7="$(bash "$SCRIPT" --unmount --dry-run "$GOOD1" 2>&1)"; rc_o7=$?
[[ $rc_o7 -eq 0 ]] || fail "O: --unmount --dry-run expected exit 0, got $rc_o7"
out_o8="$(bash "$SCRIPT" --status --source "$SRC" "$GOOD1" 2>&1)"; rc_o8=$?
[[ $rc_o8 -eq 0 ]] || fail "O: --status --source expected exit 0 (global option), got $rc_o8"
[[ $failures -eq $start ]] && ok "O: --dry-run refuses at exit 2 in status mode; --source stays accepted; controls pass"

# ─── Scenario P (#1759): --unmount must not strand a symlinked .opencode ──
# do_unmount's cleanup ran an unchecked `rmdir` on whatever [[ -d ]] let
# through: rmdir refuses a symlink (ENOTDIR), the result was never checked,
# and the run printed "Unmounted" / exit 0 with the symlink still in place;
# a dangling symlink failed [[ -d ]] and was skipped with no message at
# all. This scenario reuses scenario K's stub mode (nothing mounted), with
# the rmdir stub's RMDIR_RC seam: the symlinked cases use the REAL unlink,
# so the post-state is asserted on disk, not on stub logs.
start=$failures
P_LINK_TARGET="$TMP_ROOT/p-link-target"; mkdir -p "$P_LINK_TARGET"
P_LINK_SRC="$TMP_ROOT/p-link-src"; mkdir -p "$P_LINK_SRC"
ln -s "$P_LINK_SRC" "$P_LINK_TARGET/.opencode"
P_DANGLE_TARGET="$TMP_ROOT/p-dangle-target"; mkdir -p "$P_DANGLE_TARGET"
ln -s "$TMP_ROOT/p-no-such-place" "$P_DANGLE_TARGET/.opencode"
P_DIR_TARGET="$TMP_ROOT/p-dir-target"; mkdir -p "$P_DIR_TARGET/.opencode"
run_p() {
  local target="$1"
  export RMDIR_RC="$2"
  export UMOUNT_RC=0
  : > "$MOUNT_STATE"
  : > "$UMOUNT_LOG"; : > "$RMDIR_LOG"
  if [[ "$k_mode" == "direct" ]]; then
    env -u OPENCODE_SHARE_TEST_MACFUSE_MARKER PATH="$STUB_BIN:$PATH" \
      bash "$SCRIPT" --unmount --source "$SRC" "$target" 2>&1
  elif [[ "$k_mode" == "namespace" ]]; then
    local up="$TMP_ROOT/ov-up-p-$RANDOM" work="$TMP_ROOT/ov-work-p-$RANDOM"
    mkdir -p "$up" "$work"
    unshare -rm bash "$TMP_ROOT/fake-macfuse.sh" "$up" "$work" \
      env -u OPENCODE_SHARE_TEST_MACFUSE_MARKER PATH="$STUB_BIN:$PATH" \
      bash "$SCRIPT" --unmount --source "$SRC" "$target" 2>&1
  else
    OPENCODE_SHARE_TEST_MACFUSE_MARKER="$FAKE_MACFUSE_MARKER" \
      PATH="$STUB_BIN:$PATH" bash "$SCRIPT" --unmount --source "$SRC" "$target" 2>&1
  fi
}
out_p1="$(run_p "$P_LINK_TARGET" 0)"; rc_p1=$?
[[ $rc_p1 -eq 0 ]] || fail "P: symlinked target expected exit 0, got $rc_p1"
[[ ! -L "$P_LINK_TARGET/.opencode" && ! -e "$P_LINK_TARGET/.opencode" ]] || fail "P: symlinked .opencode left behind after --unmount (regression)"
grep -q "Unmounted .opencode from $P_LINK_TARGET" <<<"$out_p1" || fail "P: symlinked target not reported Unmounted after unlink"
grep -q "Done (unmount 1 target(s))" <<<"$out_p1" || fail "P: symlinked target missing the Done line"
out_p2="$(run_p "$P_DANGLE_TARGET" 0)"; rc_p2=$?
[[ $rc_p2 -eq 0 ]] || fail "P: dangling-symlink target expected exit 0, got $rc_p2"
[[ ! -L "$P_DANGLE_TARGET/.opencode" ]] || fail "P: dangling .opencode symlink left behind silently (regression)"
grep -q "$P_DANGLE_TARGET/.opencode" <<<"$out_p2" || fail "P: dangling symlink never named in the output (regression)"
out_p3="$(run_p "$P_DIR_TARGET" 1)"; rc_p3=$?
[[ $rc_p3 -ne 0 ]] || fail "P: failing rmdir expected non-zero exit, got $rc_p3"
grep -q "Failed to remove empty mount point: $P_DIR_TARGET/.opencode" <<<"$out_p3" || fail "P: rmdir failure not named on stderr"
grep -q "1 target(s) had errors" <<<"$out_p3" || fail "P: rmdir failure not counted in the summary"
if grep -q "Unmounted .opencode from" <<<"$out_p3"; then
  fail "P: target with a failed rmdir reported as Unmounted (regression)"
fi
if grep -q "Done (unmount" <<<"$out_p3"; then
  fail "P: success Done line printed for a failed rmdir (regression)"
fi
out_p4="$(run_p "$P_DIR_TARGET" 0)"; rc_p4=$?
[[ $rc_p4 -eq 0 ]] || fail "P: RMDIR_RC=0 control expected exit 0, got $rc_p4"
grep -q "Unmounted .opencode from $P_DIR_TARGET" <<<"$out_p4" || fail "P: RMDIR_RC=0 control did not report Unmounted"
grep -q "Done (unmount 1 target(s))" <<<"$out_p4" || fail "P: RMDIR_RC=0 control missing the Done line"
[[ -s "$RMDIR_LOG" ]] || fail "P: RMDIR_RC=0 control did not rmdir the empty mount point"
[[ $failures -eq $start ]] && ok "P: symlinked + dangling .opencode unlinked and reported; failing rmdir counted, named, no success lines; RMDIR_RC=0 control unchanged"

# ─── Scenario Q (#1894): help/version are sole-argument only ─────────
start=$failures
out_q1="$(bash "$SCRIPT" --help 2>&1)"; rc_q1=$?
[[ $rc_q1 -eq 0 ]] || fail "Q: --help expected exit 0, got $rc_q1"
grep -q "Usage: opencode-share" <<<"$out_q1" || fail "Q: --help did not print usage"
out_q2="$(bash "$SCRIPT" --version 2>&1)"; rc_q2=$?
[[ $rc_q2 -eq 0 ]] || fail "Q: --version expected exit 0, got $rc_q2"
grep -q "opencode-share 1.0.0" <<<"$out_q2" || fail "Q: --version did not print the version"
for flag in --help -h --version; do
  out_qx="$(bash "$SCRIPT" "$flag" extra 2>&1)"; rc_qx=$?
  [[ $rc_qx -eq 1 ]] || fail "Q: $flag extra expected exit 1, got $rc_qx"
  grep -q "unknown argument: extra" <<<"$out_qx" || fail "Q: $flag extra did not name the unaccounted argument"
done
out_q3="$(bash "$SCRIPT" --dry-run --help 2>&1)"; rc_q3=$?
[[ $rc_q3 -eq 1 ]] || fail "Q: --dry-run --help expected exit 1, got $rc_q3"
grep -q "must be the sole argument" <<<"$out_q3" || fail "Q: --dry-run --help did not explain the sole-argument rule"
[[ $failures -eq $start ]] && ok "Q: help/version succeed alone, fail as usage errors with unaccounted arguments (#1894)"

# ─── Scenario R (#2244): a mount from a different --source is not kept ────
# do_mount never compared the requested $SOURCE with the live base
# mount's source: fully mounted from A + --source B printed "Already
# fully mounted" and exited 0 (bindfs never invoked, target kept serving
# A), and partially mounted from A + --source B overlaid plans on A's
# mount and created $SOURCE/plans (B) based on a probe through A.
# Documented behavior: error naming both sources, exit non-zero, counted
# in the dispatch summary, before any overlay or $SOURCE mutation.
# This drives the REAL (non-dry-run) mount path with a stateful stub
# mount table whose lines are "<source> <mountpoint>", reusing scenario
# K's macFUSE-marker mode.
start=$failures
STUB_BIN_R="$TMP_ROOT/stub-bin-r"; mkdir -p "$STUB_BIN_R"
export MOUNT_STATE_R="$TMP_ROOT/mount-state-r"
export BINDFS_LOG="$TMP_ROOT/bindfs-calls.log"
write_bash_stub "$STUB_BIN_R/mount" <<'STUB'
while read -r src mp; do
  [[ -n "$mp" ]] && printf '%s on %s (fuse, local)\n' "$src" "$mp"
done < "$MOUNT_STATE_R"
STUB
write_bash_stub "$STUB_BIN_R/bindfs" <<'STUB'
echo "bindfs $*" >> "$BINDFS_LOG"
printf '%s %s\n' "$1" "$2" >> "$MOUNT_STATE_R"
exit 0
STUB
write_bash_stub "$STUB_BIN_R/umount" <<'STUB'
exit 0
STUB
chmod +x "$STUB_BIN_R/mount" "$STUB_BIN_R/bindfs" "$STUB_BIN_R/umount"
SRC_A_R="$TMP_ROOT/src-a-r"; mkdir -p "$SRC_A_R/plans"
SRC_B_FULL_R="$TMP_ROOT/src-b-full-r"; mkdir -p "$SRC_B_FULL_R"
SRC_B_PART_R="$TMP_ROOT/src-b-part-r"; mkdir -p "$SRC_B_PART_R"
SRC_C_R="$TMP_ROOT/src-c-r"; mkdir -p "$SRC_C_R"
SRC_D_R="$TMP_ROOT/src-d-r"; mkdir -p "$SRC_D_R"
R_TGT_FULL="$TMP_ROOT/r-tgt-full"; mkdir -p "$R_TGT_FULL/.opencode"
R_TGT_PART="$TMP_ROOT/r-tgt-part"; mkdir -p "$R_TGT_PART/.opencode"
R_TGT_OK_FULL="$TMP_ROOT/r-tgt-ok-full"; mkdir -p "$R_TGT_OK_FULL/.opencode"
R_TGT_OK_PART="$TMP_ROOT/r-tgt-ok-part"; mkdir -p "$R_TGT_OK_PART/.opencode"
run_r() {
  local src="$1" target="$2"
  : > "$BINDFS_LOG"
  if [[ "$k_mode" == "direct" ]]; then
    env -u OPENCODE_SHARE_TEST_MACFUSE_MARKER PATH="$STUB_BIN_R:$PATH" \
      bash "$SCRIPT" --source "$src" "$target" 2>&1
  elif [[ "$k_mode" == "namespace" ]]; then
    local up="$TMP_ROOT/ov-up-r-$RANDOM" work="$TMP_ROOT/ov-work-r-$RANDOM"
    mkdir -p "$up" "$work"
    unshare -rm bash "$TMP_ROOT/fake-macfuse.sh" "$up" "$work" \
      env -u OPENCODE_SHARE_TEST_MACFUSE_MARKER PATH="$STUB_BIN_R:$PATH" \
      bash "$SCRIPT" --source "$src" "$target" 2>&1
  else
    OPENCODE_SHARE_TEST_MACFUSE_MARKER="$FAKE_MACFUSE_MARKER" \
      PATH="$STUB_BIN_R:$PATH" bash "$SCRIPT" --source "$src" "$target" 2>&1
  fi
}
# R1: fully mounted from A, requested B -> error naming both, no bindfs.
printf '%s %s\n%s %s\n' "$SRC_A_R" "$R_TGT_FULL/.opencode" "$R_TGT_FULL/plans" "$R_TGT_FULL/.opencode/plans" > "$MOUNT_STATE_R"
out_r1="$(run_r "$SRC_B_FULL_R" "$R_TGT_FULL")"; rc_r1=$?
[[ $rc_r1 -ne 0 ]] || fail "R: fully-mounted-from-A + --source B expected non-zero exit, got $rc_r1"
grep -q "serves a different source" <<<"$out_r1" || fail "R: fully-mounted mismatch not named; output: $out_r1"
grep -qF "mounted source is $SRC_A_R" <<<"$out_r1" || fail "R: fully-mounted error did not name the mounted source A"
grep -qF "requested source is $SRC_B_FULL_R" <<<"$out_r1" || fail "R: fully-mounted error did not name the requested source B"
grep -q "1 target(s) had errors" <<<"$out_r1" || fail "R: fully-mounted mismatch not counted in the summary"
if grep -q "Already fully mounted" <<<"$out_r1"; then
  fail "R: fully-mounted-from-A still claimed as Already fully mounted for B (regression)"
fi
[[ ! -s "$BINDFS_LOG" ]] || fail "R: bindfs invoked on the fully-mounted mismatch path"
[[ ! -d "$SRC_B_FULL_R/plans" ]] || fail "R: fully-mounted mismatch created requested source B's plans/"
# R2: partially mounted from A (base only), requested B -> same error,
# and B must not be mutated based on observations through A.
printf '%s %s\n' "$SRC_A_R" "$R_TGT_PART/.opencode" > "$MOUNT_STATE_R"
out_r2="$(run_r "$SRC_B_PART_R" "$R_TGT_PART")"; rc_r2=$?
[[ $rc_r2 -ne 0 ]] || fail "R: partially-mounted-from-A + --source B expected non-zero exit, got $rc_r2"
grep -q "serves a different source" <<<"$out_r2" || fail "R: partially-mounted mismatch not named; output: $out_r2"
grep -qF "mounted source is $SRC_A_R" <<<"$out_r2" || fail "R: partially-mounted error did not name the mounted source A"
grep -qF "requested source is $SRC_B_PART_R" <<<"$out_r2" || fail "R: partially-mounted error did not name the requested source B"
[[ ! -s "$BINDFS_LOG" ]] || fail "R: bindfs invoked on the partially-mounted mismatch path (plans overlaid on foreign mount)"
[[ ! -d "$SRC_B_PART_R/plans" ]] || fail "R: partially-mounted mismatch mutated source B (created plans/) based on observations through A (regression)"
[[ ! -d "$R_TGT_PART/plans" ]] || fail "R: partially-mounted mismatch created the target's project-local plans/"
# R3 control: fully mounted from the REQUESTED source is still a
# successful skip.
printf '%s %s\n%s %s\n' "$SRC_C_R" "$R_TGT_OK_FULL/.opencode" "$R_TGT_OK_FULL/plans" "$R_TGT_OK_FULL/.opencode/plans" > "$MOUNT_STATE_R"
out_r3="$(run_r "$SRC_C_R" "$R_TGT_OK_FULL")"; rc_r3=$?
[[ $rc_r3 -eq 0 ]] || fail "R: same-source fully-mounted control expected exit 0, got $rc_r3; output: $out_r3"
grep -q "Already fully mounted" <<<"$out_r3" || fail "R: same-source control lost the Already fully mounted skip"
# R4 control: partially mounted from the REQUESTED source still
# completes the plans overlay (and may create that source's plans/).
printf '%s %s\n' "$SRC_D_R" "$R_TGT_OK_PART/.opencode" > "$MOUNT_STATE_R"
out_r4="$(run_r "$SRC_D_R" "$R_TGT_OK_PART")"; rc_r4=$?
[[ $rc_r4 -eq 0 ]] || fail "R: same-source partially-mounted control expected exit 0, got $rc_r4; output: $out_r4"
grep -q "Shared .opencode mounted at $R_TGT_OK_PART/.opencode" <<<"$out_r4" || fail "R: same-source partial control did not complete the mount"
grep -q "bindfs $R_TGT_OK_PART/plans $R_TGT_OK_PART/.opencode/plans" "$BINDFS_LOG" || fail "R: same-source partial control never overlaid plans via bindfs"
[[ $failures -eq $start ]] && ok "R: fully/partially mounted from A + --source B errors naming both sources, counted, no bindfs, no B mutation; same-source full/partial controls unchanged"

# ─── Scenario S (#2249): a source path containing spaces is not truncated ──
# mount_source extracted the live mount's source with awk '{print $1}',
# so a valid source named e.g. "source with spaces" read back as only
# its first word and do_mount refused the idempotent mount as serving
# a different source. This drives the REAL --dry-run path from the
# issue's repro (plus --status, which shares the extraction) with a
# stub mount table listing the spaced source as already mounted.
start=$failures
STUB_BIN_S="$TMP_ROOT/stub-bin-s"; mkdir -p "$STUB_BIN_S"
SPACED_SRC="$TMP_ROOT/source with spaces"; mkdir -p "$SPACED_SRC/plans"
S_TGT="$TMP_ROOT/s-tgt"; mkdir -p "$S_TGT/.opencode"
write_bash_stub "$STUB_BIN_S/mount" <<'STUB'
printf '%s on %s (fuse, local)\n' "$SPACED_SRC_ENV" "$S_TGT_ENV/.opencode"
printf '%s on %s (fuse, local)\n' "$S_TGT_ENV/plans" "$S_TGT_ENV/.opencode/plans"
STUB
chmod +x "$STUB_BIN_S/mount"
out_s1="$(SPACED_SRC_ENV="$SPACED_SRC" S_TGT_ENV="$S_TGT" PATH="$STUB_BIN_S:$PATH" \
  bash "$SCRIPT" --dry-run --source "$SPACED_SRC" "$S_TGT" 2>&1)"; rc_s1=$?
[[ $rc_s1 -eq 0 ]] || fail "S: same-source (spaced path) fully-mounted dry-run expected exit 0, got $rc_s1; output: $out_s1"
grep -q "Already fully mounted" <<<"$out_s1" || fail "S: spaced same-source mount not recognised as already mounted; output: $out_s1"
if grep -q "serves a different source" <<<"$out_s1"; then
  fail "S: spaced same-source mount refused as a different source (regression)"
fi
out_s2="$(SPACED_SRC_ENV="$SPACED_SRC" S_TGT_ENV="$S_TGT" PATH="$STUB_BIN_S:$PATH" \
  bash "$SCRIPT" --status --source "$SPACED_SRC" "$S_TGT" 2>&1)"; rc_s2=$?
[[ $rc_s2 -eq 0 ]] || fail "S: --status expected exit 0, got $rc_s2; output: $out_s2"
grep -qF ".opencode: mounted (source: $SPACED_SRC)" <<<"$out_s2" || fail "S: --status did not report the full spaced source; output: $out_s2"
[[ $failures -eq $start ]] && ok "S: source path containing spaces parses in full; same-source mount recognised (dry-run + status)"

# ─── Scenario T (#2296): a failed source plans/ mkdir must name itself ────
# Consolidation of PRs #2298 + #2299 (shepherd issue #2346): both fixed
# the same bare unchecked mkdir in do_mount with the identical checked
# line; this scenario keeps #2299's privileged-runner failure mechanism
# and no-overlay-bindfs assertion (T1) and #2298's multi-target case
# (T2) and writable control (T3).
# The bug: do_mount created $SOURCE/plans with a bare unchecked mkdir:
# on a read-only source the raw mkdir error scrolled by, the run blamed
# the downstream plans overlay instead (or rode through to success),
# and the mkdir step never contributed its own error. The mkdir result
# is now checked: the run names $SOURCE/plans in an [er] line, returns
# non-zero, and the target is counted in the dispatch summary. Drives
# the REAL (non-dry-run) mount path reusing scenario R's stub mode: the
# base mount is present from the requested source, the plans overlay
# is not.
start=$failures
run_t() {
  local src="$1"; shift
  : > "$BINDFS_LOG"
  if [[ "$k_mode" == "direct" ]]; then
    env -u OPENCODE_SHARE_TEST_MACFUSE_MARKER PATH="$STUB_BIN_R:$PATH" \
      bash "$SCRIPT" --source "$src" "$@" 2>&1
  elif [[ "$k_mode" == "namespace" ]]; then
    local up="$TMP_ROOT/ov-up-t-$RANDOM" work="$TMP_ROOT/ov-work-t-$RANDOM"
    mkdir -p "$up" "$work"
    unshare -rm bash "$TMP_ROOT/fake-macfuse.sh" "$up" "$work" \
      env -u OPENCODE_SHARE_TEST_MACFUSE_MARKER PATH="$STUB_BIN_R:$PATH" \
      bash "$SCRIPT" --source "$src" "$@" 2>&1
  else
    OPENCODE_SHARE_TEST_MACFUSE_MARKER="$FAKE_MACFUSE_MARKER" \
      PATH="$STUB_BIN_R:$PATH" bash "$SCRIPT" --source "$src" "$@" 2>&1
  fi
}
# T1 (#2299): read-only source with a regular file at $SOURCE/plans, so
# mkdir -p fails even for a privileged runner -> the mkdir itself is
# named in an [er] line, the target counts, the plans overlay is never
# blamed, and no overlay bindfs is attempted.
SRC_T1="$TMP_ROOT/src-t1"; mkdir -p "$SRC_T1"
touch "$SRC_T1/plans"
chmod a-w "$SRC_T1"
TGT_T1="$TMP_ROOT/t-tgt1"; mkdir -p "$TGT_T1/.opencode"
printf '%s %s\n' "$SRC_T1" "$TGT_T1/.opencode" > "$MOUNT_STATE_R"
out_t1="$(run_t "$SRC_T1" "$TGT_T1")"; rc_t1=$?
chmod u+w "$SRC_T1"
[[ $rc_t1 -ne 0 ]] || fail "T: read-only source expected non-zero exit, got $rc_t1"
grep -qF "Cannot create plans/ in source .opencode: $SRC_T1/plans" <<<"$out_t1" || fail "T: failed mkdir not named with the source plans dir; output: $out_t1"
grep -q "1 target(s) had errors" <<<"$out_t1" || fail "T: read-only target not counted in the summary"
if grep -q "Failed to mount plans overlay" <<<"$out_t1"; then
  fail "T: downstream plans overlay still blamed for the mkdir failure (regression)"
fi
if grep -q "bindfs $TGT_T1/plans $TGT_T1/.opencode/plans" "$BINDFS_LOG"; then
  fail "T: plans overlay bindfs attempted after the failed mkdir (regression)"
fi
# T2 (#2298): multi-target -- the read-only target fails with its own
# diagnosis while the other target (its plans/ already visible) still
# mounts. Same privileged-runner guard as T1: a regular file sits at
# $SOURCE/plans so the mkdir fails even when permission bits do not
# bind (the fleet-command executor runs as root); the good target
# skips the mkdir entirely because its target-side plans/ exists.
SRC_T_RO="$TMP_ROOT/src-t-ro"; mkdir -p "$SRC_T_RO"
touch "$SRC_T_RO/plans"
chmod a-w "$SRC_T_RO"
TGT_T_RO="$TMP_ROOT/t-tgt-ro"; mkdir -p "$TGT_T_RO/.opencode"
TGT_T_GOOD="$TMP_ROOT/t-tgt-good"; mkdir -p "$TGT_T_GOOD/.opencode/plans"
printf '%s %s\n%s %s\n' "$SRC_T_RO" "$TGT_T_RO/.opencode" "$SRC_T_RO" "$TGT_T_GOOD/.opencode" > "$MOUNT_STATE_R"
out_t2="$(run_t "$SRC_T_RO" "$TGT_T_RO" "$TGT_T_GOOD")"; rc_t2=$?
chmod u+w "$SRC_T_RO"
[[ $rc_t2 -eq 1 ]] || fail "T: multi-target expected exit 1, got $rc_t2"
grep -qF "Cannot create plans/ in source .opencode: $SRC_T_RO/plans" <<<"$out_t2" || fail "T: multi-target read-only diagnosis missing; output: $out_t2"
grep -q "Shared .opencode mounted at $TGT_T_GOOD/.opencode" <<<"$out_t2" || fail "T: multi-target good target never mounted"
grep -q "1 target(s) had errors" <<<"$out_t2" || fail "T: multi-target summary did not count exactly the read-only target"
# T3 (#2298): writable control -- plans/ is created and the mount proceeds.
SRC_T_W="$TMP_ROOT/src-t-w"; mkdir -p "$SRC_T_W"
TGT_T_W="$TMP_ROOT/t-tgt-w"; mkdir -p "$TGT_T_W/.opencode"
printf '%s %s\n' "$SRC_T_W" "$TGT_T_W/.opencode" > "$MOUNT_STATE_R"
out_t3="$(run_t "$SRC_T_W" "$TGT_T_W")"; rc_t3=$?
[[ $rc_t3 -eq 0 ]] || fail "T: writable control expected exit 0, got $rc_t3; output: $out_t3"
[[ -d "$SRC_T_W/plans" ]] || fail "T: writable control did not create the source plans/"
grep -q "Done (mount 1 target(s))" <<<"$out_t3" || fail "T: writable control missing the Done line"
[[ $failures -eq $start ]] && ok "T: failed source plans/ mkdir names the source plans dir, counts the target, no overlay blame or attempt (privileged-proof); multi-target peer still mounts; writable control unchanged"

# ─── Scenario U (#2495): a target path with a literal backslash-n survives ──
# mount_source passed the " on <target> (" delimiter to awk with -v,
# which applies awk escape processing to the value: a target directory
# whose name contains a literal backslash followed by the letter n had
# those two bytes rewritten to a newline inside the delimiter, so the
# delimiter never matched the mount-table line, mount_source returned
# empty, and do_mount's foreign-source guard (which only rejects a
# non-empty source) failed open -- fully mounted from A + --source B
# printed "Already fully mounted" and exited 0. The delimiter now
# reaches awk via ENVIRON, which is not escape-processed. This drives
# the REAL (non-dry-run) mount path reusing scenario R's stub mode.
start=$failures
SRC_A_U="$TMP_ROOT/src-a-u"; mkdir -p "$SRC_A_U/plans"
SRC_B_U="$TMP_ROOT/src-b-u"; mkdir -p "$SRC_B_U"
U_TGT="$TMP_ROOT/"'u-tgt-\n'; mkdir -p "$U_TGT/.opencode"
# U1: fully mounted from A at the backslash-n target, requested B ->
# error naming both sources, no bindfs, target counted.
printf '%s %s\n%s %s\n' "$SRC_A_U" "$U_TGT/.opencode" "$U_TGT/plans" "$U_TGT/.opencode/plans" > "$MOUNT_STATE_R"
out_u1="$(run_r "$SRC_B_U" "$U_TGT")"; rc_u1=$?
[[ $rc_u1 -ne 0 ]] || fail "U: backslash-n target fully-mounted-from-A + --source B expected non-zero exit, got $rc_u1"
grep -q "serves a different source" <<<"$out_u1" || fail "U: backslash-n mismatch not named; output: $out_u1"
grep -qF "mounted source is $SRC_A_U" <<<"$out_u1" || fail "U: error did not name the mounted source A"
grep -qF "requested source is $SRC_B_U" <<<"$out_u1" || fail "U: error did not name the requested source B"
grep -q "1 target(s) had errors" <<<"$out_u1" || fail "U: backslash-n mismatch not counted in the summary"
if grep -q "Already fully mounted" <<<"$out_u1"; then
  fail "U: backslash-n target still claimed as Already fully mounted for B (regression)"
fi
[[ ! -s "$BINDFS_LOG" ]] || fail "U: bindfs invoked on the backslash-n mismatch path"
# U2 control: fully mounted from the REQUESTED source at the same
# backslash-n target is still a successful skip.
printf '%s %s\n%s %s\n' "$SRC_A_U" "$U_TGT/.opencode" "$U_TGT/plans" "$U_TGT/.opencode/plans" > "$MOUNT_STATE_R"
out_u2="$(run_r "$SRC_A_U" "$U_TGT")"; rc_u2=$?
[[ $rc_u2 -eq 0 ]] || fail "U: same-source backslash-n control expected exit 0, got $rc_u2; output: $out_u2"
grep -q "Already fully mounted" <<<"$out_u2" || fail "U: same-source backslash-n control lost the Already fully mounted skip"
[[ $failures -eq $start ]] && ok "U: target path containing a literal backslash-n preserves its bytes in the mount-source match; foreign source errors naming both, same-source control unchanged"

# ─── Scenario V (#2730): a foreign plans overlay is not kept ───────────────
# The base mount got a foreign-source guard in #2244, but the plans
# overlay did not: base mounted from the requested source + plans
# overlay mounted from some other directory printed "Already fully
# mounted" and exited 0 while plans resolved to the foreign directory.
# Error naming both, counted, no bindfs. Same-source control is R3.
start=$failures
FOREIGN_PLANS_V="$TMP_ROOT/foreign-plans-v"; mkdir -p "$FOREIGN_PLANS_V"
V_TGT="$TMP_ROOT/v-tgt"; mkdir -p "$V_TGT/.opencode"
printf '%s %s\n%s %s\n' "$SRC_A_R" "$V_TGT/.opencode" "$FOREIGN_PLANS_V" "$V_TGT/.opencode/plans" > "$MOUNT_STATE_R"
out_v1="$(run_r "$SRC_A_R" "$V_TGT")"; rc_v1=$?
[[ $rc_v1 -ne 0 ]] || fail "V: foreign plans overlay expected non-zero exit, got $rc_v1"
grep -q "Plans overlay" <<<"$out_v1" || fail "V: foreign plans overlay not named; output: $out_v1"
grep -qF "mounted source is $FOREIGN_PLANS_V" <<<"$out_v1" || fail "V: error did not name the foreign plans source"
grep -qF "expected project plans at $V_TGT/plans" <<<"$out_v1" || fail "V: error did not name the expected project plans"
grep -q "1 target(s) had errors" <<<"$out_v1" || fail "V: foreign plans overlay not counted in the summary"
if grep -q "Already fully mounted" <<<"$out_v1"; then
  fail "V: foreign plans overlay still claimed as Already fully mounted (regression)"
fi
[[ ! -s "$BINDFS_LOG" ]] || fail "V: bindfs invoked on the foreign-plans path"
[[ $failures -eq $start ]] && ok "V: foreign plans overlay errors naming both directories, counted, no bindfs; same-source control unchanged (R3)"

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "all opencode-share tests passed"
harness_summary
