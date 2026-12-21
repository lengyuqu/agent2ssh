//! CLI PATH install/remove for the desktop commands and the shared daemon.
//!
//! The desktop flow (kept unchanged in behavior) and the daemon route
//! (`GET/POST/DELETE /cli/path`, PA08) both live here so the PATH logic has a
//! single home. The daemon path adds what the contract asks of a shared route:
//! one deterministic shell config file, an explicit backup of the bytes before
//! the change, an atomic replacement so a failed write never leaves a half
//! profile, and `needs_restart` for the UI hint.

use serde::Serialize;
use std::path::{Path, PathBuf};

#[cfg(windows)]
use std::process::Command;

#[cfg(not(windows))]
use crate::shell_profile::{build_shell_profile_line, SHELL_PROFILE_SENTINEL};

/// Status returned by the desktop's CLI PATH commands.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CliPathStatus {
    pub cli_dir: String,
    pub cli_path: String,
    pub mcp_path: String,
    pub cli_exists: bool,
    pub mcp_exists: bool,
    pub in_process_path: bool,
    pub in_user_path: bool,
    pub installed: bool,
    pub message: String,
}

/// Status returned by the daemon's `GET/POST/DELETE /cli/path` (PA08).
///
/// `backup_path` is the one field beyond the four the contract lists; the
/// contract's own text requires the backup path to be handed back so the
/// caller can point at the file a rollback would restore.
#[derive(Debug, Clone, Serialize)]
pub struct CliPathRouteStatus {
    pub installed: bool,
    pub path_entry: String,
    pub shell_config_path: String,
    pub needs_restart: bool,
    pub backup_path: Option<String>,
}

pub fn bundled_cli_dir() -> Result<PathBuf, String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let dir = exe
        .parent()
        .ok_or_else(|| "failed to resolve current executable directory".to_string())?;
    let cli = dir.join(format!("agent2ssh{}", std::env::consts::EXE_SUFFIX));
    let mcp = dir.join(format!("agent2ssh-mcp{}", std::env::consts::EXE_SUFFIX));
    if cli.exists() || mcp.exists() {
        return Ok(dir.to_path_buf());
    }
    Err(format!(
        "agent2ssh CLI binaries not found near {}",
        exe.display()
    ))
}

fn normalize_path_segment(path: &Path) -> String {
    let path = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    path.to_string_lossy()
        .trim()
        .trim_end_matches(['\\', '/'])
        .to_ascii_lowercase()
}

/// PATH entry separator: `;` on Windows, `:` everywhere else.
const PATH_SEPARATOR: char = if cfg!(windows) { ';' } else { ':' };

fn path_contains_dir(raw_path: &str, dir: &Path) -> bool {
    let expected = normalize_path_segment(dir);
    raw_path
        .split(PATH_SEPARATOR)
        .map(str::trim)
        .filter(|segment| !segment.is_empty())
        .any(|segment| normalize_path_segment(Path::new(segment)) == expected)
}

fn current_process_path_contains(dir: &Path) -> bool {
    std::env::var("PATH")
        .map(|path| path_contains_dir(&path, dir))
        .unwrap_or(false)
}

