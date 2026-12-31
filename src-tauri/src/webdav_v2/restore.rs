//! Local-only restore planning. The current shared head and its baseline are
//! independent of the archive. WDV-12 owns all application and rollback.
use std::collections::{BTreeMap, BTreeSet};

use serde_json::Value;

use super::{
    conflict::{describe, Issue},
    contract::*,
    identity::{fields, stable_id},
    merge::{self, MergeBaseline, MergeInput, MergeOutput},
};

pub(crate) fn plan(
    operation: Operation,
    input: MergeInput<'_>,
) -> Result<MergeOutput, ContractError> {
    if !matches!(
        operation,
        Operation::RestoreMerge | Operation::RestoreReplaceScope
    ) {
        return Err(ContractError::InvalidRequest);
    }
    input.remote.validate()?;
    input.local.validate()?;
    if input.base.dataset_id != input.remote.dataset_id {
        return Err(ContractError::TargetChanged);
    }
    let mut archive = historical_view(input.remote);
    let mut remaining: BTreeMap<_, _> = input
        .decisions
        .iter()
        .map(|row| (row.conflict_id, *row))
        .collect();
    if remaining.len() != input.decisions.len() {
        return Err(ContractError::InvalidRequest);
    }
    let pending = if operation == Operation::RestoreReplaceScope {
        offer_scope_deletions(&input, &mut archive, &mut remaining)?
    } else {
        vec![]
    };
    let decisions = remaining.into_values().collect::<Vec<_>>();
    // The shared head's base says nothing about when the archived view was
    // last common. Do not apply old tombstones, or advance the shared cursor.
    let baseline = MergeBaseline::empty(input.remote.dataset_id);
    let mut output = merge::merge(MergeInput {
        base: &baseline,
        remote: &archive,
        decisions: &decisions,
        ..input
    })?;
    // A V1 download may contain a credential reference without its vault.
    // Preserve the missing slot locally only if its owner was actually imported.
    // Never change an existing material, or infer an explicit clear.
    let local = &mut output.local_operations.upsert_objects;
    let present: BTreeSet<_> = input
        .local
        .objects
        .iter()
        .chain(local.iter())
        .map(|r| r.object)
        .collect();
    for row in &archive.objects {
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
            if output.needs_credentials.contains(&row.object)
                && present.contains(owner)
                && !present.contains(&row.object)
            {
                local.push(row.clone());
            }
        }
    }
    output.candidate_remote = None;
    output.remote_materials.clear();
    output.next_baseline = input.base.clone();
    output.changes.published = 0;
    output.changes.merged = 0;
    output.changes.deletions = output
        .local_operations
        .upsert_objects
        .iter()
        .filter(|row| matches!(row.state, RevisionState::Tombstone { .. }))
        .count() as u64;
    let (conflicts, groups) = describe(archive.dataset_id, pending);
    output.changes.needs_confirmation += conflicts.len() as u64;
    output.conflicts.extend(conflicts);
    output
        .conflicts
        .sort_by_key(|conflict| (conflict.object, conflict.conflict_id));
    output.changes.conflicts = output.conflicts.len() as u64;
    output.dependency_groups.extend(groups);
    Ok(output)
}

fn historical_view(history: &Dataset) -> Dataset {
    Dataset {
        schema_version: history.schema_version,
        required_features: history.required_features.clone(),
        dataset_id: history.dataset_id,
        commit: history.commit.clone(),
        memory_order: history.memory_order.clone(),
        objects: history
            .objects
            .iter()
            .filter(|row| matches!(row.state, RevisionState::Live { .. }))
            .cloned()
            .collect(),
    }
}

fn offer_scope_deletions(
    input: &MergeInput<'_>,
    archive: &mut Dataset,
    decisions: &mut BTreeMap<ConflictId, Decision>,
) -> Result<Vec<Issue>, ContractError> {
    // A scoped replacement offers deletion of local-only objects as a
    // decision. An omitted V1 slot never proposes a credential clear or a
    // key deletion, and a same-name collision still requires identity review.
    let archived: BTreeSet<_> = archive.objects.iter().map(|row| row.object).collect();
    let archived_aliases: BTreeSet<_> = archive
        .objects
        .iter()
        .filter(|row| row.object.kind == ObjectKind::Connection)
        .filter_map(alias)
        .collect();
    let mut pending = Vec::new();
    let mut tombstones = Vec::new();
    for row in input.local.objects.iter().filter(|row| {
        let object = row.object;
        matches!(row.state, RevisionState::Live { .. })
            && input.scope.0.contains(&object.kind)
            && !archived.contains(&object)
            && !input.associations.confirmed.contains_key(&object)
            && !input.associations.candidates.contains_key(&object)
            && !matches!(object.kind, ObjectKind::Credential | ObjectKind::ManagedKey)
            && !fields(row)
                .is_some_and(|fields| fields.get("isDefault") == Some(&Value::Bool(true)))
            && !(object.kind == ObjectKind::Connection
                && alias(row).is_some_and(|name| archived_aliases.contains(name)))
    }) {
        let issue = Issue::new(
            row.object,
            ConflictReason::DeleteVersusEdit,
            "restore-scope-absence",
        )
        .sides();
        match decisions
            .remove(&issue.id(archive.dataset_id))
            .map(|decision| decision.choice)
        {
            Some(DecisionChoice::UseRemote {}) => {
                let revision = RevisionId::try_from(stable_id(
                    "restore-scope-delete",
                    &(
                        archive.dataset_id,
                        archive.commit.commit_id,
                        row.object,
                        row.revision,
                    ),
                ))?;
                let deleted_at = input.publication.created_at;
                tombstones.push(Revision {
                    object: row.object,
                    revision,
                    parent_revisions: vec![row.revision],
                    updated_at: deleted_at,
                    state: RevisionState::Tombstone { deleted_at },
                });
            }
            Some(DecisionChoice::KeepLocal {}) => {}
            None | Some(DecisionChoice::Defer {}) => pending.push(issue),
            Some(_) => return Err(ContractError::InvalidRequest),
        }
    }
    archive.objects.extend(tombstones);
    Ok(pending)
}

fn alias(row: &Revision) -> Option<&str> {
    fields(row)?.get("alias")?.as_str()
}
