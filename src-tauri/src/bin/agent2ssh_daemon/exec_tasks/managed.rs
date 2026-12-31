//! Managed task lifecycle and HTTP admission.
#![cfg_attr(not(test), allow(dead_code))]

#[path = "managed/coordinator.rs"]
pub(crate) mod coordinator;
#[path = "managed/native.rs"]
mod native;

use super::*;
use agent2ssh::execution_control::managed::{ManagedMethodSupport, ManagedSource};
use agent2ssh::host_context::{
    profile::LocalProfiles, HostContextEvents, ManagedPrivilegeOutcome, ManagedPrivilegeResult,
    ProfileWriteTarget,
};
use agent2ssh::limits::{ExecutionClass, ExecutionLimitRejection};
use agent2ssh::privilege_contract::{
    ApprovalBasisV1, BusinessResultV1, CommandStartedV1, OperationIdentityV1, OperationPlanV1,
    OutputModeV1, PrivilegeErrorCodeV1 as Code, PrivilegeMethodV1, PrivilegeTaskViewV1,
    PrivilegedTaskRequestV1, TaskPhaseV1 as Phase, TaskStatusV1,
};
use agent2ssh::types::AuditDecision;
use axum::extract::rejection::JsonRejection;
use chrono::DateTime;
use futures_util::FutureExt;
use std::future::{pending, Future};
use std::panic::AssertUnwindSafe;
use tokio::sync::Notify;

const MAX_USER_WAIT: Duration = Duration::from_secs(120);

pub(crate) fn standard_ssh_methods(local: bool) -> Vec<PrivilegeMethodV1> {
    if local {
        native::METHODS.to_vec()
    } else {
        vec![]
    }
}

type RoutedSubmission =
    std::pin::Pin<Box<dyn Future<Output = Result<Json<Value>, HttpError>> + Send>>;
type DispatchSubmission =
    dyn Fn(AppState, AuthContext, PrivilegedTaskRequestV1) -> RoutedSubmission + Send + Sync;

/// Inserted by a server-side adapter that has verified the request's source
/// and owns a suitable task channel. Loopback HTTP installs the daemon-owned native driver.
#[derive(Clone)]
pub(crate) struct VerifiedTransport {
    methods: Vec<ManagedMethodSupport>,
    source: ManagedSource,
    submit: Arc<DispatchSubmission>,
}

impl VerifiedTransport {
    pub(crate) fn new<D: coordinator::Driver>(
        methods: Vec<ManagedMethodSupport>,
        source: ManagedSource,
        coordinator: Arc<coordinator::Coordinator<D>>,
    ) -> Self {
        Self {
            methods,
            source,
            submit: Arc::new(move |state, auth, request| {
                let coordinator = coordinator.clone();
                Box::pin(async move {
                    coordinator::submit_request(&state, auth, request, source, coordinator).await
                })
            }),
        }
    }

    pub(crate) fn source(&self) -> &'static str {
        self.source.label()
    }
}

pub(crate) async fn submit_http(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    transport: Option<Extension<VerifiedTransport>>,
    local: Option<Extension<crate::host_privileges::LocalManagement>>,
    body: Result<Json<PrivilegedTaskRequestV1>, JsonRejection>,
) -> Result<Json<Value>, HttpError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let Json(request) = redacted_json(body, "invalid privileged task request")?;
    validate_managed_request(&request)?;
    let transport = transport.or_else(|| {
        local
            .filter(|Extension(local)| local.0)
            .map(|_| Extension(native::adapter(&state, &auth)))
    });
    let methods = transport
        .as_ref()
        .map_or(coordinator::STANDARD_SSH_METHODS, |adapter| {
            adapter.methods.as_slice()
        });
    require_supported_method(methods, &request)?;
    let Extension(transport) = transport.ok_or_else(unsupported)?;
    (transport.submit)(state, auth, request).await
}

fn validate_managed_request(request: &PrivilegedTaskRequestV1) -> Result<(), HttpError> {
    validate_managed_id(&request.request_id)?;
    if request.host.trim().is_empty() || request.command.trim().is_empty() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "host and business command are required",
        ));
    }
    if is_local_host(&request.host) {
        return Err(unsupported());
    }
    ensure_command_length(&request.command)
}

fn validate_managed_id(id: &str) -> Result<(), HttpError> {
    validate_request_id(id)?;
    if id.chars().any(char::is_control) {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "request_id cannot contain control characters",
        ));
    }
    Ok(())
}

fn require_supported_method(
    methods: &[ManagedMethodSupport],
    request: &PrivilegedTaskRequestV1,
) -> Result<(), HttpError> {
    let supports_method = methods.iter().any(|support| support.accepts(request));
    if supports_method {
        Ok(())
    } else {
        Err(unsupported())
    }
}

fn unsupported() -> HttpError {
    protocol_error(StatusCode::NOT_IMPLEMENTED, Code::UnsupportedOperation)
}

