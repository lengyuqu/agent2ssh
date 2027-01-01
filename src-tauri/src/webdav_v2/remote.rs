//! Bound V2 objects, conditional publication and read-only resolution of a
//! particular uncertain write. Durable operation storage and local application
//! belong to the caller.

use std::time::Duration;

use reqwest::{StatusCode, Url};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::contract::{
    BackupId, Commit, CommitId, ConditionalWrites, ConfigSpaceId, ContractError, DatasetId,
    ExpectedTarget, OperationId, PackageKind, RemoteHead, RemoteProgress, StrongEtag,
    BACKUP_DIRECTORY, ENVELOPE_MAGIC, MAX_PACKAGE_BYTES,
};
use super::transport::{status_error, HttpTransport, RemoteObject, WriteCondition};

type Verify<'a> = dyn Fn(&[u8], PackageKind, Option<DatasetId>) -> Result<PackageIdentity, ContractError>
    + Sync
    + 'a;
type VerifyHeadCommit<'a> = dyn Fn(&[u8], DatasetId) -> Result<Commit, ContractError> + Sync + 'a;

pub struct Remote {
    target: ExpectedTarget,
    config_space_id: ConfigSpaceId,
    base: Url,
    head: Url,
    collection: Url,
    http: HttpTransport,
}

/// Authenticated identity returned by the envelope reader. For a backup the
/// operation ID in the package belongs to the commit being backed up.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PackageIdentity {
    pub dataset_id: DatasetId,
    pub commit_id: CommitId,
    pub operation_id: OperationId,
}

pub struct VerifiedObject {
    pub bytes: Vec<u8>,
    pub identity: PackageIdentity,
    pub strong_etag: Option<StrongEtag>,
}

impl VerifiedObject {
    pub fn head(&self) -> RemoteHead {
        RemoteHead::Present {
            dataset_id: self.identity.dataset_id,
            commit_id: self.identity.commit_id,
            strong_etag: self.strong_etag.clone(),
        }
    }
}

pub enum PublicationIntent {
    /// NewTarget must come from explicit confirmation of an unbound target.
    Head(RemoteHead),
    /// Allocate an opaque BackupId once, before sealing the backup envelope.
    Backup(BackupId),
}

/// Persist alongside the apply request and its bindings before invoking
/// publish. This is private service state, not a client receipt or authority.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PublicationRecord {
    target: ExpectedTarget,
    config_space_id: ConfigSpaceId,
    operation_id: OperationId,
    kind: PackageKind,
    prior_head: Option<RecordedHead>,
    candidate: PackageIdentity,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    candidate_generation: Option<u64>,
    ciphertext_sha256: [u8; 32],
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", tag = "status", deny_unknown_fields)]
enum RecordedHead {
    NewTarget,
    Present {
        dataset_id: DatasetId,
        commit_id: CommitId,
        strong_etag: String,
    },
}

/// Consumed by the one permitted send. A persisted record can only be queried.
pub struct PreparedPublication {
    record: PublicationRecord,
    bytes: Vec<u8>,
}

impl PreparedPublication {
    pub fn record(&self) -> &PublicationRecord {
        &self.record
    }

    pub(super) fn with_candidate_generation(mut self, generation: u64) -> Self {
        self.record.candidate_generation = Some(generation);
        self
    }
}

pub(super) struct PublicationLookup {
    pub progress: RemoteProgress,
    pub successor: bool,
}

impl Remote {
    /// Bind one authorized saved-target snapshot. Resolve login credentials
    /// from that same snapshot before calling, surfacing vault errors there.
    /// The caller also checks that this target is distinct from the V1 paths.
    pub fn bind(
        expected: &ExpectedTarget,
        saved: &ExpectedTarget,
        config_space_id: ConfigSpaceId,
        http_password: Option<&str>,
        timeout: Duration,
    ) -> Result<Self, ContractError> {
        if expected != saved {
            return Err(ContractError::TargetChanged);
        }
        saved.validate()?;
        if !saved.enabled {
            return Err(ContractError::Unsupported);
        }
        let base = Url::parse(&saved.url).map_err(|_| ContractError::InvalidRequest)?;
        let head = join(&base, &saved.remote_path)?;
        let collection = join(&head, "./")?;
        Ok(Self {
            target: saved.clone(),
            config_space_id,
            base,
            head,
            collection,
            http: HttpTransport::new(saved, http_password, timeout)?,
        })
    }

