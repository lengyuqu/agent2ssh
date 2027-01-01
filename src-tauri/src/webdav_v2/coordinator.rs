//! Run V2 against one authorized service and configuration space. Durable
//! records carry only IDs, redacted preconditions, and verified ciphertext.
use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
    time::Duration,
};

use chrono::Utc;
use serde::Serialize;
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use super::{
    contract::*,
    envelope::{decrypt_payload, encrypt_payload, verifier},
    identity::{discover_associations, AssociationClass, ConfirmedAssociation},
    merge::{
        self, Associations, LocalOperations, MaterialComparison, MaterialEvidence, MaterialSource,
        MergeBaseline, MergeInput, MergeOutput, Publication,
    },
    operations::{OperationStore, StoredHead, StoredOperation, StoredPlan},
    remote::{PreparedPublication, PublicationIntent, Remote},
    DatasetService,
};

pub(crate) trait LocalDataset: Send + Sync {
    fn binding(&self, target: &ExpectedTarget) -> Result<LocalBinding, ContractError>;
    /// A local restore can create identity mappings before the first publish.
    /// This ID is a seed, never evidence that the shared head already exists.
    fn seed_dataset(&self, _target: &ExpectedTarget) -> Result<Option<DatasetId>, ContractError> {
        Ok(None)
    }
    fn capture(
        &self,
        target: &ExpectedTarget,
        dataset_id: DatasetId,
        scope: &Scope,
        operation: Operation,
    ) -> Result<LocalCapture, ContractError>;
    fn commit(&self, commit: LocalCommit<'_>) -> Result<(), ContractError>;
    fn committed(
        &self,
        target: &ExpectedTarget,
        operation_id: OperationId,
    ) -> Result<bool, ContractError>;

    fn protect(
        &self,
        _target: &ExpectedTarget,
        _capture: &LocalCapture,
        _operation: Operation,
        _scope: &Scope,
        _dataset: Dataset,
    ) -> Result<(), ContractError> {
        Ok(())
    }

    fn local_history(
        &self,
        _target: &ExpectedTarget,
        _id: DownloadId,
        _scope: &Scope,
    ) -> Result<Option<EncryptedPayload>, ContractError> {
        Ok(None)
    }

    fn history(
        &self,
        _: &ExpectedTarget,
        _: DownloadId,
    ) -> Result<EncryptedPayload, ContractError> {
        Err(ContractError::Unsupported)
    }

    fn plan_restore(
        &self,
        operation: Operation,
        input: MergeInput<'_>,
    ) -> Result<MergeOutput, ContractError> {
        match operation {
            Operation::RestoreMerge => merge::merge_direction(input, true, false),
            _ => Err(ContractError::Unsupported),
        }
    }
}

pub(crate) struct LocalBinding {
    pub config_space_id: ConfigSpaceId,
    pub dataset_id: Option<DatasetId>,
}

pub(crate) struct LocalCapture {
    pub view: LocalView,
    pub baseline_generation: u64,
    pub baseline: MergeBaseline,
    pub associations: Vec<ConfirmedAssociation>,
    pub materials: BTreeMap<SecretHandle, Zeroizing<String>>,
}

pub(crate) struct LocalCommit<'a> {
    pub target: &'a ExpectedTarget,
    pub dataset_id: DatasetId,
    pub operation_id: OperationId,
    pub operation: Operation,
    pub scope: &'a Scope,
    pub binding: &'a PlanBinding,
    pub view: &'a LocalView,
    pub verified_head: Option<CommitId>,
    pub operations: &'a LocalOperations,
    pub materials: &'a BTreeMap<ObjectRef, Zeroizing<String>>,
    pub baseline: Option<&'a MergeBaseline>,
}

pub(crate) trait TargetSource: Send + Sync {
    fn saved_target(&self) -> Result<ExpectedTarget, ContractError>;
    fn connect(&self, expected: &ExpectedTarget) -> Result<TargetSecrets, ContractError>;
    fn check_generation(
        &self,
        expected: &ExpectedTarget,
        generation: [u8; 32],
    ) -> Result<(), ContractError>;
}

pub(crate) struct TargetSecrets {
    pub generation: [u8; 32],
    pub http_password: Option<Zeroizing<String>>,
    pub sync_password: Zeroizing<String>,
}

pub(crate) struct DatasetCoordinator<T, L> {
    source: T,
    local: L,
    store: OperationStore,
}

struct Connection {
    target: ExpectedTarget,
    remote: Remote,
    secrets: TargetSecrets,
    binding: LocalBinding,
}

struct Observation {
    connection: Connection,
    capture: LocalCapture,
    remote_head: RemoteHead,
    observed_head: Option<Vec<u8>>,
    input: EncryptedPayload,
    history: bool,
    offline: bool,
}

struct PlannedWork {
    output: MergeOutput,
    publication: Option<PreparedPublication>,
    candidate: Option<(CommitId, Option<BackupId>)>,
    safety_backup: Option<(PreparedPublication, BackupId)>,
    binding: PlanBinding,
    local_business_changes: bool,
    local_needed: bool,
}

impl<T: TargetSource, L: LocalDataset> DatasetCoordinator<T, L> {
    pub(crate) fn new(source: T, local: L, operation_root: PathBuf, namespace: String) -> Self {
        Self {
            source,
            local,
            store: OperationStore::new(operation_root, namespace),
        }
    }

    fn connect(&self, target: ExpectedTarget) -> Result<Connection, ContractError> {
        let secrets = self.source.connect(&target)?;
        let binding = self.local.binding(&target)?;
        let remote = Remote::bind(
            &target,
            &target,
            binding.config_space_id,
            secrets.http_password.as_deref().map(String::as_str),
            Duration::from_secs(20),
        )?;
        Ok(Connection {
            target,
            remote,
            secrets,
            binding,
        })
    }

    async fn observe(
        &self,
        request: &PlanRequest,
        initial_dataset: DatasetId,
        seed: Publication,
    ) -> Result<Observation, ContractError> {
        let connection = self.connect(request.expected_target.clone())?;
        let download = request.download_id;
        let expected = match (connection.binding.dataset_id, request.dataset_id) {
            (Some(bound), Some(requested)) if bound != requested => {
                return Err(ContractError::TargetChanged)
            }
            (bound, requested) => bound.or(requested),
        };
        // A local restore is bound to this installation and target. It never
        // reads or advances the remote head, even while replaying an apply.
        if let Some(id) = download {
            if let Some(mut input) =
                self.local
                    .local_history(&connection.target, id, &request.scope)?
            {
                let dataset = input.dataset.dataset_id;
                if expected.is_some_and(|id| id != dataset) {
                    return Err(ContractError::TargetChanged);
                }
                let capture =
                    self.capture(&connection, dataset, &request.scope, request.operation)?;
                merge::restore_retired(&mut input, &capture.view)?;
                self.source
                    .check_generation(&connection.target, connection.secrets.generation)?;
                return Ok(Observation {
                    connection,
                    capture,
                    input,
                    history: true,
                    offline: true,
                    remote_head: RemoteHead::NewTarget,
                    observed_head: None,
                });
            }
        }
        let key = connection.secrets.sync_password.as_bytes();
        let verified = connection
            .remote
            .read_head(expected, &verifier(key))
            .await?;
        let (remote_head, observed_head) = match verified {
            Some(object) => (object.head(), Some(object.bytes)),
            None => (RemoteHead::NewTarget, None),
        };
        let initial_dataset = if observed_head.is_none() {
            self.local
                .seed_dataset(&connection.target)?
                .unwrap_or(initial_dataset)
        } else {
            initial_dataset
        };
        let current = head_payload(
            key,
            observed_head.as_deref(),
            expected,
            initial_dataset,
            seed,
        )?;
        let history = download.is_some();
        let input = if let Some(id) = download {
            let history = self.local.history(&connection.target, id)?;
            history.validate()?;
            if (connection.binding.dataset_id.is_some()
                || !matches!(remote_head, RemoteHead::NewTarget))
                && current.dataset.dataset_id != history.dataset.dataset_id
                || !matches!(history.package_kind, PackageKind::Backup { .. })
            {
                return Err(ContractError::TargetChanged);
            }
            history
        } else {
            current
        };
        let capture = self.capture(
            &connection,
            input.dataset.dataset_id,
            &request.scope,
            request.operation,
        )?;
        self.source
            .check_generation(&connection.target, connection.secrets.generation)?;
        Ok(Observation {
            connection,
            capture,
            remote_head,
            observed_head,
            input,
            history,
            offline: false,
        })
    }

