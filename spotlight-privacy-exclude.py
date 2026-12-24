#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Manage macOS Spotlight Search Privacy exclusions via CoreServices'
# `_MDCopyExclusionList` and `_MDSetExclusion` entry points — the same
# mechanism System Settings > Spotlight > Search Privacy uses.
#
# Why this instead of `.metadata_never_index` or `mdutil`:
#   * On modern macOS (verified 2026-12-02 on macOS 27.0.1 / 26A434),
#     `.metadata_never_index` does not stop `mds` from indexing files in an
#     ordinary subdirectory under an indexed root.
#   * `mdutil -i off` operates at the volume level (not per directory), and
#     `/System/Volumes/Data/.Spotlight-V100` is root-only.
#   * `_MDCopyExclusionList` / `_MDSetExclusion` work non-root with no GUI
#     prompt, prevent `mds` from indexing new files in the excluded folder,
#     and preserve unrelated Search Privacy entries. Even where an ancestor
#     directory is dot-prefixed (like `~/.local`), explicit Search Privacy
#     entries provide defense in depth independent of dot-prefix behavior.
#
# Because these are undocumented private CoreServices symbols, every lookup,
# call, and readback is checked explicitly: missing frameworks/symbols exit 3
# ("unsupported"), and runtime/readback/preservation failures exit 1 — never
# claiming success on an unverified or unsupported host.

from __future__ import annotations

import argparse
import ctypes
import os
import sys
import time
from typing import Iterable, Protocol, Sequence

EXIT_OK = 0
EXIT_ERROR = 1
EXIT_USAGE = 2
EXIT_UNSUPPORTED = 3

K_CF_STRING_ENCODING_UTF8 = 0x08000100
CORE_FOUNDATION_PATH = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
CORE_SERVICES_PATH = "/System/Library/Frameworks/CoreServices.framework/CoreServices"


class SpotlightError(Exception):
    """Operational failure talking to Spotlight."""


class UnsupportedSpotlightAPIError(SpotlightError):
    """Host does not expose the expected macOS CoreServices Spotlight symbols."""


class SpotlightBackend(Protocol):
    def list_exclusions(self) -> list[str]: ...
    def set_exclusion(self, path: str, excluded: bool) -> None: ...


