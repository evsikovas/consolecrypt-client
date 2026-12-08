"""Install the bundled Runner and prepare reviewed root SSH prerequisites."""
from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath
import platform
import pwd
import re
import shutil
import signal
import subprocess
import sys
import threading
import uuid

if 'bwrap_usable' not in globals():
    # Native setup embeds the distro helper before this module. Direct source
    # runs and unit tests resolve the same fixed sibling.
    import runpy
    _apparmor = runpy.run_path(str(Path(__file__).with_name('ubuntu_apparmor.py')))
    bwrap_usable = _apparmor['bwrap_usable']
    activate_ubuntu_bwrap = _apparmor['activate_ubuntu_bwrap']


def runner_home():
    if sys.argv[1:] == ['--ssh-managed']:
        return Path(RUNNER_HOME)
    return Path(pwd.getpwuid(os.getuid()).pw_dir)


def private_directory(path, *, create=True):
    """Reject symlink/foreign/writable parents rather than follow them."""
    path = Path(path)
    home = runner_home()
    if not home.is_absolute() or home.is_symlink() or home.stat().st_uid != os.getuid():
        raise ValueError('unsafe_home')
    if not path.is_relative_to(home) or os.getuid() == 0:
        raise ValueError('non_root_required')
    current = home
    for part in path.relative_to(home).parts:
        current /= part
        if create:
            try:
                current.mkdir(mode=0o700)
            except FileExistsError:
                pass
        info = current.lstat()
        if current.is_symlink() or not current.is_dir() or info.st_uid != os.getuid() or info.st_mode & 0o022:
            raise ValueError('unsafe_directory')
    return path


def managed_root():
    return runner_home() / '.local/share/consolecrypt/runner-environments'


# A deliberately small data parser: never source/eval os-release or expand it.
# Missing/ambiguous/unsupported fields remain unknown; no Linux defaults inferred.
_OS_RELEASE_BYTES = 8192
_OS_RELEASE_FIELDS = {'ID': 'id', 'VERSION_ID': 'version_id', 'PRETTY_NAME': 'pretty_name'}
_MACOS_PYYAML_WHEEL = 'vendor/pyyaml-6.0.3-py3-none-any.whl'
_MACOS_PYYAML_SHA256 = 'b377f6c8f576b6dd8e2ae2452845f82bd860c301bef2cc83200f622ea91038e6'


def _release_value(raw):
    if not raw:
        return None
    if raw[0] in ('"', "'"):
        quote = raw[0]
        if len(raw) < 2 or raw[-1] != quote:
            return None
        value = []
        index = 1
        while index < len(raw) - 1:
            char = raw[index]
            if char == quote:
                return None  # No concatenated quoted strings or trailing programs.
            if quote == '"' and char == "\\":
                index += 1
                if index >= len(raw) - 1 or raw[index] not in '\\"$`':
                    return None
                char = raw[index]
            elif quote == '"' and char in '$`':
                return None  # Unsupported unescaped shell syntax; never expand.
            value.append(char)
            index += 1
        value = ''.join(value)
    elif re.fullmatch(r'[A-Za-z0-9._-]+', raw):
        value = raw
    else:
        return None
    if not value or len(value) > 256 or any(not c.isprintable() for c in value):
        return None
    return value


def _read_os_release(path='/etc/os-release'):
    try:
        with Path(path).open('rb') as stream:
            raw = stream.read(_OS_RELEASE_BYTES + 1)
        if len(raw) > _OS_RELEASE_BYTES:
            return {}
        text = raw.decode('utf-8', errors='strict')
    except (OSError, UnicodeError):
        return {}
    fields = {}
    seen = set()
    for line in text.split('\n'):
        line = line.removesuffix('\r')
        if not line or line.startswith('#') or '=' not in line:
            continue
        key, raw_value = line.split('=', 1)
        field = _OS_RELEASE_FIELDS.get(key)
        if field is None:
            continue
        if field in seen:
            fields.pop(field, None)  # Ambiguous duplicates are unknown, even if equal.
            continue
        seen.add(field)
        value = _release_value(raw_value)
        if value is None or key == 'ID' and re.fullmatch(r'[a-z0-9._-]+', value) is None:
            continue
        fields[field] = value
    return fields


