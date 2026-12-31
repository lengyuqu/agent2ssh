use std::collections::BTreeMap;

use agent2ssh::webdav_v2::{
    contract::*,
    merge::{
        merge, Associations, MaterialComparison, MaterialEvidence, MaterialSource, MergeBaseline,
        MergeInput, MergeOutput, Publication,
    },
};
use chrono::{DateTime, Utc};
use serde_json::{json, Value};
use uuid::Uuid;

fn id(n: u128) -> Uuid {
    Uuid::from_u128(n)
}
fn object(kind: ObjectKind, n: u128) -> ObjectRef {
    ObjectRef {
        kind,
        id: ObjectId::try_from(id(n)).unwrap(),
    }
}
fn revision(n: u128) -> RevisionId {
    RevisionId::try_from(id(n + 1000)).unwrap()
}
fn at() -> DateTime<Utc> {
    DateTime::parse_from_rfc3339("2030-01-01T00:00:00Z")
        .unwrap()
        .to_utc()
}
fn dataset_id() -> DatasetId {
    DatasetId::try_from(id(501)).unwrap()
}
fn publication(n: u128) -> Publication {
    Publication {
        commit_id: CommitId::try_from(id(n + 600)).unwrap(),
        operation_id: OperationId::try_from(id(n + 700)).unwrap(),
        created_at: at(),
    }
}
fn root(rows: Vec<Revision>, order: Vec<MemoryOrder>) -> Dataset {
    let publication = publication(0);
    Dataset {
        schema_version: SCHEMA_VERSION,
        required_features: vec![],
        dataset_id: dataset_id(),
        commit: Commit {
            commit_id: publication.commit_id,
            parent_commit_ids: vec![],
            generation: 1,
            operation_id: publication.operation_id,
            created_at: publication.created_at,
        },
        objects: rows,
        memory_order: order,
    }
}
fn record(
    object: ObjectRef,
    n: u128,
    parents: &[u128],
    fields: Value,
    references: Vec<ObjectLink>,
) -> Revision {
    Revision {
        object,
        revision: revision(n),
        parent_revisions: parents.iter().map(|&n| revision(n)).collect(),
        updated_at: at(),
        state: RevisionState::Live {
            payload: ObjectPayload::Record {
                fields: serde_json::from_value(fields).unwrap(),
            },
            references,
        },
    }
}
fn host(object: ObjectRef, n: u128, parents: &[u128], alias: &str, role: &str) -> Revision {
    record(
        object,
        n,
        parents,
        json!({
            "alias": alias, "protocol": "ssh", "address": "example.invalid", "port": 22,
            "loginAccount": "integration", "epoch": id(object.id.as_uuid().as_u128() + 900).to_string(), "role": role,
        }),
        vec![],
    )
}
fn credential(
    object: ObjectRef,
    n: u128,
    parents: &[u128],
    owner: ObjectRef,
    material_state: MaterialState,
) -> Revision {
    Revision {
        object,
        revision: revision(n),
        parent_revisions: parents.iter().map(|&n| revision(n)).collect(),
        updated_at: at(),
        state: RevisionState::Live {
            payload: ObjectPayload::Credential {
                purpose: CredentialPurpose::SshLogin {},
                owner,
                material_state,
            },
            references: vec![],
        },
    }
}
fn view(rows: Vec<Revision>, memory_order: Vec<MemoryOrder>) -> LocalView {
    let materials = rows
        .iter()
        .filter_map(|row| {
            let RevisionState::Live {
                payload:
                    ObjectPayload::Credential { material_state, .. }
                    | ObjectPayload::ManagedKey { material_state, .. },
                ..
            } = &row.state
            else {
                return None;
            };
            let material = match material_state {
                MaterialState::Present => LocalMaterial::Available(SecretHandle::new()),
                MaterialState::Missing => LocalMaterial::Missing,
                MaterialState::Cleared => LocalMaterial::Cleared,
                MaterialState::LocalOnly => LocalMaterial::LocalOnly,
            };
            Some((row.object, material))
        })
        .collect();
    LocalView {
        config_space_id: ConfigSpaceId::new(),
        local_generation: 1,
        credential_generation: 1,
        objects: rows,
        memory_order,
        materials,
    }
}
fn sync(base: &MergeBaseline, local: &LocalView, remote: &Dataset, n: u128) -> MergeOutput {
    execute(
        base,
        local,
        remote,
        n,
        &Associations::default(),
        &BTreeMap::new(),
        &[],
    )
}

fn execute(
    base: &MergeBaseline,
    local: &LocalView,
    remote: &Dataset,
    n: u128,
    associations: &Associations,
    material_evidence: &BTreeMap<ObjectRef, MaterialEvidence>,
    decisions: &[Decision],
) -> MergeOutput {
    merge(MergeInput {
        base,
        local,
        remote,
        scope: &Scope::default(),
        associations,
        material_evidence,
        decisions,
        publication: publication(n),
    })
    .map_err(|err| format!("{err:?}"))
    .unwrap()
}

