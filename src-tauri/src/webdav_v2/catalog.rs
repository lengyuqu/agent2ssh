//! Read-only projection of an explicitly selected local configuration space.
//! Publishing the proposed map or applying revisions belongs to the transaction.

use super::{
    contract::*,
    identity::{dependencies, normalize_address, record, stable_id, Endpoint, Fields},
    settings::{self, PreferenceSupport},
};
use chrono::{DateTime, Utc};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{ErrorKind, Read},
    path::{Path, PathBuf},
};
use uuid::Uuid;

use crate::{
    embedded_ssh::resolved_username,
    host_context::{HostProfileSnapshot, MAX_BODY_BYTES},
    snippets::Snippet,
    types::{default_group_color, default_host_groups, AppConfig, HostProfile},
};

pub(super) const FILES: &[&str] = &[
    "hosts.json",
    ".host-context-namespace",
    "host_context/bindings.json",
    "host_context/profiles.json",
    "host_context/memory-v1.json",
    "snippets.json",
    "playbooks.toml",
    "policy.toml",
    "policy.json",
    "risk_rules.toml",
    "execution_limits.toml",
    "anomaly.toml",
    "webhook.toml",
    "app_preferences.json",
];

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Slot {
    kind: ObjectKind,
    name: String,
    incarnation: Option<Uuid>,
    row: Revision,
    observed: bool,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct CatalogState {
    config_space_id: ConfigSpaceId,
    dataset_id: DatasetId,
    slots: Vec<Slot>,
    orders: Vec<MemoryOrder>,
    #[serde(default)]
    effective_connections: Vec<Revision>,
    // Local proof of continuity. An alias edit renews the disk epoch but
    // retains this installation's route/account binding, unlike recreation.
    #[serde(default)]
    local_bindings: BTreeMap<Uuid, Uuid>,
}

pub(super) fn default_group_ref(dataset: DatasetId) -> ObjectRef {
    ObjectRef {
        kind: ObjectKind::Group,
        id: ObjectId::try_from(stable_id("dataset-default-group", &dataset))
            .expect("nonzero group identity"),
    }
}

impl CatalogState {
    pub(super) fn connection_binding(&self, id: Uuid) -> Option<Uuid> {
        self.local_bindings.get(&id).copied()
    }
    pub(super) fn record_bindings(&mut self, bytes: &[u8]) -> Result<(), ContractError> {
        let directory: BindingDirectory =
            serde_json::from_slice(bytes).map_err(|_| ContractError::InvalidPackage)?;
        self.local_bindings = directory
            .records
            .into_iter()
            .map(|(id, r)| (id, r.binding))
            .collect();
        Ok(())
    }
    pub(super) fn locators(&self) -> BTreeMap<ObjectRef, String> {
        self.slots
            .iter()
            .filter(|s| s.observed)
            .filter_map(|s| {
                let name = if s.kind == ObjectKind::Connection {
                    super::identity::fields(&s.row)?
                        .get("alias")?
                        .as_str()?
                        .to_owned()
                } else {
                    s.name.clone()
                };
                Some((s.row.object, name))
            })
            .collect()
    }

    /// Persist the accepted identities with the same transaction as the disk
    /// projection. Keep typed key links separate from the hosts.json scan.
    pub(super) fn adopt(&mut self, row: &Revision, name: String, incarnation: Option<Uuid>) {
        let kind = row.object.kind;
        self.slots
            .retain(|s| s.row.object != row.object && !(s.kind == kind && s.name == name));
        let mut raw = row.clone();
        if kind == ObjectKind::Connection {
            self.effective_connections
                .retain(|r| r.object != row.object);
            self.effective_connections.push(row.clone());
            if let RevisionState::Live { references, .. } = &mut raw.state {
                references.retain(|l| l.relation != LinkKind::ManagedKey);
            }
        }
        self.slots.push(Slot {
            kind,
            name,
            incarnation,
            row: raw,
            observed: true,
        });
    }

    pub(super) fn definition_identity(
        &self,
        kind: ObjectKind,
        locator: &str,
        incarnation: Option<Uuid>,
    ) -> Option<ObjectRef> {
        self.slots
            .iter()
            .find(|slot| {
                slot.kind == kind
                    && slot.name == locator
                    && slot.observed
                    && slot.incarnation == incarnation
            })
            .map(|slot| slot.row.object)
    }

    pub(super) fn retire(&mut self, object: ObjectRef) {
        self.slots.retain_mut(|slot| {
            if slot.row.object != object {
                return true;
            }
            if super::definition_removals::tracked(object.kind) {
                // The retired locator seeds a distinct UUID if it is reused,
                // including recreation before the next inventory scan.
                slot.observed = false;
                return true;
            }
            false
        });
        self.effective_connections.retain(|r| r.object != object);
    }

    // A narrow capture has no managed-key projection. It must not turn
    // previously verified links into apparent connection edits.
    pub(super) fn keep_effective_connections(&mut self, previous: &Self) {
        self.effective_connections
            .clone_from(&previous.effective_connections);
    }

    // Recover a prior narrow capture only when the missing link is the
    // entire difference and the key inventory independently confirms it.
    pub(super) fn reconcile_key_links<'a>(
        &mut self,
        common: impl Iterator<Item = &'a Revision>,
        key_links: &BTreeMap<ObjectRef, ObjectRef>,
    ) {
        let known: BTreeMap<_, _> = common
            .filter(|r| key_links.contains_key(&r.object))
            .map(|r| (r.object, r))
            .collect();
        for row in &mut self.effective_connections {
            let Some(&baseline) = known.get(&row.object) else {
                continue;
            };
            let RevisionState::Live { references, .. } = &row.state else {
                continue;
            };
            if references
                .iter()
                .any(|link| link.relation == LinkKind::ManagedKey)
            {
                continue;
            }
            let mut with_key = row.state.clone();
            if let RevisionState::Live { references, .. } = &mut with_key {
                references.push(ObjectLink {
                    relation: LinkKind::ManagedKey,
                    target: key_links[&row.object],
                });
                references.sort_unstable();
            }
            if baseline.state == with_key {
                *row = baseline.clone();
            }
        }
    }

    pub(super) fn set_orders(&mut self, orders: Vec<MemoryOrder>) {
        self.orders = orders;
    }

    pub fn empty(config_space_id: ConfigSpaceId, dataset_id: DatasetId) -> Self {
        Self {
            config_space_id,
            dataset_id,
            slots: Vec::new(),
            orders: Vec::new(),
            effective_connections: Vec::new(),
            local_bindings: BTreeMap::new(),
        }
    }

    /// Confirm a known rename of a named definition which has no native ID.
    /// Use this in the transaction that applies the corresponding file rename.
    pub fn rename_definition(
        &mut self,
        object: ObjectRef,
        new_name: &str,
    ) -> Result<(), ContractError> {
        let new_name = new_name.trim();
        if !matches!(object.kind, ObjectKind::Snippet | ObjectKind::Playbook)
            || new_name.is_empty()
            || self
                .slots
                .iter()
                .any(|slot| slot.kind == object.kind && slot.name == new_name && slot.observed)
        {
            return Err(ContractError::InvalidRequest);
        }
        let slot = self
            .slots
            .iter_mut()
            .find(|slot| slot.row.object == object && slot.observed)
            .ok_or(ContractError::InvalidRequest)?;
        slot.name = new_name.to_owned();
        Ok(())
    }
}

