use axum::{
    body::Bytes,
    extract::{ws, Extension, Path, Request, State, WebSocketUpgrade},
    http::{header, HeaderMap, Method, StatusCode, Uri},
    middleware::Next,
    response::{IntoResponse, Response},
    Json,
};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use std::time::Duration;
use tokio_tungstenite::{tungstenite as websocket, WebSocketStream};
use uuid::Uuid;

use agent2ssh::remote::{
    check_daemon_scope, check_version_compatibility, daemon_scope_allows_host,
    resolve_registered_daemon, resolve_token, DaemonScope,
};

use super::{err, require_admin, AppState, AuthContext, ErrorBody, APPROVAL_INSTANCE};

#[path = "remote_workflow/activity.rs"]
pub(super) mod activity;

#[path = "remote_workflow/advanced.rs"]
mod advanced;
pub(super) const APPROVAL_REWRITE_CAPABILITY: &str = "remote.workflow.approval_rewrite";
pub(super) const ADVANCED_CAPABILITY: &str = "remote.workflow.advanced";

#[path = "remote_workflow/non_file.rs"]
mod non_file;

#[path = "remote_workflow/management.rs"]
pub(super) mod management;

#[cfg(unix)]
#[path = "remote_workflow/container_pty.rs"]
pub(super) mod container_pty;
#[path = "remote_workflow/file_link.rs"]
pub(super) mod file_link;
#[path = "remote_workflow/service_management.rs"]
pub(super) mod service_management;
pub(super) const CONTAINER_HEADER: &str = "x-agent2ssh-container-target";

#[path = "remote_workflow/service_settings.rs"]
pub(super) mod service_settings;

pub(super) const INSTANCE_HEADER: &str = "x-agent2ssh-workflow-instance";
const HOST_HEADER: &str = "x-agent2ssh-workflow-host";
const SOURCE: &str = "native-remote";
pub(super) const FILE_LIMIT: usize = 16 * 1024 * 1024;
pub(super) const WIRE_LIMIT: usize = ((FILE_LIMIT + 2) / 3) * 4 + 64 * 1024;
type Failure = (StatusCode, Json<ErrorBody>);

#[derive(Deserialize)]
pub(super) struct Registration {
    alias: String,
    registry: String,
}

struct Target {
    url: reqwest::Url,
    token: String,
    scope: Option<DaemonScope>,
}

impl Registration {
    fn target(&self) -> Result<Target, Failure> {
        let remote = resolve_registered_daemon(&self.alias, &self.registry).map_err(|_| {
            coded(
                StatusCode::CONFLICT,
                "remote_registry_changed",
                "Remote service registration changed; select it again.",
            )
        })?;
        let url = reqwest::Url::parse(&remote.url)
            .ok()
            .filter(|url| {
                matches!(url.scheme(), "http" | "https")
                    && url.host().is_some()
                    && url.username().is_empty()
                    && url.password().is_none()
                    && url.query().is_none()
                    && url.fragment().is_none()
            })
            .ok_or_else(|| err(StatusCode::BAD_REQUEST, "Invalid remote service URL"))?;
        let token = resolve_token(&remote)
            .filter(|token| !token.trim().is_empty())
            .ok_or_else(|| {
                err(
                    StatusCode::UNAUTHORIZED,
                    "Remote service credential unavailable",
                )
            })?;
        Ok(Target {
            url,
            token,
            scope: remote.scope,
        })
    }

    fn still_selects(&self, target: &Target) -> Result<(), Failure> {
        let current = self.target()?;
        if current.url == target.url && current.token == target.token {
            return Ok(());
        }
        Err(coded(
            StatusCode::CONFLICT,
            "remote_registry_changed",
            "Remote service registration changed; select it again.",
        ))
    }
}

fn coded(status: StatusCode, code: &str, message: &str) -> Failure {
    (status, Json(ErrorBody::coded(code, message)))
}

fn binding_changed() -> Failure {
    coded(
        StatusCode::CONFLICT,
        "remote_instance_changed",
        "Remote service instance changed; select it again.",
    )
}

fn transport_failed() -> Failure {
    coded(
        StatusCode::BAD_GATEWAY,
        "remote_unavailable",
        "The selected remote service stopped responding.",
    )
}

fn client() -> Result<&'static reqwest::Client, Failure> {
    static CLIENT: std::sync::LazyLock<Result<reqwest::Client, reqwest::Error>> =
        std::sync::LazyLock::new(|| {
            reqwest::Client::builder()
                .redirect(reqwest::redirect::Policy::none())
                .retry(reqwest::retry::never())
                .connect_timeout(Duration::from_secs(4))
                .http1_only()
                .build()
        });
    CLIENT.as_ref().map_err(|_| transport_failed())
}

fn command_limited(scope: &Option<DaemonScope>) -> bool {
    scope.as_ref().is_some_and(|scope| {
        !scope.allowed_commands.is_empty() || !scope.denied_commands.is_empty()
    })
}

impl Target {
    /// Plain HTTP is only accepted for a literal loopback service. Do not
    /// resolve arbitrary host names to decide whether credentials may be sent.
    fn private_management_allowed(&self) -> bool {
        self.url.scheme() == "https"
            || self
                .url
                .host_str()
                .and_then(|host| {
                    host.trim_matches(['[', ']'])
                        .parse::<std::net::IpAddr>()
                        .ok()
                })
                .is_some_and(|ip| ip.is_loopback())
    }

