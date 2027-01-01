use std::time::Duration;

use agent2ssh::webdav_v2::contract::{
    BackupId, CommitId, ConditionalWrites, ConfigSpaceId, ContractError, DatasetId, ExpectedTarget,
    OperationId, PackageKind, RemoteHead, RemoteProgress, ServiceInstanceId, BACKUP_DIRECTORY,
    ENVELOPE_MAGIC, HEAD_FILENAME, MAX_PACKAGE_BYTES,
};
use agent2ssh::webdav_v2::remote::{
    PackageIdentity, PreparedPublication, PublicationIntent, PublicationRecord, Remote,
};
use serde::{Deserialize, Serialize};

#[path = "common/webdav_v2.rs"]
mod fixture;

use fixture::{Behavior, Dav, PutFault, Tags};

#[derive(Serialize, Deserialize)]
struct FixturePackage {
    kind: PackageKind,
    identity: PackageIdentity,
    representation: u32,
}

fn identity(dataset_id: DatasetId) -> PackageIdentity {
    PackageIdentity {
        dataset_id,
        commit_id: CommitId::new(),
        operation_id: OperationId::new(),
    }
}

fn encode(kind: PackageKind, identity: PackageIdentity, representation: u32) -> Vec<u8> {
    let mut bytes = ENVELOPE_MAGIC.to_vec();
    bytes.extend(
        serde_json::to_vec(&FixturePackage {
            kind,
            identity,
            representation,
        })
        .unwrap(),
    );
    bytes
}

fn verify(
    bytes: &[u8],
    kind: PackageKind,
    expected_dataset: Option<DatasetId>,
) -> Result<PackageIdentity, ContractError> {
    let bytes = bytes
        .strip_prefix(ENVELOPE_MAGIC)
        .ok_or(ContractError::InvalidPackage)?;
    let package: FixturePackage =
        serde_json::from_slice(bytes).map_err(|_| ContractError::AuthenticationFailed)?;
    if kind != package.kind {
        return Err(ContractError::InvalidPackage);
    }
    if expected_dataset.is_some_and(|expected| expected != package.identity.dataset_id) {
        return Err(ContractError::TargetChanged);
    }
    Ok(package.identity)
}

fn bind(server: &Dav) -> Remote {
    let target = server.target();
    Remote::bind(
        &target,
        &target,
        ConfigSpaceId::new(),
        None,
        Duration::from_secs(2),
    )
    .unwrap()
}

fn prepare_head(
    remote: &Remote,
    prior: RemoteHead,
    candidate: PackageIdentity,
) -> PreparedPublication {
    remote
        .prepare_publication(
            candidate.operation_id,
            PublicationIntent::Head(prior),
            encode(PackageKind::SyncHead {}, candidate, 1),
            &verify,
        )
        .unwrap()
}

fn verified_head(identity: PackageIdentity) -> RemoteProgress {
    RemoteProgress::VerifiedHead {
        commit_id: identity.commit_id,
    }
}

fn unknown(identity: PackageIdentity, backup: Option<BackupId>) -> RemoteProgress {
    RemoteProgress::OutcomeUnknown {
        candidate_commit_id: identity.commit_id,
        candidate_backup_id: backup,
    }
}

#[tokio::test]
async fn bind_checks_every_saved_target_field_before_network_use() {
    let server = Dav::start(Behavior::default()).await;
    let saved = server.target();
    let mut changes = Vec::new();
    let mut expected = saved.clone();
    expected.service_id.push_str("-other");
    changes.push(expected);
    let mut expected = saved.clone();
    expected.service_instance_id = ServiceInstanceId::new();
    changes.push(expected);
    let mut expected = saved.clone();
    expected.url.push_str("other/");
    changes.push(expected);
    let mut expected = saved.clone();
    expected.username = "other".to_owned();
    changes.push(expected);
    let mut expected = saved.clone();
    expected.remote_path = format!("dataset-v2/other/{HEAD_FILENAME}");
    changes.push(expected);
    let mut expected = saved.clone();
    expected.enabled = false;
    changes.push(expected);
    for changed in changes {
        assert_eq!(
            Remote::bind(
                &changed,
                &saved,
                ConfigSpaceId::new(),
                None,
                Duration::from_secs(1)
            )
            .err(),
            Some(ContractError::TargetChanged),
        );
    }
    assert!(server.drain_calls().is_empty());
}

