//! Desktop WebDAV sync shared by the Tauri commands and the daemon contract.
//!
//! Two WebDAV formats live in this crate and are intentionally separate:
//!
//! * `webdav_sync.rs` — the CLI / `GET /webdav/status` versioned multi-file
//!   sync configured by `webdav.toml` (marker + per-file objects).
//! * this module — the desktop encrypted single-blob backup configured by
//!   `webdav_sync.json` and exposed by `/webdav/config|test|push|pull|restore`.
//!
//! The desktop format is an encrypted JSON snapshot of the portable config
//! files (`desktop_sync::Snapshot`), uploaded as one object at `remote_path`.
//! Both the WebDAV HTTP password and the sync encryption password are kept in
//! the credential vault; the config file only stores non-secret fields.

mod context_sync;
mod dataset_rotation;
use crate::desktop_sync::Snapshot;
use crate::secrets;
use crate::store::{config_dir, lock_config_file, restrict_file_to_owner, write_private_bytes};
use chrono::Utc;
pub use dataset_rotation::{rotate_dataset_passphrase, DatasetRotation, DatasetRotationReceipt};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::PathBuf;

const DESKTOP_SYNC_CONFIG_FILE: &str = "webdav_sync.json";
const DESKTOP_SYNC_STATUS_FILE: &str = "webdav_sync_status.json";
const DESKTOP_SYNC_DOWNLOAD_DIR: &str = "webdav-downloads";
/// Vault account for the WebDAV HTTP Basic Auth password.
const DESKTOP_HTTP_PASSWORD_ACCOUNT: &str = "webdav:desktop-http-password";
/// Vault account for the desktop backup encryption password.
pub(crate) const DESKTOP_SYNC_PASSWORD_ACCOUNT: &str = "webdav:desktop-sync-password";

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavSyncConfig {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub url: String,
    pub username: Option<String>,
    /// Legacy field read from older config files. New writes keep the HTTP
    /// password in the credential vault and serialize no `password` key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
    #[serde(default = "default_webdav_remote_path")]
    pub remote_path: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavSyncConfigView {
    pub enabled: bool,
    pub url: String,
    pub username: Option<String>,
    pub remote_path: String,
    pub password_configured: bool,
    pub sync_password_configured: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavSyncSaveRequest {
    pub enabled: bool,
    pub url: String,
    pub username: Option<String>,
    pub password: Option<String>,
    /// Write-only; kept in the encrypted credential vault, never in this config.
    pub sync_password: Option<String>,
    /// Explicitly remove the stored WebDAV HTTP password.
    #[serde(default)]
    pub clear_password: bool,
    /// Explicitly remove the stored sync encryption password.
    #[serde(default)]
    pub clear_sync_password: bool,
    pub remote_path: String,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavSyncStatus {
    pub configured: bool,
    pub enabled: bool,
    pub last_action: Option<String>,
    pub last_success: Option<bool>,
    pub last_message: Option<String>,
    pub last_sync_at: Option<String>,
    pub last_uploaded_bytes: Option<u64>,
    pub last_remote_path: Option<String>,
    pub portable_digest: Option<String>,
    pub sync_state: String,
    pub sync_summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sync_effect: Option<SyncEffect>,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SyncEffect {
    Unchanged,
    Received,
    Uploaded,
    Merged,
}

// Includes automatic uploads: a restore cannot overlap a desktop upload.
static DESKTOP_SYNC_OPERATION: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WebDavRecoveryResult {
    pub file_count: usize,
    pub local_path: Option<String>,
    pub backup_id: Option<String>,
}

pub(crate) fn default_webdav_remote_path() -> String {
    "agent2ssh/agent2ssh-sync.json".to_string()
}

impl Default for WebDavSyncConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            url: String::new(),
            username: None,
            password: None,
            remote_path: default_webdav_remote_path(),
        }
    }
}

impl WebDavSyncConfig {
    fn configured(&self) -> bool {
        !self.url.trim().is_empty() && !self.remote_path.trim().is_empty()
    }

    fn view(&self) -> WebDavSyncConfigView {
        WebDavSyncConfigView {
            enabled: self.enabled,
            url: self.url.clone(),
            username: self.username.clone(),
            remote_path: self.remote_path.clone(),
            password_configured: http_password_configured(self),
            sync_password_configured: secrets::secret_exists(DESKTOP_SYNC_PASSWORD_ACCOUNT),
        }
    }
}

impl WebDavSyncStatus {
    fn from_config(config: &WebDavSyncConfig) -> Self {
        let (portable_digest, sync_state, sync_summary) = portable_sync_summary();
        Self {
            configured: config.configured(),
            enabled: config.enabled,
            last_action: None,
            sync_effect: None,
            last_success: None,
            last_message: None,
            last_sync_at: None,
            last_uploaded_bytes: None,
            last_remote_path: Some(config.remote_path.clone()),
            portable_digest,
            sync_state,
            sync_summary,
        }
    }
}

pub(crate) fn portable_sync_summary() -> (Option<String>, String, String) {
    let previous = context_sync::last_digest(&load_webdav_sync_config_core());
    match crate::webdav_sync::current_portable_config_digest() {
        Ok(current) if previous.is_some() => {
            if Some(&current) == previous.as_ref() {
                (
                    Some(current),
                    "in_sync".into(),
                    "Matches the last desktop backup.".into(),
                )
            } else {
                (
                    Some(current),
                    "local_ahead".into(),
                    "Local data changed since the last desktop backup.".into(),
                )
            }
        }
        Ok(current) => match crate::webdav_sync::load_local_sync_marker() {
            Ok(Some(marker)) if crate::webdav_sync::sync_marker_digest(&marker) == current => (
                Some(current),
                "in_sync".to_string(),
                "Portable configuration matches the last applied sync snapshot.".to_string(),
            ),
            Ok(Some(_)) => (
                Some(current),
                "local_ahead".to_string(),
                "Portable configuration has local changes since the last sync.".to_string(),
            ),
            Ok(None) => (
                Some(current),
                "unknown".to_string(),
                "Portable configuration has not been synchronized by the versioned sync engine."
                    .to_string(),
            ),
            Err(error) => (
                Some(current),
                "unknown".to_string(),
                format!("Portable sync metadata is unreadable: {error}"),
            ),
        },
        Err(error) => (
            None,
            "unknown".to_string(),
            format!("Portable configuration digest is unavailable: {error}"),
        ),
    }
}

pub(crate) fn webdav_sync_config_path() -> Result<PathBuf, String> {
    config_dir()
        .map(|dir| dir.join(DESKTOP_SYNC_CONFIG_FILE))
        .map_err(|e| e.to_string())
}

pub(crate) fn webdav_sync_status_path() -> Result<PathBuf, String> {
    config_dir()
        .map(|dir| dir.join(DESKTOP_SYNC_STATUS_FILE))
        .map_err(|e| e.to_string())
}

pub(crate) fn normalize_optional_field(value: Option<String>) -> Option<String> {
    value
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

pub(crate) fn normalize_remote_path(value: &str) -> String {
    let trimmed = value.trim().trim_matches('/').replace('\\', "/");
    if trimmed.is_empty() {
        default_webdav_remote_path()
    } else {
        trimmed
    }
}

pub(crate) fn validate_remote_path(remote_path: &str) -> Result<(), String> {
    if remote_path
        .split('/')
        .any(|segment| segment == "." || segment == "..")
    {
        return Err("WebDAV remote path cannot contain . or .. segments".to_string());
    }
    Ok(())
}

pub(crate) fn load_webdav_sync_config_core() -> WebDavSyncConfig {
    let Ok(path) = webdav_sync_config_path() else {
        return WebDavSyncConfig::default();
    };
    let Ok(raw) = fs::read_to_string(path) else {
        return WebDavSyncConfig::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

pub(crate) fn save_webdav_sync_config_core(config: &WebDavSyncConfig) -> Result<(), String> {
    let _guard = lock_config_file(".webdav_sync.lock").map_err(|e| e.to_string())?;
    let path = webdav_sync_config_path()?;
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let raw = serde_json::to_string_pretty(config).map_err(|e| e.to_string())?;
    fs::write(&path, raw).map_err(|e| e.to_string())?;
    restrict_file_to_owner(&path).map_err(|e| e.to_string())
}

pub(crate) fn load_webdav_sync_status_core(config: &WebDavSyncConfig) -> WebDavSyncStatus {
    let Ok(path) = webdav_sync_status_path() else {
        return WebDavSyncStatus::from_config(config);
    };
    let Ok(raw) = fs::read_to_string(path) else {
        return WebDavSyncStatus::from_config(config);
    };
    let mut status: WebDavSyncStatus =
        serde_json::from_str(&raw).unwrap_or_else(|_| WebDavSyncStatus::from_config(config));
    status.configured = config.configured();
    status.enabled = config.enabled;
    (
        status.portable_digest,
        status.sync_state,
        status.sync_summary,
    ) = portable_sync_summary();
    if status.last_success == Some(false)
        && status
            .last_message
            .as_deref()
            .is_some_and(|m| m.starts_with("sync conflict:"))
    {
        status.sync_state = "diverged".into();
        status.sync_summary =
            "Automatic sync stopped. Review both copies before replacing either one.".into();
    }
    status
}

pub(crate) fn save_webdav_sync_status_core(status: &WebDavSyncStatus) -> Result<(), String> {
    let _guard = lock_config_file(".webdav_sync_status.lock").map_err(|e| e.to_string())?;
    let path = webdav_sync_status_path()?;
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let raw = serde_json::to_string_pretty(status).map_err(|e| e.to_string())?;
    fs::write(&path, raw).map_err(|e| e.to_string())?;
    restrict_file_to_owner(&path).map_err(|e| e.to_string())
}

pub(crate) fn webdav_failure_status(
    config: &WebDavSyncConfig,
    action: &str,
    message: String,
) -> WebDavSyncStatus {
    let (portable_digest, sync_state, sync_summary) = portable_sync_summary();
    WebDavSyncStatus {
        configured: config.configured(),
        enabled: config.enabled,
        last_action: Some(action.to_string()),
        sync_effect: None,
        last_success: Some(false),
        last_message: Some(message),
        last_sync_at: Some(chrono::Utc::now().to_rfc3339()),
        last_uploaded_bytes: None,
        last_remote_path: Some(config.remote_path.clone()),
        portable_digest,
        sync_state,
        sync_summary,
    }
}

pub(crate) fn require_webdav_config(
    config: &WebDavSyncConfig,
    require_enabled: bool,
) -> Result<(), String> {
    if require_enabled && !config.enabled {
        return Err("WebDAV sync is disabled".to_string());
    }
    if config.url.trim().is_empty() {
        return Err("WebDAV URL is required".to_string());
    }
    if config.remote_path.trim().is_empty() {
        return Err("WebDAV remote path is required".to_string());
    }
    validate_remote_path(&config.remote_path)
}

pub(crate) fn webdav_base_url(config: &WebDavSyncConfig) -> Result<reqwest::Url, String> {
    let mut raw = config.url.trim().trim_end_matches('/').to_string();
    raw.push('/');
    reqwest::Url::parse(&raw).map_err(|e| format!("invalid WebDAV URL: {e}"))
}

pub(crate) fn webdav_target_url(config: &WebDavSyncConfig) -> Result<reqwest::Url, String> {
    let base = webdav_base_url(config)?;
    base.join(config.remote_path.trim_start_matches('/'))
        .map_err(|e| format!("invalid WebDAV remote path: {e}"))
}

pub(crate) fn webdav_parent_collections(
    config: &WebDavSyncConfig,
) -> Result<Vec<(String, reqwest::Url)>, String> {
    let base = webdav_base_url(config)?;
    let segments: Vec<&str> = config
        .remote_path
        .split('/')
        .filter(|segment| !segment.is_empty())
        .collect();
    let mut collections = Vec::new();
    if segments.len() <= 1 {
        return Ok(collections);
    }
    for index in 0..(segments.len() - 1) {
        let path = segments[..=index].join("/");
        let url = base
            .join(&format!("{path}/"))
            .map_err(|e| format!("invalid WebDAV collection path: {e}"))?;
        collections.push((path, url));
    }
    Ok(collections)
}

fn http_password_configured(config: &WebDavSyncConfig) -> bool {
    secrets::secret_exists(DESKTOP_HTTP_PASSWORD_ACCOUNT)
        || config
            .password
            .as_deref()
            .is_some_and(|value| !value.trim().is_empty())
}

pub(crate) fn resolved_http_password(config: &WebDavSyncConfig) -> Option<String> {
    secrets::get_secret(DESKTOP_HTTP_PASSWORD_ACCOUNT)
        .filter(|value| !value.is_empty())
        .or_else(|| config.password.clone().filter(|value| !value.is_empty()))
}

/// Refuse to proceed with an empty Basic-Auth password when the vault holds
/// one but is locked; sending `username:` would be a silent downgrade.
fn ensure_http_credentials_available(config: &WebDavSyncConfig) -> Result<(), String> {
    if config.username.is_some()
        && secrets::secret_exists(DESKTOP_HTTP_PASSWORD_ACCOUNT)
        && resolved_http_password(config).is_none()
    {
        return Err("credential store is locked; unlock it before WebDAV sync".to_string());
    }
    Ok(())
}

pub(crate) fn webdav_request_auth(
    request: reqwest::RequestBuilder,
    config: &WebDavSyncConfig,
) -> reqwest::RequestBuilder {
    if let Some(username) = config.username.as_deref() {
        request.basic_auth(username, resolved_http_password(config))
    } else {
        request
    }
}

/// Describe a reqwest failure with its timeout/connect category, since the
/// top-level Display often hides the cause behind "error sending request".
fn describe_request_error(prefix: &str, error: &reqwest::Error) -> String {
    if error.is_timeout() {
        format!("{prefix}: timed out ({error})")
    } else if error.is_connect() {
        format!("{prefix}: connection failed ({error})")
    } else {
        format!("{prefix}: {error}")
    }
}

pub(crate) async fn ensure_webdav_collections(
    client: &reqwest::Client,
    config: &WebDavSyncConfig,
) -> Result<(), String> {
    let mkcol = reqwest::Method::from_bytes(b"MKCOL").map_err(|e| e.to_string())?;
    for (path, url) in webdav_parent_collections(config)? {
        let response = webdav_request_auth(client.request(mkcol.clone(), url.clone()), config)
            .send()
            .await
            .map_err(|e| {
                describe_request_error(&format!("failed to create WebDAV collection {path}"), &e)
            })?;
        let status = response.status();
        if status.is_success() || status.as_u16() == 405 {
            continue;
        }
        return Err(format!(
            "failed to create WebDAV collection {path}: HTTP {status}"
        ));
    }
    Ok(())
}

pub(crate) async fn propfind_webdav_parent(
    client: &reqwest::Client,
    config: &WebDavSyncConfig,
) -> Result<(), String> {
    let propfind = reqwest::Method::from_bytes(b"PROPFIND").map_err(|e| e.to_string())?;
    let url = webdav_parent_collections(config)?
        .last()
        .map(|(_, url)| url.clone())
        .unwrap_or(webdav_base_url(config)?);
    let response = webdav_request_auth(client.request(propfind, url.clone()), config)
        .header("Depth", "0")
        .send()
        .await
        .map_err(|e| describe_request_error("WebDAV test request failed", &e))?;
    let status = response.status();
    if status.is_success() {
        Ok(())
    } else {
        Err(format!("WebDAV test failed: HTTP {status} at {url}"))
    }
}

fn sync_password_for(action: &str) -> Result<String, String> {
    if let Some(value) =
        secrets::get_secret(DESKTOP_SYNC_PASSWORD_ACCOUNT).filter(|value| !value.is_empty())
    {
        return Ok(value);
    }
    if secrets::secret_exists(DESKTOP_SYNC_PASSWORD_ACCOUNT) {
        return Err("credential store is locked; unlock it before WebDAV sync".to_string());
    }
    Err(format!(
        "Set a sync encryption password and unlock the credential vault before {action}."
    ))
}

pub(crate) async fn test_webdav_sync_inner(
    config: &WebDavSyncConfig,
) -> Result<WebDavSyncStatus, String> {
    require_webdav_config(config, false)?;
    ensure_http_credentials_available(config)?;
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(20))
        .build()
        .map_err(|e| e.to_string())?;
    ensure_webdav_collections(&client, config).await?;
    propfind_webdav_parent(&client, config).await?;
    let (portable_digest, sync_state, sync_summary) = portable_sync_summary();
    Ok(WebDavSyncStatus {
        configured: config.configured(),
        enabled: config.enabled,
        last_action: Some("test".to_string()),
        sync_effect: None,
        last_success: Some(true),
        last_message: Some("WebDAV connection test succeeded.".to_string()),
        last_sync_at: Some(chrono::Utc::now().to_rfc3339()),
        last_uploaded_bytes: None,
        last_remote_path: Some(config.remote_path.clone()),
        portable_digest,
        sync_state,
        sync_summary,
    })
}

pub(crate) async fn push_webdav_sync_inner(
    config: &WebDavSyncConfig,
) -> Result<WebDavSyncStatus, String> {
    upload(config, false).await
}

async fn upload(config: &WebDavSyncConfig, automatic: bool) -> Result<WebDavSyncStatus, String> {
    require_webdav_config(config, true)?;
    ensure_legacy_upload_isolated(config)?;
    ensure_http_credentials_available(config)?;
    // Resolve the vault entry before collecting files or making any request.
    // An old enabled configuration with no sync password must fail closed.
    let password = zeroize::Zeroizing::new(sync_password_for("uploading")?);
    let mut snapshot = Snapshot::capture().map_err(|e| e.to_string())?;
    let original = snapshot.digest(true);
    let mut condition = None;
    let mut recheck = None;
    if automatic {
        let validator = context_sync::validator(config, &original).map_err(|e| e.to_string())?;
        match read_remote(config, validator.as_deref())
            .await
            .map_err(|e| format!("WebDAV preflight failed: {e}"))?
        {
            RemoteBackup::Unchanged => {
                context_sync::check_current(&original).map_err(|e| e.to_string())?;
                return Ok(synchronized(config, SyncEffect::Unchanged));
            }
            RemoteBackup::Missing => {
                condition = Some((reqwest::header::IF_NONE_MATCH, String::from("*")))
            }
            RemoteBackup::Found(bytes, etag) => {
                let (bytes, remote) = decode_remote(password.to_string(), bytes).await?;
                context_sync::merge(config, &mut snapshot, &remote).map_err(|e| e.to_string())?;
                if snapshot.digest(true) == remote.digest(true) {
                    // The periodic poll may only need to apply a remote edit.
                    // No PUT, fresh encryption or upload receipt in that case.
                    context_sync::finish(config, &original, &snapshot, etag)
                        .map_err(|e| e.to_string())?;
                    let effect = if original == snapshot.digest(true) {
                        SyncEffect::Unchanged
                    } else {
                        SyncEffect::Received
                    };
                    return Ok(synchronized(config, effect));
                }
                if let Some(tag) = etag.filter(|s| s.starts_with('"') && s.ends_with('"')) {
                    condition = Some((reqwest::header::IF_MATCH, tag));
                } else {
                    // Match the versioned CLI's best-effort fallback when
                    // a server does not provide a strong entity tag.
                    recheck = Some(bytes);
                    condition = Some((reqwest::header::IF_MATCH, String::from("*")));
                }
            }
        }
    }
    let file_count = snapshot.file_count();
    let payload = snapshot.encode().map_err(|e| e.to_string())?;
    let payload = tokio::task::spawn_blocking(move || {
        let plaintext = zeroize::Zeroizing::new(payload);
        crate::backup_crypto::encrypt_backup(password.as_bytes(), &plaintext)
            .map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())??;
    // Encryption adds an envelope and authentication tag. Apply the same cap
    // as download, so every uploaded backup remains recoverable by this app.
    if payload.len() > crate::desktop_sync::MAX_BACKUP_BYTES {
        return Err("cloud backup exceeds the 20 MiB limit".into());
    }
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(45))
        .build()
        .map_err(|e| e.to_string())?;
    ensure_webdav_collections(&client, config).await?;
    let target_url = webdav_target_url(config)?;
    let uploaded_bytes = payload.len() as u64;
    let expected = crate::store_commit::sha256_bytes(&payload);
    let mut request = webdav_request_auth(client.put(target_url.clone()), config);
    if let Some(bytes) = recheck {
        let observed = read_remote(config, None)
            .await
            .map_err(|e| format!("WebDAV preflight failed: {e}"))?;
        if !matches!(observed,RemoteBackup::Found(latest,_) if latest==bytes) {
            return Err("sync conflict: remote backup changed during upload".into());
        }
    }
    if let Some((name, tag)) = condition {
        context_sync::check_current(&original).map_err(|e| e.to_string())?;
        request = request.header(name, tag);
    }
    ensure_legacy_upload_isolated(config)?;
    let response = request
        .header("Content-Type", "application/octet-stream")
        .body(payload)
        .send()
        .await
        .map_err(|e| describe_request_error("WebDAV upload failed", &e))?;
    let status = response.status();
    if automatic && status == reqwest::StatusCode::PRECONDITION_FAILED {
        return Err("sync conflict: WebDAV backup changed during upload".into());
    }
    if !status.is_success() {
        return Err(format!(
            "WebDAV upload failed: HTTP {status} at {target_url}"
        ));
    }
    // A 2xx response alone does not prove that the server stored the full
    // ciphertext. Never advance the anchor after a truncated or raced write.
    let tag =
        match read_remote(config, None).await? {
            RemoteBackup::Found(bytes, tag)
                if crate::store_commit::sha256_bytes(&bytes) == expected =>
            {
                tag
            }
            _ => return Err(
                "WebDAV upload verification failed: stored backup differs, check the remote copy"
                    .into(),
            ),
        };
    if automatic {
        context_sync::finish(config, &original, &snapshot, tag).map_err(|e| e.to_string())?;
    } else if let Err(e) = context_sync::remember(config, &snapshot, tag) {
        eprintln!("Could not record WebDAV backup baseline: {e}");
    }
    let (portable_digest, sync_state, sync_summary) = portable_sync_summary();
    Ok(WebDavSyncStatus {
        configured: config.configured(),
        enabled: config.enabled,
        last_action: Some("upload".to_string()),
        sync_effect: Some(if automatic && original != snapshot.digest(true) {
            SyncEffect::Merged
        } else {
            SyncEffect::Uploaded
        }),
        last_success: Some(true),
        last_message: Some(format!(
            "Uploaded {file_count} configuration files to WebDAV."
        )),
        last_sync_at: Some(chrono::Utc::now().to_rfc3339()),
        last_uploaded_bytes: Some(uploaded_bytes),
        last_remote_path: Some(config.remote_path.clone()),
        portable_digest,
        sync_state,
        sync_summary,
    })
}

fn synchronized(config: &WebDavSyncConfig, effect: SyncEffect) -> WebDavSyncStatus {
    let mut status = WebDavSyncStatus::from_config(config);
    status.sync_effect = Some(effect);
    status.last_action = Some("sync".into());
    status.last_sync_at = Some(Utc::now().to_rfc3339());
    status.last_success = Some(true);
    status.last_message = Some("Connection profiles and memory are in sync.".into());
    status
}

pub fn get_webdav_sync_config() -> WebDavSyncConfigView {
    load_webdav_sync_config_core().view()
}

pub fn get_webdav_sync_status() -> WebDavSyncStatus {
    let config = load_webdav_sync_config_core();
    load_webdav_sync_status_core(&config)
}

pub async fn test_webdav_sync() -> Result<WebDavSyncStatus, String> {
    let config = load_webdav_sync_config_core();
    let status = match test_webdav_sync_inner(&config).await {
        Ok(status) => status,
        Err(err) => webdav_failure_status(&config, "test", err),
    };
    save_webdav_sync_status_core(&status)?;
    Ok(status)
}

pub async fn push_webdav_sync() -> Result<WebDavSyncStatus, String> {
    push_with_mode(false).await
}

pub async fn push_with_mode(sync_context: bool) -> Result<WebDavSyncStatus, String> {
    let _operation = DESKTOP_SYNC_OPERATION.lock().await;
    let config = load_webdav_sync_config_core();
    let result = if sync_context {
        upload(&config, true).await
    } else {
        push_webdav_sync_inner(&config).await
    };
    let status = match result {
        Ok(status) => status,
        Err(err) => webdav_failure_status(&config, "upload", err),
    };
    save_webdav_sync_status_core(&status)?;
    Ok(status)
}

pub(crate) async fn fetch_desktop_backup(
    config: &WebDavSyncConfig,
) -> Result<(Vec<u8>, crate::desktop_sync::Snapshot), String> {
    require_webdav_config(config, false)?;
    ensure_http_credentials_available(config)?;
    let password = zeroize::Zeroizing::new(sync_password_for("downloading")?);
    let RemoteBackup::Found(encrypted, _) = read_remote(config, None).await? else {
        return Err("WebDAV download failed: HTTP 404 Not Found".into());
    };
    decode_remote(password.to_string(), encrypted).await
}

enum RemoteBackup {
    Missing,
    Unchanged,
    Found(Vec<u8>, Option<String>),
}

async fn read_remote(
    config: &WebDavSyncConfig,
    validator: Option<&str>,
) -> Result<RemoteBackup, String> {
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(60))
        .build()
        .map_err(|e| e.to_string())?;
    let mut request = webdav_request_auth(client.get(webdav_target_url(config)?), config)
        .header(reqwest::header::CACHE_CONTROL, "no-cache");
    if let Some(tag) = validator {
        request = request.header(reqwest::header::IF_NONE_MATCH, tag);
    }
    let mut response = request
        .send()
        .await
        .map_err(|e| describe_request_error("WebDAV download failed", &e))?;
    if response.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(RemoteBackup::Missing);
    }
    if validator.is_some() && response.status() == reqwest::StatusCode::NOT_MODIFIED {
        return Ok(RemoteBackup::Unchanged);
    }
    let etag = response
        .headers()
        .get(reqwest::header::ETAG)
        .and_then(|s| s.to_str().ok())
        .map(str::to_owned);
    if !response.status().is_success() {
        return Err(format!(
            "WebDAV download failed: HTTP {}",
            response.status()
        ));
    }
    let limit = crate::desktop_sync::MAX_BACKUP_BYTES;
    if response.content_length().is_some_and(|n| n > limit as u64) {
        return Err("cloud backup exceeds the 20 MiB limit".into());
    }
    let mut encrypted = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|e| describe_request_error("WebDAV download interrupted", &e))?
    {
        if chunk.len() > limit.saturating_sub(encrypted.len()) {
            return Err("cloud backup exceeds the 20 MiB limit".into());
        }
        encrypted.extend_from_slice(&chunk);
    }
    Ok(RemoteBackup::Found(encrypted, etag))
}
async fn decode_remote(
    password: String,
    encrypted: Vec<u8>,
) -> Result<(Vec<u8>, Snapshot), String> {
    let password = zeroize::Zeroizing::new(password);
    tokio::task::spawn_blocking(move || {
        let snapshot = crate::desktop_sync::decode(&password, &encrypted)
            .map_err(|e| format!("Invalid cloud backup: {e:#}"))?;
        Ok((encrypted, snapshot))
    })
    .await
    .map_err(|e| e.to_string())?
}

