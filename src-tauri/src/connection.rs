use crate::transport::Session;
use anyhow::{anyhow, Result};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
        Arc, Mutex as StdMutex,
    },
    time::{Duration, Instant},
};
use tokio::sync::{watch, Mutex};
use uuid::Uuid;

use crate::{
    app_state::app_state,
    embedded_ssh::{connect_embedded_ssh_with_config, session_timeout_ms},
    session::resolve_host,
    store::load_config,
    types::{AppConfig, AutoReuseStatus, ConnectionStatus, HostProfile},
};

/// How often the supervisor probes each retained connection's liveness (K5).
const PROBE_INTERVAL: Duration = Duration::from_secs(30);
/// Maximum wait for an acknowledged supervisor probe.
const PROBE_TIMEOUT_MS: u32 = 5_000;
/// Reconnect backoff bounds (K5): first retry after BASE, doubling up to MAX.
const RECONNECT_BACKOFF_BASE: Duration = Duration::from_secs(5);
const RECONNECT_BACKOFF_MAX: Duration = Duration::from_secs(300);
/// Timeout (seconds) for a reconnect attempt.
const RECONNECT_TIMEOUT_SECS: u64 = 30;
const DEFAULT_RETAINED_IDLE_TTL_SECS: u64 = 1800;

fn retained_idle_ttl() -> Duration {
    Duration::from_secs(
        std::env::var("AGENT2SSH_RETAINED_IDLE_TTL_SECS")
            .ok()
            .and_then(|value| value.parse().ok())
            .unwrap_or(DEFAULT_RETAINED_IDLE_TTL_SECS),
    )
}

/// T2-11: Connection drop signal.
/// When a connection is dropped, the watch channel sends `false` to all
/// subscribers, allowing blocking tasks (exec, SFTP, terminal) to cancel
/// their pending operations on that connection.
pub type DropSignal = watch::Sender<bool>;
pub type DropReceiver = watch::Receiver<bool>;

/// Health/liveness bookkeeping for one retained connection (K5).
#[derive(Default)]
struct ConnectionHealth {
    healthy: bool,
    reconnecting: bool,
    last_error: Option<String>,
    last_contact_at: Option<chrono::DateTime<chrono::Utc>>,
    consecutive_failures: u32,
    /// Earliest instant at which the next reconnect attempt may run (backoff).
    next_attempt: Option<Instant>,
}

/// A retained embedded SSH connection plus its health state. The session lives
/// behind a `std` mutex so the blocking supervisor (keepalive probe / reconnect)
/// can touch it inside `spawn_blocking` without holding a tokio lock across an
/// `.await`.
pub struct RetainedConnection {
    session: Arc<StdMutex<Option<Session>>>,
    health: Arc<StdMutex<ConnectionHealth>>,
    /// T2-11: Drop signal — sends `false` when connection drops.
    /// Blocking tasks subscribe to this to cancel their pending operations.
    drop_tx: DropSignal,
    lifetime: Arc<Lifetime>,
    automatic: bool,
    /// What the connection was made to, so a later edit of the host profile
    /// (another address, user, key or jump host) stops it being lent out.
    profile_key: [u8; 32],
    last_used: Instant,
    reuse_count: u64,
}

const AUTO_IDLE: Duration = Duration::from_secs(120);
const MAX_AUTO_CONNECTIONS: usize = 16;
const AUTO_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Default)]
pub(crate) struct ConnectionStore {
    entries: HashMap<String, RetainedConnection>,
    pending: HashMap<String, Pending>,
    daemon: Option<crate::ws_drain::ShutdownToken>,
    automatic: bool,
}

type DialResult = Option<Result<Uuid, String>>;

struct Pending {
    key: [u8; 32],
    automatic: bool,
    result: watch::Sender<DialResult>,
}

#[derive(Default)]
struct Metrics {
    established: AtomicU64,
    reused: AtomicU64,
    joined: AtomicU64,
    fallbacks: AtomicU64,
    idle_reaped: AtomicU64,
    connect_ms: AtomicU64,
    wait_ms: AtomicU64,
}

static METRICS: std::sync::LazyLock<Metrics> = std::sync::LazyLock::new(Metrics::default);

pub fn auto_reuse_metrics() -> serde_json::Value {
    serde_json::json!({
        "established": METRICS.established.load(Ordering::Relaxed),
        "reused_channels": METRICS.reused.load(Ordering::Relaxed),
        "joined": METRICS.joined.load(Ordering::Relaxed),
        "fallbacks": METRICS.fallbacks.load(Ordering::Relaxed),
        "idle_reaped": METRICS.idle_reaped.load(Ordering::Relaxed),
        "connect_ms": METRICS.connect_ms.load(Ordering::Relaxed),
        "wait_ms": METRICS.wait_ms.load(Ordering::Relaxed),
    })
}

static IDLE_CHANGED: tokio::sync::Notify = tokio::sync::Notify::const_new();

/// A retired transport stays registered until the last operation releases it.
/// The clock starts at release, even for a transfer longer than the idle TTL.
struct Lifetime {
    id: Uuid,
    retired: AtomicBool,
    opened: AtomicBool,
    borrowers: AtomicUsize,
    last_release: StdMutex<Instant>,
}

impl Lifetime {
    fn new(id: Uuid) -> Self {
        Self {
            id,
            retired: AtomicBool::new(false),
            opened: AtomicBool::new(false),
            borrowers: AtomicUsize::new(0),
            last_release: StdMutex::new(Instant::now()),
        }
    }

    fn idle_since(&self) -> Option<Instant> {
        let last = self.last_release.lock().unwrap();
        (self.borrowers.load(Ordering::Acquire) == 0).then_some(*last)
    }
}

impl Drop for Lifetime {
    fn drop(&mut self) {
        crate::lifecycle::close_and_log(&self.id.to_string(), None);
    }
}

pub(crate) struct Loan {
    lifetime: Arc<Lifetime>,
    key: [u8; 32],
    automatic: bool,
}

impl Drop for Loan {
    fn drop(&mut self) {
        let mut last = self.lifetime.last_release.lock().unwrap();
        if self.lifetime.borrowers.fetch_sub(1, Ordering::AcqRel) == 1 {
            *last = Instant::now();
            if self.automatic {
                IDLE_CHANGED.notify_one();
            }
        }
    }
}