def _environment_key():
    version = f'{sys.version_info.major}.{sys.version_info.minor}'
    machine = platform.machine()
    if sys.platform == 'linux' and (machine == 'x86_64' and version in ('3.12', '3.13', '3.14')
                                    or machine == 'aarch64' and version in ('3.12', '3.13')):
        return f'linux-{machine}-py{sys.version_info.major}{sys.version_info.minor}'
    if sys.platform == 'darwin' and machine == 'arm64' and version in ('3.12', '3.15'):
        return f'darwin-arm64-py{sys.version_info.major}{sys.version_info.minor}'
    return None


def namespace_requirement():
    # A failed bwrap test can also mean seccomp, so do not ascribe the failure
    # to AppArmor solely from this sysctl. Never change host-wide policy.
    try:
        if Path('/proc/sys/kernel/apparmor_restrict_unprivileged_userns').read_text().strip() == '1':
            return 'namespaces_apparmor'
    except OSError:
        pass
    return 'namespaces'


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


def scan(expected_package_fingerprint=None, *, planned_account=False):
    uid = os.getuid()
    user = pwd.getpwuid(uid)
    users = [user.pw_name] if uid else [
        row.pw_name for row in pwd.getpwall()
        if 1000 <= row.pw_uid < 65534 and row.pw_dir.startswith('/home/')
        and re.fullmatch(r'[a-zA-Z0-9_.-]{1,64}', row.pw_name) and not row.pw_name.startswith('-')
        and row.pw_shell not in ('/bin/false', '/usr/sbin/nologin', '/sbin/nologin')
    ][:32]
    version = f'{sys.version_info.major}.{sys.version_info.minor}'
    machine = platform.machine()
    supported = _environment_key() is not None
    tools = {name: shutil.which(name, path='/usr/bin:/bin') is not None for name in
             (('sandbox-exec', 'git', 'ssh') if sys.platform == 'darwin' else ('bwrap', 'git', 'ssh'))}
    missing = [name for name, available in tools.items() if not available]
    if sys.platform == 'darwin' and machine != 'arm64':
        missing.append('macos_architecture')
    elif not supported:
        missing.append('supported_python')
    if importlib.util.find_spec('venv') is None or importlib.util.find_spec('ensurepip') is None:
        missing.append('python_venv')
    if uid == 0 and not planned_account:
        missing.append('non_root_user')
    if str(runner_home()).startswith('/mnt/'):
        missing.append('linux_home')
    try:
        if os.statvfs('/var/lib' if planned_account else runner_home()).f_flag & getattr(os, 'ST_NOEXEC', 0):
            missing.append('executable_home')
    except OSError:
        missing.append('executable_home')
    if supported and (uid or planned_account) and tools.get('bwrap') and not bwrap_usable():
        missing.append(namespace_requirement())
    candidates = []
    outdated = []
    root = Path(RUNNER_HOME) / '.local/share/consolecrypt/runner-environments' if planned_account else managed_root()
    # Scan only ConsoleCrypt's bounded, private installation directory.
    if uid and root.is_dir() and not root.is_symlink():
        private_directory(root, create=False)
        for directory in sorted(root.iterdir())[:32]:
            if directory.is_symlink() or not directory.is_dir():
                continue
            marker = directory / 'installation.json'
            try:
                if marker.is_symlink() or marker.stat().st_size > 8192:
                    continue
                receipt = json.loads(marker.read_text(encoding='utf-8'))
                expected = {'python': str(directory / 'venv/bin/python'),
                            'module_dir': str(directory / 'src'), 'root': str(directory / 'state')}
                if isinstance(receipt, dict) and receipt.get('version') == 1 and receipt.get('paths') == expected and all(Path(p).exists() for p in expected.values()):
                    candidates.append(expected)
                    if expected_package_fingerprint is not None and receipt.get('package_fingerprint') != expected_package_fingerprint:
                        outdated.append(expected['python'])
            except (OSError, ValueError, TypeError):
                continue
    release = platform.release()
    os_release = _read_os_release()
    manager = package_manager()
    if planned_account and not has_systemd_nss():
        missing.append('systemd_nss')
    names = _PACKAGES.get(manager, {})
    packages = [package for key, package in names.items() if key in missing]
    if 'supported_python' in missing and 'el9_python_packages' in globals():
        packages = list(dict.fromkeys(el9_python_packages() + packages))
    command = None
    if packages and not planned_account:
        prefix = ('sudo apt-get update && sudo apt-get install --no-install-recommends '
                  if manager == 'apt' else 'sudo dnf install ')
        command = prefix + ' '.join(packages)
    return {'version': 1, 'user': user.pw_name, 'users': users, 'non_root': uid != 0,
            'python': platform.python_version(), 'executable': sys.executable,
            'system': platform.system(), 'machine': machine, 'release': release,
            'os_release': os_release, 'package_manager': manager,
            'wsl2': 'microsoft-standard' in release.lower() and 'wsl2' in release.lower(),
            'missing': missing, 'install_supported': not missing,
            'install_parent': str(root), 'candidates': candidates, 'outdated_candidates': outdated,
            'prerequisite_command': command}


