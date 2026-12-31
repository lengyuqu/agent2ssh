//! Read-only identity and first-join evidence. Alias is only a label.

use super::contract::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::net::{IpAddr, Ipv6Addr};
use uuid::Uuid;

pub(super) type Fields = BTreeMap<String, Value>;

pub(super) fn stable_id(domain: &str, value: &(impl Serialize + ?Sized)) -> Uuid {
    let bytes = serde_json::to_vec(&(domain, value)).expect("serializable internal identity");
    let digest = Sha256::digest(bytes);
    let mut id: [u8; 16] = digest[..16].try_into().expect("fixed digest size");
    id[6] = (id[6] & 0x0f) | 0x80;
    id[8] = (id[8] & 0x3f) | 0x80;
    Uuid::from_bytes(id)
}

pub fn normalize_address(raw: &str) -> Option<String> {
    let raw = raw.trim();
    let address = raw
        .strip_prefix('[')
        .and_then(|inner| inner.strip_suffix(']'))
        .unwrap_or(raw);
    if let Ok(ip) = address.parse::<IpAddr>() {
        return Some(ip.to_string());
    }
    if let Some((ip, zone)) = address.split_once('%') {
        if !zone.is_empty()
            && zone
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        {
            return Some(format!("{}%{zone}", ip.parse::<Ipv6Addr>().ok()?));
        }
        return None;
    }
    (!raw.is_empty()
        && raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b)))
    .then(|| raw.to_ascii_lowercase())
}

pub(super) fn record(fields: Fields, mut references: Vec<ObjectLink>) -> RevisionState {
    references.sort_unstable();
    RevisionState::Live {
        payload: ObjectPayload::Record { fields },
        references,
    }
}

pub(super) fn fields(row: &Revision) -> Option<&Fields> {
    match &row.state {
        RevisionState::Live {
            payload: ObjectPayload::Record { fields } | ObjectPayload::ManagedKey { fields, .. },
            ..
        } => Some(fields),
        _ => None,
    }
}

pub(super) fn dependencies(row: &Revision) -> impl Iterator<Item = ObjectRef> + '_ {
    let (references, owner) = match &row.state {
        RevisionState::Live {
            payload,
            references,
        } => {
            let owner = match payload {
                ObjectPayload::Credential { owner, .. } => Some(*owner),
                _ => None,
            };
            (references.as_slice(), owner)
        }
        RevisionState::Tombstone { .. } => (&[][..], None),
    };
    references.iter().map(|link| link.target).chain(owner)
}

fn link(row: &Revision, relation: LinkKind) -> Option<ObjectRef> {
    match &row.state {
        RevisionState::Live { references, .. } => references
            .iter()
            .find(|link| link.relation == relation)
            .map(|link| link.target),
        RevisionState::Tombstone { .. } => None,
    }
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub(super) struct Endpoint {
    pub protocol: String,
    pub address: String,
    pub port: u16,
    pub account: Option<String>,
}

impl Endpoint {
    fn from_revision(row: &Revision) -> Option<Self> {
        let fields = fields(row)?;
        let protocol = fields.get("protocol")?.as_str()?;
        let account = match row.object.kind {
            ObjectKind::Connection if protocol == "ssh" => Some(
                fields
                    .get("loginAccount")?
                    .as_str()
                    .filter(|name| !name.trim().is_empty())?
                    .to_owned(),
            ),
            ObjectKind::Proxy if matches!(protocol, "http" | "socks5") => fields
                .get("username")
                .and_then(Value::as_str)
                .map(str::to_owned),
            _ => return None,
        };
        let port = match fields.get("port") {
            None | Some(Value::Null) if protocol == "ssh" => 22,
            Some(value) => u16::try_from(value.as_u64()?).ok()?,
            None => return None,
        };
        (port != 0).then_some(Self {
            protocol: protocol.into(),
            address: normalize_address(fields.get("address")?.as_str()?)?,
            port,
            account,
        })
    }

    fn device_specific(&self) -> bool {
        self.address.trim_end_matches('.') == "localhost"
            || self.address.contains('%')
            || self
                .address
                .parse::<IpAddr>()
                .is_ok_and(|ip| ip.is_loopback())
    }
}

type Route = Vec<(Endpoint, Option<Endpoint>)>;

struct Index<'a> {
    rows: BTreeMap<ObjectRef, &'a Revision>,
    routes: BTreeMap<ObjectRef, Route>,
    counts: BTreeMap<Route, usize>,
}

