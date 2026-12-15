"""Check the evaluated wrapper recipe and its real sandbox-compatible ps input."""
import argparse
import os
from pathlib import Path
import shlex
import stat
import subprocess
import unittest

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("recipe", type=Path)
parser.add_argument("expected_ps", type=Path)
args = parser.parse_args()


class ManagedPsTest(unittest.TestCase):
    def test_wrapper_binds_the_expected_packaged_ps(self):
        # Parse the evaluated makeShellWrapper argv, not comments in flake.nix.
        lexer = shlex.shlex(args.recipe.read_text().replace("\\\n", ""), posix=True)
        lexer.whitespace_split = True
        lexer.commenters = "#"
        words = list(lexer)
        bindings = [
            words[index + 2]
            for index in range(len(words) - 2)
            if words[index:index + 2] == ["--set", "OPENCODE_MANAGED_PS_BIN"]
        ]
        self.assertEqual(bindings, [str(args.expected_ps)])

    def test_packaged_ps_is_non_setuid_and_reads_the_owned_process(self):
        # Independent oracle: OS mode bits and a real process query. macOS
        # Seatbelt rejects setuid /bin/ps even with an allow-default profile.
        self.assertTrue(str(args.expected_ps).startswith("/nix/store/"))
        metadata = args.expected_ps.stat()
        self.assertTrue(stat.S_ISREG(metadata.st_mode))
        self.assertFalse(metadata.st_mode & stat.S_ISUID)
        pid = subprocess.run(
            [str(args.expected_ps), "-p", str(os.getpid()), "-o", "pid="],
            capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(pid.returncode, 0, pid.stderr)
        self.assertEqual(pid.stdout.strip(), str(os.getpid()))
        command = subprocess.run(
            [str(args.expected_ps), "-p", str(os.getpid()), "-o", "args="],
            capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(command.returncode, 0, command.stderr)
        self.assertIn(Path(__file__).name, command.stdout)


if __name__ == "__main__":
    unittest.main(argv=[__file__])
