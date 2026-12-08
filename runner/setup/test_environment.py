import importlib.util
import gzip
import hashlib
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('cc_setup', Path(__file__).with_name('environment.py'))
setup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(setup)


class SetupTests(unittest.TestCase):
    def test_alt_installs_only_missing_rpms_without_requesting_a_systemd_upgrade(self):
        def query(argv, **kwargs):
            self.assertEqual(argv[:3], ['/usr/bin/rpm', '-q', '--quiet'])
            return SimpleNamespace(returncode=1 if argv[-1] == 'bubblewrap' else 0)

        with patch('subprocess.run', side_effect=query):
            self.assertEqual(setup.package_commands('apt-rpm', ['bubblewrap', 'libnss-systemd', 'ca-certificates']),
                             [['/usr/bin/apt-get', 'update'], ['/usr/bin/apt-get', '-y', 'install', 'bubblewrap']])
            self.assertEqual(setup.package_commands('apt-rpm', ['libnss-systemd']), [])

    def test_debian_arm_sandbox_matches_its_pinned_archive_and_userspace(self):
        import ssh_identity as identity
        archive = Path(__file__).resolve().parents[1] / 'vendor/bubblewrap-debian13-aarch64.gz'
        data = archive.read_bytes()
        binary = gzip.decompress(data)
        expected = identity.DEBIAN_ARM_SANDBOX
        self.assertEqual((len(binary), hashlib.sha256(binary).hexdigest(),
                          hashlib.sha256(data).hexdigest()), (expected.size, expected.digest, expected.archive_digest))
        self.assertEqual(int.from_bytes(binary[18:20], 'little'), 183)  # ELF EM_AARCH64
        for distro in ('debian', 'raspbian'):
            with self.subTest(distro=distro), patch.object(identity.platform, 'machine', return_value='aarch64'), \
                    patch.object(identity.platform, 'freedesktop_os_release', return_value={'ID': distro, 'VERSION_ID': '13'}), \
                    patch.object(identity.sys, 'platform', 'linux'):
                with patch.object(identity.sys, 'maxsize', 2**63 - 1):
                    self.assertEqual(identity.managed_sandbox_binary(), expected)
                with patch.object(identity.sys, 'maxsize', 2**31 - 1):
                    self.assertIsNone(identity.managed_sandbox_binary())
                    self.assertIsNone(setup._environment_key())

    def test_namespace_hint_only_names_apparmor_when_restriction_is_enabled(self):
        for value, expected in [('0\n', 'namespaces'), ('1\n', 'namespaces_apparmor')]:
            with self.subTest(value=value), patch.object(Path, 'read_text', return_value=value):
                self.assertEqual(setup.namespace_requirement(), expected)
        with patch.object(Path, 'read_text', side_effect=FileNotFoundError):
            self.assertEqual(setup.namespace_requirement(), 'namespaces')
        with patch.object(setup, 'scan', return_value={'missing': ['namespaces_apparmor'], 'install_supported': False}):
            with self.assertRaisesRegex(ValueError, 'namespaces_apparmor'):
                setup.install({})

    def test_install_failure_identifies_the_failed_python_step_without_command_output(self):
        key = 'linux-x86_64-py312'
        files = {f'src/consolecrypt_runner/{i}.py': '' for i in range(10)}
        files.update({f'requirements-{key}.lock': '', 'src/consolecrypt_runner/__main__.py': ''})
        files[f'src/consolecrypt_runner/environments/{key}.json'] = '{"packages":{"pip":"24.0"}}'
        failure = setup.subprocess.CalledProcessError(1, ['synthetic'], stderr='private output')
        for calls, reason in [([failure], 'venv_creation_failed'), ([None, failure], 'locked_packages_failed')]:
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as work, \
                    patch.object(setup, 'scan', return_value={'install_supported': True}), \
                    patch.object(setup.sys, 'platform', 'linux'), \
                    patch.object(setup, '_environment_key', return_value=key), \
                    patch.object(setup, 'private_directory', return_value=Path(work)), \
                    patch.object(setup.subprocess, 'run', side_effect=calls) as run, patch.object(setup.os, 'umask'):
                with self.assertRaisesRegex(ValueError, '^' + reason + '$'):
                    setup.install({'files': files})
                if reason == 'locked_packages_failed':
                    self.assertIn('--require-hashes', run.call_args.args[0])
                    self.assertIn('/dev/stdin', run.call_args.args[0])
                    self.assertTrue(run.call_args.kwargs['input'].startswith(b'pip==24.0 --hash=sha256:'))

    def test_root_package_plan_prepares_only_known_os_dependencies(self):
        observed = {'missing': ['bwrap', 'python_venv', 'systemd_nss'], 'package_manager': 'apt', 'os_release': {'id': 'ubuntu'}}
        with patch.object(setup, 'scan', return_value=observed), patch.object(setup.subprocess, 'run') as run:
            setup.prepare_managed_install()
        self.assertEqual(len(run.call_args_list), 2)
        self.assertEqual(run.call_args.args[0], ['/usr/bin/apt-get', '-o', 'DPkg::Lock::Timeout=120',
                         '-y', '--no-install-recommends', 'install', 'python3-venv', 'bubblewrap', 'libnss-systemd'])
        observed['missing'].append('unsupported_python')
        with patch.object(setup, 'scan', return_value=observed), patch.object(setup.subprocess, 'run') as run:
            with self.assertRaisesRegex(ValueError, 'prerequisites_missing'):
                setup.prepare_managed_install()
        run.assert_not_called()

    def test_root_ubuntu_profile_is_proposed_separately_and_requires_explicit_review(self):
        observed = {'missing': ['namespaces_apparmor'], 'package_manager': 'apt', 'os_release': {'id': 'ubuntu', 'version_id': '24.04'}}
        with patch.object(setup, 'scan', return_value=observed), patch.object(Path, 'exists', return_value=False), \
                patch.object(setup.subprocess, 'run') as command, patch.object(setup, 'activate_ubuntu_bwrap') as activate:
            plan = setup.managed_plan(observed)
            self.assertTrue(plan['install_supported'] and plan['ubuntu_bwrap_profile'])
            self.assertEqual(plan['system_packages'], ['apparmor-profiles'])
            with self.assertRaisesRegex(ValueError, 'apparmor_profile_requires_admin'):
                setup.prepare_managed_install()
            command.assert_not_called()
            activate.assert_not_called()
            setup.prepare_managed_install(allow_ubuntu_bwrap_profile=True)
            self.assertIn('apparmor-profiles', command.call_args.args[0])
            activate.assert_called_once_with()
        observed['os_release'] = {'id': 'debian', 'version_id': '13'}
        self.assertFalse(setup.managed_plan(observed)['ubuntu_bwrap_profile'])
        self.assertFalse(setup.managed_plan(observed)['install_supported'])

    def test_root_dnf_plan_uses_only_missing_packages_and_preserves_unsupported_hosts(self):
        observed = {'missing': ['bwrap', 'ssh'], 'package_manager': 'dnf', 'os_release': {'id': 'fedora'}}
        with patch.object(setup, 'scan', return_value=observed), patch.object(setup.subprocess, 'run') as run:
            setup.prepare_managed_install()
        self.assertEqual(run.call_args.args[0],
                         ['/usr/bin/dnf', '-y', '--setopt=gpgcheck=1', '--setopt=install_weak_deps=False', 'install',
                          'bubblewrap', 'openssh-clients'])
        self.assertFalse(setup.managed_plan({**observed, 'package_manager': None})['install_supported'])

    def test_package_plan_uses_the_native_manager_for_rolling_and_rpm_hosts(self):
        for manager, distro, argv in (
            ('pacman', 'arch', ['/usr/bin/pacman', '-S', '--needed', '--noconfirm', 'bubblewrap', 'openssh']),
            ('pacman', 'manjaro', ['/usr/bin/pacman', '-S', '--needed', '--noconfirm', 'bubblewrap', 'openssh']),
            ('apt-rpm', 'altlinux', ['/usr/bin/apt-get', '-y', 'install', 'bubblewrap', 'openssh-clients']),
            ('yum', 'centos', ['/usr/bin/yum', '-y', '--setopt=gpgcheck=1', 'install', 'bubblewrap', 'openssh-clients']),
        ):
            observed = {'missing': ['bwrap', 'ssh'], 'package_manager': manager, 'os_release': {'id': distro}}
            with self.subTest(distro=distro), patch.object(setup, 'scan', return_value=observed), patch.object(setup.subprocess, 'run') as command:
                setup.prepare_managed_install()
                self.assertEqual(command.call_args.args[0], argv)

    def test_enterprise_linux_can_prepare_the_supported_interpreter(self):
        observed = {'missing': ['supported_python', 'bwrap'], 'package_manager': 'dnf', 'os_release': {'id': 'rocky'}}
        with patch.object(setup, 'el9_python_packages', create=True, return_value=['python3.12', 'python3.12-pip']):
            plan = setup.managed_plan(observed)
            self.assertTrue(plan['install_supported'])
            self.assertEqual(plan['system_packages'], ['python3.12', 'python3.12-pip', 'bubblewrap'])
        self.assertFalse(setup.managed_plan(observed)['install_supported'])

    def test_noexec_home_is_not_a_ready_installation_location(self):
        with patch.object(setup.os, 'statvfs', return_value=SimpleNamespace(f_flag=setup.os.ST_NOEXEC)):
            report = setup.scan()
        self.assertIn('executable_home', report['missing'])
        self.assertFalse(report['install_supported'])

    def test_scan_does_not_create_installation_directories(self):
        with tempfile.TemporaryDirectory() as temporary:
            parent = Path(temporary) / 'not-created'
            with patch.object(setup, 'managed_root', return_value=parent):
                report = setup.scan()
            self.assertEqual(report['version'], 1)
            self.assertFalse(parent.exists())

    def test_install_refuses_missing_prerequisites_before_writing(self):
        with patch.object(setup, 'scan', return_value={'install_supported': False}), \
             patch.object(setup, 'private_directory', side_effect=AssertionError('must not write')):
            with self.assertRaisesRegex(ValueError, 'prerequisites_missing'):
                setup.install({'files': {}})

    def test_wsl1_cannot_bypass_install_prerequisite_check(self):
        with patch.object(setup, 'scan', return_value={'install_supported': True, 'wsl2': False}), \
             patch.object(setup, 'private_directory', side_effect=AssertionError('must not write')):
            with self.assertRaisesRegex(ValueError, 'prerequisites_missing'):
                setup.install({'require_wsl2': True, 'files': {}})

    def test_entire_package_is_validated_before_directory_creation(self):
        files = {f'src/consolecrypt_runner/{number}.py': '' for number in range(10)}
        files.update({'requirements-linux-x86_64-py312.lock': '', 'src/consolecrypt_runner/__main__.py': ''})
        for path in ('../escape.py', '/absolute.py', 'src/consolecrypt_runner/../escape.py',
                     'src\\consolecrypt_runner\\bad.py', 'src/consolecrypt_runner/private.key'):
            with self.subTest(path=path), \
                 patch.object(setup, 'scan', return_value={'install_supported': True}), \
                 patch.object(setup, 'private_directory', side_effect=AssertionError('must not write')):
                with self.assertRaisesRegex(ValueError, 'invalid_package'):
                    setup.install({'files': {**files, path: ''}})

    def test_invalid_update_fingerprint_is_rejected_before_writing(self):
        files = {f'src/consolecrypt_runner/{number}.py': '' for number in range(10)}
        files.update({'requirements-linux-x86_64-py312.lock': '', 'src/consolecrypt_runner/__main__.py': ''})
        for value in ('bad', '../path', 'F' * 64, 123):
            with self.subTest(value=value), patch.object(setup, 'scan', return_value={'install_supported': True}), \
                 patch.object(setup, 'private_directory', side_effect=AssertionError('must not write')):
                with self.assertRaisesRegex(ValueError, 'invalid_package'):
                    setup.install({'files': files, 'package_fingerprint': value})

    def test_private_parent_rejects_symlinks_and_group_writable_directory(self):
        if setup.os.getuid() == 0:
            self.skipTest('must run as a non-root user')
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            identity = SimpleNamespace(pw_dir=str(home))
            with patch.object(setup.pwd, 'getpwuid', return_value=identity):
                created = setup.private_directory(home / 'private' / 'runner')
                self.assertEqual(created.stat().st_mode & 0o777, 0o700)
                (home / 'link').symlink_to(home / 'private', target_is_directory=True)
                with self.assertRaisesRegex(ValueError, 'unsafe_directory'):
                    setup.private_directory(home / 'link' / 'other')
                (home / 'private').chmod(0o770)
                with self.assertRaisesRegex(ValueError, 'unsafe_directory'):
                    setup.private_directory(home / 'private' / 'other')


if __name__ == '__main__':
    unittest.main(verbosity=2)
