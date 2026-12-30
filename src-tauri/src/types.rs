use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum RiskLevel {
    Low,
    Medium,
    High,
    Blocked,
}

impl RiskLevel {
    /// Return whichever of `self` and `other` represents the higher severity.
    pub fn max_severity(self, other: RiskLevel) -> RiskLevel {
        fn rank(r: RiskLevel) -> u8 {
            match r {
                RiskLevel::Low => 0,
                RiskLevel::Medium => 1,
                RiskLevel::High => 2,
                RiskLevel::Blocked => 3,
            }
        }
        if rank(self) >= rank(other) {
            self
        } else {
            other
        }
    }
}

impl std::fmt::Display for RiskLevel {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            RiskLevel::Low => write!(f, "low"),
            RiskLevel::Medium => write!(f, "medium"),
            RiskLevel::High => write!(f, "high"),
            RiskLevel::Blocked => write!(f, "blocked"),
        }
    }
}

/// Reserved for the future credential store. Legacy JSON paths must refuse
/// writes until they can commit a credential and its reference together.
#[derive(Clone, PartialEq, Eq)]
pub struct SuPassword {
    _value: String,
}

impl std::fmt::Debug for SuPassword {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("SuPassword([redacted])")
    }
}

const SU_PASSWORD_UNAVAILABLE: &str = "su_password is unavailable on this host profile interface";

fn refuse_su_password_input<'de, D: serde::Deserializer<'de>>(
    _: D,
) -> Result<Option<SuPassword>, D::Error> {
    Err(serde::de::Error::custom(SU_PASSWORD_UNAVAILABLE))
}

fn refuse_su_password_serialization<S: serde::Serializer>(
    _: &Option<SuPassword>,
    _: S,
) -> Result<S::Ok, S::Error> {
    Err(serde::ser::Error::custom(SU_PASSWORD_UNAVAILABLE))
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct HostProfile {
    pub name: String,
    pub host: String,
    pub user: Option<String>,
    pub port: Option<u16>,
    pub key_path: Option<String>,
    /// Optional SSH password for password-based hosts.
    ///
    /// Stored in local config when provided. Prefer key-based auth for shared
    /// or production usage.
    #[serde(default)]
    pub password: Option<String>,
    /// Optional su target-account credential. Never used for SSH or sudo.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        serialize_with = "refuse_su_password_serialization",
        deserialize_with = "refuse_su_password_input"
    )]
    pub su_password: Option<SuPassword>,
    /// Another host profile alias to use as a ProxyJump (-J) bastion.
    #[serde(default)]
    pub jump_host: Option<String>,
    /// Optional proxy profile id used for the SSH TCP connection.
    #[serde(default)]
    pub proxy_id: Option<String>,
    /// Override risk level for all commands on this host (e.g. "low" to skip confirmations).
    #[serde(default)]
    pub risk_override: Option<RiskLevel>,
    /// Tags for grouping hosts (e.g. ["production", "web"])
    #[serde(default)]
    pub tags: Vec<String>,
    /// UI grouping bucket for host organization.
    #[serde(default = "default_host_group")]
    pub group: String,
    /// Environment label for grouping hosts (e.g. "prod", "staging").
    #[serde(default)]
    pub env: Option<String>,
    /// Role label for grouping hosts (e.g. "web", "db").
    #[serde(default)]
    pub role: Option<String>,
    /// Owner label for grouping hosts by team or person.
    #[serde(default)]
    pub owner: Option<String>,
    /// Optional command to execute on the remote shell immediately after
    /// connect (e.g. `cd /app && source env.sh`). Mirrors OpenSSH's
    /// `RemoteCommand` / rssh's `init_command`.
    #[serde(default)]
    pub init_command: Option<String>,
    /// Passphrase for an encrypted SSH private key. The persistence boundary
    /// replaces this value with an encrypted-secret reference in `hosts.json`;
    /// the plaintext lives only in the unlocked secrets store and memory cache.
    #[serde(default)]
    pub passphrase: Option<String>,
    /// `false` marks the host human-only: operations from AI/automation
    /// sources (MCP, daemon, custom `AGENT2SSH_SOURCE` labels) are refused by
    /// the authorization layer. See `execution_control::HUMAN_SOURCES`.
    #[serde(default = "default_ai_allowed")]
    pub ai_allowed: bool,
}

fn default_ai_allowed() -> bool {
    true
}

impl HostProfile {
    /// Remove credentials before returning a host profile across CLI, MCP,
    /// HTTP, or desktop IPC boundaries.
    pub fn redacted_for_transport(mut self) -> Self {
        self.password = None;
        self.su_password = None;
        self.passphrase = None;
        self
    }
}

pub fn default_host_group() -> String {
    "default".into()
}

#[cfg(test)]
mod host_profile_tests {
    use super::*;

