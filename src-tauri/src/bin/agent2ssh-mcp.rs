#![recursion_limit = "2048"]

use agent2ssh::approval::build_approval_context_with_effective_risk;
use agent2ssh::approval::{
    approval_list, approval_respond, check_approval_required, list_approval_policies,
};
use agent2ssh::core::exec_local_core_with_startup_info;
use agent2ssh::events::subscribe_events;
use agent2ssh::execution_control::command_authorization_target;
use agent2ssh::highlight::{
    delete_rule as delete_highlight_rule, insert_rule as insert_highlight_rule,
    list_rules as list_highlight_rules, regex_escape, reset_defaults as reset_highlight_rules,
    update_rule as update_highlight_rule,
};
use agent2ssh::local_exec::{
    LocalLaunchContext, LocalProgramError, LOCAL_ENVIRONMENT_INFO_CAPABILITY,
    LOCAL_EXEC_CWD_CAPABILITY, LOCAL_TASKS_CAPABILITY, RESIDENT_CWD_CAPABILITY,
};
use agent2ssh::notify::{load_webhook_config, save_webhook_config};
use agent2ssh::redaction::{
    delete_rule as delete_redact_rule, insert_rule as insert_redact_rule,
    list_rules as list_redact_rules, reset_default_rules, update_rule as update_redact_rule,
};
use agent2ssh::remote::{
    check_daemon_scope, check_daemon_version, diagnose_daemon, get_daemon, get_daemon_with_scope,
    get_daemons_unified_view, list_daemons_core, tags_for_remote_scope_check,
};
use agent2ssh::resident_session::{NAMESPACE_HEADER, REUSE_CAPABILITY};
use agent2ssh::risk_config::classify_with_user_rules;
use agent2ssh::ssh_algo::{reset_algo_prefs, save_algo_prefs, AlgoPrefsState, SshAlgoPrefs};
use agent2ssh::store::{audit_path, compute_metrics_trend, TrendPeriod};
use agent2ssh::{
    add_host_core, append_diagnostic_log, collect_health_snapshot, compare_exec_results,
    compare_ssh_configs, connect_host, disconnect_host, effective_command_risk, exec_multi_core,
    exec_multi_with_strategy, exec_ssh_core, export_audit_csv, export_audit_jsonl,
    export_team_config, export_to_ssh_config, forward_add_core, forward_list_core,
    forward_remove_core, import_ssh_config_core, import_team_config, list_active_connections,
    list_audit_core, list_hosts_core, list_playbooks_core, load_snippets, ping_hosts_core,
    preview_exec, preview_exec_multi, preview_team_config_import, remove_host_core, remove_snippet,
    run_playbook_core_with_source_and_approved_steps, session_close_core, session_list_core,
    session_open_core, session_read_core, session_write_core, sftp_ls_core_with_source,
    sftp_mkdir_core_with_source, sftp_remove_dir_all_core_with_source,
    sftp_remove_dir_core_with_source, sftp_remove_file_core_with_source,
    sftp_rename_core_with_source, sftp_stat_core_with_source, AuditFilter, ExecMultiBatchRequest,
    ExecMultiRequest, ExecRequest, ForwardDirection, HostProfile, RiskLevel, SftpDownloadRequest,
    SftpUploadRequest, TeamConfigExport,
};
use anyhow::Result;
use ipnet::IpNet;
use serde::{de::DeserializeOwned, Deserialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{self, BufRead, Write};
use std::net::IpAddr;

#[path = "agent2ssh_mcp/auth.rs"]
mod agent2ssh_mcp_auth;
#[path = "agent2ssh_mcp/catalog.rs"]
mod agent2ssh_mcp_catalog;
#[path = "agent2ssh_mcp/host_context.rs"]
mod agent2ssh_mcp_host_context;
#[path = "agent2ssh_mcp/output.rs"]
mod agent2ssh_mcp_output;
#[path = "agent2ssh_mcp/tools.rs"]
mod agent2ssh_mcp_tools;
#[path = "agent2ssh/host_context_client.rs"]
mod host_context_client;
#[path = "agent2ssh/privileged_task_client.rs"]
mod privileged_task_client;

use privileged_task_client::{ManagedTask, TaskClient, TaskError, TaskRead};

use agent2ssh_mcp_auth::{
    authorize_local_mcp_exec_request, authorize_local_mcp_exec_targets,
    authorize_local_mcp_operation, authorize_local_mcp_playbook_run,
};
use agent2ssh_mcp_tools::{McpTool, ToolCall};

const MCP_SERVER_NAME: &str = "agent2ssh-mcp";
const MCP_SERVER_VERSION: &str = env!("CARGO_PKG_VERSION");

/// JSON-RPC code for a tool that ran and failed. Anything carrying it is
/// answered as a tool result with `isError`, never as a JSON-RPC error.
const TOOL_FAILURE: i32 = -32000;

struct McpError {
    code: i32,
    message: String,
    /// A stable code for the failure, when the site that raised it knows one.
    /// `agent2ssh_mcp_output::classify` fills in the rest from the message.
    kind: Option<&'static str>,
    /// What the caller should do next, when that is known at the raising site.
    hint: Option<String>,
    /// Extra structured fields for the result — a timeout's partial output.
    details: Option<serde_json::Map<String, Value>>,
}

impl McpError {
    fn with_code(code: i32, message: impl ToString) -> Self {
        Self {
            code,
            message: message.to_string(),
            kind: None,
            hint: None,
            details: None,
        }
    }
    fn method_not_found(method: &str) -> Self {
        Self::with_code(-32601, format!("Method not found: {method}"))
    }
    /// A malformed request: the client, not the model, has to fix this one.
    fn invalid_params(msg: impl ToString) -> Self {
        Self::with_code(-32602, msg)
    }
    fn unknown_tool(name: &str) -> Self {
        Self::with_code(-32602, format!("Unknown tool: {name}"))
    }
    fn internal(msg: impl ToString) -> Self {
        Self::with_code(TOOL_FAILURE, msg)
    }
    /// The model passed arguments the tool cannot use. A tool failure, not a
    /// protocol error, so the model sees the message and can correct the call.
    fn invalid_args(msg: impl ToString) -> Self {
        Self::internal(msg).with_kind("invalid_arguments")
    }
    fn with_kind(mut self, kind: &'static str) -> Self {
        self.kind = Some(kind);
        self
    }
    fn with_hint(mut self, hint: impl ToString) -> Self {
        self.hint = Some(hint.to_string());
        self
    }
    fn with_details(mut self, details: serde_json::Map<String, Value>) -> Self {
        self.details = Some(details);
        self
    }
    /// True for a failure of the tool itself, as opposed to a request the
    /// server could not dispatch.
    fn is_tool_failure(&self) -> bool {
        self.code == TOOL_FAILURE
    }
}

impl From<TaskError> for McpError {
    fn from(error: TaskError) -> Self {
        Self::internal(error.message)
            .with_kind(error.code)
            .with_hint(error.hint)
            .with_details(error.details)
    }
}

const TIMEOUT_HINT_REMOTE: &str = "The remote process was not stopped and may still be running. \
     Retry with a larger timeout_secs, or start long work in the background \
     (nohup ... > /tmp/job.log 2>&1 &) and poll its log. Prefix a command with \
     `timeout <secs>` when it must not outlive the call.";
const TIMEOUT_HINT_LOCAL: &str = "The process was killed at the deadline. Retry with a larger \
     timeout_secs if the command simply needs longer.";

/// The partial output of a timed-out command as result fields.
fn timeout_details(
    timeout_secs: Option<u64>,
    stdout: &str,
    stderr: &str,
    process_stopped: bool,
) -> serde_json::Map<String, Value> {
    let mut details = serde_json::Map::new();
    details.insert("timed_out".to_string(), json!(true));
    if let Some(timeout_secs) = timeout_secs {
        details.insert("timeout_secs".to_string(), json!(timeout_secs));
    }
    details.insert("process_stopped".to_string(), json!(process_stopped));
    details.insert("stdout".to_string(), json!(stdout));
    details.insert("stderr".to_string(), json!(stderr));
    details
}

fn sftp_error_hint(code: &str, operation: Option<&str>) -> &'static str {
    match (code, operation) {
        ("sftp_connection_lost", Some("upload")) =>
            "The SFTP channel closed. Inspect the remote partial before retrying. For a staged, verified upload use managed=true without timeout_secs, then poll ssh_transfer with the returned transfer_id.",
        ("sftp_connection_lost", _) => "The SFTP connection closed. Check connectivity and the transfer state before retrying.",
        ("sftp_conflict", Some("write")) =>
            "Read the current file with ssh_sftp_read and review the changes. To replace it, pass the SHA-256 of the entire current file as expected_sha256 to ssh_sftp_write, not a single page digest. Use a new path to keep both versions.",
        ("sftp_conflict", _) => "Inspect the current remote metadata and content before retrying. Use a new destination if the original already exists.",
        _ => "Use a remote absolute path, or list '.' to inspect the remote starting directory.",
    }
}

impl From<anyhow::Error> for McpError {
    fn from(err: anyhow::Error) -> Self {
        if let Some(failure) = err.downcast_ref::<LocalProgramError>() {
            return local_program_failure(Self::internal(&err), failure);
        }
        // A timeout carries what the command printed before its deadline; keep
        // it instead of flattening the error to its sentence.
        if let Some(failure) = err.downcast_ref::<agent2ssh::SftpOperationError>() {
            let details = serde_json::to_value(failure)
                .ok()
                .and_then(|value| value.as_object().cloned())
                .unwrap_or_default();
            return Self::internal(&err)
                .with_kind(failure.code())
                .with_details(details)
                .with_hint(sftp_error_hint(failure.code(), Some(&failure.operation)));
        }
        if let Some(failure) = err.downcast_ref::<agent2ssh::ExecFailure>() {
            let details = serde_json::to_value(failure)
                .ok()
                .and_then(|value| value.as_object().cloned())
                .unwrap_or_default();
            let mut error = Self::internal(&err)
                .with_kind(failure.code())
                .with_details(details);
            if failure.outcome_unknown {
                error = error.with_hint(
                    "Remote outcome unknown. Inspect the target and ssh_audit before any retry.",
                );
            }
            return error;
        }
        if let Some(timed_out) = err.downcast_ref::<agent2ssh::ExecTimedOut>() {
            let mut details = timeout_details(
                Some(timed_out.timeout_secs),
                &timed_out.stdout,
                &timed_out.stderr,
                timed_out.process_stopped,
            );
            details.insert("truncated".into(), json!(timed_out.truncated));
            details.insert("dropped_bytes".into(), json!(timed_out.dropped_bytes));
            details.insert("outcome_unknown".into(), json!(!timed_out.process_stopped));
            return Self::internal(&err)
                .with_kind(agent2ssh::error_codes::ErrorCode::ExecTimeout.as_str())
                .with_hint(if timed_out.process_stopped {
                    TIMEOUT_HINT_LOCAL
                } else {
                    TIMEOUT_HINT_REMOTE
                })
                .with_details(details);
        }
        Self::internal(err)
    }
}

impl From<serde_json::Error> for McpError {
    fn from(err: serde_json::Error) -> Self {
        Self::internal(err)
    }
}

/// Reject a removal the caller did not confirm.
///
/// `required` only proves a key is present, so `"force": false` satisfies the
/// schema and would otherwise reach the writer as if it had been confirmed. The
/// check is repeated here rather than left to the daemon because the daemon is
/// only one of several writers.
fn require_force(args: &Value, consequence: &str) -> Result<(), McpError> {
    if args["force"].as_bool() == Some(true) {
        return Ok(());
    }
    Err(McpError::internal(format!(
        "force must be true to remove this rule: {consequence}"
    )))
}

/// The keyword to store, escaped when the caller asked for a literal one.
///
/// `is_regex: false` cannot express this: `normalize_rule` treats that field as
/// a migration input, escapes the keyword itself and writes `true` back, so a
/// literal rule has to be escaped at the call site instead of flagged.
fn maybe_escaped(value: &str, args: &Value) -> String {
    if args["literal"].as_bool() == Some(true) {
        regex_escape(value)
    } else {
        value.to_string()
    }
}

/// Point one algorithm list at the given value, reporting whether it was given.
///
/// Returning whether anything changed is what lets a call that named no list at
/// all be refused, instead of rewriting the file with what it already held.
fn apply_override(target: &mut String, value: Option<&str>) -> bool {
    match value {
        Some(value) => {
            *target = value.to_string();
            true
        }
        None => false,
    }
}

#[derive(Deserialize)]
struct DaemonIdBody {
    id: String,
}

#[derive(Deserialize)]
struct DaemonOutputBody {
    output: String,
}

#[derive(Deserialize)]
struct DaemonSessionListItem {
    id: String,
    host: String,
}

#[derive(Deserialize)]
struct DaemonForwardRule {
    id: uuid::Uuid,
    host: String,
    direction: ForwardDirection,
    bind_port: u16,
    target_host: String,
    target_port: u16,
}

enum DaemonAttempt<T> {
    Handled(T),
    Fallback,
}

fn mcp_source() -> String {
    std::env::var("AGENT2SSH_SOURCE")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "mcp".to_string())
}

fn annotate_batch_start_error(mut error: McpError, request_id: &Value) -> McpError {
    if error.kind == Some("work_result_unavailable")
        || error
            .details
            .as_ref()
            .is_some_and(|details| details.get("outcome_unknown") == Some(&json!(true)))
    {
        error
            .details
            .get_or_insert_with(Default::default)
            .insert("request_id".into(), request_id.clone());
        error.hint = Some("Do not replay this batch, even with the same request ID. Use ssh_task_list with batch_request_id for read-only recovery when supported; otherwise inspect tasks and audit. Expiry does not prove non-execution.".into());
    }
    error
}

fn mcp_host_tags(host: &str) -> Vec<String> {
    list_hosts_core()
        .unwrap_or_default()
        .into_iter()
        .find(|h| h.name == host)
        .map(|h| h.tags)
        .unwrap_or_default()
}

/// Both inventory tools select rows before formatting either MCP representation.
struct HostListFilter<'a> {
    host: Option<&'a str>,
    ip: Option<IpNet>,
    group: Option<&'a str>,
    keyword: Option<String>,
    group_names: HashMap<String, String>,
}

impl<'a> HostListFilter<'a> {
    // Inventory filters operate on configured literals only. Never resolve
    // hostnames or contact an SSH endpoint during discovery.
    fn address(value: &str) -> Option<IpAddr> {
        let value = value.trim();
        if let Some(inner) = value.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
            return inner.parse().ok().map(IpAddr::V6);
        }
        value.parse().ok()
    }

    fn network(value: &str) -> Result<IpNet, McpError> {
        let invalid = || {
            McpError::invalid_args("ip must be an IPv4 or IPv6 address or CIDR, e.g. 192.0.2.10, 192.0.2.0/24 or 2001:db8::/64")
        };
        let value = value.trim();
        let Some((address, prefix)) = value.split_once('/') else {
            return Self::address(value).map(IpNet::from).ok_or_else(invalid);
        };
        if address.trim() != address || !prefix.bytes().all(|b| b.is_ascii_digit()) {
            return Err(invalid());
        }
        let address = Self::address(address).ok_or_else(invalid)?;
        IpNet::new(address, prefix.parse().map_err(|_| invalid())?).map_err(|_| invalid())
    }

    fn parse(args: &'a Value) -> Result<Self, McpError> {
        let args = args.as_object().ok_or_else(|| {
            McpError::invalid_args(
                "Pass arguments as a JSON object with optional host, ip, group and keyword fields",
            )
        })?;
        let field = |key: &str| {
            args.get(key)
                .map(|value| {
                    value
                        .as_str()
                        .filter(|s| !s.trim().is_empty())
                        .ok_or_else(|| {
                            McpError::invalid_args(format!("{key} must be a non-empty string"))
                        })
                })
                .transpose()
        };
        Ok(Self {
            host: field("host")?,
            ip: field("ip")?.map(Self::network).transpose()?,
            group: field("group")?,
            keyword: field("keyword")?.map(|s| s.trim().to_lowercase()),
            group_names: HashMap::new(),
        })
    }

    fn needs_profile(&self) -> bool {
        self.ip.is_some() || self.group.is_some() || self.keyword.is_some()
    }

    fn local_hosts(&mut self) -> Result<Vec<HostProfile>, McpError> {
        let config = agent2ssh::store::load_config().map_err(McpError::from)?;
        self.group_names = config.groups.into_iter().map(|g| (g.id, g.name)).collect();
        Ok(config.hosts)
    }

    fn matches(&self, alias: &str, profile: Option<&HostProfile>) -> bool {
        let group_name = profile
            .and_then(|p| self.group_names.get(&p.group))
            .map(String::as_str);
        if self.host.is_some_and(|name| alias != name)
            || self.ip.is_some_and(|net| {
                profile
                    .and_then(|p| Self::address(&p.host))
                    .is_none_or(|address| !net.contains(&address))
            })
            || self.group.is_some_and(|group| {
                profile.is_none_or(|p| p.group != group && group_name != Some(group))
            })
        {
            return false;
        }
        let Some(keyword) = &self.keyword else {
            return true;
        };
        // Explicit fields only. Never match credentials, key paths or init commands.
        let contains = |s: &str| s.to_lowercase().contains(keyword);
        contains(alias)
            || profile.is_some_and(|p| {
                [
                    Some(p.host.as_str()),
                    Some(p.group.as_str()),
                    group_name,
                    p.user.as_deref(),
                    p.env.as_deref(),
                    p.role.as_deref(),
                    p.owner.as_deref(),
                ]
                .into_iter()
                .flatten()
                .any(contains)
                    || p.tags.iter().any(|tag| contains(tag))
            })
    }
}

fn local_daemon_client() -> std::result::Result<Option<(reqwest::Client, String, String)>, McpError>
{
    local_daemon_client_with_timeout(Some(std::time::Duration::from_secs(30)))
}

