use crate::host_context::identity::portable;
use anyhow::{anyhow, Context, Result};
use chrono::{DateTime, Utc};
use reqwest::{Client, Method, RequestBuilder, StatusCode};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs,
    future::Future,
    path::{Path, PathBuf},
};

use crate::store::{
    config_dir, ensure_config_dir, hosts_file_lock, lock_config_file, restrict_file_to_owner,
    write_private_bytes, FileLockGuard,
};

const SYNC_VERSION_FILE: &str = "sync_version.json";
const BACKUP_DIR: &str = "backups";
const REMOTE_FILES_DIR: &str = "files";
const REMOTE_VERSIONS_DIR: &str = "versions";
const SYNC_MARKER_CLIENT_VERSION: &str = "redacted";
const CURRENT_SYNC_SCHEMA: u32 = 2;

/// Files that are safe and useful to move across machines.
///
/// This intentionally excludes local SSH trust state, daemon tokens, audit/log
/// data, private SSH keys, remote daemon token registries, and — by explicit
/// product decision — the credential and local-only state files
/// `secrets.enc`, `snippets.json`, and `approval_policies.toml`.
///
/// This is the **single** portable-configuration file list for the whole crate:
/// the desktop JSON-blob WebDAV sync in `tauri_commands.rs` previously kept a
/// second, already-diverged copy (`WEBDAV_SYNC_FILES`); it now reads this one.
pub const SYNCABLE_FILES: &[&str] = &[
    "hosts.json",
    "playbooks.toml",
    "risk_rules.toml",
    "policy.toml",
    "policy.json",
    "execution_limits.toml",
    "anomaly.toml",
    "webhook.toml",
    "app_preferences.json",
];

/// Names an **older remote marker** may still list but that are never applied to
/// the local config dir.
///
/// `known_hosts.json` was never syncable. `secrets.enc`, `snippets.json` and
/// `approval_policies.toml` were dropped from the sync set when the desktop and
/// CLI/daemon file lists converged on [`SYNCABLE_FILES`], so markers written by
/// an older build still reference them. A pull tolerates and *skips* these names
/// — the contract `known_hosts.json` has had since 0.3.0 — instead of failing.
const LEGACY_UNSYNCABLE_REMOTE_FILES: &[&str] = &[
    "known_hosts.json",
    "secrets.enc",
    "snippets.json",
    "approval_policies.toml",
];

fn is_legacy_unsyncable_remote_file(path: &str) -> bool {
    LEGACY_UNSYNCABLE_REMOTE_FILES.contains(&path)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WebDavSyncFile {
    pub path: String,
    pub bytes: u64,
    pub sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WebDavSyncMarker {
    pub schema_version: u32,
    pub global_version: u64,
    pub sync_id: String,
    pub updated_at: DateTime<Utc>,
    pub app_version: String,
    pub direction: String,
    pub files: Vec<WebDavSyncFile>,
    /// Stable digest of the portable configuration represented by `files`.
    /// Older markers did not include this field; their digest is derived from
    /// the file manifest when read.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub digest: Option<String>,
    /// Prefix for immutable version objects. Schema v1 omitted this and used
    /// the mutable `files/` directory.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub object_prefix: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct WebDavSyncResult {
    pub direction: String,
    pub global_version: u64,
    pub sync_id: String,
    pub files: Vec<WebDavSyncFile>,
    pub backup_path: String,
    pub marker_path: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct WebDavSyncStatus {
    pub local: Option<WebDavSyncMarker>,
    pub remote: Option<WebDavSyncMarker>,
    pub state: SyncState,
    pub local_digest: Option<String>,
    pub remote_digest: Option<String>,
    pub base_digest: Option<String>,
    pub summary: String,
    pub metadata_error: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyncState {
    InSync,
    LocalAhead,
    RemoteAhead,
    Diverged,
    Unknown,
}

#[derive(Clone, Default)]
pub struct WebDavSyncOptions {
    pub url: Option<String>,
    pub username: Option<String>,
    pub password: Option<String>,
    pub password_env: Option<String>,
    pub config_path: Option<PathBuf>,
    /// Password for encrypting the sync backup before upload.
    /// If set, each file is encrypted with AES-256-GCM before being
    /// sent to the WebDAV server, and decrypted after download.
    /// Uploads require a non-empty password (directly or via the environment);
    /// there is no plaintext upload fallback.
    pub sync_password: Option<String>,
    pub sync_password_env: Option<String>,
    /// Explicitly allow overwriting configuration when the remote and local
    /// sides no longer share the same last-applied digest.
    pub force: bool,
}

/// Mask secret fields in Debug output to prevent credential leakage.
fn mask_secret(s: &Option<String>) -> &'static str {
    if s.as_ref().map(|v| !v.is_empty()).unwrap_or(false) {
        "***"
    } else {
        "None"
    }
}

impl std::fmt::Debug for WebDavSyncOptions {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WebDavSyncOptions")
            .field("url", &self.url)
            .field("username", &self.username)
            .field("password", &mask_secret(&self.password))
            .field("password_env", &self.password_env)
            .field("config_path", &self.config_path)
            .field("sync_password", &mask_secret(&self.sync_password))
            .field("sync_password_env", &self.sync_password_env)
            .field("force", &self.force)
            .finish()
    }
}

#[derive(Clone, Deserialize, Default)]
struct WebDavConfigFile {
    url: Option<String>,
    username: Option<String>,
    password: Option<String>,
    password_env: Option<String>,
    #[serde(default)]
    sync_password: Option<String>,
    #[serde(default)]
    sync_password_env: Option<String>,
}

impl std::fmt::Debug for WebDavConfigFile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WebDavConfigFile")
            .field("url", &self.url)
            .field("username", &self.username)
            .field("password", &mask_secret(&self.password))
            .field("password_env", &self.password_env)
            .field("sync_password", &mask_secret(&self.sync_password))
            .field("sync_password_env", &self.sync_password_env)
            .finish()
    }
}

#[derive(Clone)]
struct ResolvedWebDavConfig {
    url: String,
    username: Option<String>,
    password: Option<String>,
    sync_password: Option<String>,
}

impl std::fmt::Debug for ResolvedWebDavConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ResolvedWebDavConfig")
            .field("url", &self.url)
            .field("username", &self.username)
            .field("password", &mask_secret(&self.password))
            .field("sync_password", &mask_secret(&self.sync_password))
            .finish()
    }
}

#[derive(Debug, Clone)]
pub struct RemoteObject {
    pub bytes: Vec<u8>,
    /// Opaque backend version (an ETag for WebDAV).
    pub version: Option<String>,
}

#[derive(Debug, Clone)]
pub enum RemoteWriteCondition {
    Any,
    Missing,
    Version(String),
}

/// Transport boundary for portable configuration synchronization. The sync
/// algorithm deliberately knows nothing about WebDAV URLs or authentication,
/// which makes additional backends and deterministic conflict tests possible.
pub trait SyncRemote {
    fn ensure_layout(&self) -> impl Future<Output = Result<()>> + Send;
    fn read(&self, path: &str) -> impl Future<Output = Result<Option<RemoteObject>>> + Send;
    fn write(
        &self,
        path: &str,
        bytes: Vec<u8>,
        condition: RemoteWriteCondition,
    ) -> impl Future<Output = Result<()>> + Send;
}

fn default_config_path() -> Result<PathBuf> {
    Ok(config_dir()?.join("webdav.toml"))
}

fn load_config_file(path: Option<&Path>) -> Result<WebDavConfigFile> {
    let path = match path {
        Some(path) => path.to_path_buf(),
        None => default_config_path()?,
    };
    if !path.exists() {
        return Ok(WebDavConfigFile::default());
    }
    let raw = fs::read_to_string(&path)
        .with_context(|| format!("failed to read WebDAV config {}", path.display()))?;
    toml::from_str(&raw).with_context(|| format!("failed to parse {}", path.display()))
}

fn resolve_config(options: &WebDavSyncOptions) -> Result<ResolvedWebDavConfig> {
    let file = load_config_file(options.config_path.as_deref())?;
    let url = options
        .url
        .clone()
        .or_else(|| std::env::var("AGENT2SSH_WEBDAV_URL").ok())
        .or(file.url)
        .filter(|value| !value.trim().is_empty())
        .ok_or_else(|| anyhow!("WebDAV URL is required (--url or AGENT2SSH_WEBDAV_URL)"))?;
    // Finding 7: validate URL scheme and reject embedded userinfo/query.
    validate_webdav_url(&url)?;
    let username = options
        .username
        .clone()
        .or_else(|| std::env::var("AGENT2SSH_WEBDAV_USERNAME").ok())
        .or(file.username)
        .filter(|value| !value.trim().is_empty());
    let password_env = options
        .password_env
        .clone()
        .or(file.password_env)
        .filter(|value| !value.trim().is_empty());
    let password = options
        .password
        .clone()
        .or_else(|| std::env::var("AGENT2SSH_WEBDAV_PASSWORD").ok())
        .or(file.password)
        .or_else(|| password_env.and_then(|name| std::env::var(name).ok()))
        .filter(|value| !value.is_empty());

    let sync_password_env = options
        .sync_password_env
        .clone()
        .or(file.sync_password_env)
        .filter(|value| !value.trim().is_empty());
    let sync_password = options
        .sync_password
        .clone()
        .or_else(|| std::env::var("AGENT2SSH_SYNC_PASSWORD").ok())
        .or(file.sync_password)
        .or_else(|| sync_password_env.and_then(|name| std::env::var(name).ok()))
        .filter(|value| !value.is_empty());

    Ok(ResolvedWebDavConfig {
        url: url.trim_end_matches('/').to_string(),
        username,
        password,
        sync_password,
    })
}

/// Finding 7: Validate WebDAV URL — must be https/http, no embedded userinfo or query string.
///
/// Plain-http is rejected by default because Basic Auth credentials would be
/// transmitted in cleartext. Set `AGENT2SSH_ALLOW_HTTP_WEBDAV=1` to explicitly
/// opt into plain-http (e.g. a trusted LAN WebDAV server).
fn validate_webdav_url(url: &str) -> Result<()> {
    let lower = url.to_ascii_lowercase();
    let scheme_end = lower.find("://").ok_or_else(|| {
        anyhow!("invalid WebDAV URL: missing scheme (expected http:// or https://): {url}")
    })?;
    let scheme = &lower[..scheme_end];
    match scheme {
        "https" => {}
        "http" => {
            let allow = std::env::var("AGENT2SSH_ALLOW_HTTP_WEBDAV").is_ok_and(|v| v == "1");
            if !allow {
                return Err(anyhow!(
                    "WebDAV URL uses plain http, which transmits credentials in cleartext; \
                     use https, or set AGENT2SSH_ALLOW_HTTP_WEBDAV=1 to explicitly allow plain-http"
                ));
            }
        }
        s => {
            return Err(anyhow!(
                "WebDAV URL must use http or https scheme, got '{s}'"
            ))
        }
    }
    // Check for embedded userinfo: anything between scheme:// and the next / should not contain @
    let after_scheme = &url[scheme_end + 3..];
    let authority_end = after_scheme.find('/').unwrap_or(after_scheme.len());
    let authority = &after_scheme[..authority_end];
    if authority.contains('@') {
        return Err(anyhow!(
            "WebDAV URL must not contain embedded credentials (userinfo); use --username/--password instead"
        ));
    }
    // Reject query strings
    if url.contains('?') {
        return Err(anyhow!(
            "WebDAV URL must not contain a query string; got: {url}"
        ));
    }
    Ok(())
}

