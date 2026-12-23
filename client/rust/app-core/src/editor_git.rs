use crate::app::AppCore;
use crate::error::{AppError, AppResult};
use crate::sftp_browser::remote_path_arg;
use cc_docker_core::compose::shell_quote;
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

impl AppCore {
    pub async fn editor_git_action(
        &self,
        id: Option<String>,
        directory: String,
        action: String,
        value: String,
    ) -> AppResult<serde_json::Value> {
        let path = remote_path_arg("directory", &directory)?;
        let (_, unlocked) = self.unlocked().await?;
        let ssh = match id {
            Some(id) if path.starts_with('/') => Some(unlocked.ssh.sftp_transport(&id).await?),
            None if std::path::Path::new(&path).is_absolute() => None,
            _ => return Err(AppError::invalid("directory", "expected an absolute path")),
        };
        Repository {
            path: &path,
            ssh: ssh.as_deref(),
        }
        .run(&action, &value)
        .await
    }
}

struct Repository<'a> {
    path: &'a str,
    ssh: Option<&'a cc_ssh_core::SshSession>,
}

impl Repository<'_> {
    async fn execute(&self, request: &Request<'_>) -> AppResult<Output> {
        let Some(ssh) = self.ssh else {
            return request.local(self.path).await;
        };
        let out = ssh
            .exec_bounded_input(
                &request.remote_command(self.path),
                request.input.as_bytes(),
                LIMIT,
                tokio::time::sleep(request.timeout()),
            )
            .await?
            .ok_or(AppError::Cancelled)?;
        Ok((
            out.exit_status
                .and_then(|c| i32::try_from(c).ok())
                .unwrap_or(-1),
            out.stdout,
            out.stderr,
        ))
    }

    async fn run(&self, action: &str, value: &str) -> AppResult<serde_json::Value> {
        use serde_json::json;
        use sha2::{Digest, Sha256};
        if action != "discardBlock" {
            let request = Request::new(action, value)?;
            return Ok(request.response(self.execute(&request).await?));
        }
        // Only a location and a fingerprint cross the bridge. Never accept a
        // caller-supplied patch or send file contents in command arguments.
        #[derive(serde::Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Selection {
            path: String,
            line: usize,
            digest: String,
        }
        let invalid = || AppError::invalid("git", "invalid change selection");
        if value.len() > 64 * 1024 {
            return Err(invalid());
        }
        let selection: Selection = serde_json::from_str(value).map_err(|_| invalid())?;
        let diff = Request::new("diff", &selection.path)?;
        let prefix = Request::new("prefix", "")?;
        let (code, dir, _) = self.execute(&prefix).await?;
        if code != 0
            || !selection
                .path
                .as_bytes()
                .starts_with(dir.strip_suffix(b"\n").ok_or_else(invalid)?)
        {
            return Ok(json!({"error":"changed"}));
        }
        let output = self.execute(&diff).await?;
        if output.0 != 0 {
            return Ok(diff.response(output));
        }
        if hex::encode(Sha256::digest(&output.1)) != selection.digest {
            return Ok(json!({"error":"changed"}));
        }
        let text = std::str::from_utf8(&output.1).map_err(|_| invalid())?;
        let patch = block_patch(text, selection.line).ok_or_else(invalid)?;
        let apply = Request::reverse(&patch);
        let result = self.execute(&apply).await?;
        if result.0 != 0 {
            return Ok(json!({"error":"changed"}));
        }
        Ok(apply.response(result))
    }
}

