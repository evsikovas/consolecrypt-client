use super::schedule;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

const TITLE: &str = "# ConsoleCrypt: ";
const PAUSED: &str = "# ConsoleCrypt disabled: ";
pub(super) const LIMIT: usize = 256 * 1024;

#[derive(Debug, Serialize)]
pub(super) struct Job {
    pub line: usize,
    pub name: String,
    pub expression: String,
    pub command: String,
    pub enabled: bool,
    pub user: String,
    pub zone: String,
    pub source: String,
    pub supported: bool,
}

fn next_token<'a>(rest: &mut &'a str) -> Option<&'a str> {
    let line = rest.trim_start_matches([' ', '\t']);
    let end = line.find([' ', '\t']).unwrap_or(line.len());
    *rest = &line[end..];
    (!line.is_empty()).then_some(&line[..end])
}

fn assignment(line: &str) -> Option<(&str, &str)> {
    let (key, value) = line.split_once('=')?;
    let key = key.trim();
    if key.is_empty()
        || key.as_bytes()[0].is_ascii_digit()
        || !key.bytes().all(|c| c == b'_' || c.is_ascii_alphanumeric())
    {
        return None;
    }
    let val = value.trim();
    let val = val
        .strip_prefix('"')
        .and_then(|v| v.strip_suffix('"'))
        .or_else(|| val.strip_prefix('\'').and_then(|v| v.strip_suffix('\'')))
        .unwrap_or(val);
    Some((key, val))
}