fn protocol_error(status: StatusCode, code: Code) -> HttpError {
    let value = serde_json::to_value(code).expect("serializable task error code");
    (
        status,
        Json(ErrorBody::coded(
            value.as_str().expect("task error code is a string"),
            error_message(code),
        )),
    )
}

#[derive(Deserialize)]
pub(crate) struct RequestLookup {
    pub(crate) request_id: Option<String>,
}

pub(crate) fn lookup_request(
    registry: &Registry,
    auth: &AuthContext,
    verified_source: Option<&str>,
    request_id: &str,
) -> Result<Json<Value>, HttpError> {
    validate_managed_id(request_id)?;
    let unknown = || protocol_error(StatusCode::NOT_FOUND, Code::RemoteOutcomeUnknown);
    let verified_source = verified_source.ok_or_else(unknown)?;
    let result = lookup(registry, auth, verified_source, request_id)?;
    if result["tasks"]
        .as_array()
        .is_some_and(|rows| rows.len() == 1)
    {
        Ok(result)
    } else {
        Err(unknown())
    }
}

/// The caller supplies a server-resolved plan and a stable digest of its route,
/// permission and credential revisions. Random task and approval IDs and all
/// authentication material belong outside the digest.
pub(crate) struct Submission {
    pub request: PrivilegedTaskRequestV1,
    pub plan: OperationPlanV1,
    pub binding_digest: [u8; 32],
    pub risk: RiskLevel,
    pub setup_timeout: Duration,
    pub business_timeout: Duration,
}

pub(super) struct ManagedState {
    plan: OperationPlanV1,
    risk: RiskLevel,
    required_output_mode: Option<OutputModeV1>,
    setup_timeout: Duration,
    business_timeout: Duration,
    accepted_at: Instant,
    phase: Option<Phase>,
    approval: Option<ApprovalBasisV1>,
    approval_id: Option<Uuid>,
    authentication: Authentication,
    waiting_user_until: Option<DateTime<Utc>>,
    setup_deadline: Option<Instant>,
    deadline: Option<(Instant, Code)>,
    output_mode: Option<OutputModeV1>,
    command_started: CommandStartedV1,
    business_attempt_at: Option<Instant>,
    awaiting_start_evidence: bool,
    business_started_at: Option<Instant>,
    termination: Option<Code>,
    outcome_unknown: bool,
    error: Option<Code>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Authentication {
    NotAttempted,
    InProgress,
    Accepted,
    Failed,
    Expired,
    Interrupted,
}

impl ManagedState {
    fn reserve(
        registry: &Registry,
        auth: &AuthContext,
        input: Submission,
    ) -> Result<(Arc<Task>, bool), HttpError> {
        let Submission {
            request,
            plan,
            binding_digest,
            risk,
            setup_timeout,
            business_timeout,
        } = input;
        validate_managed_request(&request)?;
        // The shared SSH resolver matches the configured host alias exactly.
        // The server binds its route separately in the digest below.
        if plan.host != request.host
            || plan.command != request.command
            || plan.reason != request.reason
            || plan.change_id != request.change_id
            || plan.side_effect != request.side_effect
            || !matches!(plan.identity, OperationIdentityV1::Privileged { method, .. } if method == request.method)
            || plan.source.trim().is_empty()
        {
            return Err((
                StatusCode::BAD_REQUEST,
                Json(ErrorBody::coded(
                    "plan_changed",
                    "managed request does not match the resolved plan",
                )),
            ));
        }
        check_daemon_scope(
            &auth.scope,
            &plan.host,
            &host_tags(&plan.host),
            &plan.command,
        )
        .map_err(|e| {
            (
                StatusCode::FORBIDDEN,
                Json(ErrorBody::coded("policy_denied", e)),
            )
        })?;
        let fingerprint = Sha256::digest(
            serde_json::to_vec(&(
                agent2ssh::privilege_contract::EXEC_CAPABILITY,
                &request,
                &plan,
                binding_digest,
                risk,
                setup_timeout,
                business_timeout,
            ))
            .map_err(|error| err(StatusCode::BAD_REQUEST, error))?,
        )
        .into();
        let reservation = Reservation {
            host: plan.host.clone(),
            command: plan.command.clone(),
            source: plan.source.clone(),
            request_id: Some(request.request_id),
            batch_request_id: None,
            fingerprint,
            managed: Some(Self {
                plan,
                risk,
                required_output_mode: request.required_output_mode,
                setup_timeout,
                business_timeout,
                accepted_at: Instant::now(),
                approval: None,
                approval_id: None,
                authentication: Authentication::NotAttempted,
                phase: None,
                waiting_user_until: None,
                setup_deadline: None,
                deadline: None,
                output_mode: None,
                command_started: CommandStartedV1::No,
                business_attempt_at: None,
                awaiting_start_evidence: false,
                business_started_at: None,
                termination: None,
                outcome_unknown: false,
                error: None,
            }),
        };
        registry.reserve_task(auth, reservation)
    }