impl<'a> Index<'a> {
    fn new(rows: &'a [Revision]) -> Result<Self, ContractError> {
        let indexed: BTreeMap<_, _> = rows.iter().map(|row| (row.object, row)).collect();
        if indexed.len() != rows.len() {
            return Err(ContractError::InvalidPackage);
        }
        let routes: BTreeMap<_, _> = indexed
            .keys()
            .filter(|object| object.kind == ObjectKind::Connection)
            .filter_map(|&object| Some((object, read_route(&indexed, object)?)))
            .collect();
        let mut counts = BTreeMap::new();
        for route in routes.values() {
            *counts.entry(route.clone()).or_default() += 1;
        }
        Ok(Self {
            rows: indexed,
            routes,
            counts,
        })
    }
}

fn read_route(rows: &BTreeMap<ObjectRef, &Revision>, first: ObjectRef) -> Option<Route> {
    let mut seen = BTreeSet::new();
    let mut next = Some(first);
    let mut route = Vec::new();
    while let Some(object) = next {
        if object.kind != ObjectKind::Connection || !seen.insert(object) || seen.len() > 5 {
            return None;
        }
        let row = rows.get(&object)?;
        let endpoint = Endpoint::from_revision(row)?;
        let proxy = match link(row, LinkKind::Proxy) {
            Some(proxy) if proxy.kind == ObjectKind::Proxy => {
                Some(Endpoint::from_revision(rows.get(&proxy)?)?)
            }
            Some(_) => return None,
            None => None,
        };
        route.push((endpoint, proxy));
        next = link(row, LinkKind::Jump);
    }
    Some(route)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AssociationClass {
    Match,
    Candidate,
    Forbidden,
    Unmatched,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AssociationReason {
    ConfirmedMappingSameLifecycleAndRoute,
    ConfirmedMappingSameProxyIdentity,
    StableIdentity,
    DifferentLoginAccount,
    DifferentOwnerAccount,
    DifferentProxyIdentity,
    DifferentManagedKey,
    DifferentOwnerOrPurpose,
    SameEffectiveRouteWithoutMapping,
    RouteChangedRequiresReview,
    AmbiguousEquivalentRoute,
    IndependentAddition,
    DifferentLifecycleAfterDeletion,
    UnmappedCrossDatasetIdCollision,
    UnresolvedRoute,
    DisplayNameOnly,
    DeviceSpecificRoute,
    SamePublicKey,
}

/// Redacted preview. This DTO carries only typed IDs, reasons and dependencies.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Association {
    pub left: Option<ObjectRef>,
    pub right: Option<ObjectRef>,
    pub classification: AssociationClass,
    pub reason: AssociationReason,
    pub dependencies: Vec<ObjectRef>,
}

/// A trusted mapping from an earlier apply for the caller's bound service and
/// target. Store beside the target binding and reload only for that target.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfirmedAssociation {
    left_dataset: DatasetId,
    right_dataset: DatasetId,
    left: ObjectRef,
    right: ObjectRef,
    left_evidence: Uuid,
    right_evidence: Uuid,
}

fn epoch(row: &Revision) -> Option<Uuid> {
    let value = fields(row)?.get("epoch")?.as_str()?;
    Uuid::parse_str(value).ok().filter(|id| !id.is_nil())
}

fn evidence(index: &Index<'_>, row: &Revision) -> Option<Uuid> {
    match row.object.kind {
        ObjectKind::Connection => Some(stable_id(
            "association-connection",
            &(epoch(row)?, index.routes.get(&row.object)?),
        )),
        ObjectKind::Proxy => Some(stable_id(
            "association-proxy",
            &Endpoint::from_revision(row)?,
        )),
        ObjectKind::Group | ObjectKind::Snippet | ObjectKind::Playbook => {
            Some(stable_id("association-named", &row.object))
        }
        ObjectKind::ManagedKey => Some(stable_id(
            "association-key",
            fields(row)?.get("publicKey")?.as_str()?,
        )),
        _ => None,
    }
}

