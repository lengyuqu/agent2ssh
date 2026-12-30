//! Registration and reuse of resident shells. One entry owns both the warmup
//! reservation and the resulting shell, so every removal frees its reuse slot.

use super::*;
use crate::lifecycle::LifecycleRegistry;
use crate::ws_drain::ShutdownToken;
use std::{collections::HashMap, path::PathBuf};
use tokio::sync::watch;

pub const REUSE_CAPABILITY: &str = "resident.reuse";
pub const NAMESPACE_HEADER: &str = "x-agent2ssh-resident-namespace";

/// A namespace is a caller-chosen isolation boundary within one authenticated
/// principal. A client sharing both the credential and the namespace shares
/// the resident sessions in that namespace.
#[derive(Clone, Eq, PartialEq)]
pub struct ResidentCaller {
    principal: [u8; 32],
    namespace: String,
}

impl ResidentCaller {
    pub fn new(principal: [u8; 32], namespace: &str) -> Result<Self> {
        anyhow::ensure!(
            !namespace.is_empty()
                && namespace.len() <= 128
                && namespace.bytes().all(|byte| {
                    byte.is_ascii_alphanumeric() || b"-_.:".contains(&byte)
                }),
            "invalid resident client namespace: use 1–128 ASCII letters, digits, '-', '_', '.' or ':'"
        );
        Ok(Self {
            principal,
            namespace: namespace.to_owned(),
        })
    }
}

pub struct ResidentReuse {
    caller: ResidentCaller,
    key: String,
    expected_session_id: Option<Uuid>,
}

impl ResidentReuse {
    pub fn new(
        caller: ResidentCaller,
        key: String,
        expected_session_id: Option<Uuid>,
    ) -> Result<Self> {
        anyhow::ensure!(
            !key.trim().is_empty() && key.len() <= 256 && !key.chars().any(char::is_control),
            "invalid resident reuse_key: use 1–256 UTF-8 bytes without control characters"
        );
        Ok(Self {
            caller,
            key,
            expected_session_id,
        })
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ResidentReuseError {
    #[error("resident state lost: session {0} is no longer available in this reuse slot; omit expected_session_id only when starting fresh")]
    StateLost(Uuid),
    #[error("resident reuse conflict: the launch plan changed for this reuse slot; close the old session or use a fresh reuse_key")]
    Conflict,
}

impl ResidentReuseError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::StateLost(_) => "resident_state_lost",
            Self::Conflict => "resident_reuse_conflict",
        }
    }
}

/// An explicit directory selects a project slot. A request accepting the
/// configured/inherited directory has its own slot, so edits to that default
/// are detected by the plan fingerprint instead of creating a second shell.
#[derive(Eq, PartialEq)]
enum DirectorySlot {
    Default,
    Native(PathBuf),
    Wsl(String),
}

struct ReuseSlot {
    caller: ResidentCaller,
    key: String,
    host: String,
    directory: DirectorySlot,
    fingerprint: [u8; 32],
}

impl ReuseSlot {
    fn matches(&self, other: &Self) -> bool {
        self.caller == other.caller
            && self.key == other.key
            && self.host == other.host
            && self.directory == other.directory
    }
}

type Handle = Arc<StdMutex<ResidentHandle>>;
type Warmup = watch::Sender<Option<Result<(), String>>>;

#[derive(Clone)]
struct ReadySession {
    handle: Handle,
    info: ResidentSessionInfo,
}

struct Entry {
    reuse: Option<ReuseSlot>,
    state: EntryState,
}

enum EntryState {
    Warming(Arc<Warmup>),
    Ready(ReadySession),
    Closing,
}

#[derive(Default)]
pub(crate) struct ResidentRegistry {
    // The default limit is eight. Scanning these entries avoids a separate
    // reuse index that could outlive a closed shell or failed reservation.
    entries: HashMap<Uuid, Entry>,
}

fn registry() -> std::sync::MutexGuard<'static, ResidentRegistry> {
    app_state()
        .resident_sessions
        .lock()
        .unwrap_or_else(|error| error.into_inner())
}

