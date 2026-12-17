//! Native database sessions. Credentials and driver connections remain native;
//! the bridge exchanges only bounded metadata and explicitly requested rows.

pub mod types;
pub use types::*;
pub mod cassandra;
mod cassandra_value;
mod clickhouse;
pub mod csv_import;
pub mod designer;
pub mod details;
pub mod edit;
pub mod export;
pub mod guard;
pub mod import;
pub mod introspect;
mod mongo;
#[cfg(any(
    target_os = "windows",
    target_os = "macos",
    target_os = "linux",
    target_os = "android"
))]
mod mssql;
mod mysql;
pub mod parser;
mod postgres;
mod postgres_value;
mod redis_driver;
pub mod row_changes;
pub mod session;
mod sqlite;
pub mod sqlite_cli;
mod sqlite_introspect;
pub mod streaming;
mod temporal;
pub mod transport;
pub use session::{DbSession, SqliteTarget};
pub use sqlite::{
    check_file as sqlite_check_file, create_file as sqlite_create_file, SQLITE_HEADER,
};

/// Columns whose values are treated as secrets (masked by default, copied with
/// clipboard auto-clear): password, token, secret, API/private keys and the like.
pub fn sensitive_column(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    [
        "password",
        "passwd",
        "pwd",
        "token",
        "secret",
        "api_key",
        "apikey",
        "private_key",
        "credential",
        "salt",
        "otp",
    ]
    .iter()
    .any(|marker| name.contains(marker))
        || name.ends_with("_hash")
        || name == "hash"
}
