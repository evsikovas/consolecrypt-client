use crate::{CliError, R};
use cc_app_core::task_profiles;
use clap::{Subcommand, ValueEnum};
use serde_json::{json, Value};

#[derive(Clone, Copy, PartialEq, Eq, Debug, ValueEnum, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ContainerAction {
    Rebind,
    Stop,
    Remove,
    StopRemove,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, ValueEnum, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum MaintenanceAction {
    RemoveImage,
    RotateLogs,
}

#[derive(Subcommand, Debug)]
pub enum Access {
    /// List this temporary profile's public ID, hosts, operations and expiry.
    Info,
    /// Prepare a container deployment for the host owner to review.
    PlanDeploy {
        #[arg(long = "scope", id = "access_scope")]
        profile: String,
        #[arg(long)]
        host: String,
        /// Docker Hub name/tag or a fully qualified repository pinned by SHA-256.
        #[arg(long)]
        image: String,
        #[arg(long)]
        name: String,
        /// TCP port on the Docker host. Pair with --container-port.
        #[arg(long, requires = "container_port", value_parser = clap::value_parser!(u16).range(1..))]
        host_port: Option<u16>,
        #[arg(long, requires = "host_port", value_parser = clap::value_parser!(u16).range(1..))]
        container_port: Option<u16>,
        /// Host IP to publish on, e.g. 0.0.0.0 for all IPv4 interfaces. Defaults to 127.0.0.1.
        #[arg(long, requires = "host_port")]
        bind_address: Option<std::net::IpAddr>,
        #[arg(long)]
        id: Option<String>,
    },
    /// Review a change to an existing container by its full inspected ID.
    PlanContainer {
        #[arg(long = "scope", id = "access_scope")]
        profile: String,
        #[arg(long)]
        host: String,
        #[arg(long)]
        name: String,
        #[arg(long)]
        container_id: String,
        #[arg(long, value_enum)]
        action: ContainerAction,
        /// Required for rebind. Use 0.0.0.0 for all IPv4 interfaces.
        #[arg(long, requires_all = ["host_port", "container_port"])]
        bind_address: Option<std::net::IpAddr>,
        #[arg(long, requires = "bind_address", value_parser = clap::value_parser!(u16).range(1..))]
        host_port: Option<u16>,
        #[arg(long, requires = "bind_address", value_parser = clap::value_parser!(u16).range(1..))]
        container_port: Option<u16>,
        #[arg(long)]
        id: Option<String>,
    },
    /// Review removal of one dangling image or rotation under the server's logrotate policy.
    PlanMaintenance {
        #[arg(long = "scope", id = "access_scope")]
        profile: String,
        #[arg(long)]
        host: String,
        #[arg(long, value_enum)]
        action: MaintenanceAction,
        #[arg(long)]
        image_id: Option<String>,
        #[arg(long)]
        id: Option<String>,
    },
    /// Run an operation on selected hosts in the current access profile.
    Run {
        #[arg(long = "scope", id = "access_scope")]
        profile: String,
        operation: String,
        #[arg(long, required_unless_present = "all", conflicts_with = "all")]
        host: Vec<String>,
        #[arg(long)]
        all: bool,
        /// Pass an existing request ID for a safe retry.
        #[arg(long)]
        id: Option<String>,
        /// Service unit or container name for status and logs.
        #[arg(long, default_value = "")]
        target: String,
        /// Text for save_note only. Do not include secrets.
        #[arg(long, default_value = "")]
        note: String,
    },
    /// Read the per-host results of a run made with this profile.
    Result {
        #[arg(long = "scope", id = "access_scope")]
        profile: String,
        id: String,
        #[arg(long, required_unless_present = "all", conflicts_with = "all")]
        host: Vec<String>,
        #[arg(long)]
        all: bool,
    },
}

