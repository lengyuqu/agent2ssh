use agent2ssh::approval::ApprovalRequest as ApprovalRequestType;
use agent2ssh::approval::{
    approval_action_url, build_approval_context_with_effective_risk, check_approval_required,
    list_approval_policies, load_approval_posture, save_approval_policies, save_approval_posture,
    ApprovalPolicy, ApprovalPosture,
};
use agent2ssh::approval::{
    approval_approve_rewritten, approval_list, approval_request_with_context,
    approval_request_with_ttl, approval_respond, approval_rewritten_command, approval_wait,
    ApprovalStatus,
};
use agent2ssh::connection::{connect_host, disconnect_host, list_active_connections};
use agent2ssh::core::*;
use agent2ssh::diagnostics::append_diagnostic_log;
use agent2ssh::embedded_ssh::{
    change_system_known_host, confirm_host_fingerprint_core, get_host_fingerprint_status_core,
    inspect_openssh_import, passphrase_cache_clear, passphrase_cache_evict, passphrase_cache_set,
    FingerprintConflict, HostFingerprintStatus, KnownHostImportSummary, KnownHostScopeConflict,
    SystemKnownHostChange,
};
use agent2ssh::events::{publish_event, subscribe_events, Agent2SSHEvent, EventType};
use agent2ssh::execution_control::{
    append_rejected_exec_audit, authorize_command_with_approval, authorize_terminal_command,
    command_authorization_target, effective_command_risk, expand_exec_targets, host_policy_summary,
    ApprovalOutcome, ApprovalPrompt, CommandAuthorization, CommandAuthorizationError,
    CommandAuthorizationInput, HostPolicySummary,
};
use agent2ssh::forward::*;
use agent2ssh::gate::{
    gate_blocks_source, load_execution_gate, save_execution_gate, source_can_bypass_gate,
    ExecutionGateMode, ExecutionGateStatus,
};
use agent2ssh::health::{collect_health_snapshot, load_health_snapshot};
use agent2ssh::highlight::{
    delete_rule as delete_highlight_rule, insert_rule as insert_highlight_rule,
    list_rules as list_highlight_rules, reset_defaults as reset_highlight_rules,
    update_rule as update_highlight_rule,
};
use agent2ssh::keys::{
    delete_unreferenced_key_core, generate_key_core_with, import_key_core,
    list_keys_with_references_core, KeyAlgorithm, KeyDeleteError, KeyNameConflict,
    ManagedKeyInventoryEntry, SshKeyInfo,
};
use agent2ssh::limits::{
    load_execution_limits, ExecutionClass, ExecutionLimitRejection, ExecutionLimiter,
};
use agent2ssh::local_exec::{
    LocalLaunchContext, LocalProgramError, LocalProgramErrorCode,
    LOCAL_ENVIRONMENT_INFO_CAPABILITY, LOCAL_EXEC_CWD_CAPABILITY, RESIDENT_CWD_CAPABILITY,
};
use agent2ssh::netcatty_import::{import_netcatty_core, ImportOptions, ImportReport};
use agent2ssh::notify::{
    fire_webhook, load_webhook_config, notify_approval_pending, save_webhook_config,
    send_webhook_test, webhook_config_view, webhook_status, WebhookConfig, WebhookConfigView,
    WebhookEvent, WebhookStatus, WebhookTestError, WebhookTestResponse,
};
use agent2ssh::playbook::{
    delete_playbook_core, dry_run_playbook_definition, save_playbook_core, validate_playbook,
    Playbook, PlaybookDryRun, PlaybookRunResult,
};
use agent2ssh::redaction::{
    delete_rule as delete_redact_rule, insert_rule as insert_redact_rule,
    list_rules as list_redact_rules, reset_default_rules, update_rule as update_redact_rule,
};
use agent2ssh::remote::{
    check_daemon_scope, check_daemon_version, daemon_scope_allows_host, diagnose_daemon,
    get_daemon_with_scope, get_daemons_unified_view, list_daemons_core, DaemonScope,
};
use agent2ssh::resident_session::{
    resident_open_for_caller, resident_owned_session_host, resident_visible_sessions,
    ResidentCaller, ResidentReuse, ResidentReuseError, NAMESPACE_HEADER, REUSE_CAPABILITY,
};
use agent2ssh::risk_config::classify_with_user_rules;
use agent2ssh::session::*;
use agent2ssh::snippets::{load_snippets, remove_snippet, Snippet};
use agent2ssh::ssh_algo::{reset_algo_prefs, save_algo_prefs, AlgoPrefsState, SshAlgoPrefs};
use agent2ssh::store::*;
use agent2ssh::types::*;
use anyhow::Context;

use agent2ssh::integrate::guided;
use axum::{
    body::Bytes,
    extract::{Extension, FromRequest, Path, Query, State, WebSocketUpgrade},
    http::{HeaderMap, StatusCode},
    response::{
        sse::{Event, KeepAlive, Sse},
        IntoResponse,
    },
    routing::{delete, get, post, put},
    Json, Router,
};
use chrono::Utc;
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Instant;
use tokio::net::TcpListener;
use tokio::sync::{mpsc, Mutex};
use tower_http::cors::{AllowOrigin, Any, CorsLayer};
use uuid::Uuid;

#[cfg(target_os = "macos")]
#[path = "agent2ssh_daemon/identity_macos.rs"]
mod identity_macos;

#[path = "agent2ssh_daemon/auth.rs"]
mod agent2ssh_daemon_auth;
#[path = "agent2ssh_daemon/trace.rs"]
mod agent2ssh_daemon_trace;
#[path = "agent2ssh_daemon/exec_tasks.rs"]
mod exec_tasks;
#[path = "agent2ssh_daemon/host_context.rs"]
mod host_context;
#[path = "agent2ssh_daemon/host_privileges.rs"]
mod host_privileges;
#[path = "agent2ssh_daemon/local_pty.rs"]
mod local_pty;
#[path = "agent2ssh_daemon/local_tasks.rs"]
mod local_tasks;
#[path = "agent2ssh_daemon/remote_workflow.rs"]
mod remote_workflow;
#[path = "agent2ssh_daemon/doctor.rs"]
mod service_doctor;
#[path = "agent2ssh_daemon/sftp_batch.rs"]
mod sftp_batch;
#[path = "agent2ssh_daemon/terminal_file_editor.rs"]
mod terminal_file_editor;
#[path = "agent2ssh_daemon/terminal_input.rs"]
mod terminal_input;
#[path = "agent2ssh_daemon/terminal_sftp.rs"]
mod terminal_sftp;
#[path = "agent2ssh_daemon/terminal_sftp_advanced.rs"]
mod terminal_sftp_advanced;
#[path = "agent2ssh_daemon/webdav_dataset.rs"]
mod webdav_dataset;
#[path = "agent2ssh_daemon/work_receipts.rs"]
mod work_receipts;

use agent2ssh_daemon_auth::{auth_middleware, AuthContext};
#[cfg(test)]
use agent2ssh_daemon_auth::{bearer_token, check_auth, is_public_path, query_token, token_matches};
use agent2ssh_daemon_trace::{trace_id_middleware, DiagnosticBridgeLayer};

// ── Metrics counters ─────────────────────────────────────────────────────────

static REQUEST_COUNT: AtomicU64 = AtomicU64::new(0);
static EXEC_COUNT: AtomicU64 = AtomicU64::new(0);
static EXEC_BLOCKED_COUNT: AtomicU64 = AtomicU64::new(0);
static EXEC_TOTAL_DURATION_MS: AtomicU64 = AtomicU64::new(0);
static APPROVAL_COUNT: AtomicU64 = AtomicU64::new(0);

// ── Uptime tracking ──────────────────────────────────────────────────────────

static START_TIME: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();

fn uptime_secs() -> u64 {
    START_TIME.get_or_init(Instant::now).elapsed().as_secs()
}

/// Woken by `POST /shutdown`. Windows has no `SIGTERM`, so without this the only
/// way for the desktop app or the CLI to stop the daemon there is
/// `TerminateProcess`, which skips the drain below. `notify_one` stores a permit
/// when nothing is waiting yet, so a request that races the listener still lands.
static SHUTDOWN_REQUESTED: tokio::sync::Notify = tokio::sync::Notify::const_new();
#[cfg(target_os = "macos")]
static IPC_SHUTDOWN_REQUESTED: tokio::sync::Notify = tokio::sync::Notify::const_new();

// The Mach control channel is the only local protocol that wakes this drain
// in a production build. The C object keeps a weak no-op so library tests
// link; this strong definition is the one the daemon process runs.
#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn a2s_mach_control_notify_shutdown() {
    IPC_SHUTDOWN_REQUESTED.notify_one();
}

// This callback exists only in an explicitly enabled native laboratory build.
// It wakes the same drain path as the production Mach control channel.
#[cfg(all(target_os = "macos", feature = "macos-mach-lab"))]
#[no_mangle]
pub extern "C" fn a2s_mach_lab_notify_shutdown() {
    IPC_SHUTDOWN_REQUESTED.notify_one();
}

#[cfg(all(target_os = "macos", feature = "macos-mach-lab"))]
fn start_mach_lab_if_requested(
    config: &std::path::Path,
    token: &str,
    instance: &str,
) -> anyhow::Result<()> {
    use std::{ffi::CString, path::Path};
    unsafe extern "C" {
        fn a2s_mach_lab_start(
            service: *const std::ffi::c_char,
            instance: *const std::ffi::c_char,
        ) -> std::ffi::c_int;
    }
    let Some(service) = std::env::var_os("A2S_MACH_LAB_SERVICE") else {
        return Ok(());
    };
    let dir = std::fs::canonicalize(config)?;
    anyhow::ensure!(
        dir.starts_with(Path::new("/private/tmp"))
            && dir
                .file_name()
                .is_some_and(|n| n.to_string_lossy().starts_with("a2s-mach-lab-")),
        "Mach lab requires a dedicated /tmp/a2s-mach-lab-* configuration directory"
    );
    anyhow::ensure!(
        std::fs::read(dir.join("mach-lab-only"))? == b"synthetic-only",
        "Mach lab marker is missing or invalid"
    );
    anyhow::ensure!(
        token == "a2s-mach-lab-synthetic-token",
        "Mach lab accepts only its fixed synthetic token"
    );
    let service = CString::new(service.to_string_lossy().as_bytes())?;
    let instance = CString::new(instance)?;
    // SAFETY: both NUL-terminated strings live for the duration of the call;
    // the C lab copies them before returning and does not retain the pointers.
    let result = unsafe { a2s_mach_lab_start(service.as_ptr(), instance.as_ptr()) };
    anyhow::ensure!(result == 0, "Mach lab registration failed ({result})");
    Ok(())
}
// The daemon has one shutdown lifecycle. Approval waiters must leave their
// HTTP handlers when it starts, rather than holding graceful shutdown open.
static DAEMON_SHUTDOWN: std::sync::OnceLock<agent2ssh::ws_drain::ShutdownToken> =
    std::sync::OnceLock::new();

/// Allow a WebSocket handler to drain briefly after shutdown, then drop its
/// I/O future so a peer that stops reading cannot block its cleanup forever.
async fn run_ws_with_shutdown_deadline<F: std::future::Future<Output = ()>>(
    shutdown: &agent2ssh::ws_drain::ShutdownToken,
    future: F,
    grace: std::time::Duration,
) -> bool {
    tokio::pin!(future);
    tokio::select! {
        _ = &mut future => true,
        _ = shutdown.cancelled() => tokio::time::timeout(grace, &mut future).await.is_ok(),
    }
}

/// Absolute path of the config directory this daemon serves — the thing a
/// request can be checked against without trusting the caller's PID. Two
/// daemons given the same `AGENT2SSH_CONFIG_DIR` will answer identically, which
/// is the honest limit of this check (K14).
fn serving_config_dir() -> String {
    config_dir()
        .map(|dir| {
            std::fs::canonicalize(&dir)
                .unwrap_or(dir)
                .display()
                .to_string()
        })
        .unwrap_or_else(|error| format!("<unavailable: {error}>"))
}

#[derive(serde::Deserialize)]
struct ShutdownRequest {
    /// The PID the caller believed it was addressing. An empty HTTP body is
    /// accepted for hand-written `curl -X POST`; every first-party caller sends it.
    expect_pid: Option<u32>,
}

#[derive(Debug, serde::Serialize)]
struct ShutdownResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    checked_pid: Option<u32>,
}

/// Ask the daemon to shut down the way a termination signal would. Admin-only:
/// stopping the daemon ends every session and forward it holds.
///
/// The caller usually found this daemon through `/health` and then decided to
/// stop it. That is two requests, and by the second one the listening socket may
/// belong to a *different* daemon — a restart, a respawn — that accepts the same
/// admin token, because the token is a file in the shared config directory. So
/// `expect_pid` is re-checked here instead of trusted from the caller's earlier
/// look: a request that names another process is refused and this daemon keeps
/// running, which is the difference between "the stop failed" and "the wrong
/// daemon is gone". The check narrows the race and cannot close it — no shared
/// clock, no atomic swap between the two processes. See K14.
async fn daemon_shutdown(
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
    body: axum::body::Bytes,
) -> Result<Json<ShutdownResponse>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    #[cfg(target_os = "macos")]
    if std::env::var("AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN").as_deref() != Ok("1") {
        return Err(err(StatusCode::FORBIDDEN, "unbound HTTP shutdown is disabled; use an explicitly enabled legacy compatibility path or stop the process out of band"));
    }
    // Only an actually empty body means an unchecked stop. `Option<Json<_>>`
    // treats all extraction failures as absent, including malformed PIDs.
    let body = if body.is_empty() {
        None
    } else {
        let mut request = axum::extract::Request::new(axum::body::Body::from(body));
        *request.headers_mut() = headers;
        Some(
            Json::<ShutdownRequest>::from_request(request, &())
                .await
                .map_err(|e| {
                    err(
                        StatusCode::BAD_REQUEST,
                        format!("invalid shutdown body: {e}"),
                    )
                })?,
        )
    };
    let own_pid = std::process::id();
    let checked_pid = match body {
        Some(Json(ShutdownRequest {
            expect_pid: Some(expected),
        })) if expected != own_pid => {
            let _ = append_diagnostic_log(
                "warn",
                "daemon",
                "refused a shutdown request that named another process",
                Some(serde_json::json!({ "expect_pid": expected, "pid": own_pid })),
            );
            return Err(err(
                StatusCode::CONFLICT,
                format!(
                    "this daemon is pid {own_pid}, not the pid {expected} the request named; \
                     refusing to shut down"
                ),
            ));
        }
        // The PID matched this process: the request is about this daemon, so
        // honour it.
        Some(Json(ShutdownRequest {
            expect_pid: Some(_),
        })) => Some(own_pid),
        // An explicit `expect_pid: null` asks for an unchecked stop. Dropping
        // the check is not the same as making no claim, so say so rather than
        // quietly honouring it; an empty body is how a `curl` omits the check.
        Some(Json(ShutdownRequest { expect_pid: None })) => {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "expect_pid must be a PID; send an empty body to stop without a check",
            ))
        }
        None => None,
    };
    tracing::info!(pid = own_pid, "shutdown requested over HTTP");
    SHUTDOWN_REQUESTED.notify_one();
    Ok(Json(ShutdownResponse {
        ok: true,
        checked_pid,
    }))
}

/// Resolve once a shutdown signal arrives: Ctrl-C on every platform, plus
/// `SIGTERM` on Unix (how service managers and `kill` stop the daemon). Used to
/// drive `axum`'s graceful shutdown so the PID file is cleaned up instead of left
/// stale. (I2)
/// T2-15: Modified shutdown signal that triggers the ShutdownToken.
/// This propagates cancellation to all active WS handlers so they can
/// drain pending messages before closing.
async fn shutdown_signal(shutdown_token: agent2ssh::ws_drain::ShutdownToken) {
    let ctrl_c = async {
        if let Err(error) = tokio::signal::ctrl_c().await {
            tracing::error!(%error, "could not install Ctrl+C handler");
            std::future::pending::<()>().await;
        }
    };
    let requested = SHUTDOWN_REQUESTED.notified();
    #[cfg(target_os = "macos")]
    let ipc_requested = IPC_SHUTDOWN_REQUESTED.notified();
    #[cfg(not(target_os = "macos"))]
    let ipc_requested = std::future::pending::<()>();

    #[cfg(unix)]
    let terminate = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut sig) => {
                if sig.recv().await.is_none() {
                    std::future::pending::<()>().await;
                }
            }
            // If the handler can't be installed, never resolve via this arm.
            Err(_) => std::future::pending::<()>().await,
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    let trigger = tokio::select! {
        _ = ctrl_c => "ctrl_c",
        _ = terminate => "sigterm",
        _ = requested => "http",
        _ = ipc_requested => "ipc",
    };

    // T2-15: Broadcast shutdown to all WS handlers
    shutdown_token.cancel().await;
    tracing::info!(
        trigger,
        "shutdown signal received, draining WS connections..."
    );
}

#[cfg(unix)]
fn install_hangup_handler() {
    tokio::spawn(async {
        let Ok(mut sig) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup())
        else {
            return;
        };

        while sig.recv().await.is_some() {
            tracing::warn!("ignored SIGHUP; daemon remains running");
            let _ = agent2ssh::append_diagnostic_log(
                "warn",
                "daemon",
                "ignored SIGHUP; daemon remains running",
                Some(serde_json::json!({ "pid": std::process::id() })),
            );
        }
    });
}

#[cfg(not(unix))]
fn install_hangup_handler() {}

// ── State ────────────────────────────────────────────────────────────────────

#[derive(Clone)]
struct AppState {
    token: String,
    limiter: Arc<Mutex<ExecutionLimiter>>,
    session_input_buffers: Arc<Mutex<HashMap<Uuid, String>>>,
    /// Live interactive terminals addressable by authenticated broadcast calls.
    /// Entries exist only for the lifetime of their owning WebSocket.
    terminal_inputs: Arc<Mutex<HashMap<Uuid, TerminalEndpoint>>>,
    file_links: Arc<Mutex<HashMap<Uuid, remote_workflow::file_link::Link>>>,
    /// T2-15: Shutdown token for propagating graceful shutdown to WS handlers.
    shutdown: agent2ssh::ws_drain::ShutdownToken,
    /// T2-15: Registry for draining active WS connections on shutdown.
    drain_registry: agent2ssh::ws_drain::DrainRegistry,
    /// T2-16: Prompt waiter for 2FA/OTP keyboard-interactive responses.
    prompt_waiter: agent2ssh::prompt_waiter::PromptWaiter,
    tasks: Arc<exec_tasks::Registry>,
    local_tasks: Arc<exec_tasks::Registry>,
    transfers: Arc<terminal_sftp::TransferRegistry>,
    playbook_runs: Arc<Mutex<HashMap<Uuid, PlaybookRunRecord>>>,
    playbook_receipts: Arc<work_receipts::Receipts>,
    batch_receipts: Arc<work_receipts::Receipts>,
    sftp_batches: Arc<sftp_batch::Registry>,
}

#[derive(Clone)]
struct LocalTerminalSession {
    // The execution language belongs to the running process. The definition
    // may already have been edited or removed by the time input arrives.
    risk_unclassified: bool,
    closed: agent2ssh::ws_drain::ShutdownToken,
}

impl LocalTerminalSession {
    fn new(shell: &str) -> Self {
        let name = shell.to_ascii_lowercase();
        Self {
            risk_unclassified: matches!(
                name.trim_end_matches(".exe"),
                "pwsh" | "pwsh-preview" | "powershell" | "cmd"
            ),
            closed: agent2ssh::ws_drain::ShutdownToken::new(),
        }
    }
}

#[derive(Clone)]
struct TerminalEndpoint {
    local: Option<LocalTerminalSession>,
    host: String,
    tags: Vec<String>,
    principal: [u8; 32],
    input: mpsc::Sender<Vec<u8>>,
    files: Option<Arc<terminal_sftp::Attachment>>,
}

#[cfg(target_os = "macos")]
fn load_or_create_daemon_token(config_dir: &std::path::Path) -> anyhow::Result<String> {
    agent2ssh::daemon_identity::macos::load_or_create_token(config_dir)
}

#[cfg(not(target_os = "macos"))]
fn load_or_create_daemon_token(config_dir: &std::path::Path) -> anyhow::Result<String> {
    let token_path = config_dir.join("daemon.token");
    if token_path.exists() {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if let Ok(meta) = std::fs::metadata(&token_path) {
                let mode = meta.permissions().mode() & 0o777;
                if mode != 0o600 {
                    tracing::warn!(
                        mode = format!("{:o}", mode),
                        "daemon.token had overly permissive mode, fixing to 0600"
                    );
                }
            }
        }
        let existing = std::fs::read_to_string(&token_path)?.trim().to_string();
        if !existing.is_empty() {
            restrict_file_to_owner(&token_path)?;
            return Ok(existing);
        }
        tracing::warn!("daemon.token was empty, generating a new token");
    }

    let token = Uuid::new_v4().to_string();
    std::fs::write(&token_path, &token)?;
    restrict_file_to_owner(&token_path)?;
    Ok(token)
}

// ── Error type ───────────────────────────────────────────────────────────────

#[derive(Debug, Default, Serialize, Deserialize)]
struct ErrorBody {
    error: String,
    /// Present (and true) only when an exec route answers for a command that
    /// outlived its deadline. The three fields below travel with it.
    #[serde(skip_serializing_if = "Option::is_none")]
    timed_out: Option<bool>,
    /// What the command printed before the deadline, bounded like any capture.
    #[serde(skip_serializing_if = "Option::is_none")]
    partial_stdout: Option<Box<str>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    partial_stderr: Option<Box<str>>,
    /// False for an SSH target: closing the channel does not stop the remote
    /// process. True for a local target, whose process tree was reaped.
    #[serde(skip_serializing_if = "Option::is_none")]
    process_stopped: Option<bool>,
    /// Terminal SFTP rate refusal before approval and before subsystem I/O.
    #[serde(skip_serializing_if = "Option::is_none")]
    sftp_retry_after_secs: Option<u64>,
    /// A stable, machine-readable classification of this failure.
    ///
    /// Present where a status code alone cannot separate two situations a
    /// client must treat differently — `DELETE /hosts/{name}`'s 404 vs a failed
    /// removal is the reason this exists. Clients match on this, never on the
    /// English message.
    #[serde(skip_serializing_if = "Option::is_none")]
    code: Option<Box<str>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    details: Option<Box<serde_json::Value>>,
}

impl ErrorBody {
    /// An error body carrying a machine-readable code as well as the prose.
    fn coded(code: &str, message: impl ToString) -> Self {
        Self {
            error: message.to_string(),
            code: Some(code.into()),
            ..Self::default()
        }
    }
}

fn err(status: StatusCode, msg: impl ToString) -> (StatusCode, Json<ErrorBody>) {
    (
        status,
        Json(ErrorBody {
            error: msg.to_string(),
            ..ErrorBody::default()
        }),
    )
}

fn redacted_json<T>(
    body: Result<Json<T>, axum::extract::rejection::JsonRejection>,
    message: &'static str,
) -> Result<Json<T>, (StatusCode, Json<ErrorBody>)> {
    // Serde's invalid-field diagnostics can quote untrusted input.
    body.map_err(|rejection| err(rejection.status(), message))
}

/// [`err`] for the exec routes: a timeout keeps the output captured before the
/// deadline, so a client is not left with the bare sentence "timed out".
fn exec_err(status: StatusCode, error: anyhow::Error) -> (StatusCode, Json<ErrorBody>) {
    if let Some(failure) = error.downcast_ref::<agent2ssh::ExecFailure>() {
        return (
            status,
            Json(ErrorBody {
                error: error.to_string(),
                code: Some(failure.code().into()),
                details: serde_json::to_value(failure).ok().map(Box::new),
                ..ErrorBody::default()
            }),
        );
    }
    let Some(timed_out) = error.downcast_ref::<agent2ssh::ExecTimedOut>() else {
        return err(status, error);
    };
    (
        status,
        Json(ErrorBody {
            error: error.to_string(),
            timed_out: Some(true),
            partial_stdout: Some(timed_out.stdout.clone().into_boxed_str()),
            partial_stderr: Some(timed_out.stderr.clone().into_boxed_str()),
            process_stopped: Some(timed_out.process_stopped),
            details: Some(Box::new(
                serde_json::json!({"truncated":timed_out.truncated,"dropped_bytes":timed_out.dropped_bytes,"host":timed_out.host,"outcome_unknown": !timed_out.process_stopped}),
            )),
            ..ErrorBody::default()
        }),
    )
}

fn sftp_err(error: anyhow::Error) -> (StatusCode, Json<ErrorBody>) {
    if let Some(failure) = error.downcast_ref::<SftpOperationError>() {
        return (
            StatusCode::BAD_REQUEST,
            Json(ErrorBody {
                error: error.to_string(),
                code: Some(failure.code().into()),
                details: serde_json::to_value(failure).ok().map(Box::new),
                ..ErrorBody::default()
            }),
        );
    }
    err(StatusCode::BAD_REQUEST, format!("{error:#}"))
}

fn locked_status() -> StatusCode {
    StatusCode::from_u16(423).expect("423 is a valid HTTP status")
}

fn too_many_requests_status() -> StatusCode {
    StatusCode::from_u16(429).expect("429 is a valid HTTP status")
}

fn source_or_env(source: Option<String>, default_source: &str) -> String {
    source
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| source_from_env(default_source))
}

fn source_or_env_for_request(
    source: Option<String>,
    default_source: &str,
) -> Result<String, (StatusCode, Json<ErrorBody>)> {
    let source = source_or_env(source, default_source);
    if default_source != "desktop" && source_can_bypass_gate(&source) {
        return Err(err(
            StatusCode::FORBIDDEN,
            "remote requests cannot claim the desktop execution source",
        ));
    }
    Ok(source)
}

fn ensure_command_length(command: &str) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    validate_command_length(command).map_err(|_| {
        err(
            StatusCode::BAD_REQUEST,
            format!("command length exceeds maximum of {MAX_COMMAND_BYTES} bytes"),
        )
    })?;
    Ok(())
}

fn reject_if_gate_paused(
    source: &str,
    host: &str,
    command: &str,
) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    let paused = match load_execution_gate() {
        Ok(status) if !gate_blocks_source(&status, source) => return Ok(()),
        Ok(status) => status,
        Err(e) => {
            // A gate that cannot be *read* and a gate an operator *paused* are
            // different answers (500 vs 423) but the same question — "did this
            // request reach the server and get refused?" — and an operator
            // reading the audit trail has to be able to answer it for both.
            // This is the branch where the record is worth most: the gate could
            // not be consulted, so nothing else will say what happened.
            //
            // `append_operation_audit`, not a `Blocked` exec entry: the command
            // was never considered, so recording it as blocked would put "the
            // server is misconfigured" and "an operator pressed stop" in the
            // same shape. The reason carries the load failure verbatim.
            let reason = format!("failed to load execution gate: {e}");
            append_operation_audit(
                source,
                host,
                command,
                RiskLevel::Medium,
                None,
                0,
                Some(&reason),
            );
            publish_event(
                EventType::GateRejected,
                serde_json::json!({
                    "source": source,
                    "host": host,
                    "command_preview": preview_text(command, 2048),
                    "gate_load_failed": true,
                    "reason": reason,
                }),
            );
            return Err(err(
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("failed to load execution gate: {e}"),
            ));
        }
    };
    let result = ExecResult {
        host: host.to_string(),
        command: command.to_string(),
        exit_code: None,
        stdout: String::new(),
        stderr: "execution gate paused".to_string(),
        duration_ms: 0,
        risk_level: RiskLevel::Blocked,
        truncated: false,
        dropped_bytes: 0,
        side_effect: None,
        risk_unclassified: false,
    };
    let _ = append_audit(
        &result,
        RiskLevel::Blocked,
        paused.reason.as_deref().or(Some("execution gate paused")),
        None,
        Some(source),
    );
    publish_event(
        EventType::GateRejected,
        serde_json::json!({
            "source": source,
            "host": host,
            "command_preview": preview_text(command, 2048),
            "mode": paused.mode.to_string(),
            "reason": paused.reason,
        }),
    );
    Err(err(locked_status(), "execution gate paused"))
}

fn host_tags(host: &str) -> Vec<String> {
    command_authorization_target(host).tags
}

fn scope_allows_observe_host(auth: &AuthContext, host: &str) -> bool {
    match &auth.scope {
        None => true,
        Some(scope) => daemon_scope_allows_host(scope, host, &host_tags(host)),
    }
}

fn audit_host_scope(auth: &AuthContext) -> Option<Vec<String>> {
    let scope = auth.scope.as_ref()?;
    if scope.allowed_hosts.is_empty() && scope.allowed_tags.is_empty() {
        return None;
    }

    let configured = load_config().unwrap_or_default();
    let mut names: HashSet<String> = configured
        .hosts
        .iter()
        .filter(|host| daemon_scope_allows_host(scope, &host.name, &host.tags))
        .map(|host| host.name.clone())
        .collect();

    // An allowed-host-only token may still inspect historical audit entries
    // after the host profile has been removed from the current config.
    if scope.allowed_tags.is_empty() {
        names.extend(scope.allowed_hosts.iter().cloned());
    }
    Some(names.into_iter().collect())
}

fn host_risk_override(host: &str) -> Option<RiskLevel> {
    command_authorization_target(host).risk_override
}

/// Outcome of the shared daemon pre-execution gate chain.
struct PreflightResult {
    /// Transport-derived source, reused by the caller for its audit entry.
    source: String,
    risk: RiskLevel,
    /// Whether the command was pre-approved (e.g. by an approval policy).
    /// Read by the exec and playbook-step handlers to upgrade a pre-approved
    /// high-risk command into a forced execution (`pf.approved && pf.risk ==
    /// RiskLevel::High`), so this field must stay readable.
    approved: bool,
    /// Set when an approver rewrote the command: run this instead of the
    /// requested one. Only populated by [`preflight_rewritable_request`].
    command: Option<String>,
}

/// Run the gate chain every single-host mutating daemon handler shares:
/// execution-gate check, rate-limit check, and scope/risk authorization.
/// The caller is responsible for incrementing `REQUEST_COUNT` at the handler
/// entry (consistent with the other ~52 daemon handlers) before invoking this;
/// this helper only performs the gate checks. The caller computes `source`
/// itself (via `source_from_transport()` or `source_or_env_for_request(...)?`)
/// and passes it in, preserving its own source-resolution and `?`-error-
/// propagation path.
///
/// Handlers with multi-host targets, multi-step authorization loops, or those
/// needing an extra pre-authorization check (e.g. `check_daemon_scope`) between
/// the rate-limit and authorize steps, must keep the chain inline instead.
#[allow(clippy::too_many_arguments)]
async fn preflight_guarded_request(
    state: &AppState,
    class: ExecutionClass,
    auth: &AuthContext,
    host: &str,
    tags: Vec<String>,
    source: String,
    command: &str,
    risk_override: Option<RiskLevel>,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
) -> Result<PreflightResult, (StatusCode, Json<ErrorBody>)> {
    let preflight = preflight_guarded_request_inner(
        state,
        class,
        auth,
        host,
        tags,
        source,
        command,
        risk_override,
        force,
        reason,
        change_id,
        if class == ExecutionClass::Exec {
            AuthorizationUse::Exec { rewritable: false }
        } else {
            AuthorizationUse::Operation
        },
    )
    .await?;
    if let Err(error) = sftp_batch::recheck_authorized_route(host) {
        append_operation_audit(
            &preflight.source,
            host,
            command,
            preflight.risk,
            None,
            0,
            Some(&error.1 .0.error),
        );
        return Err(error);
    }
    Ok(preflight)
}

/// [`preflight_guarded_request`] for a handler that runs whatever command the
/// result carries, so the approver may approve a rewritten one. A handler that
/// calls this must apply `PreflightResult::command` before executing.
#[allow(clippy::too_many_arguments)]
async fn preflight_rewritable_request(
    state: &AppState,
    auth: &AuthContext,
    host: &str,
    tags: Vec<String>,
    source: String,
    command: &str,
    risk_override: Option<RiskLevel>,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
) -> Result<PreflightResult, (StatusCode, Json<ErrorBody>)> {
    preflight_guarded_request_inner(
        state,
        ExecutionClass::Exec,
        auth,
        host,
        tags,
        source,
        command,
        risk_override,
        force,
        reason,
        change_id,
        AuthorizationUse::Exec { rewritable: true },
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn preflight_guarded_request_inner(
    state: &AppState,
    class: ExecutionClass,
    auth: &AuthContext,
    host: &str,
    tags: Vec<String>,
    source: String,
    command: &str,
    risk_override: Option<RiskLevel>,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
    use_case: AuthorizationUse,
) -> Result<PreflightResult, (StatusCode, Json<ErrorBody>)> {
    reject_if_gate_paused(&source, host, command)?;
    let targets = vec![(host.to_string(), tags)];
    reject_if_rate_limited_for_class(state, class, &source, &targets, command).await?;
    let authorization = authorize_command_inner(
        &auth.scope,
        &source,
        host,
        &targets[0].1,
        risk_override,
        command,
        force,
        reason,
        change_id,
        use_case,
    )
    .await?;
    Ok(PreflightResult {
        source,
        risk: authorization.risk,
        approved: authorization.approved,
        command: authorization.command,
    })
}

async fn request_and_wait_for_approval(
    prompt: ApprovalPrompt,
    rewritable: bool,
    local_terminal: bool,
    task_cancel: Option<agent2ssh::ws_drain::ShutdownToken>,
) -> Result<ApprovalOutcome, String> {
    APPROVAL_COUNT.fetch_add(1, Ordering::Relaxed);
    let approval_ctx = if local_terminal {
        Some(agent2ssh::approval::command_approval_context(
            prompt.risk_unclassified,
            &prompt.command,
            &prompt.source,
            prompt.risk,
            prompt.matched_policy.clone(),
        ))
    } else {
        build_approval_context_with_effective_risk(
            &prompt.host,
            &prompt.command,
            &prompt.source,
            prompt.risk,
            prompt.matched_policy.clone(),
        )
        .ok()
    }
    .map(|mut ctx| {
        ctx.reason = prompt.reason.clone();
        ctx.change_id = prompt.change_id.clone();
        ctx.rewritable = rewritable && prompt.risk != RiskLevel::Blocked;
        ctx
    });
    let approval_id = if let Some(ctx) = approval_ctx {
        approval_request_with_context(
            &prompt.host,
            &prompt.command,
            prompt.risk,
            prompt.ttl_secs,
            ctx,
        )
        .await
    } else {
        approval_request_with_ttl(&prompt.host, &prompt.command, prompt.risk, prompt.ttl_secs).await
    };

    let host_notify = prompt.host.clone();
    let cmd_notify = prompt.command.clone();
    let approval_id_notify = approval_id.to_string();
    let risk_notify = format!("{:?}", prompt.risk).to_lowercase();
    let action_url = approval_action_url(&agent2ssh::local_daemon_url(), &approval_id_notify);
    let evt = WebhookEvent {
        event: "approval_required".into(),
        host: host_notify.clone(),
        command: cmd_notify.clone(),
        approval_id: Some(approval_id_notify.clone()),
        risk_level: Some(risk_notify.clone()),
        exit_code: None,
        remote_outcome_unknown: None,
    };
    tokio::spawn(async move {
        if let Err(e) = notify_approval_pending(
            &approval_id_notify,
            &host_notify,
            &cmd_notify,
            &risk_notify,
            Some(&action_url),
        )
        .await
        {
            tracing::error!(error = %e, "approval notification error");
        }
        if let Err(e) = fire_webhook(evt).await {
            tracing::error!(error = %e, "webhook fire error");
        }
    });

    let wait_cancel = |token: Option<agent2ssh::ws_drain::ShutdownToken>| async move {
        if let Some(token) = token {
            token.cancelled().await;
        } else {
            std::future::pending::<()>().await;
        }
    };
    let cancellation = async {
        tokio::select! {
            _ = wait_cancel(DAEMON_SHUTDOWN.get().cloned()) => "daemon shutting down; approval wait cancelled",
            _ = wait_cancel(task_cancel) => "task cancelled before approval",
        }
    };
    let status = tokio::select! {
        biased;
        reason = cancellation => {
            let result = approval_respond(approval_id, false).await;
            append_rejected_exec_audit(&prompt.source, &prompt.host, &prompt.command, prompt.risk, reason, prompt.change_id.as_deref());
            let message = if reason.starts_with("daemon shutting down") { "approval wait cancelled during shutdown" } else { reason };
            let _ = append_diagnostic_log("info", "daemon", message,
                Some(serde_json::json!({"approval_id": approval_id.to_string(), "rejected": result.is_ok()})));
            return Err(reason.to_string());
        }
        status = approval_wait(approval_id) => status,
    };
    match status {
        ApprovalStatus::Approved => Ok(match approval_rewritten_command(approval_id).await {
            Some(command) => ApprovalOutcome::ApprovedRewritten(command),
            None => ApprovalOutcome::Approved,
        }),
        ApprovalStatus::Rejected => Ok(ApprovalOutcome::Rejected),
        ApprovalStatus::TimedOut => Ok(ApprovalOutcome::TimedOut),
        _ => Err("unexpected approval status".to_string()),
    }
}

/// Gate a daemon request, returning `(risk, approved)`.
///
/// `approved` allows downstream forced execution after a human approval or a
/// posture that permits execution without a card. Callers that hand the command
/// to `core::exec*`, which refuses `risk == High` without `force`, must consume
/// it and flip `force`: `exec`, `local_exec`, `proxy_exec`, `run_playbook`, and
/// both `authorize_targets` call sites (/exec-multi, /exec/compare).
///
/// Eight call sites destructure `let (risk, _)` instead: `session_open`,
/// `session_write`, `session_close`, `forward_remove`, `forward_stop`,
/// `forward_start`, `ssh_connect`, `ssh_disconnect`. That is deliberate, not an
/// oversight — none of them reaches a `force` gate (they open a PTY, write to
/// one, or move a forward), so an approval there has no second consequence to
/// unlock. `terminal_broadcast_run` also reads `approved`, but only to report
/// `approval_granted` in its response; it types the command into the target PTY
/// rather than executing it, so there is nothing to force. Adding a `force` gate
/// to any of the eight means it must start consuming `approved` too.
#[allow(clippy::too_many_arguments)]
async fn authorize_command(
    auth_scope: &Option<DaemonScope>,
    source: &str,
    host: &str,
    tags: &[String],
    risk_override: Option<RiskLevel>,
    command: &str,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
) -> Result<(RiskLevel, bool), (StatusCode, Json<ErrorBody>)> {
    authorize_command_inner(
        auth_scope,
        source,
        host,
        tags,
        risk_override,
        command,
        force,
        reason,
        change_id,
        AuthorizationUse::Exec { rewritable: false },
    )
    .await
    .map(|authorization| (authorization.risk, authorization.approved))
}

enum AuthorizationUse {
    Operation,
    Exec { rewritable: bool },
    // Optional SSH hash acceleration may only run without an approval card.
    FileVerification,
    Task { task: Arc<exec_tasks::Task> },
    TerminalFrame(agent2ssh::ws_drain::ShutdownToken),
    LocalTerminal(LocalTerminalSession),
}

#[allow(clippy::too_many_arguments)]
async fn authorize_command_inner(
    auth_scope: &Option<DaemonScope>,
    source: &str,
    host: &str,
    tags: &[String],
    risk_override: Option<RiskLevel>,
    command: &str,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
    use_case: AuthorizationUse,
) -> Result<CommandAuthorization, (StatusCode, Json<ErrorBody>)> {
    let input = CommandAuthorizationInput {
        auth_scope,
        source,
        host,
        tags,
        risk_override: if matches!(use_case, AuthorizationUse::LocalTerminal(_)) {
            None
        } else {
            risk_override.or_else(|| host_risk_override(host))
        },
        command,
        force,
        reason,
        change_id,
        side_effect: None,
        // Daemon requests are agent-sourced: the interactive approval card is
        // exactly the control that applies here. Only the desktop UI counts
        // as a human click (`human_approved: true`).
        human_approved: false,
    };

    let rewritable = matches!(
        &use_case,
        AuthorizationUse::Exec { rewritable: true } | AuthorizationUse::Task { .. }
    );
    let task = match &use_case {
        AuthorizationUse::Task { task } => Some(task.clone()),
        _ => None,
    };
    let cancel = match &use_case {
        AuthorizationUse::TerminalFrame(cancel) => Some(cancel.clone()),
        AuthorizationUse::LocalTerminal(session) => Some(session.closed.clone()),
        _ => task.as_ref().map(|task| task.cancel_token()),
    };
    let local_terminal = matches!(&use_case, AuthorizationUse::LocalTerminal(_));
    let approval = move |prompt| {
        if let Some(task) = &task {
            task.awaiting_approval();
        }
        request_and_wait_for_approval(prompt, rewritable, local_terminal, cancel)
    };
    let result = match use_case {
        AuthorizationUse::FileVerification => {
            authorize_command_with_approval(input, |prompt| async move {
                let reason = "remote hashing requires approval; using authorized SFTP readback";
                append_rejected_exec_audit(
                    &prompt.source,
                    &prompt.host,
                    &prompt.command,
                    prompt.risk,
                    reason,
                    None,
                );
                Err(reason.to_owned())
            })
            .await
        }
        AuthorizationUse::Exec { .. } | AuthorizationUse::Task { .. } => {
            agent2ssh::execution_control::authorize_daemon_command(input, approval).await
        }
        AuthorizationUse::Operation => authorize_command_with_approval(input, approval).await,
        AuthorizationUse::TerminalFrame(_) => authorize_terminal_command(input, approval).await,
        AuthorizationUse::LocalTerminal(session) => {
            agent2ssh::execution_control::authorize_local_terminal_command(
                input,
                session.risk_unclassified,
                approval,
            )
            .await
        }
    };
    match result {
        Ok(result) => Ok(result),
        Err(CommandAuthorizationError::ScopeDenied(message)) => {
            Err(err(StatusCode::FORBIDDEN, message))
        }
        Err(CommandAuthorizationError::Blocked { risk, message }) => {
            EXEC_BLOCKED_COUNT.fetch_add(1, Ordering::Relaxed);
            let evt = WebhookEvent {
                event: "exec_blocked".into(),
                host: host.to_string(),
                command: command.to_string(),
                approval_id: None,
                risk_level: Some(format!("{risk}")),
                exit_code: None,
                remote_outcome_unknown: None,
            };
            tokio::spawn(async move {
                if let Err(e) = fire_webhook(evt).await {
                    tracing::error!(error = %e, "webhook fire error");
                }
            });
            Err(err(StatusCode::BAD_REQUEST, message))
        }
        Err(CommandAuthorizationError::ApprovalRejected) => Err((
            StatusCode::FORBIDDEN,
            Json(ErrorBody::coded(
                "approval_rejected",
                "command rejected by approver",
            )),
        )),
        Err(CommandAuthorizationError::ApprovalTimedOut) => Err((
            StatusCode::REQUEST_TIMEOUT,
            Json(ErrorBody::coded(
                "approval_timed_out",
                "approval request timed out",
            )),
        )),
        Err(CommandAuthorizationError::Internal(message)) => {
            Err(err(StatusCode::INTERNAL_SERVER_ERROR, message))
        }
    }
}

fn targets_for_exec_multi(
    hosts: &[String],
    tags: &Option<Vec<String>>,
) -> Vec<(String, Vec<String>)> {
    if let Ok(targets) = expand_exec_targets(hosts, tags) {
        if !targets.is_empty() {
            return targets;
        }
    }

    if hosts.is_empty() {
        return tags
            .clone()
            .unwrap_or_default()
            .into_iter()
            .map(|tag| (format!("tag:{tag}"), vec![tag]))
            .collect();
    }
    let request_tags = tags.clone().unwrap_or_default();
    hosts
        .iter()
        .map(|host| {
            let mut all_tags = host_tags(host);
            for tag in &request_tags {
                if !all_tags.iter().any(|existing| existing == tag) {
                    all_tags.push(tag.clone());
                }
            }
            (host.clone(), all_tags)
        })
        .collect()
}

fn target_host_label(hosts: &[String], tags: &Option<Vec<String>>) -> String {
    if !hosts.is_empty() {
        return hosts.join(",");
    }
    let tag_label = tags
        .clone()
        .unwrap_or_default()
        .into_iter()
        .filter(|tag| !tag.trim().is_empty())
        .map(|tag| format!("tag:{tag}"))
        .collect::<Vec<_>>()
        .join(",");
    if tag_label.is_empty() {
        "no-targets".to_string()
    } else {
        tag_label
    }
}

#[allow(clippy::too_many_arguments)]
async fn authorize_targets(
    auth_scope: &Option<DaemonScope>,
    source: &str,
    targets: &[(String, Vec<String>)],
    fallback_host: &str,
    command: &str,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
) -> Result<Vec<String>, (StatusCode, Json<ErrorBody>)> {
    let mut approved_hosts = Vec::new();
    if targets.is_empty() {
        let (risk, approved) = authorize_command(
            auth_scope,
            source,
            fallback_host,
            &[],
            None,
            command,
            force,
            reason,
            change_id,
        )
        .await?;
        if approved && risk == RiskLevel::High {
            approved_hosts.push(fallback_host.to_string());
        }
        return Ok(approved_hosts);
    }

    for (host, tags) in targets {
        let (risk, approved) = authorize_command(
            auth_scope,
            source,
            host,
            tags,
            None,
            command,
            force,
            reason.clone(),
            change_id.clone(),
        )
        .await?;
        if approved && risk == RiskLevel::High {
            approved_hosts.push(host.clone());
        }
    }
    Ok(approved_hosts)
}

fn write_limit_rejection_audit(
    rejection: &ExecutionLimitRejection,
    source: &str,
    host: &str,
    command: &str,
) {
    let result = ExecResult {
        host: host.to_string(),
        command: command.to_string(),
        exit_code: None,
        stdout: String::new(),
        stderr: format!(
            "execution limit exceeded: {} current={} limit={}",
            rejection.scope, rejection.current, rejection.limit
        ),
        duration_ms: 0,
        risk_level: RiskLevel::Blocked,
        truncated: false,
        dropped_bytes: 0,
        side_effect: None,
        risk_unclassified: false,
    };
    let reason = format!(
        "execution limit exceeded: {} current={} limit={}",
        rejection.scope, rejection.current, rejection.limit
    );
    let _ = append_audit(
        &result,
        RiskLevel::Blocked,
        Some(&reason),
        None,
        Some(source),
    );
    publish_event(
        EventType::LimitRejected,
        serde_json::json!({
            "source": source,
            "host": host,
            "command_preview": preview_text(command, 2048),
            "scope": rejection.scope,
            "current": rejection.current,
            "limit": rejection.limit,
        }),
    );
}

/// Re-read `execution_limits.toml` if it changed since the last check.
///
/// The file is configuration, and every other configuration file in this app is
/// live: `policy.toml` re-reads on an mtime change, so a person who tightens a
/// limit expects it to take effect. Before this, the limiter kept the copy it was
/// constructed with and the only way to apply an edit was to restart the daemon —
/// and nothing said so, so the edit silently did nothing until the next restart.
///
/// A failed read keeps the previous limits rather than failing the request: a
/// malformed file must not turn every exec into a 500, and the old limits are the
/// last ones the operator stated.
fn refresh_execution_limits(limiter: &mut ExecutionLimiter) {
    match load_execution_limits() {
        Ok(config) => {
            if limiter.apply_config(config) {
                tracing::info!("execution limits reloaded from execution_limits.toml");
            }
        }
        Err(error) => {
            tracing::warn!(%error, "execution_limits.toml could not be read; keeping the previous limits");
        }
    }
}

// Start a local container runtime's background service.
//
// Admin-only, like the other control-plane routes: it changes machine state on
// the host the daemon runs on, and a token scoped to a few hosts has no business
// turning a runtime on. The core function is the same one the CLI, the MCP tool
// and the desktop command call.
// PA05 · Container discovery
//
// Read-only queries over the local container runtimes. Listing never starts a
// service and never runs a command inside a container; starting a service
// remains the explicit `POST /containers/start-service` action.

fn no_container_runtime_reason() -> String {
    use agent2ssh::container_runtime::ContainerRuntime;
    let mut choices: Vec<String> = ContainerRuntime::ALL
        .iter()
        .filter(|runtime| runtime.supported_on_host())
        .map(|runtime| {
            format!(
                "{} ({})",
                runtime.display_name(),
                runtime.binary_candidates().join("/")
            )
        })
        .collect();
    if agent2ssh::container_discovery::is_platform_available(
        agent2ssh::container_discovery::ContainerPlatform::K8s,
    ) {
        choices.push("Kubernetes (kubectl)".to_string());
    }
    if choices.is_empty() {
        "no container runtime is supported on this host".to_string()
    } else {
        format!(
            "no container runtime is available on this host; install one of: {}",
            choices.join(", ")
        )
    }
}

fn container_runtimes_response(
    runtimes: Vec<agent2ssh::container_runtime::ContainerRuntimeInfo>,
) -> serde_json::Value {
    let selected = runtimes
        .iter()
        .find(|info| info.selected)
        .map(|info| info.runtime.id().to_string());
    let reason = if selected.is_none() && !runtimes.iter().any(|info| info.available) {
        Some(no_container_runtime_reason())
    } else {
        None
    };
    serde_json::json!({
        "runtimes": runtimes,
        "selected": selected,
        "reason": reason,
    })
}

fn containers_response(
    containers: Vec<agent2ssh::container_discovery::ContainerDiscoveryTarget>,
    any_local_runtime: bool,
    kubernetes_available: bool,
) -> serde_json::Value {
    let reason = if containers.is_empty() && !any_local_runtime && !kubernetes_available {
        Some(no_container_runtime_reason())
    } else {
        None
    };
    serde_json::json!({
        "containers": containers,
        "reason": reason,
    })
}

async fn container_runtimes(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    Ok(Json(container_runtimes_response(
        agent2ssh::container_runtime::infos(),
    )))
}

#[derive(Deserialize, Default)]
struct ContainersQuery {
    #[serde(default, rename = "includeStopped", alias = "include_stopped")]
    include_stopped: Option<bool>,
    #[serde(default)]
    runtime: Option<String>,
}

async fn containers_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Query(query): Query<ContainersQuery>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let include_stopped = query.include_stopped.unwrap_or(false);
    let runtime = query
        .runtime
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string);
    // Reject an unknown filter before spawning any probe.
    agent2ssh::container_discovery::RuntimeFilter::parse(runtime.as_deref())
        .map_err(|error| err(StatusCode::BAD_REQUEST, error))?;
    let probe_runtime = runtime.clone();
    let targets = tokio::task::spawn_blocking(move || {
        agent2ssh::container_discovery::discover_containers(
            include_stopped,
            probe_runtime.as_deref(),
        )
    })
    .await
    .map_err(|error| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("container discovery task failed: {error}"),
        )
    })?
    .map_err(|error| err(StatusCode::BAD_REQUEST, format!("{error:#}")))?;
    let runtimes = agent2ssh::container_runtime::infos();
    let any_local = runtimes.iter().any(|info| info.available);
    let k8s = agent2ssh::container_discovery::is_platform_available(
        agent2ssh::container_discovery::ContainerPlatform::K8s,
    );
    Ok(Json(containers_response(targets, any_local, k8s)))
}

async fn containers_start_service(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ContainerStartBody>,
) -> Result<Json<agent2ssh::container_runtime::ServiceStartOutcome>, (StatusCode, Json<ErrorBody>)>
{
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::container_runtime::start_local_service(body.runtime.as_deref())
        .map(Json)
        .map_err(|error| err(StatusCode::BAD_REQUEST, error.to_string()))
}

#[derive(Debug, serde::Deserialize)]
struct ContainerStartBody {
    #[serde(default)]
    runtime: Option<String>,
}

async fn reject_if_rate_limited(
    state: &AppState,
    source: &str,
    targets: &[(String, Vec<String>)],
    command: &str,
) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    reject_if_rate_limited_for_class(state, ExecutionClass::Exec, source, targets, command).await
}

async fn reject_if_rate_limited_for_class(
    state: &AppState,
    class: ExecutionClass,
    source: &str,
    targets: &[(String, Vec<String>)],
    command: &str,
) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    let mut limiter = state.limiter.lock().await;
    refresh_execution_limits(&mut limiter);
    if let Err(rejection) = limiter.check_batch(class, source, targets) {
        let host = targets
            .iter()
            .map(|(host, _)| host.as_str())
            .collect::<Vec<_>>()
            .join(",");
        write_limit_rejection_audit(&rejection, source, &host, command);
        let mut body = ErrorBody::coded(
            "rate_limited",
            format!(
                "execution limit exceeded: {} current={} limit={}",
                rejection.scope, rejection.current, rejection.limit
            ),
        );
        body.details = Some(Box::new(serde_json::json!({
            "class": class, "scope": rejection.scope, "current": rejection.current,
            "limit": rejection.limit, "retry_after_secs": rejection.retry_after_secs
        })));
        return Err((too_many_requests_status(), Json(body)));
    }
    Ok(())
}

async fn register_limited_session_for_command(
    state: &AppState,
    auth: Option<&AuthContext>,
    source: &str,
    host: &str,
    tags: &[String],
    command: &str,
) -> Result<Uuid, (StatusCode, Json<ErrorBody>)> {
    let id = Uuid::new_v4();
    let mut limiter = state.limiter.lock().await;
    refresh_execution_limits(&mut limiter);
    if let Err(rejection) = limiter.try_register_session(id, source, host, tags) {
        write_limit_rejection_audit(&rejection, source, host, command);
        let visible: Vec<_> = limiter
            .session_usage()
            .into_iter()
            .filter(|session| {
                auth.is_none_or(|auth| scope_allows_observe_host(auth, &session.host))
            })
            .collect();
        let host_sessions: Vec<_> = visible
            .iter()
            .filter(|session| session.host.eq_ignore_ascii_case(host))
            .collect();
        let matching_sessions: Vec<_> = visible
            .iter()
            .filter(|session| {
                let scope = rejection
                    .scope
                    .strip_suffix(" sessions")
                    .unwrap_or(&rejection.scope);
                match scope.split_once(':') {
                    Some(("source", source)) => session.source.eq_ignore_ascii_case(source),
                    Some(("host", host)) => session.host.eq_ignore_ascii_case(host),
                    Some(("tag", tag)) => session
                        .tags
                        .iter()
                        .any(|value| value.eq_ignore_ascii_case(tag)),
                    _ => false,
                }
            })
            .collect();
        return Err((
            too_many_requests_status(),
            Json(ErrorBody {
                error: format!(
                    "execution limit exceeded: {} current={} limit={}",
                    rejection.scope, rejection.current, rejection.limit
                ),
                code: Some("session_limit".into()),
                details: Some(Box::new(
                    serde_json::json!({"scope":rejection.scope,"current":rejection.current,"limit":rejection.limit,"host_sessions":host_sessions,"matching_sessions":matching_sessions}),
                )),
                ..Default::default()
            }),
        ));
    }
    if let Some(auth) = auth {
        limiter.mark_owner(id, auth.principal);
    }
    if command == "terminal_open" {
        limiter.mark_terminal(id);
    }
    Ok(id)
}

// ── Request/Response types ───────────────────────────────────────────────────

#[derive(Deserialize)]
struct PingBody {
    hosts: Vec<String>,
    timeout_secs: Option<u64>,
    expected_routes: Option<Vec<agent2ssh::route_binding::ExpectedRoute>>,
}
#[derive(Deserialize)]
struct ExecBody {
    #[serde(flatten)]
    request: ExecRequest,
    #[serde(default)]
    expected_route: Option<agent2ssh::route_binding::ExpectedRoute>,
}

#[derive(Deserialize)]
struct ExecMultiBody {
    hosts: Vec<String>,
    command: String,
    #[serde(default)]
    force: bool,
    timeout_secs: Option<u64>,
    #[serde(default)]
    tags: Option<Vec<String>>,
    #[serde(default)]
    strategy: Option<BatchStrategy>,
    #[serde(default)]
    strict_preflight: bool,
    #[serde(default)]
    grouped: bool,
    #[serde(default)]
    only_anomalies: bool,
    #[serde(default)]
    expected_routes: Option<Vec<agent2ssh::route_binding::ExpectedRoute>>,
    #[serde(default)]
    reason: Option<String>,
    #[serde(default)]
    change_id: Option<String>,
    #[serde(default)]
    source: Option<String>,
}
#[derive(Deserialize)]
struct ExecCompareBody {
    source: Option<String>,
    hosts: Vec<String>,
    command: String,
    #[serde(default)]
    force: bool,
    timeout_secs: Option<u64>,
    #[serde(default)]
    tags: Option<Vec<String>>,
}
#[derive(Deserialize)]
struct SftpDirBody {
    host: String,
    path: String,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    timeout_secs: Option<u64>,
}
/// Body for `/sftp/rename`, which needs both endpoints.
#[derive(Deserialize)]
struct SftpRenameBody {
    host: String,
    old_path: String,
    new_path: String,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    timeout_secs: Option<u64>,
}
#[derive(Deserialize)]
struct SftpTransferBody<T> {
    #[serde(flatten)]
    request: T,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    timeout_secs: Option<u64>,
}
#[derive(Deserialize)]
struct SessionOpenBody {
    host: String,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    reuse_session_id: Option<Uuid>,
    #[serde(default)]
    expected_route: Option<agent2ssh::route_binding::ExpectedRoute>,
}
#[derive(Deserialize)]
struct SessionWriteBody {
    input: String,
    #[serde(default)]
    force: bool,
    #[serde(default)]
    source: Option<String>,
}
#[derive(Deserialize)]
struct ReadQuery {
    timeout_ms: Option<u64>,
    #[serde(default)]
    source: Option<String>,
}
#[derive(Deserialize)]
struct SourceQuery {
    #[serde(default)]
    source: Option<String>,
}
#[derive(Deserialize)]
struct AuditQuery {
    host: Option<String>,
    risk_level: Option<RiskLevel>,
    exit_code: Option<i32>,
    since: Option<String>,
    until: Option<String>,
    limit: Option<usize>,
    search: Option<String>,
    command_pattern: Option<String>,
    host_env: Option<String>,
    host_role: Option<String>,
    host_owner: Option<String>,
    decision: Option<AuditDecision>,
    agent: Option<String>,
}
#[derive(Deserialize)]
struct AuditExportQuery {
    host: Option<String>,
    risk_level: Option<RiskLevel>,
    exit_code: Option<i32>,
    since: Option<String>,
    until: Option<String>,
    limit: Option<usize>,
    search: Option<String>,
    command_pattern: Option<String>,
    host_env: Option<String>,
    host_role: Option<String>,
    host_owner: Option<String>,
    decision: Option<AuditDecision>,
    agent: Option<String>,
    format: Option<String>,
}
#[derive(Deserialize)]
struct RiskCheckBody {
    command: String,
    #[allow(dead_code)]
    host: Option<String>,
}
#[derive(Deserialize, Clone, Serialize)]
struct PlaybookRunBody {
    playbook: String,
    host: String,
    #[serde(default)]
    force: bool,
    #[serde(default)]
    params: Option<HashMap<String, String>>,
    #[serde(default)]
    reason: Option<String>,
    #[serde(default)]
    change_id: Option<String>,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    run_id: Option<Uuid>,
    /// Optional expected definition from a client that previewed and confirmed
    /// a specific version (capability `playbooks.run_expected`). When present,
    /// the run is refused with 409 unless the stored definition is identical.
    #[serde(default)]
    expected_playbook: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    expected_route: Option<agent2ssh::route_binding::ExpectedRoute>,
    #[serde(skip)]
    route_key: Option<[u8; 32]>,
}
#[derive(Deserialize, Default)]
struct PlaybookDryRunBody {
    /// Legacy: older clients sent the playbook name in the body even though
    /// the route carries it in the path. Accepted only when it matches.
    #[serde(default)]
    playbook: Option<String>,
    #[serde(default)]
    params: Option<HashMap<String, String>>,
    /// Optional expected definition from a client that loaded a specific
    /// version (capability `playbooks.dry_run_expected`). When present, the
    /// preview is refused with 409 unless the stored definition is identical;
    /// the comparison and the resolution then use that one snapshot.
    #[serde(default)]
    expected_playbook: Option<serde_json::Value>,
}
#[derive(Deserialize)]
struct ExecPreviewBody {
    host: Option<String>,
    hosts: Option<Vec<String>>,
    command: String,
    timeout_secs: Option<u64>,
    #[serde(default)]
    tags: Option<Vec<String>>,
}
#[derive(Deserialize, Default)]
struct HealthSnapshotBody {
    expected_instance: Option<Uuid>,
    expected_routes: Option<Vec<agent2ssh::route_binding::ExpectedRoute>>,
    #[serde(default)]
    hosts: Option<Vec<String>>,
    timeout_secs: Option<u64>,
}
#[derive(Deserialize)]
struct GateUpdateBody {
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    reason: Option<String>,
}
#[derive(Serialize)]
struct RiskCheckResult {
    risk_level: RiskLevel,
    matched_rule: Option<String>,
}
#[derive(Debug, Serialize)]
struct OkBody {
    ok: bool,
}
#[derive(Serialize)]
struct IdBody {
    id: String,
}
#[derive(Serialize)]
struct SessionListItem {
    id: String,
    host: String,
}
#[derive(Serialize)]
struct OutputBody {
    output: String,
}

// ── Handlers ─────────────────────────────────────────────────────────────────

/// Non-persistent identity for an approval confirmation, even if its request
/// and credentials were restored from the same profile after a restart.
static APPROVAL_INSTANCE: std::sync::LazyLock<Uuid> = std::sync::LazyLock::new(Uuid::new_v4);
const EXPECTED_APPROVAL_INSTANCE: &str = "x-agent2ssh-approval-instance";

async fn health(
    Extension(local): Extension<host_privileges::LocalManagement>,
) -> Json<serde_json::Value> {
    let config_ok = config_dir().map(|d| d.exists()).unwrap_or(false);
    let mut response = serde_json::json!({
        "ok": true,
        "version": env!("CARGO_PKG_VERSION"),
        "uptime_secs": uptime_secs(),
        "config_dir_available": config_ok,
        "embedded_ssh_available": true,
        "embedded_keygen_available": true,
        "ssh_available": true,
        "capabilities": ["sftp.terminal", "secrets.unlock", "hosts.write", "hosts.import_path", "hosts.fingerprint", "keys.manage", "passphrase-cache.write",
                         "host-groups.write", "proxies.write", "keys.delete", "known-hosts.import", "known-hosts.system-forget",
                         "secrets.change-password", "forwards.stats", "forwards.control", "forwards.control.save_current", "netcatty.import", "netcatty.incremental", "sftp.batch", "sftp.terminal.read", "sftp.terminal.advanced", "sftp.terminal.client_stream", "sftp.terminal.client_stream_recovery", "sftp.terminal.resume", "sftp.terminal.large_download", "sftp.retained", "sftp.content", "sftp.content.bound_route", "sftp.metadata", "sftp.file_ops", "sftp.managed_transfers", "sftp.managed_exchange", "sftp.managed_exchange_same_host", "sftp.managed_exchange_tree", "sftp.managed_batch_preview", "sftp.mkdir_exclusive", "sftp.transfer_receipts", "exec.tasks", "exec.multi_grouped", "exec.multi_tasks", "exec.multi_task_receipts", "sessions.usage", "connections.reconnect", "playbooks.runtime_variables", "playbooks.runs", "playbooks.run_receipts", "snippets.params", "sftp.batch.stop_on_error", "sftp.terminal.editor", "sftp.batch.bound_route",
                         "playbooks.write", "playbooks.documents_checked", "playbooks.run_expected",
                         "playbooks.dry_run_expected", "redact.clipboard", "sftp.terminal.directory_copy", "sftp.terminal.client_directory", "sftp.browser.attach",
                         "config.snapshots", "config.templates", "webdav.sync", "webdav.expected_target", "webdav.host_context.v1",
                         "containers.discover", "containers.capture-target", "integrations.mcp",
                         "integrations.skills", "integrations.guided", "cli.path",
                         "approval.mode", "local-environments.list", "local-environments.shells", "exec.bound_routes", "exec.tasks.bound_routes", "exec.tasks.batch_lookup",
                         "webhook.test", "webhook.status", "approval.notification_instance", "remote.workflow", "remote.workflow.metrics", "health.collect.bound_routes", "terminal.bound_route", "approval.policy_editor", "remote.workflow.non_file", remote_workflow::APPROVAL_REWRITE_CAPABILITY,
                         "remote.workflow.container_actions", remote_workflow::service_settings::CAPABILITY, remote_workflow::management::CAPABILITY, remote_workflow::service_management::CAPABILITY, "hosts.remove_by_name", remote_workflow::ADVANCED_CAPABILITY, "remote.workflow.managed_transfers", "sftp.exchange.restart", remote_workflow::management::PRIVATE_CAPABILITY, remote_workflow::management::CONNECTION_CONTROL_CAPABILITY, remote_workflow::activity::CAPABILITY, "remote.workflow.session_usage", remote_workflow::service_settings::EXTENDED],
        "instance_id": *APPROVAL_INSTANCE,
        "pid": std::process::id(),
        // Which config directory this daemon serves. A stop decision is made on
        // a PID read from *a* config dir, and the listener that answers may
        // belong to a daemon serving a different one; naming it here is what the
        // stop path can compare before it asks for a shutdown (K14).
        "config_dir": serving_config_dir(),
    });
    let capabilities = response["capabilities"].as_array_mut().unwrap();
    capabilities.extend(
        [
            LOCAL_EXEC_CWD_CAPABILITY,
            RESIDENT_CWD_CAPABILITY,
            LOCAL_ENVIRONMENT_INFO_CAPABILITY,
            agent2ssh::resident_session::COMMAND_STATUS_CAPABILITY,
            REUSE_CAPABILITY,
            agent2ssh::local_exec::LOCAL_TASKS_CAPABILITY,
        ]
        .map(serde_json::Value::from),
    );
    capabilities.push(agent2ssh::privilege_contract::EXEC_CAPABILITY.into());
    capabilities.push(webdav_dataset::CAPABILITY.into());
    if local.0 {
        capabilities.push(agent2ssh::privilege_contract::HOSTS_CAPABILITY.into());
        capabilities.push(agent2ssh::host_context::routes::CONTEXT_CAPABILITY.into());
        capabilities.push(agent2ssh::host_context::routes::MEMORY_CAPABILITY.into());
    }
    response["privilege_methods"] =
        serde_json::json!(exec_tasks::managed::standard_ssh_methods(local.0));
    if let Err(problem) = local_pty::availability() {
        response["local_terminal_problem"] = problem.into();
    } else {
        response["capabilities"]
            .as_array_mut()
            .unwrap()
            .push("terminal.local".into());
        #[cfg(any(target_os = "macos", windows))]
        response["capabilities"]
            .as_array_mut()
            .unwrap()
            .push("terminal.local.environments".into());
        #[cfg(target_os = "macos")]
        response["capabilities"]
            .as_array_mut()
            .unwrap()
            .push("terminal.local.start_directory".into());
    }
    Json(response)
}

async fn metrics() -> Json<serde_json::Value> {
    Json(serde_json::json!({
        "ssh_auto_reuse": agent2ssh::connection::auto_reuse_metrics(),
        "requests_total": REQUEST_COUNT.load(Ordering::Relaxed),
        "exec_total": EXEC_COUNT.load(Ordering::Relaxed),
        "exec_blocked_total": EXEC_BLOCKED_COUNT.load(Ordering::Relaxed),
        "exec_total_duration_ms": EXEC_TOTAL_DURATION_MS.load(Ordering::Relaxed),
        "approvals_total": APPROVAL_COUNT.load(Ordering::Relaxed),
    }))
}

async fn gate_status(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<ExecutionGateStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    load_execution_gate().map(Json).map_err(|e| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("failed to load execution gate: {e}"),
        )
    })
}

async fn gate_pause(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<GateUpdateBody>,
) -> Result<Json<ExecutionGateStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let source = source_or_env(body.source, "daemon");
    let status = save_execution_gate(ExecutionGateMode::Paused, Some(source.clone()), body.reason)
        .map_err(|e| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("failed to pause execution gate: {e}"),
            )
        })?;
    publish_event(
        EventType::GateChanged,
        serde_json::json!({
            "source": source,
            "mode": status.mode.to_string(),
            "reason": status.reason,
            "updated_at": status.updated_at,
        }),
    );
    Ok(Json(status))
}

async fn gate_resume(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<GateUpdateBody>,
) -> Result<Json<ExecutionGateStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let source = source_or_env(body.source, "daemon");
    let status = save_execution_gate(ExecutionGateMode::Active, Some(source.clone()), body.reason)
        .map_err(|e| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("failed to resume execution gate: {e}"),
            )
        })?;
    publish_event(
        EventType::GateChanged,
        serde_json::json!({
            "source": source,
            "mode": status.mode.to_string(),
            "reason": status.reason,
            "updated_at": status.updated_at,
        }),
    );
    Ok(Json(status))
}

async fn list_hosts(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<HostProfile>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    list_hosts_core()
        .map(|hosts| {
            Json(
                hosts
                    .into_iter()
                    .filter(|host| {
                        auth.scope.as_ref().is_none_or(|scope| {
                            daemon_scope_allows_host(scope, &host.name, &host.tags)
                        })
                    })
                    .map(HostProfile::redacted_for_transport)
                    .collect(),
            )
        })
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

async fn add_host(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(host): Json<HostProfile>,
) -> Result<Json<HostProfile>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    add_host_core(host)
        .map(|host| Json(host.redacted_for_transport()))
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum HostWriteIntent {
    Create,
    Update,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HostWriteBody {
    intent: HostWriteIntent,
    original_name: Option<String>,
    expected: Option<HostProfile>,
    host: HostProfile,
}

async fn put_host(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<HostWriteBody>,
) -> Result<Json<HostProfile>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    match body.intent {
        HostWriteIntent::Create if body.original_name.is_some() || body.expected.is_some() => {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "create requires no original_name or expected snapshot",
            ));
        }
        HostWriteIntent::Update
            if body
                .original_name
                .as_deref()
                .is_none_or(|name| name.trim().is_empty()) =>
        {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "update requires original_name",
            ));
        }
        _ => {}
    }
    tokio::task::spawn_blocking(move || {
        write_host_core(
            body.original_name.as_deref(),
            body.expected.as_ref(),
            body.host,
        )
        .map(|host| Json(host.redacted_for_transport()))
        .map_err(|error| {
            let status = match error.downcast_ref::<HostWriteError>() {
                Some(HostWriteError::Conflict(_)) => StatusCode::CONFLICT,
                Some(HostWriteError::Missing(_)) => StatusCode::NOT_FOUND,
                Some(HostWriteError::Invalid(_)) | None => StatusCode::BAD_REQUEST,
            };
            err(status, error)
        })
    })
    .await
    .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?
}

async fn list_host_groups(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<HostGroup>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    list_host_groups_core()
        .map(Json)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

#[derive(Serialize)]
struct ProxyView {
    id: String,
    name: String,
    protocol: ProxyProtocol,
    host: String,
    port: u16,
    username: Option<String>,
}

impl From<ProxyProfile> for ProxyView {
    fn from(proxy: ProxyProfile) -> Self {
        Self {
            id: proxy.id,
            name: proxy.name,
            protocol: proxy.protocol,
            host: proxy.host,
            port: proxy.port,
            username: proxy.username,
        }
    }
}

async fn list_proxies(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<ProxyView>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    list_proxies_core()
        .map(|proxies| Json(proxies.into_iter().map(ProxyView::from).collect()))
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

#[derive(Serialize)]
struct RemovedBody {
    removed: bool,
}

async fn save_host_group(
    Extension(auth): Extension<AuthContext>,
    Json(group): Json<HostGroup>,
) -> Result<Json<HostGroup>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    run_management(move || {
        let group = save_host_group_core(group).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
        record_credential_management("host group saved", Some(&group.id));
        Ok(Json(group))
    })
    .await
}

async fn delete_host_group(
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<RemovedBody>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    run_management(move || {
        let removed =
            delete_host_group_by_id_core(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
        if removed {
            record_credential_management("host group deleted", Some(&id));
        }
        Ok(Json(RemovedBody { removed }))
    })
    .await
}

fn proxy_write_error(error: anyhow::Error) -> CredentialError {
    let status = if error.is::<HostWriteError>() {
        StatusCode::CONFLICT
    } else {
        StatusCode::BAD_REQUEST
    };
    err(status, error)
}

async fn save_proxy(
    Extension(auth): Extension<AuthContext>,
    Json(proxy): Json<ProxyProfile>,
) -> Result<Json<ProxyView>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    run_management(move || {
        let proxy = write_proxy_core(proxy).map_err(proxy_write_error)?;
        record_credential_management("proxy profile saved", Some(&proxy.id));
        Ok(Json(proxy.into()))
    })
    .await
}

async fn delete_proxy(
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<RemovedBody>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    run_management(move || {
        let removed = delete_proxy_with_credentials_core(&id).map_err(proxy_write_error)?;
        if removed {
            record_credential_management("proxy profile deleted", Some(&id));
        }
        Ok(Json(RemovedBody { removed }))
    })
    .await
}

/// `DELETE /hosts/{name}`.
///
/// Three outcomes, three answers — the point of this handler:
///
/// - **200** the host is gone and nothing it owned is left behind;
/// - **404** there is no such host. This is the *only* meaning of 404 here, and
///   the `code` field says so (`host_missing`);
/// - **409** the deletion was refused before anything was written, either
///   because a jump reference blocks it or because the credential store is
///   locked and the host's credentials cannot be cleared.
///
/// Anything else is a **5xx**. Before this change every non-`HostWriteError`
/// was mapped to 404, so a failed config write and a host that never existed
/// looked identical to a client.
///
/// The body always carries a machine-readable `code` so a client never has to
/// match English prose.
async fn remove_host(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(name): Path<String>,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    remove_unreferenced_host_core(&name)
        .map(|_| Json(OkBody { ok: true }))
        .map_err(host_removal_error)
}

fn host_removal_error(error: anyhow::Error) -> (StatusCode, Json<ErrorBody>) {
    match error.downcast_ref::<HostWriteError>() {
        Some(HostWriteError::Missing(_)) => (
            StatusCode::NOT_FOUND,
            Json(ErrorBody::coded("host_missing", error)),
        ),
        Some(HostWriteError::Conflict(message)) => {
            // Two conflicts are worth distinguishing without prose: a jump
            // reference, and a locked credential store. The message is the
            // only place that difference exists today, so it is classified
            // here once rather than by every client.
            let code = if message.contains("jump host") {
                "host_referenced"
            } else if message.contains("credential store") || message.contains("credentials") {
                "host_credentials_locked"
            } else {
                "host_conflict"
            };
            (StatusCode::CONFLICT, Json(ErrorBody::coded(code, error)))
        }
        Some(HostWriteError::Invalid(_)) | None => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(ErrorBody::coded("host_removal_failed", error)),
        ),
    }
}

async fn host_policy(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(name): Path<String>,
) -> Result<Json<HostPolicySummary>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    if !scope_allows_observe_host(&auth, &name) {
        return Err(err(
            StatusCode::FORBIDDEN,
            format!("token scope does not allow host '{name}'"),
        ));
    }
    host_policy_summary(&name)
        .await
        .map(Json)
        .map_err(|e| err(StatusCode::NOT_FOUND, e))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HostImportBody {
    path: Option<String>,
}

async fn import_config(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
    bytes: Bytes,
) -> Result<Json<Vec<HostProfile>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let path = if bytes.is_empty() {
        None
    } else {
        serde_json::from_slice::<serde_json::Value>(&bytes)
            .ok()
            .filter(serde_json::Value::is_object)
            .and_then(|body| serde_json::from_value::<HostImportBody>(body).ok())
            .ok_or_else(|| {
                err(
                    StatusCode::BAD_REQUEST,
                    "expected a JSON object with optional path",
                )
            })?
            .path
    };
    let path = if path.is_none() && headers.contains_key(remote_workflow::INSTANCE_HEADER) {
        let file = dirs::home_dir()
            .ok_or_else(|| {
                err(
                    StatusCode::BAD_REQUEST,
                    "Peer home directory is unavailable",
                )
            })?
            .join(".ssh")
            .join("config");
        Some(file.into_os_string().into_string().map_err(|_| {
            err(
                StatusCode::BAD_REQUEST,
                "Peer default SSH config path is not representable",
            )
        })?)
    } else {
        path
    };
    if let Some(path) = path.as_deref() {
        if path.trim().is_empty() || !std::path::Path::new(path).is_absolute() {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "import path must be an absolute file path",
            ));
        }
        if !std::path::Path::new(path).is_file() {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "selected SSH config file is unavailable",
            ));
        }
    }
    tokio::task::spawn_blocking(move || {
        import_ssh_config_core(path.as_deref())
            .map(|hosts| {
                Json(
                    hosts
                        .into_iter()
                        .map(HostProfile::redacted_for_transport)
                        .collect(),
                )
            })
            .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
    })
    .await
    .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct NetcattyImportBody {
    path: String,
    #[serde(default, rename = "dryRun", alias = "dry_run")]
    dry_run: bool,
    #[serde(default)]
    service: Option<String>,
    #[serde(default, rename = "skipCredentials", alias = "skip_credentials")]
    skip_credentials: bool,
    #[serde(default)]
    incremental: bool,
    #[serde(default, rename = "expectedPlan", alias = "expected_plan")]
    expected_plan: Option<String>,
    #[serde(default, rename = "selectedIndices", alias = "selected_indices")]
    selected_indices: Option<Vec<usize>>,
    #[serde(default, rename = "overwriteConflicts", alias = "overwrite_conflicts")]
    overwrite_conflicts: Vec<usize>,
    #[serde(default, rename = "copyConflicts", alias = "copy_conflicts")]
    copy_conflicts: Vec<usize>,
}

fn netcatty_import_error(error: anyhow::Error) -> CredentialError {
    use agent2ssh::netcatty_import::ImportCredentialError;

    if error.is::<agent2ssh::netcatty_import::ImportPlanChanged>() {
        return (
            StatusCode::CONFLICT,
            Json(ErrorBody::coded("import_plan_changed", error)),
        );
    }
    if let Some(problem) = error.downcast_ref::<ImportCredentialError>() {
        let code = match problem {
            ImportCredentialError::Disabled => "credential_automatic_disabled",
            ImportCredentialError::KeyUnavailable => "credential_key_unavailable",
            ImportCredentialError::LegacyLocked => "credential_legacy_locked",
            ImportCredentialError::MismatchedPair => "credential_pair_mismatch",
        };
        return (StatusCode::CONFLICT, Json(ErrorBody::coded(code, problem)));
    }
    if error.is::<agent2ssh::secrets::UnlockConflict>() {
        return (
            StatusCode::CONFLICT,
            Json(ErrorBody::coded("credential_store_changed", error)),
        );
    }
    err(StatusCode::BAD_REQUEST, format!("{error:#}"))
}

async fn import_netcatty(
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<NetcattyImportBody>,
) -> Result<Json<ImportReport>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let source = std::path::Path::new(&body.path);
    if body.path.trim().is_empty() || !source.is_absolute() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Netcatty backup path must be an absolute file path",
        ));
    }
    if !source.is_file() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "selected Netcatty backup file is unavailable",
        ));
    }
    let options = ImportOptions {
        service: body.service,
        local_state: None,
        dry_run: body.dry_run,
        skip_credentials: body.skip_credentials,
        incremental: body.incremental,
        expected_plan: body.expected_plan,
        selected_indices: body.selected_indices,
        overwrite_conflicts: body.overwrite_conflicts,
        copy_conflicts: body.copy_conflicts,
    };
    let path = body.path;
    run_management(move || {
        import_netcatty_core(std::path::Path::new(&path), &options)
            .map(Json)
            .map_err(netcatty_import_error)
    })
    .await
}

fn ensure_fingerprint_target(name: &str) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    agent2ssh::session::resolve_host(name)
        .map(|_| ())
        .map_err(|e| err(StatusCode::NOT_FOUND, e))
}

async fn probe_host(
    Extension(auth): Extension<AuthContext>,
    Path(name): Path<String>,
) -> Result<Json<HostFingerprintStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    tokio::task::spawn_blocking(move || {
        ensure_fingerprint_target(&name)?;
        get_host_fingerprint_status_core(&name, 10)
            .map(Json)
            .map_err(|e| err(StatusCode::BAD_REQUEST, e))
    })
    .await
    .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?
}

// A present (possibly null) field distinguishes first sight from a client
// that forgot to provide the saved value it confirmed.
fn required_nullable_string<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<String>, D::Error> {
    Option::<String>::deserialize(deserializer)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HostTrustBody {
    address: String,
    #[serde(deserialize_with = "required_nullable_string")]
    expected_fingerprint_sha256: Option<String>,
    host_key_algorithm: String,
    fingerprint_sha256: String,
}

async fn trust_host(
    Extension(auth): Extension<AuthContext>,
    Path(name): Path<String>,
    Json(body): Json<HostTrustBody>,
) -> Result<Json<HostFingerprintStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    tokio::task::spawn_blocking(move || {
        ensure_fingerprint_target(&name)?;
        confirm_host_fingerprint_core(
            &name,
            &body.address,
            body.expected_fingerprint_sha256.as_deref(),
            &body.host_key_algorithm,
            &body.fingerprint_sha256,
            10,
        )
        .map(Json)
        .map_err(|e| {
            if e.is::<FingerprintConflict>() {
                return err(StatusCode::CONFLICT, e);
            }
            err(StatusCode::BAD_REQUEST, e)
        })
    })
    .await
    .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?
}

// ── Managed keys and daemon-local SSH passphrases ────────────────────────────

async fn list_managed_keys(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<ManagedKeyInventoryEntry>>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    tokio::task::spawn_blocking(|| {
        list_keys_with_references_core()
            .map(Json)
            .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))
    })
    .await
    .map_err(|_| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "key worker did not finish",
        )
    })?
}

#[derive(Serialize)]
struct DefaultKeyAlgorithm {
    algorithm: KeyAlgorithm,
}

async fn default_key_algorithm(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<DefaultKeyAlgorithm>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    Ok(Json(DefaultKeyAlgorithm {
        algorithm: KeyAlgorithm::default_for_build(),
    }))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct GenerateKeyBody {
    name: String,
    comment: Option<String>,
    algorithm: Option<KeyAlgorithm>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ImportKeyBody {
    source_path: String,
    name: Option<String>,
}

fn record_credential_management(operation: &'static str, target: Option<&str>) {
    let _ = append_diagnostic_log(
        "info",
        "daemon",
        operation,
        target.map(|name| serde_json::json!({ "target": name })),
    );
}

async fn run_management<T: Send + 'static>(
    work: impl FnOnce() -> Result<Json<T>, CredentialError> + Send + 'static,
) -> Result<Json<T>, CredentialError> {
    tokio::task::spawn_blocking(work).await.map_err(|_| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "management worker did not finish",
        )
    })?
}

fn key_write_error(error: anyhow::Error) -> CredentialError {
    let status = if error.is::<KeyNameConflict>() {
        StatusCode::CONFLICT
    } else {
        StatusCode::BAD_REQUEST
    };
    err(status, error)
}

async fn generate_managed_key(
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<GenerateKeyBody>,
) -> Result<Json<SshKeyInfo>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let key = tokio::task::spawn_blocking(move || {
        let algorithm = body
            .algorithm
            .unwrap_or_else(KeyAlgorithm::default_for_build);
        generate_key_core_with(&body.name, body.comment.as_deref(), algorithm)
    })
    .await
    .map_err(|_| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "key worker did not finish",
        )
    })?
    .map_err(key_write_error)?;
    record_credential_management("managed SSH key generated", Some(&key.name));
    Ok(Json(key))
}

async fn import_managed_key(
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ImportKeyBody>,
) -> Result<Json<SshKeyInfo>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    if !std::path::Path::new(&body.source_path).is_absolute() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "key source must be an absolute file path",
        ));
    }
    let key = tokio::task::spawn_blocking(move || {
        import_key_core(&body.source_path, body.name.as_deref())
    })
    .await
    .map_err(|_| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "key worker did not finish",
        )
    })?
    .map_err(key_write_error)?;
    record_credential_management("managed SSH key copied", Some(&key.name));
    Ok(Json(key))
}

async fn delete_managed_key(
    Extension(auth): Extension<AuthContext>,
    Path(name): Path<String>,
) -> Result<Json<RemovedBody>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    run_management(move || {
        delete_unreferenced_key_core(&name).map_err(|error| {
            let status = match error.downcast_ref::<KeyDeleteError>() {
                Some(KeyDeleteError::Missing(_)) => StatusCode::NOT_FOUND,
                Some(KeyDeleteError::Referenced { .. }) => StatusCode::CONFLICT,
                None => StatusCode::BAD_REQUEST,
            };
            err(status, error)
        })?;
        record_credential_management("managed SSH key deleted", Some(&name));
        Ok(Json(RemovedBody { removed: true }))
    })
    .await
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct KnownHostsImportBody {
    path: Option<String>,
    #[serde(default)]
    preview: bool,
}

async fn import_known_hosts(
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<KnownHostsImportBody>,
) -> Result<Json<KnownHostImportSummary>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    if body
        .path
        .as_deref()
        .is_some_and(|path| !std::path::Path::new(path).is_absolute())
    {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "known_hosts source must be an absolute file path",
        ));
    }
    run_management(move || {
        let summary = inspect_openssh_import(body.path.as_deref(), body.preview)
            .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
        if !body.preview {
            record_credential_management("OpenSSH host trust imported", None);
        }
        Ok(Json(summary))
    })
    .await
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SystemKnownHostBody {
    host_name: String,
    port: Option<u16>,
    expected_path: std::path::PathBuf,
    confirm_revision: Option<String>,
}

async fn forget_system_known_host(
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SystemKnownHostBody>,
) -> Result<Json<SystemKnownHostChange>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    run_management(move || {
        let result = change_system_known_host(
            &body.host_name,
            body.port.unwrap_or(22),
            &body.expected_path,
            body.confirm_revision.as_deref(),
        )
        .map_err(|error| {
            let status = if error.is::<KnownHostScopeConflict>() {
                StatusCode::CONFLICT
            } else if error
                .downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound)
            {
                StatusCode::NOT_FOUND
            } else {
                StatusCode::BAD_REQUEST
            };
            err(status, error)
        })?;
        if body.confirm_revision.is_some() {
            record_credential_management(
                "OpenSSH host trust removal confirmed",
                Some(&body.host_name),
            );
        }
        Ok(Json(result))
    })
    .await
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CachePassphraseBody {
    passphrase: String,
}

async fn remember_host_passphrase(
    Extension(auth): Extension<AuthContext>,
    Path(host): Path<String>,
    bytes: Bytes,
) -> Result<Json<OkBody>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let body = serde_json::from_slice::<CachePassphraseBody>(&bytes).map_err(|_| {
        err(
            StatusCode::BAD_REQUEST,
            "expected a JSON object with a passphrase string",
        )
    })?;
    drop(bytes);
    let passphrase = zeroize::Zeroizing::new(body.passphrase);
    if passphrase.is_empty() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "SSH key passphrase must not be empty",
        ));
    }
    let host = tokio::task::spawn_blocking(move || {
        let unavailable = |_| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "host store is unavailable",
            )
        };
        let _lock = store_write_lock().map_err(unavailable)?;
        // Keep the existence check and cache write ordered with alias edits.
        if !load_config()
            .map_err(unavailable)?
            .hosts
            .iter()
            .any(|entry| entry.name == host)
        {
            return Err(err(
                StatusCode::NOT_FOUND,
                format!("unknown host profile: {host}"),
            ));
        }
        passphrase_cache_set(&format!("host:{host}"), &passphrase);
        Ok(host)
    })
    .await
    .map_err(|_| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "passphrase worker did not finish",
        )
    })??;
    record_credential_management("SSH key passphrase remembered for daemon", Some(&host));
    Ok(Json(OkBody { ok: true }))
}

async fn forget_host_passphrase(
    Extension(auth): Extension<AuthContext>,
    Path(host): Path<String>,
) -> Result<Json<OkBody>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    passphrase_cache_evict(&format!("host:{host}"));
    record_credential_management("SSH key passphrase removed from daemon cache", Some(&host));
    Ok(Json(OkBody { ok: true }))
}

async fn clear_passphrases(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<OkBody>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    passphrase_cache_clear();
    record_credential_management("daemon SSH key passphrase cache cleared", None);
    Ok(Json(OkBody { ok: true }))
}

// ── Command snippets ────────────────────────────────────────────────────────

async fn list_snippets(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<Vec<Snippet>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    load_snippets().map(Json).map_err(|error| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("failed to load snippets: {error}"),
        )
    })
}

async fn save_snippet(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(snippet): Json<Snippet>,
) -> Result<Json<Vec<Snippet>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::snippets::upsert_snippet(snippet)
        .map(Json)
        .map_err(|error| {
            err(
                StatusCode::BAD_REQUEST,
                format!("failed to save snippet: {error}"),
            )
        })
}

#[derive(Deserialize)]
struct SnippetRunBody {
    name: String,
    #[serde(default)]
    hosts: Vec<String>,
    #[serde(default)]
    params: HashMap<String, String>,
    #[serde(default)]
    preview: bool,
    #[serde(default)]
    force: bool,
    timeout_secs: Option<u64>,
    source: Option<String>,
    reason: Option<String>,
    expected_snippet: Option<Snippet>,
    #[serde(default)]
    expected_routes: Option<Vec<agent2ssh::route_binding::ExpectedRoute>>,
}

async fn snippet_run(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SnippetRunBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    let (snippet, command) = agent2ssh::snippets::resolve_snippet(&body.name, &body.params)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    if body
        .expected_snippet
        .as_ref()
        .is_some_and(|expected| expected != &snippet)
    {
        return Err(err(StatusCode::CONFLICT, "snippet changed since preview"));
    }
    if body.preview {
        return Ok(Json(
            serde_json::json!({"snippet":snippet,"command":command,"preview":true}),
        ));
    }
    let run_id = Uuid::new_v4();
    let reason = format!(
        "snippet={} run_id={run_id} {}",
        snippet.name,
        body.reason.unwrap_or_default()
    );
    let Json(result) = exec_multi(
        State(s),
        Extension(auth),
        Json(ExecMultiBody {
            hosts: body.hosts,
            command,
            force: body.force,
            timeout_secs: body.timeout_secs,
            tags: None,
            strategy: None,
            strict_preflight: true,
            grouped: false,
            only_anomalies: false,
            expected_routes: body.expected_routes,
            reason: Some(reason),
            change_id: None,
            source: body.source,
        }),
    )
    .await?;
    Ok(Json(
        serde_json::json!({"run_id":run_id,"snippet":snippet.name,"result":result}),
    ))
}

async fn delete_snippet(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(name): Path<String>,
) -> Result<Json<bool>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    remove_snippet(&name).map(Json).map_err(|error| {
        err(
            StatusCode::BAD_REQUEST,
            format!("failed to delete snippet: {error}"),
        )
    })
}

// ── A24 / B24 / A22: the configuration lifecycles, over HTTP ────────────────
//
// These are the three rule/algorithm lifecycles the desktop commands wrap,
// reached over HTTP so that `agent2ssh --daemon <alias> redact …` — or any other
// client — can manage the configuration of the machine it is talking to. None of
// them builds a command string, so there is no risk classification and no
// approval gate. The one gate is `force` on a removal, and it is asked here as
// well as in the CLI and the MCP server because a client that speaks HTTP
// directly passes through neither of the other two.
//
// The removals take their identity in the body rather than in the path. A
// redaction rule's identity is a regular expression — `/redact/rules/:pattern`
// would have to survive percent-encoding `(?i)password` — and `/snippets/{name}`
// only works because a snippet name is a name.

#[derive(Debug, serde::Deserialize)]
struct RedactAddBody {
    pattern: String,
    replacement: String,
}

#[derive(Debug, serde::Deserialize)]
struct RedactUpdateBody {
    /// The pattern that identifies the rule being replaced.
    pattern: String,
    replacement: String,
    /// Renames the rule when present; the pattern is kept otherwise.
    #[serde(default)]
    new_pattern: Option<String>,
}

#[derive(Debug, serde::Deserialize)]
struct RedactDeleteBody {
    pattern: String,
    #[serde(default)]
    force: bool,
}

#[derive(Debug, serde::Deserialize)]
struct HighlightDeleteBody {
    keyword: String,
    #[serde(default)]
    force: bool,
}

#[derive(Debug, serde::Deserialize)]
struct HighlightUpdateBody {
    /// The keyword that identifies the rule being replaced.
    keyword: String,
    /// The rule as it should be afterwards.
    rule: HighlightRule,
}

/// The 400 for a removal that did not ask for one.
fn force_required(subject: &str, consequence: &str) -> (StatusCode, Json<ErrorBody>) {
    err(
        StatusCode::BAD_REQUEST,
        format!(
            "refusing to remove '{subject}' without force: true — {consequence}. \
             POST to .../reset restores the built-in set."
        ),
    )
}

async fn redact_rules_list(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<Vec<RedactRuleInfo>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    Ok(Json(list_redact_rules()))
}

async fn redact_rules_add(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<RedactAddBody>,
) -> Result<Json<Vec<RedactRuleInfo>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    insert_redact_rule(&body.pattern, &body.replacement)
        .map(Json)
        .map_err(|error| err(StatusCode::BAD_REQUEST, error.to_string()))
}

async fn redact_rules_update(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<RedactUpdateBody>,
) -> Result<Json<Vec<RedactRuleInfo>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let pattern = body.new_pattern.as_deref().unwrap_or(&body.pattern);
    update_redact_rule(&body.pattern, pattern, &body.replacement)
        .map(Json)
        .map_err(|error| err(StatusCode::BAD_REQUEST, error.to_string()))
}

async fn redact_rules_delete(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<RedactDeleteBody>,
) -> Result<Json<Vec<RedactRuleInfo>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    if !body.force {
        return Err(force_required(
            &body.pattern,
            "that class of secret stops being redacted everywhere this instance writes",
        ));
    }
    delete_redact_rule(&body.pattern)
        .map(Json)
        .map_err(|error| err(StatusCode::BAD_REQUEST, error.to_string()))
}

async fn redact_rules_reset(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<RedactRuleInfo>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    reset_default_rules()
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error.to_string()))?;
    Ok(Json(list_redact_rules()))
}

// PA14 · Copy redaction
//
// Distinct from `/redact/rules`: this endpoint applies the copy-specific
// rules in `copy_redact_rules.json` (seeded once, editable by the user), not
// the audit/log redaction rules managed through `/redact/rules`. Neither the
// request text nor the redacted result is logged, audited, or echoed in an
// error: a failure names only the rule file being unavailable.

const REDACT_CLIPBOARD_MAX_BYTES: usize = 1024 * 1024;

#[derive(Deserialize)]
struct RedactClipboardBody {
    text: String,
}

async fn redact_clipboard(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<RedactClipboardBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    if body.text.len() > REDACT_CLIPBOARD_MAX_BYTES {
        return Err((
            StatusCode::PAYLOAD_TOO_LARGE,
            Json(ErrorBody::coded(
                "payload_too_large",
                format!("text exceeds the {REDACT_CLIPBOARD_MAX_BYTES} byte limit"),
            )),
        ));
    }
    match agent2ssh::copy_redact::try_redact_for_clipboard(&body.text) {
        Ok(redacted) => Ok(Json(serde_json::json!({ "redacted": redacted }))),
        Err(_) => Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(ErrorBody::coded(
                "redact_rules_unavailable",
                "copy redaction rules are unavailable; abort the clipboard copy",
            )),
        )),
    }
}

async fn highlight_rules_list(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<Vec<HighlightRule>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    Ok(Json(list_highlight_rules()))
}

async fn highlight_rules_add(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(rule): Json<HighlightRule>,
) -> Result<Json<Vec<HighlightRule>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    insert_highlight_rule(rule)
        .map(Json)
        .map_err(|error| err(StatusCode::BAD_REQUEST, error.to_string()))
}

async fn highlight_rules_update(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<HighlightUpdateBody>,
) -> Result<Json<Vec<HighlightRule>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    update_highlight_rule(&body.keyword, body.rule)
        .map(Json)
        .map_err(|error| err(StatusCode::BAD_REQUEST, error.to_string()))
}

async fn highlight_rules_delete(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<HighlightDeleteBody>,
) -> Result<Json<Vec<HighlightRule>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    if !body.force {
        return Err(force_required(
            &body.keyword,
            "the terminal stops painting matches for it",
        ));
    }
    delete_highlight_rule(&body.keyword)
        .map(Json)
        .map_err(|error| err(StatusCode::BAD_REQUEST, error.to_string()))
}

async fn highlight_rules_reset(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<HighlightRule>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    reset_highlight_rules()
        .map(Json)
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error.to_string()))
}

async fn algo_prefs_get(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<AlgoPrefsState>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    Ok(Json(AlgoPrefsState::snapshot()))
}

async fn algo_prefs_set(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(prefs): Json<SshAlgoPrefs>,
) -> Result<Json<AlgoPrefsState>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    save_algo_prefs(&prefs).map_err(|error| err(StatusCode::BAD_REQUEST, error.to_string()))?;
    Ok(Json(AlgoPrefsState::snapshot()))
}

async fn algo_prefs_clear(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<AlgoPrefsState>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    reset_algo_prefs()
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error.to_string()))?;
    Ok(Json(AlgoPrefsState::snapshot()))
}

async fn ping(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<PingBody>,
) -> Result<Json<Vec<PingResult>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    for host in &body.hosts {
        check_daemon_scope(&auth.scope, host, &host_tags(host), "ping")
            .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    }
    if let Some(expected) = body.expected_routes {
        let config = agent2ssh::store::load_config().map_err(|error| {
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(ErrorBody::coded("route_unavailable", error)),
            )
        })?;
        agent2ssh::route_binding::validate_routes(&config, &body.hosts, &expected).map_err(
            |error| {
                (
                    StatusCode::CONFLICT,
                    Json(ErrorBody::coded("route_changed", error)),
                )
            },
        )?;
        return Ok(Json(
            agent2ssh::core::ping_hosts_with_snapshot(
                body.hosts,
                body.timeout_secs,
                Some(Arc::new(config)),
            )
            .await,
        ));
    }
    Ok(Json(ping_hosts_core(body.hosts, body.timeout_secs).await))
}

async fn exec(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ExecBody>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    let mut req = body.request;
    let expected_route = body.expected_route;
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let source = source_or_env_for_request(req.source.clone(), "daemon")?;
    req.source = Some(source.clone());
    ensure_command_length(&req.command)?;
    let pf = preflight_rewritable_request(
        &s,
        &auth,
        &req.host,
        host_tags(&req.host),
        source,
        &req.command,
        None,
        req.force,
        req.reason.clone(),
        req.change_id.clone(),
    )
    .await?;
    if let Some(rewritten) = pf.command {
        // The approver approved this text instead of the one requested.
        req.command = rewritten;
    }
    tracing::info!(host = %req.host, command = %req.command, "exec handler invoked");
    let exec_start = Instant::now();
    if pf.approved && pf.risk == RiskLevel::High {
        req.force = true;
    }

    let snapshot = if let Some(expected) = expected_route {
        let config = agent2ssh::store::load_config().map_err(|e| {
            (
                StatusCode::CONFLICT,
                Json(ErrorBody::coded("route_unavailable", e)),
            )
        })?;
        agent2ssh::route_binding::validate_routes(
            &config,
            std::slice::from_ref(&req.host),
            std::slice::from_ref(&expected),
        )
        .map_err(|e| {
            (
                StatusCode::CONFLICT,
                Json(ErrorBody::coded("route_changed", e)),
            )
        })?;
        Some(Arc::new(config))
    } else {
        None
    };
    let host_clone = req.host.clone();
    let cmd_clone = req.command.clone();
    let result = match snapshot {
        Some(config) => {
            agent2ssh::core::exec_ssh_core_with_snapshot(req, s.shutdown.clone(), config).await
        }
        None => exec_ssh_core_with_shutdown(req, s.shutdown.clone()).await,
    };
    let shutdown_outcome = result.as_ref().err().and_then(ssh_shutdown_outcome);
    EXEC_COUNT.fetch_add(1, Ordering::Relaxed);
    EXEC_TOTAL_DURATION_MS.fetch_add(exec_start.elapsed().as_millis() as u64, Ordering::Relaxed);
    let exit_code = result.as_ref().ok().and_then(|r| r.exit_code);
    let evt = WebhookEvent {
        event: "exec_completed".into(),
        host: host_clone,
        command: cmd_clone,
        approval_id: None,
        risk_level: None,
        exit_code,
        remote_outcome_unknown: shutdown_outcome.or_else(|| {
            result.as_ref().err().and_then(|error| {
                if let Some(failure) = error.downcast_ref::<ExecFailure>() {
                    Some(failure.outcome_unknown)
                } else {
                    error
                        .downcast_ref::<ExecTimedOut>()
                        .map(|timeout| !timeout.process_stopped)
                }
            })
        }),
    };
    tokio::spawn(async move {
        if let Err(e) = fire_webhook(evt).await {
            tracing::error!(error = %e, "webhook fire error");
        }
    });
    result.map(Json).map_err(|e| {
        let status = if shutdown_outcome.is_some() {
            StatusCode::SERVICE_UNAVAILABLE
        } else {
            StatusCode::BAD_REQUEST
        };
        exec_err(status, e)
    })
}

// Task ownership and execution live in exec_tasks. Keep route signatures at
// the daemon boundary so the contract scanner sees request body/query shapes.
async fn task_start(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<exec_tasks::StartBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    exec_tasks::start_task(State(s), Extension(auth), Json(body)).await
}
#[derive(Deserialize)]
struct MultiTaskBody {
    hosts: Vec<String>,
    #[serde(default)]
    tags: Option<Vec<String>>,
    command: String,
    #[serde(default)]
    force: bool,
    timeout_secs: Option<u64>,
    request_id: Option<String>,
    source: Option<String>,
    reason: Option<String>,
    #[serde(default)]
    expected_routes: Option<Vec<agent2ssh::route_binding::ExpectedRoute>>,
}

fn batch_child_request_id(request_id: &str, host: &str) -> String {
    use sha2::{Digest, Sha256};
    hex::encode(Sha256::digest(
        serde_json::to_vec(&(request_id, host)).expect("serialize request key"),
    ))
}

fn batch_receipt_id(
    auth: &AuthContext,
    source: &str,
    request_id: &str,
) -> Result<Uuid, (StatusCode, Json<ErrorBody>)> {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(
        serde_json::to_vec(&(auth.principal, source, request_id))
            .map_err(|e| err(StatusCode::BAD_REQUEST, e))?,
    );
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    Ok(Uuid::from_bytes(bytes))
}

async fn task_batch_lookup(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(request_id): Path<String>,
    Query(query): Query<SourceQuery>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    if request_id.trim().is_empty() || request_id.len() > 128 {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "request_id must be 1–128 bytes",
        ));
    }
    let source = source_or_env_for_request(query.source, "daemon")?;
    let id = batch_receipt_id(&auth, &source, &request_id)?;
    let receipt = s
        .batch_receipts
        .lookup(id)
        .map_err(|_| {
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(ErrorBody::coded(
                    "batch_receipt_unreadable",
                    "batch receipt cannot be read; previous outcomes may be unknown; do not replay",
                )),
            )
        })?
        .filter(|r| r.owned_by(&auth) && r.host == "batch")
        .ok_or_else(|| {
            (
                StatusCode::NOT_FOUND,
                Json(ErrorBody::coded(
                    "batch_receipt_unavailable",
                    "batch receipt unavailable or expired; outcome may be unknown; do not replay",
                )),
            )
        })?;
    let targets = receipt.batch_targets.ok_or_else(|| {
        (
            StatusCode::CONFLICT,
            Json(ErrorBody::coded(
                "batch_targets_unavailable",
                "older batch receipt has no target list; outcome may be unknown; do not replay",
            )),
        )
    })?;
    if targets
        .iter()
        .any(|host| !scope_allows_observe_host(&auth, host))
    {
        return Err(err(
            StatusCode::FORBIDDEN,
            "batch target unavailable to this token",
        ));
    }
    let results = s
        .tasks
        .inspect_batch(&auth, &source, &request_id, &targets)?;
    Ok(Json(
        serde_json::json!({"request_id":request_id, "source":source, "results":results,
        "notice":"Read only. Unavailable records do not establish that a command did not run; do not replay automatically."}),
    ))
}

async fn task_start_multi(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<MultiTaskBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    ensure_command_length(&body.command)?;
    let targets = agent2ssh::core::validate_exec_multi_targets(body.hosts, body.tags)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    if let Some(expected) = &body.expected_routes {
        let config = agent2ssh::store::load_config().map_err(|e| err(StatusCode::CONFLICT, e))?;
        agent2ssh::route_binding::validate_routes(&config, &targets, expected)
            .map_err(|e| err(StatusCode::CONFLICT, e))?;
    }
    let source = source_or_env_for_request(body.source, "daemon")?;
    for host in &targets {
        check_daemon_scope(&auth.scope, host, &host_tags(host), &body.command)
            .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    }
    if body
        .request_id
        .as_ref()
        .is_some_and(|key| key.trim().is_empty() || key.len() > 128)
    {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "request_id must be 1–128 bytes",
        ));
    }
    let request_id = body
        .request_id
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let batch_id = batch_receipt_id(&auth, &source, &request_id)?;
    let fingerprint = if let Some(routes) = &body.expected_routes {
        work_receipts::fingerprint(&(
            &targets,
            &body.command,
            body.force,
            body.timeout_secs,
            &body.reason,
            routes,
        ))?
    } else {
        work_receipts::fingerprint(&(
            &targets,
            &body.command,
            body.force,
            body.timeout_secs,
            &body.reason,
        ))?
    };
    let drain = s.drain_registry.register().await;
    // Bind the entire target set before creating any per-host task. A
    // retry after a tag edit cannot silently add a new target to this batch.
    if let Err(error) = s
        .batch_receipts
        .reserve_batch(batch_id, &auth, fingerprint, &targets)
    {
        drain.unregister().await;
        return Err(error);
    }
    tokio::spawn(async move {
        let mut results = Vec::new();
        for host in targets {
            let key = Some(batch_child_request_id(&request_id, &host));
            let request = ExecRequest {
                host: host.clone(),
                command: body.command.clone(),
                force: body.force,
                timeout_secs: body.timeout_secs,
                stdin: None,
                max_output_bytes: None,
                reason: body.reason.clone(),
                change_id: None,
                side_effect: None,
                source: Some(source.clone()),
            };
            match exec_tasks::start_task(
                State(s.clone()),
                Extension(auth.clone()),
                Json(exec_tasks::StartBody {
                    request,
                    request_id: key,
                    batch_request_id: Some(request_id.clone()),
                    expected_route: body
                        .expected_routes
                        .as_ref()
                        .and_then(|routes| {
                            routes.iter().find(|route| {
                                route
                                    .profiles
                                    .first()
                                    .is_some_and(|profile| profile.name == host)
                            })
                        })
                        .cloned(),
                }),
            )
            .await
            {
                Ok(Json(task)) => results.push(serde_json::json!({"host":host,"task":task})),
                Err((status, Json(error))) => results
                    .push(serde_json::json!({"host":host,"status":status.as_u16(),"error":error})),
            }
        }
        drain.unregister().await;
        Ok(Json(
            serde_json::json!({"request_id":request_id,"results":results}),
        ))
    })
    .await
    .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
}

async fn task_list(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    transport: Option<Extension<exec_tasks::managed::VerifiedTransport>>,
    local: Option<Extension<host_privileges::LocalManagement>>,
    Query(query): Query<exec_tasks::managed::RequestLookup>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    if let Some(id) = query.request_id {
        // Ordinary HTTP authentication identifies the bearer principal but
        // cannot prove which CLI or MCP transport submitted the request.
        let source = transport
            .as_ref()
            .map(|adapter| adapter.source())
            .or_else(|| local.filter(|Extension(local)| local.0).map(|_| "daemon"));
        return exec_tasks::managed::lookup_request(&s.tasks, &auth, source, &id);
    }
    Ok(exec_tasks::list_tasks(State(s), Extension(auth)).await)
}
async fn task_status(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    exec_tasks::task_status(State(s), Extension(auth), Path(id)).await
}
async fn task_poll(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    Json(query): Json<exec_tasks::PollQuery>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    exec_tasks::poll_task(State(s), Extension(auth), Path(id), Json(query)).await
}
async fn task_result(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    exec_tasks::task_result(State(s), Extension(auth), Path(id)).await
}
async fn task_stop(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    exec_tasks::stop_task(State(s), Extension(auth), Path(id)).await
}

#[derive(Deserialize)]
struct LocalExecBody {
    #[serde(flatten)]
    request: ExecRequest,
    #[serde(flatten)]
    launch: LocalLaunchContext,
    container_target: Option<agent2ssh::container_terminal::ContainerOpenRequest>,
}

fn local_program_error(error: &LocalProgramError) -> (StatusCode, Json<ErrorBody>) {
    use LocalProgramErrorCode::*;
    let status = match error.code {
        LocalProgramMismatch | LocalProgramUnavailable => StatusCode::CONFLICT,
        LocalProgramInvalidPath | LocalProgramUnsupported => StatusCode::BAD_REQUEST,
    };
    let mut body = ErrorBody::coded(error.code.as_str(), error);
    body.details = serde_json::to_value(error).ok().map(Box::new);
    (status, Json(body))
}

fn local_shell_error(error: anyhow::Error) -> (StatusCode, Json<ErrorBody>) {
    if let Some(program) = error.downcast_ref::<LocalProgramError>() {
        return local_program_error(program);
    }
    exec_err(StatusCode::BAD_REQUEST, error)
}

fn container_capture_error(
    error: &agent2ssh::container_terminal::ContainerOpenError,
) -> (StatusCode, Json<ErrorBody>) {
    use agent2ssh::container_terminal::ContainerOpenErrorCode::*;
    let status = match error.code {
        InvalidTarget | InvalidArgv => StatusCode::BAD_REQUEST,
        RuntimeUnavailable => StatusCode::SERVICE_UNAVAILABLE,
        _ => StatusCode::CONFLICT,
    };
    (
        status,
        Json(ErrorBody::coded(
            &format!("container_{}", error.code.as_str()),
            &error.message,
        )),
    )
}

/// Run a command on the machine the daemon itself is running on.
///
/// `host` selects the terminal environment: `local` for the shell the app would
/// open, `local:<environment>` for a named shell of this machine's OS
/// (Windows: `pwsh`/`cmd`/`gitbash`/`vs`/`wsl[:<distribution>]`; macOS:
/// `zsh`/`bash`/`sh`/`pwsh`; Linux: `bash`/`sh`/`dash`/`zsh`/`pwsh`), or
/// `local:<runtime>:<container-id>` (`local:docker:abc123`) to run one command
/// inside a container through the runtime CLI's non-TTY exec. The
/// environment rides in the host id so that everything already keyed on `host` —
/// the token scope, the approval policy, the audit log — can name one without
/// learning a new concept.
///
/// A separate route rather than a branch inside `/exec`, on purpose. `/exec`
/// resolves `host` against the configured profiles, and so do `/exec-multi`,
/// `/exec/compare`, `/exec/preview` and `/exec/stream`; teaching `/exec` that one
/// particular value means "not a host at all" would leave all four of those
/// deciding for themselves what to do about it. Keeping the local target on its
/// own path leaves `host` meaning exactly one thing everywhere else.
///
/// What is *not* separate is the gate chain: this handler calls the same
/// [`preflight_guarded_request`] as `/exec`, so the local target inherits the
/// execution gate, the rate limiter, the token scope, the risk classifier and the
/// approval policy. A local exec cannot end up on a weaker path than an SSH one.
async fn local_exec(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(LocalExecBody {
        request: mut req,
        launch,
        container_target,
    }): Json<LocalExecBody>,
) -> Result<Json<LocalExecOutcome>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);

    // Checked before the gate chain, so the scope and approval checks below are
    // evaluated against the target that will actually run rather than against an
    // alias the client typed — which could otherwise borrow that profile's entry
    // in a token's allowed-hosts list and then execute here. `local:vs` and the
    // other named environments are local ids too; anything else is a host alias.
    if !is_local_host(&req.host) {
        return Err(err(
            StatusCode::BAD_REQUEST,
            format!(
                "local exec requires host = '{LOCAL_TARGET_ID}' or \
                 '{LOCAL_ENV_PREFIX}<environment>', got '{}'",
                req.host
            ),
        ));
    }

    if let Some(target) = &container_target {
        if launch.has_directory() {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "cwd and wsl_cwd are not supported for container execution",
            ));
        }
        if launch.has_program_constraint() {
            return Err(local_program_error(&LocalProgramError {
                code: LocalProgramErrorCode::LocalProgramUnsupported,
                program: launch.program,
                expected_program: launch.expected_program,
                actual_program: None,
            }));
        }
        agent2ssh::container_terminal::validate_capture_host(target, &req.host)
            .map_err(|error| container_capture_error(&error))?;
    }

    let source = source_or_env_for_request(req.source.clone(), "daemon")?;
    req.source = Some(source.clone());
    ensure_command_length(&req.command)?;
    let pf = preflight_guarded_request(
        &s,
        ExecutionClass::Exec,
        &auth,
        &req.host,
        host_tags(&req.host),
        source,
        &req.command,
        None,
        req.force,
        req.reason.clone(),
        req.change_id.clone(),
    )
    .await?;
    tracing::info!(command = %req.command, "local exec handler invoked");
    let exec_start = Instant::now();
    if pf.approved && pf.risk == RiskLevel::High {
        req.force = true;
    }

    let cmd_clone = req.command.clone();
    let result = match container_target {
        Some(target) => {
            agent2ssh::core::exec_local_core_with_container_target(req, s.shutdown.clone(), target)
                .await
                .map(|result| LocalExecOutcome {
                    result,
                    startup_directory: None,
                })
        }
        None => exec_local_core_with_startup_info(req, &launch, Some(s.shutdown.clone())).await,
    };
    EXEC_COUNT.fetch_add(1, Ordering::Relaxed);
    EXEC_TOTAL_DURATION_MS.fetch_add(exec_start.elapsed().as_millis() as u64, Ordering::Relaxed);
    let exit_code = result
        .as_ref()
        .ok()
        .and_then(|outcome| outcome.result.exit_code);
    let evt = WebhookEvent {
        event: "exec_completed".into(),
        host: LOCAL_TARGET_ID.to_string(),
        command: cmd_clone,
        approval_id: None,
        risk_level: None,
        exit_code,
        remote_outcome_unknown: None,
    };
    tokio::spawn(async move {
        if let Err(e) = fire_webhook(evt).await {
            tracing::error!(error = %e, "webhook fire error");
        }
    });
    result.map(Json).map_err(|error| {
        if let Some(error) =
            error.downcast_ref::<agent2ssh::container_terminal::ContainerOpenError>()
        {
            return container_capture_error(error);
        }
        local_shell_error(error)
    })
}

async fn exec_multi(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ExecMultiBody>,
) -> Result<Json<ExecMultiBatchResult>, (StatusCode, Json<ErrorBody>)> {
    agent2ssh::store::with_exec_audit_context(agent2ssh::store::ExecAuditContext::new(None), async move {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    tracing::info!(hosts = ?body.hosts, command = %body.command, "exec-multi handler invoked");
    let source = source_or_env_for_request(body.source, "daemon")?;
    ensure_command_length(&body.command)?;
    if body.strict_preflight {
        agent2ssh::core::validate_exec_multi_targets(body.hosts.clone(), body.tags.clone())
            .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    }
    let targets = expand_exec_targets(&body.hosts, &body.tags).map_err(|e| err(StatusCode::BAD_REQUEST,e))?;
    if targets.is_empty() { return Err(err(StatusCode::BAD_REQUEST,"no hosts matched the requested hosts or tags")); }
    let checked_profiles=if body.strict_preflight {
        Some(targets.iter().map(|(name,_)|agent2ssh::session::resolve_host(name)).collect::<anyhow::Result<Vec<_>>>().map_err(|e|err(StatusCode::BAD_REQUEST,e))?)
    } else {None};
    let target_label = target_host_label(&body.hosts, &body.tags);
    reject_if_gate_paused(&source, &target_label, &body.command)?;
    reject_if_rate_limited(&s, &source, &targets, &body.command).await?;
    let force = body.force;
    let approved_hosts = authorize_targets(
        &auth.scope,
        &source,
        &targets,
        &target_label,
        &body.command,
        force,
        body.reason.clone(),
        body.change_id.clone(),
    )
    .await?;
    let current = expand_exec_targets(&targets.iter().map(|(host,_)| host.clone()).collect::<Vec<_>>(),&None).map_err(|e|err(StatusCode::BAD_REQUEST,e))?;
    if current != targets { return Err(err(StatusCode::CONFLICT,"target tags changed during preflight; no commands dispatched")); }
    if let Some(profiles)=checked_profiles {
        let actual=targets.iter().map(|(name,_)|agent2ssh::session::resolve_host(name)).collect::<anyhow::Result<Vec<_>>>().map_err(|e|err(StatusCode::BAD_REQUEST,e))?;
        if profiles!=actual {return Err(err(StatusCode::CONFLICT,"target profile changed during preflight; no commands dispatched"));}
    }
    let snapshot = if let Some(expected) = &body.expected_routes {
        let config = agent2ssh::store::load_config().map_err(|e| (StatusCode::CONFLICT, Json(ErrorBody::coded("route_unavailable", e))))?;
        let names: Vec<String> = targets.iter().map(|(host, _)| host.clone()).collect();
        agent2ssh::route_binding::validate_routes(&config, &names, expected)
            .map_err(|e| (StatusCode::CONFLICT, Json(ErrorBody::coded("route_changed", e))))?;
        Some(Arc::new(config))
    } else { None };
    let request = ExecMultiBatchRequest {
        request: ExecMultiRequest {
            hosts: targets.iter().map(|(host,_)| host.clone()).collect(),
            command: body.command,
            force,
            approved_hosts,
            timeout_secs: body.timeout_secs,
            tags: None,
            reason: body.reason,
            change_id: body.change_id,
            source: Some(source),
        },
        strategy: body.strategy,
    };
    let mut batch_result = match snapshot {
        Some(config) => agent2ssh::core::exec_multi_with_snapshot(request, config).await,
        None => exec_multi_with_strategy(request).await,
    }.map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    if body.grouped || body.only_anomalies {
        agent2ssh::core::group_exec_multi_results(&mut batch_result, body.only_anomalies);
    }
    Ok(Json(batch_result))
    }).await
}

async fn exec_compare(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ExecCompareBody>,
) -> Result<Json<ExecComparison>, (StatusCode, Json<ErrorBody>)> {
    agent2ssh::store::with_exec_audit_context(agent2ssh::store::ExecAuditContext::new(None), async move {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    tracing::info!(hosts = ?body.hosts, command = %body.command, "exec-compare handler invoked");
    ensure_command_length(&body.command)?;
    let source = source_or_env_for_request(body.source, "daemon")?;
    let targets = expand_exec_targets(&body.hosts, &body.tags).map_err(|e| err(StatusCode::BAD_REQUEST,e))?;
    if targets.is_empty() {return Err(err(StatusCode::BAD_REQUEST,"no hosts matched the requested hosts or tags"));}
    let target_label = target_host_label(&body.hosts, &body.tags);
    reject_if_gate_paused(&source, &target_label, &body.command)?;
    reject_if_rate_limited(&s, &source, &targets, &body.command).await?;
    let force = body.force;
    let approved_hosts = authorize_targets(
        &auth.scope,
        &source,
        &targets,
        &target_label,
        &body.command,
        force,
        None,
        None,
    )
    .await?;
    let results = exec_multi_core(ExecMultiRequest {
        hosts: targets.iter().map(|(host,_)| host.clone()).collect(),
        command: body.command,
        force,
        approved_hosts,
        timeout_secs: body.timeout_secs,
        tags: None,
        reason: None,
        change_id: None,
        source: Some(source),
    })
    .await
    .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(compare_exec_results(&results)))
    }).await
}

async fn audit(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Query(q): Query<AuditQuery>,
) -> Result<Json<Vec<AuditEntry>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let filter = AuditFilter {
        host: q.host,
        risk_level: q.risk_level,
        exit_code: q.exit_code,
        since: q.since,
        until: q.until,
        limit: q.limit.unwrap_or(20),
        search: q.search,
        command_pattern: q.command_pattern,
        host_env: q.host_env,
        host_role: q.host_role,
        host_owner: q.host_owner,
        decision: q.decision,
        agent: q.agent,
        host_scope: audit_host_scope(&auth),
    };
    list_audit_core(filter)
        .map(Json)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

// ── Audit Export (F6-2) ─────────────────────────────────────────────────────

async fn audit_export(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Query(q): Query<AuditExportQuery>,
) -> Result<axum::response::Response, (StatusCode, Json<ErrorBody>)> {
    use axum::response::IntoResponse;
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let filter = AuditFilter {
        host: q.host,
        risk_level: q.risk_level,
        exit_code: q.exit_code,
        since: q.since,
        until: q.until,
        limit: q.limit.unwrap_or(20),
        search: q.search,
        command_pattern: q.command_pattern,
        host_env: q.host_env,
        host_role: q.host_role,
        host_owner: q.host_owner,
        decision: q.decision,
        agent: q.agent,
        host_scope: None,
    };
    let format = q.format.unwrap_or_else(|| "jsonl".to_string());
    match format.to_lowercase().as_str() {
        "jsonl" => {
            let data = export_audit_jsonl(&filter)
                .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
            let mut headers = axum::http::HeaderMap::new();
            headers.insert("content-type", "application/x-ndjson".parse().unwrap());
            Ok((StatusCode::OK, headers, data).into_response())
        }
        "csv" => {
            let data =
                export_audit_csv(&filter).map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
            let mut headers = axum::http::HeaderMap::new();
            headers.insert("content-type", "text/csv".parse().unwrap());
            Ok((StatusCode::OK, headers, data).into_response())
        }
        other => Err(err(
            StatusCode::BAD_REQUEST,
            format!("unsupported format '{}', expected 'jsonl' or 'csv'", other),
        )),
    }
}

// ── SFTP ─────────────────────────────────────────────────────────────────────

async fn terminal_sftp_progress(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path((id, transfer_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    require_admin(&auth)?;
    let transfer = terminal_sftp::find_transfer(&s, &auth, id, transfer_id).await?;
    let total = *transfer.total.lock().unwrap();
    let mut progress = serde_json::json!({
        "bytes": transfer.bytes.load(Ordering::Relaxed),
        "total": total,
        "resumed_from": transfer.resumed_from.load(Ordering::Relaxed),
    });
    transfer.report_verification(&mut progress);
    Ok(Json(progress))
}

async fn terminal_sftp_cancel(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path((id, transfer_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    require_admin(&auth)?;
    terminal_sftp::find_transfer(&s, &auth, id, transfer_id)
        .await?
        .cancelled
        .store(true, Ordering::SeqCst);
    Ok(Json(serde_json::json!({"ok": true})))
}

async fn terminal_file_advanced(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(terminal): Path<Uuid>,
    headers: axum::http::HeaderMap,
    Json(request): Json<terminal_sftp_advanced::AdvancedBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    terminal_sftp_advanced::handle(
        state,
        auth,
        terminal,
        request,
        headers.contains_key(remote_workflow::INSTANCE_HEADER),
    )
    .await
}

async fn terminal_sftp_operation(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<Uuid>,
    Json(terminal_sftp::TerminalOperationBody {
        body,
        directory_copy,
    }): Json<terminal_sftp::TerminalOperationBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let attachment = terminal_sftp::attachment(&s, &auth, id).await?;
    if body.is_exchange() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "exchange requires a managed transfer",
        ));
    }
    let command = body
        .command()
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    let host = attachment.profile.name.clone();
    attachment.check().map_err(|e| err(StatusCode::GONE, e))?;
    let reservation = attachment.reserve(body.transfer_id())?;
    let preflight = preflight_guarded_request(
        &s,
        body.rate_class(),
        &auth,
        &host,
        host_tags(&host),
        source_from_transport(),
        &command,
        None,
        false,
        None,
        None,
    )
    .await
    .map_err(|(status, mut body)| {
        // This preflight can return 429 only at the rate check, before
        // approval or the spawn_blocking call below. Do not mark any later
        // SFTP result as safe to send again.
        if status == too_many_requests_status() {
            body.sftp_retry_after_secs = body
                .details
                .as_ref()
                .and_then(|details| details["retry_after_secs"].as_u64());
        }
        (status, body)
    })?;
    let drain = s.drain_registry.register().await;
    let tracked = reservation
        .as_ref()
        .map(|reservation| {
            s.transfers.begin(
                &auth,
                host.clone(),
                preflight.source.clone(),
                body.clone(),
                reservation.track(),
                terminal_sftp::TransferOrigin::Terminal(id),
            )
        })
        .transpose();
    let tracked = match tracked {
        Ok(tracked) => tracked,
        Err(error) => {
            drain.unregister().await;
            return Err(error);
        }
    };
    let hashes = terminal_sftp::HashPolicy::new(&s, &auth, &preflight.source);
    tokio::spawn(async move {
        let started = Instant::now();
        let outcome = tokio::task::spawn_blocking(move || {
            attachment.run(body, reservation, directory_copy, &hashes)
        })
        .await
        .context("terminal transfer worker failed")
        .and_then(|result| result);
        let failure = outcome.as_ref().err().map(|e| format!("{e:#}"));
        let reason = tracked
            .as_ref()
            .map(|record| {
                format!(
                    "transfer_id={} {}",
                    record.snapshot()["transfer_id"]
                        .as_str()
                        .unwrap_or_default(),
                    failure.as_deref().unwrap_or("")
                )
            })
            .or(failure);
        append_operation_audit(
            &preflight.source,
            &host,
            &command,
            preflight.risk,
            outcome.is_ok().then_some(0),
            started.elapsed().as_millis(),
            reason.as_deref(),
        );
        if let Some(record) = tracked {
            record.finish(&outcome);
        }
        drain.unregister().await;
        outcome.map(Json).map_err(terminal_sftp::operation_failure)
    })
    .await
    .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
}

async fn managed_transfer_start(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
    Json(body): Json<terminal_sftp::ManagedTransferBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    terminal_sftp::start_managed(
        s,
        auth,
        body,
        headers.contains_key(remote_workflow::INSTANCE_HEADER),
    )
    .await
}
async fn managed_transfer_list(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
) -> Json<serde_json::Value> {
    Json(
        serde_json::json!({"transfers":s.transfers.list(&auth, headers.contains_key(remote_workflow::INSTANCE_HEADER))}),
    )
}
async fn managed_transfer_status(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    Ok(Json(
        s.transfers
            .get_managed(
                &auth,
                id,
                headers.contains_key(remote_workflow::INSTANCE_HEADER),
            )?
            .snapshot(),
    ))
}
async fn managed_transfer_pause(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    terminal_sftp::pause_managed(
        &s,
        &auth,
        id,
        headers.contains_key(remote_workflow::INSTANCE_HEADER),
    )
}
async fn managed_transfer_resume(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    terminal_sftp::resume_managed(
        s,
        auth,
        id,
        headers.contains_key(remote_workflow::INSTANCE_HEADER),
    )
    .await
}

#[derive(Deserialize)]
struct SftpContentBody<T> {
    #[serde(flatten)]
    request: T,
    #[serde(default)]
    source: Option<String>,
    /// Public route expectation for /sftp/read and /sftp/write when health
    /// declares `sftp.content.bound_route`. Validated before and after approval
    /// so an alias re-pointed during approval cannot redirect the file I/O.
    #[serde(default)]
    expected_route: Option<agent2ssh::route_binding::ExpectedRoute>,
}
async fn sftp_batch_start(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<sftp_batch::BatchBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    sftp_batch::start(State(s), Extension(auth), Json(body)).await
}
async fn sftp_batch_status(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    sftp_batch::status(State(s), Extension(auth), Path(id)).await
}

async fn sftp_entries(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpContentBody<SftpMetadataRequest>>,
) -> Result<Json<SftpListPage>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let req = body.request;
    let bind_host = req.host.clone();
    sftp_batch::with_bound_route(&bind_host, body.expected_route, async {
        let command = format!("sftp ls {}", req.path);
        let pf = preflight_guarded_request(
            &s,
            ExecutionClass::SftpRead,
            &auth,
            &req.host,
            host_tags(&req.host),
            source_or_env_for_request(body.source, "daemon")?,
            &command,
            None,
            false,
            None,
            None,
        )
        .await?;
        sftp_list_metadata(req, Some(pf.source))
            .await
            .map(Json)
            .map_err(sftp_err)
    })
    .await
}
async fn sftp_metadata(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpContentBody<SftpMetadataRequest>>,
) -> Result<Json<SftpFileMetadata>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let req = body.request;
    let command = format!("sftp stat {}", req.path);
    let pf = preflight_guarded_request(
        &s,
        ExecutionClass::SftpRead,
        &auth,
        &req.host,
        host_tags(&req.host),
        source_or_env_for_request(body.source, "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    sftp_stat_metadata(req, Some(pf.source))
        .await
        .map(Json)
        .map_err(sftp_err)
}

async fn sftp_read_content(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpContentBody<SftpReadRequest>>,
) -> Result<Json<SftpReadResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let req = body.request;
    let command = format!("sftp read {}", req.path);
    if let Some(expected) = &body.expected_route {
        let config = agent2ssh::store::load_config().map_err(|error| {
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(ErrorBody::coded(
                    "route_unavailable",
                    format!("could not load host configuration: {error:#}"),
                )),
            )
        })?;
        agent2ssh::route_binding::validate_routes(
            &config,
            std::slice::from_ref(&req.host),
            std::slice::from_ref(expected),
        )
        .map_err(|error| {
            (
                StatusCode::CONFLICT,
                Json(ErrorBody::coded(
                    "route_changed",
                    format!("target route does not match expected_route: {error:#}"),
                )),
            )
        })?;
    }
    let pf = preflight_guarded_request(
        &s,
        ExecutionClass::SftpRead,
        &auth,
        &req.host,
        host_tags(&req.host),
        source_or_env_for_request(body.source, "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    if let Some(expected) = body.expected_route {
        let config = match agent2ssh::store::load_config() {
            Ok(config) => config,
            Err(error) => {
                let reason = format!(
                    "route configuration unavailable after authorization; no file operation dispatched: {error:#}"
                );
                append_operation_audit(
                    &pf.source,
                    &req.host,
                    &command,
                    pf.risk,
                    None,
                    0,
                    Some(&reason),
                );
                return Err((
                    StatusCode::INTERNAL_SERVER_ERROR,
                    Json(ErrorBody::coded("route_unavailable", reason)),
                ));
            }
        };
        if let Err(error) = agent2ssh::route_binding::validate_routes(
            &config,
            std::slice::from_ref(&req.host),
            std::slice::from_ref(&expected),
        ) {
            let reason = format!(
                "route_changed: target route changed after authorization; no file operation dispatched ({error:#})"
            );
            append_operation_audit(
                &pf.source,
                &req.host,
                &command,
                pf.risk,
                None,
                0,
                Some(&reason),
            );
            return Err((
                StatusCode::CONFLICT,
                Json(ErrorBody::coded("route_changed", reason)),
            ));
        }
        return agent2ssh::core::sftp_read_content_core_with_snapshot(
            req,
            Some(pf.source),
            std::sync::Arc::new(config),
        )
        .await
        .map(Json)
        .map_err(sftp_err);
    }
    sftp_read_content_core(req, Some(pf.source))
        .await
        .map(Json)
        .map_err(sftp_err)
}

async fn sftp_write_content(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpContentBody<SftpWriteRequest>>,
) -> Result<Json<SftpWriteResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let req = body.request;
    let command = format!("sftp write {}", req.path);
    if let Some(expected) = &body.expected_route {
        let config = agent2ssh::store::load_config().map_err(|error| {
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(ErrorBody::coded(
                    "route_unavailable",
                    format!("could not load host configuration: {error:#}"),
                )),
            )
        })?;
        agent2ssh::route_binding::validate_routes(
            &config,
            std::slice::from_ref(&req.host),
            std::slice::from_ref(expected),
        )
        .map_err(|error| {
            (
                StatusCode::CONFLICT,
                Json(ErrorBody::coded(
                    "route_changed",
                    format!("target route does not match expected_route: {error:#}"),
                )),
            )
        })?;
    }
    let pf = preflight_guarded_request(
        &s,
        ExecutionClass::SftpWrite,
        &auth,
        &req.host,
        host_tags(&req.host),
        source_or_env_for_request(body.source, "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    if let Some(expected) = body.expected_route {
        let config = match agent2ssh::store::load_config() {
            Ok(config) => config,
            Err(error) => {
                let reason = format!(
                    "route configuration unavailable after authorization; no file operation dispatched: {error:#}"
                );
                append_operation_audit(
                    &pf.source,
                    &req.host,
                    &command,
                    pf.risk,
                    None,
                    0,
                    Some(&reason),
                );
                return Err((
                    StatusCode::INTERNAL_SERVER_ERROR,
                    Json(ErrorBody::coded("route_unavailable", reason)),
                ));
            }
        };
        if let Err(error) = agent2ssh::route_binding::validate_routes(
            &config,
            std::slice::from_ref(&req.host),
            std::slice::from_ref(&expected),
        ) {
            let reason = format!(
                "route_changed: target route changed after authorization; no file operation dispatched ({error:#})"
            );
            append_operation_audit(
                &pf.source,
                &req.host,
                &command,
                pf.risk,
                None,
                0,
                Some(&reason),
            );
            return Err((
                StatusCode::CONFLICT,
                Json(ErrorBody::coded("route_changed", reason)),
            ));
        }
        return agent2ssh::core::sftp_write_content_core_with_snapshot(
            req,
            Some(pf.source),
            std::sync::Arc::new(config),
        )
        .await
        .map(Json)
        .map_err(sftp_err);
    }
    sftp_write_content_core(req, Some(pf.source))
        .await
        .map(Json)
        .map_err(sftp_err)
}

async fn sftp_file_operation(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpContentBody<agent2ssh::types::SftpFileRequest>>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let req = body.request;
    let bind_host = req.host.clone();
    sftp_batch::with_bound_route(&bind_host, body.expected_route, async {
        let pf = preflight_guarded_request(
            &s,
            match req.action {
                agent2ssh::types::SftpFileAction::Chmod
                | agent2ssh::types::SftpFileAction::Copy => ExecutionClass::SftpWrite,
                _ => ExecutionClass::SftpRead,
            },
            &auth,
            &req.host,
            host_tags(&req.host),
            source_or_env_for_request(body.source, "daemon")?,
            &req.command(),
            None,
            false,
            None,
            None,
        )
        .await?;
        agent2ssh::core::sftp_file_operation_core(req, Some(pf.source))
            .await
            .map(Json)
            .map_err(sftp_err)
    })
    .await
}

async fn sftp_upload(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpTransferBody<SftpUploadRequest>>,
) -> Result<Json<SftpResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let req = body.request;
    let command = format!("sftp upload {} -> {}", req.local_path, req.remote_path);
    let pf = preflight_guarded_request(
        &s,
        ExecutionClass::SftpWrite,
        &auth,
        &req.host,
        host_tags(&req.host),
        source_or_env_for_request(body.source.clone(), "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    let source = pf.source;
    sftp_upload_core_with_options(req, Some(source), body.timeout_secs)
        .await
        .map(Json)
        .map_err(sftp_err)
}
async fn sftp_download(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpTransferBody<SftpDownloadRequest>>,
) -> Result<Json<SftpResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let req = body.request;
    let command = format!("sftp download {} -> {}", req.remote_path, req.local_path);
    let pf = preflight_guarded_request(
        &s,
        ExecutionClass::SftpRead,
        &auth,
        &req.host,
        host_tags(&req.host),
        source_or_env_for_request(body.source.clone(), "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    let source = pf.source;
    sftp_download_core_with_options(req, Some(source), body.timeout_secs)
        .await
        .map(Json)
        .map_err(sftp_err)
}
async fn sftp_ls(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpDirBody>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let command = format!("sftp ls {}", body.path);
    let PreflightResult { source, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::SftpRead,
        &auth,
        &body.host,
        host_tags(&body.host),
        source_or_env_for_request(body.source.clone(), "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    finish_sftp_operation(
        sftp_ls_core_with_source(&body.host, &body.path, body.timeout_secs, Some(source)).await,
    )
}
async fn sftp_stat(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpDirBody>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let command = format!("sftp stat {}", body.path);
    let PreflightResult { source, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::SftpRead,
        &auth,
        &body.host,
        host_tags(&body.host),
        source_or_env_for_request(body.source.clone(), "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    finish_sftp_operation(
        sftp_stat_core_with_source(&body.host, &body.path, body.timeout_secs, Some(source)).await,
    )
}
#[derive(Deserialize)]
struct SftpMkdirBody {
    host: String,
    path: String,
    timeout_secs: Option<u64>,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    exclusive: bool,
    #[serde(default)]
    expected_route: Option<agent2ssh::route_binding::ExpectedRoute>,
}

async fn sftp_mkdir(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpMkdirBody>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let bind_host = body.host.clone();
    sftp_batch::with_bound_route(&bind_host, body.expected_route, async {
        let command = format!("sftp mkdir {}", body.path);
        let PreflightResult { source, .. } = preflight_guarded_request(
            &s,
            ExecutionClass::SftpWrite,
            &auth,
            &body.host,
            host_tags(&body.host),
            source_or_env_for_request(body.source.clone(), "daemon")?,
            &command,
            None,
            false,
            None,
            None,
        )
        .await
        .map_err(terminal_sftp::managed_preflight_error)?;
        let outcome = if body.exclusive {
            agent2ssh::core::sftp_mkdir_exclusive_core_with_source(
                &body.host,
                &body.path,
                body.timeout_secs,
                Some(source),
            )
            .await
        } else {
            sftp_mkdir_core_with_source(&body.host, &body.path, body.timeout_secs, Some(source))
                .await
        };
        finish_sftp_operation(outcome)
    })
    .await
}

/// Shared body of the four destructive SFTP handlers below.
///
/// Every one of them builds a `sftp <operation> <path>` string that is used for
/// the preflight gate, the risk classification and the audit entry — the same
/// string `core::sftp_dir_operation_core` builds internally. The risk levels
/// come from `core::classify_risk`, which rates `sftp rm-rf` as high and
/// `sftp rm-rf /` as blocked; keeping the strings identical is what makes that
/// rating apply here.
async fn sftp_rename(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpRenameBody>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let command = format!("sftp rename {} -> {}", body.old_path, body.new_path);
    let PreflightResult { source, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::SftpWrite,
        &auth,
        &body.host,
        host_tags(&body.host),
        source_or_env_for_request(body.source.clone(), "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    let outcome = sftp_rename_core_with_source(
        &body.host,
        &body.old_path,
        &body.new_path,
        body.timeout_secs,
        Some(source.clone()),
    )
    .await;
    finish_sftp_operation(outcome)
}

async fn sftp_rm(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpDirBody>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let command = format!("sftp rm {}", body.path);
    let PreflightResult { source, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::SftpWrite,
        &auth,
        &body.host,
        host_tags(&body.host),
        source_or_env_for_request(body.source.clone(), "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    let outcome = sftp_remove_file_core_with_source(
        &body.host,
        &body.path,
        body.timeout_secs,
        Some(source.clone()),
    )
    .await;
    finish_sftp_operation(outcome)
}

async fn sftp_rmdir(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpDirBody>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let command = format!("sftp rmdir {}", body.path);
    let PreflightResult { source, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::SftpWrite,
        &auth,
        &body.host,
        host_tags(&body.host),
        source_or_env_for_request(body.source.clone(), "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    let outcome = sftp_remove_dir_core_with_source(
        &body.host,
        &body.path,
        body.timeout_secs,
        Some(source.clone()),
    )
    .await;
    finish_sftp_operation(outcome)
}

async fn sftp_rm_rf(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpDirBody>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let (_, PreflightResult { source, .. }) = preflight_sftp_rm_rf(&s, &auth, &body).await?;
    let outcome = sftp_remove_dir_all_core_with_source(
        &body.host,
        &body.path,
        body.timeout_secs,
        Some(source.clone()),
    )
    .await;
    finish_sftp_operation(outcome)
}

/// Both executing and authorizing a recursive delete use exactly the same
/// target, operation string, gate, limits, scope, risk and approval checks.
async fn preflight_sftp_rm_rf(
    state: &AppState,
    auth: &AuthContext,
    body: &SftpDirBody,
) -> Result<(String, PreflightResult), (StatusCode, Json<ErrorBody>)> {
    let command = format!("sftp rm-rf {}", body.path);
    let preflight = preflight_guarded_request(
        state,
        ExecutionClass::SftpWrite,
        auth,
        &body.host,
        host_tags(&body.host),
        source_or_env_for_request(body.source.clone(), "daemon")?,
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    Ok((command, preflight))
}

#[derive(Serialize)]
struct SftpDeleteAuthorization {
    authorized: bool,
    host: String,
    path: String,
    risk_level: RiskLevel,
}

/// Authorize only: the desktop then runs the same operation with its own
/// unlocked credentials. This response neither executes SSH nor creates a
/// reusable approval token. A later daemon delete still pays its own preflight.
async fn sftp_rm_rf_authorize(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SftpDirBody>,
) -> Result<Json<SftpDeleteAuthorization>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let (_, preflight) = preflight_sftp_rm_rf(&s, &auth, &body).await?;
    Ok(Json(SftpDeleteAuthorization {
        authorized: true,
        host: body.host,
        path: body.path,
        risk_level: preflight.risk,
    }))
}

/// The shared core owns the single execution audit, including failures after
/// dispatch. These handlers only translate its result into the HTTP contract.
fn finish_sftp_operation(
    outcome: anyhow::Result<ExecResult>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    outcome.map(Json).map_err(sftp_err)
}

// ── Sessions ─────────────────────────────────────────────────────────────────

async fn session_usage(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Json<serde_json::Value> {
    let mut limiter = s.limiter.lock().await;
    refresh_execution_limits(&mut limiter);
    let sessions: Vec<_> = limiter
        .session_usage()
        .into_iter()
        .filter(|session| scope_allows_observe_host(&auth, &session.host))
        .collect();
    let mut config = limiter.config().clone();
    if auth.scope.is_some() {
        let visible_hosts = load_config()
            .unwrap_or_default()
            .hosts
            .into_iter()
            .filter(|host| scope_allows_observe_host(&auth, &host.name))
            .collect::<Vec<_>>();
        config.host.retain(|name, _| {
            visible_hosts
                .iter()
                .any(|host| host.name.eq_ignore_ascii_case(name))
        });
        config.tag.retain(|name, _| {
            visible_hosts
                .iter()
                .any(|host| host.tags.iter().any(|tag| tag.eq_ignore_ascii_case(name)))
        });
        config.source.retain(|name, _| {
            sessions
                .iter()
                .any(|session| session.source.eq_ignore_ascii_case(name))
        });
    }
    Json(serde_json::json!({"sessions":sessions,"limits":config}))
}

async fn session_open(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SessionOpenBody>,
) -> Result<Json<IdBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    tracing::info!(host = %body.host, "session_open invoked");
    let source = source_or_env_for_request(body.source, "daemon")?;
    let tags = host_tags(&body.host);
    reject_if_gate_paused(&source, &body.host, "session_open")?;
    check_daemon_scope(&auth.scope, &body.host, &tags, "session_open")
        .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    if let Some(id) = body.reuse_session_id {
        let exists = session_list_core()
            .await
            .iter()
            .any(|(session, host)| *session == id && host == &body.host);
        let owned = auth.scope.is_none()
            || s.limiter.lock().await.session_owner(id) == Some(auth.principal);
        if !exists || !owned {
            return Err(err(
                StatusCode::NOT_FOUND,
                "session is not active for the requested host",
            ));
        }
        return Ok(Json(IdBody { id: id.to_string() }));
    }
    let drain = s.drain_registry.register().await;
    tokio::spawn(async move {
        let outcome = async {
            let reservation_id = register_limited_session_for_command(
                &s,
                Some(&auth),
                &source,
                &body.host,
                &tags,
                "session_open",
            )
            .await?;
            let (risk, _) = match authorize_command(
                &auth.scope,
                &source,
                &body.host,
                &tags,
                None,
                "session_open",
                false,
                None,
                None,
            )
            .await
            {
                Ok(result) => result,
                Err(error) => {
                    s.limiter.lock().await.unregister_session(&reservation_id);
                    return Err(error);
                }
            };
            let started = Instant::now();
            match agent2ssh::session::session_open_core_with_route(&body.host, body.expected_route)
                .await
            {
                Ok(id) => {
                    {
                        let mut limiter = s.limiter.lock().await;
                        limiter.unregister_session(&reservation_id);
                        limiter.register_session(id, &source, &body.host, &tags);
                        limiter.mark_owner(id, auth.principal);
                    }
                    s.session_input_buffers
                        .lock()
                        .await
                        .insert(id, String::new());
                    append_operation_audit(
                        &source,
                        &body.host,
                        "session_open",
                        risk,
                        Some(0),
                        started.elapsed().as_millis(),
                        None,
                    );
                    publish_event(
                        EventType::SessionOpened,
                        serde_json::json!({
                            "source": source,
                            "host": body.host,
                            "session_id": id.to_string(),
                        }),
                    );
                    Ok(Json(IdBody { id: id.to_string() }))
                }
                Err(e) => {
                    s.limiter.lock().await.unregister_session(&reservation_id);
                    let message = e.to_string();
                    append_operation_audit(
                        &source,
                        &body.host,
                        "session_open",
                        risk,
                        None,
                        started.elapsed().as_millis(),
                        Some(&message),
                    );
                    Err(err(StatusCode::BAD_REQUEST, e))
                }
            }
        }
        .await;
        drain.unregister().await;
        outcome
    })
    .await
    .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
}
async fn session_write(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    Json(body): Json<SessionWriteBody>,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let uuid = Uuid::parse_str(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    let source = source_or_env_for_request(body.source, "daemon")?;
    let targets = s
        .limiter
        .lock()
        .await
        .session_target(&uuid)
        .map(|target| vec![target])
        .unwrap_or_else(|| vec![(format!("session:{id}"), Vec::new())]);
    reject_if_rate_limited(&s, &source, &targets, &body.input).await?;
    let session_host = targets
        .first()
        .map(|(host, _)| host.clone())
        .unwrap_or_else(|| format!("session:{id}"));
    let session_tags = targets
        .first()
        .map(|(_, tags)| tags.clone())
        .unwrap_or_default();
    reject_if_gate_paused(&source, &session_host, &body.input)?;
    let (completed_commands, next_pending) = {
        let buffers = s.session_input_buffers.lock().await;
        let pending = buffers.get(&uuid).cloned().unwrap_or_default();
        split_completed_session_commands(&pending, &body.input)
    };

    let mut completed_risks = Vec::new();
    for command in &completed_commands {
        let (risk, _) = authorize_command(
            &auth.scope,
            &source,
            &session_host,
            &session_tags,
            None,
            command,
            body.force,
            None,
            None,
        )
        .await?;
        completed_risks.push((command.clone(), risk));
    }

    let started = Instant::now();
    match session_write_core(uuid, &body.input).await {
        Ok(()) => {
            s.limiter.lock().await.touch_session(uuid);
            s.session_input_buffers
                .lock()
                .await
                .insert(uuid, next_pending);
            if completed_risks.is_empty() {
                append_operation_audit(
                    &source,
                    &session_host,
                    &format!("session write {} bytes", body.input.len()),
                    RiskLevel::Low,
                    Some(0),
                    started.elapsed().as_millis(),
                    None,
                );
            } else {
                for (command, risk) in &completed_risks {
                    append_operation_audit(
                        &source,
                        &session_host,
                        &format!("session command {command}"),
                        *risk,
                        Some(0),
                        started.elapsed().as_millis(),
                        None,
                    );
                }
            }
            publish_event(
                EventType::SessionInput,
                serde_json::json!({
                    "source": source,
                    "session_id": id,
                    "input_bytes": body.input.len(),
                }),
            );
            Ok(Json(OkBody { ok: true }))
        }
        Err(e) => {
            let message = e.to_string();
            append_operation_audit(
                &source,
                &session_host,
                &format!("session write {} bytes", body.input.len()),
                completed_risks
                    .iter()
                    .map(|(_, risk)| *risk)
                    .fold(RiskLevel::Low, RiskLevel::max_severity),
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(err(StatusCode::BAD_REQUEST, e))
        }
    }
}
async fn session_read(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    Query(q): Query<ReadQuery>,
) -> Result<Json<OutputBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let uuid = Uuid::parse_str(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    let source = source_or_env_for_request(q.source, "daemon")?;
    let (session_host, session_tags) = s
        .limiter
        .lock()
        .await
        .session_target(&uuid)
        .unwrap_or_else(|| (format!("session:{id}"), Vec::new()));
    check_daemon_scope(&auth.scope, &session_host, &session_tags, "session_read")
        .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    let read_result = agent2ssh::session::session_read_core_with_shutdown(
        uuid,
        q.timeout_ms.unwrap_or(2000),
        s.shutdown.clone(),
    )
    .await;
    if read_result.as_ref().is_ok_and(|output| !output.is_empty()) {
        s.limiter.lock().await.touch_session(uuid);
    }
    read_result
        .map(|output| {
            if !output.is_empty() {
                publish_event(
                    EventType::SessionOutput,
                    serde_json::json!({
                        "source": source,
                        "session_id": id,
                        "output_bytes": output.len(),
                    }),
                );
            }
            Json(OutputBody { output })
        })
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}
async fn session_close(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    Query(q): Query<SourceQuery>,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let uuid = Uuid::parse_str(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    let source = source_or_env_for_request(q.source, "daemon")?;
    let (session_host, session_tags) = s
        .limiter
        .lock()
        .await
        .session_target(&uuid)
        .unwrap_or_else(|| (format!("session:{id}"), Vec::new()));
    reject_if_gate_paused(&source, &session_host, "session_close")?;
    check_daemon_scope(&auth.scope, &session_host, &session_tags, "session_close")
        .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    let (risk, _) = authorize_command(
        &auth.scope,
        &source,
        &session_host,
        &session_tags,
        None,
        "session_close",
        false,
        None,
        None,
    )
    .await?;
    let started = Instant::now();
    session_close_core(uuid)
        .await
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    s.limiter.lock().await.unregister_session(&uuid);
    s.session_input_buffers.lock().await.remove(&uuid);
    append_operation_audit(
        &source,
        &session_host,
        "session_close",
        risk,
        Some(0),
        started.elapsed().as_millis(),
        None,
    );
    publish_event(
        EventType::SessionClosed,
        serde_json::json!({
            "source": source,
            "session_id": id,
        }),
    );
    Ok(Json(OkBody { ok: true }))
}
async fn session_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<SessionListItem>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    Ok(Json(
        session_list_core()
            .await
            .into_iter()
            .filter(|(_, host)| scope_allows_observe_host(&auth, host))
            .map(|(id, host)| SessionListItem {
                id: id.to_string(),
                host,
            })
            .collect(),
    ))
}

// ── Resident environment sessions ───────────────────────────────────────────
//
// Long-lived shells for `local:<id>` environments; the mechanism lives in
// `agent2ssh::resident_session`, the policy (gate chain, scope, approval,
// audit) lives here, exactly as it does for the one-shot /local-exec.

#[derive(Debug, Deserialize)]
struct ResidentOpenBody {
    /// The environment to live in: `local:<id>` (`local:vs`, `local:pwsh`, ...).
    host: String,
    #[serde(flatten)]
    launch: LocalLaunchContext,
    reuse_key: Option<String>,
    expected_session_id: Option<Uuid>,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    force: bool,
    #[serde(default)]
    reason: Option<String>,
    #[serde(default)]
    change_id: Option<String>,
}

#[derive(Debug, Deserialize)]
struct ResidentExecBody {
    command: String,
    #[serde(default)]
    timeout_secs: Option<u64>,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    force: bool,
    #[serde(default)]
    reason: Option<String>,
    #[serde(default)]
    change_id: Option<String>,
    #[serde(default)]
    side_effect: Option<String>,
}

/// Opening a session establishes an environment on this machine; it is not
/// itself a shell command, so it is authorized and audited under a stable
/// action string rather than borrowing some command's risk classification.
const RESIDENT_OPEN_COMMAND: &str = "resident-session open";
const RESIDENT_READ_COMMAND: &str = "resident-session read";
const RESIDENT_CLOSE_COMMAND: &str = "resident-session close";

fn resident_caller(
    headers: &HeaderMap,
    auth: &AuthContext,
) -> Result<Option<ResidentCaller>, (StatusCode, Json<ErrorBody>)> {
    headers
        .get(NAMESPACE_HEADER)
        .map(|namespace| {
            let namespace = namespace.to_str().map_err(|_| {
                err(
                    StatusCode::BAD_REQUEST,
                    "resident namespace header must contain ASCII text",
                )
            })?;
            ResidentCaller::new(auth.principal, namespace)
                .map_err(|error| err(StatusCode::BAD_REQUEST, error))
        })
        .transpose()
}

fn resident_open_error(error: anyhow::Error) -> (StatusCode, Json<ErrorBody>) {
    if let Some(reuse_error) = error.downcast_ref::<ResidentReuseError>() {
        return (
            StatusCode::CONFLICT,
            Json(ErrorBody::coded(reuse_error.code(), reuse_error)),
        );
    }
    local_shell_error(error)
}

/// Open a resident session in a `local:<id>` environment.
///
/// Blocks until the shell is warm (the Visual Studio bootstrap — the slowest
/// environment — runs once here), so the first exec pays no
/// environment-establishment cost. The open is itself a preflight-guarded
/// action keyed on the environment's host id, so a token scope or approval
/// policy that governs `local:vs` execs governs `local:vs` sessions too.
async fn resident_session_open(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    Json(req): Json<ResidentOpenBody>,
) -> Result<Json<agent2ssh::resident_session::ResidentSessionInfo>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);

    // Checked before the gate chain, for the same reason /local-exec checks
    // its host first: the scope and approval checks below must be evaluated
    // against the environment that will actually host the session, not an
    // alias the client typed.
    if !is_local_host(&req.host) {
        return Err(err(
            StatusCode::BAD_REQUEST,
            format!(
                "resident sessions require host = '{LOCAL_ENV_PREFIX}<environment>', got '{}'",
                req.host
            ),
        ));
    }

    let source = source_or_env_for_request(req.source.clone(), "daemon")?;
    let PreflightResult { source, risk, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::Exec,
        &auth,
        &req.host,
        host_tags(&req.host),
        source,
        RESIDENT_OPEN_COMMAND,
        None,
        req.force,
        req.reason.clone(),
        req.change_id.clone(),
    )
    .await?;

    let reuse = match (req.reuse_key, req.expected_session_id) {
        (Some(key), expected) => {
            let caller = resident_caller(&headers, &auth)?.ok_or_else(|| {
                err(
                    StatusCode::BAD_REQUEST,
                    format!("reuse_key requires the {NAMESPACE_HEADER} header"),
                )
            })?;
            Some(
                ResidentReuse::new(caller, key, expected)
                    .map_err(|error| err(StatusCode::BAD_REQUEST, error))?,
            )
        }
        (None, Some(_)) => {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "expected_session_id requires reuse_key",
            ))
        }
        (None, None) => None,
    };
    let started = Instant::now();
    match resident_open_for_caller(&req.host, &req.launch, reuse, Some(s.shutdown.clone())).await {
        Ok(info) => {
            append_operation_audit(
                &source,
                &req.host,
                RESIDENT_OPEN_COMMAND,
                risk,
                Some(0),
                started.elapsed().as_millis(),
                None,
            );
            Ok(Json(info))
        }
        Err(error) => {
            let message = error.to_string();
            append_operation_audit(
                &source,
                &req.host,
                RESIDENT_OPEN_COMMAND,
                risk,
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(resident_open_error(error))
        }
    }
}

/// Run one command inside a resident session.
///
/// The command is authorized against the session's *own* host id — read from
/// the registry, not from the request — so a resident command cannot ride a
/// name the client made up. Per-command authorization means a resident
/// session is never a weaker path than a one-shot exec: every command pays
/// the same gate chain, every time.
async fn resident_session_exec(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
    Json(req): Json<ResidentExecBody>,
) -> Result<Json<agent2ssh::resident_session::ResidentExecResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);

    let caller = resident_caller(&headers, &auth)?;
    let host = resident_owned_session_host(id, caller.as_ref()).ok_or_else(|| {
        err(
            StatusCode::BAD_REQUEST,
            format!("unknown resident session: {id}"),
        )
    })?;

    let source = source_or_env_for_request(req.source.clone(), "daemon")?;
    ensure_command_length(&req.command)?;
    let PreflightResult { source, risk, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::Exec,
        &auth,
        &host,
        host_tags(&host),
        source,
        &req.command,
        None,
        req.force,
        req.reason.clone(),
        req.change_id.clone(),
    )
    .await?;

    let started = Instant::now();
    let result = agent2ssh::resident_session::resident_exec_with_status_core(
        id,
        req.command,
        req.timeout_secs,
        risk,
        &source,
        req.reason,
        req.change_id,
        req.side_effect,
    )
    .await;
    EXEC_COUNT.fetch_add(1, Ordering::Relaxed);
    EXEC_TOTAL_DURATION_MS.fetch_add(started.elapsed().as_millis() as u64, Ordering::Relaxed);
    result
        .map(Json)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

/// List resident sessions.
async fn resident_session_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
) -> Result<
    Json<Vec<agent2ssh::resident_session::ResidentSessionSummary>>,
    (StatusCode, Json<ErrorBody>),
> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let caller = resident_caller(&headers, &auth)?;
    Ok(Json(
        resident_visible_sessions(caller.as_ref())
            .into_iter()
            .filter(|session| scope_allows_observe_host(&auth, &session.host))
            .collect(),
    ))
}

/// Read one resident session: identity fields plus the buffer contents.
///
/// This is the "start then collect" half of the story: a command the caller
/// expects to outlive the HTTP request runs detached inside the shell, its
/// output accumulates in the session's own rolling buffer, and this read picks
/// it up later. Read-only — like listing, it consumes nothing, counts no
/// activity, and checks the token's host and command scope while remaining
/// outside the execution gate, just like an SSH session read.
async fn resident_session_get(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<Json<agent2ssh::resident_session::ResidentSessionDetail>, (StatusCode, Json<ErrorBody>)>
{
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let caller = resident_caller(&headers, &auth)?;
    let host = resident_owned_session_host(id, caller.as_ref()).ok_or_else(|| {
        err(
            StatusCode::BAD_REQUEST,
            format!("unknown resident session: {id}"),
        )
    })?;
    check_daemon_scope(&auth.scope, &host, &host_tags(&host), RESIDENT_READ_COMMAND)
        .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    agent2ssh::resident_session::resident_get_core(id)
        .await
        .map(Json)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e.to_string()))
}

/// Close a resident session, killing its shell.
async fn resident_session_close(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    Path(id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let caller = resident_caller(&headers, &auth)?;
    let host = resident_owned_session_host(id, caller.as_ref()).ok_or_else(|| {
        err(
            StatusCode::BAD_REQUEST,
            format!("unknown resident session: {id}"),
        )
    })?;
    let PreflightResult { source, risk, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::Exec,
        &auth,
        &host,
        host_tags(&host),
        source_from_transport(),
        RESIDENT_CLOSE_COMMAND,
        None,
        false,
        None,
        None,
    )
    .await?;
    let started = Instant::now();
    match agent2ssh::resident_session::resident_close_core(id).await {
        Ok(host) => {
            append_operation_audit(
                &source,
                &host,
                RESIDENT_CLOSE_COMMAND,
                risk,
                Some(0),
                started.elapsed().as_millis(),
                None,
            );
            Ok(Json(
                serde_json::json!({ "closed": true, "id": id.to_string() }),
            ))
        }
        Err(error) => Err(err(StatusCode::BAD_REQUEST, error.to_string())),
    }
}

// ── Forwards ─────────────────────────────────────────────────────────────────

/// The five fields `POST /forwards` reads. Kept separate from `ForwardRule`
/// so a minimal request without a client-generated `id` works (the old
/// `Json<ForwardRule>` shape rejected it with 422); any extra `id`, `name`,
/// `group_id` or `via` field older clients send is ignored as before, and
/// `via` is still read only from the query string.
#[derive(Debug, Deserialize)]
struct ForwardAddBody {
    host: String,
    direction: ForwardDirection,
    bind_port: u16,
    target_host: String,
    target_port: u16,
}

async fn forward_add(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Query(params): Query<HashMap<String, String>>,
    Json(req): Json<ForwardAddBody>,
) -> Result<Json<ForwardRule>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let via = params.get("via").map(String::as_str);
    let command = format!(
        "forward {} {}:{} -> {}:{}{}",
        req.direction,
        req.bind_port,
        req.target_host,
        req.host,
        req.target_port,
        via.map(|v| format!(" via {v}")).unwrap_or_default()
    );
    let PreflightResult { source, risk, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::Exec,
        &auth,
        &req.host,
        host_tags(&req.host),
        source_from_transport(),
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    let started = Instant::now();
    match forward_add_core_via(
        &req.host,
        req.direction,
        req.bind_port,
        &req.target_host,
        req.target_port,
        via,
    )
    .await
    {
        Ok(rule) => {
            append_operation_audit(
                &source,
                &req.host,
                &command,
                risk,
                Some(0),
                started.elapsed().as_millis(),
                None,
            );
            Ok(Json(rule))
        }
        Err(e) => {
            let message = e.to_string();
            append_operation_audit(
                &source,
                &req.host,
                &command,
                risk,
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(err(StatusCode::BAD_REQUEST, e))
        }
    }
}
async fn forward_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<ForwardRule>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    Ok(Json(
        forward_list_core()
            .await
            .into_iter()
            .filter(|rule| scope_allows_observe_host(&auth, &rule.host))
            .collect(),
    ))
}
async fn forward_stats(
    Extension(auth): Extension<AuthContext>,
) -> Json<Vec<agent2ssh::forward::ForwardRuleStatus>> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    Json(
        agent2ssh::forward::forward_status_core()
            .await
            .into_iter()
            .filter(|status| scope_allows_observe_host(&auth, &status.host))
            .collect(),
    )
}

#[derive(Deserialize)]
struct ForwardControlBody {
    action: String,
    #[serde(default)]
    ids: Vec<Uuid>,
    rule: Option<ForwardRule>,
    #[serde(default)]
    auto_start: bool,
}

async fn forward_control(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ForwardControlBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    if matches!(body.action.as_str(), "save" | "save_current") {
        require_admin(&auth)?;
        let rule = body
            .rule
            .ok_or_else(|| err(StatusCode::BAD_REQUEST, "rule required"))?;
        let command = format!(
            "forward save {} {}:{} -> {}:{}",
            rule.direction, rule.bind_port, rule.target_host, rule.host, rule.target_port
        );
        let pf = preflight_guarded_request(
            &s,
            ExecutionClass::Exec,
            &auth,
            &rule.host,
            host_tags(&rule.host),
            source_from_transport(),
            &command,
            None,
            false,
            None,
            None,
        )
        .await?;
        let result = if body.action == "save_current" {
            agent2ssh::forward::forward_save_current_core(rule.clone(), body.auto_start).await
        } else {
            agent2ssh::forward::forward_save_core(rule.clone(), body.auto_start).await
        }
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
        append_operation_audit(&pf.source, &rule.host, &command, pf.risk, Some(0), 0, None);
        return Ok(Json(
            serde_json::json!({"rule":result,"auto_start":body.auto_start}),
        ));
    }
    if !matches!(
        body.action.as_str(),
        "start" | "stop" | "restart" | "remove" | "probe"
    ) || body.ids.is_empty()
    {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "choose a control action and one or more ids",
        ));
    }
    let mut ids = body.ids;
    let mut seen = std::collections::HashSet::new();
    ids.retain(|id| seen.insert(*id));
    let mut results = Vec::new();
    for id in ids {
        let outcome = async {
            match body.action.as_str() {
                "start" => {
                    let _ = forward_start(
                        State(s.clone()),
                        Extension(auth.clone()),
                        Path(id.to_string()),
                    )
                    .await?;
                    Ok(serde_json::json!({"ok":true}))
                }
                "stop" => {
                    let _ = forward_stop(
                        State(s.clone()),
                        Extension(auth.clone()),
                        Path(id.to_string()),
                    )
                    .await?;
                    Ok(serde_json::json!({"ok":true}))
                }
                "restart" => {
                    let rule = forward_list_core()
                        .await
                        .into_iter()
                        .find(|rule| rule.id == id)
                        .ok_or_else(|| err(StatusCode::NOT_FOUND, "unknown forward"))?;
                    let command = format!(
                        "forward restart {} {}:{} -> {}:{}",
                        rule.direction,
                        rule.bind_port,
                        rule.target_host,
                        rule.host,
                        rule.target_port
                    );
                    let pf = preflight_guarded_request(
                        &s,
                        ExecutionClass::Exec,
                        &auth,
                        &rule.host,
                        host_tags(&rule.host),
                        source_from_transport(),
                        &command,
                        None,
                        false,
                        None,
                        None,
                    )
                    .await?;
                    let started = Instant::now();
                    let result =
                        agent2ssh::forward::forward_restart_checked(id, rule.clone()).await;
                    let error = result.as_ref().err().map(|error| error.to_string());
                    append_operation_audit(
                        &pf.source,
                        &rule.host,
                        &command,
                        pf.risk,
                        result.is_ok().then_some(0),
                        started.elapsed().as_millis(),
                        error.as_deref(),
                    );
                    result.map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
                    Ok(serde_json::json!({"ok":true}))
                }
                "remove" => {
                    let _ = forward_remove(
                        State(s.clone()),
                        Extension(auth.clone()),
                        Path(id.to_string()),
                    )
                    .await?;
                    Ok(serde_json::json!({"ok":true}))
                }
                "probe" => {
                    let rule = forward_list_core()
                        .await
                        .into_iter()
                        .find(|rule| rule.id == id)
                        .ok_or_else(|| err(StatusCode::NOT_FOUND, "unknown forward"))?;
                    let command =
                        format!("forward probe {}:{}", rule.target_host, rule.target_port);
                    let pf = preflight_guarded_request(
                        &s,
                        ExecutionClass::Exec,
                        &auth,
                        &rule.host,
                        host_tags(&rule.host),
                        source_from_transport(),
                        &command,
                        None,
                        false,
                        None,
                        None,
                    )
                    .await?;
                    let probe = agent2ssh::forward::forward_probe_checked(id, Some(rule.clone()))
                        .await
                        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
                    append_operation_audit(
                        &pf.source,
                        &rule.host,
                        &command,
                        pf.risk,
                        Some(0),
                        0,
                        probe.error.as_deref(),
                    );
                    Ok(serde_json::json!({"ok":true,"target_probe":probe}))
                }
                _ => unreachable!(),
            }
        }
        .await;
        results.push(match outcome {
            Ok(value) => serde_json::json!({"id":id,"result":value}),
            Err((status, Json(error))) => {
                serde_json::json!({"id":id,"status":status.as_u16(),"error":error})
            }
        });
    }
    Ok(Json(serde_json::json!({"results":results})))
}

async fn forward_remove(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let uuid = Uuid::parse_str(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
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
        let tags = host_tags(&rule.host);
        reject_if_gate_paused(&source, &rule.host, &command)?;
        let targets = vec![(rule.host.clone(), tags.clone())];
        reject_if_rate_limited(&s, &source, &targets, &command).await?;
        check_daemon_scope(&auth.scope, &rule.host, &tags, &command)
            .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
        let (risk, _) = authorize_command(
            &auth.scope,
            &source,
            &rule.host,
            &tags,
            None,
            &command,
            false,
            None,
            None,
        )
        .await?;
        let started = Instant::now();
        agent2ssh::forward::forward_remove_checked(uuid, Some(rule.clone()))
            .await
            .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
        append_operation_audit(
            &source,
            &rule.host,
            &command,
            risk,
            Some(0),
            started.elapsed().as_millis(),
            None,
        );
        return Ok(Json(OkBody { ok: true }));
    }
    Err(err(StatusCode::BAD_REQUEST, "unknown forward"))
}

// ── Finding 17: Single-rule start/stop ───────────────────────────────────────

async fn forward_stop(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let uuid = Uuid::parse_str(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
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
        let tags = host_tags(&rule.host);
        reject_if_gate_paused(&source, &rule.host, &command)?;
        let targets = vec![(rule.host.clone(), tags.clone())];
        reject_if_rate_limited(&s, &source, &targets, &command).await?;
        check_daemon_scope(&auth.scope, &rule.host, &tags, &command)
            .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
        let (risk, _) = authorize_command(
            &auth.scope,
            &source,
            &rule.host,
            &tags,
            None,
            &command,
            false,
            None,
            None,
        )
        .await?;
        let started = Instant::now();
        agent2ssh::forward::forward_stop_checked(uuid, Some(rule.clone()))
            .await
            .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
        append_operation_audit(
            &source,
            &rule.host,
            &command,
            risk,
            Some(0),
            started.elapsed().as_millis(),
            None,
        );
        return Ok(Json(OkBody { ok: true }));
    }
    Err(err(StatusCode::BAD_REQUEST, "unknown forward"))
}

async fn forward_start(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let uuid = Uuid::parse_str(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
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
        let tags = host_tags(&rule.host);
        reject_if_gate_paused(&source, &rule.host, &command)?;
        let targets = vec![(rule.host.clone(), tags.clone())];
        reject_if_rate_limited(&s, &source, &targets, &command).await?;
        check_daemon_scope(&auth.scope, &rule.host, &tags, &command)
            .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
        let (risk, _) = authorize_command(
            &auth.scope,
            &source,
            &rule.host,
            &tags,
            None,
            &command,
            false,
            None,
            None,
        )
        .await?;
        let started = Instant::now();
        agent2ssh::forward::forward_start_checked(uuid, Some(rule.clone()), false)
            .await
            .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
        append_operation_audit(
            &source,
            &rule.host,
            &command,
            risk,
            Some(0),
            started.elapsed().as_millis(),
            None,
        );
        return Ok(Json(OkBody { ok: true }));
    }
    Err(err(StatusCode::BAD_REQUEST, "unknown forward"))
}

// ── B25: Multi-rule forward ──────────────────────────────────────────────────

#[derive(Debug, Deserialize)]
struct MultiForwardRequest {
    host: String,
    rules: Vec<MultiForwardRuleDto>,
}

#[derive(Debug, Deserialize)]
struct MultiForwardRuleDto {
    direction: String,
    bind_port: u16,
    target_host: String,
    target_port: u16,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    group_id: Option<String>,
}

async fn forward_add_multi(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Query(params): Query<HashMap<String, String>>,
    Json(req): Json<MultiForwardRequest>,
) -> Result<Json<agent2ssh::MultiForwardResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let via = params.get("via").map(String::as_str);
    let command = format!(
        "forward multi {} ({} rules){}",
        req.host,
        req.rules.len(),
        via.map(|v| format!(" via {v}")).unwrap_or_default()
    );
    let PreflightResult { source, risk, .. } = preflight_guarded_request(
        &s,
        ExecutionClass::Exec,
        &auth,
        &req.host,
        host_tags(&req.host),
        source_from_transport(),
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    let started = Instant::now();
    let rules: Vec<agent2ssh::MultiForwardRule> = req
        .rules
        .iter()
        .enumerate()
        .map(|(index, r)| {
            let direction = match r.direction.as_str() {
                "local" => ForwardDirection::Local,
                "remote" => ForwardDirection::Remote,
                other => {
                    return Err(err(
                        StatusCode::BAD_REQUEST,
                        format!("rule {index}: invalid forward direction '{other}'"),
                    ))
                }
            };
            Ok(agent2ssh::MultiForwardRule {
                direction,
                bind_port: r.bind_port,
                target_host: r.target_host.clone(),
                target_port: r.target_port,
                name: r.name.clone(),
                group_id: r.group_id.clone(),
            })
        })
        .collect::<Result<_, _>>()?;
    match forward_add_multi_core_via(&req.host, &rules, via).await {
        Ok(result) => {
            append_operation_audit(
                &source,
                &req.host,
                &command,
                risk,
                Some(0),
                started.elapsed().as_millis(),
                None,
            );
            Ok(Json(result))
        }
        Err(e) => {
            let message = e.to_string();
            append_operation_audit(
                &source,
                &req.host,
                &command,
                risk,
                None,
                started.elapsed().as_millis(),
                Some(&message),
            );
            Err(err(StatusCode::BAD_REQUEST, e))
        }
    }
}

// ── Approvals ────────────────────────────────────────────────────────────────

async fn approvals_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<ApprovalRequestType>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    Ok(Json(
        approval_list()
            .await
            .into_iter()
            .filter(|request| scope_allows_observe_host(&auth, &request.host))
            .collect(),
    ))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ApprovalApproveBody {
    /// Approve this command instead of the requested one.
    #[serde(default, deserialize_with = "deserialize_approval_command")]
    command: Option<String>,
}

fn deserialize_approval_command<'de, D>(deserializer: D) -> Result<Option<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    // The legacy empty object still approves the original. An explicit but
    // invalid replacement must never be interpreted as that empty object.
    String::deserialize(deserializer).map(Some)
}

fn require_approval_instance(
    headers: &axum::http::HeaderMap,
) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    require_approval_instance_for(headers, *APPROVAL_INSTANCE)
}

fn require_approval_instance_for(
    headers: &axum::http::HeaderMap,
    instance: Uuid,
) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    if let Some(expected) = headers.get(EXPECTED_APPROVAL_INSTANCE) {
        let matches = expected
            .to_str()
            .ok()
            .and_then(|id| Uuid::parse_str(id).ok())
            == Some(instance);
        if !matches {
            return Err((
                StatusCode::CONFLICT,
                Json(ErrorBody::coded(
                    "approval_instance_changed",
                    "the confirmed approval belongs to a different daemon instance",
                )),
            ));
        }
    }
    Ok(())
}

/// Approve a pending request. An empty body approves the command as requested;
/// `{"command": "..."}` approves that text instead (re-assessed, and only
/// for requests that can run a different command). A malformed body is an
/// error, never a plain approval.
async fn approval_approve(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    headers: axum::http::HeaderMap,
    body: axum::body::Bytes,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    require_approval_instance(&headers)?;
    let uuid = Uuid::parse_str(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    let rewritten = if body.iter().all(u8::is_ascii_whitespace) {
        None
    } else {
        serde_json::from_slice::<ApprovalApproveBody>(&body)
            .map_err(|e| {
                err(
                    StatusCode::BAD_REQUEST,
                    format!("invalid approve body: {e}"),
                )
            })?
            .command
    };
    let result = match rewritten {
        Some(command) => {
            ensure_command_length(&command)?;
            approval_approve_rewritten(uuid, &command).await
        }
        None => approval_respond(uuid, true).await,
    };
    result
        .map(|_| Json(OkBody { ok: true }))
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}
async fn approval_reject(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    headers: axum::http::HeaderMap,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    require_approval_instance(&headers)?;
    let uuid = Uuid::parse_str(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    approval_respond(uuid, false)
        .await
        .map(|_| Json(OkBody { ok: true }))
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

#[derive(Deserialize)]
struct ApprovalRespondBody {
    approved: bool,
}

/// Generic approval respond endpoint used by notification action URLs.
/// Accepts a JSON body with `approved: bool`.
async fn approval_respond_generic(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    Json(body): Json<ApprovalRespondBody>,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let uuid = Uuid::parse_str(&id).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    approval_respond(uuid, body.approved)
        .await
        .map(|_| Json(OkBody { ok: true }))
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

// ── Approval policies ────────────────────────────────────────────────────────

#[derive(Deserialize)]
struct ApprovalCheckBody {
    host: String,
    command: String,
}
#[derive(Serialize)]
struct ApprovalCheckResult {
    requires_approval: bool,
    matched_policy: Option<String>,
    risk_level: RiskLevel,
    ttl_secs: Option<u64>,
}

async fn list_policies(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<Vec<ApprovalPolicy>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    list_approval_policies()
        .map(Json)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

async fn put_policies(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(policies): Json<Vec<ApprovalPolicy>>,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    save_approval_policies(&policies)
        .map(|_| Json(OkBody { ok: true }))
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

// The editor projects public fields only. A client must identify each
// previously-read row by its original index and send the reviewed revision.
async fn approval_editor_read(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<agent2ssh::approval_editor::Snapshot>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::approval_editor::snapshot()
        .map(Json)
        .map_err(|_| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "Cannot read the current approval policy document",
            )
        })
}

async fn approval_editor_write(
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
    Json(body): Json<agent2ssh::approval_editor::Edit>,
) -> Result<Json<agent2ssh::approval_editor::Snapshot>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    require_approval_instance(&headers)?;
    agent2ssh::approval_editor::validate(&body.rules)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    agent2ssh::approval_editor::save(body)
        .map_err(|_| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "Cannot confirm the saved policy document; read it again",
            )
        })?
        .map(Json)
        .ok_or_else(|| {
            err(
                StatusCode::CONFLICT,
                "Approval rules changed; reload before saving",
            )
        })
}

#[derive(Deserialize)]
struct RulePreview {
    host: String,
    command: String,
    rules: Vec<agent2ssh::approval_editor::Rule>,
}

async fn approval_editor_preview(
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
    Json(body): Json<RulePreview>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    require_approval_instance(&headers)?;
    ensure_command_length(&body.command)?;
    if body.host.trim().is_empty() || body.command.trim().is_empty() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Host and command are required",
        ));
    }
    agent2ssh::approval_editor::validate(&body.rules)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    let target = command_authorization_target(&body.host);
    let risk = apply_risk_override(
        effective_command_risk(&body.command).await,
        target.risk_override,
    );
    let (positions, active): (Vec<_>, Vec<_>) = body
        .rules
        .into_iter()
        .enumerate()
        .filter(|(_, row)| row.enabled)
        .map(|(index, row)| (index, row.policy))
        .unzip();
    let found = agent2ssh::approval::first_matching_policy(
        &active,
        &body.host,
        &target.tags,
        &body.command,
        risk,
    );
    let mode = load_approval_posture();
    let matched = found.map(|i| &active[i]);
    let by_policy = matched.is_some_and(|p| p.requires_approval);
    let blocked = risk == RiskLevel::Blocked
        && !agent2ssh::execution_control::can_review_blocked_command(
            &body.command,
            target.risk_override,
        )
        .await;
    Ok(Json(serde_json::json!({
        "matched_index": found.map(|i| positions[i]),
        "matched_policy": matched.map(|p| &p.name),
        "policy_requires_approval": by_policy,
        "requires_approval": !blocked && (risk == RiskLevel::Blocked || mode.requires_card(risk, by_policy, false)),
        "risk_level": risk,
        "blocked": blocked,
        "tags": target.tags,
        "mode": mode,
        "ttl_secs": matched.filter(|p|p.requires_approval).and_then(|p| p.ttl_secs)
    })))
}

async fn approval_check(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ApprovalCheckBody>,
) -> Result<Json<ApprovalCheckResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    ensure_command_length(&body.command)?;
    let target = command_authorization_target(&body.host);
    check_daemon_scope(&auth.scope, &body.host, &target.tags, &body.command)
        .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    let risk = apply_risk_override(
        effective_command_risk(&body.command).await,
        target.risk_override,
    );
    let result = check_approval_required(&body.host, &target.tags, &body.command, risk)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    let requires_approval = if risk == RiskLevel::Blocked {
        agent2ssh::execution_control::can_review_blocked_command(
            &body.command,
            target.risk_override,
        )
        .await
    } else {
        load_approval_posture().requires_card(risk, result.is_some(), false)
    };
    Ok(Json(ApprovalCheckResult {
        requires_approval,
        matched_policy: result.as_ref().map(|p| p.name.clone()),
        risk_level: risk,
        ttl_secs: result.and_then(|p| p.ttl_secs),
    }))
}

// ── Risk check ───────────────────────────────────────────────────────────────

async fn risk_check(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<RiskCheckBody>,
) -> Result<Json<RiskCheckResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    ensure_command_length(&body.command)?;
    if let Some(host) = body.host.as_deref() {
        let tags = host_tags(host);
        check_daemon_scope(&auth.scope, host, &tags, &body.command)
            .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    }
    let host_override = body
        .host
        .as_deref()
        .and_then(|host| command_authorization_target(host).risk_override);
    // A marker, not the pattern. `classify_with_user_rules` answers only whether
    // *some* user rule matched — it returns the level, not the rule — so every
    // match collapses to this one literal and `matched_rule` has exactly two
    // possible values: `null`, or `"user_rule"`. `docs/api.yaml` states that
    // domain, and the caller cannot learn which pattern fired.
    let matched_rule = classify_with_user_rules(&body.command)
        .await
        .map(|_| "user_rule".to_string());
    let risk = apply_risk_override(effective_command_risk(&body.command).await, host_override);
    Ok(Json(RiskCheckResult {
        risk_level: risk,
        matched_rule,
    }))
}

// ── Exec Preview ────────────────────────────────────────────────────────────

async fn exec_preview(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ExecPreviewBody>,
) -> Result<Json<ExecPlan>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    ensure_command_length(&body.command)?;

    if let Some(hosts) = body.hosts {
        for (host, tags) in targets_for_exec_multi(&hosts, &body.tags) {
            check_daemon_scope(&auth.scope, &host, &tags, &body.command)
                .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
        }
        // Multi-host preview
        agent2ssh::core::preview_exec_multi_for_target(
            hosts,
            &body.command,
            body.tags,
            body.timeout_secs,
            true,
        )
        .await
        .map(Json)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
    } else if let Some(host) = body.host {
        // Single-host preview
        let tags = host_tags(&host);
        check_daemon_scope(&auth.scope, &host, &tags, &body.command)
            .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
        agent2ssh::core::preview_exec_for_target(&host, &body.command, body.timeout_secs, true)
            .await
            .map(Json)
            .map_err(|e| err(StatusCode::BAD_REQUEST, e))
    } else {
        Err(err(StatusCode::BAD_REQUEST, "host or hosts required"))
    }
}

// ── Connections ──────────────────────────────────────────────────────────────

async fn connection_status(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<ConnectionStatus>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    Ok(Json(
        list_active_connections()
            .await
            .into_iter()
            .filter(|status| scope_allows_observe_host(&auth, &status.host))
            .collect(),
    ))
}
#[derive(Clone, Copy, PartialEq)]
enum ConnectionAction {
    Connect,
    Disconnect,
    Reconnect,
}

impl ConnectionAction {
    fn policy_command(self) -> &'static str {
        match self {
            Self::Connect | Self::Reconnect => "connect",
            Self::Disconnect => "disconnect",
        }
    }
}

async fn ssh_connect(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(host): Path<String>,
    headers: axum::http::HeaderMap,
    body: Bytes,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    control_connection(s, auth, host, headers, body, ConnectionAction::Connect).await
}

async fn ssh_reconnect(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(host): Path<String>,
    headers: axum::http::HeaderMap,
    body: Bytes,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    control_connection(s, auth, host, headers, body, ConnectionAction::Reconnect).await
}

async fn ssh_disconnect(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(host): Path<String>,
    headers: axum::http::HeaderMap,
    body: Bytes,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    control_connection(s, auth, host, headers, body, ConnectionAction::Disconnect).await
}

fn check_connection_route(
    host: &str,
    expected: &agent2ssh::route_binding::ExpectedRoute,
) -> Result<agent2ssh::types::AppConfig, (StatusCode, Json<ErrorBody>)> {
    let config = load_config().map_err(|e| err(StatusCode::CONFLICT, e))?;
    agent2ssh::route_binding::validate_routes(
        &config,
        &[host.to_owned()],
        std::slice::from_ref(expected),
    )
    .map_err(|e| {
        (
            StatusCode::CONFLICT,
            Json(ErrorBody::coded(
                "route_changed",
                format!("SSH route changed: {e:#}"),
            )),
        )
    })?;
    Ok(config)
}

async fn control_connection(
    s: AppState,
    auth: AuthContext,
    host: String,
    headers: axum::http::HeaderMap,
    body: Bytes,
    action: ConnectionAction,
) -> Result<Json<OkBody>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let bound = headers.contains_key(remote_workflow::INSTANCE_HEADER);
    let expected = if bound {
        if agent2ssh::types::is_local_host(&host) {
            return Err(err(StatusCode::BAD_REQUEST, "Expected an SSH host alias"));
        }
        let data = serde_json::from_slice(&body)
            .map_err(|_| err(StatusCode::BAD_REQUEST, "Expected a confirmed SSH route"))?;
        let route = remote_workflow::management::parse_connection_route(data)?;
        check_connection_route(&host, &route)?;
        Some(route)
    } else {
        None
    };

    let source = source_from_transport();
    let command = action.policy_command();
    let tags = host_tags(&host);
    let reconnect = action == ConnectionAction::Reconnect;
    let risk = if reconnect {
        preflight_guarded_request(
            &s,
            ExecutionClass::Exec,
            &auth,
            &host,
            tags,
            source.clone(),
            command,
            None,
            false,
            Some("manual reconnect".into()),
            None,
        )
        .await?
        .risk
    } else {
        reject_if_gate_paused(&source, &host, command)?;
        let targets = vec![(host.clone(), tags.clone())];
        reject_if_rate_limited(&s, &source, &targets, command).await?;
        check_daemon_scope(&auth.scope, &host, &tags, command)
            .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
        authorize_command(
            &auth.scope,
            &source,
            &host,
            &tags,
            None,
            command,
            false,
            None,
            None,
        )
        .await?
        .0
    };

    let started = Instant::now();
    let result = run_connection_action(&host, action, expected.as_ref()).await;
    let failure = result.as_ref().err().map(|(_, body)| body.0.error.as_str());
    append_operation_audit(
        &source,
        &host,
        command,
        risk,
        result.is_ok().then_some(0),
        started.elapsed().as_millis(),
        failure.or(reconnect.then_some("manual reconnect")),
    );
    result.map(|()| Json(OkBody { ok: true }))
}

async fn run_connection_action(
    host: &str,
    action: ConnectionAction,
    expected: Option<&agent2ssh::route_binding::ExpectedRoute>,
) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    let config = expected
        .map(|route| check_connection_route(host, route))
        .transpose()?;
    let result = match (action, config) {
        (ConnectionAction::Disconnect, Some(_)) => {
            agent2ssh::connection::disconnect_host_with_route(host, expected).await
        }
        (ConnectionAction::Disconnect, None) => disconnect_host(host).await,
        (action, Some(config)) => {
            let profile = config
                .hosts
                .iter()
                .find(|profile| profile.name == host)
                .ok_or_else(|| err(StatusCode::CONFLICT, "The confirmed host is unavailable."))?;
            agent2ssh::connection::connect_host_with_config(
                profile,
                &config,
                action == ConnectionAction::Reconnect,
            )
            .await
        }
        (ConnectionAction::Connect, None) => connect_host(host).await,
        (ConnectionAction::Reconnect, None) => agent2ssh::connection::reconnect_host(host).await,
    };
    if result.is_err() {
        if let Some(route) = expected {
            // Prefer a route conflict if a concurrent edit raced the pool operation.
            check_connection_route(host, route)?;
        }
    }
    result.map_err(|error| err(StatusCode::BAD_REQUEST, error))
}

// Versioned portable-configuration sync status. Credentials are resolved by
// the core sync layer from webdav.toml/environment and are never serialized.
async fn webdav_sync_status_handler(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<agent2ssh::WebDavSyncStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    agent2ssh::webdav_status(agent2ssh::WebDavSyncOptions::default())
        .await
        .map(Json)
        .map_err(|e| err(StatusCode::BAD_GATEWAY, e))
}

// PA10 · Desktop WebDAV backup sync
//
// These routes drive the desktop encrypted-blob format (`webdav_sync.json` +
// credential vault), not the versioned CLI sync behind `GET /webdav/status`
// (`webdav.toml`). `pull` only downloads and validates a backup into a local
// download id without touching live configuration; `restore` is the only route
// that overwrites portable configuration, and it takes a rollback snapshot
// first.

fn webdav_error(
    error: agent2ssh::desktop_webdav::DesktopWebDavError,
) -> (StatusCode, Json<ErrorBody>) {
    use agent2ssh::desktop_webdav::DesktopWebDavError as Error;
    match error {
        Error::CheckFailed(message) => (
            StatusCode::FAILED_DEPENDENCY,
            Json(ErrorBody::coded("webdav_check_failed", message)),
        ),
        Error::Conflict(message) => (
            StatusCode::CONFLICT,
            Json(ErrorBody::coded("webdav_sync_conflict", message)),
        ),
        Error::TargetChanged => (
            StatusCode::PRECONDITION_FAILED,
            Json(ErrorBody::coded(
                "webdav_target_changed",
                "WebDAV target changed; reload settings and confirm again",
            )),
        ),
        Error::Invalid(message) => (
            StatusCode::BAD_REQUEST,
            Json(ErrorBody::coded("webdav_invalid", message)),
        ),
        Error::Locked(message) => (
            StatusCode::CONFLICT,
            Json(ErrorBody::coded("credential_store_locked", message)),
        ),
        Error::Backup(message) => (
            StatusCode::BAD_REQUEST,
            Json(ErrorBody::coded("invalid_backup", message)),
        ),
        Error::Remote(message) => (
            StatusCode::BAD_GATEWAY,
            Json(ErrorBody::coded("webdav_remote_error", message)),
        ),
        Error::Storage(message) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(ErrorBody::coded("webdav_storage_error", message)),
        ),
    }
}

async fn webdav_config_get(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<agent2ssh::desktop_webdav::DesktopWebDavConfigView>, (StatusCode, Json<ErrorBody>)>
{
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    Ok(Json(agent2ssh::desktop_webdav::desktop_config_view()))
}

#[derive(Deserialize)]
struct WebDavConfigPutBody {
    #[serde(default)]
    enabled: Option<bool>,
    #[serde(default)]
    url: Option<String>,
    #[serde(default)]
    username: Option<String>,
    #[serde(default, alias = "remotePath")]
    remote_path: Option<String>,
    #[serde(default)]
    password: Option<String>,
    #[serde(default, alias = "clearPassword")]
    clear_password: bool,
    #[serde(default, alias = "syncPassword")]
    sync_password: Option<String>,
    #[serde(default, alias = "clearSyncPassword")]
    clear_sync_password: bool,
}

async fn webdav_config_put(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<WebDavConfigPutBody>,
) -> Result<Json<agent2ssh::desktop_webdav::DesktopWebDavConfigView>, (StatusCode, Json<ErrorBody>)>
{
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let update = agent2ssh::desktop_webdav::WebDavConfigUpdate {
        enabled: body.enabled,
        url: body.url,
        username: body.username,
        remote_path: body.remote_path,
        password: body.password,
        clear_password: body.clear_password,
        sync_password: body.sync_password,
        clear_sync_password: body.clear_sync_password,
    };
    agent2ssh::desktop_webdav::desktop_apply_config_update(update)
        .map(Json)
        .map_err(webdav_error)
}

async fn webdav_test(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    body: axum::body::Bytes,
) -> Result<Json<agent2ssh::desktop_webdav::DesktopWebDavStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let request = optional_webdav_body::<WebDavTargetBody>(&body)?;
    agent2ssh::desktop_webdav::desktop_test_connection(
        request.as_ref().and_then(|b| b.expected_target.as_ref()),
    )
    .await
    .map(Json)
    .map_err(webdav_error)
}

#[derive(Deserialize)]
struct WebDavTargetBody {
    #[serde(default)]
    sync_context: bool,
    expected_target: Option<agent2ssh::desktop_webdav::ExpectedWebDavTarget>,
}

async fn webdav_push_handler(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    body: axum::body::Bytes,
) -> Result<Json<agent2ssh::desktop_webdav::DesktopWebDavStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let request = optional_webdav_body::<WebDavTargetBody>(&body)?;
    agent2ssh::desktop_webdav::desktop_upload(
        request.as_ref().and_then(|b| b.expected_target.as_ref()),
        request.as_ref().is_some_and(|b| b.sync_context),
    )
    .await
    .map(Json)
    .map_err(webdav_error)
}

async fn webdav_pull_handler(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    body: axum::body::Bytes,
) -> Result<Json<agent2ssh::desktop_webdav::DesktopWebDavPullResult>, (StatusCode, Json<ErrorBody>)>
{
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let request = optional_webdav_body::<WebDavTargetBody>(&body)?;
    agent2ssh::desktop_webdav::desktop_pull(
        request.as_ref().and_then(|b| b.expected_target.as_ref()),
    )
    .await
    .map(Json)
    .map_err(webdav_error)
}

#[derive(Deserialize, Default)]
struct WebDavRestoreBody {
    expected_target: Option<agent2ssh::desktop_webdav::ExpectedWebDavTarget>,
    #[serde(default, alias = "downloadId")]
    download_id: Option<String>,
}

// Empty POSTs are the legacy protocol. A nonempty, malformed request
// must never silently become an unconditional upload or restore.
fn optional_webdav_body<T: serde::de::DeserializeOwned>(
    body: &[u8],
) -> Result<Option<T>, (StatusCode, Json<ErrorBody>)> {
    if body.is_empty() {
        return Ok(None);
    }
    let invalid = || err(StatusCode::BAD_REQUEST, "invalid WebDAV request");
    let value: serde_json::Value = serde_json::from_slice(body).map_err(|_| invalid())?;
    if !value.is_object()
        || value
            .get("expected_target")
            .is_some_and(|target| !target.is_object())
    {
        return Err(invalid());
    }
    serde_json::from_value(value)
        .map(Some)
        .map_err(|_| invalid())
}

async fn webdav_restore_handler(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    body: axum::body::Bytes,
) -> Result<
    Json<agent2ssh::desktop_webdav::DesktopWebDavRestoreResult>,
    (StatusCode, Json<ErrorBody>),
> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let body = optional_webdav_body::<WebDavRestoreBody>(&body)?.unwrap_or_default();
    let download_id = body
        .download_id
        .as_deref()
        .filter(|id| !id.trim().is_empty());
    agent2ssh::desktop_webdav::desktop_restore(download_id, body.expected_target.as_ref())
        .await
        .map(Json)
        .map_err(webdav_error)
}

// ── Webhook config ───────────────────────────────────────────────────────────

fn webhook_settings_reply(config: &WebhookConfig, bound: bool) -> WebhookConfigView {
    let mut view = webhook_config_view(config);
    if bound {
        view.secret_configured = Some(
            view.config
                .secret
                .take()
                .is_some_and(|secret| !secret.is_empty()),
        );
    }
    view
}

async fn get_webhook_config(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
) -> Result<Json<WebhookConfigView>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let config = load_webhook_config().unwrap_or_default();
    Ok(Json(webhook_settings_reply(
        &config,
        headers.contains_key(remote_workflow::INSTANCE_HEADER),
    )))
}

#[derive(Deserialize)]
struct WebhookConfigPutBody {
    #[serde(flatten)]
    config: WebhookConfig,
    expected_revision: Option<String>,
    #[serde(default)]
    retain_secret: bool,
}

async fn set_webhook_config(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    headers: axum::http::HeaderMap,
    Json(body): Json<WebhookConfigPutBody>,
) -> Result<Json<WebhookConfigView>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let bound = headers.contains_key(remote_workflow::INSTANCE_HEADER);
    run_management(move || {
        // Snapshot and backup restores also write webhook.toml under this lock.
        let _write = agent2ssh::store::hosts_file_lock()
            .map_err(|error| err(StatusCode::CONFLICT, error))?;
        let mut config = body.config;
        if bound {
            let current = load_webhook_config().unwrap_or_default();
            if body.expected_revision.as_deref()
                != Some(&agent2ssh::notify::webhook_config_revision(&current))
            {
                return Err((
                    StatusCode::CONFLICT,
                    Json(ErrorBody::coded(
                        "webhook_config_changed",
                        "Webhook configuration changed. Reload it before saving.",
                    )),
                ));
            }
            if body.retain_secret {
                if config.secret.is_some() {
                    return Err(err(
                        StatusCode::BAD_REQUEST,
                        "Choose whether to retain or replace the signing secret",
                    ));
                }
                config.secret = current.secret;
            }
        }
        save_webhook_config(&config).map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
        Ok(Json(webhook_settings_reply(&config, bound)))
    })
    .await
}

#[derive(Deserialize, Default)]
struct WebhookTestBody {
    #[serde(default)]
    expected_revision: Option<String>,
}

async fn test_webhook(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<WebhookTestBody>,
) -> Result<Json<WebhookTestResponse>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let expected_revision = body
        .expected_revision
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| {
            (
                StatusCode::BAD_REQUEST,
                Json(ErrorBody::coded(
                    "webhook_expected_revision_required",
                    "expected_revision from GET /webhook/config is required",
                )),
            )
        })?;
    send_webhook_test(expected_revision)
        .await
        .map(Json)
        .map_err(|error| match error {
            WebhookTestError::ConfigChanged { .. } => (
                StatusCode::CONFLICT,
                Json(ErrorBody::coded(
                    "webhook_config_changed",
                    "webhook configuration changed since it was confirmed; reload and confirm again",
                )),
            ),
            WebhookTestError::NotConfigured => (
                StatusCode::BAD_REQUEST,
                Json(ErrorBody::coded(
                    "webhook_not_configured",
                    "no webhook URL is configured; save a target before testing",
                )),
            ),
            WebhookTestError::InvalidTarget => (
                StatusCode::BAD_REQUEST,
                Json(ErrorBody::coded(
                    "webhook_invalid_target",
                    "the saved webhook URL is not a valid http:// or https:// target",
                )),
            ),
            WebhookTestError::Encoding(message) => (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(ErrorBody::coded("webhook_test_failed", message)),
            ),
        })
}

async fn get_webhook_status(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<WebhookStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    Ok(Json(webhook_status()))
}

// ── Playbooks ─────────────────────────────────────────────────────────────────

async fn list_playbooks(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<Vec<serde_json::Value>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    agent2ssh::playbook::load_playbook_documents()
        .map(Json)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

const PLAYBOOK_RUN_CONFLICT: &str =
    "playbook definition changed since the preview; reload, preview and confirm again";

// A raw snapshot and its executable projection must always come from the same read.
fn playbook_snapshot(
    name: &str,
    expected: Option<&serde_json::Value>,
    conflict: &'static str,
) -> Result<(serde_json::Value, Playbook), (StatusCode, Json<ErrorBody>)> {
    let document = agent2ssh::playbook::load_playbook_documents()
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?
        .into_iter()
        .find(|p| p.get("name").and_then(|n| n.as_str()) == Some(name))
        .ok_or_else(|| {
            err(
                StatusCode::BAD_REQUEST,
                format!("playbook not found: '{name}'"),
            )
        })?;
    if let Some(expected) = expected.filter(|value| *value != &document) {
        // Validate only to distinguish a malformed request from a stale preview.
        // Comparing typed projections would hide edits to extension fields.
        serde_json::from_value::<Playbook>(expected.clone()).map_err(|e| {
            err(
                StatusCode::BAD_REQUEST,
                format!("invalid expected_playbook: {e}"),
            )
        })?;
        return Err(err(StatusCode::CONFLICT, conflict));
    }
    let typed = serde_json::from_value(document.clone())
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok((document, typed))
}

async fn list_playbook_documents(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<Vec<serde_json::Value>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    agent2ssh::playbook::load_playbook_documents()
        .map(Json)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

#[derive(Deserialize)]
struct CheckedPlaybookDocument {
    document: serde_json::Value,
    // Mandatory: explicit null means the target must not exist.
    expected: serde_json::Value,
}

async fn save_playbook_document(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<CheckedPlaybookDocument>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let expected = if body.expected.is_null() {
        None
    } else {
        Some(&body.expected)
    };
    agent2ssh::playbook::save_playbook_document_checked(body.document, expected)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?
        .map(Json)
        .ok_or_else(|| err(StatusCode::CONFLICT, "playbook changed since it was loaded"))
}

async fn run_playbook_owned(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<PlaybookRunBody>,
) -> Result<Json<PlaybookRunResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let source = source_or_env_for_request(body.source, "daemon")?;
    let run_id = body.run_id.unwrap_or_else(Uuid::new_v4);
    let change_id = body.change_id.or_else(|| Some(run_id.to_string()));
    let reason = Some(format!(
        "playbook={} run_id={run_id} {}",
        body.playbook,
        body.reason.as_deref().unwrap_or_default()
    ));
    reject_if_gate_paused(&source, &body.host, &format!("playbook:{}", body.playbook))?;
    let targets = vec![(body.host.clone(), host_tags(&body.host))];
    reject_if_rate_limited(
        &s,
        &source,
        &targets,
        &format!("playbook:{}", body.playbook),
    )
    .await?;
    // Snapshot the stored definition once. Dry-run resolution, risk analysis,
    // any approval wait and the final execution all use this one snapshot, so
    // an edit or delete by another client after this point cannot change what
    // runs. The lock for playbooks.toml is not held here or while waiting for
    // an approval: only the short read/write in the store takes it.
    let (_, playbook) = playbook_snapshot(
        &body.playbook,
        body.expected_playbook.as_ref(),
        PLAYBOOK_RUN_CONFLICT,
    )?;
    let params_for_dry_run = body.params.clone().unwrap_or_default();
    let dry_run = dry_run_playbook_definition(&playbook, &params_for_dry_run)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    let route_key = body
        .route_key
        .ok_or_else(|| err(StatusCode::BAD_REQUEST, "playbook routing snapshot missing"))?;
    let current = agent2ssh::session::resolve_host(&body.host)
        .and_then(|host| agent2ssh::connection::connection_identity(&host))
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    if current != route_key {
        return Err(err(
            StatusCode::CONFLICT,
            "playbook host routing changed; no commands dispatched",
        ));
    }
    let playbook_risk_override = playbook.risk_override;
    let force = body.force;
    let mut approved_steps = Vec::new();
    let audit_contexts: Vec<_> = dry_run
        .steps
        .iter()
        .map(|step| {
            agent2ssh::store::ExecAuditContext::new(Some(format!(
                "run_id={run_id} step={}",
                step.step + 1
            )))
        })
        .collect();
    let tags = targets
        .first()
        .map(|(_, tags)| tags.clone())
        .unwrap_or_default();
    for step in &dry_run.steps {
        if !step.runtime_variables.is_empty() {
            continue;
        }
        let base_risk = effective_command_risk(&step.command_resolved).await;
        let step_risk = apply_risk_override(base_risk, playbook_risk_override);
        if step_risk == RiskLevel::Blocked
            && !agent2ssh::execution_control::can_review_blocked_command(
                &step.command_resolved,
                playbook_risk_override,
            )
            .await
        {
            append_rejected_exec_audit(
                &source,
                &body.host,
                &step.command_resolved,
                step_risk,
                "playbook step blocked by risk policy",
                change_id.as_deref(),
            );
            return Err(err(
                StatusCode::BAD_REQUEST,
                format!(
                    "playbook step blocked by risk policy: '{}'",
                    step.command_resolved
                ),
            ));
        }
        let (risk, approved) = agent2ssh::store::with_exec_audit_context(
            audit_contexts[step.step].clone(),
            authorize_command(
                &auth.scope,
                &source,
                &body.host,
                &tags,
                playbook_risk_override,
                &step.command_resolved,
                force,
                reason.clone(),
                change_id.clone(),
            ),
        )
        .await?;
        if approved && risk == RiskLevel::High {
            approved_steps.push(step.step);
        }
    }
    let dynamic_scope = auth.scope.clone();
    let dynamic_host = body.host.clone();
    let dynamic_source = source.clone();
    let dynamic_reason = reason.clone();
    let dynamic_change = change_id.clone();
    agent2ssh::playbook::run_playbook_guarded(
        &playbook,
        &body.host,
        force,
        body.params.as_ref(),
        reason,
        change_id,
        Some(source),
        &approved_steps,
        Some(s.shutdown.clone()),
        Some(&audit_contexts),
        move |_, command, dynamic| {
            let scope = dynamic_scope.clone();
            let host = dynamic_host.clone();
            let source = dynamic_source.clone();
            let reason = dynamic_reason.clone();
            let change = dynamic_change.clone();
            let tags = tags.clone();
            async move {
                agent2ssh::core::validate_command_length(&command)?;
                let current = agent2ssh::connection::connection_identity(
                    &agent2ssh::session::resolve_host(&host)?,
                )?;
                if current != route_key {
                    return Err(anyhow::anyhow!(
                        "playbook host routing changed before dispatch"
                    ));
                }
                check_daemon_scope(&scope, &host, &host_tags(&host), &command)
                    .map_err(anyhow::Error::msg)?;
                reject_if_gate_paused(&source, &host, &command)
                    .map_err(|(_, Json(error))| anyhow::anyhow!(error.error))?;
                if !dynamic {
                    return Ok(false);
                }
                let (risk, approved) = authorize_command(
                    &scope,
                    &source,
                    &host,
                    &tags,
                    playbook_risk_override,
                    &command,
                    force,
                    reason,
                    change,
                )
                .await
                .map_err(|(_, Json(error))| anyhow::anyhow!(error.error))?;
                Ok(approved && risk == RiskLevel::High)
            }
        },
    )
    .await
    .map(|mut result| {
        result.run_id = Some(run_id);
        Json(result)
    })
    .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

/// Synchronous callers wait on the same daemon-owned job as background
/// callers. Disconnecting the client cannot abandon an in-flight step or
/// change what executes next.
async fn run_playbook(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<PlaybookRunBody>,
) -> Result<Json<PlaybookRunResult>, (StatusCode, Json<ErrorBody>)> {
    let Json(start) = playbook_start(State(s.clone()), Extension(auth.clone()), Json(body)).await?;
    let id = serde_json::from_value::<Uuid>(start["run_id"].clone())
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    let completion = s
        .playbook_runs
        .lock()
        .await
        .get(&id)
        .map(|record| record.completion.clone())
        .ok_or_else(|| {
            err(
                StatusCode::NOT_FOUND,
                "playbook result unavailable; do not replay",
            )
        })?;
    loop {
        let notified = completion.notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if let Some(outcome) = completion.result.get() {
            if let Some(result) = outcome.get("result") {
                return serde_json::from_value(result.clone())
                    .map(Json)
                    .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e));
            }
            let status = outcome["status"]
                .as_u64()
                .and_then(|status| StatusCode::from_u16(status as u16).ok())
                .unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
            let body = serde_json::from_value(outcome["error"].clone())
                .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
            return Err((status, Json(body)));
        }
        notified.await;
    }
}

#[derive(Default)]
struct PlaybookCompletion {
    result: std::sync::OnceLock<serde_json::Value>,
    notify: tokio::sync::Notify,
}

struct PlaybookRunRecord {
    fingerprint: [u8; 32],
    host: String,
    owner: [u8; 32],
    name: String,
    completion: Arc<PlaybookCompletion>,
    finished: Option<Instant>,
}

async fn playbook_start(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(mut body): Json<PlaybookRunBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    use work_receipts::ReceiptState;
    let id = body.run_id.unwrap_or_else(Uuid::new_v4);
    body.run_id = Some(id);
    body.source = Some(source_or_env_for_request(body.source.take(), "daemon")?);
    let fingerprint = work_receipts::fingerprint(&body)?;
    if !scope_allows_observe_host(&auth, &body.host) {
        return Err(err(StatusCode::FORBIDDEN, "scope denied for host"));
    }
    let host = body.host.clone();
    let drain = s.drain_registry.register().await;
    let reservation = {
        let mut runs = s.playbook_runs.lock().await;
        // The duplicate check precedes definition lookup; the approved job
        // cannot be replayed just because the stored definition was edited.
        (|| -> Result<bool, (StatusCode, Json<ErrorBody>)> {
            runs.retain(|_, record| {
                record
                    .finished
                    .is_none_or(|at| at.elapsed() < std::time::Duration::from_secs(3600))
            });
            if let Some(record) = runs.get(&id) {
                if record.owner != auth.principal || record.fingerprint != fingerprint {
                    return Err((
                        StatusCode::CONFLICT,
                        Json(ErrorBody::coded(
                            "playbook_request_conflict",
                            "run_id belongs to another request",
                        )),
                    ));
                }
                return Ok(false);
            }
            if let Some(receipt) = s.playbook_receipts.lookup(id)? {
                let code = if receipt.matches(&auth, &host, fingerprint) {
                    "playbook_run_unavailable"
                } else {
                    "playbook_request_conflict"
                };
                return Err((
                    StatusCode::CONFLICT,
                    Json(ErrorBody::coded(
                        code,
                        "run ID was already reserved; do not replay",
                    )),
                ));
            }
            let config =
                agent2ssh::store::load_config().map_err(|e| err(StatusCode::CONFLICT, e))?;
            if let Some(expected) = &body.expected_route {
                agent2ssh::route_binding::validate_routes(
                    &config,
                    std::slice::from_ref(&host),
                    std::slice::from_ref(expected),
                )
                .map_err(|e| {
                    (
                        StatusCode::CONFLICT,
                        Json(ErrorBody::coded("route_changed", e)),
                    )
                })?;
            }
            let profile = config
                .hosts
                .into_iter()
                .find(|profile| profile.name == host)
                .ok_or_else(|| err(StatusCode::BAD_REQUEST, "unknown playbook host"))?;
            body.route_key = Some(
                agent2ssh::connection::connection_identity(&profile)
                    .map_err(|e| err(StatusCode::BAD_REQUEST, e))?,
            );
            let (document, definition) = playbook_snapshot(
                &body.playbook,
                body.expected_playbook.as_ref(),
                PLAYBOOK_RUN_CONFLICT,
            )?;
            dry_run_playbook_definition(&definition, &body.params.clone().unwrap_or_default())
                .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
            body.expected_playbook = Some(document);
            let oldest = if runs.len() >= 64 {
                Some(
                    runs.iter()
                        .filter_map(|(id, record)| record.finished.map(|at| (*id, at)))
                        .min_by_key(|(_, at)| *at)
                        .ok_or_else(|| {
                            err(
                                StatusCode::TOO_MANY_REQUESTS,
                                "playbook task capacity reached",
                            )
                        })?
                        .0,
                )
            } else {
                None
            };
            s.playbook_receipts
                .reserve(id, &auth, &host, fingerprint, false)?;
            if let Some(oldest) = oldest {
                runs.remove(&oldest);
            }
            runs.insert(
                id,
                PlaybookRunRecord {
                    fingerprint,
                    host: host.clone(),
                    owner: auth.principal,
                    name: body.playbook.clone(),
                    completion: Arc::new(PlaybookCompletion::default()),
                    finished: None,
                },
            );
            Ok(true)
        })()
    };
    match reservation {
        Err(error) => {
            drain.unregister().await;
            return Err(error);
        }
        Ok(false) => {
            drain.unregister().await;
            let finished = s
                .playbook_runs
                .lock()
                .await
                .get(&id)
                .is_some_and(|record| record.finished.is_some());
            return Ok(Json(
                serde_json::json!({"run_id":id,"finished":finished,"created":false}),
            ));
        }
        Ok(true) => {}
    }
    tokio::spawn(async move {
        let result = run_playbook_owned(State(s.clone()), Extension(auth), Json(body)).await;
        let outcome = match &result {
            Ok(Json(result)) if result.success => ReceiptState::Succeeded,
            _ => ReceiptState::Failed,
        };
        s.playbook_receipts.finish(id, outcome);
        if let Some(record) = s.playbook_runs.lock().await.get_mut(&id) {
            let _ = record.completion.result.set(match result {
                Ok(Json(result)) => serde_json::json!({"result":result}),
                Err((status, Json(error))) => {
                    serde_json::json!({"status":status.as_u16(),"error":error})
                }
            });
            record.finished = Some(Instant::now());
            record.completion.notify.notify_waiters();
        }
        drain.unregister().await;
    });
    Ok(Json(
        serde_json::json!({"run_id":id,"finished":false,"created":true}),
    ))
}

async fn playbook_list_runs(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Json<serde_json::Value> {
    let mut runs = s.playbook_runs.lock().await;
    runs.retain(|_, record| {
        record
            .finished
            .is_none_or(|at| at.elapsed() < std::time::Duration::from_secs(3600))
    });
    let entries:Vec<_>=runs.iter().filter(|(_,record)|(auth.scope.is_none()||record.owner==auth.principal)&&scope_allows_observe_host(&auth,&record.host)).map(|(id,record)|
        serde_json::json!({"run_id":id,"host":record.host,"playbook":record.name,"finished":record.finished.is_some()})).collect();
    Json(serde_json::json!({"runs":entries}))
}

async fn playbook_run_status(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    let (host, name, finished, result) = {
        let mut runs = s.playbook_runs.lock().await;
        runs.retain(|_, record| {
            record
                .finished
                .is_none_or(|at| at.elapsed() < std::time::Duration::from_secs(3600))
        });
        let record = runs
            .get(&id)
            .filter(|record| {
                (auth.scope.is_none() || record.owner == auth.principal)
                    && scope_allows_observe_host(&auth, &record.host)
            })
            .ok_or_else(|| {
                let receipt = s
                    .playbook_receipts
                    .lookup(id)
                    .ok()
                    .flatten()
                    .filter(|receipt| receipt.visible(&auth));
                let mut body = ErrorBody::coded(
                    "playbook_run_unavailable",
                    "playbook run expired or unavailable; do not replay",
                );
                if let Some(receipt) = receipt {
                    body.details = Some(Box::new(
                        serde_json::json!({"run_id":id,"previous_status":receipt.state}),
                    ));
                }
                (StatusCode::NOT_FOUND, Json(body))
            })?;
        (
            record.host.clone(),
            record.name.clone(),
            record.finished.is_some(),
            record.completion.result.get().cloned(),
        )
    };
    // Reuse the task-correlated execution audit for incremental progress; it
    // contains one entry for each completed step and any explicit refusal.
    let progress = list_audit_raw(&AuditFilter {
        host: Some(host.clone()),
        search: Some(id.to_string()),
        limit: 1000,
        ..Default::default()
    })
    .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(
        serde_json::json!({"run_id":id,"host":host,"playbook":name,"finished":finished,"progress":progress,"outcome":result}),
    ))
}

async fn dry_run_playbook_handler(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
    Path(name): Path<String>,
    body: Option<Json<PlaybookDryRunBody>>,
) -> Result<Json<PlaybookDryRun>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let body = body.map(|Json(b)| b).unwrap_or_default();
    if let Some(body_name) = body.playbook.as_deref() {
        if body_name != name {
            return Err(err(
                StatusCode::BAD_REQUEST,
                format!("path playbook '{name}' does not match body playbook '{body_name}'"),
            ));
        }
    }
    // Snapshot the stored definition once: the expected-definition check and
    // the template resolution must see the same authoritative copy. A 409
    // here means the preview would have shown commands from another version;
    // nothing is executed by a dry-run handler either way.
    let (_, playbook) = playbook_snapshot(
        &name,
        body.expected_playbook.as_ref(),
        "playbook definition changed since it was loaded; reload and preview again",
    )?;
    let params = body.params.unwrap_or_default();
    dry_run_playbook_definition(&playbook, &params)
        .map(Json)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

// ── Remote daemons ───────────────────────────────────────────────────────────

async fn list_daemons(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<Vec<agent2ssh::remote::DaemonInfo>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    list_daemons_core()
        .map(Json)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

// ── Daemon Diagnostics (F5-1) ───────────────────────────────────────────────

async fn diagnose_alias(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
    Path(alias): Path<String>,
) -> Result<Json<agent2ssh::remote::DaemonDiagnostic>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    diagnose_daemon(&alias)
        .await
        .map(Json)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

async fn diagnose_all(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<Vec<agent2ssh::remote::DaemonDiagnostic>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let remotes =
        agent2ssh::remote::load_remotes().map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    // Each diagnostic is a network round-trip; probe the remotes concurrently
    // (join_all preserves the remotes.toml ordering in the response).
    let results = futures_util::future::join_all(remotes.iter().map(|remote| {
        let alias = remote.alias.clone();
        let url = remote.url.clone();
        async move {
            match diagnose_daemon(&alias).await {
                Ok(diag) => diag,
                // Still include failed diagnostics for reporting
                Err(e) => agent2ssh::remote::DaemonDiagnostic {
                    alias,
                    url,
                    checks: vec![agent2ssh::remote::DiagnosticCheck {
                        name: "diagnostic".to_string(),
                        status: agent2ssh::remote::DiagnosticStatus::Error,
                        message: format!("Failed to run diagnostic: {}", e),
                        details: None,
                    }],
                    overall_status: agent2ssh::remote::DiagnosticStatus::Error,
                },
            }
        }
    }))
    .await;
    Ok(Json(results))
}

// ── Daemon Version Check (F5-2) ─────────────────────────────────────────────

async fn version_check_alias(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
    Path(alias): Path<String>,
) -> Result<Json<agent2ssh::remote::VersionCompatibility>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    check_daemon_version(&alias)
        .await
        .map(Json)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

// ── Team Config Export/Import ───────────────────────────────────────────────

async fn config_export(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<TeamConfigExport>, (StatusCode, Json<ErrorBody>)> {
    require_admin(&auth)?;
    export_team_config()
        .map(Json)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

async fn config_import(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(export): Json<TeamConfigExport>,
) -> Result<Json<ImportResult>, (StatusCode, Json<ErrorBody>)> {
    require_admin(&auth)?;
    import_team_config(&export)
        .map(Json)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

async fn config_import_preview(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
    Json(export): Json<TeamConfigExport>,
) -> Result<Json<ConfigDiffPreview>, (StatusCode, Json<ErrorBody>)> {
    preview_team_config_import(&export)
        .map(Json)
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))
}

// PA11 · Config snapshots
//
// Backed by the same local `backups/` store the desktop panel uses. A restore
// first captures a fresh "pre-restore" snapshot and returns its id so the
// caller can undo the restore itself. None of these routes requires WebDAV.

async fn config_snapshots_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<agent2ssh::webdav_sync::ConfigSnapshotInfo>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::webdav_sync::list_config_snapshots()
        .map(Json)
        .map_err(|error| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("failed to list config snapshots: {error}"),
            )
        })
}

#[derive(Deserialize)]
struct ConfigSnapshotCreateBody {
    #[serde(default)]
    label: Option<String>,
}

async fn config_snapshot_create(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ConfigSnapshotCreateBody>,
) -> Result<Json<agent2ssh::webdav_sync::ConfigSnapshotInfo>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let label = body
        .label
        .as_deref()
        .map(str::trim)
        .filter(|label| !label.is_empty())
        .unwrap_or("manual");
    agent2ssh::webdav_sync::create_named_snapshot(label)
        .map(Json)
        .map_err(|error| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                format!("failed to create config snapshot: {error}"),
            )
        })
}

fn validate_snapshot_id(id: &str) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    if id.is_empty() || id.contains(['/', '\\']) || id.contains("..") {
        return Err((
            StatusCode::BAD_REQUEST,
            Json(ErrorBody::coded(
                "invalid_snapshot_id",
                "invalid snapshot id",
            )),
        ));
    }
    Ok(())
}

fn snapshot_restore_error(error: anyhow::Error) -> (StatusCode, Json<ErrorBody>) {
    let text = format!("{error:#}");
    if text.contains("rollback failed") {
        return err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("restore failed and rollback failed: {text}"),
        );
    }
    let code = if text.contains("failed to read")
        || text.contains("failed to parse")
        || text.contains("snapshot manifest")
        || text.contains("snapshot contains")
        || text.contains("snapshot entry")
        || text.contains("non-regular")
        || text.contains("restore")
    {
        "invalid_snapshot"
    } else {
        "snapshot_restore_failed"
    };
    (
        StatusCode::BAD_REQUEST,
        Json(ErrorBody::coded(
            code,
            format!("failed to restore config snapshot: {text}"),
        )),
    )
}

async fn config_snapshot_restore(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    validate_snapshot_id(&id)?;
    let snapshot_dir = agent2ssh::store::config_dir()
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
        .join("backups")
        .join(&id);
    if !snapshot_dir.is_dir() {
        return Err((
            StatusCode::NOT_FOUND,
            Json(ErrorBody::coded(
                "snapshot_not_found",
                format!("config snapshot '{id}' does not exist"),
            )),
        ));
    }
    let result = agent2ssh::webdav_sync::restore_config_snapshot_with_rollback(&id)
        .map_err(snapshot_restore_error)?;
    Ok(Json(serde_json::json!({
        "restored": result.restored,
        "rollback_snapshot_id": result.rollback_snapshot.id,
        "rollback_snapshot": result.rollback_snapshot,
    })))
}

async fn config_snapshot_delete(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    validate_snapshot_id(&id)?;
    let dir = agent2ssh::store::config_dir()
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
        .join("backups")
        .join(&id);
    let existed = dir.is_dir();
    agent2ssh::webdav_sync::delete_config_snapshot(&id).map_err(|error| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("failed to delete config snapshot: {error}"),
        )
    })?;
    Ok(Json(serde_json::json!({ "deleted": existed })))
}

// PA12 · Config templates

async fn config_templates_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<agent2ssh::config_templates::ConfigTemplateInfo>>, (StatusCode, Json<ErrorBody>)>
{
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    Ok(Json(agent2ssh::config_templates::template_infos()))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ConfigTemplateApplyBody {
    #[serde(alias = "template_id")]
    template_id: String,
}

async fn config_templates_apply(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ConfigTemplateApplyBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let template = agent2ssh::config_templates::find_template(body.template_id.trim())
        .map_err(|error| err(StatusCode::BAD_REQUEST, error))?;
    let files = agent2ssh::config_templates::template_files(&template);
    let applied_names: Vec<&str> = files.iter().map(|(name, _)| name.as_str()).collect();
    let rollback = agent2ssh::webdav_sync::apply_config_template(&files).map_err(|error| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("failed to apply config template: {error}"),
        )
    })?;
    Ok(Json(serde_json::json!({
        "template_id": template.id,
        "applied_files": applied_names,
        "rollback_snapshot_id": rollback.id,
        "rollback_snapshot": rollback,
    })))
}

async fn proxy_exec(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(alias): Path<String>,
    Json(mut req): Json<ExecRequest>,
) -> Result<Json<ExecResult>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let source = source_or_env_for_request(req.source.clone(), "daemon_proxy")?;
    req.source = Some(source.clone());

    // If alias is "localhost", execute locally
    if alias == "localhost" {
        let pf = preflight_guarded_request(
            &s,
            ExecutionClass::Exec,
            &auth,
            &req.host,
            host_tags(&req.host),
            source.clone(),
            &req.command,
            None,
            req.force,
            req.reason.clone(),
            req.change_id.clone(),
        )
        .await?;
        if pf.approved && pf.risk == RiskLevel::High {
            req.force = true;
        }
        return exec_ssh_core(req)
            .await
            .map(Json)
            .map_err(|e| err(StatusCode::BAD_REQUEST, e));
    }

    // Look up remote daemon
    let (url, remote_token, scope) =
        get_daemon_with_scope(&alias).map_err(|e| err(StatusCode::NOT_FOUND, e))?;
    let local_tags = host_tags(&req.host);
    let targets = vec![(req.host.clone(), local_tags.clone())];
    reject_if_gate_paused(&source, &req.host, &req.command)?;
    reject_if_rate_limited(&s, &source, &targets, &req.command).await?;
    check_daemon_scope(&auth.scope, &req.host, &local_tags, &req.command)
        .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    let token = remote_token.ok_or_else(|| {
        err(
            StatusCode::UNAUTHORIZED,
            format!("no token configured for daemon '{}'", alias),
        )
    })?;
    let remote_tags = agent2ssh::remote::tags_for_remote_scope_check_visible(
        &scope,
        &url,
        &token,
        &req.host,
        local_tags,
        |host| {
            auth.scope.as_ref().is_none_or(|scope| {
                daemon_scope_allows_host(scope, &host.name, &host_tags(&host.name))
            })
        },
    )
    .await
    .map_err(|error| {
        if let Some(missing) =
            error.downcast_ref::<agent2ssh::host_suggestions::RemoteUnknownHost>()
        {
            let mut body = ErrorBody::coded("host_not_found", &error);
            body.details = Some(Box::new(
                serde_json::json!({"host_suggestions": missing.suggestions}),
            ));
            (StatusCode::BAD_REQUEST, Json(body))
        } else {
            err(StatusCode::BAD_GATEWAY, error)
        }
    })?;
    check_daemon_scope(&scope, &req.host, &remote_tags, &req.command)
        .map_err(|e| err(StatusCode::FORBIDDEN, e))?;

    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(
            req.timeout_secs.unwrap_or(60) + 10,
        ))
        .build()
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;

    let resp = client
        .post(format!("{}/exec", url.trim_end_matches('/')))
        .bearer_auth(&token)
        .json(&req)
        .send()
        .await
        .map_err(|e| err(StatusCode::BAD_GATEWAY, format!("remote exec failed: {e}")))?;

    if !resp.status().is_success() {
        let status = resp.status();
        let body = resp.text().await.unwrap_or_default();
        let decoded = serde_json::from_str::<serde_json::Value>(&body).unwrap_or_default();
        let message = decoded["error"].as_str().unwrap_or(&body);
        if decoded["timed_out"] != true
            && agent2ssh::host_suggestions::is_host_not_found(decoded["code"].as_str(), message)
        {
            let mut error = ErrorBody::coded(
                "host_not_found",
                format!("unknown host profile: {}", req.host),
            );
            if let Some(hints) = agent2ssh::host_suggestions::remote_suggestions(
                &client,
                &url,
                &token,
                &req.host,
                |host| {
                    scope
                        .as_ref()
                        .is_none_or(|scope| daemon_scope_allows_host(scope, &host.name, &host.tags))
                        && auth.scope.as_ref().is_none_or(|scope| {
                            daemon_scope_allows_host(scope, &host.name, &host_tags(&host.name))
                        })
                },
            )
            .await
            {
                error.details = Some(Box::new(serde_json::json!({"host_suggestions":hints})));
            }
            return Err((status, Json(error)));
        }
        return Err(err(
            StatusCode::from_u16(status.as_u16()).unwrap_or(StatusCode::BAD_GATEWAY),
            body,
        ));
    }

    let result: ExecResult = resp.json().await.map_err(|e| {
        err(
            StatusCode::BAD_GATEWAY,
            format!("invalid response from remote: {e}"),
        )
    })?;
    Ok(Json(result))
}

// ── Daemons Unified View (F5-4) ─────────────────────────────────────────────

async fn daemons_view(
    State(_s): State<AppState>,
    Extension(_auth): Extension<AuthContext>,
) -> Result<Json<agent2ssh::remote::DaemonUnifiedView>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    get_daemons_unified_view()
        .await
        .map(Json)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

// ── Metrics Trend (F6-3) ────────────────────────────────────────────────────

#[derive(Deserialize)]
struct TrendQuery {
    period: Option<String>,
}

async fn metrics_trend(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Query(q): Query<TrendQuery>,
) -> Result<Json<MetricsTrend>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let period = match q.period.as_deref().unwrap_or("24h") {
        "24h" | "last24h" => TrendPeriod::Last24h,
        "7d" | "last7d" => TrendPeriod::Last7d,
        "30d" | "last30d" => TrendPeriod::Last30d,
        "all" => TrendPeriod::All,
        other => {
            return Err(err(
                StatusCode::BAD_REQUEST,
                format!("unknown period '{}'. Use: 24h, 7d, 30d, or all", other),
            ))
        }
    };
    compute_metrics_trend(period)
        .map(Json)
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
}

// ── Event Stream SSE (F6-4) ─────────────────────────────────────────────────

async fn events_stream(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<
    Sse<impl futures_util::Stream<Item = Result<Event, std::convert::Infallible>>>,
    (StatusCode, Json<ErrorBody>),
> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let _ = append_diagnostic_log(
        "info",
        "daemon",
        "event stream client connected",
        Some(serde_json::json!({ "endpoint": "/events/stream" })),
    );

    let connected = Agent2SSHEvent {
        id: Uuid::new_v4().to_string(),
        event_type: EventType::StreamConnected,
        timestamp: Utc::now(),
        data: serde_json::json!({
            "message": "event stream connected",
            "source": "daemon"
        }),
    };
    let initial = futures_util::stream::once(async move {
        let data = serde_json::to_string(&connected).unwrap_or_default();
        Ok(Event::default().event("agent2ssh").data(data))
    });

    let rx = subscribe_events();
    let rx = std::sync::Arc::new(tokio::sync::Mutex::new(rx));
    let live = futures_util::stream::unfold(rx, move |rx| async move {
        let mut guard = rx.lock().await;
        match guard.recv().await {
            Ok(evt) => {
                let data = serde_json::to_string(&evt).unwrap_or_default();
                drop(guard);
                Some((Ok(Event::default().event("agent2ssh").data(data)), rx))
            }
            // A lagged receiver missed `n` events, but the stream is still
            // healthy. Ending it here would silently drop the SSE connection
            // under bursty event volume; report the gap and keep streaming.
            Err(tokio::sync::broadcast::error::RecvError::Lagged(n)) => {
                drop(guard);
                let notice = serde_json::json!({
                    "event_type": "event_bus_lagged",
                    "skipped": n,
                    "message": format!("{n} events were skipped (subscriber lagged)"),
                });
                let data = serde_json::to_string(&notice).unwrap_or_default();
                Some((Ok(Event::default().event("agent2ssh").data(data)), rx))
            }
            Err(_) => None,
        }
    });
    // Hyper waits for active response bodies during graceful shutdown. End the
    // SSE body on the same cancellation signal used by WebSocket handlers.
    let shutdown = s.shutdown.clone();
    let stream = initial.chain(live).take_until(async move {
        shutdown.cancelled().await;
    });

    Ok(Sse::new(stream).keep_alive(KeepAlive::default()))
}

// ── SSH config sync (F2-4) ───────────────────────────────────────────────────

async fn ssh_sync_diff(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let diff = agent2ssh::compare_ssh_configs(None).map_err(|e| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("ssh sync diff failed: {e}"),
        )
    })?;
    Ok(Json(serde_json::to_value(diff).unwrap_or_default()))
}

async fn ssh_sync_export_handler(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let (path, count) = agent2ssh::export_to_ssh_config(None, None).map_err(|e| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("ssh sync export failed: {e}"),
        )
    })?;
    Ok(Json(
        serde_json::json!({ "path": path, "hosts_exported": count }),
    ))
}

type CredentialError = (StatusCode, Json<ErrorBody>);

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChangePasswordBody {
    new_password: String,
}

async fn post_change_password(
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ChangePasswordBody>,
) -> Result<Json<agent2ssh::secrets::StoreStatus>, CredentialError> {
    use agent2ssh::secrets::{self, UnlockConflict};

    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let password = zeroize::Zeroizing::new(body.new_password);
    if password.is_empty() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "master password must not be empty",
        ));
    }
    run_management(move || {
        secrets::change_master_password(&password).map_err(|error| {
            if let Some(conflict) = error.downcast_ref::<UnlockConflict>() {
                return err(StatusCode::CONFLICT, conflict);
            }
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "master password change could not be completed",
            )
        })?;
        record_credential_management("credential store master password changed", None);
        Ok(Json(secrets::store_status()))
    })
    .await
}

async fn get_secrets_status(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<agent2ssh::secrets::StoreStatus>, CredentialError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    run_management(|| {
        if !agent2ssh::secrets::store_status().unlocked && agent2ssh::secrets::try_auto_unlock() {
            agent2ssh::store::refresh_resolved_credentials();
        }
        Ok(Json(agent2ssh::secrets::store_status()))
    })
    .await
}

#[derive(serde::Deserialize)]
struct UnlockSecretsRequest {
    intent: agent2ssh::secrets::UnlockIntent,
    password: String,
}

#[derive(Serialize)]
struct UnlockSecretsResponse {
    #[serde(flatten)]
    status: agent2ssh::secrets::StoreStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    migration_warning: Option<&'static str>,
}

async fn post_secrets_unlock(
    Extension(auth): Extension<AuthContext>,
    Json(req): Json<UnlockSecretsRequest>,
) -> Result<Json<UnlockSecretsResponse>, CredentialError> {
    use agent2ssh::secrets::{self, UnlockConflict};

    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let password = zeroize::Zeroizing::new(req.password);
    if password.is_empty() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "master password must not be empty",
        ));
    }
    let intent = req.intent;
    tokio::task::spawn_blocking(move || {
        secrets::unlock_with_intent(&password, intent).map_err(|error| {
            if let Some(conflict) = error.downcast_ref::<UnlockConflict>() {
                return err(StatusCode::CONFLICT, conflict.to_string());
            }
            err(
                StatusCode::BAD_REQUEST,
                "credential store could not be opened with the supplied master password",
            )
        })?;
        drop(password);
        agent2ssh::store::refresh_resolved_credentials();
        let migration_warning = agent2ssh::migrate_plaintext_secrets().err().map(|_| {
            "credential store unlocked, but migration of existing plaintext credentials failed"
        });
        Ok(Json(UnlockSecretsResponse {
            status: secrets::store_status(),
            migration_warning,
        }))
    })
    .await
    .map_err(|_| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "credential worker did not finish",
        )
    })?
}

// ── T2-16: Prompt waiter endpoints ───────────────────────────────────────────

/// T2-16: List all pending 2FA/OTP prompts that are waiting for external responses.
async fn get_pending_prompts(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let prompts: Vec<serde_json::Value> = s.prompt_waiter.pending_snapshot()
        .into_iter()
        .map(|(nonce, prompt_text)| serde_json::json!({ "nonce": nonce, "prompt_text": prompt_text }))
        .collect();
    Ok(Json(serde_json::json!({
        "pending": prompts,
        "count": prompts.len(),
    })))
}

/// T2-16: Respond to a pending 2FA/OTP prompt by nonce.
#[derive(serde::Deserialize)]
struct RespondPromptRequest {
    nonce: String,
    answer: String,
}

async fn post_respond_prompt(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(req): Json<RespondPromptRequest>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    s.prompt_waiter
        .respond_blocking(&req.nonce, req.answer)
        .map_err(|e| {
            err(
                StatusCode::NOT_FOUND,
                format!("failed to respond to prompt: {e}"),
            )
        })?;
    Ok(Json(serde_json::json!({
        "status": "responded",
        "nonce": req.nonce,
    })))
}

// ── WebSocket interactive terminal ───────────────────────────────────────────

#[derive(serde::Deserialize)]
struct TerminalParams {
    host: String,
}

const MAX_TERMINAL_BROADCAST_TARGETS: usize = 32;

#[derive(Clone, serde::Deserialize)]
struct TerminalBroadcastTargetRequest {
    terminal_id: String,
    host: String,
}

#[derive(serde::Deserialize)]
struct TerminalBroadcastRequest {
    targets: Vec<TerminalBroadcastTargetRequest>,
    command: String,
    #[serde(default)]
    force: bool,
    #[serde(default = "default_true")]
    all_or_nothing: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Clone, serde::Serialize)]
struct TerminalBroadcastTargetResult {
    // From the registered endpoint, never from a caller-provided host alias.
    #[serde(skip)]
    local: Option<LocalTerminalSession>,
    terminal_id: String,
    host: String,
    risk_level: RiskLevel,
    requires_approval: bool,
    matched_policy: Option<String>,
    authorized: bool,
    approval_granted: bool,
    sent: bool,
    error: Option<String>,
}

#[derive(serde::Serialize)]
struct TerminalBroadcastResponse {
    broadcast_id: String,
    enqueued_any: bool,
    all_or_nothing: bool,
    targets: Vec<TerminalBroadcastTargetResult>,
}

fn validate_terminal_broadcast_request(
    request: &TerminalBroadcastRequest,
) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    ensure_command_length(&request.command)?;
    if request.command.trim().is_empty() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "broadcast command cannot be empty",
        ));
    }
    if request
        .command
        .chars()
        .any(|character| character.is_control())
    {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "broadcast command cannot contain newlines or control characters",
        ));
    }
    if request.targets.len() < 2 {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "terminal broadcast requires at least two targets",
        ));
    }
    if request.targets.len() > MAX_TERMINAL_BROADCAST_TARGETS {
        return Err(err(
            StatusCode::BAD_REQUEST,
            format!("terminal broadcast supports at most {MAX_TERMINAL_BROADCAST_TARGETS} targets"),
        ));
    }
    let mut ids = HashSet::new();
    if request
        .targets
        .iter()
        .any(|target| !ids.insert(target.terminal_id.as_str()))
    {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "terminal broadcast targets must be unique",
        ));
    }
    Ok(())
}

async fn terminal_broadcast_preview_results(
    state: &AppState,
    auth: &AuthContext,
    request: &TerminalBroadcastRequest,
) -> Vec<TerminalBroadcastTargetResult> {
    let registry = state.terminal_inputs.lock().await;
    let endpoints = request
        .targets
        .iter()
        .map(|target| {
            Uuid::parse_str(&target.terminal_id)
                .ok()
                .and_then(|id| registry.get(&id).cloned())
        })
        .collect::<Vec<_>>();
    drop(registry);

    let gate = load_execution_gate().ok();
    let source = "daemon_terminal_broadcast";
    let mut results = Vec::with_capacity(request.targets.len());
    for (target, endpoint) in request.targets.iter().zip(endpoints) {
        let mut result = TerminalBroadcastTargetResult {
            local: endpoint.as_ref().and_then(|e| e.local.clone()),
            terminal_id: target.terminal_id.clone(),
            host: target.host.clone(),
            risk_level: RiskLevel::Blocked,
            requires_approval: false,
            matched_policy: None,
            authorized: false,
            approval_granted: false,
            sent: false,
            error: None,
        };
        let Some(endpoint) = endpoint else {
            result.error = Some("terminal is not connected".to_string());
            results.push(result);
            continue;
        };
        if endpoint.principal != auth.principal {
            result.error = Some("terminal belongs to a different authenticated client".to_string());
            results.push(result);
            continue;
        }
        if endpoint.host != target.host {
            result.error =
                Some("terminal host does not match the registered connection".to_string());
            results.push(result);
            continue;
        }
        if let Err(error) = check_daemon_scope(
            &auth.scope,
            &endpoint.host,
            &endpoint.tags,
            &request.command,
        ) {
            result.error = Some(error);
            results.push(result);
            continue;
        }
        if gate
            .as_ref()
            .is_some_and(|status| gate_blocks_source(status, source))
        {
            result.error = Some("execution gate paused".to_string());
            results.push(result);
            continue;
        }
        let risk = apply_risk_override(
            effective_command_risk(&request.command).await,
            if endpoint.local.is_some() {
                None
            } else {
                host_risk_override(&endpoint.host)
            },
        );
        result.risk_level = risk;
        if risk == RiskLevel::Blocked
            && !agent2ssh::execution_control::can_review_blocked_command(
                &request.command,
                if endpoint.local.is_some() {
                    None
                } else {
                    host_risk_override(&endpoint.host)
                },
            )
            .await
        {
            result.error = Some("command blocked by risk policy".to_string());
            results.push(result);
            continue;
        }
        match check_approval_required(&endpoint.host, &endpoint.tags, &request.command, risk) {
            Ok(policy) => {
                result.matched_policy = policy.as_ref().map(|item| item.name.clone());
                result.requires_approval =
                    policy.is_some() || matches!(risk, RiskLevel::High | RiskLevel::Blocked);
                result.authorized = true;
            }
            Err(error) => result.error = Some(error.to_string()),
        }
        results.push(result);
    }
    results
}

async fn terminal_broadcast_preview(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(request): Json<TerminalBroadcastRequest>,
) -> Result<Json<TerminalBroadcastResponse>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    validate_terminal_broadcast_request(&request)?;
    let targets = terminal_broadcast_preview_results(&state, &auth, &request).await;
    Ok(Json(TerminalBroadcastResponse {
        broadcast_id: Uuid::new_v4().to_string(),
        enqueued_any: false,
        all_or_nothing: request.all_or_nothing,
        targets,
    }))
}

async fn terminal_broadcast_run(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(request): Json<TerminalBroadcastRequest>,
) -> Result<Json<TerminalBroadcastResponse>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    validate_terminal_broadcast_request(&request)?;
    let broadcast_id = Uuid::new_v4().to_string();
    let source = "daemon_terminal_broadcast";
    let mut results = terminal_broadcast_preview_results(&state, &auth, &request).await;
    let has_preflight_failure = results.iter().any(|result| !result.authorized);
    if request.all_or_nothing && has_preflight_failure {
        for result in &results {
            append_operation_audit(
                source,
                &result.host,
                &format!("terminal broadcast {broadcast_id} {}", request.command),
                result.risk_level,
                None,
                0,
                Some(
                    result
                        .error
                        .as_deref()
                        .unwrap_or("broadcast cancelled by all-or-nothing preflight"),
                ),
            );
        }
        return Ok(Json(TerminalBroadcastResponse {
            broadcast_id,
            enqueued_any: false,
            all_or_nothing: true,
            targets: results,
        }));
    }

    let eligible_indexes = results
        .iter()
        .enumerate()
        .filter_map(|(index, result)| result.authorized.then_some(index))
        .collect::<Vec<_>>();
    let rate_targets = eligible_indexes
        .iter()
        .map(|index| {
            let target = &results[*index];
            (
                target.host.clone(),
                if target.local.is_some() {
                    vec![]
                } else {
                    host_tags(&target.host)
                },
            )
        })
        .collect::<Vec<_>>();
    if let Err((_, Json(error))) =
        reject_if_rate_limited(&state, source, &rate_targets, &request.command).await
    {
        for index in eligible_indexes {
            results[index].authorized = false;
            results[index].error = Some(error.error.clone());
        }
        return Ok(Json(TerminalBroadcastResponse {
            broadcast_id,
            enqueued_any: false,
            all_or_nothing: request.all_or_nothing,
            targets: results,
        }));
    }

    for index in &eligible_indexes {
        let host = results[*index].host.clone();
        let local = results[*index].local.clone();
        let tags = if local.is_some() {
            vec![]
        } else {
            host_tags(&host)
        };
        match authorize_command_inner(
            &auth.scope,
            source,
            &host,
            &tags,
            None,
            &request.command,
            request.force,
            None,
            None,
            local
                .map(AuthorizationUse::LocalTerminal)
                .unwrap_or_else(|| AuthorizationUse::TerminalFrame(Default::default())),
        )
        .await
        {
            Ok(authorization) => {
                results[*index].risk_level = authorization.risk;
                results[*index].approval_granted = authorization.approved;
            }
            Err((_, Json(error))) => {
                results[*index].authorized = false;
                results[*index].error = Some(error.error);
            }
        }
    }

    if request.all_or_nothing && results.iter().any(|result| !result.authorized) {
        for result in &mut results {
            if result.authorized {
                result.error =
                    Some("broadcast cancelled because another target was denied".to_string());
            }
            append_operation_audit(
                source,
                &result.host,
                &format!("terminal broadcast {broadcast_id} {}", request.command),
                result.risk_level,
                None,
                0,
                result.error.as_deref(),
            );
        }
        return Ok(Json(TerminalBroadcastResponse {
            broadcast_id,
            enqueued_any: false,
            all_or_nothing: true,
            targets: results,
        }));
    }

    let registry = state.terminal_inputs.lock().await;
    let senders = request
        .targets
        .iter()
        .map(|target| {
            Uuid::parse_str(&target.terminal_id)
                .ok()
                .and_then(|id| registry.get(&id))
                // Revalidate ownership and host after approvals finish. This
                // closes the authorization-to-enqueue window if a terminal
                // disconnects or its registry entry changes while approval is
                // pending.
                .filter(|endpoint| {
                    endpoint.principal == auth.principal && endpoint.host == target.host
                })
                .map(|endpoint| endpoint.input.clone())
        })
        .collect::<Vec<_>>();
    drop(registry);
    let input = format!("{}\r", request.command).into_bytes();
    for (index, sender) in senders.into_iter().enumerate() {
        if !results[index].authorized {
            continue;
        }
        match sender {
            Some(sender) if sender.send(input.clone()).await.is_ok() => {
                results[index].sent = true;
                append_operation_audit(
                    source,
                    &results[index].host,
                    &format!("terminal broadcast {broadcast_id} {}", request.command),
                    results[index].risk_level,
                    None,
                    0,
                    None,
                );
            }
            _ => {
                results[index].error = Some("terminal disconnected before delivery".to_string());
                append_operation_audit(
                    source,
                    &results[index].host,
                    &format!("terminal broadcast {broadcast_id} {}", request.command),
                    results[index].risk_level,
                    None,
                    0,
                    results[index].error.as_deref(),
                );
            }
        }
    }
    let enqueued_any = results.iter().any(|result| result.sent);
    Ok(Json(TerminalBroadcastResponse {
        broadcast_id,
        enqueued_any,
        all_or_nothing: request.all_or_nothing,
        targets: results,
    }))
}

#[derive(serde::Deserialize)]
struct RecordingDeleteParams {
    confirm: Option<String>,
}

/// Scoped tokens are limited to host-bound operations. Global control-plane
/// mutations and sensitive local capabilities must use the unrestricted admin
/// token, even though the authentication middleware accepts both token types.
fn require_admin(auth: &AuthContext) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    if auth.scope.is_some() {
        return Err(err(
            StatusCode::FORBIDDEN,
            "this endpoint requires the unrestricted admin token",
        ));
    }
    Ok(())
}

fn require_recording_admin(auth: &AuthContext) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    if auth.scope.is_some() {
        return Err(err(
            StatusCode::FORBIDDEN,
            "terminal recordings require the unrestricted admin token",
        ));
    }
    Ok(())
}

async fn recordings_config_get(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<agent2ssh::RecordingConfig>, (StatusCode, Json<ErrorBody>)> {
    require_recording_admin(&auth)?;
    Ok(Json(agent2ssh::load_recording_config()))
}

async fn recordings_config_put(
    Extension(auth): Extension<AuthContext>,
    Json(config): Json<agent2ssh::RecordingConfig>,
) -> Result<Json<agent2ssh::RecordingConfig>, (StatusCode, Json<ErrorBody>)> {
    require_recording_admin(&auth)?;
    agent2ssh::save_recording_config(&config)
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?;
    Ok(Json(config))
}

async fn recordings_list(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<agent2ssh::RecordingInfo>>, (StatusCode, Json<ErrorBody>)> {
    require_recording_admin(&auth)?;
    agent2ssh::list_recordings()
        .map(Json)
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))
}

async fn recordings_read(
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<agent2ssh::RecordingContent>, (StatusCode, Json<ErrorBody>)> {
    require_recording_admin(&auth)?;
    agent2ssh::read_recording(&id)
        .map(Json)
        .map_err(|error| err(StatusCode::NOT_FOUND, error))
}

async fn recordings_delete(
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    Query(params): Query<RecordingDeleteParams>,
) -> Result<Json<agent2ssh::RecordingInfo>, (StatusCode, Json<ErrorBody>)> {
    require_recording_admin(&auth)?;
    let confirmed = params.confirm.as_deref() == Some("delete");
    let info = agent2ssh::delete_recording(&id, confirmed)
        .map_err(|error| err(StatusCode::BAD_REQUEST, error))?;
    append_operation_audit(
        "daemon_recording",
        &info.host,
        &format!("delete terminal recording {}", info.id),
        RiskLevel::Low,
        Some(0),
        0,
        Some("explicit confirm=delete terminal recording deletion"),
    );
    Ok(Json(info))
}

#[derive(serde::Deserialize)]
struct TerminalControlMessage {
    #[serde(rename = "type")]
    message_type: String,
    cols: Option<u16>,
    rows: Option<u16>,
}

fn terminal_resize_from_message(text: &str) -> Option<(u32, u32)> {
    let msg: TerminalControlMessage = serde_json::from_str(text).ok()?;
    if msg.message_type != "resize" {
        return None;
    }
    let cols = msg.cols?;
    let rows = msg.rows?;
    if cols == 0 || rows == 0 {
        return None;
    }
    Some((u32::from(cols), u32::from(rows)))
}

/// Origins the daemon answers cross-origin requests for: the Tauri webview
/// (`tauri://localhost`, `http(s)://tauri.localhost`) and loopback dev servers.
fn is_trusted_cors_origin(origin: &str) -> bool {
    if matches!(
        origin,
        "tauri://localhost" | "http://tauri.localhost" | "https://tauri.localhost"
    ) {
        return true;
    }
    let Some(rest) = origin
        .strip_prefix("http://")
        .or_else(|| origin.strip_prefix("https://"))
    else {
        return false;
    };
    let host = rest.split(':').next().unwrap_or(rest);
    let port_ok = match rest.split_once(':') {
        None => true,
        Some((_, port)) => !port.is_empty() && port.chars().all(|c| c.is_ascii_digit()),
    };
    port_ok && matches!(host, "localhost" | "127.0.0.1")
}

const TERMINAL_ROUTE_HEADER: &str = "x-agent2ssh-terminal-route";

fn terminal_target(
    name: &str,
    headers: &axum::http::HeaderMap,
) -> Result<
    (agent2ssh::HostProfile, Option<agent2ssh::types::AppConfig>),
    (StatusCode, Json<ErrorBody>),
> {
    use base64::{engine::general_purpose::STANDARD, Engine as _};
    let Some(header) = headers.get(TERMINAL_ROUTE_HEADER) else {
        return agent2ssh::session::resolve_host(name)
            .map(|host| (host, None))
            .map_err(|e| err(StatusCode::BAD_REQUEST, e));
    };
    let expected = STANDARD
        .decode(header.as_bytes())
        .ok()
        .and_then(|data| {
            serde_json::from_slice::<agent2ssh::route_binding::ExpectedRoute>(&data).ok()
        })
        .ok_or_else(|| err(StatusCode::BAD_REQUEST, "Invalid terminal route"))?;
    let config = load_config().map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    let changed = || {
        (
            StatusCode::CONFLICT,
            Json(ErrorBody::coded(
                "route_changed",
                "Terminal route changed; no connection opened",
            )),
        )
    };
    agent2ssh::route_binding::validate_routes(&config, &[name.to_owned()], &[expected])
        .map_err(|_| changed())?;
    let host = config
        .hosts
        .iter()
        .find(|h| h.name == name)
        .cloned()
        .ok_or_else(changed)?;
    Ok((host, Some(config)))
}

/// Attach an interactive shell to a host over a WebSocket. Unlike the buffered
/// REST session API, this streams raw bytes in both directions in real time
/// (ANSI, control chars, TUI programs). Browser WebSocket handshakes use the
/// middleware's `?token=` support because they cannot set Authorization headers.
async fn terminal_attach(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Query(params): Query<TerminalParams>,
    headers: axum::http::HeaderMap,
    ws: WebSocketUpgrade,
) -> impl IntoResponse {
    let tags = host_tags(&params.host);
    if let Err(e) = check_daemon_scope(&auth.scope, &params.host, &tags, "terminal") {
        return e.into_response();
    }
    let source = source_from_env("daemon_terminal");
    if let Err(e) = reject_if_gate_paused(&source, &params.host, "terminal") {
        return e.into_response();
    }
    // Recovered panes must not follow a retargeted alias between the GUI's
    // last read and the WebSocket upgrade. Reuse the same snapshot for jumps.
    let (host, snapshot) = match terminal_target(&params.host, &headers) {
        Ok(pair) => pair,
        Err(e) => return e.into_response(),
    };
    let terminal_id = match register_limited_session_for_command(
        &s,
        Some(&auth),
        &source,
        &params.host,
        &tags,
        "terminal_open",
    )
    .await
    {
        Ok(id) => id,
        Err(e) => return e.into_response(),
    };
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let failed_state = s.clone();
    ws.on_failed_upgrade(move |_| {
        tokio::spawn(async move {
            failed_state
                .limiter
                .lock()
                .await
                .unregister_session(&terminal_id);
        });
    })
    .on_upgrade(move |socket| {
        handle_terminal(
            socket,
            host.name.clone(),
            TerminalBackend::Ssh(Box::new(host), snapshot),
            auth,
            tags,
            source,
            s,
            terminal_id,
            terminal_input::cancel_line_requested(&headers),
        )
    })
}

#[cfg(unix)]
use remote_workflow::container_pty::attach as container_terminal_attach;
#[cfg(not(unix))]
async fn container_terminal_attach() -> (StatusCode, Json<ErrorBody>) {
    err(
        StatusCode::NOT_IMPLEMENTED,
        "This service has no interactive container PTY",
    )
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LocalTerminalParams {
    host: String,
}

async fn local_terminal_attach(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    query: Result<Query<LocalTerminalParams>, axum::extract::rejection::QueryRejection>,
    headers: axum::http::HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<axum::response::Response, (StatusCode, Json<ErrorBody>)> {
    remote_workflow::service_management::require_bound_admin(&auth, &headers)?;
    let Query(params) = query.map_err(|_| {
        err(
            StatusCode::BAD_REQUEST,
            "Expected exactly one local terminal host",
        )
    })?;
    let named = params.host != agent2ssh::types::LOCAL_TARGET_ID;
    if !is_local_host(&params.host)
        || (named && !cfg!(any(target_os = "macos", windows)))
        || headers.contains_key(TERMINAL_ROUTE_HEADER)
        || headers.contains_key(remote_workflow::CONTAINER_HEADER)
    {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Expected a supported local terminal without a remote route",
        ));
    }
    check_daemon_scope(&auth.scope, &params.host, &[], "terminal")
        .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    if let Err(problem) = local_pty::availability() {
        return Err(err(StatusCode::NOT_IMPLEMENTED, problem));
    }
    let source = source_from_env("daemon_local_terminal");
    reject_if_gate_paused(&source, &params.host, "terminal")?;
    let host = params.host.clone();
    let explicit_directory = headers.contains_key("x-agent2ssh-local-directory");
    if explicit_directory && !cfg!(target_os = "macos") {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Local launch directory not supported",
        ));
    }
    let cancel_line = terminal_input::cancel_line_requested(&headers);
    let plan = tokio::task::spawn_blocking(move || {
        let plan = local_pty::Plan::resolve(&host);
        #[cfg(target_os = "macos")]
        let plan = plan.and_then(|plan| plan.with_start_directory(&headers));
        plan
    })
    .await
    .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?
    .map_err(|e| {
        append_operation_audit(
            &source,
            &params.host,
            "terminal_open",
            RiskLevel::Low,
            None,
            0,
            Some(&e.to_string()),
        );
        let status = if named || explicit_directory {
            StatusCode::BAD_REQUEST
        } else {
            StatusCode::SERVICE_UNAVAILABLE
        };
        err(status, e)
    })?;
    reject_if_gate_paused(&source, &params.host, "terminal")?;
    let id = register_limited_session_for_command(
        &state,
        Some(&auth),
        &source,
        &params.host,
        &[],
        "terminal_open",
    )
    .await?;
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let failed = state.clone();
    let failure_source = source.clone();
    let failure_host = params.host.clone();
    Ok(ws
        .on_failed_upgrade(move |failure: axum::Error| {
            tokio::spawn(async move {
                failed.limiter.lock().await.unregister_session(&id);
                agent2ssh::store::append_terminal_open_audit(
                    &failure_source,
                    &failure_host,
                    id,
                    Some(&failure.to_string()),
                );
            });
        })
        .on_upgrade(move |socket| {
            handle_terminal(
                socket,
                params.host,
                TerminalBackend::Local(plan),
                auth,
                vec![],
                source,
                state,
                id,
                cancel_line,
            )
        }))
}

enum TerminalBackend {
    Ssh(
        Box<agent2ssh::HostProfile>,
        Option<agent2ssh::types::AppConfig>,
    ),
    Local(local_pty::Plan),
    #[cfg(unix)]
    Container(agent2ssh::container_discovery::ContainerDiscoveryTarget),
}

async fn handle_terminal(
    socket: axum::extract::ws::WebSocket,
    host_name: String,
    backend: TerminalBackend,
    auth: AuthContext,
    tags: Vec<String>,
    source: String,
    state: AppState,
    terminal_id: Uuid,
    cancel_line: bool,
) {
    use agent2ssh::embedded_ssh::{spawn_terminal_bound, TerminalCommand, TerminalEvent};
    use axum::extract::ws::Message;
    use futures_util::{SinkExt, StreamExt};
    let (attachment_tx, mut attachment_rx) = tokio::sync::oneshot::channel();
    let mut ssh_attachment = None;
    let mut shell = None;
    #[cfg(target_os = "macos")]
    let mut start_directory = None;
    let (terminal_tx, terminal_rx) = match backend {
        TerminalBackend::Ssh(host, snapshot) => {
            ssh_attachment = agent2ssh::connection::connection_identity(&host)
                .ok()
                .map(|route| (host.clone().redacted_for_transport(), route));
            spawn_terminal_bound(*host, 80, 24, Some(attachment_tx), snapshot)
        }
        TerminalBackend::Local(plan) => {
            #[cfg(target_os = "macos")]
            {
                start_directory = plan.start_directory().to_str().map(str::to_owned);
            }
            shell = Some(plan.shell());
            plan.spawn()
        }
        #[cfg(unix)]
        TerminalBackend::Container(target) => {
            remote_workflow::container_pty::spawn(target, host_name.clone())
        }
    };
    let recording_enabled = agent2ssh::load_recording_config().enabled;
    let start_recorder = || {
        if !recording_enabled {
            return None;
        }
        match agent2ssh::Recorder::for_terminal(&host_name, shell.as_deref(), 80, 24) {
            Ok(recorder) => Some(recorder),
            Err(error) => {
                let _ = append_diagnostic_log(
                    "error",
                    "daemon_recording",
                    "failed to start terminal recording",
                    Some(serde_json::json!({
                        "terminal_id": terminal_id,
                        "host": host_name,
                        "error": error.to_string(),
                    })),
                );
                None
            }
        }
    };
    // A local launch can fail after the upgrade. Wait for the PTY to
    // exist before creating a file that would appear in the player.
    let mut recorder = if shell.is_none() {
        start_recorder()
    } else {
        None
    };
    let (event_tx, mut event_rx) = tokio::sync::mpsc::channel::<TerminalEvent>(128);
    let event_task = tokio::task::spawn_blocking(move || loop {
        if event_tx.is_closed() {
            break;
        }
        match terminal_rx.recv_timeout(std::time::Duration::from_millis(100)) {
            Ok(event) => {
                if event_tx.blocking_send(event).is_err() {
                    break;
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
        }
    });

    // A1: Per-connection SessionOwner + shutdown propagation.
    // Each WS connection gets a unique owner UUID and a watch channel that
    // broadcasts `false` when the connection drops. Any task spawned from
    // this connection can subscribe to the watch receiver and abort early.
    let connection_owner = agent2ssh::ResourceOwner::Headless(Uuid::new_v4());
    let (drop_tx, _drop_rx) = tokio::sync::watch::channel(true);

    // T2-15: Register this WS connection for drain tracking
    let drain_handle = state.drain_registry.register().await;
    let local = shell.as_deref().map(LocalTerminalSession::new);
    let local_shell = local.is_some();
    let mut ready = false;
    let mut open_error = None;
    let shutdown_token = state.shutdown.clone();
    let (broadcast_tx, mut broadcast_rx) = mpsc::channel::<Vec<u8>>(8);

    let (mut ws_tx, ws_rx) = socket.split();
    let mut incoming_frames = terminal_input::SocketInput::new(ws_rx);
    let mut pending_input = terminal_input::TerminalInput::default();
    let mut terminal_queries = terminal_input::TerminalQueries::default();

    let drained = run_ws_with_shutdown_deadline(&shutdown_token, async {
    'session: loop {
        tokio::select! {
            // T2-15: Listen for shutdown signal — enter drain mode
            _ = shutdown_token.cancelled() => {
                // Stop accepting new input, flush pending output, then close
                // Any pending WS sends are tracked by drain_handle
                let _ = ws_tx.send(Message::Text(
                    serde_json::json!({"type":"shutdown","message":"server shutting down"}).to_string().into()
                )).await;
                // Drain: wait briefly for any in-flight terminal events
                while let Ok(Some(event)) = tokio::time::timeout(
                    std::time::Duration::from_millis(500),
                    event_rx.recv(),
                ).await {
                    match event {
                        TerminalEvent::Output(data) => {
                            if let Some(active) = recorder.as_mut() {
                                if let Err(error) = active.record_output(&data) {
                                    let _ = append_diagnostic_log(
                                        "error",
                                        "daemon_recording",
                                        "terminal recording write failed",
                                        Some(serde_json::json!({
                                            "terminal_id": terminal_id,
                                            "error": error.to_string(),
                                        })),
                                    );
                                    recorder = None;
                                }
                            }
                            drain_handle.begin_send().await;
                            if ws_tx.send(Message::Binary(data.into())).await.is_err() {
                                break;
                            }
                            drain_handle.end_send().await;
                        }
                        TerminalEvent::Error(_) | TerminalEvent::Closed => break,
                        _ => {}
                    }
                }
                let _ = ws_tx.send(Message::Close(None)).await;
                break;
            }
            event = event_rx.recv() => {
                match event {
                    Some(TerminalEvent::Connected(info)) => {
                        if ready { continue; }
                        if local_shell {
                            recorder = start_recorder();
                        }
                        let recording_id = recorder.as_ref().map(|active| active.id().to_string());
                        ready = true;
                        state.limiter.lock().await.mark_ready(terminal_id);
                        let files = match (ssh_attachment.take(), attachment_rx.try_recv()) {
                            (Some((host, route)), Ok(session)) =>
                                Some(Arc::new(terminal_sftp::Attachment::new(host, session, route))),
                            _ => None,
                        };
                        state.terminal_inputs.lock().await.insert(terminal_id, TerminalEndpoint {
                            local: local.clone(),
                            host: host_name.clone(),
                            tags: tags.clone(),
                            principal: auth.principal,
                            input: broadcast_tx.clone(),
                            files,
                        });
                        // `recording_id` is `null` when nothing is being
                        // recorded: the key is present and null, never absent,
                        // so a client must not read "no key" as "no recording".
                        // `terminal_id` is always the hyphenated form —
                        // `Uuid`'s serde impl produces the same bytes, so the
                        // `.to_string()` below is for the reader, not the wire.
                        let mut connected = serde_json::json!({
                                "type": "connected",
                                "host": info.host,
                                "address": info.address,
                                "username": info.username,
                                "fingerprint_sha256": info.fingerprint_sha256,
                                "host_key_algorithm": info.host_key_algorithm,
                                "recording_id": recording_id,
                                "terminal_id": terminal_id.to_string(),
                            });
                        if let Some(shell) = &shell {
                            connected["target_kind"] = "local".into();
                            connected["shell"] = shell.as_str().into();
                            // The launch directory precedes shell profiles and any environment prelude.
                            #[cfg(target_os = "macos")]
                            if let Some(path) = &start_directory {
                                connected["start_directory"] = path.as_str().into();
                            }
                            agent2ssh::store::append_terminal_open_audit(&source, &host_name, terminal_id, None);
                        }
                        if ws_tx.send(Message::Text(connected.to_string().into())).await.is_err() {
                            break;
                        }
                    }
                    Some(TerminalEvent::Output(data)) => {
                        state.limiter.lock().await.touch_session(terminal_id);
                        if let Some(active) = recorder.as_mut() {
                            if let Err(error) = active.record_output(&data) {
                                let _ = append_diagnostic_log(
                                    "error",
                                    "daemon_recording",
                                    "terminal recording write failed",
                                    Some(serde_json::json!({
                                        "terminal_id": terminal_id,
                                        "error": error.to_string(),
                                    })),
                                );
                                recorder = None;
                            }
                        }
                        terminal_queries.observe_output(&data, Instant::now());
                        drain_handle.begin_send().await;
                        if ws_tx.send(Message::Binary(data.into())).await.is_err() {
                            drain_handle.end_send().await;
                            break;
                        }
                        drain_handle.end_send().await;
                    }
                    Some(TerminalEvent::Error(error)) => {
                        if local_shell && !ready { open_error = Some(error.clone()); }
                        let _ = ws_tx.send(Message::Text(
                            serde_json::json!({"type":"error","error":error}).to_string().into()
                        )).await;
                        let _ = ws_tx.send(Message::Close(None)).await;
                        break;
                    }
                    Some(TerminalEvent::Closed) | None => {
                        let _ = ws_tx.send(Message::Close(None)).await;
                        break;
                    }
                }
            }
            incoming = incoming_frames.next() => {
                match incoming {
                    Some(Ok(Message::Binary(_))) if local_shell && !ready => {
                        let _ = ws_tx.send(Message::Text(r#"{"type":"error","error":"Local terminal not ready"}"#.into())).await;
                    }
                    Some(Ok(Message::Binary(data))) => {
                        let frame =
                            pending_input.project(&data, &mut terminal_queries, Instant::now());
                        let mut authorized_commands = Vec::new();
                        let mut denied = false;
                        for command in &frame.commands {
                            let targets = vec![(host_name.clone(), tags.clone())];
                            if let Err((_, Json(error))) =
                                reject_if_rate_limited(&state, &source, &targets, command).await
                            {
                                denied = true;
                                let _ = ws_tx.send(Message::Text(
                                    serde_json::json!({"type":"error","error":error.error}).to_string().into()
                                )).await;
                                continue;
                            }
                            let cancel = local.as_ref().map(|session| session.closed.clone()).unwrap_or_default();
                            let authorization = authorize_command_inner(
                                &auth.scope,
                                &source,
                                &host_name,
                                &tags,
                                None,
                                command,
                                false,
                                None,
                                None,
                                local.clone().map(AuthorizationUse::LocalTerminal).unwrap_or_else(|| AuthorizationUse::TerminalFrame(cancel.clone())),
                            );
                            let Some(decision) = incoming_frames.while_connected(authorization, cancel).await else {
                                break 'session;
                            };
                            match decision {
                                Ok(authorization) => {
                                    authorized_commands.push((command, authorization));
                                }
                                Err((_, Json(error))) => {
                                    denied = true;
                                    // Typed characters may have reached the PTY before Enter.
                                    // Finish clearing that line before accepting the next one.
                                    if cancel_line && pending_input.has_editable_prefix()
                                        && matches!(error.code.as_deref(), Some("approval_rejected" | "approval_timed_out"))
                                    {
                                        let (ack, result) = tokio::sync::oneshot::channel();
                                        if terminal_tx.send(TerminalCommand::InputWithAck(vec![3], ack)).is_err()
                                            || !matches!(result.await, Ok(Ok(()))) {
                                            break 'session;
                                        }
                                        pending_input = Default::default();
                                    }
                                    let _ = ws_tx.send(Message::Text(
                                        serde_json::json!({"type":"error","error":error.error}).to_string().into()
                                    )).await;
                                    break;
                                }
                            }
                        }
                        if denied {
                            continue;
                        }
                        let (written, result) = tokio::sync::oneshot::channel();
                        if terminal_tx.send(TerminalCommand::InputWithAck(data.to_vec(), written)).is_err() {
                            break;
                        }
                        match result.await {
                            Ok(Ok(())) => {}
                            Ok(Err(error)) => {
                                let _ = ws_tx.send(Message::Text(
                                    serde_json::json!({"type":"error","error":error}).to_string().into()
                                )).await;
                                break;
                            }
                            Err(_) => break,
                        }
                        pending_input = frame.next;
                        terminal_queries.commit(&frame.matched_queries);
                        for (command, authorization) in authorized_commands {
                            append_terminal_input_audit(
                                &source,
                                &host_name,
                                command,
                                authorization.risk,
                                authorization.approved_by_human,
                                local.as_ref().is_some_and(|session| session.risk_unclassified),
                            );
                        }
                    }
                    Some(Ok(Message::Text(text))) => {
                        if let Some((cols, rows)) = terminal_resize_from_message(&text) {
                            let _ = terminal_tx.send(TerminalCommand::Resize {
                                cols,
                                rows,
                            });
                            if let Some(active) = recorder.as_mut() {
                                if let Err(error) = active.record_resize(cols, rows) {
                                    let _ = append_diagnostic_log(
                                        "error",
                                        "daemon_recording",
                                        "terminal resize recording failed",
                                        Some(serde_json::json!({
                                            "terminal_id": terminal_id,
                                            "error": error.to_string(),
                                        })),
                                    );
                                    recorder = None;
                                }
                            }
                        }
                    }
                    Some(Ok(Message::Close(_))) | None => break,
                    Some(Ok(_)) => {}
                    Some(Err(_)) => break,
                }
            }
            broadcast = broadcast_rx.recv() => {
                match broadcast {
                    Some(input) => {
                        if terminal_tx.send(TerminalCommand::Input(input)).is_err() {
                            break;
                        }
                    }
                    None => break,
                }
            }
        }
    }
    }, std::time::Duration::from_secs(2)).await;
    if !drained {
        tracing::warn!(%terminal_id, "terminal WebSocket did not drain before shutdown deadline");
        let _ = append_diagnostic_log(
            "warn",
            "daemon_terminal",
            "WebSocket drain deadline expired",
            Some(serde_json::json!({"terminal_id": terminal_id})),
        );
    }

    if local_shell && !ready {
        agent2ssh::store::append_terminal_open_audit(
            &source,
            &host_name,
            terminal_id,
            Some(
                open_error
                    .as_deref()
                    .unwrap_or("Local terminal closed before ready"),
            ),
        );
    }
    if let Some(session) = local {
        session.closed.cancel().await;
    }
    if let Some(endpoint) = state.terminal_inputs.lock().await.remove(&terminal_id) {
        if let Some(files) = endpoint.files {
            files.close();
        }
    }
    let _ = terminal_tx.send(TerminalCommand::Close);
    drop(event_rx);
    let _ = event_task.await;
    if let Some(active) = recorder {
        if let Err(error) = active.finish() {
            let _ = append_diagnostic_log(
                "error",
                "daemon_recording",
                "failed to finalize terminal recording",
                Some(serde_json::json!({
                    "terminal_id": terminal_id,
                    "error": error.to_string(),
                })),
            );
        }
    }
    state.limiter.lock().await.unregister_session(&terminal_id);

    // A1: Broadcast connection drop to any subscribers, then clean up
    // all lifecycle resources owned by this connection.
    let _ = drop_tx.send(false);
    let closed = agent2ssh::app_state::lifecycle()
        .lock()
        .unwrap()
        .close_owner(&connection_owner, &[]);
    if !closed.is_empty() {
        let _ = agent2ssh::append_diagnostic_log(
            "info",
            "daemon_terminal",
            "connection drop: cleaned up owned resources",
            Some(serde_json::json!({
                "terminal_id": terminal_id,
                "closed_resources": closed,
            })),
        );
    }
    drain_handle.unregister().await;
}

// ── WebSocket streaming exec ─────────────────────────────────────────────────

enum EmbeddedExecStreamEvent {
    Stdout(String),
    Stderr(String),
    Exit(Option<i32>),
    Error(String),
}

fn spawn_embedded_exec_stream(
    host: agent2ssh::HostProfile,
    command: String,
    stdin: Option<String>,
    timeout_secs: u64,
) -> tokio::sync::mpsc::Receiver<EmbeddedExecStreamEvent> {
    let (tx, rx) = tokio::sync::mpsc::channel(128);
    std::thread::spawn(move || {
        use agent2ssh::embedded_ssh::connect_embedded_ssh;
        use std::io::{ErrorKind, Read, Write};
        let result = (|| -> anyhow::Result<()> {
            let session = connect_embedded_ssh(&host, timeout_secs)?;
            let mut channel = session.channel_session()?;
            channel.exec(&command)?;
            if let Some(data) = stdin {
                channel.write_all(data.as_bytes())?;
                channel.send_eof()?;
            }
            session.set_blocking(false);
            let deadline =
                std::time::Instant::now() + std::time::Duration::from_secs(timeout_secs.max(1));
            let mut stdout_buf = [0u8; 8192];
            let mut stderr_buf = [0u8; 8192];
            loop {
                let mut progressed = false;
                match channel.read(&mut stdout_buf) {
                    Ok(0) => {}
                    Ok(n) => {
                        progressed = true;
                        let data = String::from_utf8_lossy(&stdout_buf[..n]).into_owned();
                        if tx
                            .blocking_send(EmbeddedExecStreamEvent::Stdout(data))
                            .is_err()
                        {
                            return Ok(());
                        }
                    }
                    Err(error) if error.kind() == ErrorKind::WouldBlock => {}
                    Err(error) => return Err(error.into()),
                }
                match channel.stderr().read(&mut stderr_buf) {
                    Ok(0) => {}
                    Ok(n) => {
                        progressed = true;
                        let data = String::from_utf8_lossy(&stderr_buf[..n]).into_owned();
                        if tx
                            .blocking_send(EmbeddedExecStreamEvent::Stderr(data))
                            .is_err()
                        {
                            return Ok(());
                        }
                    }
                    Err(error) if error.kind() == ErrorKind::WouldBlock => {}
                    Err(error) => return Err(error.into()),
                }
                // `eof()` is `state.eof && stdout empty && stderr empty`
                // (`transport/russh_impl/channel.rs`), so it cannot turn true
                // while either queue still holds bytes: where the check sits in
                // the loop does not matter. What does matter is that the loop
                // stops on this predicate rather than on `read() == 0` —
                // `read_side` answers 0 as soon as the stream has ended, even
                // when the *other* queue still has bytes (the libssh2 drain
                // loops relied on that), so an `Ok(0)` break would drop the tail
                // of stderr.
                if channel.eof() {
                    break;
                }
                if std::time::Instant::now() >= deadline {
                    let _ = channel.close();
                    let _ = tx.blocking_send(EmbeddedExecStreamEvent::Error(format!(
                        "SSH command timed out after {timeout_secs}s"
                    )));
                    let _ = tx.blocking_send(EmbeddedExecStreamEvent::Exit(None));
                    return Ok(());
                }
                if !progressed {
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
            }
            session.set_blocking(true);
            let _ = channel.wait_close();
            let code = channel.exit_status().ok();
            let _ = tx.blocking_send(EmbeddedExecStreamEvent::Exit(code));
            Ok(())
        })();
        if let Err(error) = result {
            let _ = tx.blocking_send(EmbeddedExecStreamEvent::Error(error.to_string()));
            let _ = tx.blocking_send(EmbeddedExecStreamEvent::Exit(None));
        }
    });
    rx
}

async fn exec_stream(
    State(s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    ws: WebSocketUpgrade,
) -> impl IntoResponse {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let app_state = s.clone();
    let auth_scope = auth.scope.clone();
    ws.on_upgrade(|socket| async move {
        use axum::extract::ws::Message;
        use std::sync::Arc;

        let socket = Arc::new(tokio::sync::Mutex::new(socket));

        // Wait for ExecRequest message
        let req_msg = {
            let mut s = socket.lock().await;
            match s.recv().await {
                Some(Ok(Message::Text(text))) => text,
                _ => return,
            }
        };
        let mut req: ExecRequest = match serde_json::from_str(&req_msg) {
            Ok(r) => r,
            Err(e) => {
                let mut s = socket.lock().await;
                let _ = s
                    .send(Message::Text(
                        serde_json::json!({"type":"error","error":e.to_string()}).to_string().into(),
                    ))
                    .await;
                return;
            }
        };
        let source = match source_or_env_for_request(req.source.clone(), "daemon_ws") {
            Ok(source) => source,
            Err((_, Json(body))) => {
                let mut s = socket.lock().await;
                let _ = s
                    .send(Message::Text(
                        serde_json::json!({"type":"error","error":body.error}).to_string().into(),
                    ))
                    .await;
                return;
            }
        };
        req.source = Some(source.clone());
        if let Err((_, Json(body))) = ensure_command_length(&req.command) {
            let mut s = socket.lock().await;
            let _ = s
                .send(Message::Text(
                    serde_json::json!({"type":"error","error":body.error}).to_string().into(),
                ))
                .await;
            return;
        }
        if reject_if_gate_paused(&source, &req.host, &req.command).is_err() {
            let mut s = socket.lock().await;
            let _ = s
                .send(Message::Text(
                    serde_json::json!({"type":"error","error":"execution gate paused"}).to_string().into(),
                ))
                .await;
            return;
        }
        let targets = vec![(req.host.clone(), host_tags(&req.host))];
        if let Err((_, Json(body))) =
            reject_if_rate_limited(&app_state, &source, &targets, &req.command).await
        {
            let mut s = socket.lock().await;
            let _ = s
                .send(Message::Text(
                    serde_json::json!({"type":"error","error":body.error}).to_string().into(),
                ))
                .await;
            return;
        }

        let tags = targets
            .first()
            .map(|(_, tags)| tags.clone())
            .unwrap_or_default();
        let risk = match authorize_command(
            &auth_scope,
            &source,
            &req.host,
            &tags,
            None,
            &req.command,
            req.force,
            req.reason.clone(),
            req.change_id.clone(),
        )
        .await
        {
            Ok((risk, approved)) => {
                if approved && risk == RiskLevel::High {
                    req.force = true;
                }
                risk
            }
            Err((_, Json(body))) => {
                let mut s = socket.lock().await;
                let _ = s
                    .send(Message::Text(
                        serde_json::json!({"type":"error","error":body.error}).to_string().into(),
                    ))
                    .await;
                return;
            }
        };
        if risk == RiskLevel::High && !req.force {
            let mut s = socket.lock().await;
            let _ = s
                .send(Message::Text(
                    serde_json::json!({"type":"error","error":"force required"}).to_string().into(),
                ))
                .await;
            return;
        }

        let host = match load_config()
            .ok()
            .and_then(|c| c.hosts.into_iter().find(|h| h.name == req.host))
        {
            Some(h) => h,
            None => {
                let mut s = socket.lock().await;
                let _ = s
                    .send(Message::Text(
                        serde_json::json!({"type":"error","error":"unknown host"}).to_string().into(),
                    ))
                    .await;
                return;
            }
        };

        let started = std::time::Instant::now();
        let timeout_secs = req.timeout_secs.unwrap_or(60);
        publish_event(
            EventType::ExecStarted,
            serde_json::json!({
                "source": source,
                "host": req.host,
                "command": req.command,
                "reason": req.reason.clone(),
                "change_id": req.change_id.clone(),
                "risk_level": format!("{}", risk),
            }),
        );

        let mut stream_rx =
            spawn_embedded_exec_stream(host, req.command.clone(), req.stdin.clone(), timeout_secs);
        let mut code = None;

        // T2-15: Register this WS connection for graceful drain on shutdown
        let drain_handle = app_state.drain_registry.register().await;
        let shutdown_token = app_state.shutdown.clone();

        // A1: Per-connection owner for resource cleanup on disconnect.
        let connection_owner = agent2ssh::ResourceOwner::Headless(Uuid::new_v4());
        let (drop_tx, _drop_rx) = tokio::sync::watch::channel(true);

        let drained = run_ws_with_shutdown_deadline(&shutdown_token, async {
        loop {
            tokio::select! {
                // T2-15: On shutdown, drain remaining output then close
                _ = shutdown_token.cancelled() => {
                    let mut s = socket.lock().await;
                    let _ = s.send(Message::Text(
                        serde_json::json!({"type":"shutdown"}).to_string().into(),
                    )).await;
                    // Drain remaining events with 500ms timeout
                    let deadline = tokio::time::Instant::now() + std::time::Duration::from_millis(500);
                    while let Ok(Some(event)) = tokio::time::timeout_at(deadline, stream_rx.recv()).await {
                        match event {
                            EmbeddedExecStreamEvent::Stdout(data) => {
                                drain_handle.begin_send().await;
                                let mut s = socket.lock().await;
                                let _ = s.send(Message::Text(
                                    serde_json::json!({"type":"stdout","data":data}).to_string().into(),
                                )).await;
                                drain_handle.end_send().await;
                            }
                            EmbeddedExecStreamEvent::Stderr(data) => {
                                drain_handle.begin_send().await;
                                let mut s = socket.lock().await;
                                let _ = s.send(Message::Text(
                                    serde_json::json!({"type":"stderr","data":data}).to_string().into(),
                                )).await;
                                drain_handle.end_send().await;
                            }
                            EmbeddedExecStreamEvent::Exit(exit_code) => {
                                code = exit_code;
                            }
                            _ => {}
                        }
                    }
                    let _ = socket.lock().await.send(Message::Close(None)).await;
                    break;
                }
                event = stream_rx.recv() => {
                    let event = match event {
                        Some(e) => e,
                        None => break,
                    };
                    match event {
                EmbeddedExecStreamEvent::Stdout(data) => {
                    publish_event(
                        EventType::ExecOutput,
                        serde_json::json!({
                            "source": source,
                            "host": req.host,
                            "command": req.command,
                            "stream": "stdout",
                            "output_preview": preview_text(&data, 4096),
                            "output_bytes": data.len(),
                        }),
                    );
                    drain_handle.begin_send().await;
                    let mut s = socket.lock().await;
                    if s.send(Message::Text(
                        serde_json::json!({"type":"stdout","data":data}).to_string().into(),
                    ))
                    .await
                    .is_err()
                    {
                        drain_handle.end_send().await;
                        break;
                    }
                    drain_handle.end_send().await;
                }
                EmbeddedExecStreamEvent::Stderr(data) => {
                    publish_event(
                        EventType::ExecOutput,
                        serde_json::json!({
                            "source": source,
                            "host": req.host,
                            "command": req.command,
                            "stream": "stderr",
                            "output_preview": preview_text(&data, 4096),
                            "output_bytes": data.len(),
                        }),
                    );
                    drain_handle.begin_send().await;
                    let mut s = socket.lock().await;
                    if s.send(Message::Text(
                        serde_json::json!({"type":"stderr","data":data}).to_string().into(),
                    ))
                    .await
                    .is_err()
                    {
                        drain_handle.end_send().await;
                        break;
                    }
                    drain_handle.end_send().await;
                }
                EmbeddedExecStreamEvent::Error(error) => {
                    drain_handle.begin_send().await;
                    let mut s = socket.lock().await;
                    let _ = s
                        .send(Message::Text(
                            serde_json::json!({"type":"error","error":error}).to_string().into(),
                        ))
                        .await;
                    drain_handle.end_send().await;
                }
                EmbeddedExecStreamEvent::Exit(exit_code) => {
                    code = exit_code;
                    break;
                }
                    }
                }
            }
        }
        }, std::time::Duration::from_secs(2)).await;
        if !drained {
            tracing::warn!("exec WebSocket did not drain before shutdown deadline");
            let _ = append_diagnostic_log("warn", "daemon_exec_stream", "WebSocket drain deadline expired", None);
        }
        let duration_ms = started.elapsed().as_millis();
        let completed_host = req.host.clone();
        let completed_command = req.command.clone();
        let interrupted = shutdown_token.is_cancelled_now() && code.is_none();
        let audit_reason = if interrupted {
            Some(match req.reason.as_deref() {
                Some(reason) => format!("{reason}; daemon shutdown interrupted stream; remote outcome unknown"),
                None => "daemon shutdown interrupted stream; remote outcome unknown".to_string(),
            })
        } else {
            req.reason.clone()
        };
        let audit_result = ExecResult {
            host: completed_host.clone(),
            command: completed_command.clone(),
            exit_code: code,
            stdout: String::new(),
            stderr: String::new(),
            duration_ms,
            risk_level: risk,
            truncated: false, dropped_bytes: 0, side_effect: None,
                risk_unclassified: false,
        };
        let _ = append_audit(
            &audit_result,
            risk,
            audit_reason.as_deref(),
            req.change_id.as_deref(),
            Some(&source),
        );
        publish_event(
            EventType::ExecCompleted,
            serde_json::json!({
                "source": source,
                "host": completed_host,
                "command": completed_command,
                "exit_code": code,
                "risk_level": format!("{}", risk),
                "duration_ms": duration_ms,
                "interrupted": interrupted,
            }),
        );

        let _ = tokio::time::timeout(std::time::Duration::from_millis(500), async {
            let mut s = socket.lock().await;
            let _ = s.send(Message::Text(
                serde_json::json!({"type":"exit","code":code,"duration_ms":duration_ms}).to_string().into(),
            )).await;
        }).await;

        // A1: Broadcast connection drop and clean up owned resources.
        let _ = drop_tx.send(false);
        let closed = agent2ssh::app_state::lifecycle()
            .lock()
            .unwrap()
            .close_owner(&connection_owner, &[]);
        if !closed.is_empty() {
            let _ = agent2ssh::append_diagnostic_log(
                "info",
                "daemon_exec_stream",
                "connection drop: cleaned up owned resources",
                Some(serde_json::json!({
                    "closed_resources": closed,
                })),
            );
        }
        drain_handle.unregister().await;
    })
}

fn preview_text(value: &str, max_chars: usize) -> String {
    let redacted = redact_sensitive_text(value);
    let mut preview: String = redacted.chars().take(max_chars).collect();
    if redacted.chars().count() > max_chars {
        preview.push_str("\n...[truncated]");
    }
    preview
}

// ── Health Snapshot ─────────────────────────────────────────────────────────

async fn get_health_snapshot(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    match load_health_snapshot() {
        Ok(mut snapshot) => {
            snapshot
                .hosts
                .retain(|host| scope_allows_observe_host(&auth, &host.host));
            Ok(Json(serde_json::to_value(snapshot).unwrap_or_default()))
        }
        Err(_) => Ok(Json(serde_json::json!({
            "error": "no health snapshot available",
            "hint": "POST /health-snapshot to collect a fresh one"
        }))),
    }
}

async fn post_health_snapshot(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    body: axum::body::Bytes,
) -> Result<Json<agent2ssh::health::HealthSnapshot>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;

    let HealthSnapshotBody {
        hosts,
        timeout_secs,
        expected_instance,
        expected_routes,
    } = if body.is_empty() {
        HealthSnapshotBody::default()
    } else {
        serde_json::from_slice(&body)
            .map_err(|_| err(StatusCode::BAD_REQUEST, "Invalid health snapshot selection"))?
    };
    if expected_instance.is_some() || expected_routes.is_some() {
        let hosts = hosts.unwrap_or_default();
        let routes = expected_routes.unwrap_or_default();
        if hosts.is_empty()
            || hosts.len() != routes.len()
            || hosts.iter().any(|host| host.trim().is_empty())
            || !(1..=120).contains(&timeout_secs.unwrap_or(10))
        {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "Select explicit hosts, routes and timeout in 1..120 seconds",
            ));
        }
        if expected_instance != Some(*APPROVAL_INSTANCE) {
            return Err((
                StatusCode::CONFLICT,
                Json(ErrorBody::coded(
                    "instance_changed",
                    "Health service changed",
                )),
            ));
        }
        let config = load_config().map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
        agent2ssh::route_binding::validate_routes(&config, &hosts, &routes).map_err(|_| {
            (
                StatusCode::CONFLICT,
                Json(ErrorBody::coded("route_changed", "Health target changed")),
            )
        })?;
        return Ok(Json(
            agent2ssh::health::collect_health_snapshot_bound(hosts, timeout_secs, Some(config))
                .await,
        ));
    }

    let target_hosts = match hosts {
        Some(h) if !h.is_empty() => h,
        _ => {
            // Collect health for ALL configured hosts
            load_config()
                .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?
                .hosts
                .iter()
                .map(|h| h.name.clone())
                .collect()
        }
    };

    let snapshot = collect_health_snapshot(target_hosts, timeout_secs).await;
    Ok(Json(snapshot))
}

// ── Web Console ──────────────────────────────────────────────────────────────

async fn serve_console() -> axum::response::Html<&'static str> {
    axum::response::Html(include_str!("../../web/console.html"))
}

// ── Main ─────────────────────────────────────────────────────────────────────

/// `--version` and `--help` must exit before anything listens. A harness that
/// probes the binary used to start a real daemon on `127.0.0.1:7722`.
fn startup_probe(args: &[String]) -> Option<&'static str> {
    let wants_version = args.iter().any(|arg| arg == "--version" || arg == "-V");
    let wants_help = args.iter().any(|arg| arg == "--help" || arg == "-h");
    match (wants_version, wants_help) {
        (true, _) => Some("version"),
        (false, true) => Some("help"),
        (false, false) => None,
    }
}

fn print_startup_probe(kind: &str) {
    let version = env!("CARGO_PKG_VERSION");
    match kind {
        "version" => println!("agent2ssh-daemon {version}"),
        "help" => println!(
            "agent2ssh-daemon {version}\n\
             \n\
             Listen on 127.0.0.1:7722 for the local agent2ssh daemon.\n\
             \n\
               --version, -V   print the version and exit\n\
               --help, -h      print this help and exit"
        ),
        _ => {}
    }
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(kind) = startup_probe(&args) {
        print_startup_probe(kind);
        return Ok(());
    }
    std::env::set_var("AGENT2SSH_APPROVAL_PERSIST", "1");
    let config_dir = config_dir()?;
    #[cfg(target_os = "macos")]
    agent2ssh::daemon_identity::macos::prepare_config(&config_dir)?;
    #[cfg(not(target_os = "macos"))]
    std::fs::create_dir_all(&config_dir)?;
    if agent2ssh::webdav_v2::transaction::recover().is_err() {
        eprintln!("warning: WebDAV V2 local transaction needs recovery");
    }
    use tracing_subscriber::layer::SubscriberExt;
    use tracing_subscriber::util::SubscriberInitExt;

    // ── P9-1: Initialize structured logging ──────────────────────────────────
    let log_level = std::env::var("AGENT2SSH_LOG").unwrap_or_else(|_| "info".to_string());
    let log_format = std::env::var("AGENT2SSH_LOG_FORMAT").unwrap_or_else(|_| "text".to_string());

    let env_filter = tracing_subscriber::EnvFilter::try_new(&log_level)
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));

    // Record panics to app.log so a daemon thread crash is observable even when
    // stdout/stderr are not being captured (e.g. standalone runs).
    agent2ssh::install_panic_hook("daemon");

    // K1: migrate any legacy plaintext passwords into the app-managed encrypted store (no-op once clean).
    // An empty profile is ready for its first credential write.
    agent2ssh::secrets::try_unlock_from_env();
    if let Err(e) = agent2ssh::migrate_plaintext_secrets() {
        eprintln!("warning: secret migration skipped: {e}");
    }

    // K6: PTY sessions, port forwards, and in-flight SFTP transfers are
    // process-local — a daemon restart drops them. Make that explicit at startup
    // so operators (and the desktop reconnect logic) know prior sessions/forwards
    // must be re-opened rather than silently assumed alive.
    let _ = agent2ssh::append_diagnostic_log(
        "info",
        "daemon_startup",
        "PTY sessions, port forwards, and in-flight SFTP transfers do not survive a daemon restart; re-open as needed",
        None,
    );

    // Forward error-level diagnostics to the notify webhook (opt-in: only fires
    // when "diagnostic_error" is in the configured webhook events). Spawned onto
    // the tokio runtime; skipped if called from a non-runtime thread.
    agent2ssh::set_error_sink(|entry| {
        // 1) Per-error webhook (opt-in via the "diagnostic_error" event).
        let evt = WebhookEvent {
            event: "diagnostic_error".into(),
            host: entry.component.clone(),
            command: entry.message.clone(),
            approval_id: None,
            risk_level: None,
            exit_code: None,
            remote_outcome_unknown: None,
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn(async move {
                let _ = fire_webhook(evt).await;
            });
        }

        // Aggregate diagnostic-error anomaly detection is handled in the shared
        // append path so CLI/MCP/Tauri/daemon writes all feed the same app.log
        // window. The sink only handles daemon-owned per-error delivery.
    });

    let registry = tracing_subscriber::registry()
        .with(env_filter)
        .with(DiagnosticBridgeLayer::from_env());

    // `try_init` instead of `init`: if a global subscriber is somehow already
    // installed (e.g. a future in-process re-init), make that explicit via a
    // diagnostic rather than panicking or silently swallowing it. (H9)
    let trace_init = match log_format.as_str() {
        "json" => registry
            .with(tracing_subscriber::fmt::layer().json())
            .try_init(),
        _ => registry.with(tracing_subscriber::fmt::layer()).try_init(),
    };
    if let Err(err) = trace_init {
        let _ = agent2ssh::append_diagnostic_log(
            "warn",
            "daemon",
            "tracing subscriber already initialized; keeping the existing global subscriber",
            Some(serde_json::json!({ "error": err.to_string() })),
        );
    }
    install_hangup_handler();

    // User-defined local environments are read here so a bad definition is
    // logged before an agent hits it. A later edit is picked up by the next
    // command that resolves an environment; this read is the startup copy.
    let custom_environments = agent2ssh::local_environments::reload();
    if !custom_environments.is_empty() {
        tracing::info!(
            environments = %custom_environments.ids().join(", "),
            "loaded user-defined local environments"
        );
    }
    for problem in custom_environments.problems() {
        tracing::warn!("{problem}");
    }

    // Periodic approval cleanup: drop entries older than the retention window
    // (default 30 days) and compact the JSONL file. Runs every hour. Failures
    // are logged but never abort the daemon. The first run happens 1 minute
    // after startup so a busy startup isn't immediately hit by file compaction.
    tokio::spawn(async {
        tokio::time::sleep(std::time::Duration::from_secs(60)).await;
        loop {
            if let Err(e) = agent2ssh::cleanup_expired_approvals() {
                let _ = agent2ssh::append_diagnostic_log(
                    "warn",
                    "daemon",
                    "periodic approval cleanup failed",
                    Some(serde_json::json!({ "error": e.to_string() })),
                );
            }
            tokio::time::sleep(std::time::Duration::from_secs(3600)).await;
        }
    });

    // Resident environment sessions: reclaim shells no one has commanded for
    // longer than the idle TTL (AGENT2SSH_RESIDENT_IDLE_TTL_SECS). A cheap
    // sweep — sessions store their own last-active time; closing one kills
    // its process group.
    tokio::spawn(async {
        let mut interval = tokio::time::interval(std::time::Duration::from_secs(60));
        loop {
            interval.tick().await;
            let reclaimed = agent2ssh::resident_session::reap_idle_sessions().await;
            if reclaimed > 0 {
                let _ = agent2ssh::append_diagnostic_log(
                    "info",
                    "resident_session",
                    "reclaimed idle resident sessions",
                    Some(serde_json::json!({ "count": reclaimed })),
                );
            }
        }
    });

    // Set the transport to Headless — the daemon serves via HTTP/SSE/WS.
    let _ = agent2ssh::set_host(agent2ssh::Host::Headless {
        sink: std::sync::Arc::new(|_event, _payload| true),
    });

    // Record start time for uptime calculation
    START_TIME.get_or_init(Instant::now);

    // Listen address is configurable (H8) via AGENT2SSH_DAEMON_ADDR, resolved by
    // the shared core helper so clients (CLI/MCP/Tauri) dial the same place (I1);
    // default stays loopback so the daemon is not exposed unless an operator opts
    // in. Useful for port conflicts or running multiple instances.
    let addr = agent2ssh::local_daemon_addr();
    let addr = addr.as_str();
    if !agent2ssh::is_loopback_addr(addr) {
        // Binding beyond loopback exposes the control plane to the network; the
        // bearer-token auth still applies, but make the exposure loud.
        let _ = agent2ssh::append_diagnostic_log(
            "warn",
            "daemon",
            "daemon bound to a non-loopback address; control plane is reachable off-host",
            Some(serde_json::json!({ "addr": addr })),
        );
    }

    #[cfg(target_os = "macos")]
    if std::env::var("AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN").as_deref() == Ok("1") {
        let _ = agent2ssh::append_diagnostic_log(
            "warn",
            "daemon",
            "unbound legacy HTTP shutdown is enabled; requests may reach the wrong process",
            None,
        );
    }

    // Do not allow an offline rotation between token selection and PID
    // publication. Release before any normal service traffic.
    let token_guard = agent2ssh::store::lock_config_file(".daemon-token.lock")?;
    let token = load_or_create_daemon_token(&config_dir)?;

    // Claim the listening address before publishing a PID. A competing daemon
    // must not overwrite the running instance's PID file when bind fails.
    let listener = TcpListener::bind(addr).await?;
    let local_management =
        host_privileges::LocalManagement(listener.local_addr()?.ip().is_loopback());

    // PID
    #[cfg(target_os = "macos")]
    let identity_publication =
        agent2ssh::daemon_identity::macos::publish(&config_dir, std::process::id())?;
    #[cfg(target_os = "macos")]
    if let Err(error) = agent2ssh::daemon_identity::macos_mach::start(
        &identity_publication.instance.config_id,
        &identity_publication.instance.instance_id,
        &token,
    ) {
        let _ = identity_publication.cleanup();
        return Err(error.context("Mach control channel failed to start"));
    }
    #[cfg(windows)]
    let identity_publication =
        agent2ssh::daemon_control::publish_daemon_identity(std::process::id())?;
    #[cfg(all(not(windows), not(target_os = "macos")))]
    agent2ssh::daemon_control::write_daemon_pid(std::process::id())?;
    drop(token_guard);

    if local_management.0 {
        if let Err(error) = agent2ssh::host_context::identity::initialize() {
            tracing::warn!(%error, "could not initialize connection bindings; SSH remains available");
        }
    }
    let limits = load_execution_limits()?;
    // T2-16: Initialize the global prompt waiter for 2FA/OTP keyboard-interactive prompts
    let prompt_waiter = agent2ssh::prompt_waiter::PromptWaiter::new();
    agent2ssh::embedded_ssh::set_prompt_waiter(prompt_waiter.clone());
    let shutdown = agent2ssh::ws_drain::ShutdownToken::new();
    agent2ssh::connection::start_daemon_connections(shutdown.clone()).await;
    DAEMON_SHUTDOWN
        .set(shutdown.clone())
        .map_err(|_| anyhow::anyhow!("daemon shutdown already initialized"))?;
    let state = AppState {
        token: token.clone(),
        limiter: Arc::new(Mutex::new(ExecutionLimiter::new(limits))),
        session_input_buffers: Arc::new(Mutex::new(HashMap::new())),
        terminal_inputs: Arc::new(Mutex::new(HashMap::new())),
        file_links: Default::default(),
        shutdown,
        drain_registry: agent2ssh::ws_drain::DrainRegistry::new(),
        prompt_waiter,
        tasks: Arc::new(exec_tasks::Registry::persistent(&config_dir)),
        local_tasks: Arc::new(exec_tasks::Registry::persistent_local(&config_dir)),
        transfers: Arc::new(terminal_sftp::TransferRegistry::persistent(&config_dir)),
        playbook_runs: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
        sftp_batches: Arc::new(sftp_batch::Registry::persistent(&config_dir)),
        batch_receipts: Arc::new(work_receipts::Receipts::persistent(
            &config_dir,
            "batch_task_receipts.json",
        )),
        playbook_receipts: Arc::new(work_receipts::Receipts::persistent(
            &config_dir,
            "playbook_run_receipts.json",
        )),
    };

    // Load saved rules even when no automatic start is requested. Auto-start
    // uses the same gate, limits and approval path as an explicit start.
    match agent2ssh::forward::restore_saved_forwards().await {
        Ok(ids) => {
            let state = state.clone();
            tokio::spawn(async move {
                let auth = AuthContext {
                    scope: None,
                    principal: [0; 32],
                };
                for id in ids {
                    if state.shutdown.is_cancelled_now() {
                        break;
                    }
                    let Some(rule) = forward_list_core()
                        .await
                        .into_iter()
                        .find(|rule| rule.id == id)
                    else {
                        continue;
                    };
                    let command = format!(
                        "forward start {} {}:{} -> {}:{}",
                        rule.direction,
                        rule.bind_port,
                        rule.target_host,
                        rule.host,
                        rule.target_port
                    );
                    let result = async {
                        let pf = preflight_guarded_request(
                            &state,
                            ExecutionClass::Exec,
                            &auth,
                            &rule.host,
                            host_tags(&rule.host),
                            source_from_transport(),
                            &command,
                            None,
                            false,
                            None,
                            None,
                        )
                        .await?;
                        let started = Instant::now();
                        let result =
                            agent2ssh::forward::forward_start_checked(id, Some(rule.clone()), true)
                                .await;
                        let error = result.as_ref().err().map(|error| error.to_string());
                        if matches!(&result, Ok(false)) {
                            return Ok(());
                        }
                        append_operation_audit(
                            &pf.source,
                            &rule.host,
                            &command,
                            pf.risk,
                            result.is_ok().then_some(0),
                            started.elapsed().as_millis(),
                            error.as_deref(),
                        );
                        result
                            .map(|_| ())
                            .map_err(|e| err(StatusCode::BAD_REQUEST, e))
                    }
                    .await;
                    if let Err((_, Json(error))) = result {
                        tracing::warn!(forward_id=%id,error=%error.error,"saved forward did not start");
                    }
                }
            });
        }
        Err(error) => tracing::warn!(error = %error, "saved forward definitions could not load"),
    }

    // T2-15: Clone shutdown token & drain registry before state is moved into axum Router
    let shutdown_clone = state.shutdown.clone();
    let drain_registry = state.drain_registry.clone();

    // Only the desktop webview and local dev servers have a reason to call the
    // daemon cross-origin; the bundled /console page is same-origin. Every route
    // still needs a bearer token, so this narrows exposure rather than gating it.
    let cors = CorsLayer::new()
        .allow_origin(AllowOrigin::predicate(|origin, _| {
            origin.to_str().is_ok_and(is_trusted_cors_origin)
        }))
        .allow_methods(Any)
        .allow_headers(Any);

    let jobs = state.tasks.clone();
    let local_jobs = state.local_tasks.clone();
    let shutdown = state.shutdown.clone();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = shutdown.cancelled() => break,
                _ = tokio::time::sleep(std::time::Duration::from_secs(60)) => {
                    jobs.reap();
                    local_jobs.reap();
                },
            }
        }
    });

    let app = Router::new()
        .route(
            "/",
            get(|| async { axum::response::Redirect::to("/console") }),
        )
        .route("/console", get(serve_console))
        .route("/health", get(health))
        .route("/doctor", get(service_doctor::report))
        .route("/metrics", get(metrics))
        .route("/metrics/trend", get(metrics_trend))
        .route("/containers/runtimes", get(container_runtimes))
        .route("/containers", get(containers_list))
        .route("/containers/start-service", post(containers_start_service))
        .route("/gate", get(gate_status))
        .route("/gate/pause", post(gate_pause))
        .route("/gate/resume", post(gate_resume))
        .route("/hosts", get(list_hosts).post(add_host).put(put_host))
        .route(
            "/desktop/host-privileges/state",
            post(host_privileges::state),
        )
        .route("/desktop/host-privileges", put(host_privileges::write))
        .route("/host-context/summaries", post(host_context::summaries))
        .route("/host-context/get", post(host_context::host_info))
        .route("/host-context/patch", post(host_context::profile_patch))
        .route(
            "/host-context/memory/search",
            post(host_context::memory_search),
        )
        .route("/host-context/memory/read", post(host_context::memory_read))
        .route(
            "/host-context/memory/write",
            post(host_context::memory_write),
        )
        .route(
            "/host-context/memory/history",
            post(host_context::memory_history),
        )
        .route(
            "/host-context/receipts/lookup",
            post(host_context::receipt_lookup),
        )
        .route("/desktop/host-context/memory/pin", post(host_context::pin))
        .route(
            "/desktop/host-context/route/review",
            post(host_context::route_review),
        )
        .route(
            "/desktop/host-context/route/confirm",
            post(host_context::route_confirm),
        )
        .route("/host-groups", get(list_host_groups).post(save_host_group))
        .route("/host-groups/{id}", delete(delete_host_group))
        .route("/keys", get(list_managed_keys))
        .route("/keys/default-algorithm", get(default_key_algorithm))
        .route("/keys/generate", post(generate_managed_key))
        .route("/keys/import", post(import_managed_key))
        .route("/keys/by-name/{name}", delete(delete_managed_key))
        .route("/known-hosts/import", post(import_known_hosts))
        .route("/known-hosts/system/forget", post(forget_system_known_host))
        .route(
            "/passphrase-cache/{host}",
            delete(forget_host_passphrase).put(remember_host_passphrase),
        )
        .route("/passphrase-cache", delete(clear_passphrases))
        .route("/proxies", get(list_proxies).post(save_proxy))
        .route("/proxies/{id}", delete(delete_proxy))
        .route("/hosts/{name}/fingerprint", post(probe_host))
        .route("/hosts/{name}/trust", post(trust_host))
        .route("/hosts/import", post(import_config))
        .route("/hosts/import-netcatty", post(import_netcatty))
        .route("/hosts/{name}", delete(remove_host))
        .route(
            "/host-removals",
            post(remote_workflow::management::remove_host),
        )
        .route(
            "/audit/maintenance",
            post(remote_workflow::management::maintain_audit),
        )
        .route("/hosts/{name}/policy", get(host_policy))
        .route("/snippets", get(list_snippets).post(save_snippet))
        .route("/snippets/{name}", delete(delete_snippet))
        .route("/snippets/run", post(snippet_run))
        .route(
            "/redact/rules",
            get(redact_rules_list).post(redact_rules_add),
        )
        .route("/redact/rules/update", post(redact_rules_update))
        .route("/redact/rules/delete", post(redact_rules_delete))
        .route("/redact/rules/reset", post(redact_rules_reset))
        .route("/redact/clipboard", post(redact_clipboard))
        .route(
            "/highlight/rules",
            get(highlight_rules_list).post(highlight_rules_add),
        )
        .route("/highlight/rules/update", post(highlight_rules_update))
        .route("/highlight/rules/delete", post(highlight_rules_delete))
        .route("/highlight/rules/reset", post(highlight_rules_reset))
        .route(
            "/algo/prefs",
            get(algo_prefs_get)
                .put(algo_prefs_set)
                .delete(algo_prefs_clear),
        )
        .route("/ping", post(ping))
        .route("/exec", post(exec))
        .route("/local-exec", post(local_exec))
        .route(
            "/local-tasks",
            post(local_tasks::start).get(local_tasks::list),
        )
        .route("/local-tasks/lookup", get(local_tasks::lookup))
        .route("/local-tasks/{id}", get(local_tasks::status))
        .route("/local-tasks/{id}/output", post(local_tasks::output))
        .route("/local-tasks/{id}/result", get(local_tasks::result))
        .route("/local-tasks/{id}/stop", post(local_tasks::stop))
        .route("/exec-multi", post(exec_multi))
        .route("/exec/compare", post(exec_compare))
        .route("/exec/stream", get(exec_stream))
        .route("/tasks", post(task_start).get(task_list))
        .route("/tasks/privileged", post(exec_tasks::managed::submit_http))
        .route("/tasks/multi", post(task_start_multi))
        .route("/tasks/batches/{id}", get(task_batch_lookup))
        .route("/tasks/{id}", get(task_status))
        .route("/tasks/{id}/output", post(task_poll))
        .route("/tasks/{id}/result", get(task_result))
        .route("/tasks/{id}/stop", post(task_stop))
        .route(
            "/remote-service/container-terminal",
            get(container_terminal_attach),
        )
        .route("/terminal", get(terminal_attach))
        .route("/local-terminal", get(local_terminal_attach))
        .route(
            "/terminal/broadcast/preview",
            post(terminal_broadcast_preview),
        )
        .route("/terminal/broadcast", post(terminal_broadcast_run))
        .route(
            "/recordings/config",
            get(recordings_config_get).put(recordings_config_put),
        )
        .route("/recordings", get(recordings_list))
        .route(
            "/recordings/{id}",
            get(recordings_read).delete(recordings_delete),
        )
        .route("/audit", get(audit))
        .route("/audit/export", get(audit_export))
        .route("/sftp/terminal/{id}", post(terminal_sftp_operation))
        .route("/sftp/terminal/{id}/advanced", post(terminal_file_advanced))
        .route(
            "/sftp/terminal/{id}/editor",
            post(terminal_file_editor::handle).layer(axum::extract::DefaultBodyLimit::max(
                terminal_file_editor::WIRE_LIMIT,
            )),
        )
        .route(
            "/sftp/terminal/{id}/transfers/{transfer_id}",
            get(terminal_sftp_progress).post(terminal_sftp_cancel),
        )
        .route(
            "/transfers",
            get(managed_transfer_list).post(managed_transfer_start),
        )
        .route("/transfers/{id}", get(managed_transfer_status))
        .route("/transfers/{id}/pause", post(managed_transfer_pause))
        .route("/transfers/{id}/resume", post(managed_transfer_resume))
        .route(
            "/sftp/batch",
            post(sftp_batch_start).layer(axum::extract::DefaultBodyLimit::max(16 * 1024 * 1024)),
        )
        .route("/sftp/batch/{id}", get(sftp_batch_status))
        .route("/sftp/read", post(sftp_read_content))
        .route("/sftp/file", post(sftp_file_operation))
        .route("/sftp/entries", post(sftp_entries))
        .route("/sftp/metadata", post(sftp_metadata))
        .route(
            "/sftp/write",
            post(sftp_write_content).layer(axum::extract::DefaultBodyLimit::max(8 * 1024 * 1024)),
        )
        .route("/sftp/upload", post(sftp_upload))
        .route("/sftp/download", post(sftp_download))
        .route("/sftp/ls", post(sftp_ls))
        .route("/sftp/stat", post(sftp_stat))
        .route("/sftp/mkdir", post(sftp_mkdir))
        .route("/sftp/rename", post(sftp_rename))
        .route("/sftp/rm", post(sftp_rm))
        .route("/sftp/rmdir", post(sftp_rmdir))
        .route("/sftp/rm-rf", post(sftp_rm_rf))
        .route("/sftp/rm-rf/authorize", post(sftp_rm_rf_authorize))
        .route("/shutdown", post(daemon_shutdown))
        .route("/sessions", post(session_open).get(session_list))
        .route("/sessions/usage", get(session_usage))
        .route("/sessions/{id}/write", post(session_write))
        .route("/sessions/{id}/read", get(session_read))
        .route("/sessions/{id}", delete(session_close))
        .route(
            "/resident-sessions",
            post(resident_session_open).get(resident_session_list),
        )
        .route("/resident-sessions/{id}/exec", post(resident_session_exec))
        .route(
            "/resident-sessions/{id}",
            get(resident_session_get).delete(resident_session_close),
        )
        .route("/forwards", post(forward_add).get(forward_list))
        .route("/forwards/multi", post(forward_add_multi))
        .route("/forwards/stats", get(forward_stats))
        .route("/forwards/control", post(forward_control))
        .route("/forwards/{id}", delete(forward_remove))
        .route("/forwards/{id}/stop", post(forward_stop))
        .route("/forwards/{id}/start", post(forward_start))
        .route("/approvals", get(approvals_list))
        .route("/approvals/{id}/approve", post(approval_approve))
        .route("/approvals/{id}/reject", post(approval_reject))
        .route("/approval/{id}/respond", post(approval_respond_generic))
        .route("/approval/policies", get(list_policies).put(put_policies))
        .route(
            "/approval/policies/editor",
            get(approval_editor_read).put(approval_editor_write),
        )
        .route("/approval/policies/preview", post(approval_editor_preview))
        .route(
            "/approval/mode",
            get(approval_mode_get).put(approval_mode_put),
        )
        .route("/approval/check", post(approval_check))
        .route("/risk/check", post(risk_check))
        .route("/exec/preview", post(exec_preview))
        .route("/connections", get(connection_status))
        .route("/connections/{host}/connect", post(ssh_connect))
        .route("/connections/{host}/reconnect", post(ssh_reconnect))
        .route("/connections/{host}/disconnect", post(ssh_disconnect))
        .route("/playbooks", get(list_playbooks).post(playbook_save))
        .route(
            "/playbooks/documents",
            get(list_playbook_documents).post(save_playbook_document),
        )
        .route("/playbooks/run", post(run_playbook))
        .route(
            "/playbooks/runs",
            post(playbook_start).get(playbook_list_runs),
        )
        .route("/playbooks/runs/{id}", get(playbook_run_status))
        .route("/playbooks/{name}", delete(playbook_delete))
        .route("/playbooks/{name}/dry-run", post(dry_run_playbook_handler))
        .route("/local-environments", get(local_environments_list))
        .route(
            "/local-environments/editor",
            get(remote_workflow::service_management::environment_snapshot)
                .put(remote_workflow::service_management::environment_write),
        )
        .route(
            "/local-environments/editor/preview",
            post(remote_workflow::service_management::environment_preview),
        )
        .route(
            "/remote-service/netcatty",
            post(remote_workflow::service_management::netcatty),
        )
        .route("/integrations/guided", get(guided_setup))
        .route("/integrations/guided/{receipt}", delete(forget_report))
        .route("/integrations/mcp", get(mcp_integrations_list))
        .route(
            "/integrations/mcp/{agentId}",
            post(mcp_integration_configure).delete(mcp_integration_uninstall),
        )
        .route("/integrations/skills", get(skill_integrations_list))
        .route(
            "/integrations/skills/install",
            post(skill_integration_install),
        )
        .route(
            "/integrations/skills/{harnessId}",
            delete(skill_integration_uninstall),
        )
        .route(
            "/cli/path",
            get(cli_path_get)
                .post(cli_path_install)
                .delete(cli_path_remove),
        )
        .route("/daemons", get(list_daemons))
        .route("/daemons/view", get(daemons_view))
        .route("/daemons/{alias}/exec", post(proxy_exec))
        .route(
            "/remote-service/sftp-attachment",
            get(remote_workflow::file_link::attach),
        )
        .route(
            "/remote-workflow/{alias}/{registry}/{instance}/sftp-attachment",
            get(remote_workflow::terminal),
        )
        .route("/remote-workflow/bind", post(remote_workflow::bind))
        .route(
            "/remote-workflow/{alias}/{registry}/{instance}/events/stream",
            get(remote_workflow::activity::stream),
        )
        .route("/remote-workflow/access", get(remote_workflow::access))
        .route(
            "/remote-workflow/{alias}/{registry}/{instance}/terminal",
            get(remote_workflow::terminal),
        )
        .route(
            "/remote-workflow/{alias}/{registry}/{instance}/{*operation}",
            get(remote_workflow::dispatch)
                .post(remote_workflow::dispatch)
                .put(remote_workflow::dispatch)
                .delete(remote_workflow::dispatch)
                .layer(axum::extract::DefaultBodyLimit::max(
                    remote_workflow::WIRE_LIMIT,
                )),
        )
        .route(
            "/sftp/terminal/{id}/client-bytes",
            post(remote_workflow::terminal_bytes).layer(axum::extract::DefaultBodyLimit::max(
                remote_workflow::WIRE_LIMIT,
            )),
        )
        .route(
            "/sftp/terminal/{id}/client-stream",
            post(terminal_sftp::client_stream::handle).layer(axum::extract::DefaultBodyLimit::max(
                terminal_sftp::client_stream::WIRE_LIMIT,
            )),
        )
        .route("/diagnostics", get(diagnose_all))
        .route("/diagnostics/{alias}", get(diagnose_alias))
        .route("/version-check/{alias}", get(version_check_alias))
        .route("/config/export", get(config_export))
        .route("/config/import", post(config_import))
        .route("/config/import/preview", post(config_import_preview))
        .route(
            "/config/snapshots",
            get(config_snapshots_list).post(config_snapshot_create),
        )
        .route(
            "/config/snapshots/{id}/restore",
            post(config_snapshot_restore),
        )
        .route("/config/snapshots/{id}", delete(config_snapshot_delete))
        .route("/config/templates", get(config_templates_list))
        .route("/config/templates/apply", post(config_templates_apply))
        .route(
            "/webhook/config",
            get(get_webhook_config).put(set_webhook_config),
        )
        .route("/webhook/test", post(test_webhook))
        .route("/webhook/status", get(get_webhook_status))
        .route(
            "/health-snapshot",
            get(get_health_snapshot).post(post_health_snapshot),
        )
        .route("/events/stream", get(events_stream))
        .route("/ssh-sync/diff", get(ssh_sync_diff))
        .route("/ssh-sync/export", post(ssh_sync_export_handler))
        .route("/webdav/status", get(webdav_sync_status_handler))
        .route(
            "/webdav/config",
            get(webdav_config_get).put(webdav_config_put),
        )
        .route("/webdav/test", post(webdav_test))
        .route("/webdav/push", post(webdav_push_handler))
        .route("/webdav/pull", post(webdav_pull_handler))
        .route("/webdav/restore", post(webdav_restore_handler))
        .route("/webdav/v2/undo", post(webdav_dataset::undo))
        .route(
            "/webdav/v2/local-backups",
            get(webdav_dataset::local_backups).put(webdav_dataset::retention),
        )
        .route("/webdav/v2/backups", get(webdav_dataset::backups))
        .route("/webdav/v2/plan", post(webdav_dataset::plan))
        .route("/webdav/v2/apply", post(webdav_dataset::apply))
        .route("/webdav/v2/operations/{id}", get(webdav_dataset::operation))
        .route("/webdav/v2/status", get(webdav_dataset::status))
        .route(
            "/webdav/v2/config",
            get(webdav_dataset::config).put(webdav_dataset::save_config),
        )
        .route("/webdav/v2/download", post(webdav_dataset::download))
        .route("/webdav/v2/rotate", post(webdav_dataset::rotate))
        .route("/secrets/status", get(get_secrets_status))
        .route("/secrets/unlock", post(post_secrets_unlock))
        .route("/secrets/change-password", post(post_change_password))
        // T2-16: Prompt waiter endpoints for 2FA/OTP responses
        .route("/prompts/pending", get(get_pending_prompts))
        .route("/prompts/respond", post(post_respond_prompt))
        .layer(Extension(local_management))
        .layer(axum::middleware::from_fn_with_state(
            state.clone(),
            remote_workflow::require_binding,
        ))
        .layer(axum::middleware::from_fn_with_state(
            state.clone(),
            auth_middleware,
        ))
        .layer(axum::middleware::from_fn(trace_id_middleware))
        .layer(cors)
        .with_state(state);

    tracing::info!(addr = %addr, "Agent2SSH daemon listening");
    tracing::info!(url = %format!("http://{addr}/console"), "Web console available");
    let _ = append_diagnostic_log(
        "info",
        "daemon",
        "daemon listening",
        Some(serde_json::json!({
            "addr": addr,
            "pid": std::process::id(),
            "console_url": format!("http://{addr}/console"),
        })),
    );
    #[cfg(target_os = "macos")]
    let identity_task = {
        let socket = identity_publication.listener.try_clone()?;
        let listener = tokio::net::UnixListener::from_std(socket)?;
        tokio::spawn(identity_macos::serve(
            listener,
            identity_publication.instance.clone(),
        ))
    };
    #[cfg(all(target_os = "macos", feature = "macos-mach-lab"))]
    start_mach_lab_if_requested(
        &config_dir,
        &token,
        &identity_publication.instance.instance_id,
    )?;
    // T2-15: Graceful shutdown with WS drain: on Ctrl-C / SIGTERM,
    // 1. Stop accepting new HTTP connections (axum graceful shutdown)
    // 2. Broadcast shutdown to all active WS handlers (ShutdownToken)
    // 3. WS handlers drain pending messages, then send Close frames
    // 4. DrainRegistry waits for all connections to finish draining
    // 5. PID file cleaned up
    let resident_shutdown = {
        let shutdown = shutdown_clone.clone();
        tokio::spawn(async move {
            shutdown.cancelled().await;
            agent2ssh::resident_session::close_resident_sessions_on_shutdown().await;
        })
    };
    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal(shutdown_clone))
        .await?;
    resident_shutdown.await?;

    // Upgraded WebSockets can outlive axum's HTTP serve future. Wait for their
    // handlers to unregister after cleanup, with one bound below the stop wait.
    if !drain_registry
        .wait_until_empty(std::time::Duration::from_secs(4))
        .await
    {
        tracing::warn!("WebSocket handlers did not finish before shutdown deadline");
    }

    agent2ssh::connection::close_daemon_connections().await;
    #[cfg(target_os = "macos")]
    let pid_removed = {
        identity_task.abort();
        let _ = identity_task.await;
        identity_publication.cleanup()?
    };
    #[cfg(windows)]
    let pid_removed = identity_publication.cleanup()?;
    #[cfg(all(not(windows), not(target_os = "macos")))]
    let pid_removed = agent2ssh::daemon_control::remove_daemon_pid_file_if(std::process::id())?;
    let _ = append_diagnostic_log(
        "info",
        "daemon",
        "daemon shut down",
        Some(serde_json::json!({ "pid": std::process::id(), "pid_file_removed": pid_removed })),
    );
    Ok(())
}

// ── Native contract routes (PA04 / PA06 / PA07 / PA08 / PA09 / PA13) ────────

/// Map an integration failure to the status the contract promises: unknown
/// client/harness is 404, an undetected client or invalid config is 400, and
/// an unexpected local failure is 500 with the message still readable.
fn integration_err(error: agent2ssh::integrate::IntegrationError) -> (StatusCode, Json<ErrorBody>) {
    use agent2ssh::integrate::IntegrationError as Error;
    match error {
        Error::Unknown(message) => err(StatusCode::NOT_FOUND, message),
        Error::NotDetected(message) | Error::Invalid(message) => {
            err(StatusCode::BAD_REQUEST, message)
        }
        Error::Internal(message) => err(StatusCode::INTERNAL_SERVER_ERROR, message),
    }
}

// PA09 · Agent approval posture

#[derive(Debug, Deserialize)]
struct ApprovalModeBody {
    mode: String,
}

async fn approval_mode_get(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    Ok(Json(serde_json::json!({
        "mode": load_approval_posture().as_str(),
    })))
}

async fn approval_mode_put(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<ApprovalModeBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let posture = ApprovalPosture::parse(&body.mode).ok_or_else(|| {
        err(
            StatusCode::BAD_REQUEST,
            format!(
                "unknown approval mode '{}'; expected ask, auto or full",
                body.mode
            ),
        )
    })?;
    save_approval_posture(posture).map_err(|error| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("failed to save approval mode: {error}"),
        )
    })?;
    // Read back what was persisted rather than echoing the request: the
    // response is the value the next authorization will actually consult.
    Ok(Json(serde_json::json!({
        "mode": load_approval_posture().as_str(),
    })))
}

// PA04 · Playbook write / delete

async fn playbook_save(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(playbook): Json<Playbook>,
) -> Result<Json<Playbook>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    validate_playbook(playbook.clone()).map_err(|error| {
        err(
            StatusCode::BAD_REQUEST,
            format!("invalid playbook: {error}"),
        )
    })?;
    let saved = save_playbook_core(playbook).map_err(|error| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("failed to save playbook: {error}"),
        )
    })?;
    Ok(Json(saved))
}

async fn playbook_delete(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(name): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    if name.trim().is_empty() {
        return Err(err(StatusCode::BAD_REQUEST, "playbook name is required"));
    }
    let deleted = delete_playbook_core(&name).map_err(|error| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("failed to delete playbook: {error}"),
        )
    })?;
    Ok(Json(serde_json::json!({ "deleted": deleted })))
}

// PA13 · Local execution environments

#[derive(Deserialize)]
struct LocalEnvironmentQuery {
    host: Option<String>,
    #[serde(default)]
    probe_version: bool,
    #[serde(flatten)]
    launch: LocalLaunchContext,
}

async fn local_environments_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Query(query): Query<LocalEnvironmentQuery>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    if let Some(host) = query.host {
        let diagnostic = tokio::task::spawn_blocking(move || {
            agent2ssh::local_exec::inspect_local_environment(
                &host,
                &query.launch,
                query.probe_version,
            )
        })
        .await
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
        .map_err(local_shell_error)?;
        return serde_json::to_value(diagnostic)
            .map(Json)
            .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error));
    }
    if query.probe_version || query.launch.has_directory() || query.launch.has_program_constraint()
    {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "environment inspection options require host",
        ));
    }
    // Shell inventory can invoke vswhere and wsl --list on Windows.
    let catalog = tokio::task::spawn_blocking(local_environment_catalog)
        .await
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?;
    Ok(Json(catalog))
}

fn local_environment_catalog() -> serde_json::Value {
    let environments = agent2ssh::local_environments::list_runtime_environment_entries();
    let shells: Vec<_> = agent2ssh::shell_list::list_shells()
        .into_iter()
        .filter_map(|mut shell| {
            let path = agent2ssh::shell_list::executable_path(std::path::Path::new(&shell.path))?;
            shell.path = path.to_string_lossy().into_owned();
            Some(shell)
        })
        .collect();
    let default_execution_shell = environments
        .iter()
        .find(|row| row.environment.id == "local")
        .and_then(|row| row.program.as_deref());
    serde_json::json!({
        "environments": environments,
        "shells": shells,
        "login_shell": agent2ssh::shell_list::account_login_shell(),
        "default_execution_shell": default_execution_shell,
    })
}

#[derive(Deserialize)]
struct GuidedQuery {
    lang: Option<String>,
}

#[derive(Serialize)]
struct GuidedSetup {
    prompts: guided::Prompts,
    reports: Vec<guided::Report>,
    report_error: Option<String>,
}

async fn guided_setup(
    Extension(auth): Extension<AuthContext>,
    Query(query): Query<GuidedQuery>,
) -> Result<Json<GuidedSetup>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    // The prompt remains available even when local reports cannot be read.
    let (reports, report_error) = match guided::reports() {
        Ok(rows) => (rows, None),
        Err(e) => (vec![], Some(e.to_string())),
    };
    Ok(Json(GuidedSetup {
        prompts: guided::prompts(query.lang.as_deref() == Some("en")),
        reports,
        report_error,
    }))
}

async fn forget_report(
    Extension(auth): Extension<AuthContext>,
    Path(receipt): Path<Uuid>,
) -> Result<Json<bool>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    match guided::forget(receipt) {
        Ok(true) => Ok(Json(true)),
        Ok(false) => Err(err(
            StatusCode::CONFLICT,
            "report changed or no longer exists",
        )),
        Err(e) => Err(err(StatusCode::INTERNAL_SERVER_ERROR, e)),
    }
}

// PA06 · MCP client integration

#[derive(Debug, Deserialize)]
struct McpIntegrationActionBody {
    #[serde(default)]
    action: Option<String>,
}

async fn mcp_integrations_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<agent2ssh::integrate::McpIntegrationStatus>>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::integrate::list_mcp_integrations()
        .map(Json)
        .map_err(integration_err)
}

async fn mcp_integration_configure(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(agent_id): Path<String>,
    Json(body): Json<McpIntegrationActionBody>,
) -> Result<Json<agent2ssh::integrate::McpIntegrationStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    let action = body
        .action
        .as_deref()
        .unwrap_or("configure")
        .trim()
        .to_ascii_lowercase();
    let rebind = match action.as_str() {
        "configure" => false,
        "rebind" => true,
        other => {
            return Err(err(
                StatusCode::BAD_REQUEST,
                format!("unknown action '{other}'; expected configure or rebind"),
            ))
        }
    };
    agent2ssh::integrate::configure_mcp_integration(&agent_id, rebind)
        .map(Json)
        .map_err(integration_err)
}

async fn mcp_integration_uninstall(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(agent_id): Path<String>,
) -> Result<Json<agent2ssh::integrate::McpIntegrationStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::integrate::uninstall_mcp_integration(&agent_id)
        .map(Json)
        .map_err(integration_err)
}

// PA07 · Agent Skill harnesses

#[derive(Debug, Deserialize)]
struct SkillInstallBody {
    #[serde(alias = "harnessId")]
    harness_id: String,
}

async fn skill_integrations_list(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Vec<agent2ssh::integrate::SkillIntegrationStatus>>, (StatusCode, Json<ErrorBody>)>
{
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::integrate::list_skill_integrations()
        .map(Json)
        .map_err(integration_err)
}

async fn skill_integration_install(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<SkillInstallBody>,
) -> Result<Json<agent2ssh::integrate::SkillIntegrationStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    if body.harness_id.trim().is_empty() {
        return Err(err(StatusCode::BAD_REQUEST, "harness_id is required"));
    }
    agent2ssh::integrate::install_skill_integration(body.harness_id.trim())
        .map(Json)
        .map_err(integration_err)
}

async fn skill_integration_uninstall(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(harness_id): Path<String>,
) -> Result<Json<agent2ssh::integrate::SkillIntegrationStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::integrate::uninstall_skill_integration(&harness_id)
        .map(Json)
        .map_err(integration_err)
}

// PA08 · CLI PATH

async fn cli_path_get(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<agent2ssh::cli_path::CliPathRouteStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::cli_path::cli_path_status_route()
        .map(Json)
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))
}

async fn cli_path_install(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<agent2ssh::cli_path::CliPathRouteStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::cli_path::install_cli_path_route()
        .map(Json)
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))
}

async fn cli_path_remove(
    State(_s): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<agent2ssh::cli_path::CliPathRouteStatus>, (StatusCode, Json<ErrorBody>)> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_admin(&auth)?;
    agent2ssh::cli_path::remove_cli_path_route()
        .map(Json)
        .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))
}

#[cfg(test)]
mod tests {
    #[test]
    fn exec_body_accepts_bound_and_legacy_shapes() {
        let route = serde_json::json!({
            "profiles": [{"name":"a", "host":"127.0.0.1", "user":null,
                "port":22, "key_path":null, "jump_host":null, "proxy_id":null}],
            "proxies": []
        });
        let bound: super::ExecBody = serde_json::from_value(serde_json::json!({
            "host":"a", "command":"echo ok", "expected_route":route
        }))
        .unwrap();
        assert_eq!(bound.request.host, "a");
        assert_eq!(bound.expected_route.unwrap().profiles[0].name, "a");
        let legacy: super::ExecBody = serde_json::from_value(serde_json::json!({
            "host":"a", "command":"echo ok"
        }))
        .unwrap();
        assert!(legacy.expected_route.is_none());
    }

    #[test]
    fn version_and_help_are_answered_before_the_listener_starts() {
        assert_eq!(
            super::startup_probe(&["--version".to_string()]),
            Some("version")
        );
        assert_eq!(super::startup_probe(&["-V".to_string()]), Some("version"));
        assert_eq!(super::startup_probe(&["--help".to_string()]), Some("help"));
        assert_eq!(super::startup_probe(&["-h".to_string()]), Some("help"));
        assert_eq!(super::startup_probe(&[]), None);
        assert_eq!(super::startup_probe(&["--foreground".to_string()]), None);
    }

    #[tokio::test]
    async fn stalled_websocket_future_is_dropped_after_shutdown_deadline() {
        use std::sync::{
            atomic::{AtomicBool, Ordering},
            Arc,
        };
        struct DropMarker(Arc<AtomicBool>);
        impl Drop for DropMarker {
            fn drop(&mut self) {
                self.0.store(true, Ordering::SeqCst);
            }
        }
        let shutdown = agent2ssh::ws_drain::ShutdownToken::new();
        let flag = Arc::new(AtomicBool::new(false));
        let marker = flag.clone();
        let token = shutdown.clone();
        let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
        let task = tokio::spawn(async move {
            super::run_ws_with_shutdown_deadline(
                &token,
                async move {
                    let _marker = DropMarker(marker);
                    let _ = ready_tx.send(());
                    std::future::pending::<()>().await;
                },
                std::time::Duration::from_millis(50),
            )
            .await
        });
        ready_rx.await.unwrap();
        shutdown.cancel().await;
        assert!(
            !tokio::time::timeout(std::time::Duration::from_secs(1), task)
                .await
                .unwrap()
                .unwrap()
        );
        assert!(
            flag.load(Ordering::SeqCst),
            "stalled future must be dropped before cleanup"
        );
    }

    #[test]
    fn cors_origin_allowlist_is_desktop_and_loopback_only() {
        use super::is_trusted_cors_origin as ok;
        assert!(ok("tauri://localhost"));
        assert!(ok("http://tauri.localhost"));
        assert!(ok("http://localhost:1420"));
        assert!(ok("http://127.0.0.1:7722"));
        assert!(!ok("https://evil.example"));
        assert!(!ok("http://localhost.evil.example"));
        assert!(!ok("http://127.0.0.1.evil.example:80"));
        assert!(!ok("http://localhost:abc"));
        assert!(!ok("null"));
    }

    use super::*;

    /// `/health` has to say which config directory it serves, or a stop cannot
    /// tell this daemon from one started elsewhere with the same token. A
    /// missing field would silently downgrade every stop to a guess.
    #[test]
    fn health_reports_the_config_directory_it_serves() {
        with_temp_config(|| {
            let body = tokio::runtime::Runtime::new()
                .unwrap()
                .block_on(health(Extension(host_privileges::LocalManagement(true))))
                .0;
            let reported = body["config_dir"]
                .as_str()
                .expect("health names the config directory");
            let expected = agent2ssh::config_dir().unwrap();
            assert_eq!(
                reported,
                std::fs::canonicalize(&expected)
                    .unwrap_or(expected)
                    .display()
                    .to_string()
            );
        });
    }

    /// A shutdown request that names another process must be refused by the
    /// daemon that actually answered. The full race — health hits A, the
    /// listener becomes B, the client's shutdown goes to B — is driven with two
    /// real processes in `tests/daemon_stop_e2e.rs`; this pins the branch itself.
    #[tokio::test]
    async fn a_shutdown_that_names_another_pid_is_refused() {
        let admin = AuthContext {
            scope: None,
            principal: [0; 32],
        };
        let (status, Json(body)) = daemon_shutdown(
            Extension(admin),
            [(
                axum::http::header::CONTENT_TYPE,
                "application/json".parse().unwrap(),
            )]
            .into_iter()
            .collect(),
            format!("{{\"expect_pid\":{}}}", std::process::id().wrapping_add(1)).into(),
        )
        .await
        .expect_err("a request for another PID must not be honoured");
        #[cfg(target_os = "macos")]
        {
            if std::env::var("AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN").as_deref() == Ok("1") {
                assert_eq!(status, StatusCode::CONFLICT);
                assert!(body.error.contains("refusing to shut down"));
            } else {
                assert_eq!(status, StatusCode::FORBIDDEN);
                assert!(body.error.contains("unbound HTTP shutdown is disabled"));
            }
        }
        #[cfg(not(target_os = "macos"))]
        {
            assert_eq!(status, StatusCode::CONFLICT);
            assert!(body.error.contains("refusing to shut down"), "{body:?}");
        }
    }

    /// `expect_pid: null` asks for an unchecked stop. Accepting it silently
    /// would be the same hole with a different spelling.
    #[tokio::test]
    async fn an_explicitly_empty_expect_pid_is_a_bad_request() {
        let admin = AuthContext {
            scope: None,
            principal: [0; 32],
        };
        let (status, _) = daemon_shutdown(
            Extension(admin),
            [(
                axum::http::header::CONTENT_TYPE,
                "application/json".parse().unwrap(),
            )]
            .into_iter()
            .collect(),
            r#"{"expect_pid":null}"#.into(),
        )
        .await
        .expect_err("an explicit null must not mean 'no opinion'");
        #[cfg(target_os = "macos")]
        assert_eq!(
            status,
            if std::env::var("AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN").as_deref() == Ok("1") {
                StatusCode::BAD_REQUEST
            } else {
                StatusCode::FORBIDDEN
            }
        );
        #[cfg(not(target_os = "macos"))]
        assert_eq!(status, StatusCode::BAD_REQUEST);
    }

    /// The naming form only works for the daemon it names; this daemon's own PID
    /// is accepted (and the notify below is what the other tests would race on,
    /// so this one stops short of asserting the wakeup).
    #[tokio::test]
    async fn a_shutdown_that_names_this_daemon_is_accepted() {
        let admin = AuthContext {
            scope: None,
            principal: [0; 32],
        };
        let accepted = daemon_shutdown(
            Extension(admin),
            [(
                axum::http::header::CONTENT_TYPE,
                "application/json".parse().unwrap(),
            )]
            .into_iter()
            .collect(),
            format!("{{\"expect_pid\":{}}}", std::process::id()).into(),
        )
        .await;
        #[cfg(target_os = "macos")]
        if std::env::var("AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN").as_deref() == Ok("1") {
            assert!(matches!(
                accepted,
                Ok(Json(ShutdownResponse {
                    ok: true,
                    checked_pid: Some(_)
                }))
            ));
        } else {
            assert!(matches!(accepted, Err((StatusCode::FORBIDDEN, _))));
        }
        #[cfg(not(target_os = "macos"))]
        match accepted {
            Ok(Json(body)) => assert!(body.ok, "a named request for this PID is accepted"),
            Err((status, Json(body))) => {
                panic!(
                    "this daemon's own PID must be accepted; got {status}: {:?}",
                    body.error
                )
            }
        }
    }

    fn broadcast_request(command: &str) -> TerminalBroadcastRequest {
        TerminalBroadcastRequest {
            targets: vec![
                TerminalBroadcastTargetRequest {
                    terminal_id: Uuid::new_v4().to_string(),
                    host: "one".to_string(),
                },
                TerminalBroadcastTargetRequest {
                    terminal_id: Uuid::new_v4().to_string(),
                    host: "two".to_string(),
                },
            ],
            command: command.to_string(),
            force: false,
            all_or_nothing: true,
        }
    }

    #[test]
    fn terminal_broadcast_accepts_a_frozen_unique_target_set() {
        assert!(validate_terminal_broadcast_request(&broadcast_request("uptime")).is_ok());
    }

    #[test]
    fn terminal_broadcast_rejects_control_input_and_duplicate_targets() {
        for command in ["uptime\nwhoami", "printf \u{1b}[31m", "echo\0secret"] {
            assert!(validate_terminal_broadcast_request(&broadcast_request(command)).is_err());
        }
        let mut duplicate = broadcast_request("uptime");
        duplicate.targets[1].terminal_id = duplicate.targets[0].terminal_id.clone();
        assert!(validate_terminal_broadcast_request(&duplicate).is_err());
    }

    #[test]
    fn recording_endpoints_require_unrestricted_admin_token() {
        assert!(require_recording_admin(&AuthContext {
            scope: None,
            principal: [0; 32]
        })
        .is_ok());
        assert!(require_recording_admin(&AuthContext {
            scope: Some(DaemonScope::default()),
            principal: [0; 32],
        })
        .is_err());
    }

    #[test]
    fn global_control_plane_requires_unrestricted_admin_token() {
        let admin = AuthContext {
            scope: None,
            principal: [0; 32],
        };
        let scoped = AuthContext {
            scope: Some(DaemonScope::default()),
            principal: [0; 32],
        };

        assert!(require_admin(&admin).is_ok());
        let Err((status, Json(body))) = require_admin(&scoped) else {
            panic!("scoped token unexpectedly passed the admin gate");
        };
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(
            body.error,
            "this endpoint requires the unrestricted admin token"
        );
    }
    use agent2ssh::limits::ExecutionLimitConfig;
    use std::sync::{Mutex, OnceLock};

    fn with_temp_config<T>(f: impl FnOnce() -> T) -> T {
        // Named in full because this module has no `use super::*`: the bare
        // identifier here resolved only because a `use` in another test's body
        // leaked the name across the module, so any edit to that test broke the
        // whole target.
        use agent2ssh::store::CONFIG_DIR_ENV;
        static ENV_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
        // Poison-tolerant: a test that panics while holding this lock must not
        // turn every later with_temp_config test into a PoisonError, because a
        // cascade of identical failures hides the one test that found the bug.
        let _guard = ENV_LOCK
            .get_or_init(|| Mutex::new(()))
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let temp =
            std::env::temp_dir().join(format!("agent2ssh-daemon-gate-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&temp).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &temp);
        let out = f();
        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&temp);
        out
    }

    fn test_state(config: ExecutionLimitConfig) -> AppState {
        // The daemon re-reads execution_limits.toml before every limit check
        // (refresh_execution_limits), so the config a test injects here only
        // survives if it is the one on disk in the isolated config directory.
        // Writing it also mirrors the real path: a daemon starts from the file,
        // not from a config handed to it in memory.
        let path = agent2ssh::store::config_dir()
            .expect("test_state must run inside with_temp_config")
            .join("execution_limits.toml");
        std::fs::write(&path, toml::to_string(&config).unwrap()).unwrap();
        AppState {
            token: "test-token".into(),
            limiter: Arc::new(tokio::sync::Mutex::new(ExecutionLimiter::new(config))),
            session_input_buffers: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
            terminal_inputs: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
            file_links: Default::default(),
            shutdown: agent2ssh::ws_drain::ShutdownToken::new(),
            drain_registry: agent2ssh::ws_drain::DrainRegistry::new(),
            prompt_waiter: agent2ssh::prompt_waiter::PromptWaiter::new(),
            tasks: Arc::new(exec_tasks::Registry::new()),
            local_tasks: Arc::new(exec_tasks::Registry::new()),
            transfers: Arc::new(terminal_sftp::TransferRegistry::new()),
            playbook_runs: Arc::new(tokio::sync::Mutex::new(HashMap::new())),
            sftp_batches: Arc::new(sftp_batch::Registry::new()),
            batch_receipts: Arc::new(work_receipts::Receipts::memory()),
            playbook_receipts: Arc::new(work_receipts::Receipts::memory()),
        }
    }

    #[test]
    fn token_match_requires_exact_non_empty_value() {
        assert!(token_matches("secret-token", "secret-token"));
        assert!(!token_matches("secret-token", "secret-tokem"));
        assert!(!token_matches("secret", "secret-token"));
        assert!(!token_matches("secret-token-extra", "secret-token"));
        assert!(!token_matches("", ""));
        assert!(!token_matches("anything", "   "));
    }

    #[test]
    fn remote_request_source_cannot_claim_desktop() {
        assert_eq!(
            source_or_env_for_request(Some("mcp".into()), "daemon").unwrap(),
            "mcp"
        );

        let rejection = source_or_env_for_request(Some("desktop".into()), "daemon").unwrap_err();
        assert_eq!(rejection.0, StatusCode::FORBIDDEN);
    }

    #[test]
    fn daemon_token_loader_preserves_existing_non_empty_token() {
        let temp =
            std::env::temp_dir().join(format!("agent2ssh-daemon-token-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&temp).unwrap();
        let token_path = temp.join("daemon.token");
        std::fs::write(&token_path, "existing-token\n").unwrap();

        let token = load_or_create_daemon_token(&temp).unwrap();
        let stored = std::fs::read_to_string(&token_path).unwrap();
        let _ = std::fs::remove_dir_all(&temp);

        assert_eq!(token, "existing-token");
        assert_eq!(stored, "existing-token\n");
    }

    #[test]
    fn daemon_token_loader_replaces_empty_token_file() {
        let temp =
            std::env::temp_dir().join(format!("agent2ssh-daemon-token-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&temp).unwrap();
        let token_path = temp.join("daemon.token");
        std::fs::write(&token_path, " \n").unwrap();

        let token = load_or_create_daemon_token(&temp).unwrap();
        let stored = std::fs::read_to_string(&token_path).unwrap();
        let _ = std::fs::remove_dir_all(&temp);

        assert!(!token.trim().is_empty());
        assert_eq!(stored.trim(), token);
        assert!(token_matches(&token, stored.trim()));
    }

    #[test]
    fn public_allowlist_is_exact_and_excludes_authed_siblings() {
        for path in ["/", "/console", "/health", "/metrics"] {
            assert!(is_public_path(path), "{path} should be public");
        }
        // Authed routes — in particular `/metrics/trend`, which must not be
        // swept in by a prefix match on `/metrics`.
        for path in [
            "/metrics/trend",
            "/health-snapshot",
            "/exec",
            "/hosts",
            "/sessions",
            "/console/",
        ] {
            assert!(!is_public_path(path), "{path} must require auth");
        }
    }

    #[test]
    fn auth_token_extracted_from_header_and_query() {
        let mut headers = HeaderMap::new();
        headers.insert("authorization", "Bearer secret-abc".parse().unwrap());
        assert_eq!(bearer_token(&headers).as_deref(), Some("secret-abc"));
        assert_eq!(bearer_token(&HeaderMap::new()), None);

        let uri: axum::http::Uri = "/terminal?host=web&token=q-tok-123".parse().unwrap();
        assert_eq!(query_token(&uri).as_deref(), Some("q-tok-123"));
        let no_token: axum::http::Uri = "/terminal?host=web".parse().unwrap();
        assert_eq!(query_token(&no_token), None);
    }

    #[test]
    fn paused_gate_rejects_non_desktop_source_and_writes_audit() {
        with_temp_config(|| {
            save_execution_gate(
                ExecutionGateMode::Paused,
                Some("desktop".into()),
                Some("maintenance".into()),
            )
            .unwrap();

            let rejected = reject_if_gate_paused("mcp", "test-host", "uptime");
            assert!(rejected.is_err());
            let (status, _) = rejected.unwrap_err();
            assert_eq!(status, locked_status());

            let audit = list_audit_core(AuditFilter {
                limit: 10,
                ..Default::default()
            })
            .unwrap();
            let entry = audit.first().expect("gate rejection should write audit");
            assert_eq!(entry.host, "test-host");
            assert_eq!(entry.command, "uptime");
            assert_eq!(entry.risk_level, RiskLevel::Blocked);
            assert_eq!(entry.source.as_deref(), Some("mcp"));
            assert_eq!(entry.reason.as_deref(), Some("maintenance"));
        });
    }

    /// L2-132: the gate's 500 branch leaves nothing behind.
    ///
    /// A paused gate answers 423 *and* appends an audit entry plus a
    /// `GateRejected` event, so a refusal is visible. An unreadable
    /// `execution_gate.json` answers 500 from the `map_err` at the top of the
    /// same helper and returns before either — so the request is refused with
    /// no record at all, and an operator reading the audit trail sees a request
    /// that never happened.
    ///
    /// The two branches must agree on being observable, not on the status code:
    /// the 500 says the gate could not be consulted, and that is exactly the
    /// moment an audit entry is worth most.
    #[test]
    fn unreadable_gate_rejects_with_500_and_writes_audit() {
        with_temp_config(|| {
            // Valid JSON would be *read* successfully, and an unknown mode would
            // be a different failure. Truncated JSON is the shape a hand edit or
            // a half-written file leaves: parse fails, the file exists.
            std::fs::write(
                agent2ssh::store::config_dir()
                    .unwrap()
                    .join("execution_gate.json"),
                "{\"mode\": \"pau",
            )
            .unwrap();

            let rejected = reject_if_gate_paused("mcp", "test-host", "uptime");
            let (status, body) = rejected.expect_err("an unreadable gate must refuse");
            assert_eq!(
                status,
                StatusCode::INTERNAL_SERVER_ERROR,
                "an unreadable gate is not a paused gate: {}",
                body.error
            );

            let audit = list_audit_core(AuditFilter {
                limit: 10,
                ..Default::default()
            })
            .unwrap();
            let entry = audit.first().unwrap_or_else(|| {
                panic!("a refusal because the gate is unreadable left no audit entry")
            });
            assert_eq!(entry.host, "test-host");
            assert_eq!(entry.command, "uptime");
            assert_eq!(entry.source.as_deref(), Some("mcp"));
            // A load failure is not an operator's stop: it is recorded at
            // Medium so "the gate could not be read" and "an operator paused
            // it" stay distinguishable in the trail (the paused branch below
            // asserts `Blocked`).
            assert_eq!(entry.risk_level, RiskLevel::Medium);
            assert!(
                entry
                    .reason
                    .as_deref()
                    .unwrap_or_default()
                    .contains("failed to load execution gate"),
                "the reason must name the load failure, got {:?}",
                entry.reason
            );
        });
    }

    #[test]
    fn paused_gate_allows_desktop_source() {
        with_temp_config(|| {
            save_execution_gate(ExecutionGateMode::Paused, Some("desktop".into()), None).unwrap();
            assert!(reject_if_gate_paused("desktop", "test-host", "uptime").is_ok());
        });
    }

    #[test]
    fn rate_limit_rejects_with_429_and_writes_audit() {
        with_temp_config(|| {
            tokio::runtime::Runtime::new().unwrap().block_on(async {
                let state = test_state(ExecutionLimitConfig {
                    default_source_per_minute: 1,
                    default_host_per_minute: 0,
                    default_tag_per_minute: 0,
                    ..Default::default()
                });
                let targets = vec![("test-host".to_string(), vec![])];
                assert!(reject_if_rate_limited(&state, "mcp", &targets, "uptime")
                    .await
                    .is_ok());
                let err = reject_if_rate_limited(&state, "mcp", &targets, "uptime")
                    .await
                    .unwrap_err();
                assert_eq!(err.0, too_many_requests_status());

                let audit = list_audit_core(AuditFilter {
                    limit: 10,
                    ..Default::default()
                })
                .unwrap();
                let entry = audit.first().expect("limit rejection should write audit");
                assert_eq!(entry.host, "test-host");
                assert_eq!(entry.command, "uptime");
                assert_eq!(entry.risk_level, RiskLevel::Blocked);
                assert_eq!(entry.source.as_deref(), Some("mcp"));
                assert!(entry
                    .reason
                    .as_deref()
                    .unwrap_or_default()
                    .contains("source:mcp rate"));
            })
        });
    }

    #[test]
    fn session_limit_rejects_with_429() {
        with_temp_config(|| {
            tokio::runtime::Runtime::new().unwrap().block_on(async {
                let state = test_state(ExecutionLimitConfig {
                    default_source_max_sessions: 0,
                    default_host_max_sessions: 1,
                    default_tag_max_sessions: 0,
                    ..Default::default()
                });
                state.limiter.lock().await.register_session(
                    Uuid::new_v4(),
                    "mcp",
                    "test-host",
                    &[],
                );
                let err = register_limited_session_for_command(
                    &state,
                    None,
                    "cli",
                    "test-host",
                    &[],
                    "session_open",
                )
                .await
                .unwrap_err();
                assert_eq!(err.0, too_many_requests_status());
            })
        });
    }

    #[test]
    fn terminal_session_limit_uses_terminal_open_audit_command() {
        with_temp_config(|| {
            tokio::runtime::Runtime::new().unwrap().block_on(async {
                let state = test_state(ExecutionLimitConfig {
                    default_source_max_sessions: 0,
                    default_host_max_sessions: 1,
                    default_tag_max_sessions: 0,
                    ..Default::default()
                });
                state.limiter.lock().await.register_session(
                    Uuid::new_v4(),
                    "daemon_terminal",
                    "test-host",
                    &[],
                );
                let err = register_limited_session_for_command(
                    &state,
                    None,
                    "daemon_terminal",
                    "test-host",
                    &[],
                    "terminal_open",
                )
                .await
                .unwrap_err();
                assert_eq!(err.0, too_many_requests_status());

                let audit = list_audit_core(AuditFilter {
                    limit: 10,
                    ..Default::default()
                })
                .unwrap();
                let entry = audit.first().expect("limit rejection should write audit");
                assert_eq!(entry.command, "terminal_open");
                assert_eq!(entry.source.as_deref(), Some("daemon_terminal"));
            })
        });
    }

    #[test]
    fn limited_session_registration_reserves_capacity_until_unregistered() {
        with_temp_config(|| {
            tokio::runtime::Runtime::new().unwrap().block_on(async {
                let state = test_state(ExecutionLimitConfig {
                    default_source_max_sessions: 0,
                    default_host_max_sessions: 1,
                    default_tag_max_sessions: 0,
                    ..Default::default()
                });

                let id = register_limited_session_for_command(
                    &state,
                    None,
                    "daemon_terminal",
                    "test-host",
                    &[],
                    "terminal_open",
                )
                .await
                .expect("first reservation should fit");

                let err = register_limited_session_for_command(
                    &state,
                    None,
                    "daemon_terminal",
                    "test-host",
                    &[],
                    "terminal_open",
                )
                .await
                .unwrap_err();
                assert_eq!(err.0, too_many_requests_status());

                state.limiter.lock().await.unregister_session(&id);
                register_limited_session_for_command(
                    &state,
                    None,
                    "daemon_terminal",
                    "test-host",
                    &[],
                    "terminal_open",
                )
                .await
                .expect("unregister should release capacity");
            })
        });
    }

    #[test]
    fn operation_audit_records_successful_control_operation() {
        with_temp_config(|| {
            append_operation_audit(
                "daemon",
                "test-host",
                "session_open",
                RiskLevel::Low,
                Some(0),
                12,
                None,
            );

            let audit = list_audit_core(AuditFilter {
                limit: 10,
                ..Default::default()
            })
            .unwrap();
            let entry = audit.first().expect("operation audit should be written");
            assert_eq!(entry.host, "test-host");
            assert_eq!(entry.command, "session_open");
            assert_eq!(entry.exit_code, Some(0));
            assert_eq!(entry.risk_level, RiskLevel::Low);
            assert_eq!(entry.source.as_deref(), Some("daemon"));
        });
    }

    #[test]
    fn scoped_token_auth_restricts_authorized_commands() {
        with_temp_config(|| {
            std::fs::write(
                config_dir().unwrap().join("daemon_tokens.toml"),
                r#"
[[tokens]]
name = "readonly"
token = "scoped-token"

[tokens.scope]
allowed_hosts = ["prod"]
allowed_commands = ["uptime", "ls *"]
denied_commands = ["rm *"]
"#,
            )
            .unwrap();

            tokio::runtime::Runtime::new().unwrap().block_on(async {
                let state = test_state(ExecutionLimitConfig::default());
                let mut headers = HeaderMap::new();
                headers.insert("authorization", "Bearer scoped-token".parse().unwrap());
                let auth = check_auth(&state, &headers).unwrap();
                assert!(auth.scope.is_some());

                authorize_command(
                    &auth.scope,
                    "mcp",
                    "prod",
                    &[],
                    None,
                    "uptime",
                    false,
                    None,
                    None,
                )
                .await
                .unwrap();

                let denied = authorize_command(
                    &auth.scope,
                    "mcp",
                    "prod",
                    &[],
                    None,
                    "cat /etc/passwd",
                    false,
                    None,
                    None,
                )
                .await
                .unwrap_err();
                assert_eq!(denied.0, StatusCode::FORBIDDEN);

                let denied_host = authorize_command(
                    &auth.scope,
                    "mcp",
                    "dev",
                    &[],
                    None,
                    "uptime",
                    false,
                    None,
                    None,
                )
                .await
                .unwrap_err();
                assert_eq!(denied_host.0, StatusCode::FORBIDDEN);
            })
        });
    }

    #[test]
    fn forward_add_body_accepts_minimal_and_legacy_shapes() {
        let minimal: ForwardAddBody = serde_json::from_value(serde_json::json!({
            "host": "fixture",
            "direction": "local",
            "bind_port": 0,
            "target_host": "127.0.0.1",
            "target_port": 8080
        }))
        .expect("the documented minimal body must deserialize");
        assert_eq!(minimal.host, "fixture");
        assert_eq!(minimal.bind_port, 0);

        let legacy = serde_json::json!({
            "id": Uuid::new_v4(),
            "host": "fixture",
            "direction": "remote",
            "bind_port": 9000,
            "target_host": "localhost",
            "target_port": 3000,
            "name": "legacy",
            "group_id": null,
            "via": null
        });
        let parsed: ForwardAddBody = serde_json::from_value(legacy)
            .expect("older full ForwardRule bodies must still deserialize");
        assert_eq!(parsed.host, "fixture");
        assert_eq!(parsed.target_port, 3000);
    }

    #[test]
    fn container_responses_report_a_reason_when_nothing_is_available() {
        let runtimes = container_runtimes_response(Vec::new());
        assert_eq!(runtimes["selected"], serde_json::Value::Null);
        let reason = runtimes["reason"].as_str().expect("reason for no runtime");
        assert!(!reason.is_empty());
        assert_eq!(runtimes["runtimes"], serde_json::json!([]));
        let containers = containers_response(Vec::new(), false, false);
        assert_eq!(containers["containers"], serde_json::json!([]));
        let reason = containers["reason"]
            .as_str()
            .expect("reason for no containers");
        assert!(!reason.is_empty());
        // A genuine empty list on an available runtime has no reason.
        let genuine = containers_response(Vec::new(), true, false);
        assert_eq!(genuine["reason"], serde_json::Value::Null);
    }

    #[test]
    fn health_declares_the_p1_contract_capabilities() {
        with_temp_config(|| {
            let body = tokio::runtime::Runtime::new()
                .unwrap()
                .block_on(health(Extension(host_privileges::LocalManagement(true))))
                .0;
            let capabilities = body["capabilities"]
                .as_array()
                .expect("health has a capabilities array");
            for expected in [
                "forwards.stats",
                "netcatty.import",
                "sftp.terminal.read",
                "sftp.terminal.resume",
                "sftp.content.bound_route",
                "webhook.test",
                "webhook.status",
            ] {
                assert!(
                    capabilities.iter().any(|value| value == expected),
                    "missing capability {expected}: {capabilities:?}"
                );
            }
        });
    }

    #[tokio::test]
    async fn netcatty_import_requires_the_unrestricted_admin_token() {
        let scoped = AuthContext {
            scope: Some(DaemonScope::default()),
            principal: [0; 32],
        };
        let result = import_netcatty(
            Extension(scoped),
            Json(NetcattyImportBody {
                path: "/tmp/backup.json".into(),
                dry_run: true,
                service: None,
                skip_credentials: false,
                incremental: false,
                expected_plan: None,
                selected_indices: None,
                overwrite_conflicts: vec![],
                copy_conflicts: vec![],
            }),
        )
        .await;
        let Err((status, Json(body))) = result else {
            panic!("scoped token unexpectedly reached the Netcatty importer");
        };
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(
            body.error,
            "this endpoint requires the unrestricted admin token"
        );
    }
}