    fn capture(
        &self,
        connection: &Connection,
        dataset_id: DatasetId,
        scope: &Scope,
        operation: Operation,
    ) -> Result<LocalCapture, ContractError> {
        let captured = self
            .local
            .capture(&connection.target, dataset_id, scope, operation)?;
        if captured.view.config_space_id != connection.binding.config_space_id
            || captured.baseline.dataset_id != dataset_id
        {
            return Err(ContractError::TargetChanged);
        }
        captured.view.validate()?;
        Ok(captured)
    }

    fn preview(
        &self,
        record: &StoredPlan,
        observation: &Observation,
        decisions: &[Decision],
        publication: Publication,
    ) -> Result<MergeOutput, ContractError> {
        let operation = record.dto.operation;
        let backup = operation == Operation::CreateBackup;
        let local_dataset = &observation.input.dataset;
        let empty = empty_dataset(
            local_dataset.dataset_id,
            Publication {
                commit_id: synthetic_commit(local_dataset.dataset_id)?,
                ..publication
            },
        );
        let zero_base = MergeBaseline::empty(local_dataset.dataset_id);
        let remote = if backup { &empty } else { local_dataset };
        let base = if backup || observation.history {
            &zero_base
        } else {
            &observation.capture.baseline
        };
        let associations = associations(&observation.capture, remote)?;
        let evidence = if backup {
            BTreeMap::new()
        } else {
            material_evidence(
                &observation.capture,
                &observation.input,
                &associations,
                &record.dto.conflicts,
                decisions,
            )?
        };
        let input = MergeInput {
            base,
            local: &observation.capture.view,
            remote,
            scope: &record.dto.scope,
            associations: &associations,
            material_evidence: &evidence,
            decisions,
            publication,
        };
        match operation {
            Operation::Join | Operation::Sync => merge::merge(input),
            Operation::ReceiveOnly => merge::merge_direction(input, true, false),
            Operation::UploadOnly | Operation::CreateBackup => {
                merge::merge_direction(input, false, true)
            }
            Operation::RestoreMerge | Operation::RestoreReplaceScope => {
                self.local.plan_restore(operation, input)
            }
            Operation::ReplaceRemote => {
                self.replace_remote(input, observation, &record.dto.conflicts)
            }
        }
    }

    fn build_work(
        &self,
        record: &StoredPlan,
        observation: &Observation,
        request: &ApplyRequest,
    ) -> Result<PlannedWork, ContractError> {
        let publication = publication(record, request.operation_id);
        let mut output = self.preview(record, observation, &request.decisions, publication)?;
        let operation = record.dto.operation;
        let backup = operation == Operation::CreateBackup;
        let initialize = matches!(observation.remote_head, RemoteHead::NewTarget)
            && matches!(
                operation,
                Operation::Join | Operation::Sync | Operation::UploadOnly
            )
            && pending(&output.changes) == PendingCounts::default();
        let dataset = output.candidate_remote.take().or_else(|| {
            (backup || initialize).then(|| empty_dataset(record.dto.dataset_id, publication))
        });
        let key = observation.connection.secrets.sync_password.as_bytes();
        let (prepared, candidate) =
            if let Some(mut dataset) = dataset.filter(|_| !observation.history) {
                if backup || matches!(observation.remote_head, RemoteHead::NewTarget) {
                    dataset.commit.parent_commit_ids.clear();
                    dataset.commit.generation = 1;
                }
                let backup_id = backup.then(BackupId::new);
                let (kind, intent) = match backup_id {
                    Some(backup_id) => (
                        PackageKind::Backup { backup_id },
                        PublicationIntent::Backup(backup_id),
                    ),
                    None => (
                        PackageKind::SyncHead {},
                        PublicationIntent::Head(observation.remote_head.clone()),
                    ),
                };
                let candidate = (dataset.commit.commit_id, backup_id);
                let generation = dataset.commit.generation;
                let materials = output
                    .remote_materials
                    .iter()
                    .map(|(&object, &source)| {
                        Ok(SecretMaterial {
                            object,
                            value: source_value(observation, source)?.to_owned(),
                        })
                    })
                    .collect::<Result<Vec<_>, ContractError>>()?;
                let payload = EncryptedPayload {
                    package_kind: kind,
                    dataset,
                    materials,
                };
                let ciphertext = encrypt_payload(key, &payload)?;
                let prepared = observation
                    .connection
                    .remote
                    .prepare_publication(request.operation_id, intent, ciphertext, &verifier(key))?
                    .with_candidate_generation(generation);
                (Some(prepared), Some(candidate))
            } else {
                (None, None)
            };
        let local_business_changes = !backup && has_local_business(&output.local_operations);
        let can_bind = !observation.history
            && !backup
            && (prepared.is_some()
                || matches!(observation.remote_head, RemoteHead::Present { .. }));
        let local_needed = local_business_changes
            || can_bind
                && (observation.connection.binding.dataset_id.is_none()
                    || output.next_baseline != observation.capture.baseline);
        let safety_backup = if prepared.is_some() && operation == Operation::ReplaceRemote {
            let backup_id = BackupId::new();
            let payload = EncryptedPayload {
                package_kind: PackageKind::Backup { backup_id },
                dataset: copy_dataset(&observation.input.dataset),
                materials: observation
                    .input
                    .materials
                    .iter()
                    .map(|row| SecretMaterial {
                        object: row.object,
                        value: row.value.clone(),
                    })
                    .collect(),
            };
            Some((
                observation.connection.remote.prepare_publication(
                    request.operation_id,
                    PublicationIntent::Backup(backup_id),
                    encrypt_payload(key, &payload)?,
                    &verifier(key),
                )?,
                backup_id,
            ))
        } else {
            None
        };
        Ok(PlannedWork {
            output,
            publication: prepared,
            candidate,
            safety_backup,
            binding: record.binding()?,
            local_business_changes,
            local_needed,
        })
    }

    fn recheck_local(
        &self,
        record: &StoredPlan,
        observation: &Observation,
    ) -> Result<(), ContractError> {
        let connection = &observation.connection;
        self.source
            .check_generation(&connection.target, record.settings_generation)?;
        let current = self.local.binding(&connection.target)?;
        if current.config_space_id != connection.binding.config_space_id
            || current.dataset_id != connection.binding.dataset_id
        {
            return Err(ContractError::TargetChanged);
        }
        let now = self.capture(
            connection,
            record.dto.dataset_id,
            &record.dto.scope,
            record.dto.operation,
        )?;
        if now.view.local_generation != record.local_generation
            || now.view.credential_generation != record.credential_generation
            || now.baseline_generation != record.baseline_generation
        {
            return Err(ContractError::PlanStale);
        }
        Ok(())
    }

