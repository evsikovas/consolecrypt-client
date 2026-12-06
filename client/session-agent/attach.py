#!/usr/bin/env python3
"""Manual client for the LOCAL pilot Unix socket. Ctrl-] detaches."""
import argparse
import fcntl
import os
import select
import signal
import struct
import sys
import termios
import tty

from benchmark import AgentStream


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('socket')
    parser.add_argument('--offset', type=int, help='Last fully received byte offset; default: current server screen')
    parser.add_argument('--large-output', action='store_true',
                        help='Request output frames up to 64 KiB for bulk output (default: 16 KiB)')
    args = parser.parse_args()
    if not os.isatty(0):
        parser.error('Run in an interactive terminal')
    stream = AgentStream(args.socket, args.offset if args.offset is not None else 2**64-1, snapshots=True, large=args.large_output)
    saved = termios.tcgetattr(0)
    resized = True

    def resize_signal(*_):
        nonlocal resized
        resized = True

    old_handler = signal.signal(signal.SIGWINCH, resize_signal)
    try:
        tty.setraw(0)
        while True:
            if resized:
                rows, cols, _, _ = struct.unpack('HHHH', fcntl.ioctl(0, termios.TIOCGWINSZ, b'\0' * 8))
                stream.send(struct.pack('<HH', max(rows, 1), max(cols, 2)), kind=17)
                resized = False
            ready, _, _ = select.select([0, stream.socket], [], [], .1)
            if stream.socket in ready:
                try:
                    data = stream.recv(5)
                except EOFError:
                    break
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()
            if 0 in ready:
                data = os.read(0, 4096)
                before, detach, _ = data.partition(b'\x1d')
                if before:
                    stream.send(before)
                if not data or detach:
                    break
    finally:
        termios.tcsetattr(0, termios.TCSADRAIN, saved)
        signal.signal(signal.SIGWINCH, old_handler)
        stream.close()
        print(f'\r\nDetached. Last received offset: {stream.sequence}', file=sys.stderr)


if __name__ == '__main__':
    main()
