"""Enable Noble's packaged bubblewrap policy only after the administrator opts in."""
import hashlib
import fcntl
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys


_BWRAP_PROFILE = 'bwrap-userns-restrict'
_BWRAP_PROFILE_SHA = '11d39094f044f0cda0febb3ad517b830301da6b2ce929664af09ee9e4dd264f9'


def bwrap_usable():
    # A probe as root succeeds even when the Runner would be denied.
    credentials = {'user': 65534, 'group': 65534, 'extra_groups': []} if os.geteuid() == 0 else {}
    try:
        return subprocess.run(
            ['/usr/bin/bwrap', '--unshare-all', '--die-with-parent', '--ro-bind', '/', '/',
             '--', '/usr/bin/true'], cwd='/', env={'PATH': '/usr/bin:/bin'},
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            timeout=8, **credentials).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def activate_ubuntu_bwrap():
    if os.geteuid() != 0:
        raise ValueError('apparmor_profile_requires_admin')
    if bwrap_usable():
        return
    release = platform.freedesktop_os_release()
    if release.get('ID') != 'ubuntu' or release.get('VERSION_ID') != '24.04':
        raise ValueError('namespaces_apparmor')
    config = Path('/etc/apparmor.d')
    try:
        fd = os.open(config, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            if not bwrap_usable():
                _activate_packaged_bwrap(config)
        finally:
            os.close(fd)
    except OSError:
        raise ValueError('apparmor_profile_conflict') from None


def _activate_packaged_bwrap(config):
    source = Path('/usr/share/apparmor/extra-profiles') / _BWRAP_PROFILE
    dest = config / _BWRAP_PROFILE
    created = None
    try:
        # Refuse local overrides, disabled or complain-mode entries, and any
        # pre-existing attachment. Let the administrator maintain their policy.
        for directory in ('disable', 'force-complain', 'local'):
            if any(os.path.lexists(config / directory / name) for name in
                   (_BWRAP_PROFILE, 'bwrap', 'unpriv_bwrap')):
                raise ValueError('apparmor_profile_conflict')
        for directory in (config, source.parent):
            info = directory.lstat()
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
                raise ValueError('apparmor_profile_conflict')
        info = source.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022
                or info.st_size > 32768 or hashlib.sha256(source.read_bytes()).hexdigest() != _BWRAP_PROFILE_SHA):
            raise ValueError('apparmor_profile_conflict')
        loaded = Path('/sys/kernel/security/apparmor/profiles').read_text().splitlines()
        if any(line.startswith(('bwrap (', 'unpriv_bwrap (')) for line in loaded):
            raise ValueError('apparmor_profile_conflict')
        if os.path.lexists(dest):
            if not dest.is_symlink() or dest.readlink() != source:
                raise ValueError('apparmor_profile_conflict')
        else:
            dest.symlink_to(source)
            created = dest.lstat()
        subprocess.run(['/usr/sbin/apparmor_parser', '--add', str(dest)], check=True,
                       env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin'}, cwd='/', stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    except (OSError, subprocess.SubprocessError, ValueError):
        if created is not None and os.path.lexists(dest) and os.path.samestat(created, dest.lstat()):
            dest.unlink()
        raise ValueError('apparmor_profile_conflict') from None
    if not bwrap_usable():
        raise ValueError('namespaces_apparmor')


if __name__ == '__main__' and sys.argv[1:] == ['--activate-ubuntu-bwrap']:
    try:
        activate_ubuntu_bwrap()
    except ValueError as error:
        sys.exit(str(error))
