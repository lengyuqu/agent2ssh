//! Management for an explicitly selected peer and unrestricted administrator.
use super::*;

pub(crate) const PRIVATE_CAPABILITY: &str = "remote.workflow.private_management";
pub(crate) const CAPABILITY: &str = "remote.workflow.management";
pub(crate) const CONNECTION_CONTROL_CAPABILITY: &str = "remote.workflow.connection_control";
const CONNECTION_RESULT_UNKNOWN: &str = "remote_connection_result_unknown";

#[derive(Clone, Copy)]
pub(super) enum Operation {
    Read,
    ConnectionControl,
    HostWrite,
    PrivateHostWrite,
    PrivateProxyWrite,
    Keys,
    HostRemove,
    HostImport,
    ProxyWrite,
    GroupWrite,
    GroupRemove,
    ProxyRemove,
    Trust,
    Gate,
    Approval,
    AuditMaintenance,
}

impl Operation {
    pub(super) fn parse(method: &Method, path: &str) -> Option<Self> {
        use Operation::*;
        let parts = path.split('/').collect::<Vec<_>>();
        Some(match (method, parts.as_slice()) {
            (&Method::GET, ["host-groups" | "proxies" | "connections"]) => Read,
            (&Method::POST, ["connections", name, "connect" | "disconnect" | "reconnect"])
                if stable_segment(name) =>
            {
                ConnectionControl
            }
            (
                &Method::GET,
                ["approval", "mode" | "policies"] | ["approval", "policies", "editor"],
            ) => Read,
            (&Method::PUT, ["hosts"]) => HostWrite,
            (&Method::PUT, ["protected", "hosts"]) => PrivateHostWrite,
            (&Method::POST, ["protected", "proxies"]) => PrivateProxyWrite,
            (&Method::GET, ["keys"] | ["keys", "default-algorithm"]) => Keys,
            (&Method::POST, ["keys", "generate" | "import"]) => Keys,
            (&Method::DELETE, ["keys", "by-name", name]) if stable_segment(name) => Keys,
            (&Method::POST, ["hosts", "import"]) => HostImport,
            (&Method::POST, ["host-removals"]) => HostRemove,
            (&Method::POST, ["hosts", name, "fingerprint" | "trust"]) if stable_segment(name) => {
                Trust
            }
            (&Method::POST, ["known-hosts", "import"]) => Trust,
            (&Method::POST, ["host-groups"]) => GroupWrite,
            (&Method::POST, ["proxies"]) => ProxyWrite,
            (&Method::DELETE, ["host-groups", id]) if stable_segment(id) => GroupRemove,
            (&Method::DELETE, ["proxies", id]) if stable_segment(id) => ProxyRemove,
            (&Method::POST, ["gate", "pause" | "resume"]) => Gate,
            (&Method::PUT, ["approval", "mode"] | ["approval", "policies", "editor"])
            | (&Method::POST, ["approval", "policies", "preview"]) => Approval,
            (&Method::POST, ["audit", "maintenance"]) => AuditMaintenance,
            _ => return None,
        })
    }