    fn apply_local(
        &self,
        record: &mut StoredOperation,
        observation: &Observation,
        work: &PlannedWork,
    ) -> Result<(), ContractError> {
        self.recheck_local(&record.plan, observation)?;
        if !record.local_needed {
            return Ok(());
        }
        let verified_head = if observation.history {
            None
        } else {
            match record.receipt.remote {
                RemoteProgress::VerifiedHead { commit_id } => Some(commit_id),
                _ => record.plan.remote.commit_id(),
            }
        };
        let materials = work
            .output
            .local_operations
            .materials
            .iter()
            .map(|(&object, &source)| {
                Ok((
                    object,
                    Zeroizing::new(source_value(observation, source)?.to_owned()),
                ))
            })
            .collect::<Result<BTreeMap<_, _>, ContractError>>()?;
        self.local.commit(LocalCommit {
            target: &observation.connection.target,
            dataset_id: record.plan.dto.dataset_id,
            operation_id: record.request.operation_id,
            operation: record.plan.dto.operation,
            scope: &record.plan.dto.scope,
            binding: &work.binding,
            view: &observation.capture.view,
            verified_head,
            operations: &work.output.local_operations,
            materials: &materials,
            baseline: verified_head.map(|_| &work.output.next_baseline),
        })?;
        Ok(())
    }

    fn finish_local(
        &self,
        record: &mut StoredOperation,
        result: Result<(), ContractError>,
    ) -> Result<CommitReceipt, ContractError> {
        if let Err(error) = result {
            if record.receipt.remote != (RemoteProgress::NotRequired {})
                || error == ContractError::LocalRecoveryRequired
            {
                record.receipt.local = LocalProgress::RecoveryRequired;
                record.receipt.status = OperationStatus::RecoveryRequired;
                record.receipt.error = Some(ContractError::LocalRecoveryRequired);
                receipt_effect(&mut record.receipt);
                self.store.save_operation(record)?;
                return Ok(record.receipt.clone());
            }
            return self.fail(record, error);
        }
        record.receipt.local = if record.local_business_changes {
            LocalProgress::Applied
        } else {
            LocalProgress::NotRequired
        };
        record.receipt.status = if record.receipt.remaining == PendingCounts::default() {
            OperationStatus::Completed
        } else {
            OperationStatus::Partial
        };
        record.receipt.error = None;
        receipt_effect(&mut record.receipt);
        self.store.save_operation(record)?;
        self.store
            .remove_remote_snapshot(record.request.operation_id);
        Ok(record.receipt.clone())
    }

    fn fail(
        &self,
        record: &mut StoredOperation,
        error: ContractError,
    ) -> Result<CommitReceipt, ContractError> {
        if error == ContractError::LocalRecoveryRequired {
            return self.finish_local(record, Err(error));
        }
        record.receipt.status = match error {
            ContractError::ConditionalWriteUnsupported
            | ContractError::Locked
            | ContractError::NeedsCredentials => OperationStatus::Blocked,
            _ => OperationStatus::Failed,
        };
        if record.receipt.remote == (RemoteProgress::Pending {}) {
            record.receipt.remote = record.verified_archive.map_or(
                RemoteProgress::NotCommitted {},
                |(commit_id, backup_id)| RemoteProgress::VerifiedBackup {
                    commit_id,
                    backup_id,
                },
            );
        }
        record.receipt.error = Some(error);
        receipt_effect(&mut record.receipt);
        self.store.save_operation(record)?;
        self.store
            .remove_remote_snapshot(record.request.operation_id);
        Ok(record.receipt.clone())
    }

    fn arm_send(
        &self,
        record: &mut StoredOperation,
        observation: &Observation,
    ) -> Result<(), ContractError> {
        self.recheck_local(&record.plan, observation)?;
        record.send_started = true;
        self.store.save_operation(record)
    }

    fn cancel(&self, record: &mut StoredOperation) -> Result<CommitReceipt, ContractError> {
        record.receipt.status = OperationStatus::Cancelled;
        record.receipt.local = LocalProgress::NotRequired;
        record.receipt.error = None;
        receipt_effect(&mut record.receipt);
        self.store.save_operation(record)?;
        self.store
            .remove_remote_snapshot(record.request.operation_id);
        Ok(record.receipt.clone())
    }

    async fn query(&self, record: &mut StoredOperation) -> Result<CommitReceipt, ContractError> {
        let current = self.source.saved_target()?;
        if !same_saved_target(&record.plan.dto.expected_target, &current) {
            return Err(ContractError::TargetChanged);
        }
        let binding = self.local.binding(&current)?;
        if binding.config_space_id != record.plan.config_space_id {
            return Err(ContractError::TargetChanged);
        }
        if !matches!(
            record.receipt.status,
            OperationStatus::InProgress
                | OperationStatus::OutcomeUnknown
                | OperationStatus::RecoveryRequired
        ) {
            return Ok(record.receipt.clone());
        }
        if binding
            .dataset_id
            .is_some_and(|id| id != record.plan.dto.dataset_id)
        {
            return Err(ContractError::TargetChanged);
        }
        if record.publication.is_some()
            && record.receipt.remote == (RemoteProgress::Pending {})
            && !record.send_started
        {
            record.receipt.remote = record.verified_archive.map_or(
                RemoteProgress::NotCommitted {},
                |(commit_id, backup_id)| RemoteProgress::VerifiedBackup {
                    commit_id,
                    backup_id,
                },
            );
            return self.cancel(record);
        }
        if record.local_needed
            && !matches!(
                record.receipt.remote,
                RemoteProgress::Pending {} | RemoteProgress::OutcomeUnknown { .. }
            )
            && self
                .local
                .committed(&current, record.request.operation_id)?
        {
            return self.finish_local(record, Ok(()));
        }
        let connection = self.connect(current)?;
        if let Some(publication) = record.publication.as_ref().filter(|_| {
            matches!(
                record.receipt.remote,
                RemoteProgress::Pending {} | RemoteProgress::OutcomeUnknown { .. }
            )
        }) {
            // The current saved passphrase can verify the original remote
            // effect. The original generation still governs local replay.
            let key = connection.secrets.sync_password.as_bytes();
            let lookup = connection
                .remote
                .query_publication_with_successor(
                    record.request.operation_id,
                    publication,
                    &verifier(key),
                    &|bytes, dataset_id| {
                        let payload = decrypt_payload(
                            key,
                            bytes,
                            PackageKind::SyncHead {},
                            Some(dataset_id),
                        )?;
                        Ok(payload.dataset.commit)
                    },
                )
                .await?;
            if matches!(lookup.progress, RemoteProgress::OutcomeUnknown { .. }) {
                return self.unknown(record);
            }
            self.source
                .check_generation(&connection.target, connection.secrets.generation)?;
            let binding = self.local.binding(&connection.target)?;
            if binding.config_space_id != record.plan.config_space_id
                || binding
                    .dataset_id
                    .is_some_and(|id| id != record.plan.dto.dataset_id)
            {
                return Err(ContractError::TargetChanged);
            }
            record.receipt.remote = lookup.progress;
            if record.archive_only {
                // This record was persisted before the independent backup.
                // No replacement head was authorized to send.
                return self.cancel(record);
            }
            if lookup.successor && record.local_needed {
                return self.require_replan(record);
            }
            // Refresh the durable state before touching local data.
            record.receipt.status = OperationStatus::InProgress;
            record.receipt.error = None;
            receipt_effect(&mut record.receipt);
            self.store.save_operation(record)?;
        }
        self.resume_local(record, connection).await
    }

