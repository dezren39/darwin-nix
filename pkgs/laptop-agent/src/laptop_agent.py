#!/usr/bin/env python3
"""laptop-agent daemon — resident execution agent on Drew's laptop.

Design: developing-today/code#5343. Single file, Python stdlib only.
Binds the tailnet interface only; every request needs the X-Agent-Token
header (token in ~/.config/laptop-agent/token, mode 600). Startup fails
closed when that token is missing, empty, or whitespace-only.

API (JSON):
  GET  /health                    -> {ok, uptime_s, jobs, load1}
  POST /exec   {cmds:[{cwd, argv|shell}], timeout_s?}
                                  -> {results:[{exit, stdout, stderr,
                                      duration_ms, truncated}]}
  POST /jobs   {cwd, argv|shell, env?} -> {job_id}
  GET  /jobs                      -> {jobs:[{job_id, state, exit, ...}]}
  GET  /jobs/<id>?out_off&err_off -> {state, exit, stdout, stderr,
                                      out_next, err_next, duration_ms}
  POST /jobs/<id>/kill            -> {ok, state}

Job stdout/stderr spool to ~/.local/state/laptop-agent/jobs/<id>/ so a
daemon restart does not lose results: job metadata is persisted next to
the output and the index is rebuilt on startup. Finished jobs reaped
after 24h, spool directory included.
"""
import base64
import binascii
import codecs
import hashlib
import hmac
import json
import math
import os
import secrets
import stat as statmod
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse, parse_qs


def _parse_startup_int(name, raw, requirement, minimum, maximum=None):
    """Validate an integer startup env var, or exit 3 naming it (#1510).

    A bare int() at import crashed with a raw ValueError traceback for
    typos, and out-of-range values either tracebacked later at bind
    (PORT=99999), silently bound an ephemeral port (PORT=0), or started
    a healthy-looking daemon that could never run work (SLOTS=0).
    Fail at startup instead, in the read_token house style.
    """
    try:
        value = int(raw)
    except (TypeError, ValueError):
        value = None
    if (value is None or value < minimum
            or (maximum is not None and value > maximum)):
        print(f"laptop-agent: invalid {name}={raw!r}: {requirement}",
              file=sys.stderr, flush=True)
        sys.exit(3)
    return value


BIND_HOST = os.environ.get("LAPTOP_AGENT_HOST", "100.99.113.103")
BIND_PORT = _parse_startup_int(
    "LAPTOP_AGENT_PORT", os.environ.get("LAPTOP_AGENT_PORT", "4799"),
    "must be an integer 1-65535", 1, 65535)
# Absolute interpreter for `shell` requests: NixOS has no /bin/bash, and
# the package wrapper sets this to the store path.
BASH = os.environ.get("LAPTOP_AGENT_BASH", "/bin/bash")
TOKEN_FILE = Path(os.environ.get(
    "LAPTOP_AGENT_TOKEN_FILE", Path.home() / ".config/laptop-agent/token"))
STATE_DIR = Path(os.environ.get(
    "LAPTOP_AGENT_STATE", Path.home() / ".local/state/laptop-agent"))
MAX_OUT = 1 << 20            # per-stream capture cap for /exec (tail kept)
MAX_BODY = 1 << 20           # request body cap for /exec and /jobs
# Spool meta.json read cap (#2094): load_persisted_jobs() reads each
# persisted job's meta.json at startup. The daemon's own metas are a
# few hundred bytes; an uncapped read_text() let one oversized spool
# file spike daemon memory before any validation could run. Reads
# are capped at this many bytes (plus one, to detect overflow) and
# anything larger is skipped with a logged reason.
MAX_META = 1 << 20
_META_WRITE_ATTEMPTS = 3     # bounded retries for a meta.json write (#2037)
_META_WRITE_RETRY_DELAY_S = 0.1  # pause between meta.json write attempts
MAX_FILE_CHUNK = 2 * 1024 * 1024
MAX_FILE_BODY = 3 * 1024 * 1024  # one base64-encoded 2 MiB /files/write chunk
EXEC_TIMEOUT_DEFAULT = 120
EXEC_TIMEOUT_MAX = 600
# Batch bounds (#1842): MAX_EXEC_COMMANDS caps how many commands one
# POST /exec request may carry, and the batch as a whole shares the
# request's timeout_s budget as an aggregate deadline — run_batch hands
# each command only the time remaining, so one admitted batch can hold
# its SEMA slot for at most EXEC_TIMEOUT_MAX seconds in total, no
# matter how many commands it contains. Oversized batches are rejected
# with 400 before any slot is acquired or command is launched.
MAX_EXEC_COMMANDS = 100
JOB_TTL_S = 24 * 3600
REAP_INTERVAL_S = 3600       # background reaper cadence (#1504)
KILL_GRACE_S = 5
# After an /exec leader exits, its process group gets this long to drain
# on its own before the survivors are terminated (#2525).
GROUP_DRAIN_GRACE_S = 1
# Slot semantics (#1545): LAPTOP_AGENT_SLOTS is ONE shared pool for all
# work the daemon runs, not a per-route cap. POST /exec acquires a slot
# for the duration of the call; POST /jobs acquires a slot before
# spawning and holds it for the job's whole lifetime (the watch thread
# releases it when the process exits, including after a kill). Both
# routes wait up to 5s for a slot and then return 503 {"error": "busy"}:
# submissions are never queued indefinitely and never spawn past the cap.
# #2820: maxima as well as minima. An oversized SLOTS value removes the
# shared-pool bound, and an oversized timeout either overflows
# socket.settimeout() or pins handler threads effectively forever --
# the failures the deadlines exist to prevent. 1024 slots / 1h deadlines
# are far past any real configuration.
SEMA = threading.Semaphore(_parse_startup_int(
    "LAPTOP_AGENT_SLOTS", os.environ.get("LAPTOP_AGENT_SLOTS", "32"),
    "must be an integer 1-1024", 1, 1024))
STARTED = time.time()
# Header-read deadline (#2067): ThreadingHTTPServer hands each
# accepted connection to a handler thread, and BaseHTTPRequestHandler
# reads the request line and headers before any Handler route code
# runs -- with a blocking socket, a client that sends a partial
# request line or header and then goes silent pins that thread
# forever, before auth, the slot semaphore, or the MAX_BODY cap can
# apply. The socket therefore carries this read deadline from the
# start of each request until its headers are parsed (armed in
# Handler.handle_one_request, cleared in Handler.parse_request); on
# expiry the read raises, the connection closes, and the thread is
# released. Body reads after the headers carry their own deadline
# (BODY_TIMEOUT_S below, #2291); their size is already capped
# (#1521). 30s is generous
# for the real clients, which send headers immediately, and short
# enough that stalled connections cannot accumulate threads.
HEADER_TIMEOUT_S = _parse_startup_int(
    "LAPTOP_AGENT_HEADER_TIMEOUT_S",
    os.environ.get("LAPTOP_AGENT_HEADER_TIMEOUT_S", "30"),
    "must be an integer 1-3600", 1, 3600)

