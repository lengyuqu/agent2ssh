// =============================================================================
// Frontend type definitions for agent2ssh
//
// These types mirror the Rust structs in src-tauri/src/types.rs,
// src-tauri/src/approval.rs, src-tauri/src/playbook.rs,
// src-tauri/src/notify.rs, src-tauri/src/keys.rs, and
// src-tauri/src/remote.rs.
//
// Type alignment with Rust (src-tauri/src/types.rs et al.):
// - All types mirror Rust structs 1:1 in field names and ordering.
// - RiskLevel: Rust enum (rename_all = "lowercase") → TS union type
//   "low" | "medium" | "high" | "blocked".
// - ApprovalStatus: Rust enum (rename_all = "snake_case") → TS union type.
// - DateTime<Utc> → string (ISO 8601, e.g. "2025-01-01T00:00:00Z").
// - Uuid → string (UUID v4 format).
// - u128 → number (duration_ms, total_duration_ms); safe up to 2^53 in JS.
// - Rust Option<T> maps to T | null in JSON; TypeScript uses optional (?:)
//   with "| null" to handle both missing and null cases.
// - Rust #[serde(default)] fields may be absent from JSON; TypeScript marks
//   these as optional (?).
// - Rust enums with #[serde(rename_all = "lowercase")] serialize as lowercase
//   strings; enums with rename_all = "snake_case" serialize as snake_case.
// - WebhookEvent optional fields use #[serde(skip_serializing_if)] in Rust,
//   so they are absent from JSON (not null) when unset — TS marks them as
//   optional with "| null".
//
// Known differences: NONE — all Rust structs are fully represented.
// Last verified: 2026-06-12
// =============================================================================

// Rust: types.rs — RiskLevel (rename_all = "lowercase")
export type RiskLevel = "low" | "medium" | "high" | "blocked";

export type CloseWindowAction = "minimize_to_tray" | "quit_application";

export type AppPreferences = {
  closeWindowAction: CloseWindowAction;
};

export type RecordingConfig = {
  enabled: boolean;
};

export type RecordingInfo = {
  id: string;
  host: string;
  createdAt: string;
  durationSeconds: number;
  width: number;
  height: number;
  sizeBytes: number;
};

export type RecordingContent = {
  info: RecordingInfo;
  content: string;
};

// Rust: types.rs — HostProfile
// Tags field uses #[serde(default)] so it may be absent (defaults to []).
export type HostFingerprintStatus = {
  host: string;
  address: string;
  hostKeyAlgorithm: string;
  fingerprintSha256: string;
  trusted: boolean;
  expectedHostKeyAlgorithm?: string | null;
  expectedFingerprintSha256?: string | null;
};

export type TrustHostFingerprintRequest = {
  host: string;
  expectedFingerprintSha256?: string | null;
  hostKeyAlgorithm: string;
  fingerprintSha256: string;
};

export type HostProfile = {
  name: string;
  host: string;
  user?: string | null;
  port?: number | null;
  key_path?: string | null;
  password?: string | null;
  passphrase?: string | null;
  jump_host?: string | null;
  proxy_id?: string | null;
  risk_override?: RiskLevel | null;
  tags?: string[];
  group: string;
  env?: string | null;
  role?: string | null;
  owner?: string | null;
  /** false = human-only: AI/automation sources are refused (default true). */
  ai_allowed?: boolean;
  /** Command run on the remote shell right after connect (OpenSSH's
   *  `RemoteCommand`). Settable through `agent2ssh host add --init-command` and
   *  consumed in `embedded_ssh.rs`; `docs/api.yaml` declares it and
   *  `types.rs:84` has `#[serde(default)]`, so a missing field deserialises to
   *  `None`. This mirror used to omit it, and `AddHostForm` rebuilt the whole
   *  payload from its own form state — every host edited in the desktop lost a
   *  CLI-set `init_command` without a word. See L2-120 for the backend half. */
  init_command?: string | null;
};

// Rust: approval.rs — ApprovalMode (rename_all = "snake_case")
export type ApprovalMode = "auto" | "required" | "conditional";

