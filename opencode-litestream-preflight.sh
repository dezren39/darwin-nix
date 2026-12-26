#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# opencode-litestream-preflight.sh -- conservative free-space preflight before
# starting `litestream replicate`.
#
# Why a multi-copy budget is required (upstream Litestream 0.5.18, commit
# 057d39564c75ebd67ba042410a7ffa05ad4c242d):
#   1. db.go:2125,2223-2231,2287-2302 writes the initial full snapshot to the
#      local meta L0 directory (.<db>-litestream/ltx/0/...) on the DB's volume.
#   2. replica.go:256 -> file/replica_client.go:184-225 copies that L0 file to
#      the local file replica via temp file + rename (another copy + temp file
#      on the same APFS volume when targeting local OneDrive FileProvider).
#   3. db.go:3060-3067 writes a full L9 snapshot; configured L1 (30s), L2 (5m)
#      and L3 (1h) compaction levels can temporarily retain the initial range.
#   4. LTX uses per-page LZ4 (github.com/superfly/ltx v0.5.2 encoder.go:229-268),
#      not tar.zst stream compression; never assume tar.zst ratios apply.
#
# Volume checks (via stdlib Python os.statvfs + os.stat st_dev), measured
# FIRST, before any replica L9 content is opened (B1: never materialize
# online-only OneDrive Files On-Demand files):
#   - Checks BOTH the replica filesystem and the source DB filesystem (where
#     .<db>-litestream/ltx/0/ is written).
#   - Separate filesystems: DB volume < (db + wal) + RESERVE_BYTES refuses
#     before any L9 read.
#   - Replica free < EXISTING_MULT (2x) * (db + wal) + RESERVE_BYTES refuses
#     without opening L9; free >= INITIAL_MULT (4x) * (db + wal) +
#     RESERVE_BYTES passes without opening L9.
#   - Only in the band between those two limits are L9 files inspected, and
#     even then entries with SF_DATALESS (0x40000000) in st_flags (not locally
#     resident) are skipped via lstat and treated as absent (conservative 4x).
#     A resident completed L9 snapshot (`ltx/9/*.ltx`, regular non-symlink,
#     literal "LTX1" header, >= 116 bytes) selects the 2x budget; a stray or
#     partial L0 file never does.
#
# Environment seams (for isolated fixture tests):
#   OPENCODE_DB_PATH                         source database path
#   OPENCODE_LITESTREAM_REPLICA_DIR          local replica directory to check
#   OPENCODE_LITESTREAM_MOUNT_ROOT           parent mount root that must exist (optional)
#   OPENCODE_LITESTREAM_PYTHON               python3 binary (default: python3 on PATH)
#   OPENCODE_LITESTREAM_RESERVE_BYTES        operating reserve in bytes (default 20 GiB)
#   OPENCODE_LITESTREAM_INITIAL_MULT         multiplier when no L9 snapshot exists (default 4)
#   OPENCODE_LITESTREAM_EXISTING_MULT        multiplier when valid L9 snapshot exists (default 2)
#   OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE     test seam for replica/shared free bytes
#   OPENCODE_LITESTREAM_DB_AVAIL_BYTES_OVERRIDE  test seam for DB-volume free bytes
#   OPENCODE_LITESTREAM_FORCE_SEPARATE_FS        set to 1 in tests to exercise split-volume path
#   OPENCODE_LITESTREAM_TEST_DATALESS_NAMES      test-only: L9 basenames treated as SF_DATALESS
set -euo pipefail

python_bin="${OPENCODE_LITESTREAM_PYTHON:-python3}"

exec "$python_bin" -I - <<'PY'
import os
import re
import stat
import sys
from pathlib import Path

PROG = "opencode-litestream-preflight"
LTX_MAGIC = b"LTX1"
MIN_LTX_BYTES = 116  # 100-byte LTX v1 header + 16-byte trailer


def die(msg: str) -> None:
    print(f"{PROG}: {msg}", file=sys.stderr)
    sys.exit(1)


def parse_uint(name: str, raw: str, *, positive: bool = False) -> int:
    if not re.fullmatch(r"[0-9]+", raw):
        die(f"invalid {name}: {raw}")
    val = int(raw)
    if positive and val < 1:
        die(f"{name} must be positive: {raw}")
    return val


def nearest_existing(path: str) -> str:
    cur = os.path.abspath(path)
    while not os.path.exists(cur):
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return cur


def fs_info(path: str) -> tuple[int, int]:
    existing = nearest_existing(path)
    st_fs = os.statvfs(existing)
    st_dev = os.stat(existing).st_dev
    return st_dev, st_fs.f_bavail * st_fs.f_frsize


