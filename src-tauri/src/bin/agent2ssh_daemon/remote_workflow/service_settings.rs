//! Settings for an explicitly selected daemon. The peer's existing handlers
//! retain ownership of credentials, config snapshots and recording files.
use super::*;

pub(crate) const CAPABILITY: &str = "remote.workflow.service_settings";

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Operation {
    WebDavConfig,
    WebDavTest,
    WebDavPush,
    WebDavPull,
    WebDavRestore,
    SnapshotList,
    SnapshotCreate,
    SnapshotRestore,
    SnapshotDelete,
    RecordingConfig,
    RecordingList,
    RecordingRead,
    RecordingDelete,
    WebhookConfig,
    WebhookStatus,
    WebhookTest,
    RuleList,
    RuleWrite,
    Algorithms,
}

impl Operation {
    pub(super) fn parse(method: &Method, path: &str) -> Option<Self> {
        let mut segments = path.split('/');
        Some(
            match (
                method,
                segments.next()?,
                segments.next(),
                segments.next(),
                segments.next(),
                segments.next(),
            ) {
                (&Method::GET | &Method::PUT, "webdav", Some("config"), None, None, None) => {
                    Self::WebDavConfig
                }
                (&Method::POST, "webdav", Some("test"), None, None, None) => Self::WebDavTest,
                (&Method::POST, "webdav", Some("push"), None, None, None) => Self::WebDavPush,
                (&Method::POST, "webdav", Some("pull"), None, None, None) => Self::WebDavPull,
                (&Method::POST, "webdav", Some("restore"), None, None, None) => Self::WebDavRestore,
                (&Method::GET, "config", Some("snapshots"), None, None, None) => Self::SnapshotList,
                (&Method::POST, "config", Some("snapshots"), None, None, None) => {
                    Self::SnapshotCreate
                }
                (&Method::POST, "config", Some("snapshots"), Some(id), Some("restore"), None)
                    if task_id(id) && !id.is_empty() && !id.contains("..") =>
                {
                    Self::SnapshotRestore
                }
                (&Method::DELETE, "config", Some("snapshots"), Some(id), None, None)
                    if task_id(id) && !id.is_empty() && !id.contains("..") =>
                {
                    Self::SnapshotDelete
                }
                (&Method::GET | &Method::PUT, "recordings", Some("config"), None, None, None) => {
                    Self::RecordingConfig
                }
                (&Method::GET, "recordings", None, None, None, None) => Self::RecordingList,
                (&Method::GET, "recordings", Some(id), None, None, None) if recording_id(id) => {
                    Self::RecordingRead
                }
                (&Method::DELETE, "recordings", Some(id), None, None, None) if recording_id(id) => {
                    Self::RecordingDelete
                }
                (&Method::GET | &Method::PUT, "webhook", Some("config"), None, None, None) => {
                    Self::WebhookConfig
                }
                (&Method::GET, "webhook", Some("status"), None, None, None) => Self::WebhookStatus,
                (&Method::POST, "webhook", Some("test"), None, None, None) => Self::WebhookTest,
                (&Method::GET, "redact" | "highlight", Some("rules"), None, None, None) => {
                    Self::RuleList
                }
                (
                    &Method::POST,
                    "redact" | "highlight",
                    Some("rules"),
                    None | Some("update" | "delete" | "reset"),
                    None,
                    None,
                ) => Self::RuleWrite,
                (
                    &Method::GET | &Method::PUT | &Method::DELETE,
                    "algo",
                    Some("prefs"),
                    None,
                    None,
                    None,
                ) => Self::Algorithms,
                _ => return None,
            },
        )
    }

    fn requires_trusted_transport(self) -> bool {
        !matches!(
            self,
            Self::SnapshotList
                | Self::SnapshotCreate
                | Self::SnapshotRestore
                | Self::SnapshotDelete
                | Self::Algorithms
        )
    }

