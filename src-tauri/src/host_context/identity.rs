//! Local connection identities. The installed directory is the authority for
//! markers in portable hosts.json. Publish directory state first, so an
//! interrupted host commit may suspend an association but cannot move it.

use std::{
    collections::{BTreeMap, HashMap},
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

use super::{
    BindingResolver, ConnectionBinding, HostContextError, HostContextErrorCode as Code,
    HostContextResult,
};
use crate::{
    embedded_ssh::{context_trust_unlocked, resolved_username},
    route_binding::{route_from_lookup, ExpectedRoute},
    store::{
        self,
        host_privilege::{self, DiskConfig},
        FileLockGuard,
    },
    types::{AppConfig, HostProfile, ProxyProfile, ProxyProtocol},
};

#[path = "portable.rs"]
pub(crate) mod portable;

const DIRECTORY: &str = "host_context";
const RECORDS_FILE: &str = "bindings.json";
const RECOVERY_NAMESPACE: &str = ".host-context-namespace";
pub(crate) const MARK_FIELD: &str = "_host_context";

/// Fingerprints keyed by endpoint and key algorithm. Timestamps, display
/// names and the connected IP address are not part of trust equivalence.
pub(crate) type Trust = BTreeMap<String, BTreeMap<String, String>>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct DiskMark {
    namespace: Uuid,
    connection_id: Uuid,
    epoch: Uuid,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MarkState {
    Absent,
    Invalid,
    Present(DiskMark),
}

#[derive(Default)]
pub(crate) struct HostMarks(HashMap<String, MarkState>);

impl HostMarks {
    pub(crate) fn read(raw: &Value) -> Self {
        let mut marks = HashMap::new();
        let mut counts = HashMap::new();
        for entry in raw["hosts"].as_array().into_iter().flatten() {
            let field = entry.get(MARK_FIELD);
            // Count a duplicate claim even if its other marker fields are broken.
            if let Some(id) = field
                .and_then(|mark| mark["connection_id"].as_str())
                .and_then(|id| Uuid::parse_str(id).ok())
            {
                *counts.entry(id).or_insert(0) += 1;
            }
            let Some(alias) = entry["name"].as_str() else {
                continue;
            };
            let state = match field {
                None => MarkState::Absent,
                Some(field) => serde_json::from_value::<DiskMark>(field.clone())
                    .ok()
                    .filter(|mark| {
                        !mark.namespace.is_nil()
                            && !mark.connection_id.is_nil()
                            && !mark.epoch.is_nil()
                    })
                    .map_or(MarkState::Invalid, MarkState::Present),
            };
            marks
                .entry(alias.to_owned())
                .and_modify(|previous| *previous = MarkState::Invalid)
                .or_insert(state);
        }
        for state in marks.values_mut() {
            if matches!(state, MarkState::Present(mark) if counts.get(&mark.connection_id) != Some(&1))
            {
                *state = MarkState::Invalid;
            }
        }
        Self(marks)
    }

    fn state(&self, alias: &str) -> MarkState {
        self.0.get(alias).copied().unwrap_or(MarkState::Absent)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Destination {
    address: String,
    user: String,
    port: u16,
}

impl Destination {
    fn trust_key(&self) -> String {
        format!("{}:{}", self.address.trim(), self.port)
    }
}

impl From<&HostProfile> for Destination {
    fn from(host: &HostProfile) -> Self {
        Self {
            address: host.host.trim().to_owned(),
            user: resolved_username(host),
            port: host.port.unwrap_or(22),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Proxy {
    id: String,
    protocol: ProxyProtocol,
    address: String,
    port: u16,
    user: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Hop {
    jump_id: Option<Uuid>,
    destination: Destination,
    proxy: Option<Proxy>,
    trust: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Route {
    destination: Destination,
    hops: Option<Vec<Hop>>,
}

/// A duplicate key is unresolved. Never use whichever duplicate came first.
struct RouteIndex<'a> {
    hosts: HashMap<&'a str, Option<&'a HostProfile>>,
    proxies: HashMap<&'a str, Option<&'a ProxyProfile>>,
}

fn unique_by<'a, T: 'a>(
    values: &'a [T],
    key: impl Fn(&T) -> &str,
) -> HashMap<&'a str, Option<&'a T>> {
    let mut index = HashMap::new();
    for value in values {
        index
            .entry(key(value))
            .and_modify(|entry| *entry = None)
            .or_insert(Some(value));
    }
    index
}

impl<'a> RouteIndex<'a> {
    fn new(config: &'a AppConfig) -> Self {
        Self {
            hosts: unique_by(&config.hosts, |host| &host.name),
            proxies: unique_by(&config.proxies, |proxy| &proxy.id),
        }
    }

    fn host(&self, alias: &str) -> Option<&'a HostProfile> {
        self.hosts.get(alias).copied().flatten()
    }

    fn proxy(&self, id: &str) -> Option<&'a ProxyProfile> {
        self.proxies.get(id).copied().flatten()
    }

    fn capture(
        &self,
        host: &HostProfile,
        jump_id: impl Fn(&str) -> Option<Uuid>,
        trust: Option<&Trust>,
    ) -> Route {
        let hops = trust.and_then(|trust| {
            let route =
                route_from_lookup(&host.name, |name| self.host(name), |id| self.proxy(id)).ok()?;
            route
                .profiles
                .iter()
                .enumerate()
                .map(|(index, step)| {
                    let jump_id = if index == 0 {
                        None
                    } else {
                        Some(jump_id(&step.name)?)
                    };
                    let destination = Destination::from(self.host(&step.name)?);
                    let proxy = step
                        .proxy_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|id| !id.is_empty())
                        .and_then(|id| self.proxy(id))
                        .map(|proxy| Proxy {
                            id: proxy.id.clone(),
                            protocol: proxy.protocol,
                            address: proxy.host.clone(),
                            port: proxy.port,
                            user: proxy.username.clone(),
                        });
                    let trusted_keys = trust
                        .get(&destination.trust_key())
                        .cloned()
                        .unwrap_or_default();
                    Some(Hop {
                        jump_id,
                        destination,
                        proxy,
                        trust: trusted_keys,
                    })
                })
                .collect()
        });
        Route {
            destination: Destination::from(host),
            hops,
        }
    }
}

#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Record {
    alias: String,
    mark: DiskMark,
    binding: Uuid,
    route: Route,
    suspended: bool,
}

#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Directory {
    installation: PathBuf,
    namespace: Uuid,
    records: BTreeMap<Uuid, Record>,
}

impl Directory {
    fn new(installation: &Path, namespace: Option<Uuid>) -> Self {
        Self {
            installation: installation.to_owned(),
            namespace: namespace.unwrap_or_else(Uuid::new_v4),
            records: BTreeMap::new(),
        }
    }

    fn recovery_namespace(root: &Path) -> Result<Option<Uuid>> {
        match fs::read(root.join(RECOVERY_NAMESPACE)) {
            Ok(raw) => {
                let namespace: Uuid = serde_json::from_slice(&raw)
                    .context("invalid recovered connection binding namespace")?;
                anyhow::ensure!(
                    !namespace.is_nil(),
                    "invalid recovered connection binding namespace"
                );
                Ok(Some(namespace))
            }
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => {
                Err(error).context("failed to read recovered connection binding namespace")
            }
        }
    }

    fn read(root: &Path) -> Result<Option<Self>> {
        Self::read_with_namespace(root, Self::recovery_namespace(root)?)
    }

    fn read_with_namespace(root: &Path, recovery_namespace: Option<Uuid>) -> Result<Option<Self>> {
        let directory = match fs::read(root.join(DIRECTORY).join(RECORDS_FILE)) {
            Ok(raw) => serde_json::from_slice::<Self>(&raw)
                .context("invalid connection binding directory")?,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error).context("failed to read connection binding directory"),
        };
        anyhow::ensure!(
            !directory.namespace.is_nil(),
            "invalid connection binding namespace"
        );
        // A moved configuration or a recovered historical directory has no
        // authority over this installation's current marker generation.
        Ok((directory.installation == root
            && recovery_namespace.is_none_or(|expected| directory.namespace == expected))
        .then_some(directory))
    }

    /// Call under the trust lock. Keep damaged material intact, and first
    /// retire its namespace outside the binding directory. Replacing a broken
    /// file later with an earlier valid file cannot reactivate its bindings.
    fn recover(root: &Path, cause: anyhow::Error) -> Result<(Uuid, bool)> {
        let namespace = Uuid::new_v4();
        store::write_private_json(&root.join(RECOVERY_NAMESPACE), &namespace)
            .context("failed to retire damaged connection binding namespace")?;
        let storage = root.join(DIRECTORY);
        let incident = storage.join(format!("bindings.quarantine-{}.json", Uuid::new_v4()));
        let writable = match fs::rename(storage.join(RECORDS_FILE), &incident) {
            Ok(()) => true,
            Err(error) if error.kind() == ErrorKind::NotFound => true,
            Err(error) => {
                eprintln!(
                    "could not move damaged connection binding data; retained in place: {error}"
                );
                false
            }
        };
        eprintln!("retired damaged connection bindings: {cause}");
        Ok((namespace, writable))
    }

    /// Mutating legacy operations can recover independently of context reads.
    /// A namespace marker lives in the config root so a read-only binding
    /// directory does not prevent the existing host or trust file from saving.
    fn read_for_update(root: &Path) -> Result<DirectoryUpdate> {
        let read = Self::recovery_namespace(root).and_then(|namespace| {
            Self::read_with_namespace(root, namespace).map(|directory| DirectoryUpdate {
                directory,
                namespace,
                writable: true,
            })
        });
        match read {
            Ok(update) => Ok(update),
            Err(error) => {
                let (namespace, writable) = Self::recover(root, error)?;
                Ok(DirectoryUpdate {
                    directory: None,
                    namespace: Some(namespace),
                    writable,
                })
            }
        }
    }

    fn publish(&self, root: &Path) -> Result<()> {
        let directory = root.join(DIRECTORY);
        if !directory.exists() {
            let mut builder = fs::DirBuilder::new();
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                builder.mode(0o700);
            }
            builder.create(&directory)?;
        }
        store::write_private_json(&directory.join(RECORDS_FILE), self)
    }

    /// If the independent store cannot be published, preserve it and remove
    /// its authority before a legacy write continues.
    fn publish_or_retire(&self, root: &Path) -> Result<bool> {
        match self.publish(root) {
            Ok(()) => Ok(true),
            Err(error) => {
                Self::recover(root, error)?;
                Ok(false)
            }
        }
    }

    fn matching(&self, marks: &HostMarks, alias: &str) -> Option<&Record> {
        let MarkState::Present(mark) = marks.state(alias) else {
            return None;
        };
        let record = self.records.get(&mark.connection_id)?;
        (mark.namespace == self.namespace
            && record.mark == mark
            && record.alias == alias
            && !record.binding.is_nil())
        .then_some(record)
    }
}

struct DirectoryUpdate {
    directory: Option<Directory>,
    namespace: Option<Uuid>,
    writable: bool,
}

fn absolute_root() -> Result<PathBuf> {
    store::config_dir()?
        .canonicalize()
        .context("failed to locate service configuration")
}

fn unavailable(error: anyhow::Error) -> HostContextError {
    eprintln!("host context identity unavailable: {error:#}");
    Code::DataUnavailable.into()
}

pub(crate) type MarksToWrite = BTreeMap<String, DiskMark>;

pub(crate) fn write_marks(raw: &mut Value, marks: &MarksToWrite) -> Result<()> {
    for host in raw
        .get_mut("hosts")
        .and_then(Value::as_array_mut)
        .into_iter()
        .flatten()
    {
        if let Some(object) = host.as_object_mut() {
            let mark = object
                .get("name")
                .and_then(Value::as_str)
                .and_then(|alias| marks.get(alias));
            if let Some(mark) = mark {
                object.insert(MARK_FIELD.into(), serde_json::to_value(mark)?);
            } else {
                object.remove(MARK_FIELD);
            }
        }
    }
    Ok(())
}

#[derive(Clone, Copy)]
pub(crate) enum SaveIntent<'a> {
    Preserve,
    Edit { from: &'a str, to: &'a str },
    Replace(&'a [String]),
    Initialize,
}

impl SaveIntent<'_> {
    fn old_alias<'a>(&'a self, alias: &'a str) -> &'a str {
        match self {
            Self::Edit { from, to } if *to == alias => from,
            _ => alias,
        }
    }

    fn assigns_identity(&self, alias: &str) -> bool {
        match self {
            Self::Preserve => false,
            Self::Edit { to, .. } => *to == alias,
            Self::Replace(aliases) => aliases.iter().any(|replacement| replacement == alias),
            Self::Initialize => true,
        }
    }

    fn replaces(&self, alias: &str) -> bool {
        matches!(self, Self::Replace(aliases) if aliases.iter().any(|replacement| replacement == alias))
    }
}

