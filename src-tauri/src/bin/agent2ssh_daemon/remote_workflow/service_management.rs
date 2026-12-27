//! Additional management of an explicitly selected daemon's device.
use super::*;
use agent2ssh::local_environments::editor::{self, EditError, RemoteEdit, RemoteSnapshot};

pub(crate) const CAPABILITY: &str = "remote.workflow.service_management";

#[derive(Clone, Copy)]
pub(super) enum Operation {
    EnvironmentRead,
    EnvironmentPreview,
    EnvironmentWrite,
    ContainerRead,
    RuntimeRead,
    RuntimeStart,
    Netcatty,
}

impl Operation {
    pub(super) fn parse(method: &Method, path: &str) -> Option<Self> {
        Some(match (method, path) {
            (&Method::GET, "local-environments/editor") => Self::EnvironmentRead,
            (&Method::POST, "local-environments/editor/preview") => Self::EnvironmentPreview,
            (&Method::PUT, "local-environments/editor") => Self::EnvironmentWrite,
            (&Method::POST, "containers/start-service") => Self::RuntimeStart,
            (&Method::GET, "containers") => Self::ContainerRead,
            (&Method::GET, "containers/runtimes") => Self::RuntimeRead,
            (&Method::POST, "hosts/import-netcatty") => Self::Netcatty,
            _ => return None,
        })
    }
}

pub(super) fn trusted_transport(target: &Target) -> bool {
    target.url.scheme() == "https"
        || target.url.host_str().is_some_and(|host| {
            host.trim_matches(['[', ']'])
                .parse::<std::net::IpAddr>()
                .is_ok_and(|address| address.is_loopback())
        })
}

async fn check_access(target: &Target, instance: Uuid) -> Result<(), Failure> {
    non_file::require_unrestricted(&target.scope)?;
    match target.read("/remote-workflow/access", instance).await?["service_management"].as_bool() {
        Some(true) => Ok(()),
        Some(false) => Err(coded(
            StatusCode::FORBIDDEN,
            "remote_workflow_scoped",
            "Remote service management requires the unrestricted peer administrator token.",
        )),
        None => Err(coded(
            StatusCode::PRECONDITION_FAILED,
            "remote_service_management_unsupported",
            "Update the selected service to use this management operation.",
        )),
    }
}

fn validate_import(body: &super::super::NetcattyImportBody) -> Result<(), Failure> {
    if !body.incremental
        || body.path.trim().is_empty()
        || (!body.dry_run && body.expected_plan.as_deref().is_none_or(str::is_empty))
    {
        return Err(coded(
            StatusCode::BAD_REQUEST,
            "remote_import_requires_preview",
            "Preview an absolute backup path on the selected service before confirming import.",
        ));
    }
    Ok(())
}

pub(super) async fn dispatch(
    operation: Operation,
    registration: Registration,
    instance: Uuid,
    method: Method,
    original: &str,
    uri: &Uri,
    headers: &HeaderMap,
    bytes: &[u8],
) -> Result<Response, Failure> {
    let target = registration.target()?;
    check_access(&target, instance).await?;
    let data = parse_body(bytes)?;
    let is_write = match operation {
        Operation::RuntimeStart => {
            if !trusted_transport(&target) {
                return Err(trust_required());
            }
            if !matches!(data["runtime"].as_str(), Some("docker" | "apple" | "wslc")) {
                return Err(err(
                    StatusCode::BAD_REQUEST,
                    "Choose an installed container runtime",
                ));
            }
            true
        }
        Operation::EnvironmentWrite => true,
        Operation::Netcatty => {
            let body: super::super::NetcattyImportBody = serde_json::from_value(data.clone())
                .map_err(|_| err(StatusCode::BAD_REQUEST, "Invalid Netcatty import request"))?;
            validate_import(&body)?;
            if !body.skip_credentials && !trusted_transport(&target) {
                return Err(trust_required());
            }
            !body.dry_run
        }
        _ => false,
    };
    if matches!(
        operation,
        Operation::EnvironmentPreview | Operation::EnvironmentWrite
    ) && !trusted_transport(&target)
    {
        return Err(trust_required());
    }
    let mut path = if matches!(operation, Operation::Netcatty) {
        "/remote-service/netcatty".to_string()
    } else {
        format!("/{original}")
    };
    if let Some(query) = uri.query() {
        if !matches!(operation, Operation::ContainerRead) {
            return Err(err(StatusCode::BAD_REQUEST, "Unexpected management query"));
        }
        // Rebuild the query from the two documented discovery parameters.
        let query_url = reqwest::Url::parse(&format!("http://localhost/?{query}"))
            .map_err(|_| err(StatusCode::BAD_REQUEST, "Invalid container query"))?;
        let mut values = Vec::new();
        for (key, value) in query_url.query_pairs() {
            let allowed = match key.as_ref() {
                "includeStopped" => matches!(value.as_ref(), "true" | "false"),
                "runtime" => {
                    agent2ssh::container_discovery::RuntimeFilter::parse(Some(&value)).is_ok()
                }
                _ => false,
            };
            if !allowed || values.iter().any(|(seen, _)| seen == &key) {
                return Err(err(
                    StatusCode::BAD_REQUEST,
                    "Invalid container discovery filter",
                ));
            }
            values.push((key, value));
        }
        let mut encoded = query_url.clone();
        encoded.query_pairs_mut().clear().extend_pairs(
            values
                .iter()
                .map(|(key, value)| (key.as_ref(), value.as_ref())),
        );
        if let Some(query) = encoded.query() {
            path.push('?');
            path.push_str(query);
        }
    }
    let mut request = target
        .bound_request(method, &path, instance)?
        .timeout(Duration::from_secs(60));
    if !data.is_null() {
        request = request.json(&data);
    }
    if let Some(trace) = headers.get("x-agent2ssh-trace-id") {
        request = request.header("x-agent2ssh-trace-id", trace);
    }
    registration.still_selects(&target)?;
    let uncertain = || {
        if is_write {
            coded(StatusCode::BAD_GATEWAY, "remote_service_receipt_unknown",
              "The selected service did not return a receipt. Refresh its current state before editing again.")
        } else {
            transport_failed()
        }
    };
    let response = request.send().await.map_err(|_| uncertain())?;
    http_response(response).await.map_err(|_| uncertain())
}

