//! Encrypted backups (`.ccbackup`, ADR-0106 / ADR-0102): ciphertext +
//! password/recovery envelopes + manifest MAC. No plaintext, no device keys.
//! Restorable on any machine with the passphrase or the Recovery Key into a
//! new Local profile.

use crate::app::AppCore;
use crate::dto::{ms, AppEvent, BackupSummaryDto, BackupUnlock, CreatedProfile};
use crate::error::{AppError, AppResult};
use crate::secrets::blocking;
use crate::session::{Session, Unlocked, VAULT_ID_SETTING};
use cc_storage_core::{local_key_envelope, ExportedObject, Profile, ProfileKind, VaultExport};
use cc_vault_core::{
    decode_backup_from, encode_backup, restore_backup_with_passphrase,
    restore_backup_with_recovery, BackupObject, SecretString, MAX_BACKUP_BYTES,
};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};

/// Write `bytes` to `path` atomically with owner-only permissions. The
/// temporary file next to it has a random name and is created exclusively
/// (`create_new`: `O_CREAT | O_EXCL`, plus `O_NOFOLLOW` on Unix;
/// `CREATE_NEW` on Windows), so a file or symlink planted in a shared backup
/// folder is never followed or truncated; the final rename replaces a
/// symlink at `path` instead of writing through it.
fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let tmp = path.with_extension(format!("ccbackup.{}.tmp", uuid::Uuid::new_v4().simple()));
    let mut o = std::fs::OpenOptions::new();
    o.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        o.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let mut f = o.open(&tmp)?;
    let written = f
        .write_all(bytes)
        .and_then(|()| f.sync_all())
        .and_then(|()| {
            drop(f);
            std::fs::rename(&tmp, path)
        });
    if written.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    written
}

/// Settings key of the backup schedule (profile database).
const SCHEDULE_SETTING: &str = "app_core.backup_schedule";
/// Settings key of the recent-backups list (profile database).
const RECENT_SETTING: &str = "app_core.recent_backups";
/// Recent backups remembered per profile.
const MAX_RECENT: usize = 50;

/// How often scheduled backups run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum BackupFrequencyDto {
    #[default]
    Daily,
    Weekly,
}

impl BackupFrequencyDto {
    fn interval(self) -> time::Duration {
        match self {
            Self::Daily => time::Duration::days(1),
            Self::Weekly => time::Duration::days(7),
        }
    }
}

/// Scheduled auto-backup of the open profile (stored in its database; the
/// core runs due backups while the vault is unlocked, also with the window
/// hidden).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackupScheduleDto {
    pub enabled: bool,
    pub folder: Option<String>,
    pub frequency: BackupFrequencyDto,
    /// Automatic backups kept (older ones are deleted).
    pub keep_last: u32,
    pub last_run_at_ms: Option<i64>,
    pub next_run_at_ms: Option<i64>,
    /// English diagnostic of the last failed run.
    pub last_error: Option<String>,
}

impl Default for BackupScheduleDto {
    fn default() -> Self {
        Self {
            enabled: false,
            folder: None,
            frequency: BackupFrequencyDto::Daily,
            keep_last: 7,
            last_run_at_ms: None,
            next_run_at_ms: None,
            last_error: None,
        }
    }
}

/// A backup file written on this device.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BackupInfoDto {
    pub path: String,
    pub vault_id: String,
    pub created_at_ms: i64,
    pub objects: u64,
    pub size_bytes: u64,
    /// `ccbackup-v1` → 1.
    pub format_version: u32,
    pub app_version: String,
    /// Written by the scheduler / `backup_now`.
    pub automatic: bool,
}

fn format_version(format: &str) -> u32 {
    let digits: String = format
        .chars()
        .rev()
        .take_while(char::is_ascii_digit)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect();
    digits.parse().unwrap_or(1)
}

