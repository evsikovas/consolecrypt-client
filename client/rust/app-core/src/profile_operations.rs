use crate::{AppError, AppResult};
use serde::{Deserialize, Serialize};

fn token(value: &str, max: usize, separators: &[u8]) -> bool {
    let bytes = value.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= max
        && bytes[0].is_ascii_alphanumeric()
        && bytes
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || separators.contains(b))
}

pub(crate) fn diagnostic_argument(operation: &str, target: &str) -> AppResult<()> {
    let valid = match operation {
        "resource_usage" | "host_info" | "uptime" | "disk_usage" | "docker_disk_usage" | "failed_services"
        | "list_containers" | "dangling_images" | "journal_disk_usage" => target.is_empty(),
        "service_status" | "service_logs" => {
            token(target, 255, b"_.@:-") && target.ends_with(".service")
        }
        "container_status" | "container_logs" => token(target, 128, b"_.-"),
        "script_info" | "read_file" | "file_info" => absolute_target(target),
        "list_files" => {
            let (path, extensions) = target.split_once('|').map_or((target, ""), |value| value);
            absolute_target(path)
                && !target.ends_with('|')
                && (extensions.is_empty() || extensions.split(',').count() <= 8)
                && extensions.split(',').all(|extension| {
                    extension.is_empty() && extensions.is_empty()
                        || !extension.is_empty()
                            && extension.len() <= 16
                            && extension.bytes().all(|byte| byte.is_ascii_alphanumeric())
                })
        }
        _ => false,
    };
    if valid {
        Ok(())
    } else {
        Err(AppError::invalid(
            "session_agent",
            "invalid_diagnostic_target",
        ))
    }
}

// Accept a fully qualified repository plus a content digest. An image tag
// can move between the owner's review and the actual pull.
fn pinned_image(image: &str) -> bool {
    let Some((repo, digest)) = image.split_once("@sha256:") else {
        return false;
    };
    if repo.len() > 255
        || digest.len() != 64
        || !digest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return false;
    }
    let Some((registry, path)) = repo.split_once('/') else {
        return false;
    };
    let (domain, port) = registry
        .split_once(':')
        .map_or((registry, None), |(d, p)| (d, Some(p)));
    if port.is_some_and(|p| {
        p.is_empty()
            || !p.bytes().all(|b| b.is_ascii_digit())
            || p.parse::<u16>().map_or(true, |v| v == 0)
    }) {
        return false;
    }
    if domain != "localhost" && !domain.contains('.') && port.is_none() {
        return false;
    }
    if repo.bytes().any(|b| b.is_ascii_uppercase()) {
        return false;
    }
    domain
        .split('.')
        .all(|s| token(s, 63, b"-") && !s.ends_with('-'))
        && path.split('/').all(|s| {
            token(s, 255, b"._-") && s.as_bytes().last().is_some_and(u8::is_ascii_alphanumeric)
        })
}