    fn request(&self, method: Method, path: &str) -> Result<reqwest::RequestBuilder, Failure> {
        let endpoint = format!("{}{}", self.url.as_str().trim_end_matches('/'), path);
        Ok(client()?.request(method, endpoint).bearer_auth(&self.token))
    }

    fn bound_request(
        &self,
        method: Method,
        path: &str,
        instance: Uuid,
    ) -> Result<reqwest::RequestBuilder, Failure> {
        Ok(self
            .request(method, path)?
            .header(INSTANCE_HEADER, instance.to_string()))
    }

    async fn read(&self, path: &str, instance: Uuid) -> Result<Value, Failure> {
        let response = self
            .bound_request(Method::GET, path, instance)?
            .timeout(Duration::from_secs(6))
            .send()
            .await
            .map_err(|_| transport_failed())?;
        if response.status() == StatusCode::CONFLICT {
            return Err(binding_changed());
        }
        if !response.status().is_success() {
            return Err(err(response.status(), "Remote service read was refused"));
        }
        response.json().await.map_err(|_| transport_failed())
    }

    async fn hosts(&self, instance: Uuid) -> Result<Vec<Value>, Failure> {
        let value = self.read("/hosts", instance).await?;
        let rows = value.as_array().ok_or_else(transport_failed)?;
        Ok(rows
            .iter()
            .filter(|host| {
                host["name"].as_str().is_some_and(|name| {
                    !agent2ssh::types::is_local_host(name)
                        && self
                            .scope
                            .as_ref()
                            .is_none_or(|scope| daemon_scope_allows_host(scope, name, &tags(host)))
                })
            })
            .cloned()
            .collect())
    }
}

fn tags(profile: &Value) -> Vec<String> {
    profile["tags"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|tag| tag.as_str().map(str::to_owned))
        .collect()
}

fn select_host<'a>(hosts: &'a [Value], name: &str) -> Result<&'a Value, Failure> {
    hosts
        .iter()
        .find(|host| host["name"].as_str() == Some(name))
        .ok_or_else(|| {
            err(
                StatusCode::FORBIDDEN,
                "Host is unavailable in this remote service scope",
            )
        })
}

fn allow_command(
    target: &Target,
    hosts: &[Value],
    host: &str,
    command: &str,
) -> Result<(), Failure> {
    let profile = select_host(hosts, host)?;
    check_daemon_scope(&target.scope, host, &tags(profile), command)
        .map_err(|message| err(StatusCode::FORBIDDEN, message))
}

fn instruction_field<'a>(body: &'a Value, field: &str) -> Result<&'a str, Failure> {
    body[field]
        .as_str()
        .ok_or_else(|| err(StatusCode::BAD_REQUEST, format!("Missing {field}")))
}

pub(super) async fn access(
    Extension(auth): Extension<AuthContext>,
) -> Result<Json<Value>, Failure> {
    let config = agent2ssh::store::load_config().map_err(|_| {
        err(
            StatusCode::CONFLICT,
            "Remote SSH configuration is unavailable",
        )
    })?;
    let routes = config
        .hosts
        .iter()
        .filter(|host| {
            auth.scope
                .as_ref()
                .is_none_or(|scope| daemon_scope_allows_host(scope, &host.name, &host.tags))
        })
        .filter_map(|host| {
            let route = agent2ssh::route_binding::route_from_config(&config, &host.name).ok()?;
            Some(json!({"host":host.name,"profiles":route.profiles,"proxies":route.proxies}))
        })
        .collect::<Vec<_>>();
    Ok(Json(json!({
        "container_terminal": cfg!(unix) && auth.scope.is_none(),
        "terminal": !command_limited(&auth.scope),
        "files": auth.scope.is_none(),
        "routes": routes,
        "non_file": auth.scope.is_none(),
        "management": auth.scope.is_none(),
        "private_management":auth.scope.is_none(),
        "service_management": auth.scope.is_none(),
        "service_settings": auth.scope.is_none(),
        "webdav_dataset_v2": auth.scope.is_none(),
        "extended_settings": auth.scope.is_none(),
        "managed_exchange_tree": auth.scope.is_none(),
        "managed_batch_preview": auth.scope.is_none(),
        "advanced": auth.scope.is_none(),
    })))
}