fn common(rows: Vec<Revision>, orders: Vec<MemoryOrder>) -> MergeBaseline {
    let local = view(rows.clone(), orders.clone());
    let same = root(rows, orders);
    let first = sync(&MergeBaseline::empty(dataset_id()), &local, &same, 1);
    assert!(first.candidate_remote.is_none());
    assert!(first.local_operations.upsert_objects.is_empty());
    first.next_baseline
}

fn row(ds: &Dataset, object: ObjectRef) -> &Revision {
    ds.objects.iter().find(|row| row.object == object).unwrap()
}
fn field(row: &Revision, key: &str) -> Value {
    let RevisionState::Live {
        payload: ObjectPayload::Record { fields },
        ..
    } = &row.state
    else {
        panic!("expected a record")
    };
    fields.get(key).cloned().unwrap_or_default()
}
fn tombstone(object: ObjectRef, n: u128, parent: u128) -> Revision {
    Revision {
        object,
        revision: revision(n),
        parent_revisions: vec![revision(parent)],
        updated_at: at(),
        state: RevisionState::Tombstone { deleted_at: at() },
    }
}
fn connection_link(target: ObjectRef) -> ObjectLink {
    ObjectLink {
        relation: LinkKind::Connection,
        target,
    }
}

fn memory(object: ObjectRef, owner: ObjectRef, versions: &[(u128, &str, bool, bool)]) -> Revision {
    let mut history = Vec::new();
    let mut parents = Vec::new();
    for &(n, body, pinned, archived) in versions {
        history.push(json!({
            "revision": revision(n), "parentRevisions": parents, "title": "Synthetic note",
            "body": body, "pinned": pinned, "archived": archived, "tags": [], "category": null,
        }));
        parents = vec![revision(n)];
    }
    let &(n, body, pinned, archived) = versions.last().unwrap();
    let prior = versions
        .iter()
        .rev()
        .nth(1)
        .map(|(n, _, _, _)| vec![*n])
        .unwrap_or_default();
    record(
        object,
        n,
        &prior,
        json!({
            "title": "Synthetic note", "body": body, "pinned": pinned, "archived": archived, "tags": [],
            "category": null, "history": history,
        }),
        vec![connection_link(owner)],
    )
}

fn order(owner: ObjectRef, n: u128, parent: Option<u128>, entries: &[ObjectRef]) -> MemoryOrder {
    MemoryOrder {
        connection_id: owner.id,
        revision: revision(n),
        parent_revisions: parent.map(revision).into_iter().collect(),
        entry_ids: entries.iter().map(|o| o.id).collect(),
    }
}

#[test]
fn disjoint_host_fields_and_independent_objects_merge_deterministically() {
    let a = object(ObjectKind::Connection, 1);
    let b = object(ObjectKind::Connection, 2);
    let c = object(ObjectKind::Connection, 3);
    let base = common(vec![host(a, 1, &[], "old", "service")], vec![]);
    let local = view(
        vec![
            host(a, 2, &[1], "renamed", "service"),
            host(b, 4, &[], "local", "service"),
        ],
        vec![],
    );
    let remote = root(
        vec![
            host(a, 3, &[1], "old", "database"),
            host(c, 5, &[], "remote", "service"),
        ],
        vec![],
    );
    let plan = sync(&base, &local, &remote, 2);
    let repeat = sync(&base, &local, &remote, 2);
    let target = plan.candidate_remote.unwrap();
    assert_eq!(
        serde_json::to_value(&target).unwrap(),
        serde_json::to_value(repeat.candidate_remote).unwrap()
    );
    let merged = row(&target, a);
    assert_eq!(merged.parent_revisions, vec![revision(2), revision(3)]);
    assert_eq!(field(merged, "alias"), "renamed");
    assert_eq!(field(merged, "role"), "database");
    assert_eq!(target.objects.len(), 3);
    let local_after = view(target.objects.clone(), vec![]);
    let again = sync(&plan.next_baseline, &local_after, &target, 3);
    assert!(again.candidate_remote.is_none());
    assert!(again.local_operations.upsert_objects.is_empty());
}

