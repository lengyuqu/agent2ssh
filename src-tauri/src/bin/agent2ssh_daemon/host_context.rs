//! Host metadata on the selected service only. Neither listing nor writes
//! open an SSH channel. Reads and receipts obey the same visibility checks.
use super::{
    host_privileges::LocalManagement, redacted_json, remote_workflow, AuthContext, REQUEST_COUNT,
};
use agent2ssh::{
    host_context::{
        identity::{LockedView, StoreView},
        memory::LocalMemory,
        profile::LocalProfiles,
        HostContextErrorCode as Code, *,
    },
    remote::check_daemon_scope,
};
use axum::{
    extract::{rejection::JsonRejection, Extension},
    http::{HeaderMap, StatusCode},
    Json,
};
use serde::Deserialize;
use std::{collections::HashSet, sync::atomic::Ordering};

type Failure = (StatusCode, Json<HostContextFailure>);
type Reply<T> = Result<Json<T>, Failure>;
fn reject(error: HostContextError) -> Failure {
    (
        StatusCode::from_u16(error.code.http_status()).expect("known HTTP status"),
        Json(HostContextFailure { error }),
    )
}
pub(super) fn stale_instance() -> Failure {
    reject(Code::BindingConflict.into())
}
fn bad_body((status, _): (StatusCode, Json<super::ErrorBody>)) -> Failure {
    let code = if status == StatusCode::PAYLOAD_TOO_LARGE {
        Code::LimitExceeded
    } else {
        Code::InvalidRequest
    };
    (status, Json(HostContextFailure { error: code.into() }))
}
fn nonempty(values: &[&str]) -> HostContextResult<()> {
    if values.iter().any(|v| v.trim().is_empty()) {
        Err(Code::InvalidRequest.into())
    } else {
        Ok(())
    }
}

struct Access {
    view: LockedView,
    subject: WriteSubject,
    visible: HashSet<String>,
}
impl Access {
    fn profiles(&self) -> LocalProfiles<'_> {
        LocalProfiles(StoreView::Locked(&self.view))
    }
    fn memory(&self) -> LocalMemory<'_> {
        LocalMemory(StoreView::Locked(&self.view))
    }

    fn check(&self, host: &str) -> HostContextResult<()> {
        nonempty(&[host])?;
        if !self.visible.contains(host) {
            return Err(Code::NotFound.into());
        }
        Ok(())
    }
    fn bound(&self, host: &str, binding: &str) -> HostContextResult<ConnectionBinding> {
        self.check(host)?;
        nonempty(&[binding])?;
        self.view.resolve_bound(host, binding)
    }
}

async fn perform<T: Send + 'static>(
    local: LocalManagement,
    auth: AuthContext,
    headers: HeaderMap,
    operation: &'static str,
    run: impl FnOnce(Access) -> HostContextResult<T> + Send + 'static,
) -> Reply<T> {
    REQUEST_COUNT.fetch_add(1, Ordering::Relaxed);
    if !local.0 {
        return Err(reject(Code::Unsupported.into()));
    }
    let desktop = headers.contains_key(remote_workflow::INSTANCE_HEADER);
    if desktop || matches!(operation, "pin" | "route_review" | "route_confirm") {
        remote_workflow::service_management::require_bound_admin(&auth, &headers).map_err(
            |(status, _)| {
                (
                    status,
                    Json(HostContextFailure {
                        error: if status == StatusCode::CONFLICT {
                            Code::BindingConflict
                        } else {
                            Code::Forbidden
                        }
                        .into(),
                    }),
                )
            },
        )?;
    }
    tokio::task::spawn_blocking(move || {
        let subject = WriteSubject(hex::encode(auth.principal));
        let permission = format!("host-context {operation}");
        let view = if operation == "route_confirm" {
            LockedView::for_route_confirmation()?
        } else {
            LockedView::open()?
        };
        let visible = view
            .visible_aliases(|name, tags, ai_allowed| {
                (desktop || ai_allowed)
                    && check_daemon_scope(&auth.scope, name, tags, &permission).is_ok()
            })
            .collect();
        run(Access {
            view,
            subject,
            visible,
        })
    })
    .await
    .map_err(|_| reject(Code::DataUnavailable.into()))?
    .map(Json)
    .map_err(reject)
}

