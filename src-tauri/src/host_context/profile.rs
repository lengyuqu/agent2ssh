//! Profile data belongs to the service that resolved the connection. A profile
//! patch and its deduplication receipt are one atomic write. Observations never
//! add a receipt or change the host/credential configuration.
use super::{identity, *};
use crate::{privilege_contract::PrivilegeMethodV1, store::write_private_json};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, fs, io::ErrorKind, path::Path};
use uuid::Uuid;

const FILE: &str = "profiles.json";
use HostContextErrorCode as Code;

#[derive(Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Profiles {
    pub(super) profiles: BTreeMap<String, HostProfileSnapshot>,
    receipts: BTreeMap<String, RecordedPatch>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct RecordedPatch {
    digest: String,
    connection_id: String,
    binding: String,
    receipt: ProfilePatchReceipt,
}

fn digest(value: &impl Serialize) -> HostContextResult<String> {
    let data = serde_json::to_vec(value).map_err(|_| Code::InvalidRequest)?;
    Ok(hex::encode(Sha256::digest(data)))
}

fn receipt_key(subject: &WriteSubject, id: &str) -> HostContextResult<String> {
    if subject.0.is_empty() || id.trim().is_empty() {
        return Err(Code::InvalidRequest.into());
    }
    digest(&(&subject.0, WriteOperation::ProfilePatch, id))
}

impl Profiles {
    pub(super) fn load(root: &Path) -> HostContextResult<Self> {
        match fs::read(root.join(FILE)) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| Code::DataUnavailable.into()),
            Err(e) if e.kind() == ErrorKind::NotFound => Ok(Self::default()),
            Err(_) => Err(Code::DataUnavailable.into()),
        }
    }

    pub(super) fn save(&self, root: &Path) -> HostContextResult<()> {
        write_private_json(&root.join(FILE), self).map_err(|_| Code::ResultUnknown.into())
    }

    fn snapshot(&self, connection: &ConnectionBinding) -> HostProfileSnapshot {
        self.profiles
            .get(&connection.connection_id)
            .cloned()
            .unwrap_or_else(|| HostProfileSnapshot {
                // Read-only initialization. An empty revision belongs to this
                // binding only; a real write always assigns a fresh value.
                revision: "initial".to_string(),
                identity: LoginIdentity::Unknown,
                sudo: PrivilegeState::Unknown,
                su: PrivilegeState::Unknown,
                system: None,
            })
    }

    fn merge(
        &mut self,
        connection: &ConnectionBinding,
        expected: &str,
        change: ProfileChange,
    ) -> HostContextResult<(HostProfileSnapshot, WriteOutcome)> {
        let mut profile = self.snapshot(connection);
        if expected != profile.revision {
            return Err(HostContextError {
                code: Code::RevisionConflict,
                current_revision: Some(profile.revision),
            });
        }
        let old = profile.clone();
        match change {
            ProfileChange::Manual(patch) => {
                if patch == PrivilegePatch::default() {
                    return Err(Code::InvalidRequest.into());
                }
                if let Some(state) = patch.sudo {
                    profile.sudo = state;
                }
                if let Some(state) = patch.su {
                    profile.su = state;
                }
            }
            ProfileChange::FirstObservation {
                effective_uid,
                sudo,
            } => {
                super::observe::fill_unknown(&mut profile, effective_uid, sudo);
            }
            ProfileChange::ManagedResult { method, outcome } => {
                let state = match method {
                    PrivilegeMethodV1::Su => &mut profile.su,
                    PrivilegeMethodV1::Sudo => &mut profile.sudo,
                };
                match outcome {
                    ManagedPrivilegeOutcome::TargetConfirmedAndBusinessStarted => {
                        *state = PrivilegeState::Available
                    }
                    ManagedPrivilegeOutcome::HostWideDenied => *state = PrivilegeState::Unavailable,
                    ManagedPrivilegeOutcome::Inconclusive => {}
                }
            }
        }
        if profile == old {
            return Ok((profile, WriteOutcome::Unchanged));
        }
        profile.revision = Uuid::new_v4().to_string();
        self.profiles
            .insert(connection.connection_id.clone(), profile.clone());
        Ok((profile, WriteOutcome::Applied))
    }

    fn patch(
        &mut self,
        subject: &WriteSubject,
        connection: &ConnectionBinding,
        request: &HostProfilePatchRequest,
    ) -> HostContextResult<(HostProfilePatchResponse, bool)> {
        request.validate()?;
        if request.binding != connection.binding {
            return Err(Code::BindingConflict.into());
        }
        let key = receipt_key(subject, &request.request_id)?;
        // Alias changes preserve a binding. Match memory replays by the
        // canonical edit after the service has rechecked the current alias.
        let hash = digest(&(&request.expected_revision, request.patch))?;
        if let Some(old) = self.receipts.get(&key) {
            if old.digest != hash
                || old.connection_id != connection.connection_id
                || old.binding != connection.binding
            {
                return Err(Code::RequestIdConflict.into());
            }
            return Ok((
                HostProfilePatchResponse {
                    profile: self.snapshot(connection),
                    receipt: old.receipt.clone(),
                },
                false,
            ));
        }
        let (profile, outcome) = self.merge(
            connection,
            &request.expected_revision,
            ProfileChange::Manual(request.patch),
        )?;
        let receipt = ProfilePatchReceipt {
            operation: ProfilePatchOperation::ProfilePatch,
            request_id: request.request_id.clone(),
            outcome,
            revision: profile.revision.clone(),
        };
        self.receipts.insert(
            key,
            RecordedPatch {
                digest: hash,
                connection_id: connection.connection_id.clone(),
                binding: connection.binding.clone(),
                receipt: receipt.clone(),
            },
        );
        Ok((HostProfilePatchResponse { profile, receipt }, true))
    }
}

