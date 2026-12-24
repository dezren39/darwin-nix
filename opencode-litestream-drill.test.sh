#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Fixture restore drill + wrapper safety + both-volume capacity preflight +
# real evaluated opencode-db-protection.nix module proof (default OFF vs
# enabled ON, real built guard wrapper on idle WAL DB, rendered JSON config).
#
# Run: env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT ./opencode-litestream-drill.test.sh
# It is run by the flake check `opencode-litestream-drill-tests`.
set -u

unset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT

cd "$(dirname "$0")" || exit

# shellcheck source=lib/test-harness.sh
. ./lib/test-harness.sh
harness_init || exit 1
export XDG_CONFIG_DIRS="$HARNESS_ROOT/xdg/config-dirs"
export XDG_DATA_DIRS="$HARNESS_ROOT/xdg/data-dirs"
mkdir -p "$XDG_CONFIG_DIRS" "$XDG_DATA_DIRS"

failures=0
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }
ok() { echo "ok: $1"; }

WORK="$HARNESS_ROOT/work"
mkdir -p "$WORK"
LS_PID=""
cleanup() {
  if [ -n "$LS_PID" ]; then
    kill -TERM "$LS_PID" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$LS_PID" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL "$LS_PID" 2>/dev/null || true
    wait "$LS_PID" 2>/dev/null || true
    LS_PID=""
  fi
  chmod -R u+rwx "$WORK" 2>/dev/null || true
  rm -rf "$WORK" "$HARNESS_ROOT"
}
trap cleanup EXIT

PYTHON3="$(command -v python3)"
SQLITE3="$(command -v sqlite3)"
LITESTREAM_BIN="${OPENCODE_LITESTREAM_BIN:-$(command -v litestream || true)}"
CLI="${EVAL_CLI_WRAPPER:-$PWD/opencode-litestream-cli.sh}"
PREFLIGHT="${EVAL_PREFLIGHT_WRAPPER:-$PWD/opencode-litestream-preflight.sh}"
NIX_MOD="$PWD/opencode-db-protection.nix"

mode_octal() {
  stat -c '%a' "$1" 2>/dev/null || /usr/bin/stat -f '%Lp' "$1" 2>/dev/null
}

if [ -z "$LITESTREAM_BIN" ] || [ ! -x "$LITESTREAM_BIN" ]; then
  fail "litestream binary not found (set OPENCODE_LITESTREAM_BIN or add litestream to PATH)"
  HARNESS_FAILURES="$failures"
  harness_summary
fi

# --- 1. Real evaluated Nix module checks (default OFF vs enabled ON) ---------
RENDERED_CFG_PATH="${EVAL_LITESTREAM_CONFIG:-}"
if [ -n "${EVAL_DEFAULT_JSON:-}" ] && [ -n "${EVAL_ENABLED_JSON:-}" ]; then
  if "$PYTHON3" -I - "$EVAL_DEFAULT_JSON" "$EVAL_ENABLED_JSON" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
e = json.load(open(sys.argv[2], encoding="utf-8"))
assert "opencode-litestream" not in d["agents"], f"default OFF must omit opencode-litestream: {d['agents']}"
assert "apfs-snapshot-hourly" not in d["agents"], f"duplicate apfs-snapshot-hourly present: {d['agents']}"
for req in ("opencode-db-guard-watch", "opencode-db-backup-hourly", "opencode-db-offsite"):
    assert req in d["agents"], f"missing default agent {req}: {d['agents']}"
assert "opencode-litestream" in e["agents"], f"enabled ON must define opencode-litestream: {e['agents']}"
assert "apfs-snapshot-hourly" not in e["agents"], f"duplicate apfs-snapshot-hourly present when enabled: {e['agents']}"

# Verify actual rendered scripts from evaluated module (no regex-only source scrape).
offsite_txt = open(e["offsite_script"], encoding="utf-8").read()
assert "--state-path" not in offsite_txt, f"scheduled offsite must not include broad --state-path: {offsite_txt}"
hourly_txt = open(e["hourly_script"], encoding="utf-8").read()
assert "opencode-db-snapshot backup" in hourly_txt, "hourly must call opencode-db-snapshot backup"
assert "opencode-db-backup.sh" not in hourly_txt, "hourly must not call legacy opencode-db-backup.sh"
ls_txt = open(e["litestream_start_script"], encoding="utf-8").read()
assert "umask 077" in ls_txt, "litestreamStart must enforce umask 077"
assert "opencode-db-guard gate" in ls_txt, "litestreamStart must run guard gate"
assert "opencode-litestream-preflight" in ls_txt, "litestreamStart must run preflight"

# Verify full rendered litestreamConfig JSON (dbs, replica, retention).
cfg = json.load(open(e["litestream_config"], encoding="utf-8"))
assert cfg["l0-retention"] == "1h", cfg
assert cfg["levels"] == [{"interval": "30s"}, {"interval": "5m"}, {"interval": "1h"}], cfg
assert cfg["snapshot"] == {"interval": "24h", "retention": "168h"}, cfg
assert len(cfg["dbs"]) == 1, cfg
assert cfg["dbs"][0]["path"].endswith("/.local/share/opencode/opencode.db"), cfg
assert cfg["dbs"][0]["replica"]["type"] == "file", cfg
assert cfg["dbs"][0]["replica"]["path"].endswith("/opencode-backup/litestream"), cfg
PY
  then
    ok "real evaluated module verified: default OFF omits opencode-litestream, enabled ON adds it, no duplicate APFS agent, no scheduled --state-path, full rendered config JSON valid"
  else
    fail "real evaluated module assertion failed"
  fi
