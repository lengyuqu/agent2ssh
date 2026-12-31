use agent2ssh::approval::{
    check_approval_required, cleanup_expired_approvals, list_approval_policies,
    load_approval_policies, preview_expired_approvals, save_approval_policies, ApprovalPolicy,
};
use agent2ssh::core::exec_local_core_with_startup_info;
use agent2ssh::daemon_control::{
    daemon_health_pid, daemon_pid_state, read_daemon_pid, remove_daemon_pid_file_if,
    start_daemon_background, DaemonPidState,
};
use agent2ssh::embedded_ssh::{
    import_known_hosts_from_ssh, remove_system_known_host, spawn_terminal, TerminalCommand,
    TerminalEvent,
};
use agent2ssh::events::subscribe_events;
use agent2ssh::execution_control::{
    authorize_command_without_approval_handler, authorize_targets_without_approval_handler,
    command_authorization_target, CommandAuthorizationError,
};
use agent2ssh::integrate::guided;
use agent2ssh::local_exec::{
    LocalLaunchContext, LocalProgramError, LOCAL_ENVIRONMENT_INFO_CAPABILITY,
    LOCAL_EXEC_CWD_CAPABILITY, LOCAL_TASKS_CAPABILITY, RESIDENT_CWD_CAPABILITY,
};
use agent2ssh::remote::{
    check_daemon_scope, check_daemon_version, diagnose_daemon, get_daemon, get_daemon_with_scope,
    get_daemons_unified_view, tags_for_remote_scope_check, PROTOCOL_VERSION,
};
use agent2ssh::store::{audit_path, compute_metrics_trend, restrict_file_to_owner, TrendPeriod};
use agent2ssh::types::{HighlightRule, RedactRuleInfo};
use agent2ssh::{
    add_host_core, add_snippet, collect_health_snapshot, compare_exec_results, dry_run_playbook,
    effective_command_risk, exec_multi_core, exec_multi_with_strategy, exec_ssh_core,
    export_audit_csv, export_audit_jsonl, export_team_config, filter_hosts, import_ssh_config_core,
    import_team_config, list_audit_core, list_daemons_core, list_hosts_filtered_core,
    list_playbooks_core, load_snippets, ping_hosts_core, preview_exec, preview_exec_multi,
    remove_host_core, remove_snippet, run_playbook_core_with_source_and_approved_steps,
    sftp_download_core_with_source, sftp_ls_core_with_source, sftp_mkdir_core_with_source,
    sftp_remove_dir_all_core_with_source, sftp_remove_dir_core_with_source,
    sftp_remove_file_core_with_source, sftp_rename_core_with_source, sftp_stat_core_with_source,
    sftp_upload_core_with_source, source_from_transport, validate_policy_path, AuditFilter,
    BatchStrategy, ExecComparison, ExecMultiBatchRequest, ExecMultiRequest, ExecRequest,
    ExecutionGateStatus, ForwardDirection, ForwardRule, HostFilter, HostProfile, PolicyDecision,
    PolicyTestResult, RiskLevel, SftpDownloadRequest, SftpUploadRequest, Snippet, TeamConfigExport,
};
use agent2ssh::{
    highlight::{
        delete_rule as delete_highlight_rule, insert_rule as insert_highlight_rule,
        list_rules as list_highlight_rules, regex_escape, reset_defaults as reset_highlight_rules,
        update_rule as update_highlight_rule,
    },
    redaction::{
        delete_rule as delete_redact_rule, insert_rule as insert_redact_rule,
        list_rules as list_redact_rules, reset_default_rules, update_rule as update_redact_rule,
    },
    ssh_algo::{reset_algo_prefs, save_algo_prefs, AlgoPrefsState, SshAlgoPrefs},
};
use anyhow::{Context, Result};
use clap::{Args, CommandFactory, Parser, Subcommand, ValueEnum};
use clap_complete::engine::ArgValueCandidates;
use clap_complete::env::{Bash, EnvCompleter, Fish, Powershell, Zsh};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use zeroize::Zeroizing;

#[path = "agent2ssh/completion.rs"]
mod agent2ssh_completion;
#[path = "agent2ssh/host_context_cli.rs"]
mod host_context_cli;
#[path = "agent2ssh/host_context_client.rs"]
mod host_context_client;
#[path = "agent2ssh/privileged_cli.rs"]
mod privileged_cli;
#[path = "agent2ssh/privileged_task_client.rs"]
mod privileged_task_client;
#[path = "agent2ssh/webdav_v2_cli.rs"]
mod webdav_v2_cli;

use agent2ssh_completion::{
    daemon_candidates, forward_candidates, host_candidates, playbook_candidates, session_candidates,
};

#[derive(Debug, Parser)]
#[command(name = "agent2ssh", version)]
#[command(about = "SSH capability layer for agents")]
struct Cli {
    /// Route operations through a remote daemon by alias (from ~/.agent2ssh/remotes.toml).
    /// Use "localhost" or omit for the local daemon.
    #[arg(long, global = true, add = ArgValueCandidates::new(daemon_candidates))]
    daemon: Option<String>,
    #[command(subcommand)]
    command: Commands,
}