pub(crate) struct Publication {
    _trust_lock: FileLockGuard,
    root: PathBuf,
    directory: Option<Directory>,
    pub(crate) marks: MarksToWrite,
    password_bindings: BTreeMap<String, Uuid>,
    edited_alias: Option<(String, String)>,
}

impl Publication {
    /// Called with .hosts.lock held, for the lifetime of the returned plan.
    pub(crate) fn prepare(
        previous: &DiskConfig,
        next: &AppConfig,
        intent: SaveIntent<'_>,
    ) -> Result<Self> {
        let trust_lock = store::lock_config_file(".known_hosts.lock")?;
        let root = absolute_root()?;
        let DirectoryUpdate {
            directory: stored,
            namespace,
            writable,
        } = Directory::read_for_update(&root)?;
        if !writable {
            return Ok(Self {
                _trust_lock: trust_lock,
                root,
                directory: None,
                marks: BTreeMap::new(),
                password_bindings: BTreeMap::new(),
                edited_alias: None,
            });
        }
        let trust = context_trust_unlocked().ok();
        let prior_routes = RouteIndex::new(&previous.config);
        let next_routes = RouteIndex::new(next);
        let mut directory = Directory::new(&root, namespace);
        if let Some(stored) = &stored {
            directory.namespace = stored.namespace;
        }

        // Allocate all candidate IDs first so jump comparison is independent
        // of host row order. Only matched local markers can transfer identity.
        let mut candidates = BTreeMap::new();
        for (alias, host) in &next_routes.hosts {
            let Some(host) = host else { continue };
            let old_alias = intent.old_alias(alias);
            let prior_host = prior_routes.host(old_alias);
            let matched = stored
                .as_ref()
                .and_then(|stored| stored.matching(&previous.marks, old_alias));
            let continuing = matched.filter(|record| {
                !intent.replaces(alias)
                    && prior_host
                        .is_some_and(|host| Destination::from(host) == record.route.destination)
                    && Destination::from(*host) == record.route.destination
            });
            if let Some(record) = continuing {
                candidates.insert(*alias, (record.mark.connection_id, Some(record)));
            } else if matched.is_some()
                || intent.assigns_identity(alias)
                || !prior_routes.hosts.contains_key(old_alias)
            {
                candidates.insert(*alias, (Uuid::new_v4(), None));
            }
        }

        let mut marks = BTreeMap::new();
        let mut password_bindings = BTreeMap::new();
        for (alias, (connection_id, prior)) in &candidates {
            let host = next_routes
                .host(alias)
                .expect("candidate has a unique host");
            let next_route = next_routes.capture(
                host,
                |jump| candidates.get(jump).map(|entry| entry.0),
                trust.as_ref(),
            );
            let route_changed = prior.is_some_and(|record| {
                let prior_host = prior_routes
                    .host(&record.alias)
                    .expect("continuation has a previous host");
                let previous_route = prior_routes.capture(
                    prior_host,
                    |jump| {
                        stored
                            .as_ref()?
                            .matching(&previous.marks, jump)
                            .map(|record| record.mark.connection_id)
                    },
                    trust.as_ref(),
                );
                previous_route != record.route || next_route != record.route
            });
            let suspended = next_route.hops.is_none()
                || prior.is_some_and(|record| record.suspended)
                || route_changed;
            let mark = prior
                .filter(|record| record.alias == *alias && !route_changed)
                .map_or_else(
                    || DiskMark {
                        namespace: directory.namespace,
                        connection_id: *connection_id,
                        epoch: Uuid::new_v4(),
                    },
                    |record| record.mark,
                );
            let binding = prior
                .filter(|_| !route_changed)
                .map_or_else(Uuid::new_v4, |record| record.binding);
            marks.insert((*alias).to_owned(), mark);
            if !suspended {
                password_bindings.insert((*alias).to_owned(), binding);
            }
            directory.records.insert(
                *connection_id,
                Record {
                    alias: (*alias).to_owned(),
                    mark,
                    binding,
                    route: next_route,
                    suspended,
                },
            );
        }

        let directory = match stored {
            Some(stored) if stored == directory => None,
            None if directory.records.is_empty() && !matches!(intent, SaveIntent::Initialize) => {
                None
            }
            _ => Some(directory),
        };
        Ok(Self {
            _trust_lock: trust_lock,
            root,
            directory,
            marks,
            password_bindings,
            edited_alias: match intent {
                SaveIntent::Edit { from, to } if from != to => Some((from.into(), to.into())),
                _ => None,
            },
        })
    }

