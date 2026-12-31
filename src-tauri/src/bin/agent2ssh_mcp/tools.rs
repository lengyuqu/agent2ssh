use serde_json::{json, Value};

use super::McpError;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(clippy::enum_variant_names)]
pub(super) enum McpTool {
    SshListHosts,
    SshHostInfo,
    SshHostUpdate,
    SshMemorySearch,
    SshMemoryRead,
    SshMemoryWrite,
    SshMemoryHistory,
    SshListDaemons,
    SshImportConfig,
    SshAddHost,
    SshRemoveHost,
    SshExec,
    SshLoadTools,
    SshTaskStart,
    SshTaskStartMulti,
    SshTransfer,
    SshTaskPoll,
    SshTaskStatus,
    SshTaskStop,
    SshTaskList,
    SshTaskResult,
    SshPing,
    SshExecMulti,
    SshExecCompare,
    SshAudit,
    SshAuditExport,
    SshSftpRead,
    SshSftpBatch,
    SshSftpWrite,
    SshSftpFile,
    SshSftpChmod,
    SshSftpLs,
    SshSftpStat,
    SshSftpMkdir,
    SshSftpRename,
    SshSftpRm,
    SshSftpRmdir,
    SshSftpRmRf,
    SshSftpUpload,
    SshSftpDownload,
    SshSessionOpen,
    SshSessionUsage,
    SshSessionWrite,
    SshSessionRead,
    SshSessionClose,
    SshSessionList,
    SshForwardAdd,
    SshForwardControl,
    SshForwardList,
    SshForwardRemove,
    SshRiskCheck,
    SshGateStatus,
    SshApprovalList,
    SshApprovalRespond,
    SshPlaybookList,
    SshSnippetRun,
    SshPlaybookDelete,
    SshPlaybookSave,
    SshPlaybookRun,
    SshPlaybookStatus,
    SshPlaybookDryRun,
    SshSnippetList,
    SshSnippetSave,
    SshSnippetDelete,
    SshConnectionStatus,
    SshConnect,
    SshDisconnect,
    SshWebhookConfig,
    SshConfigExport,
    SshConfigImport,
    SshConfigImportPreview,
    SshDoctor,
    SshMetrics,
    SshPreviewExec,
    SshApprovalPoliciesList,
    SshApprovalCheck,
    SshHealthSnapshot,
    SshDaemonDiagnose,
    SshDaemonVersionCheck,
    SshDaemonsView,
    SshMetricsTrend,
    SshEventsSubscribe,
    SshSyncDiff,
    SshSyncExport,
    SshRedactRuleList,
    SshRedactRuleAdd,
    SshRedactRuleUpdate,
    SshRedactRuleRemove,
    SshRedactRuleReset,
    SshHighlightRuleList,
    SshHighlightRuleAdd,
    SshHighlightRuleUpdate,
    SshHighlightRuleRemove,
    SshHighlightRuleReset,
    SshAlgoPrefsGet,
    SshAlgoPrefsSet,
    SshAlgoPrefsClear,
    LocalEnvironmentInspect,
    LocalExec,
    LocalTask,
    ResidentSessionOpen,
    ResidentSessionExec,
    ResidentSessionClose,
    ContainersStartService,
}

impl McpTool {
    pub(super) fn is_host_context(self) -> bool {
        matches!(
            self,
            Self::SshHostInfo
                | Self::SshHostUpdate
                | Self::SshMemorySearch
                | Self::SshMemoryRead
                | Self::SshMemoryWrite
                | Self::SshMemoryHistory
        )
    }
}

pub(super) struct ToolCall {
    pub(super) tool: McpTool,
    pub(super) args: Value,
}

/// What `tools/list` offers: the registry narrowed to the configured profile
/// (see `catalog`), each tool with its annotations. Every tool in the registry
/// remains callable by name whether or not it is listed.
// The stdio process serves one MCP session; each new client process starts
// from its own environment profile. No tool visibility state is daemon-global.
static PROFILE: std::sync::LazyLock<std::sync::Mutex<super::agent2ssh_mcp_catalog::Profile>> =
    std::sync::LazyLock::new(|| {
        std::sync::Mutex::new(super::agent2ssh_mcp_catalog::Profile::from_env())
    });

pub(super) fn tools_list() -> Vec<Value> {
    let profile = PROFILE.lock().unwrap_or_else(|error| error.into_inner());
    super::agent2ssh_mcp_catalog::listed_tools(tool_definitions(), &profile)
}

pub(super) fn server_instructions() -> String {
    let profile = PROFILE.lock().unwrap_or_else(|error| error.into_inner());
    let definitions = tool_definitions();
    let total = definitions.len();
    let hidden = total - super::agent2ssh_mcp_catalog::listed_tools(definitions, &profile).len();
    super::agent2ssh_mcp_catalog::instructions(&profile, hidden)
}

pub(super) fn load_tools(args: &Value) -> Result<(Value, bool), McpError> {
    let groups: Vec<String> = match args.get("groups") {
        Some(groups) => serde_json::from_value(groups.clone()).map_err(McpError::internal)?,
        None => Vec::new(),
    };
    PROFILE
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .load(&groups)
        .map_err(|error| McpError::invalid_args(&error))
}

pub(super) fn resolve_tool_call(name: &str, mut args: Value) -> Result<ToolCall, McpError> {
    let definitions = tool_definitions();
    let definition = definitions
        .iter()
        .find(|definition| definition.get("name").and_then(Value::as_str) == Some(name))
        .ok_or_else(|| McpError::unknown_tool(name))?;
    let tool = tool_kind(name).ok_or_else(|| McpError::unknown_tool(name))?;
    // Decode context inputs against the frozen G1 DTOs. Their argument failures
    // use the same structured error body as daemon failures.
    if !tool.is_host_context() {
        validate_required_args(definition, &args)?;
        validate_execution_args(tool, definition, &args)?;
    }
    if tool == McpTool::SshSftpChmod {
        // The dedicated tool uses familiar octal notation. The shared file
        // operation and daemon use the numeric permission bits.
        let mode = args["mode"]
            .as_str()
            .filter(|value| {
                (3..=4).contains(&value.len()) && value.bytes().all(|b| matches!(b, b'0'..=b'7'))
            })
            .ok_or_else(|| {
                McpError::invalid_args(
                    "mode must be a 3 or 4 digit octal string such as 600 or 0755",
                )
            })?;
        let bits = u32::from_str_radix(mode, 8).map_err(McpError::internal)?;
        args["mode"] = json!(bits);
        args["action"] = json!("chmod");
    }
    Ok(ToolCall { tool, args })
}