#[cfg(windows)]
fn read_user_path_value() -> Result<String, String> {
    let output = crate::win_proc::no_window(Command::new("reg.exe"))
        .args(["query", "HKCU\\Environment", "/v", "Path"])
        .output()
        .map_err(|e| format!("failed to query user PATH: {e}"))?;
    if !output.status.success() {
        return Ok(String::new());
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    for line in stdout.lines() {
        let trimmed = line.trim_start();
        if !trimmed
            .get(..4)
            .map(|prefix| prefix.eq_ignore_ascii_case("Path"))
            .unwrap_or(false)
        {
            continue;
        }
        let mut parts = trimmed
            .splitn(3, char::is_whitespace)
            .filter(|part| !part.is_empty());
        let _name = parts.next();
        let value_type = parts.next();
        let value = parts.next();
        if matches!(value_type, Some("REG_SZ") | Some("REG_EXPAND_SZ")) {
            return Ok(value.unwrap_or_default().trim().to_string());
        }
    }
    Ok(String::new())
}

#[cfg(not(windows))]
fn read_user_path_value() -> Result<String, String> {
    Ok(std::env::var("PATH").unwrap_or_default())
}

#[cfg(windows)]
fn write_user_path_value(path_value: &str) -> Result<(), String> {
    let status = crate::win_proc::no_window(Command::new("reg.exe"))
        .args([
            "add",
            "HKCU\\Environment",
            "/v",
            "Path",
            "/t",
            "REG_EXPAND_SZ",
            "/d",
            path_value,
            "/f",
        ])
        .status()
        .map_err(|e| format!("failed to write user PATH: {e}"))?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("reg.exe failed to write user PATH: {status}"))
    }
}

#[cfg(windows)]
fn append_user_path_dir(path_value: &str, dir: &Path) -> String {
    let dir = dir.to_string_lossy();
    let trimmed = path_value.trim().trim_end_matches(';');
    if trimmed.is_empty() {
        dir.to_string()
    } else {
        format!("{trimmed};{dir}")
    }
}

#[cfg(windows)]
fn remove_user_path_dir(path_value: &str, dir: &Path) -> String {
    let expected = normalize_path_segment(dir);
    path_value
        .split(';')
        .map(str::trim)
        .filter(|segment| !segment.is_empty())
        .filter(|segment| normalize_path_segment(Path::new(segment)) != expected)
        .collect::<Vec<_>>()
        .join(";")
}

fn cli_path_status_with_message(message: String) -> Result<CliPathStatus, String> {
    let cli_dir = bundled_cli_dir()?;
    let cli_path = cli_dir.join(format!("agent2ssh{}", std::env::consts::EXE_SUFFIX));
    let mcp_path = cli_dir.join(format!("agent2ssh-mcp{}", std::env::consts::EXE_SUFFIX));
    let user_path = read_user_path_value()?;
    let in_user_path = path_contains_dir(&user_path, &cli_dir);
    let in_process_path = current_process_path_contains(&cli_dir);
    let cli_exists = cli_path.exists();
    let mcp_exists = mcp_path.exists();

    #[cfg(not(windows))]
    let installed =
        cli_exists && mcp_exists && (in_user_path || in_process_path || shell_profile_has_entry());
    #[cfg(windows)]
    let installed = cli_exists && mcp_exists && in_user_path;

    Ok(CliPathStatus {
        cli_dir: cli_dir.display().to_string(),
        cli_path: cli_path.display().to_string(),
        mcp_path: mcp_path.display().to_string(),
        cli_exists,
        mcp_exists,
        in_process_path,
        in_user_path,
        installed,
        message,
    })
}

// ── Desktop commands (behavior preserved from tauri_commands) ───────────────

pub fn get_cli_path_status() -> Result<CliPathStatus, String> {
    cli_path_status_with_message("CLI PATH status loaded.".to_string())
}

#[cfg(not(windows))]
fn detect_shell_profiles() -> Vec<PathBuf> {
    let home = std::env::var("HOME").unwrap_or_default();
    if home.is_empty() {
        return Vec::new();
    }
    let home = PathBuf::from(home);

    let mut profiles = Vec::new();
    profiles.push(home.join(".bashrc"));
    profiles.push(home.join(".bash_profile"));
    profiles.push(home.join(".zshrc"));
    let fish_config = home.join(".config").join("fish").join("config.fish");
    profiles.push(fish_config);

    profiles.into_iter().filter(|p| p.exists()).collect()
}