    pub(crate) fn password_binding(&self, alias: &str) -> Option<Uuid> {
        self.password_bindings.get(alias).copied()
    }

    pub(crate) fn previous_alias<'a>(&'a self, alias: &'a str) -> &'a str {
        self.edited_alias
            .as_ref()
            .filter(|(_, to)| to == alias)
            .map_or(alias, |(from, _)| from.as_str())
    }

    pub(crate) fn publish(&mut self) -> Result<()> {
        if let Some(directory) = &self.directory {
            if !directory.publish_or_retire(&self.root)? {
                self.marks.clear();
                self.password_bindings.clear();
            }
        }
        Ok(())
    }
}

/// A supported external replacement may contain exact historical markers.
/// Revoke the local records before publishing any of its unchanged bytes.
/// The caller already holds .hosts.lock.
pub(crate) fn invalidate_for_restore_unlocked() -> Result<()> {
    let _trust = store::lock_config_file(".known_hosts.lock")?;
    let root = absolute_root()?;
    if let Some(mut directory) = Directory::read_for_update(&root)?.directory {
        if !directory.records.is_empty() {
            directory.records.clear();
            directory.publish_or_retire(&root)?;
        }
    }
    Ok(())
}

/// The trust writer already holds .known_hosts.lock. It can safely update the
/// directory without acquiring .hosts.lock or inspecting hosts.json.
pub(crate) fn publish_trust_change_unlocked(
    old: &Trust,
    new: &Trust,
    first_contact: bool,
) -> Result<()> {
    if old == new {
        return Ok(());
    }
    let root = absolute_root()?;
    let Some(mut directory) = Directory::read_for_update(&root)?.directory else {
        return Ok(());
    };
    let mut changed = false;
    for record in directory.records.values_mut() {
        let Some(hops) = &mut record.route.hops else {
            continue;
        };
        let mut suspend = false;
        for hop in hops {
            let key = hop.destination.trust_key();
            let old_keys = old.get(&key).cloned().unwrap_or_default();
            let new_keys = new.get(&key).cloned().unwrap_or_default();
            if old_keys == new_keys {
                continue;
            }
            // First TOFU enrollment supplies the trust evidence for this same
            // connection. Any existing trust removal/replacement requires review.
            suspend |= !(first_contact && old_keys.is_empty() && hop.trust.is_empty());
            hop.trust = new_keys;
            changed = true;
        }
        if suspend {
            record.binding = Uuid::new_v4();
            record.suspended = true;
        }
    }
    if changed {
        directory.publish_or_retire(&root)?;
    }
    Ok(())
}

