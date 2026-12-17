use super::*;
use cc_models::{
    credential::{Credential, CredentialKind},
    host::{Host, HostKeyPolicy, SshBackend},
    ObjectId, VaultObject,
};
use cc_ssh_core::{ConnectionPlan, Endpoint};

fn connection() -> ConnectionPlan {
    let host = Host::new("card", "127.0.0.1");
    ConnectionPlan {
        host_id: host.id,
        name: host.name.clone(),
        target: Endpoint::new("127.0.0.1", 22),
        username: "alice".into(),
        credential: Some(crate::host_auth::prompt_credential(&host)),
        host_key_policy: HostKeyPolicy::Strict,
        route: vec![],
        proxy: None,
        forwards: vec![],
        backend: SshBackend::Native,
        keepalive_secs: None,
        agent_forwarding: false,
        warnings: vec![],
    }
}
fn test_grant(level: &str, binding: HostBinding) -> Arc<HostGrant> {
    Arc::new(HostGrant {
        binding,
        level: level.into(),
        operations: approved(level, vec![]).unwrap(),
    })
}
fn scope(level: &str) -> Scope {
    Scope {
        id: task_profiles::new_run_id(),
        expires_at: cc_protocol::Timestamp::now().unix_timestamp() + 3600,
        hosts: Mutex::new(BTreeMap::from([(
            "host".into(),
            test_grant(level, HostBinding::fixture(connection())),
        )])),
        ledger: Mutex::default(),
        revoked: watch::channel(false).0,
        dispatch_gate: Default::default(),
    }
}

#[test]
fn same_host_accepts_cosmetic_edits_and_rejects_identity_changes() {
    let a = connection();
    let mut renamed = a.clone();
    renamed.name = "new display name".into();
    renamed.keepalive_secs = Some(60);
    renamed.warnings.push("presentation".into());
    let credential = renamed.credential.as_mut().unwrap();
    credential.name = "new credential label".into();
    credential.created_at += time::Duration::days(1);
    credential.updated_at += time::Duration::days(1);
    assert_eq!(binding::changed(&a, &renamed), None);
    let mut diff = renamed.clone();
    diff.credential.as_mut().unwrap().secret_id = Some(ObjectId::new());
    assert_eq!(binding::changed(&a, &diff), Some("authentication"));
    diff = renamed.clone();
    diff.username = "bob".into();
    assert_eq!(binding::changed(&a, &diff), Some("account"));
    diff = renamed.clone();
    diff.target.port = 2200;
    assert_eq!(binding::changed(&a, &diff), Some("address"));
    diff = renamed.clone();
    diff.route.push(renamed.target_hop());
    assert_eq!(binding::changed(&a, &diff), Some("route"));
    let mut other = diff.clone();
    other.route[0].credential = Some(Credential::new("jump", CredentialKind::OsSshAgent));
    assert_eq!(binding::changed(&diff, &other), Some("route"));
}

#[test]
fn run_inputs_and_idempotency_enforce_tier_and_exact_arguments() {
    let s = scope("read");
    let key = ("host".into(), task_profiles::new_run_id());
    assert!(s.result_permission(&key).is_err());
    assert!(s.reserve(&key, "save_note", "restricted", "").is_err());
    assert!(s.reserve(&key, "start_nginx", "", "").is_err());
    assert!(s.reserve(&key, "uptime", "", "argument").is_err());
    assert!(s.reserve(&key, "uptime", "", "").is_ok());
    assert!(s.reserve(&key, "uptime", "", "").is_ok());
    assert!(s.reserve(&key, "disk_usage", "", "").is_err());
    assert!(s.result_permission(&key).unwrap());
    assert!(serde_json::from_value::<Request>(
        json!({"action":"run","host":"a","run":"b","operation":"uptime","argv":["whoami"]})
    )
    .is_err());

    let s = scope("limited");
    assert!(s.reserve(&key, "run_command", "", "").is_err());
    s.ledger().unwrap().exact.insert(
        key.clone(),
        ExactTask {
            cancellation: CancellationToken::new(),
            program: "/usr/bin/printf".into(),
            encoded: Zeroizing::new(
                r#"{"argv":["/usr/bin/printf","literal-secret"],"cwd":""}"#.into(),
            ),
            output: false,
        },
    );
    assert!(s.reserve(&key, "run_command", "", "").is_ok());
    assert!(s
        .reserve(&key, "run_command", "cli-supplied-command", "")
        .is_err());
    assert!(s
        .reserve(
            &(key.0.clone(), task_profiles::new_run_id()),
            "run_command",
            "",
            ""
        )
        .is_err());
    assert!(!s.result_permission(&key).unwrap());
    let visible = s.info(false).unwrap();
    assert!(!visible.to_string().contains("literal-secret"));
    assert_eq!(
        visible["approved_tasks"][0],
        json!({"id":key.1,"host":key.0})
    );
}

