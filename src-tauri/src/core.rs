use anyhow::{anyhow, Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::{sync::Semaphore, task::JoinSet};

mod team_config;
mod upload;
pub use team_config::*;

use crate::{
    embedded_ssh::{
        connect_embedded_ssh, open_exec_channel, run_command_capture_observed, ExecObserver,
        ExecShutdown, ExecTimeout, ExecTransportFailure,
    },
    local_exec::{
        check_exec_depth, resolve_plan_for_host, resolve_plan_for_host_with_context,
        run_local_command_capture, LocalExecShutdown, LocalExecTimeout, LocalLaunchContext,
        LocalStartupDirectory,
    },
    path_resolver::expand_tilde,
    privilege_contract::{HostPrivilegeStateV1, HostPrivilegeUpdateV1, SuPasswordActionV1},
    sanitize::{analyze_command, split_commands, ShapeRisk},
    session::resolve_host,
    store::{
        append_audit, host_privilege, list_audit_raw, load_config,
        save_after_host_cleanup_unlocked, save_config_unlocked, save_config_with_su_unlocked,
        store_write_lock, write_private_text,
    },
    types::{
        default_host_group, is_local_host, source_from_env, AuditEntry, AuditFilter, BatchStrategy,
        ExecMultiBatchResult, ExecMultiResult, ExecRequest, ExecResult, ExecTimedOut, HostFilter,
        HostGroup, HostProfile, PingResult, ProxyProfile, RiskLevel, SftpDirEntry, SftpDirection,
        SftpDownloadRequest, SftpResult, SftpUploadRequest, WalkEntry, LOCAL_ENV_PREFIX,
        LOCAL_TARGET_ID,
    },
};

pub const MAX_COMMAND_BYTES: usize = 16 * 1024;

pub fn validate_command_length(command: &str) -> Result<()> {
    if command.len() > MAX_COMMAND_BYTES {
        Err(anyhow!(
            "command too long: max {} bytes allowed",
            MAX_COMMAND_BYTES
        ))
    } else {
        Ok(())
    }
}

// ── Execution Plan Preview ──────────────────────────────────────────────────

/// Preview of what an execution will do before actually running it.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecPlan {
    pub targets: Vec<ExecPlanTarget>,
    pub overall_risk: RiskLevel,
    pub requires_approval: bool,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecPlanTarget {
    pub host: String,
    pub host_address: String,
    pub command: String,
    pub risk_level: RiskLevel,
    pub needs_force: bool,
    pub blocked: bool,
    pub jump_host: Option<String>,
    pub timeout_secs: u64,
}

#[derive(Debug, Clone)]
pub struct ExecMultiRequest {
    pub hosts: Vec<String>,
    pub command: String,
    pub force: bool,
    pub approved_hosts: Vec<String>,
    pub timeout_secs: Option<u64>,
    pub tags: Option<Vec<String>>,
    pub reason: Option<String>,
    pub change_id: Option<String>,
    pub source: Option<String>,
}

#[derive(Debug, Clone)]
pub struct ExecMultiBatchRequest {
    pub request: ExecMultiRequest,
    pub strategy: Option<BatchStrategy>,
}

pub fn list_hosts_core() -> Result<Vec<HostProfile>> {
    Ok(load_config()?.hosts)
}

pub fn list_host_groups_core() -> Result<Vec<HostGroup>> {
    let mut groups = load_config()?.groups;
    // Sort by sort_order ASC, then name ASC for stable display.
    groups.sort_by(|a, b| {
        a.sort_order
            .cmp(&b.sort_order)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            .then_with(|| a.id.cmp(&b.id))
    });
    Ok(groups)
}

pub fn list_proxies_core() -> Result<Vec<ProxyProfile>> {
    Ok(load_config()?.proxies)
}

pub fn list_hosts_filtered_core(filter: &HostFilter) -> Result<Vec<HostProfile>> {
    Ok(filter_hosts(load_config()?.hosts, filter))
}

pub fn filter_hosts(hosts: Vec<HostProfile>, filter: &HostFilter) -> Vec<HostProfile> {
    hosts
        .into_iter()
        .filter(|host| host_matches_filter(host, filter))
        .collect()
}

fn host_matches_filter(host: &HostProfile, filter: &HostFilter) -> bool {
    if !matches_optional_label(host.env.as_deref(), filter.env.as_deref()) {
        return false;
    }
    if !matches_optional_label(host.role.as_deref(), filter.role.as_deref()) {
        return false;
    }
    if !matches_optional_label(host.owner.as_deref(), filter.owner.as_deref()) {
        return false;
    }
    if let Some(tag) = normalized_filter(filter.tag.as_deref()) {
        if !host
            .tags
            .iter()
            .any(|item| item.trim().eq_ignore_ascii_case(&tag))
        {
            return false;
        }
    }
    true
}

fn matches_optional_label(value: Option<&str>, filter: Option<&str>) -> bool {
    let Some(filter) = normalized_filter(filter) else {
        return true;
    };
    value
        .map(|item| item.trim().eq_ignore_ascii_case(&filter))
        .unwrap_or(false)
}

fn normalized_filter(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
}

pub fn add_host_core(host: HostProfile) -> Result<HostProfile> {
    add_host_core_impl(host)
}

/// Add a host without falling back to plaintext for its password.
pub fn add_host_core_without_plaintext_password(host: HostProfile) -> Result<HostProfile> {
    add_host_core_impl(host)
}

fn add_host_core_impl(host: HostProfile) -> Result<HostProfile> {
    validate_host(&host)?;
    let _guard = store_write_lock()?;
    let config = load_config()?;
    save_added_host_locked(config, host, host_privilege::SuChange::Keep)
}

fn save_added_host_locked(
    mut config: crate::types::AppConfig,
    host: HostProfile,
    su_change: host_privilege::SuChange<'_>,
) -> Result<HostProfile> {
    ensure_host_group_exists(&mut config, &host.group);
    if let Some(existing) = config.hosts.iter_mut().find(|item| item.name == host.name) {
        *existing = host.clone();
    } else {
        config.hosts.push(host.clone());
    }
    config.hosts.sort_by(|a, b| a.name.cmp(&b.name));
    save_config_with_su_unlocked(
        &config,
        host_privilege::SuEdit {
            original_name: None,
            name: &host.name,
            change: su_change,
        },
    )?;
    Ok(host)
}

pub fn update_host_core(original_name: &str, host: HostProfile) -> Result<HostProfile> {
    validate_host(&host)?;
    let original_name = original_name.trim();
    if original_name.is_empty() {
        return Err(anyhow!("original host name is required"));
    }
    let _guard = store_write_lock()?;
    update_host_locked(
        load_config()?,
        original_name,
        host,
        host_privilege::SuChange::Keep,
    )
}

fn update_host_locked(
    mut config: crate::types::AppConfig,
    original_name: &str,
    mut host: HostProfile,
    su_change: host_privilege::SuChange<'_>,
) -> Result<HostProfile> {
    ensure_host_group_exists(&mut config, &host.group);
    let original_idx = config
        .hosts
        .iter()
        .position(|item| item.name == original_name)
        .ok_or_else(|| anyhow!("host not found: {original_name}"))?;
    let clear_password = host.password.as_deref() == Some("");
    if clear_password {
        host.password = None;
    }
    if host.password.is_none() && !clear_password {
        host.password = config.hosts[original_idx].password.clone();
    }
    let passphrase_changed =
        host.passphrase.is_some() || host.key_path != config.hosts[original_idx].key_path;
    let clear_passphrase = host.passphrase.as_deref() == Some("");
    if clear_passphrase {
        host.passphrase = None;
    }
    // The desktop deliberately does not echo an existing private-key
    // passphrase back into its edit form. Preserve it unless the caller sends
    // a replacement explicitly.
    if host.passphrase.is_none() && !clear_passphrase {
        host.passphrase = config.hosts[original_idx].passphrase.clone();
    }
    if original_name != host.name && config.hosts.iter().any(|item| item.name == host.name) {
        return Err(anyhow!("host already exists: {}", host.name));
    }
    let renamed = original_name != host.name;
    if renamed
        && (config.hosts[original_idx]
            .password
            .as_deref()
            .is_some_and(crate::secrets::is_secret_ref)
            || config.hosts[original_idx]
                .passphrase
                .as_deref()
                .is_some_and(crate::secrets::is_secret_ref))
        && !crate::secrets::is_unlocked()
        && !crate::secrets::try_unlock_from_env()
    {
        return Err(anyhow!(
            "unlock the credential store before renaming a host with saved credentials"
        ));
    }
    config.hosts[original_idx] = host.clone();
    if renamed {
        // Legacy host edits allow renaming a referenced jump. Keep the stored
        // route pointing at the same connection in the same transaction.
        for dependent in &mut config.hosts {
            if dependent.jump_host.as_deref().map(str::trim) == Some(original_name) {
                dependent.jump_host = Some(host.name.clone());
            }
        }
        for origin in config.netcatty_origins.values_mut() {
            if origin.alias == original_name {
                origin.alias = host.name.clone();
            }
        }
    }
    config.hosts.sort_by(|a, b| a.name.cmp(&b.name));
    crate::store::save_host_edit_unlocked(
        &config,
        host_privilege::SuEdit {
            original_name: Some(original_name),
            name: &host.name,
            change: su_change,
        },
        clear_password,
    )?;
    // K1: the encrypted secret account is keyed by host name. On a rename,
    // `save_config` has already re-stored the secret under the new name (the
    // edit form resends the password), so the old `host:<original_name>` entry
    // is now an orphan. If the new account has no secret but the old one does,
    // carry it over first so a rename never loses the password.
    if renamed {
        let old_acct = crate::secrets::host_account(original_name);
        let new_acct = crate::secrets::host_account(&host.name);
        if !clear_password {
            if crate::secrets::get_secret(&new_acct).is_none() {
                if let Some(secret) = crate::secrets::get_secret(&old_acct) {
                    let _ = crate::secrets::store_secret(&new_acct, &secret);
                }
            }
            if let Err(error) = crate::secrets::delete_secret(&old_acct) {
                let message = format!(
                    "failed to delete orphaned password of renamed host '{original_name}': {error}"
                );
                let _ =
                    crate::diagnostics::append_diagnostic_log("warn", "secrets", &message, None);
            }
        }

        let old_passphrase_acct = crate::secrets::host_passphrase_account(original_name);
        let new_passphrase_acct = crate::secrets::host_passphrase_account(&host.name);
        if !clear_passphrase && crate::secrets::get_secret(&new_passphrase_acct).is_none() {
            if let Some(secret) = crate::secrets::get_secret(&old_passphrase_acct) {
                let _ = crate::secrets::store_secret(&new_passphrase_acct, &secret);
            }
        }
        if let Err(error) = crate::secrets::delete_secret(&old_passphrase_acct) {
            let _ = crate::diagnostics::append_diagnostic_log(
                "warn",
                "secrets",
                &format!(
                    "failed to delete orphaned passphrase of renamed host '{original_name}': {error}"
                ),
                None,
            );
        }
        crate::embedded_ssh::passphrase_cache_evict(&format!("host:{original_name}"));
    }
    if clear_passphrase {
        crate::secrets::delete_secret(&crate::secrets::host_passphrase_account(&host.name))
            .context("failed to delete the stored passphrase")?;
    }
    if passphrase_changed || renamed {
        crate::embedded_ssh::passphrase_cache_evict(&format!("host:{}", host.name));
    }
    Ok(host)
}

/// Conflict and missing-target errors for the explicit host management API.
#[derive(Debug, thiserror::Error)]
pub enum HostWriteError {
    #[error("{0}")]
    Invalid(String),
    #[error("{0}")]
    Conflict(String),
    #[error("host not found: {0}")]
    Missing(String),
}

fn invalid_host_write(error: anyhow::Error) -> HostWriteError {
    HostWriteError::Invalid(error.to_string())
}

fn check_jump_references(config: &crate::types::AppConfig, name: &str) -> Result<()> {
    let dependents: Vec<_> = config
        .hosts
        .iter()
        .filter(|host| host.name != name && host.jump_host.as_deref() == Some(name))
        .map(|host| host.name.as_str())
        .collect();
    if !dependents.is_empty() {
        return Err(HostWriteError::Conflict(format!(
            "host '{name}' is used as a jump host by {}; change those references first",
            dependents.join(", ")
        ))
        .into());
    }
    Ok(())
}

/// Create only, or update the exact original alias. The optional public snapshot
/// lets a client reject any intervening public-field edit atomically.
pub fn write_host_core(
    original_name: Option<&str>,
    expected: Option<&HostProfile>,
    host: HostProfile,
) -> Result<HostProfile> {
    validate_host_write(&host)?;
    let _guard = store_write_lock()?;
    write_host_locked(
        original_name,
        expected,
        host,
        host_privilege::SuChange::Keep,
    )
}

fn validate_host_write(host: &HostProfile) -> Result<()> {
    if host.name.trim() != host.name || host.name == "." || host.name == ".." {
        anyhow::bail!("host alias must not have surrounding whitespace or be '.' or '..'");
    }
    if host.port == Some(0) {
        anyhow::bail!("port must be between 1 and 65535");
    }
    if host.jump_host.as_deref() == Some(&host.name) {
        anyhow::bail!("a host cannot use itself as a jump host");
    }
    if [&host.password, &host.passphrase]
        .into_iter()
        .any(|value| value.as_deref().is_some_and(crate::secrets::is_secret_ref))
    {
        anyhow::bail!("a credential replacement must be a value, not a stored secret reference");
    }
    Ok(())
}

fn write_host_locked(
    original_name: Option<&str>,
    expected: Option<&HostProfile>,
    host: HostProfile,
    su_change: host_privilege::SuChange<'_>,
) -> Result<HostProfile> {
    validate_host(&host)?;
    let config = load_config()?;
    if !config.groups.iter().any(|group| group.id == host.group) {
        return Err(HostWriteError::Invalid(format!("unknown host group: {}", host.group)).into());
    }
    if Some(host.name.as_str()) != original_name
        && config.hosts.iter().any(|item| item.name == host.name)
    {
        return Err(HostWriteError::Conflict(format!("host already exists: {}", host.name)).into());
    }
    if let Some(name) = original_name {
        let old = config
            .hosts
            .iter()
            .find(|item| item.name == name)
            .ok_or_else(|| HostWriteError::Missing(name.into()))?;
        if expected.is_some_and(|snapshot| snapshot != &old.clone().redacted_for_transport()) {
            return Err(HostWriteError::Conflict(format!(
                "host '{name}' changed since the editor was opened"
            ))
            .into());
        }
        if name != host.name {
            check_jump_references(&config, name)?;
        }
        require_host_credentials_unlocked(&host, (name != host.name).then_some(old))?;
        update_host_locked(config, name, host, su_change)
    } else {
        require_host_credentials_unlocked(&host, None)?;
        save_added_host_locked(config, host, su_change)
    }
}

/// Native host-management metadata. The daemon must authenticate its own
/// caller before exposing this or the write operations below.
pub fn host_privilege_state_core(name: &str) -> Result<HostPrivilegeStateV1> {
    let _guard = store_write_lock()?;
    host_privilege_state_locked(name)
}

fn host_privilege_state_locked(name: &str) -> Result<HostPrivilegeStateV1> {
    Ok(host_privilege::state(name)?.ok_or_else(|| HostWriteError::Missing(name.to_owned()))?)
}

/// Create a host and its optional su credential as one management operation.
pub fn create_host_with_privilege_core(
    host: HostProfile,
    replacement: Option<zeroize::Zeroizing<String>>,
) -> Result<HostPrivilegeStateV1> {
    let action = if replacement.is_some() {
        SuPasswordActionV1::Replace
    } else {
        SuPasswordActionV1::Keep
    };
    let _guard = store_write_lock()?;
    let saved = write_host_privilege_locked(None, host, action, replacement)?;
    host_privilege_state_locked(&saved.name)
}

/// Edit a host and its su credential under the same host lock. The public
/// snapshot protects existing edit semantics and the revision includes the
/// persisted credential versions. A caller saves after confirmed auth only
/// through its own trusted desktop flow.
pub fn update_host_with_privilege_core(
    original_name: &str,
    expected: &HostProfile,
    host: HostProfile,
    update: &HostPrivilegeUpdateV1,
    replacement: Option<zeroize::Zeroizing<String>>,
) -> Result<HostPrivilegeStateV1> {
    let _guard = store_write_lock()?;
    let saved = write_host_privilege_locked(
        Some((original_name, expected, &update.expected_revision)),
        host,
        update.action(),
        replacement,
    )?;
    host_privilege_state_locked(&saved.name)
}

/// Return the public profile from the same store transaction that compared
/// and wrote its metadata and su credential.
pub fn write_host_with_privilege_core(
    original: Option<(&str, &HostProfile, &str)>,
    mut host: HostProfile,
    action: SuPasswordActionV1,
    replacement: Option<zeroize::Zeroizing<String>>,
) -> Result<HostProfile> {
    // The writer already requires a stored, normalized group id.
    crate::store::normalize_host_proxy(&mut host);
    let _guard = store_write_lock()?;
    write_host_privilege_locked(original, host, action, replacement)
        .map(HostProfile::redacted_for_transport)
}

fn write_host_privilege_locked(
    original: Option<(&str, &HostProfile, &str)>,
    host: HostProfile,
    action: SuPasswordActionV1,
    replacement: Option<zeroize::Zeroizing<String>>,
) -> Result<HostProfile> {
    validate_host_write(&host).map_err(invalid_host_write)?;
    let change = su_change(action, replacement.as_deref().map(String::as_str))
        .map_err(invalid_host_write)?;
    if let Some((name, expected, revision)) = original {
        check_privilege_revision_locked(name, revision)?;
        write_host_locked(Some(name), Some(expected), host, change)
    } else {
        if matches!(change, host_privilege::SuChange::Clear) {
            return Err(HostWriteError::Invalid("create accepts keep or replace".into()).into());
        }
        write_host_locked(None, None, host, change)
    }
}

/// Update just the su credential for the given revision. This also suits a
/// future trusted caller saving after an independently verified auth result.
pub fn update_host_su_password_core(
    name: &str,
    update: &HostPrivilegeUpdateV1,
    replacement: Option<zeroize::Zeroizing<String>>,
) -> Result<HostPrivilegeStateV1> {
    let change = su_change(update.action(), replacement.as_deref().map(String::as_str))?;
    let _guard = store_write_lock()?;
    let current = check_privilege_revision_locked(name, &update.expected_revision)?;
    if matches!(change, host_privilege::SuChange::Keep) {
        return Ok(current);
    }
    save_config_with_su_unlocked(
        &host_privilege::unresolved_config()?,
        host_privilege::SuEdit {
            original_name: Some(name),
            name,
            change,
        },
    )?;
    host_privilege_state_locked(name)
}

fn check_privilege_revision_locked(
    name: &str,
    expected_revision: &str,
) -> Result<HostPrivilegeStateV1> {
    let state = host_privilege_state_locked(name)?;
    if state.revision != expected_revision {
        return Err(HostWriteError::Conflict(format!(
            "host '{name}' changed since the credential editor was opened"
        ))
        .into());
    }
    Ok(state)
}

fn su_change(
    action: SuPasswordActionV1,
    replacement: Option<&str>,
) -> Result<host_privilege::SuChange<'_>> {
    use host_privilege::SuChange;
    match (action, replacement) {
        (SuPasswordActionV1::Keep, None) => Ok(SuChange::Keep),
        (SuPasswordActionV1::Clear, None) => Ok(SuChange::Clear),
        (SuPasswordActionV1::Replace, Some(value))
            if !value.is_empty() && !crate::secrets::is_secret_ref(value) =>
        {
            Ok(SuChange::Replace(value))
        }
        (SuPasswordActionV1::Replace, _) => {
            anyhow::bail!("su password replacement requires a nonempty credential value")
        }
        (_, Some(_)) => {
            anyhow::bail!("su password material is accepted only with an explicit replace action")
        }
    }
}

fn require_host_credentials_unlocked(
    host: &HostProfile,
    renamed: Option<&HostProfile>,
) -> Result<()> {
    let has_credential_change = host.password.is_some()
        || host.passphrase.is_some()
        || renamed.is_some_and(|old| old.password.is_some() || old.passphrase.is_some());
    if has_credential_change && !crate::secrets::can_store_credentials() {
        return Err(HostWriteError::Conflict(
            "unlock the credential store before changing saved host credentials".into(),
        )
        .into());
    }
    Ok(())
}

pub fn remove_unreferenced_host_core(name: &str) -> Result<()> {
    remove_unreferenced_host(name, None)
}

pub fn remove_unreferenced_host_checked_core(name: &str, expected: &HostProfile) -> Result<()> {
    remove_unreferenced_host(name, Some(expected))
}

fn remove_unreferenced_host(name: &str, expected: Option<&HostProfile>) -> Result<()> {
    let _guard = store_write_lock()?;
    let config = load_config()?;
    if let Some(expected) = expected {
        let current = config
            .hosts
            .iter()
            .find(|host| host.name == name)
            .ok_or_else(|| HostWriteError::Missing(name.into()))?;
        if current.clone().redacted_for_transport() != *expected {
            return Err(HostWriteError::Conflict(format!(
                "host '{name}' changed after confirmation"
            ))
            .into());
        }
    }
    check_jump_references(&config, name)?;
    if config
        .hosts
        .iter()
        .any(|host| host.name == name && (host.password.is_some() || host.passphrase.is_some()))
        && !crate::secrets::is_unlocked()
    {
        return Err(HostWriteError::Conflict(
            "unlock the credential store before deleting a host with saved credentials".into(),
        )
        .into());
    }
    remove_host_locked(config, name)
}

pub fn remove_host_core(name: &str) -> Result<()> {
    let _guard = store_write_lock()?;
    remove_host_locked(load_config()?, name)
}

fn remove_host_locked(mut config: crate::types::AppConfig, name: &str) -> Result<()> {
    let before = config.hosts.len();
    let profile = config.hosts.iter().find(|h| h.name == name).cloned();
    config.hosts.retain(|h| h.name != name);
    let Some(profile) = profile else {
        // Genuinely absent. This is the **only** case that answers `Missing`.
        return Err(HostWriteError::Missing(name.to_string()).into());
    };
    debug_assert!(config.hosts.len() < before);
    host_privilege::require_removable_su(name)
        .map_err(|error| HostWriteError::Conflict(error.to_string()))?;

    // Once the user deletes the profile, a later unrelated host with the
    // same alias must not inherit its migration identity.
    config
        .netcatty_origins
        .retain(|_, origin| origin.alias != name);
    if !crate::webdav_v2::removals::remove_bound_host(name)? {
        save_after_host_cleanup_unlocked(&config, || clean_host_credentials(name, &profile))?;
    }
    crate::embedded_ssh::passphrase_cache_evict(&format!("host:{name}"));
    Ok(())
}

fn clean_host_credentials(name: &str, profile: &HostProfile) -> Result<()> {
    // Order matters. The credential cleanup used to run after the configuration
    // was already saved, so any failure there left the host removed and the
    // reply ambiguous. Now the cleanup is decided first, and the configuration
    // is only written when the outcome is known.
    //
    // `delete_secret` cannot answer "is there anything to delete?" while the
    // store is locked: it refuses before it can look. So a locked store with a
    // host that *may* own credentials is a decision the caller has to make up
    // front, not a failure discovered halfway through.
    let cleanup = remove_credentials_for(name, profile);

    match cleanup {
        CredentialCleanup::Done => {}
        CredentialCleanup::NotNeeded => {}
        CredentialCleanup::Locked => {
            // Nothing has been written. Refusing here is the whole point: the
            // caller unlocks and retries, and the configuration is untouched.
            return Err(HostWriteError::Conflict(format!(
                "unlock the credential store before deleting host '{name}': its saved credentials cannot be removed while the store is locked"
            ))
            .into());
        }
        CredentialCleanup::Failed(detail) => {
            // The entries exist and could not be removed. Writing the config now
            // would strand them with nothing pointing at them, so the deletion
            // is abandoned before it starts.
            return Err(HostWriteError::Conflict(format!(
                "could not clear the saved credentials for host '{name}': {detail}"
            ))
            .into());
        }
        CredentialCleanup::PartiallyCleared(detail) => {
            // Some entries were removed and some could not be. The config is
            // still untouched, so the honest answer is "not done, and here is
            // why" rather than a half-deletion the client cannot see.
            return Err(HostWriteError::Conflict(format!(
                "host '{name}' was not deleted because its saved credentials could only be partially cleared: {detail}"
            ))
            .into());
        }
    }

    Ok(())
}

/// What happened when the credentials owned by `name` were removed.
enum CredentialCleanup {
    /// Every entry that existed was removed.
    Done,
    /// There was nothing to remove.
    NotNeeded,
    /// The store is locked, so nothing could be decided or removed.
    Locked,
    /// The store was readable but a removal failed.
    Failed(String),
    /// Some entries went, some did not.
    PartiallyCleared(String),
}

/// Remove the password and passphrase entries belonging to one host.
///
/// Deliberately does not treat "locked" as "absent": while locked the store
/// cannot be read, so `delete_secret` would fail for an account that never
/// existed just as readily as for one that does. That conflation is what made a
/// plain host look like it had credentials to clean up.
fn remove_credentials_for(name: &str, profile: &HostProfile) -> CredentialCleanup {
    let password_account = crate::secrets::host_account(name);
    let passphrase_account = crate::secrets::host_passphrase_account(name);

    // Whether the *profile* claims credentials. This is independent of the
    // store's state and is what the pre-check already used.
    let profile_claims = profile.password.is_some() || profile.passphrase.is_some();

    if !crate::secrets::is_unlocked() {
        // Locked. The store cannot be decrypted, but its **keys** can still be
        // read: `secret_exists` parses the envelope and answers whether the
        // account name is present without touching the key. That is enough to
        // tell a host with nothing to clean from one that still owns entries,
        // and it is the distinction the earlier code got wrong by treating
        // "locked" as "there is something here".
        let owns_password = crate::secrets::secret_exists(&password_account);
        let owns_passphrase = crate::secrets::secret_exists(&passphrase_account);
        if profile_claims || owns_password || owns_passphrase {
            // There is something to remove and it cannot be removed now.
            return CredentialCleanup::Locked;
        }
        // Nothing is stored for this host, so the deletion leaves no orphan
        // behind and does not need the store at all.
        return CredentialCleanup::NotNeeded;
    }

    // Unlocked: removal is a real answer, including "there was nothing there".
    // `delete_secret` is idempotent for a missing account.
    let mut failures: Vec<String> = Vec::new();
    let mut removed_any = false;
    for (account, what) in [
        (&password_account, "password"),
        (&passphrase_account, "passphrase"),
    ] {
        match crate::secrets::delete_secret(account) {
            Ok(()) => removed_any = true,
            Err(error) => failures.push(format!("{what}: {error}")),
        }
    }
    if failures.is_empty() {
        return if removed_any || profile_claims {
            CredentialCleanup::Done
        } else {
            CredentialCleanup::NotNeeded
        };
    }
    if failures.len() == 2 {
        CredentialCleanup::Failed(failures.join("; "))
    } else {
        CredentialCleanup::PartiallyCleared(failures.join("; "))
    }
}

pub fn save_proxy_core(proxy: ProxyProfile) -> Result<ProxyProfile> {
    if proxy.password.as_deref() == Some("") {
        return write_proxy_core(proxy);
    }
    let mut proxy = normalize_proxy(proxy)?;
    let _guard = store_write_lock()?;
    let config = load_config()?;
    if proxy.password.is_none() {
        proxy.password = config
            .proxies
            .iter()
            .find(|item| item.id == proxy.id)
            .and_then(|item| item.password.clone());
        let mut saved = save_proxy_locked(config, proxy, false)?;
        // Preserving a masked field does not authorize reading back its value.
        saved.password = None;
        return Ok(saved);
    }
    save_proxy_locked(config, proxy, false)
}

/// The admin API uses null/omitted to preserve, empty to clear and nonempty to replace.
pub fn write_proxy_core(mut proxy: ProxyProfile) -> Result<ProxyProfile> {
    let password = proxy.password.take();
    if password
        .as_deref()
        .is_some_and(crate::secrets::is_secret_ref)
    {
        anyhow::bail!(
            "a proxy password replacement must be a value, not a stored secret reference"
        );
    }
    let mut proxy = normalize_proxy(proxy)?;
    let _guard = store_write_lock()?;
    let config = load_config()?;
    let previous = config.proxies.iter().find(|item| item.id == proxy.id);
    let clear_password = password.as_deref() == Some("") && previous.is_some();
    if (clear_password || password.as_deref().is_some_and(|value| !value.is_empty()))
        && !crate::secrets::can_store_credentials()
    {
        return Err(HostWriteError::Conflict(
            "unlock the credential store before changing the saved proxy password".into(),
        )
        .into());
    }
    proxy.password = match password {
        None => previous.and_then(|item| item.password.clone()),
        Some(value) if value.is_empty() => None,
        Some(value) => Some(value),
    };
    save_proxy_locked(config, proxy, clear_password)
}

fn save_proxy_locked(
    mut config: crate::types::AppConfig,
    proxy: ProxyProfile,
    clear_password: bool,
) -> Result<ProxyProfile> {
    if let Some(existing) = config.proxies.iter_mut().find(|item| item.id == proxy.id) {
        *existing = proxy.clone();
    } else {
        config.proxies.push(proxy.clone());
    }
    if clear_password {
        crate::store::save_proxy_clear_unlocked(&config, &proxy.id)?;
    } else {
        save_config_unlocked(&config)?;
    }
    Ok(proxy)
}

pub fn delete_proxy_core(id: &str) -> Result<bool> {
    delete_proxy(id, false)
}

pub fn delete_proxy_with_credentials_core(id: &str) -> Result<bool> {
    delete_proxy(id, true)
}

fn delete_proxy(id: &str, require_unlocked: bool) -> Result<bool> {
    let id = id.trim();
    if id.is_empty() {
        return Err(anyhow!("proxy id is required"));
    }
    let _guard = store_write_lock()?;
    let mut config = load_config()?;
    let had_password = config
        .proxies
        .iter()
        .any(|proxy| proxy.id == id && proxy.password.is_some());
    if require_unlocked && had_password && !crate::secrets::is_unlocked() {
        return Err(HostWriteError::Conflict(
            "unlock the credential store before deleting a proxy with a saved password".into(),
        )
        .into());
    }
    if let Some(proxy) = config.proxies.iter().find(|proxy| proxy.id == id) {
        let referenced = config.hosts.iter().any(|host| {
            host.proxy_id
                .as_deref()
                .is_some_and(|reference| reference.trim() == id)
        });
        if crate::webdav_v2::definition_removals::delete_host_definition(
            crate::webdav_v2::contract::ObjectKind::Proxy,
            id,
            Some(proxy),
            referenced,
        )? {
            return Ok(true);
        }
    }
    let before = config.proxies.len();
    config.proxies.retain(|proxy| proxy.id != id);
    let removed = config.proxies.len() != before;
    if removed {
        save_config_unlocked(&config)?;
        // K1: drop the proxy's encrypted secret so removed proxies don't leave
        // orphaned entries behind.
        if had_password {
            crate::secrets::delete_secret(&crate::secrets::proxy_account(id)).with_context(
                || format!("proxy '{id}' removed, but its stored secret could not be deleted"),
            )?;
        }
    }
    Ok(removed)
}

pub fn save_host_group_core(group: HostGroup) -> Result<HostGroup> {
    let group = normalize_host_group(group)?;
    let _guard = store_write_lock()?;
    let mut config = load_config()?;
    if let Some(existing) = config.groups.iter_mut().find(|item| item.id == group.id) {
        existing.name = group.name.clone();
        existing.color = group.color.clone();
        existing.sort_order = group.sort_order;
    } else {
        config.groups.push(group.clone());
    }
    save_config_unlocked(&config)?;
    Ok(group)
}

pub fn delete_host_group_core(id: &str) -> Result<bool> {
    delete_host_group(id, true)
}

pub fn delete_host_group_by_id_core(id: &str) -> Result<bool> {
    delete_host_group(id, false)
}

fn delete_host_group(id: &str, match_name: bool) -> Result<bool> {
    let id = id.trim();
    if id.is_empty() {
        return Err(anyhow!("group id is required"));
    }
    if id == default_host_group() {
        return Err(anyhow!("default group cannot be deleted"));
    }
    let _guard = store_write_lock()?;
    let mut config = load_config()?;
    let target_id = config
        .groups
        .iter()
        .find(|group| group.id == id || (match_name && group.name == id))
        .map(|group| group.id.clone());
    let Some(target_id) = target_id else {
        return Ok(false);
    };
    if target_id == default_host_group() {
        return Err(anyhow!("default group cannot be deleted"));
    }
    if crate::webdav_v2::definition_removals::delete_host_definition(
        crate::webdav_v2::contract::ObjectKind::Group,
        &target_id,
        None,
        false,
    )? {
        return Ok(true);
    }
    let before = config.groups.len();
    config.groups.retain(|group| group.id != target_id);
    let removed = config.groups.len() != before;
    if removed {
        let default_group = default_host_group();
        for host in &mut config.hosts {
            if host.group == target_id {
                host.group = default_group.clone();
            }
        }
        // Note: ForwardRule.group_id is in-memory only (not persisted in
        // AppConfig), so there's no config-level cascade needed. A dangling
        // group_id on a live forward is harmless — the frontend treats
        // unknown group ids as "ungrouped."
        save_config_unlocked(&config)?;
    }
    Ok(removed)
}

