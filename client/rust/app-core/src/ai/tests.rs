//! Unit tests of the AI wiring that need crate internals: a fake execution
//! backend / terminal (no SSH server) for the generate → approve → exec and
//! Fix Last Error flows, and the context provider boundary. Facade-level
//! flows live in `tests/ai.rs`.

#[path = "../../tests/common/ai_mock.rs"]
mod ai_mock;

use super::context::AppAiContext;
use super::session::ExecBackend;
use super::*;
use crate::config::AppConfig;
use ai_mock::MockLlm;
use cc_ai_core::context::AiContextProvider;
use std::sync::Mutex;

const PASSPHRASE: &str = "correct horse vault passphrase 42";

/// Run explicitly against a loaded loopback model. An optional loopback SSH
/// fixture returns deterministic disk and container data and records operations.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires a loopback LM Studio endpoint and CC_TEST_CHAT_MODEL"]
async fn cli_chat_local_model_creates_a_reviewable_plan() {
    let f = fixture(PrivacyProfile::Local).await;
    let port: u16 = std::env::var("CC_TEST_CHAT_PORT")
        .map_or(Ok(1234), |s| s.parse())
        .unwrap();
    let model = std::env::var("CC_TEST_CHAT_MODEL").unwrap();
    let (session, u) = f.app.unlocked().await.unwrap();
    let provider = if let Ok(key) = std::env::var("CC_TEST_CHAT_KEY") {
        f.app.register_device_local_ai_provider(
            session.profile_id.to_string(), u.vault_id.to_string(),
            uuid::Uuid::new_v4().to_string(), port, key, model,
        ).await.unwrap();
        Some(DEVICE_LOCAL_PROVIDER_ID.to_owned())
    } else {
        let mut config = f.app.list_ai_providers().await.unwrap().remove(0);
        config.base_url = format!("http://127.0.0.1:{port}/v1");
        config.chat_model = model;
        config.provider = AiProviderKind::LmStudio;
        config.timeout_secs = 120;
        f.app.save_ai_provider(config).await.unwrap();
        None
    };
    let loopback = std::env::var_os("CC_TEST_CHAT_SSH_FIXTURE").map(|path| {
        serde_json::from_slice::<serde_json::Value>(&std::fs::read(path).unwrap()).unwrap()
    });
    let mut local = HostDto::new("loopback-test", "127.0.0.1");
    let host = if let Some(ssh) = &loopback {
        local.port = Some(u16::try_from(ssh["port"].as_u64().unwrap()).unwrap());
        local.username = Some("fixture".to_owned());
        f.app
            .add_known_host(
                "127.0.0.1".into(),
                local.port.unwrap(),
                ssh["public_key"].as_str().unwrap().into(),
            )
            .await
            .unwrap();
        f.app
            .save_host_with_auth(
                local,
                crate::HostAuth::InlinePassword {
                    password: Some(ssh["password"].as_str().unwrap().into()),
                },
            )
            .await
            .unwrap()
    } else {
        f.app
            .add_known_host("127.0.0.1".into(), 22, "ssh-ed25519 YWJj".into())
            .await
            .unwrap();
        f.app.save_host(local).await.unwrap()
    };
    let grant = crate::ssh_api::agent_profile::install_chat_fixture(&u, &host.id, "execute").await;
    if loopback.is_some() {
        for (case, question, expected) in [
            ("inventory", "$cc-cli какие хосты тебе доступны?", "loopback-test"),
            ("disk_usage", "$cc-cli сколько свободного места на диске?", "73G"),
            ("list_containers", "используя $cc-cli какие докеры на сервере запущены?", "cc-fixture-container"),
        ] {
            let mut response = f.app.ai_ask(provider.clone(), AiAskRequestDto {
                question: question.into(),
                ..Default::default()
            }, Default::default()).await.unwrap();
            let Some(AiAskChunk::Delta { text }) = response.chunks.recv().await else {
                panic!("{case}: missing result")
            };
            assert!(text.contains(expected), "{case}: {text}");
            if case == "list_containers" {
                let receipt = text.lines().find(|line| line.starts_with("CLI · finished · ")).unwrap();
                let run = receipt.split(" · ").last().unwrap();
                assert!(cc_task_access::valid_id(run));
                assert_eq!(text.matches(run).count(), 1, "task ID was reused in the summary");
            }
            assert!(matches!(response.chunks.recv().await, Some(AiAskChunk::Done(_))));
            println!("{case} PASS");
        }
    }
    let mut reply = f
        .app
        .ai_ask(
            provider,
            AiAskRequestDto {
                question: if loopback.is_some() {
                    "Подготовь остановку контейнера cc-fixture-container на loopback-test\n$cc-cli"
                } else {
                    "Подготовь ротацию системного журнала на loopback-test\n$cc-cli"
                }.into(),
                ..Default::default()
            },
            Default::default(),
        )
        .await
        .unwrap();
    let Some(AiAskChunk::Delta { text }) = reply.chunks.recv().await else {
        panic!("missing model reply")
    };
    assert!(
        text.starts_with("CLI · pending · "),
        "unexpected model response: {text}"
    );
    let view = grant.info().unwrap();
    let plans = view["deployment_plans"].as_array().unwrap();
    assert_eq!(plans.len(), 1);
    assert_eq!(plans[0]["state"], "pending");
    if loopback.is_some() {
        assert_eq!(plans[0]["operation"], "manage_container");
        let owner = f.app.terminal_session_agent("workspace".into(), r#"{"action":"profile_info"}"#.into()).await.unwrap();
        let plan = &owner["deployment_plans"][0];
        assert_eq!(plan["container_action"], "stop");
        assert_eq!(plan["name"], "cc-fixture-container");
        assert_eq!(plan["container_id"], "a".repeat(64));
        println!("prepare_stop PASS");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_chat_routes_only_explicit_local_requests_and_leaves_plans_for_owner_review() {
    let f = fixture(PrivacyProfile::Local).await;
    let ask = |text: &str| {
        f.app.ai_ask(
            None,
            AiAskRequestDto {
                question: text.into(),
                ..Default::default()
            },
            AiContextOptionsDto {
                selected_text: Some("private terminal selection".into()),
                include_terminal: true,
                ..Default::default()
            },
        )
    };
    let mut missing = ask("$cc-cli show uptime").await.unwrap();
    assert!(
        matches!(missing.chunks.recv().await, Some(AiAskChunk::Error{message,..}) if message.contains("cli_chat_profile_required"))
    );
    assert_eq!(f.mock.count("/v1/chat/completions"), 0);

    let (_, u) = f.app.unlocked().await.unwrap();
    f.app
        .add_known_host("10.9.8.7".into(), 22, "ssh-ed25519 YWJj".into())
        .await
        .unwrap();
    let grant =
        crate::ssh_api::agent_profile::install_chat_fixture(&u, &f.host.id, "execute").await;
    f.mock
        .push_chat(r#"{"action":"maintenance","host":1,"operation":"rotate_logs"}"#);
    let mut inventory = ask("какие хосты тебе доступны?\n$cc-cli").await.unwrap();
    assert!(matches!(inventory.chunks.recv().await, Some(AiAskChunk::Delta { text }) if text.contains("pg-main")));
    assert_eq!(f.mock.count("/v1/chat/completions"), 0);
    let mut requested = ask("rotate the journal using $cc-cli on pg-main password=not-for-the-model")
        .await
        .unwrap();
    let Some(AiAskChunk::Delta { text }) = requested.chunks.recv().await else {
        panic!("missing plan receipt")
    };
    let id = text.strip_prefix("CLI · pending · ").unwrap();
    assert!(cc_task_access::valid_id(id));
    assert!(matches!(
        requested.chunks.recv().await,
        Some(AiAskChunk::Done(_))
    ));
    let view = grant.info().unwrap();
    assert_eq!(view["deployment_plans"][0]["run"], id);
    assert_eq!(view["deployment_plans"][0]["state"], "pending");
    let requests = f.mock.requests();
    let body = &requests
        .iter()
        .find(|r| r.path == "/v1/chat/completions")
        .unwrap()
        .body;
    assert!(!body.contains("not-for-the-model") && !body.contains("private terminal selection"));
    assert!(!body.contains(&f.host.id));

    f.mock.push_chat(r#"{"action":"approve","host":1}"#);
    let mut invalid = ask("$cc-cli approve this plan").await.unwrap();
    assert!(
        matches!(invalid.chunks.recv().await, Some(AiAskChunk::Error{message,..}) if message.contains("cli_chat_invalid_response"))
    );
    assert_eq!(
        grant.info().unwrap()["deployment_plans"][0]["state"],
        "pending"
    );

    let mut public = f.app.list_ai_providers().await.unwrap().remove(0);
    public.base_url = "https://public.example/v1".into();
    f.app.save_ai_provider(public).await.unwrap();
    let mut denied = ask("$cc-cli show uptime").await.unwrap();
    assert!(
        matches!(denied.chunks.recv().await, Some(AiAskChunk::Error{message,..}) if message.contains("cli_chat_consent_required"))
    );
    assert!(f.fake.execs.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_chat_deepseek_uses_json_mode_and_keeps_host_results_and_history_local() {
    let f = fixture(PrivacyProfile::Standard).await;
    let mut cfg = f.app.list_ai_providers().await.unwrap().remove(0);
    let endpoint = cfg.base_url.clone();
    cfg.provider = AiProviderKind::Deepseek;
    f.app.save_ai_provider(cfg).await.unwrap();
    let (_, u) = f.app.unlocked().await.unwrap();
    f.app.add_known_host("10.9.8.7".into(), 22, "ssh-ed25519 YWJj".into()).await.unwrap();
    let grant = crate::ssh_api::agent_profile::install_chat_fixture(&u, &f.host.id, "execute").await;
    f.mock.push_chat(r#"{"action":"result","host":1,"run":"PUBLIC_RUN_ID"}"#);
    f.mock.push_chat(r#"{"action":"maintenance","host":1,"operation":"rotate_logs"}"#);
    let mut response = f.app.ai_ask(None, AiAskRequestDto {
        question: "prepare log rotation on pg-main password=hold-this-locally\n$cc-cli".into(),
        ..Default::default()
    }, AiContextOptionsDto {
        confirmed_cli_endpoint: Some(endpoint),
        selected_text: Some("selected terminal buffer that must stay local".into()),
        include_terminal: true,
        ..Default::default()
    }).await.unwrap();
    let Some(AiAskChunk::Delta { text }) = response.chunks.recv().await else { panic!("expected local receipt"); };
    let view = grant.info().unwrap();
    let plan = &view["deployment_plans"][0];
    assert_eq!(plan["state"], "pending");
    let run = plan["run"].as_str().unwrap();
    assert!(text.contains(run));
    assert!(matches!(response.chunks.recv().await, Some(AiAskChunk::Done(_))));
    let requests = f.mock.requests();
    assert_eq!(requests.len(), 2);
    for request in &requests {
        let body: serde_json::Value = serde_json::from_str(&request.body).unwrap();
        assert_eq!(body["response_format"]["type"], "json_object");
        for private in [run, &f.host.id, "pg-main", "10.9.8.7", "hold-this-locally", "selected terminal buffer"] {
            assert!(!request.body.contains(private));
        }
    }
    let id = response.conversation_id;
    assert!(f.fake.execs.lock().unwrap().is_empty());

    let follow_up = |conversation_id: Option<String>| f.app.ai_ask(None, AiAskRequestDto {
        question: "How do I sort a list?".into(),
        conversation_id,
        ..Default::default()
    }, Default::default());
    let mut inventory = f.app.ai_ask(None, AiAskRequestDto {
        question: "$cc-cli какие хосты тебе доступны?".into(),
        conversation_id: Some(id.clone()),
        ..Default::default()
    }, AiContextOptionsDto {
        confirmed_cli_endpoint: Some(f.mock.url()),
        ..Default::default()
    }).await.unwrap();
    assert!(matches!(inventory.chunks.recv().await, Some(AiAskChunk::Delta { text }) if text.contains("pg-main") && text.contains("10.9.8.7")));
    assert!(matches!(inventory.chunks.recv().await, Some(AiAskChunk::Done(_))));
    assert_eq!(inventory.conversation_id, id);
    assert_eq!(f.mock.requests().len(), 2);
    let mut settings = f.app.get_vault_settings().await.unwrap();
    settings.sync_ai_conversations = true;
    f.app.save_vault_settings(settings).await.unwrap();
    for restored in [false, true] {
        if restored {
            // Older versions saved both members of skill turns in the vault.
            let handle = u.ai.memory_conversation(&id).unwrap();
            let mut record = handle.state.lock().await.record.clone();
            let receipt = record.messages.iter_mut().find(|m| m.content.contains(run)).unwrap();
            receipt.content.push_str("\nlegacy-private-command-output");
            u.writer.put(VaultObject::AiConversation(record)).await.unwrap();
            assert!(u.ai.forget_conversation(&id));
        }
        f.mock.push_chat("Use the sort method.");
        let mut ordinary = follow_up(Some(id.clone())).await.unwrap();
        assert_eq!(ordinary.conversation_id, id);
        let mut done = false;
        while let Some(chunk) = ordinary.chunks.recv().await {
            assert!(!matches!(chunk, AiAskChunk::Error { .. }));
            done |= matches!(chunk, AiAskChunk::Done(_));
        }
        assert!(done);
        let sent = f.mock.requests();
        let ordinary_request = sent.iter().rev().find(|r| r.body.contains("How do I sort a list?")).unwrap();
        for private in [run, &f.host.id, "pg-main", "10.9.8.7", "какие хосты", "CLI ·", "legacy-private-command-output"] {
            assert!(!ordinary_request.body.contains(private));
            let saved = u.ai.stored_conversation(&id).unwrap();
            assert!(!saved.title.contains(private) && saved.messages.iter().all(|m| !m.content.contains(private)));
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_chat_clarification_is_scoped_single_use_and_keeps_followups_private() {
    let f = fixture(PrivacyProfile::Standard).await;
    let mut cfg = f.app.list_ai_providers().await.unwrap().remove(0);
    cfg.provider = AiProviderKind::Deepseek;
    let endpoint = cfg.base_url.clone();
    f.app.save_ai_provider(cfg.clone()).await.unwrap();
    let (_, u) = f.app.unlocked().await.unwrap();
    f.app.add_known_host("10.9.8.7".into(), 22, "ssh-ed25519 YWJj".into()).await.unwrap();
    let grant = crate::ssh_api::agent_profile::install_chat_fixture(&u, &f.host.id, "execute").await;
    let ask = |text: &str, conversation_id: Option<String>, token: Option<String>, consent: bool, host_id: Option<String>| {
        f.app.ai_ask(None, AiAskRequestDto { question: text.into(), conversation_id, ..Default::default() },
            AiContextOptionsDto { confirmed_cli_endpoint: consent.then(|| endpoint.clone()), cli_clarification_id: token, host_id, ..Default::default() })
    };
    let begin = || async {
        let mut r = ask("$cc-cli создай на pg-main тестовый hello-world веб-сервер", None, None, true, None).await.unwrap();
        assert!(matches!(r.chunks.recv().await, Some(AiAskChunk::Delta {text}) if text == "CLI · select_demo_image"));
        let Some(AiAskChunk::Done(s)) = r.chunks.recv().await else { panic!("missing clarification"); };
        (r.conversation_id, s.cli_clarification_id.unwrap())
    };
    let (id, token) = begin().await;
    assert!(ask("port 1275", None, Some(token.clone()), true, None).await.is_err());
    let mut denied = ask("port 1275", Some(id), Some(token), false, None).await.unwrap();
    assert!(matches!(denied.chunks.recv().await, Some(AiAskChunk::Error {message,..}) if message.contains("consent_required")));
    let (id, token) = begin().await;
    assert!(f.app.ai_cancel(token.clone()).await.unwrap());
    let mut cancelled = ask("port 1275", Some(id), Some(token), true, None).await.unwrap();
    assert!(matches!(cancelled.chunks.recv().await, Some(AiAskChunk::Error {message,..}) if message.contains("clarification_expired")));
    let (id, token) = begin().await;
    let mut changed = ask("port 1275", Some(id), Some(token), true, Some(f.host.id.clone())).await.unwrap();
    assert!(matches!(changed.chunks.recv().await, Some(AiAskChunk::Error {message,..}) if message.contains("clarification_expired")));
    let (id, token) = begin().await;
    cfg.chat_model.push_str("-other");
    f.app.save_ai_provider(cfg).await.unwrap();
    let mut changed = ask("port 1275", Some(id), Some(token), true, None).await.unwrap();
    assert!(matches!(changed.chunks.recv().await, Some(AiAskChunk::Error {message,..}) if message.contains("clarification_expired")));

    // Explicit, already pinned test reference exercises the broker without a network dependency.
    let image = format!("docker.io/example/test@sha256:{}", "a".repeat(64));
    let (id, token) = begin().await;
    f.mock.push_chat(&serde_json::json!({"action":"deploy","host":1,"image":image,"name":"web","host_port":1275,"container_port":80}).to_string());
    let mut follow = ask(&format!("use {image} port 1275"), Some(id.clone()), Some(token.clone()), true, None).await.unwrap();
    assert!(matches!(follow.chunks.recv().await, Some(AiAskChunk::Delta {text}) if text.starts_with("CLI · pending · ")));
    assert!(matches!(follow.chunks.recv().await, Some(AiAskChunk::Done(s)) if s.cli_clarification_id.is_none()));
    assert_eq!(grant.info().unwrap()["deployment_plans"][0]["state"], "pending");
    let mut replay = ask("port 1275", Some(id.clone()), Some(token), true, None).await.unwrap();
    assert!(matches!(replay.chunks.recv().await, Some(AiAskChunk::Error {message,..}) if message.contains("clarification_expired")));
    f.mock.push_chat("Use the sort method.");
    let mut ordinary = ask("How do I sort a list?", Some(id), None, false, None).await.unwrap();
    while let Some(chunk) = ordinary.chunks.recv().await { assert!(!matches!(chunk,AiAskChunk::Error{..})); }
    let requests = f.mock.requests();
    assert!(!requests.last().unwrap().body.contains("1275"));
    assert!(!requests.last().unwrap().body.contains("hello-world"));
    assert!(requests.iter().all(|r| !r.body.contains("pg-main") && !r.body.contains("10.9.8.7")));

    f.mock.push_chat(r#"{"action":"clarify","text":"Which maintenance operation?"}"#);
    let mut generic = ask("$cc-cli prepare maintenance on pg-main", None, None, true, None).await.unwrap();
    assert!(matches!(generic.chunks.recv().await, Some(AiAskChunk::Delta {text}) if text == "Which maintenance operation?"));
    let Some(AiAskChunk::Done(s)) = generic.chunks.recv().await else { panic!("missing generic clarification"); };
    f.mock.push_chat(r#"{"action":"maintenance","host":1,"operation":"rotate_logs"}"#);
    let mut answer = ask("rotate the journal", Some(generic.conversation_id), s.cli_clarification_id, true, None).await.unwrap();
    assert!(matches!(answer.chunks.recv().await, Some(AiAskChunk::Delta {text}) if text.starts_with("CLI · pending · ")));
    let sent = f.mock.requests();
    let payload = &sent.last().unwrap().body;
    assert!(payload.contains("Which maintenance operation?") && payload.contains("rotate the journal") && !payload.contains("pg-main"));

    let (id, token) = begin().await;
    let plans = grant.info().unwrap()["deployment_plans"].clone();
    f.mock.push_chat(r#"{"action":"answer","text":"The host port would forward requests to the container."}"#);
    let mut explanation = ask("только объясни, не запускай; любой образ порт 1275", Some(id), Some(token), true, None).await.unwrap();
    assert!(matches!(explanation.chunks.recv().await, Some(AiAskChunk::Delta {text}) if text.contains("would forward")));
    assert!(matches!(explanation.chunks.recv().await, Some(AiAskChunk::Done(s)) if s.cli_clarification_id.is_none()));
    f.mock.push_chat(r#"{"action":"maintenance","host":1,"operation":"rotate_logs"}"#);
    let mut dishonest = ask("$cc-cli только объясни ротацию", None, None, true, None).await.unwrap();
    assert!(matches!(dishonest.chunks.recv().await, Some(AiAskChunk::Error{message,..}) if message.contains("cli_chat_invalid_response")));
    assert_eq!(plans,grant.info().unwrap()["deployment_plans"]);

    let (id, token) = begin().await;
    f.app.terminal_session_agent("workspace".into(), serde_json::json!({"action":"profile_revoke","profile":grant.info().unwrap()["profile"]}).to_string()).await.unwrap();
    let mut revoked = ask("бери любой доступный образ порт 1275", Some(id), Some(token), true, None).await.unwrap();
    assert!(matches!(revoked.chunks.recv().await, Some(AiAskChunk::Error{message,..}) if message.contains("cli_chat_profile_required")));
    assert!(f.fake.execs.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_chat_keeps_inventory_and_target_clarification_on_device() {
    let f = fixture(PrivacyProfile::Standard).await;
    let mut config = f.app.list_ai_providers().await.unwrap().remove(0);
    let endpoint = config.base_url.clone();
    config.provider = AiProviderKind::Deepseek;
    f.app.save_ai_provider(config).await.unwrap();
    let hidden = f
        .app
        .save_host(HostDto::new("outside-grant", "127.0.0.2"))
        .await
        .unwrap();
    let (_, u) = f.app.unlocked().await.unwrap();
    f.app
        .add_known_host("10.9.8.7".into(), 22, "ssh-ed25519 YWJj".into())
        .await
        .unwrap();
    let profile =
        crate::ssh_api::agent_profile::install_chat_fixture(&u, &f.host.id, "execute").await;
    let ask = |text: &str| {
        f.app.ai_ask(
            None,
            AiAskRequestDto {
                question: text.into(),
                ..Default::default()
            },
            AiContextOptionsDto {
                confirmed_cli_endpoint: Some(endpoint.clone()),
                host_id: Some(hidden.id.clone()),
                ..Default::default()
            },
        )
    };
    let mut list = ask("$cc-cli какие хосты тебе доступны?").await.unwrap();
    assert!(
        matches!(list.chunks.recv().await, Some(AiAskChunk::Delta {text}) if text.contains("pg-main") && !text.contains("outside-grant"))
    );
    let mut ambiguous = ask("какие докеры на сервере запущены? $cc-cli")
        .await
        .unwrap();
    assert!(
        matches!(ambiguous.chunks.recv().await, Some(AiAskChunk::Delta {text}) if text.starts_with("CLI · select_host\n") && text.contains("pg-main") && !text.contains("outside-grant"))
    );
    let second = f
        .app
        .save_host(HostDto::new("fixture-db", "127.0.0.3"))
        .await
        .unwrap();
    f.app
        .add_known_host("127.0.0.3".into(), 22, "ssh-ed25519 YWJj".into())
        .await
        .unwrap();
    let profile_id = profile.info().unwrap()["profile"]
        .as_str()
        .unwrap()
        .to_owned();
    f.app.terminal_session_agent("workspace".into(), serde_json::json!({"action":"profile_add_hosts","profile":profile_id,"hosts":[second.id],"level":"write"}).to_string()).await.unwrap();
    let mut multi = ask("Какие хосты тебе доступны?\n$cc-cli").await.unwrap();
    assert!(
        matches!(multi.chunks.recv().await, Some(AiAskChunk::Delta {text}) if text.contains("pg-main") && text.contains("fixture-db") && !text.contains("outside-grant"))
    );
    assert!(f.mock.requests().is_empty());

    f.mock.push_chat(r##"{"action":"write_file_all","path":"/tmp/cc-group-fixture","content":"#!/bin/sh\necho group-fixture\n","mode":448}"##);
    let mut group = ask("Создай скрипт на всех серверах\n$cc-cli").await.unwrap();
    let text = match group.chunks.recv().await.unwrap() {
        AiAskChunk::Delta { text } => text,
        AiAskChunk::Error { message, .. } => panic!("batch failed: {message}"),
        _ => panic!("missing batch"),
    };
    let batch = text.strip_prefix("CLI · batch_pending · ").unwrap();
    assert!(cc_task_access::valid_id(batch));
    let owner = f.app.terminal_session_agent("workspace".into(), serde_json::json!({"action":"profile_info"}).to_string()).await.unwrap();
    let plans = owner["deployment_plans"].as_array().unwrap();
    assert_eq!(plans.len(), 2);
    assert!(plans.iter().all(|plan| plan["batch"] == batch && plan["state"] == "pending"));
    assert_ne!(plans[0]["run"], plans[1]["run"]);
    assert_eq!(plans[0]["operation"], "write_file");
    assert_eq!(plans[1]["operation"], "write_file");
    let batch_read = f.app.terminal_session_agent("workspace".into(), serde_json::json!({
        "action":"profile_batch_result","profile":owner["profile"],"batch":batch,
    }).to_string()).await.unwrap();
    assert_eq!(batch_read["results"].as_array().unwrap().len(), 2);
    assert!(batch_read["results"].as_array().unwrap().iter().all(|row| row["state"] == "pending"));
    f.app.terminal_session_agent("workspace".into(), serde_json::json!({
        "action":"profile_deny_batch","profile":owner["profile"],"batch":batch,
    }).to_string()).await.unwrap();
    let existing = profile.info().unwrap()["deployment_plans"].clone();
    assert!(existing.as_array().unwrap().iter().all(|plan| plan["state"] == "denied"));

    f.mock.push_chat(r#"{"action":"deploy","host":1,"image":"invented-repo:latest","name":"web","host_port":1380,"container_port":80}"#);
    let mut missing = ask("разверни веб-сервер на pg-main на 1380 порту\n$cc-cli")
        .await
        .unwrap();
    assert!(
        matches!(missing.chunks.recv().await, Some(AiAskChunk::Delta {text}) if text == "CLI · select_image")
    );
    assert_eq!(profile.info().unwrap()["deployment_plans"], existing);
    f.mock.push_chat(r#"{"action":"read_all","operation":"list_files","target":"/root|sh,txt"}"#);
    let mut files = ask("на всех серверах в каталоге /root пришли списки файлов sh и txt").await.unwrap();
    let files_text = match files.chunks.recv().await.unwrap() {
        AiAskChunk::Delta { text } => text,
        AiAskChunk::Error { message, .. } => panic!("implicit file listing failed: {message}"),
        _ => panic!("missing implicit file listing"),
    };
    assert!(files_text.contains("Host: pg-main") && files_text.contains("Host: fixture-db"));
    assert!(!files_text.starts_with("CLI · select_host"));

    f.mock.push_chat(r#"{"action":"read_all","operation":"resource_usage"}"#);
    let mut cpus = ask("какие серверы доступны нам и сколько у них ядер у процессоров?").await.unwrap();
    let cpus_text = match cpus.chunks.recv().await.unwrap() {
        AiAskChunk::Delta { text } => text,
        AiAskChunk::Error { message, .. } => panic!("combined inventory/CPU request failed: {message}"),
        _ => panic!("missing combined inventory/CPU result"),
    };
    assert!(cpus_text.contains("Host: pg-main") && cpus_text.contains("Host: fixture-db"));
    assert!(!cpus_text.starts_with("CLI · select_host"));

    let requests = f.mock.requests();
    assert_eq!(requests.len(), 4);
    for request in &requests {
        for private in [
            "pg-main",
            "fixture-db",
            "outside-grant",
            "10.9.8.7",
            &hidden.id,
            &f.host.id,
        ] {
            assert!(!request.body.contains(private));
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn automation_ai_sends_only_the_reviewed_context_once_without_execution() {
    let f = fixture(PrivacyProfile::Strict).await;
    let provider = f.app.list_ai_providers().await.unwrap()[0].id.clone();
    assert!(f
        .app
        .automation_ai_prepare("".into(), "task".into(), "playbook.yml".into(), None)
        .await
        .is_err());
    let preview = f
        .app
        .automation_ai_prepare(
            provider.clone(),
            "Create file; password=do-not-transmit-this".into(),
            "playbook.yml".into(),
            None,
        )
        .await
        .unwrap();
    assert_eq!(f.mock.count("/v1/chat/completions"), 0);
    let sent = preview["preview"].as_str().unwrap();
    assert!(!sent.contains("do-not-transmit-this"));
    assert!(!sent.contains("pg-main"));
    f.mock.push_chat(r#"{"version":1,"description":"Create a file","files":[{"path":"playbook.yml","content":"---\n- hosts: all\n  tasks: []\n"}],"variables":[],"dependencies":[{"source":"ansible.builtin","version":"2.12"}],"expected_changes":["Create file"],"checks":["Assert file"],"warnings":[]}"#);
    let id = preview["review_id"].as_str().unwrap().to_owned();
    let draft = f.app.automation_ai_generate(id.clone()).await.unwrap();
    assert_eq!(draft["files"][0]["path"], "playbook.yml");
    assert_eq!(draft["dependencies"], serde_json::json!([]));
    assert!(draft["warnings"]
        .as_array()
        .unwrap()
        .iter()
        .any(|warning| warning
            .as_str()
            .unwrap()
            .contains("Runner's pinned ansible-core")));
    let captured: serde_json::Value =
        serde_json::from_str(&f.mock.requests().last().unwrap().body).unwrap();
    let actual = captured["messages"]
        .as_array()
        .unwrap()
        .iter()
        .map(|message| message["content"].as_str().unwrap())
        .collect::<Vec<_>>()
        .join("\n\n");
    assert_eq!(actual, sent);
    assert_eq!(captured["response_format"]["type"], "json_object");
    assert!(f.app.automation_ai_generate(id).await.is_err());
    assert_eq!(f.mock.count("/v1/chat/completions"), 1);
    let preview = f
        .app
        .automation_ai_prepare(provider, "New task".into(), "playbook.yml".into(), None)
        .await
        .unwrap();
    let id = preview["review_id"].as_str().unwrap().to_owned();
    f.app.automation_ai_discard(id.clone()).await.unwrap();
    assert!(f.app.automation_ai_generate(id).await.is_err());
    assert_eq!(f.mock.count("/v1/chat/completions"), 1);
    assert!(f.fake.execs.lock().unwrap().is_empty());
    assert!(f.fake.writes.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn automation_ai_uses_schema_where_supported_and_keeps_malformed_output_out_of_execution() {
    let f = fixture(PrivacyProfile::Strict).await;
    let mut configuration = f.app.list_ai_providers().await.unwrap().remove(0);
    configuration.provider = AiProviderKind::LmStudio;
    let provider = f.app.save_ai_provider(configuration).await.unwrap();
    let preview = f
        .app
        .automation_ai_prepare(
            provider.id,
            "Write a debug task".into(),
            "install-docker.yml".into(),
            Some("---\n- hosts: all\n  tasks: []\n".into()),
        )
        .await
        .unwrap();
    f.mock.push_chat("```yaml\n- hosts: all\n  tasks: []\n```");
    let failure = f
        .app
        .automation_ai_generate(preview["review_id"].as_str().unwrap().into())
        .await
        .unwrap_err();
    assert_eq!(
        failure.args().get("field").map(String::as_str),
        Some("automation_ai_response")
    );
    assert_eq!(
        failure.args().get("rule").map(String::as_str),
        Some("invalid_response")
    );
    let captured: serde_json::Value =
        serde_json::from_str(&f.mock.requests().last().unwrap().body).unwrap();
    assert_eq!(captured["response_format"]["type"], "json_schema");
    assert_eq!(
        captured["response_format"]["json_schema"]["schema"]["properties"]["files"]["items"]
            ["properties"]["path"]["const"],
        "install-docker.yml"
    );
    assert!(f.fake.execs.lock().unwrap().is_empty());
    assert!(f.fake.writes.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn automation_ai_cancel_and_lock_abort_a_real_pending_provider_request() {
    for action in ["cancel", "lock", "provider_changed"] {
        let f = fixture(PrivacyProfile::Strict).await;
        let provider = f.app.list_ai_providers().await.unwrap()[0].id.clone();
        let preview = f
            .app
            .automation_ai_prepare(provider, "Create file".into(), "playbook.yml".into(), None)
            .await
            .unwrap();
        let id = preview["review_id"].as_str().unwrap().to_owned();
        let gate = f.mock.block_chat();
        let generation = f.app.automation_ai_generate(id.clone());
        tokio::pin!(generation);
        tokio::select! {
            result=&mut generation=>panic!("provider returned before cancellation: {result:?}"),
            _=tokio::time::timeout(std::time::Duration::from_secs(5),async {
                while f.mock.count("/v1/chat/completions")==0 {tokio::task::yield_now().await;}
            })=>{},
        }
        assert_eq!(f.mock.count("/v1/chat/completions"), 1);
        if action == "lock" {
            f.app.lock().await.unwrap();
        } else if action == "provider_changed" {
            let mut config = f.app.list_ai_providers().await.unwrap().remove(0);
            config.name = "Changed while preview was pending".into();
            f.app.save_ai_provider(config).await.unwrap();
        } else {
            f.app.automation_ai_discard(id.clone()).await.unwrap();
        }
        assert!(
            tokio::time::timeout(std::time::Duration::from_secs(3), &mut generation)
                .await
                .unwrap()
                .is_err()
        );
        gate.notify_one();
        assert_eq!(f.mock.count("/v1/chat/completions"), 1);
        assert!(f.fake.execs.lock().unwrap().is_empty());
    }
}

#[cfg(any(target_os = "windows", target_os = "macos"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn device_local_provider_is_ephemeral_scoped_and_keeps_command_policy() {
    let f = fixture(PrivacyProfile::Standard).await;
    let (session, unlocked) = f.app.unlocked().await.unwrap();
    let profile = session.profile_id.to_string();
    let vault = unlocked.vault_id.to_string();
    let providers_before = f.app.list_ai_providers().await.unwrap();
    let registration = uuid::Uuid::new_v4().to_string();
    // Runtime keys use unpadded base64url, including both URL-safe symbols.
    let key = format!("{}-_", "a".repeat(41));
    let port = f
        .mock
        .base
        .rsplit(':')
        .next()
        .unwrap()
        .parse::<u16>()
        .unwrap();
    f.mock.require_key(&key);
    assert!(f
        .app
        .register_device_local_ai_provider(
            uuid::Uuid::new_v4().to_string(),
            vault.clone(),
            registration.clone(),
            port,
            key.clone(),
            "mock-chat".into()
        )
        .await
        .is_err());
    assert!(f
        .app
        .register_device_local_ai_provider(
            profile.clone(),
            uuid::Uuid::new_v4().to_string(),
            registration.clone(),
            port,
            key.clone(),
            "mock-chat".into()
        )
        .await
        .is_err());
    f.app
        .register_device_local_ai_provider(
            profile.clone(),
            vault.clone(),
            registration.clone(),
            port,
            key.clone(),
            "mock-chat".into(),
        )
        .await
        .unwrap();
    assert_eq!(
        serde_json::to_value(f.app.list_ai_providers().await.unwrap()).unwrap(),
        serde_json::to_value(&providers_before).unwrap()
    );
    assert_eq!(
        unlocked.ai.resolve_config(None).unwrap().id.to_string(),
        providers_before[0].id
    );
    f.mock.push_chat(r#"{"command":"rm -rf /important","explanation":"dangerous","risk_suggestion":"read_only"}"#);
    let proposal = f
        .app
        .ai_generate_command(
            Some(DEVICE_LOCAL_PROVIDER_ID.into()),
            "remove files; PGPASSWORD=LocalAiSecret7781".into(),
            None,
            AiContextOptionsDto {
                host_id: Some(f.host.id.clone()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert!(!f.mock.everything_sent().contains("LocalAiSecret7781"));
    assert!(f
        .mock
        .requests()
        .iter()
        .any(|r| r.authorization.as_deref() == Some(&format!("Bearer {key}"))));
    assert!(f.fake.execs.lock().unwrap().is_empty());
    assert_eq!(
        f.app
            .approve_run(proposal.run, false)
            .await
            .unwrap_err()
            .code(),
        "confirmation_required"
    );
    let draft_context = f.app.automation_ai_prepare(
        DEVICE_LOCAL_PROVIDER_ID.into(),
        "Check host connectivity using Ansible ping".into(),
        "roles/probe/tasks/main.yml".into(),
        None,
    ).await.unwrap();
    f.mock.push_chat(r#"{"version":1,"description":"Check connectivity","files":[{"path":"roles/probe/tasks/main.yml","content":"- name: Check connectivity\n  ansible.builtin.ping: {}\n"}],"variables":[],"dependencies":[],"expected_changes":[],"checks":[],"warnings":[]}"#);
    let draft = f.app.automation_ai_generate(draft_context["review_id"].as_str().unwrap().into()).await.unwrap();
    assert!(draft["files"][0]["content"].as_str().unwrap().contains("ansible.builtin.ping"));
    let captured: serde_json::Value = serde_json::from_str(&f.mock.requests().last().unwrap().body).unwrap();
    assert_eq!(captured["response_format"]["type"], "json_schema");
    assert_eq!(captured.pointer("/response_format/json_schema/schema/properties/files/items/properties/path/const").unwrap(), "roles/probe/tasks/main.yml");
    assert!(f.fake.execs.lock().unwrap().is_empty());
    // An old completion cannot clear the newly registered process.
    f.app
        .clear_device_local_ai_provider(uuid::Uuid::new_v4().to_string())
        .await
        .unwrap();
    assert!(unlocked
        .ai
        .resolve_config(Some(DEVICE_LOCAL_PROVIDER_ID))
        .is_ok());
    f.app
        .clear_device_local_ai_provider(registration.clone())
        .await
        .unwrap();
    assert!(unlocked
        .ai
        .resolve_config(Some(DEVICE_LOCAL_PROVIDER_ID))
        .is_err());
    f.app
        .register_device_local_ai_provider(
            profile,
            vault,
            registration,
            port,
            key,
            "mock-chat".into(),
        )
        .await
        .unwrap();
    f.app.lock().await.unwrap();
    f.app
        .unlock_with_passphrase(PASSPHRASE.into())
        .await
        .unwrap();
    let (_, next) = f.app.unlocked().await.unwrap();
    assert!(next
        .ai
        .resolve_config(Some(DEVICE_LOCAL_PROVIDER_ID))
        .is_err());
    assert_eq!(
        serde_json::to_value(f.app.list_ai_providers().await.unwrap()).unwrap(),
        serde_json::to_value(providers_before).unwrap()
    );
    f.app.shutdown().await.unwrap();
}

#[tokio::test]
async fn cancelling_a_full_answer_queue_releases_the_pending_sender() {
    let (tx, mut rx) = mpsc::channel(1);
    tx.send(AiAskChunk::Delta {
        text: "public first chunk".into(),
    })
    .await
    .unwrap();
    let token = CancellationToken::new();
    let captured = token.clone();
    let pending = tokio::spawn(async move {
        send_ask_chunk(
            &tx,
            &captured,
            AiAskChunk::Delta {
                text: "must not queue".into(),
            },
        )
        .await
    });
    tokio::task::yield_now().await;
    assert!(!pending.is_finished());
    token.cancel();
    assert!(
        !tokio::time::timeout(std::time::Duration::from_secs(1), pending)
            .await
            .unwrap()
            .unwrap()
    );
    assert!(matches!(rx.recv().await, Some(AiAskChunk::Delta { .. })));
    assert!(rx.recv().await.is_none());
}

/// Records what would have been executed / typed.
#[derive(Default)]
struct FakeBackend {
    terminals: Mutex<HashMap<TerminalId, Option<ObjectId>>>,
    last_command: Mutex<Option<String>>,
    last_error: Mutex<Option<String>>,
    execs: Mutex<Vec<(ObjectId, String)>>,
    writes: Mutex<Vec<(TerminalId, Vec<u8>)>>,
}

#[async_trait]
impl ExecBackend for FakeBackend {
    async fn exec(&self, host_id: ObjectId, command: &str) -> AppResult<ExecResultDto> {
        self.execs
            .lock()
            .unwrap()
            .push((host_id, command.to_owned()));
        Ok(ExecResultDto {
            stdout: b"ok\n".to_vec(),
            stderr: Vec::new(),
            exit_status: Some(0),
            exit_signal: None,
        })
    }
    fn terminal_host(&self, id: TerminalId) -> AppResult<Option<ObjectId>> {
        self.terminals
            .lock()
            .unwrap()
            .get(&id)
            .copied()
            .ok_or_else(|| AppError::not_found("terminal", id))
    }
    async fn terminal_write(&self, id: TerminalId, data: &[u8]) -> AppResult<()> {
        self.writes.lock().unwrap().push((id, data.to_vec()));
        Ok(())
    }
    fn last_command(&self, id: TerminalId) -> Option<String> {
        self.terminals.lock().unwrap().get(&id)?;
        self.last_command.lock().unwrap().clone()
    }
    fn last_error(&self, id: TerminalId) -> Option<String> {
        self.terminals.lock().unwrap().get(&id)?;
        self.last_error.lock().unwrap().clone()
    }
}

struct Fixture {
    _tmp: tempfile::TempDir,
    app: AppCore,
    mock: MockLlm,
    fake: Arc<FakeBackend>,
    host: HostDto,
}

async fn fixture(profile: PrivacyProfile) -> Fixture {
    let tmp = tempfile::tempdir().unwrap();
    let app = AppCore::new(AppConfig::for_tests(
        tmp.path().to_string_lossy().to_string(),
    ))
    .unwrap();
    app.create_local_profile("AI".into(), PASSPHRASE.into())
        .await
        .unwrap();
    let mock = MockLlm::start().await;
    app.save_ai_provider(AiProviderDto {
        id: String::new(),
        name: "mock".into(),
        provider: AiProviderKind::OpenaiCompatible,
        base_url: mock.url(),
        has_api_key: false,
        chat_model: "mock-chat".into(),
        embedding_model: None,
        timeout_secs: 10,
        streaming: true,
        tool_support: false,
        privacy_profile: profile,
        is_default: true,
        created_at_ms: 0,
        updated_at_ms: 0,
    })
    .await
    .unwrap();
    let host = app
        .save_host(HostDto::new("pg-main", "10.9.8.7"))
        .await
        .unwrap();
    let fake = Arc::new(FakeBackend::default());
    let (_, u) = app.unlocked().await.unwrap();
    u.ai.set_backend(fake.clone());
    Fixture {
        _tmp: tmp,
        app,
        mock,
        fake,
        host,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn generate_approve_and_run_via_exec_and_terminal() {
    let f = fixture(PrivacyProfile::Standard).await;
    let hid = parse_id("id", &f.host.id).unwrap();
    let ctx = AiContextOptionsDto {
        host_id: Some(f.host.id.clone()),
        ..Default::default()
    };
    f.mock.push_chat(r#"{"command": "df -h /var/lib/postgresql", "explanation": "disk usage", "risk_suggestion": "read_only"}"#);
    let p = f
        .app
        .ai_generate_command(None, "how full is the pg disk?".into(), None, ctx.clone())
        .await
        .unwrap();
    assert_eq!(p.command, "df -h /var/lib/postgresql");
    assert!(
        f.fake.execs.lock().unwrap().is_empty(),
        "nothing runs by itself"
    );

    // Exec path.
    let ok = f.app.approve_run(p.run.clone(), false).await.unwrap();
    let out = f.app.exec_approved(ok.token.clone()).await.unwrap();
    assert_eq!(out.stdout, b"ok\n");
    assert_eq!(
        f.fake.execs.lock().unwrap().clone(),
        vec![(hid, "df -h /var/lib/postgresql".to_owned())]
    );
    assert_eq!(
        f.app.exec_approved(ok.token).await.unwrap_err().code(),
        "approval_required",
        "single use"
    );

    // Terminal path: only a terminal of the approved host.
    let tid = uuid::Uuid::new_v4();
    let other_tid = uuid::Uuid::new_v4();
    f.fake.terminals.lock().unwrap().insert(tid, Some(hid));
    f.fake
        .terminals
        .lock()
        .unwrap()
        .insert(other_tid, Some(ObjectId::new()));
    let ok = f.app.approve_run(p.run.clone(), false).await.unwrap();
    assert_eq!(
        f.app
            .terminal_run_approved(other_tid.to_string(), ok.token)
            .await
            .unwrap_err()
            .code(),
        "approval_required"
    );
    // A local terminal has no SSH host. An approval for a remote host must
    // never be reused to execute that command on this computer.
    let local_tid = uuid::Uuid::new_v4();
    f.fake.terminals.lock().unwrap().insert(local_tid, None);
    let ok = f.app.approve_run(p.run.clone(), false).await.unwrap();
    assert_eq!(
        f.app
            .terminal_run_approved(local_tid.to_string(), ok.token)
            .await
            .unwrap_err()
            .code(),
        "approval_required"
    );
    assert!(f.fake.writes.lock().unwrap().is_empty());
    let (unlocked, ai) = f.app.ai_session().await.unwrap();
    let (_, host) = AppCore::ai_context(
        &unlocked,
        &ai,
        &AiContextOptionsDto {
            terminal_id: Some(local_tid.to_string()),
            ..Default::default()
        },
        None,
    )
    .unwrap();
    assert_eq!(host, None, "local context cannot inherit an SSH host");

    let ok = f.app.approve_run(p.run.clone(), false).await.unwrap();
    f.app
        .terminal_run_approved(tid.to_string(), ok.token)
        .await
        .unwrap();
    assert_eq!(
        f.fake.writes.lock().unwrap().clone(),
        vec![(tid, b"df -h /var/lib/postgresql\r".to_vec())]
    );

    // A destructive proposal needs the confirmation before anything runs.
    f.mock
        .push_chat(r#"{"command": "dropdb billing", "risk_suggestion": "destructive"}"#);
    let p = f
        .app
        .ai_generate_command(None, "remove the billing db".into(), None, ctx)
        .await
        .unwrap();
    assert_eq!(
        f.app
            .approve_run(p.run.clone(), false)
            .await
            .unwrap_err()
            .code(),
        "confirmation_required"
    );
    assert_eq!(f.fake.execs.lock().unwrap().len(), 1);
    let ok = f.app.approve_run(p.run, true).await.unwrap();
    f.app.exec_approved(ok.token).await.unwrap();
    assert_eq!(f.fake.execs.lock().unwrap()[1].1, "dropdb billing");
    f.app.shutdown().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn fix_last_error_reads_terminal_hooks_through_the_sanitizer() {
    let f = fixture(PrivacyProfile::Standard).await;
    let hid = parse_id("id", &f.host.id).unwrap();
    let tid = uuid::Uuid::new_v4();
    f.fake.terminals.lock().unwrap().insert(tid, Some(hid));
    *f.fake.last_command.lock().unwrap() =
        Some("PGPASSWORD=HookPw-canary-7781 psql -h db -U app bilSing".into());
    *f.fake.last_error.lock().unwrap() =
        Some("psql: error: FATAL: database \"bilSing\" does not exist".into());
    f.mock.push_chat(r#"{"command": "psql -h db -U app billing", "diagnosis": "typo in the database name", "risk_suggestion": "read_only"}"#);
    let p = f
        .app
        .ai_fix_last_error(None, tid.to_string(), None)
        .await
        .unwrap();
    assert_eq!(p.command, "psql -h db -U app billing");
    assert_eq!(p.diagnosis.as_deref(), Some("typo in the database name"));
    assert_eq!(
        p.run.host_id.as_deref(),
        Some(f.host.id.as_str()),
        "terminal's host"
    );
    let sent = f.mock.requests().last().unwrap().text.clone();
    assert!(
        sent.contains("does not exist") && sent.contains("bilSing"),
        "{sent}"
    );
    assert!(
        !sent.contains("HookPw-canary-7781"),
        "password in the last command leaked"
    );
    assert!(p.redactions.passwords >= 1);

    // Unknown terminal → not found; no failed command → invalid input.
    assert_eq!(
        f.app
            .ai_fix_last_error(None, uuid::Uuid::new_v4().to_string(), None)
            .await
            .unwrap_err()
            .code(),
        "not_found"
    );
    *f.fake.last_command.lock().unwrap() = None;
    *f.fake.last_error.lock().unwrap() = None;
    assert_eq!(
        f.app
            .ai_fix_last_error(None, tid.to_string(), None)
            .await
            .unwrap_err()
            .code(),
        "invalid_input"
    );

    // Explain with no command uses the selection passed by the UI.
    f.mock.push_chat(r#"{"summary": "lists files"}"#);
    let e = f
        .app
        .ai_explain_command(
            None,
            String::new(),
            None,
            AiContextOptionsDto {
                terminal_id: Some(tid.to_string()),
                selected_text: Some("ls -la /etc".into()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(e.summary, "lists files");
    assert_eq!(e.local_risk.level, RiskLevel::ReadOnly);
    assert!(f
        .mock
        .requests()
        .last()
        .unwrap()
        .text
        .contains("ls -la /etc"));
    f.app.shutdown().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn context_provider_exposes_no_credentials() {
    let f = fixture(PrivacyProfile::Standard).await;
    let cred = f
        .app
        .add_password_credential(
            "root".into(),
            Some("root".into()),
            "CtxPw-canary-1234".into(),
        )
        .await
        .unwrap();
    let mut h = f.app.get_host(f.host.id.clone()).await.unwrap();
    h.credential_id = Some(cred.id.clone());
    h.metadata.insert("os".into(), "Debian 12".into());
    h.metadata.insert("shell".into(), "zsh".into());
    let h = f.app.save_host(h).await.unwrap();
    let hid = parse_id("id", &h.id).unwrap();
    f.app
        .save_snippet(SnippetDto {
            package_name: None,
            catalog_id: None,
            id: String::new(),
            name: "Vacuum".into(),
            description: "maintenance".into(),
            snippet_type: SnippetType::Postgresql,
            shell: None,
            template: "VACUUM ANALYZE;".into(),
            variables: Vec::new(),
            tags: Vec::new(),
            risk_level: RiskLevel::Modifying,
            source: SnippetSource::User,
            created_by_device_id: None,
            last_used_at_ms: None,
            usage_count: 0,
            created_at_ms: 0,
            updated_at_ms: 0,
        })
        .await
        .unwrap();
    let (u, ai) = f.app.ai_session().await.unwrap();
    let index = ai.fresh_index().await.unwrap();
    for idx in [None, Some(index)] {
        let (ctx, host) = AppCore::ai_context(
            &u,
            &ai,
            &AiContextOptionsDto {
                host_id: Some(h.id.clone()),
                ..Default::default()
            },
            idx,
        )
        .unwrap();
        assert_eq!(host, Some(hid));
        let hc = ctx.get_host_context(hid).await.unwrap();
        assert_eq!(hc.os.as_deref(), Some("Debian 12"));
        assert_eq!(hc.shell.as_deref(), Some("zsh"));
        let json = serde_json::to_string(&hc).unwrap();
        assert!(
            !json.contains(&cred.id) && !json.contains("CtxPw-canary-1234"),
            "{json}"
        );
        let snippets = ctx.search_snippets("vacuum", 5).await;
        assert_eq!(snippets.len(), 1);
        assert!(ctx.get_last_command().await.is_none(), "no terminal chosen");
        assert!(ctx.get_selected_terminal_text().await.is_none());
    }
    let kb = AppAiContext {
        working: u.working().clone(),
        index: ai.index_if_open(),
        backend: ai.backend(),
        terminal: None,
        selected_text: None,
    }
    .search_local_kb("pg-main", 5)
    .await;
    assert_eq!(kb[0].id, hid);
    assert!(!kb[0].body.contains("CtxPw-canary-1234"));
    f.app.shutdown().await.unwrap();
}

#[test]
fn secret_placeholders_are_found() {
    assert_eq!(
        secret_placeholders(
            "mysql -p<PASSWORD_1> <IP_1> <SECRET_12> <PASSWORD_1> <x_1> <PASSWORD_>"
        ),
        vec!["<PASSWORD_1>", "<SECRET_12>"]
    );
    assert_eq!(
        secret_placeholders("<PRIVATE_KEY_2>"),
        vec!["<PRIVATE_KEY_2>"]
    );
    assert!(secret_placeholders("a < b > c").is_empty());
}

#[test]
fn ai_errors_map_to_stable_codes() {
    let cases: Vec<(AiError, &str)> = vec![
        (AiError::Auth { status: 401 }, "ai_auth_failed"),
        (AiError::Timeout, "ai_unavailable"),
        (AiError::Connect("refused".into()), "ai_unavailable"),
        (AiError::ModelNotFound("m".into()), "ai_provider"),
        (
            AiError::Http {
                status: 500,
                message: "x".into(),
            },
            "ai_provider",
        ),
        (AiError::Cancelled, "cancelled"),
        (AiError::Unsupported("embeddings"), "unsupported"),
        (AiError::Config("bad url".into()), "invalid_input"),
        (
            AiError::RateLimited {
                retry_after_secs: Some(3),
            },
            "rate_limited",
        ),
        (AiError::InvalidInput("empty".into()), "invalid_input"),
    ];
    for (e, code) in cases {
        assert_eq!(AppError::from(e).code(), code);
    }
    assert_eq!(
        policy_error(PolicyError::ConfirmationRequired(RiskLevel::Destructive)).code(),
        "confirmation_required"
    );
    assert!(
        policy_error(PolicyError::ConfirmationRequired(RiskLevel::Destructive))
            .message()
            .contains("destructive")
    );
}