impl Drop for RetainedConnection {
    fn drop(&mut self) {
        self.lifetime.retired.store(true, Ordering::Release);
        self.drop_tx.send_replace(false);
        if let Ok(mut slot) = self.session.lock() {
            if let Some(session) = slot.take() {
                if !session.has_other_handles() {
                    session.abort();
                }
            }
        }
    }
}

impl RetainedConnection {
    fn usable(&self, key: [u8; 32]) -> bool {
        self.profile_key == key
            && self
                .health
                .lock()
                .is_ok_and(|h| h.healthy && !h.reconnecting)
            && self
                .session
                .lock()
                .is_ok_and(|slot| slot.as_ref().is_some_and(Session::accepts_new_leases))
    }

    fn borrow(&mut self, timeout_secs: u64) -> Option<Session> {
        let slot = self.session.lock().ok()?;
        let live = slot.as_ref()?;
        if !live.accepts_new_leases() {
            return None;
        }
        self.last_used = Instant::now();
        self.reuse_count = self.reuse_count.saturating_add(1);
        let mut session = live.lease(session_timeout_ms(timeout_secs));
        self.lifetime.borrowers.fetch_add(1, Ordering::AcqRel);
        session.loan = Some(Arc::new(Loan {
            lifetime: self.lifetime.clone(),
            key: self.profile_key,
            automatic: self.automatic,
        }));
        Some(session)
    }
}

pub async fn start_daemon_connections(shutdown: crate::ws_drain::ShutdownToken) {
    let mut store = connections().lock().await;
    store.automatic = std::env::var("AGENT2SSH_AUTO_REUSE").as_deref() != Ok("0");
    store.daemon = Some(shutdown.clone());
    if store.automatic {
        tokio::spawn(reap_automatic(shutdown));
    }
}

pub async fn close_daemon_connections() {
    let mut store = connections().lock().await;
    for (_, pending) in store.pending.drain() {
        pending
            .result
            .send_replace(Some(Err("daemon shutting down".into())));
    }
    store.entries.clear();
}

impl ConnectionStore {
    fn reap_idle(&mut self, now: Instant, ttl: Duration) -> Option<Instant> {
        let mut next = None;
        self.entries.retain(|_, entry| {
            if !entry.automatic {
                return true;
            }
            let Some(last) = entry.lifetime.idle_since() else {
                return true;
            };
            let expiry = last + ttl;
            if expiry <= now {
                METRICS.idle_reaped.fetch_add(1, Ordering::Relaxed);
                return false;
            }
            next = Some(next.map_or(expiry, |at: Instant| at.min(expiry)));
            true
        });
        next
    }

    fn make_room(&mut self) -> bool {
        let count = self.entries.values().filter(|e| e.automatic).count()
            + self.pending.values().filter(|p| p.automatic).count();
        if count < MAX_AUTO_CONNECTIONS {
            return true;
        }
        let oldest = self
            .entries
            .iter()
            .filter(|(_, e)| e.automatic)
            .filter_map(|(name, e)| e.lifetime.idle_since().map(|last| (last, name.clone())))
            .min();
        if let Some((_, name)) = oldest {
            self.entries.remove(&name);
            return true;
        }
        false
    }

    fn cancel_pending(&mut self, name: &str, reason: &str) -> bool {
        if let Some(pending) = self.pending.remove(name) {
            pending.result.send_replace(Some(Err(reason.into())));
            return true;
        }
        false
    }
}

async fn reap_automatic(shutdown: crate::ws_drain::ShutdownToken) {
    loop {
        let next = connections()
            .lock()
            .await
            .reap_idle(Instant::now(), AUTO_IDLE);
        tokio::select! {
            _ = shutdown.cancelled() => return,
            _ = IDLE_CHANGED.notified() => (),
            _ = async {
                match next {
                    Some(at) => tokio::time::sleep_until(at.into()).await,
                    None => std::future::pending().await,
                }
            } => (),
        }
    }
}

/// The parts of a host profile that decide where a connection goes and who it
/// authenticates as. A retained connection is only lent to an exec whose profile
/// still produces the same key.
fn profile_key(host: &HostProfile) -> [u8; 32] {
    let mut digest = Sha256::new();
    digest.update(host.port.unwrap_or(22).to_be_bytes());
    for field in [
        Some(host.name.as_str()),
        Some(host.host.as_str()),
        host.user.as_deref(),
        host.key_path.as_deref(),
        host.jump_host.as_deref(),
        host.proxy_id.as_deref(),
        host.password.as_deref(),
        host.passphrase.as_deref(),
    ] {
        digest.update([u8::from(field.is_some())]);
        if let Some(value) = field {
            digest.update(value.len().to_be_bytes());
            digest.update(value.as_bytes());
        }
    }
    digest.finalize().into()
}

/// Include all jump profiles and proxy endpoints, as changing either can
/// change the actual connection without editing the final host profile.
pub fn connection_identity(host: &HostProfile) -> Result<[u8; 32]> {
    connection_key_for_config(host, &load_config()?)
}

pub fn connection_key_for_config(
    host: &HostProfile,
    config: &crate::types::AppConfig,
) -> Result<[u8; 32]> {
    let mut digest = Sha256::new();
    let mut current = host;
    let mut seen = std::collections::HashSet::new();
    loop {
        if !seen.insert(&current.name) {
            return Err(anyhow!("cyclic jump host chain"));
        }
        if seen.len() > 5 {
            return Err(anyhow!("too many nested jump hosts"));
        }
        digest.update(profile_key(current));
        if let Some(id) = current
            .proxy_id
            .as_deref()
            .map(str::trim)
            .filter(|id| !id.is_empty())
        {
            let proxy = config
                .proxies
                .iter()
                .find(|proxy| proxy.id == id)
                .ok_or_else(|| anyhow!("unknown proxy profile: {id}"))?;
            digest.update(serde_json::to_vec(&(
                &proxy.protocol,
                &proxy.host,
                proxy.port,
                &proxy.username,
                &proxy.password,
            ))?);
        }
        let Some(jump) = current
            .jump_host
            .as_deref()
            .map(str::trim)
            .filter(|jump| !jump.is_empty())
        else {
            break;
        };
        current = config
            .hosts
            .iter()
            .find(|profile| profile.name == jump)
            .ok_or_else(|| anyhow!("unknown jump host profile: {jump}"))?;
    }
    Ok(digest.finalize().into())
}

