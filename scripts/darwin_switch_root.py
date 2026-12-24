#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Immutable root worker: exact-build activation once, no rebuild/retry.

Register before activation to root the closure. Darwin activation is NOT atomic:
failure can leave profile/current different. Never hide that with a blind retry.
"""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys

PROFILE = Path('/nix/var/nix/profiles/system')
CURRENT = Path('/run/current-system')
CUSTOM = Path('/etc/nix/nix.custom.conf')


def checked(command, env):
    print('root worker:', ' '.join(map(str, command)), flush=True)
    child = subprocess.Popen(list(map(str, command)), env=env, cwd='/', start_new_session=True)
    code = child.wait()  # No kill timeout or automatic retry of partial activation.
    print(f'root worker: child {child.pid} exited {code}', flush=True)
    if code:
        raise RuntimeError(f'activation command failed ({code}); manual recovery required')


def validated_system(value):
    path = Path(value).resolve(strict=True)
    if not re.fullmatch(r'/nix/store/[a-z0-9]{32}-darwin-system-[^/]+', str(path)) or not os.access(path / 'sw/bin/darwin-rebuild', os.X_OK):
        raise RuntimeError('invalid immutable Darwin system')
    return path


def service_identity(system):
    # Kept self-contained because this worker is sealed as one store file and
    # Python -I must not import code from a mutable checkout or user site.
    path = (system / 'etc/darwin-switch-identities.json').resolve(strict=True)
    if not str(path).startswith('/nix/store/') or path.stat().st_size > 65536:
        raise RuntimeError('missing/invalid immutable service identity; reviewed deployment required')
    def unique(pairs):
        if len(pairs) != len(dict(pairs)):
            raise ValueError('duplicate identity keys')
        return dict(pairs)
    value = json.loads(path.read_text(), object_pairs_hook=unique)
    return validate_identity(value)


def validate_identity(value):
    packages = {'servicePackage', 'startScript', 'opencodePackage', 'desktopPackage'}
    hashes = {'deployHash', 'launchdHash', 'desktopLaunchdHash', 'effectiveSecretHash', 'sopsLaunchdHash'}
    if not isinstance(value, dict) or set(value) != packages | hashes | {'schema', 'statePath'} or type(value['schema']) is not int or value['schema'] != 1:
        raise RuntimeError('unknown service identity schema')
    if any(not isinstance(value[key], str) or not re.fullmatch(r'/nix/store/[a-z0-9]{32}-[^/]+', value[key]) for key in packages):
        raise RuntimeError('invalid immutable service identity')
    if any(not isinstance(value[key], str) or not re.fullmatch(r'[a-f0-9]{64}', value[key]) for key in hashes):
        raise RuntimeError('invalid service identity digest')
    state = value['statePath']
    if not isinstance(state, str) or not state.startswith('/') or '..' in Path(state).parts or not state.endswith('/.local/state/openchamber'):
        raise RuntimeError('invalid service state identity')
    return value


def immutable_target(path):
    resolved = path.resolve(strict=True)
    if not str(resolved).startswith('/nix/store/'):
        raise RuntimeError('service artifact is not immutable')
    return resolved


def read_immutable(path):
    resolved = immutable_target(path)
    if not resolved.is_file() or resolved.stat().st_size > 4 * 1024 * 1024:
        raise RuntimeError('missing/oversized/non-immutable service artifact')
    return resolved.read_bytes()


def only_match(pattern, text, label):
    matches = re.findall(pattern, text, re.MULTILINE)
    if len(matches) != 1:
        raise RuntimeError(f'ambiguous/missing {label}; reviewed deployment required')
    return matches[0]


def legacy_identity(system):
    """Strict adapter for this repo's pre-manifest immutable activation layout.

    No live HOME, launchd, service config, credentials or database are opened.
    Unknown layouts refuse instead of interpreting shell code or guessing paths.
    Unrelated Home Manager changes can change its generation path, so compare
    the actual Chamber section/artifacts, not the whole HM generation identity.
    """
    store = r'/nix/store/[a-z0-9]{32}-[^/\s\'\"]+'
    activate = read_immutable(system / 'activate').decode()
    wrapper = only_match(r'(/nix/store/[a-z0-9]{32}-activation-[^/\s\'\"]+)\s*$', activate, 'Home Manager wrapper')
    wrapped = read_immutable(Path(wrapper)).decode()
    hm = only_match(r'^exec (' + store + r')/activate --driver-version 1 >&2\s*$', wrapped, 'Home Manager generation')
    body = read_immutable(Path(hm) / 'activate').decode()
    marker = '_iNote "Activating %s" "openchamberDeploy"\n'
    if body.count(marker) != 1:
        raise RuntimeError('missing/ambiguous immutable Chamber deployment section')
    section = body.split(marker, 1)[1].split('\n_iNote "Activating %s"', 1)[0]
    start = only_match(r"^script='(" + store + r")'$", section, 'Chamber start script')
    core = only_match(r"^target='(" + store + r")/bin/opencode'$", section, 'Core deploy target')
    state = only_match(r"^state='([^'\n]+/\.local/state/openchamber)'$", section, 'Chamber state directory')
    start_body = read_immutable(Path(start)).decode()
    service = only_match(r'^exec (' + store + r')/bin/openchamber serve --foreground \\\s*$', start_body, 'actual Chamber service package')
    # These are generated immutable plists, NOT their mutable installed copies.
    artifacts = {
        'chamberPlist': system / 'user/Library/LaunchAgents/org.nixos.openchamber.plist',
        'desktopPlist': system / 'user/Library/LaunchAgents/org.nixos.openchamber-desktop.plist',
        'sopsPlist': Path(hm) / 'LaunchAgents/org.nix-community.home.sops-nix.plist',
    }
    result = {name: hashlib.sha256(read_immutable(path)).hexdigest() for name, path in artifacts.items()}
    desktop = immutable_target(system / 'Applications/OpenChamber.app')
    result.update(start=start, core=core, service=service, state=state, desktop=str(desktop),
                  deploy=hashlib.sha256(section.encode()).hexdigest(),
                  wrapper=hashlib.sha256(wrapped.replace(hm, '<generation>').encode()).hexdigest())
    return result


def services_match(previous, target):
    manifests = [system / 'etc/darwin-switch-identities.json' for system in (previous, target)]
    values = []
    for system, path in zip((previous, target), manifests):
        if path.is_symlink() and not path.exists():
            raise RuntimeError('dangling service identity manifest')
        if path.exists():
            values.append(service_identity(system))
    if len(values) == 2:
        return values[0] == values[1]
    # The current pre-manifest generation must remain usable for everyday
    # unrelated switches. Missing manifests are NOT permission to skip proof.
    return legacy_identity(previous) == legacy_identity(target)


def activate(args):
    target, previous = validated_system(args.system), validated_system(args.previous)
    if CURRENT.resolve(strict=True) != previous or PROFILE.resolve(strict=True) != previous or PROFILE.readlink().name != f'system-{args.previous_generation}-link':
        raise RuntimeError('active generation changed since approval; nothing registered')
    for name in ('opencode', 'openchamber'):
        old, new = previous / 'sw/bin' / name, target / 'sw/bin' / name
        for path in (old, new):
            if path.is_symlink() and not path.exists():
                raise RuntimeError('package identity is unknown')
        if (old.resolve(strict=True) if old.exists() else None) != (new.resolve(strict=True) if new.exists() else None):
            raise RuntimeError('OpenCode/OpenChamber replacement needs the reviewed deploy controller')
    if not services_match(previous, target):
        raise RuntimeError('OpenChamber service/start/deploy identity changed; reviewed deployment required')
    disk = os.statvfs('/nix/store')
    if disk.f_bavail * disk.f_frsize < 8_000_000_000:
        raise RuntimeError('less than 8 GB free; nothing registered')
    env = {'HOME': '/var/root', 'USER': 'root', 'LOGNAME': 'root',
           'PATH': str(target / 'sw/bin') + ':/usr/bin:/bin:/usr/sbin:/sbin:/nix/var/nix/profiles/default/bin'}
    # Never delete /etc/nix files merely because they appear comment-only.
    custom = CUSTOM
    if custom.exists() and not custom.is_symlink():
        raise RuntimeError('/etc/nix/nix.custom.conf is unmanaged; review/move it explicitly before switching')
    target_generation = getattr(args, 'target_generation', None)
    if target_generation is not None:
        if target_generation < 1 or (PROFILE.parent / f'system-{target_generation}-link').resolve(strict=True) != target:
            raise RuntimeError('selected retained generation changed; nothing registered')
        checked(['/nix/var/nix/profiles/default/bin/nix-env', '-p', PROFILE, '--switch-generation', target_generation], env)
    else:
        checked(['/nix/var/nix/profiles/default/bin/nix-env', '-p', PROFILE, '--set', target], env)
    checked([target / 'sw/bin/darwin-rebuild', 'activate'], env)
    if CURRENT.resolve(strict=True) != target or PROFILE.resolve(strict=True) != target:
        raise RuntimeError('activation returned zero but target is not current; manual recovery required')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--system', required=True)
    parser.add_argument('--previous', required=True)
    parser.add_argument('--previous-generation', required=True, type=int)
    parser.add_argument('--target-generation', type=int)
    args = parser.parse_args()
    if os.geteuid() != 0 or args.previous_generation < 1:
        raise RuntimeError('root and a positive previous generation required')
    if not str(Path(__file__).resolve(strict=True)).startswith('/nix/store/') or not str(Path(sys.executable).resolve(strict=True)).startswith('/nix/store/'):
        raise RuntimeError('worker and Python must both be immutable Nix store paths')
    os.chdir('/')
    # Share the successful reviewed controller's root lock, not a second lock
    # that could allow this worker and a deployment campaign to run together.
    directory = Path('/Library/Logs/opencode-deploy')
    directory.mkdir(mode=0o755, exist_ok=True)
    directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    metadata = os.fstat(directory_fd)
    if metadata.st_uid != 0 or metadata.st_gid != 0 or metadata.st_mode & 0o022:
        os.close(directory_fd)
        raise RuntimeError('unsafe root activation lock directory')
    fd = os.open('activation.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600, dir_fd=directory_fd)
    try:
        metadata = os.fstat(fd)
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != 0 or metadata.st_nlink != 1 or metadata.st_mode & 0o077:
            raise RuntimeError('unsafe root activation lock')
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        # Never unlink the lock: that races holders of its previous inode.
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, lambda signum, frame: print(f'root worker: signal {signum} deferred; waiting for activation', flush=True))
        activate(args)
    finally:
        os.close(fd)
        os.close(directory_fd)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print(f'root worker STOPPED: {error}; no automatic retry/rollback; inspect system profile and /run/current-system', file=sys.stderr, flush=True)
        sys.exit(1)
