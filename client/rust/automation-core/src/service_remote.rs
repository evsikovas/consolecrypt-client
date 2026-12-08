//! Fixed product service attach over an already verified dedicated SSH session.
//! Observed metadata is DATA, never enrollment or target/material authority.
use crate::{AutomationError, EnvironmentProbe, HelperPeer, Result, ServiceLocalNamespace};
use cc_crypto_core::{DevicePublicKeys, ServiceExecutionOrigin};
use cc_ssh_core::SshSession;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{sync::Arc, time::Duration};
use uuid::Uuid;
fn denied() -> AutomationError {
    AutomationError::Invalid("original service endpoint unavailable")
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ServiceRemoteConfig {
    pub identity_id: String,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ServiceState {
    Unbound,
    Pending,
    Enrolled,
    Restored,
}
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServicePeerObservation {
    pub version: u8,
    pub signing: String,
    pub recipient: String,
    pub persistent_namespace: ServiceLocalNamespace,
    pub service_state: ServiceState,
    pub environment_digest: String,
    pub helper_digest: String,
    pub original_origin: Option<ServiceExecutionOrigin>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Offer {
    signing: String,
    recipient: String,
    probe: Value,
    persistent_namespace: ServiceLocalNamespace,
    service_state: ServiceState,
}
fn key(raw: &str) -> Result<[u8; 32]> {
    let value: [u8; 32] = hex::decode(raw)
        .map_err(|_| denied())?
        .try_into()
        .map_err(|_| denied())?;
    if hex::encode(value) != raw {
        return Err(denied());
    }
    Ok(value)
}
impl ServiceRemoteConfig {
    pub fn identity(&self) -> Result<Uuid> {
        let id = Uuid::parse_str(&self.identity_id).map_err(|_| denied())?;
        if id.is_nil() || id.to_string() != self.identity_id {
            return Err(denied());
        }
        Ok(id)
    }
    pub fn command(&self) -> Result<String> {
        self.control_command("")
    }

    /// A physical run has its own identity, state and signed enrollment. The parent
    /// identity chooses the installed software and Unix account for the SSH relay.
    pub fn with_run_context(&self, run: Uuid) -> Result<ServiceRunRemote> {
        if run.get_version_num() != 7 || run == self.identity()? {
            return Err(denied());
        }
        Ok(ServiceRunRemote {
            parent: self.clone(),
            run,
        })
    }
    fn control_command(&self, mode: &'static str) -> Result<String> {
        self.routed_command(mode, None)
    }
    fn routed_command(&self, mode: &'static str, run: Option<Uuid>) -> Result<String> {
        let id = self.identity()?;
        // A root SSH login may relay to the installed service. Its interpreter
        // and relay must only ever start after switching to the service UID.
        let results = !mode.is_empty();
        let control = if results || run.is_some() {
            // Read the implementation pinned by this service identity. Its
            // original system-wide attach/stop relay can remain in use.
            "-c 'import runpy,sys; root=runpy.run_path(\"/opt/consolecrypt/deployment/service_control.py\")[\"_result_software\"](sys.argv[-1])[1]; runpy.run_path(str(root / \"service_control.py\"),run_name=\"__main__\")'"
        } else {
            "'/opt/consolecrypt/deployment/service_control.py'"
        };
        let scope = run
            .map(|id| format!("--run-context '{id}' "))
            .unwrap_or_default();
        let recap = if results {
            "export CC_SERVICE_RECAP=1 CC_SERVICE_HISTORY_TIME=1; "
        } else {
            ""
        };
        let transport = format!("{}\nrelay_pipes(sys.argv[1:])", crate::setup::SSH_IDENTITY)
            .replace('\'', "'\"'\"'");
        Ok(format!(
            concat!(
                "{recap}cc_uid=$(/usr/bin/id -u) || exit 77; set --; ",
                "if [ \"$cc_uid\" = 0 ] && /usr/bin/grep -qxF 'Environment=CC_RUNNER_MANAGED_STATE=1' ",
                "'/etc/systemd/system/consolecrypt-service@.service'; then ",
                "{select_python}\nset -- \"$cc_python\" -I -S -c '{transport}' /usr/bin/systemd-run ",
                "--quiet --collect --wait --pipe --service-type=exec ",
                "--property=DynamicUser=yes --property=User=cc-bg-runner --property=CapabilityBoundingSet= ",
                "--property=StateDirectory=cc-runner-{id} --property=StateDirectoryMode=0700 ",
                "--property=UMask=0077 --setenv=CC_RUNNER_MANAGED_STATE=1 {managed_recap}--; ",
                "elif [ \"$cc_uid\" = 0 ]; then ",
                "u=$(/usr/bin/id -u consolecrypt-service) && g=$(/usr/bin/id -g consolecrypt-service) || exit 77; ",
                "[ \"$u\" -gt 0 ] && [ \"$g\" -gt 0 ] || exit 77; ",
                "set -- /usr/bin/setpriv --reuid \"$u\" --regid \"$g\" --clear-groups ",
                "--inh-caps=-all --ambient-caps=-all --bounding-set=-all --no-new-privs --; fi; ",
                "exec \"$@\" '/opt/cc-runtime/bin/python' -I -B {control} {scope}{mode}'{id}'"
            ),
            recap = recap,
            select_python = include_str!("../../../../runner/setup/managed_python.sh"),
            transport = transport,
            managed_recap = if results {
                "--setenv=CC_SERVICE_RECAP=1 --setenv=CC_SERVICE_HISTORY_TIME=1 "
            } else {
                ""
            },
            control = control,
            mode = mode,
            scope = scope,
            id = id
        ))
    }
    /// Fixed one-shot observation works even after the original Node exited.
    /// It starts no Node/Helper and never opens an enrollment/recovery lane.
    pub async fn results(&self, session: &SshSession, body: Value) -> Result<Value> {
        self.routed_results(session, body, None).await
    }
    async fn routed_results(
        &self,
        session: &SshSession,
        body: Value,
        run: Option<Uuid>,
    ) -> Result<Value> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Reply {
            version: u8,
            r#type: String,
            request_id: String,
            result: Value,
            error: Option<Value>,
        }
        let delete = body.get("deleteOutput").is_some();
        let command = self.routed_command(
            if delete {
                "--delete-result "
            } else {
                "--results "
            },
            run,
        )?;
        let operation = if delete {
            "service_delete_result"
        } else {
            "service_results"
        };
        let request = Uuid::new_v4().to_string();
        let mut input = serde_json::to_vec(
            &json!({"version":1,"request_id":request,"operation":operation,"body":body}),
        )
        .map_err(|_| denied())?;
        if input.len() > 8191 {
            return Err(denied());
        }
        input.push(b'\n');
        let output = tokio::time::timeout(
            Duration::from_secs(30),
            session.exec_with_private_input(&command, &input, 65536),
        )
        .await
        .map_err(|_| AutomationError::Timeout)?
        .map_err(|_| denied())?;
        if output.exit_status != Some(0)
            || output.exit_signal.is_some()
            || !output.stderr.is_empty()
            || !output.stdout.ends_with(b"\n")
        {
            return Err(denied());
        }
        let value = crate::json::parse(&output.stdout)?;
        let reply: Reply = serde_json::from_value(value).map_err(|_| denied())?;
        if reply.version != 1
            || reply.r#type != "response"
            || reply.request_id != request
            || reply.error.is_some()
        {
            return Err(denied());
        }
        Ok(reply.result)
    }
    pub async fn connect(&self, session: &SshSession) -> Result<Arc<HelperPeer>> {
        Self::open_peer(session, self.command()?).await
    }
    async fn open_peer(session: &SshSession, command: String) -> Result<Arc<HelperPeer>> {
        let channel = tokio::time::timeout(Duration::from_secs(10), session.open_exec(&command))
            .await
            .map_err(|_| AutomationError::Timeout)?
            .map_err(|_| denied())?;
        let (read, write) = tokio::io::split(channel.into_stream());
        // Service owns capsule-only target channels; never attach a Native generic
        // TargetHandler or general Vault resolver to this process.
        Ok(HelperPeer::connect(read, write))
    }
    pub async fn observe(
        &self,
        peer: &Arc<HelperPeer>,
        raw_probe: Value,
    ) -> Result<ServicePeerObservation> {
        let expected = self.identity()?;
        let probe = EnvironmentProbe::parse(raw_probe.clone())?;
        if probe.system != "Linux"
            || !probe.non_root
            || probe.capabilities.get("service_local_executor_v1") != Some(&true)
        {
            return Err(denied());
        }
        probe.require_trusted_worker_bootstrap()?;
        let helper = raw_probe
            .get("helper_digest")
            .and_then(Value::as_str)
            .filter(|s| cc_models::automation::is_digest(s))
            .ok_or_else(denied)?
            .to_string();
        let raw = peer
            .request("service_offer", json!({}), Duration::from_secs(30))
            .await?;
        let offer: Offer = serde_json::from_value(raw).map_err(|_| denied())?;
        let public = DevicePublicKeys {
            signing: key(&offer.signing)?,
            encryption: key(&offer.recipient)?,
        };
        if offer.persistent_namespace.identity_id != expected {
            return Err(denied());
        }
        offer.persistent_namespace.validate_public(&public)?;
        let actual = EnvironmentProbe::parse(offer.probe.clone())?;
        if actual.environment_digest != probe.environment_digest
            || offer.probe.get("helper_digest").and_then(Value::as_str) != Some(helper.as_str())
        {
            return Err(denied());
        }
        let origin = match raw_probe.get("service_origin") {
            None | Some(Value::Null) => None,
            Some(value) => {
                let origin: ServiceExecutionOrigin =
                    serde_json::from_value(value.clone()).map_err(|_| denied())?;
                origin.validate().map_err(|_| denied())?;
                if origin.signer_key_sha256 != hex::encode(Sha256::digest(public.signing))
                    || origin.recipient_key_sha256 != hex::encode(Sha256::digest(public.encryption))
                    || origin.environment_digest != probe.environment_digest
                    || origin.helper_digest != helper
                {
                    return Err(denied());
                }
                Some(origin)
            }
        };
        if matches!(
            offer.service_state,
            ServiceState::Enrolled | ServiceState::Restored
        ) && origin.is_none()
        {
            return Err(denied());
        }
        Ok(ServicePeerObservation {
            version: 1,
            signing: offer.signing,
            recipient: offer.recipient,
            persistent_namespace: offer.persistent_namespace,
            service_state: offer.service_state,
            environment_digest: probe.environment_digest,
            helper_digest: helper,
            original_origin: origin,
        })
    }
}
#[derive(Clone, Debug)]
pub struct ServiceRunRemote {
    parent: ServiceRemoteConfig,
    run: Uuid,
}

impl ServiceRunRemote {
    pub async fn create(&self, session: &SshSession) -> Result<()> {
        let command = self
            .parent
            .routed_command("--create-run ", Some(self.run))?;
        let result = tokio::time::timeout(
            Duration::from_secs(30),
            session.exec_with_private_input(&command, &[], 256),
        )
        .await
        .map_err(|_| AutomationError::Timeout)?
        .map_err(|_| denied())?;
        if result.exit_status == Some(0)
            && result.exit_signal.is_none()
            && result.stderr.is_empty()
            && result.stdout == b"ready\n"
        {
            return Ok(());
        }
        Err(denied())
    }
    pub async fn connect(&self, session: &SshSession) -> Result<Arc<HelperPeer>> {
        ServiceRemoteConfig::open_peer(session, self.parent.routed_command("", Some(self.run))?)
            .await
    }
    pub async fn observe(
        &self,
        peer: &Arc<HelperPeer>,
        raw_probe: Value,
    ) -> Result<ServicePeerObservation> {
        ServiceRemoteConfig {
            identity_id: self.run.to_string(),
        }
        .observe(peer, raw_probe)
        .await
    }
    pub async fn results(&self, session: &SshSession, body: Value) -> Result<Value> {
        self.parent
            .routed_results(session, body, Some(self.run))
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn product_attach_has_only_fixed_paths_and_one_canonical_identity_reference() {
        let id = Uuid::new_v4();
        let config = ServiceRemoteConfig {
            identity_id: id.to_string(),
        };
        let command = config.command().unwrap();
        assert!(command.contains("/usr/bin/setpriv --reuid \"$u\" --regid \"$g\" --clear-groups"));
        assert!(command.ends_with(&format!(
            "'/opt/consolecrypt/deployment/service_control.py' '{id}'"
        )));
        assert!(
            config
                .control_command("--results ")
                .unwrap()
                .ends_with(&format!("--results '{id}'"))
        );
        for bad in [
            Uuid::nil().to_string(),
            "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA".into(),
            "$(touch BAD)".into(),
            "../x".into(),
        ] {
            assert!(ServiceRemoteConfig { identity_id: bad }.command().is_err());
        }
    }
    #[test]
    fn immediate_run_routes_observation_to_a_distinct_identity_under_the_original_installation() {
        let parent = Uuid::new_v4();
        let run = Uuid::parse_str("018f17c2-4521-7012-aec7-0c28afacc721").unwrap();
        let config = ServiceRemoteConfig {
            identity_id: parent.to_string(),
        };
        assert!(config.with_run_context(run).is_ok());
        assert!(config.with_run_context(Uuid::new_v4()).is_err());
        for mode in ["", "--results ", "--delete-result ", "--create-run "] {
            let command = config.routed_command(mode, Some(run)).unwrap();
            assert!(command.ends_with(&format!("--run-context '{run}' {mode}'{parent}'")));
            assert!(command.contains("[\"_result_software\"](sys.argv[-1])"));
        }
    }
    #[test]
    fn service_reference_has_no_free_url_or_command_fields() {
        let id = Uuid::new_v4();
        let raw = json!({"identity_id":id,"command":"custom"});
        assert!(serde_json::from_value::<ServiceRemoteConfig>(raw).is_err());
        assert!(
            serde_json::from_value::<ServiceRemoteConfig>(json!({"identity_id":true})).is_err()
        );
    }
}
