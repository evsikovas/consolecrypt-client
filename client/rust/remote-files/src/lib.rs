//! Operations are scoped to one explicitly selected bucket or NFS export.
mod nfs_client;
mod s3;
mod smb_client;

use secrecy::SecretString;
use serde::{Deserialize, Serialize};
use std::path::Path;
use tokio::{fs::File, io::AsyncWriteExt};

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum Error {
    #[error("invalid")]
    Invalid,
    #[error("denied")]
    Denied,
    #[error("exists")]
    Exists,
    #[error("missing")]
    Missing,
    #[error("network")]
    Network,
    #[error("timeout")]
    Timeout,
    #[error("protocol")]
    Protocol,
    #[error("local")]
    Local,
    #[error("large")]
    Large,
    #[error("not_empty")]
    NotEmpty,
    #[error("preview")]
    Preview,
}
type Result<T> = std::result::Result<T, Error>;

pub use cc_models::storage::Connection;

pub fn validate_connection(connection: &Connection) -> Result<()> {
    match connection {
        Connection::S3(c) | Connection::Minio(c) | Connection::Rustfs(c) | Connection::Ceph(c) => {
            s3::url(c).map(|_| ())
        }
        Connection::Smb(c) => smb_client::validate(c),
        Connection::Nfs(c) => nfs_client::validate(c),
    }
}
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    List {
        path: String,
        cursor: Option<String>,
    },
    Download {
        path: String,
        local: String,
        #[serde(default)]
        replace: bool,
    },
    Upload {
        path: String,
        local: String,
        #[serde(default)]
        replace: bool,
    },
    Preview {
        path: String,
    },
    Mkdir {
        path: String,
    },
    Delete {
        path: String,
        directory: bool,
    },
}
#[derive(Serialize)]
pub(crate) struct Entry {
    name: String,
    kind: &'static str,
    size: Option<u64>,
}
#[derive(Serialize)]
pub(crate) struct Page {
    entries: Vec<Entry>,
    next: Option<String>,
}
pub struct Storage(Backend);
enum Backend {
    S3(Box<s3::Client>),
    Nfs(Box<tokio::sync::Mutex<nfs_client::Client>>),
    Smb(Box<smb_client::Client>),
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && !matches!(name, "." | "..")
        && !name.contains(['/', '\\'])
        && !name.chars().any(char::is_control)
}
fn check_path(path: &str, root: bool) -> Result<()> {
    if path.len() <= 4096 && ((root && path.is_empty()) || path.split('/').all(valid_name)) {
        Ok(())
    } else {
        Err(Error::Invalid)
    }
}

pub const PREVIEW_BYTES: usize = 64 * 1024;
impl Storage {
    pub async fn connect(config: Connection, secret: SecretString) -> Result<Self> {
        let backend = match config {
            Connection::S3(c)
            | Connection::Rustfs(c)
            | Connection::Minio(c)
            | Connection::Ceph(c) => Backend::S3(Box::new(s3::Client::new(c, secret)?)),
            Connection::Smb(c) => {
                Backend::Smb(Box::new(smb_client::Client::connect(c, secret).await?))
            }
            Connection::Nfs(c) => Backend::Nfs(Box::new(tokio::sync::Mutex::new(
                nfs_client::Client::connect(c).await?,
            ))),
        };
        Ok(Self(backend))
    }

    pub async fn execute(&self, req: Request) -> Result<serde_json::Value> {
        use serde_json::Value;
        let path = match &req {
            Request::List { path, .. }
            | Request::Preview { path }
            | Request::Download { path, .. }
            | Request::Upload { path, .. }
            | Request::Mkdir { path }
            | Request::Delete { path, .. } => path,
        };
        check_path(path, matches!(req, Request::List { .. }))?;
        let native_path = format!("/{path}");
        match req {
            Request::List { path, cursor } => {
                if cursor.as_ref().is_some_and(|s| s.len() > 16384) {
                    return Err(Error::Invalid);
                }
                let page = match &self.0 {
                    Backend::S3(c) => c.list(&path, cursor).await?,
                    Backend::Smb(c) => c.list(&path, cursor).await?,
                    Backend::Nfs(c) => c.lock().await.list(&native_path, cursor).await?,
                };
                serde_json::to_value(page).map_err(|_| Error::Protocol)
            }
            Request::Download {
                path,
                local,
                replace,
            } => {
                let destination = Path::new(&local);
                if !destination.is_absolute() {
                    return Err(Error::Invalid);
                }
                let parent = destination.parent().ok_or(Error::Invalid)?;
                let temp = tempfile::NamedTempFile::new_in(parent).map_err(|_| Error::Local)?;
                let (handle, temp) = temp.into_parts();
                let mut out = File::from_std(handle);
                match &self.0 {
                    Backend::S3(c) => c.download(&path, &mut out).await?,
                    Backend::Smb(c) => c.download(&path, &mut out).await?,
                    Backend::Nfs(c) => c.lock().await.download(&native_path, &mut out).await?,
                }
                out.flush().await.map_err(|_| Error::Local)?;
                out.sync_all().await.map_err(|_| Error::Local)?;
                drop(out);
                let result = if replace {
                    temp.persist(destination)
                } else {
                    temp.persist_noclobber(destination)
                };
                result.map_err(|e| {
                    if e.error.kind() == std::io::ErrorKind::AlreadyExists {
                        Error::Exists
                    } else {
                        Error::Local
                    }
                })?;
                Ok(Value::Null)
            }
            Request::Upload {
                path,
                local,
                replace,
            } => {
                if !Path::new(&local).is_absolute() {
                    return Err(Error::Invalid);
                }
                if !tokio::fs::metadata(&local)
                    .await
                    .map_err(|_| Error::Local)?
                    .is_file()
                {
                    return Err(Error::Local);
                }
                let source = File::open(local).await.map_err(|_| Error::Local)?;
                match &self.0 {
                    Backend::S3(c) => c.upload(&path, source, replace).await?,
                    Backend::Smb(c) => c.upload(&path, source, replace).await?,
                    Backend::Nfs(c) => c.lock().await.upload(&native_path, source, replace).await?,
                }
                Ok(Value::Null)
            }
            Request::Preview { path } => {
                let bytes = match &self.0 {
                    Backend::S3(c) => c.preview(&path).await?,
                    Backend::Smb(c) => c.preview(&path).await?,
                    Backend::Nfs(c) => c.lock().await.preview(&native_path).await?,
                };
                if bytes.len() > PREVIEW_BYTES || bytes.contains(&0) {
                    return Err(Error::Preview);
                }
                Ok(Value::String(
                    String::from_utf8(bytes).map_err(|_| Error::Preview)?,
                ))
            }
            Request::Mkdir { path } => {
                match &self.0 {
                    Backend::S3(c) => c.mkdir(&path).await?,
                    Backend::Smb(c) => c.mkdir(&path).await?,
                    Backend::Nfs(c) => c.lock().await.mkdir(&native_path).await?,
                }
                Ok(Value::Null)
            }
            Request::Delete { path, directory } => {
                match &self.0 {
                    Backend::S3(c) => c.delete(&path, directory).await?,
                    Backend::Smb(c) => c.delete(&path, directory).await?,
                    Backend::Nfs(c) => c.lock().await.delete(&native_path, directory).await?,
                }
                Ok(Value::Null)
            }
        }
    }
}
