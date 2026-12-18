use crate::keys::{
    delete_key_core, generate_key_core_with, import_key_core, list_keys_core, KeyAlgorithm,
    SshKeyInfo,
};
use crate::netcatty_import::{import_netcatty_core, ImportOptions, ImportReport};
use crate::notify::{load_webhook_config, save_webhook_config, WebhookConfig};
use crate::{
    connection::{connect_host, disconnect_host, list_active_connections},
    core::{
        add_host_core, apply_risk_override, delete_host_group_core, delete_proxy_core,
        exec_local_core, exec_multi_core, exec_ssh_core, export_team_config,
        import_ssh_config_core, import_team_config, list_audit_core, list_host_groups_core,
        list_hosts_core, list_proxies_core, ping_hosts_core, remove_host_core,
        save_host_group_core, save_proxy_core, sftp_download_core_with_source,
        sftp_ls_core_with_source, sftp_mkdir_core_with_source, sftp_read_dir_core_with_source,
        sftp_read_text_core_with_source, sftp_remove_dir_all_core_with_source,
        sftp_remove_dir_core_with_source, sftp_remove_file_core_with_source,
        sftp_rename_core_with_source, sftp_stat_core_with_source, sftp_upload_core_with_source,
        sftp_walk_core_with_source, update_host_core, validate_command_length, ExecMultiRequest,
        ImportResult, TeamConfigExport, MAX_COMMAND_BYTES,
    },
    diagnostics::{
        append_diagnostic_log, clear_diagnostic_logs as clear_diagnostic_logs_core,
        export_diagnostic_bundle as export_diagnostic_bundle_core,
        generate_system_report as generate_system_report_core,
        list_diagnostic_logs as list_diagnostic_logs_core, DiagnosticLogEntry,
    },
    embedded_ssh::{
        get_host_fingerprint_status_core, import_known_hosts_from_ssh, remove_system_known_host,
        trust_host_fingerprint_core, HostFingerprintStatus, KnownHostImportSummary,
    },
    execution_control::{
        authorize_command_without_approval_handler, authorize_targets_without_approval_handler,
        command_authorization_target, effective_command_risk, CommandAuthorizationError,
    },
    forward::{
        forward_add_core_via, forward_list_core, forward_remove_core, forward_start_core,
        forward_stats_core, forward_stop_core, RuleStats,
    },
    playbook::{
        delete_playbook_core, dry_run_playbook, list_playbooks_core,
        run_playbook_core_with_source_and_approved_steps, save_playbook_core, Playbook,
        PlaybookRunResult,
    },
    recording::{
        delete_recording as delete_recording_core, list_recordings as list_recordings_core,
        load_recording_config, read_recording as read_recording_core, save_recording_config,
        RecordingConfig, RecordingContent, RecordingInfo,
    },
    remote::{list_daemons_core, DaemonInfo},
    session::{
        session_close_core, session_list_core, session_open_core, session_read_core,
        session_write_core, split_completed_session_commands,
    },
    snippets::{add_snippet, load_snippets, remove_snippet, Snippet},
    ssh_algo::{reset_algo_prefs, save_algo_prefs, AlgoPrefsState, SshAlgoPrefs},
    store::{append_operation_audit, config_dir, lock_config_file, restrict_file_to_owner},
    types::{
        is_local_host, source_from_transport, AuditEntry, AuditFilter, ConnectionStatus,
        ExecMultiResult, ExecRequest, ExecResult, ForwardDirection, ForwardRule, HostGroup,
        HostProfile, PingResult, ProxyProfile, RiskLevel, SftpDownloadRequest, SftpExchangeRequest,
        SftpExchangeResult, SftpResult, SftpUploadRequest, WalkEntry, LOCAL_ENV_PREFIX,
        LOCAL_TARGET_ID,
    },
    webdav_sync::{
        apply_config_template, create_named_snapshot, delete_config_snapshot,
        list_config_snapshots, restore_config_snapshot, ConfigSnapshotInfo, SYNCABLE_FILES,
    },
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
#[cfg(windows)]
use std::process::Command;
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    time::Instant,
};
use tauri::{AppHandle, Manager, RunEvent, WindowEvent};
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons};
use tokio::sync::Mutex;
use uuid::Uuid;

use crate::app_state::app_state;
#[cfg(not(windows))]
use crate::shell_profile::{build_shell_profile_line, SHELL_PROFILE_SENTINEL};

mod mcp_agent_config;
pub use mcp_agent_config::{
    agent_skill_status, configure_mcp_agent, install_agent_skill, install_skill_harness,
    list_mcp_agent_configs, list_skill_harnesses, uninstall_agent_skill, uninstall_mcp_agent,
    uninstall_skill_harness, AgentSkillStatus, McpAgentConfigStatus, McpAgentConfigureResult,
    McpAgentUninstallResult, SkillHarnessStatus,
};

fn desktop_session_input_buffers() -> &'static Mutex<HashMap<Uuid, String>> {
    &app_state().desktop_session_buffers
}

fn ensure_command_length(command: &str) -> Result<(), String> {
    validate_command_length(command)
        .map_err(|_| format!("command length exceeds maximum of {MAX_COMMAND_BYTES} bytes"))?;
    Ok(())
}

#[derive(Debug, Clone, Serialize)]
pub struct DaemonControlResult {
    pub running: bool,
    pub pid: Option<u32>,
    pub message: String,
    /// Full read-only diagnosis (#21). Omitted by commands that are not a
    /// diagnosis, so their payloads do not change.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnosis: Option<crate::daemon_control::DaemonStatusReport>,
}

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

fn bundled_daemon_binary_path() -> Result<PathBuf, String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let dir = exe
        .parent()
        .ok_or_else(|| "failed to resolve current executable directory".to_string())?;
    let candidate = dir.join(format!("agent2ssh-daemon{}", std::env::consts::EXE_SUFFIX));
    if candidate.exists() {
        return Ok(candidate);
    }
    Err(format!(
        "daemon sidecar not found at {}",
        candidate.display()
    ))
}

