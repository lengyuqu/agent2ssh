//! Coordinator through real V2 encryption and HTTP against an isolated
//! WebDAV fixture. The parent G3 exercise supplies real local transactions.
use std::{
    path::Path,
    sync::{Arc, Mutex},
};

use super::*;

#[path = "webdav_v2.rs"]
#[allow(dead_code)]
mod fixture;
use fixture::{Behavior, Dav, PutFault};

const PASSPHRASE: &str = "synthetic-v2-coordinator-password";

#[derive(Clone)]
struct Saved(Arc<Mutex<(ExpectedTarget, [u8; 32])>>);

impl Saved {
    fn new(target: ExpectedTarget) -> Self {
        Self(Arc::new(Mutex::new((target, [0; 32]))))
    }
}

impl TargetSource for Saved {
    fn saved_target(&self) -> Result<ExpectedTarget, ContractError> {
        Ok(self.0.lock().unwrap().0.clone())
    }

    fn connect(&self, expected: &ExpectedTarget) -> Result<TargetSecrets, ContractError> {
        let current = self.0.lock().unwrap();
        if *expected != current.0 {
            return Err(ContractError::TargetChanged);
        }
        Ok(TargetSecrets {
            generation: current.1,
            http_password: None,
            sync_password: Zeroizing::new(PASSPHRASE.to_owned()),
        })
    }

    fn check_generation(
        &self,
        expected: &ExpectedTarget,
        generation: [u8; 32],
    ) -> Result<(), ContractError> {
        let secrets = self.connect(expected)?;
        if secrets.generation != generation {
            return Err(ContractError::PlanStale);
        }
        Ok(())
    }
}

struct Device {
    id: ConfigSpaceId,
    dataset: Option<DatasetId>,
    rows: BTreeMap<ObjectRef, Revision>,
    baseline: Option<MergeBaseline>,
    generation: u64,
    applied: BTreeSet<OperationId>,
    fail_commit: bool,
    secrets: BTreeMap<ObjectRef, Zeroizing<String>>,
}

#[derive(Clone)]
struct Local(Arc<Mutex<Device>>);

impl Local {
    fn new(rows: impl IntoIterator<Item = Revision>) -> Self {
        Self(Arc::new(Mutex::new(Device {
            id: ConfigSpaceId::new(),
            dataset: None,
            rows: rows.into_iter().map(|row| (row.object, row)).collect(),
            baseline: None,
            generation: 0,
            applied: BTreeSet::new(),
            fail_commit: false,
            secrets: BTreeMap::new(),
        })))
    }

    fn add(&self, row: Revision) {
        let mut local = self.0.lock().unwrap();
        local.rows.insert(row.object, row);
        local.generation += 1;
    }

    fn credential(&self, row: Revision, secret: &str) {
        let mut local = self.0.lock().unwrap();
        local
            .secrets
            .insert(row.object, Zeroizing::new(secret.to_owned()));
        local.rows.insert(row.object, row);
        local.generation += 1;
    }
}

impl LocalDataset for Local {
    fn binding(&self, _: &ExpectedTarget) -> Result<LocalBinding, ContractError> {
        let state = self.0.lock().unwrap();
        Ok(LocalBinding {
            config_space_id: state.id,
            dataset_id: state.dataset,
        })
    }

    fn capture(
        &self,
        _: &ExpectedTarget,
        id: DatasetId,
        _: &Scope,
        _: Operation,
    ) -> Result<LocalCapture, ContractError> {
        let state = self.0.lock().unwrap();
        let mut handles = BTreeMap::new();
        let mut materials = BTreeMap::new();
        for (&object, value) in &state.secrets {
            let handle = SecretHandle::new();
            handles.insert(object, LocalMaterial::Available(handle));
            materials.insert(handle, value.clone());
        }
        Ok(LocalCapture {
            view: LocalView {
                config_space_id: state.id,
                local_generation: state.generation,
                credential_generation: 0,
                objects: state.rows.values().cloned().collect(),
                memory_order: Vec::new(),
                materials: handles,
            },
            baseline_generation: state.generation,
            baseline: state
                .baseline
                .clone()
                .unwrap_or_else(|| MergeBaseline::empty(id)),
            associations: Vec::new(),
            materials,
        })
    }