fn tool_kind(name: &str) -> Option<McpTool> {
    match name {
        "ssh_list_hosts" => Some(McpTool::SshListHosts),
        "ssh_host_info" => Some(McpTool::SshHostInfo),
        "ssh_host_update" => Some(McpTool::SshHostUpdate),
        "ssh_memory_search" => Some(McpTool::SshMemorySearch),
        "ssh_memory_read" => Some(McpTool::SshMemoryRead),
        "ssh_memory_write" => Some(McpTool::SshMemoryWrite),
        "ssh_memory_history" => Some(McpTool::SshMemoryHistory),
        "ssh_list_daemons" => Some(McpTool::SshListDaemons),
        "ssh_import_config" => Some(McpTool::SshImportConfig),
        "ssh_add_host" => Some(McpTool::SshAddHost),
        "ssh_remove_host" => Some(McpTool::SshRemoveHost),
        "ssh_exec" => Some(McpTool::SshExec),
        "ssh_load_tools" => Some(McpTool::SshLoadTools),
        "ssh_task_start_multi" => Some(McpTool::SshTaskStartMulti),
        "ssh_transfer" => Some(McpTool::SshTransfer),
        "ssh_task_start" => Some(McpTool::SshTaskStart),
        "ssh_task_poll" => Some(McpTool::SshTaskPoll),
        "ssh_task_status" => Some(McpTool::SshTaskStatus),
        "ssh_task_stop" => Some(McpTool::SshTaskStop),
        "ssh_task_list" => Some(McpTool::SshTaskList),
        "ssh_task_result" => Some(McpTool::SshTaskResult),
        "ssh_ping" => Some(McpTool::SshPing),
        "ssh_exec_multi" => Some(McpTool::SshExecMulti),
        "ssh_exec_compare" => Some(McpTool::SshExecCompare),
        "ssh_audit" => Some(McpTool::SshAudit),
        "ssh_audit_export" => Some(McpTool::SshAuditExport),
        "ssh_sftp_batch" => Some(McpTool::SshSftpBatch),
        "ssh_sftp_read" => Some(McpTool::SshSftpRead),
        "ssh_sftp_write" => Some(McpTool::SshSftpWrite),
        "ssh_sftp_file" => Some(McpTool::SshSftpFile),
        "ssh_sftp_chmod" => Some(McpTool::SshSftpChmod),
        "ssh_sftp_ls" => Some(McpTool::SshSftpLs),
        "ssh_sftp_stat" => Some(McpTool::SshSftpStat),
        "ssh_sftp_mkdir" => Some(McpTool::SshSftpMkdir),
        "ssh_sftp_rename" => Some(McpTool::SshSftpRename),
        "ssh_sftp_rm" => Some(McpTool::SshSftpRm),
        "ssh_sftp_rmdir" => Some(McpTool::SshSftpRmdir),
        "ssh_sftp_rm_rf" => Some(McpTool::SshSftpRmRf),
        "ssh_sftp_upload" => Some(McpTool::SshSftpUpload),
        "ssh_sftp_download" => Some(McpTool::SshSftpDownload),
        "ssh_session_usage" => Some(McpTool::SshSessionUsage),
        "ssh_session_open" => Some(McpTool::SshSessionOpen),
        "ssh_session_write" => Some(McpTool::SshSessionWrite),
        "ssh_session_read" => Some(McpTool::SshSessionRead),
        "ssh_session_close" => Some(McpTool::SshSessionClose),
        "ssh_session_list" => Some(McpTool::SshSessionList),
        "ssh_forward_control" => Some(McpTool::SshForwardControl),
        "ssh_forward_add" => Some(McpTool::SshForwardAdd),
        "ssh_forward_list" => Some(McpTool::SshForwardList),
        "ssh_forward_remove" => Some(McpTool::SshForwardRemove),
        "ssh_risk_check" => Some(McpTool::SshRiskCheck),
        "ssh_gate_status" => Some(McpTool::SshGateStatus),
        "ssh_approval_list" => Some(McpTool::SshApprovalList),
        "ssh_approval_respond" => Some(McpTool::SshApprovalRespond),
        "ssh_playbook_save" => Some(McpTool::SshPlaybookSave),
        "ssh_playbook_delete" => Some(McpTool::SshPlaybookDelete),
        "ssh_snippet_run" => Some(McpTool::SshSnippetRun),
        "ssh_playbook_list" => Some(McpTool::SshPlaybookList),
        "ssh_playbook_status" => Some(McpTool::SshPlaybookStatus),
        "ssh_playbook_run" => Some(McpTool::SshPlaybookRun),
        "ssh_playbook_dry_run" => Some(McpTool::SshPlaybookDryRun),
        "ssh_snippet_list" => Some(McpTool::SshSnippetList),
        "ssh_snippet_save" => Some(McpTool::SshSnippetSave),
        "ssh_snippet_delete" => Some(McpTool::SshSnippetDelete),
        "ssh_connection_status" => Some(McpTool::SshConnectionStatus),
        "ssh_connect" => Some(McpTool::SshConnect),
        "ssh_disconnect" => Some(McpTool::SshDisconnect),
        "ssh_webhook_config" => Some(McpTool::SshWebhookConfig),
        "ssh_config_export" => Some(McpTool::SshConfigExport),
        "ssh_config_import" => Some(McpTool::SshConfigImport),
        "ssh_config_import_preview" => Some(McpTool::SshConfigImportPreview),
        "ssh_doctor" => Some(McpTool::SshDoctor),
        "ssh_metrics" => Some(McpTool::SshMetrics),
        "ssh_preview_exec" => Some(McpTool::SshPreviewExec),
        "ssh_approval_policies_list" => Some(McpTool::SshApprovalPoliciesList),
        "ssh_approval_check" => Some(McpTool::SshApprovalCheck),
        "ssh_health_snapshot" => Some(McpTool::SshHealthSnapshot),
        "ssh_daemon_diagnose" => Some(McpTool::SshDaemonDiagnose),
        "ssh_daemon_version_check" => Some(McpTool::SshDaemonVersionCheck),
        "ssh_daemons_view" => Some(McpTool::SshDaemonsView),
        "ssh_metrics_trend" => Some(McpTool::SshMetricsTrend),
        "ssh_events_subscribe" => Some(McpTool::SshEventsSubscribe),
        "ssh_sync_diff" => Some(McpTool::SshSyncDiff),
        "ssh_sync_export" => Some(McpTool::SshSyncExport),
        "ssh_redact_rule_list" => Some(McpTool::SshRedactRuleList),
        "ssh_redact_rule_add" => Some(McpTool::SshRedactRuleAdd),
        "ssh_redact_rule_update" => Some(McpTool::SshRedactRuleUpdate),
        "ssh_redact_rule_remove" => Some(McpTool::SshRedactRuleRemove),
        "ssh_redact_rule_reset" => Some(McpTool::SshRedactRuleReset),
        "ssh_highlight_rule_list" => Some(McpTool::SshHighlightRuleList),
        "ssh_highlight_rule_add" => Some(McpTool::SshHighlightRuleAdd),
        "ssh_highlight_rule_update" => Some(McpTool::SshHighlightRuleUpdate),
        "ssh_highlight_rule_remove" => Some(McpTool::SshHighlightRuleRemove),
        "ssh_highlight_rule_reset" => Some(McpTool::SshHighlightRuleReset),
        "ssh_algo_prefs_get" => Some(McpTool::SshAlgoPrefsGet),
        "ssh_algo_prefs_set" => Some(McpTool::SshAlgoPrefsSet),
        "ssh_algo_prefs_clear" => Some(McpTool::SshAlgoPrefsClear),
        "local_environment_inspect" => Some(McpTool::LocalEnvironmentInspect),
        "local_exec" => Some(McpTool::LocalExec),
        "local_task" => Some(McpTool::LocalTask),
        "resident_session_open" => Some(McpTool::ResidentSessionOpen),
        "resident_session_exec" => Some(McpTool::ResidentSessionExec),
        "resident_session_close" => Some(McpTool::ResidentSessionClose),
        "containers_start_service" => Some(McpTool::ContainersStartService),
        _ => None,
    }
}

fn validate_execution_args(
    tool: McpTool,
    definition: &Value,
    args: &Value,
) -> Result<(), McpError> {
    let managed_entry = matches!(tool, McpTool::SshExec | McpTool::SshTaskStart);
    let execution_tool = managed_entry
        || matches!(
            tool,
            McpTool::SshTaskStartMulti
                | McpTool::SshExecMulti
                | McpTool::SshExecCompare
                | McpTool::SshPlaybookRun
                | McpTool::SshSnippetRun
                | McpTool::SshPreviewExec
                | McpTool::LocalExec
                | McpTool::ResidentSessionExec
                | McpTool::SshTaskList
                | McpTool::SshTaskStatus
                | McpTool::SshTaskPoll
                | McpTool::SshTaskResult
                | McpTool::SshTaskStop
        );
    if !execution_tool {
        return Ok(());
    }
    let fields = args
        .as_object()
        .ok_or_else(|| McpError::invalid_args("arguments must be an object"))?;
    if managed_entry
        && fields
            .get("privileged")
            .is_some_and(|value| !value.is_boolean())
    {
        return Err(McpError::invalid_args("privileged must be a boolean"));
    }
    let managed = managed_entry && args["privileged"] == true;
    if managed {
        // Frozen v1 request rejects unknown fields, including null or false
        // values of prohibited fields. Only the client selector and presentation
        // options are stripped before that validation.
        return Ok(());
    }
    if managed_entry
        && (fields.contains_key("method")
            || fields.contains_key("required_output_mode")
            || (tool == McpTool::SshExec && fields.contains_key("request_id")))
    {
        return Err(McpError::invalid_args(
            "Managed task fields require privileged=true",
        ));
    }
    if tool == McpTool::SshTaskList
        && fields.contains_key("request_id")
        && (fields.contains_key("batch_request_id") || fields.contains_key("batch_source"))
    {
        return Err(McpError::invalid_args(
            "request_id is separate from batch lookup arguments",
        ));
    }
    let properties = &definition["inputSchema"]["properties"];
    if fields.keys().any(|field| {
        properties.get(field).is_none()
            && field != "output_format"
            && !(tool == McpTool::SshTaskStart
                && matches!(field.as_str(), "expected_route" | "max_output_bytes"))
    }) {
        return Err(McpError::invalid_args(
            "Unsupported argument for this execution tool",
        ));
    }
    Ok(())
}

fn validate_required_args(definition: &Value, args: &Value) -> Result<(), McpError> {
    let Some(required) = definition
        .get("inputSchema")
        .and_then(|schema| schema.get("required"))
        .and_then(Value::as_array)
    else {
        return Ok(());
    };
    if required.is_empty() {
        return Ok(());
    }
    let object = args
        .as_object()
        .ok_or_else(|| McpError::invalid_args("arguments must be an object"))?;
    for field in required.iter().filter_map(Value::as_str) {
        if object.get(field).is_none_or(Value::is_null) {
            return Err(McpError::invalid_args(format!("{field} required")));
        }
    }
    Ok(())
}

