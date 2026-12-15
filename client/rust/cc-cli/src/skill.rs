use crate::{CliError, R};
use clap::{Args, Subcommand, ValueEnum};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{ErrorKind, Write},
    path::{Path, PathBuf},
};

const GUIDE: &str = include_str!("../../../../skills/cc-cli/SKILL.md");
const NAME: &str = "cc-cli";
const RECEIPT: &str = ".consolecrypt-skill.sha256";

// SHA-256 of the LF-normalized guides distributed before cc-cli. Do not remove
// a user's legacy guide unless its complete contents match a shipped version.
const LEGACY: &[(&str, &[&str])] = &[
    (
        "cc-run",
        &[
            "37f472c69196e42aada5fc477e7cdce5103870e8f8ba7d69f47bd7b623c161b3",
            "df9696c5e767ee00196269f81d4c556adfe4d8b53674c8b285c56d9f20b8d349",
            "5feb7d882644056f7c327d5e84be032e7f3e0b37bed310d1fa6d60892b887b7c",
            "a341ed35aa189f4b6736802d937f0e52ffcca7c758a3e0acb402af6fc8acd3ed",
            "7508cd50d168231fbe2c6365f80721123371867072867076fa296d497dd538e0",
        ],
    ),
    (
        "cc-result",
        &[
            "de73021e4bb9effc030ddaba18816f1ef8c23243987eba880154fcd706c5e44a",
            "7c2ee4e4d9df205994082040c8eb3e9891216d2e8642ea324dbeaed9e61e6ef7",
            "91f68c886e90e7455e8097078fea64c134a1282af77d0a45bbdd4af6f2c352f8",
        ],
    ),
];

#[derive(Debug, Clone, Copy, ValueEnum)]
pub enum LegacyKind {
    Tasks,
    Results,
}

#[derive(Debug, Subcommand)]
pub enum Skill {
    /// Print the combined run and result guide shipped with this CLI.
    Show {
        #[arg(long, value_enum, hide = true)]
        kind: Option<LegacyKind>,
    },
    /// Install or update cc-cli and migrate unchanged legacy guides.
    Setup {
        #[command(flatten)]
        location: Location,
        /// Refresh an unchanged installed guide.
        #[arg(long)]
        reinstall: bool,
    },
    /// Report installed and bundled guide versions.
    Status(Location),
    /// Remove only a managed guide.
    Remove(Location),
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum Client {
    Codex,
    Claude,
    Antigravity,
    Kimi,
    Opencode,
    Pi,
}

#[derive(Debug, Args)]
pub struct Location {
    // Older clients passed --kind for each half of the same workflow.
    #[arg(long, value_enum, hide = true)]
    kind: Option<LegacyKind>,
    #[arg(long, value_enum, default_value = "codex")]
    agent: Client,
    /// Use the current project's skill directory instead of the user directory.
    #[arg(long)]
    project: bool,
    #[arg(long)]
    dry_run: bool,
}
impl Location {
    fn directory(&self) -> R<PathBuf> {
        let home = || {
            std::env::home_dir().ok_or_else(|| CliError::Usage("home directory unavailable".into()))
        };
        let root = if self.project {
            let cwd = std::env::current_dir().map_err(err)?;
            cwd.join(if matches!(self.agent, Client::Claude) {
                ".claude"
            } else {
                ".agents"
            })
        } else if matches!(self.agent, Client::Claude) {
            match std::env::var_os("CLAUDE_CONFIG_DIR") {
                Some(p) => PathBuf::from(p),
                None => home()?.join(".claude"),
            }
        } else if matches!(self.agent, Client::Antigravity) {
            home()?.join(".gemini").join("config")
        } else {
            home()?.join(".agents")
        };
        Ok(root.join("skills"))
    }
}
fn err(e: std::io::Error) -> CliError {
    CliError::Usage(e.to_string())
}

fn redirected(metadata: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        // A directory junction also redirects writes on Windows.
        metadata.file_attributes() & 0x400 != 0
    }
    #[cfg(not(windows))]
    {
        metadata.file_type().is_symlink()
    }
}

fn redirected_directory(path: &Path) -> R<bool> {
    match fs::symlink_metadata(path) {
        Ok(info) => Ok(!info.is_dir() || redirected(&info)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
        Err(e) => Err(err(e)),
    }
}

fn safe_file(path: &Path) -> R<Option<String>> {
    match fs::symlink_metadata(path) {
        Ok(info) if info.is_file() && !redirected(&info) && info.len() <= 128 * 1024 => {
            // Invalid UTF-8 cannot match our guide, and must be preserved.
            Ok(Some(
                fs::read_to_string(path).map_err(err)?.replace("\r\n", "\n"),
            ))
        }
        Ok(_) => Err(CliError::Usage(
            "unexpected skill file type or size; preserved".into(),
        )),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(err(e)),
    }
}

fn digest(text: &str) -> String {
    hex::encode(Sha256::digest(text.as_bytes()))
}
// Accept the release identity from bump-version.py and older guides without a build.
fn skill_version(value: &str) -> bool {
    fn number(part: &str) -> bool {
        !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit())
    }
    let release = match value.split_once('+') {
        Some((release, build)) if number(build) && !build.starts_with('0') => release,
        Some(_) => return false,
        None => value,
    };
    let base = match release.split_once("-dev.") {
        Some((base, revision)) if number(revision) && !revision.starts_with('0') => base,
        Some(_) => return false,
        None => release,
    };
    base.split('.').count() == 3 && base.split('.').all(number)
}

fn version(guide: &str) -> Option<&str> {
    guide
        .strip_prefix("---\n")?
        .split("\n---")
        .next()?
        .lines()
        .find_map(|s| s.strip_prefix("  version: ").map(|v| v.trim_matches('"')))
        .filter(|s| s.len() <= 64 && skill_version(s))
}