/// Finding 9 + 23: HTTP client with User-Agent header and 30s timeout.
fn client() -> Result<Client> {
    Client::builder()
        .timeout(std::time::Duration::from_secs(30))
        .user_agent(concat!(
            "agent2ssh/",
            env!("CARGO_PKG_VERSION"),
            " (WebDAV sync)"
        ))
        .build()
        .context("failed to build WebDAV HTTP client")
}

fn join_url(base: &str, child: &str) -> String {
    format!(
        "{}/{}",
        base.trim_end_matches('/'),
        child.trim_start_matches('/')
    )
}

fn with_auth(request: RequestBuilder, config: &ResolvedWebDavConfig) -> RequestBuilder {
    match (&config.username, &config.password) {
        (Some(username), password) => request.basic_auth(username, password.clone()),
        _ => request,
    }
}

/// Finding 8: Truncate error response body to 2KB to avoid unbounded error messages.
fn truncate_error_body(body: &str) -> String {
    const MAX_ERROR_BODY: usize = 2048;
    let trimmed = body.trim();
    if trimmed.len() <= MAX_ERROR_BODY {
        trimmed.to_string()
    } else {
        format!(
            "{}...(truncated, {} bytes total)",
            &trimmed[..MAX_ERROR_BODY],
            trimmed.len()
        )
    }
}

/// Finding 10: Classify WebDAV errors into typed categories for better diagnostics.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WebDavErrorKind {
    Timeout,
    Auth,
    Api,
    Network,
}

impl std::fmt::Display for WebDavErrorKind {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            WebDavErrorKind::Timeout => write!(f, "timeout"),
            WebDavErrorKind::Auth => write!(f, "auth"),
            WebDavErrorKind::Api => write!(f, "api"),
            WebDavErrorKind::Network => write!(f, "network"),
        }
    }
}

/// Classify a reqwest error into a typed WebDavErrorKind.
fn classify_reqwest_error(err: &reqwest::Error) -> WebDavErrorKind {
    if err.is_timeout() {
        WebDavErrorKind::Timeout
    } else if err.is_connect() || err.is_request() {
        WebDavErrorKind::Network
    } else {
        WebDavErrorKind::Api
    }
}

/// Classify an HTTP status code into a typed WebDavErrorKind.
fn classify_status(status: StatusCode) -> WebDavErrorKind {
    match status.as_u16() {
        401 | 403 | 407 => WebDavErrorKind::Auth,
        408 | 504 => WebDavErrorKind::Timeout,
        _ => WebDavErrorKind::Api,
    }
}

fn webdav_error(operation: &str, url: &str, status: StatusCode, body: &str) -> anyhow::Error {
    let kind = classify_status(status);
    let truncated = truncate_error_body(body);
    anyhow!("WebDAV {operation} failed for {url}: [{kind}] {status} {truncated}")
}

async fn ensure_collection(
    client: &Client,
    config: &ResolvedWebDavConfig,
    url: &str,
) -> Result<()> {
    let method = Method::from_bytes(b"MKCOL").expect("valid WebDAV method");
    let response = with_auth(client.request(method, url), config)
        .send()
        .await
        .map_err(|e| {
            let kind = classify_reqwest_error(&e);
            anyhow!("WebDAV MKCOL {url} failed ({kind:?}): {e}")
        })?;
    match response.status() {
        status if status.is_success() => Ok(()),
        StatusCode::METHOD_NOT_ALLOWED | StatusCode::CONFLICT => Ok(()),
        status => {
            let body = response.text().await.unwrap_or_default();
            Err(webdav_error("MKCOL", url, status, &body))
        }
    }
}

#[derive(Clone)]
struct WebDavRemote {
    client: Client,
    config: ResolvedWebDavConfig,
}

impl WebDavRemote {
    fn url(&self, path: &str) -> String {
        join_url(&self.config.url, path)
    }
}

impl SyncRemote for WebDavRemote {
    async fn ensure_layout(&self) -> Result<()> {
        ensure_collection(&self.client, &self.config, &self.config.url).await?;
        ensure_collection(&self.client, &self.config, &self.url(REMOTE_FILES_DIR)).await?;
        ensure_collection(&self.client, &self.config, &self.url(REMOTE_VERSIONS_DIR)).await
    }

    async fn read(&self, path: &str) -> Result<Option<RemoteObject>> {
        let url = self.url(path);
        let response = with_auth(self.client.get(url.clone()), &self.config)
            .send()
            .await
            .map_err(|e| {
                let kind = classify_reqwest_error(&e);
                anyhow!("WebDAV GET {url} failed ({kind:?}): {e}")
            })?;
        if response.status() == StatusCode::NOT_FOUND {
            return Ok(None);
        }
        if !response.status().is_success() {
            let status = response.status();
            let body = response.text().await.unwrap_or_default();
            return Err(webdav_error("GET", &url, status, &body));
        }
        let version = response
            .headers()
            .get(reqwest::header::ETAG)
            .and_then(|value| value.to_str().ok())
            .map(str::to_string);
        Ok(Some(RemoteObject {
            bytes: response.bytes().await?.to_vec(),
            version,
        }))
    }

    async fn write(
        &self,
        path: &str,
        bytes: Vec<u8>,
        condition: RemoteWriteCondition,
    ) -> Result<()> {
        crate::desktop_webdav::ensure_cli_upload_isolated(&self.config.url)?;
        let url = self.url(path);
        let mut request = with_auth(self.client.put(url.clone()).body(bytes), &self.config);
        request = match condition {
            RemoteWriteCondition::Any => request,
            RemoteWriteCondition::Missing => request.header(reqwest::header::IF_NONE_MATCH, "*"),
            RemoteWriteCondition::Version(version) => {
                request.header(reqwest::header::IF_MATCH, version)
            }
        };
        let response = request.send().await.map_err(|e| {
            let kind = classify_reqwest_error(&e);
            anyhow!("WebDAV PUT {url} failed ({kind:?}): {e}")
        })?;
        if response.status() == StatusCode::PRECONDITION_FAILED
            || response.status() == StatusCode::CONFLICT
        {
            return Err(anyhow!(
                "sync conflict: remote object changed concurrently while writing {path}"
            ));
        }
        if !response.status().is_success() {
            let status = response.status();
            let body = response.text().await.unwrap_or_default();
            return Err(webdav_error("PUT", &url, status, &body));
        }
        Ok(())
    }
}

async fn get_remote_marker<R: SyncRemote>(
    remote: &R,
) -> Result<Option<(WebDavSyncMarker, Option<String>)>> {
    let Some(object) = remote.read(SYNC_VERSION_FILE).await? else {
        return Ok(None);
    };
    let marker =
        serde_json::from_slice(&object.bytes).context("failed to parse remote sync marker")?;
    validate_marker_schema(&marker)?;
    Ok(Some((marker, object.version)))
}

fn local_marker_path() -> Result<PathBuf> {
    Ok(config_dir()?.join(SYNC_VERSION_FILE))
}

pub fn load_local_sync_marker() -> Result<Option<WebDavSyncMarker>> {
    let path = local_marker_path()?;
    if !path.exists() {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path)
        .with_context(|| format!("failed to read local sync marker {}", path.display()))?;
    serde_json::from_str(&raw).context("failed to parse local sync marker")
}

fn write_local_marker(marker: &WebDavSyncMarker) -> Result<PathBuf> {
    let path = local_marker_path()?;
    let tmp = path.with_extension(format!("json.tmp.{}", std::process::id()));
    fs::write(&tmp, serde_json::to_string_pretty(marker)?)
        .with_context(|| format!("failed to write temp marker {}", tmp.display()))?;
    restrict_file_to_owner(&tmp)?;
    fs::rename(&tmp, &path).with_context(|| format!("failed to replace {}", path.display()))?;
    restrict_file_to_owner(&path)?;
    Ok(path)
}

fn hash_bytes(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hex::encode(hasher.finalize())
}

/// Return a stable, order-independent SHA-256 digest for a portable config
/// manifest. Timestamps, sync ids, and backend metadata are intentionally not
/// included, so identical configuration has the same digest on every device.
pub fn portable_config_digest(files: &[WebDavSyncFile]) -> String {
    let mut ordered = files.to_vec();
    ordered.sort_by(|a, b| a.path.cmp(&b.path));
    let mut hasher = Sha256::new();
    hasher.update(b"agent2ssh-portable-config-v1\0");
    for file in ordered {
        hasher.update(file.path.as_bytes());
        hasher.update(b"\0");
        hasher.update(file.sha256.as_bytes());
        hasher.update(b"\0");
    }
    hex::encode(hasher.finalize())
}

pub fn current_portable_config_digest() -> Result<String> {
    Ok(portable_config_digest(&collect_sync_files()?))
}

pub fn sync_marker_digest(marker: &WebDavSyncMarker) -> String {
    marker
        .digest
        .clone()
        .unwrap_or_else(|| portable_config_digest(&marker.files))
}

fn classify_sync_state(
    local_digest: &str,
    local_marker: Option<&WebDavSyncMarker>,
    remote_marker: Option<&WebDavSyncMarker>,
) -> SyncState {
    let Some(remote) = remote_marker else {
        return SyncState::LocalAhead;
    };
    let remote_digest = sync_marker_digest(remote);
    if remote_digest == local_digest {
        return SyncState::InSync;
    }
    let Some(local) = local_marker else {
        return if local_digest == portable_config_digest(&[]) {
            SyncState::RemoteAhead
        } else {
            SyncState::Unknown
        };
    };
    let base_digest = sync_marker_digest(local);
    if local_digest == base_digest {
        if remote.global_version > local.global_version {
            SyncState::RemoteAhead
        } else {
            // The remote regressed or was replaced at the same version. Do
            // not silently bless either side as newer.
            SyncState::Diverged
        }
    } else if remote_digest == base_digest {
        SyncState::LocalAhead
    } else {
        SyncState::Diverged
    }
}

fn sync_summary(state: SyncState) -> &'static str {
    match state {
        SyncState::InSync => "Local and remote portable configuration are in sync.",
        SyncState::LocalAhead => "Local portable configuration has changes not present remotely.",
        SyncState::RemoteAhead => "Remote portable configuration has changes not applied locally.",
        SyncState::Diverged => "Local and remote portable configuration have diverged.",
        SyncState::Unknown => {
            "Sync relationship is unknown because no trustworthy common metadata is available."
        }
    }
}

