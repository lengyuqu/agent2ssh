//! Local task routes share the task registry primitives, approval path and
//! audit lifecycle with SSH tasks. Their receipts and process adapter are local.
use super::*;
use agent2ssh::embedded_ssh::ExecObserver;
use agent2ssh::local_exec::{
    resolve_local_task_launch, LocalTaskInterruption, LocalTaskLaunch, LocalTaskStop,
};
use exec_tasks::{PollQuery, Task, TaskState, STREAM_LIMIT};
use serde_json::{json, Value};

type Response = Result<Json<Value>, (StatusCode, Json<ErrorBody>)>;

#[derive(Deserialize)]
pub(super) struct StartBody {
    #[serde(flatten)]
    request: ExecRequest,
    #[serde(flatten)]
    launch: LocalLaunchContext,
    request_id: String,
    container_target: Option<Value>,
}

fn validate_request_id(id: &str) -> Result<(), (StatusCode, Json<ErrorBody>)> {
    if id.trim().is_empty() || id.len() > 128 {
        Err(err(
            StatusCode::BAD_REQUEST,
            "request_id must be 1–128 bytes",
        ))
    } else {
        Ok(())
    }
}

pub(super) async fn start(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<StartBody>,
) -> Response {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    let mut request = body.request;
    if !is_local_host(&request.host) || body.container_target.is_some() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "local tasks require a local shell environment",
        ));
    }
    validate_request_id(&body.request_id)?;
    ensure_command_length(&request.command)?;
    request.source = Some(source_or_env_for_request(request.source, "daemon")?);
    check_daemon_scope(
        &auth.scope,
        &request.host,
        &host_tags(&request.host),
        &request.command,
    )
    .map_err(|error| err(StatusCode::FORBIDDEN, error))?;
    request.timeout_secs = Some(request.timeout_secs.unwrap_or(60));
    request.max_output_bytes = Some(
        request
            .max_output_bytes
            .unwrap_or(STREAM_LIMIT)
            .min(STREAM_LIMIT),
    );

    // Keep reservation and worker launch in an owned future. Dropping the HTTP
    // response or MCP connection must leave neither a replay nor a queued orphan.
    let drain = state.drain_registry.register().await;
    tokio::spawn(async move {
        let registry = state.local_tasks.clone();
        let worker_auth = auth.clone();
        let reservation =
            tokio::task::spawn_blocking(move || {
                let launch = resolve_local_task_launch(&request.host, body.launch.clone())
                    .map_err(|error| match error.downcast_ref::<LocalProgramError>() {
                        Some(error) => local_program_error(error),
                        None => err(StatusCode::BAD_REQUEST, error),
                    })?;
                let fingerprint =
                    work_receipts::fingerprint(&(&request, &body.launch, launch.fingerprint()))?;
                let (task, created) = registry.reserve(
                    &worker_auth,
                    &request,
                    Some(body.request_id),
                    fingerprint,
                    None,
                )?;
                Ok::<_, (StatusCode, Json<ErrorBody>)>((task, created, request, launch))
            })
            .await
            .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))
            .and_then(|result| result);
        let (task, created, request, launch) = match reservation {
            Ok(reserved) => reserved,
            Err(error) => {
                drain.unregister().await;
                return Err(error);
            }
        };
        let mut response = task.snapshot();
        response["created"] = json!(created);
        if created {
            tokio::spawn(async move {
                agent2ssh::store::with_exec_task_audit(
                    task.id.clone(),
                    run_task(state, auth, task, request, launch),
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
    .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
}

async fn run_task(
    state: AppState,
    auth: AuthContext,
    task: Arc<Task>,
    mut request: ExecRequest,
    launch: LocalTaskLaunch,
) {
    let cancelled = || task.stop_requested() || state.shutdown.is_cancelled_now();
    if cancelled() {
        append_rejected_exec_audit(
            &task.source,
            &request.host,
            &request.command,
            effective_command_risk(&request.command).await,
            "local task cancelled before authorization",
            request.change_id.as_deref(),
        );
        task.finish(TaskState::Cancelled, None, None);
        return;
    }
    let preflight = preflight_guarded_request_inner(
        &state,
        ExecutionClass::Exec,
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
            let terminal = if cancelled() {
                TaskState::Cancelled
            } else if status.is_server_error() && status != StatusCode::SERVICE_UNAVAILABLE {
                TaskState::Failed
            } else {
                TaskState::Rejected
            };
            task.finish(terminal, None, serde_json::to_value(body).ok());
            return;
        }
    };
    if let Some(rewritten) = pf.command {
        request.command = rewritten;
    }
    task.set_authorized_command(&request.command);
    if pf.approved && pf.risk == RiskLevel::High {
        request.force = true;
    }
    let host = request.host.clone();
    let command = request.command.clone();
    let started = Instant::now();
    let result = agent2ssh::core::exec_local_core_observed(
        request,
        launch,
        state.shutdown.clone(),
        task.clone(),
    )
    .await;
    EXEC_COUNT.fetch_add(1, Ordering::Relaxed);
    EXEC_TOTAL_DURATION_MS.fetch_add(started.elapsed().as_millis() as u64, Ordering::Relaxed);
    let evt = WebhookEvent {
        event: "exec_completed".into(),
        host,
        command,
        approval_id: None,
        risk_level: None,
        exit_code: result
            .as_ref()
            .ok()
            .and_then(|outcome| outcome.result.exit_code),
        remote_outcome_unknown: None,
    };
    tokio::spawn(async move {
        let _ = fire_webhook(evt).await;
    });
    match result {
        Ok(outcome) => {
            let status = if outcome.result.exit_code == Some(0) {
                TaskState::Succeeded
            } else {
                TaskState::Failed
            };
            task.finish(status, Some(outcome.result), None);
        }
        Err(error) => {
            let mut status = if task.snapshot()["dispatched"] == true {
                TaskState::Unknown
            } else {
                TaskState::Failed
            };
            let mut body = ErrorBody::coded("local_task_failed", &error);
            if let Some(stop) = error.downcast_ref::<LocalTaskInterruption>() {
                let code;
                (status, code) = match stop.reason {
                    LocalTaskStop::Cancelled => (TaskState::Cancelled, "local_task_cancelled"),
                    LocalTaskStop::TimedOut => (TaskState::TimedOut, "local_task_timed_out"),
                    LocalTaskStop::Unknown => (TaskState::Unknown, "local_task_outcome_unknown"),
                    LocalTaskStop::StartFailed => (TaskState::Failed, "local_task_start_failed"),
                };
                body.code = Some(code.into());
                body.details = Some(Box::new(json!({
                    "dispatched":stop.dispatched, "process_stopped":stop.process_stopped,
                    "output_complete":stop.output_complete, "outcome_unknown":status == TaskState::Unknown,
                })));
            } else if status == TaskState::Unknown {
                body.code = Some("local_task_outcome_unknown".into());
                body.details = Some(Box::new(json!({
                    "dispatched":true, "process_stopped":false, "output_complete":false, "outcome_unknown":true,
                })));
            }
            task.finish(status, None, serde_json::to_value(body).ok());
        }
    }
}

#[derive(Deserialize)]
pub(super) struct LookupQuery {
    request_id: String,
    source: Option<String>,
}

pub(super) async fn lookup(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Query(query): Query<LookupQuery>,
) -> Response {
    validate_request_id(&query.request_id)?;
    let source = source_or_env_for_request(query.source, "daemon")?;
    state
        .local_tasks
        .lookup(&auth, &source, &query.request_id)
        .map(Json)
}

pub(super) async fn list(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
) -> Json<Value> {
    exec_tasks::list(&state.local_tasks, &auth)
}

pub(super) async fn status(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Response {
    exec_tasks::status(&state.local_tasks, &auth, &id)
}

pub(super) async fn output(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
    Json(query): Json<PollQuery>,
) -> Response {
    exec_tasks::poll(&state.local_tasks, &auth, &id, query)
}

pub(super) async fn result(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Response {
    exec_tasks::result(&state.local_tasks, &auth, &id)
}

pub(super) async fn stop(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<String>,
) -> Response {
    exec_tasks::stop(&state.local_tasks, &auth, &id).await
}