#[test]
fn reviewed_deployments_are_immutable_bound_to_host_and_id_and_never_implicitly_approved() {
    let s = scope("execute");
    let key = ("host".into(), task_profiles::new_run_id());
    let plan = DeployPlan {
        image: Some(format!(
            "registry.example/org/image@sha256:{}",
            "e".repeat(64)
        )),
        name: "reviewed".into(),
        host_port: None,
        container_port: None,
        bind_address: None,
        container_id: None,
        container_action: None,
    };
    assert!(scope("write").plan(&key, plan.clone()).is_err());
    assert_eq!(s.plan(&key, plan.clone()).unwrap()["state"], "pending");
    assert!(s.reserve(&key, "deploy_container", "", "").is_err());
    assert!(s.reserve(&key, "uptime", "", "").is_err());
    let mut changed = plan.clone();
    changed.name = "different".into();
    assert!(s.plan(&key, changed).is_err());
    assert!(s.info(false).unwrap()["deployment_plans"][0]
        .get("image")
        .is_none());
    assert_eq!(
        s.info(true).unwrap()["deployment_plans"][0]["image"],
        plan.image.as_deref().unwrap()
    );
    s.ledger().unwrap().deployments.get_mut(&key).unwrap().state = Review::Approved;
    let encoded = s.reserve(&key, "deploy_container", "", "").unwrap();
    assert_eq!(
        serde_json::from_slice::<DeployPlan>(&hex::decode(&*encoded).unwrap()).unwrap(),
        plan
    );
    assert!(s
        .reserve(
            &("different-host".into(), key.1.clone()),
            "deploy_container",
            "",
            ""
        )
        .is_err());
    assert!(s
        .reserve(&key, "deploy_container", "", "--privileged")
        .is_err());
}

#[test]
fn batches_are_atomic_typed_and_bound_to_each_host_grant() {
    let s = scope("execute");
    s.hosts.lock().unwrap().insert(
        "second".into(),
        test_grant("execute", HostBinding::fixture(connection())),
    );
    let batch = task_profiles::new_run_id();
    let first_run = task_profiles::new_run_id();
    let second_run = task_profiles::new_run_id();
    let file = ReviewPlan::File(crate::profile_operations::FilePlan {
        path: "/tmp/cc-batch-fixture".into(),
        content: "#!/bin/sh\necho fixture\n".into(),
        mode: 0o700,
    });
    let service = ReviewPlan::Service(crate::profile_operations::ServicePlan {
        target: "fixture.service".into(),
    });
    let plans = vec![
        BatchPlan { host: "host".into(), run: first_run.clone(), plan: file.clone() },
        BatchPlan { host: "second".into(), run: second_run.clone(), plan: file.clone() },
    ];
    let prepared = s.plan_batch(batch.clone(), plans).unwrap();
    assert_eq!(prepared["plans"].as_array().unwrap().len(), 2);
    assert!(s.reserve(&("host".into(), first_run.clone()), "write_file", "", "").is_err());
    assert!(s.reserve(&("second".into(), second_run.clone()), "write_file", "", "").is_err());
    let owner = s.info(true).unwrap();
    assert_eq!(owner["deployment_plans"].as_array().unwrap().len(), 2);
    assert!(owner["deployment_plans"].as_array().unwrap().iter().all(|plan| plan["batch"] == batch));
    assert_eq!(s.plan_batch(batch.clone(), vec![
        BatchPlan { host: "host".into(), run: first_run.clone(), plan: file.clone() },
        BatchPlan { host: "second".into(), run: second_run.clone(), plan: file.clone() },
    ]).unwrap()["plans"].as_array().unwrap().len(), 2);
    assert!(s.plan_batch(batch.clone(), vec![
        BatchPlan { host: "host".into(), run: first_run.clone(), plan: file.clone() },
        BatchPlan { host: "second".into(), run: second_run.clone(), plan: service.clone() },
    ]).is_err());
    let ReviewPlan::File(mut changed) = file else { unreachable!() };
    changed.content.push_str("changed\n");
    assert!(s.plan_batch(batch, vec![
        BatchPlan { host: "host".into(), run: first_run.clone(), plan: ReviewPlan::File(changed) },
        BatchPlan { host: "second".into(), run: second_run.clone(), plan: service },
    ]).is_err());
    for (host, run, operation) in [
        ("host", first_run, "write_file"),
        ("second", second_run, "write_file"),
    ] {
        s.ledger().unwrap().deployments.get_mut(&(host.into(), run.clone())).unwrap().state = Review::Approved;
        assert!(s.reserve(&(host.into(), run), operation, "", "").is_ok());
    }
    let write = scope("write");
    let key = ("host".into(), task_profiles::new_run_id());
    assert!(write.plan(&key, ReviewPlan::File(crate::profile_operations::FilePlan {
        path: "/tmp/cc-write-fixture".into(), content: "fixture".into(), mode: 0o600,
    })).is_ok());
    assert!(write.plan(&key, ReviewPlan::Service(crate::profile_operations::ServicePlan {
        target: "fixture.service".into(),
    })).is_err());
}