# macOS SF_DATALESS (0x40000000): file content is not resident locally (e.g. a
# OneDrive Files On-Demand online-only file). Reading it would materialize it.
SF_DATALESS = getattr(stat, "SF_DATALESS", 0x40000000)
# Test seam ONLY: comma-separated basenames treated as if st_flags had
# SF_DATALESS set (real dataless files cannot be created in fixtures).
TEST_DATALESS_NAMES = {
    n for n in os.environ.get("OPENCODE_LITESTREAM_TEST_DATALESS_NAMES", "").split(",") if n
}


def has_completed_l9_snapshot(replica_dir: str) -> bool:
    """Only called in the 2x..4x capacity band. Uses lstat (never materializes)
    to skip symlinks, non-regular, short, and dataless entries; only opens
    locally resident candidates to check the literal LTX1 header."""
    l9_dir = Path(replica_dir) / "ltx" / "9"
    if l9_dir.is_symlink() or not l9_dir.is_dir():
        return False
    try:
        entries = list(l9_dir.iterdir())
    except OSError:
        return False
    for entry in entries:
        if entry.suffix != ".ltx":
            continue
        try:
            st = os.lstat(entry)
        except OSError:
            continue
        if not stat.S_ISREG(st.st_mode):
            continue
        flags = getattr(st, "st_flags", 0)
        if entry.name in TEST_DATALESS_NAMES:
            flags |= SF_DATALESS
        if flags & SF_DATALESS:
            continue  # not resident: treat as absent (conservative 4x)
        if st.st_size < MIN_LTX_BYTES:
            continue
        try:
            with entry.open("rb") as fh:
                if fh.read(4) == LTX_MAGIC:
                    return True
        except OSError:
            continue
    return False


def fmt_gib(num_bytes: int) -> str:
    return f"{num_bytes / (1024 ** 3):.2f} GiB"


db = os.environ.get(
    "OPENCODE_DB_PATH",
    os.path.join(os.environ.get("HOME", ""), ".local/share/opencode/opencode.db"),
)
replica_dir = os.environ.get("OPENCODE_LITESTREAM_REPLICA_DIR", "")
mount_root = os.environ.get("OPENCODE_LITESTREAM_MOUNT_ROOT", "")
reserve_bytes = parse_uint(
    "OPENCODE_LITESTREAM_RESERVE_BYTES",
    os.environ.get("OPENCODE_LITESTREAM_RESERVE_BYTES", str(20 * 1024 * 1024 * 1024)),
)
initial_mult = parse_uint(
    "OPENCODE_LITESTREAM_INITIAL_MULT",
    os.environ.get("OPENCODE_LITESTREAM_INITIAL_MULT", "4"),
    positive=True,
)
existing_mult = parse_uint(
    "OPENCODE_LITESTREAM_EXISTING_MULT",
    os.environ.get("OPENCODE_LITESTREAM_EXISTING_MULT", "2"),
    positive=True,
)
if existing_mult > initial_mult:
    # The capacity bands below assume existing <= initial (#2740): with
    # the multipliers inverted, free space at the smaller initial budget
    # passes immediately even though the configured existing-L9 budget
    # demands more -- an under-funded start green-lit by its own config.
    die(
        f"OPENCODE_LITESTREAM_EXISTING_MULT ({existing_mult}) must not exceed "
        f"OPENCODE_LITESTREAM_INITIAL_MULT ({initial_mult})"
    )
avail_override_raw = os.environ.get("OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE", "")
db_avail_override_raw = os.environ.get("OPENCODE_LITESTREAM_DB_AVAIL_BYTES_OVERRIDE", "")
force_separate_fs = os.environ.get("OPENCODE_LITESTREAM_FORCE_SEPARATE_FS", "") == "1"

if not replica_dir:
    die("OPENCODE_LITESTREAM_REPLICA_DIR must be set")
if os.path.lexists(replica_dir) and not os.path.isdir(replica_dir):
    # An existing regular file / broken symlink at the replica path
    # (#2829) used to pass via its parent filesystem's capacity and
    # replicate then failed against a non-directory. A symlink to a
    # directory is fine (isdir follows it); anything else that
    # exists there is named now, before any capacity arithmetic.
    die(f"replica path exists and is not a directory: {replica_dir}")
if mount_root and not os.path.isdir(mount_root):
    die(f"mount root {mount_root} does not exist")
if not os.path.isfile(db):
    die(f"source database missing: {db}")