else
  # Direct host fallback (outside Nix sandbox): still verify rendered JSON if provided or basic module invariants.
  if "$PYTHON3" -I - "$NIX_MOD" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read()
code = "\n".join(l for l in src.splitlines() if not l.lstrip().startswith("#"))
assert "options.services.opencode.litestream.enable = lib.mkEnableOption" in code
assert "lib.optionalAttrs cfg.enable" in code
assert "apfs-snapshot-hourly =" not in code
assert "--state-path" not in code
assert "--set-default OPENCODE_DB_SQLITE3" in code
assert "umask 077" in code
PY
  then
    ok "module source invariants verified (direct run; full Nix eval runs in opencode-litestream-drill-tests check)"
  else
    fail "module source invariant failed"
  fi
fi

# --- 1b. L1 end-to-end check on REAL built guard wrapper (idle WAL DB, no -shm)
if [ -n "${EVAL_GUARD_WRAPPER:-}" ] && [ -x "$EVAL_GUARD_WRAPPER" ]; then
  ICASE="$WORK/idle-wal-l1"
  mkdir -p "$ICASE/share/log" "$ICASE/state" "$ICASE/bin"
  IDB="$ICASE/share/opencode.db"
  "$SQLITE3" "$IDB" "PRAGMA journal_mode=WAL; CREATE TABLE session_v2(id TEXT PRIMARY KEY); INSERT INTO session_v2 VALUES('s1'); INSERT INTO session_v2 VALUES('s2');" >/dev/null
  rm -f "$IDB-wal" "$IDB-shm"
  [ ! -e "$IDB-wal" ] && [ ! -e "$IDB-shm" ] || fail "L1 fixture still has -wal/-shm"
  printf '#!%s\nexit 0\n' "$(command -v bash)" >"$ICASE/bin/noop"
  chmod +x "$ICASE/bin/noop"
  # Deliberately DO NOT set OPENCODE_DB_SQLITE3 so the wrapper's baked Nix sqlite3 is tested!
  l1_out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT -u OPENCODE_DB_SQLITE3 \
    OPENCODE_DB_PATH="$IDB" \
    OPENCODE_DB_GUARD_STATE="$ICASE/state" \
    OPENCODE_DB_GUARD_LOG="$ICASE/share/log/opencode.log" \
    OPENCODE_DB_GUARD_SNAPSHOT_CMD="" \
    OPENCODE_DB_GUARD_NOTIFY_CMD="$ICASE/bin/noop" \
    OPENCODE_DB_GUARD_ALERT_CMD="" \
    OPENCODE_DB_GUARD_EVENT_CMD="" \
    OPENCODE_DB_GUARD_LSOF="$ICASE/bin/noop" \
    OPENCODE_DB_GUARD_PS="$ICASE/bin/noop" \
    OPENCODE_DB_GUARD_STOP_CMD="" \
    OPENCODE_DB_GUARD_KILL="$ICASE/bin/noop" \
    OPENCODE_DB_GUARD_GATE_SLEEP=0 \
    "$EVAL_GUARD_WRAPPER" gate 2>&1)"
  l1_rc=$?
  [ "$l1_rc" -eq 0 ] && grep -q '^sessions=2$' "$ICASE/state/watermark" \
    && ok "L1: real built guard wrapper (baked Nix sqlite3) passes gate on idle WAL DB without -wal/-shm" \
    || fail "L1: real built guard wrapper failed on idle WAL DB rc=$l1_rc: $l1_out"
fi

# --- 2. Safe CLI wrapper tests (L2 casefold + missing-parent .. + metadata) --
WCASE="$WORK/wrapper"
mkdir -p "$WCASE/live" "$WCASE/out" "$WCASE/alias"
LIVE_DB="$WCASE/live/opencode.db"
"$SQLITE3" "$LIVE_DB" "CREATE TABLE session_v2(id TEXT PRIMARY KEY); INSERT INTO session_v2 VALUES('s1');" >/dev/null
ln -s "$WCASE/live" "$WCASE/alias/dirlink"
ln -s "$LIVE_DB" "$WCASE/alias/dblink.db"

run_cli() {
  out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
    OPENCODE_LITESTREAM_BIN="$LITESTREAM_BIN" \
    OPENCODE_LITESTREAM_CONFIG="$WCASE/dummy.yml" \
    OPENCODE_LITESTREAM_PYTHON="$PYTHON3" \
    OPENCODE_DB_PATH="$LIVE_DB" \
    "$CLI" "$@" 2>&1)"
  rc=$?
}

