#!/usr/bin/env python3
"""Linux microbenchmark and real-daemon correctness checks. No external service."""
import argparse
import ctypes
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import pty
import random
import re
import select
import shutil
import signal
import socket
import statistics
import struct
import subprocess
import tempfile
import termios
import time
import zlib

MODES = ('pty', 'tmux', 'agent_raw', 'agent_vt', 'agent_disk', 'agent_tmux')
STRIP_VT = re.compile(rb'\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07]*(?:\x07|\x1b\\)')


def wait_read(fd, timeout):
    if not select.select([fd], [], [], timeout)[0]:
        raise TimeoutError('No terminal data before deadline')


def exact(stream, count):
    data = bytearray()
    while len(data) < count:
        block = stream.recv(count - len(data))
        if not block:
            raise EOFError('Agent disconnected')
        data.extend(block)
    return bytes(data)


class ClientVt:
    def __init__(self, library):
        self.lib=ctypes.CDLL(str(Path(library).resolve()))
        self.lib.cc_vt_new.argtypes=[ctypes.c_uint16,ctypes.c_uint16]
        self.lib.cc_vt_new.restype=ctypes.c_void_p
        self.lib.cc_vt_feed.argtypes=[ctypes.c_void_p,ctypes.c_void_p,ctypes.c_size_t]
        self.lib.cc_vt_feed.restype=ctypes.c_int
        self.lib.cc_vt_resize.argtypes=[ctypes.c_void_p,ctypes.c_uint16,ctypes.c_uint16]
        self.lib.cc_vt_report.argtypes=[ctypes.c_void_p]
        self.lib.cc_vt_report.restype=ctypes.c_void_p
        self.lib.cc_vt_row.argtypes=[ctypes.c_void_p,ctypes.c_uint16]
        self.lib.cc_vt_row.restype=ctypes.c_void_p
        self.lib.cc_vt_string_free.argtypes=[ctypes.c_void_p]
        self.lib.cc_vt_free.argtypes=[ctypes.c_void_p]
        self.handle=self.lib.cc_vt_new(24,80)
        if not self.handle: raise RuntimeError('Client VT allocation failed')
    def feed(self,data):
        if self.lib.cc_vt_feed(self.handle,data,len(data))!=0: raise ValueError('Client VT processing failed')
    def resize(self,rows,cols):
        if self.lib.cc_vt_resize(self.handle,rows,cols)!=0:raise ValueError('Client VT resize failed')
    def report(self):
        value=self.lib.cc_vt_report(self.handle)
        if not value: raise ValueError('Client VT snapshot failed')
        try: return json.loads(ctypes.string_at(value))
        finally: self.lib.cc_vt_string_free(value)
    def row(self,row):
        value=self.lib.cc_vt_row(self.handle,row)
        if not value:raise ValueError('Client VT row failed')
        try:return ctypes.string_at(value).decode()
        finally:self.lib.cc_vt_string_free(value)
    def close(self):
        if self.handle: self.lib.cc_vt_free(self.handle);self.handle=None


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


