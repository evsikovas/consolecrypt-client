#!/usr/bin/env python3
"""Owned real-process checks beyond the timing workload."""
import argparse
import fcntl
import os
from pathlib import Path
import pty
import select
import struct
import subprocess
import sys
import termios
import tempfile
import time

from benchmark import AgentStream, Endpoint, acceptance


def read_until(fd, marker, timeout=5):
    data = bytearray()
    deadline = time.monotonic() + timeout
    while marker not in data:
        wait = deadline - time.monotonic()
        if wait <= 0 or not select.select([fd], [], [], max(wait, 0))[0]:
            raise AssertionError(f'No {marker!r}: {bytes(data[-200:])!r}')
        data.extend(os.read(fd, 65536))
    return bytes(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', required=True, type=Path)
    args = parser.parse_args()
    binary = args.binary.resolve()
    print(acceptance(binary))
    for kind, length, payload in ((16, 65537, b''), (255, 0, b''), (17, 4, b'\0' * 4)):
        endpoint = Endpoint(binary, 'agent')
        try:
            endpoint.drain()
            offset = endpoint.stream.sequence
            endpoint.stream.socket.sendall(struct.pack('<BI', kind, length) + payload)
            endpoint.stream.socket.settimeout(2)
            assert endpoint.stream.socket.recv(1) == b'', 'Invalid frame was not rejected'
            endpoint.stream.close()
            endpoint.stream = AgentStream(endpoint.socket_path, offset)
            endpoint.send(b'E after-rejected-frame\n')
            endpoint.until(b'ACK after-rejected-frame')
            print(f'invalid frame {kind}/{length}: rejected, worker still alive')
        finally:
            worker = endpoint.worker_pid
            endpoint.close()
        assert not Path(f'/proc/{worker}').exists(), 'Owned worker survived daemon shutdown'

    endpoint = Endpoint(binary, 'agent')
    client = None
    master, slave = pty.openpty()
    fcntl.ioctl(slave,termios.TIOCSWINSZ,struct.pack('HHHH',24,80,640,384))
    previous = termios.tcgetattr(slave)
    try:
        endpoint.drain()
        offset = endpoint.stream.sequence
        endpoint.stream.close()
        endpoint.stream = None
        client = subprocess.Popen([sys.executable, str(Path(__file__).with_name('attach.py')),
                                   str(endpoint.socket_path), '--offset', str(offset)],
                                  stdin=slave, stdout=slave, stderr=slave)
        # Resize is sent first; command and detach exercise the real manual client.
        deadline = time.monotonic() + 5
        while termios.tcgetattr(slave)[3] & termios.ICANON:
            if client.poll() is not None or time.monotonic() >= deadline:
                raise AssertionError('Manual client did not enter raw mode')
            time.sleep(.01)
        os.write(master, b'E manual-client\n')
        read_until(master, b'ACK manual-client')
        os.write(master, b'\x1d')
        read_until(master, b'Detached. Last received offset:')
        assert client.wait(timeout=3) == 0
        assert termios.tcgetattr(slave) == previous, 'Manual client failed to restore TTY settings'
        print('manual client: input/output, Ctrl-] detach, terminal settings restored')
    finally:
        if client is not None and client.poll() is None:
            client.kill()
            client.wait(timeout=3)
        os.close(master)
        os.close(slave)
        endpoint.close()
    with tempfile.TemporaryDirectory(prefix='cc-pilot-real-shell-') as directory:
        sock = Path(directory) / 'shell.sock'
        daemon = subprocess.Popen([str(binary), 'serve', str(sock), '1048576', '--',
                                   '/bin/bash', '--noprofile', '--norc', '-i'],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        shell = None
        try:
            assert select.select([daemon.stdout], [], [], 5)[0]
            assert daemon.stdout.readline().startswith(b'READY ')
            shell = AgentStream(sock)
            shell.send(b"printf '\\nSHELL_PILOT_OK\\n'\n")
            data = bytearray()
            deadline = time.monotonic() + 5
            while b'\r\nSHELL_PILOT_OK\r\n' not in data:
                assert time.monotonic() < deadline
                data.extend(shell.recv(2))
            print('real bash shell: command executed through agent-owned PTY')
        finally:
            if shell:
                shell.close()
            daemon.terminate()
            try:
                daemon.wait(timeout=3)
            except subprocess.TimeoutExpired:
                daemon.kill()
                daemon.wait(timeout=3)
            daemon.stdout.close()
            daemon.stderr.close()
    print('All real-process checks passed')


if __name__ == '__main__':
    main()
