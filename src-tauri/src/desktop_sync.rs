//! Validation and recovery of the desktop's encrypted JSON snapshot format.
use crate::{
    host_context::identity::portable,
    store::{config_dir, hosts_file_lock, write_private_bytes},
    webdav_sync::{create_backup_unlocked, rollback_backup_unlocked, SYNCABLE_FILES},
};
use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, fs, path::Path};

pub const MAX_BACKUP_BYTES: usize = 20 * 1024 * 1024;

#[derive(Deserialize, Serialize)]
pub struct Snapshot {
    version: u32,
    #[serde(rename = "exportedAt")]
    exported_at: String,
    files: Vec<SnapshotFile>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BackupComparison {
    local_only: Vec<String>,
    remote_only: Vec<String>,
    changed: Vec<String>,
    profiles: usize,
    memories: usize,
}

#[derive(Deserialize, Serialize)]
struct SnapshotFile {
    path: String,
    content: String,
    bytes: u64,
}

impl Drop for SnapshotFile {
    fn drop(&mut self) {
        zeroize::Zeroize::zeroize(&mut self.content);
    }
}

pub fn decode(password: &str, encrypted: &[u8]) -> Result<Snapshot> {
    if encrypted.len() > MAX_BACKUP_BYTES {
        bail!("cloud backup exceeds the 20 MiB limit");
    }
    let plaintext = zeroize::Zeroizing::new(crate::backup_crypto::decrypt_backup(
        password.as_bytes(),
        encrypted,
    )?);
    let snapshot: Snapshot =
        serde_json::from_slice(&plaintext).context("invalid desktop backup JSON")?;
    snapshot.validate()?;
    Ok(snapshot)
}

impl Snapshot {
    /// Migration verifies portable context against the confirmed historical
    /// login accounts before projecting it into the logical catalog.
    pub(crate) fn decode_history(
        password: &str,
        encrypted: &[u8],
    ) -> Result<Self, crate::webdav_v2::contract::ContractError> {
        use crate::webdav_v2::contract::ContractError as Error;
        if encrypted.len() > MAX_BACKUP_BYTES {
            return Err(Error::PackageTooLarge);
        }
        if encrypted.starts_with(crate::webdav_v2::contract::ENVELOPE_MAGIC) {
            return Err(Error::UnsupportedSchema);
        }
        if !crate::backup_crypto::is_encrypted_backup(encrypted) {
            return Err(Error::InvalidPackage);
        }
        let plaintext = zeroize::Zeroizing::new(
            crate::backup_crypto::decrypt_backup(password.as_bytes(), encrypted)
                .map_err(|_| Error::AuthenticationFailed)?,
        );
        let snapshot: Self =
            serde_json::from_slice(&plaintext).map_err(|_| Error::InvalidPackage)?;
        if snapshot.version != 1 {
            return Err(Error::UnsupportedSchema);
        }
        snapshot
            .validate_files()
            .map_err(|_| Error::InvalidPackage)?;
        Ok(snapshot)
    }

    pub(crate) fn from_history_files(
        exported_at: chrono::DateTime<chrono::Utc>,
        files: Vec<(String, zeroize::Zeroizing<Vec<u8>>)>,
    ) -> Result<Self> {
        let snapshot = Self {
            version: 1,
            exported_at: exported_at.to_rfc3339(),
            files: files
                .into_iter()
                .map(|(path, mut bytes)| {
                    Ok(SnapshotFile {
                        bytes: bytes.len() as u64,
                        path,
                        content: String::from_utf8(std::mem::take(&mut *bytes)).map_err(
                            |error| {
                                let mut bytes = error.into_bytes();
                                zeroize::Zeroize::zeroize(&mut bytes);
                                anyhow!("legacy backup file is not UTF-8")
                            },
                        )?,
                    })
                })
                .collect::<Result<_>>()?,
        };
        snapshot.validate_files()?;
        Ok(snapshot)
    }

    pub(crate) fn files(&self) -> impl Iterator<Item = (&str, &[u8])> {
        self.files
            .iter()
            .map(|file| (file.path.as_str(), file.content.as_bytes()))
    }

