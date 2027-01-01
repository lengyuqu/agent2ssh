//! Three-way merge over captured object metadata. The caller binds the plan to
//! its target, revalidates the captures, and publishes before advancing bases.

use std::collections::{BTreeMap, BTreeSet};

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::conflict::{describe, stable_id, Decisions, DependencyGroup, Issue};
use super::contract::*;

type Revisions = BTreeMap<ObjectRef, Revision>;
type Orders = BTreeMap<ObjectId, MemoryOrder>;
type Fields = BTreeMap<String, Value>;

/// A confirmed association uses the remote identity in the merged dataset.
/// The catalog must first establish that the objects may legally be associated.
#[derive(Default)]
pub struct Associations {
    pub confirmed: BTreeMap<ObjectRef, ObjectRef>,
    pub candidates: BTreeMap<ObjectRef, Vec<ObjectRef>>,
}

/// Captured revisions scope equality evidence to the comparison that produced
/// it. A known common revision can also prove an unchanged value on that side.
#[derive(Clone, Copy, Default)]
pub struct MaterialEvidence {
    pub local_remote: Option<MaterialComparison>,
    pub local_base: Option<MaterialComparison>,
    pub remote_base: Option<MaterialComparison>,
}

#[derive(Clone, Copy)]
pub struct MaterialComparison {
    pub first: RevisionId,
    pub second: RevisionId,
    pub equal: bool,
}

impl MaterialEvidence {
    // A comparison is valid for exactly two material versions. Reusing it
    // after a password edit could otherwise silently advance the common base.
    fn validate(
        self,
        local: Option<&Revision>,
        remote: Option<&Revision>,
        base: Option<&Revision>,
    ) -> Result<(), ContractError> {
        for (comparison, a, b) in [
            (self.local_remote, local, remote),
            (self.local_base, local, base),
            (self.remote_base, remote, base),
        ] {
            let Some(proof) = comparison else { continue };
            let (Some(a), Some(b)) = (a, b) else {
                return Err(ContractError::PlanStale);
            };
            if !proof.matches(a.revision, b.revision) {
                return Err(ContractError::PlanStale);
            }
            if !proof.equal && a.revision == b.revision {
                return Err(ContractError::InvalidPackage);
            }
        }
        Ok(())
    }
}

impl MaterialComparison {
    fn matches(self, a: RevisionId, b: RevisionId) -> bool {
        (self.first, self.second) == (a, b) || (self.first, self.second) == (b, a)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MaterialSource {
    Local(ObjectRef),
    Remote(ObjectRef),
}

/// Store in the protected target-bound baseline after publication and local
/// projection succeed. Common revisions contain metadata and no secret values.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MergeBaseline {
    pub dataset_id: DatasetId,
    objects: Vec<ObjectBaseline>,
    memory_order: Vec<MemoryOrder>,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ObjectBaseline {
    object: ObjectRef,
    common: Option<Revision>,
    fields: BTreeMap<String, Option<Value>>,
    links: BTreeMap<LinkKind, Option<ObjectRef>>,
}

impl MergeBaseline {
    pub fn empty(dataset_id: DatasetId) -> Self {
        Self {
            dataset_id,
            objects: Vec::new(),
            memory_order: Vec::new(),
        }
    }

    pub(super) fn common_objects(&self) -> impl Iterator<Item = &Revision> {
        self.objects.iter().filter_map(|row| row.common.as_ref())
    }
    pub fn revision(&self, object: ObjectRef) -> Option<RevisionId> {
        self.objects
            .iter()
            .find(|base| base.object == object)
            .and_then(|base| base.common.as_ref())
            .map(|common| common.revision)
    }

    pub fn order_revision(&self, connection_id: ObjectId) -> Option<RevisionId> {
        self.memory_order
            .iter()
            .find(|order| order.connection_id == connection_id)
            .map(|order| order.revision)
    }
}

#[derive(Clone, Copy)]
pub struct Publication {
    pub commit_id: CommitId,
    pub operation_id: OperationId,
    pub created_at: DateTime<Utc>,
}

pub struct MergeInput<'a> {
    pub base: &'a MergeBaseline,
    pub local: &'a LocalView,
    pub remote: &'a Dataset,
    pub scope: &'a Scope,
    pub associations: &'a Associations,
    /// Keys are canonical refs. Comparison revision IDs are those of the
    /// original snapshots, before locally associated objects are remapped.
    pub material_evidence: &'a BTreeMap<ObjectRef, MaterialEvidence>,
    pub decisions: &'a [Decision],
    pub publication: Publication,
}

#[derive(Default)]
pub struct LocalOperations {
    pub upsert_objects: Vec<Revision>,
    pub upsert_memory_order: Vec<MemoryOrder>,
    pub remove_memory_order: Vec<ObjectId>,
    /// Move local side-table mappings before projecting canonical revisions.
    pub associations: BTreeMap<ObjectRef, ObjectRef>,
    pub materials: BTreeMap<ObjectRef, MaterialSource>,
    /// Rotate the appropriate local search/history cursor generation if any
    /// of these connection orders or history sequences is rewritten.
    pub invalidate_memory_cursors: BTreeSet<ObjectId>,
}

pub struct MergeOutput {
    pub candidate_remote: Option<Dataset>,
    /// One source for every present object in a candidate package.
    pub remote_materials: BTreeMap<ObjectRef, MaterialSource>,
    pub local_operations: LocalOperations,
    pub conflicts: Vec<Conflict>,
    pub dependency_groups: Vec<DependencyGroup>,
    pub needs_credentials: Vec<ObjectRef>,
    pub changes: ChangeCounts,
    pub next_baseline: MergeBaseline,
}

struct RevisionFactory {
    dataset: DatasetId,
    publication: Publication,
}

impl RevisionFactory {
    fn revision(
        &self,
        object: ObjectRef,
        state: RevisionState,
        sources: impl IntoIterator<Item = RevisionId>,
        side: &str,
    ) -> Revision {
        let parent_revisions: Vec<_> = sources
            .into_iter()
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();
        let revision = id(&(
            "object",
            self.dataset,
            self.publication.operation_id,
            object,
            &parent_revisions,
            side,
        ));
        Revision {
            object,
            revision,
            parent_revisions,
            updated_at: self.publication.created_at,
            state,
        }
    }

    fn order(
        &self,
        connection_id: ObjectId,
        entry_ids: Vec<ObjectId>,
        sources: impl IntoIterator<Item = RevisionId>,
        side: &str,
    ) -> MemoryOrder {
        let parent_revisions: Vec<_> = sources
            .into_iter()
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();
        let revision = id(&(
            "memory-order",
            self.dataset,
            self.publication.operation_id,
            connection_id,
            &parent_revisions,
            side,
        ));
        MemoryOrder {
            connection_id,
            revision,
            parent_revisions,
            entry_ids,
        }
    }
}

fn id(key: &impl Serialize) -> RevisionId {
    RevisionId::try_from(stable_id(key)).expect("deterministic ID is non-nil")
}

struct Snapshot {
    objects: Revisions,
    orders: Orders,
}

impl Snapshot {
    fn new(objects: &[Revision], orders: &[MemoryOrder]) -> Result<Self, ContractError> {
        let mut index = Self {
            objects: BTreeMap::new(),
            orders: BTreeMap::new(),
        };
        for revision in objects {
            revision.validate()?;
            if index
                .objects
                .insert(revision.object, normalize(revision.clone()))
                .is_some()
            {
                return Err(ContractError::InvalidPackage);
            }
        }
        for order in orders {
            let mut order = order.clone();
            order.parent_revisions.sort_unstable();
            if index.orders.insert(order.connection_id, order).is_some() {
                return Err(ContractError::InvalidPackage);
            }
        }
        Ok(index)
    }

    fn as_dataset(&self, remote: &Dataset, commit: Commit) -> Dataset {
        Dataset {
            schema_version: remote.schema_version,
            required_features: remote.required_features.clone(),
            dataset_id: remote.dataset_id,
            commit,
            objects: self.objects.values().cloned().collect(),
            memory_order: self.orders.values().cloned().collect(),
        }
    }
}

fn normalize(mut revision: Revision) -> Revision {
    revision.parent_revisions.sort_unstable();
    if let RevisionState::Live { references, .. } = &mut revision.state {
        references.sort_unstable();
    }
    revision
}

fn connection(id: ObjectId) -> ObjectRef {
    ObjectRef {
        kind: ObjectKind::Connection,
        id,
    }
}

fn state(revision: Option<&Revision>) -> Option<&RevisionState> {
    revision.map(|revision| &revision.state)
}

fn live(revision: Option<&Revision>) -> bool {
    matches!(state(revision), Some(RevisionState::Live { .. }))
}

fn edges(revision: &Revision) -> impl Iterator<Item = ObjectRef> + '_ {
    let (references, owner) = match &revision.state {
        RevisionState::Live {
            payload,
            references,
        } => (
            references.as_slice(),
            match payload {
                ObjectPayload::Credential { owner, .. } => Some(*owner),
                _ => None,
            },
        ),
        RevisionState::Tombstone { .. } => (&[][..], None),
    };
    references.iter().map(|link| link.target).chain(owner)
}

fn material_state(revision: Option<&Revision>) -> Option<MaterialState> {
    revision.and_then(Revision::material_state)
}