    fn commit(&self, commit: LocalCommit<'_>) -> Result<(), ContractError> {
        let mut state = self.0.lock().unwrap();
        if std::mem::take(&mut state.fail_commit) {
            return Err(ContractError::LocalRecoveryRequired);
        }
        if commit.binding.local_generation != state.generation {
            return Err(ContractError::PlanStale);
        }
        for key in commit.operations.associations.keys() {
            state.rows.remove(key);
            state.secrets.remove(key);
        }
        for row in &commit.operations.upsert_objects {
            state.rows.insert(row.object, row.clone());
        }
        state.secrets.extend(commit.materials.clone());
        if let Some(baseline) = commit.baseline {
            state.baseline = Some(baseline.clone());
            state.dataset = Some(commit.dataset_id);
        }
        state.generation += 1;
        state.applied.insert(commit.operation_id);
        Ok(())
    }

    fn committed(&self, _: &ExpectedTarget, id: OperationId) -> Result<bool, ContractError> {
        Ok(self.0.lock().unwrap().applied.contains(&id))
    }

    fn plan_restore(
        &self,
        _: Operation,
        input: MergeInput<'_>,
    ) -> Result<MergeOutput, ContractError> {
        // G3 supplies restore::plan for the scoped tombstone policy. This
        // double makes the replacement transport exercise independent.
        merge::merge_direction(input, true, false)
    }
}

fn group(name: &str) -> Revision {
    Revision {
        object: ObjectRef {
            kind: ObjectKind::Group,
            id: ObjectId::new(),
        },
        revision: RevisionId::new(),
        parent_revisions: vec![],
        updated_at: Utc::now(),
        state: RevisionState::Live {
            payload: ObjectPayload::Record {
                fields: BTreeMap::from([
                    ("name".to_owned(), name.into()),
                    ("color".to_owned(), "#4A6CF7".into()),
                    ("sortOrder".to_owned(), 0.into()),
                ]),
            },
            references: Vec::new(),
        },
    }
}

fn host(name: &str) -> Revision {
    Revision {
        object: ObjectRef {
            kind: ObjectKind::Connection,
            id: ObjectId::new(),
        },
        revision: RevisionId::new(),
        parent_revisions: vec![],
        updated_at: Utc::now(),
        state: RevisionState::Live {
            payload: ObjectPayload::Record {
                fields: BTreeMap::from([
                    ("alias".to_owned(), name.into()),
                    ("protocol".to_owned(), "ssh".into()),
                    ("address".to_owned(), "192.0.2.15".into()),
                    ("port".to_owned(), 22.into()),
                    ("loginAccount".to_owned(), "synthetic".into()),
                    ("epoch".to_owned(), uuid::Uuid::new_v4().to_string().into()),
                ]),
            },
            references: Vec::new(),
        },
    }
}

fn credential(owner: ObjectRef) -> Revision {
    Revision {
        object: ObjectRef {
            kind: ObjectKind::Credential,
            id: ObjectId::new(),
        },
        revision: RevisionId::new(),
        parent_revisions: vec![],
        updated_at: Utc::now(),
        state: RevisionState::Live {
            payload: ObjectPayload::Credential {
                owner,
                purpose: CredentialPurpose::SshLogin {},
                material_state: MaterialState::Present,
            },
            references: Vec::new(),
        },
    }
}

fn coordinator(root: &Path, target: Saved, local: Local) -> DatasetCoordinator<Saved, Local> {
    DatasetCoordinator::new(target, local, root.join("operations"), "subject".to_owned())
}

fn plan(target: &ExpectedTarget, operation: Operation) -> PlanRequest {
    PlanRequest {
        expected_target: target.clone(),
        operation,
        scope: Scope(vec![ObjectKind::Group]),
        dataset_id: None,
        download_id: None,
    }
}

fn apply(plan: &Plan) -> ApplyRequest {
    ApplyRequest {
        plan_id: plan.plan_id,
        operation_id: OperationId::new(),
        confirmed_scope: plan.scope.clone(),
        decisions: Vec::new(),
    }
}