    fn validate(self, data: &mut Value) -> Result<(), Failure> {
        let invalid = |message| err(StatusCode::BAD_REQUEST, message);
        let credentials = |profile: &Value| {
            ["password", "passphrase"]
                .iter()
                .any(|field| !profile[*field].is_null())
        };
        match self {
            Self::ConnectionControl => {
                parse_connection_route(data.clone())?;
            }
            Self::HostWrite | Self::PrivateHostWrite => {
                let host = instruction_field(&data["host"], "name")?;
                if agent2ssh::types::is_local_host(host) {
                    return Err(invalid("Expected an SSH host alias"));
                }
                if (matches!(self, Self::HostWrite) && credentials(&data["host"]))
                    || credentials(&data["expected"])
                {
                    return Err(invalid(
                        "Host credential changes are unavailable in remote management",
                    ));
                }
                if data["intent"] == "update" {
                    let original = instruction_field(data, "original_name")?;
                    if agent2ssh::types::is_local_host(original)
                        || data["expected"]["name"] != original
                    {
                        return Err(invalid(
                            "Host updates require the confirmed peer host snapshot",
                        ));
                    }
                }
            }
            Self::HostRemove if credentials(&data["expected"]) => {
                return Err(invalid("Expected a redacted SSH host snapshot"));
            }
            Self::ProxyWrite if credentials(data) => {
                return Err(invalid(
                    "Proxy credential changes are unavailable in remote management",
                ));
            }
            Self::Gate if data.is_object() => data["source"] = json!(SOURCE),
            _ => {}
        }
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ConnectionControlBody {
    expected_route: agent2ssh::route_binding::ExpectedRoute,
}

pub(crate) fn parse_connection_route(
    data: Value,
) -> Result<agent2ssh::route_binding::ExpectedRoute, Failure> {
    serde_json::from_value::<ConnectionControlBody>(data)
        .map(|body| body.expected_route)
        .map_err(|_| err(StatusCode::BAD_REQUEST, "Expected a confirmed SSH route"))
}

fn connection_result_unknown() -> Failure {
    coded(
        StatusCode::BAD_GATEWAY,
        CONNECTION_RESULT_UNKNOWN,
        "The selected service did not confirm the connection operation. Read its state before taking another action.",
    )
}

pub(super) fn stable_segment(segment: &str) -> bool {
    let dots = segment.to_ascii_lowercase().replace("%2e", ".");
    path_segment(&dots) && !segment.contains('\\')
}

fn access(value: &Value) -> Result<(), Failure> {
    match value["management"].as_bool() {
        Some(true) => Ok(()),
        Some(false) => Err(coded(
            StatusCode::FORBIDDEN,
            "remote_workflow_scoped",
            "Remote management requires the unrestricted peer administrator token.",
        )),
        None => Err(coded(
            StatusCode::PRECONDITION_FAILED,
            "remote_workflow_management_unsupported",
            "The selected daemon does not support bound remote management.",
        )),
    }
}

pub(super) async fn dispatch(
    operation: Operation,
    registration: Registration,
    instance: Uuid,
    method: Method,
    original: &str,
    uri: &Uri,
    headers: &HeaderMap,
    body: &[u8],
) -> Result<Response, Failure> {
    let target = registration.target()?;
    non_file::require_unrestricted(&target.scope)?;
    let private = matches!(
        operation,
        Operation::PrivateHostWrite | Operation::PrivateProxyWrite | Operation::Keys
    );
    if private && !target.private_management_allowed() {
        return Err(err(
            StatusCode::FORBIDDEN,
            "Private management requires HTTPS or a loopback address",
        ));
    }
    let permissions = target.read("/remote-workflow/access", instance).await?;
    access(&permissions)?;
    if private && permissions["private_management"] != true {
        return Err(err(
            StatusCode::PRECONDITION_FAILED,
            "Private management not supported by selected service",
        ));
    }
    let is_connection = matches!(operation, Operation::ConnectionControl);
    if is_connection
        && !has_capability(
            &target.read("/health", instance).await?,
            CONNECTION_CONTROL_CAPABILITY,
        )
    {
        return Err(coded(
            StatusCode::PRECONDITION_FAILED,
            "remote_connection_control_unsupported",
            "The selected daemon does not support bound connection control.",
        ));
    }
    let original = match operation {
        Operation::PrivateHostWrite => "hosts",
        Operation::PrivateProxyWrite => "proxies",
        _ => original,
    };
    if uri.query().is_some() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Unexpected remote management query",
        ));
    }
    let mut data = parse_body(body)?;
    operation.validate(&mut data)?;
    let mut request = target
        .bound_request(method, &format!("/{original}"), instance)?
        .timeout(Duration::from_secs(if is_connection { 600 } else { 60 }));
    if !data.is_null() {
        request = request.json(&data);
    }
    if let Some(trace) = headers.get("x-agent2ssh-trace-id") {
        request = request.header("x-agent2ssh-trace-id", trace);
    }
    if matches!(operation, Operation::Approval) {
        request = request.header(
            super::super::EXPECTED_APPROVAL_INSTANCE,
            instance.to_string(),
        );
    }
    registration.still_selects(&target)?;
    let response = request.send().await.map_err(|_| {
        if is_connection {
            connection_result_unknown()
        } else {
            transport_failed()
        }
    })?;
    http_response(response).await.map_err(|error| {
        if is_connection {
            connection_result_unknown()
        } else {
            error
        }
    })
}