#[tokio::test]
async fn creates_only_a_confirmed_empty_head_and_verifies_readback() {
    let server = Dav::start(Behavior::default()).await;
    let remote = bind(&server);
    assert_eq!(remote.probe().await.unwrap(), ConditionalWrites::Unverified);
    assert!(remote.read_head(None, &verify).await.unwrap().is_none());
    assert_eq!(server.head_puts(), 0);
    server.drain_calls();

    let candidate = identity(DatasetId::new());
    let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
    assert_eq!(
        remote.publish(prepared, &verify).await.unwrap(),
        verified_head(candidate)
    );
    assert_eq!(
        remote
            .read_head(Some(candidate.dataset_id), &verify)
            .await
            .unwrap()
            .unwrap()
            .identity,
        candidate
    );
    let calls = server.drain_calls();
    let head_writes: Vec<_> = calls
        .iter()
        .filter(|call| call.method == "PUT" && call.path.ends_with(HEAD_FILENAME))
        .collect();
    assert_eq!(head_writes.len(), 1);
    assert_eq!(head_writes[0].if_none_match.as_deref(), Some("*"));
    assert_eq!(head_writes[0].if_match, None);
    assert_eq!(
        calls
            .iter()
            .filter(|call| call.method == "DELETE" && call.path.contains(".a2ssh-v2-probe-"))
            .count(),
        1
    );
    assert_eq!(
        remote
            .publish(
                prepare_head(&remote, RemoteHead::NewTarget, identity(DatasetId::new())),
                &verify
            )
            .await,
        Err(ContractError::RemoteChanged),
    );
    assert_eq!(server.head_puts(), 0);
}

#[tokio::test]
async fn same_etag_competing_puts_only_publish_one_candidate() {
    let server = Dav::start(Behavior::default()).await;
    let original = identity(DatasetId::new());
    server.seed_head(encode(PackageKind::SyncHead {}, original, 1));
    let first = bind(&server);
    let second = bind(&server);
    let prior = first
        .read_head(Some(original.dataset_id), &verify)
        .await
        .unwrap()
        .unwrap()
        .head();
    let a = identity(original.dataset_id);
    let b = identity(original.dataset_id);
    let a_prepared = prepare_head(&first, prior.clone(), a);
    let b_prepared = prepare_head(&second, prior, b);
    server.enable_race();

    let (a_result, b_result) = tokio::join!(
        first.publish(a_prepared, &verify),
        second.publish(b_prepared, &verify)
    );
    let winner = match (a_result, b_result) {
        (Ok(result), Err(ContractError::RemoteChanged)) if result == verified_head(a) => a,
        (Err(ContractError::RemoteChanged), Ok(result)) if result == verified_head(b) => b,
        results => panic!("expected one confirmed write and one stale plan, got {results:?}"),
    };
    assert_eq!(
        server.head_bytes(),
        Some(encode(PackageKind::SyncHead {}, winner, 1))
    );
    let calls = server.drain_calls();
    let writes: Vec<_> = calls
        .iter()
        .filter(|call| call.method == "PUT" && call.path.ends_with(HEAD_FILENAME))
        .collect();
    assert_eq!(writes.len(), 2);
    assert_eq!(writes[0].if_match.as_deref(), Some("\"rev-1\""));
    assert_eq!(writes[0].if_match, writes[1].if_match);
    assert_eq!(writes[0].if_none_match, None);
    assert_eq!(writes[1].if_none_match, None);
}