pub(super) async fn bind(
    Extension(auth): Extension<AuthContext>,
    Json(registration): Json<Registration>,
) -> Result<Json<Value>, Failure> {
    require_admin(&auth)?;
    let target = registration.target()?;
    let health = target
        .request(Method::GET, "/health")?
        .timeout(Duration::from_secs(6))
        .send()
        .await
        .map_err(|_| transport_failed())?
        .error_for_status()
        .map_err(|_| transport_failed())?
        .json::<Value>()
        .await
        .map_err(|_| transport_failed())?;
    let version = health["version"].as_str();
    let instance = health["instance_id"]
        .as_str()
        .and_then(|id| Uuid::parse_str(id).ok())
        .filter(|id| id != &*APPROVAL_INSTANCE)
        .filter(|_| {
            health["ok"].as_bool() == Some(true)
                && version.is_some()
                && check_version_compatibility(version).compatible
                && has_capability(&health, "remote.workflow")
        })
        .ok_or_else(|| {
            coded(
                StatusCode::PRECONDITION_FAILED,
                "remote_workflow_unsupported",
                "This remote daemon cannot bind desktop workflow requests to its instance.",
            )
        })?;
    let hosts = target.hosts(instance).await?;
    let mut permissions = target.read("/remote-workflow/access", instance).await?;
    filter_results(&mut permissions, "routes", &hosts)?;
    registration.still_selects(&target)?;
    let file_extensions = [
        "sftp.terminal.client_stream",
        "sftp.terminal.client_stream_recovery",
        "sftp.terminal.client_directory",
        "sftp.browser.attach",
        "sftp.terminal.advanced",
        "sftp.terminal.editor",
    ]
    .into_iter()
    .filter(|capability| has_capability(&health, capability))
    .collect::<Vec<_>>();
    Ok(Json(json!({
        "file_extensions": file_extensions,
        "private_management": target.scope.is_none() && target.private_management_allowed()
           && permissions["private_management"] == true && has_capability(&health,management::PRIVATE_CAPABILITY),
        "approval_recovery_origin": agent2ssh::store_commit::sha256_bytes(
            format!("{}\0{}", registration.alias, target.url.as_str().trim_end_matches('/')).as_bytes()),
        "management": target.scope.is_none() && permissions["management"] == true
            && has_capability(&health, management::CAPABILITY),
        "service_management": target.scope.is_none() && permissions["service_management"] == true
            && has_capability(&health, service_management::CAPABILITY),
        "service_settings": target.scope.is_none() && permissions["service_settings"] == true
            && has_capability(&health, service_settings::CAPABILITY),
        "webdav_dataset_v2": target.scope.is_none() && permissions["service_settings"] == true
            && permissions["webdav_dataset_v2"] == true && service_management::trusted_transport(&target)
            && has_capability(&health, super::webdav_dataset::CAPABILITY),
        "trusted_service_management": service_management::trusted_transport(&target),
        "container_terminal": target.scope.is_none() && permissions["container_terminal"] == true
            && service_management::trusted_transport(&target) && has_capability(&health, "remote.workflow.container_actions"),
        "terminal_bound_route": has_capability(&health, "terminal.bound_route"),
        "managed_exchange_tree": target.scope.is_none() && permissions["advanced"] == true && permissions["managed_exchange_tree"] == true
            && has_capability(&health, "sftp.managed_exchange_tree"),
        "managed_batch_preview": target.scope.is_none() && permissions["advanced"] == true
            && permissions["managed_batch_preview"] == true && has_capability(&health, "sftp.managed_batch_preview"),
        "health": health,
        "hosts": hosts,
        "routes": permissions["routes"],
        "terminal": !command_limited(&target.scope) && permissions["terminal"] == true,
        "files": permissions["files"] == true && has_capability(&health, "sftp.terminal"),
        "advanced": target.scope.is_none() && permissions["advanced"] == true
            && has_capability(&health, ADVANCED_CAPABILITY),
        "non_file": target.scope.is_none() && permissions["non_file"] == true
            && has_capability(&health, "remote.workflow.non_file"),
    })))
}

fn has_capability(health: &Value, value: &str) -> bool {
    health["capabilities"]
        .as_array()
        .is_some_and(|values| values.iter().any(|capability| capability == value))
}

/// Checked by the receiving instance in the same request as the action.
pub(super) async fn require_binding(
    State(state): State<AppState>,
    request: Request,
    next: Next,
) -> Response {
    if let Some(instance) = request.headers().get(INSTANCE_HEADER) {
        let expected = instance
            .to_str()
            .ok()
            .and_then(|raw| Uuid::parse_str(raw).ok());
        if expected != Some(*APPROVAL_INSTANCE) {
            let path = request.uri().path();
            if path.starts_with("/host-context/") || path.starts_with("/desktop/host-context/") {
                return super::host_context::stale_instance().into_response();
            }
            return binding_changed().into_response();
        }
        if let Some(auth) = request.extensions().get::<AuthContext>() {
            if let Err(error) =
                management::require_management_admin(auth, request.method(), request.uri().path())
            {
                return error.into_response();
            }
        }
        if service_settings::Operation::parse(
            request.method(),
            request.uri().path().trim_start_matches('/'),
        )
        .is_some_and(|operation| !operation.dataset_v2())
        {
            if let Some(auth) = request.extensions().get::<AuthContext>() {
                if let Err(error) = non_file::require_unrestricted(&auth.scope) {
                    return error.into_response();
                }
            }
        }
        if advanced::Operation::parse(
            request.method(),
            request.uri().path().trim_start_matches('/'),
        )
        .is_some()
        {
            if let Some(auth) = request.extensions().get::<AuthContext>() {
                if let Err(error) = advanced::check_scope(&auth.scope) {
                    return error.into_response();
                }
            }
        }
        if non_file::Operation::parse(
            request.method(),
            request.uri().path().trim_start_matches('/'),
        )
        .is_some()
        {
            if let Some(auth) = request.extensions().get::<AuthContext>() {
                if let Err(error) = non_file::require_unrestricted(&auth.scope) {
                    return error.into_response();
                }
            }
        }
        if request.uri().path() == "/terminal"
            && request
                .extensions()
                .get::<AuthContext>()
                .is_some_and(|auth| command_limited(&auth.scope))
        {
            return err(
                StatusCode::FORBIDDEN,
                "Command-scoped credentials cannot open an interactive terminal",
            )
            .into_response();
        }
        if let Some(path) = request.uri().path().strip_prefix("/sftp/terminal/") {
            let id = path
                .split('/')
                .next()
                .and_then(|id| Uuid::parse_str(id).ok());
            let Some(host) = request.headers().get(HOST_HEADER) else {
                return err(
                    StatusCode::FORBIDDEN,
                    "Remote file request has no host binding",
                )
                .into_response();
            };
            let requested = reqwest::Url::parse(&format!(
                "http://localhost/?{}",
                host.to_str().unwrap_or_default()
            ))
            .ok()
            .and_then(|url| url.query_pairs().next().map(|(_, h)| h.into_owned()));
            let bound = match (id, requested) {
                (Some(id), Some(name)) => {
                    let terminal = state
                        .terminal_inputs
                        .lock()
                        .await
                        .get(&id)
                        .is_some_and(|item| item.host == name);
                    terminal
                        || state
                            .file_links
                            .lock()
                            .await
                            .get(&id)
                            .is_some_and(|item| item.files.profile.name == name)
                }
                _ => false,
            };
            if !bound {
                return err(
                    StatusCode::GONE,
                    "The selected terminal attachment is unavailable",
                )
                .into_response();
            }
        }
    }
    next.run(request).await
}

