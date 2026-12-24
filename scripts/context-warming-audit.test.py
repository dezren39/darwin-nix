# SPDX-License-Identifier: MIT OR Apache-2.0
"""Fixture tests for context-warming-audit.py (issue #2798)."""
import datetime
import json
import pathlib
import sqlite3
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("context-warming-audit.py")
BASE = datetime.datetime(2026, 12, 24, tzinfo=datetime.timezone.utc)
BASE_MS = int(BASE.timestamp() * 1000)


def run_audit(rows, marker_offset_ms=0, db_name="opencode.db"):
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        log = root / "opencode.log"
        stamp = (BASE + datetime.timedelta(milliseconds=marker_offset_ms)).isoformat().replace("+00:00", "Z")
        log.write_text(
            f'timestamp={stamp} message="warming session" sessionID=s1\n'
        )
        db = root / db_name
        con = sqlite3.connect(db)
        con.execute(
            "CREATE TABLE route_attempt (id TEXT, time_started INT, time_ended INT,"
            " session_id TEXT, assistant_message_id TEXT, provider_id TEXT,"
            " model_id TEXT, outcome TEXT, tokens_input INT, tokens_output INT,"
            " tokens_reasoning INT, tokens_cache_read INT, tokens_cache_write INT,"
            " cost_usd REAL)"
        )
        con.execute("CREATE TABLE event (type TEXT, created INT)")
        con.executemany("INSERT INTO route_attempt VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)", rows)
        con.commit()
        con.close()
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--db", str(db), "--log", str(log),
             "--days", "1", "--to-ms", str(BASE_MS + 86_400_000)],
            capture_output=True, text=True, timeout=30,
        )
        assert result.returncode == 0, result.stderr
        return json.loads(result.stdout)


def row(rid, started, ended, assistant, cache_read=0):
    return (rid, BASE_MS + started, None if ended is None else BASE_MS + ended,
            "s1", assistant, "p", "m", "ok", 10, 1, 0, cache_read, 0, 0.0)


class WarmingAuditTest(unittest.TestCase):
    def test_in_flight_previous_attempt_does_not_crash(self):
        report = run_audit([
            row("warm", 1000, 1500, None),
            row("prev", 2000, None, "a1"),          # in flight: time_ended NULL
            row("next", 3000, 4000, "a2", cache_read=5),
        ])
        self.assertEqual(report["cached_primary_with_warm_in_previous_5m"]["requests"], 1)
        self.assertEqual(
            report["cached_primary_with_warm_and_gap_over_5m_candidates"]["requests"], 0)

    def test_known_long_gap_still_counts_beyond_natural(self):
        report = run_audit([
            row("prev", 0, 10_000, "a0"),
            row("warm", 401_000, 401_500, None),
            row("next", 410_000, 411_000, "a2", cache_read=5),
        ], marker_offset_ms=400_000)
        self.assertEqual(
            report["cached_primary_with_warm_and_gap_over_5m_candidates"]["requests"], 1)


    def test_db_path_with_uri_metacharacters_opens_readonly(self):
        # #2847: '?'/'#' in --db must not change sqlite URI parsing.
        report = run_audit(
            [row("warm", 1000, 1500, None)],
            db_name="opencode?mode=rwc#x.db",
        )
        self.assertEqual(report["explicit_warm_markers"], 1)


if __name__ == "__main__":
    unittest.main()