#[tokio::test]
async fn weak_missing_and_duplicate_etags_allow_reads_and_backups() {
    for tags in [Tags::Weak, Tags::None, Tags::Duplicate] {
        let server = Dav::start(Behavior {
            tags,
            ..Behavior::default()
        })
        .await;
        let original = identity(DatasetId::new());
        let head_bytes = encode(PackageKind::SyncHead {}, original, 1);
        server.seed_head(head_bytes.clone());
        let remote = bind(&server);
        let observed = remote
            .read_head(Some(original.dataset_id), &verify)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(observed.identity, original);
        assert_eq!(observed.strong_etag, None);
        assert_eq!(
            remote.probe().await.unwrap(),
            ConditionalWrites::Unsupported
        );
        let candidate = identity(original.dataset_id);
        assert_eq!(
            remote
                .prepare_publication(
                    candidate.operation_id,
                    PublicationIntent::Head(observed.head()),
                    encode(PackageKind::SyncHead {}, candidate, 1),
                    &verify,
                )
                .err(),
            Some(ContractError::ConditionalWriteUnsupported),
        );

        let backup_id = BackupId::new();
        let kind = PackageKind::Backup { backup_id };
        let backup_bytes = encode(kind, original, 1);
        let operation_id = OperationId::new();
        let backup = remote
            .prepare_publication(
                operation_id,
                PublicationIntent::Backup(backup_id),
                backup_bytes.clone(),
                &verify,
            )
            .unwrap();
        assert_eq!(
            remote.publish(backup, &verify).await.unwrap(),
            RemoteProgress::VerifiedBackup {
                backup_id,
                commit_id: original.commit_id
            },
        );
        assert_eq!(
            remote
                .read_backup(backup_id, Some(original.dataset_id), &verify)
                .await
                .unwrap()
                .bytes,
            backup_bytes
        );
        let repeat = remote
            .prepare_publication(
                operation_id,
                PublicationIntent::Backup(backup_id),
                backup_bytes,
                &verify,
            )
            .unwrap();
        assert_eq!(
            remote.publish(repeat, &verify).await,
            Err(ContractError::RemoteChanged)
        );
        assert_eq!(server.head_puts(), 0);
        assert_eq!(server.head_bytes(), Some(head_bytes));
        assert_eq!(
            server
                .drain_calls()
                .iter()
                .filter(|call| call.method == "PUT" && call.path == Dav::backup_path(backup_id))
                .count(),
            1
        );
    }
}

#[tokio::test]
async fn independently_audits_both_conditions_before_a_head_put() {
    for (ignore_create_condition, ignore_replace_condition) in [(true, false), (false, true)] {
        let server = Dav::start(Behavior {
            ignore_create_condition,
            ignore_replace_condition,
            ..Behavior::default()
        })
        .await;
        let original = identity(DatasetId::new());
        let head_bytes = encode(PackageKind::SyncHead {}, original, 1);
        server.seed_head(head_bytes.clone());
        let remote = bind(&server);
        let observed = remote
            .read_head(Some(original.dataset_id), &verify)
            .await
            .unwrap()
            .unwrap();
        assert!(observed.strong_etag.is_some());
        assert_eq!(
            remote.probe().await.unwrap(),
            ConditionalWrites::Unsupported
        );
        assert_eq!(
            remote
                .publish(
                    prepare_head(&remote, observed.head(), identity(original.dataset_id)),
                    &verify
                )
                .await,
            Err(ContractError::ConditionalWriteUnsupported),
        );
        let backup_id = BackupId::new();
        let backup = remote
            .prepare_publication(
                OperationId::new(),
                PublicationIntent::Backup(backup_id),
                encode(PackageKind::Backup { backup_id }, original, 1),
                &verify,
            )
            .unwrap();
        assert_eq!(
            remote.publish(backup, &verify).await.unwrap(),
            RemoteProgress::VerifiedBackup {
                backup_id,
                commit_id: original.commit_id
            },
        );
        assert_eq!(server.head_puts(), 0);
        assert_eq!(server.head_bytes(), Some(head_bytes));
    }
}

