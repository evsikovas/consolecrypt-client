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

/// One confirmed RabbitMQ operation. Password bytes use the secret bridge path.
pub async fn queue_rabbit_admin(
    session_id: String,
    operation_json: String,
    password: Option<Vec<u8>>,
) -> Result<String, BridgeError> {
    let password = password
        .map(|p| secret_string("password", p))
        .transpose()?
        .map(Into::into);
    with_core(move |core| async move {
        Ok(core
            .queue_rabbit_admin(&session_id, &operation_json, password)
            .await?)
    })
    .await
}
