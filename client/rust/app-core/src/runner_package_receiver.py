"""Receive the desktop's pinned Runner package on a root-owned SSH channel."""
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tarfile
import tempfile


def receive():
    if os.getuid() != 0 or os.geteuid() != 0:
        raise ValueError("service_admin_required")
    bundle_sha, installer_sha, manifest_sha, identity, policy = sys.argv[1:]
    source = sys.stdin.buffer
    installer_size = int.from_bytes(source.read(4), "big")
    if not 0 < installer_size <= 256 * 1024:
        raise ValueError("invalid_package")
    installer = source.read(installer_size)
    if hashlib.sha256(installer).hexdigest() != installer_sha:
        raise ValueError("invalid_package")
    payload = source.read(64 * 1024 * 1024 + 1)
    if len(payload) > 64 * 1024 * 1024 or hashlib.sha256(payload).hexdigest() != bundle_sha:
        raise ValueError("invalid_package")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="consolecrypt-install-", dir="/var/tmp") as workspace:
        root = Path(workspace)
        with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as archive:
            size = 0
            for count, member in enumerate(archive):
                path = PurePosixPath(member.name)
                size += member.size
                if (count >= 4096 or size > 200 * 1024 * 1024 or
                        not path.parts or path.parts[0] != "install" or ".." in path.parts or
                        not (member.isdir() or member.isfile())):
                    raise ValueError("invalid_package")
                target = root.joinpath(*path.parts)
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                with target.open("xb") as out, archive.extractfile(member) as stream:
                    shutil.copyfileobj(stream, out)
                target.chmod(0o700 if member.mode & 0o111 else 0o600)
        directory = root / "install"
        if hashlib.sha256((directory / "bundle/bundle.json").read_bytes()).hexdigest() != manifest_sha:
            raise ValueError("invalid_package")
        entry = directory / "host_install.py"
        entry.write_bytes(installer)
        request = dict(version=1, action="install", identityId=identity,
                       manifestSha256=manifest_sha, allowUbuntuBwrapProfile=policy == "1")
        # All staged files, including the executable and its imports, are root-owned.
        completed = subprocess.run(["/usr/bin/python3", "-I", str(entry)], input=json.dumps(request).encode(),
                                   cwd=directory, env={"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "HOME": "/root",
                                                       "LANG": "C.UTF-8", "DEBIAN_FRONTEND": "noninteractive"},
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=1800)
        if len(completed.stdout) > 32768:
            raise ValueError("installation_failed")
        result = json.loads(completed.stdout)
        if result.get("version") != 1 or completed.returncode and result.get("ok"):
            raise ValueError("installation_failed")
        return result


try:
    print(json.dumps(receive()))
except (OSError, ValueError, EOFError, tarfile.TarError, subprocess.SubprocessError) as error:
    reason = str(error) if str(error) in ("invalid_package", "service_admin_required") else "installation_failed"
    print(json.dumps({"version": 1, "ok": False, "error": reason}))
    sys.exit(1)