#[derive(Debug, Subcommand)]
enum Commands {
    /// Generate dynamic shell completion registration
    Completions {
        /// Shell to generate registration for
        shell: CompletionShell,
    },
    /// Move host-key trust in or out of the system OpenSSH ~/.ssh/known_hosts
    KnownHosts {
        #[command(subcommand)]
        command: KnownHostsCommands,
    },
    /// Add, list, edit and remove SSH host profiles
    Host {
        #[command(subcommand)]
        command: HostCommands,
    },
    /// Run one non-interactive command on an SSH host
    ///
    /// Exit status
    ///
    /// For ordinary exec, without --json the process uses the remote command's exit status,
    /// so 1 may mean either; with --json it is 0 whenever the command ran (read
    /// `exit_code` in the output). Agent2SSH's own failures — unknown host,
    /// blocked command, connection or timeout — exit 1, and under --json also
    /// print {"ok": false, "error": {"code", "message"}} on stdout. Usage errors
    /// exit 2. Managed execution uses --privileged with --request-id. When
    /// it is still active after the short wait, query the returned task ID.
    /// Managed JSON places the business exit code in result.exit_code.
    /// Approval and verification take place in the desktop app.
    Exec {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        command: String,
        #[arg(long)]
        json: bool,
        /// Required for high-risk commands
        #[arg(long)]
        force: bool,
        /// Stop waiting after N seconds (default 60). The remote process is not
        /// killed; wrap the command in `timeout <secs>` when it must stop
        #[arg(long)]
        timeout_secs: Option<u64>,
        /// Pipe this string into the remote command's stdin
        #[arg(long)]
        stdin: Option<String>,
        /// Pipe this file into the remote command's stdin; `-` reads this
        /// process's own stdin. Text only (UTF-8). Unlike --stdin it has no
        /// command-line length limit and keeps trailing newlines
        #[arg(long, conflicts_with = "stdin", value_name = "PATH")]
        stdin_file: Option<String>,
        /// Keep at most this many bytes of each of stdout and stderr (default
        /// 4 MiB); a longer stream keeps its head and tail
        #[arg(long)]
        max_output_bytes: Option<usize>,
        /// Show execution plan without running the command
        #[arg(long)]
        plan: bool,
        /// Optional reason/note for this operation (audit trail)
        #[arg(long)]
        reason: Option<String>,
        /// Optional change/ticket ID for this operation (audit trail)
        #[arg(long)]
        change_id: Option<String>,
        #[command(flatten)]
        managed: privileged_cli::ManagedExecArgs,
    },
    /// Inspect, recover or stop a managed SSH task on the local daemon
    Task {
        #[command(subcommand)]
        command: privileged_cli::ManagedTaskCommands,
    },
    /// Run the same command on multiple hosts concurrently
    ExecMulti {
        #[arg(required = true, num_args = 1.., add = ArgValueCandidates::new(host_candidates))]
        hosts: Vec<String>,
        #[arg(long)]
        command: String,
        #[arg(long)]
        json: bool,
        #[arg(long)]
        force: bool,
        #[arg(long)]
        timeout_secs: Option<u64>,
        #[arg(long, value_delimiter = ',')]
        tags: Option<Vec<String>>,
        /// Show execution plan without running the command
        #[arg(long)]
        plan: bool,
        /// Maximum number of concurrent hosts (0 = unlimited)
        #[arg(long)]
        concurrency: Option<usize>,
        /// Stop after this many failures (0 = never stop)
        #[arg(long)]
        max_failures: Option<usize>,
        /// Execute in batches of this size, waiting for each batch to complete
        #[arg(long)]
        batch_size: Option<usize>,
        /// Pause between batches in seconds
        #[arg(long)]
        pause_secs: Option<u64>,
        /// Show comparison of results across hosts
        #[arg(long)]
        compare: bool,
        /// Optional reason/note for this operation (audit trail)
        #[arg(long)]
        reason: Option<String>,
        /// Optional change/ticket ID for this operation (audit trail)
        #[arg(long)]
        change_id: Option<String>,
    },
    /// List, stat, upload, download and delete files over SFTP
    Sftp {
        #[command(subcommand)]
        command: SftpCommands,
    },
    /// Open, write to, read from and close persistent PTY sessions
    Session {
        #[command(subcommand)]
        command: SessionCommands,
    },
    /// Start, list and stop local and remote port forwards
    Forward {
        #[command(subcommand)]
        command: ForwardCommands,
    },
    /// Manage the app-managed encrypted credential store (master password)
    Secrets {
        #[command(subcommand)]
        command: SecretsCommands,
    },
    /// Check SSH reachability of one or more hosts
    Ping {
        #[arg(required = true, num_args = 1.., add = ArgValueCandidates::new(host_candidates))]
        hosts: Vec<String>,
        #[arg(long, default_value_t = 5)]
        timeout_secs: u64,
        #[arg(long)]
        json: bool,
    },
    /// Rotate or clear execution audit files for a confirmed local profile
    AuditMaintenance {
        #[arg(value_enum)]
        action: AuditMaintenanceAction,
        /// Absolute, canonical configuration directory shown before confirmation
        #[arg(long)]
        expected_config_dir: PathBuf,
        /// Confirm the operation on the specified local profile
        #[arg(long, required = true)]
        confirm: bool,
        /// Emit the operation result as JSON
        #[arg(long)]
        json: bool,
    },
    /// Read or edit environments.toml on this machine
    LocalEnvironments {
        #[command(subcommand)]
        command: LocalEnvironmentsCommands,
    },
    /// Show recent execution audit entries, with filters
    Audit {
        #[arg(long, default_value_t = 20)]
        limit: usize,
        #[arg(long)]
        json: bool,
        #[arg(long, add = ArgValueCandidates::new(host_candidates))]
        host: Option<String>,
        #[arg(long, value_enum)]
        risk: Option<RiskLevel>,
        #[arg(long)]
        exit_code: Option<i32>,
        /// ISO-8601 lower bound e.g. 2025-01-01T00:00:00Z
        #[arg(long)]
        since: Option<String>,
        /// ISO-8601 upper bound
        #[arg(long)]
        until: Option<String>,
        /// Full-text search across command and host fields
        #[arg(long)]
        search: Option<String>,
        /// Command pattern (glob-style: *, ?)
        #[arg(long)]
        command_pattern: Option<String>,
        /// Filter by host environment label
        #[arg(long)]
        env: Option<String>,
        /// Filter by host role label
        #[arg(long)]
        role: Option<String>,
        /// Filter by host owner label
        #[arg(long)]
        owner: Option<String>,
        /// Export format: jsonl or csv (writes to stdout or --output file)
        #[arg(long, value_name = "FORMAT")]
        format: Option<String>,
        /// Write output to file instead of stdout
        #[arg(long, value_name = "PATH")]
        output: Option<String>,
    },
    /// Check risk level of a command
    Risk {
        command: String,
        #[arg(long, add = ArgValueCandidates::new(host_candidates))]
        host: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Manage the daemon process
    Daemon {
        #[command(subcommand)]
        command: DaemonCommands,
    },
    /// Pause non-desktop daemon execution through the global execution gate
    Pause {
        /// Output as JSON
        #[arg(long)]
        json: bool,
        /// Optional reason/note stored with the gate state
        #[arg(long)]
        reason: Option<String>,
    },
    /// Resume daemon execution through the global execution gate
    Resume {
        /// Output as JSON
        #[arg(long)]
        json: bool,
        /// Optional reason/note stored with the gate state
        #[arg(long)]
        reason: Option<String>,
    },
    /// Show the global execution gate status
    Status {
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Export team configuration (hosts without keys, risk rules, playbooks)
    ConfigExport {
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Import team configuration from a JSON file
    ConfigImport {
        /// Path to the JSON file to import
        path: String,
        /// Input is JSON format
        #[arg(long)]
        json: bool,
        /// Preview what will change without actually importing
        #[arg(long)]
        preview: bool,
    },
    /// Inspect and repair the two-file config transaction (explicit, audited)
    ConfigRepair {
        /// Bind a desktop confirmation to a machine-readable preview.
        #[arg(long, hide = true)]
        review_json: bool,
        #[arg(long, requires = "review_json", hide = true)]
        expected_revision: Option<String>,
        /// List recorded paired snapshots (read-only)
        #[arg(long)]
        list: bool,
        /// Preview or discard an unreplayable .commit.json
        #[arg(long)]
        discard_pending: bool,
        /// Preview or restore a paired snapshot by index (see --list)
        #[arg(long)]
        restore_pair: Option<usize>,
        /// Required to actually apply a change; without it only a preview is printed
        #[arg(long)]
        confirm: bool,
        /// Machine-readable preview / list output
        #[arg(long)]
        json: bool,
    },
    /// Compare and sync Agent2SSH hosts with ~/.ssh/config
    SshSync {
        /// Show diff between Agent2SSH and ~/.ssh/config without changes
        #[arg(long)]
        diff: bool,
        /// Export Agent2SSH hosts to SSH config format
        #[arg(long)]
        export: bool,
        /// Path to SSH config file (default: ~/.ssh/config)
        #[arg(long)]
        path: Option<String>,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Sync portable Agent2SSH config through a WebDAV collection
    Webdav {
        #[command(subcommand)]
        command: WebDavCommands,
    },
    /// Manage reusable command snippets
    Snippet {
        #[command(subcommand)]
        command: SnippetCommands,
    },
    /// Manage the sensitive-data redaction rules the app applies before it
    /// writes an audit record, webhook notification, playbook result or
    /// diagnostic export
    Redact {
        #[command(subcommand)]
        command: RedactCommands,
    },
    /// Manage the terminal highlight rules the UI paints matches with
    Highlight {
        #[command(subcommand)]
        command: HighlightCommands,
    },
    /// Show or replace the SSH algorithm preferences used for the next handshake
    Algo {
        #[command(subcommand)]
        command: AlgoCommands,
    },
    /// Run one command on this machine through the daemon (one-shot local exec)
    Local {
        #[command(subcommand)]
        command: LocalCommands,
    },
    /// Manage resident sessions: long-lived shells for local environments
    Resident {
        /// Explicit caller namespace used by every CLI process sharing a reuse key
        #[arg(long, global = true)]
        client_namespace: Option<String>,
        #[command(subcommand)]
        command: ResidentCommands,
    },
    /// Run diagnostic checks on the agent2ssh environment
    Doctor {
        /// Output results as JSON
        #[arg(long)]
        json: bool,
        /// Run diagnostics against a specific remote daemon (by alias from remotes.toml)
        #[arg(long, add = ArgValueCandidates::new(daemon_candidates))]
        daemon: Option<String>,
    },
    /// Collect health snapshot (uptime, disk, memory, load) for configured hosts
    Health {
        /// Output as JSON
        #[arg(long)]
        json: bool,
        /// Hosts to collect health from (default: all configured hosts)
        #[arg(long, add = ArgValueCandidates::new(host_candidates))]
        hosts: Option<Vec<String>>,
    },
    /// Discover containers running under Docker, wslc, Apple container or
    /// Kubernetes that can be used as exec targets
    Containers {
        #[command(subcommand)]
        command: ContainerCommands,
    },
    /// Manage the SSH key pairs in the agent2ssh keys directory
    Keys {
        #[command(subcommand)]
        command: KeyCommands,
    },
    /// Manage approval policies for high-risk command authorization
    Policy {
        #[command(subcommand)]
        command: PolicyCommands,
    },
    /// Maintain the persisted approval store (approvals.jsonl)
    Approvals {
        #[command(subcommand)]
        command: ApprovalsCommands,
    },
    /// Run or dry-run a named playbook (sequence of SSH commands)
    Playbook {
        #[command(subcommand)]
        command: PlaybookCommands,
    },
    /// Show execution metrics trends over time
    Metrics {
        #[command(subcommand)]
        command: MetricsCommands,
    },
    /// Subscribe to the real-time event stream
    Events {
        /// Output events as JSON lines
        #[arg(long)]
        json: bool,
    },
    /// Register agent2ssh with local AI agent clients (MCP config + Agent Skill)
    Integrate {
        #[command(subcommand)]
        command: IntegrateCommands,
    },
    /// B52: Check for app updates by querying GitHub releases
    VersionCheck {
        /// GitHub repo in owner/name format (default: lengyuqu/agent2ssh)
        #[arg(long)]
        repo: Option<String>,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum CompletionShell {
    Bash,
    Zsh,
    Fish,
    Powershell,
}

impl CompletionShell {
    fn completer(self) -> &'static dyn EnvCompleter {
        match self {
            Self::Bash => &Bash,
            Self::Zsh => &Zsh,
            Self::Fish => &Fish,
            Self::Powershell => &Powershell,
        }
    }
}

#[derive(Debug, Subcommand)]
enum IntegrateCommands {
    /// Print a setup prompt for any local harness (no config changes)
    Prompt {
        #[arg(default_value = "both", value_parser = ["mcp", "skill", "both"])]
        target: String,
        #[arg(long)]
        with_report: bool,
        #[arg(long, default_value = "en", value_parser = ["zh", "en"])]
        lang: String,
    },
    /// Fill the single binding placeholder from the MCP setup prompt, without printing a key
    Bind {
        id: String,
        #[arg(long)]
        config: PathBuf,
    },
    /// Record one self-reported setup result locally, without changing client config
    Report {
        id: String,
        kind: guided::Kind,
        status: guided::Status,
    },
    /// Print the latest self-reports as JSON
    Reports,
    /// Forget one self-report by receipt UUID (does not uninstall anything)
    Forget { receipt: uuid::Uuid },
    /// Show detection and registration status for all known agent clients
    List {
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Register the agent2ssh MCP server in a client's config (with backup)
    Add {
        /// Client id from `integrate list` (e.g. claude_code, cursor, codex)
        client: String,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Remove the agent2ssh MCP server entry from a client's config (with backup)
    Rm {
        /// Client id from `integrate list`
        client: String,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Manage the bundled Agent Skill (SKILL.md)
    Skill {
        #[command(subcommand)]
        command: IntegrateSkillCommands,
    },
}

#[derive(Debug, Subcommand)]
enum IntegrateSkillCommands {
    /// Show installed vs bundled skill version
    Status {
        /// Skill directory (default: ~/.claude/skills/agent2ssh)
        #[arg(long)]
        dir: Option<PathBuf>,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Install or update the bundled skill (same operation)
    Install {
        /// Skill directory (default: ~/.claude/skills/agent2ssh)
        #[arg(long)]
        dir: Option<PathBuf>,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Remove the installed skill
    Uninstall {
        /// Skill directory (default: ~/.claude/skills/agent2ssh)
        #[arg(long)]
        dir: Option<PathBuf>,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum KnownHostsCommands {
    /// Import trust from ~/.ssh/known_hosts (default) or a given path
    Import {
        /// Path to an OpenSSH known_hosts file (defaults to ~/.ssh/known_hosts)
        #[arg(long)]
        path: Option<String>,
    },
    /// Drop a host's keys from ~/.ssh/known_hosts — the `ssh-keygen -R` equivalent
    Forget {
        /// Host to forget (hostname, IP, or `[hostname]:port` key as OpenSSH wrote it)
        host: String,
        /// Port the entry was recorded under
        #[arg(long, default_value_t = 22)]
        port: u16,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum ContainerCommands {
    /// List containers that can be exec'd into
    List {
        /// Include containers that are not running
        #[arg(long)]
        all: bool,
        /// Limit discovery to one runtime: auto (default), docker, wslc, apple, k8s
        #[arg(long, value_name = "RUNTIME")]
        runtime: Option<String>,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Show which local container runtime agent2ssh drives, and how it was chosen
    Runtime {
        /// Pin a runtime instead of auto-detecting: docker, wslc, apple
        #[arg(long, value_name = "RUNTIME")]
        runtime: Option<String>,
        /// Print only the resolved binary path (for scripts)
        #[arg(long)]
        binary: bool,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Start a container runtime's background service (Apple: `container system start`)
    Start {
        /// Runtime to start: apple (default: the auto-selected runtime that has a service)
        #[arg(long, value_name = "RUNTIME")]
        runtime: Option<String>,
    },
    /// Re-verify a captured container target and request the system terminal to
    /// open its interactive shell (not a captured /local-exec request)
    Open {
        /// Platform captured from discovery
        #[arg(long, value_enum, value_name = "PLATFORM")]
        platform: ContainerOpenPlatform,
        /// Exact context captured from discovery (local for local runtimes)
        #[arg(long, value_name = "CONTEXT")]
        context: String,
        /// Stable target id captured from discovery
        #[arg(long = "target-id", value_name = "ID")]
        target_id: String,
        /// Container id (Docker/wslc/Apple) or pod name (Kubernetes)
        #[arg(long = "container-id", value_name = "ID")]
        container_id: String,
        /// Exact Kubernetes namespace (required for k8s; never defaulted)
        #[arg(long, value_name = "NAMESPACE")]
        namespace: Option<String>,
        /// Opaque instance identity captured from discovery: Kubernetes pod
        /// metadata.uid or Apple container creationDate (optional)
        #[arg(long = "instance-id", value_name = "ID")]
        instance_id: Option<String>,
        /// Exec binary path captured from discovery
        #[arg(long = "exec-binary", value_name = "PATH")]
        exec_binary: String,
        /// One captured exec argv element; repeat in order (pass --exec-arg=VALUE
        /// when VALUE starts with a dash)
        #[arg(long = "exec-arg", value_name = "ARG", allow_hyphen_values = true)]
        exec_args: Vec<String>,
        /// Output one JSON result object (protocol 1)
        #[arg(long)]
        json: bool,
    },
}

/// Platform ids accepted by `containers open --platform`.
#[derive(Debug, Clone, Copy, clap::ValueEnum)]
enum ContainerOpenPlatform {
    #[value(name = "docker")]
    Docker,
    #[value(name = "wslc")]
    Wslc,
    #[value(name = "apple")]
    Apple,
    #[value(name = "k8s")]
    K8s,
}

impl From<ContainerOpenPlatform> for agent2ssh::ContainerPlatform {
    fn from(value: ContainerOpenPlatform) -> Self {
        match value {
            ContainerOpenPlatform::Docker => Self::Docker,
            ContainerOpenPlatform::Wslc => Self::Wslc,
            ContainerOpenPlatform::Apple => Self::Apple,
            ContainerOpenPlatform::K8s => Self::K8s,
        }
    }
}

/// A key algorithm the CLI accepts. Deliberately a clap enum rather than a
/// free-form string: it gives shell completion, a parse error that names the
/// accepted values, and an exhaustive match onto `KeyAlgorithm` so the two can
/// never disagree about what the CLI can ask for.
#[derive(Debug, Clone, Copy, ValueEnum)]
enum KeyTypeArg {
    Ed25519,
    Rsa,
}

impl KeyTypeArg {
    fn algorithm(self) -> agent2ssh::keys::KeyAlgorithm {
        match self {
            Self::Ed25519 => agent2ssh::keys::KeyAlgorithm::Ed25519,
            Self::Rsa => agent2ssh::keys::KeyAlgorithm::Rsa,
        }
    }
}

#[derive(Debug, Subcommand)]
enum KeyCommands {
    /// Show the key algorithm this build recommends
    ///
    /// Always `ed25519`. The question this command was added to answer — whether
    /// a build can read an OpenSSH private-key container — has one answer on
    /// every platform now that the transport is `russh`, which reads every format
    /// this app writes. It stays because scripts provision keys through it, and
    /// because `--json` still carries `reads_openssh_private_keys` (constant
    /// `true`) for the parsers written against the old answer.
    Algorithm {
        /// Print only the algorithm name (for scripts)
        #[arg(long)]
        name: bool,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Generate a key pair in the agent2ssh keys directory
    Generate {
        /// Key name, used as the private key filename
        name: String,
        /// Algorithm to generate: ed25519 or rsa
        ///
        /// Defaults to `keys algorithm`, which answers `ed25519` on every build
        /// — not "whichever type this build can authenticate with", since every
        /// build can read every format this crate writes.
        #[arg(long = "type", value_name = "ALGORITHM")]
        key_type: Option<KeyTypeArg>,
        /// Comment written into the public key
        #[arg(long)]
        comment: Option<String>,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
}

// Parsed once at startup; boxing `Add`'s fields would only obscure the clap derive.
#[allow(clippy::large_enum_variant)]
#[derive(Debug, Subcommand)]
enum HostCommands {
    /// Read a connection profile or look up a write receipt.
    Info(host_context_cli::Info),
    /// Update the recorded state of sudo and su.
    Profile {
        #[command(subcommand)]
        command: host_context_cli::ProfileCommands,
    },
    /// Read or write connection-scoped shared memory.
    Memory {
        #[command(subcommand)]
        command: host_context_cli::MemoryCommands,
    },
    List {
        #[arg(long)]
        env: Option<String>,
        #[arg(long)]
        role: Option<String>,
        #[arg(long)]
        owner: Option<String>,
        #[arg(long)]
        tag: Option<String>,
        #[arg(long)]
        json: bool,
    },
    Add {
        name: String,
        #[arg(long)]
        host: String,
        #[arg(long)]
        user: Option<String>,
        #[arg(long)]
        port: Option<u16>,
        #[arg(long)]
        key: Option<String>,
        /// SSH password (visible in process arguments); prefer --password-stdin.
        #[arg(long, conflicts_with = "password_stdin")]
        password: Option<String>,
        /// Read the SSH password from redirected stdin, up to EOF. Stored encrypted automatically.
        #[arg(long, conflicts_with_all = ["password", "passphrase_stdin"])]
        password_stdin: bool,
        /// Key passphrase (visible in process arguments); prefer --passphrase-stdin.
        #[arg(long, conflicts_with = "passphrase_stdin")]
        passphrase: Option<String>,
        /// Read the key passphrase from redirected stdin, up to EOF. Stored encrypted automatically.
        #[arg(long, conflicts_with_all = ["passphrase", "password_stdin"])]
        passphrase_stdin: bool,
        /// Host profile alias to use as ProxyJump bastion
        #[arg(long, add = ArgValueCandidates::new(host_candidates))]
        jump: Option<String>,
        /// Override risk level for all commands on this host (low/medium/high/blocked)
        #[arg(long)]
        risk_override: Option<String>,
        /// Comma-separated tags for grouping
        #[arg(long, value_delimiter = ',')]
        tags: Option<Vec<String>>,
        /// Environment label for grouping hosts
        #[arg(long)]
        env: Option<String>,
        /// Role label for grouping hosts
        #[arg(long)]
        role: Option<String>,
        /// Owner label for grouping hosts
        #[arg(long)]
        owner: Option<String>,
        /// Command to execute on the remote shell immediately after connect
        #[arg(long)]
        init_command: Option<String>,
        #[arg(long)]
        json: bool,
    },
    Rm {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        name: String,
        #[arg(long)]
        json: bool,
    },
    /// Import hosts from ~/.ssh/config (skips existing aliases)
    ImportConfig {
        /// Path to ssh config file (default: ~/.ssh/config)
        #[arg(long)]
        path: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Import hosts, keys and snippets from a Netcatty vault backup
    ImportNetcatty {
        /// Path to the backup file (safeStorage-encrypted, plain-json, or a bare payload)
        path: String,
        /// Decode and map everything, write nothing
        #[arg(long)]
        dry_run: bool,
        /// Credential-store service name (default: "netcatty Safe Storage")
        #[arg(long)]
        service: Option<String>,
        /// Import hosts but leave passwords and private keys behind
        #[arg(long)]
        skip_credentials: bool,
        /// Reconcile previously imported source IDs, with previewed updates.
        #[arg(long)]
        incremental: bool,
        /// Plan token returned by dry-run; required for incremental or selective apply.
        #[arg(long)]
        expected_plan: Option<String>,
        /// Select zero-based source record indexes, comma-separated.
        #[arg(long, value_delimiter = ',')]
        select: Option<Vec<usize>>,
        /// Resolve selected conflicts by updating the existing alias.
        #[arg(long, value_delimiter = ',')]
        overwrite_conflict: Vec<usize>,
        /// Resolve selected conflicts by importing under a separate alias.
        #[arg(long, value_delimiter = ',')]
        copy_conflict: Vec<usize>,
        #[arg(long)]
        json: bool,
    },
    /// Open an interactive shell in the current terminal (raw PTY, like ssh)
    Open {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        name: String,
        /// Terminal columns (auto-detected on Unix)
        #[arg(long)]
        cols: Option<u32>,
        /// Terminal rows (auto-detected on Unix)
        #[arg(long)]
        rows: Option<u32>,
    },
}

#[derive(Debug, Subcommand)]
enum SftpCommands {
    /// Read an exact byte range directly. Outputs JSON with base64 content and offsets.
    Read {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        path: String,
        #[arg(long, default_value_t = 0)]
        offset: u64,
        #[arg(long)]
        max_bytes: Option<usize>,
        #[arg(long, conflicts_with_all = ["tail_lines","start_line","line_count"])]
        tail_bytes: Option<u64>,
        #[arg(long, conflicts_with_all = ["start_line","line_count"])]
        tail_lines: Option<usize>,
        #[arg(long)]
        start_line: Option<u64>,
        #[arg(long)]
        line_count: Option<usize>,
        #[arg(long)]
        timeout_secs: Option<u64>,
    },
    /// Create a remote file using raw bytes from stdin, or replace with its expected SHA-256.
    Write {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        path: String,
        #[arg(long)]
        expected_sha256: Option<String>,
        #[arg(long, requires = "expected_sha256")]
        append: bool,
        #[arg(long)]
        verify: bool,
        #[arg(long)]
        timeout_secs: Option<u64>,
    },
    /// Resolve remote paths, inspect links, checksum/copy, search or chmod.
    File {
        #[arg(add=ArgValueCandidates::new(host_candidates))]
        host: String,
        #[arg(value_parser=["home","resolve","chmod","readlink","copy","checksum","search"])]
        action: String,
        #[arg(default_value = ".")]
        path: String,
        #[arg(long)]
        target_path: Option<String>,
        /// Permission bits in octal (e.g. 600).
        #[arg(long)]
        mode: Option<String>,
        #[arg(long)]
        pattern: Option<String>,
        #[arg(long)]
        limit: Option<usize>,
        #[arg(long)]
        timeout_secs: Option<u64>,
    },
    /// Upload a local file to the remote host
    Put {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        local: String,
        remote: String,
        /// Resume an interrupted upload by appending from the remote file's length (K6)
        #[arg(long)]
        resume: bool,
        #[arg(long)]
        json: bool,
    },
    /// Download a remote file to local path
    Get {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        remote: String,
        local: String,
        /// Resume an interrupted download by appending from the local file's length (K6)
        #[arg(long)]
        resume: bool,
        #[arg(long)]
        json: bool,
    },
    /// List a remote directory
    Ls {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        path: String,
        #[arg(long)]
        json: bool,
        /// Return a structured metadata page instead of the legacy listing.
        #[arg(long)]
        metadata: bool,
        #[arg(long)]
        offset: Option<usize>,
        #[arg(long)]
        limit: Option<usize>,
    },
    /// Stat a remote file or directory
    Stat {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        path: String,
        #[arg(long)]
        json: bool,
        /// Return structured entry metadata, including symbolic link details.
        #[arg(long)]
        metadata: bool,
    },
    /// Create a remote directory (mkdir -p)
    Mkdir {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        path: String,
        #[arg(long)]
        json: bool,
    },
    /// Rename or move a remote file or directory
    Rename {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        old: String,
        new: String,
        #[arg(long)]
        json: bool,
    },
    /// Delete a single remote file
    Rm {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        path: String,
        #[arg(long)]
        json: bool,
    },
    /// Remove an empty remote directory (fails when it is not empty)
    Rmdir {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        path: String,
        #[arg(long)]
        json: bool,
    },
    /// Recursively delete a remote directory tree (remote `rm -rf`)
    ///
    /// Rated high risk by the built-in classifier, and blocked outright when
    /// the target is `/` or `/*`, so it can require approval.
    #[command(name = "rm-rf")]
    RmRf {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        path: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum SessionCommands {
    /// Open a persistent PTY session to a host
    Open {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        #[arg(long)]
        json: bool,
    },
    /// Write input to an open session
    Write {
        #[arg(add = ArgValueCandidates::new(session_candidates))]
        session_id: String,
        input: String,
    },
    /// Read buffered output from a session
    Read {
        #[arg(add = ArgValueCandidates::new(session_candidates))]
        session_id: String,
        #[arg(long, default_value_t = 2000)]
        timeout_ms: u64,
        #[arg(long)]
        json: bool,
    },
    /// Close a session
    Close {
        #[arg(add = ArgValueCandidates::new(session_candidates))]
        session_id: String,
        #[arg(long)]
        json: bool,
    },
    /// List open sessions
    List {
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum ForwardCommands {
    /// Start a port forward (SSH -L or -R tunnel)
    Add {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        /// local or remote
        #[arg(long, default_value = "local")]
        direction: String,
        #[arg(long)]
        bind_port: u16,
        #[arg(long)]
        target_host: String,
        #[arg(long)]
        target_port: u16,
        /// B68: Jump host (bastion) profile name to route the tunnel through.
        #[arg(long, add = ArgValueCandidates::new(host_candidates))]
        via: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Start multiple port forwards on a single host in one batch (B25)
    AddMulti {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        /// Repeatable: each occurrence adds one rule.
        /// Format: "direction:bind_port:target_host:target_port"
        /// direction is "local" or "remote"
        #[arg(long = "rule", num_args = 1)]
        rules: Vec<String>,
        /// B68: Jump host (bastion) profile name to route the tunnel through.
        #[arg(long, add = ArgValueCandidates::new(host_candidates))]
        via: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// List active port forwards
    List {
        #[arg(long)]
        json: bool,
    },
    /// Stop a port forward by ID
    Rm {
        #[arg(add = ArgValueCandidates::new(forward_candidates))]
        id: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum SecretsCommands {
    /// Show whether the credential store is initialized and unlocked
    Status {
        #[arg(long)]
        json: bool,
    },
    /// Set (first time) or change the master password, re-encrypting stored
    /// credentials. Reads the password from --password, else AGENT2SSH_MASTER_PASSWORD,
    /// else a prompt on stdin.
    SetPassword {
        #[arg(long)]
        password: Option<String>,
    },
    /// Upgrade credentials written before phase 2 (CNB #38): every entry in
    /// secrets.enc without a content tag gets one (plaintext unchanged) and
    /// each bare $agent2ssh-secret$ reference with a matching entry is upgraded
    /// to $agent2ssh-secret$:<tag>; missing entries remain bare. Keeps
    /// hosts.json.secrets_generation aligned with secrets.enc.generation.
    ///
    /// Without --confirm only a read-only preview is printed. Requires the
    /// store to be unlocked (AGENT2SSH_MASTER_PASSWORD); a locked store is
    /// refused before anything is written. Crash-safe: reuses the .commit.json
    /// redo log of the ordinary save path, and re-running after an interrupted
    /// retag completes idempotently.
    ///
    /// LIMIT: retag does not protect against a later DOWNGRADE. An old
    /// agent2ssh binary that unlocks the store runs its plaintext migration at
    /// startup and re-seals tagged references as plaintext, stripping the tags
    /// again (K8 in docs/KNOWN-ISSUES.md). Downgrading still
    /// requires reverting references to the bare $agent2ssh-secret$ marker
    /// first — see the configuration guide.
    Retag {
        /// Read a legacy store password from redirected standard input only for a confirmed retag.
        #[arg(long, requires = "confirm")]
        password_stdin: bool,
        /// Refuse if the configuration pair changed since the JSON preview.
        #[arg(long, requires = "confirm")]
        expected_revision: Option<String>,
        /// Required to actually apply; without it only a preview is printed
        #[arg(long)]
        confirm: bool,
        /// Machine-readable output
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Clone, Args)]
struct WebDavCliOptions {
    /// WebDAV collection URL. Also read from AGENT2SSH_WEBDAV_URL or webdav.toml.
    #[arg(long)]
    url: Option<String>,
    /// WebDAV username. Also read from AGENT2SSH_WEBDAV_USERNAME or webdav.toml.
    #[arg(long)]
    username: Option<String>,
    /// WebDAV password. Prefer --password-env or AGENT2SSH_WEBDAV_PASSWORD.
    #[arg(long)]
    password: Option<String>,
    /// Environment variable holding the WebDAV password.
    #[arg(long)]
    password_env: Option<String>,
    /// Path to a WebDAV config TOML file (default: ~/.agent2ssh/webdav.toml).
    #[arg(long)]
    config: Option<PathBuf>,
    /// Password for encrypting sync backups (AES-256-GCM + Argon2id).
    /// Also read from AGENT2SSH_SYNC_PASSWORD or webdav.toml.
    #[arg(long)]
    sync_password: Option<String>,
    /// Environment variable holding the sync encryption password.
    #[arg(long)]
    sync_password_env: Option<String>,
    /// Overwrite diverged local or remote configuration after reviewing status.
    #[arg(long)]
    force: bool,
    /// Output as JSON
    #[arg(long)]
    json: bool,
}

impl WebDavCliOptions {
    fn into_sync_options(self) -> agent2ssh::WebDavSyncOptions {
        agent2ssh::WebDavSyncOptions {
            url: self.url,
            username: self.username,
            password: self.password,
            password_env: self.password_env,
            config_path: self.config,
            sync_password: self.sync_password,
            sync_password_env: self.sync_password_env,
            force: self.force,
        }
    }
}

#[derive(Debug, Subcommand)]
enum WebDavCommands {
    /// Plan and apply dataset operations through the selected daemon
    V2(webdav_v2_cli::DatasetCli),
    /// Run a versioned V1 sync command or decrypt a V1 backup offline
    #[command(subcommand)]
    Legacy(LegacyWebDavCommands),
    #[command(flatten)]
    Compatible(LegacyWebDavCommands),
}

#[derive(Debug, Subcommand)]
enum LegacyWebDavCommands {
    /// Decrypt a downloaded backup to a new local file without applying it
    Decrypt {
        /// Downloaded encrypted backup
        input: PathBuf,
        /// New plaintext output file (must not already exist)
        output: PathBuf,
        /// Environment variable holding the sync password (default: AGENT2SSH_SYNC_PASSWORD)
        #[arg(long)]
        sync_password_env: Option<String>,
    },
    /// Upload V1 syncable config and increment the global version
    Push {
        #[command(flatten)]
        options: WebDavCliOptions,
    },
    /// Download the latest V1 version after creating a local backup
    Pull {
        #[command(flatten)]
        options: WebDavCliOptions,
    },
    /// Show local and remote V1 sync version markers
    Status {
        #[command(flatten)]
        options: WebDavCliOptions,
    },
}

#[derive(Debug, Serialize)]
struct SessionOpenRequest {
    host: String,
}

#[derive(Debug, Serialize)]
struct SessionWriteRequest {
    input: String,
    source: String,
}

#[derive(Debug, Serialize)]
struct GateUpdateRequest {
    source: String,
    reason: Option<String>,
}

#[derive(Debug, Deserialize)]
struct IdResponse {
    id: String,
}

#[derive(Debug, Deserialize)]
struct OutputResponse {
    output: String,
}

#[derive(Debug, Deserialize)]
struct SessionListItem {
    id: String,
    host: String,
}

#[derive(Debug, Subcommand)]
enum DaemonCommands {
    /// Start the daemon in the background
    Start,
    /// Stop the running daemon
    Stop {
        /// Explicitly attempt one unbound HTTP shutdown (macOS only; may stop
        /// another process and expose the admin token to the wrong endpoint).
        #[arg(long)]
        allow_unbound_graceful: bool,
    },
    /// Check if the daemon is running
    Status {
        /// Machine-readable diagnosis: paths, record, process, health, token
        /// acceptance and the verdict. Read-only; never prints the token.
        #[arg(long)]
        json: bool,
    },
    /// Restart the daemon
    Restart,
    /// Remove an unchanged PID record only if its PID is definitely absent
    ClearStale {
        #[arg(long)]
        expect_pid: u32,
        /// Instance ID from daemon.instance.json, required when an instance record exists
        #[cfg(any(target_os = "macos", windows))]
        #[arg(long)]
        expect_instance: Option<String>,
    },
    /// Rotate daemon token while the daemon is stopped
    RotateToken {
        /// Review the stopped profile and return a non-secret revision.
        #[arg(long, conflicts_with = "expected_revision")]
        dry_run: bool,
        /// Reject a change to the token or profile since the preview.
        #[arg(long)]
        expected_revision: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Read or control a confirmed local macOS daemon instance (JSON)
    #[cfg(target_os = "macos")]
    Lifecycle {
        #[command(subcommand)]
        command: LocalLifecycleCommands,
    },
    /// Read or edit the local remotes.toml registry (JSON)
    Registry {
        #[command(subcommand)]
        command: RemoteRegistryCommands,
    },
    /// List all configured daemons (localhost + remotes)
    List {
        #[arg(long)]
        json: bool,
    },
    /// Check the protocol version of a registered daemon
    VersionCheck {
        #[arg(long)]
        alias: String,
        #[arg(long)]
        json: bool,
    },
    /// Show unified view of all daemons with health and metrics
    View {
        #[arg(long)]
        json: bool,
    },
}

#[cfg(target_os = "macos")]
#[derive(Debug, Subcommand)]
enum LocalLifecycleCommands {
    /// Inspect the configured local daemon and return its confirmation identity
    Status,
    /// Stop the exact instance confirmed on stdin
    Stop,
    /// Stop the exact instance confirmed on stdin, then start its replacement
    Restart,
}

#[derive(Debug, Subcommand)]
enum RemoteRegistryCommands {
    /// List local registry entries without contacting any services
    List,
    /// Apply a registry edit and its expected revision from JSON on stdin
    Apply,
}

#[derive(Debug, Subcommand)]
enum LocalEnvironmentsCommands {
    /// Read one JSON editor request from stdin and return its JSON receipt
    Edit {
        #[arg(long)]
        expected_config_dir: PathBuf,
        #[arg(long, required = true)]
        json: bool,
    },
    /// Inspect an execution target on the daemon without running a command
    Inspect {
        #[arg(short = 'H', long)]
        host: String,
        #[command(flatten)]
        launch: LocalShellLaunchArgs,
        /// Probe only the selected executable, with a three-second deadline
        #[arg(long)]
        probe_version: bool,
        /// Print JSON
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Args)]
struct LocalShellLaunchArgs {
    /// Startup directory. Relative paths are expanded only for the local daemon.
    #[arg(long, conflicts_with = "wsl_cwd")]
    cwd: Option<String>,
    /// Absolute startup directory inside the selected WSL distribution
    #[arg(long)]
    wsl_cwd: Option<String>,
    /// Absolute path of an installed executable candidate for this shell
    #[arg(long)]
    program: Option<String>,
    /// Require the selected executable to match this absolute path
    #[arg(long)]
    expected_program: Option<String>,
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum AuditMaintenanceAction {
    Rotate,
    Clear,
}

/// Commands over the approval *records* (approvals.jsonl) — distinct from
/// `Policy`, which manages the rules. The store is compacted by the daemon's
/// hourly `cleanup_expired_approvals` task, but a person who never starts a
/// daemon has no compactor at all: their file only ever grows. The clean
/// subcommand is that compactor on demand (K5).
#[derive(Debug, Subcommand)]
enum ApprovalsCommands {
    /// Drop approvals older than the retention window and compact the file.
    ///
    /// Runs the same compaction the daemon runs hourly, on demand: entries
    /// older than the retention window (30 days by default, overridable with
    /// AGENT2SSH_APPROVAL_RETENTION_DAYS) are removed and the file is rewritten.
    /// Safe while a daemon is running — it takes the same file lock.
    Clean {
        /// Bind a desktop confirmation to a machine-readable preview.
        #[arg(long, hide = true)]
        review_json: bool,
        #[arg(long, requires = "review_json", hide = true)]
        expected_revision: Option<String>,
        /// Report what would be dropped without rewriting the file
        #[arg(long)]
        dry_run: bool,
        /// Output JSON instead of text
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum PolicyCommands {
    /// Validate the unified policy.toml or policy.json file
    Validate {
        /// Validate a specific policy file instead of ~/.agent2ssh/policy.toml
        #[arg(long)]
        path: Option<PathBuf>,
        #[arg(long)]
        json: bool,
    },
    /// Test the effective policy decision for a command
    Test {
        command: String,
        /// Host name used for approval policy host/tag matching
        #[arg(long, default_value = "localhost", add = ArgValueCandidates::new(host_candidates))]
        host: String,
        #[arg(long)]
        json: bool,
    },
    /// List all configured approval policies
    List {
        #[arg(long)]
        json: bool,
    },
    /// Add a new approval policy
    Add {
        /// Name for the new policy
        name: String,
        /// Comma-separated host names this policy applies to
        #[arg(long, value_delimiter = ',', add = ArgValueCandidates::new(host_candidates))]
        hosts: Option<Vec<String>>,
        /// Comma-separated tags this policy applies to
        #[arg(long, value_delimiter = ',')]
        tags: Option<Vec<String>>,
        /// Minimum risk level that triggers approval (low/medium/high/blocked)
        #[arg(long)]
        min_risk: Option<String>,
        /// Glob command pattern that triggers approval (e.g. "kubectl delete *")
        #[arg(long)]
        command_pattern: Option<String>,
        /// Set to auto-approve instead of requiring approval
        #[arg(long)]
        auto_approve: bool,
        /// Custom TTL for approvals in seconds
        #[arg(long)]
        ttl_secs: Option<u64>,
        #[arg(long)]
        json: bool,
    },
    /// Remove an approval policy by name
    Remove {
        name: String,
        #[arg(long)]
        json: bool,
    },
    /// Check if a command on a host would require approval
    Check {
        #[arg(add = ArgValueCandidates::new(host_candidates))]
        host: String,
        command: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum MetricsCommands {
    /// Show execution metrics trend report
    Trend {
        /// Time period: 24h, 7d, 30d, or all
        #[arg(long, default_value = "24h")]
        period: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum PlaybookCommands {
    /// List all configured playbooks
    List {
        #[arg(long)]
        json: bool,
    },
    /// Run a named playbook against a host
    Run {
        /// Playbook name to run
        #[arg(add = ArgValueCandidates::new(playbook_candidates))]
        name: String,
        /// Target host profile alias
        #[arg(long, add = ArgValueCandidates::new(host_candidates))]
        host: String,
        /// Required for high-risk steps
        #[arg(long)]
        force: bool,
        /// Parameters as key=value pairs (repeatable)
        #[arg(long = "params", value_name = "KEY=VALUE")]
        params: Option<Vec<String>>,
        /// Optional reason/note for this operation (audit trail)
        #[arg(long)]
        reason: Option<String>,
        /// Optional change/ticket ID for this operation (audit trail)
        #[arg(long)]
        change_id: Option<String>,
        /// Output as JSON
        #[arg(long)]
        json: bool,
    },
    /// Show resolved commands without executing (dry run)
    DryRun {
        /// Playbook name to preview
        #[arg(add = ArgValueCandidates::new(playbook_candidates))]
        name: String,
        /// Parameters as key=value pairs (repeatable)
        #[arg(long = "params", value_name = "KEY=VALUE")]
        params: Option<Vec<String>>,
    },
}

#[derive(Debug, Subcommand)]
enum SnippetCommands {
    /// List saved command snippets
    List {
        #[arg(long)]
        json: bool,
    },
    /// Create or replace a command snippet
    Save {
        name: String,
        command: String,
        #[arg(long)]
        description: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Delete a command snippet by name
    Delete {
        name: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum RedactCommands {
    /// List every rule, marking the built-in ones
    List {
        #[arg(long)]
        json: bool,
    },
    /// Add a rule. Fails when the pattern is already present, because a pattern
    /// *is* a rule's identity here — a second rule for it would make edit and
    /// delete ambiguous.
    Add {
        /// Regex pattern to match; also the rule's identity
        pattern: String,
        /// Literal replacement text, used verbatim (capture groups are not expanded)
        replacement: String,
        #[arg(long)]
        json: bool,
    },
    /// Replace the rule identified by PATTERN; anything you omit is kept
    Update {
        /// The pattern that identifies the rule to replace
        pattern: String,
        /// New literal replacement text
        #[arg(long)]
        replacement: Option<String>,
        /// Rename the rule to this pattern
        #[arg(long)]
        new_pattern: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Remove a rule
    ///
    /// Removal stops that class of secret being redacted everywhere the app
    /// writes, so it takes --force. `redact reset` puts the built-in rules back.
    Remove {
        pattern: String,
        /// Confirm the removal. Without it the command refuses and names the
        /// class of secret that would stop being redacted.
        #[arg(long)]
        force: bool,
        #[arg(long)]
        json: bool,
    },
    /// Restore the built-in rule set, discarding your edits
    Reset {
        #[arg(long)]
        json: bool,
    },
}

/// The local-execution commands are daemon clients, never local runners: the
/// daemon is what can run a high-risk command through an approval prompt, so
/// even `agent2ssh local exec` on this machine goes through the HTTP route.
#[derive(Debug, Subcommand)]
enum LocalCommands {
    /// Run one command in a one-shot local environment via the daemon
    Exec {
        /// Target environment: `local`, `local:<environment>` for a shell of
        /// this machine's OS (Windows: `pwsh`/`cmd`/`gitbash`/`vs`/`wsl[:<dist>]`;
        /// macOS: `zsh`/`bash`/`sh`/`pwsh`; Linux: `bash`/`sh`/`dash`/`zsh`/`pwsh`;
        /// or an id from `environments.toml`) or
        /// `local:<runtime>:<container-id>` (`local:docker:abc123`)
        #[arg(short = 'H', long)]
        host: String,
        #[command(flatten)]
        launch: LocalShellLaunchArgs,
        /// The command line to run
        command: String,
        /// Per-command timeout in seconds (default 60)
        #[arg(long)]
        timeout_secs: Option<u64>,
        /// Skip the approval prompt for a high-risk command
        #[arg(long)]
        force: bool,
        /// Why this command runs; recorded in the audit entry
        #[arg(long)]
        reason: Option<String>,
        /// Change/ticket id for the audit entry
        #[arg(long)]
        change_id: Option<String>,
        /// What the command changes, for the audit entry
        #[arg(long)]
        side_effect: Option<String>,
        /// Print the full ExecResult as JSON
        #[arg(long)]
        json: bool,
    },
    /// Start, inspect and stop daemon-owned local shell tasks
    Task {
        #[command(subcommand)]
        command: LocalTaskCommands,
        /// Print compact JSON
        #[arg(long, global = true)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum LocalTaskCommands {
    /// Start an independent background command
    Start {
        #[arg(short = 'H', long)]
        host: String,
        /// Unique identifier for this intended execution
        #[arg(long)]
        request_id: String,
        #[command(flatten)]
        launch: LocalShellLaunchArgs,
        #[arg(long)]
        timeout_secs: Option<u64>,
        #[arg(long)]
        max_output_bytes: Option<usize>,
        #[arg(long)]
        stdin: Option<String>,
        #[arg(long)]
        force: bool,
        #[arg(long)]
        reason: Option<String>,
        #[arg(long)]
        change_id: Option<String>,
        #[arg(long)]
        side_effect: Option<String>,
        command: String,
    },
    /// Check a request receipt after a lost start response
    Lookup {
        request_id: String,
        /// Source that originally started the request
        #[arg(long, default_value = "cli")]
        source: String,
    },
    /// List retained local tasks
    List,
    /// Read current task status
    Status { task_id: String },
    /// Read a page of stdout and stderr at independent byte offsets
    Poll {
        task_id: String,
        #[arg(long, default_value_t = 0)]
        stdout_offset: u64,
        #[arg(long, default_value_t = 0)]
        stderr_offset: u64,
        #[arg(long)]
        max_bytes: Option<usize>,
    },
    /// Read the final result or error
    Result { task_id: String },
    /// Request cancellation and return the current status
    Stop { task_id: String },
}

#[derive(Debug, Subcommand)]
enum ResidentCommands {
    /// Open a resident session in a `local:<id>` environment (blocks until warm)
    Open {
        /// The `local:<id>` environment to live in
        #[arg(short = 'H', long)]
        host: String,
        #[command(flatten)]
        launch: LocalShellLaunchArgs,
        /// Opt in to reuse for this task within --client-namespace
        #[arg(long, requires = "client_namespace")]
        reuse_key: Option<String>,
        /// Require the original session and fail if its state was lost
        #[arg(long, requires = "reuse_key")]
        expected_session_id: Option<uuid::Uuid>,
        /// Skip the approval prompt if policy asks for one
        #[arg(long)]
        force: bool,
        /// Why this session is opened; recorded in the audit entry
        #[arg(long)]
        reason: Option<String>,
        /// Change/ticket id for the audit entry
        #[arg(long)]
        change_id: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Run one command inside an open resident session
    Exec {
        /// The session id returned by `resident open`
        session_id: String,
        /// The command line to run inside the session's shell
        command: String,
        /// Per-command timeout in seconds (default 60); a command that
        /// outlives it kills the session
        #[arg(long)]
        timeout_secs: Option<u64>,
        /// Skip the approval prompt for a high-risk command
        #[arg(long)]
        force: bool,
        /// Why this command runs; recorded in the audit entry
        #[arg(long)]
        reason: Option<String>,
        /// Change/ticket id for the audit entry
        #[arg(long)]
        change_id: Option<String>,
        /// What the command changes, for the audit entry
        #[arg(long)]
        side_effect: Option<String>,
        /// Print the full ExecResult as JSON
        #[arg(long)]
        json: bool,
    },
    /// Close a resident session, killing its shell
    Close {
        /// The session id to close
        session_id: String,
        #[arg(long)]
        json: bool,
    },
    /// List open resident sessions
    List {
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum HighlightCommands {
    /// List every highlight rule
    List {
        #[arg(long)]
        json: bool,
    },
    /// Add a highlight rule
    Add {
        /// Pattern to match, or literal text when --literal is given; also the
        /// rule's identity
        keyword: String,
        /// Human-readable label shown in the settings panel
        #[arg(long)]
        name: String,
        /// Hex color, e.g. #FF6B6B
        #[arg(long)]
        color: String,
        /// Match case-sensitively
        #[arg(long)]
        case_sensitive: bool,
        /// Escape KEYWORD so it matches literally instead of as a regular
        /// expression
        #[arg(long)]
        literal: bool,
        #[arg(long)]
        json: bool,
    },
    /// Change the rule identified by KEYWORD; anything you omit is kept
    Update {
        keyword: String,
        #[arg(long)]
        new_keyword: Option<String>,
        #[arg(long)]
        name: Option<String>,
        #[arg(long)]
        color: Option<String>,
        /// Written as `--case-sensitive true` or `--case-sensitive false`,
        /// because "omitted" and "set to false" have to be distinguishable here
        #[arg(long, value_name = "true|false")]
        case_sensitive: Option<bool>,
        /// Escape NEW_KEYWORD so it matches literally. Escape is applied to what
        /// you supply, never to the rule's current keyword — re-escaping an
        /// already-escaped pattern would change what it matches.
        #[arg(long)]
        literal: bool,
        #[arg(long)]
        json: bool,
    },
    /// Remove a highlight rule
    ///
    /// This hides nothing the app writes — it only stops the terminal painting a
    /// match — but it takes --force all the same, so that "every removal in this
    /// group needs --force" is one rule to remember rather than three, and a
    /// mistyped KEYWORD cannot quietly drop a rule you meant to keep.
    Remove {
        keyword: String,
        #[arg(long)]
        force: bool,
        #[arg(long)]
        json: bool,
    },
    /// Restore the built-in highlight rules, discarding your edits
    Reset {
        #[arg(long)]
        json: bool,
    },
}

#[derive(Debug, Subcommand)]
enum AlgoCommands {
    /// Show the effective algorithm preferences and where they come from
    Get {
        #[arg(long)]
        json: bool,
    },
    /// Replace one or more algorithm lists, keeping the ones you leave out
    ///
    /// Each list is comma-separated and in the order the SSH library should try
    /// them, e.g. `--kex curve25519-sha256,diffie-hellman-group16-sha512`.
    Set {
        /// Key exchange algorithms
        #[arg(long)]
        kex: Option<String>,
        /// Host key algorithms
        #[arg(long)]
        hostkey: Option<String>,
        /// Client-to-server ciphers
        #[arg(long)]
        cipher_cs: Option<String>,
        /// Server-to-client ciphers
        #[arg(long)]
        cipher_sc: Option<String>,
        /// Client-to-server MACs
        #[arg(long)]
        mac_cs: Option<String>,
        /// Server-to-client MACs
        #[arg(long)]
        mac_sc: Option<String>,
        /// Client-to-server compression
        #[arg(long)]
        comp_cs: Option<String>,
        /// Server-to-client compression
        #[arg(long)]
        comp_sc: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Drop the overrides and go back to the built-in safe defaults
    Clear {
        #[arg(long)]
        json: bool,
    },
}

async fn effective_risk_for_policy(
    command: &str,
    risk_override: Option<RiskLevel>,
) -> (RiskLevel, bool) {
    let user_risk = agent2ssh::risk_config::classify_with_user_rules(command).await;
    let risk =
        agent2ssh::core::apply_risk_override(effective_command_risk(command).await, risk_override);
    (risk, user_risk.is_some())
}

async fn test_policy_decision(host: &str, command: &str) -> Result<PolicyTestResult> {
    let target = command_authorization_target(host);
    let (risk, matched_user_rule) = effective_risk_for_policy(command, target.risk_override).await;
    let approval = check_approval_required(host, &target.tags, command, risk)?;
    let decision = if risk == RiskLevel::Blocked {
        PolicyDecision::Block
    } else if risk == RiskLevel::High || approval.is_some() {
        PolicyDecision::Approve
    } else {
        PolicyDecision::Allow
    };

    Ok(PolicyTestResult {
        command: command.to_string(),
        host: host.to_string(),
        risk_level: risk,
        decision,
        matched_approval_policy: approval.map(|policy| policy.name),
        matched_user_rule,
    })
}

fn cli_host_tags(host: &str) -> Vec<String> {
    list_hosts_filtered_core(&HostFilter::default())
        .unwrap_or_default()
        .into_iter()
        .find(|h| h.name == host)
        .map(|h| h.tags)
        .unwrap_or_default()
}

async fn authorize_local_exec_request(req: &mut ExecRequest) -> Result<RiskLevel> {
    let target = command_authorization_target(&req.host);
    let source = req.source.as_deref().unwrap_or("cli").to_string();
    let result = authorize_command_without_approval_handler(
        &source,
        &req.host,
        &target.tags,
        target.risk_override,
        &req.command,
        req.force,
        req.reason.clone(),
        req.change_id.clone(),
        req.side_effect.clone(),
        false,
        "approval required but no local approval handler is available",
        "; use --force for a high-risk command that no approval policy matches, or pass --daemon with a remote alias so that daemon can approve it — a local daemon is not part of the CLI execution path",
    )
    .await
    .map_err(command_authorization_error)?;
    if result.approved && result.risk == RiskLevel::High {
        req.force = true;
    }
    Ok(result.risk)
}

async fn authorize_local_exec_targets(
    hosts: &[String],
    tags: &Option<Vec<String>>,
    command: &str,
    force: bool,
    reason: Option<String>,
    change_id: Option<String>,
    source: &str,
) -> Result<Vec<String>> {
    authorize_targets_without_approval_handler(
        source,
        hosts,
        tags,
        command,
        force,
        reason,
        change_id,
        false,
        "approval required but no local approval handler is available",
        "; use --force for a high-risk command that no approval policy matches — exec-multi has no daemon forwarding, so nothing on the CLI can approve a policy match",
    )
    .await
    .map_err(command_authorization_error)
}

async fn authorize_local_playbook_run(
    playbook: &str,
    host: &str,
    force: bool,
    params: &HashMap<String, String>,
    reason: Option<String>,
    change_id: Option<String>,
    source: &str,
) -> Result<Vec<usize>> {
    let dry_run = dry_run_playbook(playbook, params)?;
    let target = command_authorization_target(host);
    let playbook_risk_override = list_playbooks_core()?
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
            reason.clone(),
            change_id.clone(),
            None,
            false,
            "approval required but no local approval handler is available",
            "; use --force for a high-risk step that no approval policy matches — playbooks have no daemon forwarding, so a policy match can only be approved from the desktop app",
        )
        .await
        .map_err(command_authorization_error)?;
        if result.approved && result.risk == RiskLevel::High {
            approved_steps.push(step.step);
        }
    }

    Ok(approved_steps)
}

async fn authorize_local_operation(
    host: &str,
    command: &str,
    force: bool,
    source: &str,
) -> Result<()> {
    let target = command_authorization_target(host);
    authorize_command_without_approval_handler(
        source,
        host,
        &target.tags,
        target.risk_override,
        command,
        force,
        None,
        None,
        None,
        false,
        "approval required but no local approval handler is available",
        "; sftp has neither --force nor daemon forwarding, and the desktop app has no approval handler either — only a daemon's /sftp/* routes can approve this",
    )
    .await
    .map_err(command_authorization_error)?;
    Ok(())
}

fn command_authorization_error(error: CommandAuthorizationError) -> anyhow::Error {
    match error {
        CommandAuthorizationError::ScopeDenied(message) => anyhow::anyhow!(message),
        CommandAuthorizationError::Blocked { message, .. } => anyhow::anyhow!(message),
        CommandAuthorizationError::ApprovalRejected => {
            anyhow::anyhow!("command rejected by approver")
        }
        CommandAuthorizationError::ApprovalTimedOut => {
            anyhow::anyhow!("approval request timed out")
        }
        CommandAuthorizationError::Internal(message) => anyhow::anyhow!(message),
    }
}

async fn remote_snippet_list(alias: &str) -> Result<Vec<Snippet>> {
    let (url, token) = get_daemon(alias)?;
    let client = reqwest::Client::new();
    let mut request = client.get(format!("{}/snippets", url.trim_end_matches('/')));
    if let Some(token) = token {
        request = request.bearer_auth(token);
    }
    request
        .send()
        .await?
        .error_for_status()?
        .json()
        .await
        .context("failed to decode daemon snippets response")
}

async fn remote_snippet_save(alias: &str, snippet: &Snippet) -> Result<Vec<Snippet>> {
    let (url, token) = get_daemon(alias)?;
    let client = reqwest::Client::new();
    let mut request = client
        .post(format!("{}/snippets", url.trim_end_matches('/')))
        .json(snippet);
    if let Some(token) = token {
        request = request.bearer_auth(token);
    }
    request
        .send()
        .await?
        .error_for_status()?
        .json()
        .await
        .context("failed to decode daemon snippet save response")
}

async fn remote_snippet_delete(alias: &str, name: &str) -> Result<bool> {
    let (url, token) = get_daemon(alias)?;
    let mut endpoint = reqwest::Url::parse(&format!("{}/snippets/", url.trim_end_matches('/')))?;
    endpoint
        .path_segments_mut()
        .map_err(|_| anyhow::anyhow!("daemon URL cannot be used as a base URL"))?
        .push(name);
    let client = reqwest::Client::new();
    let mut request = client.delete(endpoint);
    if let Some(token) = token {
        request = request.bearer_auth(token);
    }
    request
        .send()
        .await?
        .error_for_status()?
        .json()
        .await
        .context("failed to decode daemon snippet delete response")
}

/// One request against a remote daemon's configuration endpoints.
///
/// `--daemon` is a global flag, so every command has to decide what it means.
/// For hosts, audit and snippets it means "run this against that machine", and
/// the rule and algorithm commands are no different: ignoring the flag would
/// read the *local* rule set and answer a question nobody asked, which is worse
/// than not supporting the flag at all. Thirteen near-identical helpers would
/// also be thirteen places to get the auth header wrong, so there is one.
///
/// The body crosses as `serde_json::Value` rather than a generic `T`: with an
/// `Option<&T>` parameter, a call that passes no body leaves `T` uninferrable and
/// would have to name a type it never mentions.
async fn remote_config<R: serde::de::DeserializeOwned>(
    alias: &str,
    method: reqwest::Method,
    path: &str,
    body: Option<serde_json::Value>,
) -> Result<R> {
    remote_config_response(alias, method, path, body)
        .await?
        .error_for_status()?
        .json()
        .await
        .context("failed to decode the daemon's config response")
}

async fn remote_config_response(
    alias: &str,
    method: reqwest::Method,
    path: &str,
    body: Option<serde_json::Value>,
) -> Result<reqwest::Response> {
    let mut request = remote_config_request(alias, method, path)?;
    if let Some(body) = body {
        request = request.json(&body);
    }
    Ok(request.send().await?)
}

fn remote_config_request(
    alias: &str,
    method: reqwest::Method,
    path: &str,
) -> Result<reqwest::RequestBuilder> {
    let (url, token) = get_daemon(alias)?;
    let mut request =
        reqwest::Client::new().request(method, format!("{}{path}", url.trim_end_matches('/')));
    if let Some(token) = token {
        request = request.bearer_auth(token);
    }
    Ok(request)
}

fn cli_local_daemon(alias: &str) -> bool {
    alias == "localhost"
        && agent2ssh::remote::is_loopback_addr(&agent2ssh::remote::local_daemon_connect_addr())
}

fn cli_local_launch_context(
    alias: &str,
    launch: LocalShellLaunchArgs,
) -> Result<LocalLaunchContext> {
    let cwd = match launch.cwd {
        Some(path)
            if cli_local_daemon(alias)
                && !path.is_empty()
                && !std::path::Path::new(&path).is_absolute() =>
        {
            Some(
                std::path::absolute(path)?
                    .into_os_string()
                    .into_string()
                    .map_err(|_| anyhow::anyhow!("the resulting cwd is not valid UTF-8"))?,
            )
        }
        cwd => cwd,
    };
    Ok(LocalLaunchContext {
        cwd,
        wsl_cwd: launch.wsl_cwd,
        program: launch.program,
        expected_program: launch.expected_program,
    })
}

async fn require_local_daemon_capabilities<const N: usize>(
    alias: &str,
    required: [Option<&str>; N],
) -> Result<()> {
    if required.iter().all(Option::is_none) {
        return Ok(());
    }
    let health: serde_json::Value =
        remote_config(alias, reqwest::Method::GET, "/health", None).await?;
    for capability in required.into_iter().flatten() {
        if !health["capabilities"]
            .as_array()
            .is_some_and(|caps| caps.iter().any(|cap| cap == capability))
        {
            anyhow::bail!("daemon lacks {capability}; update it before sending this operation");
        }
    }
    Ok(())
}

async fn local_shell_daemon_response(
    response: reqwest::Response,
    route: &str,
) -> Result<serde_json::Value> {
    let status = response.status();
    let body = response
        .json::<serde_json::Value>()
        .await
        .with_context(|| format!("failed to decode {route} response (HTTP {status})"))?;
    if !status.is_success() {
        let detail = body["error"].as_str().unwrap_or("request failed");
        if let Ok(failure) = serde_json::from_value::<LocalProgramError>(body["details"].clone()) {
            return Err(anyhow::Error::new(failure)
                .context(format!("daemon {route} failed (HTTP {status})")));
        }
        if let Some(code) = body["code"]
            .as_str()
            .filter(|code| code.starts_with("resident_"))
        {
            anyhow::bail!("daemon {route} failed (HTTP {status}, {code}): {detail}");
        }
        anyhow::bail!("daemon {route} failed (HTTP {status}): {detail}");
    }
    Ok(body)
}

async fn local_shell_daemon_request(
    alias: &str,
    route: &str,
    body: serde_json::Value,
    required: [Option<&str>; 2],
) -> Result<serde_json::Value> {
    require_local_daemon_capabilities(alias, required).await?;
    let response = remote_config_response(alias, reqwest::Method::POST, route, Some(body)).await?;
    local_shell_daemon_response(response, route).await
}

async fn resident_daemon_request(
    alias: &str,
    method: reqwest::Method,
    path: &str,
    body: Option<serde_json::Value>,
    client_namespace: Option<&str>,
    launch_capabilities: [Option<&str>; 2],
) -> Result<serde_json::Value> {
    use agent2ssh::resident_session::{NAMESPACE_HEADER, REUSE_CAPABILITY};

    let [directory, environment] = launch_capabilities;
    require_local_daemon_capabilities(
        alias,
        [
            directory,
            environment,
            client_namespace.map(|_| REUSE_CAPABILITY),
        ],
    )
    .await?;
    let mut request = remote_config_request(alias, method, path)?;
    if let Some(namespace) = client_namespace {
        anyhow::ensure!(!namespace.is_empty(), "--client-namespace cannot be empty");
        request = request.header(NAMESPACE_HEADER, format!("cli:{namespace}"));
    }
    if let Some(body) = body {
        request = request.json(&body);
    }
    local_shell_daemon_response(request.send().await?, path).await
}

async fn local_task_command(alias: &str, command: LocalTaskCommands) -> Result<serde_json::Value> {
    use reqwest::Method;
    use serde_json::json;

    fn task_path(id: &str, suffix: &str) -> Result<String> {
        let (daemon, task) = id.split_once('.').context("invalid task ID")?;
        uuid::Uuid::parse_str(daemon).context("invalid task ID")?;
        uuid::Uuid::parse_str(task).context("invalid task ID")?;
        Ok(format!("/local-tasks/{id}{suffix}"))
    }

    let mut query = Vec::new();
    let (method, route, payload, new_request_id) = match command {
        LocalTaskCommands::Start {
            host,
            request_id,
            launch,
            timeout_secs,
            max_output_bytes,
            stdin,
            force,
            reason,
            change_id,
            side_effect,
            command,
        } => {
            let launch = cli_local_launch_context(alias, launch)?;
            let payload = json!({
                "host":host, "command":command, "request_id":request_id,
                "cwd":launch.cwd, "wsl_cwd":launch.wsl_cwd, "program":launch.program,
                "expected_program":launch.expected_program, "timeout_secs":timeout_secs,
                "max_output_bytes":max_output_bytes, "stdin":stdin, "force":force,
                "reason":reason, "change_id":change_id, "side_effect":side_effect, "source":"cli",
            });
            (
                Method::POST,
                "/local-tasks".into(),
                Some(payload),
                Some(request_id),
            )
        }
        LocalTaskCommands::Lookup { request_id, source } => {
            query.extend([("request_id", request_id), ("source", source)]);
            (Method::GET, "/local-tasks/lookup".into(), None, None)
        }
        LocalTaskCommands::List => (Method::GET, "/local-tasks".into(), None, None),
        LocalTaskCommands::Status { task_id } => {
            (Method::GET, task_path(&task_id, "")?, None, None)
        }
        LocalTaskCommands::Poll {
            task_id,
            stdout_offset,
            stderr_offset,
            max_bytes,
        } => (
            Method::POST,
            task_path(&task_id, "/output")?,
            Some(
                json!({ "stdout_offset":stdout_offset, "stderr_offset":stderr_offset, "max_bytes":max_bytes }),
            ),
            None,
        ),
        LocalTaskCommands::Result { task_id } => {
            (Method::GET, task_path(&task_id, "/result")?, None, None)
        }
        LocalTaskCommands::Stop { task_id } => {
            (Method::POST, task_path(&task_id, "/stop")?, None, None)
        }
    };
    require_local_daemon_capabilities(alias, [Some(LOCAL_TASKS_CAPABILITY), None]).await?;
    let mut request = remote_config_request(alias, method, &route)?.query(&query);
    if let Some(payload) = payload {
        request = request.json(&payload);
    }
    let response = async {
        let response = request.send().await?;
        local_shell_daemon_response(response, &route).await
    }
    .await;
    if let Some(id) = new_request_id {
        return response.with_context(|| {
            format!("check local task lookup with request ID {id:?} before retrying")
        });
    }
    response
}

/// True when the daemon was not reached at all, so nothing was sent.
fn daemon_was_not_reached(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| {
        cause
            .downcast_ref::<reqwest::Error>()
            .is_some_and(|err| err.is_connect())
    })
}

/// The alias to route through, or `None` to act on this machine.
///
/// `--daemon localhost` names the daemon running here, so every command treats it
/// as local; only an explicit remote alias changes the target. The check used to
/// be spelled out inline wherever it was needed, which is one place to forget it
/// per command.
fn remote_alias(alias: Option<&str>) -> Option<&str> {
    alias.filter(|alias| *alias != "localhost")
}

/// Print an ExecResult body returned by the daemon's `/local-exec` or
/// `/resident-sessions/{id}/exec`: with `--json` the whole object, otherwise
/// the command's stdout (and stderr, if any), with a non-zero process exit so
/// scripts can branch on the command's own exit code.
fn print_daemon_exec_result(result: &serde_json::Value, json: bool) -> Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(result)?);
        return Ok(());
    }
    let stdout = result["stdout"].as_str().unwrap_or_default();
    print!("{stdout}");
    if !stdout.is_empty() && !stdout.ends_with('\n') {
        println!();
    }
    let stderr = result["stderr"].as_str().unwrap_or_default();
    if !stderr.is_empty() {
        eprintln!("{stderr}");
    }
    match result["exit_code"].as_i64() {
        Some(0) | None => Ok(()),
        Some(code) => anyhow::bail!("command exited with code {code}"),
    }
}

fn print_resident_exec_result(mut result: serde_json::Value, json: bool) -> Result<()> {
    agent2ssh::resident_session::fill_legacy_command_status(&mut result);
    if !json {
        let exit_code = result["exit_code"]
            .as_i64()
            .map_or_else(|| "none".to_string(), |code| code.to_string());
        eprintln!(
            "command_status: {} | command_status_source: {} | exit_code: {exit_code}",
            result["command_status"].as_str().unwrap_or("unknown"),
            result["command_status_source"]
                .as_str()
                .unwrap_or("unavailable"),
        );
    }
    print_daemon_exec_result(&result, json)
}

/// Background event subscriber for CLI mode. Prints safety-relevant events
/// (approval requests, anomalies, gate rejections) to stderr so they are
/// visible during normal exec/multi-exec without requiring the user to run
/// `agent2ssh events`. Suppress with `AGENT2SSH_QUIET=1`.
///
/// Why stderr: stdout is reserved for command output (often JSON); mixing
/// event noise in there would break `--json` consumers. stderr reaches the
/// terminal in interactive use and is captured separately in pipelines.
fn spawn_default_event_subscriber() {
    if std::env::var("AGENT2SSH_QUIET").as_deref() == Ok("1") {
        return;
    }
    tokio::spawn(async move {
        use agent2ssh::events::{subscribe_events, EventType};
        use tokio::sync::broadcast::error::RecvError;
        let mut rx = subscribe_events();
        loop {
            let event = match rx.recv().await {
                Ok(event) => event,
                // Lagged is recoverable: the receiver missed events while the
                // buffer rolled over. Exiting here would kill approval and
                // anomaly notifications for the rest of the process lifetime.
                Err(RecvError::Lagged(skipped)) => {
                    eprintln!("[agent2ssh] event subscriber lagged: {skipped} events skipped");
                    continue;
                }
                Err(RecvError::Closed) => break,
            };
            match event.event_type {
                EventType::ApprovalRequested => {
                    eprintln!(
                        "[agent2ssh] approval required: host={} risk={} cmd={}",
                        event
                            .data
                            .get("host")
                            .and_then(|v| v.as_str())
                            .unwrap_or("?"),
                        event
                            .data
                            .get("risk_level")
                            .and_then(|v| v.as_str())
                            .unwrap_or("?"),
                        event
                            .data
                            .get("command")
                            .and_then(|v| v.as_str())
                            .unwrap_or("?"),
                    );
                }
                EventType::AnomalyDetected => {
                    eprintln!(
                        "[agent2ssh] anomaly detected: {}",
                        serde_json::to_string(&event.data).unwrap_or_default()
                    );
                }
                EventType::GateRejected => {
                    eprintln!(
                        "[agent2ssh] execution gate rejected: {}",
                        serde_json::to_string(&event.data).unwrap_or_default()
                    );
                }
                EventType::LimitRejected => {
                    eprintln!(
                        "[agent2ssh] execution limit rejected: {}",
                        serde_json::to_string(&event.data).unwrap_or_default()
                    );
                }
                _ => {}
            }
        }
    });
}

fn print_completion_registration(shell: CompletionShell) -> Result<()> {
    shell
        .completer()
        .write_registration(
            "COMPLETE",
            "agent2ssh",
            "agent2ssh",
            "agent2ssh",
            &mut std::io::stdout().lock(),
        )
        .context("failed to generate shell completion registration")
}

fn print_reviewed_repair<T: serde::Serialize>(
    preview: &T,
    expected: Option<&str>,
    apply: fn(&T) -> Result<String>,
) -> Result<()> {
    let revision = agent2ssh::store_commit::sha256_bytes(&serde_json::to_vec(&(
        agent2ssh::store::config_dir()?,
        preview,
    ))?);
    if let Some(expected) = expected {
        anyhow::ensure!(
            revision == expected,
            "configuration changed since preview; review again"
        );
        apply(preview)?;
    }
    println!(
        "{}",
        serde_json::json!({"revision": revision, "applied": expected.is_some(), "preview": preview})
    );
    Ok(())
}

/// Process entry. A failure prints `Error: …` on stderr and exits 1, exactly
/// as returning an `Err` from `main` always did; under `--json` it also prints
/// a machine-readable failure on stdout (see [`failure_json`]). Before this,
/// a script that asked for JSON got an empty stdout and had to parse the
/// sentence on stderr to learn what went wrong.
fn main() -> std::process::ExitCode {
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            if let Some(failure) = error.downcast_ref::<webdav_v2_cli::Failure>() {
                eprintln!("Error: {failure}");
                if let Some(id) = failure.operation_id {
                    eprintln!("Request ID: {}", id.as_uuid());
                }
            } else if let Some(managed) = error.downcast_ref::<privileged_task_client::TaskError>()
            {
                eprintln!("Error: {managed}");
                for key in ["task_id", "request_id"] {
                    if let Some(value) =
                        managed.details.get(key).and_then(serde_json::Value::as_str)
                    {
                        eprintln!("{key}={value}");
                    }
                }
            } else if let Some(failure) =
                error.downcast_ref::<agent2ssh::host_context::HostContextError>()
            {
                eprintln!("Error: {failure}");
                if let Some(revision) = &failure.current_revision {
                    eprintln!("Current revision: {revision}");
                }
                if failure.code == agent2ssh::host_context::HostContextErrorCode::ResultUnknown {
                    eprintln!(
                        "Look up the original request with host info --request-id and --operation."
                    );
                }
            } else {
                eprintln!("Error: {error:?}");
            }
            if let Some(suggestions) = cli_host_suggestions(&error) {
                let lookup = if error.is::<agent2ssh::host_suggestions::RemoteUnknownHost>() {
                    "agent2ssh --daemon <alias> host list"
                } else {
                    "agent2ssh host list"
                };
                eprintln!("Hint: {}", suggestions.hint_with_lookup(lookup));
            }
            if json_requested(std::env::args_os().skip(1)) {
                println!("{}", failure_json(&error));
            }
            std::process::ExitCode::from(1)
        }
    }
}

/// Whether the command line asks for JSON output: `--json` anywhere before a
/// literal `--`. Every subcommand that has a `--json` flag has its own, so this
/// reads the arguments rather than the parsed command — the failure may be one
/// that clap never saw.
fn json_requested(args: impl Iterator<Item = std::ffi::OsString>) -> bool {
    for arg in args {
        if arg == "--" {
            return false;
        }
        if arg == "--json" {
            return true;
        }
    }
    false
}

/// The failure object printed on stdout under `--json`.
///
/// `{"ok": false, "error": {"code", "message"}}`. The code is the same one the
/// MCP server reports (`host_not_found`, `command_blocked`, `force_required`,
/// `timeout`, ...), from `agent2ssh::error_codes::code_for_message`; the message
/// is the whole cause chain. Successful output is not wrapped, so existing
/// consumers keep working: a result is a failure when `ok` is `false`.
fn cli_host_suggestions(
    error: &anyhow::Error,
) -> Option<agent2ssh::host_suggestions::HostSuggestions> {
    if let Some(error) = error.downcast_ref::<agent2ssh::host_suggestions::RemoteUnknownHost>() {
        return Some(error.suggestions.clone());
    }
    // Only in-process host resolution is allowed to consult the local store.
    // A remote daemon's error must not list aliases on this machine.
    if let Some(error) = error.downcast_ref::<agent2ssh::host_suggestions::UnknownHost>() {
        return Some(agent2ssh::host_suggestions::local_suggestions(&error.name));
    }
    if let Some(error) = error.downcast_ref::<agent2ssh::ExecFailure>() {
        if error.code() == "host_not_found" {
            return Some(agent2ssh::host_suggestions::local_suggestions(&error.host));
        }
    }
    None
}

fn failure_json(error: &anyhow::Error) -> String {
    if let Some(failure) = error.downcast_ref::<webdav_v2_cli::Failure>() {
        return serde_json::json!({"ok": false, "error": failure}).to_string();
    }
    if let Some(failure) = error.downcast_ref::<agent2ssh::host_context::HostContextError>() {
        return serde_json::json!({"error": failure}).to_string();
    }
    let message = format!("{error:#}");
    let mut detail = serde_json::json!({"code":agent2ssh::error_codes::code_for_message(&message),"message":message});
    if let Some(failure) = error.downcast_ref::<LocalProgramError>() {
        detail["code"] = serde_json::json!(failure.code.as_str());
        detail["details"] = serde_json::to_value(failure).unwrap_or_default();
    } else if let Some(failure) = error.downcast_ref::<privileged_task_client::TaskError>() {
        detail = serde_json::json!({"code":failure.code,"message":failure.message,"hint":failure.hint,"details":failure.details});
    } else if let Some(failure) = error.downcast_ref::<agent2ssh::ExecFailure>() {
        detail["code"] = serde_json::json!(failure.code());
        detail["details"] = serde_json::to_value(failure).unwrap_or_default();
    } else if let Some(failure) = error.downcast_ref::<agent2ssh::SftpOperationError>() {
        detail["code"] = serde_json::json!(failure.code());
        detail["details"] = serde_json::to_value(failure).unwrap_or_default();
    } else if let Some(timeout) = error.downcast_ref::<agent2ssh::ExecTimedOut>() {
        detail["details"] = serde_json::json!({"stdout":timeout.stdout,"stderr":timeout.stderr,"truncated":timeout.truncated,"dropped_bytes":timeout.dropped_bytes,"process_stopped":timeout.process_stopped,"outcome_unknown":!timeout.process_stopped});
    }
    if error.is::<agent2ssh::netcatty_import::ImportPlanChanged>() {
        detail["code"] = serde_json::json!("import_plan_changed");
    }
    if let Some(suggestions) = cli_host_suggestions(error) {
        detail["host_suggestions"] = serde_json::json!(suggestions);
    }
    serde_json::to_string_pretty(&serde_json::json!({"ok":false,"error":detail}))
        .unwrap_or_else(|_| r#"{"ok":false}"#.to_string())
}

fn read_management_json<T: serde::de::DeserializeOwned>() -> Result<T> {
    use std::io::{IsTerminal, Read};
    const MAX_BYTES: usize = 64 * 1024;
    let stdin = std::io::stdin();
    anyhow::ensure!(
        !stdin.is_terminal(),
        "provide the confirmed JSON request through stdin"
    );
    let mut bytes = Vec::new();
    let result = stdin
        .lock()
        .take(MAX_BYTES as u64 + 1)
        .read_to_end(&mut bytes);
    let parsed = if result.is_ok() && bytes.len() <= MAX_BYTES {
        serde_json::from_slice(&bytes).ok()
    } else {
        None
    };
    bytes.fill(0);
    parsed.context("invalid daemon management request")
}

/// The text `--stdin-file` names: a file, or `-` for this process's own stdin.
///
/// UTF-8 text only — the request carries stdin as a string — and a terminal is
/// refused rather than waited on, since a human at a prompt who typed
/// `--stdin-file -` by mistake would otherwise sit there with no idea why.
fn read_stdin_source(path: &str) -> Result<String> {
    use std::io::{IsTerminal, Read};
    let bytes = if path == "-" {
        let mut stdin = std::io::stdin();
        if stdin.is_terminal() {
            anyhow::bail!(
                "--stdin-file - reads this process's stdin, which is a terminal; \
                 pipe or redirect input into agent2ssh, or name a file"
            );
        }
        let mut buf = Vec::new();
        stdin
            .read_to_end(&mut buf)
            .context("failed to read stdin")?;
        buf
    } else {
        std::fs::read(path).with_context(|| format!("failed to read --stdin-file {path}"))?
    };
    String::from_utf8(bytes).map_err(|_| {
        anyhow::anyhow!("--stdin-file {path} is not UTF-8 text; binary input is not supported")
    })
}

fn run() -> Result<()> {
    // Everything below runs on a larger stack than the process's main thread
    // gets. Building the clap command tree is itself deep enough to overflow
    // the 1 MiB default Windows main-thread stack in an unoptimized build, and
    // dynamic completion builds it before anything else runs. Configuring
    // Tokio's worker stack alone is insufficient too, because
    // Runtime::block_on polls the future on the calling thread, which needs the
    // room for the unoptimized clap-generated state machine.
    const CLI_STACK_SIZE: usize = 8 * 1024 * 1024;
    std::thread::Builder::new()
        .name("agent2ssh-cli".to_string())
        .stack_size(CLI_STACK_SIZE)
        .spawn(|| {
            // Dynamic shell completion must run before normal startup. In
            // particular, it must not migrate secrets, create ~/.agent2ssh, or
            // start the daemon.
            clap_complete::CompleteEnv::with_factory(Cli::command)
                .bin("agent2ssh")
                .completer("agent2ssh")
                .complete();

            let runtime = tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .thread_stack_size(CLI_STACK_SIZE)
                .build()?;
            runtime.block_on(async_main())
        })?
        .join()
        .map_err(|_| anyhow::anyhow!("CLI runtime thread panicked"))?
}

async fn async_main() -> Result<()> {
    agent2ssh::install_panic_hook("cli");
    agent2ssh::seed_trace_id_from_env();
    let cli = Cli::parse();

    if let Commands::Completions { shell } = &cli.command {
        print_completion_registration(*shell)?;
        return Ok(());
    }

    // V2 uses the selected daemon's store. V1 decryption works entirely
    // offline, including when the CLI's local store does not yet exist.
    if let Commands::Webdav { command } = cli.command {
        return match command {
            WebDavCommands::V2(options) => options.run(cli.daemon.as_deref()).await,
            WebDavCommands::Legacy(command) | WebDavCommands::Compatible(command) => {
                run_legacy_webdav(command, cli.daemon.as_deref()).await
            }
        };
    }

    if let Commands::LocalEnvironments {
        command:
            LocalEnvironmentsCommands::Edit {
                expected_config_dir,
                json: true,
            },
    } = &cli.command
    {
        use agent2ssh::local_environments::editor;
        anyhow::ensure!(cli.daemon.is_none(), "environment editing is local only");
        let request = serde_json::from_reader(std::io::Read::take(std::io::stdin(), 1024 * 1024))?;
        let receipt = match editor::edit(expected_config_dir, request) {
            Ok(snapshot) => serde_json::json!({"ok": true, "snapshot": snapshot}),
            Err(error) => serde_json::json!({
                "ok": false,
                "code": error.code(),
                "message": format!("{error:#}")
            }),
        };
        println!("{}", receipt);
        return Ok(());
    }

    if let Commands::LocalEnvironments {
        command:
            LocalEnvironmentsCommands::Inspect {
                host,
                launch,
                probe_version,
                json,
            },
    } = cli.command
    {
        let alias = cli.daemon.as_deref().unwrap_or("localhost");
        let launch = cli_local_launch_context(alias, launch)?;
        require_local_daemon_capabilities(alias, [Some(LOCAL_ENVIRONMENT_INFO_CAPABILITY), None])
            .await?;
        let route = "/local-environments";
        let response = remote_config_request(alias, reqwest::Method::GET, route)?
            .query(&[
                ("host", host.as_str()),
                (
                    "probe_version",
                    if probe_version { "true" } else { "false" },
                ),
            ])
            .query(&launch)
            .send()
            .await?;
        let info = local_shell_daemon_response(response, route).await?;
        if json {
            println!("{}", serde_json::to_string_pretty(&info)?);
        } else {
            println!(
                "{} ({}, {})",
                host,
                info["shell_style"].as_str().unwrap_or("?"),
                info["config_source"].as_str().unwrap_or("?")
            );
            println!(
                "  Program  {} ({})",
                info["program"].as_str().unwrap_or("?"),
                info["program_source"].as_str().unwrap_or("?")
            );
            println!(
                "  Profile  {}",
                info["profile_mode"].as_str().unwrap_or("?")
            );
            println!(
                "  Launcher directory  {} ({})",
                info["launcher_directory"].as_str().unwrap_or("?"),
                info["directory_source"].as_str().unwrap_or("?")
            );
            if let Some(distro) = info["distribution"].as_str() {
                println!("  WSL distribution  {distro}");
            }
            if let Some(directory) = info["wsl_directory"].as_str() {
                println!(
                    "  WSL directory  {directory} ({})",
                    info["wsl_directory_namespace"].as_str().unwrap_or("?")
                );
            }
            if probe_version {
                println!(
                    "  Version  {}",
                    info["version"].as_str().unwrap_or("unknown")
                );
            }
            if let Some(candidates) = info["candidates"].as_array() {
                for candidate in candidates {
                    if candidate["shell"]["path"] != info["program"] {
                        println!(
                            "  Candidate  {} ({})",
                            candidate["shell"]["path"].as_str().unwrap_or("?"),
                            candidate["source"].as_str().unwrap_or("?")
                        );
                    }
                }
            }
        }
        return Ok(());
    }

    if let Commands::AuditMaintenance {
        action,
        expected_config_dir,
        confirm: true,
        json,
    } = &cli.command
    {
        anyhow::ensure!(cli.daemon.is_none(), "audit maintenance is local only");
        let configured = agent2ssh::store::config_dir()?.canonicalize()?;
        anyhow::ensure!(
            expected_config_dir.is_absolute() && configured == *expected_config_dir,
            "the confirmed audit config directory does not match the current config directory"
        );
        let changed = match action {
            AuditMaintenanceAction::Rotate => agent2ssh::store::rotate_audit_now()?,
            AuditMaintenanceAction::Clear => agent2ssh::store::clear_audit_with_result()?,
        };
        if *json {
            println!("{}", serde_json::json!({"ok": true, "changed": changed}));
        } else if changed {
            println!("Audit files updated in {}", configured.display());
        } else {
            println!("No audit history to update in {}", configured.display());
        }
        return Ok(());
    }

    if let Commands::Daemon { command } = &cli.command {
        match command {
            DaemonCommands::Registry { command } => {
                anyhow::ensure!(cli.daemon.is_none(), "registry editing is local only");
                use agent2ssh::remote::{edit_remote_registry, remote_registry_snapshot};
                let result = match command {
                    RemoteRegistryCommands::List => match remote_registry_snapshot() {
                        Ok(snapshot) => serde_json::json!({"ok": true, "snapshot": snapshot}),
                        Err(error) => serde_json::json!({"ok": false, "error": error}),
                    },
                    RemoteRegistryCommands::Apply => {
                        match edit_remote_registry(read_management_json()?) {
                            Ok(()) => serde_json::json!({"ok": true}),
                            Err(error) => serde_json::json!({"ok": false, "error": error}),
                        }
                    }
                };
                println!("{}", result);
                return Ok(());
            }
            #[cfg(target_os = "macos")]
            DaemonCommands::Lifecycle { command } => {
                anyhow::ensure!(cli.daemon.is_none(), "daemon lifecycle is local only");
                use agent2ssh::daemon_control::{apply_local_lifecycle, local_lifecycle_status};
                let result = match command {
                    LocalLifecycleCommands::Status => {
                        serde_json::to_value(local_lifecycle_status()?)?
                    }
                    LocalLifecycleCommands::Stop => {
                        serde_json::to_value(apply_local_lifecycle(read_management_json()?, None))?
                    }
                    LocalLifecycleCommands::Restart => {
                        serde_json::to_value(apply_local_lifecycle(
                            read_management_json()?,
                            Some(&daemon_binary_path()?),
                        ))?
                    }
                };
                println!("{}", result);
                return Ok(());
            }
            _ => {}
        }
    }

    // A preview must see the state that the operator is reviewing. Do
    // this before any opportunistic credential migration at normal startup.
    if let Commands::Secrets {
        command:
            SecretsCommands::Retag {
                password_stdin,
                confirm,
                json,
                expected_revision,
            },
    } = &cli.command
    {
        anyhow::ensure!(cli.daemon.is_none(), "retag is local only");
        if *confirm {
            if *password_stdin {
                let password = read_redirected_host_secret()?;
                agent2ssh::secrets::unlock_with_intent(
                    &password,
                    agent2ssh::secrets::UnlockIntent::Unlock,
                )
                .map_err(|_| {
                    anyhow::anyhow!("credential store is locked; check the legacy password")
                })?;
            }
            let message = agent2ssh::retag::apply_reviewed(expected_revision.as_deref())?;
            if *json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(
                        &serde_json::json!({"applied":true,"message":message})
                    )?
                );
            } else {
                println!("{message}");
            }
        } else if *json {
            let (scan, revision) = agent2ssh::retag::reviewed_preview()?;
            let mut report = serde_json::to_value(scan)?;
            report["revision"] = serde_json::json!(revision);
            println!("{}", serde_json::to_string_pretty(&report)?);
        } else {
            print!(
                "{}",
                agent2ssh::retag::describe(&agent2ssh::retag::preview()?)
            );
        }
        return Ok(());
    }

    // The managed task client only uses the configured daemon.
    match &cli.command {
        Commands::Exec {
            host,
            command,
            json,
            timeout_secs,
            reason,
            change_id,
            managed,
            ..
        } if managed.privileged => {
            let request = agent2ssh::privilege_contract::PrivilegedTaskRequestV1 {
                host: host.clone(),
                command: command.clone(),
                request_id: String::new(),
                method: Default::default(),
                timeout_secs: *timeout_secs,
                required_output_mode: None,
                reason: reason.clone(),
                change_id: change_id.clone(),
                side_effect: None,
            };
            return managed.run(cli.daemon.as_deref(), request, *json).await;
        }
        Commands::Task { command } => return command.run(cli.daemon.as_deref()).await,
        _ => {}
    }

    // K1: best-effort one-shot migration of any legacy plaintext passwords into
    // the app-managed encrypted store. No-op once clean; never blocks startup
    // on failure.
    if let Err(e) = agent2ssh::migrate_plaintext_secrets() {
        eprintln!("warning: secret migration skipped: {e}");
    }

    // Default event subscriber: print anomaly/approval/gate-rejected events to
    // stderr so CLI users see them even when running exec/multi-exec (the
    // `agent2ssh events` subcommand is for full streaming; this is for visibility
    // into safety-relevant events during normal operations). Suppress with
    // AGENT2SSH_QUIET=1. The `events` subcommand keeps its own subscriber and
    // doesn't need this one — it would just duplicate output.
    if !matches!(cli.command, Commands::Events { .. }) {
        spawn_default_event_subscriber();
    }

    let daemon_alias = cli.daemon.clone();

    match cli.command {
        Commands::Completions { .. }
        | Commands::AuditMaintenance { .. }
        | Commands::Task { .. }
        | Commands::LocalEnvironments { .. } => {
            unreachable!("handled before CLI startup")
        }
        Commands::KnownHosts { command } => match command {
            KnownHostsCommands::Import { path } => {
                let summary = import_known_hosts_from_ssh(path.as_deref())?;
                println!(
                    "imported {} host(s), skipped {} (hashed or conflicting)",
                    summary.imported, summary.skipped
                );
            }
            KnownHostsCommands::Forget { host, port, json } => {
                let removed = remove_system_known_host(&host, port)?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({
                            "host": host,
                            "port": port,
                            "removed": removed,
                        }))?
                    );
                } else if removed == 0 {
                    // `ssh-keygen -R` is idempotent and exits 0 on a miss, so
                    // this is a report, not an error. But "no line matched" and
                    // "a line is there and this cannot read it" print the same
                    // sentence today, and the second one is the case a user will
                    // hit after `HashKnownHosts yes` — the entry is present, the
                    // removal silently did nothing, and the message says nothing
                    // matched. Naming the hashed form is what makes the second
                    // case diagnosable without opening the file.
                    println!(
                        "no known_hosts entry matched {host} (port {port}); entries stored in \
                         the hashed form (|1|…) cannot be matched by name"
                    );
                } else {
                    let noun = if removed == 1 { "entry" } else { "entries" };
                    println!("removed {removed} known_hosts {noun} for {host} (port {port})");
                }
            }
        },
        Commands::Host { command } => match command {
            HostCommands::Info(command) => command.run(daemon_alias.as_deref()).await?,
            HostCommands::Profile { command } => command.run(daemon_alias.as_deref()).await?,
            HostCommands::Memory { command } => command.run(daemon_alias.as_deref()).await?,
            HostCommands::List {
                env,
                role,
                owner,
                tag,
                json,
            } => {
                let filter = HostFilter {
                    env,
                    role,
                    owner,
                    tag,
                };
                let remote = daemon_alias
                    .as_deref()
                    .filter(|alias| *alias != "localhost");
                let hosts: Vec<_> = if let Some(alias) = remote {
                    let (url, token, scope) = get_daemon_with_scope(alias)?;
                    let token =
                        token.ok_or_else(|| anyhow::anyhow!("no token for daemon '{alias}'"))?;
                    let hosts = agent2ssh::remote::remote_hosts(&url, &token)
                        .await?
                        .into_iter()
                        .filter(|host| {
                            scope.as_ref().is_none_or(|scope| {
                                agent2ssh::remote::daemon_scope_allows_host(
                                    scope, &host.name, &host.tags,
                                )
                            })
                        })
                        .collect();
                    filter_hosts(hosts, &filter)
                } else {
                    list_hosts_filtered_core(&filter)?
                }
                .into_iter()
                .map(HostProfile::redacted_for_transport)
                .collect();
                let summaries =
                    host_context_client::list_summaries(daemon_alias.as_deref(), &hosts).await;
                if json {
                    let payload = host_context_client::list_payload(&hosts, &summaries)?;
                    println!("{}", serde_json::to_string_pretty(&payload)?);
                } else if hosts.is_empty() {
                    match remote {
                        Some(alias) => println!("No hosts configured on daemon '{alias}'."),
                        None => println!("No hosts configured."),
                    }
                } else {
                    for host in hosts {
                        let summary = summaries.get(&host.name);
                        print_host_row(&host, summary);
                    }
                }
            }
            HostCommands::Add {
                name,
                host,
                user,
                port,
                key,
                password,
                password_stdin,
                passphrase,
                passphrase_stdin,
                jump,
                risk_override,
                tags,
                env,
                role,
                owner,
                init_command,
                json,
            } => {
                let risk_override = risk_override.and_then(|s| match s.to_lowercase().as_str() {
                    "low" => Some(RiskLevel::Low),
                    "medium" => Some(RiskLevel::Medium),
                    "high" => Some(RiskLevel::High),
                    "blocked" => Some(RiskLevel::Blocked),
                    _ => None,
                });
                let stdin_secret = if password_stdin || passphrase_stdin {
                    let value = read_redirected_host_secret()?;
                    Some(value)
                } else {
                    None
                };
                let host_profile = HostProfile {
                    ai_allowed: true,
                    name,
                    host,
                    user,
                    port,
                    key_path: key,
                    su_password: None,
                    password: if password_stdin {
                        stdin_secret.as_ref().map(|s| s.to_string())
                    } else {
                        clean_optional(password)
                    },
                    jump_host: jump,
                    proxy_id: None,
                    risk_override,
                    tags: tags.unwrap_or_default(),
                    group: agent2ssh::default_host_group(),
                    env: clean_optional(env),
                    role: clean_optional(role),
                    owner: clean_optional(owner),
                    init_command: clean_optional(init_command),
                    passphrase: if passphrase_stdin {
                        stdin_secret.as_ref().map(|s| s.to_string())
                    } else {
                        clean_optional(passphrase)
                    },
                };
                let profile = if password_stdin || passphrase_stdin {
                    agent2ssh::add_host_core_without_plaintext_password(host_profile)?
                } else {
                    add_host_core(host_profile)?
                }
                .redacted_for_transport();
                if json {
                    println!("{}", serde_json::to_string_pretty(&profile)?);
                } else {
                    println!("Saved host '{}'.", profile.name);
                }
            }
            HostCommands::Rm { name, json } => {
                remove_host_core(&name)?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({ "removed": name }))?
                    );
                } else {
                    println!("Removed host '{name}'.");
                }
            }
            HostCommands::ImportConfig { path, json } => {
                let added = import_ssh_config_core(path.as_deref())?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&added)?);
                } else if added.is_empty() {
                    println!("No new hosts imported (all aliases already exist).");
                } else {
                    println!("Imported {} host(s):", added.len());
                    for h in &added {
                        println!("  {} → {}:{}", h.name, h.host, h.port.unwrap_or(22));
                    }
                }
            }
            HostCommands::ImportNetcatty {
                path,
                dry_run,
                service,
                skip_credentials,
                incremental,
                expected_plan,
                select,
                overwrite_conflict,
                copy_conflict,
                json,
            } => {
                let options = agent2ssh::netcatty_import::ImportOptions {
                    service,
                    local_state: None,
                    dry_run,
                    skip_credentials,
                    incremental,
                    expected_plan,
                    selected_indices: select,
                    overwrite_conflicts: overwrite_conflict,
                    copy_conflicts: copy_conflict,
                };
                let report = agent2ssh::netcatty_import::import_netcatty_core(
                    std::path::Path::new(&path),
                    &options,
                )?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&report)?);
                } else {
                    let prefix = if report.dry_run { "[dry run] " } else { "" };
                    println!(
                        "{prefix}hosts: {} imported, {} skipped (already present), {} renamed",
                        report.hosts_imported.len(),
                        report.hosts_skipped_existing.len(),
                        report.hosts_renamed.len()
                    );
                    println!(
                        "{prefix}updates: {}, conflicts: {}, failed: {}, not selected: {}",
                        report.hosts_updated.len(),
                        report.hosts_conflicts.len(),
                        report.hosts_failed.len(),
                        report.hosts_not_selected.len()
                    );
                    if report.dry_run {
                        println!("plan token: {}", report.plan_token);
                    }
                    for entry in &report.hosts_dispositions {
                        println!(
                            "  #{} {} → {} [{}] {}",
                            entry.record_index,
                            entry.source_label,
                            entry.alias,
                            entry.disposition,
                            entry.reason
                        );
                        if let Some(target) = &entry.target {
                            println!(
                                "    target: {}@{}:{} · group: {}",
                                target.username.as_deref().unwrap_or("default"),
                                target.hostname,
                                target.port,
                                target.group
                            );
                            if let Some(path) = &target.key_path {
                                println!("    key: {path}");
                            }
                            if let Some(jump) = &target.jump_alias {
                                println!("    jump: {jump}");
                            }
                            if let Some(proxy) = &target.proxy_id {
                                println!("    proxy: {proxy}");
                            }
                        }
                        if !entry.changes.is_empty() {
                            println!("    fields: {}", entry.changes.join(", "));
                        }
                    }
                    if !report.hosts_renamed.is_empty() {
                        for (from, to) in &report.hosts_renamed {
                            println!("  renamed {from} → {to} (alias occupied)");
                        }
                    }
                    println!(
                        "{prefix}keys: {} written, {} skipped",
                        report.keys_written.len(),
                        report.keys_skipped_existing.len()
                    );
                    println!(
                        "{prefix}snippets: {} imported, {} skipped",
                        report.snippets_imported.len(),
                        report.snippets_skipped_existing.len()
                    );
                    if report.passwords_sealed > 0 {
                        println!(
                            "{prefix}passwords sealed into the credential store: {}",
                            report.passwords_sealed
                        );
                    }
                    if report.jump_hosts_linked > 0 {
                        println!("{prefix}jump hosts linked: {}", report.jump_hosts_linked);
                    }
                    if !report.warnings.is_empty() {
                        println!("{prefix}warnings:");
                        for warning in &report.warnings {
                            println!("  - {warning}");
                        }
                    }
                    if !report.forwards_not_imported.is_empty() {
                        println!(
                            "{prefix}port forwards are not stored in configuration; recreate with:"
                        );
                        for command in &report.forwards_not_imported {
                            println!("  {command}");
                        }
                    }
                }
            }
            HostCommands::Open { name, cols, rows } => {
                run_interactive_terminal(&name, cols, rows)?;
            }
        },
        Commands::Exec {
            host,
            command,
            json,
            force,
            timeout_secs,
            stdin,
            stdin_file,
            max_output_bytes,
            plan,
            reason,
            change_id,
            managed: _,
        } => {
            // --plan: show execution plan without running
            if plan {
                let plan_result = preview_exec(&host, &command, timeout_secs).await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&plan_result)?);
                } else {
                    print_exec_plan(&plan_result);
                }
                return Ok(());
            }

            // Read before anything connects: a missing file or a terminal on
            // stdin is the caller's mistake, and should not cost a handshake.
            let stdin = match stdin_file {
                Some(path) => Some(read_stdin_source(&path)?),
                None => stdin,
            };
            let mut req = ExecRequest {
                host,
                command,
                force,
                timeout_secs,
                stdin,
                max_output_bytes,
                reason,
                change_id,
                side_effect: None,
                source: Some(source_from_transport()),
            };

            // If --daemon is set and remote, forward via HTTP
            if let Some(ref alias) = daemon_alias {
                if alias != "localhost" {
                    let (url, token, scope) = get_daemon_with_scope(alias)?;
                    let local_tags = cli_host_tags(&req.host);
                    let token_val =
                        token.ok_or_else(|| anyhow::anyhow!("no token for daemon '{alias}'"))?;
                    let remote_tags = tags_for_remote_scope_check(
                        &scope, &url, &token_val, &req.host, local_tags,
                    )
                    .await?;
                    check_daemon_scope(&scope, &req.host, &remote_tags, &req.command)
                        .map_err(anyhow::Error::msg)?;
                    let client = reqwest::Client::builder()
                        .timeout(std::time::Duration::from_secs(
                            req.timeout_secs.unwrap_or(60) + 10,
                        ))
                        .build()?;
                    let resp = client
                        .post(format!("{}/exec", url.trim_end_matches('/')))
                        .bearer_auth(&token_val)
                        .json(&req)
                        .send()
                        .await?;
                    if !resp.status().is_success() {
                        let body = resp.text().await.unwrap_or_default();
                        let decoded =
                            serde_json::from_str::<serde_json::Value>(&body).unwrap_or_default();
                        let message = decoded["error"].as_str().unwrap_or(&body);
                        if decoded["timed_out"] != true
                            && agent2ssh::host_suggestions::is_host_not_found(
                                decoded["code"].as_str(),
                                message,
                            )
                        {
                            let suggestions = agent2ssh::host_suggestions::remote_suggestions(
                                &client,
                                &url,
                                &token_val,
                                &req.host,
                                |host| {
                                    scope.as_ref().is_none_or(|scope| {
                                        agent2ssh::remote::daemon_scope_allows_host(
                                            scope, &host.name, &host.tags,
                                        )
                                    })
                                },
                            )
                            .await;
                            let message = format!("unknown host profile: {}", req.host);
                            if json {
                                let mut detail =
                                    serde_json::json!({"code":"host_not_found","message":message});
                                if let Some(suggestions) = suggestions {
                                    detail["host_suggestions"] = serde_json::json!(suggestions);
                                }
                                println!(
                                    "{}",
                                    serde_json::to_string_pretty(
                                        &serde_json::json!({"ok":false,"error":detail})
                                    )?
                                );
                            } else {
                                eprintln!("Remote daemon error: {message}");
                                if let Some(suggestions) = suggestions {
                                    eprintln!(
                                        "{}",
                                        suggestions.hint_with_lookup(&format!(
                                            "agent2ssh --daemon {alias} host list"
                                        ))
                                    );
                                } else {
                                    eprintln!("List hosts on the configured remote daemon.");
                                }
                            }
                        } else {
                            eprintln!("Remote daemon error: {body}");
                        }
                        std::process::exit(1);
                    }
                    let result: agent2ssh::types::ExecResult = resp.json().await?;
                    if json {
                        println!("{}", serde_json::to_string_pretty(&result)?);
                    } else {
                        print!("{}", result.stdout);
                        eprint!("{}", result.stderr);
                        std::process::exit(result.exit_code.unwrap_or(1));
                    }
                    return Ok(());
                }
            }

            if json {
                authorize_local_exec_request(&mut req).await?;
                let result = exec_ssh_core(req).await?;
                println!("{}", serde_json::to_string_pretty(&result)?);
            } else {
                let risk = authorize_local_exec_request(&mut req).await?;
                let risk_label = match risk {
                    RiskLevel::Low => "",
                    RiskLevel::Medium => " [risk: medium]",
                    RiskLevel::High => " [risk: high]",
                    RiskLevel::Blocked => " [risk: BLOCKED]",
                };
                if !risk_label.is_empty() {
                    eprintln!("agent2ssh:{}", risk_label);
                }
                let result = exec_ssh_core(req).await?;
                print!("{}", result.stdout);
                eprint!("{}", result.stderr);
                std::process::exit(result.exit_code.unwrap_or(1));
            }
        }
        Commands::ExecMulti {
            hosts,
            command,
            json,
            force,
            timeout_secs,
            tags,
            plan,
            concurrency,
            max_failures,
            batch_size,
            pause_secs,
            compare,
            reason,
            change_id,
        } => {
            // --plan: show execution plan without running
            if plan {
                let plan_result = preview_exec_multi(hosts, &command, tags, timeout_secs).await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&plan_result)?);
                } else {
                    print_exec_plan(&plan_result);
                }
                return Ok(());
            }

            // Check if any strategy options are set
            let has_strategy = concurrency.is_some()
                || max_failures.is_some()
                || batch_size.is_some()
                || pause_secs.is_some();
            let source = source_from_transport();
            let approved_hosts = authorize_local_exec_targets(
                &hosts,
                &tags,
                &command,
                force,
                reason.clone(),
                change_id.clone(),
                &source,
            )
            .await?;

            if has_strategy {
                let strategy = BatchStrategy {
                    concurrency,
                    max_failures,
                    batch_size,
                    pause_between_batches_secs: pause_secs,
                };
                let batch_result = exec_multi_with_strategy(ExecMultiBatchRequest {
                    request: ExecMultiRequest {
                        hosts,
                        command,
                        force,
                        approved_hosts: approved_hosts.clone(),
                        timeout_secs,
                        tags,
                        reason,
                        change_id,
                        source: Some(source),
                    },
                    strategy: Some(strategy),
                })
                .await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&batch_result)?);
                } else {
                    for r in &batch_result.results {
                        match &r.result {
                            Some(res) => println!(
                                "[{}] exit={:?} {}ms\n{}",
                                r.host,
                                res.exit_code,
                                res.duration_ms,
                                res.stdout.trim_end()
                            ),
                            None => eprintln!(
                                "[{}] ERROR: {}",
                                r.host,
                                r.error.as_deref().unwrap_or("unknown")
                            ),
                        }
                    }
                    println!(
                        "\n--- Batch Summary ---\n\
                         Total: {} | Success: {} | Failed: {} | Skipped: {}\n\
                         Batches: {} | Stopped early: {} | Duration: {}ms",
                        batch_result.total_hosts,
                        batch_result.successful,
                        batch_result.failed,
                        batch_result.skipped,
                        batch_result.batches_executed,
                        batch_result.stopped_early,
                        batch_result.total_duration_ms,
                    );
                }
                if compare {
                    let comparison = compare_exec_results(&batch_result.results);
                    if json {
                        println!("{}", serde_json::to_string_pretty(&comparison)?);
                    } else {
                        print_comparison(&comparison);
                    }
                }
            } else {
                let results = exec_multi_core(ExecMultiRequest {
                    hosts,
                    command,
                    force,
                    approved_hosts,
                    timeout_secs,
                    tags,
                    reason,
                    change_id,
                    source: Some(source),
                })
                .await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&results)?);
                } else {
                    for r in &results {
                        match &r.result {
                            Some(res) => println!(
                                "[{}] exit={:?} {}ms\n{}",
                                r.host,
                                res.exit_code,
                                res.duration_ms,
                                res.stdout.trim_end()
                            ),
                            None => eprintln!(
                                "[{}] ERROR: {}",
                                r.host,
                                r.error.as_deref().unwrap_or("unknown")
                            ),
                        }
                    }
                }
                if compare {
                    let comparison = compare_exec_results(&results);
                    if json {
                        println!("{}", serde_json::to_string_pretty(&comparison)?);
                    } else {
                        print_comparison(&comparison);
                    }
                }
            }
        }
        Commands::Sftp { command } => match command {
            SftpCommands::Read {
                host,
                path,
                offset,
                max_bytes,
                tail_bytes,
                tail_lines,
                start_line,
                line_count,
                timeout_secs,
            } => {
                let source = source_from_transport();
                authorize_local_operation(&host, &format!("sftp read {path}"), false, &source)
                    .await?;
                let result = agent2ssh::core::sftp_read_content_core(
                    agent2ssh::types::SftpReadRequest {
                        host,
                        path,
                        offset,
                        max_bytes,
                        timeout_secs,
                        tail_bytes,
                        tail_lines,
                        start_line,
                        line_count,
                    },
                    Some(source),
                )
                .await?;
                println!("{}", serde_json::to_string(&result)?);
            }
            SftpCommands::Write {
                host,
                path,
                expected_sha256,
                append,
                verify,
                timeout_secs,
            } => {
                use base64::Engine;
                use std::io::Read;
                let source = source_from_transport();
                authorize_local_operation(&host, &format!("sftp write {path}"), false, &source)
                    .await?;
                let cap = agent2ssh::types::SFTP_CONTENT_MAX_BYTES;
                let mut data = Vec::new();
                std::io::stdin()
                    .take(cap as u64 + 1)
                    .read_to_end(&mut data)?;
                if data.len() > cap {
                    return Err(anyhow::anyhow!("content exceeds the {cap}-byte limit"));
                }
                let result = agent2ssh::core::sftp_write_content_core(
                    agent2ssh::types::SftpWriteRequest {
                        host,
                        path,
                        content_base64: base64::engine::general_purpose::STANDARD.encode(&data),
                        expected_sha256,
                        timeout_secs,
                        append,
                        verify,
                    },
                    Some(source),
                )
                .await?;
                println!("{}", serde_json::to_string(&result)?);
            }

            SftpCommands::File {
                host,
                action,
                path,
                target_path,
                mode,
                pattern,
                limit,
                timeout_secs,
            } => {
                let action: agent2ssh::types::SftpFileAction =
                    serde_json::from_value(serde_json::json!(action))?;
                let mode = mode
                    .map(|mode| u32::from_str_radix(mode.trim_start_matches("0o"), 8))
                    .transpose()?;
                let request = agent2ssh::types::SftpFileRequest {
                    host,
                    action,
                    path,
                    target_path,
                    mode,
                    pattern,
                    limit,
                    timeout_secs,
                };
                let source = source_from_transport();
                authorize_local_operation(&request.host, &request.command(), false, &source)
                    .await?;
                println!(
                    "{}",
                    serde_json::to_string(
                        &agent2ssh::core::sftp_file_operation_core(request, Some(source)).await?
                    )?
                );
            }
            SftpCommands::Put {
                host,
                local,
                remote,
                resume,
                json,
            } => {
                let source = source_from_transport();
                let command = format!("sftp upload {} -> {}", local, remote);
                authorize_local_operation(&host, &command, false, &source).await?;
                let result = sftp_upload_core_with_source(
                    SftpUploadRequest {
                        host,
                        local_path: local,
                        remote_path: remote,
                        resume,
                        transfer_id: None,
                    },
                    Some(source),
                )
                .await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else {
                    println!(
                        "Uploaded '{}' → {}:{} ({}ms)",
                        result.local_path, result.host, result.remote_path, result.duration_ms
                    );
                }
            }
            SftpCommands::Get {
                host,
                remote,
                local,
                resume,
                json,
            } => {
                let source = source_from_transport();
                let command = format!("sftp download {} -> {}", remote, local);
                authorize_local_operation(&host, &command, false, &source).await?;
                let result = sftp_download_core_with_source(
                    SftpDownloadRequest {
                        host,
                        remote_path: remote,
                        local_path: local,
                        resume,
                        transfer_id: None,
                        max_mb: None,
                    },
                    Some(source),
                )
                .await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else {
                    println!(
                        "Downloaded {}:{} → '{}' ({}ms)",
                        result.host, result.remote_path, result.local_path, result.duration_ms
                    );
                }
            }
            SftpCommands::Ls {
                host,
                path,
                json,
                metadata,
                offset,
                limit,
            } => {
                let source = source_from_transport();
                let command = format!("sftp ls {}", path);
                authorize_local_operation(&host, &command, false, &source).await?;
                if metadata || offset.is_some() || limit.is_some() {
                    let page = agent2ssh::core::sftp_list_metadata(
                        agent2ssh::types::SftpMetadataRequest {
                            host,
                            path,
                            offset: offset.unwrap_or(0),
                            limit,
                            timeout_secs: None,
                        },
                        Some(source),
                    )
                    .await?;
                    println!("{}", serde_json::to_string_pretty(&page)?);
                } else {
                    let result = sftp_ls_core_with_source(&host, &path, None, Some(source)).await?;
                    if json {
                        println!("{}", serde_json::to_string_pretty(&result)?);
                    } else {
                        print!("{}", result.stdout);
                    }
                }
            }
            SftpCommands::Stat {
                host,
                path,
                json,
                metadata,
            } => {
                let source = source_from_transport();
                let command = format!("sftp stat {}", path);
                authorize_local_operation(&host, &command, false, &source).await?;
                if metadata {
                    let entry = agent2ssh::core::sftp_stat_metadata(
                        agent2ssh::types::SftpMetadataRequest {
                            host,
                            path,
                            offset: 0,
                            limit: None,
                            timeout_secs: None,
                        },
                        Some(source),
                    )
                    .await?;
                    println!("{}", serde_json::to_string_pretty(&entry)?);
                } else {
                    let result =
                        sftp_stat_core_with_source(&host, &path, None, Some(source)).await?;
                    if json {
                        println!("{}", serde_json::to_string_pretty(&result)?);
                    } else {
                        print!("{}", result.stdout);
                    }
                }
            }
            SftpCommands::Mkdir { host, path, json } => {
                let source = source_from_transport();
                let command = format!("sftp mkdir {}", path);
                authorize_local_operation(&host, &command, false, &source).await?;
                let result = sftp_mkdir_core_with_source(&host, &path, None, Some(source)).await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else if result.exit_code == Some(0) {
                    println!("Created directory '{path}' on {host}.");
                } else {
                    eprintln!("{}", result.stderr);
                    std::process::exit(result.exit_code.unwrap_or(1));
                }
            }
            SftpCommands::Rename {
                host,
                old,
                new,
                json,
            } => {
                let source = source_from_transport();
                // Must stay identical to the string `core::sftp_dir_operation_core`
                // records, so authorization and the audit entry agree.
                let command = format!("sftp rename {old} -> {new}");
                authorize_local_operation(&host, &command, false, &source).await?;
                let result =
                    sftp_rename_core_with_source(&host, &old, &new, None, Some(source)).await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else if result.exit_code == Some(0) {
                    println!("Renamed '{old}' to '{new}' on {host}.");
                } else {
                    eprintln!("{}", result.stderr);
                    std::process::exit(result.exit_code.unwrap_or(1));
                }
            }
            SftpCommands::Rm { host, path, json } => {
                let source = source_from_transport();
                let command = format!("sftp rm {path}");
                authorize_local_operation(&host, &command, false, &source).await?;
                let result =
                    sftp_remove_file_core_with_source(&host, &path, None, Some(source)).await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else if result.exit_code == Some(0) {
                    println!("Deleted '{path}' on {host}.");
                } else {
                    eprintln!("{}", result.stderr);
                    std::process::exit(result.exit_code.unwrap_or(1));
                }
            }
            SftpCommands::Rmdir { host, path, json } => {
                let source = source_from_transport();
                let command = format!("sftp rmdir {path}");
                authorize_local_operation(&host, &command, false, &source).await?;
                let result =
                    sftp_remove_dir_core_with_source(&host, &path, None, Some(source)).await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else if result.exit_code == Some(0) {
                    println!("Removed directory '{path}' on {host}.");
                } else {
                    eprintln!("{}", result.stderr);
                    std::process::exit(result.exit_code.unwrap_or(1));
                }
            }
            SftpCommands::RmRf { host, path, json } => {
                let source = source_from_transport();
                let command = format!("sftp rm-rf {path}");
                authorize_local_operation(&host, &command, false, &source).await?;
                let result =
                    sftp_remove_dir_all_core_with_source(&host, &path, None, Some(source)).await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else if result.exit_code == Some(0) {
                    println!("Removed '{path}' and everything inside it on {host}.");
                } else {
                    eprintln!("{}", result.stderr);
                    std::process::exit(result.exit_code.unwrap_or(1));
                }
            }
        },
        Commands::Session { command } => match command {
            SessionCommands::Open { host, json } => {
                let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
                let result: IdResponse = daemon_json(
                    client
                        .post(format!("{base_url}/sessions"))
                        .bearer_auth(token)
                        .json(&SessionOpenRequest { host: host.clone() }),
                )
                .await?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(
                            &serde_json::json!({ "session_id": result.id, "host": host })
                        )?
                    );
                } else {
                    println!("Session opened: {}", result.id);
                }
            }
            SessionCommands::Write { session_id, input } => {
                let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
                let _: serde_json::Value = daemon_json(
                    client
                        .post(format!("{base_url}/sessions/{session_id}/write"))
                        .bearer_auth(token)
                        .json(&SessionWriteRequest {
                            input,
                            source: source_from_transport(),
                        }),
                )
                .await?;
            }
            SessionCommands::Read {
                session_id,
                timeout_ms,
                json,
            } => {
                let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
                let result: OutputResponse = daemon_json(
                    client
                        .get(format!("{base_url}/sessions/{session_id}/read"))
                        .bearer_auth(token)
                        .query(&[("timeout_ms", timeout_ms)]),
                )
                .await?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(
                            &serde_json::json!({ "output": result.output })
                        )?
                    );
                } else {
                    print!("{}", result.output);
                }
            }
            SessionCommands::Close { session_id, json } => {
                let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
                let _: serde_json::Value = daemon_json(
                    client
                        .delete(format!("{base_url}/sessions/{session_id}"))
                        .bearer_auth(token),
                )
                .await?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({ "closed": session_id }))?
                    );
                } else {
                    println!("Session {session_id} closed.");
                }
            }
            SessionCommands::List { json } => {
                let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
                let sessions: Vec<SessionListItem> = daemon_json(
                    client
                        .get(format!("{base_url}/sessions"))
                        .bearer_auth(token),
                )
                .await?;
                if json {
                    let items: Vec<_> = sessions
                        .iter()
                        .map(|item| serde_json::json!({ "session_id": item.id, "host": item.host }))
                        .collect();
                    println!("{}", serde_json::to_string_pretty(&items)?);
                } else if sessions.is_empty() {
                    println!("No open sessions.");
                } else {
                    for item in &sessions {
                        println!("{}\t{}", item.id, item.host);
                    }
                }
            }
        },
        Commands::Forward { command } => match command {
            ForwardCommands::Add {
                host,
                direction,
                bind_port,
                target_host,
                target_port,
                via,
                json,
            } => {
                let dir = match direction.as_str() {
                    "local" => ForwardDirection::Local,
                    "remote" => ForwardDirection::Remote,
                    other => {
                        return Err(anyhow::anyhow!(
                            "direction must be 'local' or 'remote', got '{}'",
                            other
                        ))
                    }
                };
                let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
                let mut request = client
                    .post(format!("{base_url}/forwards"))
                    .bearer_auth(token);
                if let Some(ref v) = via {
                    request = request.query(&[("via", v)]);
                }
                let rule: ForwardRule = daemon_json(request.json(&ForwardRule {
                    id: uuid::Uuid::new_v4(),
                    host,
                    direction: dir,
                    bind_port,
                    target_host,
                    target_port,
                    name: None,
                    group_id: None,
                    via: None,
                }))
                .await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&rule)?);
                } else {
                    println!(
                        "Forward {} started: {}:{} → {}:{} (id={})",
                        rule.direction,
                        rule.bind_port,
                        rule.target_host,
                        rule.host,
                        rule.target_port,
                        rule.id
                    );
                }
            }
            ForwardCommands::AddMulti {
                host,
                rules,
                via,
                json,
            } => {
                // B25: Parse "direction:bind_port:target_host:target_port" strings.
                let mut parsed_rules = Vec::new();
                for (i, raw) in rules.iter().enumerate() {
                    let parts: Vec<&str> = raw.splitn(4, ':').collect();
                    if parts.len() != 4 {
                        return Err(anyhow::anyhow!(
                            "rule {}: expected format 'direction:bind_port:target_host:target_port', got '{}'",
                            i, raw
                        ));
                    }
                    let direction = match parts[0].to_lowercase().as_str() {
                        "remote" => ForwardDirection::Remote,
                        "local" => ForwardDirection::Local,
                        other => {
                            return Err(anyhow::anyhow!(
                                "rule {}: direction must be 'local' or 'remote', got '{}'",
                                i,
                                other
                            ))
                        }
                    };
                    let bind_port: u16 = parts[1].parse().map_err(|e| {
                        anyhow::anyhow!("rule {}: invalid bind_port '{}': {}", i, parts[1], e)
                    })?;
                    let target_host = parts[2].to_string();
                    let target_port: u16 = parts[3].parse().map_err(|e| {
                        anyhow::anyhow!("rule {}: invalid target_port '{}': {}", i, parts[3], e)
                    })?;
                    parsed_rules.push(agent2ssh::MultiForwardRule {
                        direction,
                        bind_port,
                        target_host,
                        target_port,
                        name: None,
                        group_id: None,
                    });
                }

                let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
                let mut request = client
                    .post(format!("{base_url}/forwards/multi"))
                    .bearer_auth(token);
                if let Some(ref v) = via {
                    request = request.query(&[("via", v)]);
                }
                let result: agent2ssh::MultiForwardResult =
                    daemon_json(request.json(&serde_json::json!({
                        "host": &host,
                        "rules": parsed_rules.iter().map(|r| {
                            serde_json::json!({
                                "direction": match r.direction {
                                    ForwardDirection::Local => "local",
                                    ForwardDirection::Remote => "remote",
                                },
                                "bind_port": r.bind_port,
                                "target_host": &r.target_host,
                                "target_port": r.target_port,
                            })
                        }).collect::<Vec<_>>()
                    })))
                    .await?;

                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else {
                    println!("Started {} forward(s) on '{}':", result.count, result.host);
                    for id in &result.ids {
                        println!("  id={}", id);
                    }
                }
            }
            ForwardCommands::List { json } => {
                let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
                let rules: Vec<ForwardRule> = daemon_json(
                    client
                        .get(format!("{base_url}/forwards"))
                        .bearer_auth(token),
                )
                .await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&rules)?);
                } else if rules.is_empty() {
                    println!("No active forwards.");
                } else {
                    for r in &rules {
                        println!(
                            "{}\t{}\t{}\t{}:{} → {}:{}",
                            r.id,
                            r.host,
                            r.direction,
                            r.bind_port,
                            r.target_host,
                            r.host,
                            r.target_port
                        );
                    }
                }
            }
            ForwardCommands::Rm { id, json } => {
                let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
                let _: serde_json::Value = daemon_json(
                    client
                        .delete(format!("{base_url}/forwards/{id}"))
                        .bearer_auth(token),
                )
                .await?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({ "removed": id }))?
                    );
                } else {
                    println!("Forward {id} removed.");
                }
            }
        },
        Commands::Secrets { command } => match command {
            SecretsCommands::Status { json } => {
                agent2ssh::secrets::try_unlock_from_env();
                let status = agent2ssh::secrets::store_status();
                if json {
                    println!("{}", serde_json::to_string_pretty(&status)?);
                } else {
                    let state = match (status.initialized, status.unlocked) {
                        (false, _) if status.automatic => "ready (created on first save)",
                        (false, _) => "not set",
                        (true, true) => "initialized / unlocked",
                        (true, false) if status.key_missing => "key unavailable",
                        (true, false) => "initialized / locked",
                    };
                    println!("credential store: {state}");
                }
            }
            SecretsCommands::SetPassword { password } => {
                let initialized = agent2ssh::secrets::is_initialized();
                // `--password` is always the NEW value. On an existing store,
                // AGENT2SSH_MASTER_PASSWORD is the CURRENT value used to unlock
                // it; reusing it as the new password (the old fallback) silently
                // "changed" nothing and produced a misleading error when locked.
                let password = match password {
                    Some(p) if !p.is_empty() => p,
                    _ if initialized => {
                        return Err(anyhow::anyhow!(
                            "changing the master password requires --password <NEW>; AGENT2SSH_MASTER_PASSWORD holds the CURRENT password used to unlock the existing store"
                        ));
                    }
                    _ => match std::env::var("AGENT2SSH_MASTER_PASSWORD")
                        .ok()
                        .filter(|p| !p.is_empty())
                    {
                        Some(p) => p,
                        None => {
                            use std::io::IsTerminal;
                            let interactive = std::io::stdin().is_terminal();
                            let first = read_secret_line("New master password: ")?;
                            if first.is_empty() {
                                return Err(anyhow::anyhow!("master password must not be empty"));
                            }
                            if interactive
                                && read_secret_line("Confirm master password: ")? != first
                            {
                                return Err(anyhow::anyhow!(
                                    "master password confirmation does not match"
                                ));
                            }
                            first
                        }
                    },
                };
                if password.is_empty() {
                    return Err(anyhow::anyhow!("master password must not be empty"));
                }
                if initialized {
                    // Changing requires the store to be unlocked first.
                    if !agent2ssh::secrets::is_unlocked()
                        && !agent2ssh::secrets::try_unlock_from_env()
                    {
                        return Err(anyhow::anyhow!(
                            "store is locked; --password is the NEW master password and cannot unlock the existing store. Set AGENT2SSH_MASTER_PASSWORD to the CURRENT password (or unlock from the desktop) before changing it"
                        ));
                    }
                    agent2ssh::secrets::change_master_password(&password)?;
                    println!("Master password changed; credentials re-encrypted.");
                } else {
                    agent2ssh::secrets::unlock_or_init(&password)?;
                    let migrated = agent2ssh::migrate_plaintext_secrets().unwrap_or(0);
                    println!(
                        "Master password set.{}",
                        if migrated > 0 {
                            format!(" Encrypted {migrated} existing plaintext credential(s).")
                        } else {
                            String::new()
                        }
                    );
                }
            }
            SecretsCommands::Retag { .. } => unreachable!("handled before migration"),
        },
        Commands::Ping {
            hosts,
            timeout_secs,
            json,
        } => {
            let results = ping_hosts_core(hosts, Some(timeout_secs)).await;
            if json {
                println!("{}", serde_json::to_string_pretty(&results)?);
            } else {
                for r in &results {
                    if r.reachable {
                        println!("✓ {} ({}ms)", r.host, r.latency_ms.unwrap_or(0));
                    } else {
                        println!(
                            "✗ {}  {}",
                            r.host,
                            r.error.as_deref().unwrap_or("unreachable")
                        );
                    }
                }
            }
        }
        Commands::Audit {
            limit,
            json,
            host,
            risk,
            exit_code,
            since,
            until,
            search,
            command_pattern,
            env,
            role,
            owner,
            format,
            output,
        } => {
            let filter = AuditFilter {
                host,
                risk_level: risk,
                exit_code,
                since,
                until,
                limit,
                search,
                command_pattern,
                host_env: env,
                host_role: role,
                host_owner: owner,
                decision: None,
                agent: None,
                host_scope: None,
            };

            // Handle --format export mode
            if let Some(ref fmt) = format {
                let exported = match fmt.to_lowercase().as_str() {
                    "jsonl" => export_audit_jsonl(&filter)?,
                    "csv" => export_audit_csv(&filter)?,
                    other => {
                        anyhow::bail!(
                            "unsupported export format '{}', expected 'jsonl' or 'csv'",
                            other
                        );
                    }
                };
                if let Some(ref path) = output {
                    std::fs::write(path, &exported)
                        .with_context(|| format!("failed to write to '{}'", path))?;
                    println!("Exported audit log to '{}' ({} format).", path, fmt);
                } else {
                    print!("{}", exported);
                }
                return Ok(());
            }

            let entries = list_audit_core(filter)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&entries)?);
            } else {
                for entry in entries {
                    println!(
                        "{}\t{}\texit={:?}\t{}ms\t[{}]\ttarget={}\t{}",
                        entry.ts,
                        entry.host,
                        entry.exit_code,
                        entry.duration_ms,
                        entry.risk_level,
                        entry.target(),
                        entry.command
                    );
                }
            }
        }
        Commands::Risk {
            command,
            host,
            json,
        } => {
            let risk = if let Some(host) = host.as_deref() {
                let target = command_authorization_target(host);
                agent2ssh::core::apply_risk_override(
                    effective_command_risk(&command).await,
                    target.risk_override,
                )
            } else {
                effective_command_risk(&command).await
            };
            // A host whose shell is cmd.exe or PowerShell gets a bash verdict, so
            // say that rather than printing a number that reads as a judgement.
            let unclassified = host
                .as_deref()
                .is_some_and(|host| !agent2ssh::local_exec::host_risk_is_classifiable(host));
            if json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "command": command,
                        "risk_level": risk,
                        "risk_unclassified": unclassified,
                    }))?
                );
            } else {
                println!("Command: {}", command);
                println!("Risk:    {}", risk);
                if unclassified {
                    println!(
                        "Note:    the classifier parses bash. This host runs a cmd.exe or \
                         PowerShell shell, so the level above may under- or over-state the \
                         real risk (measured: 'Remove-Item -Recurse -Force' is rated low)."
                    );
                }
            }
        }
        Commands::Daemon { command } => {
            let config_dir = agent2ssh::config_dir()?;
            match command {
                DaemonCommands::Registry { .. } => unreachable!("handled before CLI startup"),
                #[cfg(target_os = "macos")]
                DaemonCommands::Lifecycle { .. } => unreachable!("handled before CLI startup"),
                DaemonCommands::Start => {
                    if let Some(pid) = read_daemon_pid()? {
                        if daemon_pid_state(pid) == DaemonPidState::Healthy {
                            #[cfg(target_os = "macos")]
                            println!("A daemon endpoint reports PID {pid}; process identity is unbound. No new process started.");
                            #[cfg(not(target_os = "macos"))]
                            println!("Daemon is already running (pid={pid})");
                            return Ok(());
                        }
                    }
                    let daemon_bin = daemon_binary_path()?;
                    let started = start_daemon_background(&daemon_bin)?;
                    if started.endpoint_authenticated {
                        println!(
                            "Daemon started (pid={}). Log: {}",
                            started.pid,
                            started.log_path.display()
                        );
                    } else {
                        println!("Daemon child started (pid={}); HTTP endpoint identity is unbound and not authenticated. Log: {}", started.pid, started.log_path.display());
                    }
                }
                DaemonCommands::Stop {
                    allow_unbound_graceful,
                } => {
                    let Some(pid) = read_daemon_pid()? else {
                        if let Some(pid) = daemon_health_pid() {
                            anyhow::bail!("daemon health endpoint is active (pid={pid}) but PID file is missing; cannot verify or stop it");
                        }
                        #[cfg(target_os = "macos")]
                        anyhow::bail!("No daemon PID record; daemon process identity and state are unknown. Inspect the endpoint and processes before recovery.");
                        #[cfg(not(target_os = "macos"))]
                        {
                            println!("Daemon is not running (no PID file).");
                            return Ok(());
                        }
                    };
                    // A refusal is a typed error, and its text is the whole
                    // point: "the daemon listening now is pid B, not the pid A"
                    // tells a person what to do, where "stop failed" does not.
                    if allow_unbound_graceful {
                        #[cfg(target_os = "macos")]
                        {
                            eprintln!("Warning: the endpoint is not bound to a process; this may stop the wrong daemon and expose the admin token. No automatic signal, retry or PID cleanup will occur.");
                            let receipt =
                                agent2ssh::daemon_control::request_unbound_graceful_shutdown(pid)?;
                            anyhow::bail!("Shutdown request accepted without verified identity; process exit is not verified and the PID file was not removed by this client.{} Inspect the process before acting again.", receipt.note());
                        }
                        #[cfg(not(target_os = "macos"))]
                        anyhow::bail!("--allow-unbound-graceful is available only on macOS");
                    }
                    let outcome = agent2ssh::daemon_control::stop_daemon_process_detailed(pid)?;
                    remove_daemon_pid_file_if(pid)
                        .map_err(|error| anyhow::anyhow!("{error}{}", outcome.receipt_note()))?;
                    println!("Daemon stopped (pid={}).{}", pid, outcome.receipt_note());
                }
                DaemonCommands::Status { json } => {
                    let report = agent2ssh::daemon_control::daemon_status_report()?;
                    if json {
                        println!("{}", serde_json::to_string_pretty(&report)?);
                    } else {
                        print_daemon_status_report(&report);
                    }
                }
                DaemonCommands::Restart => {
                    if let Some(pid) = read_daemon_pid()? {
                        // Waits for the old daemon to exit, so the new one can
                        // bind the port it was still holding while it drained.
                        let outcome = agent2ssh::daemon_control::stop_daemon_process_detailed(pid)?;
                        if !outcome.receipt_note().is_empty() {
                            eprintln!("{}", outcome.receipt_note().trim());
                        }
                        remove_daemon_pid_file_if(pid)?;
                    }
                    let daemon_bin = daemon_binary_path()?;
                    let started = start_daemon_background(&daemon_bin)?;
                    if started.endpoint_authenticated {
                        println!(
                            "Daemon restarted (pid={}). Log: {}",
                            started.pid,
                            started.log_path.display()
                        );
                    } else {
                        println!("Daemon child started (pid={}); HTTP endpoint identity is unbound and not authenticated. Log: {}", started.pid, started.log_path.display());
                    }
                }
                DaemonCommands::ClearStale {
                    expect_pid,
                    #[cfg(any(target_os = "macos", windows))]
                    expect_instance,
                } => {
                    #[cfg(target_os = "macos")]
                    if let Some(instance) = expect_instance {
                        agent2ssh::daemon_identity::macos::recover(
                            &agent2ssh::store::config_dir()?,
                            expect_pid,
                            &instance,
                        )?;
                    } else {
                        agent2ssh::daemon_control::clear_stale_daemon_pid(expect_pid)?;
                    }
                    #[cfg(windows)]
                    if let Some(instance) = expect_instance {
                        agent2ssh::daemon_control::recover_instance_records(expect_pid, &instance)?;
                    } else {
                        agent2ssh::daemon_control::clear_stale_daemon_pid(expect_pid)?;
                    }
                    #[cfg(all(not(target_os = "macos"), not(windows)))]
                    agent2ssh::daemon_control::clear_stale_daemon_pid(expect_pid)?;
                    println!("Removed the checked stale records for PID {expect_pid}; no process was stopped. Older processes that ignore the lock can still race this cleanup.");
                }
                DaemonCommands::RotateToken {
                    json,
                    dry_run,
                    expected_revision,
                } => {
                    let _guard = agent2ssh::store::lock_config_file(".daemon-token.lock")?;
                    if let Some(pid) = read_daemon_pid()? {
                        #[cfg(target_os = "macos")]
                        anyhow::bail!("daemon PID record {pid} exists; token not rotated. Inspect it and use 'agent2ssh daemon clear-stale --expect-pid {pid}' only if the process is absent");
                        #[cfg(not(target_os = "macos"))]
                        {
                            if daemon_pid_state(pid) != DaemonPidState::Stale {
                                anyhow::bail!("daemon PID {pid} is live or cannot be verified; refusing to rotate token");
                            }
                            if !remove_daemon_pid_file_if(pid)? {
                                anyhow::bail!(
                                "daemon PID file changed during cleanup; retry after inspecting it"
                            );
                            }
                        }
                    }
                    if daemon_health_pid().is_some() {
                        anyhow::bail!("daemon health endpoint is active; refusing to rotate token");
                    }
                    std::fs::create_dir_all(&config_dir)?;
                    let token_path = config_dir.join("daemon.token");
                    #[cfg(any(target_os = "macos", windows))]
                    anyhow::ensure!(
                        !config_dir.join("daemon.instance.json").try_exists()?,
                        "instance record exists; token not rotated"
                    );
                    let current = agent2ssh::store_commit::sha256_file(&token_path)?;
                    let revision = agent2ssh::store_commit::sha256_bytes(&serde_json::to_vec(&(
                        config_dir.canonicalize()?,
                        &current,
                    ))?);
                    if dry_run {
                        if json {
                            println!(
                                "{}",
                                serde_json::json!({"rotated":false, "config_dir":config_dir, "revision": revision, "exists":current.is_some()})
                            );
                        } else {
                            println!(
                                "Stopped daemon at {}. No change made.",
                                config_dir.display()
                            );
                        }
                    } else {
                        if let Some(expected) = expected_revision {
                            anyhow::ensure!(
                                expected == revision && current.is_some(),
                                "daemon token changed or absent; review again"
                            );
                        }
                        agent2ssh::store::write_private_text(
                            &token_path,
                            &uuid::Uuid::new_v4().to_string(),
                        )?;
                        if json {
                            println!(
                                "{}",
                                serde_json::to_string_pretty(&serde_json::json!({
                                    "rotated": true,
                                    "path": token_path,
                                }))?
                            );
                        } else {
                            println!("Rotated daemon token at {}.", token_path.display());
                        }
                    }
                }
                DaemonCommands::List { json } => {
                    let daemons = list_daemons_core()?;
                    if json {
                        // Augment with version compatibility info
                        let mut augmented = Vec::new();
                        for d in &daemons {
                            let compat = if d.connected && d.alias != "localhost" {
                                check_daemon_version(&d.alias).await.ok()
                            } else {
                                None
                            };
                            let mut info = serde_json::json!({
                                "alias": d.alias,
                                "url": d.url,
                                "connected": d.connected,
                            });
                            if let Some(c) = compat {
                                info["version_compatibility"] = serde_json::to_value(c)?;
                            }
                            if let Some(ref scope) = d.scope {
                                info["scope"] = serde_json::to_value(scope).unwrap_or_default();
                            }
                            augmented.push(info);
                        }
                        println!("{}", serde_json::to_string_pretty(&augmented)?);
                    } else if daemons.is_empty() {
                        println!("No daemons configured.");
                    } else {
                        for d in &daemons {
                            let status = if d.connected {
                                "connected"
                            } else {
                                "unreachable"
                            };
                            let mut line = format!("{}\t{}\t[{}]", d.alias, d.url, status);
                            if d.connected && d.alias != "localhost" {
                                if let Ok(compat) = check_daemon_version(&d.alias).await {
                                    if !compat.compatible {
                                        line.push_str(&format!(
                                            "\t[version: incompatible - {}]",
                                            compat.message
                                        ));
                                    } else if compat.remote_version.as_deref()
                                        != Some(PROTOCOL_VERSION)
                                    {
                                        line.push_str(&format!(
                                            "\t[version: {}]",
                                            compat.remote_version.as_deref().unwrap_or("?")
                                        ));
                                    }
                                }
                            }
                            if let Some(ref scope) = d.scope {
                                let mut scope_parts = Vec::new();
                                if !scope.allowed_hosts.is_empty() {
                                    scope_parts
                                        .push(format!("hosts={}", scope.allowed_hosts.len()));
                                }
                                if !scope.allowed_tags.is_empty() {
                                    scope_parts.push(format!("tags={}", scope.allowed_tags.len()));
                                }
                                if !scope.allowed_commands.is_empty() {
                                    scope_parts
                                        .push(format!("cmds={}", scope.allowed_commands.len()));
                                }
                                if !scope.denied_commands.is_empty() {
                                    scope_parts
                                        .push(format!("denied={}", scope.denied_commands.len()));
                                }
                                if !scope_parts.is_empty() {
                                    line.push_str(&format!(
                                        "\t[scope: {}]",
                                        scope_parts.join(", ")
                                    ));
                                } else {
                                    line.push_str("\t[scope: open]");
                                }
                            }
                            println!("{}", line);
                        }
                    }
                }
                DaemonCommands::VersionCheck { alias, json } => {
                    let version = check_daemon_version(&alias).await?;
                    if json {
                        println!("{}", serde_json::to_string_pretty(&version)?);
                    } else {
                        println!("{}", version.message);
                    }
                }
                DaemonCommands::View { json } => {
                    let view = get_daemons_unified_view().await?;
                    if json {
                        println!("{}", serde_json::to_string_pretty(&view)?);
                    } else {
                        println!("Daemon Unified View");
                        println!("{:-<80}", "");
                        println!(
                            "{:<15} {:<12} {:<10} {:<8} {:<10}",
                            "ALIAS", "STATUS", "VERSION", "HOSTS", "EXECS"
                        );
                        for d in &view.daemons {
                            let status = if d.connected { "connected" } else { "offline" };
                            let version = d
                                .health
                                .as_ref()
                                .and_then(|h| h.version.as_deref())
                                .unwrap_or("-");
                            let hosts = d
                                .host_count
                                .map(|c| c.to_string())
                                .unwrap_or_else(|| "-".into());
                            let execs = d
                                .metrics
                                .as_ref()
                                .and_then(|m| m.exec_count)
                                .map(|c| c.to_string())
                                .unwrap_or_else(|| "-".into());
                            println!(
                                "{:<15} {:<12} {:<10} {:<8} {:<10}",
                                d.alias, status, version, hosts, execs
                            );
                        }
                        println!("{:-<80}", "");
                        println!(
                            "Total: {} daemon(s), {} connected, {} hosts",
                            view.daemons.len(),
                            view.total_connected,
                            view.total_hosts
                        );
                    }
                }
            }
        }
        Commands::Pause { json, reason } => {
            let status = update_gate(daemon_alias.as_deref(), "pause", reason).await?;
            print_gate_status(&status, json)?;
        }
        Commands::Resume { json, reason } => {
            let status = update_gate(daemon_alias.as_deref(), "resume", reason).await?;
            print_gate_status(&status, json)?;
        }
        Commands::Status { json } => {
            let (client, base_url, token) = daemon_client(daemon_alias.as_deref())?;
            let status: ExecutionGateStatus =
                daemon_json(client.get(format!("{base_url}/gate")).bearer_auth(token)).await?;
            print_gate_status(&status, json)?;
        }
        Commands::ConfigExport { json } => {
            let export = export_team_config()?;
            if json {
                println!("{}", serde_json::to_string_pretty(&export)?);
            } else {
                println!("Team config export:");
                println!("  Hosts: {} (key paths stripped)", export.hosts.len());
                for h in &export.hosts {
                    println!(
                        "    {}\t{}{}:{}",
                        h.name,
                        h.user
                            .as_deref()
                            .map(|u| format!("{u}@"))
                            .unwrap_or_default(),
                        h.host,
                        h.port.unwrap_or(22)
                    );
                }
                println!(
                    "  Risk rules: {}",
                    if export.risk_rules.is_some() {
                        "included"
                    } else {
                        "not configured"
                    }
                );
                println!(
                    "  Playbooks:  {}",
                    if export.playbooks.is_some() {
                        "included"
                    } else {
                        "not configured"
                    }
                );
                if json {
                    println!("\nUse --json to output machine-readable JSON.");
                }
            }
        }
        Commands::ConfigRepair {
            review_json,
            expected_revision,
            list,
            discard_pending,
            restore_pair,
            confirm,
            json,
        } => {
            agent2ssh::config_repair::validate_action(list, discard_pending, restore_pair)?;
            if review_json {
                anyhow::ensure!(
                    !list && confirm == expected_revision.is_some(),
                    "a repair confirmation requires its preview revision"
                );
            }
            if list {
                let pairs = agent2ssh::config_repair::list_pairs()?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&pairs)?);
                } else if pairs.is_empty() {
                    println!("No paired config snapshots recorded.");
                } else {
                    println!("Paired config snapshots (newest last):");
                    for pair in &pairs {
                        println!(
                            "  [{}] created={} generation={} hosts={} secrets={}",
                            pair.index,
                            pair.created_at,
                            pair.secrets_generation,
                            &pair.hosts_sha256[..12.min(pair.hosts_sha256.len())],
                            &pair.secrets_sha256[..12.min(pair.secrets_sha256.len())]
                        );
                    }
                    println!(
                        "Only records whose paired copies still hash to the recorded values can be restored."
                    );
                }
            } else if discard_pending {
                let preview = agent2ssh::config_repair::preview_discard()?;
                if review_json {
                    print_reviewed_repair(
                        &preview,
                        expected_revision.as_deref(),
                        agent2ssh::config_repair::apply_discard,
                    )?;
                } else if json {
                    println!("{}", serde_json::to_string_pretty(&preview)?);
                } else {
                    print!("{}", agent2ssh::config_repair::describe_discard(&preview));
                }
                if !review_json && preview.has_pending && (preview.can_discard || confirm) {
                    if confirm {
                        println!("{}", agent2ssh::config_repair::apply_discard(&preview)?);
                    } else if !json {
                        println!(
                            "Not applied. Re-run with --confirm to discard the pending commit."
                        );
                    }
                }
            } else if let Some(index) = restore_pair {
                let preview = agent2ssh::config_repair::preview_restore(index)?;
                if review_json {
                    print_reviewed_repair(
                        &preview,
                        expected_revision.as_deref(),
                        agent2ssh::config_repair::apply_restore,
                    )?;
                } else if json {
                    println!("{}", serde_json::to_string_pretty(&preview)?);
                } else {
                    print!("{}", agent2ssh::config_repair::describe_restore(&preview));
                }
                if !review_json && confirm {
                    println!("{}", agent2ssh::config_repair::apply_restore(&preview)?);
                } else if !review_json && !json {
                    println!("Not applied. Re-run with --confirm to restore this paired snapshot.");
                }
            }
        }
        Commands::ConfigImport {
            path,
            json,
            preview,
        } => {
            let raw = std::fs::read_to_string(&path)
                .map_err(|e| anyhow::anyhow!("failed to read '{}': {}", path, e))?;
            let export: TeamConfigExport = serde_json::from_str(&raw)
                .map_err(|e| anyhow::anyhow!("failed to parse JSON from '{}': {}", path, e))?;

            if preview {
                let diff = agent2ssh::preview_team_config_import(&export)?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&diff)?);
                } else {
                    println!("Config Import Preview:");
                    println!("  {}", diff.summary);
                    if !diff.hosts_to_add.is_empty() {
                        println!("  Hosts to add:");
                        for h in &diff.hosts_to_add {
                            println!("    + {}", h);
                        }
                    }
                    if !diff.hosts_to_skip.is_empty() {
                        println!("  Hosts to skip (duplicates):");
                        for h in &diff.hosts_to_skip {
                            println!("    ~ {}", h);
                        }
                    }
                    if !diff.hosts_to_update.is_empty() {
                        println!("  Hosts to update:");
                        for h in &diff.hosts_to_update {
                            println!("    * {}", h);
                        }
                    }
                }
                return Ok(());
            }

            let result = import_team_config(&export)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&result)?);
            } else {
                println!("Import complete:");
                println!("  Hosts added:   {}", result.hosts_added);
                println!("  Hosts updated: {}", result.hosts_updated);
                println!("  Hosts skipped: {}", result.hosts_skipped);
                println!(
                    "  Risk rules:    {}",
                    if result.risk_rules_imported {
                        "imported"
                    } else {
                        "not included"
                    }
                );
                println!(
                    "  Playbooks:     {}",
                    if result.playbooks_imported {
                        "imported"
                    } else {
                        "not included"
                    }
                );
            }
        }
        Commands::SshSync {
            diff,
            export,
            path,
            json,
        } => {
            let ssh_path = path.as_deref();
            if diff || !export {
                // Default: show diff
                let result = agent2ssh::compare_ssh_configs(ssh_path)?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else {
                    println!("SSH Config Sync: {}", result.summary);
                    if !result.only_in_agent2ssh.is_empty() {
                        println!("\n  Only in Agent2SSH:");
                        for h in &result.only_in_agent2ssh {
                            println!("    + {} ({})", h.name, h.host);
                        }
                    }
                    if !result.only_in_ssh_config.is_empty() {
                        println!("\n  Only in ~/.ssh/config:");
                        for h in &result.only_in_ssh_config {
                            println!("    + {} ({})", h.name, h.host);
                        }
                    }
                    if !result.conflicts.is_empty() {
                        println!("\n  Conflicts:");
                        for c in &result.conflicts {
                            println!(
                                "    {} {}: '{}' (agent2ssh) vs '{}' (ssh config)",
                                c.name, c.field, c.agent2ssh_value, c.ssh_config_value
                            );
                        }
                    }
                    if !result.matching.is_empty() {
                        println!("\n  Matching: {}", result.matching.join(", "));
                    }
                }
            }
            if export {
                let (out_path, count) = agent2ssh::export_to_ssh_config(ssh_path, None)?;
                if json {
                    println!(
                        "{}",
                        serde_json::json!({ "path": out_path, "hosts_exported": count })
                    );
                } else {
                    println!("Exported {} hosts to {}", count, out_path);
                }
            }
        }
        Commands::Webdav { .. } => unreachable!("handled before CLI startup"),
        Commands::Doctor {
            json: output_json,
            daemon,
        } => {
            if let Some(ref alias) = daemon {
                run_daemon_doctor(alias, output_json).await?;
            } else {
                run_doctor(output_json).await?;
            }
        }
        Commands::Health { json, hosts } => {
            let target_hosts = match hosts {
                Some(h) if !h.is_empty() => h,
                _ => {
                    // Collect health for ALL configured hosts
                    let config =
                        agent2ssh::store::load_config().context("failed to load configuration")?;
                    config.hosts.iter().map(|h| h.name.clone()).collect()
                }
            };
            let snapshot = collect_health_snapshot(target_hosts, None).await;
            if json {
                println!("{}", serde_json::to_string_pretty(&snapshot)?);
            } else {
                println!("Health Snapshot (collected in {}ms):", snapshot.total_ms);
                println!("{:-<70}", "");
                for h in &snapshot.hosts {
                    let status = if h.reachable { "UP" } else { "DOWN" };
                    let latency = h
                        .latency_ms
                        .map(|ms| format!("{ms}ms"))
                        .unwrap_or_else(|| "-".into());
                    println!(
                        "[{}] {}\tlatency={}\t{}",
                        status,
                        h.host,
                        latency,
                        h.error.as_deref().unwrap_or("")
                    );
                    if let Some(ref uptime) = h.uptime {
                        println!("  uptime:   {}", uptime.trim());
                    }
                    if let Some(ref load) = h.load_avg {
                        println!("  load avg: {}", load);
                    }
                    if let Some(ref disk) = h.disk_usage {
                        println!("  disk:     {}", disk.trim());
                    }
                    if let Some(ref mem) = h.memory_usage {
                        for line in mem.lines() {
                            println!("  mem:      {}", line.trim());
                        }
                    }
                }
            }
        }
        Commands::Containers { command } => match command {
            ContainerCommands::List { all, runtime, json } => {
                let targets =
                    agent2ssh::container_discovery::discover_containers(all, runtime.as_deref())?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&targets)?);
                } else {
                    print_container_targets(&targets);
                }
            }
            ContainerCommands::Start { runtime } => {
                // One core function for every surface; the CLI used to own this
                // logic and the other three could not reach it at all.
                let outcome =
                    agent2ssh::container_runtime::start_local_service(runtime.as_deref())?;
                if outcome.started {
                    println!("{} service is running", outcome.display_name);
                } else {
                    println!("{} service was already running", outcome.display_name);
                }
            }
            ContainerCommands::Runtime {
                runtime,
                binary,
                json,
            } => {
                let resolved = agent2ssh::container_runtime::select(runtime.as_deref())?;
                if binary {
                    println!("{}", resolved.binary.display());
                } else if json {
                    println!("{}", serde_json::to_string_pretty(&resolved.info(true))?);
                } else {
                    println!(
                        "{}  {}  ({})",
                        resolved.runtime.id(),
                        resolved.binary.display(),
                        resolved.runtime.display_name()
                    );
                }
            }
            ContainerCommands::Open {
                platform,
                context,
                target_id,
                container_id,
                namespace,
                instance_id,
                exec_binary,
                exec_args,
                json,
            } => {
                let request = agent2ssh::container_terminal::ContainerOpenRequest {
                    platform: platform.into(),
                    context,
                    target_id,
                    container_id,
                    namespace,
                    instance_id,
                    exec_binary,
                    exec_args,
                };
                let outcome = agent2ssh::container_terminal::open_container_target(&request);
                print_container_open_outcome(json, &request, outcome)?;
            }
        },
        Commands::Keys { command } => match command {
            KeyCommands::Algorithm { name, json } => {
                let algorithm = agent2ssh::keys::KeyAlgorithm::default_for_build();
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({
                            "algorithm": algorithm.as_str(),
                            // Only meaningful for RSA, which is the one type the
                            // app sizes itself.
                            "bits": (algorithm == agent2ssh::keys::KeyAlgorithm::Rsa)
                                .then_some(agent2ssh::keys::RSA_BITS),
                            // Kept for the JSON contract, now constant: the
                            // transport reads every key format this app writes,
                            // so the answer cannot be false. Dropping the key
                            // would break scripts that parse it; keeping it
                            // without saying why would invite a reader to look
                            // for a probe that no longer exists.
                            "reads_openssh_private_keys": true,
                        }))?
                    );
                } else if name {
                    println!("{}", algorithm.as_str());
                } else {
                    println!("{}", algorithm.as_str());
                    // Unreachable while `default_for_build` answers Ed25519, kept
                    // so the sentence does not have to be reinvented if a build
                    // ever recommends RSA again. The format is a property of what
                    // this crate writes, not of what the transport can read:
                    // `russh` parses the PEM form and the OpenSSH container alike.
                    if algorithm == agent2ssh::keys::KeyAlgorithm::Rsa {
                        println!(
                            "  RSA keys are written as traditional PEM \
                             (-----BEGIN RSA PRIVATE KEY-----); this transport reads both forms"
                        );
                    }
                }
            }
            KeyCommands::Generate {
                name,
                key_type,
                comment,
                json,
            } => {
                let algorithm = match key_type {
                    Some(key_type) => key_type.algorithm(),
                    None => agent2ssh::keys::KeyAlgorithm::default_for_build(),
                };
                let key =
                    agent2ssh::keys::generate_key_core_with(&name, comment.as_deref(), algorithm)?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&key)?);
                } else {
                    // The private key path alone: this is what a script needs to
                    // feed `--key`, `ssh -i` or `AGENT2SSH_TEST_SSH_KEY`.
                    println!("{}", key.private_path);
                }
            }
        },
        Commands::Policy { command } => match command {
            PolicyCommands::Validate { path, json } => {
                let policy = validate_policy_path(path.as_deref())?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({
                            "valid": true,
                            "risk_rules": {
                                "blocked": policy.risk.blocked.patterns.len(),
                                "high": policy.risk.high.patterns.len(),
                                "medium": policy.risk.medium.patterns.len(),
                            },
                            "approval_policies": policy.approval.policies.len(),
                        }))?
                    );
                } else {
                    println!(
                        "Policy valid: {} blocked, {} high, {} medium risk rules; {} approval policies.",
                        policy.risk.blocked.patterns.len(),
                        policy.risk.high.patterns.len(),
                        policy.risk.medium.patterns.len(),
                        policy.approval.policies.len()
                    );
                }
            }
            PolicyCommands::Test {
                command,
                host,
                json,
            } => {
                let result = test_policy_decision(&host, &command).await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else {
                    let approval = result
                        .matched_approval_policy
                        .as_deref()
                        .map(|name| format!(", policy={name}"))
                        .unwrap_or_default();
                    let user_rule = if result.matched_user_rule {
                        ", user_rule=true"
                    } else {
                        ""
                    };
                    println!(
                        "{}\trisk={}{}{}",
                        result.decision, result.risk_level, approval, user_rule
                    );
                }
            }
            PolicyCommands::List { json } => {
                let policies = list_approval_policies()?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&policies)?);
                } else if policies.is_empty() {
                    println!("No approval policies configured.");
                } else {
                    for p in &policies {
                        let hosts = if p.hosts.is_empty() {
                            "*".to_string()
                        } else {
                            p.hosts.join(", ")
                        };
                        let tags = if p.tags.is_empty() {
                            "*".to_string()
                        } else {
                            p.tags.join(", ")
                        };
                        let risk = p
                            .min_risk
                            .map(|r| r.to_string())
                            .unwrap_or_else(|| "any".to_string());
                        let pattern = p.command_pattern.as_deref().unwrap_or("*");
                        let action = if p.requires_approval {
                            "require"
                        } else {
                            "auto-approve"
                        };
                        let ttl = p
                            .ttl_secs
                            .map(|t| format!("{t}s"))
                            .unwrap_or_else(|| "default".to_string());
                        println!(
                            "{}\thosts={}\ttags={}\tmin_risk={}\tpattern={}\t{}\tTTL={}",
                            p.name, hosts, tags, risk, pattern, action, ttl
                        );
                    }
                }
            }
            PolicyCommands::Add {
                name,
                hosts,
                tags,
                min_risk,
                command_pattern,
                auto_approve,
                ttl_secs,
                json,
            } => {
                let mut policies = load_approval_policies()?;
                let min_risk_level = min_risk.and_then(|s| match s.to_lowercase().as_str() {
                    "low" => Some(RiskLevel::Low),
                    "medium" => Some(RiskLevel::Medium),
                    "high" => Some(RiskLevel::High),
                    "blocked" => Some(RiskLevel::Blocked),
                    _ => None,
                });
                let policy = ApprovalPolicy {
                    name: name.clone(),
                    hosts: hosts.unwrap_or_default(),
                    tags: tags.unwrap_or_default(),
                    min_risk: min_risk_level,
                    command_pattern,
                    requires_approval: !auto_approve,
                    ttl_secs,
                };
                policies.push(policy);
                save_approval_policies(&policies)?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(
                            &serde_json::json!({ "added": name, "total": policies.len() })
                        )?
                    );
                } else {
                    println!("Policy '{}' added ({} total).", name, policies.len());
                }
            }
            PolicyCommands::Remove { name, json } => {
                let mut policies = load_approval_policies()?;
                let before = policies.len();
                policies.retain(|p| p.name != name);
                if policies.len() == before {
                    if json {
                        println!(
                            "{}",
                            serde_json::to_string_pretty(
                                &serde_json::json!({ "removed": false, "name": name })
                            )?
                        );
                    } else {
                        println!("Policy '{}' not found.", name);
                    }
                } else {
                    save_approval_policies(&policies)?;
                    if json {
                        println!(
                            "{}",
                            serde_json::to_string_pretty(
                                &serde_json::json!({ "removed": true, "name": name, "remaining": policies.len() })
                            )?
                        );
                    } else {
                        println!("Policy '{}' removed ({} remaining).", name, policies.len());
                    }
                }
            }
            PolicyCommands::Check {
                host,
                command,
                json,
            } => {
                let target = command_authorization_target(&host);
                let (risk, _matched_user_rule) =
                    effective_risk_for_policy(&command, target.risk_override).await;
                let result = check_approval_required(&host, &target.tags, &command, risk)?;
                if json {
                    let output = match &result {
                        Some(policy) => serde_json::json!({
                            "requires_approval": true,
                            "matched_policy": policy.name,
                            "risk_level": risk,
                            "ttl_secs": policy.ttl_secs,
                        }),
                        None => serde_json::json!({
                            "requires_approval": false,
                            "risk_level": risk,
                        }),
                    };
                    println!("{}", serde_json::to_string_pretty(&output)?);
                } else {
                    match &result {
                        Some(policy) => {
                            println!(
                                "Approval REQUIRED for '{}' on '{}' (risk: {}, policy: '{}')",
                                command, host, risk, policy.name
                            );
                        }
                        None => {
                            println!(
                                "No approval needed for '{}' on '{}' (risk: {})",
                                command, host, risk
                            );
                        }
                    }
                }
            }
        },
        Commands::Approvals { command } => match command {
            ApprovalsCommands::Clean {
                review_json: true,
                expected_revision,
                dry_run,
                ..
            } => {
                anyhow::ensure!(
                    dry_run == expected_revision.is_none(),
                    "cleanup requires a reviewed revision or --dry-run"
                );
                let (counts, revision) =
                    agent2ssh::approval::reviewed_approval_cleanup(expected_revision.as_deref())?;
                println!(
                    "{}",
                    serde_json::json!({"revision": revision, "applied": !dry_run, "preview":{"dropped": counts.dropped,"kept": counts.kept}})
                );
            }
            ApprovalsCommands::Clean { dry_run, json, .. } => {
                // Preview and clean share the classification, so a dry-run
                // number is the number the real run will report.
                let outcome = if dry_run {
                    preview_expired_approvals()?
                } else {
                    cleanup_expired_approvals()?
                };
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({
                            "dry_run": dry_run,
                            "dropped": outcome.dropped,
                            "kept": outcome.kept,
                        }))?
                    );
                } else {
                    let verb = if dry_run { "would drop" } else { "dropped" };
                    println!(
                        "{verb} {} expired approval {}, kept {}.",
                        outcome.dropped,
                        if outcome.dropped == 1 {
                            "entry"
                        } else {
                            "entries"
                        },
                        outcome.kept
                    );
                    if dry_run && outcome.dropped > 0 {
                        println!("Run again without --dry-run to rewrite the file.");
                    }
                }
            }
        },
        Commands::Snippet { command } => match command {
            SnippetCommands::List { json } => {
                let snippets = if let Some(alias) = daemon_alias.as_deref() {
                    if alias != "localhost" {
                        remote_snippet_list(alias).await?
                    } else {
                        load_snippets()?
                    }
                } else {
                    load_snippets()?
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&snippets)?);
                } else if snippets.is_empty() {
                    println!("No snippets configured.");
                } else {
                    for snippet in snippets {
                        let description = snippet.description.as_deref().unwrap_or("");
                        println!("{}\t{}\t{}", snippet.name, snippet.command, description);
                    }
                }
            }
            SnippetCommands::Save {
                name,
                command,
                description,
                json,
            } => {
                let snippet = Snippet {
                    name,
                    command,
                    description,
                    favorite: None,
                    params: None,
                };
                let snippets = if let Some(alias) = daemon_alias.as_deref() {
                    if alias != "localhost" {
                        remote_snippet_save(alias, &snippet).await?
                    } else {
                        add_snippet(
                            &snippet.name,
                            &snippet.command,
                            snippet.description.as_deref(),
                        )?
                    }
                } else {
                    add_snippet(
                        &snippet.name,
                        &snippet.command,
                        snippet.description.as_deref(),
                    )?
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&snippets)?);
                } else {
                    println!("Saved snippet '{}'.", snippet.name.trim());
                }
            }
            SnippetCommands::Delete { name, json } => {
                let removed = if let Some(alias) = daemon_alias.as_deref() {
                    if alias != "localhost" {
                        remote_snippet_delete(alias, &name).await?
                    } else {
                        remove_snippet(&name)?
                    }
                } else {
                    remove_snippet(&name)?
                };
                if json {
                    println!(
                        "{}",
                        serde_json::json!({ "removed": removed, "name": name })
                    );
                } else if removed {
                    println!("Deleted snippet '{}'.", name.trim());
                } else {
                    println!("Snippet '{}' was not found.", name.trim());
                }
            }
        },
        Commands::Redact { command } => match command {
            RedactCommands::List { json } => {
                let rules: Vec<RedactRuleInfo> = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(alias, reqwest::Method::GET, "/redact/rules", None).await?
                    }
                    None => list_redact_rules(),
                };
                print_redact_rules(&rules, json)?;
            }
            RedactCommands::Add {
                pattern,
                replacement,
                json,
            } => {
                let rules: Vec<RedactRuleInfo> = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(
                            alias,
                            reqwest::Method::POST,
                            "/redact/rules",
                            Some(serde_json::json!({
                                "pattern": pattern,
                                "replacement": replacement,
                            })),
                        )
                        .await?
                    }
                    None => insert_redact_rule(&pattern, &replacement)?,
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&rules)?);
                } else {
                    println!("Added redaction rule '{}'.", pattern);
                }
            }
            RedactCommands::Update {
                pattern,
                replacement,
                new_pattern,
                json,
            } => {
                if replacement.is_none() && new_pattern.is_none() {
                    anyhow::bail!(
                        "nothing to change for '{pattern}': pass --replacement, --new-pattern, or both"
                    );
                }
                let rules: Vec<RedactRuleInfo> = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        // The daemon applies a whole rule, so the merge happens
                        // here — on whichever side owns the current value.
                        let current: Vec<RedactRuleInfo> =
                            remote_config(alias, reqwest::Method::GET, "/redact/rules", None)
                                .await?;
                        let existing = find_redact_rule(&current, &pattern)?;
                        let next_replacement = replacement
                            .clone()
                            .unwrap_or_else(|| existing.replacement.clone());
                        let next_pattern = new_pattern.clone().unwrap_or_else(|| pattern.clone());
                        remote_config(
                            alias,
                            reqwest::Method::POST,
                            "/redact/rules/update",
                            Some(serde_json::json!({
                                "pattern": pattern,
                                "new_pattern": next_pattern,
                                "replacement": next_replacement,
                            })),
                        )
                        .await?
                    }
                    None => {
                        let current = list_redact_rules();
                        let existing = find_redact_rule(&current, &pattern)?;
                        let next_replacement =
                            replacement.unwrap_or_else(|| existing.replacement.clone());
                        let next_pattern = new_pattern.unwrap_or_else(|| pattern.clone());
                        update_redact_rule(&pattern, &next_pattern, &next_replacement)?
                    }
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&rules)?);
                } else {
                    println!("Updated redaction rule '{}'.", pattern);
                }
            }
            RedactCommands::Remove {
                pattern,
                force,
                json,
            } => {
                let rules: Vec<RedactRuleInfo> = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        let current: Vec<RedactRuleInfo> =
                            remote_config(alias, reqwest::Method::GET, "/redact/rules", None)
                                .await?;
                        let existing = find_redact_rule(&current, &pattern)?;
                        if !force {
                            let consequence = if existing.is_builtin {
                                "This is a built-in rule: that class of secret stops being redacted in every audit record, webhook notification, playbook result and diagnostic export."
                            } else {
                                "That class of secret stops being redacted in every audit record, webhook notification, playbook result and diagnostic export."
                            };
                            refuse_removal_without_force("redact", &pattern, consequence);
                        }
                        remote_config(
                            alias,
                            reqwest::Method::POST,
                            "/redact/rules/delete",
                            Some(serde_json::json!({ "pattern": pattern, "force": true })),
                        )
                        .await?
                    }
                    None => {
                        let current = list_redact_rules();
                        let existing = find_redact_rule(&current, &pattern)?;
                        if !force {
                            let consequence = if existing.is_builtin {
                                "This is a built-in rule: that class of secret stops being redacted in every audit record, webhook notification, playbook result and diagnostic export."
                            } else {
                                "That class of secret stops being redacted in every audit record, webhook notification, playbook result and diagnostic export."
                            };
                            refuse_removal_without_force("redact", &pattern, consequence);
                        }
                        delete_redact_rule(&pattern)?
                    }
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&rules)?);
                } else {
                    println!("Removed redaction rule '{}'.", pattern);
                    println!("`agent2ssh redact reset` restores the built-in set.");
                }
            }
            RedactCommands::Reset { json } => {
                let rules: Vec<RedactRuleInfo> = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(
                            alias,
                            reqwest::Method::POST,
                            "/redact/rules/reset",
                            Some(serde_json::json!({})),
                        )
                        .await?
                    }
                    None => {
                        reset_default_rules()?;
                        list_redact_rules()
                    }
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&rules)?);
                } else {
                    println!("Restored {} built-in redaction rule(s).", rules.len());
                }
            }
        },
        Commands::Local { command } => match command {
            LocalCommands::Task { command, json } => {
                let alias = daemon_alias.as_deref().unwrap_or("localhost");
                let response = local_task_command(alias, command).await?;
                if json {
                    println!("{}", serde_json::to_string(&response)?);
                } else {
                    println!("{}", serde_json::to_string_pretty(&response)?);
                }
            }
            LocalCommands::Exec {
                host,
                launch,
                command,
                timeout_secs,
                force,
                reason,
                change_id,
                side_effect,
                json,
            } => {
                let alias = daemon_alias.as_deref().unwrap_or("localhost");
                let launch = cli_local_launch_context(alias, launch)?;
                let payload = serde_json::json!({
                    "host": host,
                    "command": command,
                    "cwd": launch.cwd,
                    "wsl_cwd": launch.wsl_cwd,
                    "program": launch.program,
                    "expected_program": launch.expected_program,
                    "timeout_secs": timeout_secs,
                    "force": force,
                    "reason": reason,
                    "change_id": change_id,
                    "side_effect": side_effect,
                    "source": "cli",
                });
                let capabilities = launch.required_capabilities(LOCAL_EXEC_CWD_CAPABILITY);
                match local_shell_daemon_request(alias, "/local-exec", payload, capabilities).await
                {
                    Ok(result) => print_daemon_exec_result(&result, json)?,
                    Err(error) if cli_local_daemon(alias) && daemon_was_not_reached(&error) => {
                        eprintln!(
                            "agent2ssh: daemon is not running, so this command runs in this process. A high-risk command cannot raise an approval card here; pass --force or start the daemon."
                        );
                        let mut req = ExecRequest {
                            host,
                            command,
                            force,
                            timeout_secs,
                            stdin: None,
                            max_output_bytes: None,
                            reason,
                            change_id,
                            side_effect,
                            source: Some("cli".to_string()),
                        };
                        authorize_local_exec_request(&mut req).await?;
                        let outcome = exec_local_core_with_startup_info(req, &launch, None).await?;
                        if json {
                            println!("{}", serde_json::to_string_pretty(&outcome)?);
                        } else {
                            let result = outcome.result;
                            print!("{}", result.stdout);
                            eprint!("{}", result.stderr);
                            if result.exit_code.unwrap_or(1) != 0 {
                                std::process::exit(result.exit_code.unwrap_or(1));
                            }
                        }
                    }
                    Err(error) => return Err(error),
                }
            }
        },
        Commands::Resident {
            command,
            client_namespace,
        } => match command {
            ResidentCommands::Open {
                host,
                launch,
                reuse_key,
                expected_session_id,
                force,
                reason,
                change_id,
                json,
            } => {
                let alias = daemon_alias.as_deref().unwrap_or("localhost");
                let launch = cli_local_launch_context(alias, launch)?;
                let capabilities = launch.required_capabilities(RESIDENT_CWD_CAPABILITY);
                let info = resident_daemon_request(
                    alias,
                    reqwest::Method::POST,
                    "/resident-sessions",
                    Some(serde_json::json!({
                        "host": host,
                        "cwd": launch.cwd,
                        "wsl_cwd": launch.wsl_cwd,
                        "program": launch.program,
                        "expected_program": launch.expected_program,
                        "force": force,
                        "reason": reason,
                        "change_id": change_id,
                        "source": "cli",
                        "reuse_key": reuse_key,
                        "expected_session_id": expected_session_id,
                    })),
                    client_namespace.as_deref(),
                    capabilities,
                )
                .await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&info)?);
                } else {
                    println!(
                        "Resident session {} {} on {} ({})",
                        info["id"].as_str().unwrap_or("?"),
                        if info["reused"] == true {
                            "reused"
                        } else {
                            "open"
                        },
                        info["host"].as_str().unwrap_or("?"),
                        info["label"].as_str().unwrap_or("?"),
                    );
                }
            }
            ResidentCommands::Exec {
                session_id,
                command,
                timeout_secs,
                force,
                reason,
                change_id,
                side_effect,
                json,
            } => {
                let result = resident_daemon_request(
                    daemon_alias.as_deref().unwrap_or("localhost"),
                    reqwest::Method::POST,
                    &format!("/resident-sessions/{session_id}/exec"),
                    Some(serde_json::json!({
                        "command": command,
                        "timeout_secs": timeout_secs,
                        "force": force,
                        "reason": reason,
                        "change_id": change_id,
                        "side_effect": side_effect,
                        "source": "cli",
                    })),
                    client_namespace.as_deref(),
                    [None, None],
                )
                .await?;
                print_resident_exec_result(result, json)?;
            }
            ResidentCommands::Close { session_id, json } => {
                let body = resident_daemon_request(
                    daemon_alias.as_deref().unwrap_or("localhost"),
                    reqwest::Method::DELETE,
                    &format!("/resident-sessions/{session_id}"),
                    None,
                    client_namespace.as_deref(),
                    [None, None],
                )
                .await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&body)?);
                } else {
                    println!("Closed resident session {}.", session_id);
                }
            }
            ResidentCommands::List { json } => {
                let body = resident_daemon_request(
                    daemon_alias.as_deref().unwrap_or("localhost"),
                    reqwest::Method::GET,
                    "/resident-sessions",
                    None,
                    client_namespace.as_deref(),
                    [None, None],
                )
                .await?;
                let sessions: Vec<serde_json::Value> = serde_json::from_value(body)?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&sessions)?);
                    return Ok(());
                }
                if sessions.is_empty() {
                    println!("No resident sessions.");
                    return Ok(());
                }
                for session in &sessions {
                    println!(
                        "{}  {}  {}  idle {}s{}",
                        session["id"].as_str().unwrap_or("?"),
                        session["host"].as_str().unwrap_or("?"),
                        session["label"].as_str().unwrap_or("?"),
                        session["idle_secs"].as_u64().unwrap_or(0),
                        if session["dead"].as_bool().unwrap_or(false) {
                            "  (dead)"
                        } else {
                            ""
                        },
                    );
                }
            }
        },
        Commands::Highlight { command } => match command {
            HighlightCommands::List { json } => {
                let rules: Vec<HighlightRule> = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(alias, reqwest::Method::GET, "/highlight/rules", None).await?
                    }
                    None => list_highlight_rules(),
                };
                print_highlight_rules(&rules, json)?;
            }
            HighlightCommands::Add {
                keyword,
                name,
                color,
                case_sensitive,
                literal,
                json,
            } => {
                // A rule is stored as a regex either way: `is_regex: false` is a
                // migration input that `normalize_rule` consumes by escaping the
                // keyword and writing `true` back. A literal rule is therefore
                // spelled out here rather than leaning on that legacy path.
                let rule = HighlightRule {
                    keyword: if literal {
                        regex_escape(&keyword)
                    } else {
                        keyword.clone()
                    },
                    name,
                    color,
                    enabled: true,
                    is_regex: true,
                    is_case_sensitive: case_sensitive,
                };
                let rules: Vec<HighlightRule> = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(
                            alias,
                            reqwest::Method::POST,
                            "/highlight/rules",
                            Some(serde_json::to_value(&rule)?),
                        )
                        .await?
                    }
                    None => insert_highlight_rule(rule)?,
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&rules)?);
                } else {
                    println!("Added highlight rule '{}'.", keyword);
                }
            }
            HighlightCommands::Update {
                keyword,
                new_keyword,
                name,
                color,
                case_sensitive,
                literal,
                json,
            } => {
                let remote = remote_alias(daemon_alias.as_deref());
                // Whatever was left out keeps its current value, so the rule has
                // to be read before it can be rewritten. `enabled` is not a flag
                // here — `highlight add` creates enabled rules and there is no
                // other way to change it, so it is carried through unchanged
                // rather than silently reset by an unrelated edit.
                let current: Vec<HighlightRule> = match remote {
                    Some(alias) => {
                        remote_config(alias, reqwest::Method::GET, "/highlight/rules", None).await?
                    }
                    None => list_highlight_rules(),
                };
                let existing = find_highlight_rule(&current, &keyword)?;
                if literal && new_keyword.is_none() {
                    anyhow::bail!(
                        "--literal escapes --new-keyword, so it needs one; '{keyword}' is already escaped"
                    );
                }
                let next_keyword = match new_keyword {
                    Some(new_keyword) if literal => regex_escape(&new_keyword),
                    Some(new_keyword) => new_keyword,
                    None => existing.keyword.clone(),
                };
                let updated = HighlightRule {
                    keyword: next_keyword,
                    name: name.unwrap_or_else(|| existing.name.clone()),
                    color: color.unwrap_or_else(|| existing.color.clone()),
                    enabled: existing.enabled,
                    is_regex: true,
                    is_case_sensitive: case_sensitive.unwrap_or(existing.is_case_sensitive),
                };
                let rules: Vec<HighlightRule> = match remote {
                    Some(alias) => {
                        remote_config(
                            alias,
                            reqwest::Method::POST,
                            "/highlight/rules/update",
                            Some(serde_json::json!({ "keyword": keyword, "rule": updated })),
                        )
                        .await?
                    }
                    None => update_highlight_rule(&keyword, updated)?,
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&rules)?);
                } else {
                    println!("Updated highlight rule '{}'.", keyword);
                }
            }
            HighlightCommands::Remove {
                keyword,
                force,
                json,
            } => {
                let rules: Vec<HighlightRule> = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        let current: Vec<HighlightRule> =
                            remote_config(alias, reqwest::Method::GET, "/highlight/rules", None)
                                .await?;
                        find_highlight_rule(&current, &keyword)?;
                        if !force {
                            refuse_removal_without_force(
                                "highlight",
                                &keyword,
                                "The terminal stops painting matches for it.",
                            );
                        }
                        remote_config(
                            alias,
                            reqwest::Method::POST,
                            "/highlight/rules/delete",
                            Some(serde_json::json!({ "keyword": keyword, "force": true })),
                        )
                        .await?
                    }
                    None => {
                        find_highlight_rule(&list_highlight_rules(), &keyword)?;
                        if !force {
                            refuse_removal_without_force(
                                "highlight",
                                &keyword,
                                "The terminal stops painting matches for it.",
                            );
                        }
                        delete_highlight_rule(&keyword)?
                    }
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&rules)?);
                } else {
                    println!("Removed highlight rule '{}'.", keyword);
                    println!("`agent2ssh highlight reset` restores the built-in set.");
                }
            }
            HighlightCommands::Reset { json } => {
                let rules: Vec<HighlightRule> = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(
                            alias,
                            reqwest::Method::POST,
                            "/highlight/rules/reset",
                            Some(serde_json::json!({})),
                        )
                        .await?
                    }
                    None => reset_highlight_rules()?,
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&rules)?);
                } else {
                    println!("Restored {} built-in highlight rule(s).", rules.len());
                }
            }
        },
        Commands::Algo { command } => match command {
            AlgoCommands::Get { json } => {
                let state: AlgoPrefsState = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(alias, reqwest::Method::GET, "/algo/prefs", None).await?
                    }
                    None => AlgoPrefsState::snapshot(),
                };
                print_algo_prefs(&state, json)?;
            }
            AlgoCommands::Set {
                kex,
                hostkey,
                cipher_cs,
                cipher_sc,
                mac_cs,
                mac_sc,
                comp_cs,
                comp_sc,
                json,
            } => {
                if [
                    &kex, &hostkey, &cipher_cs, &cipher_sc, &mac_cs, &mac_sc, &comp_cs, &comp_sc,
                ]
                .iter()
                .all(|value| value.is_none())
                {
                    anyhow::bail!(
                        "nothing to set: pass at least one of --kex, --hostkey, --cipher-cs, \
                         --cipher-sc, --mac-cs, --mac-sc, --comp-cs, --comp-sc"
                    );
                }
                // Start from what is in effect — this machine's file, or the
                // daemon's — and override only what was given, so setting one list
                // does not silently reset the other seven.
                let starter: AlgoPrefsState = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(alias, reqwest::Method::GET, "/algo/prefs", None).await?
                    }
                    None => AlgoPrefsState::snapshot(),
                };
                let mut next: SshAlgoPrefs = starter.prefs;
                if let Some(value) = kex {
                    next.kex = value;
                }
                if let Some(value) = hostkey {
                    next.hostkey = value;
                }
                if let Some(value) = cipher_cs {
                    next.cipher_cs = value;
                }
                if let Some(value) = cipher_sc {
                    next.cipher_sc = value;
                }
                if let Some(value) = mac_cs {
                    next.mac_cs = value;
                }
                if let Some(value) = mac_sc {
                    next.mac_sc = value;
                }
                if let Some(value) = comp_cs {
                    next.comp_cs = value;
                }
                if let Some(value) = comp_sc {
                    next.comp_sc = value;
                }
                let state: AlgoPrefsState = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(
                            alias,
                            reqwest::Method::PUT,
                            "/algo/prefs",
                            Some(serde_json::to_value(&next)?),
                        )
                        .await?
                    }
                    None => {
                        save_algo_prefs(&next)?;
                        AlgoPrefsState::snapshot()
                    }
                };
                print_algo_prefs(&state, json)?;
            }
            AlgoCommands::Clear { json } => {
                let state: AlgoPrefsState = match remote_alias(daemon_alias.as_deref()) {
                    Some(alias) => {
                        remote_config(alias, reqwest::Method::DELETE, "/algo/prefs", None).await?
                    }
                    None => {
                        reset_algo_prefs()?;
                        AlgoPrefsState::snapshot()
                    }
                };
                if json {
                    println!("{}", serde_json::to_string_pretty(&state)?);
                } else {
                    println!(
                        "Cleared the algorithm overrides; the built-in safe defaults are in effect."
                    );
                }
            }
        },
        Commands::Playbook { command } => match command {
            PlaybookCommands::List { json } => {
                let playbooks = agent2ssh::list_playbooks_core()?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&playbooks)?);
                } else if playbooks.is_empty() {
                    println!("No playbooks configured.");
                } else {
                    for pb in &playbooks {
                        let step_count = pb
                            .advanced_steps
                            .as_ref()
                            .map(|a| a.len())
                            .unwrap_or(pb.steps.len());
                        println!("{}\t{} step(s)\t{}", pb.name, step_count, pb.description);
                    }
                }
            }
            PlaybookCommands::Run {
                name,
                host,
                force,
                params,
                reason,
                change_id,
                json,
            } => {
                let params_map = parse_cli_params(params);
                let source = source_from_transport();
                let approved_steps = authorize_local_playbook_run(
                    &name,
                    &host,
                    force,
                    &params_map,
                    reason.clone(),
                    change_id.clone(),
                    &source,
                )
                .await?;
                let result = run_playbook_core_with_source_and_approved_steps(
                    &name,
                    &host,
                    force,
                    if params_map.is_empty() {
                        None
                    } else {
                        Some(&params_map)
                    },
                    reason,
                    change_id,
                    Some(source),
                    &approved_steps,
                )
                .await?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&result)?);
                } else if result.success {
                    println!(
                        "Playbook '{}' completed on '{}' ({} step(s), {}ms).",
                        result.playbook,
                        result.host,
                        result.steps_completed.len(),
                        result.total_duration_ms
                    );
                } else {
                    eprintln!(
                        "Playbook '{}' failed on '{}' after {} step(s) ({}ms).",
                        result.playbook,
                        result.host,
                        result.steps_completed.len(),
                        result.total_duration_ms
                    );
                    if let Some(last) = result.steps_completed.last() {
                        if let Some(ref err) = last.error {
                            eprintln!("Error at step {}: {}", last.step, err);
                        }
                    }
                    std::process::exit(1);
                }
            }
            PlaybookCommands::DryRun { name, params } => {
                let params_map = parse_cli_params(params);
                let dry_run = dry_run_playbook(&name, &params_map)?;
                println!("Playbook: {}", dry_run.playbook);
                println!("Steps:");
                for step in &dry_run.steps {
                    println!("  [{}] Template: {}", step.step, step.command_template);
                    println!("         Resolved: {}", step.command_resolved);
                    if !step.params_used.is_empty() {
                        println!("         Params:   {}", step.params_used.join(", "));
                    }
                }
            }
        },
        Commands::Metrics { command } => match command {
            MetricsCommands::Trend { period, json } => {
                let trend_period = match period.to_lowercase().as_str() {
                    "24h" | "last24h" => TrendPeriod::Last24h,
                    "7d" | "last7d" => TrendPeriod::Last7d,
                    "30d" | "last30d" => TrendPeriod::Last30d,
                    "all" => TrendPeriod::All,
                    other => {
                        anyhow::bail!("unknown period '{}'. Use: 24h, 7d, 30d, or all", other);
                    }
                };
                let trend = compute_metrics_trend(trend_period)?;
                if json {
                    println!("{}", serde_json::to_string_pretty(&trend)?);
                } else {
                    println!("Metrics Trend ({})", period);
                    println!("{:-<60}", "");
                    println!("Total executions : {}", trend.total_executions);
                    println!("Successful       : {}", trend.success_count);
                    println!("Failed           : {}", trend.failure_count);
                    println!("Blocked          : {}", trend.blocked_count);
                    println!("Failure rate     : {:.1}%", trend.failure_rate * 100.0);
                    println!("Avg duration     : {:.1}ms", trend.avg_duration_ms);
                    println!();
                    println!("Risk distribution:");
                    println!("  low     : {}", trend.risk_distribution.low);
                    println!("  medium  : {}", trend.risk_distribution.medium);
                    println!("  high    : {}", trend.risk_distribution.high);
                    println!("  blocked : {}", trend.risk_distribution.blocked);
                    if !trend.top_hosts.is_empty() {
                        println!();
                        println!("Top hosts:");
                        for h in &trend.top_hosts {
                            println!("  {:<20} {} executions", h.host, h.count);
                        }
                    }
                }
            }
        },
        Commands::Events { json } => {
            let mut rx = subscribe_events();
            println!("Subscribed to event stream (Ctrl+C to exit)...");
            loop {
                match rx.recv().await {
                    Ok(event) => {
                        if json {
                            println!("{}", serde_json::to_string(&event)?);
                        } else {
                            println!(
                                "[{}] {} {}",
                                event.timestamp.format("%H:%M:%S"),
                                serde_json::to_string(&event.event_type)?,
                                serde_json::to_string(&event.data)?,
                            );
                        }
                    }
                    // Lagged is recoverable: report the gap and keep streaming.
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                        eprintln!("Event stream lagged: {skipped} events skipped");
                        continue;
                    }
                    Err(e) => {
                        eprintln!("Event stream error: {}", e);
                        break;
                    }
                }
            }
        }
        Commands::Integrate { command } => run_integrate_command(command)?,
        Commands::VersionCheck { repo, json } => {
            let repo = repo.as_deref().unwrap_or("lengyuqu/agent2ssh");
            // Validate repo format
            let repo_parts: Vec<&str> = repo.split('/').collect();
            if repo_parts.len() != 2
                || repo_parts.iter().any(|part| part.is_empty())
                || repo.chars().any(|c| c.is_whitespace())
            {
                return Err(anyhow::anyhow!(
                    "invalid repo format '{}': expected 'owner/name'",
                    repo
                ));
            }
            let local_version = env!("CARGO_PKG_VERSION");
            let client = reqwest::Client::builder()
                .redirect(reqwest::redirect::Policy::none())
                .user_agent(format!("agent2ssh/{local_version}"))
                .timeout(std::time::Duration::from_secs(10))
                .build()?;
            let url = format!("https://github.com/{}/releases/latest", repo);
            let resp = client.get(&url).send().await?;
            if !resp.status().is_redirection() {
                if json {
                    println!(
                        "{}",
                        serde_json::json!({
                            "error": format!("expected redirect from GitHub, got status {}", resp.status()),
                            "url": url,
                        })
                    );
                } else {
                    eprintln!(
                        "error: GitHub returned status {} (expected redirect)",
                        resp.status()
                    );
                }
                return Ok(());
            }
            let location = resp
                .headers()
                .get("location")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("");
            let latest_tag = location
                .rsplit("/releases/tag/")
                .next()
                .unwrap_or("")
                .trim_end_matches('/');
            if latest_tag.is_empty() {
                return Err(anyhow::anyhow!(
                    "could not parse release tag from redirect: {}",
                    location
                ));
            }
            let normalized_tag = latest_tag.trim_start_matches(['v', 'V']);
            let compat = agent2ssh::remote::check_version_compatibility(Some(normalized_tag));
            if json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "local_version": local_version,
                        "latest_version": latest_tag,
                        "compatible": compat.compatible,
                        "message": compat.message,
                        "repo": repo,
                    }))?
                );
            } else {
                println!("Local version:  {}", local_version);
                println!("Latest version: {}", latest_tag);
                println!("Status:         {}", compat.message);
                if latest_tag.trim_start_matches('v') != local_version {
                    println!(
                        "URL:            https://github.com/{}/releases/tag/{}",
                        repo, latest_tag
                    );
                }
            }
        }
    }

    Ok(())
}

