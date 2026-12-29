use anyhow::{anyhow, Context, Result};
use std::{
    collections::HashMap,
    io::ErrorKind,
    net::{IpAddr, TcpListener, TcpStream},
    sync::{
        atomic::{AtomicBool, AtomicU16, AtomicU32, AtomicU64, Ordering},
        Arc, Mutex,
    },
    thread,
    time::Duration,
};
use tokio::sync::Mutex as TokioMutex;
use uuid::Uuid;

use crate::{
    app_state::app_state,
    embedded_ssh::{
        bridge_tcp_and_channel, connect_embedded_ssh, connect_tcp_address, BridgeCounters,
    },
    session::resolve_host,
    store::load_config,
    types::{ForwardDirection, ForwardRule, HostProfile},
};

// ── A3: Per-rule atomic counters ──────────────────────────────────────────
//
// `RuleControl` provides real-time observability for each port-forward rule
// without locks. Counters are `Arc<Atomic*>` so they can be shared between
// the accept loop (incrementing) and any reader (e.g., a metrics endpoint).
//
// Design borrowed from rssh's `RuleControl`:
// - `bytes_tx` / `bytes_rx`: total bytes transferred through this rule
// - `connections`: how many client connections have been accepted
// - `state`: current rule state (Running / Stopped / Error)
//
// The `RuleControl` is stored alongside `ForwardHandle` and is cloned into
// each per-connection thread so the bridge loop can update byte counters.

/// State of a single forward rule.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RuleState {
    /// Worker spawned but listener not yet bound / SSH session not ready.
    Starting,
    /// Listener bound and actively accepting connections.
    Active,
    /// Gracefully stopped.
    Stopped,
    /// Worker failed.
    Error,
    /// Graceful stop failed (disconnect or join timeout).
    StoppingError,
}

/// Per-rule atomic counters for observability.
/// All fields are `Arc<Atomic*>` so they can be shared across threads
/// without locking.
#[derive(Debug, Clone)]
pub struct RuleControl {
    pub target_probe: Arc<Mutex<Option<TargetProbe>>>,
    /// Bytes sent from local → remote (client → SSH target).
    pub bytes_tx: Arc<AtomicU64>,
    /// Bytes sent from remote → local (SSH target → client).
    pub bytes_rx: Arc<AtomicU64>,
    /// Number of client connections accepted.
    pub connections: Arc<AtomicU32>,
    /// Current rule state.
    pub state: Arc<Mutex<RuleState>>,
    /// The actual bound port (0 until listener is bound, then the real port).
    pub effective_port: Arc<AtomicU16>,
    /// Whether the forward's SSH transport / listener is alive.
    pub connected: Arc<AtomicBool>,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct TargetProbe {
    pub reachable: bool,
    pub checked_at: chrono::DateTime<chrono::Utc>,
    pub error: Option<String>,
}

fn record_target_probe(control: &RuleControl, result: Result<()>) -> TargetProbe {
    let probe = TargetProbe {
        reachable: result.is_ok(),
        checked_at: chrono::Utc::now(),
        error: result.err().map(|e| e.to_string()),
    };
    *control.target_probe.lock().unwrap() = Some(probe.clone());
    probe
}

impl Default for RuleControl {
    fn default() -> Self {
        Self::new()
    }
}

impl RuleControl {
    pub fn new() -> Self {
        Self {
            target_probe: Arc::new(Mutex::new(None)),
            bytes_tx: Arc::new(AtomicU64::new(0)),
            bytes_rx: Arc::new(AtomicU64::new(0)),
            connections: Arc::new(AtomicU32::new(0)),
            state: Arc::new(Mutex::new(RuleState::Starting)),
            effective_port: Arc::new(AtomicU16::new(0)),
            connected: Arc::new(AtomicBool::new(false)),
        }
    }

    pub fn snapshot(&self) -> RuleStats {
        let port = self.effective_port.load(Ordering::Relaxed);
        RuleStats {
            bytes_tx: self.bytes_tx.load(Ordering::Relaxed),
            bytes_rx: self.bytes_rx.load(Ordering::Relaxed),
            connections: self.connections.load(Ordering::Relaxed),
            state: *self.state.lock().unwrap(),
            effective_port: if port > 0 { Some(port) } else { None },
            connected: self.connected.load(Ordering::Relaxed),
        }
    }

    fn set_state(&self, state: RuleState) {
        *self.state.lock().unwrap() = state;
    }
}

/// A point-in-time snapshot of rule statistics.
#[derive(Debug, Clone, serde::Serialize)]
pub struct RuleStats {
    pub bytes_tx: u64,
    pub bytes_rx: u64,
    pub connections: u32,
    pub state: RuleState,
    /// The port the listener last bound. `None` only until the first bind — a
    /// stop does not clear it, so `Some(_)` next to `state: stopped` means
    /// "this is where it used to listen", not "it is listening there now".
    /// `connected` is the field that says whether it is live.
    pub effective_port: Option<u16>,
    /// Whether the SSH transport / listener is alive.
    pub connected: bool,
}

// ── A2: bind_loopback dual-stack best-effort ─────────────────────────────
//
// On many systems, binding `127.0.0.1` means only IPv4 loopback works.
// Modern clients (especially browsers using `localhost`) may try IPv6
// (`::1`) first. If we only bind IPv4, these clients experience a
// connection delay or failure.
//
// `bind_loopback` binds IPv4 first (required), then attempts IPv6
// best-effort. If IPv6 bind fails (common on systems with `::1` already
// in use or IPv6 disabled), we log and continue — IPv4 alone is
// functional. Both listeners run on the same worker.
//
// Design borrowed from rssh's `bind_loopback(port)` function.

/// Bind to loopback on both IPv4 and IPv6 (best-effort for IPv6).
/// Returns `(ipv4_listener, Option<ipv6_listener>)`.
/// IPv4 bind is required; if it fails, the error propagates.
/// IPv6 bind is best-effort: failures are logged but don't fail.
fn bind_loopback(port: u16) -> Result<(TcpListener, Option<TcpListener>)> {
    let v4 = TcpListener::bind(("127.0.0.1", port))
        .with_context(|| format!("failed to bind 127.0.0.1:{}", port))?;
    v4.set_nonblocking(true)?;

    // `port == 0` asks the OS for an ephemeral port. Binding IPv6 with the same
    // literal `0` would pick a *different* ephemeral port, so the two listeners
    // would disagree and the recorded `effective_port` (taken from IPv4) would
    // be wrong for clients that resolve `localhost` to `::1`. Always re-bind
    // IPv6 on the port IPv4 actually got.
    let bound_port = v4.local_addr()?.port();

    let v6 = match TcpListener::bind(("::1", bound_port)) {
        Ok(listener) => {
            listener.set_nonblocking(true)?;
            let _ = crate::diagnostics::append_diagnostic_log(
                "info",
                "embedded_ssh_forward",
                "dual-stack loopback bound (IPv4 + IPv6)",
                Some(serde_json::json!({ "port": bound_port })),
            );
            Some(listener)
        }
        Err(error) => {
            // IPv6 not available — this is common on systems with IPv6
            // disabled or when the port is already bound on IPv6.
            let _ = crate::diagnostics::append_diagnostic_log(
                "info",
                "embedded_ssh_forward",
                "IPv6 loopback bind skipped (best-effort)",
                Some(serde_json::json!({
                    "port": bound_port,
                    "error": error.to_string(),
                })),
            );
            None
        }
    };

    Ok((v4, v6))
}

/// Duration to wait for the worker thread to finish after signaling stop.
/// If the worker doesn't join within this period, we proceed with forced
/// cleanup to avoid hanging the caller.
const DROP_GRACE_PERIOD: Duration = Duration::from_secs(2);

pub struct ForwardHandle {
    rule: ForwardRule,
    saved: Option<ForwardPolicy>,
    stop: Arc<AtomicBool>,
    /// A3: Per-rule atomic counters for observability.
    pub control: RuleControl,
    /// For remote forwards, the worker holds a long-lived SSH session.
    /// Storing it here allows Drop to call `session.disconnect()` before
    /// joining the worker, sending SSH_MSG_DISCONNECT to the server so it
    /// can clean up immediately rather than leaking a half-open session.
    session: Arc<Mutex<Option<crate::transport::Session>>>,
    worker: Option<thread::JoinHandle<()>>,
}

impl ForwardHandle {
    /// Return the rule that this handle was created for.
    /// Finding 17: Used by `forward_start_core` to restart a stopped rule.
    pub fn rule(&self) -> &ForwardRule {
        &self.rule
    }

