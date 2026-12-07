//! Linux-only additive terminal-daemon pilot. No production transport or enrollment.
#![cfg(target_os = "linux")]
mod batching;
mod filter;
mod profile;
mod session_api;
use cc_terminal_agent_pilot::control::{self, Connections};
use cc_terminal_agent_pilot::wire::{
    OutputEncoder, LARGE_DATA, LARGE_HELLO, MAX_DATA, PACKED_DATA, PACKED_HELLO, PACKED_READY,
};
use cc_terminal_agent_pilot::{store::Store, Vt};
use std::collections::{BTreeMap, VecDeque};
use std::fs::{self, File, Permissions};
use std::io::{self, BufRead, IoSlice, Read, Write};
use std::net::Shutdown;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const MAX_FRAME: usize = 64 * 1024;
const CHUNK: usize = MAX_DATA;
const DATA: u8 = 1;
const EOF: u8 = 2;
const GAP: u8 = 3;
const INPUT: u8 = 16;
const RESIZE: u8 = 17;
// Bound an abandoned attachment while allowing a reader to recover from transient stalls.
const WRITE_NO_PROGRESS: Duration = Duration::from_secs(5);
static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn stop(_: libc::c_int) {
    STOP.store(true, Ordering::Relaxed);
}

struct Ring {
    data: VecDeque<u8>,
    start: u64,
    end: u64,
    capacity: usize,
    eof: bool,
    vt: Option<Vt>,
    filter: filter::Filter,
    store: Option<Store>,
    error: Option<String>,
    restored_bytes: u64,
    revision: u64,
    viewports: BTreeMap<u64, (u16, u16)>,
    batching: Arc<batching::Counters>,
}

impl Ring {
    fn new(capacity: usize) -> Self {
        Self {
            data: VecDeque::with_capacity(capacity),
            start: 0,
            end: 0,
            capacity,
            eof: false,
            vt: None,
            filter: filter::Filter::default(),
            store: None,
            error: None,
            restored_bytes: 0,
            revision: 0,
            viewports: BTreeMap::new(),
            batching: Arc::new(batching::Counters::default()),
        }
    }

    fn push(&mut self, data: &[u8]) {
        self.end += data.len() as u64;
        if data.len() >= self.capacity {
            self.data.clear();
            self.data.extend(&data[data.len() - self.capacity..]);
        } else {
            let evict = (self.data.len() + data.len()).saturating_sub(self.capacity);
            self.data.drain(..evict);
            self.data.extend(data);
        }
        self.start = self.end - self.data.len() as u64;
    }

    fn read_at(&self, sequence: u64, limit: usize) -> Option<Vec<u8>> {
        if sequence < self.start || sequence > self.end {
            return None;
        }
        // Copy at most two contiguous spans; never walk the retained prefix.
        let offset = (sequence - self.start) as usize;
        let length = limit.min(self.data.len() - offset);
        let (first, second) = self.data.as_slices();
        let mut bytes = Vec::with_capacity(length);
        if offset < first.len() {
            let count = length.min(first.len() - offset);
            bytes.extend_from_slice(&first[offset..offset + count]);
            bytes.extend_from_slice(&second[..length - count]);
        } else {
            let offset = offset - first.len();
            bytes.extend_from_slice(&second[offset..offset + length]);
        }
        Some(bytes)
    }
    fn output(&mut self, data: &[u8], replay: bool) -> io::Result<Vec<u8>> {
        if !replay {
            if let Some(store) = &mut self.store {
                profile::measure(0, || store.append(1, data))?;
            }
        }
        let replies = if let Some(vt) = &mut self.vt {
            let before = vt.alternate();
            let replies = profile::measure(1, || vt.feed(data));
            if before != vt.alternate() {
                self.revision += 1;
            }
            replies
        } else {
            Vec::new()
        };
        let visible = if self.vt.is_some() {
            profile::measure(2, || self.filter.feed(data))?
        } else {
            data.to_vec()
        };
        profile::measure(11, || self.push(&visible));
        Ok(replies)
    }
    fn resize(&mut self, rows: u16, cols: u16, replay: bool) -> io::Result<()> {
        if rows == 0 || rows > 256 || cols < 2 || cols > 512 {
            return Err(io::Error::other("invalid terminal dimensions"));
        }
        if !replay {
            if let Some(store) = &mut self.store {
                let mut size = rows.to_le_bytes().to_vec();
                size.extend(cols.to_le_bytes());
                store.append(2, &size)?;
            }
        }
        if let Some(vt) = &mut self.vt {
            vt.resize(rows, cols);
        }
        self.revision += 1;
        Ok(())
    }
    fn checkpoint(&mut self, pid: u32) -> io::Result<()> {
        if let Some(store) = &mut self.store {
            store.sync()?;
            if let Ok(cwd) = fs::read_link(format!("/proc/{pid}/cwd")) {
                if cwd != store.metadata.cwd {
                    store.metadata.cwd = cwd;
                    store.save_metadata()?;
                }
            }
            if let Some(vt) = &self.vt {
                store.atomic("screen.json", &serde_json::to_vec(&vt.report())?)?;
                store.atomic("screen.vt", &vt.snapshot())?;
            }
        }
        Ok(())
    }
}

