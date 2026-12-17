//! Sync control (synced profiles), ADR-0106 profile transitions (enable
//! sync / disconnect) and re-authentication (expired session, revoked or
//! conflicting device identity).

use crate::app::{account_email, authenticate, pick_envelopes, sign_in, AppCore, Credential};
use crate::dto::*;
use crate::error::{AppError, AppResult};
use crate::key_trust::{adopt_own, KeySource};
use crate::secrets;
use cc_protocol::devices::RevokeDeviceRequest;
use cc_protocol::vaults::{CancelVaultDeletionRequest, VaultState};
use cc_storage_core::{Profile, ProfileKind};
use cc_sync_core::EnableSync;

impl AppCore {
    /// Sync status of the open profile (`LocalOnly` for local profiles).
    pub async fn sync_status(&self) -> AppResult<SyncStatusDto> {
        self.session().await?.sync_status().await
    }

    /// When this profile's synced vault will be deleted (ms since epoch):
    /// an untrusted device of the owner scheduled the deletion (protocol
    /// 1.13) and a trusted device can still cancel it. `None` when nothing
    /// is pending or the profile is not synced.
    pub async fn vault_deletion_scheduled(&self) -> AppResult<Option<i64>> {
        let s = self.session().await?;
        if s.kind().await? == ProfileKind::Local {
            return Ok(None);
        }
        let Some(vault_id) = s.vault_id() else {
            return Ok(None);
        };
        let info = s.api()?.get_vault(vault_id).await?;
        Ok(match info.state {
            VaultState::PendingDeletion => info.deletion_scheduled_at.as_ref().map(ms),
            VaultState::Active | VaultState::Deleted => None,
        })
    }

    /// Keep the vault: cancel its scheduled deletion from this device (a
    /// trusted device of the owner; the unlocked vault proves its key).
    pub async fn cancel_vault_deletion(&self) -> AppResult<()> {
        let (s, u) = self.unlocked().await?;
        let vault_id = s.vault_id().ok_or(AppError::NoVault)?;
        let req = CancelVaultDeletionRequest {
            vault_access_key: u.vault()?.vault_access_key(),
        };
        s.api()?.cancel_vault_deletion(vault_id, &req).await?;
        self.inner.ctx.emit(AppEvent::VaultDeletionChanged);
        Ok(())
    }

    /// Run one sync cycle now (push, resolve conflicts, pull).
    pub async fn sync_now(&self) -> AppResult<SyncReportDto> {
        let (s, u) = self.unlocked().await?;
        if s.kind().await? == ProfileKind::Local {
            return Err(AppError::LocalProfile);
        }
        let engine = s.start_engine(&u, false).await?;
        let report = engine.sync_now().await?;
        // Read-after-sync consistency: remote changes reach the working set
        // through events asynchronously; reload now if anything came in.
        if report.pulled > 0 || report.resolved > 0 || report.snapshot_pages > 0 {
            u.writer.reload_all().await?;
        }
        crate::teams::sync_teams(&u.writer).await;
        Ok((&report).into())
    }

    /// Put changes the server rejected for good (e.g. after a vault object
    /// limit, protocol 1.11, once the user has cleaned up) back into the
    /// outbox; the running worker pushes them right away. Returns how many
    /// were re-queued.
    pub async fn sync_retry_failed(&self) -> AppResult<u64> {
        let (s, u) = self.unlocked().await?;
        if s.kind().await? == ProfileKind::Local {
            return Err(AppError::LocalProfile);
        }
        let engine = s.start_engine(&u, false).await?;
        Ok(engine.retry_failed().await? as u64)
    }

    /// Start the background engine + WebSocket events (no-op if running).
    pub async fn start_background_sync(&self) -> AppResult<()> {
        let (s, u) = self.unlocked().await?;
        if s.kind().await? == ProfileKind::Local {
            return Err(AppError::LocalProfile);
        }
        u.stop_engine().await;
        s.start_engine(&u, true).await?;
        Ok(())
    }

