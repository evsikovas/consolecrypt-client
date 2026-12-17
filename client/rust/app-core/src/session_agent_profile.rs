use super::agent::{external_task_reply, helper};
use crate::{
    profile_operations::{diagnostic_argument, ContainerAction, DeployPlan},
    session::Unlocked,
    task_command::CommandSpec,
    task_profiles, AppError, AppResult,
};
#[path = "session_agent_profile_binding.rs"]
mod binding;
use binding::HostBinding;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
    sync::{Arc, Mutex, Weak},
    time::Duration,
};
use tokio::sync::{oneshot, watch};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

fn invalid(rule: &str) -> AppError {
    AppError::invalid("session_agent", rule)
}

#[derive(Default)]
pub(crate) struct Profiles {
    // Publishing the discovery ticket may require an OS keychain prompt.
    // Only other creators wait for it; the desktop reads the active slot.
    creating: tokio::sync::Mutex<()>,
    active: tokio::sync::Mutex<Option<Active>>,
}

struct Active {
    scope: Weak<Scope>,
    stop: oneshot::Sender<()>,
    worker: tokio::task::JoinHandle<()>,
}

impl Active {
    fn live(&self) -> Option<Arc<Scope>> {
        let scope = self.scope.upgrade()?;
        (!*scope.revoked.borrow()
            && check_expiry(scope.expires_at).is_ok()
            && !self.worker.is_finished()
            && !self.stop.is_closed())
        .then_some(scope)
    }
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
        #[serde(default)]
        target: String,
    },
    Result {
        host: String,
        run: String,
    },
    PlanBatch {
        batch: String,
        plans: Vec<BatchPlan>,
    },
    PlanDeploy {
        host: String,
        run: String,
        image: Option<String>,
        name: String,
        host_port: Option<u16>,
        container_port: Option<u16>,
        bind_address: Option<std::net::IpAddr>,
        container_id: Option<String>,
        container_action: Option<ContainerAction>,
    },
    PlanMaintenance {
        host: String,
        run: String,
        maintenance_action: MaintenanceAction,
        image_id: Option<String>,
    },
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BatchPlan {
    host: String,
    run: String,
    plan: ReviewPlan,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum MaintenanceAction {
    RemoveImage,
    RotateLogs,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
enum ReviewPlan {
    Docker(DeployPlan),
    Maintenance {
        maintenance_action: MaintenanceAction,
        image_id: Option<String>,
    },
    File(crate::profile_operations::FilePlan),
    Script(crate::profile_operations::ScriptPlan),
    Service(crate::profile_operations::ServicePlan),
    Workflow(crate::profile_operations::FileWorkflowPlan),
}

impl From<DeployPlan> for ReviewPlan {
    fn from(plan: DeployPlan) -> Self {
        Self::Docker(plan)
    }
}

impl ReviewPlan {
    fn operation(&self) -> &'static str {
        match self {
            Self::Docker(plan) => plan.operation(),
            Self::Maintenance { .. } => "maintain_host",
            Self::File(_) => "write_file",
            Self::Script(_) => "run_script",
            Self::Service(_) => "restart_service",
            Self::Workflow(_) => "workflow",
        }
    }

    fn action_kind(&self) -> Value {
        match self {
            Self::Docker(plan) => json!({"operation":self.operation(),"container_action":plan.container_action}),
            Self::Maintenance { maintenance_action, .. } => json!({"operation":self.operation(),"maintenance_action":maintenance_action}),
            Self::File(_) | Self::Script(_) | Self::Service(_) | Self::Workflow(_) => json!(self.operation()),
        }
    }

    fn validate(&self) -> AppResult<()> {
        match self {
            Self::Docker(plan) => plan.validate(),
            Self::File(plan) if crate::profile_operations::absolute_target(&plan.path)
                && plan.content.len() <= 64 * 1024
                && !plan.content.contains('\0')
                && matches!(plan.mode, 0o600 | 0o700) => Ok(()),
            Self::Script(plan) if crate::profile_operations::absolute_target(&plan.path)
                && plan.sha256.len() == 64
                && plan.sha256.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) => Ok(()),
            Self::Service(plan) => diagnostic_argument("service_status", &plan.target),
            Self::Workflow(plan) if plan.validate() => Ok(()),
            Self::Maintenance {
                maintenance_action: MaintenanceAction::RotateLogs,
                image_id: None,
            } => Ok(()),
            Self::Maintenance {
                maintenance_action: MaintenanceAction::RemoveImage,
                image_id: Some(id),
            } if id.strip_prefix("sha256:").is_some_and(|s| {
                s.len() == 64
                    && s.bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            }) =>
            {
                Ok(())
            }
            _ => Err(invalid("invalid_maintenance_target")),
        }
    }
}