impl ConfirmedAssociation {
    /// Call only when accepting an association selected by the user. Current
    /// identity evidence is rechecked before the mapping can associate rows.
    pub fn confirm(
        left_dataset: DatasetId,
        left_rows: &[Revision],
        left: ObjectRef,
        right_dataset: DatasetId,
        right_rows: &[Revision],
        right: ObjectRef,
    ) -> Result<Self, ContractError> {
        let left_index = Index::new(left_rows)?;
        let right_index = Index::new(right_rows)?;
        let left_row = left_index
            .rows
            .get(&left)
            .ok_or(ContractError::InvalidRequest)?;
        let right_row = right_index
            .rows
            .get(&right)
            .ok_or(ContractError::InvalidRequest)?;
        let comparison =
            AssociationView::new(left_dataset, &left_index, right_dataset, &right_index, &[]);
        if comparison.classify(Some(left), Some(right)).classification
            != AssociationClass::Candidate
        {
            return Err(ContractError::InvalidRequest);
        }
        Ok(Self {
            left_dataset,
            right_dataset,
            left,
            right,
            left_evidence: evidence(&left_index, left_row).ok_or(ContractError::InvalidRequest)?,
            right_evidence: evidence(&right_index, right_row)
                .ok_or(ContractError::InvalidRequest)?,
        })
    }
}

struct AssociationView<'a> {
    left_dataset: DatasetId,
    left: &'a Index<'a>,
    right_dataset: DatasetId,
    right: &'a Index<'a>,
    confirmed: &'a [ConfirmedAssociation],
}

impl<'a> AssociationView<'a> {
    fn new(
        left_dataset: DatasetId,
        left: &'a Index<'a>,
        right_dataset: DatasetId,
        right: &'a Index<'a>,
        confirmed: &'a [ConfirmedAssociation],
    ) -> Self {
        Self {
            left_dataset,
            left,
            right_dataset,
            right,
            confirmed,
        }
    }

    fn confirmed(&self, left: &Revision, right: &Revision) -> bool {
        self.confirmed.iter().any(|mapping| {
            mapping.left_dataset == self.left_dataset
                && mapping.right_dataset == self.right_dataset
                && mapping.left == left.object
                && mapping.right == right.object
                && evidence(self.left, left) == Some(mapping.left_evidence)
                && evidence(self.right, right) == Some(mapping.right_evidence)
        })
    }

    fn classify(&self, left: Option<ObjectRef>, right: Option<ObjectRef>) -> Association {
        let left_row = left.and_then(|id| self.left.rows.get(&id).copied());
        let right_row = right.and_then(|id| self.right.rows.get(&id).copied());
        let (classification, reason) = match (left_row, right_row) {
            (Some(left), Some(right)) => self.compare(left, right),
            _ => (
                AssociationClass::Unmatched,
                AssociationReason::IndependentAddition,
            ),
        };
        let dependencies: BTreeSet<_> = left_row
            .into_iter()
            .chain(right_row)
            .flat_map(dependencies)
            .collect();
        Association {
            left,
            right,
            classification,
            reason,
            dependencies: dependencies.into_iter().collect(),
        }
    }

