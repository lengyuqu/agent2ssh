//! Run the frozen G1 examples through the production merge boundary.
//! Expected counts and conflict owners come from the protocol, not the planner.
use agent2ssh::webdav_v2::{
    contract::*,
    merge::{merge, Associations, MergeBaseline, MergeInput, Publication},
};
use serde::Deserialize;
use std::collections::BTreeMap;

#[derive(Deserialize)]
struct Scenario {
    local: Vec<Revision>,
    remote: Dataset,
    plan: Plan,
    apply: ApplyRequest,
}

#[test]
fn frozen_plans_match_first_join_union_partial_and_pending_publication() {
    for (name, source) in [
        (
            "empty",
            include_str!("fixtures/webdav_v2/contract/empty-machine.json"),
        ),
        (
            "existing",
            include_str!("fixtures/webdav_v2/contract/existing-store.json"),
        ),
        (
            "partial",
            include_str!("fixtures/webdav_v2/contract/partial-conflict.json"),
        ),
        (
            "pending",
            include_str!("fixtures/webdav_v2/contract/unknown-outcome.json"),
        ),
    ] {
        let case: Scenario = serde_json::from_str(source).unwrap();
        let materials = case
            .local
            .iter()
            .filter(|r| r.object.kind == ObjectKind::Credential)
            .map(|r| (r.object, LocalMaterial::Available(SecretHandle::new())))
            .collect();
        let local = LocalView {
            config_space_id: ConfigSpaceId::new(),
            local_generation: 1,
            credential_generation: 1,
            objects: case.local,
            memory_order: vec![],
            materials,
        };
        local.validate().unwrap();
        let publication = Publication {
            commit_id: CommitId::new(),
            operation_id: case.apply.operation_id,
            created_at: case.plan.created_at,
        };
        // A fresh planner assigns its own conflict IDs. Omitting a decision
        // defers the conflict, just like the explicit defer in the example.
        let base = MergeBaseline::empty(case.remote.dataset_id);
        let compute = || {
            merge(MergeInput {
                base: &base,
                local: &local,
                remote: &case.remote,
                scope: &case.plan.scope,
                associations: &Associations::default(),
                material_evidence: &BTreeMap::new(),
                decisions: &[],
                publication,
            })
            .unwrap()
        };
        let result = compute();
        assert_eq!(result.changes, case.plan.changes, "{name}");
        assert_eq!(result.conflicts, compute().conflicts, "{name}");
        assert_eq!(result.conflicts.len(), case.plan.conflicts.len(), "{name}");
        for (actual, expected) in result.conflicts.iter().zip(&case.plan.conflicts) {
            assert_eq!(actual.object, expected.object);
            assert_eq!(actual.reason, expected.reason);
            assert_eq!(actual.dependencies, expected.dependencies);
            assert_eq!(result.next_baseline.revision(actual.object), None);
        }
        if let Some(candidate) = result.candidate_remote {
            candidate.validate().unwrap();
            assert_eq!(candidate.dataset_id, case.remote.dataset_id);
            assert_eq!(candidate.commit.operation_id, publication.operation_id);
            assert_eq!(candidate.commit.commit_id, publication.commit_id);
            assert!(candidate
                .commit
                .parent_commit_ids
                .contains(&case.remote.commit.commit_id));
            assert_eq!(candidate.objects.len(), 2);
        } else {
            assert_eq!(case.plan.changes.published, 0, "{name}");
        }
        if name == "partial" {
            let added = &result.local_operations.upsert_objects;
            assert_eq!(added.len(), 1);
            assert_eq!(added[0].object.kind, ObjectKind::Memory);
            assert_eq!(
                result.next_baseline.revision(added[0].object),
                Some(added[0].revision)
            );
            assert!(result.local_operations.materials.is_empty());
        }
    }
}