type ConnectionHandleSnapshot = (
    String,
    Arc<StdMutex<Option<Session>>>,
    Arc<StdMutex<ConnectionHealth>>,
    DropSignal,
    [u8; 32],
);

/// T2-11: Get a drop receiver for a specific host.
/// Returns `None` if no retained connection exists.
/// The receiver yields `false` when the connection drops, allowing
/// blocking tasks to cancel their pending operations.
pub async fn subscribe_drop(host_name: &str) -> Option<DropReceiver> {
    let store = connections().lock().await;
    store
        .entries
        .get(host_name)
        .map(|conn| conn.drop_tx.subscribe())
}

// Process-local connection stores, delegated to AppState (P2 #5).
static SUPERVISOR_STARTED: AtomicBool = AtomicBool::new(false);

fn connections() -> &'static Mutex<ConnectionStore> {
    &app_state().connections
}

fn connection_status(
    name: &str,
    key: Option<[u8; 32]>,
    store: &ConnectionStore,
) -> ConnectionStatus {
    let entry = store.entries.get(name);
    let pending = store.pending.get(name);
    let mut status = ConnectionStatus {
        host: name.into(),
        state: "not_connected".into(),
        ..Default::default()
    };
    let Some(entry) = entry else {
        if pending.is_some_and(|p| p.automatic) {
            status.auto_reuse = Some(AutoReuseStatus {
                state: "connecting".into(),
                active_channels: 0,
                reused_channels: 0,
                idle_remaining_secs: None,
            });
        } else {
            status.attempt = crate::connection_diagnostics::newest_attempt(name);
            if let Some(attempt) = &status.attempt {
                status.state = if !attempt.finished {
                    attempt.phase.clone()
                } else if attempt.phase == "disconnected" {
                    "disconnected".into()
                } else if attempt.error.is_some() {
                    "failed".into()
                } else {
                    "disconnected".into()
                };
            }
        }
        return status;
    };
    let current = key == Some(entry.profile_key);
    let slot = entry.session.lock().unwrap();
    let live = slot.as_ref();
    let usable = live.is_some_and(Session::accepts_new_leases);
    let active_channels = live.map_or(0, Session::active_channels);
    let channels = live.map_or(0, Session::reused_channels);
    if entry.automatic {
        if current && usable {
            let idle = entry.lifetime.idle_since();
            status.auto_reuse = Some(AutoReuseStatus {
                state: if idle.is_some() { "idle" } else { "active" }.into(),
                active_channels,
                reused_channels: channels.saturating_sub(1),
                idle_remaining_secs: idle
                    .map(|last| AUTO_IDLE.saturating_sub(last.elapsed()).as_secs()),
            });
        }
        return status;
    }
    let health = entry.health.lock().unwrap();
    status.attempt = crate::connection_diagnostics::newest_attempt(name);
    status.connected = live.is_some();
    status.healthy = health.healthy && usable && current;
    status.reconnecting = current && health.reconnecting;
    status.last_error = if !current {
        Some(
            "host profile changed or was removed; connect again to retain the current profile"
                .into(),
        )
    } else {
        health
            .last_error
            .clone()
            .or_else(|| (!usable).then(|| "retained connection is unavailable".into()))
    };
    status.state = if status.reconnecting {
        "recovering"
    } else if status.healthy {
        "connected"
    } else if health.consecutive_failures > 0 {
        "recovery_failed"
    } else if status.connected {
        "unhealthy"
    } else {
        "disconnected"
    }
    .into();
    status.active_channels = active_channels;
    status.reused_channels = channels;
    status.reuse_count = entry.reuse_count;
    status.last_use_age_secs = Some(entry.last_used.elapsed().as_secs());
    status.last_contact_at = health.last_contact_at;
    status
}

pub async fn list_active_connections() -> Vec<ConnectionStatus> {
    let Ok(config) = load_config() else {
        return Vec::new();
    };
    let store = connections().lock().await;
    let mut orphaned: Vec<_> = store
        .entries
        .iter()
        .filter(|(name, entry)| !entry.automatic && !config.hosts.iter().any(|h| &h.name == *name))
        .map(|(name, _)| name.as_str())
        .collect();
    orphaned.sort_unstable();
    config
        .hosts
        .iter()
        .map(|h| connection_status(&h.name, connection_key_for_config(h, &config).ok(), &store))
        .chain(
            orphaned
                .into_iter()
                .map(|name| connection_status(name, None, &store)),
        )
        .collect()
}

#[derive(Clone, Copy, PartialEq)]
enum Intent {
    Borrow,
    Retain,
    Replace,
}

