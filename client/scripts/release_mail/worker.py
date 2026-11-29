# SPDX-License-Identifier: AGPL-3.0-only
"""Consume client release email assets on the public server. Needs only Python 3."""
import argparse
import csv
import datetime as dt
import fcntl
import io
import json
import os
import re
import smtplib
import ssl
import subprocess
import sys
import urllib.request
from contextlib import closing
from pathlib import Path

from delivery import deliver, enqueue, fingerprint, open_state
from manifest import ASSET, REPO, VERSION

STATE = Path(os.environ.get("STATE_DIRECTORY", "/var/lib/consolecrypt-release-mail"))
API = f"https://api.github.com/repos/{REPO}"


def fetch(url, limit):
    request = urllib.request.Request(url, headers={"User-Agent": "ConsoleCrypt-release-mail/1"})
    with urllib.request.urlopen(request, timeout=25) as response:
        data = response.read(limit + 1)
    if len(data) > limit:
        raise ValueError("Release response exceeds limit")
    return json.loads(data)


def discover(db):
    since = dt.datetime.fromisoformat(db.execute("SELECT value FROM settings WHERE key='enabled_at'").fetchone()[0])
    page = 1
    while True:
        releases = fetch(f"{API}/releases?per_page=30&page={page}", 6_000_000)
        for item in releases:
            tag = item["tag_name"]
            if item["draft"] or item["prerelease"] or not re.fullmatch("v" + VERSION, tag):
                continue
            published = dt.datetime.fromisoformat(item["published_at"].replace("Z", "+00:00"))
            if published <= since or db.execute("SELECT 1 FROM campaign WHERE version=?", (tag[1:],)).fetchone():
                continue
            url = f"https://github.com/{REPO}/releases/download/{tag}/{ASSET}"
            if not any(a["name"] == ASSET and a["browser_download_url"] == url for a in item["assets"]):
                raise ValueError(f"Published {tag} has no release email asset")
            data = fetch(url, 250_000)
            if data["schema"] != 1 or data["version"] != tag[1:] or not isinstance(data["intro"], str):
                raise ValueError("Invalid announcement identity")
            rows = data["highlights"]
            if not isinstance(rows, list) or not all(isinstance(row, dict) and
                    all(isinstance(row.get(key), str) for key in ("title", "body")) for row in rows):
                raise ValueError("Invalid announcement highlights")
            yield {"version": tag[1:], "intro": data["intro"], "highlights": rows,
                   "date": published.strftime("%B %d, %Y").replace(" 0", " ")}
        if len(releases) < 30:
            break
        page += 1


def accounts():
    # Only the public deployment DB is queried. No credentials or addresses go to CI.
    cmd = ["docker", "exec", "consolecrypt-api-postgres-1", "psql", "-X", "-q", "-v", "ON_ERROR_STOP=1",
           "-U", "postgres", "-d", "consolecrypt", "-c",
           "COPY (SELECT id,email FROM users WHERE status='active' AND email_verified_at IS NOT NULL) TO STDOUT WITH CSV"]
    result = subprocess.run(cmd, check=True, capture_output=True, timeout=45)
    return dict(csv.reader(io.StringIO(result.stdout.decode("utf-8"))))


def mail_config():
    # Reuse the active public API's SMTP settings, including its TLS policy.
    keys = {"CC_MAIL_FROM","CC_MAIL_TRANSPORT","CC_SMTP_HOST","CC_SMTP_PORT","CC_SMTP_TLS","CC_SMTP_USERNAME","CC_SMTP_PASSWORD"}
    values = json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .Config.Env}}",
                                                "consolecrypt-api-server-1"], timeout=15))
    cfg = {key: val for key, val in (v.split("=", 1) for v in values) if key in keys}
    if cfg.get("CC_MAIL_TRANSPORT") != "smtp":
        raise ValueError("Public SMTP transport is unavailable")
    return cfg


def smtp(cfg):
    mode = cfg.get("CC_SMTP_TLS", "starttls")
    context = ssl.create_default_context()
    host, port = cfg["CC_SMTP_HOST"], int(cfg.get("CC_SMTP_PORT", "587"))
    if mode == "tls":
        client = smtplib.SMTP_SSL(host, port, context=context, timeout=25)
    elif mode in ("starttls", "none"):
        client = smtplib.SMTP(host, port, timeout=25)
    else:
        raise ValueError("Unsupported SMTP TLS configuration")
    try:
        if mode == "starttls":
            client.starttls(context=context)
        if cfg.get("CC_SMTP_USERNAME"):
            client.login(cfg["CC_SMTP_USERNAME"], cfg["CC_SMTP_PASSWORD"])
        return client
    except Exception:
        client.close()
        raise


def run(db):
    for data in discover(db):
        enqueue(db, data, accounts())
    versions = db.execute("SELECT DISTINCT version FROM delivery WHERE status='pending' ORDER BY version").fetchall()
    for (version,) in versions:
        eligible = accounts()
        cfg = mail_config()
        with smtp(cfg) as transport:
            deliver(db, version, eligible, transport, cfg["CC_MAIL_FROM"])
    states = dict(db.execute("SELECT status, count(*) FROM delivery GROUP BY status"))
    print("Release mail delivery counts", json.dumps(states, sort_keys=True))
    return bool(states.keys() & {"pending", "sending", "uncertain", "rejected"})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("poll", "suppress", "status"))
    args = parser.parse_args()
    os.umask(0o077)
    STATE.mkdir(parents=True, exist_ok=True)
    with (STATE / "worker.lock").open("a") as lock, closing(open_state(STATE / "state.sqlite")) as db:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if args.action == "poll":
            return int(run(db))
        if args.action == "suppress":
            address = sys.stdin.readline().strip()
            if not re.fullmatch(r"[^\s@]+@[^\s@]+", address):
                raise ValueError("Expected one address on stdin")
            with db:
                db.execute("INSERT OR IGNORE INTO suppressed VALUES(?)", (fingerprint(address),))
        print("Campaigns", db.execute("SELECT count(*) FROM campaign").fetchone()[0])
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        # SMTP and SQL error strings can contain recipient or configuration details.
        print("Release mail worker failed:", type(exc).__name__, file=sys.stderr)
        sys.exit(1)
