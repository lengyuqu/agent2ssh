//! Read historical V1 data without changing the archive or either store.
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

use chrono::{DateTime, Utc};
use serde_json::Value;
use zeroize::Zeroizing;

use crate::{
    desktop_sync::{BackupComparison, Snapshot},
    host_context::identity::portable,
    route_binding,
    secrets::{PortableSecretSlot, PortableSecretStore},
    store::host_privilege::{parse_disk_config, DiskConfig},
    webdav_sync::{HistoricalMarker, SYNCABLE_FILES},
};

use super::{
    catalog::{self, CaptureOptions, CatalogCandidate, CatalogState, MaterialProjection},
    contract::*,
    identity::stable_id,
    managed_keys::{KeyMappings, KeySnapshot},
    settings::PreferenceSupport,
};

type Result<T> = std::result::Result<T, ContractError>;
use ContractError as Error;

pub(crate) enum LegacyInput<'a> {
    Desktop {
        package: &'a [u8],
        password: &'a str,
    },
    Cli {
        marker: &'a [u8],
        objects: &'a BTreeMap<String, Vec<u8>>,
        password: Option<&'a str>,
    },
}

/// An authorized capture of the original device, taken under its hosts and
/// credential locks. The optional key directory also requires its key lock.
/// A peer-provided path or a target device's unrelated store is not a source.
#[derive(Clone, Copy)]
pub(crate) struct LegacySource<'a> {
    pub(crate) hosts: &'a [u8],
    pub(crate) vault: Option<&'a PortableSecretStore>,
    pub(crate) key_root: Option<&'a Path>,
}

pub(crate) struct LegacyOptions<'a> {
    pub(crate) config_space_id: ConfigSpaceId,
    pub(crate) dataset_id: DatasetId,
    pub(crate) scope: &'a Scope,
    pub(crate) preference_support: PreferenceSupport,
    pub(crate) source: Option<LegacySource<'a>>,
    /// Explicit answers for V1 profiles relying on the original OS account.
    pub(crate) accounts: &'a BTreeMap<String, String>,
}

impl<'a> LegacyOptions<'a> {
    pub(crate) fn archive_only(
        config_space_id: ConfigSpaceId,
        dataset_id: DatasetId,
        scope: &'a Scope,
        accounts: &'a BTreeMap<String, String>,
        preference_support: PreferenceSupport,
    ) -> Self {
        Self {
            config_space_id,
            dataset_id,
            scope,
            preference_support,
            source: None,
            accounts,
        }
    }
}

pub(crate) struct LegacyCandidate {
    pub(crate) catalog: CatalogCandidate,
    /// Names of V1 profiles whose effective login account must be supplied.
    pub(crate) needs_accounts: Vec<String>,
    snapshot: Snapshot,
    materials: Vec<SecretMaterial>,
    dataset_id: DatasetId,
    captured_at: DateTime<Utc>,
}

impl LegacyCandidate {
    /// The file comparison is supplemental to the object-level restore plan.
    pub(crate) fn compare_with(&self, local: &Snapshot) -> Result<BackupComparison> {
        local
            .compare_with(&self.snapshot)
            .map_err(|_| Error::InvalidPackage)
    }

    /// Caller provides the historical download identity; no live V2 head is
    /// read or published. This payload stays inside the service/material APIs.
    pub(crate) fn into_backup(self, backup_id: BackupId) -> Result<EncryptedPayload> {
        let id = (self.dataset_id, backup_id);
        let payload = EncryptedPayload {
            dataset: Dataset {
                schema_version: SCHEMA_VERSION,
                required_features: vec![],
                dataset_id: self.dataset_id,
                commit: Commit {
                    commit_id: CommitId::try_from(stable_id("legacy-backup", &id))?,
                    parent_commit_ids: vec![],
                    generation: 1,
                    operation_id: OperationId::try_from(stable_id("legacy-backup-operation", &id))?,
                    created_at: self.captured_at,
                },
                objects: self.catalog.view.objects,
                memory_order: self.catalog.view.memory_order,
            },
            package_kind: PackageKind::Backup { backup_id },
            materials: self.materials,
        };
        payload.validate()?;
        Ok(payload)
    }
}

pub(crate) fn cli_object_paths(marker: &[u8]) -> Result<Vec<String>> {
    Ok(HistoricalMarker::decode(marker)?.object_paths())
}

