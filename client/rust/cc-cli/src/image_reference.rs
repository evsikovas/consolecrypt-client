use crate::{CliError, R};

pub(crate) async fn pin(reference: &str) -> R<String> {
    cc_app_core::docker_image_reference::pin(reference)
        .await
        .map_err(|reason| CliError::Usage(reason.into()))
}