    fn view(&self, task: &Task, state: &JobState) -> PrivilegeTaskViewV1 {
        let status = match state.status {
            TaskState::Queued => TaskStatusV1::Queued,
            TaskState::WaitingApproval => TaskStatusV1::WaitingApproval,
            TaskState::Running => TaskStatusV1::Running,
            TaskState::Cancelling => TaskStatusV1::Cancelling,
            TaskState::Succeeded => TaskStatusV1::Succeeded,
            TaskState::Failed => TaskStatusV1::Failed,
            TaskState::Rejected => TaskStatusV1::Rejected,
            TaskState::TimedOut => TaskStatusV1::TimedOut,
            TaskState::Cancelled => TaskStatusV1::Cancelled,
            TaskState::Unknown => TaskStatusV1::Unknown,
        };
        let phase = (state.status == TaskState::Running)
            .then_some(self.phase)
            .flatten();
        PrivilegeTaskViewV1 {
            task_id: task.id.clone(),
            request_id: task.request_id.clone().expect("managed task has a receipt"),
            status,
            phase,
            approval: self.approval,
            dispatched: state.dispatched,
            command_started: self.command_started,
            outcome_unknown: self.outcome_unknown,
            waiting_user_until: (phase == Some(Phase::WaitingUser))
                .then_some(self.waiting_user_until)
                .flatten(),
            output_mode: self.output_mode,
            result: state
                .result
                .as_ref()
                .and_then(|result| result.exit_code)
                .map(|exit_code| BusinessResultV1 { exit_code }),
            error_code: self.error,
        }
    }

    pub(super) fn project(&self, task: &Task, state: &JobState, value: &mut Value) {
        let Value::Object(mut view) =
            serde_json::to_value(self.view(task, state)).expect("serializable task view")
        else {
            unreachable!("task view is an object");
        };
        // The existing result and error envelopes own these two v1 fields.
        view.remove("result");
        view.remove("error_code");
        value
            .as_object_mut()
            .expect("task metadata is an object")
            .extend(view);
    }

    fn active(&self, task: &Task, status: TaskState) -> bool {
        !status.finished()
            && status != TaskState::Cancelling
            && !task.cancel.is_cancelled_now()
            && self.termination.is_none()
            && self.deadline.is_none_or(|(at, _)| Instant::now() < at)
    }
}

/// Query only the original caller's managed task. The route must derive the
/// same source as submission from trusted context (never from a query field).
/// An empty list means no result can be recovered by this read.
pub(crate) fn lookup(
    registry: &Registry,
    auth: &AuthContext,
    verified_source: &str,
    request_id: &str,
) -> Result<Json<Value>, HttpError> {
    validate_managed_id(request_id)?;
    if verified_source.trim().is_empty() {
        return Err(err(
            StatusCode::FORBIDDEN,
            "task request lookup requires a verified source",
        ));
    }
    let candidates: Vec<_> = registry
        .lock()
        .values()
        .filter(|task| {
            task.owner == auth.principal
                && task.source == verified_source
                && task.request_id.as_deref() == Some(request_id)
        })
        .cloned()
        .collect();
    let rows: Vec<_> = candidates
        .into_iter()
        .filter_map(|task| {
            let tags = auth.scope.as_ref().map(|_| host_tags(&task.host));
            let state = task.lock();
            state.managed.as_ref()?;
            check_daemon_scope(
                &auth.scope,
                &task.host,
                tags.as_deref().unwrap_or_default(),
                &state.command,
            )
            .ok()?;
            Some(task.metadata(&state))
        })
        .collect();
    Ok(Json(
        serde_json::json!({"request_id": request_id, "tasks": rows,"managed_source":verified_source}),
    ))
}

pub(crate) enum WorkResult {
    Exited(i32),
    Failed(Code),
    AuthenticationInterrupted,
    /// A definitive refusal of the business request by the executing peer.
    /// Local send failures and channel closure do not establish this evidence.
    DispatchRefused,
    RateLimited(ExecutionLimitRejection),
    Disconnected,
}

/// Owned by a trusted worker that owns its channel and any pending approval or
/// prompt. Dropping the worker must clean up those resources, never the shared
/// SSH connection. This handle accepts lifecycle evidence, never answers.
#[derive(Clone)]
pub(crate) struct ManagedTask {
    task: Arc<Task>,
    changed: Arc<Notify>,
    auth: AuthContext,
}

impl ManagedTask {
    pub(crate) fn id(&self) -> &str {
        &self.task.id
    }

    pub(crate) fn cancellation(&self) -> ShutdownToken {
        self.task.cancel_token()
    }