pub(crate) fn prepare(
    input: LegacyInput<'_>,
    options: LegacyOptions<'_>,
) -> Result<LegacyCandidate> {
    options.scope.validate()?;
    let snapshot = match input {
        LegacyInput::Desktop { package, password } => Snapshot::decode_history(password, package)?,
        LegacyInput::Cli {
            marker,
            objects,
            password,
        } => HistoricalMarker::decode(marker)?.read(objects, password)?,
    };
    let captured_at = snapshot.exported_at().map_err(|_| Error::InvalidPackage)?;
    let members: BTreeMap<_, _> = snapshot.files().collect();
    let hosts = members.get("hosts.json").copied();
    let source = options
        .source
        .as_ref()
        .filter(|source| Some(source.hosts) == hosts);
    let disk = parse_disk_config(hosts.unwrap_or(b"{}")).map_err(|_| Error::InvalidPackage)?;
    let (projectable_hosts, needs_accounts) = historical_hosts(hosts, options.accounts)?;
    let context = match members.get(portable::FILE) {
        Some(bytes) => {
            portable::Document::decode(bytes, projectable_hosts.as_deref().map(Vec::as_slice))
                .map_err(|_| Error::InvalidPackage)?;
            serde_json::from_slice(bytes).map_err(|_| Error::InvalidPackage)?
        }
        None => catalog::HistoricalContext::default(),
    };
    let mut files = catalog::Source::new();
    for &path in SYNCABLE_FILES {
        if path == "hosts.json" {
            if let Some(hosts) = &projectable_hosts {
                files.insert(path, hosts.to_vec());
            }
        } else if let Some(bytes) = members.get(path) {
            files.insert(path, bytes.to_vec());
        }
    }
    let previous = CatalogState::empty(options.config_space_id, options.dataset_id);
    let mut catalog = catalog::capture_files(
        CaptureOptions {
            root: Path::new(""), // The in-memory historical catalog never reads this.
            config_space_id: options.config_space_id,
            dataset_id: options.dataset_id,
            credential_generation: 0,
            observed_at: captured_at,
            preference_support: options.preference_support,
        },
        &previous,
        &files,
        Some(&context),
    )?;
    let materials = attach_materials(&mut catalog, &options, &disk, source, captured_at)?;
    Ok(LegacyCandidate {
        catalog,
        needs_accounts,
        snapshot,
        materials,
        dataset_id: options.dataset_id,
        captured_at,
    })
}

type HistoricalHosts = (Option<Zeroizing<Vec<u8>>>, Vec<String>);

/// Apply explicit effective usernames and hold back routes with unresolved
/// accounts. Dropping a hop from the input leaves a dangling route, which the
/// catalog marks for review instead of converting to a direct connection.
fn historical_hosts(
    hosts: Option<&[u8]>,
    accounts: &BTreeMap<String, String>,
) -> Result<HistoricalHosts> {
    let Some(hosts) = hosts else {
        return if accounts.is_empty() {
            Ok((None, vec![]))
        } else {
            Err(Error::InvalidRequest)
        };
    };
    let mut raw: Value = serde_json::from_slice(hosts).map_err(|_| Error::InvalidPackage)?;
    let mut needs_accounts = Vec::new();
    let mut accepted = BTreeSet::new();
    let mut aliases = BTreeSet::new();
    if let Some(rows) = raw.get_mut("hosts").and_then(Value::as_array_mut) {
        let mut active = Vec::new();
        for mut row in std::mem::take(rows) {
            let name = row["name"]
                .as_str()
                .filter(|value| !value.trim().is_empty())
                .ok_or(Error::InvalidPackage)?;
            if !aliases.insert(name.to_owned()) {
                return Err(Error::InvalidPackage);
            }
            let explicit = row["user"]
                .as_str()
                .is_some_and(|value| !value.trim().is_empty());
            if let Some(account) = accounts.get(name) {
                let account = account.trim();
                if explicit || account.is_empty() || account.chars().any(char::is_control) {
                    return Err(Error::InvalidRequest);
                }
                accepted.insert(name.to_owned());
                row["user"] = Value::String(account.to_owned());
            } else if !explicit {
                needs_accounts.push(name.to_owned());
                continue;
            }
            active.push(row);
        }
        *rows = active;
    }
    if accepted.len() != accounts.len() {
        return Err(Error::InvalidRequest);
    }
    let hosts = serde_json::to_vec(&raw).map_err(|_| Error::InvalidPackage)?;
    needs_accounts.sort_unstable();
    Ok((Some(Zeroizing::new(hosts)), needs_accounts))
}

struct HistoricalMaterials {
    dataset: DatasetId,
    captured_at: DateTime<Utc>,
    objects: Vec<Revision>,
    states: BTreeMap<ObjectRef, LocalMaterial>,
    values: Vec<SecretMaterial>,
}

