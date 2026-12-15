# SPDX-License-Identifier: MIT OR Apache-2.0
"""Exercise the production Atuin fragment in fresh, isolated interactive Zsh shells."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("snippet", type=Path)
parser.add_argument("zsh", type=Path)
parser.add_argument("atuin", type=Path)
args = parser.parse_args()


class AtuinZshInitTest(unittest.TestCase):
    def startup(self, *, on_path, zle=True, available=True, login=False):
        with tempfile.TemporaryDirectory(prefix="atuin-zsh-") as temporary:
            root = Path(temporary)
            home = root / "home"
            home.mkdir()
            initial_path = "/usr/bin:/bin"
            self.assertIsNone(shutil.which("atuin", path=initial_path))
            if on_path:
                initial_path = str(args.atuin.parent) + ":" + initial_path
            env = {"PATH": initial_path, "HOME": str(home), "ZDOTDIR": str(home),
                   "TERM": "xterm-256color", "LC_ALL": "C",
                   "EXPECTED_PRIVATE_HOME": str(home), "__ETC_ZSHENV_SOURCED": "1"}
            for key in ("TMPDIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "XDG_RUNTIME_DIR", "XDG_CONFIG_DIRS", "XDG_DATA_DIRS"):
                path = root / key.lower()
                path.mkdir()
                env[key] = str(path)
            config = Path(env["XDG_CONFIG_HOME"]) / "atuin"
            config.mkdir()
            (config / "config.toml").write_text("auto_sync = false\nupdate_check = false\n[daemon]\nenabled = false\n")
            (home / ".zshenv").write_text('[[ "$HOME" == "$EXPECTED_PRIVATE_HOME" && "$ZDOTDIR" == "$EXPECTED_PRIVATE_HOME" ]] || exit 78\nunset OPENCODE_DB OPENCODE_DATA_DIR OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT\n')
            fragment = args.snippet.read_text()
            if not available:
                self.assertIn(str(args.atuin), fragment)
                fragment = fragment.replace(str(args.atuin), str(root / "unavailable/bin/atuin"))
            (home / ".zshrc").write_text(
                'typeset -U path\nHISTFILE="$HOME/history"\n'
                # -i already enables ZLE. Re-setting it without a TTY emits
                # a fixture-only error; still assert the effective option below.
                + ("" if zle else "unsetopt zle\n") + fragment
            )
            command = 'print -r -- SHELL_READY; print -r -- "ZLE=$options[zle]"; if [[ -n ${ATUIN_SESSION-} ]]; then print -r -- ATUIN_READY; fi'
            result = subprocess.run(
                [str(args.zsh), "-d", *( ["-l"] if login else []), "-i", "-c", command],
                env=env, capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, "", "fresh shell startup emitted an error")
            self.assertIn("SHELL_READY", result.stdout)
            self.assertIn("ZLE=" + ("on" if zle else "off"), result.stdout)
            self.assertEqual("ATUIN_READY" in result.stdout, zle and available)

    def test_missing_initial_path_still_initializes(self):
        for login in (False, True):
            with self.subTest(login=login):
                self.startup(on_path=False, login=login)

    def test_existing_path_still_initializes(self):
        for login in (False, True):
            with self.subTest(login=login):
                self.startup(on_path=True, login=login)

    def test_non_zle_shell_skips_integration(self):
        for login in (False, True):
            with self.subTest(login=login):
                self.startup(on_path=False, zle=False, login=login)

    def test_unavailable_executable_does_not_break_startup(self):
        for login in (False, True):
            with self.subTest(login=login):
                self.startup(on_path=False, available=False, login=login)


if __name__ == "__main__":
    unittest.main(argv=[__file__])