/// Build a pure candidate for a verified existing dataset. An unbound target
/// can be represented by the coordinator as an empty dataset for planning.
/// The coordinator owns the head's first-commit construction in that case.
pub fn merge(input: MergeInput<'_>) -> Result<MergeOutput, ContractError> {
    merge_direction(input, true, true)
}

/// Use the same conflict decisions in both directions. When an operation
/// omits a direction, advance a base only for changes its executed side can
/// prove common with the untouched side.
pub(crate) fn merge_direction(
    input: MergeInput<'_>,
    receive: bool,
    publish: bool,
) -> Result<MergeOutput, ContractError> {
    input.scope.validate()?;
    input.remote.validate()?;
    let dataset = input.remote.dataset_id;
    if input.base.dataset_id != dataset {
        return Err(ContractError::TargetChanged);
    }
    input.local.validate()?;
    let mut original_local = Snapshot::new(&input.local.objects, &input.local.memory_order)?;
    let remote = Snapshot::new(&input.remote.objects, &input.remote.memory_order)?;
    let bases = base_index(input.base)?;
    verify_revision_identity(&original_local, &remote, &bases, &input.base.memory_order)?;
    // A preview and the commit-time recapture can observe the very same
    // edit at different times. Once identity and content have been verified,
    // retain the published timestamp without reporting a spurious receive.
    for (object, local) in &mut original_local.objects {
        if let Some(peer) = remote
            .objects
            .get(object)
            .filter(|r| r.revision == local.revision)
        {
            local.updated_at = peer.updated_at;
        }
    }

    let mut decisions = Decisions::new(dataset, input.decisions)?;
    let mut issues = Vec::new();
    let mut blocked = BTreeSet::new();
    let associations = select_associations(
        &input,
        &original_local,
        &remote,
        &mut decisions,
        &mut issues,
        &mut blocked,
    )?;
    let (local, originals) = remap_local(dataset, &original_local, &remote, &associations)?;
    local
        .as_dataset(input.remote, input.remote.commit.clone())
        .validate()?;
    let factory = RevisionFactory {
        dataset,
        publication: input.publication,
    };
    let origins = [&local.objects, &remote.objects];
    detect_identity_conflicts(&input, origins, &mut decisions, &mut issues, &mut blocked)?;
    let objects = local
        .objects
        .keys()
        .chain(remote.objects.keys())
        .chain(bases.keys())
        .copied()
        .collect::<BTreeSet<_>>();
    let mut results = BTreeMap::new();
    for object in objects {
        let left = local.objects.get(&object);
        let right = remote.objects.get(&object);
        let origin = originals.get(&object).copied().unwrap_or(object);
        let base = bases.get(&object);
        // Both replicas can first observe different privileges after joining
        // an empty profile. Only a shared owner establishes those defaults.
        // Two entirely independent catalogs still require explicit decisions.
        let initial_profile;
        let base = if base.is_none()
            && object.kind == ObjectKind::Profile
            && left.and_then(owned_slot).is_some_and(|(owner, _)| {
                right
                    .and_then(owned_slot)
                    .is_some_and(|(peer, _)| peer == owner)
                    && bases
                        .get(&owner)
                        .and_then(|b| b.common.as_ref())
                        .is_some_and(|r| matches!(r.state, RevisionState::Live { .. }))
            }) {
            initial_profile = ObjectBaseline {
                object,
                common: None,
                links: BTreeMap::new(),
                fields: ["identity", "sudo", "su"]
                    .into_iter()
                    .map(|k| (format!("record:{k}"), Some(Value::String("unknown".into()))))
                    .collect(),
            };
            Some(&initial_profile)
        } else {
            base
        };
        let mut item = ObjectMerge::unchanged(left, right);
        if input.scope.0.contains(&object.kind) && !blocked.contains(&object) {
            let mut context = ObjectContext {
                factory: &factory,
                decisions: &mut decisions,
                issues: &mut issues,
                base,
                object,
                left,
                right,
                origin,
                original_local: original_local.objects.get(&origin),
                availability: input.local.materials.get(&origin),
                evidence: input
                    .material_evidence
                    .get(&object)
                    .copied()
                    .unwrap_or_default(),
            };
            item = context.merge()?;
        }
        results.insert(object, item);
    }

    let (local_next, remote_next) = plan_graph(
        &input,
        &factory,
        &local,
        &remote,
        &results,
        &mut decisions,
        &mut issues,
        &mut blocked,
    )?;
    decisions.finish()?;

    let (mut conflicts, dependency_groups) = describe(dataset, issues);
    // Display the credential's owner for review without grouping independent
    // owner edits (such as a rename) with the disputed password itself.
    for conflict in &mut conflicts {
        if conflict.reason == ConflictReason::CredentialChanged {
            if let Some((owner, _)) = local.objects.get(&conflict.object).and_then(owned_slot) {
                if let Err(at) = conflict.dependencies.binary_search(&owner) {
                    conflict.dependencies.insert(at, owner);
                }
            }
        }
    }
    let mut output = build_output(
        &input,
        &original_local,
        &local,
        &remote,
        &local_next,
        &remote_next,
        &associations,
        &originals,
        &results,
        &bases,
        &blocked,
        receive,
        publish,
    )?;
    output.changes.conflicts = conflicts.len() as u64;
    output.changes.needs_credentials = output.needs_credentials.len() as u64;
    output.changes.needs_confirmation = conflicts
        .iter()
        .filter(|conflict| {
            matches!(
                conflict.reason,
                ConflictReason::AssociationRequired
                    | ConflictReason::IdentityChanged
                    | ConflictReason::BehaviorApproval
            )
        })
        .count() as u64;
    output.conflicts = conflicts;
    output.dependency_groups = dependency_groups;
    Ok(output)
}

fn base_index(base: &MergeBaseline) -> Result<BTreeMap<ObjectRef, ObjectBaseline>, ContractError> {
    let mut index = BTreeMap::new();
    for entry in &base.objects {
        if let Some(common) = &entry.common {
            common.validate()?;
            if common.object != entry.object {
                return Err(ContractError::InvalidPackage);
            }
        }
        if index.insert(entry.object, entry.clone()).is_some() {
            return Err(ContractError::InvalidPackage);
        }
    }
    Ok(index)
}

fn verify_revision_identity(
    local: &Snapshot,
    remote: &Snapshot,
    bases: &BTreeMap<ObjectRef, ObjectBaseline>,
    base_orders: &[MemoryOrder],
) -> Result<(), ContractError> {
    let mut objects = BTreeMap::new();
    let mut histories = BTreeMap::new();
    for revision in local
        .objects
        .values()
        .chain(remote.objects.values())
        .chain(bases.values().filter_map(|base| base.common.as_ref()))
    {
        if revision.object.kind == ObjectKind::Memory && live(Some(revision)) {
            for history in history_rows(revision)? {
                let key = (revision.object, history_id(&history)?);
                if histories
                    .insert(key, history.clone())
                    .is_some_and(|old| old != history)
                {
                    return Err(ContractError::InvalidPackage);
                }
            }
        }
        if let Some(old) = objects.insert(revision.revision, revision) {
            let old: &Revision = old;
            if old.object != revision.object
                || old.parent_revisions != revision.parent_revisions
                || old.state != revision.state
            {
                return Err(ContractError::InvalidPackage);
            }
        }
    }
    let mut orders = BTreeMap::new();
    for order in local
        .orders
        .values()
        .chain(remote.orders.values())
        .chain(base_orders)
    {
        if objects.contains_key(&order.revision)
            || orders
                .insert(order.revision, order)
                .is_some_and(|old| old != order)
        {
            return Err(ContractError::InvalidPackage);
        }
    }
    Ok(())
}