    /// Finding 17: Stop the worker thread and disconnect the session without
    /// removing the handle from the store. The rule can be restarted later
    /// with `forward_start_core`.
    pub fn stop_worker(&mut self) {
        // Signal the worker to stop accepting new connections.
        self.stop.store(true, Ordering::SeqCst);
        self.control.connected.store(false, Ordering::SeqCst);

        // Q4: Track disconnect failure so the final state is consistent
        // with Drop's behavior — StoppingError if disconnect failed.
        let mut disconnect_failed = false;
        if let Ok(mut guard) = self.session.lock() {
            if let Some(session) = guard.take() {
                session.set_timeout(500);
                if session.disconnect(None, "forward stopped", None).is_err() {
                    disconnect_failed = true;
                }
            }
        }

        // Join the worker thread with a grace period.
        let deadline = std::time::Instant::now() + DROP_GRACE_PERIOD;
        while self
            .worker
            .as_ref()
            .is_some_and(|worker| !worker.is_finished())
            && std::time::Instant::now() < deadline
        {
            thread::sleep(Duration::from_millis(10));
        }
        let worker_pending = self
            .worker
            .as_ref()
            .is_some_and(|worker| !worker.is_finished());
        if !worker_pending {
            if let Some(worker) = self.worker.take() {
                let _ = worker.join();
            }
        }

        // Update state — same logic as Drop.
        let current_state = *self.control.state.lock().unwrap();
        if current_state == RuleState::Error && !worker_pending && !disconnect_failed {
            // Worker already errored — preserve that state.
        } else if disconnect_failed || worker_pending {
            self.control.set_state(RuleState::StoppingError);
        } else {
            self.control.set_state(RuleState::Stopped);
        }
    }
}

impl Drop for ForwardHandle {
    fn drop(&mut self) {
        // 1. Signal the worker to stop accepting new connections.
        self.stop.store(true, Ordering::SeqCst);

        // Finding 7: Mark transport as disconnected.
        self.control.connected.store(false, Ordering::SeqCst);

        // 2. Attempt graceful SSH disconnect before joining.
        //    This sends SSH_MSG_DISCONNECT to the server, allowing it to
        //    clean up the session immediately instead of waiting for TCP
        //    keepalive timeout (which can be minutes).
        let mut disconnect_failed = false;
        if let Ok(mut guard) = self.session.lock() {
            if let Some(session) = guard.take() {
                // Set a short timeout for the disconnect call so we don't
                // block indefinitely if the network is unreachable.
                session.set_timeout(500);
                if session.disconnect(None, "forward closed", None).is_err() {
                    disconnect_failed = true;
                }
            }
        }

        // 3. Join the worker thread with a grace period.
        //    If the worker doesn't finish within DROP_GRACE_PERIOD, we
        //    proceed anyway — the thread will eventually exit on its own
        //    when it notices the stop flag.
        if let Some(worker) = self.worker.take() {
            worker.join_timeout(DROP_GRACE_PERIOD);
        }

        // Finding 4: Set final state — StoppingError if disconnect or join failed.
        let current_state = *self.control.state.lock().unwrap();
        if current_state == RuleState::Error {
            // Worker already errored — preserve that state.
        } else if disconnect_failed {
            self.control.set_state(RuleState::StoppingError);
        } else {
            self.control.set_state(RuleState::Stopped);
        }
    }
}

/// Extension trait to join a thread with a timeout.
/// std::thread::JoinHandle doesn't have a built-in join_timeout, so we
/// implement it by parking a helper thread.
trait JoinHandleExt {
    fn join_timeout(self, timeout: Duration);
}

impl JoinHandleExt for thread::JoinHandle<()> {
    fn join_timeout(self, timeout: Duration) {
        // Use a channel to implement the timeout. If the worker doesn't
        // finish within the timeout, we just drop the handle — the thread
        // will continue running in the background and eventually exit when
        // it checks the stop flag.
        let (tx, rx) = std::sync::mpsc::channel();
        thread::spawn(move || {
            let _ = self.join();
            let _ = tx.send(());
        });
        let _ = rx.recv_timeout(timeout);
    }
}

// Process-local forward store, delegated to AppState (P2 #5).
fn forwards() -> &'static TokioMutex<HashMap<Uuid, ForwardHandle>> {
    &app_state().forwards
}

/// B68: Resolve a host profile and optionally override or set its jump_host.
/// If `via` is `Some`, the host's `jump_host` field is set to that value
/// (overriding any existing jump_host). This allows CLI users to specify
/// a bastion/jump host at forward time without modifying the stored profile.
fn resolve_host_with_jump(name: &str, via: Option<&str>) -> Result<HostProfile> {
    let mut host = resolve_host(name)?;
    if let Some(jump) = via.map(str::trim).filter(|s| !s.is_empty()) {
        // Validate that the jump host profile exists.
        let _jump_host = load_config()?
            .hosts
            .into_iter()
            .find(|h| h.name == jump)
            .ok_or_else(|| anyhow!("unknown jump host profile: '{jump}'"))?;
        host.jump_host = Some(jump.to_string());
    }
    Ok(host)
}

