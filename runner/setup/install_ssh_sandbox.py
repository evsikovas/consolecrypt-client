"""Install the private Debian sandbox binary shipped with ConsoleCrypt."""
import fcntl
import gzip
import tempfile

ARCHIVE_SHA256 = '5989d2ce4d73eb1b409080a9f255069f1346943c94491d999bd57d527446c848'


def install_sandbox(archive):
    if os.getuid() != 0 or os.geteuid() != 0 or not debian_managed_sandbox():
        return
    if len(archive) > 65536 or hashlib.sha256(archive).hexdigest() != ARCHIVE_SHA256:
        raise ValueError('invalid_package')
    binary = gzip.decompress(archive)
    if len(binary) != 98328 or hashlib.sha256(binary).hexdigest() != BWRAP_SHA256:
        raise ValueError('invalid_package')
    for path in (Path('/opt'), BWRAP_DIRECTORY.parent, BWRAP_DIRECTORY):
        if path != Path('/opt'):
            try:
                path.mkdir(mode=0o755)
            except FileExistsError:
                pass
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError('sandbox_binary_conflict')
    fd = os.open(BWRAP_DIRECTORY, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        if not checked_sandbox_binary():
            tmp = tempfile.NamedTemporaryFile(dir=BWRAP_DIRECTORY, delete=False)
            try:
                with tmp:
                    tmp.write(binary)
                    tmp.flush()
                    os.fchmod(tmp.fileno(), 0o555)
                    os.fsync(tmp.fileno())
                os.link(tmp.name, BWRAP_FILE, follow_symlinks=False)
            finally:
                os.unlink(tmp.name)
            os.fsync(fd)
        if not checked_sandbox_binary():
            raise ValueError('sandbox_binary_conflict')
    finally:
        os.close(fd)


try:
    os.umask(0o022)
    install_sandbox(sys.stdin.buffer.read(ARCHIVE_LENGTH))
    print('{"ok":true}')
except (OSError, ValueError):
    print('{"ok":false,"error":"sandbox_binary_conflict"}')
    sys.exit(1)