fn local_daemon_client_with_timeout(
    request_timeout: Option<std::time::Duration>,
) -> std::result::Result<Option<(reqwest::Client, String, String)>, McpError> {
    let (url, token) = get_daemon("localhost")
        .map_err(|e| McpError::internal(format!("local daemon lookup failed: {e}")))?;
    let Some(token) = token else {
        return Ok(None);
    };
    let mut builder =
        reqwest::Client::builder().connect_timeout(std::time::Duration::from_secs(10));
    if let Some(timeout) = request_timeout {
        builder = builder.timeout(timeout);
    }
    // Propagate the MCP process's correlation id so daemon-side logs for forwarded
    // requests stay linked to the originating agent operation.
    if let Some(trace_id) = agent2ssh::current_trace_id() {
        if let Ok(value) = reqwest::header::HeaderValue::from_str(&trace_id) {
            let mut headers = reqwest::header::HeaderMap::new();
            headers.insert("x-agent2ssh-trace-id", value);
            builder = builder.default_headers(headers);
        }
    }
    let client = builder.build().map_err(McpError::internal)?;
    Ok(Some((client, url.trim_end_matches('/').to_string(), token)))
}

fn response_preview(body: &str) -> String {
    let normalized = body
        .chars()
        .map(|ch| {
            if ch.is_control() && ch != '\n' && ch != '\t' {
                ' '
            } else {
                ch
            }
        })
        .collect::<String>()
        .trim()
        .to_string();
    const LIMIT: usize = 2048;
    if normalized.chars().count() <= LIMIT {
        return normalized;
    }
    let mut out = normalized.chars().take(LIMIT).collect::<String>();
    out.push_str("...");
    out
}

fn response_error(context: &str, status: reqwest::StatusCode, body: &str) -> McpError {
    let preview = response_preview(body);
    let remote_message = serde_json::from_str::<Value>(body).ok().and_then(|value| {
        value
            .get("error")
            .and_then(Value::as_str)
            .or_else(|| value.get("message").and_then(Value::as_str))
            .map(str::to_string)
    });
    let detail = remote_message
        .filter(|message| !message.trim().is_empty())
        .unwrap_or_else(|| {
            if preview.is_empty() {
                "<empty response body>".to_string()
            } else {
                preview
            }
        });
    let error = McpError::internal(format!("{context} returned HTTP {status}: {detail}"));
    if let Ok(body) = serde_json::from_str::<Value>(body) {
        if let Ok(failure) = serde_json::from_value::<LocalProgramError>(body["details"].clone()) {
            return local_program_failure(error, &failure);
        }
        match body["code"].as_str() {
            Some("resident_state_lost") => return error.with_kind("resident_state_lost"),
            Some("resident_reuse_conflict") => return error.with_kind("resident_reuse_conflict"),
            _ => {}
        }
        if body["code"] == "rate_limited" {
            let hint = match body["details"]["retry_after_secs"].as_u64() {
                Some(seconds) => format!("Wait {seconds}s for this rate window before retrying."),
                None => "Reduce the batch size to fit the rate limit.".to_owned(),
            };
            return error
                .with_kind("rate_limited")
                .with_hint(hint)
                .with_details(body["details"].as_object().cloned().unwrap_or_default());
        }
        if body["timed_out"] != true
            && agent2ssh::host_suggestions::is_host_not_found(body["code"].as_str(), &detail)
        {
            let details = body["details"].as_object().cloned().unwrap_or_default();
            let hint = details
                .get("host_suggestions")
                .cloned()
                .and_then(|value| {
                    serde_json::from_value::<agent2ssh::host_suggestions::HostSuggestions>(value)
                        .ok()
                })
                .map(|suggestions| suggestions.hint())
                .unwrap_or_else(|| {
                    "Call ssh_list_hosts on the daemon that rejected this host.".into()
                });
            return error
                .with_kind("host_not_found")
                .with_details(details)
                .with_hint(hint);
        }
        if let Some(details) = body["details"]
            .as_object()
            .filter(|details| details.contains_key("operation") && details.contains_key("path"))
        {
            let code = match body["code"].as_str() {
                Some("sftp_not_found") => "sftp_not_found",
                Some("sftp_permission_denied") => "sftp_permission_denied",
                Some("sftp_failure") => "sftp_failure",
                Some("sftp_bad_message") => "sftp_bad_message",
                Some("sftp_connection_lost") => "sftp_connection_lost",
                Some("sftp_unsupported") => "sftp_unsupported",
                Some("sftp_not_directory") => "sftp_not_directory",
                Some("sftp_conflict") => "sftp_conflict",
                Some("sftp_failed") => "sftp_failed",
                _ => agent2ssh::error_codes::code_for_message(&detail),
            };
            return error
                .with_kind(code)
                .with_details(details.clone())
                .with_hint(sftp_error_hint(code, body["details"]["operation"].as_str()));
        }
        match body["code"].as_str() {
            Some(code @ ("task_daemon_restarted" | "task_expired_or_unknown" | "task_request_conflict" | "task_receipt_unavailable"))
                if context == "local daemon /local-tasks" =>
            {
                let kind = match code {
                    "task_daemon_restarted" => "task_daemon_restarted",
                    "task_expired_or_unknown" => "task_expired_or_unknown",
                    "task_request_conflict" => "task_request_conflict",
                    _ => "task_receipt_unavailable",
                };
                return error.with_kind(kind)
                    .with_details(body["details"].as_object().cloned().unwrap_or_default())
                    .with_hint("Use local_task lookup with the original request ID. An unavailable receipt does not establish that the command failed to run.");
            }
            Some("task_daemon_restarted") => {
                return error.with_kind("task_daemon_restarted").with_hint(
                    "Remote outcome may be unknown; inspect the target before retrying.",
                )
            }
            Some("task_expired_or_unknown") => return error.with_kind("task_expired_or_unknown"),
            Some("task_request_conflict") => return error.with_kind("task_request_conflict"),
            Some("playbook_request_conflict") => return error.with_kind("playbook_request_conflict"),
            Some("playbook_run_unavailable") => return error.with_kind("playbook_run_unavailable").with_hint("Query the retained result or audit before retrying; the run ID must not be replayed."),
            Some("sftp_batch_conflict") => return error.with_kind("sftp_batch_conflict"),
            Some("sftp_batch_unavailable") => return error.with_kind("sftp_batch_unavailable").with_hint("Inspect the existing batch or audit; do not replay an unknown operation."),
            Some("invalid_arguments") => return error.with_kind("invalid_arguments"),
            Some("work_request_conflict") => return error.with_kind("work_request_conflict"),
            Some("work_result_unavailable") => return error.with_kind("work_result_unavailable").with_hint("The existing operation may have run; inspect its result or audit and do not replay automatically."),
            Some("batch_receipt_unavailable") | Some("batch_targets_unavailable") | Some("batch_receipt_unreadable") => return error.with_kind("batch_result_unavailable").with_hint("The batch outcome may be unknown; inspect tasks and audit. Do not replay with the same or a new request ID."),
            Some("work_receipt_unavailable") => return error.with_kind("work_receipt_unavailable"),
            Some("transfer_result_unavailable") => return error.with_kind("transfer_result_unavailable").with_details(body["details"].as_object().cloned().unwrap_or_default()),
            Some("session_limit") => return error.with_kind("session_limit").with_details(body["details"].as_object().cloned().unwrap_or_default()),
            _ => {}
        }
        if let Some(details) = body["details"]
            .as_object()
            .filter(|details| details.contains_key("dispatched"))
        {
            let code = match body["code"].as_str() {
                Some("remote_outcome_unknown") => "remote_outcome_unknown",
                Some("exec_cancelled") => "exec_cancelled",
                Some("remote_exit_signal") => "remote_exit_signal",
                Some("ssh_dispatch_failed") => "ssh_dispatch_failed",
                _ => agent2ssh::error_codes::code_for_message(&detail),
            };
            let mut error = error.with_kind(code).with_details(details.clone());
            if code == "remote_outcome_unknown" {
                error = error.with_hint(
                    "Remote outcome unknown. Inspect the target and ssh_audit before any retry.",
                );
            }
            return error;
        }
    }

    if serde_json::from_str::<Value>(body).is_err()
        && agent2ssh::host_suggestions::is_host_not_found(None, &detail)
    {
        return error
            .with_kind("host_not_found")
            .with_hint("Call ssh_list_hosts on the daemon that rejected this host.");
    }

    // The daemon's exec routes answer a timeout with the output captured before
    // the deadline (`ErrorBody` in the daemon); carry it through.
    let Some(body) = serde_json::from_str::<Value>(body)
        .ok()
        .filter(|value| value["timed_out"].as_bool() == Some(true))
    else {
        return error;
    };
    let process_stopped = body["process_stopped"].as_bool().unwrap_or(false);
    let mut details = timeout_details(
        None,
        body["partial_stdout"].as_str().unwrap_or_default(),
        body["partial_stderr"].as_str().unwrap_or_default(),
        process_stopped,
    );
    if let Some(extra) = body["details"].as_object() {
        details.extend(extra.clone());
    }
    error
        .with_kind(agent2ssh::error_codes::ErrorCode::ExecTimeout.as_str())
        .with_hint(if process_stopped {
            TIMEOUT_HINT_LOCAL
        } else {
            TIMEOUT_HINT_REMOTE
        })
        .with_details(details)
}

fn local_program_failure(error: McpError, failure: &LocalProgramError) -> McpError {
    let details = serde_json::to_value(failure)
        .ok()
        .and_then(|value| value.as_object().cloned())
        .unwrap_or_default();
    error.with_kind(failure.code.as_str()).with_details(details)
}

async fn response_text(
    response: reqwest::Response,
    context: &str,
) -> std::result::Result<String, McpError> {
    let status = response.status();
    let body = response
        .text()
        .await
        .map_err(|e| McpError::internal(format!("{context} response body read failed: {e}")))?;
    if !status.is_success() {
        return Err(response_error(context, status, &body));
    }
    Ok(body)
}

async fn response_json<T: DeserializeOwned>(
    response: reqwest::Response,
    context: &str,
) -> std::result::Result<T, McpError> {
    let status = response.status();
    let body = response
        .text()
        .await
        .map_err(|e| McpError::internal(format!("{context} response body read failed: {e}")))?;
    if !status.is_success() {
        return Err(response_error(context, status, &body));
    }
    serde_json::from_str(&body).map_err(|e| {
        let preview = response_preview(&body);
        let detail = if preview.is_empty() {
            "<empty response body>".to_string()
        } else {
            preview
        };
        McpError::internal(format!(
            "{context} returned invalid JSON (HTTP {status}): {e}; body: {detail}"
        ))
    })
}

fn can_fallback_session_error(body: &str) -> bool {
    body.contains("unknown session")
}

/// Send one request to the local daemon, if there is a daemon to receive it.
///
/// This is how an exec reaches the one place that can raise an approval card,
/// apply the execution gate and the rate limits, and see the connections the
/// daemon keeps open. Without it the in-process path below authorizes with no
/// approval handler, so any command an approval policy covers is a hard failure
/// that no person is ever asked about.
///
/// [`DaemonAttempt::Fallback`] means the daemon could not be reached *at all* —
/// no token, or the connection was refused — so nothing was sent and the caller
/// may do the work itself. It is deliberately not the answer to every failed
/// send: a connection that drops after the request went out may already have
/// started the command, and doing it again in this process would run it twice.
/// That case is an error that says so.
///
/// No overall HTTP deadline: the daemon owns the command's timeout and the
/// approval wait, and an approval may take longer than the command itself.
async fn daemon_request<T: DeserializeOwned>(
    method: reqwest::Method,
    segments: &[&str],
    body: Option<&Value>,
    context: &str,
) -> std::result::Result<DaemonAttempt<T>, McpError> {
    daemon_request_with_query(method, segments, body, context, &[]).await
}

async fn daemon_request_with_query<T: DeserializeOwned>(
    method: reqwest::Method,
    segments: &[&str],
    body: Option<&Value>,
    context: &str,
    query: &[(&str, &str)],
) -> std::result::Result<DaemonAttempt<T>, McpError> {
    let Some((client, base_url, token)) = local_daemon_client_with_timeout(None)? else {
        return Ok(DaemonAttempt::Fallback);
    };
    // Path segments are percent-encoded one by one: a host alias is user input.
    let mut url = reqwest::Url::parse(&base_url)
        .map_err(|e| McpError::internal(format!("invalid local daemon url: {e}")))?;
    url.path_segments_mut()
        .map_err(|_| McpError::internal("local daemon url cannot carry a path"))?
        .extend(segments);
    if !query.is_empty() {
        url.query_pairs_mut().extend_pairs(query.iter().copied());
    }
    let mut request = client.request(method, url).bearer_auth(token);
    if let Some(body) = body {
        request = request.json(body);
    }
    let response = match request.send().await {
        Ok(response) => response,
        Err(error) if error.is_connect() => return Ok(DaemonAttempt::Fallback),
        Err(error) => return Err(McpError::internal(format!(
            "local daemon {context} failed: {error}"
        ))
        .with_kind("daemon_error")
        .with_details(serde_json::Map::from_iter([(
            "outcome_unknown".into(),
            json!(true),
        )]))
        .with_hint(
            "The request may have reached the daemon and the command may already have run. \
                 Check ssh_audit before retrying.",
        )),
    };
    Ok(DaemonAttempt::Handled(
        response_json(response, &format!("local daemon {context}"))
            .await
            .map_err(|error| {
                if error.message.contains("response body read failed")
                    || error.message.contains("returned invalid JSON")
                {
                    error
                        .with_kind("daemon_error")
                        .with_details(serde_json::Map::from_iter([(
                            "outcome_unknown".into(),
                            json!(true),
                        )]))
                        .with_hint("The request may have run; check ssh_audit before retrying.")
                } else {
                    error
                }
            })?,
    ))
}

async fn require_daemon_feature(capability: &str) -> std::result::Result<(), McpError> {
    require_daemon_feature_if_reachable(capability)
        .await
        .map(|_| ())
}

/// A feature probe that distinguishes an unavailable daemon from one that
/// explicitly advertises the required feature.
async fn require_daemon_feature_if_reachable(
    capability: &str,
) -> std::result::Result<bool, McpError> {
    require_daemon_features_if_reachable([Some(capability), None]).await
}

async fn require_daemon_features_if_reachable<const N: usize>(
    required: [Option<&str>; N],
) -> std::result::Result<bool, McpError> {
    if required.iter().all(Option::is_none) {
        return Ok(true);
    }
    match daemon_request::<Value>(reqwest::Method::GET, &["health"], None, "/health").await? {
        DaemonAttempt::Fallback => Ok(false),
        DaemonAttempt::Handled(health) => {
            for capability in required.into_iter().flatten() {
                if !health["capabilities"]
                    .as_array()
                    .is_some_and(|caps| caps.iter().any(|cap| cap == capability))
                {
                    return Err(McpError::invalid_args(format!(
                        "daemon lacks {capability}; update it before sending this operation"
                    )));
                }
            }
            Ok(true)
        }
    }
}

fn optional_string_field<'a>(
    args: &'a Value,
    name: &str,
) -> std::result::Result<Option<&'a str>, McpError> {
    match &args[name] {
        Value::Null => Ok(None),
        Value::String(value) => Ok(Some(value)),
        _ => Err(McpError::invalid_args(format!("{name} must be a string"))),
    }
}

fn local_launch_context(args: &Value) -> std::result::Result<LocalLaunchContext, McpError> {
    serde_json::from_value(args.clone()).map_err(McpError::invalid_args)
}

async fn start_managed_transfer(mut body: Value) -> std::result::Result<Value, McpError> {
    require_daemon_feature("sftp.transfer_receipts").await?;
    if body["transfer_id"].is_null() {
        body["transfer_id"] = json!(uuid::Uuid::new_v4());
    }
    let id = body["transfer_id"]
        .as_str()
        .ok_or_else(|| McpError::invalid_args("transfer_id must be a UUID"))?
        .to_owned();
    uuid::Uuid::parse_str(&id).map_err(|_| McpError::invalid_args("transfer_id must be a UUID"))?;
    if let Some(path) = body["local_path"].as_str() {
        body["local_path"] = json!(std::path::absolute(agent2ssh::path_resolver::expand_tilde(
            path
        ))
        .map_err(McpError::internal)?);
    }
    body["source"] = json!(mcp_source());
    match daemon_request::<Value>(
        reqwest::Method::POST,
        &["transfers"],
        Some(&body),
        "/transfers",
    )
    .await
    .map_err(|mut error| {
        if error
            .details
            .as_ref()
            .is_some_and(|details| details.get("outcome_unknown") == Some(&json!(true)))
        {
            error
                .details
                .get_or_insert_with(Default::default)
                .insert("transfer_id".into(), json!(id));
            error.hint = Some(
                "Query ssh_transfer status with transfer_id before requesting another operation."
                    .into(),
            );
        }
        error
    })? {
        DaemonAttempt::Handled(result) => Ok(result),
        DaemonAttempt::Fallback => Err(McpError::invalid_args(
            "managed file transfers require a running daemon",
        )),
    }
}

