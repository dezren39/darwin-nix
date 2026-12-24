#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Unit tests for spotlight-privacy-exclude.py."""

from __future__ import annotations

import ctypes
import importlib.util
import io
import os
import pathlib
import tempfile
import types
import unittest
from unittest import mock

SCRIPT_PATH = pathlib.Path(__file__).with_name("spotlight-privacy-exclude.py")
SPEC = importlib.util.spec_from_file_location("spotlight_privacy_exclude", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)

FAKE_CF_ARRAY_TYPE = 19
FAKE_CF_STRING_TYPE = 7
FAKE_CF_URL_TYPE = 29


class FakeBackend:
    """In-memory Spotlight Search Privacy backend for deterministic tests."""

    def __init__(
        self,
        initial: list[str] | None = None,
        *,
        fail_list: Exception | None = None,
        fail_set_paths: dict[str, Exception] | None = None,
        drop_on_readback: set[str] | None = None,
        clobber_unrelated_on_add: bool = False,
        clobber_on_second_add: bool = False,
        clobber_unrelated_on_remove: bool = False,
        retain_on_remove: set[str] | None = None,
    ) -> None:
        self.entries: list[str] = list(initial or [])
        self.fail_list = fail_list
        self.fail_set_paths = dict(fail_set_paths or {})
        self.drop_on_readback = set(drop_on_readback or ())
        self.clobber_unrelated_on_add = clobber_unrelated_on_add
        self.clobber_on_second_add = clobber_on_second_add
        self.clobber_unrelated_on_remove = clobber_unrelated_on_remove
        self.retain_on_remove = set(retain_on_remove or ())
        self.set_calls: list[tuple[str, bool]] = []

    def list_exclusions(self) -> list[str]:
        if self.fail_list is not None:
            raise self.fail_list
        return list(self.entries)

    def set_exclusion(self, path: str, excluded: bool) -> None:
        self.set_calls.append((path, excluded))
        if path in self.fail_set_paths:
            raise self.fail_set_paths[path]
        if excluded:
            if self.clobber_unrelated_on_add:
                self.entries = [path]
                return
            if self.clobber_on_second_add and len(self.set_calls) >= 2:
                self.entries = [path]
                return
            if path in self.drop_on_readback:
                return
            if path not in self.entries:
                self.entries.append(path)
        else:
            if self.clobber_unrelated_on_remove:
                self.entries = []
                return
            if path in self.retain_on_remove:
                return
            self.entries = [item for item in self.entries if item != path]