    /// Stop background syncing (local edits keep queueing in the outbox).
    pub async fn stop_background_sync(&self) -> AppResult<()> {
        let (_, u) = self.unlocked().await?;
        u.stop_engine().await;
        Ok(())
    }

    /// **Enable sync** for a Local profile (ADR-0106): register or log in,
    /// upload the existing vault under its id (or reconnect if it already
    /// exists), push every object, switch the profile to Synced.
    pub async fn enable_sync(
        &self,
        server_url: String,
        email: String,
        account_password: String,
        mode: AccountMode,
    ) -> AppResult<ProfileInfo> {
        let _original_auth_transition = self.original_auth_transition();
        let email = crate::validate::email(&email)?;
        crate::validate::secret_text("account_password", &account_password)?;
        let credential = Credential::Password {
            email,
            password: cc_protocol::auth::SecretString::new(account_password),
            mode,
        };
        self.enable_sync_with(server_url, credential).await
    }

    /// [`AppCore::enable_sync`] for any [`Credential`] (enterprise sign-in).
    pub(crate) async fn enable_sync_with(
        &self,
        server_url: String,
        credential: Credential,
    ) -> AppResult<ProfileInfo> {
        let _original_auth_transition = self.original_auth_transition();
        let (s, u) = self.unlocked().await?;
        if let Some(api) = s.api_opt() {
            api.invalidate_reader_auth();
        }
        let old = s.profile().await?;
        if old.kind == ProfileKind::Synced {
            return Err(AppError::AlreadySynced);
        }
        let url = crate::validate::server_url(&server_url)?;
        let pid = s.profile_id;
        let api = self.inner.ctx.api_for(pid, &url, &s.identity_cell())?;
        let progress = |step: &str, uploaded: u64, total: u64| {
            self.inner.ctx.emit(AppEvent::EnableSyncProgress {
                step: step.to_owned(),
                uploaded,
                total,
            })
        };
        progress("authenticating", 0, 0);
        let (auth, identity) = sign_in(self, &api, pid, s.identity(), &credential).await?;
        s.set_identity(identity.clone());
        let email = account_email(&api, &credential).await?;
        let vault = u.vault()?;
        let rec = s
            .storage()?
            .get_vault(u.vault_id)
            .await?
            .ok_or(AppError::NoVault)?;
        let pw = rec
            .password_envelope
            .ok_or_else(|| AppError::Storage("no password envelope stored".into()))?;
        let re = rec
            .recovery_envelope
            .ok_or_else(|| AppError::Storage("no recovery envelope stored".into()))?;
        // TR-3: the vault that goes online is the one this profile pinned.
        let pin = s.check_vault_key(&vault, KeySource::Passphrase).await?;
        s.store_pin(pin).await?;
        let own_pw = pw.to_new();
        let own_re = re.to_new();
        let create_vault = vault.enable_sync_request(&pw, &re, &identity)?;
        let attest = Some(vault.attest_device_request(&identity)?);
        let mut profile = Profile::new_synced(
            pid,
            identity.device_id(),
            url,
            Some(auth.user_id),
            Some(email),
        );
        profile.display_name = old.display_name.clone();
        profile.created_at = old.created_at;
        progress("creating_remote_vault", 0, 0);
        let store = u.store().clone();
        let attach = cc_sync_core::enable_sync(
            u.store(),
            &api,
            EnableSync {
                create_vault,
                attest,
                profile,
            },
            s.engine_config(),
        );
        tokio::pin!(attach);
        // Upload progress: the attach queues every object in the outbox; the
        // first sync cycle drains it.
        let mut tick = tokio::time::interval(std::time::Duration::from_millis(250));
        let mut total = 0u64;
        let mut last = None;
        let (engine, outcome) = loop {
            tokio::select! {
                r = &mut attach => break r?,
                _ = tick.tick() => {
                    if let Ok(c) = store.outbox_counts().await {
                        let pending = c.total();
                        total = total.max(pending);
                        let now = (total - pending, total);
                        if total > 0 && last != Some(now) {
                            last = Some(now);
                            progress("uploading", now.0, now.1);
                        }
                    }
                }
            }
        };
        if outcome.path == cc_sync_core::EnableSyncPath::Reconnected {
            progress("reconnecting", 0, 0);
        }
        let queued = outcome.attach.map(|a| a.queued as u64).unwrap_or(total);
        let pending = store.outbox_counts().await.map(|c| c.total()).unwrap_or(0);
        let total = total.max(queued);
        progress("uploading", total.saturating_sub(pending), total);
        progress("finishing", 0, 0);
        tracing::info!(
            path = ?outcome.path,
            queued = outcome.attach.map(|a| a.queued).unwrap_or(0),
            "sync enabled"
        );
        if let Err(e) = &outcome.upload {
            tracing::warn!(error = %e, "initial upload incomplete; it resumes automatically");
        }
        s.set_api(Some(api.clone()));
        u.writer.reload_all().await?;
        if let Ok(l) = api.list_envelopes(u.vault_id).await {
            // TR-4: keep this profile's own envelopes; a server copy only
            // lends its envelope id when it is byte-identical.
            let (p, r, _) = pick_envelopes(&l.envelopes, identity.device_id());
            let did = identity.device_id();
            s.cache_envelopes(
                u.vault_id,
                Some(adopt_own(u.vault_id, &own_pw, p, did)),
                Some(adopt_own(u.vault_id, &own_re, r, did)),
                None,
            )
            .await?;
        }
        s.install_engine(&u, engine, self.inner.ctx.config.background_sync)
            .await?;
        self.set_index_kind(pid, ProfileKind::Synced).await?;
        let info = self
            .active_profile()
            .await?
            .ok_or(AppError::NoActiveProfile)?;
        progress("done", 0, 0);
        Ok(info)
    }