pub async fn run(command: &Access, dir: Option<&str>) -> R<i32> {
    let (expected, selected, all, id, op) = match command {
        Access::Info => {
            let value = task_profiles::Client::open(dir, None)
                .await?
                .request(json!({"action":"info"}))
                .await?;
            println!("{value}");
            return Ok(i32::from(value.get("error").is_some()));
        }
        Access::PlanMaintenance {
            profile,
            host,
            action,
            image_id,
            id,
        } => {
            if (*action == MaintenanceAction::RemoveImage) != image_id.is_some() {
                return Err(CliError::Usage(
                    "Supply --image-id only for remove-image".into(),
                ));
            }
            let plan = json!({"maintenance_action":action, "image_id":image_id});
            return submit_plan(dir, profile, host, id.as_deref(), plan, None).await;
        }
        Access::PlanDeploy {
            profile,
            host,
            image,
            name,
            host_port,
            container_port,
            bind_address,
            id,
        } => {
            let mut plan =
                json!({"name":name, "host_port":host_port, "container_port":container_port});
            if let Some(ip) = bind_address {
                plan["bind_address"] = json!(ip);
            }
            return submit_plan(dir, profile, host, id.as_deref(), plan, Some(image)).await;
        }
        Access::PlanContainer {
            profile,
            host,
            name,
            container_id,
            action,
            bind_address,
            host_port,
            container_port,
            id,
        } => {
            if container_id.len() != 64
                || !container_id
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            {
                return Err(CliError::Usage(
                    "Use the full ID from container_status".into(),
                ));
            }
            if (*action == ContainerAction::Rebind) != bind_address.is_some() {
                return Err(CliError::Usage(
                    "Supply --bind-address, --host-port and --container-port only for rebind"
                        .into(),
                ));
            }
            let mut plan = json!({"name":name, "container_id":container_id, "container_action":action, "host_port":host_port, "container_port":container_port});
            if let Some(ip) = bind_address {
                plan["bind_address"] = json!(ip);
            }
            return submit_plan(dir, profile, host, id.as_deref(), plan, None).await;
        }
        Access::Run {
            profile,
            operation,
            host,
            all,
            id,
            note,
            target,
        } => (
            profile,
            host,
            *all,
            id.clone().unwrap_or_else(task_profiles::new_run_id),
            Some((operation, note, target)),
        ),
        Access::Result {
            profile,
            id,
            host,
            all,
        } => (profile, host, *all, id.clone(), None),
    };
    if !cc_task_access::valid_id(&id) || !cc_task_access::valid_id(expected) {
        return Err(CliError::Usage("invalid profile or run ID".into()));
    }
    let client = task_profiles::Client::open(dir, Some(expected.clone())).await?;
    let scope = client.request(json!({"action":"info"})).await?;
    if scope["profile"] != expected.as_str() {
        return Err(CliError::Usage("profile unavailable".into()));
    }
    let allowed: Vec<&str> = scope["hosts"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|h| h["id"].as_str())
        .collect();
    if !all && (selected.is_empty() || selected.iter().any(|id| !allowed.contains(&id.as_str()))) {
        return Err(CliError::Usage("host outside this profile".into()));
    }
    let mut replies = vec![];
    let mut failed = false;
    // Make the retry ID available even if interrupted part-way through a group.
    eprintln!("ConsoleCrypt run {id}");
    for host in allowed
        .into_iter()
        .filter(|h| all || selected.iter().any(|s| s == h))
    {
        let request = if let Some((operation, note, target)) = op {
            json!({"action":"run","run":id,"host":host,"operation":operation,"note":note,"target":target})
        } else {
            json!({"action":"result","run":id,"host":host})
        };
        let response = client
            .request(request)
            .await
            .unwrap_or_else(|_| json!({"error":"profile_unavailable"}));
        failed |= response.get("error").is_some();
        let name = scope["hosts"]
            .as_array()
            .and_then(|rows| rows.iter().find(|r| r["id"] == host))
            .and_then(|r| r.get("name"))
            .unwrap_or(&Value::Null);
        replies.push(json!({"host":host,"name":name,"result":response}));
    }
    println!("{}", json!({"run":id,"profile":expected,"hosts":replies}));
    Ok(i32::from(failed))
}

async fn submit_plan(
    dir: Option<&str>,
    profile: &str,
    host: &str,
    id: Option<&str>,
    mut plan: Value,
    image: Option<&str>,
) -> R<i32> {
    let run = id
        .map(str::to_owned)
        .unwrap_or_else(task_profiles::new_run_id);
    if !cc_task_access::valid_id(profile) || !cc_task_access::valid_id(&run) {
        return Err(CliError::Usage("invalid profile or run ID".into()));
    }
    let client = task_profiles::Client::open(dir, Some(profile.to_owned())).await?;
    let scope = client.request(json!({"action":"info"})).await?;
    let maintenance = plan.get("maintenance_action").is_some();
    let op = if maintenance {
        "maintain_host"
    } else if image.is_some() {
        "deploy_container"
    } else {
        "manage_container"
    };
    let target = scope["hosts"]
        .as_array()
        .and_then(|rows| rows.iter().find(|row| row["id"] == host));
    if scope["profile"] != profile
        || !target.is_some_and(|row| {
            row.get("level").unwrap_or(&scope["level"]) == "execute"
                && row
                    .get("operations")
                    .unwrap_or(&scope["operations"])
                    .as_array()
                    .is_some_and(|ops| ops.iter().any(|item| item == op))
        })
    {
        return Err(CliError::Usage(format!(
            "The current desktop profile does not grant {op} on this host"
        )));
    }
    if plan.get("bind_address").is_some()
        && !scope["deployment_features"]
            .as_array()
            .is_some_and(|v| v.iter().any(|s| s == "bind_address"))
    {
        return Err(CliError::Usage(
            "Update ConsoleCrypt to review the requested port binding".into(),
        ));
    }
    if let Some(image) = image {
        plan["image"] = json!(crate::image_reference::pin(image).await?);
    }
    plan["action"] = json!(if maintenance {
        "plan_maintenance"
    } else {
        "plan_deploy"
    });
    plan["host"] = json!(host);
    plan["run"] = json!(run);
    eprintln!("ConsoleCrypt run {run}");
    let value = client.request(plan).await?;
    println!("{value}");
    Ok(i32::from(value.get("error").is_some()))
}
