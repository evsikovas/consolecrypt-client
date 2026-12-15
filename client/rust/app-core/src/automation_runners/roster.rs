//! Sync discovery hints only. Do not deserialize these into local profiles.
use super::{AutomationRunnerConfig, AutomationRunnerProfile, Catalog, RUNNERS, summary};
use crate::{
    AppError, AppResult,
    session::{Session, Unlocked},
};
use cc_models::{
    ObjectId, VaultObject,
    secret::{Secret, SecretKind, SecretValue},
};
use cc_protocol::VaultId;
use cc_sync_core::{ObjectCodec, SyncError};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;

const PREFIX: &str = "consolecrypt:runner-links:v1\n";
const LIMIT: usize = 128;

#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Kind {
    Remote,
    ServiceRemote,
}

#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Link {
    name: String,
    host_id: String,
    kind: Kind,
}
type Links = BTreeSet<Link>;

fn invalid() -> AppError {
    AppError::invalid("automation_runner", "runner_roster_unavailable")
}

fn object_id(vault: VaultId) -> ObjectId {
    let mut hash = Sha256::new();
    hash.update(b"consolecrypt/personal/runner-links/v1\0");
    hash.update(vault.to_string().as_bytes());
    let mut id = [0; 16];
    id.copy_from_slice(&hash.finalize()[..16]);
    ObjectId::from_uuid(uuid::Uuid::from_bytes(id))
}

impl Link {
    fn valid(&self) -> bool {
        !self.name.trim().is_empty()
            && self.name.chars().count() <= 120
            && !self.name.chars().any(char::is_control)
            && uuid::Uuid::parse_str(&self.host_id)
                .is_ok_and(|id| !id.is_nil() && id.to_string() == self.host_id)
    }

    fn from_profile(profile: &AutomationRunnerProfile) -> Option<Self> {
        if profile.read_only {
            return None;
        }
        let mut name = profile.name.clone()?;
        let (host_id, kind) = match profile.configuration.as_ref()? {
            AutomationRunnerConfig::Local { .. } => return None,
            AutomationRunnerConfig::Remote { host_id, .. } => (host_id, Kind::Remote),
            AutomationRunnerConfig::ServiceRemote {
                host_id,
                identity_id,
                ..
            } => {
                // The editor appends a local short identity to the display name.
                let suffix = format!(" · {}", identity_id.split('-').next()?);
                if let Some(base) = name.strip_suffix(&suffix) {
                    name = base.to_owned();
                }
                (host_id, Kind::ServiceRemote)
            }
        };
        let link = Self {
            name,
            host_id: host_id.clone(),
            kind,
        };
        link.valid().then_some(link)
    }

    fn personal(&self, u: &Unlocked) -> bool {
        let Ok(id) = crate::dto::parse_id("host_id", &self.host_id) else {
            return false;
        };
        u.working().host(id).is_some() && u.working().vault_of(id).is_none()
    }
}

fn decode(value: &str) -> AppResult<Links> {
    let json = value
        .strip_prefix(PREFIX)
        .filter(|s| s.len() <= 128 * 1024)
        .ok_or_else(invalid)?;
    let links: Links = serde_json::from_str(json).map_err(|_| invalid())?;
    if links.len() > LIMIT || !links.iter().all(Link::valid) {
        return Err(invalid());
    }
    Ok(links)
}

fn merge(mut remote: Links, last: &Links, local: &Links) -> Links {
    // Publish only local changes. An unchanged device must not resurrect
    // names removed by another device, or erase entries it never imported.
    for link in last.difference(local) {
        remote.remove(link);
    }
    remote.extend(local.difference(last).cloned());
    remote
}

