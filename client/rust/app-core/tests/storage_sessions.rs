mod common;

use cc_app_core::{AppCore, AppError};
use common::PASSPHRASE;
use serde_json::{json, Value};

const ROOT: &str = r#"{"op":"list","path":""}"#;

async fn profile(app: &AppCore, name: &str) -> (String, String) {
    let profile = app
        .create_local_profile(name.into(), PASSPHRASE.into())
        .await
        .unwrap();
    let scope = format!(
        "{}/{}",
        profile.profile.id,
        profile.recovery_kit.as_ref().unwrap().vault_id
    );
    (profile.profile.id.clone(), scope)
}

fn remote_error(error: AppError, expected: &str) {
    assert!(
        matches!(error, AppError::InvalidInput { field, reason } if field == "remote_files" && reason == expected)
    );
}

#[tokio::test]
async fn closing_a_storage_session_frees_one_slot_and_old_handles_cannot_cross_profiles() {
    let temp = tempfile::tempdir().unwrap();
    let app = common::app(temp.path());
    let (original, scope) = profile(&app, "First").await;
    let request =
        json!({"scope": scope, "connection": {"kind":"s3","endpoint":"https://storage.invalid",
        "region":"us-east-1","bucket":"example","access_key":"reader"}})
        .to_string();
    let open = || app.remote_files_connect(&request, "test-key".into());
    let mut ids = Vec::new();
    for _ in 0..8 {
        ids.push(open().await.unwrap());
    }
    remote_error(open().await.unwrap_err(), "limit");
    app.remote_files_disconnect(&ids[0]).await.unwrap();
    app.remote_files_disconnect(&ids[0]).await.unwrap();
    remote_error(
        app.remote_files_execute(&ids[0], ROOT).await.unwrap_err(),
        "closed",
    );
    ids[0] = open().await.unwrap();
    remote_error(open().await.unwrap_err(), "limit");
    app.lock().await.unwrap();
    assert!(matches!(
        app.remote_files_execute(&ids[0], ROOT).await,
        Err(AppError::VaultLocked)
    ));
    app.unlock_with_passphrase(PASSPHRASE.into()).await.unwrap();
    for id in &ids {
        remote_error(
            app.remote_files_execute(id, ROOT).await.unwrap_err(),
            "closed",
        );
    }
    let first = open().await.unwrap();
    let second = open().await.unwrap();
    let _ = profile(&app, "Second").await;
    remote_error(open().await.unwrap_err(), "closed");
    for id in [&first, &second] {
        remote_error(
            app.remote_files_execute(id, ROOT).await.unwrap_err(),
            "closed",
        );
    }
    app.open_profile(original).await.unwrap();
    app.unlock_with_passphrase(PASSPHRASE.into()).await.unwrap();
    for id in [&first, &second] {
        remote_error(
            app.remote_files_execute(id, ROOT).await.unwrap_err(),
            "closed",
        );
    }
    let fresh = open().await.unwrap();
    app.remote_files_disconnect(&fresh).await.unwrap();

    app.shutdown().await.unwrap();
}

#[tokio::test]
#[ignore = "requires a live S3-compatible bucket"]
async fn two_tabs_browse_the_same_bucket_independently() {
    let env = |name| std::env::var(name).unwrap();
    let temp = tempfile::tempdir().unwrap();
    let app = common::app(temp.path());
    let (_, scope) = profile(&app, "Storage").await;
    let target = json!({"kind":"rustfs","endpoint":env("CC_TEST_S3_ENDPOINT"),"region":"us-east-1",
        "bucket":env("CC_TEST_S3_BUCKET"),"access_key":env("CC_TEST_S3_USER")});
    app.save_storage_credential(
        &scope,
        None,
        "RustFS".into(),
        &target.to_string(),
        Some(env("CC_TEST_S3_SECRET").into()),
        false,
        None,
    )
    .await
    .unwrap();
    let id = app.list_credentials().await.unwrap().pop().unwrap().id;
    let request = json!({"scope":scope, "connection":target, "credential_id":id}).to_string();
    let open = || app.remote_files_connect(&request, "".into());
    let (first, second) = tokio::try_join!(open(), open()).unwrap();
    assert_ne!(first, second);
    let (root, subdir) = tokio::try_join!(
        app.remote_files_execute(&first, ROOT),
        app.remote_files_execute(&second, r#"{"op":"list","path":"documents"}"#)
    )
    .unwrap();
    for response in [root, subdir] {
        assert!(serde_json::from_str::<Value>(&response).unwrap()["entries"].is_array());
    }
    app.remote_files_disconnect(&first).await.unwrap();
    remote_error(
        app.remote_files_execute(&first, ROOT).await.unwrap_err(),
        "closed",
    );
    let remaining = app.remote_files_execute(&second, ROOT).await.unwrap();
    assert!(serde_json::from_str::<Value>(&remaining).unwrap()["entries"].is_array());
    app.remote_files_disconnect(&second).await.unwrap();

    app.shutdown().await.unwrap();
}
