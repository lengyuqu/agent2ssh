//! Per-target restore points, independent of the one-shot transaction journal.
//! Writers hold the coordinator lock, then the local snapshot lock. The index
//! is published only after the ciphertext is durable and verified.
use super::*;
use crate::webdav_v2::{
    contract::*, coordinator::LocalCapture, identity::dependencies, local::target_key,
};
use chrono::{DateTime, Utc};
use serde::de::DeserializeOwned;

#[derive(Serialize, Deserialize)]
pub struct Entry {
    pub download_id: DownloadId,
    pub created_at: DateTime<Utc>,
    pub operation: Operation,
    pub scope: Scope,
    pub objects: usize,
    pub connections: usize,
}

#[derive(Serialize)]
pub struct History {
    pub limit: usize,
    pub backups: Vec<Entry>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Retention {
    pub expected_target: ExpectedTarget,
    pub limit: usize,
}

#[derive(Serialize, Deserialize)]
struct Index {
    limit: usize,
    entries: Vec<Entry>,
    latest_digest: String,
}

impl Default for Index {
    fn default() -> Self {
        Self {
            limit: 20,
            entries: vec![],
            latest_digest: String::new(),
        }
    }
}

struct Archive<'a> {
    root: &'a Path,
    dir: PathBuf,
    index: Index,
}

fn encode<T: Serialize>(data: &T) -> Result<Zeroizing<Vec<u8>>> {
    serde_json::to_vec(data)
        .map(Zeroizing::new)
        .map_err(|_| Error::LocalRecoveryRequired)
}

impl<'a> Archive<'a> {
    fn load(root: &'a Path, target: &ExpectedTarget) -> Result<Self> {
        let dir = Path::new("webdav-v2/history").join(target_key(target)?);
        let mut archive = Self {
            root,
            dir,
            index: Index::default(),
        };
        if let Some(index) = archive.read::<Index>("index.bin")? {
            if !(1..=100).contains(&index.limit) {
                return Err(Error::LocalRecoveryRequired);
            }
            archive.index = index;
        } else if let Some(dir) =
            contract(checked_parent(root, &archive.dir.join("index.bin"), false))?
        {
            // Never treat a lost index as an empty history. Publishing an
            // empty index would cause cleanup to unlink every previous point.
            for item in fs::read_dir(dir).map_err(|_| Error::LocalRecoveryRequired)? {
                let path = item.map_err(|_| Error::LocalRecoveryRequired)?.path();
                if path.extension().is_some_and(|ext| ext == "bin") {
                    return Err(Error::LocalRecoveryRequired);
                }
            }
        }
        Ok(archive)
    }

    fn aad(&self, name: &str) -> Vec<u8> {
        format!(
            "Agent2SSH V2 local history: {}/{}",
            self.dir.display(),
            name
        )
        .into_bytes()
    }

    fn read<T: DeserializeOwned>(&self, name: &str) -> Result<Option<T>> {
        let Some(bytes) = contract(read_file(self.root, &self.dir.join(name)))? else {
            return Ok(None);
        };
        let key = contract(local_key(self.root, false))?;
        let plain = contract(open(&key, &self.aad(name), &bytes))?;
        serde_json::from_slice(&plain)
            .map(Some)
            .map_err(|_| Error::LocalRecoveryRequired)
    }

    fn write(&self, name: &str, data: &impl Serialize) -> Result<()> {
        let key = contract(local_key(self.root, true))?;
        let plain = encode(data)?;
        let bytes = contract(seal(&key, &self.aad(name), &plain))?;
        let path = self.dir.join(name);
        contract(put_file(self.root, &path, &bytes, ".history-staging"))?;
        if contract(read_file(self.root, &path))?.as_deref() != Some(&bytes) {
            return Err(Error::LocalRecoveryRequired);
        }
        Ok(())
    }

    fn payload(&self, id: DownloadId) -> Result<EncryptedPayload> {
        let payload = self
            .read::<EncryptedPayload>(&format!("{}.bin", id.as_uuid()))?
            .ok_or(Error::OperationNotFound)?;
        if payload.package_kind
            != (PackageKind::Backup {
                backup_id: BackupId::try_from(id.as_uuid())?,
            })
        {
            return Err(Error::InvalidPackage);
        }
        payload.validate()?;
        Ok(payload)
    }

