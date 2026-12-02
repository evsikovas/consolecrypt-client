use crate::{valid_name, Entry, Error, Page, Result, PREVIEW_BYTES};
use secrecy::{ExposeSecret, SecretString};
use serde::Deserialize;
use smolder_core::{
    auth::NtlmCredentials,
    error::CoreError,
    facade::{Client as Smb, Share},
    policy::ResourceLimits,
};
use smolder_proto::smb::smb2::{
    CloseRequest, CreateDisposition, CreateOptions, CreateRequest, Dialect, DispositionInformation,
    FileAttributes, FileInfoClass, FlushRequest, QueryDirectoryFlags, QueryDirectoryRequest,
    ReadRequest, RenameInformation, SetInfoRequest, ShareAccess, WriteRequest,
};
use tokio::{
    fs::File,
    io::{AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::Mutex,
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    host: String,
    share: String,
    username: String,
    #[serde(default)]
    domain: String,
    port: Option<u16>,
}

impl From<CoreError> for Error {
    fn from(error: CoreError) -> Self {
        match error {
            CoreError::Timeout(_) => Self::Timeout,
            CoreError::Io(_) | CoreError::ConnectionPoisoned => Self::Network,
            CoreError::Auth(_) => Self::Denied,
            CoreError::InvalidInput(_) | CoreError::PathInvalid(_) => Self::Invalid,
            CoreError::UnexpectedStatus { status, .. } => match status {
                0xc0000022 | 0xc000006d | 0xc000006a | 0xc0000072 | 0xc0000234 => Self::Denied,
                0xc0000035 => Self::Exists,
                0xc0000034 | 0xc000003a | 0xc00000cc | 0xc000000f => Self::Missing,
                0xc0000101 => Self::NotEmpty,
                _ => Self::Protocol,
            },
            _ => Self::Protocol,
        }
    }
}

pub struct Client {
    client: Smb,
    name: String,
    session: Mutex<Option<Share>>,
}
const CHUNK: usize = 60 * 1024;
const DELETE: u32 = 0x10000;
const GENERIC_READ: u32 = 0x80000000;
const GENERIC_WRITE: u32 = 0x40000000;
fn smb_path(path: &str) -> Result<String> {
    // Windows strips trailing dots/spaces in some names and reserves ':' for streams.
    if path.split('/').any(|s| {
        !s.is_empty()
            && (!valid_name(s)
                || s.ends_with(['.', ' '])
                || s.contains([':', '*', '?', '"', '<', '>', '|']))
    }) {
        return Err(Error::Invalid);
    }
    Ok(path.replace('/', "\\"))
}
fn request(
    path: &str,
    access: u32,
    disposition: CreateDisposition,
    directory: bool,
) -> CreateRequest {
    let mut r = CreateRequest::from_path(path);
    r.desired_access = access;
    r.create_disposition = disposition;
    r.create_options = if directory {
        CreateOptions::DIRECTORY_FILE
    } else {
        CreateOptions::NON_DIRECTORY_FILE
    };
    r.share_access = ShareAccess::READ | ShareAccess::WRITE | ShareAccess::DELETE;
    r
}
impl Client {
    pub async fn connect(c: Config, secret: SecretString) -> Result<Self> {
        if c.host.is_empty()
            || c.host.len() > 255
            || c.host.contains(['/', '\\', '@'])
            || c.host.chars().any(|c| c.is_control() || c.is_whitespace())
            || !valid_name(&c.share)
            || c.share.len() > 255
            || c.share.eq_ignore_ascii_case("IPC$")
            || smb_path(&c.share).is_err()
            || c.username.trim().is_empty()
            || c.port == Some(0)
            || secret.expose_secret().is_empty()
        {
            return Err(Error::Invalid);
        }
        let credentials =
            NtlmCredentials::new(c.username, secret.expose_secret()).with_domain(c.domain);
        let client = Smb::builder(c.host)
            .with_port(c.port.unwrap_or(445))
            // smolder 0.4 advertises SMB 3.1.1 contexts that Samba rejects.
            // Negotiate a signed SMB 2.1–3.0.2 session with the tested dialects.
            .with_dialects(vec![Dialect::Smb210, Dialect::Smb300, Dialect::Smb302])
            .with_ntlm_credentials(credentials)
            .with_resource_limits(ResourceLimits {
                max_directory_entries: 32768,
                ..ResourceLimits::default()
            })
            .build()?;
        let share = client.connect_share(&c.share).await?;
        Ok(Self {
            client,
            name: c.share,
            session: Mutex::new(Some(share)),
        })
    }
    // A dropped request may have an unread response or an open handle. Only reuse
    // sessions that finished cleanly. A later operation can connect again.
    async fn run<T>(&self, op: impl AsyncFnOnce(&mut Share) -> Result<T>) -> Result<T> {
        let mut slot = self.session.lock().await;
        let mut share = match slot.take() {
            Some(share) => share,
            None => self.client.connect_share(&self.name).await?,
        };
        let result = op(&mut share).await;
        if result.is_ok() {
            *slot = Some(share);
        }
        result
    }
    pub async fn list(&self, path: &str, cursor: Option<String>) -> Result<Page> {
        let path = smb_path(path)?;
        self.run(async |s| {
            // The root directory is the empty CREATE name, per MS-SMB2.
            let c = s.connection_mut();
            let id = c
                .create(&request(&path, GENERIC_READ, CreateDisposition::Open, true))
                .await?
                .file_id;
            let mut query = QueryDirectoryRequest::for_pattern(id, "*", CHUNK as u32);
            let mut entries = Vec::new();
            let limits = c.resource_limits();
            let mut seen = 0usize;
            let mut pages = 0usize;
            loop {
                pages += 1;
                if pages > limits.max_directory_pages {
                    return Err(Error::Protocol);
                }
                let response = c.query_directory(&query).await?;
                let batch = response.directory_entries().map_err(CoreError::from)?;
                if batch.is_empty() {
                    break;
                }
                seen += batch.len();
                if seen > limits.max_directory_entries {
                    return Err(Error::Protocol);
                }
                for e in batch {
                    if !valid_name(&e.file_name)
                        || cursor.as_ref().is_some_and(|last| e.file_name <= *last)
                    {
                        continue;
                    }
                    let directory = e.file_attributes.contains(FileAttributes::DIRECTORY);
                    entries.push(Entry {
                        name: e.file_name,
                        kind: if directory { "folder" } else { "file" },
                        size: (!directory).then_some(e.end_of_file),
                    });
                }
                query.flags = QueryDirectoryFlags::empty();
            }
            c.close(&CloseRequest {
                flags: 0,
                file_id: id,
            })
            .await?;
            entries.sort_unstable_by(|a, b| a.name.cmp(&b.name));
            let more = entries.len() > 512;
            entries.truncate(512);
            let next = if more {
                entries.last().map(|e| e.name.clone())
            } else {
                None
            };
            Ok(Page { entries, next })
        })
        .await
    }
    pub async fn mkdir(&self, path: &str) -> Result<()> {
        let path = smb_path(path)?;
        self.run(async |s| Ok(s.mkdir(&path).await?)).await
    }
    pub async fn delete(&self, path: &str, directory: bool) -> Result<()> {
        let path = smb_path(path)?;
        self.run(async |s| {
            let c = s.connection_mut();
            let id = c
                .create(&request(&path, DELETE, CreateDisposition::Open, directory))
                .await?
                .file_id;
            c.set_info(&SetInfoRequest::for_file_info(
                id,
                FileInfoClass::DispositionInformation,
                DispositionInformation {
                    delete_pending: true,
                }
                .encode(),
            ))
            .await?;
            c.close(&CloseRequest {
                flags: 0,
                file_id: id,
            })
            .await?;
            Ok(())
        })
        .await
    }
    async fn read(
        &self,
        path: &str,
        out: &mut (impl AsyncWrite + Unpin + Send),
        limit: u64,
    ) -> Result<()> {
        let path = smb_path(path)?;
        self.run(async |s| {
            let c = s.connection_mut();
            let opened = c
                .create(&request(
                    &path,
                    GENERIC_READ,
                    CreateDisposition::Open,
                    false,
                ))
                .await?;
            let id = opened.file_id;
            let size = opened.end_of_file;
            if size > limit {
                return Err(Error::Preview);
            }
            let mut offset = 0;
            while offset < size {
                let count = (size - offset).min(CHUNK as u64) as u32;
                let data = c
                    .read(&ReadRequest::for_file(id, offset, count))
                    .await?
                    .data;
                if data.is_empty() || data.len() > count as usize {
                    return Err(Error::Protocol);
                }
                out.write_all(&data).await.map_err(|_| Error::Local)?;
                offset += data.len() as u64;
            }
            c.close(&CloseRequest {
                flags: 0,
                file_id: id,
            })
            .await?;
            Ok(())
        })
        .await
    }
    pub async fn preview(&self, path: &str) -> Result<Vec<u8>> {
        let mut out = Vec::new();
        self.read(path, &mut out, PREVIEW_BYTES as u64).await?;
        Ok(out)
    }
    pub async fn download(&self, path: &str, out: &mut File) -> Result<()> {
        self.read(path, out, u64::MAX).await
    }
    pub async fn upload(&self, path: &str, mut input: File, replace: bool) -> Result<()> {
        let target = smb_path(path)?;
        let base = format!(".consolecrypt-{}", uuid::Uuid::new_v4());
        let temp = target
            .rsplit_once('\\')
            .map_or(base.clone(), |(dir, _)| format!("{dir}\\{base}"));
        self.run(async |s| {
            let c = s.connection_mut();
            let id = c
                .create(&request(
                    &temp,
                    GENERIC_WRITE | DELETE,
                    CreateDisposition::Create,
                    false,
                ))
                .await?
                .file_id;
            let mut cleanup = Staging {
                client: self.client.clone(),
                share: self.name.clone(),
                path: Some(temp.clone()),
            };
            let mut offset = 0u64;
            let mut buf = vec![0; CHUNK];
            loop {
                let n = input.read(&mut buf).await.map_err(|_| Error::Local)?;
                if n == 0 {
                    break;
                }
                let mut start = 0;
                while start < n {
                    let written = c
                        .write(&WriteRequest::for_file(id, offset, buf[start..n].to_vec()))
                        .await?
                        .count as usize;
                    if written == 0 || written > n - start {
                        return Err(Error::Protocol);
                    }
                    offset += written as u64;
                    start += written;
                }
            }
            c.flush(&FlushRequest::for_file(id)).await?;
            if let Err(rename_error) = c
                .set_info(&SetInfoRequest::for_file_info(
                    id,
                    FileInfoClass::RenameInformation,
                    RenameInformation::from_path(&target, replace).encode(),
                ))
                .await
            {
                let disposition = SetInfoRequest::for_file_info(
                    id,
                    FileInfoClass::DispositionInformation,
                    DispositionInformation {
                        delete_pending: true,
                    }
                    .encode(),
                );
                if c.set_info(&disposition).await.is_ok()
                    && c.close(&CloseRequest {
                        flags: 0,
                        file_id: id,
                    })
                    .await
                    .is_ok()
                {
                    cleanup.path = None;
                }
                return Err(rename_error.into());
            }
            cleanup.path = None;
            c.close(&CloseRequest {
                file_id: id,
                flags: 0,
            })
            .await?;
            Ok(())
        })
        .await
    }
}
struct Staging {
    client: Smb,
    share: String,
    path: Option<String>,
}
impl Drop for Staging {
    fn drop(&mut self) {
        if let Some(path) = self.path.take() {
            let client = self.client.clone();
            let share = self.share.clone();
            if let Ok(rt) = tokio::runtime::Handle::try_current() {
                rt.spawn(async move {
                    if let Ok(mut conn) = client.connect_share(&share).await {
                        let _ = conn.remove(&path).await;
                    }
                });
            }
        }
    }
}
