use agent2ssh::remote::{load_scoped_daemon_tokens, resolve_scoped_daemon_token, DaemonScope};
use axum::{
    extract::State,
    http::{HeaderMap, StatusCode},
    response::IntoResponse,
    Json,
};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

use super::{err, AppState, ErrorBody};

#[derive(Clone)]
pub(super) struct AuthContext {
    pub(super) scope: Option<DaemonScope>,
    /// One-way identity of the exact bearer token that opened the resource.
    pub(super) principal: [u8; 32],
}

pub(super) fn token_principal(token: &str) -> [u8; 32] {
    Sha256::digest(token.as_bytes()).into()
}

#[cfg(test)]
pub(super) fn check_auth(
    state: &AppState,
    headers: &HeaderMap,
) -> Result<AuthContext, (StatusCode, Json<ErrorBody>)> {
    let token = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .unwrap_or("");
    authenticate_token(state, token)
}

/// Authenticate a raw bearer token (admin or scoped). The HTTP middleware calls
/// this once and stores the resulting context in request extensions for
/// handlers that need scoped authorization.
fn authenticate_token(
    state: &AppState,
    token: &str,
) -> Result<AuthContext, (StatusCode, Json<ErrorBody>)> {
    if token_matches(token, &state.token) {
        return Ok(AuthContext {
            scope: None,
            principal: token_principal(token),
        });
    }

    let scoped_tokens = load_scoped_daemon_tokens().map_err(|e| {
        err(
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("failed to load scoped daemon tokens: {e}"),
        )
    })?;
    for scoped in scoped_tokens {
        let Some(expected) = resolve_scoped_daemon_token(&scoped) else {
            continue;
        };
        if token_matches(token, &expected) {
            return Ok(AuthContext {
                scope: scoped.scope.clone(),
                principal: token_principal(token),
            });
        }
    }

    tracing::warn!("failed authentication attempt");
    Err((
        StatusCode::UNAUTHORIZED,
        Json(ErrorBody {
            error: "unauthorized".into(),
            ..ErrorBody::default()
        }),
    ))
}

/// Compare a presented token against the expected secret in constant time.
///
/// Uses `subtle::ConstantTimeEq` so the comparison does not short-circuit on the
/// first differing byte, removing the timing side channel that a naive `==`
/// (or `String`/`&str` equality) would expose to an attacker who can measure
/// response latency. An empty/whitespace-only `expected` never matches (an
/// unconfigured token must not be guessable with an empty bearer).
pub(super) fn token_matches(candidate: &str, expected: &str) -> bool {
    if expected.trim().is_empty() {
        return false;
    }
    // `ConstantTimeEq` for byte slices returns 0 when the lengths differ; the
    // length check itself is not secret-dependent (the attacker controls the
    // candidate length), so the only data-dependent work — the byte compare —
    // stays constant time.
    candidate.as_bytes().ct_eq(expected.as_bytes()).unwrap_u8() == 1
}

/// Routes that intentionally require no bearer token: the redirect root, the web
/// console HTML, and the liveness/metrics probes. Matched exactly so authed
/// siblings (e.g. `/metrics/trend`) are not accidentally exposed.
pub(super) fn is_public_path(path: &str) -> bool {
    matches!(path, "/" | "/console" | "/health" | "/metrics")
}

/// Routes that may authenticate via `?token=`: only the WebSocket upgrades,
/// because browsers cannot attach an `Authorization` header to those. Anywhere
/// else a URL token would leak into proxy logs, browser history and referrers
/// for no benefit, so it is ignored.
pub(super) fn accepts_query_token(path: &str) -> bool {
    matches!(path, "/terminal" | "/exec/stream")
}

pub(super) fn bearer_token(headers: &HeaderMap) -> Option<String> {
    headers
        .get("authorization")
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .map(str::to_string)
}

/// Extracts a `token` query parameter, used by browser WebSocket/SSE handshakes
/// that cannot set an `Authorization` header.
pub(super) fn query_token(uri: &axum::http::Uri) -> Option<String> {
    axum::extract::Query::<std::collections::HashMap<String, String>>::try_from_uri(uri)
        .ok()
        .and_then(|query| query.0.get("token").cloned())
}

