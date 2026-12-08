"""Install the pinned CPython and wheel set into Runner's reviewed prefix."""
import fcntl
import hashlib
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys
import tarfile
import tempfile

# python-build-standalone 20261124, cpython-3.13.18, install_only_stripped.
ARCHIVES = {'x86_64': 'b56ceb4fc1d8f0c49b7bd4dc91cd176bad7b86a88b9fc509bae6b10b3ee36692'}
LOCKS = {'x86_64': '6500988cb975909cf023421f62f74ab075f696b70b0feac481788cf05d934bb0'}


def require(condition):
    if not condition:
        raise ValueError('incompatible portable runtime')


def digest(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def prepare(directory):
    machine = platform.machine()
    require(os.geteuid() == os.getuid() == 0 and machine in ARCHIVES)
    archive = directory / 'python-standalone.tar.gz'
    lock = directory / f'requirements-linux-{machine}-py313.lock'
    require(digest(archive) == ARCHIVES[machine] and digest(lock) == LOCKS[machine])
    required = ('/usr/bin/bwrap', '/usr/bin/ssh', '/usr/lib/systemd/system/dbus.socket')
    if not all(Path(path).exists() for path in required):
        if Path('/usr/bin/dnf').is_file():
            packages = ['/usr/bin/dnf', '-y', 'install', 'bubblewrap', 'openssh-clients',
                        'dbus-broker', 'ca-certificates', 'systemd-libs']
        elif Path('/usr/bin/apt-get').is_file():
            packages = ['/usr/bin/apt-get', '-o', 'DPkg::Lock::Timeout=120', '-y', '--no-install-recommends',
                        'install', 'bubblewrap', 'openssh-client', 'dbus', 'ca-certificates', 'libnss-systemd']
        else:
            raise ValueError('install bubblewrap, OpenSSH client and a system D-Bus provider')
        subprocess.run(packages, env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'HOME': '/root',
                                     'DEBIAN_FRONTEND': 'noninteractive'}, check=True, timeout=600)
    root = Path('/opt')
    prefix = root / 'cc-runtime'
    guard = root.lstat()
    require(stat.S_ISDIR(guard.st_mode) and guard.st_uid == 0 and not guard.st_mode & 0o022)
    fd = os.open(root / '.cc-runtime-install.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'rb+') as guard:
        info = os.fstat(guard.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and info.st_nlink == 1
                and stat.S_IMODE(info.st_mode) == 0o600)
        fcntl.flock(guard, fcntl.LOCK_EX)
        marker = prefix / '.cc-portable-installing'
        if os.path.lexists(prefix):
            st = prefix.lstat()
            require(stat.S_ISDIR(st.st_mode) and st.st_uid == 0 and not st.st_mode & 0o022)
            if not os.path.lexists(marker):
                # The actual service preflight checks an existing runtime as DynamicUser.
                return
        else:
            with tempfile.TemporaryDirectory(prefix='.cc-portable-', dir=root) as temp:
                stage = Path(temp)
                with tarfile.open(archive, 'r:gz') as package:
                    members = package.getmembers()
                    require(1 <= len(members) <= 12000 and sum(item.size for item in members) <= 200 * 1024**2)
                    for item in members:
                        parts = Path(item.name).parts
                        require(parts and parts[0] == 'python' and '..' not in parts
                                and (item.isfile() or item.isdir() or item.issym()))
                    package.extractall(stage, members=members, filter='data')
                extracted = stage / 'python'
                (extracted / marker.name).write_text(ARCHIVES[machine], encoding='ascii')
                (extracted / marker.name).chmod(0o600)
                extracted.chmod(0o755)
                extracted.rename(prefix)
        st = marker.lstat()
        require(stat.S_ISREG(st.st_mode) and st.st_uid == 0 and st.st_nlink == 1
                and stat.S_IMODE(st.st_mode) == 0o600 and marker.read_text() == ARCHIVES[machine])
        for directory_name, dirs, files in os.walk(prefix, followlinks=False):
            for name in dirs + files:
                path = Path(directory_name) / name
                st = path.lstat()
                require(st.st_uid == 0)
                if stat.S_ISLNK(st.st_mode):
                    require(path.resolve().is_relative_to(prefix))
                else:
                    require((stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode)) and not st.st_mode & 0o022)
        python = str(prefix / 'bin/python')
        env = {'PATH': '/usr/bin:/bin', 'HOME': '/root', 'LANG': 'C.UTF-8'}
        # A previous invocation can have finished uninstalling pip immediately
        # before its marker was removed. Hash checks in preflight still apply.
        has_pip = subprocess.run([python, '-I', '-c', 'import pip'], env=env, capture_output=True)
        if has_pip.returncode == 0:
            pip = [python, '-I', '-m', 'pip', '--isolated', '--disable-pip-version-check']
            subprocess.run([*pip, 'install', '--no-input', '--no-deps', '--only-binary=:all:',
                            '--index-url', 'https://pypi.org/simple', '--require-hashes', '-r', str(lock)],
                           env=env, check=True)
            subprocess.run([*pip, 'uninstall', '-y', 'pip'], env=env, check=True)
        marker.unlink()


if __name__ == '__main__':
    os.umask(0o022)
    prepare(Path(__file__).absolute().parent)
