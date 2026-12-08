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

RUNNER_USER = 'cc-ansible-runner'
STATE_NAME = 'consolecrypt-ssh-runner'
RUNNER_HOME = '/var/lib/private/' + STATE_NAME
BWRAP_SHA256 = '2d280a3c7d37e535a449ac2212f378582e8596248b43c403b02c1d1955dbc087'
BWRAP_DIRECTORY = Path('/opt/consolecrypt-ssh-runner') / BWRAP_SHA256
BWRAP_FILE = BWRAP_DIRECTORY / 'bwrap'


def debian_managed_sandbox():
    if sys.platform != 'linux' or platform.machine() != 'x86_64':
        return False
    try:
        release = platform.freedesktop_os_release()
    except (OSError, AttributeError):
        return False
    return (release.get('ID'), release.get('VERSION_ID')) == ('debian', '13')


def checked_sandbox_binary():
    if not os.path.lexists(BWRAP_FILE):
        return False
    for path in (Path('/opt'), BWRAP_DIRECTORY.parent, BWRAP_DIRECTORY):
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError('sandbox_binary_conflict')
    with os.fdopen(os.open(BWRAP_FILE, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as binary:
        info = os.fstat(binary.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != 0
                or stat.S_IMODE(info.st_mode) != 0o555 or info.st_size != 98328
                or hashlib.sha256(binary.read(98329)).hexdigest() != BWRAP_SHA256):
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
    if debian_managed_sandbox() and checked_sandbox_binary():
        # Debian's system binary assumes openat2 exists. The shipped Debian
        # build includes upstream's fd-relative fallback for a filtered unit.
        command.append('--property=BindReadOnlyPaths=' + str(BWRAP_FILE) + ':/usr/bin/bwrap')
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