/// One handshake per host and profile. The worker owns the handshake, so a
/// short-lived caller can leave without cancelling the other waiters.
async fn acquire(
    host: &HostProfile,
    timeout_secs: u64,
    intent: Intent,
    snapshot: Option<&AppConfig>,
) -> Result<Option<Session>> {
    let name = &host.name;
    if intent == Intent::Borrow {
        let store = connections().lock().await;
        if !store.automatic && !store.entries.contains_key(name) {
            return Ok(None);
        }
    }
    // Loading a profile can touch the credential store. Do it outside the
    // connection table lock so an unrelated host can borrow in parallel.
    let config = load_config()?;
    let key = connection_key_for_config(host, snapshot.unwrap_or(&config))?;
    let current = config.hosts.iter().find(|h| h.name == *name);
    if snapshot.is_none() || intent != Intent::Borrow {
        let current = current.ok_or_else(|| anyhow!("unknown host profile: {name}"))?;
        if connection_key_for_config(current, &config)? != key {
            return Err(anyhow!("connection profile changed before connecting"));
        }
    } else if current.and_then(|profile| connection_key_for_config(profile, &config).ok())
        != Some(key)
    {
        // An approved route can outlive an edit. It must never join or replace
        // a pending dial for the new route, or publish the old one in the pool.
        let mut store = connections().lock().await;
        return Ok(store
            .entries
            .get_mut(name)
            .filter(|entry| !entry.automatic && entry.usable(key))
            .and_then(|entry| entry.borrow(timeout_secs)));
    }
    let mut store = connections().lock().await;
    if store
        .daemon
        .as_ref()
        .is_some_and(|token| token.is_cancelled_now())
    {
        return Err(anyhow!("daemon shutting down"));
    }
    if store.automatic {
        store.reap_idle(Instant::now(), AUTO_IDLE);
    }
    if intent != Intent::Replace {
        if let Some(entry) = store.entries.get_mut(name) {
            if entry.usable(key) {
                if intent == Intent::Borrow {
                    return Ok(entry.borrow(timeout_secs));
                }
                entry.automatic = false;
                entry.last_used = Instant::now();
                ensure_supervisor_running();
                return Ok(None);
            }
            if intent == Intent::Borrow && !entry.automatic {
                // The explicit supervisor owns recovery of this connection.
                return Ok(None);
            }
        }
    }
    if intent == Intent::Borrow && !store.automatic {
        return Ok(None);
    }
    if intent == Intent::Replace || store.pending.get(name).is_some_and(|p| p.key != key) {
        store.cancel_pending(name, "connection replaced or profile changed");
    }
    if store
        .pending
        .get(name)
        .is_some_and(|p| p.result.receiver_count() == 0)
    {
        store.pending.remove(name);
    }

    let automatic = intent == Intent::Borrow;
    let mut result = if let Some(pending) = store.pending.get(name) {
        if pending.automatic {
            METRICS.joined.fetch_add(1, Ordering::Relaxed);
        }
        pending.result.subscribe()
    } else {
        if automatic {
            store.entries.remove(name);
            if !store.make_room() {
                return Ok(None);
            }
        }
        let (sender, receiver) = watch::channel(None);
        store.pending.insert(
            name.clone(),
            Pending {
                key,
                automatic,
                result: sender.clone(),
            },
        );
        tokio::spawn(dial(
            host.clone(),
            snapshot.cloned().unwrap_or(config),
            key,
            automatic,
            sender,
            store.daemon.clone(),
        ));
        receiver
    };
    drop(store);

    let started = Instant::now();
    result
        .changed()
        .await
        .map_err(|_| anyhow!("SSH connection attempt ended"))?;
    if automatic {
        METRICS
            .wait_ms
            .fetch_add(started.elapsed().as_millis() as u64, Ordering::Relaxed);
    }
    let outcome = result.borrow_and_update().clone();
    let id = outcome
        .ok_or_else(|| anyhow!("missing SSH connection result"))?
        .map_err(|e| anyhow!(e))?;

    let mut store = connections().lock().await;
    let entry = store
        .entries
        .get_mut(name)
        .filter(|entry| entry.lifetime.id == id)
        .ok_or_else(|| anyhow!("connection removed or changed during setup"))?;
    if intent == Intent::Borrow {
        return entry
            .borrow(timeout_secs)
            .map(Some)
            .ok_or_else(|| anyhow!("SSH connection closed during setup"));
    }
    entry.automatic = false;
    entry.last_used = Instant::now();
    ensure_supervisor_running();
    Ok(None)
}

async fn dial(
    host: HostProfile,
    config: crate::types::AppConfig,
    key: [u8; 32],
    automatic: bool,
    result: watch::Sender<DialResult>,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
) {
    let name = host.name.clone();
    let timeout = if automatic {
        AUTO_CONNECT_TIMEOUT
    } else {
        Duration::from_secs(60)
    };
    let started = Instant::now();
    let worker = tokio::task::spawn_blocking(move || {
        connect_embedded_ssh_with_config(&host, timeout.as_secs(), &config)
    });
    let candidate = tokio::select! {
        _ = result.closed() => Err(anyhow!("connection attempt abandoned")),
        _ = async {
            match shutdown {
                Some(token) => token.cancelled().await,
                None => std::future::pending().await,
            }
        } => Err(anyhow!("daemon shutting down")),
        outcome = tokio::time::timeout(timeout, worker) => match outcome {
            Ok(Ok(session)) => session,
            Ok(Err(error)) => Err(anyhow!("embedded connection task failed: {error}")),
            Err(_) => Err(anyhow!("SSH connection timed out after {}s", timeout.as_secs())),
        },
    };
    let candidate = candidate.and_then(|session| {
        if connection_identity(&resolve_host(&name)?).ok() != Some(key) {
            return Err(anyhow!("connection profile changed while connecting"));
        }
        Ok(session)
    });
    let mut store = connections().lock().await;
    if !store
        .pending
        .get(&name)
        .is_some_and(|p| p.result.same_channel(&result))
    {
        return;
    }
    store.pending.remove(&name);
    if result.receiver_count() == 0 {
        return;
    }
    let outcome = candidate.and_then(|session| {
        if store
            .daemon
            .as_ref()
            .is_some_and(|token| token.is_cancelled_now())
        {
            return Err(anyhow!("daemon shutting down"));
        }
        let id = Uuid::new_v4();
        crate::lifecycle::LifecycleRegistry::reserve(
            &crate::app_state::lifecycle(),
            &id.to_string(),
            crate::app_state::ResourceKind::Connection,
            crate::app_state::ResourceOwner::Headless(Uuid::new_v4()),
        )?
        .activate()?;
        store.entries.insert(
            name,
            RetainedConnection {
                session: Arc::new(StdMutex::new(Some(session))),
                health: Arc::new(StdMutex::new(ConnectionHealth {
                    healthy: true,
                    last_contact_at: Some(chrono::Utc::now()),
                    ..Default::default()
                })),
                drop_tx: watch::channel(true).0,
                lifetime: Arc::new(Lifetime::new(id)),
                automatic,
                profile_key: key,
                last_used: Instant::now(),
                reuse_count: 0,
            },
        );
        if automatic {
            METRICS.established.fetch_add(1, Ordering::Relaxed);
            METRICS
                .connect_ms
                .fetch_add(started.elapsed().as_millis() as u64, Ordering::Relaxed);
            IDLE_CHANGED.notify_one();
        } else {
            ensure_supervisor_running();
        }
        Ok(id)
    });
    result.send_replace(Some(outcome.map_err(|e| format!("{e:#}"))));
}

