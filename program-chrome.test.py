#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Oracle: the approved CDP/profile/quit contract, from the actual evaluated Nix module.

Only OS executable paths are adapted for portable CI. The browser is replaced
at the process boundary with an inert argv recorder. No Chrome or profile opens.
"""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


CONFIG = json.loads(Path(sys.argv.pop(1)).read_text())
FIXTURE_HOME = "/Users/fixture"
BROWSER = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
FLAGS = [
    "--remote-debugging-port=19222",
    f"--user-data-dir={FIXTURE_HOME}/.local/share/opencode/private/chrome-ops-profile",
    "--disable-features=MacAppCodeSignClone",
]


def portable_body():
    body = CONFIG["ProgramArguments"][2]
    for stock, command in [
        ("/usr/bin/head", "head"),
        ("/usr/bin/readlink", "readlink"),
        ("/bin/sleep", "sleep"),
    ]:
        body = body.replace(stock, command)
    return body


class ProgramChromeTest(unittest.TestCase):
    def test_configuration_registers_the_module(self):
        # A declaration that isn't imported would pass the standalone module
        # tests but never create a job. This is the public registration point.
        configuration = (Path(__file__).parent / "configuration.nix").read_text()
        self.assertRegex(configuration, r"(?m)^\s*\./program-chrome\.nix\s*$")

    def test_only_approved_browser_profile_port_and_guard(self):
        args = CONFIG["ProgramArguments"]
        self.assertEqual(args[:2], ["/bin/sh", "-c"])
        self.assertEqual(args[3:], [BROWSER, *FLAGS])
        self.assertNotIn("/nix/store", args[2])
        self.assertNotIn("deploy-control", args[2])
        self.assertNotIn("--remote-debugging-port=9222", args[3:])
        self.assertNotIn("Helium", " ".join(args[3:]))
        self.assertNotIn("--headless", args)
        self.assertNotIn("--no-sandbox", args)

    def test_login_crash_retry_and_clean_quit_contract(self):
        self.assertEqual(CONFIG["Label"], "org.nixos.program-chrome")
        self.assertTrue(CONFIG["RunAtLoad"])
        self.assertEqual(CONFIG["KeepAlive"], {"SuccessfulExit": False})
        self.assertEqual(CONFIG["ThrottleInterval"], 30)
        self.assertEqual(CONFIG["EnvironmentVariables"], {"HOME": FIXTURE_HOME})

    def test_real_bootstrap_executes_inert_browser_with_exact_flags(self):
        with tempfile.TemporaryDirectory() as directory:
            stub = Path(directory) / "browser-fixture"
            stub.write_text(f"#!{sys.executable}\nimport json,sys\nprint(json.dumps(sys.argv[1:]))\n")
            stub.chmod(0o700)
            result = subprocess.run(
                [shutil.which("sh"), "-c", portable_body(), str(stub), *FLAGS],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout), FLAGS)

    def test_missing_browser_exits_retryably_without_launching_anything(self):
        body = CONFIG["ProgramArguments"][2]
        self.assertEqual(body.count("/bin/sleep 0.5"), 1, "the clock substitution must apply once")
        body = body.replace("/bin/sleep 0.5", ":")
        for stock, command in [("/usr/bin/head", "head"), ("/usr/bin/readlink", "readlink")]:
            body = body.replace(stock, command)
        with tempfile.TemporaryDirectory() as directory:
            missing = str(Path(directory) / "missing-browser")
            result = subprocess.run(
                [shutil.which("sh"), "-c", body, missing, *FLAGS],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertNotEqual(result.returncode, 78)
            self.assertIn(missing, result.stderr)
            self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
