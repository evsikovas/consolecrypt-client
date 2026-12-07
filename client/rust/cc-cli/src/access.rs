use crate::{CliError, R};
use cc_app_core::task_profiles;
use clap::Subcommand;
use serde_json::{Value, json};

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
        /// TCP port to bind on the remote host loopback interface (127.0.0.1).
        #[arg(long, requires = "container_port", value_parser = clap::value_parser!(u16).range(1..))]
        host_port: Option<u16>,
        #[arg(long, requires = "host_port", value_parser = clap::value_parser!(u16).range(1..))]
        container_port: Option<u16>,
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
        Access::PlanDeploy {
            profile,
            host,
            image,
            name,
            host_port,
            container_port,
            id,
        } => {
            let run = id.clone().unwrap_or_else(task_profiles::new_run_id);
            if !cc_task_access::valid_id(profile) || !cc_task_access::valid_id(&run) {
                return Err(CliError::Usage("invalid profile or run ID".into()));
            }
            let client = task_profiles::Client::open(dir, Some(profile.clone())).await?;
            let scope = client.request(json!({"action":"info"})).await?;
            if scope["profile"] != profile.as_str()
                || scope["level"] != "execute"
                || !scope["hosts"]
                    .as_array()
                    .is_some_and(|rows| rows.iter().any(|row| row["id"] == host.as_str()))
                || !scope["operations"]
                    .as_array()
                    .is_some_and(|ops| ops.iter().any(|op| op == "deploy_container"))
            {
                return Err(CliError::Usage("deployment outside this profile".into()));
            }
            let image = crate::image_reference::pin(image).await?;
            eprintln!("ConsoleCrypt run {run}");
            let value = client
                .request(json!({"action":"plan_deploy","host":host,"run":run,
                "image":image,"name":name,"host_port":host_port,"container_port":container_port}))
                .await?;
            println!("{value}");
            return Ok(i32::from(value.get("error").is_some()));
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