struct Snapshot {
    root: PathBuf,
    disk: DiskConfig,
    directory: Option<Directory>,
    trust: Option<Trust>,
}

impl Snapshot {
    fn load() -> Result<Self> {
        let root = absolute_root()?;
        let disk = host_privilege::read_for_save(&root.join("hosts.json"))?;
        let directory = Directory::read(&root)?;
        let trust = context_trust_unlocked().ok();
        Ok(Self {
            root,
            disk,
            directory,
            trust,
        })
    }

    fn route(&self, index: &RouteIndex<'_>, host: &HostProfile) -> Route {
        index.capture(
            host,
            |jump| {
                let directory = self.directory.as_ref()?;
                directory
                    .matching(&self.disk.marks, jump)
                    .map(|record| record.mark.connection_id)
            },
            self.trust.as_ref(),
        )
    }

    fn record(&self, index: &RouteIndex<'_>, alias: &str) -> HostContextResult<&Record> {
        let host = index.host(alias).ok_or_else(|| {
            if index.hosts.contains_key(alias) {
                Code::BindingSuspended
            } else {
                Code::NotFound
            }
        })?;
        if self.disk.marks.state(alias) == MarkState::Absent {
            return Err(Code::Unbound.into());
        }
        let record = self
            .directory
            .as_ref()
            .and_then(|directory| directory.matching(&self.disk.marks, alias))
            .ok_or(Code::BindingSuspended)?;
        if record.suspended
            || record.route.hops.is_none()
            || self.route(index, host) != record.route
        {
            return Err(Code::BindingSuspended.into());
        }
        Ok(record)
    }

