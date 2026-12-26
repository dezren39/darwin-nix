#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# opencode-db-snapshot.py -- read-only SQLite online backup, proof-based
# retention, and shared helper subcommands (validate-proof, statvfs, with-lock)
# for OpenCode database protection.
#
# Why this exists alongside the legacy opencode-db-backup.sh:
# - Never opens the live source database read-write or with SQLITE_OPEN_CREATE.
#   A missing source fails immediately and stays absent.
# - Uses SQLite's online backup API inside a single read-only source
#   transaction (file:<uri-escaped>?mode=ro + PRAGMA query_only=ON + BEGIN),
#   so live writers are never blocked and the source file is never mutated.
# - Serializes capacity check + backup + prune with a kernel advisory lock
#   (fcntl.flock), preventing overlapping runs from racing past the 20 GiB
#   operating reserve.
# - Requires all native v2 tables (session_v2, session_message, session_part),
#   positive session_v2 count (unless explicit --allow-zero), PRAGMA quick_check
#   == ok, nonzero output matching proof.json output_db_bytes, and exact source
#   == output counts.
# - Handles SIGTERM cleanly so finally removes any .partial.* staging dir.
# - Writes durable proof.json (0600) inside a private UTC directory (0700),
#   publishes proof.json LAST as the atomic commit marker, and marks published
#   immediately after commit (before best-effort staging rmdir).

from __future__ import annotations

import datetime
import errno
import fcntl
import json
import os
import re
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

PROG = "opencode-db-snapshot"
DEFAULT_RESERVE_BYTES = 20 * 1024 * 1024 * 1024  # 20 GiB
DEFAULT_LOCK_TIMEOUT_S = 30
UTC_DIR_RE = re.compile(r"^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$")
REQUIRED_NATIVE_TABLES = ("session_v2", "session_message", "session_part")
OPTIONAL_TABLES = ("session", "migration")
TRACKED_TABLES = REQUIRED_NATIVE_TABLES + OPTIONAL_TABLES


def die(msg: str, code: int = 1) -> None:
    print(f"{PROG}: {msg}", file=sys.stderr)
    sys.exit(code)


def usage(stream: Any = sys.stdout) -> None:
    print(
        f"usage: {PROG} backup [--db PATH] [--backup-root DIR] [--reserve-bytes N] [--lock-timeout S] [--keep N] [--apply] [--allow-zero]\n"
        f"       {PROG} prune --dir DIR --keep N [--lock-timeout S] [--apply]\n"
        f"       {PROG} validate-proof DIR\n"
        f"       {PROG} statvfs PATH\n"
        f"       {PROG} with-lock --lockfile PATH [--timeout S] -- CMD [ARGS...]",
        file=stream,
    )


def _install_sigterm_handler() -> None:
    def _on_term(_signum: int, _frame: Any) -> None:
        raise SystemExit(143)

    signal.signal(signal.SIGTERM, _on_term)


def _is_plain_int(val: Any) -> bool:
    return isinstance(val, int) and not isinstance(val, bool)


def parse_nonneg_int(flag: str, raw: str) -> int:
    if not re.fullmatch(r"[0-9]+", raw):
        die(f"{flag} must be a non-negative integer: {raw}", 2)
    return int(raw)


def parse_pos_int(flag: str, raw: str) -> int:
    val = parse_nonneg_int(flag, raw)
    if val < 1:
        die(f"{flag} must be a positive integer: {raw}", 2)
    return val


def is_valid_utc_backup_name(name: str) -> bool:
    m = UTC_DIR_RE.match(name)
    if not m:
        return False
    y, mo, d, h, mi, s = (int(g) for g in m.groups())
    try:
        datetime.datetime(y, mo, d, h, mi, s, tzinfo=datetime.timezone.utc)
    except ValueError:
        return False
    return True


def file_uri(path: str, query: str) -> str:
    abs_path = os.path.abspath(path)
    return "file:" + urllib.parse.quote(abs_path, safe="/") + "?" + query


def nearest_existing_dir(path: str) -> str:
    cur = os.path.abspath(path)
    while not os.path.exists(cur):
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return cur


def available_bytes(path: str) -> int:
    st = os.statvfs(nearest_existing_dir(path))
    return st.f_bavail * st.f_frsize


