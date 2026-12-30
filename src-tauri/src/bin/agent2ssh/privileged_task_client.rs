//! Shared CLI/MCP transport for daemon-owned SSH tasks and managed submission.
use agent2ssh::privilege_contract::{
    require_method_support, OutputModeV1, PrivilegeErrorCodeV1 as Code, PrivilegeMethodV1,
    PrivilegeTaskViewV1, PrivilegedTaskRequestV1, TaskPhaseV1, TaskStatusV1, PRIVILEGED_TASK_PATH,
};
use reqwest::{Method, StatusCode, Url};
use serde_json::{json, Map, Value};
use std::time::Duration;

const REQUEST_TIMEOUT: Duration = Duration::from_secs(5);
const SYNC_WAIT: Duration = Duration::from_secs(2);
const POLL_INTERVAL: Duration = Duration::from_millis(200);
const UNKNOWN_HINT: &str =
    "Query the original task or look up its request ID. Do not submit the operation again.";

#[derive(Debug)]
pub(crate) struct TaskError {
    pub code: &'static str,
    pub message: &'static str,
    pub hint: &'static str,
    pub details: Map<String, Value>,
}

impl std::fmt::Display for TaskError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "[{}] {} {}", self.code, self.message, self.hint)
    }
}

impl std::error::Error for TaskError {}

impl TaskError {
    pub fn invalid(message: &'static str) -> Self {
        Self {
            code: "invalid_arguments",
            message,
            hint: "Check the managed task arguments.",
            details: Map::new(),
        }
    }

    pub fn unsupported_local_only() -> Self {
        Self {
            message: "Managed SSH tasks require the local executing daemon.",
            ..Self::from_code(Code::UnsupportedOperation)
        }
    }

    fn from_code(code: Code) -> Self {
        let (code, message) = match code {
            Code::ApprovalRejected => ("approval_rejected", "The managed operation was rejected."),
            Code::ApprovalExpired => ("approval_expired", "The approval window expired."),
            Code::PolicyDenied => ("policy_denied", "The daemon denied the managed operation."),
            Code::GatePaused => ("gate_paused", "The execution gate is paused."),
            Code::RateLimited => ("rate_limited", "An execution limit refused the operation."),
            Code::CommandBlocked => ("command_blocked", "The managed operation was blocked."),
            Code::SshAuthFailed => ("ssh_auth_failed", "SSH login failed."),
            Code::AuthExpired => ("auth_expired", "The desktop verification window expired."),
            Code::AuthenticationFailed => ("authentication_failed", "Managed verification failed."),
            Code::OperationCancelled => (
                "operation_cancelled",
                "The managed operation was cancelled.",
            ),
            Code::PlanChanged => ("plan_changed", "The approved operation plan changed."),
            Code::UnsupportedOperation => (
                "unsupported_operation",
                "The requested method, host, command or output mode is unsupported.",
            ),
            Code::DaemonUnavailable => (
                "daemon_unavailable",
                "The local executing daemon is unavailable.",
            ),
            Code::PrivilegeVersionUnsupported => (
                "privilege_version_unsupported",
                "The local daemon lacks exec.privilege.v1.",
            ),
            Code::RequestIdConflict => (
                "request_id_conflict",
                "The request ID is bound to another operation.",
            ),
            Code::ExecTimeout => (
                "exec_timeout",
                "The managed operation reached its deadline.",
            ),
            Code::RemoteOutcomeUnknown => (
                "remote_outcome_unknown",
                "The remote outcome could not be determined.",
            ),
        };
        let hint = match code {
            "daemon_unavailable" => "Check that the configured local daemon is running.",
            "privilege_version_unsupported" | "unsupported_operation" => {
                "Check the local daemon's managed task and method support."
            }
            _ => UNKNOWN_HINT,
        };
        Self {
            code,
            message,
            hint,
            details: Map::new(),
        }
    }

    fn with_id(mut self, field: &str, id: &str) -> Self {
        self.details.insert(field.into(), json!(id));
        self
    }

    fn unknown() -> Self {
        let mut error = Self::from_code(Code::RemoteOutcomeUnknown);
        error.details.insert("outcome_unknown".into(), json!(true));
        error
    }

