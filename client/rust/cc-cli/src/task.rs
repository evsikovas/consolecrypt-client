use crate::{CliError, R};
use cc_task_access::{request, valid_id, Operation};
use clap::Subcommand;
use std::{
    io::{self, IsTerminal, Read},
    time::{Duration, Instant},
};
use zeroize::Zeroizing;

#[derive(Debug, Subcommand)]
pub enum Task {
    /// Start the single task approved in the desktop app. Repeating is safe.
    Start,
    /// Read the state and exit code of this run.
    Status { id: String },
    /// Read this run's bounded output if the owner shared it.
    Result { id: String },
    /// Wait for completion without starting another process.
    Wait {
        id: String,
        #[arg(long, default_value_t=30, value_parser=clap::value_parser!(u64).range(1..=600))]
        seconds: u64,
    },
}

fn usage(message: &str) -> CliError {
    CliError::Usage(message.into())
}

pub async fn run(command: &Task) -> R<i32> {
    let access = match std::env::var("CC_TASK_ACCESS") {
        Ok(value) => Zeroizing::new(value),
        Err(_) if !io::stdin().is_terminal() => {
            let mut value = Zeroizing::new(String::new());
            io::stdin()
                .take(4097)
                .read_to_string(&mut value)
                .map_err(|_| usage("cannot read task access from stdin"))?;
            value
        }
        _ => {
            return Err(usage(
                "provide the desktop-issued task access through stdin or CC_TASK_ACCESS",
            ))
        }
    };
    if access.len() > 4096 {
        return Err(usage("invalid task access"));
    }
    let ticket = access.trim();
    let (id, op) = match command {
        Task::Start => (
            ticket.split('.').nth(2).unwrap_or_default(),
            Operation::Start,
        ),
        Task::Status { id } | Task::Wait { id, .. } => (id.as_str(), Operation::Status),
        Task::Result { id } => (id.as_str(), Operation::Result),
    };
    if !valid_id(id) {
        return Err(usage("invalid task ID or access"));
    }
    let started = Instant::now();
    loop {
        let reply=request(ticket,id,op).await.map_err(|_|usage("task access unavailable; reopen the selected SSH host in ConsoleCrypt and request access to the same ID"))?;
        if reply.get("error").is_some() {
            println!("{reply}");
            return Ok(1);
        }
        if let Task::Wait { seconds, .. } = command {
            let active = matches!(
                reply["state"].as_str(),
                Some("waiting" | "queued" | "running")
            );
            if active && started.elapsed() < Duration::from_secs(*seconds) {
                tokio::time::sleep(Duration::from_secs(2)).await;
                continue;
            }
            if active {
                println!("{reply}");
                return Ok(3);
            }
        }
        println!("{reply}");
        return Ok(0);
    }
}