pub(crate) const DIAGNOSTICS: &[&str] = &[
    "resource_usage",
    "host_info",
    "uptime",
    "disk_usage",
    "docker_disk_usage",
    "dangling_images",
    "journal_disk_usage",
    "failed_services",
    "service_status",
    "service_logs",
    "list_containers",
    "container_status",
    "container_logs",
    "script_info",
    "read_file",
    "file_info",
    "list_files",
];

fn approved(level: &str, requested: Vec<String>) -> AppResult<BTreeSet<String>> {
    let mut ops = BTreeSet::new();
    if level == "limited" {
        ops.insert("run_command".to_owned());
    } else {
        if !matches!(level, "read" | "write" | "execute") {
            return Err(invalid("invalid_profile_scope"));
        }
        ops.extend(DIAGNOSTICS.iter().map(|s| s.to_string()));
        if level != "read" {
            ops.insert("save_note".into());
            ops.insert("write_file".into());
        }
        if level == "execute" {
            ops.insert("deploy_container".into());
            ops.insert("manage_container".into());
            ops.insert("maintain_host".into());
            ops.insert("run_script".into());
            ops.insert("restart_service".into());
        }
    }
    if requested.is_empty() {
        return Ok(ops);
    }
    let subset: BTreeSet<_> = requested.into_iter().collect();
    if !subset.is_subset(&ops) {
        return Err(invalid("invalid_profile_scope"));
    }
    Ok(subset)
}

fn profile_lifetime(minutes: u32) -> AppResult<Duration> {
    match minutes {
        15 | 30 | 60 | 120 | 240 | 480 | 720 => Ok(Duration::from_secs(u64::from(minutes) * 60)),
        _ => Err(invalid("invalid_profile_scope")),
    }
}

// Re-read wall time even when idle. On systems where the monotonic timer
// pauses during sleep this releases expired grants after the machine wakes;
// each incoming request also checks the absolute deadline immediately.
async fn wait_for_expiry(expires_at: i64) {
    loop {
        let remaining = expires_at.saturating_sub(cc_protocol::Timestamp::now().unix_timestamp());
        if remaining <= 0 {
            return;
        }
        tokio::time::sleep(Duration::from_secs(remaining.min(30) as u64)).await;
    }
}

fn check_expiry(expires_at: i64) -> AppResult<()> {
    if cc_protocol::Timestamp::now().unix_timestamp() >= expires_at {
        return Err(invalid("profile_expired"));
    }
    Ok(())
}

type TaskKey = (String, String);
struct ExactTask {
    cancellation: CancellationToken,
    program: String,
    encoded: Zeroizing<String>,
    output: bool,
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum Review {
    Pending,
    Approved,
    Started,
    Denied,
}
impl Review {
    fn label(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Approved => "approved",
            Self::Started => "started",
            Self::Denied => "denied",
        }
    }
}
struct Deployment {
    plan: ReviewPlan,
    state: Review,
    batch: Option<String>,
}
struct Job {
    digest: [u8; 32],
    output: bool,
}
#[derive(Default)]
struct Ledger {
    jobs: BTreeMap<TaskKey, Job>,
    exact: BTreeMap<TaskKey, ExactTask>,
    deployments: BTreeMap<TaskKey, Deployment>,
}
struct HostGrant {
    binding: HostBinding,
    level: String,
    operations: BTreeSet<String>,
}

fn plan_permitted(grant: &HostGrant, plan: &ReviewPlan) -> bool {
    if let ReviewPlan::Workflow(workflow) = plan {
        return workflow.steps.iter().all(|step| {
            let operation = step.required_operation();
            grant.operations.contains(operation)
                && match operation {
                    "write_file" => matches!(grant.level.as_str(), "write" | "execute"),
                    "run_script" => grant.level == "execute",
                    _ => grant.level != "limited",
                }
        });
    }
    let operation = plan.operation();
    grant.operations.contains(operation)
        && if operation == "write_file" {
            matches!(grant.level.as_str(), "write" | "execute")
        } else {
            grant.level == "execute"
        }
}

struct Scope {
    id: String,
    expires_at: i64,
    hosts: Mutex<BTreeMap<String, Arc<HostGrant>>>,
    ledger: Mutex<Ledger>,
    revoked: watch::Sender<bool>,
    dispatch_gate: tokio::sync::Mutex<()>,
}

