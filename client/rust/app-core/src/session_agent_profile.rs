use super::agent::{helper, task_reply};
use crate::{
    dto::parse_id, inventory::host_of, session::Unlocked, task_profiles, AppError, AppResult,
};
use cc_models::host::{HostKeyPolicy, SshBackend};
use cc_ssh_core::ConnectionPlan;
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::sync::oneshot;
use zeroize::Zeroizing;

fn invalid(rule: &str) -> AppError {
    AppError::invalid("session_agent", rule)
}

pub(crate) struct Active {
    id: String,
    expires_at: i64,
    metadata: Value,
    stop: oneshot::Sender<()>,
    worker: tokio::task::JoinHandle<()>,
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    Info,
    Run {
        host: String,
        run: String,
        operation: String,
        #[serde(default)]
        note: String,
    },
    Result {
        host: String,
        run: String,
    },
}

fn level_of(op: &str) -> Option<u8> {
    match op {
        "host_info" | "uptime" | "disk_usage" | "nginx_status" | "chrony_status" => Some(1),
        "save_note" => Some(2),
        "install_nginx" | "start_nginx" | "install_chrony" | "start_chrony" => Some(3),
        _ => None,
    }
}

fn approved(level: &str, ops: Vec<String>) -> AppResult<BTreeSet<String>> {
    let ceiling = match level {
        "read" => 1,
        "write" => 2,
        "execute" => 3,
        _ => 0,
    };
    if ops.is_empty()
        || ops.len() > 10
        || ops
            .iter()
            .any(|op| !level_of(op).is_some_and(|minimum| minimum <= ceiling))
    {
        return Err(invalid("invalid_profile_scope"));
    }
    Ok(ops.into_iter().collect())
}

async fn private_plan(u: &Unlocked, id: &str) -> AppResult<ConnectionPlan> {
    let mut plan = u.ssh.plan(parse_id("host_id", id)?).await?;
    if plan.backend != SshBackend::Native {
        return Err(invalid("profile_private_ssh"));
    }
    for hop in plan.all_hops() {
        if crate::sharing_bindings::host_sharing_binding(&host_of(u, hop.host_id)?)?.is_some() {
            return Err(invalid("profile_private_ssh"));
        }
    }
    plan.host_key_policy = HostKeyPolicy::Strict;
    for hop in &mut plan.route {
        hop.host_key_policy = HostKeyPolicy::Strict;
    }
    plan.agent_forwarding = false;
    plan.forwards.clear();
    Ok(plan)
}

struct Scope {
    id: String,
    expires_at: i64,
    metadata: Value,
    hosts: BTreeMap<String, ConnectionPlan>,
    operations: BTreeSet<String>,
    // Bind retries to the original operation and arguments. Only the digest is retained.
    jobs: Mutex<BTreeMap<(String, String), Vec<u8>>>,
}

fn check_expiry(expires_at: i64) -> AppResult<()> {
    // The monotonic listener deadline may pause during system sleep on macOS.
    if chrono::Utc::now().timestamp() >= expires_at {
        return Err(invalid("profile_expired"));
    }
    Ok(())
}

impl Active {
    fn available(&self) -> bool {
        check_expiry(self.expires_at).is_ok()
            && !self.worker.is_finished()
            && !self.stop.is_closed()
    }
}

impl Scope {
    fn authorize(
        &self,
        host: &str,
        run: &str,
        start: Option<&(String, String)>,
    ) -> AppResult<&ConnectionPlan> {
        if let Some((operation, note)) = start {
            if !self.operations.contains(operation)
                || (operation == "save_note" && note.is_empty())
                || (operation != "save_note" && !note.is_empty())
                || note.len() > 1024
                || note.contains('\0')
            {
                return Err(invalid("not_permitted"));
            }
        }
        let plan = self
            .hosts
            .get(host)
            .ok_or_else(|| invalid("not_permitted"))?;
        if !cc_task_access::valid_id(run) {
            return Err(invalid("invalid_task_id"));
        }
        {
            let mut jobs = self
                .jobs
                .lock()
                .map_err(|_| invalid("profile_unavailable"))?;
            let key = (host.to_owned(), run.to_owned());
            if let Some((op, note)) = start {
                let digest = Sha256::digest(format!("{op}\0{note}").as_bytes()).to_vec();
                if let Some(old) = jobs.get(&key) {
                    if *old != digest {
                        return Err(invalid("task_conflict"));
                    }
                } else {
                    if jobs.len() >= 256 {
                        return Err(invalid("profile_task_limit"));
                    }
                    jobs.insert(key, digest);
                }
            } else if !jobs.contains_key(&key) {
                return Err(invalid("not_permitted"));
            }
        }
        Ok(plan)
    }