#[tokio::test]
async fn bootstrap_receive_noop_and_independent_backup() {
    let server = Dav::start(Behavior::default()).await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let local_a = Local::new([group("Default"), group("Source")]);
    let local_b = Local::new([group("Default")]);
    let left = coordinator(a.path(), saved.clone(), local_a.clone());
    let right = coordinator(b.path(), saved.clone(), local_b.clone());

    let first_plan = left.plan(plan(&target, Operation::Join)).await.unwrap();
    assert_eq!(server.head_puts(), 0);
    let first_request = apply(&first_plan);
    let receipt = left.apply(first_request.clone()).await.unwrap();
    assert_eq!(receipt.status, OperationStatus::Completed);
    assert_eq!(receipt.sync_effect, SyncEffect::Uploaded);
    assert_eq!(
        local_a.0.lock().unwrap().dataset,
        Some(first_plan.dataset_id)
    );
    assert_eq!(left.apply(first_request).await.unwrap(), receipt);
    assert_eq!(server.head_puts(), 1);

    let right_plan = right
        .plan(plan(&target, Operation::ReceiveOnly))
        .await
        .unwrap();
    assert!(right_plan.conflicts.is_empty());
    server.drain_calls();
    let receipt = right.apply(apply(&right_plan)).await.unwrap();
    assert_eq!(receipt.status, OperationStatus::Completed);
    assert_eq!(receipt.sync_effect, SyncEffect::Received);
    assert_eq!(local_b.0.lock().unwrap().rows.len(), 2);
    assert!(!server.drain_calls().iter().any(|call| call.method == "PUT"));

    let next = right.plan(plan(&target, Operation::Sync)).await.unwrap();
    let receipt = right.apply(apply(&next)).await.unwrap();
    assert_eq!(receipt.sync_effect, SyncEffect::Unchanged);
    assert!(!server.drain_calls().iter().any(|call| call.method == "PUT"));
    assert_eq!(right.status().await.unwrap().state, SyncHealth::InSync);

    let unchanged_head = server.head_bytes().unwrap();
    let backup = left
        .plan(plan(&target, Operation::CreateBackup))
        .await
        .unwrap();
    let receipt = left.apply(apply(&backup)).await.unwrap();
    assert!(matches!(
        receipt.remote,
        RemoteProgress::VerifiedBackup { .. }
    ));
    assert_eq!(receipt.sync_effect, SyncEffect::Uploaded);
    assert_eq!(server.head_bytes().unwrap(), unchanged_head);
}

#[tokio::test]
async fn lost_reply_queries_once_across_restart_without_overwriting_local_edits() {
    let server = Dav::start(Behavior {
        head_fault: PutFault::DropAfterStore,
        ..Behavior::default()
    })
    .await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let directory = tempfile::tempdir().unwrap();
    let local = Local::new([group("Source")]);
    let first = coordinator(directory.path(), saved.clone(), local.clone());
    let preview = first.plan(plan(&target, Operation::Sync)).await.unwrap();
    let request = apply(&preview);
    let receipt = first.apply(request.clone()).await.unwrap();
    assert_eq!(receipt.status, OperationStatus::OutcomeUnknown);
    assert_eq!(local.0.lock().unwrap().dataset, None);
    drop(first);

    let orphan = group("Local edit while disconnected");
    let orphan_id = orphan.object;
    local.add(orphan);
    saved.0.lock().unwrap().0.service_instance_id = ServiceInstanceId::new();
    let restarted = coordinator(directory.path(), saved, local.clone());
    let receipt = restarted.operation(request.operation_id).await.unwrap();
    assert_eq!(receipt.status, OperationStatus::RecoveryRequired);
    assert_eq!(receipt.sync_effect, SyncEffect::Uploaded);
    assert!(local.0.lock().unwrap().rows.contains_key(&orphan_id));
    assert_eq!(local.0.lock().unwrap().dataset, None);
    assert_eq!(server.head_puts(), 1);
    let mut altered = request.clone();
    altered.plan_id = PlanId::new();
    assert_eq!(
        restarted.apply(altered).await,
        Err(ContractError::OperationIdReused)
    );
    assert_eq!(restarted.apply(request).await.unwrap(), receipt);
    assert_eq!(server.head_puts(), 1);
}

