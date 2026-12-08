"""Verify the service packages compiled into the desktop bridge on every platform."""
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import tarfile


ROOT = Path(__file__).resolve().parent / "bundle" / "services"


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
            if (hashlib.sha256(data).hexdigest() != entry["manifestSha256"]
                    or manifest["sourceRevision"] != entry["revision"]):
                raise ValueError(f"{name} manifest or source revision mismatch")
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