    pub fn unknown_task(id: &str) -> Self {
        Self::unknown().with_id("task_id", id)
    }

    fn from_http(status: StatusCode, body: &Value) -> Self {
        let code = serde_json::from_value::<Code>(body["code"].clone()).ok();
        let mut error = match (code, status) {
            (Some(Code::RemoteOutcomeUnknown), _) => Self::unknown(),
            (Some(code), _) => Self::from_code(code),
            (_, StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN) => {
                Self::from_code(Code::PolicyDenied)
            }
            _ => Self::unknown(),
        };
        error.details.extend(error_details(body));
        error
    }

    fn from_task_http(status: StatusCode, body: &Value) -> Self {
        // Task-ID operations also serve ordinary tasks. Preserve the daemon's
        // lifecycle reason without treating it as proof of a remote outcome.
        let (code, message) = match (status, body["code"].as_str()) {
            (StatusCode::NOT_FOUND, Some("task_daemon_restarted")) => (
                "task_daemon_restarted",
                "The task belongs to another daemon instance.",
            ),
            (StatusCode::NOT_FOUND, Some("task_expired_or_unknown")) => (
                "task_expired_or_unknown",
                "The task is expired, unknown or unavailable to this token.",
            ),
            _ => return Self::from_http(status, body),
        };
        Self {
            code,
            message,
            hint: "The remote outcome may be unknown. Inspect the target and audit before retrying. Do not resubmit automatically.",
            ..Self::unknown()
        }
    }
}

pub(crate) fn valid_request_id(id: &str) -> bool {
    !id.trim().is_empty() && id.len() <= 128 && !id.chars().any(char::is_control)
}

pub(crate) struct TaskClient {
    client: reqwest::Client,
    base: Url,
    token: String,
}

impl TaskClient {
    pub fn local() -> Result<Self, TaskError> {
        let unavailable = || TaskError::from_code(Code::DaemonUnavailable);
        let (url, token) = agent2ssh::remote::get_daemon("localhost").map_err(|_| unavailable())?;
        let token = token.ok_or_else(unavailable)?;
        if !agent2ssh::remote::is_loopback_addr(&agent2ssh::remote::local_daemon_connect_addr()) {
            return Err(TaskError::unsupported_local_only());
        }
        let base = Url::parse(&url).map_err(|_| unavailable())?;
        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .timeout(REQUEST_TIMEOUT)
            .build()
            .map_err(|_| unavailable())?;
        Ok(Self {
            client,
            base,
            token,
        })
    }

    fn request(&self, method: Method, segments: &[&str]) -> reqwest::RequestBuilder {
        let mut url = self.base.clone();
        url.path_segments_mut()
            .expect("local daemon URL is an HTTP base")
            .pop_if_empty()
            .extend(segments);
        let mut request = self.client.request(method, url).bearer_auth(&self.token);
        if let Some(trace_id) = agent2ssh::current_trace_id() {
            request = request.header("x-agent2ssh-trace-id", trace_id);
        }
        request
    }

