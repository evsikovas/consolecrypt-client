//! Bounded control RPC, kept off the PTY byte stream. One request per connection.
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{self, ErrorKind, Read, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

pub const MAGIC: &[u8; 4] = b"CCC2";
pub const MAX_REQUEST: usize = 64 * 1024;
pub const MAX_RESPONSE: usize = 8 * 1024 * 1024;

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub id: u64,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

pub fn serve_after_hello(
    stream: &mut UnixStream,
    hello: [u8; 12],
    handle: impl FnOnce(&Request) -> io::Result<Value>,
) -> io::Result<()> {
    if &hello[..4] != MAGIC {
        return Err(io::Error::other("unknown control protocol"));
    }
    let length = u64::from_le_bytes(hello[4..].try_into().unwrap());
    if length == 0 || length > MAX_REQUEST as u64 {
        return Err(io::Error::other("control request exceeds limit"));
    }
    stream.set_read_timeout(Some(Duration::from_secs(3)))?;
    stream.set_write_timeout(Some(Duration::from_secs(3)))?;
    let mut body = vec![0; length as usize];
    stream.read_exact(&mut body)?;
    let request: Request = serde_json::from_slice(&body)?;
    if request.method.is_empty() || request.method.len() > 64 {
        return Err(io::Error::other("invalid control method"));
    }
    let response = match handle(&request) {
        Ok(result) => json!({"id":request.id,"ok":true,"result":result}),
        Err(error) => json!({"id":request.id,"ok":false,"error":{
            "code":format!("{:?}",error.kind()),"message":error.to_string()}}),
    };
    let mut bytes = serde_json::to_vec(&response)?;
    if bytes.len() > MAX_RESPONSE {
        bytes = serde_json::to_vec(&json!({"id":request.id,"ok":false,
            "error":{"code":"ResponseTooLarge","message":"control response exceeds limit"}}))?;
    }
    stream.write_all(&(bytes.len() as u32).to_le_bytes())?;
    stream.write_all(&bytes)
}

pub fn call(socket: &Path, method: &str, params: Value) -> io::Result<Value> {
    call_timeout(socket, method, params, Duration::from_secs(30))
}
pub fn call_timeout(socket: &Path, method: &str, params: Value, timeout: Duration) -> io::Result<Value> {
    let request = Request { id: 1, method: method.to_owned(), params };
    let bytes = serde_json::to_vec(&request)?;
    if bytes.len() > MAX_REQUEST {
        return Err(io::Error::other("control request exceeds limit"));
    }
    let mut stream = UnixStream::connect(socket)?;
    stream.set_read_timeout(Some(timeout))?;
    stream.set_write_timeout(Some(Duration::from_secs(3)))?;
    stream.write_all(MAGIC)?;
    stream.write_all(&(bytes.len() as u64).to_le_bytes())?;
    stream.write_all(&bytes)?;
    let mut length = [0; 4];
    stream.read_exact(&mut length)?;
    let length = u32::from_le_bytes(length) as usize;
    if length == 0 || length > MAX_RESPONSE {
        return Err(io::Error::other("invalid control response length"));
    }
    let mut bytes = vec![0; length];
    stream.read_exact(&mut bytes)?;
    let response: Value = serde_json::from_slice(&bytes)?;
    if response["id"] != request.id {
        return Err(io::Error::other("control response id mismatch"));
    }
    match response["ok"].as_bool() {
        Some(true) => response.get("result").cloned().ok_or_else(|| io::Error::other("missing control result")),
        Some(false) => Err(io::Error::other(response["error"].to_string())),
        None => Err(io::Error::other("invalid control response status")),
    }
}

#[derive(Default)]
struct State {
    next: u64,
    viewers: BTreeMap<u64, UnixStream>,
    accepted: u64,
    forced_detaches: u64,
    last_end: Value,
}

/// Leave room for short-lived control requests even during a shared session.
pub const MAX_VIEWERS: usize = 16;

/// Each data connection has its own output cursor and socket lifetime.
#[derive(Clone, Default)]
pub struct Connections(Arc<Mutex<State>>, Arc<Traffic>);
#[derive(Default)]
struct Traffic {
    input_bytes: AtomicU64,
    source_bytes: AtomicU64,
    payload_bytes: AtomicU64,
    output_frames: AtomicU64,
    packed_frames: AtomicU64,
}
pub struct Attachment(Connections, u64);
impl Attachment {
    pub fn id(&self) -> u64 {
        self.1
    }
}
impl Connections {
    pub fn register(&self, stream: &UnixStream) -> io::Result<Attachment> {
        let mut state = self.0.lock().unwrap();
        if state.viewers.len() >= MAX_VIEWERS {
            return Err(io::Error::new(ErrorKind::WouldBlock, "session viewer limit reached"));
        }
        let stream = stream.try_clone()?;
        state.next += 1;
        let id = state.next;
        state.accepted += 1;
        state.viewers.insert(id, stream);
        Ok(Attachment(self.clone(), id))
    }
    pub fn detach(&self) -> io::Result<bool> {
        let mut state = self.0.lock().unwrap();
        // Old control clients cannot identify which viewer issued the request.
        // A data client can always detach by closing only its own stream.
        if state.viewers.len() > 1 {
            return Err(io::Error::other("multiple viewers attached; close the intended data channel"));
        }
        if let Some(stream) = state.viewers.values().next() {
            stream.shutdown(Shutdown::Both)?;
            state.forced_detaches += 1;
            Ok(true)
        } else {
            Ok(false)
        }
    }
    pub fn snapshot(&self) -> Value {
        let state = self.0.lock().unwrap();
        json!({"attached":!state.viewers.is_empty(), "viewers":state.viewers.len(), "accepted":state.accepted,
            "forced_detaches":state.forced_detaches,"last_connection_end":state.last_end,
            "input_bytes":self.1.input_bytes.load(Ordering::Relaxed),
            "source_bytes":self.1.source_bytes.load(Ordering::Relaxed),
            "payload_bytes":self.1.payload_bytes.load(Ordering::Relaxed),
            "output_frames":self.1.output_frames.load(Ordering::Relaxed),
            "packed_frames":self.1.packed_frames.load(Ordering::Relaxed)})
    }
    pub fn input(&self, bytes: usize) {
        self.1.input_bytes.fetch_add(bytes as u64,Ordering::Relaxed);
    }
    pub fn output(&self, source: usize, payload: usize, packed: bool) {
        self.1.source_bytes.fetch_add(source as u64,Ordering::Relaxed);
        self.1.payload_bytes.fetch_add(payload as u64,Ordering::Relaxed);
        self.1.output_frames.fetch_add(1,Ordering::Relaxed);
        if packed { self.1.packed_frames.fetch_add(1,Ordering::Relaxed); }
    }
    pub fn ended(&self, direction: &str, result: &io::Result<()>) {
        let timestamp=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis();
        let event=match result {
            Ok(())=>json!({"direction":direction,"at_unix_ms":timestamp,"ok":true}),
            Err(error)=>json!({"direction":direction,"at_unix_ms":timestamp,"ok":false,
                "kind":format!("{:?}",error.kind()),"message":error.to_string().chars().take(4096).collect::<String>()}),
        };
        self.0.lock().unwrap().last_end=event;
    }
}
impl Drop for Attachment {
    fn drop(&mut self) {
        let mut state = self.0.0.lock().unwrap();
        state.viewers.remove(&self.1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn invalid_length_is_rejected_before_body_allocation() {
        let (mut client, _peer) = UnixStream::pair().unwrap();
        let mut hello = [0; 12];
        hello[..4].copy_from_slice(MAGIC);
        hello[4..].copy_from_slice(&((MAX_REQUEST as u64)+1).to_le_bytes());
        assert!(serve_after_hello(&mut client, hello, |_| panic!("must not dispatch")).is_err());
    }
    #[test]
    fn control_detach_closes_only_registered_connection() {
        let registry = Connections::default();
        let (viewer, mut peer) = UnixStream::pair().unwrap();
        let guard = registry.register(&viewer).unwrap();
        let (other, _other_peer) = UnixStream::pair().unwrap();
        let other_guard = registry.register(&other).unwrap();
        assert_ne!(guard.id(), other_guard.id());
        assert_eq!(registry.snapshot()["viewers"], 2);
        assert!(registry.detach().is_err());
        drop(other_guard);
        assert_eq!(registry.snapshot()["viewers"], 1);
        assert!(registry.detach().unwrap());
        assert_eq!(peer.read(&mut [0]).unwrap(), 0);
        drop(guard);
        assert!(!registry.detach().unwrap());
        assert_eq!(registry.snapshot()["accepted"], 2);
    }
}
