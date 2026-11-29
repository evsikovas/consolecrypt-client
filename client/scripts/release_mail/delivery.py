# SPDX-License-Identifier: AGPL-3.0-only
"""Durable per-release outbox. Addresses come from the account DB at delivery time."""
import datetime as dt
import hashlib
import json
import smtplib
import sqlite3
from email.utils import formatdate, parseaddr

from manifest import REPO
from render import render

UNSUB = "mailto:i@evsikov.net?subject=Unsubscribe%20from%20ConsoleCrypt%20release%20emails"


def now():
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")


def open_state(path):
    db = sqlite3.connect(path, timeout=5)
    db.executescript("""
        CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS campaign(version TEXT PRIMARY KEY, payload TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS delivery(
            version TEXT NOT NULL, user_id TEXT NOT NULL, status TEXT NOT NULL,
            PRIMARY KEY(version,user_id));
        CREATE TABLE IF NOT EXISTS suppressed(address_hash TEXT PRIMARY KEY);
    """)
    with db:
        db.execute("INSERT OR IGNORE INTO settings VALUES('enabled_at', ?)", (now(),))
    return db


def fingerprint(address):
    return hashlib.sha256(address.strip().casefold().encode()).hexdigest()


def enqueue(db, data, accounts):
    version = data["version"]
    with db:
        if not db.execute("INSERT OR IGNORE INTO campaign VALUES(?,?)",
                          (version, json.dumps(data))).rowcount:
            return
        db.executemany("INSERT INTO delivery VALUES(?,?,'pending')",
                       ((version, uid) for uid in accounts))


def compose(data, address, sender, uid):
    version = data["version"]
    web = "https://consolecrypt.dev"
    github = f"https://github.com/{REPO}"
    fields = dict(data, preheader=data["intro"][:140], subject=f"ConsoleCrypt {version} is here",
                  website_url=web + "/?lang=en", download_url=web + "/download?lang=en",
                  github_url=github, telegram_url="https://t.me/ConsoleCrypt",
                  notes_url=f"{github}/releases/tag/v{version}",
                  cover_alt=f"ConsoleCrypt {version} release announcement",
                  cover_url=f"https://raw.githubusercontent.com/{REPO}/refs/tags/v{version}/docs/public/release-covers/{version}.png")
    msg = render(fields, address, UNSUB)
    msg["From"], msg["Date"] = sender, formatdate(localtime=False)
    msg["Message-ID"] = f"<release-{version}-{fingerprint(uid)[:32]}@consolecrypt.dev>"
    msg["List-Unsubscribe"] = f"<{UNSUB}>"
    return msg


def deliver(db, version, accounts, transport, sender):
    data = json.loads(db.execute("SELECT payload FROM campaign WHERE version=?", (version,)).fetchone()[0])
    suppressed = {row[0] for row in db.execute("SELECT address_hash FROM suppressed")}
    pending = list(db.execute("SELECT user_id FROM delivery WHERE version=? AND status='pending'", (version,)))
    for (uid,) in pending:
        address = accounts.get(uid)
        params = (version, uid)
        if not address or fingerprint(address) in suppressed:
            with db:
                db.execute("UPDATE delivery SET status='skipped' WHERE version=? AND user_id=?", params)
            continue
        try:
            message = compose(data, address, sender, uid)
        except ValueError:
            with db:
                db.execute("UPDATE delivery SET status='rejected' WHERE version=? AND user_id=?", params)
            continue
        # Persist the claim before SMTP. A crash after DATA can have an unknown
        # outcome; that row must not be automatically submitted a second time.
        with db:
            claimed = db.execute("UPDATE delivery SET status='sending' WHERE version=? AND user_id=? AND status='pending'", params).rowcount
        if not claimed:
            continue
        status = "sent"
        try:
            transport.send_message(message, from_addr=parseaddr(sender)[1], to_addrs=[address])
        except smtplib.SMTPRecipientsRefused as exc:
            code = next(iter(exc.recipients.values()))[0]
            status = "pending" if 400 <= code < 500 else "rejected"
        except (smtplib.SMTPDataError, smtplib.SMTPSenderRefused) as exc:
            status = "pending" if 400 <= exc.smtp_code < 500 else "rejected"
        except (OSError, smtplib.SMTPException):
            # Connection loss during SMTP may follow acceptance on the relay.
            with db:
                db.execute("UPDATE delivery SET status='uncertain' WHERE version=? AND user_id=?", params)
            raise RuntimeError("SMTP outcome unknown for an individual delivery") from None
        with db:
            db.execute("UPDATE delivery SET status=? WHERE version=? AND user_id=?", (status, *params))