def install(payload):
    report = scan()
    if 'namespaces_apparmor' in report.get('missing', []):
        raise ValueError('namespaces_apparmor')
    if not report['install_supported'] or payload.get('require_wsl2') and not report['wsl2']:
        raise ValueError('prerequisites_missing')
    key = _environment_key()
    if key is None:
        raise ValueError('prerequisites_missing')
    files = payload['files']
    if not isinstance(files, dict) or not 10 <= len(files) <= 128:
        raise ValueError('invalid_package')
    lock_name = f'requirements-{key}.lock'
    if lock_name not in files or 'src/consolecrypt_runner/__main__.py' not in files:
        raise ValueError('invalid_package')
    # Validate the entire built-in package BEFORE creating anything.
    total = 0
    for name, content in files.items():
        parts = PurePosixPath(name)
        if (not isinstance(content, str) or str(parts) != name or parts.is_absolute()
                or '..' in parts.parts or '\\' in name
                or not (name.startswith('src/consolecrypt_runner/') and name.endswith(('.py', '.json'))
                        or name == _MACOS_PYYAML_WHEEL
                        or re.fullmatch(r'requirements-(?:linux-(?:x86_64-py(?:312|313|314)|aarch64-py(?:312|313))|darwin-arm64-py(?:312|315))\.lock', name))):
            raise ValueError('invalid_package')
        total += len(content.encode())
    if total > 4 * 1024 * 1024:
        raise ValueError('package_too_large')
    wheel = None
    if key == 'darwin-arm64-py315':
        try:
            wheel = base64.b64decode(files[_MACOS_PYYAML_WHEEL], validate=True)
        except (KeyError, ValueError):
            raise ValueError('invalid_package') from None
        if hashlib.sha256(wheel).hexdigest() != _MACOS_PYYAML_SHA256:
            raise ValueError('invalid_package')
    fingerprint = payload.get('package_fingerprint')
    if fingerprint is not None and (not isinstance(fingerprint, str) or re.fullmatch(r'[0-9a-f]{64}', fingerprint) is None):
        raise ValueError('invalid_package')
    parent = private_directory(managed_root())
    directory = parent / str(uuid.uuid4())
    directory.mkdir(mode=0o700)  # Exclusive; no existing environment is replaced.
    os.umask(0o077)
    for name, content in files.items():
        if name == _MACOS_PYYAML_WHEEL:
            continue
        target = directory / name
        target.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
        with target.open('x', encoding='utf-8', newline='\n') as stream:
            stream.write(content)
    additional_wheels = []
    if wheel is not None:
        target = directory / _MACOS_PYYAML_WHEEL
        target.parent.mkdir(mode=0o700)
        with target.open('xb') as stream:
            stream.write(wheel)
        additional_wheels = ['--find-links', str(target.parent)]
    clean_env = {'HOME': str(directory), 'PATH': '/usr/bin:/bin', 'LANG': 'C.UTF-8',
                 'PYTHONDONTWRITEBYTECODE': '1', 'PYTHONNOUSERSITE': '1',
                 'PIP_CONFIG_FILE': os.devnull}
    failed_stage = 'venv_creation_failed'
    try:
        subprocess.run([sys.executable, '-I', '-m', 'venv', str(directory / 'venv')],
                       env=clean_env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, check=True, timeout=90)
        python = str(directory / 'venv/bin/python')
        failed_stage = 'locked_packages_failed'
        expected = json.loads(files[f'src/consolecrypt_runner/environments/{key}.json'])
        bootstrap_lock = b''
        pip_lock_args = []
        if expected['packages'].get('pip') == '24.0' and sys.platform == 'linux':
            # The Linux 3.12 receipt includes pip. Other distributions can
            # seed a different version into a brand new venv. Pip keeps a
            # matching installation, otherwise it verifies this exact wheel.
            bootstrap_lock = b'pip==24.0 --hash=sha256:ba0d021a166865d2265246961bec0152ff124de910c5cc39f1156ce3fa7c69dc\n'
            pip_lock_args = ['-r', '/dev/stdin']
        subprocess.run([python, '-I', '-m', 'pip', '--isolated', 'install', '--no-input',
                        '--disable-pip-version-check', '--no-cache-dir', '--only-binary=:all:',
                        '--index-url', 'https://pypi.org/simple', '--require-hashes',
                        *additional_wheels, '-r', str(directory / lock_name), *pip_lock_args], env=clean_env,
                       input=bootstrap_lock,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=600)
        if 'pip' not in expected['packages']:
            # pip bootstraps the venv but is not an execution dependency in
            # this lock. Remove it before comparing the full installed set.
            subprocess.run([python, '-I', '-m', 'pip', '--isolated', 'uninstall', '-y', 'pip'],
                           env=clean_env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, check=True, timeout=30)
        # Re-use the actual helper diagnostics (versions, files, lock and sandbox).
        # Metadata/hash checks alone cannot detect a noexec mount, an ABI or
        # shared-library load failure. Import the actual helper bootstrap too,
        # without calling main(), opening a listener or executing any project.
        failed_stage = 'environment_check_failed'
        check = "import sys,json;sys.path.insert(0,sys.argv[1]);from consolecrypt_runner import __main__ as bootstrap;from consolecrypt_runner.probe import probe;print(json.dumps(probe()))"
        process = subprocess.run([python, '-I', '-c', check, str(directory / 'src')],
                                 env=clean_env, stdin=subprocess.DEVNULL, capture_output=True,
                                 check=True, timeout=90)
        if len(process.stdout) > 65536:
            raise ValueError('invalid_probe')
        probe = json.loads(process.stdout)
        sandbox = probe['sandbox']
        process_isolation = (probe['capabilities'].get('macos_worker_sandbox_v1', False)
                             if sys.platform == 'darwin' else sandbox['pid'])
        if not (probe['dependencies_ready'] and probe['non_root'] and sandbox['filesystem']
                and sandbox['network'] and process_isolation):
            raise ValueError('environment_check_failed')
        failed_stage = 'installation_failed'
        (directory / 'state').mkdir(mode=0o700)
        paths = {'python': python, 'module_dir': str(directory / 'src'), 'root': str(directory / 'state')}
        receipt = {'version': 1, 'paths': paths,
                   'package_fingerprint': fingerprint,
                   'package_sha256': hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()}
        with (directory / 'installation.json').open('x', encoding='utf-8') as stream:
            json.dump(receipt, stream)
        return {'version': 1, 'paths': paths, 'probe': probe}
    except (subprocess.SubprocessError, OSError):
        # Never pass pip output, proxy credentials or a private install path to the UI.
        raise ValueError(failed_stage) from None
    except ValueError as error:
        if str(error) == 'environment_check_failed':
            raise
        raise ValueError('installation_failed') from None
    except Exception:
        # Preserve a failed installation for diagnosis. Never publish it as a
        # ready candidate, delete arbitrary paths, or overwrite another Runner.
        raise ValueError('installation_failed') from None


