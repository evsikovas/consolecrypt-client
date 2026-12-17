use super::{agent_control, agent_stream, parse_terminal_id, AppCore, AppError, AppResult};
use crate::task_command::CommandSpec;
use cc_ssh_core::SshSession;
use cc_terminal_core::{OpenedShell, TerminalSize, TerminalTarget};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use std::{io::Read, time::Duration};

const HELPER: &[u8] = concat!(
    "DOCKER_REBIND = r'''\n",
    include_str!("session_agent_rebind.py"),
    "\n'''\n",
    include_str!("session_agent_tasks.py"),
    "\n",
    include_str!("session_agent_host.py")
)
.as_bytes();
const BUNDLE: &[u8] = include_bytes!("../../../session-agent/bundle/linux-agent-7b9e9711f805.tgz");
const MANIFEST: &str = include_str!("../../../session-agent/bundle/linux-agent-manifest.json");
const GNU_217_BUNDLE: &[u8] = include_bytes!("../../../session-agent/bundle/linux-agent-1c8778bf8b0b057d.tgz");
const GNU_217_MANIFEST: &str = include_str!("../../../session-agent/bundle/linux-agent-1c8778bf8b0b057d.json");

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
enum Action {
    Probe,
    EnableLinger,
    Install,
    Start,
    Remove,
    Create {
        name: String,
    },
    Preference {
        large: bool,
    },
    Close {
        session: String,
    },
    Attach {
        session: String,
        large: bool,
    },
    TaskPrepare {
        argv: Vec<String>,
        cwd: String,
        output: bool,
        profile: String,
        host: String,
    },
    ProfileInfo,
    ProfileAddHosts {
        profile: String,
        hosts: Vec<String>,
        level: String,
    },
    ProfileCreate {
        hosts: Vec<String>,
        #[serde(default)]
        operations: Vec<String>,
        level: String,
        minutes: u32,
    },
    ProfileRevoke {
        profile: String,
    },
    ProfileApproveDeploy {
        profile: String,
        host: String,
        run: String,
    },
    ProfileDeployResult {
        profile: String,
        host: String,
        run: String,
    },
    ProfileDenyDeploy {
        profile: String,
        host: String,
        run: String,
    },
    ProfileApproveBatch {
        profile: String,
        batch: String,
    },
    ProfileDenyBatch {
        profile: String,
        batch: String,
    },
    ProfileBatchResult {
        profile: String,
        batch: String,
    },
    TaskAccess {
        session: String,
        output: bool,
    },
    TaskDelete {
        sessions: Vec<String>,
    },
    TaskInspect {
        session: String,
    },
    TaskRevoke {
        session: String,
        profile: Option<String>,
        host: Option<String>,
    },
}

fn invalid(msg: &str) -> AppError {
    AppError::invalid("session_agent", msg)
}

pub(super) async fn helper(ssh: &SshSession, args: &[&str]) -> AppResult<Value> {
    if !args.iter().all(|arg| {
        !arg.is_empty()
            && arg
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    }) {
        return Err(invalid("invalid lifecycle argument"));
    }
    // Keep leases and task specifications off the remote command line. Each
    // argument above is an ASCII word; JSON quotes the list as Python literals.
    let mut input = zeroize::Zeroizing::new(b"import sys\nsys.argv[1:] = ".to_vec());
    serde_json::to_writer(&mut *input, args).map_err(|_| invalid("invalid lifecycle argument"))?;
    input.push(b'\n');
    if args == ["probe"] || args.first() == Some(&"install") {
        input.extend_from_slice(b"SESSION_CLI = ");
        serde_json::to_writer(&mut *input, include_str!("../../../session-agent/cc_session.py"))
            .map_err(|_| invalid("invalid session CLI"))?;
        input.push(b'\n');
    }
    input.extend_from_slice(HELPER);
    let response = ssh
        .exec_bounded_input(
            concat!(include_str!("../../../../runner/setup/managed_python.sh"), "\nexec \"$cc_python\" -I -"),
            &input,
            131072,
            tokio::time::sleep(Duration::from_secs(30)),
        )
        .await?
        .ok_or(AppError::Cancelled)?;
    if response.exit_status == Some(127) {
        return Err(invalid("python_required"));
    }
    let parsed: Value =
        serde_json::from_slice(&response.stdout).map_err(|_| invalid("host_probe_failed"))?;
    if response.exit_status != Some(0) || parsed.get("error").is_some() {
        return Err(invalid(
            parsed["error"].as_str().unwrap_or("agent operation failed"),
        ));
    }
    Ok(parsed)
}