    fn publish(&mut self, restoring: bool) -> Result<()> {
        // Keep the source through local replay even at a retention limit of
        // one. Once committed, trim the temporary overflow under the same lock.
        self.index
            .entries
            .truncate(self.index.limit + usize::from(restoring));
        self.write("index.bin", &self.index)?;
        // Also collect orphaned writes left by a crash before the index swap.
        let dir = self.root.join(&self.dir);
        for item in fs::read_dir(&dir).map_err(|_| Error::LocalRecoveryRequired)? {
            let path = item.map_err(|_| Error::LocalRecoveryRequired)?.path();
            let Some(id) = path
                .file_name()
                .and_then(|s| s.to_str())
                .and_then(|s| s.strip_suffix(".bin"))
                .and_then(|s| Uuid::parse_str(s).ok())
            else {
                continue;
            };
            if !self
                .index
                .entries
                .iter()
                .any(|e| e.download_id.as_uuid() == id)
            {
                contract(remove_file(&path))?;
            }
        }
        Ok(())
    }
}

pub async fn list(
    service: &str,
    instance: ServiceInstanceId,
    retention: Option<Retention>,
) -> Result<History> {
    use crate::{desktop_webdav, webdav_v2::operations::OperationStore};
    let root = contract(store::config_dir())?;
    let _serial = OperationStore::lock_root(desktop_webdav::dataset_operation_root(&root)).await?;
    let target = desktop_webdav::saved_dataset_target(service, instance)?;
    with_local_snapshot(|root| {
        let mut archive = Archive::load(root, &target)?;
        if let Some(update) = retention {
            if update.expected_target != target {
                return Err(Error::TargetChanged);
            }
            if !(1..=100).contains(&update.limit) {
                return Err(Error::InvalidRequest);
            }
            archive.index.limit = update.limit;
            archive.publish(false)?;
        }
        Ok(History {
            limit: archive.index.limit,
            backups: archive.index.entries,
        })
    })
}

pub(crate) fn lookup(
    target: &ExpectedTarget,
    id: DownloadId,
    scope: &Scope,
) -> Result<Option<EncryptedPayload>> {
    // Cloud download IDs are v4. An expired local reference must never
    // fall through to a network read or another target's downloads.
    if id.as_uuid().get_version() != Some(uuid::Version::Custom) {
        return Ok(None);
    }
    with_local_snapshot(|root| {
        let archive = Archive::load(root, target)?;
        let Some(entry) = archive.index.entries.iter().find(|e| e.download_id == id) else {
            return Err(Error::OperationNotFound);
        };
        if !scope.0.iter().all(|k| entry.scope.0.contains(k)) {
            return Err(Error::InvalidRequest);
        }
        archive.payload(id).map(Some)
    })
}

// A dependency may itself refer to a jump host, a group or a proxy.
// Do not include unrelated data in either the snapshot or its dedup key.
fn scoped_objects(rows: &[Revision], scope: &Scope) -> Result<Vec<Revision>> {
    let mut live: BTreeMap<_, _> = rows
        .iter()
        .filter(|row| matches!(row.state, RevisionState::Live { .. }))
        .map(|row| (row.object, row))
        .collect();
    let mut pending: Vec<_> = live
        .keys()
        .copied()
        .filter(|object| scope.0.contains(&object.kind))
        .collect();
    let mut selected = Vec::new();
    while let Some(object) = pending.pop() {
        let Some(row) = live.remove(&object) else {
            continue;
        };
        pending.extend(dependencies(row));
        if !scope.0.contains(&object.kind) && row.material_state() == Some(MaterialState::Present) {
            return Err(Error::InvalidPackage);
        }
        selected.push(row.clone());
    }
    selected.sort_by_key(|row| row.object);
    Ok(selected)
}