// Rust: execution_control.rs — HostPolicySummary
export type HostPolicySummary = {
  host: string;
  ai_allowed: boolean;
  risk_override: RiskLevel | null;
  low: ApprovalMode;
  medium: ApprovalMode;
  high: ApprovalMode;
  policies: string[];
  blocked_patterns: string[];
};

export type HostGroup = {
  id: string;
  name: string;
  /** Hex color for UI badge (e.g. "#4A6CF7"). */
  color: string;
  /** Manual sort order (ascending). */
  sort_order: number;
};

export type ProxyProtocol = "http" | "socks5";

export type ProxyProfile = {
  id: string;
  name: string;
  protocol: ProxyProtocol;
  host: string;
  port: number;
  username?: string | null;
  password?: string | null;
};

// Rust: types.rs — ExecRequest
// force has #[serde(default)] so it defaults to false when absent.
export type ExecRequest = {
  host: string;
  command: string;
  force?: boolean;
  timeout_secs?: number | null;
  stdin?: string | null;
  max_output_bytes?: number | null;
  reason?: string | null;
  change_id?: string | null;
  source?: string | null;
};

// Rust: types.rs — ExecResult
// duration_ms is u128 in Rust; safe as JS number for realistic values.
// truncated uses #[serde(default)] so it defaults to false when absent.
export type ExecResult = {
  host: string;
  command: string;
  exit_code: number | null;
  stdout: string;
  stderr: string;
  duration_ms: number;
  risk_level: RiskLevel;
  truncated?: boolean;
  /**
   * True when risk_level is a bash verdict about a command the target ran in
   * another language (cmd.exe, PowerShell), so it may under- or over-state the
   * real risk. Absent for a classified result — the Rust side skips it when
   * false.
   */
  risk_unclassified?: boolean;
};

// Rust: types.rs — ExecMultiResult
export type ExecMultiResult = {
  host: string;
  result?: ExecResult | null;
  error?: string | null;
  error_details?: Record<string, unknown> | null;
};

// Rust: types.rs — PingResult
export type PingResult = {
  host: string;
  reachable: boolean;
  latency_ms?: number | null;
  error?: string | null;
};

// Daemon GET /health response.
export type DaemonHealth = {
  ok: boolean;
  version?: string | null;
  uptime_secs?: number | null;
  config_dir_available?: boolean | null;
  embedded_ssh_available?: boolean | null;
  embedded_keygen_available?: boolean | null;
  /** @deprecated Use embedded_ssh_available. Kept for older clients. */
  ssh_available?: boolean | null;
  pid?: number | null;
};

/// Read-only daemon diagnosis (#21). Only `daemon_status` returns it; the
/// field names are the Rust struct's snake_case because they travel over IPC.
export type DaemonDiagnosis = {
  config_dir: string;
  pid_path: string;
  token_path: string;
  log_path: string;
  pid_lock: "free" | "held" | "unknown";
  record:
    | { state: "missing" }
    | { state: "pid"; pid: number }
    | { state: "malformed"; raw: string; reason: string }
    | { state: "unreadable"; reason: string }
    | { state: "not-a-regular-file" };
  observation?:
    | { state: "absent" }
    | { state: "live"; start_time: number }
    | { state: "zombie" }
    | { state: "denied"; reason: string }
    | { state: "unknown"; reason: string }
    | null;
  health:
    | { state: "inactive" }
    | {
        state: "reporting";
        pid: number;
        same_pid: boolean;
        config_dir_matches?: boolean | null;
      };
  token: "accepted" | "rejected" | "missing" | "not-checked";
  verdict:
    | "healthy"
    | "running-unhealthy"
    | "unverified"
    | "stale"
    | "damaged"
    | "not-running";
  next_step: string;
};

export type DaemonControlResult = {
  running: boolean;
  pid?: number | null;
  message: string;
  /// Present only on `daemon_status`; other commands omit it.
  diagnosis?: DaemonDiagnosis | null;
};