/// The caller owns .hosts.lock. Capture once so a concurrent edit cannot
/// change an uploaded object between its digest and its encryption.
pub(crate) fn capture_unlocked(limit: usize) -> Result<Vec<(String, Vec<u8>)>> {
    let dir = config_dir()?;
    let mut contents = Vec::new();
    let mut available = limit;
    for name in SYNCABLE_FILES {
        let path = dir.join(name);
        if !path.is_file() {
            continue;
        }
        if fs::metadata(&path)?.len() > available as u64 {
            anyhow::bail!("cloud backup exceeds the 20 MiB limit");
        }
        let bytes =
            fs::read(&path).with_context(|| format!("failed to read {}", path.display()))?;
        available = available
            .checked_sub(bytes.len())
            .context("cloud backup exceeds the 20 MiB limit")?;
        contents.push((name.to_string(), bytes));
    }
    if let Some(doc) = portable::export()? {
        let bytes = serde_json::to_vec(&doc)?;
        anyhow::ensure!(
            bytes.len() <= available,
            "cloud backup exceeds the 20 MiB limit"
        );
        contents.push((portable::FILE.to_owned(), bytes));
    }
    contents.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(contents)
}

pub(crate) fn manifest(contents: &[(String, Vec<u8>)]) -> Vec<WebDavSyncFile> {
    contents
        .iter()
        .map(|(path, data)| WebDavSyncFile {
            path: path.clone(),
            bytes: data.len() as u64,
            sha256: hash_bytes(data),
        })
        .collect()
}

pub fn collect_sync_files() -> Result<Vec<WebDavSyncFile>> {
    let _guard = hosts_file_lock()?;
    Ok(manifest(&capture_unlocked(usize::MAX)?))
}

/// A remote marker may only reference files we know how to sync.
///
/// Names dropped from [`SYNCABLE_FILES`] are accepted here so a marker written
/// by an older build still pulls; [`applied_sync_files`] then keeps them out of
/// the applied set, so tolerating them never writes them into the config dir.
fn validate_remote_file(path: &str) -> Result<()> {
    if path == portable::FILE
        || SYNCABLE_FILES.contains(&path)
        || is_legacy_unsyncable_remote_file(path)
    {
        Ok(())
    } else {
        Err(anyhow!(
            "remote marker contains unsupported sync file: {path}"
        ))
    }
}

/// The subset of a remote marker's file list a pull is allowed to write locally.
///
/// Legacy names are stripped here: local SSH host-key trust state, the
/// credential store and snippets must never be overwritten from a stale
/// manifest, even though the marker itself is accepted.
fn applied_sync_files(files: &[WebDavSyncFile]) -> Vec<WebDavSyncFile> {
    files
        .iter()
        .filter(|file| !is_legacy_unsyncable_remote_file(&file.path))
        .cloned()
        .collect()
}

/// `label` is a free-form note for humans browsing the backups directory (e.g.
/// "pre-restore" or a user-supplied snapshot name, V4-3); it does not affect
/// which files get backed up.
pub fn create_sync_backup(label: Option<&str>) -> Result<PathBuf> {
    let _guard = hosts_file_lock()?;
    create_backup_unlocked(label)
}

pub(crate) fn create_backup_unlocked(label: Option<&str>) -> Result<PathBuf> {
    ensure_config_dir()?;
    let dir = config_dir()?;
    let sync_id = uuid::Uuid::new_v4().simple().to_string();
    let backup = dir.join(BACKUP_DIR).join(format!(
        "sync-{}-{}",
        Utc::now().format("%Y%m%dT%H%M%SZ"),
        &sync_id[..8]
    ));
    fs::create_dir_all(&backup)
        .with_context(|| format!("failed to create backup {}", backup.display()))?;

    let mut copied = Vec::new();
    for rel in SYNCABLE_FILES
        .iter()
        .copied()
        .chain(std::iter::once(SYNC_VERSION_FILE))
    {
        let source = dir.join(rel);
        if !source.is_file() {
            continue;
        }
        let dest = backup.join(rel);
        fs::copy(&source, &dest).with_context(|| {
            format!(
                "failed to back up {} to {}",
                source.display(),
                dest.display()
            )
        })?;
        restrict_file_to_owner(&dest)?;
        copied.push((*rel).to_string());
    }

    if let Some(doc) = portable::export()? {
        write_private_bytes(&backup.join(portable::FILE), &serde_json::to_vec(&doc)?)?;
        copied.push(portable::FILE.to_string());
    }
    let backup_manifest = serde_json::json!({
        "created_at": Utc::now(),
        "source": dir,
        "files": copied,
        "label": label,
    });
    let manifest_path = backup.join("backup_manifest.json");
    fs::write(
        &manifest_path,
        serde_json::to_string_pretty(&backup_manifest)?,
    )?;
    restrict_file_to_owner(&manifest_path)?;
    Ok(backup)
}

/// V4-3: metadata for a config backup/snapshot, read back from the
/// `backup_manifest.json` that `create_sync_backup` already writes.
#[derive(Debug, Clone, Serialize)]
pub struct ConfigSnapshotInfo {
    pub id: String,
    pub label: Option<String>,
    pub created_at: Option<DateTime<Utc>>,
    pub files: Vec<String>,
}

fn read_backup_manifest(dir: &Path) -> Result<ConfigSnapshotInfo> {
    let manifest_path = dir.join("backup_manifest.json");
    let raw = fs::read_to_string(&manifest_path)
        .with_context(|| format!("failed to read {}", manifest_path.display()))?;
    let value: serde_json::Value = serde_json::from_str(&raw)
        .with_context(|| format!("failed to parse {}", manifest_path.display()))?;
    // A missing or malformed list must not become an empty snapshot: absence
    // now means that restoring removes that file from the live config.
    let files: Vec<String> = serde_json::from_value(
        value
            .get("files")
            .cloned()
            .ok_or_else(|| anyhow!("snapshot manifest is missing its files list"))?,
    )
    .context("snapshot manifest files must be an array of file names")?;
    let mut seen = HashSet::new();
    for name in &files {
        // Local backups also contain the local version marker. Remote
        // manifests have a different allowlist (including ignored legacy
        // names), so their validation cannot be reused here.
        if !SYNCABLE_FILES.contains(&name.as_str())
            && name != SYNC_VERSION_FILE
            && name != portable::FILE
        {
            return Err(anyhow!("snapshot contains unsupported file: {name}"));
        }
        if !seen.insert(name) {
            return Err(anyhow!("snapshot contains duplicate file: {name}"));
        }
    }
    let id = dir
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or_default()
        .to_string();
    Ok(ConfigSnapshotInfo {
        id,
        label: value
            .get("label")
            .and_then(|v| v.as_str())
            .map(str::to_string),
        created_at: value
            .get("created_at")
            .and_then(|v| v.as_str())
            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
            .map(|dt| dt.with_timezone(&Utc)),
        files,
    })
}

/// V4-3: list config snapshots under `~/.agent2ssh/backups/`, newest first.
/// Every push/pull sync already lands a backup here (see `create_sync_backup`
/// call sites); this just makes that directory browsable/restorable from the
/// desktop UI instead of being a purely internal safety net.
pub fn list_config_snapshots() -> Result<Vec<ConfigSnapshotInfo>> {
    let dir = config_dir()?.join(BACKUP_DIR);
    if !dir.is_dir() {
        return Ok(Vec::new());
    }
    let mut snapshots = Vec::new();
    for entry in fs::read_dir(&dir).with_context(|| format!("failed to read {}", dir.display()))? {
        let entry = entry?;
        if !entry.path().is_dir() {
            continue;
        }
        if let Ok(info) = read_backup_manifest(&entry.path()) {
            snapshots.push(info);
        }
    }
    snapshots.sort_by_key(|snapshot| std::cmp::Reverse(snapshot.created_at));
    Ok(snapshots)
}

fn backup_dir_for_id(id: &str) -> Result<PathBuf> {
    // `id` becomes a path component below — reject traversal/separators
    // instead of trusting it, since it comes from the frontend.
    if id.is_empty() || id.contains(['/', '\\']) || id.contains("..") {
        return Err(anyhow!("invalid snapshot id"));
    }
    Ok(config_dir()?.join(BACKUP_DIR).join(id))
}

/// V4-3: create a labeled, on-demand snapshot (as opposed to the automatic
/// pre-sync/pre-restore/pre-template ones).
pub fn create_named_snapshot(label: &str) -> Result<ConfigSnapshotInfo> {
    let dir = create_sync_backup(Some(label))?;
    read_backup_manifest(&dir)
}

/// Result of restoring a snapshot: the snapshot that was restored and the
/// automatic "pre-restore" snapshot that can undo it.
#[derive(Debug, Clone, Serialize)]
pub struct ConfigSnapshotRestoreResult {
    pub restored: ConfigSnapshotInfo,
    pub rollback_snapshot: ConfigSnapshotInfo,
}

fn read_snapshot_contents(
    source_dir: &Path,
    info: &ConfigSnapshotInfo,
) -> Result<Vec<(String, Vec<u8>)>> {
    // Verify and read the entire snapshot before touching live configuration.
    // A missing captured file is corruption, not an instruction to delete it.
    let mut contents = Vec::with_capacity(info.files.len());
    for rel in &info.files {
        let source = source_dir.join(rel);
        let metadata = fs::symlink_metadata(&source)
            .with_context(|| format!("failed to read snapshot file {}", source.display()))?;
        if !metadata.file_type().is_file() {
            return Err(anyhow!(
                "snapshot entry is not a regular file: {}",
                source.display()
            ));
        }
        let bytes = fs::read(&source)
            .with_context(|| format!("failed to read snapshot file {}", source.display()))?;
        contents.push((rel.clone(), bytes));
    }
    Ok(contents)
}

