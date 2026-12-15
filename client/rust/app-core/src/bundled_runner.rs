use crate::error::{AppError, AppResult};
use cc_ssh_core::SshSession;
use serde::Deserialize;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, time::Duration};
use uuid::Uuid;

const CATALOG: &str = include_str!("../../../session-agent/bundle/services/catalog.json");
const INSTALLER: &[u8] = concat!(
    include_str!("../../../../runner/setup/system_packages.py"),
    "\n",
    include_str!("../../../../runner/deployment/host_install.py")
).as_bytes();
const RECEIVER: &str = include_str!("runner_package_receiver.py");
#[derive(Clone, Copy)]
enum Archive {
    #[cfg_attr(target_os = "macos", allow(dead_code))]
    Embedded(&'static [u8]),
    #[cfg(any(target_os = "macos", test))]
    #[cfg_attr(target_os = "macos", allow(dead_code))]
    Resource(&'static str),
}

impl Archive {
    async fn read(self) -> AppResult<std::borrow::Cow<'static, [u8]>> {
        match self {
            Self::Embedded(data) => Ok(std::borrow::Cow::Borrowed(data)),
            #[cfg(any(target_os = "macos", test))]
            Self::Resource(name) => {
                let exe = std::env::current_exe().map_err(|_| invalid("invalid_package"))?;
                let contents = exe.parent().and_then(|p| p.parent())
                    .ok_or_else(|| invalid("invalid_package"))?;
                read_resource(&contents.join("Resources/Runner").join(name))
                    .await
                    .map(std::borrow::Cow::Owned)
            }
        }
    }
}

#[cfg(any(target_os = "macos", test))]
async fn read_resource(path: &std::path::Path) -> AppResult<Vec<u8>> {
    use tokio::io::AsyncReadExt;
    const MAX: u64 = 64 * 1024 * 1024;
    let metadata = tokio::fs::symlink_metadata(path).await.map_err(|_| invalid("invalid_package"))?;
    if !metadata.is_file() || metadata.len() > MAX || metadata.len() == 0 {
        return Err(invalid("invalid_package"));
    }
    let file = tokio::fs::File::open(path).await.map_err(|_| invalid("invalid_package"))?;
    let mut data = Vec::with_capacity(metadata.len() as usize);
    file.take(MAX + 1).read_to_end(&mut data).await.map_err(|_| invalid("invalid_package"))?;
    if data.len() as u64 != metadata.len() {
        return Err(invalid("invalid_package"));
    }
    Ok(data)
}

#[cfg(any(target_os = "linux", target_os = "macos", target_os = "windows"))]
const PACKAGES: &[(&str, Archive)] = include!(concat!(env!("OUT_DIR"), "/service_packages.rs"));
#[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
const PACKAGES: &[(&str, Archive)] = &[];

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
    #[serde(default)]
    bootstrap_sha256: Option<String>,
    target: Target,
    #[serde(default)]
    fallback: bool,
    #[serde(skip)]
    previous_manifest: Option<&'static str>,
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
        && host["userspace_bits"].as_u64().unwrap_or(64) == 64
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

fn package(host: &Value) -> AppResult<Option<(Entry, Archive)>> {
    let index: BTreeMap<String, Entry> =
        serde_json::from_str(CATALOG).map_err(|_| invalid("invalid_package"))?;
    let mut matched = index
        .into_iter()
        .filter(|(_, entry)| compatible(&entry.target, host))
        .collect::<Vec<_>>();
    // Recover an existing instance with its own immutable runtime. On fresh hosts
    // prefer the current platform package, then the portable GNU package.
    matched.sort_by_key(|(name, entry)| {
        (
            recoverable(host, entry).is_none(),
            installed_instance(host, &entry.manifest_sha256).is_none(),
            previous_manifest(name).and_then(|pin| installed_instance(host, pin)).is_none(),
            entry.fallback,
            entry.target.distribution.is_none(),
            std::cmp::Reverse(entry.target.min_systemd),
        )
    });
    for (name, mut entry) in matched {
        if let Some((_, data)) = PACKAGES.iter().find(|(id, _)| *id == name) {
            entry.previous_manifest = previous_manifest(&name);
            return Ok(Some((entry, *data)));
        }
    }
    Ok(None)
}

// Released installation families can share a host architecture while pinning
// different /opt/cc-runtime or bootstrap bytes.
fn previous_manifest(package: &str) -> Option<&'static str> {
    Some(match package {
        "debian13-x86_64" => "4e9d416be58a8242ee994f2ab7dbc10c96340621de327d4438ea2113bdff9f39",
        "ubuntu24-x86_64" => "0ed7c433ffdd136044d95aa866a803102f7142895db83cc0b143f788c1f66835",
        "ubuntu24-aarch64" => "d5cfcbd49fff53bfed48dacbc974aab4ed9c1046b6bfd1a7d5a605361d341313",
        "gnu-x86_64" => "ffd761edfe6e27a4c7480c77305955618c788ccc17b67886a819ccc1bdde75a5",
        "gnu-legacy-x86_64" => "c6d7d1437230f8b862664740d72788d860620d003c5c101894e533ef31c5f59a",
        _ => return None,
    })
}

