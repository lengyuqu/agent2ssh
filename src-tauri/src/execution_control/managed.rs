//! Daemon-side planning for a one-shot managed SSH task. The task registry
//! owns idempotency and invokes admission only for a newly claimed task.

mod command;

use chrono::{DateTime, TimeDelta, Utc};
use serde::Serialize;
use serde_json::Value;
use tokio::sync::Mutex;
use uuid::Uuid;

use super::effective_command_risk;
use crate::{
    approval::{
        first_matching_policy, load_managed_approval_settings,
        managed::{DesktopReviewDecision, DesktopReviewVerifier, VerifiedDesktopReview},
        ApprovalPolicy, ApprovalPosture, DEFAULT_APPROVAL_TTL_SECS,
    },
    core::apply_risk_override,
    gate::{gate_blocks_source, load_execution_gate, ExecutionGateMode, ExecutionGateStatus},
    limits::{
        load_execution_limits, ExecutionLimitConfig, ExecutionLimitRejection, ExecutionLimiter,
    },
    privilege_contract::{
        ApprovalBasisV1, DesktopApprovalViewV1, OperationIdentityV1, OperationPlanV1,
        OperationPreviewV1, OutputModeV1, PreviewDecisionV1, PrivilegeErrorCodeV1 as ErrorCode,
        PrivilegeMethodV1, PrivilegeTargetV1, PrivilegedTaskRequestV1,
    },
    remote::{check_daemon_scope, DaemonScope},
    risk_config::load_risk_rules,
    types::{is_local_host, RiskLevel},
};

/// Set by the daemon adapter from the authenticated transport. Only an
/// authenticated, human-operated desktop may be classified as Desktop.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ManagedSource {
    Daemon,
    Mcp,
    Cli,
    Desktop,
}

impl ManagedSource {
    pub fn label(self) -> &'static str {
        match self {
            Self::Daemon => "daemon",
            Self::Mcp => "mcp",
            Self::Cli => "cli",
            Self::Desktop => "desktop",
        }
    }
}

/// Resolved by the daemon each time, without reading plaintext credentials.
/// Revisions must be non-secret values that change on every relevant update.
/// authorization_revision covers principal, token grants and revocation.
/// route_revision covers every hop, endpoint and identity used for routing.
/// credential_revision covers the material for both login and managed auth.
#[derive(Clone)]
pub struct ManagedContext {
    pub source: ManagedSource,
    pub host: String,
    pub login_account: String,
    pub host_tags: Vec<String>,
    pub risk_override: Option<RiskLevel>,
    pub ai_allowed: bool,
    pub scope: Option<DaemonScope>,
    pub authorization_revision: String,
    pub route_revision: String,
    pub credential_revision: String,
    /// Populate only from validated host/method support. An empty list
    /// refuses every method, including when the protocol itself is supported.
    pub supported_methods: Vec<ManagedMethodSupport>,
}

#[derive(Clone, PartialEq, Eq)]
pub struct ManagedMethodSupport {
    pub method: PrivilegeMethodV1,
    pub output_modes: Vec<OutputModeV1>,
}

