#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Offline oracles: privilege/effect ordering and observable filesystem/process
contracts, not Nix or sudo implementations. All data lives in the test sandbox.
"""
import argparse
import contextlib
import errno
import importlib.util
import io
import json
import os
from pathlib import Path
import pty
import select
import subprocess
import shutil
import shlex
import sys
import tempfile
import time
import unittest
from unittest.mock import patch, Mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('darwin_switch', HERE / 'darwin_switch.py')
switch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(switch)
root_spec = importlib.util.spec_from_file_location('darwin_switch_root', HERE / 'darwin_switch_root.py')
root = importlib.util.module_from_spec(root_spec)
root_spec.loader.exec_module(root)


class Sandbox(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name)
        self.log = switch.Log(self.path / 'run.log')
        self.addCleanup(self.log.file.close)


class ParserTests(Sandbox):
    def test_abbreviated_flags_rejected_before_any_effect(self):
        for argv in [
            ['--act', '--no-comm'], ['--buil'], ['--skip-token'],
            ['--skip-brew'], ['--skip-xc'], ['--dry-r'], ['--host', 'MGM9JJ4V3R'],
            ['--help', '--act'],
        ]:
            with self.subTest(argv=argv), contextlib.redirect_stderr(io.StringIO()) as error_text, patch.object(switch, 'private_directory', side_effect=AssertionError('write')), patch.object(switch.subprocess, 'run', side_effect=AssertionError('subprocess')):
                with self.assertRaises(SystemExit) as error:
                    switch.main(argv)
                self.assertEqual(error.exception.code, 2)
                self.assertIn('unrecognized arguments', error_text.getvalue())

    def test_store_python_recovery_command_anchors_source_not_callers_cwd(self):
        repo = Path('/Users/fixture/review with spaces')
        self.assertEqual(shlex.split(switch.store_python_command(repo)),
                         ['nix', 'run', str(repo) + '#darwin-switch', '--', '--repo', str(repo), '--activate-only'])

    def test_conflicts_and_repeated_activation_before_effects(self):
        # Oracle: legacy privilege contract (#1149), not argparse internals.
        for argv in [
            ['--build-only', '--activate-only'], ['--activate-only', '--build-only'],
            ['--activate-only', '5', '--activate-only', '7'],
            ['--activate-only', '--activate-only'], ['--update', '--activate-only'],
            ['--help', 'unexpected'], ['--help', '--bogus'],
        ]:
            with self.subTest(argv=argv), contextlib.redirect_stderr(io.StringIO()), patch.object(switch.subprocess, 'run') as command:
                with self.assertRaises(SystemExit) as error:
                    switch.main(argv)
                self.assertEqual(error.exception.code, 2)
                command.assert_not_called()

    def test_generation_and_timeout_whole_value(self):
        for value in ['0', '-1', 'abc', '1.5', '2147483648', '9' * 5000]:
            with self.subTest(value=value), contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit):
                    switch.arguments(['--activate-only', value])
                with patch.dict(os.environ, HEALTH_TIMEOUT=value), self.assertRaises(SystemExit):
                    switch.arguments([])
        self.assertEqual(switch.arguments(['--activate-only', '007']).activate_only, 7)

    def test_all_postwork_on_by_default_and_explicit_skip(self):
        args = switch.arguments([])
        self.assertFalse(any(value for key, value in vars(args).items() if key.startswith('skip_')))
        for phase in ['token-refresh', 'brew-upgrade', 'xcode', 'rosetta', 'health']:
            self.assertIn(phase, switch.phases(args))
            self.assertTrue(getattr(switch.arguments(['--skip-' + phase]), 'skip_' + phase.replace('-', '_')))

    def test_dry_run_no_subprocess_files_or_host_lookup(self):
        with patch.object(switch.subprocess, 'run', side_effect=AssertionError('subprocess')), patch.object(switch, 'private_directory', side_effect=AssertionError('write')), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(switch.main(['--dry-run', '--build-only', '--hostname', 'YW20NCW40V']), 0)
        result = json.loads(out.getvalue())
        self.assertEqual(result['host'], 'YW20NCW40V')
        self.assertFalse(result['activation'])
        self.assertFalse(result['effects'])


class GuardTests(Sandbox):
    def test_service_identity_missing_or_changed_cannot_hide_behind_same_cli(self):
        before, after = Path('/nix/store/previous'), Path('/nix/store/target')
        with patch.object(switch, 'replacement', side_effect=lambda *args: []):
            with patch.object(switch, 'services_match', side_effect=RuntimeError('unknown immutable layout')), self.assertRaisesRegex(switch.Refused, 'unproven service identity'):
                switch.replacement_guard(before, after)
            with patch.object(switch, 'services_match', return_value=False), self.assertRaisesRegex(switch.Refused, 'service/start/deploy'):
                switch.replacement_guard(before, after)
            with patch.object(switch, 'services_match', return_value=True):
                switch.replacement_guard(before, after)

    def test_identity_schema_is_explicit_and_complete(self):
        valid = {'schema': 1, 'statePath': '/Users/fixture/.local/state/openchamber'}
        for key in ('servicePackage', 'startScript', 'opencodePackage', 'desktopPackage'):
            valid[key] = '/nix/store/' + 'a' * 32 + '-fixture'
        for key in ('deployHash', 'launchdHash', 'desktopLaunchdHash', 'effectiveSecretHash', 'sopsLaunchdHash'):
            valid[key] = 'a' * 64
        self.assertEqual(root.validate_identity(valid), valid)
        for key in valid:
            incomplete = dict(valid)
            del incomplete[key]
            with self.subTest(key=key), self.assertRaises(RuntimeError):
                root.validate_identity(incomplete)
        for override in [{'schema': True}, {'startScript': '/mutable/script'}, {'deployHash': ''}, {'statePath': '/Users/../.local/state/openchamber'}]:
            with self.assertRaises(RuntimeError):
                root.validate_identity(dict(valid, **override))

    def test_manifest_mode_detects_effective_secret_source_or_sops_job_change(self):
        # Fixed repo source can stay unchanged while host configuration chooses
        # a different effective secret source/job. Those identities must differ.
        before = {'effectiveSecretHash': 'a' * 64, 'sopsLaunchdHash': 'b' * 64}
        for key in before:
            after = dict(before, **{key: 'c' * 64})
            with self.subTest(key=key), patch.object(Path, 'exists', return_value=True), patch.object(Path, 'is_symlink', return_value=False), patch.object(root, 'service_identity', side_effect=[before, after]):
                self.assertFalse(root.services_match(self.path / 'old', self.path / 'new'))

    def test_lock_excludes_peer_but_releases_on_exception(self):
        lock = self.path / 'lock'
        with self.assertRaisesRegex(RuntimeError, 'fixture'):
            with switch.locked(lock):
                with self.assertRaises(switch.Refused):
                    with switch.locked(lock):
                        self.fail('second writer acquired lock')
                raise RuntimeError('fixture')
        with switch.locked(lock):
            pass
        self.assertTrue(lock.is_file())

    def test_symlink_lock_and_world_readable_directory_refused(self):
        (self.path / 'link').symlink_to(self.path / 'run.log')
        with self.assertRaises(OSError):
            with switch.locked(self.path / 'link'):
                self.fail('followed symlink')
        directory = self.path / 'unsafe'
        directory.mkdir(mode=0o755)
        with self.assertRaises(switch.Refused):
            switch.private_directory(directory)

    def test_stale_result_never_used_for_new_build(self):
        (self.path / 'result').symlink_to('/nix/store/old-system')
        with self.assertRaisesRegex(switch.Refused, 'fresh out-link'):
            switch.check_build(self.path / 'fresh-result')
        with patch.object(switch, 'system_path', return_value=Path('/nix/store/new-system')) as validate:
            (self.path / 'fresh-result').symlink_to('/nix/store/new-system')
            self.assertEqual(switch.check_build(self.path / 'fresh-result'), Path('/nix/store/new-system'))
            validate.assert_called_once()

    def test_publish_never_overwrites_real_result(self):
        result = self.path / 'result'
        result.write_text('user data')
        with self.assertRaises(switch.Refused):
            switch.publish_result(self.path, Path('/nix/store/new'), 'fixture')
        self.assertEqual(result.read_text(), 'user data')

    def test_package_identity_add_remove_change_and_unknown(self):
        before, after = self.path / 'before', self.path / 'after'
        for directory in (before, after):
            (directory / 'sw/bin').mkdir(parents=True)
        image = self.path / 'opencode'
        image.write_text('same bytes not sufficient')
        (before / 'sw/bin/opencode').symlink_to(image)
        self.assertEqual(switch.replacement(before, after), ['opencode'])
        (after / 'sw/bin/opencode').symlink_to(image)
        self.assertEqual(switch.replacement(before, after), [])
        other = self.path / 'other-image'
        other.write_bytes(image.read_bytes())
        (after / 'sw/bin/opencode').unlink()
        (after / 'sw/bin/opencode').symlink_to(other)
        with self.assertRaisesRegex(switch.Refused, 'NEW reviewed packet'):
            switch.replacement_guard(before, after)
        other.unlink()
        with self.assertRaisesRegex(switch.Refused, 'identity'):
            switch.replacement(before, after)

    def test_profile_current_mismatch_refused(self):
        with patch.object(switch, 'system_path', side_effect=[Path('/nix/store/old'), Path('/nix/store/new')]):
            with self.assertRaisesRegex(switch.Refused, 'profile/current disagree'):
                switch.baseline()


class RunnerTests(Sandbox):
    def test_privileged_launch_preserves_approval_terminal_and_session(self):
        # sudoers timestamp_type=tty binds approval to session ID + controlling
        # terminal. Probe those kernel facts through the REAL runner in a PTY;
        # no sudo, PAM, activation or service command is invoked by this test.
        probe = '''import json,os
try:
 fd=os.open('/dev/tty',os.O_RDONLY|os.O_NOCTTY);os.close(fd);terminal=True
except OSError:
 terminal=False
print('PROBE='+json.dumps({'sid':os.getsid(0),'stdin_tty':os.isatty(0),'terminal':terminal}))
'''
        sys.stdout.flush()
        child, master = pty.fork()
        if child == 0:
            try:
                print('APPROVAL_SESSION=' + str(os.getsid(0)), flush=True)
                log = switch.Log(self.path / 'tty.log')
                runner = switch.Runner(self.path, log)
                runner.run([sys.executable, '-I', '-c', probe])
                runner.run([sys.executable, '-I', '-c', probe], activation=True)
                log.file.close()
                sys.stdout.flush()
                os._exit(0)
            except BaseException:
                import traceback
                traceback.print_exc()
                os._exit(1)
        output = bytearray()
        deadline = time.monotonic() + 10
        try:
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([master], [], [], max(0, remaining))[0]:
                    os.kill(child, 9)  # Only this inert fixture helper, on timeout.
                    self.fail('PTY fixture timed out')
                try:
                    data = os.read(master, 65536)
                except OSError as error:
                    if error.errno == errno.EIO:
                        break
                    raise
                if not data:
                    break
                output.extend(data)
        finally:
            os.close(master)
            _, status = os.waitpid(child, 0)
        text = output.decode(errors='replace')
        self.assertEqual(os.waitstatus_to_exitcode(status), 0, text)
        lines = text.splitlines()
        sessions = [int(line.split('=', 1)[1]) for line in lines if line.startswith('APPROVAL_SESSION=')]
        rows = [json.loads(line[6:]) for line in lines if line.startswith('PROBE=')]
        self.assertEqual(len(sessions), 1, text)
        self.assertEqual(len(rows), 2, text)
        for row in rows:
            self.assertTrue(row['stdin_tty'], rows)
            self.assertTrue(row['terminal'], rows)
            self.assertEqual(row['sid'], sessions[0], rows)

    def test_commands_share_controller_signal_group_before_privilege(self):
        runner = switch.Runner(self.path, self.log)
        for activation in (False, True):
            runner.run([sys.executable, '-I', '-c', 'import os; print("own-group=" + str(os.getpgrp() == os.getpid()))'], activation=activation)
        contents = (self.path / 'run.log').read_text()
        self.assertEqual(contents.count('own-group=False\n'), 2)
        self.assertNotIn('own-group=True\n', contents)

    def test_nom_input_events_become_readable_logs_not_screen_redraws(self):
        event = b'@nix {"action":"msg","level":0,"msg":"\\u001b[31mbuild failed\\u001b[0m"}\n'
        self.assertEqual(switch.readable_nix_event(event), 'build failed\n')
        self.assertEqual(switch.readable_nix_event(b'@nix {"action":"result","fields":[1,2,3]}\n'), '')
        self.assertEqual(switch.readable_nix_event(b'plain diagnostic\n'), 'plain diagnostic\n')
        # Malformed fields fabricates nothing: a string is not one log
        # line per character, a dict is not its keys (#2805).
        self.assertEqual(switch.readable_nix_event(b'@nix {"action":"result","fields":"abc"}\n'), '')
        self.assertEqual(switch.readable_nix_event(b'@nix {"action":"result","fields":{"a":1}}\n'), '')
        # OSC hyperlinks and CR spoofing do not reach the durable log.
        osc = b'@nix {"action":"msg","msg":"\\u001b]8;;https://example.invalid\\u0007click\\u001b]8;;\\u0007\\rforged"}\n'
        self.assertEqual(switch.readable_nix_event(osc), 'clickforged\n')

    def test_monitor_pipeline_logs_input_diagnostics_not_formatter_frames(self):
        runner = switch.Runner(self.path, self.log)
        nom = self.path / 'nom'
        nom.write_text(f'#!{sys.executable}\nimport sys\nsys.stdin.buffer.read()\nprint("formatter-screen-frame")\n')
        nom.chmod(0o700)
        event = '@nix ' + json.dumps({'action': 'msg', 'msg': '\x1b[31museful build diagnostic\x1b[0m'})
        with patch.dict(os.environ, PATH=str(self.path)):
            runner.run([sys.executable, '-I', '-c', 'import sys; print(sys.argv[1])', event], monitor=True)
        contents = (self.path / 'run.log').read_text()
        self.assertIn('useful build diagnostic\n', contents)
        self.assertNotIn('\x1b', contents)
        self.assertNotIn('formatter-screen-frame', contents)

    def test_multiple_distinct_brewfiles_refuse_instead_of_first_match(self):
        target = self.path / 'target'
        target.mkdir()
        one = '/nix/store/' + 'a' * 32 + '-Brewfile'
        two = '/nix/store/' + 'b' * 32 + '-Brewfile'
        (target / 'activate').write_text(f'brew bundle --file={one}\nbrew bundle --file={two}\n')
        with self.assertRaisesRegex(switch.Refused, 'multiple distinct Brewfiles'):
            switch.brewfile_path(target)
        with self.assertRaisesRegex(switch.Refused, 'multiple distinct Brewfiles'):
            switch.macfuse_needed(target)
        # The same Brewfile named twice is one Brewfile, not ambiguity.
        (target / 'activate').write_text(f'{one}\n{one}\n')
        self.assertEqual(switch.brewfile_path(target), one)
        (target / 'activate').write_text('no bundle here\n')
        self.assertIsNone(switch.brewfile_path(target))

    def test_native_brew_prefix_on_both_mac_architectures(self):
        with patch.object(switch.os, 'access', return_value=True), patch.object(Path, 'is_file', return_value=True):
            for arch, expected in [('arm64', '/opt/homebrew/bin/brew'), ('x86_64', '/usr/local/bin/brew')]:
                with patch.object(switch.platform, 'machine', return_value=arch):
                    self.assertEqual(str(switch.brew_binary()), expected)

    def test_output_failure_drains_noisy_child_before_wait(self):
        runner = switch.Runner(self.path, self.log)
        # A child writes much more than a pipe buffer then leaves an oracle
        # marker. A closed pipe or wait-without-drain cannot reach the marker.
        marker = self.path / 'child-finished'
        original = self.log.file
        broken = Mock()
        broken.write.side_effect = OSError('fixture full disk')
        self.log.emit = Mock()  # Allow process startup; fail the raw output sink.
        self.log.file = broken
        self.addCleanup(setattr, self.log, 'file', original)
        with self.assertRaisesRegex(switch.Refused, 'drained and reaped'):
            runner.run([sys.executable, '-I', '-c',
                        'import sys; from pathlib import Path; sys.stdout.buffer.write(b"x" * 1048576); sys.stdout.flush(); Path(sys.argv[1]).write_text("finished")', str(marker)])
        self.assertEqual(marker.read_text(), 'finished')

    def test_clt_shim_is_not_a_pending_xcode_license(self):
        runner = switch.Runner(self.path, self.log)
        runner.capture = Mock(return_value=subprocess.CompletedProcess([], 0, '/Library/Developer/CommandLineTools\n', ''))
        self.assertFalse(switch.pending_license(runner))
        self.assertEqual(runner.capture.call_count, 1)
        runner.capture = Mock(side_effect=[subprocess.CompletedProcess([], 0, '/Applications/Xcode.app/Contents/Developer\n', ''), subprocess.CompletedProcess([], 1, '', 'license pending')])
        self.assertTrue(switch.pending_license(runner))

    def test_actual_child_exit_not_formatter_exit(self):
        runner = switch.Runner(self.path, self.log)
        # Real process oracle: child exit 17 must remain failure even when
        # formatter reports success. The formatter only copies bytes.
        bin_dir = self.path / 'bin'
        bin_dir.mkdir()
        nom = bin_dir / 'nom'
        nom.write_text(f'#!{sys.executable}\nimport sys\nsys.stdout.buffer.write(sys.stdin.buffer.read())\n')
        nom.chmod(0o700)
        with patch.dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ.get('PATH', '')):
            with self.assertRaisesRegex(switch.Refused, 'exited 17; nom exited 0'):
                runner.run([sys.executable, '-I', '-c', 'print("fixture-output"); raise SystemExit(17)'], monitor=True)
        self.assertIn('fixture-output', (self.path / 'run.log').read_text())
        self.assertEqual((self.path / 'run.log').stat().st_mode & 0o777, 0o600)

    def test_formatter_failure_rejected_even_with_successful_build(self):
        runner = switch.Runner(self.path, self.log)
        nom = self.path / 'nom'
        nom.write_text(f'#!{sys.executable}\nimport sys\nsys.stdin.read()\nraise SystemExit(19)\n')
        nom.chmod(0o700)
        with patch.dict(os.environ, PATH=str(self.path)), self.assertRaisesRegex(switch.Refused, 'nom exited 19'):
            runner.run([sys.executable, '-I', '-c', 'print("ok")'], monitor=True)

    def test_token_atomic_secret_free_and_failure_preserves_old(self):
        runner = switch.Runner(self.path, self.log)
        runner.capture = Mock(return_value=subprocess.CompletedProcess([], 0, 'test-secret-token\n', ''))
        with patch.object(switch.shutil, 'which', return_value='gh'):
            switch.refresh_token(runner, self.path)
        token = self.path / '.local/share/nix/access-tokens.conf'
        self.assertEqual(token.read_text(), 'access-tokens = github.com=test-secret-token\n')
        self.assertEqual(token.stat().st_mode & 0o777, 0o600)
        self.assertNotIn('test-secret-token', (self.path / 'run.log').read_text())
        runner.capture.return_value = subprocess.CompletedProcess([], 1, '', 'no credentials')
        with patch.object(switch.shutil, 'which', return_value='gh'):
            switch.refresh_token(runner, self.path)
        self.assertEqual(token.read_text(), 'access-tokens = github.com=test-secret-token\n')
        self.assertEqual(list(token.parent.glob('.access-tokens.*')), [])

    def test_postwork_warning_and_skip_do_not_undo_switch(self):
        runner = switch.Runner(self.path, self.log)
        work = Mock(side_effect=switch.Refused('fixture-failure'))
        switch.best_effort(runner, 'brew-upgrade', work)
        self.assertEqual(len(self.log.warnings), 1)
        switch.best_effort(runner, 'brew-upgrade', work, skip=True)
        self.assertEqual(work.call_count, 1)


class ExecutionTests(Sandbox):
    def setUp(self):
        super().setUp()
        (self.path / 'flake.nix').write_text('{}')
        self.runner = switch.Runner(self.path, self.log)
        self.runner.capture = Mock(return_value=subprocess.CompletedProcess([], 0, 'MGM9JJ4V3R', ''))
        self.commands = []
        self.runner.run = lambda cmd, **kw: self.commands.append(list(map(str, cmd)))

    def args(self, *argv):
        return switch.arguments(['--repo', str(self.path), '--skip-token-refresh', '--skip-xcode', *argv])

    def test_build_only_cannot_reach_privilege_even_when_successful(self):
        with patch.object(switch.platform, 'system', return_value='Darwin'), patch.object(switch.os, 'geteuid', return_value=502), patch.object(switch, 'check_build', return_value=Path('/nix/store/fresh')), patch.object(switch, 'publish_result'), patch.object(switch, 'baseline', side_effect=AssertionError('activation reached')):
            switch.execute(self.args('--build-only'), self.runner, self.path, 'fixture')
        self.assertEqual(len(self.commands), 1)
        self.assertIn('.#darwinConfigurations.MGM9JJ4V3R.system', self.commands[0])
        self.assertIn(str(self.path / 'result-fixture'), self.commands[0])
        self.assertFalse(any('sudo' in item or 'git' == item for cmd in self.commands for item in cmd))

    def test_failed_build_cannot_publish_or_activate(self):
        self.runner.run = Mock(side_effect=switch.Refused('build failed'))
        with patch.object(switch.platform, 'system', return_value='Darwin'), patch.object(switch.os, 'geteuid', return_value=502), patch.object(switch, 'publish_result') as publish, patch.object(switch, 'baseline') as activation:
            with self.assertRaisesRegex(switch.Refused, 'build failed'):
                switch.execute(self.args(), self.runner, self.path, 'fixture')
        publish.assert_not_called()
        activation.assert_not_called()

    def test_replacement_refusal_precedes_sudo_and_worker_sealing(self):
        with patch.object(switch.platform, 'system', return_value='Darwin'), patch.object(switch.os, 'geteuid', return_value=502), patch.object(switch, 'baseline', return_value=(Path('/nix/store/old'), 326)), patch.object(switch, 'check_build', return_value=Path('/nix/store/new')), patch.object(switch, 'replacement', return_value=['opencode']), patch.object(switch.subprocess, 'run') as sudo:
            with self.assertRaisesRegex(switch.Refused, 'NEW reviewed packet'):
                switch.execute(self.args('--activate-only'), self.runner, self.path, 'fixture')
        sudo.assert_not_called()
        self.assertEqual(self.commands, [])
        # Only the host lookup happened, no worker seal or live database probe.
        self.assertEqual(self.runner.capture.call_count, 1)


class UntrackedInputTests(Sandbox):
    def runner_with(self, tracked, untracked):
        runner = switch.Runner(self.path, self.log)
        def capture(command, **kw):
            names = untracked if '--others' in command else tracked
            return subprocess.CompletedProcess(command, 0, '\0'.join(names), '')
        runner.capture = capture
        return runner

    def test_top_level_directory_reference_is_reported(self):
        # #2517: ./newpkg reference, untracked newpkg/default.nix.
        (self.path / 'flake.nix').write_text('{ imports = [ ./newpkg ]; }')
        runner = self.runner_with(['flake.nix'], ['newpkg/default.nix'])
        self.assertEqual(
            switch.untracked_referenced_inputs(self.path, runner),
            ['newpkg/default.nix'])

    def test_nested_and_direct_references_still_reported(self):
        (self.path / 'flake.nix').write_text(
            '{ imports = [ ./vendor/newpkg ./extra.nix ]; }')
        runner = self.runner_with(
            ['flake.nix'], ['vendor/newpkg/default.nix', 'extra.nix'])
        self.assertEqual(
            switch.untracked_referenced_inputs(self.path, runner),
            ['vendor/newpkg/default.nix', 'extra.nix'])

    def test_common_component_token_is_not_a_reference(self):
        # #2710: the ordinary token pkgs (and a longer path sharing a
        # prefix) must not make an unrelated untracked file under
        # pkgs/ look referenced.
        (self.path / 'README.md').write_text(
            'packages live under pkgs; see pkgs/known.nix and ./pkgs/known-foo')
        runner = self.runner_with(
            ['README.md'], ['pkgs/false-positive-probe/default.nix',
                            'pkgs/known/default.nix'])
        self.assertEqual(
            switch.untracked_referenced_inputs(self.path, runner), [])

    def test_bare_multi_component_reference_still_reported(self):
        (self.path / 'flake.nix').write_text(
            '{ imports = [ "vendor/newpkg" ]; }')
        runner = self.runner_with(
            ['flake.nix'], ['vendor/newpkg/default.nix'])
        self.assertEqual(
            switch.untracked_referenced_inputs(self.path, runner),
            ['vendor/newpkg/default.nix'])

    def test_unrelated_untracked_files_not_reported(self):
        (self.path / 'flake.nix').write_text('{ imports = [ ./known ]; }')
        runner = self.runner_with(['flake.nix'], ['scratch/notes.txt'])
        self.assertEqual(
            switch.untracked_referenced_inputs(self.path, runner), [])


class WrapperTests(Sandbox):
    def test_wrappers_help_and_dry_run_from_other_directory(self):
        repo = HERE.parent
        for name in ('simple-rebuild.sh', 'rebuild.sh', 's', 'r'):
            with self.subTest(name=name):
                run = subprocess.run([shutil.which('sh'), str(repo / name), '--dry-run', '--build-only'], cwd=self.path, capture_output=True, text=True)
                self.assertEqual(run.returncode, 0, run.stderr)
                plan = json.loads(run.stdout)
                self.assertEqual(plan['repo'], str(repo))
                self.assertEqual('update' in plan['phases'], name in ('r', 'rebuild.sh'))
                self.assertFalse(plan['effects'])

    def test_wrappers_help_and_unknown_arguments(self):
        for name in ('s', 'r'):
            for argv, expected in [(['--help'], 0), (['--help', 'unexpected'], 2), (['--bogus'], 2)]:
                with self.subTest(name=name, argv=argv):
                    result = subprocess.run([shutil.which('sh'), str(HERE.parent / name), *argv], cwd=self.path, capture_output=True, text=True)
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertIn('usage:', result.stdout if expected == 0 else result.stderr)


class LegacyIdentityTests(unittest.TestCase):
    def setUp(self):
        # Literal generated-layout corpus, independent of the parser. Distinct
        # HM generations/wrappers prove unrelated HM changes do not force a
        # deploy-lane bootstrap on the current pre-manifest system.
        def store(letter, name):
            return Path('/nix/store/' + letter * 32 + '-' + name)
        self.before, self.after = store('a', 'darwin-system-old'), store('b', 'darwin-system-new')
        self.start, self.service, self.core = store('g', 'openchamber-serve'), store('h', 'openchamber-service'), store('i', 'opencode')
        self.files = {}
        self.bodies = []
        section = f"state='/Users/fixture/.local/state/openchamber'\nscript='{self.start}'\ntarget='{self.core}/bin/opencode'\necho fixture\n"
        for system, letter, hmletter in [(self.before, 'c', 'e'), (self.after, 'd', 'f')]:
            wrapper, hm = store(letter, 'activation-fixture'), store(hmletter, 'home-manager-generation')
            self.files[str(system / 'activate')] = f'launchctl asuser 501 sudo -u fixture {wrapper}\n'.encode()
            self.files[str(wrapper)] = f'#!/bin/bash\nexport HOME_MANAGER_BACKUP_EXT=.backup\nexec {hm}/activate --driver-version 1 >&2\n'.encode()
            body = hm / 'activate'
            self.bodies.append(str(body))
            self.files[str(body)] = ('_iNote "Activating %s" "openchamberDeploy"\n' + section + '\n_iNote "Activating %s" "unrelated"\necho ' + hmletter + '\n').encode()
            for name in ('org.nixos.openchamber.plist', 'org.nixos.openchamber-desktop.plist'):
                self.files[str(system / 'user/Library/LaunchAgents' / name)] = name.encode()
            self.files[str(hm / 'LaunchAgents/org.nix-community.home.sops-nix.plist')] = b'unchanged encrypted-secret-source job'
        self.files[str(self.start)] = f'exec {self.service}/bin/openchamber serve --foreground \\\n  --port 3000 --host 127.0.0.1\n'.encode()
        self.desktop = store('j', 'openchamber-desktop') / 'Applications/OpenChamber.app'

    def match(self):
        with patch.object(root, 'read_immutable', side_effect=lambda path: self.files[str(path)]), patch.object(root, 'immutable_target', return_value=self.desktop):
            return root.services_match(self.before, self.after)

    def test_pre_manifest_ordinary_switch_with_unrelated_hm_change_proceeds(self):
        self.assertNotEqual(self.files[self.bodies[0]], self.files[self.bodies[1]])
        self.assertTrue(self.match())

    def test_pre_manifest_start_and_plist_changes_refuse(self):
        original = self.files[self.bodies[1]]
        self.files[self.bodies[1]] = original.replace(b'echo fixture', b'echo changed-deploy-logic')
        self.assertFalse(self.match())
        self.files[self.bodies[1]] = original
        self.files[str(self.after / 'user/Library/LaunchAgents/org.nixos.openchamber.plist')] = b'changed-plist'
        self.assertFalse(self.match())

    def test_pre_manifest_unknown_or_ambiguous_layout_refuses(self):
        self.files[self.bodies[1]] += b'\n_iNote "Activating %s" "openchamberDeploy"\n'
        with self.assertRaisesRegex(RuntimeError, 'ambiguous'):
            self.match()


class RootTests(Sandbox):
    def test_root_worker_isolates_inert_child_after_privilege_boundary(self):
        # Exercise only checked() with an inert interpreter, not root main or
        # activate(). Isolation belongs here, after sudo has authenticated.
        root.checked([sys.executable, '-I', '-c',
                      'import os; assert os.getpgrp() == os.getpid()'], dict(os.environ))

    def setUp(self):
        super().setUp()
        self.previous, self.target = self.path / 'old', self.path / 'new'
        for path in (self.previous, self.target):
            (path / 'sw/bin').mkdir(parents=True)
        self.profile, self.current = self.path / 'system', self.path / 'current'
        retained = self.path / 'system-326-link'
        retained.symlink_to(self.previous)
        self.profile.symlink_to(retained.name)
        self.current.symlink_to(self.previous)
        self.args = argparse.Namespace(system=str(self.target), previous=str(self.previous), previous_generation=326)
        for name, value in [('PROFILE', self.profile), ('CURRENT', self.current), ('CUSTOM', self.path / 'nix.custom.conf')]:
            context = patch.object(root, name, value)
            context.start()
            self.addCleanup(context.stop)
        # Only immutable path validation is replaced for the fixture; all
        # profile/current and package-identity checks operate on real symlinks.
        context = patch.object(root, 'validated_system', side_effect=lambda value: Path(value))
        context.start()
        self.addCleanup(context.stop)
        context = patch.object(root.os, 'statvfs', return_value=argparse.Namespace(f_bavail=10_000_000_000, f_frsize=1))
        context.start()
        self.addCleanup(context.stop)
        context = patch.object(root, 'services_match', return_value=True)
        context.start()
        self.addCleanup(context.stop)

    def test_service_start_change_refused_even_when_global_cli_unchanged(self):
        with patch.object(root, 'services_match', return_value=False), patch.object(root, 'checked') as command, self.assertRaisesRegex(RuntimeError, 'service/start/deploy identity changed'):
            root.activate(self.args)
        command.assert_not_called()

    def test_profile_drift_refuses_before_first_root_command(self):
        self.profile.unlink()
        self.profile.symlink_to(self.target)
        with patch.object(root, 'checked') as command, self.assertRaisesRegex(RuntimeError, 'changed since approval'):
            root.activate(self.args)
        command.assert_not_called()

    def test_package_change_refuses_before_registration(self):
        (self.target / 'sw/bin/opencode').write_text('new package')
        with patch.object(root, 'checked') as command, self.assertRaisesRegex(RuntimeError, 'reviewed deploy'):
            root.activate(self.args)
        command.assert_not_called()

    def test_exact_target_order_and_current_postcondition(self):
        calls = []
        def checked(command, environment):
            calls.append(list(map(str, command)))
            self.assertNotIn('OPENCODE_DB', environment)
            if len(calls) == 1:
                self.profile.unlink()
                self.profile.symlink_to(self.target)
            else:
                self.current.unlink()
                self.current.symlink_to(self.target)
        with patch.object(root, 'checked', side_effect=checked):
            root.activate(self.args)
        self.assertEqual(calls, [
            ['/nix/var/nix/profiles/default/bin/nix-env', '-p', str(self.profile), '--set', str(self.target)],
            [str(self.target / 'sw/bin/darwin-rebuild'), 'activate'],
        ])

    def test_partial_failure_is_not_retried_or_rolled_back(self):
        calls = []
        def checked(command, environment):
            calls.append(command)
            if len(calls) == 2:
                raise RuntimeError('fixture activation failed')
        with patch.object(root, 'checked', side_effect=checked), self.assertRaisesRegex(RuntimeError, 'fixture activation failed'):
            root.activate(self.args)
        self.assertEqual(len(calls), 2)

    def test_zero_exit_with_old_current_is_not_success(self):
        with patch.object(root, 'checked'), self.assertRaisesRegex(RuntimeError, 'target is not current'):
            root.activate(self.args)

    def test_retained_generation_preserves_generation_number_not_new_set(self):
        self.args.target_generation = 300
        (self.path / 'system-300-link').symlink_to(self.target)
        calls = []
        def checked(command, environment):
            calls.append(list(map(str, command)))
            if len(calls) == 1:
                self.profile.unlink()
                self.profile.symlink_to('system-300-link')
            else:
                self.current.unlink()
                self.current.symlink_to(self.target)
        with patch.object(root, 'checked', side_effect=checked):
            root.activate(self.args)
        self.assertEqual(calls[0][-2:], ['--switch-generation', '300'])
        self.assertNotIn('--set', calls[0])


if __name__ == '__main__':
    unittest.main()
