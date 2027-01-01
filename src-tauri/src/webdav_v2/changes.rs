//! One local observer per daemon. All writers, including standalone CLI and
//! MCP processes, converge on this configuration directory. Only object kinds
//! leave the process. Consent, scheduling and publication stay in the clients.
use super::{
    catalog::{self, CaptureOptions, CatalogState},
    contract::{ConfigSpaceId, ContractError, DatasetId, ObjectKind, Scope},
    managed_keys::KeyDirectory,
    settings::PreferenceSupport,
    transaction,
};
use crate::{
    desktop_webdav::DATASET_SETTINGS_FILE,
    events::{publish_event, EventType},
    secrets,
};
use chrono::Utc;
use fs_notify::{Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
    sync::{mpsc, Arc, Mutex, Weak},
    time::UNIX_EPOCH,
};

pub const CAPABILITY: &str = "webdav.local_changes.v1";
type Snapshot = BTreeMap<ObjectKind, [u8; 32]>;

enum Baseline {
    Unconfigured,
    Unreadable,
    Captured(Snapshot),
}

struct Observer {
    root: PathBuf,
    space: ConfigSpaceId,
    dataset: DatasetId,
    last: Mutex<Baseline>,
}

static ACTIVE: Mutex<Weak<Observer>> = Mutex::new(Weak::new());

pub fn available() -> bool {
    ACTIVE.lock().is_ok_and(|a| a.strong_count() != 0)
}

pub struct Monitor {
    _watcher: RecommendedWatcher,
    _observer: Arc<Observer>,
}

fn tracked(path: &Path) -> bool {
    catalog::FILES.iter().any(|file| path == Path::new(file))
        || path == Path::new(secrets::SECRETS_FILE)
        || path == Path::new(DATASET_SETTINGS_FILE)
        || path == Path::new("host_context")
        || path == Path::new("keys")
        || (path.parent() == Some(Path::new("keys"))
            && path
                .file_name()
                .is_some_and(|name| !name.to_string_lossy().starts_with('.')))
}

pub fn start(root: &Path) -> anyhow::Result<Monitor> {
    let observer = Arc::new(Observer {
        root: root.to_owned(),
        space: ConfigSpaceId::new(),
        dataset: DatasetId::new(),
        last: Mutex::new(Baseline::Unconfigured),
    });
    let watched = root.to_owned();
    let canonical = root.canonicalize()?;
    // A full scan consumes every outstanding event. A bounded wake-up also
    // covers events arriving during a scan without queuing file contents.
    let (tx, rx) = mpsc::sync_channel(1);
    let mut watcher = fs_notify::recommended_watcher(move |event: fs_notify::Result<Event>| {
        let dirty = match event {
            Err(_) => true,
            Ok(event) => {
                event.need_rescan()
                    || (!matches!(event.kind, EventKind::Access(_))
                        && event.paths.iter().any(|path| {
                            path.strip_prefix(&watched)
                                .or_else(|_| path.strip_prefix(&canonical))
                                .is_ok_and(tracked)
                        }))
            }
        };
        if dirty {
            let _ = tx.try_send(());
        }
    })?;
    watcher.watch(root, RecursiveMode::Recursive)?;
    if !observer.scan(false) {
        tracing::warn!("WebDAV local snapshot unavailable at startup; will recheck on change");
    }
    let weak = Arc::downgrade(&observer);
    std::thread::Builder::new()
        .name("webdav-changes".into())
        .spawn(move || {
            while rx.recv().is_ok() {
                let Some(observer) = weak.upgrade() else {
                    break;
                };
                if !observer.scan(true) {
                    // A replacement may briefly deny a reader access on Windows.
                    // Bound the retry even when a file stays malformed.
                    std::thread::sleep(std::time::Duration::from_millis(150));
                    if !observer.scan(true) {
                        tracing::debug!("WebDAV local change scan deferred until the next change");
                    }
                }
            }
        })?;
    *ACTIVE
        .lock()
        .map_err(|_| anyhow::anyhow!("change monitor unavailable"))? = Arc::downgrade(&observer);
    Ok(Monitor {
        _watcher: watcher,
        _observer: observer,
    })
}

// Seed an initially unconfigured daemon before the first edit can be
// coalesced with the settings write by the OS.
pub(crate) fn configured() {
    let observer = ACTIVE.lock().ok().and_then(|a| a.upgrade());
    if let Some(observer) = observer {
        if observer
            .last
            .lock()
            .is_ok_and(|last| matches!(*last, Baseline::Unconfigured))
        {
            observer.scan(true);
        }
    }
}

impl Observer {
    fn scan(&self, emit: bool) -> bool {
        if !self.root.join(DATASET_SETTINGS_FILE).is_file() {
            return true;
        }
        if transaction::with_local_snapshot(|root| self.observe_locked(root, emit)).is_ok() {
            return true;
        }
        // Keep the last good comparison across transient failures. If there
        // never was one, recovery must trigger a check even for deleted kinds.
        if let Ok(mut last) = self.last.lock() {
            if matches!(*last, Baseline::Unconfigured) {
                *last = Baseline::Unreadable;
            }
        }
        false
    }

