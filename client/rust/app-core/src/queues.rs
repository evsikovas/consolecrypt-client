use crate::{AppCore, AppError, AppResult};
use cc_models::{
    credential::{Credential, CredentialKind},
    secret::{Secret, SecretKind, SecretValue},
    ObjectId, VaultObject,
};
use cc_queue_core::{Broker, Connection, Request};
use secrecy::{ExposeSecret, SecretString};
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
    broker: Connection,
    #[serde(default)]
    credential_id: Option<ObjectId>,
}

struct Live {
    broker: Broker,
    cancel: CancellationToken,
}
pub(crate) struct QueueSessions {
    sessions: Mutex<HashMap<String, Arc<Live>>>,
    cancel: CancellationToken,
    permits: Semaphore,
}
impl Default for QueueSessions {
    fn default() -> Self {
        Self {
            sessions: Default::default(),
            cancel: CancellationToken::new(),
            permits: Semaphore::new(8),
        }
    }
}
impl QueueSessions {
    pub fn close(&self) {
        let mut sessions = self.sessions.lock().unwrap_or_else(|p| p.into_inner());
        self.cancel.cancel();
        sessions.clear();
    }
}
fn invalid(reason: &str) -> AppError {
    AppError::invalid("queue", reason)
}
fn failure(e: cc_queue_core::Error) -> AppError {
    invalid(&e.to_string())
}
fn migrated_id(
    u: &crate::session::Unlocked,
    name: &str,
    endpoint: &Connection,
) -> AppResult<ObjectId> {
    let identity = serde_json::to_vec(&(name, endpoint)).map_err(|_| invalid("invalid"))?;
    let bytes = u.vault()?.keys().migrated_queue_id(&identity);
    Ok(ObjectId::from_uuid(Uuid::from_bytes(bytes)))
}

fn saved(u: &crate::session::Unlocked, id: ObjectId) -> AppResult<Credential> {
    u.working()
        .credential(id)
        .filter(|c| {
            c.kind == CredentialKind::Password
                && c.queue.is_some()
                && u.working().vault_of(id).is_none()
        })
        .ok_or_else(|| invalid("closed"))
}

impl AppCore {
    pub async fn save_queue_credential(
        &self,
        scope: &str,
        id: Option<&str>,
        name: String,
        config: &str,
        password: Option<SecretString>,
        migrate: bool,
    ) -> AppResult<()> {
        let (owner, u) = self.unlocked().await?;
        if scope != format!("{}/{}", owner.profile_id, u.vault_id) {
            return Err(invalid("closed"));
        }
        let name = name.trim();
        if name.is_empty() || name.len() > 1024 || name.chars().any(char::is_control) {
            return Err(invalid("invalid"));
        }
        let c: Connection = serde_json::from_str(config).map_err(|_| invalid("invalid"))?;
        cc_queue_core::validate_connection(&c).map_err(failure)?;
        let _edits = u.external_vault_edits.lock().await;
        if u.queues.cancel.is_cancelled() {
            return Err(AppError::VaultLocked);
        }
        let mut credential = match (id, migrate) {
            (Some(id), false) => saved(&u, crate::dto::parse_id("id", id)?)?,
            (None, false) => Credential::new(name, CredentialKind::Password),
            (None, true) if password.is_none() => {
                let id = migrated_id(&u, name, &c)?;
                if !matches!(
                    u.writer.readback(id).await?,
                    crate::working_set::Readback::Missing
                ) {
                    return Ok(());
                }
                let mut new = Credential::new(name, CredentialKind::Password);
                new.id = id;
                new
            }
            _ => return Err(invalid("invalid")),
        };
        let configs = u.working().credentials();
        if id.is_none() && !migrate && configs.iter().filter(|v| v.queue.is_some()).count() >= 64 {
            return Err(invalid("limit"));
        }
        if !migrate
            && configs
                .iter()
                .any(|v| v.queue.is_some() && v.id != credential.id && v.name == name)
        {
            return Err(invalid("duplicate"));
        }
        let keep_old_secret = crate::external_vault_sync::credential_in_use(&u, credential.id);
        let previous = credential.secret_id;
        if credential.queue.as_ref() != Some(&c) {
            credential.secret_id = None;
        }
        credential.username = (!c.username.is_empty()).then(|| c.username.clone());
        credential.queue = Some(c);
        credential.name = name.to_owned();
        credential.updated_at = cc_protocol::Timestamp::now();
        let mut batch = Vec::new();
        if let Some(password) = password {
            let secret = Secret::new(
                SecretKind::Password,
                SecretValue::new(password.expose_secret()),
            );
            credential.secret_id = Some(secret.id);
            batch.push(VaultObject::Secret(secret));
        }
        let retired = previous.filter(|id| !keep_old_secret && Some(*id) != credential.secret_id);
        batch.push(VaultObject::Credential(credential));
        u.writer.put_batch_in(None, batch).await?;
        if let Some(id) = retired {
            u.writer.delete(id).await?;
        }
        Ok(())
    }