# Response-write deadline (#2309): parse_request restores a blocking
# socket once the headers are in, and _send then wrote the whole body
# with one bare wfile.write -- a client that sends a valid request and
# then stops reading pins its handler thread inside that write
# forever (responses reach ~2 MiB; ThreadingHTTPServer threads are
# unbounded, and the /exec SEMA slot is already released, so no other
# deadline or cap applies). _send therefore writes in chunks under a
# monotonic deadline of this many seconds; on expiry the write raises
# TimeoutError, Handler.handle drops the connection, and the thread
# is released. 30s matches the header deadline: generous for real
# clients, which read responses promptly.
WRITE_TIMEOUT_S = _parse_startup_int(
    "LAPTOP_AGENT_WRITE_TIMEOUT_S",
    os.environ.get("LAPTOP_AGENT_WRITE_TIMEOUT_S", "30"),
    "must be an integer 1-3600", 1, 3600)

# Body-read deadline (#2291): the header deadline above stops at the
# headers, so a client that sends complete headers fast and then
# trickles the body would pin its handler thread indefinitely --
# body size is capped (#1521) but nothing bounded body read TIME,
# and ThreadingHTTPServer spawns an unbounded thread per
# connection. _read_body_bytes therefore reads every body (parsed
# or drained) under a total deadline of this many seconds; on
# expiry the read fails as a FramingError, the caller answers
# 400 + Connection: close (the framing contract), and the thread
# is released. The socket is restored to blocking once the body
# is in, so long-running /exec responses are not cut by it.
BODY_TIMEOUT_S = _parse_startup_int(
    "LAPTOP_AGENT_BODY_TIMEOUT_S",
    os.environ.get("LAPTOP_AGENT_BODY_TIMEOUT_S", "30"),
    "must be an integer 1-3600", 1, 3600)

JOBS = {}                    # job_id -> dict
JOBS_LOCK = threading.Lock()
FILES_LOCK = threading.Lock()
# temp path -> requested destination mode, recorded at /files/begin and
# applied only at /files/commit after the hash verifies. The client sends
# the mode at begin (a resumed transfer re-issues begin, which refreshes
# the entry); commit may also carry the mode directly, which wins. The
# temp itself stays owner-readable/writable for the whole transfer so a
# restrictive destination mode (e.g. 0444) cannot make /files/write or
# the commit hash check fail with PermissionError.
FILE_MODES = {}
# temp path -> size declared at /files/begin (darwin-nix#2509). The
# declared size is an integrity bound, not metadata: /files/write must
# not extend a temp past it and /files/commit must reject a temp whose
# verified byte count differs from it. A resumed transfer re-issues
# begin, which refreshes the entry. Transfers begun before this record
# existed (no entry) keep the legacy hash-only behaviour.
FILE_SIZES = {}


def file_temp_path(path, sha256):
    """Return the deterministic sibling temp used by fleet-proxy files v1."""
    if not isinstance(path, str) or not path or "\x00" in path:
        raise ValueError("path must be a non-empty string without NUL")
    if (not isinstance(sha256, str) or len(sha256) != 64
            or any(c not in "0123456789abcdef" for c in sha256)):
        raise ValueError("sha256 must be 64 lowercase hex characters")
    target = Path(path)
    if not target.name:
        raise ValueError("path must name a file")
    return target.with_name(f".{target.name}.fleet-part-{sha256[:12]}")


def file_mode(body):
    mode = body.get("mode")
    if mode is not None and (isinstance(mode, bool)
                             or not isinstance(mode, int)
                             or mode < 0 or mode > 0o7777):
        raise ValueError("mode must be an integer from 0 to 4095")
    return mode


def file_int(body, name, maximum=None):
    value = body.get(name)
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise ValueError(f"{name} must be a non-negative integer")
    if maximum is not None and value > maximum:
        raise ValueError(f"{name} exceeds maximum {maximum}")
    return value


def read_token(path: Path) -> str:
    """Return the agent token, or exit non-zero before binding a listener.

    An empty file previously left TOKEN == "" so a request without the
    header (also "") authenticated successfully (codex P1 on PR #1459).
    """
    try:
        token = path.read_text().strip()
    except OSError as e:
        print(f"laptop-agent: cannot read token file {path}: {e}",
              file=sys.stderr, flush=True)
        sys.exit(3)
    if not token:
        print(f"laptop-agent: token file {path} is empty; refusing to start",
              file=sys.stderr, flush=True)
        sys.exit(3)
    return token


TOKEN = read_token(TOKEN_FILE)


def tail_file(path: Path, cap: int = MAX_OUT):
    """Return the last `cap` bytes of a spool file and whether it was cut.

    Never reads the whole file into memory, so a noisy command cannot
    exhaust the daemon.
    """
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            start = max(0, size - cap)
            f.seek(start)
            data = f.read(cap)
        return data, start > 0
    except OSError:
        return b"", False


def _kill_group(pid: int, sig: int):
    try:
        os.killpg(pid, sig)
    except OSError:
        pass


def _group_alive(pid: int) -> bool:
    try:
        os.killpg(pid, 0)
        return True
    except OSError:
        return False


def terminate_group(pid: int):
    """SIGTERM the group, then SIGKILL it if anything still lives.

    The group is checked independently of the leader: the leader can exit
    while a SIGTERM-ignoring child keeps running (codex finding on PR
    #1459), so the second phase must not be keyed on the leader's poll().
    """
    _kill_group(pid, signal.SIGTERM)
    deadline = time.time() + KILL_GRACE_S
    while time.time() < deadline:
        if not _group_alive(pid):
            return
        time.sleep(0.1)
    if _group_alive(pid):
        _kill_group(pid, signal.SIGKILL)


def run_one(spec, timeout_s):
    if not isinstance(spec, dict):
        raise ValueError("command spec must be an object")
    cwd = spec.get("cwd") or str(Path.home())
    if spec.get("env") is not None and not isinstance(spec.get("env"), dict):
        raise ValueError("command env must be an object")
    env = dict(os.environ)
    env.update(spec.get("env") or {})
    if spec.get("shell") is not None:
        argv = [BASH, "-lc", spec["shell"]]
    elif isinstance(spec.get("argv"), (list, tuple)) and spec["argv"]:
        argv = list(spec["argv"])
    else:
        raise ValueError("command spec requires 'argv' or 'shell'")
    t0 = time.time()
    try:
        tmpdir = Path(tempfile.mkdtemp(prefix="exec-",
                                       dir=str(STATE_DIR / "exec")))
    except OSError as e:  # spool dir uncreatable: ENOSPC, EMFILE, EACCES, ...
        # Issue #1923: same per-command error shape as the Popen failure
        # below, so the batch still gets a JSON response and results of
        # commands that already ran are not discarded.
        return {"exit": None, "error": f"{type(e).__name__}: {e}",
                "stdout": "", "stderr": "",
                "duration_ms": int((time.time() - t0) * 1000),
                "truncated": False}
    out_path, err_path = tmpdir / "stdout", tmpdir / "stderr"
    try:
        with open(out_path, "wb") as out_f, open(err_path, "wb") as err_f:
            try:
                p = subprocess.Popen(argv, cwd=cwd, env=env,
                                     stdout=out_f, stderr=err_f,
                                     start_new_session=True)
            except Exception as e:  # cwd missing, argv[0] missing, ...
                return {"exit": None, "error": f"{type(e).__name__}: {e}",
                        "stdout": "", "stderr": "",
                        "duration_ms": int((time.time() - t0) * 1000),
                        "truncated": False}
            timed_out = False
            descendants_terminated = False
            try:
                p.wait(timeout=timeout_s)
            except subprocess.TimeoutExpired:
                timed_out = True
                terminate_group(p.pid)
                try:
                    p.wait(timeout=KILL_GRACE_S)
                except subprocess.TimeoutExpired:
                    pass
            if not timed_out and _group_alive(p.pid):
                # Issue #2525: the leader exited but background
                # descendants still hold the process group. Completion
                # is a whole-group property: give the group a brief
                # drain grace, then terminate whatever survives and
                # report the cleanup instead of an ordinary success, so
                # no descendant outlives a completed /exec. (Long-running
                # work belongs on /jobs; there is no detached opt-in.)
                drain_deadline = time.time() + GROUP_DRAIN_GRACE_S
                while time.time() < drain_deadline and _group_alive(p.pid):
                    time.sleep(0.05)
                if _group_alive(p.pid):
                    descendants_terminated = True
                    terminate_group(p.pid)
        out, out_tr = tail_file(out_path)
        err, err_tr = tail_file(err_path)
        result = {"exit": None if (timed_out or descendants_terminated)
                  else p.returncode,
                  "stdout": out.decode("utf-8", "replace"),
                  "stderr": err.decode("utf-8", "replace"),
                  "duration_ms": int((time.time() - t0) * 1000),
                  "truncated": out_tr or err_tr}
        if timed_out:
            result["timeout"] = True
        if descendants_terminated:
            result["descendants_terminated"] = True
            result["error"] = ("process group still running after leader "
                               "exit; descendants terminated")
        return result
    except OSError as e:  # spool-file setup failed after mkdtemp (#1923)
        return {"exit": None, "error": f"{type(e).__name__}: {e}",
                "stdout": "", "stderr": "",
                "duration_ms": int((time.time() - t0) * 1000),
                "truncated": False}
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