#[test]
fn maintenance_requires_the_exact_reviewed_action_and_image() {
    let s = scope("execute");
    let key = ("host".into(), task_profiles::new_run_id());
    let plan = ReviewPlan::Maintenance {
        maintenance_action: MaintenanceAction::RemoveImage,
        image_id: Some(format!("sha256:{}", "a".repeat(64))),
    };
    assert!(scope("write").plan(&key, plan.clone()).is_err());
    assert!(s
        .plan(
            &key,
            ReviewPlan::Maintenance {
                maintenance_action: MaintenanceAction::RemoveImage,
                image_id: Some("latest".into())
            }
        )
        .is_err());
    s.plan(&key, plan.clone()).unwrap();
    assert!(s.reserve(&key, "maintain_host", "", "").is_err());
    assert!(s
        .plan(
            &key,
            ReviewPlan::Maintenance {
                maintenance_action: MaintenanceAction::RotateLogs,
                image_id: None
            }
        )
        .is_err());
    s.ledger().unwrap().deployments.get_mut(&key).unwrap().state = Review::Approved;
    assert!(s.reserve(&key, "manage_container", "", "").is_err());
    let encoded = s.reserve(&key, "maintain_host", "", "").unwrap();
    assert_eq!(
        serde_json::from_slice::<Value>(&hex::decode(&*encoded).unwrap()).unwrap(),
        json!(plan)
    );
}

async fn install_test_worker(u: &Unlocked, profile: &Arc<Scope>) {
    let (stop, waiting) = oneshot::channel();
    let worker = tokio::spawn(async move {
        let _ = waiting.await;
    });
    *u.task_profile.active.lock().await = Some(Active {
        scope: Arc::downgrade(profile),
        stop,
        worker,
    });
}

pub(crate) async fn install_chat_fixture(u: &Unlocked, host: &str, level: &str) -> ChatProfile {
    let mut profile = scope(level);
    *profile.hosts.get_mut().unwrap() = BTreeMap::from([(
        host.into(),
        test_grant(level, HostBinding::capture(u, host).await.unwrap()),
    )]);
    let profile = Arc::new(profile);
    install_test_worker(u, &profile).await;
    ChatProfile(profile)
}

#[tokio::test]
async fn workspace_profile_info_stays_available_while_a_revoked_worker_stops() {
    let dir = tempfile::tempdir().unwrap();
    let app = crate::AppCore::new(crate::AppConfig::for_tests(
        dir.path().to_string_lossy().into_owned(),
    ))
    .unwrap();
    app.create_local_profile(
        "Profile status".into(),
        "workspace test passphrase 42".into(),
    )
    .await
    .unwrap();
    let (_, u) = app.unlocked().await.unwrap();
    let profile = Arc::new(scope("read"));
    let (stop, stop_rx) = oneshot::channel();
    let (stopping_tx, stopping) = oneshot::channel();
    let (finish, cleanup) = oneshot::channel();
    let worker = tokio::spawn(async move {
        stop_rx.await.unwrap();
        stopping_tx.send(()).unwrap();
        let _ = cleanup.await;
    });
    *u.task_profile.active.lock().await = Some(Active {
        scope: Arc::downgrade(&profile),
        stop,
        worker,
    });
    let request =
        |action: Value| app.terminal_session_agent("workspace".into(), action.to_string());
    let revoking = request(json!({"action":"profile_revoke","profile":profile.id}));
    tokio::pin!(revoking);
    tokio::select! {
        result = &mut revoking => panic!("worker was still running: {result:?}"),
        result = stopping => result.unwrap(),
    }
    let info = tokio::time::timeout(
        Duration::from_secs(2),
        request(json!({"action":"profile_info"})),
    )
    .await
    .expect("reading the desktop profile must not wait for worker cleanup");
    assert_eq!(info.unwrap(), json!({}));
    assert!(profile.check(&u).is_err());
    finish.send(()).unwrap();
    assert!(revoking.await.is_ok());
}

