"""Derive the ABI floor from the exact artifacts installed by a compatibility kit."""
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import zipfile

from bundle import require, sha


def minimum_glibc(bundle, standalone, wheels, lock, machine):
    versions = []
    expected_machine = {'x86_64': 62, 'aarch64': 183}[machine]
    with tempfile.TemporaryDirectory() as work:
        elf = Path(work) / 'candidate'

        def inspect(stream):
            header = stream.read(20)
            if not header.startswith(b'\x7fELF'):
                return
            require(header[4:6] == b'\x02\x01' and int.from_bytes(header[18:20], 'little') == expected_machine)
            with elf.open('wb') as out:
                out.write(header)
                shutil.copyfileobj(stream, out)
            info = subprocess.check_output(['readelf', '-W', '--version-info', elf], text=True)
            for name in re.findall(r'Name: GLIBC_([A-Za-z0-9._]+)', info):
                if name == 'ABI_DT_RELR':
                    versions.append((2, 36))
                else:
                    require(re.fullmatch(r'\d+\.\d+(?:\.\d+)?', name))
                    versions.append(tuple(map(int, name.split('.'))))

        def inspect_zip(path):
            with zipfile.ZipFile(path) as archive:
                for member in archive.infolist():
                    if not member.is_dir():
                        with archive.open(member) as stream:
                            inspect(stream)

        for path in bundle.rglob('*'):
            if path.is_file():
                with path.open('rb') as stream:
                    inspect(stream)
        inspect_zip(bundle / 'session-role.pyz')
        with tarfile.open(standalone, 'r|gz') as archive:
            for member in archive:
                if member.isfile():
                    with archive.extractfile(member) as stream:
                        inspect(stream)

        expected = set(re.findall(r'--hash=sha256:([0-9a-f]{64})', lock.read_text()))
        found = set()
        for wheel in sorted(wheels.glob('*.whl')):
            digest = sha(wheel)
            require(digest in expected and digest not in found)
            found.add(digest)
            inspect_zip(wheel)
            tags = wheel.stem.rsplit('-', 1)[-1].split('.')
            floors = []
            aliases = {'manylinux1': (2, 5), 'manylinux2010': (2, 12), 'manylinux2014': (2, 17)}
            for tag in tags:
                if tag in ('any', 'linux_' + machine):
                    floors.append((0,))
                elif tag.endswith('_' + machine):
                    tag = tag.removesuffix('_' + machine)
                    if tag in aliases:
                        floors.append(aliases[tag])
                    elif parsed := re.fullmatch(r'manylinux_(\d+)_(\d+)', tag):
                        floors.append(tuple(map(int, parsed.groups())))
            require(floors)
            versions.append(min(floors))
        require(expected and found == expected)
    return '.'.join(map(str, max(versions)))