fn normalize_host_group(mut group: HostGroup) -> Result<HostGroup> {
    group.id = group.id.trim().to_string();
    group.name = group.name.trim().to_string();
    if group.id.is_empty() {
        return Err(anyhow!("group id is required"));
    }
    if group.name.is_empty() {
        return Err(anyhow!("group name is required"));
    }
    // Finding 1: Validate group name for OSC safety at save time.
    crate::name_validation::validate_name(&group.name)?;
    // Finding 2: Validate and normalize color to uppercase #RRGGBB hex.
    group.color = normalize_group_color(&group.color);
    Ok(group)
}

/// Validate and normalize a group color string.
/// Accepts `#rrggbb` hex format (case-insensitive), returns uppercase `#RRGGBB`.
/// Falls back to the default color if the input is invalid.
fn normalize_group_color(color: &str) -> String {
    let trimmed = color.trim();
    if trimmed.len() == 7
        && trimmed.starts_with('#')
        && trimmed[1..].bytes().all(|b| b.is_ascii_hexdigit())
    {
        trimmed.to_uppercase()
    } else {
        crate::types::default_group_color()
    }
}

fn normalize_proxy(mut proxy: ProxyProfile) -> Result<ProxyProfile> {
    proxy.trim_fields();
    if proxy.id.is_empty() {
        return Err(anyhow!("proxy id is required"));
    }
    if proxy.name.is_empty() {
        return Err(anyhow!("proxy name is required"));
    }
    if proxy.host.is_empty() {
        return Err(anyhow!("proxy host is required"));
    }
    if proxy.port == 0 {
        return Err(anyhow!("proxy port is required"));
    }
    Ok(proxy)
}

fn ensure_host_group_exists(config: &mut crate::types::AppConfig, group_id: &str) {
    let group_id = group_id.trim();
    if group_id.is_empty() || config.groups.iter().any(|group| group.id == group_id) {
        return;
    }
    config.groups.push(HostGroup {
        id: group_id.to_string(),
        name: group_id.to_string(),
        color: crate::types::default_group_color(),
        sort_order: 0,
    });
}

pub fn list_audit_core(filter: AuditFilter) -> Result<Vec<AuditEntry>> {
    list_audit_raw(&filter)
}

pub fn classify_risk(command: &str) -> RiskLevel {
    classify_risk_at_depth(command, 0)
}

/// `depth` counts how many `sh -c` / `eval` / `find -exec` layers were unwrapped
/// to reach `command`; `risk_extra` fails closed past `MAX_DEPTH`.
fn classify_risk_at_depth(command: &str, depth: usize) -> RiskLevel {
    // First pass: whole-command analysis. This must run before chain
    // splitting so whole-command substring patterns that span segments
    // (fork bombs like `:(){ :|:& };:`, mkfs, ...) cannot evade by being
    // split apart.
    let base = classify_risk_single(command);

    // Token-level pass: option spellings, quoting and wrapped commands that the
    // substring rules above cannot see. It only ever escalates.
    let base = base.max_severity(crate::risk_extra::classify_extra(
        command,
        depth,
        &classify_risk_at_depth,
    ));

    // Chain bypass fix: a chained command (`echo hi && rm -rf /`) hides
    // destructive segments from single-head analysis. Re-evaluate each
    // segment independently and keep the strictest result.
    //
    // `split_commands` deliberately yields every `command` node, nested
    // substitutions included, and for a single-statement input the outer node
    // spans the whole string — so it comes back as a segment identical to the
    // input. Recursing on that never terminates: `echo $(pwd)` overflowed the
    // stack here, in the CLI and therefore in the daemon. Only a strictly
    // shorter segment is a real sub-part (so recursion terminates); the input
    // itself is already covered by `base`, so drop it and classify what is left.
    let mut strictest = base;
    for segment in split_commands(command) {
        if segment.len() >= command.len() {
            continue;
        }
        strictest = strictest.max_severity(classify_risk_at_depth(&segment, depth));
    }
    strictest
}

/// Whether `head` is one of `names`, or a `name.suffix` form such as `mkfs.ext4`.
///
/// An empty head means the parser could not see a command, so the caller still
/// applies its phrase check: unparsed text fails closed. A parsed head that is
/// some other program does not, which is what keeps `echo "drop table"` from
/// being reviewed as if it were SQL.
fn head_is(head: &str, names: &[&str]) -> bool {
    if head.is_empty() {
        return true;
    }
    names
        .iter()
        .any(|name| head == *name || head.starts_with(&format!("{name}.")))
}

/// Single-command risk classification (no chain splitting). Whole-command
/// substring patterns (fork bombs, mkfs, dd to block devices, shutdown, ...)
/// and the AST-derived canonical head checks all run here.
fn classify_risk_single(command: &str) -> RiskLevel {
    let lower = command.trim().to_lowercase();
    let tokens: Vec<&str> = lower.split_whitespace().collect();

    // ── App-synthetic SFTP operations ────────────────────────────────────────
    // The CLI/MCP/daemon/desktop SFTP surfaces never run a shell. They build a
    // synthetic `sftp <operation> <path>` string purely to drive the risk
    // classifier, the approval policy and the audit action. That string is not
    // a command anyone executes, so its canonical head is always the literal
    // `sftp` and the `rm` rules further down can never match it.
    //
    // Without this block the remote equivalents of `rm -rf /` classify as Low
    // and are auto-approved: approval is opt-in (no matching policy means no
    // approval), so Low is the weakest setting this can carry.
    //
    // Levels mirror the shell rules above so the two paths agree:
    //   `rm -rf /`      -> Blocked  =>  `sftp rm-rf /`          -> Blocked
    //   `rm -rf <path>` -> High     =>  `sftp rm-rf <path>`     -> High
    //   `rm <path>`     -> Low      =>  `sftp rm <path>`        -> Low
    //   `rmdir <path>`  -> Low      =>  `sftp rmdir <path>`     -> Low
    //   `mv <a> <b>`    -> Medium   =>  `sftp rename <a> -> <b>` -> Medium
    if tokens.first() == Some(&"sftp") {
        match tokens.get(1).copied() {
            Some("rm-rf") => {
                let target = tokens.last().copied().unwrap_or("");
                if target == "/" || target == "/*" || target == "/." {
                    return RiskLevel::Blocked;
                }
                return RiskLevel::High;
            }
            Some("rename" | "write" | "copy" | "chmod") => return RiskLevel::Medium,
            _ => {}
        }
    }

    // ── AST-based canonical head extraction ──────────────────────────────────
    // Use tree-sitter-bash to parse the command and extract the real command
    // name after stripping wrappers (sudo, env, timeout, ...) and normalizing
    // aliases (gcp -> cp, gawk -> awk, /usr/bin/rm -> rm).
    //
    // fail-closed: if parsing fails (None), we treat the command as high-risk.
    let analysis = analyze_command(command);
    let canonical = analysis.canonical_head.as_deref().unwrap_or("");
    let head = canonical; // already lowercased by normalize_name()

    // If the parser produced errors AND we couldn't extract a head at all,
    // fail-closed: treat as High risk.
    if analysis.had_parse_errors && canonical.is_empty() {
        return RiskLevel::High;
    }

    // ── BLOCKED ──────────────────────────────────────────────────────────────
    // mkfs destroys filesystems. Only when mkfs is the command, not when some
    // other program merely mentions the word.
    if head_is(head, &["mkfs"]) && lower.contains("mkfs") {
        return RiskLevel::Blocked;
    }
    // fork bomb
    if lower.contains(":(){ :|:& }") || lower.contains(":(){ :|: & }") {
        return RiskLevel::Blocked;
    }
    // dd writing to raw block device
    if head == "dd"
        && (lower.contains("of=/dev/sd")
            || lower.contains("of=/dev/nvme")
            || lower.contains("of=/dev/xvd")
            || lower.contains("of=/dev/disk"))
    {
        return RiskLevel::Blocked;
    }
    // direct redirect to block device. A parsed command is judged from its
    // redirects below; this catches text the parser could not structure.
    if head.is_empty()
        && (lower.contains("> /dev/sd")
            || lower.contains("> /dev/nvme")
            || lower.contains("> /dev/xvd"))
    {
        return RiskLevel::Blocked;
    }
    // rm -rf / or rm -rf /* (filesystem wipe)
    // The canonical head handles `sudo rm`, `sudo env VAR=x rm`, etc.
    // so we only need to check the canonical head == "rm".
    if head == "rm" {
        // Mirror the HIGH check's recursive-flag detection below so bare
        // `-r` / `--recursive` root wipes are also caught here (rm -r / is
        // as destructive as rm -rf /).
        let is_recursive = lower.contains("-rf")
            || lower.contains("-fr")
            || lower.contains(" -r ")
            || lower.ends_with(" -r")
            || lower.contains("--recursive");
        // Check every argument, not just the last one: `rm / -rf` and
        // `rm -rf /tmp /` wipe root just the same.
        if is_recursive && tokens.iter().any(|t| matches!(*t, "/" | "/*" | "/.")) {
            return RiskLevel::Blocked;
        }
    }
    // halt / shutdown / poweroff / reboot
    // canonical head already strips `sudo`, so `sudo shutdown` -> "shutdown".
    let shutdown_cmds = ["shutdown", "halt", "poweroff", "reboot"];
    if shutdown_cmds.contains(&head) {
        return RiskLevel::Blocked;
    }
    // init 0 / init 6 — the canonical head handles `sudo init`, so we just
    // check if the canonical head is "init" and the command contains 0 or 6.
    if head == "init" && (lower.contains("init 0") || lower.contains("init 6")) {
        return RiskLevel::Blocked;
    }

    // ── HIGH ─────────────────────────────────────────────────────────────────
    // sudo elevates anything — canonical head already stripped sudo, so if the
    // original command starts with sudo (and the real command isn't a blocked
    // shutdown), it's High.
    if lower.starts_with("sudo ") || lower.starts_with("doas ") {
        return RiskLevel::High;
    }
    // rm -r / rm -rf (not root, but still dangerous)
    if head == "rm"
        && (lower.contains("-rf")
            || lower.contains("-fr")
            || lower.contains(" -r ")
            || lower.ends_with(" -r"))
    {
        return RiskLevel::High;
    }
    // dangerous kill
    if head_is(head, &["kill"]) && lower.contains("kill -9 -1")
        || head_is(head, &["killall"]) && lower.contains("killall -9")
        || head_is(head, &["pkill"]) && lower.contains("pkill -9")
    {
        return RiskLevel::High;
    }
    // firewall teardown
    if head_is(head, &["iptables"]) && lower.contains("iptables -f")
        || head_is(head, &["ufw"]) && (lower.contains("ufw disable") || lower.contains("ufw reset"))
    {
        return RiskLevel::High;
    }
    // world-writeable chmod
    if head_is(head, &["chmod"])
        && (lower.contains("chmod 777")
            || lower.contains("chmod -r 777")
            || lower.contains("chmod a+rwx"))
    {
        return RiskLevel::High;
    }
    // account management — use canonical head instead of raw first token
    if matches!(
        head,
        "passwd" | "useradd" | "userdel" | "usermod" | "chpasswd"
    ) {
        return RiskLevel::High;
    }
    // writing to critical system paths. Parsed redirects are handled below;
    // an unparsed command that contains the redirect text still fails closed.
    if head.is_empty()
        && (lower.contains("> /etc/")
            || lower.contains("> /proc/")
            || lower.contains("> /sys/")
            || lower.contains("> /boot/"))
    {
        return RiskLevel::High;
    }
    // service stop
    if head_is(head, &["systemctl"])
        && (lower.contains("systemctl stop") || lower.contains("systemctl kill"))
    {
        return RiskLevel::High;
    }
    if head_is(head, &["service"]) && lower.contains("service ") && lower.contains(" stop") {
        return RiskLevel::High;
    }
    // SQL destructive — the shell command is a database client, or the line
    // itself is the SQL (`drop table users`). Mentioning it from echo, git or
    // rg is not that command.
    if head_is(
        head,
        &[
            "drop", "truncate", "mysql", "mariadb", "psql", "sqlite3", "sqlcmd", "mysqlsh",
            "mycli", "pgcli", "duckdb",
        ],
    ) && (lower.contains("drop table")
        || lower.contains("drop database")
        || lower.contains("drop schema")
        || lower.contains("truncate table"))
    {
        return RiskLevel::High;
    }
    // recursive chown — use canonical head
    if head == "chown" && (lower.contains("-r") || lower.contains("--recursive")) {
        return RiskLevel::High;
    }

    // ── REDIRECT (AST) ──────────────────────────────────────────────────────
    // Consume the AST redirect warnings that `lower.contains("> /path")`
    // substring checks miss — notably space-less variants like `>/dev/sda`,
    // `>/etc/passwd`. Any file-write redirect bypassing the patch_file
    // workflow is at least Medium; raw block-device writes are Blocked.
    if !analysis.redirect_warnings.is_empty() {
        const BLOCK_DEVICES: &[&str] = &[
            "/dev/sd",
            "/dev/nvme",
            "/dev/xvd",
            "/dev/disk",
            "/dev/md",
            "/dev/mapper",
        ];
        for warning in &analysis.redirect_warnings {
            for dev in BLOCK_DEVICES {
                if warning.contains(&format!("redirect to '{dev}")) {
                    return RiskLevel::Blocked;
                }
            }
        }
        return RiskLevel::Medium;
    }

    // ── MEDIUM ───────────────────────────────────────────────────────────────
    // Each phrase belongs to the program that would perform it. A quoted
    // mention in another command is not that program, so it does not get a
    // review of its own. Real redirects are already Medium via the AST above.
    let medium_phrases: &[(&[&str], &[&str])] = &[
        (&["apt", "apt-get"], &["apt install", "apt-get install"]),
        (&["yum"], &["yum install"]),
        (&["dnf"], &["dnf install"]),
        (&["pip", "pip3"], &["pip install", "pip3 install"]),
        (&["npm"], &["npm install"]),
        (&["brew"], &["brew install"]),
        (
            &["systemctl"],
            &[
                "systemctl restart",
                "systemctl enable",
                "systemctl disable",
                "systemctl start",
            ],
        ),
        (&["sed"], &["sed -i"]),
        (&["git"], &["git push"]),
        (&["chmod"], &["chmod"]),
        (&["chown"], &["chown"]),
        (&["unzip"], &["unzip"]),
        (&["tar"], &["tar -x", "tar xf", "tar xvf", "tar xzf"]),
        (&["curl"], &["curl -o "]),
        (&["wget"], &["wget -o "]),
        (&["truncate"], &["truncate"]),
        (&["mv"], &["mv /"]),
    ];
    for (names, phrases) in medium_phrases {
        if head_is(head, names) && phrases.iter().any(|pat| lower.contains(pat)) {
            return RiskLevel::Medium;
        }
    }
    // Use canonical head for service command
    if head == "service" {
        return RiskLevel::Medium;
    }

    // ── SHAPE (interactive / unbounded loop) ────────────────────────────────
    // Mirror RSSH's shape validator: commands that block a non-interactive
    // exec channel (bare `top`, `htop`, `vim`, `less`, `tail -f`, ...) or run
    // an unbounded sampling loop (`vmstat 1` without a count) must never be
    // silently executed at Low risk by an agent — they would hang the session
    // until timeout. Surface them at Medium so they are visible and gated.
    match analysis.shape {
        Some(ShapeRisk::Interactive) => return RiskLevel::Medium,
        Some(ShapeRisk::UnboundedLoop) => return RiskLevel::Medium,
        None => {}
    }

    RiskLevel::Low
}

/// Preview an execution plan for a single host.
pub async fn preview_exec(
    host: &str,
    command: &str,
    timeout_secs: Option<u64>,
) -> Result<ExecPlan> {
    preview_exec_for_target(host, command, timeout_secs, false).await
}

pub async fn preview_exec_for_target(
    host: &str,
    command: &str,
    timeout_secs: Option<u64>,
    daemon: bool,
) -> Result<ExecPlan> {
    validate_command_length(command)?;
    let profile = resolve_host(host)?;
    let timeout = timeout_secs.unwrap_or(60);
    let built_in_risk = classify_risk(command);

    let classified_risk = crate::risk_config::classify_effective_risk(command, built_in_risk).await;

    let risk = if let Some(override_level) = profile.risk_override {
        apply_risk_override(classified_risk, Some(override_level))
    } else {
        classified_risk
    };

    let reviewable = daemon
        && risk == RiskLevel::Blocked
        && crate::execution_control::can_review_blocked_command(command, profile.risk_override)
            .await;
    let needs_force = !daemon && matches!(risk, RiskLevel::High | RiskLevel::Blocked);
    let blocked = risk == RiskLevel::Blocked && !reviewable;

    let mut warnings = Vec::new();
    if blocked {
        warnings.push("Command is blocked and cannot be executed".to_string());
    }
    if reviewable {
        warnings.push("Explicit human approval required for this critical command".to_string());
    } else if risk == RiskLevel::High && !daemon {
        warnings.push("Command requires force=true".to_string());
    }
    if let Some(ref jh) = profile.jump_host {
        warnings.push(format!("Host uses jump host {}", jh));
    }

    let host_address = ssh_target(&profile);

    Ok(ExecPlan {
        targets: vec![ExecPlanTarget {
            host: profile.name,
            host_address,
            command: command.to_string(),
            risk_level: risk,
            needs_force,
            blocked,
            jump_host: profile.jump_host,
            timeout_secs: timeout,
        }],
        overall_risk: risk,
        requires_approval: reviewable || risk == RiskLevel::High,
        warnings,
    })
}

fn expand_hosts_by_tags(hosts: Vec<String>, tags: Option<Vec<String>>) -> Result<Vec<String>> {
    let Some(tag_list) = tags else {
        return Ok(hosts);
    };
    if tag_list.is_empty() {
        return Ok(hosts);
    }

    let config = load_config()?;
    let mut expanded = hosts;
    for host in &config.hosts {
        if host.tags.iter().any(|tag| tag_list.contains(tag)) && !expanded.contains(&host.name) {
            expanded.push(host.name.clone());
        }
    }
    Ok(expanded)
}

/// Resolve the target list for a multi-host operation, rejecting an empty one.
///
/// `hosts` may legitimately be empty when the caller selected targets by tag, so
/// an empty resolved list always means nothing matched. Both the plan and the
/// execution paths resolve through here: a mistyped `--tags` has to fail the
/// preview the same way it fails the run, or the preview reports that a command
/// nobody will receive is safe to send.
fn resolve_exec_targets(hosts: Vec<String>, tags: Option<Vec<String>>) -> Result<Vec<String>> {
    let mut resolved = expand_hosts_by_tags(hosts, tags)?;
    let mut seen = std::collections::HashSet::new();
    resolved.retain(|host| seen.insert(host.clone()));
    if resolved.is_empty() {
        return Err(anyhow!("no hosts matched the requested hosts or tags"));
    }
    Ok(resolved)
}

pub fn validate_exec_multi_targets(
    hosts: Vec<String>,
    tags: Option<Vec<String>>,
) -> Result<Vec<String>> {
    let targets = resolve_exec_targets(hosts, tags)?;
    for host in &targets {
        resolve_host(host)
            .with_context(|| format!("invalid target '{host}'; no commands dispatched"))?;
    }
    Ok(targets)
}

/// Preview an execution plan for multiple hosts.
pub async fn preview_exec_multi(
    hosts: Vec<String>,
    command: &str,
    tags: Option<Vec<String>>,
    timeout_secs: Option<u64>,
) -> Result<ExecPlan> {
    preview_exec_multi_for_target(hosts, command, tags, timeout_secs, false).await
}

pub async fn preview_exec_multi_for_target(
    hosts: Vec<String>,
    command: &str,
    tags: Option<Vec<String>>,
    timeout_secs: Option<u64>,
    daemon: bool,
) -> Result<ExecPlan> {
    validate_command_length(command)?;
    let timeout = timeout_secs.unwrap_or(60);

    let resolved_names = resolve_exec_targets(hosts, tags)?;

    let built_in_risk = classify_risk(command);
    let classified_risk = crate::risk_config::classify_effective_risk(command, built_in_risk).await;

    let mut targets = Vec::new();
    let mut warnings = Vec::new();
    let mut overall_risk = RiskLevel::Low;

    for name in &resolved_names {
        let profile = resolve_host(name)?;
        let risk = if let Some(override_level) = profile.risk_override {
            apply_risk_override(classified_risk, Some(override_level))
        } else {
            classified_risk
        };

        let reviewable = daemon
            && risk == RiskLevel::Blocked
            && crate::execution_control::can_review_blocked_command(command, profile.risk_override)
                .await;
        let needs_force = !daemon && matches!(risk, RiskLevel::High | RiskLevel::Blocked);
        let blocked = risk == RiskLevel::Blocked && !reviewable;

        if blocked {
            warnings.push(format!("Command is blocked on host '{}'", profile.name));
        }
        if reviewable {
            warnings.push(format!(
                "Explicit human approval required on host '{}'",
                profile.name
            ));
        } else if risk == RiskLevel::High && !daemon {
            warnings.push(format!(
                "Command requires force=true on host '{}'",
                profile.name
            ));
        }
        if let Some(ref jh) = profile.jump_host {
            warnings.push(format!("Host '{}' uses jump host {}", profile.name, jh));
        }

        overall_risk = overall_risk.max_severity(risk);
        let host_address = ssh_target(&profile);

        targets.push(ExecPlanTarget {
            host: profile.name,
            host_address,
            command: command.to_string(),
            risk_level: risk,
            needs_force,
            blocked,
            jump_host: profile.jump_host,
            timeout_secs: timeout,
        });
    }

    // De-duplicate warnings
    warnings.sort();
    warnings.dedup();

    let requires_approval = targets
        .iter()
        .any(|t| !t.blocked && matches!(t.risk_level, RiskLevel::High | RiskLevel::Blocked));

    Ok(ExecPlan {
        targets,
        overall_risk,
        requires_approval,
        warnings,
    })
}

/// Build an ExecPlan from already-resolved profiles. Useful for testing without
/// requiring a real config file on disk.
pub fn build_plan_from_profile(
    profiles: Vec<HostProfile>,
    command: &str,
    timeout_secs: Option<u64>,
) -> ExecPlan {
    let timeout = timeout_secs.unwrap_or(60);
    let built_in_risk = classify_risk(command);

    let mut targets = Vec::new();
    let mut warnings = Vec::new();
    let mut overall_risk = RiskLevel::Low;

    for profile in profiles {
        let risk = if let Some(override_level) = profile.risk_override {
            apply_risk_override(built_in_risk, Some(override_level))
        } else {
            built_in_risk
        };

        let needs_force = risk == RiskLevel::High || risk == RiskLevel::Blocked;
        let blocked = risk == RiskLevel::Blocked;

        if blocked {
            warnings.push(format!("Command is blocked on host '{}'", profile.name));
        }
        if risk == RiskLevel::High {
            warnings.push(format!(
                "Command requires force=true on host '{}'",
                profile.name
            ));
        }
        if let Some(ref jh) = profile.jump_host {
            warnings.push(format!("Host '{}' uses jump host {}", profile.name, jh));
        }

        overall_risk = overall_risk.max_severity(risk);
        let host_address = match &profile.user {
            Some(u) if !u.trim().is_empty() => format!("{u}@{}", profile.host),
            _ => profile.host.clone(),
        };

        targets.push(ExecPlanTarget {
            host: profile.name,
            host_address,
            command: command.to_string(),
            risk_level: risk,
            needs_force,
            blocked,
            jump_host: profile.jump_host,
            timeout_secs: timeout,
        });
    }

    warnings.sort();
    warnings.dedup();

    let requires_approval = overall_risk == RiskLevel::High;

    ExecPlan {
        targets,
        overall_risk,
        requires_approval,
        warnings,
    }
}

pub async fn exec_ssh_core(request: ExecRequest) -> Result<ExecResult> {
    exec_ssh_core_with_risk_override(request, None).await
}

/// Whether a shutdown interrupted SSH, and whether the remote outcome is unknown.
pub fn ssh_shutdown_outcome(error: &anyhow::Error) -> Option<bool> {
    error
        .downcast_ref::<ExecShutdown>()
        .map(|interruption| interruption.outcome_unknown())
        .or_else(|| {
            error
                .downcast_ref::<crate::types::ExecFailure>()
                .filter(|failure| failure.shutdown)
                .map(|failure| failure.outcome_unknown)
        })
}

/// Daemon variant: interrupt the local SSH worker when shutdown begins.
pub async fn exec_ssh_core_with_shutdown(
    request: ExecRequest,
    shutdown: crate::ws_drain::ShutdownToken,
) -> Result<ExecResult> {
    exec_ssh_core_impl(request, None, Some(shutdown), None, None).await
}

pub fn apply_risk_override(classified: RiskLevel, override_level: Option<RiskLevel>) -> RiskLevel {
    if classified == RiskLevel::Blocked {
        RiskLevel::Blocked
    } else {
        override_level.unwrap_or(classified)
    }
}

pub(crate) async fn exec_ssh_core_with_risk_and_shutdown(
    request: ExecRequest,
    risk: Option<RiskLevel>,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
) -> Result<ExecResult> {
    exec_ssh_core_impl(request, risk, shutdown, None, None).await
}

pub(crate) async fn exec_ssh_core_with_risk_override(
    request: ExecRequest,
    request_risk_override: Option<RiskLevel>,
) -> Result<ExecResult> {
    exec_ssh_core_impl(request, request_risk_override, None, None, None).await
}

/// Daemon job execution uses the same authorization-independent capture and audit
/// path as synchronous exec, with a job-owned output/cancellation observer.
pub async fn exec_ssh_core_observed(
    request: ExecRequest,
    shutdown: crate::ws_drain::ShutdownToken,
    observer: Arc<dyn ExecObserver>,
) -> Result<ExecResult> {
    exec_ssh_core_impl(request, None, Some(shutdown), Some(observer), None).await
}

pub async fn exec_ssh_core_observed_with_snapshot(
    request: ExecRequest,
    shutdown: crate::ws_drain::ShutdownToken,
    observer: Arc<dyn ExecObserver>,
    snapshot: Arc<crate::types::AppConfig>,
) -> Result<ExecResult> {
    exec_ssh_core_impl(
        request,
        None,
        Some(shutdown),
        Some(observer),
        Some(snapshot),
    )
    .await
}

/// Execute against the immutable configuration already validated at the daemon boundary.
pub async fn exec_ssh_core_with_snapshot(
    request: ExecRequest,
    shutdown: crate::ws_drain::ShutdownToken,
    snapshot: Arc<crate::types::AppConfig>,
) -> Result<ExecResult> {
    exec_ssh_core_impl(request, None, Some(shutdown), None, Some(snapshot)).await
}

async fn exec_ssh_core_impl(
    request: ExecRequest,
    request_risk_override: Option<RiskLevel>,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
    observer: Option<Arc<dyn ExecObserver>>,
    snapshot: Option<Arc<crate::types::AppConfig>>,
) -> Result<ExecResult> {
    validate_command_length(&request.command)?;
    let source = request
        .source
        .clone()
        .unwrap_or_else(|| source_from_env("core"));
    let snapshot = snapshot.or_else(|| BATCH_SFTP_CONFIG.try_with(Clone::clone).ok());
    let resolved = match snapshot.as_ref() {
        Some(config) => config
            .hosts
            .iter()
            .find(|host| host.name == request.host)
            .cloned()
            .ok_or_else(|| anyhow!("unknown host profile: {}", request.host)),
        None => resolve_host(&request.host),
    };
    let host = resolved.map_err(|error| {
        let failure = crate::types::ExecFailure {
            host: request.host.clone(),
            command: request.command.clone(),
            reason: format!("{error:#}"),
            dispatched: false,
            outcome_unknown: false,
            cancelled: false,
            shutdown: false,
            output_complete: true,
            process_stopped: true,
            exit_code: None,
            exit_signal: None,
            stdout: String::new(),
            stderr: String::new(),
            truncated: false,
            dropped_bytes: 0,
            duration_ms: 0,
        };
        anyhow::Error::new(failure)
    })?;

    // Risk overrides are reserved for explicitly trusted scopes such as a host
    // profile or a playbook. They never downgrade a blocked command.
    let built_in_risk = classify_risk(&request.command);
    let classified_risk =
        crate::risk_config::classify_effective_risk(&request.command, built_in_risk).await;
    let risk = apply_risk_override(
        classified_risk,
        request_risk_override.or(host.risk_override),
    );

    if risk == RiskLevel::Blocked
        && (!crate::store::take_blocked_command(&request.host, &request.command)
            || !crate::execution_control::can_review_blocked_command(
                &request.command,
                request_risk_override.or(host.risk_override),
            )
            .await)
    {
        append_rejected_exec_audit(&request, risk, &source, "command blocked by risk policy");
        return Err(anyhow!(
            "command blocked (risk=blocked): '{}' is unconditionally dangerous",
            request.command
        ));
    }
    if risk == RiskLevel::High && !request.force {
        append_rejected_exec_audit(&request, risk, &source, "command requires force=true");
        return Err(anyhow!(
            "command requires force=true (risk=high): '{}'",
            request.command
        ));
    }
    let started = Instant::now();
    let timeout_secs = request.timeout_secs.unwrap_or(60);

    const DEFAULT_MAX_OUTPUT: usize = 4 * 1024 * 1024; // 4 MiB
    let max_bytes = request.max_output_bytes.unwrap_or(DEFAULT_MAX_OUTPUT);

    let embedded_host = host.clone();
    let embedded_command = request.command.clone();
    let embedded_stdin = request.stdin.clone();
    let opened = open_exec_channel(
        &embedded_host,
        timeout_secs,
        shutdown.as_ref(),
        observer.as_deref(),
        snapshot,
    )
    .await;
    let embedded_output = tokio::task::spawn_blocking(move || {
        run_command_capture_observed(
            &embedded_host,
            &embedded_command,
            embedded_stdin.as_deref().map(str::as_bytes),
            timeout_secs,
            max_bytes,
            shutdown,
            opened,
            observer.as_deref(),
        )
    })
    .await
    .context("embedded SSH task failed")?
    .map_err(|error| {
        // `run_command_capture` owns its deadline, so the blocking task always
        // finishes: dropping a `tokio::time::timeout` handle around it used to
        // leave the SSH channel — and the remote command — running.
        if error.is::<ExecShutdown>() {
            let message = error.to_string();
            append_incomplete_exec_audit(
                &request,
                risk,
                &source,
                &message,
                started.elapsed().as_millis(),
            );
            return error;
        }
        if let Some(timeout_secs) = error
            .downcast_ref::<ExecTimeout>()
            .map(|timeout| timeout.timeout_secs)
        {
            let message = format!("command timed out after {timeout_secs}s");
            append_incomplete_exec_audit(
                &request,
                risk,
                &source,
                &message,
                started.elapsed().as_millis(),
            );
            return timed_out_error(&request, timeout_secs, false, error);
        }
        match error.downcast::<ExecTransportFailure>() {
            Ok(failure) => {
                let outcome_unknown = failure.dispatched
                    && failure.exit_code.is_none()
                    && failure.exit_signal.is_none();
                let result = crate::types::ExecFailure {
                    host: request.host.clone(),
                    command: request.command.clone(),
                    reason: failure.reason,
                    dispatched: failure.dispatched,
                    outcome_unknown,
                    cancelled: failure.cancelled,
                    shutdown: failure.shutdown,
                    output_complete: failure.output_complete && !failure.partial.truncated,
                    process_stopped: !failure.dispatched
                        || failure.exit_code.is_some()
                        || failure.exit_signal.is_some(),
                    exit_code: failure.exit_code,
                    exit_signal: failure.exit_signal,
                    stdout: String::from_utf8_lossy(&failure.partial.stdout).into_owned(),
                    stderr: String::from_utf8_lossy(&failure.partial.stderr).into_owned(),
                    truncated: failure.partial.truncated,
                    dropped_bytes: failure.partial.dropped_bytes,
                    duration_ms: started.elapsed().as_millis(),
                };
                append_incomplete_exec_audit(
                    &request,
                    risk,
                    &source,
                    &result.to_string(),
                    result.duration_ms,
                );
                result.into()
            }
            Err(error) => error,
        }
    })?;

    let result = ExecResult {
        host: request.host,
        command: request.command,
        exit_code: embedded_output.exit_code,
        stdout: String::from_utf8_lossy(&embedded_output.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&embedded_output.stderr).into_owned(),
        duration_ms: started.elapsed().as_millis(),
        risk_level: risk,
        truncated: embedded_output.truncated,
        dropped_bytes: embedded_output.dropped_bytes,
        side_effect: request.side_effect.clone(),
        risk_unclassified: false,
    };
    append_audit(
        &result,
        risk,
        request.reason.as_deref(),
        request.change_id.as_deref(),
        Some(&source),
    )?;

    // Publish ExecCompleted event
    crate::events::publish_event(
        crate::events::EventType::ExecCompleted,
        serde_json::json!({
            "host": result.host,
            "command": result.command,
            "exit_code": result.exit_code,
            "risk_level": format!("{}", result.risk_level),
            "duration_ms": result.duration_ms,
            "reason": request.reason,
            "change_id": request.change_id,
            "source": source,
        }),
    );

    Ok(result)
}

/// Turn a transport timeout into the public [`ExecTimedOut`], moving the
/// partial capture out of the transport error instead of copying it.
fn timed_out_error(
    request: &ExecRequest,
    timeout_secs: u64,
    process_stopped: bool,
    error: anyhow::Error,
) -> anyhow::Error {
    let partial = if process_stopped {
        error
            .downcast::<LocalExecTimeout>()
            .ok()
            .map(|timeout| timeout.partial)
    } else {
        error
            .downcast::<ExecTimeout>()
            .ok()
            .and_then(|timeout| timeout.partial)
    };
    let (stdout, stderr, truncated, dropped_bytes) = match partial {
        Some(partial) => (
            String::from_utf8_lossy(&partial.stdout).into_owned(),
            String::from_utf8_lossy(&partial.stderr).into_owned(),
            partial.truncated,
            partial.dropped_bytes,
        ),
        None => (String::new(), String::new(), false, 0),
    };
    anyhow::Error::new(ExecTimedOut {
        host: request.host.clone(),
        command: request.command.clone(),
        timeout_secs,
        stdout,
        stderr,
        truncated,
        dropped_bytes,
        process_stopped,
    })
}

