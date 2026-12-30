//! Coordinates one admitted operation through a task-owned authentication and
//! business channel. Standard SSH exec/PTY traffic cannot implement this
//! boundary. The native driver gates dispatch after sudo policy or su identity verification.

use super::{start, AppState, AuthContext, Code, HttpError, ManagedTask, Submission, WorkResult};
use agent2ssh::{
    approval::managed::{DesktopReviewVerifier, VerifiedDesktopReview},
    execution_control::managed::{
        AuthorizedManagedOperation, ManagedAdmission, ManagedAuthorizer, ManagedBusinessDispatch,
        ManagedContext, ManagedFailure, ManagedMethodSupport, ManagedReviewResult, ManagedSource,
        PendingManagedApproval,
    },
    limits::ExecutionLimitRejection,
    privilege_contract::{
        ChallengeKindV1, DesktopApprovalViewV1, OperationIdentityV1, OperationPlanV1, OutputModeV1,
        PrivilegeMethodV1, PrivilegedTaskRequestV1,
    },
    prompt_waiter::privilege::{
        AuthenticationOutcome, CredentialWriteback, PrivilegeAnswer, PrivilegePromptWaiter,
        PromptEnd, RegisterError, SaveResult,
    },
    redaction::redact_with_user_rules,
};
use axum::Json;
use chrono::{TimeDelta, Utc};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    future::Future,
    sync::Arc,
    time::{Duration, Instant},
};
use uuid::Uuid;

/// AUTH-03/04 found no way to identify the verifier or prove a pre-business
/// handoff on the existing SSH exec path, for either method.
pub(crate) const STANDARD_SSH_METHODS: &[ManagedMethodSupport] = &[];

const WAIT_RECHECK: Duration = Duration::from_secs(1);

pub(crate) struct Coordinator<D> {
    pub driver: D,
    pub reviews: DesktopReviewVerifier,
    pub prompts: PrivilegePromptWaiter,
}

/// Instance/principal/source come from the authenticated adapter. Resolution
/// refreshes the original host's server-owned binding without opening a
/// channel, looking up a password, or consulting the remote.
pub(crate) trait Driver: Send + Sync + 'static {
    type Reviews: ReviewLease;
    type Session: Session;
    type PreparedCredential: Send;

    fn resolve(&self, host: &str) -> impl Future<Output = Result<ManagedContext, Code>> + Send;

    fn review(
        &self,
        view: &DesktopApprovalViewV1,
        revocation: ReviewRevocation,
    ) -> Result<Self::Reviews, Code>;

    /// Opens a task-owned channel bound to the checked route and SSH login.
    /// No business command is available to this stage. Drop releases this
    /// channel only, including on cancellation of an in-progress open.
    fn open(
        &self,
        target: &ManagedContext,
        method: PrivilegeMethodV1,
    ) -> impl Future<Output = Result<Self::Session, Code>> + Send;

    /// Build AUTH-12B's owned task context from the authorized operation and
    /// verified challenge. This stage has no receiver, creates no use action
    /// and does not access the credential value.
    fn prepare_saved(
        &self,
        binding: &CredentialBinding<'_>,
    ) -> impl Future<Output = Result<Self::PreparedCredential, Code>> + Send;

    /// Spend the prepared context against the refreshed binding. Only a
    /// protected receiver may consume it. This and persist serialize with stop
    /// and must be bounded without reentering this task's lock.
    fn use_saved(
        &self,
        prepared: Self::PreparedCredential,
        binding: CredentialBinding<'_>,
        receiver: TaskReceiver<'_, Self::Session>,
    ) -> SavedUse;

    fn persist(&self, writeback: CredentialWriteback<'_>) -> Result<(), ()>;

    fn report_save(&self, task_id: &str, outcome: Result<SaveResult<()>, PromptEnd>);
}

/// Drop withdraws this task's card. Wrong-channel proofs may be discarded
/// without publishing a second approval.
pub(crate) trait ReviewLease: Send {
    fn next(&mut self) -> impl Future<Output = Option<VerifiedDesktopReview>> + Send;
}