    /// **Disconnect** a Synced profile (ADR-0106): stop syncing, log out
    /// (or revoke this device), keep all local data; the profile becomes
    /// Local. The server copy is left untouched.
    pub async fn disconnect(&self, revoke_device: bool) -> AppResult<ProfileInfo> {
        let _original_auth_transition = self.original_auth_transition();
        let s = self.session().await?;
        if let Some(api) = s.api_opt() {
            api.invalidate_reader_auth();
        }
        let old = s.profile().await?;
        if old.kind != ProfileKind::Synced {
            return Err(AppError::LocalProfile);
        }
        if let Some(u) = s.unlocked_opt().await {
            u.stop_engine().await;
        }
        if let Some(api) = s.api_opt() {
            let r = if revoke_device {
                api.revoke_device(
                    s.device_id(),
                    &RevokeDeviceRequest {
                        reason: Some("disconnected by the user".into()),
                    },
                )
                .await
            } else {
                api.logout(&Default::default()).await.map(|_| ())
            };
            if let Err(e) = r {
                tracing::warn!(error = %e, "server call during disconnect failed");
            }
            let _ = api.clear_tokens().await;
        }
        let mut local = Profile::new_local(s.profile_id, s.device_id(), old.display_name.clone());
        local.created_at = old.created_at;
        match s.vault_id() {
            Some(vault_id) => {
                let p = local.clone();
                s.storage()?
                    .write(move |tx| tx.detach_to_local(vault_id, &p))
                    .await?;
            }
            None => s.storage()?.put_profile(local).await?,
        }
        s.set_api(None);
        self.set_index_kind(s.profile_id, ProfileKind::Local)
            .await?;
        self.active_profile()
            .await?
            .ok_or(AppError::NoActiveProfile)
    }

