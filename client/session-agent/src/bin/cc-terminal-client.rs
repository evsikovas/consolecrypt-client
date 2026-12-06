//! Native Unix display client. Use an SSH StreamLocal forward for remote access.
#![cfg(unix)]
use cc_terminal_agent_pilot::wire::{OutputDecoder, LARGE_DATA, LARGE_HELLO, MAX_DATA, PACKED_DATA, PACKED_HELLO, PACKED_READY};
use std::io::{self, IoSlice, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

static STOP: AtomicBool = AtomicBool::new(false);
static RESIZED: AtomicBool = AtomicBool::new(true);
extern "C" fn stop(_: libc::c_int) {
    STOP.store(true, Ordering::Relaxed);
}
extern "C" fn resize(_: libc::c_int) {
    RESIZED.store(true, Ordering::Relaxed);
}

struct Terminal(libc::termios);
impl Terminal {
    fn raw() -> io::Result<Self> {
        if unsafe { libc::isatty(0) } != 1 {
            return Err(io::Error::other("Run in an interactive terminal"));
        }
        let mut saved = std::mem::MaybeUninit::<libc::termios>::uninit();
        if unsafe { libc::tcgetattr(0, saved.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let saved = unsafe { saved.assume_init() };
        let mut raw = saved;
        unsafe {
            libc::cfmakeraw(&mut raw);
        }
        if unsafe { libc::tcsetattr(0, libc::TCSANOW, &raw) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self(saved))
    }
}
impl Drop for Terminal {
    fn drop(&mut self) {
        unsafe {
            libc::tcsetattr(0, libc::TCSANOW, &self.0);
        }
    }
}

fn send(stream: &mut UnixStream, kind: u8, payload: &[u8]) -> io::Result<()> {
    let mut header = [0; 5];
    header[0] = kind;
    header[1..].copy_from_slice(&(payload.len() as u32).to_le_bytes());
    let mut parts = [IoSlice::new(&header), IoSlice::new(payload)];
    let mut remaining = &mut parts[..];
    while !remaining.is_empty() {
        match stream.write_vectored(remaining) {
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "Pilot connection closed",
                ))
            }
            Ok(n) => IoSlice::advance_slices(&mut remaining, n),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn open_view(path: &str, offset: u64, large_output: bool) -> io::Result<(UnixStream, Option<OutputDecoder>)> {
    let connect = |magic: &[u8; 4]| -> io::Result<UnixStream> {
        let mut stream = UnixStream::connect(path)?;
        stream.set_read_timeout(Some(Duration::from_secs(5)))?;
        stream.set_write_timeout(Some(Duration::from_secs(5)))?;
        let mut hello = [0; 12];
        hello[..4].copy_from_slice(magic);
        hello[4..].copy_from_slice(&offset.to_le_bytes());
        stream.write_all(&hello)?;
        Ok(stream)
    };
    for (hello, limit) in [(LARGE_HELLO, LARGE_DATA), (PACKED_HELLO, MAX_DATA)] {
        if hello == LARGE_HELLO && !large_output {
            continue;
        }
        let mut stream = connect(hello)?;
        let mut kind = [0; 1];
        let legacy = loop {
            match stream.read(&mut kind) {
                Ok(0) => break true,
                Ok(_) => break false,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) if error.kind() == io::ErrorKind::ConnectionReset => break true,
                Err(error) => return Err(error),
            }
        };
        if legacy {
            continue;
        }
        let mut rest = [0; 12];
        stream.read_exact(&mut rest)?;
        if kind[0] != PACKED_READY || rest[..8] != offset.to_le_bytes() || rest[8..] != [0; 4] {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid packed handshake",
            ));
        }
        return Ok((stream, Some(OutputDecoder::with_limit(limit))));
    }
    Ok((connect(b"CCP2")?, None))
}

