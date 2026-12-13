//! Application data directories and per-profile paths
//! (`<app data>/profiles/<id>/vault.db`, CLIENT_ARCHITECTURE §4, ADR-0106).

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

/// Environment variable that overrides the data root (portable installs,
/// `cc` CLI end-to-end tests).
pub const DATA_DIR_ENV: &str = "CONSOLECRYPT_DATA_DIR";

/// `directories` project identifiers (matches the app bundle id
/// `io.consolecrypt.*`).
const QUALIFIER: &str = "io";
const ORGANIZATION: &str = "consolecrypt";
const APPLICATION: &str = "ConsoleCrypt";

/// Maximum profile id length.
pub const MAX_PROFILE_ID_LEN: usize = 64;

/// Errors resolving or creating directories.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum DirsError {
    /// No home / app-data directory could be determined.
    #[error("could not determine the application data directory")]
    NoDataDir,
    /// Profile ids are 1..=64 chars of `[A-Za-z0-9_-]` (they become path
    /// components; this rules out traversal like `..` or separators).
    #[error("invalid profile id")]
    InvalidProfileId,
    #[error("multiple legacy ConsoleCrypt data directories contain data")]
    MigrationConflict,
    #[error("I/O error: {0}")]
    Io(#[from] io::Error),
}

/// Root of all ConsoleCrypt data on this machine.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppDirs {
    root: PathBuf,
}

impl AppDirs {
    /// Permanent home-directory data root shared by every desktop OS.
    pub fn system() -> Result<Self, DirsError> {
        directories::BaseDirs::new()
            .map(|base| Self {
                root: base.home_dir().join(".consolecrypt"),
            })
            .ok_or(DirsError::NoDataDir)
    }

    /// [`DATA_DIR_ENV`] if set and non-empty, else the permanent home root.
    /// Legacy roots remain migratable in every release.
    pub fn from_env_or_system() -> Result<Self, DirsError> {
        match std::env::var_os(DATA_DIR_ENV) {
            Some(v) if !v.is_empty() => Ok(Self::with_root(PathBuf::from(v))),
            _ => {
                let target = Self::system()?;
                target.migrate_legacy()?;
                Ok(target)
            }
        }
    }

    fn migrate_legacy(&self) -> Result<(), DirsError> {
        if has_data(&self.root)? {
            return Ok(());
        }
        let mut legacy = Vec::new();
        if let Some(project) = directories::ProjectDirs::from(QUALIFIER, ORGANIZATION, APPLICATION) {
            legacy.push(project.data_local_dir().to_path_buf());
        }
        #[cfg(target_os = "macos")]
        if let Some(base) = directories::BaseDirs::new() {
            legacy.push(base.home_dir().join("Library/Containers/io.consolecrypt.consolecrypt/Data/Library/Application Support/io.consolecrypt.ConsoleCrypt"));
        }
        let populated = legacy
            .into_iter()
            .filter(|path| path != &self.root)
            .map(|path| has_data(&path).map(|has| (path, has)))
            .collect::<Result<Vec<_>, _>>()?
            .into_iter()
            .filter_map(|(path, has)| has.then_some(path))
            .collect::<Vec<_>>();
        if populated.len() > 1 {
            return Err(DirsError::MigrationConflict);
        }
        if let Some(source) = populated.first() {
            migrate_directory(source, &self.root)?;
        }
        Ok(())
    }

    /// Explicit root (tests, portable mode).
    pub fn with_root(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    /// The data root.
    pub fn root(&self) -> &Path {
        &self.root
    }

    /// `<root>/profiles`.
    pub fn profiles_dir(&self) -> PathBuf {
        self.root.join("profiles")
    }

    /// `<root>/logs` (redacted application logs; never secrets).
    pub fn logs_dir(&self) -> PathBuf {
        self.root.join("logs")
    }

    /// Paths of profile `profile_id` (not created).
    pub fn profile(&self, profile_id: &str) -> Result<ProfilePaths, DirsError> {
        validate_profile_id(profile_id)?;
        Ok(ProfilePaths {
            dir: self.profiles_dir().join(profile_id),
        })
    }

    /// Paths of profile `profile_id`, creating its directories (owner-only
    /// permissions on Unix).
    pub fn ensure_profile(&self, profile_id: &str) -> Result<ProfilePaths, DirsError> {
        let p = self.profile(profile_id)?;
        create_private_dir(&self.root)?;
        create_private_dir(&self.profiles_dir())?;
        create_private_dir(&p.dir)?;
        create_private_dir(&p.cache_dir())?;
        Ok(p)
    }

    /// Ids of existing profile directories (sorted; invalid names skipped).
    pub fn list_profiles(&self) -> Result<Vec<String>, DirsError> {
        let dir = self.profiles_dir();
        if !dir.exists() {
            return Ok(Vec::new());
        }
        let mut ids: Vec<String> = fs::read_dir(dir)?
            .filter_map(|e| e.ok())
            .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
            .filter_map(|e| e.file_name().into_string().ok())
            .filter(|n| validate_profile_id(n).is_ok())
            .collect();
        ids.sort();
        Ok(ids)
    }
}

/// Files of one profile (one local database + one vault, ADR-0106).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProfilePaths {
    dir: PathBuf,
}