    pub(crate) fn exported_at(&self) -> Result<chrono::DateTime<chrono::Utc>> {
        Ok(chrono::DateTime::parse_from_rfc3339(&self.exported_at)?.to_utc())
    }

    pub(crate) fn capture() -> Result<Self> {
        let snapshot = Self::capture_for_comparison()?;
        if snapshot.files.is_empty() {
            bail!("no Agent2SSH configuration files are available to sync");
        }
        Ok(snapshot)
    }

    /// An empty installation is a valid left side of a migration preview.
    pub(crate) fn capture_for_comparison() -> Result<Self> {
        let _guard = hosts_file_lock()?;
        let contents = crate::webdav_sync::capture_unlocked(MAX_BACKUP_BYTES)?;
        let files = contents
            .into_iter()
            .map(|(path, data)| {
                Ok(SnapshotFile {
                    bytes: data.len() as u64,
                    content: String::from_utf8(data)?,
                    path,
                })
            })
            .collect::<Result<_>>()?;
        Ok(Self {
            version: 1,
            exported_at: chrono::Utc::now().to_rfc3339(),
            files,
        })
    }

    pub(crate) fn encode(&self) -> Result<Vec<u8>> {
        let bytes = serde_json::to_vec_pretty(self)?;
        if bytes.len() > MAX_BACKUP_BYTES {
            bail!("cloud backup exceeds the 20 MiB limit");
        }
        Ok(bytes)
    }

    pub(crate) fn context(&self) -> Result<Option<portable::Document>> {
        portable::decode_files(
            self.files
                .iter()
                .map(|f| (f.path.as_str(), f.content.as_bytes())),
        )
    }

    pub(crate) fn replace_context(&mut self, doc: &portable::Document) -> Result<()> {
        let file = self
            .files
            .iter_mut()
            .find(|f| f.path == portable::FILE)
            .context("missing host context")?;
        let content = serde_json::to_string(doc)?;
        file.bytes = content.len() as u64;
        file.content = content;
        self.context()?;
        Ok(())
    }

    pub(crate) fn digest(&self, include_context: bool) -> String {
        let mut files = Vec::new();
        for file in &self.files {
            if !include_context && file.path == portable::FILE {
                continue;
            }
            files.push(crate::webdav_sync::WebDavSyncFile {
                path: file.path.clone(),
                bytes: file.bytes,
                sha256: crate::store_commit::sha256_bytes(file.content.as_bytes()),
            });
        }
        crate::webdav_sync::portable_config_digest(&files)
    }

    pub(crate) fn compare_with(&self, remote: &Snapshot) -> Result<BackupComparison> {
        let (profiles, memories) =
            portable::difference_counts(self.context()?.as_ref(), remote.context()?.as_ref());
        let mut diff = BackupComparison {
            local_only: vec![],
            remote_only: vec![],
            changed: vec![],
            profiles,
            memories,
        };
        for file in &self.files {
            match remote.files.iter().find(|other| other.path == file.path) {
                None => diff.local_only.push(file.path.clone()),
                Some(other) if file.content != other.content => {
                    diff.changed.push(file.path.clone())
                }
                _ => {}
            }
        }
        for file in &remote.files {
            if !self.files.iter().any(|other| other.path == file.path) {
                diff.remote_only.push(file.path.clone());
            }
        }
        Ok(diff)
    }

    pub(crate) fn validate(&self) -> Result<()> {
        self.validate_files()?;
        self.context()?;
        Ok(())
    }

