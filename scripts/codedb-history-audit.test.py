# SPDX-License-Identifier: MIT OR Apache-2.0
"""Fixture tests for codedb-history-audit.py CLI flag parsing (issue #2800)."""
import json
import os
import pathlib
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = pathlib.Path(__file__).with_name("codedb-history-audit.py")
COMMANDS = [
    ("codedb proj context --local=false", "hybrid"),
    ("codedb proj context --locality", "(omitted: upstream hybrid default)"),
    ("codedb proj context --query '--local'", "(omitted: upstream hybrid default)"),
    ("codedb proj context --local", "local"),
    ("codedb proj context --semantic local", "local"),
    ("codedb proj context --semantic=hybrid", "hybrid"),
    ("codedb proj context -- --local", "(omitted: upstream hybrid default)"),
]


class CodedbHistoryAuditTest(unittest.TestCase):
    def test_cli_semantic_token_parsing(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = pathlib.Path(tmp)
            (home / ".local/state/mcpx/call-ledger").mkdir(parents=True)
            db = home / ".local/share/opencode/opencode.db"
            db.parent.mkdir(parents=True)
            con = sqlite3.connect(db)
            con.execute("CREATE TABLE session_part (session_id TEXT, type TEXT,"
                        " time_created INT, data TEXT)")
            now_ms = int(time.time() * 1000)
            for i, (command, _expected) in enumerate(COMMANDS):
                data = json.dumps({"name": "shell",
                                   "state": {"input": {"command": command}}})
                con.execute("INSERT INTO session_part VALUES (?,?,?,?)",
                            (f"s{i}", "tool", now_ms + i, data))
            con.commit()
            con.close()
            result = subprocess.run(
                [sys.executable, str(SCRIPT)],
                env={**os.environ, "HOME": str(home)},
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            invocations = json.loads(result.stdout)["literal_context_invocations"]
            self.assertEqual([inv["semantic"] for inv in invocations],
                             [expected for _cmd, expected in COMMANDS])


    def test_malformed_ledger_and_part_rows_skipped(self):
        # #2848: blank/scalar ledger lines and non-object part/state
        # used to crash the audit instead of being skipped.
        with tempfile.TemporaryDirectory() as tmp:
            home = pathlib.Path(tmp)
            ledger = home / ".local/state/mcpx/call-ledger"
            ledger.mkdir(parents=True)
            (ledger / "a.jsonl").write_text(
                "\n42\n[1]\nnot json\n"
                + json.dumps({"server": "codedb", "tool": "t",
                              "ts": 1, "outcome": "ok"}) + "\n"
            )
            db = home / ".local/share/opencode/opencode.db"
            db.parent.mkdir(parents=True)
            con = sqlite3.connect(db)
            con.execute("CREATE TABLE session_part (session_id TEXT, type TEXT,"
                        " time_created INT, data TEXT)")
            now_ms = int(time.time() * 1000)
            rows = [
                "42",
                json.dumps({"name": "shell", "note": "codedb", "state": [1]}),
                json.dumps({"name": "shell", "state": {"input":
                            {"command": "codedb proj context --local"}}}),
            ]
            for i, data in enumerate(rows):
                # 'codedb' substring keeps every row in the LIKE window.
                con.execute("INSERT INTO session_part VALUES (?,?,?,?)",
                            (f"s{i}", "tool", now_ms + i,
                             data if "codedb" in data else data + " codedb"))
            con.commit()
            con.close()
            result = subprocess.run(
                [sys.executable, str(SCRIPT)],
                env={**os.environ, "HOME": str(home)},
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads(result.stdout)
            self.assertEqual(report["ledger_tool_counts"], {"t": 1})
            self.assertEqual(
                [inv["semantic"] for inv in report["literal_context_invocations"]],
                ["local"])


if __name__ == "__main__":
    unittest.main()
