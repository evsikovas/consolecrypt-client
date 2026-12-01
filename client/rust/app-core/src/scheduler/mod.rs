//! User crontab management tied to the lifetime of an authenticated SSH tab.
mod document;
mod schedule;

use crate::{AppCore, AppError, AppResult, ssh_api::parse_terminal_id};
use cc_docker_core::compose::shell_quote;
use cc_terminal_core::TerminalTarget;
use document::{Change, LIMIT, edit, jobs};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::time::Duration;

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    List,
    System,
    Preview {
        expression: String,
        zone: String,
        after: i64,
    },
    Apply {
        revision: String,
        change: Change,
    },
    Run {
        revision: String,
        line: usize,
    },
}

fn command(action: &str) -> String {
    format!(
        "sh -c {} sh {action}",
        shell_quote(include_str!("remote.sh"))
    )
}
fn digest(data: &str) -> String {
    hex::encode(Sha256::digest(data.as_bytes()))
}
fn failure(out: &cc_ssh_core::ExecOutput) -> Value {
    let code = match out.exit_status {
        Some(69) => "unavailable",
        Some(73) => "conflict",
        Some(75) => "busy",
        Some(77) => "denied",
        _ => "failed",
    };
    json!({"error":code,"detail":out.stderr_lossy().trim().chars().take(1000).collect::<String>()})
}
fn bad_output() -> AppError {
    AppError::invalid("cron", "invalid crontab output")
}
struct Snapshot<'a> {
    user: &'a str,
    zone: &'a str,
    display_zone: &'a str,
    now: i64,
    body: &'a str,
}
impl<'a> Snapshot<'a> {
    fn parse(bytes: &'a [u8]) -> AppResult<Self> {
        let mut lines = std::str::from_utf8(bytes)
            .map_err(|_| bad_output())?
            .splitn(5, '\n');
        let user = lines.next().ok_or_else(bad_output)?;
        let now = lines
            .next()
            .and_then(|s| s.parse().ok())
            .ok_or_else(bad_output)?;
        let mut zone = lines.next().ok_or_else(bad_output)?.trim();
        let display_zone = lines.next().ok_or_else(bad_output)?;
        if user.is_empty() || user.len() > 256 || zone.len() > 256 || display_zone.len() > 128 {
            return Err(bad_output());
        }
        if zone.is_empty() && matches!(display_zone, "UTC +0000" | "GMT +0000") {
            zone = "UTC";
        }
        Ok(Self {
            user,
            zone,
            display_zone,
            now,
            body: lines.next().ok_or_else(bad_output)?,
        })
    }
    fn listing(&self, system: bool) -> AppResult<Value> {
        let mut result = Vec::new();
        let mut skipped = 0;
        let mut denied = Vec::new();
        let mut append_zone = self.zone.to_owned();
        if system {
            let mut rest = self.body;
            while !rest.is_empty() {
                let (header, next) = rest.split_once('\n').ok_or_else(bad_output)?;
                let (file, mode) = header.split_once('\t').ok_or_else(bad_output)?;
                if mode == "-" {
                    denied.push(file);
                    rest = next;
                    continue;
                }
                let (body, next) = next.split_once('\0').ok_or_else(bad_output)?;
                if mode != "+" {
                    return Err(bad_output());
                }
                let (entries, n, _) = jobs(body, self.user, self.zone, file);
                result.extend(entries);
                skipped += n;
                rest = next;
            }
        } else {
            if self.body.len() > LIMIT || self.body.contains('\0') {
                return Err(bad_output());
            }
            let (entries, n, zone) = jobs(self.body, self.user, self.zone, "");
            result = entries;
            skipped = n;
            append_zone = zone;
        }
        Ok(
            json!({"user":self.user,"zone":self.zone,"zone_label":self.display_zone,"append_zone":append_zone,
            "now":self.now,"revision":if system {None} else {Some(digest(self.body))},
            "jobs":result,"unparsed":skipped,"denied":denied}),
        )
    }
}

impl AppCore {
    pub async fn terminal_cron(
        &self,
        terminal_id: String,
        request_json: String,
    ) -> AppResult<Value> {
        let req: Request = serde_json::from_str(&request_json)
            .map_err(|_| AppError::invalid("cron", "invalid request"))?;
        let (_, u) = self.unlocked().await?;
        let terminals = &u.ssh.terminals;
        let id = parse_terminal_id(&terminal_id)?;
        let TerminalTarget::Ssh { host_id } = terminals.info(id)?.target else {
            return Err(AppError::invalid("cron", "SSH session required"));
        };
        let ssh = terminals
            .connected_ssh(id, host_id)
            .ok_or(AppError::Cancelled)?;
        let shutdown = u.sharing_shutdown.subscribe();
        if *shutdown.borrow() {
            return Err(AppError::VaultLocked);
        }
        let check_session = || {
            if *shutdown.borrow() || terminals.connected_ssh(id, host_id).is_none() {
                Err(AppError::Cancelled)
            } else {
                Ok(())
            }
        };
        if let Request::Preview {
            expression,
            zone,
            after,
        } = req
        {
            return Ok(schedule::preview(&expression, &zone, after));
        }
        let stopped = || {
            let mut signal = shutdown.clone();
            async move {
                tokio::select! {
                    _=terminals.wait_closed(id)=>{},
                    _=signal.wait_for(|b|*b)=>{},
                    _=tokio::time::sleep(Duration::from_secs(20))=>{},
                }
            }
        };
        let system = matches!(req, Request::System);
        let scope = if system { "system" } else { "list" };
        let Some(out) = ssh
            .exec_bounded(
                &command(scope),
                if system { 1024 * 1024 } else { LIMIT + 1024 },
                stopped(),
            )
            .await?
        else {
            return Ok(json!({"error":"timeout"}));
        };
        check_session()?;
        if out.exit_status != Some(0) || out.exit_signal.is_some() {
            return Ok(failure(&out));
        }
        let snapshot = Snapshot::parse(&out.stdout)?;
        if system || matches!(req, Request::List) {
            return snapshot.listing(system);
        }
        if snapshot.body.len() > LIMIT || snapshot.body.contains('\0') {
            return Err(bad_output());
        }
        let revision = digest(snapshot.body);
        let (cmd, input, manual) = match req {
            Request::Apply {
                revision: expected,
                change,
            } if revision == expected => {
                let Some(document) = edit(snapshot.body, change) else {
                    return Ok(json!({"error":"invalid"}));
                };
                (
                    command(&format!("install {revision}")),
                    document.into_bytes(),
                    false,
                )
            }
            Request::Run {
                revision: expected,
                line,
            } if revision == expected => {
                let Some(job) = jobs(snapshot.body, snapshot.user, snapshot.zone, "")
                    .0
                    .into_iter()
                    .find(|j| j.line == line && j.supported)
                else {
                    return Ok(json!({"error":"conflict"}));
                };
                let (cmd, input) = document::manual_command(snapshot.body, &job);
                (cmd, input, true)
            }
            _ => return Ok(json!({"error":"conflict"})),
        };
        check_session()?;
        let Some(out) = ssh
            .exec_bounded_input(&cmd, &input, 64 * 1024, stopped())
            .await?
        else {
            return Ok(json!({"error":"timeout"}));
        };
        check_session()?;
        if manual {
            return Ok(
                json!({"exit":out.exit_status,"signal":out.exit_signal,"stdout":out.stdout_lossy(),"stderr":out.stderr_lossy()}),
            );
        }
        Ok(if out.exit_status == Some(0) && out.exit_signal.is_none() {
            json!({"saved":true})
        } else {
            failure(&out)
        })
    }
}
