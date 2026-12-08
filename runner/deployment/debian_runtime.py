"""Prepare the architecture-specific service runtime at its pinned prefix."""
import fcntl
import hashlib
import os
from pathlib import Path
import platform
import pwd
import stat
import subprocess
import sys
import tempfile


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


TARGET_LOCKS = {
    ('ubuntu', '24.04', 'aarch64'): 'd7ec256a496a7cc1d3645a5d1da29950af952fe2cd1004f1a62ed2a769c73772',
    ('debian', '13', 'x86_64'): '6500988cb975909cf023421f62f74ab075f696b70b0feac481788cf05d934bb0',
    ('ubuntu', '24.04', 'x86_64'): '8115cf5d1fc41cd6cff80e927ab5f0bb81d2ab76f5e41889ff643ac009c4ebcd',
}


def prepare(lock):
    require(os.getuid() == os.geteuid() == 0, 'root installation required')
    release = platform.freedesktop_os_release()
    target = release['ID'], release['VERSION_ID'], platform.machine()
    require(target in TARGET_LOCKS, 'unsupported service runtime')
    require(Path('/run/systemd/system').is_dir(), 'systemd is required')
    try:
        account = pwd.getpwnam('cc-bg-runner')
    except KeyError:
        pass
    else:
        dynamic = subprocess.run(['/usr/bin/getent', '-s', 'systemd', 'passwd', 'cc-bg-runner'],
                                 capture_output=True, text=True, check=True).stdout.split(':')
        require(account.pw_uid != 0 and account.pw_gecos == 'Dynamic User'
                and int(dynamic[2]) == account.pw_uid, 'conflicting Runner account')
    lock = lock.replace(b'\r\n', b'\n').rstrip(b'\n') + b'\n'
    require(hashlib.sha256(lock).hexdigest() == TARGET_LOCKS[target], 'unexpected service dependency lock')
    root = Path('/opt')
    parent = root.lstat()
    require(stat.S_ISDIR(parent.st_mode) and parent.st_uid == 0 and not parent.st_mode & 0o022,
            'unsafe runtime parent')
    fd = os.open(root / '.cc-runtime-install.lock',
                 os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    with os.fdopen(fd, 'rb+') as guard:
        info = os.fstat(guard.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and info.st_nlink == 1
                and stat.S_IMODE(info.st_mode) == 0o600, 'unsafe installation lock')
        fcntl.flock(guard, fcntl.LOCK_EX)
        prefix = root / 'cc-runtime'
        if os.path.lexists(prefix):
            info = prefix.lstat()
            require(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022,
                    'existing runtime requires review')
            # The actual probe runs without privileges, including for an existing runtime.
            if not (prefix / '.cc-installing').exists():
                return
        else:
            prefix.mkdir(mode=0o755)
            (prefix / '.cc-installing').touch(mode=0o600, exist_ok=False)
        marker = (prefix / '.cc-installing').lstat()
        require(stat.S_ISREG(marker.st_mode) and marker.st_uid == 0 and marker.st_nlink == 1
                and stat.S_IMODE(marker.st_mode) == 0o600, 'invalid installation marker')
        env = {'PATH': '/usr/bin:/bin', 'HOME': '/root', 'LANG': 'C.UTF-8',
               'DEBIAN_FRONTEND': 'noninteractive'}
        # All files in this resumable venv must belong to root before running pip.
        for directory, dirs, files in os.walk(prefix, followlinks=False):
            for name in dirs + files:
                path = Path(directory) / name
                st = path.lstat()
                require(st.st_uid == 0, 'foreign runtime entry')
                if stat.S_ISLNK(st.st_mode):
                    destination = path.resolve(strict=True)
                    require(destination.is_relative_to(prefix) or destination == Path('/usr/bin/python3').resolve(),
                            'foreign runtime link')
                else:
                    require((stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode)) and not st.st_mode & 0o022,
                            'unsafe runtime entry')
        subprocess.run(['/usr/bin/python3', '-I', '-m', 'venv', str(prefix)], env=env, check=True)
        with tempfile.NamedTemporaryFile() as requirements:
            requirements.write(lock)
            requirements.flush()
            python = str(prefix / 'bin/python')
            pip = [python, '-I', '-m', 'pip', '--isolated', '--disable-pip-version-check']
            subprocess.run([*pip, 'install', '--no-input', '--no-deps', '--only-binary=:all:',
                            '--index-url', 'https://pypi.org/simple', '--require-hashes',
                            '-r', requirements.name], env=env, check=True)
            if target[0] == 'debian':
                subprocess.run([*pip, 'uninstall', '-y', 'pip'], env=env, check=True)
            else:
                # The distro seed varies between Ubuntu updates. Pin the final
                # wheel whose files are included in the managed runtime receipt.
                requirements.seek(0)
                requirements.truncate()
                requirements.write(b'pip==24.0 --hash=sha256:ba0d021a166865d2265246961bec0152'
                                   b'ff124de910c5cc39f1156ce3fa7c69dc\n')
                requirements.flush()
                subprocess.run([*pip, 'install', '--no-input', '--no-deps', '--only-binary=:all:',
                                '--force-reinstall', '--index-url', 'https://pypi.org/simple',
                                '--require-hashes', '-r', requirements.name], env=env, check=True)
        (prefix / '.cc-installing').unlink()


if __name__ == '__main__':
    os.umask(0o022)
    prepare(sys.stdin.buffer.read(65536))
