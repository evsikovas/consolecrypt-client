use crate::{AppCore, AppError, AppResult};
use cc_queue_core::{Broker, Connection, Request};
use secrecy::SecretString;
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
impl AppCore {
    pub async fn queue_connect(&self, config: &str, password: SecretString) -> AppResult<String> {
        let (owner, u) = self.unlocked().await?;
        let rt = &u.queues;
        let _permit = rt.permits.try_acquire().map_err(|_| invalid("limit"))?;
        let request: Connect = serde_json::from_str(config).map_err(|_| invalid("invalid"))?;
        if request.scope != format!("{}/{}", owner.profile_id, owner.require_vault_id()?) {
            return Err(invalid("closed"));
        }
        let c = request.broker;
        let broker = tokio::select! {biased;
            _=rt.cancel.cancelled()=>return Err(AppError::VaultLocked),
            value=Broker::connect(c,password)=>value.map_err(failure)?,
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
                broker,
                cancel: rt.cancel.child_token(),
            }),
        );
        Ok(id)
    }
    pub async fn queue_inspect(&self, id: &str, request: &str) -> AppResult<String> {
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
        let req: Request = serde_json::from_str(request).map_err(|_| invalid("invalid"))?;
        tokio::select! {biased;
            _=live.cancel.cancelled()=>Err(invalid("closed")),
            result=live.broker.inspect(req)=>{
                let data=result.map_err(failure)?;
                if live.cancel.is_cancelled(){return Err(invalid("closed"));}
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