#[test]
fn a_conflicting_profile_field_keeps_its_original_base_while_other_fields_advance() {
    let owner = object(ObjectKind::Connection, 1);
    let profile = object(ObjectKind::Profile, 4);
    let owner_row = host(owner, 1, &[], "one", "service");
    let profile_rev = |n, parents: &[u128], identity, sudo, su, version| {
        record(
            profile,
            n,
            parents,
            json!({"identity": identity, "sudo": sudo, "su": su, "system": {"name": "Linux", "version": version}}),
            vec![connection_link(owner)],
        )
    };
    let base = common(
        vec![
            owner_row.clone(),
            profile_rev(10, &[], "unknown", "unknown", "unknown", "1"),
        ],
        vec![],
    );
    let local = view(
        vec![
            owner_row.clone(),
            profile_rev(11, &[10], "user", "available", "unknown", "1"),
        ],
        vec![],
    );
    let remote = root(
        vec![
            owner_row.clone(),
            profile_rev(12, &[10], "root", "unknown", "unavailable", "2"),
        ],
        vec![],
    );
    let output = sync(&base, &local, &remote, 2);
    assert_eq!(output.conflicts.len(), 1);
    assert_eq!(output.next_baseline.revision(profile), Some(revision(10)));
    let current_remote = output.candidate_remote.unwrap();
    let left = output.local_operations.upsert_objects[0].clone();
    assert_eq!(field(&left, "identity"), "user");
    assert_eq!(field(&left, "su"), "unavailable");
    assert_eq!(field(row(&current_remote, profile), "sudo"), "available");
    assert_eq!(
        field(row(&current_remote, profile), "system")["version"],
        "2"
    );
    let after = view(vec![owner_row, left], vec![]);
    let retry = sync(&output.next_baseline, &after, &current_remote, 3);
    assert!(retry.candidate_remote.is_none());
    assert_eq!(retry.conflicts, output.conflicts);
    let decided = execute(
        &retry.next_baseline,
        &after,
        &current_remote,
        4,
        &Associations::default(),
        &BTreeMap::new(),
        &[Decision {
            conflict_id: retry.conflicts[0].conflict_id,
            choice: DecisionChoice::UseRemote {},
        }],
    );
    let converged = decided.candidate_remote.unwrap();
    let local_after = view(converged.objects.clone(), vec![]);
    assert!(sync(&decided.next_baseline, &local_after, &converged, 5)
        .candidate_remote
        .is_none());
}

#[test]
fn divergent_passwords_leave_the_other_hosts_memory_free_to_publish_then_resolve_once() {
    let a = object(ObjectKind::Connection, 1);
    let b = object(ObjectKind::Connection, 2);
    let login = object(ObjectKind::Credential, 3);
    let note = object(ObjectKind::Memory, 4);
    let host_a = host(a, 1, &[], "alpha", "service");
    let host_b = host(b, 2, &[], "bravo", "service");
    let base = common(
        vec![
            host_a.clone(),
            host_b.clone(),
            credential(login, 3, &[], a, MaterialState::Present),
        ],
        vec![],
    );
    let l_credential = credential(login, 4, &[3], a, MaterialState::Present);
    let r_credential = credential(login, 5, &[3], a, MaterialState::Present);
    let local = view(
        vec![
            host_a.clone(),
            host_b.clone(),
            l_credential.clone(),
            memory(note, b, &[(6, "first", false, false)]),
        ],
        vec![order(b, 7, None, &[note])],
    );
    let remote = root(vec![host_a, host_b, r_credential.clone()], vec![]);
    let output = sync(&base, &local, &remote, 2);
    let published = output.candidate_remote.unwrap();
    assert_eq!(row(&published, login).revision, r_credential.revision);
    assert_eq!(row(&published, note).revision, revision(6));
    assert_eq!(
        output.remote_materials[&login],
        MaterialSource::Remote(login)
    );
    assert_eq!(output.next_baseline.revision(login), Some(revision(3)));
    assert_eq!(output.next_baseline.revision(note), Some(revision(6)));
    assert_eq!(output.conflicts.len(), 1);
    assert_eq!(
        output.conflicts[0].reason,
        ConflictReason::CredentialChanged
    );
    assert_eq!(output.dependency_groups[0].members, vec![login]);
    let retry = sync(&output.next_baseline, &local, &published, 3);
    assert!(retry.candidate_remote.is_none());
    assert_eq!(retry.conflicts, output.conflicts);
    let resolution = execute(
        &retry.next_baseline,
        &local,
        &published,
        4,
        &Associations::default(),
        &BTreeMap::new(),
        &[Decision {
            conflict_id: retry.conflicts[0].conflict_id,
            choice: DecisionChoice::KeepLocal {},
        }],
    );
    let accepted = resolution.candidate_remote.unwrap();
    assert_eq!(
        row(&accepted, login).parent_revisions,
        vec![l_credential.revision, r_credential.revision]
    );
    assert_eq!(
        resolution.remote_materials[&login],
        MaterialSource::Local(login)
    );
    let after = view(accepted.objects.clone(), accepted.memory_order.clone());
    let clean = sync(&resolution.next_baseline, &after, &accepted, 5);
    assert!(clean.conflicts.is_empty());
    assert!(clean.candidate_remote.is_none());
}