// ── Integrate command ────────────────────────────────────────────────────────

fn integrate_skill_dir(dir: Option<PathBuf>) -> Result<PathBuf> {
    match dir {
        Some(dir) => Ok(dir),
        None => agent2ssh::integrate::default_skill_dir(),
    }
}

fn print_skill_status(status: &agent2ssh::integrate::AgentSkillStatus, json: bool) -> Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(status)?);
        return Ok(());
    }
    println!("Skill directory: {}", status.dir);
    if status.installed {
        println!(
            "Installed:       yes (version {})",
            status.installed_version.as_deref().unwrap_or("unknown")
        );
    } else {
        println!("Installed:       no");
    }
    println!(
        "Bundled version: {}",
        status.available_version.as_deref().unwrap_or("unknown")
    );
    if status.update_available {
        println!("Update available — run `agent2ssh integrate skill install` to update.");
    }
    Ok(())
}

fn run_integrate_command(command: IntegrateCommands) -> Result<()> {
    match command {
        IntegrateCommands::Prompt {
            target,
            with_report,
            lang,
        } => {
            let prompts = guided::prompts(lang == "en");
            let text = match target.as_str() {
                "mcp" => prompts.mcp,
                "skill" => prompts.skill,
                _ => prompts.both,
            };
            println!("{text}");
            if with_report {
                println!("\n{}", prompts.report);
            }
        }
        IntegrateCommands::Bind { id, config } => {
            guided::bind(&id, &config)?;
            println!("Bound guided-{id}. Reload the client and verify with ssh_load_tools.");
        }
        IntegrateCommands::Report { id, kind, status } => {
            println!(
                "{}",
                serde_json::to_string(&guided::report(id, kind, status)?)?
            );
        }
        IntegrateCommands::Reports => {
            println!("{}", serde_json::to_string_pretty(&guided::reports()?)?);
        }
        IntegrateCommands::Forget { receipt } => {
            anyhow::ensure!(
                guided::forget(receipt)?,
                "report changed or no longer exists"
            );
            println!("Forgot report {receipt}");
        }
        IntegrateCommands::List { json } => {
            let statuses = agent2ssh::integrate::list_mcp_client_configs()?;
            if json {
                println!("{}", serde_json::to_string_pretty(&statuses)?);
            } else {
                println!("{:<16} {:<16} {:<14} CONFIG", "CLIENT", "NAME", "STATUS");
                println!("{:-<70}", "");
                for status in &statuses {
                    println!(
                        "{:<16} {:<16} {:<14} {}",
                        status.id, status.name, status.status, status.config_path
                    );
                }
                println!();
                println!("Register a client:   agent2ssh integrate add <client>");
                println!("Install the skill:   agent2ssh integrate skill install");
            }
        }
        IntegrateCommands::Add { client, json } => {
            let result = agent2ssh::integrate::configure_mcp_client(&client)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&result)?);
            } else {
                println!("{}", result.message);
                println!("Config:  {}", result.config_path);
                if let Some(backup) = &result.backup_path {
                    println!("Backup:  {}", backup);
                }
                println!("Command: {}", result.command);
            }
        }
        IntegrateCommands::Rm { client, json } => {
            let result = agent2ssh::integrate::uninstall_mcp_client(&client)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&result)?);
            } else {
                println!("{}", result.message);
                if let Some(backup) = &result.backup_path {
                    println!("Backup: {}", backup);
                }
            }
        }
        IntegrateCommands::Skill { command } => match command {
            IntegrateSkillCommands::Status { dir, json } => {
                let dir = integrate_skill_dir(dir)?;
                let status = agent2ssh::integrate::agent_skill_status_at(&dir);
                print_skill_status(&status, json)?;
            }
            IntegrateSkillCommands::Install { dir, json } => {
                let dir = integrate_skill_dir(dir)?;
                let status = agent2ssh::integrate::install_agent_skill_at(&dir)?;
                if !json {
                    println!("Skill installed to {}", status.path);
                }
                print_skill_status(&status, json)?;
            }
            IntegrateSkillCommands::Uninstall { dir, json } => {
                let dir = integrate_skill_dir(dir)?;
                let removed = agent2ssh::integrate::uninstall_agent_skill_at(&dir)?;
                if json {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&serde_json::json!({
                            "dir": dir.display().to_string(),
                            "removed": removed,
                        }))?
                    );
                } else if removed {
                    println!("Skill removed from {}", dir.display());
                } else {
                    println!("No skill installed at {}", dir.display());
                }
            }
        },
    }
    Ok(())
}

