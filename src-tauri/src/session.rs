use anyhow::{anyhow, Context, Result};
use std::{
    collections::HashMap,
    sync::{mpsc, Arc, Mutex as StdMutex},
    time::{Duration, Instant},
};
use tokio::sync::Mutex;
use uuid::Uuid;

use crate::{
    app_state::app_state,
    embedded_ssh::{spawn_terminal_bound, TerminalCommand, TerminalEvent},
    route_binding::{validate_routes, ExpectedRoute},
    store::{ensure_config_dir, load_config},
    types::HostProfile,
};

const DEFAULT_SESSION_COLS: u32 = 80;
const DEFAULT_SESSION_ROWS: u32 = 24;
const SESSION_OPEN_PROBE_TIMEOUT: Duration = Duration::from_secs(10);
const SESSION_READ_QUIET_PERIOD: Duration = Duration::from_millis(200);
/// Hard cap on concurrent PTY sessions to prevent unbounded thread growth
/// (each session spawns a dedicated OS thread in `spawn_terminal`). Override
/// with `AGENT2SSH_MAX_SESSIONS` env var; 0 = unlimited (testing only).
const MAX_SESSIONS_DEFAULT: usize = 64;

pub struct SessionHandle {
    pub id: Uuid,
    pub host: String,
    pub tx: mpsc::Sender<TerminalCommand>,
    pub rx: mpsc::Receiver<TerminalEvent>,
    pub pending_output: Vec<u8>,
    pub connected: bool,
    pub closed: bool,
}

// Process-local session store, now delegated to the centralized AppState
// (P2 #5). The accessor function remains for backward compatibility — it
// returns a reference to the Mutex inside AppState, which is stable for the
// process lifetime since AppState is held in a OnceLock.
fn sessions() -> &'static Mutex<HashMap<Uuid, Arc<StdMutex<SessionHandle>>>> {
    &app_state().sessions
}

/// Resolve the global concurrent PTY session cap. Reads
/// `AGENT2SSH_MAX_SESSIONS` once per call (cheap) so a runtime change is
/// picked up without restart. `0` means unlimited — intended for tests.
fn max_sessions() -> usize {
    match std::env::var("AGENT2SSH_MAX_SESSIONS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
    {
        Some(n) => n,
        None => MAX_SESSIONS_DEFAULT,
    }
}

pub fn resolve_host(name: &str) -> Result<HostProfile> {
    load_config()?
        .hosts
        .into_iter()
        .find(|h| h.name == name)
        .ok_or_else(|| {
            crate::host_suggestions::UnknownHost {
                name: name.to_owned(),
            }
            .into()
        })
}

fn apply_session_event(handle: &mut SessionHandle, event: TerminalEvent) -> Result<()> {
    match event {
        TerminalEvent::Connected(_) => {
            handle.connected = true;
            Ok(())
        }
        TerminalEvent::Output(data) => {
            handle.pending_output.extend_from_slice(&data);
            Ok(())
        }
        TerminalEvent::Error(error) => {
            handle.closed = true;
            Err(anyhow!("session error: {error}"))
        }
        TerminalEvent::Closed => {
            handle.closed = true;
            Ok(())
        }
    }
}

fn probe_session_open(handle: &mut SessionHandle) -> Result<()> {
    let deadline = Instant::now() + SESSION_OPEN_PROBE_TIMEOUT;
    while Instant::now() < deadline && !handle.connected && !handle.closed {
        let remaining = deadline.saturating_duration_since(Instant::now());
        match handle.rx.recv_timeout(remaining) {
            Ok(event) => apply_session_event(handle, event)?,
            Err(mpsc::RecvTimeoutError::Timeout) => break,
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                handle.closed = true;
                return Err(anyhow!("session worker disconnected during open"));
            }
        }
    }

    while let Ok(event) = handle.rx.try_recv() {
        apply_session_event(handle, event)?;
    }

    if handle.closed && !handle.connected {
        return Err(anyhow!("session closed during open"));
    }

    Ok(())
}

pub async fn session_open_core(host_name: &str) -> Result<Uuid> {
    session_open_core_with_route(host_name, None).await
}