run_cli version
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '0\.5\.' && ok "wrapper: version works without -config ($out)" || fail "wrapper version rc=$rc: $out"
run_cli -h
[ "$rc" -eq 0 ] && ok "wrapper: -h works without -config" || fail "wrapper -h rc=$rc: $out"
run_cli restore -h
[ "$rc" -eq 0 ] && ok "wrapper: restore -h works without -config" || fail "wrapper restore -h rc=$rc: $out"
run_cli ltx -h
[ "$rc" -eq 0 ] && ok "wrapper: ltx -h works without -config" || fail "wrapper ltx -h rc=$rc: $out"

# Late -h after positional or `--` MUST NOT bypass restore safety check.
run_cli restore "$LIVE_DB" -h
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'explicit -o' && ok "wrapper: late -h after positional does NOT bypass restore checks" || fail "late -h rc=$rc: $out"
run_cli restore -- -h
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'explicit -o' && ok "wrapper: -h after -- does NOT bypass restore checks" || fail "post--- -h rc=$rc: $out"

run_cli restore "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'explicit -o' && ok "wrapper: restore without -o refused" || fail "no -o rc=$rc: $out"

run_cli restore -o "$LIVE_DB" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'live database' && ok "wrapper: restore onto live DB refused" || fail "live target rc=$rc: $out"

run_cli restore -o "$WCASE/alias/dblink.db" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'live database' && ok "wrapper: restore via symlink alias to live DB refused" || fail "symlink target rc=$rc: $out"

run_cli restore -o "$WCASE/alias/dirlink/opencode.db-wal" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'live database' && ok "wrapper: restore onto symlinked live DB group sidecar refused" || fail "sidecar target rc=$rc: $out"

run_cli restore -o "$WCASE/live/opencode.db.owner.json" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'live database' && ok "wrapper: restore onto live DB .owner.json refused" || fail "owner target rc=$rc: $out"

# L2: case-variant APFS bypasses (including when live DB is absent).
run_cli restore -o "$WCASE/live/OPENCODE.DB-journal" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'live database' && ok "L2: case-variant OPENCODE.DB-journal refused" || fail "L2 OPENCODE.DB-journal rc=$rc: $out"

mv "$LIVE_DB" "$WCASE/live.moved"
run_cli restore -o "$WCASE/live/OPENCODE.DB" "$LIVE_DB"
mv "$WCASE/live.moved" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'live database' && ok "L2: case-variant OPENCODE.DB refused even when live DB is absent" || fail "L2 absent OPENCODE.DB rc=$rc: $out"

# Parent finding: missing-parent traversal `$liveDir/missing/../opencode.db` and metadata-dir descendants.
run_cli restore -o "$WCASE/live/missing/../opencode.db" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'live database' && ok "missing-parent traversal \$liveDir/missing/../opencode.db refused" || fail "missing-parent traversal rc=$rc: $out"

run_cli restore -o "$WCASE/live/missing/../OPENCODE.DB-wal" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'live database' && ok "missing-parent case-variant traversal \$liveDir/missing/../OPENCODE.DB-wal refused" || fail "missing-parent case traversal rc=$rc: $out"

run_cli restore -o "$WCASE/live/.opencode.db-litestream/ltx/0/x.db" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'metadata directory' && ok "descendant of .opencode.db-litestream refused" || fail "dot-meta descendant rc=$rc: $out"

run_cli restore -o "$WCASE/live/.OPENCODE.DB-LITESTREAM/sub/x.db" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'metadata directory' && ok "case-variant descendant of .OPENCODE.DB-LITESTREAM refused" || fail "case dot-meta descendant rc=$rc: $out"

run_cli restore -o "$WCASE/live/opencode.db-litestream/nested/x.db" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'metadata directory' && ok "descendant of opencode.db-litestream refused" || fail "plain-meta descendant rc=$rc: $out"

# Symlink + '..' alias: safe/portal -> protected/child, so OS lookup of
# safe/portal/../opencode.db-journal is protected/opencode.db-journal.
# Lexical abspath('..') collapse would wrongly see safe/opencode.db-journal.
SDCASE="$WORK/symdotdot"
mkdir -p "$SDCASE/protected/child" "$SDCASE/safe"
SD_LIVE="$SDCASE/protected/opencode.db"
printf 'sentinel' >"$SD_LIVE"
ln -s "$SDCASE/protected/child" "$SDCASE/safe/portal"
printf '#!%s\necho EXEC_REACHED >>"%s"\nexit 0\n' "$(command -v bash)" "$SDCASE/fake-ls.log" >"$SDCASE/fake-ls"
chmod +x "$SDCASE/fake-ls"
sd_run() {
  out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
    OPENCODE_LITESTREAM_BIN="$SDCASE/fake-ls" \
    OPENCODE_LITESTREAM_CONFIG="$SDCASE/dummy.yml" \
    OPENCODE_LITESTREAM_PYTHON="$PYTHON3" \
    OPENCODE_DB_PATH="$SD_LIVE" \
    "$CLI" "$@" 2>&1)"
  rc=$?
}
sd_run restore -o "$SDCASE/safe/fresh.db" "$SD_LIVE"
[ "$rc" -eq 0 ] && grep -q EXEC_REACHED "$SDCASE/fake-ls.log" 2>/dev/null && ok "symlink+dotdot positive control: normal fresh output reaches litestream" || fail "symlink+dotdot positive control rc=$rc: $out"
: >"$SDCASE/fake-ls.log"
sd_resolved="$("$PYTHON3" -I -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).resolve())' "$SDCASE/safe/portal/../opencode.db-journal")"
sd_expected="$("$PYTHON3" -I -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).resolve())' "$SDCASE/protected/opencode.db-journal")"
[ "$sd_resolved" = "$sd_expected" ] || fail "symlink+dotdot fixture premise broken: $sd_resolved != $sd_expected"
sd_run restore -o "$SDCASE/safe/portal/../opencode.db-journal" "$SD_LIVE"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'live database' && [ ! -s "$SDCASE/fake-ls.log" ] \
  && [ "$(cat "$SD_LIVE")" = "sentinel" ] && [ ! -e "$SDCASE/protected/opencode.db-journal" ] \
  && ok "symlink+dotdot alias safe/portal/../opencode.db-journal (OS-resolves to protected group) refused before exec" \
  || fail "symlink+dotdot alias rc=$rc: $out"

