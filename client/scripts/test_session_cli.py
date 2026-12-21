"""Run the user-facing CLI against the Linux agent shipped with ConsoleCrypt."""
import fcntl
import json
import os
from pathlib import Path
import platform
import pty
import runpy
import select
import struct
import subprocess
import sys
import tarfile
import tempfile
import termios
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

CLIENT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform.startswith("linux"), "session host is Linux")
class SessionCli(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="cc-")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.env = dict(os.environ, HOME=tmp.name)
        with patch.dict(os.environ, HOME=tmp.name):
            self.host = runpy.run_path(str(CLIENT / "rust/app-core/src/session_agent_host.py"))
        self.cli = self.home / ".local/bin/cc-session"
        self.root = self.host["ROOT"]
        self.root.mkdir(mode=0o700, parents=True)
        self.system = self.home / "usr/local/bin"
        self.system.mkdir(parents=True)
        self.system_cli = self.system / "cc-session"
        self.assertIsNone(self.host["SYSTEM_BIN"])

    def test_system_link_only_for_root_with_its_own_home(self):
        helper = CLIENT / "rust/app-core/src/session_agent_host.py"
        for uid, account_home, expected in (
                (1000, self.home, None), (0, Path("/root"), None),
                (0, self.home, Path("/usr/local/bin"))):
            with self.subTest(uid=uid, account_home=account_home), patch.dict(os.environ, HOME=str(self.home)), \
                    patch("os.getuid", return_value=uid), \
                    patch("pwd.getpwuid", return_value=SimpleNamespace(pw_dir=str(account_home))):
                self.assertEqual(runpy.run_path(str(helper))["SYSTEM_BIN"], expected)

    def test_update_repairs_missing_link_without_replacing_an_occupied_name(self):
        self.host["publish_cli"]()
        self.assertTrue(self.host["cli_current"]())
        self.assertFalse(self.system_cli.is_symlink())
        with patch.dict(self.host["cli_links"].__globals__, SYSTEM_BIN=self.system):
            self.assertFalse(self.host["cli_current"]())
            self.host["publish_cli"]()
            self.host["publish_cli"]()
            self.assertTrue(self.host["cli_current"]())
            self.assertTrue(self.system_cli.samefile(self.cli))
            self.host["remove_cli"]()
            self.assertFalse(self.system_cli.is_symlink())
            self.assertFalse(self.cli.is_symlink())
            self.system_cli.symlink_to("other-tool")
            self.host["publish_cli"]()
            self.assertTrue(self.host["cli_current"]())
            self.host["remove_cli"]()
            self.assertEqual(os.readlink(self.system_cli), "other-tool")
            self.system_cli.unlink()
            self.system_cli.write_text("existing command")
            self.host["publish_cli"]()
            self.host["remove_cli"]()
            self.assertEqual(self.system_cli.read_text(), "existing command")

    def test_publish_and_remove_preserve_existing_commands(self):
        self.cli.parent.mkdir()
        self.cli.write_text("custom")
        self.host["publish_cli"]()
        self.assertTrue(self.host["cli_current"]())
        self.host["remove_cli"]()
        self.assertEqual(self.cli.read_text(), "custom")

    def test_interactive_sessions(self):
        state = self.host["STATE"]
        state.mkdir(mode=0o700, parents=True)
        binaries = self.root / "current"
        binaries.mkdir(mode=0o700)
        with tarfile.open(CLIENT / "session-agent/bundle/linux-agent-7b9e9711f805.tgz") as archive:
            for name in self.host["PROGRAMS"]:
                file = binaries / name
                file.write_bytes(archive.extractfile(f"linux-{platform.machine()}/{name}").read())
                file.chmod(0o700)
        self.assertFalse(self.host["cli_current"]())
        self.host["publish_cli"]()
        self.host["publish_cli"]()
        self.assertTrue(self.host["cli_current"]())
        manager = subprocess.Popen([binaries/"cc-terminal-control","serve",state,"--daemon",
                                    binaries/"cc-terminal-agent-pilot"], env=self.env, stdout=subprocess.DEVNULL)
        self.addCleanup(manager.wait, timeout=10)
        self.addCleanup(manager.terminate)
        for _ in range(80):
            if (state/"manager.sock").is_socket():
                break
            time.sleep(.05)
        call = self.host["manager_call"]
        sid = "a"*32
        def create(key, mode="disk"):
            call("session.create", dict(session=key, command=["/bin/sh"], mode=mode, cwd=str(self.home)))
        create(sid)
        create("ab"*16)
        create("c"*32, "vt")
        (state/"ui.json").write_text(json.dumps({"labels": {sid:"Build job"}}))
        def cli(*args, ok=True):
            result = subprocess.run([self.cli, *args], env=self.env, capture_output=True, text=True, timeout=8)
            self.assertEqual(result.returncode == 0, ok, result.stderr)
            return result.stdout if ok else result.stderr
        listing = cli("ls")
        self.assertIn("Build job", listing)
        # Simulate an SSH login whose PATH has no ~/.local/bin.
        login = dict(self.env, PATH=str(self.system))
        with self.assertRaises(FileNotFoundError):
            subprocess.check_output(["cc-session", "ls"], env=login, timeout=8)
        with patch.dict(self.host["cli_links"].__globals__, SYSTEM_BIN=self.system):
            self.host["publish_cli"]()
            self.assertEqual(subprocess.check_output(["cc-session", "ls"], env=login, text=True, timeout=8), listing)
        self.assertNotIn("cccccccc", listing)
        self.assertIn("Ambiguous", cli("kill", "-t", "a", ok=False))
        self.assertIn("No matching", cli("detach", "cccccccc", ok=False))
        def terminal(*args):
            master, slave = pty.openpty()
            self.addCleanup(os.close, slave)
            self.addCleanup(os.close, master)
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH",24,80,640,384))
            saved = termios.tcgetattr(slave)
            child = subprocess.Popen([self.cli,*args],env=self.env,stdin=slave,stdout=slave,stderr=slave)
            self.addCleanup(child.wait, timeout=5)
            self.addCleanup(child.terminate)
            def until(marker):
                data = b""
                deadline = time.monotonic() + 6
                while marker not in data and time.monotonic() < deadline:
                    if select.select([master], [], [], .1)[0]:
                        data += os.read(master, 8192)
                    elif child.poll() is not None:
                        break
                self.assertIn(marker, data[-4096:])
            def exited(code=0):
                self.assertEqual(child.wait(timeout=5), code)
                self.assertEqual(termios.tcgetattr(slave), saved)
            return lambda data: os.write(master, data), until, exited
        send, until, exited = terminal("attach", "-t", "Build job")
        until(b"Ctrl+]")
        self.assertIn("attached", cli("ls"))
        send(b"export CC_TEST=saved; echo FIRST.$CC_TEST\r")
        until(b"FIRST.saved")
        send(b"\x1d")
        exited()
        send, until, exited = terminal("a", "aaaa")
        until(b"Ctrl+]")
        send(b"echo NEXT.$CC_TEST\r")
        until(b"NEXT.saved")
        self.assertIn("Detached", cli("detach", "Build job"))
        exited()
        send, until, exited = terminal("kill", "aaaa")
        until(b"Type yes")
        send(b"no\n")
        exited(1)
        self.assertIn("Build job", cli("ls"))
        send, until, exited = terminal("kill-session", "-t", sid)
        until(b"Type yes")
        send(b"yes\n")
        exited()
        self.assertNotIn("Build job", cli("ls"))
        self.assertIn("abababab", cli("ls"))
        self.host["remove_cli"]()
        self.assertFalse(self.cli.is_symlink())


if __name__ == "__main__":
    unittest.main()
