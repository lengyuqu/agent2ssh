//! Select the verification transport per file and per SSH endpoint. The
//! policy lives on the blocking worker, never in the retained job registry.
use super::super::{
    append_operation_audit, host_tags, preflight_guarded_request_inner, AuthorizationUse,
    ExecutionClass,
};
use super::{check_cancelled, digest_reader, AppState, Attachment, AuthContext, Sftp, Transfer};
use agent2ssh::embedded_ssh::file_hash;
use anyhow::{Context, Result};
use serde_json::{json, Value};
use std::{cell::Cell, ops::Deref, path::Path, time::Instant};

#[derive(Clone)]
pub(crate) struct HashPolicy {
    state: AppState,
    auth: AuthContext,
    source: String,
}

impl HashPolicy {
    pub(crate) fn new(state: &AppState, auth: &AuthContext, source: &str) -> Self {
        Self {
            state: state.clone(),
            auth: auth.clone(),
            source: source.to_owned(),
        }
    }

    pub(super) fn bind<'a>(
        &'a self,
        attachment: &'a Attachment,
        sftp: &'a Sftp,
    ) -> TransferSftp<'a> {
        TransferSftp {
            policy: self,
            readback_only: Cell::new(false),
            attachment,
            sftp,
        }
    }
}

pub(super) struct TransferSftp<'a> {
    policy: &'a HashPolicy,
    // Bound to this channel only. Avoid repeated probes on a slow or
    // SFTP-only server during the two destination checks and staging.
    readback_only: Cell<bool>,
    attachment: &'a Attachment,
    sftp: &'a Sftp,
}

impl Deref for TransferSftp<'_> {
    type Target = Sftp;
    fn deref(&self) -> &Sftp {
        self.sftp
    }
}

#[derive(Clone, Copy, serde::Serialize)]
#[serde(rename_all = "snake_case")]
enum VerificationMethod {
    RemoteSha256,
    SftpReadback,
}

#[derive(Default)]
pub(super) struct Verification {
    content: Option<VerificationMethod>,
    destination: Option<VerificationMethod>,
    source: Option<VerificationMethod>,
}

impl Verification {
    pub(super) fn start_upload_leg(&mut self) {
        self.source = self.content.take();
    }
}

impl Transfer {
    pub(crate) fn report_verification(&self, value: &mut Value) {
        let methods = self.verification.lock().unwrap();
        value["verification_method"] = json!(methods.content);
        if let Some(method) = methods.destination {
            value["destination_verification_method"] = json!(method);
        }
        if let Some(method) = methods.source {
            value["source_verification_method"] = json!(method);
        }
    }
}

impl TransferSftp<'_> {
    // An unavailable probe can select readback. A valid but different hash
    // is always returned to the caller for the normal mismatch rejection.
    fn probe(&self, path: &Path, track: &Transfer, destination: bool) -> Result<Option<String>> {
        check_cancelled(track)?;
        let record = |method| {
            let mut methods = track.verification.lock().unwrap();
            if destination {
                methods.destination = Some(method);
            } else {
                methods.content = Some(method);
            }
        };
        let Some(path) = path
            .to_str()
            .filter(|p| !self.readback_only.get() && file_hash::supports_path(p))
        else {
            record(VerificationMethod::SftpReadback);
            return Ok(None);
        };
        let policy = self.policy;
        let attachment = self.attachment;
        let profile = &attachment.profile;
        let host = &profile.name;
        let command = file_hash::COMMAND;
        let permit = tokio::runtime::Handle::current().block_on(preflight_guarded_request_inner(
            &policy.state,
            ExecutionClass::Exec,
            &policy.auth,
            host,
            host_tags(host),
            policy.source.clone(),
            command,
            None,
            false,
            None,
            None,
            AuthorizationUse::FileVerification,
        ));
        check_cancelled(track)?;
        if let Ok(permit) = permit {
            attachment.check()?;
            record(VerificationMethod::RemoteSha256);
            let start = Instant::now();
            let result = file_hash::compute(&attachment.session, profile, path, &track.cancelled);
            append_operation_audit(
                &permit.source,
                host,
                command,
                permit.risk,
                result.is_ok().then_some(0),
                start.elapsed().as_millis(),
                Some(&format!("SFTP verification, transfer_id={}", track.id)),
            );
            check_cancelled(track)?;
            attachment.check()?;
            if let Ok(digest) = result {
                return Ok(Some(digest));
            }
        }
        self.readback_only.set(true);
        record(VerificationMethod::SftpReadback);
        Ok(None)
    }

    pub(super) fn try_remote(&self, path: &Path, track: &Transfer) -> Result<Option<String>> {
        self.probe(path, track, false)
    }

    pub(super) fn digest(&self, path: &Path, track: &Transfer) -> Result<String> {
        self.full_digest(path, track, false)
    }

    pub(super) fn destination_digest(&self, path: &Path, track: &Transfer) -> Result<String> {
        self.full_digest(path, track, true)
    }

    fn full_digest(&self, path: &Path, track: &Transfer, destination: bool) -> Result<String> {
        if let Some(digest) = self.probe(path, track, destination)? {
            return Ok(digest);
        }
        check_cancelled(track)?;
        let mut file = self
            .open(path)
            .context("opening remote file for verification")?;
        let digest = digest_reader(&mut file, track).context("verifying remote file over SFTP")?;
        file.close().context("closing remote verification handle")?;
        Ok(digest)
    }
}