    fn update<T>(
        &self,
        change: impl FnOnce(&mut JobState, &mut ManagedState) -> Result<T, Code>,
    ) -> Result<T, Code> {
        let mut state = self.task.lock();
        let mut managed = state.managed.take().expect("managed task state");
        let result = if managed.active(&self.task, state.status) {
            change(&mut state, &mut managed)
        } else {
            Err(managed
                .termination
                .or_else(|| {
                    managed
                        .deadline
                        .filter(|(at, _)| Instant::now() >= *at)
                        .map(|(_, code)| code)
                })
                .unwrap_or(Code::OperationCancelled))
        };
        state.managed = Some(managed);
        if result.is_ok() {
            self.changed.notify_one();
        }
        result
    }

    pub(crate) fn waiting_approval(
        &self,
        approval_id: Uuid,
        expires_at: DateTime<Utc>,
    ) -> Result<(), Code> {
        self.update(|state, managed| {
            if state.status != TaskState::Queued {
                return Err(Code::PlanChanged);
            }
            let remaining = (expires_at - Utc::now()).to_std().unwrap_or_default();
            managed.deadline = Some((deadline_after(remaining)?, Code::ApprovalExpired));
            managed.approval_id = Some(approval_id);
            state.status = TaskState::WaitingApproval;
            Ok(())
        })
    }

    /// AUTH-06 must already have authorized and rechecked this command. Only
    /// human approval can carry a rewritten business command.
    pub(crate) fn connecting(&self, basis: ApprovalBasisV1, command: &str) -> Result<(), Code> {
        ensure_command_length(command).map_err(|_| Code::PlanChanged)?;
        check_daemon_scope(
            &self.auth.scope,
            &self.task.host,
            &host_tags(&self.task.host),
            command,
        )
        .map_err(|_| Code::PolicyDenied)?;
        self.update(|state, managed| {
            match basis {
                ApprovalBasisV1::UserApproved if state.status == TaskState::WaitingApproval => (),
                ApprovalBasisV1::ModeSkipped
                    if state.status == TaskState::Queued && state.command == command =>
                {
                    ()
                }
                _ => return Err(Code::PlanChanged),
            }
            let deadline = deadline_after(managed.setup_timeout)?;
            managed.setup_deadline = Some(deadline);
            managed.deadline = Some((deadline, Code::ExecTimeout));
            managed.approval = Some(basis);
            managed.phase = Some(Phase::Connecting);
            state.status = TaskState::Running;
            state.command = command.to_string();
            Ok(())
        })
    }

    /// Call immediately before a request can reach the SSH channel. The same
    /// connection may carry unrelated tasks with their own channel and token.
    pub(crate) fn begin_ssh_dispatch(&self, output_mode: Option<OutputModeV1>) -> Result<(), Code> {
        self.update(|state, managed| {
            if managed.phase != Some(Phase::Connecting) {
                return Err(Code::PlanChanged);
            }
            if output_mode.is_some()
                && managed
                    .required_output_mode
                    .is_some_and(|required| Some(required) != output_mode)
            {
                return Err(Code::UnsupportedOperation);
            }
            state.dispatched = true;
            managed.authentication = Authentication::InProgress;
            managed.phase = Some(Phase::Authenticating);
            managed.output_mode = output_mode;
            Ok(())
        })
    }

    pub(crate) fn waiting_user(&self, expires_at: DateTime<Utc>) -> Result<DateTime<Utc>, Code> {
        let mut effective = expires_at;
        self.update(|_, managed| {
            if managed.phase != Some(Phase::Authenticating)
                || managed.authentication != Authentication::InProgress
            {
                return Err(Code::PlanChanged);
            }
            let now = Utc::now();
            let remaining = (expires_at - now)
                .to_std()
                .unwrap_or_default()
                .min(MAX_USER_WAIT);
            let now_instant = Instant::now();
            let deadline = now_instant
                .checked_add(remaining)
                .expect("bounded prompt duration")
                .min(managed.setup_deadline.expect("setup has a deadline"));
            effective = now
                + chrono::Duration::from_std(deadline.saturating_duration_since(now_instant))
                    .expect("bounded prompt duration");
            managed.deadline = Some((deadline, Code::AuthExpired));
            managed.waiting_user_until = Some(effective);
            managed.phase = Some(Phase::WaitingUser);
            Ok(())
        })?;
        Ok(effective)
    }

    /// An answer was consumed by AUTH-07. The answer stays with the worker.
    pub(crate) fn resume_authentication(&self) -> Result<(), Code> {
        self.update(|_, managed| {
            if managed.phase != Some(Phase::WaitingUser) {
                return Err(Code::PlanChanged);
            }
            managed.waiting_user_until = None;
            managed.deadline = managed.setup_deadline.map(|at| (at, Code::ExecTimeout));
            managed.phase = Some(Phase::Authenticating);
            Ok(())
        })
    }

    pub(crate) fn authenticated(&self) -> Result<(), Code> {
        self.update(|_, managed| {
            if managed.phase != Some(Phase::Authenticating)
                || managed.authentication != Authentication::InProgress
            {
                return Err(Code::PlanChanged);
            }
            managed.authentication = Authentication::Accepted;
            Ok(())
        })
    }