def make_fake_cf_env(
    *,
    array_items: list[bytes | None] | None = None,
    array_type_id: int = FAKE_CF_ARRAY_TYPE,
    item_type_ids: dict[int, int] | None = None,
    copy_returns: list[int | None] | None = None,
    set_status: int = 0,
    cstr_fail_index: int | None = None,
    create_returns_null: bool = False,
):
    """Build fake CoreFoundation + CoreServices libraries with handle tracking."""
    handles: dict[int, tuple[str, object]] = {}
    released: list[int] = []
    set_calls: list[tuple[bytes, int]] = []
    observed_buf_sizes: list[int] = []
    copy_calls = {"count": 0}
    next_id = {"value": 100}
    item_types = dict(item_type_ids or {})

    def alloc(kind: str, payload: object) -> int:
        hid = next_id["value"]
        next_id["value"] += 1
        handles[hid] = (kind, payload)
        return hid

    def make_fn(func):
        def wrapper(*args):
            return func(*args)

        wrapper.argtypes = None
        wrapper.restype = None
        return wrapper

    def cf_str_create(_alloc, raw_bytes: bytes, encoding: int):
        assert encoding == MOD.K_CF_STRING_ENCODING_UTF8
        if create_returns_null:
            return None
        return alloc("string", bytes(raw_bytes))

    def cf_str_get_len(hid: int) -> int:
        kind, payload = handles[hid]
        assert kind == "string"
        assert isinstance(payload, bytes)
        return len(payload)

    def cf_str_max_size(length: int, encoding: int) -> int:
        assert encoding == MOD.K_CF_STRING_ENCODING_UTF8
        return length

    def cf_str_get_cstr(hid: int, buf, buf_size: int, encoding: int) -> bool:
        assert encoding == MOD.K_CF_STRING_ENCODING_UTF8
        observed_buf_sizes.append(buf_size)
        kind, payload = handles[hid]
        assert kind == "string"
        assert isinstance(payload, bytes)
        if cstr_fail_index is not None and handles[hid][1] == array_items[cstr_fail_index]:
            return False
        # Require room for the trailing NUL byte (kills dropping "+ 1").
        if buf_size < len(payload) + 1:
            return False
        ctypes.memmove(buf, payload + b"\x00", len(payload) + 1)
        return True

    def cf_array_count(hid: int) -> int:
        kind, payload = handles[hid]
        assert kind == "array"
        assert isinstance(payload, list)
        return len(payload)

    def cf_array_get(hid: int, idx: int):
        kind, payload = handles[hid]
        assert kind == "array"
        assert isinstance(payload, list)
        return payload[idx]

    def cf_get_type_id(hid: int) -> int:
        kind, _payload = handles[hid]
        if kind == "array":
            return array_type_id
        if kind.startswith("type:"):
            return int(kind.split(":", 1)[1])
        return FAKE_CF_STRING_TYPE

    def cf_release(hid: int) -> None:
        assert hid in handles, f"CFRelease called on unknown handle {hid}"
        released.append(hid)

    def md_copy_exclusions():
        idx = copy_calls["count"]
        copy_calls["count"] += 1
        if copy_returns is not None:
            ret = copy_returns[min(idx, len(copy_returns) - 1)]
            if ret is None:
                return None
        elem_handles: list[int | None] = []
        for i, item in enumerate(array_items or []):
            if item is None:
                elem_handles.append(None)
            elif i in item_types:
                elem_handles.append(alloc(f"type:{item_types[i]}", item))
            else:
                elem_handles.append(alloc("string", item))
        return alloc("array", elem_handles)

    def md_set_exclusion(hid: int, flag: int) -> int:
        kind, payload = handles[hid]
        assert kind == "string"
        assert isinstance(payload, bytes)
        set_calls.append((payload, flag))
        return set_status

    def dlopen(path: str):
        ns = types.SimpleNamespace()
        if "CoreFoundation" in path:
            ns.CFStringCreateWithCString = make_fn(cf_str_create)
            ns.CFStringGetLength = make_fn(cf_str_get_len)
            ns.CFStringGetMaximumSizeForEncoding = make_fn(cf_str_max_size)
            ns.CFStringGetCString = make_fn(cf_str_get_cstr)
            ns.CFArrayGetCount = make_fn(cf_array_count)
            ns.CFArrayGetValueAtIndex = make_fn(cf_array_get)
            ns.CFGetTypeID = make_fn(cf_get_type_id)
            ns.CFArrayGetTypeID = make_fn(lambda: FAKE_CF_ARRAY_TYPE)
            ns.CFStringGetTypeID = make_fn(lambda: FAKE_CF_STRING_TYPE)
            ns.CFRelease = make_fn(cf_release)
        else:
            ns._MDCopyExclusionList = make_fn(md_copy_exclusions)
            ns._MDSetExclusion = make_fn(md_set_exclusion)
        return ns

    state = types.SimpleNamespace(
        handles=handles,
        released=released,
        set_calls=set_calls,
        observed_buf_sizes=observed_buf_sizes,
        copy_calls=copy_calls,
    )
    return dlopen, state


class SpotlightPrivacyExcludeTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self._tmp.name)
        self.worktree = self.root / "worktree"
        self.tmp_dir = self.root / "tmp"
        self.worktree.mkdir()
        self.tmp_dir.mkdir()
        self.canon_worktree = os.path.realpath(self.worktree)
        self.canon_tmp = os.path.realpath(self.tmp_dir)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_add_preserves_unrelated_entries_and_is_idempotent(self) -> None:
        unrelated = ["/Users/example/PreExistingA", "/Users/example/PreExistingB"]
        backend = FakeBackend(initial=unrelated)
        out, err = io.StringIO(), io.StringIO()

        rc = MOD.reconcile_paths(
            [str(self.worktree), str(self.tmp_dir)], backend, mode="add", out=out, err=err
        )
        self.assertEqual(rc, MOD.EXIT_OK, err.getvalue())
        self.assertEqual(err.getvalue(), "")
        self.assertIn(f"added: {self.canon_worktree}", out.getvalue())
        self.assertIn(f"added: {self.canon_tmp}", out.getvalue())
        self.assertEqual(
            backend.entries,
            unrelated + [self.canon_worktree, self.canon_tmp],
        )
        self.assertEqual(
            backend.set_calls,
            [(self.canon_worktree, True), (self.canon_tmp, True)],
        )

        # Second run is a clean idempotent no-op with zero mutations.
        out2, err2 = io.StringIO(), io.StringIO()
        rc2 = MOD.reconcile_paths(
            [str(self.worktree), str(self.tmp_dir)], backend, mode="add", out=out2, err=err2
        )
        self.assertEqual(rc2, MOD.EXIT_OK)
        self.assertEqual(out2.getvalue(), "")
        self.assertEqual(err2.getvalue(), "")
        self.assertEqual(len(backend.set_calls), 2)

    def test_second_add_dropping_first_added_entry_fails_visibly(self) -> None:
        # Kills dropping `preserved.add(canon)` during multi-path adds.
        backend = FakeBackend(clobber_on_second_add=True)
        out, err = io.StringIO(), io.StringIO()
        rc = MOD.reconcile_paths(
            [str(self.worktree), str(self.tmp_dir)], backend, mode="add", out=out, err=err
        )
        self.assertEqual(rc, MOD.EXIT_ERROR)
        self.assertIn("unrelated Search Privacy entries disappeared", err.getvalue())
        self.assertIn(self.canon_worktree, err.getvalue())

    def test_check_mode_is_read_only_and_reports_missing(self) -> None:
        backend = FakeBackend(initial=[self.canon_worktree])
        out, err = io.StringIO(), io.StringIO()

        rc = MOD.reconcile_paths(
            [str(self.worktree), str(self.tmp_dir)], backend, mode="check", out=out, err=err
        )
        self.assertEqual(rc, MOD.EXIT_ERROR)
        self.assertEqual(backend.set_calls, [])
        self.assertIn(f"excluded: {self.canon_worktree}", out.getvalue())
        self.assertIn(f"not excluded: {self.canon_tmp}", err.getvalue())

        # Once both are present, --check exits 0 and makes no mutations.
        backend.entries.append(self.canon_tmp)
        out2, err2 = io.StringIO(), io.StringIO()
        rc2 = MOD.reconcile_paths(
            [str(self.worktree), str(self.tmp_dir)], backend, mode="check", out=out2, err=err2
        )
        self.assertEqual(rc2, MOD.EXIT_OK)
        self.assertEqual(err2.getvalue(), "")
        self.assertEqual(backend.set_calls, [])

    def test_remove_preserves_unrelated_allows_missing_dir_and_is_idempotent(self) -> None:
        unrelated = "/Users/example/KeepMe"
        already_deleted = self.root / "deleted-after-exclude"
        canon_deleted = os.path.realpath(already_deleted)
        backend = FakeBackend(initial=[unrelated, self.canon_worktree, canon_deleted])
        out, err = io.StringIO(), io.StringIO()

        rc = MOD.reconcile_paths(
            [str(self.worktree), str(already_deleted), str(self.tmp_dir)],
            backend,
            mode="remove",
            out=out,
            err=err,
        )
        self.assertEqual(rc, MOD.EXIT_OK, err.getvalue())
        self.assertEqual(backend.entries, [unrelated])
        self.assertIn(f"removed: {self.canon_worktree}", out.getvalue())
        self.assertIn(f"removed: {canon_deleted}", out.getvalue())
        self.assertEqual(
            backend.set_calls,
            [(self.canon_worktree, False), (canon_deleted, False)],
        )

    def test_remove_allows_file_or_symlink_replacement(self) -> None:
        # #2728: remove is stale-entry cleanup. An excluded directory
        # replaced by a regular file or by a symlink must still be
        # removable; the symlink's target entry must not be touched.
        replaced_file = self.root / "replaced-by-file"
        replaced_file.write_text("hi\n", encoding="utf-8")
        replaced_link = self.root / "replaced-by-link"
        replaced_link.symlink_to(self.worktree)
        canon_file = os.path.join(os.path.realpath(self.root), "replaced-by-file")
        canon_link = os.path.join(os.path.realpath(self.root), "replaced-by-link")
        backend = FakeBackend(
            initial=[canon_file, canon_link, self.canon_worktree]
        )
        out, err = io.StringIO(), io.StringIO()
        rc = MOD.reconcile_paths(
            [str(replaced_file), str(replaced_link)],
            backend,
            mode="remove",
            out=out,
            err=err,
        )
        self.assertEqual(rc, MOD.EXIT_OK, err.getvalue())
        self.assertEqual(backend.entries, [self.canon_worktree])
        self.assertEqual(
            backend.set_calls, [(canon_file, False), (canon_link, False)]
        )

    def test_trailing_slash_stored_entry_is_recognized(self) -> None:
        # #2787: a stored "/path/" entry names the same exclusion as
        # the canonical "/path": check sees it, add does not duplicate
        # it, and remove drops it by its stored spelling.
        stored = self.canon_worktree + "/"
        backend = FakeBackend(initial=[stored])
        out, err = io.StringIO(), io.StringIO()
        rc = MOD.reconcile_paths(
            [str(self.worktree)], backend, mode="check", out=out, err=err
        )
        self.assertEqual(rc, MOD.EXIT_OK, err.getvalue())
        self.assertIn(f"excluded: {self.canon_worktree}", out.getvalue())
        self.assertEqual(backend.set_calls, [])

        rc = MOD.reconcile_paths(
            [str(self.worktree)], backend, mode="add", out=io.StringIO(), err=io.StringIO()
        )
        self.assertEqual(rc, MOD.EXIT_OK)
        self.assertEqual(backend.set_calls, [])
        self.assertEqual(backend.entries, [stored])

        out, err = io.StringIO(), io.StringIO()
        rc = MOD.reconcile_paths(
            [str(self.worktree)], backend, mode="remove", out=out, err=err
        )
        self.assertEqual(rc, MOD.EXIT_OK, err.getvalue())
        self.assertEqual(backend.set_calls, [(stored, False)])
        self.assertEqual(backend.entries, [])

    def test_remove_drops_duplicate_stored_spellings(self) -> None:
        # #2852: one exclusion stored under both spellings (canonical
        # and trailing-separator, #2787). Remove must drop both;
        # dropping only the first left the second in the readback, so
        # remove reported "retained after removal" and exited 1 on
        # every rerun, never clearing the stale duplicate.
        backend = FakeBackend(
            initial=[self.canon_worktree, self.canon_worktree + "/"]
        )
        out, err = io.StringIO(), io.StringIO()
        rc = MOD.reconcile_paths(
            [str(self.worktree)], backend, mode="remove", out=out, err=err
        )
        self.assertEqual(rc, MOD.EXIT_OK, err.getvalue())
        self.assertEqual(
            backend.set_calls,
            [(self.canon_worktree, False), (self.canon_worktree + "/", False)],
        )
        self.assertEqual(backend.entries, [])

    def test_remove_failures_retained_and_unrelated_dropped(self) -> None:
        backend_retained = FakeBackend(
            initial=[self.canon_worktree],
            retain_on_remove={self.canon_worktree},
        )
        out, err = io.StringIO(), io.StringIO()
        rc = MOD.reconcile_paths(
            [str(self.worktree)], backend_retained, mode="remove", out=out, err=err
        )
        self.assertEqual(rc, MOD.EXIT_ERROR)
        self.assertIn(f"Spotlight retained {self.canon_worktree} after removal", err.getvalue())

        backend_clobber = FakeBackend(
            initial=["/Users/example/KeepMe", self.canon_worktree],
            clobber_unrelated_on_remove=True,
        )
        out2, err2 = io.StringIO(), io.StringIO()
        rc2 = MOD.reconcile_paths(
            [str(self.worktree)], backend_clobber, mode="remove", out=out2, err=err2
        )
        self.assertEqual(rc2, MOD.EXIT_ERROR)
        self.assertIn("unrelated Search Privacy entries disappeared", err2.getvalue())
        self.assertIn("/Users/example/KeepMe", err2.getvalue())

    def test_readback_missing_exclusion_fails_visibly(self) -> None:
        backend = FakeBackend(drop_on_readback={self.canon_worktree})
        out, err = io.StringIO(), io.StringIO()

        rc = MOD.reconcile_paths(
            [str(self.worktree), str(self.tmp_dir)], backend, mode="add", out=out, err=err
        )
        self.assertEqual(rc, MOD.EXIT_ERROR)
        self.assertIn(f"did not retain exclusion for {self.canon_worktree}", err.getvalue())
        # Continues to the second path rather than aborting early.
        self.assertIn(self.canon_tmp, backend.entries)

    def test_unrelated_entry_disappearance_fails_visibly(self) -> None:
        backend = FakeBackend(
            initial=["/Users/example/PreExisting"],
            clobber_unrelated_on_add=True,
        )
        out, err = io.StringIO(), io.StringIO()

        rc = MOD.reconcile_paths([str(self.worktree)], backend, mode="add", out=out, err=err)
        self.assertEqual(rc, MOD.EXIT_ERROR)
        self.assertIn("unrelated Search Privacy entries disappeared", err.getvalue())
        self.assertIn("/Users/example/PreExisting", err.getvalue())

    def test_set_exclusion_error_continues_and_exits_nonzero(self) -> None:
        backend = FakeBackend(
            fail_set_paths={
                self.canon_worktree: MOD.SpotlightError(
                    f"_MDSetExclusion failed to add {self.canon_worktree} (status -1)"
                )
            }
        )
        out, err = io.StringIO(), io.StringIO()

        rc = MOD.reconcile_paths(
            [str(self.worktree), str(self.tmp_dir)], backend, mode="add", out=out, err=err
        )
        self.assertEqual(rc, MOD.EXIT_ERROR)
        self.assertIn("status -1", err.getvalue())
        self.assertIn(self.canon_tmp, backend.entries)

    def test_unsupported_api_exits_3_on_list_midloop_and_main(self) -> None:
        backend_list = FakeBackend(
            fail_list=MOD.UnsupportedSpotlightAPIError("missing _MDCopyExclusionList")
        )
        out, err = io.StringIO(), io.StringIO()
        rc = MOD.reconcile_paths([str(self.worktree)], backend_list, mode="add", out=out, err=err)
        self.assertEqual(rc, MOD.EXIT_UNSUPPORTED)
        self.assertIn("unsupported:", err.getvalue())

        # Mid-loop UnsupportedSpotlightAPIError during add and remove.
        backend_add = FakeBackend(
            fail_set_paths={
                self.canon_worktree: MOD.UnsupportedSpotlightAPIError("missing _MDSetExclusion")
            }
        )
        out2, err2 = io.StringIO(), io.StringIO()
        rc2 = MOD.reconcile_paths([str(self.worktree)], backend_add, mode="add", out=out2, err=err2)
        self.assertEqual(rc2, MOD.EXIT_UNSUPPORTED)
        self.assertIn("unsupported:", err2.getvalue())

        backend_rm = FakeBackend(
            initial=[self.canon_worktree],
            fail_set_paths={
                self.canon_worktree: MOD.UnsupportedSpotlightAPIError("missing _MDSetExclusion")
            },
        )
        out3, err3 = io.StringIO(), io.StringIO()
        rc3 = MOD.reconcile_paths(
            [str(self.worktree)], backend_rm, mode="remove", out=out3, err=err3
        )
        self.assertEqual(rc3, MOD.EXIT_UNSUPPORTED)
        self.assertIn("unsupported:", err3.getvalue())

        # main() returns EXIT_UNSUPPORTED (3) when backend init raises unsupported.
        err4 = io.StringIO()
        with (
            mock.patch.object(
                MOD,
                "CoreServicesBackend",
                side_effect=MOD.UnsupportedSpotlightAPIError("non-macOS"),
            ),
            mock.patch.object(MOD.sys, "stderr", err4),
        ):
            rc4 = MOD.main([str(self.worktree)])
        self.assertEqual(rc4, MOD.EXIT_UNSUPPORTED)
        self.assertIn("unsupported: non-macOS", err4.getvalue())

    def test_path_validation_rejects_missing_file_symlink_and_empty(self) -> None:
        missing = self.root / "missing"
        regular_file = self.root / "not-a-dir"
        regular_file.write_text("hi\n", encoding="utf-8")
        symlink_dir = self.root / "link-to-dir"
        symlink_dir.symlink_to(self.worktree)

        backend = FakeBackend()
        out, err = io.StringIO(), io.StringIO()
        rc = MOD.reconcile_paths(
            ["", str(missing), str(regular_file), str(symlink_dir), str(self.tmp_dir)],
            backend,
            mode="add",
            out=out,
            err=err,
        )
        self.assertEqual(rc, MOD.EXIT_ERROR)
        stderr = err.getvalue()
        self.assertIn("must not be empty", stderr)
        self.assertIn("does not exist", stderr)
        self.assertIn("not a directory", stderr)
        self.assertIn("refusing symlinked target path", stderr)
        # Valid path was still processed and symlink target was never added.
        self.assertEqual(backend.entries, [self.canon_tmp])
        self.assertEqual(backend.set_calls, [(self.canon_tmp, True)])

    def test_root_and_nul_paths_refused_but_root_removable(self) -> None:
        # #2764: "/" (and "/." realpathing to it) is never a
        # per-directory exclusion; a NUL-bearing path would be
        # truncated by CFStringCreateWithCString to its prefix.
        backend = FakeBackend()
        out, err = io.StringIO(), io.StringIO()
        rc = MOD.reconcile_paths(
            ["/", "/.", f"{self.worktree}\x00evil", str(self.tmp_dir)],
            backend,
            mode="add",
            out=out,
            err=err,
        )
        self.assertEqual(rc, MOD.EXIT_ERROR)
        self.assertIn("refusing to exclude the filesystem root", err.getvalue())
        self.assertIn("NUL byte", err.getvalue())
        # Only the valid path was excluded; no prefix of the
        # NUL-bearing path was touched.
        self.assertEqual(backend.entries, [self.canon_tmp])
        self.assertEqual(backend.set_calls, [(self.canon_tmp, True)])

        # Check mode refuses the root too.
        out2, err2 = io.StringIO(), io.StringIO()
        rc2 = MOD.reconcile_paths(
            ["/"], backend, mode="check", out=out2, err=err2
        )
        self.assertEqual(rc2, MOD.EXIT_ERROR)
        self.assertIn("filesystem root", err2.getvalue())

        # Remove mode stays allowed for a root entry that somehow
        # exists, so it can be cleaned up.
        backend_root = FakeBackend(initial=["/", self.canon_tmp])
        out3, err3 = io.StringIO(), io.StringIO()
        rc3 = MOD.reconcile_paths(
            ["/"], backend_root, mode="remove", out=out3, err=err3
        )
        self.assertEqual(rc3, MOD.EXIT_OK, err3.getvalue())
        self.assertEqual(backend_root.entries, [self.canon_tmp])

    def test_core_services_backend_decode_and_set_with_release_checks(self) -> None:
        dlopen, state = make_fake_cf_env(
            array_items=[b"/Users/example/One", b"/Users/example/Two"],
            set_status=0,
        )
        backend = MOD.CoreServicesBackend(platform="darwin", dlopen=dlopen, sleep=lambda _: None)

        items = backend.list_exclusions()
        self.assertEqual(items, ["/Users/example/One", "/Users/example/Two"])
        self.assertEqual(state.observed_buf_sizes, [len(b"/Users/example/One") + 1, len(b"/Users/example/Two") + 1])
        # The returned CFArray must be released exactly once.
        array_handles = [hid for hid, (kind, _) in state.handles.items() if kind == "array"]
        self.assertEqual(state.released, array_handles)

        backend.set_exclusion("/Users/example/Three", True)
        self.assertEqual(state.set_calls, [(b"/Users/example/Three", 1)])
        # The created CFString must also be released.
        self.assertEqual(len(state.released), 2)

    def test_core_services_backend_set_failure_and_bad_utf8_release_properly(self) -> None:
        dlopen, state = make_fake_cf_env(set_status=-4)
        backend = MOD.CoreServicesBackend(platform="darwin", dlopen=dlopen, sleep=lambda _: None)
        with self.assertRaises(MOD.SpotlightError) as ctx:
            backend.set_exclusion("/Users/example/Blocked", True)
        self.assertIn("status -4", str(ctx.exception))
        # CFString created for set_exclusion is released even on non-zero status.
        self.assertEqual(len(state.released), 1)

        # Surrogate path raises SpotlightError (not raw UnicodeEncodeError).
        with self.assertRaises(MOD.SpotlightError) as ctx2:
            backend.set_exclusion("/Users/example/\udcff", True)
        self.assertIn("not valid UTF-8", str(ctx2.exception))

    def test_core_services_backend_list_error_paths_release_array(self) -> None:
        # 1. NULL element in CFArray
        dlopen_null, state_null = make_fake_cf_env(array_items=[b"/ok", None])
        backend_null = MOD.CoreServicesBackend(platform="darwin", dlopen=dlopen_null)
        with self.assertRaises(MOD.SpotlightError) as ctx:
            backend_null.list_exclusions()
        self.assertIn("entry 1 is NULL", str(ctx.exception))
        self.assertEqual(len(state_null.released), 1)

        # 2. CFStringGetCString returns False
        dlopen_cstr, state_cstr = make_fake_cf_env(array_items=[b"/bad"], cstr_fail_index=0)
        backend_cstr = MOD.CoreServicesBackend(platform="darwin", dlopen=dlopen_cstr)
        with self.assertRaises(MOD.SpotlightError) as ctx2:
            backend_cstr.list_exclusions()
        self.assertIn("failed to decode UTF-8", str(ctx2.exception))
        self.assertEqual(len(state_cstr.released), 1)

        # 3. Non-CFArray return type
        dlopen_bad_arr, state_bad_arr = make_fake_cf_env(
            array_items=[], array_type_id=FAKE_CF_URL_TYPE
        )
        backend_bad_arr = MOD.CoreServicesBackend(platform="darwin", dlopen=dlopen_bad_arr)
        with self.assertRaises(MOD.SpotlightError) as ctx3:
            backend_bad_arr.list_exclusions()
        self.assertIn("unexpected CFTypeID", str(ctx3.exception))
        self.assertEqual(len(state_bad_arr.released), 1)

        # 4. Non-CFString entry in CFArray (e.g. CFURL)
        dlopen_bad_item, state_bad_item = make_fake_cf_env(
            array_items=[b"file:///tmp"], item_type_ids={0: FAKE_CF_URL_TYPE}
        )
        backend_bad_item = MOD.CoreServicesBackend(platform="darwin", dlopen=dlopen_bad_item)
        with self.assertRaises(MOD.SpotlightError) as ctx4:
            backend_bad_item.list_exclusions()
        self.assertIn("entry 0 has unexpected CFTypeID", str(ctx4.exception))
        self.assertEqual(len(state_bad_item.released), 1)

        # 5. Invalid UTF-8 bytes returned by CoreFoundation
        dlopen_utf8, state_utf8 = make_fake_cf_env(array_items=[b"\xff\xfe"])
        backend_utf8 = MOD.CoreServicesBackend(platform="darwin", dlopen=dlopen_utf8)
        with self.assertRaises(MOD.SpotlightError) as ctx5:
            backend_utf8.list_exclusions()
        self.assertIn("invalid UTF-8 bytes", str(ctx5.exception))
        self.assertEqual(len(state_utf8.released), 1)

    def test_core_services_backend_reports_unsupported_platform_framework_and_symbols(self) -> None:
        with self.assertRaises(MOD.UnsupportedSpotlightAPIError):
            MOD.CoreServicesBackend(platform="linux")

        def broken_dlopen(path: str):
            raise OSError(f"cannot open {path}")

        with self.assertRaises(MOD.UnsupportedSpotlightAPIError):
            MOD.CoreServicesBackend(platform="darwin", dlopen=broken_dlopen)

        def missing_symbol_dlopen(path: str):
            ns = types.SimpleNamespace()
            if "CoreFoundation" in path:
                for name in (
                    "CFStringCreateWithCString",
                    "CFStringGetLength",
                    "CFStringGetMaximumSizeForEncoding",
                    "CFStringGetCString",
                    "CFArrayGetCount",
                    "CFArrayGetValueAtIndex",
                    "CFGetTypeID",
                    "CFArrayGetTypeID",
                    "CFStringGetTypeID",
                    "CFRelease",
                ):
                    setattr(ns, name, types.SimpleNamespace())
            else:
                ns._MDCopyExclusionList = types.SimpleNamespace()
            return ns

        with self.assertRaises(MOD.UnsupportedSpotlightAPIError) as ctx:
            MOD.CoreServicesBackend(platform="darwin", dlopen=missing_symbol_dlopen)
        self.assertIn("_MDSetExclusion", str(ctx.exception))

    def test_core_services_backend_retries_null_list_and_fails_if_always_null(self) -> None:
        sleeps: list[float] = []
        dlopen, state = make_fake_cf_env(copy_returns=[None, None, None])
        backend = MOD.CoreServicesBackend(
            platform="darwin",
            dlopen=dlopen,
            sleep=sleeps.append,
            read_attempts=3,
        )
        with self.assertRaises(MOD.SpotlightError) as ctx:
            backend.list_exclusions()
        self.assertIn("returned NULL after 3 attempt(s)", str(ctx.exception))
        self.assertEqual(state.copy_calls["count"], 3)
        self.assertEqual(len(sleeps), 2)

        # Transient NULL on first attempt succeeds on retry.
        sleeps2: list[float] = []
        dlopen2, state2 = make_fake_cf_env(
            array_items=[b"/Users/example/Recovered"],
            copy_returns=[None, 1],
        )
        backend2 = MOD.CoreServicesBackend(
            platform="darwin",
            dlopen=dlopen2,
            sleep=sleeps2.append,
            read_attempts=3,
        )
        self.assertEqual(backend2.list_exclusions(), ["/Users/example/Recovered"])
        self.assertEqual(state2.copy_calls["count"], 2)
        self.assertEqual(len(sleeps2), 1)
        self.assertEqual(len(state2.released), 1)

    def test_parse_args_rejects_conflicting_modes_and_missing_paths(self) -> None:
        with self.assertRaises(SystemExit) as ctx1:
            MOD.parse_args([])
        self.assertEqual(ctx1.exception.code, MOD.EXIT_USAGE)

        with self.assertRaises(SystemExit) as ctx2:
            MOD.parse_args(["--check", "--remove", str(self.worktree)])
        self.assertEqual(ctx2.exception.code, MOD.EXIT_USAGE)


if __name__ == "__main__":
    unittest.main(verbosity=2)
