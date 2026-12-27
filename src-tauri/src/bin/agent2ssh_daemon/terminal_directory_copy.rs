//! Preconditions frozen by the local terminal's ordinary directory preview.
use super::{digest_reader, kind, local_mtime, DestinationVersion, EntryKind, Operation, Transfer};
use agent2ssh::transport::Sftp;
use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use std::{fs, path::Path};

#[derive(Deserialize)]
pub(crate) struct TerminalOperationBody {
    #[serde(flatten)]
    pub body: Operation,
    pub directory_copy: Option<DirectoryCopy>,
}

#[derive(Deserialize)]
pub(crate) struct DirectoryCopy {
    source: Option<Version>,
    overwrite_hash: Option<String>,
}

#[derive(Deserialize)]
struct Version {
    size: Option<u64>,
    modified_unix: Option<f64>,
}

impl DirectoryCopy {
    pub(super) fn validate(&self, operation: &Operation) -> Result<()> {
        match operation {
            Operation::Mkdir { .. } => ensure!(
                self.source.is_none() && self.overwrite_hash.is_none(),
                "directory creation must not carry file preconditions"
            ),
            Operation::Upload { replace, .. } | Operation::Download { replace, .. } => {
                ensure!(self.source.is_some(), "a source version is required");
                ensure!(
                    *replace == self.overwrite_hash.is_some(),
                    "replacement requires the file contents pinned by the preview"
                );
            }
            _ => anyhow::bail!("unsupported directory copy operation"),
        }
        Ok(())
    }

    pub(super) fn local_source(&self, meta: &fs::Metadata) -> Result<()> {
        self.source
            .as_ref()
            .context("source version required")?
            .check(
                Some(meta.len()),
                local_mtime(meta).map(|(secs, nanos)| secs as f64 + f64::from(nanos) / 1e9),
            )
    }

    pub(super) fn remote_source(&self, sftp: &Sftp, path: &Path) -> Result<()> {
        let stat = sftp
            .lstat_optional(path)?
            .filter(|stat| kind(stat) == EntryKind::Regular)
            .context("directory copy source is no longer a regular file")?;
        self.source
            .as_ref()
            .context("source version required")?
            .check(stat.size, stat.mtime.map(|secs| secs as f64))
    }

    pub(super) fn destination(&self, version: &DestinationVersion) -> Result<()> {
        match (&self.overwrite_hash, version) {
            (None, DestinationVersion::Missing) => Ok(()),
            (Some(expected), DestinationVersion::Existing { sha256, .. }) if expected == sha256 => {
                Ok(())
            }
            _ => Err(super::resume_rejected(
                "destination changed since the directory preview",
            )),
        }
    }
}

impl Version {
    fn check(&self, size: Option<u64>, modified: Option<f64>) -> Result<()> {
        let same_mtime = match (self.modified_unix, modified) {
            (Some(expected), Some(actual)) => (expected - actual).abs() < 0.000_002,
            (None, None) => true,
            _ => false,
        };
        if same_mtime && self.size == size {
            Ok(())
        } else {
            Err(super::resume_rejected(
                "source changed since the directory preview",
            ))
        }
    }
}

pub(super) fn remote_parent(sftp: &Sftp, file: &Path) -> Result<()> {
    let path = file.to_str().context("invalid remote path")?;
    let (parent, _) = path.rsplit_once('/').context("invalid remote parent")?;
    let parent = if parent.is_empty() { "/" } else { parent };
    ensure!(
        sftp.canonicalize(Path::new(parent))? == parent,
        "remote directory location changed: {parent}"
    );
    Ok(())
}

pub(super) fn parents(sftp: &Sftp, remote: &Path, local: &Path) -> Result<()> {
    remote_parent(sftp, remote)?;
    let parent = local.parent().context("invalid local parent")?;
    ensure!(
        fs::canonicalize(parent)?.as_os_str() == parent.as_os_str(),
        "local directory location changed: {}",
        parent.display()
    );
    Ok(())
}

pub(super) fn fingerprint(sftp: &Sftp, path: &Path) -> Result<String> {
    remote_parent(sftp, path)?;
    let before = sftp
        .lstat_optional(path)?
        .filter(|stat| kind(stat) == EntryKind::Regular)
        .context("fingerprint requires a regular file")?;
    let mut input = sftp.open(path)?;
    let sha = digest_reader(&mut input, &Transfer::default())?;
    input.close()?;
    ensure!(
        sftp.lstat_optional(path)?.is_some_and(|after| {
            kind(&after) == EntryKind::Regular
                && before.size == after.size
                && before.mtime == after.mtime
        }),
        "destination changed while reading fingerprints"
    );
    remote_parent(sftp, path)?;
    Ok(sha)
}