class CoreServicesBackend:
    """Native macOS CoreServices backend using _MDCopyExclusionList / _MDSetExclusion."""

    def __init__(
        self,
        *,
        platform: str | None = None,
        dlopen=ctypes.CDLL,
        sleep=time.sleep,
        read_attempts: int = 3,
    ) -> None:
        host_platform = sys.platform if platform is None else platform
        if host_platform != "darwin":
            raise UnsupportedSpotlightAPIError(
                f"Spotlight Search Privacy API is unsupported on platform {host_platform!r} (requires macOS)"
            )

        self._sleep = sleep
        self._read_attempts = max(1, read_attempts)

        try:
            self._cf = dlopen(CORE_FOUNDATION_PATH)
        except OSError as exc:
            raise UnsupportedSpotlightAPIError(
                f"unable to load CoreFoundation ({CORE_FOUNDATION_PATH}): {exc}"
            ) from exc

        try:
            self._cs = dlopen(CORE_SERVICES_PATH)
        except OSError as exc:
            raise UnsupportedSpotlightAPIError(
                f"unable to load CoreServices ({CORE_SERVICES_PATH}): {exc}"
            ) from exc

        try:
            self._cf_str_create = self._cf.CFStringCreateWithCString
            self._cf_str_get_len = self._cf.CFStringGetLength
            self._cf_str_max_size = self._cf.CFStringGetMaximumSizeForEncoding
            self._cf_str_get_cstr = self._cf.CFStringGetCString
            self._cf_array_count = self._cf.CFArrayGetCount
            self._cf_array_get = self._cf.CFArrayGetValueAtIndex
            self._cf_get_type_id = self._cf.CFGetTypeID
            self._cf_array_type_id = self._cf.CFArrayGetTypeID
            self._cf_string_type_id = self._cf.CFStringGetTypeID
            self._cf_release = self._cf.CFRelease
            self._md_copy_exclusions = self._cs._MDCopyExclusionList
            self._md_set_exclusion = self._cs._MDSetExclusion
        except AttributeError as exc:
            raise UnsupportedSpotlightAPIError(
                f"required CoreFoundation/CoreServices Spotlight symbol unavailable: {exc}"
            ) from exc

        self._cf_str_create.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
        self._cf_str_create.restype = ctypes.c_void_p
        self._cf_str_get_len.argtypes = [ctypes.c_void_p]
        self._cf_str_get_len.restype = ctypes.c_long
        self._cf_str_max_size.argtypes = [ctypes.c_long, ctypes.c_uint32]
        self._cf_str_max_size.restype = ctypes.c_long
        self._cf_str_get_cstr.argtypes = [
            ctypes.c_void_p,
            ctypes.c_char_p,
            ctypes.c_long,
            ctypes.c_uint32,
        ]
        self._cf_str_get_cstr.restype = ctypes.c_bool
        self._cf_array_count.argtypes = [ctypes.c_void_p]
        self._cf_array_count.restype = ctypes.c_long
        self._cf_array_get.argtypes = [ctypes.c_void_p, ctypes.c_long]
        self._cf_array_get.restype = ctypes.c_void_p
        self._cf_get_type_id.argtypes = [ctypes.c_void_p]
        self._cf_get_type_id.restype = ctypes.c_ulong
        self._cf_array_type_id.argtypes = []
        self._cf_array_type_id.restype = ctypes.c_ulong
        self._cf_string_type_id.argtypes = []
        self._cf_string_type_id.restype = ctypes.c_ulong
        self._cf_release.argtypes = [ctypes.c_void_p]
        self._cf_release.restype = None

        self._md_copy_exclusions.argtypes = []
        self._md_copy_exclusions.restype = ctypes.c_void_p
        self._md_set_exclusion.argtypes = [ctypes.c_void_p, ctypes.c_uint8]
        self._md_set_exclusion.restype = ctypes.c_int32

    def list_exclusions(self) -> list[str]:
        arr = None
        for attempt in range(1, self._read_attempts + 1):
            arr = self._md_copy_exclusions()
            if arr:
                break
            if attempt < self._read_attempts:
                self._sleep(0.1 * attempt)
        if not arr:
            raise SpotlightError(
                f"_MDCopyExclusionList returned NULL after {self._read_attempts} attempt(s)"
            )

        try:
            array_type = int(self._cf_array_type_id())
            actual_type = int(self._cf_get_type_id(arr))
            if actual_type != array_type:
                raise SpotlightError(
                    f"_MDCopyExclusionList returned unexpected CFTypeID {actual_type} (expected CFArray {array_type})"
                )
            string_type = int(self._cf_string_type_id())
            count = int(self._cf_array_count(arr))
            if count < 0:
                raise SpotlightError(f"_MDCopyExclusionList returned negative count {count}")
            items: list[str] = []
            for idx in range(count):
                cf_str = self._cf_array_get(arr, idx)
                if not cf_str:
                    raise SpotlightError(
                        f"_MDCopyExclusionList entry {idx} is NULL"
                    )
                entry_type = int(self._cf_get_type_id(cf_str))
                if entry_type != string_type:
                    raise SpotlightError(
                        f"_MDCopyExclusionList entry {idx} has unexpected CFTypeID {entry_type} (expected CFString {string_type})"
                    )
                length = int(self._cf_str_get_len(cf_str))
                buf_size = int(self._cf_str_max_size(length, K_CF_STRING_ENCODING_UTF8)) + 1
                if buf_size <= 0:
                    raise SpotlightError(
                        f"invalid UTF-8 buffer size {buf_size} for exclusion entry {idx}"
                    )
                buf = ctypes.create_string_buffer(buf_size)
                ok = self._cf_str_get_cstr(cf_str, buf, buf_size, K_CF_STRING_ENCODING_UTF8)
                if not ok:
                    raise SpotlightError(
                        f"failed to decode UTF-8 exclusion entry {idx} from CoreFoundation"
                    )
                try:
                    items.append(buf.value.decode("utf-8"))
                except UnicodeDecodeError as exc:
                    raise SpotlightError(
                        f"invalid UTF-8 bytes in exclusion entry {idx}: {exc}"
                    ) from exc
            return items
        finally:
            self._cf_release(arr)

    def set_exclusion(self, path: str, excluded: bool) -> None:
        if "\x00" in path:
            # CFStringCreateWithCString would truncate at the NUL
            # and exclude the prefix instead (#2764).
            raise SpotlightError(f"path contains a NUL byte: {path!r}")
        try:
            encoded = path.encode("utf-8")
        except UnicodeEncodeError as exc:
            raise SpotlightError(f"path is not valid UTF-8: {path!r}") from exc
        cf_path = self._cf_str_create(None, encoded, K_CF_STRING_ENCODING_UTF8)
        if not cf_path:
            raise SpotlightError(f"CFStringCreateWithCString returned NULL for {path}")
        try:
            status = int(self._md_set_exclusion(cf_path, 1 if excluded else 0))
        finally:
            self._cf_release(cf_path)
        if status != 0:
            action = "add" if excluded else "remove"
            raise SpotlightError(
                f"_MDSetExclusion failed to {action} {path} (status {status})"
            )


