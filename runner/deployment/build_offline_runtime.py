#!/usr/bin/env python3
"""Build the GNU 2.17 runtime at its final prefix in a disposable Linux image."""
import argparse
import gzip
import json
import os
from pathlib import Path
import platform
import shutil
import stat
import subprocess
import tarfile
import tempfile

from portable_runtime import digest, extract_python, require


LOCK = 'cb92537a932a92c0be3eef7d6d546c8aa748b77e16e18f0c845d0fdcf6675f89'
PREFIX = Path('/opt/cc-runtime')


def archive_runtime(prefix, output):
    """Include the exact installed tree, excluding interpreter bytecode caches."""
    with output.open('xb') as raw, gzip.GzipFile(
        filename='', mode='wb', fileobj=raw, mtime=0, compresslevel=6
    ) as compressed, tarfile.open(fileobj=compressed, mode='w|', format=tarfile.GNU_FORMAT) as archive:
        for path in [prefix, *sorted(prefix.rglob('*'))]:
            relative = path.relative_to(prefix)
            if '__pycache__' in relative.parts or relative.suffix in ('.pyc', '.pyo'):
                continue
            attrs = path.lstat()
            name = Path('python') / relative
            item = tarfile.TarInfo(name.as_posix())
            item.mode = stat.S_IMODE(attrs.st_mode)
            if stat.S_ISLNK(attrs.st_mode):
                item.type = tarfile.SYMTYPE
                item.linkname = os.readlink(path)
                require(not os.path.isabs(item.linkname) and prefix in path.resolve(strict=True).parents)
            elif stat.S_ISDIR(attrs.st_mode):
                item.type = tarfile.DIRTYPE
            else:
                require(stat.S_ISREG(attrs.st_mode) and not attrs.st_mode & 0o022)
                item.size = attrs.st_size
                with path.open('rb') as stream:
                    archive.addfile(item, stream)
                continue
            archive.addfile(item)


def runtime_lock(helper, lock):
    """Project the same package versions onto the wheel hashes used in this kit."""
    env = helper / 'consolecrypt_runner/environments/linux-x86_64-py313.json'
    data = json.loads(env.read_bytes())
    require(data['lock_sha256'] == '6500988cb975909cf023421f62f74ab075f696b70b0feac481788cf05d934bb0')
    require(digest(lock) == LOCK)
    data['lock_sha256'] = LOCK
    env.unlink()
    env.write_bytes((json.dumps(data, indent=2) + '\n').encode())


def build(standalone, wheels, lock, helper, output):
    # Several installed console scripts include this exact prefix in their RECORD.
    require(platform.machine() == 'x86_64' and not PREFIX.exists() and not output.exists())
    require(digest(lock) == LOCK)
    os.umask(0o022)
    with tempfile.TemporaryDirectory(dir=PREFIX.parent) as temp:
        prefix = extract_python(standalone, Path(temp))
        prefix.rename(PREFIX)
    command = [str(PREFIX / 'bin/python'), '-B', '-I', '-m', 'pip', '--isolated', '--disable-pip-version-check']
    environment = {'PATH': '/usr/bin:/bin', 'HOME': '/root', 'LANG': 'C.UTF-8'}
    subprocess.run([*command, 'install', '--no-index', '--no-input', '--no-deps', '--only-binary=:all:',
                    '--require-hashes', '--find-links', str(wheels), '-r', str(lock)], env=environment, check=True)
    subprocess.run([*command, 'uninstall', '-y', 'pip'], env=environment, check=True)
    with tempfile.TemporaryDirectory() as temp:
        probe_dir = Path(temp) / 'runner'
        shutil.copytree(helper, probe_dir)
        runtime_lock(probe_dir, lock)
        code = ('import sys,json; sys.path.insert(0,sys.argv[1]); from consolecrypt_runner.probe import probe; '
                'p=probe(); assert p["dependencies_ready"]; '
                'print(json.dumps({key:p[key] for key in ("system","machine","python","helper_digest",'
                '"dependency_lock","dependency_files_digest","environment_digest")}))')
        pin = json.loads(subprocess.check_output([str(PREFIX / 'bin/python'), '-B', '-I', '-c', code, str(probe_dir)],
                                                 env=environment))
    require(pin['dependency_lock'] == LOCK)
    archive_runtime(PREFIX, output)
    pin['archive_sha256'] = digest(output)
    return pin


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ('standalone', 'wheels', 'lock', 'helper', 'output'):
        parser.add_argument('--' + arg, required=True, type=Path)
    args = parser.parse_args()
    print(json.dumps(build(args.standalone, args.wheels, args.lock, args.helper, args.output), indent=2))
