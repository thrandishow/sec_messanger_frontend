"""Portable smoke-gate fixtures. These never boot or stand in for a real simulator."""
import contextlib
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import smoke_ios_simulator as smoke


class SimulatorSelectionTests(unittest.TestCase):
    runtime = 'com.apple.CoreSimulator.SimRuntime.iOS-26-5'
    phone = '10101010-1010-4010-8010-101010101010'
    tablet = '20202020-2020-4020-8020-202020202020'

    def select(self, sets, name):
        return smoke.choose_device({'devices': sets}, name)

    def row(self, name, uid, state='Shutdown', available=True):
        return dict(name=name, udid=uid, state=state, isAvailable=available)

    def test_selects_an_exact_phone_or_tablet_on_the_pinned_runtime(self):
        p = self.row('iPhone 17', self.phone, 'Booted')
        t = self.row('iPad (A16)', self.tablet)
        sets = {self.runtime: [p,t], 'com.apple.CoreSimulator.SimRuntime.iOS-26-4': [t]}
        self.assertEqual(self.select(sets, 'iPad (A16)'), (self.tablet,'Shutdown'))
        self.assertEqual(self.select(sets, 'iPhone 17'), (self.phone,'Booted'))
        for rows in ([p], [self.row('iPad (A16)',self.tablet,available=False)], [t,t],
                     [self.row('iPad (A16)','booted')], [self.row('iPad (A16)',self.tablet,'Creating')]):
            with self.subTest(rows=rows), self.assertRaises((ValueError,RuntimeError)):
                self.select({self.runtime:rows,'com.apple.CoreSimulator.SimRuntime.iOS-26-4':[t]},'iPad (A16)')


