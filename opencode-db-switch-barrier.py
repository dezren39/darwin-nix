#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# opencode-db-switch-barrier.py -- durable all-switch pause/resume barrier for
# the exact three timed OpenCode backup/guard LaunchAgents:
#   1. org.nixos.opencode-db-guard-watch
#   2. org.nixos.opencode-db-backup-hourly
#   3. org.nixos.opencode-db-offsite
#
# Subcommands:
#   pause       [--tx-id ID] [--source LABEL] [--wait-seconds N]
#   resume      [--tx-id ID] [--wait-seconds N] [--skip-if-deferred]
#   verify-core [--wait-seconds N]
#   status
#
# Contract highlights:
# - Private 0700 state dir ($HOME/.local/state/opencode-db-guard/deploy-control,
#   under Core's protected ~/.local/state/opencode-db-guard root) + kernel
#   fcntl.flock advisory lock (.barrier.flock) + 0600 JSON marker (PAUSED,
#   O_NOFOLLOW bounded reads, never sourced).
# - `pause` publishes PAUSED atomically BEFORE booting out the 3 jobs or any
#   OpenChamber/Core stop, fails closed if org.nixos.opencode-litestream is
#   unexpectedly loaded while LTX is configured OFF, preserves the original
#   intended-state snapshot on idempotent repeat calls, and waits boundedly for
#   all 3 jobs, tracked workers/descendants, and non-Core DB FD holders to clear.
# - `resume` has NO --assume-healthy escape. Under --skip-if-deferred (Nix HM
#   hook) it leaves PAUSED intact when OpenChamber deploy-control deferral
#   markers exist; without --skip-if-deferred it refuses while deferred.
#   Otherwise it proves the NEW SELECTED Core is genuinely healthy (Chamber
#   LaunchAgent owning port 3000, store.json v2 sole active generation matching
#   selected build, live PID/UID/lstart/ancestry-or-registry-validated-adoption, port LISTEN, sole
#   DB ownership + owner.json sidecar when required or present, no-proxy /
#   no-redirect GET /api/info unauth 401 + Basic auth 200 with exact PID and
#   selected version; credentials strictly in RAM/header, never argv/env/logs/
#   stdout/state), restores ONLY intended-enabled canonical 3 jobs without
#   duplicates (and boots out + disables any intentionally disabled job that
#   activation `load -w` reloaded while paused), re-verifies Core stability,
#   clears PAUSED last, and triggers a prompt non-forced guard-watch check only.

from __future__ import annotations

import base64
import datetime
import errno
import fcntl
import json
import os
import re
import secrets
import socket
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

PROG = "opencode-db-switch-barrier"
MANAGED_LABELS = (
    "org.nixos.opencode-db-guard-watch",
    "org.nixos.opencode-db-backup-hourly",
    "org.nixos.opencode-db-offsite",
)
LTX_LABEL = "org.nixos.opencode-litestream"
CHAMBER_LABEL = "org.nixos.openchamber"
CHAMBER_PORT = 3000
MAX_JSON_BYTES = 256 * 1024
MAX_HTTP_BYTES = 64 * 1024
LSTART_RE = re.compile(r"^[A-Za-z]{3} [A-Za-z]{3} \d{1,2} \d{2}:\d{2}:\d{2} \d{4}$")
TX_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
UUID_RE = re.compile(r"^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$", re.IGNORECASE)


def now_utc() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def say(msg: str) -> None:
    print(f"{now_utc()} {PROG}: {msg}")


def err_msg(msg: str) -> None:
    print(f"{now_utc()} {PROG}: ERROR: {msg}", file=sys.stderr)


def die(msg: str, code: int = 1) -> None:
    err_msg(msg)
    sys.exit(code)


def usage(stream: Any = sys.stdout) -> None:
    print(
        f"usage: {PROG} pause [--tx-id ID] [--source LABEL] [--wait-seconds N]\n"
        f"       {PROG} resume [--tx-id ID] [--wait-seconds N] [--skip-if-deferred]\n"
        f"       {PROG} verify-core [--wait-seconds N]\n"
        f"       {PROG} status",
        file=stream,
    )


def parse_nonneg_int(flag: str, raw: str) -> int:
    if not re.fullmatch(r"[0-9]+", raw):
        die(f"{flag} must be a non-negative integer: {raw}", 2)
    return int(raw)


def cfg_env() -> dict[str, str]:
    home = os.environ.get("HOME", "")
    if not home:
        die("HOME is not set", 2)
    return {
        "home": home,
        "barrier_state": os.environ.get(
            "OPENCODE_DB_BARRIER_STATE",
            os.path.join(home, ".local/state/opencode-db-guard/deploy-control"),
        ),
        "db_path": os.environ.get(
            "OPENCODE_DB_PATH",
            os.path.join(home, ".local/share/opencode/opencode.db"),
        ),
        "store_path": os.environ.get(
            "OPENCODE_BARRIER_MANAGED_STORE",
            os.path.join(home, ".config/openchamber/managed-opencode/store.json"),
        ),
        "registry_dir": os.environ.get("OPENCODE_BARRIER_MANAGED_REGISTRY_DIR", ""),
        "deploy_control_dir": os.environ.get(
            "OPENCODE_BARRIER_DEPLOY_CONTROL_DIR",
            os.path.join(home, ".local/state/openchamber/deploy-control"),
        ),
        "opencode_link": os.environ.get(
            "OPENCODE_BARRIER_OPENCODE_LINK",
            os.path.join(home, ".local/state/openchamber/bin/opencode"),
        ),
        "launch_agents_dir": os.environ.get(
            "OPENCODE_BARRIER_LAUNCH_AGENTS_DIR",
            os.path.join(home, "Library/LaunchAgents"),
        ),
        "plist_bundle": os.environ.get("OPENCODE_BARRIER_PLIST_BUNDLE", ""),
        "expected_wrapper": os.environ.get("OPENCODE_BARRIER_EXPECTED_CORE_WRAPPER", ""),
        "expected_executable": os.environ.get("OPENCODE_BARRIER_EXPECTED_CORE_EXECUTABLE", ""),
        "expected_version": os.environ.get("OPENCODE_BARRIER_EXPECTED_CORE_VERSION", ""),
        "expected_chamber_entry": os.environ.get("OPENCODE_BARRIER_EXPECTED_CHAMBER_ENTRY", ""),
        "require_owner_sidecar": os.environ.get("OPENCODE_BARRIER_REQUIRE_OWNER_SIDECAR", "0"),
        "expect_ltx_off": os.environ.get("OPENCODE_BARRIER_EXPECT_LTX_OFF", "1"),
        "chamber_port": os.environ.get("OPENCODE_BARRIER_CHAMBER_PORT", str(CHAMBER_PORT)),
        "launchctl": os.environ.get("OPENCODE_BARRIER_LAUNCHCTL", "/bin/launchctl"),
        "ps": os.environ.get("OPENCODE_BARRIER_PS", "/bin/ps"),
        "pidpath": os.environ.get("OPENCODE_BARRIER_PIDPATH", ""),
        "lsof": os.environ.get("OPENCODE_BARRIER_LSOF", "/usr/sbin/lsof"),
        "sysctl": os.environ.get("OPENCODE_BARRIER_SYSCTL", "/usr/sbin/sysctl"),
        "hostname_override": os.environ.get("OPENCODE_BARRIER_HOSTNAME_OVERRIDE", ""),
        "uid_override": os.environ.get("OPENCODE_BARRIER_UID_OVERRIDE", ""),
        "lock_timeout": os.environ.get("OPENCODE_BARRIER_LOCK_TIMEOUT_S", "30"),
    }


def effective_uid(cfg: dict[str, str]) -> int:
    if cfg["uid_override"]:
        return parse_nonneg_int("OPENCODE_BARRIER_UID_OVERRIDE", cfg["uid_override"])
    return os.getuid()


def effective_hostname(cfg: dict[str, str]) -> str:
    return cfg["hostname_override"] or socket.gethostname()


