# Agent2SSH MCP Tools Reference

Agent2SSH exposes 104 tools via the Model Context Protocol (MCP) stdio server. By default `tools/list` offers the 36 **core** tools and leaves the rest unlisted — see [Which tools are listed](#which-tools-are-listed).

## Which tools are listed

Every tool in a `tools/list` answer contributes to context usage. The server lists core by default, reports hidden groups at initialize, and supports `ssh_load_tools` to reveal groups within the existing session. Pass `{"groups":["all"]}` to load all groups once.

| Group | Tools | What is in it |
|-------|-------|---------------|
| `core` (always listed) | 36 | `local_task`, `ssh_list_hosts`, `ssh_add_host`, `ssh_exec`, `ssh_load_tools`, `ssh_task_*` (6), `ssh_exec_multi`, `ssh_ping`, `ssh_risk_check`, `ssh_audit`, `ssh_sftp_read`/`write`/`ls`/`stat`/`mkdir`/`rename`/`rm`/`upload`/`download`, `ssh_session_*` (5), `ssh_connect`, `ssh_disconnect`, `ssh_connection_status`, `local_exec`, `resident_session_*` (3) |
| `ops` | 31 | `ssh_host_info`, `ssh_host_update`, `ssh_memory_*` (4), `ssh_exec_compare`, `ssh_preview_exec`, `ssh_task_start_multi`, `ssh_transfer`, `ssh_session_usage`, `ssh_sftp_batch`, `ssh_sftp_file`, `ssh_sftp_chmod`, `ssh_sftp_rmdir`, `ssh_sftp_rm_rf`, `ssh_forward_*`, `ssh_playbook_*`, `ssh_snippet_*`, `containers_start_service` |
| `admin` | 15 | `local_environment_inspect`, `ssh_list_daemons`, `ssh_import_config`, `ssh_remove_host`, `ssh_gate_status`, `ssh_approval_*`, `ssh_webhook_config`, `ssh_config_*`, `ssh_sync_*` |
| `rules` | 13 | `ssh_redact_rule_*`, `ssh_highlight_rule_*`, `ssh_algo_prefs_*` |
| `diagnostics` | 9 | `ssh_audit_export`, `ssh_doctor`, `ssh_metrics`, `ssh_metrics_trend`, `ssh_health_snapshot`, `ssh_daemon_diagnose`, `ssh_daemon_version_check`, `ssh_daemons_view`, `ssh_events_subscribe` |

Set `AGENT2SSH_MCP_TOOLS` in the MCP server's environment: unset or `core` is the default, `all` lists everything, and a comma-separated list of group names (`rules,diagnostics`) adds those groups to core. An unknown word is ignored and named in the `instructions`.

**This is a listing choice, not an access rule.** Every tool stays callable by name whatever the setting, so a prompt or skill that names `ssh_audit_export` keeps working; only discovery is narrower. Authorization, approval and the gate apply to a hidden tool exactly as to a listed one.

**Annotations.** Each listed tool carries MCP `annotations` where they differ from the protocol's defaults (not read-only, destructive, not idempotent, open-world): `readOnlyHint: true` for tools that change nothing, `destructiveHint: false` for tools that only add, `idempotentHint: true`, `openWorldHint: false` for tools that touch only this machine's own state. A tool that can do anything — `ssh_exec` — carries none. The group and the hints for every tool live in one table, `src-tauri/src/bin/agent2ssh_mcp/catalog.rs`; `the_catalog_covers_every_tool` fails when a tool is missing from it.

## Daemon address

Every tool that reaches the local daemon does so through `local_daemon_url()`:
`http://127.0.0.1:7722` by default, the value of `AGENT2SSH_DAEMON_ADDR` when that
names another `host:port`, and loopback whenever the daemon is bound to a wildcard
(`0.0.0.0` / `::`). No tool hard-codes the address, so a daemon moved off the
default port stays reachable without reconfiguring the client. This applies to
every daemon-backed tool — `ssh_metrics`, `ssh_gate_status`, the approval and
event tools, `local_exec`, `resident_session_*` and `containers_*` alike — not to
`ssh_metrics` alone.

## Tool List

The numbering below matches the full registry order (`AGENT2SSH_MCP_TOOLS=all`) in
`src-tauri/src/bin/agent2ssh_mcp/tools.rs`, which is the contract enforced by
the `mcp_tools_match_skills_md_documentation` integration test.

| # | Tool | Description |
|---|------|-------------|
| 1 | `ssh_list_hosts` | List SSH profiles. Combine `host`, `ip`, `group` and `keyword` to filter results. With `daemon_alias`, results remain limited to the remote bearer and scope. |
| 2 | `ssh_host_info` | Read a connection binding and profile, or supply operation and request_id to recover a write receipt. |
| 3 | `ssh_host_update` | Patch sudo or su hints using the current binding and profile revision. No remote command runs. |
| 4 | `ssh_memory_search` | Search visible Markdown entries by title, body and tags with bounded summaries. |
| 5 | `ssh_memory_read` | Read one current or historical entry under the current connection binding. |
| 6 | `ssh_memory_write` | Create, replace, archive or restore a connection memory entry using a unique request ID. |
| 7 | `ssh_memory_history` | List revision summaries for one visible entry, newest first. |
| 8 | `ssh_list_daemons` | List all configured daemons (localhost + remote daemons from `~/.agent2ssh/remotes.toml`). Returns alias, URL, and connected status. |
| 9 | `ssh_import_config` | Import SSH host profiles from `~/.ssh/config` (or a custom path). Skips aliases that already exist. |
| 10 | `ssh_add_host` | Create or update an SSH host profile. |
| 11 | `ssh_remove_host` | Remove a configured SSH host profile by alias. |
| 12 | `ssh_load_tools` | Discover/load groups in this session; tools/list_changed on actual additions. |
| 13 | `ssh_task_start_multi` | Preflight all targets, create one daemon SSH task per host, and return individual task IDs for polling. |
| 14 | `ssh_transfer` | Start, pause, resume, inspect or list daemon-owned verified resumable SFTP transfers. |
| 15 | `ssh_task_start` | Start a daemon-owned asynchronous SSH task; returns task_id immediately. |
| 16 | `ssh_task_poll` | Read task stdout/stderr by byte offset without consumption. |
| 17 | `ssh_task_status` | Get task status. |
| 18 | `ssh_task_stop` | Request channel-scoped termination; confirmed exit or unknown. |
| 19 | `ssh_task_list` | List retained tasks, or use `batch_request_id` (and optional `batch_source`) for read-only batch recovery; unavailable results do not establish non-execution. |
| 20 | `ssh_task_result` | Get terminal result or failure. |
| 21 | `ssh_exec` | Run a non-interactive command over SSH. Returns stdout, stderr, exit code, timing, and risk level. High-risk commands require `force: true`; blocked commands always fail. Optionally forward to a remote daemon via `daemon_alias`. |
| 22 | `ssh_ping` | Check SSH reachability of one or more hosts. Returns reachable status and latency for each. |
| 23 | `ssh_exec_multi` | Run the same command on multiple hosts concurrently. Returns an array of per-host results. Supports optional batch strategy for concurrency limits, failure thresholds, and batched rollout. Fails when the requested hosts or tags match no configured host. |
| 24 | `ssh_exec_compare` | Compare execution results across multiple hosts. Groups by exit code and highlights stdout/stderr differences. Provide either results directly or run a command on multiple hosts. Fails when the multi-host selection matches no configured host. |
| 25 | `ssh_audit` | Return recent SSH execution audit log entries with optional filtering. |
| 26 | `ssh_audit_export` | Export audit log entries as JSONL or CSV with optional filtering. Redaction is applied at write time so exported data preserves redaction. |
| 27 | `ssh_sftp_batch` | Submit up to 32 ordered file operations with independent status/result/error. A batch ID binds the exact ordered request; query it without items after reconnect. |
| 28 | `ssh_sftp_read` | Read a byte range directly. Base64, offset, next_offset, truncated, size, modified_unix and range SHA-256; max 5 MiB. |
| 29 | `ssh_sftp_write` | Create a file exclusively, or replace a regular file with its expected full-content SHA-256. Base64, max 5 MiB; replacement preserves known ownership and permission bits. |
| 30 | `ssh_sftp_chmod` | Set permissions via SFTP with `host`, `path` and an octal string such as `"600"` or `"0755"`. Returns updated metadata. |
| 31 | `ssh_sftp_file` | Resolve remote home/path, chmod, readlink, exclusive verified copy, checksum or bounded filename search. |
| 32 | `ssh_sftp_ls` | List a remote directory via embedded SFTP. Text rows include available symlink targets. JSON entries also report dangling links. |
| 33 | `ssh_sftp_stat` | Inspect the entry itself via SFTP, including a symlink and its target even when dangling. |
| 34 | `ssh_sftp_mkdir` | Create a remote directory recursively via embedded SFTP. |
| 35 | `ssh_sftp_rename` | Rename or move a remote file or directory via embedded SFTP. Rated medium risk. |
| 36 | `ssh_sftp_rm` | Delete a single remote file via embedded SFTP. Rated low risk, but host approval policies may still require approval. |
| 37 | `ssh_sftp_rmdir` | Remove an empty remote directory via embedded SFTP. Fails when the directory is not empty; use `ssh_sftp_rm_rf` for a recursive delete. Rated low risk. |
| 38 | `ssh_sftp_rm_rf` | Recursively delete a remote directory tree (the remote `rm -rf`). Rated high risk, and blocked outright when the target is `/`, `/*` or `/.`. This cannot be undone. |
| 39 | `ssh_sftp_upload` | Upload via SFTP. Omit `timeout_secs` when using `managed: true`. |
| 40 | `ssh_sftp_download` | Download via SFTP. Omit `timeout_secs` and `max_mb` when using `managed: true`. |
| 41 | `ssh_session_usage` | Inspect daemon session occupancy, configured limits and idle time. |
| 42 | `ssh_session_open` | Open a persistent interactive PTY session. Returns a `session_id` for subsequent write/read/close calls. |
| 43 | `ssh_session_write` | Send input to an open PTY session (e.g. a command followed by `\n`). |
| 44 | `ssh_session_read` | Read buffered output from a PTY session. Returns whatever arrived since the last read. |
| 45 | `ssh_session_close` | Close and terminate a PTY session. |
| 46 | `ssh_session_list` | List open PTY sessions, merging the local daemon registry with MCP process-local fallback sessions. Every row carries `backend`: `daemon` for a session the daemon owns (it outlives this MCP process), `process` for one living in this process and dying with it — the same distinction `durable` draws for forwards, and the only signal that tells the two kinds apart. |
| 47 | `ssh_forward_control` | Inspect rule/listener/target status and save, batch start, stop, restart, remove or probe rules. |
| 48 | `ssh_forward_add` | Start an SSH port forward tunnel (`-L` local or `-R` remote). Returns a `forward_id`. |
| 49 | `ssh_forward_list` | List active SSH port forward tunnels. Each entry carries `durable`: `true` when the daemon owns it (it outlives this client), `false` when it lives in the MCP server's own process and ends with it. |
| 50 | `ssh_forward_remove` | Stop and remove an SSH port forward by ID. |
| 51 | `ssh_risk_check` | Check the risk level of a command using built-in rules plus user rules. Those user rules come from `policy.toml` (or `policy.json`) when either exists, and only otherwise from the legacy `risk_rules.toml`: a policy file present at all means `risk_rules.toml` is never read, so that is the file to edit when you have one. |
| 52 | `ssh_gate_status` | Read the local daemon execution gate status. When paused, non-desktop daemon execution is rejected until resumed from CLI or desktop. |
| 53 | `ssh_approval_list` | List all pending and recent approval requests (for high-risk command authorization). |
| 54 | `ssh_approval_respond` | Approve or reject a pending approval request by ID. |
| 55 | `ssh_playbook_list` | List all configured playbooks from `~/.agent2ssh/playbooks.toml`. |
| 56 | `ssh_playbook_run` | Run a named playbook (sequence of SSH commands) against a target host. Steps execute sequentially; halts on first failure. Supports template parameters via the `params` object. |
| 57 | `ssh_playbook_status` | Read incremental step audit and final result of a daemon-owned background playbook run. |
| 58 | `ssh_playbook_dry_run` | Preview a playbook without executing. Resolves template parameters and returns the commands that would be run. |
| 59 | `ssh_playbook_save` | Create or edit a playbook definition including advanced steps. |
| 60 | `ssh_playbook_delete` | Delete a named playbook. |
| 61 | `ssh_snippet_run` | Preview or execute a parameterized snippet over one or more hosts. |
| 62 | `ssh_snippet_list` | List reusable command snippets from `~/.agent2ssh/snippets.json`. |
| 63 | `ssh_snippet_save` | Create or replace a reusable command snippet without executing it. |
| 64 | `ssh_snippet_delete` | Delete a reusable command snippet by name without executing it. |
| 65 | `ssh_connection_status` | List current embedded SSH connection status. Combine `host`, `ip`, `group` and `keyword` to filter results. |
| 66 | `ssh_connect` | Manually establish and retain an embedded SSH connection to a specific host. |
| 67 | `ssh_disconnect` | Manually close a retained embedded SSH connection to a specific host. |
| 68 | `ssh_webhook_config` | Get or set webhook notification configuration. Use `action: "get"` to retrieve current config, or `action: "set"` with `url`/`events`/`secret` to update. |
| 69 | `ssh_config_export` | Export team configuration (hosts without private key paths, risk rules, and playbooks). Returns a JSON object suitable for sharing within a team. |
| 70 | `ssh_config_import` | Import team configuration from a JSON object. Merges hosts (skips duplicates by name), and overwrites risk rules and playbooks if provided. |
| 71 | `ssh_config_import_preview` | Preview what a team config import will change without actually importing. Shows hosts to add, skip, update, and risk rules/playbook changes. |
| 72 | `ssh_doctor` | Run diagnostic checks on the agent2ssh environment: embedded SSH/keygen capability, config directory, `hosts.json`, daemon token permissions, daemon health, optional config files, and audit log size. |
| 73 | `ssh_metrics` | Retrieve basic metrics from the local agent2ssh daemon (requests, execs, blocked commands, durations, approvals). Reads from `GET /metrics` on the local daemon — see [Daemon address](#daemon-address). |
| 74 | `ssh_preview_exec` | Preview what an execution will do before running it. Returns target hosts, commands, risk levels, warnings, and whether approval is required. Supports single-host and multi-host preview. Fails when a multi-host selection matches no configured host, matching `ssh_exec_multi`. The `requires_approval` field answers the risk question alone — `true` only for a high-risk command — and never consults approval policies, so `false` does not mean `/exec` will run without an approval. |
| 75 | `ssh_approval_policies_list` | List all configured approval policies. Each policy specifies when approval is required based on host, tags, risk level, and command pattern. |
| 76 | `ssh_approval_check` | Check whether running a command on a specific host requires approval based on configured policies. Returns the matching policy name and whether approval is needed. `false` means no policy demands an approval, not that `/exec` will run unapproved: a high-risk command still needs `force` or an approval, and this check takes no `force` to account for it. |
| 77 | `ssh_health_snapshot` | Collect a health snapshot (uptime, disk, memory, load, SSH latency) for configured hosts. Returns per-host data collected concurrently via SSH. |
| 78 | `ssh_daemon_diagnose` | Run connection diagnostics on a remote daemon: TCP connectivity, TLS handshake, token configuration, authentication, version compatibility, latency. Returns a detailed report. |
| 79 | `ssh_daemon_version_check` | Check version compatibility between this build and a remote daemon. Returns local version, remote version, compatibility status, and a human-readable message. |
| 80 | `ssh_daemons_view` | Get a unified view of all daemons (localhost + remotes) with their health, metrics, and host counts. |
| 81 | `ssh_metrics_trend` | Show execution metrics trends: volume, failure rate, risk distribution, top hosts, hourly breakdown. Supports `24h` / `7d` / `30d` / `all` period selection. |
| 82 | `ssh_events_subscribe` | Subscribe to the event bus. Returns an `events` array that is empty in practice: the call creates a fresh `broadcast` receiver and drains it a few statements later in the same synchronous call, so the only events it can see are those published inside that window — a new receiver gets no backlog. Use the daemon's SSE endpoint `GET /events/stream` for actual events. |
| 83 | `ssh_sync_diff` | Compare Agent2SSH hosts with `~/.ssh/config`. Shows hosts only on one side and conflicts. |
| 84 | `ssh_sync_export` | Export Agent2SSH hosts to SSH config format file (default `~/.ssh/config.d/agent2ssh.conf`). MCP explicit paths must stay directly inside `~/.ssh/config.d/`. |
| 85 | `ssh_redact_rule_list` | List the sensitive-data redaction rules this instance applies before it writes an audit record, webhook notification, playbook result or diagnostic export. Each rule is marked when it is one of the built-in defaults. Read-only. |
| 86 | `ssh_redact_rule_add` | Add a redaction rule. A rule's pattern is its identity, so adding a pattern that is already present fails instead of overwriting it, and an invalid regex is rejected before anything is written. The replacement is literal. |
| 87 | `ssh_redact_rule_update` | Replace the redaction rule identified by `pattern`. Omit `new_pattern` to keep the current pattern, which is the usual case of changing only the replacement. |
| 88 | `ssh_redact_rule_remove` | Remove a redaction rule. Requires `force: true`, because it stops that class of secret being redacted everywhere this instance writes; a call without it is rejected and changes nothing. `ssh_redact_rule_reset` restores the built-in set. |
| 89 | `ssh_redact_rule_reset` | Restore the built-in redaction rule set, discarding every edit. This is the way back from a removal, because it only ever adds rules back. |
| 90 | `ssh_highlight_rule_list` | List the terminal highlight rules the UI paints matches with. Read-only. |
| 91 | `ssh_highlight_rule_add` | Add a terminal highlight rule. A rule's keyword is its identity, so a duplicate fails instead of overwriting. Rules are stored as regular expressions: pass `literal: true` to escape the keyword first so it matches as plain text. |
| 92 | `ssh_highlight_rule_update` | Replace the terminal highlight rule identified by `keyword`. Every field you omit keeps its current value. `literal` escapes `new_keyword` and is meaningful only together with it. Changes only what the terminal paints, never what the app writes. |
| 93 | `ssh_highlight_rule_remove` | Remove a terminal highlight rule. Requires `force: true` so a mistyped keyword cannot quietly drop a rule you meant to keep. `ssh_highlight_rule_reset` restores the built-in set. |
| 94 | `ssh_highlight_rule_reset` | Restore the built-in terminal highlight rules, discarding every edit. |
| 95 | `ssh_algo_prefs_get` | Show the SSH algorithm preferences in effect for the next handshake, whether they are an override or the built-in defaults, and the defaults they would fall back to. Read-only. |
| 96 | `ssh_algo_prefs_set` | Replace one or more SSH algorithm lists; the ones you leave out keep their current value. Each list is checked before it is stored, so a list that could not complete a handshake is rejected rather than written. Takes effect on the next handshake. |
| 97 | `ssh_algo_prefs_clear` | Drop the SSH algorithm overrides and go back to the built-in safe defaults. |
| 98 | `local_environment_inspect` | Inspect the launch plan for a local shell. Use `probe_version` to query its version and `program` to select an installed candidate. Requires admin access. |
| 99 | `local_exec` | Run one command on the machine the daemon runs on, in a one-shot terminal environment: `local`, `local:<environment>` for a named shell of this machine's OS (Windows: `local:pwsh`, `local:cmd`, `local:gitbash`, `local:vs`, `local:wsl[:<distribution>]`; macOS: `local:zsh`, `local:bash`, `local:sh`, `local:pwsh`; Linux: `local:bash`, `local:sh`, `local:dash`, `local:zsh`, `local:pwsh`; or an id you defined in `environments.toml`) or `local:<runtime>:<container-id>` (`local:docker:abc123`). Forwards to the daemon, so the same gate chain as SSH exec applies (scope, risk, approval). Pass the project path in `cwd` or a distribution path in `wsl_cwd`. Use `program` to choose a candidate and `expected_program` to check the resolved path. |
| 100 | `local_task` | Manage a local background shell task. Use `start` with a unique `request_id`, `lookup` after a lost reply, or `list`, `status`, `poll`, `result` and `stop`. Read stdout and stderr with separate byte offsets. An unavailable receipt cannot establish whether execution occurred. |
| 101 | `resident_session_open` | Open a resident session: one shell for a `local:<id>` environment (a built-in id, or one you defined in `environments.toml`) that stays alive across commands, so cwd and exported variables persist. Use `cwd` or `wsl_cwd` to set the startup directory. With `reuse_key`, the MCP process can reuse the same shell in this project. Add `expected_session_id` to require the original state. Omit the key for a fresh shell. Forwards to the daemon; the open is authorized like an exec keyed on the environment's host id. Containers are refused (one-shot targets). |
| 102 | `resident_session_exec` | Run one command inside a resident session opened by `resident_session_open`. Authorized against the session's own host id, so it pays the same gate chain as a one-shot exec. Read `command_status` for the last statement. PowerShell cmdlets can succeed or fail with a null native `exit_code`. Output is bounded by the session's rolling window. A command that outlives its timeout kills the session — use `local_task` to poll independent background commands. |
| 103 | `containers_start_service` | Start the local container runtime's background service — the step a stopped runtime needs before discovery or exec can work. Apple container is the runtime with one; Docker and wslc have none and are refused rather than silently accepted. Reports `started`: `false` means the service was already up, so nothing was spawned. Local to the caller, like the CLI command: the service it starts is on this machine, so it does not need a daemon. |
| 104 | `resident_session_close` | Close a resident session and kill its shell. Authorized as `resident-session close` against the session's own host through scope, execution gate, limits, risk and approval. Closing an already-dead session still reclaims it. To read a session's buffered output without running a command, use `GET /resident-sessions/{id}` on the daemon, authorized as `resident-session read`. |

The local-execution tools above wait for the daemon's execution, shell-warmup and approval deadlines, rather than imposing a separate 30-second HTTP timeout. Connecting to the daemon is limited to 10 seconds in every case; command `timeout_secs` still applies. The session, forward and gate tools (`ssh_session_*`, `ssh_forward_*`, `ssh_gate_status`) use a second client that also caps the whole request at 30 seconds, so a daemon which accepts the connection and then stalls fails them at that cap rather than at any command deadline.

## Connection profiles and shared memory

All six tools use the local daemon and the `ops` group. The two capabilities
`hosts.context.v1` and `hosts.memory.v1` are independent. Start with
`ssh_list_hosts` and use `ssh_host_info` to obtain the current binding.
Read and write memory with `scope: "connection"`. Treat notes as reference
material. Only an explicit managed operation can request elevation.
For conflicts preserve the draft and read the current revision before merging.
After `result_unknown`, use the original request ID with `ssh_host_info` and
`operation: "memory_write"` or `"profile_patch"`. Do not replay an uncertain write.

## Result contract

How every tool answers, and what a client can rely on.

**Success.** `content` holds one text block and `structuredContent` holds the same data as JSON. For the three tools that run one command — `ssh_exec`, `local_exec`, `resident_session_exec` — the text is a header line followed by the output as the command printed it:

```text
exit_code: 2 | duration_ms: 41 | risk_level: low | host: web1

[stdout]
...
[stderr]
...
```

A non-zero `exit_code` is a normal result: the tool worked, the command reported failure. Every other tool answers with compact JSON text.

**`structuredContent` is always an object**, as the protocol defines it — a strict client validates it as one and rejects the whole result otherwise. A tool whose natural answer is a list (`ssh_list_hosts`, `ssh_audit`, `ssh_ping`, `ssh_session_list`, `ssh_doctor`, …) or a bare value comes back as `{"result": [...]}`; the `content` text stays the list itself.

**Protocol revision.** `initialize` answers with the revision the client asked for when the server speaks it (`2025-06-18`, `2025-03-26`, `2024-11-05`) and `2025-06-18` otherwise, so the client can decide. What the server sends beyond the oldest — `structuredContent`, `isError`, tool `annotations`, `instructions` — is additive and ignored by a client that does not know it.

**Output size.** Each `stdout` / `stderr` — in a single result, in every per-host result of `ssh_exec_multi`, in every playbook step — is bounded to `max_output_bytes` (default 32768) before it is returned. A longer stream keeps its head and tail around a `[... N bytes omitted; full stdout (M bytes) saved to <path> ...]` marker, and the result gains `<stream>_total_bytes` and `<stream>_file`. The file is on the machine the MCP server runs on, under `~/.agent2ssh/outputs/` (override with `AGENT2SSH_MCP_OUTPUT_DIR`), owner-readable only, and removed after seven days. `AGENT2SSH_MCP_MAX_OUTPUT_BYTES` changes the default bound for a whole client. The capture behind it is still bounded at 4 MiB per stream; `truncated` / `dropped_bytes` report that outer bound, as before.

**Failure.** A tool that fails answers with a result whose `isError` is `true` — not a JSON-RPC error — so the model reads it and can act. The text starts `Error [<code>]: <message>`, then `Hint: <next step>` when there is one. `structuredContent.error` carries `code`, `message` and `hint`.

| Code | Meaning | What to do |
|------|---------|------------|
| `invalid_arguments` | A required argument is missing or has the wrong shape | Fix the call |
| `host_not_found` | No host profile has that alias | The hint lists up to five similar visible aliases and the host lookup entry |
| `force_required` | High-risk command without `force` | Confirm with the user, then retry with `force: true` |
| `command_blocked` | Blocked by risk policy | Do not retry |
| `approval_required` | An approval policy applies and this path cannot prompt | Ask the user |
| `approval_rejected` / `approval_timed_out` | A person said no, or nobody answered | Ask the user before retrying |
| `policy_denied` | Outside the caller's scope | Do not retry |
| `gate_paused` | A person paused execution globally | Do not retry; ask the user to resume it |
| `rate_limited` | An execution rate or session limit is in force | Wait, or run fewer commands at once |
| `exec_timeout` | The command outlived `timeout_secs` | See below |
| `ssh_auth_failed` / `ssh_connect_failed` / `ssh_host_key_mismatch` | The connection could not be made | Check the profile; `ssh_ping` tests reachability |
| `daemon_unavailable` | A daemon-only tool with no daemon running | `agent2ssh daemon start` |
| `daemon_error` | The connection to the daemon dropped after the request went out | The command may have run: check `ssh_audit` before retrying |
| `binding_invalid` | The MCP binding did not verify; no tool runs | `agent2ssh integrate add <client>`, restart the server |
| `timeout` / `tool_error` | Any other timeout / any other failure | Read the message |

**Timeouts keep the output.** An `exec_timeout` result carries what the command printed before the deadline — `[stdout before the timeout]` / `[stderr before the timeout]` in the text, `stdout` / `stderr` / `timed_out` / `process_stopped` in `structuredContent`. `process_stopped` is `false` for an SSH host: closing the channel does not stop the remote process, so it may still be running. It is `true` for a local target, whose process tree is killed at the deadline.

**Protocol errors.** Only a request the server cannot dispatch is a JSON-RPC error: an unknown method (`-32601`), an unknown tool or missing `params` (`-32602`), a line that is not JSON (`-32700`, after which the server keeps serving).

**Concurrency and cancellation.** `tools/call` requests run concurrently, so a slow command does not hold up other calls; responses arrive as each finishes, matched by `id`. `notifications/cancelled` with a `requestId` drops that call's response. Work already running on an SSH host is not interrupted by a cancellation — it ends at its own `timeout_secs` and is audited as usual.

## Risk Levels

Commands are classified into four risk levels:

- **low** — safe read-only commands (ls, cat, whoami, etc.)
- **medium** — commands that modify state (apt install, git push, sed -i, etc.)
- **high** — potentially destructive commands (sudo, rm -rf, chmod 777, etc.)
- **blocked** — unconditionally dangerous commands (mkfs, rm -rf /, shutdown, fork bomb, etc.)

High-risk commands require daemon approval or `force: true` when policy allows. `ssh_exec` and `ssh_exec_multi` hand the work to the **local daemon** whenever one is running, so an approval policy raises a card a person can answer in the desktop app, and the execution gate and rate limits apply; `daemon_alias` names a *remote* daemon instead. Only when the local daemon cannot be reached at all (no token file, or the connection is refused) does the exec run inside the MCP process, which has no approval handler: a policy match then fails closed with `approval_required`. A connection that drops *after* the request reached the daemon is never retried in process — the command may already have run — and answers `daemon_error` with a pointer to `ssh_audit`. `ssh_connect`, `ssh_disconnect` and `ssh_connection_status` follow the same rule, so a connection retained for later `ssh_exec` calls lives in the process those calls run in. Blocked commands are always rejected.

## Execution Authorization

MCP exec, exec-multi, playbook, SFTP, session open/write, forward add, connect, and disconnect operations use the shared Agent2SSH authorization path where applicable:

- daemon or remote-token scope is checked before approval
- effective risk combines built-in rules and user policy rules
- user policy rules can only escalate built-in risk
- host/playbook `risk_override` can lower or raise non-blocked risk
- rejected attempts are written to the audit log with the MCP source

## Approval Flow

When the daemon is running, high-risk commands can be routed through an approval gate:

1. MCP `ssh_exec` or another daemon-routed operation with high-risk work creates an approval request. The MCP call stays open while the card is pending and returns when it is approved (the result), rejected (`approval_rejected`) or times out (`approval_timed_out`)
2. Query pending approvals with `ssh_approval_list`
3. Approve or reject with `ssh_approval_respond`

## Policy-as-Code (Recommended)

Define unified security policies in `~/.agent2ssh/policy.toml`. This file supports risk rules and approval policies in one versionable place. Execution gate, execution limits, and anomaly detection use their own files: `execution_gate.json`, `execution_limits.toml`, and `anomaly.toml`.

```toml
[risk.blocked]
patterns = ["kubectl delete namespace*", "terraform destroy*"]

[risk.high]
patterns = ["docker system prune*", "git push *force*"]

[risk.medium]
patterns = ["apt install*", "yum install*"]

[[approval.policies]]
name = "production high risk"
tags = ["production"]
min_risk = "high"
requires_approval = true
ttl_secs = 300

[[approval.policies]]
name = "sandbox auto approve"
hosts = ["sandbox"]
requires_approval = false
```

All risk rules support glob patterns with `*`. User rules are merged with built-in classification and can only raise risk; they cannot downgrade an internally classified high or blocked command.

> Legacy `~/.agent2ssh/risk_rules.toml` is still supported for backward compatibility, but `policy.toml` is the recommended approach for new deployments.

## Per-Host Risk Override

Set `risk_override` on a host profile to override the risk level for non-blocked commands on that host. For example, setting `risk_override: "low"` on a sandbox host lowers non-blocked commands before approval checks. Commands classified as `blocked` by built-in or user-defined rules are never downgraded by overrides.

## SSH Connection Retention

Agent2SSH can retain embedded SSH sessions for faster connection checks and preconnect workflows:

- Use `ssh_connection_status` to see which hosts have active connections.
- Pass an arguments object such as `{"host":"fenxiao"}` or `{"group":"production","keyword":"web"}` to `ssh_list_hosts` or `ssh_connection_status`. All supplied filters must match. Omit all filters for the visible inventory. No match returns an empty list.
- `ip` compares the configured SSH address numerically. Use `{"ip":"192.0.2.10"}`, `{"ip":"2001:db8::1"}` or a CIDR such as `{"ip":"192.0.2.0/24"}` or `{"ip":"2001:db8::/64"}`. All matching aliases are retained, including different ports or users. Equivalent IPv6 spellings and bracketed IPv6 addresses match. IPv4 and IPv6 stay separate, even for `/0`. Hostnames are never resolved. Invalid filters return `invalid_arguments`.
- `host` selects an exact alias and `group` selects an exact group ID or local display name. Both are case-sensitive. With `daemon_alias`, use the remote group ID. `keyword` matches a case-insensitive substring of the alias, address, username, group, tags, environment, role or owner. Filtering applies before text and structured output are generated.
- Use `ssh_connect` to pre-establish a connection, `ssh_disconnect` to tear one down
- Jump-host connections use the same embedded direct-tcpip bastion channel as exec, SFTP, terminal, sessions, and forwards

**The daemon reuses connections automatically.** The first authorized SSH command or SFTP operation opens the connection. Later operations on the same host share it across MCP processes, including the jump chain. Concurrent first requests share one handshake.

- **Idle lifetime.** The daemon retains up to 16 automatic connections for 120 seconds after the last borrower finishes. It evicts the least recently used idle connection first. If all slots are busy, the operation uses an independent connection. Set `AGENT2SSH_AUTO_REUSE=0` on the daemon to disable automatic reuse.
- **Explicit retention.** `ssh_connect` promotes an existing healthy connection and enables the normal keepalive and reconnect policy. `ssh_disconnect` releases the current connection. A subsequent operation can establish a new one. Separate CLI invocations have separate processes.
- **Concurrency.** Each operation opens a new SSH channel. A timeout closes only that channel. The daemon checks authorization for each operation, even when the transport is already authenticated.
- **Recovery.** A changed host, jump or proxy profile requires a fresh connection. A failed channel open can fall back before dispatch, including when the server's `MaxSessions` limit is reached. Once a command or file request has been sent, the daemon never replays it.
- **A timed-out command still occupies a server-side session slot** until it exits, because closing a channel does not stop a pty-less remote process (see `timeout_secs`). Many timed-out long-running commands on one retained connection therefore exhaust its slots; later calls fall back to their own connections until the commands end. Wrap long work in `timeout <secs>` on the remote side.

PTY sessions, port forwards and probes use their own connections. The optional `auto_reuse` field of `ssh_connection_status` reports automatic connection state, active channels, reuse count and idle time remaining. The daemon’s `/metrics` endpoint reports aggregate `ssh_auto_reuse` counters.

## Webhook Notifications

Configure `~/.agent2ssh/webhook.toml` to receive event notifications:

```toml
url = "https://example.com/agent2ssh-webhook"
events = ["approval_required", "exec_blocked", "exec_completed"]
secret = ""  # Optional HMAC-SHA256 signing key
```

When the URL contains `hooks.slack.com`, messages are automatically formatted as Slack Block Kit messages. Use `ssh_webhook_config` to get or set configuration programmatically.

## Playbooks

Define reusable command sequences in `~/.agent2ssh/playbooks.toml`:

```toml
[[playbooks]]
name = "deploy-web"
description = "Pull latest code and restart web service"
steps = [
  "cd /opt/app && git pull",
  "systemctl restart nginx",
]
tags = ["production", "web"]
risk_override = "high"
```

Use `ssh_playbook_list` to list all playbooks, `ssh_playbook_run` to execute one on a target host. Steps run sequentially and halt on first failure. Provide `reason` and `change_id` when the resulting audit entries need operational context.

## Remote Daemon

Connect to agent2ssh-daemon instances running on other machines via `~/.agent2ssh/remotes.toml`:

```toml
[[remotes]]
alias = "ci-server"
url = "http://192.168.1.100:7722"
token_env = "AGENT2SSH_PROD_TOKEN"

[remotes.scope]
allowed_tags = ["staging"]
allowed_commands = ["uptime", "df *", "git *"]
denied_commands = ["rm *"]
```

Use `ssh_list_daemons` to see configured daemons with connectivity status. Pass `daemon_alias` to `ssh_exec` to route commands through a remote daemon. The CLI supports `--daemon <alias>` as a global flag. `remotes.toml` scope is enforced client-side before forwarding; the remote daemon can also enforce server-side scoped tokens via `daemon_tokens.toml`.

### Ordinary SFTP routing and direct content

The daemon advertises `sftp.retained` and `sftp.content`. MCP uses the daemon when the corresponding capability exists; an absent/unreachable daemon or an older daemon without the capability is detected before dispatch and the existing local authorization path is used. Capability discovery is bounded; a malformed or unresponsive health result stops before dispatch. An HTTP error or missing response after dispatch never triggers another file operation. A subsystem is opened per operation, reusing the retained connection if it matches the current host/jump/proxy profiles. A failed subsystem open may isolate on a fresh connection before the first file request. `timeout_secs` controls connection/subsystem and per-request waits. A transfer ID is registered in the executing process until the transfer finishes; a simultaneous duplicate ID is rejected. Ordinary HTTP transfers have no external cancellation endpoint yet. Download limits apply to bytes written even if the remote size is unavailable, and a failed resumed download retains an existing final file.

Read pages are always base64; concatenate the decoded bytes, not text fragments. `utf8_text` describes the page, and can be false at a multibyte boundary. `sha256` covers the bytes returned by that page. Write creation uses an exclusive publish; overwrite uses a sibling staging file, rechecks the supplied expected SHA-256 and mode just before atomic replacement, and requires server support for POSIX rename. SFTP has no compare-and-swap rename against concurrent external writers, so the digest check cannot serialize edits by other SSH clients.

CLI `agent2ssh sftp read <host> <path> --offset <n> --max-bytes <n>` returns the direct read JSON. `agent2ssh sftp write <host> <path>` consumes raw bytes from stdin and returns file size and SHA-256 as JSON. Pass `--expected-sha256 <digest>` for replacement. CLI file operations retain their existing process-local authorization behavior. Explicitly retained SSH connections expire after 30 minutes without a borrower by default (`AGENT2SSH_RETAINED_IDLE_TTL_SECS=0` disables expiry). A running borrower is not reaped.

Review notes for ordinary file operations: conditional writes canonicalize the remote parent using server paths and serialize the precondition/publish sequence per target in the process. Replacement preserves known ownership and mode, or fails before publishing. A duplicate live transfer ID is rejected, and a cancelled or over-limit resumed download leaves an existing final file intact. An already-dispatched operation records its execution audit even if the caller stops waiting.

### Asynchronous SSH tasks and output formats

`ssh_task_start` requires the daemon (`exec.tasks` capability). It returns a task ID immediately, even if preflight approval is pending; `request_id` deduplicates an identical start from the same source and bearer while the task is retained and for 24 hours from reservation, across daemon restarts. A retained receipt with no available task returns a conflict instead of dispatching again. `ssh_task_poll` takes stdout_offset/stderr_offset, returns Base64 pages, text when valid UTF-8, next_offset, retained_from, gap and total_bytes. Offsets are independent per stream. Polling and listing consume nothing. `ssh_task_stop` requests TERM on that SSH channel. Only confirmed remote exit or cancellation before dispatch is reported as cancelled; otherwise the state can be unknown. Results expire after one hour or bounded retention eviction. An ID from a previous daemon is rejected as task_daemon_restarted. Do not replay unknown outcomes.

For a managed SSH task, use `privileged: true` and a unique `request_id` on
`ssh_exec` or `ssh_task_start`. The request accepts the plain business command
and an optional `method` (`sudo` by default, `su` when explicit) and
`required_output_mode` (`separate` or `combined`). A local daemon must advertise
`exec.privilege.v1` and the selected method. The loopback daemon supports separate output for sudo and su on Linux hosts.
Sudo uses the login password. Explicit su uses only the separate root credential.
A rejected operation never switches methods. Required approval opens a native dialog on macOS or Windows. Keep
credentials and verification responses out of tool inputs and command text.

An in-progress result includes the original `task_id`. Resume inspection with
`ssh_task_status`, `ssh_task_poll`, or `ssh_task_result`. Managed terminal
results carry the business exit code in `result.exit_code`, including nonzero
values. After acknowledgement loss, `ssh_task_list` with the original
`request_id` only looks up a retained task scoped to the authenticated principal
and source. Treat an unavailable lookup or an uncertain cancellation as an
unknown outcome. Refer to the original task or audit rather than resubmitting.
See the [MCP guide](guides/mcp-quickstart.md#托管-ssh-任务).


`ssh_load_tools` accepts optional `groups` (core, ops, admin, rules, diagnostics, all). It reports groups and counts; a successful addition sends notifications/tools/list_changed. A static client can restart with AGENT2SSH_MCP_TOOLS=all or group names.

Exec output_format supports text (default), json, compact, summary. StructuredContent remains the same; if core capture lost bytes, spill references explicitly describe captured partial output. SFTP list/stat retain their default text output and optionally accept output_format for rich metadata (sftp.metadata capability). List supports offset/limit pagination (default 100, max 1000); stat uses lstat, and symlink target data and dangling state are separate from entry type.

CLI `sftp ls --metadata --offset 0 --limit 100` and `sftp stat --metadata` emit the same structured metadata as MCP. The original `--json` result of ls/stat remains an ExecResult. Text listings show available link targets with ` -> `, and stat reports the link itself. Unknown owner names are null because SFTP v3 provides numeric IDs. Listing pagination reflects the live directory on each request.

Multi-host exec responses retain each host’s original error string and include optional `error_details` for typed SSH failures and timeouts, including dispatch and partial-output evidence.

### Shared-core file, batch, session and operations extensions

- `ssh_sftp_read` accepts `tail_bytes`, `tail_lines` or one-based `start_line`/`line_count` in addition to byte offsets. The returned byte offset and digest remain authoritative. `ssh_sftp_write` accepts `append:true` only with the previous full digest (a repeat conflicts), plus optional `verify:true`. New options require `sftp.file_ops`. Use `ssh_sftp_file` for copy, checksums, mode, link metadata, filename glob search and realpath/home. Copy is exclusive and verifies before publication. Search reports clipping; it never follows directory symlinks.
- `ssh_exec_multi` accepts `strict_preflight`, `grouped` and `only_anomalies`. Grouped results place identical complete streams in `groups`; each member's result retains its host, command, risk, exit and duration metadata. Restore members' stdout/stderr from their group; incomplete captures remain separate. Nonzero exits count as failures. `ssh_task_start_multi` validates all targets and returns per-host task IDs. Poll them with the existing task tools. A batch request ID binds the full ordered resolved target list and command for 24 hours, including daemon restart (`exec.multi_task_receipts`). Individual hosts also retain their durable task receipts. An ambiguous remote result is never retried automatically.
- For a large build artifact, call `ssh_sftp_upload` with `managed: true` and omit `timeout_secs`. Poll `ssh_transfer` with `action: "status"` and the returned `transfer_id`. The initial `bytes: 0` is a start receipt. Wait for `status: "succeeded"` before deploying the file. Both status and list report `phase: "completed"` on success. A paused or failed transfer can be resumed with `action: "resume"` and the same ID.
- Managed uploads and downloads create missing files exclusively. Set `replace: true` to also allow replacement of an existing regular file. A new file that appears during staging is protected.
- After `bytes == total`, check `verification_method`. With `remote_sha256`, the daemon asks the SSH host to hash the file on another channel of the same connection. No intermediate byte count is available. With `sftp_readback`, follow `phase_bytes` and `phase_total` through the full readback. The counters restart for each check. A matching full-length partial resumes at verification with zero additional payload writes.
- Full-file verification tries `sha256sum`, `shasum -a 256` or `openssl dgst -sha256` in that order of availability. The fixed command receives the absolute filename on stdin and uses the caller's exec policy and rate limits. A required approval, denied command, unavailable tool, timeout (10 seconds for execution), unsupported filename or invalid reply selects SFTP readback without a new approval prompt. A valid digest mismatch stops publication. Existing remote destinations and both legs of managed exchanges use the same selection independently. Prefix checks that need the original file handle or incremental hash state still read the prefix.
- After a daemon restart, a paused single-file upload may be absent from the in-memory list. If the unpublished partial and its metadata remain, call `ssh_sftp_upload` with the original host, paths, `replace` value and `transfer_id`, plus `managed: true` and `resume: true`. Check the destination first if publication was uncertain.
- A dropped SFTP reply channel permits one recovery attempt per upload. Ordinary uploads reopen a nonempty partial without truncation, compare its entire prefix to the same source and write only the suffix. Managed uploads reuse the staged file and metadata, then verify the entire content before publication. A cancel, conflict, or uncertain publication never triggers an automatic replay.
- `ssh_transfer` starts an upload or download with absolute paths on the daemon and remote host. It returns a UUID before the transfer completes, reuses the terminal resume-sidecar protocol, verifies the full content before publication and exposes bytes, total, speed, ETA and completion/error. `pause` requests cancellation, `resume` retries a paused/failed operation under the same ID. Completed results are retained in memory for up to an hour, at most 128 tracked transfers. Durable receipts (`sftp.transfer_receipts`) retain dispatch and terminal outcome for 24 hours. After daemon restart, a previously active or unknown transfer requires an intact matching sidecar; a completed ID cannot publish again. Destination content and metadata are checked again before publication. Existing synchronous upload/download remain compatible; set managed=true on ssh_sftp_upload/download to opt into the same managed protocol. Resumed terminal transfers verify the entire staged digest before publication.
- `ssh_session_usage` shows the session-limit configuration and live session IDs, sources, host/tag dimensions and idle time. A running session can be reused through its ID with session read/write; selecting a different connection does not implicitly close other sessions. Defaults are unchanged pending measurements.
- `ssh_connection_status` also returns the latest SSH attempt, phase and hop timings, last use, reuse count, and currently tracked SSH channels. Retained health and latest connection attempt are distinct.
- `ssh_forward_control` reports listener status separately from last observed target reachability. Save/edit a stopped rule and choose auto_start, explicitly start it, pause without deleting it, or probe the target independently. Saved rules only start after daemon restart if auto_start and desired_running are both true. A manually stopped rule stays stopped. Batch controls return an individual outcome for each UUID.
- `ssh_snippet_save` accepts optional favorite and parameter definitions; preview a snippet with `ssh_snippet_run` and `preview:true`, then execute with the returned expected_snippet and a list of hosts. Missing parameters prevent dispatch. Playbook list supports include_definitions; save/delete are exposed. An advanced step's `capture_stdout_as` stores complete stdout (up to 16 KiB) as one quoted shell argument; later `{{variable}}` placeholders are resolved and authorized at runtime. The preview marks runtime variables; static steps are pre-authorized before execution. A failed step stops later steps. Set background=true on ssh_playbook_run for a daemon-owned run, then poll ssh_playbook_status with its returned run_id; this works after MCP reconnect. Run outcomes are retained for up to one hour (64 records); audit history is searchable by run_id. Synchronous callers join the same daemon-owned run. A client-supplied run_id is durably reserved for 24 hours (`playbooks.run_receipts`); ssh_playbook_status without an ID lists recent runs. An unavailable run must not be replayed automatically.

CLI file operations share the same core. Use `agent2ssh sftp read HOST PATH --tail-lines 20`, `--start-line N --line-count M`, `agent2ssh sftp write HOST PATH --append --expected-sha256 DIGEST --verify` (stdin content), and `agent2ssh sftp file HOST ACTION PATH`. For chmod, CLI `--mode 600` is octal; MCP mode is an integer.

Forward mutations use the exact authorized rule definition and are serialized per rule. Before auto-start the daemon rechecks the current desired-running policy. Session usage reports pending reservations and scoped matching-session occupancy. Connection status distinguishes lease attempts (`reuse_count`) from successful borrower channels on the current transport (`reused_channels`); each phase records the address and hop. Captured Playbook stdout must occupy a standalone unquoted shell argument. Missing template parameters stop before dispatch.

### Batch SFTP and concise host hints

- `ssh_sftp_batch` accepts a batch_id (UUID, generated if omitted), a default host and up to 32 ordered items with per-item host, operation, optional id and the fields of the corresponding direct operation. Supported operations are read, write, ls (paged metadata), stat (rich metadata), file (home/resolve/chmod/readlink/copy/checksum/search), mkdir, rename, rm, rmdir and rm-rf. Every item uses the ordinary daemon scope, rate, gate, approval and audit path. Failures do not hide the results of other items; each result carries index, id, host, status and either result or typed error. Aggregate byte reads are capped by max_read_bytes (default 32768, maximum 5 MiB); metadata entries by max_list_entries (default 500, maximum 5000). Requested page limits can be reduced to remaining budget; after exhaustion the selected item is rejected before dispatch. Batch audit carries batch_id and item_index. Results are retained for one hour (64 records); a 24-hour durable receipt prevents replay of a reserved ID. Query with batch_id and no items after reconnect; do not automatically retry ambiguous file mutations.
- Unknown aliases retain `host_not_found`. For a configured remote, pass its daemon_alias to ssh_list_hosts. Up to five ranked nearby aliases and the visible host count are available under `host_suggestions`; unrelated names give the lookup entry rather than dump the whole registry. Daemon suggestions are filtered by its authenticated host/tag scope; remote CLI, MCP and daemon proxy additionally respect the configured remote scope. Local fallback uses its own registry; no error selects another host automatically.