fn write_file(path: &Path, text: &str, fresh: bool) -> R {
    let mut stage = tempfile::NamedTempFile::new_in(path.parent().unwrap()).map_err(err)?;
    stage.write_all(text.as_bytes()).map_err(err)?;
    if fresh {
        stage.persist_noclobber(path)
    } else {
        stage.persist(path)
    }
    .map_err(|e| err(e.error))?;
    Ok(())
}

#[derive(Default)]
struct LegacyCopies {
    managed: Vec<PathBuf>,
    preserved: Vec<&'static str>,
}

fn legacy_copies(dir: &Path, kind: Option<LegacyKind>) -> R<LegacyCopies> {
    let mut copies = LegacyCopies::default();
    for &(name, hashes) in LEGACY {
        if matches!(
            (kind, name),
            (Some(LegacyKind::Tasks), "cc-result") | (Some(LegacyKind::Results), "cc-run")
        ) {
            continue;
        }
        let folder = dir.join(name);
        let path = folder.join("SKILL.md");
        if redirected_directory(&folder)? {
            copies.preserved.push(name);
            continue;
        }
        match safe_file(&path) {
            Ok(Some(text)) if hashes.contains(&digest(&text).as_str()) => copies.managed.push(path),
            Ok(None) => {}
            Ok(Some(_)) | Err(CliError::Usage(_)) => copies.preserved.push(name),
            Err(error) => return Err(error),
        }
    }
    Ok(copies)
}

fn remove_file(path: &Path) -> R {
    fs::remove_file(path).map_err(err)?;
    let _ = fs::remove_dir(path.parent().unwrap()); // Leave any other user files in place.
    Ok(())
}

pub fn run(action: &Skill) -> R<i32> {
    let location = match action {
        Skill::Show { .. } => {
            print!("{GUIDE}");
            return Ok(0);
        }
        Skill::Setup { location, .. } | Skill::Status(location) | Skill::Remove(location) => {
            location
        }
    };
    let dir = location.directory()?;
    let root = dir.join(NAME);
    let path = root.join("SKILL.md");
    let receipt = root.join(RECEIPT);
    if redirected_directory(&root)? {
        return Err(CliError::Usage(
            "skill path is a symbolic link; preserved".into(),
        ));
    }
    let remove_legacy = matches!(action, Skill::Remove(_)) && location.kind.is_some();
    let old = legacy_copies(&dir, if remove_legacy { location.kind } else { None })?;
    if remove_legacy {
        if !location.dry_run {
            for p in &old.managed {
                remove_file(p)?;
            }
        }
        let result = if !old.preserved.is_empty() {
            "modified"
        } else if old.managed.is_empty() {
            "missing"
        } else if location.dry_run {
            "would_remove"
        } else {
            "removed"
        };
        println!(
            "{}",
            serde_json::json!({"state":result,"preserved_legacy":old.preserved})
        );
        return Ok(0);
    }
    let bundled = GUIDE.replace("\r\n", "\n");
    let bundled_hash = digest(&bundled);
    let installed = safe_file(&path)?;
    let stamp = safe_file(&receipt)?;
    let valid_receipt = stamp
        .as_deref()
        .is_none_or(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()));
    let mut state = match installed.as_deref() {
        _ if !valid_receipt => "modified",
        Some(text) if text == bundled => "current",
        Some(text) if stamp.as_deref() == Some(&digest(text)) => "outdated",
        Some(_) => "modified",
        None if !old.managed.is_empty() => "legacy",
        None => "missing",
    };
    let mut installed_version = installed.as_deref().and_then(version);
    if state == "modified" && !matches!(action, Skill::Status(_)) {
        return Err(CliError::Usage(
            "existing skill was edited; preserved".into(),
        ));
    }
    match action {
        Skill::Setup { reinstall, .. } => {
            let refresh = state != "current" || *reinstall;
            if !location.dry_run {
                fs::create_dir_all(&root).map_err(err)?;
                if refresh {
                    write_file(&path, &bundled, installed.is_none())?;
                }
                if stamp.as_deref() != Some(&bundled_hash) {
                    write_file(&receipt, &bundled_hash, stamp.is_none())?;
                }
                for p in &old.managed {
                    remove_file(p)?;
                }
            }
            if refresh {
                state = if location.dry_run {
                    "would_install"
                } else {
                    "installed"
                };
                if !location.dry_run {
                    installed_version = version(&bundled);
                }
            }
        }
        Skill::Remove(_) if installed.is_some() => {
            if !location.dry_run {
                if stamp.is_some() {
                    fs::remove_file(&receipt).map_err(err)?;
                }
                remove_file(&path)?;
                installed_version = None;
            }
            state = if location.dry_run {
                "would_remove"
            } else {
                "removed"
            };
        }
        _ => {}
    }
    println!(
        "{}",
        serde_json::json!({"state":state,"path":path,"bundled_version":version(&bundled),
        "installed_version":installed_version,"preserved_legacy":old.preserved})
    );
    Ok(0)
}

#[cfg(test)]
mod tests {
    use super::{skill_version, version, GUIDE};

    #[test]
    fn guide_versions_follow_client_builds_and_allow_legacy_installs() {
        let guide = GUIDE.replace("\r\n", "\n");
        assert_eq!(version(&guide), Some(env!("CC_APP_VERSION")));
        for valid in ["1.5.3", "1.5.5+122049", "1.5.5-dev.2+92"] {
            assert!(skill_version(valid));
        }
        for invalid in ["", "1.5", "1..3", "1.5.3+", "1.5.3+1+2", "1.5.3-dev.x+3"] {
            assert!(!skill_version(invalid));
        }
    }
}
