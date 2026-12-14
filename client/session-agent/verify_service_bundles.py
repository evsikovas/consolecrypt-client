"""Verify the service packages compiled into the desktop bridge on every platform."""
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import tarfile


ROOT = Path(__file__).resolve().parent / "bundle" / "services"


def sha256_lf(path):
    return hashlib.sha256(path.read_bytes().replace(b'\r\n', b'\n')).hexdigest()


def verify_build_inputs(archive, manifest):
    client = ROOT.parents[2]
    runner = client.parent / 'runner'
    target = manifest['target']
    arch = target['arch']
    runtime = manifest['runtime']
    portable = target['distribution'] == 'portable'
    legacy = portable and target['distributionVersion'] == '3'
    py = ''.join(runtime['python'].split('.')[:2])
    stem = f'requirements-linux-{arch}-py{py}'
    lock = runner / (stem + ('-glibc217' if legacy else '') + '.lock')
    packed = archive.extractfile('install/' + stem + '.lock').read()
    if (sha256_lf(lock) != runtime['dependencyLock']
            or hashlib.sha256(packed).hexdigest() != runtime['dependencyLock']):
        raise ValueError('Runner dependency lock differs from the reviewed inputs')
    if sha256_lf(client / 'rust/Cargo.lock') != manifest['cargoLockSha256']:
        raise ValueError('Rebuild service node from the current Cargo.lock')
    if portable:
        prefix = f'gnu-{arch}-py{py}' + ('-glibc217' if legacy else '')
    else:
        prefix = target['distribution'] + target['distributionVersion'].split('.')[0] + '-' + arch
    pin_path = runner / 'deployment' / (prefix + '-runtime.json')
    pin = json.loads(pin_path.read_bytes())
    if (sha256_lf(pin_path) != manifest['runtimePinSha256']
            or pin['dependency_files_digest'] != runtime['dependencyFilesDigest']
            or pin['environment_digest'] != runtime['environmentDigest']
            or pin['dependency_lock'] != runtime['dependencyLock']
            or pin['helper_digest'] != runtime['helperDigest']):
        raise ValueError('Runner runtime differs from its reviewed receipt')
    import io
    import zipfile
    expected = json.loads((ROOT.parent / 'linux-agent-manifest.json').read_bytes())['assets']
    with zipfile.ZipFile(io.BytesIO(archive.extractfile('install/bundle/session-role.pyz').read())) as role:
        for item in expected:
            if item['target'] == arch + '-unknown-linux-gnu':
                if hashlib.sha256(role.read(item['name'])).hexdigest() != item['sha256']:
                    raise ValueError('Session role contains a stale terminal program')