pub(super) fn tool_definitions() -> Vec<Value> {
    let host_filters = json!({
        "host": {"type":"string","minLength":1,"description":"Exact, case-sensitive SSH alias."},
        "ip": {"type":"string","minLength":1,"description":"Exact IPv4 or IPv6 address, or CIDR such as 192.0.2.0/24 or 2001:db8::/64. Matches all configured aliases for the address, without DNS lookups."},
        "group": {"type":"string","minLength":1,"description":"Exact, case-sensitive group ID or local display name."},
        "keyword": {"type":"string","minLength":1,"description":"Case-insensitive substring of alias, address, user, group, tags, environment, role or owner."}
    });
    let mut inventory_filters = host_filters.clone();
    inventory_filters["daemon_alias"] = json!({"type":"string","description":"Configured daemon alias. Omit for the local host registry."});
    let context_daemon =
        json!({"type":"string","enum":["localhost"],"description":"The local daemon by default."});
    let context_format = json!({"type":"string","enum":["text","json","compact","summary"]});
    let privilege = json!({"type":"string","enum":["available","unavailable","unknown"]});
    let memory_scope = json!({"type":"string","enum":["connection"]});
    let memory_tags = json!({"type":"array","items":{"type":"string"}});
    let memory_limit = json!({
        "type":"integer","minimum":1,
        "maximum": agent2ssh::host_context::MAX_PAGE_LIMIT,
        "default": agent2ssh::host_context::DEFAULT_PAGE_LIMIT
    });
    json!([
                {
                    "name": "ssh_list_hosts",
                    "description": "List visible SSH profiles. Combine host, ip, group and keyword to narrow results. No match returns an empty list. With daemon_alias, use the remote group ID. Remote scope still applies. Local profiles include available connection context and shared memory counts when the daemon supports them.",
                    "inputSchema": { "type": "object", "properties": inventory_filters }
                },
                {
                    "name": "ssh_host_info",
                    "description": "Read the local connection binding, profile revision, sudo/su state and memory count. To query an original write receipt, give both request_id and operation.",
                    "inputSchema": {
                        "type": "object", "required": ["host"], "additionalProperties": false,
                        "dependentRequired": {"request_id":["operation"], "operation":["request_id"]},
                        "properties": {
                            "host": {"type":"string"},
                            "daemon_alias": context_daemon,
                            "output_format": context_format,
                            "request_id": {"type":"string"},
                            "operation": {"type":"string","enum":["profile_patch","memory_write"]}
                        }
                    }
                },
                {
                    "name": "ssh_host_update",
                    "description": "Update the recorded sudo and/or su state using the binding and profile revision from ssh_host_info. This only saves metadata. Use a unique request_id and look up that receipt if the write result is unknown.",
                    "inputSchema": {
                        "type": "object", "required": ["host", "binding", "expected_revision", "request_id", "patch"],
                        "additionalProperties": false,
                        "properties": {
                            "host": {"type":"string"}, "binding": {"type":"string"},
                            "daemon_alias": context_daemon, "output_format": context_format,
                            "expected_revision": {"type":"string"}, "request_id": {"type":"string"},
                            "patch": {
                                "type":"object","minProperties":1,"additionalProperties":false,
                                "properties":{"sudo":privilege,"su":privilege}
                            }
                        }
                    }
                },
                {
                    "name": "ssh_memory_search",
                    "description": "Search visible connection memory, or pass an empty query to list it. Returns summaries and an optional next_cursor.",
                    "inputSchema": {
                        "type": "object", "required": ["host", "binding", "scope"], "additionalProperties": false,
                        "properties": {
                            "host": {"type":"string"}, "binding": {"type":"string"}, "scope": memory_scope,
                            "daemon_alias": context_daemon, "output_format": context_format,
                            "query": {"type":"string","default":""}, "tags": memory_tags,
                            "include_archived": {"type":"boolean","default":false},
                            "limit": memory_limit, "cursor": {"type":"string"}
                        }
                    }
                },
                {
                    "name": "ssh_memory_read",
                    "description": "Read the Markdown body and metadata for a visible memory entry. Pass revision only to read a specific historical version.",
                    "inputSchema": {
                        "type": "object", "required": ["host", "binding", "scope", "entry_id"], "additionalProperties": false,
                        "properties": {
                            "host": {"type":"string"}, "binding": {"type":"string"}, "scope": memory_scope,
                            "daemon_alias": context_daemon, "output_format": context_format,
                            "entry_id": {"type":"string"}, "revision": {"type":"string"}
                        }
                    }
                },
                {
                    "name": "ssh_memory_write",
                    "description": "Create, replace, archive or restore connection memory. Replace supplies the entire new title, body, category and tags. Body is UTF-8 Markdown up to 32 KiB. Use a unique request_id and look up that receipt if the write result is unknown.",
                    "inputSchema": {
                        "type": "object", "required": ["host", "binding", "scope", "action", "request_id"],
                        "additionalProperties": false,
                        "properties": {
                            "host": {"type":"string"}, "binding": {"type":"string"}, "scope": memory_scope,
                            "daemon_alias": context_daemon, "output_format": context_format,
                            "action": {"type":"string","enum":["create","replace","archive","restore"]},
                            "request_id": {"type":"string"},
                            "entry_id": {"type":"string"}, "expected_revision": {"type":"string"},
                            "restore_revision": {"type":"string"},
                            "title": {"type":"string"}, "body": {"type":"string"},
                            "category": {"type":"string"}, "tags": memory_tags
                        },
                        "oneOf": [
                            {
                                "properties":{"action":{"const":"create"}},
                                "required":["title","body"],
                                "not":{"anyOf":[{"required":["entry_id"]},{"required":["expected_revision"]},{"required":["restore_revision"]}]}
                            },
                            {
                                "properties":{"action":{"const":"replace"}},
                                "required":["entry_id","expected_revision","title","body"],
                                "not":{"required":["restore_revision"]}
                            },
                            {
                                "properties":{"action":{"const":"archive"}},
                                "required":["entry_id","expected_revision"],
                                "not":{"anyOf":[{"required":["title"]},{"required":["body"]},{"required":["category"]},{"required":["tags"]},{"required":["restore_revision"]}]}
                            },
                            {
                                "properties":{"action":{"const":"restore"}},
                                "required":["entry_id","expected_revision","restore_revision"],
                                "not":{"anyOf":[{"required":["title"]},{"required":["body"]},{"required":["category"]},{"required":["tags"]}]}
                            }
                        ]
                    }
                },
                {
                    "name": "ssh_memory_history",
                    "description": "List visible memory revision summaries, newest first. Use next_cursor to continue or ssh_memory_read with a revision to read its body.",
                    "inputSchema": {
                        "type": "object", "required": ["host", "binding", "scope", "entry_id"], "additionalProperties": false,
                        "properties": {
                            "host": {"type":"string"}, "binding": {"type":"string"}, "scope": memory_scope,
                            "daemon_alias": context_daemon, "output_format": context_format,
                            "entry_id": {"type":"string"}, "limit": memory_limit, "cursor": {"type":"string"}
                        }
                    }
                },
                {
                    "name": "ssh_list_daemons",
                    "description": "List all configured daemons (localhost + remote daemons from ~/.agent2ssh/remotes.toml). Returns alias, url, and connected status for each.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_import_config",
                    "description": "Import SSH host profiles from ~/.ssh/config (or a custom path). Skips aliases that already exist.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "path": { "type": "string", "description": "Path to ssh config (default: ~/.ssh/config)." }
                        }
                    }
                },
                {
                    "name": "ssh_add_host",
                    "description": "Create or update an SSH host profile.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["name", "host"],
                        "properties": {
                            "name":      { "type": "string" },
                            "host":      { "type": "string" },
                            "user":      { "type": "string" },
                            "port":      { "type": "integer" },
                            "key_path":  { "type": "string" },
                            "password":  { "type": "string", "description": "SSH password for password-based authentication. Prefer key_path for production." },
                            "jump_host": { "type": "string", "description": "Host profile alias to use as ProxyJump bastion." },
                            "tags":      { "type": "array", "items": { "type": "string" } },
                            "env":       { "type": "string", "description": "Environment label for grouping hosts." },
                            "role":      { "type": "string", "description": "Role label for grouping hosts." },
                            "owner":     { "type": "string", "description": "Owner label for grouping hosts." }
                        }
                    }
                },
                {
                    "name": "ssh_remove_host",
                    "description": "Remove a configured SSH host profile by alias.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["name"],
                        "properties": {
                            "name": { "type": "string", "description": "The host alias to remove." }
                        }
                    }
                },
                {
                    "name": "ssh_load_tools",
                    "description": "List available tool groups and load optional groups into this MCP session. Omit groups for discovery or use all for every group; repeat loads are idempotent. Does not change permissions.",
                    "inputSchema": {"type":"object","properties":{"groups":{"type":"array","items":{"type":"string","enum":["core","ops","admin","rules","diagnostics","all"]}}}}
                },
                {
                    "name": "ssh_task_start_multi","description":"Preflight every target and start independent daemon SSH tasks. Poll each returned task_id for incremental progress; no automatic retries.",
                    "inputSchema":{"type":"object","required":["hosts","command"],"properties":{
                        "hosts":{"type":"array","items":{"type":"string"}},"tags":{"type":"array","items":{"type":"string"}},"command":{"type":"string"},
                        "force":{"type":"boolean"},"timeout_secs":{"type":"integer"},"request_id":{"type":"string"},"reason":{"type":"string"}
                    }}
                },
                {
                    "name": "ssh_transfer","description":"Start, list, pause, resume or inspect verified daemon transfers. Success reports status=succeeded and phase=completed. Check verification_method: remote_sha256 hashes on the SSH host, sftp_readback reports progress in phase_bytes/phase_total. Resume with the same transfer_id, even after all bytes were staged.",
                    "inputSchema":{"type":"object","required":["action"],"properties":{
                        "action":{"type":"string","enum":["start","list","status","pause","resume"]},
                        "host":{"type":"string"},"operation":{"type":"string","enum":["upload","download"]},
                        "path":{"type":"string","description":"Absolute remote file path"},"local_path":{"type":"string","description":"Absolute local path on daemon machine"},
                        "transfer_id":{"type":"string","format":"uuid"},"replace":{"type":"boolean","description":"Create if missing. Set true to also allow replacing an existing regular file."}
                    }}
                },
                {
                    "name": "ssh_task_start", "description": "Start a daemon-owned SSH task; returns task_id immediately, including while awaiting approval. Optional request_id prevents duplicate dispatch while the task is retained and for 24 hours across daemon restarts. Set privileged=true with request_id for a managed SSH task when the local daemon supports the method. Verification stays in the desktop app.",
                    "inputSchema": {"type":"object","required":["host","command"],"properties":{
                        "host":{"type":"string"},"command":{"type":"string"},"force":{"type":"boolean"},"stdin":{"type":"string"},
                        "output_format":{"type":"string","enum":["text","json","compact","summary"],"description":"Optional result presentation; structuredContent is preserved"},
                        "timeout_secs":{"type":"integer"},"reason":{"type":"string"},"change_id":{"type":"string"},"side_effect":{"type":"string"},
                        "request_id":{"type":"string","description":"Stable request ID. Required for managed tasks."},
                        "privileged":{"type":"boolean","description":"Explicitly request a managed task over the local daemon."},
                        "method":{"type":"string","enum":["sudo","su"],"description":"Managed method. Omit for sudo."},
                        "required_output_mode":{"type":["string","null"],"enum":["separate","combined",null],"description":"Optional required format of managed business output."}}}
                },
                {
                    "name": "ssh_task_poll", "description": "Read byte-addressed stdout/stderr pages from a task. Pass prior next_offset; a gap means discarded older bytes.",
                    "inputSchema": {"type":"object","required":["task_id"],"properties":{"task_id":{"type":"string"},"stdout_offset":{"type":"integer","minimum":0},"stderr_offset":{"type":"integer","minimum":0},"max_bytes":{"type":"integer","minimum":1,"maximum":65536}}}
                },
                {
                    "name": "ssh_task_status", "description": "Read status of a daemon-owned SSH task without consuming output.",
                    "inputSchema": {"type":"object","required":["task_id"],"properties":{"task_id":{"type":"string"}}}
                },
                {
                    "name": "ssh_task_stop", "description": "Request channel-scoped remote termination; repeat safely. Cancelled means exit was confirmed or never dispatched; unknown means remote outcome was not confirmed.",
                    "inputSchema": {"type":"object","required":["task_id"],"properties":{"task_id":{"type":"string"}}}
                },
                {
                    "name": "ssh_task_list", "description": "List retained tasks. Use request_id for read-only recovery of an original managed task, or batch_request_id for batch recovery. If a result is unavailable, the outcome remains unknown; query or inspect audit and avoid replay.",
                    "inputSchema": {"type":"object","properties":{"request_id":{"type":"string","description":"Original managed task request ID for read-only lookup"},"batch_request_id":{"type":"string","description":"Original batch request ID for read-only lookup"},"batch_source":{"type":"string","description":"Original source, default current MCP source"}}}
                },
                {
                    "name": "ssh_task_result", "description": "Read bounded final command result or error for a completed task; inspect status before retrieving results.",
                    "inputSchema": {"type":"object","required":["task_id"],"properties":{"task_id":{"type":"string"}}}
                },
                {
                    "name": "ssh_exec",
                    "description": "Run a non-interactive command over SSH. The result is a header line (exit_code, duration_ms, risk_level, host) followed by stdout and stderr as printed; a non-zero exit code is a normal result, not an error. Output beyond max_output_bytes per stream is cut to its head and tail and the full text is saved to a local file named in the result. The daemon asks for high-risk commands by default and always requires human approval for built-in blocked commands, even with force=true. Explicit prohibitions still fail. Without a daemon, blocked commands cannot run. A failure is returned as an error result with a code in brackets (host_not_found, force_required, exec_timeout, ...) and a hint. Runs through the local Agent2SSH daemon when it is running: a command an approval policy covers then waits for a person to approve it in the desktop app, and fails with approval_rejected or approval_timed_out if they do not. Optionally forward ordinary exec to a remote daemon via daemon_alias. Set privileged=true with request_id for a managed task on the local daemon. It briefly waits and can return a task_id with in_progress=true. Use the original ID to check status or results. Complete approval or verification in the desktop app.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "command"],
                        "properties": {
                            "output_format": {"type":"string","enum":["text","json","compact","summary"],"description":"Optional result presentation; structuredContent is preserved"},
                            "privileged":   { "type": "boolean", "description": "Explicitly request a local daemon managed task. Requires request_id and excludes force, stdin and max_output_bytes." },
                            "request_id":   { "type": "string", "description": "Stable request ID required for a managed task." },
                            "method":       { "type": "string", "enum":["sudo","su"], "description": "Managed method. Omit for sudo." },
                            "required_output_mode": { "type":["string","null"], "enum":["separate","combined",null], "description": "Optional required format of managed business output." },
                            "host":         { "type": "string", "description": "Host profile alias, as listed by ssh_list_hosts." },
                            "command":      { "type": "string", "description": "The command line, run by the remote user's shell." },
                            "force":        { "type": "boolean", "description": "Does not replace a human decision on the daemon." },
                            "timeout_secs":     { "type": "integer", "description": "Stop waiting after N seconds (default 60). The error result carries the output printed so far. The remote process is NOT killed and may keep running; prefix the command with `timeout <secs>` when it must stop." },
                            "stdin":            { "type": "string", "description": "Pipe this string into the remote command's stdin." },
                            "max_output_bytes": { "type": "integer", "description": "How many bytes of stdout and of stderr the result carries inline (default 32768 each). Larger output keeps its head and tail; the full text is saved to a file named in the result." },
                            "daemon_alias":     { "type": "string", "description": "Forward this exec to a remote daemon by alias (omit or 'localhost' for local)." },
                            "reason":           { "type": "string", "description": "Optional reason/note for this operation (audit trail)." },
                            "change_id":        { "type": "string", "description": "Optional change/ticket ID for this operation (audit trail)." },
                            "side_effect":      { "type": "string", "description": "Optional side-effect description for the approval card and audit trail (e.g. 'triggers a Full GC, 100-300ms pause')." }
                        }
                    }
                },
                {
                    "name": "ssh_ping",
                    "description": "Check SSH reachability of one or more hosts. Returns reachable status and latency for each.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["hosts"],
                        "properties": {
                            "hosts":        { "type": "array", "items": { "type": "string" } },
                            "timeout_secs": { "type": "integer", "default": 5 }
                        }
                    }
                },
                {
                    "name": "ssh_exec_multi",
                    "description": "Run the same command on multiple hosts concurrently. Returns an array of per-host results. Supports optional batch strategy for concurrency limits, failure thresholds, and batched rollout.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["hosts", "command"],
                        "properties": {
                            "output_format": {"type":"string","enum":["text","json","compact","summary"],"description":"Optional result presentation; structuredContent is preserved"},
                            "hosts":        { "type": "array", "items": { "type": "string" }, "description": "List of host profile aliases." },
                            "command":      { "type": "string" },
                            "force":        { "type": "boolean" },
                            "timeout_secs": { "type": "integer" },
                            "tags":         { "type": "array", "items": { "type": "string" }, "description": "Expand hosts by tag." },
                            "strict_preflight":{"type":"boolean","description":"Resolve every target before any dispatch."},
                            "grouped":{"type":"boolean","description":"Store identical complete output streams once with member results."},
                            "only_anomalies":{"type":"boolean","description":"Group successful results and emit failures separately."},
                            "strategy":     {
                                "type": "object",
                                "description": "Optional batch execution strategy.",
                                "properties": {
                                    "concurrency":                { "type": "integer", "description": "Max concurrent hosts (0 = unlimited)." },
                                    "max_failures":               { "type": "integer", "description": "Stop after this many failures (0 = never stop)." },
                                    "batch_size":                 { "type": "integer", "description": "Execute in batches of this size." },
                                    "pause_between_batches_secs": { "type": "integer", "description": "Pause between batches (seconds)." }
                                }
                            },
                            "reason":       { "type": "string", "description": "Optional reason/note for this operation (audit trail)." },
                            "change_id":    { "type": "string", "description": "Optional change/ticket ID for this operation (audit trail)." }
                        }
                    }
                },
                {
                    "name": "ssh_exec_compare",
                    "description": "Compare execution results across multiple hosts. Groups by exit code and highlights stdout/stderr differences. Provide either results directly or run a command on multiple hosts.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "output_format": {"type":"string","enum":["text","json","compact","summary"],"description":"Optional result presentation; structuredContent is preserved"},
                            "hosts":        { "type": "array", "items": { "type": "string" }, "description": "List of host profile aliases to execute and compare." },
                            "command":      { "type": "string", "description": "Command to run on all hosts." },
                            "force":        { "type": "boolean" },
                            "timeout_secs": { "type": "integer" },
                            "tags":         { "type": "array", "items": { "type": "string" }, "description": "Expand hosts by tag." }
                        }
                    }
                },
                {
                    "name": "ssh_audit",
                    "description": "Return recent SSH execution audit log entries with optional filtering.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "limit":      { "type": "integer", "default": 20 },
                            "host":       { "type": "string", "description": "Filter by host alias." },
                            "risk_level": { "type": "string", "enum": ["low","medium","high","blocked"] },
                            "exit_code":  { "type": "integer", "description": "Filter by exit code." },
                            "since":      { "type": "string", "description": "ISO-8601 lower bound." },
                            "until":      { "type": "string", "description": "ISO-8601 upper bound." },
                            "search":     { "type": "string", "description": "Full-text search across command and host fields." },
                            "command_pattern": { "type": "string", "description": "Command pattern (glob-style: *, ?)." },
                            "host_env":   { "type": "string", "description": "Filter by host environment label." },
                            "host_role":  { "type": "string", "description": "Filter by host role label." },
                            "host_owner": { "type": "string", "description": "Filter by host owner label." }
                        }
                    }
                },
                {
                    "name": "ssh_audit_export",
                    "description": "Export audit log entries as JSONL or CSV format with optional filtering. Redaction is applied at write time so exported data preserves redaction.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["format"],
                        "properties": {
                            "format":     { "type": "string", "enum": ["jsonl", "csv"], "description": "Export format: jsonl (one JSON per line) or csv." },
                            "limit":      { "type": "integer", "default": 20 },
                            "host":       { "type": "string", "description": "Filter by host alias." },
                            "risk_level": { "type": "string", "enum": ["low","medium","high","blocked"] },
                            "exit_code":  { "type": "integer", "description": "Filter by exit code." },
                            "since":      { "type": "string", "description": "ISO-8601 lower bound." },
                            "until":      { "type": "string", "description": "ISO-8601 upper bound." },
                            "search":     { "type": "string", "description": "Full-text search across command and host fields." },
                            "command_pattern": { "type": "string", "description": "Command pattern (glob-style: *, ?)." },
                            "host_env":   { "type": "string", "description": "Filter by host environment label." },
                            "host_role":  { "type": "string", "description": "Filter by host role label." },
                            "host_owner": { "type": "string", "description": "Filter by host owner label." }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_batch",
                    "description":"Execute up to 32 ordered direct SFTP operations under their usual authorization. Each item returns its own status/result/error. Provide only batch_id to inspect a batch after reconnect. A reserved ID cannot be replayed with different items.",
                    "inputSchema":{"type":"object","properties":{
                        "batch_id":{"type":"string","format":"uuid"},"host":{"type":"string","description":"Default host for items without a host"},
                        "items":{"type":"array","minItems":1,"maxItems":32,"items":{"type":"object","required":["operation"],"properties":{
                            "id":{"type":"string"},"operation":{"type":"string","enum":["read","write","ls","stat","file","mkdir","rename","rm","rmdir","rm-rf"]},
                            "host":{"type":"string"},"path":{"type":"string"},"old_path":{"type":"string"},"new_path":{"type":"string"},"action":{"type":"string","enum":["home","resolve","chmod","readlink","copy","checksum","search"]},
                            "content_base64":{"type":"string"},"expected_sha256":{"type":"string"},"append":{"type":"boolean"},"verify":{"type":"boolean"},
                            "offset":{"type":"integer"},"max_bytes":{"type":"integer"},"tail_bytes":{"type":"integer"},"tail_lines":{"type":"integer"},"start_line":{"type":"integer"},"line_count":{"type":"integer"},
                            "target_path":{"type":"string"},"mode":{"type":"integer"},"pattern":{"type":"string"},"limit":{"type":"integer"},"timeout_secs":{"type":"integer"}
                        }}},
                        "max_read_bytes":{"type":"integer","minimum":1,"maximum":5242880,"default":32768},
                        "max_list_entries":{"type":"integer","minimum":1,"maximum":5000,"default":500}
                    }}
                },
                {
                    "name": "ssh_sftp_read",
                    "description": "Read a bounded byte range directly over SFTP. Base64 is lossless across UTF-8 and binary page boundaries; sha256 describes the returned bytes.",
                    "inputSchema": {
                        "type": "object", "required": ["host", "path"],
                        "properties": {
                            "host": { "type": "string" }, "path": { "type": "string" },
                            "offset": { "type": "integer", "minimum": 0 },
                            "max_bytes": { "type": "integer", "minimum": 1, "maximum": 5242880, "default": 262144 },
                            "tail_bytes": {"type":"integer","minimum":1},
                            "tail_lines": {"type":"integer","minimum":1},
                            "start_line": {"type":"integer","minimum":1},
                            "line_count": {"type":"integer","minimum":1},
                            "timeout_secs": { "type": "integer", "minimum": 1 }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_write",
                    "description": "Write up to 5 MiB directly over SFTP using base64. Create exclusively, or replace with the expected full-file SHA-256; preserves prior permissions on replacement.",
                    "inputSchema": {
                        "type": "object", "required": ["host", "path", "content_base64"],
                        "properties": {
                            "host": { "type": "string" }, "path": { "type": "string" },
                            "content_base64": { "type": "string" }, "expected_sha256": { "type": "string" },
                            "append":{"type":"boolean","description":"Append once using the expected prior digest."},
                            "verify":{"type":"boolean","description":"Verify the published content digest."},
                            "timeout_secs": { "type": "integer", "minimum": 1 }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_chmod",
                    "description": "Set file or directory permissions over SFTP using an octal string, e.g. 600 or 0755. Returns updated metadata.",
                    "inputSchema":{"type":"object","required":["host","path","mode"],"properties":{
                        "host":{"type":"string"},"path":{"type":"string"},"mode":{"type":"string","pattern":"^[0-7]{3,4}$"},"timeout_secs":{"type":"integer","minimum":1}
                    }}
                },
                {
                    "name": "ssh_sftp_file",
                    "description":"Perform remote file operations over SFTP: home, resolve, chmod, readlink, exclusive verified copy, checksum, or bounded filename glob search.",
                    "inputSchema":{"type":"object","required":["host","action"],"properties":{
                        "host":{"type":"string"},"action":{"type":"string","enum":["home","resolve","chmod","readlink","copy","checksum","search"]},
                        "path":{"type":"string","default":"."},"target_path":{"type":"string"},"mode":{"type":"integer","minimum":0,"maximum":4095},
                        "pattern":{"type":"string"},"limit":{"type":"integer","minimum":1,"maximum":1000},"timeout_secs":{"type":"integer","minimum":1}
                    }}
                },
                {
                    "name": "ssh_sftp_ls",
                    "description": "List a remote directory via embedded SFTP.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "path"],
                        "properties": {
                            "offset": {"type":"integer","minimum":0,"description":"Metadata page offset"},
                            "limit": {"type":"integer","minimum":1,"maximum":1000,"description":"Metadata page size (default 100)"},
                            "output_format": {"type":"string","enum":["text","json","compact","summary"],"description":"Optional result presentation; structuredContent is preserved"},
                            "host":         { "type": "string" },
                            "path":         { "type": "string" },
                            "timeout_secs": { "type": "integer" }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_stat",
                    "description": "Stat a remote file or directory via embedded SFTP.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "path"],
                        "properties": {
                            "output_format": {"type":"string","enum":["text","json","compact","summary"],"description":"Optional result presentation; structuredContent is preserved"},
                            "host":         { "type": "string" },
                            "path":         { "type": "string" },
                            "timeout_secs": { "type": "integer" }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_mkdir",
                    "description": "Create a remote directory recursively via embedded SFTP.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "path"],
                        "properties": {
                            "host":         { "type": "string" },
                            "path":         { "type": "string" },
                            "timeout_secs": { "type": "integer" }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_rename",
                    "description": "Rename or move a remote file or directory via embedded SFTP. Rated medium risk.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "old_path", "new_path"],
                        "properties": {
                            "host":         { "type": "string" },
                            "old_path":     { "type": "string" },
                            "new_path":     { "type": "string" },
                            "timeout_secs": { "type": "integer" }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_rm",
                    "description": "Delete a single remote file via embedded SFTP. Rated low risk, but host approval policies may still require approval.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "path"],
                        "properties": {
                            "host":         { "type": "string" },
                            "path":         { "type": "string" },
                            "timeout_secs": { "type": "integer" }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_rmdir",
                    "description": "Remove an empty remote directory via embedded SFTP. Fails when the directory is not empty; use ssh_sftp_rm_rf for a recursive delete. Rated low risk.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "path"],
                        "properties": {
                            "host":         { "type": "string" },
                            "path":         { "type": "string" },
                            "timeout_secs": { "type": "integer" }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_rm_rf",
                    "description": "Recursively delete a remote directory tree via embedded SFTP (the remote equivalent of `rm -rf`). Rated high risk, and blocked outright when the target is `/`, `/*` or `/.`; other targets may still require approval. This cannot be undone.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "path"],
                        "properties": {
                            "host":         { "type": "string" },
                            "path":         { "type": "string" },
                            "timeout_secs": { "type": "integer" }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_upload",
                    "description": "managed=true and timeout_secs are mutually exclusive. Upload via SFTP. For large files or slow links set managed=true, omit timeout_secs and poll ssh_transfer with the returned transfer_id until succeeded.",
                    "inputSchema": {
                        "description": "When managed=true, omit timeout_secs. The two options are mutually exclusive.",
                        "type": "object",
                        "required": ["host", "local_path", "remote_path"],
                        "not": { "required": ["managed", "timeout_secs"], "properties": { "managed": { "const": true } } },
                        "properties": {
                            "managed":{"type":"boolean","description":"Start a verified resumable daemon transfer. Mutually exclusive with timeout_secs when true. Returns transfer_id, not final completion."},
                            "replace":{"type":"boolean","description":"Managed mode only. Create if missing. Set true to also allow replacing an existing regular file."},
                            "host":        { "type": "string", "description": "Host profile alias." },
                            "local_path":  { "type": "string", "description": "Local file path to upload." },
                            "remote_path": { "type": "string", "description": "Destination path on the remote host." },
                            "resume": { "type": "boolean" }, "transfer_id": { "type": "string" }, "timeout_secs": { "type": "integer", "description": "Ordinary SFTP only. Omit when managed=true." }
                        }
                    }
                },
                {
                    "name": "ssh_sftp_download",
                    "description": "Download a file from a remote host via embedded SFTP. For large files or slow links use managed=true, omit timeout_secs and poll ssh_transfer with the returned transfer_id until succeeded.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "remote_path", "local_path"],
                        "not": { "required": ["managed", "timeout_secs"], "properties": { "managed": { "const": true } } },
                        "properties": {
                            "managed":{"type":"boolean","description":"Start a verified resumable daemon transfer. Mutually exclusive with timeout_secs when true. Returns transfer_id, not final completion."},
                            "replace":{"type":"boolean","description":"Managed mode only. Create if missing. Set true to also allow replacing an existing regular file."},
                            "host":        { "type": "string", "description": "Host profile alias." },
                            "remote_path": { "type": "string", "description": "Remote file path to download." },
                            "local_path":  { "type": "string", "description": "Local destination path." },
                            "resume": { "type": "boolean" }, "transfer_id": { "type": "string" }, "timeout_secs": { "type": "integer", "description": "Ordinary SFTP only. Omit when managed=true." },
                            "max_mb":      { "type": "integer", "description": "Ordinary download limit in MiB (default 100). Omit for managed transfers, which have their own fixed cap." }
                        }
                    }
                },
                {
                    "name": "ssh_session_usage","description":"Inspect daemon session limits and live occupancy by source, host and tag with age and idle time. Reuse an existing session id through session_read/write; close only the selected session.",
                    "inputSchema":{"type":"object","properties":{}}
                },
                {
                    "name": "ssh_session_open",
                    "description": "Open a persistent interactive PTY session to a host. Returns a session_id for subsequent write/read/close calls.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host"],
                        "properties": {
                            "reuse_session_id":{"type":"string","format":"uuid","description":"Return the existing session on this host without allocating another slot."},
                            "host": { "type": "string", "description": "Host profile alias." }
                        }
                    }
                },
                {
                    "name": "ssh_session_write",
                    "description": "Send input to an open PTY session (e.g. a command followed by \\n).",
                    "inputSchema": {
                        "type": "object",
                        "required": ["session_id", "input"],
                        "properties": {
                            "session_id": { "type": "string" },
                            "input":      { "type": "string", "description": "Text to write to session stdin. Include \\n to submit a command." }
                        }
                    }
                },
                {
                    "name": "ssh_session_read",
                    "description": "Read buffered output from a PTY session. Returns whatever arrived since the last read.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["session_id"],
                        "properties": {
                            "session_id": { "type": "string" },
                            "timeout_ms": { "type": "integer", "default": 2000, "description": "How long to wait for output before returning." }
                        }
                    }
                },
                {
                    "name": "ssh_session_close",
                    "description": "Close and terminate a PTY session.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["session_id"],
                        "properties": {
                            "session_id": { "type": "string" }
                        }
                    }
                },
                {
                    "name": "ssh_session_list",
                    "description": "List open PTY sessions. Defaults to the local daemon registry and includes MCP process-local fallback sessions when present.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_forward_control","description":"Inspect daemon forward state and target health; save/edit stopped rules, start/stop/restart/remove/probe one or many rules.",
                    "inputSchema":{"type":"object","required":["action"],"properties":{
                        "action":{"type":"string","enum":["status","save","start","stop","restart","remove","probe"]},
                        "ids":{"type":"array","items":{"type":"string","format":"uuid"}},
                        "rule":{"type":"object","required":["host","direction","bind_port","target_host","target_port"],"properties":{"id":{"type":"string","format":"uuid"},"host":{"type":"string"},"direction":{"type":"string","enum":["local","remote"]},"bind_port":{"type":"integer"},"target_host":{"type":"string"},"target_port":{"type":"integer"},"name":{"type":"string"},"group_id":{"type":"string"},"via":{"type":"string"}}},
                        "auto_start":{"type":"boolean","description":"Restore on next daemon launch only when explicitly started and not manually stopped."}
                    }}
                },
                {
                    "name": "ssh_forward_add",
                    "description": "Start an SSH port forward tunnel (-L local or -R remote). Returns a forward_id.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "bind_port", "target_host", "target_port"],
                        "properties": {
                            "host":        { "type": "string" },
                            "direction":   { "type": "string", "enum": ["local", "remote"], "default": "local" },
                            "bind_port":   { "type": "integer" },
                            "target_host": { "type": "string" },
                            "target_port": { "type": "integer" }
                        }
                    }
                },
                {
                    "name": "ssh_forward_list",
                    "description": "List active SSH port forward tunnels. Each entry carries `durable`: true when the daemon owns the tunnel and it outlives this client, false when it lives in the MCP server's own process and ends with it.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_forward_remove",
                    "description": "Stop and remove an SSH port forward by ID.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["forward_id"],
                        "properties": {
                            "forward_id": { "type": "string" }
                        }
                    }
                },
                {
                    "name": "ssh_risk_check",
                    "description": "Check the risk level of a command using built-in rules and user-defined risk_rules.toml.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["command"],
                        "properties": {
                            "command": { "type": "string", "description": "The command to check." },
                            "host":    { "type": "string", "description": "Optional host alias to check per-host overrides." }
                        }
                    }
                },
                {
                    "name": "ssh_gate_status",
                    "description": "Read the local daemon execution gate status. When paused, non-desktop daemon execution is rejected until resumed from CLI or desktop.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_approval_list",
                    "description": "List all pending and recent approval requests (for high-risk command authorization).",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_approval_respond",
                    "description": "Respond to a pending request by ID. High-risk and critical approvals require a human decision in the desktop app.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["id", "approved"],
                        "properties": {
                            "id":       { "type": "string", "description": "The approval request UUID." },
                            "approved": { "type": "boolean", "description": "true to approve, false to reject." }
                        }
                    }
                },
                {
                    "name": "ssh_playbook_list",
                    "description": "List all configured playbooks (command templates) from ~/.agent2ssh/playbooks.toml.",
                    "inputSchema": { "type": "object", "properties": {"include_definitions":{"type":"boolean"}} }
                },
                {
                    "name": "ssh_playbook_run",
                    "description": "Run a named playbook (sequence of SSH commands) against a target host. Steps execute sequentially; halts on first failure. Supports template parameters via the params object.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["playbook", "host"],
                        "properties": {
                            "background":{"type":"boolean","description":"Start a daemon-owned playbook run immediately and inspect it through ssh_playbook_status."},
                            "expected_playbook":{"type":"object"},
                            "playbook": { "type": "string", "description": "Name of the playbook to run." },
                            "run_id":{"type":"string","format":"uuid"},
                            "host":     { "type": "string", "description": "Target host profile alias." },
                            "force":    { "type": "boolean", "description": "Does not replace a human decision on the daemon." },
                            "params":   { "type": "object", "description": "Key-value parameters to substitute into step command templates ({{param_name}} syntax)." },
                            "reason":   { "type": "string", "description": "Optional reason/note for this operation (audit trail)." },
                            "change_id": { "type": "string", "description": "Optional change/ticket ID for this operation (audit trail)." }
                        }
                    }
                },
                {
                    "name": "ssh_playbook_status","description":"Read incremental audit and outcome for a playbook run, or list recent runs when run_id is omitted.",
                    "inputSchema":{"type":"object","properties":{"run_id":{"type":"string","format":"uuid"}}}
                },
                {
                    "name": "ssh_playbook_dry_run",
                    "description": "Preview a playbook without executing. Resolves template parameters and returns the commands that would be run.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["playbook"],
                        "properties": {
                            "expected_playbook":{"type":"object"},
                            "playbook": { "type": "string", "description": "Name of the playbook to preview." },
                            "params":   { "type": "object", "description": "Key-value parameters to substitute into step command templates." }
                        }
                    }
                },
                {
                    "name": "ssh_playbook_save","description":"Create or update a playbook definition.",
                    "inputSchema":{"type":"object","required":["definition"],"properties":{"definition":{"type":"object","required":["name","description","steps"],"properties":{"name":{"type":"string"},"description":{"type":"string"},"steps":{"type":"array","items":{"type":"string"}},"advanced_steps":{"type":"array","items":{"type":"object"}},"tags":{"type":"array","items":{"type":"string"}},"risk_override":{"type":"string"}}}}}
                },
                {
                    "name": "ssh_playbook_delete","description":"Delete a named playbook definition.",
                    "inputSchema":{"type":"object","required":["name"],"properties":{"name":{"type":"string"}}}
                },
                {
                    "name": "ssh_snippet_run","description":"Preview or execute a parameterized snippet across SSH hosts through the daemon. Preview binds a definition for expected_snippet.",
                    "inputSchema":{"type":"object","required":["name"],"properties":{"name":{"type":"string"},"hosts":{"type":"array","items":{"type":"string"}},"params":{"type":"object","additionalProperties":{"type":"string"}},"preview":{"type":"boolean"},"expected_snippet":{"type":"object"},"force":{"type":"boolean"},"timeout_secs":{"type":"integer"},"reason":{"type":"string"}}}
                },
                {
                    "name": "ssh_snippet_list",
                    "description": "List reusable command snippets from ~/.agent2ssh/snippets.json.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_snippet_save",
                    "description": "Create or replace a reusable command snippet. Names are unique and commands are stored locally; this does not execute the command.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["name", "command"],
                        "properties": {
                            "name": { "type": "string", "description": "Unique snippet name (maximum 128 characters)." },
                            "command": { "type": "string", "description": "Command text to save; it is not executed." },
                            "favorite":{"type":"boolean"},"params":{"type":"array","items":{"type":"object"}},
                            "description": { "type": "string", "description": "Optional human-readable note." }
                        }
                    }
                },
                {
                    "name": "ssh_snippet_delete",
                    "description": "Delete a reusable command snippet by name. This does not execute the saved command.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["name"],
                        "properties": {
                            "name": { "type": "string", "description": "Snippet name to delete." }
                        }
                    }
                },
                {
                    "name": "ssh_connection_status",
                    "description": "List configured hosts, retained connections and automatic reuse. Combine host, ip, group and keyword to narrow results. No match returns an empty list.",
                    "inputSchema": { "type": "object", "properties": host_filters }
                },
                {
                    "name": "ssh_connect",
                    "description": "Keep an SSH connection open explicitly. The daemon promotes a healthy automatic connection in place. Ordinary daemon commands and SFTP already reuse connections automatically.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host"],
                        "properties": {
                            "reconnect":{"type":"boolean","description":"Establish a replacement transport even when the retained connection is healthy."},
                            "host": { "type": "string", "description": "Host profile alias to connect to." }
                        }
                    }
                },
                {
                    "name": "ssh_disconnect",
                    "description": "Release the current SSH connection or cancel its pending handshake. Later daemon operations can open a new connection automatically.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host"],
                        "properties": {
                            "host": { "type": "string", "description": "Host profile alias to disconnect from." }
                        }
                    }
                },
                {
                    "name": "ssh_webhook_config",
                    "description": "Get or set webhook notification configuration. Use action='get' to retrieve current config, or action='set' with url/events/secret to update.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["action"],
                        "properties": {
                            "action": { "type": "string", "enum": ["get", "set"], "description": "Use 'get' to read current config or 'set' to update." },
                            "url":    { "type": "string", "description": "Webhook URL to POST events to." },
                            "events": { "type": "array", "items": { "type": "string", "enum": ["approval_required", "exec_blocked", "exec_completed"] }, "description": "Event types to subscribe to." },
                            "secret": { "type": "string", "description": "HMAC-SHA256 signing secret for X-Agent2SSH-Signature header." }
                        }
                    }
                },
                {
                    "name": "ssh_config_export",
                    "description": "Export team configuration (hosts without private key paths, risk rules, and playbooks). Returns a JSON object suitable for sharing within a team.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_config_import",
                    "description": "Import team configuration from a JSON object. Merges hosts (skips duplicates by name), and overwrites risk rules and playbooks if provided.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["config"],
                        "properties": {
                            "config": {
                                "type": "object",
                                "description": "Team config export object with hosts, risk_rules, and playbooks fields.",
                                "properties": {
                                    "hosts":      { "type": "array", "items": { "type": "object" } },
                                    "risk_rules":  { "type": "string", "description": "Raw TOML content of risk rules." },
                                    "playbooks":   { "type": "string", "description": "Raw TOML content of playbooks." }
                                }
                            }
                        }
                    }
                },
                {
                    "name": "ssh_config_import_preview",
                    "description": "Preview what a team config import will change without actually importing. Shows hosts to add, skip, update, and risk rules/playbook changes.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["config"],
                        "properties": {
                            "config": {
                                "type": "object",
                                "description": "Team config export object with hosts, risk_rules, and playbooks fields.",
                                "properties": {
                                    "hosts":      { "type": "array", "items": { "type": "object" } },
                                    "risk_rules":  { "type": "string", "description": "Raw TOML content of risk rules." },
                                    "playbooks":   { "type": "string", "description": "Raw TOML content of playbooks." }
                                }
                            }
                        }
                    }
                },
                {
                    "name": "ssh_doctor",
                    "description": "Run diagnostic checks on the agent2ssh environment: verify embedded SSH/keygen capability, config directory, hosts.json, daemon.token permissions, daemon health, optional config files, and audit log size.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_metrics",
                    "description": "Retrieve basic metrics from the local agent2ssh daemon (requests, execs, blocked commands, durations, approvals). Reads from GET /metrics on the local daemon — 127.0.0.1:7722 unless AGENT2SSH_DAEMON_ADDR names another address.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_preview_exec",
                    "description": "Preview what an execution will do before running it. Returns target hosts, commands, risk levels, warnings, and whether approval is required. Supports single-host and multi-host preview.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["command"],
                        "properties": {
                            "host":         { "type": "string", "description": "Single target host profile alias." },
                            "hosts":        { "type": "array", "items": { "type": "string" }, "description": "Multiple target host profile aliases (for multi-host preview)." },
                            "command":      { "type": "string", "description": "The command to preview." },
                            "timeout_secs": { "type": "integer", "description": "Timeout that would be used for execution (default 60)." },
                            "tags":         { "type": "array", "items": { "type": "string" }, "description": "Tags to expand into host names for multi-host preview." }
                        }
                    }
                },
                {
                    "name": "ssh_approval_policies_list",
                    "description": "List all configured approval policies. Each policy specifies when approval is required based on host, tags, risk level, and command pattern.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_approval_check",
                    "description": "Check if running a command on a specific host requires approval based on configured policies. Returns the matching policy name and whether approval is needed.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "command"],
                        "properties": {
                            "host":    { "type": "string", "description": "Host profile alias." },
                            "command": { "type": "string", "description": "The command to check." }
                        }
                    }
                },
                {
                    "name": "ssh_health_snapshot",
                    "description": "Collect health snapshot (uptime, disk, memory, load, SSH latency) for configured hosts. Returns per-host health data collected concurrently via SSH.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "hosts":        { "type": "array", "items": { "type": "string" }, "description": "Host aliases to collect health from (default: all configured hosts)." },
                            "timeout_secs": { "type": "integer", "description": "SSH connection timeout in seconds (default 10)." }
                        }
                    }
                },
                {
                    "name": "ssh_daemon_diagnose",
                    "description": "Run connection diagnostics on a remote daemon: checks TCP connectivity, TLS handshake, token configuration, authentication, version compatibility, and latency. Returns a detailed diagnostic report.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["alias"],
                        "properties": {
                            "alias": { "type": "string", "description": "The remote daemon alias from ~/.agent2ssh/remotes.toml (e.g. 'prod')." }
                        }
                    }
                },
                {
                    "name": "ssh_daemon_version_check",
                    "description": "Check version compatibility between this build and a remote daemon. Returns local version, remote version, compatibility status, and a human-readable message.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["alias"],
                        "properties": {
                            "alias": { "type": "string", "description": "The remote daemon alias from ~/.agent2ssh/remotes.toml (e.g. 'prod')." }
                        }
                    }
                },
                {
                    "name": "ssh_daemons_view",
                    "description": "Get a unified view of all daemons (localhost + remotes) with their health, metrics, and host counts.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_metrics_trend",
                    "description": "Show execution metrics trends: volume, failure rate, risk distribution, top hosts, and hourly breakdown. Supports period selection.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "period": { "type": "string", "enum": ["24h", "7d", "30d", "all"], "default": "24h", "description": "Time period for the trend report." }
                        }
                    }
                },
                {
                    "name": "ssh_events_subscribe",
                    "description": "Subscribe to the real-time event stream. Returns the latest events from the event bus. Note: for continuous streaming, use the daemon's SSE endpoint GET /events/stream.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_sync_diff",
                    "description": "Compare Agent2SSH hosts with ~/.ssh/config. Shows hosts only in one side and conflicts.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "path": { "type": "string", "description": "Path to SSH config file (default: ~/.ssh/config)" }
                        }
                    }
                },
                {
                    "name": "ssh_sync_export",
                    "description": "Export Agent2SSH hosts to an SSH config file. MCP exports with an explicit path are restricted to ~/.ssh/config.d/; omit path to use the default file.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "path": { "type": "string", "description": "Path to write SSH config (default: ~/.ssh/config.d/agent2ssh.conf)" }
                        }
                    }
                },
                {
                    "name": "ssh_redact_rule_list",
                    "description": "List the sensitive-data redaction rules this instance applies before it writes an audit record, webhook notification, playbook result or diagnostic export. Each rule is marked when it is one of the built-in defaults. Read-only.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_redact_rule_add",
                    "description": "Add a redaction rule. A rule's pattern is its identity, so adding a pattern that is already present fails instead of overwriting it, and an invalid regex is rejected before anything is written. The replacement is literal.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["pattern", "replacement"],
                        "properties": {
                            "pattern":     { "type": "string", "description": "Regular expression to match; also the rule's identity." },
                            "replacement": { "type": "string", "description": "Literal replacement text, used verbatim (capture groups are not expanded)." }
                        }
                    }
                },
                {
                    "name": "ssh_redact_rule_update",
                    "description": "Replace the redaction rule identified by pattern. Omit new_pattern to keep the current pattern, which is the usual case of changing only the replacement.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["pattern", "replacement"],
                        "properties": {
                            "pattern":     { "type": "string", "description": "The pattern that identifies the rule to replace." },
                            "replacement": { "type": "string", "description": "New literal replacement text." },
                            "new_pattern": { "type": "string", "description": "Rename the rule to this pattern (default: keep pattern)." }
                        }
                    }
                },
                {
                    "name": "ssh_redact_rule_remove",
                    "description": "Remove a redaction rule. This cannot be undone by re-adding the pattern as it was, and it stops that class of secret being redacted everywhere this instance writes, so force must be true; a call without it is rejected and changes nothing. ssh_redact_rule_reset restores the built-in set.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["pattern", "force"],
                        "properties": {
                            "pattern": { "type": "string", "description": "The pattern that identifies the rule to remove." },
                            "force":   { "type": "boolean", "description": "Must be true. Removing a rule means that class of secret stops being redacted in every audit record, webhook notification, playbook result and diagnostic export." }
                        }
                    }
                },
                {
                    "name": "ssh_redact_rule_reset",
                    "description": "Restore the built-in redaction rule set, discarding every edit you have made. This is the way back from a removal, because it only ever adds rules back. Modifies configuration.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_highlight_rule_list",
                    "description": "List the terminal highlight rules the UI paints matches with. Read-only.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_highlight_rule_add",
                    "description": "Add a terminal highlight rule. A rule's keyword is its identity, so a duplicate fails instead of overwriting. Rules are stored as regular expressions: pass literal true to escape the keyword first so it matches as plain text.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["keyword", "name", "color"],
                        "properties": {
                            "keyword":        { "type": "string",  "description": "Pattern to match, or literal text when literal is true; also the rule's identity." },
                            "name":           { "type": "string",  "description": "Human-readable label shown in the settings panel." },
                            "color":          { "type": "string",  "description": "Hex color like #FF6B6B." },
                            "case_sensitive": { "type": "boolean", "description": "Match case-sensitively (default false)." },
                            "literal":        { "type": "boolean", "description": "Escape keyword so it matches literally instead of as a regular expression (default false)." }
                        }
                    }
                },
                {
                    "name": "ssh_highlight_rule_update",
                    "description": "Replace the terminal highlight rule identified by keyword. Every field you omit keeps its current value. This changes only what the terminal paints, never what the app writes.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["keyword"],
                        "properties": {
                            "keyword":        { "type": "string",  "description": "The keyword that identifies the rule to replace." },
                            "new_keyword":    { "type": "string",  "description": "Rename the rule to this pattern (default: keep keyword)." },
                            "name":           { "type": "string",  "description": "New label (default: keep)." },
                            "color":          { "type": "string",  "description": "New hex color (default: keep)." },
                            "case_sensitive": { "type": "boolean", "description": "New case-sensitivity (default: keep)." },
                            "literal":        { "type": "boolean", "description": "Escape new_keyword so it matches literally; meaningful only together with new_keyword." }
                        }
                    }
                },
                {
                    "name": "ssh_highlight_rule_remove",
                    "description": "Remove a terminal highlight rule. This hides nothing the app writes, but it still requires force so a mistyped keyword cannot quietly drop a rule you meant to keep. ssh_highlight_rule_reset restores the built-in set.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["keyword", "force"],
                        "properties": {
                            "keyword": { "type": "string",  "description": "The keyword that identifies the rule to remove." },
                            "force":   { "type": "boolean", "description": "Must be true." }
                        }
                    }
                },
                {
                    "name": "ssh_highlight_rule_reset",
                    "description": "Restore the built-in terminal highlight rules, discarding every edit. Modifies configuration.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_algo_prefs_get",
                    "description": "Show the SSH algorithm preferences in effect for the next handshake, whether they are an override or the built-in defaults, and the defaults they would fall back to. Read-only.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "ssh_algo_prefs_set",
                    "description": "Replace one or more SSH algorithm lists; the ones you leave out keep their current value. Each list is checked before it is stored: it must not be empty, must not repeat an entry, and every entry has to look like an algorithm name, so a list that could not complete a handshake is rejected rather than written. Takes effect on the next handshake; already-open sessions keep the algorithms they negotiated.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "kex":       { "type": "string", "description": "Comma-separated key exchange algorithms, most preferred first." },
                            "hostkey":   { "type": "string", "description": "Comma-separated host key algorithms." },
                            "cipher_cs": { "type": "string", "description": "Comma-separated client-to-server ciphers." },
                            "cipher_sc": { "type": "string", "description": "Comma-separated server-to-client ciphers." },
                            "mac_cs":    { "type": "string", "description": "Comma-separated client-to-server MACs." },
                            "mac_sc":    { "type": "string", "description": "Comma-separated server-to-client MACs." },
                            "comp_cs":   { "type": "string", "description": "Comma-separated client-to-server compression." },
                            "comp_sc":   { "type": "string", "description": "Comma-separated server-to-client compression." }
                        }
                    }
                },
                {
                    "name": "ssh_algo_prefs_clear",
                    "description": "Drop the SSH algorithm overrides and go back to the built-in safe defaults. Modifies configuration.",
                    "inputSchema": { "type": "object", "properties": {} }
                },
                {
                    "name": "local_environment_inspect",
                    "description": "Inspect the selected executable and its candidates, launch directory, shell style, profile mode, and WSL distribution for one local shell environment. Requires daemon administrator access. Optional version probe uses a fixed command and a deadline.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host"],
                        "properties": {
                            "host": { "type": "string", "description": "'local' or a named 'local:<environment>' shell." },
                            "cwd": { "type": "string", "description": "Absolute startup directory on the daemon machine. Mutually exclusive with wsl_cwd." },
                            "wsl_cwd": { "type": "string", "description": "Absolute directory inside the WSL distribution. Mutually exclusive with cwd." },
                            "program": { "type": "string", "description": "Absolute path of a discovered executable candidate." },
                            "expected_program": { "type": "string", "description": "Absolute path the selected executable must match." },
                            "probe_version": { "type": "boolean", "description": "Query the selected executable for its version. Defaults to false." }
                        }
                    }
                },
                {
                    "name": "local_exec",
                    "description": "Run one command on the machine the daemon runs on, in a one-shot terminal environment: 'local' for the default shell, 'local:<environment>' for a named shell of this machine's OS (Windows: local:pwsh, local:cmd, local:gitbash, local:vs, local:wsl[:<distribution>]; macOS: local:zsh, local:bash, local:sh, local:pwsh; Linux: local:bash, local:sh, local:dash, local:zsh, local:pwsh; or an id you defined in environments.toml), or 'local:<runtime>:<container-id>' (local:docker:abc123) for one command inside a container. Forwards to the daemon, so the same gate chain as SSH exec applies (scope, risk, approval). For a shell whose state persists across commands use resident_session_open.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host", "command"],
                        "properties": {
                            "output_format": {"type":"string","enum":["text","json","compact","summary"],"description":"Optional result presentation; structuredContent is preserved"},
                            "host":   { "type": "string", "description": "'local', 'local:<environment>' or 'local:<runtime>:<container-id>'." },
                            "command": { "type": "string", "description": "The command line to run." },
                            "cwd": { "type": "string", "description": "Absolute startup directory on the daemon machine. Overrides the environment default. Mutually exclusive with wsl_cwd. Unsupported for containers." },
                            "wsl_cwd": { "type": "string", "description": "Absolute directory inside the WSL distribution. WSL environments only. Mutually exclusive with cwd." },
                            "program": { "type": "string", "description": "Absolute path of a discovered executable candidate. Unsupported for containers." },
                            "expected_program": { "type": "string", "description": "Absolute path the selected executable must match before launch. Unsupported for containers." },
                            "timeout_secs": { "type": "integer", "description": "Per-command timeout (default 60). At the deadline the process tree is killed and the error result carries the output printed so far." },
                            "max_output_bytes": { "type": "integer", "description": "How many bytes of stdout and of stderr the result carries inline (default 32768 each). Larger output keeps its head and tail; the full text is saved to a file named in the result." },
                            "force": { "type": "boolean", "description": "Does not replace a human decision on the daemon." },
                            "reason": { "type": "string", "description": "Why this command runs; recorded in the audit entry." },
                            "change_id": { "type": "string", "description": "Change/ticket id for the audit entry." },
                            "side_effect": { "type": "string", "description": "What the command changes, for the audit entry." }
                        }
                    }
                },
                {
                    "name": "local_task",
                    "description": "Start and manage a background command in an independent local shell on the daemon machine. Start requires host, command and a unique request_id. On a lost start response, look up that request_id before further action. An unavailable receipt does not establish that the command failed to run. Poll stdout and stderr by their independent byte cursors; content_base64 preserves every retained byte.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["action"],
                        "properties": {
                            "action": {"type":"string","enum":["start","lookup","list","status","poll","result","stop"]},
                            "request_id": {"type":"string","description":"Required for start and lookup; use a unique ID for each intended command."},
                            "task_id": {"type":"string","description":"Required for status, poll, result and stop."},
                            "source": {"type":"string","description":"Lookup only. Source that originally started the request; defaults to the current MCP source."},
                            "host": {"type":"string","description":"Start only. 'local' or a named 'local:<environment>' shell."},
                            "command": {"type":"string","description":"Start only. Command to execute."},
                            "cwd": {"type":"string","description":"Absolute startup directory on the daemon machine. Mutually exclusive with wsl_cwd."},
                            "wsl_cwd": {"type":"string","description":"Absolute startup directory inside the selected WSL distribution."},
                            "program": {"type":"string","description":"Absolute path of a discovered shell executable candidate."},
                            "expected_program": {"type":"string","description":"Absolute path the selected shell must match."},
                            "timeout_secs": {"type":"integer","minimum":0,"description":"Seconds from process spawn to timeout. Defaults to 60."},
                            "force": {"type":"boolean","description":"Use the existing forced-execution policy for this command."},
                            "reason": {"type":"string","description":"Audit reason."},
                            "change_id": {"type":"string","description":"Audit change/ticket ID."},
                            "side_effect": {"type":"string","description":"Declared side effect for audit."},
                            "stdin": {"type":"string","description":"Input written to the command before stdin closes."},
                            "max_output_bytes": {"type":"integer","minimum":0,"description":"Maximum final inline output bytes per stream, at most 1 MiB."},
                            "stdout_offset": {"type":"integer","minimum":0,"description":"Poll cursor. Default 0."},
                            "stderr_offset": {"type":"integer","minimum":0,"description":"Poll cursor. Default 0."},
                            "max_bytes": {"type":"integer","minimum":1,"maximum":65536,"description":"Poll page size in bytes per stream. Default 16384."}
                        }
                    }
                },
                {
                    "name": "resident_session_open",
                    "description": "Open a resident session: one shell for a 'local:<id>' environment (a built-in id, or one defined in environments.toml) that stays alive across commands, so cwd and exported variables persist. Blocks until the shell is warm. Forwards to the daemon; the open is authorized like an exec keyed on the environment's host id. Containers are refused (one-shot targets).",
                    "inputSchema": {
                        "type": "object",
                        "required": ["host"],
                        "properties": {
                            "host":   { "type": "string", "description": "The 'local:<id>' environment to live in." },
                            "cwd": { "type": "string", "description": "Absolute startup directory on the daemon machine. Overrides the environment default. Mutually exclusive with wsl_cwd." },
                            "wsl_cwd": { "type": "string", "description": "Absolute directory inside the WSL distribution. WSL environments only. Mutually exclusive with cwd." },
                            "program": { "type": "string", "description": "Absolute path of a discovered executable candidate." },
                            "expected_program": { "type": "string", "description": "Absolute path the selected executable must match before launch." },
                            "reuse_key": { "type": "string", "description": "Opt in to reusing a shell in this MCP instance and project. Use a distinct key for each task." },
                            "expected_session_id": { "type": "string", "description": "With reuse_key, require the original session ID. Use this when the command depends on prior shell state." },
                            "force": { "type": "boolean", "description": "Does not replace a required human decision." },
                            "reason": { "type": "string", "description": "Why this session is opened; recorded in the audit entry." },
                            "change_id": { "type": "string", "description": "Change/ticket id for the audit entry." }
                        }
                    }
                },
                {
                    "name": "resident_session_exec",
                    "description": "Run one command inside a resident session opened by resident_session_open. The command is authorized against the session's own host id, so it pays the same gate chain as a one-shot exec. Output is bounded by the session's rolling window. A command that outlives its timeout kills the session — long-running work belongs in local_exec.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["session_id", "command"],
                        "properties": {
                            "output_format": {"type":"string","enum":["text","json","compact","summary"],"description":"Optional result presentation; structuredContent is preserved"},
                            "session_id": { "type": "string", "description": "The id returned by resident_session_open." },
                            "command": { "type": "string", "description": "The command line to run inside the session's shell." },
                            "timeout_secs": { "type": "integer", "description": "Per-command timeout (default 60). A command that outlives it kills the session." },
                            "max_output_bytes": { "type": "integer", "description": "How many bytes of stdout and of stderr the result carries inline (default 32768 each). Larger output keeps its head and tail; the full text is saved to a file named in the result." },
                            "force": { "type": "boolean", "description": "Does not replace a human decision on the daemon." },
                            "reason": { "type": "string", "description": "Why this command runs; recorded in the audit entry." },
                            "change_id": { "type": "string", "description": "Change/ticket id for the audit entry." },
                            "side_effect": { "type": "string", "description": "What the command changes, for the audit entry." }
                        }
                    }
                },
                {
                    "name": "containers_start_service",
                    "description": "Start the local container runtime's background service, the step that has to happen before a stopped runtime can be discovered or exec'd into. Apple container is the runtime with one; Docker and wslc have none and are refused rather than silently accepted. Reports whether the service was already running, so started=false means nothing was spawned.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "runtime": { "type": "string", "description": "Runtime to start: apple, docker or wslc. Omitted: the first installed runtime that actually has a service." }
                        }
                    }
                },
                {
                    "name": "resident_session_close",
                    "description": "Close a resident session and kill its shell. Closing an already-dead session still reclaims it. To read a session's buffered output without running a command, GET /resident-sessions/{id} on the daemon.",
                    "inputSchema": {
                        "type": "object",
                        "required": ["session_id"],
                        "properties": {
                            "session_id": { "type": "string", "description": "The id of the session to close." }
                        }
                    }
                }
            ])
        .as_array()
        .expect("MCP tool definitions must be an array")
        .clone()
}
