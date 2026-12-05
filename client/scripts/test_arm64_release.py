"""Exercise ARM64 release assembly and public verification without publishing."""
import hashlib
import importlib.util
from pathlib import Path
import tempfile
import unittest


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


assemble = load('prepare-github-release')
verify = load('verify-client-release')
numbers = load('github-build-number')
VERSION = '1.4.2'


class Arm64ReleaseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.artifacts, self.output = self.root / 'artifacts', self.root / 'out'
        packages = {
            'macos': ['macos-universal.dmg'],
            'windows': ['windows-x64-setup.exe', 'windows-x64.zip'],
            'linux': ['linux-x64.deb', 'linux-x64.rpm'],
            'linux-arm64': ['linux-arm64.deb', 'linux-arm64.rpm'],
            'android': ['android-arm64.apk'],
            'ios-preview': ['ios-simulator-universal.zip'],
            'android-rustore': ['rustore-arm64.apk', 'rustore-arm64.aab'],
        }
        for index, (platform, suffixes) in enumerate(packages.items(), 1):
            if platform == 'android-rustore':
                index = list(packages).index('android') + 1
            folder = self.artifacts / platform
            folder.mkdir(parents=True)
            (folder / 'ConsoleCrypt.version').write_text(f'{VERSION}+2000{index}')
            for suffix in suffixes:
                name = f'ConsoleCrypt-{VERSION}+2000{index}-{suffix}'
                if suffix == 'windows-x64.zip':
                    name = 'ConsoleCrypt-windows.zip'
                elif suffix == 'android-arm64.apk':
                    name = 'ConsoleCrypt-android-arm64.apk'
                (folder / name).write_bytes(f'Fixture: {suffix}'.encode())
        (self.artifacts / 'linux-arm64/private-cache.json').write_text('must not ship')

    def prepare(self):
        return assemble.prepare(self.artifacts, self.output, VERSION, require_linux_arm64=True)

    def public_release(self):
        self.prepare()
        assets = []
        for file in self.output.iterdir():
            assets.append({
                'name': file.name, 'state': 'uploaded', 'size': file.stat().st_size,
                'digest': 'sha256:' + hashlib.sha256(file.read_bytes()).hexdigest(),
                'browser_download_url': f'https://github.com/{verify.REPOSITORY}/releases/download/v{VERSION}/{file.name}',
            })
        release = {'tag_name': f'v{VERSION}', 'draft': False, 'prerelease': False,
                   'published_at': '2026-12-05T00:00:00Z',
                   'html_url': f'https://github.com/{verify.REPOSITORY}/releases/tag/v{VERSION}',
                   'assets': assets}
        return release, (self.output / f'SHA256SUMS-{VERSION}.txt').read_text()

    def test_both_architectures_have_independent_builds_and_verified_checksums(self):
        report = verify.validate(*self.public_release())
        self.assertEqual(len(report['installers']), 11)
        self.assertNotEqual(report['builds']['linux'], report['builds']['linux-arm64'])
        self.assertEqual({i['suffix'] for i in report['installers'] if i['platform'] == 'linux-arm64'},
                         {'linux-arm64.deb', 'linux-arm64.rpm'})
        self.assertFalse((self.output / 'private-cache.json').exists())
        for item in report['installers']:
            self.assertEqual(item['sha256'], hashlib.sha256((self.output / item['name']).read_bytes()).hexdigest())

    def test_missing_arm_job_receipt_or_package_blocks_publication_before_output(self):
        folder = self.artifacts / 'linux-arm64'
        for name in ['ConsoleCrypt.version', *[p.name for p in folder.glob('*.deb')],
                     *[p.name for p in folder.glob('*.rpm')]]:
            file = folder / name
            contents = file.read_bytes()
            file.unlink()
            with self.subTest(name=name), self.assertRaises(ValueError):
                self.prepare()
            self.assertFalse(self.output.exists())
            file.write_bytes(contents)

    def test_arm_packages_from_another_version_are_refused(self):
        (self.artifacts / 'linux-arm64/ConsoleCrypt.version').write_text('1.4.1+101031')
        with self.assertRaisesRegex(ValueError, 'another release'):
            self.prepare()
        self.assertFalse(self.output.exists())

    def test_public_verifier_rejects_half_an_arm_release(self):
        release, sums = self.public_release()
        release['assets'] = [a for a in release['assets'] if not a['name'].endswith('-linux-arm64.rpm')]
        sums = '\n'.join(line for line in sums.splitlines() if not line.endswith('-linux-arm64.rpm'))
        with self.assertRaisesRegex(verify.ReleaseError, 'incomplete'):
            verify.validate(release, sums)

    def test_historical_releases_without_arm_remain_verifiable(self):
        release, sums = self.public_release()
        release['assets'] = [a for a in release['assets'] if '-linux-arm64.' not in a['name']]
        sums = '\n'.join(line for line in sums.splitlines() if '-linux-arm64.' not in line)
        self.assertEqual(len(verify.validate(release, sums)['installers']), 9)

    def test_arm_build_numbers_do_not_change_existing_platform_identities(self):
        expected = {'macos': 11011, 'windows': 11012, 'linux': 11013, 'android': 11014, 'ios': 11015}
        for platform, number in expected.items():
            self.assertEqual(numbers.build_number('1', '1', platform), number)
        self.assertEqual(numbers.build_number('1', '1', 'linux-arm64'), 11016)
        self.assertLess(numbers.build_number('1', '1', 'linux-arm64'), numbers.build_number('1', '2', 'macos'))


if __name__ == '__main__':
    unittest.main()