#[cfg(not(windows))]
fn append_shell_profile_entry(dir: &Path) -> Result<usize, String> {
    let profiles = detect_shell_profiles();
    if profiles.is_empty() {
        return Err(
            "No shell profile files found (~/.bashrc, ~/.zshrc, ~/.config/fish/config.fish). \
             Please add the CLI directory to your PATH manually."
                .to_string(),
        );
    }
    let mut modified = 0;
    for profile in &profiles {
        let content = std::fs::read_to_string(profile)
            .map_err(|e| format!("failed to read {}: {e}", profile.display()))?;

        if content.lines().any(|l| l.contains(SHELL_PROFILE_SENTINEL)) {
            continue;
        }

        let line = build_shell_profile_line(profile, dir);
        let new_content = if content.is_empty() || content.ends_with('\n') {
            format!("{content}{line}\n")
        } else {
            format!("{content}\n{line}\n")
        };

        std::fs::write(profile, new_content)
            .map_err(|e| format!("failed to write {}: {e}", profile.display()))?;
        modified += 1;
    }
    Ok(modified)
}

#[cfg(not(windows))]
fn remove_shell_profile_entry(_dir: &Path) -> Result<usize, String> {
    let profiles = detect_shell_profiles();
    if profiles.is_empty() {
        return Err("No shell profile files found.".to_string());
    }
    let mut modified = 0;
    for profile in &profiles {
        let content = std::fs::read_to_string(profile)
            .map_err(|e| format!("failed to read {}: {e}", profile.display()))?;

        let new_content: String = content
            .lines()
            .filter(|line| !line.contains(SHELL_PROFILE_SENTINEL))
            .collect::<Vec<_>>()
            .join("\n");

        let new_content = if new_content.is_empty() {
            new_content
        } else {
            format!("{new_content}\n")
        };

        if new_content != content {
            std::fs::write(profile, new_content)
                .map_err(|e| format!("failed to write {}: {e}", profile.display()))?;
            modified += 1;
        }
    }
    Ok(modified)
}

#[cfg(not(windows))]
fn shell_profile_has_entry() -> bool {
    let profiles = detect_shell_profiles();
    profiles.iter().any(|profile| {
        std::fs::read_to_string(profile)
            .map(|content| content.contains(SHELL_PROFILE_SENTINEL))
            .unwrap_or(false)
    })
}

pub fn install_cli_to_path() -> Result<CliPathStatus, String> {
    let cli_dir = bundled_cli_dir()?;

    #[cfg(windows)]
    {
        let user_path = read_user_path_value()?;
        if path_contains_dir(&user_path, &cli_dir) {
            return cli_path_status_with_message(
                "Agent2SSH CLI is already in user PATH.".to_string(),
            );
        }
        let next_path = append_user_path_dir(&user_path, &cli_dir);
        write_user_path_value(&next_path)?;
    }

    #[cfg(not(windows))]
    {
        if shell_profile_has_entry() {
            return cli_path_status_with_message(
                "Agent2SSH CLI is already in shell profile PATH.".to_string(),
            );
        }
        let modified = append_shell_profile_entry(&cli_dir)?;
        if modified == 0 {
            return Err("Failed to modify any shell profile files.".to_string());
        }
    }

    cli_path_status_with_message(
        "Agent2SSH CLI added to PATH. Restart terminals or Codex sessions to pick it up."
            .to_string(),
    )
}

pub fn remove_cli_from_path() -> Result<CliPathStatus, String> {
    let cli_dir = bundled_cli_dir()?;

    #[cfg(windows)]
    {
        let user_path = read_user_path_value()?;
        if !path_contains_dir(&user_path, &cli_dir) {
            return cli_path_status_with_message("Agent2SSH CLI is not in user PATH.".to_string());
        }
        let next_path = remove_user_path_dir(&user_path, &cli_dir);
        write_user_path_value(&next_path)?;
    }

    #[cfg(not(windows))]
    {
        if !shell_profile_has_entry() {
            return cli_path_status_with_message(
                "Agent2SSH CLI is not in shell profile PATH.".to_string(),
            );
        }
        let _ = remove_shell_profile_entry(&cli_dir)?;
    }

    cli_path_status_with_message(
        "Agent2SSH CLI removed from PATH. Restart terminals or Codex sessions to pick it up."
            .to_string(),
    )
}

