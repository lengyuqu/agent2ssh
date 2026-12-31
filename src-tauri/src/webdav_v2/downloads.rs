//! Downloading verifies an object, records a scoped encrypted copy and does
//! not change the current dataset binding or any business file.
use super::{
    contract::*,
    coordinator::LocalDataset,
    envelope,
    local::{target_key, LocalStore},
    migration::{self, LegacyInput, LegacyOptions, LegacySource},
    remote::Remote,
    settings::PreferenceSupport,
    transaction,
};
use crate::{desktop_webdav, secrets::PortableSecretStore, store, store_commit};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
    time::Duration,
};
use ContractError as Error;
type Result<T> = std::result::Result<T, Error>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DownloadRequest {
    pub expected_target: ExpectedTarget,
    pub backup_id: Option<BackupId>,
    pub legacy_download_id: Option<String>,
    #[serde(default)]
    pub accounts: BTreeMap<String, String>,
    #[serde(default)]
    pub use_paired_source: bool,
}
#[derive(Serialize)]
pub struct DownloadResult {
    pub download_id: DownloadId,
    pub dataset_id: DatasetId,
    pub objects: usize,
    pub needs_credentials: usize,
}

fn location(
    root: &Path,
    subject: &str,
    target: &ExpectedTarget,
    id: DownloadId,
) -> Result<PathBuf> {
    if subject.is_empty() {
        return Err(Error::AccessDenied);
    }
    let name = store_commit::sha256_bytes(
        &serde_json::to_vec(&(target_key(target)?, subject, id))
            .map_err(|_| Error::InvalidRequest)?,
    );
    Ok(root.join("webdav-v2/downloads").join(format!("{name}.bin")))
}

pub(super) fn open(
    root: &Path,
    subject: &str,
    target: &ExpectedTarget,
    id: DownloadId,
) -> Result<EncryptedPayload> {
    let secrets = desktop_webdav::dataset_target_secrets(target)?;
    let bytes =
        fs::read(location(root, subject, target, id)?).map_err(|_| Error::OperationNotFound)?;
    envelope::decrypt_payload(
        secrets.sync_password.as_bytes(),
        &bytes,
        PackageKind::Backup {
            backup_id: BackupId::try_from(id.as_uuid())?,
        },
        None,
    )
}

pub async fn download(
    service_id: &str,
    instance: ServiceInstanceId,
    subject: &str,
    request: DownloadRequest,
) -> Result<DownloadResult> {
    let target = desktop_webdav::saved_dataset_target(service_id, instance)?;
    if target != request.expected_target || !target.enabled {
        return Err(Error::TargetChanged);
    }
    let root = store::config_dir().map_err(|_| Error::LocalRecoveryRequired)?;
    let path = LocalStore::new(root.clone(), subject.to_owned());
    let binding = path.binding(&target)?;
    let secrets = desktop_webdav::dataset_target_secrets(&target)?;
    let pass = secrets.sync_password.as_bytes();
    let id = DownloadId::new();
    let kind = PackageKind::Backup {
        backup_id: BackupId::try_from(id.as_uuid())?,
    };
    let mut payload = match (request.backup_id, request.legacy_download_id) {
        (Some(backup), None) if !request.use_paired_source && request.accounts.is_empty() => {
            let remote = Remote::bind(
                &target,
                &target,
                binding.config_space_id,
                secrets.http_password.as_deref().map(String::as_str),
                Duration::from_secs(60),
            )?;
            let object = remote
                .read_backup(backup, binding.dataset_id, &envelope::verifier(pass))
                .await?;
            envelope::decrypt_payload(
                pass,
                &object.bytes,
                PackageKind::Backup { backup_id: backup },
                binding.dataset_id,
            )?
        }
        (None, Some(previous)) => {
            let (package, old_password) = desktop_webdav::legacy_dataset_download(&previous)?;
            let dataset = binding.dataset_id.unwrap_or_default();
            transaction::with_local_snapshot(|dir| {
                let hosts = super::local::raw_hosts(dir)?;
                let bytes = if request.use_paired_source {
                    Some(fs::read(dir.join("secrets.enc")).map_err(|_| Error::NeedsCredentials)?)
                } else {
                    None
                };
                let vault = bytes
                    .as_deref()
                    .map(PortableSecretStore::open)
                    .transpose()?;
                let source = if request.use_paired_source {
                    Some(LegacySource {
                        hosts: hosts.as_deref().ok_or(Error::NeedsCredentials)?,
                        vault: vault.as_ref(),
                        key_root: Some(dir),
                    })
                } else {
                    None
                };
                let options = LegacyOptions {
                    config_space_id: binding.config_space_id,
                    dataset_id: dataset,
                    scope: &Scope::default(),
                    preference_support: PreferenceSupport::CloseWindowAction,
                    source,
                    accounts: &request.accounts,
                };
                let candidate = migration::prepare(
                    LegacyInput::Desktop {
                        package: &package,
                        password: &old_password,
                    },
                    options,
                )?;
                if !candidate.needs_accounts.is_empty() {
                    return Err(Error::InvalidRequest);
                }
                candidate.into_backup(BackupId::try_from(id.as_uuid())?)
            })?
        }
        _ => return Err(Error::InvalidRequest),
    };
    payload.package_kind = kind;
    let data = envelope::encrypt_payload(pass, &payload)?;
    if desktop_webdav::dataset_target_secrets(&target)?.generation != secrets.generation {
        return Err(Error::PlanStale);
    }
    let file = location(&root, subject, &target, id)?;
    fs::create_dir_all(file.parent().ok_or(Error::LocalRecoveryRequired)?)
        .map_err(|_| Error::LocalRecoveryRequired)?;
    store::write_private_bytes(&file, &data).map_err(|_| Error::LocalRecoveryRequired)?;
    Ok(DownloadResult {
        download_id: id,
        dataset_id: payload.dataset.dataset_id,
        objects: payload.dataset.objects.len(),
        needs_credentials: payload
            .dataset
            .objects
            .iter()
            .filter(|r| r.material_state() == Some(MaterialState::Missing))
            .count(),
    })
}
