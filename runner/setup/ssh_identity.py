"""Launch a root SSH Runner in a transient systemd unit with persistent private state."""
import base64
import json
import os
import pwd
import subprocess
import sys
import threading
import hashlib
import platform
import stat
from pathlib import Path
from typing import NamedTuple

RUNNER_USER = 'cc-ansible-runner'
STATE_NAME = 'consolecrypt-ssh-runner'
RUNNER_HOME = '/var/lib/private/' + STATE_NAME

class SandboxBinary(NamedTuple):
    digest: str
    size: int
    archive_digest: str

    @property
    def file(self):
        return Path('/opt/consolecrypt-ssh-runner') / self.digest / 'bwrap'


DEBIAN_SANDBOX = SandboxBinary('2d280a3c7d37e535a449ac2212f378582e8596248b43c403b02c1d1955dbc087',
                               98328, '5989d2ce4d73eb1b409080a9f255069f1346943c94491d999bd57d527446c848')
DEBIAN_ARM_SANDBOX = SandboxBinary('37705d55d93654a0f3d9ea08d56a5e3f306bb10a54dadb8ef984a4881db21970',
                                   149032, 'dbf2576173ffdabb0053da5b199aad1f12a25d828c82180fec8aa919d3b09138')
EL9_SANDBOX = SandboxBinary('5e04422f2099f9ef98679996d60a16552afac738c3db2a1c6afd056c680be1dd',
                            95328, '30af8e107615750dbd3adf67155f574af721776ee0519d75bdfcaf0f186546ca')


def enterprise_linux9_x64():
    if sys.platform != 'linux' or platform.machine() != 'x86_64':
        return False
    # Enterprise Linux 9 still uses Python 3.9 for /usr/bin/python3.
    # Its stdlib lacks freedesktop_os_release(). Check the GNU ABI and
    # the system binary's supported mount options instead.
    try:
        libc = os.confstr('CS_GNU_LIBC_VERSION')
    except (OSError, ValueError):
        libc = None
    return libc == 'glibc 2.34' and os.path.isfile('/etc/redhat-release')


def el9_python_packages():
    if not enterprise_linux9_x64() or not os.access('/usr/bin/dnf', os.X_OK):
        return []
    if any(os.access('/usr/bin/python' + v, os.X_OK) for v in ('3.12', '3.13', '3.14')):
        return []
    return ['python3.12', 'python3.12-pip']


def managed_sandbox_binary():
    machine = platform.machine()
    if sys.platform != 'linux' or machine not in ('x86_64', 'aarch64') or sys.maxsize <= 2**32:
        return None
    if enterprise_linux9_x64():
        try:
            help_text = subprocess.run(['/usr/bin/bwrap', '--help'], capture_output=True,
                cwd='/', env={'PATH': '/usr/bin:/bin'}, stdin=subprocess.DEVNULL, timeout=3, check=True)
        except FileNotFoundError:
            return EL9_SANDBOX
        if b'--size ' not in help_text.stdout:
            return EL9_SANDBOX
        return None
    try:
        release = platform.freedesktop_os_release()
    except (OSError, AttributeError):
        return None
    if release.get('VERSION_ID') == '13':
        if machine == 'aarch64' and release.get('ID') in ('debian', 'raspbian'):
            return DEBIAN_ARM_SANDBOX
        if machine == 'x86_64' and release.get('ID') == 'debian':
            return DEBIAN_SANDBOX
    return None


def checked_sandbox_binary(variant):
    file = variant.file
    if not os.path.lexists(file):
        return False
    for path in (Path('/opt'), file.parent.parent, file.parent):
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError('sandbox_binary_conflict')
    with os.fdopen(os.open(file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as binary:
        info = os.fstat(binary.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != 0
                or stat.S_IMODE(info.st_mode) != 0o555 or info.st_size != variant.size
                or hashlib.sha256(binary.read(variant.size + 1)).hexdigest() != variant.digest):
            raise ValueError('sandbox_binary_conflict')
    return True


def check_dynamic_support():
    if not os.path.isdir('/run/systemd/system') or not os.access('/usr/bin/systemd-run', os.X_OK):
        raise ValueError('runner_systemd_required')
    try:
        account = pwd.getpwnam(RUNNER_USER)
    except KeyError:
        return
    # Another helper can have a live dynamic identity. Never adopt a static account.
    if account.pw_uid == 0 or account.pw_gecos != 'Dynamic User':
        raise ValueError('runner_identity_conflict')


def launch_managed(argv):
    check_dynamic_support()
    backing = RUNNER_HOME if os.path.isdir(RUNNER_HOME) else '/var/lib'
    if os.statvfs(backing).f_flag & os.ST_NOEXEC:
        raise ValueError('executable_home_required')
    # systemd expands dollar-prefixed words in ExecStart. Keep every caller path
    # and interpreter argument literal, even on versions before --expand-environment.
    payload = base64.b64encode(json.dumps(argv).encode()).decode('ascii')
    bootstrap = ("import os,sys,json,base64,pwd;"
                 "u=pwd.getpwuid(os.getuid());"
                 "valid=os.getuid()!=0 and u.pw_name=='cc-ansible-runner' and u.pw_gecos=='Dynamic User';"
                 "valid or sys.exit(77);"
                 "args=json.loads(base64.b64decode(sys.argv[1]));os.execv(args[0],args)")
    command = ['/usr/bin/systemd-run', '--quiet', '--collect', '--wait', '--pipe',
             '--service-type=exec', '-p', 'DynamicUser=yes', '-p', 'User=' + RUNNER_USER,
             '-p', 'StateDirectory=' + STATE_NAME, '-p', 'StateDirectoryMode=0700',
             '-p', 'ExecPaths=' + RUNNER_HOME,
             '-p', 'WorkingDirectory=' + RUNNER_HOME, '-p', 'UMask=0077',
             '--setenv=HOME=' + RUNNER_HOME]
    variant = managed_sandbox_binary()
    if variant and checked_sandbox_binary(variant):
        command.append('--property=BindReadOnlyPaths=' + str(variant.file) + ':/usr/bin/bwrap')
    command.extend(['--', '/usr/bin/python3', '-I', '-S', '-c', bootstrap, payload])
    relay_pipes(command)


def relay_pipes(command):
    # sshd can supply sockets for standard I/O. Only pass anonymous pipes
    # across the service manager's IPC boundary, including under SELinux.
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as child:
        def relay(source, destination, close=None):
            try:
                while block := os.read(source, 32768):
                    view = memoryview(block)
                    while view:
                        view = view[os.write(destination, view):]
            except OSError:
                pass
            finally:
                if close:
                    close()

        stdin_thread = threading.Thread(target=relay, args=(0, child.stdin.fileno(), child.stdin.close),
                                       daemon=True)
        output = [threading.Thread(target=relay, args=(stream.fileno(), fd))
                  for stream, fd in ((child.stdout, 1), (child.stderr, 2))]
        for thread in [*output, stdin_thread]:
            thread.start()
        code = child.wait()
        for thread in output:
            thread.join()
    sys.exit(code if code >= 0 else 128 - code)
