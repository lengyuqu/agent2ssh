//! Private plan and operation journal. Receipts are scoped to a selected
//! service subject. The configuration-wide mutex serializes across processes.
use std::{
    fs::{self, File, OpenOptions},
    io::ErrorKind,
    path::{Path, PathBuf},
};

use chrono::Utc;
use fs2::FileExt;
use serde::{de::DeserializeOwned, Deserialize, Serialize};

use super::{contract::*, remote::PublicationRecord};
use crate::store::{restrict_file_to_owner, write_private_bytes};

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct StoredPlan {
    pub dto: Plan,
    pub download_id: Option<DownloadId>,
    pub config_space_id: ConfigSpaceId,
    pub local_generation: u64,
    pub credential_generation: u64,
    pub baseline_generation: u64,
    pub remote: StoredHead,
    pub settings_generation: [u8; 32],
    pub fingerprint: [u8; 32],
    pub commit_id: CommitId,
    pub preview_id: OperationId,
}

impl StoredPlan {
    pub fn binding(&self) -> Result<PlanBinding, ContractError> {
        Ok(PlanBinding {
            expected_target: self.dto.expected_target.clone(),
            config_space_id: self.config_space_id,
            local_generation: self.local_generation,
            credential_generation: self.credential_generation,
            baseline_generation: self.baseline_generation,
            remote_head: self.remote.read()?,
            plan_fingerprint: self.fingerprint,
        })
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) enum StoredHead {
    New,
    Present(DatasetId, CommitId, Option<String>),
}

impl StoredHead {
    pub fn from_head(head: &RemoteHead) -> Self {
        match head {
            RemoteHead::NewTarget => Self::New,
            RemoteHead::Present {
                dataset_id,
                commit_id,
                strong_etag,
            } => Self::Present(
                *dataset_id,
                *commit_id,
                strong_etag.as_ref().map(|tag| tag.as_str().to_owned()),
            ),
        }
    }

    pub(crate) fn read(&self) -> Result<RemoteHead, ContractError> {
        match self {
            Self::New => Ok(RemoteHead::NewTarget),
            Self::Present(dataset_id, commit_id, tag) => Ok(RemoteHead::Present {
                dataset_id: *dataset_id,
                commit_id: *commit_id,
                strong_etag: tag.as_deref().map(StrongEtag::parse).transpose()?,
            }),
        }
    }

    pub fn commit_id(&self) -> Option<CommitId> {
        match self {
            Self::New => None,
            Self::Present(_, id, _) => Some(*id),
        }
    }
}

#[derive(Serialize, Deserialize)]
pub(super) struct StoredOperation {
    pub request: ApplyRequest,
    pub plan: StoredPlan,
    pub publication: Option<PublicationRecord>,
    pub candidate: Option<(CommitId, Option<BackupId>)>,
    pub send_started: bool,
    pub archive_only: bool,
    pub verified_archive: Option<(CommitId, BackupId)>,
    pub local_needed: bool,
    pub local_business_changes: bool,
    pub observed_head_digest: Option<[u8; 32]>,
    pub receipt: CommitReceipt,
}

impl StoredOperation {
    pub fn pending_publication(&self) -> Result<RemoteProgress, ContractError> {
        let (candidate_commit_id, candidate_backup_id) =
            self.candidate.ok_or(ContractError::LocalRecoveryRequired)?;
        Ok(RemoteProgress::OutcomeUnknown {
            candidate_commit_id,
            candidate_backup_id,
        })
    }
}

pub(crate) struct OperationStore {
    root: PathBuf,
    namespace: String,
}

impl OperationStore {
    pub fn new(root: PathBuf, namespace: String) -> Self {
        Self { root, namespace }
    }

