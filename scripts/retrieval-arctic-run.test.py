# SPDX-License-Identifier: MIT OR Apache-2.0
"""CLI-contract probes for retrieval-arctic-run.py (#2894).

Covers:
1. Strict argument parsing: no arguments, an unknown phase, and a known
   phase followed by an extra argument each exit 2 with a usage error that
   names the offending token, and neither creates .retrieval-rerun nor
   launches a worker (proved by the phase worker never being reached).
2. --help exits 0 with usage on stdout and, like every rejected invocation,
   leaves no .retrieval-rerun state behind.
3. Positive control: a valid phase gets past the parser to the lock step
   (it fails only because the lock directory is absent), proving the new
   rejection is confined to invalid input instead of disabling the script.
4. The memory clearance gate still applies to a valid invocation.

Each probe runs the real script as a subprocess in its own empty temporary
directory, so "did it create lock state?" is observable directly. The
invalid cases stop before the lock and before Bun, which is what makes the
probes safe to run on a populated laptop.

Run: python3 scripts/retrieval-arctic-run.test.py  (exit 0 = all probes passed)
"""

import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / 'scripts' / 'retrieval-arctic-run.py'


def run(args, approved=True):
    """Run the script in an empty temp dir; return (returncode, stdout, stderr, dir)."""
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ)
        env.pop('RETRIEVAL_ARCTIC_APPROVED', None)
        if approved:
            env['RETRIEVAL_ARCTIC_APPROVED'] = '1'
        result = subprocess.run(
            [sys.executable, '-I', str(SCRIPT), *args],
            cwd=tmp,
            text=True,
            capture_output=True,
            env=env,
            timeout=60,
        )
        state = pathlib.Path(tmp) / '.retrieval-rerun'
        return result.returncode, result.stdout, result.stderr, state.exists()


class ArcticRunCli(unittest.TestCase):
    def assert_rejected(self, args, offending):
        code, out, err, created_state = run(args)
        self.assertEqual(code, 2, f'{args}: expected usage exit 2, got {code}: {err}')
        self.assertIn('usage', err.lower())
        self.assertIn(offending, err)
        self.assertFalse(created_state, f'{args}: created .retrieval-rerun state')

    def test_no_argument_is_a_usage_error(self):
        self.assert_rejected([], 'phase')

    def test_unknown_phase_is_a_usage_error(self):
        self.assert_rejected(['bogus'], 'bogus')

    def test_extra_argument_is_a_usage_error(self):
        self.assert_rejected(['embed', 'typo'], 'typo')

    def test_help_prints_usage_without_side_effects(self):
        code, out, err, created_state = run(['--help'])
        self.assertEqual(code, 0, err)
        self.assertIn('usage', out.lower())
        self.assertFalse(created_state)

    def test_valid_phase_reaches_the_lock_step(self):
        # The empty temp dir has no .retrieval-rerun, so the lock step raises
        # FileNotFoundError naming arctic.lock: the parser let this through.
        code, out, err, created_state = run(['embed'])
        self.assertNotEqual(code, 2, f'valid phase was rejected as usage: {err}')
        self.assertIn('arctic.lock', err)
        self.assertFalse(created_state)

    def test_clearance_gate_still_applies(self):
        code, out, err, created_state = run(['embed'], approved=False)
        self.assertNotEqual(code, 0)
        self.assertIn('Explicit memory clearance required', err)
        self.assertFalse(created_state)


if __name__ == '__main__':
    unittest.main()
