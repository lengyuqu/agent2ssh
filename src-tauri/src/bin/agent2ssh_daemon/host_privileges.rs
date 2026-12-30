use super::{
    err, redacted_json, remote_workflow, AuthContext, ErrorBody, HostWriteBody, HostWriteIntent,
    REQUEST_COUNT,
};
use agent2ssh::{
    core::{host_privilege_state_core, write_host_with_privilege_core, HostWriteError},
    privilege_contract::{HostPrivilegeStateV1, SuPasswordActionV1},
    types::HostProfile,
};
use axum::{
    extract::{Extension, FromRequest, Request},
    http::{HeaderMap, StatusCode},
    Json,
};
use serde::Deserialize;
use std::sync::atomic::Ordering;
use zeroize::Zeroizing;

#[derive(Clone, Copy)]
pub(super) struct LocalManagement(pub bool);

type Failure = (StatusCode, Json<ErrorBody>);

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StateBody {
    host: String,
}

#[derive(Deserialize)]
struct Replacement(#[serde(deserialize_with = "zeroizing_string")] Zeroizing<String>);

fn zeroizing_string<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Zeroizing<String>, D::Error> {
    String::deserialize(deserializer).map(Zeroizing::new)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WriteBody {
    write: HostWriteBody,
    action: SuPasswordActionV1,
    expected_revision: Option<String>,
    replacement: Option<Replacement>,
}

fn require_management(
    local: LocalManagement,
    auth: &AuthContext,
    headers: &HeaderMap,
) -> Result<(), Failure> {
    if !local.0 {
        return Err(err(
            StatusCode::FORBIDDEN,
            "host credential management requires a loopback daemon",
        ));
    }
    remote_workflow::service_management::require_bound_admin(auth, headers)
}

fn management_error(error: anyhow::Error, unavailable: fn() -> Failure) -> Failure {
    match error.downcast_ref::<HostWriteError>() {
        Some(HostWriteError::Invalid(_)) => err(
            StatusCode::BAD_REQUEST,
            "invalid host credential management request",
        ),
        Some(HostWriteError::Conflict(_)) => {
            err(StatusCode::CONFLICT, "host or credential revision changed")
        }
        Some(HostWriteError::Missing(_)) => err(StatusCode::NOT_FOUND, "host does not exist"),
        None => unavailable(),
    }
}

fn state_unavailable() -> Failure {
    err(
        StatusCode::INTERNAL_SERVER_ERROR,
        "host credential state unavailable",
    )
}

fn write_outcome_unknown() -> Failure {
    (
        StatusCode::INTERNAL_SERVER_ERROR,
        Json(ErrorBody::coded(
            "host_write_outcome_unknown",
            "host credential write outcome unknown; re-read the profile and credential state",
        )),
    )
}

pub(super) async fn state(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    request: Request,
) -> Result<Json<HostPrivilegeStateV1>, Failure> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_management(local, &auth, request.headers())?;
    let Json(body) = redacted_json(
        Json::<StateBody>::from_request(request, &()).await,
        "invalid host credential management request",
    )?;
    tokio::task::spawn_blocking(move || {
        host_privilege_state_core(&body.host)
            .map(Json)
            .map_err(|error| management_error(error, state_unavailable))
    })
    .await
    .map_err(|_| state_unavailable())?
}

pub(super) async fn write(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    request: Request,
) -> Result<Json<HostProfile>, Failure> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    require_management(local, &auth, request.headers())?;
    let Json(body) = redacted_json(
        Json::<WriteBody>::from_request(request, &()).await,
        "invalid host credential management request",
    )?;
    tokio::task::spawn_blocking(move || {
        let original = match (
            body.write.intent,
            body.write.original_name.as_deref(),
            body.write.expected.as_ref(),
            body.expected_revision.as_deref(),
        ) {
            (HostWriteIntent::Create, None, None, None) => None,
            (HostWriteIntent::Update, Some(name), Some(expected), Some(revision))
                if !name.trim().is_empty() && !revision.trim().is_empty() =>
            {
                Some((name, expected, revision))
            }
            _ => {
                return Err(err(
                    StatusCode::BAD_REQUEST,
                    "update requires original_name, expected and expected_revision; create omits them",
                ));
            }
        };
        write_host_with_privilege_core(
            original,
            body.write.host,
            body.action,
            body.replacement.map(|secret| secret.0),
        )
        .map(Json)
        .map_err(|error| management_error(error, write_outcome_unknown))
    })
    .await
    .map_err(|_| write_outcome_unknown())?
}
