"""Check the first hello and every fallback from both shipping viewer entry points."""
import argparse
import os
from pathlib import Path
import pty
import socket
import struct
import subprocess
import sys
import tempfile


def exact(conn, count):
    data = b''
    while len(data) < count:
        part = conn.recv(count - len(data))
        if not part:
            raise EOFError('incomplete test frame')
        data += part
    return data


def check(directory, client, python, large, chain):
    path = directory / 'test.sock'
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(str(path))
        server.listen(1)
        server.settimeout(4)
        cmd = [sys.executable, str(Path(__file__).with_name('attach.py'))] if python else [str(client)]
        cmd += (['--large-output'] if large else []) + [str(path)]
        cmd += ['--offset', '37'] if python else ['37']
        master, slave = pty.openpty()
        try:
            with subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=subprocess.PIPE) as proc:
                try:
                    for idx, magic in enumerate(chain):
                        conn, _ = server.accept()
                        with conn:
                            conn.settimeout(3)
                            assert exact(conn, 12) == magic.encode() + struct.pack('<Q', 37)
                            if idx + 1 != len(chain):
                                continue
                            if magic != 'CCP2':
                                conn.sendall(struct.pack('<BQI', 10, 37, 0))
                            assert exact(conn, 5) == struct.pack('<BI', 17, 4)
                            exact(conn, 4)
                            conn.sendall(struct.pack('<BQI', 2, 37, 0))
                            assert proc.wait(3) == 0, proc.stderr.read()
                finally:
                    if proc.poll() is None:
                        proc.kill()
        finally:
            os.close(master)
            os.close(slave)
            path.unlink()
    print(('python' if python else 'native'), ('explicit' if large else 'default'), ' -> '.join(chain))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--client', required=True, type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
        for python in (False, True):
            for large, chain in ((False, ['CCZ2']), (False, ['CCZ2','CCP2']),
                                 (True, ['CCZ3']), (True, ['CCZ3','CCZ2']),
                                 (True, ['CCZ3','CCZ2','CCP2'])):
                check(Path(tmp), args.client.resolve(), python, large, chain)