    fn check(
        &self,
        index: &RouteIndex<'_>,
        expected: &ConnectionBinding,
        alias: Option<&str>,
    ) -> HostContextResult<()> {
        let id = Uuid::parse_str(&expected.connection_id).map_err(|_| Code::BindingConflict)?;
        let addressed = self
            .directory
            .as_ref()
            .and_then(|directory| directory.records.get(&id))
            .ok_or(Code::BindingConflict)?;
        if alias.is_some_and(|alias| alias != addressed.alias) {
            return Err(Code::BindingConflict.into());
        }
        let matched = self
            .record(index, &addressed.alias)
            .map_err(|_| Code::BindingConflict)?;
        if matched.mark.connection_id != id || expected.binding != matched.binding.to_string() {
            return Err(Code::BindingConflict.into());
        }
        Ok(())
    }
}

impl From<&Record> for ConnectionBinding {
    fn from(record: &Record) -> Self {
        Self {
            connection_id: record.mark.connection_id.to_string(),
            binding: record.binding.to_string(),
        }
    }
}

/// Explicit startup migration. Uses the current service directory only.
pub fn initialize() -> HostContextResult<()> {
    store::initialize_host_context().map_err(unavailable)
}

/// Read ordinary visible candidates without resolving any login credentials.
pub fn visible_profiles() -> HostContextResult<Vec<HostProfile>> {
    let root = store::config_dir().map_err(unavailable)?;
    let disk = host_privilege::read_for_save(&root.join("hosts.json")).map_err(unavailable)?;
    Ok(disk
        .config
        .hosts
        .into_iter()
        .map(HostProfile::redacted_for_transport)
        .collect())
}