class Endpoint:
    def __init__(self, binary, mode, ring_bytes=8 * 1024 * 1024, client_library=None):
        self.directory = tempfile.TemporaryDirectory(prefix='cc-terminal-pilot-')
        self.path = Path(self.directory.name)
        self.mode = mode
        self.binary = str(binary)
        self.stream = None
        self.master = None
        self.worker_pid = None
        self.process = None
        self.vt = ClientVt(client_library) if client_library else None
        self.buffer = bytearray()
        self.total_received = 0
        self.tmux_socket = self.path / 'tmux.sock'
        command = [self.binary, 'worker']
        if mode in ('tmux', 'agent_tmux'):
            # A private tmux server/socket and empty config; user's tmux untouched.
            config=self.path/'tmux.conf'
            config.write_text("set -g status off\nset -g history-limit 2000\nset -as terminal-features ',xterm-256color:RGB'\n")
            command = ['tmux', '-S', str(self.tmux_socket), '-f', str(config),
                       'new-session', '-s', 'pilot', '-x', '80', '-y', '24', *command]
        try:
            if mode.startswith('agent'):
                self.socket_path = self.path / 'agent.sock'
                self.log = (self.path / 'agent.log').open('w+')
                flags=['--raw'] if mode in ('agent_raw','agent_tmux') else ['--volatile'] if mode=='agent_vt' else []
                self.process = subprocess.Popen([self.binary, 'serve', str(self.socket_path), str(ring_bytes),
                                                 *flags, '--', *command], stdout=subprocess.PIPE, stderr=self.log,
                                                start_new_session=True)
                wait_read(self.process.stdout, 10)
                line = self.process.stdout.readline().decode()
                if not line.startswith('READY '):
                    self.log.seek(0)
                    raise RuntimeError(f'Agent startup: {line} {self.log.read()}')
                self.worker_pid = int(line.split()[1])
                self.stream = AgentStream(self.socket_path)
            else:
                self.master, slave = pty.openpty()
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 640, 384))

                def setup():
                    os.setsid()
                    fcntl.ioctl(0, termios.TIOCSCTTY, 0)

                self.process = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave,
                                                preexec_fn=setup, env={**os.environ, 'TERM': 'xterm-256color',
                                                                      'COLORTERM': 'truecolor'})
                os.close(slave)
            self.until(b'PILOT_READY')
        except BaseException:
            self.close()
            raise

    def send(self, data):
        if self.stream:
            self.stream.send(data)
        else:
            os.write(self.master, data)

    def finish_send(self):
        pass

    def recv(self, timeout):
        if self.stream:
            data = self.stream.recv(timeout)
        else:
            wait_read(self.master, timeout)
            data = os.read(self.master, 65536)
            if not data:
                raise EOFError('PTY ended')
        self.total_received += len(data)
        if self.vt:
            if self.stream and self.stream.last_size:
                self.vt.resize(*self.stream.last_size)
                self.stream.last_size=None
            self.vt.feed(data)
        return data

    def until(self, marker, timeout=10):
        deadline = time.monotonic() + timeout
        search_start = 0
        while True:
            found = self.buffer.find(marker, search_start)
            if found >= 0:
                break
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f'{self.mode}: missing {marker!r}; tail={bytes(self.buffer[-300:])!r}')
            # Scan only new bytes plus a possible split marker. Rescanning all
            # accumulated output would bias modes with smaller read chunks.
            search_start = max(0, len(self.buffer) - len(marker) + 1)
            self.buffer.extend(self.recv(remaining))
        end = found + len(marker)
        data = bytes(self.buffer[:end])
        del self.buffer[:end]
        return data

    def drain(self):
        self.buffer.clear()
        deadline = time.monotonic() + 0.02
        while time.monotonic() < deadline:
            fd = self.stream.socket if self.stream else self.master
            if select.select([fd], [], [], 0.002)[0]:
                self.recv(1)

    def pids(self):
        if not self.process:
            return []
        pids = {self.process.pid}
        # /proc descendants of this owned process only, plus our private tmux
        # server (which daemonizes out of that tree).
        if self.tmux_socket.exists():
            result = subprocess.run(['tmux', '-S', str(self.tmux_socket), 'display-message', '-p', '#{pid}'],
                                    capture_output=True, text=True, timeout=2)
            if result.returncode == 0:
                pids.add(int(result.stdout.strip()))
        parents = {}
        for entry in Path('/proc').iterdir():
            if entry.name.isdigit():
                try:
                    fields = (entry / 'stat').read_text().rsplit(')', 1)[1].split()
                    parents[int(entry.name)] = int(fields[1])
                except (FileNotFoundError, ProcessLookupError, PermissionError):
                    pass
        changed = True
        while changed:
            added = {pid for pid, parent in parents.items() if parent in pids} - pids
            changed = bool(added)
            pids |= added
        return sorted(pids)

    def rss_kib(self):
        total = 0
        for pid in self.pids():
            try:
                text = Path(f'/proc/{pid}/status').read_text()
                match = re.search(r'^VmRSS:\s+(\d+)', text, re.M)
                total += int(match[1]) if match else 0
            except FileNotFoundError:
                pass
        return total

    def close(self):
        if self.vt:
            self.vt.close()
            self.vt=None
        if self.stream:
            self.stream.close()
            self.stream = None
        if self.master is not None:
            os.close(self.master)
            self.master = None
        if self.tmux_socket.exists():
            subprocess.run(['tmux', '-S', str(self.tmux_socket), 'kill-server'], capture_output=True, timeout=3)
        if self.process:
            self.process.terminate()
            try:
                self.process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=3)
            if self.process.stdout:
                self.process.stdout.close()
        if hasattr(self, 'log'):
            self.log.close()
        self.directory.cleanup()


def percentile(values, fraction):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int((len(ordered) - 1) * fraction))]