// ── Daemon route (PA08) ─────────────────────────────────────────────────────

fn home_dir() -> Result<PathBuf, String> {
    dirs::home_dir().ok_or_else(|| "unable to locate home directory".to_string())
}

/// Write bytes by atomic replacement, keeping an existing file's permissions.
/// On failure the previous file is untouched and the temporary is removed.
fn write_bytes_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create {}: {e}", parent.display()))?;
    }
    let file_name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "profile".to_string());
    let tmp = path.with_file_name(format!(
        ".{file_name}.tmp-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    let outcome = (|| -> Result<(), String> {
        std::fs::write(&tmp, bytes)
            .map_err(|e| format!("failed to write {}: {e}", tmp.display()))?;
        if let Ok(metadata) = std::fs::metadata(path) {
            let _ = std::fs::set_permissions(&tmp, metadata.permissions());
        }
        std::fs::rename(&tmp, path)
            .map_err(|e| format!("failed to replace {}: {e}", path.display()))
    })();
    if outcome.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    outcome
}

#[cfg(not(windows))]
fn backup_path_for(profile: &Path) -> PathBuf {
    let name = profile
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "profile".to_string());
    profile.with_file_name(format!("{name}.agent2ssh.bak"))
}

#[cfg(not(windows))]
fn shell_from_env() -> String {
    std::env::var("SHELL").unwrap_or_default()
}

/// The one shell profile the daemon manages. Picking one deterministic rc
/// file (from `$SHELL`) is what lets the status name a single
/// `shell_config_path` and a single backup.
#[cfg(not(windows))]
fn target_shell_profile(home: &Path, shell: &str) -> PathBuf {
    let name = Path::new(shell)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let default_shell = if cfg!(target_os = "macos") {
        "zsh"
    } else {
        "bash"
    };
    let shell_name = if name.is_empty() {
        default_shell
    } else {
        name.as_str()
    };
    match shell_name {
        "fish" => home.join(".config").join("fish").join("config.fish"),
        "bash" => {
            if cfg!(target_os = "macos") {
                home.join(".bash_profile")
            } else {
                home.join(".bashrc")
            }
        }
        "sh" | "dash" | "ksh" | "ash" | "mksh" => home.join(".profile"),
        _ => home.join(".zshrc"),
    }
}

#[cfg(not(windows))]
fn profile_has_sentinel(content: &str) -> bool {
    content
        .lines()
        .any(|line| line.contains(SHELL_PROFILE_SENTINEL))
}

#[cfg(not(windows))]
fn append_profile_sentinel(content: &str, line: &str) -> String {
    if content.is_empty() {
        format!("{line}\n")
    } else if content.ends_with('\n') {
        format!("{content}{line}\n")
    } else {
        format!("{content}\n{line}\n")
    }
}

/// Remove only the agent2ssh lines, byte-preserving every other line.
#[cfg(not(windows))]
fn strip_profile_sentinel(content: &str) -> String {
    let mut out = String::with_capacity(content.len());
    for segment in content.split_inclusive('\n') {
        let body = segment.strip_suffix('\n').unwrap_or(segment);
        let body = body.strip_suffix('\r').unwrap_or(body);
        if body.contains(SHELL_PROFILE_SENTINEL) {
            continue;
        }
        out.push_str(segment);
    }
    out
}

#[cfg(not(windows))]
fn posix_status(cli_dir: &Path, profile: &Path) -> CliPathRouteStatus {
    let installed = std::fs::read_to_string(profile)
        .map(|content| profile_has_sentinel(&content))
        .unwrap_or(false);
    let backup = backup_path_for(profile);
    CliPathRouteStatus {
        installed,
        path_entry: cli_dir.display().to_string(),
        shell_config_path: profile.display().to_string(),
        needs_restart: installed && !current_process_path_contains(cli_dir),
        backup_path: backup.is_file().then(|| backup.display().to_string()),
    }
}

