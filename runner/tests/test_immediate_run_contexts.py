import asyncio
import os
from pathlib import Path
import tempfile
import time
import unittest
import uuid
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock
from unittest.mock import patch

from consolecrypt_runner.service import run_contexts as runs


def new_id(offset=0):
    millis = int((time.time() + offset) * 1000)
    bits = (millis << 80) | (7 << 76) | (2 << 62) | (uuid.uuid4().int & ((1 << 62) - 1))
    return str(uuid.UUID(int=bits))


class RunContexts(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.state = Path(self.temp.name)
        self.supervisor = runs.Supervisor(self.state, self.state)

    async def test_distinct_credential_roots_and_exactly_one_create_on_retry(self):
        started = []
        async def start(path, fresh):
            self.assertTrue(fresh)
            self.assertTrue((path / 'runtime').is_dir())
            self.assertTrue((path / 'identities').is_dir())
            started.append(path)
            self.supervisor.workers[path.name] = object()
        parent_files = {'identities', 'runtime'}
        for name in parent_files:
            (self.state/name).mkdir()
        first, second = new_id(), new_id()
        with patch.object(self.supervisor, 'start', start):
            await asyncio.gather(self.supervisor.create(first), self.supervisor.create(first))
            await self.supervisor.create(second)
        self.assertEqual([path.name for path in started], [first, second])
        self.assertEqual({p.name for p in self.state.iterdir()}, parent_files | {'runs'})
        self.assertTrue(all(os.stat(path).st_mode & 0o777 == 0o700 for path in started))

    async def test_stale_create_and_foreign_handles_fail_closed(self):
        for handle in (new_id(-601), str(uuid.uuid4()), '../state', new_id().upper()):
            with self.assertRaises((ValueError, AttributeError)):
                await self.supervisor.create(handle)
        self.assertEqual(self.supervisor.paths(), [])

    async def test_active_limit_never_evicts_an_existing_worker(self):
        self.supervisor.workers = {new_id(): object() for _ in range(runs.MAX_ACTIVE)}
        first = set(self.supervisor.workers)
        with self.assertRaises(ValueError):
            await self.supervisor.create(new_id())
        self.assertEqual(set(self.supervisor.workers), first)
        self.assertEqual(self.supervisor.paths(), [])

    async def test_only_confirmed_cancel_releases_capacity_and_old_ids_never_reopen(self):
        async def start(path, fresh):
            self.supervisor.workers[path.name] = SimpleNamespace(
                pending_cancelled=False, close=AsyncMock())
        with patch.object(self.supervisor, 'start', start):
            for _ in range(runs.MAX_ACTIVE + 2):
                context = new_id()
                await self.supervisor.create(context)
                worker = self.supervisor.workers[context]
                await self.supervisor.release_cancelled(context, worker)
                self.assertIs(self.supervisor.workers[context], worker)
                worker.pending_cancelled = True
                await self.supervisor.release_cancelled(context, worker)
                worker.close.assert_awaited_once()
                self.assertNotIn(context, self.supervisor.workers)
                with self.assertRaises(ValueError):
                    await self.supervisor.create(context)

    async def test_abandoned_stage_is_released_without_replacing_parent_state(self):
        identifier = new_id(-runs.PREPARE_SECONDS-10)
        path = self.supervisor.root/identifier
        path.mkdir(mode=0o700)
        old = time.time() - runs.PREPARE_SECONDS - 2
        os.utime(path, (old, old))
        await self.supervisor.maintain()
        self.assertFalse(path.exists())
        with self.assertRaises(ValueError):
            await self.supervisor.create(identifier)

    async def test_terminal_node_receives_explicit_close_before_its_stdio_is_closed(self):
        process = SimpleNamespace(returncode=None, stdin=Mock(), wait=AsyncMock())
        process.stdin.is_closing.return_value = False
        worker = runs.Worker(process)
        async def dispatcher(request):
            process.stdin.close.assert_not_called()
            self.assertEqual(request['operation'], 'service_close')
            self.assertEqual(request['body'], {})
            return {'result': {'cancellation_requested': True}, 'error': None}
        with patch.object(worker, 'dispatch', dispatcher):
            await worker.close()
        process.stdin.close.assert_called_once()
        process.wait.assert_awaited_once()

    async def test_slow_terminal_cleanup_never_blocks_another_run(self):
        context, next_context = new_id(), new_id()
        (self.supervisor.root/context).mkdir(mode=0o700)
        done = asyncio.Event()
        worker = SimpleNamespace(pending_cancelled=False, process=SimpleNamespace(returncode=None),
            close=done.wait)
        self.supervisor.workers[context] = worker
        with patch.object(runs, 'terminal', return_value={'state': 'succeeded'}):
            await asyncio.wait_for(self.supervisor.maintain(), 1)
        stop = self.supervisor.stopping[context]
        with patch.object(self.supervisor, 'start', new_callable=AsyncMock):
            await asyncio.wait_for(self.supervisor.create(next_context), 1)
        self.assertIn(context, self.supervisor.workers)
        done.set()
        self.assertTrue(await stop)
        self.assertNotIn(context, self.supervisor.workers)