impl Entry {
    fn ready(&self) -> Option<&ReadySession> {
        match &self.state {
            EntryState::Ready(session) => Some(session),
            _ => None,
        }
    }

    fn visible_to(&self, caller: Option<&ResidentCaller>) -> bool {
        self.reuse
            .as_ref()
            .is_none_or(|slot| caller == Some(&slot.caller))
    }
}

pub(super) fn ready_handle(id: Uuid) -> Option<Handle> {
    registry()
        .entries
        .get(&id)?
        .ready()
        .map(|session| Arc::clone(&session.handle))
}

pub(super) fn ready_handles() -> Vec<Handle> {
    registry()
        .entries
        .values()
        .filter_map(|entry| entry.ready().map(|session| Arc::clone(&session.handle)))
        .collect()
}

pub fn resident_owned_session_host(id: Uuid, caller: Option<&ResidentCaller>) -> Option<String> {
    let store = registry();
    let entry = store.entries.get(&id)?;
    entry
        .visible_to(caller)
        .then(|| entry.ready().map(|session| session.info.host.clone()))
        .flatten()
}

pub fn resident_visible_sessions(caller: Option<&ResidentCaller>) -> Vec<ResidentSessionSummary> {
    let handles: Vec<_> = registry()
        .entries
        .values()
        .filter(|entry| entry.visible_to(caller))
        .filter_map(|entry| entry.ready().map(|session| Arc::clone(&session.handle)))
        .collect();
    handles.iter().filter_map(resident_summary).collect()
}

enum OpenAction {
    Existing(ReadySession, bool),
    Wait(Uuid, watch::Receiver<Option<Result<(), String>>>),
    Start(
        Uuid,
        Arc<Warmup>,
        watch::Receiver<Option<Result<(), String>>>,
    ),
}

impl ResidentRegistry {
    fn select(&self, slot: &Option<ReuseSlot>, expected: Option<Uuid>) -> Result<OpenAction> {
        let existing = slot.as_ref().and_then(|slot| {
            self.entries.iter().find(|(_, entry)| {
                entry
                    .reuse
                    .as_ref()
                    .is_some_and(|entry| entry.matches(slot))
            })
        });
        if let Some(expected) = expected {
            anyhow::ensure!(
                existing.is_some_and(|(id, _)| *id == expected),
                ResidentReuseError::StateLost(expected)
            );
        }
        if let Some((id, entry)) = existing {
            let changed = entry
                .reuse
                .as_ref()
                .zip(slot.as_ref())
                .is_some_and(|(old, new)| old.fingerprint != new.fingerprint);
            return match &entry.state {
                EntryState::Ready(session) => Ok(OpenAction::Existing(session.clone(), changed)),
                EntryState::Warming(_) if changed => Err(ResidentReuseError::Conflict.into()),
                EntryState::Warming(warmup) => Ok(OpenAction::Wait(*id, warmup.subscribe())),
                EntryState::Closing => match expected {
                    Some(id) => Err(ResidentReuseError::StateLost(id).into()),
                    None => Err(anyhow!("resident session is closing; wait for it to close before opening a replacement")),
                },
            };
        }
        let max = max_sessions();
        let current = self.entries.len();
        anyhow::ensure!(
            max == 0 || current < max,
            "resident session limit reached: {current} active or starting (max {max}); close one or raise {MAX_SESSIONS_ENV}"
        );
        let (result, waiter) = watch::channel(None);
        Ok(OpenAction::Start(Uuid::new_v4(), Arc::new(result), waiter))
    }
}

