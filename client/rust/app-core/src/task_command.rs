//! An exact command approved by the vault owner.
use crate::{AppError, AppResult};
use serde::{Deserialize, Serialize};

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