fn select_associations(
    input: &MergeInput<'_>,
    local: &Snapshot,
    remote: &Snapshot,
    decisions: &mut Decisions,
    issues: &mut Vec<Issue>,
    blocked: &mut BTreeSet<ObjectRef>,
) -> Result<BTreeMap<ObjectRef, ObjectRef>, ContractError> {
    let mut accepted = BTreeMap::new();
    let may_remap = |lo: ObjectRef| {
        let mut dependents = BTreeSet::from([lo]);
        include_dependents(&mut dependents, [&local.objects, &local.objects]);
        dependents.into_iter().all(|object| {
            input.scope.0.contains(&object.kind)
                && !matches!(
                    input.local.materials.get(&object),
                    Some(
                        LocalMaterial::Locked
                            | LocalMaterial::Unreadable
                            | LocalMaterial::LocalOnly
                    )
                )
        })
    };
    let valid = |left: ObjectRef, right: ObjectRef| {
        left.kind == right.kind
            && left != right
            && live(local.objects.get(&left))
            && live(remote.objects.get(&right))
            && !remote.objects.contains_key(&left)
            && !local.objects.contains_key(&right)
            && input.scope.0.contains(&left.kind)
    };
    let pairs = input
        .associations
        .candidates
        .keys()
        .chain(input.associations.confirmed.keys())
        .copied()
        .collect::<BTreeSet<_>>();
    for left in pairs {
        if let Some(&target) = input.associations.confirmed.get(&left) {
            if !valid(left, target) {
                return Err(ContractError::InvalidRequest);
            }
            if may_remap(left) {
                accepted.insert(left, target);
                continue;
            }
        }
        if !input.scope.0.contains(&left.kind) {
            continue;
        }
        let candidates: BTreeSet<_> = input
            .associations
            .candidates
            .get(&left)
            .into_iter()
            .flatten()
            .copied()
            .chain(input.associations.confirmed.get(&left).copied())
            .collect();
        if candidates.is_empty() || candidates.iter().any(|right| !valid(left, *right)) {
            return Err(ContractError::InvalidRequest);
        }
        let mut issue = Issue::new(left, ConflictReason::AssociationRequired, "association");
        issue.choices.push(DecisionChoice::KeepBoth {});
        if may_remap(left) {
            for &target in &candidates {
                issue.choices.push(DecisionChoice::Associate { target });
            }
        }
        match decisions.read(&issue)? {
            DecisionChoice::Associate { target } => {
                accepted.insert(left, target);
            }
            DecisionChoice::KeepBoth {} => {}
            _ => {
                issue.members.extend(candidates);
                include_dependents(&mut issue.members, [&local.objects, &remote.objects]);
                blocked.extend(&issue.members);
                issues.push(issue);
            }
        }
    }
    let mut claimed = BTreeSet::new();
    for (&left, &right) in &accepted {
        if !valid(left, right) || !claimed.insert(right) {
            return Err(ContractError::InvalidRequest);
        }
    }
    // The owner is a stable slot for a profile or a typed credential. When
    // both owners have just been associated, use the one slot rather than
    // creating a second record for that same owner/purpose.
    for (&object, revision) in &local.objects {
        if !input.scope.0.contains(&object.kind) || accepted.contains_key(&object) {
            continue;
        }
        let Some((owner, purpose)) = owned_slot(revision) else {
            continue;
        };
        let Some(&target_owner) = accepted.get(&owner) else {
            continue;
        };
        for (&target, candidate) in &remote.objects {
            if target.kind == object.kind
                && owned_slot(candidate) == Some((target_owner, purpose))
                && valid(object, target)
            {
                if !claimed.insert(target) {
                    return Err(ContractError::InvalidRequest);
                }
                accepted.insert(object, target);
                break;
            }
        }
    }
    Ok(accepted)
}

fn owned_slot(revision: &Revision) -> Option<(ObjectRef, Option<&CredentialPurpose>)> {
    let RevisionState::Live {
        payload,
        references,
    } = &revision.state
    else {
        return None;
    };
    match payload {
        ObjectPayload::Credential { purpose, owner, .. } => Some((*owner, Some(purpose))),
        _ if revision.object.kind == ObjectKind::Profile => {
            Some((references.first()?.target, None))
        }
        _ => None,
    }
}

fn include_dependents(members: &mut BTreeSet<ObjectRef>, sides: [&Revisions; 2]) {
    let mut reverse = BTreeMap::<_, BTreeSet<_>>::new();
    for revision in sides.into_iter().flat_map(|objects| objects.values()) {
        for target in edges(revision) {
            reverse.entry(target).or_default().insert(revision.object);
        }
    }
    let mut pending: Vec<_> = members.iter().copied().collect();
    while let Some(target) = pending.pop() {
        if let Some(sources) = reverse.get(&target) {
            for &source in sources {
                if members.insert(source) {
                    pending.push(source);
                }
            }
        }
    }
}

fn remap_local(
    dataset: DatasetId,
    local: &Snapshot,
    remote: &Snapshot,
    map: &BTreeMap<ObjectRef, ObjectRef>,
) -> Result<(Snapshot, BTreeMap<ObjectRef, ObjectRef>), ContractError> {
    let (next, originals) = remap_snapshot(dataset, local, remote, map)?;
    for &object in map.values() {
        let left = &next.objects[&object];
        let right = &remote.objects[&object];
        if owned_slot(left) != owned_slot(right)
            || matches!(
                object.kind,
                ObjectKind::Connection | ObjectKind::Proxy | ObjectKind::ManagedKey
            ) && !same_identity(&next.objects, &remote.objects, object)?
            || object.kind == ObjectKind::Memory
                && revision_link(left, LinkKind::Connection)
                    != revision_link(right, LinkKind::Connection)
        {
            return Err(ContractError::InvalidRequest);
        }
    }
    Ok((next, originals))
}

// Normal sync must never revive a retired identity. An explicit local
// restore instead copies that object and all references onto a fresh ID.
// Derive the ID from its deletion, keeping preview, apply, crash replay
// and subsequent restores of the same source deterministic.
pub(super) fn restore_retired(
    archive: &mut EncryptedPayload,
    local: &LocalView,
) -> Result<(), ContractError> {
    let tombstones: BTreeMap<_, _> = local
        .objects
        .iter()
        .filter(|row| matches!(row.state, RevisionState::Tombstone { .. }))
        .map(|row| (row.object, row.revision))
        .collect();
    if tombstones.is_empty() {
        return Ok(());
    }
    let dataset = &mut archive.dataset;
    let mut map = BTreeMap::new();
    for row in &dataset.objects {
        let mut object = row.object;
        while let Some(deletion) = tombstones.get(&object) {
            object.id = ObjectId::try_from(stable_id(&(
                "restore-retired",
                dataset.dataset_id,
                object,
                deletion,
            )))?;
        }
        if object != row.object {
            map.insert(row.object, object);
        }
    }
    if map.is_empty() {
        return Ok(());
    }
    let source = Snapshot::new(&dataset.objects, &dataset.memory_order)?;
    let empty = Snapshot::new(&[], &[])?;
    let (next, _) = remap_snapshot(dataset.dataset_id, &source, &empty, &map)?;
    if next.objects.len() != source.objects.len() || next.orders.len() != source.orders.len() {
        return Err(ContractError::InvalidPackage);
    }
    dataset.objects = next.objects.into_values().collect();
    dataset.memory_order = next.orders.into_values().collect();
    for material in &mut archive.materials {
        if let Some(&new) = map.get(&material.object) {
            material.object = new;
        }
    }
    archive.validate()
}

fn remap_snapshot(
    dataset: DatasetId,
    local: &Snapshot,
    remote: &Snapshot,
    map: &BTreeMap<ObjectRef, ObjectRef>,
) -> Result<(Snapshot, BTreeMap<ObjectRef, ObjectRef>), ContractError> {
    let canonical = |object| map.get(&object).copied().unwrap_or(object);
    let mut next = Snapshot {
        objects: BTreeMap::new(),
        orders: BTreeMap::new(),
    };
    let mut originals = BTreeMap::new();
    for (object, revision) in &local.objects {
        let target = canonical(*object);
        originals.insert(target, *object);
        let mut row = revision.clone();
        row.object = target;
        if let RevisionState::Live {
            payload,
            references,
        } = &mut row.state
        {
            for link in references.iter_mut() {
                link.target = canonical(link.target);
            }
            match payload {
                ObjectPayload::Credential { owner, .. } => *owner = canonical(*owner),
                ObjectPayload::Record { fields } => {
                    let canonical_epoch = match object.kind {
                        ObjectKind::Connection if target != *object => {
                            record_field(remote.objects.get(&target), "epoch")
                                .map(|epoch| ("epoch", epoch))
                        }
                        ObjectKind::Profile | ObjectKind::Memory => references
                            .first()
                            .and_then(|link| {
                                (link.target != revision_link(revision, LinkKind::Connection)?)
                                    .then_some(link.target)
                            })
                            .and_then(|owner| record_field(remote.objects.get(&owner), "epoch"))
                            .map(|epoch| ("connectionEpoch", epoch)),
                        _ => None,
                    };
                    if let Some((field, epoch)) = canonical_epoch {
                        fields.insert(field.into(), epoch.clone());
                    }
                }
                _ => {}
            }
        }
        if row.object != revision.object || row.state != revision.state {
            row.revision = id(&(
                "association-object",
                dataset,
                revision.revision,
                target,
                edges(&row).collect::<Vec<_>>(),
            ));
            row.parent_revisions = vec![revision.revision];
            append_memory_tip(&mut row)?;
        }
        next.objects.insert(target, row);
    }
    for (&original_connection, order) in &local.orders {
        let mut row = order.clone();
        row.connection_id = canonical(connection(original_connection)).id;
        for entry in &mut row.entry_ids {
            *entry = canonical(ObjectRef {
                kind: ObjectKind::Memory,
                id: *entry,
            })
            .id;
        }
        if row.connection_id != order.connection_id || row.entry_ids != order.entry_ids {
            row.revision = id(&(
                "association-order",
                dataset,
                order.revision,
                row.connection_id,
                &row.entry_ids,
            ));
            row.parent_revisions = vec![order.revision];
        }
        next.orders.insert(row.connection_id, row);
    }

    Ok((next, originals))
}

fn revision_link(revision: &Revision, relation: LinkKind) -> Option<ObjectRef> {
    match &revision.state {
        RevisionState::Live { references, .. } => references
            .iter()
            .find(|link| link.relation == relation)
            .map(|link| link.target),
        RevisionState::Tombstone { .. } => None,
    }
}

fn record_field<'a>(revision: Option<&'a Revision>, field: &str) -> Option<&'a Value> {
    match state(revision) {
        Some(RevisionState::Live {
            payload: ObjectPayload::Record { fields } | ObjectPayload::ManagedKey { fields, .. },
            ..
        }) => fields.get(field),
        _ => None,
    }
}