    /// The worker must atomically claim this boundary before it can release the
    /// business command. A disconnect after the claim may hide the outcome.
    pub(crate) fn begin_business_dispatch(&self, output_mode: OutputModeV1) -> Result<(), Code> {
        self.update(|_, managed| {
            if managed.phase != Some(Phase::Authenticating)
                || managed.authentication != Authentication::Accepted
            {
                return Err(Code::PlanChanged);
            }
            if managed
                .required_output_mode
                .is_some_and(|required| required != output_mode)
                || managed
                    .output_mode
                    .is_some_and(|known| known != output_mode)
            {
                return Err(Code::UnsupportedOperation);
            }
            managed.output_mode = Some(output_mode);
            managed.phase = Some(Phase::Executing);
            managed.command_started = CommandStartedV1::Unknown;
            managed.business_attempt_at = Some(Instant::now());
            Ok(())
        })
    }

    /// Some transports confirm entry into the business process, while
    /// the native driver only confirms submission. Both start the execution timer.
    fn record_dispatch(&self, confirmed: bool) -> Result<(), Code> {
        self.update(|_, managed| {
            if managed.phase != Some(Phase::Executing)
                || managed.command_started != CommandStartedV1::Unknown
                || managed.awaiting_start_evidence
            {
                return Err(Code::PlanChanged);
            }
            let deadline = deadline_after(managed.business_timeout)?;
            if confirmed {
                managed.command_started = CommandStartedV1::Yes;
                managed.business_started_at = Some(Instant::now());
            } else {
                managed.awaiting_start_evidence = true;
            }
            managed.deadline = Some((deadline, Code::ExecTimeout));
            Ok(())
        })
    }

    pub(crate) fn business_started(&self) -> Result<(), Code> {
        self.record_dispatch(true)
    }

    pub(crate) fn business_submitted(&self) -> Result<(), Code> {
        self.record_dispatch(false)
    }

    /// Only feed bytes the worker can attribute to the business stream.
    pub(crate) fn output(&self, stderr: bool, bytes: &[u8]) -> Result<(), Code> {
        self.update(|state, managed| {
            if managed.command_started != CommandStartedV1::Yes && !managed.awaiting_start_evidence
            {
                return Err(Code::PlanChanged);
            }
            if !stderr && !bytes.is_empty() && managed.awaiting_start_evidence {
                managed.awaiting_start_evidence = false;
                managed.command_started = CommandStartedV1::Yes;
                managed.business_started_at = managed.business_attempt_at;
            }
            if stderr && managed.output_mode == Some(OutputModeV1::Separate) {
                state.stderr.push(bytes);
            } else {
                state.stdout.push(bytes);
            }
            Ok(())
        })
    }

    /// Revoke a live plan using trusted approval evidence. The stop token is
    /// task-local, and an already finished task keeps its recorded result.
    pub(crate) async fn revoke(&self, approval_id: Uuid) -> bool {
        let revoked = self
            .update(|state, managed| {
                if managed.approval_id != Some(approval_id) {
                    return Err(Code::PlanChanged);
                }
                managed.termination = Some(Code::PlanChanged);
                state.status = TaskState::Cancelling;
                Ok(())
            })
            .is_ok();
        if revoked {
            self.task.cancel.cancel().await;
        }
        revoked
    }