struct Session {
    ring: Arc<(Mutex<Ring>, Condvar)>,
    writer: Arc<Mutex<File>>,
    child: Child,
    reader: Option<thread::JoinHandle<()>>,
    priority: Arc<batching::Priority>,
    ordering: Arc<Mutex<()>>,
}

impl Drop for Session {
    fn drop(&mut self) {
        // Only the child session created by this pilot, never another tmux/user.
        unsafe {
            libc::kill(-(self.child.id() as i32), libc::SIGKILL);
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
        if let Err(error) = self.ring.0.lock().unwrap().checkpoint(self.child.id()) {
            eprintln!("checkpoint: {error}");
        }
    }
}

fn spawn(mut command: Command, mut initial: Ring) -> io::Result<Session> {
    let priority = Arc::new(batching::Priority::new()?);
    let mut batch_reader = batching::Reader::new()?;
    initial.batching.configure(batch_reader.window_us());
    let batch_counters = initial.batching.clone();
    let ordering = Arc::new(Mutex::new(()));
    let mut master = -1;
    let mut slave = -1;
    let size = libc::winsize {
        ws_row: initial.vt.as_ref().map_or(24, Vt::rows),
        ws_col: initial.vt.as_ref().map_or(80, Vt::cols),
        ws_xpixel: 640,
        ws_ypixel: 384,
    };
    if unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null(),
            &size,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    let master = unsafe { File::from_raw_fd(master) };
    let slave = unsafe { File::from_raw_fd(slave) };
    // The terminal reader must observe EOF after child exit; the child must not
    // inherit the PTY master or any extra parent-side descriptor across exec.
    for fd in [master.as_raw_fd(), slave.as_raw_fd()] {
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    let flags = unsafe { libc::fcntl(master.as_raw_fd(), libc::F_GETFL) };
    if flags < 0
        || unsafe { libc::fcntl(master.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0
    {
        return Err(io::Error::last_os_error());
    }
    command.stdin(Stdio::from(slave.try_clone()?));
    command.stdout(Stdio::from(slave.try_clone()?));
    command.stderr(Stdio::from(slave));
    command
        .env("TERM", "xterm-256color")
        .env("COLORTERM", "truecolor");
    if let Some(store) = &initial.store {
        command.current_dir(&store.metadata.cwd);
    }
    unsafe {
        command.pre_exec(|| {
            if libc::setsid() < 0 || libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let child = command.spawn()?;
    let writer = Arc::new(Mutex::new(master.try_clone()?));
    initial.eof = false;
    let ring = Arc::new((Mutex::new(initial), Condvar::new()));
    let shared = ring.clone();
    let reply_writer = writer.clone();
    let reader_priority = priority.clone();
    let reader_ordering = ordering.clone();
    let reader_thread = thread::spawn(move || {
        let mut reader = master;
        loop {
            match batching::wait(reader.as_raw_fd(), &reader_priority) {
                Ok(false) => continue,
                Ok(true) => {}
                Err(error) => {
                    eprintln!("event=pty_poll_failed error={error}");
                    break;
                }
            }
            // Read/append/feed is one ordered transaction relative to resize and
            // checkpoint. No bytes exposed to the viewer precede their journal.
            let (replies, eof) = {
                // Keep resize/checkpoint ordered, while letting the encoder copy
                // previously committed output during PTY reads and micro-waits.
                let _ordered = reader_ordering.lock().unwrap();
                let batch = match profile::measure(6, || {
                    batch_reader.read_ready(&mut reader, &reader_priority, &batch_counters)
                }) {
                    Ok(batch) => batch,
                    Err(error) => {
                        eprintln!("event=pty_read_failed error={error}");
                        break;
                    }
                };
                let mut state = profile::measure(3, || shared.0.lock().unwrap());
                let replies = if batch.data.is_empty() {
                    Vec::new()
                } else {
                    match state.output(batch.data, false) {
                        Ok(replies) => replies,
                        Err(error) => {
                            eprintln!("event=pty_output_failed error={error}");
                            state.error = Some(error.to_string());
                            STOP.store(true, Ordering::Relaxed);
                            break;
                        }
                    }
                };
                if let Some(error) = batch.error {
                    eprintln!("event=pty_read_failed error={error}");
                }
                (replies, batch.eof)
            };
            if !replies.is_empty() {
                if let Err(error) = write_pty(
                    &mut reply_writer.lock().unwrap(),
                    &replies,
                    Duration::from_millis(250),
                ) {
                    eprintln!("event=pty_reply_failed error={error}");
                }
            }
            shared.1.notify_all();
            if eof {
                break;
            }
        }
        shared.0.lock().unwrap().eof = true;
        shared.1.notify_all();
    });
    Ok(Session {
        ring,
        writer,
        child,
        reader: Some(reader_thread),
        priority,
        ordering,
    })
}

fn frame(stream: &mut UnixStream, kind: u8, sequence: u64, data: &[u8]) -> io::Result<()> {
    let mut header = [0; 13];
    header[0] = kind;
    header[1..9].copy_from_slice(&sequence.to_le_bytes());
    header[9..].copy_from_slice(&(data.len() as u32).to_le_bytes());
    let mut parts = [IoSlice::new(&header), IoSlice::new(data)];
    let mut remaining = &mut parts[..];
    let mut progress = Instant::now();
    let mut stalled = false;
    while !remaining.is_empty() {
        match stream.write_vectored(remaining) {
            Ok(0) => return Err(io::Error::new(io::ErrorKind::WriteZero, "client closed")),
            Ok(n) => {
                if stalled {
                    eprintln!(
                        "event=write_resumed direction=socket seq={sequence} stall_ms={}",
                        progress.elapsed().as_millis()
                    );
                    stalled = false;
                }
                IoSlice::advance_slices(&mut remaining, n);
                progress = Instant::now();
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                let pending: usize = remaining.iter().map(|slice| slice.len()).sum();
                if !stalled {
                    eprintln!("event=write_stalled direction=socket seq={sequence} pending={pending} errno={:?}", error.raw_os_error());
                    stalled = true;
                }
                if progress.elapsed() >= WRITE_NO_PROGRESS || STOP.load(Ordering::Relaxed) {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        format!(
                            "socket output stalled seq={sequence} pending={pending} stall_ms={}",
                            progress.elapsed().as_millis()
                        ),
                    ));
                }
                // SO_SNDTIMEO provides the wait. Retry only the unsent part of this frame.
            }
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn write_pty(writer: &mut File, payload: &[u8], no_progress_limit: Duration) -> io::Result<()> {
    let mut progress = Instant::now();
    let mut remaining = payload;
    while !remaining.is_empty() {
        match writer.write(remaining) {
            Ok(0) => return Err(io::Error::new(io::ErrorKind::WriteZero, "PTY closed")),
            Ok(n) => {
                remaining = &remaining[n..];
                progress = Instant::now();
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                if progress.elapsed() >= no_progress_limit || STOP.load(Ordering::Relaxed) {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        format!(
                            "PTY input stalled pending={} stall_ms={}",
                            remaining.len(),
                            progress.elapsed().as_millis()
                        ),
                    ));
                }
                let mut poll = libc::pollfd {
                    fd: writer.as_raw_fd(),
                    events: libc::POLLOUT,
                    revents: 0,
                };
                unsafe {
                    libc::poll(&mut poll, 1, 10);
                }
            }
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

/// The one PTY must fit each attached display. Only an effective size change
/// resizes the terminal, journals a resize, and triggers a new screen snapshot.
fn set_viewport(
    viewer: u64,
    dimensions: Option<(u16, u16)>,
    ring: &(Mutex<Ring>, Condvar),
    writer: &Mutex<File>,
    ordering: &Mutex<()>,
) -> io::Result<()> {
    if let Some((rows, cols)) = dimensions {
        if !(1..=256).contains(&rows) || !(2..=512).contains(&cols) {
            return Err(io::Error::other("invalid terminal dimensions"));
        }
    }
    let _ordered = ordering.lock().unwrap();
    let mut state = ring.0.lock().unwrap();
    let effective = |views: &BTreeMap<u64, (u16, u16)>| {
        views.values().copied().reduce(|(rows, cols), (other_rows, other_cols)| {
            (rows.min(other_rows), cols.min(other_cols))
        })
    };
    let before = effective(&state.viewports);
    if let Some(size) = dimensions {
        state.viewports.insert(viewer, size);
    } else {
        state.viewports.remove(&viewer);
    }
    let after = effective(&state.viewports);
    if let Some((rows, cols)) = after.filter(|size| Some(*size) != before) {
        let size = libc::winsize { ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0 };
        state.resize(rows, cols, false)?;
        drop(state);
        if unsafe { libc::ioctl(writer.lock().unwrap().as_raw_fd(), libc::TIOCSWINSZ as _, &size) } < 0 {
            return Err(io::Error::last_os_error());
        }
        ring.1.notify_all();
    }
    Ok(())
}

fn receive(
    mut stream: UnixStream,
    viewer: u64,
    writer: Arc<Mutex<File>>,
    ring: Arc<(Mutex<Ring>, Condvar)>,
    connections: Connections,
    priority: Arc<batching::Priority>,
    ordering: Arc<Mutex<()>>,
) -> io::Result<()> {
    loop {
        let mut header = [0; 5];
        stream.read_exact(&mut header)?;
        let len = u32::from_le_bytes(header[1..].try_into().unwrap()) as usize;
        if len > MAX_FRAME {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "frame too large",
            ));
        }
        let mut payload = vec![0; len];
        stream.read_exact(&mut payload)?;
        match header[0] {
            INPUT => {
                priority.notify();
                ring.1.notify_all();
                write_pty(&mut writer.lock().unwrap(), &payload, WRITE_NO_PROGRESS)?;
                connections.input(payload.len());
            }
            RESIZE if len == 4 => {
                priority.notify();
                ring.1.notify_all();
                let rows = u16::from_le_bytes(payload[..2].try_into().unwrap());
                let cols = u16::from_le_bytes(payload[2..].try_into().unwrap());
                set_viewport(viewer, Some((rows, cols)), &ring, &writer, &ordering)?;
            }
            _ => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "unknown input frame",
                ))
            }
        }
    }
}

fn attached(
    mut stream: UnixStream,
    ring: Arc<(Mutex<Ring>, Condvar)>,
    writer: Arc<Mutex<File>>,
    pid: u32,
    connections: Connections,
    priority: Arc<batching::Priority>,
    ordering: Arc<Mutex<()>>,
) -> io::Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(2)))?;
    stream.set_write_timeout(Some(Duration::from_millis(250)))?;
    let mut hello = [0; 12];
    stream.read_exact(&mut hello)?;
    if &hello[..4] == control::MAGIC {
        return control::serve_after_hello(&mut stream, hello, |request| {
            session_api::handle(request, &ring, pid, &connections, &ordering)
        });
    }
    if &hello[..4] == b"CCI1" {
        let ordered = ordering.lock().unwrap();
        let mut state = ring.0.lock().unwrap();
        state.checkpoint(pid)?;
        let body = serde_json::to_vec(&serde_json::json!({"pid":pid,"sequence":state.end,
            "oldest":state.start,"restored_bytes":state.restored_bytes,"error":state.error,
            "durable":state.store.is_some(),"terminal":state.vt.as_ref().map(Vt::report),
            "profile":profile::snapshot()}))?;
        let end = state.end;
        drop(state);
        drop(ordered);
        for bytes in body.chunks(CHUNK) {
            frame(&mut stream, 6, end, bytes)?;
        }
        return frame(&mut stream, 5, end, &[]);
    }
    let large = &hello[..4] == LARGE_HELLO;
    let packed = large || &hello[..4] == PACKED_HELLO;
    let output_limit = if large { LARGE_DATA } else { CHUNK };
    let snapshots = packed || &hello[..4] == b"CCP2";
    if packed {
        frame(
            &mut stream,
            PACKED_READY,
            u64::from_le_bytes(hello[4..].try_into().unwrap()),
            &[],
        )?;
    }
    if &hello[..4] != b"CCP1" && !snapshots {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "unknown pilot protocol",
        ));
    }
    let attachment = match connections.register(&stream) {
        Ok(attachment) => attachment,
        Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
            return frame(&mut stream, 7, 0, b"session viewer limit reached");
        }
        Err(error) => return Err(error),
    };
    let viewer = attachment.id();
    let mut sequence = u64::from_le_bytes(hello[4..].try_into().unwrap());
    let mut revision = ring.0.lock().unwrap().revision;
    stream.set_read_timeout(None)?;
    let input = stream.try_clone()?;
    let on_exit = stream.try_clone()?;
    let changed = ring.clone();
    let receive_ring = ring.clone();
    let alive = Arc::new(AtomicBool::new(true));
    let receive_alive = alive.clone();
    let connected = Instant::now();
    let input_connections = connections.clone();
    let sender_priority = priority.clone();
    let input_writer = writer.clone();
    let input_ordering = ordering.clone();
    let input_thread = thread::spawn(move || {
        let result = receive(
            input,
            viewer,
            input_writer,
            receive_ring,
            input_connections.clone(),
            priority,
            input_ordering,
        );
        if receive_alive.swap(false, Ordering::AcqRel) {
            input_connections.ended("input", &result);
            if let Err(error) = result {
                eprintln!("event=attachment_closed direction=input worker_pid={pid} elapsed_ms={} kind={:?} error={error}", connected.elapsed().as_millis(), error.kind());
            }
        }
        // Input EOF/detach ends this attachment, never the underlying PTY.
        let _ = on_exit.shutdown(Shutdown::Both);
        let _state = changed.0.lock().unwrap();
        changed.1.notify_all();
    });
    let mut encoder = packed.then(|| OutputEncoder::with_limit(output_limit));
    let mut flush_deadline: Option<Instant> = None;
    let mut encoded_frames = 0u64;
    let mut source_bytes = 0u64;
    let mut payload_bytes = 0u64;
    let result = (|| {
        loop {
            let (ring, changed) = &*ring;
            let mut state = profile::measure(10, || ring.lock().unwrap());
            if STOP.load(Ordering::Relaxed) || !alive.load(Ordering::Acquire) {
                return Ok(());
            }
            if sequence < state.start
                || sequence > state.end
                || (snapshots && revision != state.revision)
            {
                flush_deadline = None;
                if snapshots {
                    if let Some(vt) = &state.vt {
                        let snapshot = vt.snapshot();
                        let mut dimensions = vt.rows().to_le_bytes().to_vec();
                        dimensions.extend(vt.cols().to_le_bytes());
                        sequence = state.end;
                        revision = state.revision;
                        drop(state);
                        frame(&mut stream, 8, sequence, &dimensions)?;
                        for bytes in snapshot.chunks(CHUNK) {
                            frame(&mut stream, 4, sequence, bytes)?;
                        }
                        frame(&mut stream, 5, sequence, &[])?;
                        continue;
                    }
                }
                let oldest = state.start;
                drop(state);
                return frame(&mut stream, GAP, oldest, &[]);
            }
            if state.end > sequence {
                let available = (state.end - sequence) as usize;
                // Wait only on a bulk-sized backlog and only for one fixed deadline.
                // All exits recheck journal gap, revision and terminal ownership.
                if large && !state.eof && !sender_priority.active()
                    && (CHUNK / 2..output_limit).contains(&available)
                {
                    let deadline = *flush_deadline.get_or_insert_with(||
                        Instant::now() + Duration::from_millis(4));
                    if let Some(remaining) = deadline.checked_duration_since(Instant::now()) {
                        drop(changed.wait_timeout(state, remaining).unwrap());
                        continue;
                    }
                }
                flush_deadline = None;
                let bytes = profile::measure(4, || state.read_at(sequence, output_limit).unwrap());
                drop(state);
                let packet = profile::measure(8, || {
                    encoder.as_mut().and_then(|encoder| encoder.pack(&bytes))
                });
                let (kind, payload) = if let Some(packet) = packet {
                    encoded_frames += 1;
                    (PACKED_DATA, packet)
                } else {
                    (DATA, bytes.as_slice())
                };
                profile::measure(9, || frame(&mut stream, kind, sequence, payload))?;
                connections.output(bytes.len(), payload.len(), kind == PACKED_DATA);
                source_bytes += bytes.len() as u64;
                payload_bytes += payload.len() as u64;
                sequence += bytes.len() as u64;
            } else if state.eof {
                drop(state);
                return frame(&mut stream, EOF, sequence, &[]);
            } else {
                let (next, _) = changed
                    .wait_timeout(state, Duration::from_millis(100))
                    .unwrap();
                state = next;
                drop(state);
                // Detect a detached quiet client without waiting for PTY output.
                let mut poll = libc::pollfd {
                    fd: stream.as_raw_fd(),
                    events: 0,
                    revents: 0,
                };
                if unsafe { libc::poll(&mut poll, 1, 0) } > 0 {
                    return Ok(());
                }
            }
        }
    })();
    if alive.swap(false, Ordering::AcqRel) {
        connections.ended("output", &result);
        eprintln!("event=attachment_closed direction=output worker_pid={pid} seq={sequence} elapsed_ms={} result={result:?}", connected.elapsed().as_millis());
    }
    let _ = stream.shutdown(Shutdown::Both);
    let _ = input_thread.join();
    let removed = set_viewport(viewer, None, &ring, &writer, &ordering);
    drop(attachment);
    eprintln!("event=attachment_summary worker_pid={pid} packed={packed} encoded_frames={encoded_frames} data_bytes={source_bytes} payload_bytes={payload_bytes} seq={sequence}");
    result.and(removed)
}