    pub async fn read_head(
        &self,
        expected_dataset: Option<DatasetId>,
        verify: &Verify<'_>,
    ) -> Result<Option<VerifiedObject>, ContractError> {
        match self.http.get(&self.head).await? {
            Some(object) => {
                let kind = PackageKind::SyncHead {};
                Ok(Some(verified(object, kind, expected_dataset, verify)?))
            }
            None if expected_dataset.is_some() => Err(ContractError::RemoteMissing),
            None => Ok(None),
        }
    }

    pub(super) async fn backup_ids(&self) -> Result<Vec<BackupId>, ContractError> {
        self.http
            .list_backups(&join(&self.collection, &format!("{BACKUP_DIRECTORY}/"))?)
            .await
    }

    pub(super) async fn backup_bytes(
        &self,
        id: BackupId,
    ) -> Result<Option<Vec<u8>>, ContractError> {
        Ok(self.http.get(&self.backup_url(id)?).await?.map(|o| o.bytes))
    }

    pub async fn read_backup(
        &self,
        backup_id: BackupId,
        expected_dataset: Option<DatasetId>,
        verify: &Verify<'_>,
    ) -> Result<VerifiedObject, ContractError> {
        let object = self
            .http
            .get(&self.backup_url(backup_id)?)
            .await?
            .ok_or(ContractError::RemoteMissing)?;
        verified(
            object,
            PackageKind::Backup { backup_id },
            expected_dataset,
            verify,
        )
    }

    /// Probe a fresh object in the same collection, without touching the head
    /// or backups. A missing collection has no proven capability yet.
    pub async fn probe(&self) -> Result<ConditionalWrites, ContractError> {
        let url = probe_url(&self.collection)?;
        let (result, cleanup) = self.probe_object(&url).await;
        if cleanup {
            self.http.remove_probe(&url).await;
        }
        result
    }

    async fn probe_object(&self, url: &Url) -> (Result<ConditionalWrites, ContractError>, bool) {
        let original = Uuid::new_v4().as_bytes().to_vec();
        let next = Uuid::new_v4().as_bytes().to_vec();
        match self
            .http
            .put(url, original.clone(), WriteCondition::Absent)
            .await
        {
            Ok(status) if status.is_success() => {}
            Ok(StatusCode::NOT_FOUND | StatusCode::CONFLICT) => {
                return (Ok(ConditionalWrites::Unverified), false);
            }
            Ok(status) => return (probe_rejection(status), false),
            Err(ContractError::OutcomeUnknown) => return (Ok(ConditionalWrites::Unverified), true),
            Err(error) => return (Err(error), false),
        }
        (self.probe_existing(url, &original, &next).await, true)
    }

    async fn probe_existing(
        &self,
        url: &Url,
        original: &[u8],
        next: &[u8],
    ) -> Result<ConditionalWrites, ContractError> {
        use ConditionalWrites::{Supported, Unsupported};
        let status = match self
            .http
            .put(url, next.to_vec(), WriteCondition::Absent)
            .await
        {
            Ok(status) => status,
            Err(error) => return probe_error(error),
        };
        if status != StatusCode::PRECONDITION_FAILED {
            return probe_rejection(status);
        }
        let Some(original_tag) = self.probe_etag(url, original).await? else {
            return Ok(Unsupported);
        };

        let status = match self
            .http
            .put(
                url,
                next.to_vec(),
                WriteCondition::Matches(original_tag.clone()),
            )
            .await
        {
            Ok(status) => status,
            Err(error) => return probe_error(error),
        };
        if !status.is_success() {
            return probe_rejection(status);
        }
        let Some(next_tag) = self.probe_etag(url, next).await? else {
            return Ok(Unsupported);
        };
        if next_tag == original_tag {
            return Ok(Unsupported);
        }

        let status = match self
            .http
            .put(
                url,
                original.to_vec(),
                WriteCondition::Matches(original_tag),
            )
            .await
        {
            Ok(status) => status,
            Err(error) => return probe_error(error),
        };
        if status != StatusCode::PRECONDITION_FAILED {
            return probe_rejection(status);
        }
        Ok(if self.probe_etag(url, next).await? == Some(next_tag) {
            Supported
        } else {
            Unsupported
        })
    }