pub(crate) async fn recover_desktop_backup(
    config: &WebDavSyncConfig,
    output: Option<PathBuf>,
) -> Result<WebDavRecoveryResult, String> {
    let expected = if output.is_none() {
        Some(crate::webdav_sync::current_portable_config_digest().map_err(|e| e.to_string())?)
    } else {
        None
    };
    let (encrypted, snapshot) = fetch_desktop_backup(config).await?;
    let target_config = config.clone();
    let config_root = config_dir()
        .map_err(|e| e.to_string())?
        .canonicalize()
        .map_err(|e| e.to_string())?;
    tokio::task::spawn_blocking(move || {
        let file_count = snapshot.file_count();
        if let Some(path) = output {
            // Downloads must never overwrite live configuration or the vault.
            let parent = path
                .parent()
                .ok_or("invalid download path")?
                .canonicalize()
                .map_err(|e| e.to_string())?;
            if parent.starts_with(config_root) {
                return Err(
                    "Choose a download location outside the Agent2SSH configuration directory."
                        .into(),
                );
            }
            crate::store::write_private_bytes(&path, &encrypted).map_err(|e| e.to_string())?;
            Ok(WebDavRecoveryResult {
                file_count,
                local_path: Some(path.to_string_lossy().into_owned()),
                backup_id: None,
            })
        } else {
            let backup_id = snapshot
                .restore_checked(expected.as_deref())
                .map_err(|e| format!("{e:#}"))?;
            let _ = context_sync::remember(&target_config, &snapshot, None);
            Ok(WebDavRecoveryResult {
                file_count,
                local_path: None,
                backup_id: Some(backup_id),
            })
        }
    })
    .await
    .map_err(|e| e.to_string())?
}