/// Discover the ordinary SFTP contract before dispatch. An older daemon may
/// have the routes but ignore source/timeout fields; preserve the previous
/// in-process behavior in that case, before any file operation is sent.
async fn sftp_daemon_request(
    route: &str,
    args: &Value,
    source: &str,
) -> std::result::Result<DaemonAttempt<Value>, McpError> {
    let capability = match route {
        "file" => "sftp.file_ops",
        "read"
            if ["tail_bytes", "tail_lines", "start_line", "line_count"]
                .iter()
                .any(|key| args.get(key).is_some_and(|value| !value.is_null())) =>
        {
            "sftp.file_ops"
        }
        "write" if args["append"] == true || args["verify"] == true => "sftp.file_ops",
        "read" | "write" => "sftp.content",
        "entries" | "metadata" => "sftp.metadata",
        _ => "sftp.retained",
    };
    // Capability discovery is read-only and has no approval wait. A wedged
    // daemon must not leave a file tool waiting forever before dispatch.
    let discovery = tokio::time::timeout(
        std::time::Duration::from_secs(10),
        daemon_request::<Value>(reqwest::Method::GET, &["health"], None, "/health"),
    )
    .await
    .map_err(|_| {
        McpError::internal(
            "local daemon SFTP capability discovery timed out; no file operation was sent",
        )
        .with_kind("daemon_error")
    })??;
    match discovery {
        DaemonAttempt::Fallback => return Ok(DaemonAttempt::Fallback),
        DaemonAttempt::Handled(health) => {
            let Some(health) = health.as_object() else {
                return Err(McpError::internal(
                    "invalid daemon health result; no SFTP operation was sent",
                )
                .with_kind("daemon_error"));
            };
            match health.get("capabilities") {
                None => return Ok(DaemonAttempt::Fallback),
                Some(Value::Array(caps)) if caps.iter().all(Value::is_string) => {
                    if !caps.iter().any(|cap| cap == capability) {
                        return Ok(DaemonAttempt::Fallback);
                    }
                }
                _ => {
                    return Err(McpError::internal(
                        "invalid daemon capabilities; no SFTP operation was sent",
                    )
                    .with_kind("daemon_error"))
                }
            }
        }
    }
    let mut body = args.clone();
    body["source"] = json!(source);
    if let Some(path) = body["local_path"].as_str() {
        let expanded = agent2ssh::path_resolver::expand_tilde(path);
        let path = std::path::absolute(expanded).map_err(McpError::internal)?;
        body["local_path"] = json!(path);
    }
    let dispatched = daemon_request::<Value>(
        reqwest::Method::POST,
        &["sftp", route],
        Some(&body),
        &format!("/sftp/{route}"),
    )
    .await?;
    if let DaemonAttempt::Handled(payload) = &dispatched {
        if route == "file" {
            let action = args["action"].as_str().unwrap_or_default();
            let valid = payload["path"].is_string()
                && match action {
                    "home" | "resolve" => true,
                    "readlink" | "chmod" => serde_json::from_value::<
                        agent2ssh::types::SftpFileMetadata,
                    >(payload.clone())
                    .is_ok(),
                    "checksum" => payload["size"].is_u64() && payload["sha256"].is_string(),
                    "copy" => {
                        payload["target_path"].is_string()
                            && payload["size"].is_u64()
                            && payload["sha256"].is_string()
                            && payload["verified"] == true
                    }
                    "search" => payload["entries"].is_array() && payload["truncated"].is_boolean(),
                    _ => false,
                };
            if !valid {
                return Err(McpError::internal(
                    "local daemon returned an invalid SFTP file operation result",
                )
                .with_kind("daemon_error")
                .with_hint("The file operation may have run; check ssh_audit before retrying."));
            }
            return Ok(dispatched);
        }
        // A successful HTTP status alone is not evidence of a completed file
        // operation. A broken response is ambiguous and must never be replayed.
        match route {
            "read" => serde_json::from_value::<agent2ssh::types::SftpReadResult>(payload.clone())
                .map(|_| ()),
            "write" => serde_json::from_value::<agent2ssh::types::SftpWriteResult>(payload.clone())
                .map(|_| ()),
            "entries" => serde_json::from_value::<agent2ssh::types::SftpListPage>(payload.clone())
                .map(|_| ()),
            "metadata" => {
                serde_json::from_value::<agent2ssh::types::SftpFileMetadata>(payload.clone())
                    .map(|_| ())
            }
            "upload" | "download" => {
                serde_json::from_value::<agent2ssh::types::SftpResult>(payload.clone()).map(|_| ())
            }
            _ => {
                serde_json::from_value::<agent2ssh::types::ExecResult>(payload.clone()).map(|_| ())
            }
        }
        .map_err(|error| {
            McpError::internal(format!(
                "local daemon /sftp/{route} returned an invalid operation result: {error}"
            ))
            .with_kind("daemon_error")
            .with_hint("The request may have run; check ssh_audit before retrying.")
        })?;
    }
    Ok(dispatched)
}

/// Run one SSH exec for this machine: on the local daemon when it is running,
/// else in this process.
async fn exec_here(mut request: ExecRequest) -> std::result::Result<Value, McpError> {
    let body = serde_json::to_value(&request)?;
    if let DaemonAttempt::Handled(result) =
        daemon_request::<Value>(reqwest::Method::POST, &["exec"], Some(&body), "/exec").await?
    {
        return Ok(result);
    }
    let risk = authorize_local_mcp_exec_request(&mut request).await?;
    let result = exec_ssh_core(request)
        .await
        .map_err(|e| exec_failure(e, risk))?;
    Ok(serde_json::to_value(result)?)
}

/// Forward one local-execution request to the local daemon and return its JSON
/// response. These surfaces have no process-local fallback: the daemon is what
/// runs the gate chain through to an approval prompt, so when it is not
/// running the honest answer is an error naming that, never a weaker local
/// path. A `null` body means DELETE; anything else POSTs as JSON.
async fn resident_daemon_request(
    path: &str,
    body: &Value,
    context: &str,
) -> std::result::Result<Value, McpError> {
    // The daemon owns execution, shell warmup and approval deadlines. An HTTP
    // deadline cannot be inferred from timeout_secs alone: an approval may wait
    // longer than the command itself. Keep a bounded connection attempt, but
    // allow the daemon to return the command result or its own timeout error.
    let Some((client, base_url, token)) = local_daemon_client_with_timeout(None)? else {
        return Err(McpError::internal(format!(
            "{context} requires the agent2ssh daemon (agent2ssh-daemon), which is not running"
        ))
        .with_kind("daemon_unavailable")
        .with_hint(
            "Start it with `agent2ssh daemon start` (or open the desktop app), then retry.",
        ));
    };
    let request = if body.is_null() {
        client.delete(format!("{base_url}{path}"))
    } else {
        client.post(format!("{base_url}{path}")).json(body)
    };
    static NAMESPACE: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    let namespace = NAMESPACE.get_or_init(|| format!("mcp:{}", uuid::Uuid::new_v4()));
    let response = request
        .bearer_auth(token)
        .header(NAMESPACE_HEADER, namespace)
        .send()
        .await
        .map_err(|e| McpError::internal(format!("local daemon {context} failed: {e}")))?;
    response_json(response, &format!("local daemon {context}")).await
}

async fn try_daemon_session_open(
    host: &str,
    reuse: Option<&str>,
) -> std::result::Result<DaemonAttempt<Value>, McpError> {
    let source = mcp_source();
    if reuse.is_some() {
        match daemon_request::<Value>(reqwest::Method::GET, &["health"], None, "/health").await? {
            DaemonAttempt::Handled(health)
                if health["capabilities"]
                    .as_array()
                    .is_some_and(|caps| caps.iter().any(|cap| cap == "sessions.usage")) => {}
            _ => {
                return Err(McpError::invalid_args(
                    "session reuse requires a daemon with sessions.usage capability",
                ))
            }
        }
    }
    let body = json!({"host":host,"source":source,"reuse_session_id":reuse});
    match daemon_request::<DaemonIdBody>(
        reqwest::Method::POST,
        &["sessions"],
        Some(&body),
        "/sessions",
    )
    .await?
    {
        DaemonAttempt::Handled(body) => Ok(DaemonAttempt::Handled(
            json!({"session_id":body.id,"host":host,"backend":"daemon","source":source}),
        )),
        DaemonAttempt::Fallback if reuse.is_some() => Err(McpError::invalid_args(
            "daemon unavailable; existing session was not replaced",
        )),
        DaemonAttempt::Fallback => Ok(DaemonAttempt::Fallback),
    }
}

async fn try_daemon_gate_status() -> std::result::Result<Value, McpError> {
    let Some((client, base_url, token)) = local_daemon_client()? else {
        return Ok(json!({
            "reachable": false,
            "mode": "unknown",
            "error": "local daemon token not found"
        }));
    };
    let response = client
        .get(format!("{base_url}/gate"))
        .bearer_auth(token)
        .send()
        .await
        .map_err(|e| McpError::internal(format!("local daemon gate status failed: {e}")))?;
    let mut value: Value = response_json(response, "local daemon /gate").await?;
    if let Some(obj) = value.as_object_mut() {
        obj.insert("reachable".into(), Value::Bool(true));
    }
    Ok(value)
}

async fn try_daemon_session_write(
    session_id: &str,
    input: &str,
) -> std::result::Result<DaemonAttempt<Value>, McpError> {
    let Some((client, base_url, token)) = local_daemon_client()? else {
        return Ok(DaemonAttempt::Fallback);
    };
    let source = mcp_source();
    let response = match client
        .post(format!("{base_url}/sessions/{session_id}/write"))
        .bearer_auth(token)
        .json(&json!({ "input": input, "source": source }))
        .send()
        .await
    {
        Ok(response) => response,
        Err(_) => return Ok(DaemonAttempt::Fallback),
    };
    if !response.status().is_success() {
        let status = response.status();
        let body = response.text().await.map_err(|e| {
            McpError::internal(format!(
                "local daemon session write response body read failed: {e}"
            ))
        })?;
        if can_fallback_session_error(&body) {
            return Ok(DaemonAttempt::Fallback);
        }
        return Err(response_error("local daemon session write", status, &body));
    }
    let _ = response_text(response, "local daemon session write").await?;
    Ok(DaemonAttempt::Handled(
        json!({ "ok": true, "backend": "daemon", "source": source }),
    ))
}

async fn try_daemon_session_read(
    session_id: &str,
    timeout_ms: u64,
) -> std::result::Result<DaemonAttempt<Value>, McpError> {
    let Some((client, base_url, token)) = local_daemon_client()? else {
        return Ok(DaemonAttempt::Fallback);
    };
    let source = mcp_source();
    let response = match client
        .get(format!("{base_url}/sessions/{session_id}/read"))
        .query(&[
            ("timeout_ms", timeout_ms.to_string()),
            ("source", source.clone()),
        ])
        .bearer_auth(token)
        .send()
        .await
    {
        Ok(response) => response,
        Err(_) => return Ok(DaemonAttempt::Fallback),
    };
    if !response.status().is_success() {
        let status = response.status();
        let body = response.text().await.map_err(|e| {
            McpError::internal(format!(
                "local daemon session read response body read failed: {e}"
            ))
        })?;
        if can_fallback_session_error(&body) {
            return Ok(DaemonAttempt::Fallback);
        }
        return Err(response_error("local daemon session read", status, &body));
    }
    let body: DaemonOutputBody = response_json(response, "local daemon session read").await?;
    Ok(DaemonAttempt::Handled(
        json!({ "output": body.output, "backend": "daemon", "source": source }),
    ))
}

async fn try_daemon_session_close(
    session_id: &str,
) -> std::result::Result<DaemonAttempt<Value>, McpError> {
    let Some((client, base_url, token)) = local_daemon_client()? else {
        return Ok(DaemonAttempt::Fallback);
    };
    let source = mcp_source();
    let response = match client
        .delete(format!("{base_url}/sessions/{session_id}"))
        .query(&[("source", source.clone())])
        .bearer_auth(token)
        .send()
        .await
    {
        Ok(response) => response,
        Err(_) => return Ok(DaemonAttempt::Fallback),
    };
    if !response.status().is_success() {
        let status = response.status();
        let body = response.text().await.map_err(|e| {
            McpError::internal(format!(
                "local daemon session close response body read failed: {e}"
            ))
        })?;
        if can_fallback_session_error(&body) {
            return Ok(DaemonAttempt::Fallback);
        }
        return Err(response_error("local daemon session close", status, &body));
    }
    let _ = response_text(response, "local daemon session close").await?;
    Ok(DaemonAttempt::Handled(
        json!({ "closed": session_id, "backend": "daemon", "source": source }),
    ))
}

async fn try_daemon_session_list() -> std::result::Result<DaemonAttempt<Vec<Value>>, McpError> {
    let Some((client, base_url, token)) = local_daemon_client()? else {
        return Ok(DaemonAttempt::Fallback);
    };
    let response = match client
        .get(format!("{base_url}/sessions"))
        .bearer_auth(token)
        .send()
        .await
    {
        Ok(response) => response,
        Err(_) => return Ok(DaemonAttempt::Fallback),
    };
    let sessions: Vec<DaemonSessionListItem> =
        response_json(response, "local daemon /sessions").await?;
    Ok(DaemonAttempt::Handled(
        sessions
            .into_iter()
            .map(|s| json!({ "session_id": s.id, "host": s.host, "backend": "daemon" }))
            .collect(),
    ))
}

async fn try_daemon_forward_add(
    host: &str,
    direction: ForwardDirection,
    bind_port: u16,
    target_host: &str,
    target_port: u16,
) -> std::result::Result<DaemonAttempt<Value>, McpError> {
    let Some((client, base_url, token)) = local_daemon_client()? else {
        return Ok(DaemonAttempt::Fallback);
    };
    let response = match client
        .post(format!("{base_url}/forwards"))
        .bearer_auth(token)
        .json(&json!({
            "host": host,
            "direction": direction,
            "bind_port": bind_port,
            "target_host": target_host,
            "target_port": target_port,
        }))
        .send()
        .await
    {
        Ok(response) => response,
        Err(_) => return Ok(DaemonAttempt::Fallback),
    };
    let mut value: Value = response_json(response, "local daemon /forwards").await?;
    if let Some(obj) = value.as_object_mut() {
        obj.insert("backend".into(), Value::String("daemon".into()));
    }
    Ok(DaemonAttempt::Handled(value))
}

async fn try_daemon_forward_list() -> std::result::Result<DaemonAttempt<Vec<Value>>, McpError> {
    let Some((client, base_url, token)) = local_daemon_client()? else {
        return Ok(DaemonAttempt::Fallback);
    };
    let response = match client
        .get(format!("{base_url}/forwards"))
        .bearer_auth(token)
        .send()
        .await
    {
        Ok(response) => response,
        Err(_) => return Ok(DaemonAttempt::Fallback),
    };
    let rules: Vec<DaemonForwardRule> = response_json(response, "local daemon /forwards").await?;
    Ok(DaemonAttempt::Handled(
        rules
            .into_iter()
            .map(|rule| {
                json!({
                    "id": rule.id,
                    "host": rule.host,
                    "direction": rule.direction,
                    "bind_port": rule.bind_port,
                    "target_host": rule.target_host,
                    "target_port": rule.target_port,
                    "backend": "daemon",
                    // Owned by the daemon, so it outlives the caller. `backend`
                    // already distinguished the two, but a caller reading the
                    // array had to know that "process" means the tunnel dies with
                    // the MCP server; this states it instead of implying it.
                    "durable": true,
                })
            })
            .collect(),
    ))
}

async fn try_daemon_forward_remove(
    id: uuid::Uuid,
) -> std::result::Result<DaemonAttempt<Value>, McpError> {
    let Some((client, base_url, token)) = local_daemon_client()? else {
        return Ok(DaemonAttempt::Fallback);
    };
    let response = match client
        .delete(format!("{base_url}/forwards/{id}"))
        .bearer_auth(token)
        .send()
        .await
    {
        Ok(response) => response,
        Err(_) => return Ok(DaemonAttempt::Fallback),
    };
    let _ = response_text(response, "local daemon forward remove").await?;
    Ok(DaemonAttempt::Handled(
        json!({ "removed": id.to_string(), "backend": "daemon" }),
    ))
}

#[tokio::main]
async fn main() -> Result<()> {
    agent2ssh::install_panic_hook("mcp");
    agent2ssh::seed_trace_id_from_env();
    // K1: migrate any legacy plaintext passwords into the app-managed encrypted store (no-op once clean).
    if let Err(e) = agent2ssh::migrate_plaintext_secrets() {
        eprintln!("warning: secret migration skipped: {e}");
    }

    let mut args = std::env::args().skip(1);
    if let Some(arg) = args.next() {
        match arg.as_str() {
            "-V" | "--version" => {
                println!("{MCP_SERVER_NAME} {MCP_SERVER_VERSION}");
                return Ok(());
            }
            "-h" | "--help" => {
                println!("{MCP_SERVER_NAME} {MCP_SERVER_VERSION}");
                println!("Agent2SSH MCP stdio server");
                println!();
                println!("Usage: {MCP_SERVER_NAME}");
                println!();
                println!("Configure this binary as an MCP stdio server in your agent client.");
                println!("It reads newline-delimited JSON-RPC requests from stdin and writes responses to stdout.");
                println!("Use tools/list after initialize to discover available ssh_* tools.");
                return Ok(());
            }
            other => {
                eprintln!("unknown argument: {other}");
                eprintln!("Run '{MCP_SERVER_NAME} --help' for usage.");
                std::process::exit(2);
            }
        }
    }

    if let Err(e) = agent2ssh::verify_mcp_binding_from_env() {
        // Exiting here used to leave the client with "server failed to start"
        // and the reason on a stderr nobody reads. Serve the handshake instead
        // and refuse every tool call with the reason: nothing runs unbound, and
        // the model can tell the user what to fix.
        let message = format!("MCP binding authentication failed: {e}");
        let _ = append_diagnostic_log("error", "mcp", &message, None);
        eprintln!("{message}");
        let _ = BINDING_FAILURE.set(message);
    }

    serve_stdio().await;
    Ok(())
}

/// Why this process may not run tools, when the MCP binding did not verify.
static BINDING_FAILURE: std::sync::OnceLock<String> = std::sync::OnceLock::new();

fn binding_failure() -> Option<McpError> {
    BINDING_FAILURE.get().map(|message| {
        McpError::internal(message)
            .with_kind("binding_invalid")
            .with_hint(
                "No tool can run until the binding is repaired. Ask the user to re-register \
                 this client — `agent2ssh integrate list` shows client ids, \
                 `agent2ssh integrate add <client>` rewrites the entry — and then restart the \
                 MCP server.",
            )
    })
}

/// Persist a failure so it is observable in app.log, not only by the caller.
fn log_failure(request: &Value, error: &McpError) {
    let method = request.get("method").and_then(Value::as_str).unwrap_or("");
    let tool = request
        .get("params")
        .and_then(|params| params.get("name"))
        .and_then(Value::as_str);
    let _ = append_diagnostic_log(
        "error",
        "mcp",
        &error.message,
        Some(json!({ "method": method, "tool": tool, "code": error.code })),
    );
}

/// Write one JSON-RPC message as a line. The stdout lock is held for the whole
/// line, so concurrent tool calls cannot interleave their responses.
fn write_message(message: &Value) -> bool {
    let mut stdout = io::stdout().lock();
    writeln!(stdout, "{message}").is_ok() && stdout.flush().is_ok()
}

