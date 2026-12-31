//! Redacted conflict descriptions and deterministic dependency groups.

use std::collections::{BTreeMap, BTreeSet};

use serde::Serialize;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::contract::{
    Conflict, ConflictId, ConflictReason, ContractError, DatasetId, Decision, DecisionChoice,
    ObjectRef,
};

/// Dependencies may include objects outside the selected scope. Only the
/// conflict's primary object is offered as a decision in the G1 plan.
pub struct DependencyGroup {
    pub members: Vec<ObjectRef>,
    pub conflicts: Vec<ConflictId>,
}

#[derive(Clone)]
pub(super) struct Issue {
    pub object: ObjectRef,
    pub reason: ConflictReason,
    pub part: String,
    pub members: BTreeSet<ObjectRef>,
    pub choices: Vec<DecisionChoice>,
}

impl Issue {
    pub(super) fn new(object: ObjectRef, reason: ConflictReason, part: impl Into<String>) -> Self {
        Self {
            object,
            reason,
            part: part.into(),
            members: BTreeSet::from([object]),
            choices: vec![DecisionChoice::Defer {}],
        }
    }

    pub(super) fn sides(mut self) -> Self {
        self.choices
            .extend([DecisionChoice::KeepLocal {}, DecisionChoice::UseRemote {}]);
        self
    }

    pub(super) fn id(&self, dataset: DatasetId) -> ConflictId {
        ConflictId::try_from(stable_id(&(
            "conflict",
            dataset,
            self.object,
            self.reason,
            &self.part,
        )))
        .expect("deterministic ID is non-nil")
    }
}

/// Derive identifiers from protocol metadata only. The plan binding, rather
/// than a conflict ID, authorizes a decision against a specific snapshot.
pub(super) fn stable_id(key: &impl Serialize) -> Uuid {
    let input = serde_json::to_vec(key).expect("merge identity keys are serializable");
    let digest = Sha256::digest(input);
    let mut bytes: [u8; 16] = digest[..16].try_into().expect("SHA-256 has 32 bytes");
    bytes[6] = (bytes[6] & 0x0f) | 0x80;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    Uuid::from_bytes(bytes)
}

pub(super) struct Decisions {
    provided: BTreeMap<ConflictId, DecisionChoice>,
    seen: BTreeSet<ConflictId>,
    dataset: DatasetId,
}

impl Decisions {
    pub(super) fn new(dataset: DatasetId, choices: &[Decision]) -> Result<Self, ContractError> {
        let provided: BTreeMap<_, _> = choices
            .iter()
            .map(|decision| (decision.conflict_id, decision.choice))
            .collect();
        if provided.len() != choices.len() {
            return Err(ContractError::InvalidRequest);
        }
        Ok(Self {
            provided,
            seen: BTreeSet::new(),
            dataset,
        })
    }

    pub(super) fn read(&mut self, issue: &Issue) -> Result<DecisionChoice, ContractError> {
        let id = issue.id(self.dataset);
        self.seen.insert(id);
        let choice = self
            .provided
            .get(&id)
            .copied()
            .unwrap_or(DecisionChoice::Defer {});
        if !issue.choices.contains(&choice) {
            return Err(ContractError::InvalidRequest);
        }
        Ok(choice)
    }

    pub(super) fn finish(self) -> Result<(), ContractError> {
        if self.provided.keys().all(|id| self.seen.contains(id)) {
            Ok(())
        } else {
            Err(ContractError::PlanStale)
        }
    }
}

pub(super) fn describe(
    dataset: DatasetId,
    issues: Vec<Issue>,
) -> (Vec<Conflict>, Vec<DependencyGroup>) {
    let mut indexed = BTreeMap::<_, Issue>::new();
    for issue in issues {
        indexed
            .entry(issue.id(dataset))
            .and_modify(|prior| prior.members.extend(&issue.members))
            .or_insert(issue);
    }

    let mut memberships = BTreeMap::<_, Vec<_>>::new();
    for (&id, issue) in &indexed {
        for member in &issue.members {
            memberships.entry(*member).or_default().push(id);
        }
    }
    let mut unvisited: BTreeSet<_> = indexed.keys().copied().collect();
    let mut conflicts = Vec::with_capacity(indexed.len());
    let mut groups = Vec::new();
    while let Some(id) = unvisited.pop_first() {
        let mut members = BTreeSet::new();
        let mut group_ids = BTreeSet::from([id]);
        let mut pending = vec![id];
        while let Some(member_id) = pending.pop() {
            for &object in &indexed[&member_id].members {
                if members.insert(object) {
                    for &linked in &memberships[&object] {
                        if unvisited.remove(&linked) {
                            group_ids.insert(linked);
                            pending.push(linked);
                        }
                    }
                }
            }
        }
        for id in &group_ids {
            let issue = &indexed[id];
            conflicts.push(Conflict {
                conflict_id: *id,
                object: issue.object,
                label: label(issue).into(),
                reason: issue.reason,
                decisions: issue.choices.clone(),
                dependencies: members
                    .iter()
                    .filter(|member| **member != issue.object)
                    .copied()
                    .collect(),
            });
        }
        groups.push(DependencyGroup {
            members: members.into_iter().collect(),
            conflicts: group_ids.into_iter().collect(),
        });
    }
    conflicts.sort_by_key(|conflict| (conflict.object, conflict.conflict_id));
    (conflicts, groups)
}

fn label(issue: &Issue) -> &'static str {
    use ConflictReason::*;
    match issue.reason {
        AssociationRequired => "Object association",
        IdentityChanged => "Connection or authentication binding",
        ConcurrentEdit => "Concurrent object edits",
        CredentialChanged => "Credential or managed key changed",
        DeleteVersusEdit => "Deletion and concurrent edit",
        ReferencedObject => "Dependent objects",
        NameCollision => "Object name collision",
        BehaviorApproval => "Behavior setting requires confirmation",
    }
}
