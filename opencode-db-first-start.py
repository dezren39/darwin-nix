#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Operator-only initialization of a never-used Darwin host's OpenCode DB."""
from __future__ import annotations

import argparse
import contextlib
import ctypes
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import selectors
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit


class Refused(RuntimeError):
    pass


def stamp():
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def present(path):
    try:
        path.lstat()
    except FileNotFoundError:
        return False
    return True


def private_dir(path):
    metadata = path.lstat()
    if path.resolve(strict=True) != path or not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != os.getuid() or metadata.st_mode & 0o077:
        raise Refused(f'expected a private, unaliased directory: {path}')


def private_file(path):
    metadata = path.lstat()
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != os.getuid() or metadata.st_nlink != 1 or stat.S_IMODE(metadata.st_mode) != 0o600:
        raise Refused(f'expected a single-link owner-only file: {path}')
    return metadata


def read_private(path, limit=256 * 1024):
    before = private_file(path)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), 'rb') as stream:
        after = os.fstat(stream.fileno())
        if (before.st_dev, before.st_ino) != (after.st_dev, after.st_ino):
            raise Refused(f'file changed while opening: {path}')
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise Refused(f'file is too large: {path}')
    return data


def fsync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def rename_exclusive(source, destination):
    # Darwin <sys/stdio.h>: RENAME_EXCL refuses every existing destination,
    # including a dangling symlink. Never emulate it with a check then rename.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(os.fsencode(source), os.fsencode(destination), 0x00000004) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def write_private(path, data, *, replace=False):
    fd, name = tempfile.mkstemp(prefix='.first-start-', dir=path.parent)
    tmp = Path(name)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        if replace:
            os.replace(tmp, path)
        else:
            rename_exclusive(tmp, path)
        fsync_dir(path.parent)
    finally:
        tmp.unlink(missing_ok=True)


