//! Bounded PTY drain and burst coalescing. Caller serializes reads with resize.
use serde_json::{json, Value};
use std::fs::File;
use std::io::{self, Read};
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

pub const LIMIT: usize = 16 * 1024;
const MAX_READS: usize = 32;
const BURST_GAP: Duration = Duration::from_millis(2);
const INPUT_GRACE: Duration = Duration::from_millis(2);

#[derive(Default)]
pub struct Counters {
    read_calls: AtomicU64,
    read_bytes: AtomicU64,
    batches: AtomicU64,
    max_bytes: AtomicU64,
    micro_waits: AtomicU64,
    interactive_batches: AtomicU64,
    window_us: AtomicU64,
}
impl Counters {
    pub fn configure(&self, window_us: u64) {
        self.window_us.store(window_us, Ordering::Relaxed);
    }
    pub fn snapshot(&self) -> Value {
        json!({"read_calls":self.read_calls.load(Ordering::Relaxed),
            "read_bytes":self.read_bytes.load(Ordering::Relaxed),
            "batches":self.batches.load(Ordering::Relaxed),
            "max_batch_bytes":self.max_bytes.load(Ordering::Relaxed),
            "micro_waits":self.micro_waits.load(Ordering::Relaxed),
            "interactive_batches":self.interactive_batches.load(Ordering::Relaxed),
            "window_us":self.window_us.load(Ordering::Relaxed),"limit_bytes":LIMIT})
    }
}

pub struct Priority {
    wake: File,
    origin: Instant,
    until: AtomicU64,
}
impl Priority {
    pub fn new() -> io::Result<Self> {
        let fd = unsafe { libc::eventfd(0, libc::EFD_CLOEXEC | libc::EFD_NONBLOCK) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self {
            wake: unsafe { File::from_raw_fd(fd) },
            origin: Instant::now(),
            until: AtomicU64::new(0),
        })
    }
    fn now(&self) -> u64 {
        self.origin.elapsed().as_nanos().min(u64::MAX as u128) as u64
    }
    pub fn active(&self) -> bool {
        self.now() < self.until.load(Ordering::Acquire)
    }
    pub fn notify(&self) {
        self.until.store(
            self.now().saturating_add(INPUT_GRACE.as_nanos() as u64),
            Ordering::Release,
        );
        let token = 1u64;
        loop {
            let result =
                unsafe { libc::write(self.wake.as_raw_fd(), std::ptr::from_ref(&token).cast(), 8) };
            if result >= 0 {
                break;
            }
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            // EAGAIN means the event counter is already readable.
            if error.kind() != io::ErrorKind::WouldBlock {
                eprintln!("event=batch_wake_failed error={error}");
            }
            break;
        }
    }
    fn drain(&self) {
        let mut token = 0u64;
        loop {
            let result = unsafe {
                libc::read(
                    self.wake.as_raw_fd(),
                    std::ptr::from_mut(&mut token).cast(),
                    8,
                )
            };
            if result >= 0 {
                return;
            }
            if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                return;
            }
        }
    }
}

fn poll(fd: RawFd, priority: &Priority, timeout: Duration) -> io::Result<(bool, bool)> {
    let remaining = timeout;
    let delay = libc::timespec {
        tv_sec: remaining.as_secs() as _,
        tv_nsec: remaining.subsec_nanos() as _,
    };
    let mut fds = [
        libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        },
        libc::pollfd {
            fd: priority.wake.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        },
    ];
    let result = unsafe { libc::ppoll(fds.as_mut_ptr(), 2, &delay, std::ptr::null()) };
    if result < 0 {
        let error = io::Error::last_os_error();
        if error.kind() == io::ErrorKind::Interrupted {
            return Ok((false, false));
        }
        return Err(error);
    }
    if fds.iter().any(|p| p.revents & libc::POLLNVAL != 0) {
        return Err(io::Error::other("invalid batching descriptor"));
    }
    let urgent = fds[1].revents != 0;
    if urgent {
        priority.drain();
    }
    Ok((fds[0].revents != 0, urgent))
}

pub fn wait(fd: RawFd, priority: &Priority) -> io::Result<bool> {
    Ok(poll(fd, priority, Duration::from_millis(100))?.0)
}

