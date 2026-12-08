use super::invalid;
use crate::{dto::parse_id, inventory::host_of, session::Unlocked, AppResult};
use cc_models::{
    credential::Credential,
    host::{HostKeyPolicy, Proxy, SshBackend},
    known_host::KnownHost,
};
use cc_ssh_core::{
    ConnectionPlan, FixedHostKeyPrompt, HostKeyDecision, KnownHostsStore, MemoryKnownHosts,
    SshConnector, SshSession,
};
use std::{collections::BTreeSet, sync::Arc};

type HostKeys = Vec<BTreeSet<(bool, bool, String, String, String)>>;
pub(super) struct HostBinding {
    pub(super) plan: ConnectionPlan,
    keys: HostKeys,
    trust_store: Arc<MemoryKnownHosts>,
    connection: tokio::sync::Mutex<Option<Arc<SshSession>>>,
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

async fn trust(u: &Unlocked, plan: &ConnectionPlan) -> AppResult<(HostKeys, Vec<KnownHost>)> {
    let mut result = Vec::new();
    let mut entries = Vec::new();
    for hop in plan.all_hops() {
        let keys = u
            .ssh
            .known_hosts
            .lookup(&hop.endpoint.host, hop.endpoint.port)
            .await
            .map_err(|_| invalid("profile_host_key_unknown"))?;
        if !keys.iter().any(|k| !k.is_revoked()) {
            return Err(invalid("profile_host_key_unknown"));
        }
        result.push(
            keys.iter()
                .map(|k| {
                    (
                        k.is_revoked(),
                        k.is_cert_authority(),
                        k.key_type.clone(),
                        k.public_key.clone(),
                        k.fingerprint_sha256.clone(),
                    )
                })
                .collect(),
        );
        entries.extend(keys);
    }
    Ok((result, entries))
}

// Ignore presentation timestamps and labels while retaining all operational
// fields (including any future fields added to these models).
fn same_credentials(a: &Option<Credential>, b: &Option<Credential>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => {
            let mut auth = a.clone();
            auth.name.clone_from(&b.name);
            auth.created_at = b.created_at;
            auth.updated_at = b.updated_at;
            auth == *b
        }
        _ => a == b,
    }
}
fn same_proxy(a: &Option<Proxy>, b: &Option<Proxy>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => {
            let mut p = a.clone();
            p.name.clone_from(&b.name);
            p.created_at = b.created_at;
            p.updated_at = b.updated_at;
            p == *b
        }
        _ => a == b,
    }
}
pub(super) fn changed(a: &ConnectionPlan, b: &ConnectionPlan) -> Option<&'static str> {
    if a.host_id != b.host_id || a.backend != b.backend || a.route.len() != b.route.len() {
        return Some("route");
    }
    if a.target != b.target {
        return Some("address");
    }
    if a.username != b.username {
        return Some("account");
    }
    if !same_credentials(&a.credential, &b.credential) {
        return Some("authentication");
    }
    if !same_proxy(&a.proxy, &b.proxy) {
        return Some("proxy");
    }
    for (a, b) in a.route.iter().zip(&b.route) {
        if a.host_id != b.host_id
            || a.endpoint != b.endpoint
            || a.username != b.username
            || !same_credentials(&a.credential, &b.credential)
        {
            return Some("route");
        }
    }
    None
}

impl HostBinding {
    #[cfg(test)]
    pub(super) fn fixture(plan: ConnectionPlan) -> Self {
        Self {
            plan,
            keys: Vec::new(),
            trust_store: Arc::new(MemoryKnownHosts::with_entries(Vec::new())),
            connection: Default::default(),
        }
    }
    pub(super) async fn capture(u: &Unlocked, host: &str) -> AppResult<Self> {
        let plan = private_plan(u, host).await?;
        let (keys, records) = trust(u, &plan).await?;
        let trust_store = Arc::new(MemoryKnownHosts::with_entries(records));
        Ok(Self {
            plan,
            keys,
            trust_store,
            connection: Default::default(),
        })
    }
    pub(super) async fn difference(&self, u: &Unlocked, id: &str) -> Option<&'static str> {
        let Ok(current) = private_plan(u, id).await else {
            return Some("route");
        };
        if let Some(reason) = changed(&self.plan, &current) {
            return Some(reason);
        }
        match trust(u, &current).await {
            Ok((keys, _)) if keys == self.keys => None,
            _ => Some("host_key"),
        }
    }

    pub(super) async fn ssh(&self, u: &Unlocked) -> Result<Arc<SshSession>, cc_ssh_core::SshError> {
        let mut current = self.connection.lock().await;
        if let Some(open) = current.as_ref().filter(|s| !s.is_closed()) {
            return Ok(open.clone());
        }
        let connector = SshConnector::new(
            u.ssh.resolver.clone(),
            self.trust_store.clone(),
            Arc::new(FixedHostKeyPrompt::new(HostKeyDecision::Reject)),
        );
        let open = Arc::new(connector.connect(&self.plan).await?);
        *current = Some(open.clone());
        Ok(open)
    }
}