@contextmanager
def advisory_file_lock(lockfile: str, timeout_s: int) -> Iterator[int]:
    """Kernel-enforced exclusive advisory lock via fcntl.flock; yields the FD.

    flock(2) locks belong to the open file description, so every process that
    inherits this FD (e.g. a with-lock worker via pass_fds) co-owns the lock.
    The lock is released only when the LAST descriptor referencing it closes
    (normal exit, crash, or SIGKILL of every holder). We deliberately never call
    LOCK_UN: an explicit unlock from the supervisor would drop the lock for a
    still-running protected descendant. Closing our own copy is sufficient.
    """
    parent = os.path.dirname(os.path.abspath(lockfile))
    if parent:
        os.makedirs(parent, mode=0o700, exist_ok=True)
        try:
            os.chmod(parent, 0o700)
        except OSError:
            pass
    fd = os.open(lockfile, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        deadline = time.monotonic() + timeout_s
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError as exc:
                if exc.errno not in (errno.EACCES, errno.EAGAIN):
                    raise
                if time.monotonic() >= deadline:
                    raise TimeoutError(
                        f"timed out after {timeout_s}s waiting for advisory lock {lockfile}"
                    )
                time.sleep(0.05)
        yield fd
    finally:
        os.close(fd)


def collect_counts(conn: sqlite3.Connection) -> dict[str, Any]:
    rows = conn.execute(
        "SELECT name FROM sqlite_master WHERE type='table' "
        "AND name IN ('session_v2','session_message','session_part','session','migration')"
    ).fetchall()
    present = {r[0] for r in rows}
    missing = [t for t in REQUIRED_NATIVE_TABLES if t not in present]
    if missing:
        raise RuntimeError(f"required native table(s) missing: {', '.join(missing)}")
    counts: dict[str, Any] = {}
    for table in TRACKED_TABLES:
        if table in present:
            counts[table] = conn.execute(f'SELECT count(*) FROM "{table}"').fetchone()[0]
    if "migration" in present:
        cols = {
            r[1] for r in conn.execute('PRAGMA table_info("migration")').fetchall()
        }
        if "id" in cols:
            counts["migration_max_id"] = conn.execute(
                'SELECT max(id) FROM "migration"'
            ).fetchone()[0]
    return counts


def is_valid_proven_backup_dir(entry: Path) -> bool:
    """Strict shared validator used by both opencode-db-snapshot and opencode-db-guard."""
    if entry.is_symlink() or not entry.is_dir():
        return False
    if not is_valid_utc_backup_name(entry.name):
        return False
    db_file = entry / "opencode.db"
    proof_file = entry / "proof.json"
    if db_file.is_symlink() or not db_file.is_file():
        return False
    if proof_file.is_symlink() or not proof_file.is_file():
        return False
    try:
        db_size = db_file.stat().st_size
    except OSError:
        return False
    if db_size <= 0:
        return False
    def _unique_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        # Duplicate keys are ambiguous proof, not last-value-wins: a
        # proof carrying "quick_check":"corrupt" before "quick_check":"ok"
        # must not validate on position (#2803).
        obj: dict[str, Any] = {}
        for key, value in pairs:
            if key in obj:
                raise ValueError(f"duplicate proof key: {key}")
            obj[key] = value
        return obj

    try:
        data = json.loads(
            proof_file.read_text(encoding="utf-8"), object_pairs_hook=_unique_object
        )
    except (OSError, ValueError, UnicodeDecodeError):
        return False
    if not isinstance(data, dict):
        return False
    if not _is_plain_int(data.get("schema_version")) or data["schema_version"] != 1:
        return False
    if data.get("quick_check") != "ok":
        return False
    out_bytes = data.get("output_db_bytes")
    if not _is_plain_int(out_bytes) or out_bytes <= 0 or db_size != out_bytes:
        return False
    src_counts = data.get("source_counts")
    out_counts = data.get("output_counts")
    if not isinstance(src_counts, dict) or not isinstance(out_counts, dict):
        return False
    if src_counts != out_counts:
        return False
    for tbl in REQUIRED_NATIVE_TABLES:
        val = out_counts.get(tbl)
        if not _is_plain_int(val) or val < 0:
            return False
    allow_zero = data.get("allow_zero", False)
    if not isinstance(allow_zero, bool):
        return False
    if out_counts["session_v2"] <= 0 and not allow_zero:
        return False
    return True


def _run_prune_unlocked(backup_dir: str, keep: int, apply_delete: bool) -> int:
    root = Path(backup_dir)
    if root.is_symlink() or not root.exists():
        if root.is_symlink():
            die(f"backup path is a symlink, refusing: {backup_dir}", 2)
        print(f"{PROG}: no backup dir at {backup_dir} -- nothing to prune")
        return 0
    if not root.is_dir():
        die(f"backup path is not a directory: {backup_dir}", 2)

    proven = sorted(
        (p for p in root.iterdir() if is_valid_proven_backup_dir(p)),
        key=lambda p: p.name,
    )
    total = len(proven)
    if total <= keep:
        print(f"{PROG}: {total} proven backup(s) in {backup_dir}, keep={keep} -- nothing to prune")
        return 0

    cutoff = total - keep
    deleted = 0
    failed = 0
    for victim in proven[:cutoff]:
        if apply_delete:
            try:
                shutil.rmtree(victim)
                deleted += 1
                print(f"deleted proven backup: {victim}")
            except OSError as exc:
                failed += 1
                print(f"{PROG}: failed to delete {victim}: {exc}", file=sys.stderr)
        else:
            deleted += 1
            print(f"would delete proven backup: {victim}")

    if apply_delete:
        print(f"{PROG}: deleted {deleted} of {total} proven backup(s) (kept newest {keep})")
        return 1 if failed > 0 else 0
    print(f"{PROG}: dry run -- {deleted} of {total} proven backup(s) would be deleted (kept newest {keep})")
    return 0


def cmd_backup(argv: list[str]) -> int:
    _install_sigterm_handler()
    db_path = os.environ.get(
        "OPENCODE_DB_PATH",
        os.path.join(os.environ.get("HOME", ""), ".local/share/opencode/opencode.db"),
    )
    backup_root: str | None = None
    reserve_env = os.environ.get("OPENCODE_DB_BACKUP_RESERVE_BYTES")
    reserve_bytes = (
        parse_nonneg_int("OPENCODE_DB_BACKUP_RESERVE_BYTES", reserve_env)
        if reserve_env is not None and reserve_env != ""
        else DEFAULT_RESERVE_BYTES
    )
    lock_timeout_s = DEFAULT_LOCK_TIMEOUT_S
    keep: int | None = None
    apply_prune = False
    allow_zero = False

    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("-h", "--help"):
            if len(argv) > 1:
                die(f"unexpected argument: {argv[i + 1] if i + 1 < len(argv) else arg}", 2)
            usage()
            return 0
        elif arg == "--db":
            if i + 1 >= len(argv):
                die("--db needs a value", 2)
            db_path = argv[i + 1]
            i += 2
        elif arg == "--backup-root":
            if i + 1 >= len(argv):
                die("--backup-root needs a value", 2)
            backup_root = argv[i + 1]
            i += 2
        elif arg == "--reserve-bytes":
            if i + 1 >= len(argv):
                die("--reserve-bytes needs a value", 2)
            reserve_bytes = parse_nonneg_int("--reserve-bytes", argv[i + 1])
            i += 2
        elif arg == "--lock-timeout":
            if i + 1 >= len(argv):
                die("--lock-timeout needs a value", 2)
            lock_timeout_s = parse_nonneg_int("--lock-timeout", argv[i + 1])
            i += 2
        elif arg == "--keep":
            if i + 1 >= len(argv):
                die("--keep needs a value", 2)
            keep = parse_pos_int("--keep", argv[i + 1])
            i += 2
        elif arg == "--apply":
            apply_prune = True
            i += 1
        elif arg == "--allow-zero":
            allow_zero = True
            i += 1
        else:
            die(f"unknown argument: {arg}", 2)

    if apply_prune and keep is None:
        die("--apply requires --keep N", 2)

    if not db_path:
        die("database path is empty", 2)
    abs_db = os.path.abspath(db_path)
    if backup_root is None:
        backup_root = os.path.join(os.path.dirname(abs_db), "backup")
    abs_root = os.path.abspath(backup_root)

    # Source preflight BEFORE creating any directory or opening SQLite:
    # a missing source stays absent.
    if not os.path.exists(abs_db):
        die(f"source database missing: {abs_db}")
    try:
        db_st = os.stat(abs_db)
    except OSError as exc:
        die(f"cannot stat source database {abs_db}: {exc}")
    if not stat.S_ISREG(db_st.st_mode):
        die(f"source database is not a regular file: {abs_db}")
    if db_st.st_size == 0:
        die(f"source database is empty (0 bytes): {abs_db}")

    wal_path = abs_db + "-wal"
    wal_bytes = 0
    if os.path.isfile(wal_path):
        try:
            wal_bytes = os.path.getsize(wal_path)
        except OSError:
            wal_bytes = 0

    # Quick pre-lock capacity check so refusing on a fresh path creates no backup dir.
    estimated_output_bytes = db_st.st_size + wal_bytes
    required_bytes = estimated_output_bytes + reserve_bytes
    avail_bytes = available_bytes(abs_root)
    if avail_bytes < required_bytes:
        die(
            f"insufficient free space for online backup: "
            f"free={avail_bytes} bytes ({avail_bytes / (1024**3):.2f} GiB), "
            f"required={required_bytes} bytes ({required_bytes / (1024**3):.2f} GiB) "
            f"[source_db={db_st.st_size}, source_wal={wal_bytes}, reserve={reserve_bytes}]"
        )

    os.umask(0o077)
    if not os.path.exists(abs_root):
        os.makedirs(abs_root, mode=0o700, exist_ok=True)
    elif os.path.islink(abs_root) or not os.path.isdir(abs_root):
        die(f"backup root is not a real directory: {abs_root}")

    lockfile = os.path.join(abs_root, ".snapshot.lock")
    try:
        with advisory_file_lock(lockfile, lock_timeout_s):
            # Re-check source & capacity under the lock so overlapping backups
            # cannot race past the operating reserve together.
            db_st = os.stat(abs_db)
            if db_st.st_size == 0:
                die(f"source database is empty (0 bytes): {abs_db}")
            wal_bytes = os.path.getsize(wal_path) if os.path.isfile(wal_path) else 0
            estimated_output_bytes = db_st.st_size + wal_bytes
            required_bytes = estimated_output_bytes + reserve_bytes
            avail_bytes = available_bytes(abs_root)
            if avail_bytes < required_bytes:
                die(
                    f"insufficient free space for online backup: "
                    f"free={avail_bytes} bytes ({avail_bytes / (1024**3):.2f} GiB), "
                    f"required={required_bytes} bytes ({required_bytes / (1024**3):.2f} GiB) "
                    f"[source_db={db_st.st_size}, source_wal={wal_bytes}, reserve={reserve_bytes}]"
                )

            staging = tempfile.mkdtemp(prefix=".partial.", dir=abs_root)
            os.chmod(staging, 0o700)
            dest: str | None = None
            published = False
            try:
                dst_path = os.path.join(staging, "opencode.db")
                captured_at_utc = datetime.datetime.now(datetime.timezone.utc).strftime(
                    "%Y-%m-%dT%H:%M:%SZ"
                )

                # Open source strictly read-only (mode=ro + query_only=ON). Hold a
                # single read transaction across source count queries AND
                # sqlite3_backup so the backup copies the exact snapshot whose
                # counts were measured without blocking live writers or mutating source.
                src_uri = file_uri(abs_db, "mode=ro")
                src = sqlite3.connect(src_uri, uri=True, isolation_level=None, timeout=30.0)
                try:
                    src.execute("PRAGMA query_only = ON")
                    src.execute("BEGIN")
                    try:
                        source_counts = collect_counts(src)
                        if source_counts["session_v2"] <= 0 and not allow_zero:
                            raise RuntimeError(
                                "source database has 0 native sessions in session_v2 "
                                "(refusing blank backup; pass --allow-zero only if intentional)"
                            )
                        # Test seam: deterministic rendezvous for concurrent-writer / SIGTERM tests
                        # while the read transaction is open.
                        pause_file = os.environ.get("OPENCODE_DB_SNAPSHOT_TEST_READY_FILE")
                        go_file = os.environ.get("OPENCODE_DB_SNAPSHOT_TEST_GO_FILE")
                        pause_s = float(os.environ.get("OPENCODE_DB_SNAPSHOT_TEST_PAUSE_S", "0") or "0")
                        if pause_file:
                            Path(pause_file).write_text("ready\n", encoding="utf-8")
                        if go_file:
                            go_deadline = time.monotonic() + 30.0
                            while not os.path.exists(go_file) and time.monotonic() < go_deadline:
                                time.sleep(0.02)
                        elif pause_s > 0:
                            time.sleep(pause_s)
                        dst = sqlite3.connect(dst_path)
                        try:
                            os.chmod(dst_path, 0o600)
                            src.backup(dst)
                        finally:
                            dst.close()
                    finally:
                        try:
                            src.execute("ROLLBACK")
                        except sqlite3.Error:
                            pass
                finally:
                    src.close()

                for suffix in ("-wal", "-shm", "-journal"):
                    sidecar = dst_path + suffix
                    if os.path.exists(sidecar):
                        os.unlink(sidecar)
                os.chmod(dst_path, 0o600)

                output_bytes = os.path.getsize(dst_path)
                if output_bytes <= 0:
                    raise RuntimeError("staged backup output is 0 bytes")

                # Independent read-only reopen & integrity/content proof.
                chk_uri = file_uri(dst_path, "mode=ro&immutable=1")
                chk = sqlite3.connect(chk_uri, uri=True, isolation_level=None)
                try:
                    qc_rows = chk.execute("PRAGMA quick_check").fetchall()
                    if qc_rows != [("ok",)]:
                        raise RuntimeError(f"backup quick_check failed: {qc_rows!r}")
                    output_counts = collect_counts(chk)
                finally:
                    chk.close()

                if output_counts != source_counts:
                    raise RuntimeError(
                        f"backup counts mismatch: source={source_counts!r}, output={output_counts!r}"
                    )

                proof: dict[str, Any] = {
                    "schema_version": 1,
                    "method": "sqlite-online-backup-ro",
                    "captured_at_utc": captured_at_utc,
                    "source_path": abs_db,
                    "source_db_bytes": db_st.st_size,
                    "source_wal_bytes": wal_bytes,
                    "output_db_bytes": output_bytes,
                    "quick_check": "ok",
                    "source_counts": source_counts,
                    "output_counts": output_counts,
                }
                if allow_zero:
                    proof["allow_zero"] = True

                proof_tmp = os.path.join(staging, ".proof.json.tmp")
                with open(proof_tmp, "w", encoding="utf-8") as fh:
                    json.dump(proof, fh, indent=2, sort_keys=True)
                    fh.write("\n")
                    fh.flush()
                    os.fsync(fh.fileno())
                os.chmod(proof_tmp, 0o600)

                claimed = False
                for _ in range(50):
                    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                    candidate = os.path.join(abs_root, ts)
                    try:
                        os.mkdir(candidate, 0o700)
                        os.chmod(candidate, 0o700)
                        dest = candidate
                        claimed = True
                        break
                    except FileExistsError:
                        time.sleep(0.2)
                if not claimed or dest is None:
                    raise RuntimeError("could not claim a free UTC backup directory after 50 attempts")

                # Move DB first, commit proof.json LAST; mark published immediately
                # after commit so a subsequent staging rmdir error can never delete dest.
                os.replace(dst_path, os.path.join(dest, "opencode.db"))
                os.replace(proof_tmp, os.path.join(dest, "proof.json"))
                published = True
                try:
                    os.rmdir(staging)
                except OSError:
                    pass
                print(f"backup: {dest}")
            except SystemExit:
                raise
            except Exception as exc:
                die(f"backup failed (nothing published): {exc}")
            finally:
                if not published:
                    shutil.rmtree(staging, ignore_errors=True)
                    if dest is not None:
                        shutil.rmtree(dest, ignore_errors=True)

            if keep is not None:
                return _run_prune_unlocked(abs_root, keep, apply_prune)
            return 0
    except TimeoutError as exc:
        die(str(exc))
    return 0


def cmd_prune(argv: list[str]) -> int:
    _install_sigterm_handler()
    backup_dir: str | None = None
    keep: int | None = None
    apply_delete = False
    lock_timeout_s = DEFAULT_LOCK_TIMEOUT_S
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("-h", "--help"):
            if len(argv) > 1:
                die(f"unexpected argument: {argv[i + 1] if i + 1 < len(argv) else arg}", 2)
            usage()
            return 0
        elif arg == "--dir":
            if i + 1 >= len(argv):
                die("--dir needs a value", 2)
            backup_dir = argv[i + 1]
            i += 2
        elif arg == "--keep":
            if i + 1 >= len(argv):
                die("--keep needs a value", 2)
            keep = parse_pos_int("--keep", argv[i + 1])
            i += 2
        elif arg == "--lock-timeout":
            if i + 1 >= len(argv):
                die("--lock-timeout needs a value", 2)
            lock_timeout_s = parse_nonneg_int("--lock-timeout", argv[i + 1])
            i += 2
        elif arg == "--apply":
            apply_delete = True
            i += 1
        else:
            die(f"unknown argument: {arg}", 2)

    if backup_dir is None:
        die("prune requires --dir DIR", 2)
    if keep is None:
        die("prune requires --keep N", 2)

    root = Path(backup_dir)
    if root.is_symlink() or not root.exists():
        return _run_prune_unlocked(backup_dir, keep, apply_delete)
    if not root.is_dir():
        die(f"backup path is not a directory: {backup_dir}", 2)
    lockfile = os.path.join(os.path.abspath(backup_dir), ".snapshot.lock")
    try:
        with advisory_file_lock(lockfile, lock_timeout_s):
            return _run_prune_unlocked(backup_dir, keep, apply_delete)
    except TimeoutError as exc:
        die(str(exc))
    return 0


def cmd_validate_proof(argv: list[str]) -> int:
    if len(argv) != 1:
        die("validate-proof requires exactly one DIR argument", 2)
    return 0 if is_valid_proven_backup_dir(Path(argv[0])) else 1


def cmd_statvfs(argv: list[str]) -> int:
    if len(argv) != 1:
        die("statvfs requires exactly one PATH argument", 2)
    print(available_bytes(argv[0]))
    return 0


def cmd_with_lock(argv: list[str]) -> int:
    lockfile: str | None = None
    timeout_s = DEFAULT_LOCK_TIMEOUT_S
    i = 0
    cmd: list[str] = []
    while i < len(argv):
        arg = argv[i]
        if arg == "--":
            cmd = argv[i + 1 :]
            break
        elif arg == "--lockfile":
            if i + 1 >= len(argv):
                die("--lockfile needs a value", 2)
            lockfile = argv[i + 1]
            i += 2
        elif arg == "--timeout":
            if i + 1 >= len(argv):
                die("--timeout needs a value", 2)
            timeout_s = parse_nonneg_int("--timeout", argv[i + 1])
            i += 2
        else:
            die(f"with-lock: unknown option: {arg}", 2)
    if not lockfile or not cmd:
        die("with-lock requires --lockfile PATH -- CMD [ARGS...]", 2)

    child: subprocess.Popen[Any] | None = None

    def _fwd(signum: int, _frame: Any) -> None:
        if child is None:
            raise SystemExit(128 + signum)
        if child.poll() is None:
            try:
                child.send_signal(signum)
            except OSError:
                pass

    signal.signal(signal.SIGTERM, _fwd)
    signal.signal(signal.SIGINT, _fwd)

    try:
        with advisory_file_lock(lockfile, timeout_s) as lock_fd:
            # pass_fds makes the worker co-own the same open file description, so
            # the lock outlives a crashed/SIGKILLed supervisor until the worker
            # (and any descendant inheriting the FD) actually finishes.
            child = subprocess.Popen(cmd, pass_fds=(lock_fd,))
            rc = child.wait()
            return 128 - rc if rc < 0 else rc
    except TimeoutError as exc:
        print(f"{PROG}: {exc}", file=sys.stderr)
        return 1


def main(argv: list[str]) -> int:
    if not argv:
        usage(sys.stderr)
        return 2
    sub = argv[0]
    rest = argv[1:]
    if sub in ("-h", "--help"):
        if rest:
            die(f"unexpected argument: {rest[0]}", 2)
        usage()
        return 0
    if sub == "backup":
        return cmd_backup(rest)
    if sub == "prune":
        return cmd_prune(rest)
    if sub == "validate-proof":
        return cmd_validate_proof(rest)
    if sub == "statvfs":
        return cmd_statvfs(rest)
    if sub == "with-lock":
        return cmd_with_lock(rest)
    die(f"unknown subcommand: {sub}", 2)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