/// Keep only in the trusted desktop adapter for the life of its task.
pub(crate) struct ReviewRevocation {
    task: ManagedTask,
    approval_id: Uuid,
}

impl ReviewRevocation {
    pub(crate) async fn revoke(self) -> bool {
        self.task.revoke(self.approval_id).await
    }
}

/// Only a trusted adapter with an isolated verifier, explicit account and
/// a pre-business dispatch boundary can implement this interface. A policy
/// check may inspect the approved argv, but only dispatch may release it for
/// execution. Authentication data must stay off the business event stream.
pub(crate) trait Session: Send {
    fn channel_id(&self) -> Uuid;

    fn output_mode(&self) -> OutputModeV1;

    fn begin_verification(
        &mut self,
        approval: &AuthorizedManagedOperation,
    ) -> impl Future<Output = Verification> + Send;

    /// For the bound verifier only. Neither a terminal nor the business stream
    /// can be used as the receiver. Acknowledging the value is not acceptance.
    fn receive(&mut self, value: &str) -> Delivery;

    fn verification_result(&mut self) -> impl Future<Output = VerificationResult> + Send;

    /// The peer must verify it is still bound to this exact route and plan.
    /// This method may have side effects as soon as it is invoked.
    fn dispatch(&mut self, plan: ManagedBusinessDispatch) -> impl Future<Output = Dispatch> + Send;

    fn next_business_event(&mut self) -> impl Future<Output = BusinessEvent> + Send;
}

pub(crate) struct Challenge {
    pub account: String,
    pub kind: ChallengeKindV1,
    pub expires_at: Instant,
}

pub(crate) enum Verification {
    NoInputRequired,
    Challenge(Challenge),
    Refused,
    Unbound,
    Interrupted,
}

pub(crate) enum VerificationResult {
    Accepted,
    Refused,
    Interrupted,
}

#[derive(Clone, Copy)]
pub(crate) enum Delivery {
    Sent,
    NotSent,
    Unknown,
}

pub(crate) struct TaskReceiver<'a, S> {
    pub(super) session: &'a mut S,
    pub(super) receipt: &'a mut Option<Delivery>,
}

impl<S: Session> TaskReceiver<'_, S> {
    pub(crate) fn deliver(self, value: &str) -> Delivery {
        let receipt = self.session.receive(value);
        *self.receipt = Some(receipt);
        receipt
    }
}

pub(crate) enum SavedUse {
    Missing,
    Unavailable,
    Stale,
    Expired,
    Cancelled,
    Delivery(Delivery),
}

pub(crate) struct CredentialBinding<'a> {
    pub principal: &'a [u8; 32],
    pub authorization: &'a AuthorizedManagedOperation,
    pub current: &'a ManagedContext,
    pub channel_id: Uuid,
    pub challenge: &'a Challenge,
    pub expires_at: Instant,
}

enum ManualInput {
    WithOptionalSave,
    ThisTimeOnly,
}

pub(crate) enum Dispatch {
    Started,
    /// Native commands have no start acknowledgement. Count time from submission
    /// but report an unknown start until we have business evidence.
    Submitted,
    Refused,
    Unknown,
}

pub(crate) enum BusinessEvent {
    Stdout(Vec<u8>),
    Stderr(Vec<u8>),
    Exited(i32),
    Disconnected,
}

/// Bind server-selected identity, authorization, route and credential
/// revisions, without consulting stored values. AUTH-08 additionally binds
/// the request, exact plan, source, time budgets and authenticated principal.
pub(crate) fn binding_digest(context: &ManagedContext) -> [u8; 32] {
    Sha256::digest(
        serde_json::to_vec(&(
            context.source.label(),
            &context.host,
            &context.login_account,
            &context.scope,
            &context.authorization_revision,
            &context.route_revision,
            &context.credential_revision,
        ))
        .expect("serializable managed context revisions"),
    )
    .into()
}

