//! Credential conversion within one authorized service and plan. The catalog
//! supplies local owner associations after checking identity, lifecycle and
//! account/route. Managed-key associations come from the verified key adapter.
//! Callers never provide store account names or resolve a handle outside its
//! snapshot. Only the envelope adapter receives an exported SecretMaterial.

use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};

use serde_json::Value;
use subtle::ConstantTimeEq as _;
use zeroize::Zeroizing;

use crate::{
    host_context::identity::{DiskMark, MARK_FIELD},
    route_binding::{route_from_lookup, RouteProxy},
    secrets::{self, PortableSecretSlot as Slot, PortableSecretStore, SecretRef},
    store::{
        self,
        host_privilege::{parse_disk_config, DiskConfig},
    },
    store_commit::{sha256_bytes, COMMIT_FILE},
    types::{AppConfig, HostProfile, ProxyProfile},
};

use super::contract::{
    ConfigSpaceId, ContractError as Error, CredentialPurpose, LocalMaterial, MaterialState,
    ObjectKind, ObjectPayload, ObjectRef, Operation, Revision, RevisionState, Scope, SecretHandle,
    SecretMaterial,
};

type CapturedSlot = (Vec<String>, Option<Zeroizing<String>>);
type Result<T> = std::result::Result<T, Error>;

/// Created only from the selected service's matched local projections, never
/// from aliases, proxy IDs, key paths or slot names in a peer payload.
pub(crate) struct CredentialBinding {
    object: ObjectRef,
    owner: ObjectRef,
    purpose: CredentialPurpose,
    slots: Vec<Slot>,
    key_path: Option<PathBuf>,
    explicitly_cleared: bool,
}

impl CredentialBinding {
    pub(crate) fn login(object: ObjectRef, owner: ObjectRef, alias: String) -> Self {
        Self {
            object,
            owner,
            purpose: CredentialPurpose::SshLogin {},
            slots: vec![Slot::Login(alias)],
            key_path: None,
            explicitly_cleared: false,
        }
    }

    pub(crate) fn su(
        object: ObjectRef,
        owner: ObjectRef,
        target_account: String,
        alias: String,
    ) -> Self {
        Self {
            object,
            owner,
            purpose: CredentialPurpose::Su { target_account },
            slots: vec![Slot::Su(alias)],
            key_path: None,
            explicitly_cleared: false,
        }
    }

    pub(crate) fn proxy(object: ObjectRef, owner: ObjectRef, proxy_id: String) -> Self {
        Self {
            object,
            owner,
            purpose: CredentialPurpose::ProxyPassword {},
            slots: vec![Slot::Proxy(proxy_id)],
            key_path: None,
            explicitly_cleared: false,
        }
    }

    /// The caller has verified the managed key and its complete local set of
    /// borrower aliases. The key path is local to this configuration only.
    pub(crate) fn passphrase(
        object: ObjectRef,
        owner: ObjectRef,
        verified_key_path: PathBuf,
        borrowers: Vec<String>,
    ) -> Self {
        Self {
            object,
            owner,
            purpose: CredentialPurpose::PrivateKeyPassphrase {},
            slots: borrowers.into_iter().map(Slot::Passphrase).collect(),
            key_path: Some(verified_key_path),
            explicitly_cleared: false,
        }
    }

    pub(super) fn with_explicit_clear(mut self, verified: bool) -> Self {
        self.explicitly_cleared = verified;
        self
    }

    fn validate(&self) -> Result<()> {
        let kind = match self.purpose {
            CredentialPurpose::SshLogin {} | CredentialPurpose::Su { .. } => ObjectKind::Connection,
            CredentialPurpose::ProxyPassword {} => ObjectKind::Proxy,
            CredentialPurpose::PrivateKeyPassphrase {} => ObjectKind::ManagedKey,
        };
        if self.object.kind != ObjectKind::Credential
            || self.owner.kind != kind
            || self
                .slots
                .iter()
                .any(|slot| slot.local_id().trim().is_empty())
            || self
                .key_path
                .as_deref()
                .is_some_and(|path| !path.is_absolute())
        {
            return Err(Error::InvalidRequest);
        }
        Ok(())
    }

    fn validate_attachments(&self, config: &AppConfig) -> Result<()> {
        let Some(path) = self.key_path.as_deref() else {
            return Ok(());
        };
        let users: BTreeSet<_> = self.slots.iter().map(Slot::local_id).collect();
        for alias in &users {
            if unique_host(config, alias)?
                .is_some_and(|host| host.key_path.as_deref().map(Path::new) != Some(path))
            {
                return Err(Error::NeedsCredentials);
            }
        }
        if config.hosts.iter().any(|host| {
            host.key_path.as_deref().map(Path::new) == Some(path)
                && !users.contains(host.name.as_str())
        }) {
            return Err(Error::NeedsCredentials);
        }
        Ok(())
    }

    fn available_in_scope(&self, scope: &Scope) -> bool {
        scope.0.contains(&self.object.kind)
            && scope.0.contains(&self.owner.kind)
            && !matches!(&self.purpose, CredentialPurpose::Su { target_account }
                if target_account != "root")
            && !self.slots.is_empty()
    }

    fn incoming_state(
        &self,
        revision: &Revision,
        material: Option<&SecretMaterial>,
    ) -> Result<MaterialState> {
        let RevisionState::Live {
            payload:
                ObjectPayload::Credential {
                    purpose,
                    owner,
                    material_state,
                },
            ..
        } = &revision.state
        else {
            return Err(Error::InvalidPackage);
        };
        if revision.object != self.object || *owner != self.owner || *purpose != self.purpose {
            return Err(Error::InvalidPackage);
        }
        match (material_state, material) {
            (MaterialState::Present, Some(material))
                if material.object == self.object
                    && !material.value.is_empty()
                    && !secrets::is_secret_ref(&material.value) => {}
            (MaterialState::Missing | MaterialState::LocalOnly | MaterialState::Cleared, None) => {}
            _ => return Err(Error::InvalidPackage),
        }
        Ok(*material_state)
    }
}

impl Slot {
    fn local_id(&self) -> &str {
        match self {
            Self::Login(alias) | Self::Su(alias) | Self::Proxy(alias) | Self::Passphrase(alias) => {
                alias
            }
        }
    }

    fn field(&self) -> &str {
        match self {
            Self::Login(_) | Self::Proxy(_) => "password",
            Self::Su(_) => "su_password",
            Self::Passphrase(_) => "passphrase",
        }
    }

    fn reference<'a>(&self, disk: &'a DiskConfig) -> Result<Reference<'a>> {
        let reference = match self {
            Self::Proxy(id) => {
                unique_proxy(&disk.config, id)?.and_then(|proxy| proxy.password.as_deref())
            }
            Self::Login(alias) => {
                unique_host(&disk.config, alias)?.and_then(|host| host.password.as_deref())
            }
            Self::Passphrase(alias) => {
                unique_host(&disk.config, alias)?.and_then(|host| host.passphrase.as_deref())
            }
            Self::Su(alias) => {
                let Some(host) = unique_host(&disk.config, alias)? else {
                    return Ok(Reference::Missing);
                };
                match disk
                    .portable_su_reference(host)
                    .map_err(|_| Error::NeedsCredentials)?
                {
                    Some(Some(reference)) => Some(reference),
                    Some(None) => return Ok(Reference::Cleared),
                    None => None,
                }
            }
        };
        match reference {
            Some(reference)
                if matches!(
                    secrets::parse_secret_ref(reference),
                    Some(SecretRef::Tagged(_))
                ) =>
            {
                Ok(Reference::Tagged(reference))
            }
            Some("") | None => Ok(Reference::Missing),
            _ => Err(Error::NeedsCredentials),
        }
    }

    fn row<'a>(&self, config: &'a Value) -> Option<&'a Value> {
        let (collection, key) = self.location();
        config[collection]
            .as_array()?
            .iter()
            .find(|row| row[key].as_str() == Some(self.local_id()))
    }

    fn row_mut<'a>(&self, config: &'a mut Value) -> Option<&'a mut Value> {
        let (collection, key) = self.location();
        config[collection]
            .as_array_mut()?
            .iter_mut()
            .find(|row| row[key].as_str() == Some(self.local_id()))
    }

    fn location(&self) -> (&str, &str) {
        match self {
            Self::Proxy(_) => ("proxies", "id"),
            _ => ("hosts", "name"),
        }
    }
}

fn only<T>(mut matches: impl Iterator<Item = T>) -> Result<Option<T>> {
    let item = matches.next();
    if matches.next().is_some() {
        return Err(Error::NeedsCredentials);
    }
    Ok(item)
}

fn unique_host<'a>(config: &'a AppConfig, alias: &str) -> Result<Option<&'a HostProfile>> {
    only(config.hosts.iter().filter(|host| host.name == alias))
}