fn installed_instance(host: &Value, digest: &str) -> Option<Uuid> {
    host["installed_packages"].as_object()?.iter()
        .filter(|(_, manifest)| manifest.as_str() == Some(digest))
        .filter_map(|(id, _)| Uuid::parse_str(id).ok().filter(|u| !u.is_nil()))
        .next()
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
    fn update_keeps_the_discovered_identity_and_rejects_ambiguous_targets() {
        let id = Uuid::new_v4();
        let digest = "a".repeat(64);
        let mut host = json!({"agent_update_available":true, "instances":[id],
            "installed_packages":{id.to_string():digest}});
        assert_eq!(upgrade_target(&host).unwrap(), Some((id, digest.as_str())));
        host["installed_packages"][id.to_string()] = Value::Null;
        assert!(upgrade_target(&host).is_err());
        host["installed_packages"][id.to_string()] = json!(digest);
        host["instances"] = json!([id, Uuid::new_v4()]);
        assert!(upgrade_target(&host).is_err());
        host["agent_update_available"] = json!(false);
        assert!(upgrade_target(&host).unwrap().is_none());
    }

    #[test]
    fn legacy_gnu_kit_stays_pinned_after_a_host_upgrade() {
        let index: BTreeMap<String, Entry> = serde_json::from_str(CATALOG).unwrap();
        let legacy = &index["gnu-legacy-x86_64"].manifest_sha256;
        let mut host = json!({"system":"Linux","machine":"x86_64","libc":"glibc 2.28","systemd":239,
            "distribution":"centos","version":"8"});
        assert_eq!(&package(&host).unwrap().unwrap().0.manifest_sha256, legacy);
        host["systemd"] = json!(232);
        assert!(package(&host).unwrap().is_none());
        host["libc"] = json!("glibc 2.35");
        host["systemd"] = json!(249);
        assert_eq!(package(&host).unwrap().unwrap().0.manifest_sha256, index["gnu-compat-x86_64"].manifest_sha256);
        let id = Uuid::new_v4().to_string();
        host["installed_packages"] = json!({id:legacy});
        assert_eq!(&package(&host).unwrap().unwrap().0.manifest_sha256, legacy);
    }

    #[test]
    fn jammy_uses_the_compatible_kit_and_keeps_its_installed_identity_on_upgrade() {
        let index: BTreeMap<String, Entry> = serde_json::from_str(CATALOG).unwrap();
        let compat = &index["gnu-compat-x86_64"].manifest_sha256;
        let mut host = json!({"system":"Linux","machine":"x86_64","libc":"glibc 2.35",
            "systemd":249,"distribution":"ubuntu","version":"22.04"});
        assert_eq!(&package(&host).unwrap().unwrap().0.manifest_sha256, compat);
        host["libc"] = json!("glibc 2.33");
        assert_eq!(package(&host).unwrap().unwrap().0.manifest_sha256,
                   index["gnu-legacy-x86_64"].manifest_sha256);
        host["libc"] = json!("glibc 2.16");
        assert!(package(&host).unwrap().is_none());
        host["libc"] = json!("glibc 2.39");
        host["systemd"] = json!(255);
        host["version"] = json!("24.04");
        let id = Uuid::new_v4().to_string();
        host["installed_packages"] = json!({id:compat});
        assert_eq!(&package(&host).unwrap().unwrap().0.manifest_sha256, compat);
    }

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
        debian["stopped_packages"] = json!({id.clone():classic});
        assert_eq!(
            package(&debian).unwrap().unwrap().0.manifest_sha256,
            *classic
        );
        debian["stopped_packages"] = json!({});
        debian["installed_packages"] = json!({id:previous_manifest("debian13-x86_64")});
        assert_eq!(package(&debian).unwrap().unwrap().0.manifest_sha256, *classic);
        let current = Uuid::new_v4().to_string();
        let portable = &index["gnu-x86_64"].manifest_sha256;
        debian["installed_packages"][&current] = json!(portable);
        assert_eq!(package(&debian).unwrap().unwrap().0.manifest_sha256, *portable);
        assert_eq!(installed_instance(&debian, portable).unwrap().to_string(), current);
    }

    #[test]
    fn minimal_platform_report_handles_rolling_releases_and_old_systems() {
        let arch = minimal_host("Linux\nx86_64\n64\nglibc 2.44\n258\n0\narch\n\npacman\ndefault\n").unwrap();
        assert_eq!(arch["version"], "");
        assert_eq!(arch["packages"], "pacman");
        assert_eq!(arch["bootstrap_python"], true);
        let centos = minimal_host("Linux\nx86_64\n64\nglibc 2.17\n219\n0\ncentos\n7\nyum\ndisabled\n").unwrap();
        assert_eq!(centos["systemd"], 219);
        assert_eq!(centos["user_namespaces_disabled"], true);
        assert!(minimal_host("Linux\nx86_64\n").is_none());
    }

    #[tokio::test]
    async fn runner_resource_is_bounded_and_matches_the_catalog() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../session-agent/bundle/services");
        let index: BTreeMap<String, Entry> = serde_json::from_str(CATALOG).unwrap();
        for (id, entry) in index {
            let bytes = read_resource(&root.join(format!("{id}.tgz"))).await.unwrap();
            assert_eq!(hex::encode(Sha256::digest(&bytes)), entry.sha256);
        }
        assert!(Archive::Resource("missing.tgz").read().await.is_err());
        let file = tempfile::NamedTempFile::new().unwrap();
        assert!(read_resource(file.path()).await.is_err());
        file.as_file().set_len(64 * 1024 * 1024 + 1).unwrap();
        assert!(read_resource(file.path()).await.is_err());
    }

    #[test]
    fn select_pi_package_by_userspace_architecture_and_abi() {
        let pi = json!({"system":"Linux", "machine":"aarch64", "userspace_bits":64,
                        "libc":"glibc 2.41", "systemd":257, "distribution":"debian", "version":"13"});
        let (entry, _) = package(&pi).unwrap().unwrap();
        assert_eq!(entry.target.arch, "aarch64");
        assert!(entry.target.distribution.is_none());
        let jammy = json!({"system":"Linux", "machine":"aarch64", "userspace_bits":64,
                           "libc":"glibc 2.35", "systemd":249, "distribution":"ubuntu", "version":"22.04"});
        let compat = package(&jammy).unwrap().unwrap().0;
        assert!(compat.fallback);
        assert_eq!(compat.target.min_glibc, "2.30");
        for (field, value) in [("machine", json!("armv7l")), ("userspace_bits", json!(32)),
                               ("libc", json!("glibc 2.29")), ("systemd", json!(248))] {
            let mut unsupported = pi.clone();
            unsupported[field] = value;
            assert!(package(&unsupported).unwrap().is_none(), "{field}");
        }
    }
    #[test]
    fn any_active_older_manifest_offers_the_current_package() {
        let id = Uuid::new_v4().to_string();
        let host = json!({"system":"Linux","machine":"x86_64","libc":"glibc 2.39",
            "systemd":255,"distribution":"ubuntu","version":"24.04","instances":[id.clone()],
            "installed_packages":{id.clone():"0".repeat(64)},"stopped_packages":{}});
        let report = discover_with_catalog(host.clone()).unwrap();
        assert_eq!(report["agent_update_available"], true);
        assert!(report.get("current_instance").is_none());
        let mut current = host;
        let selected = package(&current).unwrap().unwrap().0.manifest_sha256;
        current["installed_packages"][&id] = json!(selected);
        let report = discover_with_catalog(current).unwrap();
        assert_eq!(report["current_instance"], id);
        assert_ne!(report["agent_update_available"], true);
    }
}

