#!/usr/bin/env python3
"""Check the test-suite inventory and environment-sensitive test contracts.

Usage: test-harness-conformance.py REPOSITORY_ROOT
Accepts exactly one repository root before reading files or starting probes.
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path


def usage() -> int:
    print("usage: test-harness-conformance.py REPOSITORY_ROOT", file=sys.stderr)
    return 2


def candidate(path: Path, root: Path) -> bool:
    rel = path.relative_to(root).as_posix()
    return ".test." in path.name or (
        rel.startswith("pkgs/flake-tidy/tests/test_") and path.suffix == ".py"
    )


def suite_violations(text: str, path: str, production: dict[str, str]) -> set[str]:
    violations: set[str] = set()
    lines = text.splitlines()
    for index, line in enumerate(lines[1:], 1):
        if re.match(r"^\s*#!\s*/usr/bin/env\b", line):
            prefix = "\n".join(lines[:index])
            probe_vars = re.findall(r"(?m)^\s*([A-Z][A-Z0-9_]*)=.*\.zsh[\"']?\s*$", prefix)
            named_zsh_probe = bool(probe_vars) and bool(
                re.search(rf"\bzsh\s+[\"']?\${probe_vars[-1]}\b", "\n".join(lines[index + 1 :]))
            )
            if not named_zsh_probe:
                violations.add("env-shebang-stub")
    for line in lines:
        if re.search(r"\b(?:printf|echo)\b[^\n]*#!\s*/usr/bin/env\b", line):
            violations.add("env-shebang-stub")
    if "/usr/bin/true" in text:
        violations.add("usr-bin-true-stub")

    if "--apply" in text:
        for name, source in production.items():
            direct_target = Path(path).name == name.removesuffix(".sh") + ".test.sh" or bool(
                re.search(rf"\b(?:SCRIPT|PRUNE|TARGET)\s*=\s*[\"']?[^\n]*{re.escape(name)}", text)
            )
            if direct_target and name in text and "check_not_running" in source:
                custom_ps = bool(re.search(r"(?:>|>>)[^\n]*/ps", text)) and "PATH=" in text
                if "harness_ps_double_begin" not in text and not custom_ps:
                    violations.add("apply-host-ps")
    return violations


# A suite may be launched through a transparent wrapper (`env bash ...`,
# `command bash ...`, `timeout 60 bash ...`); the wrapper does not change
# which interpreter runs the suite, so it must not hide the invocation
# from the ordering guard (#2802).
_SUITE_WRAPPER = (
    r"(?:env(?:\s+(?:-[A-Za-z]+|[A-Za-z_][A-Za-z0-9_]*=\S+))*\s+"
    r"|command(?:\s+-[A-Za-z]+)*\s+"
    r"|timeout(?:\s+-\S+)*\s+\S+\s+)?"
)


def _is_suite_invocation(stripped: str) -> bool:
    return bool(
        re.match(
            r"(?:HARNESS_CHECK=1\s+)?" + _SUITE_WRAPPER
            + r"(?:bash|sh|zsh|python3?|bun|node)\s+(?:\S*\.test\.(?:sh|py)\b|[\"']?\$[A-Za-z_][A-Za-z0-9_]*[\"']?)",
            stripped,
        )
        or (stripped.startswith("./") and ".test." in stripped)
        or re.match(r"for\s+\w+\s+in\s+[^\n]*\.test\.[^\s;]+", stripped)
    )


_SUITE_SEARCH = re.compile(
    # The interpreter (or ./suite, or for-loop) must sit at a command
    # position — line start, or right after a separator/do/then — so a
    # filename argument ending in `.sh` (e.g. `chmod u+w x.sh
    # ./x.test.sh`) is not mistaken for an `sh` invocation.
    r"(?:^\s*|[;|&]\s*|\(\s*|\bdo\s+|\bthen\s+)(?:HARNESS_CHECK=1\s+)?"
    + _SUITE_WRAPPER
    + r"(?:bash|sh|zsh|python3?|bun|node)\s+(?:\S*\.test\.(?:sh|py)\b|[\"']?\$[A-Za-z_][A-Za-z0-9_]*)"
    r"|(?:^\s*|[;|&]\s*|\bdo\s+)\./\S*\.test\.(?:sh|py)\b"
    r"|(?:^\s*|[;|&]\s*)for\s+\w+\s+in\s+[^\n]*?\.test\.[^\s;]+"
)


def _harness_check_active_for_every_suite(span: str) -> bool:
    """True only when HARNESS_CHECK=1 is in effect at every suite
    invocation in the span.

    An active (non-comment) `export HARNESS_CHECK=1` turns check mode
    on; `unset HARNESS_CHECK` or an assignment/export of any other
    value turns it back off. A commented-out export sets nothing, and
    an export after a suite runs is too late for that suite (issue
    #2486): the old substring check accepted both. Checking only the
    first suite also accepted a reset before a later suite (issue
    #2518), so the state is tracked across the whole span. An env
    prefix on the suite invocation itself
    (`HARNESS_CHECK=1 bash ./x.test.sh`) is effective for that
    invocation and accepted. Events sharing one line apply in
    position order (#2536): an assignment chained after a suite on
    the same line cannot cover the suite that already ran.
    """
    active = False
    ever_active = False
    saw_suite = False
    for line in span.splitlines():
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        # Shell executes a line's commands left to right, so events on a
        # shared line must apply in position order (#2536): an export
        # chained after a suite (`bash ./x.test.sh; export
        # HARNESS_CHECK=1`, or the `&&` form) cannot cover that suite,
        # and a command-scoped assignment later on the line covers only
        # its own command. Collect every state change and suite
        # invocation on the line and replay them in order.
        events = []
        for match in re.finditer(r"export\s+HARNESS_CHECK=1(?:\s|;|$)", line):
            events.append((match.start(), "on", match))
        for match in re.finditer(
            r"unset\s+HARNESS_CHECK\b|(?:export\s+)?HARNESS_CHECK=(?!1(?:\s|;|$))",
            line,
        ):
            events.append((match.start(), "off", match))
        for match in _SUITE_SEARCH.finditer(line):
            events.append((match.start(), "suite", match))
        for start, kind, _match in sorted(events, key=lambda event: event[0]):
            if kind == "on":
                active = True
                ever_active = True
            elif kind == "off":
                active = False
            else:
                saw_suite = True
                # An env prefix on the invocation itself
                # (`...; HARNESS_CHECK=1 bash ./x.test.sh`) is effective
                # for that invocation only: it is part of the suite
                # match, directly before the interpreter.
                # The assignment may sit before the wrapper
                # (`HARNESS_CHECK=1 env bash ...`) or inside it
                # (`env HARNESS_CHECK=1 bash ...`); either way it is in
                # the invocation's environment. A later assignment of
                # any other value in the same invocation wins.
                invocation = _match.group(0)
                assignments = re.findall(r"HARNESS_CHECK=(\S+)", invocation)
                prefixed = bool(assignments) and assignments[-1] == "1"
                if active or prefixed:
                    ever_active = True
                    continue
                return False
    # A span with no suite invocation keeps the old verdict: it counts
    # as covered only if check mode was activated somewhere in it.
    return ever_active if not saw_suite else True


def harness_check_violations(flake_text: str) -> list[str]:
    """Every flake check that copies lib/test-harness.sh must export
    HARNESS_CHECK=1 before running its suite, so a harness_skip fails the
    check instead of passing it silently (lib/test-harness.sh design rule)."""
    violations: list[str] = []
    for match in re.finditer(r"test-harness\.sh", flake_text):
        # Only copies of the harness into a check matter, not mentions.
        line_start = flake_text.rfind("\n", 0, match.start()) + 1
        line = flake_text[line_start : flake_text.find("\n", match.start())]
        if "cp " not in line:
            continue
        end = flake_text.find("touch $out", match.start())
        span = flake_text[match.start() : end if end != -1 else len(flake_text)]
        if not _harness_check_active_for_every_suite(span):
            # Name the check from the nearest preceding runCommandLocal.
            head = flake_text.rfind("runCommandLocal", 0, match.start())
            name_match = re.search(r'"([^"]+)"', flake_text[head:]) if head != -1 else None
            name = name_match.group(1) if name_match else "<unknown check>"
            violations.append(
                f"flake check {name}: copies lib/test-harness.sh but does not export HARNESS_CHECK=1"
            )
    return violations


def opencode_db_staging_violations(flake_text: str) -> list[str]:
    """Every isolated check that stages prune/vacuum also stages their helper."""
    violations: list[str] = []
    checks = list(re.finditer(r'runCommandLocal\s+"([^"]+)"', flake_text))
    for index, match in enumerate(checks):
        end = checks[index + 1].start() if index + 1 < len(checks) else len(flake_text)
        block = flake_text[match.end() : end]
        stages_tool = re.search(
            r"(?m)^\s*cp\s+[^\n]*\$src/opencode-db-(?:prune|vacuum)\.sh\b",
            block,
        )
        if stages_tool and "$src/lib/opencode-db.sh" not in block:
            violations.append(
                f"flake check {match.group(1)}: stages an opencode-db tool but omits lib/opencode-db.sh"
            )
    return violations


def main() -> int:
    if len(sys.argv) != 2:
        return usage()
    root = Path(sys.argv[1]).resolve()
    inventory_path = root / "lib/test-suite-inventory.tsv"
    if not root.is_dir() or not inventory_path.is_file():
        print("test-harness-conformance: repository root or inventory is missing", file=sys.stderr)
        return 1

    failures: list[str] = []
    expected: set[str] = set()
    seen: set[str] = set()
    for number, raw in enumerate(inventory_path.read_text().splitlines(), 1):
        if not raw or raw.startswith("#"):
            continue
        fields = raw.split("\t", 2)
        if len(fields) != 3:
            failures.append(f"inventory line {number}: expected path, disposition, and reason")
            continue
        rel, disposition, reason = fields
        if rel in seen:
            failures.append(f"inventory line {number}: duplicate path {rel}")
        seen.add(rel)
        if disposition not in {"harness", "interpreter-named", "exempt-with-reason"}:
            failures.append(f"inventory line {number}: invalid disposition {disposition!r}")
        if disposition == "exempt-with-reason" and not reason.strip():
            failures.append(f"inventory line {number}: exemption for {rel} needs a reason")
        target = root / rel
        if not target.is_file():
            failures.append(f"inventory line {number}: listed file does not exist: {rel}")
        elif disposition == "harness" and "test-harness.sh" not in target.read_text(errors="replace"):
            failures.append(f"inventory line {number}: {rel} is marked harness but does not source it")
        expected.add(rel)

    actual = {p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file() and candidate(p, root)}
    for rel in sorted(actual - expected):
        failures.append(f"unclassified test suite: {rel}")
    for rel in sorted(expected - actual):
        failures.append(f"inventory entry is not a current suite: {rel}")

    production = {
        p.name: p.read_text(errors="replace")
        for p in root.rglob("*.sh")
        if ".test." not in p.name and "check_not_running" in p.read_text(errors="replace")
    }
    for rel in sorted(actual):
        path = root / rel
        if path.suffix != ".sh":
            continue
        for violation in sorted(suite_violations(path.read_text(errors="replace"), rel, production)):
            failures.append(f"{rel}: forbidden {violation}")

    # Synthetic offenders prove that each forbidden spelling trips the same
    # checks used for the repository inventory.
    probes = (
        ("env-shebang-stub", "cat >\"$bin/probe\" <<'EOF'\n#!/usr/bin/env bash\nEOF\n", {}),
        ("usr-bin-true-stub", "printf '#!/bin/sh\\n' >\"$bin/probe\"; /usr/bin/true\n", {}),
        (
            "apply-host-ps",
            "PRUNE=./opencode-db-prune.sh\nbash \"$PRUNE\" --apply\n",
            {"opencode-db-prune.sh": "check_not_running"},
        ),
    )
    for expected_violation, text, prod in probes:
        if expected_violation not in suite_violations(text, "synthetic.test.sh", prod):
            failures.append(f"synthetic probe did not catch {expected_violation}")

    flake_path = root / "flake.nix"
    if not flake_path.is_file():
        failures.append("flake.nix is missing")
    else:
        failures.extend(harness_check_violations(flake_path.read_text(errors="replace")))
        failures.extend(opencode_db_staging_violations(flake_path.read_text(errors="replace")))
    missing_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  bash ./probe.test.sh\n"
        "  touch $out\n"
    )
    if not harness_check_violations(missing_export):
        failures.append("synthetic probe did not catch a flake check missing HARNESS_CHECK=1")
    late_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  bash ./probe.test.sh\n"
        "  export HARNESS_CHECK=1\n"
        "  touch $out\n"
    )
    if not harness_check_violations(late_export):
        failures.append(
            "synthetic probe did not catch a flake check exporting HARNESS_CHECK=1 after its suite"
        )
    comment_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  # TODO export HARNESS_CHECK=1\n"
        "  bash ./probe.test.sh\n"
        "  touch $out\n"
    )
    if not harness_check_violations(comment_export):
        failures.append(
            "synthetic probe did not catch a flake check with only a commented-out HARNESS_CHECK=1 export"
        )
    valid_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  export HARNESS_CHECK=1\n"
        "  bash ./probe.test.sh\n"
        "  touch $out\n"
    )
    if harness_check_violations(valid_export):
        failures.append("synthetic probe falsely flagged a flake check exporting HARNESS_CHECK=1 before its suite")
    late_loop_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  for t in ./*.test.sh; do bash \"$t\"; done\n"
        "  export HARNESS_CHECK=1\n"
        "  touch $out\n"
    )
    if not harness_check_violations(late_loop_export):
        failures.append("synthetic probe did not catch HARNESS_CHECK=1 exported after a loop suite invocation")
    valid_loop_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  export HARNESS_CHECK=1\n"
        "  for t in ./*.test.sh; do bash \"$t\"; done\n"
        "  touch $out\n"
    )
    if harness_check_violations(valid_loop_export):
        failures.append("synthetic probe falsely flagged HARNESS_CHECK=1 exported before a loop suite invocation")
    late_variable_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  bash \"$SUITE\"\n"
        "  export HARNESS_CHECK=1\n"
        "  touch $out\n"
    )
    if not harness_check_violations(late_variable_export):
        failures.append("synthetic probe did not catch HARNESS_CHECK=1 exported after a variable suite invocation")
    valid_variable_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  export HARNESS_CHECK=1\n"
        "  bash \"$SUITE\"\n"
        "  touch $out\n"
    )
    if harness_check_violations(valid_variable_export):
        failures.append("synthetic probe falsely flagged HARNESS_CHECK=1 exported before a variable suite invocation")
    env_prefix_variable = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  HARNESS_CHECK=1 bash \"$SUITE\"\n"
        "  touch $out\n"
    )
    if harness_check_violations(env_prefix_variable):
        failures.append("synthetic probe falsely flagged a HARNESS_CHECK=1 env prefix on a variable suite invocation")
    same_line_late_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  bash ./probe.test.sh; export HARNESS_CHECK=1\n"
        "  touch $out\n"
    )
    if not harness_check_violations(same_line_late_export):
        failures.append(
            "synthetic probe did not catch HARNESS_CHECK=1 exported after a suite on the same line (#2536)"
        )
    same_line_late_export_and = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  bash ./probe.test.sh && export HARNESS_CHECK=1\n"
        "  touch $out\n"
    )
    if not harness_check_violations(same_line_late_export_and):
        failures.append(
            "synthetic probe did not catch HARNESS_CHECK=1 exported with && after a suite on the same line (#2536)"
        )
    same_line_late_scoped_assignment = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  bash ./probe.test.sh; HARNESS_CHECK=1 bash ./other.test.sh\n"
        "  touch $out\n"
    )
    if not harness_check_violations(same_line_late_scoped_assignment):
        failures.append(
            "synthetic probe did not catch a command-scoped HARNESS_CHECK=1 assigned after an earlier suite on the same line (#2536)"
        )
    same_line_early_export = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  export HARNESS_CHECK=1; bash ./probe.test.sh\n"
        "  touch $out\n"
    )
    if harness_check_violations(same_line_early_export):
        failures.append(
            "synthetic probe falsely flagged HARNESS_CHECK=1 exported before a suite on the same line (#2536)"
        )
    reset_between_suites = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  export HARNESS_CHECK=1\n"
        "  bash ./first.test.sh\n"
        "  unset HARNESS_CHECK\n"
        "  bash ./second.test.sh\n"
        "  touch $out\n"
    )
    if not harness_check_violations(reset_between_suites):
        failures.append(
            "synthetic probe did not catch HARNESS_CHECK reset by unset between two suite invocations"
        )
    for wrapper in ("env", "command", "timeout 60"):
        wrapped_after_reset = (
            'pkgs.runCommandLocal "probe-tests"\n'
            "  cp $src/lib/test-harness.sh lib/\n"
            "  export HARNESS_CHECK=1\n"
            "  unset HARNESS_CHECK\n"
            f"  {wrapper} bash ./probe.test.sh\n"
            "  touch $out\n"
        )
        if not harness_check_violations(wrapped_after_reset):
            failures.append(
                f"synthetic probe did not catch HARNESS_CHECK reset before a {wrapper}-wrapped suite invocation (#2802)"
            )
    env_prefixed = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  env HARNESS_CHECK=1 bash ./probe.test.sh\n"
        "  touch $out\n"
    )
    if harness_check_violations(env_prefixed):
        failures.append(
            "synthetic probe falsely flagged an env HARNESS_CHECK=1 prefix on a suite invocation (#2802)"
        )
    multi_suite_valid = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  export HARNESS_CHECK=1\n"
        "  bash ./first.test.sh\n"
        "  bash ./second.test.sh\n"
        "  touch $out\n"
    )
    if harness_check_violations(multi_suite_valid):
        failures.append(
            "synthetic probe falsely flagged multiple suites with HARNESS_CHECK=1 continuously active"
        )
    reexport_after_reset = (
        'pkgs.runCommandLocal "probe-tests"\n'
        "  cp $src/lib/test-harness.sh lib/\n"
        "  export HARNESS_CHECK=1\n"
        "  bash ./first.test.sh\n"
        "  unset HARNESS_CHECK\n"
        "  export HARNESS_CHECK=1\n"
        "  bash ./second.test.sh\n"
        "  touch $out\n"
    )
    if harness_check_violations(reexport_after_reset):
        failures.append(
            "synthetic probe falsely flagged HARNESS_CHECK=1 re-exported after an unset before the second suite"
        )
    missing_db_helper = '''
      pkgs.runCommandLocal "opencode-db-prune-tests" { } ''
        cp $src/opencode-db-prune.sh ./
        mkdir -p lib
        cp $src/lib/common.sh lib/
        touch $out
      '';
    '''
    if not any(
        "opencode-db-prune-tests" in violation
        for violation in opencode_db_staging_violations(missing_db_helper)
    ):
        failures.append("synthetic probe did not catch a DB fixture missing lib/opencode-db.sh")

    if failures:
        print("test-harness-conformance: FAIL")
        for failure in failures:
            print(f" - {failure}")
        return 1

    probe = subprocess.run(
        ["bash", str(root / "lib/test-harness.test.sh")],
        cwd=root,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
    )
    print(probe.stdout, end="")
    if probe.returncode:
        print(f"test-harness-conformance: harness probe exited {probe.returncode}")
        return probe.returncode
    print(f"test-harness-conformance: PASS ({len(actual)} suites inventoried; all synthetic probes caught)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
