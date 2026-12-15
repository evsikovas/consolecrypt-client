#!/usr/bin/python3 -I
"""Root-side entry point for a ConsoleCrypt-delivered, verified install kit."""
from contextlib import contextmanager, nullcontext
import fcntl
import hashlib
import json
import os
import platform
import re
import runpy
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path


class InstallationError(Exception):
    def __init__(self, code, debug=None):
        super().__init__(code)
        self.debug = debug


def ansible_failure_debug(output, returncode):
    task = 'unknown'
    for line in output.splitlines():
        matched = re.match(r'^TASK \[([^\]\r\n]{1,160})\]', line)
        if matched:
            candidate = matched.group(1)
            if all(c.isascii() and (c.isalnum() or c in ' _.:/@+-') for c in candidate):
                task = candidate
    return {'task': task, 'exitCode': returncode}


def require(value, code):
    if not value:
        raise InstallationError(code)


def version(value):
    require(re.fullmatch(r'[0-9]+\.[0-9]+(?:\.[0-9]+)?', value), 'unsupported_libc')
    return tuple(map(int, value.split('.')))


def inspect_target(target):
    require(sys.platform == 'linux' and platform.machine() == target['arch']
            and struct.calcsize('P') == 8, 'unsupported_architecture')
    require(Path('/run/systemd/system').is_dir() and Path('/usr/bin/systemctl').is_file(), 'systemd_required')
    try:
        libc, abi = os.confstr('CS_GNU_LIBC_VERSION').split()
    except (AttributeError, OSError, TypeError, ValueError):
        raise InstallationError('unsupported_libc') from None
    require(libc == 'glibc' and version(abi) >= version(target['minGlibc']), 'unsupported_libc')
    if target['distribution'] != 'portable':
        release = platform.freedesktop_os_release()
        require((release.get('ID'), release.get('VERSION_ID')) ==
                (target['distribution'], target['distributionVersion']), 'incompatible_package')
    manager = subprocess.check_output(['/usr/bin/systemctl', '--version'], text=True, timeout=5)
    m = re.match(r'systemd (\d+)\b', manager)
    require(m and int(m[1]) >= target['minSystemd'], 'unsupported_systemd_version')
    # These kits launch a capability-free worker that creates its own user
    # namespace. A host-level prohibition cannot be repaired by installing RPMs.
    for setting in ('/proc/sys/kernel/unprivileged_userns_clone',
                    '/proc/sys/user/max_user_namespaces'):
        try:
            value = Path(setting).read_text().strip()
        except FileNotFoundError:
            continue
        require(value != '0', 'service_user_namespaces_disabled')



def checked_request(raw):
    def unique(pairs):
        result = dict(pairs)
        require(len(result) == len(pairs), 'invalid_request')
        return result
    require(len(raw) <= 4096, 'invalid_request')
    obj = json.loads(raw, object_pairs_hook=unique)
    require(isinstance(obj, dict) and set(obj) == {
        'version', 'action', 'identityId', 'manifestSha256', 'allowUbuntuBwrapProfile'
    } | ({'instanceManifestSha256'} if isinstance(obj, dict) and obj.get('action') in ('remove', 'update') else set()), 'invalid_request')
    require(type(obj['version']) is int and obj['version'] == 1 and
            obj['action'] in ('inspect', 'install', 'remove', 'update') and type(obj['allowUbuntuBwrapProfile']) is bool,
            'invalid_request')
    identity = uuid.UUID(obj['identityId'])
    require(identity.int and str(identity) == obj['identityId'] and
            re.fullmatch('[a-f0-9]{64}', obj['manifestSha256']), 'invalid_request')
    if obj['action'] in ('remove', 'update'):
        require(re.fullmatch('[a-f0-9]{64}', obj['instanceManifestSha256']), 'invalid_request')
    return obj


def current_pointer(identity, expected, verifier):
    path = Path('/etc/consolecrypt-service') / (identity + '.json')
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and info.st_nlink == 1
                and stat.S_IMODE(info.st_mode) == 0o444 and info.st_size <= 4096,
                'service_identity_conflict')
        raw = stream.read(4097)
    require(verifier['read_pointer'](raw)['bundle'] == expected, 'service_identity_conflict')
    return hashlib.sha256(raw).hexdigest()


def active(identity, supervisor=False):
    unit = ('consolecrypt-runs-' if supervisor else 'consolecrypt-service@') + identity + '.service'
    result = subprocess.run(['/usr/bin/systemctl', 'is-active', '--quiet', unit], timeout=10)
    if result.returncode:
        return False
    base = '/run/consolecrypt-runs' if supervisor else '/run/consolecrypt-service'
    endpoint = Path(base) / identity / 'control.sock'
    try:
        info = endpoint.lstat()
    except FileNotFoundError:
        return False
    return stat.S_ISSOCK(info.st_mode) and info.st_uid != 0 and stat.S_IMODE(info.st_mode) == 0o600