class LaunchGateTests(unittest.TestCase):
    # Synthetic commands and ZIP only; no Xcode, devices, or host PIDs touched.
    phone, tablet = SimulatorSelectionTests.phone, SimulatorSelectionTests.tablet
    bundle = 'ru.shifrsvyaz.shifrClient'
    control = 'com.apple.Preferences'

    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        old = Path.cwd()
        os.chdir(root)
        stack.callback(os.chdir, old)
        self.archive = root/'dist/shifr-ios-simulator-universal-debug.zip'
        self.archive.parent.mkdir()
        with zipfile.ZipFile(self.archive, 'w') as z:
            z.writestr('Runner.app/Info.plist', plistlib.dumps({
                'CFBundleIdentifier': self.bundle, 'CFBundleSupportedPlatforms': ['iPhoneSimulator'],
                'CFBundleExecutable': 'Runner'}))
            z.writestr('Runner.app/Runner', b'archive fixture, not executable')
        self.installed = root/'installed'
        self.states = {self.phone: 'Booted', self.tablet: 'Shutdown'}
        self.calls = []
        self.launch_seconds = 115  # Simulated duration, not a hosted measurement.
        self.control_output = self.control + ': 2270'
        self.app_output = self.bundle + ': 4958'
        self.fail_shutdown = False
        self.fail_log = False
        self.refused = None
        self.stdout = stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.stderr = stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
        stack.enter_context(patch.dict(os.environ, GITHUB_ACTIONS='true', RUNNER_OS='macOS',
                                      RUNNER_ENVIRONMENT='github-hosted', RUNNER_TEMP=str(root)))
        stack.enter_context(patch.object(subprocess, 'check_output', side_effect=self.simctl))
        stack.enter_context(patch.object(subprocess, 'run', side_effect=self.ditto))
        self.sleep = stack.enter_context(patch.object(smoke.time, 'sleep'))
        self.kill = stack.enter_context(patch.object(os, 'kill'))

    def ditto(self, command, *, check, timeout):
        self.assertEqual(command[:3], ['ditto', '-x', '-k'])
        self.assertEqual(command[3], self.archive)
        self.assertTrue(check and 0 < timeout <= 120)
        with zipfile.ZipFile(command[3]) as z:
            z.extractall(command[4])

    def simctl(self, command, *, text, timeout):
        self.assertEqual(command[:2], ['xcrun', 'simctl'])
        self.assertTrue(text)
        args = tuple(command[2:])
        self.calls.append(args)
        self.assertTrue(0 < timeout <= 480, f'unbounded {args}')
        cmd, *rest = args
        if (cmd, args[-1]) == self.refused or cmd == self.refused:
            raise subprocess.CalledProcessError(1, args)
        if cmd == 'list':
            names = {self.phone: 'iPhone 17', self.tablet: 'iPad (A16)'}
            rows = [dict(udid=u, name=names[u], state=s, isAvailable=True) for u, s in self.states.items()]
            spare = dict(udid='30303030-3030-4030-8030-303030303030', name='iPhone 17 Pro',
                         state='Booted', isAvailable=True)
            sets = {SimulatorSelectionTests.runtime: rows + [spare],
                    'com.apple.CoreSimulator.SimRuntime.iOS-26-4': [dict(spare, name='iPad (A16)')]}
            return json.dumps({'devices': sets})
        if cmd == 'shutdown':
            self.assertIn(rest[0], self.states, 'touched a device outside the pinned pair')
            if self.fail_shutdown and rest[0] == self.tablet:
                raise subprocess.CalledProcessError(1, args)
            self.states[rest[0]] = 'Shutdown'
        elif cmd == 'bootstatus':
            self.states[rest[0]] = 'Booted'
        elif cmd == 'install':
            shutil.copytree(rest[1], self.installed/rest[0])
        elif cmd == 'get_app_container':
            self.assertEqual(rest[1:], [self.bundle, 'app'])
            return str(self.installed/rest[0])
        elif cmd == 'launch':
            if rest[-1] == self.control:
                return self.control_output
            self.assertEqual(rest[-1], self.bundle)
            if self.launch_seconds > timeout:
                raise subprocess.TimeoutExpired(args, timeout)
            return self.app_output
        elif cmd == 'spawn':
            self.assertEqual(rest[:3], [self.tablet, 'log', 'show'])
            self.assertIn(self.bundle, rest[rest.index('--predicate') + 1])
            self.assertLessEqual(timeout, 20)
            if self.fail_log:
                raise subprocess.TimeoutExpired(args, timeout)
            return 'fixture lifecycle exit status'
        elif cmd != 'terminate':
            self.fail(f'unexpected simctl operation: {args}')
        return ''

    def gate(self, model):
        with patch.object(sys, 'argv', ['smoke_ios_simulator.py', model]):
            smoke.main()

    def test_self_hosted_runner_cannot_touch_either_device(self):
        with patch.dict(os.environ, RUNNER_ENVIRONMENT='self-hosted'), self.assertRaises(SystemExit):
            self.gate('iPad (A16)')
        self.assertEqual(self.calls, [])

    def test_models_do_not_overlap_even_when_prebooted_and_install_the_same_archive(self):
        original = self.archive.read_bytes()
        self.states[self.tablet] = 'Booted'
        self.gate('iPhone 17')
        self.assertEqual(set(self.states.values()), {'Shutdown'})
        self.assertLess(self.calls.index(('shutdown', self.tablet)),
                        self.calls.index(('bootstatus', self.phone, '-b')))
        self.gate('iPad (A16)')
        self.assertEqual(set(self.states.values()), {'Shutdown'})
        for uid in (self.phone, self.tablet):
            self.assertEqual((self.installed/uid/'Runner').read_bytes(), b'archive fixture, not executable')
            self.assertEqual(self.calls.count(('launch', '--terminate-running-process', uid, self.bundle)), 1)
        self.assertEqual(self.archive.read_bytes(), original)

    def test_slow_fresh_ipad_launch_can_return_a_live_pid_after_100s(self):
        self.gate('iPad (A16)')
        self.assertIn(('launch', '--terminate-running-process', self.tablet, self.bundle), self.calls)
        self.kill.assert_called_once_with(4958, 0)
        self.sleep.assert_called_once_with(3)
        self.assertIn('PID 4958 remained live', self.stdout.getvalue())

    def test_readiness_requires_a_system_app_launch_before_the_archived_app(self):
        self.control_output = 'unrelated.system.bundle: 2270'
        with self.assertRaisesRegex(ValueError, 'com.apple.Preferences'):
            self.gate('iPad (A16)')
        launches = [args[-1] for args in self.calls if args[0] == 'launch']
        self.assertEqual(launches, [self.control])
        self.assertEqual(self.states[self.tablet], 'Shutdown')

    def test_app_exit_reports_evidence_before_shutdown_and_never_relaunches(self):
        self.kill.side_effect = ProcessLookupError('no such process')
        with self.assertRaisesRegex(RuntimeError, '4958.*exited'):
            self.gate('iPad (A16)')
        self.assertEqual([c[-1] for c in self.calls if c[0] == 'launch'], [self.control, self.bundle])
        self.assertEqual([c[0] for c in self.calls[-2:]], ['spawn', 'shutdown'])
        self.assertIn('fixture lifecycle exit status', self.stderr.getvalue())
        self.assertNotIn('remained live', self.stdout.getvalue())

    def test_hung_app_launch_stays_primary_if_diagnostics_and_cleanup_also_fail(self):
        self.launch_seconds = 1000
        self.fail_log = self.fail_shutdown = True
        with self.assertRaises(subprocess.TimeoutExpired) as caught:
            self.gate('iPad (A16)')
        self.assertEqual(caught.exception.cmd[-1], self.bundle)
        self.assertEqual([c[-1] for c in self.calls if c[0] == 'launch'], [self.control, self.bundle])
        self.assertEqual([c[0] for c in self.calls[-2:]], ['spawn', 'shutdown'])
        self.assertNotIn('remained live', self.stdout.getvalue())
        self.kill.assert_not_called()

    def test_pid_from_a_different_bundle_cannot_pass(self):
        self.app_output = self.control + ': 2270'
        with self.assertRaisesRegex(ValueError, self.bundle):
            self.gate('iPad (A16)')
        self.assertEqual([c[-1] for c in self.calls if c[0] == 'launch'], [self.control, self.bundle])
        self.kill.assert_not_called()

    def test_install_rejection_blocks_both_launches(self):
        self.refused = 'install'
        with self.assertRaises(subprocess.CalledProcessError):
            self.gate('iPad (A16)')
        self.assertFalse(any(c[0] == 'launch' for c in self.calls))
        self.kill.assert_not_called()

    def test_app_launch_rejection_is_not_retried(self):
        self.refused = ('launch', self.bundle)
        with self.assertRaises(subprocess.CalledProcessError):
            self.gate('iPad (A16)')
        self.assertEqual([c[-1] for c in self.calls if c[0] == 'launch'], [self.control, self.bundle])
        self.kill.assert_not_called()


if __name__ == '__main__':
    unittest.main()
