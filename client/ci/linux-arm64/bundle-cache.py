"""Bind cached native binaries to their product source before repackaging."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

PRODUCT_PATHS = ('client/flutter', 'client/rust', 'crates', 'client/packaging',
                 'LICENSE', 'rust-toolchain.toml')


def trees(repo, source):
    if not re.fullmatch(r'[0-9a-f]{40}', source):
        raise ValueError('Expected a full source commit SHA')
    return {p: subprocess.check_output(['git', '-C', str(repo), 'rev-parse',
                                      f'{source}:{p}'], text=True).strip()
            for p in PRODUCT_PATHS}


def hashes(bundle):
    result = {}
    for path in sorted(bundle.rglob('*')):
        if path.is_symlink():
            raise ValueError('Cached bundle must not contain symlinks')
        if path.is_file():
            digest = hashlib.sha256()
            with path.open('rb') as stream:
                for block in iter(lambda: stream.read(1024 * 1024), b''):
                    digest.update(block)
            result[path.relative_to(bundle).as_posix()] = digest.hexdigest()
    if not result or 'consolecrypt-cli' not in result:
        raise ValueError('No complete cached native bundle')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('record', 'verify'))
    parser.add_argument('--repo', type=Path, required=True)
    parser.add_argument('--bundle', type=Path, required=True)
    parser.add_argument('--manifest', type=Path, required=True)
    parser.add_argument('--source', required=True)
    args = parser.parse_args()
    expected = trees(args.repo, args.source)
    head = subprocess.check_output(['git', '-C', str(args.repo), 'rev-parse', 'HEAD'], text=True).strip()
    if expected != trees(args.repo, head):
        raise ValueError('Product source differs; a native rebuild is required')
    actual = hashes(args.bundle.resolve())
    if args.mode == 'record':
        args.manifest.write_text(json.dumps({'source': args.source, 'trees': expected,
                                            'files': actual}, indent=2) + '\n')
    else:
        recorded = json.loads(args.manifest.read_text())
        if (recorded.get('source') != args.source or recorded.get('trees') != expected
                or recorded.get('files') != actual):
            raise ValueError('Cached binary provenance or hashes do not match')
    print(f'Cached native bundle {args.mode}: {args.source}, {len(actual)} files')


if __name__ == '__main__':
    main()
