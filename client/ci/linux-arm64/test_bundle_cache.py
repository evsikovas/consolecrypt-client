"""Recovery must reject changed application source and changed cached bytes."""
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name('bundle-cache.py')
spec = importlib.util.spec_from_file_location('bundle_cache', SCRIPT)
cache = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cache)


class BundleCacheTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.repo = self.root / 'repo'
        self.repo.mkdir()
        self.git('init', '-q')
        self.git('config', 'user.name', 'Fixture')
        self.git('config', 'user.email', 'fixture@example.invalid')
        for name in cache.PRODUCT_PATHS:
            path = self.repo / name
            if name in ('LICENSE', 'rust-toolchain.toml'):
                path.write_text('fixture')
            else:
                path.mkdir(parents=True)
                (path / 'source.txt').write_text('product fixture')
        (self.repo / 'client/flutter/pubspec.yaml').write_text('version: 1.4.2+123456\n')
        self.commit()
        self.source = self.git('rev-parse', 'HEAD').strip()
        self.bundle = self.root / 'bundle'
        self.bundle.mkdir()
        (self.bundle / 'consolecrypt-cli').write_bytes(b'compiled fixture')
        self.manifest = self.root / 'manifest.json'
        self.manifest.write_text(json.dumps({'source': self.source,
            'version': cache.build_version(self.repo),
            'trees': cache.trees(self.repo, self.source), 'files': cache.hashes(self.bundle)}))

    def tearDown(self):
        self.temporary.cleanup()

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args], text=True)

    def commit(self):
        self.git('add', '.')
        self.git('commit', '-qm', 'Fixture snapshot')

    def verify(self):
        import sys
        return subprocess.run([sys.executable, str(SCRIPT), 'verify', '--repo', str(self.repo),
            '--bundle', str(self.bundle), '--manifest', str(self.manifest), '--source', self.source],
            text=True, capture_output=True)

    def test_packaging_only_change_keeps_recovery_valid(self):
        (self.repo / 'packaging-script.py').write_text('updated packaging fixture')
        self.commit()
        self.assertEqual(self.verify().returncode, 0)

    def test_product_change_requires_rebuild(self):
        (self.repo / 'client/rust/source.txt').write_text('different product')
        self.commit()
        result = self.verify()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('native rebuild is required', result.stderr)

    def test_changed_binary_is_rejected(self):
        (self.bundle / 'consolecrypt-cli').write_bytes(b'different binary')
        result = self.verify()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('hashes do not match', result.stderr)

    def test_reserved_build_number_must_match_cached_binaries(self):
        # A release changes the version in the working tree without changing
        # HEAD. An experiment at the same commit must not relabel those binaries.
        (self.repo / 'client/flutter/pubspec.yaml').write_text('version: 1.4.2+123466\n')
        result = self.verify()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('provenance or hashes do not match', result.stderr)


if __name__ == '__main__':
    unittest.main()