#[tokio::test]
async fn a_server_rejecting_condition_headers_still_allows_one_fresh_backup() {
    let server = Dav::start(Behavior {
        reject_conditions: true,
        ..Behavior::default()
    })
    .await;
    let original = identity(DatasetId::new());
    let head_bytes = encode(PackageKind::SyncHead {}, original, 1);
    server.seed_head(head_bytes.clone());
    let remote = bind(&server);
    let prior = remote
        .read_head(Some(original.dataset_id), &verify)
        .await
        .unwrap()
        .unwrap()
        .head();
    assert_eq!(
        remote
            .publish(
                prepare_head(&remote, prior, identity(original.dataset_id)),
                &verify
            )
            .await,
        Err(ContractError::ConditionalWriteUnsupported),
    );

    let backup_id = BackupId::new();
    let backup_bytes = encode(PackageKind::Backup { backup_id }, original, 1);
    let prepare_backup = || {
        remote
            .prepare_publication(
                OperationId::new(),
                PublicationIntent::Backup(backup_id),
                backup_bytes.clone(),
                &verify,
            )
            .unwrap()
    };
    assert_eq!(
        remote.publish(prepare_backup(), &verify).await.unwrap(),
        RemoteProgress::VerifiedBackup {
            backup_id,
            commit_id: original.commit_id
        },
    );
    assert_eq!(
        remote.publish(prepare_backup(), &verify).await,
        Err(ContractError::RemoteChanged)
    );
    assert_eq!(
        remote
            .read_backup(backup_id, Some(original.dataset_id), &verify)
            .await
            .unwrap()
            .bytes,
        backup_bytes
    );
    assert_eq!(server.head_bytes(), Some(head_bytes));
    assert_eq!(server.head_puts(), 0);
    let calls = server.drain_calls();
    let writes: Vec<_> = calls
        .iter()
        .filter(|call| call.method == "PUT" && call.path == Dav::backup_path(backup_id))
        .collect();
    assert_eq!(writes.len(), 1);
    assert_eq!(writes[0].if_match, None);
    assert_eq!(writes[0].if_none_match, None);
}

#[tokio::test]
async fn prior_binding_refuses_missing_and_foreign_heads_without_any_put() {
    let server = Dav::start(Behavior::default()).await;
    let original = identity(DatasetId::new());
    server.seed_head(encode(PackageKind::SyncHead {}, original, 1));
    let remote = bind(&server);
    let prior = remote
        .read_head(Some(original.dataset_id), &verify)
        .await
        .unwrap()
        .unwrap()
        .head();
    let candidate = identity(original.dataset_id);

    server.remove_head();
    assert_eq!(
        remote
            .publish(prepare_head(&remote, prior.clone(), candidate), &verify)
            .await,
        Err(ContractError::RemoteMissing),
    );
    let foreign = identity(DatasetId::new());
    server.seed_head(encode(PackageKind::SyncHead {}, foreign, 1));
    assert_eq!(
        remote
            .publish(prepare_head(&remote, prior, candidate), &verify)
            .await,
        Err(ContractError::TargetChanged),
    );
    assert!(!server.drain_calls().iter().any(|call| call.method == "PUT"));
}

#[tokio::test]
async fn deletion_after_the_preflight_get_is_detected_without_recreating_the_head() {
    let server = Dav::start(Behavior {
        head_fault: PutFault::RemoveBeforeConditionalPut,
        ..Behavior::default()
    })
    .await;
    let original = identity(DatasetId::new());
    server.seed_head(encode(PackageKind::SyncHead {}, original, 1));
    let remote = bind(&server);
    let prior = remote
        .read_head(Some(original.dataset_id), &verify)
        .await
        .unwrap()
        .unwrap()
        .head();
    assert_eq!(
        remote
            .publish(
                prepare_head(&remote, prior, identity(original.dataset_id)),
                &verify
            )
            .await,
        Err(ContractError::RemoteMissing),
    );
    assert_eq!(server.head_puts(), 1);
    assert!(server.head_bytes().is_none());
}

#[tokio::test]
async fn maps_permission_failures_at_their_actual_http_boundary() {
    for behavior in [
        Behavior {
            deny_read: true,
            ..Behavior::default()
        },
        Behavior {
            deny_probe: true,
            ..Behavior::default()
        },
        Behavior {
            deny_head_put: true,
            ..Behavior::default()
        },
    ] {
        let expected_head_puts = usize::from(behavior.deny_head_put);
        let server = Dav::start(behavior).await;
        let candidate = identity(DatasetId::new());
        let remote = bind(&server);
        assert_eq!(
            remote
                .publish(
                    prepare_head(&remote, RemoteHead::NewTarget, candidate),
                    &verify
                )
                .await,
            Err(ContractError::AccessDenied),
        );
        assert_eq!(server.head_puts(), expected_head_puts);
        assert!(server.head_bytes().is_none());
    }
    let server = Dav::start(Behavior {
        require_basic_auth: true,
        ..Behavior::default()
    })
    .await;
    let mut target = server.target();
    target.username = "fixture".to_owned();
    let bind = |password| {
        Remote::bind(
            &target,
            &target,
            ConfigSpaceId::new(),
            password,
            Duration::from_secs(1),
        )
        .unwrap()
    };
    assert_eq!(
        bind(Some("bad")).read_head(None, &verify).await.err(),
        Some(ContractError::AccessDenied)
    );
    assert!(bind(Some("synthetic"))
        .read_head(None, &verify)
        .await
        .unwrap()
        .is_none());
    assert_eq!(server.head_puts(), 0);
}