/// Use one immutable configuration, binding and trust snapshot for the whole
/// batch. Shared locks exclude writers without replaying pending commits.
pub fn resolve_many(
    hosts: &[String],
) -> HostContextResult<Vec<HostContextResult<ConnectionBinding>>> {
    let _hosts = store::lock_config_file_shared(".hosts.lock").map_err(unavailable)?;
    let _trust = store::lock_config_file_shared(".known_hosts.lock").map_err(unavailable)?;
    let snapshot = Snapshot::load().map_err(unavailable)?;
    let index = RouteIndex::new(&snapshot.disk.config);
    Ok(hosts
        .iter()
        .map(|alias| snapshot.record(&index, alias).map(ConnectionBinding::from))
        .collect())
}

pub struct LocalBindings;

impl BindingResolver for LocalBindings {
    fn resolve_binding(&self, host: &str) -> HostContextResult<ConnectionBinding> {
        resolve_many(&[host.to_owned()])?.remove(0)
    }

    fn resolve_bound(
        &self,
        host: &str,
        expected_binding: &str,
    ) -> HostContextResult<ConnectionBinding> {
        match self.resolve_binding(host) {
            Ok(binding) if binding.binding == expected_binding => Ok(binding),
            Ok(_) => Err(Code::BindingConflict.into()),
            Err(error) if error.code == Code::DataUnavailable => Err(error),
            Err(_) => Err(Code::BindingConflict.into()),
        }
    }
}