_PACKAGES = {
    'apt': {'python_venv': 'python3-venv', 'bwrap': 'bubblewrap', 'git': 'git',
            'ssh': 'openssh-client', 'systemd_nss': 'libnss-systemd'},
    'dnf': {'python_venv': 'python3-libs', 'bwrap': 'bubblewrap', 'git': 'git',
            'ssh': 'openssh-clients', 'systemd_nss': 'systemd-libs'},
}


def package_manager():
    for name, path in (('apt', '/usr/bin/apt-get'), ('dnf', '/usr/bin/dnf')):
        if os.access(path, os.X_OK):
            return name
    return None


def managed_plan(report):
    remaining = set(report['missing'])
    packages = []
    review_policy = False
    manager = report.get('package_manager')
    variant = managed_sandbox_binary() if 'namespaces' in remaining and 'managed_sandbox_binary' in globals() else None
    if variant and not os.path.lexists(variant.file):
        # A first installation can supply a reviewed private binary. A probe
        # failure after it is installed remains a real missing prerequisite.
        remaining.remove('namespaces')
    if manager in _PACKAGES:
        names = _PACKAGES[manager]
        packages = [pkg for key, pkg in names.items() if key in remaining]
        remaining.difference_update(names)
        if 'supported_python' in remaining and 'el9_python_packages' in globals():
            bootstrap = el9_python_packages()
            if bootstrap:
                packages = bootstrap + packages
                remaining.discard('supported_python')
        release = report['os_release']
        if (release.get('id') == 'ubuntu' and release.get('version_id') == '24.04'
                and ('namespaces_apparmor' in remaining or 'bwrap' in report['missing']
                     and namespace_requirement() == 'namespaces_apparmor')):
            review_policy = True
            remaining.discard('namespaces_apparmor')
            if not Path('/usr/share/apparmor/extra-profiles/bwrap-userns-restrict').exists():
                packages.append('apparmor-profiles')
    return {**report, 'managed_runtime': True, 'system_packages': packages,
            'ubuntu_bwrap_profile': review_policy,
            'install_supported': not remaining, 'prerequisite_command': None}