def run_batch(cmds, timeout_s):
    """Run one POST /exec batch under an aggregate deadline (#1842).

    The batch shares a single budget of timeout_s seconds (the caller
    has already clamped it to EXEC_TIMEOUT_MAX). Each command receives
    only the time remaining when it starts; once the deadline is spent,
    the remaining commands are not launched at all and are reported
    with a "batch deadline exceeded" timeout result, so the caller can
    tell exactly where the batch was cut.
    """
    deadline = time.monotonic() + timeout_s
    results = []
    for c in cmds:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            results.append({"exit": None,
                            "error": "batch deadline exceeded",
                            "stdout": "", "stderr": "",
                            "duration_ms": 0, "truncated": False,
                            "timeout": True})
            continue
        results.append(run_one(c, remaining))
    return results


def _jobs_root():
    state_root = STATE_DIR.resolve()
    jobs_root = (STATE_DIR / "jobs").resolve()
    if jobs_root.parent != state_root:
        raise ValueError("laptop-agent jobs directory escapes state directory")
    return jobs_root


def job_dir(job_id):
    if (not isinstance(job_id, str) or not job_id or job_id in (".", "..")
            or "/" in job_id or "\\" in job_id):
        raise ValueError("invalid laptop-agent job id")
    base = _jobs_root()
    d = base / job_id
    if d.is_symlink():
        raise ValueError("laptop-agent job directory is a symlink")
    try:
        resolved = d.resolve()
    except (OSError, RuntimeError) as e:
        raise ValueError(
            "cannot safely resolve laptop-agent job directory") from e
    if resolved.parent != base:
        raise ValueError("laptop-agent job directory escapes jobs directory")
    return resolved


def _write_meta(job):
    meta = {"id": job["id"], "cwd": job["cwd"], "cmd": job["cmd_repr"],
            "started_at": job["started_at"], "ended_at": job["ended_at"],
            "exit": job["exit"], "state": job["state"],
            "interrupted": job.get("interrupted", False)}
    try:
        d = job_dir(job["id"])
    except (RuntimeError, ValueError) as e:
        # A spool swapped for a symlink after load (#1575): job_dir()
        # raises ValueError, which must stay contained here exactly as
        # an OSError is -- job_state() calls this from both serializers,
        # so a leak would poison every read of the job. One stderr line
        # naming the job, as in the loader/reaper skip contract.
        print(f"laptop-agent: cannot write meta for job "
              f"{job['id']}: {e}", file=sys.stderr, flush=True)
        return
    # Issue #2037: the meta.json write used to swallow every OSError
    # silently, so a failed final (done) write left the last
    # successful state -- "running" -- on disk, and the job restored
    # after restart as interrupted with exit null. Retry a bounded
    # number of times (a transient ENOSPC/permission blip must not
    # lose the final state), then report the failure with one stderr
    # line naming the job, exactly like the job_dir branch above.
    # The restore contract (#1578) is unchanged: a persisted
    # "running" entry still restores as interrupted, so the retry is
    # what keeps a finished job from being presented that way.
    last_error = None
    for _attempt in range(_META_WRITE_ATTEMPTS):
        try:
            d.mkdir(parents=True, exist_ok=True)
            tmp = d / "meta.json.tmp"
            tmp.write_text(json.dumps(meta))
            os.replace(tmp, d / "meta.json")
            return
        except OSError as e:
            last_error = e
            if _attempt + 1 < _META_WRITE_ATTEMPTS:
                time.sleep(_META_WRITE_RETRY_DELAY_S)
    print(f"laptop-agent: cannot write meta for job "
          f"{job['id']}: {last_error}", file=sys.stderr, flush=True)


# Restore contract (design #1578, phase 1 -- issue #1579): the
# writer is the schema. _write_meta() writes exactly the eight
# fields in RESTORE_FIELD_TABLE; load_persisted_jobs() restores a
# persisted entry only through _restore_persisted_job(), driven by
# this table: for each field -- the shape the writer produces, the
# default when the field is missing/null, and the disposition when
# a present value violates the shape. Missing/null takes the named
# default; a present-but-malformed value is never laundered through
# a default -- the whole entry is skipped, one stderr line naming
# the directory and the field/reason, the spool left on disk
# untouched, and healthy siblings still restore (the fleet's
# established skip contract, stated once here instead of being
# restated in every per-field guard block).
#
# The exit/cwd/cmd rows originally recorded the writer shapes
# only, with enforcement owned by issue #1568; #1568 has since
# folded its checks into _restore_persisted_job() as table-driven
# rows below -- not as per-field guard blocks in the load loop --
# exactly as the fold-in rule first stated here required.
RESTORE_FIELD_TABLE = (
    # (field, writer shape, missing/null default, malformed disposition)
    ("id", "str job id (secrets.token_hex(6))",
     "the spool directory name (also for an empty string)",
     "skip: non-string, or a string that is not the directory "
     "name or carries '.'/'..'/a path separator (#1548/#1554)"),
    ("cwd", "str working directory",
     "str(Path.home()) (via the restore tail's `or` default)",
     "skip: any non-string present value (#1568, folded in as "
     "a table row per #1579)"),
    ("cmd", "str command representation",
     "'' (via the restore tail's `or` default)",
     "skip: any non-string present value (#1568, folded in as "
     "a table row per #1579)"),
    ("started_at", "float seconds since the epoch",
     "0.0",
     "skip: non-numeric, bool, non-finite, or oversized int "
     "(#1513/#1523, PR #1534)"),
    ("ended_at", "float seconds since the epoch, or None",
     "stamped with time.time() at load (the transitions below)",
     "skip: non-numeric, bool, non-finite, or oversized int "
     "(#1513/#1523, PR #1534)"),
    ("exit", "int process returncode, or None while running",
     "None",
     "skip: non-integer or bool present value (#1568, folded "
     "in as a table row per #1579)"),
    ("state", "'running' or 'done'",
     "'done'",
     "skip: any other present value (#1556)"),
    ("interrupted", "bool",
     "False",
     "skip: any non-boolean present value (#1556)"),
)

