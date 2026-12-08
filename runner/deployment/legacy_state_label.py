"""Label the systemd-created StateDirectory symlink on Enterprise Linux 8."""
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import uuid


def prepare(identity):
    parsed = uuid.UUID(identity)
    if str(parsed) != identity or not parsed.int or os.geteuid() != 0:
        raise ValueError('invalid service identity')
    if not Path('/sys/fs/selinux/enforce').is_file():
        return
    version = subprocess.check_output(['/usr/bin/systemctl', '--version'], text=True).split()
    if version[:2] != ['systemd', '239'] or not Path('/etc/redhat-release').is_file():
        return

    name = 'cc-runner-' + identity
    link = Path('/var/lib') / name
    match = ['/usr/sbin/matchpathcon', '-n', '-m', 'lnk_file', str(link)]
    label = subprocess.check_output(match, text=True).strip().split(':')[2]
    if label == 'var_lib_t':
        # Older targeted policies use the generic label on this symlink. Only
        # this instance's symlink belongs to init, not the private data below it.
        subprocess.run(['/usr/sbin/semanage', 'fcontext', '-a', '-f', 'l', '-t',
                        'init_var_lib_t', str(link)], check=True, timeout=120)
    elif label != 'init_var_lib_t':
        # Keep a site's own SELinux type. The real service preflight still runs.
        return
    if not os.path.lexists(link):
        executable = shutil.which('true', path='/usr/bin:/bin')
        if executable not in ('/usr/bin/true', '/bin/true'):
            raise ValueError('system true executable unavailable')
        subprocess.run(['/usr/bin/systemd-run', '--quiet', '--collect', '--wait', '--pipe',
                        '--service-type=exec', '--property=DynamicUser=yes', '--property=User=cc-bg-runner',
                        '--property=CapabilityBoundingSet=', '--property=NoNewPrivileges=yes',
                        '--property=StateDirectory=' + name, '--property=StateDirectoryMode=0700',
                        '--', executable], check=True, timeout=30)
    meta = link.lstat()
    if (not stat.S_ISLNK(meta.st_mode) or meta.st_uid != 0 or meta.st_nlink != 1
            or os.readlink(link) != 'private/' + name):
        raise ValueError('unexpected StateDirectory link')
    subprocess.run(['/usr/sbin/restorecon', str(link)], check=True, timeout=20)
    subprocess.run(['/usr/sbin/matchpathcon', '-V', str(link)], check=True, timeout=10)


if __name__ == '__main__':
    prepare(sys.argv[1])