    async fn require_method(&self, method: PrivilegeMethodV1) -> Result<(), TaskError> {
        let unavailable = || TaskError::from_code(Code::DaemonUnavailable);
        let health = self
            .request(Method::GET, &["health"])
            .send()
            .await
            .map_err(|_| unavailable())?
            .error_for_status()
            .map_err(|_| unavailable())?
            .json::<Value>()
            .await
            .map_err(|_| unavailable())?;
        let caps = health["capabilities"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(str::to_owned)
            .collect::<Vec<_>>();
        let methods = health["privilege_methods"].as_array().map(|methods| {
            methods
                .iter()
                .filter_map(|value| serde_json::from_value(value.clone()).ok())
                .collect::<Vec<_>>()
        });
        require_method_support(Some(&caps), methods.as_deref(), method)
            .map_err(TaskError::from_code)
    }

    pub async fn submit(
        &self,
        body: &PrivilegedTaskRequestV1,
        wait: bool,
    ) -> Result<ManagedTask, TaskError> {
        if !valid_request_id(&body.request_id) {
            return Err(TaskError::invalid(
                "request_id must be 1–128 bytes without control characters.",
            ));
        }
        if body.host.trim().is_empty() || body.command.trim().is_empty() {
            return Err(TaskError::invalid(
                "A host and business command are required.",
            ));
        }
        if agent2ssh::types::is_local_host(&body.host) {
            return Err(TaskError {
                message: "This operation requires a configured SSH host.",
                ..TaskError::from_code(Code::UnsupportedOperation)
            });
        }
        self.require_method(body.method).await?;
        // Only the dedicated endpoint receives the v1 body. A lost response
        // leaves one submission attempt, with the request ID for read-only recovery.
        let segments = PRIVILEGED_TASK_PATH
            .trim_start_matches('/')
            .split('/')
            .collect::<Vec<_>>();
        let response = self
            .request(Method::POST, &segments)
            .json(body)
            .send()
            .await
            .map_err(|error| {
                if error.is_connect() {
                    TaskError::from_code(Code::DaemonUnavailable)
                } else {
                    TaskError::unknown()
                }
            });
        let value = match response {
            Ok(response) => Self::read(response, TaskError::from_http).await,
            Err(error) => Err(error),
        }
        .map_err(|error| error.with_id("request_id", &body.request_id))?;
        let task = ManagedTask::parse(&value)
            .filter(|task| task.view.request_id == body.request_id)
            .ok_or_else(|| TaskError::unknown().with_id("request_id", &body.request_id))?;
        if wait {
            self.wait(task).await
        } else {
            Ok(task)
        }
    }

    async fn read(
        response: reqwest::Response,
        decode_error: fn(StatusCode, &Value) -> TaskError,
    ) -> Result<Value, TaskError> {
        let status = response.status();
        let body = response
            .json::<Value>()
            .await
            .map_err(|_| TaskError::unknown())?;
        if status.is_success() {
            Ok(body)
        } else {
            Err(decode_error(status, &body))
        }
    }

    async fn wait(&self, mut task: ManagedTask) -> Result<ManagedTask, TaskError> {
        let deadline = tokio::time::Instant::now() + SYNC_WAIT;
        let id = task.view.task_id.clone();
        let request_id = task.view.request_id.clone();
        loop {
            let result = tokio::time::timeout_at(
                deadline,
                self.task_response(&id, TaskRead::Result, TaskError::from_http),
            )
            .await;
            let value = match result {
                Ok(value) => value.map_err(|error| error.with_id("request_id", &request_id))?,
                Err(_) => return Ok(task),
            };
            task = ManagedTask::parse(&value)
                .filter(|task| task.view.request_id == request_id && task.view.task_id == id)
                .ok_or_else(|| {
                    TaskError::unknown()
                        .with_id("task_id", &id)
                        .with_id("request_id", &request_id)
                })?;
            if !task.in_progress() {
                return Ok(task);
            }
            tokio::time::sleep_until(deadline.min(tokio::time::Instant::now() + POLL_INTERVAL))
                .await;
            if tokio::time::Instant::now() >= deadline {
                return Ok(task);
            }
        }
    }

    pub async fn task(&self, id: &str, read: TaskRead) -> Result<Value, TaskError> {
        self.task_response(id, read, TaskError::from_task_http)
            .await
    }

    async fn task_response(
        &self,
        id: &str,
        read: TaskRead,
        decode_error: fn(StatusCode, &Value) -> TaskError,
    ) -> Result<Value, TaskError> {
        if id.is_empty() || matches!(id, "." | "..") || id.chars().any(char::is_control) {
            return Err(TaskError::invalid("A valid task ID is required."));
        }
        let request = match read {
            TaskRead::Status => self.request(Method::GET, &["tasks", id]),
            TaskRead::Result => self.request(Method::GET, &["tasks", id, "result"]),
            TaskRead::Stop => self.request(Method::POST, &["tasks", id, "stop"]),
            TaskRead::Poll { stdout_offset, stderr_offset, max_bytes } => {
                self.request(Method::POST, &["tasks", id, "output"])
                    .json(&json!({"stdout_offset":stdout_offset,"stderr_offset":stderr_offset,"max_bytes":max_bytes}))
            }
        };
        let response = request.send().await.map_err(|error| {
            if error.is_connect() && !matches!(read, TaskRead::Stop) {
                TaskError::from_code(Code::DaemonUnavailable)
            } else {
                TaskError::unknown()
            }
            .with_id("task_id", id)
        })?;
        let value = Self::read(response, decode_error)
            .await
            .map_err(|error| error.with_id("task_id", id))?;
        if value["task_id"].as_str() != Some(id) {
            return Err(TaskError::unknown().with_id("task_id", id));
        }
        Ok(value)
    }

    pub async fn list(&self, request_id: Option<&str>) -> Result<Value, TaskError> {
        let mut request = self.request(Method::GET, &["tasks"]);
        if let Some(id) = request_id {
            request = request.query(&[("request_id", id)]);
        }
        let response = request
            .send()
            .await
            .map_err(|_| TaskError::from_code(Code::DaemonUnavailable))?;
        Self::read(response, TaskError::from_http).await
    }

    /// Read-only recovery after a lost acknowledgement. The server must
    /// scope this query to the authenticated principal and trusted source.
    /// The caller supplies its fixed transport label for response validation.
    pub async fn lookup(id: &str, expected_source: &'static str) -> Result<ManagedTask, TaskError> {
        if !valid_request_id(id) {
            return Err(TaskError::invalid(
                "request_id must be 1–128 bytes without control characters.",
            ));
        }
        let unknown = || TaskError::unknown().with_id("request_id", id);
        let client = Self::local().map_err(|_| unknown())?;
        let value = client.list(Some(id)).await.map_err(|_| unknown())?;
        if value["request_id"].as_str() != Some(id) {
            return Err(unknown());
        }
        let rows = value["tasks"].as_array().ok_or_else(unknown)?;
        let [row] = rows.as_slice() else {
            return Err(unknown());
        };
        ManagedTask::parse(row)
            .filter(|task| {
                task.view.request_id == id
                    && (row["source"].as_str() == Some(expected_source)
                        || (value["managed_source"] == "daemon" && row["source"] == "daemon"))
            })
            .ok_or_else(unknown)
    }
}

#[derive(Clone, Copy)]
pub(crate) enum TaskRead {
    Status,
    Result,
    Stop,
    Poll {
        stdout_offset: u64,
        stderr_offset: u64,
        max_bytes: u64,
    },
}

pub(crate) struct ManagedTask {
    pub view: PrivilegeTaskViewV1,
    payload: Value,
}

impl ManagedTask {
    pub fn is_managed(value: &Value) -> bool {
        value.get("command_started").is_some()
    }