fn batch(hosts: Vec<String>, access: Access) -> HostContextResult<HostSummariesResponse> {
    let mut seen = HashSet::new();
    let hosts: Vec<_> = hosts
        .into_iter()
        .filter(|h| access.visible.contains(h) && seen.insert(h.clone()))
        .collect();
    if hosts.is_empty() {
        return Ok(HostSummariesResponse { hosts: vec![] });
    }
    let bindings = access.view.resolve_many(&hosts);
    let active: Vec<_> = bindings
        .iter()
        .filter_map(|b| b.as_ref().ok().cloned())
        .collect();
    let profiles = access.profiles().summaries(&active);
    let memories = access.memory().summaries(&active);
    let mut index = 0;
    let mut rows = Vec::with_capacity(hosts.len());
    for (host, binding) in hosts.into_iter().zip(bindings) {
        let (profile, memory) = match binding {
            Err(error) => (Err(error.clone()), Err(error)),
            Ok(_) => {
                let profile = profiles
                    .as_ref()
                    .map(|items| items[index])
                    .map_err(Clone::clone);
                let memory = memories
                    .as_ref()
                    .map(|items| items[index])
                    .map_err(Clone::clone);
                index += 1;
                (profile, memory)
            }
        };
        rows.push(HostSummary {
            host,
            profile: profile.as_ref().ok().copied(),
            profile_error: profile.err(),
            memory: memory.as_ref().ok().copied(),
            memory_error: memory.err(),
        });
    }
    Ok(HostSummariesResponse { hosts: rows })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct PinRequest {
    host: String,
    binding: String,
    entry_id: String,
    expected_revision: String,
    request_id: String,
    pinned: bool,
}

pub(super) async fn summaries(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<HostSummariesRequest>, JsonRejection>,
) -> Reply<HostSummariesResponse> {
    let Json(body) = redacted_json(body, "invalid host context request").map_err(bad_body)?;
    perform(local, auth, headers, "summaries", move |access| {
        batch(body.hosts, access)
    })
    .await
}

pub(super) async fn host_info(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<HostInfoRequest>, JsonRejection>,
) -> Reply<HostInfoResponse> {
    let Json(body) = redacted_json(body, "invalid host context request").map_err(bad_body)?;
    perform(local, auth, headers, "host_info", move |access| {
        access.check(&body.host)?;
        let connection = access.view.resolve_binding(&body.host)?;
        let profile = access.profiles().read_profile(&connection);
        let memory = access.memory().memory_summary(&connection);
        let (profile, profile_error) = match profile {
            Ok(p) => (Some(p), None),
            Err(e) => (None, Some(e)),
        };
        Ok(HostInfoResponse {
            host: body.host,
            binding: connection.binding,
            profile,
            profile_error,
            memory: memory.as_ref().ok().copied(),
            memory_error: memory.err(),
        })
    })
    .await
}

pub(super) async fn profile_patch(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<HostProfilePatchRequest>, JsonRejection>,
) -> Reply<HostProfilePatchResponse> {
    let Json(body) = redacted_json(body, "invalid host context request").map_err(bad_body)?;
    perform(local, auth, headers, "profile_patch", move |access| {
        body.validate()?;
        let c = access.bound(&body.host, &body.binding)?;
        access.profiles().patch_profile(&access.subject, &c, &body)
    })
    .await
}

pub(super) async fn memory_search(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<MemorySearchRequest>, JsonRejection>,
) -> Reply<MemorySearchResponse> {
    let Json(body) = redacted_json(body, "invalid host context request").map_err(bad_body)?;
    perform(local, auth, headers, "memory_search", move |access| {
        body.validate()?;
        let c = access.bound(&body.host, &body.binding)?;
        access
            .memory()
            .search_for_subject(&access.subject, &c, &body)
    })
    .await
}

pub(super) async fn memory_read(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<MemoryReadRequest>, JsonRejection>,
) -> Reply<MemoryEntry> {
    let Json(body) = redacted_json(body, "invalid host context request").map_err(bad_body)?;
    perform(local, auth, headers, "memory_read", move |access| {
        nonempty(&[&body.entry_id])?;
        if let Some(revision) = &body.revision {
            nonempty(&[revision])?;
        }
        let c = access.bound(&body.host, &body.binding)?;
        access.memory().read_memory(&c, &body)
    })
    .await
}

pub(super) async fn memory_write(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<HostMemoryWriteRequest>, JsonRejection>,
) -> Reply<MemoryWriteReceipt> {
    let Json(body) = redacted_json(body, "invalid host context request").map_err(bad_body)?;
    perform(local, auth, headers, "memory_write", move |access| {
        body.validate()?;
        let c = access.bound(body.host(), body.binding())?;
        access.memory().write_memory(&access.subject, &c, &body)
    })
    .await
}

pub(super) async fn memory_history(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<MemoryHistoryRequest>, JsonRejection>,
) -> Reply<MemoryHistoryResponse> {
    let Json(body) = redacted_json(body, "invalid host context request").map_err(bad_body)?;
    perform(local, auth, headers, "memory_history", move |access| {
        body.validate()?;
        let c = access.bound(&body.host, &body.binding)?;
        access
            .memory()
            .history_for_subject(&access.subject, &c, &body)
    })
    .await
}

pub(super) async fn receipt_lookup(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<ReceiptLookupRequest>, JsonRejection>,
) -> Reply<WriteReceipt> {
    let Json(body) = redacted_json(body, "invalid host context request").map_err(bad_body)?;
    perform(local, auth, headers, "receipt_lookup", move |access| {
        access.check(&body.host)?;
        nonempty(&[&body.request_id])?;
        // A visible alias may be awaiting review after a restore. Without
        // a confirmed binding we cannot establish the original write outcome.
        let c = access
            .view
            .resolve_binding(&body.host)
            .map_err(|_| Code::ResultUnknown)?;
        match body.operation {
            WriteOperation::ProfilePatch => {
                access.profiles().lookup_receipt(&access.subject, &c, &body)
            }
            WriteOperation::MemoryWrite => {
                access.memory().lookup_receipt(&access.subject, &c, &body)
            }
        }
    })
    .await
}

pub(super) async fn pin(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<PinRequest>, JsonRejection>,
) -> Reply<MemoryWriteReceipt> {
    let Json(body) = redacted_json(body, "invalid host context request").map_err(bad_body)?;
    perform(local, auth, headers, "pin", move |access| {
        nonempty(&[&body.entry_id, &body.request_id, &body.expected_revision])?;
        let c = access.bound(&body.host, &body.binding)?;
        access.memory().set_memory_pin(
            &access.subject,
            &c,
            &MemoryPinChange {
                entry_id: body.entry_id,
                request_id: body.request_id,
                expected_revision: body.expected_revision,
                pinned: body.pinned,
            },
        )
    })
    .await
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ConfirmRequest {
    host: String,
    review_token: String,
}

pub(super) async fn route_review(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<HostInfoRequest>, JsonRejection>,
) -> Reply<serde_json::Value> {
    let Json(body) = redacted_json(body, "invalid route review").map_err(bad_body)?;
    perform(local, auth, headers, "route_review", move |access| {
        access.check(&body.host)?;
        let (review_token, route) = access.view.review_route(&body.host)?;
        Ok(serde_json::json!({"host":body.host,"review_token":review_token,"route":route}))
    })
    .await
}

pub(super) async fn route_confirm(
    Extension(local): Extension<LocalManagement>,
    Extension(auth): Extension<AuthContext>,
    headers: HeaderMap,
    body: Result<Json<ConfirmRequest>, JsonRejection>,
) -> Reply<serde_json::Value> {
    let Json(body) = redacted_json(body, "invalid route confirmation").map_err(bad_body)?;
    perform(local, auth, headers, "route_confirm", move |mut access| {
        access.check(&body.host)?;
        nonempty(&[&body.review_token])?;
        let c = access.view.confirm_route(&body.host, &body.review_token)?;
        Ok(serde_json::json!({"host":body.host,"binding":c.binding}))
    })
    .await
}
