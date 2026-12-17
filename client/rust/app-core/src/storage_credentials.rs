use crate::{session::Unlocked, working_set::Readback, AppCore, AppError, AppResult};
use cc_models::{
    credential::{Credential, CredentialKind},
    secret::{Secret, SecretKind, SecretValue},
    storage::Connection,
    ObjectId, VaultObject,
};
use secrecy::{ExposeSecret, SecretString};

fn invalid(rule: &str) -> AppError {
    AppError::invalid("remote_files", rule)
}

fn saved(u: &Unlocked, id: ObjectId) -> AppResult<Credential> {
    u.working()
        .credential(id)
        .filter(|c| {
            c.kind == CredentialKind::Password
                && c.storage.is_some()
                && u.working().vault_of(id).is_none()
        })
        .ok_or_else(|| invalid("closed"))
}

pub(crate) async fn connection_secret(
    u: &Unlocked,
    id: ObjectId,
    endpoint: &Connection,
    inline: SecretString,
) -> AppResult<SecretString> {
    let credential = saved(u, id)?;
    if credential.storage.as_ref() != Some(endpoint)
        || credential.username.as_deref() != endpoint.username()
    {
        return Err(invalid("closed"));
    }
    if endpoint.username().is_none() {
        if credential.secret_id.is_some() || !inline.expose_secret().is_empty() {
            return Err(invalid("invalid"));
        }
        return Ok(inline);
    }
    if let Some(secret_id) = credential.secret_id {
        if !inline.expose_secret().is_empty() || u.working().vault_of(secret_id).is_some() {
            return Err(invalid("invalid"));
        }
        let secret = u.writer.read_secret(secret_id).await?;
        if secret.kind != SecretKind::Password {
            return Err(invalid("invalid"));
        }
        return Ok(SecretString::from(secret.value.expose_secret()));
    }
    if inline.expose_secret().is_empty() {
        return Err(invalid("denied"));
    }
    Ok(inline)
}

impl AppCore {
    pub async fn save_storage_credential(
        &self,
        scope: &str,
        id: Option<&str>,
        name: String,
        config: &str,
        mut password: Option<SecretString>,
        migrate: bool,
        legacy_sealed_key: Option<&str>,
    ) -> AppResult<()> {
        let (owner, u) = self.unlocked().await?;
        if scope != format!("{}/{}", owner.profile_id, u.vault_id) {
            return Err(invalid("closed"));
        }
        let name = name.trim();
        if name.is_empty()
            || name.len() > 1024
            || name.chars().any(char::is_control)
            || config.len() > 32 * 1024
        {
            return Err(invalid("invalid"));
        }
        let endpoint: Connection = serde_json::from_str(config).map_err(|_| invalid("invalid"))?;
        cc_remote_files::validate_connection(&endpoint).map_err(|_| invalid("invalid"))?;
        if (migrate && (id.is_some() || password.is_some()))
            || (!migrate && legacy_sealed_key.is_some())
            || password.as_ref().is_some_and(|s| {
                s.expose_secret().is_empty()
                    || s.expose_secret().len() > 16 * 1024
                    || endpoint.username().is_none()
            })
            || (legacy_sealed_key.is_some() && endpoint.s3_target().is_none())
        {
            return Err(invalid("invalid"));
        }
        let _edits = u.external_vault_edits.lock().await;
        let _profile = self.hold_session(&owner).await?;
        let _unlocked = owner.hold_unlocked(&u).await?;
        let profiles: Vec<_> = u
            .working()
            .credentials()
            .into_iter()
            .filter(|c| c.storage.is_some() && u.working().vault_of(c.id).is_none())
            .collect();
        let mut credential = if migrate {
            let identity =
                serde_json::to_vec(&(name, &endpoint)).map_err(|_| invalid("invalid"))?;
            let bytes = u.vault()?.keys().migrated_storage_id(&identity);
            let stable_id =
                ObjectId::from_uuid(uuid::Builder::from_custom_bytes(bytes).into_uuid());
            let existing = match u.writer.readback(stable_id).await? {
                Readback::Deleted { .. } => return Ok(()),
                Readback::Live(_) => Some(saved(&u, stable_id)?),
                Readback::Missing => profiles
                    .iter()
                    .find(|c| c.name == name && c.storage.as_ref() == Some(&endpoint))
                    .cloned(),
            };
            if let Some(current) = &existing {
                if current.name != name
                    || current.storage.as_ref() != Some(&endpoint)
                    || legacy_sealed_key.is_none()
                {
                    return Ok(());
                }
            }
            if let Some(raw) = legacy_sealed_key {
                let imported = crate::remote_files::unseal_storage_key(&u, scope, &endpoint, raw)?;
                if let Some(id) = existing.as_ref().and_then(|c| c.secret_id) {
                    if u.working().vault_of(id).is_some() {
                        return Err(invalid("invalid"));
                    }
                    let stored = u.writer.read_secret(id).await?;
                    if stored.kind != SecretKind::Password
                        || stored.value.expose_secret() != imported.expose_secret()
                    {
                        // Leave the legacy entry intact instead of discarding a
                        // different key saved on this device for the same target.
                        return Err(invalid("duplicate"));
                    }
                    return Ok(());
                }
                password = Some(imported);
            }
            existing.unwrap_or_else(|| {
                let mut c = Credential::new(name, CredentialKind::Password);
                c.id = stable_id;
                c
            })
        } else if let Some(id) = id {
            saved(&u, crate::dto::parse_id("id", id)?)?
        } else {
            if profiles.len() >= 64 {
                return Err(invalid("limit"));
            }
            Credential::new(name, CredentialKind::Password)
        };
        if !migrate
            && (id.is_none() || credential.name != name)
            && profiles
                .iter()
                .any(|c| c.name == name && c.id != credential.id)
        {
            return Err(invalid("duplicate"));
        }
        let keep_old_secret = crate::external_vault_sync::credential_in_use(&u, credential.id);
        let previous = credential.secret_id;
        if credential.storage.as_ref() != Some(&endpoint) {
            credential.secret_id = None;
        }
        let mut values = Vec::new();
        if let Some(pass) = password {
            let mut secret =
                Secret::new(SecretKind::Password, SecretValue::new(pass.expose_secret()));
            if migrate {
                let bytes = u.vault()?.keys().migrated_storage_secret_id(
                    credential.id.as_bytes(),
                    pass.expose_secret().as_bytes(),
                );
                secret.id =
                    ObjectId::from_uuid(uuid::Builder::from_custom_bytes(bytes).into_uuid());
                // Legacy preferences did not record when a key was created. Keep
                // the internal secret identical if two installations migrate it.
                secret.created_at = cc_protocol::Timestamp::UNIX_EPOCH;
                secret.updated_at = secret.created_at;
            }
            credential.secret_id = Some(secret.id);
            values.push(VaultObject::Secret(secret));
        }
        let retired = previous.filter(|id| !keep_old_secret && Some(*id) != credential.secret_id);
        credential.username = endpoint.username().map(str::to_owned);
        credential.storage = Some(endpoint);
        credential.name = name.to_owned();
        credential.updated_at = cc_protocol::Timestamp::now();
        values.push(VaultObject::Credential(credential));
        u.writer.put_batch_in(None, values).await?;
        if let Some(id) = retired {
            u.writer.delete(id).await?;
        }
        Ok(())
    }
}