// A Git hunk may contain several edits separated by only one unchanged
// line. Turn the other edits into context from the current (+) side. The
// result can be applied in reverse without touching any neighbouring edit.
fn block_patch(diff: &str, selected: usize) -> Option<String> {
    let mut lines = diff.split_terminator('\n').enumerate();
    let (_, file) = lines.next()?;
    let (_, index) = lines.next()?;
    let (_, old) = lines.next()?;
    let (_, new) = lines.next()?;
    if !file.starts_with("diff --git ")
        || !index.starts_with("index ")
        || !(index.ends_with(" 100644") || index.ends_with(" 100755"))
        || !old.starts_with("--- ")
        || !new.starts_with("+++ ")
    {
        return None;
    }
    let mut header = None;
    let mut body = String::new();
    let (mut before, mut after) = (0usize, 0usize);
    let (mut editing, mut keep, mut found, mut chosen) = (false, false, false, false);
    for (i, line) in lines {
        if line.starts_with("@@ ") {
            if found {
                break;
            }
            header = Some(line);
            body.clear();
            before = 0;
            after = 0;
            editing = false;
            keep = false;
            continue;
        }
        let (sign, rest) = line.split_at_checked(1)?;
        match sign {
            " " => {
                editing = false;
                keep = true;
            }
            "+" | "-" => {
                if !editing {
                    editing = true;
                    chosen = i == selected;
                    found |= chosen;
                }
                if !chosen && sign == "-" {
                    keep = false;
                    continue;
                }
                keep = true;
            }
            "\\" if line == "\\ No newline at end of file" => {
                if keep {
                    body.push_str(line);
                    body.push('\n');
                }
                continue;
            }
            _ => return None,
        }
        let mark = if chosen && editing { sign } else { " " };
        if mark != "+" {
            before += 1;
        }
        if mark != "-" {
            after += 1;
        }
        body.push_str(mark);
        body.push_str(rest);
        body.push('\n');
    }
    if !found {
        return None;
    }
    let range = header?.split_whitespace().nth(2)?.strip_prefix('+')?;
    let start = range.split(',').next()?.parse::<usize>().ok()?;
    let old_start = if before == 0 { 0 } else { start.max(1) };
    Some(format!(
        "{file}\n{old}\n{new}\n@@ -{old_start},{before} +{start},{after} @@\n{body}"
    ))
}

const LIMIT: usize = 4 * 1024 * 1024;
type Output = (i32, Vec<u8>, Vec<u8>);
const ENV: &[(&str, &str)] = &[
    ("LC_ALL", "C"),
    ("GIT_TERMINAL_PROMPT", "0"),
    ("GCM_INTERACTIVE", "Never"),
    ("GIT_NO_LAZY_FETCH", "1"),
    ("GIT_PAGER", "cat"),
];

// Both transports accept the same closed set of operations. Never send a user
// supplied command line or put the commit message in the process arguments.
struct Request<'a> {
    action: &'a str,
    args: Vec<String>,
    input: &'a str,
}