pub async fn session_open_core_with_route(
    host_name: &str,
    expected: Option<ExpectedRoute>,
) -> Result<Uuid> {
    ensure_config_dir()?;

    // Enforce a global concurrent session cap to prevent unbounded thread
    // growth from leaky MCP/daemon clients that open sessions without closing.
    // We check the count again after probe (before insert) because the probe
    // runs on a blocking task and another caller may have inserted a session
    // in the meantime — closing the TOCTOU window between the pre-check and
    // the actual insert.
    let max = max_sessions();
    if max > 0 {
        let current = sessions().lock().await.len();
        if current >= max {
            return Err(anyhow!(
                "session limit reached: {current} active (max {max}); close an existing session or raise AGENT2SSH_MAX_SESSIONS"
            ));
        }
    }

    let snapshot = if let Some(expected) = expected {
        let config = load_config()?;
        validate_routes(&config, &[host_name.to_string()], &[expected])?;
        Some(config)
    } else {
        None
    };
    let host = match &snapshot {
        Some(config) => config
            .hosts
            .iter()
            .find(|host| host.name == host_name)
            .cloned()
            .context("route target missing")?,
        None => resolve_host(host_name)?,
    };
    let (tx, rx) = spawn_terminal_bound(
        host,
        DEFAULT_SESSION_COLS,
        DEFAULT_SESSION_ROWS,
        None,
        snapshot,
    );
    let id = Uuid::new_v4();

    // Reserve a lifecycle entry before creating the resource. If
    // anything fails before activation, the reservation's Drop impl
    // marks it Closed, preventing orphaned Pending entries.
    let lifecycle = crate::app_state::lifecycle();
    let reservation = crate::lifecycle::LifecycleRegistry::reserve(
        &lifecycle,
        &id.to_string(),
        crate::app_state::ResourceKind::SshSession,
        crate::app_state::ResourceOwner::Headless(uuid::Uuid::new_v4()),
    )
    .map_err(|e| anyhow!("lifecycle reserve failed: {e}"))?;

    let mut handle = SessionHandle {
        id,
        host: host_name.to_string(),
        tx,
        rx,
        pending_output: Vec::new(),
        connected: false,
        closed: false,
    };

    // probe_session_open uses sync mpsc::recv_timeout (up to 10s). Run it on a
    // blocking task so we don't stall a tokio worker thread on slow SSH connect.
    let probe_result = tokio::task::spawn_blocking(move || {
        let result = probe_session_open(&mut handle);
        (result, handle)
    })
    .await
    .map_err(|e| anyhow!("session probe task failed: {e}"))?;

    handle = probe_result.1;
    probe_result.0.inspect_err(|_| {
        // probe failed — reservation will be dropped, marking the
        // lifecycle entry as Closed automatically.
        let _ = lifecycle.lock().unwrap().close(&id.to_string(), None);
    })?;

    // Session is ready — activate the lifecycle entry.
    reservation
        .activate()
        .map_err(|e| anyhow!("lifecycle activate failed: {e}"))?;

    // Re-check the cap under the lock right before insert. The probe ran on a
    // blocking task; another caller may have inserted a session in the
    // meantime. If we're now over the limit, drop the reservation and refuse.
    {
        let mut store = sessions().lock().await;
        if max > 0 && store.len() >= max {
            // Send Close so the terminal thread exits promptly instead of
            // blocking on channel.read() until the SSH server times out.
            // The thread is in non-blocking mode, so it picks this up within
            // ~10ms. The `Close` command is what closes the channel; dropping
            // the handle does **not** — it only drops this end of both queues,
            // and `run_terminal`'s loop reads a closed command queue as "no
            // commands this round", not as an exit. What actually stops the
            // thread after a drop is the event sender failing on the next
            // remote output, which a silent session never produces. So if the
            // send below fails, the thread is already gone; do not rely on the
            // drop for anything else.
            let _ = handle.tx.send(TerminalCommand::Close);
            let _ = lifecycle.lock().unwrap().close(&id.to_string(), None);
            return Err(anyhow!(
                "session limit reached: {} active (max {max}); close an existing session or raise AGENT2SSH_MAX_SESSIONS",
                store.len()
            ));
        }
        store.insert(id, Arc::new(StdMutex::new(handle)));
    }
    Ok(id)
}

pub async fn session_write_core(id: Uuid, input: &str) -> Result<()> {
    let handle = sessions()
        .lock()
        .await
        .get(&id)
        .cloned()
        .ok_or_else(|| anyhow!("unknown session: {id}"))?;
    let handle = handle
        .lock()
        .map_err(|_| anyhow!("session lock poisoned: {id}"))?;
    if handle.closed {
        return Err(anyhow!("session is closed: {id}"));
    }
    handle
        .tx
        .send(TerminalCommand::Input(input.as_bytes().to_vec()))
        .context("failed to write to embedded SSH session")?;
    Ok(())
}

