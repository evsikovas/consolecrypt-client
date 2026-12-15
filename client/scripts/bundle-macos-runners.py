#!/usr/bin/env python3
"""Stage one verified set of Linux Runner packages before signing a universal app."""
import hashlib
import json
from pathlib import Path
import re
import shutil
import sys


def stage(source: Path, destination: Path) -> None:
    catalog = json.loads((source / "catalog.json").read_text(encoding="utf-8"))
    if not catalog or set(catalog) != {p.stem for p in source.glob("*.tgz")}:
        raise ValueError("Incomplete Runner catalog")
    destination.mkdir(parents=True, exist_ok=False)
    for name, entry in catalog.items():
        if not re.fullmatch(r"[a-z0-9._-]+", name):
            raise ValueError("Invalid Runner name")
        src = source / f"{name}.tgz"
        if src.is_symlink() or not src.is_file() or not 0 < src.stat().st_size <= 64 * 1024**2:
            raise ValueError(f"Invalid Runner archive for {name}")
        dst = destination / src.name
        shutil.copyfile(src, dst)
        if hashlib.sha256(dst.read_bytes()).hexdigest() != entry["sha256"]:
            raise ValueError(f"Runner checksum mismatch for {name}")
    print(f"Verified {len(catalog)} shared macOS Runner resources")


if __name__ == "__main__":
    stage(Path(sys.argv[1]), Path(sys.argv[2]))
