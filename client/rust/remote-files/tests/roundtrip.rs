use cc_remote_files::{Connection, Error, Request, Storage};
use serde_json::{json, Value};

async fn op(client: &Storage, req: Value) -> Result<Value, Error> {
    client
        .execute(serde_json::from_value::<Request>(req).unwrap())
        .await
}

async fn check(config: Value, secret: String) {
    let c = Storage::connect(
        serde_json::from_value::<Connection>(config).unwrap(),
        secret.into(),
    )
    .await
    .unwrap();
    let folder = format!("cc-test-{}", uuid::Uuid::new_v4());
    let filename = "notes + 100% # 检查.txt";
    let key = format!("{folder}/{filename}");
    let listing = op(&c, json!({"op":"list","path":""})).await.unwrap();
    assert!(listing["entries"].is_array());
    op(&c, json!({"op":"mkdir","path":folder})).await.unwrap();
    let temp = tempfile::tempdir().unwrap();
    let local = temp.path().join("input");
    let dest = temp.path().join("output");
    std::fs::write(&local, "first").unwrap();
    let put = json!({"op":"upload","local":local,"path":key});
    op(&c, put.clone()).await.unwrap();
    assert_eq!(op(&c, put.clone()).await, Err(Error::Exists));
    let listing = op(&c, json!({"op":"list","path":folder})).await.unwrap();
    assert_eq!(listing["entries"][0]["name"], filename);
    assert_eq!(
        op(&c, json!({"op":"preview","path":key})).await.unwrap(),
        "first"
    );
    assert!(
        op(&c, json!({"op":"delete","directory":true,"path":folder}))
            .await
            .is_err()
    );
    let data: Vec<_> = (0..1_500_000).map(|i| (i % 251) as u8).collect();
    std::fs::write(&local, &data).unwrap();
    op(
        &c,
        json!({"op":"upload","local":local,"path":key,"replace":true}),
    )
    .await
    .unwrap();
    let get = json!({"op":"download","local":dest,"path":key});
    op(&c, get.clone()).await.unwrap();
    assert_eq!(std::fs::read(&dest).unwrap(), data);
    assert_eq!(op(&c, get).await, Err(Error::Exists));
    assert_eq!(
        op(&c, json!({"op":"preview","path":key})).await,
        Err(Error::Preview)
    );
    for path in ["../outside", "/absolute", "a//b", "a/./b", r"a\b"] {
        assert_eq!(
            op(&c, json!({"op":"delete","path":path,"directory":false})).await,
            Err(Error::Invalid)
        );
    }
    op(&c, json!({"op":"delete","directory":false,"path":key}))
        .await
        .unwrap();
    op(&c, json!({"op":"delete","directory":true,"path":folder}))
        .await
        .unwrap();
}

#[tokio::test]
#[ignore = "requires a disposable S3-compatible service on loopback"]
async fn object_storage() {
    use rusty_s3::{Bucket, Credentials, S3Action, UrlStyle};
    let endpoint = format!(
        "http://127.0.0.1:{}",
        std::env::var("CC_TEST_S3_PORT").unwrap()
    );
    let bucket_name = format!("cc-{}", uuid::Uuid::new_v4());
    let key = "ccfixture";
    let secret = std::env::var("CC_TEST_S3_SECRET").unwrap();
    let bucket = Bucket::new(
        endpoint.parse().unwrap(),
        UrlStyle::Path,
        bucket_name.clone(),
        "us-east-1",
    )
    .unwrap();
    let credentials = Credentials::new(key, &secret);
    let url = bucket
        .create_bucket(&credentials)
        .sign(std::time::Duration::from_secs(60));
    let response = reqwest::Client::new()
        .put(url)
        .header("content-length", 0)
        .send()
        .await
        .unwrap();
    assert!(
        response.status().is_success(),
        "fixture bucket creation: {}",
        response.status()
    );
    for kind in ["s3", "rustfs", "minio", "ceph"] {
        check(json!({"kind":kind,"bucket":bucket_name,"endpoint":endpoint,"region":"us-east-1","access_key":key}),secret.clone()).await;
    }
}

#[tokio::test]
#[ignore = "requires a disposable writable NFSv3 export on loopback"]
async fn nfs_export() {
    check(
        json!({"kind":"nfs","host":"127.0.0.1","export":"/export","uid":1000,"gid":1000,
        "port":std::env::var("CC_TEST_NFS_PORT").unwrap().parse::<u16>().unwrap(),
        "mount_port":std::env::var("CC_TEST_MOUNT_PORT").unwrap().parse::<u16>().unwrap()}),
        String::new(),
    )
    .await;
}

#[tokio::test]
#[ignore = "requires a disposable writable SMB share on loopback"]
async fn smb_share() {
    let port = std::env::var("CC_TEST_SMB_PORT")
        .unwrap()
        .parse::<u16>()
        .unwrap();
    let config =
        json!({"kind":"smb","host":"127.0.0.1","port":port,"username":"cctest","share":"files"});
    let err = Storage::connect(
        serde_json::from_value(config.clone()).unwrap(),
        "bad-password".to_string().into(),
    )
    .await
    .err();
    assert_eq!(err, Some(Error::Denied));
    check(config, std::env::var("CC_TEST_SMB_SECRET").unwrap()).await;
}