pub async fn session_read_core(id: Uuid, timeout_ms: u64) -> Result<String> {
    session_read_impl(id, timeout_ms, None).await
}

/// Daemon read variant that can finish its blocking worker on shutdown.
pub async fn session_read_core_with_shutdown(
    id: Uuid,
    timeout_ms: u64,
    shutdown: crate::ws_drain::ShutdownToken,
) -> Result<String> {
    session_read_impl(id, timeout_ms, Some(shutdown)).await
}

async fn session_read_impl(
    id: Uuid,
    timeout_ms: u64,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
) -> Result<String> {
    let handle = sessions()
        .lock()
        .await
        .get(&id)
        .cloned()
        .ok_or_else(|| anyhow!("unknown session: {id}"))?;

    tokio::task::spawn_blocking(move || read_session_handle(id, handle, timeout_ms, shutdown))
        .await
        .map_err(|e| anyhow!("session read task failed: {e}"))?
}

fn read_session_handle(
    id: Uuid,
    handle: Arc<StdMutex<SessionHandle>>,
    timeout_ms: u64,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
) -> Result<String> {
    let mut handle = handle
        .lock()
        .map_err(|_| anyhow!("session lock poisoned: {id}"))?;

    let mut output = std::mem::take(&mut handle.pending_output);
    let mut wait = if output.is_empty() {
        Duration::from_millis(timeout_ms)
    } else {
        SESSION_READ_QUIET_PERIOD
    };

    let mut wait_started = Instant::now();
    loop {
        if shutdown
            .as_ref()
            .is_some_and(|token| token.is_cancelled_now())
        {
            // Preserve anything already consumed if the caller is cancelled.
            output.extend_from_slice(&handle.pending_output);
            handle.pending_output = output;
            return Err(anyhow!("session read cancelled during daemon shutdown"));
        }
        let remaining = wait.saturating_sub(wait_started.elapsed());
        let slice = if shutdown.is_some() {
            remaining.min(Duration::from_millis(100))
        } else {
            remaining
        };
        match handle.rx.recv_timeout(slice) {
            Ok(event) => {
                let had_output = matches!(event, TerminalEvent::Output(_));
                apply_session_event(&mut handle, event)?;
                if had_output {
                    output.extend_from_slice(&handle.pending_output);
                    handle.pending_output.clear();
                    wait = SESSION_READ_QUIET_PERIOD;
                } else if handle.closed {
                    output.extend_from_slice(&handle.pending_output);
                    handle.pending_output.clear();
                    break;
                }
                wait_started = Instant::now();
            }
            Err(mpsc::RecvTimeoutError::Timeout) if wait_started.elapsed() >= wait => break,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                handle.closed = true;
                break;
            }
        }
    }

    Ok(String::from_utf8_lossy(&output).into_owned())
}

pub async fn session_close_core(id: Uuid) -> Result<()> {
    let mut store = sessions().lock().await;
    let handle = store
        .remove(&id)
        .ok_or_else(|| anyhow!("unknown session: {id}"))?;
    let handle = handle
        .lock()
        .map_err(|_| anyhow!("session lock poisoned: {id}"))?;
    let _ = handle.tx.send(TerminalCommand::Close);
    // Mark the lifecycle entry as Closed. `close_and_log` reports real
    // bookkeeping failures (e.g. nonce mismatch) to diagnostics instead of
    // silently leaving the registry inconsistent.
    crate::lifecycle::close_and_log(&id.to_string(), None);
    Ok(())
}

pub async fn session_list_core() -> Vec<(Uuid, String)> {
    sessions()
        .lock()
        .await
        .values()
        .filter_map(|h| h.lock().ok().map(|handle| (handle.id, handle.host.clone())))
        .collect()
}