#[tokio::test]
async fn an_ordinary_successor_confirms_the_original_upload_and_allows_a_fresh_plan() {
    let server = Dav::start(Behavior {
        head_fault: PutFault::DropAfterStore,
        ..Behavior::default()
    })
    .await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let local_a = Local::new([group("Initial publish")]);
    let local_b = Local::new([]);
    let left = coordinator(a.path(), saved.clone(), local_a.clone());
    let right = coordinator(b.path(), saved.clone(), local_b.clone());

    let preview = left.plan(plan(&target, Operation::Join)).await.unwrap();
    let request = apply(&preview);
    let first = left.apply(request.clone()).await.unwrap();
    let RemoteProgress::OutcomeUnknown {
        candidate_commit_id,
        ..
    } = first.remote
    else {
        panic!("expected uncertain publication, got {first:?}");
    };
    drop(left);

    // Read an on-disk operation written before candidate generation was saved.
    let operation_path = a
        .path()
        .join("operations/subject/operations")
        .join(format!("{}.json", request.operation_id.as_uuid()));
    let mut journal: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&operation_path).unwrap()).unwrap();
    assert!(journal["publication"]
        .as_object_mut()
        .unwrap()
        .remove("candidate_generation")
        .is_some());
    std::fs::write(&operation_path, serde_json::to_vec(&journal).unwrap()).unwrap();

    let preview = right.plan(plan(&target, Operation::Join)).await.unwrap();
    assert_eq!(
        right.apply(apply(&preview)).await.unwrap().status,
        OperationStatus::Completed
    );
    let peer_edit = group("Peer publication");
    let peer_edit_id = peer_edit.object;
    local_b.add(peer_edit);
    let next = right.plan(plan(&target, Operation::Sync)).await.unwrap();
    let next_request = apply(&next);
    assert_eq!(
        right.apply(next_request.clone()).await.unwrap().status,
        OperationStatus::OutcomeUnknown
    );
    let successor = right.operation(next_request.operation_id).await.unwrap();
    assert_eq!(successor.status, OperationStatus::Completed);
    assert_ne!(
        successor.remote,
        RemoteProgress::VerifiedHead {
            commit_id: candidate_commit_id
        }
    );
    assert_eq!(server.head_puts(), 2);
    server.drain_calls();

    saved.0.lock().unwrap().0.service_instance_id = ServiceInstanceId::new();
    let restarted_target = saved.saved_target().unwrap();
    let restarted = coordinator(a.path(), saved, local_a.clone());
    let receipt = restarted.operation(request.operation_id).await.unwrap();
    assert_eq!(receipt.operation_id, request.operation_id);
    assert_eq!(receipt.plan_id, request.plan_id);
    assert_eq!(
        receipt.remote,
        RemoteProgress::VerifiedHead {
            commit_id: candidate_commit_id
        }
    );
    assert_eq!(receipt.status, OperationStatus::Blocked);
    assert_eq!(receipt.error, Some(ContractError::PlanStale));
    assert_eq!(receipt.local, LocalProgress::NotRequired);
    assert_eq!(receipt.sync_effect, SyncEffect::Uploaded);
    {
        let state = local_a.0.lock().unwrap();
        assert!(state.baseline.is_none());
        assert!(!state.applied.contains(&request.operation_id));
        assert!(!state.rows.contains_key(&peer_edit_id));
    }
    assert_eq!(restarted.apply(request.clone()).await.unwrap(), receipt);
    let preview = restarted
        .plan(plan(&restarted_target, Operation::Sync))
        .await
        .unwrap();
    let replan = restarted.apply(apply(&preview)).await.unwrap();
    assert_eq!(replan.status, OperationStatus::Completed);
    assert_eq!(replan.sync_effect, SyncEffect::Received);
    assert!(local_a.0.lock().unwrap().rows.contains_key(&peer_edit_id));
    assert_eq!(
        restarted.operation(request.operation_id).await.unwrap(),
        receipt
    );
    assert!(!server.drain_calls().iter().any(|call| call.method == "PUT"));
}

