//! An authorized passphrase change keeps the active vault entry until the
//! replacement head is authenticated by read-back with the new passphrase.
use std::{io::ErrorKind, time::Duration};

use subtle::ConstantTimeEq;

use super::*;
use crate::webdav_v2::{
    contract::{
        BackupId, CommitId, ConfigSpaceId, DatasetId, EncryptedPayload, OperationId,
        OperationStatus, PackageKind, RemoteHead, RemoteProgress,
    },
    coordinator::{LocalBinding, LocalDataset},
    envelope::{decrypt_payload, encrypt_payload, verifier},
    local::LocalStore,
    operations::{OperationStore, StoredHead},
    remote::{PublicationIntent, PublicationRecord, Remote},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DatasetRotation {
    pub expected_target: DatasetTarget,
    pub operation_id: OperationId,
    #[serde(default, deserialize_with = "dataset_optional_secret")]
    pub new_sync_password: Option<Zeroizing<String>>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct DatasetRotationReceipt {
    pub operation_id: OperationId,
    pub status: OperationStatus,
    pub remote: RemoteProgress,
    pub backup_id: Option<BackupId>,
    pub error: Option<DatasetError>,
}

#[derive(Serialize, Deserialize)]
struct Dispatch {
    record: PublicationRecord,
    armed: bool,
}

#[derive(Serialize, Deserialize)]
struct Rotation {
    target: DatasetTarget,
    config_space_id: ConfigSpaceId,
    dataset_id: DatasetId,
    previous: StoredHead,
    previous_digest: [u8; 32],
    settings_generation: [u8; 32],
    pending_tag: String,
    #[serde(default)]
    promoted_tag: Option<String>,
    backup_id: BackupId,
    commit_id: CommitId,
    archive: Option<Dispatch>,
    head: Option<Dispatch>,
    receipt: DatasetRotationReceipt,
}

impl Rotation {
    fn is_active(&self) -> bool {
        matches!(
            self.receipt.status,
            OperationStatus::InProgress
                | OperationStatus::OutcomeUnknown
                | OperationStatus::RecoveryRequired
        )
    }
}

struct RotationFile(PathBuf);

impl RotationFile {
    fn read(&self) -> Result<Option<Rotation>, DatasetError> {
        match fs::read(&self.0) {
            Ok(raw) => serde_json::from_slice(&raw)
                .map(Some)
                .map_err(|_| DatasetError::LocalRecoveryRequired),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(_) => Err(DatasetError::LocalRecoveryRequired),
        }
    }

    fn save(&self, record: &Rotation) -> Result<DatasetRotationReceipt, DatasetError> {
        let raw = serde_json::to_vec(record).map_err(|_| DatasetError::LocalRecoveryRequired)?;
        write_private_bytes(&self.0, &raw).map_err(|_| DatasetError::LocalRecoveryRequired)?;
        Ok(record.receipt.clone())
    }
}

fn rotation_directory(root: &Path, target: &DatasetTarget) -> Result<PathBuf, DatasetError> {
    let (_, account) = dataset_credential_accounts(target)?;
    let identity = serde_json::to_vec(&(&target.service_id, account))
        .map_err(|_| DatasetError::InvalidRequest)?;
    Ok(dataset_operation_root(root)
        .join("rotations")
        .join(hex::encode(Sha256::digest(identity))))
}

pub(super) fn has_active_rotation(
    root: &Path,
    target: &DatasetTarget,
) -> Result<bool, DatasetError> {
    let path = rotation_directory(root, target)?;
    let directory = match fs::read_dir(path) {
        Ok(directory) => directory,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(false),
        Err(_) => return Err(DatasetError::LocalRecoveryRequired),
    };
    for entry in directory {
        let path = entry
            .map_err(|_| DatasetError::LocalRecoveryRequired)?
            .path();
        if path.extension().is_some_and(|ext| ext == "json")
            && RotationFile(path)
                .read()?
                .is_some_and(|record| record.is_active())
        {
            return Ok(true);
        }
    }
    Ok(false)
}

pub(super) fn same_password(a: &str, b: &str) -> bool {
    bool::from(a.as_bytes().ct_eq(b.as_bytes()))
}

pub async fn rotate_dataset_passphrase(
    service_id: &str,
    instance: ServiceInstanceId,
    request: DatasetRotation,
) -> Result<DatasetRotationReceipt, DatasetError> {
    let root = config_dir().map_err(|_| DatasetError::LocalRecoveryRequired)?;
    let _serial = OperationStore::lock_root(dataset_operation_root(&root)).await?;
    let source = SavedDatasetSource::new(root.clone(), service_id.to_owned(), instance);
    let local = LocalStore::new(root, "dataset-rotation".to_owned());
    let target = source.saved_target()?;
    if request.expected_target != target {
        return Err(DatasetError::TargetChanged);
    }
    let binding = local.binding(&target)?;
    execute(&source, binding, request).await
}

async fn execute(
    source: &SavedDatasetSource,
    binding: LocalBinding,
    request: DatasetRotation,
) -> Result<DatasetRotationReceipt, DatasetError> {
    let target = request.expected_target;
    let id = request.operation_id;
    let file = RotationFile(
        rotation_directory(&source.root, &target)?.join(format!("{}.json", id.as_uuid())),
    );
    let existing = file.read()?;
    if let Some(previous) = &existing {
        let mut saved = previous.target.clone();
        saved.service_instance_id = target.service_instance_id;
        if saved != target
            || previous.config_space_id != binding.config_space_id
            || binding
                .dataset_id
                .is_some_and(|id| id != previous.dataset_id)
        {
            return Err(DatasetError::TargetChanged);
        }
        if !previous.is_active() {
            if let Some(attempt) = request.new_sync_password.as_ref() {
                let (_, account) = dataset_credential_accounts(&target)?;
                if previous.promoted_tag.is_none()
                    || previous.promoted_tag != secrets::entry_tag(&account)
                    || !same_password(&read_password(&account)?, attempt)
                {
                    return Err(DatasetError::OperationIdReused);
                }
            }
            return Ok(previous.receipt.clone());
        }
    } else if has_active_rotation(&source.root, &target)? {
        return Err(DatasetError::LocalRecoveryRequired);
    }
    let (http, sync, generation) = source.credentials(&target)?;
    let current = read_password(&sync)?;
    let http_password = if target.username.is_empty() || !secrets::secret_exists(&http) {
        None
    } else {
        Some(read_password(&http)?)
    };
    let pending_slot = format!("{sync}:rotation:{}", id.as_uuid());
    let remote = Remote::bind(
        &target,
        &target,
        binding.config_space_id,
        http_password.as_deref().map(String::as_str),
        Duration::from_secs(20),
    )?;
    let (mut record, next) = if let Some(record) = existing {
        if secrets::entry_tag(&pending_slot).as_deref() != Some(&record.pending_tag) {
            return Err(DatasetError::LocalRecoveryRequired);
        }
        let next = read_password(&pending_slot)?;
        if request
            .new_sync_password
            .as_ref()
            .is_some_and(|value| !same_password(value, &next))
        {
            return Err(DatasetError::OperationIdReused);
        }
        (record, next)
    } else {
        let next = request
            .new_sync_password
            .filter(|value| !value.is_empty() && !same_password(value, &current))
            .ok_or(DatasetError::InvalidRequest)?;
        let verified = remote
            .read_head(binding.dataset_id, &verifier(current.as_bytes()))
            .await?
            .ok_or(DatasetError::RemoteMissing)?;
        if verified.strong_etag.is_none() {
            return Err(DatasetError::ConditionalWriteUnsupported);
        }
        source.check_generation(&target, generation)?;
        write_dataset_credential(&pending_slot, Some(&next))?;
        let pending_tag =
            secrets::entry_tag(&pending_slot).ok_or(DatasetError::LocalRecoveryRequired)?;
        let record = Rotation {
            target: target.clone(),
            config_space_id: binding.config_space_id,
            dataset_id: verified.identity.dataset_id,
            previous: StoredHead::from_head(&verified.head()),
            previous_digest: Sha256::digest(&verified.bytes).into(),
            settings_generation: generation,
            pending_tag,
            promoted_tag: None,
            backup_id: BackupId::new(),
            commit_id: CommitId::new(),
            archive: None,
            head: None,
            receipt: DatasetRotationReceipt {
                operation_id: id,
                status: OperationStatus::InProgress,
                remote: RemoteProgress::NotRequired {},
                backup_id: None,
                error: None,
            },
        };
        file.save(&record)?;
        (record, next)
    };
    let guard = |record: &Rotation| -> Result<(), DatasetError> {
        source.check_generation(&target, record.settings_generation)?;
        if secrets::entry_tag(&pending_slot).as_deref() != Some(&record.pending_tag) {
            return Err(DatasetError::LocalRecoveryRequired);
        }
        Ok(())
    };

    // A prior attempt may have sent either write. Query the exact recorded
    // bytes before allowing another stage. An ambiguous write is never sent again.
    if let Some(dispatch) = record.head.as_ref().filter(|dispatch| dispatch.armed) {
        if !matches!(record.receipt.remote, RemoteProgress::VerifiedHead { .. }) {
            let progress = remote
                .query_publication(id, &dispatch.record, &verifier(next.as_bytes()))
                .await?;
            if !verified(&mut record, &file, progress, true)? {
                return Ok(record.receipt);
            }
        }
    } else {
        guard(&record)?;
        if let Some(dispatch) = record
            .archive
            .as_ref()
            .filter(|dispatch| dispatch.armed && record.receipt.backup_id.is_none())
        {
            let progress = remote
                .query_publication(id, &dispatch.record, &verifier(next.as_bytes()))
                .await?;
            if !verified(&mut record, &file, progress, false)? {
                return Ok(record.receipt);
            }
        }
        let previous = match remote
            .read_head(Some(record.dataset_id), &verifier(current.as_bytes()))
            .await
        {
            Ok(Some(previous)) => previous,
            Err(DatasetError::Unreachable) => return Err(DatasetError::Unreachable),
            Err(error) => return fail(&file, &mut record, error, &pending_slot),
            Ok(None) => {
                return fail(
                    &file,
                    &mut record,
                    DatasetError::RemoteMissing,
                    &pending_slot,
                )
            }
        };
        let prior_digest: [u8; 32] = Sha256::digest(&previous.bytes).into();
        if record.previous.read()? != previous.head() || record.previous_digest != prior_digest {
            return fail(
                &file,
                &mut record,
                DatasetError::RemoteChanged,
                &pending_slot,
            );
        }
        let opened = decrypt_payload(
            current.as_bytes(),
            &previous.bytes,
            PackageKind::SyncHead {},
            Some(record.dataset_id),
        )?;
        archive_then_reseal(
            source,
            &target,
            &remote,
            &file,
            &mut record,
            &pending_slot,
            &current,
            &next,
            previous.head(),
            opened,
        )
        .await?;
        if !matches!(record.receipt.remote, RemoteProgress::VerifiedHead { .. }) {
            return Ok(record.receipt);
        }
    }

    // Reconfirm the exact published object before switching the active slot.
    // If a prior promotion had reached the vault before process exit, the
    // same new value is already active and the receipt can finish idempotently.
    let dispatch = record
        .head
        .as_ref()
        .ok_or(DatasetError::LocalRecoveryRequired)?;
    let progress = remote
        .query_publication(id, &dispatch.record, &verifier(next.as_bytes()))
        .await?;
    if !matches!(progress, RemoteProgress::VerifiedHead { .. }) {
        let successor = if let Ok(Some(head)) = remote
            .read_head(Some(record.dataset_id), &verifier(next.as_bytes()))
            .await
        {
            decrypt_payload(
                next.as_bytes(),
                &head.bytes,
                PackageKind::SyncHead {},
                Some(record.dataset_id),
            )
            .is_ok_and(|payload| {
                payload
                    .dataset
                    .commit
                    .parent_commit_ids
                    .contains(&record.commit_id)
            })
        } else {
            false
        };
        if !successor {
            return recovery(&file, &mut record);
        }
    }
    if source.saved_target()? != target {
        return recovery(&file, &mut record);
    }
    if !same_password(&current, &next) {
        if guard(&record).is_err() || write_dataset_credential(&sync, Some(&next)).is_err() {
            return recovery(&file, &mut record);
        }
    }
    if !read_password(&sync).is_ok_and(|active| same_password(&active, &next)) {
        return recovery(&file, &mut record);
    }
    record.promoted_tag = secrets::entry_tag(&sync);
    if record.promoted_tag.is_none() {
        return recovery(&file, &mut record);
    }
    record.receipt.status = OperationStatus::Completed;
    record.receipt.error = None;
    let result = file.save(&record)?;
    let _ = write_dataset_credential(&pending_slot, None);
    Ok(result)
}

#[allow(clippy::too_many_arguments)]
async fn archive_then_reseal(
    source: &SavedDatasetSource,
    target: &DatasetTarget,
    remote: &Remote,
    file: &RotationFile,
    record: &mut Rotation,
    pending_slot: &str,
    current: &str,
    next: &str,
    prior: RemoteHead,
    mut payload: EncryptedPayload,
) -> Result<(), DatasetError> {
    let guard = |record: &Rotation| -> Result<(), DatasetError> {
        source.check_generation(target, record.settings_generation)?;
        if secrets::entry_tag(pending_slot).as_deref() != Some(&record.pending_tag) {
            return Err(DatasetError::LocalRecoveryRequired);
        }
        Ok(())
    };
    let id = record.receipt.operation_id;
    if record.receipt.backup_id.is_none() {
        // The archive carries the original commit and identical material.
        // It remains readable after the active slot switches to the new passphrase.
        payload.package_kind = PackageKind::Backup {
            backup_id: record.backup_id,
        };
        let backup = remote.prepare_publication(
            id,
            PublicationIntent::Backup(record.backup_id),
            encrypt_payload(next.as_bytes(), &payload)?,
            &verifier(next.as_bytes()),
        )?;
        record.archive = Some(Dispatch {
            record: backup.record().clone(),
            armed: false,
        });
        file.save(record)?;
        let progress = remote
            .publish_checked(backup, &verifier(next.as_bytes()), || {
                guard(record)?;
                record
                    .archive
                    .as_mut()
                    .ok_or(DatasetError::LocalRecoveryRequired)?
                    .armed = true;
                file.save(record).map(|_| ())
            })
            .await;
        match progress {
            Ok(progress) if verified(record, file, progress, false)? => {}
            Ok(_) => return Ok(()),
            Err(error) => {
                fail(file, record, error, pending_slot)?;
                return Ok(());
            }
        }
    }
    payload.package_kind = PackageKind::SyncHead {};
    let commit = &mut payload.dataset.commit;
    commit.parent_commit_ids = vec![commit.commit_id];
    commit.commit_id = record.commit_id;
    commit.operation_id = id;
    commit.created_at = Utc::now();
    commit.generation = commit
        .generation
        .checked_add(1)
        .ok_or(DatasetError::InvalidPackage)?;
    let publication = remote.prepare_publication(
        id,
        PublicationIntent::Head(prior),
        encrypt_payload(next.as_bytes(), &payload)?,
        &verifier(next.as_bytes()),
    )?;
    record.head = Some(Dispatch {
        record: publication.record().clone(),
        armed: false,
    });
    file.save(record)?;
    let progress = remote
        .publish_checked_with(
            publication,
            &verifier(current.as_bytes()),
            &verifier(next.as_bytes()),
            || {
                guard(record)?;
                record
                    .head
                    .as_mut()
                    .ok_or(DatasetError::LocalRecoveryRequired)?
                    .armed = true;
                file.save(record).map(|_| ())
            },
        )
        .await;
    match progress {
        Ok(progress) => {
            verified(record, file, progress, true)?;
        }
        Err(error) => {
            fail(file, record, error, pending_slot)?;
        }
    }
    Ok(())
}

fn read_password(account: &str) -> Result<Zeroizing<String>, DatasetError> {
    secrets::get_secret(account)
        .filter(|value| !value.is_empty())
        .map(Zeroizing::new)
        .ok_or(DatasetError::Locked)
}

fn verified(
    record: &mut Rotation,
    file: &RotationFile,
    progress: RemoteProgress,
    head: bool,
) -> Result<bool, DatasetError> {
    record.receipt.remote = progress;
    match progress {
        RemoteProgress::OutcomeUnknown { .. } => {
            record.receipt.status = OperationStatus::OutcomeUnknown;
            record.receipt.error = Some(DatasetError::OutcomeUnknown);
            file.save(record)?;
            Ok(false)
        }
        RemoteProgress::VerifiedBackup { backup_id, .. } if !head => {
            record.receipt.backup_id = Some(backup_id);
            record.receipt.status = OperationStatus::InProgress;
            record.receipt.error = None;
            file.save(record)?;
            Ok(true)
        }
        RemoteProgress::VerifiedHead { .. } if head => {
            record.receipt.status = OperationStatus::InProgress;
            record.receipt.error = None;
            file.save(record)?;
            Ok(true)
        }
        _ => Err(DatasetError::InvalidPackage),
    }
}

fn fail(
    file: &RotationFile,
    record: &mut Rotation,
    error: DatasetError,
    pending: &str,
) -> Result<DatasetRotationReceipt, DatasetError> {
    record.receipt.status = OperationStatus::Failed;
    if record.receipt.backup_id.is_none() {
        record.receipt.remote = RemoteProgress::NotCommitted {};
    }
    record.receipt.error = Some(error);
    let receipt = file.save(record)?;
    let _ = write_dataset_credential(pending, None);
    Ok(receipt)
}

fn recovery(
    file: &RotationFile,
    record: &mut Rotation,
) -> Result<DatasetRotationReceipt, DatasetError> {
    record.receipt.status = OperationStatus::RecoveryRequired;
    record.receipt.error = Some(DatasetError::LocalRecoveryRequired);
    file.save(record)
}

#[cfg(test)]
use crate::webdav_v2::contract::{ExpectedTarget, BACKUP_DIRECTORY, HEAD_FILENAME};

#[cfg(test)]
#[path = "../../tests/common/webdav_v2.rs"]
#[allow(dead_code)]
mod fixture;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{store::TestConfigDir, webdav_v2::contract::*};

    const OLD: &str = "synthetic-old-rotation-passphrase";
    const NEW: &str = "synthetic-next-rotation-passphrase";

    struct Setup {
        root: TestConfigDir,
        server: fixture::Dav,
        space: ConfigSpaceId,
        dataset: DatasetId,
        original_commit: CommitId,
        row: RevisionId,
    }

    impl Setup {
        async fn new(behavior: fixture::Behavior) -> Self {
            let server = fixture::Dav::start(behavior).await;
            let root = TestConfigDir::new("webdav-v2-passphrase-rotation");
            secrets::set_up_bound_password_test_store();
            let target = server.target();
            let settings = DatasetConfig {
                enabled: true,
                url: target.url.clone(),
                username: target.username.clone(),
                remote_path: target.remote_path.clone(),
            };
            write_private_bytes(
                &root.join(DATASET_SETTINGS_FILE),
                &serde_json::to_vec(&settings).unwrap(),
            )
            .unwrap();
            let (_, sync) = dataset_credential_accounts(&target).unwrap();
            secrets::store_secret(&sync, OLD).unwrap();

            let dataset = DatasetId::new();
            let original_commit = CommitId::new();
            let row = RevisionId::new();
            let payload = EncryptedPayload {
                package_kind: PackageKind::SyncHead {},
                dataset: Dataset {
                    schema_version: SCHEMA_VERSION,
                    required_features: vec![],
                    dataset_id: dataset,
                    commit: Commit {
                        commit_id: original_commit,
                        parent_commit_ids: vec![],
                        generation: 1,
                        operation_id: OperationId::new(),
                        created_at: Utc::now(),
                    },
                    objects: vec![Revision {
                        object: ObjectRef {
                            kind: ObjectKind::Group,
                            id: ObjectId::new(),
                        },
                        revision: row,
                        parent_revisions: vec![],
                        updated_at: Utc::now(),
                        state: RevisionState::Live {
                            payload: ObjectPayload::Record {
                                fields: std::collections::BTreeMap::from([(
                                    "name".into(),
                                    "synthetic group".into(),
                                )]),
                            },
                            references: vec![],
                        },
                    }],
                    memory_order: vec![],
                },
                materials: vec![],
            };
            server.seed_head(encrypt_payload(OLD.as_bytes(), &payload).unwrap());
            Self {
                root,
                server,
                space: ConfigSpaceId::new(),
                dataset,
                original_commit,
                row,
            }
        }

        async fn rotate(
            &self,
            id: OperationId,
            new: Option<&str>,
        ) -> Result<DatasetRotationReceipt, DatasetError> {
            let target = self.server.target();
            let root = self.root.path().to_owned();
            let source = SavedDatasetSource::new(
                root.clone(),
                target.service_id.clone(),
                target.service_instance_id,
            );
            let _serial = OperationStore::lock_root(dataset_operation_root(&root)).await?;
            execute(
                &source,
                LocalBinding {
                    config_space_id: self.space,
                    dataset_id: Some(self.dataset),
                },
                DatasetRotation {
                    expected_target: target,
                    operation_id: id,
                    new_sync_password: new.map(|value| Zeroizing::new(value.to_owned())),
                },
            )
            .await
        }

        fn active_passphrase(&self) -> Zeroizing<String> {
            let (_, sync) = dataset_credential_accounts(&self.server.target()).unwrap();
            read_password(&sync).unwrap()
        }

        async fn verify_completed(&self, receipt: DatasetRotationReceipt) {
            assert_eq!(receipt.status, OperationStatus::Completed);
            assert!(same_password(&self.active_passphrase(), NEW));
            let target = self.server.target();
            let backup_id = receipt.backup_id.unwrap();
            let remote =
                Remote::bind(&target, &target, self.space, None, Duration::from_secs(2)).unwrap();
            let backup = remote
                .read_backup(backup_id, Some(self.dataset), &verifier(NEW.as_bytes()))
                .await
                .unwrap();
            assert_eq!(backup.identity.commit_id, self.original_commit);
            let current = remote
                .read_head(Some(self.dataset), &verifier(NEW.as_bytes()))
                .await
                .unwrap()
                .unwrap();
            let opened = decrypt_payload(
                NEW.as_bytes(),
                &current.bytes,
                PackageKind::SyncHead {},
                Some(self.dataset),
            )
            .unwrap();
            assert_eq!(opened.dataset.objects[0].revision, self.row);
            assert_eq!(
                opened.dataset.commit.parent_commit_ids,
                vec![self.original_commit]
            );
            assert_eq!(opened.dataset.commit.generation, 2);
            assert!(matches!(
                decrypt_payload(
                    OLD.as_bytes(),
                    &current.bytes,
                    PackageKind::SyncHead {},
                    Some(self.dataset)
                ),
                Err(DatasetError::AuthenticationFailed)
            ));
            assert!(!has_active_rotation(self.root.path(), &target).unwrap());
        }
    }

    impl Drop for Setup {
        fn drop(&mut self) {
            secrets::clear_bound_password_test_store();
        }
    }

    #[tokio::test]
    async fn rotation_archives_then_verifies_and_switches_the_vault() {
        let setup = Setup::new(fixture::Behavior::default()).await;
        let id = OperationId::new();
        let receipt = setup.rotate(id, Some(NEW)).await.unwrap();
        setup.verify_completed(receipt).await;
        assert_eq!(
            setup.rotate(id, None).await.unwrap().status,
            OperationStatus::Completed
        );
        assert_eq!(setup.server.head_puts(), 1);
    }

    #[tokio::test]
    async fn ambiguous_archive_and_head_are_reconciled_before_switching() {
        let setup = Setup::new(fixture::Behavior {
            backup_fault: fixture::PutFault::DropAfterStore,
            head_fault: fixture::PutFault::DropAfterStore,
            ..fixture::Behavior::default()
        })
        .await;
        let id = OperationId::new();
        let archive = setup.rotate(id, Some(NEW)).await.unwrap();
        assert_eq!(archive.status, OperationStatus::OutcomeUnknown);
        assert!(matches!(
            archive.remote,
            RemoteProgress::OutcomeUnknown {
                candidate_backup_id: Some(_),
                ..
            }
        ));
        assert_eq!(setup.server.head_puts(), 0);
        assert!(same_password(&setup.active_passphrase(), OLD));
        assert!(matches!(
            setup.rotate(id, Some("wrong-rotation-retry")).await,
            Err(DatasetError::OperationIdReused)
        ));
        let head = setup.rotate(id, None).await.unwrap();
        assert_eq!(head.status, OperationStatus::OutcomeUnknown);
        assert!(matches!(
            head.remote,
            RemoteProgress::OutcomeUnknown {
                candidate_backup_id: None,
                ..
            }
        ));
        assert!(head.backup_id.is_some());
        assert!(same_password(&setup.active_passphrase(), OLD));
        let receipt = setup.rotate(id, None).await.unwrap();
        setup.verify_completed(receipt).await;
        assert_eq!(setup.server.head_puts(), 1);
        let backup_puts = setup
            .server
            .drain_calls()
            .into_iter()
            .filter(|call| {
                call.method == "PUT"
                    && call.path.contains("/backups/")
                    && call.path.ends_with(".a2ssh-v2")
                    && !call.path.contains("probe")
            })
            .count();
        assert_eq!(backup_puts, 1);
    }

    #[tokio::test]
    async fn ordinary_configuration_cannot_replace_saved_passphrase() {
        let setup = Setup::new(fixture::Behavior::default()).await;
        let target = setup.server.target();
        let update = DatasetConfigUpdate {
            enabled: true,
            url: target.url,
            username: target.username,
            remote_path: target.remote_path,
            password: None,
            sync_password: Some(Zeroizing::new(NEW.to_owned())),
            clear_password: false,
            clear_sync_password: false,
        };
        assert!(matches!(
            save_dataset_config(&target.service_id, target.service_instance_id, update).await,
            Err(DatasetError::InvalidRequest)
        ));
        assert!(same_password(&setup.active_passphrase(), OLD));
        assert_eq!(setup.server.head_puts(), 0);
    }

    #[tokio::test]
    async fn legacy_uploads_and_v2_bindings_reject_overlapping_paths() {
        let setup = Setup::new(fixture::Behavior::default()).await;
        let target = setup.server.target();
        let mut legacy = WebDavSyncConfig {
            url: target.url.clone(),
            enabled: true,
            ..WebDavSyncConfig::default()
        };
        ensure_legacy_upload_isolated(&legacy).unwrap();
        legacy.remote_path = "%64ataset-v2/test/backups/synthetic.a2ssh-v2".to_owned();
        assert!(ensure_legacy_upload_isolated(&legacy).is_err());
        write_private_bytes(
            &setup.root.join(DESKTOP_SYNC_CONFIG_FILE),
            &serde_json::to_vec(&legacy).unwrap(),
        )
        .unwrap();
        assert_eq!(
            ensure_dataset_isolated(setup.root.path(), &target),
            Err(DatasetError::TargetChanged)
        );
        assert_eq!(setup.server.head_puts(), 0);
    }

    #[tokio::test]
    async fn weak_validators_leave_old_vault_and_head_unchanged() {
        let setup = Setup::new(fixture::Behavior {
            tags: fixture::Tags::Weak,
            ..fixture::Behavior::default()
        })
        .await;
        let before = setup.server.head_bytes().unwrap();
        assert!(matches!(
            setup.rotate(OperationId::new(), Some(NEW)).await,
            Err(DatasetError::ConditionalWriteUnsupported)
        ));
        assert!(same_password(&setup.active_passphrase(), OLD));
        assert_eq!(setup.server.head_bytes().unwrap(), before);
        assert_eq!(setup.server.head_puts(), 0);
    }

    #[tokio::test]
    async fn retry_finishes_after_vault_promotion_was_already_applied() {
        let setup = Setup::new(fixture::Behavior {
            head_fault: fixture::PutFault::DropAfterStore,
            ..fixture::Behavior::default()
        })
        .await;
        let id = OperationId::new();
        let pending = setup.rotate(id, Some(NEW)).await.unwrap();
        assert_eq!(pending.status, OperationStatus::OutcomeUnknown);
        let target = setup.server.target();
        let path = rotation_directory(setup.root.path(), &target)
            .unwrap()
            .join(format!("{}.json", id.as_uuid()));
        let file = RotationFile(path);
        let mut record = file.read().unwrap().unwrap();
        let remote =
            Remote::bind(&target, &target, setup.space, None, Duration::from_secs(2)).unwrap();
        let dispatch = record.head.as_ref().unwrap();
        let progress = remote
            .query_publication(id, &dispatch.record, &verifier(NEW.as_bytes()))
            .await
            .unwrap();
        assert!(verified(&mut record, &file, progress, true).unwrap());
        // The previous process committed the vault slot and exited before
        // making the receipt terminal. The next one only finishes the record.
        let (_, active) = dataset_credential_accounts(&target).unwrap();
        secrets::store_secret(&active, NEW).unwrap();
        setup
            .verify_completed(setup.rotate(id, None).await.unwrap())
            .await;
        assert_eq!(setup.server.head_puts(), 1);
    }
}