fn serve(args: &[String]) -> io::Result<()> {
    let separator = args.iter().position(|arg| arg == "--").unwrap_or(0);
    if args.len() < 4 || separator < 2 || separator + 1 >= args.len() {
        return Err(io::Error::other(
            "serve SOCKET RING_BYTES [--volatile|--raw] [--state-dir DIR] -- PROGRAM [ARGS...]",
        ));
    }
    let path = PathBuf::from(&args[0]);
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("socket needs a private directory"))?;
    let metadata = fs::symlink_metadata(parent)?;
    if !metadata.is_dir() || metadata.permissions().mode() & 0o077 != 0 {
        return Err(io::Error::other(
            "socket directory must already exist with mode 0700",
        ));
    }
    let capacity: usize = args[1].parse().map_err(io::Error::other)?;
    if !(1024..=64 * 1024 * 1024).contains(&capacity) {
        return Err(io::Error::other("ring must be 1 KiB to 64 MiB"));
    }
    unsafe {
        libc::signal(libc::SIGTERM, stop as *const () as libc::sighandler_t);
        libc::signal(libc::SIGINT, stop as *const () as libc::sighandler_t);
    }
    let mut raw = false;
    let mut volatile = false;
    let mut state_dir = parent.join("session-state");
    let mut flag = 2;
    while flag < separator {
        match args[flag].as_str() {
            "--raw" => {
                raw = true;
                volatile = true;
            }
            "--volatile" => volatile = true,
            "--state-dir" if flag + 1 < separator => {
                flag += 1;
                state_dir = PathBuf::from(&args[flag]);
            }
            _ => return Err(io::Error::other("unknown serve option")),
        }
        flag += 1;
    }
    let mut initial = Ring::new(capacity);
    if !raw {
        initial.vt = Some(Vt::new(24, 80, 2000));
    }
    if !volatile {
        let mut store = Store::open(&state_dir, &args[separator + 1..])?;
        store.replay(|kind, data| match kind {
            1 => {
                initial.output(data, true)?;
                Ok(())
            }
            2 if data.len() == 4 => initial.resize(
                u16::from_le_bytes(data[..2].try_into().unwrap()),
                u16::from_le_bytes(data[2..].try_into().unwrap()),
                true,
            ),
            _ => Err(io::Error::other("invalid journal event")),
        })?;
        initial.restored_bytes = initial.end;
        initial.store = Some(store);
        // A held session lock proves no previous daemon is using this socket.
        if path.exists() {
            let metadata = fs::symlink_metadata(&path)?;
            if !metadata.file_type().is_socket() || metadata.uid() != unsafe { libc::geteuid() } {
                return Err(io::Error::other(
                    "refusing to remove non-owned stale socket",
                ));
            }
            fs::remove_file(&path)?;
        }
    }
    let listener = UnixListener::bind(&path)?;
    fs::set_permissions(&path, Permissions::from_mode(0o600))?;
    listener.set_nonblocking(true)?;
    let mut command = Command::new(&args[separator + 1]);
    command.args(&args[separator + 2..]);
    let session = spawn(command, initial)?;
    eprintln!(
        "event=session_started socket={} daemon_pid={} worker_pid={}",
        path.display(),
        std::process::id(),
        session.child.id()
    );
    println!("READY {}", session.child.id());
    io::stdout().flush()?;
    let connections = Connections::default();
    let mut clients: Vec<thread::JoinHandle<()>> = Vec::new();
    let sync_file = session
        .ring
        .0
        .lock()
        .unwrap()
        .store
        .as_ref()
        .map(Store::sync_handle)
        .transpose()?;
    let mut last_sync = Instant::now();
    while !STOP.load(Ordering::Relaxed) {
        clients.retain(|client| !client.is_finished());
        if last_sync.elapsed() >= Duration::from_millis(100) {
            // fdatasync may take tens of milliseconds on an SD card. The
            // duplicate descriptor refers to the same journal, without holding
            // the VT/replay/output mutex during the blocking filesystem call.
            if let Some(file) = &sync_file {
                profile::measure(5, || file.sync_data())?;
            }
            let cwd = fs::read_link(format!("/proc/{}/cwd", session.child.id()));
            let mut state = session.ring.0.lock().unwrap();
            if let Some(store) = &mut state.store {
                if let Ok(cwd) = cwd {
                    if cwd != store.metadata.cwd {
                        store.metadata.cwd = cwd;
                        store.save_metadata()?;
                    }
                }
            }
            last_sync = Instant::now();
        }
        match listener.accept() {
            Ok((stream, _)) => {
                if clients.len() >= control::MAX_VIEWERS + 4 {
                    drop(stream);
                    continue;
                }
                let ring = session.ring.clone();
                let writer = session.writer.clone();
                let connections = connections.clone();
                let priority = session.priority.clone();
                let ordering = session.ordering.clone();
                let pid = session.child.id();
                clients.push(thread::spawn(move || {
                    if let Err(error) = attached(
                        stream,
                        ring,
                        writer,
                        pid,
                        connections,
                        priority,
                        ordering,
                    ) {
                        eprintln!(
                            "event=attach_error worker_pid={pid} kind={:?} error={error}",
                            error.kind()
                        );
                    }
                }));
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(2))
            }
            Err(error) => return Err(error),
        }
    }
    for client in clients {
        let _ = client.join();
    }
    let failure = session.ring.0.lock().unwrap().error.clone();
    drop(session);
    fs::remove_file(path)?;
    if let Some(error) = failure {
        return Err(io::Error::other(error));
    }
    Ok(())
}