    fn unknown(&self, record: &mut StoredOperation) -> Result<CommitReceipt, ContractError> {
        record.receipt.remote = record.pending_publication()?;
        record.receipt.status = OperationStatus::OutcomeUnknown;
        record.receipt.error = Some(ContractError::OutcomeUnknown);
        self.store.save_operation(record)?;
        Ok(record.receipt.clone())
    }

    fn require_replan(&self, record: &mut StoredOperation) -> Result<CommitReceipt, ContractError> {
        // The original upload is proven. A new preview can use the current
        // head, settings, and local baseline without replaying the old plan.
        record.receipt.local = LocalProgress::NotRequired;
        record.receipt.status = OperationStatus::Blocked;
        record.receipt.error = Some(ContractError::PlanStale);
        receipt_effect(&mut record.receipt);
        self.store.save_operation(record)?;
        self.store
            .remove_remote_snapshot(record.request.operation_id);
        Ok(record.receipt.clone())
    }

    async fn resume_local(
        &self,
        record: &mut StoredOperation,
        connection: Connection,
    ) -> Result<CommitReceipt, ContractError> {
        if !record.local_needed {
            return self.finish_local(record, Ok(()));
        }
        if matches!(record.receipt.remote, RemoteProgress::VerifiedHead { .. })
            && connection.secrets.generation != record.plan.settings_generation
        {
            return self.require_replan(record);
        }
        let result = self.replay_local(record, connection).await;
        self.finish_local(record, result)
    }

    async fn replay_local(
        &self,
        record: &mut StoredOperation,
        connection: Connection,
    ) -> Result<(), ContractError> {
        let stored = &record.plan;
        let dataset_id = stored.dto.dataset_id;
        let key = connection.secrets.sync_password.as_bytes();
        let verified = match record.receipt.remote {
            RemoteProgress::VerifiedHead { commit_id } => Some(commit_id),
            RemoteProgress::NotRequired {} => stored.remote.commit_id(),
            _ => return Err(ContractError::LocalRecoveryRequired),
        };
        let local_archive = stored
            .download_id
            .map(|id| {
                self.local
                    .local_history(&connection.target, id, &stored.dto.scope)
            })
            .transpose()?
            .flatten();
        let offline = local_archive.is_some();
        if !offline {
            let remote = connection
                .remote
                .read_head(verified.map(|_| dataset_id), &verifier(key))
                .await?;
            if remote.as_ref().map(|object| object.identity.commit_id) != verified {
                return Err(ContractError::RemoteChanged);
            }
        }
        let observed_head = record
            .observed_head_digest
            .map(|hash| {
                let bytes = self.store.remote_snapshot(record.request.operation_id)?;
                if digest(&bytes) != hash {
                    return Err(ContractError::LocalRecoveryRequired);
                }
                Ok(bytes)
            })
            .transpose()?;
        let history = stored.download_id.is_some();
        let seed = publication(stored, stored.preview_id);
        let mut input = if let Some(archive) = local_archive {
            archive
        } else if let Some(download_id) = stored.download_id {
            self.local.history(&connection.target, download_id)?
        } else {
            head_payload(
                key,
                observed_head.as_deref(),
                Some(dataset_id),
                dataset_id,
                seed,
            )?
        };
        let capture = self.capture(
            &connection,
            dataset_id,
            &stored.dto.scope,
            stored.dto.operation,
        )?;
        if offline {
            merge::restore_retired(&mut input, &capture.view)?;
        }
        let observation = Observation {
            connection,
            capture,
            offline,
            remote_head: stored.binding()?.remote_head,
            observed_head,
            input,
            history,
        };
        self.recheck_local(stored, &observation)?;
        self.check_preview(stored, &observation)?;
        let output = self.preview(
            stored,
            &observation,
            &record.request.decisions,
            publication(stored, record.request.operation_id),
        )?;
        let mut replay_binding = stored.binding()?;
        replay_binding.expected_target.service_instance_id =
            observation.connection.target.service_instance_id;
        let work = PlannedWork {
            output,
            publication: None,
            candidate: record.candidate,
            safety_backup: None,
            binding: replay_binding,
            local_business_changes: record.local_business_changes,
            local_needed: record.local_needed,
        };
        self.apply_local(record, &observation, &work)
    }

    fn check_preview(
        &self,
        stored: &StoredPlan,
        observation: &Observation,
    ) -> Result<(), ContractError> {
        let output = self.preview(
            stored,
            observation,
            &[],
            publication(stored, stored.preview_id),
        )?;
        let current = binding(observation, fingerprint(stored, observation, &output)?);
        let mut planned = stored.binding()?;
        // Only replay of an already admitted operation reaches this method
        // with a new instance. Apply admission checks the original instance.
        planned.expected_target.service_instance_id = current.expected_target.service_instance_id;
        planned.validate_current(&current)
    }

