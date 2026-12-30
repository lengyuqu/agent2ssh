//! Daemon-owned SSH jobs. All commands go through the existing preflight and
//! observed capture path; polling neither runs commands nor consumes output.
use super::*;
use agent2ssh::embedded_ssh::ExecObserver;
use agent2ssh::ws_drain::ShutdownToken;
use base64::Engine;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::VecDeque;
use std::sync::Mutex as StdMutex;
use std::time::Duration;

#[path = "exec_tasks/managed.rs"]
pub(super) mod managed;

pub(super) const STREAM_LIMIT: usize = 1024 * 1024;
const PAGE_LIMIT: usize = 64 * 1024;
const TASK_LIMIT: usize = 64;
const RETENTION: Duration = Duration::from_secs(3600);
const RECEIPT_HOURS: i64 = 24;
const RECEIPT_LIMIT: usize = 8192;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum TaskState {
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

impl TaskState {
    fn finished(self) -> bool {
        matches!(
            self,
            Self::Succeeded
                | Self::Failed
                | Self::Rejected
                | Self::TimedOut
                | Self::Cancelled
                | Self::Unknown
        )
    }
}

/// Byte-addressed rolling output; pages never split or corrupt the underlying
/// byte sequence, even when a client displays a UTF-8 excerpt.
#[derive(Default)]
struct Stream {
    bytes: VecDeque<u8>,
    total: u64,
}

impl Stream {
    fn push(&mut self, bytes: &[u8]) {
        self.total = self.total.saturating_add(bytes.len() as u64);
        let bytes = &bytes[bytes.len().saturating_sub(STREAM_LIMIT)..];
        let evict = (self.bytes.len() + bytes.len()).saturating_sub(STREAM_LIMIT);
        self.bytes.drain(..evict);
        self.bytes.extend(bytes);
    }

    fn page(&self, requested: u64, limit: usize) -> Value {
        let retained_from = self.total - self.bytes.len() as u64;
        let offset = requested.max(retained_from).min(self.total);
        let data: Vec<u8> = self
            .bytes
            .iter()
            .skip((offset - retained_from) as usize)
            .take(limit)
            .copied()
            .collect();
        let next = offset + data.len() as u64;
        serde_json::json!({
            "requested_offset": requested, "offset": offset,
            "next_offset": next, "retained_from": retained_from, "total_bytes": self.total,
            "gap": requested < retained_from, "truncated": retained_from != 0,
            "has_more": next < self.total,
            "content_base64": base64::engine::general_purpose::STANDARD.encode(&data),
            "text": std::str::from_utf8(&data).ok(),
        })
    }
}

struct JobState {
    status: TaskState,
    command: String,
    dispatched: bool,
    stdout: Stream,
    stderr: Stream,
    result: Option<ExecResult>,
    error: Option<Value>,
    finished_at: Option<Instant>,
    managed: Option<managed::ManagedState>,
}

pub(super) struct Task {
    pub(super) id: String,
    owner: [u8; 32],
    host: String,
    pub(super) source: String,
    request_id: Option<String>,
    batch_request_id: Option<String>,
    created_at: chrono::DateTime<Utc>,
    cancel: ShutdownToken,
    local: bool,
    state: StdMutex<JobState>,
}

impl Task {
    pub(super) fn snapshot(&self) -> Value {
        self.metadata(&self.lock())
    }
    pub(super) fn set_authorized_command(&self, command: &str) {
        let mut state = self.lock();
        state.command = command.to_owned();
        if state.status == TaskState::WaitingApproval {
            state.status = TaskState::Queued;
        }
    }
    fn lock(&self) -> std::sync::MutexGuard<'_, JobState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
    pub(super) fn cancel_token(&self) -> ShutdownToken {
        self.cancel.clone()
    }
    pub(super) fn awaiting_approval(&self) {
        let mut state = self.lock();
        if state.status == TaskState::Queued {
            state.status = TaskState::WaitingApproval;
        }
    }
    fn visible(&self, auth: &AuthContext) -> bool {
        (auth.scope.is_none() || self.owner == auth.principal)
            && check_daemon_scope(
                &auth.scope,
                &self.host,
                &host_tags(&self.host),
                &self.lock().command,
            )
            .is_ok()
    }
    fn metadata(&self, state: &JobState) -> Value {
        let mut value = serde_json::json!({"task_id":self.id,"host":self.host,"source":self.source,
            "request_id":self.request_id,"batch_request_id":self.batch_request_id,"command":state.command,"status":state.status,
            "created_at":self.created_at,"finished":state.status.finished(),"dispatched":state.dispatched,
            "outcome_unknown":state.status == TaskState::Unknown || (!self.local && state.status == TaskState::TimedOut),
            "stdout_bytes":state.stdout.total,"stderr_bytes":state.stderr.total});
        if let Some(managed) = &state.managed {
            managed.project(self, state, &mut value);
        }
        value
    }
    fn result_payload(&self, state: &JobState) -> Result<Value, HttpError> {
        let mut value = self.metadata(state);
        value["result"] = serde_json::to_value(&state.result)
            .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
        value["error"] = serde_json::to_value(&state.error)
            .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))?;
        Ok(value)
    }
    async fn stop(&self) {
        {
            let mut state = self.lock();
            if state.status.finished() {
                return;
            }
            state.status = TaskState::Cancelling;
        }
        self.cancel.cancel().await;
    }
    pub(super) fn finish(
        &self,
        status: TaskState,
        result: Option<ExecResult>,
        error: Option<Value>,
    ) {
        let mut state = self.lock();
        state.status = status;
        state.result = result;
        if let Some(dispatched) = error
            .as_ref()
            .and_then(|error| error["details"]["dispatched"].as_bool())
        {
            state.dispatched = dispatched;
        }
        state.error = error;
        state.finished_at = Some(Instant::now());
    }
}

