"""Own one private stdio Node per immediate run while the SSH client is away."""
import asyncio
import contextlib
import os
from pathlib import Path
import shutil
import socket
import stat
import struct
import sys
import time
import uuid

from ..artifact_retention import SECONDS as HISTORY_SECONDS, timestamp, validate_state
from ..errors import RunnerError
from ..protocol import MAX_FRAME_BYTES, decode, encode

MAX_ACTIVE = 4
MAX_RETAINED = 128
MAX_CONNECTIONS = 12
PREPARE_SECONDS = 600
RUNTIME = Path('/run/consolecrypt-runs')
PYTHON = '/opt/cc-runtime/bin/python'


def check(condition):
    if not condition:
        raise ValueError('run context unavailable')


def run_id(text):
    value = uuid.UUID(text)
    check(str(value) == text and value.version == 7)
    return text


def directory(path):
    info = path.lstat()
    check(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid()
          and stat.S_IMODE(info.st_mode) == 0o700)
    return path


def peer(stream):
    _, uid, _ = struct.unpack('3i', stream.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    check(uid == os.geteuid() and uid != 0)


class Endpoint:
    def __init__(self, identity):
        self.root = directory(RUNTIME / identity)
        self.path = self.root / 'control.sock'
        self.original = self.path.lstat()
        self.check()

    def check(self):
        directory(self.root)
        info = self.path.lstat()
        check(stat.S_ISSOCK(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1
              and stat.S_IMODE(info.st_mode) == 0o600 and os.path.samestat(info, self.original))


def relay(identity, context, create, attach):
    endpoint = Endpoint(identity)
    with socket.socket(socket.AF_UNIX) as stream:
        stream.settimeout(30)
        stream.connect(str(endpoint.path))
        peer(stream)
        endpoint.check()
        stream.sendall((('create ' if create else 'attach ') + run_id(context) + '\n').encode())
        # Consume exactly the handshake bytes. The next frame belongs to the Node.
        check(stream.recv(6, socket.MSG_WAITALL) == b'ready\n')
        if create:
            sys.stdout.buffer.write(b'ready\n')
        else:
            attach(stream, endpoint)


def terminal(path):
    jobs = path / 'runtime' / 'state' / 'jobs'
    if not jobs.exists():
        return None
    with os.scandir(directory(jobs)) as entries:
        job = next(entries, None)
        if job is None:
            return None
        check(next(entries, None) is None)
    check(str(uuid.UUID(job.name)) == job.name)
    filename = directory(jobs / job.name) / 'state.json'
    fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(fd)
        check(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and
              stat.S_IMODE(info.st_mode) == 0o600 and info.st_nlink == 1 and info.st_size <= MAX_FRAME_BYTES)
        value = decode(stream.read(MAX_FRAME_BYTES+1), max_bytes=MAX_FRAME_BYTES)
    validate_state(value)
    check(value['job_id'] == job.name)
    if value['state'] in ('succeeded','failed','cancelled','interrupted','unknown'):
        return value
    return None


class Worker:
    def __init__(self, process):
        self.process = process
        self.gate = asyncio.Lock()
        self.pending_cancelled = False

    async def dispatch(self, frame):
        async with self.gate:
            self.process.stdin.write(encode(frame) + b'\n')
            await self.process.stdin.drain()
            raw = await asyncio.wait_for(self.process.stdout.readline(), 180)
            check(raw.endswith(b'\n') and len(raw) <= MAX_FRAME_BYTES)
            response = decode(raw, max_bytes=MAX_FRAME_BYTES)
            check(response['request_id'] == frame['request_id'])
            if frame['operation'] == 'service_cancel_pending' and response.get('error') is None:
                # The original Node rejects this operation as soon as enrollment
                # has been attempted, even if its acknowledgement was lost.
                self.pending_cancelled = response.get('result') == {'cancellation_requested': True}
            return response

    async def close(self):
        # A clean EOF leaves an enrolled scheduler alive until grant expiry.
        # At a terminal result the one-shot grant is spent. Stop that Node's
        # own scheduler before joining it, even when the grant lasts hours.
        if self.process.returncode is None and not self.pending_cancelled and not self.process.stdin.is_closing():
            response = await self.dispatch(dict(version=1,request_id=str(uuid.uuid4()),
                operation='service_close',body={}))
            check(response.get('error') is None and response.get('result') == {'cancellation_requested': True})
        async with self.gate:
            self.process.stdin.close()
        await asyncio.wait_for(self.process.wait(), 185)


class Supervisor:
    def __init__(self, selected, state):
        self.selected = selected
        self.root = directory(state) / 'runs'
        self.root.mkdir(mode=0o700, exist_ok=True)
        directory(self.root)
        self.workers = {}
        self.stopping = {}
        self.started = set()
        self.managing = asyncio.Lock()
        self.connections = 0

    def paths(self):
        with os.scandir(self.root) as entries:
            paths = []
            for entry in entries:
                check(len(paths) < MAX_RETAINED)
                paths.append(directory(self.root / run_id(entry.name)))
            return paths

    async def start(self, path, fresh):
        check(len(self.workers) < MAX_ACTIVE and path.name not in self.workers)
        env = dict(os.environ, PATH=str(self.selected/'tools') + ':/usr/bin:/bin')
        process = await asyncio.create_subprocess_exec(
            str(self.selected/'cc-service-node'), PYTHON, str(self.selected/'runner'),
            str(path/'runtime'), '--identity-create' if fresh else '--identity-existing',
            str(path/'identities'), path.name, env=env, stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL, limit=MAX_FRAME_BYTES)
        self.workers[path.name] = Worker(process)
        self.started.add(path.name)

    async def create(self, context):
        path = self.root / run_id(context)
        async with self.managing:
            # Only a recent UUID can allocate a new identity. After retention
            # removes an old grant, a delayed create can never resurrect it.
            if path.exists():
                directory(path)
                check(context in self.workers and context not in self.stopping)
                return
            issued = (uuid.UUID(context).int >> 80) / 1000
            check(abs(time.time() - issued) <= PREPARE_SECONDS)
            check(len(self.paths()) < MAX_RETAINED and len(self.workers) < MAX_ACTIVE)
            path.mkdir(mode=0o700)
            (path/'runtime').mkdir(mode=0o700)
            (path/'identities').mkdir(mode=0o700)
            await self.start(path, True)

    def stop_worker(self, context, worker):
        async def stop():
            try:
                await worker.close()
            except (OSError, ValueError, RunnerError, RuntimeError, asyncio.TimeoutError):
                return False
            else:
                self.workers.pop(context)
                return True
            finally:
                self.stopping.pop(context)
        if context not in self.stopping:
            self.stopping[context] = asyncio.create_task(stop())
        return self.stopping[context]

    async def release_cancelled(self, context, worker):
        async with self.managing:
            if self.workers.get(context) is not worker or not worker.pending_cancelled:
                return
            stopped = self.stop_worker(context, worker)
        # Keep the stage directory until expiry. A delayed attach or create
        # must not adopt a newer worker. Acknowledge once this slot is free.
        check(await asyncio.shield(stopped))

    async def maintain(self):
        async with self.managing:
            now = time.time()
            for path in self.paths():
                try:
                    worker = self.workers.get(path.name)
                    enrolled = (path/'identities'/('service-identity-'+path.name)/'enrollment.v1').is_file()
                    expired_stage = not enrolled and now - path.stat().st_mtime > PREPARE_SECONDS
                    result = terminal(path)
                    if worker and (worker.pending_cancelled or worker.process.returncode is not None or result or expired_stage):
                        self.stop_worker(path.name, worker)
                        continue
                    if worker:
                        continue
                    if enrolled and not result:
                        if path.name not in self.started and len(self.workers) < MAX_ACTIVE:
                            await self.start(path, False)
                        continue
                    # Preserve unknown outcomes until someone resolves them. A
                    # visible result lives through reconnects until retirement.
                    if expired_stage or (result and result['state'] != 'unknown' and
                        (now - timestamp(result['updated_at']) >= HISTORY_SECONDS or
                         (result.get('artifact_retirement',{}).get('cause') == 'owner_deleted'
                          and now - result['artifact_retirement']['retired_at'] > 2 * PREPARE_SECONDS))):
                        check(shutil.rmtree.avoids_symlink_attacks)
                        shutil.rmtree(path)
                        self.started.discard(path.name)
                except (OSError, ValueError, RunnerError, RuntimeError, asyncio.TimeoutError):
                    # A partial store denies this context and leaves all others usable.
                    continue

    async def connection(self, reader, writer):
        self.connections += 1
        pending = None
        worker = None
        try:
            check(self.connections <= MAX_CONNECTIONS)
            peer(writer.get_extra_info('socket'))
            hello = await asyncio.wait_for(reader.readuntil(b'\n'), 5)
            check(len(hello) <= 48)
            command, context = hello[:-1].decode('ascii').split(' ')
            run_id(context)
            if command == 'create':
                await self.create(context)
            else:
                check(command == 'attach')
                worker = self.workers.get(context)
                check(worker is not None and context not in self.stopping)
            writer.write(b'ready\n')
            await writer.drain()
            if command == 'create':
                return
            while True:
                raw = await asyncio.wait_for(reader.readline(), 300)
                if not raw:
                    return
                check(raw.endswith(b'\n') and len(raw) <= MAX_FRAME_BYTES)
                frame = decode(raw,max_bytes=MAX_FRAME_BYTES)
                op = frame['operation']
                if op == 'service_bootstrap':
                    schedule = frame['body']['schedule']
                    check(schedule['definition'] == {'version':2,'trigger':'onConfirmation'}
                          and frame['body']['origin']['service_id'] == context)
                if op == 'service_enroll':
                    policy = frame['body']['template']['delegation']['body']
                    check(policy['service_id'] == context and policy['quotas']['max_jobs'] == 1)
                # SSH clients may read or deliver signed owner status. Stopping
                # the durable process belongs to the supervisor's lifecycle.
                check(op != 'service_close')
                reply = await worker.dispatch(frame)
                if worker.pending_cancelled:
                    await self.release_cancelled(context, worker)
                if reply.get('error') is None:
                    if op == 'service_bootstrap':
                        pending = schedule['id']
                    if op in ('service_enroll','service_cancel_pending'):
                        pending = None
                writer.write(encode(reply) + b'\n')
                await writer.drain()
        except (OSError, ValueError, KeyError, TypeError, RunnerError, RuntimeError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError):
            pass
        finally:
            self.connections -= 1
            writer.close()
            if pending and worker:
                with contextlib.suppress(Exception):
                    await worker.dispatch(dict(version=1,request_id=str(uuid.uuid4()),
                        operation='service_cancel_pending',body={'schedule_id':pending}))
                    await self.release_cancelled(context, worker)

    async def serve(self, identity):
        path = directory(RUNTIME / identity) / 'control.sock'
        check(not path.exists())
        await self.maintain()
        server = await asyncio.start_unix_server(self.connection, str(path), limit=MAX_FRAME_BYTES)
        os.chmod(path,0o600)
        async with server:
            while True:
                await asyncio.sleep(3)
                await self.maintain()


def serve(identity, selected, state):
    check(os.geteuid() == os.getuid() and os.getuid() != 0)
    os.umask(0o077)
    asyncio.run(Supervisor(selected,state).serve(identity))