    fn replace_remote(
        &self,
        input: MergeInput<'_>,
        observation: &Observation,
        conflicts: &[Conflict],
    ) -> Result<MergeOutput, ContractError> {
        if matches!(observation.remote_head, RemoteHead::NewTarget) {
            return Err(ContractError::RemoteMissing);
        }
        let current = input.remote;
        let mut desired = EncryptedPayload {
            package_kind: PackageKind::SyncHead {},
            dataset: Dataset {
                objects: input.local.objects.clone(),
                memory_order: input.local.memory_order.clone(),
                ..empty_dataset(
                    current.dataset_id,
                    Publication {
                        commit_id: synthetic_commit(current.dataset_id)?,
                        ..input.publication
                    },
                )
            },
            materials: Vec::new(),
        };
        for row in &desired.dataset.objects {
            if input.scope.0.contains(&row.object.kind)
                && row.material_state() == Some(MaterialState::Present)
            {
                desired.materials.push(SecretMaterial {
                    object: row.object,
                    value: source_value(observation, MaterialSource::Local(row.object))?.to_owned(),
                });
            }
        }
        let mut destination = LocalCapture {
            view: LocalView {
                config_space_id: input.local.config_space_id,
                local_generation: 0,
                credential_generation: 0,
                objects: current.objects.clone(),
                memory_order: current.memory_order.clone(),
                materials: BTreeMap::new(),
            },
            baseline_generation: 0,
            baseline: MergeBaseline::empty(current.dataset_id),
            associations: Vec::new(),
            materials: BTreeMap::new(),
        };
        for row in &current.objects {
            let Some(state) = row.material_state() else {
                continue;
            };
            let state = match state {
                MaterialState::Present => {
                    let handle = SecretHandle::new();
                    let value = source_value(observation, MaterialSource::Remote(row.object))?;
                    destination
                        .materials
                        .insert(handle, Zeroizing::new(value.to_owned()));
                    LocalMaterial::Available(handle)
                }
                MaterialState::Missing => LocalMaterial::Missing,
                MaterialState::Cleared => LocalMaterial::Cleared,
                MaterialState::LocalOnly => LocalMaterial::LocalOnly,
            };
            destination.view.materials.insert(row.object, state);
        }
        let pairs = associations(&destination, &desired.dataset)?;
        let decisions: Vec<_> = input
            .decisions
            .iter()
            .map(|decision| Decision {
                conflict_id: decision.conflict_id,
                choice: reverse_choice(decision.choice),
            })
            .collect();
        let evidence = material_evidence(&destination, &desired, &pairs, conflicts, &decisions)?;
        let mut output = self.local.plan_restore(
            Operation::RestoreReplaceScope,
            MergeInput {
                base: &destination.baseline,
                local: &destination.view,
                remote: &desired.dataset,
                associations: &pairs,
                material_evidence: &evidence,
                decisions: &decisions,
                ..input
            },
        )?;
        let updates = std::mem::take(&mut output.local_operations);
        if has_local_business(&updates) {
            let mut rows: BTreeMap<_, _> = current
                .objects
                .iter()
                .map(|row| (row.object, row.clone()))
                .collect();
            let mut orders: BTreeMap<_, _> = current
                .memory_order
                .iter()
                .map(|order| (order.connection_id, order.clone()))
                .collect();
            for object in updates.associations.keys() {
                rows.remove(object);
                if object.kind == ObjectKind::Connection {
                    orders.remove(&object.id);
                }
            }
            for row in updates.upsert_objects {
                rows.insert(row.object, row);
            }
            for connection in updates.remove_memory_order {
                orders.remove(&connection);
            }
            for order in updates.upsert_memory_order {
                orders.insert(order.connection_id, order);
            }
            for (&object, row) in &rows {
                if row.material_state() == Some(MaterialState::Present) {
                    let source = match updates.materials.get(&object) {
                        Some(MaterialSource::Local(original)) => MaterialSource::Remote(*original),
                        Some(MaterialSource::Remote(original)) => MaterialSource::Local(*original),
                        None => MaterialSource::Remote(object),
                    };
                    output.remote_materials.insert(object, source);
                }
            }
            let candidate = Dataset {
                commit: Commit {
                    commit_id: input.publication.commit_id,
                    parent_commit_ids: vec![current.commit.commit_id],
                    generation: current
                        .commit
                        .generation
                        .checked_add(1)
                        .ok_or(ContractError::InvalidPackage)?,
                    operation_id: input.publication.operation_id,
                    created_at: input.publication.created_at,
                },
                objects: rows.into_values().collect(),
                memory_order: orders.into_values().collect(),
                ..copy_dataset(current)
            };
            candidate.validate()?;
            output.candidate_remote = Some(candidate);
        }
        output.next_baseline = observation.capture.baseline.clone();
        output.changes.published = output.changes.received;
        output.changes.received = 0;
        for conflict in &mut output.conflicts {
            conflict
                .decisions
                .iter_mut()
                .for_each(|choice| *choice = reverse_choice(*choice));
        }
        Ok(output)
    }
}

impl<T: TargetSource, L: LocalDataset> DatasetService for DatasetCoordinator<T, L> {
    async fn plan(&self, request: PlanRequest) -> Result<Plan, ContractError> {
        request.validate()?;
        let _serial = self.store.lock().await?;
        let created_at = Utc::now();
        let initial_dataset = DatasetId::new();
        let seed = Publication {
            commit_id: CommitId::new(),
            operation_id: OperationId::new(),
            created_at,
        };
        let observation = self.observe(&request, initial_dataset, seed).await?;
        let mut stored = StoredPlan {
            dto: Plan {
                plan_id: PlanId::new(),
                operation: request.operation,
                expected_target: observation.connection.target.clone(),
                dataset_id: observation.input.dataset.dataset_id,
                scope: request.scope,
                created_at,
                expires_at: created_at + PLAN_TTL,
                changes: ChangeCounts::default(),
                conflicts: Vec::new(),
            },
            download_id: request.download_id,
            config_space_id: observation.capture.view.config_space_id,
            local_generation: observation.capture.view.local_generation,
            credential_generation: observation.capture.view.credential_generation,
            baseline_generation: observation.capture.baseline_generation,
            remote: StoredHead::from_head(&observation.remote_head),
            settings_generation: observation.connection.secrets.generation,
            fingerprint: [0; 32],
            commit_id: seed.commit_id,
            preview_id: seed.operation_id,
        };
        let output = self.preview(&stored, &observation, &[], seed)?;
        stored.fingerprint = fingerprint(&stored, &observation, &output)?;
        stored.dto.changes = output.changes;
        stored.dto.conflicts = output.conflicts;
        stored.dto.validate()?;
        self.store.save_plan(&stored)?;
        Ok(stored.dto)
    }

    async fn apply(&self, request: ApplyRequest) -> Result<CommitReceipt, ContractError> {
        request.validate()?;
        let _serial = self.store.lock().await?;
        if let Some(mut record) = self.store.operation(request.operation_id)? {
            request.validate_retry(&record.request)?;
            return self.query(&mut record).await;
        }
        let plan = self.store.plan(request.plan_id)?;
        plan.dto.validate_apply(&request, Utc::now())?;
        let expected_dataset = plan.remote.commit_id().map(|_| plan.dto.dataset_id);
        let observation = self
            .observe(
                &PlanRequest {
                    expected_target: plan.dto.expected_target.clone(),
                    dataset_id: expected_dataset,
                    scope: plan.dto.scope.clone(),
                    operation: plan.dto.operation,
                    download_id: plan.download_id,
                },
                plan.dto.dataset_id,
                publication(&plan, plan.preview_id),
            )
            .await?;
        if observation.connection.secrets.generation != plan.settings_generation {
            return Err(ContractError::PlanStale);
        }
        self.check_preview(&plan, &observation)?;
        let mut work = self.build_work(&plan, &observation, &request)?;
        if plan.dto.operation != Operation::CreateBackup
            && (work.local_business_changes || work.publication.is_some())
        {
            self.local
                .protect(
                    &observation.connection.target,
                    &observation.capture,
                    plan.dto.operation,
                    &plan.dto.scope,
                    empty_dataset(
                        plan.dto.dataset_id,
                        publication(&plan, request.operation_id),
                    ),
                )
                .map_err(|_| ContractError::LocalBackupFailed)?;
        }
        self.store.consume_plan(request.plan_id)?;
        let remote = if work.publication.is_some() {
            RemoteProgress::Pending {}
        } else {
            RemoteProgress::NotRequired {}
        };
        let receipt = CommitReceipt {
            operation_id: request.operation_id,
            plan_id: request.plan_id,
            status: OperationStatus::InProgress,
            sync_effect: SyncEffect::Unchanged,
            remote,
            local: if work.local_needed {
                LocalProgress::Pending
            } else {
                LocalProgress::NotRequired
            },
            remaining: pending(&work.output.changes),
            error: None,
        };
        let mut record = StoredOperation {
            request,
            plan,
            publication: work
                .publication
                .as_ref()
                .map(|publication| publication.record().clone()),
            candidate: work.candidate,
            send_started: false,
            archive_only: false,
            verified_archive: None,
            local_needed: work.local_needed,
            local_business_changes: work.local_business_changes,
            observed_head_digest: observation.observed_head.as_deref().map(digest),
            receipt,
        };
        if work.local_needed {
            if let Some(bytes) = &observation.observed_head {
                self.store
                    .save_remote_snapshot(record.request.operation_id, bytes)?;
            }
        }
        if let Some((archive, backup_id)) = work.safety_backup.take() {
            let commit_id = observation.input.dataset.commit.commit_id;
            record.archive_only = true;
            record.publication = Some(archive.record().clone());
            record.candidate = Some((commit_id, Some(backup_id)));
            self.store.save_operation(&record)?;
            let key = observation.connection.secrets.sync_password.as_bytes();
            match observation
                .connection
                .remote
                .publish_checked(archive, &verifier(key), || {
                    self.arm_send(&mut record, &observation)
                })
                .await
            {
                Ok(RemoteProgress::VerifiedBackup { .. }) => {
                    record.verified_archive = Some((commit_id, backup_id))
                }
                Ok(RemoteProgress::OutcomeUnknown { .. }) => return self.unknown(&mut record),
                Ok(_) => return self.fail(&mut record, ContractError::InvalidPackage),
                Err(error) => return self.fail(&mut record, error),
            }
            record.archive_only = false;
            record.send_started = false;
            record.publication = work
                .publication
                .as_ref()
                .map(|publication| publication.record().clone());
            record.candidate = work.candidate;
        }
        self.store.save_operation(&record)?;
        if let Some(publication) = work.publication.take() {
            let key = observation.connection.secrets.sync_password.as_bytes();
            match observation
                .connection
                .remote
                .publish_checked(publication, &verifier(key), || {
                    self.arm_send(&mut record, &observation)
                })
                .await
            {
                Ok(RemoteProgress::OutcomeUnknown { .. }) => return self.unknown(&mut record),
                Ok(progress) => {
                    record.receipt.remote = progress;
                    receipt_effect(&mut record.receipt);
                    self.store.save_operation(&record)?;
                }
                Err(error) => return self.fail(&mut record, error),
            }
        } else if work.local_needed && !observation.offline {
            let remote = &observation.connection.remote;
            let key = observation.connection.secrets.sync_password.as_bytes();
            let current = match remote.read_head(expected_dataset, &verifier(key)).await {
                Ok(current) => current,
                Err(error) => return self.fail(&mut record, error),
            };
            if current
                .as_ref()
                .map_or(RemoteHead::NewTarget, |head| head.head())
                != observation.remote_head
                || current.as_ref().map(|head| digest(&head.bytes)) != record.observed_head_digest
            {
                return self.fail(&mut record, ContractError::RemoteChanged);
            }
        }
        let result = self.apply_local(&mut record, &observation, &work);
        self.finish_local(&mut record, result)
    }

