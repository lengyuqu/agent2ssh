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
    if record.head.as_ref().is_some_and(|dispatch| dispatch.armed) {
        if !matches!(record.receipt.remote, RemoteProgress::VerifiedHead { .. }) {
            let progress = remote
                .query_publication(
                    id,
                    &record.head.as_ref().unwrap().record,
                    &verifier(next.as_bytes()),
                )
                .await?;
            if !verified(&mut record, &file, progress, true)? {
                return Ok(record.receipt);
            }
        }
    } else {
        guard(&record)?;
        if record
            .archive
            .as_ref()
            .is_some_and(|dispatch| dispatch.armed)
            && record.receipt.backup_id.is_none()
        {
            let progress = remote
                .query_publication(
                    id,
                    &record.archive.as_ref().unwrap().record,
                    &verifier(next.as_bytes()),
                )
                .await?;
            if !verified(&mut record, &file, progress, false)? {
                return Ok(record.receipt);
            }
        }
        let previous = remote
            .read_head(Some(record.dataset_id), &verifier(current.as_bytes()))
            .await?
            .ok_or(DatasetError::RemoteMissing)?;
        let prior_digest: [u8; 32] = Sha256::digest(&previous.bytes).into();
        if record.previous.read()? != previous.head() || record.previous_digest != prior_digest {
            return fail(
                &file,
                &mut record,
                DatasetError::RemoteChanged,
                &pending_slot,
            );
        }
        let mut opened = decrypt_payload(
            current.as_bytes(),
            &previous.bytes,
            PackageKind::SyncHead {},
            Some(record.dataset_id),
        )?;
        opened = archive_then_reseal(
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
        // No additional use of the archive's decrypted material.
        drop(opened);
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
        return recovery(&file, &mut record);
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
) -> Result<EncryptedPayload, DatasetError> {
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
            Ok(_) => return Ok(payload),
            Err(error) => {
                fail(file, record, error, pending_slot)?;
                return Ok(payload);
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
    Ok(payload)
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