def ensure_private_dir(path: str, *, create: bool) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    if parent and os.path.islink(parent):
        die(f"state parent path is a symlink, refusing: {parent}")
    if os.path.islink(path):
        die(f"state path is a symlink, refusing: {path}")
    if not os.path.exists(path):
        if not create:
            return
        if parent and not os.path.exists(parent):
            os.makedirs(parent, mode=0o700, exist_ok=True)
            os.chmod(parent, 0o700)
        os.makedirs(path, mode=0o700, exist_ok=True)
        os.chmod(path, 0o700)
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        die(f"state path is not a directory: {path}")
    if st.st_uid != os.getuid():
        die(f"state dir {path} is owned by uid {st.st_uid}, expected {os.getuid()}")
    if stat.S_IMODE(st.st_mode) != 0o700:
        die(f"state dir {path} has mode {oct(stat.S_IMODE(st.st_mode))}, expected 0o700")


def read_regular_bounded(
    file_path: str,
    max_bytes: int = MAX_JSON_BYTES,
    *,
    require_owner_mode_0600: bool = False,
) -> str:
    try:
        lst = os.lstat(file_path)
    except FileNotFoundError:
        raise
    except OSError as exc:
        raise RuntimeError(f"cannot lstat {file_path}: {exc}") from exc
    if stat.S_ISLNK(lst.st_mode) or not stat.S_ISREG(lst.st_mode):
        raise RuntimeError(f"{file_path} is not a regular file (refusing symlink/special file)")
    if require_owner_mode_0600:
        if lst.st_uid != os.getuid():
            raise RuntimeError(f"{file_path} is owned by uid {lst.st_uid}, expected {os.getuid()}")
        if stat.S_IMODE(lst.st_mode) != 0o600:
            raise RuntimeError(f"{file_path} has mode {oct(stat.S_IMODE(lst.st_mode))}, expected 0o600")
    if lst.st_size <= 0 or lst.st_size > max_bytes:
        raise RuntimeError(f"{file_path} has invalid size ({lst.st_size} bytes)")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(file_path, flags)
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode) or fst.st_size <= 0 or fst.st_size > max_bytes:
            raise RuntimeError(f"{file_path} failed open-file validation")
        if require_owner_mode_0600:
            if fst.st_uid != os.getuid() or stat.S_IMODE(fst.st_mode) != 0o600:
                raise RuntimeError(f"{file_path} failed open-file owner/mode validation")
        chunks: list[bytes] = []
        total = 0
        while True:
            chunk = os.read(fd, min(65536, max_bytes - total + 1))
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise RuntimeError(f"{file_path} exceeded max size {max_bytes}")
            chunks.append(chunk)
        return b"".join(chunks).decode("utf-8")
    finally:
        os.close(fd)