fn display(
    stream: &mut UnixStream,
    sequence: &mut u64,
    output: &mut impl Write,
    decoder: &mut Option<OutputDecoder>,
) -> io::Result<bool> {
    let mut header = [0; 13];
    stream.read_exact(&mut header)?;
    let kind = header[0];
    let offset = u64::from_le_bytes(header[1..9].try_into().unwrap());
    let size = u32::from_le_bytes(header[9..].try_into().unwrap()) as usize;
    if size > 65536 {
        return Err(io::Error::other("Unbounded pilot frame"));
    }
    let mut payload = vec![0; size];
    stream.read_exact(&mut payload)?;
    match kind {
        8 if size == 4 => {
            *sequence = offset;
        } // Geometry is carried by the following ANSI projection.
        4 | 5 => {
            *sequence = offset;
            output.write_all(&payload)?;
        }
        1 | 2 | PACKED_DATA => {
            if kind == PACKED_DATA {
                payload = decoder
                    .as_mut()
                    .ok_or_else(|| io::Error::other("unexpected packed frame"))?
                    .unpack(&payload)?;
            }
            if offset != *sequence {
                return Err(io::Error::other("Pilot output sequence discontinuity"));
            }
            output.write_all(&payload)?;
            *sequence += payload.len() as u64;
            if kind == 2 {
                output.flush()?;
                return Ok(false);
            }
        }
        3 => {
            return Err(io::Error::other(format!(
                "Replay gap at {offset}; reattach for a fresh snapshot"
            )))
        }
        7 => {
            return Err(io::Error::other(
                String::from_utf8_lossy(&payload).into_owned(),
            ))
        }
        _ => return Err(io::Error::other("Unsupported pilot frame")),
    }
    output.flush()?;
    Ok(true)
}

fn main() -> io::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let large_output = args.first().is_some_and(|arg| arg == "--large-output");
    let args = &args[usize::from(large_output)..];
    if args.is_empty() || args.len() > 2 {
        return Err(io::Error::other(
            "Usage: cc-terminal-client [--large-output] SOCKET [REPLAY_OFFSET]; Ctrl-] detaches",
        ));
    }
    let mut sequence = if let Some(value) = args.get(1) {
        value.parse().map_err(io::Error::other)?
    } else {
        u64::MAX
    };
    let (mut stream, mut decoder) = open_view(&args[0], sequence, large_output)?;
    unsafe {
        libc::signal(libc::SIGTERM, stop as *const () as libc::sighandler_t);
        libc::signal(libc::SIGINT, stop as *const () as libc::sighandler_t);
        libc::signal(libc::SIGWINCH, resize as *const () as libc::sighandler_t);
    }
    let terminal = Terminal::raw()?;
    let mut output = io::stdout().lock();
    let mut input = io::stdin().lock();
    let result = (|| {
        while !STOP.load(Ordering::Relaxed) {
            if RESIZED.swap(false, Ordering::Relaxed) {
                let mut size = std::mem::MaybeUninit::<libc::winsize>::uninit();
                if unsafe { libc::ioctl(0, libc::TIOCGWINSZ as _, size.as_mut_ptr()) } != 0 {
                    return Err(io::Error::last_os_error());
                }
                let size = unsafe { size.assume_init() };
                let mut data = size.ws_row.max(1).to_le_bytes().to_vec();
                data.extend(size.ws_col.max(2).to_le_bytes());
                send(&mut stream, 17, &data)?;
            }
            let mut polls = [
                libc::pollfd {
                    fd: 0,
                    events: libc::POLLIN,
                    revents: 0,
                },
                libc::pollfd {
                    fd: stream.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                },
            ];
            if unsafe { libc::poll(polls.as_mut_ptr(), 2, 100) } < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(error);
            }
            if polls[1].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0
                && !display(&mut stream, &mut sequence, &mut output, &mut decoder)?
            {
                break;
            }
            if polls[0].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
                let mut bytes = [0; 4096];
                let count = input.read(&mut bytes)?;
                let split = bytes[..count].iter().position(|&b| b == 0x1d);
                let end = split.unwrap_or(count);
                if end > 0 {
                    send(&mut stream, 16, &bytes[..end])?;
                }
                if count == 0 || split.is_some() {
                    break;
                }
            }
        }
        Ok(())
    })();
    drop(output);
    drop(input);
    drop(terminal);
    eprintln!("\r\nDetached. Last received offset: {sequence}");
    result
}