impl ManagedMethodSupport {
    pub fn accepts(&self, request: &PrivilegedTaskRequestV1) -> bool {
        self.method == request.method
            && !self.output_modes.is_empty()
            && request
                .required_output_mode
                .is_none_or(|mode| self.output_modes.contains(&mode))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ManagedFailure {
    pub code: ErrorCode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub limit: Option<ManagedRateLimit>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ManagedRateLimit {
    pub scope: String,
    pub limit: usize,
    pub current: usize,
    pub retry_after_secs: Option<u64>,
}

impl ManagedFailure {
    fn detail(code: ErrorCode, detail: &'static str) -> Self {
        Self {
            code,
            detail: Some(detail),
            limit: None,
        }
    }
}

impl From<ErrorCode> for ManagedFailure {
    fn from(code: ErrorCode) -> Self {
        Self {
            code,
            detail: None,
            limit: None,
        }
    }
}

impl From<ExecutionLimitRejection> for ManagedFailure {
    fn from(rejection: ExecutionLimitRejection) -> Self {
        Self {
            code: ErrorCode::RateLimited,
            detail: None,
            limit: Some(ManagedRateLimit {
                scope: rejection.scope,
                limit: rejection.limit,
                current: rejection.current,
                retry_after_secs: rejection.retry_after_secs,
            }),
        }
    }
}

#[derive(Debug, Clone)]
pub struct ManagedPreview {
    pub preview: OperationPreviewV1,
    pub failure: Option<ManagedFailure>,
}

/// Supply this to the task audit sink, which applies its normal command and
/// metadata redaction. The record omits route and credential revisions,
/// approval proofs and authentication material.
#[derive(Debug, Clone, Serialize)]
pub struct ManagedAuthorizationAudit {
    pub daemon_instance_id: String,
    pub task_id: String,
    pub plan_id: Uuid,
    pub approval_id: Option<String>,
    pub reviewed_plan_id: Option<String>,
    pub plan: OperationPlanV1,
    pub effective_risk: RiskLevel,
    pub approval_basis: Option<ApprovalBasisV1>,
    pub failure: Option<ManagedFailure>,
    pub matched_approval_policies: Vec<String>,
}

pub enum ManagedAdmission {
    AwaitingReview(Box<PendingManagedApproval>),
    Authorized(Box<AuthorizedManagedOperation>),
    Rejected(ManagedAuthorizationAudit),
}

pub enum ManagedReviewResult {
    /// Wrong channel, wrong binding, or already consumed. The response did
    /// not act on this task.
    Unmatched,
    Authorized(Box<AuthorizedManagedOperation>),
    Rejected(ManagedAuthorizationAudit),
}

pub struct ManagedAuthorizer<'a> {
    limiter: &'a Mutex<ExecutionLimiter>,
    reviews: &'a DesktopReviewVerifier,
}

impl<'a> ManagedAuthorizer<'a> {
    pub fn new(limiter: &'a Mutex<ExecutionLimiter>, reviews: &'a DesktopReviewVerifier) -> Self {
        Self { limiter, reviews }
    }

    pub async fn preview(
        &self,
        request: &PrivilegedTaskRequestV1,
        context: &ManagedContext,
    ) -> ManagedPreview {
        assess_initial(self.limiter, request, context, false)
            .await
            .public
    }

    /// Call after the task registry claims a new request_id for this caller.
    /// Only this entry point records a charge. Keep its result with the task
    /// and do not call it on receipt replay.
    pub async fn admit(
        &self,
        task_id: &str,
        request: &PrivilegedTaskRequestV1,
        context: &ManagedContext,
        now: DateTime<Utc>,
    ) -> ManagedAdmission {
        let initial = assess_initial(self.limiter, request, context, true).await;
        let audit = ManagedAuthorizationAudit {
            daemon_instance_id: self.reviews.daemon_instance_id().into(),
            task_id: task_id.into(),
            plan_id: Uuid::new_v4(),
            approval_id: None,
            reviewed_plan_id: None,
            plan: initial.public.preview.plan.clone(),
            effective_risk: initial.public.preview.effective_risk,
            approval_basis: None,
            failure: initial.public.failure,
            matched_approval_policies: initial.matched_policies,
        };
        let Some(snapshot) = initial.snapshot else {
            return ManagedAdmission::Rejected(audit);
        };

        let mut operation = BoundOperation {
            audit,
            snapshot,
            request: request.clone(),
            risks: initial.risks,
        };
        if initial.public.preview.decision == PreviewDecisionV1::Allowed {
            return ManagedAdmission::Authorized(Box::new(
                operation.authorize(ApprovalBasisV1::ModeSkipped),
            ));
        }
        let Some(expires_at) = expires_at(now, initial.ttl_secs) else {
            return ManagedAdmission::Rejected(operation.reject(ErrorCode::PolicyDenied));
        };

        let approval_id = Uuid::new_v4().to_string();
        operation.audit.approval_id = Some(approval_id.clone());
        operation.audit.reviewed_plan_id = Some(operation.audit.plan_id.to_string());
        let view = DesktopApprovalViewV1 {
            daemon_instance_id: operation.audit.daemon_instance_id.clone(),
            task_id: task_id.into(),
            plan_id: operation.audit.plan_id.to_string(),
            approval_id,
            preview: initial.public.preview,
            expires_at,
        };
        ManagedAdmission::AwaitingReview(Box::new(PendingManagedApproval {
            review: view,
            opened_at: now,
            operation: Some(operation),
        }))
    }

    pub async fn apply_review(
        &self,
        pending: &mut PendingManagedApproval,
        response: VerifiedDesktopReview,
        context: &ManagedContext,
        now: DateTime<Utc>,
    ) -> ManagedReviewResult {
        let Some(decision) = self.reviews.verify(&pending.review, response) else {
            return ManagedReviewResult::Unmatched;
        };
        let Some(mut operation) = pending.operation.take() else {
            return ManagedReviewResult::Unmatched;
        };
        if now >= pending.review.expires_at {
            return ManagedReviewResult::Rejected(operation.reject(ErrorCode::ApprovalExpired));
        }
        if matches!(decision, DesktopReviewDecision::Reject) {
            return ManagedReviewResult::Rejected(operation.reject(ErrorCode::ApprovalRejected));
        }

        let live = match LivePolicy::load(context.source).await {
            Ok(policy) => policy,
            Err(code) => return ManagedReviewResult::Rejected(operation.reject(code)),
        };
        if let Err(code) = operation.check_current(context, &live).await {
            return ManagedReviewResult::Rejected(operation.reject(code));
        }
        if let DesktopReviewDecision::ApproveRewrite(rewrite) = decision {
            operation.request.command = rewrite.command;
            let plan = public_plan(&operation.request, context);
            let revised = assess_command(&operation.request, context, &live, &plan).await;
            operation.audit.plan = plan;
            operation.audit.plan_id = Uuid::new_v4();
            operation.audit.effective_risk = revised.risks.effective;
            operation.audit.matched_approval_policies = revised.matched_policies;
            if let Err(code) = revised.decision {
                return ManagedReviewResult::Rejected(operation.reject(code));
            }
            if revised.risks.increases_over(operation.risks) {
                return ManagedReviewResult::Rejected(operation.reject(ManagedFailure::detail(
                    ErrorCode::CommandBlocked,
                    "rewrite_increases_risk",
                )));
            }
            if expires_at(pending.opened_at, revised.ttl_secs).is_none_or(|expiry| now >= expiry) {
                return ManagedReviewResult::Rejected(operation.reject(ErrorCode::ApprovalExpired));
            }
            operation.risks = revised.risks;
        }
        ManagedReviewResult::Authorized(Box::new(
            operation.authorize(ApprovalBasisV1::UserApproved),
        ))
    }
}

pub struct PendingManagedApproval {
    review: DesktopApprovalViewV1,
    opened_at: DateTime<Utc>,
    operation: Option<BoundOperation>,
}

impl PendingManagedApproval {
    pub fn view(&self) -> Option<&DesktopApprovalViewV1> {
        self.operation.as_ref().map(|_| &self.review)
    }

    pub fn audit(&self) -> Option<&ManagedAuthorizationAudit> {
        self.operation.as_ref().map(|operation| &operation.audit)
    }

    pub fn expire(&mut self, now: DateTime<Utc>) -> Option<ManagedAuthorizationAudit> {
        if now < self.review.expires_at {
            return None;
        }
        self.operation
            .take()
            .map(|operation| operation.reject(ErrorCode::ApprovalExpired))
    }

    pub fn cancel(&mut self) -> Option<ManagedAuthorizationAudit> {
        self.operation
            .take()
            .map(|operation| operation.reject(ErrorCode::OperationCancelled))
    }

    /// Call with fresh context when config or authorization is observed to
    /// change while waiting, even before the desktop sends a decision.
    pub async fn recheck(&mut self, context: &ManagedContext) -> Option<ManagedAuthorizationAudit> {
        let operation = self.operation.as_ref()?;
        let result = match LivePolicy::load(context.source).await {
            Ok(policy) => operation.check_current(context, &policy).await,
            Err(code) => Err(code.into()),
        };
        let failure = result.err()?;
        self.operation
            .take()
            .map(|operation| operation.reject(failure))
    }
}

/// Single-use authorization for the actual operation. Keep it with the task,
/// and recheck immediately before starting authentication and again before
/// releasing the business command. The executor still checks method support
/// and cancels or revokes the task through its existing lifecycle.
pub struct AuthorizedManagedOperation(BoundOperation);

/// Pass the resolved plan and expected route and credential revisions to the
/// managed executor. The executor uses the same resolution it supplied to
/// the recheck, so a later alias lookup cannot redirect the operation.
pub struct ManagedBusinessDispatch {
    plan: OperationPlanV1,
    timeout_secs: Option<u64>,
    required_output_mode: Option<OutputModeV1>,
    route_revision: String,
    credential_revision: String,
}

impl ManagedBusinessDispatch {
    pub fn plan(&self) -> &OperationPlanV1 {
        &self.plan
    }

    pub fn timeout_secs(&self) -> Option<u64> {
        self.timeout_secs
    }

    pub fn required_output_mode(&self) -> Option<OutputModeV1> {
        self.required_output_mode
    }

    pub fn route_revision(&self) -> &str {
        &self.route_revision
    }

    pub fn credential_revision(&self) -> &str {
        &self.credential_revision
    }
}

impl AuthorizedManagedOperation {
    pub fn audit(&self) -> &ManagedAuthorizationAudit {
        &self.0.audit
    }

    pub async fn recheck(&self, context: &ManagedContext) -> Result<(), ManagedFailure> {
        let policy = LivePolicy::load(context.source).await?;
        self.0.check_current(context, &policy).await
    }

    /// Consumes the authority even if the last check fails.
    pub async fn release_business_command(
        self,
        context: &ManagedContext,
    ) -> Result<ManagedBusinessDispatch, ManagedFailure> {
        self.recheck(context).await?;
        Ok(ManagedBusinessDispatch {
            plan: self.0.audit.plan,
            timeout_secs: self.0.request.timeout_secs,
            required_output_mode: self.0.request.required_output_mode,
            route_revision: self.0.snapshot.route_revision,
            credential_revision: self.0.snapshot.credential_revision,
        })
    }
}

fn expires_at(now: DateTime<Utc>, ttl_secs: u64) -> Option<DateTime<Utc>> {
    now.checked_add_signed(TimeDelta::try_seconds(ttl_secs.try_into().ok()?)?)
}

struct BoundOperation {
    audit: ManagedAuthorizationAudit,
    snapshot: BoundSnapshot,
    request: PrivilegedTaskRequestV1,
    risks: CommandRisks,
}

impl BoundOperation {
    fn authorize(mut self, basis: ApprovalBasisV1) -> AuthorizedManagedOperation {
        self.audit.approval_basis = Some(basis);
        AuthorizedManagedOperation(self)
    }

    fn reject(mut self, failure: impl Into<ManagedFailure>) -> ManagedAuthorizationAudit {
        self.audit.failure = Some(failure.into());
        self.audit
    }

    async fn check_current(
        &self,
        context: &ManagedContext,
        live: &LivePolicy,
    ) -> Result<(), ManagedFailure> {
        if self.snapshot != BoundSnapshot::new(context, live)? {
            return Err(ErrorCode::PlanChanged.into());
        }
        let assessment = assess_command(&self.request, context, live, &self.audit.plan).await;
        assessment.decision?;
        if assessment.risks.increases_over(self.risks) {
            return Err(ErrorCode::PlanChanged.into());
        }
        Ok(())
    }
}

#[derive(PartialEq, Eq)]
struct BoundSnapshot {
    host: String,
    login_account: String,
    source: ManagedSource,
    tags: Vec<String>,
    risk_override: Option<RiskLevel>,
    ai_allowed: bool,
    scope: Value,
    route_revision: String,
    authorization_revision: String,
    credential_revision: String,
    supported_methods: Vec<ManagedMethodSupport>,
    gate_revision: (ExecutionGateMode, Option<DateTime<Utc>>),
    approval_mode: ApprovalPosture,
    approval_policies: Vec<ApprovalPolicy>,
    risk_rules: Value,
    limits: ExecutionLimitConfig,
}

impl BoundSnapshot {
    fn new(context: &ManagedContext, policy: &LivePolicy) -> Result<Self, ErrorCode> {
        if [
            &context.route_revision,
            &context.authorization_revision,
            &context.credential_revision,
        ]
        .iter()
        .any(|revision| revision.trim().is_empty())
        {
            return Err(ErrorCode::PolicyDenied);
        }
        Ok(Self {
            host: context.host.clone(),
            login_account: context.login_account.clone(),
            source: context.source,
            tags: context.host_tags.clone(),
            risk_override: context.risk_override,
            ai_allowed: context.ai_allowed,
            scope: serde_json::to_value(&context.scope).map_err(|_| ErrorCode::PolicyDenied)?,
            route_revision: context.route_revision.clone(),
            authorization_revision: context.authorization_revision.clone(),
            credential_revision: context.credential_revision.clone(),
            supported_methods: context.supported_methods.clone(),
            gate_revision: (policy.gate.mode, policy.gate.updated_at),
            approval_mode: policy.mode,
            approval_policies: policy.approval_policies.clone(),
            risk_rules: policy.risk_rules.clone(),
            limits: policy.limits.clone(),
        })
    }
}

struct LivePolicy {
    gate: ExecutionGateStatus,
    mode: ApprovalPosture,
    approval_policies: Vec<ApprovalPolicy>,
    risk_rules: Value,
    limits: ExecutionLimitConfig,
}

impl LivePolicy {
    async fn load(source: ManagedSource) -> Result<Self, ErrorCode> {
        let gate = load_execution_gate().map_err(|_| ErrorCode::PolicyDenied)?;
        if gate_blocks_source(&gate, source.label()) {
            return Err(ErrorCode::GatePaused);
        }
        let approval = load_managed_approval_settings().map_err(|_| ErrorCode::PolicyDenied)?;
        Ok(Self {
            gate,
            mode: approval.mode,
            approval_policies: approval.policies,
            risk_rules: current_risk_rules().await?,
            limits: load_execution_limits().map_err(|_| ErrorCode::PolicyDenied)?,
        })
    }
}

async fn current_risk_rules() -> Result<Value, ErrorCode> {
    let rules = load_risk_rules()
        .await
        .map_err(|_| ErrorCode::PolicyDenied)?;
    serde_json::to_value(rules).map_err(|_| ErrorCode::PolicyDenied)
}

struct InitialAssessment {
    public: ManagedPreview,
    snapshot: Option<BoundSnapshot>,
    risks: CommandRisks,
    matched_policies: Vec<String>,
    ttl_secs: u64,
}

async fn assess_initial(
    limiter: &Mutex<ExecutionLimiter>,
    request: &PrivilegedTaskRequestV1,
    context: &ManagedContext,
    charge: bool,
) -> InitialAssessment {
    let mut preview = OperationPreviewV1 {
        plan: public_plan(request, context),
        effective_risk: RiskLevel::High,
        decision: PreviewDecisionV1::Rejected,
        may_require_user_input: false,
    };

    match assess_admission(limiter, request, context, &preview.plan, charge).await {
        Ok((command, snapshot)) => {
            preview.effective_risk = command.risks.effective;
            let (decision, failure) = match command.decision {
                Ok(decision) => (decision, None),
                Err(failure) => (PreviewDecisionV1::Rejected, Some(failure)),
            };
            let allowed = failure.is_none();
            preview.decision = decision;
            // Preview never looks up whether the account has a saved password.
            preview.may_require_user_input = allowed;
            InitialAssessment {
                public: ManagedPreview { preview, failure },
                snapshot: allowed.then_some(snapshot),
                risks: command.risks,
                matched_policies: command.matched_policies,
                ttl_secs: command.ttl_secs,
            }
        }
        Err(failure) => InitialAssessment {
            public: ManagedPreview {
                preview,
                failure: Some(failure),
            },
            snapshot: None,
            risks: CommandRisks::default(),
            matched_policies: Vec::new(),
            ttl_secs: DEFAULT_APPROVAL_TTL_SECS,
        },
    }
}

async fn assess_admission(
    limiter: &Mutex<ExecutionLimiter>,
    request: &PrivilegedTaskRequestV1,
    context: &ManagedContext,
    plan: &OperationPlanV1,
    charge: bool,
) -> Result<(CommandAssessment, BoundSnapshot), ManagedFailure> {
    let live = LivePolicy::load(context.source).await?;
    let snapshot = BoundSnapshot::new(context, &live)?;
    let targets = [(context.host.clone(), context.host_tags.clone())];
    {
        let mut limiter = limiter.lock().await;
        // Identical shared execution class and keying. Compare the preview
        // against a snapshot of the current window without recording an event.
        if charge {
            limiter.apply_config(live.limits.clone());
            limiter.check_execution_batch(context.source.label(), &targets)?;
        } else {
            let mut preview = limiter.clone();
            preview.apply_config(live.limits.clone());
            preview.check_execution_batch(context.source.label(), &targets)?;
        }
    }
    let assessment = assess_command(request, context, &live, plan).await;
    Ok((assessment, snapshot))
}

fn public_plan(request: &PrivilegedTaskRequestV1, context: &ManagedContext) -> OperationPlanV1 {
    OperationPlanV1 {
        host: context.host.clone(),
        login_account: context.login_account.clone(),
        identity: OperationIdentityV1::Privileged {
            method: request.method,
            target_account: PrivilegeTargetV1::Root,
        },
        command: request.command.clone(),
        source: context.source.label().into(),
        reason: request.reason.clone(),
        change_id: request.change_id.clone(),
        side_effect: request.side_effect.clone(),
    }
}

#[derive(Clone, Copy)]
struct CommandRisks {
    business: RiskLevel,
    managed: RiskLevel,
    effective: RiskLevel,
}

impl CommandRisks {
    fn increases_over(self, baseline: Self) -> bool {
        [
            (self.business, baseline.business),
            (self.managed, baseline.managed),
            (self.effective, baseline.effective),
        ]
        .into_iter()
        .any(|(current, old)| old.max_severity(current) != old)
    }
}

impl Default for CommandRisks {
    fn default() -> Self {
        Self {
            business: RiskLevel::High,
            managed: RiskLevel::High,
            effective: RiskLevel::High,
        }
    }
}

struct CommandAssessment {
    risks: CommandRisks,
    decision: Result<PreviewDecisionV1, ManagedFailure>,
    matched_policies: Vec<String>,
    ttl_secs: u64,
}

async fn assess_command(
    request: &PrivilegedTaskRequestV1,
    context: &ManagedContext,
    policy: &LivePolicy,
    plan: &OperationPlanV1,
) -> CommandAssessment {
    let mut assessment = CommandAssessment {
        risks: CommandRisks::default(),
        decision: Err(ErrorCode::UnsupportedOperation.into()),
        matched_policies: Vec::new(),
        ttl_secs: DEFAULT_APPROVAL_TTL_SECS,
    };

    if request.host != context.host
        || is_local_host(&request.host)
        || context.login_account.trim().is_empty()
        || request.request_id.trim().is_empty()
        || crate::core::validate_command_length(&plan.command).is_err()
    {
        return assessment;
    }

    let managed = command::policy_form(request.method, &plan.command);
    let business_risk = effective_command_risk(&plan.command).await;
    let managed_risk = effective_command_risk(&managed).await;
    if current_risk_rules().await.as_ref() != Ok(&policy.risk_rules) {
        assessment.decision = Err(ErrorCode::PlanChanged.into());
        return assessment;
    }
    let risk = apply_risk_override(
        business_risk.max_severity(managed_risk),
        context.risk_override,
    )
    .max_severity(RiskLevel::High);
    assessment.risks = CommandRisks {
        business: business_risk,
        managed: managed_risk,
        effective: risk,
    };

    let scope_refuses =
        |text| check_daemon_scope(&context.scope, &context.host, &context.host_tags, text).is_err();
    if risk == RiskLevel::Blocked {
        let detail = if business_risk == RiskLevel::Blocked {
            "business_command_blocked"
        } else if managed_risk == RiskLevel::Blocked {
            "managed_operation_blocked"
        } else {
            "host_risk_override_blocked"
        };
        assessment.decision = Err(ManagedFailure::detail(ErrorCode::CommandBlocked, detail));
    } else if context.source != ManagedSource::Desktop && !context.ai_allowed {
        assessment.decision = Err(ManagedFailure::detail(
            ErrorCode::PolicyDenied,
            "host_requires_human_operator",
        ));
    } else if scope_refuses(&plan.command) {
        assessment.decision = Err(ManagedFailure::detail(
            ErrorCode::PolicyDenied,
            "business_command_outside_scope",
        ));
    } else if scope_refuses(&managed) {
        assessment.decision = Err(ManagedFailure::detail(
            ErrorCode::PolicyDenied,
            "managed_operation_outside_scope",
        ));
    } else if context
        .supported_methods
        .iter()
        .any(|support| support.accepts(request))
        && command::is_supported(&plan.command)
    {
        assessment.decision = Ok(if policy.mode == ApprovalPosture::Full {
            PreviewDecisionV1::Allowed
        } else {
            PreviewDecisionV1::ApprovalRequired
        });
        let mut ttl_overrides = Vec::new();
        for text in [&plan.command, &managed] {
            if let Some(matched) = first_matching_policy(
                &policy.approval_policies,
                &context.host,
                &context.host_tags,
                text,
                risk,
            )
            .map(|index| &policy.approval_policies[index])
            .filter(|rule| rule.requires_approval)
            {
                if !assessment.matched_policies.contains(&matched.name) {
                    assessment.matched_policies.push(matched.name.clone());
                }
                ttl_overrides.push(matched.ttl_secs.unwrap_or(DEFAULT_APPROVAL_TTL_SECS));
            }
        }
        assessment.ttl_secs = ttl_overrides
            .into_iter()
            .min()
            .unwrap_or(DEFAULT_APPROVAL_TTL_SECS);
    }
    assessment
}
