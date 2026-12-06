//! Local discovery for the short-lived desktop profile. Only the public ID is returned to callers.
use crate::{secrets::blocking, AppError, AppResult};
use cc_platform_core::AppDirs;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::path::Path;
use zeroize::Zeroizing;

fn error() -> AppError {
    AppError::invalid("session_agent", "profile_unavailable")
}

fn locator(root: &Path) -> String {
    let root = root.canonicalize().unwrap_or_else(|_| root.to_path_buf());
    format!(
        "ai-profile.{}",
        hex::encode(Sha256::digest(root.as_os_str().as_encoded_bytes()))
    )
}

#[cfg(feature = "os-keychain")]
fn store() -> AppResult<cc_platform_core::OsSecureStore> {
    cc_platform_core::OsSecureStore::with_service("io.consolecrypt.task-profiles")
        .map_err(|_| error())
}

#[cfg(feature = "os-keychain")]
pub(crate) fn publish(root: &Path, id: &str, ticket: &str) -> AppResult<()> {
    use cc_platform_core::SecureStore;
    let store = store()?;
    store.set(id, ticket.as_bytes()).map_err(|_| error())?;
    if store.set(&locator(root), id.as_bytes()).is_err() {
        let _ = store.delete(id);
        return Err(error());
    }
    Ok(())
}
#[cfg(not(feature = "os-keychain"))]
pub(crate) fn publish(_: &Path, _: &str, _: &str) -> AppResult<()> {
    Err(error())
}

pub(crate) fn forget(id: &str) {
    #[cfg(feature = "os-keychain")]
    {
        use cc_platform_core::SecureStore;
        if let Ok(store) = store() {
            let _ = store.delete(id);
        }
    }
    #[cfg(not(feature = "os-keychain"))]
    let _ = id;
}

#[cfg(feature = "os-keychain")]
fn load(root: &Path, expected: Option<&str>) -> AppResult<(String, Zeroizing<String>)> {
    use cc_platform_core::{ExposeSecret, SecureStore};
    let store = store()?;
    let item = store
        .get(&locator(root))
        .map_err(|_| error())?
        .ok_or_else(error)?;
    let id = std::str::from_utf8(item.expose_secret()).map_err(|_| error())?;
    if !cc_task_access::valid_id(id) || expected.is_some_and(|x| x != id) {
        return Err(error());
    }
    let item = store.get(id).map_err(|_| error())?.ok_or_else(error)?;
    let ticket = std::str::from_utf8(item.expose_secret()).map_err(|_| error())?;
    Ok((id.into(), Zeroizing::new(ticket.into())))
}
#[cfg(not(feature = "os-keychain"))]
fn load(_: &Path, _: Option<&str>) -> AppResult<(String, Zeroizing<String>)> {
    Err(error())
}

/// A short-lived client for one profile. Its token never enters CLI output.
pub struct Client {
    id: String,
    ticket: Zeroizing<String>,
}
impl std::fmt::Debug for Client {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ProfileClient")
            .field("id", &self.id)
            .finish_non_exhaustive()
    }
}
impl Client {
    pub async fn open(dir: Option<&str>, expected: Option<String>) -> AppResult<Self> {
        let dirs = match dir {
            Some(d) => AppDirs::with_root(d),
            None => AppDirs::from_env_or_system()?,
        };
        let (id, ticket) = blocking(move || load(dirs.root(), expected.as_deref())).await?;
        Ok(Self { id, ticket })
    }
    pub async fn request(&self, request: Value) -> AppResult<Value> {
        cc_task_access::profile_request(&self.ticket, &self.id, &request)
            .await
            .map_err(|_| error())
    }
}

pub fn new_run_id() -> String {
    uuid::Uuid::new_v4().simple().to_string()
}