def _strip_trailing_sep(path: str) -> str:
    stripped = path.rstrip(os.sep)
    return stripped if stripped else os.sep


def _normalize_entry(entry: str) -> str:
    # Stored entries may carry a trailing separator (#2787): another
    # tool (or an older version) can record "/path/to/dir/" where the
    # canonical target here is "/path/to/dir". Compare normalized, or
    # check reports a false "not excluded", add duplicates the entry,
    # and remove silently exits 0 without dropping the stale entry.
    return _strip_trailing_sep(entry) if entry else entry


def _canonicalize_target(raw_path: str, *, allow_missing: bool) -> str:
    if not raw_path or not raw_path.strip():
        raise SpotlightError("target path must not be empty")
    if "\x00" in raw_path:
        # CFStringCreateWithCString stops at the NUL (#2764): the
        # backend would exclude the prefix path, not the named one.
        raise SpotlightError(f"target path contains a NUL byte: {raw_path!r}")
    expanded = os.path.expanduser(raw_path)
    if not allow_missing and os.path.realpath(expanded) == os.sep:
        # The filesystem root (#2764) is never a per-directory
        # Search Privacy exclusion; "/", "/.", "//" and symlink
        # routes to it all realpath here. Remove mode
        # (allow_missing) stays allowed so a root entry that somehow
        # exists can still be cleaned up.
        raise SpotlightError(
            f"refusing to exclude the filesystem root: {raw_path}"
        )
    leaf_check = _strip_trailing_sep(expanded)
    if allow_missing:
        # Remove mode is stale-entry cleanup (#2728): the excluded
        # directory may since have been deleted (already allowed),
        # replaced by a regular file, or replaced by a symlink. None
        # of those may block removing the entry. Resolve only the
        # parent and join the leaf verbatim -- resolving a leaf
        # symlink would name its target and remove the target's
        # exclusion instead of this path's stale entry.
        parent, leaf = os.path.split(leaf_check)
        if leaf in ("", ".", ".."):
            return os.path.realpath(expanded)
        return os.path.join(os.path.realpath(parent or "."), leaf)
    if os.path.islink(leaf_check):
        raise SpotlightError(f"refusing symlinked target path: {raw_path}")
    if not os.path.exists(expanded):
        if allow_missing:
            return os.path.realpath(expanded)
        raise SpotlightError(f"target directory does not exist: {raw_path}")
    if not os.path.isdir(expanded):
        raise SpotlightError(f"target path is not a directory: {raw_path}")
    return os.path.realpath(expanded)