fn field<'a>(value: &'a Value, name: &str) -> AppResult<&'a str> {
    value[name]
        .as_str()
        .ok_or_else(|| invalid("invalid host response"))
}

fn session_id(id: &str) -> AppResult<&str> {
    if id.is_empty()
        || id.len() > 48
        || !id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
    {
        return Err(invalid("invalid session id"));
    }
    Ok(id)
}

fn task_attachment(value: &Value) -> Option<Value> {
    let attachment = value.get("attachment")?.as_object()?;
    if !matches!(attachment.len(), 4 | 5)
        || attachment.get("mode").is_some_and(|mode| !matches!(mode.as_u64(), Some(0o600 | 0o700)))
    {
        return None;
    }
    let name = attachment.get("name")?.as_str()?;
    let size = attachment.get("size")?.as_u64()? as usize;
    let sha256 = attachment.get("sha256")?.as_str()?;
    let encoded = attachment.get("data")?.as_str()?;
    if name.is_empty()
        || name.len() > 255
        || name.chars().any(|c| matches!(c, '/' | '\\' | '\0') || c.is_control())
        || size > 64 * 1024
        || encoded.len() > 96 * 1024
        || sha256.len() != 64
        || !sha256.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    {
        return None;
    }
    let bytes = STANDARD.decode(encoded).ok()?;
    if bytes.len() != size || hex::encode(Sha256::digest(&bytes)) != sha256 {
        return None;
    }
    Some(Value::Object(attachment.clone()))
}

pub(super) fn task_reply(run: &str, value: &Value, with_output: bool) -> Value {
    let Some(state) = value["state"].as_str().filter(|s| {
        matches!(
            *s,
            "waiting" | "queued" | "running" | "finished" | "failed" | "expired" | "interrupted"
        )
    }) else {
        return json!({"error":"task_unavailable"});
    };
    let mut reply = json!({"id":run,"state":state,"exit_code":value["exit_code"].as_i64()});
    if with_output {
        reply["output"] = value["output"]
            .as_str()
            .unwrap_or("")
            .chars()
            .take(4096)
            .filter(|c| !c.is_control() || matches!(*c, '\n' | '\t'))
            .collect::<String>()
            .into();
        reply["truncated"] = (value["truncated"] == true).into();
        if let Some(attachment) = task_attachment(value) {
            reply["attachment"] = attachment;
        }
    }
    reply
}

// The operator's own task inspector shows the original result. Replies
// crossing into local tools use the same secret detector as CC's AI features.
pub(super) fn external_task_reply(run: &str, value: &Value, with_output: bool) -> Value {
    let mut reply = task_reply(run, value, with_output);
    if let Some(output) = reply["output"].as_str() {
        let text = cc_ai_core::sanitizer::sanitize(cc_ai_core::PrivacyProfile::Standard, output);
        reply["output"] = text.into_string().into();
    }
    reply
}