pub(crate) async fn submit_request<D: Driver>(
    state: &AppState,
    auth: AuthContext,
    request: PrivilegedTaskRequestV1,
    source: ManagedSource,
    coordinator: Arc<Coordinator<D>>,
) -> Result<Json<Value>, HttpError> {
    use super::{protocol_error, require_supported_method};
    use axum::http::StatusCode;

    let context = coordinator
        .driver
        .resolve(&request.host)
        .await
        .map_err(|code| {
            protocol_error(
                match code {
                    Code::UnsupportedOperation => StatusCode::NOT_IMPLEMENTED,
                    Code::PolicyDenied => StatusCode::FORBIDDEN,
                    _ => StatusCode::BAD_REQUEST,
                },
                code,
            )
        })?;
    if context.source != source || context.scope != auth.scope {
        return Err(protocol_error(StatusCode::FORBIDDEN, Code::PolicyDenied));
    }
    require_supported_method(&context.supported_methods, &request)?;
    let preview = ManagedAuthorizer::new(&state.limiter, &coordinator.reviews)
        .preview(&request, &context)
        .await
        .preview;
    let business_timeout = Duration::from_secs(request.timeout_secs.unwrap_or(60));
    let submission = Submission {
        request,
        plan: preview.plan,
        binding_digest: binding_digest(&context),
        risk: preview.effective_risk,
        setup_timeout: Duration::from_secs(15),
        business_timeout,
    };
    submit(state, auth, submission, coordinator).await
}

/// Call with the plan from AUTH-06's non-charging preview and the digest of
/// that resolution. An identical replay reaches AUTH-08 only.
pub(crate) async fn submit<D: Driver>(
    state: &AppState,
    auth: AuthContext,
    submission: Submission,
    coordinator: Arc<Coordinator<D>>,
) -> Result<Json<Value>, HttpError> {
    let request = submission.request.clone();
    let plan = submission.plan.clone();
    let digest = submission.binding_digest;
    let limiter = state.limiter.clone();
    start(state, auth, submission, move |task| async move {
        let context = match coordinator.driver.resolve(&request.host).await {
            Ok(context) if binding_digest(&context) == digest => context,
            Ok(_) => return WorkResult::Failed(Code::PlanChanged),
            Err(code) => return WorkResult::Failed(code),
        };
        let authorizer = ManagedAuthorizer::new(&limiter, &coordinator.reviews);
        match coordinate(task, &authorizer, &coordinator, request, plan, context).await {
            Ok(exit) => WorkResult::Exited(exit),
            Err(work) => work,
        }
    })
    .await
}

impl From<Code> for WorkResult {
    fn from(code: Code) -> Self {
        Self::Failed(code)
    }
}

fn failure(value: ManagedFailure) -> WorkResult {
    let Some(limit) = value.limit else {
        return WorkResult::Failed(value.code);
    };
    WorkResult::RateLimited(ExecutionLimitRejection {
        scope: limit.scope,
        limit: limit.limit,
        current: limit.current,
        retry_after_secs: limit.retry_after_secs,
    })
}

