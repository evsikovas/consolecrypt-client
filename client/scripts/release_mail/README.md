# Client release announcements

The client publish job creates `ConsoleCrypt-release-email.json` from the English notes and checks the PNG used by Telegram. It attaches the announcement to the same GitHub Release as the installers while the release is still a draft.

The public server consumes published stable releases every ten minutes. Preview builds and releases published before the worker was enabled are excluded. Each campaign reads the current verified active users of the public server. Each SMTP message has one recipient and opens with “Dear ConsoleCrypt user,”. Only the release version, copy and links are public. The recipient list and SMTP settings stay on the server.

Install this directory's Python modules and HTML template under `/opt/consolecrypt/release-mail` and the service and timer under `/etc/systemd/system`. Initialize the cut-off once with `worker.py status`, then enable the timer. Keep `/var/lib/consolecrypt-release-mail` across upgrades. The worker uses the public API's existing SMTP configuration.

The unsubscribe link opens a request to the project contact mailbox. Process a request with `python3 worker.py suppress` and supply the sender's address on standard input. The suppression applies to future mail.

Inspect aggregate delivery status with `journalctl -u consolecrypt-release-mail`. A definitive temporary SMTP rejection is retried. After a disconnect with unknown outcome or an interrupted submission, check the relay for the deterministic Message-ID before resetting the corresponding SQLite delivery row. A repeat poll skips accepted recipients.
