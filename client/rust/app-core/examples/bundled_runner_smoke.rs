//! Install on a fresh, disposable loopback VM. The caller provisions the ephemeral
//! public key printed on stdout and supplies the fixture port and pinned host key.
use cc_app_core::automation_runners::AutomationRunnerConfig;
use cc_app_core::{AppConfig, AppCore, HostDto};
use cc_automation_core::SetupTarget;
use cc_models::host::HostKeyPolicy;
use cc_ssh_core::keys::{generate_key, KeyGenAlgorithm};
use secrecy::ExposeSecret;
use serde::Deserialize;
use serde_json::json;
use std::io::{self, BufRead, Write};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Fixture {
    port: u16,
    public_key: String,
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let key = generate_key(KeyGenAlgorithm::Ed25519, "disposable VM", None)?;
    println!("{}", json!({"public_key": key.public_openssh}));
    io::stdout().flush()?;
    let mut line = String::new();
    io::stdin().lock().read_line(&mut line)?;
    let fixture: Fixture = serde_json::from_str(&line)?;
    let dir = tempfile::tempdir()?;
    let app = AppCore::new(AppConfig::for_tests(
        dir.path().to_string_lossy().into_owned(),
    ))?;
    app.create_local_profile("QA".into(), "ephemeral test profile 91".into())
        .await?;
    let credential = app
        .import_ssh_key(
            "VM".into(),
            Some("root".into()),
            key.private_openssh.expose_secret().to_owned(),
            None,
            false,
            None,
        )
        .await?;
    let mut host = HostDto::new("Disposable VM", "127.0.0.1");
    host.port = Some(fixture.port);
    host.username = Some("root".into());
    host.credential_id = Some(credential.id);
    host.host_key_policy = HostKeyPolicy::Strict;
    app.import_known_hosts(format!(
        "[127.0.0.1]:{} {}\n",
        fixture.port,
        fixture.public_key.trim()
    ))
    .await?;
    let host = app.save_host(host).await?;
    let target = SetupTarget::ServiceRemote {
        host_id: host.id.clone(),
        allow_ubuntu_bwrap_profile: true,
        allow_session_linger: true,
    };
    let before = app
        .automation_runner_setup(Uuid::new_v4().to_string(), target.clone(), false)
        .await?;
    assert_eq!(before["bundled_installer"], true, "{before}");
    assert_eq!(
        before["instances"],
        json!([]),
        "a clean fixture is required"
    );
    println!("{}", json!({"phase":"scan","result":before}));
    io::stdout().flush()?;
    let installed = app
        .automation_runner_setup(Uuid::new_v4().to_string(), target.clone(), true)
        .await?;
    assert_eq!(installed["session_active"], true, "{installed}");
    let ids = installed["instances"].as_array().unwrap();
    assert_eq!(ids.len(), 1);
    let identity = ids[0].as_str().unwrap();
    let runner = app
        .automation_runner_create(
            "Fixture service".into(),
            AutomationRunnerConfig::ServiceRemote {
                host_id: host.id.clone(),
                identity_id: identity.into(),
            },
        )
        .await?;
    let connected = app.automation_runner_connect(runner.id.clone()).await?;
    assert!(connected.is_object());
    println!("{}", json!({"phase":"connected","identity":identity}));
    app.automation_runner_disconnect(runner.id).await?;
    let terminal = app.open_terminal(host.id.clone(), 80, 24).await?;
    let first = app
        .terminal_session_agent(
            terminal.id.clone(),
            json!({"action":"create","name":"Persistent QA shell"}).to_string(),
        )
        .await?;
    let session = first["session"].as_str().expect("session ID");
    let pid = first["daemon_pid"].as_u64().expect("session PID");
    app.close_terminal(terminal.id).await?;
    let again = app
        .automation_runner_setup(Uuid::new_v4().to_string(), target, true)
        .await?;
    assert_eq!(again["instances"], installed["instances"]);
    assert_eq!(again["session_active"], true);
    let terminal = app.open_terminal(host.id, 80, 24).await?;
    let status = app
        .terminal_session_agent(terminal.id.clone(), json!({"action":"probe"}).to_string())
        .await?;
    let found = status["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["session"] == session)
        .unwrap();
    assert_eq!(found["daemon_pid"], pid);
    assert_eq!(found["running"], true);
    app.terminal_session_agent(
        terminal.id.clone(),
        json!({"action":"close","session":session}).to_string(),
    )
    .await?;
    app.close_terminal(terminal.id).await?;
    println!(
        "{}",
        json!({"status":"PASS","service":identity,"session_active":true,"retry_preserved_identity":true,"session_pid_before_and_after":pid})
    );
    Ok(())
}