    async fn dispatch(&self, u: &Unlocked, payload: Value) -> AppResult<Value> {
        check_expiry(self.expires_at)?;
        let request: Request =
            serde_json::from_value(payload).map_err(|_| invalid("invalid_request"))?;
        let (host, run, start) = match request {
            Request::Info => return Ok(self.metadata.clone()),
            Request::Result { host, run } => (host, run, None),
            Request::Run {
                host,
                run,
                operation,
                note,
            } => (host, run, Some((operation, note))),
        };
        let plan = self.authorize(&host, &run, start.as_ref())?;
        // Re-evaluate the host and every jump before each use. Never follow an edited route.
        if private_plan(u, &host).await? != *plan {
            return Err(invalid("profile_host_changed"));
        }
        let ssh = u
            .ssh
            .shared_session_plan(plan)
            .await
            .map_err(|_| invalid("profile_host_unavailable"))?;
        let digest = Sha256::digest(format!("{}:{host}:{run}", self.id).as_bytes());
        let remote_id = hex::encode(&digest[..16]);
        check_expiry(self.expires_at)?;
        let remote = if let Some((op, note)) = &start {
            let encoded = if note.is_empty() {
                "-".into()
            } else {
                hex::encode(note)
            };
            helper(&ssh, &["profile_submit", &remote_id, op, &encoded]).await
        } else {
            helper(&ssh, &["profile_result", &remote_id]).await
        };
        let remote = match remote {
            Ok(value) => value,
            Err(AppError::InvalidInput { reason, .. }) if reason == "task_access_revoked" => {
                return Ok(json!({"error":"task_access_revoked","id":remote_id,"run":run}))
            }
            Err(_) => {
                return Ok(json!({"error":"profile_agent_unavailable","id":remote_id,"run":run}))
            }
        };
        check_expiry(self.expires_at)?;
        let mut reply = task_reply(&remote_id, &remote, true);
        reply["run"] = run.into();
        Ok(reply)
    }
}

pub(super) async fn info(u: &Unlocked) -> Value {
    match u.task_profile.lock().await.as_ref() {
        Some(active) if active.available() => active.metadata.clone(),
        _ => json!({}),
    }
}

pub(super) async fn revoke(u: &Unlocked, id: &str) -> AppResult<Value> {
    let mut guard = u.task_profile.lock().await;
    if guard.as_ref().is_some_and(|a| a.id == id) {
        let active = guard.take().unwrap();
        let _ = active.stop.send(());
        let _ = active.worker.await;
    } else {
        return Err(invalid("profile_unavailable"));
    }
    Ok(json!({}))
}