    #[test]
    fn transport_redaction_removes_all_credentials() {
        let profile = HostProfile {
            name: "prod".into(),
            host: "example.internal".into(),
            password: Some("password-secret".into()),
            passphrase: Some("key-secret".into()),
            ..HostProfile::default()
        };

        let su_marker = "AUTH01-SYNTHETIC-MARKER";
        let profile = HostProfile {
            su_password: Some(SuPassword {
                _value: su_marker.into(),
            }),
            ..profile
        };
        assert!(!format!("{profile:?}").contains(su_marker));
        let error = serde_json::to_string(&profile).unwrap_err().to_string();
        assert_eq!(error, SU_PASSWORD_UNAVAILABLE);

        let redacted = profile.redacted_for_transport();
        assert_eq!(redacted.name, "prod");
        assert!(redacted.password.is_none());
        assert!(redacted.passphrase.is_none());
        assert!(redacted.su_password.is_none());
        let json = serde_json::to_value(redacted).unwrap();
        assert!(!json.as_object().unwrap().contains_key("su_password"));
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HostGroup {
    pub id: String,
    pub name: String,
    /// Hex color for UI badge/label (e.g. "#4A6CF7"). Defaults to a neutral
    /// blue when unset.
    #[serde(default = "default_group_color")]
    pub color: String,
    /// Manual sort order (ascending). Groups with the same sort_order fall
    /// back to alphabetical name ordering.
    #[serde(default)]
    pub sort_order: i32,
}

/// Default color for groups that don't specify one.
pub fn default_group_color() -> String {
    "#4A6CF7".into()
}

pub fn default_host_groups() -> Vec<HostGroup> {
    vec![HostGroup {
        id: default_host_group(),
        name: "Default".into(),
        color: default_group_color(),
        sort_order: 0,
    }]
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ProxyProtocol {
    Http,
    Socks5,
}

impl std::fmt::Display for ProxyProtocol {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ProxyProtocol::Http => write!(f, "http"),
            ProxyProtocol::Socks5 => write!(f, "socks5"),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProxyProfile {
    pub id: String,
    pub name: String,
    pub protocol: ProxyProtocol,
    pub host: String,
    pub port: u16,
    #[serde(default)]
    pub username: Option<String>,
    #[serde(default)]
    pub password: Option<String>,
}

impl ProxyProfile {
    /// Trim the free-text fields in place.
    ///
    /// Two callers need exactly this and used to carry byte-identical copies:
    /// `core::normalize_proxy`, which validates a single proxy the user
    /// submitted and reports the first missing field, and
    /// `store::normalize_config`, which repairs a loaded `hosts.json` and drops
    /// entries that fail the same required-field checks. Only the cleaning is
    /// shared — erroring versus dropping stays a per-surface policy.
    pub fn trim_fields(&mut self) {
        self.id = self.id.trim().to_string();
        self.name = self.name.trim().to_string();
        self.host = self.host.trim().to_string();
        self.username = self
            .username
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(ToOwned::to_owned);
        self.password = self
            .password
            .as_deref()
            .filter(|value| !value.is_empty())
            .map(ToOwned::to_owned);
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct HostFilter {
    pub env: Option<String>,
    pub role: Option<String>,
    pub owner: Option<String>,
    pub tag: Option<String>,
}
/// Which kind of target a command ran on.
///
/// Derived from the audited `host` rather than stored beside it. The mapping is
/// this one function, so a stored copy could only ever disagree with the host it
/// came from — and entries written before the local target existed still
/// classify correctly, because everything that is not the reserved id below was
/// an SSH host.
///
/// A future target that is *not* recoverable from the host string must not be
/// folded in here: it needs a field of its own, because no amount of
/// host-string inspection can find it. (A container is recoverable — its id
/// rides in `local:<runtime>:<container-id>` — so it classifies as `Local`.)
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ExecTarget {
    /// A configured host alias, reached over SSH.
    Ssh,
    /// This machine. See `local_exec`.
    Local,
}

impl ExecTarget {
    /// Stable id: what appears in output and in prose.
    pub const fn id(self) -> &'static str {
        match self {
            Self::Ssh => "ssh",
            Self::Local => "local",
        }
    }

    /// Classify an audited host.
    ///
    /// Case-sensitive on purpose, like [`is_local_host`]: the local entry point
    /// requires the id to match exactly, so an alias spelled `Local` is an
    /// ordinary SSH host rather than a local exec.
    pub fn from_host(host: &str) -> Self {
        if is_local_host(host) {
            Self::Local
        } else {
            Self::Ssh
        }
    }
}

impl std::fmt::Display for ExecTarget {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.id())
    }
}

/// The reserved host id naming the local exec target.
///
/// Enforced, not conventional: `exec_local_core` refuses any other host, and
/// that check is what stops an SSH profile's `risk_override` and tags from being
/// applied to a command that then runs on this machine. Never resolved against
/// the configured hosts, so it cannot collide with a real profile.
pub const LOCAL_TARGET_ID: &str = "local";

/// Prefix that names a local *terminal environment*, e.g. `local:pwsh`,
/// `local:gitbash`, `local:vs`, a WSL distribution (`local:wsl:<distro>`), or
/// a container (`local:<runtime>:<container-id>`, e.g. `local:docker:abc123`).
///
/// The environment is part of the host id rather than a separate request field
/// so that everything already keyed on `host` — the token scope's allowed-hosts
/// list, the approval policy's host patterns, the audit log — can name a local
/// environment without any of them learning a new concept. A container id in
/// the host string is what makes a container target recoverable from the wire
/// form, which is why containers never needed a third `ExecTarget` variant.
pub const LOCAL_ENV_PREFIX: &str = "local:";

/// Whether `host` names the local target, either plainly (`local`) or as a named
/// environment (`local:<id>`).
///
/// Case-sensitive deliberately: the local entry point requires this exact
/// spelling, so an SSH alias named `Local:vs` is a host and must be reported as
/// one. An empty environment (`local:`) is not local either — it names nothing.
pub fn is_local_host(host: &str) -> bool {
    host == LOCAL_TARGET_ID
        || host
            .strip_prefix(LOCAL_ENV_PREFIX)
            .is_some_and(|environment| !environment.is_empty())
}

#[cfg(test)]
mod exec_target_tests {
    use super::*;

    #[test]
    fn the_reserved_id_classifies_as_local() {
        assert_eq!(ExecTarget::from_host(LOCAL_TARGET_ID), ExecTarget::Local);
    }

    #[test]
    fn every_other_host_is_an_ssh_target() {
        assert_eq!(ExecTarget::from_host("prod-db"), ExecTarget::Ssh);
        assert_eq!(ExecTarget::from_host("localhost"), ExecTarget::Ssh);
        assert_eq!(ExecTarget::from_host(""), ExecTarget::Ssh);
    }

    #[test]
    fn a_named_environment_is_still_the_local_target() {
        assert!(is_local_host("local:pwsh"));
        assert!(is_local_host("local:vs"));
        assert_eq!(ExecTarget::from_host("local:gitbash"), ExecTarget::Local);
        assert_eq!(ExecTarget::from_host("local:cmd"), ExecTarget::Local);
    }

    #[test]
    fn a_bare_prefix_or_a_wrong_case_names_nothing_local() {
        // `local:` names no environment, and an alias spelled `Local:vs` is an
        // SSH host — the entry point demands the exact spelling, so reporting it
        // as local would be a lie about where the command ran.
        assert!(!is_local_host("local:"));
        assert!(!is_local_host("Local:vs"));
        assert!(!is_local_host("LOCAL:VS"));
        assert_eq!(ExecTarget::from_host("local:"), ExecTarget::Ssh);
        assert_eq!(ExecTarget::from_host("Local:vs"), ExecTarget::Ssh);
    }

    #[test]
    fn classification_is_case_sensitive_because_enforcement_is() {
        // `exec_local_core` demands an exact match, so an alias spelled `Local`
        // is a host — and has to be reported as one.
        assert_eq!(ExecTarget::from_host("Local"), ExecTarget::Ssh);
        assert_eq!(ExecTarget::from_host("LOCAL"), ExecTarget::Ssh);
    }

    #[test]
    fn ids_match_their_variants() {
        assert_eq!(ExecTarget::Ssh.to_string(), "ssh");
        assert_eq!(ExecTarget::Local.to_string(), "local");
        assert_eq!(ExecTarget::Local.id(), LOCAL_TARGET_ID);
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecRequest {
    pub host: String,
    pub command: String,
    /// Required for High-risk commands; ignored for Low/Medium; Blocked always fails.
    #[serde(default)]
    pub force: bool,
    /// Stop waiting for the remote command after this many seconds (default 60).
    ///
    /// The exec is bounded by this deadline and the timed-out attempt is
    /// recorded in the audit log with no exit code. The client then closes the
    /// SSH channel and drops the connection so the local worker (and its
    /// blocking task) is released. Measured against OpenSSH 9.7, that does
    /// **not** terminate the remote command: a pty-less exec channel's process
    /// group is only cleaned up on the pty path. Wrap long-running commands in
    /// `timeout(1)` on the remote side when the stop has to be guaranteed.
    #[serde(default)]
    pub timeout_secs: Option<u64>,
    /// Data to pipe into the remote command's stdin. The pipe is closed after writing.
    #[serde(default)]
    pub stdin: Option<String>,
    /// Truncate stdout and stderr to this many bytes each (default 4 MiB).
    /// Truncation keeps the head and the tail of a stream and records the
    /// dropped middle in `ExecResult::dropped_bytes`.
    #[serde(default)]
    pub max_output_bytes: Option<usize>,
    /// Optional reason/note for this operation (for audit trail).
    #[serde(default)]
    pub reason: Option<String>,
    /// Optional change/ticket ID for this operation (for audit trail).
    #[serde(default)]
    pub change_id: Option<String>,
    /// Optional side-effect description declared by the caller (G6), e.g.
    /// "triggers a Full GC, 100-300ms business pause". Surfaced on the
    /// approval card and recorded in the audit trail.
    #[serde(default)]
    pub side_effect: Option<String>,
    /// Source that initiated the operation, such as cli, mcp, daemon, or desktop.
    #[serde(default)]
    pub source: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecMultiResult {
    pub host: String,
    pub result: Option<ExecResult>,
    pub error: Option<String>,
    /// Typed evidence for a failed SSH execution, when available.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_details: Option<serde_json::Value>,
}

/// Strategy for batch multi-host execution
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BatchStrategy {
    /// Maximum number of concurrent hosts (0 = unlimited)
    #[serde(default)]
    pub concurrency: Option<usize>,
    /// Stop after this many failures (0 = never stop)
    #[serde(default)]
    pub max_failures: Option<usize>,
    /// Execute in batches of this size, waiting for each batch to complete
    #[serde(default)]
    pub batch_size: Option<usize>,
    /// Pause between batches (seconds)
    #[serde(default)]
    pub pause_between_batches_secs: Option<u64>,
}

/// Aggregated result of a batched multi-host execution
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecMultiBatchResult {
    pub results: Vec<ExecMultiResult>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub groups: Vec<ExecMultiGroup>,
    pub total_hosts: usize,
    pub successful: usize,
    pub failed: usize,
    pub skipped: usize,
    pub stopped_early: bool,
    pub batches_executed: usize,
    pub total_duration_ms: u128,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecMultiGroup {
    pub exit_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    /// Restore each member's stdout/stderr from the shared streams.
    pub members: Vec<ExecMultiResult>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct AuditFilter {
    pub host: Option<String>,
    pub risk_level: Option<RiskLevel>,
    pub exit_code: Option<i32>,
    /// ISO-8601 lower bound (inclusive)
    pub since: Option<String>,
    /// ISO-8601 upper bound (inclusive)
    pub until: Option<String>,
    #[serde(default = "default_audit_limit")]
    pub limit: usize,
    /// Full-text search across command, host, and other text fields.
    #[serde(default)]
    pub search: Option<String>,
    /// Command pattern (glob-style: *, ?)
    #[serde(default)]
    pub command_pattern: Option<String>,
    /// Host group: filter by env label
    #[serde(default)]
    pub host_env: Option<String>,
    /// Host group: filter by role label
    #[serde(default)]
    pub host_role: Option<String>,
    /// Host group: filter by owner label
    #[serde(default)]
    pub host_owner: Option<String>,
    /// Only entries with this authorization verdict.
    #[serde(default)]
    pub decision: Option<AuditDecision>,
    /// Only entries from this requesting client (exact, case-insensitive match
    /// on `source`).
    #[serde(default)]
    pub agent: Option<String>,
    /// Internal daemon authorization boundary. This is not part of the wire
    /// filter; the daemon fills it before reading so scope filtering happens
    /// before the result limit is applied.
    #[serde(skip)]
    pub host_scope: Option<Vec<String>>,
}

fn default_audit_limit() -> usize {
    20
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PingResult {
    pub host: String,
    pub reachable: bool,
    pub latency_ms: Option<u64>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecResult {
    pub host: String,
    pub command: String,
    pub exit_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    pub duration_ms: u128,
    pub risk_level: RiskLevel,
    /// True when output was cut short by max_output_bytes.
    #[serde(default)]
    pub truncated: bool,
    /// Number of output bytes dropped by truncation. Truncation keeps the
    /// head and tail of the output (so trailing error stacks survive) and
    /// drops the middle; this records exactly how much was dropped.
    #[serde(default)]
    pub dropped_bytes: usize,
    /// Side-effect description declared by the caller (G6), carried into the
    /// audit trail so operators can see the declared impact of a command.
    #[serde(default)]
    pub side_effect: Option<String>,
    /// True when `risk_level` is a bash verdict about a command the target
    /// interprets in another language, so it may under- or over-state the real
    /// risk.
    ///
    /// Set only for local targets whose interpreter is cmd.exe or PowerShell
    /// (see `local_exec::EnvironmentPlan::risk_is_classifiable`). It is a *flag*
    /// rather than a fifth `RiskLevel` on purpose: every comparison in the
    /// authorization layer, the anomaly detector and the audit queries is an
    /// equality against one of the four levels, and a new variant would silently
    /// fall through all of them.
    ///
    /// Skipped when false, so an SSH exec result — which is classified in the
    /// language it runs in — is byte-identical to what it was before this field
    /// existed.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub risk_unclassified: bool,
}

impl ExecResult {
    /// Which kind of target produced this result. Derived from `host`, which the
    /// local entry point pins to the reserved id.
    pub fn target(&self) -> ExecTarget {
        ExecTarget::from_host(&self.host)
    }
}

/// A remote execution failure with evidence about whether dispatch happened
/// and whether the server confirmed the process exited.
#[derive(Debug, Clone, Serialize)]
pub struct ExecFailure {
    pub host: String,
    pub command: String,
    pub reason: String,
    pub dispatched: bool,
    pub outcome_unknown: bool,
    pub cancelled: bool,
    pub shutdown: bool,
    pub output_complete: bool,
    pub process_stopped: bool,
    pub exit_code: Option<i32>,
    pub exit_signal: Option<String>,
    pub stdout: String,
    pub stderr: String,
    pub truncated: bool,
    pub dropped_bytes: usize,
    pub duration_ms: u128,
}

impl ExecFailure {
    pub fn code(&self) -> &'static str {
        if self.outcome_unknown {
            "remote_outcome_unknown"
        } else if self.cancelled {
            "exec_cancelled"
        } else if self.exit_signal.is_some() {
            "remote_exit_signal"
        } else {
            match crate::error_codes::code_for_message(&self.reason) {
                "tool_error" if !self.dispatched => "ssh_dispatch_failed",
                code => code,
            }
        }
    }
}
impl std::fmt::Display for ExecFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.outcome_unknown {
            write!(f, "remote command outcome unknown: {}", self.reason)
        } else {
            f.write_str(&self.reason)
        }
    }
}
impl std::error::Error for ExecFailure {}

/// A command that outlived its deadline, with whatever it printed before then.
///
/// This is the error `exec_ssh_core` and `exec_local_core` return on a timeout.
/// Its `Display` is the sentence those functions always returned, so a surface
/// that only prints the error is unchanged; a surface that wants the partial
/// output — the MCP server and the daemon's exec routes — downcasts to this
/// type instead of parsing the message.
///
/// It stays an error rather than becoming an `ExecResult` with no exit code on
/// purpose: playbooks, batch strategies and the audit trail all read `Ok` as
/// "the command finished", and a timed-out command did not.
#[derive(Debug, Clone)]
pub struct ExecTimedOut {
    pub host: String,
    pub command: String,
    pub timeout_secs: u64,
    /// Output captured before the deadline, bounded like any other capture.
    pub stdout: String,
    pub stderr: String,
    pub truncated: bool,
    pub dropped_bytes: usize,
    /// False for an SSH target, where closing the channel does not stop the
    /// remote process (see [`ExecRequest::timeout_secs`]); true for a local
    /// target, whose process tree is reaped before the error is returned.
    pub process_stopped: bool,
}

impl std::fmt::Display for ExecTimedOut {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let target = if self.process_stopped { "local" } else { "SSH" };
        write!(
            f,
            "{target} command timed out after {}s: '{}'",
            self.timeout_secs, self.command
        )
    }
}

impl std::error::Error for ExecTimedOut {}

#[cfg(test)]
impl AuditEntry {
    /// An audit entry with every optional field empty and a fresh id/timestamp.
    ///
    /// Tests build entries by overriding only the fields they assert on:
    ///
    /// ```ignore
    /// AuditEntry {
    ///     host: "db-1".into(),
    ///     command: "pg_dump mydb".into(),
    ///     risk_level: RiskLevel::Low,
    ///     ..AuditEntry::test_fixture()
    /// }
    /// ```
    ///
    /// The alternative — spelling out all thirteen fields at each site — is
    /// how the last four fields (`side_effect`, `source`, `action`, `outcome`)
    /// each ended up requiring an edit in every test literal.
    pub(crate) fn test_fixture() -> Self {
        Self {
            id: Uuid::new_v4(),
            ts: Utc::now(),
            host: String::new(),
            command: String::new(),
            exit_code: None,
            duration_ms: 0,
            risk_level: RiskLevel::Low,
            reason: None,
            change_id: None,
            side_effect: None,
            source: None,
            action: None,
            outcome: None,
            decision: None,
            decided_by: None,
            original_command: None,
            risk_unclassified: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditEntry {
    pub id: Uuid,
    pub ts: DateTime<Utc>,
    pub host: String,
    pub command: String,
    pub exit_code: Option<i32>,
    pub duration_ms: u128,
    #[serde(default = "default_risk")]
    pub risk_level: RiskLevel,
    /// Optional reason/note for the operation
    #[serde(default)]
    pub reason: Option<String>,
    /// Optional change/ticket ID
    #[serde(default)]
    pub change_id: Option<String>,
    /// Optional side-effect description declared by the caller (G6).
    #[serde(default)]
    pub side_effect: Option<String>,
    /// Source that initiated the operation, such as cli, mcp, daemon, or desktop.
    #[serde(default)]
    pub source: Option<String>,
    /// Finding 16: The action category — what kind of operation was performed
    /// (e.g. "exec", "sftp_upload", "sftp_download", "sftp_mkdir", "sftp_rename",
    /// "sftp_remove", "forward_add", "forward_remove", "config_update").
    #[serde(default)]
    pub action: Option<String>,
    /// Finding 16: The outcome of the operation — "success", "blocked", "error",
    /// or "timeout". Derived from exit_code and risk_level.
    #[serde(default)]
    pub outcome: Option<String>,
    /// How the authorization layer resolved this operation. `None` for entries
    /// written before decisions were recorded, and for entries that never ran
    /// (control-plane failures that are not an authorization verdict).
    #[serde(default)]
    pub decision: Option<AuditDecision>,
    /// Who made the call: `human` (an approver), `rule` (risk/approval policy
    /// let it through or blocked it with no human involved) or `timeout`.
    #[serde(default)]
    pub decided_by: Option<String>,
    /// The command as requested, when an approver ran a rewritten one instead.
    /// `command` then holds what actually ran.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original_command: Option<String>,
    /// True when `risk_level` was produced by the bash classifier for a command
    /// the target ran in another language, so it is not a trustworthy verdict.
    ///
    /// Carried onto the audit trail because that is where the verdict is *read*:
    /// a reviewer filtering for "high risk" is looking at these rows, and a
    /// PowerShell `Remove-Item -Recurse -Force` recorded as `low` without this
    /// flag would read as a considered judgement rather than an absence of one.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub risk_unclassified: bool,
}

/// Authorization verdict recorded on an [`AuditEntry`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AuditDecision {
    /// A human approved the command in the approval queue, as requested.
    Approved,
    /// A human approved a *different* command than the one requested.
    ///
    /// Kept separate from `Approved` because the two say different things about
    /// the reviewer. `original_command` already records what was asked for, but
    /// with `Approved` beside it the entry reads as "a person approved this", and
    /// what happened is that a person substituted it. The check that allowed the
    /// substitution compares risk *levels*, so an edit can change what the command
    /// does without changing how it ranks — which makes the distinction the part
    /// worth recording, not the flags.
    ApprovedRewritten,
    /// A human rejected the command in the approval queue.
    Rejected,
    /// The approval request expired with no answer.
    TimedOut,
    /// No approval was required, so the command ran on policy alone.
    AutoAllowed,
    /// Refused by the built-in or user risk rules; never reaches an approver.
    Blocked,
}

impl AuditEntry {
    /// Which kind of target this entry was recorded against. Derived from `host`
    /// rather than stored, so entries written before the local target existed
    /// still classify correctly.
    pub fn target(&self) -> ExecTarget {
        ExecTarget::from_host(&self.host)
    }
}

fn default_risk() -> RiskLevel {
    RiskLevel::Low
}

pub fn source_from_env(default_source: &str) -> String {
    std::env::var("AGENT2SSH_SOURCE")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| default_source.to_string())
}

/// Determine the source identifier using the active transport.
/// Uses `Host::transport_name()` as the default, which reflects the
/// actual binary context (daemon → "daemon", Tauri → "desktop", CLI → "cli")
/// rather than a hardcoded string. Can still be overridden via
/// `AGENT2SSH_SOURCE` env var.
pub fn source_from_transport() -> String {
    let host = crate::app_state::host();
    source_from_env(host.transport_name())
}

/// Reconciliation provenance; written atomically with the host configuration.
/// Digests identify source content and the last applied managed fields.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct NetcattyOrigin {
    pub alias: String,
    pub source_digest: String,
    pub metadata_digest: String,
    pub credential_digest: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct AppConfig {
    /// Schema version of the persisted `hosts.json`. Absent in legacy files
    /// (defaults to 0); `migrate_config` upgrades older configs forward and the
    /// save path stamps the current version. Kept first so it is visible at the
    /// top of the file.
    #[serde(default)]
    pub schema_version: u32,
    /// Generation of `secrets.enc` that the credential references in this file
    /// were written against. A value *ahead* of the store means the credential
    /// file was rolled back or removed while `hosts.json` kept its references;
    /// the save path refuses to persist that state and the load path keeps the
    /// markers instead of resolving them to `None`. Absent in legacy files.
    /// See `store_commit` for the cross-file commit protocol.
    #[serde(default)]
    pub secrets_generation: u64,
    #[serde(default = "default_host_groups")]
    pub groups: Vec<HostGroup>,
    #[serde(default)]
    pub proxies: Vec<ProxyProfile>,
    #[serde(default)]
    pub hosts: Vec<HostProfile>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub netcatty_origins: std::collections::BTreeMap<String, NetcattyOrigin>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpUploadRequest {
    pub host: String,
    pub local_path: String,
    pub remote_path: String,
    /// K6: resume an interrupted upload by appending from the remote file's
    /// current length instead of re-sending from byte 0.
    #[serde(default)]
    pub resume: bool,
    /// K6: opaque id so a caller can cancel this in-flight transfer via
    /// `sftp_cancel`. Optional; uncancellable when absent.
    #[serde(default)]
    pub transfer_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpDownloadRequest {
    pub host: String,
    pub remote_path: String,
    pub local_path: String,
    /// K6: resume an interrupted download by appending from the local file's
    /// current length instead of re-fetching from byte 0.
    #[serde(default)]
    pub resume: bool,
    /// K6: opaque id so a caller can cancel this in-flight transfer via
    /// `sftp_cancel`.
    #[serde(default)]
    pub transfer_id: Option<String>,
    /// G8: hard cap on the remote file size in MiB (default 100). Files larger
    /// than this are rejected with guidance to use `scp`/`rsync`/`sz` instead
    /// of SFTP — a single SSH channel is not the right transport for GB-scale
    /// artifacts, and an agent silently pulling them is hostile.
    #[serde(default)]
    pub max_mb: Option<u64>,
}

/// A file-operation failure with the paths and server status intact. SFTP v3
/// uses status 4 for several distinct failures; keep that generic status rather
/// than guessing an errno from the operation or English text.
#[derive(Debug, Clone, Serialize)]
pub struct SftpOperationError {
    pub operation: String,
    pub path: String,
    pub target_path: Option<String>,
    pub status_code: Option<u32>,
    pub reason: String,
}
impl SftpOperationError {
    pub fn code(&self) -> &'static str {
        match self.status_code {
            Some(2) => "sftp_not_found",
            Some(3) => "sftp_permission_denied",
            Some(4) => "sftp_failure",
            Some(5) => "sftp_bad_message",
            Some(6 | 7) => "sftp_connection_lost",
            Some(8) => "sftp_unsupported",
            _ if self.reason.starts_with("remote path is not a directory:") => "sftp_not_directory",
            _ if self.reason.contains("remote file content conflict:")
                || self
                    .reason
                    .contains("remote file creation or replacement conflict:")
                || self
                    .reason
                    .contains("remote file permissions changed before replacement")
                || self
                    .reason
                    .contains("remote file metadata changed before reading:") =>
            {
                "sftp_conflict"
            }
            None if self.reason.starts_with("SFTP channel disconnected") => "sftp_connection_lost",
            _ => match crate::error_codes::code_for_message(&self.reason) {
                "tool_error" => "sftp_failed",
                code => code,
            },
        }
    }
}
impl std::fmt::Display for SftpOperationError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "SFTP {} '{}'", self.operation, self.path)?;
        if let Some(target) = &self.target_path {
            write!(f, " -> '{target}'")?;
        }
        write!(f, ": {}", self.reason)
    }
}
impl std::error::Error for SftpOperationError {}

/// Rich SFTP metadata uses raw attributes and remote names. On SFTP v3 textual
/// owner/group names are unavailable; numeric identifiers remain optional.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpFileMetadata {
    pub name: String,
    pub path: String,
    pub file_type: String,
    pub size: Option<u64>,
    pub mode: Option<u32>,
    pub permissions: String,
    pub uid: Option<u32>,
    pub gid: Option<u32>,
    pub owner: Option<String>,
    pub group: Option<String>,
    pub modified_unix: Option<u64>,
    pub modified_at: Option<String>,
    pub link_target: Option<String>,
    pub link_target_type: Option<String>,
    pub link_dangling: Option<bool>,
    pub link_error: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpMetadataRequest {
    pub host: String,
    pub path: String,
    #[serde(default)]
    pub offset: usize,
    #[serde(default)]
    pub limit: Option<usize>,
    #[serde(default)]
    pub timeout_secs: Option<u64>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpListPage {
    pub path: String,
    pub offset: usize,
    pub next_offset: usize,
    pub total: usize,
    pub truncated: bool,
    pub entries: Vec<SftpFileMetadata>,
}

/// Direct file content operations share a bounded byte-oriented wire format.
/// Base64 preserves arbitrary bytes and UTF-8 sequences split across pages.
pub const SFTP_CONTENT_MAX_BYTES: usize = 5 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpReadRequest {
    pub host: String,
    pub path: String,
    #[serde(default)]
    pub offset: u64,
    #[serde(default)]
    pub max_bytes: Option<usize>,
    #[serde(default)]
    pub timeout_secs: Option<u64>,
    /// Optional byte-tail or one-based line selection. Exclusive with offset.
    #[serde(default)]
    pub tail_bytes: Option<u64>,
    #[serde(default)]
    pub tail_lines: Option<usize>,
    #[serde(default)]
    pub start_line: Option<u64>,
    #[serde(default)]
    pub line_count: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpReadResult {
    pub path: String,
    pub offset: u64,
    pub next_offset: u64,
    pub truncated: bool,
    pub size: Option<u64>,
    pub modified_unix: Option<u64>,
    pub content_base64: String,
    pub encoding: String,
    /// Whether this page is valid UTF-8 and contains no NUL bytes. A split
    /// UTF-8 sequence can make an individual page non-text.
    pub utf8_text: bool,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpWriteRequest {
    pub host: String,
    pub path: String,
    pub content_base64: String,
    /// Omit to create exclusively. Supply the SHA-256 of the complete prior
    /// content to replace an existing regular file, preserving its mode.
    #[serde(default)]
    pub expected_sha256: Option<String>,
    #[serde(default)]
    pub timeout_secs: Option<u64>,
    /// Append atomically to the expected existing content.
    #[serde(default)]
    pub append: bool,
    #[serde(default)]
    pub verify: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpWriteResult {
    pub path: String,
    pub size: u64,
    pub sha256: String,
    pub replaced: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verified: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verification_error: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SftpFileAction {
    Home,
    Resolve,
    Chmod,
    Readlink,
    Copy,
    Checksum,
    Fingerprint,
    Search,
}

impl SftpFileAction {
    pub fn name(&self) -> &'static str {
        match self {
            Self::Home => "home",
            Self::Resolve => "resolve",
            Self::Chmod => "chmod",
            Self::Readlink => "readlink",
            Self::Copy => "copy",
            Self::Checksum => "checksum",
            Self::Fingerprint => "fingerprint",
            Self::Search => "search",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpFileRequest {
    pub host: String,
    pub action: SftpFileAction,
    #[serde(default = "default_sftp_path")]
    pub path: String,
    pub target_path: Option<String>,
    pub mode: Option<u32>,
    pub pattern: Option<String>,
    pub limit: Option<usize>,
    pub timeout_secs: Option<u64>,
}

fn default_sftp_path() -> String {
    ".".into()
}

impl SftpFileRequest {
    pub fn command(&self) -> String {
        match self.action {
            SftpFileAction::Fingerprint => format!("sftp read {}", self.path),
            SftpFileAction::Copy => format!(
                "sftp copy {} -> {}",
                self.path,
                self.target_path.as_deref().unwrap_or("")
            ),
            SftpFileAction::Chmod => {
                format!("sftp chmod {} {:o}", self.path, self.mode.unwrap_or(0))
            }
            _ => format!("sftp {} {}", self.action.name(), self.path),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpExchangeRequest {
    pub source_host: String,
    pub source_path: String,
    pub destination_host: String,
    pub destination_path: String,
    /// K6: opaque id so a caller can cancel this in-flight exchange via
    /// `sftp_cancel`. The download and upload phases run sequentially, so both
    /// register under this id (one at a time); cancelling aborts whichever
    /// phase is currently copying.
    #[serde(default)]
    pub transfer_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpResult {
    pub host: String,
    pub local_path: String,
    pub remote_path: String,
    pub direction: SftpDirection,
    pub duration_ms: u128,
    /// Number of bytes transferred, so callers (e.g. the desktop transfer
    /// progress bar) can report data volume, not just file count. (J5)
    #[serde(default)]
    pub bytes: u64,
}

/// One node in a recursive directory walk (J4), relative to the walked root.
/// Parents always precede their children so a consumer can `mkdir` in order.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WalkEntry {
    /// Path relative to the walk root, joined with `/` (POSIX-style) on both
    /// local and remote so the same relative layout can be recreated on the
    /// other side.
    pub rel_path: String,
    pub is_dir: bool,
    pub size: u64,
}

/// A directory entry for structured SFTP consumers. Names are never parsed
/// from an ls-like display line, which cannot represent every legal filename.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SftpDirEntry {
    pub name: String,
    pub is_dir: bool,
    pub size: Option<u64>,
    pub modified_unix: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpExchangeResult {
    pub downloaded: SftpResult,
    pub uploaded: SftpResult,
    pub local_path: String,
    pub duration_ms: u128,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SftpDirection {
    Upload,
    Download,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ForwardDirection {
    Local,
    Remote,
}

impl std::fmt::Display for ForwardDirection {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ForwardDirection::Local => write!(f, "local"),
            ForwardDirection::Remote => write!(f, "remote"),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ForwardRule {
    pub id: uuid::Uuid,
    pub host: String,
    pub direction: ForwardDirection,
    pub bind_port: u16,
    pub target_host: String,
    pub target_port: u16,
    /// Human-readable label for the forward rule (e.g. "DB Tunnel").
    #[serde(default)]
    pub name: Option<String>,
    /// Optional group id for organizing forwards (mirrors host groups).
    #[serde(default)]
    pub group_id: Option<String>,
    /// Q2: Jump host override used when the forward was created via `--via`.
    /// Stored so `forward_start_core` can re-establish the same jump path
    /// when restarting a stopped rule. `None` means the host profile's own
    /// `jump_host` field (if any) is used.
    #[serde(default)]
    pub via: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ConnectionStatus {
    pub host: String,
    /// Short-lived daemon reuse is separate from a user-held connection.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_reuse: Option<AutoReuseStatus>,
    pub connected: bool,
    pub socket_path: Option<String>,
    /// True when the last keepalive probe succeeded (K5). Distinct from
    /// `connected`: a retained connection can be present-but-stale (TCP dropped)
    /// while the supervisor works to re-establish it.
    #[serde(default)]
    pub healthy: bool,
    /// True while the supervisor is actively trying to re-establish a dropped
    /// connection (K5).
    #[serde(default)]
    pub reconnecting: bool,
    /// Last keepalive/reconnect error, surfaced so the UI can explain an
    /// unhealthy connection (K5).
    #[serde(default)]
    pub last_error: Option<String>,
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub active_channels: usize,
    #[serde(default)]
    pub reuse_count: u64,
    /// Channels actually opened over the current retained transport.
    #[serde(default)]
    pub reused_channels: u64,
    #[serde(default)]
    pub last_use_age_secs: Option<u64>,
    #[serde(default)]
    pub last_contact_at: Option<chrono::DateTime<chrono::Utc>>,
    #[serde(default)]
    pub attempt: Option<crate::connection_diagnostics::ConnectionAttempt>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AutoReuseStatus {
    pub state: String,
    pub active_channels: usize,
    pub reused_channels: u64,
    pub idle_remaining_secs: Option<u64>,
}

/// B24: Terminal highlight rule. Each rule defines a regex pattern to match
/// in terminal output and a color to decorate matches with.
///
/// Rules are persisted in `highlight_rules.json` (seed-once pattern matching
/// `redact_rules.json`). The keyword field IS the regex source string and
/// also serves as the identity key for CRUD operations.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HighlightRule {
    /// Regex source string. Also the identity key.
    pub keyword: String,
    /// Human-readable label (max 100 chars).
    #[serde(default)]
    pub name: String,
    /// Hex color, e.g. "#FF6B6B".
    pub color: String,
    /// Whether the rule is active.
    pub enabled: bool,
    /// Always true after migration (legacy plain-text rules are escaped).
    #[serde(default)]
    pub is_regex: bool,
    /// Case-sensitive matching.
    #[serde(default)]
    pub is_case_sensitive: bool,
}

/// A24: A redaction rule as the API surfaces see it.
///
/// This is `redaction::RedactRuleConfig` — the on-disk shape — plus `is_builtin`,
/// which the UI uses to mark the patterns the app ships with and to say more
/// before deleting one. The pattern is the rule's identity: there is no id.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RedactRuleInfo {
    /// Regex source string. Also the identity key.
    pub pattern: String,
    /// Literal replacement, used verbatim (capture groups are not expanded).
    pub replacement: String,
    /// True when this pattern is one of the built-in defaults.
    pub is_builtin: bool,
}