fn parse_cli_params(params: Option<Vec<String>>) -> HashMap<String, String> {
    let mut map = HashMap::new();
    if let Some(items) = params {
        for item in items {
            if let Some(pos) = item.find('=') {
                let key = item[..pos].to_string();
                let value = item[pos + 1..].to_string();
                map.insert(key, value);
            }
        }
    }
    map
}

fn daemon_binary_path() -> Result<std::path::PathBuf> {
    let exe = std::env::current_exe()?;
    let daemon_dir = exe
        .parent()
        .context("failed to resolve current executable directory")?;
    #[cfg(windows)]
    let daemon_name = "agent2ssh-daemon.exe";
    #[cfg(not(windows))]
    let daemon_name = "agent2ssh-daemon";
    Ok(daemon_dir.join(daemon_name))
}

// ── Doctor command ───────────────────────────────────────────────────────────

#[derive(serde::Serialize)]
struct DoctorCheck {
    name: String,
    status: String, // "pass", "fail", "warn"
    detail: String,
}

async fn run_doctor(output_json: bool) -> Result<()> {
    let mut checks: Vec<DoctorCheck> = Vec::new();

    checks.push(DoctorCheck {
        name: "embedded SSH transport".into(),
        status: "pass".into(),
        detail: "exec, SFTP, terminal, sessions, jump hosts, connections, and forwards use the Rust backend".into(),
    });

    checks.push(DoctorCheck {
        name: "embedded key generation".into(),
        status: "pass".into(),
        detail: "Ed25519 keys are generated with the Rust backend and system CSPRNG".into(),
    });

    // 3. Check ~/.agent2ssh/ directory exists and is writable
    let config_dir = agent2ssh::config_dir()?;
    let dir_exists = config_dir.exists();
    let dir_writable = if dir_exists {
        // Try to create a temp file to verify write access
        let probe = config_dir.join(".doctor_probe");
        match std::fs::write(&probe, "ok") {
            Ok(_) => {
                let _ = std::fs::remove_file(&probe);
                true
            }
            Err(_) => false,
        }
    } else {
        false
    };
    checks.push(DoctorCheck {
        name: "config directory".into(),
        status: if dir_exists && dir_writable {
            "pass"
        } else if dir_exists {
            "warn"
        } else {
            "fail"
        }
        .into(),
        detail: format!(
            "{} ({})",
            config_dir.display(),
            if dir_exists && dir_writable {
                "exists, writable"
            } else if dir_exists {
                "exists, NOT writable"
            } else {
                "does not exist"
            }
        ),
    });

    // 4. Check hosts.json exists and is valid JSON
    let hosts_path = config_dir.join("hosts.json");
    if hosts_path.exists() {
        let hosts_valid = std::fs::read_to_string(&hosts_path)
            .ok()
            .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
            .is_some();
        checks.push(DoctorCheck {
            name: "hosts.json".into(),
            status: if hosts_valid { "pass" } else { "fail" }.into(),
            detail: if hosts_valid {
                "valid JSON".into()
            } else {
                "exists but invalid JSON".into()
            },
        });
    } else {
        checks.push(DoctorCheck {
            name: "hosts.json".into(),
            status: "warn".into(),
            detail: "not configured yet (no hosts.json)".into(),
        });
    }

    // 4b. CNB #38: surface credentials stored before phase 2. Only reported
    // when legacy (untagged) entries actually exist, so a fully-tagged store
    // adds no noise.
    let legacy_accounts = agent2ssh::secrets::legacy_tag_accounts();
    if !legacy_accounts.is_empty() {
        checks.push(DoctorCheck {
            name: "credential tags".into(),
            status: "warn".into(),
            detail: format!(
                "{} credential entr{} without a content tag ({}); run `agent2ssh secrets retag` to upgrade them",
                legacy_accounts.len(),
                if legacy_accounts.len() == 1 { "y" } else { "ies" },
                legacy_accounts.join(", ")
            ),
        });
    }

    // 5. Check daemon.token exists and permissions are 0600 (Unix)
    let token_path = config_dir.join("daemon.token");
    if token_path.exists() {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&token_path)
                .map(|m| m.permissions().mode() & 0o777)
                .unwrap_or(0o777);
            let ok = mode == 0o600;
            checks.push(DoctorCheck {
                name: "daemon.token".into(),
                status: if ok { "pass" } else { "warn" }.into(),
                detail: if ok {
                    format!("permissions 0{:o} (correct)", mode)
                } else {
                    format!("permissions 0{:o} (should be 0600)", mode)
                },
            });
        }
        #[cfg(not(unix))]
        {
            checks.push(DoctorCheck {
                name: "daemon.token".into(),
                status: "pass".into(),
                detail: "exists".into(),
            });
        }
    } else {
        checks.push(DoctorCheck {
            name: "daemon.token".into(),
            status: "warn".into(),
            detail: "not found (daemon not started?)".into(),
        });
    }

    // 6. Check daemon is running (hit /health)
    let recorded_pid = read_daemon_pid().ok().flatten();
    let daemon_running = recorded_pid.is_some_and(agent2ssh::daemon_control::daemon_matches_config);
    checks.push(DoctorCheck {
        name: "daemon health".into(),
        status: if daemon_running { "pass" } else { "warn" }.into(),
        detail: if daemon_running {
            "daemon PID and config token verified".into()
        } else {
            format!(
                "daemon PID or config token could not be verified on {}",
                agent2ssh::local_daemon_url()
            )
        },
    });

    // 7. Check optional config files
    let optional_files = [
        ("risk_rules.toml", "risk rules"),
        ("playbooks.toml", "playbooks"),
        ("remotes.toml", "remote daemons"),
        ("webhook.toml", "webhook config"),
    ];
    for (filename, label) in &optional_files {
        let path = config_dir.join(filename);
        let exists = path.exists();
        checks.push(DoctorCheck {
            name: format!("{filename} ({label})"),
            status: if exists { "pass" } else { "warn" }.into(),
            detail: if exists {
                "present".into()
            } else {
                format!("not found ({label} unavailable)")
            },
        });
    }

    // 8. Check audit log size
    if let Ok(audit_p) = audit_path() {
        if audit_p.exists() {
            let size = std::fs::metadata(&audit_p).map(|m| m.len()).unwrap_or(0);
            let size_mb = size as f64 / (1024.0 * 1024.0);
            let status = if size_mb > 10.0 { "warn" } else { "pass" };
            checks.push(DoctorCheck {
                name: "audit log".into(),
                status: status.into(),
                detail: format!("{:.2} MB ({})", size_mb, audit_p.display()),
            });
        } else {
            checks.push(DoctorCheck {
                name: "audit log".into(),
                status: "pass".into(),
                detail: "no audit log yet".into(),
            });
        }
    }

    // Output
    if output_json {
        println!("{}", serde_json::to_string_pretty(&checks)?);
    } else {
        println!("agent2ssh doctor report");
        println!("{:-<60}", "");
        for check in &checks {
            let icon = match check.status.as_str() {
                "pass" => "[PASS]",
                "fail" => "[FAIL]",
                "warn" => "[WARN]",
                _ => "[????]",
            };
            println!("{} {:<28} {}", icon, check.name, check.detail);
        }
        let fail_count = checks.iter().filter(|c| c.status == "fail").count();
        let warn_count = checks.iter().filter(|c| c.status == "warn").count();
        println!("{:-<60}", "");
        println!(
            "Summary: {} check(s), {} fail, {} warn",
            checks.len(),
            fail_count,
            warn_count
        );
        if fail_count > 0 {
            std::process::exit(1);
        }
    }

    Ok(())
}