def restricted_ubuntu_sandbox(kit):
    profile = Path('/proc/sys/kernel/apparmor_restrict_unprivileged_userns')
    if not os.access('/usr/bin/bwrap', os.X_OK) or not profile.is_file():
        return False
    release = platform.freedesktop_os_release()
    if ((release.get('ID'), release.get('VERSION_ID')) != ('ubuntu', '24.04')
            or profile.read_text().strip() != '1'):
        return False
    helper = kit / 'ubuntu_apparmor.py'
    if not helper.is_file():
        return False
    return not runpy.run_path(str(helper))['bwrap_usable']()


def require_private_runtime(config, identity, pointer):
    # All instances share the interpreter. Never switch it under a second
    # installation, including an unknown or unreadable pointer format.
    if not os.path.lexists(config):
        require(not pointer, 'service_identity_conflict')
        return
    info = config.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022,
            'service_identity_conflict')
    with os.scandir(config) as entries:
        for index, entry in enumerate(entries):
            require(index < 4096 and (not entry.name.endswith('.json') or
                    (pointer and entry.name == identity + '.json')), 'service_identity_conflict')


def prepare_candidate(kit, stage):
    # Keep /opt/cc-runtime as the absolute prefix (venv shebangs and receipts)
    # inside a private mount namespace while the old service is still running.
    portable = (kit / 'portable_runtime.py').is_file()
    script = kit / ('portable_runtime.py' if portable else 'debian_runtime.py')
    lock = b''
    if not portable:
        tag = '312' if platform.freedesktop_os_release()['ID'] == 'ubuntu' else '313'
        lock = (kit / ('requirements-linux-' + platform.machine() + '-py' + tag + '.lock')).read_bytes()
    result = subprocess.run(['/usr/bin/systemd-run', '--quiet', '--collect', '--wait', '--pipe',
                             '--property=BindPaths=' + str(stage) + ':/opt', '--',
                             sys.executable if portable else '/usr/bin/python3', '-I', str(script)],
                            input=lock, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1200)
    require(result.returncode == 0 and (stage / 'cc-runtime/bin/python').is_file(),
            'locked_packages_failed')


@contextmanager
def runtime_switch(kit, identity, pointer, selected_manifest, verifier, execute,
                   root=Path('/opt'), config=Path('/etc/consolecrypt-service')):
    prefix = root / 'cc-runtime'
    exists = os.path.lexists(prefix)
    if not exists and not pointer:
        yield  # Initial installation uses the kit's regular bootstrap.
        return
    require_private_runtime(config, identity, pointer)
    for path in ([root, prefix] if exists else [root]):
        info = path.lstat()
        require(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022,
                'service_identity_conflict')
    if exists:
        require((prefix / 'bin/python').is_file() and
                (any(prefix.glob('lib/python*/site-packages/ansible_core-*.dist-info'))
                 or any((prefix / name).is_file() for name in ('.cc-installing', '.cc-portable-installing'))),
                'service_identity_conflict')
    stage = Path(tempfile.mkdtemp(prefix='.cc-runner-runtime-', dir=root))
    prepare_candidate(kit, stage)
    require_private_runtime(config, identity, pointer)
    require(current_pointer(identity, selected_manifest, verifier) == pointer, 'service_identity_conflict')
    service = 'consolecrypt-service@' + identity + '.service'
    supervisor = 'consolecrypt-runs-' + identity + '.service'
    retention = 'consolecrypt-service-retention@' + identity
    restore = []
    previous = stage / 'previous'
    switched = False
    try:
        if pointer:
            for unit in (retention + '.timer', retention + '.service', supervisor, service):
                if subprocess.run(['/usr/bin/systemctl', 'is-active', '--quiet', unit], timeout=10).returncode == 0:
                    if unit != retention + '.service':
                        restore.append(unit)
                    execute(['/usr/bin/systemctl', 'stop', unit], 'service_install_failed', 120)
        require_private_runtime(config, identity, pointer)
        require(current_pointer(identity, selected_manifest, verifier) == pointer, 'service_identity_conflict')
        if exists:
            prefix.rename(previous)
        (stage / 'cc-runtime').rename(prefix)
        switched = True
        yield
    except BaseException:
        # Never roll back the interpreter underneath a newly committed pointer.
        try:
            unchanged = current_pointer(identity, selected_manifest, verifier) == pointer
        except InstallationError:
            unchanged = False
        if unchanged:
            if switched:
                prefix.rename(stage / 'failed')
            if previous.exists():
                previous.rename(prefix)
            if restore:
                execute(['/usr/bin/systemctl', 'start', *reversed(restore)], 'service_not_ready', 120)
        raise


