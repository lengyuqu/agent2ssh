//! G1 contract. Only the client DTOs below are suitable for HTTP responses.

use std::collections::{BTreeMap, BTreeSet};

use chrono::{DateTime, TimeDelta, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

pub const SCHEMA_VERSION: u32 = 2;
pub const CAPABILITY: &str = "webdav.dataset.v2";
pub const HEAD_FILENAME: &str = "head.a2ssh-v2";
pub const BACKUP_DIRECTORY: &str = "backups";
pub const ENVELOPE_MAGIC: &[u8] = b"AGENT2SSH_ENCRYPTED_DATASET_V2";
pub const MAX_PACKAGE_BYTES: usize = 20 * 1024 * 1024;
pub const PLAN_TTL: TimeDelta = TimeDelta::minutes(10);

const KNOWN_REQUIRED_FEATURES: &[&str] = &["object-revisions.v1", "portable-material.v1"];

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, thiserror::Error)]
#[serde(rename_all = "snake_case")]
pub enum ContractError {
    #[error("invalid request")]
    InvalidRequest,
    #[error("operation not found")]
    OperationNotFound,
    #[error("WebDAV V2 capability is unavailable")]
    Unsupported,
    #[error("unsupported package schema")]
    UnsupportedSchema,
    #[error("unknown required package feature")]
    UnsupportedFeature,
    #[error("format requires explicit migration")]
    MigrationRequired,
    #[error("invalid package or inconsistent object graph")]
    InvalidPackage,
    #[error("package exceeds the size limit")]
    PackageTooLarge,
    #[error("package authentication failed")]
    AuthenticationFailed,
    #[error("WebDAV service access was denied")]
    AccessDenied,
    #[error("WebDAV service is unreachable")]
    Unreachable,
    #[error("credential store is locked")]
    Locked,
    #[error("credential material must be supplied or associated")]
    NeedsCredentials,
    #[error("service, target or dataset changed")]
    TargetChanged,
    #[error("the previously bound remote head is missing")]
    RemoteMissing,
    #[error("remote cannot prove conditional writes")]
    ConditionalWriteUnsupported,
    #[error("remote head changed; create a new plan")]
    RemoteChanged,
    #[error("plan expired; create a new plan")]
    PlanExpired,
    #[error("plan inputs changed; create a new plan")]
    PlanStale,
    #[error("operation ID was already used with a different request")]
    OperationIdReused,
    #[error("remote outcome is unknown; query the operation")]
    OutcomeUnknown,
    #[error("local transaction needs recovery")]
    LocalRecoveryRequired,
}

macro_rules! protocol_ids {
    ($($name:ident),+ $(,)?) => {
        $(
            #[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
            #[serde(try_from = "Uuid")]
            pub struct $name(Uuid);

            impl $name {
                pub fn new() -> Self {
                    Self(Uuid::new_v4())
                }

                pub fn as_uuid(self) -> Uuid {
                    self.0
                }
            }

            impl Default for $name {
                fn default() -> Self {
                    Self::new()
                }
            }

            impl TryFrom<Uuid> for $name {
                type Error = ContractError;

                fn try_from(id: Uuid) -> Result<Self, Self::Error> {
                    if id.is_nil() {
                        return Err(ContractError::InvalidRequest);
                    }
                    Ok(Self(id))
                }
            }
        )+
    }
}

