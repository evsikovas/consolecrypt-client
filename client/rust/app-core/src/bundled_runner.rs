use crate::error::{AppError, AppResult};
use cc_ssh_core::SshSession;
use serde::Deserialize;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, time::Duration};
use uuid::Uuid;

const CATALOG: &str = include_str!("../../../session-agent/bundle/services/catalog.json");
const INSTALLER: &[u8] = include_bytes!("../../../../runner/deployment/host_install.py");
const RECEIVER: &str = include_str!("runner_package_receiver.py");
#[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
const PACKAGES: &[(&str, &[u8])] = include!(concat!(env!("OUT_DIR"), "/service_packages.rs"));
#[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
const PACKAGES: &[(&str, &[u8])] = &[];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Target {
    system: String,
    arch: String,
    libc: String,
    min_glibc: String,
    min_systemd: u64,
    distribution: Option<String>,
    distribution_version: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Entry {
    sha256: String,
    manifest_sha256: String,
    target: Target,
    #[serde(default)]
    fallback: bool,
}

fn invalid(reason: &str) -> AppError {
    AppError::invalid("automation_runner", reason)
}

fn version(value: &str) -> Option<(u32, u32, u32)> {
    let mut parts = value.split('.');
    let major = parts.next()?.parse().ok()?;
    let minor = parts.next()?.parse().ok()?;
    let patch = parts.next().unwrap_or("0").parse().ok()?;
    parts.next().is_none().then_some((major, minor, patch))
}

fn compatible(target: &Target, host: &Value) -> bool {
    let libc = host["libc"].as_str().and_then(|v| v.split_once(' '));
    let Some((kind, actual)) = libc else {
        return false;
    };
    let (Some(actual), Some(minimum)) = (version(actual), version(&target.min_glibc)) else {
        return false;
    };
    host["system"] == target.system
        && host["machine"] == target.arch
        && target.libc == kind
        && actual >= minimum
        && host["systemd"].as_u64().unwrap_or(0) >= target.min_systemd
        && target
            .distribution
            .as_ref()
            .is_none_or(|name| host["distribution"] == *name)
        && target
            .distribution_version
            .as_ref()
            .is_none_or(|version| host["version"] == *version)
}

fn package(host: &Value) -> AppResult<Option<(Entry, &'static [u8])>> {
    let index: BTreeMap<String, Entry> =
        serde_json::from_str(CATALOG).map_err(|_| invalid("invalid_package"))?;
    let mut matched = index
        .into_iter()
        .filter(|(_, entry)| compatible(&entry.target, host))
        .collect::<Vec<_>>();
    // Recover an existing instance with its own immutable runtime. On fresh hosts
    // prefer the current platform package, then the portable GNU package.
    matched.sort_by_key(|(_, entry)| {
        (
            recoverable(host, entry).is_none(),
            entry.fallback,
            entry.target.distribution.is_none(),
        )
    });
    for (name, entry) in matched {
        if let Some((_, data)) = PACKAGES.iter().find(|(id, _)| *id == name) {
            return Ok(Some((entry, data)));
        }
    }
    Ok(None)
}

fn recoverable(host: &Value, entry: &Entry) -> Option<Uuid> {
    let [id] = host["instances"].as_array()?.as_slice() else {
        return None;
    };
    let id = id.as_str()?;
    if host["stopped_packages"][id] != entry.manifest_sha256 {
        return None;
    }
    Uuid::parse_str(id).ok().filter(|id| !id.is_nil())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn select_by_verified_platform_requirements() {
        let host = json!({"system":"Linux","machine":"x86_64","libc":"glibc 2.39",
                          "systemd":255,"distribution":"ubuntu","version":"24.04"});
        let (entry, _) = package(&host).unwrap().unwrap();
        assert_eq!(entry.target.distribution.as_deref(), Some("ubuntu"));
        let portable: Target = serde_json::from_value(json!({
            "system":"Linux","arch":"x86_64","libc":"glibc","minGlibc":"2.39","minSystemd":255
        }))
        .unwrap();
        let mut other = host.clone();
        other["distribution"] = "fedora".into();
        other["version"] = "44".into();
        assert!(compatible(&portable, &other));
        assert!(!compatible(&entry.target, &other));
        for (key, wrong) in [
            ("libc", json!("musl 1.2")),
            ("libc", json!("glibc 2.38")),
            ("machine", json!("aarch64")),
            ("systemd", json!(0)),
            ("system", json!("Darwin")),
        ] {
            let mut denied = other.clone();
            denied[key] = wrong;
            assert!(!compatible(&portable, &denied), "{key} accepted");
        }
        let mut debian = host;
        debian["distribution"] = "debian".into();
        debian["version"] = "13".into();
        debian["systemd"] = 257.into();
        assert!(package(&debian)
            .unwrap()
            .unwrap()
            .0
            .target
            .distribution
            .is_none());
        let id = Uuid::new_v4().to_string();
        let index: BTreeMap<String, Entry> = serde_json::from_str(CATALOG).unwrap();
        let classic = &index["debian13-x86_64"].manifest_sha256;
        debian["instances"] = json!([id]);
        debian["stopped_packages"] = json!({id:classic});
        assert_eq!(
            package(&debian).unwrap().unwrap().0.manifest_sha256,
            *classic
        );
    }
}

pub(super) async fn discover(ssh: &SshSession) -> AppResult<Value> {
    let mut host = crate::ssh_api::discover_runner_services(ssh).await?;
    let selected = package(&host)?;
    host["bundled_installer"] = selected.is_some().into();
    if let Some(identity) = selected.and_then(|(entry, _)| recoverable(&host, &entry)) {
        host["repair_instance"] = identity.to_string().into();
    }
    Ok(host)
}

pub(super) async fn install(
    ssh: &SshSession,
    allow_ubuntu_profile: bool,
    allow_linger: bool,
) -> AppResult<Value> {
    let host = discover(ssh).await?;
    let ids = host["instances"]
        .as_array()
        .ok_or_else(|| invalid("installation_failed"))?;
    let mut created = None;
    let repair = host["repair_instance"]
        .as_str()
        .and_then(|id| Uuid::parse_str(id).ok());
    if ids.is_empty() || repair.is_some() {
        let (entry, archive) =
            package(&host)?.ok_or_else(|| invalid("service_target_unsupported"))?;
        if archive.len() > 64 * 1024 * 1024
            || hex::encode(Sha256::digest(archive)) != entry.sha256
            || entry.manifest_sha256.len() != 64
            || !entry.manifest_sha256.bytes().all(|c| c.is_ascii_hexdigit())
        {
            return Err(invalid("invalid_package"));
        }
        let root = host["login_uid"]
            .as_u64()
            .ok_or_else(|| invalid("installation_failed"))?
            == 0;
        if !root {
            let auth = ssh.exec_bounded("/usr/bin/sudo -n -- /usr/bin/python3 -I -c 'import os; assert os.geteuid() == 0'",
                2048, tokio::time::sleep(Duration::from_secs(10))).await?;
            if auth.and_then(|out| out.exit_status) != Some(0) {
                return Err(invalid("service_admin_required"));
            }
        }
        let mut frame = Vec::with_capacity(4 + INSTALLER.len() + archive.len());
        frame.extend_from_slice(&(INSTALLER.len() as u32).to_be_bytes());
        frame.extend_from_slice(INSTALLER);
        frame.extend_from_slice(archive);
        let prefix = if root { "" } else { "/usr/bin/sudo -n -- " };
        let command = format!(
            "{prefix}/usr/bin/python3 -I -c '{}' {} {} {} {} {}",
            RECEIVER.replace('\'', "'\\''"),
            entry.sha256,
            hex::encode(Sha256::digest(INSTALLER)),
            entry.manifest_sha256,
            repair.unwrap_or_else(Uuid::new_v4),
            u8::from(allow_ubuntu_profile)
        );
        let out = ssh
            .exec_bounded_input(
                &command,
                &frame,
                32768,
                tokio::time::sleep(Duration::from_secs(1860)),
            )
            .await?
            .ok_or_else(|| invalid("service_install_timeout"))?;
        let result: Value =
            serde_json::from_slice(&out.stdout).map_err(|_| invalid("installation_failed"))?;
        if out.exit_status != Some(0) || result["version"] != 1 || result["ok"] != true {
            let reason = match result["error"].as_str() {
                Some("root_required" | "service_admin_required") => "service_admin_required",
                Some(
                    "incompatible_package"
                    | "unsupported_architecture"
                    | "unsupported_libc"
                    | "unsupported_systemd_version"
                    | "systemd_required",
                ) => "service_target_unsupported",
                Some("invalid_install_kit" | "invalid_package") => "invalid_package",
                Some("package_manager_failed" | "controller_package_required") => {
                    "system_package_install_failed"
                }
                Some("service_identity_conflict") => "runner_identity_conflict",
                Some(
                    reason @ ("service_install_busy"
                    | "service_install_failed"
                    | "service_not_ready"),
                ) => reason,
                Some(
                    reason @ ("environment_check_failed"
                    | "locked_packages_failed"
                    | "system_package_install_failed"
                    | "namespaces_apparmor"
                    | "apparmor_profile_conflict"
                    | "runner_systemd_required"),
                ) => reason,
                _ => "installation_failed",
            };
            return Err(invalid(reason));
        }
        created = Some(
            result["identityId"]
                .as_str()
                .and_then(|s| Uuid::parse_str(s).ok())
                .filter(|id| !id.is_nil())
                .ok_or_else(|| invalid("installation_failed"))?
                .to_string(),
        );
    }
    let session = crate::ssh_api::ensure_runner_sessions(ssh, allow_linger).await;
    let mut after = discover(ssh).await?;
    let instances = after["instances"]
        .as_array()
        .ok_or_else(|| invalid("installation_failed"))?;
    if instances.is_empty()
        || created.is_some_and(|id| !instances.iter().any(|entry| entry == id.as_str()))
    {
        return Err(invalid("installation_failed"));
    }
    if session.is_err() {
        after["session_setup_failed"] = true.into();
    }
    Ok(after)
}