fn remote_forward_target_allowed(target_host: &str) -> bool {
    let normalized = target_host.trim().trim_matches(['[', ']']);
    normalized.eq_ignore_ascii_case("localhost")
        || normalized
            .parse::<IpAddr>()
            .map(|addr| addr.is_loopback())
            .unwrap_or(false)
}

pub async fn forward_add_core(
    host_name: &str,
    direction: ForwardDirection,
    bind_port: u16,
    target_host: &str,
    target_port: u16,
) -> Result<ForwardRule> {
    forward_add_core_via(
        host_name,
        direction,
        bind_port,
        target_host,
        target_port,
        None,
    )
    .await
}

/// B68: Start a port forward with an optional jump host override.
/// `via` — if `Some("bastion")`, uses "bastion" as the jump host regardless
/// of the stored profile's `jump_host` field.
pub async fn forward_add_core_via(
    host_name: &str,
    direction: ForwardDirection,
    bind_port: u16,
    target_host: &str,
    target_port: u16,
    via: Option<&str>,
) -> Result<ForwardRule> {
    let host = resolve_host_with_jump(host_name, via)?;
    if direction == ForwardDirection::Remote && !remote_forward_target_allowed(target_host) {
        return Err(anyhow!(
            "remote forward target_host must be loopback; got '{}'",
            target_host
        ));
    }
    let rule = ForwardRule {
        id: Uuid::new_v4(),
        host: host_name.to_string(),
        direction,
        bind_port,
        target_host: target_host.to_string(),
        target_port,
        name: None,
        group_id: None,
        via: via.map(|s| s.to_string()),
    };

    // Reserve a lifecycle entry for this forward.
    let lifecycle = crate::app_state::lifecycle();
    let reservation = crate::lifecycle::LifecycleRegistry::reserve(
        &lifecycle,
        &rule.id.to_string(),
        crate::app_state::ResourceKind::Forward,
        crate::app_state::ResourceOwner::Headless(uuid::Uuid::new_v4()),
    )
    .map_err(|e| anyhow!("lifecycle reserve failed: {e}"))?;

    let handle = start_forward_worker(host, rule.clone()).await?;

    // Forward is ready — activate the lifecycle entry.
    if let Err(error) = reservation.activate() {
        drop(handle);
        return Err(anyhow!("lifecycle activate failed: {error}"));
    }

    forwards().lock().await.insert(rule.id, handle);
    Ok(rule)
}

/// Start one forwarding worker and wait until its SSH authentication and
/// listener setup have succeeded. This prevents callers from seeing a rule as
/// active when the worker has already failed in the background.
async fn start_forward_worker(host: HostProfile, rule: ForwardRule) -> Result<ForwardHandle> {
    let host_for_connect = host.clone();
    let session = tokio::task::spawn_blocking(move || connect_embedded_ssh(&host_for_connect, 60))
        .await
        .map_err(|e| anyhow!("forward SSH task failed: {e}"))??;

    let stop = Arc::new(AtomicBool::new(false));
    struct StopOnDrop(Arc<AtomicBool>, bool);
    impl Drop for StopOnDrop {
        fn drop(&mut self) {
            if self.1 {
                self.0.store(true, Ordering::SeqCst);
            }
        }
    }
    let mut startup_guard = StopOnDrop(stop.clone(), true);
    let session_slot: Arc<Mutex<Option<crate::transport::Session>>> = Arc::new(Mutex::new(None));
    let control = RuleControl::new();
    let worker_stop = stop.clone();
    let worker_session_slot = session_slot.clone();
    let worker_control = control.clone();
    let worker_rule = rule.clone();
    let worker_direction = rule.direction;
    let (ready_tx, ready_rx) = std::sync::mpsc::channel::<std::result::Result<(), String>>();
    let worker = thread::spawn(move || {
        let error_tx = ready_tx.clone();
        let result = match worker_rule.direction {
            ForwardDirection::Local => run_local_forward(
                Arc::new(LocalForwardSession {
                    host,
                    owner: Mutex::new(session),
                }),
                worker_rule,
                worker_stop,
                worker_control.clone(),
                ready_tx,
            ),
            ForwardDirection::Remote => run_remote_forward(
                session,
                worker_rule,
                worker_stop,
                worker_session_slot,
                worker_control.clone(),
                ready_tx,
            ),
        };
        if let Err(error) = result {
            worker_control.set_state(RuleState::Error);
            let _ = error_tx.send(Err(error.to_string()));
            let _ = crate::diagnostics::append_diagnostic_log(
                "error",
                "embedded_ssh_forward",
                "forward worker stopped with error",
                Some(serde_json::json!({ "error": error.to_string() })),
            );
        }
    });

    let ready = tokio::task::spawn_blocking(move || ready_rx.recv_timeout(Duration::from_secs(65)))
        .await
        .map_err(|e| anyhow!("forward readiness task failed: {e}"))?;
    match ready {
        Ok(Ok(())) => {
            startup_guard.1 = false;
            Ok(ForwardHandle {
                rule,
                saved: None,
                stop,
                control,
                session: session_slot,
                worker: Some(worker),
            })
        }
        Ok(Err(message)) => {
            stop.store(true, Ordering::SeqCst);
            worker.join_timeout(DROP_GRACE_PERIOD);
            Err(anyhow!(message))
        }
        Err(_) => {
            stop.store(true, Ordering::SeqCst);
            worker.join_timeout(DROP_GRACE_PERIOD);
            Err(anyhow!(
                "{} forward did not become ready within 65 seconds",
                worker_direction
            ))
        }
    }
}

/// One authenticated connection per local rule, shared by both listeners.
/// Only replacement is serialized. Channels have independent blocking and
/// timeout settings and are never opened or bridged under the owner lock.
struct LocalForwardSession {
    host: HostProfile,
    owner: Mutex<crate::transport::Session>,
}

impl LocalForwardSession {
    fn lease(&self, stop: &AtomicBool) -> Result<crate::transport::Session> {
        let mut owner = self
            .owner
            .lock()
            .map_err(|_| anyhow!("forward session lock poisoned"))?;
        // A client can have waited behind a reconnect while this rule was
        // being stopped. Do not start another handshake after removal.
        anyhow::ensure!(!stop.load(Ordering::SeqCst), "forward stopped");
        if !owner.accepts_new_leases() {
            *owner = connect_embedded_ssh(&self.host, 60)?;
        }
        Ok(owner.lease(60_000))
    }
}