/// Central authentication gate. Every request to a non-public route must present
/// a valid admin or scoped token (via `Authorization: Bearer`, or a `?token=`
/// query parameter on the WebSocket routes only); otherwise it is rejected with 401 before reaching any
/// handler. The resolved `AuthContext` is inserted into request extensions so
/// handlers can perform per-target scope authorization without re-reading token
/// storage.
pub(super) async fn auth_middleware(
    State(state): State<AppState>,
    request: axum::extract::Request,
    next: axum::middleware::Next,
) -> axum::response::Response {
    if is_public_path(request.uri().path()) {
        return next.run(request).await;
    }
    let token = bearer_token(request.headers())
        .or_else(|| {
            accepts_query_token(request.uri().path())
                .then(|| query_token(request.uri()))
                .flatten()
        })
        .unwrap_or_default();
    match authenticate_token(&state, &token) {
        Ok(auth) => {
            let path = request.uri().path();
            let proxy = (path.starts_with("/daemons/") && path != "/daemons/localhost/exec")
                || path.starts_with("/remote-workflow/");
            let mut request = request;
            request.extensions_mut().insert(auth.clone());
            let response = agent2ssh::store::with_exec_audit_context(
                agent2ssh::store::ExecAuditContext::new(None),
                next.run(request),
            )
            .await;
            if proxy {
                response
            } else {
                decorate_host_error(response, &auth).await
            }
        }
        Err(rejection) => rejection.into_response(),
    }
}

/// Decorate only small JSON failures. Never read or rewrite streaming
/// responses or large partial-output errors. This central boundary has the
/// caller's authenticated scope and never returns aliases outside it.
async fn decorate_host_error(
    response: axum::response::Response,
    auth: &AuthContext,
) -> axum::response::Response {
    use axum::body::{Body, HttpBody};
    use serde_json::Value;
    if !response.status().is_client_error()
        || !response
            .headers()
            .get(axum::http::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|value| value.starts_with("application/json"))
        || !response
            .body()
            .size_hint()
            .exact()
            .is_some_and(|size| size <= 32 * 1024)
    {
        return response;
    }
    let (mut parts, body) = response.into_parts();
    let bytes = match axum::body::to_bytes(body, 32 * 1024).await {
        Ok(bytes) => bytes,
        Err(error) => return super::err(StatusCode::INTERNAL_SERVER_ERROR, error).into_response(),
    };
    if let Ok(mut value) = serde_json::from_slice::<Value>(&bytes) {
        let code = value["code"].as_str();
        let message = value["error"].as_str().unwrap_or_default();
        if value["timed_out"] != true
            && agent2ssh::host_suggestions::is_host_not_found(code, message)
        {
            if let Some(requested) = agent2ssh::host_suggestions::alias_from_error(message) {
                let names = agent2ssh::list_hosts_core()
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|host| {
                        auth.scope.as_ref().is_none_or(|scope| {
                            agent2ssh::remote::daemon_scope_allows_host(
                                scope, &host.name, &host.tags,
                            )
                        })
                    })
                    .map(|host| host.name);
                let suggestions = agent2ssh::host_suggestions::suggest_host_names(requested, names);
                value["code"] = serde_json::json!("host_not_found");
                if !value["details"].is_object() {
                    value["details"] = serde_json::json!({});
                }
                value["details"]["host_suggestions"] = serde_json::json!(suggestions);
                if let Ok(encoded) = serde_json::to_vec(&value) {
                    parts.headers.remove(axum::http::header::CONTENT_LENGTH);
                    return axum::response::Response::from_parts(parts, Body::from(encoded));
                }
            }
        }
    }
    axum::response::Response::from_parts(parts, Body::from(bytes))
}

#[cfg(test)]
mod tests {
    use super::{accepts_query_token, token_matches};

    #[test]
    fn query_token_is_limited_to_websocket_routes() {
        assert!(accepts_query_token("/terminal"));
        assert!(accepts_query_token("/exec/stream"));
        assert!(!accepts_query_token("/hosts"));
        assert!(!accepts_query_token("/exec"));
        assert!(!accepts_query_token("/events/stream"));
        assert!(!accepts_query_token("/terminal/broadcast"));
    }

    #[test]
    fn token_matches_exact() {
        assert!(token_matches("s3cret-token", "s3cret-token"));
    }

    #[test]
    fn token_matches_rejects_wrong() {
        assert!(!token_matches("s3cret-tokeX", "s3cret-token"));
        assert!(!token_matches("s3cret-toke", "s3cret-token")); // prefix, shorter
        assert!(!token_matches("s3cret-token-extra", "s3cret-token")); // longer
        assert!(!token_matches("", "s3cret-token"));
    }

    #[test]
    fn token_matches_empty_expected_never_matches() {
        // An unconfigured/whitespace-only token must not be guessable, including
        // with an empty bearer.
        assert!(!token_matches("", ""));
        assert!(!token_matches("   ", "   "));
        assert!(!token_matches("anything", ""));
    }
}
