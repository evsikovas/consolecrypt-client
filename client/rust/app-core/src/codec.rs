//! [`ObjectCodec`] over `vault_core::UnlockedVault` (CLIENT_ARCHITECTURE §3).
//!
//! The codec owns the only long-lived reference to the unlocked vault of a
//! session. [`VaultCodec::clear`] drops it (zeroizing the VRK and derived
//! keys once in-flight operations finish); afterwards every call reports
//! [`CodecError::Locked`], even through clones of the `Arc<dyn ObjectCodec>`
//! held by sync-core.

use crate::error::{AppError, AppResult};
use cc_crypto_core::CryptoError;
use cc_models::{KekClass, ObjectPayload};
use cc_protocol::sync::EncryptedBody;
use cc_protocol::{ObjectId, VaultId};
use cc_sync_core::{CodecError, ObjectCodec};
use cc_vault_core::{UnlockedVault, VaultError};
use std::sync::{Arc, RwLock};

pub(crate) struct VaultCodec {
    vault_id: VaultId,
    vault: RwLock<Option<Arc<UnlockedVault>>>,
    /// Team vaults: keys of earlier epochs (newest first), used only to
    /// decrypt revisions written before a rotation.
    older: RwLock<Vec<Arc<UnlockedVault>>>,
}

/// Team vaults keep at most this many earlier key epochs (TZ teams ТР-15).
pub(crate) const MAX_OLDER_EPOCHS: usize = 8;

impl std::fmt::Debug for VaultCodec {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("VaultCodec")
            .field("vault_id", &self.vault_id)
            .field("unlocked", &self.is_unlocked())
            .finish()
    }
}

fn map_err(e: VaultError) -> CodecError {
    match e {
        VaultError::Crypto(c) => match c {
            CryptoError::Decrypt
            | CryptoError::ObjectIdMismatch
            | CryptoError::VaultMismatch
            | CryptoError::MalformedBody(_)
            | CryptoError::MalformedPlaintext(_) => CodecError::Integrity,
            CryptoError::KekClassMismatch { .. } => CodecError::ClassMismatch,
            CryptoError::UnsupportedFormat(f) => CodecError::UnsupportedFormat(f),
            CryptoError::Serialization => CodecError::Encoding("payload serialization".into()),
            other => CodecError::Other(other.to_string()),
        },
        other => CodecError::Other(other.to_string()),
    }
}

impl VaultCodec {
    pub(crate) fn new(vault: UnlockedVault) -> Arc<Self> {
        Self::with_epochs(vault, Vec::new())
    }

    /// Codec of a team vault: `current` encrypts; `older` (newest first)
    /// only decrypt.
    pub(crate) fn with_epochs(current: UnlockedVault, older: Vec<UnlockedVault>) -> Arc<Self> {
        Arc::new(Self {
            vault_id: current.vault_id(),
            vault: RwLock::new(Some(Arc::new(current))),
            older: RwLock::new(
                older
                    .into_iter()
                    .take(MAX_OLDER_EPOCHS)
                    .map(Arc::new)
                    .collect(),
            ),
        })
    }

    /// After a key rotation: `current` takes over, the previous key joins
    /// the decrypt-only epochs.
    pub(crate) fn rotate(&self, current: UnlockedVault) -> AppResult<()> {
        let mut slot = self.vault.write().unwrap_or_else(|p| p.into_inner());
        let previous = slot.take().ok_or(AppError::VaultLocked)?;
        let mut older = self.older.write().unwrap_or_else(|p| p.into_inner());
        older.insert(0, previous);
        older.truncate(MAX_OLDER_EPOCHS);
        *slot = Some(Arc::new(current));
        Ok(())
    }

    /// The unlocked vault (for envelope / approval / backup operations).
    pub(crate) fn vault(&self) -> AppResult<Arc<UnlockedVault>> {
        self.vault
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .clone()
            .ok_or(AppError::VaultLocked)
    }

    pub(crate) fn is_unlocked(&self) -> bool {
        self.vault
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .is_some()
    }

    /// Lock: drop the key material.
    pub(crate) fn clear(&self) {
        let taken = self.vault.write().unwrap_or_else(|p| p.into_inner()).take();
        drop(taken);
        let older = std::mem::take(&mut *self.older.write().unwrap_or_else(|p| p.into_inner()));
        drop(older);
    }

    fn with<T>(
        &self,
        f: impl FnOnce(&UnlockedVault) -> Result<T, VaultError>,
    ) -> Result<T, CodecError> {
        let guard = self.vault.read().unwrap_or_else(|p| p.into_inner());
        let v = guard.as_ref().ok_or(CodecError::Locked)?;
        f(v).map_err(map_err)
    }
}

impl ObjectCodec for VaultCodec {
    fn encrypt(
        &self,
        object_id: ObjectId,
        revision: i64,
        payload: &ObjectPayload,
    ) -> Result<EncryptedBody, CodecError> {
        self.with(|v| v.encrypt_object(object_id, revision, payload))
    }

    fn decrypt(
        &self,
        object_id: ObjectId,
        revision: i64,
        body: &EncryptedBody,
    ) -> Result<ObjectPayload, CodecError> {
        self.decrypt_hinted(object_id, revision, body, None)
    }

    fn decrypt_hinted(
        &self,
        object_id: ObjectId,
        revision: i64,
        body: &EncryptedBody,
        kek_class_hint: Option<KekClass>,
    ) -> Result<ObjectPayload, CodecError> {
        // crypto-core verifies the class after decryption and falls back to
        // trial unwrapping if the (non-authoritative) hint is wrong.
        let first = self
            .with(|v| v.decrypt_object(object_id, revision, body, kek_class_hint))
            .map(|(payload, _class)| payload);
        if !matches!(first, Err(CodecError::Integrity)) {
            return first;
        }
        let older = self.older.read().unwrap_or_else(|p| p.into_inner()).clone();
        for v in older {
            if let Ok((payload, _)) = v.decrypt_object(object_id, revision, body, kek_class_hint) {
                return Ok(payload);
            }
        }
        first
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cc_models::host::Host;
    use cc_models::VaultObject;
    use cc_vault_core::{create_vault, Argon2Params, DeviceIdentity, SecretString};

    #[test]
    fn roundtrip_hint_and_lock() {
        let id = DeviceIdentity::generate().unwrap();
        let created = create_vault(
            &id,
            &SecretString::from("codec test passphrase"),
            Argon2Params::for_tests(),
            None,
            cc_protocol::Timestamp::now(),
        )
        .unwrap();
        let codec = VaultCodec::new(created.unlocked);
        let h = Host::new("h", "192.0.2.1");
        let oid = h.id;
        let p = ObjectPayload::new(VaultObject::Host(h));
        let body = codec.encrypt(oid, 1, &p).unwrap();
        assert_eq!(codec.decrypt(oid, 1, &body).unwrap(), p);
        // A wrong hint still decrypts (trial fallback), class verified.
        assert_eq!(
            codec
                .decrypt_hinted(oid, 1, &body, Some(KekClass::Secrets))
                .unwrap(),
            p
        );
        // Revision binding.
        assert_eq!(codec.decrypt(oid, 2, &body), Err(CodecError::Integrity));
        codec.clear();
        assert_eq!(codec.decrypt(oid, 1, &body), Err(CodecError::Locked));
        assert!(matches!(codec.vault(), Err(AppError::VaultLocked)));
    }
}