printf 'existing' >"$WCASE/out/taken.db"
run_cli restore -o "$WCASE/out/taken.db" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'existing output' && ok "wrapper: restore onto existing output file refused" || fail "existing target rc=$rc: $out"

printf 'sidecar' >"$WCASE/out/withwal.db-wal"
run_cli restore -o "$WCASE/out/withwal.db" "$LIVE_DB"
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'existing output or sidecar' && ok "wrapper: restore where -wal sidecar exists refused" || fail "existing wal rc=$rc: $out"

for flag in -force --force -if-db-not-exists --if-db-not-exists -if-replica-exists --if-replica-exists; do
  run_cli restore "$flag" -o "$WCASE/out/fresh.db" "$LIVE_DB"
  [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'forbidden flag' && ok "wrapper: forbidden flag $flag refused" || fail "flag $flag rc=$rc: $out"
done

# --- 3. Startup free-space preflight tests (L4: both volumes + L9 check) -----
PCASE="$WORK/preflight"
mkdir -p "$PCASE/mount"
PDB="$PCASE/opencode.db"
"$SQLITE3" "$PDB" "PRAGMA journal_mode=WAL; CREATE TABLE session_v2(id TEXT PRIMARY KEY); INSERT INTO session_v2 VALUES('s1');" >/dev/null
dd if=/dev/zero bs=10000 count=1 >>"$PDB-wal" 2>/dev/null

run_preflight() {
  out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
    OPENCODE_LITESTREAM_PYTHON="$PYTHON3" \
    OPENCODE_DB_PATH="$PDB" \
    OPENCODE_LITESTREAM_REPLICA_DIR="$PCASE/mount/litestream" \
    OPENCODE_LITESTREAM_MOUNT_ROOT="$PCASE/mount" \
    OPENCODE_LITESTREAM_RESERVE_BYTES=1000000 \
    "$@" "$PREFLIGHT" 2>&1)"
  rc=$?
}

run_preflight OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE=1000500
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'required=' && printf '%s' "$out" | grep -q 'free=' \
  && [ ! -e "$PCASE/mount/litestream" ] \
  && ok "L4: preflight refuses initial startup when free < 4x source + reserve (no replica dir created)" \
  || fail "preflight refuse rc=$rc: $out"

run_preflight OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE=50000000
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'mult=4x' && printf '%s' "$out" | grep -q 'l9_snapshot_present=not_inspected' \
  && ok "L4: preflight passes with 4x initial budget when space is sufficient (L9 not inspected)" \
  || fail "preflight pass rc=$rc: $out"

# Source size and capacity bands (B1): below 2x refuse, >= 4x pass, between
# 2x and 4x is the only band where L9 may be inspected.
P_SRC="$("$PYTHON3" -I -c 'import os,sys; print(os.path.getsize(sys.argv[1]) + (os.path.getsize(sys.argv[1]+"-wal") if os.path.exists(sys.argv[1]+"-wal") else 0))' "$PDB")"
P_RES=1000000
P_INTER=$((3 * P_SRC + P_RES))

# Stray L0 file MUST NOT downgrade 4x -> 2x (intermediate band: refuses at 4x).
mkdir -p "$PCASE/mount/litestream/ltx/0"
printf 'LTX1stray' >"$PCASE/mount/litestream/ltx/0/0000000000000001-0000000000000001.ltx"
run_preflight OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE="$P_INTER"
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'mult=4x' && printf '%s' "$out" | grep -q 'l9_snapshot_present=no' \
  && ok "L4: stray ltx/0 file does NOT downgrade budget from 4x to 2x" \
  || fail "stray L0 downgrade rc=$rc: $out"

# Corrupt/short L9 file MUST NOT downgrade 4x -> 2x.
mkdir -p "$PCASE/mount/litestream/ltx/9"
printf 'BAD!' >"$PCASE/mount/litestream/ltx/9/0000000000000001-0000000000000001.ltx"
run_preflight OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE="$P_INTER"
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'mult=4x' && printf '%s' "$out" | grep -q 'l9_snapshot_present=no' \
  && ok "L4: invalid/short ltx/9 file does NOT downgrade budget from 4x to 2x" \
  || fail "bad L9 downgrade rc=$rc: $out"