#[derive(Debug, PartialEq, Eq)]
enum Route<'a> {
    Health,
    Monitor,
    Inventory,
    Hosts,
    HostPolicy(&'a str),
    Command,
    Preview,
    Batch,
    Tasks,
    Task(&'a str),
    BatchLookup,
    File(Files),
    Risk,
    Clipboard,
}

#[derive(Debug, PartialEq, Eq)]
enum Files {
    Operation,
    Bytes,
    Stream,
    Advanced,
    Editor,
    Progress,
    Cancel,
}

impl Route<'_> {
    fn parse<'a>(method: &Method, path: &'a str) -> Option<Route<'a>> {
        let parts = path.split('/').collect::<Vec<_>>();
        match (method, parts.as_slice()) {
            (&Method::GET, ["health"]) => Some(Route::Health),
            (&Method::GET, ["metrics"] | ["metrics", "trend"] | ["health-snapshot"]) => {
                Some(Route::Monitor)
            }
            (&Method::GET, ["hosts"]) => Some(Route::Hosts),
            (&Method::GET, ["access"]) => Some(Route::Inventory),
            (&Method::GET, ["hosts", host, "policy"]) if path_segment(host) => {
                Some(Route::HostPolicy(host))
            }
            (&Method::POST, ["exec", "preview"]) => Some(Route::Preview),
            (&Method::POST, ["exec" | "tasks"]) => Some(Route::Command),
            (&Method::POST, ["exec-multi"] | ["tasks", "multi"]) => Some(Route::Batch),
            (&Method::GET, ["tasks"]) => Some(Route::Tasks),
            (&Method::GET, ["tasks", id] | ["tasks", id, "result"]) if task_id(id) => {
                Some(Route::Task(id))
            }
            (&Method::POST, ["tasks", id, "stop" | "output"]) if task_id(id) => {
                Some(Route::Task(id))
            }
            (&Method::GET, ["tasks", "batches", id]) if path_segment(id) => {
                Some(Route::BatchLookup)
            }
            (&Method::POST, ["sftp", "terminal", id]) if uuid(id) => {
                Some(Route::File(Files::Operation))
            }
            (&Method::POST, ["sftp", "terminal", id, "client-stream"]) if uuid(id) => {
                Some(Route::File(Files::Stream))
            }
            (&Method::POST, ["sftp", "terminal", id, "editor"]) if uuid(id) => {
                Some(Route::File(Files::Editor))
            }
            (&Method::POST, ["sftp", "terminal", id, "advanced"]) if uuid(id) => {
                Some(Route::File(Files::Advanced))
            }
            (&Method::POST, ["sftp", "terminal", id, "client-bytes"]) if uuid(id) => {
                Some(Route::File(Files::Bytes))
            }
            (&Method::GET, ["sftp", "terminal", id, "transfers", transfer])
                if uuid(id) && uuid(transfer) =>
            {
                Some(Route::File(Files::Progress))
            }
            (&Method::POST, ["sftp", "terminal", id, "transfers", transfer])
                if uuid(id) && uuid(transfer) =>
            {
                Some(Route::File(Files::Cancel))
            }
            (&Method::POST, ["risk", "check"]) => Some(Route::Risk),
            (&Method::POST, ["redact", "clipboard"]) => Some(Route::Clipboard),
            _ => None,
        }
    }
}

fn uuid(segment: &str) -> bool {
    Uuid::parse_str(segment).is_ok()
}

fn task_id(segment: &str) -> bool {
    segment.len() <= 128
        && segment
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_'))
        && segment != "."
        && segment != ".."
}

fn path_segment(segment: &str) -> bool {
    !segment.is_empty() && !matches!(segment, "." | "..")
}

fn parse_body(body: &[u8]) -> Result<Value, Failure> {
    if body.is_empty() {
        return Ok(Value::Null);
    }
    serde_json::from_slice(body).map_err(|_| err(StatusCode::BAD_REQUEST, "Invalid JSON request"))
}

fn filter_results(body: &mut Value, key: &str, hosts: &[Value]) -> Result<(), Failure> {
    let rows = body[key].as_array_mut().ok_or_else(transport_failed)?;
    rows.retain(|row| {
        row["host"]
            .as_str()
            .is_some_and(|host| select_host(hosts, host).is_ok())
    });
    Ok(())
}

fn query_host(uri: &Uri) -> Result<String, Failure> {
    reqwest::Url::parse(&format!(
        "http://localhost/?{}",
        uri.query().unwrap_or_default()
    ))
    .ok()
    .and_then(|query| {
        query
            .query_pairs()
            .find(|(name, _)| name == "host")
            .map(|(_, host)| host.into_owned())
    })
    .filter(|host| !host.is_empty())
    .ok_or_else(|| err(StatusCode::BAD_REQUEST, "Missing terminal host"))
}