fn same_identity(
    left: &Revisions,
    right: &Revisions,
    object: ObjectRef,
) -> Result<bool, ContractError> {
    Ok(merge_identity(left, object)? == merge_identity(right, object)?)
}

type RouteIdentity = Vec<(ObjectKind, Vec<Option<Value>>)>;

fn merge_identity(objects: &Revisions, object: ObjectRef) -> Result<RouteIdentity, ContractError> {
    let mut identity = Vec::new();
    let mut next = Some(object);
    let mut seen = BTreeSet::new();
    while let Some(current) = next {
        if !seen.insert(current) {
            return Err(ContractError::InvalidPackage);
        }
        let revision = objects.get(&current);
        let fields: &[&str] = match current.kind {
            ObjectKind::Connection => &["protocol", "address", "port", "loginAccount", "epoch"],
            ObjectKind::Proxy => &["protocol", "address", "port", "loginAccount", "username"],
            ObjectKind::ManagedKey => &["publicKey"],
            _ => &[],
        };
        let mut row: Vec<_> = fields
            .iter()
            .map(|field| record_field(revision, field).cloned())
            .collect();
        next = None;
        if let Some(revision) = revision {
            if let Some(proxy) = revision_link(revision, LinkKind::Proxy) {
                row.push(Some(Value::String(proxy.id.as_uuid().to_string())));
                let proxy_identity = merge_identity(objects, proxy)?;
                row.push(Some(
                    serde_json::to_value(proxy_identity)
                        .map_err(|_| ContractError::InvalidPackage)?,
                ));
            }
            row.push(
                revision_link(revision, LinkKind::ManagedKey)
                    .map(|key| Value::String(key.id.as_uuid().to_string())),
            );
            // Jump objects carry the effective account and lifecycle of each
            // hop. A change to an intermediate hop is a binding change here.
            next = revision_link(revision, LinkKind::Jump);
            row.push(next.map(|target| Value::String(target.id.as_uuid().to_string())));
        }
        identity.push((current.kind, row));
    }
    Ok(identity)
}

fn detect_identity_conflicts(
    input: &MergeInput<'_>,
    [local, remote]: [&Revisions; 2],
    decisions: &mut Decisions,
    issues: &mut Vec<Issue>,
    blocked: &mut BTreeSet<ObjectRef>,
) -> Result<(), ContractError> {
    for (&object, left) in local {
        let right = remote.get(&object);
        if blocked.contains(&object)
            || !matches!(
                object.kind,
                ObjectKind::Connection | ObjectKind::Proxy | ObjectKind::ManagedKey
            )
            || !live(Some(left))
            || !live(right)
            || same_identity(local, remote, object)?
        {
            continue;
        }
        let mut members = BTreeSet::from([object]);
        include_dependents(&mut members, [local, remote]);
        let selected = |candidate: &ObjectRef| input.scope.0.contains(&candidate.kind);
        let Some(primary) = Some(object)
            .filter(selected)
            .or_else(|| members.iter().copied().find(selected))
        else {
            continue;
        };
        let mut issue = Issue::new(
            primary,
            ConflictReason::IdentityChanged,
            format!("binding:{}", object.id.as_uuid()),
        );
        issue.members = members;
        // A different binding requires a fresh capture that verifies the
        // affected relationships. Picking a side of a password or memory
        // conflict cannot authorize moving data across accounts or routes.
        decisions.read(&issue)?;
        blocked.extend(&issue.members);
        issues.push(issue);
    }
    Ok(())
}

struct ObjectMerge {
    local: Option<Revision>,
    remote: Option<Revision>,
    field_base: Option<ObjectBaseline>,
    material: Option<MaterialSource>,
    pending_material: bool,
}

impl ObjectMerge {
    fn unchanged(left: Option<&Revision>, right: Option<&Revision>) -> Self {
        Self {
            local: left.cloned(),
            remote: right.cloned(),
            field_base: None,
            material: None,
            pending_material: false,
        }
    }
}

/// A deferred field keeps both original values and its previous baseline.
/// An explicit choice must produce a revision with both parents.
enum SlotOutcome {
    Converged,
    Chosen,
    Deferred,
}

struct SlotMerge<'a, T> {
    left: Option<&'a T>,
    right: Option<&'a T>,
    outcome: SlotOutcome,
}

impl<'a, T> SlotMerge<'a, T> {
    fn shared(value: Option<&'a T>, outcome: SlotOutcome) -> Self {
        Self {
            left: value,
            right: value,
            outcome,
        }
    }
}

struct ObjectContext<'a, 'd> {
    factory: &'a RevisionFactory,
    decisions: &'d mut Decisions,
    issues: &'d mut Vec<Issue>,
    base: Option<&'a ObjectBaseline>,
    object: ObjectRef,
    left: Option<&'a Revision>,
    right: Option<&'a Revision>,
    origin: ObjectRef,
    original_local: Option<&'a Revision>,
    availability: Option<&'a LocalMaterial>,
    evidence: MaterialEvidence,
}