#[tokio::test]
async fn short_writes_and_lost_replies_never_replay_the_put() {
    for (fault, resolves) in [
        (PutFault::ShortWrite, false),
        (PutFault::DropBeforeStore, false),
        (PutFault::DropAfterStore, true),
        (PutFault::TimeoutAfterStore, true),
        (PutFault::Redirect, false),
    ] {
        let server = Dav::start(Behavior {
            head_fault: fault,
            ..Behavior::default()
        })
        .await;
        let target = server.target();
        let space = ConfigSpaceId::new();
        let remote =
            Remote::bind(&target, &target, space, None, Duration::from_millis(500)).unwrap();
        let candidate = identity(DatasetId::new());
        let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
        let persisted = serde_json::to_vec(prepared.record()).unwrap();
        assert_eq!(
            remote.publish(prepared, &verify).await.unwrap(),
            unknown(candidate, None)
        );
        assert_eq!(server.head_puts(), 1);
        let sent = server.drain_calls();
        assert!(!sent.iter().any(|call| call.path == "/dav/redirected"));

        let receipt: PublicationRecord = serde_json::from_slice(&persisted).unwrap();
        let mut restarted = target.clone();
        restarted.service_instance_id = ServiceInstanceId::new();
        let remote =
            Remote::bind(&restarted, &restarted, space, None, Duration::from_secs(1)).unwrap();

        assert_eq!(
            remote
                .query_publication(OperationId::new(), &receipt, &verify)
                .await,
            Err(ContractError::OperationNotFound),
        );
        assert!(server.drain_calls().is_empty());
        assert_eq!(
            remote
                .query_publication(candidate.operation_id, &receipt, &verify)
                .await
                .unwrap(),
            if resolves {
                verified_head(candidate)
            } else {
                unknown(candidate, None)
            },
        );
        let query = server.drain_calls();
        assert_eq!(query.len(), 1);
        assert_eq!(query[0].method, "GET");
    }
}

#[tokio::test]
async fn exact_ciphertext_and_verified_identity_are_both_required_to_confirm() {
    let server = Dav::start(Behavior {
        head_fault: PutFault::DropAfterStore,
        ..Behavior::default()
    })
    .await;
    let remote = bind(&server);
    let candidate = identity(DatasetId::new());
    let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
    let receipt = prepared.record().clone();
    assert_eq!(
        remote.publish(prepared, &verify).await.unwrap(),
        unknown(candidate, None)
    );
    let wrong_auth =
        |_: &[u8], _: PackageKind, _: Option<DatasetId>| Err(ContractError::AuthenticationFailed);
    assert_eq!(
        remote
            .query_publication(candidate.operation_id, &receipt, &wrong_auth)
            .await
            .unwrap(),
        unknown(candidate, None),
    );

    server.seed_head(encode(PackageKind::SyncHead {}, candidate, 2));
    assert_eq!(
        remote
            .read_head(Some(candidate.dataset_id), &verify)
            .await
            .unwrap()
            .unwrap()
            .identity,
        candidate
    );
    assert_eq!(
        remote
            .query_publication(candidate.operation_id, &receipt, &verify)
            .await
            .unwrap(),
        unknown(candidate, None),
    );
    assert_eq!(server.head_puts(), 1);
}