async fn respond(request: Value, id: Value) {
    let response = match handle_request(&request).await {
        Ok(result) => json!({ "jsonrpc": "2.0", "id": id, "result": result }),
        Err(error) => {
            log_failure(&request, &error);
            json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": error.code, "message": error.message }
            })
        }
    };
    write_message(&response);
}

/// The stdio loop.
///
/// Requests used to be handled one at a time, so a single slow command held up
/// every other call — including `ping` — until it returned. Now a `tools/call`
/// runs as its own task: calls a harness issues in parallel run in parallel,
/// and `notifications/cancelled` can release one that is no longer wanted.
/// Everything else is answered inline, in arrival order, because those answers
/// are immediate and a client may rely on `initialize` coming back first.
async fn serve_stdio() {
    // Reading stdin blocks, so it gets a thread; the channel closing is EOF.
    let (lines_tx, mut lines) = tokio::sync::mpsc::unbounded_channel::<String>();
    std::thread::spawn(move || {
        for line in io::stdin().lock().lines() {
            let Ok(line) = line else { break };
            if lines_tx.send(line).is_err() {
                break;
            }
        }
    });

    let mut calls = tokio::task::JoinSet::new();
    // Request id (as JSON text) → the handle that cancels it, and task → the
    // id to answer for if the task dies without answering.
    let mut cancel_by_request: HashMap<String, tokio::task::AbortHandle> = HashMap::new();
    let mut request_by_task: HashMap<tokio::task::Id, Value> = HashMap::new();
    let mut stdin_open = true;

    while stdin_open || !calls.is_empty() {
        tokio::select! {
            line = lines.recv(), if stdin_open => {
                let Some(line) = line else {
                    // EOF: stop reading, but let calls already running answer.
                    stdin_open = false;
                    continue;
                };
                if line.trim().is_empty() {
                    continue;
                }
                let request: Value = match serde_json::from_str(&line) {
                    Ok(request) => request,
                    Err(error) => {
                        // One unparseable line must not take the server down
                        // with every session and forward it holds.
                        write_message(&json!({
                            "jsonrpc": "2.0",
                            "id": null,
                            "error": { "code": -32700, "message": format!("Parse error: {error}") }
                        }));
                        continue;
                    }
                };
                let method = request.get("method").and_then(Value::as_str).unwrap_or("");
                let Some(id) = request.get("id").cloned() else {
                    // A notification never gets a response. The one acted on
                    // is a cancellation: drop the call so its answer is not
                    // sent. Work already handed to a blocking thread (an SSH
                    // exec) still runs to its own deadline and is audited.
                    if method == "notifications/cancelled" {
                        let cancelled = request
                            .get("params")
                            .and_then(|params| params.get("requestId"))
                            .map(Value::to_string);
                        if let Some(handle) =
                            cancelled.and_then(|key| cancel_by_request.remove(&key))
                        {
                            handle.abort();
                        }
                    }
                    continue;
                };
                if method == "tools/call" {
                    let handle = calls.spawn(respond(request, id.clone()));
                    cancel_by_request.insert(id.to_string(), handle.clone());
                    request_by_task.insert(handle.id(), id);
                } else {
                    respond(request, id).await;
                }
            }
            Some(finished) = calls.join_next_with_id(), if !calls.is_empty() => {
                let (task, panicked) = match finished {
                    Ok((task, ())) => (task, false),
                    Err(error) => (error.id(), error.is_panic()),
                };
                let Some(id) = request_by_task.remove(&task) else { continue };
                cancel_by_request.remove(&id.to_string());
                if panicked {
                    // The panic hook has recorded it; the caller still needs
                    // an answer or it waits forever.
                    write_message(&json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "error": { "code": -32603, "message": "internal error: the tool call panicked" }
                    }));
                }
            }
        }
    }
}

/// MCP revisions this server speaks, newest first.
///
/// What this server sends that is newer than the oldest of them is additive and
/// ignored by a client that does not know it: `structuredContent` and
/// `isError` on results, `annotations` on tools, `instructions` on `initialize`.
const SUPPORTED_PROTOCOL_VERSIONS: &[&str] = &["2025-06-18", "2025-03-26", "2024-11-05"];

/// The revision to answer `initialize` with: the client's own when this server
/// speaks it, else the newest it does. The client then decides whether it can
/// work with that — the protocol's negotiation, rather than answering every
/// client with one fixed revision whatever it asked for.
fn negotiate_protocol_version(requested: Option<&str>) -> &'static str {
    requested
        .and_then(|requested| {
            SUPPORTED_PROTOCOL_VERSIONS
                .iter()
                .find(|supported| **supported == requested)
        })
        .copied()
        .unwrap_or(SUPPORTED_PROTOCOL_VERSIONS[0])
}

async fn handle_request(request: &Value) -> std::result::Result<Value, McpError> {
    let method = request
        .get("method")
        .and_then(Value::as_str)
        .ok_or_else(|| McpError::with_code(-32600, "missing method"))?;

    match method {
        "initialize" => Ok(json!({
            "protocolVersion": negotiate_protocol_version(
                request
                    .get("params")
                    .and_then(|params| params.get("protocolVersion"))
                    .and_then(Value::as_str),
            ),
            "capabilities": { "tools": {"listChanged": true}, "resources": {} },
            "serverInfo": { "name": MCP_SERVER_NAME, "version": MCP_SERVER_VERSION },
            "instructions": agent2ssh_mcp_tools::server_instructions()
        })),
        "ping" => Ok(json!({})),
        "resources/list" => Ok(json!({ "resources": [] })),
        "resources/templates/list" => Ok(json!({ "resourceTemplates": [] })),
        "tools/list" => Ok(json!({ "tools": agent2ssh_mcp_tools::tools_list() })),
        "tools/call" => {
            let params = request
                .get("params")
                .ok_or_else(|| McpError::invalid_params("missing params"))?;
            let name = params
                .get("name")
                .and_then(Value::as_str)
                .ok_or_else(|| McpError::invalid_params("missing tool name"))?;
            let args = params
                .get("arguments")
                .cloned()
                .unwrap_or_else(|| json!({}));
            let inline_cap = agent2ssh_mcp_output::inline_output_cap(&args);
            let outcome = match binding_failure() {
                // An unbound server still answers the handshake, so the client
                // connects and the model is told what to fix; it runs nothing.
                Some(failure) => Err(failure),
                None => match agent2ssh_mcp_tools::resolve_tool_call(name, args) {
                    Ok(call) => call_tool(call).await,
                    Err(error) => Err(error),
                },
            };
            match outcome {
                Ok(result) => Ok(result),
                // A tool that failed is a *result* the model reads and can act
                // on. Only a request the server could not dispatch at all — an
                // unknown tool — stays a JSON-RPC error.
                Err(error) if error.is_tool_failure() => {
                    log_failure(request, &error);
                    Ok(agent2ssh_mcp_output::tool_failure(&error, inline_cap))
                }
                Err(error) => Err(error),
            }
        }
        other => Err(McpError::method_not_found(other)),
    }
}

/// An exec failure with the risk verdict appended, keeping whatever structure
/// the error carried (a timeout's partial output).
fn exec_failure(error: anyhow::Error, risk: RiskLevel) -> McpError {
    let mut failure = McpError::from(error);
    failure.message = format!("{} (risk_level={risk})", failure.message);
    failure
}

async fn submit_managed_task(args: &Value, wait: bool) -> std::result::Result<Value, McpError> {
    let mut body = args.clone();
    let body = body
        .as_object_mut()
        .ok_or_else(|| McpError::invalid_args("arguments must be an object"))?;
    body.remove("privileged");
    body.remove("output_format");
    if body
        .remove("daemon_alias")
        .is_some_and(|alias| alias.as_str() != Some("localhost"))
    {
        return Err(TaskError::unsupported_local_only().into());
    }
    let request: agent2ssh::privilege_contract::PrivilegedTaskRequestV1 =
        serde_json::from_value(Value::Object(std::mem::take(body)))
            .map_err(|_| McpError::invalid_args(
                "Invalid managed task arguments. Supply host, command and request_id; method is sudo or su. Managed tasks accept no force, stdin, credentials or answers."
            ))?;
    let task = TaskClient::local()?.submit(&request, wait).await?;
    if wait {
        if let Some(error) = task.failure() {
            return Err(error.into());
        }
    }
    Ok(task.into_payload())
}

fn project_managed_task(value: Value) -> std::result::Result<Value, McpError> {
    if ManagedTask::is_managed(&value) {
        return ManagedTask::parse(&value)
            .map(ManagedTask::into_payload)
            .ok_or_else(|| {
                TaskError::unknown_task(value["task_id"].as_str().unwrap_or_default()).into()
            });
    }
    Ok(value)
}

