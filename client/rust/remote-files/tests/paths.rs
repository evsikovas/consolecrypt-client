use cc_remote_files::{Connection, Error, Request, Storage};
use serde_json::json;

#[tokio::test]
async fn rejects_paths_outside_the_selected_root_before_network_io() {
    let c: Connection = serde_json::from_value(json!({"kind":"ceph","region":"us-east-1",
        "endpoint":"https://rgw.invalid","bucket":"test","access_key":"id"}))
    .unwrap();
    let storage = Storage::connect(c, "secret".into()).await.unwrap();
    for path in ["", "/", "../other", "x/../y", "x//y", r"x\y", "a\0b"] {
        let op =
            serde_json::from_value::<Request>(json!({"op":"delete","directory":true,"path":path}))
                .unwrap();
        assert_eq!(storage.execute(op).await, Err(Error::Invalid));
    }
}