# Valid LTX1 L9 snapshot (>= 116 bytes) downgrades to 2x in the intermediate band.
"$PYTHON3" -I -c 'import sys; open(sys.argv[1],"wb").write(b"LTX1" + b"\x00"*128)' "$PCASE/mount/litestream/ltx/9/0000000000000001-0000000000000001.ltx"
run_preflight OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE="$P_INTER"
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'mult=2x' && printf '%s' "$out" | grep -q 'l9_snapshot_present=yes' \
  && ok "L4: completed LTX1 ltx/9 snapshot switches budget to 2x" \
  || fail "valid L9 existing rc=$rc: $out"

# Separate filesystem: replica has plenty, DB/meta volume lacks 1x + reserve -> REFUSED.
run_preflight OPENCODE_LITESTREAM_FORCE_SEPARATE_FS=1 OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE=50000000 OPENCODE_LITESTREAM_DB_AVAIL_BYTES_OVERRIDE=1000500
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'DB/local-meta volume' \
  && ok "L4: separate-FS preflight refuses when DB/local-meta volume lacks source + reserve" \
  || fail "separate-FS db-low rc=$rc: $out"

# Separate filesystem: both volumes sufficient -> PASSES.
run_preflight OPENCODE_LITESTREAM_FORCE_SEPARATE_FS=1 OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE=50000000 OPENCODE_LITESTREAM_DB_AVAIL_BYTES_OVERRIDE=50000000
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'same_fs=no' \
  && ok "L4: separate-FS preflight passes when both replica and DB/meta volumes satisfy budgets" \
  || fail "separate-FS ok rc=$rc: $out"

# Inverted multipliers (EXISTING > INITIAL) must refuse, not pass at the
# smaller budget (#2740): free space here satisfies 2x initial + reserve,
# which the old band logic passed without ever applying the 4x existing
# budget the configuration demands.
run_preflight OPENCODE_LITESTREAM_INITIAL_MULT=2 OPENCODE_LITESTREAM_EXISTING_MULT=4 \
  OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE=$((2 * P_SRC + P_RES))
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'must not exceed' \
  && ok "L4: preflight refuses inverted EXISTING_MULT > INITIAL_MULT" \
  || fail "inverted multipliers rc=$rc: $out"

# Symlinked DB path (#2829): the WAL lives beside the resolved target,
# so sizing "<link>-wal" undercounted the source by the whole WAL and
# the intermediate-band budget below passed. With the WAL counted the
# same free space refuses at the 4x initial budget (empty replica).
ln -s "$PDB" "$PCASE/link.db"
run_preflight OPENCODE_DB_PATH="$PCASE/link.db" \
  OPENCODE_LITESTREAM_REPLICA_DIR="$PCASE/mount-empty/litestream" \
  OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE="$P_INTER"
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'mult=4x' \
  && ok "L4: symlinked DB path counts the target WAL in the source size" \
  || fail "symlinked DB wal undercount rc=$rc: $out"

# Replica path that exists as a regular file (#2829) refuses by name
# instead of passing on its parent filesystem's capacity.
printf 'not a directory\n' >"$PCASE/replica-file"
run_preflight OPENCODE_LITESTREAM_REPLICA_DIR="$PCASE/replica-file" \
  OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE=50000000
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'not a directory' \
  && ok "L4: replica path that is a regular file refuses" \
  || fail "replica-file rc=$rc: $out"

# --- 3b. B1: never open L9 content outside the 2x..4x band; skip dataless ----
# A Python audit hook (via the documented OPENCODE_LITESTREAM_PYTHON seam)
# records every real `open` event; we assert on actual opens of ltx/9 files,
# not on the preflight's own output. Fixture L9 is a resident regular file
# with a literal "LTX1" header. Dataless state is simulated only through the
# OPENCODE_LITESTREAM_TEST_DATALESS_NAMES st_flags seam (real SF_DATALESS
# cannot be set on a fixture file; no OneDrive files are ever touched).
B1="$WORK/b1"
mkdir -p "$B1/mount/litestream/ltx/9"
B1_L9="$B1/mount/litestream/ltx/9/0000000000000001-0000000000000001.ltx"
"$PYTHON3" -I -c 'import sys; open(sys.argv[1],"wb").write(b"LTX1" + b"\x00"*128)' "$B1_L9"
cat >"$B1/pyaudit" <<AUDIT
#!$(command -v bash)
exec "$PYTHON3" -I -c '
import os, sys
fd = os.open(os.environ["B1_AUDIT_LOG"], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
def hook(event, args):
    if event == "open" and args and isinstance(args[0], (str, bytes)):
        os.write(fd, ("OPEN " + os.fsdecode(args[0]) + "\n").encode())
sys.addaudithook(hook)
code = sys.stdin.read()
exec(compile(code, "<preflight>", "exec"), {"__name__": "__main__"})
'
AUDIT
chmod +x "$B1/pyaudit"
# Premises: literal LTX1 header, size >= 116, resident (no real SF_DATALESS
# flag), SF_DATALESS constant matches the reviewed 0x40000000 when exposed.
if "$PYTHON3" -I - "$B1_L9" <<'PY'
import os, stat, sys
p = sys.argv[1]
with open(p, "rb") as fh:
    assert fh.read(4) == b"LTX1"
st = os.stat(p)
assert st.st_size >= 116, st.st_size
flag = getattr(stat, "SF_DATALESS", 0x40000000)
assert flag == 0x40000000, hex(flag)
assert not (getattr(st, "st_flags", 0) & flag), "fixture unexpectedly dataless"
PY
then ok "B1 premises: fixture L9 has literal LTX1 header, >=116 bytes, resident; SF_DATALESS=0x40000000"; else fail "B1 fixture premises"; fi

b1_run() { # label; env assignments...
  local label="$1"
  shift
  : >"$B1/audit-$label.log"
  out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
    B1_AUDIT_LOG="$B1/audit-$label.log" \
    OPENCODE_LITESTREAM_PYTHON="$B1/pyaudit" \
    OPENCODE_DB_PATH="$PDB" \
    OPENCODE_LITESTREAM_REPLICA_DIR="$B1/mount/litestream" \
    OPENCODE_LITESTREAM_MOUNT_ROOT="$B1/mount" \
    OPENCODE_LITESTREAM_RESERVE_BYTES="$P_RES" \
    "$@" "$PREFLIGHT" 2>&1)"
  rc=$?
  l9_opens="$(grep -c '/ltx/9/' "$B1/audit-$label.log" 2>/dev/null || true)"
  any_opens="$(grep -c '^OPEN ' "$B1/audit-$label.log" 2>/dev/null || true)"
}

