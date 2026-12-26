//! Bounded durable receipts for background playbook runs and file transfers.
//! Only identity hashes and outcome evidence are persisted; no command or
//! file content is kept here.
use super::{err, AuthContext, ErrorBody};
use axum::{http::StatusCode, Json};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    path::{Path, PathBuf},
    sync::Mutex,
};
use uuid::Uuid;

pub(super) type Failure = (StatusCode, Json<ErrorBody>);

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum ReceiptState {
    Active,
    Succeeded,
    Failed,
    Paused,
    Unknown,
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Receipt {
    pub id: Uuid,
    owner: [u8; 32],
    pub host: String,
    fingerprint: [u8; 32],
    pub state: ReceiptState,
    updated: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub batch_targets: Option<Vec<String>>,
}

impl Receipt {
    pub(super) fn matches_checkpoint(&self, owner: [u8; 32], fingerprint: [u8; 32]) -> bool {
        self.owner == owner && self.fingerprint == fingerprint
    }

    pub fn owned_by(&self, auth: &AuthContext) -> bool {
        self.owner == auth.principal
    }
    pub fn matches(&self, auth: &AuthContext, host: &str, fingerprint: [u8; 32]) -> bool {
        self.owner == auth.principal && self.host == host && self.fingerprint == fingerprint
    }

    pub fn visible(&self, auth: &AuthContext) -> bool {
        (auth.scope.is_none() || auth.principal == self.owner)
            && super::scope_allows_observe_host(auth, &self.host)
    }
}

pub(super) struct Receipts {
    path: Option<PathBuf>,
    entries: Mutex<Result<Vec<Receipt>, String>>,
}

fn unavailable() -> Failure {
    (
        StatusCode::INTERNAL_SERVER_ERROR,
        Json(ErrorBody::coded(
            "work_receipt_unavailable",
            "durable operation receipts are unavailable; no new work was dispatched",
        )),
    )
}

pub(super) fn fingerprint(value: &impl Serialize) -> Result<[u8; 32], Failure> {
    let mut value = serde_json::to_value(value).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    value.sort_all_objects();
    let bytes = serde_json::to_vec(&value).map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
    Ok(Sha256::digest(bytes).into())
}

impl Receipts {
    #[cfg(test)]
    pub fn memory() -> Self {
        Self {
            path: None,
            entries: Mutex::new(Ok(Vec::new())),
        }
    }

    pub fn persistent(config_dir: &Path, filename: &str) -> Self {
        let path = config_dir.join(filename);
        let entries = match std::fs::read(&path) {
            Ok(bytes) => {
                serde_json::from_slice::<Vec<Receipt>>(&bytes).map_err(|error| error.to_string())
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
            Err(error) => Err(error.to_string()),
        };
        Self {
            path: Some(path),
            entries: Mutex::new(entries),
        }
    }

    pub fn lookup(&self, id: Uuid) -> Result<Option<Receipt>, Failure> {
        let entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let entries = entries.as_ref().map_err(|_| unavailable())?;
        Ok(entries
            .iter()
            .find(|entry| {
                entry.id == id
                    && Utc::now().signed_duration_since(entry.updated) < chrono::Duration::hours(24)
            })
            .cloned())
    }

    /// Reserve before dispatch. Reopening a matching receipt is permitted only
    /// by a caller that implements continuation of the same operation.
    pub fn reserve(
        &self,
        id: Uuid,
        auth: &AuthContext,
        host: &str,
        fingerprint: [u8; 32],
        reopen: bool,
    ) -> Result<Option<ReceiptState>, Failure> {
        self.reserve_inner(id, auth, host, fingerprint, reopen, None)
    }

    pub fn reserve_batch(
        &self,
        id: Uuid,
        auth: &AuthContext,
        fingerprint: [u8; 32],
        targets: &[String],
    ) -> Result<Option<ReceiptState>, Failure> {
        // A batch is reserved exactly once for its retention period. Retrying by POST
        // could recreate a child whose shorter-lived receipt has already expired.
        // Callers inspect an existing batch through the read-only lookup instead.
        self.reserve_inner(id, auth, "batch", fingerprint, false, Some(targets))
    }

    fn reserve_inner(
        &self,
        id: Uuid,
        auth: &AuthContext,
        host: &str,
        fingerprint: [u8; 32],
        reopen: bool,
        batch_targets: Option<&[String]>,
    ) -> Result<Option<ReceiptState>, Failure> {
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let mut next = entries.as_ref().map_err(|_| unavailable())?.clone();
        let now = Utc::now();
        next.retain(|entry| now.signed_duration_since(entry.updated) < chrono::Duration::hours(24));
        let previous = if let Some(entry) = next.iter_mut().find(|entry| entry.id == id) {
            if !entry.matches(auth, host, fingerprint) {
                return Err((
                    StatusCode::CONFLICT,
                    Json(ErrorBody::coded(
                        "work_request_conflict",
                        "operation ID belongs to a different request",
                    )),
                ));
            }
            if !reopen || entry.state == ReceiptState::Succeeded {
                return Err((StatusCode::CONFLICT, Json(ErrorBody::coded("work_result_unavailable","operation ID is already reserved; check its result or audit, do not replay"))));
            }
            let previous = entry.state;
            if entry.batch_targets.is_none() {
                entry.batch_targets = batch_targets.map(|v| v.to_vec());
            }
            entry.state = ReceiptState::Active;
            entry.updated = now;
            Some(previous)
        } else {
            if next.len() >= 8192 {
                return Err(err(
                    StatusCode::TOO_MANY_REQUESTS,
                    "operation receipt limit reached; no work dispatched",
                ));
            }
            next.push(Receipt {
                id,
                owner: auth.principal,
                host: host.into(),
                fingerprint,
                state: ReceiptState::Active,
                updated: now,
                batch_targets: batch_targets.map(|v| v.to_vec()),
            });
            None
        };
        self.persist(&mut entries, next)?;
        Ok(previous)
    }

    pub fn finish(&self, id: Uuid, state: ReceiptState) {
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let Ok(current) = entries.as_ref() else {
            return;
        };
        let mut next = current.clone();
        if let Some(entry) = next.iter_mut().find(|entry| entry.id == id) {
            entry.state = state;
            entry.updated = Utc::now();
            if self.persist(&mut entries, next).is_err() {
                tracing::error!(%id, "could not persist operation completion; previous receipt retains unknown-outcome evidence");
            }
        }
    }

    fn persist(
        &self,
        current: &mut Result<Vec<Receipt>, String>,
        next: Vec<Receipt>,
    ) -> Result<(), Failure> {
        if let Some(path) = &self.path {
            if let Err(error) = agent2ssh::store::write_private_json(path, &next) {
                *current = Err(error.to_string());
                return Err(unavailable());
            }
        }
        *current = Ok(next);
        Ok(())
    }
}

#[cfg(test)]
mod batch_tests {
    use super::*;
    #[test]
    fn batch_targets_survive_restart_and_cannot_change_on_retry() {
        let dir = tempfile::tempdir().unwrap();
        let auth = AuthContext {
            scope: None,
            principal: [5; 32],
        };
        let id = Uuid::new_v4();
        let targets = vec!["one".to_string(), "two".to_string()];
        let store = Receipts::persistent(dir.path(), "batch.json");
        store.reserve_batch(id, &auth, [1; 32], &targets).unwrap();
        let reopened = Receipts::persistent(dir.path(), "batch.json");
        let receipt = reopened.lookup(id).unwrap().unwrap();
        assert!(receipt.owned_by(&auth));
        let before = receipt.updated;
        assert_eq!(receipt.batch_targets.unwrap(), targets);
        let duplicate = reopened
            .reserve_batch(id, &auth, [1; 32], &targets)
            .err()
            .unwrap();
        assert_eq!(duplicate.1.code.as_deref(), Some("work_result_unavailable"));
        assert_eq!(
            reopened.lookup(id).unwrap().unwrap().updated,
            before,
            "duplicate must not extend the batch lifetime"
        );
        assert!(reopened
            .reserve_batch(id, &auth, [2; 32], &["other".into()])
            .is_err());
    }
}
