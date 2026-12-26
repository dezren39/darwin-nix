#!/usr/bin/env python3
"""Fail when the twg-cli or codedb pin lags its upstream release (#2039).

- pkgs/twg-cli/hashes.json (`version`) is compared with DEFAULT_VERSION in
  the official installer, https://teamwork-graph.atlassian.com/cli/install.
- pkgs/codedb/hashes.json (`version`) is compared with the latest release
  tag of justrach/codedb, read with `gh release view`.

Usage: python3 pkgs/check-tool-pins.py [--help] [--repo-root DIR]

Exit 0 when both pins match upstream, 1 (naming each drifted pin, its
pinned and upstream version) on drift, 2 for an invocation error: a bad
argument, a pin file missing, unreadable, or malformed, or upstream that
cannot be read. Invocation errors are one line on stderr naming the file.
"""

import http.client
import json
import re
import subprocess
import sys
import urllib.request
from pathlib import Path

INSTALLER_URL = "https://teamwork-graph.atlassian.com/cli/install"
CODEDB_REPO = "justrach/codedb"
GH_TIMEOUT_S = 30
# Only the DEFAULT_VERSION line of the twg installer is needed, so the
# response is read with an explicit bound (#2543): the urlopen timeout
# limits a single blocking read, not the total bytes accepted. One extra
# byte is read so an oversized body is detected and rejected instead of
# being silently truncated and parsed.
INSTALLER_MAX_BYTES = 1024 * 1024
PINS = {
    "twg-cli": Path("pkgs/twg-cli/hashes.json"),
    "codedb": Path("pkgs/codedb/hashes.json"),
}


class InvocationError(Exception):
    pass


def _no_duplicate_keys(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError(f"duplicate key {key!r}")
        obj[key] = value
    return obj


def pinned_version(root: Path, rel: Path) -> str:
    path = root / rel
    try:
        # Duplicate keys are malformed, never last-wins (#2774): a pin
        # file two readers can read differently must not be compared
        # against upstream as if it named one version.
        data = json.loads(path.read_text(), object_pairs_hook=_no_duplicate_keys)
    except OSError as exc:
        raise InvocationError(f"{rel}: {exc.strerror or exc}")
    except UnicodeDecodeError as exc:
        raise InvocationError(f"{rel}: not valid UTF-8: {exc}")
    except ValueError as exc:
        if str(exc).startswith("duplicate key"):
            raise InvocationError(f"{rel}: {exc}")
        raise InvocationError(f"{rel}: invalid JSON: {exc}")
    if not isinstance(data, dict):
        raise InvocationError(f"{rel}: expected a JSON object")
    version = data.get("version")
    # #2727: a whitespace-only or whitespace-padded version (" ", " 1.6.2 ")
    # is malformed, not drift -- it used to pass the non-empty check and
    # exit 1 as if the pin merely lagged upstream. Sibling check-pin-sync
    # rejects the same shape as malformed.
    if (
        not isinstance(version, str)
        or not version
        or any(ch.isspace() for ch in version)
    ):
        raise InvocationError(
            f"{rel}: 'version' must be a non-empty string without whitespace"
        )
    return version


def twg_upstream() -> str:
    try:
        with urllib.request.urlopen(INSTALLER_URL, timeout=30) as resp:
            body = resp.read(INSTALLER_MAX_BYTES + 1)
    except (OSError, http.client.HTTPException) as exc:
        # IncompleteRead (#2855): a body truncated mid-transfer raises
        # http.client.IncompleteRead from resp.read() -- an
        # HTTPException, not an OSError -- so it used to escape as a
        # traceback at exit 1 (the drift signal) instead of this
        # invocation error.
        raise InvocationError(f"cannot read twg installer: {exc}")
    if len(body) > INSTALLER_MAX_BYTES:
        raise InvocationError(
            f"twg installer response exceeds {INSTALLER_MAX_BYTES} bytes; "
            "refusing to parse an oversized response"
        )
    text = body.decode("utf-8", "replace")
    match = re.search(r'^DEFAULT_VERSION="([^"]+)"', text, re.MULTILINE)
    if match is None:
        raise InvocationError("twg installer has no DEFAULT_VERSION")
    version = match.group(1)
    # #2727: DEFAULT_VERSION=" " is unreadable upstream, not a version the
    # pin drifts from.
    if any(ch.isspace() for ch in version):
        raise InvocationError(
            "twg installer DEFAULT_VERSION is blank or whitespace-padded"
        )
    return version


def codedb_upstream(timeout=GH_TIMEOUT_S) -> str:
    try:
        proc = subprocess.run(
            ["gh", "release", "view", "--repo", CODEDB_REPO, "--json", "tagName",
             "--jq", ".tagName"],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        raise InvocationError(
            f"cannot read latest codedb release: gh release view --repo "
            f"{CODEDB_REPO} timed out after {timeout}s"
        )
    except OSError as exc:
        raise InvocationError(f"cannot read latest codedb release: {exc}")
    tag = proc.stdout.strip()
    if proc.returncode != 0 or not tag:
        raise InvocationError(f"cannot read latest codedb release: {proc.stderr.strip()}")
    version = tag.removeprefix("v")
    # #2727: a bare "v" tag (or "v 1.2") leaves an empty/whitespace version;
    # that is unreadable upstream, not drift.
    if not version or any(ch.isspace() for ch in version):
        raise InvocationError(
            f"cannot read latest codedb release: malformed tag {tag!r}"
        )
    return version


def usage() -> str:
    return f"usage: {sys.argv[0]} [--repo-root DIR]"


def main(args=None) -> int:
    if args is None:
        args = sys.argv[1:]
    if args in (["--help"], ["-h"]):
        print(usage())
        print("Exit 0 = pins current, 1 = drift, 2 = invocation error.")
        return 0
    if args[:1] == ["--repo-root"] and len(args) == 2:
        if args[1] == "":
            print("check-tool-pins: error: empty --repo-root argument", file=sys.stderr)
            print(usage(), file=sys.stderr)
            return 2
        root = Path(args[1])
    elif args:
        print(usage(), file=sys.stderr)
        return 2
    else:
        root = Path(__file__).resolve().parents[1]

    try:
        pinned = {name: pinned_version(root, rel) for name, rel in PINS.items()}
        upstream = {"twg-cli": twg_upstream(), "codedb": codedb_upstream()}
    except InvocationError as exc:
        print(f"check-tool-pins: error: {exc}", file=sys.stderr)
        return 2

    drifted = [name for name in PINS if pinned[name] != upstream[name]]
    if drifted:
        print("tool pins behind upstream:", file=sys.stderr)
        for name in drifted:
            print(
                f"  - {name}: pinned {pinned[name]} in {PINS[name]}, "
                f"upstream is {upstream[name]}",
                file=sys.stderr,
            )
        print(
            "Bump the version and the hashes together (see the package's "
            "hashes.json), then rerun this check.",
            file=sys.stderr,
        )
        return 1

    for name in PINS:
        print(f"{name} pin current: {pinned[name]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