#[derive(Default)]
pub struct LocalProfiles<'a>(pub identity::StoreView<'a>);

impl LocalProfiles<'_> {
    pub fn summaries(
        &self,
        connections: &[ConnectionBinding],
    ) -> HostContextResult<Vec<HostProfileSummary>> {
        self.0.with_current_batch(connections, |root| {
            let data = Profiles::load(root)?;
            Ok(connections
                .iter()
                .map(|c| {
                    let p = data.snapshot(c);
                    HostProfileSummary {
                        identity: p.identity,
                        sudo: p.sudo,
                        su: p.su,
                    }
                })
                .collect())
        })
    }

    pub fn target(&self, host: &str) -> HostContextResult<ProfileWriteTarget> {
        let connection = match self.0 {
            identity::StoreView::Locked(view) => view.resolve_binding(host)?,
            identity::StoreView::Independent => identity::LocalBindings.resolve_binding(host)?,
        };
        let expected_revision = self.read_profile(&connection)?.revision;
        Ok(ProfileWriteTarget {
            connection,
            expected_revision,
        })
    }
}

impl ProfileStore for LocalProfiles<'_> {
    fn read_profile(&self, c: &ConnectionBinding) -> HostContextResult<HostProfileSnapshot> {
        self.0
            .with_current(c, None, |root| Ok(Profiles::load(root)?.snapshot(c)))
    }

    fn merge_profile(
        &self,
        t: &ProfileWriteTarget,
        change: ProfileChange,
    ) -> HostContextResult<HostProfileSnapshot> {
        self.0.with_current(&t.connection, None, |root| {
            let mut data = Profiles::load(root)?;
            let (profile, outcome) = data.merge(&t.connection, &t.expected_revision, change)?;
            if outcome == WriteOutcome::Applied {
                data.save(root)?;
            }
            Ok(profile)
        })
    }

    fn patch_profile(
        &self,
        subject: &WriteSubject,
        c: &ConnectionBinding,
        req: &HostProfilePatchRequest,
    ) -> HostContextResult<HostProfilePatchResponse> {
        self.0.with_current(c, Some(&req.host), |root| {
            let mut data = Profiles::load(root)?;
            let (reply, save) = data.patch(subject, c, req)?;
            if save {
                data.save(root)?;
            }
            Ok(reply)
        })
    }
}

impl HostContextEvents for LocalProfiles<'_> {
    fn observe_first_connection(&self, event: FirstConnectionObservation) -> HostContextResult<()> {
        self.merge_profile(
            &event.target,
            ProfileChange::FirstObservation {
                effective_uid: event.effective_uid,
                sudo: event.sudo,
            },
        )
        .map(drop)
    }
    fn record_managed_result(&self, event: ManagedPrivilegeResult) -> HostContextResult<()> {
        self.merge_profile(
            &event.target,
            ProfileChange::ManagedResult {
                method: event.method,
                outcome: event.outcome,
            },
        )
        .map(drop)
    }
}

impl ReceiptStore for LocalProfiles<'_> {
    fn lookup_receipt(
        &self,
        subject: &WriteSubject,
        c: &ConnectionBinding,
        req: &ReceiptLookupRequest,
    ) -> HostContextResult<WriteReceipt> {
        if req.operation != WriteOperation::ProfilePatch {
            return Err(Code::InvalidRequest.into());
        }
        self.0.with_current(c, Some(&req.host), |root| {
            let data = Profiles::load(root).map_err(|_| Code::ResultUnknown)?;
            let row = data
                .receipts
                .get(&receipt_key(subject, &req.request_id)?)
                .filter(|r| r.connection_id == c.connection_id && r.binding == c.binding)
                .ok_or(Code::ResultUnknown)?;
            Ok(WriteReceipt::ProfilePatch(row.receipt.clone()))
        })
    }
}