pub(super) fn jobs(raw: &str, user: &str, zone: &str, source: &str) -> (Vec<Job>, usize, String) {
    let mut jobs = Vec::new();
    let mut unknown = 0;
    let mut name = "";
    let server_zone = zone;
    let mut zone = zone.to_owned();
    for (line, body) in raw.lines().enumerate() {
        if let Some(title) = body.strip_prefix(TITLE) {
            name = title;
            continue;
        }
        let title = std::mem::take(&mut name);
        let (body, enabled) = body
            .strip_prefix(PAUSED)
            .map_or((body, true), |s| (s, false));
        let body = body.trim_start();
        if body.is_empty() || body.starts_with('#') {
            continue;
        }
        if let Some((key, val)) = assignment(body) {
            if key == "CRON_TZ" {
                // Invalid zone names must not be copied into every job in a large table.
                zone = match val.len() {
                    0 => server_zone,
                    1..=256 => val,
                    _ => "",
                }
                .to_owned();
            }
            continue;
        }
        let mut rest = body;
        let expression = if body.starts_with('@') {
            next_token(&mut rest).unwrap().to_string()
        } else {
            (0..5)
                .filter_map(|_| next_token(&mut rest))
                .collect::<Vec<_>>()
                .join(" ")
        };
        let owner = if source.is_empty() {
            user
        } else {
            next_token(&mut rest).unwrap_or_default()
        };
        let command = rest.trim_start_matches([' ', '\t']);
        if command.is_empty() || owner.is_empty() {
            unknown += 1;
            continue;
        }
        jobs.push(Job {
            line,
            name: title.to_owned(),
            supported: schedule::valid(&expression),
            expression,
            command: command.into(),
            enabled,
            user: owner.into(),
            zone: zone.clone(),
            source: source.into(),
        });
    }
    (jobs, unknown, zone)
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub(super) enum Change {
    Save {
        line: Option<usize>,
        name: String,
        enabled: Option<bool>,
        expression: String,
        command: String,
    },
    Toggle {
        line: usize,
    },
    Delete {
        line: usize,
    },
}
pub(super) fn edit(raw: &str, change: Change) -> Option<String> {
    let mut rows: Vec<_> = raw.split_inclusive('\n').map(str::to_owned).collect();
    let line = match &change {
        Change::Save { line, .. } => *line,
        Change::Toggle { line } | Change::Delete { line } => Some(*line),
    };
    let index = line.unwrap_or(rows.len());
    if let Some(i) = line {
        if !jobs(raw, "user", "", "")
            .0
            .iter()
            .any(|j| j.line == i && j.supported)
        {
            return None;
        }
    }
    let title_start = if line.is_some() && index > 0 && rows[index - 1].starts_with(TITLE) {
        index - 1
    } else {
        index
    };
    match change {
        Change::Toggle { .. } => {
            let row = &rows[index];
            rows[index] = row
                .strip_prefix(PAUSED)
                .map_or_else(|| format!("{PAUSED}{row}"), str::to_owned);
        }
        Change::Delete { .. } => {
            rows.drain(title_start..=index);
        }
        Change::Save {
            name,
            expression,
            command,
            enabled,
            ..
        } => {
            if name.len() > 180
                || name.contains(['\n', '\r', '\0'])
                || command.trim().is_empty()
                || command.contains(['\n', '\r', '\0'])
                || !schedule::valid(&expression)
            {
                return None;
            }
            let prefix = if (line.is_none() && enabled == Some(false))
                || rows.get(index).is_some_and(|s| s.starts_with(PAUSED))
            {
                PAUSED
            } else {
                ""
            };
            let entry = format!("{prefix}{} {}\n", expression.trim(), command.trim_start());
            if entry.len() > 998 {
                return None;
            }
            let mut replacement = Vec::new();
            if line.is_none() && rows.last().is_some_and(|s| !s.ends_with('\n')) {
                replacement.push("\n".into());
            }
            if !name.trim().is_empty() {
                replacement.push(format!("{TITLE}{}\n", name.trim()));
            }
            replacement.push(entry);
            rows.splice(
                title_start..index + usize::from(line.is_some()),
                replacement,
            );
        }
    }
    let output = rows.concat();
    (output.len() <= LIMIT).then_some(output)
}

/// Cron passes unescaped percent-separated data to the command on stdin.
pub(super) fn manual_command(raw: &str, job: &Job) -> (String, Vec<u8>) {
    use cc_docker_core::compose::shell_quote;
    let mut environment = BTreeMap::new();
    for line in raw.lines().take(job.line) {
        if let Some((k, v)) = assignment(line) {
            environment.insert(k, v);
        }
    }
    let shell = shell_quote(environment.get("SHELL").copied().unwrap_or("/bin/sh"));
    let dir = environment
        .get("HOME")
        .map(|v| shell_quote(v))
        .unwrap_or_else(|| "\"$HOME\"".into());
    let mut cmd = String::new();
    let mut input = String::new();
    let mut in_input = false;
    let mut slash = false;
    for ch in job.command.chars() {
        if ch == '%' && !slash {
            if in_input {
                input.push('\n')
            } else {
                in_input = true
            }
            continue;
        }
        let dest = if in_input { &mut input } else { &mut cmd };
        if slash && ch != '%' {
            dest.push('\\');
        }
        if ch == '\\' && !slash {
            slash = true;
            continue;
        }
        dest.push(ch);
        slash = false;
    }
    if slash {
        (if in_input { &mut input } else { &mut cmd }).push('\\');
    }
    if !input.is_empty() && !input.ends_with('\n') {
        input.push('\n');
    }
    let env = environment
        .iter()
        .filter(|(k, _)| **k != "LOGNAME" && **k != "USER")
        .map(|(k, v)| shell_quote(&format!("{k}={v}")))
        .collect::<Vec<_>>()
        .join(" ");
    (
        format!(
            "cd {dir} && exec env -i HOME=\"$HOME\" LOGNAME=\"$(id -un)\" USER=\"$(id -un)\" PATH=/usr/bin:/bin SHELL=/bin/sh {env} {shell} -c {}",
            shell_quote(&cmd)
        ),
        input.into_bytes(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preserves_unrelated_bytes_and_checks_indices() {
        let tab = "# note\nMAILTO=\"\"\n0 4 * * 1  echo ok \n# tail\n";
        let paused = edit(tab, Change::Toggle { line: 2 }).unwrap();
        assert_eq!(edit(&paused, Change::Toggle { line: 2 }).unwrap(), tab);
        assert!(edit(tab, Change::Delete { line: 1 }).is_none());
        let renamed = edit(
            tab,
            Change::Save {
                line: Some(2),
                enabled: None,
                name: "backup".into(),
                expression: "@daily".into(),
                command: "/opt/backup".into(),
            },
        )
        .unwrap();
        assert_eq!(jobs(&renamed, "me", "UTC", "").0[0].name, "backup");
        assert_eq!(
            edit(&renamed, Change::Delete { line: 3 }).unwrap(),
            "# note\nMAILTO=\"\"\n# tail\n"
        );
    }
    #[test]
    fn system_owner_timezone_and_stdin() {
        let raw = "CRON_TZ=Europe/Moscow\n0 1 * * * root cat%foo%bar\n";
        let j = &jobs(raw, "deploy", "UTC", "/etc/crontab").0[0];
        assert_eq!(
            (&*j.zone, &*j.user, &*j.command),
            ("Europe/Moscow", "root", "cat%foo%bar")
        );
        assert_eq!(manual_command(raw, j).1, b"foo\nbar\n");
    }
}
