//! Settings for an explicitly selected daemon. The peer's existing handlers
//! retain ownership of credentials, config snapshots and recording files.
use super::*;

pub(crate) const CAPABILITY: &str = "remote.workflow.service_settings";

pub(crate) const EXTENDED: &str = "remote.workflow.extended_settings";

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Operation {
    WebDavConfig,
    WebDavTest,
    WebDavPush,
    WebDavPull,
    WebDavRestore,
    DatasetConfig,
    DatasetRotate,
    DatasetPlan,
    DatasetApply,
    DatasetStatus,
    DatasetOperation,
    DatasetDownload,
    DatasetBackups,
    DatasetUndo,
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
    TeamConfig,
    Templates,
    SshSync,
    Doctor,
    CredentialStatus,
    PendingPrompts,
    PromptAnswer,
    PassphraseCache,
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
                (&Method::GET | &Method::PUT, "webdav", Some("v2"), Some("config"), None, None) => {
                    Self::DatasetConfig
                }
                (&Method::GET, "webdav", Some("v2"), Some("backups"), None, None) => {
                    Self::DatasetBackups
                }
                (&Method::POST, "webdav", Some("v2"), Some("undo"), None, None) => {
                    Self::DatasetUndo
                }
                (&Method::POST, "webdav", Some("v2"), Some("plan"), None, None) => {
                    Self::DatasetPlan
                }
                (&Method::POST, "webdav", Some("v2"), Some("rotate"), None, None) => {
                    Self::DatasetRotate
                }
                (&Method::POST, "webdav", Some("v2"), Some("apply"), None, None) => {
                    Self::DatasetApply
                }
                (&Method::GET, "webdav", Some("v2"), Some("status"), None, None) => {
                    Self::DatasetStatus
                }
                (&Method::GET, "webdav", Some("v2"), Some("operations"), Some(id), None)
                    if Uuid::parse_str(id).is_ok_and(|id| !id.is_nil()) =>
                {
                    Self::DatasetOperation
                }
                (&Method::POST, "webdav", Some("v2"), Some("download"), None, None) => {
                    Self::DatasetDownload
                }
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
                (&Method::GET, "config", Some("export"), None, None, None)
                | (&Method::POST, "config", Some("import"), None | Some("preview"), None, None) => {
                    Self::TeamConfig
                }
                (&Method::GET, "config", Some("templates"), None, None, None)
                | (&Method::POST, "config", Some("templates"), Some("apply"), None, None) => {
                    Self::Templates
                }
                (&Method::GET, "ssh-sync", Some("diff"), None, None, None)
                | (&Method::POST, "ssh-sync", Some("export"), None, None, None) => Self::SshSync,
                (&Method::GET, "doctor", None, None, None, None) => Self::Doctor,
                (&Method::GET, "secrets", Some("status"), None, None, None) => {
                    Self::CredentialStatus
                }
                (&Method::GET, "prompts", Some("pending"), None, None, None) => {
                    Self::PendingPrompts
                }
                (&Method::POST, "prompts", Some("respond"), None, None, None) => Self::PromptAnswer,
                (&Method::DELETE, "passphrase-cache", None, None, None, None) => {
                    Self::PassphraseCache
                }
                (
                    &Method::PUT | &Method::DELETE,
                    "passphrase-cache",
                    Some(host),
                    None,
                    None,
                    None,
                ) if management::stable_segment(host) => Self::PassphraseCache,
                _ => return None,
            },
        )
    }

    fn extended(self) -> bool {
        matches!(
            self,
            Self::TeamConfig
                | Self::Templates
                | Self::SshSync
                | Self::Doctor
                | Self::CredentialStatus
                | Self::PendingPrompts
                | Self::PromptAnswer
                | Self::PassphraseCache
        )
    }

    pub(super) fn dataset_v2(self) -> bool {
        matches!(
            self,
            Self::DatasetConfig
                | Self::DatasetRotate
                | Self::DatasetPlan
                | Self::DatasetApply
                | Self::DatasetStatus
                | Self::DatasetOperation
                | Self::DatasetBackups
                | Self::DatasetUndo
                | Self::DatasetDownload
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
            Self::DatasetApply
            | Self::DatasetBackups
            | Self::DatasetUndo
            | Self::DatasetOperation => 180,
            Self::DatasetPlan | Self::DatasetStatus | Self::DatasetDownload => 90,
            Self::SnapshotRestore | Self::RecordingRead => 60,
            _ => 45,
        })
    }
}

fn recording_id(id: &str) -> bool {
    Uuid::parse_str(id).is_ok_and(|parsed| parsed.to_string() == id)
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
    if matches!(
        operation,
        Operation::WebDavTest
            | Operation::WebDavPush
            | Operation::WebDavPull
            | Operation::WebDavRestore
    ) && !body.get("expected_target").is_some_and(Value::is_object)
    {
        return Err(coded(
            StatusCode::PRECONDITION_FAILED,
            "remote_webdav_target_required",
            "Confirm the selected service's saved WebDAV target first.",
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
    if operation == Operation::DatasetRotate
        || operation == Operation::DatasetConfig && method == Method::PUT
    {
        return Err(coded(
            StatusCode::FORBIDDEN,
            "access_denied",
            "Manage WebDAV V2 credentials through the selected daemon's local management interface.",
        ));
    }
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

    if operation.extended() && access["extended_settings"] != true {
        return Err(coded(
            StatusCode::PRECONDITION_FAILED,
            "remote_settings_upgrade_required",
            "Update the selected service for this operation.",
        ));
    }
    if operation.dataset_v2() && access["webdav_dataset_v2"] != true {
        return Err(coded(
            StatusCode::PRECONDITION_FAILED,
            "unsupported",
            "Update the selected daemon to use WebDAV V2.",
        ));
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