# The only coercions restore may perform (the table's transitions):
# persisted "running" -> "done" + interrupted=True + exit=None +
# ended_at stamped (nobody can poll a dead process), and "done"
# with a null/missing ended_at -> ended_at stamped at load (#1532),
# so the reaper's TTL and duration_ms behave. Both persist via
# _write_meta (as does a faithfully restored interrupted=True).
# No other value is ever rewritten.


def _bad_persisted_timestamp(value):
    """True when a present timestamp violates its table row.

    Missing/None is valid (the table default applies). A bool is
    malformed (bool is an int subclass, so float(True) == 1.0
    would otherwise slip through -- #1513), as are non-numeric
    values, non-finite floats (json.loads parses the NaN/Infinity
    literals -- #1523), and oversized ints, whose isfinite()
    conversion raises OverflowError instead of returning False
    (Codex review on PR #1534).
    """
    if value is None:
        return False
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return True
    try:
        return not math.isfinite(value)
    except OverflowError:
        return True


def _restore_persisted_job(meta, dir_name):
    """Validate one parsed meta.json against RESTORE_FIELD_TABLE.

    Returns (job, persist, reason): on success the restored job
    dict, whether the restore must be re-persisted via _write_meta
    (a transition fired, or interrupted=True was restored), and
    None; on a malformed entry, (None, False, the skip reason) --
    the caller prints exactly one stderr line naming the spool
    directory and this reason, and leaves the spool untouched.
    Behaviour-identical to the per-field guard blocks this
    replaces: #1522 (container), #1513/#1523 (timestamps),
    #1548/#1554 (id), #1556 (state/interrupted), #1532 (the
    ended_at transitions), #1568 (exit/cwd/cmd, folded in as
    table rows).
    """
    if not isinstance(meta, dict):
        return None, False, "meta.json is not a JSON object"
    _bad_fields = [name for name in ("started_at", "ended_at")
                   if _bad_persisted_timestamp(meta.get(name))]
    if _bad_fields:
        return None, False, f"bad {'/'.join(_bad_fields)} in meta.json"
    _raw_id = meta.get("id")
    if _raw_id is not None and not isinstance(_raw_id, str):
        return None, False, "non-string id in meta.json"
    job_id = _raw_id or dir_name
    if (job_id != dir_name or job_id in (".", "..")
            or "/" in job_id or "\\" in job_id):
        return None, False, "invalid id in meta.json"
    try:
        job_dir(job_id)
    except (OSError, RuntimeError, ValueError):
        return None, False, "unsafe spool directory"
    _raw_state = meta.get("state")
    if _raw_state is not None and _raw_state not in ("running", "done"):
        return None, False, "invalid state in meta.json"
    _raw_interrupted = meta.get("interrupted")
    if (_raw_interrupted is not None
            and not isinstance(_raw_interrupted, bool)):
        return None, False, "non-boolean interrupted in meta.json"
    # Issue #1568, folded in as table rows per the fold-in rule at
    # the table above: _write_meta only ever writes exit as an int
    # returncode (negative for signal deaths) or None, and cwd/cmd
    # as strings. Present values of any other shape were restored
    # and served verbatim -- exit="0"/[0], cwd=123 and cmd={"x": 1}
    # all reached job_public/job_summary and were re-persisted by
    # _write_meta. Same skip contract as every other guarded
    # field. bool is rejected for exit explicitly: it is an int
    # subclass, but the writer never produces one. Missing/None
    # keeps the established defaults (None / home / "").
    _raw_exit = meta.get("exit")
    if (_raw_exit is not None
            and (isinstance(_raw_exit, bool)
                 or not isinstance(_raw_exit, int))):
        return None, False, "non-integer exit in meta.json"
    if (meta.get("cwd") is not None
            and not isinstance(meta.get("cwd"), str)):
        return None, False, "non-string cwd in meta.json"
    if (meta.get("cmd") is not None
            and not isinstance(meta.get("cmd"), str)):
        return None, False, "non-string cmd in meta.json"
    state = _raw_state or "done"
    exit_code = meta.get("exit")
    ended_at = meta.get("ended_at")
    interrupted = bool(_raw_interrupted)
    stamped = False
    if state == "running":
        # The process did not survive the restart: nobody can poll
        # it. A finite end time is what lets the reaper apply TTL
        # to the restored job's spool; leaving it null retains it
        # forever.
        state = "done"
        exit_code = None
        interrupted = True
        ended_at = time.time()
    elif ended_at is None:
        # A restored done job with a null/missing end time (#1532):
        # the reaper reads null as "now", so its spool would be
        # retained forever, and duration_ms would grow with
        # wall-clock time on every poll. Stamp a finite end time
        # at load and persist it, so the TTL runs from the stamp
        # and duration is stable.
        ended_at = time.time()
        stamped = True
    job = {"id": job_id, "proc": None,
           "cwd": meta.get("cwd") or str(Path.home()),
           "cmd_repr": meta.get("cmd") or "",
           "started_at": float(meta.get("started_at") or 0.0),
           "ended_at": ended_at,
           "exit": exit_code, "state": state,
           "interrupted": interrupted, "_files": ()}
    return job, (interrupted or stamped), None


def load_persisted_jobs():
    """Rebuild JOBS from the spool directory so job IDs survive restarts.

    The loop does no field logic of its own (design #1578 rule 2):
    iterate, skip symlink/non-directory entries as before, parse
    JSON, validate through _restore_persisted_job(), then admit
    the job or print the one-line skip reason and continue.
    """
    try:
        base = _jobs_root()
        entries = list(base.iterdir())
    except (OSError, RuntimeError, ValueError) as e:
        print(f"laptop-agent: skipping persisted jobs in {STATE_DIR / 'jobs'}: "
              f"cannot scan spool root ({e})",
              file=sys.stderr, flush=True)
        return
    for d in entries:
        if d.is_symlink():
            print(f"laptop-agent: skipping persisted job {d}: "
                  "spool directory is a symlink",
                  file=sys.stderr, flush=True)
            continue
        if not d.is_dir():
            continue
        try:
            with open(d / "meta.json", "rb") as f:
                raw = f.read(MAX_META + 1)
            if len(raw) > MAX_META:
                print(f"laptop-agent: skipping persisted job {d}: "
                      f"meta.json exceeds {MAX_META} bytes",
                      file=sys.stderr, flush=True)
                continue
            meta = json.loads(raw)
        except ValueError as e:
            print(f"laptop-agent: skipping persisted job {d}: "
                  f"invalid JSON in meta.json ({e})",
                  file=sys.stderr, flush=True)
            continue
        except OSError as e:
            print(f"laptop-agent: skipping persisted job {d}: "
                  f"cannot read meta.json ({e})",
                  file=sys.stderr, flush=True)
            continue
        job, persist, reason = _restore_persisted_job(meta, d.name)
        if job is None:
            print(f"laptop-agent: skipping persisted job {d}: "
                  f"{reason}",
                  file=sys.stderr, flush=True)
            continue
        JOBS[job["id"]] = job
        if persist:
            _write_meta(job)

