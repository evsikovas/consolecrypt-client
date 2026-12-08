#!/usr/bin/env python3
"""Make a portable systemd/GNU kit from a verified managed native build."""
import argparse
import hashlib
import json
from pathlib import Path
import runpy
import shutil

import bundle
from portable_runtime import ARCHIVES, LOCKS


def write_json(path, value):
    path.write_bytes((json.dumps(value, sort_keys=True, indent=2) + '\n').encode())


def generate_verifier(deployment):
    frozen = deployment / 'bootstrap' / 'bundle_v1.py'
    original = (frozen if frozen.is_file() else deployment / 'bundle.py').read_text(encoding='utf-8')
    guard = "if __name__=='__main__':main()"
    # Retain exactly the original verifier in standard Ubuntu/Debian builds,
    # where active installations pin its byte identity.
    code = original.rstrip().removesuffix(guard)
    bundle.require(code != original.rstrip())
    extension = (deployment / 'portable_metadata.py').read_text(encoding='utf-8')
    return (code + '\n' + extension
            + '\nread_metadata = portable_reader(read_metadata, json, unique, require)\n'
            + guard + '\n').encode()


def build(source, expected, output, archive):
    deployment = Path(__file__).resolve().parent
    meta = bundle.verify(source / 'bundle', expected)
    machine = meta['target']['arch']
    elf = bundle.elf_identity(source / 'bundle' / 'cc-service-node')
    bundle.require(machine in ARCHIVES and elf['arch'] == machine)
    bundle.require('DynamicUser=yes' in (source / 'bundle' / 'consolecrypt-service@.service').read_text().splitlines())
    bundle.require(not output.exists() and not output.is_symlink())
    pin_path = deployment / ('gnu-' + machine + '-py313-runtime.json')
    pin = json.loads(pin_path.read_bytes())
    bundle.require(pin['machine'] == machine and meta['runtime']['helperDigest'] == pin['helper_digest'])
    bundle.require(pin['dependency_lock'] == LOCKS[machine] and bundle.sha(archive) == ARCHIVES[machine])
    output.mkdir(parents=True)
    node_dir = output / 'bundle'
    shutil.copytree(source / 'bundle', node_dir)
    if 'tools/bwrap' in meta['files']:
        (node_dir / 'tools' / 'bwrap').unlink()
        (node_dir / 'tools').rmdir()
        del meta['files']['tools/bwrap']
    for name in ('service.yml', 'preflight.py', 'host_install.py', 'portable_runtime.py', 'unified-agent.yml', 'README.md'):
        shutil.copyfile(deployment / name, output / name)
    verifier = generate_verifier(deployment)
    for directory in (output, node_dir):
        (directory / 'bundle.py').write_bytes(verifier)
    meta['files']['bundle.py'] = dict(bytes=len(verifier), sha256=hashlib.sha256(verifier).hexdigest())
    meta['target'].update(distribution='portable', distributionVersion='1', minSystemd=255, minGlibc=elf['minGlibc'])
    meta['runtime'] = {'prefix': '/opt/cc-runtime', 'python': pin['python'],
                       'helperDigest': pin['helper_digest'], 'dependencyLock': pin['dependency_lock'],
                       'environmentDigest': pin['environment_digest'], 'dependencyFilesDigest': pin['dependency_files_digest']}
    meta['runtimePinSha256'] = bundle.sha(pin_path)
    manifest = node_dir / 'bundle.json'
    write_json(manifest, meta)
    manifest_digest = bundle.sha(manifest)
    runpy.run_path(str(output / 'bundle.py'))['verify'](node_dir, manifest_digest)
    lock = f'requirements-linux-{machine}-py313.lock'
    (output / lock).write_bytes((deployment.parent / lock).read_bytes().replace(b'\r\n', b'\n'))
    bundle.require(bundle.sha(output / lock) == LOCKS[machine])
    shutil.copyfile(archive, output / 'python-standalone.tar.gz')
    write_json(output / 'compatibility.json', {'version': 1, 'system': 'Linux', 'arch': machine,
               'libc': 'glibc', 'minGlibc': elf['minGlibc'], 'init': 'systemd', 'minSystemd': 255,
               'manifestSha256': manifest_digest})
    return manifest_digest


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--install', required=True, type=Path)
    parser.add_argument('--expected-manifest-sha256', required=True)
    parser.add_argument('--python-archive', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    print(build(args.install, args.expected_manifest_sha256, args.output, args.python_archive))