// ── Daemon status (issue #21) ───────────────────────────────────────────────

/// Human-readable rendering of [`agent2ssh::daemon_control::DaemonStatusReport`].
/// Every line is a fact the report measured; `next` is advice, never an action.
fn print_daemon_status_report(report: &agent2ssh::daemon_control::DaemonStatusReport) {
    use agent2ssh::daemon_control::{
        DaemonPidRecord, DaemonVerdict, HealthObservation, PidLockObservation, PidObservation,
        TokenObservation,
    };

    let record = match &report.record {
        DaemonPidRecord::Missing => "missing".to_string(),
        DaemonPidRecord::Pid { pid } => format!("pid {pid}"),
        DaemonPidRecord::Malformed { raw, reason } => {
            format!("malformed ({reason}): {raw:?}")
        }
        DaemonPidRecord::Unreadable { reason } => format!("unreadable: {reason}"),
        DaemonPidRecord::NotARegularFile => "not a regular file".to_string(),
    };
    let process = match &report.observation {
        None => "not applicable".to_string(),
        Some(PidObservation::Absent) => "absent (OS reports no such process)".to_string(),
        Some(PidObservation::Live { start_time }) => {
            format!("live (start_time {start_time}; seconds, not identity)")
        }
        Some(PidObservation::Zombie) => "terminated (zombie)".to_string(),
        Some(PidObservation::Denied { reason }) => format!("not observable: {reason}"),
        Some(PidObservation::Unknown { reason }) => format!("unknown: {reason}"),
    };
    let health = match &report.health {
        HealthObservation::Inactive => "no endpoint answered".to_string(),
        HealthObservation::Reporting {
            pid,
            same_pid,
            config_dir_matches,
        } => {
            let pid = if *same_pid {
                format!("pid {pid} (recorded)")
            } else {
                format!("pid {pid} (NOT the recorded pid)")
            };
            let dir = match config_dir_matches {
                Some(true) => "config dir matches",
                Some(false) => "config dir DIFFERS",
                None => "config dir not reported (older daemon)",
            };
            format!("{pid}, {dir}")
        }
    };
    let token = match report.token {
        TokenObservation::Accepted => "accepted",
        TokenObservation::Rejected => "rejected",
        TokenObservation::Missing => "no token file",
        TokenObservation::NotChecked => "not checked",
    };
    let lock = match report.pid_lock {
        PidLockObservation::Free => "free",
        PidLockObservation::Held => "held by another process",
        PidLockObservation::Unknown => "unknown",
    };
    let verdict = match report.verdict {
        DaemonVerdict::Healthy => "healthy (identity still unbound, see #22)",
        DaemonVerdict::RunningUnhealthy => "running, health endpoint silent",
        DaemonVerdict::Unverified => "unverified",
        DaemonVerdict::Stale => "stale record",
        DaemonVerdict::Damaged => "damaged record",
        DaemonVerdict::NotRunning => "not running",
    };

    println!("Daemon status");
    println!("  config dir: {}", report.config_dir);
    println!("  pid file:   {}", report.pid_path);
    println!("  token file: {}", report.token_path);
    println!("  log file:   {}", report.log_path);
    println!("  pid lock:   {lock}");
    println!("  record:     {record}");
    println!("  process:    {process}");
    println!("  health:     {health}");
    println!("  token:      {token}");
    println!("  verdict:    {verdict}");
    println!("  next:       {}", report.next_step);
    if !matches!(report.health, HealthObservation::Inactive) {
        if let Some(body) = daemon_health_body_blocking() {
            println!("  /health:    {body}");
        }
    }
}