#[test]
fn comparison_is_bound_to_the_observed_revisions() {
    let host_id = object(ObjectKind::Connection, 1);
    let login = object(ObjectKind::Credential, 2);
    let rows = vec![
        host(host_id, 1, &[], "alpha", "service"),
        credential(login, 5, &[], host_id, MaterialState::Present),
    ];
    let local = view(rows.clone(), vec![]);
    let remote = root(rows, vec![]);
    for (second, error) in [
        (4, ContractError::PlanStale),
        (5, ContractError::InvalidPackage),
    ] {
        let evidence = MaterialEvidence {
            local_remote: Some(MaterialComparison {
                first: revision(5),
                second: revision(second),
                equal: false,
            }),
            ..Default::default()
        };
        let result = merge(MergeInput {
            base: &MergeBaseline::empty(dataset_id()),
            local: &local,
            remote: &remote,
            scope: &Scope::default(),
            associations: &Associations::default(),
            material_evidence: &BTreeMap::from([(login, evidence)]),
            decisions: &[],
            publication: publication(10),
        });
        assert_eq!(result.err(), Some(error));
    }
}

#[test]
fn equal_bound_comparison_preserves_the_local_value_and_missing_does_not_clear() {
    let a = object(ObjectKind::Connection, 1);
    let login = object(ObjectKind::Credential, 3);
    let owner = host(a, 1, &[], "alpha", "service");
    let remote = root(
        vec![
            owner.clone(),
            credential(login, 5, &[], a, MaterialState::Present),
        ],
        vec![],
    );
    let local = view(
        vec![
            owner.clone(),
            credential(login, 4, &[], a, MaterialState::Present),
        ],
        vec![],
    );
    let evidence = BTreeMap::from([(
        login,
        MaterialEvidence {
            local_remote: Some(MaterialComparison {
                first: revision(4),
                second: revision(5),
                equal: true,
            }),
            ..Default::default()
        },
    )]);
    let base = MergeBaseline::empty(dataset_id());
    let selected = execute(
        &base,
        &local,
        &remote,
        2,
        &Associations::default(),
        &evidence,
        &[],
    );
    assert!(selected.conflicts.is_empty());
    assert!(selected.candidate_remote.is_none());
    assert_eq!(
        selected.local_operations.materials[&login],
        MaterialSource::Local(login)
    );

    let missing = view(
        vec![owner, credential(login, 8, &[], a, MaterialState::Missing)],
        vec![],
    );
    let resolved = sync(&base, &missing, &remote, 3);
    assert!(resolved.conflicts.is_empty());
    assert!(resolved.candidate_remote.is_none());
    assert_eq!(
        resolved.local_operations.materials[&login],
        MaterialSource::Remote(login)
    );

    let mut locked = local;
    locked.materials.insert(login, LocalMaterial::Locked);
    let pending = sync(&base, &locked, &remote, 4);
    assert_eq!(pending.needs_credentials, vec![login]);
    assert!(pending.local_operations.upsert_objects.is_empty());
    assert!(pending.next_baseline.revision(login).is_none());
}

#[test]
fn association_remaps_owner_slots_and_preserves_a_remote_first_memory_sequence() {
    let l_host = object(ObjectKind::Connection, 1);
    let r_host = object(ObjectKind::Connection, 2);
    let l_cred = object(ObjectKind::Credential, 3);
    let r_cred = object(ObjectKind::Credential, 4);
    let l_mem = object(ObjectKind::Memory, 5);
    let r_mem = object(ObjectKind::Memory, 6);
    let base = MergeBaseline::empty(dataset_id());
    let local = view(
        vec![
            host(l_host, 1, &[], "same", "service"),
            credential(l_cred, 3, &[], l_host, MaterialState::Present),
            memory(l_mem, l_host, &[(5, "local memory", false, false)]),
        ],
        vec![order(l_host, 7, None, &[l_mem])],
    );
    let remote = root(
        vec![
            host(r_host, 2, &[], "same", "service"),
            credential(r_cred, 4, &[], r_host, MaterialState::Present),
            memory(r_mem, r_host, &[(6, "remote memory", false, false)]),
        ],
        vec![order(r_host, 8, None, &[r_mem])],
    );
    let associations = Associations {
        candidates: BTreeMap::from([(l_host, vec![r_host])]),
        ..Default::default()
    };
    let preview = execute(
        &base,
        &local,
        &remote,
        2,
        &associations,
        &BTreeMap::new(),
        &[],
    );
    assert!(preview.candidate_remote.is_none());
    assert!(preview.local_operations.upsert_objects.is_empty());
    assert_eq!(preview.conflicts.len(), 1);
    assert!(preview.conflicts[0].dependencies.contains(&l_cred));
    assert!(preview.conflicts[0].dependencies.contains(&r_mem));

    let evidence = BTreeMap::from([(
        r_cred,
        MaterialEvidence {
            local_remote: Some(MaterialComparison {
                first: revision(3),
                second: revision(4),
                equal: true,
            }),
            ..Default::default()
        },
    )]);
    let accepted = execute(
        &base,
        &local,
        &remote,
        2,
        &associations,
        &evidence,
        &[Decision {
            conflict_id: preview.conflicts[0].conflict_id,
            choice: DecisionChoice::Associate { target: r_host },
        }],
    );
    assert!(accepted.conflicts.is_empty());
    assert_eq!(accepted.local_operations.associations[&l_host], r_host);
    assert_eq!(accepted.local_operations.associations[&l_cred], r_cred);
    assert_eq!(
        accepted.local_operations.materials[&r_cred],
        MaterialSource::Local(l_cred)
    );
    let cloud = accepted.candidate_remote.unwrap();
    assert!(cloud
        .objects
        .iter()
        .all(|row| row.object != l_host && row.object != l_cred));
    assert_eq!(cloud.memory_order[0].connection_id, r_host.id);
    assert_eq!(cloud.memory_order[0].entry_ids, vec![r_mem.id, l_mem.id]);
    assert!(accepted
        .local_operations
        .invalidate_memory_cursors
        .contains(&r_host.id));
}