impl ProfilePaths {
    /// `<root>/profiles/<id>`.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// SQLCipher database with objects, envelopes, outbox (storage-core).
    pub fn vault_db(&self) -> PathBuf {
        self.dir.join("vault.db")
    }

    /// Rebuildable local search index (search-core).
    pub fn search_db(&self) -> PathBuf {
        self.dir.join("search.db")
    }

    /// Disposable cache.
    pub fn cache_dir(&self) -> PathBuf {
        self.dir.join("cache")
    }
}

/// Check a profile id: 1..=64 chars of `[A-Za-z0-9_-]`.
pub fn validate_profile_id(id: &str) -> Result<(), DirsError> {
    let ok = !id.is_empty()
        && id.len() <= MAX_PROFILE_ID_LEN
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    if ok {
        Ok(())
    } else {
        Err(DirsError::InvalidProfileId)
    }
}

fn has_data(path: &Path) -> Result<bool, DirsError> {
    match fs::read_dir(path) {
        Ok(mut entries) => Ok(entries.next().transpose()?.is_some()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.into()),
    }
}

fn migrate_directory(source: &Path, target: &Path) -> Result<(), DirsError> {
    if target.exists() {
        if has_data(target)? {
            return Err(DirsError::MigrationConflict);
        }
        fs::remove_dir(target)?;
    }
    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)?;
    }
    if fs::rename(source, target).is_ok() {
        return Ok(());
    }
    let result = copy_directory(source, target).and_then(|()| fs::remove_dir_all(source));
    if let Err(error) = result {
        let _ = fs::remove_dir_all(target);
        return Err(error.into());
    }
    Ok(())
}

fn copy_directory(source: &Path, target: &Path) -> io::Result<()> {
    fs::create_dir(target)?;
    fs::set_permissions(target, fs::metadata(source)?.permissions())?;
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        let from = entry.path();
        let to = target.join(entry.file_name());
        if kind.is_symlink() {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "legacy storage contains a link"));
        }
        if kind.is_dir() {
            copy_directory(&from, &to)?;
        } else if kind.is_file() {
            let copied = fs::copy(&from, &to)?;
            if copied != entry.metadata()?.len() {
                return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "incomplete storage copy"));
            }
        } else {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "unsupported legacy storage entry"));
        }
    }
    Ok(())
}

fn create_private_dir(path: &Path) -> io::Result<()> {
    fs::create_dir_all(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn production_default_uses_the_permanent_home_directory() {
        let current = AppDirs::system().unwrap();
        let home = directories::BaseDirs::new().unwrap();
        assert_eq!(current.root(), home.home_dir().join(".consolecrypt"));
        assert_eq!(DATA_DIR_ENV, "CONSOLECRYPT_DATA_DIR");
        let prior = directories::ProjectDirs::from("io", "consolecrypt", "ConsoleCrypt").unwrap();
        assert_ne!(current.root(), prior.data_local_dir());
        // Pure path resolution: no user directories are opened or created.
    }

    #[test]
    fn legacy_directory_moves_without_changing_profile_files() {
        let tmp = tempfile::tempdir().unwrap();
        let source = tmp.path().join("legacy");
        let target = tmp.path().join("target");
        fs::create_dir_all(source.join("profiles/default")).unwrap();
        fs::write(source.join("profiles/default/vault.db"), b"encrypted fixture").unwrap();
        migrate_directory(&source, &target).unwrap();
        assert!(!source.exists());
        assert_eq!(fs::read(target.join("profiles/default/vault.db")).unwrap(), b"encrypted fixture");
    }

    #[test]
    fn profile_layout() {
        let tmp = tempfile::tempdir().unwrap();
        let dirs = AppDirs::with_root(tmp.path());
        let p = dirs.ensure_profile("default").unwrap();
        assert!(p.dir().is_dir());
        assert!(p.cache_dir().is_dir());
        assert_eq!(p.vault_db(), tmp.path().join("profiles/default/vault.db"));
        assert_eq!(p.search_db(), tmp.path().join("profiles/default/search.db"));
        dirs.ensure_profile("work-2").unwrap();
        assert_eq!(dirs.list_profiles().unwrap(), vec!["default", "work-2"]);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(p.dir()).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o700);
        }
    }

    #[test]
    fn profile_ids_cannot_escape() {
        let dirs = AppDirs::with_root("/tmp/x");
        for bad in [
            "",
            "..",
            "a/b",
            "a\\b",
            ".hidden",
            "sp ace",
            &"x".repeat(65),
        ] {
            assert!(dirs.profile(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn system_dir_resolves() {
        // CI machines always have a home directory.
        let d = AppDirs::system().unwrap();
        assert!(d.root().is_absolute());
        assert!(d.profiles_dir().ends_with("profiles"));
    }
}