pub(super) async fn discover(ssh: &SshSession) -> AppResult<Value> {
    let host = match crate::ssh_api::discover_runner_services(ssh).await {
        Ok(report) => report,
        Err(AppError::InvalidInput { field, reason })
            if field == "session_agent" && reason == "service_catalog_unreadable" =>
        {
            return Err(invalid("service_catalog_unreadable"));
        }
        Err(error @ AppError::InvalidInput { .. })
            if matches!(&error, AppError::InvalidInput { field, reason } if field == "session_agent" &&
                matches!(reason.as_str(), "python_required" | "host_probe_failed")) =>
        {
            let facts = ssh.exec_bounded_input("/bin/sh -s", include_bytes!("runner_platform_probe.sh"), 4096,
                tokio::time::sleep(Duration::from_secs(10))).await?;
            let report = facts.filter(|out| out.exit_status == Some(0))
                .and_then(|out| minimal_host(std::str::from_utf8(&out.stdout).ok()?));
            report.ok_or(error)?
        }
        Err(error) => return Err(error),
    };
    let mut host = discover_with_catalog(host)?;
    host["installed_versions"] = installed_versions(ssh, &host).await;
    Ok(host)
}

async fn installed_versions(ssh: &SshSession, host: &Value) -> Value {
    let mut result = serde_json::Map::new();
    let Some(packages) = host["installed_packages"].as_object() else {
        return Value::Object(result);
    };
    for (id, digest) in packages.iter().take(32) {
        let Some(digest) = digest.as_str().filter(|value| {
            value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
        }) else {
            continue;
        };
        let script = r#"import json,sys
m=json.load(open(sys.argv[1],encoding='utf-8'))
print(json.dumps({'nativeVersion':m['nativeVersion'],'sourceRevision':m['sourceRevision'],'manifestSha256':sys.argv[2]},separators=(',',':')))"#;
        let command = format!(
            "/usr/bin/python3 -I -c '{}' /opt/consolecrypt/service-bundles/{digest}/bundle.json {digest}",
            script.replace('\'', "'\\''")
        );
        let output = ssh
            .exec_bounded(&command, 2048, tokio::time::sleep(Duration::from_secs(5)))
            .await;
        let version = output
            .ok()
            .flatten()
            .filter(|out| out.exit_status == Some(0))
            .and_then(|out| serde_json::from_slice::<Value>(&out.stdout).ok())
            .filter(|value| {
                value["nativeVersion"].as_str().is_some_and(|v| !v.is_empty() && v.len() <= 32)
                    && value["sourceRevision"].as_str().is_some_and(|r| {
                        matches!(r.len(), 40 | 64) && r.bytes().all(|b| b.is_ascii_hexdigit())
                    })
            });
        if let Some(version) = version {
            result.insert(id.clone(), version);
        }
    }
    Value::Object(result)
}