P_FOUR=$((4 * P_SRC + P_RES))

# Positive control: intermediate band + resident valid L9 -> L9 IS opened, 2x selected.
b1_run resident OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE="$P_INTER"
[ "$rc" -eq 0 ] && [ "$any_opens" -gt 0 ] && [ "$l9_opens" -ge 1 ] && printf '%s' "$out" | grep -q 'mult=2x' \
  && ok "B1 positive control: intermediate band + resident valid L9 is actually opened (audit hook saw $l9_opens open) and selects 2x" \
  || fail "B1 positive control rc=$rc l9_opens=$l9_opens any_opens=$any_opens: $out"

b1_run free0 OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE=0
[ "$rc" -ne 0 ] && [ "$any_opens" -gt 0 ] && [ "$l9_opens" -eq 0 ] \
  && ok "B1: free=0 (below 2x + reserve) refuses WITHOUT opening any L9 file" \
  || fail "B1 free0 rc=$rc l9_opens=$l9_opens any_opens=$any_opens: $out"

b1_run four OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE="$P_FOUR"
[ "$rc" -eq 0 ] && [ "$any_opens" -gt 0 ] && [ "$l9_opens" -eq 0 ] && printf '%s' "$out" | grep -q 'mult=4x' \
  && ok "B1: free >= 4x + reserve passes WITHOUT opening any L9 file" \
  || fail "B1 four rc=$rc l9_opens=$l9_opens any_opens=$any_opens: $out"

b1_run dataless OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE="$P_INTER" OPENCODE_LITESTREAM_TEST_DATALESS_NAMES="$(basename "$B1_L9")"
[ "$rc" -ne 0 ] && [ "$any_opens" -gt 0 ] && [ "$l9_opens" -eq 0 ] && printf '%s' "$out" | grep -q 'mult=4x' \
  && ok "B1: intermediate band + dataless L9 is never opened, treated as absent (4x) and refused" \
  || fail "B1 dataless rc=$rc l9_opens=$l9_opens any_opens=$any_opens: $out"

b1_run splitdb OPENCODE_LITESTREAM_FORCE_SEPARATE_FS=1 OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE="$P_INTER" OPENCODE_LITESTREAM_DB_AVAIL_BYTES_OVERRIDE=0
[ "$rc" -ne 0 ] && [ "$any_opens" -gt 0 ] && [ "$l9_opens" -eq 0 ] && printf '%s' "$out" | grep -q 'DB/local-meta volume' \
  && ok "B1: separate DB/meta volume below source + reserve refuses BEFORE any L9 read" \
  || fail "B1 splitdb rc=$rc l9_opens=$l9_opens any_opens=$any_opens: $out"

# --- 4. Real pinned Litestream 0.5.18 fixture round-trip drill ---------------
DCASE="$WORK/drill"
mkdir -p "$DCASE/src" "$DCASE/replica" "$DCASE/restore"
chmod 700 "$DCASE/src" "$DCASE/replica" "$DCASE/restore"
FIX_DB="$DCASE/src/opencode.db"
FIX_CFG="$DCASE/litestream.yml"

# Build fixture config from the REAL evaluated opencode-litestream.yml JSON when
# available (changing ONLY dbs[0].path and dbs[0].replica.path into $DCASE).
"$PYTHON3" -I - "$RENDERED_CFG_PATH" "$NIX_MOD" "$FIX_DB" "$DCASE/replica" "$FIX_CFG" <<'PY' || fail "could not prepare fixture litestream config"
import json, os, re, sys
eval_cfg, nix_mod, fix_db, fix_rep, out_cfg = sys.argv[1:6]
if eval_cfg and os.path.isfile(eval_cfg):
    cfg = json.load(open(eval_cfg, encoding="utf-8"))
    source_label = "evaluated-nix-json"