impl HistoricalMaterials {
    fn new(dataset: DatasetId, captured_at: DateTime<Utc>) -> Self {
        Self {
            dataset,
            captured_at,
            objects: vec![],
            states: BTreeMap::new(),
            values: vec![],
        }
    }

    fn push(&mut self, row: Revision, value: Option<SecretMaterial>) {
        let state = match value {
            Some(value) => {
                self.values.push(value);
                LocalMaterial::Available(SecretHandle::new())
            }
            None => LocalMaterial::Missing,
        };
        self.states.insert(row.object, state);
        self.objects.push(row);
    }

    fn credential(
        &self,
        owner: ObjectRef,
        purpose: CredentialPurpose,
        available: bool,
    ) -> Result<Revision> {
        let object = ObjectRef {
            kind: ObjectKind::Credential,
            id: ObjectId::try_from(stable_id(
                "legacy-credential",
                &(self.dataset, owner, &purpose),
            ))?,
        };
        let state = RevisionState::Live {
            payload: ObjectPayload::Credential {
                owner,
                purpose,
                material_state: if available {
                    MaterialState::Present
                } else {
                    MaterialState::Missing
                },
            },
            references: vec![],
        };
        self.revision(object, state)
    }

    fn revision(&self, object: ObjectRef, state: RevisionState) -> Result<Revision> {
        Ok(Revision {
            object,
            revision: RevisionId::try_from(stable_id(
                "legacy-material-revision",
                &(self.dataset, self.captured_at, object, &state),
            ))?,
            parent_revisions: vec![],
            updated_at: self.captured_at,
            state,
        })
    }

    fn slot(
        &mut self,
        owner: ObjectRef,
        purpose: CredentialPurpose,
        value: Option<Zeroizing<String>>,
    ) -> Result<()> {
        let row = self.credential(owner, purpose, value.is_some())?;
        let value = value.map(|mut value| SecretMaterial {
            object: row.object,
            value: std::mem::take(&mut *value),
        });
        self.push(row, value);
        Ok(())
    }
}

