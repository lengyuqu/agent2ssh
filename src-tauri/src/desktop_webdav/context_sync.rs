//! Merge only linked host data. Ordinary settings still require an explicit
//! restore. The local anchor is destination-scoped and never leaves the device.
use super::{Snapshot, WebDavSyncConfig};
use crate::{
    host_context::identity::portable::{self, Anchor},
    store, webdav_sync,
};
use anyhow::{bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};
use std::fs;

const BASE: &str = "webdav_context_base.json";

#[derive(Serialize, Deserialize)]
struct Base {
    target: String,
    digest: String,
    config_digest: String,
    #[serde(default)]
    etag: Option<String>,
    has_context: bool,
    context: Anchor,
}

fn target(c: &WebDavSyncConfig) -> Result<String> {
    Ok(crate::store_commit::sha256_bytes(&serde_json::to_vec(&(
        &c.url,
        &c.username,
        &c.remote_path,
    ))?))
}

fn load(config: &WebDavSyncConfig) -> Result<Option<Base>> {
    let bytes = match fs::read(store::config_dir()?.join(BASE)) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    let base: Base = serde_json::from_slice(&bytes)?;
    Ok((target(config)? == base.target).then_some(base))
}

pub(super) fn last_digest(config: &WebDavSyncConfig) -> Option<String> {
    load(config).ok().flatten().map(|b| b.digest)
}

pub(super) fn validator(config: &WebDavSyncConfig, local: &str) -> Result<Option<String>> {
    Ok(load(config)?
        .filter(|b| b.digest == local)
        .and_then(|b| b.etag))
}

pub(super) fn remember(
    config: &WebDavSyncConfig,
    snapshot: &Snapshot,
    etag: Option<String>,
) -> Result<()> {
    let doc = snapshot.context()?;
    let base = Base {
        target: target(config)?,
        etag,
        digest: snapshot.digest(true),
        config_digest: snapshot.digest(false),
        has_context: doc.is_some(),
        context: doc.map(|d| d.anchor()).transpose()?.unwrap_or_default(),
    };
    store::write_private_json(&store::config_dir()?.join(BASE), &base)
}

pub(super) fn merge(
    config: &WebDavSyncConfig,
    local: &mut Snapshot,
    remote: &Snapshot,
) -> Result<()> {
    let base = load(config)?;
    let remote_digest = remote.digest(true);
    if local.digest(true) == remote_digest {
        return Ok(());
    }
    if base.as_ref().is_some_and(|b| b.digest == remote_digest) {
        if let Some(prior) = remote.context()? {
            let local = local
                .context()?
                .context("sync conflict: missing local host associations")?;
            local.check_retention(&prior)?;
        }
        return Ok(());
    }
    let remote_config = remote.digest(false);
    let unchanged_remote = base
        .as_ref()
        .is_some_and(|b| b.config_digest == remote_config);
    ensure!(local.digest(false)==remote_config || unchanged_remote,
        "sync conflict: remote settings changed; review the backup before restoring or replacing it");
    match (local.context()?, remote.context()?) {
        (Some(ours), Some(theirs)) => {
            let anchor = base.map(|b| b.context).unwrap_or_default();
            local.replace_context(&ours.merge(&theirs, &anchor)?)?;
        }
        (None, Some(_)) => bail!("sync conflict: restore the remote host collection first"),
        (_, None) if base.is_some_and(|b| b.has_context) => {
            bail!("sync conflict: remote context missing")
        }
        _ => {}
    }
    Ok(())
}

pub(super) fn check_current(original: &str) -> Result<()> {
    ensure!(
        webdav_sync::current_portable_config_digest()? == original,
        "sync conflict: local data changed while reading WebDAV"
    );
    Ok(())
}

pub(super) fn finish(
    config: &WebDavSyncConfig,
    original: &str,
    merged: &Snapshot,
    etag: Option<String>,
) -> Result<()> {
    let _hosts = store::hosts_file_lock()?;
    let current = webdav_sync::capture_unlocked(usize::MAX)?;
    let digest = webdav_sync::portable_config_digest(&webdav_sync::manifest(&current));
    ensure!(
        digest == original,
        "sync conflict: local edits arrived during upload; both copies were preserved"
    );
    if original != merged.digest(true) {
        let doc = merged.context()?.context("missing merged host context")?;
        webdav_sync::create_backup_unlocked(Some("pre-context-sync"))?;
        portable::apply(&doc, false)?;
    }
    remember(config, merged, etag)
}