else:
    src = open(nix_mod, encoding="utf-8").read()
    l0 = re.search(r'l0-retention\s*=\s*"([^"]+)"', src)
    levels = re.findall(r'\{\s*interval\s*=\s*"([^"]+)"\s*;\s*\}', src)
    snap_int = re.search(r'snapshot\s*=\s*\{[^}]*interval\s*=\s*"([^"]+)"', src, re.S)
    snap_ret = re.search(r'snapshot\s*=\s*\{[^}]*retention\s*=\s*"([^"]+)"', src, re.S)
    assert l0 and levels and snap_int and snap_ret
    cfg = {
        "l0-retention": l0.group(1),
        "levels": [{"interval": iv} for iv in levels],
        "snapshot": {"interval": snap_int.group(1), "retention": snap_ret.group(1)},
        "dbs": [{"path": "", "replica": {"type": "file", "path": ""}}],
    }
    source_label = "direct-fallback"
cfg["dbs"][0]["path"] = fix_db
cfg["dbs"][0]["replica"]["path"] = fix_rep
with open(out_cfg, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
print(f"rendered-retention ({source_label}):", json.dumps({k: cfg[k] for k in ("l0-retention", "levels", "snapshot")}))
PY

"$PYTHON3" -I - "$FIX_DB" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("PRAGMA journal_mode=WAL")
c.execute("CREATE TABLE session_v2(id TEXT PRIMARY KEY, title TEXT)")
c.execute("CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, body TEXT)")
c.execute("CREATE TABLE session_part(id TEXT PRIMARY KEY, message_id TEXT, content TEXT)")
for i in range(1, 6):
    c.execute("INSERT INTO session_v2 VALUES(?, ?)", (f"ses_b1_{i}", f"batch1-title-{i}"))
for i in range(1, 13):
    c.execute("INSERT INTO session_message VALUES(?, ?, ?)", (f"msg_b1_{i}", f"ses_b1_{(i-1)%5+1}", f"body-{i}-" + "x"*64))
for i in range(1, 21):
    c.execute("INSERT INTO session_part VALUES(?, ?, ?)", (f"prt_b1_{i}", f"msg_b1_{(i-1)%12+1}", f"part-{i}-" + "y"*64))
c.commit()
c.close()
PY

# Start real pinned Litestream 0.5.18 under umask 077 (matching litestreamStart).
(
  umask 077
  exec env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
    "$LITESTREAM_BIN" replicate -config "$FIX_CFG"
) >"$DCASE/litestream.log" 2>&1 &
LS_PID=$!

synced=0
for _ in $(seq 1 100); do
  if ! kill -0 "$LS_PID" 2>/dev/null; then
    fail "fixture litestream exited early: $(cat "$DCASE/litestream.log")"
    break
  fi
  if [ -n "$(find "$DCASE/replica" -type f -name '*.ltx' -print -quit 2>/dev/null)" ]; then
    synced=1
    break
  fi
  sleep 0.1
done
[ "$synced" -eq 1 ] && ok "pinned Litestream 0.5.18 wrote initial LTX files to fixture replica" || fail "initial LTX did not appear: $(cat "$DCASE/litestream.log")"

# Append batch 2 while Litestream is running: +3 sessions -> 8, +6 msgs -> 18, +10 parts -> 30.
"$PYTHON3" -I - "$FIX_DB" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
for i in range(6, 9):
    c.execute("INSERT INTO session_v2 VALUES(?, ?)", (f"ses_b2_{i}", f"batch2-title-{i}"))
for i in range(13, 19):
    c.execute("INSERT INTO session_message VALUES(?, ?, ?)", (f"msg_b2_{i}", f"ses_b2_{(i-13)%3+6}", f"body-{i}-" + "z"*64))
for i in range(21, 31):
    c.execute("INSERT INTO session_part VALUES(?, ?, ?)", (f"prt_b2_{i}", f"msg_b2_{(i-21)%6+13}", f"part-{i}-" + "w"*64))
c.commit()
c.close()
PY

b2_synced=0
for _ in $(seq 1 100); do
  ltx_count="$(find "$DCASE/replica" -type f -name '*.ltx' 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$ltx_count" -ge 2 ]; then
    b2_synced=1
    break
  fi
  sleep 0.1
done
[ "$b2_synced" -eq 1 ] && ok "batch 2 WAL commit replicated to fixture replica ($ltx_count LTX files)" || fail "batch 2 LTX not observed ($ltx_count files): $(cat "$DCASE/litestream.log")"

# Verify L4 privacy modes under umask 077 and measure actual layers/sizes.
meta_mode="$(mode_octal "$DCASE/src/.opencode.db-litestream")"
first_ltx="$(find "$DCASE/replica" -type f -name '*.ltx' | head -n 1)"
ltx_mode="$(mode_octal "$first_ltx")"
[ "$meta_mode" = "700" ] && [ "$ltx_mode" = "600" ] \
  && ok "L4: umask 077 keeps .opencode.db-litestream (0700) and replica .ltx (0600) private" \
  || fail "L4: privacy modes wrong: meta=$meta_mode ltx=$ltx_mode"