impl<'a> ObjectContext<'a, '_> {
    fn merge(&mut self) -> Result<ObjectMerge, ContractError> {
        let common = self.base.and_then(|base| base.common.as_ref());
        if matches!(
            self.object.kind,
            ObjectKind::Credential | ObjectKind::ManagedKey
        ) && (material_state(self.left).is_some() || material_state(self.right).is_some())
        {
            return self.merge_material();
        }
        if self.object.kind == ObjectKind::BehaviorSetting
            && !semantically_equal(self.left, self.right)
        {
            let Some(choice) = self.pick(
                ConflictReason::BehaviorApproval,
                "behavior",
                self.left.is_some(),
                self.right.is_some(),
            )?
            else {
                return Ok(ObjectMerge::unchanged(self.left, self.right));
            };
            return Ok(self.shared(choice, true, None));
        }
        match (self.left, self.right) {
            (None, None) => Ok(ObjectMerge::unchanged(None, None)),
            (None, Some(row)) | (Some(row), None) => {
                let winner = common.filter(|row| !live(Some(row))).unwrap_or(row);
                Ok(self.shared(winner, false, None))
            }
            (Some(left), Some(right)) => {
                if left.revision == right.revision {
                    return Ok(self.shared(right, false, None));
                }
                if let Some(tombstone) =
                    common.filter(|row| !live(Some(row)) && live(Some(left)) && live(Some(right)))
                {
                    return Ok(self.shared(tombstone, false, None));
                }
                if !live(Some(left)) || !live(Some(right)) {
                    return self.merge_deletion();
                }
                match self.object.kind {
                    ObjectKind::Memory => self.merge_memory(left, right),
                    ObjectKind::BehaviorSetting => Ok(self.shared(right, false, None)),
                    _ => self.merge_record(left, right),
                }
            }
        }
    }

    fn merge_deletion(&mut self) -> Result<ObjectMerge, ContractError> {
        let left = self.left.expect("deletion compares two revisions");
        let right = self.right.expect("deletion compares two revisions");
        let common = self.base.and_then(|base| base.common.as_ref());
        if !live(Some(left)) && !live(Some(right)) {
            return Ok(self.shared(right, false, None));
        }
        let (deleted, survivor) = if live(Some(left)) {
            (right, left)
        } else {
            (left, right)
        };
        if matches!(
            common.map(|base| &base.state),
            Some(RevisionState::Tombstone { .. })
        ) || deleted.parent_revisions.contains(&survivor.revision)
            || common.is_some_and(|base| semantically_equal(Some(base), Some(survivor)))
                && !matches!(
                    self.object.kind,
                    ObjectKind::Credential | ObjectKind::ManagedKey
                )
            || common.is_some_and(|base| base.revision == survivor.revision)
        {
            return Ok(self.shared(deleted, false, None));
        }
        // A previously deleted identity stays retired. A user can preserve
        // the edited contents by saving a new object before choosing the
        // tombstone. A future offline replica still sees the same deletion.
        let selected = self.pick(
            ConflictReason::DeleteVersusEdit,
            "deletion",
            deleted.revision == left.revision,
            deleted.revision == right.revision,
        )?;
        Ok(match selected {
            Some(row) => self.shared(row, true, None),
            None => ObjectMerge::unchanged(self.left, self.right),
        })
    }

    fn merge_material(&mut self) -> Result<ObjectMerge, ContractError> {
        use MaterialSource as Source;
        use MaterialState::*;
        let common = self.base.and_then(|base| base.common.as_ref());
        self.evidence
            .validate(self.original_local, self.right, common)?;
        if common.is_some_and(|row| !live(Some(row))) {
            let deleted = self
                .right
                .filter(|row| !live(Some(row)))
                .or(self.left.filter(|row| !live(Some(row))))
                .or(common)
                .expect("common tombstone exists");
            return Ok(self.shared(deleted, false, None));
        }
        if matches!(
            self.availability,
            Some(LocalMaterial::Locked | LocalMaterial::Unreadable | LocalMaterial::LocalOnly)
        ) || material_state(self.right) == Some(LocalOnly)
        {
            return Ok(self.pending_material());
        }
        if self.left.is_some_and(|row| !live(Some(row)))
            || self.right.is_some_and(|row| !live(Some(row)))
        {
            return if let (Some(_), Some(_)) = (self.left, self.right) {
                self.merge_deletion()
            } else {
                Ok(self.shared(
                    self.left.or(self.right).expect("one side has tombstone"),
                    false,
                    None,
                ))
            };
        }
        let l_state = material_state(self.left);
        let r_state = material_state(self.right);
        let remote_source = Some(Source::Remote(self.object));
        let local_source = Some(Source::Local(self.origin));
        let (left, right) = match (self.left, self.right) {
            (None, None) => return Ok(self.pending_material()),
            (Some(row), None) => {
                return Ok(match l_state {
                    Some(Present) => self.shared(row, false, local_source),
                    Some(Cleared) => self.shared(row, false, None),
                    _ => self.pending_material(),
                })
            }
            (None, Some(row)) => {
                return Ok(match r_state {
                    Some(Present) => self.shared(row, false, remote_source),
                    Some(Cleared) => self.shared(row, false, None),
                    _ => self.pending_material(),
                })
            }
            (Some(left), Some(right)) => (left, right),
        };
        if !same_material_binding(left, right) {
            let issue = Issue::new(
                self.object,
                ConflictReason::IdentityChanged,
                "material-binding",
            );
            self.decisions.read(&issue)?;
            self.issues.push(issue);
            return Ok(self.pending_material());
        }
        match (l_state, r_state) {
            (Some(Missing), Some(Missing)) => return Ok(self.pending_material()),
            // An incomplete capture contributes no value or deletion.
            (Some(Missing), Some(Present | Cleared)) => {
                return Ok(self.shared(
                    right,
                    false,
                    (r_state == Some(Present)).then_some(Source::Remote(self.object)),
                ));
            }
            (Some(Present | Cleared), Some(Missing)) => {
                return Ok(self.shared(
                    left,
                    false,
                    (l_state == Some(Present)).then_some(Source::Local(self.origin)),
                ));
            }
            _ => {}
        }

        let original_id = self
            .original_local
            .map_or(left.revision, |row| row.revision);
        let same_material = left.revision == right.revision
            || l_state == Some(Cleared) && r_state == Some(Cleared)
            || l_state == Some(Present)
                && r_state == Some(Present)
                && proves_equal(self.evidence.local_remote, original_id, right.revision);
        if same_material && semantically_equal(Some(left), Some(right)) {
            return Ok(self.shared(
                right,
                false,
                (l_state == Some(Present)).then_some(Source::Local(self.origin)),
            ));
        }
        let unchanged = |row: &Revision, original_revision, evidence| {
            common.is_some_and(|base| {
                row.revision == base.revision
                    || material_state(Some(base)) == material_state(Some(row))
                        && semantically_equal(Some(base), Some(row))
                        && (material_state(Some(row)) == Some(Cleared)
                            || proves_equal(evidence, original_revision, base.revision))
            })
        };
        let left_unchanged = unchanged(left, original_id, self.evidence.local_base);
        let right_unchanged = unchanged(right, right.revision, self.evidence.remote_base);
        let selected = if left_unchanged && !right_unchanged {
            Some((right, remote_source, false))
        } else if right_unchanged && !left_unchanged {
            Some((left, local_source, false))
        } else {
            self.pick(ConflictReason::CredentialChanged, "material", true, true)?
                .map(|row| {
                    let source = if row.revision == left.revision {
                        local_source
                    } else {
                        remote_source
                    };
                    (row, source, true)
                })
        };
        Ok(match selected {
            Some((row, source, resolving)) => {
                let source = if same_material && l_state == Some(Present) {
                    local_source
                } else {
                    source
                };
                self.shared(
                    row,
                    resolving,
                    source.filter(|_| material_state(Some(row)) == Some(Present)),
                )
            }
            None => ObjectMerge::unchanged(self.left, self.right),
        })
    }

    fn pending_material(&self) -> ObjectMerge {
        let mut item = ObjectMerge::unchanged(self.left, self.right);
        item.pending_material = true;
        item
    }

    fn pick(
        &mut self,
        reason: ConflictReason,
        part: impl Into<String>,
        can_use_left: bool,
        can_use_right: bool,
    ) -> Result<Option<&'a Revision>, ContractError> {
        let mut issue = Issue::new(self.object, reason, part);
        if can_use_left {
            issue.choices.push(DecisionChoice::KeepLocal {});
        }
        if can_use_right {
            issue.choices.push(DecisionChoice::UseRemote {});
        }
        match self.decisions.read(&issue)? {
            DecisionChoice::KeepLocal {} => Ok(self.left),
            DecisionChoice::UseRemote {} => Ok(self.right),
            _ => {
                self.issues.push(issue);
                Ok(None)
            }
        }
    }

    fn shared(
        &self,
        winner: &Revision,
        resolving: bool,
        material: Option<MaterialSource>,
    ) -> ObjectMerge {
        let row = if resolving {
            self.factory.revision(
                self.object,
                winner.state.clone(),
                self.left
                    .into_iter()
                    .chain(self.right)
                    .map(|row| row.revision),
                "resolution",
            )
        } else {
            winner.clone()
        };
        ObjectMerge {
            local: Some(row.clone()),
            remote: Some(row),
            field_base: None,
            material,
            pending_material: false,
        }
    }
}

fn semantically_equal(left: Option<&Revision>, right: Option<&Revision>) -> bool {
    match (state(left), state(right)) {
        (Some(RevisionState::Tombstone { .. }), Some(RevisionState::Tombstone { .. })) => true,
        (left, right) => left == right,
    }
}

fn proves_equal(
    evidence: Option<MaterialComparison>,
    first: RevisionId,
    second: RevisionId,
) -> bool {
    evidence.is_some_and(|e| e.equal && e.matches(first, second))
}

fn same_material_binding(left: &Revision, right: &Revision) -> bool {
    match (owned_slot(left), owned_slot(right)) {
        (Some(left), Some(right)) => left == right,
        (None, None) => left.object.kind == ObjectKind::ManagedKey,
        _ => false,
    }
}

impl ObjectContext<'_, '_> {
    fn merge_record(
        &mut self,
        left: &Revision,
        right: &Revision,
    ) -> Result<ObjectMerge, ContractError> {
        let (left_fields, left_links) = record_parts(left)?;
        let (right_fields, right_links) = record_parts(right)?;
        let old = self.base.cloned().unwrap_or(ObjectBaseline {
            object: self.object,
            common: None,
            fields: BTreeMap::new(),
            links: BTreeMap::new(),
        });
        let common = old.common.as_ref().map(record_parts).transpose()?;
        let mut next = old.clone();
        let mut field_maps = [Fields::new(), Fields::new()];
        let mut resolved = false;
        let fields: BTreeSet<_> = left_fields
            .keys()
            .chain(right_fields.keys())
            .chain(old.fields.keys())
            .collect();
        for field in fields {
            let base = old
                .fields
                .get(field)
                .map(Option::as_ref)
                .or_else(|| common.as_ref().map(|(fields, _)| fields.get(field)));
            let SlotMerge {
                left,
                right,
                outcome,
            } = self.merge_slot(
                format!("field:{field}"),
                left_fields.get(field),
                right_fields.get(field),
                base,
            )?;
            resolved |= matches!(outcome, SlotOutcome::Chosen);
            if !matches!(outcome, SlotOutcome::Deferred) {
                next.fields.insert(field.clone(), left.cloned());
            }
            for (map, value) in field_maps.iter_mut().zip([left, right]) {
                if let Some(value) = value {
                    map.insert(field.clone(), value.clone());
                }
            }
        }

        let mut link_lists = [Vec::new(), Vec::new()];
        let relations: BTreeSet<_> = left_links
            .keys()
            .chain(right_links.keys())
            .chain(old.links.keys())
            .copied()
            .collect();
        for relation in relations {
            let base = old
                .links
                .get(&relation)
                .map(Option::as_ref)
                .or_else(|| common.as_ref().map(|(_, links)| links.get(&relation)));
            let SlotMerge {
                left,
                right,
                outcome,
            } = self.merge_slot(
                format!("link:{relation:?}"),
                left_links.get(&relation),
                right_links.get(&relation),
                base,
            )?;
            resolved |= matches!(outcome, SlotOutcome::Chosen);
            if !matches!(outcome, SlotOutcome::Deferred) {
                next.links.insert(relation, left.copied());
            }
            for (links, target) in link_lists.iter_mut().zip([left, right]) {
                if let Some(&target) = target {
                    links.push(ObjectLink { relation, target });
                }
            }
        }

        let [left_fields, right_fields] = field_maps;
        let [left_links, right_links] = link_lists;
        let to_state = |fields, references| RevisionState::Live {
            payload: ObjectPayload::Record {
                fields: expand_fields(self.object, fields),
            },
            references,
        };
        let left_state = to_state(left_fields, left_links);
        let right_state = to_state(right_fields, right_links);
        if left_state == right_state {
            let merged = if !resolved && right.state == right_state {
                right.clone()
            } else if !resolved && left.state == left_state {
                left.clone()
            } else {
                self.factory.revision(
                    self.object,
                    left_state,
                    [left.revision, right.revision],
                    "merged",
                )
            };
            return Ok(self.shared(&merged, false, None));
        }
        let carry = |row: &Revision, state, side| {
            if row.state == state {
                row.clone()
            } else {
                self.factory
                    .revision(self.object, state, [row.revision], side)
            }
        };
        Ok(ObjectMerge {
            local: Some(carry(left, left_state, "local")),
            remote: Some(carry(right, right_state, "remote")),
            field_base: Some(next),
            material: None,
            pending_material: false,
        })
    }