async fn run_daemon_doctor(alias: &str, output_json: bool) -> Result<()> {
    let diagnostic = diagnose_daemon(alias).await?;

    if output_json {
        println!("{}", serde_json::to_string_pretty(&diagnostic)?);
    } else {
        println!("Daemon diagnostic: {}", diagnostic.alias);
        println!("URL: {}", diagnostic.url);
        println!("{:-<60}", "");
        for check in &diagnostic.checks {
            let icon = match check.status {
                agent2ssh::remote::DiagnosticStatus::Ok => "[PASS]",
                agent2ssh::remote::DiagnosticStatus::Warning => "[WARN]",
                agent2ssh::remote::DiagnosticStatus::Error => "[FAIL]",
            };
            println!("{} {:<24} {}", icon, check.name, check.message);
            if let Some(ref details) = check.details {
                println!("  {:<26} {}", "", details);
            }
        }
        println!("{:-<60}", "");
        let overall_icon = match diagnostic.overall_status {
            agent2ssh::remote::DiagnosticStatus::Ok => "OK",
            agent2ssh::remote::DiagnosticStatus::Warning => "WARNING",
            agent2ssh::remote::DiagnosticStatus::Error => "ERROR",
        };
        println!(
            "Overall: {} ({} check(s))",
            overall_icon,
            diagnostic.checks.len()
        );

        if diagnostic.overall_status == agent2ssh::remote::DiagnosticStatus::Error {
            std::process::exit(1);
        }
    }

    Ok(())
}