#[tokio::test]
async fn unreadable_successful_put_stays_unknown_until_authenticated_query() {
    let server = Dav::start(Behavior::default()).await;
    let remote = bind(&server);
    let candidate = identity(DatasetId::new());
    let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
    let receipt = prepared.record().clone();
    let wrong_auth =
        |_: &[u8], _: PackageKind, _: Option<DatasetId>| Err(ContractError::AuthenticationFailed);
    assert_eq!(
        remote.publish(prepared, &wrong_auth).await.unwrap(),
        unknown(candidate, None)
    );
    assert_eq!(server.head_puts(), 1);
    server.drain_calls();
    assert_eq!(
        remote
            .query_publication(candidate.operation_id, &receipt, &verify)
            .await
            .unwrap(),
        verified_head(candidate),
    );
    let query = server.drain_calls();
    assert_eq!(query.len(), 1);
    assert_eq!(query[0].method, "GET");
}

#[tokio::test]
async fn prepared_send_and_receipt_lookup_cannot_switch_scope() {
    let server = Dav::start(Behavior::default()).await;
    let target = server.target();
    let space = ConfigSpaceId::new();
    let remote = Remote::bind(&target, &target, space, None, Duration::from_secs(1)).unwrap();
    let candidate = identity(DatasetId::new());
    let prepared = prepare_head(&remote, RemoteHead::NewTarget, candidate);
    let receipt = prepared.record().clone();
    let mut restarted = target.clone();
    restarted.service_instance_id = ServiceInstanceId::new();
    let new_remote =
        Remote::bind(&restarted, &restarted, space, None, Duration::from_secs(1)).unwrap();
    assert_eq!(
        new_remote.publish(prepared, &verify).await,
        Err(ContractError::TargetChanged)
    );

    for (other, other_space) in [
        (target.clone(), ConfigSpaceId::new()),
        (
            ExpectedTarget {
                remote_path: format!("dataset-v2/other/{HEAD_FILENAME}"),
                ..target.clone()
            },
            space,
        ),
        (
            ExpectedTarget {
                service_id: "other".into(),
                ..target
            },
            space,
        ),
    ] {
        let new_remote =
            Remote::bind(&other, &other, other_space, None, Duration::from_secs(1)).unwrap();
        assert_eq!(
            new_remote
                .query_publication(candidate.operation_id, &receipt, &verify)
                .await,
            Err(ContractError::TargetChanged),
        );
    }
    assert!(server.drain_calls().is_empty());
}

#[tokio::test]
async fn backup_query_resolves_the_independent_object_and_its_operation() {
    let server = Dav::start(Behavior {
        backup_fault: PutFault::DropAfterStore,
        ..Behavior::default()
    })
    .await;
    let original = identity(DatasetId::new());
    let head_bytes = encode(PackageKind::SyncHead {}, original, 1);
    server.seed_head(head_bytes.clone());
    let remote = bind(&server);
    let backup_id = BackupId::new();
    let operation_id = OperationId::new();
    let backup = remote
        .prepare_publication(
            operation_id,
            PublicationIntent::Backup(backup_id),
            encode(PackageKind::Backup { backup_id }, original, 1),
            &verify,
        )
        .unwrap();
    let receipt = backup.record().clone();
    assert_eq!(
        remote.publish(backup, &verify).await.unwrap(),
        unknown(original, Some(backup_id))
    );
    assert_eq!(server.head_bytes(), Some(head_bytes));
    assert_eq!(server.head_puts(), 0);
    server.drain_calls();
    assert_eq!(
        remote
            .query_publication(original.operation_id, &receipt, &verify)
            .await,
        Err(ContractError::OperationNotFound),
    );
    assert_eq!(
        remote
            .query_publication(operation_id, &receipt, &verify)
            .await
            .unwrap(),
        RemoteProgress::VerifiedBackup {
            backup_id,
            commit_id: original.commit_id
        }
    );
    let query = server.drain_calls();
    assert_eq!(query.len(), 1);
    assert_eq!(query[0].method, "GET");
    assert_eq!(query[0].path, Dav::backup_path(backup_id));
}

