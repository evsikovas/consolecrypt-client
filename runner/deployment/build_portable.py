#!/usr/bin/env python3
"""Make a portable systemd/GNU kit from a verified managed native build."""
import argparse
import gzip
import hashlib
import json
from pathlib import Path
import re
import runpy
import shutil
import tarfile
import zipfile

import bundle
from portable_runtime import ARCHIVES, LOCKS


def write_json(path, value):
    path.write_bytes((json.dumps(value, sort_keys=True, indent=2) + '\n').encode())


def include_sandbox(node_dir, files, machine):
    # Keep upstream's descriptor fallback under DynamicUser. The private
    # binary also works on hosts that ship no shared SELinux client library.
    vendor = Path(__file__).resolve().parents[1] / 'vendor'
    digests = {'x86_64': '3cd630b82ad545ccd9cf0a01d8f2e4c259ea916304bdcc892add84e2fec5cf55',
               'aarch64': 'e11182844f4a6a77ef9fd14284ff4b46de517c8a44dc6428895f7879d78790d3'}
    binary = gzip.decompress((vendor / f'bubblewrap-gnu-{machine}.gz').read_bytes())
    bundle.require(hashlib.sha256(binary).hexdigest() == digests[machine])
    assets = {'tools/bwrap': binary}
    for name in ('COPYING', 'COPYING.LIB', 'LICENSE', 'copyright'):
        assets['notices/bubblewrap-0.12.0/' + name] = (vendor / 'bubblewrap-licenses' / name).read_bytes()
    assets['notices/libselinux-2.5/LICENSE'] = (vendor / 'bubblewrap-licenses/libselinux-2.5-LICENSE').read_bytes()
    for name, data in assets.items():
        path = node_dir / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.exists():
            path.unlink()  # The source kit may already contain a read-only copy.
        path.write_bytes(data)
        path.chmod(0o555 if name == 'tools/bwrap' else 0o444)
        files[name] = dict(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())


def generate_verifier(deployment, machine='x86_64', compat=False, offline=False):
    frozen = deployment / 'bootstrap' / 'bundle_v1.py'
    original = (frozen if frozen.is_file() else deployment / 'bundle.py').read_text(encoding='utf-8')
    guard = "if __name__=='__main__':main()"
    # Retain exactly the original verifier in standard Ubuntu/Debian builds,
    # where active installations pin its byte identity.
    code = original.rstrip().removesuffix(guard)
    bundle.require(code != original.rstrip())
    # Existing x86 installations also pin their original portable verifier.
    extension = deployment / ('bootstrap/portable_metadata_v1.py' if machine == 'x86_64' else 'portable_metadata.py')
    if compat:
        extension = deployment / ('portable_el8_metadata.py' if offline else 'portable_compat_metadata.py')
    return (code + '\n' + extension.read_text(encoding='utf-8')
            + '\nread_metadata = portable_reader(read_metadata, json, unique, require)\n'
            + guard + '\n').encode()


def offline_session_role(deployment, dest):
    root = deployment.parents[1]
    directory = root / 'client/session-agent/bundle'
    release = '12291178b2b7014d'
    filename = 'linux-agent-' + release
    packed = directory / (filename + '.tgz')
    bundle.require(bundle.sha(packed) == '443028b4472320ffbbee23e85590a4d60acd1e0eb2a3b8fed9ae8b692cbcc43b')
    helpers = root / 'client/rust/app-core/src'
    lifecycle = (b"DOCKER_REBIND = r'''\n" + (helpers / 'session_agent_rebind.py').read_bytes() + b"\n'''\n" +
                 (helpers / 'session_agent_tasks.py').read_bytes() + b'\n' +
                 (helpers / 'session_agent_host.py').read_bytes())
    with tarfile.open(packed) as archive:
        manifest = json.loads(archive.extractfile('manifest.json').read())
        bundle.require(manifest['release'] == release)
        contents = {'__main__.py': (deployment / 'session_role.py').read_bytes(), 'lifecycle.py': lifecycle}
        hashes = {}
        for item in manifest['assets']:
            data = archive.extractfile(item['path']).read()
            name = item['name']
            bundle.require(name in ('cc-terminal-agent-pilot', 'cc-terminal-control') and name not in hashes
                           and hashlib.sha256(data).hexdigest() == item['sha256'] and len(data) == item['bytes'])
            contents[name] = data
            hashes[name] = item['sha256']
        bundle.require(len(hashes) == 2)
    contents['manifest.json'] = json.dumps(dict(arch='x86_64', assets=hashes, release=release)).encode()
    dest.unlink()
    with dest.open('xb') as script:
        script.write(b'#!/opt/cc-runtime/bin/python -IB\n')
    with zipfile.ZipFile(dest, 'a', zipfile.ZIP_DEFLATED) as output:
        for name, data in contents.items():
            output.writestr(zipfile.ZipInfo(name), data, zipfile.ZIP_DEFLATED)