async fn coordinate<D: Driver>(
    task: ManagedTask,
    authorizer: &ManagedAuthorizer<'_>,
    coordinator: &Coordinator<D>,
    request: PrivilegedTaskRequestV1,
    submitted_plan: OperationPlanV1,
    context: ManagedContext,
) -> Result<i32, WorkResult> {
    let driver = &coordinator.driver;
    let operation = match authorizer
        .admit(task.id(), &request, &context, Utc::now())
        .await
    {
        ManagedAdmission::Authorized(operation) if operation.audit().plan == submitted_plan => {
            operation
        }
        ManagedAdmission::AwaitingReview(pending)
            if pending
                .audit()
                .is_some_and(|audit| audit.plan == submitted_plan) =>
        {
            wait_for_review(&task, authorizer, driver, *pending).await?
        }
        ManagedAdmission::Rejected(audit) => {
            return Err(failure(audit.failure.ok_or(Code::PlanChanged)?));
        }
        _ => return Err(Code::PlanChanged.into()),
    };

    let current = driver.resolve(&request.host).await?;
    operation.recheck(&current).await.map_err(failure)?;
    let audit = operation.audit();
    task.connecting(
        audit.approval_basis.ok_or(Code::PlanChanged)?,
        &audit.plan.command,
    )?;
    task.update(|_, managed| {
        managed.risk = audit.effective_risk;
        Ok(())
    })?;

    let mut session = driver.open(&current, request.method).await?;
    let channel_id = session.channel_id();
    let mode = session.output_mode();
    if !current
        .supported_methods
        .iter()
        .any(|support| support.method == request.method && support.output_modes.contains(&mode))
    {
        return Err(Code::UnsupportedOperation.into());
    }
    let current = driver.resolve(&request.host).await?;
    operation.recheck(&current).await.map_err(failure)?;
    task.begin_ssh_dispatch(Some(mode))?;

    let verification = session.begin_verification(&operation).await;
    if session.channel_id() != channel_id {
        return Err(Code::PlanChanged.into());
    }
    let answer = match verification {
        Verification::NoInputRequired => None,
        Verification::Challenge(challenge) => {
            verify_challenge(&task, coordinator, &operation, &mut session, challenge).await?
        }
        Verification::Refused => return Err(Code::AuthenticationFailed.into()),
        Verification::Unbound => return Err(Code::UnsupportedOperation.into()),
        Verification::Interrupted => return Err(WorkResult::AuthenticationInterrupted),
    };
    if session.channel_id() != channel_id {
        return Err(Code::PlanChanged.into());
    }
    task.authenticated()?;
    let current = driver.resolve(&request.host).await?;
    let dispatch = operation
        .release_business_command(&current)
        .await
        .map_err(failure)?;

    if session.channel_id() != channel_id {
        return Err(Code::PlanChanged.into());
    }
    task.begin_business_dispatch(mode)?;
    match session.dispatch(dispatch).await {
        Dispatch::Started => task.business_started()?,
        Dispatch::Submitted => task.business_submitted()?,
        Dispatch::Refused => return Err(WorkResult::DispatchRefused),
        Dispatch::Unknown => return Err(WorkResult::Disconnected),
    }

    // Saving can change the credential revision, so it follows the final
    // check and the acknowledged dispatch. It never influences execution.
    if let Some(answer) = answer {
        let saved = task.update(|_, _| {
            Ok(
                answer.finish(AuthenticationOutcome::Confirmed, |writeback| {
                    driver.persist(writeback)
                }),
            )
        })?;
        driver.report_save(task.id(), saved);
    }

    loop {
        match session.next_business_event().await {
            BusinessEvent::Stdout(bytes) => task.output(false, &bytes)?,
            BusinessEvent::Stderr(bytes) => task.output(true, &bytes)?,
            BusinessEvent::Exited(code) => return Ok(code),
            BusinessEvent::Disconnected => return Err(WorkResult::Disconnected),
        }
    }
}

async fn wait_for_review<D: Driver>(
    task: &ManagedTask,
    authorizer: &ManagedAuthorizer<'_>,
    driver: &D,
    mut pending: PendingManagedApproval,
) -> Result<Box<AuthorizedManagedOperation>, WorkResult> {
    let view = pending.view().ok_or(Code::PlanChanged)?;
    let host = view.preview.plan.host.clone();
    let approval_id = Uuid::parse_str(&view.approval_id).map_err(|_| Code::PlanChanged)?;
    task.waiting_approval(approval_id, view.expires_at)?;
    let mut reviews = driver.review(
        view,
        ReviewRevocation {
            task: task.clone(),
            approval_id,
        },
    )?;
    loop {
        tokio::select! {
            response = reviews.next() => {
                let response = response.ok_or(Code::DaemonUnavailable)?;
                let current = driver.resolve(&host).await?;
                match authorizer.apply_review(&mut pending, response, &current, Utc::now()).await {
                    ManagedReviewResult::Unmatched => {},
                    ManagedReviewResult::Authorized(operation) => return Ok(operation),
                    ManagedReviewResult::Rejected(audit) => {
                        return Err(failure(audit.failure.ok_or(Code::PlanChanged)?));
                    }
                }
            }
            _ = tokio::time::sleep(WAIT_RECHECK) => {
                let current = driver.resolve(&host).await?;
                if let Some(rejected) = pending.recheck(&current).await {
                    return Err(failure(rejected.failure.ok_or(Code::PlanChanged)?));
                }
            }
        }
    }
}

