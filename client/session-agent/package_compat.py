"""Package the GNU 2.17 terminal binaries built from the bundled source revision."""
import argparse
import gzip
import io
import json
from pathlib import Path
import tarfile

from verify_bundle import BUNDLE, digest, require, verify


VERSION = '12291178b2b7014d'
ARCHIVE = BUNDLE / ('linux-agent-' + VERSION + '.tgz')
MANIFEST = BUNDLE / ('linux-agent-' + VERSION + '.json')
PROGRAMS = ('cc-terminal-agent-pilot', 'cc-terminal-control')


def build(inputs):
    verify()
    original = json.loads((BUNDLE / 'linux-agent-manifest.json').read_bytes())
    assets = []
    bodies = {}
    for name in PROGRAMS:
        body = (inputs / name).read_bytes()
        require(body[:6] == b'\x7fELF\x02\x01' and int.from_bytes(body[18:20], 'little') == 62,
                'unexpected ELF target')
        path = 'linux-x86_64/' + name
        assets.append(dict(name=name, path=path, target='x86_64-unknown-linux-gnu',
                           sha256=digest(body), bytes=len(body)))
        bodies[path] = body
    require(digest(b''.join(bytes.fromhex(item['sha256']) for item in assets))[:16] == VERSION,
            'compatibility release checksum mismatch')
    manifest = dict(format=1, release=VERSION, source_revision=original['source_revision'],
                    source_inputs_sha256=original['source_inputs_sha256'], rustc=original['rustc'],
                    linker='GCC 10 on manylinux2014 x86-64, GNU libc 2.17',
                    profile='release --offline --locked --bins; target-cpu=x86-64, strip=symbols',
                    assets=assets)
    bodies['manifest.json'] = (json.dumps(manifest, indent=2) + '\n').encode()
    with ARCHIVE.open('wb') as raw, gzip.GzipFile(filename='', mode='wb', fileobj=raw,
                                                  mtime=0) as compressed, tarfile.open(
            fileobj=compressed, mode='w|', format=tarfile.GNU_FORMAT) as archive:
        for key, body in sorted(bodies.items()):
            item = tarfile.TarInfo(key)
            item.mode = 0o644 if key.endswith('.json') else 0o755
            item.size = len(body)
            archive.addfile(item, io.BytesIO(body))
    MANIFEST.write_bytes(bodies['manifest.json'])
    print(ARCHIVE.name, digest(ARCHIVE.read_bytes()))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('inputs', type=Path)
    build(parser.parse_args().inputs)