fn file_command(kind: &Files, body: &Value) -> Result<String, Failure> {
    if matches!(kind, Files::Progress | Files::Cancel) {
        return Ok("sftp transfer".into());
    }
    if matches!(kind, Files::Stream | Files::Advanced | Files::Editor) {
        // The receiving attachment authorizes each actual operation. Command
        // restrictions on the registration cannot be represented by a handle.
        return Ok("sftp terminal files".into());
    }
    let path = instruction_field(body, "path")?;
    let verb = match (kind, instruction_field(body, "operation")?) {
        (Files::Operation, "list") => "ls",
        (Files::Operation, "read" | "directory_fingerprint") => "read",
        (Files::Operation, "mkdir") => "mkdir",
        (Files::Operation, "rename") => {
            return Ok(format!(
                "sftp rename {path} -> {}",
                instruction_field(body, "to")?
            ))
        }
        (Files::Operation, "remove") if body["recursive"] == true => "rm-rf",
        (Files::Operation, "remove") if body["directory"] == true => "rmdir",
        (Files::Operation, "remove") => "rm",
        (Files::Bytes, "upload") => "upload",
        (Files::Bytes, "download") => "download",
        _ => {
            return Err(err(
                StatusCode::FORBIDDEN,
                "Remote workflow cannot access paths on the daemon machine",
            ))
        }
    };
    Ok(format!("sftp {verb} {path}"))
}

async fn http_response(response: reqwest::Response) -> Result<Response, Failure> {
    let status = response.status();
    if status.is_redirection() {
        return Err(transport_failed());
    }
    let bytes = response.bytes().await.map_err(|_| transport_failed())?;
    Ok((status, [(header::CONTENT_TYPE, "application/json")], bytes).into_response())
}

// Only reconstruct known query values. The trend response includes the most
// active host aliases, so it cannot be exposed as a host-filtered aggregate.
fn monitor_path(operation: &str, query: Option<&str>) -> Result<&'static str, Failure> {
    match (operation, query) {
        ("metrics", None) => Ok("/metrics"),
        ("health-snapshot", None) => Ok("/health-snapshot"),
        ("metrics/trend", None | Some("period=24h")) => Ok("/metrics/trend?period=24h"),
        ("metrics/trend", Some("period=7d")) => Ok("/metrics/trend?period=7d"),
        ("metrics/trend", Some("period=30d")) => Ok("/metrics/trend?period=30d"),
        ("metrics/trend", Some("period=all")) => Ok("/metrics/trend?period=all"),
        _ => Err(err(StatusCode::BAD_REQUEST, "Invalid metrics selection")),
    }
}

// A missing or empty selection means "all" for legacy HTTP callers. Never
// permit that implicit expansion through a registered workflow.
async fn collect_snapshot(
    registration: Registration,
    instance: Uuid,
    body: &[u8],
) -> Result<Response, Failure> {
    let target = registration.target()?;
    non_file::require_unrestricted(&target.scope)?;
    let request: super::HealthSnapshotBody = serde_json::from_slice(body)
        .map_err(|_| err(StatusCode::BAD_REQUEST, "Invalid health selection"))?;
    if request.expected_instance != Some(instance) {
        return Err(binding_changed());
    }
    let timeout = request.timeout_secs.unwrap_or(10);
    let hosts = request.hosts.unwrap_or_default();
    let routes = request.expected_routes.unwrap_or_default();
    if hosts.is_empty() || hosts.len() != routes.len() || !(1..=120).contains(&timeout) {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Missing hosts, routes or invalid timeout",
        ));
    }
    let health = target.read("/health", instance).await?;
    if !has_capability(&health, "health.collect.bound_routes") {
        return Err(err(
            StatusCode::NOT_IMPLEMENTED,
            "Bound health collection unavailable",
        ));
    }
    registration.still_selects(&target)?;
    let response=target.bound_request(Method::POST,"/health-snapshot",instance)?
        .timeout(Duration::from_secs(timeout+15))
        .json(&json!({"hosts":hosts,"timeout_secs":timeout,"expected_instance":instance,"expected_routes":routes}))
        .send().await.map_err(|_|transport_failed())?;
    registration.still_selects(&target)?;
    http_response(response).await
}