#[test]
fn offline_deleted_objects_stay_deleted_and_same_name_recreation_has_a_new_identity() {
    let a = object(ObjectKind::Connection, 1);
    let old = object(ObjectKind::Snippet, 2);
    let new = object(ObjectKind::Snippet, 3);
    let host = host(a, 1, &[], "alpha", "service");
    let snippet = |object, n, parents: &[u128], body| {
        record(
            object,
            n,
            parents,
            json!({"name": "deploy", "command": body}),
            vec![],
        )
    };
    let original = snippet(old, 2, &[], "synthetic");
    let base = common(vec![host.clone(), original.clone()], vec![]);
    let cloud = root(vec![host.clone(), tombstone(old, 3, 2)], vec![]);
    let offline = view(vec![host.clone(), original.clone()], vec![]);
    let received = sync(&base, &offline, &cloud, 2);
    assert!(received.candidate_remote.is_none());
    assert!(matches!(
        received.local_operations.upsert_objects[0].state,
        RevisionState::Tombstone { .. }
    ));

    let later = root(
        vec![
            host.clone(),
            tombstone(old, 3, 2),
            snippet(new, 4, &[], "replacement"),
        ],
        vec![],
    );
    let old_replica = view(vec![host.clone(), original], vec![]);
    let reconciled = sync(&received.next_baseline, &old_replica, &later, 3);
    assert!(reconciled.conflicts.is_empty());
    assert!(reconciled.candidate_remote.is_none());
    assert_eq!(reconciled.next_baseline.revision(old), Some(revision(3)));
    assert_eq!(reconciled.next_baseline.revision(new), Some(revision(4)));

    let edited = view(vec![host, snippet(old, 5, &[2], "different")], vec![]);
    let conflict = sync(&base, &edited, &cloud, 4);
    assert_eq!(
        conflict.conflicts[0].reason,
        ConflictReason::DeleteVersusEdit
    );
    assert!(conflict.candidate_remote.is_none());
    assert!(conflict.local_operations.upsert_objects.is_empty());
}

#[test]
fn deletion_of_a_shared_managed_key_is_held_if_either_side_adds_a_reference() {
    let a = object(ObjectKind::Connection, 1);
    let b = object(ObjectKind::Connection, 2);
    let key = object(ObjectKind::ManagedKey, 3);
    let key_row = Revision {
        object: key,
        revision: revision(3),
        parent_revisions: vec![],
        updated_at: at(),
        state: RevisionState::Live {
            payload: ObjectPayload::ManagedKey {
                fields: BTreeMap::new(),
                material_state: MaterialState::Present,
            },
            references: vec![],
        },
    };
    let a_row = host(a, 1, &[], "one", "service");
    let base = common(vec![a_row.clone(), key_row.clone()], vec![]);
    let local = view(vec![a_row.clone(), tombstone(key, 4, 3)], vec![]);
    let mut b_row = host(b, 2, &[], "two", "service");
    let RevisionState::Live { references, .. } = &mut b_row.state else {
        unreachable!()
    };
    references.push(ObjectLink {
        relation: LinkKind::ManagedKey,
        target: key,
    });
    let cloud = root(vec![a_row, b_row, key_row], vec![]);
    let output = sync(&base, &local, &cloud, 2);
    assert!(output.candidate_remote.is_none());
    assert!(output.local_operations.upsert_objects.is_empty());
    assert_eq!(output.dependency_groups.len(), 1);
    assert!(output.dependency_groups[0].members.contains(&key));
    assert!(output.dependency_groups[0].members.contains(&b));
    assert_eq!(output.next_baseline.revision(key), Some(revision(3)));
}

