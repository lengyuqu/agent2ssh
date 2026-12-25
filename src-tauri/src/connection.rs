use crate::transport::Session;
use anyhow::{anyhow, Result};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, Ordering},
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
    types::{ConnectionStatus, HostProfile},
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
    /// Lifecycle registry ID (UUID) for this connection. Stored so
    /// `disconnect_host` can close the lifecycle entry by the same ID
    /// that was used to reserve it.
    lifecycle_id: Uuid,
    /// What the connection was made to, so a later edit of the host profile
    /// (another address, user, key or jump host) stops it being lent out.
    profile_key: [u8; 32],
    last_used: Instant,
    reuse_count: u64,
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

pub(crate) fn connection_key_for_config(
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
    store.get(host_name).map(|conn| conn.drop_tx.subscribe())
}

// Process-local connection stores, delegated to AppState (P2 #5).
static SUPERVISOR_STARTED: AtomicBool = AtomicBool::new(false);

fn connections() -> &'static Mutex<HashMap<String, RetainedConnection>> {
    &app_state().connections
}

fn host_locks() -> &'static Mutex<HashMap<String, Arc<Mutex<()>>>> {
    &app_state().host_locks
}

async fn per_host_lock(host_name: &str) -> Arc<Mutex<()>> {
    let mut map = host_locks().lock().await;
    map.entry(host_name.to_string())
        .or_insert_with(|| Arc::new(Mutex::new(())))
        .clone()
}

/// List configured hosts and whether Agent2SSH currently holds an embedded SSH
/// session for them, including liveness/reconnect state (K5).
pub async fn list_active_connections() -> Vec<ConnectionStatus> {
    let config = match load_config() {
        Ok(c) => c,
        Err(_) => return Vec::new(),
    };
    let store = connections().lock().await;
    let mut orphaned: Vec<_> = store
        .keys()
        .filter(|name| !config.hosts.iter().any(|host| host.name == **name))
        .map(String::as_str)
        .collect();
    orphaned.sort_unstable();
    config
        .hosts
        .iter()
        .map(|host| host.name.as_str())
        .chain(orphaned)
        .map(|name| {
            let (connected, healthy, reconnecting, last_error) = match store.get(name) {
                Some(conn) => {
                    let session_present = conn.session.lock().map(|s| s.is_some()).unwrap_or(false);
                    let health = conn.health.lock().ok();
                    let usable = conn.session.try_lock().ok().and_then(|slot| slot.as_ref().map(Session::accepts_new_leases)).unwrap_or(false);
                    let current = config.hosts.iter().find(|host| host.name == name)
                        .and_then(|host| connection_key_for_config(host, &config).ok()) == Some(conn.profile_key);
                    let healthy = health.as_ref().is_some_and(|h| h.healthy) && usable && current;
                    let reconnecting = current && health.as_ref().is_some_and(|h| h.reconnecting);
                    let last_error = if !current {
                        Some("host profile changed or was removed; connect again to retain the current profile".into())
                    } else {
                        health.as_ref().and_then(|h| h.last_error.clone()).or_else(|| (!usable).then(|| "retained connection is unavailable".into()))
                    };
                    (session_present, healthy, reconnecting, last_error)
                }
                None => (false, false, false, None),
            };
            let attempt = crate::connection_diagnostics::newest_attempt(name);
            let health = store.get(name).and_then(|entry| entry.health.lock().ok());
            let state = if reconnecting { "recovering".to_owned() }
                else if healthy { "connected".to_owned() }
                else if health.as_ref().is_some_and(|health| health.consecutive_failures > 0) { "recovery_failed".to_owned() }
                else if connected { "unhealthy".to_owned() }
                else if attempt.as_ref().is_some_and(|attempt| !attempt.finished) {
                    attempt.as_ref().map(|attempt| attempt.phase.clone()).unwrap_or_else(|| "connecting".into())
                } else if attempt.as_ref().is_some_and(|attempt| attempt.phase=="disconnected") { "disconnected".to_owned() }
                else if attempt.as_ref().is_some_and(|attempt| attempt.error.is_some()) { "failed".to_owned() }
                else if attempt.is_none() { "not_connected".to_owned() }
                else { "disconnected".to_owned() };
            let entry = store.get(name);
            let active_channels = entry.and_then(|entry| entry.session.try_lock().ok())
                .and_then(|session| session.as_ref().map(Session::active_channels)).unwrap_or(0);
            let reused_channels=entry.and_then(|entry|entry.session.try_lock().ok()).and_then(|session|session.as_ref().map(Session::reused_channels)).unwrap_or(0);
            let last_error=last_error.or_else(||if state=="failed" {attempt.as_ref().and_then(|attempt|attempt.error.clone())}else{None});
            ConnectionStatus {
                host: name.to_owned(), connected, socket_path: None, healthy, reconnecting, last_error,
                state, active_channels, reuse_count: entry.map_or(0, |entry| entry.reuse_count),reused_channels,
                last_use_age_secs: entry.map(|entry| entry.last_used.elapsed().as_secs()),
                last_contact_at: health.as_ref().and_then(|health| health.last_contact_at), attempt,
            }
        })
        .collect()
}