// Serialize with profile edits using connect_gate. The previous projection is
// local to this vault. A failed write is retried on the next catalog read.
pub(super) async fn reconcile(owner: &Session, u: &Unlocked) -> AppResult<Links> {
    let storage = owner.storage()?;
    let catalog: Catalog = storage.setting_get(RUNNERS).await?.unwrap_or_default();
    let vault = u.vault_id;
    let key = format!("{RUNNERS}.published.{vault}");
    let last: Links = storage.setting_get(&key).await?.unwrap_or_default();
    let profiles: Vec<_> = catalog
        .records
        .iter()
        .map(|(id, row)| summary(id, row, catalog.version != 1))
        .collect();
    let local: Links = profiles.iter().filter_map(Link::from_profile).collect();
    let published: Links = local
        .iter()
        .filter(|l| l.personal(u) || last.contains(*l))
        .cloned()
        .collect();
    let id = object_id(vault);
    let row = u.store().stored(id).await?;
    let remote = match row.as_ref().filter(|r| !r.deleted) {
        None => Links::new(),
        Some(row) => {
            let payload = u.codec.decrypt_hinted(
                id,
                row.revision,
                row.body.as_ref().ok_or_else(invalid)?,
                row.kek_class_hint,
            )?;
            let VaultObject::Secret(secret) = payload.object else {
                return Err(invalid());
            };
            if secret.id != id || secret.kind != SecretKind::Other {
                return Err(invalid());
            }
            decode(secret.value.expose_secret())?
        }
    };
    let writable =
        catalog.version == 1 && catalog.extra.is_empty() && !profiles.iter().any(|p| p.read_only);
    let mut merged = remote.clone();
    if writable && last != published {
        merged = merge(merged, &last, &published);
        if merged.len() > LIMIT {
            return Err(invalid());
        }
        if merged != remote {
            let json = serde_json::to_string(&merged).map_err(|_| invalid())?;
            let mut secret = Secret::new(
                SecretKind::Other,
                SecretValue::new(format!("{PREFIX}{json}")),
            );
            secret.id = id;
            u.writer
                .put_personal_checked(VaultObject::Secret(secret), move |tx| {
                    let current = tx.get_object(vault, id)?;
                    let stamp =
                        |r: &cc_storage_core::StoredObject| (r.revision, r.deleted, r.body.clone());
                    if current.as_ref().map(stamp) != row.as_ref().map(stamp) {
                        return Err(SyncError::Invalid("runner links changed".into()));
                    }
                    Ok(())
                })
                .await?;
        }
        storage.setting_set(key, published).await?;
    }
    merged.retain(|l| !local.contains(l) && l.personal(u));
    Ok(merged)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[tokio::test]
    async fn encrypted_roster_survives_without_the_originating_device_catalog() {
        let dir = tempfile::tempdir().unwrap();
        let app = crate::AppCore::new(crate::AppConfig::for_tests(
            dir.path().to_string_lossy().into_owned(),
        ))
        .unwrap();
        app.create_local_profile(
            "Runner sync fixture".into(),
            "synthetic fixture password 42".into(),
        )
        .await
        .unwrap();
        let (owner, u) = app.unlocked().await.unwrap();
        let host = cc_models::host::Host::new("Build", "example.invalid");
        let host_id = host.id.to_string();
        u.writer.put(VaultObject::Host(host)).await.unwrap();
        let identity_id = uuid::Uuid::new_v4().to_string();
        let config = AutomationRunnerConfig::ServiceRemote {
            host_id: host_id.clone(),
            identity_id: identity_id.clone(),
            agent_version: None,
            agent_revision: None,
            agent_manifest_sha256: None,
            agent_current: Some(true),
        };
        let profile = app
            .automation_runner_create("Build".into(), config.clone())
            .await
            .unwrap();
        app.automation_runner_update(profile.id, 1, "Linux".into(), config)
            .await
            .unwrap();
        let original = app.automation_runners().await.unwrap();
        assert_eq!(original["sync_failed"], false);
        assert_eq!(original["synced"], json!([]));
        assert!(
            u.store()
                .stored(object_id(u.vault_id))
                .await
                .unwrap()
                .is_some()
        );
        // Simulate a fresh laptop with the same encrypted objects and no local settings.
        let storage = owner.storage().unwrap();
        storage
            .setting_set(RUNNERS, Catalog::default())
            .await
            .unwrap();
        storage
            .setting_set(format!("{RUNNERS}.published.{}", u.vault_id), Links::new())
            .await
            .unwrap();
        let imported = app.automation_runners().await.unwrap();
        assert_eq!(imported["runners"], json!([]));
        assert_eq!(
            imported["synced"],
            json!([{"name":"Linux","kind":"service_remote","host_id":host_id}])
        );
        assert!(!imported.to_string().contains(&identity_id));
        assert!(owner.automation.connections.lock().unwrap().is_empty());
    }

    #[test]
    fn only_a_name_and_ssh_binding_cross_devices() {
        let host = uuid::Uuid::new_v4().to_string();
        let profile = summary(
            "local-id",
            &json!({"version":1,"revision":1,"name":"Build · 12345678",
            "configuration":{"kind":"service_remote","host_id":host,"identity_id":"12345678-0000-4000-8000-000000000001",
            "agent_current":true,"agent_revision":"private"}}),
            false,
        );
        let link = Link::from_profile(&profile).unwrap();
        assert_eq!(
            serde_json::to_value(&link).unwrap(),
            json!({"name":"Build","host_id":host,"kind":"service_remote"})
        );
        let bad =
            json!([{"name":"Build","host_id":host,"kind":"remote","helper":{"python":"/tmp/run"}}]);
        assert!(decode(&format!("{PREFIX}{bad}")).is_err());
        let local = Links::from([link.clone()]);
        let other = Link {
            name: "Other".into(),
            ..link
        };
        let both = merge(Links::from([other.clone()]), &Links::new(), &local);
        assert_eq!(both.len(), 2);
        assert_eq!(merge(both, &local, &Links::new()), Links::from([other]));
        assert!(merge(Links::new(), &local, &local).is_empty());
    }
}