async fn call_tool(call: ToolCall) -> std::result::Result<Value, McpError> {
    let args = call.args;
    let tool = call.tool;
    if tool.is_host_context() {
        return agent2ssh_mcp_host_context::call(tool, args).await;
    }
    let inline_cap = agent2ssh_mcp_output::inline_output_cap(&args);
    let output_format = agent2ssh_mcp_output::OutputFormat::from_args(&args)?;
    let payload = match tool {
        McpTool::SshLoadTools => {
            let (result, changed) = agent2ssh_mcp_tools::load_tools(&args)?;
            if changed {
                let _ = write_message(
                    &json!({"jsonrpc":"2.0","method":"notifications/tools/list_changed"}),
                );
            }
            result
        }
        McpTool::SshTaskStartMulti => {
            require_daemon_feature("exec.multi_task_receipts").await?;
            let mut body = args.clone();
            body["source"] = json!(mcp_source());
            if body["request_id"].is_null() {
                body["request_id"] = json!(uuid::Uuid::new_v4().to_string());
            }
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["tasks", "multi"],
                Some(&body),
                "/tasks/multi",
            )
            .await
            .map_err(|error| annotate_batch_start_error(error, &body["request_id"]))?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    return Err(McpError::invalid_args(
                        "multi-host SSH tasks require a running daemon",
                    ))
                }
            }
        }
        McpTool::SshTransfer => {
            let action = args["action"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("action required"))?;
            let body = args.clone();
            let result = match action {
                "list" => {
                    daemon_request::<Value>(
                        reqwest::Method::GET,
                        &["transfers"],
                        None,
                        "/transfers",
                    )
                    .await?
                }
                "start" => {
                    let value = start_managed_transfer(body).await?;
                    DaemonAttempt::Handled(value)
                }
                "status" | "pause" | "resume" => {
                    let id = args["transfer_id"]
                        .as_str()
                        .ok_or_else(|| McpError::invalid_args("transfer_id required"))?;
                    if action == "status" {
                        daemon_request(
                            reqwest::Method::GET,
                            &["transfers", id],
                            None,
                            "/transfers/status",
                        )
                        .await?
                    } else {
                        daemon_request(
                            reqwest::Method::POST,
                            &["transfers", id, action],
                            None,
                            "/transfers/control",
                        )
                        .await?
                    }
                }
                _ => {
                    return Err(McpError::invalid_args(
                        "action must be start, list, status, pause or resume",
                    ))
                }
            };
            match result {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    return Err(McpError::invalid_args(
                        "managed SFTP transfers require a running daemon",
                    ))
                }
            }
        }
        McpTool::SshTaskList if args.get("batch_request_id").is_some() => {
            let id = args["batch_request_id"]
                .as_str()
                .filter(|id| !id.trim().is_empty() && id.len() <= 128)
                .ok_or_else(|| McpError::invalid_args("batch_request_id must be 1–128 bytes"))?;
            let source = match args.get("batch_source") {
                Some(value) => value
                    .as_str()
                    .filter(|s| !s.trim().is_empty())
                    .ok_or_else(|| {
                        McpError::invalid_args("batch_source must be a non-empty string")
                    })?
                    .to_string(),
                None => mcp_source(),
            };
            require_daemon_feature("exec.tasks.batch_lookup").await.map_err(|error|
                error.with_hint("Read-only batch lookup is unavailable. Inspect retained tasks and audit; the outcome may be unknown. Do not replay."))?;
            match daemon_request_with_query::<Value>(reqwest::Method::GET, &["tasks", "batches", id], None,
                "/tasks/batches", &[("source", source.as_str())]).await.map_err(|error|
                    error.with_hint("Read-only lookup failed; the previous batch outcome may be unknown. Inspect tasks and audit; do not replay."))? {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => return Err(McpError::internal("Read-only batch lookup requires a running daemon; outcome may be unknown. Do not replay.").with_kind("daemon_unavailable")),
            }
        }
        McpTool::SshTaskList if args.get("batch_source").is_some() => {
            return Err(McpError::invalid_args(
                "batch_source requires batch_request_id",
            ));
        }
        McpTool::SshTaskStart if args["privileged"] == true => {
            submit_managed_task(&args, false).await?
        }
        McpTool::SshTaskStart => {
            let capability = tokio::time::timeout(
                std::time::Duration::from_secs(10),
                daemon_request::<Value>(reqwest::Method::GET, &["health"], None, "/health"),
            )
            .await
            .map_err(|_| {
                McpError::internal(
                    "daemon task capability discovery timed out; no command dispatched",
                )
            })??;
            match capability {
                DaemonAttempt::Handled(health) if health["capabilities"].as_array().is_some_and(|caps| caps.iter().any(|cap| cap == "exec.tasks")) => {},
                _ => return Err(McpError::internal("start requires a running daemon with exec.tasks capability; upgrade/start the daemon").with_kind("daemon_unavailable")),
            }
            let mut body = args.clone();
            if let Some(fields) = body.as_object_mut() {
                fields.remove("privileged");
            }
            body["source"] = json!(mcp_source());
            match daemon_request::<Value>(reqwest::Method::POST, &["tasks"], Some(&body), "/tasks")
                .await?
            {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => {
                    return Err(McpError::internal(
                        "SSH tasks require a running daemon with exec.tasks capability",
                    )
                    .with_kind("daemon_unavailable"));
                }
            }
        }
        McpTool::SshTaskList if args.get("request_id").is_some() => {
            let request_id = args["request_id"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("request_id must be a string"))?;
            TaskClient::lookup(request_id, "mcp").await?.into_payload()
        }
        McpTool::SshTaskList => {
            let mut value = TaskClient::local()?.list(None).await?;
            if let Some(tasks) = value["tasks"].as_array_mut() {
                let projected = std::mem::take(tasks)
                    .into_iter()
                    .map(project_managed_task)
                    .collect::<std::result::Result<Vec<_>, _>>()?;
                *tasks = projected;
            }
            value
        }
        McpTool::SshTaskPoll
        | McpTool::SshTaskStatus
        | McpTool::SshTaskStop
        | McpTool::SshTaskResult => {
            let id = args["task_id"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("task_id must be a string"))?;
            let read = match tool {
                McpTool::SshTaskStatus => TaskRead::Status,
                McpTool::SshTaskResult => TaskRead::Result,
                McpTool::SshTaskStop => TaskRead::Stop,
                _ => {
                    let read_number = |key: &str, default: u64| {
                        args.get(key).map(|value| value.as_u64().ok_or_else(||
                            McpError::invalid_args("Task output offsets and max_bytes must be non-negative integers.")))
                            .unwrap_or(Ok(default))
                    };
                    let max_bytes = read_number("max_bytes", 16384)?;
                    if !(1..=65536).contains(&max_bytes) {
                        return Err(McpError::invalid_args(
                            "max_bytes must be 1–65536 per stream",
                        ));
                    }
                    TaskRead::Poll {
                        stdout_offset: read_number("stdout_offset", 0)?,
                        stderr_offset: read_number("stderr_offset", 0)?,
                        max_bytes,
                    }
                }
            };
            project_managed_task(TaskClient::local()?.task(id, read).await?)?
        }
        McpTool::SshImportConfig => {
            let path = args["path"].as_str();
            serde_json::to_value(import_ssh_config_core(path).map_err(McpError::from)?)?
        }
        McpTool::SshListHosts => {
            let mut filter = HostListFilter::parse(&args)?;
            let hosts = if let Some(alias) = args["daemon_alias"]
                .as_str()
                .filter(|alias| *alias != "localhost")
            {
                let (url, token, scope) =
                    get_daemon_with_scope(alias).map_err(McpError::internal)?;
                let token = token.ok_or_else(|| {
                    McpError::internal(format!("no token configured for daemon '{alias}'"))
                })?;
                agent2ssh::remote::remote_hosts(&url, &token)
                    .await
                    .map_err(McpError::internal)?
                    .into_iter()
                    .filter(|host| {
                        scope.as_ref().is_none_or(|scope| {
                            agent2ssh::remote::daemon_scope_allows_host(
                                scope, &host.name, &host.tags,
                            )
                        })
                    })
                    .collect::<Vec<_>>()
            } else {
                filter.local_hosts()?
            };
            let hosts: Vec<_> = hosts
                .into_iter()
                .filter(|row| filter.matches(&row.name, Some(row)))
                .map(HostProfile::redacted_for_transport)
                .collect();
            let summaries =
                host_context_client::list_summaries(args["daemon_alias"].as_str(), &hosts).await;
            host_context_client::list_payload(&hosts, &summaries)?
        }
        McpTool::SshHostInfo
        | McpTool::SshHostUpdate
        | McpTool::SshMemorySearch
        | McpTool::SshMemoryRead
        | McpTool::SshMemoryWrite
        | McpTool::SshMemoryHistory => unreachable!("host context tools are dispatched above"),
        McpTool::SshListDaemons => {
            serde_json::to_value(list_daemons_core().map_err(McpError::from)?)?
        }
        McpTool::SshAddHost => {
            let host: HostProfile = serde_json::from_value(args).map_err(McpError::internal)?;
            serde_json::to_value(
                add_host_core(host)
                    .map_err(McpError::from)?
                    .redacted_for_transport(),
            )?
        }
        McpTool::SshRemoveHost => {
            let host_name = args["name"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("name required"))?;
            remove_host_core(host_name).map_err(McpError::from)?;
            json!({ "removed": host_name })
        }
        McpTool::SshPing => {
            let hosts: Vec<String> = args["hosts"]
                .as_array()
                .ok_or_else(|| McpError::invalid_args("hosts array required"))?
                .iter()
                .filter_map(|v| v.as_str().map(str::to_string))
                .collect();
            let timeout_secs = args["timeout_secs"].as_u64();
            serde_json::to_value(ping_hosts_core(hosts, timeout_secs).await)?
        }
        McpTool::SshExec if args["privileged"] == true => submit_managed_task(&args, true).await?,
        McpTool::SshExec => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?
                .to_string();
            let command = args["command"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("command required"))?
                .to_string();
            let force = args["force"].as_bool().unwrap_or(false);
            let timeout_secs = args["timeout_secs"].as_u64();
            let stdin = args["stdin"].as_str().map(str::to_string);
            let daemon_alias = args["daemon_alias"].as_str().map(str::to_string);
            let reason = args["reason"].as_str().map(str::to_string);
            let change_id = args["change_id"].as_str().map(str::to_string);
            let side_effect = args["side_effect"].as_str().map(str::to_string);

            // `max_output_bytes` bounds what the result carries inline; core
            // keeps its own larger capture so the spilled file has the rest.
            let max_output_bytes = agent2ssh_mcp_output::capture_cap(inline_cap);
            let request = ExecRequest {
                host,
                command,
                force,
                timeout_secs,
                stdin,
                max_output_bytes,
                reason,
                change_id,
                side_effect,
                source: Some(mcp_source()),
            };

            // If daemon_alias is set and not "localhost", forward to remote daemon
            if let Some(ref alias) = daemon_alias {
                if alias != "localhost" {
                    let (url, remote_token, scope) = get_daemon_with_scope(alias)
                        .map_err(|e| McpError::internal(format!("daemon lookup failed: {e}")))?;
                    let token = remote_token.ok_or_else(|| {
                        McpError::internal(format!("no token configured for daemon '{alias}'"))
                    })?;
                    let local_tags = mcp_host_tags(&request.host);
                    let remote_tags = tags_for_remote_scope_check(
                        &scope,
                        &url,
                        &token,
                        &request.host,
                        local_tags,
                    )
                    .await
                    .map_err(|error| {
                        if let Some(missing) =
                            error.downcast_ref::<agent2ssh::host_suggestions::RemoteUnknownHost>()
                        {
                            McpError::internal(&error)
                                .with_kind("host_not_found")
                                .with_details(serde_json::Map::from_iter([(
                                    "host_suggestions".into(),
                                    json!(missing.suggestions),
                                )]))
                                .with_hint(missing.suggestions.hint_with_lookup(&format!(
                                    "ssh_list_hosts with daemon_alias={alias:?}"
                                )))
                        } else {
                            McpError::internal(error)
                        }
                    })?;
                    check_daemon_scope(&scope, &request.host, &remote_tags, &request.command)
                        .map_err(McpError::internal)?;

                    let client = reqwest::Client::builder()
                        .timeout(std::time::Duration::from_secs(
                            request.timeout_secs.unwrap_or(60) + 10,
                        ))
                        .build()
                        .map_err(McpError::internal)?;

                    let resp = client
                        .post(format!("{}/exec", url.trim_end_matches('/')))
                        .bearer_auth(&token)
                        .json(&request)
                        .send()
                        .await
                        .map_err(|e| McpError::internal(format!("remote exec failed: {e}")))?;

                    let context = format!("remote daemon '{alias}' /exec");
                    let result: agent2ssh::types::ExecResult =
                        match response_json(resp, &context).await {
                            Ok(result) => result,
                            Err(mut error) if error.kind == Some("host_not_found") => {
                                if let Some(details) = error.details.as_mut() {
                                    details.remove("host_suggestions");
                                }
                                let lookup = format!("ssh_list_hosts with daemon_alias={alias:?}");
                                error.hint =
                                    Some(format!("Use {lookup} to find the configured alias."));
                                if let Some(suggestions) =
                                    agent2ssh::host_suggestions::remote_suggestions(
                                        &client,
                                        &url,
                                        &token,
                                        &request.host,
                                        |host| {
                                            scope.as_ref().is_none_or(|scope| {
                                                agent2ssh::remote::daemon_scope_allows_host(
                                                    scope, &host.name, &host.tags,
                                                )
                                            })
                                        },
                                    )
                                    .await
                                {
                                    error.hint = Some(suggestions.hint_with_lookup(&lookup));
                                    error
                                        .details
                                        .get_or_insert_with(Default::default)
                                        .insert("host_suggestions".into(), json!(suggestions));
                                }
                                return Err(error);
                            }
                            Err(error) => return Err(error),
                        };
                    serde_json::to_value(result)?
                } else {
                    exec_here(request).await?
                }
            } else {
                exec_here(request).await?
            }
        }
        McpTool::SshExecMulti => {
            let hosts: Vec<String> = args["hosts"]
                .as_array()
                .ok_or_else(|| McpError::invalid_args("hosts array required"))?
                .iter()
                .filter_map(|v| v.as_str().map(str::to_string))
                .collect();
            let command = args["command"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("command required"))?
                .to_string();
            let force = args["force"].as_bool().unwrap_or(false);
            let timeout_secs = args["timeout_secs"].as_u64();
            let tags: Option<Vec<String>> = args["tags"].as_array().map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            });
            let reason = args["reason"].as_str().map(str::to_string);
            let change_id = args["change_id"].as_str().map(str::to_string);

            // Parse optional strategy
            let strategy: Option<agent2ssh::types::BatchStrategy> = args["strategy"]
                .as_object()
                .map(|obj| agent2ssh::types::BatchStrategy {
                    concurrency: obj
                        .get("concurrency")
                        .and_then(|v| v.as_u64())
                        .map(|v| v as usize),
                    max_failures: obj
                        .get("max_failures")
                        .and_then(|v| v.as_u64())
                        .map(|v| v as usize),
                    batch_size: obj
                        .get("batch_size")
                        .and_then(|v| v.as_u64())
                        .map(|v| v as usize),
                    pause_between_batches_secs: obj
                        .get("pause_between_batches_secs")
                        .and_then(|v| v.as_u64()),
                });

            let strict_preflight = args["strict_preflight"].as_bool().unwrap_or(false);
            let grouped = args["grouped"].as_bool().unwrap_or(false);
            let only_anomalies = args["only_anomalies"].as_bool().unwrap_or(false);
            let source = mcp_source();
            if strict_preflight || grouped || only_anomalies {
                if let DaemonAttempt::Handled(health) =
                    daemon_request::<Value>(reqwest::Method::GET, &["health"], None, "/health")
                        .await?
                {
                    if !health["capabilities"]
                        .as_array()
                        .is_some_and(|caps| caps.iter().any(|cap| cap == "exec.multi_grouped"))
                    {
                        return Err(McpError::invalid_args("daemon does not support requested batch options; update daemon before execution"));
                    }
                }
            }
            // The daemon, when it is running, authorizes every host — approval
            // cards included — and runs the batch; see `daemon_request`.
            let body = json!({
                "hosts": hosts,
                "command": command,
                "force": force,
                "timeout_secs": timeout_secs,
                "tags": tags,
                "strategy": strategy,
                "strict_preflight": strict_preflight,
                "grouped": grouped,
                "only_anomalies": only_anomalies,
                "reason": reason,
                "change_id": change_id,
                "source": source,
            });
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["exec-multi"],
                Some(&body),
                "/exec-multi",
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    if strict_preflight {
                        agent2ssh::core::validate_exec_multi_targets(hosts.clone(), tags.clone())
                            .map_err(McpError::from)?;
                    }
                    let targets = agent2ssh::execution_control::expand_exec_targets(&hosts, &tags)
                        .map_err(McpError::from)?;
                    let hosts: Vec<_> = targets.into_iter().map(|(host, _)| host).collect();
                    let tags = None;
                    let approved_hosts = authorize_local_mcp_exec_targets(
                        &hosts,
                        &tags,
                        &command,
                        force,
                        reason.clone(),
                        change_id.clone(),
                        &source,
                    )
                    .await?;

                    let mut batch_result = exec_multi_with_strategy(ExecMultiBatchRequest {
                        request: ExecMultiRequest {
                            hosts,
                            command,
                            force,
                            approved_hosts,
                            timeout_secs,
                            tags,
                            reason,
                            change_id,
                            source: Some(source),
                        },
                        strategy,
                    })
                    .await
                    .map_err(McpError::from)?;
                    if grouped || only_anomalies {
                        agent2ssh::core::group_exec_multi_results(
                            &mut batch_result,
                            only_anomalies,
                        );
                    }
                    serde_json::to_value(batch_result)?
                }
            }
        }
        McpTool::SshExecCompare => {
            let hosts: Vec<String> = args["hosts"]
                .as_array()
                .ok_or_else(|| McpError::invalid_args("hosts array required"))?
                .iter()
                .filter_map(|v| v.as_str().map(str::to_string))
                .collect();
            let command = args["command"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("command required"))?
                .to_string();
            let force = args["force"].as_bool().unwrap_or(false);
            let timeout_secs = args["timeout_secs"].as_u64();
            let tags: Option<Vec<String>> = args["tags"].as_array().map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            });

            let source = mcp_source();
            let body = json!({"hosts":hosts,"tags":tags,"command":command,"force":force,"timeout_secs":timeout_secs,"source":source});
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["exec", "compare"],
                Some(&body),
                "/exec/compare",
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    let targets = agent2ssh::execution_control::expand_exec_targets(&hosts, &tags)
                        .map_err(McpError::from)?;
                    let hosts: Vec<_> = targets.into_iter().map(|(host, _)| host).collect();
                    let tags = None;
                    let approved_hosts = authorize_local_mcp_exec_targets(
                        &hosts, &tags, &command, force, None, None, &source,
                    )
                    .await?;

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
                    .map_err(McpError::from)?;
                    let comparison = compare_exec_results(&results);
                    serde_json::to_value(comparison)?
                }
            }
        }
        McpTool::SshSftpBatch => {
            if let Some(id) = args["batch_id"]
                .as_str()
                .filter(|_| args.get("items").is_none())
            {
                match daemon_request::<Value>(
                    reqwest::Method::GET,
                    &["sftp", "batch", id],
                    None,
                    "/sftp/batch/status",
                )
                .await?
                {
                    DaemonAttempt::Handled(result) => result,
                    DaemonAttempt::Fallback => {
                        return Err(McpError::invalid_args("batch status requires the daemon"))
                    }
                }
            } else {
                require_daemon_feature("sftp.batch").await?;
                let mut body = args.clone();
                if body["batch_id"].is_null() {
                    body["batch_id"] = json!(uuid::Uuid::new_v4());
                }
                body["source"] = json!(mcp_source());
                match daemon_request::<Value>(reqwest::Method::POST,&["sftp","batch"],Some(&body),"/sftp/batch").await.map_err(|mut error|{
                    if error.details.as_ref().is_some_and(|details|details.get("outcome_unknown")==Some(&json!(true))) {
                        error.details.get_or_insert_with(Default::default).insert("batch_id".into(),body["batch_id"].clone());
                        error.hint=Some("Query ssh_sftp_batch with the batch_id and no items; do not replay an unknown batch.".into());
                    }
                    error
                })? {
                    DaemonAttempt::Handled(result)=>result,
                    DaemonAttempt::Fallback=>return Err(McpError::invalid_args("batch SFTP requires a running daemon")),
                }
            }
        }
        McpTool::SshSftpRead => {
            let request: agent2ssh::types::SftpReadRequest =
                serde_json::from_value(args.clone()).map_err(McpError::internal)?;
            let source = mcp_source();
            match sftp_daemon_request("read", &args, &source).await? {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    let command = format!("sftp read {}", request.path);
                    authorize_local_mcp_operation(&request.host, &command, false, &source).await?;
                    serde_json::to_value(
                        agent2ssh::core::sftp_read_content_core(request, Some(source))
                            .await
                            .map_err(McpError::from)?,
                    )?
                }
            }
        }
        McpTool::SshSftpWrite => {
            let request: agent2ssh::types::SftpWriteRequest =
                serde_json::from_value(args.clone()).map_err(McpError::internal)?;
            let source = mcp_source();
            match sftp_daemon_request("write", &args, &source).await? {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    let command = format!("sftp write {}", request.path);
                    authorize_local_mcp_operation(&request.host, &command, false, &source).await?;
                    serde_json::to_value(
                        agent2ssh::core::sftp_write_content_core(request, Some(source))
                            .await
                            .map_err(McpError::from)?,
                    )?
                }
            }
        }
        McpTool::SshSftpFile | McpTool::SshSftpChmod => {
            let request: agent2ssh::types::SftpFileRequest =
                serde_json::from_value(args.clone()).map_err(McpError::internal)?;
            let source = mcp_source();
            match sftp_daemon_request("file", &args, &source).await? {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    authorize_local_mcp_operation(
                        &request.host,
                        &request.command(),
                        false,
                        &source,
                    )
                    .await?;
                    agent2ssh::core::sftp_file_operation_core(request, Some(source))
                        .await
                        .map_err(McpError::from)?
                }
            }
        }
        McpTool::SshSftpLs => {
            if output_format.structured()
                || args.get("offset").is_some()
                || args.get("limit").is_some()
            {
                let request: agent2ssh::types::SftpMetadataRequest =
                    serde_json::from_value(args.clone()).map_err(McpError::internal)?;
                let source = mcp_source();
                let value = match sftp_daemon_request("entries", &args, &source).await? {
                    DaemonAttempt::Handled(result) => result,
                    DaemonAttempt::Fallback => {
                        authorize_local_mcp_operation(
                            &request.host,
                            &format!("sftp ls {}", request.path),
                            false,
                            &source,
                        )
                        .await?;
                        serde_json::to_value(
                            agent2ssh::core::sftp_list_metadata(request, Some(source))
                                .await
                                .map_err(McpError::from)?,
                        )?
                    }
                };
                return Ok(agent2ssh_mcp_output::tool_success_formatted(
                    false,
                    value,
                    inline_cap,
                    output_format,
                )?);
            }

            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let path = args["path"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("path required"))?;
            let timeout_secs = args["timeout_secs"].as_u64();
            let source = mcp_source();
            if let DaemonAttempt::Handled(result) =
                sftp_daemon_request("ls", &args, &source).await?
            {
                return Ok(agent2ssh_mcp_output::tool_success(
                    false, result, inline_cap,
                )?);
            }
            let command = format!("sftp ls {}", path);
            authorize_local_mcp_operation(host, &command, false, &source).await?;
            serde_json::to_value(
                sftp_ls_core_with_source(host, path, timeout_secs, Some(source))
                    .await
                    .map_err(McpError::from)?,
            )?
        }
        McpTool::SshSftpStat => {
            if output_format.structured()
                || args.get("offset").is_some()
                || args.get("limit").is_some()
            {
                let request: agent2ssh::types::SftpMetadataRequest =
                    serde_json::from_value(args.clone()).map_err(McpError::internal)?;
                let source = mcp_source();
                let value = match sftp_daemon_request("metadata", &args, &source).await? {
                    DaemonAttempt::Handled(result) => result,
                    DaemonAttempt::Fallback => {
                        authorize_local_mcp_operation(
                            &request.host,
                            &format!("sftp stat {}", request.path),
                            false,
                            &source,
                        )
                        .await?;
                        serde_json::to_value(
                            agent2ssh::core::sftp_stat_metadata(request, Some(source))
                                .await
                                .map_err(McpError::from)?,
                        )?
                    }
                };
                return Ok(agent2ssh_mcp_output::tool_success_formatted(
                    false,
                    value,
                    inline_cap,
                    output_format,
                )?);
            }

            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let path = args["path"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("path required"))?;
            let timeout_secs = args["timeout_secs"].as_u64();
            let source = mcp_source();
            if let DaemonAttempt::Handled(result) =
                sftp_daemon_request("stat", &args, &source).await?
            {
                return Ok(agent2ssh_mcp_output::tool_success(
                    false, result, inline_cap,
                )?);
            }
            let command = format!("sftp stat {}", path);
            authorize_local_mcp_operation(host, &command, false, &source).await?;
            serde_json::to_value(
                sftp_stat_core_with_source(host, path, timeout_secs, Some(source))
                    .await
                    .map_err(McpError::from)?,
            )?
        }
        McpTool::SshSftpMkdir => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let path = args["path"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("path required"))?;
            let timeout_secs = args["timeout_secs"].as_u64();
            let source = mcp_source();
            if let DaemonAttempt::Handled(result) =
                sftp_daemon_request("mkdir", &args, &source).await?
            {
                return Ok(agent2ssh_mcp_output::tool_success(
                    false, result, inline_cap,
                )?);
            }
            let command = format!("sftp mkdir {}", path);
            authorize_local_mcp_operation(host, &command, false, &source).await?;
            serde_json::to_value(
                sftp_mkdir_core_with_source(host, path, timeout_secs, Some(source))
                    .await
                    .map_err(McpError::from)?,
            )?
        }
        McpTool::SshSftpRename => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let old_path = args["old_path"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("old_path required"))?;
            let new_path = args["new_path"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("new_path required"))?;
            let timeout_secs = args["timeout_secs"].as_u64();
            let source = mcp_source();
            if let DaemonAttempt::Handled(result) =
                sftp_daemon_request("rename", &args, &source).await?
            {
                return Ok(agent2ssh_mcp_output::tool_success(
                    false, result, inline_cap,
                )?);
            }
            let command = format!("sftp rename {old_path} -> {new_path}");
            authorize_local_mcp_operation(host, &command, false, &source).await?;
            serde_json::to_value(
                sftp_rename_core_with_source(host, old_path, new_path, timeout_secs, Some(source))
                    .await
                    .map_err(McpError::from)?,
            )?
        }
        McpTool::SshSftpRm => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let path = args["path"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("path required"))?;
            let timeout_secs = args["timeout_secs"].as_u64();
            let source = mcp_source();
            if let DaemonAttempt::Handled(result) =
                sftp_daemon_request("rm", &args, &source).await?
            {
                return Ok(agent2ssh_mcp_output::tool_success(
                    false, result, inline_cap,
                )?);
            }
            let command = format!("sftp rm {path}");
            authorize_local_mcp_operation(host, &command, false, &source).await?;
            serde_json::to_value(
                sftp_remove_file_core_with_source(host, path, timeout_secs, Some(source))
                    .await
                    .map_err(McpError::from)?,
            )?
        }
        McpTool::SshSftpRmdir => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let path = args["path"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("path required"))?;
            let timeout_secs = args["timeout_secs"].as_u64();
            let source = mcp_source();
            if let DaemonAttempt::Handled(result) =
                sftp_daemon_request("rmdir", &args, &source).await?
            {
                return Ok(agent2ssh_mcp_output::tool_success(
                    false, result, inline_cap,
                )?);
            }
            let command = format!("sftp rmdir {path}");
            authorize_local_mcp_operation(host, &command, false, &source).await?;
            serde_json::to_value(
                sftp_remove_dir_core_with_source(host, path, timeout_secs, Some(source))
                    .await
                    .map_err(McpError::from)?,
            )?
        }
        McpTool::SshSftpRmRf => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let path = args["path"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("path required"))?;
            let timeout_secs = args["timeout_secs"].as_u64();
            let source = mcp_source();
            if let DaemonAttempt::Handled(result) =
                sftp_daemon_request("rm-rf", &args, &source).await?
            {
                return Ok(agent2ssh_mcp_output::tool_success(
                    false, result, inline_cap,
                )?);
            }
            let command = format!("sftp rm-rf {path}");
            authorize_local_mcp_operation(host, &command, false, &source).await?;
            serde_json::to_value(
                sftp_remove_dir_all_core_with_source(host, path, timeout_secs, Some(source))
                    .await
                    .map_err(McpError::from)?,
            )?
        }
        McpTool::SshAudit => {
            let risk_level = args["risk_level"].as_str().and_then(|s| {
                serde_json::from_value::<RiskLevel>(serde_json::Value::String(s.to_string())).ok()
            });
            let filter = AuditFilter {
                host: args["host"].as_str().map(str::to_string),
                risk_level,
                exit_code: args["exit_code"].as_i64().map(|v| v as i32),
                since: args["since"].as_str().map(str::to_string),
                until: args["until"].as_str().map(str::to_string),
                limit: args["limit"].as_u64().unwrap_or(20) as usize,
                search: args["search"].as_str().map(str::to_string),
                command_pattern: args["command_pattern"].as_str().map(str::to_string),
                host_env: args["host_env"].as_str().map(str::to_string),
                host_role: args["host_role"].as_str().map(str::to_string),
                host_owner: args["host_owner"].as_str().map(str::to_string),
                decision: None,
                agent: None,
                host_scope: None,
            };
            serde_json::to_value(list_audit_core(filter).map_err(McpError::from)?)?
        }
        McpTool::SshAuditExport => {
            let format = args["format"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("format required: 'jsonl' or 'csv'"))?;
            let risk_level = args["risk_level"].as_str().and_then(|s| {
                serde_json::from_value::<RiskLevel>(serde_json::Value::String(s.to_string())).ok()
            });
            let filter = AuditFilter {
                host: args["host"].as_str().map(str::to_string),
                risk_level,
                exit_code: args["exit_code"].as_i64().map(|v| v as i32),
                since: args["since"].as_str().map(str::to_string),
                until: args["until"].as_str().map(str::to_string),
                limit: args["limit"].as_u64().unwrap_or(20) as usize,
                search: args["search"].as_str().map(str::to_string),
                command_pattern: args["command_pattern"].as_str().map(str::to_string),
                host_env: args["host_env"].as_str().map(str::to_string),
                host_role: args["host_role"].as_str().map(str::to_string),
                host_owner: args["host_owner"].as_str().map(str::to_string),
                decision: None,
                agent: None,
                host_scope: None,
            };
            let exported = match format {
                "jsonl" => export_audit_jsonl(&filter).map_err(McpError::from)?,
                "csv" => export_audit_csv(&filter).map_err(McpError::from)?,
                other => {
                    return Err(McpError::internal(format!(
                        "unsupported format '{}', expected 'jsonl' or 'csv'",
                        other
                    )))
                }
            };
            json!({ "format": format, "data": exported })
        }
        McpTool::SshSftpUpload => {
            if args["managed"] == true {
                if args["timeout_secs"].is_number()
                    || args["max_mb"].as_u64().is_some_and(|cap| cap != 100)
                {
                    return Err(McpError::invalid_args("managed=true uses the resumable daemon protocol; omit timeout_secs and max_mb for ssh_sftp_upload"));
                }
                if args["resume"] == true && args["transfer_id"].is_null() {
                    return Err(McpError::invalid_args(
                        "managed resume requires the original transfer_id",
                    ));
                }
                let body = json!({"host":args["host"],"operation":"upload","path":args["remote_path"],"local_path":args["local_path"],"transfer_id":args["transfer_id"],"replace":args["replace"].as_bool().unwrap_or(false)});
                let result = start_managed_transfer(body).await?;
                return agent2ssh_mcp_output::tool_success_formatted(
                    false,
                    result,
                    inline_cap,
                    output_format,
                )
                .map_err(McpError::from);
            }

            let request: SftpUploadRequest =
                serde_json::from_value(args.clone()).map_err(McpError::internal)?;
            let source = mcp_source();
            if let DaemonAttempt::Handled(result) =
                sftp_daemon_request("upload", &args, &source).await?
            {
                return Ok(agent2ssh_mcp_output::tool_success(
                    false, result, inline_cap,
                )?);
            }
            let command = format!(
                "sftp upload {} -> {}",
                request.local_path, request.remote_path
            );
            authorize_local_mcp_operation(&request.host, &command, false, &source).await?;
            serde_json::to_value(
                agent2ssh::core::sftp_upload_core_with_options(
                    request,
                    Some(source),
                    args["timeout_secs"].as_u64(),
                )
                .await
                .map_err(McpError::from)?,
            )?
        }
        McpTool::SshSftpDownload => {
            if args["managed"] == true {
                if args["timeout_secs"].is_number()
                    || args["max_mb"].as_u64().is_some_and(|cap| cap != 100)
                {
                    return Err(McpError::invalid_args("managed transfer uses the resumable daemon protocol and its download cap; omit legacy timeout_secs/max_mb"));
                }
                if args["resume"] == true && args["transfer_id"].is_null() {
                    return Err(McpError::invalid_args(
                        "managed resume requires the original transfer_id",
                    ));
                }
                let body = json!({"host":args["host"],"operation":"download","path":args["remote_path"],"local_path":args["local_path"],"transfer_id":args["transfer_id"],"replace":args["replace"].as_bool().unwrap_or(false)});
                let result = start_managed_transfer(body).await?;
                return agent2ssh_mcp_output::tool_success_formatted(
                    false,
                    result,
                    inline_cap,
                    output_format,
                )
                .map_err(McpError::from);
            }

            let request: SftpDownloadRequest =
                serde_json::from_value(args.clone()).map_err(McpError::internal)?;
            let source = mcp_source();
            if let DaemonAttempt::Handled(result) =
                sftp_daemon_request("download", &args, &source).await?
            {
                return Ok(agent2ssh_mcp_output::tool_success(
                    false, result, inline_cap,
                )?);
            }
            let command = format!(
                "sftp download {} -> {}",
                request.remote_path, request.local_path
            );
            authorize_local_mcp_operation(&request.host, &command, false, &source).await?;
            serde_json::to_value(
                agent2ssh::core::sftp_download_core_with_options(
                    request,
                    Some(source),
                    args["timeout_secs"].as_u64(),
                )
                .await
                .map_err(McpError::from)?,
            )?
        }
        McpTool::SshSessionUsage => {
            match daemon_request::<Value>(
                reqwest::Method::GET,
                &["sessions", "usage"],
                None,
                "/sessions/usage",
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    return Err(McpError::invalid_args("session occupancy requires daemon"))
                }
            }
        }
        McpTool::SshSessionOpen => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            match try_daemon_session_open(host, args["reuse_session_id"].as_str()).await? {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => {
                    let source = mcp_source();
                    authorize_local_mcp_operation(host, "session_open", false, &source).await?;
                    let id = session_open_core(host).await.map_err(McpError::from)?;
                    json!({ "session_id": id.to_string(), "host": host, "backend": "process", "source": source })
                }
            }
        }
        McpTool::SshSessionWrite => {
            let session_id = args["session_id"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("session_id required"))?;
            let input = args["input"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("input required"))?;
            match try_daemon_session_write(session_id, input).await? {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => {
                    let id: uuid::Uuid = session_id
                        .parse()
                        .map_err(|e| McpError::internal(format!("invalid session_id: {e}")))?;
                    let source = mcp_source();
                    let host = session_list_core()
                        .await
                        .into_iter()
                        .find(|(open_id, _)| *open_id == id)
                        .map(|(_, host)| host)
                        .unwrap_or_else(|| format!("session:{session_id}"));
                    authorize_local_mcp_operation(&host, input, false, &source).await?;
                    session_write_core(id, input)
                        .await
                        .map_err(McpError::from)?;
                    json!({ "ok": true, "backend": "process", "source": source })
                }
            }
        }
        McpTool::SshSessionRead => {
            let session_id = args["session_id"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("session_id required"))?;
            let timeout_ms = args["timeout_ms"].as_u64().unwrap_or(2000);
            match try_daemon_session_read(session_id, timeout_ms).await? {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => {
                    let id: uuid::Uuid = session_id
                        .parse()
                        .map_err(|e| McpError::internal(format!("invalid session_id: {e}")))?;
                    let output = session_read_core(id, timeout_ms)
                        .await
                        .map_err(McpError::from)?;
                    json!({ "output": output, "backend": "process", "source": mcp_source() })
                }
            }
        }
        McpTool::SshSessionClose => {
            let session_id = args["session_id"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("session_id required"))?;
            match try_daemon_session_close(session_id).await? {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => {
                    let id: uuid::Uuid = session_id
                        .parse()
                        .map_err(|e| McpError::internal(format!("invalid session_id: {e}")))?;
                    session_close_core(id).await.map_err(McpError::from)?;
                    json!({ "closed": id.to_string(), "backend": "process", "source": mcp_source() })
                }
            }
        }
        McpTool::SshSessionList => {
            let mut items = match try_daemon_session_list().await? {
                DaemonAttempt::Handled(items) => items,
                DaemonAttempt::Fallback => Vec::new(),
            };
            items.extend(
                session_list_core()
                    .await
                    .iter()
                    .map(|(id, host)| json!({ "session_id": id.to_string(), "host": host, "backend": "process" })),
            );
            json!(items)
        }
        McpTool::SshForwardAdd => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let direction = match args["direction"].as_str().unwrap_or("local") {
                "remote" => ForwardDirection::Remote,
                _ => ForwardDirection::Local,
            };
            let bind_port = args["bind_port"]
                .as_u64()
                .ok_or_else(|| McpError::invalid_args("bind_port required"))?
                as u16;
            let target_host = args["target_host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("target_host required"))?;
            let target_port = args["target_port"]
                .as_u64()
                .ok_or_else(|| McpError::invalid_args("target_port required"))?
                as u16;
            let source = mcp_source();
            let command = format!(
                "forward {} {}:{} -> {}:{}",
                direction, bind_port, target_host, host, target_port
            );
            authorize_local_mcp_operation(host, &command, false, &source).await?;
            match try_daemon_forward_add(host, direction, bind_port, target_host, target_port)
                .await?
            {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => {
                    let mut value = serde_json::to_value(
                        forward_add_core(host, direction, bind_port, target_host, target_port)
                            .await
                            .map_err(McpError::from)?,
                    )?;
                    if let Some(obj) = value.as_object_mut() {
                        obj.insert("backend".into(), Value::String("process".into()));
                    }
                    value
                }
            }
        }
        McpTool::SshForwardList => {
            let mut items = match try_daemon_forward_list().await? {
                DaemonAttempt::Handled(items) => items,
                DaemonAttempt::Fallback => Vec::new(),
            };
            items.extend(forward_list_core().await.into_iter().map(|rule| {
                json!({
                    "id": rule.id,
                    "host": rule.host,
                    "direction": rule.direction,
                    "bind_port": rule.bind_port,
                    "target_host": rule.target_host,
                    "target_port": rule.target_port,
                    "backend": "process",
                    // Lives in *this* process: when the daemon was unreachable the
                    // add fell back here, so the tunnel ends with the MCP server.
                    // Nothing else in the response lets a caller tell this apart
                    // from a daemon-owned tunnel in the same array.
                    "durable": false,
                })
            }));
            json!(items)
        }
        McpTool::SshForwardControl => {
            if args["action"] == "status" {
                match daemon_request::<Value>(
                    reqwest::Method::GET,
                    &["forwards", "stats"],
                    None,
                    "/forwards/stats",
                )
                .await?
                {
                    DaemonAttempt::Handled(result) => result,
                    DaemonAttempt::Fallback => {
                        serde_json::to_value(agent2ssh::forward::forward_status_core().await)?
                    }
                }
            } else {
                let mut body = args.clone();
                if body["action"] == "save" {
                    if !body["rule"].is_object() {
                        return Err(McpError::invalid_args("rule required"));
                    }
                    if body["rule"]["id"].is_null() {
                        body["rule"]["id"] = json!(uuid::Uuid::new_v4());
                    }
                }
                match daemon_request::<Value>(
                    reqwest::Method::POST,
                    &["forwards", "control"],
                    Some(&body),
                    "/forwards/control",
                )
                .await?
                {
                    DaemonAttempt::Handled(result) => result,
                    DaemonAttempt::Fallback => {
                        return Err(McpError::invalid_args(
                            "forward controls require the daemon",
                        ))
                    }
                }
            }
        }
        McpTool::SshForwardRemove => {
            let id: uuid::Uuid = args["forward_id"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("forward_id required"))?
                .parse()
                .map_err(|e| McpError::internal(format!("invalid forward_id: {e}")))?;
            match try_daemon_forward_remove(id).await? {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => {
                    forward_remove_core(id).await.map_err(McpError::from)?;
                    json!({ "removed": id.to_string(), "backend": "process" })
                }
            }
        }
        McpTool::SshRiskCheck => {
            let command = args["command"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("command required"))?;
            let user_risk = classify_with_user_rules(command).await;
            let final_risk = if let Some(host) = args["host"].as_str() {
                let target = command_authorization_target(host);
                agent2ssh::core::apply_risk_override(
                    effective_command_risk(command).await,
                    target.risk_override,
                )
            } else {
                effective_command_risk(command).await
            };
            json!({
                "command": command,
                "risk_level": final_risk,
                "matched_user_rule": user_risk.is_some(),
            })
        }
        McpTool::SshGateStatus => try_daemon_gate_status().await?,
        McpTool::SshApprovalList => {
            let approvals = approval_list().await;
            serde_json::to_value(approvals)?
        }
        McpTool::SshApprovalRespond => {
            let id = args["id"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("id required"))?;
            let approved = args["approved"]
                .as_bool()
                .ok_or_else(|| McpError::invalid_args("approved boolean required"))?;
            let uuid: uuid::Uuid = id
                .parse()
                .map_err(|e| McpError::internal(format!("invalid id: {e}")))?;
            if approved
                && approval_list().await.iter().any(|row| {
                    row.id == uuid && matches!(row.risk_level, RiskLevel::High | RiskLevel::Blocked)
                })
            {
                return Err(McpError::internal(
                    "A person must approve this command in the desktop app",
                )
                .with_kind("policy_denied"));
            }
            approval_respond(uuid, approved)
                .await
                .map_err(McpError::from)?;
            json!({ "ok": true, "id": id, "approved": approved })
        }
        McpTool::SshPlaybookList => {
            let playbooks: Vec<agent2ssh::playbook::Playbook> =
                match daemon_request(reqwest::Method::GET, &["playbooks"], None, "/playbooks")
                    .await?
                {
                    DaemonAttempt::Handled(value) => value,
                    DaemonAttempt::Fallback => list_playbooks_core().map_err(McpError::from)?,
                };
            let summaries: Vec<Value> = playbooks
                .iter()
                .map(|p| {
                    json!({
                        "name": p.name,
                        "description": p.description,
                        "step_count": p.steps.len(),
                        "tags": p.tags,
                    })
                })
                .collect();
            if args["include_definitions"] == true {
                serde_json::to_value(playbooks)?
            } else {
                serde_json::to_value(summaries)?
            }
        }
        McpTool::SshPlaybookRun => {
            let playbook = args["playbook"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("playbook required"))?;
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let force = args["force"].as_bool().unwrap_or(false);
            let params_map: Option<HashMap<String, String>> =
                args["params"].as_object().map(|obj| {
                    obj.iter()
                        .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
                        .collect()
                });
            let reason = args["reason"].as_str().map(str::to_string);
            let change_id = args["change_id"].as_str().map(str::to_string);
            if agent2ssh::playbook::load_playbook_core(playbook)
                .is_ok_and(|definition| agent2ssh::playbook::has_runtime_variables(&definition))
            {
                require_daemon_feature("playbooks.runtime_variables").await?;
            }
            let source = mcp_source();
            let mut body = args.clone();
            body["source"] = json!(source);
            let background = args["background"].as_bool().unwrap_or(false);
            let explicit_run_id = args.get("run_id").is_some_and(|value| !value.is_null());
            if background || explicit_run_id {
                require_daemon_feature("playbooks.run_receipts").await?;
            }
            if body["run_id"].is_null() {
                body["run_id"] = json!(uuid::Uuid::new_v4());
            }
            let route = if background { "runs" } else { "run" };
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["playbooks", route],
                Some(&body),
                "/playbooks/run",
            )
            .await.map_err(|mut error| {
                if error.details.as_ref().is_some_and(|details| details.get("outcome_unknown") == Some(&json!(true))) {
                    error.details.get_or_insert_with(Default::default).insert("run_id".into(),body["run_id"].clone());
                    error.hint = Some("Query ssh_playbook_status with run_id on a daemon supporting run receipts, or inspect ssh_audit; do not replay an unknown outcome.".into());
                }
                error
            })?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    if background || explicit_run_id {
                        return Err(McpError::invalid_args(
                            "background or retry-keyed playbook runs require the daemon",
                        ));
                    }
                    if args
                        .get("expected_playbook")
                        .is_some_and(|value| !value.is_null())
                    {
                        return Err(McpError::invalid_args(
                            "expected playbook execution requires the daemon snapshot-binding path",
                        ));
                    }
                    let empty_params = HashMap::new();
                    let params_for_auth = params_map.as_ref().unwrap_or(&empty_params);
                    let approved_steps = authorize_local_mcp_playbook_run(
                        playbook,
                        host,
                        force,
                        params_for_auth,
                        reason.clone(),
                        change_id.clone(),
                        &source,
                    )
                    .await?;
                    let result = run_playbook_core_with_source_and_approved_steps(
                        playbook,
                        host,
                        force,
                        params_map.as_ref(),
                        reason,
                        change_id,
                        Some(source),
                        &approved_steps,
                    )
                    .await
                    .map_err(McpError::from)?;
                    serde_json::to_value(result)?
                }
            }
        }
        McpTool::SshPlaybookStatus => {
            let id = args["run_id"].as_str();
            let segments = if let Some(id) = id {
                vec!["playbooks", "runs", id]
            } else {
                vec!["playbooks", "runs"]
            };
            match daemon_request::<Value>(
                reqwest::Method::GET,
                &segments,
                None,
                "/playbooks/runs/status",
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    return Err(McpError::invalid_args(
                        "playbook run status requires the daemon",
                    ))
                }
            }
        }
        McpTool::SshPlaybookDryRun => {
            let playbook = args["playbook"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("playbook required"))?;
            let params_map: HashMap<String, String> = args["params"]
                .as_object()
                .map(|obj| {
                    obj.iter()
                        .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
                        .collect()
                })
                .unwrap_or_default();
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["playbooks", playbook, "dry-run"],
                Some(&args),
                "/playbooks/dry-run",
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    let definition = agent2ssh::playbook::load_playbook_core(playbook)
                        .map_err(McpError::from)?;
                    if let Some(expected) = args.get("expected_playbook") {
                        if serde_json::to_value(&definition)? != *expected {
                            return Err(McpError::invalid_args("playbook changed since preview"));
                        }
                    }
                    serde_json::to_value(
                        agent2ssh::playbook::dry_run_playbook_definition(&definition, &params_map)
                            .map_err(McpError::from)?,
                    )?
                }
            }
        }
        McpTool::SshPlaybookSave => {
            let playbook: agent2ssh::playbook::Playbook =
                serde_json::from_value(args["definition"].clone()).map_err(McpError::internal)?;
            if agent2ssh::playbook::has_runtime_variables(&playbook) {
                require_daemon_feature("playbooks.runtime_variables").await?;
            }
            let payload = serde_json::to_value(&playbook)?;
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["playbooks"],
                Some(&payload),
                "/playbooks",
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => serde_json::to_value(
                    agent2ssh::playbook::save_playbook_core(playbook).map_err(McpError::from)?,
                )?,
            }
        }
        McpTool::SshPlaybookDelete => {
            let name = args["name"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("name required"))?;
            match daemon_request::<Value>(
                reqwest::Method::DELETE,
                &["playbooks", name],
                None,
                "/playbooks",
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    json!({"deleted":agent2ssh::playbook::delete_playbook_core(name).map_err(McpError::from)?})
                }
            }
        }
        McpTool::SshSnippetList => {
            match daemon_request::<Value>(reqwest::Method::GET, &["snippets"], None, "/snippets")
                .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    serde_json::to_value(load_snippets().map_err(McpError::from)?)?
                }
            }
        }
        McpTool::SshSnippetSave => {
            let snippet: agent2ssh::snippets::Snippet =
                serde_json::from_value(args.clone()).map_err(McpError::internal)?;
            if snippet.favorite.is_some() || snippet.params.is_some() {
                require_daemon_feature("snippets.params").await?;
            }
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["snippets"],
                Some(&args),
                "/snippets",
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => serde_json::to_value(
                    agent2ssh::snippets::upsert_snippet(snippet).map_err(McpError::from)?,
                )?,
            }
        }
        McpTool::SshSnippetDelete => {
            let name = args["name"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("name required"))?;
            let removed = match daemon_request::<bool>(
                reqwest::Method::DELETE,
                &["snippets", name],
                None,
                "/snippets",
            )
            .await?
            {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => remove_snippet(name).map_err(McpError::from)?,
            };
            json!({"removed":removed,"name":name})
        }
        McpTool::SshSnippetRun => {
            let mut body = args.clone();
            body["source"] = json!(mcp_source());
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["snippets", "run"],
                Some(&body),
                "/snippets/run",
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback if args["preview"] == true => {
                    let name = args["name"]
                        .as_str()
                        .ok_or_else(|| McpError::invalid_args("name required"))?;
                    let params = args
                        .get("params")
                        .map(|p| serde_json::from_value(p.clone()))
                        .transpose()
                        .map_err(McpError::internal)?
                        .unwrap_or_default();
                    let (snippet, command) = agent2ssh::snippets::resolve_snippet(name, &params)
                        .map_err(McpError::from)?;
                    json!({"snippet":snippet,"command":command,"preview":true})
                }
                DaemonAttempt::Fallback => {
                    return Err(McpError::invalid_args(
                        "snippet execution requires daemon approval and audit flow",
                    ))
                }
            }
        }
        McpTool::SshConnectionStatus => {
            let mut filter = HostListFilter::parse(&args)?;
            // The daemon's connections are the ones an exec will use, so they are
            // the ones worth reporting when it is running.
            let mut statuses = match daemon_request::<Value>(
                reqwest::Method::GET,
                &["connections"],
                None,
                "/connections",
            )
            .await?
            {
                DaemonAttempt::Handled(statuses) => statuses,
                DaemonAttempt::Fallback => serde_json::to_value(list_active_connections().await)?,
            };
            if filter.host.is_some() || filter.needs_profile() {
                // Connection rows only carry the alias. Join metadata only when
                // needed, retaining the daemon's visibility, order and live state.
                let mut profiles = HashMap::new();
                if filter.needs_profile() {
                    for profile in filter.local_hosts()? {
                        profiles.insert(profile.name.clone(), profile.redacted_for_transport());
                    }
                }
                statuses
                    .as_array_mut()
                    .ok_or_else(|| McpError::internal("invalid daemon connection status list"))?
                    .retain(|row| {
                        row["host"]
                            .as_str()
                            .is_some_and(|alias| filter.matches(alias, profiles.get(alias)))
                    });
            }
            statuses
        }
        McpTool::SshConnect => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let reconnect = args["reconnect"].as_bool().unwrap_or(false);
            let route = if reconnect { "reconnect" } else { "connect" };
            // Through the daemon when it is running: that is where `ssh_exec`
            // goes, and a retained connection is only reused by the process that
            // holds it.
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["connections", host, route],
                None,
                "connect",
            )
            .await?
            {
                DaemonAttempt::Handled(_) => {
                    json!({ "ok": true, "host": host, "backend": "daemon" })
                }
                DaemonAttempt::Fallback => {
                    let source = mcp_source();
                    authorize_local_mcp_operation(host, "connect", false, &source).await?;
                    if reconnect {
                        agent2ssh::connection::reconnect_host(host)
                            .await
                            .map_err(McpError::from)?;
                    } else {
                        connect_host(host).await.map_err(McpError::from)?;
                    }
                    json!({ "ok": true, "host": host, "backend": "process" })
                }
            }
        }
        McpTool::SshDisconnect => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            match daemon_request::<Value>(
                reqwest::Method::POST,
                &["connections", host, "disconnect"],
                None,
                "disconnect",
            )
            .await?
            {
                DaemonAttempt::Handled(_) => {
                    json!({ "ok": true, "host": host, "backend": "daemon" })
                }
                DaemonAttempt::Fallback => {
                    let source = mcp_source();
                    authorize_local_mcp_operation(host, "disconnect", false, &source).await?;
                    disconnect_host(host).await.map_err(McpError::from)?;
                    json!({ "ok": true, "host": host, "backend": "process" })
                }
            }
        }
        McpTool::SshWebhookConfig => {
            let action = args["action"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("action required: 'get' or 'set'"))?;
            match action {
                "get" => {
                    let config = load_webhook_config().unwrap_or_default();
                    serde_json::to_value(config)?
                }
                "set" => {
                    let mut config = load_webhook_config().unwrap_or_default();
                    if let Some(url) = args["url"].as_str() {
                        config.url = Some(url.to_string());
                    }
                    if let Some(events) = args["events"].as_array() {
                        config.events = events
                            .iter()
                            .filter_map(|v| v.as_str().map(String::from))
                            .collect();
                    }
                    if let Some(secret) = args["secret"].as_str() {
                        config.secret = Some(secret.to_string());
                    }
                    save_webhook_config(&config).map_err(|e| {
                        McpError::internal(format!("failed to save webhook config: {e}"))
                    })?;
                    serde_json::to_value(config)?
                }
                other => {
                    return Err(McpError::internal(format!(
                        "unknown action '{}', expected 'get' or 'set'",
                        other
                    )));
                }
            }
        }
        McpTool::SshConfigExport => {
            let export = export_team_config().map_err(McpError::from)?;
            serde_json::to_value(export)?
        }
        McpTool::SshConfigImport => {
            let config_value = args
                .get("config")
                .ok_or_else(|| McpError::invalid_args("config object required"))?;
            let export: TeamConfigExport = serde_json::from_value(config_value.clone())
                .map_err(|e| McpError::internal(format!("invalid config object: {e}")))?;
            let result = import_team_config(&export).map_err(McpError::from)?;
            serde_json::to_value(result)?
        }
        McpTool::SshConfigImportPreview => {
            let config_value = args
                .get("config")
                .ok_or_else(|| McpError::invalid_args("config object required"))?;
            let export: TeamConfigExport = serde_json::from_value(config_value.clone())
                .map_err(|e| McpError::internal(format!("invalid config object: {e}")))?;
            let preview = preview_team_config_import(&export).map_err(McpError::from)?;
            serde_json::to_value(preview)?
        }
        McpTool::SshDoctor => {
            let mut checks: Vec<Value> = Vec::new();

            checks.push(json!({"name": "embedded SSH transport", "status": "pass", "detail": "exec, SFTP, terminal, sessions, jump hosts, connections, and forwards use the Rust backend"}));
            checks.push(json!({"name": "embedded key generation", "status": "pass", "detail": "Ed25519 keys are generated with the Rust backend and system CSPRNG"}));

            // config directory
            let config_dir = agent2ssh::config_dir().map_err(McpError::from)?;
            let dir_ok = config_dir.exists();
            checks.push(json!({"name": "config directory", "status": if dir_ok {"pass"} else {"fail"}, "detail": format!("{}", config_dir.display())}));

            // hosts.json
            let hosts_path = config_dir.join("hosts.json");
            let hosts_ok = hosts_path.exists()
                && std::fs::read_to_string(&hosts_path)
                    .ok()
                    .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
                    .is_some();
            checks.push(json!({"name": "hosts.json", "status": if hosts_path.exists() && hosts_ok {"pass"} else if hosts_path.exists() {"fail"} else {"warn"}, "detail": if !hosts_path.exists() {"not configured"} else if hosts_ok {"valid"} else {"invalid JSON"}}));

            // daemon.token
            let token_path = config_dir.join("daemon.token");
            if token_path.exists() {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let mode = std::fs::metadata(&token_path)
                        .map(|m| m.permissions().mode() & 0o777)
                        .unwrap_or(0o777);
                    checks.push(json!({"name": "daemon.token", "status": if mode == 0o600 {"pass"} else {"warn"}, "detail": format!("permissions 0{:o}", mode)}));
                }
                #[cfg(not(unix))]
                {
                    checks.push(
                        json!({"name": "daemon.token", "status": "pass", "detail": "exists"}),
                    );
                }
            } else {
                checks
                    .push(json!({"name": "daemon.token", "status": "warn", "detail": "not found"}));
            }

            // daemon health
            let daemon_ok = match reqwest::Client::builder()
                .timeout(std::time::Duration::from_secs(2))
                .build()
            {
                Ok(client) => match client
                    .get(format!("{}/health", agent2ssh::local_daemon_url()))
                    .send()
                    .await
                {
                    Ok(resp) => resp.status().is_success(),
                    Err(_) => false,
                },
                Err(_) => false,
            };
            checks.push(json!({"name": "daemon health", "status": if daemon_ok {"pass"} else {"warn"}, "detail": if daemon_ok {"healthy"} else {"not reachable"}}));

            // optional config files
            for (filename, label) in &[
                ("risk_rules.toml", "risk rules"),
                ("playbooks.toml", "playbooks"),
                ("remotes.toml", "remote daemons"),
                ("webhook.toml", "webhook config"),
            ] {
                let exists = config_dir.join(filename).exists();
                checks.push(json!({"name": format!("{filename} ({label})"), "status": if exists {"pass"} else {"warn"}, "detail": if exists {"present"} else {"not found"}}));
            }

            // audit log
            if let Ok(audit_p) = audit_path() {
                if audit_p.exists() {
                    let size = std::fs::metadata(&audit_p).map(|m| m.len()).unwrap_or(0);
                    let size_mb = size as f64 / (1024.0 * 1024.0);
                    checks.push(json!({"name": "audit log", "status": if size_mb > 10.0 {"warn"} else {"pass"}, "detail": format!("{:.2} MB", size_mb)}));
                } else {
                    checks.push(json!({"name": "audit log", "status": "pass", "detail": "no audit log yet"}));
                }
            }

            json!(checks)
        }
        McpTool::SshMetrics => {
            let client = reqwest::Client::builder()
                .timeout(std::time::Duration::from_secs(3))
                .build()
                .map_err(|e| McpError::internal(format!("client build failed: {e}")))?;
            let resp = client
                .get(format!("{}/metrics", agent2ssh::local_daemon_url()))
                .send()
                .await
                .map_err(|e| McpError::internal(format!("daemon /metrics unreachable: {e}")))?;
            let metrics: Value = response_json(resp, "local daemon /metrics").await?;
            metrics
        }
        McpTool::SshPreviewExec => {
            let command = args["command"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("command required"))?;
            let timeout_secs = args["timeout_secs"].as_u64();

            // Check if multi-host or single-host
            let hosts_array: Option<Vec<String>> = args["hosts"].as_array().map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            });

            let tags: Option<Vec<String>> = args["tags"].as_array().map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            });

            if let DaemonAttempt::Handled(plan) = daemon_request::<Value>(
                reqwest::Method::POST,
                &["exec", "preview"],
                Some(&args),
                "/exec/preview",
            )
            .await?
            {
                plan
            } else if let Some(hosts) = hosts_array {
                let plan = preview_exec_multi(hosts, command, tags, timeout_secs)
                    .await
                    .map_err(McpError::from)?;
                serde_json::to_value(plan)?
            } else {
                let host = args["host"]
                    .as_str()
                    .ok_or_else(|| McpError::invalid_args("host or hosts required"))?;
                let plan = preview_exec(host, command, timeout_secs)
                    .await
                    .map_err(McpError::from)?;
                serde_json::to_value(plan)?
            }
        }
        McpTool::SshApprovalPoliciesList => {
            let policies = list_approval_policies().map_err(McpError::from)?;
            serde_json::to_value(policies)?
        }
        McpTool::SshApprovalCheck => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let command = args["command"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("command required"))?;

            let target = command_authorization_target(host);

            let risk = agent2ssh::core::apply_risk_override(
                effective_command_risk(command).await,
                target.risk_override,
            );
            let result = check_approval_required(host, &target.tags, command, risk)
                .map_err(McpError::from)?;

            // Build approval context for richer response
            let context =
                build_approval_context_with_effective_risk(host, command, "mcp", risk, None).ok();

            let requires_approval = if risk == RiskLevel::Blocked {
                agent2ssh::execution_control::can_review_blocked_command(
                    command,
                    target.risk_override,
                )
                .await
            } else {
                agent2ssh::approval::load_approval_posture().requires_card(
                    risk,
                    result.is_some(),
                    false,
                )
            };
            json!({
                "requires_approval": requires_approval,
                "matched_policy": result.as_ref().map(|policy| &policy.name),
                "host": host,
                "command": command,
                "risk_level": risk,
                "ttl_secs": result.and_then(|policy| policy.ttl_secs),
                "context": context,
            })
        }
        McpTool::SshHealthSnapshot => {
            let hosts: Option<Vec<String>> = args["hosts"].as_array().map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            });
            let timeout_secs = args["timeout_secs"].as_u64();

            let target_hosts = match hosts {
                Some(h) if !h.is_empty() => h,
                _ => {
                    // Collect health for ALL configured hosts
                    list_hosts_core()
                        .unwrap_or_default()
                        .into_iter()
                        .map(|h| h.name)
                        .collect()
                }
            };

            let snapshot = collect_health_snapshot(target_hosts, timeout_secs).await;
            serde_json::to_value(snapshot)?
        }
        McpTool::SshDaemonDiagnose => {
            let alias = args["alias"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("alias required"))?;
            let diagnostic = diagnose_daemon(alias)
                .await
                .map_err(|e| McpError::internal(format!("diagnose_daemon failed: {e}")))?;
            serde_json::to_value(diagnostic)?
        }
        McpTool::SshDaemonVersionCheck => {
            let alias = args["alias"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("alias required"))?;
            let compat = check_daemon_version(alias)
                .await
                .map_err(|e| McpError::internal(format!("version check failed: {e}")))?;
            serde_json::to_value(compat)?
        }
        McpTool::SshDaemonsView => {
            let view = get_daemons_unified_view()
                .await
                .map_err(|e| McpError::internal(format!("unified view failed: {e}")))?;
            serde_json::to_value(view)?
        }
        McpTool::SshMetricsTrend => {
            let period_str = args["period"].as_str().unwrap_or("24h");
            let period = match period_str {
                "24h" | "last24h" => TrendPeriod::Last24h,
                "7d" | "last7d" => TrendPeriod::Last7d,
                "30d" | "last30d" => TrendPeriod::Last30d,
                "all" => TrendPeriod::All,
                other => {
                    return Err(McpError::internal(format!(
                        "unknown period '{}'. Use: 24h, 7d, 30d, or all",
                        other
                    )))
                }
            };
            let trend = compute_metrics_trend(period)
                .map_err(|e| McpError::internal(format!("metrics trend failed: {e}")))?;
            serde_json::to_value(trend)?
        }
        McpTool::SshEventsSubscribe => {
            // Return a snapshot of recent events from the bus.
            // For continuous streaming, use the daemon SSE endpoint.
            let mut rx = subscribe_events();
            let mut events = Vec::new();
            // Drain any currently buffered events (non-blocking)
            while let Ok(event) = rx.try_recv() {
                events.push(serde_json::to_value(event).unwrap_or_default());
            }
            json!({
                "events": events,
                "hint": "For real-time streaming, use the daemon SSE endpoint: GET /events/stream"
            })
        }
        McpTool::SshSyncDiff => {
            let path = args["path"].as_str();
            let diff = compare_ssh_configs(path)
                .map_err(|e| McpError::internal(format!("ssh sync diff failed: {e}")))?;
            serde_json::to_value(diff)?
        }
        McpTool::SshSyncExport => {
            let path = args["path"].as_str();
            agent2ssh::validate_mcp_ssh_export_path(path)
                .map_err(|e| McpError::internal(format!("ssh sync export path rejected: {e}")))?;
            let (out_path, count) = export_to_ssh_config(path, None)
                .map_err(|e| McpError::internal(format!("ssh sync export failed: {e}")))?;
            json!({ "path": out_path, "hosts_exported": count })
        }
        McpTool::SshRedactRuleList => serde_json::to_value(list_redact_rules())?,
        McpTool::SshRedactRuleAdd => {
            let pattern = args["pattern"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("pattern required"))?;
            let replacement = args["replacement"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("replacement required"))?;
            serde_json::to_value(
                insert_redact_rule(pattern, replacement).map_err(McpError::internal)?,
            )?
        }
        McpTool::SshRedactRuleUpdate => {
            let pattern = args["pattern"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("pattern required"))?;
            let replacement = args["replacement"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("replacement required"))?;
            let renamed = args["new_pattern"].as_str().unwrap_or(pattern);
            serde_json::to_value(
                update_redact_rule(pattern, renamed, replacement).map_err(McpError::internal)?,
            )?
        }
        McpTool::SshRedactRuleRemove => {
            let pattern = args["pattern"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("pattern required"))?;
            require_force(
                &args,
                "that class of secret stops being redacted in every audit record, webhook \
                 notification, playbook result and diagnostic export",
            )?;
            serde_json::to_value(delete_redact_rule(pattern).map_err(McpError::internal)?)?
        }
        McpTool::SshRedactRuleReset => {
            reset_default_rules().map_err(McpError::internal)?;
            serde_json::to_value(list_redact_rules())?
        }
        McpTool::SshHighlightRuleList => serde_json::to_value(list_highlight_rules())?,
        McpTool::SshHighlightRuleAdd => {
            let keyword = args["keyword"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("keyword required"))?;
            let name = args["name"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("name required"))?;
            let color = args["color"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("color required"))?;
            // A literal rule is escaped here rather than by handing `insert_rule`
            // an `is_regex: false` rule: that field is a migration input, and
            // `normalize_rule` consumes it by escaping the keyword and writing
            // `true` back, so nothing ever stores a non-regex rule.
            let rule = agent2ssh::types::HighlightRule {
                keyword: maybe_escaped(keyword, &args),
                name: name.to_string(),
                color: color.to_string(),
                enabled: true,
                is_regex: true,
                is_case_sensitive: args["case_sensitive"].as_bool().unwrap_or(false),
            };
            serde_json::to_value(insert_highlight_rule(rule).map_err(McpError::internal)?)?
        }
        McpTool::SshHighlightRuleUpdate => {
            let keyword = args["keyword"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("keyword required"))?;
            // Every field left out keeps its current value, so the rule has to be
            // read before it can be rewritten.
            let existing = list_highlight_rules()
                .into_iter()
                .find(|rule| rule.keyword == keyword)
                .ok_or_else(|| {
                    McpError::internal(format!("no highlight rule matches this keyword: {keyword}"))
                })?;
            let escape_new_keyword = args["literal"].as_bool() == Some(true);
            if escape_new_keyword && args["new_keyword"].as_str().is_none() {
                return Err(McpError::internal(
                    "literal escapes new_keyword, so it needs one; the rule's current keyword \
                     is already escaped",
                ));
            }
            let next_keyword = match args["new_keyword"].as_str() {
                Some(new_keyword) => maybe_escaped(new_keyword, &args),
                None => existing.keyword.clone(),
            };
            let rule = agent2ssh::types::HighlightRule {
                keyword: next_keyword,
                name: args["name"]
                    .as_str()
                    .map(str::to_string)
                    .unwrap_or(existing.name),
                color: args["color"]
                    .as_str()
                    .map(str::to_string)
                    .unwrap_or(existing.color),
                enabled: existing.enabled,
                is_regex: true,
                is_case_sensitive: args["case_sensitive"]
                    .as_bool()
                    .unwrap_or(existing.is_case_sensitive),
            };
            serde_json::to_value(update_highlight_rule(keyword, rule).map_err(McpError::internal)?)?
        }
        McpTool::SshHighlightRuleRemove => {
            let keyword = args["keyword"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("keyword required"))?;
            require_force(&args, "the terminal stops painting matches for it")?;
            serde_json::to_value(delete_highlight_rule(keyword).map_err(McpError::internal)?)?
        }
        McpTool::SshHighlightRuleReset => {
            serde_json::to_value(reset_highlight_rules().map_err(McpError::internal)?)?
        }
        McpTool::SshAlgoPrefsGet => serde_json::to_value(AlgoPrefsState::snapshot())?,
        McpTool::SshAlgoPrefsSet => {
            // Start from what is in effect and override only what was given, so
            // setting one list does not silently reset the other seven.
            let mut prefs: SshAlgoPrefs = AlgoPrefsState::snapshot().prefs;
            let mut changed = false;
            changed |= apply_override(&mut prefs.kex, args["kex"].as_str());
            changed |= apply_override(&mut prefs.hostkey, args["hostkey"].as_str());
            changed |= apply_override(&mut prefs.cipher_cs, args["cipher_cs"].as_str());
            changed |= apply_override(&mut prefs.cipher_sc, args["cipher_sc"].as_str());
            changed |= apply_override(&mut prefs.mac_cs, args["mac_cs"].as_str());
            changed |= apply_override(&mut prefs.mac_sc, args["mac_sc"].as_str());
            changed |= apply_override(&mut prefs.comp_cs, args["comp_cs"].as_str());
            changed |= apply_override(&mut prefs.comp_sc, args["comp_sc"].as_str());
            if !changed {
                return Err(McpError::internal(
                    "nothing to set: pass at least one algorithm list (kex, hostkey, cipher_cs, \
                     cipher_sc, mac_cs, mac_sc, comp_cs, comp_sc)",
                ));
            }
            save_algo_prefs(&prefs).map_err(McpError::internal)?;
            serde_json::to_value(AlgoPrefsState::snapshot())?
        }
        McpTool::SshAlgoPrefsClear => {
            reset_algo_prefs().map_err(McpError::internal)?;
            serde_json::to_value(AlgoPrefsState::snapshot())?
        }
        McpTool::LocalEnvironmentInspect => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?;
            let launch = local_launch_context(&args)?;
            let probe = match args.get("probe_version") {
                Some(value) => value
                    .as_bool()
                    .ok_or_else(|| McpError::invalid_args("probe_version must be a boolean"))?,
                None => false,
            };
            if !require_daemon_feature_if_reachable(LOCAL_ENVIRONMENT_INFO_CAPABILITY).await? {
                return Err(McpError::internal(
                    "local environment inspection requires a running daemon",
                )
                .with_kind("daemon_unavailable"));
            }
            let query = [
                ("host", Some(host)),
                ("cwd", launch.cwd.as_deref()),
                ("wsl_cwd", launch.wsl_cwd.as_deref()),
                ("program", launch.program.as_deref()),
                ("expected_program", launch.expected_program.as_deref()),
                ("probe_version", Some(if probe { "true" } else { "false" })),
            ]
            .into_iter()
            .filter_map(|(key, value)| value.map(|value| (key, value)))
            .collect::<Vec<_>>();
            match daemon_request_with_query::<Value>(
                reqwest::Method::GET,
                &["local-environments"],
                None,
                "local environment inspection",
                &query,
            )
            .await?
            {
                DaemonAttempt::Handled(result) => result,
                DaemonAttempt::Fallback => {
                    return Err(McpError::internal(
                        "local environment inspection requires a running daemon",
                    )
                    .with_kind("daemon_unavailable"))
                }
            }
        }
        // One-shot local exec prefers the daemon, which can raise an approval
        // card. When the daemon was not reached at all, the command runs in
        // this process and a high-risk command fails closed. A send that fails
        // after the request went out is not retried. Resident sessions stay
        // daemon-only: their shell lives in the daemon.
        McpTool::LocalTask => {
            use reqwest::Method;

            let action = args["action"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("action is required"))?;
            let required = |name: &str| {
                args[name]
                    .as_str()
                    .filter(|value| !value.trim().is_empty())
                    .ok_or_else(|| {
                        McpError::invalid_args(&format!("{name} is required for {action}"))
                    })
            };
            let source = mcp_source();
            let mut body = args.clone();
            let mut query = Vec::new();
            let (method, segments, payload) = match action {
                "start" => {
                    required("request_id")?;
                    required("host")?;
                    required("command")?;
                    body["source"] = json!(source);
                    (Method::POST, vec!["local-tasks"], Some(&body))
                }
                "lookup" => {
                    query.push(("request_id", required("request_id")?));
                    query.push(("source", args["source"].as_str().unwrap_or(&source)));
                    (Method::GET, vec!["local-tasks", "lookup"], None)
                }
                "list" => (Method::GET, vec!["local-tasks"], None),
                "status" => (Method::GET, vec!["local-tasks", required("task_id")?], None),
                "poll" => (
                    Method::POST,
                    vec!["local-tasks", required("task_id")?, "output"],
                    Some(&body),
                ),
                "result" => (
                    Method::GET,
                    vec!["local-tasks", required("task_id")?, "result"],
                    None,
                ),
                "stop" => (
                    Method::POST,
                    vec!["local-tasks", required("task_id")?, "stop"],
                    None,
                ),
                _ => return Err(McpError::invalid_args("unknown local_task action")),
            };
            let unavailable = || {
                McpError::internal(
                    "local tasks require a running daemon with local.tasks capability",
                )
                .with_kind("daemon_unavailable")
            };
            if !require_daemon_feature_if_reachable(LOCAL_TASKS_CAPABILITY).await? {
                return Err(unavailable());
            }
            let response = daemon_request_with_query::<Value>(method, &segments, payload, "/local-tasks", &query).await
                .map_err(|error| {
                    if action == "start" {
                        error.with_hint("Use local_task with action=lookup and the same request_id. A missing receipt does not establish that the command failed to run.")
                    } else {
                        error
                    }
                })?;
            match response {
                DaemonAttempt::Handled(value) => value,
                DaemonAttempt::Fallback => return Err(unavailable()),
            }
        }
        McpTool::LocalExec => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?
                .to_string();
            let command = args["command"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("command required"))?
                .to_string();
            let launch = local_launch_context(&args)?;
            let body = json!({
                "host": host,
                "command": command,
                "cwd": launch.cwd,
                "wsl_cwd": launch.wsl_cwd,
                "program": launch.program,
                "expected_program": launch.expected_program,
                "timeout_secs": args["timeout_secs"].as_u64(),
                "force": args["force"].as_bool().unwrap_or(false),
                "source": mcp_source(),
                "reason": args["reason"].as_str(),
                "change_id": args["change_id"].as_str(),
                "side_effect": args["side_effect"].as_str(),
            });
            let capabilities = launch.required_capabilities(LOCAL_EXEC_CWD_CAPABILITY);
            let attempt = if require_daemon_features_if_reachable(capabilities).await? {
                daemon_request::<Value>(
                    reqwest::Method::POST,
                    &["local-exec"],
                    Some(&body),
                    "local exec",
                )
                .await?
            } else {
                DaemonAttempt::Fallback
            };
            if let DaemonAttempt::Handled(result) = attempt {
                result
            } else {
                if (launch.has_directory() || launch.has_program_constraint())
                    && !agent2ssh::remote::is_loopback_addr(
                        &agent2ssh::remote::local_daemon_connect_addr(),
                    )
                {
                    return Err(McpError::internal(
                        "cannot apply a remote daemon's local launch constraints on this machine",
                    )
                    .with_kind("daemon_unavailable"));
                }
                let mut request = ExecRequest {
                    host,
                    command,
                    force: args["force"].as_bool().unwrap_or(false),
                    timeout_secs: args["timeout_secs"].as_u64(),
                    stdin: None,
                    max_output_bytes: None,
                    reason: args["reason"].as_str().map(str::to_string),
                    change_id: args["change_id"].as_str().map(str::to_string),
                    side_effect: args["side_effect"].as_str().map(str::to_string),
                    source: Some(mcp_source()),
                };
                let risk = authorize_local_mcp_exec_request(&mut request).await?;
                let result = exec_local_core_with_startup_info(request, &launch, None)
                    .await
                    .map_err(|error| exec_failure(error, risk))?;
                serde_json::to_value(result)?
            }
        }
        McpTool::ResidentSessionOpen => {
            let host = args["host"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("host required"))?
                .to_string();
            let launch = local_launch_context(&args)?;
            let reuse_key = optional_string_field(&args, "reuse_key")?;
            let expected_session_id = optional_string_field(&args, "expected_session_id")?;
            if let Some(id) = expected_session_id {
                if reuse_key.is_none() {
                    return Err(McpError::invalid_args(
                        "expected_session_id requires reuse_key",
                    ));
                }
                uuid::Uuid::parse_str(id)
                    .map_err(|_| McpError::invalid_args("expected_session_id must be a UUID"))?;
            }
            let [directory, environment] = launch.required_capabilities(RESIDENT_CWD_CAPABILITY);
            let capabilities = [directory, environment, reuse_key.map(|_| REUSE_CAPABILITY)];
            if !require_daemon_features_if_reachable(capabilities).await? {
                return Err(
                    McpError::internal("resident session open requires a running daemon")
                        .with_kind("daemon_unavailable"),
                );
            }
            let body = json!({
                "host": host,
                "cwd": launch.cwd,
                "wsl_cwd": launch.wsl_cwd,
                "program": launch.program,
                "expected_program": launch.expected_program,
                "reuse_key": reuse_key,
                "expected_session_id": expected_session_id,
                "force": args["force"].as_bool().unwrap_or(false),
                "source": mcp_source(),
                "reason": args["reason"].as_str(),
                "change_id": args["change_id"].as_str(),
            });
            resident_daemon_request("/resident-sessions", &body, "resident session open").await?
        }
        McpTool::ResidentSessionExec => {
            let session_id = args["session_id"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("session_id required"))?
                .to_string();
            let command = args["command"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("command required"))?
                .to_string();
            let body = json!({
                "command": command,
                "timeout_secs": args["timeout_secs"].as_u64(),
                "force": args["force"].as_bool().unwrap_or(false),
                "source": mcp_source(),
                "reason": args["reason"].as_str(),
                "change_id": args["change_id"].as_str(),
                "side_effect": args["side_effect"].as_str(),
            });
            let mut result = resident_daemon_request(
                &format!("/resident-sessions/{session_id}/exec"),
                &body,
                "resident session exec",
            )
            .await?;
            agent2ssh::resident_session::fill_legacy_command_status(&mut result);
            result
        }
        McpTool::ResidentSessionClose => {
            let session_id = args["session_id"]
                .as_str()
                .ok_or_else(|| McpError::invalid_args("session_id required"))?
                .to_string();
            resident_daemon_request(
                &format!("/resident-sessions/{session_id}"),
                &serde_json::Value::Null,
                "resident session close",
            )
            .await?
        }
        McpTool::ContainersStartService => {
            // Local to this process on purpose: the service it starts is on this
            // machine, and the CLI could always do it. Routing through the daemon
            // would make the tool fail when no daemon runs, which is exactly when a
            // person is likely to be bringing the machine up.
            let runtime = args["runtime"].as_str().map(str::to_string);
            let outcome = agent2ssh::container_runtime::start_local_service(runtime.as_deref())
                .map_err(|error| McpError::internal(error.to_string()))?;
            json!(outcome)
        }
    };

    // The tools whose payload is one command's result answer with the output as
    // text; the rest answer with compact JSON. Either way every stdout/stderr in
    // the payload is bounded before it leaves.
    let exec_like = matches!(
        tool,
        McpTool::SshExec | McpTool::LocalExec | McpTool::ResidentSessionExec
    );
    Ok(agent2ssh_mcp_output::tool_success_formatted(
        exec_like,
        payload,
        inline_cap,
        output_format,
    )?)
}