def build(source, expected, output, archive, *, node=None, sandbox=None, wheels=None, revision=None,
          offline_runtime=None):
    deployment = Path(__file__).resolve().parent
    meta = bundle.verify(source / 'bundle', expected)
    machine = meta['target']['arch']
    elf = bundle.elf_identity(source / 'bundle' / 'cc-service-node')
    bundle.require(machine in ARCHIVES and elf['arch'] == machine)
    bundle.require('DynamicUser=yes' in (source / 'bundle' / 'consolecrypt-service@.service').read_text().splitlines())
    bundle.require(not output.exists() and not output.is_symlink())
    offline = offline_runtime is not None
    suffix = '-glibc217' if offline else ''
    pin_path = deployment / ('gnu-' + machine + '-py313' + suffix + '-runtime.json')
    pin = json.loads(pin_path.read_bytes())
    bundle.require(pin['machine'] == machine and meta['runtime']['helperDigest'] == pin['helper_digest'])
    if offline:
        from build_offline_runtime import LOCK, runtime_lock
        bundle.require(machine == 'x86_64' and node is not None and bundle.sha(offline_runtime) == pin['archive_sha256'])
        expected_lock = LOCK
    else:
        expected_lock = LOCKS[machine]
    bundle.require(pin['dependency_lock'] == expected_lock and bundle.sha(archive) == ARCHIVES[machine])
    compatibility = node is not None
    bundle.require((sandbox is not None) == compatibility and (wheels is not None) == compatibility)
    if revision is not None:
        bundle.require(compatibility and re.fullmatch('[0-9a-f]{40}', revision))
        meta['sourceRevision'] = revision
    output.mkdir(parents=True)
    node_dir = output / 'bundle'
    shutil.copytree(source / 'bundle', node_dir)
    include_sandbox(node_dir, meta['files'], machine)
    if compatibility:
        from portable_abi import minimum_glibc
        for name, program in [('cc-service-node', node), ('tools/bwrap', sandbox)]:
            bundle.require(bundle.elf_identity(program)['arch'] == machine)
            dest = node_dir / name
            dest.unlink()
            shutil.copyfile(program, dest)
            dest.chmod(0o555)
            meta['files'][name] = dict(bytes=dest.stat().st_size, sha256=bundle.sha(dest))
    sandbox_elf = bundle.elf_identity(node_dir / 'tools/bwrap')
    bundle.require(sandbox_elf['arch'] == machine)
    minimum = max(elf['minGlibc'], sandbox_elf['minGlibc'], key=lambda v: tuple(map(int, v.split('.'))))
    for name in ('service.yml', 'preflight.py', 'host_install.py', 'portable_runtime.py', 'unified-agent.yml', 'README.md'):
        shutil.copyfile(deployment / name, output / name)
    shutil.copyfile(deployment.parent / 'setup/system_packages.py', output / 'system_packages.py')
    verifier = generate_verifier(deployment, machine, compatibility, offline)
    for directory in (output, node_dir):
        (directory / 'bundle.py').write_bytes(verifier)
    meta['files']['bundle.py'] = dict(bytes=len(verifier), sha256=hashlib.sha256(verifier).hexdigest())
    lock = f'requirements-linux-{machine}-py313.lock'
    lock_path = output / lock
    lock_path.write_bytes((deployment.parent / lock.replace('.lock', suffix + '.lock')).read_bytes().replace(b'\r\n', b'\n'))
    bundle.require(bundle.sha(lock_path) == expected_lock)
    if offline:
        offline_session_role(deployment, node_dir / 'session-role.pyz')
        notice = 'notices/libselinux-2.5/LICENSE'
        if bundle.sha(sandbox) == '3cd630b82ad545ccd9cf0a01d8f2e4c259ea916304bdcc892add84e2fec5cf55':
            path = node_dir / notice
            path.parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(deployment.parent / 'vendor/bubblewrap-licenses/libselinux-2.5-LICENSE', path)
            meta['files'][notice] = dict(bytes=path.stat().st_size, sha256=bundle.sha(path))
        runtime_lock(node_dir / 'runner', lock_path)
        unit = node_dir / 'consolecrypt-service-retention@.service'
        raw = unit.read_bytes()
        bundle.require(raw.splitlines().count(b'ProtectClock=yes') == 1 and b'PrivateDevices=yes' in raw.splitlines()
                       and b'CapabilityBoundingSet=' in raw.splitlines())
        unit.unlink()
        unit.write_bytes(raw.replace(b'ProtectClock=yes', b'SystemCallFilter=~@clock'))
        daemon = node_dir / 'service_daemon.py'
        raw = daemon.read_bytes()
        bind = b"  stream.bind(str(path/'control.sock'))\n"
        chmod = b"  os.chmod('control.sock',0o600,dir_fd=fd,follow_symlinks=False)\n"
        bundle.require(raw.count(bind) == 1 and raw.count(chmod) == 1)
        daemon.unlink()
        daemon.write_bytes(raw.replace(bind, b"  previous=os.umask(0o177)\n  try:\n " + bind +
                                       b"  finally:os.umask(previous)\n").replace(chmod, b''))
        for name in ('session-role.pyz', 'consolecrypt-service-retention@.service', 'service_daemon.py',
                     'runner/consolecrypt_runner/environments/linux-x86_64-py313.json'):
            path = node_dir / name
            meta['files'][name] = dict(bytes=path.stat().st_size, sha256=bundle.sha(path))
        shutil.copyfile(deployment / 'portable_offline_runtime.py', output / 'portable_runtime.py')
        shutil.copyfile(deployment / 'legacy_state_label.py', output / 'legacy_state_label.py')
    minimum_systemd = 239 if offline else 249 if compatibility else 255
    if compatibility:
        minimum = minimum_glibc(node_dir, offline_runtime if offline else archive, wheels, lock_path, machine)
    meta['target'].update(distribution='portable', distributionVersion='3' if offline else '2' if compatibility else '1',
                          minSystemd=minimum_systemd, minGlibc=minimum)
    meta['runtime'] = {'prefix': '/opt/cc-runtime', 'python': pin['python'],
                       'helperDigest': pin['helper_digest'], 'dependencyLock': pin['dependency_lock'],
                       'environmentDigest': pin['environment_digest'], 'dependencyFilesDigest': pin['dependency_files_digest']}
    meta['runtimePinSha256'] = bundle.sha(pin_path)
    manifest = node_dir / 'bundle.json'
    write_json(manifest, meta)
    manifest_digest = bundle.sha(manifest)
    runpy.run_path(str(output / 'bundle.py'))['verify'](node_dir, manifest_digest)
    shutil.copyfile(offline_runtime if offline else archive, output / 'python-standalone.tar.gz')
    write_json(output / 'compatibility.json', {'version': 1, 'system': 'Linux', 'arch': machine,
               'libc': 'glibc', 'minGlibc': minimum, 'init': 'systemd', 'minSystemd': minimum_systemd,
               'manifestSha256': manifest_digest})
    return manifest_digest


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--install', required=True, type=Path)
    parser.add_argument('--expected-manifest-sha256', required=True)
    parser.add_argument('--python-archive', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--compat-node', type=Path, help='Native service Node built for the baseline GNU ABI')
    parser.add_argument('--compat-bwrap', type=Path, help='Matching private bubblewrap build')
    parser.add_argument('--compat-wheels', type=Path, help='All pinned wheels for this exact platform')
    parser.add_argument('--compat-source-revision', help='Source commit for the replacement native build')
    parser.add_argument('--offline-runtime', type=Path, help='Pinned preinstalled Python/wheel archive for early systemd')
    args = parser.parse_args()
    print(build(args.install, args.expected_manifest_sha256, args.output, args.python_archive,
                node=args.compat_node, sandbox=args.compat_bwrap, wheels=args.compat_wheels,
                revision=args.compat_source_revision, offline_runtime=args.offline_runtime))