fn inspect(path: &str) -> io::Result<()> {
    let mut stream = UnixStream::connect(path)?;
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    stream.write_all(b"CCI1\0\0\0\0\0\0\0\0")?;
    loop {
        let mut header = [0; 13];
        stream.read_exact(&mut header)?;
        let len = u32::from_le_bytes(header[9..].try_into().unwrap()) as usize;
        if len > CHUNK {
            return Err(io::Error::other("invalid inspection response"));
        }
        let mut bytes = vec![0; len];
        stream.read_exact(&mut bytes)?;
        if header[0] == 5 {
            println!();
            return Ok(());
        }
        if header[0] != 6 {
            return Err(io::Error::other("invalid inspection response"));
        }
        io::stdout().write_all(&bytes)?;
    }
}

fn worker() -> io::Result<()> {
    let mut state = std::mem::MaybeUninit::<libc::termios>::uninit();
    if unsafe { libc::tcgetattr(0, state.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let mut state = unsafe { state.assume_init() };
    unsafe {
        libc::cfmakeraw(&mut state);
    }
    if unsafe { libc::tcsetattr(0, libc::TCSANOW, &state) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let mut output = io::stdout();
    let flooding = Arc::new(AtomicBool::new(false));
    let flood_bytes = Arc::new(AtomicU64::new(0));
    let mut flood_thread: Option<thread::JoinHandle<()>> = None;
    writeln!(output, "PILOT_READY\r")?;
    output.flush()?;
    for line in io::stdin().lock().lines() {
        let line = line?;
        let mut args = line.split_whitespace();
        match args.next() {
            Some("E") => {
                let token = args.next().unwrap_or("");
                let text = if flooding.load(Ordering::Acquire) {
                    format!("\x1b[15;1HACK {token}\x1b[K")
                } else {
                    format!("ACK {token}\r\n")
                };
                output.write_all(text.as_bytes())?;
            }
            Some("F") => {
                let enabled = args.next() == Some("1");
                if enabled && flood_thread.is_none() {
                    output.write_all(b"\x1b[2J\x1b[H\x1b[15;1HACK idle\r\n")?;
                    flooding.store(true, Ordering::Release);
                    let active = flooding.clone();
                    flood_bytes.store(0, Ordering::Relaxed);
                    let counter = flood_bytes.clone();
                    flood_thread = Some(thread::spawn(move || {
                        let prefix = b"\x1b7\x1b[1;1H\x1b[38;2;12;34;56m";
                        let suffix = b"\x1b[0m\x1b8";
                        let mut packet = prefix.to_vec();
                        // Keep the foreground ACK on row 15 visible. Rewrite
                        // eight rows repeatedly inside each atomic 8 KiB burst.
                        while packet.len() < 8192 - suffix.len() {
                            let row = 1 + (packet.len() / 100) % 8;
                            packet.extend(
                                format!("\x1b[{row};1H{:080}", "background-output").as_bytes(),
                            );
                        }
                        packet.truncate(8192 - suffix.len());
                        // Finish in ground state even if the last text row was truncated.
                        packet.extend_from_slice(suffix);
                        let mut stdout = io::stdout();
                        let mut next = Instant::now();
                        while active.load(Ordering::Acquire) {
                            if stdout
                                .write_all(&packet)
                                .and_then(|_| stdout.flush())
                                .is_err()
                            {
                                break;
                            }
                            counter.fetch_add(packet.len() as u64, Ordering::Relaxed);
                            next += Duration::from_millis(4);
                            if let Some(wait) = next.checked_duration_since(Instant::now()) {
                                thread::sleep(wait);
                            } else {
                                next = Instant::now();
                            }
                        }
                    }));
                    output.write_all(b"\x1b[16;1HFLOOD_READY")?;
                } else if !enabled {
                    flooding.store(false, Ordering::Release);
                    if let Some(task) = flood_thread.take() {
                        let _ = task.join();
                    }
                    output.write_all(
                        format!(
                            "\x1b[16;1HFLOOD_STOPPED {}\x1b[K",
                            flood_bytes.load(Ordering::Relaxed)
                        )
                        .as_bytes(),
                    )?;
                }
            }
            Some("D") => {
                let ms: u64 = args
                    .next()
                    .unwrap_or("0")
                    .parse()
                    .map_err(io::Error::other)?;
                let token = args.next().unwrap_or("");
                thread::sleep(Duration::from_millis(ms.min(5000)));
                writeln!(output, "DELAYED {token}\r")?;
            }
            Some("B") => {
                let count: usize = args
                    .next()
                    .unwrap_or("0")
                    .parse()
                    .map_err(io::Error::other)?;
                if count > 128 * 1024 * 1024 {
                    return Err(io::Error::other("bulk limit"));
                }
                let line = b"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\r\n";
                let block: Vec<u8> = line.iter().copied().cycle().take(16384).collect();
                let started = Instant::now();
                let mut remaining = count;
                while remaining > 0 {
                    let n = remaining.min(block.len());
                    output.write_all(&block[..n])?;
                    remaining -= n;
                }
                writeln!(
                    output,
                    "\r\nBULK_DONE {count} {}\r",
                    started.elapsed().as_nanos()
                )?;
            }
            Some("S") => {
                let mut size = libc::winsize {
                    ws_row: 0,
                    ws_col: 0,
                    ws_xpixel: 0,
                    ws_ypixel: 0,
                };
                if unsafe { libc::ioctl(0, libc::TIOCGWINSZ as _, &mut size) } < 0 {
                    return Err(io::Error::last_os_error());
                }
                writeln!(output, "SIZE {} {}\r", size.ws_row, size.ws_col)?;
            }
            Some("T") => {
                let frames: usize = args
                    .next()
                    .unwrap_or("0")
                    .parse()
                    .map_err(io::Error::other)?;
                if frames == 0 || frames > 100000 {
                    return Err(io::Error::other("redraw frame bounds"));
                }
                output.write_all(
                    "\x1b[?1049h\x1b[2J\x1b[3;4H\x1b[38;2;12;34;56mтест 界e\u{301}\x1b[0m"
                        .as_bytes(),
                )?;
                for n in 0..frames {
                    write!(output, "\x1b[10;10HFRAME {n:06}")?;
                    output.flush()?;
                }
                write!(output, "\x1b[20;1HREDRAW_DONE {frames}\r\n")?;
            }
            Some("Q") => return Ok(()),
            _ => writeln!(output, "BAD_COMMAND")?,
        }
        output.flush()?;
    }
    Ok(())
}

fn main() -> io::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("serve") => serve(&args[1..]),
        Some("worker") => worker(),
        Some("inspect") if args.len() == 2 => inspect(&args[1]),
        _ => Err(io::Error::other(
            "Use serve SOCKET RING_BYTES -- PROGRAM [ARGS...] or worker",
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paused_reader_receives_a_partial_frame_exactly_once() {
        let (mut writer, mut reader) = UnixStream::pair().unwrap();
        let limit: libc::c_int = 4096;
        assert_eq!(
            unsafe {
                libc::setsockopt(
                    writer.as_raw_fd(),
                    libc::SOL_SOCKET,
                    libc::SO_SNDBUF,
                    std::ptr::from_ref(&limit).cast(),
                    std::mem::size_of_val(&limit) as _,
                )
            },
            0
        );
        writer
            .set_write_timeout(Some(Duration::from_millis(100)))
            .unwrap();
        let data: Vec<u8> = (0..CHUNK).map(|i| (i % 251) as u8).collect();
        let expected = data.clone();
        let sender = thread::spawn(move || {
            frame(&mut writer, DATA, 987, &data).unwrap();
        });
        thread::sleep(Duration::from_millis(600));
        let mut bytes = Vec::new();
        reader.read_to_end(&mut bytes).unwrap();
        sender.join().unwrap();
        assert_eq!(bytes.len(), 13 + expected.len());
        assert_eq!(bytes[0], DATA);
        assert_eq!(&bytes[1..9], &987u64.to_le_bytes());
        assert_eq!(&bytes[9..13], &(CHUNK as u32).to_le_bytes());
        assert_eq!(&bytes[13..], &expected);
    }

    #[test]
    fn bounded_replay_is_exact_and_evicted_sequences_are_explicit() {
        let mut ring = Ring::new(8);
        ring.push(b"abc");
        ring.push(b"def");
        assert_eq!(ring.read_at(2, CHUNK).unwrap(), b"cdef");
        ring.push(b"ghijk");
        assert_eq!((ring.start, ring.end), (3, 11));
        assert_eq!(ring.read_at(3, CHUNK).unwrap(), b"defghijk");
        assert_eq!(ring.read_at(8, CHUNK).unwrap(), b"ijk");
        assert_eq!(ring.read_at(11, CHUNK).unwrap(), b"");
        assert!(ring.read_at(2, CHUNK).is_none());
        assert!(ring.read_at(12, CHUNK).is_none());
        ring.push(b"0123456789");
        assert_eq!((ring.start, ring.end), (13, 21));
        assert_eq!(ring.read_at(13, CHUNK).unwrap(), b"23456789");
    }
}
