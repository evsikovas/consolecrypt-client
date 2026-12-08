"""Install the pinned CPython and wheel set into Runner's reviewed prefix."""
import hashlib
import os
from pathlib import Path
import platform
import runpy
import shutil
import ssl
import stat
import subprocess
import sys
import tarfile
import tempfile

# python-build-standalone 20261124, cpython-3.13.18, install_only_stripped.
ARCHIVES = {
    'x86_64': 'b56ceb4fc1d8f0c49b7bd4dc91cd176bad7b86a88b9fc509bae6b10b3ee36692',
    'aarch64': '300d388cef58ff23f101e1a41512dc51db9adae136b138c61af9ae1b1d9703a7',
}
LOCKS = {
    'x86_64': '6500988cb975909cf023421f62f74ab075f696b70b0feac481788cf05d934bb0',
    'aarch64': 'a81798d292b0b411672c1a5f485d5021f44b99a5efd570a7e4fa128d26aa2297',
}


def require(condition):
    if not condition:
        raise ValueError('incompatible portable runtime')


def digest(path):
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def extract_python(archive, stage):
    """Unpack the authenticated interpreter into a fresh private directory."""
    require(digest(archive) == ARCHIVES.get(platform.machine()))
    links = []
    with tarfile.open(str(archive), 'r:gz') as package:
        seen = set()
        total = 0
        for item in package:
            path = Path(item.name)
            total += item.size
            require(path.parts and path.parts[0] == 'python' and '..' not in path.parts
                    and path not in seen and len(seen) < 12000 and total <= 200 * 1024**2)
            seen.add(path)
            dest = stage / path
            if item.isdir():
                dest.mkdir(mode=0o755, parents=True, exist_ok=True)
            elif item.isfile():
                dest.parent.mkdir(parents=True, exist_ok=True)
                with package.extractfile(item) as source, dest.open('xb') as out:
                    shutil.copyfileobj(source, out)
                dest.chmod(0o755 if item.mode & 0o111 else 0o644)
            else:
                require(item.issym() and not os.path.isabs(item.linkname))
                dest.parent.mkdir(parents=True, exist_ok=True)
                links.append((dest, item.linkname))
        require(bool(seen))
    # No archive-controlled link can redirect a file write. Only create links
    # whose resolved target already exists inside this interpreter.
    prefix = stage / 'python'
    for dest, target in links:
        dest.symlink_to(target)
    for dest, _ in links:
        require(prefix in dest.resolve().parents)
    return prefix


def prepare(directory):
    import fcntl

    machine = platform.machine()
    require(os.geteuid() == os.getuid() == 0 and machine in ARCHIVES)
    archive = directory / 'python-standalone.tar.gz'
    lock = directory / ('requirements-linux-{}-py313.lock'.format(machine))
    require(digest(archive) == ARCHIVES[machine] and digest(lock) == LOCKS[machine])
    required = {'bwrap': '/usr/bin/bwrap', 'ssh': '/usr/bin/ssh', 'dbus': '/usr/lib/systemd/system/dbus.socket'}
    missing = [key for key, path in required.items() if not Path(path).exists()]
    native = runpy.run_path(str(directory / 'system_packages.py'))
    if not native['has_systemd_nss']():
        missing.append('systemd_nss')
    if not ssl.create_default_context().cert_store_stats()['x509_ca']:
        missing.append('certificates')
    if missing:
        manager = native['package_manager']()
        require(manager)
        names = native['_PACKAGES'][manager]
        packages = [names[key] for key in missing]
        for argv in native['package_commands'](manager, packages):
            subprocess.run(argv, env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'HOME': '/root',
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
                extracted = extract_python(archive, stage)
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