export type CliPathStatus = {
  cliDir: string;
  cliPath: string;
  mcpPath: string;
  cliExists: boolean;
  mcpExists: boolean;
  inProcessPath: boolean;
  inUserPath: boolean;
  installed: boolean;
  message: string;
};

export type WebDavSyncConfig = {
  enabled: boolean;
  url: string;
  username?: string | null;
  remotePath: string;
  passwordConfigured: boolean;
  syncPasswordConfigured: boolean;
};

export type WebDavSyncSaveRequest = {
  enabled: boolean;
  url: string;
  username?: string | null;
  password?: string | null;
  syncPassword?: string | null;
  remotePath: string;
};

export type WebDavSyncStatus = {
  configured: boolean;
  enabled: boolean;
  lastAction?: string | null;
  lastSuccess?: boolean | null;
  lastMessage?: string | null;
  lastSyncAt?: string | null;
  lastUploadedBytes?: number | null;
  lastRemotePath?: string | null;
  portableDigest?: string | null;
  syncState: "in_sync" | "local_ahead" | "remote_ahead" | "diverged" | "unknown";
  syncSummary: string;
};

export type WebDavRecoveryResult = {
  fileCount: number;
  localPath?: string | null;
  backupId?: string | null;
};

// Rust: webdav_sync.rs — ConfigSnapshotInfo (V4-3)
export type ConfigSnapshotInfo = {
  id: string;
  label?: string | null;
  created_at?: string | null;
  files: string[];
};

export type DiagnosticLogEntry = {
  id: string;
  ts: string;
  level: "trace" | "debug" | "info" | "warn" | "error" | string;
  component: string;
  message: string;
  fields: unknown;
};

export type McpAgentConfigStatus = {
  id: string;
  name: string;
  source: string;
  config_path: string;
  detected: boolean;
  configured: boolean;
  status: string;
  command?: string | null;
  configured_source?: string | null;
  binding_authenticated: boolean;
  recommended_command: string;
};

export type McpAgentConfigureResult = {
  id: string;
  config_path: string;
  backup_path?: string | null;
  command: string;
  source: string;
  message: string;
};

export type McpAgentUninstallResult = {
  id: string;
  config_path: string;
  backup_path?: string | null;
  removed: boolean;
  message: string;
};

// Rust: integrate.rs — AgentSkillStatus (V5 agent skill install/update/uninstall)
export type AgentSkillStatus = {
  dir: string;
  path: string;
  installed: boolean;
  installed_version?: string | null;
  available_version?: string | null;
  update_available: boolean;
};

export type SkillHarnessStatus = {
  id: string;
  name: string;
  detected: boolean;
  dir: string;
  path: string;
  installed: boolean;
  installed_version?: string | null;
  available_version?: string | null;
  update_available: boolean;
};

// Rust: types.rs — SftpResult
// direction is SftpDirection enum (rename_all = "lowercase"): "upload" | "download"
export type SftpResult = {
  host: string;
  local_path: string;
  remote_path: string;
  direction: "upload" | "download";
  duration_ms: number;
  bytes: number;
};

export type SftpExchangeRequest = {
  source_host: string;
  source_path: string;
  destination_host: string;
  destination_path: string;
  transfer_id?: string;
};

export type SftpExchangeResult = {
  downloaded: SftpResult;
  uploaded: SftpResult;
  local_path: string;
  duration_ms: number;
};

// Rust: tauri_commands.rs — LocalDirEntry / LocalDirListing (local_ls command)
export type LocalDirEntry = {
  name: string;
  is_dir: boolean;
  size: number;
  modified_unix: number | null;
};

// Rust: types.rs — SftpDirEntry (sftp_read_dir command)
export type SftpDirEntry = {
  name: string;
  is_dir: boolean;
  size: number | null;
  modified_unix: number | null;
};

export type LocalDirListing = {
  path: string;
  parent: string | null;
  home: string;
  entries: LocalDirEntry[];
};

// Rust: types.rs — WalkEntry (recursive directory walk, J4)
export type WalkEntry = {
  rel_path: string;
  is_dir: boolean;
  size: number;
};

