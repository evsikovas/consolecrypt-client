"""Verify the bundled Linux programs and their matching source checkout."""
import hashlib
import json
from pathlib import Path
import tarfile


ROOT = Path(__file__).resolve().parent
BUNDLE = ROOT / "bundle"
ARCHIVE = BUNDLE / "linux-agent-10bdc381d8c4.tgz"
EXPECTED_SHA256 = "eb61708301f91b10979b4d7b18636f990a844593f8e5b6c69386272304627715"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def verify():
    require(digest(ARCHIVE.read_bytes()) == EXPECTED_SHA256, "archive checksum mismatch")
    with tarfile.open(ARCHIVE) as archive:
        manifest_bytes = archive.extractfile("manifest.json").read()
        require(manifest_bytes == (BUNDLE / "linux-agent-manifest.json").read_bytes(),
                "manifest differs from bundle")
        manifest = json.loads(manifest_bytes)
        sources = archive.extractfile("build-inputs.sha256").read()
        require(digest(sources) == manifest["source_inputs_sha256"], "source manifest checksum mismatch")
        require(sources == (BUNDLE / "linux-agent-build-inputs.sha256").read_bytes(),
                "source manifest differs from bundle")
        for line in sources.decode("utf-8").splitlines():
            expected, name = line.split("  ", 1)
            path = (ROOT / name).resolve()
            require(path.is_relative_to(ROOT), f"invalid source path {name}")
            data = path.read_bytes().replace(b"\r\n", b"\n")
            require(expected in (digest(data), digest(data.replace(b"\n", b"\r\n"))),
                    f"source checksum mismatch: {name}")
        programs = {"cc-terminal-agent-pilot", "cc-terminal-control"}
        targets = {"x86_64-unknown-linux-gnu": 62, "aarch64-unknown-linux-gnu": 183}
        seen = set()
        for entry in manifest["assets"]:
            name, target = entry["name"], entry["target"]
            require(name in programs and target in targets, "unexpected program or architecture")
            require((name, target) not in seen, "duplicate asset")
            seen.add((name, target))
            data = archive.extractfile(entry["path"]).read()
            require(len(data) == entry["bytes"] and digest(data) == entry["sha256"],
                    f"binary checksum mismatch: {name} ({target})")
            require(data[:6] == b"\x7fELF\x02\x01" and
                    int.from_bytes(data[18:20], "little") == targets[target],
                    f"ELF architecture mismatch: {name} ({target})")
        require(seen == {(name, target) for name in programs for target in targets}, "missing asset")
    print(f"Verified {len(sources.splitlines())} sources and {len(seen)} Linux binaries")


def verify_compat():
    release = '12291178b2b7014d'
    name = 'linux-agent-' + release
    compat = BUNDLE / (name + '.tgz')
    expected = '443028b4472320ffbbee23e85590a4d60acd1e0eb2a3b8fed9ae8b692cbcc43b'
    require(digest(compat.read_bytes()) == expected, 'compatibility archive checksum mismatch')
    with tarfile.open(compat) as archive:
        raw = archive.extractfile('manifest.json').read()
        require(raw == (BUNDLE / (name + '.json')).read_bytes(), 'compatibility manifest mismatch')
        metadata = json.loads(raw)
        originals = json.loads((BUNDLE / 'linux-agent-manifest.json').read_bytes())
        require(metadata['source_inputs_sha256'] == originals['source_inputs_sha256'] and
                metadata['source_revision'] == originals['source_revision'] and metadata['release'] == release,
                'compatibility source or release mismatch')
        for item in metadata['assets']:
            data = archive.extractfile(item['path']).read()
            require(item['bytes'] == len(data) and item['sha256'] == digest(data) and
                    item['target'] == 'x86_64-unknown-linux-gnu' and data[:6] == b'\x7fELF\x02\x01' and
                    int.from_bytes(data[18:20], 'little') == 62, 'invalid GNU 2.17 binary')
    print('Verified both GNU 2.17 terminal binaries')


if __name__ == "__main__":
    verify()
    verify_compat()