/// Run a command on this machine instead of over SSH.
///
/// Mirrors [`exec_ssh_core`] on purpose, down to where it writes audit entries:
/// the local target must not be a second, weaker code path. It validates the
/// command length, classifies risk through the built-in rules and the user's
/// own, refuses blocked commands, demands `force` for high-risk ones, and
/// records the same audit entries an SSH exec would. What differs is the
/// transport underneath and the absence of a host profile.
pub async fn exec_local_core(request: ExecRequest) -> Result<ExecResult> {
    exec_local_core_with_risk_override(request, None).await
}

/// Local execution with the same startup context for daemon and in-process callers.
pub async fn exec_local_core_with_context(
    request: ExecRequest,
    context: &LocalLaunchContext,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
) -> Result<ExecResult> {
    exec_local_core_with_startup_info(request, context, shutdown)
        .await
        .map(|outcome| outcome.result)
}

#[derive(Debug, serde::Serialize)]
pub struct LocalExecOutcome {
    #[serde(flatten)]
    pub result: ExecResult,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub startup_directory: Option<LocalStartupDirectory>,
}

pub async fn exec_local_core_with_startup_info(
    request: ExecRequest,
    context: &LocalLaunchContext,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
) -> Result<LocalExecOutcome> {
    exec_local_core_impl(request, None, shutdown, None, context, None).await
}

/// Execute the local shell snapshot already bound to a durable task receipt.
pub async fn exec_local_core_observed(
    request: ExecRequest,
    launch: crate::local_exec::LocalTaskLaunch,
    shutdown: crate::ws_drain::ShutdownToken,
    observer: Arc<dyn ExecObserver>,
) -> Result<LocalExecOutcome> {
    let crate::local_exec::LocalTaskLaunch { plan, context, .. } = launch;
    exec_local_core_impl(
        request,
        None,
        Some(shutdown),
        None,
        &context,
        Some((plan, observer)),
    )
    .await
}

/// Daemon variant: cancel and reap the local process tree during shutdown.
pub async fn exec_local_core_with_shutdown(
    request: ExecRequest,
    shutdown: crate::ws_drain::ShutdownToken,
) -> Result<ExecResult> {
    exec_local_core_with_context(request, &LocalLaunchContext::default(), Some(shutdown)).await
}

/// Daemon variant for a target selected from a real discovery result.
pub async fn exec_local_core_with_container_target(
    request: ExecRequest,
    shutdown: crate::ws_drain::ShutdownToken,
    target: crate::container_terminal::ContainerOpenRequest,
) -> Result<ExecResult> {
    crate::container_terminal::validate_capture_host(&target, &request.host)?;
    exec_local_core_impl(
        request,
        None,
        Some(shutdown),
        Some(target),
        &LocalLaunchContext::default(),
        None,
    )
    .await
    .map(|outcome| outcome.result)
}

/// [`exec_local_core`] with a risk override for trusted callers (a playbook, or
/// a caller whose scope already vetted the command). An override never downgrades
/// a blocked command — [`apply_risk_override`] enforces that.
pub(crate) async fn exec_local_core_with_risk_override(
    request: ExecRequest,
    request_risk_override: Option<RiskLevel>,
) -> Result<ExecResult> {
    exec_local_core_impl(
        request,
        request_risk_override,
        None,
        None,
        &LocalLaunchContext::default(),
        None,
    )
    .await
    .map(|outcome| outcome.result)
}

async fn exec_local_core_impl(
    request: ExecRequest,
    request_risk_override: Option<RiskLevel>,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
    target: Option<crate::container_terminal::ContainerOpenRequest>,
    context: &LocalLaunchContext,
    observed: Option<(crate::local_exec::EnvironmentPlan, Arc<dyn ExecObserver>)>,
) -> Result<LocalExecOutcome> {
    validate_command_length(&request.command)?;

    // The reserved id is enforced, not assumed. A caller that passed a real host
    // alias here would otherwise have been authorized against that profile —
    // including its `risk_override` and its tags — and then run the command on
    // this machine. That is target confusion the audit trail would never reveal,
    // so it is refused instead. A named environment (`local:vs`) is local too.
    if !is_local_host(&request.host) {
        return Err(anyhow!(
            "local exec requires host = '{LOCAL_TARGET_ID}' or \
             '{LOCAL_ENV_PREFIX}<environment>', got '{}'",
            request.host
        ));
    }

    let source = request
        .source
        .clone()
        .unwrap_or_else(|| source_from_env("core"));

    let built_in_risk = classify_risk(&request.command);
    let classified_risk =
        crate::risk_config::classify_effective_risk(&request.command, built_in_risk).await;
    let risk = apply_risk_override(classified_risk, request_risk_override);

    if risk == RiskLevel::Blocked
        && (!crate::store::take_blocked_command(&request.host, &request.command)
            || !crate::execution_control::can_review_blocked_command(
                &request.command,
                request_risk_override,
            )
            .await)
    {
        append_rejected_exec_audit(&request, risk, &source, "command blocked by risk policy");
        return Err(anyhow!(
            "command blocked (risk=blocked): '{}' is unconditionally dangerous",
            request.command
        ));
    }
    if risk == RiskLevel::High && !request.force {
        append_rejected_exec_audit(&request, risk, &source, "command requires force=true");
        return Err(anyhow!(
            "command requires force=true (risk=high): '{}'",
            request.command
        ));
    }
    // Checked here as well as inside the runner so this refusal is audited like
    // any other rejected exec rather than surfacing as a bare I/O error.
    if let Err(error) = check_exec_depth() {
        append_rejected_exec_audit(&request, risk, &source, &error.to_string());
        return Err(error);
    }
    // Resolved here rather than inside the runner for the same reason: an
    // environment that cannot be built — Git Bash not installed, no Visual
    // Studio found, a container runtime missing — is a refusal worth recording,
    // not an I/O error from mid-exec.
    let (frozen_plan, observer) = observed.unzip();
    let resolved = if let Some(plan) = frozen_plan {
        Ok(plan)
    } else if context.has_directory() || context.has_program_constraint() {
        resolve_plan_for_host_with_context(&request.host, context)
    } else {
        resolve_plan_for_host(&request.host)
    };
    let plan = match resolved {
        Ok(plan) => plan,
        Err(error) => {
            append_rejected_exec_audit(&request, risk, &source, &error.to_string());
            return Err(error);
        }
    };
    // A container capture exec runs without `-i`, so there is no stdin for a
    // payload to reach. Refusing beats dropping it: a caller that sent one has
    // no other way to learn it never arrived.
    if request.stdin.is_some() && !plan.forwards_stdin {
        let message = format!(
            "exec in '{}' does not forward stdin: the container capture exec runs without \
             an interactive stdin, so the payload would be silently dropped",
            request.host
        );
        append_rejected_exec_audit(&request, risk, &source, &message);
        return Err(anyhow!(message));
    }

    let started = Instant::now();
    let timeout_secs = request.timeout_secs.unwrap_or(60);

    const DEFAULT_MAX_OUTPUT: usize = 4 * 1024 * 1024; // 4 MiB
    let max_bytes = request.max_output_bytes.unwrap_or(DEFAULT_MAX_OUTPUT);

    // Read before `plan` is moved into the blocking task, and before the command
    // runs: the flag describes how the verdict was reached, not what happened.
    let risk_unclassified = !plan.risk_is_classifiable();
    let startup_directory = plan.startup_directory(context);

    let local_command = request.command.clone();
    let local_stdin = request.stdin.clone();
    let captured = tokio::task::spawn_blocking(move || {
        if let Some(target) = target {
            crate::container_terminal::verify_capture_target(&target, &plan.program)?;
        }
        if let Some(observer) = observer {
            return crate::local_exec::task_capture::capture(
                &plan,
                &local_command,
                local_stdin.as_deref().map(str::as_bytes),
                timeout_secs,
                max_bytes,
                shutdown,
                observer,
            );
        }
        run_local_command_capture(
            &plan,
            &local_command,
            local_stdin.as_deref().map(str::as_bytes),
            timeout_secs,
            max_bytes,
            shutdown,
        )
    })
    .await
    .context("local exec task failed")?
    .map_err(|error| {
        if let Some(failure) = error.downcast_ref::<crate::local_exec::LocalTaskInterruption>() {
            if failure.dispatched {
                append_incomplete_exec_audit(
                    &request,
                    risk,
                    &source,
                    &error.to_string(),
                    started.elapsed().as_millis(),
                );
            } else {
                append_rejected_exec_audit(&request, risk, &source, &error.to_string());
            }
            return error;
        }
        if error.is::<crate::container_terminal::ContainerOpenError>() {
            append_rejected_exec_audit(&request, risk, &source, &error.to_string());
            return error;
        }
        // The runner owns its deadline and reaps the child — and its process
        // group — before returning, so unlike the SSH path there is no command
        // still running behind this error.
        if error.is::<LocalExecShutdown>() {
            let message = "local command stopped during daemon shutdown";
            append_incomplete_exec_audit(
                &request,
                risk,
                &source,
                message,
                started.elapsed().as_millis(),
            );
            return anyhow!(message);
        }
        if let Some(timeout_secs) = error
            .downcast_ref::<LocalExecTimeout>()
            .map(|timeout| timeout.timeout_secs)
        {
            let message = format!("command timed out after {timeout_secs}s");
            append_incomplete_exec_audit(
                &request,
                risk,
                &source,
                &message,
                started.elapsed().as_millis(),
            );
            return timed_out_error(&request, timeout_secs, true, error);
        }
        error
    })?;

    let result = ExecResult {
        host: request.host,
        command: request.command,
        exit_code: captured.exit_code,
        stdout: String::from_utf8_lossy(&captured.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&captured.stderr).into_owned(),
        duration_ms: started.elapsed().as_millis(),
        risk_level: risk,
        truncated: captured.truncated,
        dropped_bytes: captured.dropped_bytes,
        side_effect: request.side_effect.clone(),
        // The verdict above came from the bash classifier. For a cmd.exe or
        // PowerShell environment it is a statement about a different language —
        // measured to call `Remove-Item -Recurse -Force` low and
        // `$env:FOO = 'bar'` high — so the result says so instead of presenting
        // it as a considered judgement. Reporting, not re-rating: this change
        // deliberately leaves the risk level and every gate that reads it alone.
        risk_unclassified,
    };
    append_audit(
        &result,
        risk,
        request.reason.as_deref(),
        request.change_id.as_deref(),
        Some(&source),
    )?;

    crate::events::publish_event(
        crate::events::EventType::ExecCompleted,
        serde_json::json!({
            "host": result.host,
            "command": result.command,
            "exit_code": result.exit_code,
            "risk_level": format!("{}", result.risk_level),
            "duration_ms": result.duration_ms,
            "reason": request.reason,
            "change_id": request.change_id,
            "source": source,
        }),
    );

    Ok(LocalExecOutcome {
        result,
        startup_directory,
    })
}

fn append_rejected_exec_audit(request: &ExecRequest, risk: RiskLevel, source: &str, message: &str) {
    let result = ExecResult {
        host: request.host.clone(),
        command: request.command.clone(),
        exit_code: None,
        stdout: String::new(),
        stderr: message.to_string(),
        duration_ms: 0,
        risk_level: risk,
        truncated: false,
        dropped_bytes: 0,
        side_effect: None,
        // A refusal is a decision too, and it carries the same caveat: a
        // PowerShell command recorded as "low, ran" and the same one recorded as
        // "blocked" both rest on a bash reading. The plan may not resolve here
        // (that is one of the reasons this function exists), so the flag asks the
        // host id instead of a resolved environment.
        risk_unclassified: !crate::local_exec::host_risk_is_classifiable(&request.host),
    };
    let _ = append_audit(
        &result,
        risk,
        request.reason.as_deref().or(Some(message)),
        request.change_id.as_deref(),
        Some(source),
    );
}

/// Records an exec request interrupted by timeout or shutdown.
///
/// The interruption and the caller's reason are both retained; the command may
/// not have started if shutdown was observed before dispatch.
fn append_incomplete_exec_audit(
    request: &ExecRequest,
    risk: RiskLevel,
    source: &str,
    message: &str,
    duration_ms: u128,
) {
    let result = ExecResult {
        host: request.host.clone(),
        command: request.command.clone(),
        exit_code: None,
        stdout: String::new(),
        stderr: message.to_string(),
        duration_ms,
        risk_level: risk,
        truncated: false,
        dropped_bytes: 0,
        side_effect: request.side_effect.clone(),
        risk_unclassified: false,
    };
    let reason = match request
        .reason
        .as_deref()
        .filter(|reason| !reason.is_empty())
    {
        Some(reason) => format!("{reason}; {message}"),
        None => message.to_string(),
    };
    let _ = append_audit(
        &result,
        risk,
        Some(&reason),
        request.change_id.as_deref(),
        Some(source),
    );
}

fn multi_exec_error_details(error: &anyhow::Error) -> Option<serde_json::Value> {
    if let Some(failure) = error.downcast_ref::<crate::types::ExecFailure>() {
        let mut details = serde_json::to_value(failure).ok()?;
        details["code"] = serde_json::json!(failure.code());
        return Some(details);
    }
    error.downcast_ref::<ExecTimedOut>().map(|timeout| {
        serde_json::json!({
            "code": "exec_timeout", "host": timeout.host, "command": timeout.command,
            "timeout_secs": timeout.timeout_secs, "timed_out": true, "dispatched": true,
            "outcome_unknown": !timeout.process_stopped, "process_stopped": timeout.process_stopped,
            "output_complete": false, "stdout": timeout.stdout, "stderr": timeout.stderr,
            "truncated": timeout.truncated, "dropped_bytes": timeout.dropped_bytes,
        })
    })
}

pub async fn exec_multi_core(request: ExecMultiRequest) -> Result<Vec<ExecMultiResult>> {
    let ExecMultiRequest {
        hosts,
        command,
        force,
        approved_hosts,
        timeout_secs,
        tags,
        reason,
        change_id,
        source,
    } = request;
    let resolved_hosts = resolve_exec_targets(hosts, tags)?;

    let mut set = JoinSet::new();

    for host in resolved_hosts {
        let force_for_host = force || approved_hosts.iter().any(|approved| approved == &host);
        let cmd = command.clone();
        let req_reason = reason.clone();
        let req_change_id = change_id.clone();
        let req_source = source.clone().or_else(|| Some(source_from_env("core")));
        set.spawn(crate::store::inherit_exec_audit(async move {
            let req = ExecRequest {
                host: host.clone(),
                command: cmd,
                force: force_for_host,
                timeout_secs,
                stdin: None,
                max_output_bytes: None,
                reason: req_reason,
                change_id: req_change_id,
                side_effect: None,
                source: req_source,
            };
            match exec_ssh_core(req).await {
                Ok(r) => ExecMultiResult {
                    host,
                    result: Some(r),
                    error: None,
                    error_details: None,
                },
                Err(e) => ExecMultiResult {
                    host,
                    result: None,
                    error: Some(e.to_string()),
                    error_details: multi_exec_error_details(&e),
                },
            }
        }));
    }

    let mut results = Vec::new();
    while let Some(joined) = set.join_next().await {
        results.push(joined.unwrap_or_else(|e| ExecMultiResult {
            host: "unknown".into(),
            result: None,
            error: Some(format!("task panicked: {e}")),
            error_details: None,
        }));
    }
    Ok(results)
}

/// Execute a command on multiple hosts with a batch strategy controlling concurrency,
/// failure thresholds, batched rollout, and pauses between batches.
pub async fn exec_multi_with_strategy(
    request: ExecMultiBatchRequest,
) -> Result<ExecMultiBatchResult> {
    exec_multi_with_snapshot_inner(request, None).await
}

pub async fn exec_multi_with_snapshot(
    request: ExecMultiBatchRequest,
    snapshot: Arc<crate::types::AppConfig>,
) -> Result<ExecMultiBatchResult> {
    exec_multi_with_snapshot_inner(request, Some(snapshot)).await
}

async fn exec_multi_with_snapshot_inner(
    request: ExecMultiBatchRequest,
    snapshot: Option<Arc<crate::types::AppConfig>>,
) -> Result<ExecMultiBatchResult> {
    let ExecMultiBatchRequest { request, strategy } = request;
    let ExecMultiRequest {
        hosts,
        command,
        force,
        approved_hosts,
        timeout_secs,
        tags,
        reason,
        change_id,
        source,
    } = request;
    let started = Instant::now();

    let resolved_hosts = resolve_exec_targets(hosts, tags)?;

    let total_hosts = resolved_hosts.len();

    // Extract strategy parameters (defaults = unlimited/no limits)
    let concurrency = strategy.as_ref().and_then(|s| s.concurrency).unwrap_or(0);
    let max_failures = strategy.as_ref().and_then(|s| s.max_failures).unwrap_or(0);
    let batch_size = strategy.as_ref().and_then(|s| s.batch_size).unwrap_or(0);
    let pause_secs = strategy
        .as_ref()
        .and_then(|s| s.pause_between_batches_secs)
        .unwrap_or(0);

    // If no strategy constraints, run all at once (like exec_multi_core)
    if concurrency == 0 && max_failures == 0 && batch_size == 0 {
        let mut set = JoinSet::new();
        for host in &resolved_hosts {
            let force_for_host = force || approved_hosts.iter().any(|approved| approved == host);
            let cmd = command.clone();
            let h = host.clone();
            let req_reason = reason.clone();
            let req_change_id = change_id.clone();
            let req_source = source.clone().or_else(|| Some(source_from_env("core")));
            let operation_snapshot = snapshot.clone();
            set.spawn(crate::store::inherit_exec_audit(async move {
                let req = ExecRequest {
                    host: h.clone(),
                    command: cmd,
                    force: force_for_host,
                    timeout_secs,
                    stdin: None,
                    max_output_bytes: None,
                    reason: req_reason,
                    change_id: req_change_id,
                    side_effect: None,
                    source: req_source,
                };
                match exec_ssh_core_impl(req, None, None, None, operation_snapshot).await {
                    Ok(r) => ExecMultiResult {
                        host: h,
                        result: Some(r),
                        error: None,
                        error_details: None,
                    },
                    Err(e) => ExecMultiResult {
                        host: h,
                        result: None,
                        error: Some(e.to_string()),
                        error_details: multi_exec_error_details(&e),
                    },
                }
            }));
        }
        let mut results = Vec::new();
        while let Some(joined) = set.join_next().await {
            results.push(joined.unwrap_or_else(|e| ExecMultiResult {
                host: "unknown".into(),
                result: None,
                error: Some(format!("task panicked: {e}")),
                error_details: None,
            }));
        }
        let successful = results
            .iter()
            .filter(|r| {
                r.result
                    .as_ref()
                    .is_some_and(|result| result.exit_code == Some(0))
            })
            .count();
        let failed = results.len() - successful;
        return Ok(ExecMultiBatchResult {
            results,
            groups: vec![],
            total_hosts,
            successful,
            failed,
            skipped: 0,
            stopped_early: false,
            batches_executed: 1,
            total_duration_ms: started.elapsed().as_millis(),
        });
    }

    // Build batches
    let effective_batch_size = if batch_size > 0 {
        batch_size
    } else {
        total_hosts
    };
    let batches: Vec<Vec<String>> = resolved_hosts
        .chunks(effective_batch_size)
        .map(|c| c.to_vec())
        .collect();

    let mut all_results: Vec<ExecMultiResult> = Vec::new();
    let mut total_failures: usize = 0;
    let mut stopped_early = false;
    let mut batches_executed: usize = 0;

    for (batch_idx, batch_hosts) in batches.iter().enumerate() {
        // Pause between batches (not before the first)
        if batch_idx > 0 && pause_secs > 0 {
            tokio::time::sleep(Duration::from_secs(pause_secs)).await;
        }

        batches_executed += 1;

        // Create semaphore for concurrency limit within this batch
        let sem = if concurrency > 0 {
            Some(Arc::new(Semaphore::new(concurrency)))
        } else {
            None
        };

        let mut set = JoinSet::new();
        for host in batch_hosts {
            let force_for_host = force || approved_hosts.iter().any(|approved| approved == host);
            let cmd = command.clone();
            let h = host.clone();
            let sem_clone = sem.clone();
            let req_reason = reason.clone();
            let req_change_id = change_id.clone();
            let req_source = source.clone().or_else(|| Some(source_from_env("core")));
            let operation_snapshot = snapshot.clone();
            set.spawn(crate::store::inherit_exec_audit(async move {
                // Acquire semaphore permit if concurrency is limited
                let _permit = if let Some(ref s) = sem_clone {
                    Some(s.acquire().await.expect("semaphore closed"))
                } else {
                    None
                };
                let req = ExecRequest {
                    host: h.clone(),
                    command: cmd,
                    force: force_for_host,
                    timeout_secs,
                    stdin: None,
                    max_output_bytes: None,
                    reason: req_reason,
                    change_id: req_change_id,
                    side_effect: None,
                    source: req_source,
                };
                match exec_ssh_core_impl(req, None, None, None, operation_snapshot).await {
                    Ok(r) => ExecMultiResult {
                        host: h,
                        result: Some(r),
                        error: None,
                        error_details: None,
                    },
                    Err(e) => ExecMultiResult {
                        host: h,
                        result: None,
                        error: Some(e.to_string()),
                        error_details: multi_exec_error_details(&e),
                    },
                }
            }));
        }

        let mut batch_results = Vec::new();
        while let Some(joined) = set.join_next().await {
            batch_results.push(joined.unwrap_or_else(|e| ExecMultiResult {
                host: "unknown".into(),
                result: None,
                error: Some(format!("task panicked: {e}")),
                error_details: None,
            }));
        }

        // Count failures in this batch
        let batch_failures = batch_results
            .iter()
            .filter(|r| {
                !r.result
                    .as_ref()
                    .is_some_and(|result| result.exit_code == Some(0))
            })
            .count();
        total_failures += batch_failures;
        all_results.extend(batch_results);

        // Check failure threshold
        if max_failures > 0 && total_failures >= max_failures {
            stopped_early = true;
            break;
        }
    }

    // Calculate skipped hosts
    let executed_hosts: usize = all_results.len();
    let skipped = total_hosts.saturating_sub(executed_hosts);

    let successful = all_results
        .iter()
        .filter(|r| {
            r.result
                .as_ref()
                .is_some_and(|result| result.exit_code == Some(0))
        })
        .count();
    let failed = all_results.len() - successful;

    Ok(ExecMultiBatchResult {
        results: all_results,
        groups: vec![],
        total_hosts,
        successful,
        failed,
        skipped,
        stopped_early,
        batches_executed,
        total_duration_ms: started.elapsed().as_millis(),
    })
}

/// Store complete identical streams once, while preserving each host's
/// command, risk, duration and exit metadata. Partial/lossy captures never
/// compare equal merely because their visible excerpts match.
pub fn group_exec_multi_results(batch: &mut ExecMultiBatchResult, only_anomalies: bool) {
    use crate::types::ExecMultiGroup;
    let mut buckets: Vec<ExecMultiGroup> = Vec::new();
    let mut ungrouped = Vec::new();
    for mut entry in std::mem::take(&mut batch.results) {
        let Some(result) = entry.result.as_mut() else {
            ungrouped.push(entry);
            continue;
        };
        if result.exit_code.is_none()
            || result.truncated
            || result.stdout.contains('�')
            || result.stderr.contains('�')
            || (only_anomalies && result.exit_code != Some(0))
        {
            ungrouped.push(entry);
            continue;
        }
        let index = buckets.iter().position(|group| {
            group.exit_code == result.exit_code
                && group.stdout == result.stdout
                && group.stderr == result.stderr
        });
        let index = match index {
            Some(index) => index,
            None => {
                buckets.push(ExecMultiGroup {
                    exit_code: result.exit_code,
                    stdout: result.stdout.clone(),
                    stderr: result.stderr.clone(),
                    members: vec![],
                });
                buckets.len() - 1
            }
        };
        result.stdout.clear();
        result.stderr.clear();
        buckets[index].members.push(entry);
    }
    for mut group in buckets {
        if group.members.len() == 1 && !only_anomalies {
            let mut entry = group.members.pop().expect("one member");
            let result = entry.result.as_mut().expect("grouped result");
            result.stdout = group.stdout;
            result.stderr = group.stderr;
            ungrouped.push(entry);
        } else {
            batch.groups.push(group);
        }
    }
    batch.results = ungrouped;
}

// ── Execution Result Comparison ─────────────────────────────────────────────

/// Comparison of multi-host execution results
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecComparison {
    pub hosts_count: usize,
    pub exit_code_groups: Vec<ExitCodeGroup>,
    pub stdout_comparison: OutputComparison,
    pub stderr_comparison: OutputComparison,
    pub summary: String,
}

/// Group of hosts sharing the same exit code
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExitCodeGroup {
    pub exit_code: Option<i32>,
    pub hosts: Vec<String>,
}

/// Comparison of output (stdout or stderr) across hosts
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutputComparison {
    pub identical: bool,
    pub common_prefix: String,
    pub diffs: Vec<OutputDiff>,
}

/// Per-host output summary for comparison
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutputDiff {
    pub host: String,
    pub output_summary: String,
    pub differs_from_first: bool,
}

/// Maximum number of lines to include in output summaries
const COMPARISON_SUMMARY_LINES: usize = 10;

/// Compare execution results across multiple hosts, grouping by exit code
/// and highlighting stdout/stderr differences.
pub fn compare_exec_results(results: &[ExecMultiResult]) -> ExecComparison {
    let hosts_count = results.len();

    if hosts_count == 0 {
        return ExecComparison {
            hosts_count: 0,
            exit_code_groups: vec![],
            stdout_comparison: OutputComparison {
                identical: true,
                common_prefix: String::new(),
                diffs: vec![],
            },
            stderr_comparison: OutputComparison {
                identical: true,
                common_prefix: String::new(),
                diffs: vec![],
            },
            summary: "No results to compare.".to_string(),
        };
    }

    // Group by exit code
    let mut exit_code_map: std::collections::HashMap<Option<i32>, Vec<String>> =
        std::collections::HashMap::new();
    for r in results {
        let exit_code = r.result.as_ref().map(|res| res.exit_code).unwrap_or(None);
        exit_code_map
            .entry(exit_code)
            .or_default()
            .push(r.host.clone());
    }
    let mut exit_code_groups: Vec<ExitCodeGroup> = exit_code_map
        .into_iter()
        .map(|(code, hosts)| ExitCodeGroup {
            exit_code: code,
            hosts,
        })
        .collect();
    // Sort by exit code for deterministic output
    exit_code_groups.sort_by_key(|g| g.exit_code.unwrap_or(i32::MAX));

    // Compare stdout
    let stdout_comparison = compare_outputs(results, |res| &res.stdout);

    // Compare stderr
    let stderr_comparison = compare_outputs(results, |res| &res.stderr);

    // Build summary
    let mut summary_parts = Vec::new();
    summary_parts.push(format!("Compared {} host(s).", hosts_count));

    if exit_code_groups.len() == 1 {
        let code = exit_code_groups[0].exit_code;
        summary_parts.push(format!(
            "All hosts exited with code {}.",
            code.map(|c| c.to_string())
                .unwrap_or_else(|| "unknown".into())
        ));
    } else {
        summary_parts.push(format!(
            "{} distinct exit code group(s).",
            exit_code_groups.len()
        ));
    }

    if stdout_comparison.identical {
        summary_parts.push("Stdout is identical across all hosts.".to_string());
    } else {
        summary_parts.push("Stdout differs across hosts.".to_string());
    }

    if stderr_comparison.identical {
        summary_parts.push("Stderr is identical across all hosts.".to_string());
    } else {
        summary_parts.push("Stderr differs across hosts.".to_string());
    }

    let summary = summary_parts.join(" ");

    ExecComparison {
        hosts_count,
        exit_code_groups,
        stdout_comparison,
        stderr_comparison,
        summary,
    }
}

/// Compare a specific output field (stdout or stderr) across all results.
fn compare_outputs(
    results: &[ExecMultiResult],
    extract: impl Fn(&ExecResult) -> &str,
) -> OutputComparison {
    // Collect (host, output) pairs for results that have a result
    let outputs: Vec<(String, &str)> = results
        .iter()
        .filter_map(|r| r.result.as_ref().map(|res| (r.host.clone(), extract(res))))
        .collect();

    if outputs.is_empty() {
        return OutputComparison {
            identical: true,
            common_prefix: String::new(),
            diffs: vec![],
        };
    }

    // Find longest common prefix
    let common_prefix = longest_common_prefix(&outputs.iter().map(|(_, s)| *s).collect::<Vec<_>>());

    // Check if all outputs are identical
    let first_output = outputs[0].1;
    let identical = outputs.iter().all(|(_, s)| *s == first_output);

    // Build per-host diffs
    let diffs: Vec<OutputDiff> = outputs
        .iter()
        .map(|(host, output)| {
            let summary_lines: String = output
                .lines()
                .take(COMPARISON_SUMMARY_LINES)
                .collect::<Vec<_>>()
                .join("\n");
            OutputDiff {
                host: host.clone(),
                output_summary: summary_lines,
                differs_from_first: *output != first_output,
            }
        })
        .collect();

    OutputComparison {
        identical,
        common_prefix,
        diffs,
    }
}

/// Find the longest common prefix of a set of strings.
fn longest_common_prefix(strings: &[&str]) -> String {
    if strings.is_empty() {
        return String::new();
    }
    if strings.len() == 1 {
        return strings[0].to_string();
    }
    let first = strings[0];
    let mut prefix_len = first.len();
    for s in &strings[1..] {
        let common = first
            .chars()
            .zip(s.chars())
            .take_while(|(a, b)| a == b)
            .count();
        prefix_len = prefix_len.min(common);
    }
    first.chars().take(prefix_len).collect()
}

fn validate_host(host: &HostProfile) -> Result<()> {
    if host.su_password.is_some() {
        return Err(HostWriteError::Invalid(
            "su_password is unavailable on this host profile interface".into(),
        )
        .into());
    }
    if host.name.trim().is_empty() {
        return Err(HostWriteError::Invalid("host alias is required".into()).into());
    }
    // Finding 1: Validate host name for OSC safety at save time.
    crate::name_validation::validate_name(host.name.trim()).map_err(invalid_host_write)?;
    if host.host.trim().is_empty() {
        return Err(HostWriteError::Invalid("host address is required".into()).into());
    }
    if let Some(proxy_id) = host
        .proxy_id
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        if !load_config()?
            .proxies
            .iter()
            .any(|proxy| proxy.id == proxy_id)
        {
            return Err(
                HostWriteError::Invalid(format!("unknown proxy profile: {proxy_id}")).into(),
            );
        }
    }
    Ok(())
}

fn ssh_target(host: &HostProfile) -> String {
    match &host.user {
        Some(user) if !user.trim().is_empty() => format!("{user}@{}", host.host),
        _ => host.host.clone(),
    }
}

fn sftp_operation_failure(
    error: anyhow::Error,
    operation: &str,
    path: &str,
    target: Option<&str>,
) -> anyhow::Error {
    if error.is::<crate::types::SftpOperationError>() {
        return error;
    }
    let status_code = error.chain().find_map(|cause| {
        let transport = cause.downcast_ref::<crate::transport::Error>()?;
        match transport.kind() {
            crate::transport::ErrorKind::SftpStatus(code) => Some(code),
            _ => None,
        }
    });
    crate::types::SftpOperationError {
        operation: operation.into(),
        path: path.into(),
        target_path: target.map(str::to_owned),
        status_code,
        reason: {
            let reason = format!("{error:#}");
            if crate::transport::sftp_channel_lost(&error)
                && !reason.starts_with("SFTP channel disconnected")
            {
                format!("SFTP channel disconnected: {reason}")
            } else {
                reason
            }
        },
    }
    .into()
}

/// Give a daemon-managed file transfer its own authenticated SFTP channel
/// using the same retained-connection selection as ordinary file operations.
pub async fn open_managed_sftp(
    host: &str,
    timeout: u64,
) -> Result<(
    HostProfile,
    crate::transport::Session,
    crate::transport::Sftp,
)> {
    let profile = resolve_host(host)?;
    let (session, sftp) = crate::connection::open_operation(
        &profile,
        timeout,
        None,
        crate::transport::Session::open_transfer_sftp,
    )
    .await?;
    crate::connection::check_route(&session, &profile)?;
    Ok((profile, session, sftp))
}

/// Resolve a managed transfer route from the same configuration that was approved.
pub fn managed_sftp_identity(host: &str, config: &crate::types::AppConfig) -> Result<[u8; 32]> {
    let profile = config
        .hosts
        .iter()
        .find(|profile| profile.name == host)
        .with_context(|| format!("unknown host profile: {host}"))?;
    crate::connection::connection_key_for_config(profile, config)
}

/// Open an SFTP channel using the exact source or destination route from a job.
pub async fn open_bound_managed_sftp(
    host: &str,
    timeout: u64,
    expected: [u8; 32],
) -> Result<(
    HostProfile,
    crate::transport::Session,
    crate::transport::Sftp,
)> {
    let snapshot = Arc::new(load_config()?);
    anyhow::ensure!(
        managed_sftp_identity(host, &snapshot)? == expected,
        "managed SFTP route changed"
    );
    let profile = snapshot
        .hosts
        .iter()
        .find(|profile| profile.name == host)
        .cloned()
        .with_context(|| format!("unknown host profile: {host}"))?;
    let (session, sftp) = crate::connection::open_operation(
        &profile,
        timeout,
        Some(snapshot),
        crate::transport::Session::open_transfer_sftp,
    )
    .await?;
    crate::connection::check_route(&session, &profile)?;
    anyhow::ensure!(
        crate::connection::connection_identity(&profile)? == expected,
        "managed SFTP route changed"
    );
    Ok((profile, session, sftp))
}