#[tokio::test]
async fn workspace_actions_and_trust_checks_do_not_require_or_create_a_terminal() {
    let dir = tempfile::tempdir().unwrap();
    let app = crate::AppCore::new(crate::AppConfig::for_tests(
        dir.path().to_string_lossy().into_owned(),
    ))
    .unwrap();
    app.create_local_profile(
        "Scoped access".into(),
        "workspace test passphrase 42".into(),
    )
    .await
    .unwrap();
    let (_, u) = app.unlocked().await.unwrap();
    let run_ui = |action: Value| app.terminal_session_agent("workspace".into(), action.to_string());
    assert_eq!(
        run_ui(json!({"action":"profile_info"})).await.unwrap(),
        json!({})
    );
    let host = Host::new("Example", "127.0.0.1");
    let id = host.id.to_string();
    u.writer.put(VaultObject::Host(host.clone())).await.unwrap();
    let grant = json!({"action":"profile_create","hosts":[id],"level":"limited","minutes":60});
    assert!(
        matches!(run_ui(grant).await,Err(AppError::InvalidInput{reason,..}) if reason=="profile_host_key_unknown")
    );
    let key = app
        .add_known_host("127.0.0.1".into(), 22, "ssh-ed25519 YWJj".into())
        .await
        .unwrap();
    let bound = HostBinding::capture(&u, &id).await.unwrap();
    assert_eq!(bound.difference(&u, &id).await, None);
    let deploy_binding = HostBinding::capture(&u, &id).await.unwrap();
    app.revoke_known_host_key(key.fingerprint_sha256)
        .await
        .unwrap();
    assert_eq!(bound.difference(&u, &id).await, Some("host_key"));

    // Keep this test independent of the platform keychain. Use a scoped
    // worker and exercise the real owner commands through the desktop facade.
    let mut limited = scope("limited");
    *limited.hosts.get_mut().unwrap() =
        BTreeMap::from([(id.clone(), test_grant("limited", bound))]);
    let limited = Arc::new(limited);
    install_test_worker(&u, &limited).await;
    let approval = json!({"action":"task_prepare","profile":limited.id,"host":id,"argv":["/usr/bin/hostname"],"cwd":"","output":false});
    let result = run_ui(approval.clone()).await.unwrap();
    assert_ne!(result["run"], result["session"]);
    let mut stale = approval.clone();
    stale["profile"] = json!(task_profiles::new_run_id());
    assert!(run_ui(stale).await.is_err());
    let mut wrong_host = approval;
    wrong_host["host"] = json!(ObjectId::new().to_string());
    assert!(run_ui(wrong_host).await.is_err());
    let status = run_ui(json!({"action":"profile_info"})).await.unwrap();
    assert_eq!(status["approved_tasks"][0]["session"], result["session"]);
    let gate = limited.dispatch_gate.lock().await;
    let pending = limited.dispatch(
        &u,
        json!({"action":"run","host":id,"run":result["run"],"operation":"run_command"}),
    );
    tokio::pin!(pending);
    assert!(tokio::time::timeout(Duration::from_millis(5), &mut pending)
        .await
        .is_err());
    run_ui(
        json!({"action":"task_revoke","profile":limited.id,"host":id,"session":result["session"]}),
    )
    .await
    .unwrap();
    assert!(
        matches!(tokio::time::timeout(Duration::from_secs(2), &mut pending).await, Ok(Err(AppError::InvalidInput{reason,..})) if reason=="task_access_revoked")
    );
    drop(gate);
    assert!(limited.info(false).unwrap()["approved_tasks"]
        .as_array()
        .unwrap()
        .is_empty());
    assert!(u.ssh.terminals.list().is_empty());
    run_ui(json!({"action":"profile_revoke","profile":limited.id}))
        .await
        .unwrap();
    assert!(limited
        .dispatch(&u, json!({"action":"info"}))
        .await
        .is_err());
    assert_eq!(
        run_ui(json!({"action":"profile_info"})).await.unwrap(),
        json!({})
    );
    let mut execute = scope("execute");
    *execute.hosts.get_mut().unwrap() =
        BTreeMap::from([(id.clone(), test_grant("execute", deploy_binding))]);
    let execute = Arc::new(execute);
    install_test_worker(&u, &execute).await;
    let second = Host::new("Reports", "192.0.2.18");
    let second_id = second.id.to_string();
    u.writer.put(VaultObject::Host(second)).await.unwrap();
    let extra = json!({"action":"profile_add_hosts","profile":execute.id,"hosts":[second_id],"level":"read"});
    assert!(run_ui(extra.clone()).await.is_err());
    assert_eq!(
        execute.info(false).unwrap()["hosts"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    app.add_known_host("192.0.2.18".into(), 22, "ssh-ed25519 YWJk".into())
        .await
        .unwrap();
    // The local client holding the broker ticket cannot issue a desktop grant.
    assert!(execute.dispatch(&u, extra.clone()).await.is_err());
    let extended = run_ui(extra.clone()).await.unwrap();
    assert_eq!(run_ui(extra.clone()).await.unwrap(), extended);
    assert_eq!(extended["level"], "mixed");
    assert_eq!(extended["expires_at"], execute.expires_at);
    let targets = extended["hosts"].as_array().unwrap();
    assert_eq!(
        targets.iter().find(|h| h["id"] == id).unwrap()["level"],
        "execute"
    );
    assert_eq!(
        targets.iter().find(|h| h["id"] == second_id).unwrap()["level"],
        "read"
    );
    let mut escalated = extra;
    escalated["level"] = json!("execute");
    assert!(run_ui(escalated).await.is_err());
    assert!(execute
        .dispatch(
            &u,
            json!({"action":"plan_maintenance","host":second_id,
        "run":task_profiles::new_run_id(),"maintenance_action":"rotate_logs"})
        )
        .await
        .is_err());
    let run = task_profiles::new_run_id();
    let plan = json!({"action":"plan_deploy","host":id,"run":run,"image":format!("registry.example/org/test@sha256:{}","a".repeat(64)), "name":"demo"});
    assert_eq!(
        execute.dispatch(&u, plan).await.unwrap()["state"],
        "pending"
    );
    let read = json!({"action":"result","host":id,"run":run});
    assert_eq!(
        execute.dispatch(&u, read).await.unwrap()["state"],
        "pending"
    );
    let action =
        json!({"action":"profile_approve_deploy","profile":execute.id,"host":id,"run":run});
    // The operator's one click really does attempt to start it. The saved
    // SSH key was revoked, so this must fail before contacting the target.
    assert!(
        matches!(run_ui(action.clone()).await, Err(AppError::InvalidInput{reason,..}) if reason=="profile_host_changed")
    );
    assert_eq!(
        execute.info(false).unwrap()["deployment_plans"][0]["state"],
        "approved"
    );
    assert!(
        matches!(run_ui(action).await, Err(AppError::InvalidInput{reason,..}) if reason=="profile_host_changed")
    );
    assert!(u.ssh.terminals.list().is_empty());
    assert!(run_ui(
        json!({"action":"profile_deploy_result","profile":execute.id,"host":id,"run":run})
    )
    .await
    .is_err());
    run_ui(json!({"action":"profile_revoke","profile":execute.id}))
        .await
        .unwrap();
    app.lock().await.unwrap();
    assert!(run_ui(json!({"action":"profile_info"})).await.is_err());
}

#[test]
fn wall_clock_expiry_is_checked_even_after_suspension() {
    assert!(check_expiry(cc_protocol::Timestamp::now().unix_timestamp()).is_err());
    assert!(check_expiry(cc_protocol::Timestamp::now().unix_timestamp() + 60).is_ok());
}

#[test]
fn profile_duration_accepts_supported_presets_up_to_twelve_hours() {
    for minutes in [15, 30, 60, 120, 240, 480, 720] {
        assert_eq!(
            profile_lifetime(minutes).unwrap().as_secs(),
            u64::from(minutes) * 60
        );
    }
    for minutes in [0, 14, 16, 719, 721, u32::MAX] {
        assert!(profile_lifetime(minutes).is_err());
    }
}

#[test]
fn external_output_masks_known_secrets_and_access_tickets_while_local_inspection_keeps_the_result()
{
    let token = format!(
        "ccp1.12345.{}.{}.{}",
        "0".repeat(32),
        "x".repeat(43),
        "y".repeat(64)
    );
    let container_id = "1a2b3c4d".repeat(8);
    let raw = format!("service healthy id={container_id}\nAuthorization: Bearer sampleSensitiveValue123456\n{token}");
    let payload = json!({"state":"finished","exit_code":0,"output":raw,"truncated":false});
    let external = external_task_reply("id", &payload, true);
    let shown = external["output"].as_str().unwrap();
    assert!(shown.contains("service healthy"));
    assert!(shown.contains(&format!("id={container_id}")));
    assert!(!shown.contains("sampleSensitiveValue123456"));
    assert!(!shown.contains("ccp1."));
    assert_eq!(
        super::super::agent::task_reply("id", &payload, true)["output"],
        raw
    );
    assert!(external_task_reply("id", &payload, false)
        .get("output")
        .is_none());
}
