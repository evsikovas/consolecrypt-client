"""Linux release payload/metadata checks; real package checks run in the builder."""
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('linux_packaging', ROOT / 'client/scripts/package-linux.py')
packaging = importlib.util.module_from_spec(spec)
spec.loader.exec_module(packaging)
export_spec = importlib.util.spec_from_file_location('source_export', ROOT / 'client/scripts/export-source.py')
source_export = importlib.util.module_from_spec(export_spec)
export_spec.loader.exec_module(source_export)
stage_spec = importlib.util.spec_from_file_location('linux_stage', ROOT / 'client/scripts/stage-linux-source.py')
linux_stage = importlib.util.module_from_spec(stage_spec)
stage_spec.loader.exec_module(linux_stage)


class LinuxPackagingTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='cc-linux-package-test-')
        self.folder = Path(self.temporary.name)
        self.bundle = self.folder / 'bundle'
        header = bytearray(64)
        header[:6] = b'\x7fELF\x02\x01'
        struct.pack_into('<H', header, 18, 62)
        for name in packaging.REQUIRED_ELFS:
            path = self.bundle / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(header)
        (self.bundle / 'data/flutter_assets').mkdir(parents=True)
        (self.bundle / 'data/icudtl.dat').write_bytes(b'fixture data')
        self.rdp_notice = self.bundle / 'data/flutter_assets/assets/licenses/RDP-THIRD-PARTY-NOTICES.txt'
        self.rdp_notice.parent.mkdir(parents=True)
        shutil.copyfile(ROOT / 'client/rust/rdp-core/THIRD_PARTY_NOTICES.txt', self.rdp_notice)

    def tearDown(self):
        self.temporary.cleanup()

    def make_arm64_bundle(self):
        for name in packaging.REQUIRED_ELFS:
            path = self.bundle / name
            header = bytearray(path.read_bytes())
            struct.pack_into('<H', header, 18, 183)
            path.write_bytes(header)

    def test_arm64_receipt_and_mixed_architecture_rejection(self):
        self.make_arm64_bundle()
        receipt = packaging.stage_bundle(ROOT, self.bundle, self.folder / 'arm-stage', '1.4.1+101031', 'arm64')
        self.assertEqual(receipt['platform'], 'linux-arm64')
        self.assertEqual(receipt['minimum_glibc'], '2.39')
        plugin = self.bundle / 'lib/optional-plugin.so'
        header = bytearray((self.bundle / 'consolecrypt').read_bytes())
        struct.pack_into('<H', header, 18, 62)
        plugin.write_bytes(header)
        with self.assertRaisesRegex(ValueError, 'ARM64 ELF: lib/optional-plugin.so'):
            packaging.validate_bundle(self.bundle, '1.4.1+101031', 'arm64')

    @unittest.skipUnless(os.name == 'posix' and os.uname().sysname == 'Linux' and os.uname().machine == 'aarch64'
                         and shutil.which('dpkg-deb') and shutil.which('rpmbuild'),
                         'Requires native Linux ARM64 packaging tools')
    def test_real_arm64_package_architecture_checksums_and_payload(self):
        self.make_arm64_bundle()
        output = self.folder / 'arm-output'
        output.mkdir()
        # Reproduce the fsGroup/setgid inheritance of the real ARC work volume.
        output.chmod(0o2775)
        receipt = packaging.build_packages(ROOT, self.bundle, output, '1.4.1+101031', 'arm64')
        deb = output / 'ConsoleCrypt-1.4.1+101031-linux-arm64.deb'
        rpm = output / 'ConsoleCrypt-1.4.1+101031-linux-arm64.rpm'
        self.assertEqual(subprocess.check_output(['dpkg-deb', '-f', str(deb), 'Architecture'], text=True).strip(), 'arm64')
        self.assertIn('libc6 (>= 2.39)', subprocess.check_output(['dpkg-deb', '-f', str(deb), 'Depends'], text=True))
        self.assertEqual(subprocess.check_output(['rpm', '-qp', '--qf', '%{ARCH}', str(rpm)], text=True), 'aarch64')
        extracted = self.folder / 'arm-extracted'
        subprocess.run(['dpkg-deb', '-x', str(deb), str(extracted)], check=True)
        for name, expected in receipt['native_sha256'].items():
            self.assertEqual(packaging.digest(extracted / 'opt/consolecrypt' / name), expected)
        for directory in [extracted, *(p for p in extracted.rglob('*') if p.is_dir())]:
            self.assertEqual(directory.stat().st_mode & 0o7000, 0)
        for name, expected in receipt['packages'].items():
            self.assertEqual(packaging.digest(output / name), expected['sha256'])

    def test_complete_bundle_licence_launcher_and_build_metadata(self):
        stage = self.folder / 'stage'
        receipt = packaging.stage_bundle(ROOT, self.bundle, stage, '0.2.5+123')
        app = stage / 'opt/consolecrypt'
        self.assertEqual((app / 'LICENSE').read_bytes(), (ROOT / 'LICENSE').read_bytes())
        self.assertEqual((app / 'RDP-THIRD-PARTY-NOTICES.txt').read_bytes(), self.rdp_notice.read_bytes())
        self.assertEqual((stage / 'usr/share/doc/consolecrypt/RDP-THIRD-PARTY-NOTICES.txt').read_bytes(), self.rdp_notice.read_bytes())
        self.assertEqual((app / 'ConsoleCrypt.version').read_text(), '0.2.5+123\n')
        self.assertEqual(json.loads((app / 'package-info.json').read_text()), receipt)
        self.assertEqual(receipt['deb_version'], '0.2.5-123')
        self.assertEqual(receipt['rpm_release'], '123')
        for name in packaging.REQUIRED_ELFS:
            self.assertEqual((app / name).read_bytes(), (self.bundle / name).read_bytes())
        self.assertEqual((stage / 'usr/bin/consolecrypt').read_text(),
                         '#!/bin/sh\nexec /opt/consolecrypt/consolecrypt "$@"\n')
        self.assertEqual((stage / 'usr/bin/consolecrypt').stat().st_mode & 0o777, 0o755)
        terminal_launcher = stage / 'usr/share/applications/io.consolecrypt.consolecrypt.terminal.desktop'
        self.assertIn('Exec=consolecrypt --terminal-only\n', terminal_launcher.read_text(encoding='utf-8'))
        self.assertEqual((app / 'consolecrypt').stat().st_mode & 0o777, 0o755)
        self.assertEqual((app / 'lib/libcc_bridge.so').stat().st_mode & 0o777, 0o644)
        self.assertFalse((stage / 'DEBIAN').exists())
        self.assertFalse((app / 'private-source').exists())

    def test_missing_or_stale_rdp_notice_rejects_package(self):
        self.rdp_notice.write_bytes(b'stale notice')
        with self.assertRaisesRegex(ValueError, 'current third-party notice'):
            packaging.stage_bundle(ROOT, self.bundle, self.folder / 'stage', '0.3.0+1363')
        self.rdp_notice.unlink()
        with self.assertRaisesRegex(ValueError, 'current third-party notice'):
            packaging.stage_bundle(ROOT, self.bundle, self.folder / 'stage', '0.3.0+1363')

    def test_reject_missing_native_core_wrong_architecture_and_symlinks(self):
        native = self.bundle / 'lib/libcc_bridge.so'
        header = native.read_bytes()
        native.unlink()
        with self.assertRaisesRegex(ValueError, 'Missing release binary'):
            packaging.validate_bundle(self.bundle, '0.2.5+123')
        arm_header = bytearray(header)
        struct.pack_into('<H', arm_header, 18, 183)
        native.write_bytes(arm_header)
        with self.assertRaisesRegex(ValueError, 'x86-64 ELF'):
            packaging.validate_bundle(self.bundle, '0.2.5+123')
        native.unlink()
        native.symlink_to(self.bundle / 'lib/libapp.so')
        with self.assertRaisesRegex(ValueError, 'regular files'):
            packaging.validate_bundle(self.bundle, '0.2.5+123')

    def test_versions_and_binary_export_are_strict(self):
        for bad in ('0.2.5', '0.2.5+0', '0.2.5+1\n', '0.2.5+1;echo secret', '0.2.5+01'):
            with self.subTest(version=bad), self.assertRaises(ValueError):
                packaging.validate_bundle(self.bundle, bad)
        for name in ('client/package.deb', 'client/ConsoleCrypt.RPM', 'client/build/private.rpm'):
            self.assertFalse(source_export.publishable(name))
        self.assertTrue(source_export.publishable('client/ci/linux/Dockerfile'))
        self.assertTrue(source_export.publishable('client/packaging/linux/consolecrypt.desktop'))

    def test_reject_debug_assets_left_by_native_integration_tests(self):
        assets = self.bundle / 'data/flutter_assets'
        for name in ('kernel_blob.bin', 'vm_snapshot_data', 'isolate_snapshot_data'):
            path = assets / name
            path.write_bytes(b'generated debug artifact')
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'Debug artifacts'):
                packaging.validate_bundle(self.bundle, '0.2.5+123')
            path.unlink()
        self.assertEqual(packaging.validate_bundle(self.bundle, '0.2.5+123'), ('0.2.5', '123'))

    def test_container_staging_excludes_history_private_files_and_untracked_inputs(self):
        repo = self.folder / 'repo'
        files = {'client/scripts/export-source.py': (ROOT / 'client/scripts/export-source.py').read_bytes(),
                 'client/ci/linux/Dockerfile': b'FROM ubuntu\n',
                 'client/flutter/lib/main.dart': b'void main() {}\n',
                 'LICENSE': (ROOT / 'LICENSE').read_bytes(),
                 'rust-toolchain.toml': b'[toolchain]\nchannel="1.98"\n',
                 'client/AGENTS.md': b'internal notes', 'client/.env': os.urandom(32),
                 'client/private.key': os.urandom(32), 'client/old.deb': b'old binary',
                 'server/ignored.rs': b'server not needed', '.local/note.txt': b'private note'}
        for name, contents in files.items():
            destination = repo / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(contents)
        subprocess.run(['git', 'init', '-q', str(repo)], check=True)
        subprocess.run(['git', '-C', str(repo), 'add', '--', *files], check=True)
        subprocess.run(['git', '-C', str(repo), '-c', 'user.name=Fixture', '-c', 'user.email=test@example.invalid',
                        '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=' + os.devnull,
                        'commit', '-qm', 'Fixture'], check=True)
        (repo / 'client/untracked.txt').write_text('untracked input')
        output = self.folder / 'tracked-snapshot'
        self.assertEqual(linux_stage.stage(repo, output), 5)
        self.assertEqual({p.relative_to(output).as_posix() for p in output.rglob('*') if p.is_file()},
                         {'client/scripts/export-source.py', 'client/ci/linux/Dockerfile',
                          'client/flutter/lib/main.dart', 'LICENSE', 'rust-toolchain.toml'})
        with self.assertRaisesRegex(ValueError, 'new staging'):
            linux_stage.stage(repo, output)

    def test_file_chooser_portal_metadata_does_not_force_a_desktop_backend(self):
        # Capture the actual generated control/spec. These mock tools create
        # only synthetic metadata fixtures; they do not build or install an app.
        metadata = {}

        def package_tool(command, *, check):
            self.assertTrue(check)
            if command[0] == 'dpkg-deb':
                metadata['deb'] = (Path(command[-2]) / 'DEBIAN/control').read_text()
                Path(command[-1]).write_bytes(b'synthetic package metadata fixture')
            elif command[0] == 'rpmbuild':
                metadata['rpm'] = Path(command[-1]).read_text()
                top = Path(command[3].removeprefix('_topdir '))
                rpm = top / 'RPMS/x86_64/fixture.rpm'
                rpm.parent.mkdir(parents=True)
                rpm.write_bytes(b'synthetic package metadata fixture')
            else:
                self.fail('Unexpected packaging subprocess')

        with mock.patch.object(packaging.shutil, 'which', return_value='/synthetic/tool'), \
                mock.patch.object(packaging.subprocess, 'run', side_effect=package_tool):
            packaging.build_packages(ROOT, self.bundle, self.folder / 'metadata-only', '0.3.0+1363')
        depends = next(line for line in metadata['deb'].splitlines() if line.startswith('Depends:'))
        requires = [line for line in metadata['rpm'].splitlines() if line.startswith('Requires:')]
        self.assertIn('xdg-desktop-portal', [part.strip() for part in depends.removeprefix('Depends:').split(',')])
        self.assertIn('Requires: xdg-desktop-portal', requires)
        self.assertIn('Requires: libgomp', requires)
        self.assertIn('Requires: openssl-libs >= 3', requires)
        for backend in ('xdg-desktop-portal-gtk', 'xdg-desktop-portal-gnome', 'xdg-desktop-portal-kde'):
            self.assertNotIn(backend, depends)
            self.assertFalse(any(backend in line for line in requires))
            self.assertIn(backend, metadata['deb'])
            self.assertIn('Suggests: ' + backend, metadata['rpm'])
        self.assertIn('libgles2', depends)
        self.assertIn('Requires: libGLESv2.so.2()(64bit)', requires)

    def test_linux_acceptance_image_has_file_chooser_and_wayland_headers(self):
        # rfd's ashpd backend enables Wayland client_system. Native compile
        # needs its pkg-config headers; a real picker test needs both the
        # frontend and a FileChooser provider on the fixture's own session bus.
        dockerfile = (ROOT / 'client/ci/linux/Dockerfile').read_text()
        installations = re.findall(
            r'RUN apt-get update && apt-get install -y --no-install-recommends \\\n(.*?)    && rm -rf /var/lib/apt/lists/\*',
            dockerfile, re.S,
        )
        packages = set(' '.join(installations).replace('\\', ' ').split())
        self.assertTrue(installations, 'Expected explicit isolated-image apt dependencies')
        for package in ('libwayland-dev', 'xdg-desktop-portal', 'xdg-desktop-portal-gtk'):
            with self.subTest(package=package):
                self.assertIn(package, packages)
        # GTK is a fixture provider only, not a forced user-desktop selection.
        self.assertIn('gnome-keyring', packages)
        self.assertIn('xvfb', packages)

    @unittest.skipUnless(os.name == 'posix' and os.uname().sysname == 'Linux' and os.uname().machine == 'x86_64' and
                         all(shutil.which(tool) for tool in ('gcc', 'dpkg-deb', 'rpm', 'rpmbuild')),
                         'real Linux packaging toolchain required')
    def test_real_deb_rpm_contents_dependencies_and_rebuild_guard(self):
        source = self.folder / 'fixture.c'
        source.write_text('int main(void) { return 0; }\n')
        for name in packaging.REQUIRED_ELFS:
            command = ['gcc', str(source), '-o', str(self.bundle / name)]
            if name != 'consolecrypt':
                command[1:1] = ['-shared', '-fPIC']
            subprocess.run(command, check=True)
        output = self.folder / 'output'
        receipt = packaging.build_packages(ROOT, self.bundle, output, '0.2.5+123')
        deb = output / 'ConsoleCrypt-0.2.5+123-linux-x64.deb'
        rpm = output / 'ConsoleCrypt-0.2.5+123-linux-x64.rpm'
        self.assertEqual(subprocess.check_output(['dpkg-deb', '-f', str(deb), 'Version'], text=True).strip(), '0.2.5-123')
        deb_dependencies = subprocess.check_output(['dpkg-deb', '-f', str(deb), 'Depends'], text=True)
        self.assertIn('libgles2', deb_dependencies)
        self.assertIn('xdg-desktop-portal', deb_dependencies)
        self.assertEqual(subprocess.check_output(['rpm', '-qp', '--qf', '%{VERSION}-%{RELEASE} %{ARCH}', str(rpm)], text=True),
                         '0.2.5-123 x86_64')
        extracted = self.folder / 'extracted'
        subprocess.run(['dpkg-deb', '-x', str(deb), str(extracted)], check=True)
        for name, expected in receipt['native_sha256'].items():
            self.assertEqual(packaging.digest(extracted / 'opt/consolecrypt' / name), expected)
        self.assertEqual((extracted / 'opt/consolecrypt/LICENSE').read_bytes(), (ROOT / 'LICENSE').read_bytes())
        scripts = subprocess.check_output(['rpm', '-qp', '--scripts', str(rpm)], text=True)
        self.assertEqual(scripts, '')
        rpm_dependencies = subprocess.check_output(['rpm', '-qp', '--requires', str(rpm)], text=True)
        self.assertIn('libc.so.6', rpm_dependencies)
        self.assertIn('libGLESv2.so.2()(64bit)', rpm_dependencies)
        self.assertIn('xdg-desktop-portal', rpm_dependencies)
        with self.assertRaisesRegex(ValueError, 'fresh build number'):
            packaging.build_packages(ROOT, self.bundle, output, '0.2.5+123')


if __name__ == '__main__':
    unittest.main()