    fn validate_files(&self) -> Result<()> {
        if self.version != 1 {
            bail!("unsupported desktop backup version: {}", self.version);
        }
        chrono::DateTime::parse_from_rfc3339(&self.exported_at)
            .context("invalid backup timestamp")?;
        if self.files.is_empty() {
            bail!("desktop backup contains no configuration files");
        }
        let mut names = HashSet::new();
        for file in &self.files {
            if (file.path != portable::FILE && !SYNCABLE_FILES.contains(&file.path.as_str()))
                || !names.insert(&file.path)
            {
                bail!("unsupported or duplicate backup file: {}", file.path);
            }
            if file.bytes != file.content.len() as u64 {
                bail!("backup file size mismatch: {}", file.path);
            }
            if file.path.ends_with(".json") {
                let _: serde_json::Value = serde_json::from_str(&file.content)
                    .with_context(|| format!("invalid JSON in {}", file.path))?;
                if file.path == "hosts.json" {
                    crate::store::host_privilege::parse_disk_config(file.content.as_bytes())
                        .context("invalid host profiles in backup")?;
                }
            } else {
                let _: toml::Value = toml::from_str(&file.content)
                    .with_context(|| format!("invalid TOML in {}", file.path))?;
            }
        }
        Ok(())
    }

    pub fn file_count(&self) -> usize {
        self.files.len()
    }

    /// Returns the undo snapshot id. Failures after the first write roll back
    /// through the same local snapshot mechanism exposed by the desktop.
    pub fn restore(&self) -> Result<String> {
        self.restore_checked(None)
    }

    pub(crate) fn restore_checked(&self, expected: Option<&str>) -> Result<String> {
        // Phase 0: a cloud restore writes hosts.json directly. Hold the same
        // `.hosts.lock` as `save_config` for the *whole* attempt, including the
        // rollback, so no host edit can interleave with the multi-file write.
        let _guard = hosts_file_lock()?;
        if let Some(expected) = expected {
            let contents = crate::webdav_sync::capture_unlocked(usize::MAX)?;
            let current = crate::webdav_sync::portable_config_digest(
                &crate::webdav_sync::manifest(&contents),
            );
            if expected != current {
                bail!("sync conflict: local changes arrived while downloading the backup");
            }
        }
        self.restore_with(write_private_bytes)
    }

