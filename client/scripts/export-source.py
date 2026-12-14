#!/usr/bin/env python3
"""Export buildable public sources without private repository history or caches.

Read regular files from the HEAD commit, including their executable mode.
The destination must be new; this tool cannot overwrite an existing checkout.
"""
from __future__ import annotations

import argparse
from pathlib import Path, PurePosixPath
import shutil
import subprocess
from typing import Callable

ROOT_FILES = {
    'README.md', 'SECURITY.md', 'LICENSE', 'AUTHORS', 'PROTOCOL_CHANGELOG.md',
    '.gitignore', '.gitattributes', '.dockerignore', '.gitlab-ci.yml',
    'rust-toolchain.toml',
}
CLI_SKILL = 'skills/cc-cli/SKILL.md'
PUBLIC_DOCUMENTS = {
    'server/deploy/native/README.md',
    'runner/deployment/README.md',
    'runner/vendor/README.md',
    'client/rust/rdp-core/vendor/PROVENANCE.md',
    'client/rust/terminal-core/vendor/PROVENANCE.md',
    # These public upstream files are compile-time include_str! inputs.
    'client/flutter/vendor/security/glib/README.md',
    'client/rust/platform-core/vendor/zbus/README.md',
    'client/rust/rdp-core/vendor/ashpd/README.md',
    'client/rust/ssh-core/vendor/ssh-key/README.md',
    'client/rust/cc-cli/tests/fixtures/cc-result-legacy.md',
}
PRIVATE_DIRS = {
    '.git', '.github', '.codex', '.claude', '.agents', '.idea', '.vscode',
    'target', 'build', 'dist', '.dart_tool', '.gradle', '.cxx', 'Pods',
    'ephemeral', '__pycache__', '.dev-mail', 'secrets', '.local',
}
PRIVATE_NAMES = {
    'AGENTS.md', 'CLAUDE.md', '.DS_Store', 'local.properties', 'key.properties',
    '.flutter-plugins', '.flutter-plugins-dependencies', '.env', 'server.json',
    'windows_password.txt',
}
PRIVATE_SUFFIXES = {
    '.key', '.pem', '.p12', '.pfx', '.jks', '.keystore', '.mobileprovision',
    '.db', '.sqlite', '.sqlite3', '.log', '.pyc', '.apk', '.dmg', '.exe',
    '.zip', '.deb', '.rpm', '.dylib', '.dll', '.so', '.a', '.o', '.env',
}

def publishable(name: str) -> bool:
    path = PurePosixPath(name)
    if path.is_absolute() or '..' in path.parts:
        return False
    if name in ROOT_FILES or name == CLI_SKILL:
        return True
    if name.startswith('server/web/') or name.startswith('server/deploy/evsikov.'):
        return False
    if not path.parts or path.parts[0] not in {'client', 'crates', 'server', 'docs', 'runner'}:
        return False
    if path.parts[0] == 'runner' and not (
        name.startswith(('runner/src/', 'runner/setup/', 'runner/deployment/', 'runner/tests/', 'runner/test-fixture/',
                         'runner/vendor/bubblewrap-licenses/'))
        or name in {
            'runner/pyproject.toml', 'runner/environment.json',
            'runner/requirements-linux-x86_64-py312.lock', 'runner/requirements-linux-x86_64-py313.lock',
            'runner/requirements-linux-x86_64-py314.lock',
            'runner/requirements-linux-x86_64-py313-glibc217.lock',
            'runner/requirements-linux-aarch64-py312.lock', 'runner/requirements-linux-aarch64-py313.lock',
            'runner/requirements-darwin-arm64-py312.lock', 'runner/requirements-darwin-arm64-py315.lock',
            'runner/vendor/package_pyyaml.py', 'runner/vendor/pyyaml-6.0.3-py3-none-any.whl',
            'runner/vendor/bubblewrap-debian13-x86_64.gz',
            'runner/vendor/bubblewrap-debian13-aarch64.gz',
            'runner/vendor/bubblewrap-el9-x86_64.gz',
            'runner/vendor/README.md',
        }
    ):
        return False
    if any(part in PRIVATE_DIRS for part in path.parts):
        return False
    if path.name in PRIVATE_NAMES or path.suffix.lower() in PRIVATE_SUFFIXES:
        return False
    lowered_name = path.name.lower()
    if (lowered_name.startswith('.env') or '.env.' in lowered_name) and not lowered_name.endswith('.env.example'):
        return False
    if path.parts[0] == 'docs':
        return name.startswith('docs/public/') or name == 'docs/brand/consolecrypt.svg'
    # Keep only curated user-facing docs; vendored license notices are retained.
    if path.suffix.lower() == '.md':
        return name in PUBLIC_DOCUMENTS or path.name.upper() in {'LICENSE.MD', 'NOTICE.MD', 'COPYING.MD'}
    return True