def verify(root=ROOT):
    catalog = json.loads((root / "catalog.json").read_bytes())
    if not catalog or set(catalog) != {file.stem for file in root.glob("*.tgz")}:
        raise ValueError("the catalog and the packaged archives differ")
    for name, entry in catalog.items():
        if not re.fullmatch(r"[a-z0-9][a-z0-9._-]*", name):
            raise ValueError("invalid package name")
        filename = root / (name + ".tgz")
        if filename.stat().st_size > 64 * 1024**2:
            raise ValueError(f"{name} exceeds the SSH transport limit")
        with filename.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != entry["sha256"]:
                raise ValueError(f"{name} archive checksum mismatch")
        with tarfile.open(filename, "r:gz") as archive:
            files = {}
            total = 0
            for count, item in enumerate(archive):
                path = PurePosixPath(item.name)
                total += item.size
                if (count >= 4096 or total > 200 * 1024**2 or not (item.isfile() or item.isdir())
                        or not path.parts or path.parts[0] != "install" or ".." in path.parts or path in files):
                    raise ValueError(f"{name} contains an unsupported archive entry")
                files[path] = item
            data = archive.extractfile("install/bundle/bundle.json").read()
            manifest = json.loads(data)
            verify_build_inputs(archive, manifest)
            if (hashlib.sha256(data).hexdigest() != entry["manifestSha256"]
                    or manifest["sourceRevision"] != entry["revision"]):
                raise ValueError(f"{name} manifest or source revision mismatch")
            runtime = manifest["runtime"]
            helper = hashlib.sha256()
            prefix = PurePosixPath("install/bundle/runner/consolecrypt_runner")
            runner_sources = {
                path: member for path, member in files.items()
                if path.is_relative_to(prefix) and path.suffix == ".py"
            }
            for path in sorted(runner_sources, key=lambda item: item.as_posix()):
                relative = path.relative_to(prefix).as_posix()
                helper.update(relative.encode())
                helper.update(b"\0")
                with archive.extractfile(runner_sources[path]) as source:
                    helper.update(source.read())
                helper.update(b"\0")
            if helper.hexdigest() != runtime["helperDigest"]:
                raise ValueError(f"{name} has a stale helper digest")
            python = "".join(runtime["python"].split(".")[:2])
            environment_path = prefix / "environments" / f"linux-{manifest['target']['arch']}-py{python}.json"
            with archive.extractfile(files[environment_path]) as source:
                installed = json.loads(source.read())["packages"]
            expected = {"ansible-core": "2.20.11", "ansible-runner": "2.4.3", "ansible-lint": "26.11.0",
                        "cryptography": "50.0.2", "PyYAML": "6.0.3"}
            packages = {
                key: {"expected": value, "actual": installed.get(key.lower()),
                      "compatible": installed.get(key.lower()) == value}
                for key, value in expected.items()
            }
            identity = {
                "helper": "0.1.0", "protocol": 1, "python": runtime["python"], "system": "Linux",
                "machine": manifest["target"]["arch"], "packages": packages, "installed": installed,
                "helper_digest": runtime["helperDigest"], "dependency_lock": runtime["dependencyLock"],
                "dependency_files_digest": runtime["dependencyFilesDigest"],
            }
            encoded = json.dumps(identity, sort_keys=True, ensure_ascii=False, separators=(",", ":"),
                                 allow_nan=False).encode()
            if hashlib.sha256(encoded).hexdigest() != runtime["environmentDigest"]:
                raise ValueError(f"{name} has a stale environment digest")
            target = dict(manifest["target"])
            runner = Path(__file__).resolve().parents[2] / "runner"
            helpers = {"system_packages.py": runner / "setup/system_packages.py",
                       "host_install.py": runner / "deployment/host_install.py"}
            if target.get("distribution") == "portable":
                runtime = "portable_offline_runtime.py" if target["distributionVersion"] == "3" else "portable_runtime.py"
                helpers["portable_runtime.py"] = runner / "deployment" / runtime
            for packaged, original in helpers.items():
                with archive.extractfile("install/" + packaged) as helper:
                    if helper.read().replace(b"\r\n", b"\n") != original.read_bytes().replace(b"\r\n", b"\n"):
                        raise ValueError(f"{name} has a stale {packaged}")
            if target.get("distribution") == "portable":
                if target["distributionVersion"] == "3" or "bootstrapSha256" in entry:
                    with archive.extractfile("install/python-standalone.tar.gz") as runtime:
                        if hashlib.file_digest(runtime, "sha256").hexdigest() != entry.get("bootstrapSha256"):
                            raise ValueError(f"{name} bootstrap interpreter checksum mismatch")
                del target["distribution"]
                del target["distributionVersion"]
            if target != entry["target"]:
                raise ValueError(f"{name} target differs from the verified manifest")
            for relative, expected in manifest["files"].items():
                member = files[PurePosixPath("install", "bundle", relative)]
                with archive.extractfile(member) as original:
                    if (member.size != expected["bytes"]
                            or hashlib.file_digest(original, "sha256").hexdigest() != expected["sha256"]):
                        raise ValueError(f"{name} manifest does not match {relative}")
        print(f"{name}: verified {entry['revision']} and {len(manifest['files'])} payload files")


if __name__ == "__main__":
    verify()