    async fn expired(&self) -> Code {
        loop {
            let deadline = self
                .task
                .lock()
                .managed
                .as_ref()
                .expect("managed task state")
                .deadline;
            tokio::select! {
                _ = self.changed.notified() => {},
                code = wait_for_deadline(deadline) => {
                    // A transition can replace the old deadline at the same
                    // instant that its timer becomes ready.
                    if self.task.lock().managed.as_ref().expect("managed task state").deadline == deadline {
                        return code;
                    }
                },
            }
        }
    }
}

fn deadline_after(duration: Duration) -> Result<Instant, Code> {
    Instant::now()
        .checked_add(duration)
        .ok_or(Code::UnsupportedOperation)
}

async fn wait_for_deadline(deadline: Option<(Instant, Code)>) -> Code {
    match deadline {
        Some((at, code)) => {
            tokio::time::sleep_until(at.into()).await;
            code
        }
        None => pending().await,
    }
}

/// Reserve once, launch only the new job, and keep both operations owned by
/// the daemon if the submitter drops its HTTP future. This card does not
/// register a route or a production managed worker.
pub(crate) async fn start<F, Work>(
    state: &AppState,
    auth: AuthContext,
    input: Submission,
    worker: F,
) -> Result<Json<Value>, HttpError>
where
    F: FnOnce(ManagedTask) -> Work + Send + 'static,
    Work: Future<Output = WorkResult> + Send + 'static,
{
    let registry = state.tasks.clone();
    let shutdown = state.shutdown.clone();
    let drain = state.drain_registry.register().await;
    tokio::spawn(async move {
        let reservation_auth = auth.clone();
        let reserved = tokio::task::spawn_blocking(move || {
            // A hint must never alter the execution fingerprint or admission.
            // Only the newly reserved worker can publish an observation.
            let profile_target = LocalProfiles::default().target(&input.plan.host).ok();
            ManagedState::reserve(&registry, &reservation_auth, input)
                .map(|(task, created)| (task, created, profile_target))
        })
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
        .and_then(|result| result);
        let (task, created, profile_target) = match reserved {
            Ok(task) => task,
            Err(error) => {
                drain.unregister().await;
                return Err(error);
            }
        };
        let mut response = task.metadata(&task.lock());
        response["created"] = created.into();
        if created {
            let managed = ManagedTask {
                task,
                auth,
                changed: Arc::new(Notify::new()),
            };
            tokio::spawn(async move {
                let audit = run(managed, shutdown, worker).await;
                let _ = tokio::task::spawn_blocking(move || {
                    // finish() published the immutable result and released the
                    // registry lock. A late status update is strictly best effort.
                    let observation = profile_target.and_then(|target| audit.profile_event(target));
                    audit.append();
                    if let Some(event) = observation {
                        if let Err(error) = LocalProfiles::default().record_managed_result(event) {
                            tracing::debug!(%error,"managed profile observation skipped");
                        }
                    }
                })
                .await;
                drain.unregister().await;
            });
        } else {
            drain.unregister().await;
        }
        Ok(Json(response))
    })
    .await
    .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?
}

async fn run<F, Work>(task: ManagedTask, shutdown: ShutdownToken, worker: F) -> AuditRecord
where
    F: FnOnce(ManagedTask) -> Work,
    Work: Future<Output = WorkResult>,
{
    let completion = {
        // Construct the worker lazily. Even its setup must not be called once
        // cancellation or daemon shutdown has already won.
        let work = AssertUnwindSafe(async { worker(task.clone()).await }).catch_unwind();
        tokio::select! {
            biased;
            _ = task.task.cancel.cancelled() => WorkResult::Failed(Code::OperationCancelled),
            _ = shutdown.cancelled() => WorkResult::Failed(Code::OperationCancelled),
            code = task.expired() => WorkResult::Failed(code),
            result = work => result.unwrap_or(WorkResult::Disconnected),
        }
    }; // releases the worker's task-owned channel and pending waits
       // Freeze and publish the terminal evidence before waking other observers.
    let audit = finish(&task.task, completion);
    task.task.cancel.cancel().await;
    audit
}

fn finish(task: &Task, completion: WorkResult) -> AuditRecord {
    let mut state = task.lock();
    let mut managed = state.managed.take().expect("managed task state");
    let attempted = managed.business_attempt_at;
    let dispatch_refused = matches!(completion, WorkResult::DispatchRefused)
        && managed.command_started == CommandStartedV1::Unknown;
    let exit = match completion {
        WorkResult::Exited(code) if attempted.is_some() => Some(code),
        _ => None,
    };
    let mut code = match &completion {
        WorkResult::Exited(_) if exit.is_some() => None,
        WorkResult::Exited(_) => Some(Code::PlanChanged),
        WorkResult::Failed(code) => Some(*code),
        WorkResult::AuthenticationInterrupted => Some(Code::AuthenticationFailed),
        WorkResult::DispatchRefused => Some(Code::UnsupportedOperation),
        WorkResult::RateLimited(_) => Some(Code::RateLimited),
        WorkResult::Disconnected if attempted.is_some() => Some(Code::RemoteOutcomeUnknown),
        WorkResult::Disconnected if state.dispatched => Some(Code::AuthenticationFailed),
        WorkResult::Disconnected => Some(Code::SshAuthFailed),
    };
    let stopped = state.status == TaskState::Cancelling || code == Some(Code::OperationCancelled);
    if exit.is_none() {
        code = managed.termination.or(code);
        if managed.termination.is_none() && stopped {
            code = Some(Code::OperationCancelled);
        }
        if dispatch_refused {
            managed.command_started = CommandStartedV1::No;
        } else if attempted.is_some() && code != Some(Code::ExecTimeout) {
            code = Some(Code::RemoteOutcomeUnknown);
        } else if attempted.is_none() && code == Some(Code::RemoteOutcomeUnknown) {
            code = Some(if state.dispatched {
                Code::AuthenticationFailed
            } else {
                Code::SshAuthFailed
            });
        }
    } else {
        managed.command_started = CommandStartedV1::Yes;
    }
    managed.outcome_unknown = attempted.is_some() && exit.is_none() && !dispatch_refused;
    managed.authentication = match (managed.authentication, code) {
        (Authentication::InProgress, Some(Code::AuthExpired)) => Authentication::Expired,
        (Authentication::InProgress, Some(Code::AuthenticationFailed))
            if !matches!(completion, WorkResult::AuthenticationInterrupted) =>
        {
            Authentication::Failed
        }
        (Authentication::InProgress, _) => Authentication::Interrupted,
        (status, _) => status,
    };
    state.status = match (exit, code) {
        (Some(0), _) => TaskState::Succeeded,
        (Some(_), _) => TaskState::Failed,
        (_, Some(Code::OperationCancelled)) => TaskState::Cancelled,
        (_, Some(Code::ExecTimeout | Code::AuthExpired)) => TaskState::TimedOut,
        (_, Some(Code::RemoteOutcomeUnknown)) => TaskState::Unknown,
        (
            _,
            Some(
                Code::ApprovalRejected
                | Code::ApprovalExpired
                | Code::PolicyDenied
                | Code::GatePaused
                | Code::RateLimited
                | Code::CommandBlocked
                | Code::PlanChanged,
            ),
        ) => TaskState::Rejected,
        _ => TaskState::Failed,
    };
    let end = Instant::now();
    let execution_ms = managed
        .business_started_at
        .map(|at| end.saturating_duration_since(at).as_millis());
    let dispatch_elapsed_ms = attempted
        .filter(|_| execution_ms.is_none())
        .map(|at| end.saturating_duration_since(at).as_millis());
    let wait_ms = managed
        .business_started_at
        .or(attempted)
        .unwrap_or(end)
        .saturating_duration_since(managed.accepted_at)
        .as_millis();
    state.result = exit.map(|exit_code| {
        let dropped = state
            .stdout
            .total
            .saturating_add(state.stderr.total)
            .saturating_sub((state.stdout.bytes.len() + state.stderr.bytes.len()) as u64);
        ExecResult {
            host: task.host.clone(),
            command: state.command.clone(),
            exit_code: Some(exit_code),
            stdout: retained_text(&state.stdout),
            stderr: retained_text(&state.stderr),
            duration_ms: execution_ms.or(dispatch_elapsed_ms).unwrap_or(0),
            risk_level: managed.risk,
            truncated: dropped != 0,
            dropped_bytes: usize::try_from(dropped).unwrap_or(usize::MAX),
            side_effect: managed.plan.side_effect.clone(),
            risk_unclassified: false,
        }
    });
    state.error = code.map(|code| {
        let mut details = serde_json::json!({
            "dispatched": state.dispatched, "command_started": managed.command_started,
            "outcome_unknown": managed.outcome_unknown, "process_stopped": false,
            "output_complete": false,
        });
        if let (Code::RateLimited, WorkResult::RateLimited(limit)) = (code, &completion) {
            details["class"] = serde_json::json!(ExecutionClass::Exec);
            details["scope"] = serde_json::json!(limit.scope);
            details["current"] = limit.current.into();
            details["limit"] = limit.limit.into();
            details["retry_after_secs"] = serde_json::json!(limit.retry_after_secs);
        }
        let timed_out = code == Code::ExecTimeout;
        let error = ErrorBody {
            error: error_message(code).into(),
            code: Some(
                serde_json::to_value(code)
                    .expect("error code is serializable")
                    .as_str()
                    .expect("error code is a string")
                    .into(),
            ),
            timed_out: timed_out.then_some(true),
            partial_stdout: (timed_out && state.stdout.total != 0)
                .then(|| retained_text(&state.stdout).into_boxed_str()),
            partial_stderr: (timed_out && state.stderr.total != 0)
                .then(|| retained_text(&state.stderr).into_boxed_str()),
            process_stopped: timed_out.then_some(false),
            details: Some(Box::new(details)),
            ..ErrorBody::default()
        };
        serde_json::to_value(error).expect("serializable task error")
    });
    managed.error = code;
    managed.phase = None;
    managed.waiting_user_until = None;
    managed.deadline = None;
    state.finished_at = Some(end);
    let record = AuditRecord {
        task_id: task.id.clone(),
        source: task.source.clone(),
        host: task.host.clone(),
        command: state.command.clone(),
        original_command: (managed.plan.command != state.command)
            .then(|| managed.plan.command.clone()),
        change_id: managed.plan.change_id.clone(),
        login_account: managed.plan.login_account.clone(),
        identity: managed.plan.identity,
        risk: managed.risk,
        approval_id: managed.approval_id,
        approval: managed.approval,
        authentication: managed.authentication,
        dispatched: state.dispatched,
        command_started: managed.command_started,
        status: state.status,
        error_code: code,
        termination: managed
            .termination
            .or_else(|| stopped.then_some(Code::OperationCancelled)),
        outcome_unknown: managed.outcome_unknown,
        exit_code: exit,
        wait_ms,
        execution_ms,
        dispatch_elapsed_ms,
    };
    state.managed = Some(managed);
    record
}

fn retained_text(stream: &Stream) -> String {
    String::from_utf8_lossy(&stream.bytes.iter().copied().collect::<Vec<_>>()).into_owned()
}

fn error_message(code: Code) -> &'static str {
    match code {
        Code::ApprovalRejected => "approval was rejected",
        Code::ApprovalExpired => "approval expired",
        Code::PolicyDenied => "operation denied by policy",
        Code::GatePaused => "execution gate paused",
        Code::RateLimited => "execution limit exceeded",
        Code::CommandBlocked => "command blocked",
        Code::SshAuthFailed => "SSH setup or login failed before business dispatch",
        Code::AuthExpired => "authentication input expired",
        Code::AuthenticationFailed => {
            "managed authentication did not complete before business dispatch"
        }
        Code::OperationCancelled => "operation cancelled before business dispatch",
        Code::PlanChanged => "managed plan changed or authorization was withdrawn",
        Code::UnsupportedOperation => "managed operation is unsupported",
        Code::DaemonUnavailable => "executing daemon unavailable",
        Code::PrivilegeVersionUnsupported => "managed task protocol unsupported",
        Code::RequestIdConflict => "request_id already identifies a different plan",
        Code::ExecTimeout => "managed task exceeded its deadline",
        Code::RemoteOutcomeUnknown => {
            "remote business outcome unknown; only query the original task"
        }
    }
}