    pub fn parse(value: &Value) -> Option<Self> {
        if !Self::is_managed(value) {
            return None;
        }
        let mut projection = select(
            value,
            &[
                "task_id",
                "request_id",
                "status",
                "phase",
                "approval",
                "dispatched",
                "command_started",
                "outcome_unknown",
                "waiting_user_until",
                "output_mode",
            ],
        );
        let result = value["result"]
            .is_object()
            .then(|| json!({"exit_code": value["result"]["exit_code"]}));
        let error_code = value["error"]["code"].as_str();
        projection["result"] = json!(result);
        projection["error_code"] = json!(error_code);
        let view: PrivilegeTaskViewV1 = serde_json::from_value(projection.clone()).ok()?;
        if view.task_id.is_empty() || !valid_request_id(&view.request_id) {
            return None;
        }
        let mut payload = projection;
        payload.as_object_mut()?.remove("error_code");
        let combined = view.output_mode == Some(OutputModeV1::Combined);
        if let Some(result) = view.result {
            payload["result"] = select(
                &value["result"],
                &[
                    "stdout",
                    "stderr",
                    "duration_ms",
                    "risk_level",
                    "truncated",
                    "dropped_bytes",
                ],
            );
            payload["result"]["exit_code"] = json!(result.exit_code);
            if combined {
                payload["result"]["stderr"] = json!("");
            }
        }
        if let Some(code) = view.error_code {
            let error = TaskError::from_code(code);
            payload["error"] = json!({"code":error.code,"message":error.message,"details":error_details(&value["error"])});
        }
        for key in ["created", "stdout_bytes", "stderr_bytes"] {
            if let Some(field) = value
                .get(key)
                .filter(|field| field.is_boolean() || field.is_u64())
            {
                payload[key] = field.clone();
            }
        }
        for key in ["stdout", "stderr"] {
            if value[key].is_object() {
                if combined && key == "stderr" {
                    payload[key] = json!({"requested_offset":0,"offset":0,"next_offset":0,"retained_from":0,
                        "total_bytes":0,"gap":false,"truncated":false,"has_more":false,"content_base64":"","text":""});
                    continue;
                }
                payload[key] = select(
                    &value[key],
                    &[
                        "requested_offset",
                        "offset",
                        "next_offset",
                        "retained_from",
                        "total_bytes",
                        "gap",
                        "truncated",
                        "has_more",
                        "content_base64",
                        "text",
                    ],
                );
            }
        }
        let in_progress = matches!(
            view.status,
            TaskStatusV1::Queued
                | TaskStatusV1::WaitingApproval
                | TaskStatusV1::Running
                | TaskStatusV1::Cancelling
        );
        payload["in_progress"] = json!(in_progress);
        payload["finished"] = json!(!in_progress);
        if let Some(action) = next_action(&view) {
            payload["next_action"] = json!(action);
        }
        Some(Self { view, payload })
    }

