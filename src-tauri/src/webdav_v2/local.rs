//! Service-local projection for the WebDAV coordinator. Only metadata and
//! local version markers enter the protected side table. Handles and opened
//! materials are scoped to one capture.
use super::{
    catalog::{self, CaptureOptions, CatalogCandidate, CatalogState, MaterialProjection},
    contract::*,
    coordinator::{LocalBinding, LocalCapture, LocalCommit, LocalDataset},
    credentials::{CredentialBinding, CredentialSnapshot},
    identity::stable_id,
    managed_keys::{KeyMappings, KeySnapshot},
    merge::MergeBaseline,
    projection,
    settings::PreferenceSupport,
    state, transaction,
};
use crate::{secrets, store::host_privilege, store_commit};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
};
use zeroize::Zeroizing;
use ContractError as Error;

pub(super) type Result<T> = std::result::Result<T, Error>;
pub(super) type Values = BTreeMap<SecretHandle, Zeroizing<String>>;

#[derive(Serialize, Deserialize)]
pub(super) struct Replica {
    pub dataset: DatasetId,
    pub space: ConfigSpaceId,
    pub generation: u64,
    pub catalog: CatalogState,
    pub keys: KeyMappings,
    pub baseline: MergeBaseline,
    pub materials: Vec<Revision>,
    // Random local slot references, never a password-derived identifier.
    pub markers: BTreeMap<ObjectId, Vec<String>>,
    pub tombstones: Vec<Revision>,
    #[serde(default)]
    pub pending_definition_removals: Vec<Revision>,
    pub confirmed: Option<CommitId>,
    pub applied: BTreeSet<OperationId>,
}

impl Replica {
    fn empty(space: ConfigSpaceId, dataset: DatasetId) -> Self {
        Self {
            dataset,
            space,
            generation: 0,
            catalog: CatalogState::empty(space, dataset),
            keys: KeyMappings::default(),
            baseline: MergeBaseline::empty(dataset),
            materials: vec![],
            markers: BTreeMap::new(),
            tombstones: vec![],
            pending_definition_removals: vec![],
            confirmed: None,
            applied: BTreeSet::new(),
        }
    }
}

pub(crate) struct LocalStore {
    root: PathBuf,
    subject: String,
}

pub(super) fn target_key(target: &ExpectedTarget) -> Result<String> {
    target.validate()?;
    Ok(store_commit::sha256_bytes(
        &serde_json::to_vec(&(
            &target.service_id,
            &target.url,
            &target.username,
            &target.remote_path,
        ))
        .map_err(|_| Error::InvalidRequest)?,
    ))
}

pub(super) fn raw_hosts(root: &Path) -> Result<Option<Vec<u8>>> {
    match fs::read(root.join("hosts.json")) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(Error::LocalRecoveryRequired),
    }
}

