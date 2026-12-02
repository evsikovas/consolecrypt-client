use crate::{AppCore, AppError, AppResult};
use cc_models::ObjectId;
use cc_remote_files::{Connection, Request, Storage};
use cc_vault_core::LocalSealed;
use secrecy::{ExposeSecret, SecretString};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Connect {
    scope: String,
    connection: Connection,
    #[serde(default)]
    sealed_access_key: Option<String>,
    #[serde(default)]
    credential_id: Option<ObjectId>,
}

impl Connect {
    fn parse(config: &str, scope: &str) -> AppResult<Self> {
        if config.len() > 32 * 1024 {
            return Err(invalid("invalid"));
        }
        let request: Self = serde_json::from_str(config).map_err(|_| invalid("invalid"))?;
        if request.scope != scope {
            return Err(invalid("closed"));
        }
        Ok(request)
    }
}

fn key_context(scope: &str, connection: &Connection) -> AppResult<Vec<u8>> {
    cc_remote_files::validate_connection(connection).map_err(failure)?;
    let target = connection.s3_target().ok_or_else(|| invalid("invalid"))?;
    let encoded = serde_json::to_vec(&("consolecrypt/s3-access-key/v1", scope, target))
        .map_err(|_| invalid("invalid"))?;
    Ok(Sha256::digest(encoded).to_vec())
}

pub(crate) fn unseal_storage_key(
    u: &crate::session::Unlocked,
    scope: &str,
    connection: &Connection,
    raw: &str,
) -> AppResult<SecretString> {
    if raw.len() > 8192 {
        return Err(invalid("invalid"));
    }
    let sealed: LocalSealed = serde_json::from_str(raw).map_err(|_| invalid("denied"))?;
    let plain = u
        .vault()?
        .open_local_secret(&key_context(scope, connection)?, &sealed)
        .map_err(|_| invalid("denied"))?;
    Ok(SecretString::from(
        std::str::from_utf8(&plain).map_err(|_| invalid("invalid"))?,
    ))
}

struct Live {
    storage: Storage,
    cancel: CancellationToken,
}
pub(crate) struct FileSessions {
    sessions: Mutex<HashMap<String, Arc<Live>>>,
    cancel: CancellationToken,
    permits: Semaphore,
}
impl Default for FileSessions {
    fn default() -> Self {
        Self {
            sessions: Default::default(),
            cancel: CancellationToken::new(),
            permits: Semaphore::new(8),
        }
    }
}
impl FileSessions {
    pub fn close(&self) {
        let mut sessions = self.sessions.lock().unwrap_or_else(|p| p.into_inner());
        self.cancel.cancel();
        sessions.clear();
    }
}
fn invalid(reason: &str) -> AppError {
    AppError::invalid("remote_files", reason)
}
fn failure(e: cc_remote_files::Error) -> AppError {
    invalid(&e.to_string())
}
impl AppCore {
    pub async fn remote_files_seal_access_key(
        &self,
        config: &str,
        password: SecretString,
    ) -> AppResult<String> {
        let (owner, u) = self.unlocked().await?;
        let _profile = self.hold_session(&owner).await?;
        let _unlock = owner.hold_unlocked(&u).await?;
        let request = Connect::parse(config, &format!("{}/{}", owner.profile_id, u.vault_id))?;
        let secret = password.expose_secret().as_bytes();
        if request.sealed_access_key.is_some()
            || request.credential_id.is_some()
            || secret.is_empty()
            || secret.len() > cc_crypto_core::MAX_LOCAL_SECRET_LEN
        {
            return Err(invalid("invalid"));
        }
        let sealed = u
            .vault()?
            .seal_local_secret(&key_context(&request.scope, &request.connection)?, secret)?;
        serde_json::to_string(&sealed).map_err(|_| invalid("invalid"))
    }

    pub async fn remote_files_connect(
        &self,
        config: &str,
        password: SecretString,
    ) -> AppResult<String> {
        let (owner, u) = self.unlocked().await?;
        let rt = &u.remote_files;
        let _permit = rt.permits.try_acquire().map_err(|_| invalid("limit"))?;
        let request = Connect::parse(config, &format!("{}/{}", owner.profile_id, u.vault_id))?;
        let password = if let Some(id) = request.credential_id {
            if request.sealed_access_key.is_some() {
                return Err(invalid("invalid"));
            }
            crate::storage_credentials::connection_secret(&u, id, &request.connection, password)
                .await?
        } else if let Some(raw) = &request.sealed_access_key {
            if !password.expose_secret().is_empty() {
                return Err(invalid("invalid"));
            }
            unseal_storage_key(&u, &request.scope, &request.connection, raw)?
        } else {
            password
        };
        let connect = tokio::time::timeout(
            std::time::Duration::from_secs(30),
            Storage::connect(request.connection, password),
        );
        let storage = tokio::select! {
            biased;
            _ = rt.cancel.cancelled() => return Err(AppError::VaultLocked),
            result = connect => result.map_err(|_| invalid("timeout"))?.map_err(failure)?,
        };
        let mut sessions = rt.sessions.lock().unwrap_or_else(|p| p.into_inner());
        if rt.cancel.is_cancelled() {
            return Err(AppError::VaultLocked);
        }
        if sessions.len() >= 8 {
            return Err(invalid("limit"));
        }
        let id = Uuid::new_v4().to_string();
        sessions.insert(
            id.clone(),
            Arc::new(Live {
                storage,
                cancel: rt.cancel.child_token(),
            }),
        );
        Ok(id)
    }
    pub async fn remote_files_execute(&self, id: &str, request: &str) -> AppResult<String> {
        let (_, u) = self.unlocked().await?;
        let rt = &u.remote_files;
        let _permit = rt.permits.try_acquire().map_err(|_| invalid("limit"))?;
        let live = rt
            .sessions
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .get(id)
            .cloned()
            .ok_or_else(|| invalid("closed"))?;
        let req: Request = serde_json::from_str(request).map_err(|_| invalid("invalid"))?;
        tokio::select! {
            biased;
            _ = live.cancel.cancelled() => Err(invalid("closed")),
            result = live.storage.execute(req) => {
                let data = result.map_err(failure)?;
                if live.cancel.is_cancelled() {
                    return Err(invalid("closed"));
                }
                Ok(data.to_string())
            }
        }
    }
    pub async fn remote_files_disconnect(&self, id: &str) -> AppResult<()> {
        let (_, u) = self.unlocked().await?;
        if let Some(live) = u
            .remote_files
            .sessions
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(id)
        {
            live.cancel.cancel();
        }
        Ok(())
    }
}
