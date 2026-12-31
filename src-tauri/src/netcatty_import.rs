//! Import a Netcatty vault backup into this app's configuration.
//!
//! ## What the input actually is
//!
//! Netcatty is an Electron app. Its "vault backup" file is an envelope whose
//! `payloadData` holds the real `SyncPayload` JSON in one of three encodings:
//!
//! - `plain-json-v1` — the JSON verbatim.
//! - `safeStorage-v1` — `safeStorage.encryptString(raw)` from Electron's main
//!   process, base64'd. That is Chromium's OSCrypt, so the ciphertext starts
//!   with a version tag (`v10` on macOS/Windows, `v11` on Linux) and is
//!   encrypted with a key the OS credential store holds, not with anything in
//!   the file.
//! - `safeStorage-gzip-v1` — the same envelope, but the string passed to
//!   safeStorage is base64(gzip(UTF-8 JSON)) rather than raw JSON.
//!
//! A bare `SyncPayload` JSON is accepted too, which is what a user gets after
//! decrypting the envelope elsewhere.
//!
//! ## Why OSCrypt is reimplemented here
//!
//! There is no library to call: the container is Electron's, and the key lives
//! in Keychain/DPAPI/libsecret. Each platform's scheme is fixed and public, so
//! the cost is one small decryptor per OS rather than a dependency on Electron:
//!
//! - **macOS** — Keychain item `"<app> Safe Storage"` holds a password; the key
//!   is PBKDF2-HMAC-SHA1(password, `"saltysalt"`, 1003, 16) and the payload
//!   after the `v10` tag is AES-128-CBC with sixteen 0x20 bytes as the IV.
//! - **Windows** — two generations share the `v10` tag. Legacy Electron builds
//!   DPAPI-protect the JSON directly (the blob leads with the DPAPI magic).
//!   Modern builds (Electron 42 / Chrome 148 verified against a real backup)
//!   use Chromium's full OSCrypt: `[12-byte GCM nonce | AES-256-GCM ciphertext
//!   | tag]`, with the 32-byte key DPAPI-wrapped in the app's `Local State`
//!   (`os_crypt.encrypted_key`). Both open on the account that encrypted them.
//! - **Linux** — the password comes from libsecret via `secret-tool`, the same
//!   KDF as macOS, and the tag is `v11`.
//!
//! Only the macOS and Windows paths have been verified against real backups.
//! The Linux path is written from the documented scheme and compiles for its
//! target, but running it needs a host of that OS; when the key cannot be read
//! the error says so instead of guessing, and `plain-json-v1` remains the
//! portable fallback.
//!
//! ## What the import keeps, and what it drops
//!
//! Kept: name/host/user/port, password, group, tags, private keys, reusable
//! SSH identities, inherited connection defaults, startup command and snippets.
//! Incremental/selective migration verifies that an ordered Netcatty jump
//! chain can be represented exactly by the target profiles. Legacy full
//! merges retain first-hop mapping with an explicit longer-chain warning.
//!
//! Dropped, and reported: terminal appearance (theme/font/size/charset),
//! `sftpSudo`, vault notes, and port-forwarding rules — this app has no
//! persisted rule store for forwards (`app_state.forwards` is a runtime map),
//! so those are listed with the arguments needed to recreate them instead of
//! being silently discarded.

use crate::store::{self, store_write_lock};
use crate::types::{AppConfig, HostGroup, HostProfile, NetcattyOrigin};
use anyhow::{anyhow, Context, Result};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::io::Read;
use std::path::{Path, PathBuf};
use zeroize::Zeroizing;

/// Default Keychain/libsecret service name. Electron derives it from
/// `app.getName()`, which for this app is the lowercase package name.
/// Windows never consults it (DPAPI is the key source), so it is only
/// compiled where the credential store is consulted.
#[cfg(unix)]
const DEFAULT_SAFE_STORAGE_SERVICE: &str = "netcatty Safe Storage";

// ── Envelope and payload ─────────────────────────────────────────────────────

/// One host as Netcatty stores it. Only the fields this importer maps are
/// named; everything else in the record is ignored on purpose, so a Netcatty
/// upgrade that adds fields does not break the import.
#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattyHost {
    pub id: String,
    pub label: String,
    pub hostname: String,
    #[serde(deserialize_with = "deserialize_host_port")]
    pub port: Option<u16>,
    pub username: String,
    pub password: Option<String>,
    pub group: Option<String>,
    pub tags: Vec<String>,
    pub identity_file_id: Option<String>,
    pub identity_file_paths: Vec<String>,
    pub identity_id: Option<String>,
    pub auth_method: Option<String>,
    pub auth_policy_version: Option<u8>,
    pub save_password: Option<bool>,
    pub host_chain: Option<NetcattyHostChain>,
    pub startup_command: Option<String>,
    pub protocol: Option<String>,
    pub proxy_profile_id: Option<String>,
    pub proxy_config: Option<serde_json::Value>,
    pub direct_proxy: Option<bool>,
    pub proxy: Option<String>,
    pub host_chaining: Option<String>,
}