fn unique_proxy<'a>(config: &'a AppConfig, id: &str) -> Result<Option<&'a ProxyProfile>> {
    only(config.proxies.iter().filter(|proxy| proxy.id == id))
}

enum Reference<'a> {
    Tagged(&'a str),
    Cleared,
    Missing,
}

enum Reading {
    Value(Zeroizing<String>),
    Cleared,
    Missing,
    Locked,
    Unreadable,
}

#[cfg(test)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum CredentialComparison {
    Equal,
    Different,
    Cleared,
    Missing,
    LocalOnly,
    Locked,
    Unreadable,
}

struct Observed {
    binding: CredentialBinding,
    material: LocalMaterial,
}

#[derive(PartialEq, Eq)]
struct Preimage {
    root: PathBuf,
    hosts: Option<String>,
    credentials: Option<String>,
}

struct LocalFiles {
    root: PathBuf,
    hosts: Option<Zeroizing<Vec<u8>>>,
    secrets: Option<Vec<u8>>,
}

impl LocalFiles {
    /// The caller already holds the hosts lock followed by the secret lock.
    fn read() -> Result<Self> {
        let root = store::config_dir().map_err(|_| Error::LocalRecoveryRequired)?;
        if read_optional(&root.join(COMMIT_FILE))?.is_some() {
            return Err(Error::LocalRecoveryRequired);
        }
        let hosts = read_optional(&root.join("hosts.json"))?.map(Zeroizing::new);
        let secrets = read_optional(&root.join(secrets::SECRETS_FILE))?;
        Ok(Self {
            root,
            hosts,
            secrets,
        })
    }

    fn hosts_bytes(&self) -> Option<&[u8]> {
        self.hosts.as_deref().map(Vec::as_slice)
    }

    fn preimage(&self) -> Preimage {
        Preimage {
            root: self.root.clone(),
            hosts: self.hosts_bytes().map(sha256_bytes),
            credentials: self.secrets.as_deref().map(sha256_bytes),
        }
    }

    fn disk(&self) -> Result<DiskConfig> {
        parse_disk_config(self.hosts_bytes().unwrap_or(b"{}"))
            .map_err(|_| Error::LocalRecoveryRequired)
    }

    fn unlocked_store(&self) -> Result<Option<PortableSecretStore>> {
        self.secrets
            .as_deref()
            .map(PortableSecretStore::open)
            .transpose()
    }
}

fn read_optional(path: &Path) -> Result<Option<Vec<u8>>> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(_) => Err(Error::LocalRecoveryRequired),
    }
}

#[cfg(test)]
fn with_local_files<T>(f: impl FnOnce(LocalFiles) -> Result<T>) -> Result<T> {
    let _hosts =
        store::lock_config_file_shared(".hosts.lock").map_err(|_| Error::LocalRecoveryRequired)?;
    let _secrets = store::lock_config_file_shared(".secrets.lock")
        .map_err(|_| Error::LocalRecoveryRequired)?;
    f(LocalFiles::read()?)
}

/// In-memory scope-specific inventory. It keeps no decrypted materials or
/// store keys while awaiting a network operation or the user's decision.
pub(crate) struct CredentialSnapshot {
    config_space: ConfigSpaceId,
    operation: Operation,
    includes_credentials: bool,
    preimage: Preimage,
    entries: BTreeMap<ObjectRef, Observed>,
}

impl CredentialSnapshot {
    /// `catalog_hosts` is the exact local file used to build the associations
    /// (`None` for an uninitialized hosts file). An intervening writer makes
    /// the associations stale; the caller rebuilds the catalog before retry.
    /// The service may use the existing unlock flow before capturing.
    #[cfg(test)]
    pub(crate) fn capture(
        config_space: ConfigSpaceId,
        operation: Operation,
        scope: &Scope,
        catalog_hosts: Option<&[u8]>,
        bindings: Vec<CredentialBinding>,
    ) -> Result<Self> {
        with_local_files(|files| {
            Self::capture_locked(
                config_space,
                operation,
                scope,
                catalog_hosts,
                bindings,
                files,
            )
        })
    }

    /// The transaction already owns both the hosts and credential locks.
    pub(crate) fn capture_under_locks(
        config_space: ConfigSpaceId,
        operation: Operation,
        scope: &Scope,
        catalog_hosts: Option<&[u8]>,
        bindings: Vec<CredentialBinding>,
    ) -> Result<Self> {
        Self::capture_locked(
            config_space,
            operation,
            scope,
            catalog_hosts,
            bindings,
            LocalFiles::read()?,
        )
    }

    fn capture_locked(
        config_space: ConfigSpaceId,
        operation: Operation,
        scope: &Scope,
        catalog_hosts: Option<&[u8]>,
        bindings: Vec<CredentialBinding>,
        files: LocalFiles,
    ) -> Result<Self> {
        scope.validate()?;

        if files.hosts_bytes() != catalog_hosts {
            return Err(Error::PlanStale);
        }
        let disk = files.disk()?;
        let store = files.unlocked_store();
        let mut entries = BTreeMap::new();
        let mut claimed = BTreeSet::new();
        let mut purposes = BTreeSet::new();
        for binding in bindings {
            binding.validate()?;
            if !purposes.insert((binding.owner, binding.purpose.clone())) {
                return Err(Error::InvalidRequest);
            }
            let material = if binding.available_in_scope(scope) {
                if binding
                    .slots
                    .iter()
                    .any(|slot| !claimed.insert(slot.clone()))
                {
                    return Err(Error::InvalidRequest);
                }
                match read_binding(&binding, &disk, &store) {
                    Reading::Value(_) => LocalMaterial::Available(SecretHandle::new()),
                    Reading::Cleared => LocalMaterial::Cleared,
                    Reading::Missing => LocalMaterial::Missing,
                    Reading::Locked => LocalMaterial::Locked,
                    Reading::Unreadable => LocalMaterial::Unreadable,
                }
            } else {
                LocalMaterial::LocalOnly
            };
            if entries
                .insert(binding.object, Observed { binding, material })
                .is_some()
            {
                return Err(Error::InvalidRequest);
            }
        }
        Ok(Self {
            config_space,
            operation,
            includes_credentials: scope.0.contains(&ObjectKind::Credential),
            preimage: files.preimage(),
            entries,
        })
    }

    pub(crate) fn material(&self, object: ObjectRef) -> LocalMaterial {
        match self.entries.get(&object).map(|entry| &entry.material) {
            Some(LocalMaterial::Available(handle)) => LocalMaterial::Available(*handle),
            Some(LocalMaterial::Cleared) => LocalMaterial::Cleared,
            Some(LocalMaterial::LocalOnly) => LocalMaterial::LocalOnly,
            Some(LocalMaterial::Locked) => LocalMaterial::Locked,
            Some(LocalMaterial::Unreadable) => LocalMaterial::Unreadable,
            Some(LocalMaterial::Missing) | None => LocalMaterial::Missing,
        }
    }

    /// Under the snapshot locks, bind the local version marker to a value
    /// for one operation. Only the local side table retains the random tags.
    pub(super) fn collect_under_locks(&self) -> Result<BTreeMap<ObjectRef, CapturedSlot>> {
        let files = LocalFiles::read()?;
        if self.preimage != files.preimage() {
            return Err(Error::PlanStale);
        }
        let disk = files.disk()?;
        let store = files.unlocked_store();
        let mut values = BTreeMap::new();
        for (&object, entry) in &self.entries {
            let value = match entry.material {
                LocalMaterial::Available(_) => match read_binding(&entry.binding, &disk, &store) {
                    Reading::Value(value) => Some(value),
                    _ => return Err(Error::PlanStale),
                },
                _ => None,
            };
            let tags = entry
                .binding
                .slots
                .iter()
                .filter_map(|s| match s.reference(&disk) {
                    Ok(Reference::Tagged(value)) => Some(value.to_owned()),
                    _ => None,
                })
                .collect();
            values.insert(object, (tags, value));
        }
        Ok(values)
    }

    #[cfg(test)]
    pub(crate) fn export(&self, object: ObjectRef, handle: SecretHandle) -> Result<SecretMaterial> {
        if matches!(
            self.operation,
            Operation::ReceiveOnly | Operation::RestoreMerge | Operation::RestoreReplaceScope
        ) {
            return Err(Error::InvalidRequest);
        }
        let entry = self.entries.get(&object).ok_or(Error::InvalidRequest)?;
        if !matches!(entry.material, LocalMaterial::Available(expected) if expected == handle) {
            return Err(Error::InvalidRequest);
        }
        self.with_current(|files| {
            let mut value =
                match read_binding(&entry.binding, &files.disk()?, &files.unlocked_store()) {
                    Reading::Value(value) => value,
                    Reading::Locked => return Err(Error::Locked),
                    _ => return Err(Error::NeedsCredentials),
                };
            Ok(SecretMaterial {
                object,
                value: std::mem::take(&mut *value),
            })
        })
    }