    async fn operation(&self, id: OperationId) -> Result<CommitReceipt, ContractError> {
        let _serial = self.store.lock().await?;
        let mut record = self
            .store
            .operation(id)?
            .ok_or(ContractError::OperationNotFound)?;
        self.query(&mut record).await
    }

    async fn backups(&self) -> Result<super::history::BackupList, ContractError> {
        use super::history::{BackupList, BackupSummary};
        let connection = self.connect(self.source.saved_target()?)?;
        let mut list = BackupList::default();
        let key = connection.secrets.sync_password.as_bytes();
        for backup_id in connection.remote.backup_ids().await? {
            let Some(bytes) = connection.remote.backup_bytes(backup_id).await? else {
                continue;
            };
            match decrypt_payload(
                key,
                &bytes,
                PackageKind::Backup { backup_id },
                connection.binding.dataset_id,
            ) {
                Ok(package) => list.backups.push(BackupSummary {
                    backup_id,
                    created_at: package.dataset.commit.created_at,
                    commit_id: package.dataset.commit.commit_id,
                }),
                Err(
                    ContractError::AuthenticationFailed
                    | ContractError::InvalidPackage
                    | ContractError::TargetChanged,
                ) => list.unavailable += 1,
                Err(error) => return Err(error),
            }
        }
        self.source
            .check_generation(&connection.target, connection.secrets.generation)?;
        list.backups
            .sort_by_key(|row| std::cmp::Reverse((row.created_at, row.backup_id)));
        Ok(list)
    }

    async fn undo(
        &self,
        request: super::history::UndoRequest,
    ) -> Result<super::history::UndoReceipt, ContractError> {
        let _serial = self.store.lock().await?;
        let current = self.source.saved_target()?;
        let operation_id = request.operation_id;
        let record = self
            .store
            .operation(operation_id)?
            .ok_or(ContractError::OperationNotFound)?;
        if request.expected_target != current
            || !same_saved_target(&record.plan.dto.expected_target, &current)
            || self.local.binding(&current)?.config_space_id != record.plan.config_space_id
        {
            return Err(ContractError::TargetChanged);
        }
        if record.receipt.local != LocalProgress::Applied {
            return Err(ContractError::PlanStale);
        }
        super::transaction::undo_checked(operation_id, true)?;
        Ok(super::history::UndoReceipt {
            operation_id,
            undone: true,
        })
    }

    async fn status(&self) -> Result<Status, ContractError> {
        let _serial = self.store.lock().await?;
        let target = match self.source.saved_target() {
            Ok(target) => target,
            Err(ContractError::Unsupported) => return Ok(status(SyncHealth::Unconfigured, None)),
            Err(error) => return Err(error),
        };
        let space = self.local.binding(&target)?;
        let mut records = self.store.operations()?;
        records.retain(|record| {
            record.plan.config_space_id == space.config_space_id
                && same_saved_target(&record.plan.dto.expected_target, &target)
                && space
                    .dataset_id
                    .is_none_or(|id| id == record.plan.dto.dataset_id)
        });
        records.sort_by_key(|record| record.plan.dto.created_at);
        let last = records.last();
        // Do not turn a status poll into a write or an operation recovery.
        // The client can query a specific pending operation explicitly.
        let latest_sync = records.iter().rev().find(|record| {
            is_sync(record.plan.dto.operation)
                && matches!(
                    record.receipt.status,
                    OperationStatus::Completed | OperationStatus::Partial
                )
        });
        if let Some(record) = records.iter().rev().find(|record| {
            matches!(
                record.receipt.status,
                OperationStatus::InProgress
                    | OperationStatus::OutcomeUnknown
                    | OperationStatus::RecoveryRequired
            ) && latest_sync
                .is_none_or(|latest| record.plan.dto.created_at >= latest.plan.dto.created_at)
        }) {
            let recovering = record.receipt.status == OperationStatus::RecoveryRequired;
            let mut result = status(
                if recovering {
                    SyncHealth::RecoveryRequired
                } else {
                    SyncHealth::OutcomeUnknown
                },
                Some(target),
            );
            result.dataset_id = Some(record.plan.dto.dataset_id);
            result.verified_commit_id = known_head(record);
            result.remaining = record.receipt.remaining;
            result.sync_effect = Some(record.receipt.sync_effect);
            result.error = Some(if recovering {
                ContractError::LocalRecoveryRequired
            } else {
                ContractError::OutcomeUnknown
            });
            return Ok(result);
        }
        let scope = last
            .filter(|record| is_sync(record.plan.dto.operation))
            .map(|record| record.plan.dto.scope.clone())
            .unwrap_or_default();
        let seed = Publication {
            commit_id: CommitId::new(),
            operation_id: OperationId::new(),
            created_at: Utc::now(),
        };
        let observation = match self
            .observe(
                &PlanRequest {
                    expected_target: target.clone(),
                    dataset_id: space.dataset_id,
                    scope: scope.clone(),
                    operation: Operation::Sync,
                    download_id: None,
                },
                DatasetId::new(),
                seed,
            )
            .await
        {
            Ok(observation) => observation,
            Err(error) => {
                let state = match error {
                    ContractError::Locked => SyncHealth::Locked,
                    ContractError::NeedsCredentials => SyncHealth::NeedsCredentials,
                    ContractError::TargetChanged | ContractError::RemoteMissing => {
                        SyncHealth::TargetChanged
                    }
                    ContractError::LocalRecoveryRequired => SyncHealth::RecoveryRequired,
                    ContractError::Unsupported
                    | ContractError::UnsupportedFeature
                    | ContractError::UnsupportedSchema => SyncHealth::Unsupported,
                    _ => return Err(error),
                };
                let mut result = status(state, Some(target));
                result.error = Some(error);
                result.dataset_id = space.dataset_id;
                return Ok(result);
            }
        };
        let remote = &observation.input.dataset;
        let associations = associations(&observation.capture, remote)?;
        let evidence = material_evidence(
            &observation.capture,
            &observation.input,
            &associations,
            &[],
            &[],
        )?;
        let output = merge::merge(MergeInput {
            base: &observation.capture.baseline,
            local: &observation.capture.view,
            remote,
            scope: &scope,
            associations: &associations,
            material_evidence: &evidence,
            decisions: &[],
            publication: seed,
        })?;
        let changes = output.changes;
        let remaining = pending(&changes);
        let verified_commit_id = StoredHead::from_head(&observation.remote_head).commit_id();
        let state = match (remaining, changes.published > 0, changes.received > 0) {
            (pending, publish, receive)
                if pending != PendingCounts::default() && (publish || receive) =>
            {
                SyncHealth::Partial
            }
            (PendingCounts { conflicts: 1.., .. }, _, _) => SyncHealth::Conflict,
            (
                PendingCounts {
                    needs_credentials: 1..,
                    ..
                },
                _,
                _,
            ) => SyncHealth::NeedsCredentials,
            (_, true, _) => SyncHealth::LocalAhead,
            (_, false, true) => SyncHealth::RemoteAhead,
            _ if verified_commit_id.is_none() || space.dataset_id.is_none() => {
                SyncHealth::LocalAhead
            }
            _ => SyncHealth::InSync,
        };
        let result = Status {
            state,
            expected_target: Some(target),
            dataset_id: verified_commit_id.map(|_| remote.dataset_id),
            verified_commit_id,
            sync_effect: last.map(|record| record.receipt.sync_effect),
            remaining,
            error: None,
        };
        result.validate()?;
        Ok(result)
    }
}