def atomic_write_json_0600(directory: str, target: str, payload: dict[str, Any]) -> None:
    ensure_private_dir(directory, create=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".paused.", dir=directory)
    try:
        os.fchmod(fd, 0o600)
        data = (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
        written = 0
        while written < len(data):
            written += os.write(fd, data[written:])
        os.fsync(fd)
        os.close(fd)
        fd = -1
        os.replace(tmp_path, target)
    except Exception:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


@contextmanager
def barrier_lock(state_dir: str, timeout_s: int) -> Iterator[None]:
    ensure_private_dir(state_dir, create=True)
    lockfile = os.path.join(state_dir, ".barrier.flock")
    if os.path.islink(lockfile):
        die(f"lockfile is a symlink, refusing: {lockfile}")
    fd = os.open(lockfile, os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        os.fchmod(fd, 0o600)
        deadline = time.monotonic() + timeout_s
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError as exc:
                if exc.errno not in (errno.EACCES, errno.EAGAIN):
                    raise
                if time.monotonic() >= deadline:
                    die(f"timed out after {timeout_s}s waiting for barrier lock {lockfile}")
                time.sleep(0.05)
        yield
    finally:
        os.close(fd)


def run_cmd(
    argv: list[str],
    *,
    timeout: float = 10.0,
    extra_env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    env = dict(os.environ)
    if extra_env:
        env.update(extra_env)
    return subprocess.run(argv, capture_output=True, text=True, timeout=timeout, env=env)


def launchctl_print(cfg: dict[str, str], label: str) -> tuple[bool, str]:
    """Return (loaded, output). Raises on unexpected launchctl failures."""
    domain = f"gui/{effective_uid(cfg)}"
    res = run_cmd([cfg["launchctl"], "print", f"{domain}/{label}"])
    if res.returncode == 0:
        return True, res.stdout
    combined = (res.stdout + "\n" + res.stderr).lower()
    if res.returncode == 113 or "could not find service" in combined or "not found" in combined:
        return False, res.stderr
    raise RuntimeError(
        f"launchctl print {domain}/{label} failed unexpectedly (rc={res.returncode}): {res.stderr.strip()}"
    )


def parse_launchctl_pid_running(print_out: str) -> tuple[bool, int | None]:
    running = bool(re.search(r"^\s*state = running$", print_out, re.MULTILINE))
    m = re.search(r"^\s*pid = (\d+)$", print_out, re.MULTILINE)
    pid = int(m.group(1)) if m else None
    return running, pid


def launchctl_disabled_map(cfg: dict[str, str]) -> dict[str, bool]:
    domain = f"gui/{effective_uid(cfg)}"
    res = run_cmd([cfg["launchctl"], "print-disabled", domain])
    if res.returncode != 0:
        raise RuntimeError(
            f"launchctl print-disabled {domain} failed (rc={res.returncode}): {res.stderr.strip()}"
        )
    out: dict[str, bool] = {}
    for line in res.stdout.splitlines():
        m = re.match(r'^\s*"([^"]+)"\s*=>\s*(enabled|disabled|true|false)\s*$', line)
        if m:
            label, val = m.group(1), m.group(2)
            out[label] = val in ("disabled", "true")
    return out


def launchctl_bootout(cfg: dict[str, str], label: str) -> None:
    domain = f"gui/{effective_uid(cfg)}"
    res = run_cmd([cfg["launchctl"], "bootout", f"{domain}/{label}"])
    if res.returncode == 0:
        return
    combined = (res.stdout + "\n" + res.stderr).lower()
    if res.returncode in (3, 113) or "could not find service" in combined or "no such process" in combined:
        loaded, _ = launchctl_print(cfg, label)
        if not loaded:
            return
    raise RuntimeError(
        f"launchctl bootout {domain}/{label} failed (rc={res.returncode}): {res.stderr.strip()}"
    )


def launchctl_disable(cfg: dict[str, str], label: str) -> None:
    domain = f"gui/{effective_uid(cfg)}"
    res = run_cmd([cfg["launchctl"], "disable", f"{domain}/{label}"])
    if res.returncode != 0:
        raise RuntimeError(
            f"launchctl disable {domain}/{label} failed (rc={res.returncode}): {res.stderr.strip()}"
        )


def launchctl_bootstrap(cfg: dict[str, str], plist_path: str) -> None:
    domain = f"gui/{effective_uid(cfg)}"
    res = run_cmd([cfg["launchctl"], "bootstrap", domain, plist_path])
    if res.returncode != 0:
        raise RuntimeError(
            f"launchctl bootstrap {domain} {plist_path} failed (rc={res.returncode}): {res.stderr.strip()}"
        )


PS_ROW_RE = re.compile(
    r"^\s*(\d+)\s+(\d+)\s+(\d+)\s+([A-Za-z]{3}\s+[A-Za-z]{3}\s+\d{1,2}\s+\d{2}:\d{2}:\d{2}\s+\d{4})\s+(.*)$"
)


def ps_snapshot(cfg: dict[str, str]) -> dict[int, dict[str, Any]]:
    res = run_cmd(
        [cfg["ps"], "-ww", "-eo", "pid=,ppid=,uid=,lstart=,args="],
        extra_env={"LC_ALL": "C", "TZ": "UTC"},
    )
    if res.returncode != 0:
        raise RuntimeError(f"ps snapshot failed (rc={res.returncode}): {res.stderr.strip()}")
    procs: dict[int, dict[str, Any]] = {}
    for line in res.stdout.splitlines():
        m = PS_ROW_RE.match(line)
        if not m:
            continue
        pid = int(m.group(1))
        procs[pid] = {
            "pid": pid,
            "ppid": int(m.group(2)),
            "uid": int(m.group(3)),
            "lstart": re.sub(r"\s+", " ", m.group(4).strip()),
            "args": m.group(5).strip(),
        }
    return procs


def ps_single(cfg: dict[str, str], pid: int) -> dict[str, Any] | None:
    res = run_cmd(
        [cfg["ps"], "-ww", "-p", str(pid), "-o", "pid=,ppid=,uid=,lstart=,args="],
        extra_env={"LC_ALL": "C", "TZ": "UTC"},
    )
    if res.returncode == 1 and not res.stdout.strip() and not res.stderr.strip():
        return None
    if res.returncode != 0 or res.stderr.strip():
        raise RuntimeError(
            f"ps inspection failed for pid {pid} (rc={res.returncode}): {res.stderr.strip()}"
        )
    lines = res.stdout.splitlines()
    matches = [PS_ROW_RE.match(line) for line in lines]
    if len(lines) == 1 and matches[0] and int(matches[0].group(1)) == pid:
        m = matches[0]
        return {
            "pid": pid,
            "ppid": int(m.group(2)),
            "uid": int(m.group(3)),
            "lstart": re.sub(r"\s+", " ", m.group(4).strip()),
            "args": m.group(5).strip(),
        }
    # ps exited 0 but did not produce exactly one parseable identity row for
    # this pid (empty, malformed, a different pid, or extra output). That is an ambiguous
    # inspection result, NOT proof the process is gone: the only "gone"
    # verdict is the clean rc=1/no-output case above. Fail closed so a
    # worker is never reported quiesced on ambiguous evidence (#2582).
    raise RuntimeError(
        f"ps inspection for pid {pid} succeeded (rc=0) without a matching identity row; "
        "refusing to treat ambiguous output as proof the process is gone"
    )


def collect_descendants(procs: dict[int, dict[str, Any]], root_pid: int) -> list[dict[str, Any]]:
    children_by_ppid: dict[int, list[int]] = {}
    for p in procs.values():
        children_by_ppid.setdefault(p["ppid"], []).append(p["pid"])
    result: list[dict[str, Any]] = []
    seen: set[int] = set()
    stack = [root_pid]
    while stack:
        cur = stack.pop()
        if cur in seen or cur not in procs:
            continue
        seen.add(cur)
        result.append({"pid": cur, "lstart": procs[cur]["lstart"], "args": procs[cur]["args"]})
        for child in children_by_ppid.get(cur, ()):
            stack.append(child)
    return result


def lsof_pids(cfg: dict[str, str], args: list[str]) -> set[int]:
    res = run_cmd([cfg["lsof"], "-t", *args])
    if res.returncode not in (0, 1):
        raise RuntimeError(f"lsof failed (rc={res.returncode}): {res.stderr.strip()}")
    if res.returncode == 1 and res.stderr.strip() and "no such file" not in res.stderr.lower():
        raise RuntimeError(f"lsof error (rc=1): {res.stderr.strip()}")
    pids: set[int] = set()
    for line in res.stdout.splitlines():
        tok = line.strip()
        if tok.isdigit():
            pids.add(int(tok))
    return pids


def db_holder_pids(cfg: dict[str, str]) -> set[int]:
    targets = [p for p in (cfg["db_path"], cfg["db_path"] + "-wal") if os.path.exists(p)]
    if not targets:
        return set()
    return lsof_pids(cfg, ["--", *targets])


def read_host_boot_id(cfg: dict[str, str]) -> str:
    res = run_cmd([cfg["sysctl"], "-n", "kern.bootsessionuuid"])
    if res.returncode != 0:
        raise RuntimeError(f"sysctl kern.bootsessionuuid failed (rc={res.returncode}): {res.stderr.strip()}")
    val = res.stdout.strip()
    if not UUID_RE.match(val):
        raise RuntimeError(f"invalid kern.bootsessionuuid: {val!r}")
    return val


def read_and_validate_marker(marker_path: str) -> dict[str, Any]:
    raw = read_regular_bounded(marker_path, MAX_JSON_BYTES, require_owner_mode_0600=True)
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"pause marker {marker_path} is not valid JSON: {exc}") from exc
    if not isinstance(data, dict):
        raise RuntimeError(f"pause marker {marker_path} must be a JSON object")
    if data.get("schema_version") != 1 or data.get("state") != "paused":
        raise RuntimeError(f"pause marker {marker_path} has invalid schema_version/state")
    tx_id = data.get("tx_id")
    if not isinstance(tx_id, str) or not TX_ID_RE.match(tx_id):
        raise RuntimeError(f"pause marker {marker_path} has invalid tx_id")
    jobs = data.get("jobs")
    if not isinstance(jobs, dict) or set(jobs.keys()) != set(MANAGED_LABELS):
        raise RuntimeError(f"pause marker {marker_path} jobs set does not match exact 3 managed labels")
    for label in MANAGED_LABELS:
        j = jobs[label]
        if not isinstance(j, dict):
            raise RuntimeError(f"pause marker {marker_path} has invalid job entry for {label}")
        for key in ("was_loaded", "was_disabled", "intended_enabled"):
            if not isinstance(j.get(key), bool):
                raise RuntimeError(f"pause marker {marker_path} missing bool {key} for {label}")
    # Optional persisted worker evidence (#2582): (pid, process-birth
    # lstart) identities captured before bootout so a failed-pause retry
    # can recheck the actual workers even after their LaunchAgent is
    # unloaded. Absent on markers written before this field existed.
    workers = data.get("workers", [])
    if not isinstance(workers, list):
        raise RuntimeError(f"pause marker {marker_path} workers must be a list")
    for w in workers:
        if (
            not isinstance(w, dict)
            or not isinstance(w.get("pid"), int)
            or isinstance(w.get("pid"), bool)
            or w["pid"] <= 0
            or not isinstance(w.get("lstart"), str)
            or not LSTART_RE.match(w["lstart"])
        ):
            raise RuntimeError(f"pause marker {marker_path} has invalid workers entry: {w!r}")
    return data


def is_allowed_core_holder(args: str) -> bool:
    """True only for an OpenChamber-managed `opencode serve` (never --service)."""
    has_oc = bool(re.search(r"opencode", args, re.IGNORECASE))
    has_serve = bool(re.search(r"(?:^|\s)serve(?:\s|$)", args))
    is_service = bool(re.search(r"(?:^|\s)--service(?:\s|$)", args))
    return has_oc and has_serve and not is_service


def cmd_pause(cfg: dict[str, str], argv: list[str]) -> int:
    tx_id: str | None = None
    source = "manual"
    wait_seconds = 30
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            usage()
            return 0
        elif a == "--tx-id":
            if i + 1 >= len(argv):
                die("--tx-id needs a value", 2)
            tx_id = argv[i + 1]
            if not TX_ID_RE.match(tx_id):
                die(f"invalid --tx-id: {tx_id!r}", 2)
            i += 2
        elif a == "--source":
            if i + 1 >= len(argv):
                die("--source needs a value", 2)
            source = argv[i + 1]
            i += 2
        elif a == "--wait-seconds":
            if i + 1 >= len(argv):
                die("--wait-seconds needs a value", 2)
            wait_seconds = parse_nonneg_int("--wait-seconds", argv[i + 1])
            i += 2
        else:
            die(f"pause: unknown argument: {a}", 2)

    state_dir = cfg["barrier_state"]
    marker_path = os.path.join(state_dir, "PAUSED")
    lock_timeout = parse_nonneg_int("OPENCODE_BARRIER_LOCK_TIMEOUT_S", cfg["lock_timeout"])

    with barrier_lock(state_dir, lock_timeout):
        if cfg["expect_ltx_off"] == "1":
            ltx_loaded, _ = launchctl_print(cfg, LTX_LABEL)
            if ltx_loaded:
                die(
                    f"unexpected {LTX_LABEL} is loaded while services.opencode.litestream.enable=false; "
                    f"stop/bootout it explicitly before switching"
                )

        procs_initial = ps_snapshot(cfg)
        tracked_workers: list[dict[str, Any]] = []

        if os.path.lexists(marker_path):
            try:
                existing_marker = read_and_validate_marker(marker_path)
            except Exception as exc:
                die(f"refusing to overwrite invalid/corrupt pause marker: {exc}")
            if tx_id is not None and existing_marker["tx_id"] != tx_id:
                die(
                    f"conflicting active pause transaction: existing tx_id={existing_marker['tx_id']}, "
                    f"requested tx_id={tx_id}"
                )
            marker = dict(existing_marker)
            marker["updated_at_utc"] = now_utc()
            marker["pause_count"] = int(existing_marker.get("pause_count", 1)) + 1
            marker["last_source"] = source
            # Seed tracked workers from the evidence persisted in PAUSED
            # BEFORE bootout (#2582): on a retry the jobs are already
            # unloaded, so fresh discovery alone would find nobody and
            # could report quiescence while an orphaned worker still
            # lives. Identities are (pid, lstart) process-birth pairs, so
            # a reused pid with a different birth is a different process
            # and is never signaled or blamed.
            for w in existing_marker.get("workers", []):
                tracked_workers.append({"pid": w["pid"], "lstart": w["lstart"]})
            for label in MANAGED_LABELS:
                loaded, pout = launchctl_print(cfg, label)
                if loaded:
                    _running, pid = parse_launchctl_pid_running(pout)
                    if pid is not None and pid in procs_initial:
                        tracked_workers.extend(collect_descendants(procs_initial, pid))
            seen_workers: set[tuple[int, str]] = set()
            merged_workers: list[dict[str, Any]] = []
            for w in tracked_workers:
                key = (w["pid"], w["lstart"])
                if key not in seen_workers:
                    seen_workers.add(key)
                    merged_workers.append({"pid": w["pid"], "lstart": w["lstart"]})
            tracked_workers = merged_workers
            marker["workers"] = merged_workers
            atomic_write_json_0600(state_dir, marker_path, marker)
            say(
                f"pause already active (tx_id={marker['tx_id']}, pause_count={marker['pause_count']}, "
                f"source={source}); re-verifying exact 3 jobs are booted out and idle"
            )
        else:
            disabled_map = launchctl_disabled_map(cfg)
            jobs_state: dict[str, Any] = {}
            for label in MANAGED_LABELS:
                loaded, pout = launchctl_print(cfg, label)
                was_disabled = bool(disabled_map.get(label, False))
                pid = None
                lstart = None
                if loaded:
                    _running, pid = parse_launchctl_pid_running(pout)
                    if pid is not None and pid in procs_initial:
                        lstart = procs_initial[pid]["lstart"]
                        tracked_workers.extend(collect_descendants(procs_initial, pid))
                jobs_state[label] = {
                    "was_loaded": loaded,
                    "was_disabled": was_disabled,
                    "intended_enabled": not was_disabled,
                    "initial_pid": pid,
                    "initial_lstart": lstart,
                }
            new_tx = tx_id or secrets.token_hex(16)
            marker = {
                "schema_version": 1,
                "state": "paused",
                "tx_id": new_tx,
                "source": source,
                "last_source": source,
                "created_at_utc": now_utc(),
                "updated_at_utc": now_utc(),
                "pause_count": 1,
                "jobs": jobs_state,
                # Persist worker/descendant (pid, process-birth) evidence
                # in PAUSED BEFORE bootout (#2582), so a failed-pause
                # retry rechecks these exact identities even when their
                # LaunchAgent is already unloaded.
                "workers": [
                    {"pid": w["pid"], "lstart": w["lstart"]} for w in tracked_workers
                ],
            }
            atomic_write_json_0600(state_dir, marker_path, marker)
            say(f"published pause marker {marker_path} (tx_id={new_tx}, source={source})")

        for label in MANAGED_LABELS:
            loaded, _ = launchctl_print(cfg, label)
            if loaded:
                say(f"booting out {label}")
                launchctl_bootout(cfg, label)

        deadline = time.monotonic() + wait_seconds
        last_blocker = ""
        while True:
            still_loaded: list[str] = []
            for label in MANAGED_LABELS:
                loaded, _ = launchctl_print(cfg, label)
                if loaded:
                    still_loaded.append(label)

            live_workers: list[str] = []
            for w in tracked_workers:
                cur = ps_single(cfg, w["pid"])
                if cur is not None and cur["lstart"] == w["lstart"]:
                    live_workers.append(f"pid={w['pid']}({cur['args'][:80]})")

            bad_holders: list[str] = []
            my_pid = os.getpid()
            for hpid in sorted(db_holder_pids(cfg)):
                if hpid == my_pid:
                    continue
                cur = ps_single(cfg, hpid)
                if cur is None:
                    bad_holders.append(f"pid={hpid}(vanished-rechecking)")
                elif not is_allowed_core_holder(cur["args"]):
                    bad_holders.append(f"pid={hpid}({cur['args'][:100]})")

            if not still_loaded and not live_workers and not bad_holders:
                say(f"pause complete (tx_id={marker['tx_id']}): all 3 backup/guard jobs unloaded, workers gone, no non-Core DB holders")
                return 0

            parts = []
            if still_loaded:
                parts.append(f"still_loaded={still_loaded}")
            if live_workers:
                parts.append(f"live_workers={live_workers}")
            if bad_holders:
                parts.append(f"non_core_db_holders={bad_holders}")
            last_blocker = "; ".join(parts)

            if time.monotonic() >= deadline:
                die(
                    f"pause timed out after {wait_seconds}s BEFORE app stop "
                    f"(marker left in place at {marker_path}): {last_blocker}"
                )
            time.sleep(0.1)


def derive_loopback_url(args: list[str], port: int) -> str:
    host = "127.0.0.1"
    i = 0
    while i < len(args):
        tok = args[i]
        if tok == "--hostname" and i + 1 < len(args) and args[i + 1]:
            host = args[i + 1]
            i += 2
            continue
        elif tok.startswith("--hostname=") and len(tok) > len("--hostname="):
            host = tok[len("--hostname=") :]
        i += 1
    if host == "0.0.0.0":
        host = "127.0.0.1"
    elif host in ("::", "[::]"):
        host = "[::1]"
    if host not in ("127.0.0.1", "localhost", "[::1]", "::1"):
        raise RuntimeError(f"refusing non-loopback managed Core hostname: {host!r}")
    if host == "::1":
        host = "[::1]"
    return f"http://{host}:{port}"


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Refuse every HTTP redirect so Basic auth is never forwarded off-endpoint."""

    def redirect_request(self, req: Any, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> None:
        raise urllib.error.HTTPError(req.full_url, code, f"redirect refused ({msg})", headers, fp)


def _no_proxy_no_redirect_opener() -> urllib.request.OpenerDirector:
    return urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirectHandler())


def http_get_info(url: str, password: str | None) -> tuple[int, dict[str, Any] | None]:
    """Perform GET /api/info with optional Basic auth strictly in RAM/header; refuse redirects."""
    headers: dict[str, str] = {"Accept": "application/json"}
    if password is not None:
        token = base64.b64encode(f"opencode:{password}".encode("utf-8")).decode("ascii")
        headers["Authorization"] = f"Basic {token}"
    req = urllib.request.Request(f"{url}/api/info", headers=headers, method="GET")
    opener = _no_proxy_no_redirect_opener()
    try:
        with opener.open(req, timeout=5) as resp:
            raw = resp.read(MAX_HTTP_BYTES + 1)
            if len(raw) > MAX_HTTP_BYTES:
                raise RuntimeError("/api/info response exceeded 64 KiB cap")
            body = json.loads(raw.decode("utf-8"))
            if not isinstance(body, dict):
                raise RuntimeError("/api/info returned non-object JSON")
            return resp.status, body
    except urllib.error.HTTPError as exc:
        return exc.code, None


def binary_matches_expected(actual_path: str, expected_wrapper: str, expected_executable: str) -> bool:
    if not expected_wrapper and not expected_executable:
        raise RuntimeError(
            "expected Core build identity is not configured "
            "(set OPENCODE_BARRIER_EXPECTED_CORE_EXECUTABLE and/or OPENCODE_BARRIER_EXPECTED_CORE_WRAPPER)"
        )
    actual_real = os.path.realpath(actual_path)
    candidates: set[str] = set()
    for exp in (expected_wrapper, expected_executable):
        if exp:
            candidates.add(exp)
            candidates.add(os.path.realpath(exp))
    return actual_path in candidates or actual_real in candidates


def cmdline_matches_expected_executable(
    args: str,
    expected_executable: str,
    expected_wrapper: str,
) -> bool:
    if not expected_executable:
        raise RuntimeError("OPENCODE_BARRIER_EXPECTED_CORE_EXECUTABLE must be set")
    argv0 = args.split()[0] if args.split() else ""
    if not argv0:
        return False
    exp_real = os.path.realpath(expected_executable)
    argv0_real = os.path.realpath(argv0) if os.path.exists(argv0) else argv0
    if argv0 == expected_executable or argv0_real == exp_real:
        return True
    exp_dir = os.path.dirname(exp_real)
    exp_base = os.path.basename(exp_real)
    wrapped_sibling = os.path.join(exp_dir, f".{exp_base}-wrapped")
    if argv0 == wrapped_sibling or argv0_real == wrapped_sibling:
        return True
    if expected_wrapper:
        wrap_real = os.path.realpath(expected_wrapper)
        if argv0 == expected_wrapper or argv0_real == wrap_real:
            return True
    return False


def loaded_image_path(cfg: dict[str, str], pid: int) -> str | None:
    """Return the kernel-loaded executable image path for `pid`.

    This is the process's actual loaded image, not its command line: a
    selected path appearing in another process's argv proves nothing
    (#2582). Sources, in order:

    - `cfg["pidpath"]`: an explicit helper executable (the stubbed OS
      boundary used by the test suite) invoked as `<helper> <pid>` and
      printing the image path on stdout. Any failure (nonzero exit,
      stderr output, empty stdout) raises: unreadable process identity
      must never establish — or deny by silence — the selected build.
    - Darwin: `libproc.proc_pidpath` via ctypes. A non-positive return
      (ESRCH, permission, ...) raises for the same reason.
    - Any other platform without a helper: returns None (no native
      source available; callers fall back to command-line evidence).
    """
    helper = cfg.get("pidpath", "")
    if helper:
        res = run_cmd([helper, str(pid)])
        if res.returncode != 0 or res.stderr.strip() or not res.stdout.strip():
            raise RuntimeError(
                f"loaded-image lookup failed for pid {pid} (rc={res.returncode}): "
                f"{res.stderr.strip()}"
            )
        lines = res.stdout.splitlines()
        if len(lines) != 1 or not lines[0].strip():
            raise RuntimeError(
                f"loaded-image lookup for pid {pid} returned ambiguous multi-line output"
            )
        return lines[0].strip()
    if sys.platform == "darwin":
        import ctypes

        libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        buf = ctypes.create_string_buffer(4096)  # PROC_PIDPATHINFO_MAXSIZE
        ret = libproc.proc_pidpath(pid, buf, len(buf))
        if ret <= 0:
            err = ctypes.get_errno()
            raise RuntimeError(
                f"libproc.proc_pidpath failed for pid {pid} (ret={ret}, errno={err})"
            )
        return buf.value.decode("utf-8", "surrogateescape")
    return None


def prove_expected_executable(
    cfg: dict[str, str],
    pid: int,
    args: str,
    expected_executable: str,
    expected_wrapper: str,
) -> bool:
    """Prove pid runs the selected build.

    When kernel-loaded image evidence is available it is authoritative
    and the command line is NOT consulted: a selected path appearing in
    another process's argv must not establish the selected build. Only
    where no native loaded-image source exists (non-Darwin, no helper)
    does this fall back to the historical command-line comparison.
    """
    image = loaded_image_path(cfg, pid)
    if image is not None:
        return cmdline_matches_expected_executable(image, expected_executable, expected_wrapper)
    return cmdline_matches_expected_executable(args, expected_executable, expected_wrapper)

def _registry_birth(record: dict[str, Any], *keys: str) -> Any:
    """First present process-birth identity among flat/nested record fields."""
    for key in keys:
        if record.get(key) is not None:
            return record.get(key)
    for nest_key in ("identity", "ownerIdentity"):
        nested = record.get(nest_key)
        if isinstance(nested, dict):
            for key in keys:
                if nested.get(key) is not None:
                    return nested.get(key)
    return None


def verify_adopted_core_registry(
    cfg: dict[str, str],
    *,
    core_pid: int,
    core_lstart: str,
    oc_pid: int,
    role: str,
) -> None:
    """Bind an orphaned (ppid=1) Core to OpenChamber's managed-process registry.

    `ppid=1` alone proves nothing: launchd re-parents any orphan. Acceptance
    requires the registry record `managed-opencode/web/<pid>[-<launch>].json` (OpenChamber
    scopes its registry by runtime; OPENCODE_BARRIER_MANAGED_REGISTRY_DIR
    overrides the directory) to name the
    ACTUAL live launchd Chamber (`ownerPid` == oc_pid) and, where the record
    carries process-birth identity, to match the live Core and Chamber
    lstarts. A missing, malformed, foreign-owned, or stale record refuses.
    This is Chamber-to-Core adoption evidence only; the Core-to-DB owner
    sidecar check (verify_owner_sidecar) stays separate.
    """
    registry_dir = cfg["registry_dir"] or os.path.join(os.path.dirname(cfg["store_path"]), "web")
    # A launch's record is <pid>-<launch>.json; legacy and recovery ones are <pid>.json.
    named = re.compile(rf"{core_pid}(?:-[0-9a-f-]+)?\.json")
    names = sorted(filter(named.fullmatch, os.listdir(registry_dir))) if os.path.isdir(registry_dir) else []
    if not names:
        raise RuntimeError(
            f"{role} pid={core_pid} is adopted (ppid=1) but has no managed-process "
            f"registry record in {registry_dir}; ppid=1 alone does not prove Chamber ownership"
        )
    records = []
    for name in names:
        path = os.path.join(registry_dir, name)
        raw = read_regular_bounded(path, MAX_JSON_BYTES)
        try:
            found = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"managed-process registry record {path} is invalid JSON: {exc}") from exc
        if not isinstance(found, dict):
            raise RuntimeError(f"managed-process registry record {path} is not a JSON object")
        records.append((str(found.get("startedAt") or ""), path, found))
    # The latest registration wins, as in OpenChamber's readManagedProcessOwner.
    _, record_path, record = max(records, key=lambda entry: entry[0])
    rec_pid = record.get("pid")
    if rec_pid is not None and rec_pid != core_pid:
        raise RuntimeError(
            f"managed-process registry record {record_path} pid={rec_pid!r} != {role} pid={core_pid}"
        )
    owner_pid = record.get("ownerPid")
    if not isinstance(owner_pid, int) or isinstance(owner_pid, bool) or owner_pid != oc_pid:
        raise RuntimeError(
            f"managed-process registry record for {role} pid={core_pid} has ownerPid={owner_pid!r}, "
            f"expected the live launchd Chamber pid={oc_pid}"
        )
    core_birth = _registry_birth(record, "startTime", "lstart", "birth")
    if core_birth is not None and core_birth != core_lstart:
        raise RuntimeError(
            f"managed-process registry record for {role} pid={core_pid} has stale process-birth "
            f"identity startTime={core_birth!r} != live lstart={core_lstart!r}"
        )
    owner_birth = _registry_birth(record, "ownerStartTime", "ownerLstart", "ownerBirth")
    if owner_birth is not None:
        oc_proc = ps_single(cfg, oc_pid)
        if oc_proc is None:
            raise RuntimeError(
                f"cannot verify registry owner identity: live Chamber pid={oc_pid} is not running"
            )
        if owner_birth != oc_proc["lstart"]:
            raise RuntimeError(
                f"managed-process registry record for {role} pid={core_pid} has stale owner "
                f"identity ownerStartTime={owner_birth!r} != live Chamber lstart={oc_proc['lstart']!r}"
            )


def verify_owner_sidecar(
    cfg: dict[str, str],
    *,
    core_pid: int,
    core_lstart: str,
    core_url: str,
    host_boot_id: str,
    expected_host: str,
) -> None:
    sidecar = cfg["db_path"] + ".owner.json"
    required = cfg["require_owner_sidecar"] == "1"
    if not os.path.lexists(sidecar):
        if required:
            raise RuntimeError(f"required DB owner sidecar missing: {sidecar}")
        return
    raw = read_regular_bounded(sidecar, MAX_JSON_BYTES)
    try:
        info = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"malformed DB owner sidecar {sidecar}: {exc}") from exc
    if not isinstance(info, dict):
        raise RuntimeError(f"invalid DB owner sidecar {sidecar}: not a JSON object")
    if info.get("pid") != core_pid:
        raise RuntimeError(f"DB owner sidecar pid={info.get('pid')!r} != active Core pid={core_pid}")
    if info.get("host") != expected_host:
        raise RuntimeError(f"DB owner sidecar host={info.get('host')!r} != {expected_host!r}")
    if not isinstance(info.get("token"), str) or not info["token"]:
        raise RuntimeError(f"DB owner sidecar {sidecar} missing non-empty token")
    if info.get("continuity") is not None and info.get("continuity") != "core":
        raise RuntimeError(f"DB owner sidecar continuity={info.get('continuity')!r} != 'core'")
    if required and info.get("continuity") != "core":
        raise RuntimeError(f"DB owner sidecar {sidecar} missing continuity='core'")
    ident = info.get("identity")
    if not isinstance(ident, dict):
        raise RuntimeError(f"DB owner sidecar {sidecar} missing identity object")
    if ident.get("bootId") != host_boot_id:
        raise RuntimeError(
            f"DB owner sidecar bootId={ident.get('bootId')!r} != host bootId={host_boot_id!r}"
        )
    if ident.get("startTime") != core_lstart:
        raise RuntimeError(
            f"DB owner sidecar startTime={ident.get('startTime')!r} != live lstart={core_lstart!r}"
        )
    if "url" in info and info["url"] is not None:
        if info["url"].rstrip("/") != core_url.rstrip("/"):
            raise RuntimeError(f"DB owner sidecar url={info['url']!r} != {core_url!r}")


def verify_selected_core_once(cfg: dict[str, str]) -> dict[str, Any]:
    """Prove the selected expected Core is genuinely healthy, owned, and authenticated.

    Returns scrubbed metadata ONLY (never password or tokens).
    """
    expected_version = cfg["expected_version"]
    expected_executable = cfg["expected_executable"]
    expected_wrapper = cfg["expected_wrapper"]
    if not expected_version:
        raise RuntimeError("OPENCODE_BARRIER_EXPECTED_CORE_VERSION is not set")
    if not expected_executable:
        raise RuntimeError("OPENCODE_BARRIER_EXPECTED_CORE_EXECUTABLE is not set")

    oc_loaded, oc_out = launchctl_print(cfg, CHAMBER_LABEL)
    if not oc_loaded:
        raise RuntimeError(f"{CHAMBER_LABEL} is not loaded")
    oc_running, oc_pid = parse_launchctl_pid_running(oc_out)
    if not oc_running or oc_pid is None:
        raise RuntimeError(f"{CHAMBER_LABEL} is not running")
    chamber_port = parse_nonneg_int("OPENCODE_BARRIER_CHAMBER_PORT", cfg["chamber_port"])
    port_owners = lsof_pids(cfg, ["-nP", "-a", f"-iTCP:{chamber_port}", "-sTCP:LISTEN"])
    if port_owners != {oc_pid}:
        raise RuntimeError(
            f"{CHAMBER_LABEL} pid={oc_pid} does not solely own LISTEN port {chamber_port} (owners={sorted(port_owners)})"
        )
    if cfg["expected_chamber_entry"]:
        oc_proc = ps_single(cfg, oc_pid)
        if oc_proc is None or cfg["expected_chamber_entry"] not in oc_proc["args"]:
            raise RuntimeError(f"{CHAMBER_LABEL} pid={oc_pid} does not match expected chamber entrypoint")

    if expected_wrapper and os.path.lexists(cfg["opencode_link"]):
        if os.path.realpath(cfg["opencode_link"]) != os.path.realpath(expected_wrapper):
            raise RuntimeError(
                f"deploy link {cfg['opencode_link']} resolves to {os.path.realpath(cfg['opencode_link'])}, "
                f"expected {os.path.realpath(expected_wrapper)}"
            )

    raw_store = read_regular_bounded(cfg["store_path"], MAX_JSON_BYTES)
    try:
        store = json.loads(raw_store)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"managed store {cfg['store_path']} is invalid JSON: {exc}") from exc
    if not isinstance(store, dict) or store.get("schema_version") != 2 or not isinstance(store.get("generations"), list):
        raise RuntimeError(f"managed store {cfg['store_path']} must be schema_version=2 with generations[]")

    active_gens = [g for g in store["generations"] if isinstance(g, dict) and g.get("state") == "active"]
    starting_gens = [g for g in store["generations"] if isinstance(g, dict) and g.get("state") == "starting"]
    if len(active_gens) != 1 or starting_gens:
        raise RuntimeError(
            f"managed store must have exactly 1 active generation and 0 starting generations "
            f"(active={len(active_gens)}, starting={len(starting_gens)})"
        )
    gen = active_gens[0]
    core_pid = gen.get("pid")
    core_port = gen.get("port")
    core_binary = gen.get("binary")
    core_args = gen.get("args", [])
    core_password = gen.get("password")  # strictly in RAM; never logged or returned

    if not isinstance(core_pid, int) or isinstance(core_pid, bool) or core_pid <= 0:
        raise RuntimeError(f"invalid Core PID in managed store: {core_pid!r}")
    if not isinstance(core_port, int) or isinstance(core_port, bool) or not (1 <= core_port <= 65535):
        raise RuntimeError(f"invalid Core port in managed store: {core_port!r}")
    if not isinstance(core_binary, str) or not core_binary:
        raise RuntimeError("missing Core binary in managed store")
    if not isinstance(core_args, list) or not all(isinstance(x, str) for x in core_args):
        raise RuntimeError("invalid Core args in managed store")
    if not isinstance(core_password, str) or not core_password or any(c in core_password for c in "\x00\r\n"):
        raise RuntimeError("missing or invalid Core password in managed store")

    if not binary_matches_expected(core_binary, expected_wrapper, expected_executable):
        raise RuntimeError(
            f"active Core binary {core_binary!r} does not match selected build "
            f"(expected wrapper={expected_wrapper!r} or executable={expected_executable!r})"
        )

    proc = ps_single(cfg, core_pid)
    if proc is None:
        raise RuntimeError(f"active Core pid={core_pid} is not running")
    my_uid = effective_uid(cfg)
    if proc["uid"] != my_uid:
        raise RuntimeError(f"active Core pid={core_pid} uid={proc['uid']} != expected uid={my_uid}")
    if proc["ppid"] == 1:
        verify_adopted_core_registry(
            cfg, core_pid=core_pid, core_lstart=proc["lstart"], oc_pid=oc_pid, role="active Core"
        )
    elif proc["ppid"] != oc_pid:
        raise RuntimeError(
            f"active Core pid={core_pid} ppid={proc['ppid']} is neither OpenChamber pid={oc_pid} nor adopted pid=1"
        )
    if not LSTART_RE.match(proc["lstart"]):
        raise RuntimeError(f"active Core pid={core_pid} has invalid lstart={proc['lstart']!r}")
    if not is_allowed_core_holder(proc["args"]):
        raise RuntimeError(f"active Core pid={core_pid} args do not match managed 'opencode serve'")
    if not re.search(rf"(?:^|\s)--port(?:=|\s+){core_port}(?:\s|$)", proc["args"]):
        raise RuntimeError(f"active Core pid={core_pid} args do not name --port {core_port}")
    if not prove_expected_executable(cfg, core_pid, proc["args"], expected_executable, expected_wrapper):
        raise RuntimeError(
            f"active Core pid={core_pid} executable does not match selected build {expected_executable!r}"
        )

    core_listeners = lsof_pids(cfg, ["-nP", "-a", "-p", str(core_pid), f"-iTCP:{core_port}", "-sTCP:LISTEN"])
    if core_listeners != {core_pid}:
        raise RuntimeError(
            f"active Core pid={core_pid} does not own TCP LISTEN on port {core_port} (owners={sorted(core_listeners)})"
        )

    if not os.path.isfile(cfg["db_path"]):
        raise RuntimeError(f"live database missing: {cfg['db_path']}")
    holders = db_holder_pids(cfg)
    # Normal guarded post-health DB-holder contract (distinct from controlled
    # cold literal-zero cutover and all-switch timed-job pause, both unchanged):
    # - The NEW selected active Core MUST actually hold the DB.
    # - Any additional DB holder is permitted ONLY when it matches exactly one
    #   managed-store generation with state=="draining" and matches live PID,
    #   UID, managed `opencode serve` (not --service), recorded port, and
    #   Chamber ancestry/adoption. Unknown holders always refuse.
    if core_pid not in holders:
        raise RuntimeError(
            f"active selected Core pid={core_pid} is not holding the live DB (holders={sorted(holders)})"
        )
    extra_holders = sorted(holders - {core_pid})
    verified_draining_pids: list[int] = []
    if extra_holders:
        draining_by_pid: dict[int, list[dict[str, Any]]] = {}
        for g in store["generations"]:
            if isinstance(g, dict) and g.get("state") == "draining":
                g_pid = g.get("pid")
                if isinstance(g_pid, int) and not isinstance(g_pid, bool) and g_pid > 0:
                    draining_by_pid.setdefault(g_pid, []).append(g)
        for extra_pid in extra_holders:
            matches = draining_by_pid.get(extra_pid, [])
            if len(matches) != 1:
                raise RuntimeError(
                    f"DB has unauthorized extra holder pid={extra_pid} "
                    f"(expected exactly 1 state=draining store generation, found {len(matches)}; holders={sorted(holders)})"
                )
            d_gen = matches[0]
            d_port = d_gen.get("port")
            if not isinstance(d_port, int) or isinstance(d_port, bool) or not (1 <= d_port <= 65535):
                raise RuntimeError(f"draining generation pid={extra_pid} has invalid recorded port={d_port!r}")
            d_proc = ps_single(cfg, extra_pid)
            if d_proc is None:
                raise RuntimeError(f"draining DB holder pid={extra_pid} vanished during inspection")
            if d_proc["uid"] != my_uid:
                raise RuntimeError(
                    f"draining DB holder pid={extra_pid} uid={d_proc['uid']} != expected uid={my_uid}"
                )
            if d_proc["ppid"] == 1:
                verify_adopted_core_registry(
                    cfg,
                    core_pid=extra_pid,
                    core_lstart=d_proc["lstart"],
                    oc_pid=oc_pid,
                    role="draining DB holder",
                )
            elif d_proc["ppid"] != oc_pid:
                raise RuntimeError(
                    f"draining DB holder pid={extra_pid} ppid={d_proc['ppid']} is neither OpenChamber pid={oc_pid} nor adopted pid=1"
                )
            if not is_allowed_core_holder(d_proc["args"]):
                raise RuntimeError(
                    f"draining DB holder pid={extra_pid} does not match managed 'opencode serve' (not --service)"
                )
            if not re.search(rf"(?:^|\s)--port(?:=|\s+){d_port}(?:\s|$)", d_proc["args"]):
                raise RuntimeError(
                    f"draining DB holder pid={extra_pid} live command does not match recorded --port {d_port}"
                )
            verified_draining_pids.append(extra_pid)

    core_url = derive_loopback_url(core_args, core_port)
    host_boot_id = read_host_boot_id(cfg)
    verify_owner_sidecar(
        cfg,
        core_pid=core_pid,
        core_lstart=proc["lstart"],
        core_url=core_url,
        host_boot_id=host_boot_id,
        expected_host=effective_hostname(cfg),
    )

    unauth_status, _ = http_get_info(core_url, None)
    if unauth_status != 401:
        raise RuntimeError(
            f"unauthenticated GET {core_url}/api/info returned HTTP {unauth_status}, expected 401"
        )
    auth_status, info = http_get_info(core_url, core_password)
    if auth_status != 200 or info is None:
        raise RuntimeError(f"authenticated GET {core_url}/api/info returned HTTP {auth_status}, expected 200")
    if info.get("pid") != core_pid:
        raise RuntimeError(f"authenticated /api/info pid={info.get('pid')!r} != active Core pid={core_pid}")
    if info.get("version") != expected_version:
        raise RuntimeError(
            f"authenticated /api/info version={info.get('version')!r} != expected version={expected_version!r}"
        )

    return {
        "oc_pid": oc_pid,
        "core_pid": core_pid,
        "core_port": core_port,
        "core_lstart": proc["lstart"],
        "core_version": info["version"],
        "generation_id": gen.get("generation_id"),
        "draining_pids": verified_draining_pids,
    }


def wait_for_selected_core(cfg: dict[str, str], wait_seconds: int) -> dict[str, Any]:
    deadline = time.monotonic() + wait_seconds
    last_err = "unknown"
    while True:
        try:
            return verify_selected_core_once(cfg)
        except Exception as exc:
            last_err = str(exc)
            if time.monotonic() >= deadline:
                raise RuntimeError(
                    f"selected Core failed health/identity proof after {wait_seconds}s: {last_err}"
                ) from None
            time.sleep(0.25)


def deferral_marker_present(cfg: dict[str, str]) -> str | None:
    ctl = cfg["deploy_control_dir"]
    for name in ("defer-next-activation", "deferred-activation"):
        p = os.path.join(ctl, name)
        if os.path.lexists(p):
            return p
    return None


def ensure_canonical_plist_installed(cfg: dict[str, str], label: str) -> str:
    dest_dir = cfg["launch_agents_dir"]
    dest = os.path.join(dest_dir, f"{label}.plist")
    bundle = cfg["plist_bundle"]
    canonical = os.path.join(bundle, "plists", f"{label}.plist") if bundle else ""
    if canonical and os.path.isfile(canonical):
        os.makedirs(dest_dir, exist_ok=True)
        need_copy = (
            os.path.islink(dest)
            or not os.path.isfile(dest)
            or Path(dest).read_bytes() != Path(canonical).read_bytes()
        )
        if need_copy:
            if os.path.islink(dest):
                os.unlink(dest)
            fd, tmp = tempfile.mkstemp(prefix=f".{label}.plist.", dir=dest_dir)
            try:
                os.fchmod(fd, 0o644)
                data = Path(canonical).read_bytes()
                written = 0
                while written < len(data):
                    written += os.write(fd, data[written:])
                os.fsync(fd)
                os.close(fd)
                fd = -1
                os.replace(tmp, dest)
            except Exception:
                if fd >= 0:
                    try:
                        os.close(fd)
                    except OSError:
                        pass
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
                raise
    if not os.path.isfile(dest) or os.path.islink(dest):
        raise RuntimeError(
            f"cannot restore {label}: plist {dest} missing and no canonical bundle copy at {canonical!r}"
        )
    return dest


def cmd_verify_core(cfg: dict[str, str], argv: list[str]) -> int:
    wait_seconds = 0
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            usage()
            return 0
        elif a == "--wait-seconds":
            if i + 1 >= len(argv):
                die("--wait-seconds needs a value", 2)
            wait_seconds = parse_nonneg_int("--wait-seconds", argv[i + 1])
            i += 2
        else:
            die(f"verify-core: unknown argument: {a}", 2)
    try:
        proof = wait_for_selected_core(cfg, wait_seconds)
    except Exception as exc:
        die(str(exc))
    say(
        f"core healthy: pid={proof['core_pid']} port={proof['core_port']} "
        f"version={proof['core_version']} oc_pid={proof['oc_pid']} gen={proof['generation_id']}"
    )
    return 0


def cmd_resume(cfg: dict[str, str], argv: list[str]) -> int:
    tx_id: str | None = None
    wait_seconds = 60
    skip_if_deferred = False
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            usage()
            return 0
        elif a == "--tx-id":
            if i + 1 >= len(argv):
                die("--tx-id needs a value", 2)
            tx_id = argv[i + 1]
            if not TX_ID_RE.match(tx_id):
                die(f"invalid --tx-id: {tx_id!r}", 2)
            i += 2
        elif a == "--wait-seconds":
            if i + 1 >= len(argv):
                die("--wait-seconds needs a value", 2)
            wait_seconds = parse_nonneg_int("--wait-seconds", argv[i + 1])
            i += 2
        elif a == "--skip-if-deferred":
            skip_if_deferred = True
            i += 1
        else:
            die(f"resume: unknown argument: {a}", 2)

    state_dir = cfg["barrier_state"]
    marker_path = os.path.join(state_dir, "PAUSED")
    lock_timeout = parse_nonneg_int("OPENCODE_BARRIER_LOCK_TIMEOUT_S", cfg["lock_timeout"])

    with barrier_lock(state_dir, lock_timeout):
        if not os.path.lexists(marker_path):
            say("not paused; nothing to resume")
            return 0
        try:
            marker = read_and_validate_marker(marker_path)
        except Exception as exc:
            die(f"refusing resume with invalid pause marker: {exc}")
        if tx_id is not None and marker["tx_id"] != tx_id:
            die(
                f"resume tx_id mismatch: marker has {marker['tx_id']}, requested {tx_id}; "
                f"leaving backup jobs paused"
            )

        defer_found = deferral_marker_present(cfg)
        if defer_found is not None:
            if skip_if_deferred:
                say(
                    f"deferred activation barrier {defer_found} is present; "
                    f"leaving backup jobs paused (tx_id={marker['tx_id']}) until explicit verified resume"
                )
                return 0
            die(
                f"refusing explicit resume while deferred activation barrier {defer_found} is present; "
                f"complete Core startup and clear deferral barrier first"
            )

        try:
            proof = wait_for_selected_core(cfg, wait_seconds)
        except Exception as exc:
            die(f"keeping backup jobs paused (marker retained at {marker_path}): {exc}")

        say(
            f"verified selected Core healthy: pid={proof['core_pid']} port={proof['core_port']} "
            f"version={proof['core_version']} oc_pid={proof['oc_pid']} gen={proof['generation_id']}"
        )

        disabled_now = launchctl_disabled_map(cfg)
        restored: list[str] = []
        already_loaded: list[str] = []
        kept_disabled: list[str] = []
        failed: list[str] = []

        for label in MANAGED_LABELS:
            job_rec = marker["jobs"][label]
            intended = bool(job_rec["intended_enabled"])
            if not intended or disabled_now.get(label, False):
                # Enforce disabled/unloaded state BEFORE clearing PAUSED:
                # nix-darwin `load -w` may have reloaded/re-enabled an intentionally
                # disabled job during activation while the wrapper held it paused.
                try:
                    loaded, _ = launchctl_print(cfg, label)
                    if loaded:
                        launchctl_bootout(cfg, label)
                    if not disabled_now.get(label, False):
                        launchctl_disable(cfg, label)
                    still_loaded, _ = launchctl_print(cfg, label)
                    if still_loaded:
                        raise RuntimeError(f"disabled job {label} remained loaded after bootout")
                    kept_disabled.append(label)
                except Exception as exc:
                    failed.append(f"{label} (keep-disabled): {exc}")
                continue
            try:
                plist = ensure_canonical_plist_installed(cfg, label)
                loaded, _ = launchctl_print(cfg, label)
                if loaded:
                    already_loaded.append(label)
                else:
                    launchctl_bootstrap(cfg, plist)
                    now_loaded, _ = launchctl_print(cfg, label)
                    if not now_loaded:
                        raise RuntimeError(f"{label} still not loaded after bootstrap")
                    restored.append(label)
            except Exception as exc:
                failed.append(f"{label}: {exc}")

        if failed:
            die(
                f"job restoration failed (marker RETAINED at {marker_path}; "
                f"restored={restored}, already_loaded={already_loaded}, "
                f"kept_disabled={kept_disabled}, failed={failed})"
            )

        try:
            proof2 = verify_selected_core_once(cfg)
            if (
                proof2["core_pid"] != proof["core_pid"]
                or proof2["core_lstart"] != proof["core_lstart"]
                or proof2["core_version"] != proof["core_version"]
            ):
                raise RuntimeError(
                    f"Core identity changed during job restoration "
                    f"(before=pid {proof['core_pid']}, after=pid {proof2['core_pid']})"
                )
        except Exception as exc:
            die(
                f"Core failed post-registration stability re-check (marker RETAINED at {marker_path}; "
                f"restored={restored}, already_loaded={already_loaded}): {exc}"
            )

        os.unlink(marker_path)
        say(
            f"resumed backup/guard jobs and cleared pause marker (tx_id={marker['tx_id']}, "
            f"restored={restored}, already_loaded={already_loaded}, kept_disabled={kept_disabled})"
        )

        gw = MANAGED_LABELS[0]
        if gw in restored or gw in already_loaded:
            domain = f"gui/{effective_uid(cfg)}"
            ks = run_cmd([cfg["launchctl"], "kickstart", f"{domain}/{gw}"])
            if ks.returncode != 0:
                say(f"note: prompt kickstart of {gw} returned rc={ks.returncode} (non-fatal)")
        return 0


def cmd_status(cfg: dict[str, str], argv: list[str]) -> int:
    if argv:
        if argv == ["-h"] or argv == ["--help"]:
            usage()
            return 0
        die(f"status: unexpected argument: {argv[0]}", 2)
    state_dir = cfg["barrier_state"]
    marker_path = os.path.join(state_dir, "PAUSED")
    if os.path.lexists(marker_path):
        try:
            m = read_and_validate_marker(marker_path)
            print(f"barrier: PAUSED (tx_id={m['tx_id']} source={m.get('source')} count={m.get('pause_count')})")
        except Exception as exc:
            print(f"barrier: INVALID/FAIL-CLOSED ({exc})")
            return 1
    else:
        print("barrier: active (not paused)")
    for label in MANAGED_LABELS:
        try:
            loaded, _ = launchctl_print(cfg, label)
            print(f"  {label}: {'loaded' if loaded else 'unloaded'}")
        except Exception as exc:
            print(f"  {label}: error ({exc})")
    return 0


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
    cfg = cfg_env()
    if sub == "pause":
        return cmd_pause(cfg, rest)
    if sub == "resume":
        return cmd_resume(cfg, rest)
    if sub == "verify-core":
        return cmd_verify_core(cfg, rest)
    if sub == "status":
        return cmd_status(cfg, rest)
    die(f"unknown subcommand: {sub}", 2)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
