mod common;

use cc_app_core::AccountMode;
use cc_sync_core::mock::MockServer;
use common::{ACCOUNT_PASSWORD, PASSPHRASE};
use serde_json::json;

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn folders_sync_between_distinct_profiles_and_survive_legacy_settings_edits() {
    let server = MockServer::start().await;
    let tmp = tempfile::tempdir().unwrap();
    let a = common::app(&tmp.path().join("a"));
    let b = common::app(&tmp.path().join("b"));
    for (app, mode) in [(&a, AccountMode::Register), (&b, AccountMode::Login)] {
        app.create_synced_profile(
            "Work".into(),
            server.url().to_string(),
            "sidebar@example.org".into(),
            ACCOUNT_PASSWORD.into(),
            mode,
        )
        .await
        .unwrap();
    }
    let kit = a.create_vault(PASSPHRASE.into()).await.unwrap();
    let mut first = a.get_vault_settings().await.unwrap();
    assert!(first.navigation_layout.is_none());
    let layout = json!({
        "version":2, "order":["docker","hosts"], "visibility":{"hosts":false},
        "groups":[{"id":"ops","name":"Сервера","icon":"nf:f1234","collapsed":true}],
        "membership":{"docker":"ops"},
        "appearance":{"mode":"dark","accent":0x7c5cfc,"background":0x16324f},
        "infrastructure":{"version":1,"order":["sftp","hosts"],"visibility":{"hosts":true,"sftp":true,"docker":false}}
    });
    first.navigation_layout = Some(layout.clone());
    first.edit_navigation = true;
    a.save_vault_settings(first.clone()).await.unwrap();
    // Retrying an accepted migration has the same result.
    a.save_vault_settings(first.clone()).await.unwrap();
    a.sync_now().await.unwrap();
    b.join_vault_with_passphrase(kit.vault_id.clone(), PASSPHRASE.into())
        .await
        .unwrap();
    b.sync_now().await.unwrap();
    let second = b.get_vault_settings().await.unwrap();
    assert_eq!(second.navigation_layout.as_ref(), Some(&layout));
    assert_ne!(second.navigation_profile, first.navigation_profile);
    assert!(b.save_vault_settings(first.clone()).await.is_err());
    let mut legacy = second.clone();
    legacy.navigation_layout = None;
    legacy.navigation_profile = None;
    legacy.navigation_revision = None;
    legacy.vault_name = "Renamed".into();
    assert_eq!(
        b.save_vault_settings(legacy)
            .await
            .unwrap()
            .navigation_layout,
        Some(layout)
    );

    let reset = json!({
        "version":1, "visibility":{},
        "appearance":{"mode":"system","accent":null,"background":null},
        "infrastructure":{"version":1,"order":["editor","hosts"],"visibility":{"editor":true,"hosts":false}}
    });
    let mut change = second;
    change.navigation_layout = Some(reset.clone());
    change.edit_navigation = true;
    b.save_vault_settings(change).await.unwrap();
    b.sync_now().await.unwrap();
    a.sync_now().await.unwrap();
    a.lock().await.unwrap();
    a.unlock_with_passphrase(PASSPHRASE.into()).await.unwrap();
    assert_eq!(
        a.get_vault_settings().await.unwrap().navigation_layout,
        Some(reset)
    );
    assert!(
        a.save_vault_settings(first).await.is_err(),
        "stale migration must not resurrect a reset"
    );

    b.shutdown().await.unwrap();
    a.shutdown().await.unwrap();
}
