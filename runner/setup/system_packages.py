"""Native package commands for ConsoleCrypt installation on Linux."""
import os
import subprocess
from pathlib import Path

# Only these locally selected package names enter a package-manager command.
_PACKAGE_NAMES = {
    'apt': {'python_venv': 'python3-venv', 'ssh': 'openssh-client', 'systemd_nss': 'libnss-systemd', 'dbus': 'dbus'},
    'apt-rpm': {'python_venv': 'python3-base', 'ssh': 'openssh-clients', 'systemd_nss': 'libnss-systemd', 'dbus': 'dbus'},
    'dnf': {'python_venv': 'python3-libs', 'ssh': 'openssh-clients', 'systemd_nss': 'systemd-libs', 'dbus': 'dbus-broker'},
    'yum': {'python_venv': 'python3-libs', 'ssh': 'openssh-clients', 'systemd_nss': 'systemd-libs', 'dbus': 'dbus'},
    'pacman': {'python_venv': 'python', 'ssh': 'openssh', 'systemd_nss': 'systemd-libs', 'dbus': 'dbus'},
}
_PACKAGES = {name: dict(values, bwrap='bubblewrap', git='git', certificates='ca-certificates', controller='ansible-core')
             for name, values in _PACKAGE_NAMES.items()}


def package_manager():
    if os.access('/usr/bin/apt-get', os.X_OK):
        if Path('/etc/altlinux-release').is_file():
            return 'apt-rpm'
        return 'apt'
    for name in ('dnf', 'yum', 'pacman'):
        if os.access('/usr/bin/' + name, os.X_OK):
            return name
    return None


def has_systemd_nss():
    # nss-systemd synthesizes root even when a dynamic identity is not live.
    # A minimal Ubuntu/Debian install can have systemd-run without this module.
    try:
        return subprocess.run(['/usr/bin/getent', '-s', 'systemd', 'passwd', 'root'],
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=5,
                              env={'PATH': '/usr/bin:/bin'}).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def package_commands(manager, packages):
    if manager == 'apt-rpm':
        # apt-rpm may upgrade an installed argument and its dependencies,
        # including a running systemd. Ask only for RPMs that are absent.
        packages = [name for name in packages if subprocess.run(
            ['/usr/bin/rpm', '-q', '--quiet', name], stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15,
        ).returncode != 0]
    if not packages:
        return []
    if manager == 'apt':
        apt = ['/usr/bin/apt-get', '-o', 'DPkg::Lock::Timeout=120']
        return [apt + ['update'], apt + ['-y', '--no-install-recommends', 'install'] + packages]
    if manager == 'apt-rpm':
        return [['/usr/bin/apt-get', 'update'], ['/usr/bin/apt-get', '-y', 'install'] + packages]
    if manager == 'dnf':
        return [['/usr/bin/dnf', '-y', '--setopt=gpgcheck=1', '--setopt=install_weak_deps=False', 'install'] + packages]
    if manager == 'yum':
        return [['/usr/bin/yum', '-y', '--setopt=gpgcheck=1', 'install'] + packages]
    if manager == 'pacman':
        # Use the installed package database. Refreshing alone can produce a
        # partial upgrade on rolling releases.
        return [['/usr/bin/pacman', '-S', '--needed', '--noconfirm'] + packages]
    raise ValueError('unsupported_package_manager')