    /// Sign in again after [`AppError::ReauthRequired`] /
    /// [`AppEvent::ReauthRequired`]. With `allow_new_device_identity`, a
    /// revoked/conflicting device id is replaced by a fresh identity (the
    /// device then attests with the vault access key — immediately if the
    /// vault is unlocked, else on the next unlock).
    pub async fn reauthenticate(
        &self,
        account_password: String,
        allow_new_device_identity: bool,
    ) -> AppResult<AuthStateDto> {
        let _original_auth_transition = self.original_auth_transition();
        crate::validate::secret_text("account_password", &account_password)?;
        let s = self.session().await?;
        if let Some(api) = s.api_opt() {
            api.invalidate_reader_auth();
        }
        let email = s
            .profile()
            .await?
            .email
            .ok_or_else(|| AppError::Storage("synced profile without email".into()))?;
        let credential = Credential::Password {
            email,
            password: cc_protocol::auth::SecretString::new(account_password),
            mode: AccountMode::Login,
        };
        self.reauthenticate_with(credential, allow_new_device_identity)
            .await
    }

    /// [`AppCore::reauthenticate`] for any [`Credential`]. A browser
    /// `login_code` is bound to the current device id, so a refused identity
    /// is not replaced here: the caller regenerates it
    /// ([`AppCore::enterprise_oidc_begin`] with `allow_new_device_identity`)
    /// and signs in again.
    pub(crate) async fn reauthenticate_with(
        &self,
        credential: Credential,
        allow_new_device_identity: bool,
    ) -> AppResult<AuthStateDto> {
        let _original_auth_transition = self.original_auth_transition();
        let s = self.session().await?;
        if let Some(api) = s.api_opt() {
            api.invalidate_reader_auth();
        }
        let api = s.api()?;
        let mut profile = s.profile().await?;
        let mut new_identity = false;
        let auth = match authenticate(self, &api, &s.identity(), &credential).await {
            Ok(a) => a,
            Err(AppError::NewDeviceIdentityRequired)
                if allow_new_device_identity && !matches!(credential, Credential::Oidc { .. }) =>
            {
                let fresh = std::sync::Arc::new(
                    secrets::regenerate_identity(self.inner.ctx.secure.clone(), s.profile_id)
                        .await?,
                );
                s.set_identity(fresh.clone());
                new_identity = true;
                s.set_needs_attest(true).await?;
                authenticate(self, &api, &fresh, &credential).await?
            }
            Err(e) => return Err(e),
        };
        // Enterprise sign-in picks the account at the IdP/directory: it must
        // be the account of this profile.
        if profile.user_id.is_some_and(|u| u != auth.user_id) {
            let _ = api.clear_tokens().await;
            return Err(AppError::invalid("account", "account_mismatch"));
        }
        profile.device_id = s.device_id();
        profile.user_id = Some(auth.user_id);
        profile.updated_at = cc_protocol::Timestamp::now();
        s.put_profile(profile).await?;
        let mut trusted = false;
        if let Some(vault_id) = s.vault_id() {
            let info = api.get_vault(vault_id).await.ok();
            trusted = info.as_ref().is_some_and(|v| v.caller_trusted);
            if let Some(u) = s.unlocked_opt().await {
                if !trusted {
                    let vault = u.vault()?;
                    let req = vault.attest_device_request(&s.identity())?;
                    // TR-4: a confirmation only, nothing is cached.
                    api.attest_device(s.device_id(), &req).await?;
                    s.set_needs_attest(false).await?;
                    trusted = true;
                }
                u.stop_engine().await;
                s.start_engine(&u, self.inner.ctx.config.background_sync)
                    .await?;
                if let Some(info) = &info {
                    u.observe_vault_info(std::slice::from_ref(info)).await;
                }
            } else if !trusted {
                s.set_needs_attest(true).await?;
            }
        }
        Ok(AuthStateDto {
            device_id: s.device_id().to_string(),
            new_device_identity: new_identity,
            trusted,
        })
    }

    pub(crate) async fn set_index_kind(
        &self,
        pid: cc_storage_core::ProfileId,
        kind: ProfileKind,
    ) -> AppResult<()> {
        let profiles = self.inner.profiles.clone();
        secrets::blocking(move || {
            if let Some(mut e) = profiles.get(pid)? {
                e.kind = kind;
                profiles.update(&e)?;
            }
            Ok(())
        })
        .await?;
        self.inner.ctx.emit(AppEvent::ProfilesChanged);
        Ok(())
    }
}