    fn observe_locked(&self, root: &Path, emit: bool) -> Result<(), ContractError> {
        if root != self.root {
            return Err(ContractError::TargetChanged);
        }
        let next = snapshot(root, self.space, self.dataset)?;
        let mut last = self
            .last
            .lock()
            .map_err(|_| ContractError::LocalRecoveryRequired)?;
        if emit {
            let kinds: BTreeSet<_> = match &*last {
                Baseline::Unconfigured => BTreeSet::new(),
                Baseline::Unreadable => Scope::default()
                    .0
                    .into_iter()
                    .chain([ObjectKind::BehaviorSetting])
                    .collect(),
                Baseline::Captured(prior) => prior
                    .keys()
                    .chain(next.keys())
                    .copied()
                    .filter(|kind| prior.get(kind) != next.get(kind))
                    .collect(),
            };
            if !kinds.is_empty() {
                publish_event(EventType::WebdavLocalChanged, json!({"kinds":kinds}));
            }
        }
        *last = Baseline::Captured(next);
        Ok(())
    }
}

// Called inside an identified WebDAV transaction with the same writer locks
// as scan(). Flush any older local edits before absorbing the sync's own writes.
pub(super) fn observe_locked(root: &Path, before: bool) {
    let observer = ACTIVE.lock().ok().and_then(|a| a.upgrade());
    if let Some(observer) = observer {
        if observer.observe_locked(root, before).is_err() {
            tracing::debug!("WebDAV change comparison unavailable during local projection");
        }
    }
}

fn feed(hash: &mut Sha256, value: &impl serde::Serialize) -> Result<(), ContractError> {
    let data = serde_json::to_vec(value).map_err(|_| ContractError::InvalidPackage)?;
    hash.update(data.len().to_le_bytes());
    hash.update(data);
    Ok(())
}

fn snapshot(
    root: &Path,
    space: ConfigSpaceId,
    dataset: DatasetId,
) -> Result<Snapshot, ContractError> {
    use ObjectKind::*;
    let source = catalog::sources(root)?;
    let candidate = catalog::capture_files(
        CaptureOptions {
            root,
            config_space_id: space,
            dataset_id: dataset,
            credential_generation: 0,
            observed_at: Utc::now(),
            preference_support: PreferenceSupport::CloseWindowAction,
        },
        &CatalogState::empty(space, dataset),
        &source,
        None,
    )?;
    let mut hashes: BTreeMap<ObjectKind, Sha256> = BTreeMap::new();
    for row in &candidate.view.objects {
        let hash = hashes.entry(row.object.kind).or_default();
        feed(hash, &(row.object, &row.state))?;
    }
    feed(
        hashes.entry(Memory).or_default(),
        &candidate.view.memory_order,
    )?;
    // The catalog strips local key paths and credential fields. Track only
    // references and content tags. Never open the vault or read a private key.
    if let Some(raw) = source.get("hosts.json") {
        let config: Value =
            serde_json::from_slice(raw).map_err(|_| ContractError::InvalidPackage)?;
        let tags = secrets::entry_tags();
        let directory = KeyDirectory::open(root)?;
        let mut names = BTreeSet::new();
        let mut slots = BTreeMap::new();
        for row in config["hosts"].as_array().into_iter().flatten() {
            let Some(alias) = row["name"].as_str() else {
                continue;
            };
            slots.insert(
                secrets::host_account(alias),
                (&row["password"], &row["_password_cleared_for"]),
            );
            slots.insert(
                secrets::host_su_account(alias),
                (&row["su_password"], &Value::Null),
            );
            slots.insert(
                secrets::host_passphrase_account(alias),
                (&row["passphrase"], &Value::Null),
            );
            if let Some(name) = row["key_path"]
                .as_str()
                .and_then(|path| directory.local_name(Path::new(path)))
            {
                feed(hashes.entry(ManagedKey).or_default(), &(alias, name))?;
                names.insert(name.to_owned());
                names.insert(format!("{name}.pub"));
            }
        }
        for row in config["proxies"].as_array().into_iter().flatten() {
            if let Some(id) = row["id"].as_str() {
                slots.insert(secrets::proxy_account(id), (&row["password"], &Value::Null));
            }
        }
        for (account, (marker, cleared)) in slots {
            let tag = tags.get(&account);
            if !marker.is_null() || !cleared.is_null() || tag.is_some() {
                feed(
                    hashes.entry(Credential).or_default(),
                    &(account, marker, cleared, tag),
                )?;
            }
        }
        // Only keys referenced by this profile are part of the V2 projection.
        if !names.is_empty() && directory.exists()? {
            for name in names {
                if let Ok(meta) = fs::symlink_metadata(root.join("keys").join(&name)) {
                    let modified = meta
                        .modified()
                        .ok()
                        .and_then(|v| v.duration_since(UNIX_EPOCH).ok());
                    feed(
                        hashes.entry(ManagedKey).or_default(),
                        &(name, meta.len(), modified),
                    )?;
                }
            }
        }
    }
    Ok(hashes
        .into_iter()
        .map(|(kind, h)| (kind, h.finalize().into()))
        .collect())
}