impl ExecObserver for Task {
    fn begin_dispatch(&self) -> bool {
        let mut state = self.lock();
        if state.managed.is_some()
            || state.status == TaskState::Cancelling
            || self.cancel.is_cancelled_now()
        {
            return false;
        }
        state.status = TaskState::Running;
        state.dispatched = true;
        true
    }
    fn cancellation_token(&self) -> Option<ShutdownToken> {
        Some(self.cancel_token())
    }
    fn stop_requested(&self) -> bool {
        self.cancel.is_cancelled_now()
    }
    fn output(&self, stderr: bool, bytes: &[u8]) {
        let mut state = self.lock();
        if self.local && state.status.finished() {
            return;
        }
        if stderr {
            state.stderr.push(bytes);
        } else {
            state.stdout.push(bytes);
        }
    }
}

fn validate_request_id(id: &str) -> Result<(), HttpError> {
    if id.trim().is_empty() || id.len() > 128 {
        Err(err(
            StatusCode::BAD_REQUEST,
            "request_id must be 1–128 bytes",
        ))
    } else {
        Ok(())
    }
}

/// Retain a small dispatch receipt longer than output, including across a
/// daemon restart. A retry cannot turn an unknown command outcome into another
/// execution. The receipt contains hashes and identifiers, never command/input.
#[derive(Clone, Serialize, Deserialize)]
struct Receipt {
    owner: [u8; 32],
    source: String,
    request_id: String,
    fingerprint: [u8; 32],
    task_id: String,
    created_at: chrono::DateTime<Utc>,
}

struct Reservation {
    host: String,
    command: String,
    source: String,
    request_id: Option<String>,
    batch_request_id: Option<String>,
    fingerprint: [u8; 32],
    managed: Option<managed::ManagedState>,
}

pub(super) struct Registry {
    epoch: Uuid,
    tasks: StdMutex<HashMap<String, Arc<Task>>>,
    receipt_path: Option<std::path::PathBuf>,
    receipts: StdMutex<Result<Vec<Receipt>, String>>,
    local: bool,
}

impl Registry {
    #[cfg(test)]
    pub(super) fn new() -> Self {
        Self {
            epoch: Uuid::new_v4(),
            tasks: StdMutex::new(HashMap::new()),
            receipt_path: None,
            receipts: StdMutex::new(Ok(Vec::new())),
            local: false,
        }
    }

    pub(super) fn persistent(config_dir: &std::path::Path) -> Self {
        Self::open(config_dir.join("task_receipts.json"), false)
    }

    pub(super) fn persistent_local(config_dir: &std::path::Path) -> Self {
        Self::open(config_dir.join("local_task_receipts.json"), true)
    }

