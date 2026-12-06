use crate::{CliError, R};
use clap::{Args, Subcommand, ValueEnum};
use std::{
    fs,
    io::{ErrorKind, Write},
    path::PathBuf,
};

#[derive(Debug, Clone, Copy, ValueEnum)]
pub enum Guide {
    Tasks,
    Results,
}

impl Guide {
    fn package(self) -> (&'static str, &'static str) {
        match self {
            Self::Tasks => ("cc-run", include_str!("../../../../skills/cc-run/SKILL.md")),
            Self::Results => (
                "cc-result",
                include_str!("../../../../skills/cc-result/SKILL.md"),
            ),
        }
    }
}

#[derive(Debug, Subcommand)]
pub enum Skill {
    /// Print the instructions shipped with this CLI.
    Show {
        #[arg(long, value_enum, default_value = "tasks")]
        kind: Guide,
    },
    /// Install the shared skill. Existing edited files are preserved.
    Setup(Location),
    /// Check the installed skill without changing it.
    Status(Location),
    /// Remove only an unchanged copy shipped by this CLI.
    Remove(Location),
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum Client {
    Codex,
    Claude,
    Antigravity,
    Opencode,
    Pi,
}

#[derive(Debug, Args)]
pub struct Location {
    #[arg(long, value_enum, default_value = "tasks")]
    kind: Guide,
    #[arg(long, value_enum, default_value = "codex")]
    agent: Client,
    /// Use the current project's skill directory instead of the user directory.
    #[arg(long)]
    project: bool,
    #[arg(long)]
    dry_run: bool,
}
impl Location {
    fn root(&self) -> R<PathBuf> {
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
        Ok(root.join("skills").join(self.kind.package().0))
    }
}
fn err(e: std::io::Error) -> CliError {
    CliError::Usage(e.to_string())
}

pub fn run(action: &Skill) -> R<i32> {
    let location = match action {
        Skill::Show { kind } => {
            print!("{}", kind.package().1);
            return Ok(0);
        }
        Skill::Setup(l) | Skill::Status(l) | Skill::Remove(l) => l,
    };
    let root = location.root()?;
    let guide = location.kind.package().1.replace("\r\n", "\n");
    let path = root.join("SKILL.md");
    if root.is_symlink() || path.is_symlink() {
        return Err(CliError::Usage("skill path is a symbolic link".into()));
    }
    let state = match fs::read(&path) {
        Ok(content)
            if std::str::from_utf8(&content).is_ok_and(|s| s.replace("\r\n", "\n") == guide) =>
        {
            "current"
        }
        Ok(_) => "modified",
        Err(e) if e.kind() == ErrorKind::NotFound => "missing",
        Err(e) => return Err(err(e)),
    };
    if state == "modified" && !matches!(action, Skill::Status(_)) {
        return Err(CliError::Usage(
            "existing skill was edited; preserved".into(),
        ));
    }
    let mut result = state;
    match action {
        Skill::Setup(_) if state == "missing" => {
            if !location.dry_run {
                fs::create_dir_all(&root).map_err(err)?;
                let mut staged = tempfile::NamedTempFile::new_in(&root).map_err(err)?;
                staged.write_all(guide.as_bytes()).map_err(err)?;
                staged.persist_noclobber(&path).map_err(|e| err(e.error))?;
            }
            result = if location.dry_run {
                "would_install"
            } else {
                "installed"
            };
        }
        Skill::Remove(_) if state == "current" => {
            if !location.dry_run {
                fs::remove_file(&path).map_err(err)?;
                let _ = fs::remove_dir(&root);
            }
            result = if location.dry_run {
                "would_remove"
            } else {
                "removed"
            };
        }
        _ => {}
    }
    println!("{}", serde_json::json!({"state":result,"path":path}));
    Ok(0)
}