/// `name-2026-09-27-14-03-11.ccbackup` (file-name safe).
fn backup_file_name(profile_name: &str, now: cc_protocol::Timestamp) -> String {
    let mut name: String = profile_name
        .chars()
        .map(|c| {
            if c.is_alphanumeric() || c == '.' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .take(64)
        .collect();
    if name.trim_matches(['_', '.']).is_empty() {
        name = "vault".into();
    }
    format!(
        "{name}-{}.ccbackup",
        now.as_utc()
            .format(time::macros::format_description!(
                "[year]-[month]-[day]-[hour]-[minute]-[second]"
            ))
            .expect("valid date")
    )
}

impl AppCore {
    /// Export the open vault to an encrypted `.ccbackup` file (remembered
    /// in the recent-backups list).
    pub async fn export_backup(&self, path: String) -> AppResult<BackupSummaryDto> {
        let (s, u) = self.unlocked().await?;
        let (summary, info) = self.write_backup_for(&s, &u, path, false).await?;
        drop(u);
        self.remember_backup_for(&s, info).await?;
        Ok(summary)
    }

    async fn write_backup_for(
        &self,
        s: &Session,
        u: &Unlocked,
        path: String,
        automatic: bool,
    ) -> AppResult<(BackupSummaryDto, BackupInfoDto)> {
        let path = crate::validate::file_path("path", &path)?;
        let vault_id = u.vault_id;
        let export = s
            .storage()?
            .read(move |tx| tx.export_vault(vault_id))
            .await?;
        let pw = export
            .password_envelope
            .ok_or_else(|| AppError::Storage("no password envelope stored".into()))?;
        let rec = export
            .recovery_envelope
            .ok_or_else(|| AppError::Storage("no recovery envelope stored".into()))?;
        let objects: Vec<BackupObject> = export
            .objects
            .into_iter()
            .map(|o| BackupObject {
                object_id: o.object_id,
                revision: o.revision,
                deleted: false,
                body: Some(o.body),
            })
            .collect();
        let count = objects.len() as u64;
        let vault = u.vault()?;
        let version = self.inner.ctx.config.client_version.clone();
        let created_at = cc_protocol::Timestamp::now();
        let p2 = path.clone();
        let v2 = version.clone();
        let (format, size) = blocking(move || {
            let backup = vault.create_backup(&pw, &rec, objects, created_at, &v2)?;
            let format = backup.format.clone();
            let bytes = encode_backup(&backup)?;
            write_private(&p2, &bytes)?;
            Ok((format, bytes.len() as u64))
        })
        .await?;
        tracing::info!(vault_id = %vault_id, objects = count, automatic, "backup exported");
        let path_s = path.to_string_lossy().to_string();
        Ok((
            BackupSummaryDto {
                path: path_s.clone(),
                vault_id: vault_id.to_string(),
                objects: count,
                created_at_ms: ms(&created_at),
            },
            BackupInfoDto {
                path: path_s,
                vault_id: vault_id.to_string(),
                created_at_ms: ms(&created_at),
                objects: count,
                size_bytes: size,
                format_version: format_version(&format),
                app_version: version,
                automatic,
            },
        ))
    }

    // ---- schedule & recent backups ---------------------------------------------

    /// The open profile's backup schedule.
    pub async fn backup_schedule(&self) -> AppResult<BackupScheduleDto> {
        let s = self.session().await?;
        self.backup_schedule_for(&s).await
    }
    async fn backup_schedule_for(&self, s: &Session) -> AppResult<BackupScheduleDto> {
        Ok(s.storage()?
            .setting_get::<BackupScheduleDto>(SCHEDULE_SETTING)
            .await?
            .unwrap_or_default())
    }

    async fn store_schedule(&self, s: &Session, sch: &BackupScheduleDto) -> AppResult<()> {
        s.storage()?
            .setting_set(SCHEDULE_SETTING, sch.clone())
            .await?;
        self.inner.ctx.emit(AppEvent::BackupScheduleChanged);
        Ok(())
    }

    /// Replace the schedule (`folder` required when enabled — reason
    /// `backup_folder_required`; `keep_last` ≥ 1 — reason
    /// `keep_at_least_one`). The next run is due one interval from now; the
    /// last run / error are kept.
    pub async fn set_backup_schedule(
        &self,
        schedule: BackupScheduleDto,
    ) -> AppResult<BackupScheduleDto> {
        let folder = schedule
            .folder
            .as_deref()
            .map(str::trim)
            .filter(|f| !f.is_empty())
            .map(|f| crate::validate::file_path("backup_folder", f))
            .transpose()?;
        if schedule.enabled && folder.is_none() {
            return Err(AppError::invalid("backup_folder", "required"));
        }
        if schedule.keep_last < 1 {
            return Err(AppError::invalid("keep_last", "must be at least 1"));
        }
        let s = self.session().await?;
        let old = self.backup_schedule().await?;
        let now = cc_protocol::Timestamp::now();
        let sch = BackupScheduleDto {
            enabled: schedule.enabled,
            folder: folder.map(|f| f.to_string_lossy().into_owned()),
            frequency: schedule.frequency,
            keep_last: schedule.keep_last.min(1000),
            last_run_at_ms: old.last_run_at_ms,
            next_run_at_ms: schedule
                .enabled
                .then(|| ms(&(now + schedule.frequency.interval()))),
            last_error: old.last_error,
        };
        self.store_schedule(&s, &sch).await?;
        Ok(sch)
    }

    /// Backups of the open profile written on this device, newest first.
    pub async fn recent_backups(&self) -> AppResult<Vec<BackupInfoDto>> {
        let s = self.session().await?;
        self.recent_backups_for(&s).await
    }
    async fn recent_backups_for(&self, s: &Session) -> AppResult<Vec<BackupInfoDto>> {
        Ok(s.storage()?
            .setting_get::<Vec<BackupInfoDto>>(RECENT_SETTING)
            .await?
            .unwrap_or_default())
    }

    /// Add backups to the recent list (newest first, one entry per path) —
    /// also used to import the list the UI kept before the core did.
    pub async fn remember_backups(&self, backups: Vec<BackupInfoDto>) -> AppResult<()> {
        let s = self.session().await?;
        self.remember_backups_for(&s, backups).await
    }
    async fn remember_backups_for(
        &self,
        s: &Session,
        backups: Vec<BackupInfoDto>,
    ) -> AppResult<()> {
        let mut list = self.recent_backups_for(s).await?;
        for b in backups {
            crate::validate::file_path("path", &b.path)?;
            list.retain(|x| x.path != b.path);
            list.push(b);
        }
        list.sort_by_key(|b| std::cmp::Reverse(b.created_at_ms));
        list.truncate(MAX_RECENT);
        s.storage()?.setting_set(RECENT_SETTING, list).await?;
        self.inner.ctx.emit(AppEvent::BackupScheduleChanged);
        Ok(())
    }

    async fn remember_backup_for(&self, s: &Session, info: BackupInfoDto) -> AppResult<()> {
        self.remember_backups_for(s, vec![info]).await
    }

    /// Keep the newest `keep` automatic backups; delete the older files.
    async fn apply_retention_for(&self, s: &Session, keep: u32) -> AppResult<()> {
        let list = self.recent_backups_for(s).await?;
        let mut automatic: Vec<&BackupInfoDto> = list.iter().filter(|b| b.automatic).collect();
        automatic.sort_by_key(|b| std::cmp::Reverse(b.created_at_ms));
        let drop: Vec<String> = automatic
            .iter()
            .skip(keep as usize)
            .map(|b| b.path.clone())
            .collect();
        if drop.is_empty() {
            return Ok(());
        }
        let files = drop.clone();
        let _ = blocking(move || {
            for f in files.iter().filter(|f| f.ends_with(".ccbackup")) {
                if let Err(e) = std::fs::remove_file(f) {
                    if e.kind() != std::io::ErrorKind::NotFound {
                        tracing::warn!(error = %e, "old automatic backup not deleted");
                    }
                }
            }
            Ok(())
        })
        .await;
        let kept: Vec<BackupInfoDto> = list
            .into_iter()
            .filter(|b| !drop.contains(&b.path))
            .collect();
        s.storage()?.setting_set(RECENT_SETTING, kept).await?;
        Ok(())
    }

    /// Run the scheduled backup now (to the schedule's folder), apply
    /// retention and move the schedule on. Failures are recorded in
    /// `last_error` and reported with [`AppEvent::BackupFailed`].
    pub async fn backup_now(&self) -> AppResult<BackupInfoDto> {
        let (s, u) = self.unlocked().await?;
        self.backup_now_for(&s, u).await
    }
    async fn backup_now_for(
        &self,
        s: &std::sync::Arc<Session>,
        u: std::sync::Arc<Unlocked>,
    ) -> AppResult<BackupInfoDto> {
        // Capture ONLY an already-existing original unlock before any work.
        // A locked/no-unlock backup never invents a notification nonce.
        let notices = u.notices.clone();
        let sch = self.backup_schedule_for(s).await?;
        let Some(folder) = sch.folder.clone().filter(|f| !f.trim().is_empty()) else {
            return Err(AppError::invalid("backup_folder", "required"));
        };
        let name = s
            .profile()
            .await
            .ok()
            .and_then(|p| p.display_name)
            .unwrap_or_else(|| "vault".into());
        // The schedule and profile reads can outlive the original unlock.
        // Check both scopes before admitting the write, then release the
        // guards so filesystem work never blocks a profile transition.
        {
            let _profile = self.hold_session(s).await?;
            let _unlock = s.hold_unlocked(&u).await?;
        }
        let now = cc_protocol::Timestamp::now();
        let path = PathBuf::from(&folder).join(backup_file_name(&name, now));
        let written = self
            .write_backup_for(s, &u, path.to_string_lossy().into_owned(), true)
            .await;
        drop(u); // no StrongUnlocked retained across recent-list/retention writes
        let r = async {
            let (_, info) = written?;
            self.remember_backup_for(s, info.clone()).await?;
            self.apply_retention_for(s, sch.keep_last).await?;
            Ok::<_, AppError>(info)
        }
        .await;
        let mut next = self.backup_schedule_for(s).await?;
        match &r {
            Ok(info) => {
                notices.backup(crate::dto::CriticalBackupStateDto::Completed);
                next.last_run_at_ms = Some(ms(&now));
                next.last_error = None;
                next.next_run_at_ms = next.enabled.then(|| ms(&(now + next.frequency.interval())));
                self.store_schedule(s, &next).await?;
                self.inner.ctx.emit(AppEvent::BackupCompleted {
                    backup: info.clone(),
                });
            }
            Err(e) => {
                notices.backup(crate::dto::CriticalBackupStateDto::Failed);
                tracing::warn!(code = e.code(), "backup failed");
                next.last_error = Some(e.message());
                self.store_schedule(s, &next).await?;
                self.inner.ctx.emit(AppEvent::BackupFailed {
                    error: crate::transfers::ErrorInfoDto::from(e),
                });
            }
        }
        r
    }

    /// Run the scheduled backup if it is due and the vault is unlocked
    /// (called by the core's scheduler every 30 s; public for embedders
    /// and tests). `Some` when a backup was written.
    pub async fn run_due_backup(&self) -> AppResult<Option<BackupInfoDto>> {
        let Ok((s, u)) = self.unlocked().await else {
            return Ok(None);
        };
        let sch = self.backup_schedule_for(&s).await?;
        let due = sch.enabled
            && sch
                .next_run_at_ms
                .is_some_and(|t| t <= ms(&cc_protocol::Timestamp::now()));
        if !due {
            return Ok(None);
        }
        let _busy = match self.inner.backup_busy.try_lock() {
            Ok(g) => g,
            Err(_) => return Ok(None),
        };
        self.backup_now_for(&s, u).await.map(Some)
    }

    /// Restore a `.ccbackup` into a **new Local profile** (becomes active
    /// and unlocked). With the Recovery Key, pass `new_passphrase` to
    /// replace the forgotten one.
    pub async fn import_backup(
        &self,
        path: String,
        display_name: String,
        unlock: BackupUnlock,
        new_passphrase: Option<String>,
    ) -> AppResult<CreatedProfile> {
        let path = crate::validate::file_path("path", &path)?;
        crate::validate::display_name("display_name", &display_name)?;
        if let Some(p) = &new_passphrase {
            crate::validate::secret_text("new_passphrase", p)?;
        }
        let _transition = self
            .begin_profile_transition(crate::automation_transition::TransitionAction::Switch)
            .await?;
        let restored = blocking(move || {
            let meta = std::fs::metadata(&path)?;
            if meta.len() as usize > MAX_BACKUP_BYTES {
                return Err(AppError::Backup("file too large".into()));
            }
            let backup = decode_backup_from(std::fs::File::open(&path)?)?;
            Ok(match &unlock {
                BackupUnlock::Passphrase(p) => {
                    restore_backup_with_passphrase(backup, &SecretString::from(p.clone()))?
                }
                BackupUnlock::RecoveryKey(k) => {
                    restore_backup_with_recovery(backup, &SecretString::from(k.clone()))?
                }
            })
        })
        .await?;
        let vault_id = restored.backup.vault_id;
        let (pid, storage, identity) = self
            .new_profile_storage(&display_name, ProfileKind::Local)
            .await?;
        let r = async {
            storage
                .put_profile(Profile::new_local(
                    pid,
                    identity.device_id(),
                    Some(display_name.trim().to_owned()),
                ))
                .await?;
            let classes: HashMap<_, _> = restored.classes.iter().copied().collect();
            let did = Some(identity.device_id());
            let export = VaultExport {
                vault_id,
                password_envelope: Some(local_key_envelope(
                    vault_id,
                    restored.backup.password_envelope.clone(),
                    did,
                )),
                recovery_envelope: Some(local_key_envelope(
                    vault_id,
                    restored.backup.recovery_envelope.clone(),
                    did,
                )),
                objects: restored
                    .backup
                    .objects
                    .iter()
                    .filter(|o| !o.deleted)
                    .filter_map(|o| {
                        o.body.clone().map(|body| ExportedObject {
                            object_id: o.object_id,
                            revision: o.revision,
                            body,
                            kek_class_hint: classes.get(&o.object_id).copied(),
                        })
                    })
                    .collect(),
                exported_at: restored.backup.created_at,
            };
            storage
                .write(move |tx| {
                    tx.import_vault(&export)?;
                    tx.setting_set(VAULT_ID_SETTING, &vault_id)
                })
                .await?;
            let session =
                Session::with_storage(self.inner.ctx.clone(), pid, storage.clone()).await?;
            let pin = session
                .check_vault_key(&restored.unlocked, crate::key_trust::KeySource::Backup)
                .await?;
            session.store_pin(pin).await?;
            // The database key moves under the vault key (S5).
            session.seal_storage(&restored.unlocked).await?;
            session.install_unlocked(restored.unlocked).await?;
            Ok::<_, AppError>(session)
        }
        .await;
        let session = match r {
            Ok(s) => s,
            Err(e) => {
                self.discard_profile(pid, Some(storage)).await;
                return Err(e);
            }
        };
        self.activate(session.clone(), &_transition).await?;
        if let Some(p) = new_passphrase {
            self.set_new_passphrase(p).await?;
        }
        tracing::info!(profile_id = %pid, vault_id = %vault_id, "backup restored");
        let profile = self
            .active_profile()
            .await?
            .ok_or(AppError::NoActiveProfile)?;
        Ok(CreatedProfile {
            profile,
            recovery_kit: None,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backups_are_written_without_following_planted_files() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("vault.ccbackup");
        write_private(&path, b"first").unwrap();
        write_private(&path, b"second").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"second");
        // No temporary files are left behind.
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
            // Symlinks at the old fixed temporary name and at the target
            // are replaced, never written through.
            let victim = dir.path().join("victim");
            std::fs::write(&victim, b"keep").unwrap();
            let target = dir.path().join("linked.ccbackup");
            std::os::unix::fs::symlink(&victim, &target).unwrap();
            std::os::unix::fs::symlink(&victim, dir.path().join("linked.ccbackup.tmp")).unwrap();
            write_private(&target, b"backup").unwrap();
            assert_eq!(std::fs::read(&victim).unwrap(), b"keep");
            assert!(!std::fs::symlink_metadata(&target)
                .unwrap()
                .file_type()
                .is_symlink());
            assert_eq!(std::fs::read(&target).unwrap(), b"backup");
        }
    }

    #[test]
    fn file_names_and_versions() {
        let t = cc_protocol::Timestamp::from_seconds(1_790_000_000).unwrap();
        let n = backup_file_name("My Vault/../x", t);
        assert!(
            n.starts_with("My_Vault_.._x-") && n.ends_with(".ccbackup"),
            "{n}"
        );
        assert!(!n.contains('/'));
        assert!(backup_file_name("///", t).starts_with("vault-"));
        assert_eq!(format_version("ccbackup-v1"), 1);
        assert_eq!(format_version("ccbackup-v12"), 12);
        assert_eq!(format_version("weird"), 1);
    }
}