    async fn probe_etag(
        &self,
        url: &Url,
        bytes: &[u8],
    ) -> Result<Option<StrongEtag>, ContractError> {
        Ok(self
            .http
            .get(url)
            .await?
            .filter(|object| object.bytes == bytes)
            .and_then(|object| object.strong_etag))
    }

    pub fn prepare_publication(
        &self,
        operation_id: OperationId,
        intent: PublicationIntent,
        bytes: Vec<u8>,
        verify: &Verify<'_>,
    ) -> Result<PreparedPublication, ContractError> {
        if bytes.len() > MAX_PACKAGE_BYTES {
            return Err(ContractError::PackageTooLarge);
        }
        if !bytes.starts_with(ENVELOPE_MAGIC) {
            return Err(ContractError::InvalidPackage);
        }
        let (kind, prior_head, expected_dataset) = match intent {
            PublicationIntent::Head(RemoteHead::NewTarget) => (
                PackageKind::SyncHead {},
                Some(RecordedHead::NewTarget),
                None,
            ),
            PublicationIntent::Head(RemoteHead::Present {
                dataset_id,
                commit_id,
                strong_etag,
            }) => (
                PackageKind::SyncHead {},
                Some(RecordedHead::Present {
                    dataset_id,
                    commit_id,
                    strong_etag: strong_etag
                        .ok_or(ContractError::ConditionalWriteUnsupported)?
                        .as_str()
                        .to_owned(),
                }),
                Some(dataset_id),
            ),
            PublicationIntent::Backup(backup_id) => (PackageKind::Backup { backup_id }, None, None),
        };
        let candidate = verify(&bytes, kind, expected_dataset)?;
        check_dataset(expected_dataset, candidate)?;
        if kind == (PackageKind::SyncHead {}) && candidate.operation_id != operation_id {
            return Err(ContractError::InvalidPackage);
        }
        if matches!(&prior_head, Some(RecordedHead::Present { commit_id, .. }) if *commit_id == candidate.commit_id)
        {
            return Err(ContractError::InvalidPackage);
        }
        Ok(PreparedPublication {
            record: PublicationRecord {
                target: self.target.clone(),
                config_space_id: self.config_space_id,
                operation_id,
                kind,
                prior_head,
                candidate,
                candidate_generation: None,
                ciphertext_sha256: Sha256::digest(&bytes).into(),
            },
            bytes,
        })
    }

    /// Explicit rejection is an error. Once a business PUT may have taken
    /// effect, an inconclusive read-back returns an OutcomeUnknown progress
    /// with the candidate identity. Resolve it exclusively via the record.
    pub async fn publish(
        &self,
        prepared: PreparedPublication,
        verify: &Verify<'_>,
    ) -> Result<RemoteProgress, ContractError> {
        self.publish_checked(prepared, verify, || Ok(())).await
    }

    /// The coordinator can recheck saved settings and local generations
    /// after the asynchronous preconditions, just before the business PUT.
    pub(crate) async fn publish_checked(
        &self,
        prepared: PreparedPublication,
        verify: &Verify<'_>,
        check_current: impl FnOnce() -> Result<(), ContractError> + Send,
    ) -> Result<RemoteProgress, ContractError> {
        self.publish_checked_with(prepared, verify, verify, check_current)
            .await
    }