fn discover_with_catalog(mut host: Value) -> AppResult<Value> {
    let selected = package(&host)?;
    host["bundled_installer"] = selected.is_some().into();
    if let Some((entry, _)) = selected {
        if let Some(identity) = recoverable(&host, &entry) {
            host["repair_instance"] = identity.to_string().into();
        }
        if let Some(identity) = installed_instance(&host, &entry.manifest_sha256) {
            host["current_instance"] = identity.to_string().into();
        } else if host["instances"].as_array().is_some_and(|instances| !instances.is_empty()) {
            host["agent_update_available"] = true.into();
        }
    }
    Ok(host)
}

fn minimal_host(facts: &str) -> Option<Value> {
    let fields = facts.strip_suffix('\n')?.split('\n').collect::<Vec<_>>();
    let [system, machine, bits, libc, manager, uid, distro, release, packages, userns] = fields.as_slice() else {
        return None;
    };
    Some(serde_json::json!({"system":system, "machine":machine, "userspace_bits":bits.parse::<u32>().ok()?,
        "libc":libc, "systemd":manager.parse::<u32>().ok()?, "login_uid":uid.parse::<u32>().ok()?,
        "distribution":distro,"version":release, "instances":[], "installed_packages":{}, "stopped_packages":{},
        "bootstrap_python":true, "packages":packages, "user_namespaces_disabled":*userns == "disabled", "session_policy":"python_required"}))
}