/// A service request holds this snapshot from host filtering until the last
/// resource read or write. Tags and ai_allowed do not change the public binding,
/// so checking only the binding after an unlocked permission check is insufficient.
pub struct LockedView {
    snapshot: Snapshot,
    _trust: FileLockGuard,
    _hosts: FileLockGuard,
}

impl LockedView {
    pub fn open() -> HostContextResult<Self> {
        Self::under_lock(store::lock_config_file(".hosts.lock").map_err(unavailable)?)
    }

    pub fn for_route_confirmation() -> HostContextResult<Self> {
        Self::under_lock(store::hosts_file_lock().map_err(unavailable)?)
    }

    fn under_lock(hosts: FileLockGuard) -> HostContextResult<Self> {
        let trust = store::lock_config_file(".known_hosts.lock").map_err(unavailable)?;
        let snapshot = Snapshot::load().map_err(unavailable)?;
        Ok(Self {
            snapshot,
            _trust: trust,
            _hosts: hosts,
        })
    }

    pub fn visible_aliases<'a>(
        &'a self,
        permitted: impl Fn(&str, &[String], bool) -> bool + 'a,
    ) -> impl Iterator<Item = String> + 'a {
        self.snapshot
            .disk
            .config
            .hosts
            .iter()
            .filter(move |h| permitted(&h.name, &h.tags, h.ai_allowed))
            .map(|h| h.name.clone())
    }

    pub fn resolve_many(&self, hosts: &[String]) -> Vec<HostContextResult<ConnectionBinding>> {
        let index = RouteIndex::new(&self.snapshot.disk.config);
        hosts
            .iter()
            .map(|alias| {
                self.snapshot
                    .record(&index, alias)
                    .map(ConnectionBinding::from)
            })
            .collect()
    }

    fn checked<'a, T>(
        &self,
        connections: impl IntoIterator<Item = (&'a ConnectionBinding, Option<&'a str>)>,
        f: impl FnOnce(&Path) -> HostContextResult<T>,
    ) -> HostContextResult<T> {
        let index = RouteIndex::new(&self.snapshot.disk.config);
        for (connection, alias) in connections {
            self.snapshot.check(&index, connection, alias)?;
        }
        let directory = self.snapshot.root.join(DIRECTORY);
        if !directory.is_dir() {
            return Err(Code::DataUnavailable.into());
        }
        f(&directory)
    }

    pub fn review_route(&self, host: &str) -> HostContextResult<(String, ExpectedRoute)> {
        review_locked(&self.snapshot, host)
    }

    pub fn confirm_route(
        &mut self,
        host: &str,
        review_token: &str,
    ) -> HostContextResult<ConnectionBinding> {
        confirm_locked(&mut self.snapshot, host, review_token)
    }
}

impl BindingResolver for LockedView {
    fn resolve_binding(&self, host: &str) -> HostContextResult<ConnectionBinding> {
        let index = RouteIndex::new(&self.snapshot.disk.config);
        self.snapshot
            .record(&index, host)
            .map(ConnectionBinding::from)
    }
    fn resolve_bound(
        &self,
        host: &str,
        expected_binding: &str,
    ) -> HostContextResult<ConnectionBinding> {
        match self.resolve_binding(host) {
            Ok(binding) if binding.binding == expected_binding => Ok(binding),
            _ => Err(Code::BindingConflict.into()),
        }
    }
}

/// Internal event writers acquire a new view. HTTP callers always reuse the
/// transaction in which the daemon checked the caller's permissions.
#[derive(Clone, Copy, Default)]
pub enum StoreView<'a> {
    #[default]
    Independent,
    Locked(&'a LockedView),
}

impl StoreView<'_> {
    fn checked<'a, T>(
        &self,
        connections: impl IntoIterator<Item = (&'a ConnectionBinding, Option<&'a str>)>,
        f: impl FnOnce(&Path) -> HostContextResult<T>,
    ) -> HostContextResult<T> {
        match self {
            Self::Locked(view) => view.checked(connections, f),
            Self::Independent => LockedView::open()?.checked(connections, f),
        }
    }
    pub(crate) fn with_current<T>(
        &self,
        connection: &ConnectionBinding,
        host: Option<&str>,
        f: impl FnOnce(&Path) -> HostContextResult<T>,
    ) -> HostContextResult<T> {
        self.checked([(connection, host)], f)
    }
    pub(crate) fn with_current_batch<T>(
        &self,
        connections: &[ConnectionBinding],
        f: impl FnOnce(&Path) -> HostContextResult<T>,
    ) -> HostContextResult<T> {
        self.checked(connections.iter().map(|connection| (connection, None)), f)
    }
}