pub(super) async fn dispatch(
    Extension(auth): Extension<AuthContext>,
    Path((alias, registry, instance, operation)): Path<(String, String, Uuid, String)>,
    method: Method,
    uri: Uri,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Failure> {
    require_admin(&auth)?;
    if instance == *APPROVAL_INSTANCE {
        return Err(binding_changed());
    }
    if method == Method::POST && operation == "health-snapshot" {
        if uri.query().is_some() {
            return Err(err(StatusCode::BAD_REQUEST, "Unexpected health query"));
        }
        return collect_snapshot(Registration { alias, registry }, instance, &body).await;
    }
    let original = uri.path().splitn(6, '/').nth(5).unwrap_or_default();
    if let Some(operation) = service_management::Operation::parse(&method, original) {
        return service_management::dispatch(
            operation,
            Registration { alias, registry },
            instance,
            method,
            original,
            &uri,
            &headers,
            &body,
        )
        .await;
    }
    if let Some(operation) = service_settings::Operation::parse(&method, original) {
        return service_settings::dispatch(
            operation,
            Registration { alias, registry },
            instance,
            method,
            original,
            uri.query(),
            &headers,
            &body,
        )
        .await;
    }
    if let Some(operation) = management::Operation::parse(&method, original) {
        return management::dispatch(
            operation,
            Registration { alias, registry },
            instance,
            method,
            original,
            &uri,
            &headers,
            &body,
        )
        .await;
    }
    if let Some(workflow) = advanced::Operation::parse(&method, original) {
        let registration = Registration { alias, registry };
        let target = registration.target()?;
        return advanced::dispatch(
            workflow,
            registration,
            target,
            instance,
            method,
            original,
            &uri,
            &headers,
            &body,
        )
        .await;
    }
    if let Some(workflow) = non_file::Operation::parse(&method, original) {
        let registration = Registration { alias, registry };
        let target = registration.target()?;
        return non_file::dispatch(
            workflow,
            registration,
            target,
            instance,
            method,
            original,
            &uri,
            &headers,
            &body,
        )
        .await;
    }
    let route = Route::parse(&method, &operation).ok_or_else(|| {
        err(
            StatusCode::NOT_FOUND,
            "Operation unavailable in remote workflow",
        )
    })?;
    let registration = Registration { alias, registry };
    let target = registration.target()?;
    if route == Route::Monitor {
        if target.scope.is_some() {
            return Err(err(
                StatusCode::FORBIDDEN,
                "Monitoring reads require an unscoped registration",
            ));
        }
        let path = monitor_path(&operation, uri.query())?;
        let snapshot = target.read(path, instance).await?;
        registration.still_selects(&target)?;
        return Ok(Json(snapshot).into_response());
    }
    if route == Route::Health {
        // Keep this distinct from local daemon discovery and never start it.
        return Ok(Json(target.read("/health", instance).await?).into_response());
    }
    if route == Route::Hosts {
        return Ok(Json(target.hosts(instance).await?).into_response());
    }
    if route == Route::Inventory {
        let hosts = target.hosts(instance).await?;
        let mut access = target.read("/remote-workflow/access", instance).await?;
        filter_results(&mut access, "routes", &hosts)?;
        registration.still_selects(&target)?;
        return Ok(Json(json!({
            "hosts": hosts, "routes": access["routes"],
            "non_file": target.scope.is_none() && access["non_file"] == true,
            "private_management":target.scope.is_none() && target.private_management_allowed() && access["private_management"] == true,
            "management": target.scope.is_none() && access["management"] == true,
            "service_management": target.scope.is_none() && access["service_management"] == true,
            "service_settings": target.scope.is_none() && access["service_settings"] == true,
            "trusted_service_management": service_management::trusted_transport(&target),
            "advanced": target.scope.is_none() && access["advanced"] == true,
        }))
        .into_response());
    }

    if route == Route::File(Files::Stream)
        && body.len() > super::terminal_sftp::client_stream::WIRE_LIMIT
    {
        return Err(err(
            StatusCode::PAYLOAD_TOO_LARGE,
            "Upload page exceeds the wire limit",
        ));
    }
    let mut json = parse_body(&body)?;
    let hosts = target.hosts(instance).await?;
    let file_host = match &route {
        Route::HostPolicy(host) => {
            select_host(&hosts, host)?;
            None
        }
        Route::Command => {
            let host = instruction_field(&json, "host")?;
            let command = instruction_field(&json, "command")?;
            allow_command(&target, &hosts, host, command)?;
            json["source"] = json!(SOURCE);
            None
        }
        Route::Preview if json["host"].is_string() && json["hosts"].is_null() => {
            allow_command(
                &target,
                &hosts,
                instruction_field(&json, "host")?,
                instruction_field(&json, "command")?,
            )?;
            None
        }
        Route::Batch | Route::Preview => {
            let command = instruction_field(&json, "command")?;
            let targets = json["hosts"].as_array().ok_or_else(|| {
                err(
                    StatusCode::BAD_REQUEST,
                    "Expected explicit SSH host selection",
                )
            })?;
            if targets.is_empty() || json["tags"].as_array().is_some_and(|tags| !tags.is_empty()) {
                return Err(err(
                    StatusCode::FORBIDDEN,
                    "Expected explicit SSH host selection",
                ));
            }
            for host in targets {
                let host = host
                    .as_str()
                    .ok_or_else(|| err(StatusCode::BAD_REQUEST, "Invalid SSH host"))?;
                allow_command(&target, &hosts, host, command)?;
            }
            json["source"] = json!(SOURCE);
            None
        }
        Route::Task(id) => {
            let metadata = target.read(&format!("/tasks/{id}"), instance).await?;
            select_host(&hosts, instruction_field(&metadata, "host")?)?;
            if method == Method::POST && operation.ends_with("/stop") {
                allow_command(
                    &target,
                    &hosts,
                    instruction_field(&metadata, "host")?,
                    instruction_field(&metadata, "command")?,
                )?;
            }
            if method == Method::GET && operation == format!("tasks/{id}") {
                return Ok(Json(metadata).into_response());
            }
            None
        }
        Route::File(kind) => {
            let host = query_host(&uri)?;
            if matches!(kind, Files::Stream | Files::Advanced | Files::Editor)
                && command_limited(&target.scope)
            {
                return Err(err(
                    StatusCode::FORBIDDEN,
                    "Command-scoped registrations cannot use terminal file handles",
                ));
            }
            if matches!(kind, Files::Progress | Files::Cancel) {
                select_host(&hosts, &host)?;
            } else {
                allow_command(&target, &hosts, &host, &file_command(kind, &json)?)?;
            }
            Some(host)
        }
        Route::Risk => {
            if let Some(host) = json["host"].as_str() {
                if agent2ssh::types::is_local_host(host) {
                    non_file::check_access(&target, instance).await?;
                } else {
                    select_host(&hosts, host)?;
                }
            }
            None
        }
        Route::Tasks | Route::BatchLookup | Route::Clipboard => None,
        Route::Health | Route::Monitor | Route::Hosts | Route::Inventory => unreachable!(),
    };

    // Preserve the original escaped path for aliases with characters such as
    // spaces, percent signs or '#'. No query string goes upstream by default.
    let endpoint = format!("/{original}");
    let mut request = target
        .bound_request(method, &endpoint, instance)?
        .timeout(Duration::from_secs(3_600));
    if !json.is_null() {
        request = request.json(&json);
    }
    if let Some(trace) = headers.get("x-agent2ssh-trace-id") {
        request = request.header("x-agent2ssh-trace-id", trace);
    }
    if let Some(host) = file_host {
        let encoded = reqwest::Url::parse_with_params("http://localhost", [("host", host)])
            .expect("static URL");
        request = request.header(HOST_HEADER, encoded.query().unwrap_or_default());
    }
    if route == Route::BatchLookup {
        request = request.query(&[("source", SOURCE)]);
    }
    registration.still_selects(&target)?;
    let response = request.send().await.map_err(|_| transport_failed())?;
    if matches!(route, Route::Tasks | Route::BatchLookup) && response.status().is_success() {
        let mut response = response
            .json::<Value>()
            .await
            .map_err(|_| transport_failed())?;
        filter_results(
            &mut response,
            if route == Route::Tasks {
                "tasks"
            } else {
                "results"
            },
            &hosts,
        )?;
        return Ok(Json(response).into_response());
    }
    http_response(response).await
}

pub(super) async fn terminal(
    Extension(auth): Extension<AuthContext>,
    Path((alias, registry, instance)): Path<(String, String, Uuid)>,
    uri: Uri,
    headers: HeaderMap,
    upgrade: WebSocketUpgrade,
) -> Result<Response, Failure> {
    require_admin(&auth)?;
    if instance == *APPROVAL_INSTANCE {
        return Err(binding_changed());
    }
    let registration = Registration { alias, registry };
    let target = registration.target()?;
    let container = headers.get(CONTAINER_HEADER);
    let host = query_host(&uri)?;
    if command_limited(&target.scope) {
        return Err(err(
            StatusCode::FORBIDDEN,
            "Command-scoped registrations cannot open an interactive terminal",
        ));
    }
    let endpoint = if uri.path().ends_with("/sftp-attachment") {
        non_file::require_unrestricted(&target.scope)?;
        if container.is_some() || !headers.contains_key(super::TERMINAL_ROUTE_HEADER) {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "Choose a bound SSH file target",
            ));
        }
        select_host(&target.hosts(instance).await?, &host)?;
        "/remote-service/sftp-attachment"
    } else if container.is_some() {
        non_file::require_unrestricted(&target.scope)?;
        if !service_management::trusted_transport(&target) {
            return Err(err(
                StatusCode::FORBIDDEN,
                "Container terminal requires HTTPS or loopback",
            ));
        }
        "/remote-service/container-terminal"
    } else {
        allow_command(&target, &target.hosts(instance).await?, &host, "terminal")?;
        "/terminal"
    };
    let key = websocket::handshake::client::generate_key();
    let request = target
        .bound_request(Method::GET, endpoint, instance)?
        .query(&[("host", host)])
        .header(header::CONNECTION, "Upgrade")
        .header(header::UPGRADE, "websocket")
        .header(header::SEC_WEBSOCKET_VERSION, "13")
        .header(header::SEC_WEBSOCKET_KEY, &key);
    let request = match container {
        Some(value) => request.header(CONTAINER_HEADER, value),
        None => request,
    };
    let request = match headers.get(super::TERMINAL_ROUTE_HEADER) {
        Some(route) => request.header(super::TERMINAL_ROUTE_HEADER, route),
        None => request,
    };
    registration.still_selects(&target)?;
    let response = tokio::time::timeout(Duration::from_secs(15), request.send())
        .await
        .map_err(|_| transport_failed())?
        .map_err(|_| transport_failed())?;
    if response.status() != StatusCode::SWITCHING_PROTOCOLS {
        return http_response(response).await;
    }
    let accept = websocket::handshake::derive_accept_key(key.as_bytes());
    if response
        .headers()
        .get(header::SEC_WEBSOCKET_ACCEPT)
        .and_then(|value| value.to_str().ok())
        != Some(accept.as_str())
    {
        return Err(transport_failed());
    }
    let stream = response.upgrade().await.map_err(|_| transport_failed())?;
    let upstream =
        WebSocketStream::from_raw_socket(stream, websocket::protocol::Role::Client, None).await;
    Ok(upgrade.on_upgrade(move |local| relay(local, upstream, registration, target)))
}

