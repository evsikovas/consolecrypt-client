#!/usr/bin/env python3
"""Exercise inline graphics through the packaged application's Terminal Only shell."""
import argparse
import os
from pathlib import Path
import re
import select
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import time

# Same 16x24 red/green PNG used by the terminal renderer's pixel test.
PNG = b"iVBORw0KGgoAAAANSUhEUgAAABAAAAAYCAIAAAB8wupbAAAALUlEQVR4nGP8z4AdMOKQYGIgETCNaiACMBGjCBmMaiAGMBGlCgmMaiAG0D6UAIPJAi/CzUhrAAAAAElFTkSuQmCC"


def reply(fd, request, pattern, timeout=10):
    os.write(fd, request)
    data = b""
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        if select.select([fd], [], [], max(0, until - time.monotonic()))[0]:
            data += os.read(fd, 4096)
            match = re.search(pattern, data)
            if match:
                return match.groups()
    raise RuntimeError(f"Timed out waiting for {pattern!r} in the packaged terminal")


def time_imgcat(fd, imgcat, image):
    results = []
    for mode in ([], ["--legacy"]):
        command = ["/bin/bash", imgcat, *mode, "-W", "2", "-H", "3", "-s", image]
        start = time.monotonic()
        subprocess.run(command, stdin=fd, stdout=subprocess.DEVNULL, check=True, timeout=90)
        sender = time.monotonic() - start
        os.write(fd, b"\x1b[2J\x1b[H")
        start = time.monotonic()
        subprocess.run(command, stdin=fd, stdout=fd, check=True, timeout=90)
        sent = time.monotonic() - start
        # imgcat adds a line feed after the image. Only the completed decode
        # advances the terminal three rows before that line feed and this query.
        row, = reply(fd, b"\r\x1b[6n", rb"\x1b\[(\d+);1R", timeout=45)
        if int(row) != 4:
            raise RuntimeError(f"Image did not occupy its three rows: cursor row {row!r}")
        results.append(f"imgcat {'--legacy' if mode else 'multipart'}: "
                       f"command {sent:.3f}s, terminal ready {time.monotonic() - start:.3f}s, "
                       f"command to /dev/null {sender:.3f}s")
    return f"{image.stat().st_size} bytes, " + "; ".join(results)


def probe(imgcat=None, image=None):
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
            if os.environ.get("CC_PROBE_IMAGE"):
                # The last real imgcat command in .zshrc must already have been
                # decoded and moved the cursor through its three image rows.
                row, = reply(fd, b"\r\x1b[6n", rb"\x1b\[(\d+);1R")
                if int(row) != 4:
                    raise RuntimeError(f"Interactive imgcat did not advance to row 4: {row!r}")
            st = b"\x1b\\"
            reply(fd, b"\x1b_Ga=q,f=32,s=1,v=1,i=99;AAAAAA==" + st, rb"\x1b_Gi=99;OK\x1b\\")
            reply(fd, b"\x1b_Ga=T,f=100,i=100;" + PNG + st, rb"\x1b_Gi=100;OK\x1b\\")
            # Force an exact 2x3-cell placement, then ask the live terminal where its cursor ended.
            os.write(fd, b"\x1b[H\x1b]1337;File=inline=1;width=2;height=3;preserveAspectRatio=0:" + PNG + b"\x07")
            row, col = reply(fd, b"\x1b[6n", rb"\x1b\[(\d+);(\d+)R")
            if (int(row), int(col)) != (3, 3):
                raise RuntimeError(f"Expected imgcat cursor at (3, 3), got {(row, col)!r}")
            message = f"Kitty and imgcat accepted by Terminal Only at {cols}x{rows} cells, {w}x{h} pixels"
            return message + ("\n" + time_imgcat(fd, imgcat, image) if imgcat else "")
        finally:
            termios.tcsetattr(fd, termios.TCSANOW, attrs)


