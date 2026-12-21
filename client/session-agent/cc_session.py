#!/usr/bin/env python3
"""Interactive client for the current Linux user’s ConsoleCrypt session manager."""

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import select
import signal
import socket
import struct
import subprocess
import sys
import termios
import tty
import zlib


def exact(stream, count):
    data = bytearray()
    while len(data) < count:
        block = stream.recv(count - len(data))
        if not block:
            raise EOFError('Agent disconnected')
        data.extend(block)
    return bytes(data)


class AgentStream:
    def __init__(self, path, sequence=0, snapshots=False, compressed=True, large=False):
        self.wire_bytes = 0
        self.compressed = snapshots and compressed

        def connect(magic):
            peer = socket.socket(socket.AF_UNIX)
            try:
                peer.settimeout(10)
                peer.connect(str(path))
                peer.sendall(magic + struct.pack('<Q', sequence))
                self.wire_bytes += 12
                return peer
            except BaseException:
                peer.close()
                raise

        self.wire = 'CCP2' if snapshots else 'CCP1'
        self.data_frames = 0
        self.data_payload_bytes = 0
        self.max_decoded_frame = 0
        self.frame_limit = 16384
        if self.compressed:
            offers = [('CCZ3', 65536), ('CCZ2', 16384)] if large else [('CCZ2', 16384)]
            for protocol, limit in offers:
                self.socket = connect(protocol.encode())
                try:
                    try:
                        first = self.socket.recv(1)
                    except ConnectionResetError:
                        first = b''
                    if not first:
                        self.socket.close()
                        continue
                    if struct.unpack('<BQI', first + exact(self.socket, 12)) != (10, sequence, 0):
                        raise ValueError('Invalid packed handshake')
                    self.wire_bytes += 13
                    self.wire, self.frame_limit = protocol, limit
                    break
                except BaseException:
                    self.socket.close()
                    raise
            else:
                self.compressed = False
        if not self.compressed:
            self.socket = connect(self.wire.encode())
        self.sequence = sequence
        self.last_size = None

    def send(self, data, kind=16):
        self.socket.sendall(struct.pack('<BI', kind, len(data)) + data)

    def recv(self, timeout=10):
        self.socket.settimeout(timeout)
        header = exact(self.socket, 13)
        kind, sequence, size = struct.unpack('<BQI', header)
        if size > 65536:
            raise ValueError('Unbounded server frame')
        payload = exact(self.socket, size)
        self.wire_bytes += 13 + size
        if kind == 9:
            if not self.compressed or not 4 < size <= self.frame_limit:
                raise ValueError('Unexpected compressed output')
            length, = struct.unpack_from('<I', payload)
            if not 1 <= length <= self.frame_limit:
                raise ValueError('Invalid original frame size')
            decoder = zlib.decompressobj()
            payload = decoder.decompress(payload[4:], length + 1)
            if len(payload) != length or not decoder.eof or decoder.unused_data or decoder.unconsumed_tail:
                raise ValueError('Invalid compressed output')
            kind = 1
        if kind==8:
            if len(payload)!=4:raise ValueError('Invalid snapshot geometry')
            self.last_size=struct.unpack('<HH',payload)
            self.sequence=sequence
            return b''
        if kind in (4, 5):
            self.sequence=sequence
            return payload
        if kind == 3:
            raise ValueError(f'GAP oldest={sequence}, requested={self.sequence}')
        if sequence != self.sequence:
            raise ValueError(f'Output sequence discontinuity: {sequence} != {self.sequence}')
        self.sequence += len(payload)
        if kind == 2:
            raise EOFError('Terminal exited')
        if kind != 1:
            raise ValueError('Unexpected server frame')
        self.data_frames += 1
        self.data_payload_bytes += size
        self.max_decoded_frame = max(self.max_decoded_frame, len(payload))
        return payload

    def close(self):
        self.socket.close()


def attach(path, offset=None, large=False, *, hint=False):
    if not os.isatty(0):
        sys.exit('Run in an interactive terminal')
    stream = AgentStream(path, offset if offset is not None else 2**64-1, snapshots=True, large=large)
    saved = termios.tcgetattr(0)
    resized = True

    def resize_signal(*_):
        nonlocal resized
        resized = True

    old_handler = signal.signal(signal.SIGWINCH, resize_signal)
    try:
        tty.setraw(0)
        if hint:
            print('Ctrl+] detaches and leaves the session running.\r', flush=True)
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


STATE = Path.home() / '.local/state/consolecrypt/ta'
CONTROL = Path.home() / '.local/share/consolecrypt/session-agent/current/cc-terminal-control'