async fn diagnose_service_runtime(
    ssh: &SshSession,
    manifest: &str,
    root: bool,
) -> Option<&'static str> {
    if manifest.len() != 64 || !manifest.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return None;
    }
    let script = r#"import importlib,json,platform,sys
from pathlib import Path
root=Path(sys.argv[1]);sys.path.insert(0,str(root/"runner"))
runtime=importlib.import_module("consolecrypt_runner.probe")
actual=runtime.probe();expected=json.loads((root/"bundle.json").read_text())["runtime"]
for observed,expected_name,label in [("helper_digest","helperDigest","helper_digest"),("dependency_files_digest","dependencyFilesDigest","dependency_files_digest"),("dependency_lock","dependencyLock","dependency_lock"),("environment_digest","environmentDigest","environment_digest")]:
 if actual[observed]!=expected[expected_name]:
  if label=="environment_digest":
   lock_path=Path(runtime.__file__).resolve().parent/"environments"/f"{sys.platform}-{platform.machine()}-py{sys.version_info.major}{sys.version_info.minor}.json"
   lock=json.loads(lock_path.read_text()) if lock_path.is_file() else None
   if lock is None or actual["python"].rsplit(".",1)[0]!=lock["python"]:label="environment_python"
   elif actual["installed"]!=lock["packages"]:label="environment_packages"
   elif any(not item["compatible"] for item in actual["packages"].values()):label="environment_package_versions"
  print(label);break
else:print("runtime_ok")"#.replace('\'', "'\\''");
    let prefix = if root { "" } else { "/usr/bin/sudo -n -- " };
    let command = format!(
        "{prefix}/opt/cc-runtime/bin/python -I -B -c '{script}' /opt/consolecrypt/service-bundles/{manifest}"
    );
    let output = ssh
        .exec_bounded(&command, 2048, tokio::time::sleep(Duration::from_secs(30)))
        .await
        .ok()??;
    if output.exit_status != Some(0) {
        return None;
    }
    match std::str::from_utf8(&output.stdout).ok()?.trim() {
        "helper_digest" => Some("helper_digest"),
        "dependency_files_digest" => Some("dependency_files_digest"),
        "dependency_lock" => Some("dependency_lock"),
        "environment_digest" => Some("environment_digest"),
        "environment_python" => Some("environment_python"),
        "environment_packages" => Some("environment_packages"),
        "environment_package_versions" => Some("environment_package_versions"),
        "runtime_ok" => Some("runtime_ok"),
        _ => None,
    }
}