    pub fn in_progress(&self) -> bool {
        self.payload["in_progress"] == true
    }

    pub fn into_payload(self) -> Value {
        self.payload
    }

    pub fn failure(&self) -> Option<TaskError> {
        if self.in_progress() {
            return None;
        }
        let code = match (self.view.error_code, self.view.status, self.view.result) {
            (Some(code), _, _) => code,
            (None, TaskStatusV1::Succeeded | TaskStatusV1::Failed, Some(_))
                if !self.view.outcome_unknown =>
            {
                return None
            }
            (None, _, _) => Code::RemoteOutcomeUnknown,
        };
        let mut error = TaskError::from_code(code);
        error.details.extend(
            self.payload["error"]["details"]
                .as_object()
                .cloned()
                .unwrap_or_default(),
        );
        error.details.extend(
            select(
                &self.payload,
                &[
                    "task_id",
                    "request_id",
                    "status",
                    "phase",
                    "approval",
                    "dispatched",
                    "command_started",
                    "outcome_unknown",
                    "waiting_user_until",
                    "output_mode",
                ],
            )
            .as_object()
            .cloned()
            .unwrap_or_default(),
        );
        if code == Code::RemoteOutcomeUnknown {
            error.details.insert("outcome_unknown".into(), json!(true));
        }
        Some(error)
    }
}

fn select(value: &Value, keys: &[&str]) -> Value {
    Value::Object(
        keys.iter()
            .filter_map(|key| {
                value
                    .get(*key)
                    .filter(|field| !field.is_object() && !field.is_array())
                    .map(|field| ((*key).to_owned(), field.clone()))
            })
            .collect(),
    )
}

fn error_details(value: &Value) -> Map<String, Value> {
    let value = &value["details"];
    let mut details = Map::new();
    for key in ["current", "limit", "retry_after_secs"] {
        if value[key].is_u64()
            || (key == "retry_after_secs" && value.get(key) == Some(&Value::Null))
        {
            details.insert(key.into(), value[key].clone());
        }
    }
    match value["class"].as_str() {
        Some("exec" | "sftp_read" | "sftp_write") => {
            details.insert("class".into(), value["class"].clone());
        }
        _ => {}
    }
    if let Some(scope) = value["scope"].as_str().filter(|scope| {
        // These labels are produced by the limiter, never by remote output.
        matches!(*scope, "global" | "global rate")
            || ["source:", "host:", "tag:"]
                .iter()
                .any(|prefix| scope.starts_with(prefix))
    }) {
        details.insert("scope".into(), json!(scope));
    }
    details
}

fn next_action(view: &PrivilegeTaskViewV1) -> Option<&'static str> {
    if view.outcome_unknown || view.status == TaskStatusV1::Unknown {
        return Some(UNKNOWN_HINT);
    }
    if view.status == TaskStatusV1::WaitingApproval {
        return Some("Review this task in the Agent2SSH desktop app, then query the same task.");
    }
    if view.phase == Some(TaskPhaseV1::WaitingUser) {
        return Some(
            "Complete verification in the Agent2SSH desktop app, then query the same task.",
        );
    }
    None
}