pub struct Reader {
    buffer: Vec<u8>,
    window: Duration,
    previous: Option<Instant>,
    burst: usize,
}
pub struct Batch<'a> {
    pub data: &'a [u8],
    pub eof: bool,
    pub error: Option<io::Error>,
}
impl Reader {
    pub fn new() -> io::Result<Self> {
        let micros = match std::env::var("CC_PILOT_BATCH_US") {
            Ok(value) => value.parse::<u64>().map_err(io::Error::other)?,
            Err(std::env::VarError::NotPresent) => 250,
            Err(error) => return Err(io::Error::other(error)),
        };
        if micros > 1000 {
            return Err(io::Error::other("CC_PILOT_BATCH_US must be 0..1000"));
        }
        Ok(Self {
            buffer: vec![0; LIMIT],
            window: Duration::from_micros(micros),
            previous: None,
            burst: 0,
        })
    }
    pub fn window_us(&self) -> u64 {
        self.window.as_micros() as u64
    }
    /// Never wait on a fresh isolated output. Only an established burst may wait.
    pub fn read_ready<'a>(
        &'a mut self,
        reader: &mut (impl Read + AsRawFd),
        priority: &Priority,
        counters: &Counters,
    ) -> io::Result<Batch<'a>> {
        let now = Instant::now();
        self.burst = if self
            .previous
            .is_some_and(|last| now.duration_since(last) <= BURST_GAP)
        {
            self.burst.saturating_add(1)
        } else {
            1
        };
        let deadline = now + self.window;
        let mut length = 0;
        let mut eof = false;
        let mut failure = None;
        let mut interactive = false;
        for _ in 0..MAX_READS {
            counters.read_calls.fetch_add(1, Ordering::Relaxed);
            match reader.read(&mut self.buffer[length..]) {
                Ok(0) => {
                    eof = true;
                    break;
                }
                Ok(n) => {
                    length += n;
                    counters.read_bytes.fetch_add(n as u64, Ordering::Relaxed);
                    if priority.active() {
                        interactive = true;
                        break;
                    }
                    if length == LIMIT {
                        break;
                    }
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    if length == 0 || self.burst < 2 || self.window.is_zero() {
                        break;
                    }
                    if priority.active() {
                        interactive = true;
                        break;
                    }
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    if remaining.is_zero() {
                        break;
                    }
                    counters.micro_waits.fetch_add(1, Ordering::Relaxed);
                    let (ready, urgent) = match super::profile::measure(7, || {
                        poll(reader.as_raw_fd(), priority, remaining)
                    }) {
                        Ok(ready) => ready,
                        Err(error) => {
                            failure = Some(error);
                            eof = true;
                            break;
                        }
                    };
                    if urgent {
                        interactive = true;
                        break;
                    }
                    if !ready {
                        break;
                    }
                }
                Err(error) if error.raw_os_error() == Some(libc::EIO) => {
                    eof = true;
                    break;
                }
                Err(error) => {
                    if length == 0 {
                        return Err(error);
                    }
                    failure = Some(error);
                    eof = true;
                    break;
                }
            }
        }
        if length > 0 {
            self.previous = Some(Instant::now());
            counters.batches.fetch_add(1, Ordering::Relaxed);
            counters
                .max_bytes
                .fetch_max(length as u64, Ordering::Relaxed);
            if interactive {
                counters.interactive_batches.fetch_add(1, Ordering::Relaxed);
            }
        }
        Ok(Batch {
            data: &self.buffer[..length],
            eof,
            error: failure,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::os::unix::net::UnixStream;
    #[test]
    fn isolated_echo_never_enters_coalescing_wait() {
        let (mut reader, mut writer) = UnixStream::pair().unwrap();
        reader.set_nonblocking(true).unwrap();
        writer.write_all(b"echo").unwrap();
        let priority = Priority::new().unwrap();
        let stats = Counters::default();
        let mut batcher = Reader::new().unwrap();
        assert_eq!(
            batcher
                .read_ready(&mut reader, &priority, &stats)
                .unwrap()
                .data,
            b"echo"
        );
        assert_eq!(stats.micro_waits.load(Ordering::Relaxed), 0);
        priority.notify();
        assert!(
            poll(reader.as_raw_fd(), &priority, Duration::from_secs(1))
                .unwrap()
                .1
        );
        assert!(priority.until.load(Ordering::Acquire) > 0);
    }
    #[test]
    fn short_reads_are_grouped_without_losing_eof_tail_or_order() {
        struct Short(UnixStream);
        impl AsRawFd for Short {
            fn as_raw_fd(&self) -> RawFd {
                self.0.as_raw_fd()
            }
        }
        impl Read for Short {
            fn read(&mut self, data: &mut [u8]) -> io::Result<usize> {
                let n = data.len().min(32);
                self.0.read(&mut data[..n])
            }
        }
        let (reader, mut writer) = UnixStream::pair().unwrap();
        reader.set_nonblocking(true).unwrap();
        let data: Vec<u8> = (0..LIMIT + 19).map(|i| (i % 251) as u8).collect();
        writer.write_all(&data).unwrap();
        drop(writer);
        let priority = Priority::new().unwrap();
        let stats = Counters::default();
        let mut batcher = Reader::new().unwrap();
        let mut reader = Short(reader);
        let mut actual = Vec::<u8>::new();
        loop {
            let batch = batcher.read_ready(&mut reader, &priority, &stats).unwrap();
            assert!(batch.data.len() <= LIMIT);
            actual.extend_from_slice(batch.data);
            if batch.eof {
                break;
            }
        }
        assert_eq!(actual, data);
        assert!(stats.batches.load(Ordering::Relaxed) < stats.read_calls.load(Ordering::Relaxed));
    }
    #[test]
    fn error_after_short_read_returns_the_bytes_before_reporting_failure() {
        struct Fails(UnixStream, bool);
        impl AsRawFd for Fails {
            fn as_raw_fd(&self) -> RawFd {
                self.0.as_raw_fd()
            }
        }
        impl Read for Fails {
            fn read(&mut self, data: &mut [u8]) -> io::Result<usize> {
                if self.1 {
                    return Err(io::Error::other("injected read failure"));
                }
                self.1 = true;
                self.0.read(data)
            }
        }
        let (reader, mut writer) = UnixStream::pair().unwrap();
        reader.set_nonblocking(true).unwrap();
        writer.write_all(b"tail").unwrap();
        let mut reader = Fails(reader, false);
        let priority = Priority::new().unwrap();
        let stats = Counters::default();
        let mut batcher = Reader::new().unwrap();
        let batch = batcher.read_ready(&mut reader, &priority, &stats).unwrap();
        assert_eq!(batch.data, b"tail");
        assert!(batch.eof && batch.error.is_some());
    }
}
