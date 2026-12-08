"""Build the reviewed service package for fresh systemd-managed installations."""
import argparse
import contextlib
import io
import json
from pathlib import Path
import shutil

import bundle


def managed_ubuntu(install, expected):
    directory = install / 'bundle'
    metadata = bundle.verify(directory, expected)
    if metadata['target']['distribution'] != 'ubuntu':
        return expected
    machine = metadata['target']['arch']
    bundle.require(machine in ('x86_64', 'aarch64') and metadata['target']['distributionVersion'] == '24.04')
    deployment = Path(__file__).resolve().parent
    pin_path = deployment / f'ubuntu24-{machine}-runtime.json'
    pin = json.loads(pin_path.read_bytes())
    bundle.require((pin['system'], pin['machine'], pin['python']) ==
                   ('Linux', metadata['target']['arch'], metadata['runtime']['python']))
    bundle.require(pin['helper_digest'] == metadata['runtime']['helperDigest']
                   and pin['dependency_lock'] == metadata['runtime']['dependencyLock'])
    metadata['runtimePinSha256'] = bundle.sha(pin_path)
    metadata['runtime']['dependencyFilesDigest'] = pin['dependency_files_digest']
    metadata['runtime']['environmentDigest'] = pin['environment_digest']
    for name in ('consolecrypt-service@.service', 'consolecrypt-service-retention@.service'):
        dest = directory / name
        shutil.copyfile(deployment / 'debian' / name, dest)
        metadata['files'][name] = {'sha256': bundle.sha(dest), 'bytes': dest.stat().st_size}
    shutil.copyfile(deployment / 'debian_runtime.py', install / 'debian_runtime.py')
    shutil.copyfile(deployment.parent / 'setup' / 'ubuntu_apparmor.py', install / 'ubuntu_apparmor.py')
    lock = f'requirements-linux-{machine}-py312.lock'
    shutil.copyfile(deployment.parent / lock, install / lock)
    manifest = directory / 'bundle.json'
    manifest.write_text(json.dumps(metadata, sort_keys=True, indent=2) + '\n')
    digest = bundle.sha(manifest)
    bundle.verify(directory, digest)
    return digest


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    output = parser.parse_args().output.resolve()
    # Keep the existing verifier and the classic package builder byte-compatible
    # with root-owned immutable bootstrap files on installed servers.
    receipt = io.StringIO()
    with contextlib.redirect_stdout(receipt):
        bundle.build(output)
    shutil.copyfile(Path(__file__).resolve().parents[1] / 'setup/system_packages.py', output / 'install/system_packages.py')
    lines = receipt.getvalue().splitlines()
    for line in lines[:-1]:
        print(line)
    result = json.loads(lines[-1])
    result['bundleManifestSha256'] = managed_ubuntu(output / 'install', result['bundleManifestSha256'])
    print(json.dumps(result))