    /// A passphrase rotation authenticates the prior head with the current
    /// credential and verifies the published bytes with the next credential.
    pub(crate) async fn publish_checked_with(
        &self,
        prepared: PreparedPublication,
        verify_current: &Verify<'_>,
        verify_candidate: &Verify<'_>,
        check_current: impl FnOnce() -> Result<(), ContractError> + Send,
    ) -> Result<RemoteProgress, ContractError> {
        let PreparedPublication { record, bytes } = prepared;
        self.check_record(&record, false)?;
        let url = self.object_url(record.kind)?;
        let condition = if let Some(prior_head) = &record.prior_head {
            let condition = self.check_head(prior_head, verify_current).await?;
            if matches!(prior_head, RecordedHead::NewTarget) {
                self.ensure_collections(&self.head).await?;
            }
            match self.probe().await? {
                ConditionalWrites::Supported => (),
                ConditionalWrites::Unsupported if self.lock_supported().await? => {
                    return self
                        .publish_locked(
                            &record,
                            prior_head,
                            bytes,
                            verify_current,
                            verify_candidate,
                            check_current,
                        )
                        .await;
                }
                _ => return Err(ContractError::ConditionalWriteUnsupported),
            }
            condition
        } else {
            if self.http.get(&url).await?.is_some() {
                return Err(ContractError::RemoteChanged);
            }
            self.ensure_collections(&url).await?;
            self.backup_condition(&url).await?
        };
        check_current()?;
        let status = match self.http.put(&url, bytes, condition).await {
            Ok(status) => status,
            Err(ContractError::OutcomeUnknown) => return Ok(record.unknown()),
            Err(error) => return Err(error),
        };
        match status {
            status if status.is_success() => {
                Ok(self.verify_published(&url, &record, verify_candidate).await)
            }
            StatusCode::PRECONDITION_FAILED | StatusCode::NOT_FOUND | StatusCode::CONFLICT => {
                if let Some(prior_head) = &record.prior_head {
                    self.check_head(prior_head, verify_current).await?;
                }
                if status == StatusCode::PRECONDITION_FAILED {
                    Err(ContractError::RemoteChanged)
                } else {
                    Err(ContractError::RemoteMissing)
                }
            }
            StatusCode::UNAUTHORIZED
            | StatusCode::FORBIDDEN
            | StatusCode::PROXY_AUTHENTICATION_REQUIRED
            | StatusCode::PAYLOAD_TOO_LARGE => Err(status_error(status)),
            StatusCode::BAD_REQUEST
            | StatusCode::METHOD_NOT_ALLOWED
            | StatusCode::NOT_IMPLEMENTED => Err(ContractError::ConditionalWriteUnsupported),
            _ => Ok(record.unknown()),
        }
    }

    // Some DAV class 2 servers ignore HTTP preconditions on PUT. Require
    // positive proof of both exclusion and token expiry on a disposable file.
    async fn lock_supported(&self) -> Result<bool, ContractError> {
        let url = probe_url(&self.collection)?;
        let (token, created) = match self.http.lock(&url).await {
            Ok(lock) => lock,
            Err(ContractError::ConditionalWriteUnsupported | ContractError::RemoteChanged) => {
                return Ok(false)
            }
            Err(error) => return Err(error),
        };
        if !created {
            // An existing resource isn't ours to overwrite or delete.
            self.http.unlock(&url, &token).await;
            return Ok(false);
        }
        let marker = Uuid::new_v4().as_bytes().to_vec();
        let probe = async {
            // A server may check token syntax yet issue two exclusive locks.
            // Test both exclusion paths independently, without If-None-Match
            // masking a server which accepts writes from an unlocked client.
            match self.http.lock(&url).await {
                Err(ContractError::RemoteChanged) => (),
                Ok((other, _)) => {
                    self.http.unlock(&url, &other).await;
                    return Ok(false);
                }
                Err(error) => return Err(error),
            }
            if !matches!(
                self.http
                    .put(&url, marker.clone(), WriteCondition::UnlockedProbe)
                    .await?,
                StatusCode::LOCKED | StatusCode::PRECONDITION_FAILED
            ) {
                return Ok(false);
            }
            if !self
                .http
                .put(&url, marker.clone(), WriteCondition::Locked(token.clone()))
                .await?
                .is_success()
            {
                return Ok(false);
            }
            Ok(self
                .http
                .get(&url)
                .await?
                .is_some_and(|o| o.bytes == marker && o.strong_etag.is_some()))
        }
        .await;
        let released = self.http.unlock(&url, &token).await;
        let expired = released
            && matches!(
                self.http
                    .put(&url, vec![0], WriteCondition::Locked(token))
                    .await,
                Ok(StatusCode::PRECONDITION_FAILED | StatusCode::LOCKED)
            );
        self.http.remove_probe(&url).await;
        probe.map(|verified| verified && expired)
    }