// Rust: session_list_core() returns Vec<(Uuid, String)> which serializes as
// an array of two-element arrays: [id_string, host_string].
export type SessionInfo = [string, string]; // [id, host]

// Daemon GET /sessions returns object rows so the desktop can take over
// sessions opened by MCP, CLI, or another daemon client.
export type DaemonSessionInfo = {
  id: string;
  host: string;
};

export type TerminalBroadcastTarget = {
  terminal_id: string;
  host: string;
};

export type TerminalBroadcastRequest = {
  targets: TerminalBroadcastTarget[];
  command: string;
  force?: boolean;
  all_or_nothing?: boolean;
};

export type TerminalBroadcastTargetResult = TerminalBroadcastTarget & {
  risk_level: RiskLevel;
  requires_approval: boolean;
  matched_policy: string | null;
  authorized: boolean;
  approval_granted: boolean;
  sent: boolean;
  error: string | null;
};

export type TerminalBroadcastResponse = {
  broadcast_id: string;
  enqueued_any: boolean;
  all_or_nothing: boolean;
  targets: TerminalBroadcastTargetResult[];
};

// Rust: types.rs — ForwardDirection (rename_all = "lowercase")
export type ForwardDirection = "local" | "remote";

// Rust: types.rs — ForwardRule
// id is uuid::Uuid in Rust, serialized as a UUID-format string.
export type ForwardRule = {
  id: string;
  host: string;
  direction: ForwardDirection;
  bind_port: number;
  target_host: string;
  target_port: number;
  /** Human-readable label. */
  name?: string | null;
  /** Optional group id. */
  group_id?: string | null;
  /** Jump-host override captured from --via at creation; re-applied on restart. */
  via?: string | null;
};

// Rust: types.rs — AuditFilter
// Used as query parameters in daemon GET /audit endpoint.
export type AuditFilter = {
  host?: string | null;
  risk_level?: RiskLevel | null;
  exit_code?: number | null;
  since?: string | null;
  until?: string | null;
  limit?: number;
  decision?: AuditDecision | null;
  /** Requesting client label (matches AuditEntry.source, case-insensitive). */
  agent?: string | null;
};

// Rust: types.rs — AuditDecision (rename_all = "snake_case")
export type AuditDecision =
  | "approved"
  /** A human approved a different command than the one requested. */
  | "approved_rewritten"
  | "rejected"
  | "timed_out"
  | "auto_allowed"
  | "blocked";

// Rust: types.rs — AuditEntry
// id is uuid::Uuid; ts is DateTime<Utc> (ISO-8601 string).
export type AuditEntry = {
  id: string;
  ts: string;
  host: string;
  command: string;
  exit_code: number | null;
  duration_ms: number;
  risk_level: RiskLevel;
  reason?: string | null;
  change_id?: string | null;
  source?: string | null;
  /** Absent on entries written before decisions were recorded. */
  decision?: AuditDecision | null;
  /** "human", "rule" or "timeout". */
  decided_by?: string | null;
  /** The command as requested, when the approver ran a rewritten one (then `command` is what ran). */
  original_command?: string | null;
};

export type AgentEventType =
  | "stream_connected"
  | "exec_started"
  | "exec_output"
  | "exec_completed"
  | "approval_requested"
  | "approval_responded"
  | "host_connected"
  | "host_disconnected"
  | "session_opened"
  | "session_input"
  | "session_output"
  | "session_closed"
  | "audit_rotated"
  | "config_changed"
  | "gate_changed"
  | "gate_rejected"
  | "limit_rejected"
  | "anomaly_detected";

export type AgentEvent = {
  id: string;
  event_type: AgentEventType;
  timestamp: string;
  data: Record<string, unknown>;
};

export type ExecutionGateMode = "active" | "paused";

export type ExecutionGateStatus = {
  mode: ExecutionGateMode;
  updated_at?: string | null;
  updated_by?: string | null;
  reason?: string | null;
};