async fn relay(
    mut local: ws::WebSocket,
    mut upstream: WebSocketStream<reqwest::Upgraded>,
    registration: Registration,
    target: Target,
) {
    let mut check = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! {
            _ = check.tick() => {
                if registration.still_selects(&target).is_err() {
                    let _ = local.send(ws::Message::Text(json!({
                        "type": "error",
                        "error": "Remote service registration changed; select it again."
                    }).to_string().into())).await;
                    break;
                }
            }
            incoming = local.next() => {
                let outbound = match incoming {
                    Some(Ok(ws::Message::Text(text))) => websocket::Message::Text(text.as_str().into()),
                    Some(Ok(ws::Message::Binary(bytes))) => websocket::Message::Binary(bytes),
                    Some(Ok(ws::Message::Ping(_) | ws::Message::Pong(_))) => continue,
                    _ => break,
                };
                if registration.still_selects(&target).is_err() || upstream.send(outbound).await.is_err() {
                    break;
                }
            }
            incoming = upstream.next() => {
                let outbound = match incoming {
                    Some(Ok(websocket::Message::Text(text))) => ws::Message::Text(text.as_str().into()),
                    Some(Ok(websocket::Message::Binary(bytes))) => ws::Message::Binary(bytes),
                    Some(Ok(websocket::Message::Ping(_) | websocket::Message::Pong(_) | websocket::Message::Frame(_))) => continue,
                    _ => break,
                };
                if local.send(outbound).await.is_err() {
                    break;
                }
            }
        }
    }
    let _ = upstream.close(None).await;
    let _ = local.close().await;
}