db_st = os.stat(db)
if not stat.S_ISREG(db_st.st_mode) or db_st.st_size <= 0:
    die(f"source database missing or empty: {db}")
db_bytes = db_st.st_size

# The WAL lives beside the resolved database file (#2829): with a
# symlinked OPENCODE_DB_PATH, "<link>-wal" names nothing and the
# source size undercounted by the whole WAL, green-lighting a
# volume the budgets were meant to refuse.
wal_path = os.path.realpath(db) + "-wal"
if os.path.lexists(wal_path) and not os.path.isfile(wal_path):
    die(f"source WAL exists and is not a regular file: {wal_path}")
wal_bytes = os.path.getsize(wal_path) if os.path.isfile(wal_path) else 0
source_bytes = db_bytes + wal_bytes

# B1: measure BOTH filesystems FIRST; decide refusal / pass by capacity alone
# before touching any L9 content (never materialize online-only replica files).
rep_dev, rep_avail = fs_info(replica_dir)
db_dev, db_avail = fs_info(os.path.dirname(os.path.abspath(db)))

if avail_override_raw != "":
    rep_avail = parse_uint("OPENCODE_LITESTREAM_AVAIL_BYTES_OVERRIDE", avail_override_raw)
    if db_avail_override_raw == "" and not force_separate_fs and db_dev == rep_dev:
        db_avail = rep_avail
if db_avail_override_raw != "":
    db_avail = parse_uint("OPENCODE_LITESTREAM_DB_AVAIL_BYTES_OVERRIDE", db_avail_override_raw)

same_fs = (db_dev == rep_dev) and not force_separate_fs
replica_avail = min(rep_avail, db_avail) if same_fs else rep_avail
existing_required = source_bytes * existing_mult + reserve_bytes
initial_required = source_bytes * initial_mult + reserve_bytes
db_required = source_bytes + reserve_bytes


def refuse(scope: str, free: int, required: int, mult_label: str, l9_state: str) -> None:
    print(f"{PROG}: refusing to start Litestream: insufficient free space ({scope})", file=sys.stderr)
    print(f"{PROG}:   free={free} bytes ({fmt_gib(free)})", file=sys.stderr)
    print(f"{PROG}:   required={required} bytes ({fmt_gib(required)})", file=sys.stderr)
    print(
        f"{PROG}:   formula={mult_label} source ({source_bytes} = db {db_bytes} + wal {wal_bytes}) "
        f"+ reserve {reserve_bytes} ({fmt_gib(reserve_bytes)}), mult={mult_label}, "
        f"same_fs={'yes' if same_fs else 'no'}, l9_snapshot_present={l9_state}",
        file=sys.stderr,
    )
    sys.exit(1)


# Separate DB/local-meta volume must hold source + reserve; refuse before any L9 read.
if not same_fs and db_avail < db_required:
    print(f"{PROG}: DB/local-meta volume check failed (db_free={db_avail}, db_required={db_required})", file=sys.stderr)
    refuse("DB/local-meta volume", db_avail, db_required, "1x", "not_inspected")

# Below even the smallest (existing L9) budget: refuse without touching L9.
if replica_avail < existing_required:
    refuse("shared volume" if same_fs else "replica volume", replica_avail, existing_required, f"{existing_mult}x", "not_inspected")

# At or above the conservative initial budget: pass without touching L9.
if replica_avail >= initial_required:
    l9_state = "not_inspected"
    mult = initial_mult
    replica_required = initial_required
else:
    # Intermediate band only: inspect locally resident L9 files (skip dataless).
    l9_present = has_completed_l9_snapshot(replica_dir)
    l9_state = "yes" if l9_present else "no"
    mult = existing_mult if l9_present else initial_mult
    replica_required = source_bytes * mult + reserve_bytes
    if replica_avail < replica_required:
        refuse("shared volume" if same_fs else "replica volume", replica_avail, replica_required, f"{mult}x", l9_state)

if same_fs:
    print(
        f"{PROG}: ok (same_fs=yes, free={fmt_gib(replica_avail)}, required={fmt_gib(replica_required)}, "
        f"mult={mult}x, l9_snapshot_present={l9_state})"
    )
else:
    print(
        f"{PROG}: ok (same_fs=no, replica_free={fmt_gib(rep_avail)}, replica_required={fmt_gib(replica_required)}, "
        f"db_free={fmt_gib(db_avail)}, db_required={fmt_gib(db_required)}, "
        f"mult={mult}x, l9_snapshot_present={l9_state})"
    )
PY
