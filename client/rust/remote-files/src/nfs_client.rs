use crate::{valid_name, Entry, Error, Page, Result, PREVIEW_BYTES};
use nfs::v3::{tokio::Client as Nfs, DirPageCursor};
use serde::Deserialize;
use std::time::Duration;
use tokio::fs::File;

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    host: String,
    export: String,
    uid: u32,
    gid: u32,
    port: Option<u16>,
    mount_port: Option<u16>,
}

impl From<nfs::Error> for Error {
    fn from(e: nfs::Error) -> Self {
        if matches!(
            e,
            nfs::Error::Nfs {
                status: nfs::v3::NfsStatus::NotEmpty,
                ..
            }
        ) {
            return Self::NotEmpty;
        }
        if e.is_permission_denied() || e.is_read_only() {
            Self::Denied
        } else if e.is_not_found() {
            Self::Missing
        } else if e.is_already_exists() {
            Self::Exists
        } else if matches!(&e,nfs::Error::Io(e) if e.kind()==std::io::ErrorKind::TimedOut) {
            Self::Timeout
        } else if matches!(e, nfs::Error::Io(_)) {
            Self::Network
        } else {
            Self::Protocol
        }
    }
}

pub struct Client {
    wire: Nfs,
    config: Config,
}

// A vault lock or disconnect drops an in-flight transfer future. Use a fresh
// RPC channel to remove only our own incomplete file after such a cancellation.
struct StagingFile {
    config: Config,
    path: Option<String>,
}
impl Drop for StagingFile {
    fn drop(&mut self) {
        let Some(path) = self.path.take() else {
            return;
        };
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let config = self.config.clone();
        runtime.spawn(async move {
            let _ = tokio::time::timeout(Duration::from_secs(30), async {
                let mut client = Client::connect(config).await?;
                client
                    .wire
                    .remove_if_exists(&path)
                    .await
                    .map_err(Error::from)
            })
            .await;
        });
    }
}
impl Client {
    pub async fn connect(c: Config) -> Result<Self> {
        if c.host.is_empty()
            || c.host.len() > 255
            || !c.export.starts_with('/')
            || c.export.len() > 1024
            || c.port == Some(0)
            || c.mount_port == Some(0)
        {
            return Err(Error::Invalid);
        }
        let mut builder = Nfs::builder(c.host.clone(), c.export.clone())
            .timeout(Some(Duration::from_secs(30)))
            .auth_sys(nfs::AuthSys::new("consolecrypt", c.uid, c.gid, vec![]));
        if let Some(port) = c.port {
            builder = builder.nfs_port(port);
        }
        if let Some(port) = c.mount_port {
            builder = builder.mount_port(port);
        }
        Ok(Self {
            wire: builder.connect().await?,
            config: c,
        })
    }
    pub async fn list(&mut self, path: &str, token: Option<String>) -> Result<Page> {
        let cursor = token
            .map(|s| {
                let (cookie, verifier) = s.split_once(':').ok_or(Error::Invalid)?;
                Ok::<_, Error>(DirPageCursor {
                    cookie: cookie.parse().map_err(|_| Error::Invalid)?,
                    cookieverf: hex::decode(verifier)
                        .ok()
                        .and_then(|v| v.try_into().ok())
                        .ok_or(Error::Invalid)?,
                })
            })
            .transpose()?;
        let page = self.wire.read_dir_page(path, cursor).await?;
        let mut entries = Vec::new();
        for entry in page.entries {
            if !valid_name(&entry.name) {
                continue;
            }
            let attr = match entry.attributes {
                Some(a) => a,
                None => match self
                    .wire
                    .metadata(&format!("{}/{}", path.trim_end_matches('/'), entry.name))
                    .await
                {
                    Ok(a) => a,
                    Err(e) if e.is_not_found() => continue,
                    Err(e) => return Err(e.into()),
                },
            };
            let kind = if attr.file_type.is_dir() {
                "folder"
            } else if attr.file_type.is_file() {
                "file"
            } else {
                "other"
            };
            entries.push(Entry {
                name: entry.name,
                kind,
                size: attr.file_type.is_file().then_some(attr.size),
            });
        }
        Ok(Page {
            entries,
            next: page
                .next_cursor
                .map(|c| format!("{}:{}", c.cookie, hex::encode(c.cookieverf))),
        })
    }
    pub async fn upload(&mut self, path: &str, mut input: File, replace: bool) -> Result<()> {
        let parent = path.rsplit_once('/').ok_or(Error::Invalid)?.0;
        let temp = format!("{parent}/.consolecrypt-{}", uuid::Uuid::new_v4());
        self.wire.create_new(&temp, 0o600).await?;
        let mut staging = StagingFile {
            config: self.config.clone(),
            path: Some(temp.clone()),
        };
        let result = async {
            self.wire.write_from_reader(&temp, &mut input).await?;
            if replace {
                self.wire.rename(&temp, path).await
            } else {
                self.wire.hard_link(&temp, path).await
            }
        }
        .await;
        if !replace || result.is_err() {
            self.wire.remove_if_exists(&temp).await?;
        }
        staging.path = None;
        Ok(result?)
    }
    pub async fn download(&mut self, path: &str, out: &mut File) -> Result<()> {
        if !self.wire.is_file(path).await? {
            return Err(Error::Invalid);
        }
        self.wire.read_to_writer(path, out).await?;
        Ok(())
    }
    pub async fn preview(&mut self, path: &str) -> Result<Vec<u8>> {
        let attr = self.wire.metadata(path).await?;
        if !attr.file_type.is_file() || attr.size > PREVIEW_BYTES as u64 {
            return Err(Error::Preview);
        }
        Ok(self
            .wire
            .read_range(path, 0, (PREVIEW_BYTES + 1) as u64)
            .await?)
    }
    pub async fn mkdir(&mut self, path: &str) -> Result<()> {
        Ok(self.wire.mkdir(path, 0o755).await?)
    }
    pub async fn delete(&mut self, path: &str, directory: bool) -> Result<()> {
        if directory {
            self.wire.rmdir(path).await?;
        } else {
            self.wire.remove(path).await?;
        }
        Ok(())
    }
}