#[tokio::test]
async fn uncertain_upload_rejects_wrong_dataset_wrong_lineage_and_wrong_generation() {
    let server = Dav::start(Behavior {
        head_fault: PutFault::DropAfterStore,
        ..Behavior::default()
    })
    .await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let directory = tempfile::tempdir().unwrap();
    let local = Local::new([group("Source")]);
    let service = coordinator(directory.path(), saved.clone(), local.clone());
    let preview = service.plan(plan(&target, Operation::Join)).await.unwrap();
    let request = apply(&preview);
    let unknown = service.apply(request.clone()).await.unwrap();
    let exact = server.head_bytes().unwrap();
    let mut payload = decrypt_payload(
        PASSPHRASE.as_bytes(),
        &exact,
        PackageKind::SyncHead {},
        Some(preview.dataset_id),
    )
    .unwrap();
    let candidate = payload.dataset.commit.clone();
    payload.dataset.commit.commit_id = CommitId::new();
    payload.dataset.commit.operation_id = OperationId::new();
    payload.dataset.commit.created_at = Utc::now();

    for (dataset_id, parent, generation) in [
        (DatasetId::new(), candidate.commit_id, 2),
        (preview.dataset_id, CommitId::new(), 2),
        (preview.dataset_id, candidate.commit_id, 3),
    ] {
        payload.dataset.dataset_id = dataset_id;
        payload.dataset.commit.parent_commit_ids = vec![parent];
        payload.dataset.commit.generation = generation;
        server.seed_head(encrypt_payload(PASSPHRASE.as_bytes(), &payload).unwrap());
        assert_eq!(
            service.operation(request.operation_id).await.unwrap(),
            unknown
        );
        assert!(local.0.lock().unwrap().baseline.is_none());
    }
    assert_eq!(
        service.status().await.unwrap().state,
        SyncHealth::OutcomeUnknown
    );
    assert_eq!(server.head_puts(), 1);

    server.seed_head(exact);
    saved.0.lock().unwrap().0.remote_path = format!("dataset-v2/other/{HEAD_FILENAME}");
    assert_eq!(
        service.operation(request.operation_id).await,
        Err(ContractError::TargetChanged)
    );
    saved.0.lock().unwrap().0.remote_path = target.remote_path;
    let local_edit = group("New local edit while awaiting a receipt");
    let local_edit_id = local_edit.object;
    local.add(local_edit);
    saved.0.lock().unwrap().1 = [42; 32];
    let receipt = service.operation(request.operation_id).await.unwrap();
    assert_eq!(
        receipt.remote,
        RemoteProgress::VerifiedHead {
            commit_id: candidate.commit_id
        }
    );
    assert_eq!(receipt.status, OperationStatus::Blocked);
    assert_eq!(receipt.error, Some(ContractError::PlanStale));
    assert_eq!(service.apply(request).await.unwrap(), receipt);
    let state = local.0.lock().unwrap();
    assert!(state.baseline.is_none());
    assert!(state.rows.contains_key(&local_edit_id));
    assert_eq!(server.head_puts(), 1);
}

#[tokio::test]
async fn local_retry_after_verified_head_updates_binding_without_second_put() {
    let server = Dav::start(Behavior::default()).await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let directory = tempfile::tempdir().unwrap();
    let local = Local::new([group("Source")]);
    let service = coordinator(directory.path(), saved.clone(), local.clone());
    let preview = service
        .plan(plan(&target, Operation::UploadOnly))
        .await
        .unwrap();
    let request = apply(&preview);
    local.0.lock().unwrap().fail_commit = true;
    let receipt = service.apply(request.clone()).await.unwrap();
    assert_eq!(receipt.status, OperationStatus::RecoveryRequired);
    assert_eq!(receipt.sync_effect, SyncEffect::Uploaded);
    let receipt = service.operation(request.operation_id).await.unwrap();
    assert_eq!(receipt.status, OperationStatus::Completed);
    assert_eq!(receipt.sync_effect, SyncEffect::Uploaded);
    assert_eq!(local.0.lock().unwrap().dataset, Some(preview.dataset_id));
    assert_eq!(server.head_puts(), 1);
}