pub async fn resident_open_for_caller(
    host: &str,
    context: &LocalLaunchContext,
    reuse: Option<ResidentReuse>,
    shutdown: Option<ShutdownToken>,
) -> Result<ResidentSessionInfo> {
    reject_container_host(host)?;
    let expected = reuse.as_ref().and_then(|reuse| reuse.expected_session_id);
    if let (Some(id), Some(reuse)) = (expected, &reuse) {
        let present = registry()
            .entries
            .get(&id)
            .and_then(|entry| entry.reuse.as_ref())
            .is_some_and(|slot| {
                slot.caller == reuse.caller && slot.key == reuse.key && slot.host == host
            });
        anyhow::ensure!(present, ResidentReuseError::StateLost(id));
    }
    // Resolve once and fingerprint the exact plan moved to the warmup worker.
    // A later config reload applies to the next open, even during warmup.
    let launch = resolve_local_launch(host, context)?;
    let startup_directory = launch.plan.startup_directory(context).or_else(|| {
        reuse.as_ref().map(|_| LocalStartupDirectory {
            path: launch.launcher_directory().display().to_string(),
            namespace: "host",
            source: "inherited",
            stage: "before_shell_initialization",
        })
    });
    let mut slot = if let Some(reuse) = reuse {
        let directory = match (&context.cwd, &context.wsl_cwd) {
            (Some(cwd), _) => DirectorySlot::Native(PathBuf::from(cwd).canonicalize()?),
            (_, Some(cwd)) => DirectorySlot::Wsl(cwd.clone()),
            _ => DirectorySlot::Default,
        };
        Some(ReuseSlot {
            caller: reuse.caller,
            key: reuse.key,
            host: host.to_owned(),
            directory,
            fingerprint: launch.fingerprint()?,
        })
    } else {
        None
    };
    let depth = check_exec_depth()?;
    loop {
        anyhow::ensure!(
            !shutdown
                .as_ref()
                .is_some_and(ShutdownToken::is_cancelled_now),
            "resident session open cancelled during daemon shutdown"
        );
        let action = {
            let mut store = registry();
            let action = store.select(&slot, expected)?;
            if let OpenAction::Start(id, warmup, _) = &action {
                store.entries.insert(
                    *id,
                    Entry {
                        reuse: slot.take(),
                        state: EntryState::Warming(Arc::clone(warmup)),
                    },
                );
            }
            action
        };
        match action {
            OpenAction::Existing(session, changed) => {
                if touch_if_available(&session, changed)? {
                    return Ok(reused_info(session.info));
                }
                let cleanup = close_entry(session.info.id, CloseReason::Unavailable).await;
                if let Some(id) = expected {
                    return Err(ResidentReuseError::StateLost(id).into());
                }
                cleanup?;
            }
            OpenAction::Wait(id, waiter) => {
                await_warmup(waiter).await?;
                let session = available_after_warmup(id)?;
                if touch_if_available(&session, false)? {
                    return Ok(reused_info(session.info));
                }
                return Err(ResidentReuseError::StateLost(id).into());
            }
            OpenAction::Start(id, warmup, waiter) => {
                tokio::spawn(warm_session(
                    id,
                    host.to_owned(),
                    launch.plan,
                    depth,
                    startup_directory,
                    warmup,
                    shutdown,
                ));
                await_warmup(waiter).await?;
                let session = available_after_warmup(id)?;
                if touch_if_available(&session, false)? {
                    return Ok(session.info);
                }
                return Err(ResidentReuseError::StateLost(id).into());
            }
        }
    }
}

fn available_after_warmup(id: Uuid) -> Result<ReadySession> {
    registry()
        .entries
        .get(&id)
        .and_then(Entry::ready)
        .cloned()
        .ok_or_else(|| ResidentReuseError::StateLost(id).into())
}

fn reused_info(mut info: ResidentSessionInfo) -> ResidentSessionInfo {
    info.reused = true;
    info.warmup_ms = 0;
    info
}

fn touch_if_available(session: &ReadySession, changed: bool) -> Result<bool> {
    let mut handle = session
        .handle
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    if !handle.is_available()? {
        return Ok(false);
    }
    anyhow::ensure!(!changed, ResidentReuseError::Conflict);
    handle.last_active = Instant::now();
    Ok(true)
}

async fn await_warmup(mut waiter: watch::Receiver<Option<Result<(), String>>>) -> Result<()> {
    waiter
        .wait_for(Option::is_some)
        .await
        .map_err(|_| anyhow!("resident warmup worker stopped"))?
        .as_ref()
        .expect("warmup completed")
        .clone()
        .map_err(anyhow::Error::msg)
}