pub(crate) async fn desktop_recovery_action(
    output: Option<PathBuf>,
) -> Result<WebDavRecoveryResult, String> {
    let _operation = DESKTOP_SYNC_OPERATION.lock().await;
    let config = load_webdav_sync_config_core();
    let action = if output.is_some() {
        "download"
    } else {
        "restore"
    };
    let result = recover_desktop_backup(&config, output).await;
    let status = match &result {
        Ok(_) => {
            let mut status = WebDavSyncStatus::from_config(&config);
            status.last_action = Some(action.into());
            status.last_success = Some(true);
            status.last_sync_at = Some(chrono::Utc::now().to_rfc3339());
            status.last_message = Some(format!("WebDAV {action} completed."));
            status
        }
        Err(error) => webdav_failure_status(&config, action, error.clone()),
    };
    // A status-log failure must not misreport an already completed restore.
    if let Err(error) = save_webdav_sync_status_core(&status) {
        eprintln!("WebDAV status could not be saved: {error}");
    }
    result
}

pub async fn download_webdav_sync(output_path: String) -> Result<WebDavRecoveryResult, String> {
    desktop_recovery_action(Some(PathBuf::from(output_path))).await
}

pub async fn restore_webdav_sync() -> Result<WebDavRecoveryResult, String> {
    desktop_recovery_action(None).await
}