#[tokio::test]
async fn stale_local_target_and_credential_changes_block_apply() {
    let server = Dav::start(Behavior::default()).await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let directory = tempfile::tempdir().unwrap();
    let local = Local::new([group("Source")]);
    let service = coordinator(directory.path(), saved.clone(), local.clone());

    let old = service.plan(plan(&target, Operation::Sync)).await.unwrap();
    local.add(group("Edited"));
    assert_eq!(
        service.apply(apply(&old)).await,
        Err(ContractError::PlanStale)
    );

    let old = service.plan(plan(&target, Operation::Sync)).await.unwrap();
    saved.0.lock().unwrap().1 = [42; 32];
    assert_eq!(
        service.apply(apply(&old)).await,
        Err(ContractError::PlanStale)
    );

    let old = service.plan(plan(&target, Operation::Sync)).await.unwrap();
    saved.0.lock().unwrap().0.username = "different-account".to_owned();
    assert_eq!(
        service.apply(apply(&old)).await,
        Err(ContractError::TargetChanged)
    );
    assert_eq!(server.head_puts(), 0);
}

#[tokio::test]
async fn concurrent_conditional_writers_leave_one_verified_head() {
    let server = Dav::start(Behavior::default()).await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let local_a = Local::new([group("Prior")]);
    let local_b = Local::new([]);
    let left = coordinator(a.path(), saved.clone(), local_a.clone());
    let right = coordinator(b.path(), saved.clone(), local_b.clone());
    let seed = left.plan(plan(&target, Operation::Join)).await.unwrap();
    left.apply(apply(&seed)).await.unwrap();
    let receive = right
        .plan(plan(&target, Operation::ReceiveOnly))
        .await
        .unwrap();
    right.apply(apply(&receive)).await.unwrap();
    local_a.add(group("Writer A"));
    local_b.add(group("Writer B"));
    let first = left.plan(plan(&target, Operation::Sync)).await.unwrap();
    let second = right.plan(plan(&target, Operation::Sync)).await.unwrap();
    server.enable_race();
    let (left, right) = tokio::join!(left.apply(apply(&first)), right.apply(apply(&second)));
    let results = [left.unwrap(), right.unwrap()];
    assert_eq!(
        results
            .iter()
            .filter(|result| result.status == OperationStatus::Completed)
            .count(),
        1
    );
    assert_eq!(
        results
            .iter()
            .filter(|result| result.error == Some(ContractError::RemoteChanged))
            .count(),
        1
    );
}

#[tokio::test]
async fn confirmed_owner_association_compares_the_credential_at_its_canonical_slot() {
    let server = Dav::start(Behavior::default()).await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let host_a = host("synthetic");
    let host_b = host("synthetic");
    let password_a = credential(host_a.object);
    let password_b = credential(host_b.object);
    let canonical = password_a.object;
    let left = Local::new([host_a]);
    let right = Local::new([host_b]);
    left.credential(password_a, "synthetic-equal-credential");
    right.credential(password_b, "synthetic-equal-credential");
    let first = coordinator(a.path(), saved.clone(), left);
    let second = coordinator(b.path(), saved, right.clone());
    let mut request = plan(&target, Operation::Join);
    request.scope = Scope(vec![ObjectKind::Connection, ObjectKind::Credential]);
    let initial = first.plan(request.clone()).await.unwrap();
    assert_eq!(
        first.apply(apply(&initial)).await.unwrap().status,
        OperationStatus::Completed
    );

    let preview = second.plan(request).await.unwrap();
    let association = preview
        .conflicts
        .iter()
        .find_map(|conflict| {
            conflict
                .decisions
                .iter()
                .find(|choice| matches!(choice, DecisionChoice::Associate { .. }))
                .map(|choice| Decision {
                    conflict_id: conflict.conflict_id,
                    choice: *choice,
                })
        })
        .expect("same route on independent installs needs the user to confirm");
    let mut request = apply(&preview);
    request.decisions.push(association);
    let joined = second.apply(request).await.unwrap();
    assert_eq!(joined.status, OperationStatus::Completed);
    assert_eq!(joined.remaining.conflicts, 0);
    let locked = right.0.lock().unwrap();
    assert_eq!(locked.secrets.len(), 1);
    assert!(locked.secrets.contains_key(&canonical));
}