#[allow(clippy::too_many_arguments)]
async fn warm_session(
    id: Uuid,
    host: String,
    plan: EnvironmentPlan,
    depth: u32,
    startup_directory: Option<LocalStartupDirectory>,
    warmup: Arc<Warmup>,
    shutdown: Option<ShutdownToken>,
) {
    let worker_result = Arc::clone(&warmup);
    let spawned = tokio::task::spawn_blocking(move || {
        let cancelled = || {
            worker_result.receiver_count() == 0
                || shutdown
                    .as_ref()
                    .is_some_and(ShutdownToken::is_cancelled_now)
        };
        let lifecycle = crate::app_state::lifecycle();
        let reservation = LifecycleRegistry::reserve(
            &lifecycle,
            &id.to_string(),
            crate::app_state::ResourceKind::ResidentSession,
            crate::app_state::ResourceOwner::Headless(Uuid::new_v4()),
        )
        .map_err(|error| anyhow!("lifecycle reserve failed: {error}"))?;
        let (handle, warmup_ms) = spawn_and_warm(id, host, plan, depth, cancelled)?;
        let info = ResidentSessionInfo {
            id,
            host: handle.host.clone(),
            label: handle.label.clone(),
            warmup_ms,
            startup_directory,
            reused: false,
        };
        let mut store = registry();
        anyhow::ensure!(!cancelled(), "resident session warmup cancelled");
        let entry = store
            .entries
            .get_mut(&id)
            .expect("active warmup reservation");
        reservation
            .activate()
            .map_err(|error| anyhow!("lifecycle activate failed: {error}"))?;
        entry.state = EntryState::Ready(ReadySession {
            handle: Arc::new(StdMutex::new(handle)),
            info,
        });
        Ok::<_, anyhow::Error>(())
    })
    .await;

    let outcome = spawned
        .map_err(|error| anyhow!("resident session warmup task failed: {error}"))
        .and_then(|result| result);
    if outcome.is_err() {
        registry().entries.remove(&id);
    }
    warmup.send_replace(Some(outcome.map_err(|error| error.to_string())));
}

pub(super) enum CloseReason {
    Explicit,
    Unavailable,
}

/// Mark the shell closed before another command can take its handle. A
/// detached worker completes teardown and releases admission even if the
/// caller disconnects while waiting for the process to exit.
pub(super) async fn close_entry(id: Uuid, reason: CloseReason) -> Result<String> {
    let handle = ready_handle(id).ok_or_else(|| anyhow!("unknown resident session: {id}"))?;
    {
        let mut session = handle.lock().unwrap_or_else(|error| error.into_inner());
        anyhow::ensure!(!session.closed, "unknown resident session: {id}");
        if matches!(reason, CloseReason::Unavailable)
            && (session.running || session.is_available()?)
        {
            anyhow::bail!("resident session is active: {id}");
        }
        session.closed = true;
        session.dead = true;
    }
    {
        let mut store = registry();
        let entry = store
            .entries
            .get_mut(&id)
            .expect("claimed resident session");
        // Retain the slot and admission count until teardown completes. This
        // prevents a replacement warmup from running beside the old shell.
        entry.state = EntryState::Closing;
    }
    let done = tokio::spawn(async move {
        let result = tokio::task::spawn_blocking(move || {
            let host = {
                let mut session = handle.lock().unwrap_or_else(|error| error.into_inner());
                session.kill_tree();
                let _ = session.child.wait();
                session.host.clone()
            };
            let _ = crate::app_state::lifecycle()
                .lock()
                .unwrap()
                .close(&id.to_string(), None);
            host
        })
        .await;
        registry().entries.remove(&id);
        result
    });
    done.await?
        .map_err(|error| anyhow!("resident close task failed: {error}"))
}

pub async fn close_resident_sessions_on_shutdown() {
    let mut closing = tokio::task::JoinSet::new();
    for id in ready_handles()
        .iter()
        .filter_map(|handle| handle.lock().ok().map(|handle| handle.id))
    {
        closing.spawn(close_entry(id, CloseReason::Explicit));
    }
    while closing.join_next().await.is_some() {}
    // Warmups observe the same shutdown token. Wait for their reservation
    // cleanup and any close already triggered by a disconnected client.
    while !registry().entries.is_empty() {
        tokio::time::sleep(POLL_INTERVAL).await;
    }
}
