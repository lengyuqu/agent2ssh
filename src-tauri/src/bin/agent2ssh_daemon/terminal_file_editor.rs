//! Text editor reads and saves on the same authenticated terminal attachment.
use super::{
    append_operation_audit, err, host_tags, preflight_guarded_request, reject_if_gate_paused,
    require_admin, terminal_sftp, AppState, AuthContext, ErrorBody,
};
use agent2ssh::{
    core::{decode_sftp_write, sftp_read_content_on, sftp_write_content_on},
    route_binding::ExpectedRoute,
    transport::ErrorKind,
    types::{SftpReadRequest, SftpWriteRequest},
};
use anyhow::{anyhow, ensure, Context};
use axum::{
    extract::{Extension, Path, State},
    http::StatusCode,
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};
use uuid::Uuid;

type Failure = (StatusCode, Json<ErrorBody>);
pub(super) const WIRE_LIMIT: usize = 8 * 1024 * 1024;
const SOURCE: &str = "native-remote";

#[derive(Deserialize)]
pub(super) struct EditorBody {
    expected_route: ExpectedRoute,
    #[serde(flatten)]
    request: Edit,
}

#[derive(Deserialize)]
#[serde(tag = "operation", rename_all = "snake_case")]
enum Edit {
    Read {
        #[serde(flatten)]
        request: SftpReadRequest,
    },
    Write {
        expected_canonical_path: String,
        #[serde(flatten)]
        request: SftpWriteRequest,
    },
}

#[derive(Debug, thiserror::Error)]
#[error("the editor attachment is no longer authorized")]
struct Refused(Failure);

fn failure(error: anyhow::Error) -> Failure {
    let error = match error.downcast::<Refused>() {
        Ok(refused) => return refused.0,
        Err(error) => error,
    };
    let message = format!("{error:#}");
    let (status, code) = if message.contains("atomic SFTP publication failed") {
        (StatusCode::BAD_GATEWAY, "sftp_connection_lost")
    } else if message.contains("conflict") || message.contains("changed before replacement") {
        (StatusCode::CONFLICT, "sftp_conflict")
    } else {
        match error.chain().find_map(|cause| {
            cause
                .downcast_ref::<agent2ssh::transport::Error>()
                .map(|error| error.kind())
        }) {
            Some(ErrorKind::SftpStatus(2)) => (StatusCode::NOT_FOUND, "sftp_not_found"),
            Some(ErrorKind::SftpStatus(3)) => (StatusCode::FORBIDDEN, "sftp_permission_denied"),
            _ => (StatusCode::BAD_REQUEST, "sftp_editor_refused"),
        }
    };
    (status, Json(ErrorBody::coded(code, message)))
}

pub(super) async fn handle(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path(terminal): Path<Uuid>,
    Json(body): Json<EditorBody>,
) -> Result<Json<Value>, Failure> {
    require_admin(&auth)?;
    let attachment = terminal_sftp::attachment(&state, &auth, terminal).await?;
    terminal_sftp::client_stream::check_route(&attachment, &body.expected_route)?;
    let (host, path, verb, bytes) = match &body.request {
        Edit::Read { request } => (&request.host, &request.path, "read", None),
        Edit::Write {
            request,
            expected_canonical_path,
        } => {
            if request.append
                || request.expected_sha256.is_none()
                || expected_canonical_path.is_empty()
            {
                return Err(err(
                    StatusCode::BAD_REQUEST,
                    "An editor save requires an existing file and its expected version.",
                ));
            }
            (
                &request.host,
                &request.path,
                "write",
                Some(decode_sftp_write(request).map_err(failure)?),
            )
        }
    };
    if host != &attachment.profile.name {
        return Err(err(
            StatusCode::CONFLICT,
            "The editor host does not match the terminal attachment.",
        ));
    }
    let host = host.clone();
    let command = format!("sftp {verb} {path}");
    let authorized = preflight_guarded_request(
        &state,
        if verb == "write" {
            super::ExecutionClass::SftpWrite
        } else {
            super::ExecutionClass::SftpRead
        },
        &auth,
        &host,
        host_tags(&host),
        SOURCE.into(),
        &command,
        None,
        false,
        None,
        None,
    )
    .await?;
    let drain = state.drain_registry.register().await;
    tokio::spawn(async move {
        let result = tokio::task::spawn_blocking(move || {
            let started = std::time::Instant::now();
            let recheck = || -> anyhow::Result<()> {
                reject_if_gate_paused(&authorized.source, &host, &command).map_err(Refused)?;
                terminal_sftp::client_stream::check_route(&attachment, &body.expected_route)
                    .map_err(Refused)?;
                Ok(())
            };
            let outcome = recheck().and_then(|()| {
                attachment.with_advanced_sftp(|sftp| match (body.request, bytes) {
                    (Edit::Read { request }, None) => {
                        let (_, canonical) =
                            terminal_sftp::client_stream::canonical_path(sftp, &request.path)?;
                        let wire = sftp_read_content_on(sftp, &canonical, &request, 60)?;
                        ensure!(
                            terminal_sftp::client_stream::canonical_path(sftp, &request.path)?.1
                                == canonical,
                            "remote file canonical path conflict"
                        );
                        let mut reply = serde_json::to_value(wire)?;
                        reply["canonical_path"] = json!(canonical);
                        reply["path"] = json!(request.path);
                        Ok(reply)
                    }
                    (
                        Edit::Write {
                            expected_canonical_path,
                            mut request,
                        },
                        Some(bytes),
                    ) => {
                        request.verify = true;
                        let wire = sftp_write_content_on(
                            sftp,
                            &attachment.profile,
                            &request.path,
                            &request,
                            bytes,
                            60,
                            Some(&expected_canonical_path),
                            recheck,
                        )?;
                        serde_json::to_value(wire).context("could not encode editor write receipt")
                    }
                    _ => Err(anyhow!("invalid attached editor request")),
                })
            });
            let error = outcome.as_ref().err().map(|error| format!("{error:#}"));
            append_operation_audit(
                &authorized.source,
                &host,
                &command,
                authorized.risk,
                outcome.is_ok().then_some(0),
                started.elapsed().as_millis(),
                error.as_deref(),
            );
            outcome.map(Json).map_err(failure)
        })
        .await;
        drain.unregister().await;
        result.map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
    })
    .await
    .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
}