async fn execute_package(
    ssh: &SshSession,
    host: &Value,
    entry: &Entry,
    archive: Archive,
    identity: Uuid,
    allow_ubuntu_profile: bool,
    maintenance: Option<(&str, &str)>,
    output: Option<super::SetupOutput>,
) -> AppResult<Value> {
    let removing = matches!(maintenance, Some(("remove", _)));
    let data = archive.read().await?;
    let archive: &[u8] = data.as_ref();
    if archive.len() > 64 * 1024 * 1024
        || hex::encode(Sha256::digest(archive)) != entry.sha256
        || entry.manifest_sha256.len() != 64
        || !entry.manifest_sha256.bytes().all(|c| c.is_ascii_hexdigit())
        || maintenance.is_some_and(|(action, digest)| {
            !matches!(action, "remove" | "update") || digest.len() != 64 || !digest.bytes().all(|c| c.is_ascii_hexdigit())
        })
    {
        return Err(invalid("invalid_package"));
    }
    let root = host["login_uid"]
        .as_u64()
        .ok_or_else(|| invalid("installation_failed"))?
        == 0;
    if !root {
        let check = if entry.bootstrap_sha256.is_some() {
            "/usr/bin/sudo -n -- /bin/sh -c 'test \"$(/usr/bin/id -u)\" = 0'"
        } else {
            "/usr/bin/sudo -n -- /usr/bin/python3 -I -c 'import os; assert os.geteuid() == 0'"
        };
        let auth = ssh
            .exec_bounded(check, 2048, tokio::time::sleep(Duration::from_secs(10)))
            .await?;
        if auth.and_then(|out| out.exit_status) != Some(0) {
            return Err(invalid("service_admin_required"));
        }
    }
    let mut frame = Vec::with_capacity(4 + INSTALLER.len() + archive.len());
    frame.extend_from_slice(&(INSTALLER.len() as u32).to_be_bytes());
    frame.extend_from_slice(INSTALLER);
    frame.extend_from_slice(archive);
    let prefix = if root { "" } else { "/usr/bin/sudo -n -- " };
    let receiver = RECEIVER.replace('\'', "'\\''");
    let launcher = if let Some(digest) = entry.bootstrap_sha256.as_deref() {
        if digest.len() != 64 || !digest.bytes().all(|c| c.is_ascii_hexdigit()) {
            return Err(invalid("invalid_package"));
        }
        let script = include_str!("runner_python_bootstrap.sh").replace('\'', "'\\''");
        format!(
            "/bin/sh -c '{script}' cc-bootstrap {} {} {digest} '{receiver}'",
            frame.len(),
            INSTALLER.len() + 5
        )
    } else {
        format!("/usr/bin/python3 -I -c '{receiver}'")
    };
    let mut command = format!(
        "{prefix}{launcher} {} {} {} {} {}",
        entry.sha256,
        hex::encode(Sha256::digest(INSTALLER)),
        entry.manifest_sha256,
        identity,
        u8::from(allow_ubuntu_profile)
    );
    if let Some((action, manifest)) = maintenance {
        command.push_str(&format!(" {action} {manifest}"));
    }
    let out = if let Some(output) = output {
        ssh.exec_bounded_input_streaming(
            &command,
            &frame,
            32768,
            tokio::time::sleep(Duration::from_secs(if removing { 600 } else { 3660 })),
            |data| output.push(data),
        )
        .await?
    } else {
        ssh.exec_bounded_input(
            &command,
            &frame,
            32768,
            tokio::time::sleep(Duration::from_secs(if removing { 600 } else { 3660 })),
        )
        .await?
    }
    .ok_or_else(|| invalid(if removing { "service_remove_timeout" } else { "service_install_timeout" }))?;
    let result: Value = serde_json::from_slice(&out.stdout)
        .map_err(|_| invalid(if removing { "service_remove_failed" } else { "installation_failed" }))?;
    if out.exit_status != Some(0) || result["version"] != 1 || result["ok"] != true {
        let operation_error = if removing { "service_remove_failed" } else { "service_install_failed" };
        if result["error"] == operation_error {
            let preflight = if removing {
                None
            } else {
                diagnose_service_runtime(ssh, &entry.manifest_sha256, root).await
            };
            let task = result["debug"]["task"].as_str().filter(|task| {
                !task.is_empty() && task.len() <= 160 && task.bytes().all(|byte| {
                    byte.is_ascii_alphanumeric()
                        || matches!(byte, b' ' | b'_' | b'.' | b':' | b'/' | b'@' | b'+' | b'-')
                })
            });
            let exit_code = result["debug"]["exitCode"]
                .as_i64()
                .filter(|code| (1..=255).contains(code));
            if let (Some(task), Some(exit_code)) = (task, exit_code) {
                let detail = preflight.map(|value| format!("; preflight={value}")).unwrap_or_default();
                return Err(invalid(&format!(
                    "{operation_error}; task={task}; rc={exit_code}{detail}"
                )));
            }
            if let Some(preflight) = preflight {
                return Err(invalid(&format!("{operation_error}; preflight={preflight}")));
            }
            return Err(invalid(operation_error));
        }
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
            Some("service_identity_conflict") => "service_identity_conflict",
            Some("service_install_timeout") if removing => "service_remove_timeout",
            Some(
                reason @ ("service_install_busy"
                | "service_install_failed"
                | "service_install_timeout"
                | "service_not_ready"),
            ) => reason,
            Some(
                reason @ ("environment_check_failed"
                | "locked_packages_failed"
                | "system_package_install_failed"
                | "service_user_namespaces_disabled"
                | "namespaces_apparmor"
                | "apparmor_profile_conflict"
                | "runner_systemd_required"),
            ) => reason,
            _ if removing => "service_remove_failed",
            _ => "installation_failed",
        };
        return Err(invalid(reason));
    }
    Ok(result)
}