    fn compare(&self, left: &Revision, right: &Revision) -> (AssociationClass, AssociationReason) {
        use AssociationClass::*;
        use AssociationReason::*;

        if left.object.kind != right.object.kind {
            return (Unmatched, IndependentAddition);
        }
        let same_dataset = self.left_dataset == self.right_dataset;
        let same_id = left.object == right.object;
        if matches!(left.state, RevisionState::Tombstone { .. })
            || matches!(right.state, RevisionState::Tombstone { .. })
        {
            return (Forbidden, DifferentLifecycleAfterDeletion);
        }
        let confirmed = self.confirmed(left, right);
        if same_id && !same_dataset && !confirmed {
            return (Forbidden, UnmappedCrossDatasetIdCollision);
        }

        match left.object.kind {
            ObjectKind::Connection => {
                let (Some(l), Some(r)) = (
                    self.left.routes.get(&left.object),
                    self.right.routes.get(&right.object),
                ) else {
                    return (Forbidden, UnresolvedRoute);
                };
                if l[0].0.account != r[0].0.account {
                    return (Forbidden, DifferentLoginAccount);
                }
                if l[0].0 != r[0].0 {
                    return if same_id {
                        (Candidate, RouteChangedRequiresReview)
                    } else {
                        (Unmatched, IndependentAddition)
                    };
                }
                if same_id && same_dataset && (epoch(left).is_none() || epoch(left) != epoch(right))
                {
                    return (Forbidden, DifferentLifecycleAfterDeletion);
                }
                if l.iter().chain(r).any(|(endpoint, proxy)| {
                    endpoint.device_specific()
                        || proxy.as_ref().is_some_and(Endpoint::device_specific)
                }) {
                    return (Candidate, DeviceSpecificRoute);
                }
                if confirmed {
                    return (Match, ConfirmedMappingSameLifecycleAndRoute);
                }
                if l != r {
                    return (Candidate, RouteChangedRequiresReview);
                }
                if same_id {
                    return (Match, StableIdentity);
                }
                if self.left.counts[l] > 1 || self.right.counts[r] > 1 {
                    return (Candidate, AmbiguousEquivalentRoute);
                }
                (Candidate, SameEffectiveRouteWithoutMapping)
            }
            ObjectKind::Proxy => {
                match (
                    Endpoint::from_revision(left),
                    Endpoint::from_revision(right),
                ) {
                    (Some(l), Some(r)) if l == r => {
                        if l.device_specific() {
                            (Candidate, DeviceSpecificRoute)
                        } else if confirmed {
                            (Match, ConfirmedMappingSameProxyIdentity)
                        } else if same_id {
                            (Match, StableIdentity)
                        } else {
                            (Candidate, SameEffectiveRouteWithoutMapping)
                        }
                    }
                    _ => (Forbidden, DifferentProxyIdentity),
                }
            }
            ObjectKind::Profile | ObjectKind::Memory | ObjectKind::Credential => {
                let (Some(l), Some(r)) = (
                    dependencies(left)
                        .next()
                        .and_then(|id| self.left.rows.get(&id)),
                    dependencies(right)
                        .next()
                        .and_then(|id| self.right.rows.get(&id)),
                ) else {
                    return (Forbidden, DifferentOwnerOrPurpose);
                };
                let allowed_owner = |kind| match left.object.kind {
                    ObjectKind::Profile | ObjectKind::Memory => kind == ObjectKind::Connection,
                    ObjectKind::Credential => matches!(
                        kind,
                        ObjectKind::Connection | ObjectKind::Proxy | ObjectKind::ManagedKey
                    ),
                    _ => false,
                };
                if !allowed_owner(l.object.kind) || !allowed_owner(r.object.kind) {
                    return (Forbidden, DifferentOwnerOrPurpose);
                }
                let owner_match = self.compare(l, r);
                if owner_match.1 == DifferentLoginAccount {
                    return (Forbidden, DifferentOwnerAccount);
                }
                let same_purpose = match (&left.state, &right.state) {
                    (
                        RevisionState::Live {
                            payload: ObjectPayload::Credential { purpose: l, .. },
                            ..
                        },
                        RevisionState::Live {
                            payload: ObjectPayload::Credential { purpose: r, .. },
                            ..
                        },
                    ) => l == r,
                    _ => left.object.kind != ObjectKind::Credential,
                };
                if owner_match.0 != Match || !same_purpose {
                    return (Forbidden, DifferentOwnerOrPurpose);
                }
                if same_id
                    || matches!(
                        left.object.kind,
                        ObjectKind::Profile | ObjectKind::Credential
                    )
                {
                    (Match, StableIdentity)
                } else {
                    (Unmatched, IndependentAddition)
                }
            }
            ObjectKind::ManagedKey => {
                let identity = fields(left)
                    .and_then(|value| value.get("publicKey"))
                    .and_then(Value::as_str);
                if identity.is_some_and(|key| {
                    !key.trim().is_empty()
                        && fields(right)
                            .and_then(|value| value.get("publicKey"))
                            .and_then(Value::as_str)
                            == Some(key)
                }) {
                    if same_id || confirmed {
                        (Match, SamePublicKey)
                    } else {
                        (Candidate, SamePublicKey)
                    }
                } else if same_id {
                    (Forbidden, DifferentManagedKey)
                } else {
                    (Unmatched, IndependentAddition)
                }
            }
            _ if same_id || confirmed => (Match, StableIdentity),
            ObjectKind::Group | ObjectKind::Snippet | ObjectKind::Playbook
                if fields(left)
                    .and_then(|f| f.get("name"))
                    .is_some_and(|name| {
                        fields(right).and_then(|f| f.get("name")) == Some(name)
                    }) =>
            {
                (Candidate, DisplayNameOnly)
            }
            _ => (Unmatched, IndependentAddition),
        }
    }
}

pub fn classify_pair(
    left_dataset: DatasetId,
    left: &[Revision],
    right_dataset: DatasetId,
    right: &[Revision],
    pair: (Option<ObjectRef>, Option<ObjectRef>),
    confirmed: &[ConfirmedAssociation],
) -> Result<Association, ContractError> {
    let left_index = Index::new(left)?;
    let right_index = Index::new(right)?;
    let view = AssociationView::new(
        left_dataset,
        &left_index,
        right_dataset,
        &right_index,
        confirmed,
    );
    if pair.0.is_some_and(|id| !left_index.rows.contains_key(&id))
        || pair.1.is_some_and(|id| !right_index.rows.contains_key(&id))
    {
        return Err(ContractError::InvalidRequest);
    }
    Ok(view.classify(pair.0, pair.1))
}

