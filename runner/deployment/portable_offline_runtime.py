"""Install the sealed offline runtime shipped with GNU compatibility kit v3."""
import fcntl
import hashlib
import os
from pathlib import Path, PurePosixPath
import platform
import shutil
import stat
import tarfile
import tempfile


ARCHIVE = '52df1baaa85836017a1492d88907f9d0595811eff250cfd329d346d09beb4897'
LOCK = 'cb92537a932a92c0be3eef7d6d546c8aa748b77e16e18f0c845d0fdcf6675f89'
MARKER = '.cc-portable-runtime.sha256'


def require(condition):
    if not condition:
        raise ValueError('incompatible portable runtime')


def sha(stream):
    result = hashlib.sha256()
    for data in iter(lambda: stream.read(1024 * 1024), b''):
        result.update(data)
    return result.hexdigest()


def inspect_archive(archive, prefix, write):
    seen = set()
    links = []
    total = 0
    with archive.open('rb') as signed:
        require(sha(signed) == ARCHIVE)
        signed.seek(0)
        with tarfile.open(fileobj=signed, mode='r|gz') as package:
            for item in package:
                relative = PurePosixPath(item.name)
                total += item.size
                require(relative.parts and relative.parts[0] == 'python' and '..' not in relative.parts
                        and (relative.as_posix() == item.name or item.isdir() and relative.as_posix() + '/' == item.name)
                        and relative not in seen and len(seen) < 16000
                        and total <= 200 * 1024**2 and item.uid == item.gid == 0
                        and (len(relative.parts) == 1 or relative.parent in seen))
                seen.add(relative)
                target = prefix.joinpath(*relative.parts[1:])
                require(not any(p in links for p in relative.parents))
                if item.isdir():
                    require(item.mode == 0o755)
                    if write:
                        target.mkdir(mode=0o755)
                        target.chmod(0o755)
                elif item.isfile():
                    require(item.mode in (0o644, 0o755))
                    with package.extractfile(item) as source:
                        if write:
                            with target.open('xb') as out:
                                shutil.copyfileobj(source, out)
                            target.chmod(item.mode)
                        else:
                            info = target.lstat()
                            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1)
                            with target.open('rb') as installed:
                                require(sha(installed) == sha(source))
                else:
                    require(item.issym() and not os.path.isabs(item.linkname))
                    links.append(relative)
                    if write:
                        target.symlink_to(item.linkname)
                    else:
                        require(target.is_symlink() and os.readlink(target) == item.linkname)
                info = target.lstat()
                require(info.st_uid == info.st_gid == 0 and
                        (item.issym() or stat.S_IMODE(info.st_mode) == item.mode and
                         stat.S_ISDIR(info.st_mode) == item.isdir()))
    require(len(seen) > 10)
    for relative in links:
        require(prefix in prefix.joinpath(*relative.parts[1:]).resolve(strict=True).parents)
    if not write:
        for directory, dirs, files in os.walk(prefix, followlinks=False):
            for name in dirs + files:
                path = Path(directory) / name
                relative = path.relative_to(prefix)
                if PurePosixPath('python') / relative in seen or relative.as_posix() == MARKER:
                    continue
                # The interpreter alone may have cached an existing, signed source
                # file. In particular, never accept injected modules, .pth or links.
                source_name = name.split('.cpython-313', 1)[0] + '.py'
                source = PurePosixPath('python') / relative.parent.parent / source_name
                require(not path.is_symlink() and (name == '__pycache__' and path.is_dir()
                        or relative.parent.name == '__pycache__' and name.endswith('.pyc')
                        and '.cpython-313.' in name and source in seen and path.is_file()))
    return prefix


def extract_python(archive, stage):
    require(platform.machine() == 'x86_64')
    return inspect_archive(archive, stage / 'python', True)


def check_tree(prefix):
    # Even interpreter bytecode caches created after installation must remain root-owned.
    for directory, dirs, files in os.walk(prefix, followlinks=False):
        for name in dirs + files:
            item = Path(directory) / name
            info = item.lstat()
            require(info.st_uid == info.st_gid == 0)
            if stat.S_ISLNK(info.st_mode):
                require(prefix in item.resolve(strict=True).parents)
            else:
                require(not info.st_mode & 0o022 and
                        (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode) and info.st_nlink == 1))


def prepare(directory):
    require(platform.machine() == 'x86_64' and os.getuid() == os.geteuid() == 0)
    lock = directory / 'requirements-linux-x86_64-py313.lock'
    with lock.open('rb') as expected:
        require(sha(expected) == LOCK)
    root = Path('/opt')
    prefix = root / 'cc-runtime'
    for parent in (Path('/'), root):
        info = parent.lstat()
        require(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022)
    archive = directory / 'python-standalone.tar.gz'
    fd = os.open(root / '.cc-runtime-install.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'rb+') as guard:
        info = os.fstat(guard.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == 0
                and stat.S_IMODE(info.st_mode) == 0o600)
        fcntl.flock(guard, fcntl.LOCK_EX)
        if os.path.lexists(prefix):
            info = prefix.lstat()
            require(stat.S_ISDIR(info.st_mode) and info.st_uid == info.st_gid == 0
                    and stat.S_IMODE(info.st_mode) == 0o755)
            marker = prefix / MARKER
            info = marker.lstat()
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == info.st_gid == 0
                    and stat.S_IMODE(info.st_mode) == 0o444 and info.st_size == 64
                    and marker.read_bytes() == ARCHIVE.encode())
            check_tree(prefix)
            inspect_archive(archive, prefix, False)
            return
        with tempfile.TemporaryDirectory(prefix='.cc-offline-', dir=root) as temp:
            extracted = extract_python(archive, Path(temp))
            check_tree(extracted)
            with (extracted / MARKER).open('xb') as marker:
                os.fchmod(marker.fileno(), 0o444)
                marker.write(ARCHIVE.encode())
                marker.flush()
                os.fsync(marker.fileno())
            extracted.rename(prefix)


if __name__ == '__main__':
    os.umask(0o022)
    prepare(Path(__file__).absolute().parent)