def check_app(app, imgcat=None, image=None, launcher=None):
    exe = app.resolve() / "Contents/MacOS/ConsoleCrypt"
    with tempfile.TemporaryDirectory(prefix="cc-terminal-images-") as work:
        root = Path(work)
        result = root / "probe-result"
        command = [sys.executable, str(Path(__file__).resolve()), "--probe", str(result)]
        # Exercise the user's login flow, including a custom ZDOTDIR and PATH
        # rebuilt by .zshrc. The pinned external sender has no alias or patches.
        (root / ".zshenv").write_text("export CC_PROBE_USER_INIT=loaded\n")
        startup = ""
        if imgcat:
            (root / "bin").mkdir()
            binary = root / "bin/imgcat"
            shutil.copyfile(imgcat, binary)
            binary.chmod(0o755)
            startup = """
export PATH="$ZDOTDIR/bin:$PATH"
fail_probe() { print -r -- "ERROR $1" > "$ZDOTDIR/probe-result"; exit 1; }
[[ $CC_PROBE_USER_INIT == loaded && $+functions[imgcat] == 1 ]] || fail_probe "missing user init or imgcat integration"
zmodload zsh/datetime
imgcat "$CC_PROBE_IMAGE" > "$ZDOTDIR/automatic" || fail_probe "automatic sender failed"
command imgcat --legacy "$CC_PROBE_IMAGE" > "$ZDOTDIR/legacy" || fail_probe "legacy sender failed"
cmp -s "$ZDOTDIR/automatic" "$ZDOTDIR/legacy" || fail_probe "plain imgcat did not send the legacy protocol"
for mode in automatic legacy; do
  printf '\\033[2J\\033[H'
  started=$EPOCHREALTIME
  if [[ $mode == automatic ]]; then
    imgcat -W 2 -H 3 -s "$CC_PROBE_IMAGE"
  else
    command imgcat --legacy -W 2 -H 3 -s "$CC_PROBE_IMAGE"
  fi || fail_probe "terminal transfer failed"
  printf '%s %.3fs\\n' "$mode" "$((EPOCHREALTIME - started))" >> "$ZDOTDIR/sender-times"
done
"""
        (root / ".zshrc").write_text(startup + "exec " + shlex.join(command) + "\n")
        env = dict(os.environ, HOME=work, ZDOTDIR=work, SHELL="/bin/zsh", CONSOLECRYPT_DATA_DIR=str(root / "data"))
        if image:
            env["CC_PROBE_IMAGE"] = str(image.resolve())
        launch = [str(exe), "--terminal-only"]
        if launcher:
            launch = ["/usr/bin/open", "-n", "-a", str(launcher.resolve())]
            for name in ("ZDOTDIR", "HOME", "SHELL", "CONSOLECRYPT_DATA_DIR", "CC_PROBE_IMAGE"):
                if name in env:
                    launch.extend(["--env", f"{name}={env[name]}"])
        with subprocess.Popen(launch, env=env) as process:
            try:
                for _ in range(5000 if imgcat else 600):
                    # The standalone app exits with its shell. Check the result
                    # after polling so a fast exit cannot race the atomic rename.
                    status = process.poll()
                    if result.exists():
                        message = result.read_text()
                        if not message.startswith("OK "):
                            raise RuntimeError(message)
                        print(message, flush=True)
                        if imgcat:
                            print("Interactive zsh, seconds to send:", (root / "sender-times").read_text().strip())
                        return
                    # The Finder launcher hands off to the real app and exits.
                    if status is not None and (not launcher or status != 0):
                        raise RuntimeError(f"Terminal Only exited with status {status}")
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
    parser.add_argument("--launcher", type=Path, help="Open the packaged Terminal launcher through Launch Services")
    parser.add_argument("--imgcat", type=Path, help="iTerm2 imgcat script to benchmark")
    parser.add_argument("--image", type=Path, help="image for the imgcat benchmark")
    args = parser.parse_args()
    if bool(args.imgcat) != bool(args.image):
        parser.error("--imgcat and --image must be specified together")
    if args.app:
        check_app(args.app, args.imgcat, args.image, args.launcher)
    else:
        try:
            message = "OK " + probe(args.imgcat, args.image)
        except Exception as error:
            message = f"ERROR {error}"
        temporary = args.probe.with_suffix(".tmp")
        temporary.write_text(message)
        temporary.replace(args.probe)