impl Scope {
    fn ledger(&self) -> AppResult<std::sync::MutexGuard<'_, Ledger>> {
        self.ledger
            .lock()
            .map_err(|_| invalid("profile_unavailable"))
    }
    fn check(&self, u: &Unlocked) -> AppResult<()> {
        if *self.revoked.borrow() || *u.sharing_shutdown.borrow() {
            return Err(invalid("profile_unavailable"));
        }
        check_expiry(self.expires_at)
    }
    fn remote_id(&self, host: &str, run: &str) -> String {
        let digest = Sha256::digest(format!("{}:{host}:{run}", self.id).as_bytes());
        hex::encode(&digest[..16])
    }
    fn host(&self, host: &str) -> AppResult<Arc<HostGrant>> {
        self.hosts
            .lock()
            .map_err(|_| invalid("profile_unavailable"))?
            .get(host)
            .cloned()
            .ok_or_else(|| invalid("not_permitted"))
    }
    fn info(&self, owner: bool) -> AppResult<Value> {
        let ledger = self.ledger()?;
        let grants = self
            .hosts
            .lock()
            .map_err(|_| invalid("profile_unavailable"))?;
        let common_level = grants
            .values()
            .next()
            .filter(|first| grants.values().all(|grant| grant.level == first.level))
            .map_or("mixed", |first| first.level.as_str());
        let common_ops = grants
            .values()
            .next()
            .map(|first| {
                first
                    .operations
                    .iter()
                    .filter(|op| grants.values().all(|grant| grant.operations.contains(*op)))
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        let hosts = grants
            .iter()
            .map(|(id, grant)| {
                let plan = &grant.binding.plan;
                json!({
                    "level": grant.level, "operations": grant.operations,
                    "id": id, "name": label(&plan.name), "user": label(&plan.username),
                    "address": label(&plan.target.host), "port": plan.target.port
                })
            })
            .collect::<Vec<_>>();
        let tasks = ledger
            .exact
            .iter()
            .map(|((host, run), task)| {
                let mut row = json!({"host":host,"id":run});
                if owner {
                    row["session"] = self.remote_id(host, run).into();
                    row["program"] = json!(task.program);
                }
                row
            })
            .collect::<Vec<_>>();
        let plans = ledger
            .deployments
            .iter()
            .map(|((host, run), d)| {
                let mut row = if owner { json!(&d.plan) } else { json!({}) };
                row["host"] = json!(host);
                row["run"] = json!(run);
                row["state"] = json!(d.state.label());
                row["operation"] = json!(d.plan.operation());
                if let Some(batch) = &d.batch {
                    row["batch"] = json!(batch);
                }
                row
            })
            .collect::<Vec<_>>();
        Ok(
            json!({"profile":self.id,"level":common_level,"expires_at":self.expires_at,"operations":common_ops,"hosts":hosts,"approved_tasks":tasks,"deployment_plans":plans,"deployment_features":["bind_address","rebind"]}),
        )
    }
    fn plan(&self, key: &TaskKey, plan: impl Into<ReviewPlan>) -> AppResult<Value> {
        let plan = plan.into();
        let grant = self.host(&key.0)?;
        if !plan_permitted(&grant, &plan) {
            return Err(invalid("not_permitted"));
        }
        plan.validate()?;
        let mut ledger = self.ledger()?;
        let state = if let Some(d) = ledger.deployments.get(key) {
            if d.plan != plan {
                return Err(invalid("task_conflict"));
            }
            d.state
        } else {
            if ledger.jobs.contains_key(key) {
                return Err(invalid("task_conflict"));
            }
            if ledger.deployments.len() >= 32 {
                return Err(invalid("profile_task_limit"));
            }
            ledger.deployments.insert(
                key.clone(),
                Deployment {
                    plan,
                    state: Review::Pending,
                    batch: None,
                },
            );
            Review::Pending
        };
        Ok(
            json!({"run":key.1,"host":key.0,"id":self.remote_id(&key.0,&key.1),"state":state.label()}),
        )
    }

    fn plan_batch(&self, batch: String, plans: Vec<BatchPlan>) -> AppResult<Value> {
        if !cc_task_access::valid_id(&batch) || plans.is_empty() || plans.len() > 16 {
            return Err(invalid("invalid_batch"));
        }
        let action = plans[0].plan.action_kind();
        let mut ledger = self.ledger()?;
        let mut hosts = BTreeSet::new();
        let mut fresh = 0;
        for item in &plans {
            if item.plan.action_kind() != action {
                return Err(invalid("invalid_batch"));
            }
            let key = (item.host.clone(), item.run.clone());
            if !cc_task_access::valid_id(&item.run) || !hosts.insert(item.host.clone()) {
                return Err(invalid("invalid_batch"));
            }
            let grant = self.host(&item.host)?;
            if !plan_permitted(&grant, &item.plan) {
                return Err(invalid("not_permitted"));
            }
            item.plan.validate()?;
            if let Some(existing) = ledger.deployments.get(&key) {
                if existing.plan != item.plan || existing.batch.as_deref() != Some(batch.as_str()) {
                    return Err(invalid("task_conflict"));
                }
            } else {
                if ledger.jobs.contains_key(&key) {
                    return Err(invalid("task_conflict"));
                }
                fresh += 1;
            }
        }
        if ledger.deployments.len() + fresh > 32 {
            return Err(invalid("profile_task_limit"));
        }
        if ledger.deployments.iter().any(|((host, _), plan)| {
            plan.batch.as_deref() == Some(batch.as_str()) && !hosts.contains(host)
        }) {
            return Err(invalid("task_conflict"));
        }
        for item in plans {
            ledger.deployments.entry((item.host.clone(), item.run.clone())).or_insert_with(|| {
                Deployment { plan: item.plan, state: Review::Pending, batch: Some(batch.clone()) }
            });
        }
        let rows = ledger.deployments.iter().filter(|(_, plan)| plan.batch.as_deref() == Some(batch.as_str()))
            .map(|((host, run), plan)| json!({"host":host,"run":run,"state":plan.state.label()}))
            .collect::<Vec<_>>();
        if rows.len() != hosts.len() {
            return Err(invalid("invalid_batch"));
        }
        Ok(json!({"batch":batch,"state":"pending","plans":rows}))
    }

    fn reserve(
        &self,
        key: &TaskKey,
        op: &str,
        note: &str,
        target: &str,
    ) -> AppResult<Zeroizing<String>> {
        if (op != "workflow" && !self.host(&key.0)?.operations.contains(op))
            || (op != "save_note" && !note.is_empty())
            || (!DIAGNOSTICS.contains(&op) && !target.is_empty())
        {
            return Err(invalid("not_permitted"));
        }
        let mut ledger = self.ledger()?;
        if !matches!(
            op,
            "deploy_container" | "manage_container" | "maintain_host" | "write_file" | "run_script"
                | "restart_service" | "workflow"
        ) && ledger.deployments.contains_key(key)
        {
            return Err(invalid("task_conflict"));
        }
        let (arg, output) = match op {
            "save_note" => {
                if note.is_empty() || note.len() > 1024 || note.contains('\0') {
                    return Err(invalid("not_permitted"));
                }
                (hex::encode(note), true)
            }
            "run_command" => {
                let task = ledger
                    .exact
                    .get(key)
                    .ok_or_else(|| invalid("not_permitted"))?;
                (hex::encode(task.encoded.as_bytes()), task.output)
            }
            "deploy_container" | "manage_container" | "maintain_host" | "write_file" | "run_script"
            | "restart_service" | "workflow" => {
                let d = ledger
                    .deployments
                    .get(key)
                    .ok_or_else(|| invalid("not_permitted"))?;
                if op != d.plan.operation()
                    || !matches!(d.state, Review::Approved | Review::Started)
                {
                    return Err(invalid("not_permitted"));
                }
                (
                    hex::encode(
                        serde_json::to_vec(&d.plan).map_err(|_| invalid("invalid_deployment"))?,
                    ),
                    true,
                )
            }
            _ => {
                diagnostic_argument(op, target)?;
                (
                    if target.is_empty() {
                        "-".into()
                    } else {
                        hex::encode(target)
                    },
                    true,
                )
            }
        };
        let arg = Zeroizing::new(arg);
        let mut h = Sha256::new();
        h.update(op.as_bytes());
        h.update([0]);
        h.update(arg.as_bytes());
        let digest = h.finalize().into();
        if let Some(job) = ledger.jobs.get(key) {
            if job.digest != digest {
                return Err(invalid("task_conflict"));
            }
        } else {
            if ledger.jobs.len() >= 256 {
                return Err(invalid("profile_task_limit"));
            }
            ledger.jobs.insert(key.clone(), Job { digest, output });
        }
        Ok(arg)
    }
    fn result_permission(&self, key: &TaskKey) -> AppResult<bool> {
        self.ledger()?
            .jobs
            .get(key)
            .map(|job| job.output)
            .ok_or_else(|| invalid("not_permitted"))
    }

    async fn dispatch(&self, u: &Unlocked, payload: Value) -> AppResult<Value> {
        self.check(u)?;
        let request: Request =
            serde_json::from_value(payload).map_err(|_| invalid("invalid_request"))?;
        let (key, start) = match request {
            Request::Info => return self.info(false),
            Request::PlanBatch { batch, plans } => return self.plan_batch(batch, plans),
            Request::PlanMaintenance {
                host,
                run,
                maintenance_action,
                image_id,
            } => {
                self.host(&host)?;
                if !cc_task_access::valid_id(&run) {
                    return Err(invalid("invalid_task_id"));
                }
                return self.plan(
                    &(host, run),
                    ReviewPlan::Maintenance {
                        maintenance_action,
                        image_id,
                    },
                );
            }
            Request::PlanDeploy {
                host,
                run,
                image,
                name,
                host_port,
                container_port,
                bind_address,
                container_id,
                container_action,
            } => {
                self.host(&host)?;
                if !cc_task_access::valid_id(&run) {
                    return Err(invalid("invalid_task_id"));
                }
                return self.plan(
                    &(host, run),
                    DeployPlan {
                        image,
                        name,
                        host_port,
                        container_port,
                        bind_address,
                        container_id,
                        container_action,
                    },
                );
            }
            Request::Run {
                host,
                run,
                operation,
                note,
                target,
            } => ((host, run), Some((operation, note, target))),
            Request::Result { host, run } => ((host, run), None),
        };
        let (host, run) = &key;
        let bound = self.host(host)?;
        if !cc_task_access::valid_id(run) {
            return Err(invalid("invalid_task_id"));
        }
        if start.is_none() {
            let ledger = self.ledger()?;
            if let Some(deployment) = ledger.deployments.get(&key) {
                if deployment.state != Review::Started && !ledger.jobs.contains_key(&key) {
                    return Ok(json!({"host":host,"run":run,"state":deployment.state.label()}));
                }
            }
            if ledger.exact.contains_key(&key) && !ledger.jobs.contains_key(&key) {
                return Ok(json!({"host":host,"run":run,"state":"approved"}));
            }
        }
        let exact_cancel = if bound.level == "limited" {
            let ledger = self.ledger()?;
            Some(
                ledger
                    .exact
                    .get(&key)
                    .ok_or_else(|| invalid("not_permitted"))?
                    .cancellation
                    .clone(),
            )
        } else {
            None
        };
        let dispatch = self.dispatch_host(u, &bound.binding, key, start);
        if let Some(cancel) = exact_cancel {
            tokio::select! {biased;
                _=cancel.cancelled()=>Err(invalid("task_access_revoked")),
                result=dispatch=>result
            }
        } else {
            dispatch.await
        }
    }

    async fn dispatch_host(
        &self,
        u: &Unlocked,
        bound: &HostBinding,
        key: TaskKey,
        start: Option<(String, String, String)>,
    ) -> AppResult<Value> {
        let (host, run) = &key;
        let _turn = self.dispatch_gate.lock().await;
        self.check(u)?;
        let argument = if let Some((op, note, target)) = &start {
            Some(self.reserve(&key, op, note, target)?)
        } else {
            self.result_permission(&key)?;
            None
        };
        let identity_error =
            |field| json!({"error":"profile_host_changed","changed":field,"run":run});
        if let Some(reason) = bound.difference(u, host).await {
            return Ok(identity_error(reason));
        }
        use cc_ssh_core::SshError;
        let ssh = match bound.ssh(u).await {
            Ok(session) => session,
            Err(
                SshError::HostKeyUnknown { .. }
                | SshError::HostKeyChanged { .. }
                | SshError::HostKeyRejected { .. }
                | SshError::HostKeyRevoked { .. },
            ) => return Ok(identity_error("host_key")),
            Err(_) => return Err(invalid("profile_host_unavailable")),
        };
        if let Some(reason) = bound.difference(u, host).await {
            return Ok(identity_error(reason));
        }
        self.check(u)?;
        let output = self.result_permission(&key)?;
        let remote_id = self.remote_id(host, run);
        let remote = if let (Some((op, _, _)), Some(arg)) = (&start, argument) {
            helper(
                &ssh,
                &[
                    "profile_submit",
                    &remote_id,
                    op,
                    &arg,
                    if output { "yes" } else { "no" },
                ],
            )
            .await
        } else {
            helper(
                &ssh,
                &[
                    if output {
                        "profile_result"
                    } else {
                        "profile_status"
                    },
                    &remote_id,
                ],
            )
            .await
        };
        self.check(u)?;
        let output = self.result_permission(&key)?;
        let remote = match remote {
            Ok(v) => v,
            Err(AppError::InvalidInput { reason, .. })
                if matches!(
                    reason.as_str(),
                    "task_access_revoked"
                        | "agent_not_installed_for_user"
                        | "agent_offline_for_user"
                        | "python_required"
                        | "task_conflict"
                ) =>
            {
                return Ok(json!({"error":reason,"id":remote_id,"run":run}))
            }
            Err(_) => {
                return Ok(json!({"error":"profile_agent_unavailable","id":remote_id,"run":run}))
            }
        };
        let mut reply = external_task_reply(&remote_id, &remote, output);
        if reply.get("error").is_none() {
            if let Some(deployment) = self.ledger()?.deployments.get_mut(&key) {
                deployment.state = Review::Started;
            }
        }
        reply["run"] = json!(run);
        Ok(reply)
    }
}

// Bound discovery data before serializing it for a local CLI client.
fn label(s: &str) -> String {
    s.chars().filter(|c| !c.is_control()).take(128).collect()
}

pub(super) async fn info(u: &Unlocked) -> Value {
    let active = u.task_profile.active.lock().await;
    active
        .as_ref()
        .and_then(Active::live)
        .and_then(|s| s.info(true).ok())
        .unwrap_or_else(|| json!({}))
}

async fn owner_scope(u: &Unlocked, id: &str) -> AppResult<Arc<Scope>> {
    let guard = u.task_profile.active.lock().await;
    let active = guard
        .as_ref()
        .and_then(Active::live)
        .filter(|s| s.id == id)
        .ok_or_else(|| invalid("profile_unavailable"))?;
    active.check(u)?;
    Ok(active)
}

/// A chat turn holds the same grant for its entire lifetime, including model calls.
pub(crate) struct ChatProfile(Arc<Scope>);

impl ChatProfile {
    pub(crate) async fn open(u: &Unlocked) -> AppResult<Self> {
        let guard = u.task_profile.active.lock().await;
        let scope = guard
            .as_ref()
            .and_then(Active::live)
            .ok_or_else(|| invalid("cli_chat_profile_required"))?;
        scope.check(u)?;
        Ok(Self(scope))
    }

    pub(crate) fn info(&self) -> AppResult<Value> {
        self.0.info(false)
    }

    pub(crate) async fn request(&self, u: &Unlocked, payload: Value) -> AppResult<Value> {
        owner_dispatch(&self.0, u, payload).await
    }

    pub(crate) async fn closed(&self, u: &Unlocked) {
        let mut revoke = self.0.revoked.subscribe();
        let mut lock = u.sharing_shutdown.subscribe();
        tokio::select! {
            _ = revoke.wait_for(|x| *x) => (),
            _ = lock.wait_for(|x| *x) => (),
            _ = wait_for_expiry(self.0.expires_at) => (),
        }
    }
}

pub(super) async fn approve_task(
    u: &Unlocked,
    id: &str,
    host: &str,
    spec: CommandSpec,
    output: bool,
) -> AppResult<Value> {
    let s = owner_scope(u, id).await?;
    let grant = s.host(host)?;
    if grant.level != "limited" || !grant.operations.contains("run_command") {
        return Err(invalid("not_permitted"));
    }
    let encoded = Zeroizing::new(spec.encode()?);
    let program = label(&spec.argv[0]);
    let mut ledger = s.ledger()?;
    if ledger.exact.len() >= 32 {
        return Err(invalid("profile_task_limit"));
    }
    let run = task_profiles::new_run_id();
    ledger.exact.insert(
        (host.into(), run.clone()),
        ExactTask {
            cancellation: CancellationToken::new(),
            encoded,
            output,
            program,
        },
    );
    Ok(json!({"run":run,"host":host,"session":s.remote_id(host,&run)}))
}

pub(super) async fn revoke_task(
    u: &Unlocked,
    id: &str,
    host: &str,
    session: &str,
) -> AppResult<Value> {
    let s = owner_scope(u, id).await?;
    s.host(host)?;
    let mut ledger = s.ledger()?;
    let key = ledger
        .exact
        .keys()
        .find(|(h, r)| h == host && s.remote_id(h, r) == session)
        .cloned()
        .ok_or_else(|| invalid("not_permitted"))?;
    if let Some(task) = ledger.exact.remove(&key) {
        task.cancellation.cancel();
    }
    ledger.jobs.remove(&key);
    Ok(json!({}))
}

pub(super) async fn review_deploy(
    u: &Unlocked,
    id: &str,
    host: &str,
    run: &str,
    approve: bool,
) -> AppResult<Value> {
    let s = owner_scope(u, id).await?;
    let operation = {
        let mut ledger = s.ledger()?;
        let key = (host.to_owned(), run.to_owned());
        let deploy = ledger
            .deployments
            .get_mut(&key)
            .ok_or_else(|| invalid("not_permitted"))?;
        if !approve {
            if !matches!(deploy.state, Review::Pending | Review::Denied) {
                return Err(invalid("task_conflict"));
            }
            deploy.state = Review::Denied;
            return Ok(json!({"host":host,"run":run,"state":"denied"}));
        }
        if deploy.state == Review::Denied {
            return Err(invalid("task_conflict"));
        }
        if deploy.state == Review::Pending {
            deploy.state = Review::Approved;
        }
        deploy.plan.operation()
    };
    // A click in the desktop runs the original, immutable deployment. Both
    // the owner and any later CLI retry go through the same idempotent dispatch.
    owner_dispatch(
        &s,
        u,
        json!({"action":"run","host":host,"run":run,"operation":operation}),
    )
    .await
}

pub(super) async fn review_batch(
    u: &Unlocked,
    id: &str,
    batch: &str,
    approve: bool,
) -> AppResult<Value> {
    let scope = owner_scope(u, id).await?;
    let keys = scope.ledger()?.deployments.iter()
        .filter(|(_, deployment)| deployment.batch.as_deref() == Some(batch))
        .map(|(key, _)| key.clone())
        .collect::<Vec<_>>();
    if keys.is_empty() || keys.len() > 16 || !cc_task_access::valid_id(batch) {
        return Err(invalid("invalid_batch"));
    }
    let mut results = Vec::new();
    for (host, run) in keys {
        if !approve {
            review_deploy(u, id, &host, &run, false).await?;
            results.push(json!({"host":host,"run":run,"state":"denied"}));
            continue;
        }
        let state = scope.ledger()?.deployments.get(&(host.clone(), run.clone())).map(|d| d.state);
        if matches!(state, Some(Review::Denied | Review::Started)) {
            results.push(json!({"host":host,"run":run,"state":state.map(Review::label)}));
            continue;
        }
        match review_deploy(u, id, &host, &run, true).await {
            Ok(result) => results.push(result),
            Err(_) => {
                // Do not schedule the remaining hosts after a failed start.
                results.push(json!({"host":host,"run":run,"state":"unknown","error":"operation_failed"}));
                break;
            }
        }
    }
    Ok(json!({"batch":batch,"results":results}))
}

pub(super) async fn batch_result(
    u: &Unlocked,
    id: &str,
    batch: &str,
) -> AppResult<Value> {
    let scope = owner_scope(u, id).await?;
    let keys = scope.ledger()?.deployments.iter()
        .filter(|(_, deployment)| deployment.batch.as_deref() == Some(batch))
        .map(|(key, _)| key.clone())
        .collect::<Vec<_>>();
    if keys.is_empty() || keys.len() > 16 || !cc_task_access::valid_id(batch) {
        return Err(invalid("invalid_batch"));
    }
    let mut results = Vec::new();
    for (host, run) in keys {
        let started = scope.ledger()?.deployments.get(&(host.clone(), run.clone()))
            .is_some_and(|deployment| deployment.state == Review::Started);
        if started {
            let result = deploy_result(u, id, &host, &run).await?;
            results.push(json!({"host":host,"run":run,"state":result["state"],"exit_code":result["exit_code"]}));
        } else {
            let state = scope.ledger()?.deployments.get(&(host.clone(), run.clone())).map(|d| d.state);
            results.push(json!({"host":host,"run":run,"state":state.map(Review::label)}));
        }
    }
    Ok(json!({"batch":batch,"results":results}))
}

pub(super) async fn deploy_result(
    u: &Unlocked,
    id: &str,
    host: &str,
    run: &str,
) -> AppResult<Value> {
    let scope = owner_scope(u, id).await?;
    if !scope
        .ledger()?
        .deployments
        .get(&(host.to_owned(), run.to_owned()))
        .is_some_and(|p| p.state == Review::Started)
    {
        return Err(invalid("not_permitted"));
    }
    let reply = owner_dispatch(&scope, u, json!({"action":"result","host":host,"run":run})).await?;
    Ok(json!({"id":reply["id"],"run":run,"state":reply["state"],"exit_code":reply["exit_code"]}))
}

async fn owner_dispatch(s: &Scope, u: &Unlocked, request: Value) -> AppResult<Value> {
    let mut revoked = s.revoked.subscribe();
    let mut locked = u.sharing_shutdown.subscribe();
    let reply = tokio::select! {biased;
        _=revoked.wait_for(|v|*v)=>return Err(invalid("profile_unavailable")),
        _=locked.wait_for(|v|*v)=>return Err(AppError::VaultLocked),
        _=wait_for_expiry(s.expires_at)=>return Err(invalid("profile_expired")),
        reply=tokio::time::timeout(Duration::from_secs(60),s.dispatch(u,request))=>reply.map_err(|_|invalid("profile_host_unavailable"))??,
    };
    if let Some(error) = reply["error"].as_str() {
        return Err(invalid(error));
    }
    Ok(reply)
}

pub(super) async fn revoke(u: &Unlocked, id: &str) -> AppResult<Value> {
    let mut guard = u.task_profile.active.lock().await;
    if !guard
        .as_ref()
        .and_then(|a| a.scope.upgrade())
        .is_some_and(|s| s.id == id)
    {
        return Err(invalid("profile_unavailable"));
    }
    if let Some(active) = guard.take() {
        if let Some(scope) = active.scope.upgrade() {
            scope.revoked.send_replace(true);
        }
        let _ = active.stop.send(());
        drop(guard);
        let _ = active.worker.await;
    }
    Ok(json!({}))
}

async fn capture_grants(
    u: &Unlocked,
    hosts: Vec<String>,
    level: String,
    requested: Vec<String>,
) -> AppResult<BTreeMap<String, Arc<HostGrant>>> {
    if hosts.len() > 128 {
        return Err(invalid("profile_scope_too_large"));
    }
    if hosts.is_empty() {
        return Err(invalid("invalid_profile_scope"));
    }
    let operations = approved(&level, requested)?;
    let mut grants = BTreeMap::new();
    for host in hosts {
        let binding = HostBinding::capture(u, &host).await?;
        grants.insert(
            binding.plan.host_id.to_string(),
            Arc::new(HostGrant {
                binding,
                level: level.clone(),
                operations: operations.clone(),
            }),
        );
    }
    Ok(grants)
}

/// Only the desktop owner can extend an existing grant. Preserve existing
/// bindings, pending reviews and the original deadline, including on retry.
pub(super) async fn add_hosts(
    u: &Unlocked,
    id: &str,
    hosts: Vec<String>,
    level: String,
) -> AppResult<Value> {
    let scope = owner_scope(u, id).await?;
    let mut additions = capture_grants(u, hosts, level, Vec::new()).await?;
    {
        let mut current = scope
            .hosts
            .lock()
            .map_err(|_| invalid("profile_unavailable"))?;
        scope.check(u)?;
        if additions.iter().any(|(id, grant)| {
            current.get(id).is_some_and(|existing| {
                existing.level != grant.level || existing.operations != grant.operations
            })
        }) {
            return Err(invalid("profile_already_active"));
        }
        additions.retain(|id, _| !current.contains_key(id));
        if current.len() + additions.len() > 128 {
            return Err(invalid("profile_scope_too_large"));
        }
        current.append(&mut additions);
    }
    scope.info(true)
}

pub(super) async fn create(
    u: &Arc<Unlocked>,
    root: PathBuf,
    hosts: Vec<String>,
    requested: Vec<String>,
    level: String,
    minutes: u32,
) -> AppResult<Value> {
    let lifetime = profile_lifetime(minutes)?;
    let plans = capture_grants(u, hosts, level, requested).await?;
    let _creator = u.task_profile.creating.lock().await;
    let mut guard = u.task_profile.active.lock().await;
    if guard.as_ref().and_then(Active::live).is_some() {
        return Err(invalid("profile_already_active"));
    }
    let previous = guard.take();
    drop(guard);
    if let Some(old) = previous {
        let _ = old.stop.send(());
        let _ = old.worker.await;
    }
    let id = task_profiles::new_run_id();
    let (endpoint, ticket) = cc_task_access::Endpoint::new_profile(&id).await?;
    let scope = Arc::new(Scope {
        id: id.clone(),
        expires_at: cc_protocol::Timestamp::now().unix_timestamp() + lifetime.as_secs() as i64,
        hosts: Mutex::new(plans),
        ledger: Mutex::default(),
        revoked: watch::channel(false).0,
        dispatch_gate: Default::default(),
    });
    let metadata = scope.info(true)?;
    let mut locked = u.sharing_shutdown.subscribe();
    scope.check(u)?;
    let ticket = Zeroizing::new(ticket);
    let public_id = id.clone();
    crate::secrets::blocking(move || task_profiles::publish(&root, &public_id, &ticket)).await?;
    let active_scope = Arc::downgrade(&scope);
    let weak = Arc::downgrade(u);
    let (stop, mut stop_rx) = oneshot::channel();
    let worker = tokio::spawn(async move {
        let server = endpoint.serve_profile(lifetime, |payload| {
            let scope = &scope;
            let unlocked = weak.upgrade();
            async move {
                let Some(u) = unlocked else {
                    return json!({"error":"profile_unavailable"});
                };
                match scope.dispatch(&u, payload).await {
                    Ok(v) => v,
                    Err(AppError::InvalidInput { field, reason }) if field == "session_agent" => {
                        json!({"error":reason})
                    }
                    Err(_) => json!({"error":"profile_unavailable"}),
                }
            }
        });
        tokio::select! {biased;
            _=&mut stop_rx=>{},
            _=locked.wait_for(|v|*v)=>{},
            _=wait_for_expiry(scope.expires_at)=>{},
            _=server=>{},
        }
        scope.revoked.send_replace(true);
        drop(stop_rx);
        // The listener has stopped and the unique ticket is already unusable.
        // OS deletion can prompt. A revoke should only wait for the listener.
        drop(tokio::task::spawn_blocking(move || {
            task_profiles::forget(&id)
        }));
    });
    *u.task_profile.active.lock().await = Some(Active {
        scope: active_scope,
        stop,
        worker,
    });
    if *u.sharing_shutdown.borrow() {
        return Err(AppError::VaultLocked);
    }
    Ok(metadata)
}

#[cfg(test)]
#[path = "session_agent_profile_tests.rs"]
mod tests;
#[cfg(test)]
pub(crate) use tests::install_chat_fixture;
