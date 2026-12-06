//! Standalone CPU diagnostic: same full VT/history, no PTY/journal/network.
use cc_terminal_agent_pilot::Vt;
use std::time::Instant;

fn main() {
    let count: usize = std::env::args()
        .nth(1)
        .unwrap_or_else(|| "8".into())
        .parse()
        .unwrap();
    assert!((1..=100).contains(&count));
    let bytes = b"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\r\n".repeat(65536);
    for trial in 0..count {
        let mut vt = Vt::new(24, 80, 2000);
        let start = Instant::now();
        for chunk in bytes.chunks(16384) {
            assert!(vt.feed(chunk).is_empty());
        }
        let ns = start.elapsed().as_nanos();
        let report = vt.report();
        let crc = crc32fast::hash(&serde_json::to_vec(&report).unwrap());
        println!(
            "{}",
            serde_json::json!({"trial":trial,"bytes":bytes.len(),"feed_ns":ns,
            "history_rows":report["history"].as_array().unwrap().len(),"report_crc32":crc})
        );
    }
}