    fn open(path: std::path::PathBuf, local: bool) -> Self {
        let receipts = match std::fs::read(&path) {
            Ok(bytes) => {
                serde_json::from_slice::<Vec<Receipt>>(&bytes).map_err(|error| error.to_string())
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
            Err(error) => Err(error.to_string()),
        };
        Self {
            epoch: Uuid::new_v4(),
            tasks: StdMutex::new(HashMap::new()),
            receipt_path: Some(path),
            receipts: StdMutex::new(receipts),
            local,
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<String, Arc<Task>>> {
        let mut tasks = self
            .tasks
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        tasks.retain(|_, task| {
            task.lock()
                .finished_at
                .is_none_or(|finished| finished.elapsed() < RETENTION)
        });
        tasks
    }
    pub(super) fn reap(&self) {
        drop(self.lock());
    }

    fn get(&self, id: &str, auth: &AuthContext) -> Result<Arc<Task>, HttpError> {
        let (epoch, job) = id
            .split_once('.')
            .ok_or_else(|| err(StatusCode::BAD_REQUEST, "invalid task ID"))?;
        let epoch =
            Uuid::parse_str(epoch).map_err(|_| err(StatusCode::BAD_REQUEST, "invalid task ID"))?;
        Uuid::parse_str(job).map_err(|_| err(StatusCode::BAD_REQUEST, "invalid task ID"))?;
        if epoch != self.epoch {
            let message = if self.local {
                "task belongs to another daemon instance; local outcome may be unknown, do not replay"
            } else {
                "task belongs to another daemon instance; remote outcome may be unknown, do not replay"
            };
            return Err((
                StatusCode::NOT_FOUND,
                Json(ErrorBody::coded("task_daemon_restarted", message)),
            ));
        }
        let task = self.lock().get(id).cloned();
        task.filter(|task| task.visible(auth)).ok_or_else(|| (StatusCode::NOT_FOUND, Json(ErrorBody::coded("task_expired_or_unknown", "task is expired, unknown or unavailable to this token; do not replay automatically"))))
    }

    pub(super) fn inspect_batch(
        &self,
        auth: &AuthContext,
        source: &str,
        batch_id: &str,
        targets: &[String],
    ) -> Result<Vec<Value>, HttpError> {
        let receipts = self.receipts.lock().unwrap_or_else(|e| e.into_inner());
        let receipts = receipts.as_ref().map_err(|_| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "task receipt store unavailable; outcomes unknown",
            )
        })?;
        let tasks = self.lock();
        let mut rows = Vec::new();
        for host in targets {
            let child = super::batch_child_request_id(batch_id, host);
            let receipt = receipts
                .iter()
                .find(|r| r.owner == auth.principal && r.source == source && r.request_id == child);
            let row = match receipt {
                Some(receipt) => match tasks
                    .get(&receipt.task_id)
                    .filter(|task| task.visible(auth))
                {
                    Some(task) => {
                        serde_json::json!({"host":host, "task":task.metadata(&task.lock()), "state":"available"})
                    }
                    None => {
                        serde_json::json!({"host":host, "task_id":receipt.task_id, "state":"result_unavailable", "outcome_unknown":true})
                    }
                },
                None => {
                    serde_json::json!({"host":host, "state":"reservation_unavailable", "outcome_unknown":true})
                }
            };
            rows.push(row);
        }
        Ok(rows)
    }
    fn insert(
        &self,
        auth: &AuthContext,
        request: &ExecRequest,
        request_id: Option<String>,
        expected_route: Option<&agent2ssh::route_binding::ExpectedRoute>,
        batch_request_id: Option<String>,
    ) -> Result<(Arc<Task>, bool), HttpError> {
        let bytes = match expected_route {
            Some(route) => serde_json::to_vec(&(request, route)),
            None => serde_json::to_vec(request),
        }
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
        let fingerprint: [u8; 32] = Sha256::digest(bytes).into();
        self.reserve(auth, request, request_id, fingerprint, batch_request_id)
    }

    pub(super) fn lookup(
        &self,
        auth: &AuthContext,
        source: &str,
        request_id: &str,
    ) -> Result<Value, HttpError> {
        let receipts = self.receipts.lock().unwrap_or_else(|e| e.into_inner());
        let receipts = receipts.as_ref().map_err(|_| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "task receipt store unavailable; outcome unknown, do not replay",
            )
        })?;
        let tasks = self.lock();
        let receipt = receipts.iter().find(|entry| {
            entry.owner == auth.principal
                && entry.source == source
                && entry.request_id == request_id
                && (tasks.contains_key(&entry.task_id)
                    || Utc::now().signed_duration_since(entry.created_at)
                        < chrono::Duration::hours(RECEIPT_HOURS))
        });
        let Some(receipt) = receipt else {
            return Ok(
                serde_json::json!({"state":"reservation_unavailable", "request_id":request_id, "outcome_unknown":true}),
            );
        };
        match tasks
            .get(&receipt.task_id)
            .filter(|task| task.visible(auth))
        {
            Some(task) => Ok(serde_json::json!({"state":"available", "task":task.snapshot()})),
            None => Ok(
                serde_json::json!({"state":"result_unavailable", "request_id":request_id, "task_id":receipt.task_id, "outcome_unknown":true}),
            ),
        }
    }

    pub(super) fn reserve(
        &self,
        auth: &AuthContext,
        request: &ExecRequest,
        request_id: Option<String>,
        fingerprint: [u8; 32],
        batch_request_id: Option<String>,
    ) -> Result<(Arc<Task>, bool), HttpError> {
        self.reserve_task(
            auth,
            Reservation {
                host: request.host.clone(),
                command: request.command.clone(),
                source: request.source.clone().unwrap_or_else(|| "daemon".into()),
                request_id,
                batch_request_id,
                fingerprint,
                managed: None,
            },
        )
    }

    fn reserve_task(
        &self,
        auth: &AuthContext,
        reservation: Reservation,
    ) -> Result<(Arc<Task>, bool), HttpError> {
        let Reservation {
            host,
            command,
            source,
            request_id,
            batch_request_id,
            fingerprint,
            managed,
        } = reservation;
        // Insertion is serialized across the durable reservation and the live
        // registry. Persist before publishing a job which could dispatch.
        let mut receipt_state = self.receipts.lock().unwrap_or_else(|e| e.into_inner());
        let mut tasks = self.lock();
        let now = Utc::now();
        let mut new_receipts = None;
        if let Some(key) = request_id.as_ref() {
            let receipts = receipt_state.as_ref().map_err(|_| {
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    Json(ErrorBody::coded(
                        "task_receipt_unavailable",
                        "task receipt store cannot be read; no command dispatched",
                    )),
                )
            })?;
            let mut retained: Vec<_> = receipts
                .iter()
                .filter(|receipt| {
                    tasks.contains_key(&receipt.task_id)
                        || now.signed_duration_since(receipt.created_at)
                            < chrono::Duration::hours(RECEIPT_HOURS)
                })
                .cloned()
                .collect();
            if let Some(receipt) = retained.iter().find(|receipt| {
                receipt.owner == auth.principal
                    && receipt.source == source
                    && receipt.request_id == *key
            }) {
                if receipt.fingerprint != fingerprint {
                    let (code, message) = if managed.is_some() {
                        (
                            "request_id_conflict",
                            "request_id already identifies a different plan",
                        )
                    } else {
                        (
                            "task_request_conflict",
                            "request_id already identifies a different command",
                        )
                    };
                    return Err((StatusCode::CONFLICT, Json(ErrorBody::coded(code, message))));
                }
                let existing = tasks.get(&receipt.task_id).cloned();
                drop(tasks);
                if let Some(task) = existing.filter(|task| task.visible(auth)) {
                    return Ok((task, false));
                }
                if managed.is_some() {
                    let mut error = ErrorBody::coded(
                        "remote_outcome_unknown",
                        "request_id already reserved a task whose result is unavailable; only query the original task",
                    );
                    error.details = Some(Box::new(serde_json::json!({
                        "task_id": receipt.task_id, "outcome_unknown": true,
                    })));
                    return Err((StatusCode::CONFLICT, Json(error)));
                }
                let code = if receipt.task_id.starts_with(&format!("{}.", self.epoch)) {
                    "task_expired_or_unknown"
                } else {
                    "task_daemon_restarted"
                };
                return Err((StatusCode::CONFLICT, Json(ErrorBody::coded(code, "request_id already reserved a task whose result is unavailable; it will not be replayed"))));
            }
            if retained.len() >= RECEIPT_LIMIT {
                return Err(err(
                    StatusCode::TOO_MANY_REQUESTS,
                    "task request receipt limit reached; no command dispatched",
                ));
            }
            // The ID is reserved before spawning, not after an ambiguous reply.
            let id = format!("{}.{}", self.epoch, Uuid::new_v4());
            retained.push(Receipt {
                owner: auth.principal,
                source: source.clone(),
                request_id: key.clone(),
                fingerprint,
                task_id: id,
                created_at: now,
            });
            new_receipts = Some(retained);
        }
        let oldest = if tasks.len() >= TASK_LIMIT {
            Some(
                tasks
                    .values()
                    .filter_map(|task| task.lock().finished_at.map(|at| (at, task.id.clone())))
                    .min_by_key(|(at, _)| *at)
                    .ok_or_else(|| err(StatusCode::TOO_MANY_REQUESTS, "active task limit reached"))?
                    .1,
            )
        } else {
            None
        };
        let id = if let Some(receipts) = new_receipts {
            let id = receipts
                .last()
                .expect("new receipt reserved")
                .task_id
                .clone();
            if let Some(path) = &self.receipt_path {
                if let Err(error) = agent2ssh::store::write_private_json(path, &receipts) {
                    // A failure after an atomic rename can be indeterminate.
                    // Disable further keyed starts until recovery rather than
                    // trusting the potentially stale memory snapshot.
                    *receipt_state = Err(error.to_string());
                    return Err((
                        StatusCode::INTERNAL_SERVER_ERROR,
                        Json(ErrorBody::coded(
                            "task_receipt_unavailable",
                            "failed to reserve task receipt; no command dispatched",
                        )),
                    ));
                }
            }
            *receipt_state = Ok(receipts);
            id
        } else {
            format!("{}.{}", self.epoch, Uuid::new_v4())
        };
        if let Some(id) = oldest {
            tasks.remove(&id);
        }
        let task = Arc::new(Task {
            id: id.clone(),
            owner: auth.principal,
            host,
            source,
            request_id,
            batch_request_id,
            created_at: Utc::now(),
            cancel: ShutdownToken::new(),
            local: self.local,
            state: StdMutex::new(JobState {
                status: TaskState::Queued,
                command,
                dispatched: false,
                stdout: Stream::default(),
                stderr: Stream::default(),
                result: None,
                error: None,
                finished_at: None,
                managed,
            }),
        });
        tasks.insert(id, task.clone());
        Ok((task, true))
    }
}