/// Split a session's pending input plus the newly written bytes into whole
/// commands plus whatever trailing fragment is still incomplete.
///
/// This is what makes a fragmented write safe to authorize. A session write can
/// end mid-line, so a caller that authorized only the bytes it just received
/// would let a command be assembled across several writes and then run without
/// ever being approved. Returning complete lines lets `session_write` (desktop)
/// and the daemon's websocket handler authorize each command individually.
///
/// Shared by both surfaces — the splitter was previously duplicated verbatim in
/// `tauri_commands.rs` and `bin/agent2ssh-daemon.rs`, which meant a fix here
/// would have had to be made twice.
pub fn split_completed_session_commands(pending: &str, input: &str) -> (Vec<String>, String) {
    let mut combined = String::with_capacity(pending.len() + input.len());
    combined.push_str(pending);
    combined.push_str(input);

    let mut commands = Vec::new();
    let mut start = 0usize;
    for (idx, ch) in combined.char_indices() {
        if ch == '\n' || ch == '\r' {
            let command = combined[start..idx].trim();
            if !command.is_empty() {
                commands.push(command.to_string());
            }
            start = idx + ch.len_utf8();
        }
    }

    (commands, combined[start..].to_string())
}

#[cfg(test)]
mod tests {
    use super::split_completed_session_commands;

    /// A read with nothing buffered waits out its full timeout, so cancellation
    /// is the only thing that can end it early.
    #[tokio::test]
    async fn shutdown_interrupts_a_blocking_session_read() {
        use std::sync::{mpsc, Arc, Mutex};
        let (command_tx, _command_rx) = mpsc::channel();
        // The sender stays alive: dropping it would end the read as Disconnected.
        let (_event_tx, event_rx) = mpsc::channel();
        let id = uuid::Uuid::new_v4();
        let handle = Arc::new(Mutex::new(super::SessionHandle {
            id,
            host: "test".into(),
            tx: command_tx,
            rx: event_rx,
            pending_output: Vec::new(),
            connected: true,
            closed: false,
        }));
        let shutdown = crate::ws_drain::ShutdownToken::new();
        let worker_token = shutdown.clone();
        let worker_handle = handle.clone();
        let worker = tokio::task::spawn_blocking(move || {
            super::read_session_handle(id, worker_handle, 120_000, Some(worker_token))
        });

        // The read holds the handle lock for its whole duration, so a refused
        // try_lock is the handshake that the worker is inside the read. Waiting
        // on a fixed sleep instead races the loop's own cadence: under load the
        // sleep overshoots and the read finishes before the cancel lands.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        loop {
            let inside = handle.try_lock().is_err();
            if inside {
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "worker never entered the read"
            );
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        }

        shutdown.cancel().await;
        let result = tokio::time::timeout(std::time::Duration::from_secs(2), worker)
            .await
            .expect("worker did not stop")
            .unwrap();
        assert!(result
            .unwrap_err()
            .to_string()
            .contains("cancelled during daemon shutdown"));
        assert!(handle.lock().unwrap().pending_output.is_empty());
    }

    /// Output the read had already taken is put back when it is cancelled.
    /// Cancelling before the read starts pins the restore path without racing
    /// the 200 ms quiet period that a read with buffered output uses.
    #[tokio::test]
    async fn shutdown_restores_output_a_cancelled_read_had_taken() {
        use std::sync::{mpsc, Arc, Mutex};
        let (command_tx, _command_rx) = mpsc::channel();
        let (_event_tx, event_rx) = mpsc::channel();
        let id = uuid::Uuid::new_v4();
        let handle = Arc::new(Mutex::new(super::SessionHandle {
            id,
            host: "test".into(),
            tx: command_tx,
            rx: event_rx,
            pending_output: b"retained".to_vec(),
            connected: true,
            closed: false,
        }));
        let shutdown = crate::ws_drain::ShutdownToken::new();
        shutdown.cancel().await;
        let worker_token = shutdown.clone();
        let worker_handle = handle.clone();
        let result = tokio::task::spawn_blocking(move || {
            super::read_session_handle(id, worker_handle, 120_000, Some(worker_token))
        })
        .await
        .unwrap();
        assert!(result
            .unwrap_err()
            .to_string()
            .contains("cancelled during daemon shutdown"));
        assert_eq!(handle.lock().unwrap().pending_output, b"retained");
    }

    /// A command may be typed in fragments. Each newline must close a command so
    /// the caller can authorize it, and the trailing partial line must come back
    /// as `pending` instead of being treated as runnable.
    #[test]
    fn session_input_splitter_authorizes_fragmented_lines() {
        let (commands, pending) = split_completed_session_commands("rm -rf ", "/\n");
        assert_eq!(commands, vec!["rm -rf /"]);
        assert!(pending.is_empty());

        let (commands, pending) =
            split_completed_session_commands("", "echo one\necho two\rpartial");
        assert_eq!(commands, vec!["echo one", "echo two"]);
        assert_eq!(pending, "partial");
    }
}