#[tokio::test]
async fn remote_replacement_archives_existing_head_before_publication() {
    let server = Dav::start(Behavior::default()).await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let root = tempfile::tempdir().unwrap();
    let local = Local::new([group("Original")]);
    let service = coordinator(root.path(), saved, local.clone());
    let join = service.plan(plan(&target, Operation::Join)).await.unwrap();
    service.apply(apply(&join)).await.unwrap();
    let old_head = decrypt_payload(
        PASSPHRASE.as_bytes(),
        &server.head_bytes().unwrap(),
        PackageKind::SyncHead {},
        Some(join.dataset_id),
    )
    .unwrap();
    server.drain_calls();

    local.add(group("New"));
    let replacement = service
        .plan(plan(&target, Operation::ReplaceRemote))
        .await
        .unwrap();
    let receipt = service.apply(apply(&replacement)).await.unwrap();
    assert_eq!(receipt.status, OperationStatus::Completed);
    assert!(matches!(
        receipt.remote,
        RemoteProgress::VerifiedHead { .. }
    ));
    let new_head = decrypt_payload(
        PASSPHRASE.as_bytes(),
        &server.head_bytes().unwrap(),
        PackageKind::SyncHead {},
        Some(join.dataset_id),
    )
    .unwrap();
    assert_eq!(
        new_head.dataset.commit.parent_commit_ids,
        vec![old_head.dataset.commit.commit_id]
    );
    let paths: Vec<_> = server
        .drain_calls()
        .into_iter()
        .filter(|call| {
            call.method == "PUT" && call.path.ends_with(".a2ssh-v2") && !call.path.contains("probe")
        })
        .map(|call| call.path)
        .collect();
    assert_eq!(paths.len(), 2);
    assert!(paths[0].contains("/backups/"));
    assert!(paths[1].ends_with(HEAD_FILENAME));
}

#[tokio::test]
async fn cancelling_preflight_never_sends_a_head() {
    let server = Dav::start(Behavior::default()).await;
    let saved = Saved::new(server.target());
    let target = saved.saved_target().unwrap();
    let root = tempfile::tempdir().unwrap();
    let local = Local::new([group("Prior")]);
    let service = coordinator(root.path(), saved, local);
    let preview = service.plan(plan(&target, Operation::Join)).await.unwrap();
    let request = apply(&preview);
    let stored = service.store.plan(preview.plan_id).unwrap();
    let observation = service
        .observe(
            &plan(&target, preview.operation),
            preview.dataset_id,
            publication(&stored, stored.preview_id),
        )
        .await
        .unwrap();
    let work = service.build_work(&stored, &observation, &request).unwrap();
    // A durable preflight has staged the intent. The business dispatch hook
    // has not run. Querying after task cancellation must never rerun the PUT.
    let interrupted = StoredOperation {
        request: request.clone(),
        plan: stored,
        publication: work.publication.map(|item| item.record().clone()),
        candidate: work.candidate,
        send_started: false,
        archive_only: false,
        verified_archive: None,
        local_needed: work.local_needed,
        local_business_changes: work.local_business_changes,
        observed_head_digest: None,
        receipt: CommitReceipt {
            operation_id: request.operation_id,
            plan_id: request.plan_id,
            status: OperationStatus::InProgress,
            sync_effect: SyncEffect::Unchanged,
            remote: RemoteProgress::Pending {},
            local: LocalProgress::Pending,
            remaining: PendingCounts::default(),
            error: None,
        },
    };
    service.store.save_operation(&interrupted).unwrap();
    let receipt = service.operation(request.operation_id).await.unwrap();
    assert_eq!(receipt.status, OperationStatus::Cancelled);
    assert_eq!(receipt.remote, RemoteProgress::NotCommitted {});
    assert_eq!(service.apply(request).await.unwrap(), receipt);
    assert_eq!(server.head_puts(), 0);
}