type HttpError = (StatusCode, Json<ErrorBody>);

#[derive(Deserialize)]
pub(super) struct StartBody {
    #[serde(flatten)]
    pub(super) request: ExecRequest,
    pub(super) request_id: Option<String>,
    pub(super) expected_route: Option<agent2ssh::route_binding::ExpectedRoute>,
    #[serde(skip)]
    pub(super) batch_request_id: Option<String>,
}

pub(super) async fn start_task(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<StartBody>,
) -> Result<Json<Value>, HttpError> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let mut request = body.request;
    let source = source_or_env_for_request(request.source.clone(), "daemon")?;
    request.source = Some(source);
    ensure_command_length(&request.command)?;
    agent2ssh::session::resolve_host(&request.host).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    check_daemon_scope(
        &auth.scope,
        &request.host,
        &host_tags(&request.host),
        &request.command,
    )
    .map_err(|e| err(StatusCode::FORBIDDEN, e))?;
    if let Some(id) = &body.request_id {
        validate_request_id(id)?;
    }
    request.max_output_bytes = Some(
        request
            .max_output_bytes
            .unwrap_or(STREAM_LIMIT)
            .min(STREAM_LIMIT),
    );
    // A caller may disconnect while the durable reservation is being written.
    // Keep reservation and worker launch under one owned future so that does
    // not leave a task permanently queued. Disk I/O stays off the async runtime.
    let drain = state.drain_registry.register().await;
    tokio::spawn(async move {
        let registry = state.tasks.clone();
        let reservation_auth = auth.clone();
        let reservation_request = request.clone();
        let expected_route = body.expected_route;
        let reservation_route = expected_route.clone();
        let reservation = tokio::task::spawn_blocking(move || {
            registry.insert(
                &reservation_auth,
                &reservation_request,
                body.request_id,
                reservation_route.as_ref(),
                body.batch_request_id,
            )
        })
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e))
        .and_then(|result| result);
        let (task, created) = match reservation {
            Ok(reserved) => reserved,
            Err(error) => {
                drain.unregister().await;
                return Err(error);
            }
        };
        let mut response = task.metadata(&task.lock());
        response["created"] = serde_json::json!(created);
        if created {
            tokio::spawn(async move {
                let task_id = task.id.clone();
                agent2ssh::store::with_exec_task_audit(
                    task_id,
                    run_task(state, auth, task, request, expected_route),
                )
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

async fn run_task(
    state: AppState,
    auth: AuthContext,
    task: Arc<Task>,
    mut request: ExecRequest,
    expected_route: Option<agent2ssh::route_binding::ExpectedRoute>,
) {
    let task_note = format!("task_id={}", task.id);
    request.reason = Some(match request.reason.take() {
        Some(reason) if !reason.is_empty() => format!("{reason}; {task_note}"),
        _ => task_note,
    });
    if task.stop_requested() || state.shutdown.is_cancelled_now() {
        let message = if task.stop_requested() {
            "task cancelled before authorization"
        } else {
            "daemon shutting down; task cancelled before authorization"
        };
        append_rejected_exec_audit(
            &task.source,
            &request.host,
            &request.command,
            effective_command_risk(&request.command).await,
            message,
            request.change_id.as_deref(),
        );
        task.finish(TaskState::Cancelled, None, None);
        return;
    }
    let preflight = preflight_guarded_request_inner(
        &state,
        agent2ssh::limits::ExecutionClass::Exec,
        &auth,
        &request.host,
        host_tags(&request.host),
        task.source.clone(),
        &request.command,
        None,
        request.force,
        request.reason.clone(),
        request.change_id.clone(),
        AuthorizationUse::Task { task: task.clone() },
    )
    .await;
    let pf = match preflight {
        Ok(pf) => pf,
        Err((status, Json(body))) => {
            let terminal = if task.stop_requested() {
                TaskState::Cancelled
            } else if status == StatusCode::FORBIDDEN || status == StatusCode::REQUEST_TIMEOUT {
                TaskState::Rejected
            } else {
                TaskState::Failed
            };
            task.finish(terminal, None, serde_json::to_value(body).ok());
            return;
        }
    };
    if let Some(rewritten) = pf.command {
        request.command = rewritten;
    }
    {
        let mut inner = task.lock();
        inner.command = request.command.clone();
        if inner.status == TaskState::WaitingApproval {
            inner.status = TaskState::Queued;
        }
    }
    if pf.approved && pf.risk == RiskLevel::High {
        request.force = true;
    }
    let snapshot = if let Some(expected) = expected_route {
        let config = match agent2ssh::store::load_config() {
            Ok(config) => config,
            Err(error) => {
                append_rejected_exec_audit(
                    &task.source,
                    &request.host,
                    &request.command,
                    pf.risk,
                    "route configuration unavailable; no command dispatched",
                    request.change_id.as_deref(),
                );
                task.finish(
                    TaskState::Failed,
                    None,
                    Some(
                        serde_json::json!({"code":"route_unavailable","message":error.to_string()}),
                    ),
                );
                return;
            }
        };
        if let Err(error) = agent2ssh::route_binding::validate_routes(
            &config,
            std::slice::from_ref(&request.host),
            std::slice::from_ref(&expected),
        ) {
            append_rejected_exec_audit(
                &task.source,
                &request.host,
                &request.command,
                pf.risk,
                "route changed; no command dispatched",
                request.change_id.as_deref(),
            );
            task.finish(
                TaskState::Failed,
                None,
                Some(serde_json::json!({"code":"route_changed","message":error.to_string()})),
            );
            return;
        }
        Some(Arc::new(config))
    } else {
        None
    };
    let started = Instant::now();
    let result = match snapshot {
        Some(config) => {
            agent2ssh::core::exec_ssh_core_observed_with_snapshot(
                request,
                state.shutdown.clone(),
                task.clone(),
                config,
            )
            .await
        }
        None => exec_ssh_core_observed(request, state.shutdown.clone(), task.clone()).await,
    };
    EXEC_COUNT.fetch_add(1, Ordering::Relaxed);
    EXEC_TOTAL_DURATION_MS.fetch_add(started.elapsed().as_millis() as u64, Ordering::Relaxed);
    let unknown = result.as_ref().err().and_then(|error| {
        if let Some(failure) = error.downcast_ref::<ExecFailure>() {
            Some(failure.outcome_unknown)
        } else if error.is::<ExecTimedOut>() {
            Some(true)
        } else {
            ssh_shutdown_outcome(error).or_else(|| task.lock().dispatched.then_some(true))
        }
    });
    let evt = WebhookEvent {
        event: "exec_completed".into(),
        host: task.host.clone(),
        command: task.lock().command.clone(),
        approval_id: None,
        risk_level: None,
        exit_code: result.as_ref().ok().and_then(|result| result.exit_code),
        remote_outcome_unknown: unknown,
    };
    tokio::spawn(async move {
        let _ = fire_webhook(evt).await;
    });
    match result {
        Ok(result) => task.finish(
            if result.exit_code == Some(0) {
                TaskState::Succeeded
            } else {
                TaskState::Failed
            },
            Some(result),
            None,
        ),
        Err(error) => {
            let status = if let Some(failure) = error.downcast_ref::<ExecFailure>() {
                if failure.outcome_unknown {
                    TaskState::Unknown
                } else if failure.cancelled {
                    TaskState::Cancelled
                } else {
                    TaskState::Failed
                }
            } else if error.is::<ExecTimedOut>() {
                TaskState::TimedOut
            } else if ssh_shutdown_outcome(&error) == Some(true) || task.lock().dispatched {
                TaskState::Unknown
            } else if task.stop_requested() {
                TaskState::Cancelled
            } else {
                TaskState::Failed
            };
            let (_, Json(mut body)) = exec_err(StatusCode::BAD_REQUEST, error);
            if status == TaskState::Unknown && body.details.is_none() {
                body.code = Some("remote_outcome_unknown".into());
                body.details = Some(Box::new(serde_json::json!({
                    "dispatched": true, "outcome_unknown": true, "process_stopped": false,
                    "output_complete": false
                })));
            }
            task.finish(status, None, serde_json::to_value(body).ok());
        }
    }
}

pub(super) async fn list_tasks(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Json<Value> {
    list(&state.tasks, &auth)
}

pub(super) fn list(registry: &Registry, auth: &AuthContext) -> Json<Value> {
    let snapshot: Vec<_> = registry.lock().values().cloned().collect();
    let tasks: Vec<Value> = snapshot
        .iter()
        .filter(|task| task.visible(auth))
        .map(|task| task.metadata(&task.lock()))
        .collect();
    let mut tasks = tasks;
    tasks.sort_by(|a, b| b["created_at"].as_str().cmp(&a["created_at"].as_str()));
    Json(serde_json::json!({"tasks":tasks}))
}

pub(super) async fn task_status(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<Value>, HttpError> {
    status(&state.tasks, &auth, &id)
}

pub(super) fn status(
    registry: &Registry,
    auth: &AuthContext,
    id: &str,
) -> Result<Json<Value>, HttpError> {
    Ok(Json(registry.get(id, auth)?.snapshot()))
}

#[derive(Deserialize)]
pub(super) struct PollQuery {
    #[serde(default)]
    stdout_offset: u64,
    #[serde(default)]
    stderr_offset: u64,
    max_bytes: Option<usize>,
}
pub(super) async fn poll_task(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    Json(query): Json<PollQuery>,
) -> Result<Json<Value>, HttpError> {
    poll(&state.tasks, &auth, &id, query)
}

pub(super) fn poll(
    registry: &Registry,
    auth: &AuthContext,
    id: &str,
    query: PollQuery,
) -> Result<Json<Value>, HttpError> {
    let task = registry.get(id, auth)?;
    let inner = task.lock();
    let limit = query.max_bytes.unwrap_or(16 * 1024);
    if !(1..=PAGE_LIMIT).contains(&limit) {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "max_bytes must be 1–65536 per stream",
        ));
    }
    if query.stdout_offset > inner.stdout.total || query.stderr_offset > inner.stderr.total {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "output offset exceeds bytes produced",
        ));
    }
    let mut result = task.metadata(&inner);
    result["stdout"] = inner.stdout.page(query.stdout_offset, limit);
    result["stderr"] = inner.stderr.page(query.stderr_offset, limit);
    Ok(Json(result))
}

pub(super) async fn task_result(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<Value>, HttpError> {
    result(&state.tasks, &auth, &id)
}

pub(super) fn result(
    registry: &Registry,
    auth: &AuthContext,
    id: &str,
) -> Result<Json<Value>, HttpError> {
    let task = registry.get(id, auth)?;
    let result = task.result_payload(&task.lock())?;
    Ok(Json(result))
}

pub(super) async fn stop_task(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Result<Json<Value>, HttpError> {
    stop(&state.tasks, &auth, &id).await
}

pub(super) async fn stop(
    registry: &Registry,
    auth: &AuthContext,
    id: &str,
) -> Result<Json<Value>, HttpError> {
    let task = registry.get(id, auth)?;
    task.stop().await;
    let status = task.metadata(&task.lock());
    Ok(Json(status))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn batch_lookup_is_read_only_and_survives_restart_with_unknown_results() {
        let dir = tempfile::tempdir().unwrap();
        let auth = AuthContext {
            scope: None,
            principal: [7; 32],
        };
        let request: ExecRequest = serde_json::from_value(
            serde_json::json!({"host":"one","command":"true","source":"native"}),
        )
        .unwrap();
        let registry = Registry::persistent(dir.path());
        let key = super::super::batch_child_request_id("batch-1", "one");
        let (task, _) = registry
            .insert(&auth, &request, Some(key), None, Some("batch-1".into()))
            .unwrap();
        let targets = vec!["one".to_string(), "two".to_string()];
        let rows = registry
            .inspect_batch(&auth, "native", "batch-1", &targets)
            .unwrap();
        assert_eq!(rows[0]["task"]["batch_request_id"], "batch-1");
        assert_eq!(rows[1]["state"], "reservation_unavailable");
        let other = AuthContext {
            scope: None,
            principal: [8; 32],
        };
        let hidden = registry
            .inspect_batch(&other, "native", "batch-1", &targets)
            .unwrap();
        assert_eq!(hidden[0]["state"], "reservation_unavailable");
        let reopened = Registry::persistent(dir.path());
        let rows = reopened
            .inspect_batch(&auth, "native", "batch-1", &targets)
            .unwrap();
        assert_eq!(rows[0]["state"], "result_unavailable");
        assert_eq!(rows[0]["task_id"], task.id);
        assert_eq!(rows[0]["outcome_unknown"], true);
        assert!(
            reopened.lock().is_empty(),
            "lookup must not dispatch or create a task"
        );
    }
    #[test]
    fn request_id_binds_expected_route() {
        let registry = Registry::new();
        let auth = AuthContext {
            scope: None,
            principal: [3; 32],
        };
        let request: ExecRequest =
            serde_json::from_value(serde_json::json!({"host":"fixture","command":"true"})).unwrap();
        let route: agent2ssh::route_binding::ExpectedRoute = serde_json::from_value(serde_json::json!({
            "profiles":[{"name":"fixture","host":"one","user":null,"port":22,"key_path":null,"jump_host":null,"proxy_id":null}], "proxies":[]
        })).unwrap();
        let (_, created) = registry
            .insert(&auth, &request, Some("bound".into()), Some(&route), None)
            .unwrap();
        assert!(created);
        let (_, created) = registry
            .insert(&auth, &request, Some("bound".into()), Some(&route), None)
            .unwrap();
        assert!(!created);
        let mut changed = route;
        changed.profiles[0].host = "two".into();
        let error = registry
            .insert(&auth, &request, Some("bound".into()), Some(&changed), None)
            .err()
            .unwrap();
        assert_eq!(error.1.code.as_deref(), Some("task_request_conflict"));
    }
    #[test]
    fn terminal_tasks_expire_without_becoming_restartable() {
        let registry = Registry::new();
        let auth = AuthContext {
            scope: None,
            principal: [1; 32],
        };
        let request: ExecRequest = serde_json::from_value(
            serde_json::json!({"host":"fixture","command":"echo done","source":"fixture"}),
        )
        .unwrap();
        let (task, _) = registry
            .insert(&auth, &request, Some("receipt".into()), None, None)
            .unwrap();
        task.finish(TaskState::Succeeded, None, None);
        task.lock().finished_at = Some(Instant::now() - RETENTION);
        let error = match registry.get(&task.id, &auth) {
            Ok(_) => panic!("expired task remained visible"),
            Err(error) => error,
        };
        assert_eq!(error.0, StatusCode::NOT_FOUND);
        assert_eq!(error.1.code.as_deref(), Some("task_expired_or_unknown"));
        let Err(error) = registry.insert(&auth, &request, Some("receipt".into()), None, None)
        else {
            panic!("expired request was executed again");
        };
        assert_eq!(error.0, StatusCode::CONFLICT);
        assert_eq!(error.1.code.as_deref(), Some("task_expired_or_unknown"));
    }

    #[test]
    fn receipts_survive_restart_and_keep_live_tasks_reserved() {
        let temp = tempfile::tempdir().unwrap();
        let auth = AuthContext {
            scope: None,
            principal: [1; 32],
        };
        let request: ExecRequest = serde_json::from_value(
            serde_json::json!({"host":"fixture","command":"echo done","source":"fixture"}),
        )
        .unwrap();
        let registry = Registry::persistent(temp.path());
        let (task, _) = registry
            .insert(&auth, &request, Some("receipt".into()), None, None)
            .unwrap();
        registry.receipts.lock().unwrap().as_mut().unwrap()[0].created_at -=
            chrono::Duration::hours(RECEIPT_HOURS + 1);
        let (duplicate, created) = registry
            .insert(&auth, &request, Some("receipt".into()), None, None)
            .unwrap();
        assert!(!created);
        assert_eq!(duplicate.id, task.id);
        let restarted = Registry::persistent(temp.path());
        let Err(error) = restarted.insert(&auth, &request, Some("receipt".into()), None, None)
        else {
            panic!("restarted daemon replayed request");
        };
        assert_eq!(error.1.code.as_deref(), Some("task_daemon_restarted"));
        let mut changed = request.clone();
        changed.command = "echo changed".into();
        let Err(error) = restarted.insert(&auth, &changed, Some("receipt".into()), None, None)
        else {
            panic!("request_id accepted a different command");
        };
        assert_eq!(error.1.code.as_deref(), Some("task_request_conflict"));
        std::fs::write(temp.path().join("task_receipts.json"), "broken").unwrap();
        let corrupt = Registry::persistent(temp.path());
        let Err(error) = corrupt.insert(&auth, &request, Some("receipt".into()), None, None) else {
            panic!("corrupt receipt store allowed an ambiguous keyed request");
        };
        assert_eq!(error.1.code.as_deref(), Some("task_receipt_unavailable"));
    }

    #[test]
    fn pages_preserve_byte_offsets_and_report_eviction() {
        let mut stream = Stream::default();
        stream.push(&vec![b'a'; STREAM_LIMIT]);
        stream.push(b"\xe4\xb8\xad");
        let page = stream.page(0, 2);
        assert_eq!(page["offset"], 3);
        assert_eq!(page["gap"], true);
        let tail = stream.page(STREAM_LIMIT as u64, 3);
        assert_eq!(tail["text"], "中");
        assert_eq!(tail["has_more"], false);
    }
}