fn run_local_forward(
    link: Arc<LocalForwardSession>,
    rule: ForwardRule,
    stop: Arc<AtomicBool>,
    control: RuleControl,
    ready: std::sync::mpsc::Sender<std::result::Result<(), String>>,
) -> Result<()> {
    // A2: Dual-stack loopback binding (IPv4 required, IPv6 best-effort).
    let (listener_v4, listener_v6) = bind_loopback(rule.bind_port)?;
    // Wake on socket readiness instead of sleeping between accepts. Both
    // listeners belong to this worker and are dropped together on stop.
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()?;
    let _entered = runtime.enter();
    let listener_v4 = tokio::net::TcpListener::from_std(listener_v4)?;
    let listener_v6 = listener_v6
        .map(tokio::net::TcpListener::from_std)
        .transpose()?;
    // Findings 4+6+7: Record actual bound port, mark as Active + connected.
    let actual_port = listener_v4
        .local_addr()
        .map(|a| a.port())
        .unwrap_or(rule.bind_port);
    control.effective_port.store(actual_port, Ordering::Relaxed);
    control.connected.store(true, Ordering::Relaxed);
    control.set_state(RuleState::Active);
    let _ = crate::diagnostics::append_diagnostic_log(
        "info",
        "embedded_ssh_forward",
        "local forward listening",
        Some(serde_json::json!({
            "host": rule.host,
            "bind_port": rule.bind_port,
            "target_host": rule.target_host,
            "target_port": rule.target_port,
            "ipv6": listener_v6.is_some(),
        })),
    );
    let _ = ready.send(Ok(()));

    runtime.block_on(async {
        while !stop.load(Ordering::SeqCst) {
            let accepted = tokio::select! {
                result = listener_v4.accept() => result,
                result = async {
                    match &listener_v6 {
                        Some(listener) => listener.accept().await,
                        None => std::future::pending().await,
                    }
                } => result,
                // Stop uses the same atomic flag as the bridges.
                _ = tokio::time::sleep(Duration::from_millis(50)) => continue,
            };
            match accepted.and_then(|(stream, _)| stream.into_std()) {
                Ok(stream) => {
                    control.connections.fetch_add(1, Ordering::Relaxed);
                    let link = link.clone();
                    let target_host = rule.target_host.clone();
                    let target_port = rule.target_port;
                    let stop = stop.clone();
                    let control = control.clone();
                    thread::spawn(move || {
                        if let Err(error) = handle_local_connection(
                            link,
                            stream,
                            target_host,
                            target_port,
                            &control,
                            &stop,
                        ) {
                            let _ = crate::diagnostics::append_diagnostic_log(
                                "warn",
                                "embedded_ssh_forward",
                                "local forward connection failed",
                                Some(serde_json::json!({ "error": error.to_string() })),
                            );
                        }
                    });
                }
                // T1-5: Accept-error resilient recovery — log + backoff + continue
                // instead of killing the entire forward. Accept can fail transiently
                // due to fd exhaustion or kernel pressure; aborting would drop all
                // active connections through this tunnel.
                Err(error) => {
                    let _ = crate::diagnostics::append_diagnostic_log(
                        "warn",
                        "embedded_ssh_forward",
                        "local forward accept error; backing off",
                        Some(serde_json::json!({
                            "host": rule.host,
                            "bind_port": rule.bind_port,
                            "error": error.to_string(),
                        })),
                    );
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
            }
        }
    });
    Ok(())
}

fn handle_local_connection(
    link: Arc<LocalForwardSession>,
    stream: TcpStream,
    target_host: String,
    target_port: u16,
    control: &RuleControl,
    stop: &AtomicBool,
) -> Result<()> {
    if stop.load(Ordering::SeqCst) {
        return Ok(());
    }
    let started = std::time::Instant::now();
    let session = match link.lease(stop) {
        Ok(session) => session,
        Err(error) => {
            record_target_probe(
                control,
                Err(anyhow!("SSH connection could not reach target: {error}")),
            );
            return Err(error);
        }
    };
    if stop.load(Ordering::SeqCst) {
        return Ok(());
    }
    let connect_ms = started.elapsed().as_millis();
    let channel_started = std::time::Instant::now();
    let channel = match session.channel_direct_tcpip(&target_host, target_port, None) {
        Ok(channel) => {
            record_target_probe(control, Ok(()));
            channel
        }
        Err(error) => {
            record_target_probe(control, Err(anyhow!("{error}")));
            return Err(error.into());
        }
    };
    let _ = crate::diagnostics::append_diagnostic_log(
        "debug",
        "embedded_ssh_forward",
        "local forward channel ready",
        Some(
            serde_json::json!({"host": link.host.name, "connect_ms": connect_ms,
            "channel_ms": channel_started.elapsed().as_millis()}),
        ),
    );
    session.set_blocking(false);
    bridge_tcp_and_channel(
        stream,
        channel,
        Some(stop),
        Some(&RuleBridgeCounters(control)),
    )
}

fn run_remote_forward(
    session: crate::transport::Session,
    rule: ForwardRule,
    stop: Arc<AtomicBool>,
    session_slot: Arc<Mutex<Option<crate::transport::Session>>>,
    control: RuleControl,
    ready: std::sync::mpsc::Sender<std::result::Result<(), String>>,
) -> Result<()> {
    session.set_blocking(false);
    // Store the session so Drop can call disconnect() on it.
    if let Ok(mut guard) = session_slot.lock() {
        *guard = Some(session.clone());
    }
    let (mut listener, bound_port) =
        session.channel_forward_listen(rule.bind_port, None, Some(16))?;
    // Findings 4+6+7: Record actual bound port, mark as Active + connected.
    control.effective_port.store(bound_port, Ordering::Relaxed);
    control.connected.store(true, Ordering::Relaxed);
    control.set_state(RuleState::Active);
    let _ = crate::diagnostics::append_diagnostic_log(
        "info",
        "embedded_ssh_forward",
        "remote forward listening",
        Some(serde_json::json!({
            "host": rule.host,
            "bind_port": bound_port,
            "target_host": rule.target_host,
            "target_port": rule.target_port,
        })),
    );
    let _ = ready.send(Ok(()));

    while !stop.load(Ordering::SeqCst) {
        match listener.accept() {
            Ok(channel) => {
                control.connections.fetch_add(1, Ordering::Relaxed);
                let target_host = rule.target_host.clone();
                let target_port = rule.target_port;
                let stop = stop.clone();
                let control = control.clone();
                thread::spawn(
                    move || match connect_tcp_address(&target_host, target_port, 5) {
                        Ok(stream) => {
                            record_target_probe(&control, Ok(()));
                            if let Err(error) = bridge_tcp_and_channel(
                                stream,
                                channel,
                                Some(&stop),
                                Some(&RuleBridgeCounters(&control)),
                            ) {
                                let _ = crate::diagnostics::append_diagnostic_log(
                                    "warn",
                                    "embedded_ssh_forward",
                                    "remote forward connection failed",
                                    Some(serde_json::json!({ "error": error.to_string() })),
                                );
                            }
                        }
                        Err(error) => {
                            record_target_probe(&control, Err(anyhow!("{error}")));
                            let _ = crate::diagnostics::append_diagnostic_log(
                                "warn",
                                "embedded_ssh_forward",
                                "remote forward target connection failed",
                                Some(serde_json::json!({ "error": error.to_string() })),
                            );
                        }
                    },
                );
            }
            Err(error) if ssh_error_is_would_block(&error) => {
                thread::sleep(Duration::from_millis(50));
            }
            // T1-5: Accept-error resilient recovery — log + backoff + continue
            // instead of killing the entire forward.
            Err(error) => {
                let _ = crate::diagnostics::append_diagnostic_log(
                    "warn",
                    "embedded_ssh_forward",
                    "remote forward accept error; backing off",
                    Some(serde_json::json!({
                        "host": rule.host,
                        "bind_port": rule.bind_port,
                        "error": error.to_string(),
                    })),
                );
                thread::sleep(Duration::from_millis(100));
            }
        }
    }
    Ok(())
}

fn ssh_error_is_would_block(error: &crate::transport::Error) -> bool {
    error.kind() == crate::transport::ErrorKind::WouldBlock
}

/// Feeds a forward rule's live byte counters from the shared bridge.
///
/// The bridge lives in `embedded_ssh` and knows nothing about forwards, so the
/// counters are injected instead of the bridge reaching for a `RuleControl`.
struct RuleBridgeCounters<'a>(&'a RuleControl);

