//! Control handlers for one daemon. No terminal output is encoded as JSON.
use super::{profile, Ring};
use cc_terminal_agent_pilot::control::{Connections, Request};
use serde_json::{json, Value};
use std::io;
use std::sync::{Arc, Condvar, Mutex};

pub fn handle(
    request: &Request,
    ring: &Arc<(Mutex<Ring>, Condvar)>,
    pid: u32,
    connections: &Connections,
    ordering: &Mutex<()>,
) -> io::Result<Value> {
    match request.method.as_str() {
        "protocol.info" => Ok(json!({"control":"CCC2/1", "data":"CCP2", "multi_viewer":true,
            "methods":["protocol.info","session.get","session.snapshot","session.checkpoint",
                       "session.detach","diagnostics.get"]})),
        "session.detach" => Ok(json!({"requested":connections.detach()?})),
        "session.get" | "diagnostics.get" => {
            let _ordered = ordering.lock().unwrap();
            let state = ring.0.lock().unwrap();
            Ok(
                json!({"worker_pid":pid,"sequence":state.end,"oldest":state.start,
                "retained_bytes":state.data.len(),"ring_capacity":state.capacity,
                "eof":state.eof,"durable":state.store.is_some(),"restored_bytes":state.restored_bytes,
                "error":state.error,"rows":state.vt.as_ref().map(|v|v.rows()),
                "cols":state.vt.as_ref().map(|v|v.cols()),"connections":connections.snapshot(),
                "profile":profile::snapshot(),"batching":state.batching.snapshot(),
                "journal_records":state.store.as_ref().map(|s|s.records),
                "journal_bytes":state.store.as_ref().map(|s|s.bytes)}),
            )
        }
        "session.snapshot" => {
            let _ordered = ordering.lock().unwrap();
            let state = ring.0.lock().unwrap();
            let vt = state
                .vt
                .as_ref()
                .ok_or_else(|| io::Error::other("raw session has no server VT"))?;
            Ok(
                json!({"sequence":state.end,"rows":vt.rows(),"cols":vt.cols(),
                "encoding":"ansi-utf8","content":String::from_utf8_lossy(&vt.snapshot())}),
            )
        }
        "session.checkpoint" => {
            let _ordered = ordering.lock().unwrap();
            let mut state = ring.0.lock().unwrap();
            if state.store.is_none() {
                return Err(io::Error::other("volatile session cannot checkpoint"));
            }
            state.checkpoint(pid)?;
            Ok(json!({"sequence":state.end,"durable":true}))
        }
        _ => Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "unknown session control method",
        )),
    }
}