#[tokio::test]
async fn size_bounds_stop_over_limit_network_reads_and_local_sends() {
    for stream_get in [false, true] {
        let server = Dav::start(Behavior {
            stream_get,
            ..Behavior::default()
        })
        .await;
        let remote = bind(&server);
        let mut too_large = vec![0; MAX_PACKAGE_BYTES + 1];
        too_large[..ENVELOPE_MAGIC.len()].copy_from_slice(ENVELOPE_MAGIC);
        assert_eq!(
            remote
                .prepare_publication(
                    OperationId::new(),
                    PublicationIntent::Head(RemoteHead::NewTarget),
                    too_large.clone(),
                    &verify
                )
                .err(),
            Some(ContractError::PackageTooLarge),
        );
        assert!(server.drain_calls().is_empty());
        server.seed_head(too_large);
        assert_eq!(
            remote.read_head(None, &verify).await.err(),
            Some(ContractError::PackageTooLarge)
        );
        assert_eq!(server.head_puts(), 0);
    }
}

#[tokio::test]
async fn exclusive_dav_lock_requires_exclusion_and_rejection_of_expired_tokens() {
    for ignore_expired_lock in [false, true] {
        let server = Dav::start(Behavior {
            ignore_create_condition: true,
            ignore_replace_condition: true,
            dav_locks: true,
            ignore_expired_lock,
            ..Behavior::default()
        })
        .await;
        let remote = bind(&server);
        let first = identity(DatasetId::new());
        let publish = remote
            .publish(prepare_head(&remote, RemoteHead::NewTarget, first), &verify)
            .await;
        if ignore_expired_lock {
            assert_eq!(publish, Err(ContractError::ConditionalWriteUnsupported));
            assert_eq!(server.head_puts(), 0);
            continue;
        }
        assert_eq!(publish.unwrap(), verified_head(first));
        let prior = remote
            .read_head(Some(first.dataset_id), &verify)
            .await
            .unwrap()
            .unwrap()
            .head();
        let next = identity(first.dataset_id);
        let stale = prepare_head(&remote, prior.clone(), identity(first.dataset_id));
        assert_eq!(
            remote
                .publish(prepare_head(&remote, prior, next), &verify)
                .await
                .unwrap(),
            verified_head(next)
        );
        assert_eq!(
            remote.publish(stale, &verify).await,
            Err(ContractError::RemoteChanged)
        );
        assert_eq!(server.head_puts(), 2);
        let calls = server.drain_calls();
        for method in ["LOCK", "UNLOCK"] {
            assert_eq!(
                calls
                    .iter()
                    .filter(|c| c.method == method && c.path.ends_with(HEAD_FILENAME))
                    .count(),
                2
            );
        }
    }
}

#[tokio::test]
async fn fallback_checks_lock_exclusion_independently_of_http_conditions() {
    // HTTP create can still work when the server ignores If-Match. A
    // 412 for If-None-Match on a locked probe would prove nothing here.
    for (allow_competing_locks, ignore_missing_lock, lock_returns_ok) in [
        (true, false, false),
        (false, true, false),
        (false, false, true),
    ] {
        let dav = Dav::start(Behavior {
            ignore_replace_condition: true,
            dav_locks: true,
            allow_competing_locks,
            ignore_missing_lock,
            lock_returns_ok,
            ..Behavior::default()
        })
        .await;
        let remote = bind(&dav);
        let candidate = identity(DatasetId::new());
        let result = remote
            .publish(
                prepare_head(&remote, RemoteHead::NewTarget, candidate),
                &verify,
            )
            .await;
        assert_eq!(result, Err(ContractError::ConditionalWriteUnsupported));
        assert_eq!(dav.head_puts(), 0);
        let calls = dav.drain_calls();
        assert!(
            calls.iter().any(|call| call.method == "UNLOCK"),
            "probe lock leaked"
        );
    }
}