async fn verify_challenge<D: Driver>(
    task: &ManagedTask,
    coordinator: &Coordinator<D>,
    operation: &AuthorizedManagedOperation,
    session: &mut D::Session,
    challenge: Challenge,
) -> Result<Option<PrivilegeAnswer>, WorkResult> {
    let driver = &coordinator.driver;
    let audit = operation.audit();
    let plan = &audit.plan;
    let channel_id = session.channel_id();
    let OperationIdentityV1::Privileged { method, .. } = plan.identity else {
        return Err(Code::PlanChanged.into());
    };
    let required_account = match method {
        PrivilegeMethodV1::Sudo => &plan.login_account,
        PrivilegeMethodV1::Su => "root",
    };
    if challenge.account != required_account {
        return Err(Code::UnsupportedOperation.into());
    }
    let deadline = challenge.expires_at.min(
        task.task
            .lock()
            .managed
            .as_ref()
            .and_then(|managed| managed.setup_deadline)
            .ok_or(Code::PlanChanged)?,
    );
    let current = driver.resolve(&plan.host).await?;
    operation.recheck(&current).await.map_err(failure)?;
    if session.channel_id() != channel_id {
        return Err(Code::PlanChanged.into());
    }

    let manual = if challenge.kind == ChallengeKindV1::OneTimeCode {
        Some(ManualInput::ThisTimeOnly)
    } else {
        let binding = CredentialBinding {
            principal: &task.auth.principal,
            authorization: operation,
            current: &current,
            channel_id,
            challenge: &challenge,
            expires_at: deadline,
        };
        check_deadline(deadline)?;
        let prepared = tokio::time::timeout_at(deadline.into(), driver.prepare_saved(&binding))
            .await
            .map_err(|_| Code::AuthExpired)??;

        let live = driver.resolve(&plan.host).await?;
        operation.recheck(&live).await.map_err(failure)?;
        let (result, receipt) = task.update(|_, _| {
            check_deadline(deadline)?;
            if session.channel_id() != channel_id {
                return Err(Code::PlanChanged);
            }
            let mut receipt = None;
            let result = driver.use_saved(
                prepared,
                CredentialBinding {
                    current: &live,
                    ..binding
                },
                TaskReceiver {
                    session,
                    receipt: &mut receipt,
                },
            );
            Ok((result, receipt))
        })?;
        saved_outcome(result, receipt)?
    };

    let answer = if let Some(manual) = manual {
        let mut display = plan.clone();
        display.command = redact_with_user_rules(&display.command);
        for text in [
            &mut display.reason,
            &mut display.change_id,
            &mut display.side_effect,
        ]
        .into_iter()
        .flatten()
        {
            *text = redact_with_user_rules(text);
        }
        let now = Instant::now();
        let remaining = deadline
            .checked_duration_since(now)
            .ok_or(Code::AuthExpired)?;
        let wall_expiry =
            Utc::now() + TimeDelta::from_std(remaining).map_err(|_| Code::AuthExpired)?;
        let effective = task.waiting_user(wall_expiry)?;
        let input_deadline = now + (effective - Utc::now()).to_std().unwrap_or_default();
        let plan_id = audit.plan_id.to_string();
        let pending = coordinator
            .prompts
            .register(
                task.id().into(),
                plan_id.clone(),
                display,
                challenge.kind,
                deadline.min(input_deadline).into(),
                matches!(manual, ManualInput::WithOptionalSave)
                    .then(|| current.credential_revision.clone()),
            )
            .map_err(register_failure)?;
        let wait = pending.wait();
        tokio::pin!(wait);
        let mut submitted = loop {
            tokio::select! {
                response = &mut wait => break response.map_err(prompt_failure)?,
                _ = tokio::time::sleep(WAIT_RECHECK) => {
                    let current = driver.resolve(&plan.host).await?;
                    if let Err(error) = operation.recheck(&current).await {
                        coordinator.prompts.invalidate_plan(task.id(), &plan_id);
                        return Err(failure(error));
                    }
                }
            }
        };
        let current = driver.resolve(&plan.host).await?;
        operation.recheck(&current).await.map_err(failure)?;
        if session.channel_id() != channel_id {
            return Err(Code::PlanChanged.into());
        }
        task.resume_authentication()?;
        let delivery = task.update(|_, _| {
            check_deadline(deadline)?;
            submitted
                .use_once(|value| session.receive(value))
                .map_err(prompt_failure)
        })?;
        match delivery {
            Delivery::Sent => Some(submitted),
            Delivery::NotSent => return Err(Code::AuthenticationFailed.into()),
            Delivery::Unknown => return Err(WorkResult::AuthenticationInterrupted),
        }
    } else {
        None
    };

    let result = tokio::time::timeout_at(deadline.into(), session.verification_result())
        .await
        .map_err(|_| Code::AuthExpired)?;
    check_deadline(deadline)?;
    match result {
        VerificationResult::Accepted => Ok(answer),
        VerificationResult::Refused => {
            if let Some(answer) = answer {
                let _ = answer.finish(AuthenticationOutcome::Failed, |_| Ok::<(), ()>(()));
            }
            Err(Code::AuthenticationFailed.into())
        }
        VerificationResult::Interrupted => {
            if let Some(answer) = answer {
                let _ = answer.finish(AuthenticationOutcome::Unknown, |_| Ok::<(), ()>(()));
            }
            Err(WorkResult::AuthenticationInterrupted)
        }
    }
}

