"""Append one service lifecycle event to ~/Library/Logs/nix-services/events.jsonl.

As a command (`service-event SOURCE EVENT [key=value ...]`) it is how the
switch script, home-manager activation and the agents' start wrappers record
what they do; monitor.py imports the same functions. Values that look like
integers are stored as numbers, everything else as strings. Never pass a
secret: this log is meant to be read and pasted into issues. dezren39/darwin-nix#670.
"""

import contextlib
import datetime
import fcntl
import json
import os
import re
import shutil
import sys
import threading

LOG_DIR = os.path.expanduser("~/Library/Logs/nix-services")
LOG = os.path.join(LOG_DIR, "events.jsonl")
LOG_BYTES = 10 * 1024 * 1024
LOG_KEEP = 5

USAGE = "usage: service-event SOURCE EVENT [key=value ...]"
HELP_NOTE = (
    "--help/-h as the sole argument prints this usage and exits 0; "
    "--help/-h is never a SOURCE or EVENT name."
)

# Pre-compiled: main() runs this per key=value field on every service-event
# invocation (activation hot path), and re.fullmatch(pattern_str, ...)
# pays a cache lookup per field. Compile once at import.
_INT_RE = re.compile(r"-?[0-9]+")


def rotate(path, max_bytes, keep, copy_truncate=False):
    """Shift path to path.1 .. path.<keep> once it passes max_bytes.

    copy_truncate is for files another process keeps open (launchd's
    StandardErrorPath): the file is copied, then truncated in place, so
    the writer keeps appending to the same inode at the new end. Returns
    the size rotated, or 0.

    #1833: O_APPEND does NOT make the old copy-then-truncate sequence
    safe -- a writer appending after the copy finished but before the
    truncate lost those bytes from both files. So after copying, any
    bytes appended past the copied length are captured and appended to
    the rotated file before truncating, and the return value is the
    total bytes archived. One narrow window remains: an append landing
    between the final size check and the truncate itself can still be
    lost; that window is the check-to-truncate instant, not the whole
    copy duration, and closing it entirely would need writer cooperation
    (a lock or rename-based rotation) that launchd writers do not offer.

    #1643: in copy_truncate mode a symlinked path is NOT rotated: copying
    and truncating would follow the link and empty the target file, which
    is not the log being rotated. The skip is reported on stderr and 0 is
    returned. (The rename mode is unaffected: os.replace moves the link
    itself, never its target.)
    """
    try:
        size = os.path.getsize(path)
    except OSError:
        return 0
    if size < max_bytes:
        return 0
    if copy_truncate and os.path.islink(path):
        print(
            f"service-event: not rotating {path}: it is a symlink to "
            f"{os.readlink(path)}; copy-truncate rotation would truncate "
            "the target file",
            file=sys.stderr,
        )
        return 0
    for i in range(keep - 1, 0, -1):
        if os.path.exists(f"{path}.{i}"):
            os.replace(f"{path}.{i}", f"{path}.{i + 1}")
    if copy_truncate:
        # A symlinked rotation slot would make copyfile write through to
        # its target (#1643, same class): replace the link itself with the
        # fresh regular file instead.
        if os.path.islink(f"{path}.1"):
            os.unlink(f"{path}.1")
        shutil.copyfile(path, f"{path}.1")
        copied = os.path.getsize(f"{path}.1")
        with open(path, "r+b") as fh, open(f"{path}.1", "ab") as archive:
            while True:
                current = os.fstat(fh.fileno()).st_size
                if current <= copied:
                    break
                fh.seek(copied)
                delta = fh.read(current - copied)
                if not delta:
                    break
                archive.write(delta)
                copied += len(delta)
            archive.flush()
            fh.truncate(0)
        return copied
    else:
        os.replace(path, f"{path}.1")
    return size


# #2015: append_event's rotate+append must be one critical section.
# Two writers crossing a rotation raced on rename mode's os.replace:
# both saw the oversized log, one replaced it to .1, the other's
# replace (or its append to the just-renamed path) raised OSError and
# the event was dropped. A module threading.Lock covers threads in
# this process; an flock on a sidecar lock file covers separate
# processes (the CLI is one process per event). Each caller opens its
# own lock fd, so flock also contends correctly between threads.
_APPEND_THREAD_LOCK = threading.Lock()


@contextlib.contextmanager
def _append_critical_section():
    with _APPEND_THREAD_LOCK:
        lock_fh = open(LOG + ".lock", "a")
        try:
            fcntl.flock(lock_fh, fcntl.LOCK_EX)
            yield
        finally:
            lock_fh.close()


