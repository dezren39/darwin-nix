#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Mac-local switch: validate all arguments before effects; never retry activation.

No database access, service signals, git staging/commits, rollback or pruning.
Only the immutable sibling worker runs with sudo. OpenCode replacements require
the reviewed deploy lane, not a generic self-stopping script.
"""
import argparse
import contextlib
import datetime
import fcntl
import json
import os
from pathlib import Path
import platform
import re
import runpy
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid

PROFILE = Path('/nix/var/nix/profiles/system')
CURRENT = Path('/run/current-system')
PACKET = '~/.local/state/opencode-deploy/2026-12-15/candidate-33c8-5ec-d159/RUN-PACKET-IDENTITY-CORRECTED.md'
STORE_SYSTEM = re.compile(r'/nix/store/[a-z0-9]{32}-darwin-system-[^/]+')


class Refused(RuntimeError):
    pass


def positive(value):
    normalized = value.lstrip('0')
    if not re.fullmatch(r'[0-9]+', value) or len(normalized) > 10 or not normalized or not 0 < int(normalized) <= 2147483647:
        raise argparse.ArgumentTypeError('must be a positive integer <= 2147483647')
    return int(normalized)


def store_python_command(repo):
    # The caller can be code's justfile rather than the Nix checkout. Never
    # suggest .#darwin-switch in that unrelated current working directory.
    return shlex.join(['nix', 'run', str(repo) + '#darwin-switch', '--', '--repo', str(repo), '--activate-only'])


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, add_help=False, allow_abbrev=False)
    parser.add_argument('-h', '--help', action='store_true')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--build-only', action='store_true')
    mode.add_argument('--activate-only', nargs='?', const='', action='append', metavar='GENERATION')
    parser.add_argument('--no-commit', action='store_true', help='compatibility flag; logs replace marker commits')
    parser.add_argument('--update', action='store_true', help='update flake inputs first (./r default)')
    parser.add_argument('--dry-run', action='store_true', help='print plan; no subprocesses, writes or locks')
    parser.add_argument('--repo', type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument('--hostname', help='override LocalHostName (must be a configured host)')
    for phase in ('token-refresh', 'brew-upgrade', 'xcode', 'rosetta', 'health'):
        parser.add_argument('--skip-' + phase, action='store_true')
    args = parser.parse_args(argv)
    if args.activate_only is not None:
        if len(args.activate_only) != 1:
            parser.error('--activate-only given more than once (choose one GENERATION)')
        args.activate_only = args.activate_only[0]
    # Default argparse help exits before validating trailing arguments. A help
    # plus typo must fail instead, before any side effect (old script contract).
    if args.activate_only not in (None, ''):
        try:
            args.activate_only = positive(args.activate_only)
        except argparse.ArgumentTypeError as error:
            parser.error('--activate-only GENERATION ' + str(error))
    if args.hostname and not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9-]*', args.hostname):
        parser.error('--hostname must be a LocalHostName, not a flake expression')
    try:
        args.health_timeout = positive(os.environ.get('HEALTH_TIMEOUT') or '60')
    except argparse.ArgumentTypeError as error:
        parser.error('HEALTH_TIMEOUT ' + str(error))
    if args.update and args.activate_only is not None:
        parser.error('--update conflicts with --activate-only')
    if args.help:
        parser.print_help()
        return None
    return args


def phases(args):
    result = ['preflight', 'token-refresh']
    if args.activate_only is None:
        result += (['update'] if args.update else []) + ['xcode-license', 'build']
    if not args.build_only:
        result += ['activation-preflight', 'operator-approval']
        if not isinstance(args.activate_only, int):
            result += ['rosetta', 'macfuse']
        result += ['activate']
        if not isinstance(args.activate_only, int):
            result += ['brew-upgrade', 'xcode', 'health']
    return result


def private_directory(path):
    path.mkdir(parents=True, mode=0o700, exist_ok=True)
    metadata = path.lstat()
    if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != os.getuid() or metadata.st_mode & 0o077:
        raise Refused(f'directory must be owned by you and mode 0700: {path}')
    return path


@contextlib.contextmanager
def locked(path, owner=None):
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        metadata = os.fstat(fd)
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != (os.getuid() if owner is None else owner) or metadata.st_nlink != 1 or metadata.st_mode & 0o077:
            raise Refused(f'unsafe lock: {path}')
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Refused(f'another switch owns {path}; do not remove its lock') from None
        yield
    finally:
        os.close(fd)


def system_path(path):
    value = path.resolve(strict=True)
    if not STORE_SYSTEM.fullmatch(str(value)) or not os.access(value / 'sw/bin/darwin-rebuild', os.X_OK):
        raise Refused(f'not a built, immutable Darwin system: {value}')
    return value


def baseline():
    current, profile = system_path(CURRENT), system_path(PROFILE)
    if current != profile:
        raise Refused(f'profile/current disagree ({profile} vs {current}); resolve the previous partial switch first')
    match = re.fullmatch(r'system-([1-9][0-9]*)-link', PROFILE.readlink().name)
    if not match:
        raise Refused('cannot establish the active profile generation')
    return current, int(match[1])


def replacement(previous, target):
    """Immutable identities, not version strings or wrapper text alone."""
    changed = []
    for name in ('opencode', 'openchamber'):
        old, new = previous / 'sw/bin' / name, target / 'sw/bin' / name
        for path in (old, new):
            if path.is_symlink() and not path.exists():
                raise Refused(f'cannot establish package identity: {path}')
        old_id = old.resolve(strict=True) if old.exists() else None
        new_id = new.resolve(strict=True) if new.exists() else None
        if old_id != new_id:
            changed.append(name)
    return changed


def replacement_guard(previous, target):
    changed = replacement(previous, target)
    try:
        if not services_match(previous, target):
            changed.append('OpenChamber service/start/deploy identity')
    except (OSError, ValueError, RuntimeError) as error:
        changed.append('unproven service identity: ' + str(error))
    if changed:
        raise Refused('replaces ' + ', '.join(changed) + '; v1 does NOT stop servers or inspect the live database. '
                      'Ask the deploy lane for a NEW reviewed packet, using ' + PACKET +
                      ' as the reference. Do NOT rerun that consumed campaign. No sudo/profile/service change attempted.')


def services_match(previous, target):
    # One oracle shared with the standalone root worker. runpy imports only the
    # sibling's definitions under Python -I; no root main, subprocess or live I/O.
    helper = runpy.run_path(str(Path(__file__).with_name('darwin_switch_root.py')), run_name='switch_identity')
    return helper['services_match'](previous, target)


class Log:
    def __init__(self, path):
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        self.file = os.fdopen(fd, 'w', buffering=1)
        self.path, self.started, self.warnings = path, time.monotonic(), []

    def emit(self, message):
        line = f'[{time.monotonic() - self.started:7.1f}s] {message}\n'
        self.file.write(line)
        print(line, end='', flush=True)

    @contextlib.contextmanager
    def phase(self, name):
        start = time.monotonic()
        self.emit(f'==> {name}')
        try:
            yield
        finally:
            self.emit(f'<== {name} ({time.monotonic() - start:.1f}s)')

    def warning(self, message):
        self.warnings.append(message)
        self.emit('WARNING: ' + message)


class Runner:
    def __init__(self, repo, log):
        self.repo, self.log = repo, log

    def capture(self, command, *, timeout=30, check=True, env=None, cwd=None):
        # Metadata/secret probes only. Never log captured output: gh's token
        # remains in RAM, not command lines, environment, tracebacks or logs.
        result = subprocess.run([str(x) for x in command], cwd=self.repo if cwd is None else cwd, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                timeout=timeout, env=env)
        if check and result.returncode:
            raise Refused(f'{Path(str(command[0])).name} failed (exit {result.returncode}; captured output withheld)')
        return result

    def run(self, command, *, monitor=False, env=None, activation=False):
        self.log.emit('$ ' + shlex.join([str(x) for x in command]))
        # sudo's per-terminal approval is keyed by controlling tty + session.
        # setsid() here would discard the ticket just obtained by sudo -v.
        # Only the already-privileged root worker isolates its own children;
        # activation_signals still defers interrupts in this controller.
        if activation:
            self.log.emit('privileged launch retains the approved Terminal/session')
        child = subprocess.Popen([str(x) for x in command], cwd=self.repo, env=env,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 start_new_session=False)
        formatter = None
        output_error = None
        try:
            output = child.stdout
            if monitor:
                # Render nom directly to the terminal, but log human-readable
                # Nix events from its INPUT. Recording its animated screen
                # redraws produces megabytes of cursor-control spam, not a log.
                formatter = subprocess.Popen(['nom', '--json'], stdin=subprocess.PIPE,
                                             stderr=subprocess.STDOUT)
            formatter_input_failed = False
            with output:
                while data := (output.readline() if monitor else output.read1(65536)):
                    if formatter and not formatter_input_failed:
                        try:
                            formatter.stdin.write(data)
                            formatter.stdin.flush()
                        except (OSError, ValueError):
                            formatter_input_failed = True  # Keep draining Nix.
                    # Preserve the pipe reader even if disk/Terminal output
                    # fails. Closing it mid-activation can SIGPIPE a root child;
                    # waiting without draining can deadlock on a full pipe.
                    if output_error is None:
                        try:
                            text = readable_nix_event(data) if monitor else data.decode(errors='replace')
                            self.log.file.write(text)
                            if not monitor:
                                sys.stdout.write(text)
                                sys.stdout.flush()
                        except (OSError, ValueError) as error:
                            output_error = error
            if formatter:
                with contextlib.suppress(OSError, ValueError):
                    formatter.stdin.close()
            code = child.wait()
            pretty_code = formatter.wait() if formatter else 0
        except BaseException:
            # Includes a missing/broken nom executable after Nix was spawned.
            # Drain whichever output stream still exists before waiting.
            drain = child.stdout
            if drain is not None and not drain.closed:
                try:
                    while drain.read1(65536):
                        pass
                finally:
                    drain.close()
            if formatter:
                with contextlib.suppress(OSError, ValueError):
                    formatter.stdin.close()
            if child.poll() is None:
                child.wait()
            if formatter and formatter.poll() is None:
                formatter.wait()
            raise
        if output_error is not None:
            raise Refused('command output/logging failed; child was drained and reaped, not killed or retried') from output_error
        self.log.emit(f'exit: {code}' + (f'; nom: {pretty_code}' if formatter else ''))
        if code or pretty_code or formatter_input_failed:
            raise Refused(f'{Path(str(command[0])).name} exited {code}; nom exited {pretty_code}; no automatic retry')


def readable_nix_event(data):
    text = data.decode(errors='replace')
    if text.startswith('@nix '):
        try:
            event = json.loads(text[5:])
            # Progress counters are numeric; textual messages/build log fields
            # are useful durable evidence, unlike nom's repeatedly drawn frame.
            values = [event.get('msg'), event.get('text')]
            # fields is a list or it is malformed: iterating a string
            # would fabricate one log line per character, a dict its keys.
            fields = event.get('fields', [])
            if isinstance(fields, list):
                values += [value for value in fields if isinstance(value, str)]
            text = '\n'.join(value for value in values if isinstance(value, str) and value)
            if text:
                text += '\n'
        except (ValueError, TypeError, AttributeError):
            pass  # Preserve an unrecognized line rather than silently lose it.
    # Strip CSI and OSC (hyperlinks, title sets) sequences plus any
    # remaining control characters except newline/tab, so build output
    # cannot spoof or overwrite lines in the durable log.
    text = re.sub(r'\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)', '', text)
    text = re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]', '', text)
    return re.sub(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]', '', text)


def refresh_token(runner, home):
    if not shutil.which('gh'):
        runner.log.warning('token-refresh: gh unavailable; existing Nix token unchanged')
        return
    response = runner.capture(['gh', 'auth', 'token'], check=False)
    token = response.stdout.strip() if response.returncode == 0 else ''
    if not token:
        runner.log.warning('token-refresh: gh token unavailable; existing Nix token unchanged')
        return
    directory = private_directory(home / '.local/share/nix')
    fd, pending = tempfile.mkstemp(prefix='.access-tokens.', dir=directory)
    try:
        with os.fdopen(fd, 'w') as stream:
            stream.write('access-tokens = github.com=' + token + '\n')
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(pending, directory / 'access-tokens.conf')
    finally:
        if os.path.exists(pending):
            os.unlink(pending)
    runner.log.emit('Nix GitHub token refreshed (value not logged)')


def pending_license(runner):
    selected = runner.capture(['/usr/bin/xcode-select', '-p'], check=False)
    # CLT's xcodebuild shim reports failure because it is not full Xcode, not
    # because a license is pending. Never turn that into a build-only sudo gate.
    return (selected.returncode == 0 and '.app/Contents/Developer' in selected.stdout.strip()
            and runner.capture(['/usr/bin/xcodebuild', '-license', 'check'], check=False).returncode != 0)


def check_build(result):
    if not result.is_symlink():
        raise Refused('nix did not create this run’s fresh out-link; a stale ./result is never accepted')
    return system_path(result)


def publish_result(repo, target, run_id):
    link = repo / 'result'
    if link.exists() and not link.is_symlink():
        raise Refused('./result is a real file/directory; refusing to overwrite it')
    pending = repo / ('.result-' + run_id)
    pending.symlink_to(target)
    try:
        os.replace(pending, link)
    finally:
        pending.unlink(missing_ok=True)


def best_effort(runner, name, function, skip=False):
    with runner.log.phase(name):
        if skip:
            runner.log.emit('skipped by explicit flag')
            return
        try:
            function()
        except (OSError, Refused, subprocess.SubprocessError) as error:
            runner.log.warning(f'{name}: {error}; no rollback attempted')


def brew_binary():
    # Native prefix first on both Apple Silicon and Intel; do not assume the
    # next laptop shares this one's CPU or Homebrew installation prefix.
    prefixes = ('/opt/homebrew', '/usr/local') if platform.machine() == 'arm64' else ('/usr/local', '/opt/homebrew')
    for prefix in prefixes:
        candidate = Path(prefix) / 'bin/brew'
        if os.access(candidate, os.X_OK) and candidate.is_file():
            return candidate
    return None


def brewfile_path(target):
    # One distinct Brewfile or none: activate naming two different
    # Brewfiles is ambiguous, and silently using the first would install
    # from (and read the macFUSE requirement from) an arbitrary file.
    matches = set(re.findall(r'/nix/store/[a-z0-9]{32}-Brewfile', (target / 'activate').read_text()))
    if len(matches) > 1:
        raise Refused('target activate names multiple distinct Brewfiles; refusing to guess which one governs')
    return matches.pop() if matches else None


def brew_upgrade(runner, target):
    brew = brew_binary()
    brewfile = brewfile_path(target)
    if brewfile is None or brew is None:
        runner.log.emit('no Brewfile or Homebrew; skipping upgrade')
        return
    runner.run(['/usr/bin/sudo', '-v'])
    env = dict(os.environ, HOMEBREW_NO_AUTO_UPDATE='1')
    command = [brew, 'bundle', 'install', '--file=' + brewfile, '--upgrade', '--verbose']
    try:
        runner.run(command, env=env)
    except Refused:
        runner.log.warning('Brew upgrade had failures; retrying only postwork once (never activation)')
        runner.run(command, env=env)


def macfuse_needed(target):
    brewfile = brewfile_path(target)
    return bool(brewfile and 'bindfs-mac' in Path(brewfile).read_text())


def ensure_macfuse(runner, target):
    if not macfuse_needed(target):
        runner.log.emit('target has no bindfs-mac requirement')
        return
    brew = brew_binary()
    if brew is None:
        raise Refused('bindfs-mac requires Homebrew/macFUSE first; bootstrap Homebrew, then rerun ./s (no activation retry)')
    if runner.capture([brew, 'list', '--cask', 'macfuse'], check=False).returncode != 0:
        runner.run([brew, 'install', '--cask', 'macfuse'], env=dict(os.environ, HOMEBREW_NO_AUTO_UPDATE='1'))


def xcode(runner):
    if not shutil.which('mas'):
        runner.log.emit('mas unavailable; skipping Xcode install/upgrade')
        return
    # Apple's Xcode App Store ID; same managed application as the old ./s.
    best_effort(runner, 'xcode-store', lambda: runner.run(['mas', 'upgrade' if Path('/Applications/Xcode.app').is_dir() else 'install', '497799835']))
    if Path('/Applications/Xcode.app/Contents/Developer').is_dir():
        for command in [
            ['/usr/bin/xcode-select', '-s', '/Applications/Xcode.app/Contents/Developer'],
            ['/usr/bin/xcodebuild', '-license', 'accept'],
            ['/usr/bin/xcodebuild', '-runFirstLaunch'],
        ]:
            best_effort(runner, 'xcode-setup', lambda command=command: runner.run(['/usr/bin/sudo', *command]))


def health(runner, timeout):
    deadline = time.monotonic() + timeout
    for label in ('org.nixos.openchamber', 'org.nixos.mcpx'):
        job = f'gui/{os.getuid()}/{label}'
        def remaining():
            return min(5, max(.01, deadline - time.monotonic()))
        def pid():
            result = runner.capture(['/bin/launchctl', 'print', job], check=False, timeout=remaining())
            match = re.search(r'^\s*pid = (\d+)$', result.stdout, re.MULTILINE)
            return match[1] if result.returncode == 0 and match else None
        healthy = False
        while time.monotonic() < deadline:
            try:
                first = pid()
                if first and deadline - time.monotonic() > 3:
                    time.sleep(3)
                    if time.monotonic() >= deadline:
                        break
                    if pid() == first:
                        if label.endswith('openchamber'):
                            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                            try:
                                with opener.open('http://127.0.0.1:3000/', timeout=remaining()):
                                    pass
                            except urllib.error.HTTPError as error:
                                error.close()  # Any HTTP status proves the service answered.
                        else:
                            value = runner.capture(['/bin/launchctl', 'getenv', 'MCPX_CONFIG'], timeout=remaining()).stdout.strip()
                            runner.capture(['mcpx', '--daemon-autostart=false', 'ls'], timeout=remaining(),
                                           env=dict(os.environ, MCPX_CONFIG=value), cwd=Path.home())
                        if time.monotonic() < deadline:
                            runner.log.emit(f'up: {label} (pid {first})')
                            healthy = True
                            break
            except (OSError, Refused, subprocess.SubprocessError):
                pass
            time.sleep(min(2, max(0, deadline - time.monotonic())))
        if not healthy:
            raise Refused(f'switch is current, but {label} did not settle within HEALTH_TIMEOUT; inspect launchctl print {job}')


@contextlib.contextmanager
def activation_signals(log):
    def defer(signum, frame):
        log.emit(f'signal {signum} deferred until activation exits; do not start a second switch')
    old = {sig: signal.signal(sig, defer) for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    try:
        yield
    finally:
        for sig, handler in old.items():
            signal.signal(sig, handler)


def untracked_referenced_inputs(repo, runner):
    """Untracked files a tracked file references, by path or ancestor.

    A Git-backed flake cannot see untracked files, and this switch
    deliberately does no git staging, so a newly added input (the
    #2517 shape: tracked flake.nix importing ./newpkg while
    newpkg/default.nix is untracked) otherwise fails deep inside
    nix build with a missing-input error that names neither the
    cause nor the remedy. Ancestors include the final single-
    component directory, which the retired bash staging loop
    excluded. Unrelated untracked files are not reported.
    """
    def listing(*extra):
        result = runner.capture(['git', 'ls-files', '-z', *extra], check=False)
        if result.returncode:
            return None
        return [name for name in result.stdout.split('\0') if name]
    tracked = listing()
    untracked = listing('--others', '--exclude-standard')
    if tracked is None or untracked is None or not untracked:
        return []
    corpus = []
    for name in tracked:
        path = repo / name
        try:
            if path.is_file() and path.stat().st_size <= 1_000_000:
                corpus.append(path.read_text(errors='ignore'))
        except OSError:
            continue
    text = '\n'.join(corpus)
    def referenced(candidate):
        # A reference is a path literal, not a substring (#2710): the
        # candidate must sit on component boundaries, so an untracked
        # pkgs/false-positive-probe/default.nix is not "referenced" by
        # the ordinary token pkgs. A single-component candidate (the
        # #2517 top-level directory) counts only with an explicit
        # ./ or ../ prefix; a multi-component candidate may also be
        # written bare. The character after the candidate may not
        # extend the path (word, hyphen, dot, or slash), so
        # ./pkgs/foo.nix does not reference pkgs/foo/default.nix.
        prefix = r'(?:\.\./|\./)' if '/' not in candidate else r'(?:\.\./|\./)?'
        pattern = (r'(?<![\w./-])' + prefix + re.escape(candidate) +
                   r'(?![\w./-])')
        return re.search(pattern, text) is not None
    found = []
    for name in untracked:
        parts = Path(name).parts
        candidates = ['/'.join(parts[:i]) for i in range(1, len(parts) + 1)]
        if any(referenced(candidate) for candidate in candidates):
            found.append(name)
    return found


def execute(args, runner, directory, run_id):
    with runner.log.phase('preflight'):
        if platform.system() != 'Darwin' or os.geteuid() == 0:
            raise Refused('run as the ordinary user on the target Mac, not root')
        if not (args.repo / 'flake.nix').is_file():
            raise Refused(f'no flake.nix in {args.repo}')
        hostname = args.hostname or runner.capture(['/usr/sbin/scutil', '--get', 'LocalHostName']).stdout.strip()
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9-]*', hostname):
            raise Refused('LocalHostName is invalid; set it or use --hostname')
        runner.log.emit(f'repository: {args.repo}; host: {hostname}')
        if args.activate_only is None:
            missing = untracked_referenced_inputs(args.repo, runner)
            if missing:
                raise Refused(
                    'untracked file(s) referenced by tracked files are invisible '
                    'to the Git-backed flake (#2517): ' + ', '.join(missing) +
                    '; git add them (intent-to-add is enough) and rerun')
        runner.log.emit('logs replace git marker commits; --no-commit remains accepted')
    best_effort(runner, 'token-refresh', lambda: refresh_token(runner, Path.home()), args.skip_token_refresh)
    if args.activate_only is None:
        if args.update:
            with runner.log.phase('update'):
                runner.run(['nix', '--extra-experimental-features', 'nix-command flakes', 'flake', 'update'])
        with runner.log.phase('xcode-license'):
            if not args.skip_xcode and pending_license(runner):
                if args.build_only:
                    raise Refused('Xcode license pending; run sudo xcodebuild -license accept in Terminal, then retry; --build-only never uses sudo')
                # Do not request privilege before knowing which system will be
                # activated. Accept explicitly once, then rerun the build.
                raise Refused('Xcode license pending; run sudo xcodebuild -license accept in Terminal, then retry')
        with runner.log.phase('build'):
            result = directory / ('result-' + run_id)
            monitor = bool(shutil.which('nom')) and sys.stdout.isatty()
            runner.log.emit('build output: nix-output-monitor; log: readable Nix events' if monitor else 'build output: plain Nix (batch output or nom unavailable)')
            command = ['nix', '--extra-experimental-features', 'nix-command flakes', 'build',
                       f'.#darwinConfigurations.{hostname}.system', '--keep-going', '--print-build-logs', '--out-link', result]
            if monitor:
                command += ['--log-format', 'internal-json', '-v']
            runner.run(command, monitor=monitor)
            target = check_build(result)
            publish_result(args.repo, target, run_id)
            runner.log.emit(f'built: {target}; GC root: {result}')
        if args.build_only:
            runner.log.emit('BUILD ONLY COMPLETE: no sudo, profile change, service stop or activation')
            return
    else:
        target = None
    with runner.log.phase('activation-preflight'):
        previous, generation = baseline()
        if isinstance(args.activate_only, int):
            target = system_path(PROFILE.parent / f'system-{args.activate_only}-link')
        elif target is None:
            target = check_build(args.repo / 'result')
        replacement_guard(previous, target)
        custom = Path('/etc/nix/nix.custom.conf')
        if custom.exists() and not custom.is_symlink():
            raise Refused('/etc/nix/nix.custom.conf is unmanaged; review/move it explicitly before switching')
        if not isinstance(args.activate_only, int) and macfuse_needed(target) and brew_binary() is None:
            raise Refused('bindfs-mac requires Homebrew/macFUSE first; bootstrap Homebrew, then rerun ./s')
        if shutil.disk_usage('/nix/store').free < 8_000_000_000:
            raise Refused('less than 8 GB free in /nix/store (controller safety floor); no activation attempted')
        python = Path(sys.executable).resolve(strict=True)
        if not str(python).startswith('/nix/store/'):
            raise Refused('activation requires a Nix-store Python; run: ' + store_python_command(args.repo))
        source = Path(__file__).with_name('darwin_switch_root.py')
        worker = Path(runner.capture(['nix', '--extra-experimental-features', 'nix-command', 'store', 'add-path', source]).stdout.strip())
        if not str(worker).startswith('/nix/store/') or not worker.is_file():
            raise Refused('could not seal the root worker into the Nix store')
        runner.log.emit(f'previous: gen {generation} {previous}; target: {target}')
    with runner.log.phase('operator-approval'):
        if not sys.stdin.isatty():
            raise Refused('activation needs your interactive Terminal and Touch ID; run ./s --activate-only there')
        subprocess.run(['/usr/bin/sudo', '-k'], check=True)
        subprocess.run(['/usr/bin/sudo', '-v'], check=True, timeout=60)
    if not isinstance(args.activate_only, int):
        best_effort(runner, 'rosetta', lambda: runner.run(['/usr/sbin/softwareupdate', '--install-rosetta', '--agree-to-license'])
                    if platform.machine() == 'arm64' and not Path('/Library/Apple/usr/libexec/oah/libRosettaRuntime').exists() else None, args.skip_rosetta)
        with runner.log.phase('macfuse'):
            ensure_macfuse(runner, target)
    with runner.log.phase('activate'), activation_signals(runner.log):
        command = ['/usr/bin/sudo', '-n', python, '-I', worker, '--system', target,
                   '--previous', previous, '--previous-generation', str(generation)]
        if isinstance(args.activate_only, int):
            command += ['--target-generation', str(args.activate_only)]
        runner.run(command, activation=True)
        if system_path(CURRENT) != target or system_path(PROFILE) != target:
            raise Refused('activation exited zero but target is not current; do not retry automatically')
        runner.log.emit(f'SWITCH CURRENT: {target}')
    if not isinstance(args.activate_only, int):
        best_effort(runner, 'brew-upgrade', lambda: brew_upgrade(runner, target), args.skip_brew_upgrade)
        best_effort(runner, 'xcode', lambda: xcode(runner), args.skip_xcode)
        with runner.log.phase('health'):
            if args.skip_health:
                runner.log.emit('skipped by explicit flag')
            else:
                health(runner, args.health_timeout)


def main(argv=None):
    args = arguments(argv)
    if args is None:
        return 0
    if args.dry_run:
        print(json.dumps({'repo': str(args.repo), 'host': args.hostname or '<LocalHostName>',
                          'phases': phases(args), 'skip': [key[5:].replace('_', '-') for key, value in vars(args).items() if key.startswith('skip_') and value],
                          'activation': not args.build_only, 'effects': False}, indent=2))
        return 0
    args.repo = args.repo.expanduser().resolve(strict=True)
    directory = private_directory(Path.home() / 'Library/Logs/darwin-switch')
    run_id = datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ-') + uuid.uuid4().hex[:8]
    log = Log(directory / (run_id + '.log'))
    runner = Runner(args.repo, log)
    log.emit(f'run {run_id}; private log: {log.path}')
    try:
        with locked(directory / 'switch.lock'):
            execute(args, runner, directory, run_id)
        log.emit(f'COMPLETE ({len(log.warnings)} warning(s)); log: {log.path}')
        return 0
    except (OSError, Refused, subprocess.SubprocessError, KeyboardInterrupt) as error:
        log.emit(f'STOPPED: {error or type(error).__name__}')
        log.emit(f'No automatic activation retry, rollback, service wake or cleanup. Inspect profile/current and this log: {log.path}')
        return 1
    finally:
        log.file.close()


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, Refused) as error:
        print(f'darwin-switch: {error}', file=sys.stderr)
        sys.exit(1)