#[cfg(test)]
mod protocol_tests {
    use super::*;

    #[test]
    fn unknown_and_duplicate_batch_errors_never_advise_replay() {
        let unknown = McpError::internal("lost response").with_details(serde_json::Map::from_iter(
            [("outcome_unknown".into(), json!(true))],
        ));
        for error in [
            unknown,
            McpError::internal("already reserved").with_kind("work_result_unavailable"),
        ] {
            let result = annotate_batch_start_error(error, &json!("batch-id"));
            assert_eq!(result.details.as_ref().unwrap()["request_id"], "batch-id");
            let hint = result.hint.unwrap();
            assert!(
                hint.contains("Do not replay")
                    && hint.contains("batch_request_id")
                    && hint.contains("Expiry")
            );
        }
    }

    #[test]
    fn a_revision_the_server_speaks_is_echoed() {
        for version in SUPPORTED_PROTOCOL_VERSIONS {
            assert_eq!(negotiate_protocol_version(Some(version)), *version);
        }
    }

    #[test]
    fn an_unknown_or_missing_revision_gets_the_newest_the_server_speaks() {
        let newest = SUPPORTED_PROTOCOL_VERSIONS[0];
        assert_eq!(negotiate_protocol_version(None), newest);
        assert_eq!(negotiate_protocol_version(Some("2099-01-01")), newest);
        assert_eq!(negotiate_protocol_version(Some("")), newest);
        assert_eq!(negotiate_protocol_version(Some("not a date")), newest);
    }
}