def append_event(source, event, **fields):
    # The CLI guards (#919 reserved names, #1208 empty names) must hold
    # on the importable path too (#2789): a ts= field used to overwrite
    # the real timestamp via record.update(), and empty source/event
    # appended junk records returning True. Same never-raise contract
    # as #2729: named stderr line, write nothing, return False.
    if not source or not event:
        print(
            f"service-event: cannot write {LOG}: source and event must not be empty",
            file=sys.stderr,
        )
        return False
    if "ts" in fields:
        print(
            f"service-event: cannot write {LOG}: 'ts' is a reserved field name",
            file=sys.stderr,
        )
        return False
    record = {
        "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds"),
        "source": source,
        "event": event,
    }
    record.update({k: v for k, v in fields.items() if v is not None})
    try:
        # #2729: serialize before touching the log, inside the guard.
        # A non-JSON-serializable field value (set, object, circular)
        # used to raise TypeError/ValueError out of append_event,
        # breaking the never-raise contract monitor.py relies on.
        # allow_nan=False (#2755): a NaN/Infinity field would
        # otherwise be written as a bare token -- invalid JSON that
        # strict JSONL readers reject. It raises ValueError here,
        # taking the same return-False path as #2729.
        line = json.dumps(record, sort_keys=False, allow_nan=False) + "\n"
    except (TypeError, ValueError) as exc:
        print(f"service-event: cannot serialize event for {LOG}: {exc}", file=sys.stderr)
        return False
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        with _append_critical_section():
            rotate(LOG, LOG_BYTES, LOG_KEEP)
            with open(LOG, "a") as fh:
                fh.write(line)
    except OSError as exc:
        # #934: report failure to the caller (the CLI turns it into a
        # non-zero exit) but never raise — monitor.py imports this and
        # must not die on a log-write failure.
        print(f"service-event: cannot write {LOG}: {exc}", file=sys.stderr)
        return False
    return True


def main(argv):
    args = argv[1:]
    # Contract rule 8 (#1205): --help/-h as the sole argument prints
    # usage on stdout and exits 0, appending nothing. In any other
    # position it is rejected before appending -- a --help in the
    # SOURCE position used to append a real event whose source was
    # the literal string "--help".
    if args in (["--help"], ["-h"]):
        print(USAGE)
        print(HELP_NOTE)
        return 0
    if "--help" in args or "-h" in args:
        bad = "--help" if "--help" in args else "-h"
        print(
            f"service-event: invalid argument {bad!r}:"
            " help is only valid as the sole argument",
            file=sys.stderr,
        )
        print(USAGE, file=sys.stderr)
        return 2
    if len(argv) < 3:
        print(USAGE, file=sys.stderr)
        return 2
    # #1208: an empty SOURCE or EVENT is not a name -- a caller with an
    # unset variable (service-event "$SRC" started) used to append a
    # record with "source": "" and exit 0, so the junk event was silent
    # at both ends. Reject it the same loud way as every other malformed
    # input above, before appending; the sibling check-lock-sync
    # rejects its empty positional argument the same way.
    for position, value in (("SOURCE", argv[1]), ("EVENT", argv[2])):
        if not value:
            print(
                f"service-event: invalid argument: {position} must not be empty",
                file=sys.stderr,
            )
            print(USAGE, file=sys.stderr)
            return 2
    fields = {}
    for arg in argv[3:]:
        key, sep, value = arg.partition("=")
        # #913: a field that is not key=value (or has an empty key) used to
        # be silently dropped / stored under "", so the event was written
        # incomplete with exit 0. Fail loudly instead, before appending.
        if not sep or not key:
            print(
                f"service-event: invalid field {arg!r}: expected key=value",
                file=sys.stderr,
            )
            print(USAGE, file=sys.stderr)
            return 2
        # #919: ts/source/event are the record's own fields. A ts= field used
        # to silently overwrite the real timestamp via record.update(), and
        # source=/event= crashed append_event() with a TypeError traceback,
        # losing the event. Reject them the same loud way, before appending.
        if key in ("ts", "source", "event"):
            print(
                f"service-event: invalid field {arg!r}: {key!r} is a reserved field name",
                file=sys.stderr,
            )
            print(USAGE, file=sys.stderr)
            return 2
        # #1127: a duplicated field name used to silently last-win —
        # fields[key] below assigned unconditionally, so pid=1 pid=2
        # logged only pid=2 with exit 0 and the first value was recorded
        # nowhere. Reject the repeat the same loud way, before appending.
        if key in fields:
            print(
                f"service-event: duplicate field {arg!r}: {key!r} may be given only once",
                file=sys.stderr,
            )
            print(USAGE, file=sys.stderr)
            return 2
        # #935: gate on a plain ASCII integer shape, not str.isdigit() —
        # isdigit() is also true for Unicode digit characters int()
        # rejects (superscript/subscript digits), which used to crash
        # here with a traceback and lose the event. Digit-like Unicode
        # values are stored as strings, like any other non-integer.
        # Perf: len() first so over-long values short-circuit before
        # the regex runs, and the pre-compiled _INT_RE avoids the
        # per-field re.fullmatch cache lookup (~3x on this check).
        fields[key] = (
            int(value)
            if len(value) < 19 and _INT_RE.fullmatch(value)
            else value
        )
    # #934: a failed write is not success — callers that guard with
    # || true are unaffected, everyone else now gets the real signal.
    return 0 if append_event(argv[1], argv[2], **fields) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