impl LocalStore {
    pub(crate) fn new(root: PathBuf, subject: String) -> Self {
        Self { root, subject }
    }
    fn space(&self, root: &Path) -> Result<ConfigSpaceId> {
        let actual = root
            .canonicalize()
            .map_err(|_| Error::LocalRecoveryRequired)?;
        if self.root.canonicalize().ok().as_ref() != Some(&actual) {
            return Err(Error::TargetChanged);
        }
        ConfigSpaceId::try_from(stable_id("webdav-local-space", &actual.to_string_lossy()))
    }
    fn load(&self, root: &Path, target: &ExpectedTarget) -> Result<Option<Replica>> {
        let space = self.space(root)?;
        let saved: Option<Replica> = state::read(root, &target_key(target)?)?;
        if saved
            .as_ref()
            .is_some_and(|r| r.space != space || r.baseline.dataset_id != r.dataset)
        {
            return Err(Error::TargetChanged);
        }
        Ok(saved)
    }
    fn inventory(
        &self,
        root: &Path,
        target: &ExpectedTarget,
        dataset: DatasetId,
        scope: &Scope,
        operation: Operation,
    ) -> Result<(Replica, CatalogCandidate, Values)> {
        let mut replica = self
            .load(root, target)?
            .unwrap_or(Replica::empty(self.space(root)?, dataset));
        if replica.dataset != dataset {
            return Err(Error::TargetChanged);
        }
        let now = Utc::now();
        let credential_generation = secrets::store_generation().unwrap_or_default();
        let mut local = catalog::capture(
            CaptureOptions {
                root,
                config_space_id: replica.space,
                dataset_id: dataset,
                credential_generation,
                observed_at: now,
                preference_support: PreferenceSupport::CloseWindowAction,
            },
            &replica.catalog,
        )?;
        let raw = raw_hosts(root)?;
        let disk = host_privilege::parse_disk_config(raw.as_deref().unwrap_or(b"{}"))
            .map_err(|_| Error::LocalRecoveryRequired)?;
        let owners = local
            .material_owners
            .iter()
            .filter(|o| o.object.kind == ObjectKind::Connection)
            .map(|o| (o.object, o.locator.clone()))
            .collect::<BTreeMap<_, _>>();
        let mut keys = KeySnapshot::capture_under_locks(
            root,
            dataset,
            scope,
            &disk.config.hosts,
            &owners,
            &replica.keys,
        )?;
        let mut bindings = Vec::new();
        let mut requested = BTreeMap::new();
        let existing_slot = |owner: ObjectRef, purpose: &CredentialPurpose| {
            replica.materials.iter().find(|row| {
                matches!(&row.state,RevisionState::Live {
                payload:ObjectPayload::Credential { owner:o,purpose:p,.. }, ..
            } if *o == owner && p == purpose)
            })
        };
        let mut add = |owner: ObjectRef, purpose: CredentialPurpose| -> Result<ObjectRef> {
            let existing = existing_slot(owner, &purpose);
            let object = existing.map(|r| r.object).unwrap_or(ObjectRef {
                kind: ObjectKind::Credential,
                id: ObjectId::try_from(stable_id(
                    "webdav-credential",
                    &(dataset, owner, &purpose),
                ))?,
            });
            requested.insert(object, (owner, purpose, existing));
            Ok(object)
        };
        let mut borrowers = BTreeSet::new();
        for owner in &local.material_owners {
            let name = &owner.locator;
            match owner.object.kind {
                ObjectKind::Connection => {
                    let host = disk
                        .config
                        .hosts
                        .iter()
                        .find(|h| h.name == *name)
                        .ok_or(Error::PlanStale)?;
                    let login = CredentialPurpose::SshLogin {};
                    let cleared = local
                        .next_state
                        .connection_binding(owner.object.id.as_uuid())
                        .is_some_and(|binding| disk.password_clears.login(name, binding));
                    if host.password.is_some()
                        || cleared
                        || existing_slot(owner.object, &login).is_some()
                    {
                        bindings.push(
                            CredentialBinding::login(
                                add(owner.object, login)?,
                                owner.object,
                                name.clone(),
                            )
                            .with_explicit_clear(cleared),
                        );
                    }
                    if disk
                        .portable_su_reference(host)
                        .map_err(|_| Error::NeedsCredentials)?
                        .is_some()
                    {
                        bindings.push(CredentialBinding::su(
                            add(
                                owner.object,
                                CredentialPurpose::Su {
                                    target_account: "root".into(),
                                },
                            )?,
                            owner.object,
                            "root".into(),
                            name.clone(),
                        ));
                    }
                    if let Some(key) = keys.local_key(owner.object) {
                        if borrowers.insert(key) {
                            if let Ok((path, names)) = keys.passphrase_borrowers(key) {
                                bindings.push(CredentialBinding::passphrase(
                                    add(key, CredentialPurpose::PrivateKeyPassphrase {})?,
                                    key,
                                    path.to_owned(),
                                    names.to_vec(),
                                ));
                            }
                        }
                    }
                }
                ObjectKind::Proxy => {
                    let proxy = disk
                        .config
                        .proxies
                        .iter()
                        .find(|proxy| proxy.id == *name)
                        .ok_or(Error::PlanStale)?;
                    let purpose = CredentialPurpose::ProxyPassword {};
                    let cleared = disk.password_clears.proxy(proxy);
                    if proxy.password.is_some()
                        || cleared
                        || existing_slot(owner.object, &purpose).is_some()
                    {
                        bindings.push(
                            CredentialBinding::proxy(
                                add(owner.object, purpose)?,
                                owner.object,
                                name.clone(),
                            )
                            .with_explicit_clear(cleared),
                        );
                    }
                }
                _ => {}
            }
        }
        let vault = CredentialSnapshot::capture_under_locks(
            replica.space,
            operation,
            scope,
            raw.as_deref(),
            bindings,
        )?;
        let mut values = Values::new();
        let mut rows = Vec::new();
        let mut slots = BTreeMap::new();
        for (object, (tags, value)) in vault.collect_under_locks()? {
            let (owner, purpose, previous) =
                requested.remove(&object).ok_or(Error::InvalidPackage)?;
            let mut material = vault.material(object);
            let mut state = match material {
                LocalMaterial::Available(_) => MaterialState::Present,
                LocalMaterial::Cleared => MaterialState::Cleared,
                LocalMaterial::LocalOnly => MaterialState::LocalOnly,
                _ => MaterialState::Missing,
            };
            let mut row = previous
                .filter(|r| {
                    r.material_state() == Some(state)
                        && replica.markers.get(&object.id) == Some(&tags)
                })
                .cloned()
                .unwrap_or_else(|| {
                    let parents = previous.map(|p| vec![p.revision]).unwrap_or_default();
                    let revision = stable_id(
                        "webdav-slot-change",
                        &(
                            replica.space,
                            object,
                            &parents,
                            credential_generation,
                            state,
                        ),
                    );
                    Revision {
                        object,
                        revision: RevisionId::try_from(revision).expect("nonzero version"),
                        parent_revisions: parents,
                        updated_at: now,
                        state: RevisionState::Live {
                            payload: ObjectPayload::Credential {
                                purpose: purpose.clone(),
                                owner,
                                material_state: state,
                            },
                            references: vec![],
                        },
                    }
                });
            if let (LocalMaterial::Available(handle), Some(mut value)) = (&material, value) {
                if owner.kind == ObjectKind::ManagedKey {
                    let mut m = SecretMaterial {
                        object,
                        value: std::mem::take(&mut *value),
                    };
                    if keys.verify_passphrase_under_lock(owner, &row, &m).is_err() {
                        state = MaterialState::Missing;
                        material = LocalMaterial::Unreadable;
                        row.revision = RevisionId::try_from(stable_id(
                            "unavailable-key",
                            &(owner, row.revision),
                        ))?;
                        row.state = RevisionState::Live {
                            payload: ObjectPayload::Credential {
                                purpose,
                                owner,
                                material_state: state,
                            },
                            references: vec![],
                        };
                    } else {
                        values.insert(*handle, Zeroizing::new(std::mem::take(&mut m.value)));
                    }
                } else {
                    values.insert(*handle, value);
                }
            }
            if !matches!(
                material,
                LocalMaterial::LocalOnly | LocalMaterial::Locked | LocalMaterial::Unreadable
            ) {
                replica.markers.insert(object.id, tags);
            }
            rows.push(row);
            slots.insert(object, material);
        }
        let mut key_view = keys.project(&replica.materials, now)?;
        for (object, state) in &key_view.materials {
            if let LocalMaterial::Available(handle) = state {
                let mut m = keys.export_under_lock(*object, *handle)?;
                values.insert(*handle, Zeroizing::new(std::mem::take(&mut m.value)));
            }
        }
        replica.keys = key_view.mappings;
        rows.append(&mut key_view.objects);
        slots.append(&mut key_view.materials);
        // Missing archive entries have no reference in hosts.json. Keep them
        // visible after restart until a local fill or a real remote value arrives.
        for row in &replica.materials {
            if let RevisionState::Live {
                payload:
                    ObjectPayload::Credential {
                        owner,
                        material_state: MaterialState::Missing,
                        ..
                    },
                ..
            } = &row.state
            {
                if !slots.contains_key(&row.object)
                    && (local.material_owners.iter().any(|o| o.object == *owner)
                        || slots.contains_key(owner))
                {
                    rows.push(row.clone());
                    slots.insert(row.object, LocalMaterial::Missing);
                }
            }
        }
        local
            .next_state
            .reconcile_key_links(replica.baseline.common_objects(), &key_view.key_links);
        local.attach_materials(MaterialProjection {
            config_space_id: replica.space,
            local_generation: local.view.local_generation,
            credential_generation,
            objects: rows,
            materials: slots,
            key_links: key_view.key_links,
        })?;
        if !scope.0.contains(&ObjectKind::ManagedKey) {
            local
                .next_state
                .keep_effective_connections(&replica.catalog);
        }
        local
            .view
            .objects
            .extend(replica.tombstones.iter().cloned());
        super::removals::project(root, &replica, &mut local.view)?;
        super::definition_removals::project(&replica, &mut local.view);
        // Local-only AI and risk settings must not block an explicit
        // association, or require expanding the user's synchronization scope.
        if !scope.0.contains(&ObjectKind::BehaviorSetting) {
            local
                .view
                .objects
                .retain(|row| row.object.kind != ObjectKind::BehaviorSetting);
        }
        local.view.validate()?;
        Ok((replica, local, values))
    }
}