pub(super) async fn remove(
    ssh: &SshSession,
    identity: Uuid,
    output: Option<super::SetupOutput>,
) -> AppResult<()> {
    let host = discover_with_catalog(crate::ssh_api::discover_runner_services(ssh).await?)?;
    let id = identity.to_string();
    let present = host["instances"]
        .as_array()
        .ok_or_else(|| invalid("installation_failed"))?
        .iter()
        .any(|value| value.as_str() == Some(id.as_str()));
    let Some(installed) = host["installed_packages"][&id]
        .as_str()
        .filter(|digest| digest.len() == 64 && digest.bytes().all(|c| c.is_ascii_hexdigit()))
    else {
        return if present { Err(invalid("runner_identity_conflict")) } else { Ok(()) };
    };
    if !present {
        return Ok(());
    }
    let installed = installed.to_owned();
    let (entry, archive) = package(&host)?.ok_or_else(|| invalid("service_target_unsupported"))?;
    let result = match execute_package(
        ssh,
        &host,
        &entry,
        archive,
        identity,
        false,
        Some(("remove", &installed)),
        output,
    )
    .await
    {
        Ok(result) => result,
        Err(error) => {
            let after = discover_with_catalog(crate::ssh_api::discover_runner_services(ssh).await?)?;
            let present = after["instances"]
                .as_array()
                .ok_or_else(|| invalid("service_remove_failed"))?
                .iter()
                .any(|value| value.as_str() == Some(id.as_str()));
            return if present { Err(error) } else { Ok(()) };
        }
    };
    if result["identityId"].as_str() != Some(id.as_str()) || result["state"] != "removed" {
        return Err(invalid("service_remove_failed"));
    }
    let after = discover_with_catalog(crate::ssh_api::discover_runner_services(ssh).await?)?;
    if after["instances"]
        .as_array()
        .ok_or_else(|| invalid("service_remove_failed"))?
        .iter()
        .any(|value| value.as_str() == Some(id.as_str()))
    {
        return Err(invalid("service_remove_failed"));
    }
    Ok(())
}

// Only an explicit delete may remove an instance or its state. A package
// update must compare the original pointer and keep the same identity.
fn upgrade_target(host: &Value) -> AppResult<Option<(Uuid, &str)>> {
    if host["agent_update_available"] != true {
        return Ok(None);
    }
    let conflict = || invalid("service_identity_conflict");
    let [id] = host["instances"].as_array().ok_or_else(conflict)?.as_slice() else {
        return Err(conflict());
    };
    let id = id.as_str().ok_or_else(conflict)?;
    let identity = Uuid::parse_str(id).ok().filter(|u| !u.is_nil() && u.to_string() == id)
        .ok_or_else(conflict)?;
    let digest = host["installed_packages"][id].as_str().filter(|s| {
        s.len() == 64 && s.bytes().all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
    }).ok_or_else(conflict)?;
    Ok(Some((identity, digest)))
}

