use crate::{AppError, AppResult};
use cc_ssh_core::SshSession;
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// One bounded request per authenticated StreamLocal channel. Session data uses a separate channel.
pub(super) async fn call(
    ssh: &SshSession,
    socket: &str,
    method: &str,
    params: Value,
) -> AppResult<Value> {
    let request = serde_json::to_vec(&json!({"id": 1, "method": method, "params": params}))
        .map_err(|_| AppError::invalid("session_agent", "invalid control request"))?;
    if request.len() > 65_536 {
        return Err(AppError::invalid(
            "session_agent",
            "control request is too large",
        ));
    }
    let mut stream = ssh.open_direct_streamlocal(socket).await?;
    stream.write_all(b"CCC2").await?;
    stream.write_u64_le(request.len() as u64).await?;
    stream.write_all(&request).await?;
    let length = stream.read_u32_le().await? as usize;
    if length == 0 || length > 8 * 1024 * 1024 {
        return Err(AppError::invalid(
            "session_agent",
            "invalid control response size",
        ));
    }
    let mut data = vec![0; length];
    stream.read_exact(&mut data).await?;
    let mut response: Value = serde_json::from_slice(&data)
        .map_err(|_| AppError::invalid("session_agent", "invalid control response"))?;
    if response["id"] != 1 || response["ok"] != true {
        return Err(AppError::invalid(
            "session_agent",
            "manager rejected the operation",
        ));
    }
    response
        .get_mut("result")
        .map(Value::take)
        .ok_or_else(|| AppError::invalid("session_agent", "missing control result"))
}