def install_local(kit, request, verifier):
    identity = request['identityId']
    manifest = request['manifestSha256']
    removing = request['action'] == 'remove'
    updating = request['action'] == 'update'
    selected_manifest = request.get('instanceManifestSha256', manifest)
    has_supervisor = (kit / 'bundle/runner/consolecrypt_runner/service/run_contexts.py').is_file()
    fd = os.open('/run/consolecrypt-runner-installer.lock', os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise InstallationError('service_install_busy') from None
        pointer = current_pointer(identity, selected_manifest, verifier)
        if removing or updating:
            require(pointer is not None, 'service_identity_conflict')
        if not pointer and not removing:
            config = Path('/etc/consolecrypt-service')
            if config.exists():
                info = config.lstat()
                require(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022,
                        'service_identity_conflict')
                with os.scandir(config) as entries:
                    for count, entry in enumerate(entries):
                        require(count < 4096, 'service_identity_conflict')
                        if not re.fullmatch('[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\\.json', entry.name):
                            continue
                        other = entry.name[:-5]
                        try:
                            compatible = current_pointer(other, manifest, verifier)
                        except InstallationError:
                            continue
                        if compatible and active(other):
                            identity, pointer = other, compatible
                            break
        if not removing and not updating and pointer and active(identity) and (not has_supervisor or active(identity, supervisor=True)):
            return identity
        with tempfile.TemporaryDirectory(prefix='cc-local-controller-', dir='/run') as work:
            config_file = Path(work) / 'ansible.cfg'
            config_file.write_text('[defaults]\n', encoding='ascii')
            env = {'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'HOME': work,
                   'LANG': 'C.UTF-8', 'ANSIBLE_CONFIG': str(config_file),
                   # Older signed playbooks pass a decoded JSON pointer on stdin.
                   # Ansible 2.16 otherwise reinterprets it as a Python dict.
                   'ANSIBLE_STRING_TYPE_FILTERS': 'string,to_json,to_nice_json,to_yaml,to_nice_yaml,ppretty,json,b64decode',
                   'ANSIBLE_NOCOLOR': '1', 'DEBIAN_FRONTEND': 'noninteractive'}
            def execute(argv, code, timeout):
                capture = code in ('service_install_failed', 'service_remove_failed')
                if not capture:
                    result = subprocess.run(argv, env=env, cwd=work, stdin=subprocess.DEVNULL,
                                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                            timeout=timeout)
                    if result.returncode != 0:raise InstallationError(code)
                    return
                process = subprocess.Popen(argv, env=env, cwd=work, stdin=subprocess.DEVNULL,
                                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                           text=True, errors='replace')
                expired = threading.Event()
                def expire():
                    expired.set();process.kill()
                timer = threading.Timer(timeout, expire);timer.start()
                captured = ''
                try:
                    for line in process.stdout:
                        captured = (captured + line)[-65536:]
                        sys.stderr.write(line);sys.stderr.flush()
                    result = process.wait()
                finally:
                    timer.cancel()
                if expired.is_set():raise subprocess.TimeoutExpired(argv, timeout)
                if result != 0:
                    debug = ansible_failure_debug(captured, result)
                    raise InstallationError(code, debug)
            controller = ['/usr/bin/ansible-playbook']
            interpreter = '/usr/bin/python3'
            if Path(sys.prefix) == kit.parent / 'python' or os.environ.get('CC_PRIVATE_CONTROLLER') == '1':
                # The receiver extracted this private controller from the desktop's
                # authenticated archive. Old system Python/Ansible stay usable.
                interpreter = sys.executable
                if not (Path(sys.prefix) / 'bin/ansible-playbook').is_file():
                    lock = kit / ('requirements-linux-' + platform.machine() + '-py313.lock')
                    execute([interpreter, '-I', '-m', 'pip', '--isolated', '--disable-pip-version-check',
                             'install', '--no-input', '--no-deps', '--only-binary=:all:', '--require-hashes',
                             '--index-url', 'https://pypi.org/simple', '-r', str(lock)], 'locked_packages_failed', 600)
                controller = [interpreter, '-I', '-m', 'ansible.cli.playbook']
            elif not os.access(controller[0], os.X_OK):
                native = globals() if 'package_manager' in globals() else runpy.run_path(str(kit / 'system_packages.py'))
                manager = native['package_manager']()
                require(manager, 'controller_package_required')
                for argv in native['package_commands'](manager, [native['_PACKAGES'][manager]['controller']]):
                    execute(argv, 'package_manager_failed', 900)
            variables = dict(ansible_python_interpreter=interpreter,
                             service_operation=request['action'] if removing or updating else 'start' if pointer else 'install',
                             service_identity_id=identity, service_bundle_sha256=manifest)
            if removing:
                variables['service_delete_state'] = True
            if pointer:
                variables['expected_instance_pointer_sha256'] = pointer
            else:
                variables.update(service_start_after_install=True,
                                 allow_ubuntu_bwrap_profile=request['allowUbuntuBwrapProfile'])
            def run_playbook():
                execute([*controller, '-i', 'localhost,', '-c', 'local', '--extra-vars',
                         json.dumps(variables), str(kit / 'service.yml')],
                        'service_remove_failed' if removing else 'service_install_failed',
                        2700 if platform.machine() == 'aarch64' else 1200)

            def replacement():
                return runtime_switch(kit, identity, pointer, selected_manifest, verifier, execute)

            try:
                with replacement() if updating or not pointer else nullcontext():
                    run_playbook()
                    if updating:
                        require(current_pointer(identity, manifest, verifier), 'service_identity_conflict')
                        execute(['/usr/bin/systemctl', 'start', 'consolecrypt-service@' + identity + '.service'],
                                'service_not_ready', 120)
            except InstallationError as error:
                if (variables['service_operation'] == 'start' and error.debug and
                        error.debug.get('task') == 'Verify the runtime and initialize a private service Runner'):
                    # A stopped service may already have the current pointer
                    # but an incompatible shared Python environment.
                    with replacement():
                        run_playbook()
                elif (removing and str(error) == 'service_remove_failed'
                        and current_pointer(identity, selected_manifest, verifier) is None
                        and not active(identity) and not active(identity, supervisor=True)):
                    return identity
                elif not pointer and not request['allowUbuntuBwrapProfile'] and restricted_ubuntu_sandbox(kit):
                    raise InstallationError('namespaces_apparmor') from None
                else:
                    raise
        if removing:
            if active(identity) or active(identity, supervisor=True):
                raise InstallationError('service_remove_failed')
            return identity
        for _ in range(25):
            if active(identity) and (not has_supervisor or active(identity, supervisor=True)):
                return identity
            time.sleep(.2)
        raise InstallationError('service_not_ready')
    finally:
        os.close(fd)


def main():
    request = checked_request(sys.stdin.buffer.readline(4097))
    require(os.getuid() == os.geteuid() == 0, 'root_required')
    kit = Path(__file__).absolute().parent
    require(kit.resolve(strict=True) == kit, 'invalid_install_kit')
    # The caller unpacked an authenticated archive in a private root directory.
    # Check the immediate kit and ancestry up to its enclosing private stage
    # before loading a single helper as root.
    private = False
    for path in (kit, *kit.parents):
        info = path.lstat()
        require(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and
                (not info.st_mode & 0o022 or (private and info.st_mode & stat.S_ISVTX)),
                'invalid_install_kit')
        private |= stat.S_IMODE(info.st_mode) == 0o700
    require(private, 'invalid_install_kit')
    for path in (kit / 'bundle.py', kit / 'service.yml'):
        info = path.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and info.st_nlink == 1
                and info.st_mode & 0o022 == 0, 'invalid_install_kit')
    verifier = runpy.run_path(str(kit / 'bundle.py'))
    try:
        manifest = verifier['verify'](kit / 'bundle', request['manifestSha256'])
    except (ValueError, KeyError, OSError):
        raise InstallationError('invalid_install_kit') from None
    inspect_target(manifest['target'])
    identity = request['identityId']
    if request['action'] in ('install', 'remove', 'update'):
        identity = install_local(kit, request, verifier)
        state = 'removed' if request['action'] == 'remove' else 'running'
    else:
        selected = current_pointer(identity, request['manifestSha256'], verifier)
        state = ('running' if active(identity) else 'stopped') if selected else 'available'
    return {'version': 1, 'ok': True, 'identityId': identity, 'state': state}


if __name__ == '__main__':
    try:
        if sys.argv[1:] == ['--inspect-target']:
            inspect_target(json.loads(sys.stdin.buffer.readline(4097)))
            response = {'version': 1, 'ok': True}
        else:
            response = main()
    except InstallationError as error:
        response = {'version': 1, 'ok': False, 'error': str(error)}
        if error.debug is not None:
            response['debug'] = error.debug
    except (ValueError, KeyError, TypeError, AttributeError):
        response = {'version': 1, 'ok': False, 'error': 'invalid_request'}
    except subprocess.TimeoutExpired:
        response = {'version': 1, 'ok': False, 'error': 'service_install_timeout'}
    except (OSError, subprocess.SubprocessError):
        response = {'version': 1, 'ok': False, 'error': 'service_install_failed'}
    print(json.dumps(response, separators=(',', ':')), flush=True)
    sys.exit(0 if response['ok'] else 1)
