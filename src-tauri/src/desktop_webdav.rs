//! WebDAV dataset settings and target-bound credentials for the local daemon.
mod dataset_rotation;
use crate::{
    secrets,
    store::{config_dir, write_private_bytes},
};
use chrono::Utc;
pub use dataset_rotation::{rotate_dataset_passphrase, DatasetRotation, DatasetRotationReceipt};
use serde::{Deserialize, Serialize};
use std::{fs, path::PathBuf};
const DESKTOP_SYNC_CONFIG_FILE: &str = "webdav_sync.json";
// Dataset V2 uses its own saved settings and target-scoped credential slots.
use crate::webdav_v2::{
    contract::{ContractError as DatasetError, ExpectedTarget as DatasetTarget, ServiceInstanceId},
    coordinator::{TargetSecrets, TargetSource},
};
use sha2::{Digest, Sha256};
use std::path::Path;
use zeroize::Zeroizing;

pub(crate) const DATASET_SETTINGS_FILE: &str = "webdav_v2.json";

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct DatasetConfig {
    enabled: bool,
    url: String,
    #[serde(default)]
    username: String,
    remote_path: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DatasetConfigUpdate {
    pub enabled: bool,
    pub url: String,
    #[serde(default)]
    pub username: String,
    pub remote_path: String,
    #[serde(default, deserialize_with = "dataset_optional_secret")]
    pub password: Option<Zeroizing<String>>,
    #[serde(default, deserialize_with = "dataset_optional_secret")]
    pub sync_password: Option<Zeroizing<String>>,
    #[serde(default)]
    pub clear_password: bool,
    #[serde(default)]
    pub clear_sync_password: bool,
}

#[derive(Serialize)]
pub struct DatasetConfigView {
    pub expected_target: DatasetTarget,
    pub password_configured: bool,
    pub sync_password_configured: bool,
}

fn dataset_optional_secret<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<Zeroizing<String>>, D::Error> {
    Option::<String>::deserialize(deserializer).map(|value| value.map(Zeroizing::new))
}

impl DatasetConfig {
    fn load(root: &Path) -> Result<Self, DatasetError> {
        let raw = match fs::read(root.join(DATASET_SETTINGS_FILE)) {
            Ok(raw) => raw,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Err(DatasetError::Unsupported)
            }
            Err(_) => return Err(DatasetError::LocalRecoveryRequired),
        };
        serde_json::from_slice(&raw).map_err(|_| DatasetError::InvalidRequest)
    }

    fn target(
        self,
        service_id: &str,
        service_instance_id: ServiceInstanceId,
    ) -> Result<DatasetTarget, DatasetError> {
        let target = DatasetTarget {
            service_id: service_id.to_owned(),
            service_instance_id,
            url: dataset_base(&self.url)?.to_string(),
            username: self.username,
            remote_path: self.remote_path,
            enabled: self.enabled,
        };
        target.validate()?;
        Ok(target)
    }
}

fn dataset_base(raw: &str) -> Result<reqwest::Url, DatasetError> {
    let normalized = format!("{}/", raw.trim().trim_end_matches('/'));
    let url = reqwest::Url::parse(&normalized).map_err(|_| DatasetError::InvalidRequest)?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(DatasetError::InvalidRequest);
    }
    Ok(url)
}

pub(crate) fn dataset_operation_root(root: &Path) -> PathBuf {
    root.join("webdav-v2").join("operations")
}

/// The secret slot is bound to the canonical URL, account and collection.
/// Run and authorization IDs are deliberately outside the on-disk identity.
pub fn dataset_credential_accounts(
    target: &DatasetTarget,
) -> Result<(String, String), DatasetError> {
    target.validate()?;
    let data = serde_json::to_vec(&(&target.url, &target.username, &target.remote_path))
        .map_err(|_| DatasetError::InvalidRequest)?;
    let hash = hex::encode(Sha256::digest(data));
    Ok((
        format!("webdav:v2:{hash}:http"),
        format!("webdav:v2:{hash}:sync"),
    ))
}

fn dataset_target_at(
    root: &Path,
    service_id: &str,
    instance: ServiceInstanceId,
) -> Result<DatasetTarget, DatasetError> {
    let target = DatasetConfig::load(root)?.target(service_id, instance)?;
    ensure_dataset_isolated(root, &target)?;
    Ok(target)
}

pub fn saved_dataset_target(
    service_id: &str,
    instance: ServiceInstanceId,
) -> Result<DatasetTarget, DatasetError> {
    let root = config_dir().map_err(|_| DatasetError::LocalRecoveryRequired)?;
    dataset_target_at(&root, service_id, instance)
}