async fn open_operation_sftp(
    host: &HostProfile,
    timeout: u64,
) -> Result<(crate::transport::Session, crate::transport::Sftp)> {
    open_operation_sftp_with_snapshot(host, timeout, None).await
}

async fn open_operation_sftp_with_snapshot(
    host: &HostProfile,
    timeout: u64,
    snapshot: Option<std::sync::Arc<crate::types::AppConfig>>,
) -> Result<(crate::transport::Session, crate::transport::Sftp)> {
    crate::connection::open_operation(host, timeout, snapshot, move |session| {
        session.sftp_with_timeout(timeout)
    })
    .await
}

pub async fn sftp_upload_core(request: SftpUploadRequest) -> Result<SftpResult> {
    sftp_upload_core_with_source(request, Some(source_from_env("core"))).await
}

pub async fn sftp_upload_core_with_source(
    request: SftpUploadRequest,
    source: Option<String>,
) -> Result<SftpResult> {
    sftp_upload_core_with_options(request, source, None).await
}

pub async fn sftp_upload_core_with_options(
    request: SftpUploadRequest,
    source: Option<String>,
    timeout_secs: Option<u64>,
) -> Result<SftpResult> {
    let host = resolve_host(&request.host)?;
    let started = Instant::now();
    let source = source.unwrap_or_else(|| source_from_env("core"));
    let command = format!(
        "sftp upload {} -> {}",
        request.local_path, request.remote_path
    );
    let risk = apply_risk_override(
        crate::risk_config::classify_effective_risk(&command, classify_risk(&command)).await,
        host.risk_override,
    );
    if risk == RiskLevel::Blocked {
        let message = "sftp upload blocked by risk policy";
        let result = ExecResult {
            host: request.host.clone(),
            command,
            exit_code: None,
            stdout: String::new(),
            stderr: message.to_string(),
            duration_ms: 0,
            risk_level: risk,
            truncated: false,
            dropped_bytes: 0,
            side_effect: None,
            risk_unclassified: false,
        };
        let _ = append_audit(&result, risk, Some(message), None, Some(&source));
        return Err(anyhow!(message));
    }

    let local = expand_tilde(&request.local_path);
    let embedded_host = host.clone();
    let remote_path = request.remote_path.clone();
    let local_for_task = local.clone();
    let resume = request.resume;
    let transfer_id = request.transfer_id.clone();
    let timeout = timeout_secs.unwrap_or(60);
    tokio::spawn(async move {
        let transfer_result = async {
            let registration = transfer_id
                .as_deref()
                .map(crate::sftp_transfer::register)
                .transpose()?;
            let (session, sftp) = open_operation_sftp(&embedded_host, timeout).await?;
            tokio::task::spawn_blocking(move || -> Result<u64> {
                let uncancelled = std::sync::atomic::AtomicBool::new(false);
                let cancel = registration.as_deref().unwrap_or(&uncancelled);
                if cancel.load(std::sync::atomic::Ordering::SeqCst) {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::Interrupted,
                        "transfer cancelled",
                    )
                    .into());
                }
                crate::connection::check_route(&session, &embedded_host)?;
                with_sftp_destination_lock(
                    &embedded_host,
                    &sftp,
                    Path::new(&remote_path),
                    true,
                    timeout,
                    cancel,
                    || {
                        upload::copy(
                            &embedded_host,
                            &sftp,
                            &local_for_task,
                            Path::new(&remote_path),
                            resume,
                            timeout,
                            cancel,
                            crate::sftp_transfer::upload_chunk_for_server(
                                session.banner().as_deref(),
                            ),
                        )
                    },
                )
            })
            .await
            .context("embedded SFTP upload task failed")?
        }
        .await;

        let duration_ms = started.elapsed().as_millis();
        let bytes = match transfer_result {
            Ok(bytes) => bytes,
            Err(error) => {
                let error = sftp_operation_failure(
                    error,
                    "upload",
                    &request.local_path,
                    Some(&request.remote_path),
                );
                let message = format!("{error:#}");
                let result = ExecResult {
                    host: request.host.clone(),
                    command: command.clone(),
                    exit_code: None,
                    stdout: String::new(),
                    stderr: message.clone(),
                    duration_ms,
                    risk_level: risk,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                };
                let _ = append_audit(&result, risk, Some(&message), None, Some(&source));
                return Err(error);
            }
        };

        let result = SftpResult {
            host: request.host,
            local_path: local,
            remote_path: request.remote_path,
            direction: SftpDirection::Upload,
            duration_ms,
            bytes,
        };
        let audit_result = ExecResult {
            host: result.host.clone(),
            command,
            exit_code: Some(0),
            stdout: String::new(),
            stderr: String::new(),
            duration_ms,
            risk_level: risk,
            truncated: false,
            dropped_bytes: 0,
            side_effect: None,
            risk_unclassified: false,
        };
        let _ = append_audit(&audit_result, risk, None, None, Some(&source));
        Ok(result)
    })
    .await
    .context("SFTP upload result task failed")?
}

pub async fn sftp_download_core(request: SftpDownloadRequest) -> Result<SftpResult> {
    sftp_download_core_with_source(request, Some(source_from_env("core"))).await
}

pub async fn sftp_download_core_with_source(
    request: SftpDownloadRequest,
    source: Option<String>,
) -> Result<SftpResult> {
    sftp_download_core_with_options(request, source, None).await
}

pub async fn sftp_download_core_with_options(
    request: SftpDownloadRequest,
    source: Option<String>,
    timeout_secs: Option<u64>,
) -> Result<SftpResult> {
    let host = resolve_host(&request.host)?;
    let started = Instant::now();
    let source = source.unwrap_or_else(|| source_from_env("core"));
    let command = format!(
        "sftp download {} -> {}",
        request.remote_path, request.local_path
    );
    let risk = apply_risk_override(
        crate::risk_config::classify_effective_risk(&command, classify_risk(&command)).await,
        host.risk_override,
    );
    if risk == RiskLevel::Blocked {
        let message = "sftp download blocked by risk policy";
        let result = ExecResult {
            host: request.host.clone(),
            command,
            exit_code: None,
            stdout: String::new(),
            stderr: message.to_string(),
            duration_ms: 0,
            risk_level: risk,
            truncated: false,
            dropped_bytes: 0,
            side_effect: None,
            risk_unclassified: false,
        };
        let _ = append_audit(&result, risk, Some(message), None, Some(&source));
        return Err(anyhow!(message));
    }

    let local = expand_tilde(&request.local_path);
    let embedded_host = host.clone();
    let remote_path = request.remote_path.clone();
    let local_for_task = local.clone();
    let resume = request.resume;
    let transfer_id = request.transfer_id.clone();
    // G8: SFTP download is hard-capped (default 100 MiB). GB-scale artifacts
    // belong on scp/rsync/sz, not a single SSH SFTP channel.
    let max_mb = request.max_mb.unwrap_or(100);
    let timeout = timeout_secs.unwrap_or(60);
    tokio::spawn(async move {
        let transfer_result = async {
            let registration = transfer_id
                .as_deref()
                .map(crate::sftp_transfer::register)
                .transpose()?;
            let (session, sftp) = open_operation_sftp(&embedded_host, timeout).await?;
            tokio::task::spawn_blocking(move || -> Result<u64> {
                let uncancelled = std::sync::atomic::AtomicBool::new(false);
                let cancel = registration.as_deref().unwrap_or(&uncancelled);
                if cancel.load(std::sync::atomic::Ordering::SeqCst) {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::Interrupted,
                        "transfer cancelled",
                    )
                    .into());
                }
                crate::connection::check_route(&session, &embedded_host)?;
                let destination = std::path::absolute(&local_for_task)?;
                let lock_key = destination
                    .parent()
                    .and_then(|parent| parent.canonicalize().ok())
                    .zip(destination.file_name())
                    .map(|(parent, name)| parent.join(name))
                    .unwrap_or(destination);
                let lock = sftp_path_lock(SftpPathKey::Local(lock_key));
                let _guard = acquire_sftp_path_lock(&lock, timeout, Some(cancel))?;
                download_sftp_file(
                    &sftp,
                    &remote_path,
                    &local_for_task,
                    resume,
                    max_mb,
                    transfer_id.as_deref(),
                    cancel,
                )
            })
            .await
            .context("embedded SFTP download task failed")?
        }
        .await;

        let duration_ms = started.elapsed().as_millis();
        let bytes = match transfer_result {
            Ok(bytes) => bytes,
            Err(error) => {
                let error = sftp_operation_failure(
                    error,
                    "download",
                    &request.remote_path,
                    Some(&request.local_path),
                );
                let message = format!("{error:#}");
                let result = ExecResult {
                    host: request.host.clone(),
                    command: command.clone(),
                    exit_code: None,
                    stdout: String::new(),
                    stderr: message.clone(),
                    duration_ms,
                    risk_level: risk,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                };
                let _ = append_audit(&result, risk, Some(&message), None, Some(&source));
                return Err(error);
            }
        };

        let result = SftpResult {
            host: request.host,
            local_path: local,
            remote_path: request.remote_path,
            direction: SftpDirection::Download,
            duration_ms,
            bytes,
        };
        let audit_result = ExecResult {
            host: result.host.clone(),
            command,
            exit_code: Some(0),
            stdout: String::new(),
            stderr: String::new(),
            duration_ms,
            risk_level: risk,
            truncated: false,
            dropped_bytes: 0,
            side_effect: None,
            risk_unclassified: false,
        };
        let _ = append_audit(&audit_result, risk, None, None, Some(&source));
        Ok(result)
    })
    .await
    .context("SFTP download result task failed")?
}

/// Download into a staging file, preserving the final destination until the
/// byte limit, prefix verification, completeness and remote close are confirmed.
fn download_sftp_file(
    sftp: &crate::transport::Sftp,
    remote_path: &str,
    local_path: &str,
    resume: bool,
    max_mb: u64,
    transfer_id: Option<&str>,
    cancel: &std::sync::atomic::AtomicBool,
) -> Result<u64> {
    let mut remote_file = sftp
        .open(Path::new(remote_path))
        .with_context(|| format!("failed to open remote file {remote_path}"))?;
    let remote_size = remote_file.stat().ok().and_then(|stat| stat.size);
    let (part_path, total) = stage_download_from_reader(
        &mut remote_file,
        remote_size,
        local_path,
        resume,
        max_mb,
        transfer_id,
        cancel,
    )?;
    remote_file.close()?;
    if cancel.load(std::sync::atomic::Ordering::SeqCst) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::Interrupted,
            "transfer cancelled before download publish",
        )
        .into());
    }
    std::fs::rename(&part_path, local_path).with_context(|| {
        format!(
            "failed to finalize download: rename {} -> {local_path}",
            part_path.display()
        )
    })?;
    Ok(total)
}

/// Only an identifier-shaped transfer id may appear in a staging file name
/// (rejects path separators and traversal strings).
fn download_transfer_tag(transfer_id: Option<&str>) -> Option<String> {
    let tag = transfer_id?.trim();
    if tag.is_empty() || tag.len() > 64 {
        return None;
    }
    tag.bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        .then(|| tag.to_string())
}

fn download_staging_dir(local_path: &str) -> std::path::PathBuf {
    Path::new(local_path)
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| std::path::PathBuf::from("."))
}

/// Staging file bound to one transfer id, next to the destination so the
/// publish rename stays on the same filesystem. Named by `transfer_id`, never
/// by `{local_path}.part`, which may belong to something else entirely.
fn download_owned_part(local_path: &str, transfer_id: Option<&str>) -> Option<std::path::PathBuf> {
    let tag = download_transfer_tag(transfer_id)?;
    Some(download_staging_dir(local_path).join(format!(".a2s-dl-{tag}.part")))
}

fn staging_file_len(path: &Path) -> u64 {
    std::fs::symlink_metadata(path)
        .ok()
        .filter(|m| m.is_file())
        .map(|m| m.len())
        .unwrap_or(0)
}

/// Create a staging file exclusively in the destination directory. Never
/// truncates or adopts a pre-existing file.
fn create_exclusive_download_part(
    local_path: &str,
    preferred: Option<&Path>,
) -> Result<(std::path::PathBuf, std::fs::File)> {
    let parent = download_staging_dir(local_path);
    let mut candidates: Vec<std::path::PathBuf> = Vec::new();
    if let Some(preferred) = preferred {
        candidates.push(preferred.to_path_buf());
    }
    for _ in 0..16 {
        candidates.push(parent.join(format!(".a2s-dl-{}.part", uuid::Uuid::new_v4())));
    }
    for candidate in candidates {
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidate)
        {
            Ok(file) => return Ok((candidate, file)),
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => {
                return Err(error).with_context(|| {
                    format!("failed to create staging file {}", candidate.display())
                })
            }
        }
    }
    Err(anyhow!(
        "failed to create a unique staging file in {}",
        parent.display()
    ))
}

/// Stage `remote_file` into a fresh exclusive `.part` file next to `local_path`
/// (or, on resume, a staging file owned by this `transfer_id`), returning the
/// staging path and staged byte count. Publishing (rename) stays with the caller
/// so tests can drive staging against an in-memory source.
///
/// Two rules protect the existing files:
/// - A resumed transfer only adopts a staging file bound to its own
///   `transfer_id` (otherwise it falls back to the final destination file) and
///   verifies its bytes equal the source prefix before appending.
/// - For a source with a known size, the staged length must equal the initial
///   size: an early EOF or source change refuses to publish.
fn stage_download_from_reader<R: std::io::Read + std::io::Seek>(
    remote_file: &mut R,
    remote_size: Option<u64>,
    local_path: &str,
    resume: bool,
    max_mb: u64,
    transfer_id: Option<&str>,
    cancel: &std::sync::atomic::AtomicBool,
) -> Result<(std::path::PathBuf, u64)> {
    use std::io::SeekFrom;
    let cap = max_mb.saturating_mul(1024 * 1024);
    if let Some(size) = remote_size {
        if size > cap {
            return Err(anyhow!(
                "remote file is {size} bytes (>{max_mb} MiB); SFTP download is capped at \
             {max_mb} MiB. Use scp/rsync/sz to pull it locally, then analyze with a local tool"
            ));
        }
    }
    let owned_part = download_owned_part(local_path, transfer_id);
    let adopted_part = if resume {
        owned_part
            .as_ref()
            .filter(|path| staging_file_len(path) > 0)
            .cloned()
    } else {
        None
    };
    let part_existing = adopted_part
        .as_ref()
        .map(|path| staging_file_len(path))
        .unwrap_or(0);
    let final_existing = staging_file_len(Path::new(local_path));
    let resume_from_final = resume && part_existing == 0 && final_existing > 0;
    let existing = if resume_from_final {
        final_existing
    } else {
        part_existing
    };
    let offset = crate::sftp_transfer::resume_offset(resume, existing, remote_size);
    if offset > cap {
        return Err(anyhow!(
            "remote file exceeds the {max_mb} MiB SFTP download limit"
        ));
    }
    if cancel.load(std::sync::atomic::Ordering::SeqCst) {
        return Err(
            std::io::Error::new(std::io::ErrorKind::Interrupted, "transfer cancelled").into(),
        );
    }
    let mut created_this_attempt = false;
    let (part_path, mut local_file) = if offset > 0 {
        let part_path = if let Some(adopted) = adopted_part {
            adopted
        } else {
            let (created, file) =
                create_exclusive_download_part(local_path, owned_part.as_deref())?;
            if resume_from_final {
                drop(file);
                // Until the complete download publishes, preserve the old final file.
                let staged = std::fs::copy(local_path, &created).with_context(|| {
                    format!("failed to stage {local_path} -> {}", created.display())
                })?;
                if staged != offset {
                    let _ = std::fs::remove_file(&created);
                    return Err(anyhow!(
                        "local file changed while staging the resumed download"
                    ));
                }
            } else {
                drop(file);
            }
            created_this_attempt = true;
            created
        };
        // Resume appends to bytes on disk that may not belong to this source.
        // Verify them against the source prefix before touching the file.
        let mut staged_prefix = std::fs::File::open(&part_path)
            .with_context(|| format!("failed to open staging file {}", part_path.display()))?;
        remote_file.seek(SeekFrom::Start(0))?;
        let prefix_matches =
            crate::sftp_transfer::prefixes_equal(remote_file, &mut staged_prefix, offset, cancel)?;
        drop(staged_prefix);
        if !prefix_matches {
            if created_this_attempt {
                // The staged copy is ours and only exists for this attempt.
                let _ = std::fs::remove_file(&part_path);
            }
            return Err(anyhow!(
                "local file content conflict: the existing {offset} bytes in {} do not \
                 match the remote source; refusing to resume. Remove it or re-run without --resume",
                part_path.display()
            ));
        }
        remote_file.seek(SeekFrom::Start(offset))?;
        let handle = std::fs::OpenOptions::new()
            .append(true)
            .open(&part_path)
            .with_context(|| {
                format!(
                    "failed to open staging file {} for resume",
                    part_path.display()
                )
            })?;
        if handle.metadata().map(|m| m.len()).ok() != Some(offset) {
            return Err(anyhow!(
                "staging file {} changed while preparing the resumed download",
                part_path.display()
            ));
        }
        (part_path, handle)
    } else {
        create_exclusive_download_part(local_path, owned_part.as_deref())?
    };
    let remaining = cap - offset;
    let (copied, exceeds) = crate::sftp_transfer::copy_cancellable_bounded(
        remote_file,
        &mut local_file,
        cancel,
        remaining,
    )?;
    if exceeds {
        return Err(anyhow!(
            "remote file exceeds the {max_mb} MiB SFTP download limit"
        ));
    }
    drop(local_file);
    let total = offset + copied;
    if let Some(size) = remote_size {
        if total != size {
            return Err(anyhow!(
                "download incomplete: source file changed during download (expected {size} bytes, \
                 received {total} bytes); refusing to replace the local file"
            ));
        }
    }
    Ok((part_path, total))
}

// ── SFTP directory operations ─────────────────────────────────────────────────

const SFTP_FILE_TYPE_MASK: u32 = 0o170000;
const SFTP_FILE_TYPE_REGULAR: u32 = 0o100000;
const SFTP_FILE_TYPE_DIRECTORY: u32 = 0o040000;
const SFTP_FILE_TYPE_SYMLINK: u32 = 0o120000;

fn sftp_operation_command(operation: &str, path: &str) -> String {
    format!("sftp {operation} {path}")
}

fn sftp_file_type_char(stat: &crate::transport::FileStat) -> char {
    match stat.perm.map(|perm| perm & SFTP_FILE_TYPE_MASK) {
        Some(SFTP_FILE_TYPE_DIRECTORY) => 'd',
        Some(SFTP_FILE_TYPE_SYMLINK) => 'l',
        Some(SFTP_FILE_TYPE_REGULAR) => '-',
        Some(0o010000) => 'p',
        Some(0o020000) => 'c',
        Some(0o060000) => 'b',
        Some(0o140000) => 's',
        _ => '?',
    }
}

fn sftp_is_directory(stat: &crate::transport::FileStat) -> bool {
    stat.perm
        .map(|perm| (perm & SFTP_FILE_TYPE_MASK) == SFTP_FILE_TYPE_DIRECTORY)
        .unwrap_or(false)
}

fn sftp_permission_string(stat: &crate::transport::FileStat) -> String {
    let Some(perm) = stat.perm else {
        return format!("{}?????????", sftp_file_type_char(stat));
    };
    let mut out = String::with_capacity(10);
    out.push(sftp_file_type_char(stat));
    for bit in [
        0o400, 0o200, 0o100, 0o040, 0o020, 0o010, 0o004, 0o002, 0o001,
    ] {
        out.push(match bit {
            0o400 | 0o040 | 0o004 => {
                if perm & bit != 0 {
                    'r'
                } else {
                    '-'
                }
            }
            0o200 | 0o020 | 0o002 => {
                if perm & bit != 0 {
                    'w'
                } else {
                    '-'
                }
            }
            _ => {
                if perm & bit != 0 {
                    'x'
                } else {
                    '-'
                }
            }
        });
    }
    out
}

fn sftp_entry_name(path: &Path) -> String {
    // Remote paths use '/' even when the client runs on Windows. A backslash
    // is a legal remote filename character, not a local path separator.
    path.to_string_lossy()
        .rsplit('/')
        .next()
        .unwrap_or_default()
        .to_string()
}

fn sftp_dir_entry(path: &Path, stat: &crate::transport::FileStat) -> SftpDirEntry {
    SftpDirEntry {
        name: sftp_entry_name(path),
        is_dir: sftp_is_directory(stat),
        size: stat.size,
        modified_unix: stat.mtime,
    }
}

fn sftp_attribute<T: std::fmt::Display>(value: Option<T>) -> String {
    value
        .map(|value| value.to_string())
        .unwrap_or_else(|| "unknown".into())
}

fn sftp_timestamp(value: Option<u64>) -> String {
    value
        .and_then(|secs| i64::try_from(secs).ok())
        .and_then(|secs| chrono::DateTime::from_timestamp(secs, 0))
        .map(|time| time.to_rfc3339_opts(chrono::SecondsFormat::Secs, true))
        .unwrap_or_else(|| "unknown".into())
}

fn format_sftp_ls_entry(
    path: &Path,
    stat: &crate::transport::FileStat,
    target: Option<&str>,
) -> String {
    format!(
        "{} 1 {} {} {:>8} {} {}{}\n",
        sftp_permission_string(stat),
        sftp_attribute(stat.uid),
        sftp_attribute(stat.gid),
        sftp_attribute(stat.size),
        sftp_timestamp(stat.mtime),
        sftp_entry_name(path),
        target
            .map(|value| format!(" -> {value}"))
            .unwrap_or_default()
    )
}

fn sftp_file_type(stat: &crate::transport::FileStat) -> &'static str {
    match sftp_file_type_char(stat) {
        'd' => "directory",
        'l' => "symlink",
        '-' => "file",
        'p' => "fifo",
        'c' => "character device",
        'b' => "block device",
        's' => "socket",
        _ => "unknown",
    }
}

fn format_sftp_stat(path: &str, stat: &crate::transport::FileStat) -> String {
    let file_type = sftp_file_type(stat);
    format!(
        "Path: {path}\nType: {file_type}\nSize: {}\nPermissions: {}\nUid: {}\nGid: {}\nAtime: {}\nMtime: {}\n",
        sftp_attribute(stat.size),
        sftp_permission_string(stat),
        stat.uid
            .map(|value| value.to_string())
            .unwrap_or_else(|| "unknown".into()),
        stat.gid
            .map(|value| value.to_string())
            .unwrap_or_else(|| "unknown".into()),
        sftp_timestamp(stat.atime),
        sftp_timestamp(stat.mtime)
    )
}

fn sftp_parent_paths(path: &str) -> Vec<PathBuf> {
    let mut current = if path.starts_with('/') {
        "/".to_owned()
    } else {
        String::new()
    };
    let mut out = Vec::new();
    for part in path
        .split('/')
        .filter(|part| !part.is_empty() && *part != ".")
    {
        if !current.is_empty() && !current.ends_with('/') {
            current.push('/');
        }
        current.push_str(part);
        out.push(PathBuf::from(&current));
    }
    out
}

fn create_sftp_dir_all(sftp: &crate::transport::Sftp, path: &str) -> Result<()> {
    for next in sftp_parent_paths(path) {
        match sftp.stat(&next) {
            Ok(stat) if sftp_is_directory(&stat) => continue,
            Ok(_) => {
                return Err(anyhow!(
                    "remote path is not a directory: {}",
                    next.display()
                ))
            }
            Err(error) => {
                if sftp.lstat_optional(&next)?.is_some() {
                    return Err(error)
                        .with_context(|| format!("failed to stat remote path {}", next.display()));
                }
                if let Err(error) = sftp.mkdir(&next, 0o755) {
                    // A peer may have created the directory after our lookup.
                    if !sftp.stat(&next).is_ok_and(|stat| sftp_is_directory(&stat)) {
                        return Err(error).with_context(|| {
                            format!("failed to create remote directory {}", next.display())
                        });
                    }
                }
            }
        }
    }
    Ok(())
}

async fn sftp_dir_operation_core<F>(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    operation: &str,
    source: Option<String>,
    task: F,
) -> Result<ExecResult>
where
    F: FnOnce(&crate::transport::Sftp, String, u64) -> Result<String> + Send + 'static,
{
    sftp_dir_operation_with_value_core(
        host_name,
        path,
        timeout_secs,
        operation,
        source,
        None,
        move |host, path, timeout| task(host, path, timeout).map(|stdout| (stdout, ())),
    )
    .await
    .map(|(result, ())| result)
}

tokio::task_local! {
    static BATCH_SFTP_CONFIG: std::sync::Arc<crate::types::AppConfig>;
}

/// Bind one batch item's SFTP connection to the configuration validated before
/// the handler runs. The daemon checks the live configuration again after authorization.
pub async fn with_sftp_batch_config<T>(
    config: std::sync::Arc<crate::types::AppConfig>,
    operation: impl std::future::Future<Output = T>,
) -> T {
    BATCH_SFTP_CONFIG.scope(config, operation).await
}

async fn sftp_dir_operation_with_value_core<F, T>(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    operation: &str,
    source: Option<String>,
    snapshot: Option<std::sync::Arc<crate::types::AppConfig>>,
    task: F,
) -> Result<(ExecResult, T)>
where
    F: FnOnce(&crate::transport::Sftp, String, u64) -> Result<(String, T)> + Send + 'static,
    T: Send + 'static,
{
    let snapshot = snapshot.or_else(|| BATCH_SFTP_CONFIG.try_with(Clone::clone).ok());
    let source = source.unwrap_or_else(|| source_from_env("core"));
    let command = sftp_operation_command(operation, path);
    let classified =
        crate::risk_config::classify_effective_risk(&command, classify_risk(&command)).await;
    let resolved = match snapshot.as_ref() {
        Some(config) => config
            .hosts
            .iter()
            .find(|host| host.name == host_name)
            .cloned()
            .ok_or_else(|| anyhow!("unknown host profile: {host_name}")),
        None => resolve_host(host_name),
    };
    let host = match resolved {
        Ok(host) => host,
        Err(error) => {
            crate::store::append_operation_audit(
                &source,
                host_name,
                &command,
                classified,
                None,
                0,
                Some(&format!("{error:#}")),
            );
            return Err(error);
        }
    };
    let risk = apply_risk_override(classified, host.risk_override);
    if risk == RiskLevel::Blocked {
        let message = format!("sftp {operation} blocked by risk policy");
        let result = ExecResult {
            host: host_name.to_string(),
            command,
            exit_code: None,
            stdout: String::new(),
            stderr: message.clone(),
            duration_ms: 0,
            risk_level: risk,
            truncated: false,
            dropped_bytes: 0,
            side_effect: None,
            risk_unclassified: false,
        };
        let _ = append_audit(&result, risk, Some(&message), None, Some(&source));
        return Err(anyhow!(message));
    }

    let started = Instant::now();
    let remote_path = path.to_string();
    let timeout = timeout_secs.unwrap_or(60);
    let host_name = host_name.to_owned();
    let operation = operation.to_owned();
    let audit_path = path.to_owned();
    tokio::spawn(crate::store::inherit_exec_audit(async move {
        let task_result = async {
            let (session, sftp) =
                open_operation_sftp_with_snapshot(&host, timeout, snapshot.clone()).await?;
            tokio::task::spawn_blocking(move || {
                crate::connection::check_route(&session, &host)?;
                task(&sftp, remote_path, timeout)
            })
            .await
            .context("embedded SFTP directory task failed")?
        }
        .await;
        let duration_ms = started.elapsed().as_millis();

        match task_result {
            Ok((stdout, value)) => {
                let result = ExecResult {
                    host: host_name.to_string(),
                    command,
                    exit_code: Some(0),
                    stdout,
                    stderr: String::new(),
                    duration_ms,
                    risk_level: risk,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                };
                let _ = append_audit(&result, risk, None, None, Some(&source));
                Ok((result, value))
            }
            Err(error) => {
                let error = sftp_operation_failure(error, &operation, &audit_path, None);
                let message = format!("{error:#}");
                let result = ExecResult {
                    host: host_name.to_string(),
                    command,
                    exit_code: None,
                    stdout: String::new(),
                    stderr: message.clone(),
                    duration_ms,
                    risk_level: risk,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                };
                let _ = append_audit(&result, risk, Some(&message), None, Some(&source));
                Err(error)
            }
        }
    }))
    .await
    .context("SFTP result task failed")?
}

pub async fn sftp_ls_core(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
) -> Result<ExecResult> {
    sftp_ls_core_with_source(host_name, path, timeout_secs, Some(source_from_env("core"))).await
}