impl LocalDataset for LocalStore {
    fn binding(&self, target: &ExpectedTarget) -> Result<LocalBinding> {
        transaction::with_local_snapshot(|root| {
            Ok(LocalBinding {
                config_space_id: self.space(root)?,
                dataset_id: self
                    .load(root, target)?
                    .and_then(|r| r.confirmed.map(|_| r.dataset)),
            })
        })
    }
    fn seed_dataset(&self, target: &ExpectedTarget) -> Result<Option<DatasetId>> {
        transaction::with_local_snapshot(|root| Ok(self.load(root, target)?.map(|r| r.dataset)))
    }
    fn capture(
        &self,
        target: &ExpectedTarget,
        dataset_id: DatasetId,
        scope: &Scope,
        operation: Operation,
    ) -> Result<LocalCapture> {
        transaction::with_local_snapshot(|root| {
            let (replica, local, materials) =
                self.inventory(root, target, dataset_id, scope, operation)?;
            Ok(LocalCapture {
                view: local.view,
                baseline_generation: replica.generation,
                baseline: replica.baseline,
                associations: Vec::new(),
                materials,
            })
        })
    }
    fn commit(&self, commit: LocalCommit<'_>) -> Result<()> {
        transaction::commit_with_id(commit.operation_id, |root, writes| {
            let (mut replica, capture, values) = self.inventory(
                root,
                commit.target,
                commit.dataset_id,
                commit.scope,
                commit.operation,
            )?;
            if replica.applied.contains(&commit.operation_id) {
                return Ok(());
            }
            if replica.space != commit.binding.config_space_id
                || replica.generation != commit.binding.baseline_generation
                || capture.view.local_generation != commit.binding.local_generation
                || capture.view.credential_generation != commit.binding.credential_generation
                || commit.binding.expected_target != *commit.target
            {
                return Err(Error::PlanStale);
            }
            projection::stage(root, writes, &mut replica, capture, values, &commit)?;
            if let Some(baseline) = commit.baseline {
                if baseline.dataset_id != replica.dataset {
                    return Err(Error::TargetChanged);
                }
                replica.baseline = baseline.clone();
                replica.confirmed = commit.verified_head;
            }
            replica.pending_definition_removals.retain(|pending| {
                !commit
                    .operations
                    .upsert_objects
                    .iter()
                    .any(|row| row.object == pending.object)
                    && !replica.baseline.common_objects().any(|row| {
                        row.object == pending.object
                            && matches!(row.state, RevisionState::Tombstone { .. })
                    })
            });
            replica.generation = replica
                .generation
                .checked_add(1)
                .ok_or(Error::LocalRecoveryRequired)?;
            replica.applied.insert(commit.operation_id);
            state::stage(writes, &target_key(commit.target)?, &replica)
        })?;
        if matches!(
            commit.operation,
            Operation::RestoreMerge | Operation::RestoreReplaceScope
        ) {
            // A completed transaction must not be reported as failed if
            // housekeeping has to wait until the next archive write.
            let _ = transaction::local_history::trim(commit.target);
        }
        Ok(())
    }
    fn committed(&self, target: &ExpectedTarget, id: OperationId) -> Result<bool> {
        transaction::with_local_snapshot(|root| {
            Ok(self
                .load(root, target)?
                .is_some_and(|r| r.applied.contains(&id)))
        })
    }
    fn protect(
        &self,
        target: &ExpectedTarget,
        capture: &LocalCapture,
        operation: Operation,
        scope: &Scope,
        dataset: Dataset,
    ) -> Result<()> {
        transaction::local_history::protect(target, capture, operation, scope, dataset)
    }
    fn local_history(
        &self,
        target: &ExpectedTarget,
        id: DownloadId,
        scope: &Scope,
    ) -> Result<Option<EncryptedPayload>> {
        transaction::local_history::lookup(target, id, scope)
    }
    fn history(&self, target: &ExpectedTarget, id: DownloadId) -> Result<EncryptedPayload> {
        super::downloads::open(&self.root, &self.subject, target, id)
    }
    fn plan_restore(
        &self,
        operation: Operation,
        input: super::merge::MergeInput<'_>,
    ) -> Result<super::merge::MergeOutput> {
        super::restore::plan(operation, input)
    }
}