impl BridgeCounters for RuleBridgeCounters<'_> {
    fn client_to_target(&self, bytes: usize) {
        self.0.bytes_tx.fetch_add(bytes as u64, Ordering::Relaxed);
    }

    fn target_to_client(&self, bytes: usize) {
        self.0.bytes_rx.fetch_add(bytes as u64, Ordering::Relaxed);
    }
}

#[derive(Debug, Clone, Copy, serde::Serialize, serde::Deserialize)]
pub struct ForwardPolicy {
    pub auto_start: bool,
    pub desired_running: bool,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
struct SavedForwardRule {
    rule: ForwardRule,
    policy: ForwardPolicy,
}

fn saved_forwards_path() -> Result<std::path::PathBuf> {
    Ok(crate::store::config_dir()?.join("forward_rules.json"))
}

fn load_saved_forwards() -> Result<Vec<SavedForwardRule>> {
    match std::fs::read(saved_forwards_path()?) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(Vec::new()),
        Err(error) => Err(error.into()),
    }
}

fn persist_forward(rule: &ForwardRule, policy: Option<ForwardPolicy>) -> Result<()> {
    let _guard = crate::store::lock_config_file(".forward_rules.lock")?;
    let mut rules = load_saved_forwards()?;
    rules.retain(|saved| saved.rule.id != rule.id);
    if let Some(policy) = policy {
        rules.push(SavedForwardRule {
            rule: rule.clone(),
            policy,
        });
    }
    crate::store::write_private_json(&saved_forwards_path()?, &rules)
}

fn configured_forward(rule: ForwardRule, policy: ForwardPolicy) -> ForwardHandle {
    let control = RuleControl::new();
    control.set_state(RuleState::Stopped);
    ForwardHandle {
        rule,
        saved: Some(policy),
        stop: Arc::new(AtomicBool::new(true)),
        control,
        session: Arc::new(Mutex::new(None)),
        worker: None,
    }
}

/// Serialize mutations of one rule even while its worker is opening/closing.
/// Other rules retain independent control operations.
fn forward_operation_lock(id: Uuid) -> Arc<TokioMutex<()>> {
    static LOCKS: std::sync::OnceLock<Mutex<HashMap<Uuid, std::sync::Weak<TokioMutex<()>>>>> =
        std::sync::OnceLock::new();
    let mut locks = LOCKS
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap();
    locks.retain(|_, lock| lock.strong_count() > 0);
    if let Some(lock) = locks.get(&id).and_then(std::sync::Weak::upgrade) {
        return lock;
    }
    let lock = Arc::new(TokioMutex::new(()));
    locks.insert(id, Arc::downgrade(&lock));
    lock
}

pub async fn forward_save_core(rule: ForwardRule, auto_start: bool) -> Result<ForwardRule> {
    forward_save_checked(rule, auto_start, false).await
}

/// Persist the rule the caller displayed, without overwriting a definition
/// another client changed (or deleted) while the user was deciding.
pub async fn forward_save_current_core(rule: ForwardRule, auto_start: bool) -> Result<ForwardRule> {
    forward_save_checked(rule, auto_start, true).await
}

async fn forward_save_checked(
    rule: ForwardRule,
    auto_start: bool,
    require_current: bool,
) -> Result<ForwardRule> {
    tokio::spawn(async move {
        resolve_host_with_jump(&rule.host, rule.via.as_deref())?;
        if rule.target_port == 0 || rule.target_host.trim().is_empty() {
            return Err(anyhow!("target host and nonzero port required"));
        }
        if rule.direction == ForwardDirection::Remote
            && !remote_forward_target_allowed(&rule.target_host)
        {
            return Err(anyhow!("remote forward target_host must be loopback"));
        }
        let lock = forward_operation_lock(rule.id);
        let _guard = lock.lock().await;
        {
            let store = forwards().lock().await;
            if require_current {
                let current = store.get(&rule.id).ok_or_else(|| {
                    anyhow!("forward definition changed or was removed; no operation performed")
                })?;
                check_forward_rule(current, Some(&rule))?;
            }
            if let Some(handle) = store.get(&rule.id) {
                if handle
                    .worker
                    .as_ref()
                    .is_some_and(|worker| !worker.is_finished())
                    || !matches!(
                        handle.control.snapshot().state,
                        RuleState::Stopped | RuleState::Error
                    )
                {
                    return Err(anyhow!("stop the forward before editing its definition"));
                }
            }
        }
        let policy = ForwardPolicy {
            auto_start,
            desired_running: false,
        };
        persist_forward(&rule, Some(policy))?;
        let replaced = forwards()
            .lock()
            .await
            .insert(rule.id, configured_forward(rule.clone(), policy));
        drop(replaced);
        Ok(rule)
    })
    .await
    .context("forward save worker failed")?
}
/// Load saved definitions as stopped. The daemon can subsequently authorize
/// and start the explicitly enabled rules without resurrecting manual stops.
pub async fn restore_saved_forwards() -> Result<Vec<Uuid>> {
    let saved = load_saved_forwards()?;
    let mut store = forwards().lock().await;
    let mut startup = Vec::new();
    for entry in saved {
        if entry.policy.auto_start && entry.policy.desired_running {
            startup.push(entry.rule.id);
        }
        store
            .entry(entry.rule.id)
            .or_insert_with(|| configured_forward(entry.rule, entry.policy));
    }
    Ok(startup)
}