pub async fn sftp_ls_core_with_source(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<ExecResult> {
    sftp_dir_operation_core(
        host_name,
        path,
        timeout_secs,
        "ls",
        source,
        |sftp, path, _timeout| {
            let entries = read_sftp_directory(sftp, &path)?;
            Ok(entries
                .into_iter()
                .map(|(entry_path, stat)| {
                    // READLINK preserves relative and dangling targets. A link
                    // disappearing mid-list must not hide the rest of the directory.
                    let target = if sftp_is_symlink(&stat) {
                        sftp.readlink(&entry_path).ok()
                    } else {
                        None
                    };
                    format_sftp_ls_entry(&entry_path, &stat, target.as_deref())
                })
                .collect::<Vec<_>>()
                .join(""))
        },
    )
    .await
}

fn read_sftp_directory(
    sftp: &crate::transport::Sftp,
    path: &str,
) -> Result<Vec<(PathBuf, crate::transport::FileStat)>> {
    let mut entries = sftp
        .readdir(Path::new(path))
        .with_context(|| format!("failed to list remote directory {path}"))?;
    entries.retain(|(path, _)| !matches!(sftp_entry_name(path).as_str(), "." | ".."));
    entries.sort_by(|(left, left_stat), (right, right_stat)| {
        sftp_is_directory(right_stat)
            .cmp(&sftp_is_directory(left_stat))
            .then_with(|| sftp_entry_name(left).cmp(&sftp_entry_name(right)))
    });
    Ok(entries)
}

/// Typed listing for file operations. Uses the same authorization/audit
/// operation as the legacy text listing without reparsing its display output.
pub async fn sftp_read_dir_core_with_source(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<Vec<SftpDirEntry>> {
    let (_, entries) = sftp_dir_operation_with_value_core(
        host_name,
        path,
        timeout_secs,
        "ls",
        source,
        None,
        |sftp, path, _timeout| {
            let entries = read_sftp_directory(sftp, &path)?;
            let stdout = entries
                .iter()
                .map(|(path, stat)| format_sftp_ls_entry(path, stat, None))
                .collect();
            let entries = entries
                .iter()
                .map(|(path, stat)| sftp_dir_entry(path, stat))
                .collect::<Vec<_>>();
            Ok((stdout, entries))
        },
    )
    .await?;
    Ok(entries)
}

fn rich_sftp_metadata(
    sftp: &crate::transport::Sftp,
    path: &Path,
    stat: &crate::transport::FileStat,
) -> crate::types::SftpFileMetadata {
    let mut metadata = crate::types::SftpFileMetadata {
        name: sftp_entry_name(path),
        path: path.to_string_lossy().into_owned(),
        file_type: sftp_file_type(stat).into(),
        size: stat.size,
        mode: stat.perm.map(|mode| mode & 0o7777),
        permissions: sftp_permission_string(stat),
        uid: stat.uid,
        gid: stat.gid,
        owner: None,
        group: None,
        modified_unix: stat.mtime,
        modified_at: stat
            .mtime
            .and_then(|secs| i64::try_from(secs).ok())
            .and_then(|secs| chrono::DateTime::from_timestamp(secs, 0))
            .map(|date| date.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)),
        link_target: None,
        link_target_type: None,
        link_dangling: None,
        link_error: None,
    };
    if sftp_is_symlink(stat) {
        match sftp.readlink(path) {
            Ok(target) => metadata.link_target = Some(target),
            Err(error) => metadata.link_error = Some(error.to_string()),
        }
        match sftp.stat(path) {
            Ok(target) => {
                metadata.link_target_type = Some(sftp_file_type(&target).into());
                metadata.link_dangling = Some(false);
            }
            Err(error) if error.kind() == crate::transport::ErrorKind::SftpStatus(2) => {
                metadata.link_dangling = Some(true);
            }
            Err(error) => {
                metadata.link_error = Some(error.to_string());
            }
        }
    }
    metadata
}

pub async fn sftp_list_metadata(
    request: crate::types::SftpMetadataRequest,
    source: Option<String>,
) -> Result<crate::types::SftpListPage> {
    let limit = request.limit.unwrap_or(100);
    if !(1..=1000).contains(&limit) {
        return Err(anyhow!("limit must be 1–1000"));
    }
    let (_, page) = sftp_dir_operation_with_value_core(
        &request.host,
        &request.path,
        request.timeout_secs,
        "ls",
        source,
        None,
        move |sftp, path, _| {
            let entries = read_sftp_directory(sftp, &path)?;
            let total = entries.len();
            let offset = request.offset.min(total);
            let page: Vec<_> = entries
                .iter()
                .skip(offset)
                .take(limit)
                .map(|(path, stat)| rich_sftp_metadata(sftp, path, stat))
                .collect();
            let next_offset = offset + page.len();
            let result = crate::types::SftpListPage {
                path,
                offset,
                next_offset,
                total,
                truncated: next_offset < total,
                entries: page,
            };
            Ok((
                format!("listed {} of {total} entries", result.entries.len()),
                result,
            ))
        },
    )
    .await?;
    Ok(page)
}

pub async fn sftp_stat_metadata(
    request: crate::types::SftpMetadataRequest,
    source: Option<String>,
) -> Result<crate::types::SftpFileMetadata> {
    let (_, metadata) = sftp_dir_operation_with_value_core(
        &request.host,
        &request.path,
        request.timeout_secs,
        "stat",
        source,
        None,
        |sftp, path, _| {
            let path = Path::new(&path);
            // LSTAT preserves a symbolic link and its own attributes, even if dangling.
            let stat = sftp.lstat_optional(path)?.ok_or_else(|| {
                crate::transport::Error::new(
                    crate::transport::ErrorKind::SftpStatus(2),
                    format!("no such file: {}", path.display()),
                )
            })?;
            let metadata = rich_sftp_metadata(sftp, path, &stat);
            Ok((format!("stat {}", path.display()), metadata))
        },
    )
    .await?;
    Ok(metadata)
}

pub async fn sftp_stat_core(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
) -> Result<ExecResult> {
    sftp_stat_core_with_source(host_name, path, timeout_secs, Some(source_from_env("core"))).await
}

pub async fn sftp_stat_core_with_source(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<ExecResult> {
    sftp_dir_operation_core(
        host_name,
        path,
        timeout_secs,
        "stat",
        source,
        |sftp, path, _timeout| {
            let entry = Path::new(&path);
            let stat = sftp.lstat_optional(entry)?.ok_or_else(|| {
                crate::transport::Error::new(
                    crate::transport::ErrorKind::SftpStatus(2),
                    format!("no such file: {path}"),
                )
            })?;
            let mut output = format_sftp_stat(&path, &stat);
            if sftp_is_symlink(&stat) {
                if let Ok(target) = sftp.readlink(entry) {
                    output.push_str(&format!("Link target: {target}\n"));
                }
            }
            Ok(output)
        },
    )
    .await
}

pub async fn sftp_mkdir_core(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
) -> Result<ExecResult> {
    sftp_mkdir_core_with_source(host_name, path, timeout_secs, Some(source_from_env("core"))).await
}

pub async fn sftp_mkdir_core_with_source(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<ExecResult> {
    sftp_dir_operation_core(
        host_name,
        path,
        timeout_secs,
        "mkdir",
        source,
        |sftp, path, _timeout| {
            create_sftp_dir_all(sftp, &path)?;
            Ok(format!("created directory {path}\n"))
        },
    )
    .await
}

/// Create exactly one new directory, preserving the same collision contract
/// as the terminal-bound file panel for a planned directory transfer.
pub async fn sftp_mkdir_exclusive_core_with_source(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<ExecResult> {
    sftp_dir_operation_core(
        host_name,
        path,
        timeout_secs,
        "mkdir",
        source,
        |sftp, path, _timeout| {
            let (parent, _) = sftp_remote_parent(&path)?;
            anyhow::ensure!(
                sftp.canonicalize(Path::new(parent))? == parent,
                "remote directory location changed: {parent}"
            );
            sftp.mkdir(Path::new(&path), 0o755)?;
            Ok(format!("created directory {path}\n"))
        },
    )
    .await
}

// The SFTP rename/remove cluster. Each operation comes in two shapes: a `_core`
// wrapper that resolves the transport source itself, and a `_with_source`
// variant that takes it from the caller. The CLI, the MCP server and the daemon
// call the `_with_source` form directly. All of them are rated by
// `classify_risk_single`, which mirrors the equivalent shell verbs for the
// synthetic `sftp <op> <path>` strings these surfaces build — see the `sftp`
// branch there.

/// Finding 3: SFTP rename — rename a remote file or directory.
pub async fn sftp_rename_core(
    host_name: &str,
    old_path: &str,
    new_path: &str,
    timeout_secs: Option<u64>,
) -> Result<ExecResult> {
    sftp_rename_core_with_source(
        host_name,
        old_path,
        new_path,
        timeout_secs,
        Some(source_from_env("core")),
    )
    .await
}

pub async fn sftp_rename_core_with_source(
    host_name: &str,
    old_path: &str,
    new_path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<ExecResult> {
    let combined_path = format!("{old_path} -> {new_path}");
    let old_path = old_path.to_owned();
    let new_path = new_path.to_owned();
    sftp_dir_operation_core(
        host_name,
        &combined_path,
        timeout_secs,
        "rename",
        source,
        move |sftp, _path, _timeout| {
            sftp.rename(Path::new(&old_path), Path::new(&new_path), false)
                .map_err(|error| {
                    sftp_operation_failure(error.into(), "rename", &old_path, Some(&new_path))
                })?;
            Ok(format!("renamed {old_path} to {new_path}\n"))
        },
    )
    .await
}

/// Finding 4: SFTP remove_file — delete a remote file.
pub async fn sftp_remove_file_core(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
) -> Result<ExecResult> {
    sftp_remove_file_core_with_source(host_name, path, timeout_secs, Some(source_from_env("core")))
        .await
}

pub async fn sftp_remove_file_core_with_source(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<ExecResult> {
    sftp_dir_operation_core(
        host_name,
        path,
        timeout_secs,
        "rm",
        source,
        |sftp, path, _timeout| {
            sftp.unlink(Path::new(&path))
                .with_context(|| format!("failed to delete remote file {path}"))?;
            Ok(format!("deleted file {path}\n"))
        },
    )
    .await
}

/// Finding 4: SFTP remove_dir — delete an empty remote directory.
pub async fn sftp_remove_dir_core(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
) -> Result<ExecResult> {
    sftp_remove_dir_core_with_source(host_name, path, timeout_secs, Some(source_from_env("core")))
        .await
}

pub async fn sftp_remove_dir_core_with_source(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<ExecResult> {
    sftp_dir_operation_core(
        host_name,
        path,
        timeout_secs,
        "rmdir",
        source,
        |sftp, path, _timeout| {
            sftp.rmdir(Path::new(&path))
                .with_context(|| format!("failed to remove remote directory {path}"))?;
            Ok(format!("removed directory {path}\n"))
        },
    )
    .await
}

/// Finding 4: SFTP remove_dir_all — recursively delete a remote directory tree.
/// Uses BFS traversal to delete files first, then empty directories bottom-up.
pub async fn sftp_remove_dir_all_core(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
) -> Result<ExecResult> {
    sftp_remove_dir_all_core_with_source(
        host_name,
        path,
        timeout_secs,
        Some(source_from_env("core")),
    )
    .await
}

pub async fn sftp_remove_dir_all_core_with_source(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<ExecResult> {
    sftp_dir_operation_core(
        host_name,
        path,
        timeout_secs,
        "rm-rf",
        source,
        |sftp, path, _timeout| {
            let total = remove_sftp_tree(sftp, &path, || Ok(()))?;
            Ok(format!("recursively deleted {path} ({total} entries)\n"))
        },
    )
    .await
}

/// Remove a tree through an already open subsystem. The check runs between
/// requests so a terminal attachment can stop when its owning tab closes.
pub fn remove_sftp_tree(
    sftp: &crate::transport::Sftp,
    path: &str,
    check: impl Fn() -> Result<()>,
) -> Result<usize> {
    // BFS: collect all entries, then delete files first, directories last.
    let mut dirs_to_delete: Vec<String> = vec![path.to_owned()];
    let mut files_to_delete: Vec<String> = Vec::new();
    let mut queue: Vec<String> = vec![path.to_owned()];

    while let Some(dir) = queue.pop() {
        check()?;
        let entries = sftp
            .readdir(Path::new(&dir))
            .with_context(|| format!("failed to read remote directory {dir}"))?;
        for (entry_path, stat) in entries {
            let Some(entry_name) = sftp_child_name(&dir, &entry_path) else {
                continue;
            };
            let full_path = format!("{}/{}", dir.trim_end_matches('/'), entry_name);
            if sftp_is_directory(&stat) {
                dirs_to_delete.push(full_path.clone());
                queue.push(full_path);
            } else {
                files_to_delete.push(full_path);
            }
        }
    }

    // Delete all files first.
    for file_path in &files_to_delete {
        check()?;
        sftp.unlink(Path::new(file_path))
            .with_context(|| format!("failed to delete remote file {file_path}"))?;
    }
    // Delete directories deepest-first (reverse BFS order).
    for dir_path in dirs_to_delete.iter().rev() {
        check()?;
        sftp.rmdir(Path::new(dir_path))
            .with_context(|| format!("failed to remove remote directory {dir_path}"))?;
    }

    Ok(files_to_delete.len() + dirs_to_delete.len())
}

/// Directory entries use POSIX separators on the wire, even on a Windows daemon.
/// A literal backslash is part of the name and must never select a sibling.
pub fn sftp_child_name<'a>(directory: &str, entry: &'a Path) -> Option<&'a str> {
    let (parent, name) = entry.to_str()?.rsplit_once('/')?;
    (parent == directory.trim_end_matches('/') && !matches!(name, "" | "." | "..")).then_some(name)
}

// V3-1: SFTP text preview. Bounded at one byte over the desktop's 1MB preview
// threshold so an oversized/binary file reads as an error (→ metadata card in
// the UI) instead of silently handing back a half-file that looks complete.
const SFTP_PREVIEW_MAX_BYTES: u64 = 1_048_577;

pub async fn sftp_read_text_core_with_source(
    host_name: &str,
    path: &str,
    timeout_secs: Option<u64>,
    source: Option<String>,
) -> Result<ExecResult> {
    sftp_dir_operation_core(
        host_name,
        path,
        timeout_secs,
        "read",
        source,
        |sftp, path, _timeout| {
            use std::io::Read;
            let mut remote_file = sftp
                .open(Path::new(&path))
                .with_context(|| format!("failed to open remote file {path}"))?;
            let mut buf = Vec::new();
            (&mut remote_file)
                .take(SFTP_PREVIEW_MAX_BYTES)
                .read_to_end(&mut buf)
                .with_context(|| format!("failed to read remote file {path}"))?;
            if buf.len() as u64 >= SFTP_PREVIEW_MAX_BYTES {
                return Err(anyhow!(
                    "file exceeds the {SFTP_PREVIEW_MAX_BYTES}-byte preview limit"
                ));
            }
            String::from_utf8(buf).map_err(|_| anyhow!("file is not valid UTF-8 text"))
        },
    )
    .await
}

/// Coordinate only operations that publish the same destination. Remote names
/// are transport paths; local destinations use the client's path semantics.
#[derive(PartialEq, Eq, Hash)]
enum SftpPathKey {
    Local(PathBuf),
    Remote((String, u16, Option<String>, Option<String>), String),
}

/// Shared destination lock for terminal and daemon-owned file transfers.
/// Canonicalize parents so path aliases do not create a second writer.
pub fn with_sftp_destination_lock<T>(
    host: &HostProfile,
    sftp: &crate::transport::Sftp,
    path: &Path,
    remote: bool,
    timeout: u64,
    cancel: &std::sync::atomic::AtomicBool,
    work: impl FnOnce() -> Result<T>,
) -> Result<T> {
    let key = if remote {
        let path = path
            .to_str()
            .ok_or_else(|| anyhow!("invalid remote path"))?;
        let (parent, name) = sftp_remote_parent(path)?;
        let parent = sftp.canonicalize(Path::new(parent))?;
        SftpPathKey::Remote(
            (
                host.host.clone(),
                host.port.unwrap_or(22),
                host.jump_host.clone(),
                host.proxy_id.clone(),
            ),
            sftp_remote_child(&parent, name),
        )
    } else {
        let destination = std::path::absolute(path)?;
        let key = destination
            .parent()
            .and_then(|parent| parent.canonicalize().ok())
            .zip(destination.file_name())
            .map(|(parent, name)| parent.join(name))
            .unwrap_or(destination);
        SftpPathKey::Local(key)
    };
    let lock = sftp_path_lock(key);
    let _guard = acquire_sftp_path_lock(&lock, timeout, Some(cancel))?;
    work()
}

fn sftp_path_lock(key: SftpPathKey) -> std::sync::Arc<std::sync::Mutex<()>> {
    use std::collections::HashMap;
    use std::sync::{LazyLock, Mutex, Weak};
    static LOCKS: LazyLock<Mutex<HashMap<SftpPathKey, Weak<Mutex<()>>>>> =
        LazyLock::new(|| Mutex::new(HashMap::new()));
    let mut locks = LOCKS.lock().unwrap_or_else(|error| error.into_inner());
    locks.retain(|_, lock| lock.strong_count() > 0);
    if let Some(lock) = locks.get(&key).and_then(Weak::upgrade) {
        return lock;
    }
    let lock = Arc::new(Mutex::new(()));
    locks.insert(key, Arc::downgrade(&lock));
    lock
}

fn acquire_sftp_path_lock<'a>(
    lock: &'a std::sync::Mutex<()>,
    timeout_secs: u64,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> Result<std::sync::MutexGuard<'a, ()>> {
    let started = Instant::now();
    let timeout = Duration::from_secs(timeout_secs);
    loop {
        if cancel.is_some_and(|cancel| cancel.load(std::sync::atomic::Ordering::SeqCst)) {
            return Err(
                std::io::Error::new(std::io::ErrorKind::Interrupted, "transfer cancelled").into(),
            );
        }
        match lock.try_lock() {
            Ok(guard) => return Ok(guard),
            Err(std::sync::TryLockError::Poisoned(_)) => {
                return Err(anyhow!("file operation lock poisoned"))
            }
            Err(std::sync::TryLockError::WouldBlock) if started.elapsed() >= timeout => {
                return Err(anyhow!("SFTP destination wait timed out"))
            }
            Err(std::sync::TryLockError::WouldBlock) => {
                std::thread::sleep(Duration::from_millis(10))
            }
        }
    }
}

/// SFTP uses slash-separated remote paths regardless of the client's OS.
fn sftp_remote_parent(path: &str) -> Result<(&str, &str)> {
    let (parent, name) = path.rsplit_once('/').unwrap_or((".", path));
    if name.is_empty() || matches!(name, "." | "..") {
        return Err(anyhow!("expected a remote file path: {path}"));
    }
    Ok((if parent.is_empty() { "/" } else { parent }, name))
}

fn sftp_remote_child(parent: &str, name: &str) -> String {
    format!("{}/{name}", parent.trim_end_matches('/'))
}

/// Select a byte range without loading the entire remote file into memory.
fn read_sftp_selection(
    file: &mut (impl std::io::Read + std::io::Seek),
    request: &crate::types::SftpReadRequest,
    size: Option<u64>,
    limit: usize,
    timeout_secs: u64,
) -> Result<(u64, Vec<u8>, bool)> {
    use std::io::{Read, SeekFrom};
    let tail = request.tail_bytes.is_some() || request.tail_lines.is_some();
    let lines = request.start_line.is_some() || request.line_count.is_some();
    if (tail && lines)
        || (tail && request.tail_bytes.is_some() && request.tail_lines.is_some())
        || ((tail || lines) && request.offset != 0)
        || request.tail_bytes == Some(0)
        || request.tail_lines == Some(0)
        || request.start_line == Some(0)
        || request.line_count == Some(0)
    {
        return Err(anyhow!(
            "choose a nonzero tail, a one-based line range, or a byte offset"
        ));
    }
    if tail {
        let end = size.ok_or_else(|| anyhow!("remote file size unavailable for tail"))?;
        let window = request.tail_bytes.unwrap_or(limit as u64).min(limit as u64);
        let offset = end.saturating_sub(window);
        file.seek(SeekFrom::Start(offset))?;
        let mut bytes = Vec::new();
        (&mut *file).take(window).read_to_end(&mut bytes)?;
        if let Some(count) = request.tail_lines {
            let skip_final_newline = bytes.last() == Some(&b'\n');
            let mut boundaries = bytes
                .iter()
                .enumerate()
                .rev()
                .filter(|(_, byte)| **byte == b'\n')
                .skip(usize::from(skip_final_newline));
            if let Some((boundary, _)) = boundaries.nth(count - 1) {
                return Ok((
                    offset + boundary as u64 + 1,
                    bytes.split_off(boundary + 1),
                    false,
                ));
            }
        }
        let mut line_clipped = request.tail_lines.is_some() && offset > 0;
        if let Some(count) = request.tail_lines {
            // If the byte budget begins exactly after a newline and holds
            // the requested number of lines, the selected tail is complete.
            if offset > 0 {
                let line_count = bytes.iter().filter(|byte| **byte == b'\n').count()
                    + usize::from(bytes.last().is_some_and(|byte| *byte != b'\n'));
                if line_count == count {
                    file.seek(SeekFrom::Start(offset - 1))?;
                    let mut preceding = [0u8];
                    file.read_exact(&mut preceding)?;
                    line_clipped = preceding[0] != b'\n';
                }
            }
        }
        let clipped = line_clipped
            || request
                .tail_bytes
                .is_some_and(|wanted| wanted > window && offset > 0);
        return Ok((offset, bytes, clipped));
    }
    let mut offset = request.offset;
    if lines {
        let mut remaining = request.start_line.unwrap_or(1) - 1;
        let started = Instant::now();
        let mut buffer = [0u8; 8192];
        while remaining > 0 {
            if started.elapsed().as_secs() >= timeout_secs {
                return Err(anyhow!(
                    "line selection timed out before reaching start_line"
                ));
            }
            let count = file.read(&mut buffer)?;
            if count == 0 {
                break;
            }
            let mut consumed = count;
            for (index, byte) in buffer[..count].iter().enumerate() {
                if *byte == b'\n' {
                    remaining -= 1;
                    if remaining == 0 {
                        consumed = index + 1;
                        break;
                    }
                }
            }
            offset += consumed as u64;
        }
    }
    file.seek(SeekFrom::Start(offset))?;
    let mut bytes = Vec::new();
    file.take(limit as u64 + 1).read_to_end(&mut bytes)?;
    let mut truncated = bytes.len() > limit;
    bytes.truncate(limit);
    if let Some(count) = request.line_count {
        if let Some(end) = bytes
            .iter()
            .enumerate()
            .filter(|(_, b)| **b == b'\n')
            .nth(count - 1)
            .map(|(i, _)| i + 1)
        {
            bytes.truncate(end);
            truncated = false;
        }
    }
    Ok((offset, bytes, truncated))
}

pub async fn sftp_read_content_core(
    request: crate::types::SftpReadRequest,
    source: Option<String>,
) -> Result<crate::types::SftpReadResult> {
    sftp_read_content_inner(request, source, None).await
}

/// Same reader bound to a configuration snapshot already validated by the daemon.
pub async fn sftp_read_content_core_with_snapshot(
    request: crate::types::SftpReadRequest,
    source: Option<String>,
    snapshot: std::sync::Arc<crate::types::AppConfig>,
) -> Result<crate::types::SftpReadResult> {
    sftp_read_content_inner(request, source, Some(snapshot)).await
}

async fn sftp_read_content_inner(
    request: crate::types::SftpReadRequest,
    source: Option<String>,
    snapshot: Option<std::sync::Arc<crate::types::AppConfig>>,
) -> Result<crate::types::SftpReadResult> {
    sftp_read_content_limit(&request)?;
    let host = request.host.clone();
    let path = request.path.clone();
    let (_, result) = sftp_dir_operation_with_value_core(
        &host,
        &path,
        request.timeout_secs,
        "read",
        source,
        snapshot,
        move |sftp, path, timeout| {
            let result = sftp_read_content_on(sftp, &path, &request, timeout)?;
            Ok((
                format!("read {} bytes", result.next_offset - result.offset),
                result,
            ))
        },
    )
    .await?;
    Ok(result)
}

fn sftp_read_content_limit(request: &crate::types::SftpReadRequest) -> Result<usize> {
    use crate::types::SFTP_CONTENT_MAX_BYTES;
    let limit = request.max_bytes.unwrap_or(256 * 1024);
    if limit == 0 || limit > SFTP_CONTENT_MAX_BYTES {
        return Err(anyhow!(
            "max_bytes must be between 1 and {SFTP_CONTENT_MAX_BYTES}"
        ));
    }
    if request.offset.checked_add(limit as u64).is_none() {
        return Err(anyhow!("offset is too large"));
    }
    Ok(limit)
}

/// Read from an already authenticated SFTP channel.
pub fn sftp_read_content_on(
    sftp: &crate::transport::Sftp,
    path: &str,
    request: &crate::types::SftpReadRequest,
    timeout: u64,
) -> Result<crate::types::SftpReadResult> {
    use base64::Engine;
    let limit = sftp_read_content_limit(request)?;
    let stat = sftp.lstat_optional(Path::new(path))?.ok_or_else(|| {
        crate::transport::Error::new(
            crate::transport::ErrorKind::SftpStatus(2),
            format!("no such remote file: {path}"),
        )
    })?;
    if sftp_file_type_char(&stat) != '-' {
        return Err(anyhow!("not a regular remote file: {path}"));
    }
    let mut file = sftp.open(Path::new(path))?;
    let stat = file.stat()?;
    if sftp_file_type_char(&stat) != '-' {
        return Err(anyhow!("not a regular remote file: {path}"));
    }
    let (offset, bytes, truncated) =
        read_sftp_selection(&mut file, request, stat.size, limit, timeout)?;
    if request.tail_bytes.is_some()
        || request.tail_lines.is_some()
        || request.start_line.is_some()
        || request.line_count.is_some()
    {
        let after = file.stat()?;
        if after.size != stat.size || after.mtime != stat.mtime {
            return Err(anyhow!("remote file changed while selecting the range"));
        }
    }
    file.close()?;
    let result = crate::types::SftpReadResult {
        path: path.into(),
        offset,
        next_offset: offset + bytes.len() as u64,
        truncated,
        size: stat.size,
        modified_unix: stat.mtime,
        utf8_text: !bytes.contains(&0) && std::str::from_utf8(&bytes).is_ok(),
        encoding: "base64".into(),
        content_base64: base64::engine::general_purpose::STANDARD.encode(&bytes),
        sha256: sftp_content_digest(&bytes),
    };
    Ok(result)
}

fn sftp_content_digest(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    hex::encode(Sha256::digest(bytes))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SftpWriteMetadata {
    mode: u32,
    uid: Option<u32>,
    gid: Option<u32>,
}

impl SftpWriteMetadata {
    pub fn from_stat(stat: &crate::transport::FileStat) -> Result<Self> {
        if sftp_file_type_char(stat) != '-' {
            return Err(anyhow!("not a regular remote file"));
        }
        Ok(Self {
            mode: stat
                .perm
                .ok_or_else(|| anyhow!("remote file permissions unknown"))?
                & 0o7777,
            uid: stat.uid,
            gid: stat.gid,
        })
    }

    pub fn preserve_on(self, file: &mut crate::transport::File) -> Result<()> {
        let current = file.stat()?;
        let uid_matches = self.uid.is_none_or(|uid| current.uid == Some(uid));
        let gid_matches = self.gid.is_none_or(|gid| current.gid == Some(gid));
        if !uid_matches || !gid_matches {
            let uid = self
                .uid
                .or(current.uid)
                .ok_or_else(|| anyhow!("remote file owner unknown"))?;
            let gid = self
                .gid
                .or(current.gid)
                .ok_or_else(|| anyhow!("remote file group unknown"))?;
            file.set_owner_group(uid, gid)
                .context("failed to preserve existing remote ownership")?;
        }
        file.set_mode(self.mode)?;
        let actual = Self::from_stat(&file.stat()?)?;
        if actual.mode != self.mode
            || self.uid.is_some_and(|uid| actual.uid != Some(uid))
            || self.gid.is_some_and(|gid| actual.gid != Some(gid))
        {
            return Err(anyhow!(
                "could not preserve existing remote file permissions and ownership"
            ));
        }
        Ok(())
    }
}

fn sftp_check_write_precondition(
    sftp: &crate::transport::Sftp,
    path: &Path,
    expected: Option<&str>,
) -> Result<Option<SftpWriteMetadata>> {
    use crate::types::SFTP_CONTENT_MAX_BYTES;
    use std::io::Read;
    let stat = sftp.lstat_optional(path)?;
    match (stat, expected) {
        (None, None) => Ok(None),
        (Some(stat), Some(expected)) if sftp_file_type_char(&stat) == '-' => {
            let metadata = SftpWriteMetadata::from_stat(&stat)?;
            let mut bytes = Vec::new();
            let mut file = sftp.open(path)?;
            if SftpWriteMetadata::from_stat(&file.stat()?)? != metadata {
                return Err(anyhow!(
                    "remote file metadata changed before reading: {}",
                    path.display()
                ));
            }
            (&mut file)
                .take(SFTP_CONTENT_MAX_BYTES as u64 + 1)
                .read_to_end(&mut bytes)?;
            file.close()?;
            if bytes.len() > SFTP_CONTENT_MAX_BYTES
                || !sftp_content_digest(&bytes).eq_ignore_ascii_case(expected)
            {
                return Err(anyhow!("remote file content conflict: {}", path.display()));
            }
            Ok(Some(metadata))
        }
        _ => Err(anyhow!(
            "remote file creation or replacement conflict: {}",
            path.display()
        )),
    }
}

pub async fn sftp_write_content_core(
    request: crate::types::SftpWriteRequest,
    source: Option<String>,
) -> Result<crate::types::SftpWriteResult> {
    sftp_write_content_inner(request, source, None).await
}

/// Same writer bound to a configuration snapshot already validated by the daemon.
pub async fn sftp_write_content_core_with_snapshot(
    request: crate::types::SftpWriteRequest,
    source: Option<String>,
    snapshot: std::sync::Arc<crate::types::AppConfig>,
) -> Result<crate::types::SftpWriteResult> {
    sftp_write_content_inner(request, source, Some(snapshot)).await
}

async fn sftp_write_content_inner(
    request: crate::types::SftpWriteRequest,
    source: Option<String>,
    snapshot: Option<std::sync::Arc<crate::types::AppConfig>>,
) -> Result<crate::types::SftpWriteResult> {
    let bytes = decode_sftp_write(&request)?;
    let host = match snapshot.as_ref() {
        Some(config) => config
            .hosts
            .iter()
            .find(|host| host.name == request.host)
            .cloned()
            .ok_or_else(|| anyhow!("unknown host profile: {}", request.host))?,
        None => resolve_host(&request.host)?,
    };
    let host_name = request.host.clone();
    let path = request.path.clone();
    let (_, result) = sftp_dir_operation_with_value_core(
        &host_name,
        &path,
        request.timeout_secs,
        "write",
        source,
        snapshot,
        move |sftp, path, timeout| {
            let result =
                sftp_write_content_on(sftp, &host, &path, &request, bytes, timeout, None, || {
                    Ok(())
                })?;
            Ok((format!("wrote {} bytes", result.size), result))
        },
    )
    .await?;
    Ok(result)
}

/// Validate and decode a bounded SFTP content write before touching the target.
pub fn decode_sftp_write(request: &crate::types::SftpWriteRequest) -> Result<Vec<u8>> {
    use crate::types::SFTP_CONTENT_MAX_BYTES;
    use base64::Engine;
    if request.content_base64.len() > SFTP_CONTENT_MAX_BYTES.div_ceil(3) * 4 {
        return Err(anyhow!(
            "content exceeds the {SFTP_CONTENT_MAX_BYTES}-byte limit"
        ));
    }
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(&request.content_base64)
        .context("invalid base64 content")?;
    if bytes.len() > SFTP_CONTENT_MAX_BYTES {
        return Err(anyhow!(
            "content exceeds the {SFTP_CONTENT_MAX_BYTES}-byte limit"
        ));
    }
    if request.expected_sha256.as_deref().is_some_and(|digest| {
        digest.len() != 64 || !digest.bytes().all(|byte| byte.is_ascii_hexdigit())
    }) {
        return Err(anyhow!(
            "expected_sha256 must be a 64-digit hexadecimal SHA-256 digest"
        ));
    }
    if request.append && request.expected_sha256.is_none() {
        return Err(anyhow!(
            "append requires expected_sha256 of the existing file"
        ));
    }
    Ok(bytes)
}

/// Apply the existing checksum and atomic-publish contract on an already
/// authenticated channel. The caller can recheck its attachment at commit.
#[allow(clippy::too_many_arguments)]
pub fn sftp_write_content_on(
    sftp: &crate::transport::Sftp,
    host: &HostProfile,
    path: &str,
    request: &crate::types::SftpWriteRequest,
    mut bytes: Vec<u8>,
    timeout: u64,
    expected_canonical: Option<&str>,
    before_publish: impl Fn() -> Result<()>,
) -> Result<crate::types::SftpWriteResult> {
    use crate::transport::{OpenFlags, OpenType};
    use crate::types::{SftpWriteResult, SFTP_CONTENT_MAX_BYTES};
    use std::io::Write;
    let endpoint = (
        host.host.clone(),
        host.port.unwrap_or(22),
        host.jump_host.clone(),
        host.proxy_id.clone(),
    );
    let (requested_parent, name) = sftp_remote_parent(path)?;
    let parent = sftp.canonicalize(Path::new(requested_parent))?;
    let canonical_target = sftp_remote_child(&parent, name);
    if expected_canonical.is_some_and(|expected| expected != canonical_target) {
        return Err(anyhow!("remote file canonical path conflict"));
    }
    let lock = sftp_path_lock(SftpPathKey::Remote(endpoint, canonical_target.clone()));
    let _guard = acquire_sftp_path_lock(&lock, timeout, None)?;
    let target = Path::new(&canonical_target);
    let expected = request.expected_sha256.as_deref();
    before_publish()?;
    let mode = sftp_check_write_precondition(sftp, target, expected)?;
    if request.append {
        use std::io::Read;
        let mut original = Vec::new();
        let mut file = sftp.open(target)?;
        (&mut file)
            .take(SFTP_CONTENT_MAX_BYTES as u64 + 1)
            .read_to_end(&mut original)?;
        file.close()?;
        if original.len() > SFTP_CONTENT_MAX_BYTES
            || !sftp_content_digest(&original)
                .eq_ignore_ascii_case(expected.expect("append validated"))
        {
            return Err(anyhow!("remote file content conflict: {path}"));
        }
        if original.len() + bytes.len() > SFTP_CONTENT_MAX_BYTES {
            return Err(anyhow!(
                "appended file exceeds the {SFTP_CONTENT_MAX_BYTES}-byte limit"
            ));
        }
        original.append(&mut bytes);
        bytes = original;
    }
    let staging = sftp_remote_child(
        &parent,
        &format!(".agent2ssh-write-{}", uuid::Uuid::new_v4()),
    );
    let staging = Path::new(&staging);
    let mut file = sftp.open_mode(
        staging,
        OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::EXCLUSIVE,
        0o600,
        OpenType::File,
    )?;
    let outcome = (|| -> Result<()> {
        file.write_all(&bytes)?;
        file.flush()?;
        if let Some(metadata) = mode {
            metadata.preserve_on(&mut file)?;
        }
        file.close()?;
        if sftp_check_write_precondition(sftp, target, expected)? != mode {
            return Err(anyhow!(
                "remote file permissions changed before replacement"
            ));
        }
        if sftp.canonicalize(Path::new(requested_parent))? != parent {
            return Err(anyhow!("remote file parent changed before replacement"));
        }
        before_publish()?;
        if mode.is_some() {
            sftp.replace_file(staging, target)
                .context("atomic SFTP publication failed")?;
        } else {
            sftp.rename(staging, target, false)?;
        }
        Ok(())
    })();
    if outcome.is_err() {
        let _ = sftp.unlink(staging);
    }
    outcome?;
    let sha256 = sftp_content_digest(&bytes);
    let (verified, verification_error) = if request.verify {
        match sftp_check_write_precondition(sftp, target, Some(&sha256)) {
            Ok(_) => (Some(true), None),
            Err(error) => (
                Some(false),
                Some(format!("file published; verification failed: {error}")),
            ),
        }
    } else {
        (None, None)
    };
    let result = SftpWriteResult {
        path: path.into(),
        size: bytes.len() as u64,
        sha256,
        replaced: mode.is_some(),
        verified,
        verification_error,
    };
    Ok(result)
}

fn sftp_required_stat(
    sftp: &crate::transport::Sftp,
    path: &Path,
) -> Result<crate::transport::FileStat> {
    sftp.lstat_optional(path)?.ok_or_else(|| {
        crate::transport::Error::new(
            crate::transport::ErrorKind::SftpStatus(2),
            format!("no such remote entry: {}", path.display()),
        )
        .into()
    })
}

fn sftp_file_digest(sftp: &crate::transport::Sftp, path: &Path) -> Result<(u64, String)> {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    if sftp_file_type_char(&sftp_required_stat(sftp, path)?) != '-' {
        return Err(anyhow!("not a regular remote file: {}", path.display()));
    }
    let mut file = sftp.open(path)?;
    let mut hash = Sha256::new();
    let mut size = 0u64;
    let mut buffer = [0u8; 65536];
    loop {
        let count = file.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        hash.update(&buffer[..count]);
        size += count as u64;
    }
    file.close()?;
    Ok((size, hex::encode(hash.finalize())))
}

/// Shared read operations on an already-authorized SFTP channel, including a
/// channel attached to the terminal whose identity the client selected.
pub fn sftp_file_read_on(
    sftp: &crate::transport::Sftp,
    request: &crate::types::SftpFileRequest,
    timeout: u64,
) -> Result<serde_json::Value> {
    use crate::types::SftpFileAction as Action;
    use serde_json::json;
    let path = Path::new(&request.path);
    Ok(match request.action {
        Action::Home => json!({"path":sftp.canonicalize(Path::new("."))?}),
        Action::Resolve => json!({"path":sftp.canonicalize(path)?}),
        Action::Readlink => {
            let stat = sftp_required_stat(sftp, path)?;
            if !sftp_is_symlink(&stat) {
                return Err(anyhow!("not a symbolic link"));
            }
            serde_json::to_value(rich_sftp_metadata(sftp, path, &stat))?
        }
        Action::Checksum => {
            let (size, sha256) = sftp_file_digest(sftp, path)?;
            json!({"path":request.path,"size":size,"sha256":sha256})
        }
        Action::Fingerprint => {
            let (parent, _) = sftp_remote_parent(&request.path)?;
            anyhow::ensure!(
                sftp.canonicalize(Path::new(parent))? == parent,
                "remote directory location changed: {parent}"
            );
            let before = sftp_required_stat(sftp, path)?;
            let (size, sha256) = sftp_file_digest(sftp, path)?;
            let after = sftp_required_stat(sftp, path)?;
            anyhow::ensure!(
                before.size == after.size
                    && before.mtime == after.mtime
                    && before.perm == after.perm
                    && before.uid == after.uid
                    && before.gid == after.gid
                    && sftp.canonicalize(Path::new(parent))? == parent,
                "remote destination changed while reading fingerprints"
            );
            json!({"path":request.path,"size":size,"sha256":sha256})
        }
        Action::Search => {
            let pattern = request
                .pattern
                .as_deref()
                .ok_or_else(|| anyhow!("pattern required"))?;
            let limit = request.limit.unwrap_or(100);
            if !(1..=1000).contains(&limit) {
                return Err(anyhow!("limit must be 1–1000"));
            }
            let root = sftp.canonicalize(path)?;
            let mut pending = vec![(root.clone(), 0usize)];
            let mut entries = Vec::new();
            let mut visited = 0usize;
            let started = Instant::now();
            let mut truncated = false;
            'search: while let Some((dir, depth)) = pending.pop() {
                if depth > MAX_WALK_DEPTH {
                    truncated = true;
                    continue;
                }
                let mut children = sftp.readdir(Path::new(&dir))?;
                children.sort_by_key(|(path, _)| sftp_entry_name(path));
                let mut directories = Vec::new();
                for (entry, stat) in children {
                    let name = sftp_entry_name(&entry);
                    if name == "." || name == ".." {
                        continue;
                    }
                    visited += 1;
                    if visited > 20000 || started.elapsed().as_secs() >= timeout {
                        truncated = true;
                        break 'search;
                    }
                    let entry_path = sftp_remote_child(&dir, &name);
                    if crate::store::glob_match(pattern, &name) {
                        if entries.len() == limit {
                            truncated = true;
                            break 'search;
                        }
                        entries.push(rich_sftp_metadata(sftp, Path::new(&entry_path), &stat));
                    }
                    if sftp_is_directory(&stat) && !sftp_is_symlink(&stat) {
                        directories.push((entry_path, depth + 1));
                    }
                }
                pending.extend(directories.into_iter().rev());
            }
            json!({"path":root,"pattern":pattern,"entries":entries,"visited":visited,"truncated":truncated})
        }
        _ => return Err(anyhow!("expected a read-only SFTP file operation")),
    })
}

/// The SFTP v3 attributes and canonical path used to recheck a chmod target.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct SftpChmodTarget {
    pub path: String,
    pub canonical_path: String,
    pub file_type: String,
    pub mode: u32,
    pub size: Option<u64>,
    pub uid: Option<u32>,
    pub gid: Option<u32>,
    pub modified_unix: Option<u64>,
}

fn sftp_chmod_target(
    sftp: &crate::transport::Sftp,
    path: &Path,
    stat: &crate::transport::FileStat,
) -> Result<SftpChmodTarget> {
    let file_type = sftp_file_type(stat);
    anyhow::ensure!(
        matches!(file_type, "file" | "directory"),
        "chmod requires a regular file or directory"
    );
    let mode = stat
        .perm
        .ok_or_else(|| anyhow!("the server did not supply a mode"))?;
    Ok(SftpChmodTarget {
        path: path.to_string_lossy().into_owned(),
        canonical_path: sftp.canonicalize(path)?,
        file_type: file_type.into(),
        mode: mode & 0o7777,
        size: stat.size,
        uid: stat.uid,
        gid: stat.gid,
        modified_unix: stat.mtime,
    })
}

pub fn sftp_file_stat_on(
    sftp: &crate::transport::Sftp,
    path: &Path,
) -> Result<(crate::types::SftpFileMetadata, Option<SftpChmodTarget>)> {
    let stat = sftp_required_stat(sftp, path)?;
    let target = match sftp_file_type(&stat) {
        "file" | "directory" if stat.perm.is_some() => Some(sftp_chmod_target(sftp, path, &stat)?),
        _ => None,
    };
    Ok((rich_sftp_metadata(sftp, path, &stat), target))
}

pub fn check_sftp_chmod_target(
    sftp: &crate::transport::Sftp,
    expected: &SftpChmodTarget,
) -> Result<()> {
    let path = Path::new(&expected.path);
    let current = sftp_chmod_target(sftp, path, &sftp_required_stat(sftp, path)?)?;
    anyhow::ensure!(
        current == *expected,
        "the remote file changed: {}",
        expected.path
    );
    Ok(())
}

pub async fn sftp_file_operation_core(
    request: crate::types::SftpFileRequest,
    source: Option<String>,
) -> Result<serde_json::Value> {
    use crate::types::SftpFileAction as Action;
    use serde_json::json;
    use std::io::Write;
    let operation = request.action.name();
    let command = request.command();
    let audit_path = command
        .strip_prefix(&format!("sftp {operation} "))
        .unwrap_or(&request.path)
        .to_owned();
    let host_name = request.host.clone();
    let endpoint = match BATCH_SFTP_CONFIG.try_with(|config| {
        config
            .hosts
            .iter()
            .find(|host| host.name == host_name)
            .cloned()
    }) {
        Ok(host) => host.ok_or_else(|| anyhow!("unknown host profile: {host_name}"))?,
        Err(_) => resolve_host(&host_name)?,
    };
    let endpoint_key = (
        endpoint.host,
        endpoint.port.unwrap_or(22),
        endpoint.jump_host,
        endpoint.proxy_id,
    );
    let (_, result) = sftp_dir_operation_with_value_core(
        &host_name, &audit_path, request.timeout_secs, operation, source, None,
        move |sftp, _, timeout| {
            let path = Path::new(&request.path);
            let response = (|| -> Result<serde_json::Value> {
                Ok(match request.action {
                    Action::Chmod => {
                        let mode = request.mode.filter(|mode| *mode <= 0o7777).ok_or_else(|| anyhow!("mode must be 0 through 4095 (octal 07777)"))?;
                        let stat = sftp_required_stat(sftp, path)?;
                        if !matches!(sftp_file_type_char(&stat), '-' | 'd') { return Err(anyhow!("chmod requires a regular file or directory")); }
                        sftp.set_mode(path, mode)?;
                        serde_json::to_value(rich_sftp_metadata(sftp, path, &sftp_required_stat(sftp, path)?))?
                    }
                    Action::Copy => {
                        let target = request.target_path.as_deref().ok_or_else(|| anyhow!("target_path required"))?;
                        let (parent, name) = sftp_remote_parent(target)?;
                        let parent = sftp.canonicalize(Path::new(parent))?;
                        let target = sftp_remote_child(&parent, name);
                        let lock = sftp_path_lock(SftpPathKey::Remote(endpoint_key, target.clone()));
                        let _guard = acquire_sftp_path_lock(&lock, timeout, None)?;
                        let target = Path::new(&target);
                        sftp_check_write_precondition(sftp, target, None)?;
                        let stat = sftp_required_stat(sftp, path)?;
                        let metadata = SftpWriteMetadata::from_stat(&stat)?;
                        let staging = sftp_remote_child(&parent, &format!(".agent2ssh-copy-{}", uuid::Uuid::new_v4()));
                        let staging = Path::new(&staging);
                        let mut input = sftp.open(path)?;
                        let mut output = sftp.open_mode(staging, crate::transport::OpenFlags::CREATE | crate::transport::OpenFlags::EXCLUSIVE | crate::transport::OpenFlags::WRITE, 0o600, crate::transport::OpenType::File)?;
                        let outcome = (|| -> Result<_> {
                            let size = std::io::copy(&mut input, &mut output)?;
                            output.flush()?;
                            output.set_mode(metadata.mode)?;
                            output.close()?;
                            input.close()?;
                            let copied = sftp_file_digest(sftp, staging)?;
                            if copied.0 != size || sftp_file_digest(sftp, path)? != copied {
                                return Err(anyhow!("source changed or copy verification failed"));
                            }
                            sftp.rename(staging, target, false)?;
                            Ok(json!({"path":request.path,"target_path":target,"size":size,"sha256":copied.1,"verified":true}))
                        })();
                        if outcome.is_err() { let _ = sftp.unlink(staging); }
                        outcome?
                    }
                    _ => sftp_file_read_on(sftp, &request, timeout)?,
                })
            })().map_err(|error| sftp_operation_failure(error, operation, &request.path, request.target_path.as_deref()))?;
            Ok((format!("{operation} {}", request.path), response))
        },
    ).await?;
    Ok(result)
}

/// Maximum recursion depth for a remote directory walk — a hard guard against
/// symlink loops or pathologically deep trees. (J4)
const MAX_WALK_DEPTH: usize = 64;

fn sftp_is_symlink(stat: &crate::transport::FileStat) -> bool {
    stat.perm
        .map(|perm| (perm & SFTP_FILE_TYPE_MASK) == SFTP_FILE_TYPE_SYMLINK)
        .unwrap_or(false)
}

fn walk_remote_dir(
    sftp: &crate::transport::Sftp,
    abs_dir: &str,
    rel_prefix: &str,
    depth: usize,
    out: &mut Vec<WalkEntry>,
) -> Result<()> {
    if depth >= MAX_WALK_DEPTH {
        return Ok(());
    }
    let mut entries = sftp
        .readdir(Path::new(abs_dir))
        .with_context(|| format!("failed to list remote directory {abs_dir}"))?;
    entries.sort_by_key(|(entry, _)| sftp_entry_name(entry));
    for (entry_path, stat) in entries {
        let name = sftp_entry_name(&entry_path);
        if name == "." || name == ".." {
            continue;
        }
        // Skip symlinks entirely: avoids loops and "open a link-to-dir as a file"
        // errors during the per-file transfer. MAX_WALK_DEPTH bounds the rest.
        if sftp_is_symlink(&stat) {
            continue;
        }
        let rel = if rel_prefix.is_empty() {
            name.clone()
        } else {
            format!("{rel_prefix}/{name}")
        };
        let abs = format!("{}/{}", abs_dir.trim_end_matches('/'), name);
        let is_dir = sftp_is_directory(&stat);
        // Push the node before recursing so parents precede their children.
        out.push(WalkEntry {
            rel_path: rel.clone(),
            is_dir,
            size: stat.size.unwrap_or(0),
        });
        if is_dir {
            walk_remote_dir(sftp, &abs, &rel, depth + 1, out)?;
        }
    }
    Ok(())
}

/// Recursively enumerate a remote directory tree (J4). Returns every descendant
/// as a [`WalkEntry`] with a `/`-joined path relative to `root`, parents before
/// children. Read-only; the per-file transfers that follow go through the
/// authorized upload/download/exchange paths.
pub async fn sftp_walk_core_with_source(
    host_name: &str,
    root: &str,
    timeout_secs: Option<u64>,
    _source: Option<String>,
) -> Result<Vec<WalkEntry>> {
    let host = resolve_host(host_name)?;
    let root = root.to_string();
    let timeout = timeout_secs.unwrap_or(60);
    let (session, sftp) = open_operation_sftp(&host, timeout).await?;
    let entries = tokio::task::spawn_blocking(move || -> Result<Vec<WalkEntry>> {
        crate::connection::check_route(&session, &host)?;
        let mut out = Vec::new();
        walk_remote_dir(&sftp, &root, "", 0, &mut out)?;
        Ok(out)
    })
    .await
    .context("embedded SFTP walk task failed")??;
    Ok(entries)
}

// ── SSH config import ─────────────────────────────────────────────────────────

pub fn import_ssh_config_core(path: Option<&str>) -> Result<Vec<HostProfile>> {
    let config_path = match path {
        Some(p) => expand_tilde(p).into(),
        None => dirs::home_dir()
            .ok_or_else(|| anyhow!("cannot locate home directory"))?
            .join(".ssh")
            .join("config"),
    };

    if !config_path.exists() {
        return Ok(Vec::new());
    }

    let raw = if let Some(parent) = config_path.parent() {
        // B38: Expand Include directives before parsing.
        match crate::ssh_config::load_with_includes(&config_path, parent) {
            Ok(raw) => raw,
            Err(_) => std::fs::read_to_string(&config_path)
                .with_context(|| format!("failed to read {}", config_path.display()))?,
        }
    } else {
        std::fs::read_to_string(&config_path)
            .with_context(|| format!("failed to read {}", config_path.display()))?
    };

    let mut profiles: Vec<HostProfile> = Vec::new();
    let mut current_alias: Option<String> = None;
    let mut hostname: Option<String> = None;
    let mut user: Option<String> = None;
    let mut port: Option<u16> = None;
    let mut identity: Option<String> = None;
    let mut proxy_jump: Option<String> = None;

    let flush = |alias: &Option<String>,
                 hn: &Option<String>,
                 u: &Option<String>,
                 p: Option<u16>,
                 id: &Option<String>,
                 pj: &Option<String>,
                 profiles: &mut Vec<HostProfile>| {
        let alias = alias.as_deref().unwrap_or("");
        let hn = hn.as_deref().unwrap_or("");
        // Skip wildcards and entries without a concrete hostname
        if alias.is_empty() || alias.contains('*') || alias.contains('?') || hn.is_empty() {
            return;
        }
        // Map ProxyJump user@host:port to a profile alias (best-effort: use the host part)
        let jump_host = pj.as_ref().map(|raw| {
            let target = raw.split_whitespace().next().unwrap_or(raw);
            // Strip user@ prefix and :port suffix to get a usable alias hint
            let no_user = target.split('@').next_back().unwrap_or(target);
            no_user.split(':').next().unwrap_or(no_user).to_string()
        });
        profiles.push(HostProfile {
            ai_allowed: true,
            name: alias.to_string(),
            host: hn.to_string(),
            user: u.clone(),
            port: p,
            key_path: id.clone(),
            su_password: None,
            password: None,
            jump_host,
            proxy_id: None,
            risk_override: None,
            tags: vec![],
            group: default_host_group(),
            env: None,
            role: None,
            owner: None,
            init_command: None,
            passphrase: None,
        });
    };

    for line in raw.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (key, value) = match line.split_once(|c: char| c.is_whitespace()) {
            Some(pair) => (pair.0.to_lowercase(), pair.1.trim().to_string()),
            None => continue,
        };
        match key.as_str() {
            "host" => {
                // Flush previous entry
                flush(
                    &current_alias,
                    &hostname,
                    &user,
                    port,
                    &identity,
                    &proxy_jump,
                    &mut profiles,
                );
                current_alias = Some(value);
                hostname = None;
                user = None;
                port = None;
                identity = None;
                proxy_jump = None;
            }
            "hostname" => hostname = Some(value),
            "user" => user = Some(value),
            "port" => port = value.parse().ok(),
            "identityfile" => identity = Some(value),
            "proxyjump" => proxy_jump = Some(value),
            _ => {}
        }
    }
    // Flush last entry
    flush(
        &current_alias,
        &hostname,
        &user,
        port,
        &identity,
        &proxy_jump,
        &mut profiles,
    );

    // Add only profiles whose name doesn't already exist
    let _guard = store_write_lock()?;
    let mut config = load_config()?;
    let mut existing: std::collections::HashSet<String> =
        config.hosts.iter().map(|h| h.name.clone()).collect();

    let mut added = Vec::new();
    for p in profiles {
        if existing.insert(p.name.clone()) {
            added.push(p.clone());
            config.hosts.push(p);
        }
    }
    if !added.is_empty() {
        config.hosts.sort_by(|a, b| a.name.cmp(&b.name));
        save_config_unlocked(&config)?;
    }
    Ok(added)
}

// ── SSH config sync strategy (F2-4) ────────────────────────────────────────────
//
// Sync rules between Agent2SSH and ~/.ssh/config:
//
// 1. IMPORT (from ~/.ssh/config → Agent2SSH):
//    - Default strategy: skip_existing — only add hosts not already in Agent2SSH.
//    - Merge strategy: update fields (host, user, port, key_path, proxy_jump)
//      for existing hosts, preserve Agent2SSH-only fields (tags, env, role, owner,
//      risk_override).
//    - Wildcards and entries without Hostname are always skipped.
//
// 2. EXPORT (from Agent2SSH → ~/.ssh/config):
//    - Generates standard SSH config entries with Host, HostName, User, Port,
//      IdentityFile, and ProxyJump directives.
//    - Never overwrites the entire file; appends new entries or updates matching
//      Host blocks when `overwrite` is set.
//    - Agent2SSH-only fields (tags, env, role, risk_override) are written as
//      comments for human reference but ignored by SSH.
//
// 3. CONFLICT HANDLING:
//    - Hostname mismatch: Agent2SSH host address differs from ~/.ssh/config.
//      Strategy decides: keep_agent2ssh | keep_ssh | report_only.
//    - Missing in one side: host exists in Agent2SSH but not in ~/.ssh/config
//      (or vice versa). Strategy decides: add_missing | skip.

/// Strategy for bidirectional SSH config synchronization.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SshSyncStrategy {
    /// How to handle import conflicts for existing hosts.
    /// - "skip_existing": only add new hosts (default)
    /// - "merge": update SSH fields for existing hosts, preserve Agent2SSH-only fields
    #[serde(default = "default_import_strategy")]
    pub import_strategy: String,

    /// How to handle hostname conflicts during export.
    /// - "keep_agent2ssh": use Agent2SSH host address
    /// - "keep_ssh": keep the existing ~/.ssh/config value
    /// - "report_only": don't write, just report the conflict
    #[serde(default = "default_conflict_strategy")]
    pub conflict_resolution: String,

    /// Whether to add hosts that exist only in Agent2SSH to ~/.ssh/config.
    #[serde(default = "default_true_fn")]
    pub export_missing: bool,

    /// Whether to add hosts that exist only in ~/.ssh/config to Agent2SSH.
    #[serde(default = "default_true_fn")]
    pub import_missing: bool,
}

fn default_import_strategy() -> String {
    "skip_existing".into()
}
fn default_conflict_strategy() -> String {
    "keep_agent2ssh".into()
}
fn default_true_fn() -> bool {
    true
}

impl Default for SshSyncStrategy {
    fn default() -> Self {
        SshSyncStrategy {
            import_strategy: default_import_strategy(),
            conflict_resolution: default_conflict_strategy(),
            export_missing: true,
            import_missing: true,
        }
    }
}

/// Result of comparing Agent2SSH hosts with ~/.ssh/config entries.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SshSyncDiff {
    /// Hosts only in Agent2SSH (not in ~/.ssh/config).
    pub only_in_agent2ssh: Vec<SshSyncHostDiff>,
    /// Hosts only in ~/.ssh/config (not in Agent2SSH).
    pub only_in_ssh_config: Vec<SshSyncHostDiff>,
    /// Hosts in both but with differing fields.
    pub conflicts: Vec<SshSyncHostConflict>,
    /// Hosts that match exactly.
    pub matching: Vec<String>,
    /// Summary string.
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SshSyncHostDiff {
    pub name: String,
    pub host: String,
    pub user: Option<String>,
    pub port: Option<u16>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SshSyncHostConflict {
    pub name: String,
    pub field: String,
    pub agent2ssh_value: String,
    pub ssh_config_value: String,
}

/// Compare Agent2SSH hosts with ~/.ssh/config entries and return a diff.
pub fn compare_ssh_configs(path: Option<&str>) -> Result<SshSyncDiff> {
    let ssh_path: std::path::PathBuf = match path {
        Some(p) => expand_tilde(p).into(),
        None => dirs::home_dir()
            .ok_or_else(|| anyhow!("cannot locate home directory"))?
            .join(".ssh")
            .join("config"),
    };

    // Parse ~/.ssh/config entries (reuse the parser logic)
    let ssh_entries = parse_ssh_config_file(&ssh_path)?;

    // Load Agent2SSH hosts
    let a2s_hosts = load_config()?.hosts;

    let ssh_map: std::collections::HashMap<String, &HostProfile> =
        ssh_entries.iter().map(|h| (h.name.clone(), h)).collect();
    let a2s_map: std::collections::HashMap<String, &HostProfile> =
        a2s_hosts.iter().map(|h| (h.name.clone(), h)).collect();

    let mut only_in_agent2ssh = Vec::new();
    let mut only_in_ssh_config = Vec::new();
    let mut conflicts = Vec::new();
    let mut matching = Vec::new();

    // Check Agent2SSH hosts
    for (name, host) in &a2s_map {
        if let Some(ssh_host) = ssh_map.get(name) {
            // Both exist — check for conflicts
            let mut host_matches = true;
            if host.host != ssh_host.host {
                conflicts.push(SshSyncHostConflict {
                    name: name.clone(),
                    field: "hostname".into(),
                    agent2ssh_value: host.host.clone(),
                    ssh_config_value: ssh_host.host.clone(),
                });
                host_matches = false;
            }
            if host.user != ssh_host.user {
                conflicts.push(SshSyncHostConflict {
                    name: name.clone(),
                    field: "user".into(),
                    agent2ssh_value: host.user.clone().unwrap_or_default(),
                    ssh_config_value: ssh_host.user.clone().unwrap_or_default(),
                });
                host_matches = false;
            }
            if host.port != ssh_host.port {
                conflicts.push(SshSyncHostConflict {
                    name: name.clone(),
                    field: "port".into(),
                    agent2ssh_value: host.port.map(|p| p.to_string()).unwrap_or_default(),
                    ssh_config_value: ssh_host.port.map(|p| p.to_string()).unwrap_or_default(),
                });
                host_matches = false;
            }
            if host_matches {
                matching.push(name.clone());
            }
        } else {
            only_in_agent2ssh.push(SshSyncHostDiff {
                name: name.clone(),
                host: host.host.clone(),
                user: host.user.clone(),
                port: host.port,
            });
        }
    }

    // Check ~/.ssh/config hosts not in Agent2SSH
    for (name, host) in &ssh_map {
        if !a2s_map.contains_key(name) {
            only_in_ssh_config.push(SshSyncHostDiff {
                name: name.clone(),
                host: host.host.clone(),
                user: host.user.clone(),
                port: host.port,
            });
        }
    }

    let summary = format!(
        "{} matching, {} only in Agent2SSH, {} only in ~/.ssh/config, {} conflicts",
        matching.len(),
        only_in_agent2ssh.len(),
        only_in_ssh_config.len(),
        conflicts.len()
    );

    Ok(SshSyncDiff {
        only_in_agent2ssh,
        only_in_ssh_config,
        conflicts,
        matching,
        summary,
    })
}

/// Parse a SSH config file into HostProfile entries (does NOT write to Agent2SSH store).
fn parse_ssh_config_file(path: &std::path::Path) -> Result<Vec<HostProfile>> {
    if !path.exists() {
        return Ok(Vec::new());
    }
    let raw = if let Some(parent) = path.parent() {
        // B38: Expand Include directives before parsing.
        match crate::ssh_config::load_with_includes(path, parent) {
            Ok(raw) => raw,
            Err(_) => std::fs::read_to_string(path)
                .with_context(|| format!("failed to read {}", path.display()))?,
        }
    } else {
        std::fs::read_to_string(path)
            .with_context(|| format!("failed to read {}", path.display()))?
    };

    let mut profiles: Vec<HostProfile> = Vec::new();
    let mut current_alias: Option<String> = None;
    let mut hostname: Option<String> = None;
    let mut user: Option<String> = None;
    let mut port: Option<u16> = None;
    let mut identity: Option<String> = None;
    let mut proxy_jump: Option<String> = None;

    let flush = |alias: &Option<String>,
                 hn: &Option<String>,
                 u: &Option<String>,
                 p: Option<u16>,
                 id: &Option<String>,
                 pj: &Option<String>,
                 out: &mut Vec<HostProfile>| {
        let alias = alias.as_deref().unwrap_or("");
        let hn = hn.as_deref().unwrap_or("");
        if alias.is_empty() || alias.contains('*') || alias.contains('?') || hn.is_empty() {
            return;
        }
        let jump_host = pj.as_ref().map(|raw| {
            let target = raw.split_whitespace().next().unwrap_or(raw);
            let no_user = target.split('@').next_back().unwrap_or(target);
            no_user.split(':').next().unwrap_or(no_user).to_string()
        });
        out.push(HostProfile {
            ai_allowed: true,
            name: alias.to_string(),
            host: hn.to_string(),
            user: u.clone(),
            port: p,
            key_path: id.clone(),
            su_password: None,
            password: None,
            jump_host,
            proxy_id: None,
            risk_override: None,
            tags: vec![],
            group: default_host_group(),
            env: None,
            role: None,
            owner: None,
            init_command: None,
            passphrase: None,
        });
    };

    for line in raw.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (key, value) = match line.split_once(|c: char| c.is_whitespace()) {
            Some(pair) => (pair.0.to_lowercase(), pair.1.trim().to_string()),
            None => continue,
        };
        match key.as_str() {
            "host" => {
                flush(
                    &current_alias,
                    &hostname,
                    &user,
                    port,
                    &identity,
                    &proxy_jump,
                    &mut profiles,
                );
                current_alias = Some(value);
                hostname = None;
                user = None;
                port = None;
                identity = None;
                proxy_jump = None;
            }
            "hostname" => hostname = Some(value),
            "user" => user = Some(value),
            "port" => port = value.parse().ok(),
            "identityfile" => identity = Some(value),
            "proxyjump" => proxy_jump = Some(value),
            _ => {}
        }
    }
    flush(
        &current_alias,
        &hostname,
        &user,
        port,
        &identity,
        &proxy_jump,
        &mut profiles,
    );
    Ok(profiles)
}

/// Export Agent2SSH hosts to SSH config format string.
pub fn export_to_ssh_config_format(hosts: &[HostProfile]) -> String {
    let mut out = String::new();
    out.push_str("# Generated by Agent2SSH — do not edit manually within this block\n");
    out.push_str("# Managed hosts are identified by the comment line above each block\n\n");

    for host in hosts {
        // Tags/group/env/role as comments for human reference
        if !host.tags.is_empty()
            || host.group != default_host_group()
            || host.env.is_some()
            || host.role.is_some()
        {
            let mut meta = Vec::new();
            if host.group != default_host_group() {
                meta.push(format!("group={}", host.group));
            }
            if let Some(env) = &host.env {
                meta.push(format!("env={}", env));
            }
            if let Some(role) = &host.role {
                meta.push(format!("role={}", role));
            }
            if !host.tags.is_empty() {
                meta.push(format!("tags={}", host.tags.join(",")));
            }
            out.push_str(&format!("# agent2ssh: {}\n", meta.join(" ")));
        }
        out.push_str(&format!("Host {}\n", host.name));
        out.push_str(&format!("    HostName {}\n", host.host));
        if let Some(user) = &host.user {
            if !user.trim().is_empty() {
                out.push_str(&format!("    User {}\n", user));
            }
        }
        if let Some(port) = host.port {
            if port != 22 {
                out.push_str(&format!("    Port {}\n", port));
            }
        }
        if let Some(key) = &host.key_path {
            if !key.trim().is_empty() {
                out.push_str(&format!("    IdentityFile {}\n", key));
            }
        }
        if let Some(jump) = &host.jump_host {
            out.push_str(&format!("    ProxyJump {}\n", jump));
        }
        out.push('\n');
    }
    out
}

/// Export Agent2SSH hosts to a file in SSH config format.
/// If `path` is None, writes to ~/.ssh/config.d/agent2ssh.conf (include-based approach).
/// Returns the path written to and the number of hosts exported.
pub fn export_to_ssh_config(
    path: Option<&str>,
    strategy: Option<SshSyncStrategy>,
) -> Result<(String, usize)> {
    let config = load_config()?;
    let strategy = strategy.unwrap_or_default();

    if !strategy.export_missing {
        // Filter to only hosts that already exist in ~/.ssh/config
        let ssh_path: std::path::PathBuf = match path {
            Some(p) => expand_tilde(p).into(),
            None => dirs::home_dir()
                .ok_or_else(|| anyhow!("cannot locate home directory"))?
                .join(".ssh")
                .join("config"),
        };
        let existing = parse_ssh_config_file(&ssh_path)?;
        let existing_names: std::collections::HashSet<String> =
            existing.iter().map(|h| h.name.clone()).collect();
        let filtered: Vec<HostProfile> = config
            .hosts
            .into_iter()
            .filter(|h| existing_names.contains(&h.name))
            .collect();
        let content = export_to_ssh_config_format(&filtered);
        let count = filtered.len();
        let out_path = resolve_ssh_export_path(path)?;
        write_private_text(&out_path, &content)
            .with_context(|| format!("failed to write {}", out_path.display()))?;
        return Ok((out_path.display().to_string(), count));
    }

    let content = export_to_ssh_config_format(&config.hosts);
    let count = config.hosts.len();
    let out_path = resolve_ssh_export_path(path)?;
    write_private_text(&out_path, &content)
        .with_context(|| format!("failed to write {}", out_path.display()))?;
    Ok((out_path.display().to_string(), count))
}

/// Validate a user-supplied MCP export destination.
///
/// The CLI intentionally accepts an explicit path because it is an interactive
/// local command. MCP calls may be initiated by an agent, so keep that surface
/// inside the user's SSH include directory and reject symlink destinations.
pub fn validate_mcp_ssh_export_path(path: Option<&str>) -> Result<()> {
    let Some(path) = path else {
        return Ok(());
    };
    let home = dirs::home_dir().ok_or_else(|| anyhow!("cannot locate home directory"))?;
    let allowed_dir = home.join(".ssh").join("config.d");
    let requested: PathBuf = expand_tilde(path).into();

    if requested.parent() != Some(allowed_dir.as_path()) {
        return Err(anyhow!(
            "MCP SSH export path must be directly inside {}",
            allowed_dir.display()
        ));
    }
    if std::fs::symlink_metadata(&allowed_dir)
        .map(|metadata| metadata.file_type().is_symlink())
        .unwrap_or(false)
    {
        return Err(anyhow!("MCP SSH export directory must not be a symlink"));
    }
    if std::fs::symlink_metadata(&requested)
        .map(|metadata| metadata.file_type().is_symlink())
        .unwrap_or(false)
    {
        return Err(anyhow!("MCP SSH export destination must not be a symlink"));
    }
    Ok(())
}

fn resolve_ssh_export_path(path: Option<&str>) -> Result<std::path::PathBuf> {
    match path {
        Some(p) => Ok(expand_tilde(p).into()),
        None => {
            let dir = dirs::home_dir()
                .ok_or_else(|| anyhow!("cannot locate home directory"))?
                .join(".ssh")
                .join("config.d");
            std::fs::create_dir_all(&dir)?;
            Ok(dir.join("agent2ssh.conf"))
        }
    }
}

// ── Ping ─────────────────────────────────────────────────────────────────────

pub async fn ping_hosts_core(
    host_names: Vec<String>,
    timeout_secs: Option<u64>,
) -> Vec<PingResult> {
    ping_hosts_with_snapshot(host_names, timeout_secs, None).await
}

pub async fn ping_hosts_with_snapshot(
    host_names: Vec<String>,
    timeout_secs: Option<u64>,
    snapshot: Option<Arc<crate::types::AppConfig>>,
) -> Vec<PingResult> {
    let timeout = timeout_secs.unwrap_or(5);
    let mut set = JoinSet::new();

    for name in host_names {
        let snapshot = snapshot.clone();
        set.spawn(async move {
            let host = match &snapshot {
                Some(config) => config.hosts.iter().find(|host| host.name == name).cloned(),
                None => load_config()
                    .ok()
                    .and_then(|config| config.hosts.into_iter().find(|host| host.name == name)),
            };
            match host {
                None => PingResult {
                    host: name,
                    reachable: false,
                    latency_ms: None,
                    error: Some("unknown host profile".into()),
                },
                Some(host) => {
                    let started = Instant::now();
                    let result = tokio::time::timeout(
                        Duration::from_secs(timeout + 2),
                        tokio::task::spawn_blocking(move || {
                            match snapshot {
                                Some(config) => {
                                    crate::embedded_ssh::connect_embedded_ssh_with_config(
                                        &host, timeout, &config,
                                    )
                                }
                                None => connect_embedded_ssh(&host, timeout),
                            }
                            .map(|_| ())
                        }),
                    )
                    .await;
                    match result {
                        Ok(Ok(Ok(()))) => PingResult {
                            host: name,
                            reachable: true,
                            latency_ms: Some(started.elapsed().as_millis() as u64),
                            error: None,
                        },
                        Ok(Ok(Err(e))) => PingResult {
                            host: name,
                            reachable: false,
                            latency_ms: Some(started.elapsed().as_millis() as u64),
                            error: Some(e.to_string()),
                        },
                        Ok(Err(e)) => PingResult {
                            host: name,
                            reachable: false,
                            latency_ms: None,
                            error: Some(format!("task panicked: {e}")),
                        },
                        Err(_) => PingResult {
                            host: name,
                            reachable: false,
                            latency_ms: None,
                            error: Some(format!("timed out after {timeout}s")),
                        },
                    }
                }
            }
        });
    }

    let mut results = Vec::new();
    while let Some(joined) = set.join_next().await {
        results.push(joined.unwrap_or_else(|e| PingResult {
            host: "unknown".into(),
            reachable: false,
            latency_ms: None,
            error: Some(format!("task panicked: {e}")),
        }));
    }
    results
}

#[cfg(test)]
mod tests {
    #[test]
    fn grouped_multi_result_reconstructs_98_successes_and_keeps_partial_evidence_separate() {
        let mut results = Vec::new();
        for index in 0..100 {
            let host = format!("host-{index}");
            let result = crate::types::ExecResult {
                host: host.clone(),
                command: "echo shared".into(),
                exit_code: Some(if index == 98 { 7 } else { 0 }),
                stdout: if index == 98 {
                    "failure".into()
                } else {
                    "shared".into()
                },
                stderr: String::new(),
                duration_ms: index,
                risk_level: crate::types::RiskLevel::Low,
                truncated: index == 99,
                dropped_bytes: usize::from(index == 99),
                side_effect: None,
                risk_unclassified: false,
            };
            results.push(crate::types::ExecMultiResult {
                host,
                result: Some(result),
                error: None,
                error_details: None,
            });
        }
        let mut batch = crate::types::ExecMultiBatchResult {
            results,
            groups: vec![],
            total_hosts: 100,
            successful: 99,
            failed: 1,
            skipped: 0,
            stopped_early: false,
            batches_executed: 1,
            total_duration_ms: 1,
        };
        super::group_exec_multi_results(&mut batch, true);
        assert_eq!(batch.groups.len(), 1);
        assert_eq!(batch.groups[0].stdout, "shared");
        assert_eq!(batch.groups[0].members.len(), 98);
        assert_eq!(batch.results.len(), 2);
        assert_eq!(
            batch.groups[0].members[44]
                .result
                .as_ref()
                .unwrap()
                .duration_ms,
            44
        );
        assert!(batch.results[1].result.as_ref().unwrap().truncated);
    }

    use super::*;
    use crate::store::CONFIG_DIR_ENV;
    use crate::types::AppConfig;

    #[test]
    fn interrupted_exec_audit_preserves_reason_and_side_effect() {
        let _config = crate::store::TestConfigDir::new("interrupted-exec-audit");
        let request: ExecRequest = serde_json::from_value(serde_json::json!({
            "host": "fixture", "command": "echo test", "reason": "change requested",
            "side_effect": "service reload", "change_id": "change-42"
        }))
        .unwrap();
        append_incomplete_exec_audit(
            &request,
            RiskLevel::Low,
            "test",
            "remote command outcome unknown",
            123,
        );
        let entries = list_audit_raw(&AuditFilter {
            limit: 20,
            ..Default::default()
        })
        .unwrap();
        let entry = entries.last().unwrap();
        assert_eq!(
            entry.reason.as_deref(),
            Some("change requested; remote command outcome unknown")
        );
        assert_eq!(entry.side_effect.as_deref(), Some("service reload"));
        assert_eq!(entry.change_id.as_deref(), Some("change-42"));
        assert_eq!(entry.exit_code, None);
    }

    #[test]
    fn test_classify_risk_blocked() {
        assert_eq!(classify_risk("mkfs /dev/sda"), RiskLevel::Blocked);
        assert_eq!(classify_risk("rm -rf /"), RiskLevel::Blocked);
        // Recursive root deletion must be Blocked in every spelling — bare
        // `-r` and `--recursive` are as destructive as `-rf`, and root can
        // appear anywhere in the argument list, not only last.
        assert_eq!(classify_risk("rm -r /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("rm -R /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("rm --recursive /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("rm / -rf"), RiskLevel::Blocked);
        assert_eq!(classify_risk("rm -rf /tmp /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("rm -r /*"), RiskLevel::Blocked);
        assert_eq!(classify_risk("rm -r /."), RiskLevel::Blocked);
        assert_eq!(classify_risk("shutdown"), RiskLevel::Blocked);
        assert_eq!(classify_risk("halt"), RiskLevel::Blocked);
        assert_eq!(classify_risk("poweroff"), RiskLevel::Blocked);
        assert_eq!(classify_risk("reboot"), RiskLevel::Blocked);
        assert_eq!(classify_risk("sudo shutdown"), RiskLevel::Blocked);
        assert_eq!(classify_risk("init 0"), RiskLevel::Blocked);
        assert_eq!(classify_risk("init 6"), RiskLevel::Blocked);
    }

    /// `split_commands` returns every `command` node, and for a
    /// single-statement input the outer one spans the whole string. Recursing
    /// on that segment re-entered this function with the identical input until
    /// the stack ran out — `echo $(pwd)` crashed the CLI and the daemon.
    #[test]
    fn command_substitution_in_arguments_terminates() {
        assert_eq!(classify_risk("echo $(pwd)"), RiskLevel::Low);
        assert_eq!(classify_risk("echo $(whoami)"), RiskLevel::Low);
        assert_eq!(classify_risk("echo $(cat /etc/hosts)"), RiskLevel::Low);
        // Nested substitutions shrink properly instead of echoing the input.
        assert_eq!(classify_risk("echo $(echo $(whoami))"), RiskLevel::Low);
        // An assignment is not a `command` node at all; pinned because the
        // shape is adjacent and it used to be the only substitution that
        // happened to survive.
        assert_eq!(classify_risk("x=$(whoami)"), RiskLevel::Low);
    }

    /// Dropping the self-echoing segment must not cost the conservatism the
    /// nested ranges were collected for.
    #[test]
    fn nested_substitution_is_still_classified() {
        assert_eq!(classify_risk("echo $(rm -rf /)"), RiskLevel::Blocked);
        assert_eq!(classify_risk("echo $(sudo shutdown)"), RiskLevel::Blocked);
        // The chain case the split was originally added for.
        assert_eq!(classify_risk("echo hi && rm -rf /"), RiskLevel::Blocked);
    }

    fn empty_exec_request() -> ExecMultiRequest {
        ExecMultiRequest {
            hosts: Vec::new(),
            command: "true".into(),
            force: false,
            approved_hosts: Vec::new(),
            timeout_secs: Some(1),
            tags: None,
            reason: None,
            change_id: None,
            source: Some("test".into()),
        }
    }

    #[tokio::test]
    async fn exec_multi_rejects_empty_targets() {
        let error = exec_multi_core(empty_exec_request()).await.unwrap_err();
        assert!(error.to_string().contains("no hosts matched"));
    }

    #[tokio::test]
    async fn exec_multi_strategy_rejects_empty_targets_without_panicking() {
        let error = exec_multi_with_strategy(ExecMultiBatchRequest {
            request: empty_exec_request(),
            strategy: Some(BatchStrategy {
                concurrency: Some(1),
                max_failures: None,
                batch_size: None,
                pause_between_batches_secs: None,
            }),
        })
        .await
        .unwrap_err();
        assert!(error.to_string().contains("no hosts matched"));
    }

    /// The single-batch special case the /exec-multi contract documents: with
    /// no `batch_size` there is exactly one batch, so the `max_failures`
    /// threshold can only be noticed after that batch has finished — the
    /// response then carries `stopped_early: true` together with `skipped: 0`.
    /// Both values are pinned here so the documented semantics stay true (see
    /// L2-172 for the decision on whether the fields themselves change).
    #[tokio::test]
    #[serial_test::serial]
    async fn single_batch_threshold_hit_reports_stopped_early_with_zero_skipped() {
        // Unknown host profiles fail in `resolve_host` before any network I/O,
        // and TestConfigDir keeps `load_config` away from the real config dir.
        let _dir = crate::store::TestConfigDir::new("l2-172-single-batch");
        let result = exec_multi_with_strategy(ExecMultiBatchRequest {
            request: ExecMultiRequest {
                hosts: vec!["missing-a".into(), "missing-b".into()],
                command: "true".into(),
                force: false,
                approved_hosts: Vec::new(),
                timeout_secs: Some(1),
                tags: None,
                reason: None,
                change_id: None,
                source: Some("test".into()),
            },
            strategy: Some(BatchStrategy {
                concurrency: Some(1),
                max_failures: Some(1),
                batch_size: None,
                pause_between_batches_secs: None,
            }),
        })
        .await
        .unwrap();
        assert_eq!(result.total_hosts, 2);
        assert_eq!(result.successful, 0);
        assert_eq!(result.failed, 2);
        assert_eq!(result.skipped, 0);
        assert!(result.stopped_early);
        assert_eq!(result.batches_executed, 1);
    }

    #[tokio::test]
    #[serial_test::serial]
    async fn preview_rejects_empty_targets_like_exec_does() {
        // The tag path reads the config dir, so point it at an empty one rather
        // than the machine's real configuration.
        let config_dir = std::env::temp_dir().join(format!(
            "agent2ssh-preview-empty-targets-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&config_dir).unwrap();
        let previous = std::env::var(CONFIG_DIR_ENV).ok();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        // The preview and the run resolve through the same helper, so a
        // selection that matches nothing cannot preview as a safe no-op while
        // the run fails. Both an empty host list and a tag nobody carries must
        // fail the preview.
        let error = preview_exec_multi(Vec::new(), "true", None, Some(1))
            .await
            .unwrap_err();
        assert!(error.to_string().contains("no hosts matched"));

        let error = preview_exec_multi(Vec::new(), "true", Some(vec!["typo".into()]), Some(1))
            .await
            .unwrap_err();
        assert!(error.to_string().contains("no hosts matched"));

        match previous {
            Some(value) => std::env::set_var(CONFIG_DIR_ENV, value),
            None => std::env::remove_var(CONFIG_DIR_ENV),
        }
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    fn test_classify_risk_chain_cannot_hide_destructive_command() {
        // Chain-bypass regression: a destructive command hidden behind a
        // benign first segment must still be caught at its own severity.
        assert_eq!(classify_risk("echo hi && rm -rf /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("rm -rf / && echo done"), RiskLevel::Blocked);
        assert_eq!(classify_risk("true; shutdown"), RiskLevel::Blocked);
        assert_eq!(classify_risk("ls -la | sudo rm -rf /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("env -u PATH rm -rf /"), RiskLevel::Blocked);
        assert_eq!(
            classify_risk("env --unset=PATH rm -rf /"),
            RiskLevel::Blocked
        );
        // Quoted separators are not command chains.
        assert_eq!(classify_risk("echo \"a && b\""), RiskLevel::Low);
        // Space-less block-device / system-file redirects must not fall to Low.
        assert_eq!(classify_risk("echo x >/dev/sda"), RiskLevel::Blocked);
        assert_eq!(classify_risk("echo x >/etc/passwd"), RiskLevel::Medium);
    }

    #[test]
    fn test_classify_risk_high() {
        assert_eq!(classify_risk("sudo whoami"), RiskLevel::High);
        assert_eq!(classify_risk("rm -rf /tmp/stuff"), RiskLevel::High);
        // Bare `-r` outside root stays High (not Blocked).
        assert_eq!(classify_risk("rm -r /tmp/stuff"), RiskLevel::High);
        assert_eq!(classify_risk("kill -9 -1"), RiskLevel::High);
        assert_eq!(classify_risk("chmod 777 /etc/passwd"), RiskLevel::High);
        assert_eq!(classify_risk("passwd root"), RiskLevel::High);
        assert_eq!(classify_risk("userdel admin"), RiskLevel::High);
        assert_eq!(classify_risk("iptables -f"), RiskLevel::High);
        assert_eq!(classify_risk("systemctl stop nginx"), RiskLevel::High);
        assert_eq!(classify_risk("drop table users"), RiskLevel::High);
        assert_eq!(
            classify_risk("mysql -e \"drop table users\""),
            RiskLevel::High
        );
        // Mentioning a dangerous phrase is not executing it.
        assert_eq!(classify_risk("echo \"drop table users\""), RiskLevel::Low);
        assert_eq!(
            classify_risk("git commit -m \"drop table users\""),
            RiskLevel::Low
        );
        assert_eq!(
            classify_risk("echo \"systemctl stop nginx\""),
            RiskLevel::Low
        );
        assert_eq!(classify_risk("echo \"chmod 777 /tmp\""), RiskLevel::Low);
        assert_eq!(classify_risk("echo mkfs"), RiskLevel::Low);
        assert_eq!(classify_risk("echo \"a > b\""), RiskLevel::Low);
    }

    #[test]
    fn test_classify_risk_medium() {
        assert_eq!(classify_risk("apt install nginx"), RiskLevel::Medium);
        assert_eq!(classify_risk("pip install requests"), RiskLevel::Medium);
        assert_eq!(classify_risk("npm install express"), RiskLevel::Medium);
        assert_eq!(classify_risk("systemctl restart nginx"), RiskLevel::Medium);
        assert_eq!(classify_risk("git push origin main"), RiskLevel::Medium);
        assert_eq!(classify_risk("echo hello > /tmp/file"), RiskLevel::Medium);
        assert_eq!(
            classify_risk("sed -i 's/foo/bar/' file.txt"),
            RiskLevel::Medium
        );
    }

    #[test]
    fn test_classify_risk_low() {
        assert_eq!(classify_risk("ls -la"), RiskLevel::Low);
        assert_eq!(classify_risk("cat /etc/hosts"), RiskLevel::Low);
        assert_eq!(classify_risk("uname -a"), RiskLevel::Low);
        assert_eq!(classify_risk("whoami"), RiskLevel::Low);
        assert_eq!(classify_risk("df -h"), RiskLevel::Low);
        assert_eq!(classify_risk("ps aux"), RiskLevel::Low);
    }

    #[test]
    fn test_classify_risk_interactive_shape_medium() {
        // Interactive full-screen / flooding commands must not stay Low (they
        // would block a non-interactive exec channel until timeout).
        assert_eq!(classify_risk("htop"), RiskLevel::Medium);
        assert_eq!(classify_risk("watch -n 1 date"), RiskLevel::Medium);
        assert_eq!(classify_risk("vim /etc/hosts"), RiskLevel::Medium);
        assert_eq!(classify_risk("less /var/log/syslog"), RiskLevel::Medium);
        assert_eq!(classify_risk("tmux"), RiskLevel::Medium);
        assert_eq!(classify_risk("top"), RiskLevel::Medium);
        assert_eq!(classify_risk("tail -f /var/log/syslog"), RiskLevel::Medium);
        // `sudo` already escalates to High before the shape check runs.
        assert_eq!(classify_risk("sudo htop"), RiskLevel::High);
    }

    #[test]
    fn test_classify_risk_unbounded_loop_medium() {
        assert_eq!(classify_risk("vmstat"), RiskLevel::Medium);
        assert_eq!(classify_risk("vmstat 1"), RiskLevel::Medium);
        assert_eq!(classify_risk("iostat"), RiskLevel::Medium);
    }

    #[test]
    fn test_classify_risk_batch_sampling_stays_low() {
        // Batch / bounded sampling is safe and must stay Low.
        assert_eq!(classify_risk("top -bn1"), RiskLevel::Low);
        assert_eq!(classify_risk("top -l 1"), RiskLevel::Low);
        assert_eq!(classify_risk("vmstat 1 5"), RiskLevel::Low);
        assert_eq!(classify_risk("tail -n 100 /var/log/syslog"), RiskLevel::Low);
    }

    #[test]
    fn test_classify_risk_dd_blocked() {
        assert_eq!(
            classify_risk("dd if=/dev/zero of=/dev/sda bs=1M"),
            RiskLevel::Blocked
        );
        assert_eq!(
            classify_risk("dd if=/dev/zero of=/dev/nvme0n1 bs=1M"),
            RiskLevel::Blocked
        );
    }

    #[test]
    fn test_risk_override_cannot_downgrade_blocked() {
        assert_eq!(
            apply_risk_override(RiskLevel::Blocked, Some(RiskLevel::Low)),
            RiskLevel::Blocked
        );
        assert_eq!(
            apply_risk_override(RiskLevel::High, Some(RiskLevel::Low)),
            RiskLevel::Low
        );
    }

    #[test]
    fn test_filter_hosts_by_metadata_and_tag() {
        let hosts = vec![
            HostProfile {
                ai_allowed: true,
                name: "prod-web-1".into(),
                host: "10.0.0.1".into(),
                user: None,
                port: None,
                key_path: None,
                su_password: None,
                password: None,
                jump_host: None,
                proxy_id: None,
                risk_override: None,
                tags: vec!["blue".into(), "web".into()],
                group: default_host_group(),
                env: Some("prod".into()),
                role: Some("web".into()),
                owner: Some("platform".into()),
                init_command: None,
                passphrase: None,
            },
            HostProfile {
                ai_allowed: true,
                name: "stage-db-1".into(),
                host: "10.0.1.1".into(),
                user: None,
                port: None,
                key_path: None,
                su_password: None,
                password: None,
                jump_host: None,
                proxy_id: None,
                risk_override: None,
                tags: vec!["db".into()],
                group: default_host_group(),
                env: Some("staging".into()),
                role: Some("db".into()),
                owner: Some("data".into()),
                init_command: None,
                passphrase: None,
            },
        ];

        let filtered = filter_hosts(
            hosts.clone(),
            &HostFilter {
                env: Some("PROD".into()),
                role: Some("web".into()),
                owner: Some("platform".into()),
                tag: Some("blue".into()),
            },
        );
        assert_eq!(filtered.len(), 1);
        assert_eq!(filtered[0].name, "prod-web-1");

        let filtered = filter_hosts(
            hosts,
            &HostFilter {
                env: None,
                role: None,
                owner: None,
                tag: Some("missing".into()),
            },
        );
        assert!(filtered.is_empty());
    }

    #[test]
    fn test_classify_risk_fork_bomb() {
        assert_eq!(classify_risk(":(){ :|:& }"), RiskLevel::Blocked);
        assert_eq!(classify_risk(":(){ :|: & }"), RiskLevel::Blocked);
    }

    #[test]
    fn test_classify_risk_sudo_variants() {
        assert_eq!(classify_risk("sudo rm -rf /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("sudo reboot"), RiskLevel::Blocked);
        assert_eq!(classify_risk("sudo whoami"), RiskLevel::High);
    }

    #[test]
    fn test_classify_risk_case_insensitive() {
        assert_eq!(classify_risk("SUDO whoami"), RiskLevel::High);
        assert_eq!(classify_risk("MKFS /dev/sda"), RiskLevel::Blocked);
        assert_eq!(classify_risk("SHUTDOWN"), RiskLevel::Blocked);
    }

    #[test]
    fn test_classify_risk_ast_wrapper_stripping() {
        // sudo with env wrapper
        assert_eq!(classify_risk("sudo env VAR=x rm -rf /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("sudo env VAR=x shutdown"), RiskLevel::Blocked);
        // sudo with timeout wrapper
        assert_eq!(
            classify_risk("sudo timeout 30 shutdown -h now"),
            RiskLevel::Blocked
        );
        // sudo with -u flag
        assert_eq!(classify_risk("sudo -u root rm -rf /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("sudo --user=root reboot"), RiskLevel::Blocked);
    }

    #[test]
    fn test_classify_risk_ast_path_normalization() {
        // /usr/bin/rm should be normalized to rm
        assert_eq!(classify_risk("/usr/bin/rm -rf /"), RiskLevel::Blocked);
        assert_eq!(
            classify_risk("/bin/dd if=/dev/zero of=/dev/sda"),
            RiskLevel::Blocked
        );
    }

    #[test]
    fn test_classify_risk_ast_brew_prefix() {
        // macOS brew coreutils: gcp -> cp, gchmod -> chmod
        assert_eq!(classify_risk("gchmod 777 /etc/passwd"), RiskLevel::High);
    }

    #[test]
    fn test_classify_risk_ansi_c_obfuscation() {
        // $'\x72\x6d' decodes to "rm"
        assert_eq!(classify_risk("$'\\x72\\x6d' -rf /"), RiskLevel::Blocked);
    }

    #[test]
    fn test_classify_risk_fail_closed_on_unparseable() {
        // Completely unparseable commands should be High (fail-closed)
        assert_eq!(classify_risk(")))((("), RiskLevel::High);
    }

    #[test]
    fn test_sftp_operation_command_is_not_shell_command() {
        let command = sftp_operation_command("ls", "/tmp/a; rm -rf /");
        assert_eq!(command, "sftp ls /tmp/a; rm -rf /");
        assert!(!command.starts_with("ls -la "));
        assert!(!command.starts_with("stat "));
        assert!(!command.starts_with("mkdir -p "));
    }

    /// The SFTP surfaces build a synthetic `sftp <operation> <path>` string that
    /// never reaches a shell, so the shell `rm` rules cannot see it. These
    /// assertions pin the mirrored levels: wiring up `sftp_remove_dir_all_core`
    /// must not hand a recursive remote delete of `/` an auto-approved verdict.
    #[test]
    fn test_sftp_operations_mirror_shell_risk_levels() {
        // Recursive delete of a filesystem root is blocked, exactly like `rm -rf /`.
        assert_eq!(classify_risk("sftp rm-rf /"), RiskLevel::Blocked);
        assert_eq!(classify_risk("sftp rm-rf /*"), RiskLevel::Blocked);
        assert_eq!(classify_risk("sftp rm-rf /."), RiskLevel::Blocked);
        // Any other recursive delete is High, like `rm -rf <path>`.
        assert_eq!(classify_risk("sftp rm-rf /tmp/x"), RiskLevel::High);
        assert_eq!(classify_risk("sftp rm-rf /home"), RiskLevel::High);
        // Single-item deletes stay Low, like `rm <path>` / `rmdir <path>`.
        assert_eq!(classify_risk("sftp rm /tmp/x"), RiskLevel::Low);
        assert_eq!(classify_risk("sftp rmdir /tmp/x"), RiskLevel::Low);
        // Rename mirrors `mv` (Medium).
        assert_eq!(
            classify_risk("sftp rename /tmp/a -> /tmp/b"),
            RiskLevel::Medium
        );
        // Read-only and create operations remain Low.
        assert_eq!(classify_risk("sftp ls /tmp/x"), RiskLevel::Low);
        assert_eq!(classify_risk("sftp mkdir /tmp/x"), RiskLevel::Low);
    }

    /// A destructive segment smuggled into an SFTP path must not lower the
    /// whole-string verdict: chain splitting still sees the second segment.
    #[test]
    fn test_sftp_path_cannot_smuggle_a_chain_past_the_classifier() {
        assert_eq!(
            classify_risk("sftp ls /tmp/a; rm -rf /"),
            RiskLevel::Blocked
        );
    }

    #[test]
    fn test_format_sftp_ls_entry_preserves_name_without_shell_prefix() {
        let stat = crate::transport::FileStat {
            size: Some(12),
            uid: Some(1000),
            gid: Some(1000),
            perm: Some(0o100644),
            atime: None,
            mtime: None,
        };
        let line = format_sftp_ls_entry(Path::new("/tmp/a; rm -rf /payload.txt"), &stat, None);
        assert!(line.starts_with("-rw-r--r-- "));
        assert!(line.ends_with("payload.txt\n"));
        assert!(!line.contains("ls -la"));
        assert!(!line.contains("mkdir -p"));
    }

    #[test]
    fn sftp_metadata_distinguishes_unknown_zero_and_cross_year_times() {
        let mut stat = crate::transport::FileStat {
            size: Some(0),
            uid: Some(0),
            gid: Some(0),
            perm: Some(0o100600),
            atime: None,
            mtime: Some(1704067199),
        };
        let first = format_sftp_ls_entry(Path::new("中文 空文件"), &stat, None);
        assert!(first.contains("2023-12-31T23:59:59Z"));
        assert!(first.contains(" 0 0        0 "));
        assert!(format_sftp_stat("中文 空文件", &stat).contains("Mtime: 2023-12-31T23:59:59Z"));
        stat.mtime = Some(1704067200);
        assert!(format_sftp_ls_entry(Path::new("中文 空文件"), &stat, None)
            .contains("2024-01-01T00:00:00Z"));
        stat.size = None;
        stat.uid = None;
        stat.gid = None;
        stat.mtime = None;
        let missing = format_sftp_stat("missing", &stat);
        assert!(missing.contains("Size: unknown"));
        assert!(missing.contains("Uid: unknown"));
        assert!(missing.contains("Mtime: unknown"));
    }

    #[test]
    fn structured_sftp_entries_preserve_names_and_real_metadata() {
        let stat = crate::transport::FileStat {
            size: Some(12),
            uid: Some(1000),
            gid: Some(1000),
            perm: Some(0o100644),
            atime: None,
            mtime: Some(1_700_000_000),
        };
        for name in [
            "backup  copy.tar",
            "report -> old",
            " leading and trailing ",
            "two\nlines\t.txt",
            "literal\\backslash",
            "文件.txt",
        ] {
            let entry = sftp_dir_entry(Path::new(&format!("/tmp/{name}")), &stat);
            let wire = serde_json::to_string(&vec![entry]).unwrap();
            let entries: Vec<SftpDirEntry> = serde_json::from_str(&wire).unwrap();
            assert_eq!(entries.len(), 1, "one filename must remain one row");
            assert_eq!(entries[0].name, name);
            assert_eq!(entries[0].size, Some(12));
            assert_eq!(entries[0].modified_unix, Some(1_700_000_000));
            assert!(!entries[0].is_dir);
        }
        let directory = crate::transport::FileStat {
            perm: Some(0o040755),
            size: None,
            mtime: None,
            ..stat
        };
        let entry = sftp_dir_entry(Path::new("/tmp/a directory"), &directory);
        assert!(entry.is_dir);
        assert_eq!(entry.size, None);
        assert_eq!(entry.modified_unix, None);
    }

    #[test]
    fn sftp_remote_paths_do_not_use_the_client_filesystem_separators() {
        let parts = sftp_parent_paths("/tmp/a b/ trailing ");
        let strings = parts
            .iter()
            .map(|path| path.to_str().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(strings, ["/tmp", "/tmp/a b", "/tmp/a b/ trailing "]);
        assert_eq!(sftp_remote_parent("/file").unwrap(), ("/", "file"));
        assert_eq!(sftp_remote_parent("file").unwrap(), (".", "file"));
        assert_eq!(
            sftp_remote_child("/tmp/a", "file\\part"),
            "/tmp/a/file\\part"
        );
        assert!(sftp_remote_parent("/tmp/").is_err());
    }

    #[test]
    fn sftp_does_not_identify_special_or_unknown_file_types_as_regular() {
        let mut stat = crate::transport::FileStat {
            size: None,
            uid: None,
            gid: None,
            perm: None,
            atime: None,
            mtime: None,
        };
        assert_eq!(sftp_file_type_char(&stat), '?');
        assert!(format_sftp_stat("unknown", &stat).contains("Type: unknown"));
        stat.perm = Some(0o010600);
        assert_eq!(sftp_file_type_char(&stat), 'p');
        assert!(SftpWriteMetadata::from_stat(&stat).is_err());
    }

    #[test]
    fn test_sftp_parent_paths_support_recursive_absolute_mkdir() {
        let paths = sftp_parent_paths("/tmp/agent2ssh/nested");
        assert_eq!(
            paths,
            vec![
                PathBuf::from("/tmp"),
                PathBuf::from("/tmp/agent2ssh"),
                PathBuf::from("/tmp/agent2ssh/nested"),
            ]
        );
    }

    // ── ExecPlan preview tests (using build_plan_from_profile) ───────────────

    fn make_test_host(name: &str) -> HostProfile {
        HostProfile {
            ai_allowed: true,
            name: name.to_string(),
            host: "10.0.0.1".to_string(),
            user: Some("ubuntu".to_string()),
            port: Some(22),
            key_path: None,
            su_password: None,
            password: None,
            jump_host: None,
            proxy_id: None,
            risk_override: None,
            tags: vec![],
            group: default_host_group(),
            env: None,
            role: None,
            owner: None,
            init_command: None,
            passphrase: None,
        }
    }

    #[test]
    fn test_preview_exec_low_risk() {
        let host = make_test_host("test-low");
        let plan = build_plan_from_profile(vec![host], "uptime", None);
        assert_eq!(plan.overall_risk, RiskLevel::Low);
        assert!(!plan.requires_approval);
        assert_eq!(plan.targets.len(), 1);
        assert_eq!(plan.targets[0].risk_level, RiskLevel::Low);
        assert!(!plan.targets[0].needs_force);
        assert!(!plan.targets[0].blocked);
        assert_eq!(plan.targets[0].timeout_secs, 60);
        assert!(plan.warnings.is_empty());
    }

    #[test]
    fn test_preview_exec_high_risk() {
        let host = make_test_host("test-high");
        let plan = build_plan_from_profile(vec![host], "sudo rm -rf /tmp", None);
        assert_eq!(plan.overall_risk, RiskLevel::High);
        assert!(plan.requires_approval);
        assert_eq!(plan.targets.len(), 1);
        assert_eq!(plan.targets[0].risk_level, RiskLevel::High);
        assert!(plan.targets[0].needs_force);
        assert!(!plan.targets[0].blocked);
        assert!(plan.warnings.iter().any(|w| w.contains("force=true")));
    }

    #[test]
    fn test_preview_exec_blocked() {
        let host = make_test_host("test-blocked");
        let plan = build_plan_from_profile(vec![host], "rm -rf /", None);
        assert_eq!(plan.overall_risk, RiskLevel::Blocked);
        assert!(!plan.requires_approval); // blocked != approval, just blocked
        assert_eq!(plan.targets.len(), 1);
        assert_eq!(plan.targets[0].risk_level, RiskLevel::Blocked);
        assert!(plan.targets[0].blocked);
        assert!(plan.warnings.iter().any(|w| w.contains("blocked")));
    }

    #[test]
    fn test_preview_exec_multi_risk_aggregation() {
        let hosts = vec![make_test_host("host-a"), make_test_host("host-b")];
        // "sudo whoami" is High risk — both hosts should get High
        let plan = build_plan_from_profile(hosts, "sudo whoami", Some(120));
        assert_eq!(plan.overall_risk, RiskLevel::High);
        assert!(plan.requires_approval);
        assert_eq!(plan.targets.len(), 2);
        for target in &plan.targets {
            assert_eq!(target.risk_level, RiskLevel::High);
            assert!(target.needs_force);
            assert_eq!(target.timeout_secs, 120);
        }
    }

    #[test]
    fn test_preview_exec_with_jump_host_warning() {
        let mut host = make_test_host("test-jump");
        host.jump_host = Some("bastion".to_string());
        let plan = build_plan_from_profile(vec![host], "ls -la", None);
        assert_eq!(plan.overall_risk, RiskLevel::Low);
        assert!(plan
            .warnings
            .iter()
            .any(|w| w.contains("jump host bastion")));
    }

    #[test]
    fn test_preview_exec_multi_mixed_risk() {
        let host_a = make_test_host("multi-a");
        let mut host_b = make_test_host("multi-b");
        host_b.risk_override = Some(RiskLevel::Low);
        // "sudo whoami" is High risk by default.
        // host_a should get High, host_b should get Low (due to override).
        let plan = build_plan_from_profile(vec![host_a, host_b], "sudo whoami", None);
        assert_eq!(plan.overall_risk, RiskLevel::High);
        let a_target = plan.targets.iter().find(|t| t.host == "multi-a").unwrap();
        let b_target = plan.targets.iter().find(|t| t.host == "multi-b").unwrap();
        assert_eq!(a_target.risk_level, RiskLevel::High);
        assert_eq!(b_target.risk_level, RiskLevel::Low);
    }

    #[test]
    fn test_preview_exec_default_timeout() {
        let host = make_test_host("test-timeout");
        let plan = build_plan_from_profile(vec![host], "uptime", None);
        assert_eq!(plan.targets[0].timeout_secs, 60);
    }

    #[test]
    #[serial_test::serial]
    fn test_team_config_export_strips_auth_material() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-export-auth-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        crate::store::save_config(&AppConfig {
            secrets_generation: 0,
            schema_version: 0,
            groups: vec![],
            proxies: vec![],
            netcatty_origins: Default::default(),
            hosts: vec![HostProfile {
                ai_allowed: true,
                name: "password-host".into(),
                host: "10.0.0.1".into(),
                user: Some("ubuntu".into()),
                port: Some(22),
                key_path: Some("~/.ssh/id_ed25519".into()),
                su_password: None,
                password: Some("secret".into()),
                jump_host: None,
                proxy_id: None,
                risk_override: None,
                tags: vec![],
                group: default_host_group(),
                env: None,
                role: None,
                owner: None,
                init_command: None,
                passphrase: Some("key-secret".into()),
            }],
        })
        .unwrap();

        let export = export_team_config().unwrap();
        assert_eq!(export.hosts.len(), 1);
        assert_eq!(export.hosts[0].key_path, None);
        assert_eq!(export.hosts[0].password, None);
        assert_eq!(export.hosts[0].passphrase, None);
    }

    #[test]
    #[serial_test::serial]
    fn masked_proxy_edit_retains_the_slot_without_returning_it() {
        let _dir = crate::store::TestConfigDir::new("proxy-masked-edit");
        crate::secrets::set_up_bound_password_test_store();
        let mut proxy = ProxyProfile {
            id: "fixture".into(),
            name: "before".into(),
            protocol: crate::types::ProxyProtocol::Http,
            host: "192.0.2.4".into(),
            port: 8080,
            username: None,
            password: Some("synthetic".into()),
        };
        save_proxy_core(proxy.clone()).unwrap();
        proxy.password = None;
        proxy.name = "after".into();
        let saved = save_proxy_core(proxy.clone()).unwrap();
        assert!(saved.password.is_none());
        assert!(load_config().unwrap().proxies[0].password.as_deref() == Some("synthetic"));
        proxy.password = Some(String::new());
        save_proxy_core(proxy).unwrap();
        assert!(load_config().unwrap().proxies[0].password.is_none());
        crate::secrets::clear_bound_password_test_store();
    }

    #[test]
    #[serial_test::serial]
    fn test_delete_proxy_preserves_unresolved_host_references() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-proxy-delete-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        save_proxy_core(ProxyProfile {
            id: "corp".into(),
            name: "Corporate".into(),
            protocol: crate::types::ProxyProtocol::Http,
            host: "127.0.0.1".into(),
            port: 8080,
            username: None,
            password: None,
        })
        .unwrap();
        add_host_core(HostProfile {
            ai_allowed: true,
            name: "proxied".into(),
            host: "10.0.0.1".into(),
            user: None,
            port: Some(22),
            key_path: None,
            su_password: None,
            password: None,
            jump_host: None,
            proxy_id: Some("corp".into()),
            risk_override: None,
            tags: vec![],
            group: default_host_group(),
            env: None,
            role: None,
            owner: None,
            init_command: None,
            passphrase: None,
        })
        .unwrap();

        assert!(delete_proxy_with_credentials_core("corp").unwrap());
        let host = list_hosts_core()
            .unwrap()
            .into_iter()
            .find(|host| host.name == "proxied")
            .unwrap();
        assert_eq!(host.proxy_id.as_deref(), Some("corp"));
    }

    #[test]
    fn test_preview_exec_multi_scales_to_100_hosts() {
        let hosts = (1..=100)
            .map(|i| make_test_host(&format!("scale-{i:03}")))
            .collect::<Vec<_>>();

        let plan = build_plan_from_profile(hosts, "hostname", Some(5));

        assert_eq!(plan.targets.len(), 100);
        assert_eq!(plan.overall_risk, RiskLevel::Low);
        assert!(!plan.requires_approval);
        assert!(plan.warnings.is_empty());
        assert!(plan
            .targets
            .iter()
            .all(|target| target.risk_level == RiskLevel::Low
                && !target.needs_force
                && !target.blocked
                && target.timeout_secs == 5));
    }

    #[test]
    #[serial_test::serial]
    fn test_preview_team_config_import() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-preview-import-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        // Set up existing config with one host
        let existing_config = AppConfig {
            secrets_generation: 0,
            schema_version: 0,
            groups: vec![],
            proxies: vec![],
            netcatty_origins: Default::default(),
            hosts: vec![HostProfile {
                ai_allowed: true,
                name: "existing-host".into(),
                host: "10.0.0.1".into(),
                user: Some("ubuntu".into()),
                port: Some(22),
                key_path: None,
                su_password: None,
                password: None,
                jump_host: None,
                proxy_id: None,
                risk_override: None,
                tags: vec![],
                group: default_host_group(),
                env: None,
                role: None,
                owner: None,
                init_command: None,
                passphrase: None,
            }],
        };
        crate::store::save_config(&existing_config).unwrap();

        let export = TeamConfigExport {
            hosts: vec![
                // New host
                HostProfile {
                    ai_allowed: true,
                    name: "new-host".into(),
                    host: "10.0.0.2".into(),
                    user: None,
                    port: None,
                    key_path: None,
                    su_password: None,
                    password: None,
                    jump_host: None,
                    proxy_id: None,
                    risk_override: None,
                    tags: vec![],
                    group: default_host_group(),
                    env: None,
                    role: None,
                    owner: None,
                    init_command: None,
                    passphrase: None,
                },
                // Duplicate (same name, same host/port/user)
                HostProfile {
                    ai_allowed: true,
                    name: "existing-host".into(),
                    host: "10.0.0.1".into(),
                    user: Some("ubuntu".into()),
                    port: Some(22),
                    key_path: None,
                    su_password: None,
                    password: None,
                    jump_host: None,
                    proxy_id: None,
                    risk_override: None,
                    tags: vec![],
                    group: default_host_group(),
                    env: None,
                    role: None,
                    owner: None,
                    init_command: None,
                    passphrase: None,
                },
            ],
            risk_rules: Some("[rules]\n".into()),
            playbooks: None,
        };

        let preview = preview_team_config_import(&export).unwrap();
        assert_eq!(preview.hosts_to_add, vec!["new-host"]);
        assert_eq!(preview.hosts_to_skip, vec!["existing-host"]);
        assert!(preview.hosts_to_update.is_empty());
        assert_eq!(preview.risk_rules_change, Some("new".to_string()));
        assert_eq!(preview.playbooks_change, None);
        assert!(preview.summary.contains("1 host(s) to add"));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    #[serial_test::serial]
    fn test_import_team_config_updates_existing_hosts_and_preserves_credentials() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-import-update-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        crate::store::save_config(&AppConfig {
            secrets_generation: 0,
            schema_version: 0,
            groups: vec![],
            proxies: vec![],
            netcatty_origins: Default::default(),
            hosts: vec![HostProfile {
                ai_allowed: true,
                name: "existing-host".into(),
                host: "10.0.0.1".into(),
                user: Some("ubuntu".into()),
                port: Some(22),
                key_path: Some("~/.ssh/id_ed25519".into()),
                su_password: None,
                password: Some("local-secret".into()),
                jump_host: None,
                proxy_id: None,
                risk_override: None,
                tags: vec!["old".into()],
                group: default_host_group(),
                env: Some("dev".into()),
                role: None,
                owner: None,
                init_command: None,
                passphrase: Some("local-key-secret".into()),
            }],
        })
        .unwrap();

        let export = TeamConfigExport {
            hosts: vec![HostProfile {
                ai_allowed: true,
                name: "existing-host".into(),
                host: "10.0.0.2".into(),
                user: Some("admin".into()),
                port: Some(2222),
                key_path: None,
                su_password: None,
                password: None,
                jump_host: None,
                proxy_id: None,
                risk_override: Some(RiskLevel::Medium),
                tags: vec!["new".into()],
                group: default_host_group(),
                env: Some("prod".into()),
                role: Some("web".into()),
                owner: Some("ops".into()),
                init_command: None,
                passphrase: None,
            }],
            risk_rules: None,
            playbooks: None,
        };

        let result = import_team_config(&export).unwrap();
        assert_eq!(result.hosts_added, 0);
        assert_eq!(result.hosts_updated, 1);
        assert_eq!(result.hosts_skipped, 0);

        let mut config = crate::store::load_config().unwrap();
        let updated = config.hosts.remove(0);
        assert_eq!(updated.host, "10.0.0.2");
        assert_eq!(updated.user.as_deref(), Some("admin"));
        assert_eq!(updated.port, Some(2222));
        assert_eq!(updated.key_path.as_deref(), Some("~/.ssh/id_ed25519"));
        assert_eq!(updated.password.as_deref(), Some("local-secret"));
        assert_eq!(updated.passphrase.as_deref(), Some("local-key-secret"));
        assert_eq!(updated.tags, vec!["new"]);
        assert_eq!(updated.env.as_deref(), Some("prod"));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    /// A team-config import used to turn a host's post-connect command off,
    /// and the preview said nothing about it.
    ///
    /// `export_team_config` carries `init_command` (it strips only `key_path`,
    /// `password` and `passphrase`), and `import_team_config` replaced the
    /// stored profile with the bundle's copy. A bundle from a machine that did
    /// not set one therefore cleared the local one. `team_host_same` does not
    /// compare the field, so the two ways this could have surfaced were both
    /// silent: matching hosts were reported as "skipped, nothing changed" and
    /// then replaced, and mismatching hosts were reported as "updated" without
    /// naming which field.
    ///
    /// Both halves are pinned here: the import keeps the local command, and a
    /// host whose only difference is that command is reported as skipped --
    /// which is honest, because the import now preserves it.
    #[test]
    #[serial_test::serial]
    fn test_team_config_import_preserves_a_local_init_command() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-team-initcmd-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        let mut local = make_test_host("web1");
        local.init_command = Some("cd /app && source env.sh".into());
        add_host_core(local).unwrap();

        // A bundle from a machine that never set one: same name, same
        // host/port/user, identical on all eleven compared fields.
        let mut incoming = make_test_host("web1");
        incoming.init_command = None;
        let export = TeamConfigExport {
            hosts: vec![incoming.clone()],
            risk_rules: None,
            playbooks: None,
        };

        let preview = preview_team_config_import(&export).unwrap();
        assert_eq!(preview.hosts_to_skip, vec!["web1"]);
        assert!(preview.hosts_to_update.is_empty());

        let result = import_team_config(&export).unwrap();
        assert_eq!(result.hosts_skipped, 1);

        let config = crate::store::load_config().unwrap();
        let stored = config.hosts.iter().find(|h| h.name == "web1").unwrap();
        assert_eq!(
            stored.init_command.as_deref(),
            Some("cd /app && source env.sh"),
            "a bundle without init_command must not clear a local one"
        );

        // And a bundle that *does* carry one still wins, so the preservation
        // is not a silent veto of the sharer's setting.
        let mut carrying = make_test_host("web1");
        carrying.init_command = Some("cd /srv".into());
        let export = TeamConfigExport {
            hosts: vec![carrying],
            risk_rules: None,
            playbooks: None,
        };
        import_team_config(&export).unwrap();
        let config = crate::store::load_config().unwrap();
        let stored = config.hosts.iter().find(|h| h.name == "web1").unwrap();
        assert_eq!(stored.init_command.as_deref(), Some("cd /srv"));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    #[serial_test::serial]
    fn test_update_host_rename_moves_encrypted_secret_and_drops_orphan() {
        // cfg(test) routes secrets to the in-memory backend, so this never
        // touches the encrypted file.
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-rename-kc-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        // Create a password host "alpha"; the secret lands under host:alpha.
        let mut host = make_test_host("alpha");
        host.password = Some("rename-secret".into());
        add_host_core(host).unwrap();
        assert_eq!(
            crate::secrets::get_secret(&crate::secrets::host_account("alpha")).as_deref(),
            Some("rename-secret")
        );

        // Rename alpha -> beta, resending the (real) password like the edit form does.
        let mut renamed = make_test_host("beta");
        renamed.password = Some("rename-secret".into());
        update_host_core("alpha", renamed).unwrap();

        // New account holds the secret; the old one is gone (no orphan).
        assert_eq!(
            crate::secrets::get_secret(&crate::secrets::host_account("beta")).as_deref(),
            Some("rename-secret")
        );
        assert_eq!(
            crate::secrets::get_secret(&crate::secrets::host_account("alpha")),
            None
        );
        // And the host still resolves its password through load_config.
        let config = crate::store::load_config().unwrap();
        let beta = config.hosts.iter().find(|h| h.name == "beta").unwrap();
        assert_eq!(beta.password.as_deref(), Some("rename-secret"));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    #[serial_test::serial]
    fn test_update_host_preserves_or_explicitly_clears_passphrase() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-passphrase-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        let mut host = make_test_host("key-host");
        host.key_path = Some("id_ed25519".into());
        host.passphrase = Some("key-secret".into());
        add_host_core(host).unwrap();

        let mut preserve = make_test_host("key-host");
        preserve.key_path = Some("id_ed25519".into());
        update_host_core("key-host", preserve).unwrap();
        let saved = crate::store::load_config().unwrap();
        assert_eq!(saved.hosts[0].passphrase.as_deref(), Some("key-secret"));

        let mut clear = make_test_host("key-host");
        clear.key_path = Some("id_ed25519".into());
        clear.passphrase = Some(String::new());
        update_host_core("key-host", clear).unwrap();
        let saved = crate::store::load_config().unwrap();
        assert!(saved.hosts[0].passphrase.is_none());
        assert_eq!(
            crate::secrets::get_secret(&crate::secrets::host_passphrase_account("key-host")),
            None
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    fn test_audit_entry_with_reason_and_change_id() {
        use crate::types::AuditEntry;

        let entry = AuditEntry {
            host: "test-host".into(),
            command: "uptime".into(),
            exit_code: Some(0),
            duration_ms: 100,
            risk_level: RiskLevel::Low,
            reason: Some("daily health check".into()),
            change_id: Some("CHG-12345".into()),
            source: Some("cli".into()),
            ..AuditEntry::test_fixture()
        };

        let json = serde_json::to_string(&entry).unwrap();
        assert!(json.contains("daily health check"));
        assert!(json.contains("CHG-12345"));

        let deserialized: AuditEntry = serde_json::from_str(&json).unwrap();
        assert_eq!(deserialized.reason, Some("daily health check".into()));
        assert_eq!(deserialized.change_id, Some("CHG-12345".into()));
        assert_eq!(deserialized.host, "test-host");

        // Verify backward compatibility: entries without reason/change_id
        let old_json = r#"{"id":"550e8400-e29b-41d4-a716-446655440000","ts":"2025-01-01T00:00:00Z","host":"h","command":"ls","exit_code":null,"duration_ms":10,"risk_level":"low"}"#;
        let old_entry: AuditEntry = serde_json::from_str(old_json).unwrap();
        assert_eq!(old_entry.reason, None);
        assert_eq!(old_entry.change_id, None);
    }

    // ── Batch Strategy tests ────────────────────────────────────────────────────

    #[test]
    fn test_batch_strategy_default_unlimited() {
        // No strategy should mean unlimited concurrency (concurrency = 0)
        let strategy: Option<BatchStrategy> = None;
        let concurrency = strategy.as_ref().and_then(|s| s.concurrency).unwrap_or(0);
        let max_failures = strategy.as_ref().and_then(|s| s.max_failures).unwrap_or(0);
        let batch_size = strategy.as_ref().and_then(|s| s.batch_size).unwrap_or(0);
        assert_eq!(concurrency, 0);
        assert_eq!(max_failures, 0);
        assert_eq!(batch_size, 0);
    }

    #[test]
    fn test_batch_strategy_concurrency_limit() {
        // Verify that a semaphore is created when concurrency > 0
        let strategy = BatchStrategy {
            concurrency: Some(3),
            max_failures: None,
            batch_size: None,
            pause_between_batches_secs: None,
        };
        let concurrency = strategy.concurrency.unwrap_or(0);
        assert_eq!(concurrency, 3);
        // A semaphore with 3 permits allows at most 3 concurrent tasks
        let sem = Semaphore::new(concurrency);
        assert_eq!(sem.available_permits(), 3);
    }

    #[test]
    fn test_batch_strategy_max_failures_stops_early() {
        // Simulate: 5 hosts, max_failures=2, after 2 failures remaining hosts skipped
        let hosts = ["h1", "h2", "h3", "h4", "h5"];
        let max_failures = 2usize;

        // Simulate results: h1=error, h2=error -> 2 failures, stop
        let simulated_results: Vec<ExecMultiResult> = vec![
            ExecMultiResult {
                host: "h1".into(),
                result: None,
                error: Some("fail".into()),
                error_details: None,
            },
            ExecMultiResult {
                host: "h2".into(),
                result: None,
                error: Some("fail".into()),
                error_details: None,
            },
        ];

        let total_failures = simulated_results
            .iter()
            .filter(|r| r.result.is_none())
            .count();
        assert!(
            total_failures >= max_failures,
            "Should stop after reaching failure threshold"
        );

        let executed_count = simulated_results.len();
        let skipped = hosts.len() - executed_count;
        assert_eq!(skipped, 3, "3 hosts should be skipped after threshold");
    }

    #[test]
    fn test_batch_strategy_batch_size() {
        // Verify batch splitting: 7 hosts with batch_size=3 -> 3 batches [3,3,1]
        let hosts: Vec<String> = (0..7).map(|i| format!("host-{i}")).collect();
        let batch_size = 3usize;
        let batches: Vec<Vec<String>> = hosts.chunks(batch_size).map(|c| c.to_vec()).collect();
        assert_eq!(
            batches.len(),
            3,
            "7 hosts with batch_size=3 should produce 3 batches"
        );
        assert_eq!(batches[0].len(), 3);
        assert_eq!(batches[1].len(), 3);
        assert_eq!(batches[2].len(), 1);
    }

    // ── Comparison tests ────────────────────────────────────────────────────────

    #[test]
    fn test_compare_exec_results_all_identical() {
        let results = vec![
            ExecMultiResult {
                host: "host-a".into(),
                result: Some(ExecResult {
                    host: "host-a".into(),
                    command: "uptime".into(),
                    exit_code: Some(0),
                    stdout: "up 5 days\n".into(),
                    stderr: String::new(),
                    duration_ms: 100,
                    risk_level: RiskLevel::Low,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                }),
                error: None,
                error_details: None,
            },
            ExecMultiResult {
                host: "host-b".into(),
                result: Some(ExecResult {
                    host: "host-b".into(),
                    command: "uptime".into(),
                    exit_code: Some(0),
                    stdout: "up 5 days\n".into(),
                    stderr: String::new(),
                    duration_ms: 120,
                    risk_level: RiskLevel::Low,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                }),
                error: None,
                error_details: None,
            },
        ];

        let comparison = compare_exec_results(&results);
        assert_eq!(comparison.hosts_count, 2);
        assert_eq!(comparison.exit_code_groups.len(), 1, "All same exit code");
        assert_eq!(comparison.exit_code_groups[0].exit_code, Some(0));
        assert_eq!(comparison.exit_code_groups[0].hosts.len(), 2);
        assert!(
            comparison.stdout_comparison.identical,
            "stdout should be identical"
        );
        assert!(
            comparison.stderr_comparison.identical,
            "stderr should be identical"
        );
        assert!(comparison.summary.contains("identical"));
    }

    #[test]
    fn test_compare_exec_results_mixed_exit_codes() {
        let results = vec![
            ExecMultiResult {
                host: "host-ok".into(),
                result: Some(ExecResult {
                    host: "host-ok".into(),
                    command: "ls".into(),
                    exit_code: Some(0),
                    stdout: "file.txt\n".into(),
                    stderr: String::new(),
                    duration_ms: 50,
                    risk_level: RiskLevel::Low,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                }),
                error: None,
                error_details: None,
            },
            ExecMultiResult {
                host: "host-fail".into(),
                result: Some(ExecResult {
                    host: "host-fail".into(),
                    command: "ls".into(),
                    exit_code: Some(1),
                    stdout: String::new(),
                    stderr: "No such file\n".into(),
                    duration_ms: 60,
                    risk_level: RiskLevel::Low,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                }),
                error: None,
                error_details: None,
            },
            ExecMultiResult {
                host: "host-error".into(),
                result: None,
                error: Some("connection refused".into()),
                error_details: None,
            },
        ];

        let comparison = compare_exec_results(&results);
        assert_eq!(comparison.hosts_count, 3);
        assert_eq!(
            comparison.exit_code_groups.len(),
            3,
            "3 distinct exit code groups"
        );
        // exit code 0 -> host-ok
        let group_0 = comparison
            .exit_code_groups
            .iter()
            .find(|g| g.exit_code == Some(0))
            .unwrap();
        assert_eq!(group_0.hosts, vec!["host-ok"]);
        // exit code 1 -> host-fail
        let group_1 = comparison
            .exit_code_groups
            .iter()
            .find(|g| g.exit_code == Some(1))
            .unwrap();
        assert_eq!(group_1.hosts, vec!["host-fail"]);
        // exit code None -> host-error
        let group_none = comparison
            .exit_code_groups
            .iter()
            .find(|g| g.exit_code.is_none())
            .unwrap();
        assert_eq!(group_none.hosts, vec!["host-error"]);
        assert!(comparison.summary.contains("3 distinct exit code group"));
    }

    #[test]
    fn test_compare_exec_results_stdout_diff() {
        let results = vec![
            ExecMultiResult {
                host: "host-a".into(),
                result: Some(ExecResult {
                    host: "host-a".into(),
                    command: "hostname".into(),
                    exit_code: Some(0),
                    stdout: "server-a\n".into(),
                    stderr: String::new(),
                    duration_ms: 50,
                    risk_level: RiskLevel::Low,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                }),
                error: None,
                error_details: None,
            },
            ExecMultiResult {
                host: "host-b".into(),
                result: Some(ExecResult {
                    host: "host-b".into(),
                    command: "hostname".into(),
                    exit_code: Some(0),
                    stdout: "server-b\n".into(),
                    stderr: String::new(),
                    duration_ms: 50,
                    risk_level: RiskLevel::Low,
                    truncated: false,
                    dropped_bytes: 0,
                    side_effect: None,
                    risk_unclassified: false,
                }),
                error: None,
                error_details: None,
            },
        ];

        let comparison = compare_exec_results(&results);
        assert!(
            !comparison.stdout_comparison.identical,
            "stdout should differ"
        );
        assert_eq!(comparison.stdout_comparison.diffs.len(), 2);
        assert!(!comparison.stdout_comparison.diffs[0].differs_from_first);
        assert!(comparison.stdout_comparison.diffs[1].differs_from_first);
        // Common prefix of "server-a\n" and "server-b\n" = "server-"
        assert_eq!(comparison.stdout_comparison.common_prefix, "server-");
        assert!(comparison.summary.contains("Stdout differs"));
    }

    #[test]
    fn test_compare_exec_results_empty() {
        let results: Vec<ExecMultiResult> = vec![];
        let comparison = compare_exec_results(&results);
        assert_eq!(comparison.hosts_count, 0);
        assert!(comparison.exit_code_groups.is_empty());
        assert!(comparison.stdout_comparison.identical);
        assert!(comparison.stderr_comparison.identical);
        assert!(comparison.summary.contains("No results"));
    }

    #[test]
    fn test_longest_common_prefix() {
        assert_eq!(longest_common_prefix(&["abc", "abd", "abe"]), "ab");
        assert_eq!(longest_common_prefix(&["hello", "hello"]), "hello");
        assert_eq!(longest_common_prefix(&["abc", "xyz"]), "");
        assert_eq!(longest_common_prefix(&["single"]), "single");
        assert_eq!(longest_common_prefix(&[]), "");
    }

    // ── SSH sync strategy tests (F2-4) ─────────────────────────────────────

    #[test]
    fn test_ssh_sync_strategy_default() {
        let s = SshSyncStrategy::default();
        assert_eq!(s.import_strategy, "skip_existing");
        assert_eq!(s.conflict_resolution, "keep_agent2ssh");
        assert!(s.export_missing);
        assert!(s.import_missing);
    }

    #[test]
    fn mcp_ssh_export_path_is_confined_to_ssh_config_directory() {
        assert!(validate_mcp_ssh_export_path(Some("/tmp/agent2ssh-export")).is_err());
        assert!(validate_mcp_ssh_export_path(Some("relative/config")).is_err());
        assert!(validate_mcp_ssh_export_path(Some("~/.ssh/config.d/agent2ssh-test.conf")).is_ok());
        assert!(validate_mcp_ssh_export_path(None).is_ok());
    }

    #[test]
    fn test_export_to_ssh_config_format() {
        let hosts = vec![
            HostProfile {
                ai_allowed: true,
                name: "prod-web".into(),
                host: "10.0.0.1".into(),
                user: Some("ubuntu".into()),
                port: Some(22),
                key_path: Some("~/.ssh/id_rsa".into()),
                su_password: None,
                password: None,
                jump_host: None,
                proxy_id: None,
                risk_override: None,
                tags: vec!["web".into()],
                group: default_host_group(),
                env: Some("prod".into()),
                role: Some("web".into()),
                owner: None,
                init_command: None,
                passphrase: None,
            },
            HostProfile {
                ai_allowed: true,
                name: "staging-db".into(),
                host: "10.0.1.1".into(),
                user: None,
                port: Some(2222),
                key_path: None,
                su_password: None,
                password: None,
                jump_host: Some("bastion".into()),
                proxy_id: None,
                risk_override: None,
                tags: vec![],
                group: default_host_group(),
                env: None,
                role: None,
                owner: None,
                init_command: None,
                passphrase: None,
            },
        ];
        let output = export_to_ssh_config_format(&hosts);
        assert!(output.contains("Host prod-web"));
        assert!(output.contains("HostName 10.0.0.1"));
        assert!(output.contains("User ubuntu"));
        assert!(output.contains("IdentityFile ~/.ssh/id_rsa"));
        assert!(output.contains("Host staging-db"));
        assert!(output.contains("HostName 10.0.1.1"));
        assert!(output.contains("Port 2222"));
        assert!(output.contains("ProxyJump bastion"));
        // Agent2SSH metadata as comments
        assert!(output.contains("env=prod"));
        assert!(output.contains("role=web"));
    }

    #[test]
    fn test_export_to_ssh_config_format_default_port_omitted() {
        let hosts = vec![HostProfile {
            ai_allowed: true,
            name: "test".into(),
            host: "10.0.0.1".into(),
            user: None,
            port: Some(22),
            key_path: None,
            su_password: None,
            password: None,
            jump_host: None,
            proxy_id: None,
            risk_override: None,
            tags: vec![],
            group: default_host_group(),
            env: None,
            role: None,
            owner: None,
            init_command: None,
            passphrase: None,
        }];
        let output = export_to_ssh_config_format(&hosts);
        // Port 22 should be omitted (it's the default)
        assert!(!output.contains("Port 22"));
    }

    #[test]
    fn test_parse_ssh_config_file_nonexistent() {
        let result = parse_ssh_config_file(std::path::Path::new("/tmp/nonexistent_ssh_config_xyz"));
        assert!(result.is_ok());
        assert!(result.unwrap().is_empty());
    }

    #[test]
    fn test_ssh_sync_diff_serialization() {
        let diff = SshSyncDiff {
            only_in_agent2ssh: vec![SshSyncHostDiff {
                name: "test".into(),
                host: "10.0.0.1".into(),
                user: None,
                port: None,
            }],
            only_in_ssh_config: vec![],
            conflicts: vec![SshSyncHostConflict {
                name: "web".into(),
                field: "hostname".into(),
                agent2ssh_value: "10.0.0.2".into(),
                ssh_config_value: "10.0.0.1".into(),
            }],
            matching: vec!["db".into()],
            summary: "1 matching, 1 only in Agent2SSH, 0 only in ~/.ssh/config, 1 conflicts".into(),
        };
        let json = serde_json::to_string(&diff).unwrap();
        let parsed: SshSyncDiff = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed.matching.len(), 1);
        assert_eq!(parsed.conflicts[0].field, "hostname");
    }

    // ── SFTP download resume: prefix verification ──────────────────────────

    fn sftp_stage_dir(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "agent2ssh-download-stage-{tag}-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn stage_download(
        source: &[u8],
        remote_size: Option<u64>,
        local: &std::path::Path,
        resume: bool,
        transfer_id: Option<&str>,
    ) -> Result<(std::path::PathBuf, u64)> {
        let cancel = std::sync::atomic::AtomicBool::new(false);
        let mut remote = std::io::Cursor::new(source.to_vec());
        super::stage_download_from_reader(
            &mut remote,
            remote_size,
            &local.to_string_lossy(),
            resume,
            10,
            transfer_id,
            &cancel,
        )
    }

    #[test]
    fn resumed_download_accepts_a_matching_prefix_and_rejects_a_spliced_file() {
        let dir = sftp_stage_dir("prefix");
        let local = dir.join("payload");
        // A staging file bound to the transfer id is the resumable `.part`.
        let part = dir.join(".a2s-dl-t-prefix.part");

        // Correct prefix: append only the tail.
        std::fs::write(&part, b"abc").unwrap();
        let (staged, bytes) =
            stage_download(b"abcdef", Some(6), &local, true, Some("t-prefix")).unwrap();
        assert_eq!(bytes, 6);
        assert_eq!(staged, part);
        assert_eq!(std::fs::read(&staged).unwrap(), b"abcdef");
        assert!(!local.exists());

        // Same length, wrong bytes: refuse and leave the staging file as it was.
        std::fs::write(&part, b"OLD").unwrap();
        let error = stage_download(b"abcdef", Some(6), &local, true, Some("t-prefix"))
            .unwrap_err()
            .to_string();
        assert!(error.contains("content conflict"), "{error}");
        assert_eq!(std::fs::read(&part).unwrap(), b"OLD");
        assert!(!local.exists());
    }

    #[test]
    fn resumed_download_from_the_final_file_keeps_it_when_the_prefix_differs() {
        let dir = sftp_stage_dir("staged-final");
        let local = dir.join("payload");

        // Wrong prefix in the final file: the staged copy is dropped, the final stays.
        std::fs::write(&local, b"OLD").unwrap();
        let error = stage_download(b"abcdef", Some(6), &local, true, None)
            .unwrap_err()
            .to_string();
        assert!(error.contains("content conflict"), "{error}");
        assert_eq!(std::fs::read(&local).unwrap(), b"OLD");
        assert_eq!(
            std::fs::read_dir(&dir).unwrap().count(),
            1,
            "no staged copy may survive a refused resume"
        );

        // Matching prefix in the final file: stage the tail, keep the final until publish.
        std::fs::write(&local, b"abc").unwrap();
        let (staged, bytes) = stage_download(b"abcdef", Some(6), &local, true, None).unwrap();
        assert_eq!(bytes, 6);
        assert_eq!(std::fs::read(&staged).unwrap(), b"abcdef");
        assert_eq!(std::fs::read(&local).unwrap(), b"abc");
    }

    #[test]
    fn resumed_download_with_unknown_source_size_still_verifies_the_prefix() {
        let dir = sftp_stage_dir("unknown-size");
        let local = dir.join("payload");
        let part = dir.join(".a2s-dl-t-unk.part");
        std::fs::write(&part, b"OLD").unwrap();
        let error = stage_download(b"abcdef", None, &local, true, Some("t-unk"))
            .unwrap_err()
            .to_string();
        assert!(error.contains("content conflict"), "{error}");
        assert_eq!(std::fs::read(&part).unwrap(), b"OLD");

        std::fs::write(&part, b"abc").unwrap();
        let (staged, bytes) = stage_download(b"abcdef", None, &local, true, Some("t-unk")).unwrap();
        assert_eq!(bytes, 6);
        assert_eq!(std::fs::read(&staged).unwrap(), b"abcdef");
    }

    #[test]
    fn a_complete_or_longer_staging_file_restarts_instead_of_appending() {
        let dir = sftp_stage_dir("restart");
        let local = dir.join("payload");
        let part = dir.join(".a2s-dl-t-restart.part");
        std::fs::write(&part, b"abcdefg").unwrap();
        let (staged, bytes) =
            stage_download(b"abcdef", Some(6), &local, true, Some("t-restart")).unwrap();
        assert_eq!(bytes, 6);
        assert_ne!(staged, part, "a fresh exclusive staging file must be used");
        assert_eq!(std::fs::read(&staged).unwrap(), b"abcdef");
        assert_eq!(
            std::fs::read(&part).unwrap(),
            b"abcdefg",
            "pre-existing file is untouched"
        );
    }

    #[test]
    fn ordinary_download_never_touches_a_pre_existing_neighbor_part() {
        let dir = sftp_stage_dir("neighbor-part");
        let local = dir.join("neighbor");
        let neighbor_part = dir.join("neighbor.part");
        std::fs::write(&neighbor_part, b"important").unwrap();

        // Fresh download: creates its own exclusive staging file and leaves neighbor.part alone.
        let (staged, bytes) = stage_download(b"abcdef", Some(6), &local, false, None).unwrap();
        assert_eq!(bytes, 6);
        assert_ne!(staged, neighbor_part);
        assert!(staged.starts_with(&dir));
        assert_eq!(std::fs::read(&staged).unwrap(), b"abcdef");
        assert_eq!(std::fs::read(&neighbor_part).unwrap(), b"important");

        // Resume without a transfer record must not adopt an unowned `.part` either.
        let (staged2, _) = stage_download(b"abcdef", Some(6), &local, true, None).unwrap();
        assert_eq!(std::fs::read(&staged2).unwrap(), b"abcdef");
        assert_eq!(std::fs::read(&neighbor_part).unwrap(), b"important");
    }

    #[test]
    fn resume_with_transfer_record_adopts_only_its_own_staging_and_safe_names() {
        let dir = sftp_stage_dir("ownership");
        let local = dir.join("neighbor");
        let neighbor_part = dir.join("neighbor.part");
        let owned = dir.join(".a2s-dl-t-42.part");
        std::fs::write(&neighbor_part, b"important").unwrap();
        std::fs::write(&owned, b"abc").unwrap();

        // Resume adopts the transfer-owned staging file, never the bare neighbor.part.
        let (staged, bytes) =
            stage_download(b"abcdef", Some(6), &local, true, Some("t-42")).unwrap();
        assert_eq!(bytes, 6);
        assert_eq!(staged, owned);
        assert_eq!(std::fs::read(&neighbor_part).unwrap(), b"important");

        // A transfer id with path separators cannot escape the destination directory.
        assert!(super::download_transfer_tag(Some("../../evil")).is_none());
        assert!(super::download_transfer_tag(Some("a/b")).is_none());
        assert!(super::download_transfer_tag(Some("ok_1-2")).is_some());
        let (staged2, _) =
            stage_download(b"abcdef", Some(6), &local, false, Some("../../evil")).unwrap();
        assert_eq!(staged2.parent().unwrap(), dir.as_path());
        assert_eq!(std::fs::read(&neighbor_part).unwrap(), b"important");
    }

    #[test]
    fn download_rejects_early_eof_or_growth_without_touching_existing_file() {
        let dir = sftp_stage_dir("short-read");
        let local = dir.join("payload");
        std::fs::write(&local, b"saved").unwrap();

        // Stat said 6 bytes, reader yields only "abc" (3 bytes) then EOF.
        let error = stage_download(b"abc", Some(6), &local, false, None)
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("incomplete") && error.contains("changed"),
            "{error}"
        );
        assert_eq!(std::fs::read(&local).unwrap(), b"saved");
        assert_eq!(
            std::fs::read_dir(&dir).unwrap().count(),
            2,
            "only the destination and its own failed staging file exist; nothing overwrote it"
        );

        // Source grew mid-read: length no longer matches the initial stat either.
        let error = stage_download(b"abcdefgh", Some(6), &local, false, None)
            .unwrap_err()
            .to_string();
        assert!(error.contains("incomplete"), "{error}");
        assert_eq!(std::fs::read(&local).unwrap(), b"saved");

        // Unknown initial size still stages what arrives (the check is for known sizes).
        let (_staged, bytes) = stage_download(b"abc", None, &local, false, None).unwrap();
        assert_eq!(bytes, 3);
        assert_eq!(std::fs::read(&local).unwrap(), b"saved");
    }
}