pub(crate) fn absolute_target(path: &str) -> bool {
    path.len() <= 4096
        && path.starts_with('/')
        && !path.bytes().any(|b| b == 0 || b < 32)
        && std::path::Path::new(path).components().all(|part| {
            matches!(part, std::path::Component::RootDir | std::path::Component::Normal(_))
        })
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(crate) struct FilePlan {
    pub path: String,
    pub content: String,
    pub mode: u16,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(crate) struct ScriptPlan {
    pub path: String,
    pub sha256: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(crate) struct ServicePlan {
    pub target: String,
}

pub(crate) fn valid_sha256(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "operation", rename_all = "snake_case", deny_unknown_fields)]
pub(crate) enum FileWorkflowStep {
    WriteFile {
        path: String,
        content: String,
        mode: u16,
    },
    AppendFile {
        path: String,
        content: String,
        sha256: String,
    },
    RunScript {
        path: String,
        sha256: String,
    },
    ReadFile {
        path: String,
    },
}

impl FileWorkflowStep {
    pub(crate) fn required_operation(&self) -> &'static str {
        match self {
            Self::WriteFile { .. } | Self::AppendFile { .. } => "write_file",
            Self::RunScript { .. } => "run_script",
            Self::ReadFile { .. } => "read_file",
        }
    }

    fn validate(&self) -> bool {
        let valid_content = |path: &str, content: &str| {
            absolute_target(path) && content.len() <= 64 * 1024 && !content.contains('\0')
        };
        match self {
            Self::WriteFile { path, content, mode } => {
                valid_content(path, content) && matches!(mode, 0o600 | 0o700)
            }
            Self::AppendFile { path, content: text, sha256 } => {
                valid_content(path, text) && valid_sha256(sha256)
            }
            Self::RunScript { path, sha256 } => absolute_target(path) && valid_sha256(sha256),
            Self::ReadFile { path } => absolute_target(path),
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(crate) struct FileWorkflowPlan {
    pub steps: Vec<FileWorkflowStep>,
}

impl FileWorkflowPlan {
    pub(crate) fn validate(&self) -> bool {
        !self.steps.is_empty()
            && self.steps.len() <= 8
            && self.steps.iter().any(|step| !matches!(step, FileWorkflowStep::ReadFile { .. }))
            && self.steps.iter().all(FileWorkflowStep::validate)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(crate) struct DeployPlan {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
    pub name: String,
    pub host_port: Option<u16>,
    pub container_port: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bind_address: Option<std::net::IpAddr>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub container_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub container_action: Option<ContainerAction>,
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ContainerAction {
    Rebind,
    Stop,
    Remove,
    StopRemove,
}

impl DeployPlan {
    pub(crate) fn operation(&self) -> &'static str {
        if self.container_action.is_some() {
            "manage_container"
        } else {
            "deploy_container"
        }
    }

    pub(crate) fn validate(&self) -> AppResult<()> {
        let ports = match (self.host_port, self.container_port) {
            (None, None) => {
                self.bind_address.is_none()
                    && self.container_action != Some(ContainerAction::Rebind)
            }
            (Some(h), Some(c)) => h > 0 && c > 0,
            _ => false,
        };
        let target = match (&self.image, &self.container_id, self.container_action) {
            (Some(image), None, None) => pinned_image(image),
            (None, Some(id), Some(action)) => {
                id.len() == 64
                    && id
                        .bytes()
                        .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
                    && if action == ContainerAction::Rebind {
                        self.bind_address.is_some()
                    } else {
                        self.host_port.is_none()
                    }
            }
            _ => false,
        };
        if target && token(&self.name, 128, b"_.-") && ports {
            Ok(())
        } else {
            Err(AppError::invalid(
                "session_agent",
                "invalid_deployment_plan",
            ))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn typed_diagnostics_reject_extra_switches_and_globs() {
        assert!(diagnostic_argument("service_status", "worker@blue.service").is_ok());
        assert!(diagnostic_argument("container_logs", "api-worker.1").is_ok());
        for v in [
            "--all.service",
            "*.service",
            "../../bad.service",
            "a b.service",
        ] {
            assert!(diagnostic_argument("service_status", v).is_err());
        }
        assert!(diagnostic_argument("failed_services", "foo").is_err());
        assert!(diagnostic_argument("list_files", "/root|sh,txt").is_ok());
        assert!(diagnostic_argument("list_files", "/var/log").is_ok());
        for target in ["root|sh", "/root|", "/root|sh,*.txt", "/root/../etc|sh", "/root|sh,txt,log,conf,yml,yaml,json,xml,pem"] {
            assert!(diagnostic_argument("list_files", target).is_err(), "{target}");
        }
    }
    #[test]
    fn deployment_is_pinned_and_has_paired_ports() {
        let digest = "a".repeat(64);
        let mut plan = DeployPlan {
            image: Some(format!("registry.example:5000/org/app@sha256:{digest}")),
            name: "app-1".into(),
            host_port: None,
            container_port: None,
            bind_address: None,
            container_id: None,
            container_action: None,
        };
        assert!(plan.validate().is_ok());
        plan.host_port = Some(8080);
        assert!(plan.validate().is_err());
        plan.container_port = Some(80);
        assert!(plan.validate().is_ok());
        for image in ["repo:latest", "x/y@sha256:abc", "https://abc/a", "-v"] {
            plan.image = Some(image.into());
            assert!(plan.validate().is_err());
        }
    }
}