def job_state(job):
    if job["state"] == "running":
        proc = job["proc"]
        if proc is not None and proc.poll() is None:
            return "running"
        job["state"] = "done"
        if proc is not None:
            job["exit"] = proc.returncode
        if job["ended_at"] is None:
            job["ended_at"] = time.time()
        _write_meta(job)
    return job["state"]


def decode_output_page(data, final):
    """Decode one job-output page without splitting a UTF-8 code point.

    Returns (text, consumed): consumed counts only the bytes fully
    decoded into text. A trailing incomplete sequence is withheld
    (consumed < len(data)) unless final, so the caller's byte cursor
    re-reads those bytes once their continuation lands in the spool;
    decoding each page independently with errors="replace" instead
    destroyed any character straddling a page boundary (#2542). When
    final (the job is done and the spool is at EOF) the remainder is
    flushed, so a truncated trailing sequence still decodes — with
    replacement characters — and the cursor reaches EOF.
    """
    decoder = codecs.getincrementaldecoder("utf-8")("replace")
    text = decoder.decode(data, final)
    if final:
        return text, len(data)
    return text, len(data) - len(decoder.buffer)


def job_public(job, out_off=0, err_off=0):
    state = job_state(job)
    try:
        d = job_dir(job["id"])
    except (RuntimeError, ValueError) as e:
        # Post-load spool swap (#1575): serve the job's in-memory
        # record with empty output instead of raising ValueError,
        # which do_GET would turn into a 400 blaming the request.
        print(f"laptop-agent: cannot read spool for job "
              f"{job['id']}: {e}", file=sys.stderr, flush=True)
        d = None
    out = b""
    err = b""
    out_eof = err_eof = False
    if d is not None:
        try:
            with open(d / "stdout", "rb") as f:
                size = os.fstat(f.fileno()).st_size
                f.seek(out_off)
                out = f.read(MAX_OUT)
                out_eof = out_off + len(out) >= size
        except OSError:
            pass
        try:
            with open(d / "stderr", "rb") as f:
                size = os.fstat(f.fileno()).st_size
                f.seek(err_off)
                err = f.read(MAX_OUT)
                err_eof = err_off + len(err) >= size
        except OSError:
            pass
    # A page is final only when the job is done and the read reached
    # the end of the spool: no continuation bytes can ever arrive, so
    # decode_output_page flushes instead of withholding (#2542).
    out_text, out_consumed = decode_output_page(
        out, state == "done" and out_eof)
    err_text, err_consumed = decode_output_page(
        err, state == "done" and err_eof)
    return {"job_id": job["id"], "state": state,
            "exit": job["exit"] if state == "done" else None,
            "cwd": job["cwd"], "cmd": job["cmd_repr"],
            "started_at": job["started_at"],
            "interrupted": job.get("interrupted", False),
            "duration_ms": int(((job["ended_at"] or time.time())
                                - job["started_at"]) * 1000),
            "stdout": out_text,
            "stderr": err_text,
            "out_next": out_off + out_consumed,
            "err_next": err_off + err_consumed}


def job_summary(job):
    """Summary serializer for the GET /jobs list route.

    Returns the documented list shape (docstring above): identity,
    state, and spool sizes/cursors only.  Unlike job_public it never
    reads or embeds stdout/stderr payloads, so polling the list costs
    O(jobs), not O(jobs x 2 x MAX_OUT).  out_next/err_next are the
    spool sizes, i.e. the offsets a client would page from in the
    single-job route.
    """
    state = job_state(job)
    try:
        d = job_dir(job["id"])
    except (RuntimeError, ValueError) as e:
        # Post-load spool swap (#1575): one poisoned spool must not
        # fail the whole GET /jobs list -- report zero sizes for this
        # job (same shape as a missing spool file) and serve the rest.
        print(f"laptop-agent: cannot read spool for job "
              f"{job['id']}: {e}", file=sys.stderr, flush=True)
        d = None
    try:
        out_size = (d / "stdout").stat().st_size if d else 0
    except OSError:
        out_size = 0
    try:
        err_size = (d / "stderr").stat().st_size if d else 0
    except OSError:
        err_size = 0
    return {"job_id": job["id"], "state": state,
            "exit": job["exit"] if state == "done" else None,
            "cwd": job["cwd"], "cmd": job["cmd_repr"],
            "started_at": job["started_at"],
            "interrupted": job.get("interrupted", False),
            "duration_ms": int(((job["ended_at"] or time.time())
                                - job["started_at"]) * 1000),
            "out_bytes": out_size, "err_bytes": err_size,
            "out_next": out_size, "err_next": err_size}


def reap_old_jobs():
    now = time.time()
    with JOBS_LOCK:
        dead = []
        for j in list(JOBS.values()):
            if job_state(j) == "done" and (j["ended_at"] or now) < now - JOB_TTL_S:
                dead.append(j)
        for j in dead:
            JOBS.pop(j["id"], None)
    for j in dead:
        # Output is uncapped, so retention must remove the spool too.
        # job_dir() raises ValueError for an unsafe spool (#1555) and
        # ignore_errors covers only rmtree's own errors, so guard each
        # job: one unsafe spool must not abort the whole reap (#1560).
        # The dead jobs are already popped from JOBS, so a spool that
        # cannot be removed is log-and-drop -- one stderr line naming
        # the job -- and the reap continues with the remaining jobs;
        # without the line the leak would be silent and permanent,
        # because no later reap pass still knows these jobs.
        try:
            shutil.rmtree(job_dir(j["id"]), ignore_errors=True)
        except (OSError, RuntimeError, ValueError) as e:
            print(f"laptop-agent: reap: cannot remove spool for job "
                  f"{j['id']}: {e}", file=sys.stderr, flush=True)


class FramingError(ValueError):
    """Invalid request framing: the next request boundary is unknown,
    so the connection must be closed after the 400 response."""