#[test]
fn memory_forks_preserve_history_pin_and_archive_and_signal_cursor_invalidation() {
    let a = object(ObjectKind::Connection, 1);
    let m = object(ObjectKind::Memory, 2);
    let n = object(ObjectKind::Memory, 3);
    let o = object(ObjectKind::Memory, 4);
    let anchor = host(a, 1, &[], "one", "service");
    let first = (10, "original", false, false);
    let memo = memory(n, a, &[(13, "next note", false, false)]);
    let base_order = order(a, 20, None, &[m, n]);
    let base = common(
        vec![anchor.clone(), memory(m, a, &[first]), memo.clone()],
        vec![base_order],
    );
    let local = view(
        vec![
            anchor.clone(),
            memory(m, a, &[first, (11, "local edit", true, false)]),
            memo.clone(),
        ],
        vec![order(a, 21, Some(20), &[n, m])],
    );
    let remote = root(
        vec![
            anchor,
            memory(m, a, &[first, (12, "original", false, true)]),
            memo,
            memory(o, a, &[(14, "new remote", false, false)]),
        ],
        vec![order(a, 22, Some(20), &[m, n, o])],
    );
    let result = sync(&base, &local, &remote, 2);
    let reordered = result.candidate_remote.unwrap();
    assert_eq!(reordered.memory_order[0].entry_ids, vec![n.id, m.id, o.id]);
    assert_eq!(
        result.changes.received, 1,
        "appending a received entry counts once"
    );
    assert_eq!(
        result.changes.published, 1,
        "a genuine relative reorder counts separately"
    );
    assert_eq!(row(&reordered, m).revision, revision(12));
    assert_eq!(result.next_baseline.revision(m), Some(revision(10)));
    let mut local_rows = local.objects.clone();
    local_rows.push(row(&reordered, o).clone());
    let with_order = view(local_rows, reordered.memory_order.clone());
    let applied = execute(
        &result.next_baseline,
        &with_order,
        &reordered,
        3,
        &Associations::default(),
        &BTreeMap::new(),
        &[Decision {
            conflict_id: result.conflicts[0].conflict_id,
            choice: DecisionChoice::KeepLocal {},
        }],
    );
    let published = applied.candidate_remote.unwrap();
    let resolved = row(&published, m);
    assert_eq!(resolved.parent_revisions, vec![revision(11), revision(12)]);
    assert_eq!(field(resolved, "body"), "local edit");
    assert_eq!(field(resolved, "pinned"), true);
    let history = field(resolved, "history");
    assert_eq!(history.as_array().unwrap().len(), 4);
    assert_eq!(history[1]["archived"], true);
    assert!(applied
        .local_operations
        .invalidate_memory_cursors
        .contains(&a.id));

    let l_after = view(published.objects.clone(), published.memory_order.clone());
    let clean = sync(&applied.next_baseline, &l_after, &published, 4);
    assert!(clean.candidate_remote.is_none());
    assert!(clean.conflicts.is_empty());
}

#[test]
fn route_change_isolates_the_bound_profile_and_does_not_apply_other_accounts_data() {
    let a = object(ObjectKind::Connection, 1);
    let p = object(ObjectKind::Profile, 2);
    let s = object(ObjectKind::Snippet, 3);
    let old = host(a, 1, &[], "one", "service");
    let base_p = record(
        p,
        2,
        &[],
        json!({"identity":"user", "sudo":"unknown"}),
        vec![connection_link(a)],
    );
    let base = common(vec![old.clone(), base_p.clone()], vec![]);
    let mut new_route = host(a, 3, &[1], "one", "service");
    let RevisionState::Live {
        payload: ObjectPayload::Record { fields },
        ..
    } = &mut new_route.state
    else {
        unreachable!()
    };
    fields.insert("loginAccount".into(), json!("different-account"));
    let local = view(vec![new_route, base_p], vec![]);
    let cloud = root(
        vec![
            old,
            record(
                p,
                4,
                &[2],
                json!({"identity":"user", "sudo":"available"}),
                vec![connection_link(a)],
            ),
            record(
                s,
                5,
                &[],
                json!({"name":"safe-snippet", "command":"synthetic"}),
                vec![],
            ),
        ],
        vec![],
    );
    let output = sync(&base, &local, &cloud, 2);
    assert_eq!(output.conflicts[0].reason, ConflictReason::IdentityChanged);
    assert!(output.conflicts[0].dependencies.contains(&p));
    assert_eq!(output.next_baseline.revision(p), Some(revision(2)));
    assert_eq!(output.local_operations.upsert_objects.len(), 1);
    assert_eq!(output.local_operations.upsert_objects[0].object, s);
}