pub fn with_current<T>(
    connection: &ConnectionBinding,
    host: Option<&str>,
    f: impl FnOnce(&Path) -> HostContextResult<T>,
) -> HostContextResult<T> {
    StoreView::default().with_current(connection, host, f)
}
pub fn with_current_batch<T>(
    connections: &[ConnectionBinding],
    f: impl FnOnce(&Path) -> HostContextResult<T>,
) -> HostContextResult<T> {
    StoreView::default().with_current_batch(connections, f)
}

impl Snapshot {
    fn review(&self, alias: &str) -> HostContextResult<(&Record, Route, String)> {
        let index = RouteIndex::new(&self.disk.config);
        let host = index.host(alias).ok_or(Code::NotFound)?;
        let record = self
            .directory
            .as_ref()
            .and_then(|directory| directory.matching(&self.disk.marks, alias))
            .ok_or(Code::Unbound)?;
        let route = self.route(&index, host);
        if route.hops.is_none() || route.destination != record.route.destination {
            return Err(Code::BindingSuspended.into());
        }
        if !record.suspended && record.route == route {
            return Err(Code::BindingConflict.into());
        }
        let review = serde_json::to_vec(&(alias, record.mark, record.binding, &route))
            .map_err(|error| unavailable(error.into()))?;
        Ok((record, route, crate::store_commit::sha256_bytes(&review)))
    }
}

/// Read the candidate route and its review token from the same locked
/// configuration. The review includes endpoints without local key paths.
pub fn review_route(host: &str) -> HostContextResult<(String, ExpectedRoute)> {
    let _hosts = store::lock_config_file_shared(".hosts.lock").map_err(unavailable)?;
    let _trust = store::lock_config_file_shared(".known_hosts.lock").map_err(unavailable)?;
    let snapshot = Snapshot::load().map_err(unavailable)?;
    review_locked(&snapshot, host)
}

fn review_locked(snapshot: &Snapshot, host: &str) -> HostContextResult<(String, ExpectedRoute)> {
    let (_, _, token) = snapshot.review(host)?;
    let index = RouteIndex::new(&snapshot.disk.config);
    let mut expected = route_from_lookup(host, |alias| index.host(alias), |id| index.proxy(id))
        .map_err(|_| Code::BindingSuspended)?;
    for step in &mut expected.profiles {
        step.key_path = None;
    }
    Ok((token, expected))
}

/// Return only the review token for a caller that already displays the route.
pub fn suspended_route_token(host: &str) -> HostContextResult<String> {
    Ok(review_route(host)?.0)
}

/// Trusted local management boundary for a human-confirmed complete route.
/// A stale review token cannot reactivate a subsequent route.
pub fn confirm_route(host: &str, review_token: &str) -> HostContextResult<ConnectionBinding> {
    let _hosts = store::store_write_lock().map_err(unavailable)?;
    let _trust = store::lock_config_file(".known_hosts.lock").map_err(unavailable)?;
    let mut snapshot = Snapshot::load().map_err(unavailable)?;
    confirm_locked(&mut snapshot, host, review_token)
}

fn confirm_locked(
    snapshot: &mut Snapshot,
    host: &str,
    review_token: &str,
) -> HostContextResult<ConnectionBinding> {
    let (record, route, current_token) = snapshot.review(host)?;
    if current_token != review_token {
        return Err(Code::BindingConflict.into());
    }
    let id = record.mark.connection_id;
    let directory = snapshot
        .directory
        .as_mut()
        .expect("review checked the directory");
    let record = directory
        .records
        .get_mut(&id)
        .expect("review matched this record");
    record.route = route;
    record.suspended = false;
    record.binding = Uuid::new_v4();
    let binding = ConnectionBinding::from(&*record);
    directory.publish(&snapshot.root).map_err(unavailable)?;
    Ok(binding)
}
