//! Opt-in stage timings. Disabled in benchmark runs; inspection returns totals.
use serde_json::{json, Value};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;
use std::time::Instant;

struct Counter {
    count: AtomicU64,
    ns: AtomicU64,
    max_ns: AtomicU64,
}
static COUNTERS: [Counter; 12] = [const {
    Counter {
        count: AtomicU64::new(0),
        ns: AtomicU64::new(0),
        max_ns: AtomicU64::new(0),
    }
}; 12];
static ENABLED: OnceLock<bool> = OnceLock::new();
fn enabled() -> bool {
    *ENABLED.get_or_init(|| std::env::var_os("CC_PILOT_PROFILE").is_some())
}
pub fn measure<T>(index: usize, work: impl FnOnce() -> T) -> T {
    if !enabled() {
        return work();
    }
    let start = Instant::now();
    let result = work();
    let elapsed = start.elapsed().as_nanos().min(u64::MAX as u128) as u64;
    let counter = &COUNTERS[index];
    counter.count.fetch_add(1, Ordering::Relaxed);
    counter.ns.fetch_add(elapsed, Ordering::Relaxed);
    counter.max_ns.fetch_max(elapsed, Ordering::Relaxed);
    result
}
pub fn snapshot() -> Value {
    if !enabled() {
        return Value::Null;
    }
    let mut result = serde_json::Map::new();
    for (name, c) in [
        "journal_append",
        "server_vt",
        "query_filter",
        "reader_lock_wait",
        "replay_copy",
        "periodic_sync",
        "pty_batch_read",
        "batch_wait",
        "output_codec",
        "output_write",
        "sender_lock_wait",
        "ring_push",
    ]
    .iter()
    .zip(COUNTERS.iter())
    {
        result.insert(
            (*name).to_owned(),
            json!({
            "count":c.count.load(Ordering::Relaxed), "total_ns":c.ns.load(Ordering::Relaxed),
            "max_ns":c.max_ns.load(Ordering::Relaxed)}),
        );
    }
    Value::Object(result)
}