fn saved_outcome(
    result: SavedUse,
    receipt: Option<Delivery>,
) -> Result<Option<ManualInput>, WorkResult> {
    match (result, receipt) {
        (SavedUse::Missing, None) => Ok(Some(ManualInput::WithOptionalSave)),
        (SavedUse::Unavailable, None) => Ok(Some(ManualInput::ThisTimeOnly)),
        (SavedUse::Delivery(Delivery::NotSent), None | Some(Delivery::NotSent)) => {
            Err(Code::AuthenticationFailed.into())
        }
        (SavedUse::Stale, None) => Err(Code::PlanChanged.into()),
        (SavedUse::Expired, None) => Err(Code::AuthExpired.into()),
        (SavedUse::Cancelled, None) => Err(Code::OperationCancelled.into()),
        (SavedUse::Delivery(Delivery::Sent), Some(Delivery::Sent)) => Ok(None),
        _ => Err(WorkResult::AuthenticationInterrupted),
    }
}

fn check_deadline(deadline: Instant) -> Result<(), Code> {
    if Instant::now() >= deadline {
        return Err(Code::AuthExpired);
    }
    Ok(())
}

fn prompt_failure(error: PromptEnd) -> Code {
    match error {
        PromptEnd::Expired => Code::AuthExpired,
        PromptEnd::Cancelled => Code::OperationCancelled,
        PromptEnd::PlanChanged => Code::PlanChanged,
        PromptEnd::Abandoned | PromptEnd::Completed => Code::AuthenticationFailed,
    }
}

fn register_failure(error: RegisterError) -> Code {
    if matches!(error, RegisterError::Expired) {
        Code::AuthExpired
    } else if matches!(error, RegisterError::RuntimeUnavailable) {
        Code::DaemonUnavailable
    } else {
        Code::PlanChanged
    }
}

#[cfg(test)]
#[path = "coordinator/tests.rs"]
mod tests;