    fn restore_with(&self, mut write: impl FnMut(&Path, &[u8]) -> Result<()>) -> Result<String> {
        self.validate()?;
        let dir = config_dir()?;
        let scope: Vec<_> = SYNCABLE_FILES
            .iter()
            .copied()
            .chain(std::iter::once("sync_version.json"))
            .collect();
        for name in &scope {
            match fs::symlink_metadata(dir.join(name)) {
                Ok(meta) if !meta.file_type().is_file() => {
                    bail!("cannot restore over non-regular configuration file: {name}")
                }
                Ok(meta) if meta.permissions().readonly() => {
                    bail!("cannot restore read-only configuration file: {name}")
                }
                Ok(_) => (),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
                Err(e) => return Err(e.into()),
            }
        }
        // Phase 2 C: verify tagged references before the backup or any write.
        if let Some(file) = self.files.iter().find(|f| f.path == "hosts.json") {
            crate::config_pair::guard_restore(
                file.content.as_bytes(),
                "restore desktop cloud snapshot",
            )?;
        }
        let backup = create_backup_unlocked(Some("pre-cloud-restore"))?;
        let id = backup
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| anyhow!("invalid recovery snapshot id"))?
            .to_owned();
        let context = self.context()?;
        let old_hosts = fs::read(dir.join("hosts.json")).ok();
        let hosts = self
            .files
            .iter()
            .find(|f| f.path == "hosts.json")
            .map(|f| f.content.as_bytes());
        let applied = (|| -> Result<()> {
            for file in &self.files {
                if file.path == portable::FILE {
                    continue;
                }
                write(&dir.join(&file.path), file.content.as_bytes())?;
            }
            for name in &scope {
                if !self.files.iter().any(|f| f.path == *name) && dir.join(name).exists() {
                    fs::remove_file(dir.join(name))?;
                }
            }
            if let Some(doc) = context.as_ref() {
                portable::apply(doc, true)?;
            } else if old_hosts.as_deref() != hosts {
                portable::reconcile_legacy(old_hosts.as_deref())?;
            }
            crate::store::refresh_resolved_credentials();
            Ok(())
        })();
        if let Err(error) = applied {
            return match rollback_backup_unlocked(&backup,&dir) {
                Ok(_) => Err(anyhow!("cloud restore failed; previous configuration restored: {error:#}")),
                Err(rollback) => Err(anyhow!("cloud restore failed: {error:#}; rollback failed: {rollback:#}; recovery snapshot: {id}")),
            };
        }
        Ok(id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn snapshot(files: &[(&str, &str)]) -> Snapshot {
        serde_json::from_value(serde_json::json!({"version":1,"exportedAt":"2026-10-23T00:00:00Z","files":files.iter().map(|(path, content)|serde_json::json!({"path":path,"content":content,"bytes":content.len()})).collect::<Vec<_>>()})).unwrap()
    }

    #[test]
    fn comparison_reports_direction_without_returning_contents() {
        let local = snapshot(&[("policy.toml", "local-marker"), ("anomaly.toml", "a")]);
        let remote = snapshot(&[("policy.toml", "peer-marker"), ("playbooks.toml", "b")]);
        let diff = local.compare_with(&remote).unwrap();
        assert_eq!(diff.local_only, ["anomaly.toml"]);
        assert_eq!(diff.remote_only, ["playbooks.toml"]);
        assert_eq!(diff.changed, ["policy.toml"]);
        assert!(!serde_json::to_string(&diff).unwrap().contains("marker"));
        assert!(local.compare_with(&local).unwrap().changed.is_empty());
    }

    #[test]
    fn restore_replaces_the_portable_set_and_has_an_undo_snapshot() {
        let dir = crate::store::TestConfigDir::new("cloud-restore-undo");
        fs::write(dir.join("policy.toml"), "mode = 'old'").unwrap();
        fs::write(dir.join("anomaly.toml"), "enabled = true").unwrap();
        fs::write(dir.join("sync_version.json"), "{}").unwrap();
        fs::write(dir.join("secrets.enc"), "local-vault").unwrap();
        fs::write(dir.join("known_hosts.json"), "trust").unwrap();
        fs::create_dir_all(dir.join("keys")).unwrap();
        fs::write(dir.join("keys/private"), "key").unwrap();
        let id = snapshot(&[("policy.toml", "mode = 'new'")])
            .restore()
            .unwrap();
        assert_eq!(
            fs::read_to_string(dir.join("policy.toml")).unwrap(),
            "mode = 'new'"
        );
        assert!(!dir.join("anomaly.toml").exists());
        assert!(!dir.join("sync_version.json").exists());
        assert_eq!(
            fs::read_to_string(dir.join("secrets.enc")).unwrap(),
            "local-vault"
        );
        assert_eq!(
            fs::read_to_string(dir.join("known_hosts.json")).unwrap(),
            "trust"
        );
        assert_eq!(fs::read_to_string(dir.join("keys/private")).unwrap(), "key");
        crate::webdav_sync::restore_config_snapshot(&id).unwrap();
        assert_eq!(
            fs::read_to_string(dir.join("policy.toml")).unwrap(),
            "mode = 'old'"
        );
        assert!(dir.join("anomaly.toml").exists());
    }

    #[test]
    fn invalid_snapshots_do_not_touch_local_configuration() {
        let dir = crate::store::TestConfigDir::new("cloud-invalid");
        fs::write(dir.join("policy.toml"), "old").unwrap();
        for files in [
            vec![],
            vec![("../outside", "x")],
            vec![("secrets.enc", "x")],
            vec![("policy.toml", "invalid = [")],
            vec![("hosts.json", "{\"hosts\":false}")],
            vec![("policy.toml", "x=1"), ("policy.toml", "x=2")],
        ] {
            assert!(snapshot(&files).restore().is_err());
            assert_eq!(fs::read_to_string(dir.join("policy.toml")).unwrap(), "old");
        }
        let mut bad = snapshot(&[("policy.toml", "x=1")]);
        bad.files[0].bytes += 1;
        assert!(bad.restore().is_err());
        bad.version = 999;
        assert!(bad.restore().is_err());
    }

    #[test]
    fn a_partial_write_failure_rolls_back_all_configuration() {
        let dir = crate::store::TestConfigDir::new("cloud-rollback");
        fs::write(dir.join("policy.toml"), "mode = 'old'").unwrap();
        fs::write(dir.join("anomaly.toml"), "enabled = false").unwrap();
        let mut calls = 0;
        let error = snapshot(&[
            ("policy.toml", "mode = 'new'"),
            ("execution_limits.toml", "max_concurrent = 2"),
        ])
        .restore_with(|path, bytes| {
            calls += 1;
            if calls == 2 {
                bail!("injected disk failure");
            }
            write_private_bytes(path, bytes)
        })
        .unwrap_err();
        assert!(error
            .to_string()
            .contains("previous configuration restored"));
        assert_eq!(
            fs::read_to_string(dir.join("policy.toml")).unwrap(),
            "mode = 'old'"
        );
        assert_eq!(
            fs::read_to_string(dir.join("anomaly.toml")).unwrap(),
            "enabled = false"
        );
        assert!(!dir.join("execution_limits.toml").exists());
    }

    #[test]
    fn legacy_backups_preserve_only_proven_bindings_and_context_is_checked_before_write() {
        use crate::host_context::{
            identity::{initialize, LocalBindings},
            profile::LocalProfiles,
            BindingResolver, PrivilegePatch, PrivilegeState, ProfileChange, ProfileStore,
        };
        let dir = crate::store::TestConfigDir::new("webdav-context-binding");
        let path = dir.join("hosts.json");
        fs::write(
            &path,
            r#"{"hosts":[{"name":"a","host":"192.0.2.2","user":"alice"}]}"#,
        )
        .unwrap();
        initialize().unwrap();
        let store = LocalProfiles::default();
        let target = store.target("a").unwrap();
        let known = store
            .merge_profile(
                &target,
                ProfileChange::Manual(PrivilegePatch {
                    sudo: Some(PrivilegeState::Available),
                    su: None,
                }),
            )
            .unwrap();
        let before = fs::read(&path).unwrap();
        let mut malformed = Snapshot::capture().unwrap();
        let hosts = malformed
            .files
            .iter_mut()
            .find(|f| f.path == "hosts.json")
            .unwrap();
        hosts.content = hosts.content.replace("alice", "other");
        assert!(malformed
            .restore()
            .unwrap_err()
            .to_string()
            .contains("route mismatch"));
        assert_eq!(fs::read(&path).unwrap(), before);
        assert_eq!(store.read_profile(&target.connection).unwrap(), known);
        let mut original: serde_json::Value = serde_json::from_slice(&before).unwrap();
        original["hosts"][0]["role"] = "new role".into();
        snapshot(&[("hosts.json", &original.to_string())])
            .restore()
            .unwrap();
        let refreshed = LocalBindings.resolve_binding("a").unwrap();
        assert_eq!(refreshed.connection_id, target.connection.connection_id);
        assert_ne!(refreshed.binding, target.connection.binding);
        assert_eq!(store.read_profile(&refreshed).unwrap(), known);
        original["hosts"][0]["user"] = "bob".into();
        snapshot(&[("hosts.json", &original.to_string())])
            .restore()
            .unwrap();
        assert!(store.read_profile(&refreshed).is_err());
        initialize().unwrap();
        let fresh = LocalBindings.resolve_binding("a").unwrap();
        assert_ne!(fresh.connection_id, refreshed.connection_id);
        assert_eq!(
            store.read_profile(&fresh).unwrap().sudo,
            PrivilegeState::Unknown
        );
    }

    #[test]
    fn wrong_password_tampering_and_plaintext_are_rejected() {
        let input = br#"{"version":1,"exportedAt":"2026-10-23T00:00:00Z","files":[{"path":"policy.toml","bytes":3,"content":"x=1"}]}"#;
        let mut encrypted = crate::backup_crypto::encrypt_backup(b"correct", input).unwrap();
        assert_eq!(decode("correct", &encrypted).unwrap().file_count(), 1);
        assert!(decode("wrong", &encrypted).is_err());
        let last = encrypted.len() - 1;
        encrypted[last] ^= 1;
        assert!(decode("correct", &encrypted).is_err());
        assert!(decode("correct", input).is_err());
    }
}
