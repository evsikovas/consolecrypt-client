#!/usr/bin/env python3
"""Real-process acceptance: control RPC and independent native PTY sessions."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import tempfile
from threading import Barrier
import time

from cc_session import AgentStream, exact


def rpc(path, method, params=None):
    body=json.dumps({'id':123,'method':method,'params':params}).encode()
    with socket.socket(socket.AF_UNIX) as peer:
        peer.settimeout(15);peer.connect(str(path))
        peer.sendall(b'CCC2'+struct.pack('<Q',len(body))+body)
        length,=struct.unpack('<I',exact(peer,4))
        assert 0<length<=8*1024*1024
        response=json.loads(exact(peer,length))
        assert response['id']==123
        if not response['ok']:raise RuntimeError(response['error'])
        return response['result']


def rejects(action):
    try:action()
    except RuntimeError:return
    raise AssertionError('Expected structured API rejection')


def until(stream, token):
    output=bytearray();deadline=time.monotonic()+5
    while token not in output:
        assert time.monotonic()<deadline,token
        output.extend(stream.recv(deadline-time.monotonic()))
    return output


def shared_session(endpoint, first, path, pid):
    def state():
        return rpc(endpoint, 'session.get', {'session': 'one'})['state']

    def wait_viewers(count):
        deadline = time.monotonic() + 5
        while state()['connections']['viewers'] != count:
            assert time.monotonic() < deadline, count
            time.sleep(.02)

    def geometry(viewer, rows, cols):
        viewer.send(struct.pack('<HH', rows, cols), kind=17)

    geometry(first, 42, 91)
    first.send(b'S\n')
    until(first, b'SIZE 42 91')
    second = AgentStream(path, 2**64 - 1, snapshots=True, large=True)
    try:
        until(second, b'ACK api-one')  # Late join gets the current screen.
        wait_viewers(2)
        assert first.wire == 'CCZ2' and second.wire == 'CCZ3'
        rejects(lambda: rpc(endpoint, 'session.detach', {'session': 'one'}))
        geometry(second, 30, 120)
        second.send(b'S\n')
        for stream in (first, second):
            until(stream, b'SIZE 30 91')
        for origin, message in ((first, b'first-writes'), (second, b'second-writes')):
            origin.send(b'E ' + message + b'\n')
            for stream in (first, second):
                until(stream, b'ACK ' + message)
        # Exercise simultaneous PTY writes larger than a single kernel write.
        # Padding is ignored by the worker, so neither short ACK can be confused
        # with data echoed by the terminal or restored from an old snapshot.
        ready = Barrier(2)
        def type_frame(stream, token):
            ready.wait(timeout=5)
            stream.send(b'E' + b' ' * 32768 + token + b'\n')

        with ThreadPoolExecutor(max_workers=2) as pool:
            writes = [pool.submit(type_frame, first, b'parallel-a'),
                      pool.submit(type_frame, second, b'parallel-b')]
            for write in writes:
                write.result(timeout=5)
        for stream in (first, second):
            received = bytearray()
            deadline = time.monotonic() + 5
            while b'ACK parallel-a' not in received or b'ACK parallel-b' not in received:
                assert time.monotonic() < deadline, bytes(received)
                received.extend(stream.recv(deadline-time.monotonic()))
        # Reverse the relative widths at runtime. Both see the same PTY size.
        geometry(first, 50, 140)
        first.send(b'S\n')
        for stream in (first, second):
            until(stream, b'SIZE 30 120')
    finally:
        second.close()
    wait_viewers(1)
    first.send(b'S\n')
    until(first, b'SIZE 50 140')
    first.send(b'E surviving-client\n')
    until(first, b'ACK surviving-client')
    assert state()['worker_pid'] == pid


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--daemon',type=Path,required=True)
    parser.add_argument('--control',type=Path,required=True)
    args=parser.parse_args();daemon=args.daemon.resolve();control=args.control.resolve()
    with tempfile.TemporaryDirectory(prefix='cc-api-') as name:
        root=Path(name);os.chmod(root,0o700)
        log=(root/'manager.log').open('w+')
        process=subprocess.Popen([str(control),'serve',str(root),'--daemon',str(daemon)],stdout=subprocess.PIPE,stderr=log)
        streams=[]
        try:
            assert select.select([process.stdout],[],[],5)[0]
            assert process.stdout.readline().startswith(b'READY ')
            endpoint=root/'manager.sock'
            assert endpoint.stat().st_mode&0o777==0o600
            assert rpc(endpoint,'protocol.info')['data_bypasses_manager']
            cli=json.loads(subprocess.check_output([str(control),'call',str(endpoint),'session.list']))
            assert cli==[]
            command=[str(daemon),'worker']
            rejects(lambda:rpc(endpoint,'session.create',{'session':'../escape','command':command}))
            one=rpc(endpoint,'session.create',{'session':'one','command':command})
            two=rpc(endpoint,'session.create',{'session':'two','command':command,'mode':'vt'})
            assert one['daemon_pid']!=two['daemon_pid']
            assert len(rpc(endpoint,'session.list'))==2
            rejects(lambda:rpc(endpoint,'session.create',{'session':'one','command':command}))
            attached=rpc(endpoint,'session.attach',{'session':'one'})
            viewer=AgentStream(attached['socket'],2**64-1,snapshots=True);streams.append(viewer)
            until(viewer,b'PILOT_READY');viewer.send(b'E api-one\n');until(viewer,b'ACK api-one')
            info=rpc(endpoint,'session.get',{'session':'one'})['state'];pid=info['worker_pid']
            assert info['connections']['attached'] and info['connections']['input_bytes']>=len(b'E api-one\n')
            assert info['connections']['source_bytes']>0
            shared_session(endpoint,viewer,attached['socket'],pid)
            snapshot=rpc(endpoint,'session.snapshot',{'session':'one'})['state']
            assert 'ACK api-one' in snapshot['content'] and snapshot['encoding']=='ansi-utf8'
            assert rpc(endpoint,'session.checkpoint',{'session':'one'})['state']['durable']
            assert rpc(endpoint,'session.detach',{'session':'one'})['state']['requested']
            deadline=time.monotonic()+3
            while rpc(endpoint,'diagnostics.get',{'session':'one'})['state']['connections']['attached']:
                assert time.monotonic()<deadline
                time.sleep(.02)
            viewer.close()
            viewer=AgentStream(attached['socket'],2**64-1,snapshots=True);streams.append(viewer)
            until(viewer,b'ACK api-one');viewer.send(b'E same-worker\n');until(viewer,b'ACK same-worker')
            assert rpc(endpoint,'session.get',{'session':'one'})['state']['worker_pid']==pid
            rejects(lambda:rpc(endpoint,'session.checkpoint',{'session':'two'}))
            rejects(lambda:rpc(endpoint,'unknown.method'))
            with socket.socket(socket.AF_UNIX) as invalid:
                invalid.settimeout(5);invalid.connect(str(endpoint))
                invalid.sendall(b'CCC2'+struct.pack('<Q',65537))
                try:assert not invalid.recv(1)
                except ConnectionResetError:pass
            assert len(rpc(endpoint,'session.list'))==2
            viewer.close()
            assert not rpc(endpoint,'session.close',{'session':'one'})['running']
            assert rpc(endpoint,'session.get',{'session':'two'})['state']['worker_pid']!=pid
            rejects(lambda:rpc(endpoint,'session.create',{'session':'one','command':command}))
            rpc(endpoint,'session.create',{'session':'one','command':command,'resume':True})
            restored=rpc(endpoint,'session.get',{'session':'one'})['state']
            assert restored['restored_bytes']>0 and restored['worker_pid']!=pid
            assert 'ACK same-worker' in rpc(endpoint,'session.snapshot',{'session':'one'})['state']['content']
            # Manager shutdown must stop its owned daemons even with a quiet viewer.
            viewer=AgentStream(root/'one/data.sock',2**64-1,snapshots=True);streams.append(viewer)
            until(viewer,b'ACK same-worker')
            process.terminate();assert process.wait(12)==0
            assert not endpoint.exists()
            print('All control API, ownership, snapshot, detach/reattach and durable resume checks passed')
        finally:
            for stream in streams:stream.close()
            if process.poll() is None:
                process.terminate()
                try:process.wait(12)
                except subprocess.TimeoutExpired:process.kill();process.wait()
            log.seek(0)
            if process.returncode not in (0,-15):print(log.read())
            log.close()


if __name__=='__main__':main()