    pub async fn queue_connect(&self, config: &str, password: SecretString) -> AppResult<String> {
        let (owner, u) = self.unlocked().await?;
        let rt = &u.queues;
        let _permit = rt.permits.try_acquire().map_err(|_| invalid("limit"))?;
        let request: Connect = serde_json::from_str(config).map_err(|_| invalid("invalid"))?;
        if request.scope != format!("{}/{}", owner.profile_id, owner.require_vault_id()?) {
            return Err(invalid("closed"));
        }
        let c = request.broker;
        let mut remember = None;
        let password = if let Some(id) = request.credential_id {
            let credential = saved(&u, id)?;
            if credential.queue.as_ref() != Some(&c) {
                return Err(invalid("closed"));
            }
            if let Some(id) = credential.secret_id {
                if u.working().vault_of(id).is_some() {
                    return Err(invalid("closed"));
                }
                let secret = u.writer.read_secret(id).await?;
                if secret.kind != SecretKind::Password {
                    return Err(invalid("invalid"));
                }
                SecretString::from(secret.value.expose_secret())
            } else {
                if !matches!(
                    c.kind,
                    cc_queue_core::Kind::Kafka | cc_queue_core::Kind::Redpanda
                ) || c.sasl != cc_queue_core::Sasl::None
                {
                    remember = Some((id, c.clone(), password.clone()));
                }
                password
            }
        } else {
            password
        };
        let broker = tokio::select! {biased;
            _=rt.cancel.cancelled()=>return Err(AppError::VaultLocked),
            value=Broker::connect(c,password)=>value.map_err(failure)?,
        };
        if let Some((id, endpoint, secret)) = remember {
            let _edits = u.external_vault_edits.lock().await;
            if rt.cancel.is_cancelled() {
                return Err(AppError::VaultLocked);
            }
            let mut credential = saved(&u, id)?;
            if credential.queue.as_ref() != Some(&endpoint) {
                return Err(invalid("closed"));
            }
            if credential.secret_id.is_none() {
                let secret = Secret::new(
                    SecretKind::Password,
                    SecretValue::new(secret.expose_secret()),
                );
                credential.secret_id = Some(secret.id);
                credential.updated_at = cc_protocol::Timestamp::now();
                u.writer
                    .put_batch_in(
                        None,
                        vec![
                            VaultObject::Secret(secret),
                            VaultObject::Credential(credential),
                        ],
                    )
                    .await?;
                owner.ctx.emit(crate::AppEvent::ObjectsChanged {
                    kind: cc_models::ObjectKind::Credential,
                    ids: vec![id.to_string()],
                    origin: crate::dto::ChangeOriginDto::Local,
                });
            }
        }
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
                broker,
                cancel: rt.cancel.child_token(),
            }),
        );
        Ok(id)
    }
    pub async fn queue_inspect(&self, id: &str, request: &str) -> AppResult<String> {
        self.run_queue_request(id, request, false, None).await
    }

    pub async fn queue_rabbit_admin(
        &self,
        id: &str,
        operation: &str,
        password: Option<SecretString>,
    ) -> AppResult<String> {
        self.run_queue_request(id, operation, true, password).await
    }

    async fn run_queue_request(
        &self,
        id: &str,
        request: &str,
        mutate: bool,
        password: Option<SecretString>,
    ) -> AppResult<String> {
        if request.len() > 1024 * 1024
            || password
                .as_ref()
                .is_some_and(|s| s.expose_secret().len() > 4096)
        {
            return Err(invalid("limit"));
        }
        let (_, u) = self.unlocked().await?;
        let rt = &u.queues;
        let _permit = rt.permits.try_acquire().map_err(|_| invalid("limit"))?;
        let live = rt
            .sessions
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .get(id)
            .cloned()
            .ok_or_else(|| invalid("closed"))?;
        let call = async {
            if mutate {
                let op = serde_json::from_str(request).map_err(|_| invalid("invalid"))?;
                live.broker
                    .rabbit_admin(op, password)
                    .await
                    .map_err(failure)
            } else {
                let req: Request = serde_json::from_str(request).map_err(|_| invalid("invalid"))?;
                live.broker.inspect(req).await.map_err(failure)
            }
        };
        tokio::select! {biased;
            _=live.cancel.cancelled()=>Err(invalid(if mutate { "unknown_outcome" } else { "closed" })),
            result=call=>{
                let data=result?;
                if live.cancel.is_cancelled(){return Err(invalid(if mutate { "unknown_outcome" } else { "closed" }));}
                Ok(data.to_string())
            }
        }
    }
    pub async fn queue_disconnect(&self, id: &str) -> AppResult<()> {
        let (_, u) = self.unlocked().await?;
        if let Some(live) = u
            .queues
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