/// Lend the retained connection for `host` to one operation, if there is a
/// usable one.
///
/// What comes back is the live connection with blocking and timeout state of its
/// own ([`Session::lease`]), so the borrower can switch modes and set deadlines
/// without touching anyone else on the connection — the supervisor's keepalive
/// probe included. Opening a channel on it replaces a TCP connect, a key
/// exchange and an authentication.
///
/// `None` means "connect for yourself", and is the answer whenever there is any
/// doubt: no retained connection, one the supervisor has marked unhealthy or is
/// reconnecting, one made for a profile that has since changed, or one whose
/// session lock is busy. Reuse is opt-in by construction — only a host somebody
/// asked to keep open with `ssh_connect` / `agent2ssh` connect is ever lent — so
/// a caller that never retains a connection behaves exactly as before.
pub(crate) async fn lease_session(host: &HostProfile, timeout_secs: u64) -> Option<Session> {
    if !connections().lock().await.contains_key(&host.name) {
        return None;
    }
    let key = connection_identity(host).ok()?;
    lease_session_with_key(host, timeout_secs, key).await
}

pub(crate) async fn lease_session_for_config(
    host: &HostProfile,
    timeout_secs: u64,
    config: &crate::types::AppConfig,
) -> Option<Session> {
    if !connections().lock().await.contains_key(&host.name) {
        return None;
    }
    let key = connection_key_for_config(host, config).ok()?;
    lease_session_with_key(host, timeout_secs, key).await
}

async fn lease_session_with_key(
    host: &HostProfile,
    timeout_secs: u64,
    key: [u8; 32],
) -> Option<Session> {
    let mut store = connections().lock().await;
    let entry = store.get_mut(&host.name)?;
    if entry.profile_key != key {
        return None;
    }
    {
        let health = entry.health.lock().ok()?;
        if !health.healthy || health.reconnecting {
            return None;
        }
    }
    let live = entry.session.try_lock().ok()?.as_ref()?.clone();
    if !live.accepts_new_leases() {
        return None;
    }
    entry.last_used = Instant::now();
    entry.reuse_count = entry.reuse_count.saturating_add(1);
    Some(live.lease(session_timeout_ms(timeout_secs)))
}

/// Manually establish and retain an embedded SSH connection to a specific host.
pub async fn connect_host(host_name: &str) -> Result<()> {
    connect_host_inner(host_name, false).await
}

/// Replace a retained transport explicitly; its old borrowers keep their
/// own handles until they finish.
pub async fn reconnect_host(host_name: &str) -> Result<()> {
    connect_host_inner(host_name, true).await
}

async fn connect_host_inner(host_name: &str, force_reconnect: bool) -> Result<()> {
    let lock = per_host_lock(host_name).await;
    let _guard = lock.lock().await;
    let config = load_config()?;
    let host = config
        .hosts
        .iter()
        .find(|host| host.name == host_name)
        .cloned()
        .ok_or_else(|| anyhow!("unknown host profile: {host_name}"))?;
    let key = connection_key_for_config(&host, &config)?;
    {
        let store = connections().lock().await;
        if let Some(entry) = store.get(&host.name) {
            let healthy = entry
                .health
                .lock()
                .is_ok_and(|health| health.healthy && !health.reconnecting);
            let authenticated = entry
                .session
                .try_lock()
                .is_ok_and(|slot| slot.as_ref().is_some_and(Session::accepts_new_leases));
            if !force_reconnect && entry.profile_key == key && healthy && authenticated {
                return Ok(());
            }
        }
    }

    // Reserve a lifecycle entry for this connection.
    // Finding 21: Use a UUID for the lifecycle ID instead of the host name,
    // since the lifecycle registry now validates UUID format.
    let lifecycle_id = Uuid::new_v4();
    let lifecycle = crate::app_state::lifecycle();
    let reservation = crate::lifecycle::LifecycleRegistry::reserve(
        &lifecycle,
        &lifecycle_id.to_string(),
        crate::app_state::ResourceKind::Connection,
        crate::app_state::ResourceOwner::Headless(Uuid::new_v4()),
    )
    .map_err(|e| anyhow!("lifecycle reserve failed: {e}"))?;

    let host_for_task = host.clone();
    let session = tokio::task::spawn_blocking(move || {
        connect_embedded_ssh_with_config(&host_for_task, 60, &config)
    })
    .await
    .map_err(|e| anyhow!("embedded connection task failed: {e}"))??;
    if connection_identity(&resolve_host(host_name)?).ok() != Some(key) {
        session.abort();
        return Err(anyhow!("connection profile changed while connecting"));
    }

    // Connection is ready — activate the lifecycle entry.
    reservation
        .activate()
        .map_err(|e| anyhow!("lifecycle activate failed: {e}"))?;

    // T2-11: Create drop signal channel (true = connected, false = dropped)
    let (drop_tx, _drop_rx) = watch::channel(true);

    let previous = connections().lock().await.insert(
        host.name.clone(),
        RetainedConnection {
            session: Arc::new(StdMutex::new(Some(session))),
            health: Arc::new(StdMutex::new(ConnectionHealth {
                healthy: true,
                last_contact_at: Some(chrono::Utc::now()),
                ..Default::default()
            })),
            drop_tx,
            lifecycle_id,
            profile_key: key,
            last_used: Instant::now(),
            reuse_count: 0,
        },
    );
    if let Some(old) = previous {
        // A new explicit connect has replaced the retained owner. Existing
        // channels keep their old handle until completion; future requests
        // borrow only the newly authenticated connection.
        old.drop_tx.send_replace(false);
        crate::lifecycle::close_and_log(&old.lifecycle_id.to_string(), None);
    }

    ensure_supervisor_running();
    Ok(())
}