pub(super) async fn terminal_bytes(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(id): Path<Uuid>,
    Json(body): Json<super::terminal_sftp::ClientBytes>,
) -> Result<Json<Value>, Failure> {
    use super::terminal_sftp;
    use anyhow::Context as _;

    require_admin(&auth)?;
    let attachment = terminal_sftp::attachment(&state, &auth, id).await?;
    let host = attachment.profile.name.clone();
    let command = body
        .command()
        .map_err(|error| err(StatusCode::BAD_REQUEST, error))?;
    let reservation = attachment.reserve(Some(body.transfer_id))?.ok_or_else(|| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "Could not reserve client file transfer",
        )
    })?;
    let preflight = super::preflight_guarded_request(
        &state,
        body.rate_class(),
        &auth,
        &host,
        super::host_tags(&host),
        SOURCE.into(),
        &command,
        None,
        false,
        None,
        None,
    )
    .await
    .map_err(terminal_sftp::managed_preflight_error)?;
    let drain = state.drain_registry.register().await;
    tokio::spawn(async move {
        let started = std::time::Instant::now();
        let outcome = tokio::task::spawn_blocking(move || {
            let hashes = terminal_sftp::HashPolicy::new(&state, &auth, SOURCE);
            attachment.transfer_client_bytes(body, reservation, FILE_LIMIT, &hashes)
        })
        .await
        .context("client transfer worker failed")
        .and_then(|result| result);
        let failure = outcome.as_ref().err().map(|error| format!("{error:#}"));
        super::append_operation_audit(
            &preflight.source,
            &host,
            &command,
            preflight.risk,
            outcome.is_ok().then_some(0),
            started.elapsed().as_millis(),
            failure.as_deref(),
        );
        drain.unregister().await;
        outcome.map(Json).map_err(terminal_sftp::operation_failure)
    })
    .await
    .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn service_monitoring_is_read_only_and_honors_the_period() {
        for op in ["metrics", "metrics/trend", "health-snapshot"] {
            assert_eq!(Route::parse(&Method::GET, op), Some(Route::Monitor));
            assert_eq!(Route::parse(&Method::POST, op), None);
        }
        for period in ["24h", "7d", "30d", "all"] {
            let query = format!("period={period}");
            assert_eq!(
                monitor_path("metrics/trend", Some(&query)).unwrap(),
                format!("/metrics/trend?{query}")
            );
        }
        for query in ["period=weekly", "period=24h&period=7d", "other=1"] {
            assert!(monitor_path("metrics/trend", Some(query)).is_err());
        }
        assert!(monitor_path("metrics", Some("period=7d")).is_err());
        assert_eq!(
            monitor_path("health-snapshot", None).unwrap(),
            "/health-snapshot"
        );
        assert!(monitor_path("health-snapshot", Some("hosts=qa")).is_err());
    }

    #[test]
    fn remote_workflow_allows_only_workflow_routes() {
        for path in [
            "gate/pause",
            "shutdown",
            "local-exec",
            "hosts",
            "config/import",
            "secrets/unlock",
            "desktop/host-privileges/state",
            "tasks/privileged",
            "tasks/../shutdown",
            "terminal/broadcast",
            "remote-workflow/bind",
        ] {
            assert_eq!(Route::parse(&Method::POST, path), None, "{path}");
        }
        assert_eq!(Route::parse(&Method::PUT, "desktop/host-privileges"), None);
        assert_eq!(
            Route::parse(&Method::POST, "exec/preview"),
            Some(Route::Preview)
        );
        assert_eq!(
            Route::parse(&Method::POST, "tasks/id/stop"),
            Some(Route::Task("id"))
        );
        assert_eq!(Route::parse(&Method::GET, "access"), Some(Route::Inventory));
    }

    #[test]
    fn remote_workflow_refuses_daemon_machine_paths_and_filters_task_rows() {
        assert!(file_command(
            &Files::Operation,
            &json!({
                "operation":"upload", "path":"/ssh/output", "local_path":"/daemon/input"
            })
        )
        .is_err());
        assert_eq!(
            file_command(
                &Files::Bytes,
                &json!({
                    "operation":"upload", "path":"/ssh/output"
                })
            )
            .unwrap(),
            "sftp upload /ssh/output"
        );
        let mut task_list =
            json!({"tasks":[{"host":"allowed","task_id":"one"},{"host":"hidden","task_id":"two"}]});
        filter_results(&mut task_list, "tasks", &[json!({"name":"allowed"})]).unwrap();
        assert_eq!(
            task_list["tasks"],
            json!([{"host":"allowed","task_id":"one"}])
        );
    }
}