#[derive(Serialize)]
struct AuditRecord {
    task_id: String,
    #[serde(skip)]
    source: String,
    #[serde(skip)]
    host: String,
    #[serde(skip)]
    command: String,
    #[serde(skip)]
    original_command: Option<String>,
    #[serde(skip)]
    change_id: Option<String>,
    login_account: String,
    identity: OperationIdentityV1,
    #[serde(skip)]
    risk: RiskLevel,
    approval_id: Option<Uuid>,
    approval: Option<ApprovalBasisV1>,
    authentication: Authentication,
    dispatched: bool,
    command_started: CommandStartedV1,
    status: TaskState,
    error_code: Option<Code>,
    termination: Option<Code>,
    outcome_unknown: bool,
    exit_code: Option<i32>,
    wait_ms: u128,
    execution_ms: Option<u128>,
    dispatch_elapsed_ms: Option<u128>,
}

impl AuditRecord {
    fn profile_event(&self, target: ProfileWriteTarget) -> Option<ManagedPrivilegeResult> {
        let OperationIdentityV1::Privileged { method, .. } = self.identity else {
            return None;
        };
        // AuthenticationFailed also covers wrong or unavailable credentials.
        // No existing failure code proves a host-wide denial. A confirmed
        // non-zero business exit still demonstrates use of this method.
        if self.authentication != Authentication::Accepted
            || self.approval.is_none()
            || !self.dispatched
            || self.command_started != CommandStartedV1::Yes
            || self.outcome_unknown
            || self.error_code.is_some()
            || self.exit_code.is_none()
            || self.termination.is_some()
        {
            return None;
        }
        Some(ManagedPrivilegeResult {
            target,
            method,
            outcome: ManagedPrivilegeOutcome::TargetConfirmedAndBusinessStarted,
        })
    }