fn read_redirected_host_secret() -> Result<Zeroizing<String>> {
    use std::io::{IsTerminal, Read};
    const LIMIT: u64 = 64 * 1024;
    let stdin = std::io::stdin();
    if stdin.is_terminal() {
        anyhow::bail!(
            "secret input requires redirected stdin; use a no-echo shell prompt and pipe the value"
        );
    }
    let mut bytes = Zeroizing::new(Vec::new());
    stdin
        .lock()
        .take(LIMIT + 1)
        .read_to_end(&mut bytes)
        .context("failed to read secret from stdin")?;
    if bytes.len() > LIMIT as usize {
        anyhow::bail!("secret input exceeds 65536 bytes");
    }
    let size = bytes.len();
    if bytes.ends_with(b"\r\n") {
        bytes.truncate(size - 2);
    } else if bytes.ends_with(b"\n") {
        bytes.truncate(size - 1);
    }
    // Windows PowerShell 5.1 writes a UTF-8 BOM ahead of the payload when the
    // producer is a native command (`"secret" | agent2ssh ...`). Measured on
    // 10.0.26300: it happens even with `$OutputEncoding` set to a BOM-less
    // encoder, so the pipe's first three bytes are not part of the secret and
    // cannot be left in — an invisible U+FEFF prefix makes authentication fail
    // while the password looks identical on screen.
    if bytes.starts_with(&[0xef, 0xbb, 0xbf]) {
        bytes.drain(..3);
    }
    if bytes.is_empty() {
        anyhow::bail!("secret input is empty");
    }
    let value =
        std::str::from_utf8(&bytes).map_err(|_| anyhow::anyhow!("secret input must be UTF-8"))?;
    if agent2ssh::secrets::is_secret_ref(value) {
        anyhow::bail!("secret input is a reserved credential reference");
    }
    Ok(Zeroizing::new(value.to_owned()))
}

fn clean_optional(value: Option<String>) -> Option<String> {
    value
        .map(|item| item.trim().to_string())
        .filter(|item| !item.is_empty())
}

fn print_host_row(host: &HostProfile, summary: Option<&agent2ssh::host_context::HostSummary>) {
    let target = format!(
        "{}{}:{}",
        host.user
            .as_ref()
            .map(|u| format!("{u}@"))
            .unwrap_or_default(),
        host.host,
        host.port.unwrap_or(22)
    );
    let mut metadata = Vec::new();
    if let Some(env) = &host.env {
        metadata.push(format!("env={env}"));
    }
    if let Some(role) = &host.role {
        metadata.push(format!("role={role}"));
    }
    if let Some(owner) = &host.owner {
        metadata.push(format!("owner={owner}"));
    }
    if !host.tags.is_empty() {
        metadata.push(format!("tags={}", host.tags.join(",")));
    }

    if let Some(summary) = summary {
        if let Some(profile) = summary.profile {
            let profile = serde_json::json!(profile);
            for field in ["identity", "sudo", "su"] {
                if let Some(state) = profile[field].as_str() {
                    metadata.push(format!("{field}={state}"));
                }
            }
        }
        if let Some(memory) = summary.memory {
            metadata.push(format!("memory={}", memory.count));
        }
        for (field, error) in [
            ("profile_error", &summary.profile_error),
            ("memory_error", &summary.memory_error),
        ] {
            if let Some(error) = error {
                metadata.push(format!("{field}={}", error.code.as_str()));
            }
        }
    }

    if metadata.is_empty() {
        println!("{}\t{}", host.name, target);
    } else {
        println!("{}\t{}\t{}", host.name, target, metadata.join(" "));
    }
}

/// Print a redaction rule set for a terminal.
fn print_redact_rules(rules: &[RedactRuleInfo], json: bool) -> Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(rules)?);
        return Ok(());
    }
    if rules.is_empty() {
        // An empty set is not a neutral "nothing configured" state: it is a set
        // that redacts nothing, and the desktop renders the same fact as a
        // warning rather than an empty list.
        println!(
            "No redaction rules — nothing is redacted. `agent2ssh redact reset` restores the built-in set."
        );
        return Ok(());
    }
    for rule in rules {
        let origin = if rule.is_builtin {
            "built-in"
        } else {
            "custom"
        };
        println!("{origin:<8}  {}\t{}", rule.pattern, rule.replacement);
    }
    Ok(())
}

/// Truncate a table cell to `width` characters, marking the cut with an ellipsis.
/// Counts characters, not bytes, so a container image with non-ASCII characters
/// does not get cut mid-codepoint.
fn truncate_cell(value: &str, width: usize) -> String {
    if value.chars().count() <= width {
        return value.to_string();
    }
    let kept: String = value.chars().take(width.saturating_sub(1)).collect();
    format!("{kept}…")
}

