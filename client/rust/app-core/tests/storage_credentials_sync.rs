mod common;

use cc_app_core::{AccountMode, AppCore};
use cc_sync_core::mock::MockServer;
use common::{ACCOUNT_PASSWORD, PASSPHRASE};
use serde_json::{json, Value};

async fn migrate(app: &AppCore, scope: &str, name: &str, target: &Value, sealed: Option<&str>) {
    app.save_storage_credential(
        scope,
        None,
        name.into(),
        &target.to_string(),
        None,
        true,
        sealed,
    )
    .await
    .unwrap();
}

async fn check_storage_sync(target: Value, password: String, live: bool) {
    let server = MockServer::start().await;
    let tmp = tempfile::tempdir().unwrap();
    let a = common::app(&tmp.path().join("a"));
    let b = common::app(&tmp.path().join("b"));
    let account_a = a
        .create_synced_profile(
            "Work".into(),
            server.url().to_string(),
            "files@example.org".into(),
            ACCOUNT_PASSWORD.into(),
            AccountMode::Register,
        )
        .await
        .unwrap();
    let account_b = b
        .create_synced_profile(
            "Work".into(),
            server.url().to_string(),
            "files@example.org".into(),
            ACCOUNT_PASSWORD.into(),
            AccountMode::Login,
        )
        .await
        .unwrap();
    let kit = a.create_vault(PASSPHRASE.into()).await.unwrap();
    let scope_a = format!("{}/{}", account_a.profile.id, kit.vault_id);
    let scope_b = format!("{}/{}", account_b.profile.id, kit.vault_id);
    b.join_vault_with_passphrase(kit.vault_id.clone(), PASSPHRASE.into())
        .await
        .unwrap();
    server.set_offline(true);
    let raw = json!({"scope":scope_a,"connection":target}).to_string();
    let sealed = a
        .remote_files_seal_access_key(&raw, password.clone().into())
        .await
        .unwrap();
    let mut changed = target.clone();
    changed["endpoint"] = json!("https://other.invalid");
    assert!(a
        .save_storage_credential(
            &scope_a,
            None,
            "Misbound".into(),
            &changed.to_string(),
            None,
            true,
            Some(&sealed)
        )
        .await
        .is_err());
    migrate(&a, &scope_a, "Reports", &target, Some(&sealed)).await;
    migrate(&a, &scope_a, "Reports", &target, Some(&sealed)).await;
    let b_seal = if live {
        Some(
            b.remote_files_seal_access_key(
                &json!({"scope":scope_b,"connection":target}).to_string(),
                password.clone().into(),
            )
            .await
            .unwrap(),
        )
    } else {
        None
    };
    migrate(&b, &scope_b, "Reports", &target, b_seal.as_deref()).await;
    let nfs = json!({"kind":"nfs","host":"nas.test","export":"/docs","uid":1000,"gid":1000});
    migrate(&a, &scope_a, "NFS", &nfs, None).await;
    let smb =
        json!({"kind":"smb","host":"nas.test","share":"docs","domain":"LAB","username":"reader"});
    a.save_storage_credential(
        &scope_a,
        None,
        "SMB".into(),
        &smb.to_string(),
        Some("smb-test-pass".into()),
        false,
        None,
    )
    .await
    .unwrap();
    server.set_offline(false);
    // The device without a local secret can reach the server first.
    b.sync_now().await.unwrap();
    a.sync_now().await.unwrap();
    b.sync_now().await.unwrap();
    b.close_profile().await.unwrap();
    b.open_profile(account_b.profile.id.clone()).await.unwrap();
    b.unlock_with_passphrase(PASSPHRASE.into()).await.unwrap();
    migrate(&b, &scope_b, "Reports", &target, None).await;
    let another = b
        .remote_files_seal_access_key(
            &json!({"scope":scope_b,"connection":target}).to_string(),
            "different local key".into(),
        )
        .await
        .unwrap();
    assert!(
        b.save_storage_credential(
            &scope_b,
            None,
            "Reports".into(),
            &target.to_string(),
            None,
            true,
            Some(&another)
        )
        .await
        .is_err(),
        "a conflicting legacy key must remain available for retry"
    );
    let rows = b.list_credentials().await.unwrap();
    assert_eq!(rows.iter().filter(|c| c.storage.is_some()).count(), 3);
    let files = rows.iter().find(|c| c.name == "Reports").unwrap();
    assert_eq!(files.username.as_deref(), target["access_key"].as_str());
    assert!(files.has_secret);
    assert!(
        b.reveal_credential_secret(files.id.clone())
            .await
            .unwrap()
            .value
            == password,
        "restored key mismatch"
    );
    let meta = serde_json::to_string(files).unwrap();
    assert!(!meta.contains(&sealed) && !meta.contains(&password));
    let nfs_id = &rows.iter().find(|c| c.name == "NFS").unwrap().id;
    assert!(b.reveal_credential_secret(nfs_id.clone()).await.is_err());
    assert!(b
        .set_credential_password(nfs_id.clone(), "not-for-nfs".into())
        .await
        .is_err());
    let smb_entry = rows.iter().find(|c| c.name == "SMB").unwrap();
    assert_eq!(
        b.reveal_credential_secret(smb_entry.id.clone())
            .await
            .unwrap()
            .value,
        "smb-test-pass"
    );
    let wrong = json!({"scope":scope_b, "connection":changed, "credential_id":files.id});
    assert!(b
        .remote_files_connect(&wrong.to_string(), "".into())
        .await
        .is_err());
    let req = json!({"scope":scope_b, "connection":target, "credential_id":files.id}).to_string();
    assert!(b
        .remote_files_connect(&req, "ignore saved key".into())
        .await
        .is_err());
    let session = b.remote_files_connect(&req, "".into()).await.unwrap();
    if live {
        assert!(serde_json::from_str::<Value>(
            &b.remote_files_execute(&session, r#"{"op":"list","path":""}"#)
                .await
                .unwrap()
        )
        .unwrap()["entries"]
            .is_array());
    }
    b.remote_files_disconnect(&session).await.unwrap();
    assert!(b
        .save_storage_credential(
            &scope_a,
            Some(&files.id),
            "Wrong".into(),
            &target.to_string(),
            None,
            false,
            None
        )
        .await
        .is_err());
    assert!(b
        .save_host(common::host(
            "Wrong destination",
            "other.invalid",
            Some(&files.id)
        ))
        .await
        .is_err());
    // Two devices could have reused a local display name for different endpoints.
    migrate(&b, &scope_b, "Reports", &changed, None).await;
    b.save_storage_credential(
        &scope_b,
        Some(&files.id),
        "Renamed".into(),
        &target.to_string(),
        None,
        false,
        None,
    )
    .await
    .unwrap();
    assert!(b.get_credential(files.id.clone()).await.unwrap().has_secret);
    b.save_storage_credential(
        &scope_b,
        Some(&files.id),
        "Moved".into(),
        &changed.to_string(),
        None,
        false,
        None,
    )
    .await
    .unwrap();
    b.delete_credential(nfs_id.clone()).await.unwrap();
    b.sync_now().await.unwrap();
    a.sync_now().await.unwrap();
    migrate(&a, &scope_a, "Reports", &target, Some(&sealed)).await;
    migrate(&a, &scope_a, "NFS", &nfs, None).await;
    let final_rows = a.list_credentials().await.unwrap();
    assert!(final_rows.iter().all(|c| c.id != *nfs_id));
    let moved = final_rows.iter().find(|c| c.id == files.id).unwrap();
    assert_eq!(moved.name, "Moved");
    assert!(!moved.has_secret);
    assert_eq!(final_rows.iter().filter(|c| c.storage.is_some()).count(), 3);

    b.shutdown().await.unwrap();
    a.shutdown().await.unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn migrates_once_and_restores_bound_credentials_on_a_new_device() {
    check_storage_sync(json!({"kind":"minio","endpoint":"https://storage.invalid","region":"us-east-1","bucket":"reports","access_key":"reader"}), "  local sample  ".into(), false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires a live S3-compatible bucket"]
async fn second_device_lists_the_existing_bucket_with_migrated_key() {
    let env = |name| std::env::var(name).unwrap();
    check_storage_sync(json!({"kind":"rustfs","endpoint":env("CC_TEST_S3_ENDPOINT"),"region":"us-east-1","bucket":env("CC_TEST_S3_BUCKET"),"access_key":env("CC_TEST_S3_USER")}), env("CC_TEST_S3_SECRET"), true).await;
}
