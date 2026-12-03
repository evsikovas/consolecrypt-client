mod common;

use cc_app_core::AccountMode;
use cc_sync_core::mock::MockServer;
use common::{ACCOUNT_PASSWORD, PASSPHRASE};
use serde_json::json;

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn queue_logins_travel_with_the_vault_and_stay_bound_to_the_broker() {
    let server = MockServer::start().await;
    let tmp = tempfile::tempdir().unwrap();
    let a = common::app(&tmp.path().join("a"));
    let b = common::app(&tmp.path().join("b"));
    let mut profiles = Vec::new();
    for (app, mode) in [(&a, AccountMode::Register), (&b, AccountMode::Login)] {
        let account = app
            .create_synced_profile(
                "Work".into(),
                server.url().to_string(),
                "queues@example.org".into(),
                ACCOUNT_PASSWORD.into(),
                mode,
            )
            .await
            .unwrap();
        profiles.push(account.profile.id);
    }
    let kit = a.create_vault(PASSPHRASE.into()).await.unwrap();
    let scope_a = format!("{}/{}", profiles[0], kit.vault_id);
    let scope_b = format!("{}/{}", profiles[1], kit.vault_id);
    let kafka = json!({"kind":"kafka","host":"kafka.test","port":9092,"tls":false});
    let rabbit =
        json!({"kind":"rabbitmq","host":"rabbit.test","port":15671,"tls":true,"username":"reader"});
    for _ in 0..2 {
        a.save_queue_credential(
            &scope_a,
            None,
            "Orders".into(),
            &kafka.to_string(),
            None,
            true,
        )
        .await
        .unwrap();
    }
    a.save_queue_credential(
        &scope_a,
        None,
        "Delivery".into(),
        &rabbit.to_string(),
        Some("test-password".into()),
        false,
    )
    .await
    .unwrap();
    a.sync_now().await.unwrap();
    b.join_vault_with_passphrase(kit.vault_id.clone(), PASSPHRASE.into())
        .await
        .unwrap();
    b.sync_now().await.unwrap();
    let records = b.list_credentials().await.unwrap();
    assert_eq!(records.iter().filter(|c| c.queue.is_some()).count(), 2);
    let delivery = records.iter().find(|c| c.name == "Delivery").unwrap();
    assert_eq!(
        b.reveal_credential_secret(delivery.id.clone())
            .await
            .unwrap()
            .value,
        "test-password"
    );
    assert!(!serde_json::to_string(&delivery)
        .unwrap()
        .contains("test-password"));
    let orders = records.iter().find(|c| c.name == "Orders").unwrap();
    assert!(!orders.has_secret);
    let mut other = rabbit.clone();
    other["host"] = json!("elsewhere.test");
    let wrong = json!({"scope":scope_b,"credential_id":delivery.id,"broker":other});
    assert!(b
        .queue_connect(&wrong.to_string(), "".into())
        .await
        .is_err());
    assert!(b
        .save_queue_credential(
            &scope_a,
            Some(&delivery.id),
            "Stale".into(),
            &other.to_string(),
            None,
            false
        )
        .await
        .is_err());
    b.save_queue_credential(
        &scope_b,
        Some(&delivery.id),
        "Moved".into(),
        &other.to_string(),
        None,
        false,
    )
    .await
    .unwrap();
    b.delete_credential(orders.id.clone()).await.unwrap();
    b.sync_now().await.unwrap();
    a.sync_now().await.unwrap();
    a.save_queue_credential(
        &scope_a,
        None,
        "Orders".into(),
        &kafka.to_string(),
        None,
        true,
    )
    .await
    .unwrap();
    let remaining: Vec<_> = a
        .list_credentials()
        .await
        .unwrap()
        .into_iter()
        .filter(|c| c.queue.is_some())
        .collect();
    assert_eq!(remaining.len(), 1);
    assert_eq!(remaining[0].name, "Moved");
    assert!(!remaining[0].has_secret);

    b.shutdown().await.unwrap();
    a.shutdown().await.unwrap();
}

#[tokio::test]
#[ignore = "requires an isolated RabbitMQ Management broker"]
async fn migrated_login_is_remembered_after_authentication_and_used_on_reconnect() {
    let dir = tempfile::tempdir().unwrap();
    let app = common::app(dir.path());
    let local = app
        .create_local_profile("Queue test".into(), PASSPHRASE.into())
        .await
        .unwrap();
    let vault = local.recovery_kit.unwrap().vault_id.clone();
    let scope = format!("{}/{}", local.profile.id, vault);
    let broker = json!({
        "kind":"rabbitmq","host":"127.0.0.1","tls":false,
        "port":std::env::var("CC_QUEUE_RABBIT_PORT").unwrap().parse::<u16>().unwrap(),
        "username":std::env::var("CC_QUEUE_RABBIT_USER").unwrap()
    });
    app.save_queue_credential(&scope, None, "Test".into(), &broker.to_string(), None, true)
        .await
        .unwrap();
    let credential = app
        .list_credentials()
        .await
        .unwrap()
        .into_iter()
        .find(|c| c.queue.is_some())
        .unwrap();
    let connect =
        json!({"scope":scope, "broker":broker, "credential_id":credential.id}).to_string();
    assert!(app
        .queue_connect(&connect, "incorrect-password".into())
        .await
        .is_err());
    assert!(
        !app.get_credential(credential.id.clone())
            .await
            .unwrap()
            .has_secret
    );
    let password = std::env::var("CC_QUEUE_RABBIT_PASSWORD").unwrap();
    let first = app.queue_connect(&connect, password.into()).await.unwrap();
    app.queue_disconnect(&first).await.unwrap();
    assert!(
        app.get_credential(credential.id.clone())
            .await
            .unwrap()
            .has_secret
    );
    app.lock().await.unwrap();
    app.unlock_with_passphrase(PASSPHRASE.into()).await.unwrap();
    let second = app.queue_connect(&connect, "".into()).await.unwrap();
    let overview = app
        .queue_inspect(&second, r#"{"op":"rabbit_overview"}"#)
        .await
        .unwrap();
    assert!(
        serde_json::from_str::<serde_json::Value>(&overview).unwrap()[0]["rabbitmq_version"]
            .is_string()
    );
    app.queue_disconnect(&second).await.unwrap();

    app.shutdown().await.unwrap();
}