/// Share only the authenticated transport. Opening a session channel or a
/// fresh SFTP subsystem is the last point where a fallback is safe.
pub(crate) async fn open_operation<T: Send + 'static>(
    host: &HostProfile,
    timeout_secs: u64,
    snapshot: Option<Arc<AppConfig>>,
    open: impl Fn(&Session) -> Result<T, crate::transport::Error> + Send + Copy + 'static,
) -> Result<(Session, T)> {
    let (automatic, shutdown) = {
        let store = connections().lock().await;
        (store.automatic, store.daemon.clone())
    };
    let budget = Duration::from_millis(u64::from(session_timeout_ms(timeout_secs)));
    let start = Instant::now();
    let operation = async {
        let mut retry = false;
        loop {
            let lease = acquire(host, timeout_secs, Intent::Borrow, snapshot.as_deref()).await?;
            let Some(session) = lease else { break };
            let remaining = budget.saturating_sub(start.elapsed());
            let bound = remaining.min(Duration::from_secs(5));
            session.set_timeout(bound.as_millis().max(1) as u32);
            let (session, result) = tokio::task::spawn_blocking(move || {
                let result = open(&session);
                (session, result)
            })
            .await?;
            match result {
                Ok(channel) => {
                    session.set_timeout(session_timeout_ms(timeout_secs));
                    if let Some(loan) = &session.loan {
                        if loan.automatic && loan.lifetime.opened.swap(true, Ordering::AcqRel) {
                            METRICS.reused.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                    return Ok((session, channel));
                }
                Err(error) => {
                    let auto = session.loan.as_ref().is_some_and(|loan| loan.automatic);
                    if auto {
                        METRICS.fallbacks.fetch_add(1, Ordering::Relaxed);
                    }
                    if auto {
                        check_profile(&session, host)?;
                    }
                    if !auto || session.accepts_new_leases() {
                        // A full server (MaxSessions) can still serve the existing channels.
                        break;
                    }
                    if retry {
                        return Err(error.into());
                    }
                    retry = true;
                }
            }
        }

        // Independent connection for a full pool, a busy server or a process
        // that has no daemon. Never publish it over a healthy retained entry.
        let host = host.clone();
        let remaining = budget.saturating_sub(start.elapsed());
        let timeout = if automatic {
            remaining.as_secs().max(1)
        } else {
            timeout_secs
        };
        tokio::task::spawn_blocking(move || {
            let session = if let Some(config) = snapshot {
                connect_embedded_ssh_with_config(&host, timeout, &config)?
            } else if automatic {
                let config = load_config()?;
                let key = connection_key_for_config(&host, &config)?;
                if connection_identity(&resolve_host(&host.name)?)? != key {
                    return Err(anyhow!("connection profile changed before connecting"));
                }
                let session = connect_embedded_ssh_with_config(&host, timeout, &config)?;
                if connection_identity(&resolve_host(&host.name)?)? != key {
                    return Err(anyhow!("connection profile changed while connecting"));
                }
                session
            } else {
                crate::embedded_ssh::connect_embedded_ssh(&host, timeout)?
            };
            let channel = open(&session)?;
            session.set_timeout(session_timeout_ms(timeout_secs));
            Ok((session, channel))
        })
        .await?
    };
    let Some(shutdown) = shutdown else {
        return operation.await;
    };
    tokio::select! {
        biased;
        _ = shutdown.cancelled() => Err(anyhow!("daemon shutting down before dispatch")),
        result = tokio::time::timeout(budget, operation) => {
            result.map_err(|_| anyhow!("SSH connection timed out before dispatch"))?
        }
    }
}

fn check_profile(session: &Session, host: &HostProfile) -> Result<()> {
    if let Some(loan) = &session.loan {
        if loan.automatic && connection_identity(&resolve_host(&host.name)?)? != loan.key {
            return Err(anyhow!("connection profile changed before dispatch"));
        }
    }
    Ok(())
}

pub(crate) fn check_route(session: &Session, host: &HostProfile) -> Result<()> {
    if session
        .loan
        .as_ref()
        .is_some_and(|loan| loan.lifetime.retired.load(Ordering::Acquire))
    {
        return Err(anyhow!("SSH connection retired before dispatch"));
    }
    check_profile(session, host)
}

pub async fn connect_host(host_name: &str) -> Result<()> {
    acquire(&resolve_host(host_name)?, 60, Intent::Retain, None).await?;
    Ok(())
}

pub async fn reconnect_host(host_name: &str) -> Result<()> {
    acquire(&resolve_host(host_name)?, 60, Intent::Replace, None).await?;
    Ok(())
}

/// Use the checked host and jump/proxy snapshot for the actual dial.
pub async fn connect_host_with_config(
    host: &HostProfile,
    config: &AppConfig,
    reconnect: bool,
) -> Result<()> {
    let intent = if reconnect {
        Intent::Replace
    } else {
        Intent::Retain
    };
    acquire(host, 60, intent, Some(config)).await?;
    Ok(())
}

pub async fn disconnect_host(host_name: &str) -> Result<()> {
    disconnect_host_with_route(host_name, None).await
}

pub async fn disconnect_host_with_route(
    host_name: &str,
    route: Option<&crate::route_binding::ExpectedRoute>,
) -> Result<()> {
    let removed = {
        let mut store = connections().lock().await;
        if let Some(route) = route {
            crate::route_binding::validate_routes(
                &load_config()?,
                &[host_name.to_owned()],
                std::slice::from_ref(route),
            )?;
        }
        let pending = store.cancel_pending(host_name, "connection disconnected during setup");
        store.entries.remove(host_name).is_some() || pending
    };
    if !removed {
        resolve_host(host_name)?;
    }
    crate::connection_diagnostics::mark_disconnected(host_name);
    Ok(())
}

/// Spawn the background supervisor once. It periodically probes every retained
/// connection and reconnects dropped ones with exponential backoff (K5).
fn ensure_supervisor_running() {
    if SUPERVISOR_STARTED.swap(true, Ordering::SeqCst) {
        return;
    }
    tokio::spawn(async move {
        loop {
            tokio::time::sleep(PROBE_INTERVAL).await;
            supervise_all().await;
        }
    });
}

/// Retained sessions are reclaimed after an idle interval. A connection with
/// an active borrower is refreshed until that borrower releases its handle.
async fn reap_idle_connections() {
    reap_idle_connections_at(Instant::now(), retained_idle_ttl()).await;
}

async fn reap_idle_connections_at(now: Instant, ttl: Duration) {
    if ttl.is_zero() {
        return;
    }
    let mut store = connections().lock().await;
    store
        .entries
        .retain(|_, entry| entry.automatic || retain_if_active(entry, now, ttl));
}

fn retain_if_active(entry: &mut RetainedConnection, now: Instant, ttl: Duration) -> bool {
    let Ok(mut slot) = entry.session.try_lock() else {
        return true;
    };
    if slot.as_ref().is_some_and(Session::has_other_handles) {
        entry.last_used = now;
        return true;
    }
    if now.saturating_duration_since(entry.last_used) < ttl {
        return true;
    }
    if let Some(session) = slot.take() {
        session.abort();
    }
    entry.drop_tx.send_replace(false);
    false
}

/// One supervision pass over all retained connections.
async fn supervise_all() {
    reap_idle_connections().await;
    // Snapshot host names + handles so we don't hold the map lock across awaits.
    let handles: Vec<ConnectionHandleSnapshot> = {
        let store = connections().lock().await;
        store
            .entries
            .iter()
            .filter(|(_, conn)| !conn.automatic)
            .map(|(name, conn)| {
                (
                    name.clone(),
                    conn.session.clone(),
                    conn.health.clone(),
                    conn.drop_tx.clone(),
                    conn.profile_key,
                )
            })
            .collect()
    };

    for (name, session, health, drop_tx, key) in handles {
        supervise_one(&name, session, health, drop_tx, key).await;
    }
}

/// Whether the map still holds the exact connection entry `session` belongs
/// to. `disconnect_host` removes entries (and `connect_host` replaces them with
/// fresh Arcs), so an in-flight reconnect must re-verify before publishing a
/// restored session.
async fn connection_still_retained(name: &str, session: &Arc<StdMutex<Option<Session>>>) -> bool {
    let store = connections().lock().await;
    store
        .entries
        .get(name)
        .is_some_and(|entry| Arc::ptr_eq(&entry.session, session))
}

async fn supervise_one(
    name: &str,
    session: Arc<StdMutex<Option<Session>>>,
    health: Arc<StdMutex<ConnectionHealth>>,
    drop_tx: DropSignal,
    key: [u8; 32],
) {
    if !connection_still_retained(name, &session).await {
        return;
    }
    if resolve_host(name)
        .and_then(|host| connection_identity(&host))
        .ok()
        != Some(key)
    {
        if let Ok(mut state) = health.lock() {
            state.healthy = false;
            state.reconnecting = false;
            state.last_error = Some("host profile changed or was removed".into());
        }
        drop_tx.send_replace(false);
        return;
    }
    // Probe liveness with a keepalive in a blocking task.
    let probe_session = session.clone();
    let probe = tokio::task::spawn_blocking(move || {
        // Clone the handle out and let go of the lock before probing: the probe
        // waits on the network, and the lock is what a borrower needs.
        let live = probe_session
            .lock()
            .map_err(|_| "session lock poisoned".to_string())?
            .as_ref()
            .cloned();
        match live {
            Some(s) if s.accepts_new_leases() => s
                .lease(PROBE_TIMEOUT_MS)
                .keepalive_send()
                .map(|_| ())
                .map_err(|e| e.to_string()),
            Some(_) => Err("retained connection is no longer eligible for borrowing".into()),
            None => Err("no live session".to_string()),
        }
    })
    .await;

    let probe_ok = matches!(probe, Ok(Ok(())));
    if probe_ok {
        if let Ok(mut h) = health.lock() {
            h.healthy = true;
            h.last_contact_at = Some(chrono::Utc::now());
            h.reconnecting = false;
            h.last_error = None;
            h.consecutive_failures = 0;
            h.next_attempt = None;
        }
        return;
    }

    // Record the failure and decide whether a reconnect attempt is due.
    let err_msg = match probe {
        Ok(Err(e)) => e,
        Err(e) => format!("probe task failed: {e}"),
        Ok(Ok(())) => unreachable!(),
    };
    // T2-11: Broadcast connection drop to all subscribers
    drop_tx.send_replace(false);
    let attempt_due = {
        let Ok(mut h) = health.lock() else { return };
        h.healthy = false;
        h.last_error = Some(err_msg);
        match h.next_attempt {
            Some(at) if Instant::now() < at => false,
            _ => {
                h.reconnecting = true;
                true
            }
        }
    };
    if !attempt_due {
        return;
    }

    // Reconnect using the very snapshot whose identity is checked, so a
    // jump/proxy edit during authentication cannot mix two configurations.
    let config = match load_config() {
        Ok(config) => config,
        Err(error) => {
            finish_reconnect(&health, Err(error.to_string()));
            return;
        }
    };
    let Some(host) = config.hosts.iter().find(|host| host.name == name).cloned() else {
        finish_reconnect(&health, Err("host profile gone".into()));
        return;
    };
    if connection_key_for_config(&host, &config).ok() != Some(key) {
        finish_reconnect(
            &health,
            Err("host profile changed; connect again to retain it".into()),
        );
        return;
    }
    let new_session = tokio::task::spawn_blocking(move || {
        connect_embedded_ssh_with_config(&host, RECONNECT_TIMEOUT_SECS, &config)
    })
    .await;

    match new_session {
        Ok(Ok(s)) => {
            // The entry may have been removed by `disconnect_host` (or replaced
            // by a fresh `connect_host`) while the reconnect was in flight.
            // Writing into the orphaned slot would leak the fresh session and
            // the `restored` signal would contradict the explicit disconnect.
            let current = resolve_host(name)
                .and_then(|host| connection_identity(&host))
                .ok()
                == Some(key);
            let mut candidate = Some(s);
            if current {
                let store = connections().lock().await;
                if store
                    .entries
                    .get(name)
                    .is_some_and(|entry| Arc::ptr_eq(&entry.session, &session))
                {
                    if let Ok(mut guard) = session.lock() {
                        *guard = candidate.take();
                        drop_tx.send_replace(true);
                        finish_reconnect(&health, Ok(()));
                    }
                }
            }
            if let Some(unused) = candidate {
                unused.abort();
                finish_reconnect(
                    &health,
                    Err("connection removed or changed during reconnect".to_string()),
                );
            }
        }
        Ok(Err(e)) => finish_reconnect(&health, Err(e.to_string())),
        Err(e) => finish_reconnect(&health, Err(format!("reconnect task failed: {e}"))),
    }
}

/// Update health after a reconnect attempt: clear state on success, or schedule
/// the next attempt with exponential backoff on failure.
fn finish_reconnect(health: &Arc<StdMutex<ConnectionHealth>>, result: Result<(), String>) {
    let Ok(mut h) = health.lock() else { return };
    h.reconnecting = false;
    match result {
        Ok(()) => {
            h.healthy = true;
            h.last_contact_at = Some(chrono::Utc::now());
            h.last_error = None;
            h.consecutive_failures = 0;
            h.next_attempt = None;
        }
        Err(e) => {
            h.healthy = false;
            h.last_error = Some(e);
            h.consecutive_failures = h.consecutive_failures.saturating_add(1);
            h.next_attempt = Some(Instant::now() + backoff_delay(h.consecutive_failures));
        }
    }
}

/// Exponential backoff: BASE * 2^(failures-1), capped at MAX.
fn backoff_delay(failures: u32) -> Duration {
    if failures == 0 {
        return RECONNECT_BACKOFF_BASE;
    }
    let shift = failures.saturating_sub(1).min(16);
    let scaled = RECONNECT_BACKOFF_BASE
        .checked_mul(1u32 << shift)
        .unwrap_or(RECONNECT_BACKOFF_MAX);
    scaled.min(RECONNECT_BACKOFF_MAX)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn host(name: &str) -> HostProfile {
        HostProfile {
            name: name.into(),
            host: "10.0.0.5".into(),
            user: Some("deploy".into()),
            port: Some(22),
            key_path: Some("/keys/id".into()),
            ..HostProfile::default()
        }
    }

    /// A retained connection is lent only while the profile still describes it.
    #[test]
    fn profile_key_changes_with_where_and_who_but_not_with_labels() {
        let base = profile_key(&host("web1"));
        assert_eq!(base, profile_key(&host("web1")));

        // An unset port is port 22, so spelling it out changes nothing.
        let mut unset_port = host("web1");
        unset_port.port = None;
        assert_eq!(base, profile_key(&unset_port));

        // Labels and policy say nothing about the connection.
        let mut relabelled = host("web1");
        relabelled.tags = vec!["prod".into()];
        relabelled.env = Some("prod".into());
        assert_eq!(base, profile_key(&relabelled));

        // Anything that decides where it goes or who it is does.
        let edits: [fn(&mut HostProfile); 8] = [
            |h| h.host = "10.0.0.6".into(),
            |h| h.port = Some(2222),
            |h| h.user = Some("root".into()),
            |h| h.key_path = Some("/keys/other".into()),
            |h| h.jump_host = Some("bastion".into()),
            |h| h.proxy_id = Some("corp".into()),
            |h| h.password = Some("synthetic-password".into()),
            |h| h.passphrase = Some("synthetic-passphrase".into()),
        ];
        for edit in edits {
            let mut changed = host("web1");
            edit(&mut changed);
            assert_ne!(base, profile_key(&changed));
        }
    }

    #[test]
    fn changing_a_jump_or_proxy_changes_the_retained_identity() {
        let mut final_host = host("target");
        final_host.jump_host = Some("jump".into());
        let mut jump = host("jump");
        jump.proxy_id = Some("proxy".into());
        let mut config = crate::types::AppConfig::default();
        config.hosts.push(jump);
        config.proxies.push(crate::types::ProxyProfile {
            id: "proxy".into(),
            name: "local".into(),
            protocol: crate::types::ProxyProtocol::Socks5,
            host: "127.0.0.1".into(),
            port: 1080,
            username: None,
            password: None,
        });
        let base = connection_key_for_config(&final_host, &config).unwrap();
        config.proxies[0].port = 1081;
        assert_ne!(
            connection_key_for_config(&final_host, &config).unwrap(),
            base
        );
        config.proxies[0].port = 1080;
        config.hosts[0].user = Some("another".into());
        assert_ne!(
            connection_key_for_config(&final_host, &config).unwrap(),
            base
        );
        config.hosts[0].jump_host = Some("jump".into());
        assert!(connection_key_for_config(&final_host, &config).is_err());
    }

    fn test_entry(automatic: bool) -> RetainedConnection {
        let session = Session::new().unwrap();
        let (drop_tx, _) = watch::channel(true);
        let lifecycle_id = Uuid::new_v4();
        let lifecycle = crate::app_state::lifecycle();
        crate::lifecycle::LifecycleRegistry::reserve(
            &lifecycle,
            &lifecycle_id.to_string(),
            crate::app_state::ResourceKind::Connection,
            crate::app_state::ResourceOwner::Headless(Uuid::new_v4()),
        )
        .unwrap()
        .activate()
        .unwrap();
        RetainedConnection {
            session: Arc::new(StdMutex::new(Some(session))),
            health: Arc::new(StdMutex::new(ConnectionHealth::default())),
            drop_tx,
            lifetime: Arc::new(Lifetime::new(lifecycle_id)),
            automatic,
            profile_key: [0; 32],
            last_used: Instant::now(),
            reuse_count: 0,
        }
    }

    #[test]
    fn automatic_idle_time_starts_after_the_last_borrower_leaves() {
        let mut store = ConnectionStore::default();
        let entry = test_entry(true);
        let lifetime = entry.lifetime.clone();
        lifetime.borrowers.store(2, Ordering::Release);
        let loan = || Loan {
            lifetime: lifetime.clone(),
            key: [0; 32],
            automatic: true,
        };
        let first = loan();
        let second = loan();
        store.entries.insert("fixture".into(), entry);
        drop(first);
        assert_eq!(
            store.reap_idle(Instant::now() + AUTO_IDLE * 2, AUTO_IDLE),
            None
        );
        assert!(store.entries.contains_key("fixture"));
        drop(second);
        let expiry = lifetime.idle_since().unwrap() + AUTO_IDLE;
        assert_eq!(
            store.reap_idle(expiry - Duration::from_millis(1), AUTO_IDLE),
            Some(expiry)
        );
        assert_eq!(store.reap_idle(expiry, AUTO_IDLE), None);
        assert!(store.entries.is_empty());
        assert!(lifetime.retired.load(Ordering::Acquire));
    }

    #[test]
    fn automatic_capacity_counts_dials_and_only_evicts_the_oldest_idle_entry() {
        let mut store = ConnectionStore::default();
        store.entries.insert("explicit".into(), test_entry(false));
        let now = Instant::now();
        for i in 0..MAX_AUTO_CONNECTIONS - 1 {
            let entry = test_entry(true);
            *entry.lifetime.last_release.lock().unwrap() = now + Duration::from_secs(i as u64);
            store.entries.insert(i.to_string(), entry);
        }
        let (result, _rx) = watch::channel(None);
        store.pending.insert(
            "dial".into(),
            Pending {
                key: [0; 32],
                automatic: true,
                result,
            },
        );
        assert!(store.make_room());
        assert!(!store.entries.contains_key("0"));
        assert!(store.entries.contains_key("explicit"));
        let active = test_entry(true);
        active.lifetime.borrowers.store(1, Ordering::Release);
        store.entries.insert("busy".into(), active);
        for entry in store.entries.values().filter(|e| e.automatic) {
            entry.lifetime.borrowers.store(1, Ordering::Release);
        }
        assert!(!store.make_room());
        assert_eq!(store.entries.len(), MAX_AUTO_CONNECTIONS);
    }

    #[tokio::test]
    async fn idle_reaper_keeps_a_borrower_then_reclaims_its_connection() {
        let mut entry = test_entry(false);
        let mut drop_rx = entry.drop_tx.subscribe();
        let borrowed = entry.session.lock().unwrap().as_ref().unwrap().lease(1000);
        let now = Instant::now();
        entry.last_used = now - Duration::from_secs(60);
        assert!(retain_if_active(&mut entry, now, Duration::from_secs(30)));
        drop(borrowed);
        assert!(!retain_if_active(
            &mut entry,
            now + Duration::from_secs(31),
            Duration::from_secs(30)
        ));
        assert!(!*drop_rx.borrow_and_update());
    }

    #[tokio::test]
    async fn nothing_is_lent_for_a_host_that_was_never_retained() {
        assert!(
            acquire(&host("never-retained-xyz"), 30, Intent::Borrow, None)
                .await
                .unwrap()
                .is_none()
        );
    }

    #[test]
    fn backoff_grows_then_caps() {
        assert_eq!(backoff_delay(0), RECONNECT_BACKOFF_BASE);
        assert_eq!(backoff_delay(1), RECONNECT_BACKOFF_BASE);
        assert_eq!(backoff_delay(2), RECONNECT_BACKOFF_BASE * 2);
        assert_eq!(backoff_delay(3), RECONNECT_BACKOFF_BASE * 4);
        // Far out, it saturates at the max rather than overflowing.
        assert_eq!(backoff_delay(60), RECONNECT_BACKOFF_MAX);
    }

    #[tokio::test]
    async fn t2_11_drop_signal_propagates() {
        // T2-11: Verify that a watch channel can broadcast drop and restore
        let (tx, rx) = watch::channel(true);
        assert!(*rx.borrow(), "initial state should be connected");

        // Simulate connection drop
        tx.send_replace(false);
        assert!(!*rx.borrow(), "should reflect drop after send(false)");

        // Simulate reconnection
        tx.send_replace(true);
        assert!(*rx.borrow(), "should reflect restore after send(true)");
    }

    #[tokio::test]
    async fn t2_11_subscribe_drop_returns_none_for_unknown_host() {
        let receiver = subscribe_drop("nonexistent-host-xyz").await;
        assert!(receiver.is_none(), "should return None for unknown host");
    }

    #[tokio::test]
    async fn reconnect_result_discarded_when_connection_was_removed() {
        // Regression for the disconnect/reconnect race: a supervisor that
        // reconnects while `disconnect_host` removes the entry must NOT
        // publish the new session or a `restored` drop signal.
        let name = format!("race-probe-{}", Uuid::new_v4());
        let session = Arc::new(StdMutex::new(None));
        let (drop_tx, _drop_rx) = watch::channel(true);
        connections().lock().await.entries.insert(
            name.clone(),
            RetainedConnection {
                session: session.clone(),
                health: Arc::new(StdMutex::new(ConnectionHealth::default())),
                drop_tx,
                lifetime: Arc::new(Lifetime::new(Uuid::new_v4())),
                automatic: false,
                // Any stable value: this test exercises the map/session-Arc
                // race, not the profile-change guard.
                profile_key: [0u8; 32],
                last_used: Instant::now(),
                reuse_count: 0,
            },
        );
        assert!(
            connection_still_retained(&name, &session).await,
            "live entry should be recognized"
        );

        // disconnect_host removes the entry while a reconnect is in flight.
        connections().lock().await.entries.remove(&name);
        assert!(
            !connection_still_retained(&name, &session).await,
            "removed entry must not be recognized"
        );
        // A replaced entry (disconnect + reconnect) has a different session
        // Arc, so the stale supervisor's result is discarded for it too.
        let replacement = Arc::new(StdMutex::new(None));
        connections().lock().await.entries.insert(
            name.clone(),
            RetainedConnection {
                session: replacement,
                health: Arc::new(StdMutex::new(ConnectionHealth::default())),
                drop_tx: watch::channel(true).0,
                lifetime: Arc::new(Lifetime::new(Uuid::new_v4())),
                automatic: false,
                profile_key: [0u8; 32],
                last_used: Instant::now(),
                reuse_count: 0,
            },
        );
        assert!(
            !connection_still_retained(&name, &session).await,
            "replaced entry must not be recognized by the stale session Arc"
        );
        connections().lock().await.entries.remove(&name);
    }
}