#[cfg(not(windows))]
fn posix_install(cli_dir: &Path, profile: &Path) -> Result<CliPathRouteStatus, String> {
    let existing = if profile.exists() {
        Some(
            std::fs::read_to_string(profile)
                .map_err(|e| format!("failed to read {}: {e}", profile.display()))?,
        )
    } else {
        None
    };
    if let Some(content) = &existing {
        if profile_has_sentinel(content) {
            return Ok(posix_status(cli_dir, profile));
        }
        if std::fs::metadata(profile)
            .map(|metadata| metadata.permissions().readonly())
            .unwrap_or(false)
        {
            return Err(format!(
                "failed to update {}: file is read-only",
                profile.display()
            ));
        }
    }
    let backup = if let Some(content) = &existing {
        let backup = backup_path_for(profile);
        write_bytes_atomic(&backup, content.as_bytes())
            .map_err(|e| format!("failed to back up {}: {e}", profile.display()))?;
        Some(backup)
    } else {
        None
    };
    let line = build_shell_profile_line(profile, cli_dir);
    let next = append_profile_sentinel(existing.as_deref().unwrap_or(""), &line);
    if let Err(error) = write_bytes_atomic(profile, next.as_bytes()) {
        if let Some(backup) = &backup {
            let _ = std::fs::remove_file(backup);
        }
        return Err(error);
    }
    Ok(posix_status(cli_dir, profile))
}

#[cfg(not(windows))]
fn posix_remove(cli_dir: &Path, profile: &Path) -> Result<CliPathRouteStatus, String> {
    let content = match std::fs::read_to_string(profile) {
        Ok(content) => content,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(posix_status(cli_dir, profile));
        }
        Err(error) => return Err(format!("failed to read {}: {error}", profile.display())),
    };
    if !profile_has_sentinel(&content) {
        return Ok(posix_status(cli_dir, profile));
    }
    let backup = backup_path_for(profile);
    let original = std::fs::read_to_string(&backup).ok();
    let mut next = strip_profile_sentinel(&content);
    if let Some(original) = &original {
        // Restoring through an appended line can leave the newline that
        // separated it from an original without a trailing newline; collapse
        // that back to the exact original bytes.
        if next == *original || next == format!("{original}\n") || next == format!("{original}\r\n")
        {
            next = original.clone();
        }
    }
    if original.is_none() && next.trim().is_empty() {
        match std::fs::remove_file(profile) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(format!("failed to remove {}: {error}", profile.display())),
        }
    } else {
        write_bytes_atomic(profile, next.as_bytes())?;
    }
    let _ = std::fs::remove_file(&backup);
    Ok(posix_status(cli_dir, profile))
}

pub fn cli_path_status_route() -> Result<CliPathRouteStatus, String> {
    let cli_dir = bundled_cli_dir()?;
    #[cfg(not(windows))]
    {
        let home = home_dir()?;
        let profile = target_shell_profile(&home, &shell_from_env());
        Ok(posix_status(&cli_dir, &profile))
    }
    #[cfg(windows)]
    {
        windows_status(&cli_dir)
    }
}

pub fn install_cli_path_route() -> Result<CliPathRouteStatus, String> {
    let cli_dir = bundled_cli_dir()?;
    #[cfg(not(windows))]
    {
        let home = home_dir()?;
        let profile = target_shell_profile(&home, &shell_from_env());
        posix_install(&cli_dir, &profile)
    }
    #[cfg(windows)]
    {
        windows_install(&cli_dir)
    }
}

pub fn remove_cli_path_route() -> Result<CliPathRouteStatus, String> {
    let cli_dir = bundled_cli_dir()?;
    #[cfg(not(windows))]
    {
        let home = home_dir()?;
        let profile = target_shell_profile(&home, &shell_from_env());
        posix_remove(&cli_dir, &profile)
    }
    #[cfg(windows)]
    {
        windows_remove(&cli_dir)
    }
}