/// Close a retained embedded SSH connection.
pub async fn disconnect_host(host_name: &str) -> Result<()> {
    // Remove the connection and retrieve its lifecycle ID so we can
    // close the lifecycle entry by the correct UUID.
    let lock = per_host_lock(host_name).await;
    let _guard = lock.lock().await;
    let entry = connections().lock().await.remove(host_name);
    let lifecycle_id = entry.map(|conn| {
        conn.drop_tx.send_replace(false);
        if let Ok(mut slot) = conn.session.lock() {
            if let Some(session) = slot.take() {
                session.abort();
            }
        }
        conn.lifecycle_id
    });
    // Mark the lifecycle entry as Closed (real failures are logged, not
    // swallowed).
    if let Some(id) = lifecycle_id {
        crate::lifecycle::close_and_log(&id.to_string(), None);
    } else {
        // Preserve the unknown-host error when there is neither a profile nor
        // a retained connection to release. A removed alias can still be released.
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
    store.retain(|_, entry| retain_if_active(entry, now, ttl));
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
    crate::lifecycle::close_and_log(&entry.lifecycle_id.to_string(), None);
    false
}

/// One supervision pass over all retained connections.
async fn supervise_all() {
    reap_idle_connections().await;
    // Snapshot host names + handles so we don't hold the map lock across awaits.
    let handles: Vec<ConnectionHandleSnapshot> = {
        let store = connections().lock().await;
        store
            .iter()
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
        // waits on the network, and the lock is what `lease_session` tries.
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

    #[tokio::test]
    async fn idle_reaper_keeps_a_borrower_then_reclaims_its_connection() {
        let session = Session::new().unwrap();
        let borrowed = session.lease(1000);
        let now = Instant::now();
        let (drop_tx, mut drop_rx) = watch::channel(true);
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
        let mut entry = RetainedConnection {
            session: Arc::new(StdMutex::new(Some(session))),
            health: Arc::new(StdMutex::new(ConnectionHealth::default())),
            drop_tx,
            lifecycle_id,
            profile_key: [0; 32],
            last_used: now - Duration::from_secs(60),
            reuse_count: 0,
        };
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
        assert!(lease_session(&host("never-retained-xyz"), 30)
            .await
            .is_none());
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
        connections().lock().await.insert(
            name.clone(),
            RetainedConnection {
                session: session.clone(),
                health: Arc::new(StdMutex::new(ConnectionHealth::default())),
                drop_tx,
                lifecycle_id: Uuid::new_v4(),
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
        connections().lock().await.remove(&name);
        assert!(
            !connection_still_retained(&name, &session).await,
            "removed entry must not be recognized"
        );
        // A replaced entry (disconnect + reconnect) has a different session
        // Arc, so the stale supervisor's result is discarded for it too.
        let replacement = Arc::new(StdMutex::new(None));
        connections().lock().await.insert(
            name.clone(),
            RetainedConnection {
                session: replacement,
                health: Arc::new(StdMutex::new(ConnectionHealth::default())),
                drop_tx: watch::channel(true).0,
                lifecycle_id: Uuid::new_v4(),
                profile_key: [0u8; 32],
                last_used: Instant::now(),
                reuse_count: 0,
            },
        );
        assert!(
            !connection_still_retained(&name, &session).await,
            "replaced entry must not be recognized by the stale session Arc"
        );
        connections().lock().await.remove(&name);
    }
}
