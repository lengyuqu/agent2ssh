//! The selected daemon owns the event stream. Forward SSE bytes directly so
//! idle keep-alives, lag notices and frame boundaries survive without buffering
//! an unbounded response in the JSON workflow dispatcher.
use super::*;

pub(crate) const CAPABILITY: &str = "remote.workflow.events";

pub(crate) async fn stream(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    Path((alias, registry, instance)): Path<(String, String, Uuid)>,
    method: Method,
    uri: Uri,
) -> Result<Response, Failure> {
    require_admin(&auth)?;
    if instance == *APPROVAL_INSTANCE {
        return Err(binding_changed());
    }
    if method != Method::GET || uri.query().is_some() {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Select a live event stream without a query",
        ));
    }
    let registration = Registration { alias, registry };
    let target = registration.target()?;
    non_file::check_access(&target, instance).await?;
    registration.still_selects(&target)?;
    let request = target
        .bound_request(Method::GET, "/events/stream", instance)?
        .header(header::ACCEPT, "text/event-stream");
    // Only the handshake has a short deadline. The peer emits SSE keep-alives.
    let response = tokio::time::timeout(Duration::from_secs(8), request.send())
        .await
        .map_err(|_| transport_failed())?
        .map_err(|_| transport_failed())?;
    if response.status() == StatusCode::CONFLICT {
        return Err(binding_changed());
    }
    if response.status() != StatusCode::OK
        || !response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|mime| mime.split(';').next() == Some("text/event-stream"))
    {
        return Err(transport_failed());
    }
    registration.still_selects(&target)?;
    let stream = futures_util::stream::unfold(
        (response, registration, target),
        |(mut response, registration, target)| async move {
            let bytes = tokio::time::timeout(Duration::from_secs(50), response.chunk())
                .await
                .ok()?
                .ok()??;
            // Also runs for keep-alives. Never follow a replacement registration.
            registration.still_selects(&target).ok()?;
            Some((
                Ok::<_, std::convert::Infallible>(bytes),
                (response, registration, target),
            ))
        },
    )
    .take_until(async move { state.shutdown.cancelled().await });
    Ok((
        [
            (header::CONTENT_TYPE, "text/event-stream"),
            (header::CACHE_CONTROL, "no-cache"),
        ],
        axum::body::Body::from_stream(stream),
    )
        .into_response())
}
