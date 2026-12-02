//! Personal sidebar layout. Older clients sync this opaque Secret without
//! interpreting or replacing it when they save the VaultSettings singleton.
use crate::{dto::VaultSettingsDto, session::Unlocked, AppError, AppResult};
use cc_models::{
    secret::{Secret, SecretKind, SecretValue},
    ObjectId, VaultObject,
};
use cc_protocol::VaultId;
use cc_storage_core::StoredObject;
use cc_sync_core::{ObjectCodec, SyncError};
use serde_json::Value;
use sha2::{Digest, Sha256};

const PREFIX: &str = "consolecrypt:sidebar-layout:v1\n";
const MAX_BYTES: usize = 256 * 1024;

fn object_id(vault: VaultId) -> ObjectId {
    let mut hash = Sha256::new();
    hash.update(b"consolecrypt/personal/sidebar-layout/v1\0");
    hash.update(vault.to_string().as_bytes());
    let mut id = [0; 16];
    id.copy_from_slice(&hash.finalize()[..16]);
    ObjectId::from_uuid(uuid::Uuid::from_bytes(id))
}

fn invalid() -> AppError {
    AppError::invalid("navigation_layout", "invalid sidebar layout")
}

fn read(u: &Unlocked, row: Option<&StoredObject>) -> AppResult<(Option<Value>, Option<String>)> {
    let Some(row) = row.filter(|r| !r.deleted) else {
        return Ok((None, None));
    };
    let payload = u.codec.decrypt_hinted(
        row.object_id,
        row.revision,
        row.body.as_ref().ok_or_else(invalid)?,
        row.kek_class_hint,
    )?;
    let VaultObject::Secret(secret) = payload.object else {
        return Err(invalid());
    };
    if secret.id != row.object_id || secret.kind != SecretKind::Other {
        return Err(invalid());
    }
    let json = secret
        .value
        .expose_secret()
        .strip_prefix(PREFIX)
        .ok_or_else(invalid)?;
    if json.len() > MAX_BYTES {
        return Err(invalid());
    }
    let layout = serde_json::from_str(json).map_err(|_| invalid())?;
    let revision = hex::encode(Sha256::digest(json.as_bytes()));
    Ok((Some(layout), Some(revision)))
}

pub(crate) async fn project(
    u: &Unlocked,
    profile: String,
    dto: &mut VaultSettingsDto,
) -> AppResult<()> {
    let row = u.store().stored(object_id(u.vault_id)).await?;
    (dto.navigation_layout, dto.navigation_revision) = read(u, row.as_ref())?;
    dto.navigation_profile = Some(profile);
    Ok(())
}

pub(crate) async fn save(u: &Unlocked, dto: &VaultSettingsDto) -> AppResult<()> {
    let layout = dto.navigation_layout.as_ref().ok_or_else(invalid)?;
    if !matches!(layout.get("version").and_then(Value::as_u64), Some(1 | 2))
        || !layout.get("visibility").is_some_and(Value::is_object)
    {
        return Err(invalid());
    }
    let json = serde_json::to_string(layout).map_err(|_| invalid())?;
    if json.len() > MAX_BYTES {
        return Err(invalid());
    }
    let vault = u.vault_id;
    let id = object_id(vault);
    let row = u.store().stored(id).await?;
    let (current, revision) = read(u, row.as_ref())?;
    if current.as_ref() == Some(layout) {
        return Ok(());
    }
    if revision != dto.navigation_revision {
        return Err(AppError::invalid("navigation_revision", "sidebar changed"));
    }
    let original = row.and_then(|r| r.body);
    let mut record = Secret::new(
        SecretKind::Other,
        SecretValue::new(format!("{PREFIX}{json}")),
    );
    record.id = id;
    u.writer
        .put_personal_checked(VaultObject::Secret(record), move |tx| {
            if tx.get_object(vault, id)?.and_then(|r| r.body) != original {
                return Err(SyncError::Invalid("sidebar changed".into()));
            }
            Ok(())
        })
        .await
}
