import hashlib
import io
from pathlib import Path
import os
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch


@unittest.skipUnless(sys.platform == 'linux' and os.getuid() == 0, 'root-owned Linux runtime fixture')
class OfflineRuntimeTest(unittest.TestCase):
    def setUp(self):
        import portable_offline_runtime as runtime
        self.module = runtime
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        directory = Path(temp.name)
        self.archive = directory / 'runtime.tgz'
        self.stage = directory / 'stage'
        self.stage.mkdir()
        with tarfile.open(self.archive, 'w:gz') as package:
            root = tarfile.TarInfo('python')
            root.type, root.mode = tarfile.DIRTYPE, 0o755
            package.addfile(root)
            for i in range(12):
                item = tarfile.TarInfo('python/module{}.py'.format(i))
                item.size = 4
                package.addfile(item, io.BytesIO(b'pass'))
        self.pin = patch.object(runtime, 'ARCHIVE', hashlib.sha256(self.archive.read_bytes()).hexdigest())
        self.pin.start()
        self.addCleanup(self.pin.stop)

    def test_existing_runtime_compares_contents_and_rejects_an_extra_module(self):
        runtime = self.module
        prefix = runtime.inspect_archive(self.archive, self.stage / 'python', True)
        runtime.inspect_archive(self.archive, prefix, False)
        extra = prefix / 'unexpected.pth'
        extra.write_text('import os')
        with self.assertRaises(ValueError):
            runtime.inspect_archive(self.archive, prefix, False)
        extra.unlink()
        (prefix / 'module10.py').write_bytes(b'evil')
        with self.assertRaises(ValueError):
            runtime.inspect_archive(self.archive, prefix, False)

    def test_archive_replacement_stops_before_extraction(self):
        with self.archive.open('ab') as stream:
            stream.write(b'changed')
        with self.assertRaises(ValueError):
            self.module.inspect_archive(self.archive, self.stage / 'python', True)
        self.assertEqual(list(self.stage.iterdir()), [])