// ── Shared update path and daemon contract API ──────────────────────────────

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DesktopWebDavError {
    /// The confirmed remote destination no longer matches the saved settings.
    TargetChanged,
    Conflict(String),
    CheckFailed(String),
    /// The request or saved configuration is invalid (400).
    Invalid(String),
    /// A credential write/read needs an unlocked vault (409).
    Locked(String),
    /// A downloaded backup is corrupt or cannot be decrypted (400).
    Backup(String),
    /// The WebDAV endpoint could not be reached or answered with an error (502).
    Remote(String),
    /// Local storage failed (500).
    Storage(String),
}

impl std::fmt::Display for DesktopWebDavError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Conflict(message) | Self::CheckFailed(message) => f.write_str(message),
            Self::TargetChanged => f.write_str("WebDAV target changed since confirmation"),
            Self::Invalid(message)
            | Self::Locked(message)
            | Self::Backup(message)
            | Self::Remote(message)
            | Self::Storage(message) => f.write_str(message),
        }
    }
}

impl std::error::Error for DesktopWebDavError {}

/// Fields a client may update. `None` keeps the saved value; an empty secret
/// string also means "keep"; clearing a secret requires the explicit flag.
#[derive(Debug, Clone, Default)]
pub struct WebDavConfigUpdate {
    pub enabled: Option<bool>,
    pub url: Option<String>,
    /// `Some("")` clears the username; `None` keeps it.
    pub username: Option<String>,
    pub remote_path: Option<String>,
    pub password: Option<String>,
    pub clear_password: bool,
    pub sync_password: Option<String>,
    pub clear_sync_password: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct DesktopWebDavStatus {
    pub configured: bool,
    pub enabled: bool,
    pub last_action: Option<String>,
    pub last_success: Option<bool>,
    pub last_message: Option<String>,
    pub last_sync_at: Option<String>,
    pub last_uploaded_bytes: Option<u64>,
    pub last_remote_path: Option<String>,
    pub portable_digest: Option<String>,
    pub sync_state: String,
    pub sync_summary: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sync_effect: Option<SyncEffect>,
}

impl From<WebDavSyncStatus> for DesktopWebDavStatus {
    fn from(status: WebDavSyncStatus) -> Self {
        Self {
            configured: status.configured,
            enabled: status.enabled,
            last_action: status.last_action,
            last_success: status.last_success,
            last_message: status.last_message,
            last_sync_at: status.last_sync_at,
            last_uploaded_bytes: status.last_uploaded_bytes,
            last_remote_path: status.last_remote_path,
            portable_digest: status.portable_digest,
            sync_state: status.sync_state,
            sync_summary: status.sync_summary,
            sync_effect: status.sync_effect,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct DesktopWebDavConfigView {
    pub enabled: bool,
    pub configured: bool,
    pub url: String,
    pub username: Option<String>,
    pub remote_path: String,
    pub password_configured: bool,
    pub sync_password_configured: bool,
    pub status: DesktopWebDavStatus,
}

#[derive(Debug, Clone, Serialize)]
pub struct DesktopWebDavPullResult {
    pub id: String,
    pub path: String,
    pub bytes: u64,
    pub file_count: usize,
    pub remote_path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub comparison: Option<crate::desktop_sync::BackupComparison>,
}

#[derive(Debug, Clone, Serialize)]
pub struct DesktopWebDavRestoreResult {
    pub backup_id: String,
    pub file_count: usize,
    /// `remote` when this request fetched the backup, `download` when it used
    /// a backup previously saved by `/webdav/pull`.
    pub source: String,
    pub download_id: Option<String>,
    pub remote_path: String,
}

fn validate_desktop_url(url: &str) -> Result<(), DesktopWebDavError> {
    let parsed = reqwest::Url::parse(url)
        .map_err(|error| DesktopWebDavError::Invalid(format!("invalid WebDAV URL: {error}")))?;
    match parsed.scheme() {
        "http" | "https" => {}
        other => {
            return Err(DesktopWebDavError::Invalid(format!(
                "WebDAV URL must use http or https scheme, got '{other}'"
            )))
        }
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(DesktopWebDavError::Invalid(
            "WebDAV URL must not contain embedded credentials; use username/password fields"
                .to_string(),
        ));
    }
    if parsed.query().is_some() {
        return Err(DesktopWebDavError::Invalid(
            "WebDAV URL must not contain a query string".to_string(),
        ));
    }
    Ok(())
}

enum SecretOp {
    Store(&'static str, String),
    Delete(&'static str),
}

impl SecretOp {
    fn account(&self) -> &'static str {
        match self {
            Self::Store(account, _) | Self::Delete(account) => account,
        }
    }
}

fn apply_secret_op(op: &SecretOp) -> Result<(), DesktopWebDavError> {
    let result = match op {
        SecretOp::Store(account, value) => {
            let value = zeroize::Zeroizing::new(value.clone());
            secrets::store_secret(account, &value)
        }
        SecretOp::Delete(_) if !secrets::is_initialized() => Ok(()),
        SecretOp::Delete(account) => secrets::delete_secret(account),
    };
    result.map_err(|error| {
        let message = error.to_string();
        if message.to_ascii_lowercase().contains("locked") {
            DesktopWebDavError::Locked(message)
        } else {
            DesktopWebDavError::Storage(message)
        }
    })
}

fn update_config_core(update: WebDavConfigUpdate) -> Result<WebDavSyncConfig, DesktopWebDavError> {
    let existing = load_webdav_sync_config_core();
    let replacement_password = normalize_optional_field(update.password);
    let replacement_sync = update.sync_password.filter(|value| !value.is_empty());
    if update.clear_password && replacement_password.is_some() {
        return Err(DesktopWebDavError::Invalid(
            "clear_password cannot be combined with a replacement password".to_string(),
        ));
    }
    if update.clear_sync_password && replacement_sync.is_some() {
        return Err(DesktopWebDavError::Invalid(
            "clear_sync_password cannot be combined with a replacement sync_password".to_string(),
        ));
    }

    let next_enabled = update.enabled.unwrap_or(existing.enabled);
    let next_url = update
        .url
        .map(|url| url.trim().trim_end_matches('/').to_string())
        .unwrap_or_else(|| existing.url.clone());
    let next_username = match update.username {
        Some(username) => normalize_optional_field(Some(username)),
        None => existing.username.clone(),
    };
    let next_remote_path = update
        .remote_path
        .map(|path| normalize_remote_path(&path))
        .unwrap_or_else(|| existing.remote_path.clone());

    let mut operations: Vec<SecretOp> = Vec::new();
    let vault_has_http = secrets::secret_exists(DESKTOP_HTTP_PASSWORD_ACCOUNT);
    let legacy_password = existing
        .password
        .clone()
        .filter(|value| !value.trim().is_empty());
    if let Some(password) = replacement_password {
        operations.push(SecretOp::Store(DESKTOP_HTTP_PASSWORD_ACCOUNT, password));
    } else if update.clear_password {
        operations.push(SecretOp::Delete(DESKTOP_HTTP_PASSWORD_ACCOUNT));
    } else if !vault_has_http {
        if let Some(legacy) = legacy_password {
            // Migrate a plaintext legacy password into the vault on the next
            // save that changes this config; the file must stop carrying it.
            operations.push(SecretOp::Store(DESKTOP_HTTP_PASSWORD_ACCOUNT, legacy));
        }
    }
    if let Some(password) = replacement_sync {
        operations.push(SecretOp::Store(DESKTOP_SYNC_PASSWORD_ACCOUNT, password));
    } else if update.clear_sync_password {
        operations.push(SecretOp::Delete(DESKTOP_SYNC_PASSWORD_ACCOUNT));
    }

    let sync_configured_after = match &operations {
        ops if ops
            .iter()
            .any(|op| op.account() == DESKTOP_SYNC_PASSWORD_ACCOUNT) =>
        {
            ops.iter()
                .rev()
                .find(|op| op.account() == DESKTOP_SYNC_PASSWORD_ACCOUNT)
                .is_some_and(|op| matches!(op, SecretOp::Store(_, _)))
        }
        _ => secrets::secret_exists(DESKTOP_SYNC_PASSWORD_ACCOUNT),
    };

    let next = WebDavSyncConfig {
        enabled: next_enabled,
        url: next_url,
        username: next_username,
        password: None,
        remote_path: next_remote_path,
    };
    if next.enabled {
        require_webdav_config(&next, false).map_err(DesktopWebDavError::Invalid)?;
        validate_desktop_url(&next.url)?;
        if !sync_configured_after {
            return Err(DesktopWebDavError::Invalid(
                "Set a sync encryption password before enabling WebDAV sync.".to_string(),
            ));
        }
    } else {
        validate_remote_path(&next.remote_path).map_err(DesktopWebDavError::Invalid)?;
        if !next.url.trim().is_empty() {
            validate_desktop_url(&next.url)?;
        }
    }

    // The WebDAV credentials share secrets.enc with host credentials. Recover
    // any pending pair before a vault write can change its ciphertext hash.
    let _hosts_guard = (!operations.is_empty())
        .then(crate::store::store_write_lock)
        .transpose()
        .map_err(|error| DesktopWebDavError::Storage(error.to_string()))?;
    if !operations.is_empty() && !secrets::can_store_credentials() {
        return Err(DesktopWebDavError::Locked(
            "credential store is locked; unlock it before saving WebDAV credentials".to_string(),
        ));
    }

    // Remember previous vault values so a failed save can be rolled back.
    let mut originals: Vec<(&'static str, Option<String>)> = Vec::new();
    for op in &operations {
        let account = op.account();
        if !originals.iter().any(|(seen, _)| *seen == account) {
            originals.push((account, secrets::get_secret(account)));
        }
    }
    let mut applied: Vec<&SecretOp> = Vec::new();
    for op in &operations {
        if let Err(error) = apply_secret_op(op) {
            for done in applied.iter().rev() {
                rollback_secret(done.account(), &originals);
            }
            return Err(error);
        }
        applied.push(op);
    }
    if let Err(error) = save_webdav_sync_config_core(&next) {
        for op in applied.iter().rev() {
            rollback_secret(op.account(), &originals);
        }
        return Err(DesktopWebDavError::Storage(format!(
            "failed to save WebDAV config: {error}"
        )));
    }
    // Status captures a new, coherent snapshot and acquires .hosts.lock.
    drop(_hosts_guard);
    let mut status = load_webdav_sync_status_core(&next);
    status.configured = next.configured();
    status.enabled = next.enabled;
    if status.last_remote_path.is_none() {
        status.last_remote_path = Some(next.remote_path.clone());
    }
    let _ = save_webdav_sync_status_core(&status);
    Ok(next)
}

fn rollback_secret(account: &str, originals: &[(&'static str, Option<String>)]) {
    let Some((_, previous)) = originals.iter().find(|(seen, _)| *seen == account) else {
        return;
    };
    match previous {
        Some(value) => {
            let _ = secrets::store_secret(account, value);
        }
        None => {
            let _ = secrets::delete_secret(account);
        }
    }
}

// Tauri command backing store: keeps the historical signature/error type.
pub fn set_webdav_sync_config(
    config: WebDavSyncSaveRequest,
) -> Result<WebDavSyncConfigView, String> {
    let next = update_config_core(WebDavConfigUpdate {
        enabled: Some(config.enabled),
        url: Some(config.url),
        username: Some(config.username.unwrap_or_default()),
        remote_path: Some(config.remote_path),
        password: config.password,
        clear_password: config.clear_password,
        sync_password: config.sync_password,
        clear_sync_password: config.clear_sync_password,
    })
    .map_err(|error| error.to_string())?;
    Ok(next.view())
}

fn desktop_config_view_from(config: &WebDavSyncConfig) -> DesktopWebDavConfigView {
    let view = config.view();
    let status = load_webdav_sync_status_core(config);
    DesktopWebDavConfigView {
        enabled: view.enabled,
        configured: config.configured(),
        url: view.url,
        username: view.username,
        remote_path: view.remote_path,
        password_configured: view.password_configured,
        sync_password_configured: view.sync_password_configured,
        status: status.into(),
    }
}

pub fn desktop_config_view() -> DesktopWebDavConfigView {
    desktop_config_view_from(&load_webdav_sync_config_core())
}

pub fn desktop_apply_config_update(
    update: WebDavConfigUpdate,
) -> Result<DesktopWebDavConfigView, DesktopWebDavError> {
    let next = update_config_core(update)?;
    Ok(desktop_config_view_from(&next))
}

fn classify_config_error(message: String) -> DesktopWebDavError {
    if message.starts_with("WebDAV preflight failed:") {
        return DesktopWebDavError::CheckFailed(message);
    }
    if message.starts_with("sync conflict:") {
        return DesktopWebDavError::Conflict(message);
    }
    let lower = message.to_ascii_lowercase();
    if lower.contains("locked") {
        return DesktopWebDavError::Locked(message);
    }
    if message.contains("Invalid cloud backup") || message.contains("cloud backup exceeds") {
        return DesktopWebDavError::Backup(message);
    }
    if message.starts_with("WebDAV URL")
        || message.starts_with("WebDAV remote path")
        || message.starts_with("WebDAV sync is disabled")
        || message.starts_with("Set a sync encryption password")
    {
        return DesktopWebDavError::Invalid(message);
    }
    DesktopWebDavError::Remote(message)
}

fn save_status_success(
    config: &WebDavSyncConfig,
    mut status: WebDavSyncStatus,
) -> WebDavSyncStatus {
    status.configured = config.configured();
    status.enabled = config.enabled;
    let _ = save_webdav_sync_status_core(&status);
    status
}

fn save_status_failure(config: &WebDavSyncConfig, action: &str, message: &str) {
    let status = webdav_failure_status(config, action, message.to_string());
    let _ = save_webdav_sync_status_core(&status);
}

pub async fn desktop_test_connection(
    expected: Option<&ExpectedWebDavTarget>,
) -> Result<DesktopWebDavStatus, DesktopWebDavError> {
    let _operation = DESKTOP_SYNC_OPERATION.lock().await;
    let config = confirmed_config(expected)?;
    match test_webdav_sync_inner(&config).await {
        Ok(status) => Ok(save_status_success(&config, status).into()),
        Err(message) => {
            save_status_failure(&config, "test", &message);
            Err(classify_config_error(message))
        }
    }
}

/// Public destination fields only. Never send a password back for comparison.
#[derive(Debug, Deserialize)]
pub struct ExpectedWebDavTarget {
    url: String,
    username: String,
    remote_path: String,
    enabled: bool,
}

/// Compare and use the same settings snapshot, after acquiring the operation
/// lock. Legacy clients can omit the precondition.
fn confirmed_config(
    expected: Option<&ExpectedWebDavTarget>,
) -> Result<WebDavSyncConfig, DesktopWebDavError> {
    let config = load_webdav_sync_config_core();
    if let Some(target) = expected {
        if config.url != target.url
            || config.username.as_deref().unwrap_or_default() != target.username
            || config.remote_path != target.remote_path
            || config.enabled != target.enabled
        {
            return Err(DesktopWebDavError::TargetChanged);
        }
    }
    Ok(config)
}

pub async fn desktop_push(
    expected: Option<&ExpectedWebDavTarget>,
) -> Result<DesktopWebDavStatus, DesktopWebDavError> {
    desktop_upload(expected, false).await
}

pub async fn desktop_upload(
    expected: Option<&ExpectedWebDavTarget>,
    automatic: bool,
) -> Result<DesktopWebDavStatus, DesktopWebDavError> {
    if automatic && expected.is_none() {
        return Err(DesktopWebDavError::TargetChanged);
    }
    let _operation = DESKTOP_SYNC_OPERATION.lock().await;
    let config = confirmed_config(expected)?;
    match upload(&config, automatic).await {
        Ok(status) => Ok(save_status_success(&config, status).into()),
        Err(message) => {
            save_status_failure(&config, "upload", &message);
            Err(classify_config_error(message))
        }
    }
}

fn downloads_dir() -> Result<PathBuf, DesktopWebDavError> {
    let dir = config_dir()
        .map_err(|error| DesktopWebDavError::Storage(error.to_string()))?
        .join(DESKTOP_SYNC_DOWNLOAD_DIR);
    fs::create_dir_all(&dir).map_err(|error| DesktopWebDavError::Storage(error.to_string()))?;
    Ok(dir)
}

fn validate_download_id(id: &str) -> Result<(), DesktopWebDavError> {
    if id.is_empty()
        || id.len() > 128
        || id.contains(['/', '\\'])
        || id.contains("..")
        || !id
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
    {
        return Err(DesktopWebDavError::Invalid(
            "invalid download_id; expected an id returned by POST /webdav/pull".to_string(),
        ));
    }
    Ok(())
}

pub async fn desktop_pull(
    expected: Option<&ExpectedWebDavTarget>,
) -> Result<DesktopWebDavPullResult, DesktopWebDavError> {
    let _operation = DESKTOP_SYNC_OPERATION.lock().await;
    let config = confirmed_config(expected)?;
    let (encrypted, snapshot) = match fetch_desktop_backup(&config).await {
        Ok(value) => value,
        Err(message) => {
            save_status_failure(&config, "download", &message);
            let error = classify_config_error(message);
            return Err(match error {
                DesktopWebDavError::Invalid(message)
                    if message.contains("Invalid cloud backup") =>
                {
                    DesktopWebDavError::Backup(message)
                }
                other => other,
            });
        }
    };
    let file_count = snapshot.file_count();
    // A failed local read must not prevent downloading a known-good recovery copy.
    let comparison = tokio::task::spawn_blocking(move || {
        Snapshot::capture()
            .and_then(|local| local.compare_with(&snapshot))
            .ok()
    })
    .await
    .ok()
    .flatten();
    let dir = downloads_dir()?;
    let suffix = uuid::Uuid::new_v4().simple().to_string();
    let id = format!(
        "download-{}-{}",
        Utc::now().format("%Y%m%dT%H%M%SZ"),
        &suffix[..8]
    );
    let path = dir.join(format!("{id}.backup"));
    write_private_bytes(&path, &encrypted)
        .map_err(|error| DesktopWebDavError::Storage(error.to_string()))?;
    let status = WebDavSyncStatus {
        configured: config.configured(),
        enabled: config.enabled,
        last_action: Some("download".to_string()),
        sync_effect: None,
        last_success: Some(true),
        last_message: Some(format!(
            "Downloaded {file_count} configuration files from WebDAV (backup {id})."
        )),
        last_sync_at: Some(Utc::now().to_rfc3339()),
        last_uploaded_bytes: None,
        last_remote_path: Some(config.remote_path.clone()),
        portable_digest: portable_sync_summary().0,
        sync_state: portable_sync_summary().1,
        sync_summary: portable_sync_summary().2,
    };
    let _ = save_status_success(&config, status);
    Ok(DesktopWebDavPullResult {
        id,
        path: path.display().to_string(),
        bytes: encrypted.len() as u64,
        file_count,
        remote_path: config.remote_path,
        comparison,
    })
}

fn decode_downloaded_backup(
    password: &str,
    encrypted: &[u8],
) -> Result<Snapshot, DesktopWebDavError> {
    crate::desktop_sync::decode(password, encrypted)
        .map_err(|error| DesktopWebDavError::Backup(format!("Invalid cloud backup: {error:#}")))
}

pub async fn desktop_restore(
    download_id: Option<&str>,
    expected: Option<&ExpectedWebDavTarget>,
) -> Result<DesktopWebDavRestoreResult, DesktopWebDavError> {
    let _operation = DESKTOP_SYNC_OPERATION.lock().await;
    let config = confirmed_config(expected)?;
    let expected_digest = crate::webdav_sync::current_portable_config_digest()
        .map_err(|e| DesktopWebDavError::Storage(e.to_string()))?;
    let (snapshot, source, used_download) = if let Some(id) = download_id {
        validate_download_id(id)?;
        let path = downloads_dir()?.join(format!("{id}.backup"));
        let encrypted = fs::read(&path).map_err(|error| {
            DesktopWebDavError::Invalid(format!("download '{id}' is not available: {error}"))
        })?;
        let password = match sync_password_for("restoring") {
            Ok(password) => password,
            Err(message) => {
                save_status_failure(&config, "restore", &message);
                return Err(classify_config_error(message));
            }
        };
        let password = zeroize::Zeroizing::new(password);
        let snapshot =
            tokio::task::spawn_blocking(move || decode_downloaded_backup(&password, &encrypted))
                .await
                .map_err(|error| DesktopWebDavError::Storage(error.to_string()))??;
        (snapshot, "download".to_string(), Some(id.to_string()))
    } else {
        let (_, snapshot) = match fetch_desktop_backup(&config).await {
            Ok(value) => value,
            Err(message) => {
                save_status_failure(&config, "restore", &message);
                let error = classify_config_error(message);
                return Err(match error {
                    DesktopWebDavError::Invalid(message)
                        if message.contains("Invalid cloud backup") =>
                    {
                        DesktopWebDavError::Backup(message)
                    }
                    other => other,
                });
            }
        };
        (snapshot, "remote".to_string(), None)
    };
    let file_count = snapshot.file_count();
    let config_for_status = config.clone();
    let target_config = config.clone();
    let restored = tokio::task::spawn_blocking(move || {
        let id = snapshot.restore_checked(Some(&expected_digest))?;
        if let Err(e) = context_sync::remember(&target_config, &snapshot, None) {
            eprintln!("Could not record WebDAV restore baseline: {e}");
        }
        Ok::<_, anyhow::Error>(id)
    })
    .await
    .map_err(|error| DesktopWebDavError::Storage(error.to_string()))?;
    let backup_id = match restored {
        Ok(backup_id) => backup_id,
        Err(error) => {
            let message = format!("{error:#}");
            save_status_failure(&config_for_status, "restore", &message);
            if message.starts_with("sync conflict:") {
                return Err(DesktopWebDavError::Conflict(message));
            }
            return Err(DesktopWebDavError::Storage(message));
        }
    };
    let status = WebDavSyncStatus {
        configured: config.configured(),
        enabled: config.enabled,
        last_action: Some("restore".to_string()),
        sync_effect: None,
        last_success: Some(true),
        last_message: Some(format!(
            "Restored {file_count} configuration files from WebDAV ({source})."
        )),
        last_sync_at: Some(Utc::now().to_rfc3339()),
        last_uploaded_bytes: None,
        last_remote_path: Some(config.remote_path.clone()),
        portable_digest: portable_sync_summary().0,
        sync_state: portable_sync_summary().1,
        sync_summary: portable_sync_summary().2,
    };
    let _ = save_status_success(&config, status);
    Ok(DesktopWebDavRestoreResult {
        backup_id,
        file_count,
        source,
        download_id: used_download,
        remote_path: config.remote_path,
    })
}

// Dataset V2 uses its own saved settings and target-scoped credential slots.
use crate::webdav_v2::{
    contract::{ContractError as DatasetError, ExpectedTarget as DatasetTarget, ServiceInstanceId},
    coordinator::{TargetSecrets, TargetSource},
};
use sha2::{Digest, Sha256};
use std::path::Path;
use zeroize::Zeroizing;

const DATASET_SETTINGS_FILE: &str = "webdav_v2.json";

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
    match fs::read(root.join(DESKTOP_SYNC_CONFIG_FILE)) {
        Ok(raw) => {
            let old: WebDavSyncConfig =
                serde_json::from_slice(&raw).map_err(|_| DatasetError::InvalidRequest)?;
            if old.configured() {
                let old = webdav_target_url(&old).map_err(|_| DatasetError::InvalidRequest)?;
                if url_contains(&dataset, &old) || url_contains(&old, &dataset) {
                    return Err(DatasetError::TargetChanged);
                }
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => return Err(DatasetError::LocalRecoveryRequired),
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

fn ensure_legacy_upload_isolated(config: &WebDavSyncConfig) -> Result<(), String> {
    let root = config_dir().map_err(|error| error.to_string())?;
    let Ok(dataset) = DatasetConfig::load(&root)
        .and_then(|saved| saved.target("local", ServiceInstanceId::new()))
    else {
        return Ok(());
    };
    let legacy = webdav_target_url(config)?;
    let head = reqwest::Url::parse(&dataset.url)
        .and_then(|base| base.join(&dataset.remote_path))
        .and_then(|head| head.join("./"))
        .map_err(|_| "invalid dataset V2 URL".to_owned())?;
    if url_contains(&head, &legacy) || url_contains(&legacy, &head) {
        return Err("WebDAV V1 upload overlaps the saved dataset V2 collection".to_owned());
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
pub(crate) fn ensure_cli_upload_isolated(url: &str) -> anyhow::Result<()> {
    let Ok(saved) = DatasetConfig::load(&config_dir()?)
        .and_then(|v| v.target("local", ServiceInstanceId::new()))
    else {
        return Ok(());
    };
    let collection = reqwest::Url::parse(&saved.url)?
        .join(&saved.remote_path)?
        .join("./")?;
    let legacy = dataset_base(url)?;
    if url_contains(&collection, &legacy)
        || ["files/", "versions/", "sync_version.json"]
            .iter()
            .any(|suffix| {
                legacy
                    .join(suffix)
                    .is_ok_and(|old| url_contains(&old, &collection))
            })
    {
        anyhow::bail!("WebDAV CLI upload overlaps the saved dataset V2 collection");
    }
    Ok(())
}

/// Read only an existing V1 download through its original validation path.
pub(crate) fn legacy_dataset_download(
    id: &str,
) -> Result<(Vec<u8>, zeroize::Zeroizing<String>), crate::webdav_v2::contract::ContractError> {
    use crate::webdav_v2::contract::ContractError as Error;
    validate_download_id(id).map_err(|_| Error::InvalidRequest)?;
    let dir = downloads_dir().map_err(|_| Error::LocalRecoveryRequired)?;
    let path = dir.join(format!("{id}.backup"));
    let meta = fs::symlink_metadata(&path).map_err(|_| Error::OperationNotFound)?;
    if !meta.is_file() || meta.len() > crate::desktop_sync::MAX_BACKUP_BYTES as u64 {
        return Err(Error::InvalidPackage);
    }
    let pass = zeroize::Zeroizing::new(
        sync_password_for("migration").map_err(|_| Error::NeedsCredentials)?,
    );
    Ok((fs::read(path).map_err(|_| Error::OperationNotFound)?, pass))
}