// Rust: approval.rs — ApprovalStatus (rename_all = "snake_case")
// `revoked` is the fifth variant: written when an already-approved request is
// withdrawn (`revoke_approval`, `approval.rs`). Nothing produces it today —
// the only callers are tests and there is no HTTP route — but the contract
// lists it, so the mirror does too.
export type ApprovalStatus = "pending" | "approved" | "rejected" | "timed_out" | "revoked";

// Rust: approval.rs — ApprovalRequest
// id is uuid::Uuid; requested_at is DateTime<Utc>.
// Rust: approval.rs — RiskDetails
export type ApprovalRiskDetails = {
  built_in_risk: RiskLevel;
  user_risk_override?: RiskLevel | null;
  final_risk: RiskLevel;
  matched_policy?: string | null;
  /** The levels above came from the bash classifier applied to another language. */
  risk_unclassified?: boolean;
};

// Rust: approval.rs — ApprovalContext (every field is #[serde(default)])
export type ApprovalContext = {
  host_address?: string | null;
  host_env?: string | null;
  host_role?: string | null;
  /** Requesting client label (cli / mcp / daemon / AGENT2SSH_SOURCE value). */
  source?: string | null;
  risk_details?: ApprovalRiskDetails | null;
  reason?: string | null;
  change_id?: string | null;
  /** The approver may approve a rewritten command instead of the requested one. */
  rewritable?: boolean;
};

export type ApprovalRequest = {
  id: string;
  host: string;
  command: string;
  risk_level: RiskLevel;
  requested_at: string;
  ttl_secs: number;
  status: ApprovalStatus;
  context?: ApprovalContext | null;
  /** Set when the approver ran a rewritten command instead of `command`. */
  rewritten_command?: string | null;
  /** Withdrawal timestamp for an already-approved request. `docs/api.yaml`
   *  declares it and `approval.rs` writes it, but no HTTP route produces it
   *  today — mirrored here so the type stops dropping a field that is on the
   *  wire. Nothing renders it; that would be a product decision (L2-110). */
  revoked_at?: string | null;
  /** Command text captured at approval time, so the approved command survives
   *  a later edit to `command` (holds the rewritten text when one was
   *  approved). Declared in `docs/api.yaml`, dropped by this mirror until now. */
  approved_command_snapshot?: string | null;
};

// Rust: keys.rs — SshKeyInfo
// created_at is Option<String> in Rust (not a DateTime; stored as display string).
export type SshKeyInfo = {
  name: string;
  private_path: string;
  public_path: string;
  public_key: string;
  key_type: string;
  created_at?: string | null;
};

// Rust: keys.rs — KeyAlgorithm
// "rsa" means traditional PKCS#1 PEM (`-----BEGIN RSA PRIVATE KEY-----`);
// "ed25519" uses the OpenSSH container. The PEM form is no longer a
// compatibility requirement — the transport reads both — it is simply how the
// RSA variant writes its key (see `keys.rs::KeyAlgorithm::Rsa`).
export type KeyAlgorithm = "ed25519" | "rsa";

// Rust: types.rs — ConnectionStatus
export type ConnectionStatus = {
  host: string;
  connected: boolean;
  socket_path?: string | null;
  // K5: liveness/reconnect state from the connection supervisor.
  healthy?: boolean;
  reconnecting?: boolean;
  last_error?: string | null;
  state?: string;
  active_channels?: number;
  reuse_count?: number;
  reused_channels?: number;
  last_use_age_secs?: number | null;
  last_contact_at?: string | null;
  attempt?: ConnectionAttempt | null;
};

export type ConnectionAttempt = {
  id: string;
  host: string;
  address?: string;
  started_at: string;
  phase: string;
  hop: number;
  hop_host: string;
  finished: boolean;
  error?: string | null;
  total_ms: number;
  phases: {host: string; address?: string; hop: number; phase: string; duration_ms: number; error?: string | null}[];
};

// Rust: playbook.rs — Playbook
// tags and risk_override use #[serde(default)].
export type Playbook = {
  name: string;
  description: string;
  steps: string[];
  tags: string[];
  risk_override?: RiskLevel | null;
  advanced_steps?: PlaybookStepDefinition[] | null;
};