    /// Compare only after the caller has resolved canonical identity. A peer
    /// using different object IDs must first be projected through the
    /// authorized association, including the material row's ObjectRef.
    #[cfg(test)]
    pub(crate) fn compare(
        &self,
        incoming: &Revision,
        material: Option<&SecretMaterial>,
    ) -> Result<CredentialComparison> {
        use CredentialComparison as Comparison;
        let entry = self
            .entries
            .get(&incoming.object)
            .ok_or(Error::InvalidRequest)?;
        let state = entry.binding.incoming_state(incoming, material)?;
        self.with_current(|files| {
            if matches!(entry.material, LocalMaterial::LocalOnly)
                || state == MaterialState::LocalOnly
            {
                return Ok(Comparison::LocalOnly);
            }
            let local = read_binding(&entry.binding, &files.disk()?, &files.unlocked_store());
            Ok(match (local, state, material) {
                (Reading::Locked, _, _) => Comparison::Locked,
                (Reading::Unreadable, _, _) => Comparison::Unreadable,
                (_, MaterialState::Missing, _) | (Reading::Missing, _, _) => Comparison::Missing,
                (Reading::Cleared, MaterialState::Cleared, _) => Comparison::Equal,
                (_, MaterialState::Cleared, _) | (Reading::Cleared, _, _) => Comparison::Cleared,
                (Reading::Value(value), MaterialState::Present, Some(remote)) => {
                    if same_value(&value, &remote.value) {
                        Comparison::Equal
                    } else {
                        Comparison::Different
                    }
                }
                _ => return Err(Error::InvalidPackage),
            })
        })
    }

    #[cfg(test)]
    fn with_current<T>(&self, f: impl FnOnce(LocalFiles) -> Result<T>) -> Result<T> {
        with_local_files(|files| {
            if files.preimage() != self.preimage {
                return Err(Error::PlanStale);
            }
            f(files)
        })
    }
}

fn same_value(left: &str, right: &str) -> bool {
    bool::from(left.as_bytes().ct_eq(right.as_bytes()))
}

fn read_binding(
    binding: &CredentialBinding,
    disk: &DiskConfig,
    store: &Result<Option<PortableSecretStore>>,
) -> Reading {
    if binding.validate_attachments(&disk.config).is_err() {
        return Reading::Unreadable;
    }
    let mut first: Option<Zeroizing<String>> = None;
    let mut cleared = false;
    for slot in &binding.slots {
        match read_slot(slot, disk, store, binding.explicitly_cleared) {
            Reading::Value(value) => {
                if first
                    .as_ref()
                    .is_some_and(|saved| !same_value(saved, &value))
                {
                    return Reading::Unreadable;
                }
                first.get_or_insert(value);
            }
            Reading::Cleared => cleared = true,
            Reading::Missing => {}
            unavailable => return unavailable,
        }
    }
    if let Some(value) = first {
        Reading::Value(value)
    } else if cleared {
        Reading::Cleared
    } else {
        Reading::Missing
    }
}

fn read_slot(
    slot: &Slot,
    disk: &DiskConfig,
    store: &Result<Option<PortableSecretStore>>,
    explicitly_cleared: bool,
) -> Reading {
    let Ok(reference) = slot.reference(disk) else {
        return Reading::Unreadable;
    };
    let store = match store {
        Ok(store) => store.as_ref(),
        Err(Error::Locked) => return Reading::Locked,
        Err(_) => return Reading::Unreadable,
    };
    let generation = disk.config.secrets_generation;
    if generation > store.map_or(0, PortableSecretStore::generation) {
        return Reading::Unreadable;
    }
    match (reference, store) {
        (Reference::Tagged(reference), Some(store)) => store
            .read(slot, reference, generation)
            .map_or(Reading::Unreadable, Reading::Value),
        (Reference::Tagged(_), None) => Reading::Unreadable,
        (_, Some(store)) if store.contains(slot) => Reading::Unreadable,
        (Reference::Missing, _) if explicitly_cleared => Reading::Cleared,
        (Reference::Cleared, _) => Reading::Cleared,
        (Reference::Missing, _) => Reading::Missing,
    }
}

/// New associations may fill a missing slot. A confirmed merge/decision is
/// required to replace a different value or propagate an explicit clear.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum CredentialWrite {
    Fill,
    Replace,
    Clear,
}

pub(crate) struct CredentialEdit<'a> {
    pub(crate) revision: &'a Revision,
    pub(crate) material: Option<&'a SecretMaterial>,
    pub(crate) write: CredentialWrite,
}

pub(crate) struct StagedCredentials {
    config_space: ConfigSpaceId,
    preimage: Preimage,
    pub(crate) generation: u64,
    pub(crate) hosts: Vec<u8>,
    pub(crate) ciphertext: Option<Vec<u8>>,
}

impl StagedCredentials {
    /// WDV-12 calls this immediately before recording a transaction, while
    /// holding the hosts and credential locks in the established order.
    pub(crate) fn validate_preimage_under_locks(&self, space: ConfigSpaceId) -> Result<()> {
        let files = LocalFiles::read()?;
        if self.config_space != space || files.preimage() != self.preimage {
            return Err(Error::PlanStale);
        }
        let disk = parse_disk_config(&self.hosts).map_err(|_| Error::LocalRecoveryRequired)?;
        let hosts: Value =
            serde_json::from_slice(&self.hosts).map_err(|_| Error::LocalRecoveryRequired)?;
        let ciphertext = self
            .ciphertext
            .as_deref()
            .or(files.secrets.as_deref())
            .ok_or(Error::NeedsCredentials)?;
        let store = PortableSecretStore::open(ciphertext)?;
        if store.generation() != self.generation
            || disk.config.secrets_generation != self.generation
        {
            return Err(Error::LocalRecoveryRequired);
        }
        validate_pair(&hosts, &disk, &store)
    }
}