    async fn publish_locked(
        &self,
        record: &PublicationRecord,
        prior: &RecordedHead,
        bytes: Vec<u8>,
        verify_current: &Verify<'_>,
        verify_candidate: &Verify<'_>,
        check_current: impl FnOnce() -> Result<(), ContractError> + Send,
    ) -> Result<RemoteProgress, ContractError> {
        let (token, created) = self.http.lock(&self.head).await?;
        let result = async {
            match (prior, created) {
                (RecordedHead::NewTarget, true) => {
                    if !self
                        .http
                        .get(&self.head)
                        .await?
                        .is_some_and(|o| o.bytes.is_empty())
                    {
                        return Err(ContractError::RemoteChanged);
                    }
                }
                (RecordedHead::NewTarget, false) => return Err(ContractError::RemoteChanged),
                (_, true) => return Err(ContractError::RemoteMissing),
                (_, false) => {
                    self.check_head(prior, verify_current).await?;
                }
            }
            check_current()?;
            match self
                .http
                .put(&self.head, bytes, WriteCondition::Locked(token.clone()))
                .await
            {
                Ok(status) if status.is_success() => Ok(self
                    .verify_published(&self.head, record, verify_candidate)
                    .await),
                Ok(StatusCode::PRECONDITION_FAILED | StatusCode::LOCKED) => {
                    Err(ContractError::RemoteChanged)
                }
                Ok(StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN) => {
                    Err(ContractError::AccessDenied)
                }
                Ok(_) | Err(ContractError::OutcomeUnknown) => Ok(record.unknown()),
                Err(e) => Err(e),
            }
        }
        .await;
        if created && result.is_err() {
            self.http.remove_placeholder(&self.head, &token).await;
        }
        self.http.unlock(&self.head, &token).await;
        result
    }

    async fn backup_condition(&self, url: &Url) -> Result<WriteCondition, ContractError> {
        let probe = probe_url(url)?;
        let result = self
            .http
            .put(
                &probe,
                Uuid::new_v4().as_bytes().to_vec(),
                WriteCondition::Absent,
            )
            .await;
        if matches!(result, Ok(status) if status.is_success())
            || result == Err(ContractError::OutcomeUnknown)
        {
            self.http.remove_probe(&probe).await;
        }
        // Allow a fresh opaque backup address on servers which reject the
        // condition itself. The disposable probe receives that rejection;
        // there is only one attempt at the actual backup.
        if matches!(
            result,
            Ok(StatusCode::BAD_REQUEST | StatusCode::NOT_IMPLEMENTED)
        ) {
            if self.http.get(url).await?.is_some() {
                return Err(ContractError::RemoteChanged);
            }
            Ok(WriteCondition::FreshBackup)
        } else {
            Ok(WriteCondition::Absent)
        }
    }

    /// Recover the exact object. Rotation's own dispatch journal uses this
    /// before adopting its pending passphrase.
    pub async fn query_publication(
        &self,
        operation_id: OperationId,
        record: &PublicationRecord,
        verify: &Verify<'_>,
    ) -> Result<RemoteProgress, ContractError> {
        if operation_id != record.operation_id {
            return Err(ContractError::OperationNotFound);
        }
        self.check_record(record, true)?;
        Ok(self
            .verify_published(&self.object_url(record.kind)?, record, verify)
            .await)
    }