fn ensure_dataset_isolated(root: &Path, target: &DatasetTarget) -> Result<(), DatasetError> {
    let base = dataset_base(&target.url)?;
    let dataset = base
        .join(&target.remote_path)
        .and_then(|head| head.join("./"))
        .map_err(|_| DatasetError::InvalidRequest)?;

    // Refuse an occupied namespace even when the V1 config is disabled. A V1
    // manual upload can otherwise address a V2 object by its literal URL.
    // Old files are never uploaded or imported. Protect old backup paths
    // from an overlapping dataset when upgrading a previous installation.
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct PreviousTarget {
        url: String,
        remote_path: String,
    }
    if let Ok(data) = fs::read(root.join(DESKTOP_SYNC_CONFIG_FILE)) {
        if let Ok(previous) = serde_json::from_slice::<PreviousTarget>(&data) {
            if !previous.url.is_empty() && !previous.remote_path.is_empty() {
                let old = dataset_base(&previous.url)?
                    .join(&previous.remote_path)
                    .map_err(|_| DatasetError::InvalidRequest)?;
                if url_contains(&dataset, &old) || url_contains(&old, &dataset) {
                    return Err(DatasetError::TargetChanged);
                }
            }
        }
    }
    let cli_file = match fs::read_to_string(root.join("webdav.toml")) {
        Ok(raw) => {
            let configuration = raw
                .parse::<toml::Table>()
                .map_err(|_| DatasetError::InvalidRequest)?;
            configuration
                .get("url")
                .and_then(toml::Value::as_str)
                .map(str::to_owned)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(_) => return Err(DatasetError::LocalRecoveryRequired),
    };
    for url in std::env::var("AGENT2SSH_WEBDAV_URL")
        .ok()
        .into_iter()
        .chain(cli_file)
    {
        if url.trim().is_empty() {
            continue;
        }
        let cli = dataset_base(&url)?;
        let overlap = url_contains(&dataset, &cli)
            || ["sync_version.json", "files/", "versions/"]
                .iter()
                .any(|path| cli.join(path).is_ok_and(|old| url_contains(&old, &dataset)));
        if overlap {
            return Err(DatasetError::TargetChanged);
        }
    }
    Ok(())
}

fn url_contains(parent: &reqwest::Url, child: &reqwest::Url) -> bool {
    if parent.origin() != child.origin() {
        return false;
    }
    // WebDAV servers commonly normalize percent-encoded path bytes before
    // looking up resources. Compare decoded segments, keeping boundaries.
    let components = |url: &reqwest::Url| -> Option<Vec<Vec<u8>>> {
        let mut bytes = url.path().as_bytes().iter().copied();
        let mut path = Vec::new();
        while let Some(byte) = bytes.next() {
            if byte == b'%' {
                let high = (bytes.next()? as char).to_digit(16)? as u8;
                let low = (bytes.next()? as char).to_digit(16)? as u8;
                path.push(high << 4 | low);
            } else {
                path.push(byte);
            }
        }
        let mut values = Vec::new();
        for part in path.split(|byte| matches!(*byte, b'/' | b'\\')) {
            match part {
                b"" | b"." => {}
                b".." => {
                    values.pop()?;
                }
                _ => values.push(part.to_vec()),
            }
        }
        Some(values)
    };
    match (components(parent), components(child)) {
        (Some(parent), Some(child)) => child.starts_with(&parent),
        _ => true,
    }
}

struct SavedDatasetSource {
    root: PathBuf,
    service_id: String,
    instance: ServiceInstanceId,
}

impl SavedDatasetSource {
    fn new(root: PathBuf, service_id: String, instance: ServiceInstanceId) -> Self {
        Self {
            root,
            service_id,
            instance,
        }
    }

    fn credentials(
        &self,
        expected: &DatasetTarget,
    ) -> Result<(String, String, [u8; 32]), DatasetError> {
        let current = match self.saved_target() {
            Err(DatasetError::Unsupported) => return Err(DatasetError::TargetChanged),
            result => result?,
        };
        if current != *expected {
            return Err(DatasetError::TargetChanged);
        }
        if !current.enabled {
            return Err(DatasetError::Unsupported);
        }
        let (http, sync) = dataset_credential_accounts(&current)?;
        let tags = secrets::entry_tags();
        let http_tag = tags.get(&http);
        let sync_tag = tags.get(&sync);
        if sync_tag.is_none() {
            return Err(if secrets::secret_exists(&sync) {
                DatasetError::Locked
            } else {
                DatasetError::NeedsCredentials
            });
        }
        if http_tag.is_none() && secrets::secret_exists(&http) {
            return Err(DatasetError::Locked);
        }
        let stamp = serde_json::to_vec(&(&http, http_tag, &sync, sync_tag))
            .map_err(|_| DatasetError::InvalidRequest)?;
        Ok((http, sync, Sha256::digest(stamp).into()))
    }
}

impl TargetSource for SavedDatasetSource {
    fn saved_target(&self) -> Result<DatasetTarget, DatasetError> {
        dataset_target_at(&self.root, &self.service_id, self.instance)
    }

    fn connect(&self, expected: &DatasetTarget) -> Result<TargetSecrets, DatasetError> {
        let (http, sync, generation) = self.credentials(expected)?;
        if dataset_rotation::has_active_rotation(&self.root, expected)? {
            return Err(DatasetError::LocalRecoveryRequired);
        }
        let http_password = if expected.username.is_empty() {
            None
        } else {
            secrets::get_secret(&http).map(Zeroizing::new)
        };
        if !expected.username.is_empty() && secrets::secret_exists(&http) && http_password.is_none()
        {
            return Err(DatasetError::Locked);
        }
        let sync_password = secrets::get_secret(&sync)
            .filter(|secret| !secret.is_empty())
            .map(Zeroizing::new)
            .ok_or(DatasetError::Locked)?;
        self.check_generation(expected, generation)?;
        Ok(TargetSecrets {
            generation,
            http_password,
            sync_password,
        })
    }

    fn check_generation(
        &self,
        expected: &DatasetTarget,
        generation: [u8; 32],
    ) -> Result<(), DatasetError> {
        let (_, _, current) = self.credentials(expected)?;
        if current != generation {
            return Err(DatasetError::PlanStale);
        }
        if !secrets::is_unlocked() {
            return Err(DatasetError::Locked);
        }
        Ok(())
    }
}

pub(crate) fn dataset_target_secrets(
    expected: &DatasetTarget,
) -> Result<TargetSecrets, DatasetError> {
    let root = config_dir().map_err(|_| DatasetError::LocalRecoveryRequired)?;
    SavedDatasetSource::new(
        root,
        expected.service_id.clone(),
        expected.service_instance_id,
    )
    .connect(expected)
}

fn dataset_config_result(target: DatasetTarget) -> Result<DatasetConfigView, DatasetError> {
    let (http, sync) = dataset_credential_accounts(&target)?;
    Ok(DatasetConfigView {
        expected_target: target,
        password_configured: secrets::secret_exists(&http),
        sync_password_configured: secrets::secret_exists(&sync),
    })
}

pub fn dataset_config_view(
    service_id: &str,
    instance: ServiceInstanceId,
) -> Result<DatasetConfigView, DatasetError> {
    dataset_config_result(saved_dataset_target(service_id, instance)?)
}

/// A peer can rotate the collection while this installation is offline.
/// Rejoin only with proof from the same authenticated head. A working
/// passphrase can only be changed by the separately journaled rotation.
async fn verify_peer_rotation(
    root: &Path,
    target: &DatasetTarget,
    replacement: &str,
) -> Result<(), DatasetError> {
    use crate::webdav_v2::{
        coordinator::LocalDataset, envelope::verifier, local::LocalStore, remote::Remote,
    };
    let source = SavedDatasetSource::new(
        root.to_owned(),
        target.service_id.clone(),
        target.service_instance_id,
    );
    let current = source.connect(target)?;
    let binding = LocalStore::new(root.to_owned(), target.service_id.clone()).binding(target)?;
    let remote = Remote::bind(
        target,
        target,
        binding.config_space_id,
        current.http_password.as_deref().map(String::as_str),
        std::time::Duration::from_secs(20),
    )?;
    let old = verifier(current.sync_password.as_bytes());
    let new = verifier(replacement.as_bytes());
    remote
        .read_head(
            binding.dataset_id,
            &|bytes, kind, expected| match old(bytes, kind, expected) {
                Ok(_) => Err(DatasetError::InvalidRequest),
                Err(DatasetError::AuthenticationFailed) => new(bytes, kind, expected),
                Err(error) => Err(error),
            },
        )
        .await?
        .ok_or(DatasetError::RemoteMissing)?;
    source.check_generation(target, current.generation)
}

pub async fn save_dataset_config(
    service_id: &str,
    instance: ServiceInstanceId,
    request: DatasetConfigUpdate,
) -> Result<DatasetConfigView, DatasetError> {
    let root = config_dir().map_err(|_| DatasetError::LocalRecoveryRequired)?;
    let _serial =
        crate::webdav_v2::operations::OperationStore::lock_root(dataset_operation_root(&root))
            .await?;
    if let Ok(current) =
        DatasetConfig::load(&root).and_then(|config| config.target(service_id, instance))
    {
        if dataset_rotation::has_active_rotation(&root, &current)? {
            return Err(DatasetError::LocalRecoveryRequired);
        }
    }
    let config = DatasetConfig {
        enabled: request.enabled,
        url: dataset_base(&request.url)?.to_string(),
        username: request.username.trim().to_owned(),
        remote_path: request.remote_path.trim().to_owned(),
    };
    let raw = serde_json::to_vec(&config).map_err(|_| DatasetError::InvalidRequest)?;
    let target = config.target(service_id, instance)?;
    ensure_dataset_isolated(&root, &target)?;

    let (http, sync) = dataset_credential_accounts(&target)?;
    let sync_password = if secrets::secret_exists(&sync) {
        if request.clear_sync_password {
            return Err(DatasetError::InvalidRequest);
        }
        if let Some(value) = request.sync_password {
            let prior = Zeroizing::new(secrets::get_secret(&sync).ok_or(DatasetError::Locked)?);
            if dataset_rotation::same_password(&prior, &value) {
                None
            } else {
                if value.is_empty() || request.clear_password || request.password.is_some() {
                    return Err(DatasetError::InvalidRequest);
                }
                verify_peer_rotation(&root, &target, &value).await?;
                Some(value)
            }
        } else {
            None
        }
    } else {
        request.sync_password
    };
    let changes = [
        (&http, request.password, request.clear_password),
        (&sync, sync_password, request.clear_sync_password),
    ];
    if changes.iter().any(|(_, value, clear)| {
        value
            .as_ref()
            .is_some_and(|value| *clear || value.is_empty())
    }) {
        return Err(DatasetError::InvalidRequest);
    }
    if target.enabled
        && (request.clear_sync_password || changes[1].1.is_none() && !secrets::secret_exists(&sync))
    {
        return Err(DatasetError::NeedsCredentials);
    }
    if !target.enabled
        && changes
            .iter()
            .all(|(_, value, clear)| value.is_none() && !clear)
    {
        write_private_bytes(&root.join(DATASET_SETTINGS_FILE), &raw)
            .map_err(|_| DatasetError::LocalRecoveryRequired)?;
        return dataset_config_result(target);
    }
    let operations: Vec<_> = changes
        .into_iter()
        .filter_map(|(account, value, clear)| {
            if value.is_some() || clear && secrets::secret_exists(account) {
                Some((account, value))
            } else {
                None
            }
        })
        .collect();
    let mut originals = Vec::new();
    for (account, _) in &operations {
        let old = if secrets::secret_exists(account) {
            Some(Zeroizing::new(
                secrets::get_secret(account).ok_or(DatasetError::Locked)?,
            ))
        } else {
            None
        };
        originals.push((*account, old));
    }
    if !operations.is_empty() && !secrets::can_store_credentials() {
        return Err(DatasetError::Locked);
    }
    let publish = || -> Result<(), DatasetError> {
        for (account, value) in &operations {
            write_dataset_credential(account, value.as_deref())?;
        }
        write_private_bytes(&root.join(DATASET_SETTINGS_FILE), &raw)
            .map_err(|_| DatasetError::LocalRecoveryRequired)
    };
    if let Err(error) = publish() {
        for (account, value) in originals {
            write_dataset_credential(account, value.as_deref())
                .map_err(|_| DatasetError::LocalRecoveryRequired)?;
        }
        return Err(error);
    }
    #[cfg(feature = "daemon")]
    crate::webdav_v2::changes::configured();
    dataset_config_result(target)
}

fn write_dataset_credential(account: &str, value: Option<&String>) -> Result<(), DatasetError> {
    let result = match value {
        Some(secret) => secrets::store_secret(account, secret),
        None => secrets::delete_secret(account),
    };
    result.map_err(|_| {
        if secrets::is_unlocked() {
            DatasetError::LocalRecoveryRequired
        } else {
            DatasetError::Locked
        }
    })
}

pub fn dataset_service(
    service_id: String,
    service_instance_id: ServiceInstanceId,
    subject: String,
) -> Result<impl crate::webdav_v2::DatasetService, DatasetError> {
    use crate::webdav_v2::{coordinator::DatasetCoordinator, local::LocalStore};
    if service_id.trim().is_empty() || subject.trim().is_empty() {
        return Err(DatasetError::AccessDenied);
    }
    let root = config_dir().map_err(|_| DatasetError::LocalRecoveryRequired)?;
    let identity =
        serde_json::to_vec(&(&service_id, &subject)).map_err(|_| DatasetError::InvalidRequest)?;
    Ok(DatasetCoordinator::new(
        SavedDatasetSource::new(root.clone(), service_id, service_instance_id),
        LocalStore::new(root.clone(), subject),
        dataset_operation_root(&root),
        hex::encode(Sha256::digest(identity)),
    ))
}