/// Print discovered container targets as a table, or explain why the list is
/// empty. The empty case lists every runtime with its state, so "no containers
/// running" is distinguishable from "no runtime installed".
/// Print `containers open` as either a JSON envelope (protocol 1) or a single
/// human line, and exit 1 on any refusal or failure. On success it says only
/// that the terminal request was handed off; it never claims a shell entered
/// the container.
fn print_container_open_outcome(
    json: bool,
    request: &agent2ssh::container_terminal::ContainerOpenRequest,
    outcome: Result<
        agent2ssh::container_terminal::ContainerOpenReceipt,
        agent2ssh::container_terminal::ContainerOpenError,
    >,
) -> Result<()> {
    use std::io::Write;
    let (ok, code, message, target) = match outcome {
        Ok(receipt) => (
            true,
            "launch_requested",
            format!(
                "Requested the system terminal to open container '{}'. This only hands the request to the terminal; it does not confirm that a shell started inside the container.",
                receipt.target.container_name
            ),
            Some(receipt.target),
        ),
        Err(error) => (false, error.code.as_str(), error.message, None),
    };
    if json {
        let mut payload = serde_json::json!({
            "protocol": 1,
            "ok": ok,
            "code": code,
            "message": message,
        });
        if let Some(target) = &target {
            payload["terminal"] = serde_json::json!("Terminal.app");
            payload["target"] = serde_json::to_value(target)?;
        } else {
            payload["request"] = serde_json::json!({
                "platform": request.platform.id(),
                "context": &request.context,
                "target_id": &request.target_id,
                "container_id": &request.container_id,
                "namespace": &request.namespace,
                "instance_id": &request.instance_id,
            });
        }
        println!("{}", serde_json::to_string(&payload)?);
    } else if ok {
        println!("{message}");
    } else {
        eprintln!("{message}");
    }
    std::io::stdout().flush().ok();
    std::io::stderr().flush().ok();
    if !ok {
        std::process::exit(1);
    }
    Ok(())
}

fn print_container_targets(targets: &[agent2ssh::ContainerDiscoveryTarget]) {
    if !targets.is_empty() {
        println!(
            "{:<8} {:<24} {:<30} {:<18} CONTEXT",
            "PLATFORM", "NAME", "IMAGE", "STATUS"
        );
        println!("{:-<100}", "");
        for target in targets {
            println!(
                "{:<8} {:<24} {:<30} {:<18} {}",
                target.platform.id(),
                truncate_cell(&target.container_name, 24),
                truncate_cell(&target.image, 30),
                truncate_cell(&target.status, 18),
                target.context
            );
        }
        println!(
            "\n{} target(s). Use --json for the exec argv of each target.",
            targets.len()
        );
        return;
    }

    println!("No containers found.");
    let infos = agent2ssh::container_runtime::infos();
    let any_available = infos.iter().any(|info| info.available);
    if any_available {
        println!("\nChecked runtimes:");
    } else {
        println!("\nNo container runtime is available on this host:");
    }
    for info in &infos {
        let state = match (&info.binary, &info.unsupported_reason) {
            (Some(binary), _) if info.service_running == Some(false) => format!(
                "{binary} — service not running; start it with `{}`",
                info.start_command
                    .as_deref()
                    .unwrap_or("agent2ssh containers start")
            ),
            (Some(binary), _) => binary.clone(),
            (None, Some(reason)) => format!("unavailable — {reason}"),
            (None, None) => "not installed".to_string(),
        };
        let marker = if info.selected { "*" } else { " " };
        println!(
            "{marker} {:<8} {:<22} {}",
            info.runtime.id(),
            info.display_name,
            state
        );
    }
    println!("\nPass --all to include stopped containers, or --runtime <id> to narrow discovery.");
}

/// Print a highlight rule set for a terminal.
fn print_highlight_rules(rules: &[HighlightRule], json: bool) -> Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(rules)?);
        return Ok(());
    }
    if rules.is_empty() {
        println!("No highlight rules.");
        return Ok(());
    }
    for rule in rules {
        // `is_regex` is deliberately not a column: every rule is stored as a
        // regex (a literal one is escaped first), so the field is `true` for
        // every rule the user can create and printing it would say "regex" about
        // a rule they wrote with --literal.
        println!(
            "{}\t{}\t{}\t{}\t{}",
            rule.keyword,
            rule.name,
            rule.color,
            if rule.enabled { "enabled" } else { "disabled" },
            if rule.is_case_sensitive {
                "case-sensitive"
            } else {
                "case-insensitive"
            },
        );
    }
    Ok(())
}

/// Print the SSH algorithm preferences and where they came from.
fn print_algo_prefs(state: &AlgoPrefsState, json: bool) -> Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(state)?);
        return Ok(());
    }
    let source = if state.custom {
        "overridden by ssh_algos.json"
    } else {
        "built-in defaults"
    };
    println!("SSH algorithm preferences ({source})");
    let prefs = &state.prefs;
    for (label, value) in [
        ("kex", &prefs.kex),
        ("hostkey", &prefs.hostkey),
        ("cipher_cs", &prefs.cipher_cs),
        ("cipher_sc", &prefs.cipher_sc),
        ("mac_cs", &prefs.mac_cs),
        ("mac_sc", &prefs.mac_sc),
        ("comp_cs", &prefs.comp_cs),
        ("comp_sc", &prefs.comp_sc),
    ] {
        // An empty list means "whatever libssh2 would do", which reads as a
        // missing value if it is printed as nothing at all.
        let shown = if value.is_empty() {
            "(libssh2 default)"
        } else {
            value.as_str()
        };
        println!("{label:<10}  {shown}");
    }
    Ok(())
}

/// The one rule whose pattern is `pattern`, or an error naming the pattern.
///
/// Looking the rule up before acting is what lets a mistyped pattern be reported
/// as "not found" rather than as a missing `--force`, and it is where the
/// built-in marker is read from.
fn find_redact_rule<'a>(rules: &'a [RedactRuleInfo], pattern: &str) -> Result<&'a RedactRuleInfo> {
    rules
        .iter()
        .find(|rule| rule.pattern == pattern)
        .ok_or_else(|| anyhow::anyhow!("no redaction rule matches this pattern: {pattern}"))
}

/// The one rule whose keyword is `keyword`, or an error naming the keyword.
fn find_highlight_rule<'a>(rules: &'a [HighlightRule], keyword: &str) -> Result<&'a HighlightRule> {
    rules
        .iter()
        .find(|rule| rule.keyword == keyword)
        .ok_or_else(|| anyhow::anyhow!("no highlight rule matches this keyword: {keyword}"))
}

/// Refuse an unconfirmed removal, and say what it would have changed.
///
/// The desktop asks through a confirmation dialog, and the daemon and the MCP
/// server check the same flag on their side; on the command line the flag *is*
/// the answer, so it is checked before anything is written.
///
/// Exit code 2 rather than 1: this is a refusal to act, not a failure, so a
/// script can tell "you forgot --force" apart from "that rule does not exist".
fn refuse_removal_without_force(group: &str, subject: &str, consequence: &str) {
    eprintln!("refusing to remove {group} '{subject}' without --force.");
    eprintln!("{consequence}");
    eprintln!("`agent2ssh {group} reset` restores the built-in set.");
    std::process::exit(2);
}

fn print_exec_plan(plan: &agent2ssh::ExecPlan) {
    println!("Execution Plan");
    println!("{:-<60}", "");
    println!("Overall risk : {}", plan.overall_risk);
    println!("Requires approval: {}", plan.requires_approval);
    println!("Targets ({}):", plan.targets.len());
    for target in &plan.targets {
        let status = if target.blocked {
            "BLOCKED"
        } else if target.needs_force {
            "needs --force"
        } else {
            "ok"
        };
        println!(
            "  {}\t{}\t[{}]\t{}s\t{}",
            target.host, target.host_address, target.risk_level, target.timeout_secs, status,
        );
        println!("    command: {}", target.command);
        if let Some(ref jh) = target.jump_host {
            println!("    jump host: {}", jh);
        }
    }
    if !plan.warnings.is_empty() {
        println!("Warnings:");
        for w in &plan.warnings {
            println!("  ! {}", w);
        }
    }
}

fn print_comparison(comparison: &ExecComparison) {
    println!("\n--- Result Comparison ---");
    println!("Hosts compared: {}", comparison.hosts_count);
    println!("\nExit code groups:");
    for group in &comparison.exit_code_groups {
        let code_str = group
            .exit_code
            .map(|c| c.to_string())
            .unwrap_or_else(|| "unknown".into());
        println!("  code {}: {:?}", code_str, group.hosts);
    }
    println!("\nStdout:");
    if comparison.stdout_comparison.identical {
        println!("  Identical across all hosts.");
    } else {
        println!("  Differs across hosts.");
        if !comparison.stdout_comparison.common_prefix.is_empty() {
            println!(
                "  Common prefix: {:?}...",
                comparison.stdout_comparison.common_prefix
            );
        }
        for diff in &comparison.stdout_comparison.diffs {
            let marker = if diff.differs_from_first {
                " (differs)"
            } else {
                ""
            };
            println!("  [{}]{}", diff.host, marker);
            for line in diff.output_summary.lines().take(5) {
                println!("    {}", line);
            }
        }
    }
    println!("\nStderr:");
    if comparison.stderr_comparison.identical {
        println!("  Identical across all hosts.");
    } else {
        println!("  Differs across hosts.");
        for diff in &comparison.stderr_comparison.diffs {
            let marker = if diff.differs_from_first {
                " (differs)"
            } else {
                ""
            };
            println!("  [{}]{}", diff.host, marker);
            for line in diff.output_summary.lines().take(5) {
                println!("    {}", line);
            }
        }
    }
    println!("\nSummary: {}", comparison.summary);
}

async fn run_legacy_webdav(command: LegacyWebDavCommands, alias: Option<&str>) -> Result<()> {
    use LegacyWebDavCommands::*;
    if alias.is_some_and(|alias| alias != "localhost") {
        return Err(webdav_v2_cli::Failure::new(
            "unsupported",
            "Legacy WebDAV commands operate on the CLI's local configuration. Select localhost or use WebDAV V2 on the registered daemon.",
        ).into());
    }
    if let Decrypt {
        input,
        output,
        sync_password_env,
    } = command
    {
        decrypt_webdav_backup(&input, &output, sync_password_env.as_deref())?;
        println!("Decrypted backup written to {}", output.display());
        return Ok(());
    }

    // Preserve the V1 sync startup migration, but keep its underlying
    // configuration and credential errors out of CLI diagnostics.
    if agent2ssh::migrate_plaintext_secrets().is_err() {
        eprintln!("Warning: local secret migration skipped.");
    }
    let push = matches!(command, Push { .. });
    match command {
        Push { options } | Pull { options } => {
            let json = options.json;
            let options = options.into_sync_options();
            let result = if push {
                agent2ssh::webdav_push(options).await
            } else {
                agent2ssh::webdav_pull(options).await
            }
            .map_err(legacy_webdav_error)?;
            if json {
                println!("{}", serde_json::to_string_pretty(&result)?);
            } else {
                print_webdav_result(&result);
            }
        }
        Status { options } => {
            let json = options.json;
            let mut status = agent2ssh::webdav_status(options.into_sync_options())
                .await
                .map_err(legacy_webdav_error)?;
            if status.metadata_error.is_some() {
                status.summary = "The V1 synchronization state could not be determined.".into();
                status.metadata_error = Some("A local or remote V1 marker is invalid.".into());
            }
            if json {
                println!("{}", serde_json::to_string_pretty(&status)?);
            } else {
                print_webdav_status(&status);
            }
        }
        Decrypt { .. } => unreachable!("handled before CLI startup"),
    }
    Ok(())
}

fn legacy_webdav_error(error: anyhow::Error) -> webdav_v2_cli::Failure {
    use webdav_v2_cli::Failure;
    let message = error.to_string();
    if message.starts_with("sync conflict:") {
        Failure::new(
            "sync_conflict",
            "V1 sync data changed or diverged. Review WebDAV legacy status before trying again.",
        )
    } else if message.starts_with("WebDAV upload verification failed") {
        // Keep the legacy short-write diagnostic without echoing a remote
        // file name, URL or server-supplied response.
        Failure::new(
            "webdav_upload_verification_failed",
            "WebDAV upload verification failed. Check the remote V1 backup before retrying.",
        )
    } else if message.starts_with("refusing to push configuration without a sync password") {
        Failure::new(
            "needs_credentials",
            "Set a synchronization password before pushing V1 data.",
        )
    } else if message.starts_with("remote sync marker does not exist") {
        Failure::new(
            "operation_not_found",
            "The remote V1 version marker does not exist.",
        )
    } else if message.starts_with("WebDAV URL is required") {
        Failure::new(
            "invalid_request",
            "Set the V1 WebDAV URL with --url, AGENT2SSH_WEBDAV_URL or webdav.toml.",
        )
    } else {
        // reqwest errors and TOML diagnostics can embed URLs, response bodies,
        // and whole lines from a configuration file.
        Failure::new(
            "webdav_legacy_error",
            "V1 WebDAV failed. Check the legacy settings, backup format, and service availability.",
        )
    }
}

fn decrypt_webdav_backup(
    input: &Path,
    output: &Path,
    sync_password_env: Option<&str>,
) -> Result<()> {
    use std::io::Write;

    let password_env = sync_password_env.unwrap_or("AGENT2SSH_SYNC_PASSWORD");
    let password = Zeroizing::new(std::env::var(password_env).map_err(|_| {
        anyhow::anyhow!("set {password_env} to the sync password before decrypting a backup")
    })?);
    if password.is_empty() {
        anyhow::bail!("set {password_env} to a non-empty sync password before decrypting a backup");
    }
    let encrypted = std::fs::read(input)
        .with_context(|| format!("failed to read encrypted backup {}", input.display()))?;
    if encrypted.starts_with(agent2ssh::webdav_v2::contract::ENVELOPE_MAGIC) {
        return Err(webdav_v2_cli::Failure::new(
            "unsupported",
            "Dataset V2 magic prefix detected. Use WebDAV V2 download and restore for this backup.",
        )
        .into());
    }
    let plaintext = Zeroizing::new(
        agent2ssh::decrypt_backup(password.as_bytes(), &encrypted)
            .context("failed to decrypt backup")?,
    );

    // Authenticate the complete input before creating anything. create_new
    // rejects existing files, including the input itself and symlinks.
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options
        .open(output)
        .with_context(|| format!("failed to create new output file {}", output.display()))?;
    let result = (|| -> Result<()> {
        // On Windows, drop inherited access before writing plaintext.
        restrict_file_to_owner(output)?;
        file.write_all(&plaintext)
            .with_context(|| format!("failed to write decrypted backup {}", output.display()))?;
        file.sync_all()
            .with_context(|| format!("failed to sync decrypted backup {}", output.display()))?;
        Ok(())
    })();
    drop(file);
    if result.is_err() {
        let _ = std::fs::remove_file(output);
    }
    result
}

fn print_webdav_result(result: &agent2ssh::WebDavSyncResult) {
    println!(
        "WebDAV {} complete: global_version={} sync_id={}",
        result.direction, result.global_version, result.sync_id
    );
    println!("Local backup: {}", result.backup_path);
    println!("Local marker: {}", result.marker_path);
    if result.files.is_empty() {
        println!("Files: none");
    } else {
        println!("Files:");
        for file in &result.files {
            println!("  {}\t{} bytes\t{}", file.path, file.bytes, file.sha256);
        }
    }
}

fn print_webdav_status(status: &agent2ssh::WebDavSyncStatus) {
    fn print_marker(label: &str, marker: &Option<agent2ssh::WebDavSyncMarker>) {
        match marker {
            Some(marker) => {
                println!(
                    "{label}: global_version={} direction={} updated_at={} sync_id={}",
                    marker.global_version, marker.direction, marker.updated_at, marker.sync_id
                );
                println!("  files: {}", marker.files.len());
            }
            None => println!("{label}: not initialized"),
        }
    }

    print_marker("Local", &status.local);
    print_marker("Remote", &status.remote);
    println!("State: {:?}", status.state);
    println!("Summary: {}", status.summary);
    if let Some(digest) = &status.local_digest {
        println!("Local digest: {digest}");
    }
    if let Some(digest) = &status.remote_digest {
        println!("Remote digest: {digest}");
    }
    if let Some(error) = &status.metadata_error {
        println!("Metadata warning: {error}");
    }
}

/// The raw `/health` body, when one answers, is the evidence a reader can
/// compare against the structured fields (it names pid, config dir and
/// version). It carries no credential, so it is safe to print.
fn daemon_health_body_blocking() -> Option<String> {
    let response = agent2ssh::daemon_activity::local_daemon_request(
        "GET",
        "/health",
        None,
        std::time::Duration::from_millis(500),
    )
    .ok()?;
    (response.status == 200).then_some(response.body)
}

async fn update_gate(
    alias: Option<&str>,
    action: &str,
    reason: Option<String>,
) -> Result<ExecutionGateStatus> {
    let (client, base_url, token) = daemon_client(alias)?;
    let status = daemon_json(
        client
            .post(format!("{base_url}/gate/{action}"))
            .bearer_auth(token)
            .json(&GateUpdateRequest {
                source: source_from_transport(),
                reason,
            }),
    )
    .await?;
    Ok(status)
}

fn print_gate_status(status: &ExecutionGateStatus, json: bool) -> Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(status)?);
    } else {
        println!("Execution gate: {}", status.mode);
        if let Some(updated_at) = status.updated_at.as_ref() {
            println!("Updated at: {}", updated_at);
        }
        if let Some(updated_by) = status.updated_by.as_deref() {
            println!("Updated by: {}", updated_by);
        }
        if let Some(reason) = status.reason.as_deref() {
            println!("Reason: {}", reason);
        }
    }
    Ok(())
}

fn daemon_client(alias: Option<&str>) -> Result<(reqwest::Client, String, String)> {
    let alias = alias.unwrap_or("localhost");
    let (url, token) = get_daemon(alias)?;
    let token = token.with_context(|| {
        if alias == "localhost" {
            "local daemon token not found; run `agent2ssh daemon start` before using session/forward CLI commands"
                .to_string()
        } else {
            format!("no token configured for daemon '{alias}'")
        }
    })?;
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(30))
        .build()?;
    Ok((client, url.trim_end_matches('/').to_string(), token))
}

async fn daemon_json<T: serde::de::DeserializeOwned>(
    request: reqwest::RequestBuilder,
) -> Result<T> {
    let response = request
        .send()
        .await
        .context("failed to reach daemon; run `agent2ssh daemon start` or pass --daemon <alias>")?;
    let status = response.status();
    if !status.is_success() {
        let body = response.text().await.unwrap_or_default();
        anyhow::bail!("daemon request failed ({status}): {body}");
    }
    response
        .json::<T>()
        .await
        .context("failed to parse daemon response")
}

/// Read a master password from stdin without echoing it (A12 / issue #6).
///
/// On a terminal, reuse the existing `raw_terminal` guard to disable `ECHO`
/// (and canonical input) and read byte-by-byte until Enter; a single trailing
/// line ending is implied by the Enter key, and backspace edits the buffer.
/// On a pipe or redirect there is no terminal to echo to, so read one line and
/// print no prompt — a prompt on stderr would contaminate captured output and
/// there is no way to suppress echo anyway. Only trailing `\\n`/`\\r` are
/// stripped, so leading/trailing spaces remain part of the password.
fn read_secret_line(prompt: &str) -> anyhow::Result<String> {
    use std::io::{IsTerminal, Read, Write as _};

    if !std::io::stdin().is_terminal() {
        let mut line = String::new();
        std::io::stdin().read_line(&mut line)?;
        // Same BOM story as `read_redirected_host_secret`: a 5.1 native pipe
        // precedes the payload with U+FEFF, which is an encoding marker rather
        // than a character of the password.
        let line = line.strip_prefix('\u{feff}').unwrap_or(&line);
        return Ok(line.trim_end_matches(['\n', '\r']).to_string());
    }

    let raw = raw_terminal::RawTerminal::enable()
        .map_err(|error| anyhow::anyhow!("cannot disable terminal echo: {error}"))?;
    eprint!("{prompt}");
    std::io::stderr().flush().ok();
    let mut bytes = Vec::new();
    let mut stdin = std::io::stdin().lock();
    let mut byte = [0u8; 1];
    loop {
        if stdin.read(&mut byte)? == 0 {
            break;
        }
        match byte[0] {
            b'\n' | b'\r' => break,
            0x03 => return Err(anyhow::anyhow!("master password input cancelled")),
            0x7f | 0x08 => {
                while let Some(last) = bytes.pop() {
                    if last & 0xc0 != 0x80 {
                        break;
                    }
                }
            }
            value => bytes.push(value),
        }
    }
    drop(stdin);
    drop(raw);
    eprintln!();
    String::from_utf8(bytes)
        .map_err(|error| anyhow::anyhow!("master password is not valid UTF-8: {error}"))
}

// ── G14: interactive terminal (host open) ──────────────────────────────────

#[cfg(unix)]
mod raw_terminal {
    use std::io;
    use std::os::unix::io::AsRawFd;

    /// Restores the terminal to its original state on drop.
    pub struct RawTerminal {
        original: libc::termios,
    }

    impl RawTerminal {
        pub fn enable() -> io::Result<Self> {
            let fd = io::stdin().as_raw_fd();
            let mut original = unsafe { std::mem::zeroed::<libc::termios>() };
            if unsafe { libc::tcgetattr(fd, &mut original) } != 0 {
                return Err(io::Error::last_os_error());
            }
            let mut raw = original;
            // ISIG off: Ctrl+C/Ctrl+Z arrive as raw bytes (0x03/0x1A) and are
            // forwarded to the remote PTY instead of signalling the local CLI.
            raw.c_lflag &= !(libc::ICANON | libc::ECHO | libc::ISIG | libc::IEXTEN);
            raw.c_iflag &= !(libc::IXON | libc::ICRNL | libc::BRKINT | libc::INPCK | libc::ISTRIP);
            raw.c_oflag &= !(libc::OPOST);
            raw.c_cflag |= libc::CS8;
            raw.c_cc[libc::VMIN] = 1;
            raw.c_cc[libc::VTIME] = 0;
            if unsafe { libc::tcsetattr(fd, libc::TCSANOW, &raw) } != 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(Self { original })
        }
    }

    impl Drop for RawTerminal {
        fn drop(&mut self) {
            let fd = io::stdin().as_raw_fd();
            unsafe {
                libc::tcsetattr(fd, libc::TCSANOW, &self.original);
            }
        }
    }

    pub fn terminal_size() -> (u32, u32) {
        unsafe {
            let mut ws: libc::winsize = std::mem::zeroed();
            if libc::ioctl(io::stdout().as_raw_fd(), libc::TIOCGWINSZ, &mut ws) == 0
                && ws.ws_col > 0
                && ws.ws_row > 0
            {
                return (ws.ws_col as u32, ws.ws_row as u32);
            }
        }
        (80, 24)
    }
}

#[cfg(windows)]
mod raw_terminal {
    use std::io;
    use windows_sys::Win32::System::Console::{
        GetConsoleMode, GetStdHandle, SetConsoleMode, ENABLE_ECHO_INPUT, ENABLE_LINE_INPUT,
        ENABLE_PROCESSED_INPUT, ENABLE_VIRTUAL_TERMINAL_INPUT, STD_INPUT_HANDLE,
    };

    pub struct RawTerminal {
        original: u32,
    }

    impl RawTerminal {
        pub fn enable() -> io::Result<Self> {
            let handle = unsafe { GetStdHandle(STD_INPUT_HANDLE) };
            let mut original = 0u32;
            if unsafe { GetConsoleMode(handle, &mut original) } == 0 {
                return Err(io::Error::last_os_error());
            }
            // Disable echo + line + processed input; enable VT input so control
            // chars (Ctrl+C etc.) arrive as raw bytes.
            let mut raw = original;
            raw &= !(ENABLE_ECHO_INPUT | ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT);
            raw |= ENABLE_VIRTUAL_TERMINAL_INPUT;
            if unsafe { SetConsoleMode(handle, raw) } == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(Self { original })
        }
    }

    impl Drop for RawTerminal {
        fn drop(&mut self) {
            let handle = unsafe { GetStdHandle(STD_INPUT_HANDLE) };
            unsafe {
                SetConsoleMode(handle, self.original);
            }
        }
    }

    pub fn terminal_size() -> (u32, u32) {
        (80, 24)
    }
}

#[cfg(unix)]
static RESIZE_REQUESTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

#[cfg(unix)]
extern "C" fn on_sigwinch(_sig: libc::c_int) {
    use std::sync::atomic::Ordering;
    RESIZE_REQUESTED.store(true, Ordering::SeqCst);
}

/// G14: open an interactive shell to `host_name` in the current terminal,
/// bridging raw stdin → PTY → stdout (like `ssh host`). The embedded PTY worker
/// already handles connect/TOFU/auth; this only wires the local byte streams,
/// window-size changes, and terminal raw mode.
fn run_interactive_terminal(host_name: &str, cols: Option<u32>, rows: Option<u32>) -> Result<()> {
    use std::io::{Read, Write};
    use std::sync::mpsc::RecvTimeoutError;
    use std::time::Duration;

    let host = agent2ssh::session::resolve_host(host_name)?;

    let (cols, rows) = match (cols, rows) {
        (Some(c), Some(r)) => (c.max(1), r.max(1)),
        _ => raw_terminal::terminal_size(),
    };

    let (cmd_tx, event_rx) = spawn_terminal(host, cols, rows);
    // Enable raw mode AFTER the worker spawn; `raw` restores it on drop.
    let raw = raw_terminal::RawTerminal::enable()?;

    // stdin → PTY input (blocking read on a dedicated thread).
    let stdin_tx = cmd_tx.clone();
    let stdin_thread = std::thread::spawn(move || {
        let mut buf = [0u8; 4096];
        let mut stdin = std::io::stdin().lock();
        loop {
            match stdin.read(&mut buf) {
                Ok(0) | Err(_) => {
                    let _ = stdin_tx.send(TerminalCommand::Close);
                    break;
                }
                Ok(n) => {
                    if stdin_tx
                        .send(TerminalCommand::Input(buf[..n].to_vec()))
                        .is_err()
                    {
                        break;
                    }
                }
            }
        }
    });

    #[cfg(unix)]
    unsafe {
        // Cast via pointer first to satisfy clippy::function_casts_as_integer.
        libc::signal(
            libc::SIGWINCH,
            on_sigwinch as *const () as libc::sighandler_t,
        );
    }

    let mut stdout = std::io::stdout().lock();
    loop {
        #[cfg(unix)]
        {
            use std::sync::atomic::Ordering;
            if RESIZE_REQUESTED.swap(false, Ordering::SeqCst) {
                let (c, r) = raw_terminal::terminal_size();
                let _ = cmd_tx.send(TerminalCommand::Resize { cols: c, rows: r });
            }
        }

        match event_rx.recv_timeout(Duration::from_millis(100)) {
            Ok(TerminalEvent::Connected(info)) => {
                let fp = info
                    .fingerprint_sha256
                    .unwrap_or_else(|| "unknown".to_string());
                let algo = info
                    .host_key_algorithm
                    .unwrap_or_else(|| "host-key".to_string());
                let _ = writeln!(
                    stdout,
                    "— connected to {}@{} ({algo} {fp}) —",
                    info.username, info.host
                );
                let _ = stdout.flush();
            }
            Ok(TerminalEvent::Output(data)) => {
                let _ = stdout.write_all(&data);
                let _ = stdout.flush();
            }
            Ok(TerminalEvent::Error(message)) => {
                let _ = writeln!(stdout, "\r\n[error] {message}");
                let _ = stdout.flush();
            }
            Ok(TerminalEvent::Closed) => break,
            Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) => break,
        }
    }

    let _ = cmd_tx.send(TerminalCommand::Close);
    drop(raw);
    drop(stdin_thread); // detach: the blocking read exits with the process
    Ok(())
}

#[cfg(test)]
mod machine_contract_tests {
    use super::*;

    fn args(list: &[&str]) -> impl Iterator<Item = std::ffi::OsString> {
        list.iter()
            .map(std::ffi::OsString::from)
            .collect::<Vec<_>>()
            .into_iter()
    }

    #[test]
    fn json_is_requested_by_the_flag_anywhere_before_a_double_dash() {
        assert!(json_requested(args(&["exec", "web1", "uptime", "--json"])));
        assert!(json_requested(args(&["--json", "host", "list"])));
        assert!(!json_requested(args(&["exec", "web1", "uptime"])));
        // After `--` an argument is data, not a flag: this is the command to run.
        assert!(!json_requested(args(&["exec", "web1", "--", "--json"])));
        // A flag that merely contains the word is not the flag.
        assert!(!json_requested(args(&["exec", "web1", "--json-lines"])));
        assert!(!json_requested(args(&["exec", "web1", "echo --json"])));
    }

    #[test]
    fn a_failure_is_an_object_with_the_code_the_mcp_server_would_use() {
        let error = anyhow::anyhow!("unknown host profile: nope");
        let parsed: serde_json::Value = serde_json::from_str(&failure_json(&error)).unwrap();
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["error"]["code"], "host_not_found");
        assert_eq!(parsed["error"]["message"], "unknown host profile: nope");
    }

    #[test]
    fn a_failure_message_carries_the_whole_cause_chain() {
        let error =
            anyhow::anyhow!("connection refused").context("failed to connect to 10.0.0.1:22");
        let parsed: serde_json::Value = serde_json::from_str(&failure_json(&error)).unwrap();
        assert_eq!(
            parsed["error"]["message"],
            "failed to connect to 10.0.0.1:22: connection refused"
        );
        assert_eq!(parsed["error"]["code"], "ssh_connect_failed");
    }

    #[test]
    fn a_missing_stdin_file_is_named_and_a_non_utf8_one_is_refused() {
        let error = read_stdin_source("/definitely/not/here").unwrap_err();
        assert!(
            format!("{error:#}").contains("--stdin-file /definitely/not/here"),
            "{error:#}"
        );

        let dir = std::env::temp_dir().join(format!("a2s-stdin-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let binary = dir.join("binary.bin");
        std::fs::write(&binary, [0xff, 0xfe, 0x00]).unwrap();
        let error = read_stdin_source(binary.to_str().unwrap()).unwrap_err();
        assert!(error.to_string().contains("not UTF-8 text"), "{error}");

        // Trailing newlines survive, which `--stdin "$(cat file)"` cannot do.
        let text = dir.join("text.txt");
        std::fs::write(&text, "line one\nline two\n\n").unwrap();
        assert_eq!(
            read_stdin_source(text.to_str().unwrap()).unwrap(),
            "line one\nline two\n\n"
        );
        let _ = std::fs::remove_dir_all(dir);
    }
}