protocol_ids!(
    DatasetId,
    CommitId,
    ObjectId,
    RevisionId,
    OperationId,
    PlanId,
    ConflictId,
    BackupId,
    DownloadId,
    ConfigSpaceId,
    ServiceInstanceId,
);

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ObjectKind {
    Connection,
    Group,
    Proxy,
    ManagedKey,
    Credential,
    Profile,
    Memory,
    Snippet,
    Playbook,
    Preference,
    BehaviorSetting,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ObjectRef {
    pub kind: ObjectKind,
    pub id: ObjectId,
}

// Decoded, authenticated package metadata. In-process adapters can inspect this
// model without accessing the material table.
#[derive(PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Dataset {
    pub schema_version: u32,
    pub required_features: Vec<String>,
    pub dataset_id: DatasetId,
    pub commit: Commit,
    pub objects: Vec<Revision>,
    pub memory_order: Vec<MemoryOrder>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Commit {
    pub commit_id: CommitId,
    pub parent_commit_ids: Vec<CommitId>,
    pub generation: u64,
    pub operation_id: OperationId,
    pub created_at: DateTime<Utc>,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Revision {
    pub object: ObjectRef,
    pub revision: RevisionId,
    pub parent_revisions: Vec<RevisionId>,
    pub updated_at: DateTime<Utc>,
    pub state: RevisionState,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "status",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum RevisionState {
    Live {
        payload: ObjectPayload,
        references: Vec<ObjectLink>,
    },
    Tombstone {
        deleted_at: DateTime<Utc>,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LinkKind {
    Group,
    Jump,
    Proxy,
    ManagedKey,
    Connection,
    Playbook,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ObjectLink {
    pub relation: LinkKind,
    pub target: ObjectRef,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "type",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum ObjectPayload {
    /// Kind-specific, canonical business fields owned by the object adapters.
    /// References and credential material use their typed fields instead.
    Record {
        fields: BTreeMap<String, serde_json::Value>,
    },
    Credential {
        purpose: CredentialPurpose,
        owner: ObjectRef,
        material_state: MaterialState,
    },
    ManagedKey {
        fields: BTreeMap<String, serde_json::Value>,
        material_state: MaterialState,
    },
    BehaviorSetting {
        setting: BehaviorSettingKind,
        fields: BTreeMap<String, serde_json::Value>,
    },
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum CredentialPurpose {
    /// The same login material is used for sudo when local policy permits it.
    SshLogin {},
    Su {
        target_account: String,
    },
    ProxyPassword {},
    PrivateKeyPassphrase {},
}

impl CredentialPurpose {
    fn owner_kind(&self) -> ObjectKind {
        match self {
            Self::SshLogin {} | Self::Su { .. } => ObjectKind::Connection,
            Self::ProxyPassword {} => ObjectKind::Proxy,
            Self::PrivateKeyPassphrase {} => ObjectKind::ManagedKey,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MaterialState {
    Present,
    Cleared,
    Missing,
    LocalOnly,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BehaviorSettingKind {
    Policy,
    RiskRules,
    ExecutionLimits,
    Anomaly,
    Webhook,
    ConnectionRisk,
    ConnectionAi,
    ConnectionInit,
    PlaybookRisk,
}

/// Revises order independently of profile fields, connection metadata and memory entries.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MemoryOrder {
    pub connection_id: ObjectId,
    pub revision: RevisionId,
    pub parent_revisions: Vec<RevisionId>,
    pub entry_ids: Vec<ObjectId>,
}

impl Dataset {
    pub fn validate(&self) -> Result<(), ContractError> {
        use ContractError::InvalidPackage;

        if self.schema_version != SCHEMA_VERSION {
            return Err(ContractError::UnsupportedSchema);
        }
        if self
            .required_features
            .iter()
            .any(|feature| !KNOWN_REQUIRED_FEATURES.contains(&feature.as_str()))
        {
            return Err(ContractError::UnsupportedFeature);
        }
        if !unique(&self.required_features)
            || !valid_parents(self.commit.commit_id, &self.commit.parent_commit_ids)
            || self.commit.generation == 0
            || (self.commit.generation == 1) != self.commit.parent_commit_ids.is_empty()
        {
            return Err(InvalidPackage);
        }

        Self::validate_graph(&self.objects, &self.memory_order)
    }

    fn validate_graph(
        rows: &[Revision],
        memory_order: &[MemoryOrder],
    ) -> Result<(), ContractError> {
        use ContractError::InvalidPackage;

        let mut live = BTreeMap::new();
        let mut objects = BTreeSet::new();
        let mut revisions = BTreeSet::new();
        for revision in rows {
            revision.validate()?;
            if !objects.insert(revision.object) || !revisions.insert(revision.revision) {
                return Err(InvalidPackage);
            }
            if let RevisionState::Live {
                payload,
                references,
            } = &revision.state
            {
                live.insert(revision.object, (payload, references));
            }
        }

        let mut credentials = BTreeSet::new();
        let mut profiles = BTreeSet::new();
        let mut memories = BTreeSet::new();
        let mut jumps = BTreeMap::new();
        for (object, (payload, links)) in &live {
            if links.iter().any(|link| !live.contains_key(&link.target)) {
                return Err(InvalidPackage);
            }
            if let ObjectPayload::Credential { owner, purpose, .. } = payload {
                if !live.contains_key(owner) || !credentials.insert((owner, purpose)) {
                    return Err(InvalidPackage);
                }
            }
            match object.kind {
                ObjectKind::Profile if !profiles.insert(links[0].target) => {
                    return Err(InvalidPackage);
                }
                ObjectKind::Memory => {
                    memories.insert(*object);
                }
                ObjectKind::Connection => {
                    if let Some(jump) = links.iter().find(|link| link.relation == LinkKind::Jump) {
                        jumps.insert(*object, jump.target);
                    }
                }
                _ => {}
            }
        }
        // Each connection has at most one next hop. Completed paths are
        // discarded from the map so a shared tail is only traversed once.
        let mut path = BTreeSet::new();
        while let Some(mut source) = jumps.keys().next().copied() {
            path.clear();
            while let Some(target) = jumps.remove(&source) {
                path.insert(source);
                if path.contains(&target) {
                    return Err(InvalidPackage);
                }
                source = target;
            }
        }

        let mut orders = BTreeSet::new();
        for order in memory_order {
            let connection = ObjectRef {
                kind: ObjectKind::Connection,
                id: order.connection_id,
            };
            if !orders.insert(order.connection_id)
                || !revisions.insert(order.revision)
                || !valid_parents(order.revision, &order.parent_revisions)
                || !live.contains_key(&connection)
                || !unique(&order.entry_ids)
            {
                return Err(InvalidPackage);
            }
            for id in &order.entry_ids {
                let entry = ObjectRef {
                    kind: ObjectKind::Memory,
                    id: *id,
                };
                if !memories.remove(&entry)
                    || !live.get(&entry).is_some_and(|(_, links)| {
                        links.contains(&ObjectLink {
                            relation: LinkKind::Connection,
                            target: connection,
                        })
                    })
                {
                    return Err(InvalidPackage);
                }
            }
        }
        if !memories.is_empty() {
            return Err(InvalidPackage);
        }
        Ok(())
    }
}

impl Revision {
    pub fn validate(&self) -> Result<(), ContractError> {
        use ContractError::InvalidPackage;

        if !valid_parents(self.revision, &self.parent_revisions) {
            return Err(InvalidPackage);
        }
        let RevisionState::Live {
            payload,
            references,
        } = &self.state
        else {
            return if self.parent_revisions.is_empty() {
                Err(InvalidPackage)
            } else {
                Ok(())
            };
        };
        let mut relations = BTreeSet::new();
        if references
            .iter()
            .any(|link| !relations.insert(link.relation))
            || references
                .iter()
                .any(|link| link.target == self.object || !link.is_valid_for(self.object.kind))
        {
            return Err(InvalidPackage);
        }
        match (self.object.kind, payload) {
            (ObjectKind::ManagedKey, ObjectPayload::ManagedKey { .. }) => Ok(()),
            (ObjectKind::BehaviorSetting, ObjectPayload::BehaviorSetting { setting, .. }) => {
                let required_relation = match setting {
                    BehaviorSettingKind::ConnectionRisk
                    | BehaviorSettingKind::ConnectionAi
                    | BehaviorSettingKind::ConnectionInit => Some(LinkKind::Connection),
                    BehaviorSettingKind::PlaybookRisk => Some(LinkKind::Playbook),
                    _ => None,
                };
                if references.first().map(|link| link.relation) != required_relation
                    || references.len() > 1
                {
                    return Err(InvalidPackage);
                }
                Ok(())
            }
            (ObjectKind::Credential, ObjectPayload::Credential { purpose, owner, .. })
                if owner.kind == purpose.owner_kind()
                    && !matches!(purpose, CredentialPurpose::Su { target_account }
                        if target_account.trim().is_empty()) =>
            {
                Ok(())
            }
            (ObjectKind::Credential | ObjectKind::ManagedKey | ObjectKind::BehaviorSetting, _) => {
                Err(InvalidPackage)
            }
            (ObjectKind::Profile | ObjectKind::Memory, ObjectPayload::Record { .. })
                if references.len() == 1 =>
            {
                Ok(())
            }
            (ObjectKind::Profile | ObjectKind::Memory, _) => Err(InvalidPackage),
            (_, ObjectPayload::Record { .. }) => Ok(()),
            _ => Err(InvalidPackage),
        }
    }

    pub(super) fn material_state(&self) -> Option<MaterialState> {
        match &self.state {
            RevisionState::Live {
                payload:
                    ObjectPayload::Credential { material_state, .. }
                    | ObjectPayload::ManagedKey { material_state, .. },
                ..
            } => Some(*material_state),
            _ => None,
        }
    }
}

impl ObjectLink {
    fn is_valid_for(self, source: ObjectKind) -> bool {
        use ObjectKind as K;
        match self.relation {
            LinkKind::Group => source == K::Connection && self.target.kind == K::Group,
            LinkKind::Jump => source == K::Connection && self.target.kind == K::Connection,
            LinkKind::Proxy => source == K::Connection && self.target.kind == K::Proxy,
            LinkKind::ManagedKey => source == K::Connection && self.target.kind == K::ManagedKey,
            LinkKind::Connection => {
                matches!(source, K::Profile | K::Memory | K::BehaviorSetting)
                    && self.target.kind == K::Connection
            }
            LinkKind::Playbook => source == K::BehaviorSetting && self.target.kind == K::Playbook,
        }
    }
}

fn unique<T: Ord>(items: &[T]) -> bool {
    let mut seen = BTreeSet::new();
    items.iter().all(|item| seen.insert(item))
}

fn valid_parents<T: Ord>(id: T, parents: &[T]) -> bool {
    !parents.contains(&id) && unique(parents)
}

// These types are consumed by the envelope and storage adapters. No generic
// backup reader or client DTO should deserialize or expose them.
#[cfg_attr(
    not(test),
    expect(dead_code, reason = "WDV-05 wires the envelope reader")
)]
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct EncryptedPayload {
    pub package_kind: PackageKind,
    pub dataset: Dataset,
    pub materials: Vec<SecretMaterial>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "type",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum PackageKind {
    SyncHead {},
    Backup { backup_id: BackupId },
}

#[cfg_attr(
    not(test),
    expect(dead_code, reason = "WDV-05 wires the envelope reader")
)]
#[derive(Serialize, Deserialize, zeroize::ZeroizeOnDrop)]
#[serde(deny_unknown_fields)]
pub(crate) struct SecretMaterial {
    #[zeroize(skip)]
    pub object: ObjectRef,
    pub value: String,
}

impl EncryptedPayload {
    #[cfg_attr(
        not(test),
        expect(dead_code, reason = "WDV-05 wires the envelope reader")
    )]
    pub(crate) fn validate(&self) -> Result<(), ContractError> {
        self.dataset.validate()?;
        let expected: BTreeSet<_> = self
            .dataset
            .objects
            .iter()
            .filter_map(|revision| {
                (revision.material_state() == Some(MaterialState::Present))
                    .then_some(revision.object)
            })
            .collect();
        let mut supplied = BTreeSet::new();
        for material in &self.materials {
            if material.value.is_empty() || !supplied.insert(material.object) {
                return Err(ContractError::InvalidPackage);
            }
        }
        if supplied != expected {
            return Err(ContractError::InvalidPackage);
        }
        Ok(())
    }
}

/// An opaque, snapshot-scoped registry key. It carries neither bytes nor paths
/// and intentionally has no Debug or Serde implementation.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SecretHandle(Uuid);

impl SecretHandle {
    pub fn new() -> Self {
        Self(Uuid::new_v4())
    }
}

impl Default for SecretHandle {
    fn default() -> Self {
        Self::new()
    }
}

pub enum LocalMaterial {
    Available(SecretHandle),
    Cleared,
    Missing,
    LocalOnly,
    Locked,
    Unreadable,
}

/// Consistent capture for a single configuration space. Never serialized.
pub struct LocalView {
    pub config_space_id: ConfigSpaceId,
    pub local_generation: u64,
    pub credential_generation: u64,
    pub objects: Vec<Revision>,
    pub memory_order: Vec<MemoryOrder>,
    pub materials: BTreeMap<ObjectRef, LocalMaterial>,
}

impl LocalView {
    /// A local snapshot has no published commit yet. Validate its graph
    /// without inventing one. A locked or unreadable slot is a temporary
    /// observation, never evidence that the user cleared a credential.
    pub fn validate(&self) -> Result<(), ContractError> {
        Self::validate_parts(&self.objects, &self.memory_order, &self.materials)
    }

    pub(super) fn validate_parts(
        rows: &[Revision],
        order: &[MemoryOrder],
        materials: &BTreeMap<ObjectRef, LocalMaterial>,
    ) -> Result<(), ContractError> {
        Dataset::validate_graph(rows, order)?;
        let mut slots = 0;
        let mut handles = BTreeSet::new();
        for row in rows {
            let Some(state) = row.material_state() else {
                continue;
            };
            slots += 1;
            let Some(material) = materials.get(&row.object) else {
                return Err(ContractError::InvalidPackage);
            };
            let consistent = match material {
                LocalMaterial::Available(handle) => {
                    state == MaterialState::Present && handles.insert(*handle)
                }
                LocalMaterial::Cleared => state == MaterialState::Cleared,
                LocalMaterial::Missing => state == MaterialState::Missing,
                LocalMaterial::LocalOnly => state == MaterialState::LocalOnly,
                LocalMaterial::Locked | LocalMaterial::Unreadable => {
                    matches!(state, MaterialState::Present | MaterialState::Missing)
                }
            };
            if !consistent {
                return Err(ContractError::InvalidPackage);
            }
        }
        if materials.len() != slots {
            return Err(ContractError::InvalidPackage);
        }
        Ok(())
    }
}

// Service capabilities and client DTOs. These carry references, aggregate
// counts and enumerated reasons. They never embed a Revision or LocalView.

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Capabilities {
    pub webdav_dataset_v2: bool,
    pub conditional_writes: ConditionalWrites,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConditionalWrites {
    Unverified,
    Supported,
    Unsupported,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExpectedTarget {
    /// The selected local or registered service identifier.
    pub service_id: String,
    pub service_instance_id: ServiceInstanceId,
    pub url: String,
    pub username: String,
    pub remote_path: String,
    pub enabled: bool,
}

impl ExpectedTarget {
    pub fn validate(&self) -> Result<(), ContractError> {
        let url = reqwest::Url::parse(&self.url).map_err(|_| ContractError::InvalidRequest)?;
        let parts: Vec<_> = self.remote_path.split('/').collect();
        if self.service_id.trim().is_empty()
            || !matches!(url.scheme(), "http" | "https")
            || url.host().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || url.as_str() != self.url
            || !url.path().ends_with('/')
            || !parts.ends_with(&[HEAD_FILENAME])
            || parts.len() < 3
            || parts[parts.len() - 3] != "dataset-v2"
            || parts.iter().any(|part| {
                part.is_empty()
                    || matches!(*part, "." | "..")
                    || !part
                        .bytes()
                        .all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte))
            })
        {
            return Err(ContractError::InvalidRequest);
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Scope(pub Vec<ObjectKind>);

impl Scope {
    pub fn validate(&self) -> Result<(), ContractError> {
        if self.0.is_empty() || !unique(&self.0) {
            return Err(ContractError::InvalidRequest);
        }
        Ok(())
    }

    fn same_kinds(&self, other: &Self) -> bool {
        self.0.iter().collect::<BTreeSet<_>>() == other.0.iter().collect()
    }
}

impl Default for Scope {
    fn default() -> Self {
        use ObjectKind::*;
        Self(vec![
            Connection, Group, Proxy, ManagedKey, Credential, Profile, Memory, Snippet, Playbook,
            Preference,
        ])
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Operation {
    Join,
    Sync,
    ReceiveOnly,
    UploadOnly,
    CreateBackup,
    RestoreMerge,
    RestoreReplaceScope,
    ReplaceRemote,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PlanRequest {
    pub operation: Operation,
    pub expected_target: ExpectedTarget,
    pub dataset_id: Option<DatasetId>,
    pub scope: Scope,
    pub download_id: Option<DownloadId>,
}

impl PlanRequest {
    pub fn validate(&self) -> Result<(), ContractError> {
        self.expected_target.validate()?;
        self.scope.validate()?;
        if self.download_id.is_some()
            != matches!(
                self.operation,
                Operation::RestoreMerge | Operation::RestoreReplaceScope
            )
        {
            return Err(ContractError::InvalidRequest);
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Plan {
    pub plan_id: PlanId,
    pub operation: Operation,
    pub expected_target: ExpectedTarget,
    pub dataset_id: DatasetId,
    pub scope: Scope,
    pub created_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
    pub changes: ChangeCounts,
    pub conflicts: Vec<Conflict>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ChangeCounts {
    pub received: u64,
    pub published: u64,
    pub merged: u64,
    pub unchanged: u64,
    pub conflicts: u64,
    pub needs_credentials: u64,
    pub needs_confirmation: u64,
    pub deletions: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Conflict {
    pub conflict_id: ConflictId,
    pub object: ObjectRef,
    pub label: String,
    pub reason: ConflictReason,
    pub decisions: Vec<DecisionChoice>,
    pub dependencies: Vec<ObjectRef>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConflictReason {
    AssociationRequired,
    IdentityChanged,
    ConcurrentEdit,
    CredentialChanged,
    DeleteVersusEdit,
    ReferencedObject,
    NameCollision,
    BehaviorApproval,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum DecisionChoice {
    KeepLocal {},
    UseRemote {},
    KeepBoth {},
    Associate { target: ObjectRef },
    Defer {},
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Decision {
    pub conflict_id: ConflictId,
    pub choice: DecisionChoice,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ApplyRequest {
    pub plan_id: PlanId,
    pub operation_id: OperationId,
    pub confirmed_scope: Scope,
    pub decisions: Vec<Decision>,
}

impl ApplyRequest {
    pub fn validate(&self) -> Result<(), ContractError> {
        self.confirmed_scope.validate()?;
        let mut seen = BTreeSet::new();
        if self
            .decisions
            .iter()
            .any(|decision| !seen.insert(decision.conflict_id))
        {
            return Err(ContractError::InvalidRequest);
        }
        Ok(())
    }

    /// Check a retry against the durable original request before looking up the
    /// plan or touching the network. JSON order is immaterial.
    pub fn validate_retry(&self, original: &Self) -> Result<(), ContractError> {
        self.validate()?;
        original.validate()?;
        let ordered_decisions = |request: &Self| {
            request
                .decisions
                .iter()
                .map(|decision| (decision.conflict_id, decision.choice))
                .collect::<BTreeMap<_, _>>()
        };
        if self.operation_id != original.operation_id
            || self.plan_id != original.plan_id
            || !self.confirmed_scope.same_kinds(&original.confirmed_scope)
            || ordered_decisions(self) != ordered_decisions(original)
        {
            return Err(ContractError::OperationIdReused);
        }
        Ok(())
    }
}

impl Plan {
    pub fn validate(&self) -> Result<(), ContractError> {
        self.expected_target.validate()?;
        self.scope.validate()?;
        let ttl = self.expires_at - self.created_at;
        let mut conflicts = BTreeSet::new();
        if ttl <= TimeDelta::zero()
            || ttl > PLAN_TTL
            || self.changes.conflicts != self.conflicts.len() as u64
            || self.conflicts.iter().any(|conflict| {
                !conflicts.insert(conflict.conflict_id)
                    || !self.scope.0.contains(&conflict.object.kind)
                    || conflict.decisions.is_empty()
                    || conflict.decisions.iter().any(|choice| {
                        matches!(choice, DecisionChoice::Associate { target }
                            if target.kind != conflict.object.kind)
                    })
                    || conflict.object.kind == ObjectKind::Credential
                        && conflict.decisions.contains(&DecisionChoice::KeepBoth {})
                    || !unique(&conflict.decisions)
                    || !unique(&conflict.dependencies)
            })
        {
            return Err(ContractError::InvalidRequest);
        }
        Ok(())
    }

    pub fn validate_apply(
        &self,
        request: &ApplyRequest,
        now: DateTime<Utc>,
    ) -> Result<(), ContractError> {
        self.validate()?;
        request.validate()?;
        if now >= self.expires_at {
            return Err(ContractError::PlanExpired);
        }
        if request.plan_id != self.plan_id || now < self.created_at {
            return Err(ContractError::PlanStale);
        }
        if !request.confirmed_scope.same_kinds(&self.scope) {
            return Err(ContractError::InvalidRequest);
        }
        let conflicts: BTreeMap<_, _> = self
            .conflicts
            .iter()
            .map(|conflict| (conflict.conflict_id, &conflict.decisions))
            .collect();
        if request.decisions.iter().any(|decision| {
            !conflicts
                .get(&decision.conflict_id)
                .is_some_and(|choices| choices.contains(&decision.choice))
        }) {
            return Err(ContractError::InvalidRequest);
        }
        Ok(())
    }
}

/// The durable server-side preconditions, including the operation-specific
/// fingerprint of the planned action. The fingerprint excludes plaintext and
/// cross-store password digests.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PlanBinding {
    pub expected_target: ExpectedTarget,
    pub config_space_id: ConfigSpaceId,
    pub local_generation: u64,
    pub credential_generation: u64,
    pub baseline_generation: u64,
    pub remote_head: RemoteHead,
    pub plan_fingerprint: [u8; 32],
}

impl PlanBinding {
    pub fn validate_current(&self, current: &Self) -> Result<(), ContractError> {
        if self.expected_target != current.expected_target
            || self.config_space_id != current.config_space_id
        {
            return Err(ContractError::TargetChanged);
        }
        match (&self.remote_head, &current.remote_head) {
            (
                RemoteHead::Present { dataset_id, .. },
                RemoteHead::Present {
                    dataset_id: current,
                    ..
                },
            ) if dataset_id != current => return Err(ContractError::TargetChanged),
            (RemoteHead::Present { .. }, RemoteHead::NewTarget) => {
                return Err(ContractError::RemoteMissing)
            }
            (planned, observed) if planned != observed => return Err(ContractError::RemoteChanged),
            _ => {}
        }
        if self != current {
            return Err(ContractError::PlanStale);
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RemoteHead {
    /// The explicitly confirmed, previously unbound path.
    NewTarget,
    Present {
        dataset_id: DatasetId,
        commit_id: CommitId,
        strong_etag: Option<StrongEtag>,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StrongEtag(String);

impl StrongEtag {
    pub fn parse(value: &str) -> Result<Self, ContractError> {
        let Some(tag) = value
            .strip_prefix('"')
            .and_then(|tag| tag.strip_suffix('"'))
        else {
            return Err(ContractError::ConditionalWriteUnsupported);
        };
        if !tag
            .bytes()
            .all(|byte| byte == b'!' || (b'#'..=b'~').contains(&byte) || byte >= 0x80)
        {
            return Err(ContractError::ConditionalWriteUnsupported);
        }
        Ok(Self(value.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CommitReceipt {
    pub operation_id: OperationId,
    pub plan_id: PlanId,
    pub status: OperationStatus,
    pub sync_effect: SyncEffect,
    pub remote: RemoteProgress,
    pub local: LocalProgress,
    pub remaining: PendingCounts,
    pub error: Option<ContractError>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PendingCounts {
    pub conflicts: u64,
    pub needs_credentials: u64,
    pub needs_confirmation: u64,
}

impl PendingCounts {
    fn is_empty(self) -> bool {
        self == Self::default()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OperationStatus {
    InProgress,
    Completed,
    Partial,
    Blocked,
    Failed,
    Cancelled,
    OutcomeUnknown,
    RecoveryRequired,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyncEffect {
    Unchanged,
    Received,
    Uploaded,
    Merged,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case", deny_unknown_fields)]
pub enum RemoteProgress {
    NotRequired {},
    Pending {},
    NotCommitted {},
    VerifiedHead {
        commit_id: CommitId,
    },
    VerifiedBackup {
        backup_id: BackupId,
        commit_id: CommitId,
    },
    OutcomeUnknown {
        candidate_commit_id: CommitId,
        candidate_backup_id: Option<BackupId>,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LocalProgress {
    NotRequired,
    Pending,
    Applied,
    RecoveryRequired,
}

impl CommitReceipt {
    pub fn validate(&self) -> Result<(), ContractError> {
        let unknown = matches!(self.remote, RemoteProgress::OutcomeUnknown { .. });
        let recovering = self.local == LocalProgress::RecoveryRequired;
        let successful = matches!(
            self.status,
            OperationStatus::Completed | OperationStatus::Partial
        );
        let remote_written = matches!(
            self.remote,
            RemoteProgress::VerifiedHead { .. } | RemoteProgress::VerifiedBackup { .. }
        );
        let local_applied = self.local == LocalProgress::Applied;
        let effect_proven = match self.sync_effect {
            SyncEffect::Unchanged => !remote_written && !local_applied,
            SyncEffect::Uploaded => remote_written && !local_applied,
            SyncEffect::Received => !remote_written && local_applied,
            SyncEffect::Merged => remote_written && local_applied,
        };
        if unknown != (self.status == OperationStatus::OutcomeUnknown)
            || unknown != (self.error == Some(ContractError::OutcomeUnknown))
            || unknown && local_applied
            || recovering != (self.status == OperationStatus::RecoveryRequired)
            || recovering != (self.error == Some(ContractError::LocalRecoveryRequired))
            || successful
                && (self.error.is_some()
                    || matches!(
                        self.remote,
                        RemoteProgress::Pending {} | RemoteProgress::NotCommitted {}
                    )
                    || self.local == LocalProgress::Pending)
            || self.status == OperationStatus::Completed && !self.remaining.is_empty()
            || self.status == OperationStatus::Partial && self.remaining.is_empty()
            || !effect_proven
        {
            return Err(ContractError::InvalidRequest);
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyncHealth {
    InSync,
    LocalAhead,
    RemoteAhead,
    Partial,
    Conflict,
    NeedsCredentials,
    Locked,
    TargetChanged,
    OutcomeUnknown,
    Unsupported,
    RecoveryRequired,
    Unconfigured,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Status {
    pub state: SyncHealth,
    pub expected_target: Option<ExpectedTarget>,
    pub dataset_id: Option<DatasetId>,
    pub verified_commit_id: Option<CommitId>,
    pub sync_effect: Option<SyncEffect>,
    pub remaining: PendingCounts,
    pub error: Option<ContractError>,
}

impl Status {
    pub fn validate(&self) -> Result<(), ContractError> {
        if let Some(target) = &self.expected_target {
            target.validate()?;
        }
        if self.verified_commit_id.is_some() && self.dataset_id.is_none()
            || self.state == SyncHealth::Partial && self.remaining.is_empty()
            || self.state == SyncHealth::Conflict && self.remaining.conflicts == 0
            || self.state == SyncHealth::InSync
                && (self.expected_target.is_none()
                    || self.verified_commit_id.is_none()
                    || !self.remaining.is_empty()
                    || self.error.is_some())
            || (self.state == SyncHealth::OutcomeUnknown)
                != (self.error == Some(ContractError::OutcomeUnknown))
            || (self.state == SyncHealth::RecoveryRequired)
                != (self.error == Some(ContractError::LocalRecoveryRequired))
        {
            return Err(ContractError::InvalidRequest);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const EMPTY: &str = include_str!("../../tests/fixtures/webdav_v2/contract/empty-machine.json");
    const EXISTING: &str =
        include_str!("../../tests/fixtures/webdav_v2/contract/existing-store.json");
    const PARTIAL: &str =
        include_str!("../../tests/fixtures/webdav_v2/contract/partial-conflict.json");
    const UNKNOWN: &str =
        include_str!("../../tests/fixtures/webdav_v2/contract/unknown-outcome.json");

    #[derive(Serialize, Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Fixture {
        local: Vec<Revision>,
        remote: Dataset,
        request: PlanRequest,
        plan: Plan,
        apply: ApplyRequest,
        receipt: CommitReceipt,
        status: Status,
    }

    fn fixture(json: &str) -> Fixture {
        serde_json::from_str(json).unwrap()
    }

    #[test]
    fn the_four_contract_vectors_round_trip_and_validate() {
        for source in [EMPTY, EXISTING, PARTIAL, UNKNOWN] {
            let case = fixture(source);
            case.remote.validate().unwrap();
            for revision in &case.local {
                revision.validate().unwrap();
            }
            case.request.validate().unwrap();
            case.plan
                .validate_apply(&case.apply, case.plan.created_at)
                .unwrap();
            case.receipt.validate().unwrap();
            case.status.validate().unwrap();
            assert_eq!(case.plan.dataset_id, case.remote.dataset_id);
            assert_eq!(case.plan.expected_target, case.request.expected_target);
            assert_eq!(case.plan.operation, case.request.operation);
            assert_eq!(case.receipt.plan_id, case.plan.plan_id);
            assert_eq!(case.receipt.operation_id, case.apply.operation_id);
            assert_eq!(case.receipt.sync_effect, case.status.sync_effect.unwrap());
            assert_eq!(case.receipt.remaining, case.status.remaining);
            // Include package metadata plus every client boundary in the wire check.
            let original: serde_json::Value = serde_json::from_str(source).unwrap();
            assert_eq!(serde_json::to_value(case).unwrap(), original);
        }
    }

    #[test]
    fn fixtures_pin_receive_merge_partial_and_uncertain_as_different_results() {
        let empty = fixture(EMPTY);
        assert!(empty.local.is_empty());
        assert_eq!(empty.plan.changes.received, 1);
        assert_eq!(empty.receipt.remote, RemoteProgress::NotRequired {});
        assert_eq!(empty.receipt.sync_effect, SyncEffect::Received);

        let existing = fixture(EXISTING);
        assert_ne!(existing.local[0].object, existing.remote.objects[0].object);
        assert_eq!(existing.plan.changes.received, 1);
        assert_eq!(existing.plan.changes.published, 1);
        assert_eq!(existing.plan.changes.deletions, 0);
        assert_eq!(existing.receipt.sync_effect, SyncEffect::Merged);

        let partial = fixture(PARTIAL);
        assert_ne!(
            partial.local[2].revision,
            partial.remote.objects[2].revision
        );
        assert_eq!(
            partial.local[2].parent_revisions,
            partial.remote.objects[2].parent_revisions
        );
        assert_eq!(partial.plan.changes.received, 1);
        assert_eq!(partial.receipt.status, OperationStatus::Partial);
        assert_eq!(partial.receipt.remaining.conflicts, 1);

        let unknown = fixture(UNKNOWN);
        let RemoteProgress::OutcomeUnknown {
            candidate_commit_id,
            ..
        } = unknown.receipt.remote
        else {
            panic!("expected an uncertain remote commit");
        };
        assert_eq!(unknown.receipt.local, LocalProgress::Pending);
        assert_eq!(unknown.receipt.status, OperationStatus::OutcomeUnknown);
        assert_ne!(Some(candidate_commit_id), unknown.status.verified_commit_id);
    }

    #[test]
    fn unsupported_formats_unknown_fields_and_nil_ids_are_rejected() {
        let mut dataset = fixture(EMPTY).remote;
        dataset.required_features.push("future-required".into());
        assert_eq!(dataset.validate(), Err(ContractError::UnsupportedFeature));
        dataset.schema_version = 3;
        assert_eq!(dataset.validate(), Err(ContractError::UnsupportedSchema));

        let mut raw = serde_json::to_value(fixture(EMPTY).remote).unwrap();
        raw["objects"][0]["state"]["futureRequired"] = true.into();
        assert!(serde_json::from_value::<Dataset>(raw).is_err());
        let nil = serde_json::Value::String(Uuid::nil().to_string());
        assert!(serde_json::from_value::<ObjectId>(nil).is_err());

        let mut raw_request = serde_json::to_value(fixture(EMPTY).request).unwrap();
        raw_request["expected_target"]["password"] = "unrecognized".into();
        assert!(serde_json::from_value::<PlanRequest>(raw_request).is_err());
        let mut raw_apply = serde_json::to_value(fixture(PARTIAL).apply).unwrap();
        raw_apply["decisions"][0]["choice"]["value"] = "unrecognized".into();
        assert!(serde_json::from_value::<ApplyRequest>(raw_apply).is_err());
    }

    #[test]
    fn invalid_graphs_do_not_produce_a_valid_dataset() {
        let mut dataset = fixture(PARTIAL).remote;
        dataset.memory_order.clear();
        assert_eq!(dataset.validate(), Err(ContractError::InvalidPackage));

        let mut dataset = fixture(PARTIAL).remote;
        let revision = &mut dataset.objects[0];
        revision.parent_revisions.push(revision.revision);
        assert_eq!(dataset.validate(), Err(ContractError::InvalidPackage));

        let mut dataset = fixture(PARTIAL).remote;
        for (source, target) in [(0, 1), (1, 0)] {
            let target = dataset.objects[target].object;
            let RevisionState::Live { references, .. } = &mut dataset.objects[source].state else {
                panic!("expected a live connection");
            };
            references.push(ObjectLink {
                relation: LinkKind::Jump,
                target,
            });
        }
        assert_eq!(dataset.validate(), Err(ContractError::InvalidPackage));
    }

    #[test]
    fn local_capture_requires_one_consistent_slot_per_material() {
        let remote = fixture(PARTIAL).remote;
        let credential = remote.objects[2].object;
        let mut local = LocalView {
            config_space_id: ConfigSpaceId::new(),
            local_generation: 1,
            credential_generation: 1,
            objects: remote.objects,
            memory_order: remote.memory_order,
            materials: BTreeMap::new(),
        };
        let invalid = Err(ContractError::InvalidPackage);
        assert_eq!(local.validate(), invalid);
        local.materials.insert(credential, LocalMaterial::Locked);
        local.validate().unwrap();
        local.materials.insert(credential, LocalMaterial::Cleared);
        assert_eq!(local.validate(), invalid);

        let handle = SecretHandle::new();
        local
            .materials
            .insert(credential, LocalMaterial::Available(handle));
        local.validate().unwrap();
        let mut other = local.objects[2].clone();
        other.object.id = ObjectId::new();
        other.revision = RevisionId::new();
        let RevisionState::Live {
            payload: ObjectPayload::Credential { owner, .. },
            ..
        } = &mut other.state
        else {
            panic!("expected credential")
        };
        *owner = local
            .objects
            .iter()
            .map(|r| r.object)
            .find(|r| r.kind == ObjectKind::Connection && r != owner)
            .unwrap();
        let key = other.object;
        local
            .materials
            .insert(key, LocalMaterial::Available(handle));
        local.objects.push(other);
        assert_eq!(local.validate(), invalid);
        local
            .materials
            .insert(key, LocalMaterial::Available(SecretHandle::new()));
        local.validate().unwrap();
        local.objects.pop();
        assert_eq!(local.validate(), invalid);
    }

    #[test]
    fn package_material_is_bound_to_a_live_present_object() {
        let case = fixture(PARTIAL);
        let credential = case.remote.objects[2].object;
        let mut payload = EncryptedPayload {
            package_kind: PackageKind::SyncHead {},
            dataset: case.remote,
            materials: Vec::new(),
        };
        assert_eq!(payload.validate(), Err(ContractError::InvalidPackage));
        payload.materials.push(SecretMaterial {
            object: credential,
            value: format!("synthetic-{}", Uuid::new_v4()),
        });
        payload.validate().unwrap();
        let value = &payload.materials[0].value;
        for dto in [
            serde_json::to_string(&case.plan).unwrap(),
            serde_json::to_string(&case.receipt).unwrap(),
            serde_json::to_string(&case.status).unwrap(),
        ] {
            assert!(!dto.contains(value));
        }
        payload.materials[0].object = payload.dataset.objects[0].object;
        assert_eq!(payload.validate(), Err(ContractError::InvalidPackage));
    }

    #[test]
    fn select_only_displayed_decisions_and_check_the_original_receipt_first() {
        let case = fixture(PARTIAL);
        assert_eq!(
            case.plan.validate_apply(&case.apply, case.plan.expires_at),
            Err(ContractError::PlanExpired)
        );

        let mut retry = case.apply.clone();
        retry.confirmed_scope.0.reverse();
        retry.validate_retry(&case.apply).unwrap();
        retry.decisions[0].choice = DecisionChoice::UseRemote {};
        assert_eq!(
            retry.validate_retry(&case.apply),
            Err(ContractError::OperationIdReused)
        );

        retry.decisions[0].choice = DecisionChoice::KeepBoth {};
        assert_eq!(
            case.plan.validate_apply(&retry, case.plan.created_at),
            Err(ContractError::InvalidRequest)
        );
        retry.decisions.push(retry.decisions[0]);
        assert_eq!(retry.validate(), Err(ContractError::InvalidRequest));
    }

    #[test]
    fn plan_binding_catches_target_local_and_remote_changes() {
        let case = fixture(UNKNOWN);
        let plan = PlanBinding {
            expected_target: case.plan.expected_target,
            config_space_id: ConfigSpaceId::new(),
            local_generation: 1,
            credential_generation: 1,
            baseline_generation: 1,
            remote_head: RemoteHead::Present {
                dataset_id: case.remote.dataset_id,
                commit_id: case.remote.commit.commit_id,
                strong_etag: Some(StrongEtag::parse("\"revision-1\"").unwrap()),
            },
            plan_fingerprint: [1; 32],
        };
        let mut changed = plan.clone();
        plan.validate_current(&changed).unwrap();
        changed.credential_generation = 2;
        assert_eq!(
            plan.validate_current(&changed),
            Err(ContractError::PlanStale)
        );
        changed.remote_head = RemoteHead::NewTarget;
        assert_eq!(
            plan.validate_current(&changed),
            Err(ContractError::RemoteMissing)
        );
        changed.expected_target.service_instance_id = ServiceInstanceId::new();
        assert_eq!(
            plan.validate_current(&changed),
            Err(ContractError::TargetChanged)
        );
        assert_eq!(
            StrongEtag::parse("W/\"weak\""),
            Err(ContractError::ConditionalWriteUnsupported)
        );
    }

    #[test]
    fn collection_identity_and_resolution_choices_are_unambiguous() {
        let mut plan = fixture(PARTIAL).plan;
        let target = &mut plan.expected_target;
        target.remote_path = format!("dataset-v2/a/backups/{HEAD_FILENAME}");
        assert_eq!(target.validate(), Err(ContractError::InvalidRequest));
        target.remote_path = format!("prefix/dataset-v2/a/{HEAD_FILENAME}");
        target.validate().unwrap();

        let conflict = &mut plan.conflicts[0];
        conflict.decisions.push(DecisionChoice::Associate {
            target: ObjectRef {
                kind: ObjectKind::Proxy,
                id: ObjectId::new(),
            },
        });
        assert_eq!(plan.validate(), Err(ContractError::InvalidRequest));
    }

    #[test]
    fn pending_work_cannot_be_reported_as_synchronized() {
        let mut case = fixture(PARTIAL);
        case.status.state = SyncHealth::InSync;
        assert_eq!(case.status.validate(), Err(ContractError::InvalidRequest));
        case.status.remaining = PendingCounts::default();
        for state in [SyncHealth::Partial, SyncHealth::Conflict] {
            case.status.state = state;
            assert_eq!(case.status.validate(), Err(ContractError::InvalidRequest));
        }

        let mut case = fixture(UNKNOWN);
        case.receipt.local = LocalProgress::Applied;
        case.receipt.sync_effect = SyncEffect::Received;
        assert_eq!(case.receipt.validate(), Err(ContractError::InvalidRequest));
    }

    #[test]
    fn a_verified_head_and_unfinished_local_write_are_recoverable() {
        let mut case = fixture(UNKNOWN);
        let candidate_commit_id = match case.receipt.remote {
            RemoteProgress::OutcomeUnknown {
                candidate_commit_id,
                ..
            } => candidate_commit_id,
            _ => unreachable!(),
        };
        case.receipt.remote = RemoteProgress::VerifiedHead {
            commit_id: candidate_commit_id,
        };
        case.receipt.status = OperationStatus::RecoveryRequired;
        case.receipt.sync_effect = SyncEffect::Uploaded;
        case.receipt.local = LocalProgress::RecoveryRequired;
        case.receipt.error = Some(ContractError::LocalRecoveryRequired);
        case.receipt.validate().unwrap();

        case.receipt.status = OperationStatus::Completed;
        assert_eq!(case.receipt.validate(), Err(ContractError::InvalidRequest));
    }
}