"$PYTHON3" -I - "$FIX_DB" "$DCASE/replica" <<'PY'
import sys
from pathlib import Path

db = Path(sys.argv[1])
rep = Path(sys.argv[2])
meta_dot = db.parent / (f".{db.name}-litestream")
meta_plain = Path(str(db) + "-litestream")

def summarize(label, root):
    if not root.exists():
        print(f"MEASURE {label}: absent")
        return
    layers = {}
    total_files = 0
    total_bytes = 0
    for p in sorted(root.rglob("*")):
        if p.is_file():
            rel = p.relative_to(root).as_posix()
            layer = str(Path(rel).parent)
            sz = p.stat().st_size
            total_files += 1
            total_bytes += sz
            layers.setdefault(layer, [0, 0])
            layers[layer][0] += 1
            layers[layer][1] += sz
    print(f"MEASURE {label} ({root.name}): files={total_files} total_bytes={total_bytes} layers={layers}")

db_sz = db.stat().st_size if db.exists() else 0
wal = Path(str(db) + "-wal")
wal_sz = wal.stat().st_size if wal.exists() else 0
print(f"MEASURE source: db_bytes={db_sz} wal_bytes={wal_sz} sum_bytes={db_sz + wal_sz}")
summarize("local_meta", meta_dot if meta_dot.exists() else meta_plain)
summarize("replica", rep)
PY

kill -TERM "$LS_PID" 2>/dev/null || true
for _ in $(seq 1 30); do
  kill -0 "$LS_PID" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$LS_PID" 2>/dev/null; then
  kill -KILL "$LS_PID" 2>/dev/null || true
fi
wait "$LS_PID" 2>/dev/null || true
LS_PID=""
ok "fixture Litestream replicate child terminated and reaped cleanly"

out="$(env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
  OPENCODE_LITESTREAM_BIN="$LITESTREAM_BIN" \
  OPENCODE_LITESTREAM_CONFIG="$FIX_CFG" \
  OPENCODE_LITESTREAM_PYTHON="$PYTHON3" \
  OPENCODE_DB_PATH="$FIX_DB" \
  "$CLI" ltx -level all "$FIX_DB" 2>&1)"
rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'min_txid' && ok "wrapper: ltx -level all lists replicated LTX entries" || fail "wrapper ltx rc=$rc: $out"

# Restore through safe wrapper under normal umask 0022 to prove wrapper enforces 0600!
RESTORED="$DCASE/restore/restored.db"
out="$(umask 022 && env -u OPENCODE_DB -u OPENCODE_DATA_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT \
  OPENCODE_LITESTREAM_BIN="$LITESTREAM_BIN" \
  OPENCODE_LITESTREAM_CONFIG="$FIX_CFG" \
  OPENCODE_LITESTREAM_PYTHON="$PYTHON3" \
  OPENCODE_DB_PATH="$FIX_DB" \
  "$CLI" restore -o "$RESTORED" "$FIX_DB" 2>&1)"
rc=$?
[ "$rc" -eq 0 ] && [ -f "$RESTORED" ] && ok "safe wrapper restored fixture DB from pinned Litestream 0.5.18 replica" || fail "restore rc=$rc: $out"
restored_mode="$(mode_octal "$RESTORED")"
[ "$restored_mode" = "600" ] && ok "L2: safe wrapper created restored DB with mode 0600 even under caller umask 0022" || fail "L2: restored DB mode=$restored_mode (want 600)"

if "$PYTHON3" -I - "$RESTORED" <<'PY'
import sqlite3, sys, urllib.parse
p = sys.argv[1]
conn = sqlite3.connect("file:" + urllib.parse.quote(p, safe="/") + "?mode=ro&immutable=1", uri=True)
qc = conn.execute("PRAGMA quick_check").fetchall()
s = conn.execute("SELECT count(*) FROM session_v2").fetchone()[0]
m = conn.execute("SELECT count(*) FROM session_message").fetchone()[0]
pt = conn.execute("SELECT count(*) FROM session_part").fetchone()[0]
b1 = conn.execute("SELECT title FROM session_v2 WHERE id='ses_b1_1'").fetchone()
b2 = conn.execute("SELECT title FROM session_v2 WHERE id='ses_b2_8'").fetchone()
conn.close()
print(f"RESTORE_VERIFY quick_check={qc} session_v2={s} session_message={m} session_part={pt}")
assert qc == [("ok",)], f"quick_check={qc}"
assert (s, m, pt) == (8, 18, 30), f"expected (8,18,30), got {(s, m, pt)}"
assert b1 == ("batch1-title-1",) and b2 == ("batch2-title-8",), f"rows={b1} {b2}"
PY
then
  ok "independent read-only reopen verified quick_check=ok and literal counts (session_v2=8, session_message=18, session_part=30)"
else
  fail "restored fixture DB failed independent read-only count/content verification"
fi

HARNESS_FAILURES="$failures"
[ "$failures" -eq 0 ] && echo "ALL PASS"
harness_summary