    /// An authenticated head naming the recorded candidate as a parent
    /// proves that commit was observed by a subsequent publication. A
    /// backup still needs exact ciphertext at its own immutable address.
    pub(super) async fn query_publication_with_successor(
        &self,
        operation_id: OperationId,
        record: &PublicationRecord,
        verify: &Verify<'_>,
        verify_head_commit: &VerifyHeadCommit<'_>,
    ) -> Result<PublicationLookup, ContractError> {
        if operation_id != record.operation_id {
            return Err(ContractError::OperationNotFound);
        }
        self.check_record(record, true)?;
        let mut lookup = PublicationLookup {
            progress: record.unknown(),
            successor: false,
        };
        if let Ok(Some(object)) = self.http.get(&self.object_url(record.kind)?).await {
            if record.matches_exact(&object.bytes, verify) {
                lookup.progress = record.verified();
            } else if record.kind == (PackageKind::SyncHead {})
                && verify_head_commit(&object.bytes, record.candidate.dataset_id)
                    .is_ok_and(|commit| record.is_parent_of(&commit))
            {
                lookup.progress = record.verified();
                lookup.successor = true;
            }
        }
        Ok(lookup)
    }

    async fn verify_published(
        &self,
        url: &Url,
        record: &PublicationRecord,
        verify: &Verify<'_>,
    ) -> RemoteProgress {
        let Ok(Some(object)) = self.http.get(url).await else {
            return record.unknown();
        };
        if record.matches_exact(&object.bytes, verify) {
            record.verified()
        } else {
            record.unknown()
        }
    }

    fn check_record(&self, record: &PublicationRecord, query: bool) -> Result<(), ContractError> {
        let mut recorded_target = record.target.clone();
        if query {
            // The saved configuration space survives a service restart.
            recorded_target.service_instance_id = self.target.service_instance_id;
        }
        if record.config_space_id != self.config_space_id || recorded_target != self.target {
            return Err(ContractError::TargetChanged);
        }
        Ok(())
    }

    async fn check_head(
        &self,
        prior: &RecordedHead,
        verify: &Verify<'_>,
    ) -> Result<WriteCondition, ContractError> {
        match prior {
            RecordedHead::NewTarget => {
                // An occupied but unauthenticated path still blocks creation.
                if self.http.get(&self.head).await?.is_some() {
                    return Err(ContractError::RemoteChanged);
                }
                Ok(WriteCondition::Absent)
            }
            RecordedHead::Present {
                dataset_id,
                commit_id,
                strong_etag,
            } => {
                let observed = self
                    .read_head(Some(*dataset_id), verify)
                    .await?
                    .ok_or(ContractError::RemoteMissing)?;
                if observed.identity.commit_id != *commit_id {
                    return Err(ContractError::RemoteChanged);
                }
                let observed_tag = observed
                    .strong_etag
                    .ok_or(ContractError::ConditionalWriteUnsupported)?;
                if observed_tag.as_str() != strong_etag {
                    return Err(ContractError::RemoteChanged);
                }
                Ok(WriteCondition::Matches(observed_tag))
            }
        }
    }

    async fn ensure_collections(&self, url: &Url) -> Result<(), ContractError> {
        let relative = url
            .path()
            .strip_prefix(self.base.path())
            .ok_or(ContractError::InvalidRequest)?;
        let (parent, _) = relative
            .rsplit_once('/')
            .ok_or(ContractError::InvalidRequest)?;
        let mut path = String::new();
        for segment in parent.split('/') {
            path.push_str(segment);
            path.push('/');
            self.http.mkcol(&join(&self.base, &path)?).await?;
        }
        Ok(())
    }

    fn object_url(&self, kind: PackageKind) -> Result<Url, ContractError> {
        match kind {
            PackageKind::SyncHead {} => Ok(self.head.clone()),
            PackageKind::Backup { backup_id } => self.backup_url(backup_id),
        }
    }

