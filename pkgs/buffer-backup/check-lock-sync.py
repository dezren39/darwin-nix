#!/usr/bin/env python3
"""Fail when bun.lock and package-lock.json resolve a dependency differently.

This package carries two lockfiles for one package.json (#781):

- package-lock.json (npm) — the only lockfile Renovate updates.
- bun.lock (bun) — the only lockfile the nix build uses
  (flake.nix: `bun install --frozen-lockfile` + `bun x tsc`).

Left unchecked they drift: Renovate bumps landed in the npm lock
only, so the npm path and the shipped bun/nix path compiled
against different dependency versions while both looked green
(@types/vscode sat at 1.140.0 in package-lock.json and 1.110.0 in
bun.lock). Run this after adopting any Renovate PR for this
package — regenerate bun.lock with `bun install` if it fails —
and in CI via the sub-flake check:

    nix flake check pkgs/buffer-backup   # or: python3 check-lock-sync.py

Usage: python3 check-lock-sync.py [--help] [package-dir]  (default: this dir)
Exit 0 when every package.json dependency resolves to the same
version in both lockfiles, 1 (with the mismatches listed) when the
lockfiles disagree, 2 for an invocation error — an unknown or extra
argument, or a package file missing/unreadable/wrong-shaped — so a mistyped call
can never be mistaken for drift by a caller branching on exit 1
(#1141; the #1133 shape). A bun.lock that parses to zero package entries
while package.json declares dependencies is wrong-shaped too: exit 2
naming bun.lock as malformed (#1249), not the exit-1 drift report.
Invocation errors are one line on stderr naming the offending argument
or file, never a traceback.
"""

import json
import re
import sys
from pathlib import Path

USAGE = "usage: check-lock-sync.py [--help] [package-dir]"


def read_text(path: Path) -> str:
    # Non-UTF-8 guard (#1210), mirroring check-pin-sync (#1189):
    # read_text() decodes UTF-8 strictly, and a UnicodeDecodeError
    # message carries only a byte position -- no file name -- so
    # re-raise it as a ValueError naming the file; main() maps it
    # to exit 2 like every other invocation error.
    try:
        return path.read_text()
    except UnicodeDecodeError as exc:
        raise ValueError(f"{path}: not valid UTF-8: {exc}") from exc


def strict_loads(text: str, path: Path):
    # Duplicate keys are ambiguous, not in sync (#2790): plain
    # json.loads keeps the last value, so a duplicated "version" in
    # package-lock.json (or a duplicated "dependencies" block in
    # package.json) read as whichever came second and could print
    # "in sync". Reject any duplicate key as malformed -- ValueError
    # naming the file, exit 2 via main() -- like check-pin-sync
    # (#2770).
    def no_duplicate_keys(pairs):
        obj = {}
        for key, value in pairs:
            if key in obj:
                raise ValueError(f"{path}: duplicate key {key!r}")
            obj[key] = value
        return obj

    return json.loads(text, object_pairs_hook=no_duplicate_keys)


def npm_versions(lock_path: Path) -> dict[str, str]:
    # Shape validation (#1159): a file that parses as JSON but has the
    # wrong shape (a list at the top level, a non-object "packages", a
    # non-object entry) used to raise AttributeError/TypeError here and
    # traceback at exit 1 -- the "lockfiles disagree" signal. Raise
    # ValueError naming the file instead; main() maps it to exit 2.
    lock = strict_loads(read_text(lock_path), lock_path)
    if not isinstance(lock, dict):
        raise ValueError(f"{lock_path}: expected a JSON object")
    packages = lock.get("packages", {})
    if not isinstance(packages, dict):
        raise ValueError(f"{lock_path}: 'packages' must be an object")
    versions = {}
    for key, entry in packages.items():
        if not isinstance(entry, dict):
            raise ValueError(
                f"{lock_path}: 'packages' entry '{key}' must be an object"
            )
        if key.startswith("node_modules/") and "version" in entry:
            version = entry["version"]
            # Scalar shape (#1204): as with the container shapes above,
            # a present-but-non-string version is malformed input --
            # main() maps this ValueError to exit 2 -- not a mismatch
            # to report as drift with regenerate advice.
            if not isinstance(version, str):
                raise ValueError(
                    f"{lock_path}: 'packages' entry '{key}'"
                    " 'version' must be a string"
                )
            # Empty/whitespace version (#2854): a corrupt lockfile, not
            # drift -- it used to compare unequal to bun.lock and exit
            # 1 with regenerate advice. The bun side rejects a
            # whitespace-bearing version the same way (#2765).
            if not version or any(ch.isspace() for ch in version):
                raise ValueError(
                    f"{lock_path}: 'packages' entry '{key}'"
                    f" 'version' must be a non-empty version, got {version!r}"
                )
            versions[key.removeprefix("node_modules/")] = version
    return versions