#[tokio::test]
async fn second_head_publish_reuses_verified_capability_without_reprobing() {
    let server = Dav::start(Behavior::default()).await;
    let remote = bind(&server);
    let dataset_id = DatasetId::new();
    let first = identity(dataset_id);
    assert_eq!(
        remote
            .publish(prepare_head(&remote, RemoteHead::NewTarget, first), &verify)
            .await
            .unwrap(),
        verified_head(first)
    );
    let first_calls = server.drain_calls();
    assert!(first_calls
        .iter()
        .any(|call| call.path.contains(".a2ssh-v2-probe-")));

    let observed = remote
        .read_head(Some(dataset_id), &verify)
        .await
        .unwrap()
        .unwrap();
    let second = identity(dataset_id);
    assert_eq!(
        remote
            .publish(prepare_head(&remote, observed.head(), second), &verify)
            .await
            .unwrap(),
        verified_head(second)
    );
    let second_calls = server.drain_calls();
    assert!(
        !second_calls
            .iter()
            .any(|call| call.path.contains(".a2ssh-v2-probe-")),
        "expected cached HTTP precondition mode without reprobing"
    );
    let head_put = second_calls
        .iter()
        .find(|call| call.method == "PUT" && call.path.ends_with(HEAD_FILENAME))
        .unwrap();
    assert_eq!(
        head_put.if_match.as_deref(),
        observed.strong_etag.as_ref().map(|tag| tag.as_str())
    );
}

#[tokio::test]
async fn second_locked_publish_reuses_verified_dav_lock_without_reprobing() {
    let server = Dav::start(Behavior {
        ignore_replace_condition: true,
        dav_locks: true,
        ..Behavior::default()
    })
    .await;
    let remote = bind(&server);
    let dataset_id = DatasetId::new();
    let first = identity(dataset_id);
    assert_eq!(
        remote
            .publish(prepare_head(&remote, RemoteHead::NewTarget, first), &verify)
            .await
            .unwrap(),
        verified_head(first)
    );
    let first_calls = server.drain_calls();
    assert!(first_calls
        .iter()
        .any(|call| call.path.contains(".a2ssh-v2-probe-")));

    let observed = remote
        .read_head(Some(dataset_id), &verify)
        .await
        .unwrap()
        .unwrap();
    let second = identity(dataset_id);
    assert_eq!(
        remote
            .publish(prepare_head(&remote, observed.head(), second), &verify)
            .await
            .unwrap(),
        verified_head(second)
    );
    let second_calls = server.drain_calls();
    assert!(
        !second_calls
            .iter()
            .any(|call| call.path.contains(".a2ssh-v2-probe-")),
        "expected cached exclusive DAV lock mode without reprobing"
    );
    assert!(second_calls
        .iter()
        .any(|call| call.method == "LOCK" && call.path.ends_with(HEAD_FILENAME)));
}

#[tokio::test]
async fn read_head_uses_if_none_match_and_304_while_revalidating_verifier_and_evicting_on_delete() {
    let server = Dav::start(Behavior::default()).await;
    let dataset_id = DatasetId::new();
    let first = identity(dataset_id);
    let first_bytes = encode(PackageKind::SyncHead {}, first, 1);
    server.seed_head(first_bytes.clone());
    let remote = bind(&server);

    let initial = remote
        .read_head(Some(dataset_id), &verify)
        .await
        .unwrap()
        .unwrap();
    let initial_etag = initial.strong_etag.clone().unwrap();
    let first_calls = server.drain_calls();
    assert_eq!(first_calls[0].if_none_match, None);

    let cached = remote
        .read_head(Some(dataset_id), &verify)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(cached.bytes, first_bytes);
    assert_eq!(cached.identity, first);
    assert_eq!(cached.strong_etag.as_ref(), Some(&initial_etag));
    let second_calls = server.drain_calls();
    assert_eq!(
        second_calls[0].if_none_match.as_deref(),
        Some(initial_etag.as_str())
    );

    assert_eq!(
        remote
            .read_head(Some(DatasetId::new()), &verify)
            .await
            .err(),
        Some(ContractError::TargetChanged)
    );
    server.drain_calls();

    let updated = identity(dataset_id);
    let updated_bytes = encode(PackageKind::SyncHead {}, updated, 2);
    server.seed_head(updated_bytes.clone());
    let refreshed = remote
        .read_head(Some(dataset_id), &verify)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(refreshed.bytes, updated_bytes);
    assert_eq!(refreshed.identity, updated);
    assert_ne!(refreshed.strong_etag.as_ref(), Some(&initial_etag));

    server.remove_head();
    assert_eq!(
        remote.read_head(Some(dataset_id), &verify).await.err(),
        Some(ContractError::RemoteMissing)
    );
    assert!(remote.read_head(None, &verify).await.unwrap().is_none());
}
