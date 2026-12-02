//! Native remote storage sessions belong to the currently unlocked vault.
use crate::{
    api::error::BridgeError,
    state::{secret_string, with_core},
};

/// Seal an S3 access key for the specified profile and destination.
pub async fn remote_files_seal_access_key(
    config_json: String,
    password: Vec<u8>,
) -> Result<String, BridgeError> {
    let secret = secret_string("password", password)?.into();
    with_core(move |core| async move {
        Ok(core
            .remote_files_seal_access_key(&config_json, secret)
            .await?)
    })
    .await
}

pub async fn remote_files_connect(
    config_json: String,
    password: Vec<u8>,
) -> Result<String, BridgeError> {
    let secret = secret_string("password", password)?.into();
    with_core(move |core| async move { Ok(core.remote_files_connect(&config_json, secret).await?) })
        .await
}
pub async fn remote_files_execute(
    session_id: String,
    request_json: String,
) -> Result<String, BridgeError> {
    with_core(move |core| async move {
        Ok(core
            .remote_files_execute(&session_id, &request_json)
            .await?)
    })
    .await
}
pub async fn remote_files_disconnect(session_id: String) -> Result<(), BridgeError> {
    with_core(move |core| async move { Ok(core.remote_files_disconnect(&session_id).await?) }).await
}