def measure(binary, mode, samples, bulk_bytes, client_library, rex_binary=None):
    if mode=='rex':
        from rex_benchmark import RexEndpoint
        endpoint=RexEndpoint(binary,client_library,rex_binary.resolve())
    else:
        endpoint = Endpoint(binary, mode, client_library=client_library)
    try:
        for n in range(30):
            token = f'w{n:06d}'.encode()
            endpoint.send(b'E ' + token + b'\n')
            endpoint.until(b'ACK ' + token)
            endpoint.finish_send()
        timings = []
        for n in range(samples):
            token = f'b{n:06d}'.encode()
            start = time.perf_counter_ns()
            endpoint.send(b'E ' + token + b'\n')
            endpoint.until(b'ACK ' + token)
            timings.append((time.perf_counter_ns() - start) / 1000)
            endpoint.finish_send()
        endpoint.drain()
        rss = endpoint.rss_kib()
        endpoint.total_received = 0
        start = time.perf_counter_ns()
        endpoint.send(f'B {bulk_bytes}\n'.encode())
        stream = endpoint.until(f'BULK_DONE {bulk_bytes} '.encode(), timeout=30)
        elapsed = (time.perf_counter_ns() - start) / 1e9
        endpoint.finish_send()
        # Raw backends promise byte preservation. tmux renders a screen, so its
        # wire bytes are not the original stream and are deliberately NOT hashed
        # or presented as lossless transport throughput.
        preserved = None
        if mode in ('pty', 'agent_raw','agent_vt','agent_disk'):
            expected = (b'0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\r\n' *
                        ((bulk_bytes + 63) // 64))[:bulk_bytes]
            produced = stream[:bulk_bytes]
            preserved = len(produced) == len(expected) and hashlib.sha256(produced).digest() == hashlib.sha256(expected).digest()
            if not preserved:
                raise AssertionError(f'{mode}: raw bulk output corrupted')
        bulk_received=endpoint.total_received
        redraw_seconds=None;redraw_screen=None
        redraw_received=None
        if endpoint.vt:
            endpoint.drain()
            before_redraw=endpoint.total_received
            start_redraw=time.perf_counter_ns()
            endpoint.send(b'T 20000\n')
            endpoint.until(b'REDRAW_DONE 20000',timeout=30)
            redraw_seconds=(time.perf_counter_ns()-start_redraw)/1e9
            endpoint.finish_send()
            redraw_received=endpoint.total_received-before_redraw
            screen=endpoint.vt.report()
            assert 'FRAME 019999' in screen['screen'][9],(mode,screen['screen'][9])
            assert 'тест 界e\u0301' in screen['screen'][2],(mode,screen['screen'][2])
            assert screen['cells'][2][3]['fg']=={'Spec':{'r':12,'g':34,'b':56}},(mode,'truecolor mismatch')
            redraw_screen=hashlib.sha256(json.dumps(screen['screen'],ensure_ascii=False).encode()).hexdigest()
        return {'mode': mode, 'samples': samples, 'rtt_us': timings,
                'p50_us': statistics.median(timings), 'p95_us': percentile(timings, .95),
                'p99_us': percentile(timings, .99), 'idle_process_tree_rss_kib': rss,
                'bulk_source_bytes': bulk_bytes, 'bulk_completion_seconds': elapsed,
                'bulk_source_mib_per_second': bulk_bytes / (1024 * 1024) / elapsed,
                'bulk_received_bytes': bulk_received,
                'bulk_exact_sha256': preserved,
                'redraw_20000_seconds':redraw_seconds,'redraw_final_screen_sha256':redraw_screen,
                'redraw_received_bytes':redraw_received,
                'client_screen': endpoint.vt.report()['screen'] if endpoint.vt else None}
    finally:
        endpoint.close()


def acceptance(binary):
    checks = {}
    endpoint = Endpoint(binary, 'agent')
    try:
        endpoint.drain()
        endpoint.stream.send(struct.pack('<HH', 37, 113), kind=17)
        endpoint.send(b'S\n')
        endpoint.until(b'SIZE 37 113')
        checks['resize_reaches_real_pty'] = True
        endpoint.drain()
        endpoint.send(b'D 100 after-detach\n')
        sequence = endpoint.stream.sequence
        endpoint.stream.close()
        endpoint.stream = None
        time.sleep(.15)
        start = time.perf_counter_ns()
        endpoint.stream = AgentStream(endpoint.socket_path, sequence)
        endpoint.until(b'DELAYED after-detach')
        checks['process_survives_detach_and_replays_exact_offset'] = True
        checks['reattach_to_replayed_output_us'] = (time.perf_counter_ns() - start) / 1000
        endpoint.send(b'E after-reconnect\n')
        endpoint.until(b'ACK after-reconnect')
        checks['input_after_reattach'] = True
    finally:
        endpoint.close()
    endpoint = Endpoint(binary, 'agent', ring_bytes=1024)
    try:
        endpoint.send(b'B 65536\n')
        endpoint.stream.close()
        endpoint.stream = None
        time.sleep(.15)
        endpoint.stream = AgentStream(endpoint.socket_path, 0)
        try:
            endpoint.stream.recv()
            raise AssertionError('Expected an explicit history gap')
        except ValueError as error:
            if not str(error).startswith('GAP '):
                raise
            checks['evicted_history_reports_gap'] = True
    finally:
        endpoint.close()
    return checks


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', required=True, type=Path)
    parser.add_argument('--output', type=Path, default=Path('results/benchmark.json'))
    parser.add_argument('--rounds', type=int, default=5)
    parser.add_argument('--samples', type=int, default=1000)
    parser.add_argument('--bulk-mib', type=int, default=4)
    parser.add_argument('--client-vt-lib', type=Path, help='Use the same native passive VT client in every mode')
    parser.add_argument('--rex-binary',type=Path)
    parser.add_argument('--modes',nargs='+',choices=(*MODES,'rex'))
    args = parser.parse_args()
    if not 1 <= args.rounds <= 20 or not 1 <= args.samples <= 10000 or not 1 <= args.bulk_mib <= 64:
        parser.error('Invalid benchmark bounds')
    if not shutil.which('tmux'):
        parser.error('tmux must already be installed')
    binary = args.binary.resolve()
    modes=args.modes or [*MODES,*(['rex'] if args.rex_binary else [])]
    if 'rex' in modes and (not args.rex_binary or not args.client_vt_lib):parser.error('Rex requires binary and client VT library')
    result = {
        'experimental': True, 'timestamp_utc': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
        'system': platform.platform(), 'tmux': subprocess.check_output(['tmux', '-V'], text=True).strip(),
        'cpu': next((line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines()
                     if line.startswith('model name')), 'unknown'),
        'cpu_count': os.cpu_count(), 'load_before': os.getloadavg(),
        'hostname':socket.gethostname(),
        'cpu_affinity':sorted(os.sched_getaffinity(0)),
        'temporary_directory':tempfile.gettempdir(),
        'binary_sha256': hashlib.sha256(binary.read_bytes()).hexdigest(),
        'scope': 'Local PTY/Unix socket; optional identical Alacritty VT client processing in every mode. No SSH/TLS, Flutter/GPU or remote RTT.',
        'client_vt': bool(args.client_vt_lib),
        'client_library_sha256': hashlib.sha256(args.client_vt_lib.read_bytes()).hexdigest() if args.client_vt_lib else None,
        'profiles': {'agent_raw':'no server VT, volatile; reference only',
                     'agent_vt':'Alacritty server VT, 2000-line history, volatile; compare with tmux memory',
                     'agent_disk':'same server VT plus CRC journal, 100ms fdatasync cadence and restart recovery',
                     'agent_tmux':'raw Rust transport wrapping tmux, which supplies the server VT'},
        'bulk_semantics': 'Source bytes written until visible completion marker; tmux may coalesce screen updates. '
                          'Only pty/agent modes are verified byte-for-byte; source MiB/s is not end-to-end rendering speed.',
        'memory_semantics': 'Summed idle RSS of process tree, including worker and private tmux; shared pages can be counted more than once.',
        'acceptance': acceptance(binary), 'rounds': [],
    }
    if args.rex_binary:result['rex_binary_sha256']=hashlib.sha256(args.rex_binary.read_bytes()).hexdigest()
    rng = random.Random(20261206)
    for iteration in range(args.rounds):
        order = list(modes)
        rng.shuffle(order)
        for mode in order:
            measured = measure(binary, mode, args.samples, args.bulk_mib * 1024 * 1024,args.client_vt_lib,args.rex_binary)
            measured['round'] = iteration + 1
            result['rounds'].append(measured)
            print(f"round={iteration + 1} {mode:11s} p50={measured['p50_us']:.1f}us "
                  f"p95={measured['p95_us']:.1f}us bulk={measured['bulk_source_mib_per_second']:.1f} source MiB/s", flush=True)
    result['summary'] = {}
    if args.client_vt_lib:
        assert len({r['redraw_final_screen_sha256'] for r in result['rounds']})==1,'Modes produced different final screens'
    for mode in modes:
        rows = [r for r in result['rounds'] if r['mode'] == mode]
        times = [n for row in rows for n in row['rtt_us']]
        result['summary'][mode] = {
            'samples': len(times), 'p50_us': statistics.median(times), 'p95_us': percentile(times, .95),
            'p99_us': percentile(times, .99),
            'median_bulk_source_mib_per_second': statistics.median(r['bulk_source_mib_per_second'] for r in rows),
            'median_bulk_received_bytes': statistics.median(r['bulk_received_bytes'] for r in rows),
            'median_idle_rss_kib': statistics.median(r['idle_process_tree_rss_kib'] for r in rows),
            'median_redraw_20000_seconds':statistics.median(r['redraw_20000_seconds'] for r in rows) if args.client_vt_lib else None,
            'median_redraw_received_bytes':statistics.median(r['redraw_received_bytes'] for r in rows) if args.client_vt_lib else None,
        }
    result['load_after'] = os.getloadavg()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps({'acceptance': result['acceptance'], 'summary': result['summary']}, indent=2))


if __name__ == '__main__':
    main()