pub(super) async fn install(ssh: &SshSession, host: &Value) -> AppResult<()> {
    let arch = field(host, "arch")?;
    if host["linux"] != true || host["policy"] != true || !matches!(arch, "aarch64" | "x86_64") {
        return Err(invalid(
            "unsupported Linux architecture or user service policy",
        ));
    }
    let (manifest, bundle) = if arch == "x86_64" && host["available_version"] == "1c8778bf8b0b057d" {
        (GNU_217_MANIFEST, GNU_217_BUNDLE)
    } else {
        (MANIFEST, BUNDLE)
    };
    let index: Value =
        serde_json::from_str(manifest).map_err(|_| invalid("invalid bundled manifest"))?;
    let mut files = Vec::new();
    let mut archive = tar::Archive::new(flate2::read::GzDecoder::new(bundle));
    for member in archive.entries()? {
        let mut member = member?;
        let path = member.path()?.to_string_lossy().into_owned();
        let Some(name) = path.strip_prefix(&format!("linux-{arch}/")) else {
            continue;
        };
        if !matches!(name, "cc-terminal-agent-pilot" | "cc-terminal-control")
            || member.size() > 16 * 1024 * 1024
        {
            return Err(invalid("invalid bundled program"));
        }
        let entry = index["assets"]
            .as_array()
            .and_then(|v| v.iter().find(|e| e["path"] == path))
            .ok_or_else(|| invalid("missing bundled program"))?;
        let mut data = Vec::with_capacity(member.size() as usize);
        member.read_to_end(&mut data)?;
        let hash = hex::encode(Sha256::digest(&data));
        if entry["sha256"] != hash || entry["bytes"] != data.len() {
            return Err(invalid("bundle checksum mismatch"));
        }
        files.push((name.to_owned(), hash, data));
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    if files.len() != 2
        || files[0].0 != "cc-terminal-agent-pilot"
        || files[1].0 != "cc-terminal-control"
    {
        return Err(invalid("incomplete agent bundle"));
    }
    let sftp = cc_sftp_core::SftpClient::open(ssh).await?;
    let staged = helper(ssh, &["stage"]).await?;
    let dir = field(&staged, "path")?;
    let base = format!(
        "{}/.local/share/consolecrypt/session-agent/",
        field(host, "home")?
    );
    let token = dir
        .strip_prefix(&base)
        .filter(|v| {
            v.starts_with("stage-")
                && v.len() < 64
                && v.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        })
        .ok_or_else(|| invalid("unexpected staging directory"))?;
    let result: AppResult<()> = async {
        for (name, _, bytes) in &files {
            sftp.create_exclusive_with(&format!("{dir}/{name}"), 0o600, bytes)
                .await?;
        }
        helper(ssh, &["install", token, &files[0].1, &files[1].1]).await?;
        Ok(())
    }
    .await;
    if result.is_err() {
        let _ = helper(ssh, &["discard", token]).await;
    }
    result
}

impl AppCore {
    pub async fn terminal_session_agent(
        &self,
        terminal: String,
        request: String,
    ) -> AppResult<Value> {
        let action: Action =
            serde_json::from_str(&request).map_err(|_| invalid("invalid operation"))?;
        let (_, unlocked) = self.unlocked().await?;
        let shutdown = unlocked.sharing_shutdown.subscribe();
        if *shutdown.borrow() {
            return Err(AppError::VaultLocked);
        }
        use super::agent_profile;
        match action {
            Action::ProfileInfo => return Ok(agent_profile::info(&unlocked).await),
            Action::ProfileAddHosts { profile, hosts, level } => {
                return agent_profile::add_hosts(&unlocked, &profile, hosts, level).await
            }
            Action::ProfileCreate {
                hosts,
                operations,
                level,
                minutes,
            } => {
                let root = self.inner.dirs.root().to_path_buf();
                return agent_profile::create(&unlocked, root, hosts, operations, level, minutes)
                    .await;
            }
            Action::ProfileRevoke { profile } => {
                return agent_profile::revoke(&unlocked, &profile).await
            }
            Action::TaskPrepare {
                profile,
                host,
                argv,
                cwd,
                output,
            } => {
                return agent_profile::approve_task(
                    &unlocked,
                    &profile,
                    &host,
                    CommandSpec { argv, cwd },
                    output,
                )
                .await;
            }
            Action::TaskRevoke {
                profile: Some(ref profile),
                host: Some(ref host),
                ref session,
            } => {
                return agent_profile::revoke_task(&unlocked, profile, host, session).await;
            }
            Action::ProfileApproveDeploy { profile, host, run } => {
                return agent_profile::review_deploy(&unlocked, &profile, &host, &run, true).await;
            }
            Action::ProfileDeployResult { profile, host, run } => {
                return agent_profile::deploy_result(&unlocked, &profile, &host, &run).await
            }
            Action::ProfileDenyDeploy { profile, host, run } => {
                return agent_profile::review_deploy(&unlocked, &profile, &host, &run, false).await;
            }
            Action::ProfileApproveBatch { profile, batch } => {
                return agent_profile::review_batch(&unlocked, &profile, &batch, true).await;
            }
            Action::ProfileDenyBatch { profile, batch } => {
                return agent_profile::review_batch(&unlocked, &profile, &batch, false).await;
            }
            Action::ProfileBatchResult { profile, batch } => {
                return agent_profile::batch_result(&unlocked, &profile, &batch).await;
            }
            _ => {}
        }
        let terminals = &unlocked.ssh.terminals;
        let parent = parse_terminal_id(&terminal)?;
        let TerminalTarget::Ssh { host_id } = terminals.info(parent)?.target else {
            return Err(invalid("SSH session required"));
        };
        let ssh = terminals
            .connected_ssh(parent, host_id)
            .ok_or(AppError::Cancelled)?;
        let operation = async {
            if matches!(action, Action::EnableLinger) {
                return helper(&ssh, &["enable_linger"]).await;
            }
            let probe: &[&str] = if matches!(action, Action::Probe | Action::Install) {
                &["probe"]
            } else {
                &["probe", "connection"]
            };
            let mut env = helper(&ssh, probe).await?;
            if matches!(action, Action::Remove) {
                helper(&ssh, &["remove"]).await?;
                return Ok(json!({}));
            }
            if matches!(action, Action::Install) {
                install(&ssh, &env).await?;
                env = helper(&ssh, &["probe"]).await?;
            }
            if env["installed"] != true {
                return if matches!(action, Action::Probe) {
                    Ok(env)
                } else {
                    Err(invalid("agent is not installed"))
                };
            }
            let socket = field(&env, "socket")?.to_owned();
            match action {
                Action::TaskAccess {
                    session: id,
                    output,
                } => {
                    use cc_task_access::{Endpoint, Operation};
                    if !cc_task_access::valid_id(&id) {
                        return Err(invalid("invalid_task_id"));
                    }
                    static SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(32);
                    let slot = SLOTS
                        .try_acquire()
                        .map_err(|_| invalid("too many active task grants"))?;
                    let (endpoint, ticket) = Endpoint::new(&id).await?;
                    let lease = uuid::Uuid::new_v4().simple().to_string();
                    helper(
                        &ssh,
                        &[
                            "task_grant",
                            &id,
                            &lease,
                            if output { "yes" } else { "no" },
                            "no",
                        ],
                    )
                    .await?;
                    let run = id.clone();
                    let ssh = ssh.clone();
                    let terminals = terminals.clone();
                    let mut locked = shutdown.clone();
                    tokio::spawn(async move {
                        let _slot = slot;
                        let serve = endpoint.serve(|op| {
                            let ssh = ssh.clone();
                            let run = run.clone();
                            let lease = lease.clone();
                            async move {
                                let action = match op {
                                    Operation::Status => "task_status",
                                    Operation::Result if output => "task_result",
                                    _ => return json!({"error":"not_permitted"}),
                                };
                                match helper(&ssh, &[action, &run, &lease]).await {
                                    Ok(value) => external_task_reply(
                                        &run,
                                        &value,
                                        matches!(op, Operation::Result),
                                    ),
                                    // Never expose SSH diagnostics, host details or shell arguments to the external client.
                                    Err(_) => json!({"error":"task_unavailable"}),
                                }
                            }
                        });
                        tokio::select! { biased;
                            _ = locked.wait_for(|v| *v) => {},
                            _ = terminals.wait_closed(parent) => {},
                            _ = serve => {},
                        }
                    });
                    Ok(json!({"session":id,"access":ticket}))
                }
                Action::TaskDelete { sessions } => {
                    if !(1..=64).contains(&sessions.len())
                        || !sessions.iter().all(|id| cc_task_access::valid_id(id))
                    {
                        return Err(invalid("invalid_task_id"));
                    }
                    let mut args = vec!["task_delete"];
                    args.extend(sessions.iter().map(String::as_str));
                    helper(&ssh, &args).await
                }
                Action::TaskInspect { session } => {
                    if !cc_task_access::valid_id(&session) {
                        return Err(invalid("invalid_task_id"));
                    }
                    let data = helper(&ssh, &["task_inspect", &session]).await?;
                    Ok(task_reply(&session, &data, true))
                }
                Action::TaskRevoke {
                    session,
                    profile,
                    host,
                } => {
                    if profile.is_some() || host.is_some() {
                        return Err(invalid("invalid_profile_scope"));
                    }
                    if !cc_task_access::valid_id(&session) {
                        return Err(invalid("invalid_task_id"));
                    }
                    helper(&ssh, &["task_revoke", &session]).await
                }
                Action::Probe | Action::Install => {
                    let profile = agent_profile::info(&unlocked).await;
                    env["profile_active"] = profile.get("profile").is_some().into();
                    env["profile_level"] = profile["level"].clone();
                    let host = host_id.to_string();
                    env["profile_host_allowed"] = profile["hosts"]
                        .as_array()
                        .is_some_and(|hosts| hosts.iter().any(|entry| entry["id"] == host))
                        .into();
                    if env["active"] != true {
                        env["ready"] = false.into();
                        return Ok(env);
                    }
                    let info = match agent_control::call(
                        &ssh,
                        &socket,
                        "protocol.info",
                        Value::Null,
                    )
                    .await
                    {
                        Ok(info) => info,
                        Err(_) if matches!(action, Action::Probe) => {
                            env["ready"] = false.into();
                            return Ok(env);
                        }
                        Err(e) => return Err(e),
                    };
                    env["ready"] = true.into();
                    if info["control"] != "CCC2/1" {
                        return Err(invalid("unsupported control protocol"));
                    }
                    let mut sessions =
                        agent_control::call(&ssh, &socket, "session.list", Value::Null).await?;
                    if let Some(rows) = sessions.as_array_mut() {
                        for row in rows.iter_mut().filter(|row| row["running"] == true) {
                            let status = agent_control::call(
                                &ssh,
                                &socket,
                                "session.get",
                                json!({"session": field(row, "session")?}),
                            )
                            .await?;
                            row["running"] = (status["state"]["eof"] != true).into();
                        }
                    }
                    if let (Some(tasks), Some(rows)) =
                        (env["tasks"].as_array_mut(), sessions.as_array())
                    {
                        for task in tasks {
                            if matches!(
                                task["state"].as_str(),
                                Some("waiting" | "running" | "queued")
                            ) && !rows
                                .iter()
                                .any(|row| row["session"] == task["id"] && row["running"] == true)
                            {
                                task["state"] = "interrupted".into();
                            }
                        }
                    }
                    env["sessions"] = sessions;
                    Ok(env)
                }
                Action::EnableLinger
                | Action::ProfileInfo
                | Action::ProfileAddHosts { .. }
                | Action::ProfileCreate { .. }
                | Action::ProfileRevoke { .. }
                | Action::Remove
                | Action::TaskPrepare { .. }
                | Action::ProfileApproveDeploy { .. }
                | Action::ProfileDenyDeploy { .. }
                | Action::ProfileDeployResult { .. }
                | Action::ProfileApproveBatch { .. }
                | Action::ProfileDenyBatch { .. }
                | Action::ProfileBatchResult { .. } => unreachable!(),
                Action::Start => helper(&ssh, &["start"]).await,
                Action::Preference { large } => {
                    helper(
                        &ssh,
                        &["preference", if large { "large" } else { "standard" }],
                    )
                    .await
                }
                Action::Create { name } => {
                    if name.trim().is_empty()
                        || name.len() > 128
                        || name.chars().any(char::is_control)
                    {
                        return Err(invalid("invalid session label"));
                    }
                    let session = uuid::Uuid::new_v4().simple().to_string();
                    let label = hex::encode(name.as_bytes());
                    helper(&ssh, &["create", &session, &label]).await
                }
                Action::Close { session } => {
                    agent_control::call(
                        &ssh,
                        &socket,
                        "session.close",
                        json!({"session":session_id(&session)?}),
                    )
                    .await
                }
                Action::Attach { session, large } => {
                    let id = session_id(&session)?;
                    let data =
                        agent_control::call(&ssh, &socket, "session.attach", json!({"session":id}))
                            .await?;
                    let path = format!("{}/{id}/data.sock", field(&env, "state")?);
                    if data["socket"] != path {
                        return Err(invalid("unexpected data socket"));
                    }
                    let (channel, wire) = agent_stream::attach(&ssh, &path, large).await?;
                    if *shutdown.borrow() || terminals.connected_ssh(parent, host_id).is_none() {
                        return Err(AppError::Cancelled);
                    }
                    let handle = terminals
                        .open_channel(
                            TerminalTarget::Ssh { host_id },
                            format!("Agent · {id}"),
                            TerminalSize {
                                cols: 100,
                                rows: 30,
                            },
                            OpenedShell {
                                channel,
                                session: None,
                                lifetime: None,
                            },
                        )
                        .await?;
                    if let Err(e) = terminals.suppress_command_tracking(handle) {
                        let _ = terminals.remove(handle).await;
                        return Err(e.into());
                    }
                    Ok(json!({"terminal":handle.to_string(),"wire":wire}))
                }
            }
        };
        let mut monitor = shutdown.clone();
        tokio::select! {
            _ = terminals.wait_closed(parent) => Err(AppError::Cancelled),
            _ = monitor.wait_for(|v| *v) => Err(AppError::VaultLocked),
            result = tokio::time::timeout(Duration::from_secs(90), operation) =>
                result.map_err(|_| invalid("session agent timed out"))?,
        }
    }
}