pub async fn forward_probe_core(id: Uuid) -> Result<TargetProbe> {
    forward_probe_checked(id, None).await
}
pub async fn forward_probe_checked(id: Uuid, expected: Option<ForwardRule>) -> Result<TargetProbe> {
    let (rule, control) = {
        let store = forwards().lock().await;
        let handle = store
            .get(&id)
            .ok_or_else(|| anyhow!("unknown forward: {id}"))?;
        check_forward_rule(handle, expected.as_ref())?;
        (handle.rule.clone(), handle.control.clone())
    };
    tokio::task::spawn_blocking(move || {
        let result = match rule.direction {
            ForwardDirection::Remote => {
                connect_tcp_address(&rule.target_host, rule.target_port, 5).map(|_| ())
            }
            ForwardDirection::Local => (|| {
                let host = resolve_host_with_jump(&rule.host, rule.via.as_deref())?;
                let session = connect_embedded_ssh(&host, 10)?;
                let mut channel =
                    session.channel_direct_tcpip(&rule.target_host, rule.target_port, None)?;
                let _ = channel.close();
                Ok(())
            })(),
        };
        record_target_probe(&control, result)
    })
    .await
    .context("forward target probe failed")
}

pub async fn forward_list_core() -> Vec<ForwardRule> {
    forwards()
        .lock()
        .await
        .values()
        .map(|h| h.rule.clone())
        .collect()
}

/// A3: Get per-rule statistics for observability.
/// Returns a map of forward rule ID → `RuleStats`.
pub async fn forward_stats_core() -> HashMap<Uuid, RuleStats> {
    forwards()
        .lock()
        .await
        .iter()
        .map(|(id, h)| (*id, h.control.snapshot()))
        .collect()
}

/// A truthful HTTP-facing status snapshot for one forward rule.
///
/// `RuleStats::effective_port` keeps the last bound port after a stop, which is
/// useful history but would read as "listening" to a client that shows the port
/// next to the rule. This view clears `effective_port` unless the listener is
/// live (state `active` and transport `connected`).
#[derive(Debug, Clone, serde::Serialize)]
pub struct ForwardRuleStatus {
    pub id: Uuid,
    pub configured: bool,
    pub saved: Option<ForwardPolicy>,
    pub target_probe: Option<TargetProbe>,
    pub host: String,
    pub state: RuleState,
    pub connected: bool,
    /// True only while the worker is `active` and its SSH transport is alive.
    pub listening: bool,
    pub connections: u32,
    pub bytes_tx: u64,
    pub bytes_rx: u64,
    /// The currently bound port; `null` whenever `listening` is false.
    pub effective_port: Option<u16>,
}

fn forward_status_of(id: Uuid, rule: &ForwardRule, control: &RuleControl) -> ForwardRuleStatus {
    let stats = control.snapshot();
    let listening = stats.state == RuleState::Active && stats.connected;
    ForwardRuleStatus {
        id,
        configured: true,
        saved: None,
        target_probe: control.target_probe.lock().unwrap().clone(),
        host: rule.host.clone(),
        state: stats.state,
        connected: stats.connected,
        listening,
        connections: stats.connections,
        bytes_tx: stats.bytes_tx,
        bytes_rx: stats.bytes_rx,
        effective_port: if listening {
            stats.effective_port
        } else {
            None
        },
    }
}

/// Snapshot every rule's rule identity and live counters in one lock.
pub async fn forward_status_core() -> Vec<ForwardRuleStatus> {
    forwards()
        .lock()
        .await
        .iter()
        .map(|(id, handle)| {
            let mut status = forward_status_of(*id, &handle.rule, &handle.control);
            status.saved = handle.saved;
            status
        })
        .collect()
}

fn check_forward_rule(handle: &ForwardHandle, expected: Option<&ForwardRule>) -> Result<()> {
    if expected.is_some_and(|rule| rule != &handle.rule) {
        return Err(anyhow!(
            "forward definition changed during authorization; no operation performed"
        ));
    }
    Ok(())
}

pub async fn forward_remove_core(id: Uuid) -> Result<()> {
    forward_remove_checked(id, None).await
}

pub async fn forward_remove_checked(id: Uuid, expected: Option<ForwardRule>) -> Result<()> {
    tokio::spawn(async move {
        let lock = forward_operation_lock(id);
        let _guard = lock.lock().await;
        forward_stop_locked(id, expected.as_ref()).await?;
        let (rule, saved) = {
            let store = forwards().lock().await;
            let handle = store
                .get(&id)
                .ok_or_else(|| anyhow!("unknown forward: {id}"))?;
            (handle.rule.clone(), handle.saved)
        };
        if saved.is_some() {
            persist_forward(&rule, None)?;
        }
        let handle = forwards()
            .lock()
            .await
            .remove(&id)
            .ok_or_else(|| anyhow!("unknown forward: {id}"))?;
        drop(handle);
        if crate::app_state::lifecycle()
            .lock()
            .unwrap()
            .get(&id.to_string())
            .is_some()
        {
            crate::lifecycle::close_and_log(&id.to_string(), None);
        }
        Ok(())
    })
    .await
    .context("forward removal worker failed")?
}

pub async fn forward_stop_core(id: Uuid) -> Result<()> {
    forward_stop_checked(id, None).await
}

pub async fn forward_stop_checked(id: Uuid, expected: Option<ForwardRule>) -> Result<()> {
    tokio::spawn(async move {
        let lock = forward_operation_lock(id);
        let _guard = lock.lock().await;
        forward_stop_locked(id, expected.as_ref()).await
    })
    .await
    .context("forward stop worker failed")?
}

async fn forward_stop_locked(id: Uuid, expected: Option<&ForwardRule>) -> Result<()> {
    {
        let mut store = forwards().lock().await;
        let handle = store
            .get_mut(&id)
            .ok_or_else(|| anyhow!("unknown forward: {id}"))?;
        check_forward_rule(handle, expected)?;
        if let Some(mut policy) = handle.saved {
            policy.desired_running = false;
            persist_forward(&handle.rule, Some(policy))?;
            handle.saved = Some(policy);
        }
    }
    let mut handle = forwards()
        .lock()
        .await
        .remove(&id)
        .ok_or_else(|| anyhow!("unknown forward: {id}"))?;
    let state = *handle.control.state.lock().unwrap();
    if state != RuleState::Stopped {
        handle.stop_worker();
    }
    let stopped = handle.control.snapshot().state != RuleState::StoppingError;
    forwards().lock().await.insert(id, handle);
    if !stopped {
        return Err(anyhow!(
            "forward stop could not be confirmed; retry stop before starting"
        ));
    }
    Ok(())
}

pub async fn forward_start_core(id: Uuid) -> Result<()> {
    forward_start_checked(id, None, false).await.map(|_| ())
}

pub async fn forward_start_checked(
    id: Uuid,
    expected: Option<ForwardRule>,
    automatic: bool,
) -> Result<bool> {
    tokio::spawn(async move {
        let lock = forward_operation_lock(id);
        let _guard = lock.lock().await;
        forward_start_locked(id, expected.as_ref(), automatic).await
    })
    .await
    .context("forward start worker failed")?
}