    fn append(self) {
        // Keep managed metadata in the existing audit reason. Business output,
        // adapter messages, prompt text, and answers never enter the record.
        let note = format!("managed_task {}", serde_json::json!(self));
        let result = ExecResult {
            host: self.host,
            command: self.command,
            exit_code: self.exit_code,
            stdout: String::new(),
            stderr: String::new(),
            duration_ms: self.execution_ms.or(self.dispatch_elapsed_ms).unwrap_or(0),
            risk_level: self.risk,
            truncated: false,
            dropped_bytes: 0,
            side_effect: None,
            risk_unclassified: false,
        };
        let decision = match (self.approval, self.error_code) {
            (Some(ApprovalBasisV1::UserApproved), _) if self.original_command.is_some() => {
                Some((AuditDecision::ApprovedRewritten, "human"))
            }
            (Some(ApprovalBasisV1::UserApproved), _) => Some((AuditDecision::Approved, "human")),
            (Some(ApprovalBasisV1::ModeSkipped), _) => Some((AuditDecision::AutoAllowed, "rule")),
            (_, Some(Code::ApprovalRejected)) => Some((AuditDecision::Rejected, "human")),
            (_, Some(Code::ApprovalExpired)) => Some((AuditDecision::TimedOut, "timeout")),
            (_, Some(Code::CommandBlocked)) => Some((AuditDecision::Blocked, "rule")),
            _ => None,
        };
        if let Err(error) = agent2ssh::store::append_audit_with_decision(
            &result,
            self.risk,
            Some(&note),
            self.change_id.as_deref(),
            Some(&self.source),
            decision,
        ) {
            tracing::warn!(task_id = %self.task_id, %error, "managed task audit write failed");
        }
    }
}

#[cfg(test)]
#[path = "managed/tests.rs"]
mod tests;
