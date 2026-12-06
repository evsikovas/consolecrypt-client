use cc_task_access::{Endpoint, Operation};
use serde_json::{json, Value};
use std::{path::Path, process::Stdio};
use tokio::{io::AsyncWriteExt, process::Command};

#[test]
fn each_agent_can_install_and_remove_either_guide_without_overwriting_edits() {
    let tmp = tempfile::tempdir().unwrap();
    for agent in ["codex", "claude", "opencode", "pi"] {
        for (kind, name) in [("tasks", "cc-run"), ("results", "cc-result")] {
            let skill = |op: &str, extra: &[&str]| {
                std::process::Command::new(env!("CARGO_BIN_EXE_consolecrypt-cli"))
                    .current_dir(tmp.path())
                    .env_remove("CC_TASK_ACCESS")
                    .args(["skill", op, "--project", "--agent", agent, "--kind", kind])
                    .args(extra)
                    .output()
                    .unwrap()
            };
            let state = |args: std::process::Output| {
                assert!(
                    args.status.success(),
                    "{}",
                    String::from_utf8_lossy(&args.stderr)
                );
                serde_json::from_slice::<Value>(&args.stdout).unwrap()
            };
            let preview = state(skill("setup", &["--dry-run"]));
            let path = Path::new(preview["path"].as_str().unwrap());
            assert!(path.ends_with(Path::new(name).join("SKILL.md")));
            assert!(!path.exists());
            assert_eq!(state(skill("setup", &[]))["state"], "installed");
            let original = std::fs::read(path).unwrap();
            let guide = std::str::from_utf8(&original).unwrap();
            let expected_name = format!("name: {name}");
            assert!(guide
                .lines()
                .skip(1)
                .take_while(|line| *line != "---")
                .any(|line| line == expected_name));
            assert_eq!(state(skill("status", &[]))["state"], "current");
            std::fs::write(path, "custom instructions").unwrap();
            assert!(!skill("setup", &[]).status.success());
            assert!(!skill("remove", &[]).status.success());
            assert_eq!(
                std::fs::read_to_string(path).unwrap(),
                "custom instructions"
            );
            std::fs::write(path, original).unwrap();
            assert_eq!(state(skill("remove", &[]))["state"], "removed");
            assert!(!path.exists());
        }
    }
}

async fn query(profile: &Path, args: &[&str], key: &str) -> (i32, Value) {
    let mut child = Command::new(env!("CARGO_BIN_EXE_consolecrypt-cli"))
        .arg("--data-dir")
        .arg(profile)
        .arg("--json")
        .arg("task")
        .args(args)
        .env_remove("CC_TASK_ACCESS")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(key.as_bytes())
        .await
        .unwrap();
    let out = child.wait_with_output().await.unwrap();
    assert!(!String::from_utf8_lossy(&out.stdout).contains(key));
    assert!(!String::from_utf8_lossy(&out.stderr).contains(key));
    (
        out.status.code().unwrap(),
        serde_json::from_slice(&out.stdout).unwrap(),
    )
}

#[tokio::test]
async fn fresh_cli_process_can_read_an_existing_grant_without_opening_a_profile() {
    let tmp = tempfile::tempdir().unwrap();
    let profile = tmp.path().join("unused-profile");
    let id = "11".repeat(16);
    let (endpoint, access) = Endpoint::new(&id).await.unwrap();
    let task = tokio::spawn(endpoint.serve(|op| async move {
        match op {
            Operation::Start => {
                json!({"id":"11111111111111111111111111111111","state":"queued","exit_code":null})
            }
            Operation::Status => json!({"state":"finished","exit_code":7}),
            Operation::Result => json!({"error":"not_permitted"}),
        }
    }));
    let (code, run) = query(&profile, &["start"], &access).await;
    assert_eq!(code, 0);
    assert_eq!(run["id"], id);
    let (code, state) = query(&profile, &["wait", &id, "--seconds", "1"], &access).await;
    assert_eq!(code, 0);
    assert_eq!(state["exit_code"], 7);
    let (code, result) = query(&profile, &["result", &id], &access).await;
    assert_eq!(code, 1);
    assert_eq!(result, json!({"error":"not_permitted"}));
    let owner = Command::new(env!("CARGO_BIN_EXE_consolecrypt-cli"))
        .arg("--data-dir")
        .arg(&profile)
        .args(["--json", "profiles"])
        .env("CC_TASK_ACCESS", &access)
        .output()
        .await
        .unwrap();
    assert_eq!(owner.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&owner.stdout).contains("only task commands"));
    assert!(!profile.exists());
    task.abort();
}
