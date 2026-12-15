use cc_task_access::{Endpoint, Operation};
use serde_json::{json, Value};
use std::{path::Path, process::Stdio};
use tokio::{io::AsyncWriteExt, process::Command};

#[test]
fn scoped_requests_parse_separately_from_the_global_vault_selector() {
    let output=std::process::Command::new(env!("CARGO_BIN_EXE_consolecrypt-cli"))
        .env_remove("CC_TASK_ACCESS")
        .args(["--profile","unused-vault","access","run","uptime","--scope","invalid","--all"])
        .output().unwrap();
    assert_eq!(output.status.code(),Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("invalid profile or run ID"));
}

#[test]
fn each_agent_installs_one_guide_and_preserves_edits() {
    let tmp = tempfile::tempdir().unwrap();
    for agent in ["codex", "claude", "antigravity", "kimi", "opencode", "pi"] {
        let name = "cc-cli";
        let skill = |op: &str, extra: &[&str]| {
            std::process::Command::new(env!("CARGO_BIN_EXE_consolecrypt-cli"))
                .current_dir(tmp.path())
                .env_remove("CC_TASK_ACCESS")
                .args(["skill", op, "--project", "--agent", agent])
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
        let config = if agent == "claude" {
            ".claude"
        } else {
            ".agents"
        };
        assert_eq!(
            path,
            tmp.path()
                .canonicalize()
                .unwrap()
                .join(config)
                .join("skills")
                .join(name)
                .join("SKILL.md")
        );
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
        let status = state(skill("status", &[]));
        assert_eq!(status["state"], "current");
        assert_eq!(status["installed_version"], env!("CC_APP_VERSION"));
        assert_eq!(status["bundled_version"], env!("CC_APP_VERSION"));
        assert_eq!(
            state(skill("setup", &["--reinstall"]))["state"],
            "installed"
        );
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

#[test]
fn setup_migrates_managed_legacy_guides_and_preserves_local_edits() {
    let dir = tempfile::tempdir().unwrap();
    let skills = dir.path().join(".agents/skills");
    for name in ["cc-result", "cc-run"] {
        std::fs::create_dir_all(skills.join(name)).unwrap();
    }
    let old = skills.join("cc-result/SKILL.md");
    let edited = skills.join("cc-run/SKILL.md");
    std::fs::write(&old, include_bytes!("fixtures/cc-result-legacy.md")).unwrap();
    std::fs::write(&edited, "my custom workflow").unwrap();
    let cli = |action| {
        let out = std::process::Command::new(env!("CARGO_BIN_EXE_consolecrypt-cli"))
            .current_dir(dir.path())
            .env_remove("CC_TASK_ACCESS")
            .args(["skill", action, "--project"])
            .output()
            .unwrap();
        assert!(out.status.success());
        serde_json::from_slice::<Value>(&out.stdout).unwrap()
    };
    assert_eq!(cli("status")["state"], "legacy");
    assert_eq!(cli("setup")["preserved_legacy"], json!(["cc-run"]));
    assert!(!old.exists());
    assert_eq!(
        std::fs::read_to_string(&edited).unwrap(),
        "my custom workflow"
    );
    let path = skills.join("cc-cli/SKILL.md");
    let previous =
        "---\nname: cc-cli\nmetadata:\n  version: \"1.5.0\"\n---\nprevious managed guide\n";
    use sha2::{Digest, Sha256};
    std::fs::write(&path, previous).unwrap();
    std::fs::write(
        path.with_file_name(".consolecrypt-skill.sha256"),
        hex::encode(Sha256::digest(previous.as_bytes())),
    )
    .unwrap();
    assert_eq!(cli("status")["state"], "outdated");
    assert_eq!(cli("status")["installed_version"], "1.5.0");
    assert_eq!(cli("setup")["installed_version"], env!("CC_APP_VERSION"));
    assert_eq!(cli("status")["state"], "current");
}

#[test]
fn global_skill_paths_match_the_agent_and_preview_writes_nothing() {
    for (client, folder) in [
        ("antigravity", ".gemini/config"),
        ("codex", ".agents"),
        ("claude", ".claude"),
        ("opencode", ".agents"),
    ] {
        let out = std::process::Command::new(env!("CARGO_BIN_EXE_consolecrypt-cli"))
            .env_remove("CC_TASK_ACCESS")
            .env_remove("CLAUDE_CONFIG_DIR")
            .args([
                "skill",
                "setup",
                "--dry-run",
                "--agent",
                client,
                "--kind",
                "results",
            ])
            .output()
            .unwrap();
        assert!(out.status.success());
        let preview: Value = serde_json::from_slice(&out.stdout).unwrap();
        assert!(Path::new(preview["path"].as_str().unwrap())
            .ends_with(Path::new(folder).join("skills/cc-cli/SKILL.md")));
    }
}

#[test]
fn retired_proposals_never_create_a_local_inbox() {
    let dir = tempfile::tempdir().unwrap();
    let result = std::process::Command::new(env!("CARGO_BIN_EXE_consolecrypt-cli"))
        .env_remove("CC_TASK_ACCESS")
        .arg("--data-dir").arg(dir.path())
        .args(["task", "propose", "--", "/usr/bin/uptime"])
        .output().unwrap();
    assert!(!result.status.success());
    assert_eq!(dir.path().read_dir().unwrap().count(), 0);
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