impl<'a> Request<'a> {
    fn new(action: &'a str, value: &'a str) -> AppResult<Self> {
        let invalid = || AppError::invalid("git", "invalid Git operation or argument");
        if value.contains('\0') || value.len() > 8192 {
            return Err(invalid());
        }
        let mut args: Vec<String> = [
            "--no-pager",
            "-c",
            "color.ui=false",
            "-c",
            "core.quotePath=false",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect();
        let mut input = "";
        let path = || {
            if value.is_empty()
                || value.split('/').any(|p| matches!(p, "" | "." | ".."))
                || value.contains('\\')
            {
                return Err(invalid());
            }
            Ok(format!(":(top,literal){value}"))
        };
        let branch = || {
            if value.is_empty()
                || value.starts_with(['-', '/'])
                || value.contains("..")
                || value.contains("@{")
                || value
                    .chars()
                    .any(|c| c.is_control() || " ~^:?*[\\".contains(c))
            {
                return Err(invalid());
            }
            Ok(value.to_owned())
        };
        let mut add = |items: &[&str]| args.extend(items.iter().map(|s| (*s).to_owned()));
        match action {
            "prefix" => add(&["rev-parse", "--show-prefix"]),
            "status" => add(&[
                "--no-optional-locks",
                "status",
                "--porcelain=v1",
                "--branch",
                "-z",
                "--no-renames",
                "--untracked-files=all",
            ]),
            "history" => add(&[
                "log",
                "-100",
                "--no-show-signature",
                "--format=%H%x00%an%x00%as%x00%s%x00%d",
                "-z",
                "HEAD",
                "--",
            ]),
            "show" => {
                if !matches!(value.len(), 40 | 64) || !value.bytes().all(|b| b.is_ascii_hexdigit())
                {
                    return Err(invalid());
                }
                add(&[
                    "show",
                    "--no-ext-diff",
                    "--no-textconv",
                    "--no-show-signature",
                    "--format=fuller",
                    "--stat",
                    "-p",
                    value,
                    "--",
                ]);
            }
            "diff" | "cached" => {
                add(&[
                    "diff",
                    "--no-ext-diff",
                    "--no-textconv",
                    "--no-renames",
                    "--no-relative",
                    "--src-prefix=a/",
                    "--dst-prefix=b/",
                    "--unified=3",
                ]);
                if action == "cached" {
                    add(&["--cached"]);
                }
                add(&["--"]);
                args.push(path()?);
            }
            "stage" => {
                add(&["add", "--"]);
                args.push(path()?);
            }
            "unstage" => {
                add(&["reset", "--quiet", "--"]);
                args.push(path()?);
            }
            "commit" if !value.trim().is_empty() => {
                add(&["commit", "--file=-"]);
                input = value;
            }
            "create" => {
                add(&["switch", "-c"]);
                args.push(branch()?);
            }
            "switch" => {
                add(&["switch", "--no-guess", "--"]);
                args.push(branch()?);
            }
            "track" => {
                add(&["switch", "--track", "--"]);
                args.push(branch()?);
            }
            "fetch" => add(&["fetch", "--no-recurse-submodules"]),
            "pull" => add(&[
                "pull",
                "--ff-only",
                "--no-rebase",
                "--no-recurse-submodules",
            ]),
            "push" => add(&["-c", "push.default=simple", "push", "--porcelain"]),
            "publish" => add(&["push", "--porcelain", "--set-upstream", "origin", "HEAD"]),
            _ => return Err(invalid()),
        }
        Ok(Self {
            action,
            args,
            input,
        })
    }

    fn reverse(patch: &'a str) -> Self {
        let args = [
            "--no-pager",
            "apply",
            "--reverse",
            "--whitespace=nowarn",
            "-",
        ];
        Self {
            action: "apply",
            args: args.into_iter().map(str::to_owned).collect(),
            input: patch,
        }
    }

    fn timeout(&self) -> Duration {
        Duration::from_secs(
            if matches!(self.action, "fetch" | "pull" | "push" | "publish") {
                120
            } else {
                30
            },
        )
    }

    fn remote_command(&self, path: &str) -> String {
        let env = ENV
            .iter()
            .map(|(key, value)| format!("{key}={value}"))
            .collect::<Vec<_>>()
            .join(" ");
        let args = self
            .args
            .iter()
            .map(|arg| shell_quote(arg))
            .collect::<Vec<_>>()
            .join(" ");
        format!("cd {} || exit 1; {env} exec git {args}", shell_quote(path))
    }

    async fn local(&self, directory: &str) -> AppResult<Output> {
        let mut command = tokio::process::Command::new("git");
        command
            .args(&self.args)
            .current_dir(directory)
            .envs(ENV.iter().copied())
            .kill_on_drop(true)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        #[cfg(windows)]
        command.creation_flags(0x0800_0000);
        let mut child = match command.spawn() {
            Ok(child) => child,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((127, vec![], vec![])),
            Err(_) => return Err(AppError::Io("Could not start Git".into())),
        };
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| AppError::Io("Git stdin".into()))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| AppError::Io("Git stdout".into()))?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| AppError::Io("Git stderr".into()))?;
        async fn read(pipe: impl tokio::io::AsyncRead + Unpin) -> std::io::Result<Vec<u8>> {
            let mut data = Vec::new();
            pipe.take(LIMIT as u64 + 1).read_to_end(&mut data).await?;
            if data.len() > LIMIT {
                return Err(std::io::Error::other("Git result too large"));
            }
            Ok(data)
        }
        tokio::time::timeout(self.timeout(), async {
            stdin.write_all(self.input.as_bytes()).await?;
            drop(stdin);
            let (code, out, err) = tokio::try_join!(child.wait(), read(stdout), read(stderr))?;
            Ok::<_, std::io::Error>((code.code().unwrap_or(-1), out, err))
        })
        .await
        .map_err(|_| AppError::Cancelled)?
        .map_err(|e| AppError::Io(e.to_string()))
    }

    fn response(&self, (code, out, err): Output) -> serde_json::Value {
        use serde_json::json;
        // Never surface remote URLs, helper output or hook diagnostics to logs/UI.
        if code == 0 {
            if matches!(
                self.action,
                "prefix" | "status" | "history" | "show" | "diff" | "cached"
            ) {
                return match String::from_utf8(out) {
                    Ok(text) => json!({"text":text}),
                    Err(_) => json!({"error":"encoding"}),
                };
            }
            return json!({"text":""});
        }
        let e = String::from_utf8_lossy(&err).to_ascii_lowercase();
        let error = if code == 127 {
            "missing"
        } else if e.contains("not a git repository") {
            "noRepo"
        } else if e.contains("identity unknown") || e.contains("auto-detect email") {
            "identity"
        } else if e.contains("authentication")
            || e.contains("permission denied")
            || e.contains("could not read username")
        {
            "auth"
        } else if e.contains("upstream") || e.contains("no tracking information") {
            "upstream"
        } else if e.contains("fast-forward")
            || e.contains("rejected")
            || e.contains("failed to push")
        {
            "diverged"
        } else if e.contains("would be overwritten") || e.contains("unmerged") {
            "conflict"
        } else if e.contains("already exists") || e.contains("not a valid branch") {
            "branch"
        } else {
            "failed"
        };
        json!({"error":error})
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, path::Path, process::Command};

    fn git(dir: &Path, args: &[&str]) {
        let output = Command::new("git")
            .args(args)
            .current_dir(dir)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{:?}: {}",
            args,
            String::from_utf8_lossy(&output.stderr)
        );
    }
    async fn run(dir: &Path, action: &str, value: &str) -> String {
        let request = Request::new(action, value).unwrap();
        let output = request.local(dir.to_str().unwrap()).await.unwrap();
        assert_eq!(
            output.0,
            0,
            "{}: {}",
            action,
            String::from_utf8_lossy(&output.2)
        );
        request.response(output)["text"]
            .as_str()
            .unwrap()
            .to_owned()
    }
    fn pick(path: &str, diff: &str, first: &str) -> String {
        use sha2::{Digest, Sha256};
        let line = diff.lines().position(|s| s == first).unwrap();
        serde_json::json!({"path":path,"line":line,"digest":hex::encode(Sha256::digest(diff.as_bytes()))}).to_string()
    }

    #[tokio::test]
    async fn undo_worktree_block_keeps_index_neighbours_and_rejects_stale_diff() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        git(root, &["init", "-b", "main"]);
        git(root, &["config", "core.autocrlf", "false"]);
        let sub = root.join("data");
        fs::create_dir(&sub).unwrap();
        let path = "data/тест [1].txt";
        let file = root.join(path);
        let repo = Repository {
            path: sub.to_str().unwrap(),
            ssh: None,
        };
        fs::write(&file, "staged\nmiddle\nold").unwrap();
        git(root, &["add", "--", path]);
        let index = run(&sub, "cached", path).await;
        fs::write(&file, "one\ntwo\nmiddle\nnew").unwrap();
        let diff = run(&sub, "diff", path).await;
        assert_eq!(diff.matches("@@ -").count(), 1);
        let undo = pick(path, &diff, "-staged");
        fs::write(&file, "external\nmiddle\nnew").unwrap();
        assert_eq!(
            repo.run("discardBlock", &undo).await.unwrap()["error"],
            "changed"
        );
        assert_eq!(fs::read_to_string(&file).unwrap(), "external\nmiddle\nnew");
        fs::write(&file, "one\ntwo\nmiddle\nnew").unwrap();
        let result = repo.run("discardBlock", &undo).await.unwrap();
        assert_eq!(result["text"], "", "{result}");
        assert_eq!(fs::read_to_string(&file).unwrap(), "staged\nmiddle\nnew");
        let diff = run(&sub, "diff", path).await;
        let result = repo
            .run("discardBlock", &pick(path, &diff, "-old"))
            .await
            .unwrap();
        assert_eq!(result["text"], "", "{result}");
        assert_eq!(fs::read_to_string(&file).unwrap(), "staged\nmiddle\nold");
        assert_eq!(run(&sub, "cached", path).await, index);
        assert!(repo.run("unstageBlock", &undo).await.is_err());
        assert!(
            repo.run("discardBlock", &pick(path, &index, "+staged"))
                .await
                .unwrap()["error"]
                == "changed"
        );
    }

    #[tokio::test]
    async fn discard_insert_delete_empty_and_later_blocks() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        git(root, &["init", "-b", "main"]);
        git(root, &["config", "core.autocrlf", "false"]);
        let path = "test.txt";
        let file = root.join(path);
        let repo = Repository {
            path: root.to_str().unwrap(),
            ssh: None,
        };
        for (before, after, first, expected) in [
            ("a\nb\n", "a\nadded\nb\n", "+added", "a\nb\n"),
            ("a\nb\n", "a\n", "-b", "a\nb\n"),
            ("", "added\n", "+added", ""),
            ("removed\n", "", "-removed", "removed\n"),
            ("A\nB\nC\n", "X\nY\nB\nZ\n", "-C", "X\nY\nB\nC\n"),
            (
                "a\nb\nc\nd\ne\nf\ng\nh\ni\n",
                "x\ny\nb\nc\nd\ne\nf\ng\nh\nz\n",
                "-i",
                "x\ny\nb\nc\nd\ne\nf\ng\nh\ni\n",
            ),
            ("a\r\nb\r\n", "a\r\nchange\r\n", "-b", "a\r\nb\r\n"),
        ] {
            fs::write(&file, before).unwrap();
            git(root, &["add", path]);
            fs::write(&file, after).unwrap();
            let diff = run(root, "diff", path).await;
            let result = repo
                .run("discardBlock", &pick(path, &diff, first))
                .await
                .unwrap();
            assert_eq!(result["text"], "", "{diff:?}: {result}");
            assert_eq!(fs::read_to_string(&file).unwrap(), expected);
        }
    }

    #[test]
    fn only_supported_arguments() {
        for (action, value) in [
            ("other", ""),
            ("show", "HEAD"),
            ("switch", "-f"),
            ("create", "a..b"),
            ("stage", "../x"),
            ("unstage", "/root"),
            ("commit", " "),
        ] {
            assert!(Request::new(action, value).is_err());
        }
        let request = Request::new("commit", "private title").unwrap();
        assert!(!request.remote_command("/project").contains("private title"));
        assert_eq!(request.input, "private title");
    }

    #[test]
    fn ssh_command_preserves_paths_and_stdin_in_a_posix_shell() {
        let shell = if cfg!(windows) {
            let git_shell = "C:/Program Files/Git/bin/sh.exe";
            if !Path::new(git_shell).exists() {
                return; // Other Git distributions may not ship a POSIX shell here.
            }
            git_shell
        } else {
            "sh"
        };
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let dir = "project 'test'";
        git(root, &["init", "-b", "main", dir]);
        let repo = root.join(dir);
        git(&repo, &["config", "user.name", "Demo"]);
        git(&repo, &["config", "user.email", "dev@example.invalid"]);
        git(&repo, &["config", "commit.gpgsign", "false"]);
        let name = "тест 'a' [1].txt";
        fs::write(repo.join(name), "example\n").unwrap();
        let remote = |action: &str, value: &str| {
            use std::io::Write;
            let req = Request::new(action, value).unwrap();
            let mut child = Command::new(shell)
                .current_dir(root)
                .args(["-c", &req.remote_command(dir)])
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap();
            child
                .stdin
                .take()
                .unwrap()
                .write_all(req.input.as_bytes())
                .unwrap();
            let output = child.wait_with_output().unwrap();
            assert!(
                output.status.success(),
                "{action}: {}",
                String::from_utf8_lossy(&output.stderr)
            );
            String::from_utf8(output.stdout).unwrap()
        };
        assert!(remote("status", "").contains(name));
        remote("stage", name);
        assert!(remote("cached", name).contains("+example"));
        remote("commit", "first 'commit'\n\nDetails");
        let history = remote("history", "");
        assert_eq!(history.split_terminator('\0').count(), 5);
        assert!(history.contains("first 'commit'"));
        git(&repo, &["config", "core.autocrlf", "false"]);
        fs::write(repo.join(name), "changed\n").unwrap();
        let diff = remote("diff", name);
        let patch =
            block_patch(&diff, diff.lines().position(|s| s == "-example").unwrap()).unwrap();
        let apply = Request::reverse(&patch);
        assert!(!apply.remote_command(dir).contains("changed"));
        let mut child = Command::new(shell)
            .current_dir(root)
            .args(["-c", &apply.remote_command(dir)])
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        std::io::Write::write_all(&mut child.stdin.take().unwrap(), apply.input.as_bytes())
            .unwrap();
        assert!(child.wait().unwrap().success());
        assert_eq!(fs::read_to_string(repo.join(name)).unwrap(), "example\n");
    }

    #[tokio::test]
    async fn worktree_index_history_branches_and_local_remote() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let repo = root.join("working tree");
        let remote = root.join("origin.git");
        git(root, &["init", "--bare", "-b", "main", "origin.git"]);
        git(root, &["init", "-b", "main", "working tree"]);
        git(&repo, &["config", "user.name", "Editor Test"]);
        git(&repo, &["config", "user.email", "editor@example.invalid"]);
        git(&repo, &["config", "commit.gpgsign", "false"]);
        git(
            &repo,
            &["remote", "add", "origin", remote.to_str().unwrap()],
        );
        let name = "a 'file' [1].txt";
        fs::write(repo.join(name), "first\n").unwrap();
        fs::write(repo.join("a 'file' 1.txt"), "other\n").unwrap();
        assert!(
            run(&repo, "status", "")
                .await
                .contains(&format!("?? {name}\0"))
        );
        run(&repo, "stage", name).await;
        assert!(run(&repo, "cached", name).await.contains("+first"));
        run(&repo, "unstage", name).await;
        assert!(
            run(&repo, "status", "")
                .await
                .contains(&format!("?? {name}\0"))
        );
        run(&repo, "stage", name).await;
        run(&repo, "commit", "first commit").await;
        assert!(run(&repo, "status", "").await.contains("?? a 'file' 1.txt"));
        run(&repo, "publish", "").await;
        run(&repo, "create", "feature/demo").await;
        run(&repo, "switch", "main").await;
        fs::write(repo.join(name), "second\n").unwrap();
        assert!(run(&repo, "diff", name).await.contains("+second"));
        run(&repo, "stage", name).await;
        run(&repo, "commit", "second commit").await;
        let log = run(&repo, "history", "").await;
        let sha = log.split('\0').next().unwrap();
        assert!(run(&repo, "show", sha).await.contains("+second"));
        run(&repo, "push", "").await;
        git(root, &["clone", "origin.git", "peer"]);
        let peer = root.join("peer");
        fs::write(peer.join("received.txt"), "remote update").unwrap();
        git(&peer, &["add", "received.txt"]);
        git(
            &peer,
            &[
                "-c",
                "user.name=Peer",
                "-c",
                "user.email=peer@example.invalid",
                "-c",
                "commit.gpgsign=false",
                "commit",
                "-m",
                "peer update",
            ],
        );
        git(&peer, &["push", "origin", "main"]);
        run(&repo, "fetch", "").await;
        assert!(!repo.join("received.txt").exists());
        run(&repo, "pull", "").await;
        assert_eq!(
            fs::read_to_string(repo.join("received.txt")).unwrap(),
            "remote update"
        );
        git(&repo, &["push", "origin", "HEAD:refs/heads/other"]);
        run(&repo, "track", "origin/other").await;
        assert!(
            run(&repo, "status", "")
                .await
                .starts_with("## other...origin/other")
        );
    }
}