fn trust_required() -> Failure {
    coded(StatusCode::FORBIDDEN, "remote_service_transport_required",
          "Use HTTPS, a loopback connection, or manage credentials and environments on the service device.")
}

pub(super) fn require_bound_admin(auth: &AuthContext, headers: &HeaderMap) -> Result<(), Failure> {
    require_admin(auth)?;
    if headers
        .get(INSTANCE_HEADER)
        .and_then(|raw| raw.to_str().ok())
        .and_then(|raw| Uuid::parse_str(raw).ok())
        != Some(*APPROVAL_INSTANCE)
    {
        return Err(binding_changed());
    }
    Ok(())
}

fn environment_error(error: EditError) -> Failure {
    // The registry's field validator excludes prelude bodies and variable
    // values from diagnostics. Parse errors can contain full TOML lines.
    if let EditError::Definition(ref message) = error {
        return coded(StatusCode::BAD_REQUEST, error.code(), message);
    }
    let (status, message) = match error {
        EditError::Conflict => (StatusCode::CONFLICT, "The service environment file changed. Refresh before editing."),
        EditError::Invalid(_) | EditError::Definition(_) => (StatusCode::BAD_REQUEST, "Invalid environment definition or environment file. Check the fields and the selected service's configuration."),
        EditError::ProfileChanged => (StatusCode::CONFLICT, "The service profile changed."),
        EditError::File(_) => (StatusCode::INTERNAL_SERVER_ERROR, "The service could not access environments.toml."),
    };
    coded(status, error.code(), message)
}

pub(crate) async fn environment_snapshot(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
) -> Result<Json<RemoteSnapshot>, Failure> {
    require_bound_admin(&auth, &headers)?;
    super::super::run_management(|| {
        editor::edit_remote(None, false)
            .map(Json)
            .map_err(environment_error)
    })
    .await
}

pub(crate) async fn environment_preview(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    Json(edit): Json<RemoteEdit>,
) -> Result<Json<RemoteSnapshot>, Failure> {
    require_bound_admin(&auth, &headers)?;
    change_environment(edit, true).await
}

pub(crate) async fn environment_write(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    Json(edit): Json<RemoteEdit>,
) -> Result<Json<RemoteSnapshot>, Failure> {
    require_bound_admin(&auth, &headers)?;
    change_environment(edit, false).await
}

async fn change_environment(
    edit: RemoteEdit,
    preview: bool,
) -> Result<Json<RemoteSnapshot>, Failure> {
    if matches!(edit.request, editor::Request::Snapshot) {
        return Err(err(StatusCode::BAD_REQUEST, "Expected an environment edit"));
    }
    super::super::run_management(move || {
        editor::edit_remote(Some(edit), preview)
            .map(Json)
            .map_err(environment_error)
    })
    .await
}

pub(crate) async fn netcatty(
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    Json(body): Json<super::super::NetcattyImportBody>,
) -> Result<Json<super::super::ImportReport>, Failure> {
    require_bound_admin(&auth, &headers)?;
    validate_import(&body)?;
    super::super::import_netcatty(Extension(auth), Json(body)).await.map_err(|failure| {
        if failure.1.0.code.as_deref() == Some("import_plan_changed") { return failure; }
        coded(failure.0, "remote_netcatty_unavailable", "The selected service could not read or import this backup. Check its path, Netcatty credential access and Agent2SSH credential store on that device.")
    })
}