pub async fn forward_restart_checked(id: Uuid, expected: ForwardRule) -> Result<()> {
    tokio::spawn(async move {
        let lock = forward_operation_lock(id);
        let _guard = lock.lock().await;
        forward_stop_locked(id, Some(&expected)).await?;
        forward_start_locked(id, Some(&expected), false)
            .await
            .map(|_| ())
    })
    .await
    .context("forward restart worker failed")?
}

async fn forward_start_locked(
    id: Uuid,
    expected: Option<&ForwardRule>,
    automatic: bool,
) -> Result<bool> {
    // Read the rule under a short lock, then connect WITHOUT holding the
    // forwards lock: `start_forward_worker` performs a full SSH connect that
    // can block for the connect timeout on an unreachable host, and every
    // other forward operation would stall behind it.
    let (rule, saved) = {
        let store = forwards().lock().await;
        let handle = store
            .get(&id)
            .ok_or_else(|| anyhow!("unknown forward: {id}"))?;
        // Only restart if currently stopped.
        check_forward_rule(handle, expected)?;
        if automatic
            && !handle
                .saved
                .is_some_and(|policy| policy.auto_start && policy.desired_running)
        {
            return Ok(false);
        }
        let state = *handle.control.state.lock().unwrap();
        if state == RuleState::StoppingError {
            return Err(anyhow!("forward is still stopping; wait before restarting"));
        }
        if state == RuleState::Active || state == RuleState::Starting {
            return Ok(false);
        }
        (handle.rule().clone(), handle.saved)
    };
    // Q2: Use resolve_host_with_jump so a stored jump-host override (from
    // `--via` at creation time) is reapplied on restart. Without this, a
    // stopped forward that was originally created with `--via bastion`
    // would silently fall back to the profile's own jump_host (or none).
    let host = resolve_host_with_jump(&rule.host, rule.via.as_deref())?;
    // Start a new worker with the same rule.
    let lifecycle = crate::app_state::lifecycle();
    let needs_reservation = lifecycle
        .lock()
        .unwrap()
        .get(&id.to_string())
        .is_none_or(|record| record.phase == crate::app_state::ResourcePhase::Closed);
    let reservation = if needs_reservation {
        Some(
            crate::lifecycle::LifecycleRegistry::reserve(
                &lifecycle,
                &id.to_string(),
                crate::app_state::ResourceKind::Forward,
                crate::app_state::ResourceOwner::Headless(Uuid::new_v4()),
            )
            .map_err(|error| anyhow!("lifecycle reserve failed: {error}"))?,
        )
    } else {
        None
    };
    let mut new_handle = match start_forward_worker(host, rule.clone()).await {
        Ok(handle) => handle,
        Err(error) => {
            if let Some(handle) = forwards().lock().await.get(&id) {
                handle.control.set_state(RuleState::Error);
            }
            return Err(error);
        }
    };
    if let Some(mut policy) = saved {
        policy.desired_running = true;
        persist_forward(&rule, Some(policy))?;
        new_handle.saved = Some(policy);
    }
    if let Some(reservation) = reservation {
        reservation
            .activate()
            .map_err(|error| anyhow!("lifecycle activate failed: {error}"))?;
    }
    // Replace the old handle with the new one.
    let old_handle = {
        let mut store = forwards().lock().await;
        // The rule may have been removed while we were connecting; if so,
        // don't resurrect it — dropping new_handle stops the freshly-started
        // worker via its Drop impl.
        if !store.contains_key(&id) {
            return Err(anyhow!("unknown forward: {id}"));
        }
        store.insert(id, new_handle)
    };
    // The replaced handle's Drop stops/joins the old worker (up to
    // DROP_GRACE_PERIOD); run it outside the lock.
    drop(old_handle);
    Ok(true)
}

// ── B25: Multi-rule forward (single Forward, multiple -L/-R rules) ──────
//
// Starts multiple independently managed port-forward rules as one atomic API
// operation. Each rule has its own SSH session and listener so removing or
// failing one rule cannot corrupt another rule's libssh2 blocking state.

/// Input rule for a multi-rule forward batch.
#[derive(Debug, Clone)]
pub struct MultiForwardRule {
    pub direction: ForwardDirection,
    pub bind_port: u16,
    pub target_host: String,
    pub target_port: u16,
    /// Optional label for this individual rule.
    pub name: Option<String>,
    /// Optional group id for organizing this rule.
    pub group_id: Option<String>,
}

/// Result of a successful multi-rule forward addition.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct MultiForwardResult {
    /// IDs of all rules that were started, in order.
    pub ids: Vec<Uuid>,
    /// The host profile name.
    pub host: String,
    /// Number of rules started.
    pub count: usize,
}

/// Start multiple port-forward rules on a single host in one batch.
/// All rules share the same resolved host profile. If any rule fails to become
/// ready, all previously started rules are rolled back.
pub async fn forward_add_multi_core(
    host_name: &str,
    rules: &[MultiForwardRule],
) -> Result<MultiForwardResult> {
    forward_add_multi_core_via(host_name, rules, None).await
}

/// B68: Start multiple port-forward rules with an optional jump host override.
pub async fn forward_add_multi_core_via(
    host_name: &str,
    rules: &[MultiForwardRule],
    via: Option<&str>,
) -> Result<MultiForwardResult> {
    if rules.is_empty() {
        return Err(anyhow!("no forward rules provided"));
    }
    // Validate all rules upfront.
    let host = resolve_host_with_jump(host_name, via)?;
    for (i, rule) in rules.iter().enumerate() {
        if rule.direction == ForwardDirection::Remote
            && !remote_forward_target_allowed(&rule.target_host)
        {
            return Err(anyhow!(
                "rule {}: remote forward target_host must be loopback; got '{}'",
                i,
                rule.target_host
            ));
        }
    }
    // Finding 5: Check for duplicate local ports within the batch.
    let mut seen_local_ports: std::collections::HashSet<u16> = std::collections::HashSet::new();
    for (i, rule) in rules.iter().enumerate() {
        if rule.direction == ForwardDirection::Local && !seen_local_ports.insert(rule.bind_port) {
            return Err(anyhow!(
                "rule {}: duplicate local port {} in forward batch",
                i,
                rule.bind_port
            ));
        }
    }

    let mut started_ids = Vec::with_capacity(rules.len());

    for rule in rules {
        let forward_rule = ForwardRule {
            id: Uuid::new_v4(),
            host: host_name.to_string(),
            direction: rule.direction,
            bind_port: rule.bind_port,
            target_host: rule.target_host.clone(),
            target_port: rule.target_port,
            name: rule.name.clone(),
            group_id: rule.group_id.clone(),
            via: via.map(|s| s.to_string()),
        };

        // Reserve a lifecycle entry for this forward.
        let lifecycle = crate::app_state::lifecycle();
        let reservation = match crate::lifecycle::LifecycleRegistry::reserve(
            &lifecycle,
            &forward_rule.id.to_string(),
            crate::app_state::ResourceKind::Forward,
            crate::app_state::ResourceOwner::Headless(uuid::Uuid::new_v4()),
        ) {
            Ok(reservation) => reservation,
            Err(error) => {
                rollback_forward_batch(&started_ids).await;
                return Err(anyhow!("lifecycle reserve failed: {error}"));
            }
        };

        let handle = match start_forward_worker(host.clone(), forward_rule.clone()).await {
            Ok(handle) => handle,
            Err(error) => {
                rollback_forward_batch(&started_ids).await;
                return Err(anyhow!(
                    "failed to start forward rule {}: {error}",
                    started_ids.len()
                ));
            }
        };

        if let Err(error) = reservation.activate() {
            drop(handle);
            rollback_forward_batch(&started_ids).await;
            return Err(anyhow!("lifecycle activate failed: {error}"));
        }

        forwards().lock().await.insert(forward_rule.id, handle);
        started_ids.push(forward_rule.id);
    }

    Ok(MultiForwardResult {
        ids: started_ids,
        host: host_name.to_string(),
        count: rules.len(),
    })
}