fn bundled_cli_dir() -> Result<PathBuf, String> {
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
///
/// `shell_profile.rs` writes POSIX profiles with `:`, so splitting on `;` made
/// `path_contains_dir` treat the whole Unix PATH as a single segment and always
/// report `false`.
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
    // B51: On Linux/macOS, the "user PATH" is assembled from shell profile files.
    // We read the current process PATH as a baseline, which reflects the
    // effective PATH after all profile scripts have run.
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

/// Windows-only: the user PATH is a single registry string, so it is rewritten
/// wholesale. Non-Windows goes through the shell-profile helpers instead.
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

/// Windows-only counterpart of [`append_user_path_dir`].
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

    // B51: On non-Windows, also check if the shell profile has the entry,
    // since the process PATH may not reflect newly added profile lines.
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

// ── Host management ──────────────────────────────────────────────────────────

#[tauri::command]
pub fn list_hosts() -> Result<Vec<HostProfile>, String> {
    list_hosts_core()
        .map(|hosts| {
            hosts
                .into_iter()
                .map(HostProfile::redacted_for_transport)
                .collect()
        })
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub fn add_host(host: HostProfile) -> Result<HostProfile, String> {
    add_host_core(host)
        .map(HostProfile::redacted_for_transport)
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub fn update_host(original_name: String, host: HostProfile) -> Result<HostProfile, String> {
    update_host_core(&original_name, host)
        .map(HostProfile::redacted_for_transport)
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub fn remove_host(name: String) -> Result<(), String> {
    remove_host_core(&name).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn list_host_groups() -> Result<Vec<HostGroup>, String> {
    list_host_groups_core().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn save_host_group(group: HostGroup) -> Result<HostGroup, String> {
    save_host_group_core(group).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn delete_host_group(id: String) -> Result<bool, String> {
    delete_host_group_core(&id).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn list_proxies() -> Result<Vec<ProxyProfile>, String> {
    list_proxies_core().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn save_proxy(proxy: ProxyProfile) -> Result<ProxyProfile, String> {
    save_proxy_core(proxy).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn delete_proxy(id: String) -> Result<bool, String> {
    delete_proxy_core(&id).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn import_ssh_config(path: Option<String>) -> Result<Vec<HostProfile>, String> {
    import_ssh_config_core(path.as_deref()).map_err(|e| e.to_string())
}

/// Import hosts, private keys and snippets from a Netcatty vault backup.
///
/// `dry_run` maps and counts without writing, which is what the UI shows before
/// the user confirms. The report is returned either way so the caller can render
/// warnings (dropped fields, unsupported port forwards) rather than a bare count.
#[tauri::command]
pub fn netcatty_import(
    path: String,
    dry_run: Option<bool>,
    service: Option<String>,
    skip_credentials: Option<bool>,
) -> Result<ImportReport, String> {
    let options = ImportOptions {
        service,
        local_state: None,
        dry_run: dry_run.unwrap_or(false),
        skip_credentials: skip_credentials.unwrap_or(false),
    };
    import_netcatty_core(std::path::Path::new(&path), &options).map_err(|e| e.to_string())
}

// ── Command execution ────────────────────────────────────────────────────────

#[tauri::command]
pub async fn classify_command_risk(command: String) -> Result<RiskLevel, String> {
    ensure_command_length(&command)?;
    Ok(effective_command_risk(&command).await)
}

#[tauri::command]
pub async fn classify_command_risk_for_host(
    command: String,
    host: Option<String>,
) -> Result<RiskLevel, String> {
    ensure_command_length(&command)?;
    let host_override = host
        .as_deref()
        .and_then(|host| command_authorization_target(host).risk_override);
    Ok(apply_risk_override(
        effective_command_risk(&command).await,
        host_override,
    ))
}

#[tauri::command]
pub async fn exec_ssh(mut request: ExecRequest) -> Result<ExecResult, String> {
    if request.source.is_none() {
        request.source = Some(source_from_transport());
    }
    ensure_command_length(&request.command)?;
    authorize_desktop_exec_request(&mut request).await?;
    exec_ssh_core(request).await.map_err(|e| e.to_string())
}

/// Run a command on this machine (`local` or `local:<id>`).
///
/// The host check is first, before source, length, and
/// [`authorize_desktop_exec_request`]. `exec_local_core` repeats the check so a
/// caller that skipped this command still cannot apply an SSH profile's
/// `risk_override` to a local process; this one exists so a non-local host
/// never enters the authorization chain at all.
#[tauri::command]
pub async fn exec_local(mut request: ExecRequest) -> Result<ExecResult, String> {
    if !is_local_host(&request.host) {
        return Err(format!(
            "local exec requires host = '{LOCAL_TARGET_ID}' or \
             '{LOCAL_ENV_PREFIX}<environment>', got '{}'",
            request.host
        ));
    }
    if request.source.is_none() {
        request.source = Some(source_from_transport());
    }
    ensure_command_length(&request.command)?;
    authorize_desktop_exec_request(&mut request).await?;
    exec_local_core(request).await.map_err(|e| e.to_string())
}

async fn authorize_desktop_exec_request(request: &mut ExecRequest) -> Result<RiskLevel, String> {
    let target = command_authorization_target(&request.host);
    let source = request.source.as_deref().unwrap_or("desktop").to_string();
    let result = authorize_command_without_approval_handler(
        &source,
        &request.host,
        &target.tags,
        target.risk_override,
        &request.command,
        request.force,
        request.reason.clone(),
        request.change_id.clone(),
        request.side_effect.clone(),
        true,
        "approval required but no desktop approval handler is available",
        "; run through the daemon approval flow",
    )
    .await
    .map_err(command_authorization_error)?;
    if result.approved && result.risk == RiskLevel::High {
        request.force = true;
    }
    Ok(result.risk)
}

fn command_authorization_error(error: CommandAuthorizationError) -> String {
    match error {
        CommandAuthorizationError::ScopeDenied(message) => message,
        CommandAuthorizationError::Blocked { message, .. } => message,
        CommandAuthorizationError::ApprovalRejected => "command rejected by approver".to_string(),
        CommandAuthorizationError::ApprovalTimedOut => "approval request timed out".to_string(),
        CommandAuthorizationError::Internal(message) => message,
    }
}

async fn authorize_desktop_exec_targets(
    hosts: &[String],
    tags: &Option<Vec<String>>,
    command: &str,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
    source: &str,
) -> Result<Vec<String>, String> {
    authorize_targets_without_approval_handler(
        source,
        hosts,
        tags,
        command,
        force,
        reason,
        change_id,
        true,
        "approval required but no desktop approval handler is available",
        "; run through the daemon approval flow",
    )
    .await
    .map_err(command_authorization_error)
}

async fn authorize_desktop_playbook_run(
    playbook: &str,
    host: &str,
    force: bool,
    params: &HashMap<String, String>,
    source: &str,
) -> Result<Vec<usize>, String> {
    let dry_run = dry_run_playbook(playbook, params).map_err(|e| e.to_string())?;
    let target = command_authorization_target(host);
    let playbook_risk_override = list_playbooks_core()
        .map_err(|e| e.to_string())?
        .into_iter()
        .find(|item| item.name == playbook)
        .and_then(|item| item.risk_override);
    let risk_override = playbook_risk_override.or(target.risk_override);
    let mut approved_steps = Vec::new();

    for step in dry_run.steps {
        let result = authorize_command_without_approval_handler(
            source,
            host,
            &target.tags,
            risk_override,
            &step.command_resolved,
            force,
            None,
            None,
            None,
            true,
            "approval required but no desktop approval handler is available",
            "; run through the daemon approval flow",
        )
        .await
        .map_err(command_authorization_error)?;
        if result.approved && result.risk == RiskLevel::High {
            approved_steps.push(step.step);
        }
    }

    Ok(approved_steps)
}

async fn authorize_desktop_operation(
    host: &str,
    command: &str,
    force: bool,
    source: &str,
) -> Result<RiskLevel, String> {
    let target = command_authorization_target(host);
    let result = authorize_command_without_approval_handler(
        source,
        host,
        &target.tags,
        target.risk_override,
        command,
        force,
        None,
        None,
        None,
        true,
        "approval required but no desktop approval handler is available",
        "; run through the daemon approval flow",
    )
    .await
    .map_err(command_authorization_error)?;
    Ok(result.risk)
}

#[tauri::command]
pub async fn exec_multi(
    hosts: Vec<String>,
    command: String,
    force: bool,
    timeout_secs: Option<u64>,
    tags: Option<Vec<String>>,
) -> Result<Vec<ExecMultiResult>, String> {
    ensure_command_length(&command)?;
    let source = source_from_transport();
    let approved_hosts =
        authorize_desktop_exec_targets(&hosts, &tags, &command, force, None, None, &source).await?;
    let results = exec_multi_core(ExecMultiRequest {
        hosts,
        command,
        force,
        approved_hosts,
        timeout_secs,
        tags,
        reason: None,
        change_id: None,
        source: Some(source),
    })
    .await
    .map_err(|e| e.to_string())?;
    Ok(results)
}

#[tauri::command]
pub async fn ping_hosts(
    hosts: Vec<String>,
    timeout_secs: Option<u64>,
) -> Result<Vec<PingResult>, String> {
    Ok(ping_hosts_core(hosts, timeout_secs).await)
}

fn build_sftp_exchange_temp_path(source_path: &str) -> String {
    let source_file_name = Path::new(source_path)
        .file_name()
        .and_then(|name| name.to_str())
        .filter(|name| !name.trim().is_empty())
        .unwrap_or("agent2ssh-transfer.bin");
    let safe_file_name: String = source_file_name
        .chars()
        .map(|character| {
            if matches!(
                character,
                '/' | '\\' | '\0' | ':' | '*' | '?' | '"' | '<' | '>' | '|'
            ) {
                '_'
            } else {
                character
            }
        })
        .collect();
    let file_name = if safe_file_name.trim().is_empty() {
        "agent2ssh-transfer.bin".to_string()
    } else {
        safe_file_name
    };
    std::env::temp_dir()
        .join(format!("agent2ssh-sftp-{}-{}", Uuid::new_v4(), file_name))
        .display()
        .to_string()
}

// ── SFTP ─────────────────────────────────────────────────────────────────────

#[tauri::command]
pub async fn sftp_upload(request: SftpUploadRequest) -> Result<SftpResult, String> {
    let source = source_from_transport();
    let command = format!(
        "sftp upload {} -> {}",
        request.local_path, request.remote_path
    );
    authorize_desktop_operation(&request.host, &command, false, &source).await?;
    sftp_upload_core_with_source(request, Some(source))
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn sftp_download(request: SftpDownloadRequest) -> Result<SftpResult, String> {
    let source = source_from_transport();
    let command = format!(
        "sftp download {} -> {}",
        request.remote_path, request.local_path
    );
    authorize_desktop_operation(&request.host, &command, false, &source).await?;
    sftp_download_core_with_source(request, Some(source))
        .await
        .map_err(|e| e.to_string())
}

/// K6: request cancellation of an in-flight SFTP transfer by its id. Returns
/// true if a matching transfer was registered (false if it already finished or
/// the id is unknown).
#[tauri::command]
pub async fn sftp_cancel(transfer_id: String) -> Result<bool, String> {
    Ok(crate::sftp_transfer::cancel_transfer(&transfer_id))
}

#[tauri::command]
pub async fn sftp_exchange(request: SftpExchangeRequest) -> Result<SftpExchangeResult, String> {
    let source = source_from_transport();
    let local_temp = build_sftp_exchange_temp_path(&request.source_path);
    let download_command = format!("sftp download {} -> {}", request.source_path, local_temp);
    authorize_desktop_operation(&request.source_host, &download_command, false, &source).await?;

    let upload_command = format!("sftp upload {} -> {}", local_temp, request.destination_path);
    authorize_desktop_operation(&request.destination_host, &upload_command, false, &source).await?;

    // K6: thread the caller's transfer id through both phases so an
    // in-flight exchange is cancellable via `sftp_cancel`. The phases run
    // sequentially, so each registers/unregisters the id in turn.
    let transfer_id = request.transfer_id.clone();

    let started = Instant::now();
    let downloaded = sftp_download_core_with_source(
        SftpDownloadRequest {
            host: request.source_host.clone(),
            remote_path: request.source_path.clone(),
            local_path: local_temp.clone(),
            resume: false,
            transfer_id: transfer_id.clone(),
            max_mb: None,
        },
        Some(source.clone()),
    )
    .await
    .map_err(|e| {
        let _ = fs::remove_file(&local_temp);
        e.to_string()
    })?;

    let uploaded = sftp_upload_core_with_source(
        SftpUploadRequest {
            host: request.destination_host,
            local_path: local_temp.clone(),
            remote_path: request.destination_path,
            resume: false,
            transfer_id,
        },
        Some(source),
    )
    .await
    .map_err(|e| {
        let _ = fs::remove_file(&local_temp);
        e.to_string()
    })?;

    let _ = fs::remove_file(&local_temp);

    Ok(SftpExchangeResult {
        downloaded,
        uploaded,
        local_path: local_temp,
        duration_ms: started.elapsed().as_millis(),
    })
}

#[tauri::command]
pub async fn sftp_ls(
    host: String,
    path: String,
    timeout_secs: Option<u64>,
) -> Result<ExecResult, String> {
    let source = source_from_transport();
    let command = format!("sftp ls {}", path);
    authorize_desktop_operation(&host, &command, false, &source).await?;
    sftp_ls_core_with_source(&host, &path, timeout_secs, Some(source))
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn sftp_read_dir(
    host: String,
    path: String,
    timeout_secs: Option<u64>,
) -> Result<Vec<crate::types::SftpDirEntry>, String> {
    let source = source_from_transport();
    let command = format!("sftp ls {}", path);
    authorize_desktop_operation(&host, &command, false, &source).await?;
    sftp_read_dir_core_with_source(&host, &path, timeout_secs, Some(source))
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn sftp_stat(
    host: String,
    path: String,
    timeout_secs: Option<u64>,
) -> Result<ExecResult, String> {
    let source = source_from_transport();
    let command = format!("sftp stat {}", path);
    authorize_desktop_operation(&host, &command, false, &source).await?;
    sftp_stat_core_with_source(&host, &path, timeout_secs, Some(source))
        .await
        .map_err(|e| e.to_string())
}

/// V3-1: read a remote file's content for the SFTP panel's inline text preview.
/// Callers gate this to files already known (from the directory listing) to be
/// small; the core function still enforces its own byte cap and rejects
/// non-UTF-8 content so a preview attempt on a binary/oversized file fails
/// cleanly instead of returning junk.
#[tauri::command]
pub async fn sftp_read_text(
    host: String,
    path: String,
    timeout_secs: Option<u64>,
) -> Result<ExecResult, String> {
    let source = source_from_transport();
    let command = format!("sftp read {}", path);
    authorize_desktop_operation(&host, &command, false, &source).await?;
    sftp_read_text_core_with_source(&host, &path, timeout_secs, Some(source))
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn sftp_mkdir(
    host: String,
    path: String,
    timeout_secs: Option<u64>,
) -> Result<ExecResult, String> {
    let source = source_from_transport();
    let command = format!("sftp mkdir {}", path);
    authorize_desktop_operation(&host, &command, false, &source).await?;
    sftp_mkdir_core_with_source(&host, &path, timeout_secs, Some(source))
        .await
        .map_err(|e| e.to_string())
}

/// Rename or move a remote file or directory.
///
/// The `command` string below is not a shell command: it exists so the risk
/// classifier, the approval policy and the audit log all see the same
/// `sftp rename ...` operation that `core::sftp_dir_operation_core` records.
/// It must stay byte-identical to what the core builds, or authorization would
/// be evaluated against a different operation than the one audited.
#[tauri::command]
pub async fn sftp_rename(
    host: String,
    old_path: String,
    new_path: String,
    timeout_secs: Option<u64>,
) -> Result<ExecResult, String> {
    let source = source_from_transport();
    let command = format!("sftp rename {} -> {}", old_path, new_path);
    authorize_desktop_operation(&host, &command, false, &source).await?;
    sftp_rename_core_with_source(&host, &old_path, &new_path, timeout_secs, Some(source))
        .await
        .map_err(|e| e.to_string())
}

/// Delete a single remote file (`unlink`).
#[tauri::command]
pub async fn sftp_remove_file(
    host: String,
    path: String,
    timeout_secs: Option<u64>,
) -> Result<ExecResult, String> {
    let source = source_from_transport();
    let command = format!("sftp rm {}", path);
    authorize_desktop_operation(&host, &command, false, &source).await?;
    sftp_remove_file_core_with_source(&host, &path, timeout_secs, Some(source))
        .await
        .map_err(|e| e.to_string())
}

/// Remove an *empty* remote directory (`rmdir`). Fails on a non-empty
/// directory; use `sftp_remove_dir_all` for a recursive delete.
#[tauri::command]
pub async fn sftp_remove_dir(
    host: String,
    path: String,
    timeout_secs: Option<u64>,
) -> Result<ExecResult, String> {
    let source = source_from_transport();
    let command = format!("sftp rmdir {}", path);
    authorize_desktop_operation(&host, &command, false, &source).await?;
    sftp_remove_dir_core_with_source(&host, &path, timeout_secs, Some(source))
        .await
        .map_err(|e| e.to_string())
}

/// Recursively delete a remote directory tree.
///
/// This is the remote equivalent of `rm -rf`, and `core::classify_risk` rates
/// `sftp rm-rf /`, `/*` and `/.` as `Blocked` and any other target as `High` —
/// so a recursive delete is never silently auto-approved.
#[tauri::command]
pub async fn sftp_remove_dir_all(
    host: String,
    path: String,
    timeout_secs: Option<u64>,
) -> Result<ExecResult, String> {
    // Only the daemon owns a live approval queue. Ask its complete preflight
    // chain first, then execute here so the desktop's unlocked SSH credentials
    // (including jump hosts and proxy passwords) remain available. No secrets
    // cross processes and an unavailable/rejecting daemon is a hard failure.
    let token = get_daemon_token()?;
    authorize_directory_through_daemon(
        &crate::local_daemon_url(),
        &token,
        &host,
        &path,
        timeout_secs,
    )
    .await?;
    sftp_remove_dir_all_core_with_source(&host, &path, timeout_secs, Some(source_from_transport()))
        .await
        .map_err(|e| e.to_string())
}

async fn authorize_directory_through_daemon(
    daemon_url: &str,
    token: &str,
    host: &str,
    path: &str,
    timeout_secs: Option<u64>,
) -> Result<(), String> {
    // Do not impose a short HTTP deadline on a request waiting for a human.
    // The daemon bounds approval waiting; local SFTP has its own deadline.
    let client = reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(5))
        .build()
        .map_err(|e| e.to_string())?;
    let response = client
        .post(format!(
            "{}/sftp/rm-rf/authorize",
            daemon_url.trim_end_matches('/')
        ))
        .bearer_auth(token)
        .json(&serde_json::json!({ "host": host, "path": path, "timeout_secs": timeout_secs }))
        .send()
        .await
        .map_err(|e| {
            format!("Directory deletion requires the running daemon approval service: {e}")
        })?;
    let status = response.status();
    if !status.is_success() {
        let body = response.text().await.unwrap_or_default();
        let message = serde_json::from_str::<serde_json::Value>(&body)
            .ok()
            .and_then(|value| {
                value
                    .get("error")
                    .and_then(|v| v.as_str())
                    .map(str::to_owned)
            })
            .unwrap_or(body);
        return Err(format!("Directory deletion failed ({status}): {message}"));
    }
    let receipt: serde_json::Value = response
        .json()
        .await
        .map_err(|e| format!("Invalid daemon deletion authorization response: {e}"))?;
    if receipt.get("authorized").and_then(|v| v.as_bool()) != Some(true)
        || receipt.get("host").and_then(|v| v.as_str()) != Some(host)
        || receipt.get("path").and_then(|v| v.as_str()) != Some(path)
    {
        return Err("Daemon did not authorize this directory deletion.".to_string());
    }
    Ok(())
}

/// One entry in a local filesystem directory listing for the desktop file
/// transfer panel.
#[derive(Debug, Clone, serde::Serialize)]
pub struct LocalDirEntry {
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
    /// Last-modified time as a Unix epoch second, when available.
    pub modified_unix: Option<u64>,
}

/// A resolved local directory listing: the canonical path that was listed, its
/// parent (if any), the user's home directory (for a default/home shortcut), and
/// the sorted entries.
#[derive(Debug, Clone, serde::Serialize)]
pub struct LocalDirListing {
    pub path: String,
    pub parent: Option<String>,
    pub home: String,
    pub entries: Vec<LocalDirEntry>,
}

fn expand_local_path(path: Option<String>) -> std::path::PathBuf {
    let home = dirs::home_dir().unwrap_or_else(|| std::path::PathBuf::from("/"));
    let raw = path.unwrap_or_default();
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return home;
    }
    if trimmed == "~" {
        return home;
    }
    // K7: accept both POSIX (`~/`) and Windows (`~\`) home-relative prefixes.
    if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        return home.join(rest);
    }
    std::path::PathBuf::from(trimmed)
}

fn local_ls_inner(path: Option<String>) -> anyhow::Result<LocalDirListing> {
    let requested = expand_local_path(path);
    // Canonicalize so the displayed path and parent navigation are stable; fall
    // back to the requested path if canonicalization fails (e.g. permissions).
    let dir = std::fs::canonicalize(&requested).unwrap_or(requested);
    let metadata = std::fs::metadata(&dir)
        .map_err(|e| anyhow::anyhow!("cannot access {}: {e}", dir.display()))?;
    if !metadata.is_dir() {
        return Err(anyhow::anyhow!("{} is not a directory", dir.display()));
    }

    let mut entries = Vec::new();
    for entry in std::fs::read_dir(&dir)
        .map_err(|e| anyhow::anyhow!("cannot read {}: {e}", dir.display()))?
    {
        let Ok(entry) = entry else { continue };
        let name = entry.file_name().to_string_lossy().to_string();
        // file_type() avoids following symlinks for the dir flag; size/mtime come
        // from metadata when reachable.
        let is_dir = entry.file_type().map(|ft| ft.is_dir()).unwrap_or(false);
        let (size, modified_unix) = match entry.metadata() {
            Ok(meta) => (
                meta.len(),
                meta.modified().ok().and_then(|t| {
                    t.duration_since(std::time::UNIX_EPOCH)
                        .ok()
                        .map(|d| d.as_secs())
                }),
            ),
            Err(_) => (0, None),
        };
        entries.push(LocalDirEntry {
            name,
            is_dir,
            size,
            modified_unix,
        });
    }
    entries.sort_by(|a, b| match (a.is_dir, b.is_dir) {
        (true, false) => std::cmp::Ordering::Less,
        (false, true) => std::cmp::Ordering::Greater,
        _ => a.name.to_lowercase().cmp(&b.name.to_lowercase()),
    });

    let home = dirs::home_dir().unwrap_or_else(|| std::path::PathBuf::from("/"));
    Ok(LocalDirListing {
        parent: dir.parent().map(|p| p.to_string_lossy().to_string()),
        path: dir.to_string_lossy().to_string(),
        home: home.to_string_lossy().to_string(),
        entries,
    })
}

/// List a local directory for the desktop file-transfer panel. `path` may use a
/// leading `~`; an empty/None path defaults to the user's home directory. This
/// makes the "this computer" side of the panel browsable just like a remote
/// host, so upload/download targets can be chosen by clicking instead of typing.
#[tauri::command]
pub async fn local_ls(path: Option<String>) -> Result<LocalDirListing, String> {
    local_ls_inner(path).map_err(|e| e.to_string())
}

/// Maximum recursion depth for a local directory walk — a hard guard against
/// symlink loops or pathologically deep trees. (J4)
const MAX_LOCAL_WALK_DEPTH: usize = 64;

fn local_walk_inner(
    root: &Path,
    rel_prefix: &str,
    depth: usize,
    out: &mut Vec<WalkEntry>,
) -> std::io::Result<()> {
    if depth >= MAX_LOCAL_WALK_DEPTH {
        return Ok(());
    }
    let mut entries: Vec<_> = fs::read_dir(root)?.filter_map(|e| e.ok()).collect();
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let file_type = match entry.file_type() {
            Ok(ft) => ft,
            Err(_) => continue,
        };
        // Skip symlinks: avoids loops and "open a link-to-dir as a file" errors.
        if file_type.is_symlink() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        let rel = if rel_prefix.is_empty() {
            name.clone()
        } else {
            format!("{rel_prefix}/{name}")
        };
        let is_dir = file_type.is_dir();
        let size = if is_dir {
            0
        } else {
            entry.metadata().map(|m| m.len()).unwrap_or(0)
        };
        out.push(WalkEntry {
            rel_path: rel.clone(),
            is_dir,
            size,
        });
        if is_dir {
            local_walk_inner(&entry.path(), &rel, depth + 1, out)?;
        }
    }
    Ok(())
}

/// Recursively enumerate a local directory tree for the file-transfer panel
/// (J4). Returns descendants as `/`-joined paths relative to `root`, parents
/// before children, so the same layout can be recreated on a remote host.
#[tauri::command]
pub async fn local_walk(root: String) -> Result<Vec<WalkEntry>, String> {
    let path = expand_local_path(Some(root));
    let mut out = Vec::new();
    local_walk_inner(&path, "", 0, &mut out).map_err(|e| e.to_string())?;
    Ok(out)
}

// V3-1: same bound as the remote SFTP preview (core.rs::SFTP_PREVIEW_MAX_BYTES) —
// kept as a separate local constant since local reads don't go through core.rs.
const LOCAL_PREVIEW_MAX_BYTES: u64 = 1_048_577;

fn local_read_text_inner(path: String) -> anyhow::Result<String> {
    use std::io::Read;
    let resolved = expand_local_path(Some(path));
    let file = fs::File::open(&resolved)
        .map_err(|e| anyhow::anyhow!("cannot open {}: {e}", resolved.display()))?;
    let mut buf = Vec::new();
    file.take(LOCAL_PREVIEW_MAX_BYTES)
        .read_to_end(&mut buf)
        .map_err(|e| anyhow::anyhow!("cannot read {}: {e}", resolved.display()))?;
    if buf.len() as u64 >= LOCAL_PREVIEW_MAX_BYTES {
        return Err(anyhow::anyhow!(
            "file exceeds the {LOCAL_PREVIEW_MAX_BYTES}-byte preview limit"
        ));
    }
    String::from_utf8(buf).map_err(|_| anyhow::anyhow!("file is not valid UTF-8 text"))
}

/// V3-1: read a local file's content for the SFTP panel's inline text preview.
/// See `local_read_text_inner` for the size/UTF-8 gating.
#[tauri::command]
pub async fn local_read_text(path: String) -> Result<String, String> {
    local_read_text_inner(path).map_err(|e| e.to_string())
}

/// Create a local directory (and parents) — used when recreating a remote
/// directory tree under a local download target. (J4)
#[tauri::command]
pub async fn local_mkdir(path: String) -> Result<(), String> {
    let path = expand_local_path(Some(path));
    fs::create_dir_all(&path).map_err(|e| e.to_string())
}

/// Recursively enumerate a remote directory tree over SFTP. (J4)
#[tauri::command]
pub async fn sftp_walk(host: String, root: String) -> Result<Vec<WalkEntry>, String> {
    let source = source_from_transport();
    let command = format!("sftp walk {root}");
    authorize_desktop_operation(&host, &command, false, &source).await?;
    sftp_walk_core_with_source(&host, &root, None, Some(source))
        .await
        .map_err(|e| e.to_string())
}

// ── Sessions ─────────────────────────────────────────────────────────────────

#[tauri::command]
pub async fn session_open(host: String) -> Result<String, String> {
    let source = source_from_transport();
    let risk = authorize_desktop_operation(&host, "session_open", false, &source).await?;
    let started = Instant::now();
    match session_open_core(&host).await {
        Ok(id) => {
            desktop_session_input_buffers()
                .lock()
                .await
                .insert(id, String::new());
            append_operation_audit(
                &source,
                &host,
                "session_open",
                risk,
                Some(0),
                started.elapsed().as_millis(),
                None,
            );
            Ok(id.to_string())
        }
        Err(e) => {
            let message = e.to_string();
            append_operation_audit(
                &source,
                &host,
                "session_open",
                risk,
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(message)
        }
    }
}

#[tauri::command]
pub async fn session_write(id: String, input: String, force: Option<bool>) -> Result<(), String> {
    let uuid = Uuid::parse_str(&id).map_err(|e| e.to_string())?;
    let source = source_from_transport();
    let host = session_list_core()
        .await
        .into_iter()
        .find(|(session_id, _)| *session_id == uuid)
        .map(|(_, host)| host)
        .unwrap_or_else(|| format!("session:{id}"));
    let (completed_commands, next_pending) = {
        let buffers = desktop_session_input_buffers().lock().await;
        let pending = buffers.get(&uuid).cloned().unwrap_or_default();
        split_completed_session_commands(&pending, &input)
    };

    let mut completed_risks = Vec::new();
    for command in &completed_commands {
        let risk =
            authorize_desktop_operation(&host, command, force.unwrap_or(false), &source).await?;
        completed_risks.push((command.clone(), risk));
    }

    let started = Instant::now();
    match session_write_core(uuid, &input).await {
        Ok(()) => {
            desktop_session_input_buffers()
                .lock()
                .await
                .insert(uuid, next_pending);
            if completed_risks.is_empty() {
                append_operation_audit(
                    &source,
                    &host,
                    &format!("session write {} bytes", input.len()),
                    RiskLevel::Low,
                    Some(0),
                    started.elapsed().as_millis(),
                    None,
                );
            } else {
                for (command, risk) in &completed_risks {
                    append_operation_audit(
                        &source,
                        &host,
                        &format!("session command {command}"),
                        *risk,
                        Some(0),
                        started.elapsed().as_millis(),
                        None,
                    );
                }
            }
            Ok(())
        }
        Err(e) => {
            let message = e.to_string();
            append_operation_audit(
                &source,
                &host,
                &format!("session write {} bytes", input.len()),
                completed_risks
                    .iter()
                    .map(|(_, risk)| *risk)
                    .fold(RiskLevel::Low, RiskLevel::max_severity),
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(message)
        }
    }
}

#[tauri::command]
pub async fn session_read(id: String, timeout_ms: Option<u64>) -> Result<String, String> {
    let uuid = Uuid::parse_str(&id).map_err(|e| e.to_string())?;
    session_read_core(uuid, timeout_ms.unwrap_or(2000))
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn session_close(id: String) -> Result<(), String> {
    let uuid = Uuid::parse_str(&id).map_err(|e| e.to_string())?;
    let source = source_from_transport();
    let host = session_list_core()
        .await
        .into_iter()
        .find(|(session_id, _)| *session_id == uuid)
        .map(|(_, host)| host)
        .unwrap_or_else(|| format!("session:{id}"));
    let risk = authorize_desktop_operation(&host, "session_close", false, &source).await?;
    let started = Instant::now();
    match session_close_core(uuid).await {
        Ok(()) => {
            desktop_session_input_buffers().lock().await.remove(&uuid);
            append_operation_audit(
                &source,
                &host,
                "session_close",
                risk,
                Some(0),
                started.elapsed().as_millis(),
                None,
            );
            Ok(())
        }
        Err(e) => {
            let message = e.to_string();
            append_operation_audit(
                &source,
                &host,
                "session_close",
                risk,
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(message)
        }
    }
}

#[tauri::command]
pub async fn session_list() -> Result<Vec<(String, String)>, String> {
    Ok(session_list_core()
        .await
        .into_iter()
        .map(|(id, host)| (id.to_string(), host))
        .collect())
}

// ── Port forwarding ──────────────────────────────────────────────────────────

#[tauri::command]
pub async fn forward_add(
    host: String,
    direction: ForwardDirection,
    bind_port: u16,
    target_host: String,
    target_port: u16,
    via: Option<String>,
) -> Result<ForwardRule, String> {
    let source = source_from_transport();
    let command = format!(
        "forward {} {}:{} -> {}:{}",
        direction, bind_port, target_host, host, target_port
    );
    let risk = authorize_desktop_operation(&host, &command, false, &source).await?;
    let started = Instant::now();
    match forward_add_core_via(
        &host,
        direction,
        bind_port,
        &target_host,
        target_port,
        via.as_deref(),
    )
    .await
    {
        Ok(rule) => {
            append_operation_audit(
                &source,
                &host,
                &command,
                risk,
                Some(0),
                started.elapsed().as_millis(),
                None,
            );
            Ok(rule)
        }
        Err(e) => {
            let message = e.to_string();
            append_operation_audit(
                &source,
                &host,
                &command,
                risk,
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(message)
        }
    }
}

#[tauri::command]
pub async fn forward_list() -> Result<Vec<ForwardRule>, String> {
    Ok(forward_list_core().await)
}

#[tauri::command]
pub async fn forward_stats() -> Result<std::collections::HashMap<Uuid, RuleStats>, String> {
    Ok(forward_stats_core().await)
}

#[tauri::command]
pub async fn forward_remove(id: String) -> Result<(), String> {
    let uuid = Uuid::parse_str(&id).map_err(|e| e.to_string())?;
    let source = source_from_transport();
    if let Some(rule) = forward_list_core()
        .await
        .into_iter()
        .find(|rule| rule.id == uuid)
    {
        let command = format!(
            "forward remove {} {}:{} -> {}:{}",
            rule.direction, rule.bind_port, rule.target_host, rule.host, rule.target_port
        );
        let risk = authorize_desktop_operation(&rule.host, &command, false, &source).await?;
        let started = Instant::now();
        return match forward_remove_core(uuid).await {
            Ok(()) => {
                append_operation_audit(
                    &source,
                    &rule.host,
                    &command,
                    risk,
                    Some(0),
                    started.elapsed().as_millis(),
                    None,
                );
                Ok(())
            }
            Err(e) => {
                let message = e.to_string();
                append_operation_audit(
                    &source,
                    &rule.host,
                    &command,
                    risk,
                    None,
                    started.elapsed().as_millis(),
                    Some(&message),
                );
                Err(message)
            }
        };
    }
    forward_remove_core(uuid).await.map_err(|e| e.to_string())
}

/// Finding 17: Stop a single forward rule by ID without removing it.
#[tauri::command]
pub async fn forward_stop(id: String) -> Result<(), String> {
    let uuid = Uuid::parse_str(&id).map_err(|e| e.to_string())?;
    let source = source_from_transport();
    if let Some(rule) = forward_list_core()
        .await
        .into_iter()
        .find(|rule| rule.id == uuid)
    {
        let command = format!(
            "forward stop {} {}:{} -> {}:{}",
            rule.direction, rule.bind_port, rule.target_host, rule.host, rule.target_port
        );
        let risk = authorize_desktop_operation(&rule.host, &command, false, &source).await?;
        let started = Instant::now();
        return match forward_stop_core(uuid).await {
            Ok(()) => {
                append_operation_audit(
                    &source,
                    &rule.host,
                    &command,
                    risk,
                    Some(0),
                    started.elapsed().as_millis(),
                    None,
                );
                Ok(())
            }
            Err(e) => {
                let message = e.to_string();
                append_operation_audit(
                    &source,
                    &rule.host,
                    &command,
                    risk,
                    None,
                    started.elapsed().as_millis(),
                    Some(&message),
                );
                Err(message)
            }
        };
    }
    forward_stop_core(uuid).await.map_err(|e| e.to_string())
}

/// Finding 17: Restart a previously stopped forward rule by ID.
#[tauri::command]
pub async fn forward_start(id: String) -> Result<(), String> {
    let uuid = Uuid::parse_str(&id).map_err(|e| e.to_string())?;
    let source = source_from_transport();
    if let Some(rule) = forward_list_core()
        .await
        .into_iter()
        .find(|rule| rule.id == uuid)
    {
        let command = format!(
            "forward start {} {}:{} -> {}:{}",
            rule.direction, rule.bind_port, rule.target_host, rule.host, rule.target_port
        );
        let risk = authorize_desktop_operation(&rule.host, &command, false, &source).await?;
        let started = Instant::now();
        return match forward_start_core(uuid).await {
            Ok(()) => {
                append_operation_audit(
                    &source,
                    &rule.host,
                    &command,
                    risk,
                    Some(0),
                    started.elapsed().as_millis(),
                    None,
                );
                Ok(())
            }
            Err(e) => {
                let message = e.to_string();
                append_operation_audit(
                    &source,
                    &rule.host,
                    &command,
                    risk,
                    None,
                    started.elapsed().as_millis(),
                    Some(&message),
                );
                Err(message)
            }
        };
    }
    forward_start_core(uuid).await.map_err(|e| e.to_string())
}

// ── Audit ────────────────────────────────────────────────────────────────────

#[tauri::command]
pub fn list_audit(filter: Option<AuditFilter>) -> Result<Vec<AuditEntry>, String> {
    let filter = filter.unwrap_or(AuditFilter {
        limit: 50,
        ..Default::default()
    });
    list_audit_core(filter).map_err(|e| e.to_string())
}

// ── Daemon helpers (for desktop approval polling) ───────────────────────────

/// Read the daemon bearer token from ~/.agent2ssh/daemon.token
#[tauri::command]
pub fn get_daemon_token() -> Result<String, String> {
    let config_dir = crate::store::config_dir().map_err(|e| e.to_string())?;
    let token_path = config_dir.join("daemon.token");
    if token_path.exists() {
        std::fs::read_to_string(&token_path)
            .map(|s| s.trim().to_string())
            .map_err(|e| e.to_string())
    } else {
        Err("daemon token not found (daemon not started?)".into())
    }
}

/// List all configured daemons (localhost + remotes from ~/.agent2ssh/remotes.toml)
#[tauri::command]
pub fn list_daemons() -> Result<Vec<DaemonInfo>, String> {
    list_daemons_core().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn list_diagnostic_logs(limit: Option<usize>) -> Result<Vec<DiagnosticLogEntry>, String> {
    list_diagnostic_logs_core(limit.unwrap_or(200)).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn write_diagnostic_log(
    level: String,
    component: String,
    message: String,
    fields: Option<Value>,
) -> Result<DiagnosticLogEntry, String> {
    append_diagnostic_log(&level, &component, &message, fields).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn clear_diagnostic_logs() -> Result<(), String> {
    clear_diagnostic_logs_core().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn export_diagnostic_bundle() -> Result<String, String> {
    export_diagnostic_bundle_core()
        .map(|path| path.display().to_string())
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub fn generate_system_report() -> Result<serde_json::Value, String> {
    generate_system_report_core().map_err(|e| e.to_string())
}

/// B43: Store a passphrase in the in-memory cache for a host.
#[tauri::command]
pub fn passphrase_cache_set(host_name: String, passphrase: String) -> Result<(), String> {
    let cache_key = format!("host:{host_name}");
    crate::embedded_ssh::passphrase_cache_set(&cache_key, &passphrase);
    Ok(())
}

/// B43: Evict a single host's passphrase from the cache.
#[tauri::command]
pub fn passphrase_cache_evict(host_name: String) -> Result<(), String> {
    let cache_key = format!("host:{host_name}");
    crate::embedded_ssh::passphrase_cache_evict(&cache_key);
    Ok(())
}

/// B43: Clear the entire passphrase cache (called on secrets lock).
#[tauri::command]
pub fn passphrase_cache_clear() -> Result<(), String> {
    crate::embedded_ssh::passphrase_cache_clear();
    Ok(())
}

/// G4: Redact sensitive text before it is placed on the clipboard, so a
/// copied command block never leaks tokens/keys.
///
/// This reads its own rule file, `copy_redact_rules.json`, seeded from
/// `copy_redact::default_copy_rules()` and with no editing surface of its own.
/// It is *not* the rule set the exec/audit/export path applies — that one is
/// `redact_rules.json`, read by `store::redact_sensitive_text` and editable
/// from Settings. Editing either one does not change the other.
#[tauri::command]
pub fn redact_for_clipboard(text: String) -> String {
    crate::copy_redact::redact_for_clipboard(&text)
}

/// B33: Discover container exec targets — Docker, wslc, Apple container and
/// Kubernetes pods.
///
/// Both arguments are optional so the historical no-argument call keeps
/// working: `all` defaults to false (running containers only) and `runtime`
/// defaults to auto-detection across every installed runtime.
#[tauri::command]
pub async fn discover_containers(
    all: Option<bool>,
    runtime: Option<String>,
) -> Result<Vec<crate::container_discovery::ContainerDiscoveryTarget>, String> {
    // Discovery shells out to runtime CLIs serially — `wslc ps` cold-starts WSL
    // and blocked for 3.2s measured on a machine with WSL but no containers. A
    // sync command runs on the main thread, so the whole window froze for the
    // probe duration every time the Containers panel mounted. Off-thread it is.
    tauri::async_runtime::spawn_blocking(move || {
        crate::container_discovery::discover_containers(all.unwrap_or(false), runtime.as_deref())
            .map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| format!("container discovery task failed: {e}"))?
}

/// State of every container runtime this build knows about on this host
/// (supported / installed / selected), so the UI can explain an empty list
/// instead of showing nothing.
#[tauri::command]
pub async fn container_runtimes(
) -> Result<Vec<crate::container_runtime::ContainerRuntimeInfo>, String> {
    // Same main-thread rule as `discover_containers`: the runtime table walks
    // binaries and (for runtimes with a service) probes them under a 5s
    // timeout, so it must not run on the main thread either.
    tauri::async_runtime::spawn_blocking(crate::container_runtime::infos)
        .await
        .map_err(|e| format!("container runtime probe task failed: {e}"))
}

/// Start a container runtime's background service from the desktop.
///
/// The list above already reported `service_running` and `start_command`, but
/// the panel could only *describe* a stopped service and tell the user to run the
/// command themselves. This wraps the same core function the CLI and the MCP tool
/// call, so the three cannot drift.
#[tauri::command]
pub async fn containers_start_service(
    runtime: Option<String>,
) -> Result<crate::container_runtime::ServiceStartOutcome, String> {
    // Service start may legitimately block up to SERVICE_START_TIMEOUT (60s);
    // on the main thread that is a one-minute window freeze.
    tauri::async_runtime::spawn_blocking(move || {
        crate::container_runtime::start_local_service(runtime.as_deref())
            .map_err(|error| error.to_string())
    })
    .await
    .map_err(|e| format!("container service start task failed: {e}"))?
}

/// Open a discovered container target in the user's terminal.
///
/// The argv is the one discovery produced (`exec_binary` + `exec_args`) and is
/// validated against the runtimes this process resolved before anything is
/// spawned — see `container_terminal` for what that check does and does not
/// cover.
#[tauri::command]
pub fn launch_container_target(exec_binary: String, exec_args: Vec<String>) -> Result<(), String> {
    crate::container_terminal::launch(&exec_binary, &exec_args)
}

/// Enumerate system fonts for terminal font selection.
#[tauri::command]
pub fn list_fonts() -> Result<Vec<crate::font_list::FontInfo>, String> {
    Ok(crate::font_list::list_fonts())
}

/// Enumerate locally installed shells.
#[tauri::command]
pub fn list_shells() -> Result<Vec<crate::shell_list::ShellInfo>, String> {
    Ok(crate::shell_list::list_shells())
}

/// Get the default shell for the current system.
#[tauri::command]
pub fn default_shell() -> Result<Option<crate::shell_list::ShellInfo>, String> {
    Ok(crate::shell_list::default_shell())
}

/// B24: List all terminal highlight rules.
#[tauri::command]
pub fn list_highlights() -> Result<Vec<crate::types::HighlightRule>, String> {
    Ok(crate::highlight::list_rules())
}

/// B24: Add a new highlight rule.
#[tauri::command]
pub fn add_highlight(
    rule: crate::types::HighlightRule,
) -> Result<Vec<crate::types::HighlightRule>, String> {
    crate::highlight::insert_rule(rule).map_err(|e| e.to_string())
}

/// B24: Remove a highlight rule by keyword.
#[tauri::command]
pub fn remove_highlight(keyword: String) -> Result<Vec<crate::types::HighlightRule>, String> {
    crate::highlight::delete_rule(&keyword).map_err(|e| e.to_string())
}

/// B24: Update an existing highlight rule. `old_keyword` identifies the rule.
#[tauri::command]
pub fn update_highlight(
    old_keyword: String,
    rule: crate::types::HighlightRule,
) -> Result<Vec<crate::types::HighlightRule>, String> {
    crate::highlight::update_rule(&old_keyword, rule).map_err(|e| e.to_string())
}

/// B24: Reset all highlight rules to defaults.
#[tauri::command]
pub fn reset_highlights() -> Result<Vec<crate::types::HighlightRule>, String> {
    crate::highlight::reset_defaults().map_err(|e| e.to_string())
}

/// A24: List the redaction rules the app applies to logs, audit records,
/// notifications and the diagnostic export.
///
/// These come from `redact_rules.json`, which is seeded from the built-in set
/// on first run and is the live rule set from then on. Each rule carries
/// `is_builtin` so the UI can mark the shipped patterns.
#[tauri::command]
pub fn list_redact_rules() -> Result<Vec<crate::types::RedactRuleInfo>, String> {
    Ok(crate::redaction::list_rules())
}

/// A24: Add a redaction rule. The pattern is the rule's identity.
#[tauri::command]
pub fn add_redact_rule(
    pattern: String,
    replacement: String,
) -> Result<Vec<crate::types::RedactRuleInfo>, String> {
    crate::redaction::insert_rule(&pattern, &replacement).map_err(|e| e.to_string())
}

/// A24: Replace the rule identified by `old_pattern`.
#[tauri::command]
pub fn update_redact_rule(
    old_pattern: String,
    pattern: String,
    replacement: String,
) -> Result<Vec<crate::types::RedactRuleInfo>, String> {
    crate::redaction::update_rule(&old_pattern, &pattern, &replacement).map_err(|e| e.to_string())
}

/// A24: Remove the rule identified by `pattern`.
///
/// Removing a rule is not a preference. Whatever it matched stops being redacted
/// in every audit record, notification and exported diagnostic written from then
/// on, so the desktop only calls this behind a confirmation that says so, and
/// shows an empty set as a warning rather than as a neutral state — an empty
/// rules file means nothing is redacted at all.
#[tauri::command]
pub fn remove_redact_rule(pattern: String) -> Result<Vec<crate::types::RedactRuleInfo>, String> {
    crate::redaction::delete_rule(&pattern).map_err(|e| e.to_string())
}

/// A24: Restore the built-in redaction rules, discarding user customizations.
#[tauri::command]
pub fn reset_redact_rules() -> Result<Vec<crate::types::RedactRuleInfo>, String> {
    crate::redaction::reset_default_rules().map_err(|e| e.to_string())?;
    list_redact_rules()
}

#[tauri::command]
pub fn daemon_status() -> Result<DaemonControlResult, String> {
    use crate::daemon_control::{DaemonPidRecord, DaemonVerdict};
    let report = crate::daemon_control::daemon_status_report().map_err(|e| e.to_string())?;
    let _ = append_diagnostic_log(
        "debug",
        "tauri",
        "daemon status checked",
        Some(serde_json::json!({
            "verdict": report.verdict.as_str(),
            "record": serde_json::to_value(&report.record).ok(),
            "pid_lock": serde_json::to_value(report.pid_lock).ok(),
        })),
    );
    let pid = match &report.record {
        DaemonPidRecord::Pid { pid } => Some(*pid),
        _ => crate::daemon_control::daemon_health_pid(),
    };
    let message = format!("{}: {}", report.verdict.as_str(), report.next_step);
    Ok(DaemonControlResult {
        running: matches!(report.verdict, DaemonVerdict::Healthy),
        pid,
        message,
        diagnosis: Some(report),
    })
}

/// This is an explicit compatibility action, not proof of process exit.
#[tauri::command]
pub fn daemon_stop_unbound_graceful() -> Result<String, String> {
    #[cfg(target_os = "macos")]
    {
        let pid = crate::daemon_control::read_daemon_pid()
            .map_err(|e| e.to_string())?
            .ok_or_else(|| "No daemon PID record; no request sent.".to_string())?;
        let receipt = crate::daemon_control::request_unbound_graceful_shutdown(pid)
            .map_err(|e| e.to_string())?;
        Ok(format!("Shutdown request accepted without verified identity; process exit is not verified and this client did not remove the PID file.{}", receipt.note()))
    }
    #[cfg(not(target_os = "macos"))]
    {
        Err("Unbound graceful shutdown is available only on macOS.".into())
    }
}

#[tauri::command]
pub fn daemon_supports_unbound_graceful() -> bool {
    cfg!(target_os = "macos")
}

#[tauri::command]
pub fn daemon_start(app: AppHandle) -> Result<DaemonControlResult, String> {
    let _ = app;
    if let Some(pid) = crate::daemon_control::read_daemon_pid().map_err(|e| e.to_string())? {
        if crate::daemon_control::daemon_pid_state(pid)
            == crate::daemon_control::DaemonPidState::Healthy
        {
            let _ = append_diagnostic_log(
                "info",
                "tauri",
                "daemon start skipped because daemon is already healthy",
                Some(serde_json::json!({ "pid": pid })),
            );
            return Ok(DaemonControlResult {
                running: true,
                pid: Some(pid),
                message: if cfg!(target_os = "macos") {
                    format!("A daemon endpoint reports PID {pid}; identity is unbound. No new process started.")
                } else {
                    format!("Daemon is already running (pid={pid}).")
                },
                diagnosis: None,
            });
        }
        // macOS will not call a live daemon Healthy from `/health` alone, and
        // starting another one is refused while the PID file remains. The
        // identity hello confirms the recorded PID without sending the admin
        // token. The terminal then reads that token from the local file.
        #[cfg(target_os = "macos")]
        if crate::daemon_control::macos_identity_confirms_pid(pid) {
            let _ = append_diagnostic_log(
                "info",
                "tauri",
                "reusing daemon confirmed by the identity channel",
                Some(serde_json::json!({ "pid": pid })),
            );
            return Ok(DaemonControlResult {
                running: true,
                pid: Some(pid),
                message: format!("Daemon PID {pid} answered the identity channel. Reusing it."),
                diagnosis: None,
            });
        }
    }

    let daemon_bin = bundled_daemon_binary_path()?;
    let started =
        crate::daemon_control::start_daemon_background(&daemon_bin).map_err(|e| e.to_string())?;
    // Recorded so quitting the app stops this daemon and no other: one started
    // elsewhere (the CLI, an MCP client, a person) may be in use by agents that
    // have nothing to do with this window.
    if let Err(e) = crate::daemon_control::mark_daemon_owned(started.pid) {
        let _ = append_diagnostic_log(
            "warn",
            "tauri",
            "could not record daemon ownership; quitting the app will leave it running",
            Some(serde_json::json!({ "pid": started.pid, "error": e.to_string() })),
        );
    }
    let _ = append_diagnostic_log(
        "info",
        "tauri",
        "daemon start succeeded",
        Some(serde_json::json!({
            "pid": started.pid,
            "log_path": started.log_path.display().to_string(),
        })),
    );

    Ok(DaemonControlResult {
        running: true,
        pid: Some(started.pid),
        message: if started.endpoint_authenticated {
            format!(
                "Daemon started (pid={}); log: {}.",
                started.pid,
                started.log_path.display()
            )
        } else {
            format!("Daemon child started (pid={}); HTTP endpoint identity is unbound and not authenticated; log: {}.", started.pid, started.log_path.display())
        },
        diagnosis: None,
    })
}

#[tauri::command]
pub fn daemon_stop() -> Result<DaemonControlResult, String> {
    match crate::daemon_control::read_daemon_pid().map_err(|e| e.to_string())? {
        Some(pid) => {
            let outcome = crate::daemon_control::stop_daemon_process_detailed(pid)
                .map_err(|e| e.to_string())?;
            crate::daemon_control::remove_daemon_pid_file_if(pid)
                .map_err(|e| format!("{e}{}", outcome.receipt_note()))?;
            let _ = append_diagnostic_log(
                "info",
                "tauri",
                "daemon stopped",
                Some(serde_json::json!({ "pid": pid })),
            );
            Ok(DaemonControlResult {
                running: false,
                pid: Some(pid),
                message: format!("Daemon stopped (pid={pid}).{}", outcome.receipt_note()),
                diagnosis: None,
            })
        }
        None => {
            if let Some(pid) = crate::daemon_control::daemon_health_pid() {
                return Err(format!("Daemon health endpoint is active (pid={pid}) but PID file is missing; cannot verify or stop it."));
            }
            #[cfg(target_os = "macos")]
            return Err("No daemon PID record; daemon process identity and state are unknown. Inspect the endpoint and processes before recovery.".into());
            #[cfg(not(target_os = "macos"))]
            Ok(DaemonControlResult {
                running: false,
                pid: None,
                message: "Daemon is not running.".into(),
                diagnosis: None,
            })
        }
    }
}

#[tauri::command]
pub fn daemon_restart(app: AppHandle) -> Result<DaemonControlResult, String> {
    let mut receipt_note = "";
    if let Some(pid) = crate::daemon_control::read_daemon_pid().map_err(|e| e.to_string())? {
        let outcome =
            crate::daemon_control::stop_daemon_process_detailed(pid).map_err(|e| e.to_string())?;
        receipt_note = outcome.receipt_note();
        let _ = append_diagnostic_log(
            "info",
            "tauri",
            "daemon restart terminated existing process",
            Some(serde_json::json!({ "pid": pid })),
        );
        crate::daemon_control::remove_daemon_pid_file_if(pid)
            .map_err(|e| format!("{e}{receipt_note}"))?;
    }
    let mut result = daemon_start(app).map_err(|error| format!("{error}{receipt_note}"))?;
    result.message.push_str(receipt_note);
    Ok(result)
}

/// Stop the daemon at quit time — but only one this app started.
///
/// The explicit Stop button and `agent2ssh daemon stop` stop whatever daemon is
/// running; quitting a window is a weaker statement than that, and a daemon the
/// CLI or an MCP client started is serving agents that never opened this app.
#[cfg(not(target_os = "macos"))]
fn stop_owned_daemon() {
    // Every exit path leaves a trace. Before this, a renamed daemon hit the
    // `process_is_alive` name check and returned without a single log line, so
    // "quitting did not stop the daemon" had no evidence anywhere (K14).
    let Ok(Some(pid)) = crate::daemon_control::read_daemon_pid() else {
        let _ = append_diagnostic_log(
            "info",
            "tauri",
            "quit found no daemon PID record; nothing to stop",
            None,
        );
        return;
    };
    // Ownership, not the executable name: `daemon_is_owned` compares the
    // recorded start time, which a renamed or copied daemon still matches.
    if !crate::daemon_control::daemon_is_owned(pid) {
        let _ = append_diagnostic_log(
            "info",
            "tauri",
            "quit leaves the daemon running: this app has no ownership record for that PID (started elsewhere, already exited, or the record was rotated)",
            Some(serde_json::json!({ "pid": pid })),
        );
        return;
    }
    match crate::daemon_control::stop_daemon_process(pid) {
        Ok(()) => {
            if let Err(e) = crate::daemon_control::remove_daemon_pid_file_if(pid) {
                let _ = append_diagnostic_log(
                    "warn",
                    "tauri",
                    "could not clean daemon PID file",
                    Some(serde_json::json!({ "pid": pid, "error": e.to_string() })),
                );
            }
            let _ = append_diagnostic_log(
                "info",
                "tauri",
                "quit stopped the daemon the desktop app started",
                Some(serde_json::json!({ "pid": pid })),
            );
        }
        Err(e) => {
            let _ = append_diagnostic_log(
                "warn",
                "tauri",
                "quit could not stop the daemon",
                Some(serde_json::json!({ "pid": pid, "error": e.to_string() })),
            );
        }
    }
}

#[cfg(target_os = "macos")]
fn stop_owned_daemon() {
    let _ = append_diagnostic_log(
        "info",
        "tauri",
        "desktop quit does not stop an unbound daemon on macOS",
        None,
    );
}

/// Wording for the "this will end live work" confirmation. The frontend owns
/// the language, so it hands these over with the tray labels; the English
/// defaults cover the moments before it has.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuitConfirmLabels {
    pub title: String,
    /// `{items}` is replaced with the comma-separated list of what will end.
    pub body: String,
    pub quit: String,
    pub cancel: String,
    /// Each count label carries an `{n}` placeholder.
    pub pty_sessions: String,
    pub resident_sessions: String,
    pub forwards: String,
    pub pending_approvals: String,
    #[serde(default = "default_unknown_quit_message")]
    pub unknown_message: String,
}

fn default_unknown_quit_message() -> String {
    "Daemon activity could not be determined. Quitting may stop the daemon and interrupt active work.".into()
}

impl Default for QuitConfirmLabels {
    fn default() -> Self {
        Self {
            title: "Quit Agent2SSH?".into(),
            body: "Quitting may stop the background service and end: {items}.".into(),
            quit: "Quit".into(),
            cancel: "Cancel".into(),
            pty_sessions: "Terminal sessions: {n}".into(),
            resident_sessions: "Resident shells: {n}".into(),
            forwards: "Port forwards: {n}".into(),
            pending_approvals: "Pending approvals: {n}".into(),
            unknown_message: default_unknown_quit_message(),
        }
    }
}

#[cfg(target_os = "macos")]
fn macos_quit_confirmation(daemon_evidence: bool, labels: &QuitConfirmLabels) -> Option<String> {
    daemon_evidence.then(|| labels.unknown_message.clone())
}

static QUIT_CONFIRM_LABELS: std::sync::Mutex<Option<QuitConfirmLabels>> =
    std::sync::Mutex::new(None);

fn quit_confirm_labels() -> QuitConfirmLabels {
    QUIT_CONFIRM_LABELS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()
        .unwrap_or_default()
}

/// The confirmation text for `activity`, or `None` when nothing would be lost.
#[cfg(any(not(target_os = "macos"), test))]
fn quit_confirm_message(
    activity: &crate::daemon_activity::DaemonActivity,
    labels: &QuitConfirmLabels,
) -> Option<String> {
    let items: Vec<String> = [
        (activity.pty_sessions, &labels.pty_sessions),
        (activity.resident_sessions, &labels.resident_sessions),
        (activity.forwards, &labels.forwards),
        (activity.pending_approvals, &labels.pending_approvals),
    ]
    .into_iter()
    .filter(|(count, _)| *count > 0)
    .map(|(count, label)| label.replace("{n}", &count.to_string()))
    .collect();
    if items.is_empty() {
        None
    } else {
        Some(labels.body.replace("{items}", &items.join(", ")))
    }
}

/// Whether to go ahead and quit. Ask when an owned daemon has live work that
/// may be interrupted as the desktop process exits.
///
/// Must run off the main thread: it blocks on the daemon and on the dialog.
fn confirm_quit(app: &AppHandle) -> bool {
    let labels = quit_confirm_labels();
    #[cfg(target_os = "macos")]
    let message = {
        // On macOS loginwindow may stop an app-started child even when our
        // ownership marker is missing or stale. Do not infer safety from it.
        let daemon_evidence = match crate::daemon_control::read_daemon_pid() {
            Ok(Some(_)) | Err(_) => true,
            Ok(None) => crate::daemon_control::daemon_health_pid().is_some(),
        };
        // Activity endpoints require the admin token. A daemon endpoint is not
        // bound to a process on macOS, so do not send that token automatically.
        macos_quit_confirmation(daemon_evidence, &labels)
    };
    #[cfg(not(target_os = "macos"))]
    let message = {
        let Ok(Some(pid)) = crate::daemon_control::read_daemon_pid() else {
            return true;
        };
        // A daemon not owned by this app is not its child and is not targeted by
        // this quit path.
        if !crate::daemon_control::process_is_alive(pid)
            || !crate::daemon_control::daemon_is_owned(pid)
        {
            return true;
        }
        let Some(activity) = crate::daemon_activity::fetch_daemon_activity() else {
            // Unknown, not idle. Asking about work we cannot name would be noise, and
            // refusing to quit over it would trap the user in the app.
            let _ = append_diagnostic_log(
                "warn",
                "tauri",
                "quit could not read daemon activity; quitting without a confirmation",
                Some(serde_json::json!({ "pid": pid })),
            );
            return true;
        };
        quit_confirm_message(&activity, &labels)
    };
    let Some(message) = message else {
        return true;
    };
    let dialog = app
        .dialog()
        .message(message)
        .title(labels.title.clone())
        .buttons(MessageDialogButtons::OkCancelCustom(
            labels.quit.clone(),
            labels.cancel.clone(),
        ));
    #[cfg(target_os = "macos")]
    let dialog = {
        // Without a parent, rfd uses CFUserNotification, which was invisible
        // in the test environment. A parent selects an NSAlert sheet instead.
        let Some(window) = app.get_webview_window("main") else {
            let _ = append_diagnostic_log(
                "warn",
                "tauri",
                "quit confirmation has no main window; quit cancelled",
                None,
            );
            return false;
        };
        if let Err(error) = window.show() {
            let _ = append_diagnostic_log(
                "warn",
                "tauri",
                "quit confirmation window could not be shown; quit cancelled",
                Some(serde_json::json!({"error": error.to_string()})),
            );
            return false;
        }
        let _ = window.unminimize();
        if let Err(error) = window.set_focus() {
            let _ = append_diagnostic_log(
                "warn",
                "tauri",
                "quit confirmation window could not be focused; quit cancelled",
                Some(serde_json::json!({"error": error.to_string()})),
            );
            return false;
        }
        dialog.parent(&window)
    };
    dialog.blocking_show()
}

fn finish_quit(app: &AppHandle) {
    stop_owned_daemon();
    app.exit(0);
}

static QUIT_IN_PROGRESS: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// The one way every quit path ends: confirm if live work would be lost, then
/// stop the daemon this app started and exit.
///
/// Returns at once. The confirmation blocks on a dialog, and the callers run on
/// the main thread (tray menu, window close, exit request), where blocking would
/// freeze the event loop the dialog needs to be drawn on.
fn request_quit(app: &AppHandle) {
    // A second request while a dialog is open (a second Cmd+Q, say) is the same
    // question; it must not stack another dialog.
    if QUIT_IN_PROGRESS.swap(true, std::sync::atomic::Ordering::SeqCst) {
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || {
        if confirm_quit(&app) {
            finish_quit(&app);
        } else {
            QUIT_IN_PROGRESS.store(false, std::sync::atomic::Ordering::SeqCst);
        }
    });
}

#[tauri::command]
pub fn quit_app(app: AppHandle) {
    request_quit(&app);
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CloseWindowAction {
    MinimizeToTray,
    QuitApplication,
}

fn default_close_window_action() -> CloseWindowAction {
    CloseWindowAction::MinimizeToTray
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AppPreferences {
    #[serde(default = "default_close_window_action")]
    pub close_window_action: CloseWindowAction,
}

impl Default for AppPreferences {
    fn default() -> Self {
        Self {
            close_window_action: default_close_window_action(),
        }
    }
}

fn app_preferences_path() -> Result<PathBuf, String> {
    config_dir()
        .map(|dir| dir.join("app_preferences.json"))
        .map_err(|e| e.to_string())
}

fn load_app_preferences_core() -> AppPreferences {
    let Ok(path) = app_preferences_path() else {
        return AppPreferences::default();
    };
    let Ok(raw) = fs::read_to_string(path) else {
        return AppPreferences::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

fn save_app_preferences_core(preferences: &AppPreferences) -> Result<(), String> {
    let path = app_preferences_path()?;
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let raw = serde_json::to_string_pretty(preferences).map_err(|e| e.to_string())?;
    fs::write(path, raw).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn get_app_preferences() -> AppPreferences {
    load_app_preferences_core()
}

#[tauri::command]
pub fn set_app_preferences(preferences: AppPreferences) -> Result<AppPreferences, String> {
    save_app_preferences_core(&preferences)?;
    Ok(preferences)
}

#[tauri::command]
pub fn get_recording_config() -> RecordingConfig {
    load_recording_config()
}

#[tauri::command]
pub fn set_recording_config(config: RecordingConfig) -> Result<RecordingConfig, String> {
    save_recording_config(&config).map_err(|error| error.to_string())?;
    Ok(config)
}

#[tauri::command]
pub fn list_recordings() -> Result<Vec<RecordingInfo>, String> {
    list_recordings_core().map_err(|error| error.to_string())
}

#[tauri::command]
pub fn read_recording(id: String) -> Result<RecordingContent, String> {
    read_recording_core(&id).map_err(|error| error.to_string())
}

/// Deletion is deliberately two-step at the contract boundary. The desktop
/// must show the sensitive-data warning and then pass `confirmed: true`.
#[tauri::command]
pub fn delete_recording(id: String, confirmed: bool) -> Result<RecordingInfo, String> {
    let info = delete_recording_core(&id, confirmed).map_err(|error| error.to_string())?;
    append_operation_audit(
        "desktop_recording",
        &info.host,
        &format!("delete terminal recording {}", info.id),
        RiskLevel::Low,
        Some(0),
        0,
        Some("explicitly confirmed terminal recording deletion"),
    );
    Ok(info)
}

#[tauri::command]
pub fn get_cli_path_status() -> Result<CliPathStatus, String> {
    cli_path_status_with_message("CLI PATH status loaded.".to_string())
}

// ── B51: Cross-platform CLI install (Linux/macOS shell profile) ─────────────
// On Windows, PATH is managed via the registry (HKCU\Environment\Path).
// On Linux/macOS, we modify the user's shell profile to add/remove an
// `export PATH=...` line tagged with a sentinel comment.

#[cfg(not(windows))]
fn detect_shell_profiles() -> Vec<std::path::PathBuf> {
    use std::path::PathBuf;
    let home = std::env::var("HOME").unwrap_or_default();
    if home.is_empty() {
        return Vec::new();
    }
    let home = PathBuf::from(home);

    let mut profiles = Vec::new();

    // Bash: ~/.bashrc (Linux), ~/.bash_profile (macOS login shell)
    profiles.push(home.join(".bashrc"));
    profiles.push(home.join(".bash_profile"));

    // Zsh: ~/.zshrc (most common on macOS)
    profiles.push(home.join(".zshrc"));

    // Fish: ~/.config/fish/config.fish
    let fish_config = home.join(".config").join("fish").join("config.fish");
    profiles.push(fish_config);

    // Filter to only existing files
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

        // Check if already present
        if content.lines().any(|l| l.contains(SHELL_PROFILE_SENTINEL)) {
            continue;
        }

        let line = build_shell_profile_line(profile, dir);

        // Append the PATH export line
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

        // Remove lines containing the sentinel
        let new_content: String = content
            .lines()
            .filter(|line| !line.contains(SHELL_PROFILE_SENTINEL))
            .collect::<Vec<_>>()
            .join("\n");

        // Add trailing newline if we have content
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

#[tauri::command]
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

#[tauri::command]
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

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavSyncConfig {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub url: String,
    pub username: Option<String>,
    pub password: Option<String>,
    #[serde(default = "default_webdav_remote_path")]
    pub remote_path: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavSyncConfigView {
    pub enabled: bool,
    pub url: String,
    pub username: Option<String>,
    pub remote_path: String,
    pub password_configured: bool,
    pub sync_password_configured: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavSyncSaveRequest {
    pub enabled: bool,
    pub url: String,
    pub username: Option<String>,
    pub password: Option<String>,
    /// Write-only; kept in the encrypted credential vault, never in this config.
    pub sync_password: Option<String>,
    pub remote_path: String,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavSyncStatus {
    pub configured: bool,
    pub enabled: bool,
    pub last_action: Option<String>,
    pub last_success: Option<bool>,
    pub last_message: Option<String>,
    pub last_sync_at: Option<String>,
    pub last_uploaded_bytes: Option<u64>,
    pub last_remote_path: Option<String>,
    pub portable_digest: Option<String>,
    pub sync_state: String,
    pub sync_summary: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct WebDavSyncFile {
    path: String,
    content: String,
    bytes: u64,
}

const DESKTOP_SYNC_PASSWORD_ACCOUNT: &str = "webdav:desktop-sync-password";
// Includes automatic uploads: a restore cannot overlap a desktop upload.
static DESKTOP_SYNC_OPERATION: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavRecoveryResult {
    pub file_count: usize,
    pub local_path: Option<String>,
    pub backup_id: Option<String>,
}

fn default_webdav_remote_path() -> String {
    "agent2ssh/agent2ssh-sync.json".to_string()
}

impl Default for WebDavSyncConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            url: String::new(),
            username: None,
            password: None,
            remote_path: default_webdav_remote_path(),
        }
    }
}

impl WebDavSyncConfig {
    fn configured(&self) -> bool {
        !self.url.trim().is_empty() && !self.remote_path.trim().is_empty()
    }

    fn view(&self) -> WebDavSyncConfigView {
        WebDavSyncConfigView {
            enabled: self.enabled,
            url: self.url.clone(),
            username: self.username.clone(),
            remote_path: self.remote_path.clone(),
            password_configured: self
                .password
                .as_deref()
                .map(|value| !value.is_empty())
                .unwrap_or(false),
            sync_password_configured: crate::secrets::secret_exists(DESKTOP_SYNC_PASSWORD_ACCOUNT),
        }
    }
}

impl WebDavSyncStatus {
    fn from_config(config: &WebDavSyncConfig) -> Self {
        let (portable_digest, sync_state, sync_summary) = portable_sync_summary();
        Self {
            configured: config.configured(),
            enabled: config.enabled,
            last_action: None,
            last_success: None,
            last_message: None,
            last_sync_at: None,
            last_uploaded_bytes: None,
            last_remote_path: Some(config.remote_path.clone()),
            portable_digest,
            sync_state,
            sync_summary,
        }
    }
}

fn portable_sync_summary() -> (Option<String>, String, String) {
    match crate::webdav_sync::current_portable_config_digest() {
        Ok(current) => match crate::webdav_sync::load_local_sync_marker() {
            Ok(Some(marker)) if crate::webdav_sync::sync_marker_digest(&marker) == current => (
                Some(current),
                "in_sync".to_string(),
                "Portable configuration matches the last applied sync snapshot.".to_string(),
            ),
            Ok(Some(_)) => (
                Some(current),
                "local_ahead".to_string(),
                "Portable configuration has local changes since the last sync.".to_string(),
            ),
            Ok(None) => (
                Some(current),
                "unknown".to_string(),
                "Portable configuration has not been synchronized by the versioned sync engine."
                    .to_string(),
            ),
            Err(error) => (
                Some(current),
                "unknown".to_string(),
                format!("Portable sync metadata is unreadable: {error}"),
            ),
        },
        Err(error) => (
            None,
            "unknown".to_string(),
            format!("Portable configuration digest is unavailable: {error}"),
        ),
    }
}

fn webdav_sync_config_path() -> Result<PathBuf, String> {
    config_dir()
        .map(|dir| dir.join("webdav_sync.json"))
        .map_err(|e| e.to_string())
}

fn webdav_sync_status_path() -> Result<PathBuf, String> {
    config_dir()
        .map(|dir| dir.join("webdav_sync_status.json"))
        .map_err(|e| e.to_string())
}

fn normalize_optional_field(value: Option<String>) -> Option<String> {
    value
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

fn normalize_remote_path(value: &str) -> String {
    let trimmed = value.trim().trim_matches('/').replace('\\', "/");
    if trimmed.is_empty() {
        default_webdav_remote_path()
    } else {
        trimmed
    }
}

fn validate_remote_path(remote_path: &str) -> Result<(), String> {
    if remote_path
        .split('/')
        .any(|segment| segment == "." || segment == "..")
    {
        return Err("WebDAV remote path cannot contain . or .. segments".to_string());
    }
    Ok(())
}

fn load_webdav_sync_config_core() -> WebDavSyncConfig {
    let Ok(path) = webdav_sync_config_path() else {
        return WebDavSyncConfig::default();
    };
    let Ok(raw) = fs::read_to_string(path) else {
        return WebDavSyncConfig::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

fn save_webdav_sync_config_core(config: &WebDavSyncConfig) -> Result<(), String> {
    let _guard = lock_config_file(".webdav_sync.lock").map_err(|e| e.to_string())?;
    let path = webdav_sync_config_path()?;
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let raw = serde_json::to_string_pretty(config).map_err(|e| e.to_string())?;
    fs::write(&path, raw).map_err(|e| e.to_string())?;
    restrict_file_to_owner(&path).map_err(|e| e.to_string())
}

fn load_webdav_sync_status_core(config: &WebDavSyncConfig) -> WebDavSyncStatus {
    let Ok(path) = webdav_sync_status_path() else {
        return WebDavSyncStatus::from_config(config);
    };
    let Ok(raw) = fs::read_to_string(path) else {
        return WebDavSyncStatus::from_config(config);
    };
    let mut status: WebDavSyncStatus =
        serde_json::from_str(&raw).unwrap_or_else(|_| WebDavSyncStatus::from_config(config));
    status.configured = config.configured();
    status.enabled = config.enabled;
    status
}

fn save_webdav_sync_status_core(status: &WebDavSyncStatus) -> Result<(), String> {
    let _guard = lock_config_file(".webdav_sync_status.lock").map_err(|e| e.to_string())?;
    let path = webdav_sync_status_path()?;
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let raw = serde_json::to_string_pretty(status).map_err(|e| e.to_string())?;
    fs::write(&path, raw).map_err(|e| e.to_string())?;
    restrict_file_to_owner(&path).map_err(|e| e.to_string())
}

fn webdav_failure_status(
    config: &WebDavSyncConfig,
    action: &str,
    message: String,
) -> WebDavSyncStatus {
    let (portable_digest, sync_state, sync_summary) = portable_sync_summary();
    WebDavSyncStatus {
        configured: config.configured(),
        enabled: config.enabled,
        last_action: Some(action.to_string()),
        last_success: Some(false),
        last_message: Some(message),
        last_sync_at: Some(chrono::Utc::now().to_rfc3339()),
        last_uploaded_bytes: None,
        last_remote_path: Some(config.remote_path.clone()),
        portable_digest,
        sync_state,
        sync_summary,
    }
}

fn require_webdav_config(config: &WebDavSyncConfig, require_enabled: bool) -> Result<(), String> {
    if require_enabled && !config.enabled {
        return Err("WebDAV sync is disabled".to_string());
    }
    if config.url.trim().is_empty() {
        return Err("WebDAV URL is required".to_string());
    }
    if config.remote_path.trim().is_empty() {
        return Err("WebDAV remote path is required".to_string());
    }
    validate_remote_path(&config.remote_path)
}

fn webdav_base_url(config: &WebDavSyncConfig) -> Result<reqwest::Url, String> {
    let mut raw = config.url.trim().trim_end_matches('/').to_string();
    raw.push('/');
    reqwest::Url::parse(&raw).map_err(|e| format!("invalid WebDAV URL: {e}"))
}

fn webdav_target_url(config: &WebDavSyncConfig) -> Result<reqwest::Url, String> {
    let base = webdav_base_url(config)?;
    base.join(config.remote_path.trim_start_matches('/'))
        .map_err(|e| format!("invalid WebDAV remote path: {e}"))
}

fn webdav_parent_collections(
    config: &WebDavSyncConfig,
) -> Result<Vec<(String, reqwest::Url)>, String> {
    let base = webdav_base_url(config)?;
    let segments: Vec<&str> = config
        .remote_path
        .split('/')
        .filter(|segment| !segment.is_empty())
        .collect();
    let mut collections = Vec::new();
    if segments.len() <= 1 {
        return Ok(collections);
    }
    for index in 0..(segments.len() - 1) {
        let path = segments[..=index].join("/");
        let url = base
            .join(&format!("{path}/"))
            .map_err(|e| format!("invalid WebDAV collection path: {e}"))?;
        collections.push((path, url));
    }
    Ok(collections)
}

fn webdav_request_auth(
    request: reqwest::RequestBuilder,
    config: &WebDavSyncConfig,
) -> reqwest::RequestBuilder {
    if let Some(username) = config.username.as_deref() {
        request.basic_auth(username, config.password.clone())
    } else {
        request
    }
}

async fn ensure_webdav_collections(
    client: &reqwest::Client,
    config: &WebDavSyncConfig,
) -> Result<(), String> {
    let mkcol = reqwest::Method::from_bytes(b"MKCOL").map_err(|e| e.to_string())?;
    for (path, url) in webdav_parent_collections(config)? {
        let response = webdav_request_auth(client.request(mkcol.clone(), url.clone()), config)
            .send()
            .await
            .map_err(|e| format!("failed to create WebDAV collection {path}: {e}"))?;
        let status = response.status();
        if status.is_success() || status.as_u16() == 405 {
            continue;
        }
        return Err(format!(
            "failed to create WebDAV collection {path}: HTTP {status}"
        ));
    }
    Ok(())
}

async fn propfind_webdav_parent(
    client: &reqwest::Client,
    config: &WebDavSyncConfig,
) -> Result<(), String> {
    let propfind = reqwest::Method::from_bytes(b"PROPFIND").map_err(|e| e.to_string())?;
    let url = webdav_parent_collections(config)?
        .last()
        .map(|(_, url)| url.clone())
        .unwrap_or(webdav_base_url(config)?);
    let response = webdav_request_auth(client.request(propfind, url.clone()), config)
        .header("Depth", "0")
        .send()
        .await
        .map_err(|e| format!("WebDAV test request failed: {e}"))?;
    let status = response.status();
    if status.is_success() {
        Ok(())
    } else {
        Err(format!("WebDAV test failed: HTTP {status} at {url}"))
    }
}

fn build_webdav_sync_payload() -> Result<(Vec<u8>, usize), String> {
    let dir = config_dir().map_err(|e| e.to_string())?;
    let mut files = Vec::new();
    let limit = crate::desktop_sync::MAX_BACKUP_BYTES;
    let mut content_bytes = 0u64;
    // Single source of truth for the portable config file list: `webdav_sync::SYNCABLE_FILES`.
    for name in SYNCABLE_FILES {
        let path = dir.join(name);
        if !path.is_file() {
            continue;
        }
        let size = fs::metadata(&path).map_err(|e| e.to_string())?.len();
        if size > (limit as u64).saturating_sub(content_bytes) {
            return Err("cloud backup exceeds the 20 MiB limit".into());
        }
        content_bytes += size;
        let content = fs::read_to_string(&path)
            .map_err(|e| format!("failed to read sync file {name}: {e}"))?;
        files.push(WebDavSyncFile {
            path: (*name).to_string(),
            bytes: content.len() as u64,
            content,
        });
    }
    if files.is_empty() {
        return Err("no Agent2SSH configuration files are available to sync".to_string());
    }
    let file_count = files.len();
    let payload = serde_json::json!({
        "version": 1,
        "exportedAt": chrono::Utc::now().to_rfc3339(),
        "files": files,
    });
    let bytes = serde_json::to_vec_pretty(&payload).map_err(|e| e.to_string())?;
    if bytes.len() > limit {
        return Err("cloud backup exceeds the 20 MiB limit".into());
    }
    Ok((bytes, file_count))
}

async fn test_webdav_sync_inner(config: &WebDavSyncConfig) -> Result<WebDavSyncStatus, String> {
    require_webdav_config(config, false)?;
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(20))
        .build()
        .map_err(|e| e.to_string())?;
    ensure_webdav_collections(&client, config).await?;
    propfind_webdav_parent(&client, config).await?;
    let (portable_digest, sync_state, sync_summary) = portable_sync_summary();
    Ok(WebDavSyncStatus {
        configured: config.configured(),
        enabled: config.enabled,
        last_action: Some("test".to_string()),
        last_success: Some(true),
        last_message: Some("WebDAV connection test succeeded.".to_string()),
        last_sync_at: Some(chrono::Utc::now().to_rfc3339()),
        last_uploaded_bytes: None,
        last_remote_path: Some(config.remote_path.clone()),
        portable_digest,
        sync_state,
        sync_summary,
    })
}

async fn push_webdav_sync_inner(config: &WebDavSyncConfig) -> Result<WebDavSyncStatus, String> {
    require_webdav_config(config, true)?;
    // Resolve the vault entry before collecting files or making any request.
    // An old enabled configuration with no sync password must fail closed.
    let password = crate::secrets::get_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| {
            "Set a sync encryption password and unlock the credential vault before uploading."
                .to_string()
        })?;
    let (payload, file_count) = build_webdav_sync_payload()?;
    let payload = tokio::task::spawn_blocking(move || {
        let password = zeroize::Zeroizing::new(password);
        let plaintext = zeroize::Zeroizing::new(payload);
        crate::backup_crypto::encrypt_backup(password.as_bytes(), &plaintext)
            .map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())??;
    // Encryption adds an envelope and authentication tag. Apply the same cap
    // as download, so every uploaded backup remains recoverable by this app.
    if payload.len() > crate::desktop_sync::MAX_BACKUP_BYTES {
        return Err("cloud backup exceeds the 20 MiB limit".into());
    }
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(45))
        .build()
        .map_err(|e| e.to_string())?;
    ensure_webdav_collections(&client, config).await?;
    let target_url = webdav_target_url(config)?;
    let uploaded_bytes = payload.len() as u64;
    let response = webdav_request_auth(client.put(target_url.clone()), config)
        .header("Content-Type", "application/octet-stream")
        .body(payload)
        .send()
        .await
        .map_err(|e| format!("WebDAV upload failed: {e}"))?;
    let status = response.status();
    if !status.is_success() {
        return Err(format!(
            "WebDAV upload failed: HTTP {status} at {target_url}"
        ));
    }
    let (portable_digest, sync_state, sync_summary) = portable_sync_summary();
    Ok(WebDavSyncStatus {
        configured: config.configured(),
        enabled: config.enabled,
        last_action: Some("upload".to_string()),
        last_success: Some(true),
        last_message: Some(format!(
            "Uploaded {file_count} configuration files to WebDAV."
        )),
        last_sync_at: Some(chrono::Utc::now().to_rfc3339()),
        last_uploaded_bytes: Some(uploaded_bytes),
        last_remote_path: Some(config.remote_path.clone()),
        portable_digest,
        sync_state,
        sync_summary,
    })
}

#[tauri::command]
pub fn get_webdav_sync_config() -> WebDavSyncConfigView {
    load_webdav_sync_config_core().view()
}

#[tauri::command]
pub fn set_webdav_sync_config(
    config: WebDavSyncSaveRequest,
) -> Result<WebDavSyncConfigView, String> {
    let existing = load_webdav_sync_config_core();
    let password = match normalize_optional_field(config.password) {
        Some(password) => Some(password),
        None => existing.password,
    };
    let next = WebDavSyncConfig {
        enabled: config.enabled,
        url: config.url.trim().trim_end_matches('/').to_string(),
        username: normalize_optional_field(config.username),
        password,
        remote_path: normalize_remote_path(&config.remote_path),
    };
    if next.enabled {
        require_webdav_config(&next, false)?;
    } else {
        validate_remote_path(&next.remote_path)?;
    }
    let sync_password = config.sync_password.filter(|value| !value.is_empty());
    if next.enabled
        && sync_password.is_none()
        && !crate::secrets::secret_exists(DESKTOP_SYNC_PASSWORD_ACCOUNT)
    {
        return Err("Set a sync encryption password before enabling WebDAV sync.".to_string());
    }
    if let Some(password) = sync_password {
        let password = zeroize::Zeroizing::new(password);
        crate::secrets::store_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT, &password)
            .map_err(|e| e.to_string())?;
    }
    save_webdav_sync_config_core(&next)?;
    let mut status = load_webdav_sync_status_core(&next);
    status.configured = next.configured();
    status.enabled = next.enabled;
    if status.last_remote_path.is_none() {
        status.last_remote_path = Some(next.remote_path.clone());
    }
    let _ = save_webdav_sync_status_core(&status);
    Ok(next.view())
}

#[tauri::command]
pub fn get_webdav_sync_status() -> WebDavSyncStatus {
    let config = load_webdav_sync_config_core();
    load_webdav_sync_status_core(&config)
}

#[tauri::command]
pub async fn test_webdav_sync() -> Result<WebDavSyncStatus, String> {
    let config = load_webdav_sync_config_core();
    let status = match test_webdav_sync_inner(&config).await {
        Ok(status) => status,
        Err(err) => webdav_failure_status(&config, "test", err),
    };
    save_webdav_sync_status_core(&status)?;
    Ok(status)
}

#[tauri::command]
pub async fn push_webdav_sync() -> Result<WebDavSyncStatus, String> {
    let _operation = DESKTOP_SYNC_OPERATION.lock().await;
    let config = load_webdav_sync_config_core();
    let status = match push_webdav_sync_inner(&config).await {
        Ok(status) => status,
        Err(err) => webdav_failure_status(&config, "upload", err),
    };
    save_webdav_sync_status_core(&status)?;
    Ok(status)
}

async fn fetch_desktop_backup(
    config: &WebDavSyncConfig,
) -> Result<(Vec<u8>, crate::desktop_sync::Snapshot), String> {
    require_webdav_config(config, false)?;
    let password = zeroize::Zeroizing::new(crate::secrets::get_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT)
        .filter(|s| !s.is_empty()).ok_or("Set a sync encryption password and unlock the credential vault before downloading.")?);
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(60))
        .build()
        .map_err(|e| e.to_string())?;
    let mut response = webdav_request_auth(client.get(webdav_target_url(config)?), config)
        .send()
        .await
        .map_err(|e| format!("WebDAV download failed: {e}"))?;
    if !response.status().is_success() {
        return Err(format!(
            "WebDAV download failed: HTTP {}",
            response.status()
        ));
    }
    let limit = crate::desktop_sync::MAX_BACKUP_BYTES;
    if response.content_length().is_some_and(|n| n > limit as u64) {
        return Err("cloud backup exceeds the 20 MiB limit".into());
    }
    let mut encrypted = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|e| format!("WebDAV download interrupted: {e}"))?
    {
        if chunk.len() > limit.saturating_sub(encrypted.len()) {
            return Err("cloud backup exceeds the 20 MiB limit".into());
        }
        encrypted.extend_from_slice(&chunk);
    }
    tokio::task::spawn_blocking(move || {
        let snapshot = crate::desktop_sync::decode(&password, &encrypted)
            .map_err(|e| format!("Invalid cloud backup: {e:#}"))?;
        Ok((encrypted, snapshot))
    })
    .await
    .map_err(|e| e.to_string())?
}

async fn recover_desktop_backup(
    config: &WebDavSyncConfig,
    output: Option<PathBuf>,
) -> Result<WebDavRecoveryResult, String> {
    let (encrypted, snapshot) = fetch_desktop_backup(config).await?;
    let config_root = config_dir()
        .map_err(|e| e.to_string())?
        .canonicalize()
        .map_err(|e| e.to_string())?;
    tokio::task::spawn_blocking(move || {
        let file_count = snapshot.file_count();
        if let Some(path) = output {
            // Downloads must never overwrite live configuration or the vault.
            let parent = path
                .parent()
                .ok_or("invalid download path")?
                .canonicalize()
                .map_err(|e| e.to_string())?;
            if parent.starts_with(config_root) {
                return Err(
                    "Choose a download location outside the Agent2SSH configuration directory."
                        .into(),
                );
            }
            crate::store::write_private_bytes(&path, &encrypted).map_err(|e| e.to_string())?;
            Ok(WebDavRecoveryResult {
                file_count,
                local_path: Some(path.to_string_lossy().into_owned()),
                backup_id: None,
            })
        } else {
            let backup_id = snapshot.restore().map_err(|e| format!("{e:#}"))?;
            Ok(WebDavRecoveryResult {
                file_count,
                local_path: None,
                backup_id: Some(backup_id),
            })
        }
    })
    .await
    .map_err(|e| e.to_string())?
}

async fn desktop_recovery_action(output: Option<PathBuf>) -> Result<WebDavRecoveryResult, String> {
    let _operation = DESKTOP_SYNC_OPERATION.lock().await;
    let config = load_webdav_sync_config_core();
    let action = if output.is_some() {
        "download"
    } else {
        "restore"
    };
    let result = recover_desktop_backup(&config, output).await;
    let status = match &result {
        Ok(_) => {
            let mut status = WebDavSyncStatus::from_config(&config);
            status.last_action = Some(action.into());
            status.last_success = Some(true);
            status.last_sync_at = Some(chrono::Utc::now().to_rfc3339());
            status.last_message = Some(format!("WebDAV {action} completed."));
            status
        }
        Err(error) => webdav_failure_status(&config, action, error.clone()),
    };
    // A status-log failure must not misreport an already completed restore.
    if let Err(error) = save_webdav_sync_status_core(&status) {
        eprintln!("WebDAV status could not be saved: {error}");
    }
    result
}

#[tauri::command]
pub async fn download_webdav_sync(output_path: String) -> Result<WebDavRecoveryResult, String> {
    desktop_recovery_action(Some(PathBuf::from(output_path))).await
}

#[tauri::command]
pub async fn restore_webdav_sync() -> Result<WebDavRecoveryResult, String> {
    desktop_recovery_action(None).await
}

// ── Config snapshots (V4-3) ─────────────────────────────────────────────────
// Reuses the backup-directory mechanism `crate::webdav_sync` already builds
// for pre-sync safety nets (`create_sync_backup`, `SYNCABLE_FILES`) — this is
// a separate, independent capability from the desktop's own JSON-blob WebDAV
// sync above; a user never needs WebDAV configured to save/restore snapshots.

#[tauri::command]
pub fn list_config_snapshots_cmd() -> Result<Vec<ConfigSnapshotInfo>, String> {
    list_config_snapshots().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn create_config_snapshot(label: String) -> Result<ConfigSnapshotInfo, String> {
    let label = if label.trim().is_empty() {
        "manual".to_string()
    } else {
        label.trim().to_string()
    };
    create_named_snapshot(&label).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn restore_config_snapshot_cmd(id: String) -> Result<ConfigSnapshotInfo, String> {
    restore_config_snapshot(&id).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn delete_config_snapshot_cmd(id: String) -> Result<(), String> {
    delete_config_snapshot(&id).map_err(|e| e.to_string())
}

/// `files` is `[(relative filename, content)]`, e.g. `[("policy.toml", "...")]`.
/// Rejects anything outside `SYNCABLE_FILES`; returns the pre-apply snapshot so
/// the caller can tell the user how to undo it.
#[tauri::command]
pub fn apply_config_template_cmd(
    files: Vec<(String, String)>,
) -> Result<ConfigSnapshotInfo, String> {
    apply_config_template(&files).map_err(|e| e.to_string())
}

const TRAY_ID: &str = "agent2ssh-tray";
const TRAY_MENU_OPEN_ID: &str = "tray-open";
const TRAY_MENU_QUIT_ID: &str = "tray-quit";

fn reveal_main_window(app: &AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
    }
}

fn quit_from_tray(app: &AppHandle) {
    request_quit(app);
}

fn build_system_tray(
    app: &AppHandle,
    open_label: &str,
    quit_label: &str,
    tooltip: &str,
) -> Result<(), String> {
    let tray_menu = tauri::menu::Menu::with_items(
        app,
        &[
            &tauri::menu::MenuItemBuilder::with_id(TRAY_MENU_OPEN_ID, open_label)
                .build(app)
                .map_err(|e| e.to_string())?,
            &tauri::menu::MenuItemBuilder::with_id(TRAY_MENU_QUIT_ID, quit_label)
                .build(app)
                .map_err(|e| e.to_string())?,
        ],
    )
    .map_err(|e| e.to_string())?;

    let mut tray_builder = tauri::tray::TrayIconBuilder::with_id(TRAY_ID)
        .menu(&tray_menu)
        .tooltip(tooltip)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| {
            if event.id().as_ref() == TRAY_MENU_OPEN_ID {
                reveal_main_window(app.app_handle());
            }

            if event.id().as_ref() == TRAY_MENU_QUIT_ID {
                quit_from_tray(app.app_handle());
            }
        })
        .on_tray_icon_event(|app, event| match event {
            tauri::tray::TrayIconEvent::Click {
                button: tauri::tray::MouseButton::Left,
                ..
            } => {
                reveal_main_window(app.app_handle());
            }
            tauri::tray::TrayIconEvent::DoubleClick { .. } => {
                reveal_main_window(app.app_handle());
            }
            _ => {}
        });

    if let Some(icon) = app.default_window_icon().cloned() {
        tray_builder = tray_builder.icon(icon);
    }

    let _tray = tray_builder.build(app).map_err(|e| e.to_string())?;
    Ok(())
}

#[tauri::command]
pub fn set_tray_labels(
    app: AppHandle,
    open_label: String,
    quit_label: String,
    tooltip: Option<String>,
    quit_confirm: Option<QuitConfirmLabels>,
) {
    if let Some(labels) = quit_confirm {
        *QUIT_CONFIRM_LABELS
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(labels);
    }
    let _ = app.remove_tray_by_id(TRAY_ID);
    let _ = build_system_tray(
        &app,
        &open_label,
        &quit_label,
        tooltip.as_deref().unwrap_or("Agent2SSH"),
    );
}

// ── SSH Key management ──────────────────────────────────────────────────────

#[tauri::command]
pub fn list_keys() -> Result<Vec<SshKeyInfo>, String> {
    list_keys_core().map_err(|e| e.to_string())
}

/// The key algorithm this build recommends, so the UI can preselect it.
///
/// Resolved on this side because it is a property of the linked SSH library,
/// not of the host OS: see [`KeyAlgorithm::default_for_build`].
#[tauri::command]
pub fn default_key_algorithm() -> String {
    KeyAlgorithm::default_for_build().as_str().to_string()
}

/// Generate a key pair. `algorithm` is `"ed25519"` or `"rsa"`; `None` uses the
/// algorithm this build can actually authenticate with.
#[tauri::command]
pub fn generate_key(
    name: String,
    comment: Option<String>,
    algorithm: Option<String>,
) -> Result<SshKeyInfo, String> {
    let algorithm = match algorithm.as_deref() {
        None => KeyAlgorithm::default_for_build(),
        Some(requested) => KeyAlgorithm::from_name(requested).ok_or_else(|| {
            format!("unknown key algorithm '{requested}': expected 'ed25519' or 'rsa'")
        })?,
    };

    generate_key_core_with(&name, comment.as_deref(), algorithm).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn import_key(source_path: String, name: Option<String>) -> Result<SshKeyInfo, String> {
    import_key_core(&source_path, name.as_deref()).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn delete_key(name: String) -> Result<(), String> {
    delete_key_core(&name).map_err(|e| e.to_string())
}

// ── Embedded SSH connection retention ───────────────────────────────────────

#[tauri::command]
pub async fn connection_status() -> Result<Vec<ConnectionStatus>, String> {
    Ok(list_active_connections().await)
}

/// K10: read the opt-in telemetry setting (off by default, local-only).
#[tauri::command]
pub async fn get_telemetry_enabled() -> Result<bool, String> {
    Ok(crate::telemetry::telemetry_enabled())
}

/// K10: toggle the opt-in telemetry setting.
#[tauri::command]
pub async fn set_telemetry_enabled(enabled: bool) -> Result<(), String> {
    crate::telemetry::save_telemetry_config(enabled).map_err(|e| e.to_string())
}

/// K1: state of the app-managed credential store for the desktop unlock flow.
#[derive(Serialize)]
pub struct SecretsStatus {
    /// A master password has been set (the encrypted store exists).
    pub initialized: bool,
    /// The store is unlocked in this process.
    pub unlocked: bool,
}

/// K1: report whether the credential store is initialized/unlocked, so the
/// desktop knows whether to show an unlock dialog, a "set master password"
/// prompt, or nothing.
#[tauri::command]
pub async fn secrets_status() -> Result<SecretsStatus, String> {
    Ok(SecretsStatus {
        initialized: crate::secrets::is_initialized(),
        unlocked: crate::secrets::is_unlocked(),
    })
}

/// K1: unlock the credential store (or initialize it with `password` if no master
/// password has been set yet), then migrate any leftover plaintext into it.
#[tauri::command]
pub async fn secrets_unlock(app: AppHandle, password: String) -> Result<(), String> {
    crate::secrets::unlock_or_init(&password).map_err(|e| e.to_string())?;
    // Now that we have a key, encrypt any plaintext passwords still on disk.
    if let Err(e) = crate::store::migrate_plaintext_secrets() {
        eprintln!("warning: secret migration after unlock failed: {e}");
    }
    // The daemon is a separate process: if it was spawned before this unlock
    // (or at app startup, before any master password existed), it holds no key
    // and its terminal sessions fail with an unresolved secret reference even
    // though the host page shows credentials fine. Restart it so the spawn
    // path hands it the now-retained master password. Best-effort — a restart
    // failure must not undo the unlock.
    let _ = daemon_restart(app);
    Ok(())
}

/// K1: change the master password (re-encrypt the store under a new key).
/// Requires the store to be unlocked.
#[tauri::command]
pub async fn secrets_change_password(new_password: String) -> Result<(), String> {
    crate::secrets::change_master_password(&new_password).map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn ssh_connect(host: String) -> Result<(), String> {
    let source = source_from_transport();
    let risk = authorize_desktop_operation(&host, "connect", false, &source).await?;
    let started = Instant::now();
    match connect_host(&host).await {
        Ok(()) => {
            append_operation_audit(
                &source,
                &host,
                "connect",
                risk,
                Some(0),
                started.elapsed().as_millis(),
                None,
            );
            Ok(())
        }
        Err(e) => {
            let message = e.to_string();
            append_operation_audit(
                &source,
                &host,
                "connect",
                risk,
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(message)
        }
    }
}

#[tauri::command]
pub async fn ssh_disconnect(host: String) -> Result<(), String> {
    let source = source_from_transport();
    let risk = authorize_desktop_operation(&host, "disconnect", false, &source).await?;
    let started = Instant::now();
    match disconnect_host(&host).await {
        Ok(()) => {
            append_operation_audit(
                &source,
                &host,
                "disconnect",
                risk,
                Some(0),
                started.elapsed().as_millis(),
                None,
            );
            Ok(())
        }
        Err(e) => {
            let message = e.to_string();
            append_operation_audit(
                &source,
                &host,
                "disconnect",
                risk,
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(message)
        }
    }
}

// ── Playbooks ────────────────────────────────────────────────────────────────

#[tauri::command]
pub fn get_host_fingerprint_status(host: String) -> Result<HostFingerprintStatus, String> {
    get_host_fingerprint_status_core(&host, 30).map_err(|e| e.to_string())
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrustHostFingerprintRequest {
    pub host: String,
    pub expected_fingerprint_sha256: Option<String>,
    pub host_key_algorithm: String,
    pub fingerprint_sha256: String,
}

#[tauri::command]
pub fn trust_host_fingerprint(request: TrustHostFingerprintRequest) -> Result<(), String> {
    trust_host_fingerprint_core(
        &request.host,
        request.expected_fingerprint_sha256.as_deref(),
        &request.host_key_algorithm,
        &request.fingerprint_sha256,
        30,
    )
    .map_err(|e| e.to_string())
}

/// G13: Import trust from the system OpenSSH `~/.ssh/known_hosts`.
#[tauri::command]
pub fn import_known_hosts(path: Option<String>) -> Result<KnownHostImportSummary, String> {
    import_known_hosts_from_ssh(path.as_deref()).map_err(|e| e.to_string())
}

/// The other half of G13: drop a host's keys from the system OpenSSH
/// `~/.ssh/known_hosts`, i.e. `ssh-keygen -R`. Rewrites the file in place and
/// leaves a `.bak` behind; returns how many entries were removed (0 when the
/// host was not present).
#[tauri::command]
pub fn forget_system_known_host(host_name: String, port: Option<u16>) -> Result<usize, String> {
    remove_system_known_host(&host_name, port.unwrap_or(22)).map_err(|e| e.to_string())
}

/// A22: read the SSH algorithm preferences in effect.
///
/// `AlgoPrefsState` lives in `ssh_algo` rather than here, because the CLI and the
/// daemon return the same three fields and this module is compiled out of both of
/// them.
#[tauri::command]
pub fn get_algo_prefs() -> Result<AlgoPrefsState, String> {
    Ok(AlgoPrefsState::snapshot())
}

/// A22: persist SSH algorithm preferences.
///
/// Validation happens in `ssh_algo::save_algo_prefs`; it has to, because
/// `apply_algo_prefs` is fail-closed and an unknown name would break every
/// connection rather than just this one.
#[tauri::command]
pub fn set_algo_prefs(prefs: SshAlgoPrefs) -> Result<(), String> {
    save_algo_prefs(&prefs).map_err(|e| e.to_string())
}

/// A22: drop `ssh_algos.json` and fall back to the built-in safe defaults.
#[tauri::command]
pub fn clear_algo_prefs() -> Result<(), String> {
    reset_algo_prefs().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn list_playbooks() -> Result<Vec<Playbook>, String> {
    list_playbooks_core().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn save_playbook(playbook: Playbook) -> Result<Playbook, String> {
    save_playbook_core(playbook).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn delete_playbook(name: String) -> Result<bool, String> {
    delete_playbook_core(&name).map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn run_playbook(
    playbook: String,
    host: String,
    force: bool,
) -> Result<PlaybookRunResult, String> {
    let source = source_from_transport();
    let params = HashMap::new();
    let approved_steps =
        authorize_desktop_playbook_run(&playbook, &host, force, &params, &source).await?;
    run_playbook_core_with_source_and_approved_steps(
        &playbook,
        &host,
        force,
        None,
        None,
        None,
        Some(source),
        &approved_steps,
    )
    .await
    .map_err(|e| e.to_string())
}

// ── Webhook config ───────────────────────────────────────────────────────────

#[tauri::command]
pub fn get_webhook_config() -> Result<WebhookConfig, String> {
    Ok(load_webhook_config().unwrap_or_default())
}

#[tauri::command]
pub fn set_webhook_config(config: WebhookConfig) -> Result<(), String> {
    save_webhook_config(&config).map_err(|e| e.to_string())
}

// ── Audit rotation ───────────────────────────────────────────────────────────

/// Rotate the audit log if it exceeds 10 MB.
#[tauri::command]
pub fn rotate_audit() -> Result<(), String> {
    crate::store::rotate_audit_core().map_err(|e| e.to_string())
}

// ── Team Config Export/Import ────────────────────────────────────────────────

#[tauri::command]
pub fn export_team_config_cmd() -> Result<TeamConfigExport, String> {
    export_team_config().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn import_team_config_cmd(config: TeamConfigExport) -> Result<ImportResult, String> {
    import_team_config(&config).map_err(|e| e.to_string())
}

// ── B58: Wayland Compatibility ───────────────────────────────────────────────
// WebKitGTK (used by Tauri on Linux) has rendering issues on some Wayland
// compositors (NVIDIA/wlroots/Hyprland). These patches are applied before
// the Tauri builder runs and can be opted out via AGENT2SSH_DISABLE_WAYLAND_COMPAT.

#[cfg(target_os = "linux")]
fn apply_wayland_compat() {
    let session_type = std::env::var("XDG_SESSION_TYPE").ok();
    let decision = crate::wayland::decide_wayland_compat(
        std::env::var_os("AGENT2SSH_DISABLE_WAYLAND_COMPAT").is_some(),
        std::env::var_os("WAYLAND_DISPLAY").is_some(),
        session_type.as_deref(),
        std::env::var_os("WEBKIT_DISABLE_DMABUF_RENDERER").is_some(),
        std::env::var_os("AGENT2SSH_KEEP_GBM_BACKEND").is_some(),
    );
    if !decision.apply {
        return;
    }

    // 1. Disable DMABUF renderer — crashes on NVIDIA/wlroots before window creation.
    if decision.disable_dmabuf_renderer {
        std::env::set_var("WEBKIT_DISABLE_DMABUF_RENDERER", "1");
    }

    // 2. Remove GBM_BACKEND — NVIDIA GBM causes "Failed to create GBM buffer"
    //    on Hyprland. Allow users to keep it via AGENT2SSH_KEEP_GBM_BACKEND.
    if decision.remove_gbm_backend {
        std::env::remove_var("GBM_BACKEND");
    }

    let _ = crate::diagnostics::append_diagnostic_log(
        "info",
        "wayland_compat",
        "applied wayland compatibility patches",
        None,
    );
}

#[cfg(not(target_os = "linux"))]
fn apply_wayland_compat() {}

// ── Command snippets ────────────────────────────────────────────────────────

#[tauri::command]
pub fn list_snippets_command() -> Result<Vec<Snippet>, String> {
    load_snippets().map_err(|error| format!("failed to load snippets: {error}"))
}

/// Workspace-wide approval posture for agent surfaces (daemon / MCP / CLI).
/// The desktop never consults it — a human click is its own approval.
#[tauri::command]
pub fn get_approval_mode_command() -> Result<String, String> {
    Ok(crate::approval::load_approval_posture()
        .as_str()
        .to_string())
}

/// The built-in local environments plus the custom ones from
/// `environments.toml` — the `local:<id>` targets exec can address.
#[tauri::command]
pub fn list_local_environments_command(
) -> Result<Vec<crate::local_environments::LocalEnvironmentInfo>, String> {
    Ok(crate::local_environments::list_environments())
}

/// Erase the whole audit trail (audit.jsonl + rotated siblings). An explicit,
/// UI-confirmed operator action — the audit log is otherwise append-only.
#[tauri::command]
pub fn clear_audit_command() -> Result<(), String> {
    crate::store::clear_audit().map_err(|e| e.to_string())
}

#[tauri::command]
pub fn set_approval_mode_command(mode: String) -> Result<String, String> {
    let parsed = crate::approval::ApprovalPosture::parse(&mode)
        .ok_or_else(|| format!("unknown approval mode '{mode}'"))?;
    crate::approval::save_approval_posture(parsed).map_err(|e| e.to_string())?;
    Ok(parsed.as_str().to_string())
}

#[tauri::command]
pub fn save_snippet_command(snippet: Snippet) -> Result<Vec<Snippet>, String> {
    add_snippet(
        &snippet.name,
        &snippet.command,
        snippet.description.as_deref(),
    )
    .map_err(|error| format!("failed to save snippet: {error}"))
}

#[tauri::command]
pub fn delete_snippet_command(name: String) -> Result<bool, String> {
    remove_snippet(&name).map_err(|error| format!("failed to delete snippet: {error}"))
}

// ── Bootstrap ────────────────────────────────────────────────────────────────

pub fn run_tauri() {
    crate::diagnostics::install_panic_hook("tauri");
    // B58: Apply Wayland compatibility patches on Linux before Tauri builder.
    apply_wayland_compat();
    // K1: auto-unlock from the OS-wrapped vault key (DPAPI/Keychain/libsecret)
    // so the store is open before any surface asks a credential of it, then
    // migrate any legacy plaintext passwords into the store (no-op once clean).
    if !crate::secrets::try_auto_unlock() {
        eprintln!("note: credential store stays locked until the master password is entered");
    }
    if let Err(e) = crate::store::migrate_plaintext_secrets() {
        eprintln!("warning: secret migration skipped: {e}");
    }
    // Install the transport identity in the setup hook below. `Host::is_desktop()`
    // is `matches!(self, Host::Tauri(..))` — a test on the value, *not* a test on
    // whether the `tauri` feature is compiled — so leaving the global Host at its
    // `Host::Cli` default made every transport-aware read lie: `diagnostics`
    // reported `"transport": "cli"` and `"is_desktop": false` inside the desktop
    // app. The daemon does the equivalent with `Host::Headless` at its own startup.
    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            reveal_main_window(app);
        }))
        .plugin(tauri_plugin_shell::init())
        .plugin(tauri_plugin_dialog::init())
        // K3: in-app updater (signature-verified). Endpoints + pubkey come from
        // tauri.conf.json; the JS `@tauri-apps/plugin-updater` API drives the
        // check/download/install flow from Settings.
        .plugin(tauri_plugin_updater::Builder::new().build())
        .setup(|app| {
            // Announce the transport once, here. `Host::emit` reads the AppHandle
            // this stores, and `transport_name()` / `is_desktop()` read the
            // variant, so both the diagnostics report and any future
            // transport-aware branch resolve to "desktop" instead of "cli".
            let _ = crate::app_state::set_host(crate::app_state::Host::Tauri(app.handle().clone()));
            build_system_tray(app.handle(), "Open", "Quit", "Agent2SSH")?;
            Ok(())
        })
        .on_window_event(|app, event| {
            if let WindowEvent::CloseRequested { api, .. } = event {
                match load_app_preferences_core().close_window_action {
                    CloseWindowAction::MinimizeToTray => {
                        api.prevent_close();
                        if let Some(window) = app.get_webview_window("main") {
                            let _ = window.hide();
                        }
                    }
                    CloseWindowAction::QuitApplication => {
                        // Held open until the confirmation settles: closing now
                        // and asking afterwards would leave nothing to cancel.
                        api.prevent_close();
                        request_quit(app.app_handle());
                    }
                }
            }
        })
        .invoke_handler(tauri::generate_handler![
            // Host management
            list_hosts,
            add_host,
            update_host,
            remove_host,
            list_host_groups,
            save_host_group,
            delete_host_group,
            list_proxies,
            save_proxy,
            delete_proxy,
            import_ssh_config,
            netcatty_import,
            get_webdav_sync_config,
            set_webdav_sync_config,
            get_webdav_sync_status,
            test_webdav_sync,
            push_webdav_sync,
            download_webdav_sync,
            restore_webdav_sync,
            list_config_snapshots_cmd,
            create_config_snapshot,
            restore_config_snapshot_cmd,
            delete_config_snapshot_cmd,
            apply_config_template_cmd,
            // Command snippets
            list_snippets_command,
            save_snippet_command,
            delete_snippet_command,
            // Approval posture (agent surfaces)
            get_approval_mode_command,
            set_approval_mode_command,
            // Local environments (local:<id> targets)
            list_local_environments_command,
            // Audit
            clear_audit_command,
            // Execution
            classify_command_risk,
            classify_command_risk_for_host,
            exec_ssh,
            exec_local,
            exec_multi,
            ping_hosts,
            // SFTP
            sftp_upload,
            sftp_download,
            sftp_cancel,
            sftp_exchange,
            sftp_ls,
            sftp_read_dir,
            sftp_stat,
            sftp_mkdir,
            sftp_rename,
            sftp_remove_file,
            sftp_remove_dir,
            sftp_remove_dir_all,
            sftp_read_text,
            local_ls,
            local_walk,
            local_mkdir,
            local_read_text,
            sftp_walk,
            // Sessions
            session_open,
            session_write,
            session_read,
            session_close,
            session_list,
            // Port forwarding
            forward_add,
            forward_list,
            forward_stats,
            forward_remove,
            forward_stop,
            forward_start,
            // Audit
            list_audit,
            // Daemon helpers
            get_daemon_token,
            list_daemons,
            daemon_status,
            daemon_start,
            daemon_stop,
            daemon_stop_unbound_graceful,
            daemon_supports_unbound_graceful,
            daemon_restart,
            quit_app,
            get_app_preferences,
            set_app_preferences,
            get_recording_config,
            set_recording_config,
            list_recordings,
            read_recording,
            delete_recording,
            get_cli_path_status,
            install_cli_to_path,
            remove_cli_from_path,
            set_tray_labels,
            mcp_agent_config::list_mcp_agent_configs,
            mcp_agent_config::configure_mcp_agent,
            mcp_agent_config::uninstall_mcp_agent,
            mcp_agent_config::agent_skill_status,
            mcp_agent_config::install_agent_skill,
            mcp_agent_config::uninstall_agent_skill,
            mcp_agent_config::list_skill_harnesses,
            mcp_agent_config::install_skill_harness,
            mcp_agent_config::uninstall_skill_harness,
            // Diagnostics
            list_diagnostic_logs,
            write_diagnostic_log,
            clear_diagnostic_logs,
            export_diagnostic_bundle,
            generate_system_report,
            passphrase_cache_set,
            passphrase_cache_evict,
            passphrase_cache_clear,
            // B24: Terminal Highlight
            list_highlights,
            add_highlight,
            remove_highlight,
            update_highlight,
            reset_highlights,
            // A24: Editable redaction rules
            list_redact_rules,
            add_redact_rule,
            update_redact_rule,
            remove_redact_rule,
            reset_redact_rules,
            // B33: Container Discovery
            discover_containers,
            container_runtimes,
            containers_start_service,
            launch_container_target,
            // Font + Shell enumeration
            list_fonts,
            list_shells,
            default_shell,
            // G4: Copy-block redaction
            redact_for_clipboard,
            // SSH Keys
            list_keys,
            default_key_algorithm,
            generate_key,
            import_key,
            delete_key,
            // Embedded SSH connection retention
            connection_status,
            ssh_connect,
            ssh_disconnect,
            // Opt-in telemetry (K10)
            get_telemetry_enabled,
            set_telemetry_enabled,
            // App-managed credential store (K1)
            secrets_status,
            secrets_unlock,
            secrets_change_password,
            get_host_fingerprint_status,
            trust_host_fingerprint,
            import_known_hosts,
            forget_system_known_host,
            get_algo_prefs,
            set_algo_prefs,
            clear_algo_prefs,
            // Playbooks
            list_playbooks,
            save_playbook,
            delete_playbook,
            run_playbook,
            // Webhook config
            get_webhook_config,
            set_webhook_config,
            // Team config export/import
            export_team_config_cmd,
            import_team_config_cmd,
            // Audit rotation
            rotate_audit,
        ])
        .build(tauri::generate_context!())
        .expect("error while building tauri application")
        .run(|app, event| match event {
            // An exit nobody on our side asked for — Cmd+Q, the last window
            // going away — takes the same confirm-then-stop route as the tray's
            // Quit. `finish_quit` exits with an explicit code, which is what lets
            // it through here instead of being intercepted again.
            RunEvent::ExitRequested { api, code, .. } if code.is_none() => {
                api.prevent_exit();
                request_quit(app);
            }
            // Backstop for exits that never asked first (an updater restart).
            // macOS deliberately does not send an unbound stop request here.
            RunEvent::Exit => stop_owned_daemon(),
            _ => {}
        });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn activity(
        pty: usize,
        resident: usize,
        forwards: usize,
        approvals: usize,
    ) -> crate::daemon_activity::DaemonActivity {
        crate::daemon_activity::DaemonActivity {
            pty_sessions: pty,
            resident_sessions: resident,
            forwards,
            pending_approvals: approvals,
        }
    }

    /// A daemon this app started but whose executable name is not on the
    /// allowlist (a renamed or copied binary) used to make the exit path
    /// return silently: the name check failed first, so neither the stop nor
    /// any log line happened. The exit path now decides by ownership and
    /// records what it found — the stop itself still refuses by name, which is
    /// exactly the reason that has to be visible.
    #[cfg(not(target_os = "macos"))]
    #[test]
    #[serial_test::serial]
    fn quitting_a_renamed_daemon_logs_why_it_survived() {
        let config = crate::store::TestConfigDir::new("quit-renamed-daemon");
        let pid = std::process::id();
        std::fs::write(config.path().join("daemon.pid"), pid.to_string())
            .expect("write the PID record");
        crate::daemon_control::mark_daemon_owned(pid).expect("record ownership of this process");

        stop_owned_daemon();

        let log = std::fs::read_to_string(config.path().join("app.log")).unwrap_or_default();
        assert!(
            log.contains("quit could not stop the daemon"),
            "the exit path must say why the daemon survived: {log}"
        );
    }

    #[test]
    fn an_idle_daemon_needs_no_quit_confirmation() {
        assert_eq!(
            quit_confirm_message(&activity(0, 0, 0, 0), &QuitConfirmLabels::default()),
            None
        );
    }

    #[test]
    fn the_confirmation_lists_only_what_would_end() {
        let message =
            quit_confirm_message(&activity(2, 0, 1, 0), &QuitConfirmLabels::default()).unwrap();
        assert_eq!(
            message,
            "Quitting may stop the background service and end: Terminal sessions: 2, Port forwards: 1."
        );
    }

    #[test]
    fn the_confirmation_uses_the_wording_the_frontend_supplied() {
        let labels = QuitConfirmLabels {
            body: "将结束：{items}".into(),
            pending_approvals: "待审批：{n}".into(),
            ..QuitConfirmLabels::default()
        };
        assert_eq!(
            quit_confirm_message(&activity(0, 0, 0, 3), &labels).unwrap(),
            "将结束：待审批：3"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_quit_warns_on_daemon_evidence_without_assuming_activity_or_ownership() {
        let labels = QuitConfirmLabels::default();
        assert!(macos_quit_confirmation(true, &labels)
            .unwrap()
            .contains("could not be determined"));
        assert!(macos_quit_confirmation(false, &labels).is_none());
    }

    #[test]
    fn the_frontend_label_payload_deserializes_in_camel_case() {
        let labels: QuitConfirmLabels = serde_json::from_str(
            r#"{"title":"t","body":"b {items}","quit":"q","cancel":"c","ptySessions":"p {n}",
                "residentSessions":"r {n}","forwards":"f {n}","pendingApprovals":"a {n}"}"#,
        )
        .expect("the shape src/api.ts sends");
        assert_eq!(labels.pty_sessions, "p {n}");
        assert_eq!(labels.pending_approvals, "a {n}");
        assert_eq!(
            labels.unknown_message,
            "Daemon activity could not be determined. Quitting may stop the daemon and interrupt active work."
        );
    }

    #[tokio::test]
    #[serial_test::serial(desktop_webdav)]
    async fn cloud_download_preserves_ciphertext_checks_auth_and_rejects_bad_responses() {
        use axum::{
            body::Body,
            http::{HeaderMap, Response, StatusCode},
            routing::get,
            Router,
        };
        use std::sync::{
            atomic::{AtomicU8, Ordering},
            Arc,
        };
        let _config = crate::store::TestConfigDir::new("desktop-cloud-download");
        let live = config_dir().unwrap().join("policy.toml");
        fs::write(&live, "mode = 'local'").unwrap();
        let plain = br#"{"version":1,"exportedAt":"2026-10-23T00:00:00Z","files":[{"path":"policy.toml","content":"x=1","bytes":3}]}"#;
        let encrypted =
            Arc::new(crate::backup_crypto::encrypt_backup(b"test-cloud-password", plain).unwrap());
        let mode = Arc::new(AtomicU8::new(0));
        let app_mode = mode.clone();
        let blob = encrypted.clone();
        let app = Router::new().route(
            "/dav/cloud.a2s",
            get(move |headers: HeaderMap| {
                let mode = app_mode.clone();
                let blob = blob.clone();
                async move {
                    assert_eq!(headers["authorization"], "Basic dXNlcjpwYXNz");
                    match mode.load(Ordering::SeqCst) {
                        1 => Response::builder()
                            .status(StatusCode::NOT_FOUND)
                            .body(Body::empty())
                            .unwrap(),
                        2 => Response::new(Body::from(blob[..blob.len() / 2].to_vec())),
                        3 => Response::builder()
                            .header("content-length", crate::desktop_sync::MAX_BACKUP_BYTES + 1)
                            .body(Body::from(vec![
                                0u8;
                                crate::desktop_sync::MAX_BACKUP_BYTES + 1
                            ]))
                            .unwrap(),
                        _ => Response::new(Body::from(blob.to_vec())),
                    }
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let config = WebDavSyncConfig {
            enabled: false,
            url: format!("http://{}/dav", listener.local_addr().unwrap()),
            username: Some("user".into()),
            password: Some("pass".into()),
            remote_path: "cloud.a2s".into(),
        };
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        crate::secrets::store_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT, "test-cloud-password").unwrap();
        let output_dir = tempfile::tempdir().unwrap();
        let output = output_dir.path().join("download.a2s");
        let result = recover_desktop_backup(&config, Some(output.clone()))
            .await
            .unwrap();
        assert_eq!(result.file_count, 1);
        assert_eq!(fs::read(&output).unwrap(), *encrypted);
        assert_eq!(fs::read_to_string(&live).unwrap(), "mode = 'local'");
        assert!(recover_desktop_backup(&config, Some(live.clone()))
            .await
            .unwrap_err()
            .contains("outside"));
        for (value, reason) in [(1, "404"), (2, "Invalid cloud backup"), (3, "20 MiB")] {
            mode.store(value, Ordering::SeqCst);
            let error = recover_desktop_backup(&config, Some(output.clone()))
                .await
                .unwrap_err();
            assert!(error.contains(reason), "{error}");
            assert_eq!(fs::read(&output).unwrap(), *encrypted);
            assert_eq!(fs::read_to_string(&live).unwrap(), "mode = 'local'");
        }
        mode.store(0, Ordering::SeqCst);
        // A server without Content-Length must be bounded while streaming too.
        let chunks = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let chunk_config = WebDavSyncConfig {
            url: format!("http://{}", chunks.local_addr().unwrap()),
            ..config.clone()
        };
        let chunk_server = tokio::spawn(async move {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let (mut stream, _) = chunks.accept().await.unwrap();
            let mut request = [0; 4096];
            let _ = stream.read(&mut request).await;
            stream
                .write_all(
                    b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",
                )
                .await
                .unwrap();
            let block = vec![0u8; 1024 * 1024];
            for _ in 0..21 {
                if stream.write_all(b"100000\r\n").await.is_err() {
                    return;
                }
                if stream.write_all(&block).await.is_err() {
                    return;
                }
                if stream.write_all(b"\r\n").await.is_err() {
                    return;
                }
            }
            let _ = stream.write_all(b"0\r\n\r\n").await;
        });
        assert!(fetch_desktop_backup(&chunk_config)
            .await
            .err()
            .unwrap()
            .contains("20 MiB"));
        chunk_server.abort();
        crate::secrets::store_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT, "wrong").unwrap();
        assert!(fetch_desktop_backup(&config)
            .await
            .err()
            .unwrap()
            .contains("wrong password"));
        let _ = crate::secrets::delete_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT);
        assert!(fetch_desktop_backup(&config)
            .await
            .err()
            .unwrap()
            .contains("unlock"));
        server.abort();
    }

    #[tokio::test]
    #[serial_test::serial(desktop_webdav)]
    async fn desktop_webdav_requires_encryption_and_excludes_private_files() {
        use axum::{
            body::Bytes,
            http::{HeaderMap, Method, StatusCode},
            routing::any,
            Router,
        };
        use std::sync::{Arc, Mutex as StdMutex};

        let _config = crate::store::TestConfigDir::new("desktop-webdav-encrypted");
        let _ = crate::secrets::delete_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT);
        let dir = config_dir().unwrap();
        fs::create_dir_all(dir.join("keys")).unwrap();
        fs::write(
            dir.join("keys/private-test-key"),
            "FAKE_PRIVATE_KEY_DO_NOT_UPLOAD",
        )
        .unwrap();
        fs::write(dir.join("known_hosts.json"), "LOCAL_TRUST_DO_NOT_UPLOAD").unwrap();
        fs::write(dir.join("secrets.enc"), "VAULT_DO_NOT_UPLOAD").unwrap();
        fs::write(
            dir.join("hosts.json"),
            r#"{"marker":"HOST_CREDENTIAL_MARKER"}"#,
        )
        .unwrap();

        let upload = Arc::new(StdMutex::new(None));
        let requests = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let captured = upload.clone();
        let count = requests.clone();
        let app = Router::new().fallback(any(
            move |method: Method, headers: HeaderMap, body: Bytes| {
                let captured = captured.clone();
                let count = count.clone();
                async move {
                    count.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    if method == Method::PUT {
                        assert_eq!(headers["content-type"], "application/octet-stream");
                        *captured.lock().unwrap() = Some(body.to_vec());
                    }
                    StatusCode::CREATED
                }
            },
        ));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let config = WebDavSyncConfig {
            enabled: true,
            url: url.clone(),
            ..Default::default()
        };
        let error = push_webdav_sync_inner(&config).await.unwrap_err();
        assert!(error.contains("sync encryption password"), "{error}");
        assert_eq!(requests.load(std::sync::atomic::Ordering::SeqCst), 0);

        let password = "test-sync-password-kept-in-vault";
        let view = set_webdav_sync_config(WebDavSyncSaveRequest {
            enabled: true,
            url,
            username: None,
            password: None,
            sync_password: Some(password.into()),
            remote_path: config.remote_path.clone(),
        })
        .unwrap();
        assert!(view.sync_password_configured);
        assert!(!serde_json::to_string(&view).unwrap().contains(password));
        assert!(!fs::read_to_string(webdav_sync_config_path().unwrap())
            .unwrap()
            .contains(password));
        assert_eq!(
            crate::secrets::get_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT).as_deref(),
            Some(password)
        );

        let status = push_webdav_sync_inner(&config).await.unwrap();
        assert_eq!(status.last_success, Some(true));
        let payload = upload
            .lock()
            .unwrap()
            .take()
            .expect("an actual PUT request");
        assert!(crate::backup_crypto::is_encrypted_backup(&payload));
        assert!(!payload
            .windows(b"HOST_CREDENTIAL_MARKER".len())
            .any(|w| w == b"HOST_CREDENTIAL_MARKER"));
        let plaintext =
            crate::backup_crypto::decrypt_backup(password.as_bytes(), &payload).unwrap();
        let value: serde_json::Value = serde_json::from_slice(&plaintext).unwrap();
        let files = value["files"].as_array().unwrap();
        assert_eq!(files.len(), 1);
        assert_eq!(files[0]["path"], "hosts.json");
        assert!(files[0]["content"]
            .as_str()
            .unwrap()
            .contains("HOST_CREDENTIAL_MARKER"));
        for marker in [
            "FAKE_PRIVATE_KEY_DO_NOT_UPLOAD",
            "LOCAL_TRUST_DO_NOT_UPLOAD",
            "VAULT_DO_NOT_UPLOAD",
        ] {
            assert!(!String::from_utf8_lossy(&plaintext).contains(marker));
        }
        let requests_before = requests.load(std::sync::atomic::Ordering::SeqCst);
        fs::OpenOptions::new()
            .write(true)
            .truncate(true)
            .open(dir.join("hosts.json"))
            .unwrap()
            .set_len(crate::desktop_sync::MAX_BACKUP_BYTES as u64 + 1)
            .unwrap();
        assert!(push_webdav_sync_inner(&config)
            .await
            .unwrap_err()
            .contains("20 MiB"));
        assert_eq!(
            requests.load(std::sync::atomic::Ordering::SeqCst),
            requests_before,
            "oversized uploads must fail before contacting WebDAV"
        );
        let _ = crate::secrets::delete_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT);
        server.abort();
    }

    #[tokio::test]
    async fn directory_delete_requests_daemon_authorization_without_bypassing_approval() {
        use axum::{
            http::{HeaderMap, StatusCode},
            routing::post,
            Json, Router,
        };
        let app = Router::new().route(
            "/sftp/rm-rf/authorize",
            post(
                |headers: HeaderMap, Json(body): Json<serde_json::Value>| async move {
                    assert_eq!(headers["authorization"], "Bearer desktop-test-token");
                    assert_eq!(
                        body,
                        serde_json::json!({
                            "host": "server", "path": "/some  directory", "timeout_secs": 75
                        })
                    );
                    (
                        StatusCode::FORBIDDEN,
                        Json(serde_json::json!({ "error": "approval rejected" })),
                    )
                },
            ),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let error = authorize_directory_through_daemon(
            &url,
            "desktop-test-token",
            "server",
            "/some  directory",
            Some(75),
        )
        .await
        .unwrap_err();
        assert!(error.contains("403"), "{error}");
        assert!(error.contains("approval rejected"), "{error}");
        server.abort();
    }

    #[tokio::test]
    async fn directory_delete_requires_explicit_authorization_for_the_exact_target() {
        use axum::{routing::post, Json, Router};
        for (receipt, accepted) in [
            (
                serde_json::json!({"authorized": true, "host": "server", "path": "/some  directory"}),
                true,
            ),
            (
                serde_json::json!({"authorized": false, "host": "server", "path": "/some  directory"}),
                false,
            ),
            (
                serde_json::json!({"authorized": true, "host": "other", "path": "/some  directory"}),
                false,
            ),
            (
                serde_json::json!({"authorized": true, "host": "server", "path": "/some directory"}),
                false,
            ),
            (serde_json::json!({"exit_code": 0}), false),
        ] {
            let app = Router::new().route(
                "/sftp/rm-rf/authorize",
                post(move || async move { Json(receipt) }),
            );
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let url = format!("http://{}", listener.local_addr().unwrap());
            let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
            let result = authorize_directory_through_daemon(
                &url,
                "desktop-test-token",
                "server",
                "/some  directory",
                Some(75),
            )
            .await;
            server.abort();
            assert_eq!(result.is_ok(), accepted, "{result:?}");
        }
    }

    #[tokio::test]
    async fn structured_sftp_listing_does_not_stop_for_an_agent_approval_policy() {
        let _config = crate::store::TestConfigDir::new("desktop-sftp-list-authorization");
        crate::approval::save_approval_policies(&[crate::approval::ApprovalPolicy {
            name: "approve directory reads".into(),
            hosts: vec!["listing-test".into()],
            tags: vec![],
            min_risk: None,
            command_pattern: Some("sftp ls *".into()),
            requires_approval: true,
            ttl_secs: Some(60),
        }])
        .unwrap();

        // The click is the human decision (eeec4b3): a policy that stops an
        // agent-facing surface for a card must not stop the desktop, because
        // there is no desktop approval handler to answer it. The call therefore
        // passes authorization and fails later, in host resolution — and the
        // error saying so is what proves authorization did not reject it.
        //
        // This host deliberately has no profile, so `unknown host profile` is
        // the expected end of the request; anything mentioning approval would
        // mean the desktop gate started asking again.
        let error = sftp_read_dir("listing-test".into(), "/a  directory".into(), Some(1))
            .await
            .unwrap_err();
        assert!(error.contains("unknown host profile"), "{error}");
        assert!(!error.contains("approval required"), "{error}");
    }

    #[test]
    fn expand_local_path_handles_tilde_and_empty() {
        let home = dirs::home_dir().unwrap_or_else(|| std::path::PathBuf::from("/"));
        assert_eq!(expand_local_path(None), home);
        assert_eq!(expand_local_path(Some("  ".into())), home);
        assert_eq!(expand_local_path(Some("~".into())), home);
        assert_eq!(expand_local_path(Some("~/sub".into())), home.join("sub"));
        assert_eq!(
            expand_local_path(Some("/etc".into())),
            std::path::PathBuf::from("/etc")
        );
    }

    #[test]
    fn path_contains_dir_uses_the_platform_separator() {
        // `join_paths` emits the platform separator (`:` on Unix, `;` on
        // Windows), so this fails on Unix if the split character is wrong.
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

    #[test]
    fn local_ls_inner_lists_dirs_first_with_metadata() {
        let dir = std::env::temp_dir().join(format!("a2s-localls-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(dir.join("zsub")).unwrap();
        std::fs::write(dir.join("afile.txt"), b"hello").unwrap();

        let listing = local_ls_inner(Some(dir.to_string_lossy().to_string())).unwrap();
        // Directory is sorted ahead of the file even though its name sorts later.
        assert_eq!(listing.entries.len(), 2);
        assert!(listing.entries[0].is_dir && listing.entries[0].name == "zsub");
        let file = &listing.entries[1];
        assert!(!file.is_dir && file.name == "afile.txt");
        assert_eq!(file.size, 5);
        assert!(file.modified_unix.is_some());
        assert!(listing.parent.is_some());
        assert!(!listing.home.is_empty());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn local_walk_inner_enumerates_tree_parents_first() {
        let dir = std::env::temp_dir().join(format!("a2s-walk-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(dir.join("sub/deep")).unwrap();
        std::fs::write(dir.join("root.txt"), b"abc").unwrap();
        std::fs::write(dir.join("sub/inner.txt"), b"hello").unwrap();
        std::fs::write(dir.join("sub/deep/leaf.txt"), b"xy").unwrap();

        let mut out = Vec::new();
        local_walk_inner(&dir, "", 0, &mut out).unwrap();
        let rels: Vec<&str> = out.iter().map(|e| e.rel_path.as_str()).collect();

        // Files and dirs present with `/`-joined relative paths.
        assert!(rels.contains(&"root.txt"));
        assert!(rels.contains(&"sub"));
        assert!(rels.contains(&"sub/inner.txt"));
        assert!(rels.contains(&"sub/deep"));
        assert!(rels.contains(&"sub/deep/leaf.txt"));

        // A parent directory always appears before its children.
        let pos = |p: &str| rels.iter().position(|r| *r == p).unwrap();
        assert!(pos("sub") < pos("sub/inner.txt"));
        assert!(pos("sub") < pos("sub/deep"));
        assert!(pos("sub/deep") < pos("sub/deep/leaf.txt"));

        // Sizes are reported for files; directories report 0.
        let leaf = out
            .iter()
            .find(|e| e.rel_path == "sub/deep/leaf.txt")
            .unwrap();
        assert_eq!(leaf.size, 2);
        assert!(!leaf.is_dir);
        assert!(out.iter().find(|e| e.rel_path == "sub").unwrap().is_dir);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn local_ls_inner_rejects_a_file_path() {
        let dir = std::env::temp_dir().join(format!("a2s-localls-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("f.txt");
        std::fs::write(&file, b"x").unwrap();
        assert!(local_ls_inner(Some(file.to_string_lossy().to_string())).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn local_read_text_inner_reads_small_text_file() {
        let dir = std::env::temp_dir().join(format!("a2s-readtext-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("note.txt");
        std::fs::write(&file, "hello world\n").unwrap();

        let content = local_read_text_inner(file.to_string_lossy().to_string()).unwrap();
        assert_eq!(content, "hello world\n");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn local_read_text_inner_rejects_oversized_file() {
        let dir = std::env::temp_dir().join(format!("a2s-readtext-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("big.txt");
        std::fs::write(&file, vec![b'a'; LOCAL_PREVIEW_MAX_BYTES as usize]).unwrap();

        assert!(local_read_text_inner(file.to_string_lossy().to_string()).is_err());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn local_read_text_inner_rejects_binary_content() {
        let dir = std::env::temp_dir().join(format!("a2s-readtext-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("bin.dat");
        std::fs::write(&file, [0xff_u8, 0xfe, 0x00, 0x01, 0x02]).unwrap();

        assert!(local_read_text_inner(file.to_string_lossy().to_string()).is_err());

        let _ = std::fs::remove_dir_all(&dir);
    }

    fn exec_request(host: &str, command: &str) -> ExecRequest {
        serde_json::from_value(serde_json::json!({
            "host": host,
            "command": command,
        }))
        .expect("host and command are enough; the rest default")
    }

    /// A blocked command is refused by authorization with a risk error. The
    /// host guard has to win before that, or this error would say "blocked".
    #[tokio::test]
    async fn exec_local_rejects_a_non_local_host_before_authorization() {
        let error = exec_local(exec_request("prod-db", "rm -rf /"))
            .await
            .expect_err("an SSH alias is not a local target");
        assert!(error.contains("local exec requires host"), "{error}");
        assert!(
            !error.contains("blocked"),
            "a non-local host must be refused before authorization: {error}"
        );
    }

    /// `local` and `local:<id>` pass the guard, so the same blocked command is
    /// the authorization refusal and not the host-shape error. No shell runs:
    /// blocked commands stop in the shared authorization chain.
    #[tokio::test(flavor = "current_thread")]
    #[serial_test::serial]
    async fn exec_local_accepts_a_local_host_at_the_guard() {
        let _config = crate::store::TestConfigDir::new("exec-local-guard-accept");
        for host in ["local", "local:zsh"] {
            let error = exec_local(exec_request(host, "rm -rf /"))
                .await
                .expect_err("a blocked command is still refused");
            assert!(
                !error.contains("local exec requires host"),
                "the guard must accept {host}, got {error}"
            );
            assert!(
                error.contains("blocked"),
                "authorization runs only after the guard accepts {host}, got {error}"
            );
        }
    }
}