def reconcile_paths(
    raw_paths: Sequence[str],
    backend: SpotlightBackend,
    *,
    mode: str = "add",
    out=None,
    err=None,
) -> int:
    """Apply or verify Spotlight Search Privacy exclusions for raw_paths.

    Modes:
      - "add": ensure each path is excluded, preserving unrelated entries
      - "check": verify each path is currently excluded without mutating
      - "remove": remove each path from exclusions, preserving unrelated entries
    """
    stdout = sys.stdout if out is None else out
    stderr = sys.stderr if err is None else err

    if mode not in ("add", "check", "remove"):
        raise ValueError(f"invalid mode: {mode!r}")

    allow_missing = mode == "remove"
    resolved: list[tuple[str, str]] = []
    failures: list[str] = []

    for raw in raw_paths:
        try:
            canon = _canonicalize_target(raw, allow_missing=allow_missing)
            resolved.append((raw, canon))
        except SpotlightError as exc:
            msg = f"spotlight-privacy-exclude: {exc}"
            print(msg, file=stderr)
            failures.append(msg)

    try:
        initial = backend.list_exclusions()
    except UnsupportedSpotlightAPIError as exc:
        print(f"spotlight-privacy-exclude: unsupported: {exc}", file=stderr)
        return EXIT_UNSUPPORTED
    except SpotlightError as exc:
        print(f"spotlight-privacy-exclude: {exc}", file=stderr)
        return EXIT_ERROR

    # Remember each entry's stored spellings (#2787): remove must name
    # the entry as stored (e.g. with its trailing separator) for the
    # backend to drop that entry. One exclusion can be stored under
    # several spellings at once ("/path" and "/path/", #2852); keep
    # them all, or remove drops only the first and the readback still
    # contains the rest, failing every rerun the same way.
    stored_spellings: dict[str, list[str]] = {}
    for entry in initial:
        spellings = stored_spellings.setdefault(_normalize_entry(entry), [])
        if entry not in spellings:
            spellings.append(entry)
    current = set(stored_spellings)
    target_set = {canon for _, canon in resolved}
    # Every pre-existing Search Privacy entry outside the paths being removed
    # must still be present after each mutation.
    preserved = set(current) if mode != "remove" else (current - target_set)

    for _raw, canon in resolved:
        if mode == "check":
            if canon in current:
                print(f"excluded: {canon}", file=stdout)
            else:
                msg = f"spotlight-privacy-exclude: not excluded: {canon}"
                print(msg, file=stderr)
                failures.append(msg)
            continue

        if mode == "add":
            if canon in current:
                continue
            try:
                backend.set_exclusion(canon, True)
                after = backend.list_exclusions()
            except UnsupportedSpotlightAPIError as exc:
                print(f"spotlight-privacy-exclude: unsupported: {exc}", file=stderr)
                return EXIT_UNSUPPORTED
            except SpotlightError as exc:
                msg = f"spotlight-privacy-exclude: {exc}"
                print(msg, file=stderr)
                failures.append(msg)
                continue

            after_set = {_normalize_entry(entry) for entry in after}
            if canon not in after_set:
                msg = f"spotlight-privacy-exclude: Spotlight did not retain exclusion for {canon} on readback"
                print(msg, file=stderr)
                failures.append(msg)
                continue

            dropped = sorted(preserved - after_set)
            if dropped:
                msg = (
                    "spotlight-privacy-exclude: unrelated Search Privacy entries "
                    f"disappeared after excluding {canon}: {', '.join(dropped)}"
                )
                print(msg, file=stderr)
                failures.append(msg)
                current = after_set
                preserved &= after_set
                continue

            print(f"added: {canon}", file=stdout)
            current = after_set
            preserved.add(canon)
            continue

        # mode == "remove"
        if canon not in current:
            continue
        try:
            # Drop every stored spelling of this exclusion (#2852),
            # not just the first one remembered.
            for spelling in stored_spellings.get(canon, [canon]):
                backend.set_exclusion(spelling, False)
            after = backend.list_exclusions()
        except UnsupportedSpotlightAPIError as exc:
            print(f"spotlight-privacy-exclude: unsupported: {exc}", file=stderr)
            return EXIT_UNSUPPORTED
        except SpotlightError as exc:
            msg = f"spotlight-privacy-exclude: {exc}"
            print(msg, file=stderr)
            failures.append(msg)
            continue

        after_set = {_normalize_entry(entry) for entry in after}
        if canon in after_set:
            msg = f"spotlight-privacy-exclude: Spotlight retained {canon} after removal"
            print(msg, file=stderr)
            failures.append(msg)
            continue

        dropped = sorted(preserved - after_set)
        if dropped:
            msg = (
                "spotlight-privacy-exclude: unrelated Search Privacy entries "
                f"disappeared after removing {canon}: {', '.join(dropped)}"
            )
            print(msg, file=stderr)
            failures.append(msg)
            current = after_set
            continue

        print(f"removed: {canon}", file=stdout)
        current = after_set

    return EXIT_ERROR if failures else EXIT_OK


def parse_args(argv: Iterable[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="spotlight-privacy-exclude",
        description=(
            "Manage macOS Spotlight Search Privacy exclusions via CoreServices "
            "_MDCopyExclusionList / _MDSetExclusion."
        ),
    )
    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument(
        "--check",
        action="store_true",
        help="Verify that all given directories are excluded without modifying Spotlight.",
    )
    mode_group.add_argument(
        "--remove",
        action="store_true",
        help="Remove the given paths from Spotlight Search Privacy exclusions.",
    )
    parser.add_argument(
        "paths",
        nargs="+",
        metavar="DIR",
        help="Directory path(s) to exclude, check, or remove.",
    )
    return parser.parse_args(list(argv))


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    mode = "check" if args.check else ("remove" if args.remove else "add")
    try:
        backend = CoreServicesBackend()
    except UnsupportedSpotlightAPIError as exc:
        print(f"spotlight-privacy-exclude: unsupported: {exc}", file=sys.stderr)
        return EXIT_UNSUPPORTED
    return reconcile_paths(args.paths, backend, mode=mode)


if __name__ == "__main__":
    raise SystemExit(main())