pub struct CaptureOptions<'a> {
    pub root: &'a Path,
    pub config_space_id: ConfigSpaceId,
    pub dataset_id: DatasetId,
    pub credential_generation: u64,
    pub observed_at: DateTime<Utc>,
    pub preference_support: PreferenceSupport,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CatalogIssueKind {
    NeedsIdentityReview,
    SuspendedContext,
    InvalidGroupReference,
    NeedsKeyAssociation,
    UnsupportedPreference,
    NeedsBehaviorConfirmation,
    MissingSinceLastCapture,
    NeedsDefinitionReview,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize)]
pub struct CatalogIssue {
    pub object: ObjectRef,
    pub reason: CatalogIssueKind,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct CatalogPreview {
    pub added: u64,
    pub changed: u64,
    pub unchanged: u64,
    pub issues: Vec<CatalogIssue>,
}

/// Local-only projection metadata, passed to trusted storage adapters.
pub struct MaterialOwner {
    pub object: ObjectRef,
    pub locator: String,
    pub connection_epoch: Option<Uuid>,
}

pub struct MaterialProjection {
    pub config_space_id: ConfigSpaceId,
    pub local_generation: u64,
    pub credential_generation: u64,
    pub objects: Vec<Revision>,
    pub materials: BTreeMap<ObjectRef, LocalMaterial>,
    pub key_links: BTreeMap<ObjectRef, ObjectRef>,
}

pub struct CatalogCandidate {
    pub view: LocalView,
    pub next_state: CatalogState,
    pub preview: CatalogPreview,
    pub material_owners: Vec<MaterialOwner>,
    observed_at: DateTime<Utc>,
    materials_attached: bool,
}

impl CatalogCandidate {
    /// Attach an already scoped, trusted storage snapshot. Credential and key
    /// revisions are supplied by the storage adapters, with snapshot-local
    /// handles for usable material. Ownership is rechecked against this capture.
    pub fn attach_materials(
        &mut self,
        mut projection: MaterialProjection,
    ) -> Result<(), ContractError> {
        if projection.config_space_id != self.view.config_space_id
            || projection.local_generation != self.view.local_generation
            || projection.credential_generation != self.view.credential_generation
        {
            return Err(ContractError::PlanStale);
        }
        let owners: BTreeSet<_> = self
            .material_owners
            .iter()
            .map(|owner| owner.object)
            .collect();
        let live: BTreeSet<_> = self.view.objects.iter().map(|row| row.object).collect();
        let projected: BTreeMap<_, _> = projection
            .objects
            .iter()
            .map(|row| (row.object, row))
            .collect();
        let invalid = || ContractError::InvalidPackage;
        if self.materials_attached
            || projected.len() != projection.objects.len()
            || projected.keys().any(|object| live.contains(object))
            || projection
                .materials
                .keys()
                .any(|object| !projected.contains_key(object))
        {
            return Err(invalid());
        }
        for row in &projection.objects {
            let RevisionState::Live { payload, .. } = &row.state else {
                return Err(invalid());
            };
            if let ObjectPayload::Credential { owner, purpose, .. } = payload {
                let linked = owners.contains(owner)
                    || (owner.kind == ObjectKind::ManagedKey && projected.contains_key(owner));
                if !linked
                    || matches!(purpose, CredentialPurpose::Su { target_account } if target_account != "root")
                {
                    return Err(invalid());
                }
            }
            let state = row.material_state().ok_or_else(invalid)?;
            if matches!(state, MaterialState::LocalOnly | MaterialState::Missing) {
                projection
                    .materials
                    .entry(row.object)
                    .or_insert_with(|| match state {
                        MaterialState::LocalOnly => LocalMaterial::LocalOnly,
                        _ => LocalMaterial::Missing,
                    });
            }
        }

        for (connection, key) in &projection.key_links {
            if connection.kind != ObjectKind::Connection
                || !owners.contains(connection)
                || key.kind != ObjectKind::ManagedKey
                || !projected.contains_key(key)
            {
                return Err(invalid());
            }
        }

        let previous: BTreeMap<_, _> = self
            .next_state
            .effective_connections
            .iter()
            .map(|row| (row.object, row))
            .collect();
        let mut staged = self.view.objects.clone();
        for row in &mut staged {
            let prior = previous.get(&row.object).copied();
            if let Some(&target) = projection.key_links.get(&row.object) {
                let RevisionState::Live { references, .. } = &mut row.state else {
                    return Err(invalid());
                };
                references.push(ObjectLink {
                    relation: LinkKind::ManagedKey,
                    target,
                });
                references.sort_unstable();
            }
            if let Some(old) = prior.filter(|old| old.state == row.state) {
                *row = old.clone();
            } else if prior.is_some() || projection.key_links.contains_key(&row.object) {
                let parents = prior.map(|old| vec![old.revision]).unwrap_or_default();
                row.revision = RevisionId::try_from(stable_id(
                    "catalog-effective-connection",
                    &(row.object, &row.state, &parents),
                ))?;
                row.parent_revisions = parents;
                row.updated_at = self.observed_at;
                row.validate()?;
            }
        }
        staged.extend(projection.objects);
        staged.sort_by_key(|row| row.object);
        // Check the combined graph before mutating any part of the candidate.
        LocalView::validate_parts(&staged, &self.view.memory_order, &projection.materials)?;
        self.next_state.effective_connections = staged
            .iter()
            .filter(|row| row.object.kind == ObjectKind::Connection)
            .cloned()
            .collect();
        self.view.objects = staged;
        self.view.materials = projection.materials;
        self.preview.issues.retain(|issue| {
            issue.reason != CatalogIssueKind::NeedsKeyAssociation
                || !projection.key_links.contains_key(&issue.object)
        });
        self.view.local_generation = local_generation(
            &self.view.objects,
            &self.view.memory_order,
            &self.preview.issues,
        );
        self.materials_attached = true;
        Ok(())
    }
}

pub(super) type Source = BTreeMap<&'static str, Vec<u8>>;

pub(super) fn sources(root: &Path) -> Result<Source, ContractError> {
    let mut sources = BTreeMap::new();
    for &name in FILES {
        let file = match fs::File::open(root.join(name)) {
            Ok(file) => file,
            Err(error) if error.kind() == ErrorKind::NotFound => continue,
            Err(_) => return Err(ContractError::InvalidPackage),
        };
        let mut bytes = Vec::new();
        file.take(MAX_PACKAGE_BYTES as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| ContractError::InvalidPackage)?;
        if bytes.len() > MAX_PACKAGE_BYTES {
            return Err(ContractError::PackageTooLarge);
        }
        sources.insert(name, bytes);
    }
    Ok(sources)
}

fn decode<T: DeserializeOwned>(bytes: Option<&Vec<u8>>) -> Result<Option<T>, ContractError> {
    bytes
        .map(|bytes| serde_json::from_slice(bytes).map_err(|_| ContractError::InvalidPackage))
        .transpose()
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
struct Mark {
    namespace: Uuid,
    connection_id: Uuid,
    epoch: Uuid,
}

#[derive(Deserialize)]
struct BindingDirectory {
    installation: PathBuf,
    namespace: Uuid,
    records: BTreeMap<Uuid, Binding>,
}

#[derive(Deserialize)]
struct Binding {
    alias: String,
    mark: Mark,
    binding: Uuid,
    route: BindingRoute,
    suspended: bool,
}

#[derive(Deserialize)]
struct BindingRoute {
    destination: Destination,
    hops: Option<Vec<BindingHop>>,
}

#[derive(Deserialize)]
struct Destination {
    address: String,
    user: String,
    port: u16,
}

#[derive(Deserialize)]
struct BindingHop {
    jump_id: Option<Uuid>,
    destination: Destination,
    proxy: Option<BindingProxy>,
}

#[derive(Deserialize)]
struct BindingProxy {
    id: String,
    protocol: crate::types::ProxyProtocol,
    address: String,
    port: u16,
    user: Option<String>,
}

impl Destination {
    fn matches(&self, host: &HostProfile) -> bool {
        normalize_address(&self.address) == normalize_address(&host.host)
            && self.user == resolved_username(host)
            && self.port == host.port.unwrap_or(22)
    }
}

#[derive(Deserialize)]
struct Profiles {
    #[serde(default)]
    profiles: BTreeMap<Uuid, HostProfileSnapshot>,
}

#[derive(Deserialize)]
struct Memory {
    #[serde(default)]
    connections: BTreeMap<Uuid, Vec<Entry>>,
}

/// Only migration supplies this view, after V1 has checked the portable
/// document against its own archive's hosts and effective accounts.
#[derive(Default, Deserialize)]
pub(super) struct HistoricalContext {
    connections: BTreeMap<Uuid, HistoricalConnection>,
}

#[derive(Deserialize)]
struct HistoricalConnection {
    alias: String,
    suspended: bool,
    profile: Option<HostProfileSnapshot>,
    entries: Vec<Entry>,
}

impl HistoricalContext {
    fn row(
        &self,
        alias: &str,
        marks: &BTreeMap<String, Option<Mark>>,
    ) -> Option<(Mark, &HistoricalConnection)> {
        let mark = marks.get(alias).copied().flatten()?;
        let row = self.connections.get(&mark.connection_id)?;
        (row.alias == alias).then_some((mark, row))
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    id: ObjectId,
    first: EntryRevision,
    later: Vec<EntryRevision>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EntryRevision {
    id: RevisionId,
    content: EntryContent,
    pinned: bool,
    archived: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EntryContent {
    title: String,
    body: String,
    category: Option<String>,
    tags: Vec<String>,
}

struct Catalog<'a> {
    options: CaptureOptions<'a>,
    previous: BTreeMap<(ObjectKind, String), Slot>,
    local_bindings: BTreeMap<Uuid, Uuid>,
    slots: BTreeMap<(ObjectKind, String), Slot>,
    orders: BTreeMap<ObjectId, MemoryOrder>,
    preview: CatalogPreview,
    material_owners: Vec<MaterialOwner>,
}

impl Catalog<'_> {
    fn issue(&mut self, object: ObjectRef, reason: CatalogIssueKind) {
        self.preview.issues.push(CatalogIssue { object, reason });
    }

    fn object(
        &self,
        kind: ObjectKind,
        name: &str,
        incarnation: Option<Uuid>,
        native: Option<ObjectId>,
    ) -> ObjectRef {
        // The reserved default group has no device-specific identity.
        if kind == ObjectKind::Group && name == "default" {
            return default_group_ref(self.options.dataset_id);
        }
        let previous = self.previous.get(&(kind, name.to_owned()));
        let native = native.filter(|native| {
            previous.is_none_or(|slot| {
                (slot.observed && slot.incarnation == incarnation) || slot.row.object.id != *native
            }) && !self.previous.values().any(|slot| {
                slot.row.object == ObjectRef { kind, id: *native }
                    && (!slot.observed || slot.incarnation != incarnation)
            })
        });
        let id = previous
            .filter(|slot| slot.observed && slot.incarnation == incarnation)
            .map(|slot| slot.row.object.id)
            .or(native)
            .unwrap_or_else(|| {
                ObjectId::try_from(stable_id(
                    "catalog-slot",
                    &(
                        self.options.config_space_id,
                        self.options.dataset_id,
                        kind,
                        name,
                        incarnation,
                        previous.map(|slot| slot.row.object.id),
                    ),
                ))
                .expect("generated nonzero UUID")
            });
        ObjectRef { kind, id }
    }

    fn insert(
        &mut self,
        name: String,
        incarnation: Option<Uuid>,
        object: ObjectRef,
        state: RevisionState,
        source_revision: Option<(RevisionId, Vec<RevisionId>)>,
    ) -> Result<(), ContractError> {
        let key = (object.kind, name.clone());
        if self.slots.contains_key(&key) {
            return Err(ContractError::InvalidPackage);
        }
        let previous = self
            .previous
            .get(&key)
            .filter(|slot| slot.row.object == object);
        let unchanged = previous.filter(|slot| {
            slot.row.state == state
                && source_revision
                    .as_ref()
                    .is_none_or(|(id, _)| slot.row.revision == *id)
        });
        let row = if let Some(previous) = unchanged {
            self.preview.unchanged += 1;
            previous.row.clone()
        } else {
            let parents = previous
                .map(|slot| vec![slot.row.revision])
                .unwrap_or_default();
            let (revision, parent_revisions) = match source_revision {
                Some((id, _)) if previous.is_some_and(|slot| slot.row.revision == id) => {
                    return Err(ContractError::InvalidPackage);
                }
                Some((id, source_parents)) if !source_parents.is_empty() => (id, source_parents),
                Some((id, _)) => (id, parents),
                None => (
                    RevisionId::try_from(stable_id(
                        "catalog-revision",
                        &(object, &state, &parents),
                    ))?,
                    parents,
                ),
            };
            if previous.is_some() {
                self.preview.changed += 1;
            } else {
                self.preview.added += 1;
            }
            Revision {
                object,
                revision,
                parent_revisions,
                updated_at: self.options.observed_at,
                state,
            }
        };
        row.validate()?;
        self.slots.insert(
            key,
            Slot {
                kind: object.kind,
                name,
                incarnation,
                row,
                observed: true,
            },
        );
        Ok(())
    }

    fn record(
        &mut self,
        kind: ObjectKind,
        name: String,
        fields: Fields,
    ) -> Result<ObjectRef, ContractError> {
        let object = self.object(kind, &name, None, None);
        self.insert(name, None, object, record(fields, vec![]), None)?;
        Ok(object)
    }

    fn setting(
        &mut self,
        name: String,
        setting: BehaviorSettingKind,
        fields: Fields,
        reference: Option<ObjectLink>,
    ) -> Result<(), ContractError> {
        let object = self.object(ObjectKind::BehaviorSetting, &name, None, None);
        self.insert(
            name,
            None,
            object,
            RevisionState::Live {
                payload: ObjectPayload::BehaviorSetting { setting, fields },
                references: reference.into_iter().collect(),
            },
            None,
        )?;
        self.issue(object, CatalogIssueKind::NeedsBehaviorConfirmation);
        Ok(())
    }

    fn order(&mut self, host: ObjectId, entry_ids: Vec<ObjectId>) -> Result<(), ContractError> {
        if let Some(previous) = self.orders.get(&host) {
            if previous.entry_ids == entry_ids {
                return Ok(());
            }
        }
        let parents = self
            .orders
            .get(&host)
            .map(|order| vec![order.revision])
            .unwrap_or_default();
        let revision =
            RevisionId::try_from(stable_id("catalog-order", &(host, &entry_ids, &parents)))?;
        self.orders.insert(
            host,
            MemoryOrder {
                connection_id: host,
                revision,
                parent_revisions: parents,
                entry_ids,
            },
        );
        Ok(())
    }
}

fn host_config(
    sources: &Source,
) -> Result<(AppConfig, BTreeMap<String, Option<Mark>>), ContractError> {
    let Some(mut raw) = decode::<Value>(sources.get("hosts.json"))? else {
        return Ok((AppConfig::default(), BTreeMap::new()));
    };
    let mut marks = BTreeMap::new();
    let mut counts = BTreeMap::new();
    if let Some(hosts) = raw.get_mut("hosts").and_then(Value::as_array_mut) {
        for host in hosts {
            let Value::Object(fields) = host else {
                return Err(ContractError::InvalidPackage);
            };
            let marker = fields.remove("_host_context");
            if let Some(id) = marker
                .as_ref()
                .and_then(|mark| mark.get("connection_id"))
                .and_then(Value::as_str)
                .and_then(|id| Uuid::parse_str(id).ok())
            {
                *counts.entry(id).or_insert(0) += 1;
            }
            let name = fields
                .get("name")
                .and_then(Value::as_str)
                .filter(|name| !name.trim().is_empty())
                .ok_or(ContractError::InvalidPackage)?;
            let marker = marker.map(|marker| serde_json::from_value::<Mark>(marker).ok());
            if marks.insert(name.to_owned(), marker).is_some() {
                return Err(ContractError::InvalidPackage);
            }
            for key in ["password", "su_password", "passphrase"] {
                fields.remove(key);
            }
        }
    }
    for mark in marks.values_mut().flatten() {
        if mark.as_ref().is_some_and(|mark| {
            mark.namespace.is_nil()
                || mark.connection_id.is_nil()
                || mark.epoch.is_nil()
                || counts.get(&mark.connection_id) != Some(&1)
        }) {
            *mark = None;
        }
    }
    if let Some(proxies) = raw.get_mut("proxies").and_then(Value::as_array_mut) {
        for proxy in proxies {
            let Value::Object(fields) = proxy else {
                return Err(ContractError::InvalidPackage);
            };
            fields.remove("password");
        }
    }
    raw.as_object_mut()
        .ok_or(ContractError::InvalidPackage)?
        .remove("netcatty_origins");
    let config = serde_json::from_value(raw).map_err(|_| ContractError::InvalidPackage)?;
    Ok((
        config,
        marks
            .into_iter()
            .filter_map(|(alias, mark)| Some((alias, mark?)))
            .collect(),
    ))
}

fn matching_bindings<'a>(
    sources: &Source,
    directory: &'a Option<BindingDirectory>,
    options: &CaptureOptions<'_>,
    marks: &BTreeMap<String, Option<Mark>>,
    config: &AppConfig,
) -> Result<BTreeMap<String, &'a Binding>, ContractError> {
    let recovered = decode::<Uuid>(sources.get(".host-context-namespace"))?;
    if recovered.is_some_and(|namespace| namespace.is_nil()) {
        return Err(ContractError::InvalidPackage);
    }
    let Some(directory) = directory else {
        return Ok(BTreeMap::new());
    };
    let root = options
        .root
        .canonicalize()
        .map_err(|_| ContractError::InvalidPackage)?;
    if directory.namespace.is_nil() {
        return Err(ContractError::InvalidPackage);
    }
    if directory.installation != root || recovered.is_some_and(|value| value != directory.namespace)
    {
        return Ok(BTreeMap::new());
    }
    Ok(config
        .hosts
        .iter()
        .filter_map(|host| {
            let mark = marks.get(&host.name).copied().flatten()?;
            let binding = directory.records.get(&mark.connection_id)?;
            (mark.namespace == directory.namespace
                && mark == binding.mark
                && binding.alias == host.name
                && !binding.binding.is_nil()
                && binding.route.destination.matches(host))
            .then(|| (host.name.clone(), binding))
        })
        .collect())
}

fn route_matches(
    config: &AppConfig,
    host: &HostProfile,
    binding: &Binding,
    bindings: &BTreeMap<String, &Binding>,
) -> bool {
    let Ok(current) = crate::route_binding::route_from_config(config, &host.name) else {
        return false;
    };
    let Some(hops) = &binding.route.hops else {
        return false;
    };
    hops.len() == current.profiles.len()
        && hops
            .iter()
            .zip(current.profiles)
            .enumerate()
            .all(|(index, (hop, resolved))| {
                let Some(actual) = config.hosts.iter().find(|row| row.name == resolved.name) else {
                    return false;
                };
                let proxy = resolved
                    .proxy_id
                    .as_deref()
                    .and_then(|id| current.proxies.iter().find(|proxy| proxy.id == id));
                let proxy_matches = match (&hop.proxy, proxy) {
                    (None, None) => true,
                    (Some(old), Some(new)) => {
                        old.id == new.id
                            && old.protocol == new.protocol
                            && normalize_address(&old.address) == normalize_address(&new.host)
                            && old.port == new.port
                            && old.user == new.username
                    }
                    _ => false,
                };
                let jump_matches = if index == 0 {
                    hop.jump_id.is_none()
                } else {
                    bindings
                        .get(&resolved.name)
                        .is_some_and(|current| hop.jump_id == Some(current.mark.connection_id))
                };
                jump_matches && proxy_matches && hop.destination.matches(actual)
            })
}

fn connection_fields(host: &HostProfile, epoch: Uuid) -> Result<Fields, ContractError> {
    let mut tags = host.tags.clone();
    tags.sort();
    tags.dedup();
    settings::fields(json!({
        "alias": host.name, "address": normalize_address(&host.host).ok_or(ContractError::InvalidPackage)?,
        "protocol": "ssh", "port": host.port.unwrap_or(22), "loginAccount": resolved_username(host),
        "epoch": epoch, "tags": tags, "env": host.env, "role": host.role, "owner": host.owner,
    }))
}

fn endpoint(host: &HostProfile) -> Result<Endpoint, ContractError> {
    let port = host.port.unwrap_or(22);
    if port == 0 {
        return Err(ContractError::InvalidPackage);
    }
    Ok(Endpoint {
        protocol: "ssh".into(),
        address: normalize_address(&host.host).ok_or(ContractError::InvalidPackage)?,
        port,
        account: Some(resolved_username(host)),
    })
}

fn add_context(
    catalog: &mut Catalog<'_>,
    host: ObjectRef,
    mark: Mark,
    profile: Option<&HostProfileSnapshot>,
    entries: &[Entry],
) -> Result<(), ContractError> {
    let incarnation = Some(mark.epoch);
    let connection = ObjectLink {
        relation: LinkKind::Connection,
        target: host,
    };
    if let Some(profile) = profile {
        let name = host.id.as_uuid().to_string();
        let object = catalog.object(ObjectKind::Profile, &name, incarnation, None);
        let fields = settings::fields(json!({
            "connectionEpoch": mark.epoch, "identity": profile.identity,
            "sudo": profile.sudo, "su": profile.su, "system": profile.system,
        }))?;
        let revision = RevisionId::try_from(
            Uuid::parse_str(&profile.revision).map_err(|_| ContractError::InvalidPackage)?,
        )?;
        catalog.insert(
            name,
            incarnation,
            object,
            record(fields, vec![connection]),
            Some((revision, vec![])),
        )?;
    }

    let mut order = Vec::new();
    for entry in entries {
        let name = format!("{}/{}", host.id.as_uuid(), entry.id.as_uuid());
        let object = catalog.object(ObjectKind::Memory, &name, incarnation, Some(entry.id));
        let mut history = Vec::new();
        let mut parents = Vec::new();
        let mut seen = BTreeSet::new();
        let mut current = None;
        for revision in std::iter::once(&entry.first).chain(&entry.later) {
            if !seen.insert(revision.id)
                || revision.content.title.trim().is_empty()
                || revision.content.body.len() > MAX_BODY_BYTES
                || revision.pinned && revision.archived
            {
                return Err(ContractError::InvalidPackage);
            }
            let fields = json!({
                "title": revision.content.title, "body": revision.content.body,
                "category": revision.content.category, "tags": revision.content.tags,
                "pinned": revision.pinned, "archived": revision.archived,
            });
            let mut history_row = settings::fields(fields.clone())?;
            history_row.insert("revision".into(), json!(revision.id));
            history_row.insert("parentRevisions".into(), json!(parents));
            history.push(history_row);
            current = Some((revision.id, parents, fields));
            parents = vec![revision.id];
        }
        if let Some((id, mut parents, fields)) = current {
            if let Some(previous) = catalog.previous.get(&(ObjectKind::Memory, name.clone())) {
                if let Some(prior) = super::identity::fields(&previous.row)
                    .and_then(|fields| fields.get("history"))
                    .and_then(Value::as_array)
                {
                    let known: BTreeMap<_, _> = prior
                        .iter()
                        .filter_map(|row| Some((row.get("revision")?.as_str()?, row)))
                        .collect();
                    // The live store is linear. Retain the actual parents of
                    // imported merges when reading their local projection.
                    for row in &mut history {
                        let id = row
                            .get("revision")
                            .and_then(Value::as_str)
                            .ok_or(ContractError::InvalidPackage)?;
                        if let Some(known_row) = known.get(id) {
                            row.insert(
                                "parentRevisions".into(),
                                known_row["parentRevisions"].clone(),
                            );
                            if **known_row != json!(row) {
                                return Err(ContractError::InvalidPackage);
                            }
                        }
                    }
                }
            }
            if let Some(tip) = history.last() {
                parents = serde_json::from_value(tip["parentRevisions"].clone())
                    .map_err(|_| ContractError::InvalidPackage)?;
            }
            let mut fields = settings::fields(fields)?;
            fields.insert("connectionEpoch".into(), json!(mark.epoch));
            fields.insert("history".into(), json!(history));
            catalog.insert(
                name,
                incarnation,
                object,
                record(fields, vec![connection]),
                Some((id, parents)),
            )?;
            order.push(object.id);
        }
    }
    if !order.is_empty() || catalog.orders.contains_key(&host.id) {
        catalog.order(host.id, order)?;
    }
    Ok(())
}

fn read_connections(
    catalog: &mut Catalog<'_>,
    sources: &Source,
    historical: Option<&HistoricalContext>,
) -> Result<(), ContractError> {
    let (mut config, marks) = host_config(sources)?;
    let directory = decode::<BindingDirectory>(sources.get("host_context/bindings.json"))?;
    let profiles = decode::<Profiles>(sources.get("host_context/profiles.json"))?
        .map(|file| file.profiles)
        .unwrap_or_default();
    let memory = decode::<Memory>(sources.get("host_context/memory-v1.json"))?
        .map(|file| file.connections)
        .unwrap_or_default();

    if !config
        .groups
        .iter()
        .any(|group| group.id.trim() == "default")
        && !config.hosts.is_empty()
    {
        config.groups.extend(default_host_groups());
    }
    let mut groups = BTreeMap::new();
    for group in &config.groups {
        let id = group.id.trim();
        let id = if id.is_empty() { "default" } else { id };
        let name = group.name.trim();
        let color = group.color.trim();
        let color = if color.len() == 7
            && color.starts_with('#')
            && color[1..].bytes().all(|byte| byte.is_ascii_hexdigit())
        {
            color.to_ascii_uppercase()
        } else {
            default_group_color()
        };
        let native = (id == "default")
            .then(|| {
                ObjectId::try_from(stable_id(
                    "dataset-default-group",
                    &catalog.options.dataset_id,
                ))
            })
            .transpose()?;
        let object = catalog.object(ObjectKind::Group, id, None, native);
        let mut fields = settings::fields(json!({
            "name": if name.is_empty() { id } else { name },
            "color": color, "sortOrder": group.sort_order,
        }))?;
        if native.is_some() {
            fields.insert("isDefault".into(), Value::Bool(true));
        }
        catalog.insert(id.into(), None, object, record(fields, vec![]), None)?;
        groups.insert(id, object);
    }

    let mut proxies = BTreeMap::new();
    for proxy in &mut config.proxies {
        proxy.trim_fields();
        if proxy.id.is_empty() || proxy.name.is_empty() || proxy.port == 0 {
            return Err(ContractError::InvalidPackage);
        }
        let address = normalize_address(&proxy.host).ok_or(ContractError::InvalidPackage)?;
        let incarnation = Some(super::definition_removals::proxy_incarnation(
            proxy, &address,
        ));
        let object = catalog.object(ObjectKind::Proxy, &proxy.id, incarnation, None);
        catalog.insert(
            proxy.id.clone(),
            incarnation,
            object,
            record(
                settings::fields(json!({
                    "name": proxy.name, "protocol": proxy.protocol, "address": address,
                    "port": proxy.port, "username": proxy.username,
                }))?,
                vec![],
            ),
            None,
        )?;
        catalog.material_owners.push(MaterialOwner {
            object,
            locator: proxy.id.clone(),
            connection_epoch: None,
        });
        proxies.insert(proxy.id.clone(), object);
    }

    let bindings = matching_bindings(sources, &directory, &catalog.options, &marks, &config)?;
    let prior_bindings = std::mem::take(&mut catalog.local_bindings);
    let mut hosts = BTreeMap::new();
    for host in &config.hosts {
        let endpoint = endpoint(host)?;
        let mark = bindings
            .get(&host.name)
            .map(|binding| {
                let mut mark = binding.mark;
                if !binding.suspended && route_matches(&config, host, binding, &bindings) {
                    catalog
                        .local_bindings
                        .insert(mark.connection_id, binding.binding);
                    let name = format!("binding/{}/{}", mark.namespace, mark.connection_id);
                    if prior_bindings.get(&mark.connection_id) == Some(&binding.binding) {
                        if let Some(epoch) = catalog
                            .previous
                            .get(&(ObjectKind::Connection, name))
                            .filter(|slot| {
                                slot.observed && slot.row.object.id.as_uuid() == mark.connection_id
                            })
                            .and_then(|slot| slot.incarnation)
                        {
                            mark.epoch = epoch;
                        }
                    }
                }
                mark
            })
            .or_else(|| {
                historical.and_then(|context| context.row(&host.name, &marks).map(|(mark, _)| mark))
            });
        let (name, incarnation, native) = match mark {
            Some(mark) => (
                format!("binding/{}/{}", mark.namespace, mark.connection_id),
                Some(mark.epoch),
                Some(ObjectId::try_from(mark.connection_id)?),
            ),
            None => (
                format!("alias/{}", host.name),
                Some(stable_id("legacy-endpoint", &endpoint)),
                None,
            ),
        };
        let object = catalog.object(ObjectKind::Connection, &name, incarnation, native);
        hosts.insert(host.name.clone(), (name, incarnation, object, mark));
    }

    let aliases: BTreeMap<_, _> = hosts
        .iter()
        .map(|(alias, (_, _, object, _))| (alias.clone(), *object))
        .collect();
    for host in &config.hosts {
        let (name, incarnation, object, mark) = &hosts[&host.name];
        let epoch = mark
            .map(|mark| mark.epoch)
            .unwrap_or_else(|| stable_id("provisional-epoch", object));

        if crate::route_binding::route_from_config(&config, &host.name).is_err() {
            // A dangling jump or proxy may not be published as a direct route.
            catalog.issue(*object, CatalogIssueKind::NeedsIdentityReview);
            continue;
        }
        let group = match groups.get(host.group.trim()) {
            Some(group) => *group,
            None => {
                if !host.group.trim().is_empty() {
                    catalog.issue(*object, CatalogIssueKind::InvalidGroupReference);
                }
                groups["default"]
            }
        };
        let mut links = vec![ObjectLink {
            relation: LinkKind::Group,
            target: group,
        }];
        for (name, relation, targets) in [
            (&host.jump_host, LinkKind::Jump, &aliases),
            (&host.proxy_id, LinkKind::Proxy, &proxies),
        ] {
            if let Some(name) = name
                .as_deref()
                .map(str::trim)
                .filter(|name| !name.is_empty())
            {
                let target = *targets.get(name).ok_or(ContractError::InvalidPackage)?;
                links.push(ObjectLink { relation, target });
            }
        }
        catalog.insert(
            name.clone(),
            *incarnation,
            *object,
            record(connection_fields(host, epoch)?, links),
            None,
        )?;
        let retired = catalog
            .previous
            .get(&(ObjectKind::Connection, name.clone()))
            .is_some_and(|previous| !previous.observed);
        let binding = bindings.get(&host.name);
        let archived = historical.and_then(|context| context.row(&host.name, &marks));
        match binding {
            Some(binding)
                if !retired
                    && object.id.as_uuid() == binding.mark.connection_id
                    && !binding.suspended
                    && route_matches(&config, host, binding, &bindings) =>
            {
                catalog.material_owners.push(MaterialOwner {
                    object: *object,
                    locator: host.name.clone(),
                    connection_epoch: Some(epoch),
                });
                let mark = Mark {
                    epoch,
                    ..binding.mark
                };
                add_context(
                    catalog,
                    *object,
                    mark,
                    profiles.get(&mark.connection_id),
                    memory
                        .get(&mark.connection_id)
                        .map(Vec::as_slice)
                        .unwrap_or(&[]),
                )?;
            }
            Some(_) => catalog.issue(*object, CatalogIssueKind::SuspendedContext),
            None if historical.is_some() => match archived {
                Some((_, row)) if row.suspended => {
                    catalog.issue(*object, CatalogIssueKind::SuspendedContext);
                }
                row => {
                    catalog.material_owners.push(MaterialOwner {
                        object: *object,
                        locator: host.name.clone(),
                        connection_epoch: Some(epoch),
                    });
                    if let Some((mark, row)) = row {
                        add_context(catalog, *object, mark, row.profile.as_ref(), &row.entries)?;
                    } else {
                        catalog.issue(*object, CatalogIssueKind::NeedsIdentityReview);
                    }
                }
            },
            None => catalog.issue(*object, CatalogIssueKind::NeedsIdentityReview),
        }

        if host
            .key_path
            .as_deref()
            .is_some_and(|path| !path.trim().is_empty())
        {
            catalog.issue(*object, CatalogIssueKind::NeedsKeyAssociation);
        }
        for (setting, value, field) in [
            (
                BehaviorSettingKind::ConnectionRisk,
                json!(host.risk_override),
                "risk_override",
            ),
            (
                BehaviorSettingKind::ConnectionInit,
                json!(host.init_command),
                "init_command",
            ),
            (
                BehaviorSettingKind::ConnectionAi,
                json!(host.ai_allowed),
                "ai_allowed",
            ),
        ] {
            if !value.is_null() {
                catalog.setting(
                    format!("{}/{field}", object.id.as_uuid()),
                    setting,
                    BTreeMap::from([("value".into(), value)]),
                    Some(ObjectLink {
                        relation: LinkKind::Connection,
                        target: *object,
                    }),
                )?;
            }
        }
    }
    read_definitions(catalog, sources, &aliases)
}

fn read_definitions(
    catalog: &mut Catalog<'_>,
    sources: &Source,
    hosts: &BTreeMap<String, ObjectRef>,
) -> Result<(), ContractError> {
    if let Some(snippets) = decode::<Vec<Value>>(sources.get("snippets.json"))? {
        for source in snippets {
            let parsed: Snippet = serde_json::from_value(source.clone())
                .map_err(|_| ContractError::InvalidPackage)?;
            let known = serde_json::to_value(&parsed).map_err(|_| ContractError::InvalidPackage)?;
            // Sparse local files may express an optional field as null.
            if source.as_object().is_none_or(|fields| {
                fields.keys().any(|field| {
                    !matches!(
                        field.as_str(),
                        "name" | "command" | "description" | "favorite" | "params"
                    )
                })
            }) || source.get("params").is_some_and(|params| {
                !params.is_null() && !settings::known_shape(params, &known["params"])
            }) {
                return Err(ContractError::UnsupportedFeature);
            }
            let snippet = crate::snippets::validate_snippet(parsed)
                .map_err(|_| ContractError::InvalidPackage)?;
            catalog.record(
                ObjectKind::Snippet,
                snippet.name.clone(),
                settings::fields(json!(snippet))?,
            )?;
        }
    }
    if let Some(bytes) = sources.get("playbooks.toml") {
        for mut playbook in settings::playbooks(bytes)? {
            let risk = playbook.risk_override.take();
            playbook.tags.sort();
            playbook.tags.dedup();
            let mut fields = settings::fields(json!(playbook))?;
            fields.remove("risk_override");
            let object = catalog.record(ObjectKind::Playbook, playbook.name, fields)?;
            if let Some(value) = risk {
                catalog.setting(
                    format!("{}/playbook_risk", object.id.as_uuid()),
                    BehaviorSettingKind::PlaybookRisk,
                    BTreeMap::from([("value".into(), json!(value))]),
                    Some(ObjectLink {
                        relation: LinkKind::Playbook,
                        target: object,
                    }),
                )?;
            }
        }
    }

    let policy = ["policy.toml", "policy.json", "risk_rules.toml"]
        .into_iter()
        .find(|file| sources.contains_key(file));
    for file in policy
        .into_iter()
        .chain(["execution_limits.toml", "anomaly.toml", "webhook.toml"])
    {
        if let Some(bytes) = sources.get(file) {
            let setting = settings::configuration_setting(file, bytes, hosts)?;
            catalog.setting(setting.name.into(), setting.kind, setting.fields, None)?;
        }
    }
    if let Some(bytes) = sources.get("app_preferences.json") {
        if let Some(fields) = settings::preference(bytes)? {
            let name = "closeWindowAction";
            match catalog.options.preference_support {
                PreferenceSupport::CloseWindowAction => {
                    catalog.record(ObjectKind::Preference, name.into(), fields)?;
                }
                PreferenceSupport::LocalOnly => {
                    let object = catalog.object(ObjectKind::Preference, name, None, None);
                    catalog.issue(object, CatalogIssueKind::UnsupportedPreference);
                }
            }
        }
    }
    Ok(())
}

/// Capture by explicitly supplied configuration directory. Two identical
/// reads are required because legacy tools can bypass extension entry points.
/// G3 must still recheck generations and hold its writer lock at publication.
pub fn capture(
    options: CaptureOptions<'_>,
    previous: &CatalogState,
) -> Result<CatalogCandidate, ContractError> {
    if options.config_space_id != previous.config_space_id
        || options.dataset_id != previous.dataset_id
    {
        return Err(ContractError::TargetChanged);
    }
    if options.root.join(".commit.json").exists() {
        return Err(ContractError::LocalRecoveryRequired);
    }
    let source = sources(options.root)?;
    if source != sources(options.root)? {
        return Err(ContractError::PlanStale);
    }
    if options.root.join(".commit.json").exists() {
        return Err(ContractError::LocalRecoveryRequired);
    }
    capture_files(options, previous, &source, None)
}

/// Project validated archive members in memory. A historical capture does not
/// read bindings, follow disk paths, or treat a V1 marker as a local binding.
pub(super) fn capture_files(
    options: CaptureOptions<'_>,
    previous: &CatalogState,
    source: &Source,
    historical: Option<&HistoricalContext>,
) -> Result<CatalogCandidate, ContractError> {
    if options.config_space_id != previous.config_space_id
        || options.dataset_id != previous.dataset_id
    {
        return Err(ContractError::TargetChanged);
    }
    let mut catalog = Catalog {
        options,
        local_bindings: previous.local_bindings.clone(),
        previous: previous
            .slots
            .iter()
            .map(|slot| ((slot.kind, slot.name.clone()), slot.clone()))
            .collect(),
        slots: BTreeMap::new(),
        orders: previous
            .orders
            .iter()
            .map(|order| (order.connection_id, order.clone()))
            .collect(),
        preview: CatalogPreview::default(),
        material_owners: Vec::new(),
    };
    if catalog.previous.len() != previous.slots.len()
        || catalog.orders.len() != previous.orders.len()
    {
        return Err(ContractError::InvalidPackage);
    }
    read_connections(&mut catalog, source, historical)?;

    let mut objects: Vec<_> = catalog
        .slots
        .values()
        .map(|slot| slot.row.clone())
        .collect();
    objects.sort_by_key(|row| row.object);
    let all: BTreeSet<_> = objects.iter().map(|row| row.object).collect();
    if all.len() != objects.len()
        || objects
            .iter()
            .flat_map(dependencies)
            .any(|target| !all.contains(&target))
    {
        return Err(ContractError::InvalidPackage);
    }
    let slot_keys: BTreeSet<_> = catalog.slots.keys().cloned().collect();
    for (key, mut slot) in std::mem::take(&mut catalog.previous) {
        if !slot_keys.contains(&key) {
            if slot.observed {
                catalog.issue(slot.row.object, CatalogIssueKind::MissingSinceLastCapture);
            }
            slot.observed = false;
            catalog.slots.insert(key, slot);
        }
    }
    let memory_order: Vec<_> = catalog
        .orders
        .values()
        .filter(|order| {
            all.contains(&ObjectRef {
                kind: ObjectKind::Connection,
                id: order.connection_id,
            }) && order.entry_ids.iter().all(|&id| {
                all.contains(&ObjectRef {
                    kind: ObjectKind::Memory,
                    id,
                })
            }) && !order.entry_ids.is_empty()
        })
        .cloned()
        .collect();
    catalog.preview.issues.sort_unstable();
    catalog.preview.issues.dedup();
    catalog.material_owners.sort_by_key(|owner| owner.object);
    let local_generation = local_generation(&objects, &memory_order, &catalog.preview.issues);
    Ok(CatalogCandidate {
        view: LocalView {
            config_space_id: catalog.options.config_space_id,
            local_generation,
            credential_generation: catalog.options.credential_generation,
            objects,
            memory_order,
            materials: BTreeMap::new(),
        },
        next_state: CatalogState {
            config_space_id: catalog.options.config_space_id,
            dataset_id: catalog.options.dataset_id,
            slots: catalog.slots.into_values().collect(),
            orders: catalog.orders.into_values().collect(),
            effective_connections: previous.effective_connections.clone(),
            local_bindings: catalog.local_bindings,
        },
        preview: catalog.preview,
        material_owners: catalog.material_owners,
        observed_at: catalog.options.observed_at,
        materials_attached: false,
    })
}

fn local_generation(
    objects: &[Revision],
    memory_order: &[MemoryOrder],
    issues: &[CatalogIssue],
) -> u64 {
    let revisions: Vec<_> = objects
        .iter()
        .map(|row| (row.object, row.revision, &row.state, &row.parent_revisions))
        .collect();
    let generation = stable_id("catalog-generation", &(revisions, memory_order, issues));
    u64::from_be_bytes(
        generation.as_bytes()[..8]
            .try_into()
            .expect("fixed UUID length"),
    )
}