    fn timeout(self) -> Duration {
        Duration::from_secs(match self {
            Self::WebDavRestore => 120,
            Self::WebDavPush | Self::WebDavPull => 90,
            Self::SnapshotRestore | Self::RecordingRead => 60,
            _ => 45,
        })
    }
}

fn recording_id(id: &str) -> bool {
    Uuid::parse_str(id).is_ok_and(|parsed| parsed.to_string() == id)
}

fn download_id(id: &str) -> bool {
    id.starts_with("download-")
        && id.len() <= 64
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

fn validate_request(
    operation: Operation,
    query: Option<&str>,
    body: &Value,
) -> Result<(), Failure> {
    match (operation, query) {
        (Operation::RecordingDelete, Some("confirm=delete")) => {}
        (Operation::RecordingDelete, _) => {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "Explicit confirm=delete is required",
            ));
        }
        (_, Some(_)) => return Err(err(StatusCode::BAD_REQUEST, "Unexpected settings query")),
        _ => {}
    }
    // The compatibility form of the local routes accepts an empty request.
    // Remote backup jobs must be tied to what the operator confirmed.
    let expected_target = body.get("expected_target").is_some_and(Value::is_object);
    let confirmed_download = body["download_id"].as_str().is_some_and(download_id);
    if (operation == Operation::WebDavPush && !expected_target)
        || (operation == Operation::WebDavRestore && !expected_target && !confirmed_download)
    {
        return Err(coded(
            StatusCode::PRECONDITION_FAILED,
            "remote_webdav_target_required",
            "Confirm the selected service's saved WebDAV target or a downloaded backup first.",
        ));
    }
    Ok(())
}

pub(super) async fn dispatch(
    operation: Operation,
    registration: Registration,
    instance: Uuid,
    method: Method,
    path: &str,
    query: Option<&str>,
    headers: &HeaderMap,
    body: &[u8],
) -> Result<Response, Failure> {
    let target = registration.target()?;
    non_file::require_unrestricted(&target.scope)?;
    if operation.requires_trusted_transport() && !service_management::trusted_transport(&target) {
        return Err(coded(
            StatusCode::FORBIDDEN,
            "remote_service_transport_required",
            "Use HTTPS or connect over loopback to manage these settings.",
        ));
    }
    let access = target.read("/remote-workflow/access", instance).await?;
    match access["service_settings"].as_bool() {
        Some(true) => {}
        Some(false) => {
            return Err(coded(
                StatusCode::FORBIDDEN,
                "remote_workflow_scoped",
                "Remote settings require the unrestricted peer administrator token.",
            ));
        }
        None => {
            return Err(coded(
                StatusCode::PRECONDITION_FAILED,
                "remote_service_settings_unsupported",
                "Update the selected service to manage these settings.",
            ));
        }
    }

    let data = parse_body(body)?;
    validate_request(operation, query, &data)?;
    let path = match query {
        Some("confirm=delete") => format!("/{path}?confirm=delete"),
        _ => format!("/{path}"),
    };
    let mutation = method != Method::GET;
    let mut request = target
        .bound_request(method, &path, instance)?
        .timeout(operation.timeout());
    if !data.is_null() {
        request = request.json(&data);
    }
    if let Some(trace) = headers.get("x-agent2ssh-trace-id") {
        request = request.header("x-agent2ssh-trace-id", trace);
    }
    registration.still_selects(&target)?;
    let missing_receipt = || {
        if mutation {
            coded(
                StatusCode::BAD_GATEWAY,
                "remote_service_receipt_unknown",
                "The selected service did not return a receipt. Refresh its current state before editing again.",
            )
        } else {
            transport_failed()
        }
    };
    let response = request.send().await.map_err(|_| missing_receipt())?;
    let response = http_response(response)
        .await
        .map_err(|_| missing_receipt())?;
    if !mutation {
        registration.still_selects(&target)?;
    }
    Ok(response)
}
