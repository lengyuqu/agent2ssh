//! Private state addressed by the coordinator's stable target fingerprint.

use super::{contract::ContractError, transaction};
use serde::{de::DeserializeOwned, Serialize};
use std::path::{Path, PathBuf};

pub(super) const DIRECTORY: &str = "webdav-v2/state";

pub(super) fn is_key(key: &str) -> bool {
    key.len() == 64
        && key
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn path(key: &str) -> Result<PathBuf, ContractError> {
    if !is_key(key) {
        return Err(ContractError::InvalidRequest);
    }
    Ok(Path::new(DIRECTORY).join(format!("{key}.bin")))
}

/// Read the state while under `transaction::with_local_snapshot` or `commit`.
pub(crate) fn read<T: DeserializeOwned>(
    root: &Path,
    key: &str,
) -> Result<Option<T>, ContractError> {
    let relative = path(key)?;
    transaction::read_state(root, &relative)?
        .map(|value| {
            serde_json::from_slice(&value).map_err(|_| ContractError::LocalRecoveryRequired)
        })
        .transpose()
}

/// Stage a side table in the same application as its corresponding business data.
pub(crate) fn stage<T: Serialize>(
    writes: &mut transaction::WriteSet,
    key: &str,
    value: &T,
) -> Result<(), ContractError> {
    let relative = path(key)?;
    let bytes = serde_json::to_vec(value).map_err(|_| ContractError::InvalidRequest)?;
    writes.replace_state(relative, bytes)
}