    pub async fn lock_root(root: PathBuf) -> Result<File, ContractError> {
        tokio::task::spawn_blocking(move || {
            fs::create_dir_all(&root).map_err(storage)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).map_err(storage)?;
            }
            #[cfg(windows)]
            restrict_file_to_owner(&root).map_err(storage)?;
            let path = root.join(".lock");
            let file = OpenOptions::new()
                .create(true)
                .truncate(false)
                .read(true)
                .write(true)
                .open(&path)
                .map_err(storage)?;
            restrict_file_to_owner(&path).map_err(storage)?;
            FileExt::lock_exclusive(&file).map_err(storage)?;
            Ok(file)
        })
        .await
        .map_err(storage)?
    }

    pub async fn lock(&self) -> Result<File, ContractError> {
        Self::lock_root(self.root.clone()).await
    }

    fn plan_path(&self, id: PlanId) -> PathBuf {
        self.root
            .join(&self.namespace)
            .join("plans")
            .join(format!("{}.json", id.as_uuid()))
    }

    fn operation_dir(&self) -> PathBuf {
        self.root.join(&self.namespace).join("operations")
    }

    fn operation_path(&self, id: OperationId, extension: &str) -> PathBuf {
        self.operation_dir()
            .join(format!("{}.{extension}", id.as_uuid()))
    }

    pub(super) fn plan(&self, id: PlanId) -> Result<StoredPlan, ContractError> {
        read_json(&self.plan_path(id))?.ok_or(ContractError::PlanStale)
    }

    /// Called under the coordinator lock after preview validation. New
    /// operation IDs cannot re-admit a consumed plan, even when creating
    /// a backup left the shared head and business files unchanged.
    pub(super) fn consume_plan(&self, id: PlanId) -> Result<(), ContractError> {
        fs::remove_file(self.plan_path(id)).map_err(storage)
    }

    pub(super) fn save_plan(&self, plan: &StoredPlan) -> Result<(), ContractError> {
        let path = self.plan_path(plan.dto.plan_id);
        let directory = path.parent().ok_or(ContractError::LocalRecoveryRequired)?;
        if let Ok(entries) = fs::read_dir(directory) {
            for entry in entries.flatten() {
                if entry.path().extension().is_some_and(|ext| ext == "json")
                    && read_json::<StoredPlan>(&entry.path())?
                        .is_some_and(|old| old.dto.expires_at + PLAN_TTL < Utc::now())
                {
                    fs::remove_file(entry.path()).map_err(storage)?;
                }
            }
        }
        write_json(&path, plan)
    }

    pub(super) fn operation(
        &self,
        id: OperationId,
    ) -> Result<Option<StoredOperation>, ContractError> {
        let operation = read_json::<StoredOperation>(&self.operation_path(id, "json"))?;
        if operation
            .as_ref()
            .is_some_and(|row| row.request.operation_id != id || row.receipt.validate().is_err())
        {
            return Err(ContractError::LocalRecoveryRequired);
        }
        Ok(operation)
    }

    pub(super) fn save_operation(&self, record: &StoredOperation) -> Result<(), ContractError> {
        record.receipt.validate()?;
        write_json(
            &self.operation_path(record.request.operation_id, "json"),
            record,
        )
    }

    pub(super) fn operations(&self) -> Result<Vec<StoredOperation>, ContractError> {
        let directory = match fs::read_dir(self.operation_dir()) {
            Ok(directory) => directory,
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
            Err(error) => return Err(storage(error)),
        };
        let mut records = Vec::new();
        for entry in directory {
            let path = entry.map_err(storage)?.path();
            if path.extension().is_some_and(|ext| ext == "json") {
                if let Some(record) = read_json::<StoredOperation>(&path)? {
                    records.push(record);
                }
            }
        }
        Ok(records)
    }

    pub fn save_remote_snapshot(&self, id: OperationId, bytes: &[u8]) -> Result<(), ContractError> {
        write_private_bytes(&self.operation_path(id, "a2ssh-v2"), bytes).map_err(storage)
    }

    pub fn remote_snapshot(&self, id: OperationId) -> Result<Vec<u8>, ContractError> {
        fs::read(self.operation_path(id, "a2ssh-v2")).map_err(storage)
    }

    pub fn remove_remote_snapshot(&self, id: OperationId) {
        let _ = fs::remove_file(self.operation_path(id, "a2ssh-v2"));
    }
}

fn read_json<T: DeserializeOwned>(path: &Path) -> Result<Option<T>, ContractError> {
    match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes).map(Some).map_err(storage),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(storage(error)),
    }
}

fn write_json<T: Serialize>(path: &Path, data: &T) -> Result<(), ContractError> {
    let bytes = serde_json::to_vec(data).map_err(storage)?;
    write_private_bytes(path, &bytes).map_err(storage)
}

fn storage(_: impl std::fmt::Display) -> ContractError {
    ContractError::LocalRecoveryRequired
}