fn apply_snapshot_contents_unlocked(
    dest_dir: &Path,
    info: &ConfigSnapshotInfo,
    contents: &[(String, Vec<u8>)],
) -> Result<()> {
    let scope = SYNCABLE_FILES
        .iter()
        .copied()
        .chain(std::iter::once(SYNC_VERSION_FILE));
    let mut removals = Vec::new();
    for rel in scope {
        let dest = dest_dir.join(rel);
        match fs::symlink_metadata(&dest) {
            Ok(metadata) if !metadata.file_type().is_file() => {
                return Err(anyhow!(
                    "cannot restore over a non-regular config file: {}",
                    dest.display()
                ));
            }
            Ok(_) => {
                if !info.files.iter().any(|name| name == rel) {
                    removals.push(dest);
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => {
                return Err(error).with_context(|| format!("failed to inspect {}", dest.display()));
            }
        }
    }

    // Phase 2 C: a snapshot's hosts.json may carry tagged references written
    // against a different secrets.enc. Verify before any live file is touched.
    if let Some((_, bytes)) = contents
        .iter()
        .find(|(rel, _)| rel.as_str() == "hosts.json")
    {
        crate::config_pair::guard_restore(bytes, "restore config snapshot")?;
    }
    let doc = portable::decode_files(contents.iter().map(|(k, v)| (k.as_str(), v.as_slice())))?;
    let old_hosts = fs::read(dest_dir.join("hosts.json")).ok();
    let hosts = contents
        .iter()
        .find(|(k, _)| k == "hosts.json")
        .map(|(_, b)| b.as_slice());
    for (rel, bytes) in contents {
        if rel == portable::FILE {
            continue;
        }
        let dest = dest_dir.join(rel);
        write_private_bytes(&dest, bytes)
            .with_context(|| format!("failed to restore {}", dest.display()))?;
    }
    for dest in removals {
        fs::remove_file(&dest).with_context(|| {
            format!(
                "failed to remove config file absent from snapshot: {}",
                dest.display()
            )
        })?;
    }
    if let Some(doc) = doc {
        portable::apply(&doc, true)?;
    } else if old_hosts.as_deref() != hosts {
        portable::reconcile_legacy(old_hosts.as_deref())?;
    }
    crate::store::refresh_resolved_credentials();
    Ok(())
}

pub(crate) fn rollback_backup_unlocked(backup: &Path, dir: &Path) -> Result<()> {
    restore_new_snapshot_unlocked(&read_backup_manifest(backup)?, dir)
}

/// Best-effort restore of a snapshot that was just created by this process;
/// used to roll back a partially applied multi-file write. Unlike a normal
/// restore it rewrites every captured file first and ignores non-regular
/// entries outside the snapshot (such as the failing destination that caused
/// the rollback), so one bad path cannot block restoring the others.
fn restore_new_snapshot_unlocked(info: &ConfigSnapshotInfo, dest_dir: &Path) -> Result<()> {
    let source_dir = backup_dir_for_id(&info.id)?;
    let contents = read_snapshot_contents(&source_dir, info)?;
    ensure_config_dir()?;
    for (rel, bytes) in &contents {
        if rel == portable::FILE {
            continue;
        }
        let dest = dest_dir.join(rel);
        write_private_bytes(&dest, bytes)
            .with_context(|| format!("failed to roll back {}", dest.display()))?;
    }
    for rel in SYNCABLE_FILES
        .iter()
        .copied()
        .chain(std::iter::once(SYNC_VERSION_FILE))
    {
        if info.files.iter().any(|name| name == rel) {
            continue;
        }
        let dest = dest_dir.join(rel);
        if let Ok(metadata) = fs::symlink_metadata(&dest) {
            if metadata.file_type().is_file() {
                let _ = fs::remove_file(&dest);
            }
        }
    }
    // A failed context publish already restored the local stores. Rebuild
    // only if this rollback follows a template that revoked associations.
    if let Some(doc) =
        portable::decode_files(contents.iter().map(|(k, v)| (k.as_str(), v.as_slice())))?
    {
        if portable::export()?.as_ref() != Some(&doc) {
            portable::apply(&doc, true)?;
        }
    }
    crate::store::refresh_resolved_credentials();
    Ok(())
}

/// V4-3: restore a config snapshot. Takes a fresh "pre-restore" safety
/// snapshot of the CURRENT state first (so restoring is itself undoable), then
/// restores both the contents and absence of files in the snapshot's scope.
/// A failure part-way through restores the pre-restore snapshot again.
pub fn restore_config_snapshot(id: &str) -> Result<ConfigSnapshotInfo> {
    // Phase 0: a snapshot restore overwrites hosts.json directly — it never
    // goes through `save_config`. Take the same lock as every other writer so
    // it cannot interleave with a host edit's read-modify-write.
    let _guard = hosts_file_lock()?;
    restore_config_snapshot_unlocked(id)
}

/// Same as [`restore_config_snapshot`] but returns both the restored snapshot
/// and the automatic rollback snapshot created before the overwrite.
pub fn restore_config_snapshot_with_rollback(id: &str) -> Result<ConfigSnapshotRestoreResult> {
    let _guard = hosts_file_lock()?;
    restore_config_snapshot_detailed_unlocked(id)
}

/// Lock-free body of [`restore_config_snapshot`], for a caller that already
/// holds `.hosts.lock` for the whole attempt (the desktop restore's rollback).
pub(crate) fn restore_config_snapshot_unlocked(id: &str) -> Result<ConfigSnapshotInfo> {
    restore_config_snapshot_detailed_unlocked(id).map(|result| result.restored)
}

fn restore_config_snapshot_detailed_unlocked(id: &str) -> Result<ConfigSnapshotRestoreResult> {
    let source_dir = backup_dir_for_id(id)?;
    let info = read_backup_manifest(&source_dir)?;
    // Verify and read the entire snapshot before touching live configuration.
    let contents = read_snapshot_contents(&source_dir, &info)?;
    let dest_dir = config_dir()?;
    // Validate destinations and the config pair before creating the rollback
    // snapshot, so a clearly invalid restore leaves neither files nor snapshots.
    if let Some((_, bytes)) = contents
        .iter()
        .find(|(rel, _)| rel.as_str() == "hosts.json")
    {
        crate::config_pair::guard_restore(bytes, "restore config snapshot")?;
    }
    let rollback_dir = create_backup_unlocked(Some("pre-restore"))?;
    let rollback_snapshot = read_backup_manifest(&rollback_dir)?;
    if let Err(error) = apply_snapshot_contents_unlocked(&dest_dir, &info, &contents) {
        let rollback = restore_new_snapshot_unlocked(&rollback_snapshot, &dest_dir);
        return match rollback {
            Ok(()) => Err(anyhow!(
                "restore snapshot failed; previous configuration restored: {error:#}"
            )),
            Err(rollback_error) => Err(anyhow!(
                "restore snapshot failed: {error:#}; rollback failed: {rollback_error:#}; rollback snapshot: {}",
                rollback_snapshot.id
            )),
        };
    }
    Ok(ConfigSnapshotRestoreResult {
        restored: info,
        rollback_snapshot,
    })
}

pub fn delete_config_snapshot(id: &str) -> Result<()> {
    let dir = backup_dir_for_id(id)?;
    if dir.is_dir() {
        fs::remove_dir_all(&dir).with_context(|| format!("failed to delete {}", dir.display()))?;
    }
    Ok(())
}

/// V4-3: apply a config template — write a fixed set of known-safe files
/// (must already be in `SYNCABLE_FILES`) directly into the config dir, after
/// taking a safety snapshot so the change is undoable via snapshot restore.
pub fn apply_config_template(files: &[(String, String)]) -> Result<ConfigSnapshotInfo> {
    for (name, _) in files {
        // S1: Defense-in-depth — reject path traversal even for whitelisted names
        if !crate::keys::is_safe_filename(name) {
            return Err(anyhow!(
                "refusing to write config file with unsafe name: {name}"
            ));
        }
        if !SYNCABLE_FILES.contains(&name.as_str()) {
            return Err(anyhow!(
                "refusing to write non-syncable config file: {name}"
            ));
        }
    }
    // Phase 0: templates can include hosts.json. Hold `.hosts.lock` and use the
    // same owner-only atomic replacement as the rest of the config writers —
    // a bare `fs::write` truncated the live file in place and skipped the lock.
    let _guard = hosts_file_lock()?;
    if let Some((_, content)) = files.iter().find(|(name, _)| name == "hosts.json") {
        crate::config_pair::guard_restore(content.as_bytes(), "apply config template")?;
    }
    let pre_apply = read_backup_manifest(&create_backup_unlocked(Some("pre-template"))?)?;
    ensure_config_dir()?;
    let dir = config_dir()?;
    if files.iter().any(|(name, _)| name == "hosts.json") {
        crate::host_context::identity::invalidate_for_restore_unlocked()?;
    }
    let applied = (|| -> Result<()> {
        for (name, content) in files {
            let dest = dir.join(name);
            write_private_bytes(&dest, content.as_bytes())
                .with_context(|| format!("failed to write {}", dest.display()))?;
        }
        Ok(())
    })();
    if let Err(error) = applied {
        return match restore_new_snapshot_unlocked(&pre_apply, &dir) {
            Ok(()) => Err(anyhow!(
                "apply config template failed; previous configuration restored: {error:#}"
            )),
            Err(rollback_error) => Err(anyhow!(
                "apply config template failed: {error:#}; rollback failed: {rollback_error:#}; rollback snapshot: {}",
                pre_apply.id
            )),
        };
    }
    Ok(pre_apply)
}

fn sync_lock() -> Result<FileLockGuard> {
    lock_config_file(".sync.lock")
}

fn next_global_version(remote: Option<&WebDavSyncMarker>, local: Option<&WebDavSyncMarker>) -> u64 {
    remote
        .map(|m| m.global_version)
        .into_iter()
        .chain(local.map(|m| m.global_version))
        .max()
        .unwrap_or(0)
        + 1
}

fn marker(global_version: u64, direction: &str, files: Vec<WebDavSyncFile>) -> WebDavSyncMarker {
    let digest = portable_config_digest(&files);
    let sync_id = uuid::Uuid::new_v4().to_string();
    WebDavSyncMarker {
        schema_version: CURRENT_SYNC_SCHEMA,
        global_version,
        object_prefix: Some(format!("{REMOTE_VERSIONS_DIR}/{sync_id}-")),
        sync_id,
        updated_at: Utc::now(),
        app_version: SYNC_MARKER_CLIENT_VERSION.to_string(),
        direction: direction.to_string(),
        files,
        digest: Some(digest),
    }
}

fn validate_marker_schema(marker: &WebDavSyncMarker) -> Result<()> {
    // Finding 20: version downgrade — allow markers from higher schema versions
    // by reading only the fields we understand (serde ignores unknown fields).
    // Only reject schema_version == 0 (invalid) as a hard error.
    if marker.schema_version == 0 {
        return Err(anyhow!("invalid sync marker schema version 0"));
    }
    if marker.schema_version > CURRENT_SYNC_SCHEMA {
        // Warn but allow — downgrade path for forward-compatible reads.
        eprintln!(
            "warning: remote sync marker schema {} is newer than local {} — attempting downgrade read",
            marker.schema_version,
            CURRENT_SYNC_SCHEMA
        );
    }
    // Finding 19: validate digest format if present (64-char hex SHA-256).
    if let Some(digest) = &marker.digest {
        validate_digest_format(digest)?;
    }
    Ok(())
}

/// Finding 19: Validate that a digest string is a 64-character lowercase hex string (SHA-256).
fn validate_digest_format(digest: &str) -> Result<()> {
    if digest.len() != 64 {
        return Err(anyhow!(
            "invalid digest: expected 64 hex characters, got {} characters",
            digest.len()
        ));
    }
    if !digest
        .chars()
        .all(|c| c.is_ascii_hexdigit() && (c.is_ascii_digit() || c.is_ascii_lowercase()))
    {
        return Err(anyhow!(
            "invalid digest: expected lowercase hex characters only, got '{digest}'"
        ));
    }
    Ok(())
}

fn remote_object_path(marker: &WebDavSyncMarker, file: &WebDavSyncFile) -> String {
    marker
        .object_prefix
        .as_ref()
        .map(|prefix| format!("{prefix}{}", file.path))
        .unwrap_or_else(|| format!("{REMOTE_FILES_DIR}/{}", file.path))
}

/// Read-only import from one historical CLI marker. Its storage schema is
/// independent of the dataset protocol. No requests or legacy writes occur here.
pub(crate) struct HistoricalMarker(WebDavSyncMarker);

impl HistoricalMarker {
    pub(crate) fn decode(raw: &[u8]) -> Result<Self, crate::webdav_v2::contract::ContractError> {
        use crate::webdav_v2::contract::{
            ContractError as Error, ENVELOPE_MAGIC, MAX_PACKAGE_BYTES,
        };
        if raw.len() > MAX_PACKAGE_BYTES {
            return Err(Error::PackageTooLarge);
        }
        if raw.starts_with(ENVELOPE_MAGIC) {
            return Err(Error::UnsupportedSchema);
        }
        let marker: WebDavSyncMarker =
            serde_json::from_slice(raw).map_err(|_| Error::InvalidPackage)?;
        match (marker.schema_version, marker.object_prefix.as_deref()) {
            (1 | 2, None) => {}
            (2, Some(prefix))
                if uuid::Uuid::parse_str(&marker.sync_id).is_ok()
                    && prefix == format!("{REMOTE_VERSIONS_DIR}/{}-", marker.sync_id) => {}
            (0 | 1 | 2, _) => return Err(Error::InvalidPackage),
            _ => return Err(Error::UnsupportedSchema),
        }
        let mut paths = HashSet::new();
        for file in &marker.files {
            if !paths.insert(&file.path)
                || validate_remote_file(&file.path).is_err()
                || validate_digest_format(&file.sha256).is_err()
            {
                return Err(Error::InvalidPackage);
            }
        }
        if marker.global_version == 0
            || marker
                .digest
                .as_ref()
                .is_some_and(|digest| *digest != portable_config_digest(&marker.files))
        {
            return Err(Error::InvalidPackage);
        }
        let mut size = 0u64;
        for file in marker
            .files
            .iter()
            .filter(|file| !is_legacy_unsyncable_remote_file(&file.path))
        {
            size = size.checked_add(file.bytes).ok_or(Error::PackageTooLarge)?;
            if size > MAX_PACKAGE_BYTES as u64 {
                return Err(Error::PackageTooLarge);
            }
        }
        if paths
            .iter()
            .all(|path| is_legacy_unsyncable_remote_file(path))
        {
            return Err(Error::InvalidPackage);
        }
        Ok(Self(marker))
    }

    fn files(&self) -> impl Iterator<Item = &WebDavSyncFile> {
        self.0
            .files
            .iter()
            .filter(|file| !is_legacy_unsyncable_remote_file(&file.path))
    }

    pub(crate) fn object_paths(&self) -> Vec<String> {
        self.files()
            .map(|file| remote_object_path(&self.0, file))
            .collect()
    }

    pub(crate) fn read(
        &self,
        objects: &std::collections::BTreeMap<String, Vec<u8>>,
        password: Option<&str>,
    ) -> Result<crate::desktop_sync::Snapshot, crate::webdav_v2::contract::ContractError> {
        use crate::backup_crypto::{self, ENCRYPTED_MAGIC, ENVELOPE_OVERHEAD};
        use crate::webdav_v2::contract::{
            ContractError as Error, ENVELOPE_MAGIC, MAX_PACKAGE_BYTES,
        };
        use zeroize::Zeroizing;

        let mut downloaded = Vec::new();
        for file in self.files() {
            let object = objects
                .get(&remote_object_path(&self.0, file))
                .ok_or(Error::InvalidPackage)?;
            if object.len() > MAX_PACKAGE_BYTES + ENCRYPTED_MAGIC.len() + ENVELOPE_OVERHEAD {
                return Err(Error::PackageTooLarge);
            }
            if object.starts_with(ENVELOPE_MAGIC) {
                return Err(Error::UnsupportedSchema);
            }
            let plaintext = if backup_crypto::is_encrypted_backup(object) {
                if object.len() as u64
                    != file.bytes + (ENCRYPTED_MAGIC.len() + ENVELOPE_OVERHEAD) as u64
                {
                    return Err(Error::InvalidPackage);
                }
                let password = password
                    .filter(|value| !value.is_empty())
                    .ok_or(Error::AuthenticationFailed)?;
                Zeroizing::new(
                    backup_crypto::decrypt_backup(password.as_bytes(), object)
                        .map_err(|_| Error::AuthenticationFailed)?,
                )
            } else {
                if file.path == portable::FILE
                    || self.0.schema_version == 2
                    || object.len() as u64 != file.bytes
                {
                    return Err(Error::InvalidPackage);
                }
                Zeroizing::new(object.clone())
            };
            if plaintext.len() as u64 != file.bytes || hash_bytes(&plaintext) != file.sha256 {
                return Err(Error::InvalidPackage);
            }
            downloaded.push((file.path.clone(), plaintext));
        }
        crate::desktop_sync::Snapshot::from_history_files(self.0.updated_at, downloaded)
            .map_err(|_| Error::InvalidPackage)
    }
}

/// Import only from a selected, saved CLI target. The caller supplies no
/// paths or credentials. Re-read the marker after all objects to reject a
/// mixed version even on servers without a usable validator.
pub(crate) struct HistoricalFiles {
    pub marker: Vec<u8>,
    pub objects: std::collections::BTreeMap<String, Vec<u8>>,
    pub password: Option<zeroize::Zeroizing<String>>,
}

pub(crate) async fn historical_files(
    expected: &str,
) -> Result<HistoricalFiles, crate::webdav_v2::contract::ContractError> {
    use crate::webdav_v2::contract::{ContractError as E, MAX_PACKAGE_BYTES};
    let config = resolve_config(&WebDavSyncOptions::default()).map_err(|_| E::InvalidRequest)?;
    if config.url != expected.trim_end_matches('/') {
        return Err(E::TargetChanged);
    }
    let remote = WebDavRemote {
        client: client().map_err(|_| E::Unreachable)?,
        config,
    };
    async fn read(remote: &WebDavRemote, path: &str, limit: usize) -> Result<Vec<u8>, E> {
        let mut resp = with_auth(remote.client.get(remote.url(path)), &remote.config)
            .send()
            .await
            .map_err(|_| E::Unreachable)?;
        match resp.status().as_u16() {
            200 => {}
            401 | 403 => return Err(E::AccessDenied),
            404 => return Err(E::RemoteMissing),
            _ => return Err(E::Unreachable),
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = resp.chunk().await.map_err(|_| E::Unreachable)? {
            if chunk.len() > limit.saturating_sub(bytes.len()) {
                return Err(E::PackageTooLarge);
            }
            bytes.extend_from_slice(&chunk);
        }
        Ok(bytes)
    }
    let marker = read(&remote, SYNC_VERSION_FILE, MAX_PACKAGE_BYTES).await?;
    let mut objects = std::collections::BTreeMap::new();
    let mut limit = MAX_PACKAGE_BYTES;
    for path in crate::webdav_v2::migration::cli_object_paths(&marker)? {
        let bytes = read(&remote, &path, limit).await?;
        limit -= bytes.len();
        objects.insert(path, bytes);
    }
    if read(&remote, SYNC_VERSION_FILE, MAX_PACKAGE_BYTES).await? != marker {
        return Err(E::RemoteChanged);
    }
    Ok(HistoricalFiles {
        marker,
        objects,
        password: remote.config.sync_password.map(zeroize::Zeroizing::new),
    })
}

pub async fn webdav_push(options: WebDavSyncOptions) -> Result<WebDavSyncResult> {
    let _guard = sync_lock()?;
    let config = resolve_config(&options)?;
    let remote = WebDavRemote {
        client: client()?,
        config: config.clone(),
    };
    crate::desktop_webdav::ensure_cli_upload_isolated(&config.url)?;
    sync_push(&remote, config.sync_password.as_deref(), options.force).await
}

async fn sync_push<R: SyncRemote>(
    remote: &R,
    sync_password: Option<&str>,
    force: bool,
) -> Result<WebDavSyncResult> {
    // Anti-plaintext: refuse to upload configuration without a sync password.
    // Files (snippets, config) may contain sensitive data; the previous
    // silent fallback uploaded them unencrypted whenever sync_password was
    // unset, which users could not easily detect.
    let sync_password = sync_password.ok_or_else(|| {
        anyhow!(
            "refusing to push configuration without a sync password: files would be uploaded in \
             plaintext; set --sync-password / AGENT2SSH_SYNC_PASSWORD to enable encrypted sync"
        )
    })?;

    remote.ensure_layout().await?;

    let remote_info = get_remote_marker(remote).await?;
    let remote_marker = remote_info.as_ref().map(|(marker, _)| marker);
    let local_marker = load_local_sync_marker()?;
    let contents = {
        let _guard = hosts_file_lock()?;
        capture_unlocked(usize::MAX)?
    };
    let files = manifest(&contents);
    let local_digest = portable_config_digest(&files);
    let state = classify_sync_state(&local_digest, local_marker.as_ref(), remote_marker);
    if !force
        && matches!(
            state,
            SyncState::RemoteAhead | SyncState::Diverged | SyncState::Unknown
        )
    {
        return Err(anyhow!(
            "sync conflict ({state:?}): refusing to overwrite remote configuration; inspect status and retry with --force"
        ));
    }

    let backup = create_sync_backup(None)?;
    let new_marker = marker(
        next_global_version(remote_marker, local_marker.as_ref()),
        "push",
        files.clone(),
    );

    for (file, (_, bytes)) in files.iter().zip(&contents) {
        // sync_password is mandatory (checked at the top of sync_push), so
        // every uploaded object is encrypted.
        let upload_bytes = crate::backup_crypto::encrypt_backup(sync_password.as_bytes(), bytes)
            .with_context(|| format!("failed to encrypt {}", file.path))?;
        let object_path = remote_object_path(&new_marker, file);
        let expected = hash_bytes(&upload_bytes);
        remote
            .write(&object_path, upload_bytes, RemoteWriteCondition::Missing)
            .await?;
        // Publish no new marker until all immutable objects can be read back.
        let saved = remote
            .read(&object_path)
            .await?
            .context("WebDAV upload verification failed: missing object")?;
        anyhow::ensure!(
            hash_bytes(&saved.bytes) == expected,
            "WebDAV upload verification failed for {}",
            file.path
        );
    }
    let condition = match remote_info {
        None => RemoteWriteCondition::Missing,
        Some((expected, Some(version))) => {
            let _ = expected;
            RemoteWriteCondition::Version(version)
        }
        Some((expected, None)) => {
            // Some older WebDAV servers omit ETags. Re-read immediately before
            // committing the marker and reject a detectable concurrent update.
            let current = get_remote_marker(remote)
                .await?
                .ok_or_else(|| anyhow!("sync conflict: remote marker disappeared"))?;
            if current.0.sync_id != expected.sync_id
                || current.0.global_version != expected.global_version
                || sync_marker_digest(&current.0) != sync_marker_digest(&expected)
            {
                return Err(anyhow!("sync conflict: remote marker changed concurrently"));
            }
            RemoteWriteCondition::Any
        }
    };
    let marker_bytes = serde_json::to_vec_pretty(&new_marker)?;
    let expected = hash_bytes(&marker_bytes);
    remote
        .write(SYNC_VERSION_FILE, marker_bytes, condition)
        .await?;
    let confirmed = remote
        .read(SYNC_VERSION_FILE)
        .await?
        .context("WebDAV upload verification failed: missing marker")?;
    anyhow::ensure!(
        hash_bytes(&confirmed.bytes) == expected,
        "sync conflict: remote marker did not match the committed upload"
    );
    let marker_path = write_local_marker(&new_marker)?;

    Ok(WebDavSyncResult {
        direction: "push".into(),
        global_version: new_marker.global_version,
        sync_id: new_marker.sync_id,
        files,
        backup_path: backup.display().to_string(),
        marker_path: marker_path.display().to_string(),
    })
}

pub async fn webdav_pull(options: WebDavSyncOptions) -> Result<WebDavSyncResult> {
    let _guard = sync_lock()?;
    let config = resolve_config(&options)?;
    let remote = WebDavRemote {
        client: client()?,
        config: config.clone(),
    };
    sync_pull(&remote, config.sync_password.as_deref(), options.force).await
}

async fn sync_pull<R: SyncRemote>(
    remote: &R,
    sync_password: Option<&str>,
    force: bool,
) -> Result<WebDavSyncResult> {
    let (remote_marker, _) = get_remote_marker(remote)
        .await?
        .ok_or_else(|| anyhow!("remote sync marker does not exist; run push first"))?;
    let mut seen = HashSet::new();
    for file in &remote_marker.files {
        anyhow::ensure!(seen.insert(&file.path), "duplicate remote sync file");
        validate_remote_file(&file.path)?;
    }
    let applied_files = applied_sync_files(&remote_marker.files);

    let local_marker = load_local_sync_marker()?;
    let local_digest = current_portable_config_digest()?;
    let state = classify_sync_state(&local_digest, local_marker.as_ref(), Some(&remote_marker));
    if !force
        && matches!(
            state,
            SyncState::LocalAhead | SyncState::Diverged | SyncState::Unknown
        )
    {
        return Err(anyhow!(
            "sync conflict ({state:?}): refusing to overwrite local configuration; inspect status and retry with --force"
        ));
    }

    // Download and verify the complete snapshot before touching local files.
    let mut downloaded = Vec::with_capacity(applied_files.len());
    for file in &applied_files {
        let object = remote
            .read(&remote_object_path(&remote_marker, file))
            .await?
            .ok_or_else(|| anyhow!("remote sync file is missing: {}", file.path))?;
        if file.path == portable::FILE
            && (sync_password.is_none()
                || !crate::backup_crypto::is_encrypted_backup(&object.bytes))
        {
            anyhow::bail!("host context requires an encrypted WebDAV object");
        }
        let plaintext = if let Some(pw) = sync_password {
            if crate::backup_crypto::is_encrypted_backup(&object.bytes) {
                crate::backup_crypto::decrypt_backup(pw.as_bytes(), &object.bytes)
                    .with_context(|| format!("failed to decrypt {}", file.path))?
            } else {
                object.bytes
            }
        } else {
            object.bytes
        };
        let sha256 = hash_bytes(&plaintext);
        if sha256 != file.sha256 {
            return Err(anyhow!(
                "checksum mismatch for {} (expected {}, got {})",
                file.path,
                file.sha256,
                sha256
            ));
        }
        downloaded.push((file.path.clone(), plaintext));
    }

    let latest = get_remote_marker(remote)
        .await?
        .ok_or_else(|| anyhow!("sync conflict: remote marker disappeared"))?;
    if latest.0.sync_id != remote_marker.sync_id
        || latest.0.global_version != remote_marker.global_version
        || sync_marker_digest(&latest.0) != sync_marker_digest(&remote_marker)
    {
        return Err(anyhow!("sync conflict: remote marker changed during pull"));
    }

    // Include the marker in the same rollback scope as the restored data.
    portable::decode_files(downloaded.iter().map(|(k, v)| (k.as_str(), v.as_slice())))?;
    let local_marker = WebDavSyncMarker {
        schema_version: remote_marker.schema_version.max(2),
        direction: "pull".into(),
        sync_id: uuid::Uuid::new_v4().to_string(),
        updated_at: Utc::now(),
        app_version: SYNC_MARKER_CLIENT_VERSION.to_string(),
        files: applied_files.clone(),
        digest: Some(portable_config_digest(&applied_files)),
        object_prefix: remote_marker.object_prefix.clone(),
        ..remote_marker.clone()
    };
    downloaded.push((
        SYNC_VERSION_FILE.to_owned(),
        serde_json::to_vec_pretty(&local_marker)?,
    ));
    let marker_path = local_marker_path()?;
    let backup = {
        let _hosts_guard = hosts_file_lock()?;
        if portable_config_digest(&manifest(&capture_unlocked(usize::MAX)?)) != local_digest {
            anyhow::bail!("sync conflict: local data changed during pull");
        }
        if let Some((_, bytes)) = downloaded.iter().find(|(path, _)| path == "hosts.json") {
            crate::config_pair::guard_restore(bytes, "apply WebDAV pull")?;
        }
        let backup = create_backup_unlocked(None)?;
        let rollback = read_backup_manifest(&backup)?;
        let incoming = ConfigSnapshotInfo {
            id: local_marker.sync_id.clone(),
            label: None,
            created_at: None,
            files: downloaded.iter().map(|(k, _)| k.clone()).collect(),
        };
        let dir = config_dir()?;
        if let Err(error) = apply_snapshot_contents_unlocked(&dir, &incoming, &downloaded) {
            restore_new_snapshot_unlocked(&rollback, &dir)
                .context("WebDAV pull rollback failed")?;
            return Err(error);
        }
        backup
    };

    Ok(WebDavSyncResult {
        direction: "pull".into(),
        global_version: remote_marker.global_version,
        sync_id: local_marker.sync_id,
        files: applied_files,
        backup_path: backup.display().to_string(),
        marker_path: marker_path.display().to_string(),
    })
}

pub async fn webdav_status(options: WebDavSyncOptions) -> Result<WebDavSyncStatus> {
    let config = resolve_config(&options)?;
    let remote_transport = WebDavRemote {
        client: client()?,
        config,
    };
    sync_status(&remote_transport).await
}

async fn sync_status<R: SyncRemote>(remote_transport: &R) -> Result<WebDavSyncStatus> {
    let mut metadata_errors = Vec::new();
    let local = match load_local_sync_marker() {
        Ok(marker) => marker,
        Err(error) => {
            metadata_errors.push(format!("local metadata: {error}"));
            None
        }
    };
    let remote_object = remote_transport.read(SYNC_VERSION_FILE).await?;
    let remote = match remote_object {
        Some(object) => match serde_json::from_slice::<WebDavSyncMarker>(&object.bytes) {
            Ok(marker) if validate_marker_schema(&marker).is_ok() => Some(marker),
            Ok(marker) => {
                metadata_errors.push(format!(
                    "remote metadata: invalid schema {}",
                    marker.schema_version
                ));
                None
            }
            Err(error) => {
                metadata_errors.push(format!("remote metadata: {error}"));
                None
            }
        },
        None => None,
    };
    let local_digest = current_portable_config_digest()?;
    let state = if metadata_errors.is_empty() {
        classify_sync_state(&local_digest, local.as_ref(), remote.as_ref())
    } else {
        SyncState::Unknown
    };
    let remote_digest = remote.as_ref().map(sync_marker_digest);
    let base_digest = local.as_ref().map(sync_marker_digest);
    let summary = if metadata_errors.is_empty() {
        sync_summary(state).to_string()
    } else {
        format!("{} {}", sync_summary(state), metadata_errors.join("; "))
    };
    Ok(WebDavSyncStatus {
        local,
        remote,
        state,
        local_digest: Some(local_digest),
        remote_digest,
        base_digest,
        summary,
        metadata_error: (!metadata_errors.is_empty()).then(|| metadata_errors.join("; ")),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::CONFIG_DIR_ENV;
    use std::collections::HashMap;
    use std::sync::Mutex;

    #[derive(Default)]
    struct FakeRemote {
        objects: Mutex<HashMap<String, (Vec<u8>, u64)>>,
        mutate_marker_on_file_write: bool,
    }

    impl FakeRemote {
        fn insert(&self, path: &str, bytes: Vec<u8>) {
            self.objects
                .lock()
                .unwrap()
                .insert(path.to_string(), (bytes, 1));
        }
    }

    impl SyncRemote for FakeRemote {
        async fn ensure_layout(&self) -> Result<()> {
            Ok(())
        }

        async fn read(&self, path: &str) -> Result<Option<RemoteObject>> {
            Ok(self
                .objects
                .lock()
                .unwrap()
                .get(path)
                .map(|(bytes, version)| RemoteObject {
                    bytes: bytes.clone(),
                    version: Some(version.to_string()),
                }))
        }

        async fn write(
            &self,
            path: &str,
            bytes: Vec<u8>,
            condition: RemoteWriteCondition,
        ) -> Result<()> {
            let mut objects = self.objects.lock().unwrap();
            let current = objects.get(path).map(|(_, version)| *version);
            let condition_matches = match condition {
                RemoteWriteCondition::Any => true,
                RemoteWriteCondition::Missing => current.is_none(),
                RemoteWriteCondition::Version(expected) => {
                    current.map(|v| v.to_string()).as_deref() == Some(expected.as_str())
                }
            };
            if !condition_matches {
                return Err(anyhow!("sync conflict: fake remote version changed"));
            }
            objects.insert(path.to_string(), (bytes, current.unwrap_or(0) + 1));
            if self.mutate_marker_on_file_write
                && (path.starts_with("files/") || path.starts_with("versions/"))
            {
                if let Some((_, version)) = objects.get_mut(SYNC_VERSION_FILE) {
                    *version += 1;
                }
            }
            Ok(())
        }
    }

    fn file(path: &str, content: &[u8]) -> WebDavSyncFile {
        WebDavSyncFile {
            path: path.to_string(),
            bytes: content.len() as u64,
            sha256: hash_bytes(content),
        }
    }

    #[test]
    fn portable_digest_is_stable_across_manifest_order_and_metadata() {
        let first = file("hosts.json", b"hosts");
        let mut second = file("policy.toml", b"policy");
        let digest = portable_config_digest(&[first.clone(), second.clone()]);
        second.bytes = 999;
        assert_eq!(
            digest,
            portable_config_digest(&[second.clone(), first.clone()])
        );
        second.sha256 = hash_bytes(b"changed");
        assert_ne!(digest, portable_config_digest(&[first, second]));
    }

    #[test]
    fn old_remote_marker_without_digest_remains_compatible() {
        let raw = r#"{
          "schema_version":1,"global_version":3,"sync_id":"old",
          "updated_at":"2026-01-01T00:00:00Z","app_version":"old",
          "direction":"push","files":[]
        }"#;
        let parsed: WebDavSyncMarker = serde_json::from_str(raw).unwrap();
        assert!(parsed.digest.is_none());
        assert_eq!(sync_marker_digest(&parsed), portable_config_digest(&[]));
    }

    #[test]
    fn sync_state_distinguishes_ahead_and_diverged_snapshots() {
        let base_files = vec![file("hosts.json", b"base")];
        let local_files = vec![file("hosts.json", b"local")];
        let remote_files = vec![file("hosts.json", b"remote")];
        let base = marker(4, "pull", base_files.clone());
        let remote_new = marker(5, "push", remote_files.clone());
        assert_eq!(
            classify_sync_state(
                &portable_config_digest(&base_files),
                Some(&base),
                Some(&remote_new)
            ),
            SyncState::RemoteAhead
        );
        assert_eq!(
            classify_sync_state(
                &portable_config_digest(&local_files),
                Some(&base),
                Some(&base)
            ),
            SyncState::LocalAhead
        );
        assert_eq!(
            classify_sync_state(
                &portable_config_digest(&local_files),
                Some(&base),
                Some(&remote_new)
            ),
            SyncState::Diverged
        );
        assert_eq!(
            classify_sync_state(
                &portable_config_digest(&remote_files),
                Some(&base),
                Some(&remote_new)
            ),
            SyncState::InSync
        );
        assert_eq!(
            classify_sync_state(
                &portable_config_digest(&local_files),
                None,
                Some(&remote_new)
            ),
            SyncState::Unknown
        );
        assert_eq!(
            classify_sync_state(&portable_config_digest(&[]), None, Some(&remote_new)),
            SyncState::RemoteAhead
        );
    }

    #[tokio::test]
    #[serial_test::serial]
    async fn status_degrades_corrupt_metadata_to_unknown() {
        let dir = std::env::temp_dir().join(format!("agent2ssh-sync-bad-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);
        fs::write(dir.join("hosts.json"), "{}").unwrap();
        fs::write(dir.join(SYNC_VERSION_FILE), "not-json").unwrap();
        let remote = FakeRemote::default();
        remote.insert(SYNC_VERSION_FILE, b"also-not-json".to_vec());

        let status = sync_status(&remote).await.unwrap();
        assert_eq!(status.state, SyncState::Unknown);
        assert!(status.metadata_error.unwrap().contains("metadata"));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    #[serial_test::serial]
    async fn push_rejects_concurrent_remote_marker_change() {
        let dir =
            std::env::temp_dir().join(format!("agent2ssh-sync-race-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);
        let base = marker(1, "push", vec![file("hosts.json", b"base")]);
        write_local_marker(&base).unwrap();
        fs::write(dir.join("hosts.json"), b"local change").unwrap();

        let remote = FakeRemote {
            mutate_marker_on_file_write: true,
            ..FakeRemote::default()
        };
        remote.insert(SYNC_VERSION_FILE, serde_json::to_vec(&base).unwrap());
        let result = sync_push(&remote, Some("test-pw"), false).await;
        assert!(result.unwrap_err().to_string().contains("conflict"));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    #[serial_test::serial]
    async fn pull_preserves_files_outside_the_sync_set() {
        // Files that are not in `SYNCABLE_FILES` are never stale-removed by a
        // pull, regardless of whether they are missing from the remote marker.
        // `snippets.json` and `approval_policies.toml` are local-only by design.
        let dir = std::env::temp_dir().join(format!(
            "agent2ssh-sync-legacy-pull-{}",
            uuid::Uuid::new_v4()
        ));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);
        fs::write(dir.join("snippets.json"), r#"[{"name":"keep"}]"#).unwrap();
        fs::write(dir.join("approval_policies.toml"), "# keep me\n").unwrap();

        let host_bytes = b"{\"hosts\":[]}".to_vec();
        let legacy = WebDavSyncMarker {
            schema_version: 1,
            global_version: 1,
            sync_id: "legacy".to_string(),
            updated_at: Utc::now(),
            app_version: "old".to_string(),
            direction: "push".to_string(),
            files: vec![file("hosts.json", &host_bytes)],
            digest: None,
            object_prefix: None,
        };
        let remote = FakeRemote::default();
        remote.insert(SYNC_VERSION_FILE, serde_json::to_vec(&legacy).unwrap());
        remote.insert("files/hosts.json", host_bytes);

        sync_pull(&remote, None, true).await.unwrap();
        assert_eq!(
            fs::read_to_string(dir.join("snippets.json")).unwrap(),
            r#"[{"name":"keep"}]"#
        );
        assert_eq!(
            fs::read_to_string(dir.join("approval_policies.toml")).unwrap(),
            "# keep me\n"
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn pull_refuses_a_su_reference_without_its_matching_local_credential() {
        let dir = crate::store::TestConfigDir::new("sync-su-reference");
        let local = b"{\"hosts\":[]}";
        fs::write(dir.join("hosts.json"), local).unwrap();
        let remote_hosts = serde_json::to_vec(&serde_json::json!({
            "hosts": [{
                "name": "synthetic-su-host",
                "host": "synthetic-su-host.invalid",
                "su_password": {
                    "revision": uuid::Uuid::new_v4(),
                    "credential": {
                        "reference": crate::secrets::tagged_secret_ref("abcdefghijklmnopqrstuv"),
                        "endpoint": "0".repeat(64),
                    }
                }
            }]
        }))
        .unwrap();
        let marker = marker(1, "push", vec![file("hosts.json", &remote_hosts)]);
        let remote = FakeRemote::default();
        remote.insert(SYNC_VERSION_FILE, serde_json::to_vec(&marker).unwrap());
        remote.insert(&remote_object_path(&marker, &marker.files[0]), remote_hosts);

        let error = sync_pull(&remote, None, true)
            .await
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("different secrets.enc content version")
                && error.contains("su password")
        );
        assert_eq!(fs::read(dir.join("hosts.json")).unwrap(), local);
        assert!(!dir.join("secrets.enc").exists());
    }

    #[tokio::test]
    #[serial_test::serial]
    async fn pull_tolerates_and_skips_files_dropped_from_the_sync_set() {
        // A marker written by an older build still lists `secrets.enc`,
        // `snippets.json` and `known_hosts.json`. The pull must succeed (no hard
        // failure on the stale names) and must not write any of them locally.
        let dir = std::env::temp_dir().join(format!(
            "agent2ssh-sync-stale-marker-{}",
            uuid::Uuid::new_v4()
        ));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);

        let host_bytes = b"{\"hosts\":[]}".to_vec();
        let stale = WebDavSyncMarker {
            schema_version: 2,
            global_version: 3,
            sync_id: "stale".to_string(),
            updated_at: Utc::now(),
            app_version: "old".to_string(),
            direction: "push".to_string(),
            files: vec![
                file("hosts.json", &host_bytes),
                file("secrets.enc", b"legacy-ciphertext"),
                file("snippets.json", b"[]"),
                file("known_hosts.json", b"{}"),
            ],
            digest: None,
            object_prefix: None,
        };
        let remote = FakeRemote::default();
        remote.insert(SYNC_VERSION_FILE, serde_json::to_vec(&stale).unwrap());
        remote.insert("files/hosts.json", host_bytes);

        let result = sync_pull(&remote, None, true).await.unwrap();
        let pulled: Vec<&str> = result.files.iter().map(|f| f.path.as_str()).collect();
        assert_eq!(pulled, vec!["hosts.json"]);
        assert!(dir.join("hosts.json").exists());
        assert!(!dir.join("secrets.enc").exists());
        assert!(!dir.join("snippets.json").exists());
        assert!(!dir.join("known_hosts.json").exists());

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    #[serial_test::serial]
    async fn future_schema_allows_downgrade_read() {
        let dir =
            std::env::temp_dir().join(format!("agent2ssh-sync-future-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);
        fs::write(dir.join("hosts.json"), "{}").unwrap();
        let mut future = marker(9, "push", vec![]);
        future.schema_version = CURRENT_SYNC_SCHEMA + 1;
        let remote = FakeRemote::default();
        remote.insert(SYNC_VERSION_FILE, serde_json::to_vec(&future).unwrap());

        // Finding 20: future schema versions are now allowed via downgrade read
        // (warn but don't reject). The push should succeed with force=true.
        let result = sync_push(&remote, Some("test-pw"), true).await;
        assert!(
            result.is_ok(),
            "push with future-schema remote marker should succeed via downgrade, got: {:?}",
            result.err()
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    #[serial_test::serial]
    async fn push_refuses_plaintext_without_sync_password() {
        let dir =
            std::env::temp_dir().join(format!("agent2ssh-sync-plain-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);
        fs::write(dir.join("hosts.json"), "{}").unwrap();

        let remote = FakeRemote::default();
        let result = sync_push(&remote, None, true).await;
        let err = result.unwrap_err().to_string();
        assert!(
            err.contains("without a sync password"),
            "must refuse plaintext push, got: {err}"
        );
        // Nothing must have been written to the remote.
        assert!(
            matches!(remote.read(SYNC_VERSION_FILE).await, Ok(None)),
            "no marker should exist after refused push"
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn collect_sync_files_includes_syncable_set_and_excludes_local_state() {
        let dir = std::env::temp_dir().join(format!("agent2ssh-sync-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(dir.join("keys")).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);
        fs::write(dir.join("hosts.json"), "{}").unwrap();
        // `webhook.toml` is part of the sync set and must be collected.
        fs::write(dir.join("webhook.toml"), "[hook]\n").unwrap();
        // Dropped from the sync set — must no longer be collected.
        fs::write(dir.join("secrets.enc"), "encrypted").unwrap();
        fs::write(dir.join("snippets.json"), "[]").unwrap();
        fs::write(dir.join("approval_policies.toml"), "").unwrap();
        // Never syncable.
        fs::write(dir.join("known_hosts.json"), "{}").unwrap();
        fs::write(dir.join("daemon.token"), "local-token").unwrap();
        fs::write(dir.join("audit.jsonl"), "{}\n").unwrap();
        fs::write(dir.join("keys").join("id_ed25519"), "private-key").unwrap();

        let files = collect_sync_files().unwrap();
        let names: Vec<_> = files.iter().map(|file| file.path.as_str()).collect();
        assert!(names.contains(&"hosts.json"));
        assert!(names.contains(&"webhook.toml"));
        assert!(!names.contains(&"secrets.enc"));
        assert!(!names.contains(&"snippets.json"));
        assert!(!names.contains(&"approval_policies.toml"));
        assert!(!names.contains(&"known_hosts.json"));
        assert!(!names.contains(&"daemon.token"));
        assert!(!names.contains(&"audit.jsonl"));
        assert!(!names.contains(&"keys/id_ed25519"));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn sync_backup_copies_syncable_files_and_marker_only() {
        let dir =
            std::env::temp_dir().join(format!("agent2ssh-sync-backup-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);
        fs::write(dir.join("hosts.json"), "{}").unwrap();
        fs::write(dir.join("known_hosts.json"), "{}").unwrap();
        fs::write(dir.join(SYNC_VERSION_FILE), "{}").unwrap();
        fs::write(dir.join("daemon.token"), "local-token").unwrap();

        let backup = create_sync_backup(None).unwrap();
        assert!(backup.join("hosts.json").exists());
        assert!(!backup.join("known_hosts.json").exists());
        assert!(backup.join(SYNC_VERSION_FILE).exists());
        assert!(!backup.join("daemon.token").exists());
        assert!(backup.join("backup_manifest.json").exists());

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn next_global_version_uses_highest_known_marker() {
        let local = marker(7, "push", vec![]);
        let remote = marker(12, "push", vec![]);
        assert_eq!(next_global_version(Some(&remote), Some(&local)), 13);
        assert_eq!(next_global_version(None, Some(&local)), 8);
        assert_eq!(next_global_version(None, None), 1);
    }

    #[test]
    fn remote_validation_accepts_syncable_files_and_rejects_unknown_ones() {
        validate_remote_file("hosts.json").unwrap();
        validate_remote_file("webhook.toml").unwrap();
        assert!(validate_remote_file("daemon.token").is_err());
        // `known_hosts.json` was never syncable; `secrets.enc`, `snippets.json`
        // and `approval_policies.toml` were dropped from the sync set. All four
        // are tolerated so an older marker still pulls, but `applied_sync_files`
        // keeps them out of the applied set so they cannot reach the config dir.
        for legacy in LEGACY_UNSYNCABLE_REMOTE_FILES {
            assert!(!SYNCABLE_FILES.contains(legacy), "{legacy} is not syncable");
            validate_remote_file(legacy).unwrap();
            assert!(is_legacy_unsyncable_remote_file(legacy));
        }
        assert!(applied_sync_files(&[]).is_empty());
    }

    #[test]
    fn applied_sync_files_strips_legacy_names_from_a_stale_marker() {
        let files = vec![
            file("hosts.json", b"{}"),
            file("secrets.enc", b"legacy-ciphertext"),
            file("snippets.json", b"[]"),
            file("known_hosts.json", b"{}"),
            file("approval_policies.toml", b""),
            file("webhook.toml", b""),
        ];
        let applied = applied_sync_files(&files);
        let names: Vec<&str> = applied.iter().map(|f| f.path.as_str()).collect();
        assert_eq!(names, vec!["hosts.json", "webhook.toml"]);
    }

    #[test]
    #[serial_test::serial]
    fn named_snapshot_round_trips_through_list_and_restore() {
        let dir = std::env::temp_dir().join(format!("agent2ssh-snap-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);
        fs::write(dir.join("hosts.json"), r#"{"v":1}"#).unwrap();

        let created = create_named_snapshot("before-change").unwrap();
        assert_eq!(created.label.as_deref(), Some("before-change"));
        assert!(created.files.contains(&"hosts.json".to_string()));

        let listed = list_config_snapshots().unwrap();
        assert!(listed.iter().any(|s| s.id == created.id));

        // Mutate the live file, then restore the snapshot and confirm it's back.
        fs::write(dir.join("hosts.json"), r#"{"v":2}"#).unwrap();
        restore_config_snapshot(&created.id).unwrap();
        let restored = fs::read_to_string(dir.join("hosts.json")).unwrap();
        assert_eq!(restored, r#"{"v":1}"#);

        // Restoring itself must have taken a pre-restore safety snapshot.
        let after_restore = list_config_snapshots().unwrap();
        assert!(after_restore
            .iter()
            .any(|s| s.label.as_deref() == Some("pre-restore")));

        delete_config_snapshot(&created.id).unwrap();
        let after_delete = list_config_snapshots().unwrap();
        assert!(!after_delete.iter().any(|s| s.id == created.id));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn snapshot_restore_undoes_new_template_files_and_preserves_local_state() {
        let dir = crate::store::TestConfigDir::new("snapshot-undo-template");
        let local_files = [
            "secrets.enc",
            "known_hosts.json",
            "daemon.token",
            "snippets.json",
            "approval_policies.toml",
            "keys/id_ed25519",
        ];
        fs::create_dir_all(dir.join("keys")).unwrap();
        for name in local_files {
            fs::write(dir.join(name), format!("local {name}")).unwrap();
        }
        let before = apply_config_template(&[
            ("policy.toml".into(), "template-policy".into()),
            ("execution_limits.toml".into(), "template-limits".into()),
        ])
        .unwrap();
        assert!(before.files.is_empty());
        fs::write(dir.join(SYNC_VERSION_FILE), "new-marker").unwrap();

        restore_config_snapshot(&before.id).unwrap();

        for name in SYNCABLE_FILES
            .iter()
            .copied()
            .chain(std::iter::once(SYNC_VERSION_FILE))
        {
            assert!(!dir.join(name).exists(), "new file {name} must be removed");
        }
        for name in local_files {
            assert_eq!(
                fs::read_to_string(dir.join(name)).unwrap(),
                format!("local {name}")
            );
        }
        let safety = list_config_snapshots()
            .unwrap()
            .into_iter()
            .find(|snapshot| snapshot.label.as_deref() == Some("pre-restore"))
            .unwrap();
        assert!(safety.files.contains(&"policy.toml".to_string()));
        assert!(safety.files.contains(&"execution_limits.toml".to_string()));
        assert!(safety.files.contains(&SYNC_VERSION_FILE.to_string()));
        restore_config_snapshot(&safety.id).unwrap();
        assert_eq!(
            fs::read_to_string(dir.join("policy.toml")).unwrap(),
            "template-policy"
        );
        assert_eq!(
            fs::read_to_string(dir.join(SYNC_VERSION_FILE)).unwrap(),
            "new-marker"
        );
    }

    #[test]
    fn snapshot_restore_accepts_existing_manifest_format_and_version_marker() {
        let dir = crate::store::TestConfigDir::new("snapshot-existing-format");
        let backup = dir.join(BACKUP_DIR).join("legacy");
        fs::create_dir_all(&backup).unwrap();
        fs::write(
            backup.join("backup_manifest.json"),
            serde_json::json!({
                "created_at": "2026-01-01T00:00:00Z",
                "source": "old-machine",
                "files": ["hosts.json", SYNC_VERSION_FILE],
            })
            .to_string(),
        )
        .unwrap();
        fs::write(backup.join("hosts.json"), "old-hosts").unwrap();
        fs::write(backup.join(SYNC_VERSION_FILE), "old-marker").unwrap();
        fs::write(dir.join("hosts.json"), "new-hosts").unwrap();
        fs::write(dir.join(SYNC_VERSION_FILE), "new-marker").unwrap();
        fs::write(dir.join("policy.toml"), "new-policy").unwrap();

        restore_config_snapshot("legacy").unwrap();

        assert_eq!(
            fs::read_to_string(dir.join("hosts.json")).unwrap(),
            "old-hosts"
        );
        assert_eq!(
            fs::read_to_string(dir.join(SYNC_VERSION_FILE)).unwrap(),
            "old-marker"
        );
        assert!(!dir.join("policy.toml").exists());
    }

    #[test]
    fn snapshot_restore_rejects_missing_captured_file_before_any_change() {
        let dir = crate::store::TestConfigDir::new("snapshot-missing-file");
        fs::write(dir.join("hosts.json"), "old-hosts").unwrap();
        fs::write(dir.join("policy.toml"), "old-policy").unwrap();
        let before = create_named_snapshot("before").unwrap();
        fs::remove_file(backup_dir_for_id(&before.id).unwrap().join("policy.toml")).unwrap();
        fs::write(dir.join("hosts.json"), "current-hosts").unwrap();
        fs::write(dir.join("policy.toml"), "current-policy").unwrap();
        fs::write(dir.join("execution_limits.toml"), "current-limits").unwrap();

        let error = restore_config_snapshot(&before.id).unwrap_err().to_string();

        assert!(error.contains("failed to read snapshot file"), "{error}");
        assert!(error.contains("policy.toml"), "{error}");
        assert_eq!(
            fs::read_to_string(dir.join("hosts.json")).unwrap(),
            "current-hosts"
        );
        assert_eq!(
            fs::read_to_string(dir.join("policy.toml")).unwrap(),
            "current-policy"
        );
        assert_eq!(
            fs::read_to_string(dir.join("execution_limits.toml")).unwrap(),
            "current-limits"
        );
        assert_eq!(fs::read_dir(dir.join(BACKUP_DIR)).unwrap().count(), 1);
    }

    #[test]
    fn snapshot_restore_rejects_invalid_manifests_without_touching_live_or_outside_files() {
        let sandbox = crate::store::TestConfigDir::new("snapshot-invalid-manifest");
        let dir = sandbox.join("live");
        fs::create_dir_all(&dir).unwrap();
        crate::store::set_test_config_dir(&dir);
        fs::write(dir.join("hosts.json"), "current-hosts").unwrap();
        fs::write(dir.join("policy.toml"), "current-policy").unwrap();
        let outside = sandbox.join("victim.txt");
        fs::write(&outside, "outside-original").unwrap();
        let backup = dir.join(BACKUP_DIR).join("invalid");
        fs::create_dir_all(&backup).unwrap();
        fs::write(backup.join("hosts.json"), "snapshot-hosts").unwrap();
        // If traversal were accepted, ../victim.txt would copy this payload
        // over sandbox/victim.txt, outside the live configuration directory.
        fs::write(dir.join(BACKUP_DIR).join("victim.txt"), "bad-payload").unwrap();
        let invalid = [
            serde_json::json!({}),
            serde_json::json!({"files": null}),
            serde_json::json!({"files": "hosts.json"}),
            serde_json::json!({"files": ["hosts.json", 7]}),
            serde_json::json!({"files": ["hosts.json", "hosts.json"]}),
            serde_json::json!({"files": ["hosts.json", "../victim.txt"]}),
            serde_json::json!({"files": ["hosts.json", outside.to_str().unwrap()]}),
            serde_json::json!({"files": ["hosts.json", "known_hosts.json"]}),
            serde_json::json!({"files": ["hosts.json", "secrets.enc"]}),
            serde_json::json!({"files": ["hosts.json", "keys/id_ed25519"]}),
        ];
        for manifest in invalid {
            fs::write(backup.join("backup_manifest.json"), manifest.to_string()).unwrap();
            let error = restore_config_snapshot("invalid").unwrap_err().to_string();
            assert!(error.contains("snapshot"), "{error}");
            assert_eq!(
                fs::read_to_string(dir.join("hosts.json")).unwrap(),
                "current-hosts",
                "invalid manifest must not partially restore: {manifest}"
            );
            assert_eq!(
                fs::read_to_string(dir.join("policy.toml")).unwrap(),
                "current-policy",
                "invalid manifest must not remove absent files: {manifest}"
            );
            assert_eq!(fs::read_to_string(&outside).unwrap(), "outside-original");
            assert_eq!(fs::read_dir(dir.join(BACKUP_DIR)).unwrap().count(), 2);
        }
    }

    #[test]
    #[serial_test::serial]
    fn apply_config_template_rejects_non_syncable_files() {
        let dir = std::env::temp_dir().join(format!("agent2ssh-tmpl-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);

        let result = apply_config_template(&[("daemon.token".to_string(), "x".to_string())]);
        assert!(result.is_err());
        assert!(!dir.join("daemon.token").exists());

        let ok = apply_config_template(&[(
            "execution_limits.toml".to_string(),
            "enabled = true\n".to_string(),
        )]);
        assert!(ok.is_ok());
        assert_eq!(
            fs::read_to_string(dir.join("execution_limits.toml")).unwrap(),
            "enabled = true\n"
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn backup_dir_for_id_rejects_traversal() {
        assert!(backup_dir_for_id("../etc").is_err());
        assert!(backup_dir_for_id("a/b").is_err());
        assert!(backup_dir_for_id("").is_err());
    }
}