fn empty_dataset(dataset_id: DatasetId, publication: Publication) -> Dataset {
    Dataset {
        schema_version: SCHEMA_VERSION,
        required_features: vec!["object-revisions.v1".into(), "portable-material.v1".into()],
        dataset_id,
        commit: Commit {
            commit_id: publication.commit_id,
            parent_commit_ids: Vec::new(),
            generation: 1,
            operation_id: publication.operation_id,
            created_at: publication.created_at,
        },
        objects: Vec::new(),
        memory_order: Vec::new(),
    }
}

/// The empty planning dataset has a synthetic, independent commit ID. The
/// generated head must never use that synthetic parent or an existing ID.
fn head_payload(
    key: &[u8],
    bytes: Option<&[u8]>,
    expected: Option<DatasetId>,
    dataset: DatasetId,
    seed: Publication,
) -> Result<EncryptedPayload, ContractError> {
    match bytes {
        Some(bytes) => decrypt_payload(key, bytes, PackageKind::SyncHead {}, expected),
        None => Ok(EncryptedPayload {
            package_kind: PackageKind::SyncHead {},
            dataset: empty_dataset(
                dataset,
                Publication {
                    commit_id: synthetic_commit(dataset)?,
                    ..seed
                },
            ),
            materials: Vec::new(),
        }),
    }
}

fn synthetic_commit(dataset: DatasetId) -> Result<CommitId, ContractError> {
    CommitId::try_from(super::identity::stable_id("unbound-empty-head", &dataset))
}

fn publication(stored: &StoredPlan, operation_id: OperationId) -> Publication {
    Publication {
        commit_id: stored.commit_id,
        operation_id,
        created_at: stored.dto.created_at,
    }
}

fn digest(bytes: &[u8]) -> [u8; 32] {
    Sha256::digest(bytes).into()
}

fn fingerprint(
    plan: &StoredPlan,
    observation: &Observation,
    output: &MergeOutput,
) -> Result<[u8; 32], ContractError> {
    fn rows(objects: &[Revision]) -> Vec<impl Serialize + '_> {
        let mut keys: Vec<_> = objects
            .iter()
            .map(|row| (row.object, row.revision, &row.parent_revisions, &row.state))
            .collect();
        keys.sort_by_key(|row| row.0);
        keys
    }
    fn visibility(material: &LocalMaterial) -> u8 {
        match material {
            LocalMaterial::Available(_) => 0,
            LocalMaterial::Cleared => 1,
            LocalMaterial::Missing => 2,
            LocalMaterial::LocalOnly => 3,
            LocalMaterial::Locked => 4,
            LocalMaterial::Unreadable => 5,
        }
    }
    let view = &observation.capture.view;
    let inputs = (
        &plan.dto.operation,
        &plan.dto.scope,
        plan.download_id,
        plan.dto.dataset_id,
        &observation.capture.baseline,
        rows(&view.objects),
        &view.memory_order,
        view.materials
            .iter()
            .map(|(object, state)| (object, visibility(state)))
            .collect::<Vec<_>>(),
        observation.observed_head.as_deref().map(digest),
        rows(&observation.input.dataset.objects),
        &observation.input.dataset.memory_order,
        &observation.input.dataset.commit,
    );
    let results = (
        output.changes,
        &output.conflicts,
        rows(&output.local_operations.upsert_objects),
        &output.local_operations.upsert_memory_order,
        &output.local_operations.remove_memory_order,
        output
            .local_operations
            .associations
            .iter()
            .collect::<Vec<_>>(),
        output
            .candidate_remote
            .as_ref()
            .map(|dataset| (rows(&dataset.objects), &dataset.memory_order)),
    );
    serde_json::to_vec(&(inputs, results))
        .map(|bytes| digest(&bytes))
        .map_err(|_| ContractError::InvalidPackage)
}

fn binding(observation: &Observation, plan_fingerprint: [u8; 32]) -> PlanBinding {
    PlanBinding {
        expected_target: observation.connection.target.clone(),
        config_space_id: observation.capture.view.config_space_id,
        local_generation: observation.capture.view.local_generation,
        credential_generation: observation.capture.view.credential_generation,
        baseline_generation: observation.capture.baseline_generation,
        remote_head: observation.remote_head.clone(),
        plan_fingerprint,
    }
}

fn same_saved_target(left: &ExpectedTarget, right: &ExpectedTarget) -> bool {
    let mut prior = left.clone();
    prior.service_instance_id = right.service_instance_id;
    prior == *right
}

fn is_sync(operation: Operation) -> bool {
    matches!(
        operation,
        Operation::Join
            | Operation::Sync
            | Operation::ReceiveOnly
            | Operation::UploadOnly
            | Operation::ReplaceRemote
    )
}

fn has_local_business(operations: &LocalOperations) -> bool {
    !operations.upsert_objects.is_empty()
        || !operations.upsert_memory_order.is_empty()
        || !operations.remove_memory_order.is_empty()
        || !operations.associations.is_empty()
}