class Start:
    def __init__(self, home, host, core, offsite):
        self.home, self.host, self.core, self.offsite = home, host, core, offsite
        self.db = home / '.local/share/opencode/opencode.db'
        self.state = home / '.local/state/opencode-db-guard'
        self.claim = self.state / 'first-start.json'
        self.mark = self.state / 'watermark'
        self.attempts = self.db.parent / '.opencode-first-start'
        self.pause_state = self.state / 'deploy-control'

    def deployment(self, args):
        if os.getuid() == 0 or os.geteuid() != os.getuid() or Path(pwd.getpwuid(os.getuid()).pw_dir) != self.home:
            raise Refused('run locally as the configured host user, without sudo')
        host = subprocess.check_output(['/usr/sbin/scutil', '--get', 'LocalHostName'], text=True, timeout=5).strip()
        if host != self.host:
            raise Refused(f'first start is enabled only on {self.host}')
        if not re.fullmatch(r'/nix/store/[a-z0-9]{32}-darwin-system-[^/]+', args.system):
            raise Refused('use the exact sealed candidate system path')
        current = Path('/run/current-system').resolve(strict=True)
        if current != Path(args.system) or current != Path('/nix/var/nix/profiles/system').resolve(strict=True):
            raise Refused('the sealed candidate must be registered and current')
        package = (current / 'sw/bin/opencode-db-first-start').resolve(strict=True).parent.parent
        if (package / 'libexec/opencode-db-first-start.py').resolve(strict=True) != Path(sys.argv[0]).resolve(strict=True):
            raise Refused('use the sealed candidate’s installed first-start command')
        if not self.core.is_absolute() or not str(self.core).startswith('/nix/store/') or not os.access(self.core, os.X_OK):
            raise Refused('expected the selected immutable Core executable')
        control = self.home / '.local/state/openchamber/deploy-control'
        private_dir(control)
        private_dir(self.pause_state)
        if present(control / 'defer-next-activation') or read_private(control / 'deferred-activation', 33) != (args.tx_id + '\n').encode():
            raise Refused('matching OpenChamber deployment deferral is required')
        private_file(control / f'deployed-key-{args.tx_id}')
        chamber = subprocess.run(['/bin/launchctl', 'print', f'gui/{os.getuid()}/org.nixos.openchamber'],
                                 capture_output=True, text=True, timeout=10, env={'LC_ALL': 'C'})
        if chamber.returncode != 113 or 'could not find service' not in chamber.stderr.lower():
            raise Refused('could not prove that the deferred OpenChamber launch agent is unloaded')
        barrier = json.loads(read_private(self.pause_state / 'PAUSED'))
        if not isinstance(barrier, dict) or (barrier.get('schema_version'), barrier.get('state'), barrier.get('tx_id')) != (1, 'paused', args.tx_id):
            raise Refused('matching backup-job pause is required')

    @staticmethod
    @contextlib.contextmanager
    def lock(path, *, create=False):
        private_dir(path.parent)
        flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
        fd = os.open(path, flags | (os.O_CREAT if create else 0), 0o600)
        try:
            opened = os.fstat(fd)
            named = private_file(path)
            if (opened.st_dev, opened.st_ino) != (named.st_dev, named.st_ino):
                raise Refused(f'lock changed while opening: {path.name}')
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise Refused(f'another database protection operation holds {path.name}') from exc
            yield
        finally:
            os.close(fd)

    def history(self, *, own_db=False, own_mark=False):
        paths = [self.state / name for name in ('QUARANTINE', 'history', 'log-offset')]
        paths.extend((self.db.parent / 'backup', self.db.parent / '.opencode.db-litestream', self.offsite,
                      self.home / '.local/state/opencode-litestream',
                      self.home / '.config/openchamber/managed-opencode/store.json',
                      self.home / '.local/state/openchamber/deployed'))
        if not own_mark:
            paths.append(self.mark)
        if any(present(path) for path in paths):
            raise Refused('database history, guard state or a backup exists; this is not a clean host')
        for path in self.db.parent.iterdir():
            if path == self.db and own_db:
                continue
            if re.match(r'^opencode[^/]*\.db(?:$|[.-])', path.name) or path.name in ('opencode.sqlite', 'storage'):
                raise Refused(f'database family or legacy storage exists: {path.name}')

    def save(self, record, *, replace=True):
        write_private(self.claim, (json.dumps(record, sort_keys=True) + '\n').encode(), replace=replace)

    def bootstrap(self, work):
        # Genuine Core migrations, against a disposable file on the same
        # filesystem. No live config, credentials, service registration or DB.
        home = work / 'home'
        home.mkdir(mode=0o700)
        env = {'HOME': str(home), 'TMPDIR': str(work), 'PATH': '/usr/bin:/bin',
               'OPENCODE_DB': str(work / 'opencode.db'), 'OPENCODE_DISABLE_MODELS_FETCH': '1',
               'OPENCODE_DISABLE_EMBEDDING': '1', 'OPENCODE_CONFIG_PROJECT_DISABLE': '1',
               'OPENCODE_DISABLE_CLAUDE_CODE': '1', 'OPENCODE_DISABLE_FILEWATCHER': '1',
               'OPENCODE_MCPX_DAEMON': '0'}
        for name in ('CONFIG', 'CACHE', 'DATA', 'STATE', 'RUNTIME'):
            path = home / name.lower()
            path.mkdir(mode=0o700)
            env[f'XDG_{name}_{"DIR" if name == "RUNTIME" else "HOME"}'] = str(path)
        env['XDG_CONFIG_DIRS'] = env['XDG_CONFIG_HOME']
        env['XDG_DATA_DIRS'] = env['XDG_DATA_HOME']
        with (work / 'core.stderr').open('xb') as stderr, subprocess.Popen(
            [str(self.core), 'serve', '--stdio', '--hostname', '127.0.0.1', '--port', '0'],
            cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr,
            start_new_session=True,
        ) as child:
            try:
                self.wait_ready(child, work / 'core.stderr')
                child.stdin.close()
                if child.wait(timeout=30) != 0:
                    raise Refused(f'Core did not exit cleanly after staging; inspect {work / "core.stderr"}')
            finally:
                if child.poll() is None:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait()

    @staticmethod
    def wait_ready(child, log):
        deadline = time.monotonic() + 60
        output = b''
        with selectors.DefaultSelector() as selector:
            selector.register(child.stdout, selectors.EVENT_READ)
            while time.monotonic() < deadline and len(output) < 256 * 1024:
                if not selector.select(max(0, deadline - time.monotonic())):
                    break
                chunk = os.read(child.stdout.fileno(), 4096)
                if not chunk:
                    break
                output += chunk
                for line in output.splitlines():
                    try:
                        message = json.loads(line)
                        url = urlsplit(message.get('url', '')) if isinstance(message, dict) else None
                        if url and url.scheme == 'http' and url.hostname == '127.0.0.1' and url.port:
                            return
                    except (ValueError, TypeError):
                        continue
        raise Refused(f'staged Core did not announce a private ready listener; inspect {log}')

    @staticmethod
    def finalize_staged(db):
        private_dir(db.parent)
        private_file(db)
        # Core can exit cleanly and leave SQLite's WAL and SHM behind. Let
        # SQLite checkpoint and remove them; never discard a journal by hand.
        journals = {db.name + '-wal', db.name + '-shm'}
        for path in db.parent.iterdir():
            if path.name in journals:
                private_file(path)
            elif path.name.startswith((db.name + '-', db.name + '.')):
                raise Refused(f'unexpected staged database sidecar: {path.name}')
        with contextlib.closing(sqlite3.connect(db.as_uri() + '?mode=rw', uri=True, timeout=0)) as connection:
            if connection.execute('PRAGMA journal_mode=DELETE').fetchone() != ('delete',):
                raise Refused('could not checkpoint the staged database to a single file')

    @staticmethod
    def validate(db):
        private_file(db)
        if any(db.parent.glob(db.name + '-*')) or any(db.parent.glob(db.name + '.*')):
            raise Refused('staged database has uncheckpointed or owner sidecars')
        with contextlib.closing(sqlite3.connect(db.as_uri() + '?mode=ro&immutable=1', uri=True)) as connection:
            if connection.execute('PRAGMA quick_check').fetchall() != [('ok',)]:
                raise Refused('staged database failed SQLite quick_check')
            for table in ('session_v2', 'session_message', 'session_part'):
                if connection.execute(f'SELECT count(*) FROM {table}').fetchone() != (0,):
                    raise Refused('staged database is not empty of session history')
            if not connection.execute('SELECT id FROM migration LIMIT 1').fetchone():
                raise Refused('staged database has no Core migration provenance')
            if connection.execute('SELECT count(*) FROM _runtime_database_owner').fetchone() != (0,):
                raise Refused('staged Core did not release database ownership')

    @staticmethod
    def fingerprint(path):
        metadata = private_file(path)
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, 'rb') as stream:
            current = os.fstat(stream.fileno())
            if (metadata.st_dev, metadata.st_ino) != (current.st_dev, current.st_ino):
                raise Refused('staged database identity changed during verification')
            digest = hashlib.file_digest(stream, 'sha256').hexdigest()
            os.fsync(stream.fileno())
        return {'device': metadata.st_dev, 'inode': metadata.st_ino, 'sha256': digest}

    def assert_idle(self):
        # The deferred launch agent is unloaded. Also refuse physical Core or
        # Chamber processes outside launchd before publication. Command lines
        # are checked locally and never emitted or persisted.
        result = subprocess.run(['/bin/ps', '-ww', '-axo', 'pid=,uid=,args='],
                                capture_output=True, text=True, timeout=10, check=True)
        saw_self = False
        for line in result.stdout.splitlines():
            parts = line.split(maxsplit=2)
            if len(parts) != 3:
                continue
            pid, uid, args = parts
            saw_self |= pid == str(os.getpid()) and uid == str(os.getuid())
            if uid == str(os.getuid()) and re.search(r'(?:^|[\s/])opencode(?:\s|$).*\bserve\b|openchamber(?:[^\s]*)/[^\s]*openchamber', args):
                raise Refused(f'Core or Chamber server is still running (PID {pid})')
        if not saw_self or result.stderr.strip():
            raise Refused('could not establish a working process inventory')

    def publish(self, record):
        # Check the family again as close to the exclusive rename as possible.
        self.history(own_db=True, own_mark=present(self.db))
        name = record.get('stage', '')
        if not re.fullmatch(r'attempt-[a-z0-9_]{8}', name):
            raise Refused('invalid staging path in first-start receipt')
        staged = self.attempts / name / 'opencode.db'
        private_dir(staged.parent)
        if present(self.db):
            if present(staged) or self.fingerprint(self.db) != record['file']:
                raise Refused('database was created by another process or changed; leave it untouched')
        else:
            if not present(staged) or self.fingerprint(staged) != record['file']:
                raise Refused('recorded database is missing or changed; will not recreate it')
            try:
                rename_exclusive(staged, self.db)
            except FileExistsError as exc:
                raise Refused('database appeared during publication; left it untouched') from exc
            fsync_dir(staged.parent)
        fsync_dir(self.db.parent)

    def confirm_published(self, record):
        self.history(own_db=True, own_mark=True)
        if self.fingerprint(self.db) != record['file']:
            raise Refused('published database changed; leave it untouched')

    def accept_zero(self, record, *, completed=False):
        watermark = f"sessions=0\nupdated={record['at']}\nreason=first-start {record['tx']}\n".encode()
        if present(self.mark) or completed:
            if read_private(self.mark) != watermark:
                raise Refused('unexpected watermark; refusing to replace it')
        else:
            write_private(self.mark, watermark)

    def run(self, args):
        self.deployment(args)
        if self.db.parent.resolve() != self.db.parent:
            raise Refused('database directory is aliased')
        self.db.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        data_dir = self.db.parent.lstat()
        if not stat.S_ISDIR(data_dir.st_mode) or data_dir.st_uid != os.getuid() or data_dir.st_mode & 0o022:
            raise Refused('database directory is not a directory owned by the configured user or is writable by others')
        identity = {'version': 1, 'host': self.host, 'uid': os.getuid(), 'home': str(self.home),
                    'db': str(self.db), 'tx': args.tx_id, 'system': args.system, 'core': str(self.core)}
        # Use the barrier's lock first, then the guard's lock, so neither a
        # concurrent resume nor a check/accept can interleave with publication.
        with self.lock(self.pause_state / '.barrier.flock'), self.lock(self.state / '.guard.flock', create=True):
            self.deployment(args)
            if present(self.claim):
                record = json.loads(read_private(self.claim))
                if not isinstance(record, dict):
                    raise Refused('invalid first-start receipt')
                if any(record.get(key) != value for key, value in identity.items()):
                    raise Refused('first-start receipt belongs to a different host or campaign')
                if record.get('phase') == 'complete':
                    if args.action != 'recover' or not present(self.db):
                        raise Refused('already initialized; absent data must be investigated or restored')
                    self.assert_idle()
                    self.confirm_published(record)
                    self.accept_zero(record, completed=True)
                    print('First-start database already initialized for this campaign.')
                    return
                if args.action != 'recover':
                    raise Refused('interrupted first start; use recover with the original system and transaction')
            else:
                if args.action != 'initialize':
                    raise Refused('there is no recorded first-start attempt to recover')
                self.history()
                self.assert_idle()
                if present(self.attempts):
                    raise Refused('unclaimed staging history exists; do not erase it to reinitialize')
                record = dict(identity, phase='pending', at=stamp(), reason=args.reason)
                self.save(record, replace=False)
                print(f"{record['at']} first-start opted in: {self.host} {args.tx_id} ({args.reason})", flush=True)
            if record.get('phase') == 'pending':
                self.history()
                self.assert_idle()
                self.attempts.mkdir(mode=0o700, exist_ok=True)
                private_dir(self.attempts)
                work = Path(tempfile.mkdtemp(prefix='attempt-', dir=self.attempts))
                self.bootstrap(work)
                staged = work / 'opencode.db'
                self.finalize_staged(staged)
                self.validate(staged)
                record.update(phase='ready', stage=work.name, file=self.fingerprint(staged))
                # Make the staging name durable before writing a receipt
                # that no longer allows recovery to create a new staging DB.
                for directory in (work, self.attempts, self.db.parent):
                    fsync_dir(directory)
                self.save(record)
            if record.get('phase') != 'ready':
                raise Refused('unrecognized first-start receipt phase')
            self.deployment(args)
            self.assert_idle()
            self.publish(record)
            self.confirm_published(record)
            self.accept_zero(record)
            self.save(dict(record, phase='complete', finished=stamp()))
        print('First-start database initialized. Leave deployment deferral in place until the reviewed start step.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('initialize', 'recover'))
    parser.add_argument('--tx-id', required=True)
    parser.add_argument('--system', required=True)
    parser.add_argument('--reason')
    args = parser.parse_args()
    if not re.fullmatch(r'[0-9a-f]{32}', args.tx_id):
        parser.error('--tx-id must be the sealed 32-character deploy nonce')
    if args.action == 'initialize' and not re.fullmatch(r'[^\x00-\x1f\x7f]{1,160}', args.reason or ''):
        parser.error('initialize needs a short printable --reason')
    if args.action == 'recover' and args.reason is not None:
        parser.error('recover preserves the original opt-in reason')
    os.umask(0o077)
    try:
        home, core, offsite = (Path(os.environ['_OPENCODE_FIRST_START_' + key]) for key in ('HOME', 'CORE', 'OFFSITE'))
        Start(home, 'YW20NCW40V', core, offsite).run(args)
    except KeyError:
        print('opencode-db-first-start: use the candidate’s installed command', file=sys.stderr)
        return 1
    except (OSError, ValueError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as error:
        print(f'opencode-db-first-start: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