def prepare_managed_install(allow_ubuntu_bwrap_profile=False):
    plan = managed_plan(scan(planned_account=True))
    if not plan['install_supported']:
        raise ValueError('prerequisites_missing')
    if plan['ubuntu_bwrap_profile'] and not allow_ubuntu_bwrap_profile:
        raise ValueError('apparmor_profile_requires_admin')
    if plan['system_packages']:
        options = dict(env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'HOME': '/root',
                            'DEBIAN_FRONTEND': 'noninteractive'}, cwd='/', stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=180)
        try:
            if plan['package_manager'] == 'apt':
                subprocess.run(['/usr/bin/apt-get', '-o', 'DPkg::Lock::Timeout=30', 'update'], **options)
                command = ['/usr/bin/apt-get', '-o', 'DPkg::Lock::Timeout=30', 'install',
                           '--yes', '--no-install-recommends']
            else:
                command = ['/usr/bin/dnf', '-y', '--setopt=install_weak_deps=False', 'install']
            subprocess.run([*command, *plan['system_packages']], **options)
        except (OSError, subprocess.SubprocessError):
            raise ValueError('system_package_install_failed') from None
    if plan['ubuntu_bwrap_profile']:
        activate_ubuntu_bwrap()


def main():
    try:
        managed_scan = False
        if (len(sys.argv) == 2 and sys.argv[1] in ('--ssh-scan', '--ssh-install', '--ssh-install-ubuntu-bwrap', '--ssh-cleanup')
                and sys.platform == 'linux' and os.geteuid() == 0):
            check_dynamic_support()
            # First discovery is read-only. Reopen existing state in the
            # unit's mount namespace so its ownership is correctly mapped.
            managed_scan = sys.argv[1] == '--ssh-scan' and (
                not os.path.lexists(RUNNER_HOME)
                or not has_systemd_nss() or el9_python_packages())
            if not managed_scan:
                if sys.argv[1] in ('--ssh-install', '--ssh-install-ubuntu-bwrap'):
                    try:
                        prepare_managed_install(sys.argv[1] == '--ssh-install-ubuntu-bwrap')
                    except (OSError, ValueError):
                        # SSH sends its package before consuming our reply.
                        # Drain that bounded frame so the reason reaches the wizard.
                        sys.stdin.buffer.readline(4 * 1024 * 1024 + 1)
                        raise
                launch_managed([*sys.orig_argv[:-1], '--ssh-managed'])
        request = json.loads(sys.stdin.buffer.readline(4 * 1024 * 1024 + 1))
        if isinstance(request, dict) and request.get('action') == 'scan' and request.keys() <= {'action', 'expected_package_fingerprint'}:
            expected = request.get('expected_package_fingerprint')
            if 'expected_package_fingerprint' in request and (not isinstance(expected, str) or re.fullmatch(r'[0-9a-f]{64}', expected) is None):
                raise ValueError('invalid_request')
            result = scan(expected, planned_account=managed_scan)
            if managed_scan or sys.argv[1:] == ['--ssh-managed']:
                result = managed_plan(result)
        elif isinstance(request, dict) and request.get('action') == 'install':
            # The control pipe stays open for the operation. Parent exit/lock/
            # timeout closes it and kills only this private process group,
            # including pip. Never shut down a distro or another terminal.
            if os.getpgrp() != os.getpid():
                os.setsid()
            def watch_parent():
                os.read(sys.stdin.fileno(), 1)
                os.killpg(os.getpgrp(), signal.SIGTERM)
            threading.Thread(target=watch_parent, daemon=True).start()
            result = install(request)
        elif isinstance(request, dict) and request.get('action') in ('cleanup_scan', 'cleanup_delete'):
            # Native prepends the built-in cleanup source to -c; direct source
            # fixtures load only this fixed sibling, never a caller path.
            cleanup = globals()
            if 'cleanup_scan' not in cleanup:
                import runpy
                cleanup = runpy.run_path(str(Path(__file__).with_name('environment_cleanup.py')))
            if request['action'] == 'cleanup_scan':
                if set(request) != {'action', 'protected_paths', 'selected_python'}:
                    raise ValueError('cleanup_invalid_request')
                result = cleanup['cleanup_scan'](request['protected_paths'], request['selected_python'])
            else:
                result = cleanup['cleanup_delete'](request, cleanup['_CleanupControl'](sys.stdin.fileno()))
        else:
            raise ValueError('invalid_request')
        print(json.dumps({'ok': True, 'result': result}))
    except Exception as error:
        code = str(error) if isinstance(error, ValueError) and re.fullmatch(r'[a-z_]+', str(error)) else 'setup_failed'
        print(json.dumps({'ok': False, 'error': code}))
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
