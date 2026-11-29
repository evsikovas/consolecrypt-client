# SPDX-License-Identifier: AGPL-3.0-only
import json
import smtplib
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import Mock, patch

from delivery import compose, deliver, enqueue, fingerprint, open_state
from manifest import ASSET, REPO, build, content

BASE = Path(__file__).resolve().parents[3]
SENDER = "ConsoleCrypt <sender@example.org>"


class ReleaseEmailTests(unittest.TestCase):
    def setUp(self):
        self.db = open_state(":memory:")
        self.addCleanup(self.db.close)
        self.data = dict(content("1.2.5", "## English\nReady.\n\n- **SSH.** Multiline\n  details.\n## Русский\nДругое"), date="November 25, 2026")

    def test_actual_release_inputs_and_cover(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / ASSET
            build("1.2.5", BASE / "docs/public", path)
            manifest = json.loads(path.read_text(encoding="utf-8"))
            self.assertEqual(manifest["version"], "1.2.5")
            self.assertIn("TCPdump", manifest["intro"])
            self.assertTrue(any("Kubernetes" in row["title"] for row in manifest["highlights"]))
            with self.assertRaises(ValueError):
                build("1.2.5", Path(tmp), path)
        with self.assertRaises(ValueError):
            content("1.2.5", "## Русский\nЗаметки")

    def test_no_display_name_and_safe_content(self):
        self.data["intro"] = "<script>Example & notes</script>"
        m = compose(self.data, "qa@example.org", SENDER, "user-1")
        self.assertEqual(len(m["To"].addresses), 1)
        for kind in ("html", "plain"):
            body = m.get_body((kind,)).get_content()
            self.assertIn("Dear ConsoleCrypt user,", body)
            self.assertNotIn("Hi Alex,", body)
            self.assertIn("https://t.me/ConsoleCrypt", body)
        self.assertIn("&lt;script&gt;", m.get_body(("html",)).get_content())
        with self.assertRaises(ValueError):
            compose(self.data, "a@example.org,b@example.org", SENDER, "user-1")

    def test_fresh_recipients_and_rerun(self):
        first = {"1":"first@example.org", "2":"second@example.org", "3":"gone@example.org"}
        enqueue(self.db, self.data, first)
        relay = Mock()
        self.db.execute("INSERT INTO suppressed VALUES(?)", (fingerprint(first["2"]),))
        current = {"1":"new@example.org", "2":first["2"]}
        deliver(self.db, "1.2.5", current, relay, SENDER)
        enqueue(self.db, self.data, {"4":"newsignup@example.org"})
        deliver(self.db, "1.2.5", current, relay, SENDER)
        self.assertEqual(relay.send_message.call_count, 1)
        self.assertEqual(relay.send_message.call_args.kwargs["to_addrs"], ["new@example.org"])
        data = dict(self.data, version="1.2.6")
        enqueue(self.db, data, {"4":"newsignup@example.org"})
        deliver(self.db, "1.2.6", {"4":"newsignup@example.org"}, relay, SENDER)
        self.assertEqual(relay.send_message.call_args.kwargs["to_addrs"], ["newsignup@example.org"])

    def test_transient_reply_and_unknown_outcome(self):
        accounts = {"1":"test@example.org"}
        enqueue(self.db, self.data, accounts)
        relay = Mock()
        relay.send_message.side_effect = smtplib.SMTPDataError(451,b"try later")
        deliver(self.db, "1.2.5", accounts, relay, SENDER)
        self.assertEqual(self.db.execute("SELECT status FROM delivery").fetchone()[0], "pending")
        relay.send_message.side_effect = smtplib.SMTPServerDisconnected()
        with self.assertRaises(RuntimeError):
            deliver(self.db, "1.2.5", accounts, relay, SENDER)
        deliver(self.db, "1.2.5", accounts, relay, SENDER)
        self.assertEqual(relay.send_message.call_count, 2)
        self.assertEqual(self.db.execute("SELECT status FROM delivery").fetchone()[0], "uncertain")

    @unittest.skipUnless(__import__("os").name == "posix", "Linux release worker")
    def test_only_new_published_stable_releases(self):
        from worker import discover
        self.db.execute("UPDATE settings SET value='2026-01-01T00:00:00+00:00'")
        url = f"https://github.com/{REPO}/releases/download/v1.2.5/{ASSET}"
        item = dict(tag_name="v1.2.5", published_at="2026-01-02T00:00:00Z",
                    draft=False, prerelease=False, assets=[{"name":ASSET,"browser_download_url":url}])
        items = [dict(item, draft=True), dict(item, prerelease=True), dict(item,published_at="2025-12-01T00:00:00Z"), item]
        with patch("worker.fetch", side_effect=[items, self.data]) as fetch:
            self.assertEqual([d["version"] for d in discover(self.db)], ["1.2.5"])
            self.assertEqual(fetch.call_count, 2)


if __name__ == "__main__":
    unittest.main()
