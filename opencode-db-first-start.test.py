#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""First-start oracles. All files, including the simulated Core DB, are fixtures."""
import argparse
import contextlib
import importlib.util
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location('first_start', ROOT / 'opencode-db-first-start.py')


def fixture_schema(path, sessions=0):
    with contextlib.closing(sqlite3.connect(path)) as db, db:
        db.executescript('''
            CREATE TABLE session_v2 (id TEXT PRIMARY KEY);
            CREATE TABLE session_message (id TEXT PRIMARY KEY);
            CREATE TABLE session_part (id TEXT PRIMARY KEY);
            CREATE TABLE _runtime_database_owner (id TEXT PRIMARY KEY);
            CREATE TABLE migration (id TEXT PRIMARY KEY);
            INSERT INTO migration VALUES ('real-fixture-migration');
        ''')
        db.executemany('INSERT INTO session_v2 VALUES (?)', [(str(i),) for i in range(sessions)])
    path.chmod(0o600)


class FirstStart(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory(dir=os.environ['TMPDIR'])
        self.addCleanup(root.cleanup)
        self.home = Path(root.name).resolve()
        self.db = self.home / '.local/share/opencode/opencode.db'
        self.db.parent.mkdir(parents=True)
        self.state = self.home / '.local/state/opencode-db-guard'
        self.state.mkdir(mode=0o700, parents=True)
        self.args = argparse.Namespace(action='initialize', reason='reviewed new machine', tx_id='ab' * 16,
                                       system='/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-darwin-system-fixture')
        self.host = 'YW20NCW40V'
        self.initializer = first.Start(self.home, self.host, Path('/unused/store-core'), self.home / 'offsite')
        self.initializer.pause_state.mkdir(mode=0o700)
        self.barrier_lock = self.initializer.pause_state / '.barrier.flock'
        self.barrier_lock.touch(mode=0o600)
        self.addCleanup(patch.stopall)
        patch.object(first.Start, 'deployment', return_value=None).start()
        patch.object(first.Start, 'assert_idle', return_value=None).start()
        patch.object(first.Start, 'bootstrap', side_effect=lambda work: fixture_schema(work / 'opencode.db')).start()

    def run_init(self):
        self.initializer.run(self.args)

    def test_explicit_opt_in_publishes_one_migrated_private_file(self):
        self.assertFalse(self.db.exists())
        self.run_init()
        self.assertEqual(self.db.stat().st_mode & 0o777, 0o600)
        with contextlib.closing(sqlite3.connect(f'file:{self.db}?mode=ro', uri=True)) as connection:
            self.assertEqual(connection.execute('SELECT id FROM migration').fetchall(), [('real-fixture-migration',)])
            self.assertEqual(connection.execute('SELECT count(*) FROM session_v2').fetchone(), (0,))
        self.assertIn('sessions=0\n', (self.state / 'watermark').read_text())
        self.assertIn('reviewed new machine', (self.state / 'first-start.json').read_text())
        previous = self.db.stat()
        with self.assertRaisesRegex(first.Refused, 'already initialized'):
            self.run_init()
        self.args.action = 'recover'
        self.run_init()
        self.assertEqual((self.db.stat().st_ino, self.db.stat().st_mtime_ns), (previous.st_ino, previous.st_mtime_ns))
        self.db.unlink()
        for action in ('initialize', 'recover'):
            self.args.action = action
            with self.assertRaisesRegex(first.Refused, 'already initialized'):
                self.run_init()
        self.assertFalse(self.db.exists())

    def test_existing_guard_allows_initialized_fixture_and_refuses_loss(self):
        env = {'HOME': str(self.home), 'PATH': os.environ['PATH'],
               'OPENCODE_DB_PATH': str(self.db), 'OPENCODE_DB_GUARD_STATE': str(self.state),
               'OPENCODE_DB_SQLITE3': shutil.which('sqlite3'), 'OPENCODE_DB_GUARD_PYTHON': sys.executable}
        self.assertIsNotNone(env['OPENCODE_DB_SQLITE3'])
        command = ['bash', str(ROOT / 'opencode-db-guard.sh'), '__gate-eval']

        def verdict():
            return subprocess.run(command, env=env, capture_output=True, text=True, timeout=10)

        absent = verdict()
        self.assertEqual(absent.returncode, 1, absent.stderr)
        self.assertIn('is missing', absent.stdout)
        self.run_init()
        ready = verdict()
        self.assertEqual((ready.returncode, ready.stdout), (0, 'OK\n'), ready.stderr)
        self.db.unlink()
        loss = verdict()
        self.assertEqual(loss.returncode, 1, loss.stderr)
        self.assertIn('is missing', loss.stdout)
        self.assertFalse(self.db.exists())

    def test_busy_backup_barrier_refuses_before_opt_in(self):
        with first.Start.lock(self.barrier_lock):
            with self.assertRaisesRegex(first.Refused, 'holds .barrier.flock'):
                self.run_init()
        self.assertFalse(self.initializer.claim.exists())
        self.assertFalse(self.db.exists())

    def test_history_and_orphan_siblings_refuse_without_modifying_evidence(self):
        for path in (self.state / 'watermark', self.state / 'QUARANTINE', self.state / 'history',
                     self.db.parent / 'backup', self.db.with_name('opencode.db-wal'),
                     self.db.with_name('opencode.db.owner.dead.json'), self.db.with_name('opencode-dev.db'),
                     self.home / 'offsite'):
            with self.subTest(path=path):
                path.write_bytes(b'preserve-this')
                try:
                    before = path.stat().st_ino
                    with self.assertRaises(first.Refused):
                        self.run_init()
                    self.assertEqual((path.stat().st_ino, path.read_bytes()), (before, b'preserve-this'))
                    self.assertFalse((self.state / 'first-start.json').exists())
                finally:
                    path.unlink()
        dangling = self.db.with_name('opencode.db.owner.json')
        dangling.symlink_to(self.home / 'nonexistent')
        with self.assertRaises(first.Refused):
            self.run_init()
        self.assertTrue(dangling.is_symlink())

    def test_recover_private_staging_after_interruption(self):
        with patch.object(first.Start, 'bootstrap', side_effect=OSError('interrupted')):
            with self.assertRaisesRegex(OSError, 'interrupted'):
                self.run_init()
        self.assertFalse(self.db.exists())
        self.assertFalse((self.state / 'watermark').exists())
        with self.assertRaisesRegex(first.Refused, 'recover'):
            self.run_init()
        self.args.action = 'recover'
        self.run_init()
        self.assertTrue(self.db.is_file())

    def test_recover_own_publication_without_replacing_its_inode(self):
        with patch.object(first.Start, 'accept_zero', side_effect=OSError('interrupted')):
            with self.assertRaisesRegex(OSError, 'interrupted'):
                self.run_init()
        inode = self.db.stat().st_ino
        self.args.action = 'recover'
        self.run_init()
        self.assertEqual(self.db.stat().st_ino, inode)
        self.assertEqual(self.db.stat().st_nlink, 1)

    def test_foreign_file_winning_publication_race_is_preserved(self):
        rename = first.rename_exclusive

        def collide(source, destination):
            if destination == self.db:
                self.db.write_bytes(b'other process won the race')
            rename(source, destination)

        with patch.object(first, 'rename_exclusive', collide):
            with self.assertRaisesRegex(first.Refused, 'appeared during publication'):
                self.run_init()
        before = self.db.stat().st_ino
        self.args.action = 'recover'
        with self.assertRaises(first.Refused):
            self.run_init()
        self.assertEqual((self.db.stat().st_ino, self.db.read_bytes()), (before, b'other process won the race'))
        self.assertFalse((self.state / 'watermark').exists())

    def test_lost_staged_and_published_file_stops_recovery(self):
        with patch.object(first.Start, 'publish', side_effect=OSError('interrupted')):
            with self.assertRaisesRegex(OSError, 'interrupted'):
                self.run_init()
        staged, = self.initializer.attempts.glob('*/opencode.db')
        staged.unlink()
        self.args.action = 'recover'
        with self.assertRaisesRegex(first.Refused, 'will not recreate'):
            self.run_init()
        self.assertFalse(self.db.exists())
        self.assertFalse((self.state / 'watermark').exists())

    def test_recovery_refuses_a_different_transaction(self):
        with patch.object(first.Start, 'bootstrap', side_effect=OSError('interrupted')):
            with self.assertRaisesRegex(OSError, 'interrupted'):
                self.run_init()
        self.args.action = 'recover'
        self.args.tx_id = 'ff' * 16
        with self.assertRaisesRegex(first.Refused, 'different host or campaign'):
            self.run_init()
        self.assertFalse(self.db.exists())

    def test_wal_mode_is_closed_before_publication(self):
        def make_wal(work):
            path = work / 'opencode.db'
            fixture_schema(path)
            with contextlib.closing(sqlite3.connect(path)) as db:
                self.assertEqual(db.execute('PRAGMA journal_mode=WAL').fetchone(), ('wal',))
                with db:
                    db.execute("INSERT INTO migration VALUES ('fixture-wal-write')")

        with patch.object(first.Start, 'bootstrap', side_effect=make_wal):
            self.run_init()
        with contextlib.closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute('PRAGMA journal_mode').fetchone(), ('delete',))
            self.assertEqual(db.execute("SELECT id FROM migration WHERE id='fixture-wal-write'").fetchone(),
                             ('fixture-wal-write',))

    def test_nonempty_schema_cannot_gain_a_zero_watermark(self):
        with patch.object(first.Start, 'bootstrap', side_effect=lambda work: fixture_schema(work / 'opencode.db', 1)):
            with self.assertRaises(first.Refused):
                self.run_init()
        self.assertFalse(self.db.exists())
        self.assertFalse((self.state / 'watermark').exists())


if __name__ == '__main__':
    first = importlib.util.module_from_spec(SPEC)
    if not Path(SPEC.origin).is_file():
        raise SystemExit('RED: existing config has no explicit guarded first-start command')
    SPEC.loader.exec_module(first)
    unittest.main()
