#!/usr/bin/env python3
"""Exercise inline graphics through the packaged application's Terminal Only shell."""
import argparse
import os
from pathlib import Path
import re
import select
import struct
import subprocess
import sys
import tempfile
import time

# Same 16x24 red/green PNG used by the terminal renderer's pixel test.
PNG = b"iVBORw0KGgoAAAANSUhEUgAAABAAAAAYCAIAAAB8wupbAAAALUlEQVR4nGP8z4AdMOKQYGIgETCNaiACMBGjCBmMaiAGMBGlCgmMaiAG0D6UAIPJAi/CzUhrAAAAAElFTkSuQmCC"


def reply(fd, request, pattern):
    os.write(fd, request)
    data = b""
    until = time.monotonic() + 10
    while time.monotonic() < until:
        if select.select([fd], [], [], max(0, until - time.monotonic()))[0]:
            data += os.read(fd, 4096)
            match = re.search(pattern, data)
            if match:
                return match.groups()
    raise RuntimeError(f"Timed out waiting for {pattern!r} in the packaged terminal")


def probe():
    import fcntl
    import termios
    import tty

    with open("/dev/tty", "r+b", buffering=0) as device:
        fd = device.fileno()
        attrs = termios.tcgetattr(fd)
        try:
            tty.setraw(fd)
            for _ in range(200):
                rows, cols, w, h = struct.unpack("HHHH", fcntl.ioctl(fd, termios.TIOCGWINSZ, bytes(8)))
                if w > 0 and h > 0 and rows >= 5 and cols >= 3:
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError("The packaged terminal did not pass pixel geometry to zsh")
            st = b"\x1b\\"
            reply(fd, b"\x1b_Ga=q,f=32,s=1,v=1,i=99;AAAAAA==" + st, rb"\x1b_Gi=99;OK\x1b\\")
            reply(fd, b"\x1b_Ga=T,f=100,i=100;" + PNG + st, rb"\x1b_Gi=100;OK\x1b\\")
            # Force an exact 2x3-cell placement, then ask the live terminal where its cursor ended.
            os.write(fd, b"\x1b[H\x1b]1337;File=inline=1;width=2;height=3;preserveAspectRatio=0:" + PNG + b"\x07")
            row, col = reply(fd, b"\x1b[6n", rb"\x1b\[(\d+);(\d+)R")
            if (int(row), int(col)) != (3, 3):
                raise RuntimeError(f"Expected imgcat cursor at (3, 3), got {(row, col)!r}")
            return f"Kitty and imgcat accepted by Terminal Only at {cols}x{rows} cells, {w}x{h} pixels"
        finally:
            termios.tcsetattr(fd, termios.TCSANOW, attrs)


def check_app(app):
    import shlex
    exe = app.resolve() / "Contents/MacOS/ConsoleCrypt"
    with tempfile.TemporaryDirectory(prefix="cc-terminal-images-") as work:
        root = Path(work)
        result = root / "probe-result"
        (root / ".zshrc").write_text(
            "exec " + shlex.join([sys.executable, str(Path(__file__).resolve()), "--probe", str(result)]) + "\n"
        )
        env = dict(os.environ, HOME=work, ZDOTDIR=work, SHELL="/bin/zsh", CONSOLECRYPT_DATA_DIR=str(root / "data"))
        with subprocess.Popen([str(exe), "--terminal-only"], env=env) as process:
            try:
                for _ in range(600):
                    if result.exists():
                        message = result.read_text()
                        if not message.startswith("OK "):
                            raise RuntimeError(message)
                        print(message, flush=True)
                        return
                    if process.poll() is not None:
                        raise RuntimeError(f"Terminal Only exited with status {process.returncode}")
                    time.sleep(0.1)
                raise RuntimeError("The packaged Terminal Only shell did not finish its inline image checks")
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--app", type=Path)
    modes.add_argument("--probe", type=Path)
    args = parser.parse_args()
    if args.app:
        check_app(args.app)
    else:
        try:
            message = "OK " + probe()
        except Exception as error:
            message = f"ERROR {error}"
        temporary = args.probe.with_suffix(".tmp")
        temporary.write_text(message)
        temporary.replace(args.probe)