#[test]
fn three_clients_append_in_publish_order_and_an_unrelated_offline_edit_converges() {
    let a = object(ObjectKind::Connection, 1);
    let one = object(ObjectKind::Memory, 2);
    let two = object(ObjectKind::Memory, 3);
    let three = object(ObjectKind::Memory, 4);
    let owner = host(a, 1, &[], "base", "service");
    let base = common(vec![owner.clone()], vec![]);
    let r_a = root(
        vec![
            owner.clone(),
            memory(one, a, &[(10, "first", false, false)]),
        ],
        vec![order(a, 20, None, &[one])],
    );
    let l_b = view(
        vec![owner, memory(two, a, &[(11, "second", false, false)])],
        vec![order(a, 21, None, &[two])],
    );
    let plan_b = sync(&base, &l_b, &r_a, 2);
    let r_b = plan_b.candidate_remote.unwrap();
    let l_c = view(
        vec![
            host(a, 2, &[1], "new alias", "service"),
            memory(three, a, &[(12, "third", false, false)]),
        ],
        vec![order(a, 22, None, &[three])],
    );
    let plan_c = sync(&base, &l_c, &r_b, 3);
    let r_c = plan_c.candidate_remote.unwrap();
    assert_eq!(
        r_c.memory_order[0].entry_ids,
        vec![one.id, two.id, three.id]
    );
    assert_eq!(field(row(&r_c, a), "alias"), "new alias");
    let b_after = view(r_b.objects.clone(), r_b.memory_order.clone());
    let b_final = sync(&plan_b.next_baseline, &b_after, &r_c, 4);
    assert!(b_final.candidate_remote.is_none());
    assert_eq!(b_final.next_baseline.revision(three), Some(revision(12)));
}

#[test]
fn selecting_only_credentials_cannot_move_a_value_across_a_changed_owner() {
    let a = object(ObjectKind::Connection, 1);
    let c = object(ObjectKind::Credential, 2);
    let old = host(a, 1, &[], "alpha", "service");
    let b_c = credential(c, 2, &[], a, MaterialState::Present);
    let base = common(vec![old.clone(), b_c.clone()], vec![]);
    let mut new = host(a, 3, &[1], "alpha", "service");
    let RevisionState::Live {
        payload: ObjectPayload::Record { fields },
        ..
    } = &mut new.state
    else {
        unreachable!()
    };
    fields.insert("loginAccount".into(), json!("second-account"));
    let local = view(vec![new, b_c], vec![]);
    let remote = root(
        vec![old, credential(c, 4, &[2], a, MaterialState::Present)],
        vec![],
    );
    let output = merge(MergeInput {
        base: &base,
        local: &local,
        remote: &remote,
        scope: &Scope(vec![ObjectKind::Credential]),
        associations: &Associations::default(),
        material_evidence: &BTreeMap::new(),
        decisions: &[],
        publication: publication(2),
    })
    .unwrap();
    assert_eq!(output.conflicts.len(), 1);
    assert_eq!(output.conflicts[0].object, c);
    assert_eq!(output.conflicts[0].dependencies, vec![a]);
    assert!(output.local_operations.materials.is_empty());
    assert_eq!(output.next_baseline.revision(c), Some(revision(2)));
}

#[test]
fn an_out_of_scope_dependent_prevents_associating_the_owner_in_place() {
    let a = object(ObjectKind::Connection, 1);
    let b = object(ObjectKind::Connection, 2);
    let c = object(ObjectKind::Credential, 3);
    let local = view(
        vec![
            host(a, 1, &[], "same", "service"),
            credential(c, 3, &[], a, MaterialState::Present),
        ],
        vec![],
    );
    let remote = root(vec![host(b, 2, &[], "same", "service")], vec![]);
    let associations = Associations {
        confirmed: BTreeMap::from([(a, b)]),
        ..Default::default()
    };
    let output = merge(MergeInput {
        base: &MergeBaseline::empty(dataset_id()),
        local: &local,
        remote: &remote,
        scope: &Scope(vec![ObjectKind::Connection]),
        associations: &associations,
        material_evidence: &BTreeMap::new(),
        decisions: &[],
        publication: publication(2),
    })
    .unwrap();
    assert!(output.local_operations.associations.is_empty());
    assert!(output.local_operations.upsert_objects.is_empty());
    assert!(output.candidate_remote.is_none());
    assert_eq!(
        output.conflicts[0].reason,
        ConflictReason::AssociationRequired
    );
    assert!(output.conflicts[0].dependencies.contains(&c));
    assert!(!output.conflicts[0]
        .decisions
        .contains(&DecisionChoice::Associate { target: b }));
}

#[test]
fn an_explicit_clear_is_a_one_sided_change_against_the_present_base() {
    let a = object(ObjectKind::Connection, 1);
    let c = object(ObjectKind::Credential, 2);
    let owner = host(a, 1, &[], "alpha", "service");
    let present = credential(c, 2, &[], a, MaterialState::Present);
    let base = common(vec![owner.clone(), present.clone()], vec![]);
    let local = view(vec![owner.clone(), present], vec![]);
    let remote = root(
        vec![owner, credential(c, 3, &[2], a, MaterialState::Cleared)],
        vec![],
    );
    let output = sync(&base, &local, &remote, 2);
    assert!(output.conflicts.is_empty());
    assert!(output.candidate_remote.is_none());
    assert!(output.local_operations.materials.is_empty());
    let clear = &output.local_operations.upsert_objects[0];
    assert!(matches!(
        &clear.state,
        RevisionState::Live {
            payload: ObjectPayload::Credential {
                material_state: MaterialState::Cleared,
                ..
            },
            ..
        }
    ));
    assert_eq!(output.next_baseline.revision(c), Some(clear.revision));
}