impl CredentialSnapshot {
    /// Prepare both sides of the new pair in memory. `projected_hosts` comes
    /// from the local catalog/transaction planner, already carrying unchanged
    /// target references. No app configuration file is written here.
    #[cfg(test)]
    pub(crate) fn stage(
        &self,
        space: ConfigSpaceId,
        projected_hosts: &[u8],
        edits: &[CredentialEdit<'_>],
    ) -> Result<StagedCredentials> {
        self.with_current(|files| {
            Self::stage_locked(
                self,
                space,
                projected_hosts,
                edits,
                files,
                &Default::default(),
                &[],
            )
        })
    }

    /// The transaction already owns both the hosts and credential locks.
    pub(crate) fn stage_under_locks(
        &self,
        space: ConfigSpaceId,
        projected_hosts: &[u8],
        edits: &[CredentialEdit<'_>],
        operations: &super::merge::LocalOperations,
        retired_proxies: &[&str],
    ) -> Result<StagedCredentials> {
        Self::stage_locked(
            self,
            space,
            projected_hosts,
            edits,
            LocalFiles::read()?,
            operations,
            retired_proxies,
        )
    }

    fn stage_locked(
        &self,
        space: ConfigSpaceId,
        projected_hosts: &[u8],
        edits: &[CredentialEdit<'_>],
        files: LocalFiles,
        operations: &super::merge::LocalOperations,
        retired_proxies: &[&str],
    ) -> Result<StagedCredentials> {
        if matches!(
            self.operation,
            Operation::UploadOnly | Operation::CreateBackup | Operation::ReplaceRemote
        ) {
            return Err(Error::InvalidRequest);
        }
        if space != self.config_space {
            return Err(Error::PlanStale);
        }
        if files.preimage() != self.preimage {
            return Err(Error::PlanStale);
        }
        let before = files.disk()?;
        let mut prior: Value = serde_json::from_slice(files.hosts_bytes().unwrap_or(b"{}"))
            .map_err(|_| Error::LocalRecoveryRequired)?;
        let projected = parse_disk_config(projected_hosts).map_err(|_| Error::InvalidRequest)?;
        let mut hosts: Value =
            serde_json::from_slice(projected_hosts).map_err(|_| Error::InvalidRequest)?;
        let mut store = files.unlocked_store()?.ok_or(Error::NeedsCredentials)?;
        if before.config.secrets_generation > store.generation() {
            return Err(Error::NeedsCredentials);
        }
        for name in retired_proxies {
            remove_proxy_password(&before, &mut store, name, self.includes_credentials)?;
        }
        let before = retire_slots(
            &mut prior,
            before,
            &mut store,
            operations,
            self.includes_credentials,
        )?;
        // Only the plan's verified local-to-canonical association can
        // replace a disk mark. Ordinary owner, route and reference checks
        // below still compare the two disk configurations.
        for (from, to) in operations
            .associations
            .iter()
            .filter(|(from, _)| from.kind == ObjectKind::Connection)
        {
            let prior_row = prior["hosts"]
                .as_array_mut()
                .and_then(|rows| {
                    rows.iter_mut()
                        .find(|r| r[MARK_FIELD]["connection_id"] == from.id.as_uuid().to_string())
                })
                .ok_or(Error::NeedsCredentials)?;
            let target = hosts["hosts"]
                .as_array()
                .and_then(|rows| {
                    rows.iter()
                        .find(|r| r[MARK_FIELD]["connection_id"] == to.id.as_uuid().to_string())
                })
                .ok_or(Error::NeedsCredentials)?;
            if prior_row[MARK_FIELD]["namespace"] != target[MARK_FIELD]["namespace"]
                || prior_row["user"] != target["user"]
                || prior_row["host"] != target["host"]
                || prior_row["port"].as_u64().unwrap_or(22) != target["port"].as_u64().unwrap_or(22)
            {
                return Err(Error::NeedsCredentials);
            }
            prior_row[MARK_FIELD] = target[MARK_FIELD].clone();
        }
        let before = if stage_host_renames(&before, &projected, &mut prior, &mut hosts, &mut store)?
        {
            let premapped = serde_json::to_vec(&prior).map_err(|_| Error::InvalidRequest)?;
            parse_disk_config(&premapped).map_err(|_| Error::NeedsCredentials)?
        } else {
            before
        };
        let mut changed_objects = BTreeSet::new();
        let mut edited_slots = BTreeSet::new();
        for edit in edits {
            if !changed_objects.insert(edit.revision.object) {
                return Err(Error::InvalidRequest);
            }
            let entry = self
                .entries
                .get(&edit.revision.object)
                .ok_or(Error::InvalidRequest)?;
            if matches!(entry.material, LocalMaterial::LocalOnly) {
                return Err(Error::InvalidRequest);
            }
            let state = entry.binding.incoming_state(edit.revision, edit.material)?;
            let desired = match (state, edit.write, edit.material) {
                (MaterialState::Missing | MaterialState::LocalOnly, _, _) => continue,
                (
                    MaterialState::Present,
                    CredentialWrite::Fill | CredentialWrite::Replace,
                    Some(material),
                ) => Some(material.value.as_str()),
                (MaterialState::Cleared, CredentialWrite::Clear, None) => None,
                _ => return Err(Error::InvalidRequest),
            };
            entry.binding.validate_attachments(&before.config)?;
            entry.binding.validate_attachments(&projected.config)?;
            for slot in &entry.binding.slots {
                if !same_lifecycle(slot, &prior, &hosts) {
                    return Err(Error::NeedsCredentials);
                }
                stage_slot(
                    slot,
                    (&before, &projected),
                    &prior,
                    &mut hosts,
                    &mut store,
                    edit.write,
                    desired,
                )?;
                edited_slots.insert(slot.clone());
            }
        }
        validate_unedited(&prior, &before, &hosts, &projected, &edited_slots)?;
        let current_generation = store.generation();
        hosts["secrets_generation"] = current_generation.into();
        let staged_hosts = serde_json::to_vec_pretty(&hosts).map_err(|_| Error::InvalidRequest)?;
        let staged_disk = parse_disk_config(&staged_hosts).map_err(|_| Error::InvalidRequest)?;
        validate_pair(&hosts, &staged_disk, &store)?;

        let sealed = store.finish()?;
        let (generation, ciphertext) = match sealed {
            Some((generation, ciphertext)) => (generation, Some(ciphertext)),
            None => (current_generation, None),
        };
        hosts["secrets_generation"] = generation.into();
        Ok(StagedCredentials {
            config_space: space,
            preimage: files.preimage(),
            generation,
            hosts: serde_json::to_vec_pretty(&hosts).map_err(|_| Error::InvalidRequest)?,
            ciphertext,
        })
    }
}

fn remove_proxy_password(
    before: &DiskConfig,
    store: &mut PortableSecretStore,
    name: &str,
    includes_credentials: bool,
) -> Result<()> {
    let slot = Slot::Proxy(name.into());
    if let Reference::Tagged(reference) = slot.reference(before)? {
        if !includes_credentials {
            return Err(Error::NeedsCredentials);
        }
        store.read(&slot, reference, before.config.secrets_generation)?;
        store.remove(&slot);
    }
    Ok(())
}

/// Stage the credential cleanup for a local business deletion. The caller
/// owns both locks and stages the same proxy's removal from the host file.
pub(super) fn stage_proxy_password_removal(
    root: &Path,
    writes: &mut super::transaction::WriteSet,
    hosts: &[u8],
    output: &mut Value,
    name: &str,
) -> Result<()> {
    let disk = parse_disk_config(hosts).map_err(|_| Error::LocalRecoveryRequired)?;
    if matches!(
        Slot::Proxy(name.into()).reference(&disk)?,
        Reference::Missing
    ) {
        return Ok(());
    }
    let bytes = fs::read(root.join(secrets::SECRETS_FILE)).map_err(|_| Error::NeedsCredentials)?;
    let mut store = PortableSecretStore::open(&bytes)?;
    remove_proxy_password(&disk, &mut store, name, true)?;
    if let Some((generation, bytes)) = store.finish()? {
        output["secrets_generation"] = generation.into();
        writes.replace(secrets::SECRETS_FILE, bytes)?;
    }
    Ok(())
}

/// Unlink only the locally verified slots of explicitly retired owners.
/// A later connection can reuse an alias without inheriting a vault entry.
/// The vault edits and the host projection share the undoable transaction.
fn retire_slots(
    prior: &mut Value,
    before: DiskConfig,
    store: &mut PortableSecretStore,
    operations: &super::merge::LocalOperations,
    includes_credentials: bool,
) -> Result<DiskConfig> {
    let deleted: BTreeSet<_> = operations
        .upsert_objects
        .iter()
        .filter(|r| {
            r.object.kind == ObjectKind::Connection
                && matches!(r.state, RevisionState::Tombstone { .. })
        })
        .map(|r| r.object.id.as_uuid())
        .collect();
    if deleted.is_empty() {
        return Ok(before);
    }
    let marks = marked_hosts(prior);
    let mut retired = BTreeSet::new();
    for id in deleted {
        let Some(Some((alias, _))) = marks.get(&id) else {
            continue;
        };
        let name = (*alias).to_owned();
        for slot in [
            Slot::Login(name.clone()),
            Slot::Su(name.clone()),
            Slot::Passphrase(name.clone()),
        ] {
            if let Reference::Tagged(reference) = slot.reference(&before)? {
                if !includes_credentials {
                    return Err(Error::NeedsCredentials);
                }
                store.read(&slot, reference, before.config.secrets_generation)?;
                store.remove(&slot);
            }
        }
        retired.insert(name);
    }
    if retired.is_empty() {
        return Ok(before);
    }
    prior["hosts"]
        .as_array_mut()
        .ok_or(Error::InvalidPackage)?
        .retain(|r| {
            !r["name"]
                .as_str()
                .is_some_and(|name| retired.contains(name))
        });
    parse_disk_config(&serde_json::to_vec(prior).map_err(|_| Error::InvalidRequest)?)
        .map_err(|_| Error::NeedsCredentials)
}

/// Index connection IDs even for malformed marks. A duplicate or malformed
/// claim cannot authorize moving a slot. Only a full, unchanged mark can.
fn marked_hosts(hosts: &Value) -> BTreeMap<uuid::Uuid, Option<(&str, DiskMark)>> {
    let mut result = BTreeMap::new();
    for row in hosts["hosts"].as_array().into_iter().flatten() {
        let encoded = &row[MARK_FIELD];
        let Some(id) = encoded["connection_id"]
            .as_str()
            .and_then(|id| uuid::Uuid::parse_str(id).ok())
            .filter(|id| !id.is_nil())
        else {
            continue;
        };
        let mark = row["name"].as_str().and_then(|alias| {
            for field in ["namespace", "epoch"] {
                let id = uuid::Uuid::parse_str(encoded[field].as_str()?).ok()?;
                if id.is_nil() {
                    return None;
                }
            }
            Some((alias, serde_json::from_value(encoded.clone()).ok()?))
        });
        result
            .entry(id)
            .and_modify(|entry| *entry = None)
            .or_insert(mark);
    }
    result
}

/// The projection has already validated the retained lifecycle against its
/// bound route. Move only its carried local references, then use the remapped
/// preimage for the ordinary owner and edit checks (including jump aliases).
fn stage_host_renames(
    before: &DiskConfig,
    projected: &DiskConfig,
    prior: &mut Value,
    hosts: &mut Value,
    store: &mut PortableSecretStore,
) -> Result<bool> {
    let old = marked_hosts(prior);
    let current = marked_hosts(hosts);
    let renames: BTreeMap<_, _> = current
        .iter()
        .filter_map(|(id, current)| {
            let (from, was) = old.get(id)?.as_ref()?;
            let (to, now) = current.as_ref()?;
            (from != to && was == now).then(|| ((*from).to_owned(), (*to).to_owned()))
        })
        .collect();
    for (from, to) in &renames {
        // Occupied destinations, alias swaps and alias reuse in the same
        // projection need a separate plan. Never coalesce account slots.
        if unique_host(&before.config, to)?.is_some()
            || unique_host(&projected.config, from)?.is_some()
        {
            return Err(Error::NeedsCredentials);
        }
        let old_host = unique_host(&before.config, from)?.ok_or(Error::NeedsCredentials)?;
        let new_host = unique_host(&projected.config, to)?.ok_or(Error::NeedsCredentials)?;
        let slots: [fn(String) -> Slot; 3] = [Slot::Login, Slot::Su, Slot::Passphrase];
        for slot in slots {
            let source = slot(from.clone());
            let target = slot(to.clone());
            let field = source.field();
            let old_value = source.row(prior).ok_or(Error::NeedsCredentials)?[field].clone();
            let row = target.row_mut(hosts).ok_or(Error::NeedsCredentials)?;
            if row[field] != old_value || store.contains(&target) {
                return Err(Error::NeedsCredentials);
            }
            match source.reference(before)? {
                Reference::Tagged(reference) => {
                    if matches!(source, Slot::Passphrase(_))
                        && old_host.key_path != new_host.key_path
                    {
                        return Err(Error::NeedsCredentials);
                    }
                    let value = store.read(&source, reference, before.config.secrets_generation)?;
                    let sealed = store.seal(&target, &value)?;
                    row[field] = if matches!(source, Slot::Su(_)) {
                        DiskConfig::portable_su_record(new_host, Some(sealed))
                            .map_err(|_| Error::NeedsCredentials)?
                    } else {
                        sealed.into()
                    };
                    source.row_mut(prior).ok_or(Error::NeedsCredentials)?[field] =
                        row[field].clone();
                    store.remove(&source);
                }
                Reference::Cleared | Reference::Missing if !store.contains(&source) => {}
                Reference::Cleared | Reference::Missing => return Err(Error::NeedsCredentials),
            }
        }
        Slot::Login(from.clone())
            .row_mut(prior)
            .ok_or(Error::NeedsCredentials)?["name"] = to.clone().into();
    }
    for row in prior["hosts"].as_array_mut().into_iter().flatten() {
        if let Some(alias) = row["jump_host"]
            .as_str()
            .and_then(|alias| renames.get(alias.trim()))
        {
            row["jump_host"] = alias.clone().into();
        }
    }
    Ok(!renames.is_empty())
}

fn stage_slot(
    slot: &Slot,
    (before, projected): (&DiskConfig, &DiskConfig),
    prior: &Value,
    hosts: &mut Value,
    store: &mut PortableSecretStore,
    write: CredentialWrite,
    desired: Option<&str>,
) -> Result<()> {
    let field = slot.field();
    let row = slot.row_mut(hosts).ok_or(Error::NeedsCredentials)?;
    if !same_owner(slot, &before.config, &projected.config)? {
        return Err(Error::NeedsCredentials);
    }
    let old = slot.reference(before)?;
    let previous_generation = before.config.secrets_generation;
    let reference = match (old, desired) {
        (Reference::Tagged(reference), Some(password)) => {
            let current = store.read(slot, reference, previous_generation)?;
            if same_value(&current, password) {
                if matches!(slot, Slot::Su(_)) {
                    row[field] = slot
                        .row(prior)
                        .and_then(|row| row.get(field))
                        .ok_or(Error::NeedsCredentials)?
                        .clone();
                    return Ok(());
                }
                Some(reference.to_owned())
            } else if write == CredentialWrite::Replace {
                Some(store.seal(slot, password)?)
            } else {
                return Err(Error::NeedsCredentials);
            }
        }
        (Reference::Tagged(reference), None) => {
            store.read(slot, reference, previous_generation)?;
            store.remove(slot);
            None
        }
        (_, _) if store.contains(slot) => return Err(Error::NeedsCredentials),
        (Reference::Cleared, Some(_)) if write == CredentialWrite::Fill => {
            return Err(Error::NeedsCredentials);
        }
        (Reference::Cleared, None) => {
            row[field] = slot
                .row(prior)
                .and_then(|row| row.get(field))
                .ok_or(Error::NeedsCredentials)?
                .clone();
            return Ok(());
        }
        (_, Some(password)) => Some(store.seal(slot, password)?),
        (_, None) => None,
    };
    if let Slot::Su(alias) = slot {
        let host = unique_host(&projected.config, alias)?.ok_or(Error::NeedsCredentials)?;
        row[field] =
            DiskConfig::portable_su_record(host, reference).map_err(|_| Error::NeedsCredentials)?;
    } else {
        row[field] = reference.into();
    }
    Ok(())
}

/// Reject forwarding a credential to a different endpoint/lifecycle through
/// a changed projected configuration. New slots rely on the trusted mapping.
fn same_owner(slot: &Slot, before: &AppConfig, projected: &AppConfig) -> Result<bool> {
    let alias = slot.local_id();
    match slot {
        Slot::Proxy(_) => {
            let Some(old) = unique_proxy(before, alias)? else {
                return Ok(true);
            };
            let current = unique_proxy(projected, alias)?.ok_or(Error::NeedsCredentials)?;
            Ok((old.protocol, &old.host, old.port, &old.username)
                == (
                    current.protocol,
                    &current.host,
                    current.port,
                    &current.username,
                ))
        }
        _ => {
            if unique_host(before, alias)?.is_none() {
                return Ok(true);
            }
            let route = |config: &AppConfig| {
                let route = route_from_lookup(
                    alias,
                    |host| unique_host(config, host).ok().flatten(),
                    |proxy| unique_proxy(config, proxy).ok().flatten(),
                )
                .map_err(|_| Error::NeedsCredentials)?;
                let profiles = route
                    .profiles
                    .into_iter()
                    .map(|host| {
                        let account = host
                            .user
                            .as_deref()
                            .map(str::trim)
                            .filter(|user| !user.is_empty())
                            .map(str::to_owned)
                            .unwrap_or_else(|| {
                                crate::embedded_ssh::resolved_username(&HostProfile::default())
                            });
                        (
                            host.name,
                            host.host.trim().to_owned(),
                            account,
                            host.port.unwrap_or(22),
                            host.proxy_id,
                        )
                    })
                    .collect::<Vec<_>>();
                let proxies = route
                    .proxies
                    .into_iter()
                    .map(
                        |RouteProxy {
                             id,
                             protocol,
                             host,
                             port,
                             username,
                             ..
                         }| { (id, protocol, host, port, username) },
                    )
                    .collect::<Vec<_>>();
                Ok((profiles, proxies))
            };
            Ok(route(before)? == route(projected)?)
        }
    }
}

fn slots(disk: &DiskConfig) -> impl Iterator<Item = Slot> + '_ {
    disk.config
        .hosts
        .iter()
        .flat_map(|host| {
            [
                Slot::Login(host.name.clone()),
                Slot::Su(host.name.clone()),
                Slot::Passphrase(host.name.clone()),
            ]
        })
        .chain(
            disk.config
                .proxies
                .iter()
                .map(|proxy| Slot::Proxy(proxy.id.clone())),
        )
}

fn same_lifecycle(slot: &Slot, prior: &Value, staged: &Value) -> bool {
    slot.row(prior)
        .and_then(|row| row.get(MARK_FIELD))
        .is_none_or(|mark| slot.row(staged).and_then(|row| row.get(MARK_FIELD)) == Some(mark))
}

fn validate_unedited(
    prior: &Value,
    before: &DiskConfig,
    staged: &Value,
    projected: &DiskConfig,
    edited: &BTreeSet<Slot>,
) -> Result<()> {
    for slot in slots(projected).filter(|slot| !edited.contains(slot)) {
        let previous_value = slot
            .row(prior)
            .and_then(|row| row.get(slot.field()))
            .filter(|value| !value.is_null());
        let next_value = slot
            .row(staged)
            .and_then(|row| row.get(slot.field()))
            .filter(|value| !value.is_null());
        if previous_value != next_value
            || next_value.is_some()
                && (!same_lifecycle(&slot, prior, staged)
                    || !same_owner(&slot, &before.config, &projected.config)?)
        {
            return Err(Error::NeedsCredentials);
        }
        if let Slot::Passphrase(alias) = &slot {
            if next_value.is_some()
                && unique_host(&before.config, alias)?.and_then(|row| row.key_path.as_ref())
                    != unique_host(&projected.config, alias)?.and_then(|row| row.key_path.as_ref())
            {
                return Err(Error::NeedsCredentials);
            }
        }
    }
    Ok(())
}

/// Apply the local pairing rules to the staged store, since its new tags
/// cannot be checked against the live file. The legacy restore guard stays on
/// the existing entry points and will see the valid pair once it is published.
fn validate_pair(hosts: &Value, disk: &DiskConfig, store: &PortableSecretStore) -> Result<()> {
    let generation = disk.config.secrets_generation;
    if generation > store.generation() {
        return Err(Error::NeedsCredentials);
    }
    for slot in slots(disk) {
        match slot.reference(disk) {
            Ok(Reference::Tagged(reference)) => {
                store.read(&slot, reference, generation)?;
            }
            Err(_) if matches!(&slot, Slot::Su(_)) => return Err(Error::NeedsCredentials),
            _ => {}
        }
    }
    for (collection, fields) in [
        ("hosts", &["password", "passphrase"][..]),
        ("proxies", &["password"][..]),
    ] {
        for row in hosts[collection].as_array().into_iter().flatten() {
            for field in fields {
                let Some(value) = row.get(field).filter(|value| !value.is_null()) else {
                    continue;
                };
                if !value.as_str().is_some_and(|value| {
                    value.is_empty()
                        || matches!(
                            secrets::parse_secret_ref(value),
                            Some(SecretRef::Tagged(_) | SecretRef::Bare | SecretRef::Keyring)
                        )
                }) {
                    return Err(Error::NeedsCredentials);
                }
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        config_pair::{verify_hosts_restore, RestoreVerdict},
        privilege_contract::SaveTargetV1,
        store::{host_privilege::HostCredentialBinding, TestConfigDir},
        webdav_v2::contract::{ObjectId, RevisionId},
    };
    use serde_json::json;

    const LOGIN: &str = "synthetic-wdv-login";
    const SU: &str = "synthetic-wdv-su";
    const PROXY: &str = "synthetic-wdv-proxy";
    const KEY: &str = "synthetic-wdv-key";

    struct Fixture(TestConfigDir);

    impl Fixture {
        fn new(label: &str) -> Self {
            let fixture = Self(TestConfigDir::new(label));
            secrets::set_up_bound_password_test_store();
            fixture
        }

        fn key_path(&self) -> PathBuf {
            self.0.join("keys").join("synthetic-key")
        }

        fn hosted(&self, alias: &str) -> Value {
            json!({
                "hosts": [{
                    "name": alias, "host": "synthetic.invalid", "user": "operator",
                    "key_path": self.key_path(), "proxy_id": "local-proxy"
                }, {
                    "name": "borrower", "host": "borrower.invalid", "user": "operator",
                    "key_path": self.key_path()
                }],
                "proxies": [{
                    "id": "local-proxy", "name": "Local proxy", "protocol": "socks5",
                    "host": "proxy.invalid", "port": 1080, "username": "synthetic-proxy-user"
                }]
            })
        }

        fn seeded(&self, alias: &str, login: &str) -> Value {
            let mut hosts = self.hosted(alias);
            let account = secrets::host_account(alias);
            secrets::store_secret(&account, login).unwrap();
            hosts["hosts"][0]["password"] = json!(secrets::tagged_secret_ref(
                &secrets::entry_tag(&account).unwrap()
            ));
            let proxy_account = secrets::proxy_account("local-proxy");
            secrets::store_secret(&proxy_account, PROXY).unwrap();
            hosts["proxies"][0]["password"] = json!(secrets::tagged_secret_ref(
                &secrets::entry_tag(&proxy_account).unwrap()
            ));
            for (index, borrower) in [alias, "borrower"].into_iter().enumerate() {
                let account = secrets::host_passphrase_account(borrower);
                secrets::store_secret(&account, KEY).unwrap();
                hosts["hosts"][index]["passphrase"] = json!(secrets::tagged_secret_ref(
                    &secrets::entry_tag(&account).unwrap()
                ));
            }
            let profile: HostProfile = serde_json::from_value(hosts["hosts"][0].clone()).unwrap();
            let mut writer = secrets::HostSuStore::open(false).unwrap();
            let reference = writer.replace(alias, SU).unwrap();
            let staged = writer.prepare().unwrap();
            staged.publish().unwrap();
            hosts["hosts"][0]["su_password"] =
                DiskConfig::portable_su_record(&profile, Some(reference)).unwrap();
            hosts["secrets_generation"] = staged.generation.into();
            hosts
        }

        fn config(&self, hosts: &Value) -> Vec<u8> {
            let bytes = serde_json::to_vec(hosts).unwrap();
            fs::write(self.0.join("hosts.json"), &bytes).unwrap();
            bytes
        }

        fn secrets(&self) -> Vec<u8> {
            fs::read(self.0.join(secrets::SECRETS_FILE)).unwrap()
        }

        // Test the prepared pair through the legacy readers. Production
        // publication is the WDV-12 transaction, never this fixture.
        fn install_fixture(&self, pair: &StagedCredentials, space: ConfigSpaceId) {
            {
                let _hosts = store::lock_config_file(".hosts.lock").unwrap();
                let _secrets = store::lock_config_file(".secrets.lock").unwrap();
                pair.validate_preimage_under_locks(space).unwrap();
            }
            if let Some(bytes) = &pair.ciphertext {
                fs::write(self.0.join(secrets::SECRETS_FILE), bytes).unwrap();
            }
            fs::write(self.0.join("hosts.json"), &pair.hosts).unwrap();
            assert_eq!(verify_hosts_restore(&pair.hosts), RestoreVerdict::Allowed);
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            secrets::clear_bound_password_test_store();
        }
    }

    struct Objects {
        connection: ObjectRef,
        proxy: ObjectRef,
        key: ObjectRef,
        login: ObjectRef,
        su: ObjectRef,
        proxy_password: ObjectRef,
        passphrase: ObjectRef,
    }

    impl Objects {
        fn new() -> Self {
            fn object(kind: ObjectKind) -> ObjectRef {
                ObjectRef {
                    kind,
                    id: ObjectId::new(),
                }
            }
            Self {
                connection: object(ObjectKind::Connection),
                proxy: object(ObjectKind::Proxy),
                key: object(ObjectKind::ManagedKey),
                login: object(ObjectKind::Credential),
                su: object(ObjectKind::Credential),
                proxy_password: object(ObjectKind::Credential),
                passphrase: object(ObjectKind::Credential),
            }
        }

        fn bindings(&self, fixture: &Fixture, alias: &str) -> Vec<CredentialBinding> {
            vec![
                CredentialBinding::login(self.login, self.connection, alias.into()),
                CredentialBinding::su(self.su, self.connection, "root".into(), alias.into()),
                CredentialBinding::proxy(self.proxy_password, self.proxy, "local-proxy".into()),
                CredentialBinding::passphrase(
                    self.passphrase,
                    self.key,
                    fixture.key_path(),
                    vec![alias.into(), "borrower".into()],
                ),
            ]
        }
    }

    fn revision(binding: &CredentialBinding, state: MaterialState) -> Revision {
        Revision {
            object: binding.object,
            revision: RevisionId::new(),
            parent_revisions: vec![],
            updated_at: chrono::Utc::now(),
            state: RevisionState::Live {
                payload: ObjectPayload::Credential {
                    purpose: binding.purpose.clone(),
                    owner: binding.owner,
                    material_state: state,
                },
                references: vec![],
            },
        }
    }

    fn handle(snapshot: &CredentialSnapshot, object: ObjectRef) -> SecretHandle {
        let LocalMaterial::Available(handle) = snapshot.material(object) else {
            panic!("fixture's vetted material was not available");
        };
        handle
    }

    fn capture(
        fixture: &Fixture,
        objects: &Objects,
        alias: &str,
        hosts: &[u8],
    ) -> (ConfigSpaceId, CredentialSnapshot) {
        let space = ConfigSpaceId::new();
        let snapshot = CredentialSnapshot::capture(
            space,
            Operation::Sync,
            &Scope::default(),
            Some(hosts),
            objects.bindings(fixture, alias),
        )
        .unwrap();
        (space, snapshot)
    }

    #[test]
    fn independent_stores_reuse_equal_login_and_reseal_all_other_purposes() {
        let objects = Objects::new();
        let (source_manifest, materials, old_handle) = {
            let source = Fixture::new("wdv-credentials-source");
            let hosts = source.config(&source.seeded("source-alias", LOGIN));
            let (_, snapshot) = capture(&source, &objects, "source-alias", &hosts);
            let bindings = objects.bindings(&source, "source-alias");
            let revisions = bindings
                .iter()
                .map(|binding| revision(binding, MaterialState::Present))
                .collect::<Vec<_>>();
            let materials = revisions
                .iter()
                .map(|row| {
                    snapshot
                        .export(row.object, handle(&snapshot, row.object))
                        .unwrap()
                })
                .collect::<Vec<_>>();
            assert!(
                snapshot
                    .export(objects.su, handle(&snapshot, objects.login))
                    .err()
                    == Some(Error::InvalidRequest)
            );
            (revisions, materials, handle(&snapshot, objects.login))
        };

        let target = Fixture::new("wdv-credentials-target");
        let mut body = target.hosted("target-alias");
        let account = secrets::host_account("target-alias");
        secrets::store_secret(&account, LOGIN).unwrap();
        let existing_login = secrets::tagged_secret_ref(&secrets::entry_tag(&account).unwrap());
        body["hosts"][0]["password"] = json!(existing_login);
        let target_only = "synthetic-unrelated-entry";
        secrets::store_secret(target_only, "local-only-fixture-value").unwrap();
        let hosts = target.config(&body);
        let original_ciphertext = target.secrets();
        let original_generation = secrets::store_generation().unwrap();
        let (space, snapshot) = capture(&target, &objects, "target-alias", &hosts);
        assert!(snapshot.export(objects.login, old_handle).err() == Some(Error::InvalidRequest));
        assert_eq!(
            snapshot.compare(&source_manifest[0], Some(&materials[0])),
            Ok(CredentialComparison::Equal)
        );
        assert_eq!(
            snapshot.compare(&source_manifest[1], Some(&materials[1])),
            Ok(CredentialComparison::Missing)
        );
        let edits = source_manifest
            .iter()
            .zip(&materials)
            .map(|(row, material)| CredentialEdit {
                revision: row,
                material: Some(material),
                write: CredentialWrite::Fill,
            })
            .collect::<Vec<_>>();
        let pair = snapshot.stage(space, &hosts, &edits).unwrap();
        let staged_hosts: Value = serde_json::from_slice(&pair.hosts).unwrap();
        assert_eq!(staged_hosts["hosts"][0]["password"], existing_login);
        assert_ne!(
            staged_hosts["hosts"][0]["passphrase"],
            staged_hosts["hosts"][1]["passphrase"]
        );
        assert_eq!(pair.generation, original_generation + 1);
        assert_eq!(target.secrets(), original_ciphertext);
        assert_eq!(fs::read(target.0.join("hosts.json")).unwrap(), hosts);
        for marker in [LOGIN, SU, PROXY, KEY] {
            for data in [&pair.hosts, pair.ciphertext.as_ref().unwrap()] {
                assert!(!data
                    .windows(marker.len())
                    .any(|window| window == marker.as_bytes()));
            }
        }
        target.install_fixture(&pair, space);
        let (cleared_space, installed) = capture(&target, &objects, "target-alias", &pair.hosts);
        for (row, expected) in source_manifest.iter().zip(&materials) {
            assert_eq!(
                installed.compare(row, Some(expected)),
                Ok(CredentialComparison::Equal)
            );
        }
        assert!(secrets::secret_exists(target_only));
        assert!(secrets::get_secret(&secrets::host_su_account("target-alias")).is_none());

        let su_clear = revision(
            &objects.bindings(&target, "target-alias")[1],
            MaterialState::Cleared,
        );
        let pair = installed
            .stage(
                cleared_space,
                &pair.hosts,
                &[CredentialEdit {
                    revision: &su_clear,
                    material: None,
                    write: CredentialWrite::Clear,
                }],
            )
            .unwrap();
        target.install_fixture(&pair, cleared_space);
        let (_, cleared) = capture(&target, &objects, "target-alias", &pair.hosts);
        assert!(matches!(
            cleared.material(objects.su),
            LocalMaterial::Cleared
        ));
        let binding = HostCredentialBinding::capture("target-alias", "operator").unwrap();
        assert!(binding
            .with_password(SaveTargetV1::LoginPassword, |password| password == LOGIN)
            .unwrap());
        assert!(binding
            .with_password(SaveTargetV1::SuPassword, |_| ())
            .is_err());
    }

    #[test]
    fn different_or_missing_values_cannot_replace_an_existing_value_implicitly() {
        let objects = Objects::new();
        let fixture = Fixture::new("wdv-credentials-different");
        let hosts = fixture.config(&fixture.seeded("host", LOGIN));
        let ciphertext = fixture.secrets();
        let bindings = objects.bindings(&fixture, "host");
        let remote = revision(&bindings[0], MaterialState::Present);
        let replacement = SecretMaterial {
            object: objects.login,
            value: "synthetic-different-login".into(),
        };
        let (space, snapshot) = capture(&fixture, &objects, "host", &hosts);
        assert_eq!(
            snapshot.compare(&remote, Some(&replacement)),
            Ok(CredentialComparison::Different)
        );
        assert_eq!(
            snapshot
                .stage(
                    space,
                    &hosts,
                    &[CredentialEdit {
                        revision: &remote,
                        material: Some(&replacement),
                        write: CredentialWrite::Fill,
                    }]
                )
                .err(),
            Some(Error::NeedsCredentials)
        );

        let missing = revision(&bindings[0], MaterialState::Missing);
        let stage = snapshot
            .stage(
                space,
                &hosts,
                &[CredentialEdit {
                    revision: &missing,
                    material: None,
                    write: CredentialWrite::Clear,
                }],
            )
            .unwrap();
        assert!(stage.ciphertext.is_none());
        let pair: Value = serde_json::from_slice(&stage.hosts).unwrap();
        let original: Value = serde_json::from_slice(&hosts).unwrap();
        assert_eq!(
            pair["hosts"][0]["password"],
            original["hosts"][0]["password"]
        );

        let mut projection = original;
        projection["hosts"][0]["user"] = json!("different-account");
        assert_eq!(
            snapshot
                .stage(
                    space,
                    &serde_json::to_vec(&projection).unwrap(),
                    &[CredentialEdit {
                        revision: &remote,
                        material: Some(&replacement),
                        write: CredentialWrite::Replace,
                    }]
                )
                .err(),
            Some(Error::NeedsCredentials)
        );
        assert_eq!(fixture.secrets(), ciphertext);

        let approved = snapshot
            .stage(
                space,
                &hosts,
                &[CredentialEdit {
                    revision: &remote,
                    material: Some(&replacement),
                    write: CredentialWrite::Replace,
                }],
            )
            .unwrap();
        fixture.install_fixture(&approved, space);
        let (_, replaced) = capture(&fixture, &objects, "host", &approved.hosts);
        assert_eq!(
            replaced.compare(&remote, Some(&replacement)),
            Ok(CredentialComparison::Equal)
        );
        assert_eq!(
            snapshot
                .export(objects.login, handle(&snapshot, objects.login))
                .err(),
            Some(Error::PlanStale)
        );
    }

    #[test]
    fn remapping_clears_old_handles_and_the_mismatch_and_lock_states_are_distinct() {
        let objects = Objects::new();
        let fixture = Fixture::new("wdv-credentials-remap");
        let hosts = fixture.config(&fixture.seeded("host", LOGIN));
        let (_, old) = capture(&fixture, &objects, "host", &hosts);
        let mut profile = store::load_config()
            .unwrap()
            .hosts
            .into_iter()
            .find(|row| row.name == "host")
            .unwrap();
        profile.name = "renamed".into();
        crate::core::update_host_core("host", profile).unwrap();
        assert_eq!(
            old.export(objects.login, handle(&old, objects.login)).err(),
            Some(Error::PlanStale)
        );
        let renamed = fs::read(fixture.0.join("hosts.json")).unwrap();
        let (_, fresh) = capture(&fixture, &objects, "renamed", &renamed);
        assert!(
            fresh
                .export(objects.su, handle(&fresh, objects.su))
                .unwrap()
                .value
                == SU
        );
        assert!(
            fresh
                .export(objects.login, handle(&fresh, objects.login))
                .unwrap()
                .value
                == LOGIN
        );

        let mut corrupt: Value = serde_json::from_slice(&renamed).unwrap();
        let row = corrupt["hosts"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|row| row["name"] == "renamed")
            .unwrap();
        row["password"] = row["passphrase"].clone();
        let corrupt = fixture.config(&corrupt);
        let (_, rejected) = capture(&fixture, &objects, "renamed", &corrupt);
        assert!(matches!(
            rejected.material(objects.login),
            LocalMaterial::Unreadable
        ));
        assert!(matches!(
            verify_hosts_restore(&corrupt),
            RestoreVerdict::Refused(_)
        ));

        fixture.config(&serde_json::from_slice(&renamed).unwrap());
        let renamed = fs::read(fixture.0.join("hosts.json")).unwrap();
        let (_, before_lock) = capture(&fixture, &objects, "renamed", &renamed);
        secrets::clear_bound_password_test_store();
        let (_, locked) = capture(&fixture, &objects, "renamed", &renamed);
        assert!(matches!(
            locked.material(objects.login),
            LocalMaterial::Locked
        ));
        assert_eq!(
            before_lock
                .export(objects.login, handle(&before_lock, objects.login))
                .err(),
            Some(Error::Locked)
        );
    }

    fn mark_host(hosts: &mut Value, connection: ObjectRef) {
        hosts["hosts"][0][MARK_FIELD] = json!({
            "namespace": uuid::Uuid::new_v4(),
            "connection_id": connection.id.as_uuid(),
            "epoch": uuid::Uuid::new_v4(),
        });
    }

    #[test]
    fn dataset_alias_move_reseals_all_slots_and_composes_with_a_material_edit() {
        let objects = Objects::new();
        let fixture = Fixture::new("wdv-credential-dataset-move");
        let mut old = fixture.seeded("before", LOGIN);
        mark_host(&mut old, objects.connection);
        old["hosts"][1]["jump_host"] = json!("before");
        let raw = fixture.config(&old);
        // The production caller builds bindings against the destination names.
        let (space, snapshot) = capture(&fixture, &objects, "after", &raw);
        let mut projected = old.clone();
        projected["hosts"][0]["name"] = json!("after");
        projected["hosts"][1]["jump_host"] = json!("after");
        let edit = revision(
            &CredentialBinding::login(objects.login, objects.connection, "after".into()),
            MaterialState::Present,
        );
        let replacement = "synthetic-replacement-after-rename";
        let material = SecretMaterial {
            object: objects.login,
            value: replacement.into(),
        };
        let staged = snapshot
            .stage(
                space,
                &serde_json::to_vec(&projected).unwrap(),
                &[CredentialEdit {
                    revision: &edit,
                    material: Some(&material),
                    write: CredentialWrite::Replace,
                }],
            )
            .unwrap();
        let staged_generation = staged.generation;
        assert_eq!(
            staged_generation,
            old["secrets_generation"].as_u64().unwrap() + 1
        );
        fixture.install_fixture(&staged, space);
        let (_, updated) = capture(&fixture, &objects, "after", &staged.hosts);
        for (object, expected) in [
            (objects.login, replacement),
            (objects.su, SU),
            (objects.passphrase, KEY),
        ] {
            assert!(
                updated
                    .export(object, handle(&updated, object))
                    .unwrap()
                    .value
                    == expected
            );
        }
        let ciphertext = fixture.secrets();
        let stored = PortableSecretStore::open(&ciphertext).unwrap();
        for slot in [
            Slot::Login("before".into()),
            Slot::Su("before".into()),
            Slot::Passphrase("before".into()),
        ] {
            assert!(!stored.contains(&slot));
        }
        assert!(stored.contains(&Slot::Passphrase("borrower".into())));
    }

    #[test]
    fn dataset_alias_move_rejects_changed_account_reference_or_occupied_slot() {
        let objects = Objects::new();
        let fixture = Fixture::new("wdv-credential-dataset-move-rejected");
        let mut old = fixture.seeded("before", LOGIN);
        mark_host(&mut old, objects.connection);
        let raw = fixture.config(&old);
        let (space, snapshot) = capture(&fixture, &objects, "after", &raw);
        let mut projected = old.clone();
        projected["hosts"][0]["name"] = json!("after");
        for (key, value) in [
            ("user", json!("another-account")),
            ("password", projected["hosts"][0]["passphrase"].clone()),
            (MARK_FIELD, Value::Null),
        ] {
            let mut invalid = projected.clone();
            invalid["hosts"][0][key] = value;
            assert_eq!(
                snapshot
                    .stage(space, &serde_json::to_vec(&invalid).unwrap(), &[])
                    .err(),
                Some(Error::NeedsCredentials)
            );
        }
        secrets::store_secret(&secrets::host_account("after"), "synthetic-existing-slot").unwrap();
        let ciphertext = fixture.secrets();
        let (space, snapshot) = capture(&fixture, &objects, "after", &raw);
        assert_eq!(
            snapshot
                .stage(space, &serde_json::to_vec(&projected).unwrap(), &[])
                .err(),
            Some(Error::NeedsCredentials)
        );
        assert!(fixture.secrets() == ciphertext);
        assert!(fs::read(fixture.0.join("hosts.json")).unwrap() == raw);
    }

    #[test]
    fn fresh_target_requires_local_store_and_validates_staged_ciphertext() {
        let objects = Objects::new();
        let fixture = Fixture::new("wdv-credentials-fresh-target");
        let space = ConfigSpaceId::new();
        let hosts = serde_json::to_vec(&fixture.hosted("incoming")).unwrap();
        let snapshot = CredentialSnapshot::capture(
            space,
            Operation::ReceiveOnly,
            &Scope::default(),
            None,
            objects.bindings(&fixture, "incoming"),
        )
        .unwrap();
        let binding = objects.bindings(&fixture, "incoming").remove(0);
        let incoming = revision(&binding, MaterialState::Present);
        let material = SecretMaterial {
            object: objects.login,
            value: LOGIN.into(),
        };
        let edits = [CredentialEdit {
            revision: &incoming,
            material: Some(&material),
            write: CredentialWrite::Fill,
        }];
        let mut pair = snapshot.stage(space, &hosts, &edits).unwrap();
        assert!(!fixture.0.join("hosts.json").exists());
        let mut tampered: Value =
            serde_json::from_slice(pair.ciphertext.as_ref().unwrap()).unwrap();
        tampered["entries"]["host:incoming"]["ciphertext"] = json!("AA==");
        pair.ciphertext = Some(serde_json::to_vec(&tampered).unwrap());
        {
            let _hosts = store::lock_config_file(".hosts.lock").unwrap();
            let _secrets = store::lock_config_file(".secrets.lock").unwrap();
            assert_eq!(
                pair.validate_preimage_under_locks(space),
                Err(Error::NeedsCredentials)
            );
        }
        fs::remove_file(fixture.0.join(secrets::SECRETS_FILE)).unwrap();
        let empty = CredentialSnapshot::capture(
            space,
            Operation::ReceiveOnly,
            &Scope::default(),
            None,
            objects.bindings(&fixture, "incoming"),
        )
        .unwrap();
        assert_eq!(
            empty.stage(space, &hosts, &edits).err(),
            Some(Error::NeedsCredentials)
        );
        assert!(!fixture.0.join(secrets::SECRETS_FILE).exists());
    }

    #[test]
    fn scope_purpose_and_managed_key_borrowers_fail_closed() {
        let objects = Objects::new();
        let fixture = Fixture::new("wdv-credentials-scope");
        let hosts = fixture.config(&fixture.seeded("host", LOGIN));
        let bindings = objects.bindings(&fixture, "host");
        let snapshot = CredentialSnapshot::capture(
            ConfigSpaceId::new(),
            Operation::Sync,
            &Scope(vec![ObjectKind::Connection]),
            Some(&hosts),
            bindings,
        )
        .unwrap();
        assert!(matches!(
            snapshot.material(objects.login),
            LocalMaterial::LocalOnly
        ));
        let (_, available) = capture(&fixture, &objects, "host", &hosts);
        let mut wrong_owner = objects.bindings(&fixture, "host").remove(0);
        wrong_owner.owner.id = ObjectId::new();
        let row = revision(&wrong_owner, MaterialState::Present);
        let material = available
            .export(objects.login, handle(&available, objects.login))
            .unwrap();
        assert_eq!(
            available.compare(&row, Some(&material)),
            Err(Error::InvalidPackage)
        );

        let mut wrong_borrower = objects.bindings(&fixture, "host").pop().unwrap();
        wrong_borrower.slots.pop();
        let snapshot = CredentialSnapshot::capture(
            ConfigSpaceId::new(),
            Operation::Sync,
            &Scope::default(),
            Some(&hosts),
            vec![wrong_borrower],
        )
        .unwrap();
        assert!(matches!(
            snapshot.material(objects.passphrase),
            LocalMaterial::Unreadable
        ));

        let mut divergent: Value = serde_json::from_slice(&hosts).unwrap();
        let account = secrets::host_passphrase_account("borrower");
        secrets::store_secret(&account, "synthetic-inconsistent-passphrase").unwrap();
        divergent["hosts"][1]["passphrase"] = json!(secrets::tagged_secret_ref(
            &secrets::entry_tag(&account).unwrap()
        ));
        let divergent = fixture.config(&divergent);
        let (_, snapshot) = capture(&fixture, &objects, "host", &divergent);
        assert!(matches!(
            snapshot.material(objects.passphrase),
            LocalMaterial::Unreadable
        ));
    }
}