export type PlaybookParam = {
  name: string;
  description?: string | null;
  default?: string | null;
  required: boolean;
};

export type PlaybookStepDefinition = {
  command: string;
  description?: string | null;
  params: PlaybookParam[];
  capture_stdout_as?: string | null;
};

// Rust: playbook.rs — PlaybookStepResult
export type PlaybookStepResult = {
  step: number;
  command: string;
  result?: ExecResult | null;
  error?: string | null;
};

// Rust: playbook.rs — PlaybookRunResult
// total_duration_ms is u128 in Rust; safe as JS number for realistic values.
export type PlaybookRunResult = {
  run_id?: string | null;
  playbook: string;
  host: string;
  steps_completed: PlaybookStepResult[];
  success: boolean;
  total_duration_ms: number;
};

// Rust: notify.rs — WebhookConfig
// Default events in Rust: ["approval_required"]. The events field always has a
// value due to #[serde(default = "default_events")] on the Rust side.
export type WebhookConfig = {
  url?: string | null;
  events: string[];
  secret?: string | null;
};

// Rust: notify.rs — WebhookEvent
// Optional fields use #[serde(skip_serializing_if = "Option::is_none")] in Rust,
// so they will be absent from JSON (not null) when not set.
export type WebhookEvent = {
  event: string;
  host: string;
  command: string;
  approval_id?: string | null;
  risk_level?: string | null;
  exit_code?: number | null;
};

// Rust: remote.rs — DaemonInfo
// "localhost" is always the first entry when returned from list_daemons_core().
export type DaemonInfo = {
  alias: string;
  url: string;
  connected: boolean;
};

// Rust: core.rs — TeamConfigExport
// Host profiles with key_path stripped, plus optional raw TOML content.
export type TeamConfigExport = {
  hosts: HostProfile[];
  risk_rules?: string | null;
  playbooks?: string | null;
};

// Rust: core.rs — ImportResult
// Result of importing a team configuration.
export type ImportResult = {
  hosts_added: number;
  hosts_skipped: number;
  hosts_updated: number;
  risk_rules_imported: boolean;
  playbooks_imported: boolean;
};

export type ForwardRuleStats = {
  bytes_tx: number;
  bytes_rx: number;
  connections: number;
  state: "starting" | "active" | "stopped" | "error" | "stopping_error";
  effective_port: number | null;
  connected: boolean;
};

// Rust: types.rs — HighlightRule
// B24: Terminal highlight rule for regex-based output decoration.
export type HighlightRule = {
  keyword: string;
  name: string;
  color: string;
  enabled: boolean;
  is_regex: boolean;
  is_case_sensitive: boolean;
};

// Rust: types.rs — RedactRuleInfo
// A24: A redaction rule as the API surfaces see it — `redaction::RedactRuleConfig`
// plus `is_builtin`. The pattern is the rule's identity, so unlike a highlight
// rule there is no name to carry. `is_builtin` marks the patterns the app ships
// with, so the UI can say more before deleting one.
//
// The on-disk shape has no separate mirror here: nothing in the frontend reads
// `redact_rules.json`, and a second type with the same two fields only gave the
// two an opportunity to drift.
export type RedactRuleInfo = {
  pattern: string;
  replacement: string;
  is_builtin: boolean;
};

// Rust: snippets.rs — Snippet
// description is omitted when the backend value is None.
export type Snippet = {
  name: string;
  command: string;
  description?: string | null;
  favorite?: boolean | null;
  params?: PlaybookParam[] | null;
};

// Rust: container_discovery.rs — ContainerDiscoveryTarget
// Rust: container_discovery.rs — ContainerPlatform
// "docker" | "wslc" | "apple" are local runtimes; "k8s" is the orchestrator.
export type ContainerPlatform = "docker" | "wslc" | "apple" | "k8s";

export type ContainerDiscoveryTarget = {
  id: string;
  platform: ContainerPlatform;
  context: string;
  container_id: string;
  container_name: string;
  image: string;
  status: string;
  exec_args: string[];
  exec_binary: string;
  namespace: string | null;
};

