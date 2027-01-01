//! Local snapshots, configuration templates and historical manifest recognition.
//! All WebDAV networking and publishing lives in webdav_v2.
use crate::host_context::identity::portable;
use crate::store::{
    config_dir, ensure_config_dir, hosts_file_lock, restrict_file_to_owner, write_private_bytes,
};
use anyhow::{anyhow, Context, Result};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs,
    path::{Path, PathBuf},
};
const SYNC_VERSION_FILE: &str = "sync_version.json";
const BACKUP_DIR: &str = "backups";
/// Files that are safe and useful to move across machines.
///
/// This intentionally excludes local SSH trust state, daemon tokens, audit/log
/// data, private SSH keys, remote daemon token registries, and — by explicit
/// product decision — the credential and local-only state files
/// `secrets.enc`, `snippets.json`, and `approval_policies.toml`.
///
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
#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::CONFIG_DIR_ENV;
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

    #[serial_test::serial]
    #[test]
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