def call(method, sid=None):
    cmd = [str(CONTROL), 'call', str(STATE / 'manager.sock'), 'session.' + method]
    if sid:
        cmd.append(json.dumps({'session': sid}))
    result = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15)
    if result.returncode:
        if method == 'detach' and b'multiple viewers' in result.stderr:
            sys.exit('Multiple viewers attached. Use Ctrl+] in the viewer you want to detach.')
        raise ValueError(f'Cannot {method} session. Check cc-session ls and the agent service.')
    return json.loads(result.stdout)


def sessions():
    try:
        prefs = STATE / 'ui.json'
        labels = {} if prefs.is_symlink() else json.loads(prefs.read_bytes()).get('labels')
    except (OSError, ValueError, AttributeError):
        labels = {}
    rows = {}
    for row in call('list'):
        sid = row['session']
        # The manager also runs non-interactive automation and CLI tasks.
        if (not re.fullmatch('[a-z0-9]{32}', sid) or row.get('mode') != 'disk'
                or len(row['command']) != 1 or (STATE / 'tasks' / sid).exists()):
            continue
        label = labels.get(sid) if isinstance(labels, dict) else None
        row['label'] = label if isinstance(label, str) else ''
        rows[sid] = row
    return rows


def resolve(rows, target):
    if target in rows:
        return target
    matches = [sid for sid, row in rows.items()
               if target and (row['label'] == target or sid.startswith(target))]
    if not matches:
        sys.exit('No matching session. Run cc-session ls.')
    if len(matches) != 1:
        sys.exit('Ambiguous session. Use a longer ID from cc-session ls.')
    return matches[0]


def show_sessions(rows):
    if not rows:
        print('No interactive sessions.')
        return
    width = 8
    while len({sid[:width] for sid in rows}) < len(rows):
        width += 1
    print(f'{"ID":<{width}}  {"STATUS":<9}  NAME')
    for sid, row in rows.items():
        status = 'ended'
        if row['running']:
            try:
                state = call('get', sid)['state']
                if not state['eof']:
                    status = 'attached' if state['connections']['attached'] else 'detached'
            except ValueError:
                status = 'unknown'
        label = ''.join(ch for ch in row['label'] if ch.isprintable())
        print(f'{sid[:width]}  {status:<9}  {label}')


def main():
    parser = argparse.ArgumentParser(
        prog='cc-session', description='ConsoleCrypt SSH sessions for this Linux user.',
        epilog='Use a name or unique ID prefix. Ctrl+] leaves the shell running.')
    commands = parser.add_subparsers(dest='command')
    commands.add_parser('ls', aliases=['list', 'list-sessions'], help='list interactive sessions')
    for name, aliases, help_text in (
        ('attach', ['a', 'attach-session'], 'open a session here'),
        ('detach', ['d', 'detach-client'], 'disconnect the sole viewer and keep the shell running'),
        ('kill', ['kill-session'], 'end the session for everyone after confirmation'),
    ):
        command = commands.add_parser(name, aliases=aliases, help=help_text, description=help_text)
        command.set_defaults(action=name)
        group = command.add_mutually_exclusive_group(required=True)
        group.add_argument('target', nargs='?', metavar='SESSION')
        group.add_argument('-t', dest='named', metavar='SESSION')
    args = parser.parse_args()
    if not CONTROL.is_file() or not (STATE / 'manager.sock').is_socket():
        sys.exit('Agent unavailable. Check your SSH user and systemctl --user status consolecrypt-session-agent.')
    rows = sessions()
    if not hasattr(args, 'action'):
        return show_sessions(rows)
    sid = resolve(rows, args.named or args.target)
    if args.action == 'kill':
        if not sys.stdin.isatty() or not sys.stdout.isatty():
            sys.exit('Confirm termination from an interactive terminal.')
        label = ''.join(ch for ch in rows[sid]['label'] if ch.isprintable())
        if input(f'End {label} ({sid}) for all viewers? Type yes to confirm: ') != 'yes':
            sys.exit('Cancelled.')
        call('close', sid)
        print('Closed', sid)
    elif args.action == 'detach':
        result = call('detach', sid)
        print('Detached.' if result['state']['requested'] else 'No viewer attached.')
    else:
        if not sys.stdin.isatty() or not sys.stdout.isatty():
            sys.exit('Run attach in an interactive terminal.')
        path = STATE / sid / 'data.sock'
        if call('attach', sid)['socket'] != str(path):
            sys.exit('Unexpected session socket.')
        attach(str(path), hint=True)


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, EOFError, subprocess.SubprocessError) as error:
        sys.exit(f'cc-session: {error or "Disconnected"}')
