//! Native broker sessions belong to the currently unlocked vault.
use crate::{
    api::error::BridgeError,
    state::{secret_string, with_core},
};

pub async fn queue_connect(config_json: String, password: Vec<u8>) -> Result<String, BridgeError> {
    let secret = secret_string("password", password)?.into();
    with_core(move |core| async move { Ok(core.queue_connect(&config_json, secret).await?) }).await
}
pub async fn queue_inspect(
    session_id: String,
    request_json: String,
) -> Result<String, BridgeError> {
    with_core(move |core| async move { Ok(core.queue_inspect(&session_id, &request_json).await?) })
        .await
}
pub async fn queue_disconnect(session_id: String) -> Result<(), BridgeError> {
    with_core(move |core| async move { Ok(core.queue_disconnect(&session_id).await?) }).await
}
