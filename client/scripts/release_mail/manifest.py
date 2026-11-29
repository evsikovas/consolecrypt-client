# SPDX-License-Identifier: AGPL-3.0-only
"""Build the public email announcement asset from the release's English notes."""
import argparse
import json
import re
from pathlib import Path

REPO = "evsikovas/consolecrypt-client"
VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
ASSET = "ConsoleCrypt-release-email.json"


def clean(text):
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)
    return " ".join(text.replace("**", "").replace("`", "").split())


def content(version, notes):
    if not re.fullmatch(VERSION, version):
        raise ValueError("Expected client semver")
    section = re.search(r"^##\s+English[ \t]*\r?\n(.*?)(?=^##\s|\Z)", notes, re.M | re.S)
    if not section:
        raise ValueError("Missing English release notes")
    paragraphs, bullets = [], []
    current = None
    for raw in section[1].strip().splitlines():
        line = raw.strip()
        if not line or line.startswith(("#", "![")) or line == "---":
            current = None
            continue
        if line.startswith(("- ", "* ")):
            bullets.append([line[2:]])
            current = bullets[-1]
        elif current is None:
            paragraphs.append([line])
            current = paragraphs[-1]
        else:
            current.append(line)
    intro = clean(" ".join(paragraphs[0])) if paragraphs else ""
    highlights = []
    for item in bullets:
        text = " ".join(item)
        match = re.match(r"\*\*(.+?)\*\*\s*[:.\-–—]?\s*(.*)", text)
        title, body = (clean(match[1]).rstrip(":."), clean(match[2])) if match else ("", clean(text))
        highlights.append({"title": title, "body": body})
    if not intro and not highlights:
        raise ValueError("Empty English release notes")
    if not intro:
        intro = f"ConsoleCrypt {version} is available to download."
    for paragraph in paragraphs[1:]:
        highlights.append({"title": "", "body": clean(" ".join(paragraph))})
    return {"schema": 1, "version": version, "intro": intro, "highlights": highlights}


def build(version, docs, out):
    if not re.fullmatch(VERSION, version):
        raise ValueError("Invalid version")
    cover = docs / "release-covers" / f"{version}.png"
    if not cover.is_file() or cover.read_bytes()[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Expected the Telegram release cover as a PNG")
    notes = (docs / f"RELEASE_{version.replace('.', '_')}.md").read_text(encoding="utf-8")
    out.write_text(json.dumps(content(version, notes), ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    build(args.version, Path("docs/public"), args.output)
