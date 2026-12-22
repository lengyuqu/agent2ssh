//! Connection attempts are measured on the blocking SSH worker which owns
//! resolution, every jump, transport negotiation and authentication.
use anyhow::Result;
use serde::{Deserialize, Serialize};
use std::{
    cell::RefCell,
    collections::HashMap,
    sync::{Arc, Mutex, OnceLock},
    time::Instant,
};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConnectionPhase {
    pub host: String,
    #[serde(default)]
    pub address: String,
    pub hop: usize,
    pub phase: String,
    pub duration_ms: u128,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConnectionAttempt {
    pub id: uuid::Uuid,
    pub host: String,
    #[serde(default)]
    pub address: String,
    pub started_at: chrono::DateTime<chrono::Utc>,
    pub phase: String,
    pub hop: usize,
    pub hop_host: String,
    pub finished: bool,
    pub error: Option<String>,
    pub total_ms: u128,
    pub phases: Vec<ConnectionPhase>,
}

type Attempt = Arc<Mutex<ConnectionAttempt>>;
type Hop = (String, usize, String);
static ATTEMPTS: OnceLock<Mutex<HashMap<String, Attempt>>> = OnceLock::new();

thread_local! {
    static CURRENT: RefCell<Option<Attempt>> = const { RefCell::new(None) };
    static HOP: RefCell<Option<Hop>> = const { RefCell::new(None) };
}

fn attempts() -> &'static Mutex<HashMap<String, Attempt>> {
    ATTEMPTS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn newest_attempt(host: &str) -> Option<ConnectionAttempt> {
    let attempt = attempts().lock().ok()?.get(host)?.clone();
    let mut snapshot = attempt.lock().ok()?.clone();
    if !snapshot.finished {
        snapshot.total_ms = chrono::Utc::now()
            .signed_duration_since(snapshot.started_at)
            .num_milliseconds()
            .max(0) as u128;
    }
    Some(snapshot)
}

struct RestoreHop(Option<Hop>);
impl Drop for RestoreHop {
    fn drop(&mut self) {
        HOP.with(|hop| *hop.borrow_mut() = self.0.take());
    }
}

pub(crate) fn hop(host: &str, depth: usize, address: String) -> impl Drop {
    RestoreHop(HOP.with(|hop| hop.borrow_mut().replace((host.into(), depth, address))))
}

struct RestoreAttempt(Option<Attempt>);
impl Drop for RestoreAttempt {
    fn drop(&mut self) {
        CURRENT.with(|current| *current.borrow_mut() = self.0.take());
    }
}

pub(crate) fn record_attempt<T>(
    host: &str,
    address: String,
    work: impl FnOnce() -> Result<T>,
) -> Result<T> {
    let attempt = Arc::new(Mutex::new(ConnectionAttempt {
        id: uuid::Uuid::new_v4(),
        host: host.into(),
        address,
        started_at: chrono::Utc::now(),
        phase: "connecting".into(),
        hop: 0,
        hop_host: host.into(),
        finished: false,
        error: None,
        total_ms: 0,
        phases: vec![],
    }));
    {
        let mut registry = attempts().lock().unwrap();
        // Keep recent observations bounded even if profiles are repeatedly
        // created and removed. Active attempts keep their own Arc alive.
        if registry.len() >= 1024 && !registry.contains_key(host) {
            if let Some(oldest) = registry
                .iter()
                .min_by_key(|(_, entry)| entry.lock().unwrap().started_at)
                .map(|(name, _)| name.clone())
            {
                registry.remove(&oldest);
            }
        }
        registry.insert(host.into(), attempt.clone());
    }
    let _restore =
        RestoreAttempt(CURRENT.with(|current| current.borrow_mut().replace(attempt.clone())));
    let started = Instant::now();
    let result = work();
    {
        let mut state = attempt.lock().unwrap();
        state.finished = true;
        state.total_ms = started.elapsed().as_millis();
        state.error = result.as_ref().err().map(|error| error.to_string());
        if result.is_ok() {
            state.phase = "authenticated".into();
        }
    }
    result
}

pub(crate) fn mark_disconnected(host: &str) {
    if let Some(attempt) = attempts()
        .lock()
        .ok()
        .and_then(|registry| registry.get(host).cloned())
    {
        if let Ok(mut state) = attempt.lock() {
            if state.finished {
                state.phase = "disconnected".into();
            }
        }
    }
}

pub(crate) fn measure<T>(phase: &str, work: impl FnOnce() -> Result<T>) -> Result<T> {
    measure_address(phase, None, work)
}

pub(crate) fn measure_address<T>(
    phase: &str,
    actual_address: Option<&str>,
    work: impl FnOnce() -> Result<T>,
) -> Result<T> {
    let attempt = CURRENT.with(|slot| slot.borrow().clone());
    let hop = HOP.with(|slot| slot.borrow().clone());
    let (Some(attempt), Some((host, depth, address))) = (attempt, hop) else {
        return work();
    };
    {
        let mut state = attempt.lock().unwrap();
        state.phase = phase.into();
        state.hop = depth;
        state.hop_host = host.clone();
    }
    let started = Instant::now();
    let result = work();
    {
        let mut state = attempt.lock().unwrap();
        state.phases.push(ConnectionPhase {
            host,
            address: actual_address.map(str::to_owned).unwrap_or(address),
            hop: depth,
            phase: phase.into(),
            duration_ms: started.elapsed().as_millis(),
            error: result.as_ref().err().map(|error| error.to_string()),
        });
    }
    result
}
