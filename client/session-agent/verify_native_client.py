"""Real PTY checks for the native display client against the Linux pilot daemon."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import tempfile
import termios
import time


def until(master, marker):
    data=bytearray();deadline=time.monotonic()+5
    while marker not in data:
        remaining=deadline-time.monotonic()
        if remaining<=0 or not select.select([master],[],[],remaining)[0]:
            raise TimeoutError(f'Native client missing {marker!r}; tail={data[-200:]!r}')
        data.extend(os.read(master,65536))
    return data


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--daemon',type=Path,required=True)
    parser.add_argument('--client',type=Path,required=True)
    args=parser.parse_args();binary=args.daemon.resolve();client=args.client.resolve()
    with tempfile.TemporaryDirectory(prefix='cc-native-client-') as name:
        root=Path(name);sock=root/'agent.sock'
        log=(root/'daemon.log').open('w+')
        daemon=subprocess.Popen([str(binary),'serve',str(sock),'1048576','--volatile','--',str(binary),'worker'],stdout=subprocess.PIPE,stderr=log)
        child=None;master=None;slave=None
        try:
            assert select.select([daemon.stdout],[],[],5)[0]
            ready=daemon.stdout.readline();assert ready.startswith(b'READY '),ready
            worker=int(ready.split()[1])
            for attempt in range(2):
                master,slave=pty.openpty()
                fcntl.ioctl(slave,termios.TIOCSWINSZ,struct.pack('HHHH',24,80,640,384))
                saved=termios.tcgetattr(slave)
                child=subprocess.Popen([str(client),str(sock)],stdin=slave,stdout=slave,stderr=slave,start_new_session=True)
                until(master,b'PILOT_READY')
                token=f'native-{attempt}'.encode();os.write(master,b'E '+token+b'\n');until(master,b'ACK '+token)
                if attempt==0:
                    fcntl.ioctl(slave,termios.TIOCSWINSZ,struct.pack('HHHH',37,113,904,592))
                    child.send_signal(signal.SIGWINCH);time.sleep(.03)
                    os.write(master,b'S\n');until(master,b'SIZE 37 113')
                    os.write(master,b'\x1d')
                else:
                    child.terminate()
                assert child.wait(timeout=5)==0
                assert termios.tcgetattr(slave)==saved,'Native client failed to restore terminal settings'
                status=json.loads(subprocess.check_output([str(binary),'inspect',str(sock)],timeout=4))
                assert status['pid']==worker and Path(f'/proc/{worker}').exists(),'Detach changed/killed worker'
                os.close(master);os.close(slave);master=None;slave=None;child=None
            print('Native client: initial snapshot, input/output, real PTY resize, Ctrl-] detach, reattach, SIGTERM and terminal restoration passed; same worker survives')
        finally:
            if child and child.poll() is None:child.kill();child.wait(timeout=3)
            for fd in (master,slave):
                if fd is not None:os.close(fd)
            daemon.terminate()
            try:daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:daemon.kill();daemon.wait(timeout=3)
            daemon.stdout.close();log.close()


if __name__=='__main__':main()