fn pending(changes: &ChangeCounts) -> PendingCounts {
    PendingCounts {
        conflicts: changes.conflicts,
        needs_credentials: changes.needs_credentials,
        needs_confirmation: changes.needs_confirmation,
    }
}

fn receipt_effect(receipt: &mut CommitReceipt) {
    let uploaded = matches!(
        receipt.remote,
        RemoteProgress::VerifiedHead { .. } | RemoteProgress::VerifiedBackup { .. }
    );
    receipt.sync_effect = match (uploaded, receipt.local == LocalProgress::Applied) {
        (false, false) => SyncEffect::Unchanged,
        (true, false) => SyncEffect::Uploaded,
        (false, true) => SyncEffect::Received,
        (true, true) => SyncEffect::Merged,
    };
}

fn known_head(record: &StoredOperation) -> Option<CommitId> {
    match record.receipt.remote {
        RemoteProgress::VerifiedHead { commit_id } => Some(commit_id),
        _ => record.plan.remote.commit_id(),
    }
}

fn status(state: SyncHealth, target: Option<ExpectedTarget>) -> Status {
    Status {
        state,
        expected_target: target,
        dataset_id: None,
        verified_commit_id: None,
        sync_effect: None,
        remaining: PendingCounts::default(),
        error: None,
    }
}

fn associations(capture: &LocalCapture, remote: &Dataset) -> Result<Associations, ContractError> {
    let view = &capture.view;
    let rows = discover_associations(
        remote.dataset_id,
        &view.objects,
        remote.dataset_id,
        &remote.objects,
        &capture.associations,
    )?;
    let local_ids: BTreeSet<_> = view.objects.iter().map(|row| row.object).collect();
    let remote_ids: BTreeSet<_> = remote.objects.iter().map(|row| row.object).collect();
    let mut associations = Associations::default();
    let mut matches = BTreeMap::<ObjectRef, Vec<ObjectRef>>::new();
    for row in rows {
        let (Some(left), Some(right)) = (row.left, row.right) else {
            continue;
        };
        if left == right || local_ids.contains(&right) || remote_ids.contains(&left) {
            continue;
        }
        match row.classification {
            AssociationClass::Match => matches.entry(left).or_default().push(right),
            AssociationClass::Candidate => {
                let same_group = left.kind == ObjectKind::Group
                    && view
                        .objects
                        .iter()
                        .find(|row| row.object == left)
                        .map(|row| &row.state)
                        == remote
                            .objects
                            .iter()
                            .find(|row| row.object == right)
                            .map(|row| &row.state);
                if same_group {
                    matches.entry(left).or_default().push(right);
                } else {
                    associations.candidates.entry(left).or_default().push(right);
                }
            }
            _ => {}
        }
    }
    let mut counts = BTreeMap::<ObjectRef, usize>::new();
    for right in matches
        .values()
        .flatten()
        .chain(associations.candidates.values().flatten())
    {
        *counts.entry(*right).or_default() += 1;
    }
    for (left, targets) in matches {
        if let [right] = targets.as_slice() {
            if counts[right] == 1 && !associations.candidates.contains_key(&left) {
                associations.confirmed.insert(left, *right);
                continue;
            }
        }
        associations
            .candidates
            .entry(left)
            .or_default()
            .extend(targets);
    }
    Ok(associations)
}

fn source_value(observation: &Observation, source: MaterialSource) -> Result<&str, ContractError> {
    match source {
        MaterialSource::Local(object) => match observation.capture.view.materials.get(&object) {
            Some(LocalMaterial::Available(handle)) => observation
                .capture
                .materials
                .get(handle)
                .map(|value| value.as_str())
                .ok_or(ContractError::NeedsCredentials),
            Some(LocalMaterial::Locked) => Err(ContractError::Locked),
            _ => Err(ContractError::NeedsCredentials),
        },
        MaterialSource::Remote(object) => observation
            .input
            .materials
            .iter()
            .find(|row| row.object == object)
            .map(|row| row.value.as_str())
            .ok_or(ContractError::InvalidPackage),
    }
}

fn material_evidence(
    capture: &LocalCapture,
    remote: &EncryptedPayload,
    associations: &Associations,
    conflicts: &[Conflict],
    decisions: &[Decision],
) -> Result<BTreeMap<ObjectRef, MaterialEvidence>, ContractError> {
    // G2 verifies the exact revision IDs again when consuming this evidence.
    use subtle::ConstantTimeEq;
    let remote_rows: BTreeMap<_, _> = remote
        .dataset
        .objects
        .iter()
        .map(|row| (row.object, row))
        .collect();
    let remote_values: BTreeMap<_, _> = remote
        .materials
        .iter()
        .map(|row| (row.object, row.value.as_bytes()))
        .collect();
    let conflict_objects: BTreeMap<_, _> = conflicts
        .iter()
        .map(|row| (row.conflict_id, row.object))
        .collect();
    let mut canonical = associations.confirmed.clone();
    for decision in decisions {
        if let DecisionChoice::Associate { target } = decision.choice {
            if let Some(&original) = conflict_objects.get(&decision.conflict_id) {
                canonical.insert(original, target);
            }
        }
    }
    let credential_slot = |row: &Revision| match &row.state {
        RevisionState::Live {
            payload: ObjectPayload::Credential { owner, purpose, .. },
            ..
        } => Some((*owner, purpose.clone())),
        _ => None,
    };
    let remote_credentials: BTreeMap<_, _> = remote
        .dataset
        .objects
        .iter()
        .filter_map(|row| Some((credential_slot(row)?, row.object)))
        .collect();
    let mut evidence = BTreeMap::new();
    for local in &capture.view.objects {
        let Some(LocalMaterial::Available(handle)) = capture.view.materials.get(&local.object)
        else {
            continue;
        };
        let Some(value) = capture.materials.get(handle) else {
            continue;
        };
        let target = canonical
            .get(&local.object)
            .copied()
            .or_else(|| {
                let (owner, purpose) = credential_slot(local)?;
                let remote_owner = canonical.get(&owner)?;
                remote_credentials.get(&(*remote_owner, purpose)).copied()
            })
            .unwrap_or(local.object);
        if let (Some(other), Some(secret)) = (remote_rows.get(&target), remote_values.get(&target))
        {
            let equal = bool::from(value.as_bytes().ct_eq(secret));
            evidence.insert(
                target,
                MaterialEvidence {
                    local_remote: Some(MaterialComparison {
                        first: local.revision,
                        second: other.revision,
                        equal,
                    }),
                    ..MaterialEvidence::default()
                },
            );
        }
    }
    Ok(evidence)
}

fn copy_dataset(dataset: &Dataset) -> Dataset {
    Dataset {
        schema_version: dataset.schema_version,
        required_features: dataset.required_features.clone(),
        dataset_id: dataset.dataset_id,
        commit: dataset.commit.clone(),
        objects: dataset.objects.clone(),
        memory_order: dataset.memory_order.clone(),
    }
}

fn reverse_choice(choice: DecisionChoice) -> DecisionChoice {
    match choice {
        DecisionChoice::KeepLocal {} => DecisionChoice::UseRemote {},
        DecisionChoice::UseRemote {} => DecisionChoice::KeepLocal {},
        other => other,
    }
}

#[cfg(test)]
#[path = "../../tests/common/webdav_v2_coordinator_cases.rs"]
mod tests;