/// Compare the caller's selected candidates in one pass. This avoids comparing
/// every memory/credential against every other row in a large dataset.
pub fn associations(
    left_dataset: DatasetId,
    left: &[Revision],
    right_dataset: DatasetId,
    right: &[Revision],
    pairs: &[(Option<ObjectRef>, Option<ObjectRef>)],
    confirmed: &[ConfirmedAssociation],
) -> Result<Vec<Association>, ContractError> {
    let left_index = Index::new(left)?;
    let right_index = Index::new(right)?;
    let view = AssociationView::new(
        left_dataset,
        &left_index,
        right_dataset,
        &right_index,
        confirmed,
    );
    pairs
        .iter()
        .map(|&(left, right)| {
            if left.is_some_and(|id| !left_index.rows.contains_key(&id))
                || right.is_some_and(|id| !right_index.rows.contains_key(&id))
            {
                return Err(ContractError::InvalidRequest);
            }
            Ok(view.classify(left, right))
        })
        .collect()
}

fn discovery_keys(row: &Revision) -> Vec<(ObjectKind, String)> {
    let id = format!("id/{}", row.object.id.as_uuid());
    let mut keys = vec![(row.object.kind, id)];
    // A connection can have exactly one profile. Independent first edits
    // may allocate different profile IDs for the same confirmed owner.
    if row.object.kind == ObjectKind::Profile {
        if let Some(owner) = link(row, LinkKind::Connection) {
            keys.push((ObjectKind::Profile, format!("owner/{}", owner.id.as_uuid())));
        }
    }
    if let Some(endpoint) = Endpoint::from_revision(row) {
        keys.push((
            row.object.kind,
            format!("endpoint/{}/{}", endpoint.address, endpoint.port),
        ));
    }
    if let Some(fields) = fields(row) {
        for name in ["alias", "name", "publicKey", "closeWindowAction"] {
            if let Some(label) = fields.get(name).and_then(Value::as_str) {
                keys.push((row.object.kind, format!("{name}/{label}")));
            }
        }
    }
    keys
}

/// Discover first-join pairs from normalized endpoint/label keys, stable IDs
/// and confirmed mappings. No command bodies or endpoint names leave the preview.
pub fn discover_associations(
    left_dataset: DatasetId,
    left: &[Revision],
    right_dataset: DatasetId,
    right: &[Revision],
    confirmed: &[ConfirmedAssociation],
) -> Result<Vec<Association>, ContractError> {
    let left_index = Index::new(left)?;
    let right_index = Index::new(right)?;
    let view = AssociationView::new(
        left_dataset,
        &left_index,
        right_dataset,
        &right_index,
        confirmed,
    );
    let mut right_keys: BTreeMap<_, Vec<_>> = BTreeMap::new();
    for row in right {
        for key in discovery_keys(row) {
            right_keys.entry(key).or_default().push(row.object);
        }
    }
    let mut pairs = BTreeSet::new();
    for row in left {
        for key in discovery_keys(row) {
            if let Some(targets) = right_keys.get(&key) {
                pairs.extend(targets.iter().map(|&target| (row.object, target)));
            }
        }
    }
    for prior in confirmed {
        if prior.left_dataset == left_dataset
            && prior.right_dataset == right_dataset
            && left_index.rows.contains_key(&prior.left)
            && right_index.rows.contains_key(&prior.right)
        {
            pairs.insert((prior.left, prior.right));
        }
    }

    let mut result = Vec::new();
    let mut paired_left = BTreeSet::new();
    let mut paired_right = BTreeSet::new();
    for (left, right) in pairs {
        let pair = view.classify(Some(left), Some(right));
        if pair.classification != AssociationClass::Unmatched {
            paired_left.insert(left);
            paired_right.insert(right);
            result.push(pair);
        }
    }
    result.extend(
        left_index
            .rows
            .keys()
            .filter(|id| !paired_left.contains(id))
            .map(|&id| view.classify(Some(id), None)),
    );
    result.extend(
        right_index
            .rows
            .keys()
            .filter(|id| !paired_right.contains(id))
            .map(|&id| view.classify(None, Some(id))),
    );
    Ok(result)
}