fn deserialize_host_port<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<Option<u16>, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    if value.is_null() {
        return Ok(None);
    }
    Ok(Some(
        value
            .as_u64()
            .and_then(|port| u16::try_from(port).ok())
            .unwrap_or(0),
    ))
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattyHostChain {
    pub host_ids: Vec<String>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattyKey {
    pub id: String,
    pub label: String,
    pub private_key: String,
    pub public_key: Option<String>,
    pub passphrase: Option<String>,
    pub file_path: Option<String>,
    pub certificate: Option<String>,
    pub category: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattyIdentity {
    pub id: String,
    pub username: String,
    pub auth_method: String,
    pub password: Option<String>,
    pub key_id: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattySnippet {
    pub label: String,
    pub command: String,
    pub description: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattyForwardRule {
    pub label: Option<String>,
    /// Netcatty names this field `type`, so it needs an explicit rename.
    #[serde(rename = "type")]
    pub rule_type: Option<String>,
    pub local_port: Option<u16>,
    pub bind_address: Option<String>,
    pub remote_host: Option<String>,
    pub remote_port: Option<u16>,
    pub host_id: Option<String>,
}

/// The subset of Netcatty's `SyncPayload` this importer consumes.
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SyncPayload {
    pub hosts: Vec<NetcattyHost>,
    pub keys: Vec<NetcattyKey>,
    pub identities: Vec<NetcattyIdentity>,
    pub snippets: Vec<NetcattySnippet>,
    pub custom_groups: Vec<String>,
    pub port_forwarding_rules: Vec<NetcattyForwardRule>,
    pub group_configs: Vec<serde_json::Value>,
}

// ── Options and report ───────────────────────────────────────────────────────

#[derive(Debug, Clone, Default)]
pub struct ImportOptions {
    /// Override the credential-store service name. Needed when the backup was
    /// written by a differently-named build of the app.
    pub service: Option<String>,
    /// Windows OSCrypt only: override the path to Netcatty's `Local State`
    /// file (which carries the DPAPI-wrapped vault key). Defaults to
    /// `%APPDATA%\<Netcatty's user-data dir>\Local State`.
    pub local_state: Option<PathBuf>,
    /// Decode and map everything, write nothing.
    pub dry_run: bool,
    /// Map hosts but leave `password` and `key_path` empty. Keys referenced by
    /// the backup are then not written either.
    pub skip_credentials: bool,
    /// Reconcile by stable source record identity rather than creating a new
    /// alias when a previously imported endpoint changes.
    pub incremental: bool,
    /// Bind confirmation to the exact source and target snapshot.
    pub expected_plan: Option<String>,
    /// Zero-based source record indexes. None means the whole backup.
    pub selected_indices: Option<Vec<usize>>,
    /// Resolve individual conflicts by updating the existing alias or copying.
    pub overwrite_conflicts: Vec<usize>,
    pub copy_conflicts: Vec<usize>,
}

/// One planned/applied disposition per source record, including records that
/// share a label or source ID. Contains connection metadata, never key bytes
/// or passwords.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostImportDisposition {
    pub record_index: usize,
    pub source_id: String,
    pub source_label: String,
    pub hostname: String,
    pub port: u16,
    pub username: Option<String>,
    pub alias: String,
    pub disposition: &'static str,
    pub key_id: Option<String>,
    pub key_path: Option<String>,
    /// The endpoint that will exist after this action, or the existing
    /// destination for an unselected/blocked row when there is one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<HostImportTarget>,
    pub jump_alias: Option<String>,
    pub group: String,
    pub proxy_profile_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub conflict_alias: Option<String>,
    pub reason: String,
    pub changes: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostImportTarget {
    pub alias: String,
    pub hostname: String,
    pub port: u16,
    pub username: Option<String>,
    pub group: String,
    pub key_path: Option<String>,
    pub jump_alias: Option<String>,
    pub proxy_id: Option<String>,
}

impl From<&HostProfile> for HostImportTarget {
    fn from(host: &HostProfile) -> Self {
        Self {
            alias: host.name.clone(),
            hostname: host.host.clone(),
            port: host.port.unwrap_or(22),
            username: host.user.clone(),
            group: host.group.clone(),
            key_path: host.key_path.clone(),
            jump_alias: host.jump_host.clone(),
            proxy_id: host.proxy_id.clone(),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportReport {
    pub dry_run: bool,
    pub hosts_planned: usize,
    pub plan_token: String,
    pub incremental: bool,
    pub hosts_updated: Vec<String>,
    pub hosts_conflicts: Vec<usize>,
    pub hosts_failed: Vec<usize>,
    pub hosts_not_selected: Vec<usize>,
    pub hosts_imported: Vec<String>,
    pub hosts_skipped_existing: Vec<String>,
    pub hosts_dispositions: Vec<HostImportDisposition>,
    /// Imported under a suffixed name because the alias was occupied.
    pub hosts_renamed: Vec<(String, String)>,
    pub keys_written: Vec<String>,
    pub keys_skipped_existing: Vec<String>,
    /// Passwords verified as sealed (`SECRET_REF`) in `hosts.json` after the
    /// write. Zero when the backup carried none.
    pub passwords_sealed: usize,
    pub passphrases_sealed: usize,
    /// Group ids that had to be registered so the hosts would not be folded
    /// into `default` by the save-time normalizer.
    pub groups_created: Vec<String>,
    pub snippets_imported: Vec<String>,
    pub snippets_skipped_existing: Vec<String>,
    pub jump_hosts_linked: usize,
    /// Non-fatal problems: dropped fields, unreachable key material, chains
    /// that cannot be represented.
    pub warnings: Vec<String>,
    /// Forwarding rules, rendered as the command that recreates each one.
    pub forwards_not_imported: Vec<String>,
}

#[derive(Debug, thiserror::Error)]
#[error("Netcatty import plan changed; preview the source and target again before applying")]
pub struct ImportPlanChanged;

/// Only these preflight failures guarantee that import publication has
/// not started. Do not classify a failed commit by searching its prose.
#[derive(Debug, thiserror::Error)]
pub enum ImportCredentialError {
    #[error("the credential store is locked because automatic storage is disabled")]
    Disabled,
    #[error("the automatic credential store key is unavailable; restore the original system or local key")]
    KeyUnavailable,
    #[error("the legacy credential store is locked; recover it with its original master password")]
    LegacyLocked,
    #[error("the credential store is behind hosts.json; restore the matching configuration and credential store")]
    MismatchedPair,
}

fn digest<T: Serialize>(value: &T) -> Result<String> {
    let mut value = serde_json::to_value(value)?;
    value.sort_all_objects();
    Ok(hex::encode(Sha256::digest(serde_json::to_vec(&value)?)))
}

/// Hash the data that can alter the plan. Private contents never leave this
/// routine; the public token is a digest of the whole source and target.
fn target_snapshot(directory: &Path) -> Result<String> {
    fn include(hash: &mut Sha256, path: &Path) -> Result<()> {
        match std::fs::symlink_metadata(path) {
            Ok(meta) if meta.is_file() => {
                hash.update([1]);
                hash.update(meta.len().to_be_bytes());
                let mut file = std::fs::File::open(path)?;
                let mut buffer = [0u8; 65536];
                loop {
                    let count = file.read(&mut buffer)?;
                    if count == 0 {
                        break;
                    }
                    hash.update(&buffer[..count]);
                }
            }
            Ok(meta) if meta.file_type().is_symlink() => {
                hash.update([2]);
                let destination = std::fs::read_link(path)?;
                hash.update(destination.to_string_lossy().as_bytes());
                // The destination of a managed key reference can change too.
                if path.is_file() {
                    let mut file = std::fs::File::open(path)?;
                    let mut link_hash = Sha256::new();
                    let mut buffer = [0u8; 65536];
                    loop {
                        let count = file.read(&mut buffer)?;
                        if count == 0 {
                            break;
                        }
                        link_hash.update(&buffer[..count]);
                    }
                    hash.update(link_hash.finalize());
                }
            }
            Ok(_) => hash.update([3]),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => hash.update([0]),
            Err(error) => return Err(error.into()),
        }
        hash.update([0xff]);
        Ok(())
    }
    let mut hash = Sha256::new();
    for name in ["hosts.json", "secrets.enc", "snippets.json"] {
        include(&mut hash, &directory.join(name))?;
    }
    match std::fs::read_dir(directory.join("keys")) {
        Ok(entries) => {
            let mut entries = entries.collect::<std::io::Result<Vec<_>>>()?;
            entries.sort_by_key(|entry| entry.file_name());
            for entry in entries {
                let name = entry.file_name().to_string_lossy().into_owned();
                hash.update(name.len().to_be_bytes());
                hash.update(name.as_bytes());
                include(&mut hash, &entry.path())?;
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    Ok(hex::encode(hash.finalize()))
}

fn metadata_digest(host: &HostProfile) -> Result<String> {
    digest(&(
        &host.host,
        &host.user,
        host.port.unwrap_or(22),
        &host.group,
        &host.tags,
        &host.jump_host,
        &host.init_command,
    ))
}
fn key_file_digest(path: &str) -> Option<String> {
    let expanded = crate::path_resolver::expand_tilde(path);
    let path = Path::new(&expanded);
    if !path.is_file() {
        return None;
    }
    let mut file = std::fs::File::open(path).ok()?;
    let mut hash = Sha256::new();
    let mut buffer = [0u8; 65536];
    loop {
        let count = file.read(&mut buffer).ok()?;
        if count == 0 {
            break;
        }
        hash.update(&buffer[..count]);
    }
    Some(hex::encode(hash.finalize()))
}

fn credential_digest(
    host: &HostProfile,
    planned_keys: Option<&HashMap<String, String>>,
) -> Result<Option<String>> {
    if [&host.password, &host.passphrase]
        .into_iter()
        .flatten()
        .any(|value| crate::secrets::is_secret_ref(value))
    {
        return Ok(None);
    }
    let key_digest = host.key_path.as_ref().and_then(|path| {
        planned_keys
            .and_then(|keys| keys.get(path).cloned())
            .or_else(|| key_file_digest(path))
    });
    Ok(Some(digest(&(
        &host.key_path,
        key_digest,
        &host.password,
        &host.passphrase,
    ))?))
}
fn source_digest(
    host: &NetcattyHost,
    payload: &SyncPayload,
    options: &ImportOptions,
) -> Result<String> {
    let mut record = serde_json::to_value(host)?;
    if options.skip_credentials {
        for field in [
            "password",
            "identityFileId",
            "identityFilePaths",
            "identityId",
            "authMethod",
            "authPolicyVersion",
            "savePassword",
        ] {
            record.as_object_mut().expect("host object").remove(field);
        }
    }
    let key = if options.skip_credentials {
        None
    } else {
        host.identity_file_id
            .as_ref()
            .and_then(|id| payload.keys.iter().find(|key| &key.id == id))
    };
    digest(&(record, key, options.skip_credentials))
}

fn selected(index: usize, options: &ImportOptions) -> bool {
    options
        .selected_indices
        .as_ref()
        .is_none_or(|indices| indices.contains(&index))
}

fn validate_options(count: usize, options: &ImportOptions) -> Result<()> {
    for index in options
        .selected_indices
        .iter()
        .flatten()
        .chain(&options.overwrite_conflicts)
        .chain(&options.copy_conflicts)
    {
        if *index >= count {
            return Err(anyhow!("source record index {index} is out of range"));
        }
    }
    if options
        .overwrite_conflicts
        .iter()
        .any(|index| options.copy_conflicts.contains(index))
    {
        return Err(anyhow!("a record cannot use both conflict resolutions"));
    }
    if (!options.overwrite_conflicts.is_empty() || !options.copy_conflicts.is_empty())
        && !options.incremental
    {
        return Err(anyhow!("conflict resolution requires incremental mode"));
    }
    if options
        .overwrite_conflicts
        .iter()
        .chain(&options.copy_conflicts)
        .any(|index| !selected(*index, options))
    {
        return Err(anyhow!("conflict resolution requires a selected record"));
    }
    if !options.dry_run
        && (options.incremental || options.selected_indices.is_some())
        && options.expected_plan.is_none()
    {
        return Err(anyhow!(
            "incremental or selective import requires expected_plan from a dry run"
        ));
    }
    Ok(())
}

// ── Entry point ──────────────────────────────────────────────────────────────

/// Read `path`, decode it, and merge it into the configuration.
///
/// Existing hosts win. An alias with the same destination is skipped; a
/// conflicting alias and repeated labels get deterministic suffixes so no
/// distinct source destination is silently omitted.
pub fn import_netcatty_core(path: &Path, options: &ImportOptions) -> Result<ImportReport> {
    // Decode once: the token identifies these exact source bytes, not a
    // second read racing an edit to the selected backup.
    let raw = Zeroizing::new(
        std::fs::read_to_string(path)
            .with_context(|| format!("failed to read {}", path.display()))?,
    );
    let mut payload = decode_backup(&raw, path, |bytes| decode_safe_storage(bytes, options))?;
    let source_issues = resolve_source_dependencies(&mut payload, options);
    validate_options(payload.hosts.len(), options)?;
    let config_dir = store::config_dir()?;
    let _config_lock = if options.dry_run {
        None
    } else {
        Some(store_write_lock()?)
    };
    let _keys_lock = if options.dry_run || options.skip_credentials {
        None
    } else {
        Some(store::lock_config_file(".keys.lock")?)
    };
    let _snippets_lock = if options.dry_run || options.selected_indices.is_some() {
        None
    } else {
        Some(store::lock_config_file(".snippets.lock")?)
    };
    let target = target_snapshot(&config_dir)?;
    if !options.skip_credentials {
        crate::secrets::refresh_for_import();
    }
    let hosts_path = config_dir.join("hosts.json");
    let mut config = if hosts_path.exists() {
        // A preview binding hashes the file bytes. Read the same file rather
        // than trusting a metadata-keyed cache after an external edit.
        store::load_config_from_disk(&hosts_path)?
    } else {
        AppConfig::default()
    };
    let source_key_paths = payload
        .hosts
        .iter()
        .flat_map(|host| host.identity_file_paths.iter().map(String::as_str))
        .chain(
            payload
                .keys
                .iter()
                .filter(|key| key.private_key.trim().is_empty())
                .filter_map(|key| key.file_path.as_deref()),
        );
    let reference_paths: std::collections::BTreeSet<_> = config
        .hosts
        .iter()
        .filter_map(|host| host.key_path.as_deref())
        .chain(source_key_paths)
        .map(str::to_owned)
        .collect();
    let reference_snapshot = || {
        reference_paths
            .iter()
            .map(|path| (path, key_file_digest(path)))
            .collect::<Vec<_>>()
    };
    let referenced_keys = if options.skip_credentials {
        Vec::new()
    } else {
        reference_snapshot()
    };
    let plan_token = digest(&(
        hex::encode(Sha256::digest(raw.as_bytes())),
        target.clone(),
        options.incremental,
        options.skip_credentials,
        &options.service,
        &options.local_state,
        &source_issues,
        &referenced_keys,
        if options.skip_credentials {
            Vec::new()
        } else {
            config
                .hosts
                .iter()
                .map(|host| {
                    (
                        host.password
                            .as_ref()
                            .map(|value| crate::secrets::is_secret_ref(value)),
                        host.passphrase
                            .as_ref()
                            .map(|value| crate::secrets::is_secret_ref(value)),
                    )
                })
                .collect::<Vec<_>>()
        },
    ))?;
    if !options.dry_run
        && options
            .expected_plan
            .as_ref()
            .is_some_and(|expected| expected != &plan_token)
    {
        return Err(ImportPlanChanged.into());
    }

    let mut report = ImportReport {
        dry_run: options.dry_run,
        incremental: options.incremental,
        plan_token,
        hosts_planned: payload.hosts.len(),
        ..Default::default()
    };
    let key_dir = config_dir.join("keys");
    let mut key_plan = plan_keys(&payload, options, &mut report, &key_dir)?;
    if !options.copy_conflicts.is_empty() || !options.overwrite_conflicts.is_empty() {
        let mut unresolved = options.clone();
        unresolved.copy_conflicts.clear();
        unresolved.overwrite_conflicts.clear();
        let (baseline, _) = plan_hosts(
            &payload,
            &key_plan,
            &config,
            &unresolved,
            &source_issues,
            &mut ImportReport::default(),
        )?;
        for index in options
            .copy_conflicts
            .iter()
            .chain(&options.overwrite_conflicts)
        {
            if baseline[*index].disposition.disposition != "conflict" {
                return Err(anyhow!("source record {index} is not conflicted in this plan; review the selection again"));
            }
        }
    }
    let (plans, id_to_name) = plan_hosts(
        &payload,
        &key_plan,
        &config,
        options,
        &source_issues,
        &mut report,
    )?;
    let selected_hosts: Vec<_> = plans
        .iter()
        .filter(|plan| matches!(plan.disposition.disposition, "imported" | "updated"))
        .map(|plan| plan.host.clone())
        .collect();
    let groups = plan_groups(
        &payload,
        &selected_hosts,
        &config.groups,
        options.selected_indices.is_none(),
    );
    report.groups_created = groups.iter().map(|group| group.id.clone()).collect();

    if options.selected_indices.is_some() || options.incremental {
        // A selection imports only its necessary key dependencies. Unselected
        // hosts, snippets and unrelated groups/keys must not change.
        let needed: HashSet<_> = plans
            .iter()
            .filter(|plan| {
                matches!(
                    plan.disposition.disposition,
                    "imported" | "updated" | "skipped_existing"
                )
            })
            .filter_map(|plan| plan.host.key_path.as_deref())
            .collect();
        key_plan.retain(|key| {
            let path = key
                .source_path
                .clone()
                .unwrap_or_else(|| key_dir.join(&key.name));
            // A whole-backup incremental migration may also import standalone
            // keys, but must not write a new key for a conflicted/failed row.
            let standalone = options.selected_indices.is_none()
                && !payload
                    .hosts
                    .iter()
                    .any(|host| host.identity_file_id.as_deref() == Some(key.id.as_str()));
            standalone || needed.contains(path.to_string_lossy().as_ref())
        });
    }
    let snippet_plan = if options.selected_indices.is_none() {
        plan_snippets(&payload, &mut report)
    } else {
        Vec::new()
    };
    let mut snippets = if snippet_plan.is_empty() {
        Vec::new()
    } else {
        crate::snippets::load_snippets()?
    };
    let mut snippets_changed = false;
    for snippet in snippet_plan {
        if snippets
            .iter()
            .any(|existing| existing.name == snippet.name)
        {
            report.snippets_skipped_existing.push(snippet.name);
        } else {
            let snippet = crate::snippets::validate_snippet(snippet)?;
            report.snippets_imported.push(snippet.name.clone());
            snippets.push(snippet);
            snippets_changed = true;
        }
    }
    collect_dropped(&payload, &id_to_name, &mut report);

    let planned_key_digests: HashMap<_, _> = key_plan
        .iter()
        .filter(|key| key.source_path.is_none() && key.write)
        .map(|key| {
            (
                key_dir.join(&key.name).display().to_string(),
                hex::encode(Sha256::digest(key.private_key.as_bytes())),
            )
        })
        .collect();
    let mut config_changed = !groups.is_empty();
    for group in groups {
        if !config.groups.iter().any(|existing| existing.id == group.id) {
            config.groups.push(group);
        }
    }
    let mut with_password = 0;
    let mut with_passphrase = 0;
    let mut credentials_to_verify = Vec::new();
    let mut replaced = Vec::new();
    for plan in plans {
        let d = &plan.disposition;
        match d.disposition {
            "imported" | "updated" => {
                if d.disposition == "imported" {
                    report.hosts_imported.push(d.alias.clone());
                    if d.alias != sanitize_name(&d.source_label, "netcatty-host") {
                        report
                            .hosts_renamed
                            .push((d.source_label.clone(), d.alias.clone()));
                    }
                } else {
                    report.hosts_updated.push(d.alias.clone());
                    replaced.push(d.alias.clone());
                }
                if d.jump_alias.is_some() {
                    report.jump_hosts_linked += 1;
                }
                let old = config.hosts.iter().find(|host| host.name == plan.host.name);
                let password_changed = !options.skip_credentials
                    && plan
                        .host
                        .password
                        .as_ref()
                        .is_some_and(|password| !crate::secrets::is_secret_ref(password))
                    && old.and_then(|host| host.password.as_ref()) != plan.host.password.as_ref();
                let passphrase_changed = !options.skip_credentials
                    && plan
                        .host
                        .passphrase
                        .as_ref()
                        .is_some_and(|passphrase| !crate::secrets::is_secret_ref(passphrase))
                    && old.and_then(|host| host.passphrase.as_ref())
                        != plan.host.passphrase.as_ref();
                with_password += usize::from(password_changed);
                with_passphrase += usize::from(passphrase_changed);
                if password_changed || passphrase_changed {
                    credentials_to_verify.push((
                        d.alias.clone(),
                        password_changed,
                        passphrase_changed,
                    ));
                }
                if let Some(current) = config
                    .hosts
                    .iter_mut()
                    .find(|host| host.name == plan.host.name)
                {
                    *current = plan.host.clone();
                } else {
                    config.hosts.push(plan.host.clone());
                }
                config_changed = true;
            }
            "skipped_existing" => report.hosts_skipped_existing.push(d.alias.clone()),
            "conflict" => report.hosts_conflicts.push(d.record_index),
            "failed" => report.hosts_failed.push(d.record_index),
            "not_selected" => report.hosts_not_selected.push(d.record_index),
            _ => unreachable!(),
        }
        if plan.link_origin
            && plan.unique_id
            && matches!(d.disposition, "imported" | "updated" | "skipped_existing")
        {
            let target = if d.disposition == "skipped_existing" {
                config
                    .hosts
                    .iter()
                    .find(|host| host.name == d.alias)
                    .unwrap_or(&plan.host)
            } else {
                &plan.host
            };
            let credentials = if options.skip_credentials {
                config
                    .netcatty_origins
                    .get(&d.source_id)
                    .and_then(|origin| origin.credential_digest.clone())
                    .or(credential_digest(target, Some(&planned_key_digests))?)
            } else {
                credential_digest(target, Some(&planned_key_digests))?
            };
            let next = NetcattyOrigin {
                alias: d.alias.clone(),
                source_digest: plan.source_digest,
                metadata_digest: metadata_digest(target)?,
                credential_digest: credentials,
            };
            if config.netcatty_origins.get(&d.source_id) != Some(&next) {
                config.netcatty_origins.insert(d.source_id.clone(), next);
                config_changed = true;
            }
        }
        report.hosts_dispositions.push(plan.disposition);
    }
    for key in &key_plan {
        if key.source_path.is_some() {
            continue;
        }
        if key.write {
            report.keys_written.push(key.name.clone());
        } else {
            report.keys_skipped_existing.push(key.name.clone());
        }
    }

    // Detect even a preview racing another writer. In apply mode the normal
    // config/key/snippet locks remain held until publication.
    if target_snapshot(&config_dir)? != target
        || (!options.skip_credentials && reference_snapshot() != referenced_keys)
    {
        return Err(ImportPlanChanged.into());
    }
    if options.dry_run {
        return Ok(report);
    }
    if config_changed && config.secrets_generation > crate::secrets::store_generation().unwrap_or(0)
    {
        return Err(ImportCredentialError::MismatchedPair.into());
    }
    if with_password + with_passphrase > 0 {
        // The reviewed write is the first point at which an empty profile
        // may create its automatic store. Do this before publishing SSH keys.
        if !crate::secrets::can_store_credentials() {
            let status = crate::secrets::store_status();
            return Err(if !status.automatic {
                ImportCredentialError::Disabled
            } else if status.key_missing {
                ImportCredentialError::KeyUnavailable
            } else {
                ImportCredentialError::LegacyLocked
            }
            .into());
        }
        crate::secrets::prepare_store()?;
    }

    for key in &key_plan {
        if key.source_path.is_none() && key.write {
            write_key(key)?;
        }
    }
    if config_changed {
        config.hosts.sort_by(|a, b| a.name.cmp(&b.name));
        store::save_imported_config_unlocked(&config, &replaced)?;
    }
    if with_password + with_passphrase > 0 {
        let disk = store::host_privilege::read_disk_config(&config_dir.join("hosts.json"))?.config;
        if credentials_to_verify
            .iter()
            .any(|(alias, password, passphrase)| {
                disk.hosts
                    .iter()
                    .find(|host| &host.name == alias)
                    .is_none_or(|host| {
                        (*password
                            && !host
                                .password
                                .as_deref()
                                .is_some_and(crate::secrets::is_resolvable_secret_ref))
                            || (*passphrase
                                && !host
                                    .passphrase
                                    .as_deref()
                                    .is_some_and(crate::secrets::is_resolvable_secret_ref))
                    })
            })
        {
            return Err(anyhow!(
                "a credential could not be verified as sealed in hosts.json"
            ));
        }
        report.passwords_sealed = with_password;
        report.passphrases_sealed = with_passphrase;
    }
    if snippets_changed {
        crate::snippets::save_snippets_unlocked(&snippets)?;
    }
    Ok(report)
}

// ── Decoding ─────────────────────────────────────────────────────────────────

// Match the limits of Netcatty's vaultBackupBridge.cjs. A valid backup
// containing history may expand far beyond the compressed size limit.
const MAX_GZIP_BYTES: usize = 25 * 1024 * 1024;
const MAX_JSON_BYTES: usize = 128 * 1024 * 1024;

fn expand_backup(encoded: &[u8], limit: usize) -> Result<Zeroizing<Vec<u8>>> {
    let too_large = || anyhow!("Netcatty compressed payload exceeds 25 MiB");
    if encoded.len() > MAX_GZIP_BYTES.div_ceil(3) * 4 {
        return Err(too_large());
    }
    let compressed = Zeroizing::new(
        base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .context("invalid base64 in compressed Netcatty payload")?,
    );
    if compressed.len() > MAX_GZIP_BYTES {
        return Err(too_large());
    }
    // Read through EOF to check gzip integrity, even if the JSON ends earlier.
    let mut json = Zeroizing::new(Vec::new());
    flate2::read::MultiGzDecoder::new(compressed.as_slice())
        .take(limit as u64 + 1)
        .read_to_end(&mut json)
        .context("invalid or truncated gzip data in Netcatty backup")?;
    if json.len() > limit {
        return Err(anyhow!("expanded Netcatty payload exceeds {limit} bytes"));
    }
    Ok(json)
}

#[cfg(test)]
fn read_backup(path: &Path, options: &ImportOptions) -> Result<SyncPayload> {
    read_backup_with(path, |bytes| decode_safe_storage(bytes, options))
}

#[cfg(test)]
fn read_backup_with(
    path: &Path,
    decrypt: impl FnOnce(&[u8]) -> Result<Vec<u8>>,
) -> Result<SyncPayload> {
    let raw = Zeroizing::new(
        std::fs::read_to_string(path)
            .with_context(|| format!("failed to read {}", path.display()))?,
    );
    decode_backup(&raw, path, decrypt)
}

fn decode_backup(
    raw: &str,
    path: &Path,
    decrypt: impl FnOnce(&[u8]) -> Result<Vec<u8>>,
) -> Result<SyncPayload> {
    let value: serde_json::Value = serde_json::from_str(raw)
        .with_context(|| format!("{} is not valid JSON", path.display()))?;

    // A broken envelope must not be accepted as an empty bare SyncPayload.
    if value.get("payloadData").is_none() && value.get("payloadEncoding").is_none() {
        return serde_json::from_value(value).with_context(|| {
            format!("{} is not a Netcatty backup or SyncPayload", path.display())
        });
    }
    let data = value
        .get("payloadData")
        .and_then(|v| v.as_str())
        .context("Netcatty backup requires a string payloadData")?;

    let encoding = value
        .get("payloadEncoding")
        .and_then(|v| v.as_str())
        .unwrap_or("plain-json-v1");

    let json = match encoding {
        "plain-json-v1" => Zeroizing::new(data.as_bytes().to_vec()),
        "safeStorage-v1" | "safeStorage-gzip-v1" => {
            let ciphertext = base64::engine::general_purpose::STANDARD
                .decode(data)
                .context("payloadData is not valid base64")?;
            let plain = Zeroizing::new(decrypt(&ciphertext)?);
            if encoding == "safeStorage-gzip-v1" {
                expand_backup(&plain, MAX_JSON_BYTES)?
            } else {
                plain
            }
        }
        other => {
            return Err(anyhow!(
                "unsupported payloadEncoding '{other}' (expected plain-json-v1, safeStorage-v1 or safeStorage-gzip-v1)"
            ))
        }
    };

    serde_json::from_slice(&json).context("the decoded payload is not a Netcatty SyncPayload")
}

/// Decrypt Chromium OSCrypt output. Each platform has its own key source but
/// the same call shape, so the tag check lives here and the cipher work is
/// delegated.
fn decode_safe_storage(payload: &[u8], options: &ImportOptions) -> Result<Vec<u8>> {
    #[cfg(target_os = "macos")]
    {
        let service = options
            .service
            .as_deref()
            .unwrap_or(DEFAULT_SAFE_STORAGE_SERVICE);
        let password = keychain_password(service)?;
        let tag = payload
            .get(..3)
            .ok_or_else(|| anyhow!("the encrypted payload is too short to carry a version tag"))?;
        if tag != b"v10" {
            return Err(anyhow!(
                "unsupported OSCrypt tag {:?} (expected v10)",
                String::from_utf8_lossy(tag)
            ));
        }
        return aes_128_cbc_decrypt(&password, &payload[3..]);
    }

    #[cfg(target_os = "windows")]
    {
        // Two generations of Electron safeStorage share the `v10` tag:
        //
        // - Legacy builds DPAPI-protected the JSON directly, so the blob is a
        //   CryptProtectData output (leading `01 00 00 00 D0 8C 9D DF …`).
        // - Modern builds (Electron 42 verified against a real vault backup)
        //   use Chromium's full OSCrypt: the blob is
        //   `[12-byte GCM nonce | AES-256-GCM ciphertext | 16-byte tag]`, and
        //   the 32-byte key is DPAPI-wrapped in the app's `Local State`
        //   (`os_crypt.encrypted_key`, `"DPAPI"`-prefixed base64). Same user +
        //   machine required, which is why a same-account backup still opens.
        let blob = payload.strip_prefix(b"v10").unwrap_or(payload);
        if blob.starts_with(&DPAPI_BLOB_MAGIC) {
            return dpapi_unprotect(blob);
        }
        return oscrypt_windows_unprotect(blob, options.local_state.as_deref());
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let service = options
            .service
            .as_deref()
            .unwrap_or(DEFAULT_SAFE_STORAGE_SERVICE);
        let password = libsecret_password(service)?;
        let tag = payload
            .get(..3)
            .ok_or_else(|| anyhow!("the encrypted payload is too short to carry a version tag"))?;
        if tag != b"v11" && tag != b"v10" {
            return Err(anyhow!(
                "unsupported OSCrypt tag {:?} (expected v10 or v11)",
                String::from_utf8_lossy(tag)
            ));
        }
        return aes_128_cbc_decrypt(&password, &payload[3..]);
    }

    #[allow(unreachable_code)]
    Err(anyhow!(
        "safeStorage decryption is not implemented for this platform; \
         export a plain JSON backup from Netcatty instead"
    ))
}

// ── Cipher primitives ────────────────────────────────────────────────────────

/// PBKDF2-HMAC-SHA1, the derivation Chromium fixes for its OSCrypt key. ~20
/// lines over `hmac` beats adding a KDF crate whose digest major would have to
/// agree with ours.
///
/// `unix` or `test`, because those are its only users: macOS and Linux derive
/// their OSCrypt key this way, while Windows hands the payload to DPAPI and
/// never derives anything. The tests call it directly to pin the RFC 6070
/// vectors, which is the one reason it is still compiled on Windows.
#[cfg(any(unix, test))]
fn pbkdf2_hmac_sha1(password: &[u8], salt: &[u8], iterations: u32, output: &mut [u8]) {
    use hmac::{Hmac, KeyInit, Mac};
    use sha1::Sha1;
    type HmacSha1 = Hmac<Sha1>;

    let iterations = iterations.max(1);
    let mut block: u32 = 1;
    let mut written = 0;
    while written < output.len() {
        let mut mac = HmacSha1::new_from_slice(password).expect("HMAC accepts any key length");
        mac.update(salt);
        mac.update(&block.to_be_bytes());
        let mut u = mac.finalize().into_bytes().to_vec();
        let mut t = u.clone();
        for _ in 1..iterations {
            let mut mac = HmacSha1::new_from_slice(password).expect("HMAC accepts any key length");
            mac.update(&u);
            u = mac.finalize().into_bytes().to_vec();
            for (a, b) in t.iter_mut().zip(u.iter()) {
                *a ^= *b;
            }
        }
        let take = (output.len() - written).min(t.len());
        output[written..written + take].copy_from_slice(&t[..take]);
        written += take;
        block += 1;
    }
}

/// AES-128-CBC with the OSCrypt parameters: key from PBKDF2 over the store
/// password, a fixed sixteen-space IV, PKCS#7 padding. macOS and Linux both
/// use this; Windows hands the payload straight to DPAPI instead.
#[cfg(unix)]
fn aes_128_cbc_decrypt(password: &str, ciphertext: &[u8]) -> Result<Vec<u8>> {
    use aes::cipher::{BlockCipherDecrypt, BlockSizeUser, KeyInit};
    use aes::Aes128;

    const SALT: &[u8] = b"saltysalt";
    const ITERATIONS: u32 = 1003;

    let mut key = [0u8; 16];
    pbkdf2_hmac_sha1(password.as_bytes(), SALT, ITERATIONS, &mut key);
    let iv = [0x20u8; 16];

    let block_size = <Aes128 as BlockSizeUser>::block_size();
    if ciphertext.is_empty() || !ciphertext.len().is_multiple_of(block_size) {
        return Err(anyhow!(
            "the encrypted body is not a whole number of AES blocks"
        ));
    }
    let cipher = Aes128::new_from_slice(&key).map_err(|_| anyhow!("invalid AES key length"))?;

    let mut previous = iv.to_vec();
    let mut plain = Vec::with_capacity(ciphertext.len());
    for chunk in ciphertext.chunks_exact(block_size) {
        let mut block = chunk.to_vec();
        // `chunks_exact(block_size)` guarantees the length, so this cannot fail;
        // the conversion is `TryFrom` because `from_mut_slice` is deprecated.
        let block_ref: &mut aes::cipher::Block<Aes128> = block
            .as_mut_slice()
            .try_into()
            .map_err(|_| anyhow!("AES block has the wrong length"))?;
        cipher.decrypt_block(block_ref);
        for (index, byte) in block.iter().enumerate() {
            plain.push(byte ^ previous[index]);
        }
        previous = chunk.to_vec();
    }

    let pad = *plain
        .last()
        .ok_or_else(|| anyhow!("the decrypted payload is empty"))? as usize;
    if pad == 0
        || pad > block_size
        || pad > plain.len()
        || plain[plain.len() - pad..]
            .iter()
            .any(|b| *b as usize != pad)
    {
        return Err(anyhow!(
            "the store password did not decrypt this payload (padding is invalid) — \
             the backup may come from a different app name or another machine"
        ));
    }
    plain.truncate(plain.len() - pad);
    Ok(plain)
}

// ── Platform key sources ─────────────────────────────────────────────────────

/// How long to wait for the OS credential store before giving up.
///
/// Reading the key can raise an interactive prompt (macOS shows `SecurityAgent`
/// the first time a given binary asks, or after "Allow once" expires). Without a
/// deadline a scripted import would hang forever with nothing on stdout to
/// explain why, so the wait is bounded and the timeout says what to approve.
#[cfg(unix)]
const KEY_LOOKUP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

/// Run `program` with `args`, returning its stdout, and give up after
/// [`KEY_LOOKUP_TIMEOUT`].
#[cfg(unix)]
fn run_with_timeout(program: &str, args: &[&str], hint: &str) -> Result<Vec<u8>> {
    use std::io::Read;
    use std::process::{Command, Stdio};
    use std::time::Instant;

    let mut child = Command::new(program)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .with_context(|| format!("failed to run `{program}`"))?;

    let deadline = Instant::now() + KEY_LOOKUP_TIMEOUT;
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < deadline => {
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(anyhow!(
                    "`{program}` did not answer within {}s. {hint}",
                    KEY_LOOKUP_TIMEOUT.as_secs()
                ));
            }
            Err(error) => {
                return Err(error).with_context(|| format!("failed to wait for `{program}`"))
            }
        }
    }

    // The child has exited, so draining the pipes cannot block on it.
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    if let Some(mut pipe) = child.stdout.take() {
        pipe.read_to_end(&mut stdout).ok();
    }
    if let Some(mut pipe) = child.stderr.take() {
        pipe.read_to_end(&mut stderr).ok();
    }
    let status = child.wait()?;
    if !status.success() {
        return Err(anyhow!(
            "`{program}` failed ({}): {}",
            status,
            String::from_utf8_lossy(&stderr).trim()
        ));
    }
    Ok(stdout)
}

#[cfg(target_os = "macos")]
fn keychain_password(service: &str) -> Result<String> {
    let stdout = match run_with_timeout(
        "security",
        &["find-generic-password", "-s", service, "-w"],
        "macOS is most likely showing a Keychain access prompt for this binary — approve it \
         (choosing \"Always Allow\" makes later runs silent), then re-run the import. \
         Running `security find-generic-password -s \"<service>\" -w` once in a terminal \
         does the same thing.",
    ) {
        Ok(stdout) => stdout,
        Err(error) => {
            return Err(error.context(format!(
                "no readable Keychain entry named '{service}' — the backup may have been \
                 encrypted on another machine, or by a build with a different app name. \
                 Pass --service <name> to override, or export a plain JSON backup from Netcatty."
            )))
        }
    };
    Ok(String::from_utf8(stdout)
        .context("the Keychain password is not UTF-8")?
        .trim()
        .to_string())
}

#[cfg(all(unix, not(target_os = "macos")))]
fn libsecret_password(service: &str) -> Result<String> {
    let stdout = match run_with_timeout(
        "secret-tool",
        &["lookup", "application", service],
        "the desktop keyring may be prompting for unlock; unlock it and re-run the import.",
    ) {
        Ok(stdout) => stdout,
        Err(error) => {
            return Err(error.context(format!(
                "libsecret has no readable entry for '{service}'. Pass --service <name> to \
                 override, or export a plain JSON backup from Netcatty."
            )))
        }
    };
    if stdout.is_empty() {
        return Err(anyhow!(
            "libsecret returned an empty password for '{service}'"
        ));
    }
    Ok(String::from_utf8(stdout)
        .context("the libsecret password is not UTF-8")?
        .trim()
        .to_string())
}

#[cfg(target_os = "windows")]
fn dpapi_unprotect(blob: &[u8]) -> Result<Vec<u8>> {
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{CryptUnprotectData, CRYPT_INTEGER_BLOB};

    // Not `mut`: the API takes this blob by `*const`, so only the cast to the
    // struct's `*mut u8` field type is needed, not a mutable binding.
    let input = CRYPT_INTEGER_BLOB {
        cbData: blob.len() as u32,
        pbData: blob.as_ptr() as *mut u8,
    };
    let mut output = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: std::ptr::null_mut(),
    };
    // SAFETY: both blobs point at live buffers for the duration of the call;
    // the output buffer is allocated by the API and released with LocalFree.
    let ok = unsafe {
        CryptUnprotectData(
            &input as *const _,
            std::ptr::null_mut(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            0,
            &mut output as *mut _,
        )
    };
    if ok == 0 {
        return Err(anyhow!(
            "DPAPI could not unseal the payload — it was encrypted under another Windows \
             user or machine. Export a plain JSON backup from Netcatty instead."
        ));
    }
    // SAFETY: on success the API set pbData/cbData to a LocalAlloc'd buffer.
    let plain = unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) };
    let owned = plain.to_vec();
    unsafe {
        LocalFree(output.pbData.cast());
    }
    Ok(owned)
}

/// Leading bytes of every `CryptProtectData` output blob.
#[cfg(target_os = "windows")]
const DPAPI_BLOB_MAGIC: [u8; 20] = [
    0x01, 0x00, 0x00, 0x00, 0xD0, 0x8C, 0x9D, 0xDF, 0x01, 0x15, 0xD1, 0x11, 0x8C, 0x7A, 0x00, 0xC0,
    0x4F, 0xC2, 0x97, 0xEB,
];

/// Decrypt a modern-Electron OSCrypt blob on Windows.
///
/// The blob is `[12-byte GCM nonce | AES-256-GCM ciphertext | 16-byte tag]`;
/// the 32-byte key is DPAPI-wrapped inside the app's `Local State` under
/// `os_crypt.encrypted_key` (`"DPAPI"`-prefixed base64). Verified end-to-end
/// against a real Netcatty vault backup (Electron 42 / Chrome 148).
#[cfg(target_os = "windows")]
fn oscrypt_windows_unprotect(blob: &[u8], local_state: Option<&Path>) -> Result<Vec<u8>> {
    use aes_gcm::aead::{Aead, KeyInit};
    use aes_gcm::{Aes256Gcm, Key, Nonce};

    const NONCE_LEN: usize = 12;
    const TAG_LEN: usize = 16;
    if blob.len() < NONCE_LEN + TAG_LEN + 1 {
        return Err(anyhow!(
            "the safeStorage payload is too short to be either a DPAPI blob or an \
             OSCrypt GCM message ({} bytes after the version tag)",
            blob.len()
        ));
    }
    let (nonce, rest) = blob.split_at(NONCE_LEN);
    let (ciphertext, tag) = rest.split_at(rest.len() - TAG_LEN);
    let mut nonce_bytes = [0u8; NONCE_LEN];
    nonce_bytes.copy_from_slice(nonce);

    let key = oscrypt_windows_key(local_state)?;
    let key = Key::<Aes256Gcm>::from(key);
    let cipher = Aes256Gcm::new(&key);
    let mut message = ciphertext.to_vec();
    message.extend_from_slice(tag);
    cipher
        .decrypt(&Nonce::from(nonce_bytes), message.as_slice())
        .map_err(|_| {
            anyhow!(
                "the OSCrypt payload failed AES-GCM authentication — the backup was most \
                 likely encrypted under another Windows user or machine (or Netcatty has \
                 reinstalled under a rebuilt profile). Export a plain JSON backup from \
                 Netcatty on the machine that owns the data instead."
            )
        })
}

/// Read and DPAPI-unprotect the 32-byte OSCrypt vault key.
#[cfg(target_os = "windows")]
fn oscrypt_windows_key(local_state: Option<&Path>) -> Result<[u8; 32]> {
    let path = match local_state {
        Some(path) => path.to_path_buf(),
        None => default_local_state_path()?,
    };
    let raw = std::fs::read_to_string(&path).with_context(|| {
        format!(
            "failed to read Netcatty's Local State at {} — Netcatty must have run under \
             this Windows account at least once for the key to exist",
            path.display()
        )
    })?;
    let value: serde_json::Value = serde_json::from_str(&raw)
        .with_context(|| format!("{} is not valid JSON", path.display()))?;
    let encoded = value
        .get("os_crypt")
        .and_then(|os| os.get("encrypted_key"))
        .and_then(|key| key.as_str())
        .ok_or_else(|| {
            anyhow!(
                "{} carries no os_crypt.encrypted_key — this Netcatty build predates the \
                 OSCrypt key file, or the profile was created under another account",
                path.display()
            )
        })?;
    let wrapped = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .context("os_crypt.encrypted_key is not valid base64")?;
    let wrapped = wrapped
        .strip_prefix(b"DPAPI")
        .ok_or_else(|| anyhow!("os_crypt.encrypted_key is missing the DPAPI prefix"))?;
    let key = dpapi_unprotect(wrapped)
        .context("the OSCrypt key could not be DPAPI-unprotected under this account")?;
    key.try_into().map_err(|shorter: Vec<u8>| {
        anyhow!(
            "the DPAPI-unprotected OSCrypt key is {} bytes, expected 32",
            shorter.len()
        )
    })
}

/// `%APPDATA%\netcatty\Local State` — Electron's user-data dir for Netcatty.
#[cfg(target_os = "windows")]
fn default_local_state_path() -> Result<PathBuf> {
    let appdata = std::env::var("APPDATA")
        .map_err(|_| anyhow!("APPDATA is not set — cannot locate Netcatty's Local State"))?;
    Ok(PathBuf::from(appdata).join("netcatty").join("Local State"))
}

// ── Planning ─────────────────────────────────────────────────────────────────
// Resolve the subset of Netcatty's inherited settings used by the importer.
// The source stores group defaults separately, walking root → child. A host
// can explicitly choose a direct proxy or a different identity.
fn group_defaults(group: &str, configs: &[serde_json::Value]) -> Result<NetcattyHost> {
    const AUTH_FIELDS: &[&str] = &[
        "username",
        "password",
        "savePassword",
        "authMethod",
        "identityFileId",
        "identityFilePaths",
    ];
    let mut merged = serde_json::Map::new();
    let mut path = String::new();
    for component in group.split('/').filter(|part| !part.is_empty()) {
        if !path.is_empty() {
            path.push('/');
        }
        path.push_str(component);
        let Some(config) = configs
            .iter()
            .rev()
            .find(|config| config["path"] == path)
            .and_then(serde_json::Value::as_object)
        else {
            continue;
        };
        if config.contains_key("identityId")
            || (AUTH_FIELDS.iter().any(|field| config.contains_key(*field))
                && merged.remove("identityId").is_some())
        {
            for field in AUTH_FIELDS {
                merged.remove(*field);
            }
        }
        let direct = config
            .get("directProxy")
            .and_then(serde_json::Value::as_bool)
            == Some(true);
        if direct {
            merged.remove("proxyProfileId");
            merged.remove("proxyConfig");
        } else if config.contains_key("proxyProfileId") || config.contains_key("proxyConfig") {
            merged.remove("directProxy");
            merged.remove("proxyProfileId");
            merged.remove("proxyConfig");
        }
        for (field, value) in config {
            if direct && matches!(field.as_str(), "proxyProfileId" | "proxyConfig") {
                continue;
            }
            if !value.is_null() {
                merged.insert(field.clone(), value.clone());
            }
        }
    }
    Ok(serde_json::from_value(serde_json::Value::Object(merged))?)
}

fn resolve_source_dependencies(
    payload: &mut SyncPayload,
    options: &ImportOptions,
) -> Vec<Vec<String>> {
    let mut issues = Vec::with_capacity(payload.hosts.len());
    for host in &mut payload.hosts {
        let mut row = Vec::new();
        host.identity_file_id = host
            .identity_file_id
            .take()
            .filter(|id| !id.trim().is_empty());
        host.proxy_profile_id = host
            .proxy_profile_id
            .take()
            .filter(|id| !id.trim().is_empty());
        host.auth_method = host
            .auth_method
            .take()
            .filter(|method| !method.trim().is_empty());
        host.identity_file_paths
            .retain(|path| !path.trim().is_empty());
        if let Some(group) = host.group.as_deref() {
            match group_defaults(group, &payload.group_configs) {
                Ok(defaults) => {
                    host.port = host.port.or(defaults.port);
                    host.protocol = host.protocol.take().or(defaults.protocol);
                    host.host_chain = host.host_chain.take().or(defaults.host_chain);
                    host.startup_command = host.startup_command.take().or(defaults.startup_command);
                    if host.direct_proxy != Some(true)
                        && host.proxy_profile_id.is_none()
                        && host.proxy_config.is_none()
                        && defaults.direct_proxy != Some(true)
                    {
                        host.proxy_profile_id = defaults.proxy_profile_id;
                        host.proxy_config = defaults.proxy_config;
                    }
                    let manual = (!host.username.trim().is_empty()
                        && host.username.trim() != "root")
                        || host.password.is_some()
                        || host.save_password == Some(false)
                        || host.identity_file_id.is_some()
                        || !host.identity_file_paths.is_empty()
                        || (host.auth_policy_version == Some(1) && host.auth_method.is_some());
                    let own_identity = host.identity_id.as_deref().is_some_and(|id| !id.is_empty());
                    let inherited_identity = defaults
                        .identity_id
                        .as_deref()
                        .is_some_and(|id| !id.is_empty());
                    if !(own_identity
                        || inherited_identity
                            && (host.identity_id.as_deref() == Some("") || manual))
                    {
                        if host.username.trim().is_empty() {
                            host.username = defaults.username;
                        }
                        if host.save_password != Some(false) && host.password.is_none() {
                            host.password = defaults.password;
                        }
                        host.identity_id = host.identity_id.take().or(defaults.identity_id);
                        host.identity_file_id =
                            host.identity_file_id.take().or(defaults.identity_file_id);
                        if host.identity_file_paths.is_empty() {
                            host.identity_file_paths = defaults.identity_file_paths;
                        }
                        host.auth_method = host.auth_method.take().or(defaults.auth_method);
                    }
                }
                Err(_) => row.push(
                    "invalid group defaults; review the inherited connection settings".into(),
                ),
            }
        }
        if host.direct_proxy == Some(true) {
            host.proxy_profile_id = None;
            host.proxy_config = None;
            host.proxy = None;
        }
        if host
            .proxy_profile_id
            .as_deref()
            .is_some_and(|id| !id.is_empty())
            || host.proxy_config.is_some()
            || host.proxy.as_deref().is_some_and(|proxy| !proxy.is_empty())
        {
            row.push("proxy relationship is unsupported; review the source route".into());
        }
        if host.host_chain.is_none()
            && host
                .host_chaining
                .as_deref()
                .is_some_and(|id| !id.is_empty())
        {
            row.push(
                "legacy jump-host relationship is unsupported; review the source route".into(),
            );
        }
        if let Some(id) = host.identity_id.as_deref().filter(|id| !id.is_empty()) {
            let mut identities = payload
                .identities
                .iter()
                .filter(|identity| identity.id == id);
            match (identities.next(), identities.next()) {
                (Some(identity), None) => {
                    if !identity.username.trim().is_empty() {
                        host.username = identity.username.clone();
                    }
                    if identity.auth_method == "password" {
                        host.identity_file_id = None;
                        host.identity_file_paths.clear();
                    } else if let Some(key_id) = &identity.key_id {
                        host.identity_file_id = Some(key_id.clone());
                        host.identity_file_paths.clear();
                    }
                    host.password = identity.password.clone().or_else(|| host.password.take());
                    if !options.skip_credentials && identity.auth_method == "certificate" {
                        row.push("referenced SSH identity requires a certificate; configure it separately".into());
                    }
                }
                _ => row.push("referenced SSH identity is missing or ambiguous".into()),
            }
        }
        if (strict_migration(options) || host.auth_policy_version == Some(1))
            && host.auth_method.as_deref() == Some("password")
            && host.identity_id.as_deref().is_none_or(str::is_empty)
        {
            host.identity_file_id = None;
            host.identity_file_paths.clear();
        }
        if !options.skip_credentials {
            if host.identity_file_id.is_none() || !strict_migration(options) {
                if host.identity_file_paths.len() > 1 {
                    row.push(
                        "multiple identity file paths cannot be represented by one host key".into(),
                    );
                }
                if let Some(path) = host.identity_file_paths.first() {
                    if !Path::new(&crate::path_resolver::expand_tilde(path)).is_file() {
                        row.push("referenced identity file is unavailable on this machine".into());
                    }
                }
            }
            if let Some(id) = &host.identity_file_id {
                let mut keys = payload.keys.iter().filter(|key| &key.id == id);
                match (keys.next(), keys.next()) {
                    (Some(key), None) => {
                        if key
                            .certificate
                            .as_ref()
                            .is_some_and(|certificate| !certificate.is_empty())
                            || key.category.as_deref() == Some("certificate")
                        {
                            row.push("referenced SSH certificate is unsupported".into());
                        }
                        if key.private_key.trim().is_empty()
                            && key.file_path.as_ref().is_none_or(|path| {
                                !Path::new(&crate::path_resolver::expand_tilde(path)).is_file()
                            })
                        {
                            row.push(
                                "referenced key material is unavailable on this machine".into(),
                            );
                        }
                    }
                    _ => row.push("referenced key ID is missing or ambiguous".into()),
                }
            }
        }
        issues.push(row);
    }
    issues
}

fn strict_migration(options: &ImportOptions) -> bool {
    options.incremental || options.selected_indices.is_some()
}

struct PlannedKey {
    /// Netcatty's key id, kept so a host's `identityFileId` resolves to the
    /// right plan even when an earlier key was skipped.
    id: String,
    name: String,
    private_key: String,
    public_key: Option<String>,
    passphrase: Option<String>,
    /// Set when the backup referenced an on-disk key instead of embedding it.
    source_path: Option<PathBuf>,
    write: bool,
}

/// Existing aliases with numbered suffixes are considered even across gaps.
/// This keeps an unchanged source idempotent after an intermediate alias is removed.
fn suffixed_aliases<'a>(base: &str, names: impl Iterator<Item = &'a str>) -> Vec<&'a str> {
    let mut matches: Vec<_> = names
        .filter_map(|name| {
            if name == base {
                return Some((1, name));
            }
            let suffix = name.strip_prefix(base)?.strip_prefix('-')?;
            let number: usize = suffix.parse().ok()?;
            (number >= 2 && suffix == number.to_string()).then_some((number, name))
        })
        .collect();
    matches.sort_unstable_by_key(|(number, _)| *number);
    matches.into_iter().map(|(_, name)| name).collect()
}

fn plan_keys(
    payload: &SyncPayload,
    options: &ImportOptions,
    report: &mut ImportReport,
    directory: &Path,
) -> Result<Vec<PlannedKey>> {
    if options.skip_credentials {
        return Ok(Vec::new());
    }
    let existing: HashSet<String> = match std::fs::read_dir(directory) {
        Ok(entries) => entries
            .map(|entry| entry.map(|entry| entry.file_name().to_string_lossy().into_owned()))
            .collect::<std::io::Result<_>>()?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => HashSet::new(),
        Err(error) => return Err(error.into()),
    };
    // Reserve both halves of every pair and compare case-insensitively, so
    // one plan is safe on case-insensitive macOS/Windows filesystems too.
    let mut occupied: HashSet<String> = existing.iter().map(|name| name.to_lowercase()).collect();
    for name in &existing {
        if let Some(name) = name.to_lowercase().strip_suffix(".pub") {
            occupied.insert(name.to_owned());
        }
    }
    let mut assigned = HashSet::new();
    let mut planned = Vec::new();
    let mut seen_ids = HashSet::new();
    for key in &payload.keys {
        if !key.id.is_empty() && !seen_ids.insert(key.id.as_str()) {
            report.warnings.push(format!(
                "duplicate source key ID '{}'; dependencies use its first planned key",
                key.id
            ));
        }

        let embedded = !key.private_key.trim().is_empty();
        if !embedded && key.file_path.is_none() {
            report.warnings.push(format!(
                "key '{}' carries neither private key material nor a file path; skipped",
                key.label
            ));
            continue;
        }
        let original_base = sanitize_name(&key.label, "netcatty-key");
        let mut base: String = original_base
            .chars()
            .map(|character| {
                if matches!(character, ':' | '*' | '?' | '"' | '<' | '>' | '|') {
                    '-'
                } else {
                    character
                }
            })
            .collect();
        let stem = base
            .split('.')
            .next()
            .unwrap_or_default()
            .to_ascii_uppercase();
        if matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL")
            || (stem.len() == 4
                && (stem.starts_with("COM") || stem.starts_with("LPT"))
                && stem.as_bytes()[3].is_ascii_digit())
        {
            base = format!("key-{base}");
        }
        if base.to_lowercase().ends_with(".pub") {
            base.push_str("-key");
        }
        if !embedded
            && key
                .file_path
                .as_ref()
                .is_some_and(|path| !Path::new(&crate::path_resolver::expand_tilde(path)).is_file())
        {
            report.warnings.push(format!(
                "key '{}' references a file that is unavailable on this machine",
                key.label
            ));
        }
        let (name, write) = if embedded {
            let mut candidates = suffixed_aliases(&base, existing.iter().map(String::as_str));
            if base != original_base {
                candidates.extend(suffixed_aliases(
                    &original_base,
                    existing.iter().map(String::as_str),
                ));
            }
            let matching = candidates.into_iter().find(|name| {
                !assigned.contains(&name.to_lowercase())
                    && std::fs::read_to_string(directory.join(name))
                        .is_ok_and(|current| current.trim() == key.private_key.trim())
            });
            let chosen = matching
                .map(str::to_owned)
                .unwrap_or_else(|| unique_key_name(&base, &occupied));
            if chosen != base && matching.is_none() {
                report.warnings.push(format!(
                    "key '{}' conflicts with an existing name; imported as '{}'",
                    key.label, chosen
                ));
            }
            occupied.insert(chosen.to_lowercase());
            occupied.insert(format!("{}.pub", chosen.to_lowercase()));
            assigned.insert(chosen.to_lowercase());
            if matching.is_some()
                && key.public_key.as_ref().is_some_and(|public| {
                    std::fs::read_to_string(directory.join(format!("{chosen}.pub")))
                        .is_ok_and(|current| current.trim() != public.trim())
                })
            {
                report.warnings.push(format!(
                    "key '{}' has a different existing public half; kept existing pair",
                    key.label
                ));
            }
            (chosen, matching.is_none())
        } else {
            (base, false)
        };
        planned.push(PlannedKey {
            id: key.id.clone(),
            name,
            private_key: key.private_key.clone(),
            public_key: key.public_key.clone(),
            passphrase: key.passphrase.clone().filter(|value| !value.is_empty()),
            source_path: if embedded {
                None
            } else {
                key.file_path.as_ref().map(PathBuf::from)
            },
            write,
        });
    }
    Ok(planned)
}

fn unique_key_name(base: &str, occupied: &HashSet<String>) -> String {
    for suffix in 1usize.. {
        let candidate = if suffix == 1 {
            base.to_owned()
        } else {
            format!("{base}-{suffix}")
        };
        let folded = candidate.to_lowercase();
        if !occupied.contains(&folded) && !occupied.contains(&format!("{folded}.pub")) {
            return candidate;
        }
    }
    unreachable!()
}

fn write_key(key: &PlannedKey) -> Result<()> {
    crate::keys::publish_imported_key_locked(&key.name, &key.private_key, key.public_key.as_deref())
        .with_context(|| format!("failed to publish imported key '{}'", key.name))
}

fn selected_source_key<'a>(
    host: &NetcattyHost,
    keys: &'a HashMap<&str, &PlannedKey>,
    key_dir: &Path,
    options: &ImportOptions,
) -> (Option<String>, Option<&'a PlannedKey>) {
    if options.skip_credentials {
        return (None, None);
    }
    let referenced = host
        .identity_file_id
        .as_deref()
        .and_then(|id| keys.get(id).copied());
    if !strict_migration(options) || referenced.is_none() {
        if let Some(path) = host.identity_file_paths.first() {
            return (Some(path.clone()), None);
        }
    }
    let path = referenced.map(|key| {
        key.source_path
            .as_ref()
            .map(|path| path.display().to_string())
            .unwrap_or_else(|| key_dir.join(&key.name).display().to_string())
    });
    (path, referenced)
}

fn host_endpoint_matches(
    source: &NetcattyHost,
    existing: &HostProfile,
    options: &ImportOptions,
    keys: &HashMap<&str, &PlannedKey>,
    key_dir: Option<&Path>,
) -> bool {
    if existing.host != source.hostname.trim()
        || existing.port.unwrap_or(22) != source.port.unwrap_or(22)
        || existing.user != non_empty(&source.username)
        || existing.proxy_id.is_some()
    {
        return false;
    }
    if !options.skip_credentials {
        let source_key = selected_source_key(
            source,
            keys,
            key_dir.unwrap_or_else(|| Path::new("")),
            options,
        )
        .0;
        if source_key.is_some() && existing.key_path != source_key {
            return false;
        }
    }
    true
}

/// Compare the represented jump route as well as a source
/// key reference when present. Distinct connection routes must not be skipped
/// merely because they share an alias, endpoint and login name.
#[allow(clippy::too_many_arguments)]
fn host_route_matches<'a>(
    mut source: &'a NetcattyHost,
    mut existing: &'a HostProfile,
    payload: &'a SyncPayload,
    by_name: &HashMap<&str, &'a HostProfile>,
    options: &ImportOptions,
    keys: &HashMap<&str, &PlannedKey>,
    key_dir: Option<&Path>,
) -> bool {
    if strict_migration(options) {
        let chain = source
            .host_chain
            .as_ref()
            .map(|chain| chain.host_ids.as_slice())
            .unwrap_or_default();
        let mut expected = std::iter::once(source).chain(chain.iter().rev().filter_map(|id| {
            payload
                .hosts
                .iter()
                .find(|host| !host.id.is_empty() && host.id == *id)
        }));
        // The chain is ordered from the client to the target in Netcatty.
        // Compare each target-side hop and require the first hop to be direct.
        let mut current = Some(existing);
        let mut matched = 0;
        while let (Some(source), Some(candidate)) = (expected.next(), current) {
            if !host_endpoint_matches(source, candidate, options, keys, key_dir) {
                return false;
            }
            matched += 1;
            current = candidate
                .jump_host
                .as_deref()
                .and_then(|name| by_name.get(name).copied());
            if matched == chain.len() + 1 {
                return candidate.jump_host.is_none();
            }
        }
        return false;
    }
    let mut seen = HashSet::new();
    loop {
        if !host_endpoint_matches(source, existing, options, keys, key_dir) {
            return false;
        }
        // A cyclic/overlong source route is still the same imported record
        // when re-imported; connection validation rejects unusable chains.
        if !seen.insert((source.id.as_str(), existing.name.as_str())) {
            return true;
        }
        let source_jump = source
            .host_chain
            .as_ref()
            .and_then(|chain| chain.host_ids.first())
            .and_then(|id| {
                payload
                    .hosts
                    .iter()
                    .find(|host| !host.id.is_empty() && host.id == *id)
            });
        match (source_jump, existing.jump_host.as_deref()) {
            (None, None) => return true,
            (Some(jump), Some(alias)) => {
                let Some(existing_jump) = by_name.get(alias) else {
                    return false;
                };
                source = jump;
                existing = existing_jump;
            }
            _ => return false,
        }
    }
}

/// Build the host profiles and the id→final-name map a jump host resolves
/// through.
struct HostPlan {
    host: HostProfile,
    disposition: HostImportDisposition,
    source_digest: String,
    unique_id: bool,
    link_origin: bool,
}

// The planner supplies both the source and the resolved key/jump mappings.
fn desired_host(
    host: &NetcattyHost,
    name: String,
    key_by_id: &HashMap<&str, &PlannedKey>,
    key_dir: &Path,
    id_to_name: &HashMap<String, String>,
    options: &ImportOptions,
    report: &mut ImportReport,
) -> HostProfile {
    let (key_path, key) = selected_source_key(host, key_by_id, key_dir, options);
    let passphrase = key.and_then(|key| key.passphrase.clone());
    if !options.skip_credentials && key.is_some() && !host.identity_file_paths.is_empty() {
        report.warnings.push(format!(
            "host '{}' uses its referenced key; additional identity file paths are not imported",
            host.label
        ));
    }
    let jump_host = host
        .host_chain
        .as_ref()
        .and_then(|chain| {
            if strict_migration(options) {
                chain.host_ids.last()
            } else {
                chain.host_ids.first()
            }
        })
        .and_then(|id| id_to_name.get(id))
        .cloned();
    if let Some(chain) = &host.host_chain {
        for id in chain
            .host_ids
            .iter()
            .filter(|id| !id_to_name.contains_key(*id))
        {
            report.warnings.push(format!(
                "host '{}' references missing jump host id '{id}'",
                host.label
            ));
        }
        if chain.host_ids.len() > 1 && !strict_migration(options) {
            report.warnings.push(format!(
                "host '{}' has a {}-hop chain; only the first hop can be mapped",
                host.label,
                chain.host_ids.len()
            ));
        }
    }
    if host.proxy_profile_id.is_some() || host.proxy_config.is_some() {
        report.warnings.push(format!(
            "host '{}' has a Netcatty proxy relationship that is not imported",
            host.label
        ));
    }
    HostProfile {
        ai_allowed: true,
        name,
        host: host.hostname.trim().to_owned(),
        user: non_empty(&host.username),
        port: host.port,
        key_path,
        su_password: None,
        password: if options.skip_credentials {
            None
        } else {
            host.password.clone().filter(|value| !value.is_empty())
        },
        jump_host,
        proxy_id: None,
        risk_override: None,
        tags: host.tags.clone(),
        group: host
            .group
            .as_deref()
            .and_then(non_empty)
            .unwrap_or_else(crate::types::default_host_group),
        env: None,
        role: None,
        owner: None,
        init_command: host
            .startup_command
            .clone()
            .filter(|value| !value.trim().is_empty()),
        passphrase,
    }
}

fn merge_imported_host(
    existing: &HostProfile,
    mut desired: HostProfile,
    skip_credentials: bool,
) -> HostProfile {
    // Preserve application-owned fields and any credential not supplied by
    // the source. A changed key must not inherit the previous key's passphrase.
    desired.ai_allowed = existing.ai_allowed;
    desired.risk_override = existing.risk_override;
    desired.proxy_id = existing.proxy_id.clone();
    desired.env = existing.env.clone();
    desired.role = existing.role.clone();
    desired.owner = existing.owner.clone();
    if skip_credentials {
        desired.key_path = existing.key_path.clone();
        desired.password = existing.password.clone();
        desired.passphrase = existing.passphrase.clone();
    } else {
        if desired.password.is_none() {
            desired.password = existing.password.clone();
        }
        if desired.key_path.is_none() {
            desired.key_path = existing.key_path.clone();
        }
        if desired.passphrase.is_none() && desired.key_path == existing.key_path {
            desired.passphrase = existing.passphrase.clone();
        }
    }
    desired
}

fn changed_fields(old: &HostProfile, new: &HostProfile) -> Vec<String> {
    let mut fields = Vec::new();
    for (name, changed) in [
        ("host", old.host != new.host),
        ("port", old.port.unwrap_or(22) != new.port.unwrap_or(22)),
        ("user", old.user != new.user),
        ("key", old.key_path != new.key_path),
        ("password", old.password != new.password),
        ("passphrase", old.passphrase != new.passphrase),
        ("group", old.group != new.group),
        ("tags", old.tags != new.tags),
        ("jump_host", old.jump_host != new.jump_host),
        ("startup_command", old.init_command != new.init_command),
    ] {
        if changed {
            fields.push(name.into());
        }
    }
    fields
}

fn plan_hosts(
    payload: &SyncPayload,
    keys: &[PlannedKey],
    config: &AppConfig,
    options: &ImportOptions,
    source_issues: &[Vec<String>],
    report: &mut ImportReport,
) -> Result<(Vec<HostPlan>, HashMap<String, String>)> {
    let mut key_by_id = HashMap::new();
    for key in keys.iter().filter(|key| !key.id.is_empty()) {
        key_by_id.entry(key.id.as_str()).or_insert(key);
    }

    let key_dir = store::config_dir()?.join("keys");
    let existing = &config.hosts;
    let by_name: HashMap<_, _> = existing
        .iter()
        .map(|host| (host.name.as_str(), host))
        .collect();
    let mut counts = HashMap::new();
    for host in &payload.hosts {
        *counts.entry(host.id.as_str()).or_insert(0usize) += 1;
    }
    let unique =
        |host: &NetcattyHost| !host.id.is_empty() && counts.get(host.id.as_str()) == Some(&1);
    let origin_aliases: HashSet<_> = config
        .netcatty_origins
        .values()
        .map(|origin| origin.alias.clone())
        .collect();
    let mut assigned = HashSet::new();
    let mut names = Vec::new();
    let mut id_to_name = HashMap::new();
    for (index, host) in payload.hosts.iter().enumerate() {
        let base = sanitize_name(&host.label, "netcatty-host");
        let origin = if unique(host) {
            config.netcatty_origins.get(&host.id)
        } else {
            None
        };
        let matching = suffixed_aliases(&base, by_name.keys().copied())
            .into_iter()
            .find(|name| {
                !assigned.contains(*name)
                    && (!origin_aliases.contains(*name)
                        || origin.is_some_and(|origin| origin.alias == *name))
                    && host_route_matches(
                        host,
                        by_name[*name],
                        payload,
                        &by_name,
                        options,
                        &key_by_id,
                        Some(&key_dir),
                    )
            });
        let copy = options.copy_conflicts.contains(&index);
        let overwrite = options.overwrite_conflicts.contains(&index);
        let recorded = if options.incremental {
            origin.map(|origin| origin.alias.as_str())
        } else {
            None
        };
        let conflict_alias = recorded
            .or(matching)
            .or_else(|| by_name.contains_key(base.as_str()).then_some(base.as_str()));
        let mut taken: HashSet<String> = by_name.keys().map(|name| name.to_string()).collect();
        taken.extend(assigned.iter().cloned());
        taken.extend(origin_aliases.iter().cloned());
        let proposed = if copy {
            unique_name(&base, &taken)
        } else if let Some(alias) = recorded {
            if !assigned.contains(alias) {
                alias.to_owned()
            } else {
                unique_name(&base, &taken)
            }
        } else if let Some(alias) = matching {
            alias.to_owned()
        } else if overwrite
            && !assigned.contains(&base)
            && !origin_aliases.contains(&base)
            && by_name.contains_key(base.as_str())
        {
            base.clone()
        } else {
            unique_name(&base, &taken)
        };
        assigned.insert(proposed.clone());
        if !host.id.is_empty() {
            if id_to_name.contains_key(&host.id) {
                report.warnings.push(format!(
                    "duplicate source host id '{}' (label '{}'); dependencies use the first record",
                    host.id, host.label
                ));
            } else {
                id_to_name.insert(host.id.clone(), proposed.clone());
            }
        }
        names.push((
            proposed,
            conflict_alias.map(str::to_owned),
            base,
            matching.is_some(),
        ));
    }
    let mut plans = Vec::new();
    for (index, (host, (name, conflict_alias, _base, matched))) in
        payload.hosts.iter().zip(names).enumerate()
    {
        let source_digest = source_digest(host, payload, options)?;
        let origin = if unique(host) {
            config.netcatty_origins.get(&host.id)
        } else {
            None
        };
        let current = by_name.get(name.as_str()).copied();
        let desired = desired_host(
            host,
            name.clone(),
            &key_by_id,
            &key_dir,
            &id_to_name,
            options,
            report,
        );
        let mut profile = if let Some(current) = current {
            merge_imported_host(current, desired, options.skip_credentials)
        } else {
            desired
        };
        let mut changes = current
            .map(|current| changed_fields(current, &profile))
            .unwrap_or_else(|| vec!["new_host".into()]);
        let mut link_origin = false;
        let (disposition, reason) = if !selected(index, options) {
            ("not_selected", "source record not selected".into())
        } else if host.hostname.trim().is_empty() || host.port == Some(0) {
            ("failed", "missing address or invalid port".into())
        } else if host
            .protocol
            .as_deref()
            .is_some_and(|protocol| !protocol.is_empty() && !protocol.eq_ignore_ascii_case("ssh"))
        {
            ("failed", "source protocol is not SSH".into())
        } else if !options.skip_credentials
            && host
                .password
                .as_deref()
                .is_some_and(crate::secrets::is_secret_ref)
        {
            (
                "failed",
                "source password is an unusable stored credential reference".into(),
            )
        } else if strict_migration(options) && !source_issues[index].is_empty() {
            ("failed", source_issues[index].join("; "))
        } else if options.incremental && !unique(host) {
            (
                "failed",
                "missing or duplicate source ID cannot be bound to an incremental record".into(),
            )
        } else if !options.incremental {
            link_origin =
                unique(host) && origin.is_none() && (current.is_none() || changes.is_empty());
            if current.is_some() {
                (
                    "skipped_existing",
                    "equivalent connection route already exists".into(),
                )
            } else {
                ("imported", "new source record".into())
            }
        } else if options.copy_conflicts.contains(&index) && current.is_none() {
            link_origin = unique(host);
            (
                "imported",
                "explicit conflict resolution: import as a separate alias".into(),
            )
        } else if let Some(origin) = origin {
            if let Some(current) = current {
                if origin.alias != name {
                    (
                        "conflict",
                        "recorded alias is assigned to another source record".into(),
                    )
                } else if origin.source_digest == source_digest {
                    (
                        "skipped_existing",
                        "source unchanged; target edits retained".into(),
                    )
                } else {
                    let metadata_matches = metadata_digest(current)? == origin.metadata_digest;
                    let creds = credential_digest(current, None)?;
                    let credential_matches = options.skip_credentials
                        || origin.credential_digest.is_some() && origin.credential_digest == creds;
                    if changes.is_empty()
                        || (metadata_matches && credential_matches)
                        || options.overwrite_conflicts.contains(&index)
                    {
                        link_origin = true;
                        (
                            "updated",
                            if options.overwrite_conflicts.contains(&index) {
                                "explicit conflict resolution: update existing alias".into()
                            } else {
                                "source changed; stable alias retained".into()
                            },
                        )
                    } else {
                        ("conflict","target changed since the previous migration; explicit resolution required".into())
                    }
                }
            } else if options.overwrite_conflicts.contains(&index) {
                link_origin = true;
                (
                    "imported",
                    "explicitly recreate missing recorded alias".into(),
                )
            } else {
                ("conflict", "previously imported alias is missing".into())
            }
        } else if current.is_some() {
            if changes.is_empty() {
                link_origin = unique(host);
                (
                    "skipped_existing",
                    "existing equivalent record; link source identity".into(),
                )
            } else if options.overwrite_conflicts.contains(&index) {
                link_origin = unique(host);
                (
                    "updated",
                    "explicit conflict resolution: update existing alias".into(),
                )
            } else {
                (
                    "conflict",
                    "existing alias has local differences and no migration provenance".into(),
                )
            }
        } else if conflict_alias.is_some() && !matched {
            (
                "conflict",
                "source label conflicts with a different destination; choose copy or update".into(),
            )
        } else {
            link_origin = unique(host);
            ("imported", "new source record".into())
        };
        let mut reason = reason;
        for issue in &source_issues[index] {
            report
                .warnings
                .push(format!("host '{}': {issue}", host.label));
        }
        if !strict_migration(options) && !source_issues[index].is_empty() {
            reason.push_str("; ");
            reason.push_str(&source_issues[index].join("; "));
        }
        if matches!(disposition, "skipped_existing" | "not_selected") {
            if let Some(current) = current {
                profile = current.clone();
            }
            changes.clear();
        }
        let disposition = HostImportDisposition {
            record_index: index,
            source_id: host.id.clone(),
            source_label: host.label.clone(),
            hostname: host.hostname.clone(),
            port: host.port.unwrap_or(22),
            username: non_empty(&host.username),
            alias: name,
            disposition,
            key_id: host.identity_file_id.clone(),
            key_path: profile.key_path.clone(),
            target: None,
            jump_alias: profile.jump_host.clone(),
            group: profile.group.clone(),
            proxy_profile_id: host.proxy_profile_id.clone(),
            conflict_alias,
            reason,
            changes,
        };
        plans.push(HostPlan {
            host: profile,
            disposition,
            source_digest,
            unique_id: unique(host),
            link_origin,
        });
    }
    // Validate the actual post-selection route, including the unchanged
    // profiles for skipped and unselected records. Netcatty lists hops in
    // client order; Agent2SSH recursively follows the last hop's jump_host.
    if strict_migration(options) {
        loop {
            let available: HashMap<_, _> = plans
                .iter()
                .filter(|plan| {
                    matches!(
                        plan.disposition.disposition,
                        "imported" | "updated" | "skipped_existing"
                    ) || plan.disposition.disposition == "not_selected"
                        && by_name.contains_key(plan.host.name.as_str())
                })
                .map(|plan| (plan.host.name.clone(), plan.host.clone()))
                .collect();
            let mut changed = false;
            for (plan, source) in plans.iter_mut().zip(&payload.hosts) {
                if !matches!(plan.disposition.disposition, "imported" | "updated") {
                    continue;
                }
                let chain = source
                    .host_chain
                    .as_ref()
                    .map(|chain| chain.host_ids.as_slice())
                    .unwrap_or_default();
                if chain.is_empty() {
                    continue;
                }
                let mut next = plan.host.jump_host.as_deref();
                let mut seen = HashSet::from([plan.host.name.as_str()]);
                let valid = chain.len() <= 4
                    && chain.iter().rev().all(|id| {
                        if counts.get(id.as_str()) != Some(&1) {
                            return false;
                        }
                        let Some(alias) = id_to_name.get(id) else {
                            return false;
                        };
                        let Some(hop) = available.get(alias) else {
                            return false;
                        };
                        let Some(hop_source) = payload.hosts.iter().find(|host| &host.id == id)
                        else {
                            return false;
                        };
                        if next != Some(alias.as_str())
                            || !seen.insert(alias)
                            || !host_endpoint_matches(
                                hop_source,
                                hop,
                                options,
                                &key_by_id,
                                Some(&key_dir),
                            )
                        {
                            return false;
                        }
                        next = hop.jump_host.as_deref();
                        true
                    })
                    && next.is_none();
                if !valid {
                    plan.disposition.disposition = "conflict";
                    plan.disposition.reason = "required jump route is missing, conflicted, unselected or cannot be represented by the target profiles".into();
                    plan.link_origin = false;
                    changed = true;
                }
            }
            if !changed {
                break;
            }
        }
    }
    let mut actual_names = HashMap::new();
    for plan in &mut plans {
        let row = &mut plan.disposition;
        let materialized = matches!(row.disposition, "imported" | "updated" | "skipped_existing");
        let target = if materialized {
            Some(&plan.host)
        } else {
            by_name.get(row.alias.as_str()).copied().or_else(|| {
                row.conflict_alias
                    .as_deref()
                    .and_then(|alias| by_name.get(alias).copied())
            })
        };
        row.target = target.map(HostImportTarget::from);
        if materialized && !row.source_id.is_empty() {
            actual_names
                .entry(row.source_id.clone())
                .or_insert(row.alias.clone());
        }
    }
    Ok((plans, actual_names))
}

/// Register the groups the imported hosts refer to.
///
/// `normalize_config` resets any host whose `group` is not a registered
/// `HostGroup` id, so writing hosts without their groups would silently move
/// every one of them into `default` — `hosts.json` would look imported while
/// the organization the backup encoded was gone.
fn plan_groups(
    payload: &SyncPayload,
    hosts: &[HostProfile],
    existing: &[HostGroup],
    include_custom: bool,
) -> Vec<HostGroup> {
    let default_group = crate::types::default_host_group();
    let mut wanted: Vec<String> = if include_custom {
        payload.custom_groups.clone()
    } else {
        Vec::new()
    };
    wanted.extend(hosts.iter().map(|h| h.group.clone()));
    for group in &mut wanted {
        *group = group.trim().to_owned();
    }
    wanted.retain(|group| {
        let trimmed = group.trim();
        !trimmed.is_empty() && trimmed != default_group
    });
    wanted.sort();
    wanted.dedup();

    let taken: HashSet<String> = existing.iter().map(|g| g.id.clone()).collect();
    let mut order = existing.iter().map(|g| g.sort_order).max().unwrap_or(0);
    let mut planned = Vec::new();
    for id in wanted {
        if taken.contains(&id) {
            continue;
        }
        order += 1;
        planned.push(HostGroup {
            id: id.clone(),
            name: id,
            color: crate::types::default_group_color(),
            sort_order: order,
        });
    }
    planned
}

fn plan_snippets(
    payload: &SyncPayload,
    report: &mut ImportReport,
) -> Vec<crate::snippets::Snippet> {
    let mut used: HashSet<String> = HashSet::new();
    let mut planned = Vec::new();
    for snippet in &payload.snippets {
        if snippet.command.trim().is_empty() {
            report.warnings.push(format!(
                "snippet '{}' has an empty command; skipped",
                snippet.label
            ));
            continue;
        }
        let name = unique_name(&sanitize_name(&snippet.label, "netcatty-snippet"), &used);
        used.insert(name.clone());
        planned.push(crate::snippets::Snippet {
            name,
            command: snippet.command.clone(),
            description: snippet.description.clone().filter(|d| !d.trim().is_empty()),
            favorite: None,
            params: None,
        });
    }
    planned
}

fn collect_dropped(
    payload: &SyncPayload,
    id_to_name: &HashMap<String, String>,
    report: &mut ImportReport,
) {
    for rule in &payload.port_forwarding_rules {
        let Some(host) = rule.host_id.as_ref().and_then(|id| id_to_name.get(id)) else {
            report.warnings.push(format!("forward '{}' references a host without an applied mapping; configure the host before recreating it", rule.label.as_deref().unwrap_or("forward")));
            continue;
        };
        let bind = rule.bind_address.as_deref().unwrap_or("127.0.0.1");
        let local = rule
            .local_port
            .map(|p| p.to_string())
            .unwrap_or_else(|| "?".to_string());
        let remote = format!(
            "{}:{}",
            rule.remote_host.as_deref().unwrap_or("?"),
            rule.remote_port
                .map(|p| p.to_string())
                .unwrap_or_else(|| "?".to_string())
        );
        report.forwards_not_imported.push(format!(
            "{}: agent2ssh forward start {host} --local {bind}:{local} --remote {remote}",
            rule.label.as_deref().unwrap_or("forward")
        ));
    }
    if !payload.port_forwarding_rules.is_empty() {
        report.warnings.push(format!(
            "{} port-forwarding rule(s) were not imported: this app keeps forwards in \
             runtime state, not in configuration. Run the printed commands to recreate them.",
            payload.port_forwarding_rules.len()
        ));
    }
}

// ── Helpers ──────────────────────────────────────────────────────────────────

fn non_empty(value: &str) -> Option<String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// Keep names usable as both a host alias and (for keys) a filename.
fn sanitize_name(raw: &str, fallback: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .map(|c| {
            if c == '/' || c == '\\' || c.is_control() {
                '-'
            } else {
                c
            }
        })
        .collect();
    let cleaned = cleaned.trim().trim_matches('.').to_string();
    if cleaned.is_empty() {
        fallback.to_string()
    } else {
        cleaned
    }
}

fn unique_name(base: &str, taken: &HashSet<String>) -> String {
    if !taken.contains(base) {
        return base.to_string();
    }
    for suffix in 2usize.. {
        let candidate = format!("{base}-{suffix}");
        if !taken.contains(&candidate) {
            return candidate;
        }
    }
    unreachable!("a finite set cannot occupy every alias suffix")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// RFC 6070 vector 1: P="password", S="salt", c=1, dkLen=20.
    #[test]
    fn pbkdf2_matches_rfc6070() {
        let mut out = [0u8; 20];
        pbkdf2_hmac_sha1(b"password", b"salt", 1, &mut out);
        assert_eq!(
            out.to_vec(),
            vec![
                0x0c, 0x60, 0xc8, 0x0f, 0x96, 0x1f, 0x0e, 0x71, 0xf3, 0xa9, 0xb5, 0x24, 0xaf, 0x60,
                0x12, 0x06, 0x2f, 0xe0, 0x37, 0xa6
            ]
        );
    }

    /// RFC 6070 vector 2: c=2.
    #[test]
    fn pbkdf2_matches_rfc6070_with_two_iterations() {
        let mut out = [0u8; 20];
        pbkdf2_hmac_sha1(b"password", b"salt", 2, &mut out);
        assert_eq!(
            out.to_vec(),
            vec![
                0xea, 0x6c, 0x01, 0x4d, 0xc7, 0x2d, 0x6f, 0x8c, 0xcd, 0x1e, 0xd9, 0x2a, 0xce, 0x1d,
                0x41, 0xf0, 0xd8, 0xde, 0x89, 0x57
            ]
        );
    }

    #[test]
    fn sanitize_strips_path_separators_and_falls_back() {
        assert_eq!(sanitize_name("a/b\\c", "fallback"), "a-b-c");
        assert_eq!(sanitize_name("   ", "fallback"), "fallback");
        assert_eq!(sanitize_name("../etc/passwd", "f"), "-etc-passwd");
    }

    #[test]
    fn unique_name_suffixes_within_a_batch() {
        let mut taken = HashSet::new();
        taken.insert("web".to_string());
        assert_eq!(unique_name("web", &taken), "web-2");
        taken.insert("web-2".to_string());
        assert_eq!(unique_name("web", &taken), "web-3");
        assert_eq!(unique_name("db", &taken), "db");
    }

    #[test]
    fn bare_payload_without_envelope_is_accepted() {
        let dir = std::env::temp_dir().join(format!("netcatty-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("payload.json");
        std::fs::write(
            &path,
            r#"{"hosts":[{"id":"1","label":"web","hostname":"example.test","username":"root","port":2222}],"keys":[],"snippets":[]}"#,
        )
        .unwrap();
        let payload = read_backup(&path, &ImportOptions::default()).unwrap();
        assert_eq!(payload.hosts.len(), 1);
        assert_eq!(payload.hosts[0].port, Some(2222));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn plain_json_envelope_is_decoded_without_any_credential_store() {
        let dir = std::env::temp_dir().join(format!("netcatty-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("backup.json");
        let payload = r#"{"hosts":[{"id":"9","label":"db","hostname":"db.test","username":"admin"}],"keys":[],"snippets":[]}"#;
        std::fs::write(
            &path,
            serde_json::json!({
                "formatVersion": 1,
                "payloadEncoding": "plain-json-v1",
                "payloadData": payload,
            })
            .to_string(),
        )
        .unwrap();
        let decoded = read_backup(&path, &ImportOptions::default()).unwrap();
        assert_eq!(decoded.hosts.len(), 1);
        assert_eq!(decoded.hosts[0].label, "db");
        std::fs::remove_dir_all(&dir).ok();
    }

    fn gzip(data: &[u8]) -> Vec<u8> {
        use std::io::Write;
        let mut writer = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        writer.write_all(data).unwrap();
        writer.finish().unwrap()
    }

    #[test]
    fn encrypted_envelopes_use_the_same_payload_mapping() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("backup.json");
        let payload = serde_json::json!({
            "hosts": [{"label": "测试机", "hostname": "127.0.0.1", "port": 2222}],
            "snippets": [{"label": "检查", "command": "echo ok"}],
            "customGroups": ["测试"]
        })
        .to_string();
        let b64 = base64::engine::general_purpose::STANDARD;
        for encoding in ["safeStorage-v1", "safeStorage-gzip-v1"] {
            let record = serde_json::json!({
                "payloadEncoding": encoding,
                "payloadData": b64.encode(b"synthetic-envelope")
            });
            std::fs::write(&path, record.to_string()).unwrap();
            let decoded = read_backup_with(&path, |ciphertext| {
                assert_eq!(ciphertext, b"synthetic-envelope");
                Ok(if encoding == "safeStorage-gzip-v1" {
                    b64.encode(gzip(payload.as_bytes())).into_bytes()
                } else {
                    payload.as_bytes().to_vec()
                })
            })
            .unwrap();
            assert_eq!(decoded.hosts[0].label, "测试机");
            assert_eq!(decoded.hosts[0].port, Some(2222));
            assert_eq!(decoded.custom_groups, ["测试"]);
            assert_eq!(decoded.snippets[0].command, "echo ok");
        }
    }

    #[test]
    fn gzip_checks_the_trailer_and_limits_actual_output() {
        let b64 = base64::engine::general_purpose::STANDARD;
        let mut bytes = gzip(b"12345678");
        assert_eq!(
            expand_backup(b64.encode(&bytes).as_bytes(), 8)
                .unwrap()
                .as_slice(),
            b"12345678"
        );
        assert!(expand_backup(b64.encode(&bytes).as_bytes(), 7).is_err());
        assert!(expand_backup(b"bad base64!", 8).is_err());
        assert!(expand_backup(b64.encode(b"not gzip").as_bytes(), 8).is_err());
        bytes.pop();
        assert!(expand_backup(b64.encode(&bytes).as_bytes(), 8).is_err());
    }

    #[test]
    fn malformed_compressed_envelope_cannot_import_as_empty() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("backup.json");
        for data in [serde_json::Value::Null, serde_json::json!("not!base64")] {
            let record =
                serde_json::json!({"payloadEncoding":"safeStorage-gzip-v1","payloadData":data});
            std::fs::write(&path, record.to_string()).unwrap();
            assert!(
                read_backup_with(&path, |_| panic!("invalid envelope reached safeStorage"))
                    .is_err()
            );
        }
    }

    #[test]
    fn unknown_encoding_is_named_in_the_error() {
        let dir = std::env::temp_dir().join(format!("netcatty-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("backup.json");
        std::fs::write(
            &path,
            serde_json::json!({
                "payloadEncoding": "future-v9",
                "payloadData": "AAAA",
            })
            .to_string(),
        )
        .unwrap();
        let err = read_backup(&path, &ImportOptions::default()).unwrap_err();
        assert!(
            err.to_string().contains("future-v9"),
            "the error should name the unsupported encoding: {err}"
        );
        std::fs::remove_dir_all(&dir).ok();
    }
}