// Rust: container_runtime.rs — ContainerRuntimeInfo
// One entry per runtime the build knows about, whether or not this host has it,
// so the UI can explain an empty container list instead of showing nothing.
export type ContainerRuntimeInfo = {
  runtime: "docker" | "wslc" | "apple";
  display_name: string;
  binary: string | null;
  supported: boolean;
  available: boolean;
  selected: boolean;
  unsupported_reason: string | null;
  /** Is the runtime's background service up? null when it has none or is not installed. */
  service_running?: boolean | null;
  /** Command that starts the service, when it has one. */
  start_command?: string | null;
};
// Rust: container_runtime.rs — ServiceStartOutcome
export type ContainerServiceStart = {
  runtime: string;
  display_name: string;
  /** false when the service was already up, so nothing was spawned. */
  started: boolean;
  start_command: string | null;
};

// Rust: font_list.rs — FontInfo
export type FontInfo = {
  family: string;
  monospaced: boolean;
};

// Rust: shell_list.rs — ShellFamily + ShellInfo
export type ShellFamily = "posix" | "cmd" | "powershell";

export type ShellInfo = {
  name: string;
  path: string;
  family: ShellFamily;
};

// Rust: resident_session.rs — ResidentSessionSummary
// One long-lived local shell from the daemon's registry. A `dead` session's
// shell has exited; it disappears once the daemon reclaims it.
export type ResidentSessionSummary = {
  id: string;
  host: string;
  label: string;
  idle_secs: number;
  dead: boolean;
};

// Rust: ssh_algo.rs — SshAlgoPrefs
// Each field is a comma-delimited, most-preferred-first list. Compression is
// always `none`: the transport is built without its compression feature, so
// `ssh_algo.rs::SUPPORTED_COMPRESSION` is the only accepted value.
export type SshAlgoPrefs = {
  kex: string;
  hostkey: string;
  cipher_cs: string;
  cipher_sc: string;
  mac_cs: string;
  mac_sc: string;
  comp_cs: string;
  comp_sc: string;
};

// Rust: tauri_commands.rs — AlgoPrefsState
export type AlgoPrefsState = {
  prefs: SshAlgoPrefs;
  custom: boolean;
  defaults: SshAlgoPrefs;
};

// Rust: netcatty_import.rs — ImportReport
// What a Netcatty vault import actually did (or would do, when `dryRun`).
// `warnings` carries every dropped field rather than a silent summary, and
// `forwardsNotImported` holds one ready-to-run `forward start` command per rule
// because forwarding rules are runtime state here, not configuration.
export type NetcattyHostDisposition = {
  recordIndex: number;
  sourceId: string;
  sourceLabel: string;
  hostname: string;
  port: number;
  username?: string | null;
  alias: string;
  disposition: "imported" | "updated" | "skipped_existing" | "conflict" | "failed" | "not_selected";
  keyId?: string | null;
  keyPath?: string | null;
  target?: {
    alias: string;
    hostname: string;
    port: number;
    username?: string | null;
    group: string;
    keyPath?: string | null;
    jumpAlias?: string | null;
    proxyId?: string | null;
  };
  jumpAlias?: string | null;
  conflictAlias?: string | null;
  group: string;
  proxyProfileId?: string | null;
  reason: string;
  changes: string[];
};

export type NetcattyImportReport = {
  dryRun: boolean;
  hostsPlanned: number;
  planToken?: string;
  incremental?: boolean;
  hostsDispositions?: NetcattyHostDisposition[];
  hostsUpdated?: string[];
  hostsConflicts?: number[];
  hostsFailed?: number[];
  hostsNotSelected?: number[];
  passphrasesSealed?: number;
  hostsImported: string[];
  hostsSkippedExisting: string[];
  hostsRenamed: [string, string][];
  keysWritten: string[];
  keysSkippedExisting: string[];
  passwordsSealed: number;
  groupsCreated: string[];
  snippetsImported: string[];
  snippetsSkippedExisting: string[];
  jumpHostsLinked: number;
  warnings: string[];
  forwardsNotImported: string[];
};
