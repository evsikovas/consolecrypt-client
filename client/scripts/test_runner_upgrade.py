"""Offline fixtures for desktop-managed service upgrades. No SSH or systemd."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
ID = '12345678-0000-4000-8000-000000000001'


@unittest.skipUnless(sys.platform.startswith('linux'), 'Linux host helper')
class RunnerUpgrade(unittest.TestCase):
    def setUp(self):
        self.install = runpy.run_path(str(ROOT / 'runner/deployment/host_install.py'))
        self.error = self.install['InstallationError']
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.prefix = self.root / 'cc-runtime'
        self.config = self.root / 'etc'
        self.config.mkdir()
        (self.prefix / 'bin').mkdir(parents=True)
        (self.prefix / 'bin/python').write_text('previous')
        (self.prefix / 'lib/python3.13/site-packages/ansible_core-1.dist-info').mkdir(parents=True)
        self.execute = Mock()

    def test_update_requires_original_manifest(self):
        request = dict(version=1, action='update', identityId=ID, manifestSha256='a'*64,
                       allowUbuntuBwrapProfile=False)
        with self.assertRaises(self.error):
            self.install['checked_request'](json.dumps(request))
        request['instanceManifestSha256'] = 'b'*64
        self.assertEqual(self.install['checked_request'](json.dumps(request)), request)
        request['action'] = 'install'
        with self.assertRaises(self.error):
            self.install['checked_request'](json.dumps(request))

    def test_update_playbook_keeps_identity_and_never_requests_state_deletion(self):
        from contextlib import nullcontext
        fn = self.install['install_local']
        original = os.open
        def redirect(path, *args, **kwargs):
            if path == '/run/consolecrypt-runner-installer.lock':
                path = self.root / 'lock'
            return original(path, *args, **kwargs)
        temp = tempfile.TemporaryDirectory
        process = Mock(stdout=[], wait=Mock(return_value=0))
        request = dict(action='update', identityId=ID, manifestSha256='a'*64, instanceManifestSha256='b'*64)
        with patch.dict(fn.__globals__, current_pointer=Mock(side_effect=['pointer', 'changed']),
                        active=Mock(return_value=True), runtime_switch=Mock(return_value=nullcontext())), \
                patch('os.open', side_effect=redirect), patch('os.access', return_value=True), \
                patch('tempfile.TemporaryDirectory', side_effect=lambda **kw: temp(dir=self.root)), \
                patch('subprocess.Popen', return_value=process) as run, \
                patch('subprocess.run', return_value=subprocess.CompletedProcess([], 0)) as systemctl:
            self.assertEqual(fn(self.root, request, {}), ID)
        args = run.call_args.args[0]
        variables = json.loads(args[args.index('--extra-vars') + 1])
        self.assertEqual(variables['service_identity_id'], ID)
        self.assertEqual(variables['service_operation'], 'update')
        self.assertEqual(variables['expected_instance_pointer_sha256'], 'pointer')
        self.assertNotIn('service_delete_state', variables)
        self.assertEqual(systemctl.call_args.args[0][1:], ['start', 'consolecrypt-service@' + ID + '.service'])

    def test_probe_requires_active_service_for_import(self):
        probe = runpy.run_path(str(ROOT / 'client/rust/app-core/src/session_agent_host.py'))['dispatch']
        session = dict(installed=True, active=True, policy_reason=None)
        for state in ('active', 'failed', 'inactive'):
            result = subprocess.CompletedProcess([], 0, 'Id=consolecrypt-service@' + ID + '.service\nActiveState=' + state)
            version = subprocess.CompletedProcess([], 0, 'systemd 257')
            with patch.dict(probe.__globals__, environment=lambda: session, ansible_pointers=lambda **kw: {ID:'a'*64}), \
                    patch('subprocess.run', side_effect=[version, result]):
                report = probe('runner_services', [])
            self.assertEqual(report['instances'], [ID])
            self.assertEqual(report['active_instances'], [ID] if state == 'active' else [])

    def test_unreadable_catalog_is_not_a_fresh_host(self):
        probe = runpy.run_path(str(ROOT / 'client/rust/app-core/src/session_agent_host.py'))['ansible_pointers']
        self.assertEqual(probe(True, self.config / 'missing'), {})
        with patch('os.open', side_effect=PermissionError()):
            with self.assertRaisesRegex(ValueError, 'service_catalog_unreadable'):
                probe(True, self.config)
            self.assertEqual(probe(False, self.config), {})

    def test_public_pointer_found_without_local_profile(self):
        probe = runpy.run_path(str(ROOT / 'client/rust/app-core/src/session_agent_host.py'))['ansible_pointers']
        pointer = self.config / (ID + '.json')
        pointer.write_text(json.dumps({'version':1, 'bundle':'b'*64}))
        pointer.chmod(0o444)
        # Root ownership is part of the production invariant. Simulate it
        # on fixtures when running the suite as an ordinary Linux user.
        original = os.fstat
        def owned(st):
            fields = list(st)
            fields[4] = 0
            return os.stat_result(fields)
        with patch('os.fstat', side_effect=lambda fd: owned(original(fd))), \
             patch('os.scandir', return_value=MockEntries(pointer, owned)):
            self.assertEqual(probe(True, self.config), {ID:'b'*64})

    def switch(self, pointer='original', fail=False):
        fn = self.install['runtime_switch']
        def prepare(kit, stage):
            self.assertEqual((self.prefix / 'bin/python').read_text(), 'previous')
            if fail:
                raise self.error('locked_packages_failed')
            (stage / 'cc-runtime/bin').mkdir(parents=True)
            (stage / 'cc-runtime/bin/python').write_text('candidate')
        original = Path.lstat
        def owned(path):
            fields = list(original(path))
            fields[4] = 0
            return os.stat_result(fields)
        for override in [
            patch.dict(fn.__wrapped__.__globals__, current_pointer=lambda *args: pointer, prepare_candidate=prepare),
            patch.object(Path, 'lstat', owned),
            patch('subprocess.run', return_value=subprocess.CompletedProcess([], 0)),
        ]:
            override.start()
            self.addCleanup(override.stop)
        return fn(self.root, ID, pointer, 'b'*64, {}, self.execute, self.root, self.config)

    def test_failed_download_does_not_stop_services(self):
        with self.assertRaisesRegex(self.error, 'locked_packages_failed'), self.switch(fail=True):
            self.fail()
        self.execute.assert_not_called()
        self.assertEqual((self.prefix / 'bin/python').read_text(), 'previous')

    def test_failed_validation_rolls_back_before_commit(self):
        with self.assertRaisesRegex(self.error, 'probe'), self.switch():
            self.assertEqual((self.prefix / 'bin/python').read_text(), 'candidate')
            raise self.error('probe')
        self.assertEqual((self.prefix / 'bin/python').read_text(), 'previous')
        self.assertEqual(self.execute.call_args.args[0][1], 'start')

    def test_leftover_runtime_is_rebuilt_and_backup_kept(self):
        with self.switch(pointer=None):
            self.assertEqual((self.prefix / 'bin/python').read_text(), 'candidate')
        self.assertEqual(next(self.root.glob('.cc-runner-runtime-*/previous/bin/python')).read_text(), 'previous')
        self.execute.assert_not_called()

    def test_other_instance_prevents_replacement(self):
        (self.config / 'other.json').write_text('{}')
        with self.assertRaisesRegex(self.error, 'service_identity_conflict'), self.switch():
            self.fail()
        self.execute.assert_not_called()


class MockEntries:
    def __init__(self, path, owned):
        self.entry = Mock()
        self.entry.name = path.name
        self.entry.stat.return_value = owned(path.stat())

    def __enter__(self):
        return [self.entry]

    def __exit__(self, *args):
        pass
