//! Device-local inbox for untrusted command suggestions. No SSH or vault access.
use crate::{AppError, AppResult};
use cc_platform_core::AppDirs;
use rusqlite::{params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use std::{fs, path::Path, time::Duration};

const TTL: i64 = 900;
const MAX_PENDING: i64 = 32;

#[derive(Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(crate) struct CommandSpec {
    pub argv: Vec<String>,
    pub cwd: String,
}

impl CommandSpec {
    pub(crate) fn encode(&self) -> AppResult<String> {
        let data = serde_json::to_string(self).map_err(|_| invalid("invalid_task_command"))?;
        if self.argv.is_empty()
            || self.argv.len() > 64
            || !self.argv[0].starts_with('/')
            || (!self.cwd.is_empty() && !self.cwd.starts_with('/'))
            || self
                .argv
                .iter()
                .chain([&self.cwd])
                .any(|s| s.contains('\0'))
            || data.len() > 4096
        {
            return Err(invalid("invalid_task_command"));
        }
        Ok(data)
    }
}

fn invalid(rule: &str) -> AppError {
    AppError::invalid("session_agent", rule)
}
fn db_error(_: rusqlite::Error) -> AppError {
    invalid("task_inbox_unavailable")
}

fn open(root: &Path, create: bool) -> AppResult<Option<Connection>> {
    let dir = root.join("task-proposals");
    let path = dir.join("inbox.sqlite");
    if !create && !path.try_exists()? {
        return Ok(None);
    }
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&dir)?;
    let meta = fs::symlink_metadata(&dir)?;
    if !meta.is_dir() {
        return Err(invalid("task_inbox_unavailable"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.mode() & 0o077 != 0 || meta.uid() != rustix::process::geteuid().as_raw() {
            return Err(invalid("task_inbox_unavailable"));
        }
    }
    let mut flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW;
    if create {
        flags |= OpenFlags::SQLITE_OPEN_CREATE;
    }
    let db = Connection::open_with_flags(path, flags).map_err(db_error)?;
    db.busy_timeout(Duration::from_secs(2)).map_err(db_error)?;
    db.execute_batch(
        "PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS pending (
        id TEXT PRIMARY KEY, expires INTEGER NOT NULL, spec TEXT NOT NULL)",
    )
    .map_err(db_error)?;
    db.execute("DELETE FROM pending WHERE expires <= unixepoch()", [])
        .map_err(db_error)?;
    Ok(Some(db))
}

/// Store one suggestion locally. Its ID is a public reference, never a capability.
pub fn submit(data_dir: Option<&str>, argv: Vec<String>, cwd: String) -> AppResult<String> {
    let spec = CommandSpec { argv, cwd }.encode()?;
    let dirs = match data_dir {
        Some(p) => AppDirs::with_root(p),
        None => AppDirs::from_env_or_system()?,
    };
    let db = open(dirs.root(), true)?.ok_or_else(|| invalid("task_inbox_unavailable"))?;
    let id = uuid::Uuid::new_v4().simple().to_string();
    let added = db
        .execute(
            "INSERT INTO pending SELECT ?1, unixepoch()+?2, ?3
        WHERE (SELECT COUNT(*) FROM pending) < ?4",
            params![id, TTL, spec, MAX_PENDING],
        )
        .map_err(db_error)?;
    if added == 0 {
        return Err(invalid("task_inbox_full"));
    }
    Ok(id)
}

#[derive(Serialize)]
pub(crate) struct Suggestion {
    id: String,
    #[serde(flatten)]
    spec: CommandSpec,
}

pub(crate) fn list(root: &Path) -> AppResult<Vec<Suggestion>> {
    let Some(db) = open(root, false)? else {
        return Ok(Vec::new());
    };
    let mut stmt = db
        .prepare("SELECT id, spec FROM pending ORDER BY rowid DESC LIMIT 32")
        .map_err(db_error)?;
    let rows = stmt
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        .map_err(db_error)?;
    let mut items = Vec::new();
    for row in rows {
        let (id, json) = row.map_err(db_error)?;
        let spec: CommandSpec =
            serde_json::from_str(&json).map_err(|_| invalid("invalid_task_command"))?;
        spec.encode()?;
        items.push(Suggestion { id, spec });
    }
    Ok(items)
}

/// Compare and consume inside one write. Only the exact reviewed arguments can launch.
pub(crate) fn take(root: &Path, id: &str, expected: Option<&str>) -> AppResult<()> {
    if !cc_task_access::valid_id(id) {
        return Err(invalid("invalid_task_id"));
    }
    let db = open(root, false)?.ok_or_else(|| invalid("task_proposal_gone"))?;
    let changed = db
        .execute(
            "DELETE FROM pending WHERE id=?1 AND expires>unixepoch()
        AND (?2 IS NULL OR spec=?2)",
            params![id, expected],
        )
        .map_err(db_error)?;
    if changed != 1 {
        return Err(invalid("task_proposal_gone"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_first_exact_review_can_consume_a_live_proposal() {
        let dir = tempfile::tempdir().unwrap();
        let argv = vec!["/usr/bin/printf".into(), " ".into(), "".into()];
        let id = submit(dir.path().to_str(), argv.clone(), String::new()).unwrap();
        let item = list(dir.path()).unwrap().pop().unwrap();
        assert_eq!(item.spec.argv, argv);
        assert!(take(dir.path(), &id, Some("different")).is_err());
        let encoded = item.spec.encode().unwrap();
        std::thread::scope(|s| {
            let claim = || take(dir.path(), &id, Some(&encoded)).is_ok();
            let a = s.spawn(claim);
            let b = s.spawn(claim);
            assert_ne!(a.join().unwrap(), b.join().unwrap());
        });
        assert!(list(dir.path()).unwrap().is_empty());
    }

    #[test]
    fn expired_and_dismissed_proposals_cannot_be_approved() {
        let dir = tempfile::tempdir().unwrap();
        let create =
            || submit(dir.path().to_str(), vec!["/bin/date".into()], String::new()).unwrap();
        let dismissed = create();
        let expired = create();
        let spec = list(dir.path()).unwrap()[0].spec.encode().unwrap();
        take(dir.path(), &dismissed, None).unwrap();
        open(dir.path(), false)
            .unwrap()
            .unwrap()
            .execute("UPDATE pending SET expires=0", [])
            .unwrap();
        for id in [dismissed, expired] {
            assert!(take(dir.path(), &id, Some(&spec)).is_err());
        }
    }
}
