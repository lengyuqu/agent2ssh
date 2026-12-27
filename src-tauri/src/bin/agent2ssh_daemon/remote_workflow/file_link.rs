//! An independent file window can hold an SFTP transport without a PTY.
//! The WebSocket only owns the lifetime. It cannot send shell input or take
//! part in a terminal broadcast. Each file request uses the ordinary guards.
use super::super::{
    register_limited_session_for_command, reject_if_gate_paused, terminal_sftp::Attachment,
    terminal_target, TERMINAL_ROUTE_HEADER,
};
use super::*;
use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine as _};
use std::sync::Arc;

pub(crate) struct Link {
    pub(crate) principal: [u8; 32],
    pub(crate) files: Arc<Attachment>,
}

pub(crate) async fn attach(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    uri: Uri,
    headers: HeaderMap,
    upgrade: WebSocketUpgrade,
) -> Result<Response, Failure> {
    service_management::require_bound_admin(&auth, &headers)?;
    let name = query_host(&uri)?;
    if !headers.contains_key(TERMINAL_ROUTE_HEADER) {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "File browser requires the selected host route",
        ));
    }
    let (host, snapshot) = terminal_target(&name, &headers)?;
    let snapshot = snapshot.ok_or_else(binding_changed)?;
    let source = "native-file-browser";
    reject_if_gate_paused(source, &name, "sftp connect")?;
    let id = register_limited_session_for_command(
        &state,
        Some(&auth),
        source,
        &name,
        &host.tags,
        "sftp connect",
    )
    .await?;
    let failed = state.clone();
    Ok(upgrade.on_failed_upgrade(move |_| {
        tokio::spawn(async move {
            failed.limiter.lock().await.unregister_session(&id);
        });
    }).on_upgrade(move |mut socket| async move {
        let drain = state.drain_registry.register().await;
        let connection = tokio::task::spawn_blocking(move || -> anyhow::Result<_> {
            let identity = agent2ssh::connection::connection_key_for_config(&host, &snapshot)?;
            let session = agent2ssh::embedded_ssh::connect_embedded_ssh_with_config(&host, 15, &snapshot)?;
            let key = session.host_key_hash(agent2ssh::transport::HashType::Sha256)
                .ok_or_else(|| anyhow::anyhow!("No SSH host key"))?;
            let files = Arc::new(Attachment::new(host.redacted_for_transport(), session, identity));
            files.check()?;
            Ok((files, format!("SHA256:{}", STANDARD_NO_PAD.encode(key))))
        });
        let opened = tokio::select! {
            _ = state.shutdown.cancelled() => None,
            _ = socket.next() => None,
            result = connection => Some(result),
        };
        match opened {
            Some(Ok(Ok((files, key)))) => {
                state.file_links.lock().await.insert(id, Link {principal:auth.principal,files:files.clone()});
                state.limiter.lock().await.mark_ready(id);
                let message = json!({"type":"files","id":id,"host":name,"host_key":key});
                if socket.send(ws::Message::Text(message.to_string().into())).await.is_ok() {
                    loop {
                        tokio::select! {
                            _ = state.shutdown.cancelled() => break,
                            msg = socket.next() => match msg {
                                Some(Ok(ws::Message::Ping(_) | ws::Message::Pong(_))) => continue,
                                _ => break,
                            }
                        }
                    }
                }
                state.file_links.lock().await.remove(&id);
                files.close();
            }
            Some(_) => {
                let _ = socket.send(ws::Message::Text(json!({"type":"error","error":"Unable to connect to the selected SSH file target"}).to_string().into())).await;
            }
            None => {}
        }
        state.limiter.lock().await.unregister_session(&id);
        drain.unregister().await;
    }))
}
