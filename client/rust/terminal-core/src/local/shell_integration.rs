use super::LocalShellKind;
use portable_pty::CommandBuilder;
use std::env;
#[cfg(unix)]
use std::path::Path;

#[cfg(windows)]
pub(super) fn configure(command: &mut CommandBuilder, shell: &LocalShellKind) {
    if !matches!(shell, LocalShellKind::Powershell | LocalShellKind::Cmd) {
        return;
    }
    let Ok(exe) = env::current_exe() else { return };
    let Some(bin) = exe.parent() else { return };
    let tools = bin.join("data/terminal-tools");
    if tools.join("imgcat.exe").is_file() {
        let current = command.get_env("PATH").unwrap_or_default();
        if let Ok(path) = env::join_paths(env::split_paths(current).chain([tools])) {
            command.env("PATH", path);
        }
    }
}

/// Enable fast iTerm2 transfers in interactive local shells. No dotfiles are
/// written and the explicitly isolated environments for CLI tasks bypass this.
#[cfg(unix)]
pub(super) fn configure(command: &mut CommandBuilder, shell: &LocalShellKind) {
    let Ok(exe) = env::current_exe() else { return };
    let Some(bin) = exe.parent() else { return };
    #[cfg(target_os = "macos")]
    let assets =
        bin.join("../Frameworks/App.framework/Resources/flutter_assets/assets/terminal-shell");
    #[cfg(target_os = "linux")]
    let assets = bin.join("data/flutter_assets/assets/terminal-shell");
    if !assets.join("imgcat.sh").is_file() {
        return;
    }
    match shell {
        LocalShellKind::Zsh => {
            if let Some(previous) = env::var_os("ZDOTDIR") {
                if Path::new(&previous) == assets {
                    return;
                }
                command.env("CONSOLECRYPT_USER_ZDOTDIR", previous);
            } else {
                command.env_remove("CONSOLECRYPT_USER_ZDOTDIR");
            }
            command.env("ZDOTDIR", assets);
        }
        LocalShellKind::Bash => {
            // Bash imports functions before reading the normal login files.
            const FUNCTION: &str =
                include_str!("../../../../flutter/assets/terminal-shell/imgcat.sh");
            if env::var_os("BASH_FUNC_imgcat%%").is_none() {
                command.env(
                    "BASH_FUNC_imgcat%%",
                    FUNCTION.trim_start_matches("imgcat").trim_end(),
                );
            }
        }
        LocalShellKind::Posix => {
            let init = assets.join("sh-env.sh");
            if let Some(previous) = env::var_os("ENV") {
                // Let sh expand custom expressions (e.g. '$HOME/.shrc') itself.
                if !Path::new(&previous).is_absolute() || Path::new(&previous) == init {
                    return;
                }
                command.env("CONSOLECRYPT_USER_ENV", previous);
            } else {
                command.env_remove("CONSOLECRYPT_USER_ENV");
            }
            command.env("ENV", init);
        }
        _ => {}
    }
}