def copy_committed_sources(root: Path, destination: Path, include: Callable[[str], bool]) -> list[str]:
    if destination.exists() or destination.is_symlink():
        raise ValueError('Choose a new staging directory')
    git = ['git', '--no-replace-objects', '-C', str(root)]
    tree = subprocess.check_output([*git, 'ls-tree', '-rz', '--full-tree', 'HEAD'])
    selected = []
    for entry in tree.split(b'\0'):
        if not entry:
            continue
        header, raw_name = entry.split(b'\t', 1)
        mode, kind, oid = header.split()
        if kind != b'blob' or mode not in (b'100644', b'100755'):
            continue  # Do not dereference symlinks or descend into submodules.
        name = raw_name.decode('utf-8')
        if include(name):
            if '\\' in name or ':' in name or '..' in PurePosixPath(name).parts:
                raise ValueError(f'Unsupported source path: {name}')
            selected.append((name, oid, mode))

    destination.mkdir(parents=True)
    try:
        # One Git process for the entire tree. Stream large binary assets in chunks.
        with subprocess.Popen([*git, 'cat-file', '--batch'], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as blobs:
            try:
                for name, oid, mode in selected:
                    blobs.stdin.write(oid + b'\n')
                    blobs.stdin.flush()
                    blob_id, kind, size = blobs.stdout.readline().split()
                    if blob_id != oid or kind != b'blob':
                        raise ValueError(f'Expected a committed blob for {name}')
                    target = destination / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with target.open('xb') as output:
                        remaining = int(size)
                        while remaining:
                            chunk = blobs.stdout.read(min(remaining, 1024 * 1024))
                            if not chunk:
                                raise EOFError(f'Incomplete Git blob for {name}')
                            output.write(chunk)
                            remaining -= len(chunk)
                    if blobs.stdout.read(1) != b'\n':
                        raise ValueError(f'Invalid Git blob boundary for {name}')
                    if mode == b'100755':
                        target.chmod(0o755)
                blobs.stdin.close()
                if blobs.wait():
                    raise ValueError('Git could not read the committed source tree')
            finally:
                if blobs.poll() is None:
                    blobs.kill()
    except BaseException:
        shutil.rmtree(destination)
        raise
    return [name for name, _, _ in selected]


def export(root: Path, destination: Path) -> list[str]:
    selected = copy_committed_sources(root, destination, publishable)
    # Guard future public commits too; local internal docs are never removed.
    with (destination / '.gitignore').open('a') as ignore:
        ignore.write('\n# Private development notes do not belong in this public tree.\n'
                     'AGENTS.md\nCLAUDE.md\nCLIENT_*.md\nSERVER_*.md\n'
                     'PARALLEL_*.md\n'
                     '.codex/\n.claude/\n.agents/\ndocs/adr/\ndocs/design/\n')
    return selected


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    files = export(args.root.resolve(), args.output.resolve())
    size = sum((args.output / name).stat().st_size for name in files)
    print(f'Exported {len(files)} files ({size / 1024 / 1024:.1f} MiB) to {args.output}')


if __name__ == '__main__':
    main()
