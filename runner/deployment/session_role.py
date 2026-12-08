"""Entry point of the reviewed session-role zipapp, run under the selected SSH login."""
import hashlib
import json
import os
from pathlib import Path
import platform
import pwd
import sys
import zipfile

import lifecycle as agent


def run(bundle, operation):
    account = pwd.getpwuid(os.getuid())
    if account.pw_name in ('cc-bg-runner', 'consolecrypt-service') or Path(account.pw_dir) != agent.HOME:
        raise ValueError('select the SSH login for these sessions')
    manifest = json.loads(bundle.read('manifest.json'))
    if manifest['arch'] != platform.machine() or operation not in ('check', 'install'):
        raise ValueError('unsupported session role')
    if 'release' in manifest:
        # Older GNU builds use separate immutable directories for the same protocol.
        if manifest['release'] != '12291178b2b7014d':
            raise ValueError('unknown session release')
        agent.VERSION = manifest['release']
    env = agent.environment()
    if not env['policy']:
        raise ValueError(env['policy_reason'])
    programs = agent.PROGRAMS
    expected = [manifest['assets'][p] for p in programs]
    if env['installed'] and env['version'] == agent.VERSION:
        agent.owned_unit()
        for name, digest in zip(programs, expected):
            if hashlib.sha256((agent.ROOT / 'current' / name).read_bytes()).hexdigest() != digest:
                raise ValueError('installed session binary changed')
        if operation == 'install' and not env['active']:
            agent.dispatch('start', [])
            return True
        return False
    if operation == 'check':
        if env['installed']:
            agent.idle()
        return False
    stage = Path(agent.dispatch('stage', [])['path'])
    try:
        for name in programs:
            with (stage / name).open('xb') as out:
                out.write(bundle.read(name))
        agent.dispatch('install', [stage.name, *expected])
    finally:
        if stage.exists():
            agent.dispatch('discard', [stage.name])
    return True


if __name__ == '__main__':
    os.umask(0o077)
    with zipfile.ZipFile(sys.argv[0]) as package:
        print(json.dumps({'changed': run(package, sys.argv[1])}))