    fn merge_slot<'b, T: Eq>(
        &mut self,
        part: String,
        left: Option<&'b T>,
        right: Option<&'b T>,
        base: Option<Option<&'b T>>,
    ) -> Result<SlotMerge<'b, T>, ContractError> {
        if left == right || base == Some(right) {
            return Ok(SlotMerge::shared(left, SlotOutcome::Converged));
        }
        if base == Some(left) {
            return Ok(SlotMerge::shared(right, SlotOutcome::Converged));
        }
        let issue = Issue::new(self.object, ConflictReason::ConcurrentEdit, part).sides();
        match self.decisions.read(&issue)? {
            DecisionChoice::KeepLocal {} => Ok(SlotMerge::shared(left, SlotOutcome::Chosen)),
            DecisionChoice::UseRemote {} => Ok(SlotMerge::shared(right, SlotOutcome::Chosen)),
            _ => {
                self.issues.push(issue);
                Ok(SlotMerge {
                    left,
                    right,
                    outcome: SlotOutcome::Deferred,
                })
            }
        }
    }

    fn merge_memory(
        &mut self,
        left: &Revision,
        right: &Revision,
    ) -> Result<ObjectMerge, ContractError> {
        let left_history = history_rows(left)?;
        let right_history = history_rows(right)?;
        let left_ids = history_index(&left_history)?;
        let right_ids = history_index(&right_history)?;
        if left_ids
            .iter()
            .any(|(revision, row)| right_ids.get(revision).is_some_and(|peer| row != peer))
        {
            return Err(ContractError::InvalidPackage);
        }
        let same_owner = revision_link(left, LinkKind::Connection)
            == revision_link(right, LinkKind::Connection)
            && record_field(Some(left), "connectionEpoch")
                == record_field(Some(right), "connectionEpoch");
        let shared_history = left_ids.keys().any(|id| right_ids.contains_key(id));
        if !same_owner || !shared_history {
            let issue = Issue::new(self.object, ConflictReason::IdentityChanged, "memory-owner");
            self.decisions.read(&issue)?;
            self.issues.push(issue);
            return Ok(ObjectMerge::unchanged(self.left, self.right));
        }
        if left_ids.contains_key(&right.revision)
            && right_ids.keys().all(|id| left_ids.contains_key(id))
        {
            return Ok(self.shared(left, false, None));
        }
        if right_ids.contains_key(&left.revision)
            && left_ids.keys().all(|id| right_ids.contains_key(id))
        {
            return Ok(self.shared(right, false, None));
        }
        let Some(winner) = self.pick(ConflictReason::ConcurrentEdit, "memory-fork", true, true)?
        else {
            return Ok(ObjectMerge::unchanged(self.left, self.right));
        };

        let mut merged = self.factory.revision(
            self.object,
            winner.state.clone(),
            [left.revision, right.revision],
            "memory-fork",
        );
        let RevisionState::Live {
            payload: ObjectPayload::Record { fields },
            ..
        } = &mut merged.state
        else {
            return Err(ContractError::InvalidPackage);
        };
        let mut history = right_history.clone();
        for row in left_history {
            if !right_ids.contains_key(&history_id(&row)?) {
                history.push(row);
            }
        }
        fields.insert("history".into(), Value::Array(history));
        append_memory_tip(&mut merged)?;
        Ok(self.shared(&merged, false, None))
    }
}

type RecordParts = (Fields, BTreeMap<LinkKind, ObjectRef>);

fn record_parts(revision: &Revision) -> Result<RecordParts, ContractError> {
    let RevisionState::Live {
        payload: ObjectPayload::Record { fields },
        references,
    } = &revision.state
    else {
        return Err(ContractError::InvalidPackage);
    };
    let mut parts = Fields::new();
    for (key, value) in fields {
        if revision.object.kind == ObjectKind::Profile && key == "system" {
            if let Some(system) = value.as_object() {
                for (field, value) in system {
                    parts.insert(format!("system:{field}"), value.clone());
                }
                if !system.is_empty() {
                    continue;
                }
            }
        }
        parts.insert(format!("record:{key}"), value.clone());
    }
    Ok((
        parts,
        references
            .iter()
            .map(|link| (link.relation, link.target))
            .collect(),
    ))
}

fn expand_fields(object: ObjectRef, fields: Fields) -> Fields {
    let mut expanded = Fields::new();
    let mut system = serde_json::Map::new();
    for (key, value) in fields {
        if let Some(key) = key.strip_prefix("record:") {
            expanded.insert(key.into(), value);
        } else if let Some(key) = key.strip_prefix("system:") {
            system.insert(key.into(), value);
        }
    }
    if object.kind == ObjectKind::Profile && !system.is_empty() {
        expanded.insert("system".into(), Value::Object(system));
    }
    expanded
}

const MEMORY_FIELDS: &[&str] = &["title", "body", "category", "tags", "pinned", "archived"];

fn memory_tip(revision: RevisionId, parents: &[RevisionId], fields: &Fields) -> Value {
    let mut row: serde_json::Map<_, _> = MEMORY_FIELDS
        .iter()
        .filter_map(|key| fields.get(*key).map(|value| ((*key).into(), value.clone())))
        .collect();
    row.insert(
        "revision".into(),
        Value::String(revision.as_uuid().to_string()),
    );
    row.insert(
        "parentRevisions".into(),
        Value::Array(
            parents
                .iter()
                .map(|id| Value::String(id.as_uuid().to_string()))
                .collect(),
        ),
    );
    Value::Object(row)
}

fn history_rows(row: &Revision) -> Result<Vec<Value>, ContractError> {
    let RevisionState::Live {
        payload: ObjectPayload::Record { fields },
        ..
    } = &row.state
    else {
        return Err(ContractError::InvalidPackage);
    };
    let expected = memory_tip(row.revision, &row.parent_revisions, fields);
    let Some(history) = fields.get("history") else {
        // The simplified G1 fixture has one implicit content revision.
        return Ok(vec![expected]);
    };
    let history = history.as_array().ok_or(ContractError::InvalidPackage)?;
    let mut normalized = Vec::with_capacity(history.len());
    let mut seen = BTreeMap::<_, &Value>::new();
    for row in history {
        let id = history_id(row)?;
        let mut parents: Vec<RevisionId> = serde_json::from_value(
            row.get("parentRevisions")
                .cloned()
                .ok_or(ContractError::InvalidPackage)?,
        )
        .map_err(|_| ContractError::InvalidPackage)?;
        parents.sort_unstable();
        if parents.windows(2).any(|pair| pair[0] == pair[1])
            || parents.is_empty() && !seen.is_empty()
            || parents.iter().any(|parent| !seen.contains_key(parent))
            || seen.contains_key(&id)
            || !valid_memory_content(row)
        {
            return Err(ContractError::InvalidPackage);
        }
        if let [parent] = parents.as_slice() {
            let before = seen[parent];
            if before.get("pinned") == Some(&Value::Bool(true))
                && MEMORY_FIELDS
                    .iter()
                    .filter(|field| **field != "pinned")
                    .any(|field| before.get(*field) != row.get(*field))
            {
                return Err(ContractError::InvalidPackage);
            }
        }
        seen.insert(id, row);
        let mut normalized_row = row.clone();
        normalized_row["parentRevisions"] =
            serde_json::to_value(parents).map_err(|_| ContractError::InvalidPackage)?;
        normalized.push(normalized_row);
    }
    if normalized.last() != Some(&expected) {
        return Err(ContractError::InvalidPackage);
    }
    Ok(normalized)
}

fn valid_memory_content(row: &Value) -> bool {
    let valid_title = row
        .get("title")
        .and_then(Value::as_str)
        .is_some_and(|title| !title.trim().is_empty());
    let valid_body = row
        .get("body")
        .and_then(Value::as_str)
        .is_some_and(|body| body.len() <= crate::host_context::MAX_BODY_BYTES);
    let state = (
        row.get("pinned").and_then(Value::as_bool),
        row.get("archived").and_then(Value::as_bool),
    );
    valid_title && valid_body && matches!(state, (Some(false), Some(_)) | (Some(true), Some(false)))
}

fn history_id(row: &Value) -> Result<RevisionId, ContractError> {
    serde_json::from_value(
        row.get("revision")
            .cloned()
            .ok_or(ContractError::InvalidPackage)?,
    )
    .map_err(|_| ContractError::InvalidPackage)
}

fn history_index(history: &[Value]) -> Result<BTreeMap<RevisionId, &Value>, ContractError> {
    history
        .iter()
        .map(|row| Ok((history_id(row)?, row)))
        .collect()
}