#[test]
fn restoring_an_archived_memory_fast_forwards_through_a_new_revision() {
    let a = object(ObjectKind::Connection, 1);
    let m = object(ObjectKind::Memory, 2);
    let owner = host(a, 1, &[], "alpha", "service");
    let history = [
        (2, "original", false, false),
        (3, "current", false, false),
        (4, "current", false, true),
    ];
    let old = memory(m, a, &history);
    let order = order(a, 5, None, &[m]);
    let base = common(vec![owner.clone(), old.clone()], vec![order.clone()]);
    let local = view(vec![owner.clone(), old], vec![order.clone()]);
    let remote = root(
        vec![
            owner,
            memory(
                m,
                a,
                &[&history[..], &[(6, "original", false, false)]].concat(),
            ),
        ],
        vec![order],
    );
    let output = sync(&base, &local, &remote, 2);
    assert!(output.conflicts.is_empty());
    assert!(output.candidate_remote.is_none());
    let restored = &output.local_operations.upsert_objects[0];
    assert_eq!(restored.revision, revision(6));
    assert_eq!(field(restored, "archived"), false);
    assert_eq!(field(restored, "body"), "original");
    assert!(output.local_operations.invalidate_memory_cursors.is_empty());
}

#[test]
fn identical_memory_history_ids_with_changed_content_fail_the_entire_merge() {
    let a = object(ObjectKind::Connection, 1);
    let m = object(ObjectKind::Memory, 2);
    let owner = host(a, 1, &[], "alpha", "service");
    let order = order(a, 5, None, &[m]);
    let local = view(
        vec![
            owner.clone(),
            memory(
                m,
                a,
                &[(2, "first", false, false), (3, "second", false, false)],
            ),
        ],
        vec![order.clone()],
    );
    let remote = root(
        vec![
            owner,
            memory(
                m,
                a,
                &[(2, "damaged", false, false), (4, "third", false, false)],
            ),
        ],
        vec![order],
    );
    let outcome = merge(MergeInput {
        base: &MergeBaseline::empty(dataset_id()),
        local: &local,
        remote: &remote,
        scope: &Scope::default(),
        associations: &Associations::default(),
        material_evidence: &BTreeMap::new(),
        decisions: &[],
        publication: publication(2),
    });
    assert!(matches!(outcome, Err(ContractError::InvalidPackage)));
}

#[test]
fn playbook_fields_merge_while_executable_behavior_waits_for_confirmation() {
    let p = object(ObjectKind::Playbook, 1);
    let b = object(ObjectKind::BehaviorSetting, 2);
    let playbook = |n, parents: &[u128], description, command| {
        record(
            p,
            n,
            parents,
            json!({"name": "maintenance", "description": description, "steps":[{"command":command}]}),
            vec![],
        )
    };
    let behavior = |n, parents: &[u128], level| Revision {
        object: b,
        revision: revision(n),
        parent_revisions: parents.iter().map(|&n| revision(n)).collect(),
        updated_at: at(),
        state: RevisionState::Live {
            payload: ObjectPayload::BehaviorSetting {
                setting: BehaviorSettingKind::PlaybookRisk,
                fields: BTreeMap::from([("riskOverride".into(), json!(level))]),
            },
            references: vec![ObjectLink {
                relation: LinkKind::Playbook,
                target: p,
            }],
        },
    };
    let base = common(
        vec![
            playbook(1, &[], "original", "dry"),
            behavior(2, &[], "high"),
        ],
        vec![],
    );
    let local = view(
        vec![
            playbook(3, &[1], "local description", "dry"),
            behavior(2, &[], "high"),
        ],
        vec![],
    );
    let remote = root(
        vec![
            playbook(4, &[1], "original", "synthetic step"),
            behavior(5, &[2], "low"),
        ],
        vec![],
    );
    let scope = Scope(vec![ObjectKind::Playbook, ObjectKind::BehaviorSetting]);
    let preview = merge(MergeInput {
        base: &base,
        local: &local,
        remote: &remote,
        scope: &scope,
        associations: &Associations::default(),
        material_evidence: &BTreeMap::new(),
        decisions: &[],
        publication: publication(2),
    })
    .unwrap();
    assert_eq!(
        preview.conflicts[0].reason,
        ConflictReason::BehaviorApproval
    );
    assert_eq!(preview.changes.needs_confirmation, 1);
    let candidate = preview.candidate_remote.unwrap();
    assert_eq!(
        field(row(&candidate, p), "description"),
        "local description"
    );
    assert_eq!(
        field(row(&candidate, p), "steps")[0]["command"],
        "synthetic step"
    );
    assert_eq!(row(&candidate, b).revision, revision(5));
    assert!(preview
        .local_operations
        .upsert_objects
        .iter()
        .all(|row| row.object != b));
}