pub(crate) fn protect(
    target: &ExpectedTarget,
    capture: &LocalCapture,
    operation: Operation,
    scope: &Scope,
    mut dataset: Dataset,
) -> Result<()> {
    // Keep dependencies for graph validation. Only the recorded scope can be
    // applied. No local handles, vault files or device paths enter the archive.
    dataset.objects = scoped_objects(&capture.view.objects, scope)?;
    if scope.0.contains(&ObjectKind::Memory) {
        dataset.memory_order = capture
            .view
            .memory_order
            .iter()
            .filter(|order| !order.entry_ids.is_empty())
            .cloned()
            .collect();
        dataset.memory_order.sort_by_key(|m| m.connection_id);
    }
    let selected = dataset
        .objects
        .iter()
        .filter(|r| scope.0.contains(&r.object.kind));
    let objects = selected.clone().count();
    if objects == 0 {
        return Ok(());
    }
    let connections = selected
        .filter(|r| r.object.kind == ObjectKind::Connection)
        .count();
    let mut materials = Vec::new();
    for row in &dataset.objects {
        if row.material_state() == Some(MaterialState::Present) {
            let Some(LocalMaterial::Available(handle)) = capture.view.materials.get(&row.object)
            else {
                return Err(Error::NeedsCredentials);
            };
            let value = capture
                .materials
                .get(handle)
                .ok_or(Error::NeedsCredentials)?;
            materials.push(SecretMaterial {
                object: row.object,
                value: value.to_string(),
            });
        }
    }
    let states = dataset
        .objects
        .iter()
        .map(|r| (r.object, &r.state))
        .collect::<Vec<_>>();
    let orders = dataset
        .memory_order
        .iter()
        .map(|m| (m.connection_id, &m.entry_ids))
        .collect::<Vec<_>>();
    let mut kinds = scope.0.clone();
    kinds.sort_unstable();
    let digest = store_commit::sha256_bytes(&encode(&(
        dataset.dataset_id,
        kinds,
        states,
        orders,
        &materials,
    ))?);
    let id = DownloadId::try_from(
        uuid::Builder::from_bytes(Uuid::new_v4().into_bytes())
            .with_version(uuid::Version::Custom)
            .into_uuid(),
    )?;
    let payload = EncryptedPayload {
        package_kind: PackageKind::Backup {
            backup_id: BackupId::try_from(id.as_uuid())?,
        },
        dataset,
        materials,
    };
    payload.validate()?;
    with_local_snapshot(|root| {
        let mut archive = Archive::load(root, target)?;
        if let Some(last) = archive.index.entries.first() {
            if archive.index.latest_digest == digest && archive.payload(last.download_id).is_ok() {
                return Ok(());
            }
        }
        if archive.index.entries.is_empty() {
            // First-use crash between writing the payload and publishing
            // its index must remain distinguishable from index loss.
            archive.write("index.bin", &archive.index)?;
        }
        archive.write(&format!("{}.bin", id.as_uuid()), &payload)?;
        archive.index.entries.insert(
            0,
            Entry {
                download_id: id,
                created_at: Utc::now(),
                operation,
                scope: scope.clone(),
                objects,
                connections,
            },
        );
        archive.index.latest_digest = digest;
        archive.publish(matches!(
            operation,
            Operation::RestoreMerge | Operation::RestoreReplaceScope
        ))
    })
}

pub(crate) fn trim(target: &ExpectedTarget) -> Result<()> {
    with_local_snapshot(|root| {
        let mut archive = Archive::load(root, target)?;
        if archive.index.entries.len() > archive.index.limit {
            archive.publish(false)?;
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn narrow_scope_keeps_only_selected_objects_and_transitive_dependencies() {
        let object = |kind| ObjectRef {
            kind,
            id: ObjectId::new(),
        };
        let profile = object(ObjectKind::Profile);
        let owner = object(ObjectKind::Connection);
        let jump = object(ObjectKind::Connection);
        let group = object(ObjectKind::Group);
        let row = |object, references| Revision {
            object,
            revision: RevisionId::new(),
            parent_revisions: vec![],
            updated_at: Utc::now(),
            state: RevisionState::Live {
                payload: ObjectPayload::Record {
                    fields: BTreeMap::new(),
                },
                references,
            },
        };
        let rows = [
            row(
                profile,
                vec![ObjectLink {
                    relation: LinkKind::Connection,
                    target: owner,
                }],
            ),
            row(
                owner,
                vec![ObjectLink {
                    relation: LinkKind::Jump,
                    target: jump,
                }],
            ),
            row(
                jump,
                vec![ObjectLink {
                    relation: LinkKind::Group,
                    target: group,
                }],
            ),
            row(group, vec![]),
            row(object(ObjectKind::Connection), vec![]),
            row(object(ObjectKind::Snippet), vec![]),
        ];
        let scoped = scoped_objects(&rows, &Scope(vec![ObjectKind::Profile])).unwrap();
        Dataset::validate_graph(&scoped, &[]).unwrap();
        assert_eq!(scoped.len(), 4);
        for row in &scoped {
            assert!([profile, owner, jump, group].contains(&row.object));
        }
    }
}