fn append_memory_tip(row: &mut Revision) -> Result<(), ContractError> {
    if row.object.kind != ObjectKind::Memory {
        return Ok(());
    }
    let RevisionState::Live {
        payload: ObjectPayload::Record { fields },
        ..
    } = &mut row.state
    else {
        return Ok(());
    };
    let tip = memory_tip(row.revision, &row.parent_revisions, fields);
    if let Some(history) = fields.get_mut("history") {
        history
            .as_array_mut()
            .ok_or(ContractError::InvalidPackage)?
            .push(tip);
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn plan_graph(
    input: &MergeInput<'_>,
    factory: &RevisionFactory,
    local: &Snapshot,
    remote: &Snapshot,
    results: &BTreeMap<ObjectRef, ObjectMerge>,
    decisions: &mut Decisions,
    issues: &mut Vec<Issue>,
    blocked: &mut BTreeSet<ObjectRef>,
) -> Result<(Snapshot, Snapshot), ContractError> {
    loop {
        let mut next_local = Snapshot {
            objects: BTreeMap::new(),
            orders: Orders::new(),
        };
        let mut next_remote = Snapshot {
            objects: BTreeMap::new(),
            orders: Orders::new(),
        };
        for (&object, item) in results {
            let (left, right) = if blocked.contains(&object) {
                (local.objects.get(&object), remote.objects.get(&object))
            } else {
                (item.local.as_ref(), item.remote.as_ref())
            };
            if let Some(row) = left {
                next_local.objects.insert(object, row.clone());
            }
            if let Some(row) = right {
                next_remote.objects.insert(object, row.clone());
            }
        }

        let problems = graph_problems(&next_local.objects)
            .into_iter()
            .chain(graph_problems(&next_remote.objects));
        let mut additional = BTreeSet::<ObjectRef>::new();
        for (reason, part, members) in problems {
            let primary = members.iter().copied().find(|object| {
                input.scope.0.contains(&object.kind)
                    && !blocked.contains(object)
                    && (next_local.objects.get(object) != local.objects.get(object)
                        || next_remote.objects.get(object) != remote.objects.get(object))
            });
            let Some(primary) = primary else {
                return Err(ContractError::InvalidPackage);
            };
            let mut issue = Issue::new(primary, reason, part);
            issue.members = members;
            include_dependents(&mut issue.members, [&local.objects, &remote.objects]);
            decisions.read(&issue)?;
            additional.extend(&issue.members);
            issues.push(issue);
        }
        if additional.is_empty() {
            let (orders_local, orders_remote) = if !input.scope.0.contains(&ObjectKind::Memory) {
                let keep_live = |old: &Orders, next: &Revisions| {
                    old.iter()
                        .filter(|(owner, _)| live(next.get(&connection(**owner))))
                        .map(|(id, order)| (*id, order.clone()))
                        .collect()
                };
                (
                    keep_live(&local.orders, &next_local.objects),
                    keep_live(&remote.orders, &next_remote.objects),
                )
            } else {
                merge_orders(
                    factory,
                    input.base,
                    local,
                    remote,
                    &next_local.objects,
                    &next_remote.objects,
                    blocked,
                )?
            };
            next_local.orders = orders_local;
            next_remote.orders = orders_remote;
            next_local
                .as_dataset(input.remote, input.remote.commit.clone())
                .validate()?;
            next_remote
                .as_dataset(input.remote, input.remote.commit.clone())
                .validate()?;
            return Ok((next_local, next_remote));
        }
        blocked.extend(additional);
    }
}

fn graph_problems(objects: &Revisions) -> Vec<(ConflictReason, &'static str, BTreeSet<ObjectRef>)> {
    let mut problems = Vec::new();
    let mut slots = BTreeMap::new();
    let mut names = BTreeMap::new();
    for (&object, revision) in objects {
        if !live(Some(revision)) {
            continue;
        }
        for target in edges(revision) {
            if !live(objects.get(&target)) {
                problems.push((
                    ConflictReason::ReferencedObject,
                    "required-reference",
                    BTreeSet::from([object, target]),
                ));
            }
        }
        if let Some(slot) = owned_slot(revision) {
            if let Some(other) = slots.insert(slot, object) {
                problems.push((
                    ConflictReason::ReferencedObject,
                    "owner-slot",
                    BTreeSet::from([object, other]),
                ));
            }
        }
        let key = match object.kind {
            ObjectKind::Connection => Some("alias"),
            ObjectKind::Snippet | ObjectKind::Playbook => Some("name"),
            _ => None,
        };
        if let Some(name) = key
            .and_then(|key| record_field(Some(revision), key))
            .and_then(Value::as_str)
        {
            if let Some(other) = names.insert((object.kind, name), object) {
                problems.push((
                    ConflictReason::NameCollision,
                    "name",
                    BTreeSet::from([object, other]),
                ));
            }
        }
        if object.kind == ObjectKind::Connection {
            let mut chain = BTreeSet::from([object]);
            let mut current = revision;
            while let Some(jump) = revision_link(current, LinkKind::Jump) {
                if !chain.insert(jump) || chain.len() > 5 {
                    problems.push((ConflictReason::ReferencedObject, "jump-chain", chain));
                    break;
                }
                let Some(next) = objects.get(&jump) else {
                    break;
                };
                current = next;
            }
        }
        if let Some(owner) = revision_link(revision, LinkKind::Connection) {
            let own_epoch = record_field(Some(revision), "connectionEpoch");
            let bound_epoch = record_field(objects.get(&owner), "epoch");
            if own_epoch.is_some() && bound_epoch.is_some() && own_epoch != bound_epoch {
                problems.push((
                    ConflictReason::IdentityChanged,
                    "owner-lifecycle",
                    BTreeSet::from([object, owner]),
                ));
            }
        }
    }
    problems
}

fn merge_orders(
    factory: &RevisionFactory,
    base: &MergeBaseline,
    local: &Snapshot,
    remote: &Snapshot,
    next_local: &Revisions,
    next_remote: &Revisions,
    blocked: &BTreeSet<ObjectRef>,
) -> Result<(Orders, Orders), ContractError> {
    let left_members = order_members(next_local);
    let right_members = order_members(next_remote);
    let mut base_orders = BTreeMap::new();
    for order in &base.memory_order {
        if base_orders.insert(order.connection_id, order).is_some() {
            return Err(ContractError::InvalidPackage);
        }
    }
    let owners: BTreeSet<_> = left_members
        .keys()
        .chain(right_members.keys())
        .chain(local.orders.keys())
        .chain(remote.orders.keys())
        .copied()
        .collect();
    let mut result = (Orders::new(), Orders::new());
    for owner in owners {
        let left = local.orders.get(&owner);
        let right = remote.orders.get(&owner);
        if blocked.contains(&connection(owner)) {
            if let Some(left) = left {
                result.0.insert(owner, left.clone());
            }
            if let Some(right) = right {
                result.1.insert(owner, right.clone());
            }
            continue;
        }
        let ancestor = base_orders.get(&owner).copied();
        let l_ids = left.map_or(&[][..], |order| order.entry_ids.as_slice());
        let r_ids = right.map_or(&[][..], |order| order.entry_ids.as_slice());
        let b_ids = ancestor.map_or(&[][..], |order| order.entry_ids.as_slice());
        let old_ids: BTreeSet<_> = b_ids.iter().copied().collect();
        let shared: BTreeSet<_> = l_ids
            .iter()
            .copied()
            .filter(|id| old_ids.contains(id))
            .collect::<BTreeSet<_>>()
            .intersection(&r_ids.iter().copied().collect())
            .copied()
            .collect();
        let old_sequence = |ids: &[ObjectId]| {
            ids.iter()
                .copied()
                .filter(|id| shared.contains(id))
                .collect::<Vec<_>>()
        };
        let old = old_sequence(b_ids);
        let left_reordered = old_sequence(l_ids) != old;
        let right_reordered = old_sequence(r_ids) != old;
        let order = if left_reordered && !right_reordered {
            // Keep published additions in their slots when the only reorder
            // edits common entries. Append new local entries after them.
            let mut reordered = old_sequence(l_ids).into_iter();
            r_ids
                .iter()
                .map(|entry| {
                    if shared.contains(entry) {
                        reordered.next().expect("same common entries")
                    } else {
                        *entry
                    }
                })
                .chain(l_ids.iter().copied())
                .collect::<Vec<_>>()
        } else {
            r_ids.iter().chain(l_ids).copied().collect()
        };
        let project = |members: Option<&BTreeSet<ObjectId>>| {
            let mut seen = BTreeSet::new();
            let allowed = |entry: &ObjectId| members.is_some_and(|set| set.contains(entry));
            order
                .iter()
                .copied()
                .chain(members.into_iter().flatten().copied())
                .filter(|entry| allowed(entry) && seen.insert(*entry))
                .collect::<Vec<_>>()
        };
        let left_ids = project(left_members.get(&owner));
        let right_ids = project(right_members.get(&owner));
        let left_active =
            live(next_local.get(&connection(owner))) && (left.is_some() || !left_ids.is_empty());
        let right_active =
            live(next_remote.get(&connection(owner))) && (right.is_some() || !right_ids.is_empty());
        let parents = || left.into_iter().chain(right).map(|order| order.revision);
        let use_order = |preferred: Option<&MemoryOrder>,
                         peer: Option<&MemoryOrder>,
                         ids: Vec<ObjectId>,
                         side| {
            preferred
                .filter(|order| order.entry_ids == ids)
                .or_else(|| peer.filter(|order| order.entry_ids == ids))
                .cloned()
                .unwrap_or_else(|| factory.order(owner, ids, parents(), side))
        };
        if left_active && right_active && left_ids == right_ids {
            let mut order = use_order(right, left, right_ids, "common");
            let diverged = left.zip(right).is_some_and(|(l, r)| {
                l.revision != r.revision
                    && l.entry_ids != r.entry_ids
                    && !l.parent_revisions.contains(&r.revision)
                    && !r.parent_revisions.contains(&l.revision)
                    && ancestor.is_some_and(|base| {
                        l.entry_ids != base.entry_ids && r.entry_ids != base.entry_ids
                    })
            });
            if diverged && parents().any(|parent| parent == order.revision) {
                order = factory.order(owner, order.entry_ids, parents(), "common");
            }
            result.0.insert(owner, order.clone());
            result.1.insert(owner, order);
        } else {
            if left_active {
                result
                    .0
                    .insert(owner, use_order(left, None, left_ids, "local"));
            }
            if right_active {
                result
                    .1
                    .insert(owner, use_order(right, None, right_ids, "remote"));
            }
        }
    }
    Ok(result)
}

fn order_members(objects: &Revisions) -> BTreeMap<ObjectId, BTreeSet<ObjectId>> {
    let mut members = BTreeMap::<_, BTreeSet<_>>::new();
    for (object, row) in objects {
        if object.kind == ObjectKind::Memory {
            if let Some(owner) = revision_link(row, LinkKind::Connection) {
                members.entry(owner.id).or_default().insert(object.id);
            }
        }
    }
    members
}

#[allow(clippy::too_many_arguments)]
fn build_output(
    input: &MergeInput<'_>,
    original_local: &Snapshot,
    local: &Snapshot,
    remote: &Snapshot,
    next_local: &Snapshot,
    next_remote: &Snapshot,
    associations: &BTreeMap<ObjectRef, ObjectRef>,
    originals: &BTreeMap<ObjectRef, ObjectRef>,
    results: &BTreeMap<ObjectRef, ObjectMerge>,
    bases: &BTreeMap<ObjectRef, ObjectBaseline>,
    blocked: &BTreeSet<ObjectRef>,
    receive: bool,
    publish: bool,
) -> Result<MergeOutput, ContractError> {
    let mut next_baseline = input.base.clone();
    let mut next_bases = bases.clone();
    let mut local_operations = LocalOperations {
        associations: if receive {
            associations.clone()
        } else {
            BTreeMap::new()
        },
        ..LocalOperations::default()
    };
    let mut needs_credentials = Vec::new();
    let mut changes = ChangeCounts::default();
    let mut remote_materials = BTreeMap::new();

    for (&object, item) in results {
        let old_local = local.objects.get(&object);
        let old_remote = remote.objects.get(&object);
        let local_origin = originals.get(&object).copied().unwrap_or(object);
        let original = original_local.objects.get(&local_origin);
        let proposed_local = next_local.objects.get(&object);
        let proposed_remote = next_remote.objects.get(&object);
        let new_local = if receive {
            proposed_local
        } else if local_origin == object {
            original
        } else {
            None
        };
        let new_remote = if publish { proposed_remote } else { old_remote };
        let in_scope = input.scope.0.contains(&object.kind);
        let active = in_scope && !blocked.contains(&object);
        let material = if active { item.material } else { None };
        if active && item.pending_material {
            needs_credentials.push(object);
        }
        if material_state(new_remote) == Some(MaterialState::Present) {
            let source = if new_remote == old_remote {
                MaterialSource::Remote(object)
            } else {
                material.ok_or(ContractError::InvalidPackage)?
            };
            remote_materials.insert(object, source);
        }
        if let Some(new) = new_local.filter(|new| receive && Some(*new) != original) {
            local_operations.upsert_objects.push(new.clone());
            if material_state(Some(new)) == Some(MaterialState::Present) {
                let source = material
                    .or_else(|| {
                        (material_state(original) == Some(MaterialState::Present))
                            .then_some(MaterialSource::Local(local_origin))
                    })
                    .ok_or(ContractError::InvalidPackage)?;
                local_operations.materials.insert(object, source);
            }
            if object.kind == ObjectKind::Memory {
                if let Some(owner) = revision_link(new, LinkKind::Connection)
                    .or_else(|| original.and_then(|old| revision_link(old, LinkKind::Connection)))
                {
                    let old_history = original
                        .filter(|old| live(Some(*old)))
                        .map(history_rows)
                        .transpose()?;
                    let new_history = live(Some(new)).then(|| history_rows(new)).transpose()?;
                    if old_history
                        .as_ref()
                        .zip(new_history.as_ref())
                        .is_some_and(|(old, new)| !new.starts_with(old))
                    {
                        local_operations.invalidate_memory_cursors.insert(owner.id);
                    }
                }
            }
        }

        if active && !item.pending_material {
            if let (Some(a), Some(b)) = (new_local, new_remote) {
                if a == b {
                    next_bases.insert(
                        object,
                        ObjectBaseline {
                            object,
                            common: Some(a.clone()),
                            fields: BTreeMap::new(),
                            links: BTreeMap::new(),
                        },
                    );
                } else if let Some(base) = item
                    .field_base
                    .as_ref()
                    .filter(|_| new_local == proposed_local && new_remote == proposed_remote)
                {
                    next_bases.insert(object, base.clone());
                }
            }
        }
        if !in_scope || blocked.contains(&object) || item.pending_material {
            continue;
        }
        let receive = new_local != old_local;
        let publish = new_remote != old_remote;
        changes.received += u64::from(receive);
        changes.published += u64::from(publish);
        changes.merged += u64::from(receive && publish);
        changes.unchanged +=
            u64::from(!receive && !publish && new_local.is_some() && new_local == new_remote);
        let deleted = |old, new: Option<&Revision>| live(old) && new.is_some() && !live(new);
        if deleted(old_local, new_local) || deleted(old_remote, new_remote) {
            changes.deletions += 1;
        }
    }
    next_baseline.objects = next_bases.into_values().collect();

    let mut order_bases: BTreeMap<_, _> = input
        .base
        .memory_order
        .iter()
        .map(|order| (order.connection_id, order.clone()))
        .collect();
    let owners: BTreeSet<_> = local
        .orders
        .keys()
        .chain(remote.orders.keys())
        .chain(next_local.orders.keys())
        .chain(next_remote.orders.keys())
        .copied()
        .collect();
    for owner in owners {
        let object = connection(owner);
        let local_origin = originals.get(&object).copied().unwrap_or(object);
        let prior = original_local.orders.get(&local_origin.id);
        let local_order = if receive {
            next_local.orders.get(&owner)
        } else {
            original_local.orders.get(&owner)
        };
        let remote_order = if publish {
            next_remote.orders.get(&owner)
        } else {
            remote.orders.get(&owner)
        };
        if receive && local_order != prior {
            if let Some(new) = local_order {
                local_operations.upsert_memory_order.push(new.clone());
            } else if prior.is_some() {
                local_operations.remove_memory_order.push(owner);
            }
            if prior.is_some_and(|prior| {
                !local_order.is_some_and(|new| new.entry_ids.starts_with(&prior.entry_ids))
                    || local_origin.id != owner
            }) {
                local_operations.invalidate_memory_cursors.insert(owner);
            }
        }
        if input.scope.0.contains(&ObjectKind::Memory) && !blocked.contains(&object) {
            if let Some(order) = local_order.filter(|_| local_order == remote_order) {
                order_bases.insert(owner, order.clone());
            } else if local_order.is_none() && remote_order.is_none() {
                order_bases.remove(&owner);
            }
            // Order-only changes are visible even when all entries retained
            // their content revisions.
            let receive = order_rearranged(local.orders.get(&owner), local_order);
            let publish = order_rearranged(remote.orders.get(&owner), remote_order);
            changes.received += u64::from(receive);
            changes.published += u64::from(publish);
            changes.merged += u64::from(receive && publish);
        }
    }
    next_baseline.memory_order = order_bases.into_values().collect();

    let candidate_remote = if publish
        && (next_remote.objects != remote.objects || next_remote.orders != remote.orders)
    {
        let commit = Commit {
            commit_id: input.publication.commit_id,
            parent_commit_ids: vec![input.remote.commit.commit_id],
            generation: input
                .remote
                .commit
                .generation
                .checked_add(1)
                .ok_or(ContractError::InvalidPackage)?,
            operation_id: input.publication.operation_id,
            created_at: input.publication.created_at,
        };
        let dataset = next_remote.as_dataset(input.remote, commit);
        dataset.validate()?;
        Some(dataset)
    } else {
        remote_materials.clear();
        None
    };
    Ok(MergeOutput {
        candidate_remote,
        local_operations,
        remote_materials,
        changes,
        next_baseline,
        needs_credentials,
        conflicts: Vec::new(),
        dependency_groups: Vec::new(),
    })
}

fn order_rearranged(prior: Option<&MemoryOrder>, next: Option<&MemoryOrder>) -> bool {
    let (Some(prior), Some(next)) = (prior, next) else {
        return false;
    };
    let prior_members: BTreeSet<_> = prior.entry_ids.iter().copied().collect();
    let next_members: BTreeSet<_> = next.entry_ids.iter().copied().collect();
    let prior_common = prior
        .entry_ids
        .iter()
        .filter(|id| next_members.contains(id));
    let next_common = next
        .entry_ids
        .iter()
        .filter(|id| prior_members.contains(id));
    prior_common.ne(next_common)
}