#[cfg(windows)]
fn windows_backup_path() -> Option<PathBuf> {
    crate::store::config_dir()
        .ok()
        .map(|dir| dir.join("cli_path_backup.txt"))
}

#[cfg(windows)]
fn windows_status(cli_dir: &Path) -> Result<CliPathRouteStatus, String> {
    let user_path = read_user_path_value()?;
    let installed = path_contains_dir(&user_path, cli_dir);
    Ok(CliPathRouteStatus {
        installed,
        path_entry: cli_dir.display().to_string(),
        shell_config_path: "HKCU\\Environment\\Path".to_string(),
        needs_restart: installed && !current_process_path_contains(cli_dir),
        backup_path: windows_backup_path()
            .filter(|path| path.is_file())
            .map(|path| path.display().to_string()),
    })
}

#[cfg(windows)]
fn windows_install(cli_dir: &Path) -> Result<CliPathRouteStatus, String> {
    let user_path = read_user_path_value()?;
    if path_contains_dir(&user_path, cli_dir) {
        return windows_status(cli_dir);
    }
    let backup = windows_backup_path();
    if let Some(backup) = &backup {
        write_bytes_atomic(backup, user_path.as_bytes())?;
    }
    let next = append_user_path_dir(&user_path, cli_dir);
    if let Err(error) = write_user_path_value(&next) {
        if let Some(backup) = &backup {
            let _ = std::fs::remove_file(backup);
        }
        return Err(error);
    }
    windows_status(cli_dir)
}

#[cfg(windows)]
fn windows_remove(cli_dir: &Path) -> Result<CliPathRouteStatus, String> {
    let user_path = read_user_path_value()?;
    if !path_contains_dir(&user_path, cli_dir) {
        return windows_status(cli_dir);
    }
    let next = remove_user_path_dir(&user_path, cli_dir);
    write_user_path_value(&next)?;
    if let Some(backup) = windows_backup_path() {
        let _ = std::fs::remove_file(backup);
    }
    windows_status(cli_dir)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(not(windows))]
    #[test]
    fn profile_line_round_trips_to_the_original_bytes() {
        let dir = tempfile::tempdir().unwrap();
        let profile = dir.path().join(".zshrc");
        let cli_dir = dir.path().join("bin");
        for original in ["", "export EDITOR=vim\n", "alias ll='ls -la'"] {
            std::fs::write(&profile, original).unwrap();
            let line = build_shell_profile_line(&profile, &cli_dir);
            let installed = append_profile_sentinel(original, &line);
            assert!(profile_has_sentinel(&installed));
            let mut removed = strip_profile_sentinel(&installed);
            if removed == format!("{original}\n") {
                removed = original.to_string();
            }
            assert_eq!(removed, original, "round trip for {original:?}");
        }
    }

    #[cfg(not(windows))]
    #[test]
    fn target_profile_follows_the_login_shell() {
        let home = Path::new("/home/example");
        assert_eq!(target_shell_profile(home, "/bin/zsh"), home.join(".zshrc"));
        assert_eq!(
            target_shell_profile(home, "/usr/bin/fish"),
            home.join(".config/fish/config.fish")
        );
        assert_eq!(target_shell_profile(home, "/bin/sh"), home.join(".profile"));
    }

    #[test]
    fn path_contains_dir_uses_the_platform_separator() {
        // `join_paths` emits the platform separator (`:` on Unix, `;` on
        // Windows), so this fails on Unix if the split character is wrong.
        // The helper is private to this module, so the test lives here rather
        // than in the Tauri command tests that cannot name it.
        let dir = std::env::temp_dir();
        let raw = std::env::join_paths([dir.as_path(), Path::new("/no-such-agent2ssh-dir")])
            .unwrap()
            .to_string_lossy()
            .into_owned();
        assert!(
            path_contains_dir(&raw, &dir),
            "expected {raw} to contain the temp dir"
        );
        assert!(!path_contains_dir("/no-such-a:/no-such-b", &dir));
    }
}