fn attach_materials(
    candidate: &mut CatalogCandidate,
    options: &LegacyOptions<'_>,
    disk: &DiskConfig,
    source: Option<&LegacySource<'_>>,
    captured_at: DateTime<Utc>,
) -> Result<Vec<SecretMaterial>> {
    use ObjectKind::*;
    let mut materials = HistoricalMaterials::new(options.dataset_id, captured_at);
    let vault = source.and_then(|source| source.vault);
    let value = |slot, reference: &str| {
        vault?
            .read(&slot, reference, disk.config.secrets_generation)
            .ok()
    };
    let host_by_alias: BTreeMap<_, _> = disk
        .config
        .hosts
        .iter()
        .map(|host| (host.name.as_str(), host))
        .collect();
    let explicit = |host: &crate::types::HostProfile| {
        // A matching live vault cannot prove an implicit historical USER.
        host.user
            .as_deref()
            .is_some_and(|user| !user.trim().is_empty())
            && route_binding::route_from_config(&disk.config, &host.name).is_ok_and(|route| {
                route.profiles.iter().all(|hop| {
                    host_by_alias
                        .get(hop.name.as_str())
                        .and_then(|host| host.user.as_deref())
                        .is_some_and(|user| !user.trim().is_empty())
                })
            })
    };
    let scoped = |kind| options.scope.0.contains(&kind);
    if scoped(Credential) {
        for owner in &candidate.material_owners {
            if !scoped(owner.object.kind) {
                continue;
            }
            let alias = &owner.locator;
            match owner.object.kind {
                Connection => {
                    let host = host_by_alias
                        .get(alias.as_str())
                        .ok_or(Error::InvalidPackage)?;
                    if let Some(reference) =
                        host.password.as_deref().filter(|value| !value.is_empty())
                    {
                        materials.slot(
                            owner.object,
                            CredentialPurpose::SshLogin {},
                            explicit(host)
                                .then(|| value(PortableSecretSlot::Login(alias.clone()), reference))
                                .flatten(),
                        )?;
                    }
                    match disk.portable_su_reference(host) {
                        Ok(Some(Some(reference))) => materials.slot(
                            owner.object,
                            CredentialPurpose::Su {
                                target_account: "root".into(),
                            },
                            explicit(host)
                                .then(|| value(PortableSecretSlot::Su(alias.clone()), reference))
                                .flatten(),
                        )?,
                        Err(_) => materials.slot(
                            owner.object,
                            CredentialPurpose::Su {
                                target_account: "root".into(),
                            },
                            None,
                        )?,
                        // Absence and historical clears cannot prove a current deletion.
                        Ok(_) => {}
                    }
                }
                Proxy => {
                    let proxy = disk
                        .config
                        .proxies
                        .iter()
                        .find(|proxy| proxy.id == *alias)
                        .ok_or(Error::InvalidPackage)?;
                    if let Some(reference) =
                        proxy.password.as_deref().filter(|value| !value.is_empty())
                    {
                        materials.slot(
                            owner.object,
                            CredentialPurpose::ProxyPassword {},
                            value(PortableSecretSlot::Proxy(alias.clone()), reference),
                        )?;
                    }
                }
                _ => {}
            }
        }
    }

    let mut key_links = BTreeMap::new();
    if scoped(ManagedKey) && scoped(Connection) {
        let owners: BTreeMap<_, _> = candidate
            .material_owners
            .iter()
            .filter(|owner| owner.object.kind == Connection)
            .map(|owner| (owner.object, owner.locator.clone()))
            .collect();
        if let Some(root) = source.and_then(|source| source.key_root) {
            let trusted = owners
                .iter()
                .filter(|(_, alias)| explicit(host_by_alias[alias.as_str()]))
                .map(|(&owner, alias)| (owner, alias.clone()))
                .collect();
            let mut keys = KeySnapshot::capture_under_locks(
                root,
                options.dataset_id,
                options.scope,
                &disk.config.hosts,
                &trusted,
                &KeyMappings::default(),
            )?;
            let pending = keys.project(&[], captured_at)?;
            for key in pending.objects {
                let Ok((_, borrowers)) = keys.passphrase_borrowers(key.object) else {
                    continue;
                };
                let mut recovered = borrowers.iter().map(|alias| {
                    let reference = host_by_alias.get(alias.as_str())?.passphrase.as_deref()?;
                    value(PortableSecretSlot::Passphrase(alias.clone()), reference)
                });
                let Some(Some(mut passphrase)) = recovered.next() else {
                    continue;
                };
                if !recovered.all(|entry| {
                    entry.is_some_and(|entry| {
                        use subtle::ConstantTimeEq;
                        bool::from(entry.as_bytes().ct_eq(passphrase.as_bytes()))
                    })
                }) {
                    continue;
                }
                let row = materials.credential(
                    key.object,
                    CredentialPurpose::PrivateKeyPassphrase {},
                    true,
                )?;
                let secret = SecretMaterial {
                    object: row.object,
                    value: std::mem::take(&mut *passphrase),
                };
                if keys
                    .verify_passphrase_under_lock(key.object, &row, &secret)
                    .is_ok()
                {
                    materials.push(row, Some(secret));
                }
            }
            let projection = keys.project(&[], captured_at)?;
            for key in projection.objects {
                let material = match projection.materials.get(&key.object) {
                    Some(LocalMaterial::Available(handle)) => {
                        Some(keys.export_under_lock(key.object, *handle)?)
                    }
                    _ => None,
                };
                // Preserve the adapter's detailed missing/local-only semantics.
                if matches!(key.material_state(), Some(MaterialState::LocalOnly)) {
                    materials
                        .states
                        .insert(key.object, LocalMaterial::LocalOnly);
                    materials.objects.push(key);
                } else {
                    materials.push(key, material);
                }
            }
            key_links = projection.key_links;
        }
        for (owner, alias) in &owners {
            let host = host_by_alias
                .get(alias.as_str())
                .ok_or(Error::InvalidPackage)?;
            if host
                .key_path
                .as_deref()
                .is_some_and(|path| !path.trim().is_empty())
                && !key_links.contains_key(owner)
            {
                let object = ObjectRef {
                    kind: ManagedKey,
                    id: ObjectId::try_from(stable_id(
                        "missing-legacy-key",
                        &(options.dataset_id, owner),
                    ))?,
                };
                let row = materials.revision(
                    object,
                    RevisionState::Live {
                        payload: ObjectPayload::ManagedKey {
                            fields: BTreeMap::new(),
                            material_state: MaterialState::Missing,
                        },
                        references: vec![],
                    },
                )?;
                materials.push(row, None);
                key_links.insert(*owner, object);
            }
        }
    }

    candidate.attach_materials(MaterialProjection {
        config_space_id: candidate.view.config_space_id,
        local_generation: candidate.view.local_generation,
        credential_generation: candidate.view.credential_generation,
        objects: materials.objects,
        materials: materials.states,
        key_links,
    })?;
    Ok(materials.values)
}

#[cfg(test)]
#[path = "migration_tests.rs"]
mod tests;