pub(super) async fn install(
    ssh: &SshSession,
    allow_ubuntu_profile: bool,
    allow_linger: bool,
    output: Option<super::SetupOutput>,
) -> AppResult<Value> {
    let mut host = discover(ssh).await?;
    if host["user_namespaces_disabled"] == true {
        return Err(invalid("service_user_namespaces_disabled"));
    }
    let mut bundled_bootstrap = None;
    if host["bootstrap_python"] == true {
        let (entry, _) = package(&host)?.ok_or_else(|| invalid("service_target_unsupported"))?;
        bundled_bootstrap = entry.bootstrap_sha256;
    }
    if host["bootstrap_python"] == true && bundled_bootstrap.is_none() {
        let package_command = match host["packages"].as_str() {
            Some("pacman") => "/usr/bin/pacman -S --needed --noconfirm python",
            Some("apt-get") => "/usr/bin/apt-get -y install python3",
            Some("dnf") => "/usr/bin/dnf -y --setopt=gpgcheck=1 install python3",
            Some("yum") => "/usr/bin/yum -y --setopt=gpgcheck=1 install python3",
            _ => return Err(invalid("python_required")),
        };
        let admin = if host["login_uid"] == 0 { "" } else { "/usr/bin/sudo -n -- " };
        let out = ssh.exec_bounded(&format!("{admin}{package_command} >/dev/null"), 2048,
            tokio::time::sleep(Duration::from_secs(600))).await?;
        if out.and_then(|out| out.exit_status) != Some(0) {
            return Err(invalid("system_package_install_failed"));
        }
        // A probe performed without Python cannot inspect existing saved IDs.
        // Re-read the real installation before selecting a package or changing a service.
        host = crate::ssh_api::discover_runner_services(ssh).await?;
        host = discover_with_catalog(host)?;
    }
    let upgrade = upgrade_target(&host)?;
    let ids = host["instances"]
        .as_array()
        .ok_or_else(|| invalid("installation_failed"))?;
    let mut created = None;
    let repair = host["repair_instance"]
        .as_str()
        .and_then(|id| Uuid::parse_str(id).ok());
    if ids.is_empty() || repair.is_some() || host["agent_update_available"] == true {
        let (entry, archive) =
            package(&host)?.ok_or_else(|| invalid("service_target_unsupported"))?;
        let result = execute_package(
            ssh,
            &host,
            &entry,
            archive,
            repair.or_else(|| upgrade.map(|(id, _)| id)).unwrap_or_else(Uuid::new_v4),
            allow_ubuntu_profile,
            upgrade.map(|(_, digest)| ("update", digest)),
            output.clone(),
        )
        .await?;
        created = Some(
            result["identityId"]
                .as_str()
                .and_then(|s| Uuid::parse_str(s).ok())
                .filter(|id| !id.is_nil())
                .ok_or_else(|| invalid("installation_failed"))?
                .to_string(),
        );
    }
    let current_identity = created.clone().or_else(|| {
        host["current_instance"]
            .as_str()
            .and_then(|id| Uuid::parse_str(id).ok())
            .map(|id| id.to_string())
    });
    let session = crate::ssh_api::ensure_runner_sessions(ssh, allow_linger).await;
    let mut after = discover(ssh).await?;
    let instances = after["instances"]
        .as_array()
        .ok_or_else(|| invalid("installation_failed"))?;
    if instances.is_empty()
        || created.as_ref().is_some_and(|id| !instances.iter().any(|entry| entry == id.as_str()))
    {
        return Err(invalid("installation_failed"));
    }
    if let Some((id, _)) = upgrade {
        if created.as_deref() != Some(id.to_string().as_str())
            || after["current_instance"] != id.to_string() || after["repair_instance"].is_string()
        {
            return Err(invalid("service_not_ready"));
        }
    }
    if session.is_err() {
        after["session_setup_failed"] = true.into();
    }
    if let Some(id) = current_identity {
        after["current_instance"] = id.into();
    }
    Ok(after)
}