    fn backup_url(&self, backup_id: BackupId) -> Result<Url, ContractError> {
        join(
            &self.collection,
            &format!("{BACKUP_DIRECTORY}/{}.a2ssh-v2", backup_id.as_uuid()),
        )
    }
}

impl PublicationRecord {
    fn matches_exact(&self, bytes: &[u8], verify: &Verify<'_>) -> bool {
        let digest: [u8; 32] = Sha256::digest(bytes).into();
        digest == self.ciphertext_sha256
            && verify(bytes, self.kind, Some(self.candidate.dataset_id)) == Ok(self.candidate)
    }

    fn is_parent_of(&self, successor: &Commit) -> bool {
        let candidate_generation = self.candidate_generation.or_else(|| {
            // Legacy initialization records also imply generation one.
            matches!(&self.prior_head, Some(RecordedHead::NewTarget)).then_some(1)
        });
        successor.commit_id != self.candidate.commit_id
            && successor.operation_id != self.candidate.operation_id
            && !matches!(&self.prior_head, Some(RecordedHead::Present { commit_id, .. }) if *commit_id == successor.commit_id)
            && successor.parent_commit_ids.contains(&self.candidate.commit_id)
            // Existing journals also contain the exact parent ID. Newer
            // journals additionally let us check the commit generation.
            && candidate_generation.is_none_or(|generation| {
                if successor.parent_commit_ids.len() == 1 {
                    generation.checked_add(1) == Some(successor.generation)
                } else {
                    successor.generation > generation
                }
            })
    }

    fn verified(&self) -> RemoteProgress {
        let commit_id = self.candidate.commit_id;
        match self.kind {
            PackageKind::SyncHead {} => RemoteProgress::VerifiedHead { commit_id },
            PackageKind::Backup { backup_id } => RemoteProgress::VerifiedBackup {
                backup_id,
                commit_id,
            },
        }
    }

    fn unknown(&self) -> RemoteProgress {
        RemoteProgress::OutcomeUnknown {
            candidate_commit_id: self.candidate.commit_id,
            candidate_backup_id: match self.kind {
                PackageKind::SyncHead {} => None,
                PackageKind::Backup { backup_id } => Some(backup_id),
            },
        }
    }
}

fn verified(
    object: RemoteObject,
    kind: PackageKind,
    expected_dataset: Option<DatasetId>,
    verify: &Verify<'_>,
) -> Result<VerifiedObject, ContractError> {
    let identity = verify(&object.bytes, kind, expected_dataset)?;
    check_dataset(expected_dataset, identity)?;
    Ok(VerifiedObject {
        bytes: object.bytes,
        identity,
        strong_etag: object.strong_etag,
    })
}

fn check_dataset(
    expected: Option<DatasetId>,
    identity: PackageIdentity,
) -> Result<(), ContractError> {
    if expected.is_some_and(|dataset| dataset != identity.dataset_id) {
        return Err(ContractError::TargetChanged);
    }
    Ok(())
}

fn join(base: &Url, path: &str) -> Result<Url, ContractError> {
    base.join(path).map_err(|_| ContractError::InvalidRequest)
}

fn probe_url(collection_or_object: &Url) -> Result<Url, ContractError> {
    join(
        collection_or_object,
        &format!(".a2ssh-v2-probe-{}", Uuid::new_v4()),
    )
}

fn probe_rejection(status: StatusCode) -> Result<ConditionalWrites, ContractError> {
    match status {
        status if status.is_success() => Ok(ConditionalWrites::Unsupported),
        StatusCode::BAD_REQUEST
        | StatusCode::METHOD_NOT_ALLOWED
        | StatusCode::NOT_IMPLEMENTED
        | StatusCode::PRECONDITION_FAILED => Ok(ConditionalWrites::Unsupported),
        status => Err(status_error(status)),
    }
}

fn probe_error(error: ContractError) -> Result<ConditionalWrites, ContractError> {
    match error {
        ContractError::OutcomeUnknown => Ok(ConditionalWrites::Unverified),
        error => Err(error),
    }
}
