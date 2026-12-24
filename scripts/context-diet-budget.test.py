# SPDX-License-Identifier: MIT OR Apache-2.0
"""Fixture tests for context-diet-budget.py instruction rows (issue #2797)."""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("context-diet-budget.py")
COLLIDING = "whole serialized request (includes preceding rows)"


def capture(root, name, instruction_entries):
    ctx = {
        "sessionID": name,
        "tools": {"t": {"description": "d", "input": {}}},
        "system": [{"text": "sys", "metadata": {"experimental": {
            "instructions": instruction_entries}}}],
    }
    req = {"model": "m", "tools": [{}],
           "messages": [{"role": "user", "content": "hi"},
                        {"role": "assistant", "content": "yo"}]}
    (root / f"{name}.context.json").write_text(json.dumps(ctx))
    (root / f"{name}.request.json").write_text(json.dumps(req))
    return str(root / name)


class ContextDietBudgetTest(unittest.TestCase):
    def test_duplicate_keys_aggregate_and_collisions_namespace(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            stub = root / "stub"
            stub.mkdir()
            (stub / "tiktoken.py").write_text(
                "class _Enc:\n"
                "    def encode(self, s):\n"
                "        return list(s)\n"
                "def get_encoding(name):\n"
                "    return _Enc()\n"
            )
            before = capture(root, "before", [
                {"key": "a", "text": "123"},
                {"key": "a", "text": "45"},
                {"key": COLLIDING, "text": "z"},
            ])
            after = capture(root, "after", [
                {"key": "a", "text": "x"},
                {"key": COLLIDING, "text": "z"},
            ])
            result = subprocess.run(
                [sys.executable, str(SCRIPT), before, after],
                env={**os.environ, "PYTHONPATH": str(stub)},
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            # Duplicate 'a' entries aggregate: 3 + 2 chars before, 1 after.
            self.assertIn("a: 5 -> 1; saved 4", result.stdout)
            # Colliding instruction key is namespaced, not overwritten.
            self.assertIn(f"{COLLIDING} (instruction): 1 -> 1; saved 0", result.stdout)
            self.assertIn(f"{COLLIDING}: ", result.stdout)


    def test_differing_instruction_keys_refused_by_name(self):
        # #2846: before-only key used to KeyError; after-only was omitted.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            stub = root / "stub"
            stub.mkdir()
            (stub / "tiktoken.py").write_text(
                "class _Enc:\n"
                "    def encode(self, s):\n"
                "        return list(s)\n"
                "def get_encoding(name):\n"
                "    return _Enc()\n"
            )
            before = capture(root, "before", [{"key": "only-before", "text": "x"}])
            after = capture(root, "after", [{"key": "only-after", "text": "x"}])
            result = subprocess.run(
                [sys.executable, str(SCRIPT), before, after],
                env={**os.environ, "PYTHONPATH": str(stub)},
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Incomparable instruction rows", result.stderr)
            self.assertIn("only-before", result.stderr)
            self.assertIn("only-after", result.stderr)
            self.assertNotIn("KeyError", result.stderr)


if __name__ == "__main__":
    unittest.main()