fn require_peer_admin(auth: &AuthContext, headers: &HeaderMap) -> Result<(), Failure> {
    require_admin(auth)?;
    if headers
        .get(INSTANCE_HEADER)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| Uuid::parse_str(value).ok())
        != Some(*APPROVAL_INSTANCE)
    {
        return Err(binding_changed());
    }
    Ok(())
}

pub(crate) fn require_management_admin(
    auth: &AuthContext,
    method: &Method,
    path: &str,
) -> Result<(), Failure> {
    if Operation::parse(method, path.trim_start_matches('/')).is_some() {
        require_admin(auth)?;
    }
    Ok(())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct HostRemoval {
    expected: agent2ssh::types::HostProfile,
    expected_instance: Uuid,
}

pub(crate) async fn remove_host(
    Extension(auth): Extension<AuthContext>,
    Json(body): Json<HostRemoval>,
) -> Result<Json<super::super::OkBody>, Failure> {
    require_admin(&auth)?;
    if body.expected_instance != *APPROVAL_INSTANCE {
        return Err(binding_changed());
    }
    let name = body.expected.name.clone();
    if agent2ssh::types::is_local_host(&name) {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Expected an SSH host snapshot",
        ));
    }
    if agent2ssh::connection::list_active_connections()
        .await
        .iter()
        .any(|status| status.host == name && (status.connected || status.reconnecting))
    {
        return Err(coded(
            StatusCode::CONFLICT,
            "host_connected",
            "Disconnect the retained connection before removing this host.",
        ));
    }
    super::super::run_management(move || {
        agent2ssh::core::remove_unreferenced_host_checked_core(&name, &body.expected)
            .map(|_| Json(super::super::OkBody { ok: true }))
            .map_err(super::super::host_removal_error)
    })
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum AuditAction {
    Rotate,
    Clear,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct AuditMaintenance {
    action: AuditAction,
    expected_config_dir: std::path::PathBuf,
    confirm: bool,
}

pub(crate) async fn maintain_audit(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    Json(body): Json<AuditMaintenance>,
) -> Result<Json<Value>, Failure> {
    require_peer_admin(&auth, &headers)?;
    if !body.confirm || !body.expected_config_dir.is_absolute() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Explicit audit maintenance confirmation is required",
        ));
    }
    super::super::run_management(move || {
        let configured = agent2ssh::store::config_dir()
            .and_then(|path| Ok(path.canonicalize()?))
            .map_err(|_| {
                err(
                    StatusCode::CONFLICT,
                    "Peer audit configuration is unavailable",
                )
            })?;
        if body.expected_config_dir != configured {
            return Err(coded(
                StatusCode::CONFLICT,
                "remote_audit_target_changed",
                "The confirmed audit directory does not match the selected service.",
            ));
        }
        let changed = match body.action {
            AuditAction::Clear => agent2ssh::store::clear_audit_with_result(),
            AuditAction::Rotate => agent2ssh::store::rotate_audit_now(),
        }
        .map_err(|_| {
            err(
                StatusCode::INTERNAL_SERVER_ERROR,
                "Peer audit maintenance failed",
            )
        })?;
        Ok(Json(json!({"ok": true, "changed": changed})))
    })
    .await
}
