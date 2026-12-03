mod common;

use common::PASSPHRASE;
use serde_json::{json, Value};

async fn verify(target: Value, secret: String, live: bool) {
    let temp = tempfile::tempdir().unwrap();
    let app = common::app(temp.path());
    let local = app
        .create_local_profile("Files".into(), PASSPHRASE.into())
        .await
        .unwrap();
    let scope = format!(
        "{}/{}",
        local.profile.id,
        local.recovery_kit.as_ref().unwrap().vault_id
    );
    let mut request = json!({"scope":scope, "connection":target});
    if live {
        let id = app
            .remote_files_connect(&request.to_string(), "incorrect-test-signature".into())
            .await
            .unwrap();
        let result = app
            .remote_files_execute(&id, r#"{"op":"list","path":""}"#)
            .await;
        app.remote_files_disconnect(&id).await.unwrap();
        assert!(
            result.is_err(),
            "fixture must reject an incorrect signature"
        );
    }
    let sealed = app
        .remote_files_seal_access_key(&request.to_string(), secret.clone().into())
        .await
        .unwrap();
    assert!(!sealed.contains(&secret));
    request["sealed_access_key"] = Value::String(sealed.clone());
    app.close_profile().await.unwrap();
    app.open_profile(local.profile.id.clone()).await.unwrap();
    assert!(app
        .remote_files_connect(&request.to_string(), "".into())
        .await
        .is_err());
    app.unlock_with_passphrase(PASSPHRASE.into()).await.unwrap();
    assert!(app
        .remote_files_connect(&request.to_string(), "unrelated-inline-key".into())
        .await
        .is_err());
    let id = app
        .remote_files_connect(&request.to_string(), "".into())
        .await
        .unwrap();
    if live {
        let listing = app
            .remote_files_execute(&id, r#"{"op":"list","path":""}"#)
            .await
            .unwrap();
        assert!(serde_json::from_str::<Value>(&listing).unwrap()["entries"].is_array());
    }
    app.remote_files_disconnect(&id).await.unwrap();

    for (field, changed) in [
        ("endpoint", "https://other.invalid"),
        ("access_key", "other-account"),
        ("bucket", "other-bucket"),
        ("region", "other-region"),
        ("kind", "ceph"),
    ] {
        let mut other = request.clone();
        other["connection"][field] = json!(changed);
        assert!(
            app.remote_files_connect(&other.to_string(), "".into())
                .await
                .is_err(),
            "{field}"
        );
    }
    let mut tampered: Value = serde_json::from_str(&sealed).unwrap();
    tampered["ciphertext"] = json!("broken");
    request["sealed_access_key"] = json!(tampered.to_string());
    assert!(app
        .remote_files_connect(&request.to_string(), "".into())
        .await
        .is_err());
    let other = app
        .create_local_profile("Another".into(), PASSPHRASE.into())
        .await
        .unwrap();
    request["scope"] = json!(format!(
        "{}/{}",
        other.profile.id,
        other.recovery_kit.as_ref().unwrap().vault_id
    ));
    request["sealed_access_key"] = json!(sealed);
    assert!(app
        .remote_files_connect(&request.to_string(), "".into())
        .await
        .is_err());

    app.shutdown().await.unwrap();
}

#[tokio::test]
async fn reopens_only_for_the_original_profile_and_storage_target() {
    verify(
        json!({"kind":"minio", "endpoint":"https://storage.invalid", "region":"us-east-1",
        "bucket":"project", "access_key":"reader"}),
        "  sample key  ".into(),
        false,
    )
    .await;
}

#[tokio::test]
#[ignore = "requires an S3-compatible bucket and credentials"]
async fn reopens_and_lists_a_bucket_with_the_saved_key() {
    let env = |name| std::env::var(name).unwrap();
    verify(
        json!({"kind":"rustfs", "endpoint":env("CC_TEST_S3_ENDPOINT"), "region":"us-east-1",
        "bucket":env("CC_TEST_S3_BUCKET"), "access_key":env("CC_TEST_S3_USER")}),
        env("CC_TEST_S3_SECRET"),
        true,
    )
    .await;
}
