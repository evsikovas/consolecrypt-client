"""Install the reviewed private sandbox for the root SSH worker's unit."""
import fcntl
import gzip
import tempfile

def prepare_el9_python():
    packages = el9_python_packages() if os.getuid() == 0 and os.geteuid() == 0 else []
    if packages:
        # The next SSH exec runs the bundled setup with the new interpreter.
        # Keep the distribution's /usr/bin/python3 and system tools intact.
        try:
            subprocess.run(['/usr/bin/dnf', '-y', '--setopt=gpgcheck=1', '--setopt=install_weak_deps=False',
                            'install', *packages], env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'HOME': '/root'},
                           cwd='/', stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=180, check=True)
        except (OSError, subprocess.SubprocessError):
            print('{"ok":false,"error":"system_package_install_failed"}')
            sys.exit(1)


def install_sandbox(debian, el9, debian_arm):
    if os.getuid() != 0 or os.geteuid() != 0:
        return
    variant = managed_sandbox_binary()
    if variant is None:
        return
    archive = {DEBIAN_SANDBOX: debian, EL9_SANDBOX: el9, DEBIAN_ARM_SANDBOX: debian_arm}[variant]
    if len(archive) > 65536 or hashlib.sha256(archive).hexdigest() != variant.archive_digest:
        raise ValueError('invalid_package')
    binary = gzip.decompress(archive)
    if len(binary) != variant.size or hashlib.sha256(binary).hexdigest() != variant.digest:
        raise ValueError('invalid_package')
    directory = variant.file.parent
    for path in (Path('/opt'), directory.parent, directory):
        if path != Path('/opt'):
            try:
                path.mkdir(mode=0o755)
            except FileExistsError:
                pass
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError('sandbox_binary_conflict')
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        if not checked_sandbox_binary(variant):
            tmp = tempfile.NamedTemporaryFile(dir=directory, delete=False)
            try:
                with tmp:
                    tmp.write(binary)
                    tmp.flush()
                    os.fchmod(tmp.fileno(), 0o555)
                    os.fsync(tmp.fileno())
                os.link(tmp.name, variant.file, follow_symlinks=False)
            finally:
                os.unlink(tmp.name)
            os.fsync(fd)
        if not checked_sandbox_binary(variant):
            raise ValueError('sandbox_binary_conflict')
    finally:
        os.close(fd)


try:
    os.umask(0o022)
    install_sandbox(sys.stdin.buffer.read(DEBIAN_LENGTH), sys.stdin.buffer.read(EL9_LENGTH),
                    sys.stdin.buffer.read(DEBIAN_ARM_LENGTH))
    prepare_el9_python()
    print('{"ok":true}')
except (OSError, ValueError, subprocess.SubprocessError):
    print('{"ok":false,"error":"sandbox_binary_conflict"}')
    sys.exit(1)