def bun_versions(lock_path: Path) -> dict[str, str]:
    # bun.lock is JSON-with-trailing-commas (JSONC); the packages
    # entries are regular enough to read with one pattern:
    #   "name": ["name@<version>", "", {...}, "sha512-..."]
    text = read_text(lock_path)
    versions = {}
    for name, inner, version in re.findall(
        r'"(@?[^"/]+(?:/[^"/]+)?)": \["(@?[^"@/]+(?:/[^"@/]+)?)@([^"]+)"', text
    ):
        # The inner resolution must name the key (#2765): an entry
        # "foo": ["bar@1.0.0", ...] contains no foo resolution, but
        # the old extraction reported foo at 1.0.0 and could print
        # "in sync" against package-lock.json. Duplicate keys must
        # agree too -- first-wins hid a conflicting second entry.
        # Both are malformed input (exit 2 via main()), not drift.
        if inner != name:
            raise ValueError(
                f"{lock_path}: entry '{name}' resolves '{inner}@{version}'"
                " -- inner name does not match the key"
            )
        if any(ch.isspace() for ch in version):
            raise ValueError(
                f"{lock_path}: entry '{name}' version {version!r}"
                " contains whitespace"
            )
        if name in versions and versions[name] != version:
            raise ValueError(
                f"{lock_path}: duplicate entry '{name}' resolves both"
                f" {versions[name]} and {version}"
            )
        versions[name] = version
    return versions


def invocation_error(message: str) -> int:
    print(f"check-lock-sync: error: {message}", file=sys.stderr)
    return 2


def parse_root(argv: list[str]) -> Path | int:
    """Validate argv before any file is read (#1141).

    Returns the package dir, or an exit-2 code after naming the
    offending argument on stderr. --help as the sole argument prints
    usage on stdout and returns exit 0.
    """
    args = argv[1:]
    if args in (["--help"], ["-h"]):
        print(USAGE)
        print("Exit 0 = lockfiles in sync, 1 = out of sync, 2 = invocation error.")
        return 0
    for arg in args:
        if arg.startswith("-"):
            print(f"check-lock-sync: error: unknown argument: {arg}", file=sys.stderr)
            print(USAGE, file=sys.stderr)
            return 2
        if arg == "":
            print("check-lock-sync: error: empty package-dir argument", file=sys.stderr)
            print(USAGE, file=sys.stderr)
            return 2
    if len(args) > 1:
        print(
            f"check-lock-sync: error: unexpected extra argument: {args[1]}",
            file=sys.stderr,
        )
        print(USAGE, file=sys.stderr)
        return 2
    return Path(args[0]) if args else Path(__file__).parent


def main() -> int:
    root_or_code = parse_root(sys.argv)
    if isinstance(root_or_code, int):
        return root_or_code
    root = root_or_code
    # Guarded reads (#1141): a missing or unreadable package file is
    # an invocation error (exit 2, one line naming the file), not a
    # traceback at exit 1 where callers read "lockfiles disagree".
    for name in ("package.json", "package-lock.json", "bun.lock"):
        if not (root / name).is_file():
            return invocation_error(f"{root / name}: no such file")
    current = root / "package.json"
    try:
        package = strict_loads(read_text(current), current)
        # Shape validation (#1159), as in npm_versions: wrong-shaped
        # package.json content is an invocation error, not a traceback.
        if not isinstance(package, dict):
            return invocation_error(
                f"{root / 'package.json'}: expected a JSON object"
            )
        for field in ("dependencies", "devDependencies", "optionalDependencies"):
            if not isinstance(package.get(field, {}), dict):
                return invocation_error(
                    f"{root / 'package.json'}: '{field}' must be an object"
                )
        current = root / "package-lock.json"
        npm = npm_versions(current)
        current = root / "bun.lock"
        bun = bun_versions(current)
    except json.JSONDecodeError as exc:
        # A raw parser message names no file; the docstring contract
        # is one line naming the offending file (#1494).
        return invocation_error(f"{current}: {exc}")
    except (OSError, ValueError) as exc:
        return invocation_error(str(exc))
    # optionalDependencies are resolved by both lockfiles too (#2717):
    # leaving them out let the locks disagree on an optional dep while
    # this printed "in sync". peerDependencies stay excluded -- the
    # host provides them; this package's lockfiles do not resolve them.
    deps = {
        **package.get("dependencies", {}),
        **package.get("devDependencies", {}),
        **package.get("optionalDependencies", {}),
    }
    # Empty-extraction guard (#1249): bun_versions() is regex-based, so a
    # bun.lock that is garbage, truncated, or otherwise not a lockfile
    # extracts zero entries and every declared dependency then reads
    # "missing from a lockfile" -- the exit-1 drift verdict with
    # regenerate advice. A package with at least one dependency must have
    # at least one bun entry: zero entries means the document is
    # unreadable, an invocation error (exit 2), never a drift report. A
    # zero-dependency package legitimately has no entries and is
    # unaffected.
    if deps and not bun:
        return invocation_error(
            f"{root / 'bun.lock'}: malformed lockfile -- no package entries"
            " could be read"
        )
    problems = []
    for name in sorted(deps):
        npm_v, bun_v = npm.get(name), bun.get(name)
        if npm_v is None or bun_v is None:
            problems.append(
                f"{name}: missing from a lockfile "
                f"(package-lock.json={npm_v}, bun.lock={bun_v})"
            )
        elif npm_v != bun_v:
            problems.append(
                f"{name}: package-lock.json resolves {npm_v}, "
                f"bun.lock resolves {bun_v}"
            )
    if problems:
        print("lockfiles out of sync for pkgs/buffer-backup:", file=sys.stderr)
        for problem in problems:
            print(f"  - {problem}", file=sys.stderr)
        print(
            "Regenerate bun.lock with `bun install` in pkgs/buffer-backup "
            "so both lockfiles resolve the same versions (#781).",
            file=sys.stderr,
        )
        return 1
    print(f"lockfiles in sync: {len(deps)} dependencies agree")
    return 0


if __name__ == "__main__":
    sys.exit(main())
