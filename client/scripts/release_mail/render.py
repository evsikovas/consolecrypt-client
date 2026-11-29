"""Render the English release email locally with Python 3 (no dependencies)."""
import argparse
import json
from email.message import EmailMessage
from html import escape
from pathlib import Path
from string import Template
from urllib.parse import urlsplit

BASE = Path(__file__).resolve().parent
LINKS = ("cover_url", "website_url", "download_url", "telegram_url", "github_url", "notes_url")
ROW = Template("""<tr><td style="padding:13px 0;border-bottom:1px solid #e2e7ee;">
<h3 style="margin:0 0 3px;font:bold 16px/22px Arial,sans-serif;color:#172334;">$title</h3>
<p style="margin:0;font:15px/22px Arial,sans-serif;color:#384961;">$body</p></td></tr>""")


def render(release, recipient, unsubscribe_url):
    """Return one individually addressed draft. The caller supplies the current recipient."""
    for key in LINKS:
        url = urlsplit(release[key])
        if url.scheme != "https" or not url.hostname:
            raise ValueError(f"{key} requires an HTTPS URL")
    url = urlsplit(unsubscribe_url)
    if not ((url.scheme == "https" and url.hostname) or (url.scheme == "mailto" and url.path)):
        raise ValueError("Provide an HTTPS or mailto unsubscribe link")
    greeting = "Dear ConsoleCrypt user,"
    rows = release["highlights"]
    fields = {k: escape(v) for k, v in release.items() if isinstance(v, str)}
    fields.update(greeting=escape(greeting), unsubscribe_url=escape(unsubscribe_url))
    fields["highlights"] = "\n".join(
        ROW.substitute(title=escape(item["title"]), body=escape(item["body"])) for item in rows
    )
    html = Template((BASE / "release.html").read_text(encoding="utf-8")).substitute(fields)
    text = "\n\n".join([
        greeting, release["intro"],
        f'Download ConsoleCrypt {release["version"]}: {release["download_url"]}',
        *(f'{item["title"]}\n{item["body"]}' for item in rows),
        f'Full release notes: {release["notes_url"]}',
        f'Website: {release["website_url"]}\nTelegram: {release["telegram_url"]}\nGitHub: {release["github_url"]}',
        f'Unsubscribe from release emails: {unsubscribe_url}',
    ])
    message = EmailMessage()
    message["Subject"] = release["subject"]
    message["To"] = recipient
    if len(message["To"].addresses) != 1 or not message["To"].addresses[0].domain:
        raise ValueError("Each message needs a single recipient")
    message.set_content(text)
    message.add_alternative(html, subtype="html")
    return message


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--to", default="recipient@example.org")
    parser.add_argument("--unsubscribe-url", required=True)
    args = parser.parse_args()
    draft = render(json.loads(args.release.read_text(encoding="utf-8")),
                   args.to, args.unsubscribe_url)
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "release-preview.html").write_text(
        draft.get_body(preferencelist=("html",)).get_content(), encoding="utf-8")
    (args.out / "release-preview.eml").write_bytes(draft.as_bytes())