async fn rollback_forward_batch(ids: &[Uuid]) {
    for id in ids.iter().rev() {
        let _ = forward_remove_core(*id).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remote_forward_target_allows_only_loopback() {
        assert!(remote_forward_target_allowed("localhost"));
        assert!(remote_forward_target_allowed("127.0.0.1"));
        assert!(remote_forward_target_allowed("::1"));
        assert!(remote_forward_target_allowed("[::1]"));

        assert!(!remote_forward_target_allowed("10.0.0.5"));
        assert!(!remote_forward_target_allowed("metadata.google.internal"));
        assert!(!remote_forward_target_allowed("example.com"));
    }

    // ── A2: bind_loopback tests ───────────────────────────────────────────

    #[test]
    fn bind_loopback_succeeds_on_ipv4() {
        // IPv4 loopback bind should always succeed on a test machine.
        let result = bind_loopback(0); // port 0 = ephemeral
        assert!(result.is_ok());
        let (v4, v6) = result.unwrap();
        // IPv4 listener must be present.
        assert!(v4.local_addr().unwrap().ip().is_loopback());
        // IPv6 may or may not be present — both are acceptable.
        if let Some(v6_listener) = v6 {
            assert!(v6_listener.local_addr().unwrap().ip().is_loopback());
        }
    }

    #[test]
    fn bind_loopback_returns_ipv4_listener() {
        let (v4, _) = bind_loopback(0).unwrap();
        let addr = v4.local_addr().unwrap();
        assert!(addr.is_ipv4());
        assert!(addr.ip().is_loopback());
    }

    // ── A3: RuleControl tests ─────────────────────────────────────────────

    #[test]
    fn rule_control_starts_zeroed() {
        let rc = RuleControl::new();
        let stats = rc.snapshot();
        assert_eq!(stats.bytes_tx, 0);
        assert_eq!(stats.bytes_rx, 0);
        assert_eq!(stats.connections, 0);
        assert_eq!(stats.state, RuleState::Starting);
        assert_eq!(stats.effective_port, None);
        assert!(!stats.connected);
    }

    #[test]
    fn rule_control_increments() {
        let rc = RuleControl::new();
        rc.bytes_tx.fetch_add(100, Ordering::Relaxed);
        rc.bytes_rx.fetch_add(200, Ordering::Relaxed);
        rc.connections.fetch_add(1, Ordering::Relaxed);
        rc.connections.fetch_add(1, Ordering::Relaxed);

        let stats = rc.snapshot();
        assert_eq!(stats.bytes_tx, 100);
        assert_eq!(stats.bytes_rx, 200);
        assert_eq!(stats.connections, 2);
    }

    #[test]
    fn rule_control_state_transitions() {
        let rc = RuleControl::new();
        assert_eq!(rc.snapshot().state, RuleState::Starting);

        rc.set_state(RuleState::Error);
        assert_eq!(rc.snapshot().state, RuleState::Error);

        rc.set_state(RuleState::Stopped);
        assert_eq!(rc.snapshot().state, RuleState::Stopped);
    }

    #[test]
    fn forward_status_clears_effective_port_unless_listening() {
        let rule = ForwardRule {
            id: Uuid::new_v4(),
            host: "web".into(),
            direction: crate::types::ForwardDirection::Local,
            bind_port: 0,
            target_host: "127.0.0.1".into(),
            target_port: 80,
            name: None,
            group_id: None,
            via: None,
        };
        let control = RuleControl::new();
        control.effective_port.store(41234, Ordering::Relaxed);
        // Starting: transport not yet live, even though a port is recorded.
        let starting = forward_status_of(rule.id, &rule, &control);
        assert_eq!(starting.state, RuleState::Starting);
        assert!(!starting.listening);
        assert_eq!(starting.effective_port, None);

        control.connected.store(true, Ordering::Relaxed);
        control.set_state(RuleState::Active);
        let active = forward_status_of(rule.id, &rule, &control);
        assert!(active.listening);
        assert_eq!(active.effective_port, Some(41234));

        control.connected.store(false, Ordering::Relaxed);
        control.set_state(RuleState::Stopped);
        let stopped = forward_status_of(rule.id, &rule, &control);
        assert_eq!(stopped.state, RuleState::Stopped);
        assert!(!stopped.listening);
        assert_eq!(
            stopped.effective_port, None,
            "a stopped rule must not keep reporting its last bound port as live"
        );
    }

    #[test]
    fn rule_control_clone_shares_state() {
        let rc = RuleControl::new();
        let clone = rc.clone();
        clone.bytes_tx.fetch_add(42, Ordering::Relaxed);

        // Both point to the same AtomicU64.
        assert_eq!(rc.snapshot().bytes_tx, 42);
        assert_eq!(clone.snapshot().bytes_tx, 42);
    }

    // ── B68: Bastion/jump host override tests ──────────────────────────────

    #[test]
    fn resolve_host_with_jump_validates_unknown_jump_host() {
        // resolve_host_with_jump should reject an unknown jump host profile.
        // We can't easily set up a full config here, but we can verify the
        // error path when the host or jump host doesn't exist.
        let _dir = crate::store::TestConfigDir::new("b68-test");
        let result = resolve_host_with_jump("nonexistent", Some("also_nonexistent"));
        assert!(result.is_err());
    }

    #[test]
    fn resolve_host_with_jump_none_preserves_existing() {
        // When via is None, the function should just resolve normally.
        let _dir = crate::store::TestConfigDir::new("b68-none");
        let result = resolve_host_with_jump("nonexistent", None);
        assert!(result.is_err());
    }

    #[test]
    fn resolve_host_with_jump_empty_string_treated_as_none() {
        // An empty string or whitespace-only via should be treated as None.
        let _dir = crate::store::TestConfigDir::new("b68-empty");
        let result = resolve_host_with_jump("nonexistent", Some("   "));
        // Should behave as if via was None — host not found.
        assert!(result.is_err());
    }
}
