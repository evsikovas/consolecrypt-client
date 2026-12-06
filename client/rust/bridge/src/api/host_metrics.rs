//! Fixed live metrics for a saved Host. No Monitoring product API.
use crate::{api::error::BridgeError, frb_generated::StreamSink, state::with_core};
pub async fn host_metrics_watch(
    request_json: String,
    sink: StreamSink<String>,
) -> Result<(), BridgeError> {
    let samples = sink.clone();
    let result = with_core(move |core| async move {
        core.host_metrics_watch(&request_json, move |sample| samples.add(sample.to_string()).is_ok())
            .await?;
        Ok(())
    })
    .await;
    // FRB starts a StreamSink call from an unawaited Dart future. Deliver a
    // producer error on the subscribed stream, including errors during logout.
    if let Err(error) = result {
        let frame = serde_json::json!({"error": {
            "code": error.code, "message": error.message,
            "reason": error.reason, "details": error.details,
        }});
        let _ = sink.add(frame.to_string());
    }
    Ok(())
}
pub async fn host_metrics_cancel(operation_id: String) -> Result<(), BridgeError> {
    with_core(move |core| async move { Ok(core.host_metrics_cancel(operation_id).await?) }).await
}