pub(super) async fn create(
    u: &Arc<Unlocked>,
    root: PathBuf,
    hosts: Vec<String>,
    operations: Vec<String>,
    level: String,
    minutes: u32,
) -> AppResult<Value> {
    if !matches!(minutes, 15 | 30 | 60) || hosts.is_empty() || hosts.len() > 32 {
        return Err(invalid("invalid_profile_scope"));
    }
    let operations = approved(&level, operations)?;
    let mut plans = BTreeMap::new();
    for host in hosts {
        let plan = private_plan(u, &host).await?;
        plans.insert(plan.host_id.to_string(), plan);
    }
    let mut guard = u.task_profile.lock().await;
    if guard.as_ref().is_some_and(Active::available) {
        return Err(invalid("profile_already_active"));
    }
    let id = task_profiles::new_run_id();
    let (endpoint, ticket) = cc_task_access::Endpoint::new_profile(&id).await?;
    let ticket = Zeroizing::new(ticket);
    let public_id = id.clone();
    crate::secrets::blocking(move || task_profiles::publish(&root, &public_id, &ticket)).await?;
    let lifetime = Duration::from_secs(u64::from(minutes) * 60);
    let expiry = chrono::Utc::now().timestamp() + lifetime.as_secs() as i64;
    let metadata = json!({"profile":id,"level":level,"expires_at":expiry,"operations":operations,
        "hosts": plans.iter().map(|(id,p)| json!({"id":id,"name":p.name,"user":p.username,"address":p.target.host,"port":p.target.port})).collect::<Vec<_>>()});
    let scope = Scope {
        expires_at: expiry,
        id: id.clone(),
        metadata: metadata.clone(),
        hosts: plans,
        operations,
        jobs: Mutex::default(),
    };
    let weak = Arc::downgrade(u);
    let mut locked = u.sharing_shutdown.subscribe();
    let (stop, mut stop_rx) = oneshot::channel();
    let cleanup = id.clone();
    let worker = tokio::spawn(async move {
        let server = endpoint.serve_profile(lifetime, |payload| {
            let scope = &scope;
            let unlocked = weak.upgrade();
            async move {
                let Some(u) = unlocked else {
                    return json!({"error":"profile_unavailable"});
                };
                match scope.dispatch(&u, payload).await {
                    Ok(value) => value,
                    Err(AppError::InvalidInput { field, reason }) if field == "session_agent" => {
                        json!({"error":reason})
                    }
                    Err(_) => json!({"error":"profile_unavailable"}),
                }
            }
        });
        tokio::select! { biased;
            _=&mut stop_rx=>{},
            _=locked.wait_for(|v|*v)=>{},
            _=server=>{},
        }
        drop(stop_rx);
        let _ = tokio::task::spawn_blocking(move || task_profiles::forget(&cleanup)).await;
    });
    *guard = Some(Active {
        expires_at: expiry,
        id,
        metadata: metadata.clone(),
        stop,
        worker,
    });
    Ok(metadata)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn host_subset_operation_and_run_are_checked_before_ssh() {
        let host_id = cc_models::ObjectId::new();
        let host = host_id.to_string();
        let plan = ConnectionPlan {
            host_id,
            name: "test".into(),
            target: cc_ssh_core::Endpoint::new("localhost", 22),
            username: "demo".into(),
            credential: None,
            host_key_policy: HostKeyPolicy::Strict,
            route: vec![],
            proxy: None,
            forwards: vec![],
            backend: SshBackend::Native,
            keepalive_secs: None,
            agent_forwarding: false,
            warnings: vec![],
        };
        let scope = Scope {
            expires_at: i64::MAX,
            id: "profile".into(),
            metadata: Value::Null,
            hosts: BTreeMap::from([(host.clone(), plan)]),
            operations: approved("read", vec!["uptime".into(), "host_info".into()]).unwrap(),
            jobs: Mutex::default(),
        };
        let id = "11111111111111111111111111111111";
        let uptime = ("uptime".into(), String::new());
        assert!(scope.authorize(&host, id, None).is_err());
        assert!(scope.authorize("different", id, Some(&uptime)).is_err());
        assert!(scope
            .authorize(&host, id, Some(&("start_nginx".into(), String::new())))
            .is_err());
        assert!(scope
            .authorize(&host, id, Some(&("uptime".into(), "--flag".into())))
            .is_err());
        assert!(scope.authorize(&host, id, Some(&uptime)).is_ok());
        assert!(scope.authorize(&host, id, Some(&uptime)).is_ok());
        assert!(scope
            .authorize(&host, id, Some(&("host_info".into(), String::new())))
            .is_err());
        assert!(scope.authorize(&host, id, None).is_ok());
    }

    #[test]
    fn wall_clock_expiry_is_checked_even_after_suspension() {
        assert!(check_expiry(chrono::Utc::now().timestamp()).is_err());
        assert!(check_expiry(chrono::Utc::now().timestamp() + 60).is_ok());
    }

    #[test]
    fn roles_only_authorize_selected_catalog_operations() {
        for (role, denied) in [
            ("read", "save_note"),
            ("write", "start_nginx"),
            ("execute", "shell"),
        ] {
            assert!(approved(role, vec![denied.into()]).is_err());
        }
        assert!(approved("execute", vec!["start_nginx".into()])
            .unwrap()
            .contains("start_nginx"));
        assert!(approved("execute", vec![]).is_err());
        assert!(serde_json::from_value::<Request>(
            json!({"action":"run","host":"a","run":"b","operation":"uptime","argv":["whoami"]})
        )
        .is_err());
    }
}
