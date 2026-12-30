//! Managed operation and native credential management v1 contracts.
//! Method and prompt support are negotiated independently of protocol support.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::types::RiskLevel;

pub const VERSION: u32 = 1;
pub const PRIVILEGED_TASK_PATH: &str = "/tasks/privileged";

pub const EXEC_CAPABILITY: &str = "exec.privilege.v1";
pub const PROMPTS_CAPABILITY: &str = "prompts.privilege.v1";
pub const HOSTS_CAPABILITY: &str = "hosts.privilege.v1";

/// An unavailable daemon or missing exact capability leaves no path to submit
/// a managed request. Use the capabilities of the daemon that will execute it.
pub fn require_exec_capability(
    capabilities: Option<&[String]>,
) -> Result<(), PrivilegeErrorCodeV1> {
    let Some(capabilities) = capabilities else {
        return Err(PrivilegeErrorCodeV1::DaemonUnavailable);
    };
    if capabilities.iter().any(|value| value == EXEC_CAPABILITY) {
        Ok(())
    } else {
        Err(PrivilegeErrorCodeV1::PrivilegeVersionUnsupported)
    }
}

/// Protocol support alone does not enable either method. A missing method
/// list provides no method support; the daemon still checks the chosen host.
pub fn require_method_support(
    capabilities: Option<&[String]>,
    methods: Option<&[PrivilegeMethodV1]>,
    method: PrivilegeMethodV1,
) -> Result<(), PrivilegeErrorCodeV1> {
    require_exec_capability(capabilities)?;
    if methods.is_some_and(|methods| methods.contains(&method)) {
        Ok(())
    } else {
        Err(PrivilegeErrorCodeV1::UnsupportedOperation)
    }
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PrivilegeMethodV1 {
    #[default]
    Sudo,
    Su,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum OutputModeV1 {
    Separate,
    Combined,
}

/// Dedicated managed submission. Keep the ordinary ExecRequest unchanged.
/// The daemon selects the target and authenticates the caller independently.
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct PrivilegedTaskRequestV1 {
    pub request_id: String,
    pub host: String,
    pub command: String,
    #[serde(default)]
    pub method: PrivilegeMethodV1,
    pub timeout_secs: Option<u64>,
    pub required_output_mode: Option<OutputModeV1>,
    pub reason: Option<String>,
    pub change_id: Option<String>,
    pub side_effect: Option<String>,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PrivilegeTargetV1 {
    Root,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "mode", rename_all = "snake_case", deny_unknown_fields)]
pub enum OperationIdentityV1 {
    Login,
    Privileged {
        method: PrivilegeMethodV1,
        target_account: PrivilegeTargetV1,
    },
}

/// Visible part of a server-resolved plan. A live approval must also bind
/// server-side routing, policy and credential revisions to this operation.
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct OperationPlanV1 {
    pub host: String,
    pub login_account: String,
    pub identity: OperationIdentityV1,
    pub command: String,
    pub source: String,
    pub reason: Option<String>,
    pub change_id: Option<String>,
    pub side_effect: Option<String>,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PreviewDecisionV1 {
    Allowed,
    ApprovalRequired,
    Rejected,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct OperationPreviewV1 {
    pub plan: OperationPlanV1,
    pub effective_risk: RiskLevel,
    pub decision: PreviewDecisionV1,
    pub may_require_user_input: bool,
}

/// An edit to the business command. Another host, method, or identity requires
/// a new request. The server rechecks the edited command before dispatch.
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ApprovalRewriteV1 {
    pub command: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct DesktopApprovalViewV1 {
    pub daemon_instance_id: String,
    pub task_id: String,
    pub plan_id: String,
    pub approval_id: String,
    pub preview: OperationPreviewV1,
    pub expires_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ApprovalBasisV1 {
    UserApproved,
    ModeSkipped,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TaskStatusV1 {
    Queued,
    WaitingApproval,
    Running,
    Cancelling,
    Succeeded,
    Failed,
    Rejected,
    TimedOut,
    Cancelled,
    Unknown,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TaskPhaseV1 {
    Connecting,
    Authenticating,
    WaitingUser,
    Executing,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum CommandStartedV1 {
    No,
    Yes,
    Unknown,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PrivilegeErrorCodeV1 {
    ApprovalRejected,
    ApprovalExpired,
    PolicyDenied,
    GatePaused,
    RateLimited,
    CommandBlocked,
    SshAuthFailed,
    AuthExpired,
    AuthenticationFailed,
    OperationCancelled,
    PlanChanged,
    UnsupportedOperation,
    DaemonUnavailable,
    PrivilegeVersionUnsupported,
    RequestIdConflict,
    ExecTimeout,
    RemoteOutcomeUnknown,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct BusinessResultV1 {
    pub exit_code: i32,
}

/// AI-facing projection across status and result reads. It carries v1 task
/// semantics alongside the existing task, polling, and result envelopes.
/// Prompt IDs, challenges and credential state stay in desktop management.
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct PrivilegeTaskViewV1 {
    pub task_id: String,
    pub request_id: String,
    pub status: TaskStatusV1,
    pub phase: Option<TaskPhaseV1>,
    pub approval: Option<ApprovalBasisV1>,
    /// Historical SSH dispatch meaning, distinct from business dispatch.
    pub dispatched: bool,
    pub command_started: CommandStartedV1,
    pub outcome_unknown: bool,
    pub waiting_user_until: Option<DateTime<Utc>>,
    pub output_mode: Option<OutputModeV1>,
    pub result: Option<BusinessResultV1>,
    pub error_code: Option<PrivilegeErrorCodeV1>,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum CredentialStateV1 {
    NotConfigured,
    Configured,
    Unavailable,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostPrivilegeStateV1 {
    pub host: String,
    pub revision: String,
    pub su_password: CredentialStateV1,
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SuPasswordActionV1 {
    #[default]
    Keep,
    Clear,
    Replace,
}

/// Native management intent. Replacement material is outside this fixture
/// contract. Legacy HostProfile endpoints refuse every explicit su_password.
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct HostPrivilegeUpdateV1 {
    pub expected_revision: String,
    pub su_password: Option<SuPasswordActionV1>,
}

impl HostPrivilegeUpdateV1 {
    pub fn action(&self) -> SuPasswordActionV1 {
        self.su_password.unwrap_or_default()
    }
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ChallengeKindV1 {
    AccountPassword,
    OneTimeCode,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SaveTargetV1 {
    LoginPassword,
    SuPassword,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct DesktopPromptBindingV1 {
    pub daemon_instance_id: String,
    pub task_id: String,
    pub prompt_id: String,
    pub plan_id: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct DesktopPrivilegePromptV1 {
    pub binding: DesktopPromptBindingV1,
    pub plan: OperationPlanV1,
    pub challenge: ChallengeKindV1,
    pub expires_at: DateTime<Utc>,
    pub save_target: Option<SaveTargetV1>,
}

/// Desktop receipt semantics only. Receiving an answer says nothing about
/// completion of remote authentication or success of any write-back.
#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DesktopPromptReceiptV1 {
    Received,
    AlreadyHandled,
    Expired,
    Stale,
}