def _check_body_framing(headers):
    """Reject request framing this daemon cannot parse (#1986).

    A chunked body reads as empty from a Content-Length-only read, and a
    request carrying both Content-Length and Transfer-Encoding makes the
    declared length the body while the trailing bytes are parsed as a
    second request (request smuggling). RFC 9112 section 6.3 requires a
    server that sees both to reject the message and close the
    connection. The same section covers the two gaps closed later:
    duplicate Content-Length fields (#2174) leave the body length
    ambiguous -- the readers below would take the first value and leave
    the rest on the socket -- and a Transfer-Encoding that does not end
    in chunked (identity alone, #2170) declares no body length at all.
    `headers` is the message object http.server parsed the request
    headers into.
    """
    transfer_encodings = headers.get_all("Transfer-Encoding", [])
    content_lengths = headers.get_all("Content-Length", [])
    if len(content_lengths) > 1:
        # Fail closed on every duplicate (#2174): RFC 9112 section 6.3
        # permits rejecting differing values or coalescing identical
        # ones, but no intermediary normalizes requests for this
        # daemon, so first-wins is never a safe reading.
        values = ", ".join(content_lengths)
        raise FramingError(f"duplicate Content-Length: {values}")
    if transfer_encodings and content_lengths:
        raise FramingError(
            "Content-Length and Transfer-Encoding are mutually exclusive")
    if transfer_encodings:
        codings = [c.strip().lower()
                   for value in transfer_encodings
                   for c in value.split(",") if c.strip()]
        if codings != ["identity"]:
            values = ", ".join(transfer_encodings)
            raise FramingError(f"unsupported Transfer-Encoding: {values}")
        # Identity alone reaches here only with no Content-Length (the
        # both-headers case raised above), so the body length is
        # unreliable: the readers below would consume zero bytes and
        # leave the real body on the socket as the next request (#2170).
        raise FramingError(
            "identity Transfer-Encoding requires Content-Length")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # quiet; journal gets tracebacks only
        pass

    def handle_one_request(self):
        # Arm the header-read deadline for every request (#2067): on a
        # keep-alive connection a handler serves many requests, so each
        # one re-arms before its request line is read. parse_request()
        # clears the deadline once the headers are in.
        self.connection.settimeout(HEADER_TIMEOUT_S)
        super().handle_one_request()

    def parse_request(self):
        ok = super().parse_request()
        # The request line and headers have been read: the stall window
        # is closed. Restore the blocking socket so body reads and
        # long-running /exec responses are not cut by the deadline.
        self.connection.settimeout(None)
        return ok

    def handle(self):
        try:
            super().handle()
        except TimeoutError:
            # A read or write deadline expired (#2067 header reads,
            # #2309 response writes): the client stalled mid-request
            # or mid-response. Drop the connection quietly -- one journal
            # traceback per stalled client would bury real errors; the
            # server machinery closes the socket either way.
            self.close_connection = True

    def _send(self, code, obj, close=False):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if close:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        # Write the body under the response-write deadline (#2309):
        # chunked writes with a monotonic deadline, so a reader that
        # trickles just fast enough to reset a per-write socket
        # timeout still cannot pin this thread past the deadline.
        # Each chunk's socket timeout is the time remaining, so a
        # fully stalled reader raises TimeoutError at the deadline;
        # Handler.handle catches it and drops the connection.
        deadline = time.monotonic() + WRITE_TIMEOUT_S
        try:
            view = memoryview(body)
            while view:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(
                        "response write deadline exceeded")
                self.connection.settimeout(remaining)
                written = self.wfile.write(view[:65536])
                if written is None:
                    written = min(len(view), 65536)
                view = view[written:]
                self.wfile.flush()
        finally:
            # Restore the blocking socket parse_request established;
            # on a deadline expiry Handler.handle closes the
            # connection anyway, so this is best-effort there.
            try:
                self.connection.settimeout(None)
            except OSError:
                pass

    def _authed(self):
        given = self.headers.get("X-Agent-Token") or ""
        if not given:
            return False
        # Compare in bytes space (#1741): hmac.compare_digest on str
        # raises TypeError for non-ASCII operands, which the request
        # handlers turned into a 400 leaking the exception message --
        # and a non-ASCII token file produced a daemon that could
        # never authenticate. http.server decodes header bytes as
        # latin-1, so try both the utf-8 encoding of the decoded
        # string (a latin-1 sender of the token's characters) and the
        # raw wire bytes it recovers (a utf-8 sender).
        expected = TOKEN.encode("utf-8")
        candidates = {given.encode("utf-8")}
        try:
            candidates.add(given.encode("latin-1"))
        except UnicodeEncodeError:
            pass
        return any(hmac.compare_digest(c, expected) for c in candidates)

    def _read_body_bytes(self, n):
        """Read exactly n request-body bytes under the body-read
        deadline (#2291) and return them (the drain path discards
        the result; MAX_BODY bounds the buffer). Reads go through
        read1 so the total deadline is re-checked between every
        raw socket read -- a steady trickle cannot reset it the
        way it would reset a per-read timeout. On expiry raises
        FramingError, whose contract is 400 + Connection: close.
        A short read at EOF returns what arrived and lets the
        caller judge, exactly as the previous blocking reads did.
        The socket is restored to blocking in all cases, as
        parse_request does for the header deadline."""
        chunks = []
        got = 0
        deadline = time.monotonic() + BODY_TIMEOUT_S
        try:
            while got < n:
                left = deadline - time.monotonic()
                if left <= 0:
                    raise FramingError("request body read timed out")
                self.connection.settimeout(left)
                chunk = self.rfile.read1(min(n - got, 65536))
                if not chunk:
                    break
                chunks.append(chunk)
                got += len(chunk)
        except TimeoutError:
            raise FramingError("request body read timed out")
        finally:
            self.connection.settimeout(None)
        return b"".join(chunks)

    def _body(self, max_body=MAX_BODY):
        _check_body_framing(self.headers)
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except (TypeError, ValueError):
            raise FramingError("invalid Content-Length header")
        if n < 0:
            raise FramingError("invalid Content-Length header")
        if n > max_body:
            raise FramingError("request body too large")
        raw = self._read_body_bytes(n) if n else b"{}"
        try:
            body = json.loads(raw or b"{}")
        except ValueError:
            raise ValueError("request body is not valid JSON")
        if not isinstance(body, dict):
            raise ValueError("request body must be a JSON object")
        return body

    def _drain_body(self):
        """Consume and discard the request body without parsing it, so
        the next request on a keep-alive connection starts at a known
        boundary (#1916). Raises FramingError when the boundary cannot
        be established from the headers or the wire; the caller's
        error path then answers with Connection: close, the same
        contract as an unreadable body in _body()."""
        _check_body_framing(self.headers)
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except (TypeError, ValueError):
            raise FramingError("invalid Content-Length header")
        if n < 0:
            raise FramingError("invalid Content-Length header")
        if n > MAX_BODY:
            raise FramingError("request body too large")
        if len(self._read_body_bytes(n)) < n:
            raise FramingError("request body truncated")

    def _send_bad_request(self, e):
        try:
            self._send(400, {"error": str(e) or "bad request"},
                       close=isinstance(e, FramingError))
        except Exception:
            pass

    def do_GET(self):
        try:
            self._do_GET()
        except (ValueError, KeyError, TypeError, AttributeError,
                IndexError) as e:
            self._send_bad_request(e)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _do_GET(self):
        if not self._authed():
            return self._send(401, {"error": "bad token"}, close=True)
        self._drain_body()
        path = urlparse(self.path)
        if path.path == "/health":
            with JOBS_LOCK:
                n = len(JOBS)
            return self._send(200, {"ok": True,
                                    "uptime_s": int(time.time() - STARTED),
                                    "jobs": n, "load1": os.getloadavg()[0]})
        if path.path == "/jobs":
            with JOBS_LOCK:
                items = [job_summary(j) for j in JOBS.values()]
            return self._send(200, {"jobs": items})
        if path.path.startswith("/jobs/"):
            job_id = path.path.split("/")[2]
            q = parse_qs(path.query)
            with JOBS_LOCK:
                job = JOBS.get(job_id)
            if job is None:
                return self._send(404, {"error": "no such job"})
            try:
                out_off = int(q.get("out_off", [0])[0])
                err_off = int(q.get("err_off", [0])[0])
            except (TypeError, ValueError):
                raise ValueError("out_off/err_off must be integers")
            if out_off < 0 or err_off < 0:
                raise ValueError("out_off/err_off must be >= 0")
            return self._send(200, job_public(job, out_off, err_off))
        return self._send(404, {"error": "no such route"})

    def do_POST(self):
        try:
            self._do_POST()
        except (ValueError, KeyError, TypeError, AttributeError,
                IndexError) as e:
            self._send_bad_request(e)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _do_POST(self):
        if not self._authed():
            # #1911: the request body is never read on this path, so it
            # would stay on the socket and be parsed as the next request
            # line. A 401 means the peer is untrusted: close, so the next
            # request boundary is known (same contract as FramingError).
            return self._send(401, {"error": "bad token"}, close=True)
        path = urlparse(self.path).path
        if path in ("/files/stat", "/files/begin", "/files/write",
                    "/files/commit", "/files/abort", "/files/read"):
            limit = MAX_FILE_BODY if path == "/files/write" else MAX_BODY
            body = self._body(max_body=limit)
            try:
                return self._files_post(path, body)
            except OSError as e:
                return self._send(400, {"error": f"{type(e).__name__}: {e}"})
        if path == "/exec":
            body = self._body()
            try:
                timeout = int(body.get("timeout_s", EXEC_TIMEOUT_DEFAULT))
            except (TypeError, ValueError, OverflowError):
                return self._send(400,
                                  {"error": "timeout_s must be an integer"})
            timeout = max(1, min(timeout, EXEC_TIMEOUT_MAX))
            cmds = body.get("cmds") or []
            if not isinstance(cmds, list) or not cmds:
                return self._send(400, {"error": "cmds required"})
            if len(cmds) > MAX_EXEC_COMMANDS:
                return self._send(
                    400, {"error": f"too many cmds: {len(cmds)} exceeds "
                                   f"MAX_EXEC_COMMANDS ({MAX_EXEC_COMMANDS})"})
            for c in cmds:
                if not isinstance(c, dict) or (
                        c.get("shell") is None and not (
                            isinstance(c.get("argv"), (list, tuple))
                            and c["argv"])):
                    return self._send(
                        400, {"error": "each cmd requires 'argv' or 'shell'"})
                if (c.get("env") is not None
                        and not isinstance(c.get("env"), dict)):
                    return self._send(
                        400, {"error": "cmd env must be an object"})
            if not SEMA.acquire(timeout=5):
                return self._send(503, {"error": "busy"})
            try:
                results = run_batch(cmds, timeout)
            finally:
                SEMA.release()
            return self._send(200, {"results": results})
        if path == "/jobs":
            body = self._body()
            cwd = body.get("cwd") or str(Path.home())
            if body.get("env") is not None and not isinstance(
                    body.get("env"), dict):
                return self._send(400, {"error": "env must be an object"})
            if body.get("shell") is not None:
                argv = [BASH, "-lc", body["shell"]]
                cmd_repr = body["shell"]
            elif isinstance(body.get("argv"), (list, tuple)) and body["argv"]:
                argv = list(body["argv"])
                cmd_repr = " ".join(str(a) for a in argv)
            else:
                return self._send(400, {"error": "argv or shell required"})
            if not SEMA.acquire(timeout=5):
                return self._send(503, {"error": "busy"})
            job_id = d = None
            out_f = err_f = proc = None
            watch_thread = None
            watch_started = False
            try:
                job_id = secrets.token_hex(6)
                d = job_dir(job_id)
                d.mkdir(parents=True, exist_ok=True)
                env = dict(os.environ)
                env.update(body.get("env") or {})
                out_f = open(d / "stdout", "wb")
                err_f = open(d / "stderr", "wb")
                proc = subprocess.Popen(argv, cwd=cwd, env=env,
                                        stdout=out_f, stderr=err_f,
                                        start_new_session=True)
                job = {"id": job_id, "proc": proc, "cwd": cwd,
                       "cmd_repr": cmd_repr, "started_at": time.time(),
                       "ended_at": None, "exit": None, "state": "running",
                       "interrupted": False, "_files": (out_f, err_f)}
                _write_meta(job)
                with JOBS_LOCK:
                    JOBS[job_id] = job

                def watch(j=job):
                    try:
                        j["proc"].wait()
                    finally:
                        SEMA.release()
                    j["ended_at"] = time.time()
                    for f in j["_files"]:
                        try:
                            f.close()
                        except OSError:
                            pass
                    job_state(j)

                watch_thread = threading.Thread(target=watch, daemon=True)
                watch_thread.start()
                watch_started = True
            except Exception as e:
                # Thread.start() can raise after the new thread has begun.
                # In that case its finally block owns the acquired slot.
                if watch_thread is not None and watch_thread.ident is not None:
                    watch_started = True
                if not watch_started:
                    try:
                        if proc is not None:
                            try:
                                proc.kill()
                                proc.wait(timeout=5)
                            except (OSError, subprocess.TimeoutExpired):
                                pass
                        with JOBS_LOCK:
                            JOBS.pop(job_id, None)
                        for f in (out_f, err_f):
                            if f is not None:
                                try:
                                    f.close()
                                except OSError:
                                    pass
                        if d is not None:
                            shutil.rmtree(d, ignore_errors=True)
                    except Exception:
                        pass
                    finally:
                        SEMA.release()
                return self._send(400, {"error": f"{type(e).__name__}: {e}"})
            reap_old_jobs()
            return self._send(200, {"job_id": job_id})
        if path.startswith("/jobs/") and path.endswith("/kill"):
            # #1916: this path never parses the body, so drain it --
            # otherwise it stays on the wire and desyncs the next
            # request on a reused keep-alive connection.
            self._drain_body()
            job_id = path.split("/")[2]
            with JOBS_LOCK:
                job = JOBS.get(job_id)
            if job is None:
                return self._send(404, {"error": "no such job"})
            if job_state(job) == "running" and job["proc"] is not None:
                pid = job["proc"].pid
                _kill_group(pid, signal.SIGTERM)

                def hard_kill(p=pid):
                    deadline = time.time() + KILL_GRACE_S
                    while time.time() < deadline:
                        if not _group_alive(p):
                            return
                        time.sleep(0.1)
                    if _group_alive(p):
                        _kill_group(p, signal.SIGKILL)
                threading.Thread(target=hard_kill, daemon=True).start()
            return self._send(200, {"ok": True, "job_id": job_id})
        # #1916: same drain before answering an unknown POST route.
        self._drain_body()
        return self._send(404, {"error": "no such route"})

    def _files_post(self, route, body):
        """Implement the fleet-proxy /files RPC (code#5759, v1)."""
        path = body.get("path")
        if not isinstance(path, str) or not path or "\x00" in path:
            raise ValueError("path must be a non-empty string without NUL")
        target = Path(path)

        if route == "/files/stat":
            want_sha = body.get("sha256", False)
            if not isinstance(want_sha, bool):
                raise ValueError("sha256 must be a boolean")
            # Same path policy as /files/read (#2526): a symlink is
            # reported as missing, never followed -- otherwise stat/hash
            # would bless metadata and a digest for a path the read
            # route refuses to serve.
            if target.is_symlink():
                return self._send(200, {"exists": False, "type": "missing",
                                        "size": 0})
            try:
                info = target.stat()
            except FileNotFoundError:
                return self._send(200, {"exists": False, "type": "missing",
                                        "size": 0})
            # Response contract (#2534): type is "dir", "file", or
            # "special". A special file (FIFO, socket, device) is
            # reported from its stat metadata only and is NEVER opened:
            # opening a FIFO for reading blocks until a writer connects,
            # which would pin this handler indefinitely. Only regular
            # files are hashed, mirroring /files/read's is_file() gate.
            if statmod.S_ISDIR(info.st_mode):
                kind = "dir"
            elif statmod.S_ISREG(info.st_mode):
                kind = "file"
            else:
                kind = "special"
            result = {"exists": True, "type": kind,
                      "size": info.st_size, "mtime": int(info.st_mtime)}
            if want_sha and kind == "file":
                # Metadata and hash must describe the same file: read
                # both from the opened descriptor, not stat-then-open.
                # O_NONBLOCK plus the fstat re-check close the swap
                # race: if the path was replaced by a special file
                # after the stat above, the open cannot block and the
                # descriptor's mode is reported instead of hashed.
                digest = hashlib.sha256()
                with os.fdopen(os.open(target, os.O_RDONLY | os.O_NONBLOCK),
                               "rb") as f:
                    info = os.fstat(f.fileno())
                    if not statmod.S_ISREG(info.st_mode):
                        return self._send(200, {
                            "exists": True, "type": "special",
                            "size": info.st_size,
                            "mtime": int(info.st_mtime)})
                    result["size"] = info.st_size
                    result["mtime"] = int(info.st_mtime)
                    for chunk in iter(lambda: f.read(1024 * 1024), b""):
                        digest.update(chunk)
                result["sha256"] = digest.hexdigest()
            return self._send(200, result)

        if route == "/files/begin":
            file_int(body, "size")
            sha = body.get("sha256")
            temp = file_temp_path(path, sha)
            mode = file_mode(body)
            with FILES_LOCK:
                if temp.is_symlink():
                    raise ValueError("transfer temp must not be a symlink")
                if not temp.exists():
                    with temp.open("xb"):
                        pass
                elif temp.stat().st_size > body["size"]:
                    # A temp larger than the declared source cannot be a
                    # resumable prefix. Reset it so the client's offset-zero
                    # retry can recover instead of conflicting forever.
                    with temp.open("r+b") as f:
                        f.truncate(0)
                # Defer the requested destination mode until commit:
                # chmod'ing the temp now would make a read-only mode
                # unwritable for /files/write and unreadable for the
                # commit hash check. Keep the temp owner-only during the
                # transfer and remember the mode for commit.
                temp.chmod(0o600)
                if mode is not None:
                    FILE_MODES[str(temp)] = mode
                FILE_SIZES[str(temp)] = body["size"]
            return self._send(200, {"ok": True})

        if route == "/files/write":
            sha = body.get("sha256")
            temp = file_temp_path(path, sha)
            offset = file_int(body, "offset")
            encoded = body.get("data_b64")
            if not isinstance(encoded, str):
                raise ValueError("data_b64 must be a string")
            try:
                data = base64.b64decode(encoded, validate=True)
            except (binascii.Error, ValueError) as e:
                raise ValueError("data_b64 is not valid base64") from e
            if len(data) > MAX_FILE_CHUNK:
                raise ValueError(f"write chunk exceeds {MAX_FILE_CHUNK} bytes")
            with FILES_LOCK:
                if temp.is_symlink() or not temp.is_file():
                    raise ValueError("transfer temp does not exist")
                declared = FILE_SIZES.get(str(temp))
                if declared is not None and offset + len(data) > declared:
                    raise ValueError(
                        "write extends beyond size declared at begin")
                with temp.open("r+b") as f:
                    size = os.fstat(f.fileno()).st_size
                    if offset > size:
                        raise ValueError("offset beyond end of temp")
                    overlap = min(size - offset, len(data))
                    f.seek(offset)
                    if f.read(overlap) != data[:overlap]:
                        raise ValueError("conflicting rewrite at offset")
                    if overlap < len(data):
                        f.seek(offset + overlap)
                        f.write(data[overlap:])
                        f.flush()
                        os.fsync(f.fileno())
                    size = os.fstat(f.fileno()).st_size
            return self._send(200, {"size": size})

        if route == "/files/commit":
            sha = body.get("sha256")
            temp = file_temp_path(path, sha)
            commit_mode = file_mode(body)
            with FILES_LOCK:
                if temp.is_symlink() or not temp.is_file():
                    raise ValueError("transfer temp does not exist")
                digest = hashlib.sha256()
                with temp.open("rb") as f:
                    size = os.fstat(f.fileno()).st_size
                    for chunk in iter(lambda: f.read(1024 * 1024), b""):
                        digest.update(chunk)
                actual = digest.hexdigest()
                if actual != sha:
                    return self._send(200, {"error": "sha256 mismatch",
                                            "actual": actual})
                declared = FILE_SIZES.get(str(temp))
                if declared is not None and size != declared:
                    # Declared/actual size mismatch (darwin-nix#2509):
                    # never replace the destination; keep the temp so
                    # the caller can inspect or abort, like a hash
                    # mismatch.
                    return self._send(200, {"error": "size mismatch",
                                            "expected": declared,
                                            "actual_size": size})
                # Hash verified: now apply the requested mode (sent at
                # commit, or recorded at begin) before the atomic rename.
                mode = commit_mode if commit_mode is not None \
                    else FILE_MODES.pop(str(temp), None)
                if commit_mode is not None:
                    FILE_MODES.pop(str(temp), None)
                if mode is not None:
                    temp.chmod(mode)
                FILE_SIZES.pop(str(temp), None)
                os.replace(temp, target)
                try:
                    directory_fd = os.open(target.parent or Path("."),
                                           os.O_RDONLY)
                    try:
                        os.fsync(directory_fd)
                    finally:
                        os.close(directory_fd)
                except OSError:
                    pass
            return self._send(200, {"size": size, "sha256": actual})

        if route == "/files/abort":
            sha = body.get("sha256")
            temp = file_temp_path(path, sha)
            with FILES_LOCK:
                FILE_MODES.pop(str(temp), None)
                FILE_SIZES.pop(str(temp), None)
                if temp.is_symlink():
                    temp.unlink()
                else:
                    temp.unlink(missing_ok=True)
            return self._send(200, {"ok": True})

        if route == "/files/read":
            offset = file_int(body, "offset")
            length = file_int(body, "length", maximum=MAX_FILE_CHUNK)
            if target.is_symlink() or not target.is_file():
                return self._send(200, {"error": "no such file"})
            # Open first, then take size/mtime from that descriptor: a
            # stat-then-open pair can mix one file's metadata with a
            # concurrently replaced file's bytes.
            with target.open("rb") as f:
                info = os.fstat(f.fileno())
                f.seek(offset)
                data = f.read(length)
            return self._send(200, {"data_b64": base64.b64encode(data).decode("ascii"),
                                    "eof": offset + len(data) >= info.st_size,
                                    "size": info.st_size,
                                    "mtime": int(info.st_mtime)})

        return self._send(404, {"error": "no such route"})


def _reaper_loop():
    """Reap on a timer so the TTL fires without a new job (#1504).

    reap_old_jobs() used to run only from the POST /jobs path, so a
    daemon serving only /exec + /health + job polls never reaped and
    finished jobs' uncapped spool dirs accumulated forever.
    """
    while True:
        time.sleep(REAP_INTERVAL_S)
        try:
            reap_old_jobs()
        except Exception as e:  # a reaper fault must not kill the daemon
            print(f"laptop-agent: background reap failed: {e}",
                  file=sys.stderr, flush=True)


def main():
    (STATE_DIR / "jobs").mkdir(parents=True, exist_ok=True)
    (STATE_DIR / "exec").mkdir(parents=True, exist_ok=True)
    load_persisted_jobs()
    reap_old_jobs()
    threading.Thread(target=_reaper_loop, daemon=True).start()
    srv = ThreadingHTTPServer((BIND_HOST, BIND_PORT), Handler)
    print(f"laptop-agent listening on {BIND_HOST}:{BIND_PORT}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
