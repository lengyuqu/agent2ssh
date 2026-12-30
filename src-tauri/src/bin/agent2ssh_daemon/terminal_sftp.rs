//! File operations on an authenticated terminal's own SSH transport.
#[path = "terminal_client_stream.rs"]
pub(super) mod client_stream;
#[path = "terminal_directory_copy.rs"]
mod directory_copy;
pub(super) use directory_copy::TerminalOperationBody;

use super::work_receipts::{ReceiptState, Receipts};
use super::{err, AppState, AuthContext, ErrorBody};
use agent2ssh::{
    route_binding::{validate_routes, ExpectedRoute},
    session::resolve_host,
    sftp_transfer::{copy_cancellable, copy_cancellable_with_chunk, upload_chunk_for_server},
    transport::{FileStat, OpenFlags, OpenType, Session, Sftp},
    HostProfile,
};
use anyhow::{bail, ensure, Context, Result};
use axum::{http::StatusCode, Json};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::time::{Duration, Instant};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::UNIX_EPOCH,
};
use uuid::Uuid;

type Failure = (StatusCode, Json<ErrorBody>);

pub(super) struct Attachment {
    pub(super) profile: HostProfile,
    session: Session,
    route: [u8; 32],
    closed: AtomicBool,
    transferring: Mutex<Option<Arc<Transfer>>>,
    client_streams: client_stream::Streams,
    pub(super) chmod_grant: Mutex<Option<super::terminal_sftp_advanced::ChmodGrant>>,
}

impl Attachment {
    pub(super) fn new(profile: HostProfile, session: Session, route: [u8; 32]) -> Self {
        Self {
            profile,
            session,
            route,
            closed: AtomicBool::new(false),
            transferring: Mutex::new(None),
            client_streams: client_stream::Streams::default(),
            chmod_grant: Mutex::new(None),
        }
    }

    pub(super) fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        self.chmod_grant.lock().unwrap().take();
        if let Some(transfer) = self.transferring.lock().unwrap().as_ref() {
            transfer.cancelled.store(true, Ordering::SeqCst);
        }
    }

    pub(super) fn check(&self) -> Result<()> {
        ensure!(!self.closed.load(Ordering::SeqCst), "terminal has closed");
        let current = resolve_host(&self.profile.name)?;
        ensure!(
            agent2ssh::connection::connection_identity(&current)? == self.route,
            "the host or jump connection settings changed; open a new terminal"
        );
        let original = &self.profile;
        ensure!(
            current.host == original.host
                && current.user == original.user
                && current.port == original.port
                && current.key_path == original.key_path
                && current.jump_host == original.jump_host
                && current.proxy_id == original.proxy_id,
            "the host connection settings changed; open a new terminal"
        );
        Ok(())
    }
    fn stream_identity(&self) -> Result<(Vec<u8>, [u8; 32])> {
        self.check()?;
        let key = self
            .session
            .host_key_hash(agent2ssh::transport::HashType::Sha256)
            .context("the attached SSH host key is unavailable")?;
        Ok((key, self.route))
    }

    pub(super) fn reserve(
        self: &Arc<Self>,
        id: Option<Uuid>,
    ) -> Result<Option<Reservation>, Failure> {
        let Some(id) = id else { return Ok(None) };
        let mut active = self.transferring.lock().unwrap();
        if active.is_some() {
            return Err(err(
                StatusCode::CONFLICT,
                "another transfer is active in this terminal",
            ));
        }
        let transfer = Arc::new(Transfer {
            id,
            ..Transfer::default()
        });
        *active = Some(transfer.clone());
        Ok(Some(Reservation {
            attachment: self.clone(),
            transfer,
        }))
    }

    pub(super) fn with_advanced_sftp<T>(
        &self,
        operation: impl FnOnce(&Sftp) -> Result<T>,
    ) -> Result<T> {
        self.check()?;
        let sftp = self.session.open_sftp_attachment()?;
        let result = operation(&sftp);
        let _ = sftp.close();
        result
    }

    pub(super) fn run(
        &self,
        body: Operation,
        reservation: Option<Reservation>,
        condition: Option<directory_copy::DirectoryCopy>,
        hashes: &HashPolicy,
    ) -> Result<Value> {
        let track = reservation.as_ref().map(|r| r.transfer.as_ref());
        self.check()?;
        if let Some(track) = track {
            check_cancelled(track)?;
        }
        let sftp = self.session.open_sftp_attachment()?;
        let result = (|| {
            if let Some(condition) = condition {
                condition.validate(&body)?;
                match &body {
                    Operation::Mkdir { path } => {
                        directory_copy::remote_parent(&sftp, Path::new(path))?
                    }
                    _ => {
                        let transfer = track.context("no active transfer")?;
                        let _ = transfer.directory_copy.set(condition);
                    }
                };
            }
            run(self, &hashes.bind(self, &sftp), body, track)
        })();
        let _ = sftp.close();
        result
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "operation", rename_all = "snake_case")]
pub(super) enum Operation {
    List {
        path: String,
    },
    Mkdir {
        path: String,
    },
    Rename {
        path: String,
        to: String,
    },
    Remove {
        path: String,
        #[serde(default)]
        directory: bool,
        #[serde(default)]
        recursive: bool,
    },
    Upload {
        path: String,
        local_path: String,
        transfer_id: Uuid,
        #[serde(default)]
        replace: bool,
        #[serde(default)]
        resume: bool,
    },
    Download {
        path: String,
        local_path: String,
        transfer_id: Uuid,
        #[serde(default)]
        replace: bool,
        #[serde(default)]
        resume: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        large_file: bool,
    },
    Exchange {
        path: String,
        destination_host: String,
        destination_path: String,
        transfer_id: Uuid,
        #[serde(default)]
        replace: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_destination: Option<ExchangeDestinationHint>,
    },
    DirectoryFingerprint {
        path: String,
    },
    Read {
        path: String,
        #[serde(default, rename = "maxBytes", alias = "max_bytes")]
        max_bytes: Option<u64>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct ExchangeDestinationHint {
    size: Option<u64>,
    modified_unix: Option<u64>,
}

impl Operation {
    pub(super) fn rate_class(&self) -> super::ExecutionClass {
        match self {
            Self::List { .. }
            | Self::Read { .. }
            | Self::Download { .. }
            | Self::Exchange { .. }
            | Self::DirectoryFingerprint { .. } => super::ExecutionClass::SftpRead,
            _ => super::ExecutionClass::SftpWrite,
        }
    }

    pub(super) fn command(&self) -> Result<String> {
        Ok(match self {
            Self::List { path } => {
                ensure!(
                    path == "." || path.starts_with('/'),
                    "expected an absolute path or ."
                );
                format!("sftp ls {path}")
            }
            Self::Mkdir { path } => {
                validate_entry(path)?;
                format!("sftp mkdir {path}")
            }
            Self::Rename { path, to } => {
                validate_entry(path)?;
                validate_entry(to)?;
                format!("sftp rename {path} -> {to}")
            }
            Self::Remove {
                path,
                directory,
                recursive,
            } => {
                validate_entry(path)?;
                ensure!(
                    !recursive || *directory,
                    "recursive remove requires a directory"
                );
                let verb = match (*directory, *recursive) {
                    (_, true) => "rm-rf",
                    (true, false) => "rmdir",
                    _ => "rm",
                };
                format!("sftp {verb} {path}")
            }
            Self::Upload {
                path, local_path, ..
            } => {
                validate_entry(path)?;
                ensure!(
                    Path::new(local_path).is_absolute(),
                    "expected an absolute local path"
                );
                format!("sftp upload {local_path} -> {path}")
            }
            Self::Download {
                path,
                local_path,
                large_file,
                resume,
                ..
            } => {
                ensure!(
                    !large_file || *resume,
                    "large downloads require resumable staging"
                );
                validate_entry(path)?;
                ensure!(
                    Path::new(local_path).is_absolute(),
                    "expected an absolute local path"
                );
                format!("sftp download {path} -> {local_path}")
            }
            Self::Exchange {
                path,
                destination_host,
                destination_path,
                replace,
                expected_destination,
                ..
            } => {
                ensure!(
                    *replace || expected_destination.is_none(),
                    "destination expectation requires replacement"
                );
                validate_entry(path)?;
                validate_entry(destination_path)?;
                ensure!(
                    !destination_host.trim().is_empty(),
                    "destination host required"
                );
                format!("sftp download {path} -> {destination_host}:{destination_path}")
            }
            Self::DirectoryFingerprint { path } => {
                validate_entry(path)?;
                format!("sftp read {path}")
            }
            Self::Read { path, .. } => {
                validate_entry(path)?;
                format!("sftp read {path}")
            }
        })
    }

    fn resumable(mut self) -> Result<Self> {
        match &mut self {
            Self::Download {
                large_file: true, ..
            } => {
                bail!("large_file is only supported for terminal downloads")
            }
            Self::Upload { resume, .. } | Self::Download { resume, .. } => *resume = true,
            Self::Exchange { .. } => {}
            _ => bail!("managed transfers require upload, download or exchange"),
        }
        self.command()?;
        Ok(self)
    }

    fn destination_host(&self) -> Option<&str> {
        match self {
            Self::Exchange {
                destination_host, ..
            } => Some(destination_host),
            _ => None,
        }
    }

    pub(super) fn is_exchange(&self) -> bool {
        self.destination_host().is_some()
    }

    fn receipt_identity(&self, route: TransferRoutes) -> Result<[u8; 32], Failure> {
        match self {
            Self::Upload {
                path, local_path, ..
            } => super::work_receipts::fingerprint(&("upload", route.source, path, local_path)),
            Self::Download {
                path, local_path, ..
            } => super::work_receipts::fingerprint(&("download", route.source, path, local_path)),
            Self::Exchange {
                path,
                destination_host,
                destination_path,
                replace,
                expected_destination,
                ..
            } => {
                let identity = (
                    "exchange",
                    route.source,
                    route.destination,
                    path,
                    destination_host,
                    destination_path,
                    replace,
                );
                match expected_destination {
                    Some(version) => super::work_receipts::fingerprint(&(identity, version)),
                    None => super::work_receipts::fingerprint(&identity),
                }
            }
            _ => Err(err(StatusCode::BAD_REQUEST, "transfer operation required")),
        }
    }

    fn managed_receipt_identity(
        &self,
        routes: TransferRoutes,
        preview: Option<&directory_copy::DirectoryCopy>,
    ) -> Result<[u8; 32], Failure> {
        let identity = self.receipt_identity(routes)?;
        match preview {
            Some(preview) => super::work_receipts::fingerprint(&(identity, preview)),
            None => Ok(identity),
        }
    }

    fn is_resumable(&self) -> bool {
        matches!(
            self,
            Self::Upload { resume: true, .. } | Self::Download { resume: true, .. }
        )
    }

    fn same_transfer(&self, other: &Self) -> bool {
        match (self, other) {
            (
                Self::Upload {
                    path,
                    local_path,
                    transfer_id,
                    ..
                },
                Self::Upload {
                    path: other_path,
                    local_path: other_local,
                    transfer_id: other_id,
                    ..
                },
            )
            | (
                Self::Download {
                    path,
                    local_path,
                    transfer_id,
                    ..
                },
                Self::Download {
                    path: other_path,
                    local_path: other_local,
                    transfer_id: other_id,
                    ..
                },
            ) => path == other_path && local_path == other_local && transfer_id == other_id,
            (Self::Exchange { .. }, Self::Exchange { .. }) => self == other,
            _ => false,
        }
    }

    fn destination(&self, host: &str) -> String {
        match self {
            Self::Upload { path, .. } => format!("remote:{host}:{path}"),
            Self::Download { local_path, .. } => format!("local:{local_path}"),
            Self::Exchange {
                destination_host,
                destination_path,
                ..
            } => format!("remote:{destination_host}:{destination_path}"),
            _ => String::new(),
        }
    }

    pub(super) fn transfer_id(&self) -> Option<Uuid> {
        match self {
            Self::Upload { transfer_id, .. }
            | Self::Download { transfer_id, .. }
            | Self::Exchange { transfer_id, .. } => Some(*transfer_id),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct TransferRoutes {
    source: [u8; 32],
    destination: Option<[u8; 32]>,
}

impl TransferRoutes {
    fn resolve(host: &str, operation: &Operation) -> Result<Self, Failure> {
        fn identity(host: &str) -> Result<[u8; 32], Failure> {
            let profile =
                resolve_host(host).map_err(|error| err(StatusCode::BAD_REQUEST, error))?;
            agent2ssh::connection::connection_identity(&profile)
                .map_err(|error| err(StatusCode::BAD_REQUEST, error))
        }
        Ok(Self {
            source: identity(host)?,
            destination: operation.destination_host().map(identity).transpose()?,
        })
    }

    fn bound(
        host: &str,
        destination: Option<&str>,
        expected: &[ExpectedRoute],
    ) -> Result<Self, Failure> {
        let config = agent2ssh::store::load_config().map_err(|error| {
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(ErrorBody::coded("route_unavailable", error)),
            )
        })?;
        let names: Vec<String> = std::iter::once(host)
            .chain(destination.filter(|other| *other != host))
            .map(str::to_owned)
            .collect();
        validate_routes(&config, &names, expected).map_err(|error| {
            (
                StatusCode::CONFLICT,
                Json(ErrorBody::coded("route_changed", error)),
            )
        })?;
        let identity = |host: &str| {
            agent2ssh::core::managed_sftp_identity(host, &config)
                .map_err(|error| err(StatusCode::BAD_REQUEST, error))
        };
        Ok(Self {
            source: identity(host)?,
            destination: destination.map(identity).transpose()?,
        })
    }
}

fn validate_entry(path: &str) -> Result<()> {
    ensure!(
        path.strip_prefix('/')
            .is_some_and(|rest| { rest.split('/').all(|part| !matches!(part, "" | "." | "..")) }),
        "expected an absolute path with a filename and no . or .. components"
    );
    Ok(())
}

#[derive(Default)]
pub(super) struct Transfer {
    id: Uuid,
    // Plain daemon-managed files have their own progress and resume contract.
    // Terminal attachments and two-leg exchanges retain their existing semantics.
    managed_file: bool,
    phase: Mutex<FilePhase>,
    pub(super) bytes: AtomicU64,
    pub(super) total: Mutex<Option<u64>>,
    pub(super) cancelled: AtomicBool,
    /// Non-zero when a resumed transfer continued from an existing partial.
    pub(super) resumed_from: AtomicU64,
    require_existing_partial: AtomicBool,
    publication_started: AtomicBool,
    publishing_marker: Mutex<Option<PathBuf>>,
    managed_exchange: AtomicBool,
    directory_copy: std::sync::OnceLock<directory_copy::DirectoryCopy>,
    published: AtomicBool,
    sha256: Mutex<Option<String>>,
    verification: Arc<Mutex<Verification>>,
}

#[derive(Clone, Copy, Default)]
struct FilePhase {
    name: &'static str,
    bytes: u64,
    total: Option<u64>,
}

impl Transfer {
    fn set_phase(&self, name: &'static str, total: Option<u64>) {
        if self.managed_file {
            *self.phase.lock().unwrap() = FilePhase {
                name,
                bytes: 0,
                total,
            };
        }
    }

    fn file_result(&self, bytes: u64) -> Value {
        let mut result = json!({
            "ok": true,
            "bytes": bytes,
            "resumed_from": self.resumed_from.load(Ordering::Relaxed),
        });
        self.report_verification(&mut result);
        result
    }

    fn can_create(&self, replace: bool) -> bool {
        !replace || (self.managed_file && self.directory_copy.get().is_none())
    }

    fn was_cancelled(&self, error: &anyhow::Error) -> bool {
        self.cancelled.load(Ordering::SeqCst)
            && error.chain().any(|cause| {
                cause
                    .downcast_ref::<io::Error>()
                    .is_some_and(|error| error.kind() == io::ErrorKind::Interrupted)
            })
    }
}

pub(super) struct Reservation {
    attachment: Arc<Attachment>,
    transfer: Arc<Transfer>,
}

impl Drop for Reservation {
    fn drop(&mut self) {
        self.attachment.transferring.lock().unwrap().take();
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum TransferStatus {
    Running,
    Paused,
    Failed,
    Succeeded,
    Unknown,
}

struct TransferFinish {
    status: TransferStatus,
    error: Option<String>,
    result: Option<Value>,
    finished_at: Option<Instant>,
}

#[path = "managed_exchange.rs"]
mod managed_exchange;
use managed_exchange::ExchangeStage;

#[path = "transfer_hash.rs"]
mod transfer_hash;
pub(super) use transfer_hash::HashPolicy;
use transfer_hash::{TransferSftp, Verification};

pub(super) struct TransferRecord {
    host: String,
    source: String,
    owner: [u8; 32],
    route: [u8; 32],
    destination_route: Option<[u8; 32]>,
    exchange_stage: Option<Arc<ExchangeStage>>,
    receipts: Arc<Receipts>,
    operation: Operation,
    transfer: Arc<Transfer>,
    terminal_id: Option<Uuid>,
    remote: bool,
    restored: bool,
    started: Instant,
    attempt: u32,
    state: Mutex<TransferFinish>,
}

impl TransferRecord {
    fn retain_or_cleanup(&self) -> bool {
        let state = self.state.lock().unwrap();
        let keep_for = if self.exchange_stage.is_some()
            && matches!(
                state.status,
                TransferStatus::Paused | TransferStatus::Failed
            ) {
            24 * 3600
        } else {
            3600
        };
        if state
            .finished_at
            .is_none_or(|at| at.elapsed() < Duration::from_secs(keep_for))
        {
            return true;
        }
        if let Some(stage) = &self.exchange_stage {
            stage.cleanup();
        }
        false
    }

    fn visible(&self, auth: &AuthContext) -> bool {
        (auth.scope.is_none() || self.owner == auth.principal)
            && super::scope_allows_observe_host(auth, &self.host)
            && self
                .operation
                .destination_host()
                .is_none_or(|host| super::scope_allows_observe_host(auth, host))
    }

    fn visible_from_remote(&self, auth: &AuthContext) -> bool {
        self.remote && self.operation.is_exchange() && self.owner == auth.principal
    }

    pub(super) fn snapshot(&self) -> Value {
        let state = self.state.lock().unwrap();
        let bytes = self.transfer.bytes.load(Ordering::Relaxed);
        let total = *self.transfer.total.lock().unwrap();
        let resumed_from = self.transfer.resumed_from.load(Ordering::Relaxed);
        let elapsed = state
            .finished_at
            .unwrap_or_else(Instant::now)
            .duration_since(self.started)
            .as_secs_f64();
        let rate = if elapsed > 0.0 {
            bytes.saturating_sub(resumed_from) as f64 / elapsed
        } else {
            0.0
        };
        let file_phase = self
            .transfer
            .managed_file
            .then(|| *self.transfer.phase.lock().unwrap());
        let copying = file_phase.is_none_or(|p| matches!(p.name, "uploading" | "downloading"));
        let eta = if copying && state.status == TransferStatus::Running && rate > 0.0 {
            total.map(|total| total.saturating_sub(bytes) as f64 / rate)
        } else {
            None
        };
        let completed = state.status == TransferStatus::Succeeded;
        let phase = if completed {
            Some("completed")
        } else if let Some(stage) = &self.exchange_stage {
            Some(if stage.digest.lock().unwrap().is_some() {
                "uploading"
            } else {
                "downloading"
            })
        } else {
            file_phase.map(|p| p.name)
        };
        let mut snapshot = json!({"transfer_id":self.transfer.id,"host":self.host,"source":self.source,"phase":phase,
            "operation":self.operation,"terminal_id":self.terminal_id,"attempt":self.attempt,
            "status":state.status,"recovered_after_restart":self.restored,"pause_requested":state.status == TransferStatus::Running && self.transfer.cancelled.load(Ordering::Relaxed),
            "bytes":bytes,"total":total,"resumed_from":resumed_from,"bytes_per_second":rate,"eta_secs":eta,
            "sha256":self.transfer.sha256.lock().unwrap().clone(),"result":state.result,"error":state.error});
        self.transfer.report_verification(&mut snapshot);
        if let Some(progress) = file_phase {
            snapshot["phase_bytes"] = json!(if copying || completed {
                bytes
            } else {
                progress.bytes
            });
            snapshot["phase_total"] = json!(if copying || completed {
                total
            } else {
                progress.total
            });
        }
        snapshot
    }

    pub(super) fn finish(&self, result: &Result<Value>) {
        let mut state = self.state.lock().unwrap();
        state.status = match result {
            Ok(_) => TransferStatus::Succeeded,
            Err(error)
                if self.transfer.publication_started.load(Ordering::SeqCst)
                    && !self.transfer.published.load(Ordering::SeqCst)
                    && !error.is::<Conflict>()
                    && !error.chain().any(|cause| {
                        cause
                            .downcast_ref::<agent2ssh::transport::Error>()
                            .is_some_and(|error| {
                                matches!(
                                    error.kind(),
                                    agent2ssh::transport::ErrorKind::SftpStatus(_)
                                )
                            })
                    })
                    && !error.chain().any(|cause| {
                        cause
                            .downcast_ref::<io::Error>()
                            .is_some_and(|error| error.kind() == io::ErrorKind::AlreadyExists)
                    }) =>
            {
                TransferStatus::Unknown
            }
            Err(error)
                if error
                    .chain()
                    .any(|cause| cause.is::<tokio::task::JoinError>()) =>
            {
                TransferStatus::Unknown
            }
            Err(error) if self.transfer.was_cancelled(error) => TransferStatus::Paused,
            Err(_) => TransferStatus::Failed,
        };
        let receipt_state = match state.status {
            TransferStatus::Running => ReceiptState::Active,
            TransferStatus::Succeeded => ReceiptState::Succeeded,
            TransferStatus::Failed => ReceiptState::Failed,
            TransferStatus::Paused => ReceiptState::Paused,
            TransferStatus::Unknown => ReceiptState::Unknown,
        };
        if let Some(stage) = &self.exchange_stage {
            if matches!(
                state.status,
                TransferStatus::Paused | TransferStatus::Failed
            ) {
                if stage.checkpoint(self).is_err() {
                    tracing::warn!("exchange progress checkpoint unavailable");
                }
            }
        }
        self.receipts.finish(self.transfer.id, receipt_state);
        if matches!(
            state.status,
            TransferStatus::Succeeded | TransferStatus::Unknown
        ) {
            if let Some(stage) = &self.exchange_stage {
                stage.cleanup();
            }
        }
        state.error = result.as_ref().err().map(|e| format!("{e:#}"));
        state.result = result.as_ref().ok().cloned();
        state.finished_at = Some(Instant::now());
    }
}

pub(super) enum TransferOrigin {
    Terminal(Uuid),
    Managed {
        routes: TransferRoutes,
        remote: bool,
    },
}

pub(super) struct TransferRegistry {
    records: Mutex<HashMap<Uuid, Arc<TransferRecord>>>,
    exchange_root: PathBuf,
    receipts: Arc<Receipts>,
}

impl TransferRegistry {
    #[cfg(test)]
    pub(super) fn new() -> Self {
        Self {
            records: Mutex::new(HashMap::new()),
            receipts: Arc::new(Receipts::memory()),
            exchange_root: std::env::temp_dir().join(Uuid::new_v4().to_string()),
        }
    }

    pub(super) fn persistent(config_dir: &Path) -> Self {
        let registry = Self {
            exchange_root: config_dir.join("managed-exchanges"),
            records: Mutex::new(HashMap::new()),
            receipts: Arc::new(Receipts::persistent(config_dir, "transfer_receipts.json")),
        };
        registry.load_exchanges();
        registry
    }

    pub(super) fn begin(
        &self,
        auth: &AuthContext,
        host: String,
        source: String,
        operation: Operation,
        transfer: Arc<Transfer>,
        origin: TransferOrigin,
    ) -> Result<Arc<TransferRecord>, Failure> {
        let mut records = self.records.lock().unwrap();
        let id = transfer.id;
        let (terminal_id, expected_routes, remote) = match origin {
            TransferOrigin::Terminal(id) => (Some(id), None, false),
            TransferOrigin::Managed { routes, remote } => (None, Some(routes), remote),
        };
        let routes = TransferRoutes::resolve(&host, &operation)?;
        if expected_routes.is_some_and(|expected| expected != routes) {
            return Err(err(
                StatusCode::CONFLICT,
                "transfer routing changed during authorization; no transfer dispatched",
            ));
        }
        let fingerprint =
            operation.managed_receipt_identity(routes, transfer.directory_copy.get())?;
        records.retain(|_, record| record.retain_or_cleanup());
        let attempt = match records.get(&id) {
            Some(previous) => {
                if !previous.visible(auth)
                    || previous.remote != remote
                    || (remote && previous.owner != auth.principal)
                    || previous.host != host
                    || !previous.operation.same_transfer(&operation)
                    || terminal_id.is_none()
                        && previous.transfer.directory_copy.get() != transfer.directory_copy.get()
                {
                    return Err(err(
                        StatusCode::CONFLICT,
                        "transfer ID belongs to a different operation",
                    ));
                }
                let previous_status = previous.state.lock().unwrap().status;
                if operation.is_exchange() && previous_status == TransferStatus::Unknown {
                    return Err(err(
                        StatusCode::CONFLICT,
                        "exchange outcome unknown; automatic replay is unavailable",
                    ));
                }
                if matches!(
                    previous_status,
                    TransferStatus::Running | TransferStatus::Succeeded
                ) {
                    return Err(err(
                        StatusCode::CONFLICT,
                        "transfer is already running or completed",
                    ));
                }
                previous.attempt + 1
            }
            None => 1,
        };
        let destination = operation.destination(&host);
        if records.values().any(|record| {
            record.state.lock().unwrap().status == TransferStatus::Running
                && record.operation.destination(&record.host) == destination
        }) {
            return Err(err(
                StatusCode::CONFLICT,
                "another transfer is active for this destination",
            ));
        }
        if records.len() >= 128 && !records.contains_key(&id) {
            let oldest = records
                .iter()
                .filter_map(|(id, record)| {
                    record.state.lock().unwrap().finished_at.map(|at| (*id, at))
                })
                .min_by_key(|(_, at)| *at);
            if let Some((id, _)) = oldest {
                if let Some(stage) = records
                    .remove(&id)
                    .and_then(|record| record.exchange_stage.clone())
                {
                    stage.cleanup();
                }
            } else {
                return Err(err(
                    StatusCode::TOO_MANY_REQUESTS,
                    "transfer capacity reached",
                ));
            }
        }
        let existing_receipt = self.receipts.lookup(id)?;
        if operation.is_exchange() && !records.contains_key(&id) && existing_receipt.is_some() {
            return Err(err(
                StatusCode::CONFLICT,
                "exchange history or local staging unavailable; check the previous receipt",
            ));
        }
        let exchange_stage = if operation.is_exchange() {
            Some(
                match records
                    .get(&id)
                    .and_then(|record| record.exchange_stage.clone())
                {
                    Some(stage) => stage,
                    None => Arc::new(ExchangeStage::new(&self.exchange_root, id)?),
                },
            )
        } else {
            None
        };
        if let Some(previous) = existing_receipt {
            if matches!(previous.state, ReceiptState::Active | ReceiptState::Unknown)
                && !operation.is_resumable()
            {
                return Err(err(
                    StatusCode::CONFLICT,
                    "transfer outcome is unknown; only a matching staged resume is allowed",
                ));
            }
        }
        let previous = match self.receipts.reserve(id, auth, &host, fingerprint, true) {
            Ok(previous) => previous,
            Err(error) => {
                if !records.contains_key(&id) {
                    if let Some(stage) = &exchange_stage {
                        stage.cleanup();
                    }
                }
                return Err(error);
            }
        };
        transfer.require_existing_partial.store(
            matches!(previous, Some(ReceiptState::Active | ReceiptState::Unknown)),
            Ordering::SeqCst,
        );
        let record = Arc::new(TransferRecord {
            host,
            source,
            owner: auth.principal,
            route: routes.source,
            destination_route: routes.destination,
            exchange_stage,
            receipts: self.receipts.clone(),
            operation,
            transfer,
            terminal_id,
            remote,
            restored: false,
            started: Instant::now(),
            attempt,
            state: Mutex::new(TransferFinish {
                status: TransferStatus::Running,
                error: None,
                result: None,
                finished_at: None,
            }),
        });
        if let Some(stage) = &record.exchange_stage {
            if stage.checkpoint(&record).is_err() {
                self.receipts.finish(id, ReceiptState::Failed);
                return Err(err(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "Cannot save exchange checkpoint",
                ));
            }
        }
        records.insert(id, record.clone());
        Ok(record)
    }

    fn reap(&self) {
        self.records
            .lock()
            .unwrap()
            .retain(|_, record| record.retain_or_cleanup());
    }

    pub(super) fn get(&self, auth: &AuthContext, id: Uuid) -> Result<Arc<TransferRecord>, Failure> {
        self.reap();
        let record = self.records.lock().unwrap().get(&id).cloned();
        if let Some(record) = record.filter(|record| record.visible(auth)) {
            return Ok(record);
        }
        if let Some(receipt) = self
            .receipts
            .lookup(id)?
            .filter(|receipt| receipt.visible(auth))
        {
            let mut error = ErrorBody::coded(
                "transfer_result_unavailable",
                "transfer history expired or daemon restarted; check receipt before retrying",
            );
            error.details = Some(Box::new(
                json!({"transfer_id":id,"previous_status":receipt.state}),
            ));
            return Err((StatusCode::NOT_FOUND, Json(error)));
        }
        Err(missing_transfer())
    }

    pub(super) fn get_managed(
        &self,
        auth: &AuthContext,
        id: Uuid,
        remote: bool,
    ) -> Result<Arc<TransferRecord>, Failure> {
        if !remote {
            return self.get(auth, id);
        }
        self.reap();
        self.records
            .lock()
            .unwrap()
            .get(&id)
            .filter(|record| record.visible_from_remote(auth))
            .cloned()
            .ok_or_else(missing_transfer)
    }

    pub(super) fn list(&self, auth: &AuthContext, remote: bool) -> Vec<Value> {
        self.reap();
        self.records
            .lock()
            .unwrap()
            .values()
            .filter(|record| record.visible(auth) && (!remote || record.visible_from_remote(auth)))
            .map(|record| record.snapshot())
            .collect()
    }
}

impl Reservation {
    pub(super) fn track(&self) -> Arc<Transfer> {
        self.transfer.clone()
    }
}

#[derive(Deserialize)]
pub(super) struct ManagedTransferBody {
    host: String,
    #[serde(flatten)]
    operation: Operation,
    source: Option<String>,
    expected_routes: Option<Vec<ExpectedRoute>>,
    directory_copy: Option<directory_copy::DirectoryCopy>,
}

pub(super) fn managed_preflight_error((status, mut body): Failure) -> Failure {
    if status == StatusCode::TOO_MANY_REQUESTS {
        body.sftp_retry_after_secs = body
            .details
            .as_ref()
            .and_then(|details| details["retry_after_secs"].as_u64());
    }
    (status, body)
}

pub(super) async fn start_managed(
    s: AppState,
    auth: AuthContext,
    body: ManagedTransferBody,
    remote: bool,
) -> Result<Json<Value>, Failure> {
    start_managed_on_route(s, auth, body, remote, None).await
}

async fn start_managed_on_route(
    s: AppState,
    auth: AuthContext,
    body: ManagedTransferBody,
    remote: bool,
    resume_routes: Option<TransferRoutes>,
) -> Result<Json<Value>, Failure> {
    let operation = body
        .operation
        .resumable()
        .map_err(|error| err(StatusCode::BAD_REQUEST, error))?;
    let command = operation
        .command()
        .map_err(|error| err(StatusCode::BAD_REQUEST, error))?;
    let host = body.host;
    let same_host = operation.destination_host() == Some(host.as_str());
    if let Operation::Exchange {
        path,
        destination_path,
        ..
    } = &operation
    {
        if same_host && path == destination_path {
            return Err(err(
                StatusCode::BAD_REQUEST,
                "source and destination are the same file",
            ));
        }
    }
    if let Some(routes) = resume_routes {
        if TransferRoutes::resolve(&host, &operation)? != routes {
            return Err(err(
                StatusCode::CONFLICT,
                "transfer routing changed since pause",
            ));
        }
    }
    if let Some(preview) = &body.directory_copy {
        preview
            .validate_managed(&operation)
            .map_err(|error| err(StatusCode::BAD_REQUEST, error))?;
    }
    let destination = operation.destination_host();
    if remote {
        let peer = destination.ok_or_else(|| {
            err(
                StatusCode::BAD_REQUEST,
                "Remote managed transfers require two SSH endpoints",
            )
        })?;
        if agent2ssh::types::is_local_host(&host) || agent2ssh::types::is_local_host(peer) {
            return Err(err(StatusCode::BAD_REQUEST, "Select two SSH hosts"));
        }
    }
    let expected_routes = if let Some(routes) = resume_routes {
        routes
    } else if remote || same_host || body.directory_copy.is_some() {
        let expected = body
            .expected_routes
            .as_deref()
            .ok_or_else(|| err(StatusCode::BAD_REQUEST, "Expected the selected SSH routes"))?;
        TransferRoutes::bound(&host, destination, expected)?
    } else {
        TransferRoutes::resolve(&host, &operation)?
    };
    let source = super::source_or_env_for_request(body.source, "daemon")?;
    let pf = super::preflight_guarded_request(
        &s,
        operation.rate_class(),
        &auth,
        &host,
        super::host_tags(&host),
        source,
        &command,
        None,
        false,
        None,
        None,
    )
    .await
    .map_err(managed_preflight_error)?;
    let destination_preflight = if let Operation::Exchange {
        path,
        destination_host,
        destination_path,
        ..
    } = &operation
    {
        let upload_command = format!("sftp upload {host}:{path} -> {destination_path}");
        Some(
            super::preflight_guarded_request(
                &s,
                super::ExecutionClass::SftpWrite,
                &auth,
                destination_host,
                super::host_tags(destination_host),
                pf.source.clone(),
                &upload_command,
                None,
                false,
                None,
                None,
            )
            .await
            .map_err(managed_preflight_error)?,
        )
    } else {
        None
    };
    let id = operation
        .transfer_id()
        .expect("managed operation is transfer");
    let transfer = Arc::new(Transfer {
        id,
        managed_file: !operation.is_exchange(),
        ..Default::default()
    });
    transfer.set_phase("preparing", None);
    if let Some(preview) = body.directory_copy {
        let _ = transfer.directory_copy.set(preview);
    }
    let drain = s.drain_registry.register().await;
    let reservation = s.transfers.begin(
        &auth,
        host.clone(),
        pf.source.clone(),
        operation.clone(),
        transfer.clone(),
        TransferOrigin::Managed {
            routes: expected_routes,
            remote,
        },
    );
    let record = match reservation {
        Ok(record) => record,
        Err(error) => {
            drain.unregister().await;
            return Err(error);
        }
    };
    let hashes = HashPolicy::new(&s, &auth, &pf.source);
    let response = record.snapshot();
    let source_already_staged = record
        .exchange_stage
        .as_ref()
        .is_some_and(|stage| stage.digest.lock().unwrap().is_some());
    tokio::spawn(async move {
        let started = Instant::now();
        let shutdown = s.shutdown.clone();
        let stop = transfer.clone();
        let shutdown_watch = tokio::spawn(async move {
            shutdown.cancelled().await;
            stop.cancelled.store(true, Ordering::SeqCst);
        });
        let result = async {
            check_cancelled(&transfer)?;
            if operation.is_exchange() {
                return run_exchange(&record, &operation, &transfer, &hashes).await;
            }
            let attempt = || async {
                check_cancelled(&transfer)?;
                let (profile, session, sftp) = agent2ssh::core::open_managed_sftp(&host, 10).await?;
                let record_route = record.route;
                ensure!(
                    agent2ssh::connection::connection_identity(&profile)? == record_route,
                    "transfer host routing changed; reopen with the current host"
                );
                check_cancelled(&transfer)?;
                let transfer = transfer.clone();
                let operation = operation.clone();
                let hashes = hashes.clone();
                tokio::task::spawn_blocking(move || {
                    let attachment = Attachment::new(profile, session, record_route);
                    let result = run(&attachment, &hashes.bind(&attachment, &sftp), operation, Some(&transfer));
                    let _ = sftp.close();
                    result
                })
                .await
                .context("managed SFTP transfer worker failed")?
            };
            match attempt().await {
                Err(error) if matches!(operation, Operation::Upload { resume: true, .. })
                    && agent2ssh::transport::sftp_channel_lost(&error)
                    && !transfer.publication_started.load(Ordering::SeqCst)
                    && !transfer.cancelled.load(Ordering::SeqCst) => {
                    // One channel recovery inside the same reservation. The
                    // partial and pinned source/destination are revalidated
                    // below, and the entire staged file is verified before rename.
                    let bytes = transfer.bytes.load(Ordering::Relaxed);
                    transfer.set_phase("reconnecting", None);
                    *transfer.verification.lock().unwrap() = Verification::default();
                    *transfer.sha256.lock().unwrap() = None;
                    match attempt().await {
                        Err(retry) if transfer.was_cancelled(&retry) => Err(retry),
                        retry => retry.with_context(|| format!(
                            "SFTP channel disconnected at {bytes} reported bytes ({error:#}); managed upload recovery failed"
                        )),
                    }
                }
                result => result,
            }
        }
        .await;
        shutdown_watch.abort();
        let reason = format!(
            "transfer_id={id} {}",
            result
                .as_ref()
                .err()
                .map(|error| format!("{error:#}"))
                .unwrap_or_default()
        );
        let source_completed = record
            .exchange_stage
            .as_ref()
            .map(|stage| stage.digest.lock().unwrap().is_some())
            .unwrap_or_else(|| result.is_ok());
        if let (
            Some(destination_pf),
            Operation::Exchange {
                destination_host,
                destination_path,
                path,
                ..
            },
        ) = (destination_preflight, &record.operation)
        {
            if source_completed {
                agent2ssh::store::append_operation_audit(
                    &destination_pf.source,
                    destination_host,
                    &format!("sftp upload {host}:{path} -> {destination_path}"),
                    destination_pf.risk,
                    result.is_ok().then_some(0),
                    started.elapsed().as_millis(),
                    Some(&reason),
                );
            }
        }
        if !source_already_staged {
            agent2ssh::store::append_operation_audit(
                &pf.source,
                &host,
                &command,
                pf.risk,
                source_completed.then_some(0),
                started.elapsed().as_millis(),
                Some(&reason),
            );
        }
        record.finish(&result);
        drain.unregister().await;
    });
    Ok(Json(response))
}

fn verify_same_host_exchange_paths(sftp: &Sftp, source: &Path, destination: &Path) -> Result<()> {
    let source = sftp.canonicalize(source)?;
    let parent = destination
        .parent()
        .context("missing destination directory")?;
    let canonical_parent = sftp.canonicalize(parent)?;
    ensure!(
        Path::new(&canonical_parent) == parent,
        "exchange destination directory changed since preview"
    );
    let name = destination
        .file_name()
        .context("missing destination filename")?;
    ensure!(
        Path::new(&source) != Path::new(&canonical_parent).join(name),
        "source and destination are the same file"
    );
    Ok(())
}

async fn run_exchange(
    record: &TransferRecord,
    operation: &Operation,
    transfer: &Arc<Transfer>,
    hashes: &HashPolicy,
) -> Result<Value> {
    let Operation::Exchange {
        path,
        destination_host,
        destination_path,
        transfer_id,
        replace,
        expected_destination,
    } = operation
    else {
        bail!("exchange operation required");
    };
    let stage = record
        .exchange_stage
        .as_ref()
        .context("exchange staging unavailable")?;
    let local = stage.path()?;
    transfer.managed_exchange.store(true, Ordering::Relaxed);
    let dest_route = record.destination_route.context("missing exchange route")?;
    let same_host = record.host == *destination_host;
    if *replace && !stage.directory.join("destination.json").exists() {
        let (profile, session, sftp) =
            agent2ssh::core::open_bound_managed_sftp(destination_host, 10, dest_route).await?;
        let destination = destination_path.clone();
        let track = transfer.clone();
        let expected = expected_destination.clone();
        let source = path.clone();
        let hashes = hashes.clone();
        let version = tokio::task::spawn_blocking(move || {
            let attachment = Attachment::new(profile, session, dest_route);
            let sftp = hashes.bind(&attachment, &sftp);
            let path = Path::new(&destination);
            if same_host {
                verify_same_host_exchange_paths(&sftp, Path::new(&source), path)?;
            }
            if track.directory_copy.get().is_some() {
                directory_copy::remote_parent(&sftp, path)?;
            }
            let actual = remote_destination_version(&sftp, path, true, &track)?;
            if let Some(preview) = track.directory_copy.get() {
                preview.destination(&actual)?;
            }
            if let Some(expected) = expected {
                ensure!(
                    matches!(&actual, DestinationVersion::Existing { size, modified, .. }
                        if *size == expected.size && modified.map(|(seconds, _)| seconds) == expected.modified_unix),
                    "the remote destination changed since preview"
                );
            }
            Ok::<_, anyhow::Error>(actual)
        })
        .await??;
        stage.pin_destination(&version)?;
    }
    let saved_digest = stage.digest.lock().unwrap().clone();
    // A crash can occur after the private rename but before the phase
    // checkpoint. Validate the completed stage against the source below.
    let saved_digest = if saved_digest.is_none() && local.is_file() {
        let file = local.clone();
        let track = transfer.clone();
        Some(tokio::task::spawn_blocking(move || digest_reader(File::open(file)?, &track)).await??)
    } else {
        saved_digest
    };
    let digest = if let Some(digest) = saved_digest {
        let (profile, session, source) =
            agent2ssh::core::open_bound_managed_sftp(&record.host, 10, record.route).await?;
        let check = transfer.clone();
        let source_path = path.clone();
        let route = record.route;
        let hashes = hashes.clone();
        let actual = tokio::task::spawn_blocking(move || {
            let attachment = Attachment::new(profile, session, route);
            let path = Path::new(&source_path);
            if let Some(preview) = check.directory_copy.get() {
                directory_copy::remote_parent(&source, path)?;
                preview.remote_source(&source, path)?;
            }
            hashes.bind(&attachment, &source).digest(path, &check)
        })
        .await??;
        ensure!(
            actual == digest,
            "exchange source changed; refusing to resume"
        );
        digest
    } else {
        let (profile, session, sftp) =
            agent2ssh::core::open_bound_managed_sftp(&record.host, 10, record.route).await?;
        ensure!(
            agent2ssh::connection::connection_identity(&profile)? == record.route,
            "exchange source routing changed"
        );
        let track = transfer.clone();
        let path = path.clone();
        let local_path = local.clone();
        let id = *transfer_id;
        let route = record.route;
        let hashes = hashes.clone();
        let downloaded = tokio::task::spawn_blocking(move || {
            let attachment = Attachment::new(profile, session, route);
            let result = run(
                &attachment,
                &hashes.bind(&attachment, &sftp),
                Operation::Download {
                    path,
                    local_path: local_path.to_string_lossy().into_owned(),
                    transfer_id: id,
                    replace: false,
                    resume: true,
                    large_file: false,
                },
                Some(&track),
            );
            let _ = sftp.close();
            result
        })
        .await
        .context("exchange download worker failed")?;
        // The published file here is private staging, not the formal remote destination.
        transfer.publication_started.store(false, Ordering::SeqCst);
        transfer.published.store(false, Ordering::SeqCst);
        downloaded?;
        let digest = transfer
            .sha256
            .lock()
            .unwrap()
            .clone()
            .context("missing verified source digest")?;
        // Publish the phase marker only after clearing source-phase progress.
        transfer.resumed_from.store(0, Ordering::Relaxed);
        transfer.bytes.store(0, Ordering::Relaxed);
        *transfer.sha256.lock().unwrap() = None;
        digest
    };
    transfer.verification.lock().unwrap().start_upload_leg();
    *stage.digest.lock().unwrap() = Some(digest.clone());
    transfer.publication_started.store(false, Ordering::SeqCst);
    transfer.published.store(false, Ordering::SeqCst);
    transfer.resumed_from.store(0, Ordering::Relaxed);
    transfer.bytes.store(0, Ordering::Relaxed);
    *transfer.total.lock().unwrap() = Some(fs::metadata(&local)?.len());
    stage.checkpoint(record)?;
    *transfer.publishing_marker.lock().unwrap() = Some(stage.directory.join("publishing"));
    *transfer.sha256.lock().unwrap() = None;
    check_cancelled(transfer)?;
    let route = record
        .destination_route
        .context("missing destination routing identity")?;
    let (profile, session, sftp) =
        agent2ssh::core::open_bound_managed_sftp(destination_host, 10, route).await?;
    ensure!(
        agent2ssh::connection::connection_identity(&profile)? == route,
        "exchange destination routing changed"
    );
    let track = transfer.clone();
    let destination_path = destination_path.clone();
    let source_path = path.clone();
    let id = *transfer_id;
    let replace = *replace;
    let hashes = hashes.clone();
    tokio::task::spawn_blocking(move || {
        ensure!(
            digest_reader(File::open(&local)?, &track)? == digest,
            "exchange staging changed"
        );
        if same_host {
            verify_same_host_exchange_paths(
                &sftp,
                Path::new(&source_path),
                Path::new(&destination_path),
            )?;
        }
        let attachment = Attachment::new(profile, session, route);
        let result = run(
            &attachment,
            &hashes.bind(&attachment, &sftp),
            Operation::Upload {
                path: destination_path,
                local_path: local.to_string_lossy().into_owned(),
                transfer_id: id,
                replace,
                resume: true,
            },
            Some(&track),
        );
        let _ = sftp.close();
        result
    })
    .await
    .context("exchange upload worker failed")?
}

pub(super) async fn resume_managed(
    s: AppState,
    auth: AuthContext,
    id: Uuid,
    remote: bool,
) -> Result<Json<Value>, Failure> {
    let record = s.transfers.get_managed(&auth, id, remote)?;
    if !matches!(
        record.state.lock().unwrap().status,
        TransferStatus::Paused | TransferStatus::Failed
    ) {
        return Err(err(
            StatusCode::CONFLICT,
            "only a paused or failed transfer may resume",
        ));
    }
    let routes = TransferRoutes {
        source: record.route,
        destination: record.destination_route,
    };
    start_managed_on_route(
        s,
        auth,
        ManagedTransferBody {
            host: record.host.clone(),
            operation: record.operation.clone(),
            source: Some(record.source.clone()),
            expected_routes: None,
            directory_copy: record.transfer.directory_copy.get().cloned(),
        },
        record.remote,
        Some(routes),
    )
    .await
}

pub(super) fn pause_managed(
    s: &AppState,
    auth: &AuthContext,
    id: Uuid,
    remote: bool,
) -> Result<Json<Value>, Failure> {
    let record = s.transfers.get_managed(auth, id, remote)?;
    if record.state.lock().unwrap().status == TransferStatus::Running {
        record.transfer.cancelled.store(true, Ordering::SeqCst);
    }
    Ok(Json(record.snapshot()))
}

struct ProgressWriter<'a, W> {
    writer: W,
    transfer: &'a Transfer,
}

impl<W: Write> Write for ProgressWriter<'_, W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = self.writer.write(buf)?;
        self.transfer.bytes.fetch_add(n as u64, Ordering::Relaxed);
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.transfer.set_phase("closing", None);
        self.writer.flush()
    }
}

pub(super) async fn attachment(
    s: &AppState,
    auth: &AuthContext,
    id: Uuid,
) -> Result<Arc<Attachment>, Failure> {
    if let Some(link) = s
        .file_links
        .lock()
        .await
        .get(&id)
        .filter(|item| item.principal == auth.principal)
    {
        return Ok(link.files.clone());
    }
    s.terminal_inputs
        .lock()
        .await
        .get(&id)
        .filter(|endpoint| endpoint.principal == auth.principal)
        .and_then(|endpoint| endpoint.files.clone())
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "the terminal is no longer connected"))
}

fn missing_transfer() -> Failure {
    err(StatusCode::NOT_FOUND, "the transfer is no longer active")
}

pub(super) async fn find_transfer(
    s: &AppState,
    auth: &AuthContext,
    id: Uuid,
    transfer_id: Uuid,
) -> Result<Arc<Transfer>, Failure> {
    attachment(s, auth, id)
        .await?
        .transferring
        .lock()
        .unwrap()
        .as_ref()
        .filter(|track| track.id == transfer_id)
        .cloned()
        .ok_or_else(missing_transfer)
}

#[derive(Debug, thiserror::Error)]
#[error("the destination already exists or is no longer a regular file")]
struct Conflict;

pub(super) fn operation_failure(error: anyhow::Error) -> Failure {
    let status = if error.is::<ResumeRejected>() || error.is::<Conflict>() {
        StatusCode::CONFLICT
    } else if error
        .downcast_ref::<io::Error>()
        .is_some_and(|error| error.kind() == io::ErrorKind::Interrupted)
    {
        StatusCode::GONE
    } else {
        StatusCode::BAD_REQUEST
    };
    err(status, format!("{error:#}"))
}

#[derive(Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum EntryKind {
    Directory,
    Regular,
    Symlink,
    Other,
}

fn kind(stat: &FileStat) -> EntryKind {
    match stat.perm.map(|mode| mode & 0o170000) {
        Some(0o040000) => EntryKind::Directory,
        Some(0o100000) => EntryKind::Regular,
        Some(0o120000) => EntryKind::Symlink,
        _ => EntryKind::Other,
    }
}

#[derive(Serialize)]
struct Entry {
    name: String,
    kind: EntryKind,
    size: Option<u64>,
    modified_unix: Option<u64>,
}

fn listing(sftp: &Sftp, path: &Path) -> Result<Value> {
    let resolved = sftp.canonicalize(path)?;
    let path = Path::new(&resolved);
    let entries = sftp
        .readdir(path)?
        .into_iter()
        .filter_map(|(path, stat)| {
            let name = agent2ssh::core::sftp_child_name(&resolved, &path)?;
            Some(Entry {
                name: name.to_owned(),
                kind: kind(&stat),
                size: stat.size,
                modified_unix: stat.mtime,
            })
        })
        .collect::<Vec<_>>();
    Ok(json!({"path": resolved, "entries": entries}))
}

fn run(
    attachment: &Attachment,
    sftp: &TransferSftp<'_>,
    body: Operation,
    transfer: Option<&Transfer>,
) -> Result<Value> {
    attachment.check()?;
    match body {
        Operation::List { path } => return listing(sftp, Path::new(&path)),
        Operation::Mkdir { path } => sftp.mkdir(Path::new(&path), 0o755)?,
        Operation::Rename { path, to } => {
            let to = Path::new(&to);
            if sftp.lstat_optional(to)?.is_some() {
                return Err(Conflict.into());
            }
            sftp.rename(Path::new(&path), to, false)?;
        }
        Operation::Remove {
            path,
            directory,
            recursive,
        } => {
            let path = Path::new(&path);
            if recursive {
                ensure!(
                    sftp.lstat_optional(path)?
                        .is_some_and(|stat| kind(&stat) == EntryKind::Directory),
                    "recursive remove requires a real directory"
                );
                ensure!(
                    sftp.canonicalize(path)? != "/",
                    "cannot remove the remote root"
                );
                agent2ssh::core::remove_sftp_tree(sftp, &path.to_string_lossy(), || {
                    ensure!(
                        !attachment.closed.load(Ordering::SeqCst),
                        "terminal has closed"
                    );
                    Ok(())
                })?;
            } else if directory {
                sftp.rmdir(path)?;
            } else {
                sftp.unlink(path)?;
            }
        }
        Operation::Upload {
            path,
            local_path,
            transfer_id,
            replace,
            resume,
        } => {
            let track = transfer.context("no active transfer")?;
            let chunk = upload_chunk_for_server(attachment.session.banner().as_deref());
            let bytes = agent2ssh::core::with_sftp_destination_lock(
                &attachment.profile,
                sftp,
                Path::new(&path),
                true,
                60,
                &track.cancelled,
                || {
                    upload(
                        attachment,
                        sftp,
                        Path::new(&local_path),
                        Path::new(&path),
                        replace,
                        track,
                        chunk,
                        resume,
                        transfer_id,
                    )
                },
            )?;
            return Ok(track.file_result(bytes));
        }
        Operation::Download {
            path,
            local_path,
            transfer_id,
            replace,
            resume,
            large_file,
        } => {
            let track = transfer.context("no active transfer")?;
            let bytes = agent2ssh::core::with_sftp_destination_lock(
                &attachment.profile,
                sftp,
                Path::new(&local_path),
                false,
                60,
                &track.cancelled,
                || {
                    download(
                        attachment,
                        sftp,
                        Path::new(&path),
                        Path::new(&local_path),
                        replace,
                        track,
                        resume,
                        transfer_id,
                        large_file || track.managed_exchange.load(Ordering::Relaxed),
                    )
                },
            )?;
            let mut result = track.file_result(bytes);
            result["sha256"] = json!(*track.sha256.lock().unwrap());
            return Ok(result);
        }
        Operation::Exchange { .. } => bail!("exchange requires a managed transfer"),
        Operation::DirectoryFingerprint { path } => {
            let sha256 = directory_copy::fingerprint(sftp, Path::new(&path))?;
            return Ok(json!({"ok": true, "sha256": sha256}));
        }
        Operation::Read { path, max_bytes } => {
            return read_preview(sftp, Path::new(&path), max_bytes);
        }
    }
    Ok(json!({"ok": true}))
}

fn check_cancelled(transfer: &Transfer) -> Result<()> {
    if transfer.cancelled.load(Ordering::SeqCst) {
        bail!(io::Error::new(
            io::ErrorKind::Interrupted,
            "transfer cancelled"
        ));
    }
    Ok(())
}

fn remote_destination_mode(
    sftp: &Sftp,
    path: &Path,
    replace: bool,
) -> Result<Option<agent2ssh::core::SftpWriteMetadata>> {
    match sftp.lstat_optional(path)? {
        Some(mut stat) if replace && kind(&stat) == EntryKind::Regular => {
            // Transfer replacement keeps the destination's ordinary rwx bits,
            // as local download replacement does. Direct content writes use
            // the full metadata-preserving contract separately.
            stat.perm = stat.perm.map(|mode| mode & !0o7000);
            Ok(Some(agent2ssh::core::SftpWriteMetadata::from_stat(&stat)?))
        }
        None if !replace => Ok(None),
        _ => Err(Conflict.into()),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum DestinationVersion {
    Missing,
    Existing {
        size: Option<u64>,
        modified: Option<(u64, u32)>,
        mode: Option<u32>,
        uid: Option<u32>,
        gid: Option<u32>,
        sha256: String,
    },
}

fn remote_destination_version(
    sftp: &TransferSftp<'_>,
    path: &Path,
    replace: bool,
    transfer: &Transfer,
) -> Result<DestinationVersion> {
    let stat = match sftp.lstat_optional(path)? {
        None if transfer.can_create(replace) => return Ok(DestinationVersion::Missing),
        Some(stat) if replace && kind(&stat) == EntryKind::Regular => stat,
        _ => return Err(Conflict.into()),
    };
    transfer.set_phase("checking_destination", stat.size);
    let digest = sftp.destination_digest(path, transfer)?;
    let current = sftp
        .lstat_optional(path)?
        .context("destination disappeared while checking content")?;
    ensure!(
        stat.size == current.size
            && stat.mtime == current.mtime
            && stat.perm == current.perm
            && stat.uid == current.uid
            && stat.gid == current.gid,
        "remote destination changed while checking content"
    );
    Ok(DestinationVersion::Existing {
        size: stat.size,
        modified: stat.mtime.map(|secs| (secs, 0)),
        mode: stat.perm,
        uid: stat.uid,
        gid: stat.gid,
        sha256: digest,
    })
}

fn local_destination_version(
    path: &Path,
    replace: bool,
    transfer: &Transfer,
) -> Result<DestinationVersion> {
    let stat = match fs::symlink_metadata(path) {
        Err(error) if error.kind() == io::ErrorKind::NotFound && transfer.can_create(replace) => {
            return Ok(DestinationVersion::Missing)
        }
        Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error.into()),
        Ok(stat) if replace && stat.is_file() => stat,
        _ => return Err(Conflict.into()),
    };
    transfer.set_phase("checking_destination", Some(stat.len()));
    let digest = digest_reader(File::open(path)?, transfer)?;
    let current = fs::symlink_metadata(path)?;
    ensure!(
        current.is_file()
            && current.len() == stat.len()
            && local_mtime(&current) == local_mtime(&stat)
            && current.permissions() == stat.permissions(),
        "local destination changed while checking content"
    );
    #[cfg(unix)]
    let (mode, uid, gid) = {
        use std::os::unix::fs::MetadataExt;
        (Some(stat.mode()), Some(stat.uid()), Some(stat.gid()))
    };
    #[cfg(not(unix))]
    let (mode, uid, gid) = (Some(u32::from(stat.permissions().readonly())), None, None);
    Ok(DestinationVersion::Existing {
        size: Some(stat.len()),
        modified: local_mtime(&stat),
        mode,
        uid,
        gid,
        sha256: digest,
    })
}

fn ensure_destination(original: &DestinationVersion, current: DestinationVersion) -> Result<()> {
    if *original == current {
        Ok(())
    } else {
        Err(resume_rejected("destination changed before publication"))
    }
}

fn local_destination_permissions(path: &Path, replace: bool) -> Result<Option<fs::Permissions>> {
    match fs::symlink_metadata(path) {
        Ok(stat) if replace && stat.is_file() => {
            let permissions = stat.permissions();
            #[cfg(unix)]
            let permissions = {
                use std::os::unix::fs::PermissionsExt;
                fs::Permissions::from_mode(permissions.mode() & 0o777)
            };
            Ok(Some(permissions))
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound && !replace => Ok(None),
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error.into()),
        _ => Err(Conflict.into()),
    }
}

const DEFAULT_READ_BYTES: u64 = 1024 * 1024;
const MAX_READ_BYTES: u64 = 4 * 1024 * 1024;
const RESUME_META_VERSION: u32 = 1;
const MAX_RESUME_META_BYTES: u64 = 64 * 1024;

/// A binary sample is one that carries a NUL byte or bytes that are not UTF-8.
/// When the sample is only a prefix of a larger file, an incomplete trailing
/// code point is not treated as binary; the rest must still decode.
fn looks_binary(sample: &[u8], complete: bool) -> bool {
    if sample.contains(&0) {
        return true;
    }
    match std::str::from_utf8(sample) {
        Ok(_) => false,
        Err(error) => error.error_len().is_some() || complete,
    }
}

/// Read a regular remote file for read-only preview on the terminal's own SFTP
/// attachment. Only text up to `maxBytes` is returned; larger files and binary
/// content answer metadata only.
fn read_preview(sftp: &Sftp, path: &Path, max_bytes: Option<u64>) -> Result<Value> {
    let limit = max_bytes.unwrap_or(DEFAULT_READ_BYTES);
    ensure!(
        (1..=MAX_READ_BYTES).contains(&limit),
        "maxBytes must be between 1 and {MAX_READ_BYTES}"
    );
    let stat = sftp
        .lstat_optional(path)?
        .context("the preview path does not exist")?;
    ensure!(
        kind(&stat) == EntryKind::Regular,
        "only regular files can be previewed"
    );
    let size = stat.size.context("could not determine file size")?;
    let truncated = size > limit;
    let budget = size.min(limit);
    let mut file = sftp.open(path)?;
    let mut content = Vec::with_capacity(budget.min(1024 * 1024) as usize);
    let mut buffer = [0u8; 64 * 1024];
    while (content.len() as u64) < budget {
        let want = (budget - content.len() as u64).min(buffer.len() as u64) as usize;
        let read = file.read(&mut buffer[..want])?;
        if read == 0 {
            break;
        }
        content.extend_from_slice(&buffer[..read]);
    }
    ensure!(
        content.len() as u64 == budget,
        "the file changed while it was being previewed"
    );
    let binary = looks_binary(&content, !truncated);
    let mut body = json!({
        "ok": true,
        "size": size,
        "truncated": truncated,
        "binary": binary,
    });
    if !truncated && !binary {
        let text = String::from_utf8(content)
            .map_err(|_| anyhow::anyhow!("the preview sample was not valid UTF-8"))?;
        body["content"] = Value::String(text);
    }
    Ok(body)
}

/// A resume request that cannot continue the existing state. The error message
/// starts with `resume_rejected:` and the HTTP layer answers 409.
#[derive(Debug, thiserror::Error)]
#[error("{0}")]
struct ResumeRejected(String);

fn resume_rejected(message: impl Into<String>) -> anyhow::Error {
    anyhow::Error::new(ResumeRejected(format!(
        "resume_rejected: {}",
        message.into()
    )))
}

/// Sidecar metadata that ties a partial file to one transfer, one source
/// version and one destination. The sidecar is written beside the partial file
/// (never the formal destination) and is removed only after publication.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
struct ResumeMeta {
    version: u32,
    transfer_id: Uuid,
    operation: String,
    host: String,
    source_path: String,
    destination_path: String,
    source_size: u64,
    source_mtime_secs: u64,
    source_mtime_nanos: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    destination_version: Option<DestinationVersion>,
}

/// Where a resume request starts. A validated partial file of length zero is
/// `Existing { offset: 0 }`, not `Fresh`: the file already exists and must be
/// opened for writing, never exclusively created again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ResumeState {
    Fresh,
    Existing { offset: u64 },
}

impl ResumeState {
    fn offset(self) -> u64 {
        match self {
            Self::Fresh => 0,
            Self::Existing { offset } => offset,
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn validate_resume_meta(
    meta: &ResumeMeta,
    transfer_id: Uuid,
    operation: &str,
    host: &str,
    source_path: &str,
    destination_path: &str,
    current_size: u64,
    current_mtime: (u64, u32),
    existing_len: u64,
    allow_complete: bool,
) -> Result<u64> {
    if meta.version != RESUME_META_VERSION {
        return Err(resume_rejected(format!(
            "unsupported metadata version {}",
            meta.version
        )));
    }
    if meta.transfer_id != transfer_id {
        return Err(resume_rejected(
            "the partial file belongs to a different transfer id",
        ));
    }
    if meta.operation != operation
        || meta.host != host
        || meta.source_path != source_path
        || meta.destination_path != destination_path
    {
        return Err(resume_rejected(
            "the partial file belongs to a different source or destination",
        ));
    }
    if meta.source_size != current_size {
        return Err(resume_rejected(format!(
            "the source size changed since the partial transfer started ({} -> {current_size})",
            meta.source_size
        )));
    }
    if (meta.source_mtime_secs, meta.source_mtime_nanos) != current_mtime {
        return Err(resume_rejected(
            "the source modification time changed since the partial transfer started",
        ));
    }
    // A managed pause or channel loss can land after the last WRITE but
    // before publication. Only a pinned pair can resume directly into
    // verification. Legacy terminal sidecars still require a shorter prefix.
    let complete =
        allow_complete && meta.destination_version.is_some() && existing_len == current_size;
    if existing_len >= current_size && !complete {
        return Err(resume_rejected(format!(
            "the partial file is {existing_len} bytes, not smaller than the {current_size}-byte source"
        )));
    }
    Ok(existing_len)
}

fn local_mtime(meta: &fs::Metadata) -> Option<(u64, u32)> {
    let modified = meta.modified().ok()?.duration_since(UNIX_EPOCH).ok()?;
    Some((modified.as_secs(), modified.subsec_nanos()))
}

fn remote_resume_paths(remote: &Path, transfer_id: Uuid) -> Result<(String, String)> {
    let remote_path = remote.to_str().context("invalid remote path")?;
    let (parent, _) = remote_path
        .rsplit_once('/')
        .context("invalid remote path")?;
    Ok((
        format!("{parent}/.agent2ssh-{transfer_id}.resume.part"),
        format!("{parent}/.agent2ssh-{transfer_id}.resume.json"),
    ))
}

fn local_resume_paths(local: &Path, transfer_id: Uuid) -> Result<(PathBuf, PathBuf)> {
    let parent = local.parent().context("invalid local path")?;
    Ok((
        parent.join(format!(".agent2ssh-{transfer_id}.resume.part")),
        parent.join(format!(".agent2ssh-{transfer_id}.resume.json")),
    ))
}

fn read_remote_resume_meta(sftp: &Sftp, meta_path: &str) -> Result<Option<ResumeMeta>> {
    let Some(stat) = sftp.lstat_optional(Path::new(meta_path))? else {
        return Ok(None);
    };
    if kind(&stat) != EntryKind::Regular {
        return Err(resume_rejected("the resume metadata is not a regular file"));
    }
    let len = stat
        .size
        .context("could not determine resume metadata size")?;
    if len > MAX_RESUME_META_BYTES {
        return Err(resume_rejected("the resume metadata is too large"));
    }
    let mut file = sftp.open(Path::new(meta_path))?;
    let mut raw = String::new();
    file.read_to_string(&mut raw).map_err(|error| {
        resume_rejected(format!("the resume metadata could not be read: {error}"))
    })?;
    serde_json::from_str::<ResumeMeta>(&raw)
        .map(Some)
        .map_err(|error| resume_rejected(format!("the resume metadata is not valid: {error}")))
}

fn write_remote_resume_meta(sftp: &Sftp, meta_path: &str, meta: &ResumeMeta) -> Result<()> {
    let data = serde_json::to_vec(meta)?;
    let mut file = sftp
        .open_mode(
            Path::new(meta_path),
            OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::EXCLUSIVE,
            0o600,
            OpenType::File,
        )
        .map_err(|error| resume_rejected(format!("could not create resume metadata: {error}")))?;
    file.write_all(&data)
        .map_err(|error| resume_rejected(format!("could not write resume metadata: {error}")))?;
    file.flush()
        .map_err(|error| resume_rejected(format!("could not flush resume metadata: {error}")))?;
    file.close()
        .map_err(|error| resume_rejected(format!("could not close resume metadata: {error}")))?;
    Ok(())
}

fn read_local_resume_meta(meta_path: &Path) -> Result<Option<ResumeMeta>> {
    let stat = match fs::symlink_metadata(meta_path) {
        Ok(stat) => stat,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    if !stat.is_file() {
        return Err(resume_rejected("the resume metadata is not a regular file"));
    }
    if stat.len() > MAX_RESUME_META_BYTES {
        return Err(resume_rejected("the resume metadata is too large"));
    }
    let raw = fs::read_to_string(meta_path)?;
    serde_json::from_str::<ResumeMeta>(&raw)
        .map(Some)
        .map_err(|error| resume_rejected(format!("the resume metadata is not valid: {error}")))
}

fn create_local_resume_file(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path)
}

fn write_local_resume_meta(meta_path: &Path, meta: &ResumeMeta) -> Result<()> {
    let data = serde_json::to_vec(meta)?;
    let mut file = create_local_resume_file(meta_path)
        .map_err(|error| resume_rejected(format!("could not create resume metadata: {error}")))?;
    file.write_all(&data)
        .map_err(|error| resume_rejected(format!("could not write resume metadata: {error}")))?;
    file.flush()
        .map_err(|error| resume_rejected(format!("could not flush resume metadata: {error}")))?;
    Ok(())
}

fn publish_local_noclobber(part: &Path, local: &Path) -> Result<()> {
    match fs::hard_link(part, local) {
        Ok(()) => {
            let _ = fs::remove_file(part);
            Ok(())
        }
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => Err(Conflict.into()),
        Err(error) => Err(error.into()),
    }
}

fn digest_reader(mut reader: impl Read, transfer: &Transfer) -> Result<String> {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    let mut buffer = [0u8; 65536];
    loop {
        check_cancelled(transfer)?;
        let size = reader.read(&mut buffer)?;
        if size == 0 {
            break;
        }
        hash.update(&buffer[..size]);
        if transfer.managed_file {
            transfer.phase.lock().unwrap().bytes += size as u64;
        }
    }
    Ok(hex::encode(hash.finalize()))
}

fn verify_transfer(
    sftp: &TransferSftp<'_>,
    remote: &Path,
    local: &Path,
    transfer: &Transfer,
) -> Result<()> {
    let total = *transfer.total.lock().unwrap();
    transfer.set_phase("verifying", total);
    let remote_hash = sftp.digest(remote, transfer)?;
    transfer.set_phase("verifying_local", total);
    let local_hash = digest_reader(File::open(local)?, transfer).context("verifying local file")?;
    if remote_hash != local_hash {
        return Err(resume_rejected(
            "staged content verification failed; formal destination was not published",
        ));
    }
    *transfer.sha256.lock().unwrap() = Some(local_hash);
    Ok(())
}

fn require_resume_size(size: Option<u64>) -> Result<u64> {
    size.ok_or_else(|| resume_rejected("the source size is unknown"))
}

#[allow(clippy::too_many_arguments)]
fn upload(
    attachment: &Attachment,
    sftp: &TransferSftp<'_>,
    local: &Path,
    remote: &Path,
    replace: bool,
    transfer: &Transfer,
    chunk: usize,
    resume: bool,
    transfer_id: Uuid,
) -> Result<u64> {
    attachment.check()?;
    let condition = transfer.directory_copy.get();
    let exchange = transfer.managed_exchange.load(Ordering::Relaxed);
    if condition.is_some() {
        directory_copy::transfer_parents(sftp, remote, local, exchange)?;
    }
    let destination_version = remote_destination_version(sftp, remote, replace, transfer)?;
    if let Some(condition) = condition {
        condition.destination(&destination_version)?;
    }
    if let Some(path) = transfer.publishing_marker.lock().unwrap().as_ref() {
        if replace {
            let pinned = fs::read(path.with_file_name("destination.json"))?;
            ensure_destination(
                &serde_json::from_slice(&pinned)?,
                destination_version.clone(),
            )?;
        }
    }
    // Permission to replace is not a reason to overwrite a file that
    // appears later. A missing destination always uses exclusive rename.
    let replace = matches!(destination_version, DestinationVersion::Existing { .. });
    let destination_metadata = remote_destination_mode(sftp, remote, replace)?;
    let source_meta = fs::symlink_metadata(local)?;
    ensure!(
        source_meta.is_file(),
        "upload source must be a regular file"
    );
    if let Some(condition) = condition.filter(|_| !exchange) {
        condition.local_source(&source_meta)?;
    }
    let size = source_meta.len();
    let mut input = File::open(local)?;
    *transfer.total.lock().unwrap() = Some(size);
    // Use string joining for the remote side even when the daemon runs on Windows.
    let remote_path = remote.to_str().context("invalid remote path")?;
    let (parent, _) = remote_path
        .rsplit_once('/')
        .context("invalid remote path")?;

    if !resume {
        let stage_name = format!("{parent}/.agent2ssh-{}.part", Uuid::new_v4());
        let stage = Path::new(&stage_name);
        let mut output = sftp.open_mode(
            stage,
            OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::EXCLUSIVE,
            // The unpublished replacement must not be more readable than its
            // destination. Apply the current destination mode after copying.
            if replace { 0o600 } else { 0o644 },
            OpenType::File,
        )?;
        let copied = (|| {
            let bytes = copy_cancellable_with_chunk(
                &mut input,
                &mut ProgressWriter {
                    writer: &mut output,
                    transfer,
                },
                &transfer.cancelled,
                chunk,
            )?;
            ensure!(
                bytes == size,
                "the upload source changed size during the transfer"
            );
            ensure_destination(
                &destination_version,
                remote_destination_version(sftp, remote, replace, transfer)?,
            )?;
            check_cancelled(transfer)?;
            if let Some(metadata) = destination_metadata {
                metadata
                    .preserve_on(&mut output)
                    .context("could not apply the destination file permissions and ownership")?;
            }
            output.close()?;
            attachment.check()?;
            check_cancelled(transfer)?;
            if condition.is_some() {
                directory_copy::transfer_parents(sftp, remote, local, exchange)?;
            }
            transfer.publication_started.store(true, Ordering::SeqCst);
            if replace {
                sftp.replace_file(stage, remote)?;
            } else {
                sftp.rename(stage, remote, false)?;
            }
            transfer.published.store(true, Ordering::SeqCst);
            Ok(bytes)
        })();
        if copied.is_err() {
            let _ = sftp.unlink(stage);
        }
        return copied;
    }

    let source_mtime = local_mtime(&source_meta)
        .ok_or_else(|| resume_rejected("the local source modification time is unavailable"))?;
    let (part_name, meta_name) = remote_resume_paths(remote, transfer_id)?;
    let part = Path::new(&part_name);
    let part_stat = sftp.lstat_optional(part)?;
    let meta_value = read_remote_resume_meta(sftp, &meta_name)?;
    let source_path = local.to_string_lossy().into_owned();
    let resume_state = match (part_stat, meta_value) {
        (None, None) => {
            if transfer.require_existing_partial.load(Ordering::SeqCst) {
                return Err(resume_rejected(
                    "previous transfer outcome is unknown and no matching partial exists",
                ));
            }
            ResumeState::Fresh
        }
        (Some(part_stat), Some(meta)) => {
            if let Some(original) = &meta.destination_version {
                ensure_destination(original, destination_version.clone())?;
            }
            if kind(&part_stat) != EntryKind::Regular {
                return Err(resume_rejected("the partial file is not a regular file"));
            }
            let existing_len = part_stat
                .size
                .context("could not determine the partial file size")?;
            let offset = validate_resume_meta(
                &meta,
                transfer_id,
                "upload",
                &attachment.profile.name,
                &source_path,
                remote_path,
                size,
                source_mtime,
                existing_len,
                transfer.managed_file || exchange,
            )?;
            // If this channel drops (including during verification of a
            // complete partial), recovery must find the same pinned pair.
            transfer
                .require_existing_partial
                .store(true, Ordering::SeqCst);
            ResumeState::Existing { offset }
        }
        (Some(_), None) => {
            return Err(resume_rejected(
                "a partial file exists without its metadata",
            ))
        }
        (None, Some(_)) => {
            return Err(resume_rejected(
                "resume metadata exists without the partial file",
            ))
        }
    };
    let offset = resume_state.offset();
    transfer.resumed_from.store(offset, Ordering::Relaxed);
    transfer.bytes.store(offset, Ordering::Relaxed);
    transfer.set_phase("uploading", Some(size));
    // A full partial needs no WRITE handle, seek or flush.
    let copied = if matches!(resume_state, ResumeState::Existing { offset } if offset == size) {
        0
    } else {
        input.seek(SeekFrom::Start(offset))?;

        let mut output = match resume_state {
            ResumeState::Fresh => {
                let file = sftp.open_mode(
                    part,
                    OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::EXCLUSIVE,
                    if replace { 0o600 } else { 0o644 },
                    OpenType::File,
                )?;
                let meta = ResumeMeta {
                    version: RESUME_META_VERSION,
                    transfer_id,
                    operation: "upload".into(),
                    host: attachment.profile.name.clone(),
                    source_path,
                    destination_path: remote_path.to_string(),
                    source_size: size,
                    source_mtime_secs: source_mtime.0,
                    source_mtime_nanos: source_mtime.1,
                    destination_version: Some(destination_version.clone()),
                };
                if let Err(error) = write_remote_resume_meta(sftp, &meta_name, &meta) {
                    let _ = sftp.unlink(part);
                    return Err(error);
                }
                transfer
                    .require_existing_partial
                    .store(true, Ordering::SeqCst);
                file
            }
            ResumeState::Existing { offset } => {
                let mut file = sftp.open_mode(part, OpenFlags::WRITE, 0o600, OpenType::File)?;
                file.seek(SeekFrom::Start(offset))?;
                file
            }
        };

        let mut reader = (&mut input).take(size - offset);
        let copied = copy_cancellable_with_chunk(
            &mut reader,
            &mut ProgressWriter {
                writer: &mut output,
                transfer,
            },
            &transfer.cancelled,
            chunk,
        );
        // A cancelled write may still have data in the SFTP pipeline. Close
        // before publishing the pause offset, then use the actual staged length.
        if let Err(error) = copied {
            let _ = output.close();
            if let Ok(Some(stat)) = sftp.lstat_optional(part) {
                if let Some(size) = stat.size {
                    transfer.bytes.store(size, Ordering::Relaxed);
                }
            }
            return Err(error.into());
        }
        output.close().context("closing staged upload")?;
        copied?
    };
    let after = fs::symlink_metadata(local)?;
    if after.len() != size || local_mtime(&after) != Some(source_mtime) || copied != size - offset {
        return Err(resume_rejected(
            "the upload source changed during the transfer",
        ));
    }
    verify_transfer(sftp, part, local, transfer)?;
    let after_verify = fs::symlink_metadata(local)?;
    if after_verify.len() != size || local_mtime(&after_verify) != Some(source_mtime) {
        return Err(resume_rejected(
            "the upload source changed during verification",
        ));
    }
    ensure_destination(
        &destination_version,
        remote_destination_version(sftp, remote, replace, transfer)?,
    )?;
    transfer.set_phase("publishing", None);
    if let Some(metadata) = destination_metadata {
        let mut staged = sftp.open_mode(part, OpenFlags::WRITE, 0, OpenType::File)?;
        metadata
            .preserve_on(&mut staged)
            .context("could not apply the destination file permissions and ownership")?;
        staged.close()?;
    }
    attachment.check()?;
    check_cancelled(transfer)?;
    if let Some(marker) = transfer.publishing_marker.lock().unwrap().as_ref() {
        agent2ssh::store::write_private_json(marker, &transfer.id)?;
    }
    if condition.is_some() {
        directory_copy::transfer_parents(sftp, remote, local, exchange)?;
    }
    transfer.publication_started.store(true, Ordering::SeqCst);
    if replace {
        sftp.replace_file(part, remote)?;
    } else {
        sftp.rename(part, remote, false)?;
    }
    transfer.published.store(true, Ordering::SeqCst);
    let _ = sftp.unlink(Path::new(&meta_name));
    Ok(copied)
}

#[allow(clippy::too_many_arguments)]
#[allow(clippy::too_many_arguments)]
fn download(
    attachment: &Attachment,
    sftp: &TransferSftp<'_>,
    remote: &Path,
    local: &Path,
    replace: bool,
    transfer: &Transfer,
    resume: bool,
    transfer_id: Uuid,
    allow_large: bool,
) -> Result<u64> {
    const MAX_DOWNLOAD: u64 = 100 * 1024 * 1024;
    attachment.check()?;
    let condition = transfer.directory_copy.get();
    let exchange = transfer.managed_exchange.load(Ordering::Relaxed);
    if let Some(condition) = condition {
        directory_copy::transfer_parents(sftp, remote, local, exchange)?;
        condition.remote_source(sftp, remote)?;
    }
    let destination_version = local_destination_version(local, replace, transfer)?;
    let replace = matches!(destination_version, DestinationVersion::Existing { .. });
    if let Some(condition) = condition.filter(|_| !exchange) {
        condition.destination(&destination_version)?;
    }
    ensure!(
        sftp.lstat_optional(remote)?
            .is_some_and(|stat| kind(&stat) == EntryKind::Regular),
        "download source must be a regular file"
    );
    let mut input = sftp.open(remote)?;
    let handle_stat = input.stat()?;
    let size = if resume {
        require_resume_size(handle_stat.size)?
    } else {
        handle_stat
            .size
            .context("could not determine remote file size")?
    };
    ensure!(
        size <= MAX_DOWNLOAD || allow_large,
        "SFTP download is capped at 100 MiB per file"
    );
    *transfer.total.lock().unwrap() = Some(size);

    if !resume {
        let mut stage = tempfile::Builder::new()
            .prefix(".agent2ssh-")
            .suffix(".part")
            .tempfile_in(local.parent().context("invalid local path")?)?;
        let bytes = copy_cancellable(
            &mut input.take(MAX_DOWNLOAD + 1),
            &mut ProgressWriter {
                writer: stage.as_file_mut(),
                transfer,
            },
            &transfer.cancelled,
        )?;
        ensure!(
            bytes == size,
            "the download source changed size during the transfer"
        );
        ensure_destination(
            &destination_version,
            local_destination_version(local, replace, transfer)?,
        )?;
        let permissions = local_destination_permissions(local, replace)?;
        check_cancelled(transfer)?;
        if let Some(permissions) = permissions {
            stage
                .as_file()
                .set_permissions(permissions)
                .context("could not apply the destination file permissions")?;
        }
        attachment.check()?;
        check_cancelled(transfer)?;
        if condition.is_some() {
            directory_copy::transfer_parents(sftp, remote, local, exchange)?;
        }
        transfer.publication_started.store(true, Ordering::SeqCst);
        if replace {
            stage.persist(local)?;
        } else {
            stage.persist_noclobber(local)?;
        }
        transfer.published.store(true, Ordering::SeqCst);
        return Ok(bytes);
    }

    let remote_path = remote.to_str().context("invalid remote path")?;
    let local_path = local.to_string_lossy().into_owned();
    let source_mtime = handle_stat
        .mtime
        .map(|secs| (secs, 0u32))
        .ok_or_else(|| resume_rejected("the remote source modification time is unavailable"))?;
    let (part, meta_path) = local_resume_paths(local, transfer_id)?;
    let part_stat = match fs::symlink_metadata(&part) {
        Ok(stat) => Some(stat),
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        Err(error) => return Err(error.into()),
    };
    let meta_value = read_local_resume_meta(&meta_path)?;
    let resume_state = match (part_stat, meta_value) {
        (None, None) => {
            if transfer.require_existing_partial.load(Ordering::SeqCst) {
                return Err(resume_rejected(
                    "previous transfer outcome is unknown and no matching partial exists",
                ));
            }
            ResumeState::Fresh
        }
        (Some(stat), Some(meta)) => {
            if let Some(original) = &meta.destination_version {
                ensure_destination(original, destination_version.clone())?;
            }
            if !stat.is_file() {
                return Err(resume_rejected(
                    "the local partial file is not a regular file",
                ));
            }
            let offset = validate_resume_meta(
                &meta,
                transfer_id,
                "download",
                &attachment.profile.name,
                remote_path,
                &local_path,
                size,
                source_mtime,
                stat.len(),
                transfer.managed_file || exchange,
            )?;
            ResumeState::Existing { offset }
        }
        (Some(_), None) => {
            return Err(resume_rejected(
                "a partial file exists without its metadata",
            ))
        }
        (None, Some(_)) => {
            return Err(resume_rejected(
                "resume metadata exists without the partial file",
            ))
        }
    };
    let offset = resume_state.offset();
    transfer.resumed_from.store(offset, Ordering::Relaxed);
    transfer.bytes.store(offset, Ordering::Relaxed);

    transfer.set_phase("downloading", Some(size));
    let mut stage = match resume_state {
        ResumeState::Fresh => {
            let file = create_local_resume_file(&part).map_err(|error| {
                resume_rejected(format!("could not create the local partial file: {error}"))
            })?;
            let meta = ResumeMeta {
                version: RESUME_META_VERSION,
                transfer_id,
                operation: "download".into(),
                host: attachment.profile.name.clone(),
                source_path: remote_path.to_string(),
                destination_path: local_path,
                source_size: size,
                source_mtime_secs: source_mtime.0,
                source_mtime_nanos: source_mtime.1,
                destination_version: Some(destination_version.clone()),
            };
            if let Err(error) = write_local_resume_meta(&meta_path, &meta) {
                let _ = fs::remove_file(&part);
                return Err(error);
            }
            file
        }
        ResumeState::Existing { .. } => {
            OpenOptions::new()
                .write(true)
                .open(&part)
                .map_err(|error| {
                    resume_rejected(format!("could not open the local partial file: {error}"))
                })?
        }
    };
    stage.seek(SeekFrom::Start(offset))?;
    input.seek(SeekFrom::Start(offset))?;

    let remaining = size - offset;
    let mut reader = (&mut input).take(remaining);
    let bytes = copy_cancellable(
        &mut reader,
        &mut ProgressWriter {
            writer: &mut stage,
            transfer,
        },
        &transfer.cancelled,
    )?;
    if bytes != remaining {
        return Err(resume_rejected(
            "the download source changed size during the transfer",
        ));
    }
    drop(stage);
    verify_transfer(sftp, remote, &part, transfer)?;
    let after = sftp
        .lstat_optional(remote)?
        .context("download source disappeared during transfer")?;
    if after.size != Some(size) || after.mtime.map(|secs| (secs, 0u32)) != Some(source_mtime) {
        return Err(resume_rejected(
            "the download source changed during transfer",
        ));
    }
    ensure_destination(
        &destination_version,
        local_destination_version(local, replace, transfer)?,
    )?;
    transfer.set_phase("publishing", None);
    let permissions = local_destination_permissions(local, replace)?;
    check_cancelled(transfer)?;
    if let Some(permissions) = permissions {
        fs::set_permissions(&part, permissions)?;
    }
    attachment.check()?;
    check_cancelled(transfer)?;
    if condition.is_some() {
        directory_copy::transfer_parents(sftp, remote, local, exchange)?;
    }
    transfer.publication_started.store(true, Ordering::SeqCst);
    if replace {
        agent2ssh::store::replace_file_atomic(&part, local)?;
    } else {
        publish_local_noclobber(&part, local)?;
    }
    transfer.published.store(true, Ordering::SeqCst);
    let _ = fs::remove_file(&meta_path);
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_binary_detection_handles_nul_invalid_and_split_utf8() {
        assert!(!looks_binary(b"plain utf-8 text\n", true));
        assert!(looks_binary(b"text\0more", true));
        assert!(looks_binary(&[0xff, 0xfe, 0x00], true));
        assert!(looks_binary(&[0xff, 0xfe], true));
        // A truncated sample that ends in the middle of a multi-byte character
        // is not binary; a complete file with those bytes is.
        let partial = "héllo".as_bytes()[..2].to_vec();
        assert!(!looks_binary(&partial, false));
        assert!(looks_binary(&partial, true));
    }

    fn sample_meta() -> ResumeMeta {
        ResumeMeta {
            version: RESUME_META_VERSION,
            transfer_id: Uuid::new_v4(),
            operation: "upload".into(),
            host: "fixture".into(),
            source_path: "/tmp/source.bin".into(),
            destination_path: "/remote/dest.bin".into(),
            source_size: 1000,
            source_mtime_secs: 1_700_000_000,
            source_mtime_nanos: 123,
            destination_version: None,
        }
    }

    #[test]
    fn full_partial_requires_managed_mode_and_pinned_destination() {
        let mut meta = sample_meta();
        let validate = |m: &ResumeMeta, length, managed| {
            validate_resume_meta(
                m,
                m.transfer_id,
                &m.operation,
                &m.host,
                &m.source_path,
                &m.destination_path,
                m.source_size,
                (m.source_mtime_secs, m.source_mtime_nanos),
                length,
                managed,
            )
        };
        assert!(validate(&meta, 1000, true).is_err());
        meta.destination_version = Some(DestinationVersion::Missing);
        assert!(validate(&meta, 1000, false).is_err());
        assert!(validate(&meta, 1001, true).is_err());
        assert_eq!(validate(&meta, 1000, true).unwrap(), 1000);
        meta.source_size = 0;
        assert_eq!(validate(&meta, 0, true).unwrap(), 0);
    }

    #[test]
    fn resume_meta_accepts_matching_source_and_partial() {
        let meta = sample_meta();
        let offset = validate_resume_meta(
            &meta,
            meta.transfer_id,
            "upload",
            "fixture",
            "/tmp/source.bin",
            "/remote/dest.bin",
            1000,
            (1_700_000_000, 123),
            400,
            false,
        )
        .expect("matching resume state must be accepted");
        assert_eq!(offset, 400);
    }

    #[test]
    fn resume_meta_rejections_are_explicit_resume_rejected_errors() {
        let meta = sample_meta();
        let other_id = Uuid::new_v4();
        let cases: Vec<(&str, Result<u64>)> = vec![
            (
                "metadata version",
                validate_resume_meta(
                    &ResumeMeta {
                        version: 99,
                        ..meta.clone()
                    },
                    meta.transfer_id,
                    "upload",
                    "fixture",
                    "/tmp/source.bin",
                    "/remote/dest.bin",
                    1000,
                    (1_700_000_000, 123),
                    400,
                    false,
                ),
            ),
            (
                "different transfer id",
                validate_resume_meta(
                    &meta,
                    other_id,
                    "upload",
                    "fixture",
                    "/tmp/source.bin",
                    "/remote/dest.bin",
                    1000,
                    (1_700_000_000, 123),
                    400,
                    false,
                ),
            ),
            (
                "different operation",
                validate_resume_meta(
                    &meta,
                    meta.transfer_id,
                    "download",
                    "fixture",
                    "/tmp/source.bin",
                    "/remote/dest.bin",
                    1000,
                    (1_700_000_000, 123),
                    400,
                    false,
                ),
            ),
            (
                "different host",
                validate_resume_meta(
                    &meta,
                    meta.transfer_id,
                    "upload",
                    "other",
                    "/tmp/source.bin",
                    "/remote/dest.bin",
                    1000,
                    (1_700_000_000, 123),
                    400,
                    false,
                ),
            ),
            (
                "different source",
                validate_resume_meta(
                    &meta,
                    meta.transfer_id,
                    "upload",
                    "fixture",
                    "/tmp/other.bin",
                    "/remote/dest.bin",
                    1000,
                    (1_700_000_000, 123),
                    400,
                    false,
                ),
            ),
            (
                "different destination",
                validate_resume_meta(
                    &meta,
                    meta.transfer_id,
                    "upload",
                    "fixture",
                    "/tmp/source.bin",
                    "/remote/other.bin",
                    1000,
                    (1_700_000_000, 123),
                    400,
                    false,
                ),
            ),
            (
                "source size changed",
                validate_resume_meta(
                    &meta,
                    meta.transfer_id,
                    "upload",
                    "fixture",
                    "/tmp/source.bin",
                    "/remote/dest.bin",
                    1001,
                    (1_700_000_000, 123),
                    400,
                    false,
                ),
            ),
            (
                "source mtime changed",
                validate_resume_meta(
                    &meta,
                    meta.transfer_id,
                    "upload",
                    "fixture",
                    "/tmp/source.bin",
                    "/remote/dest.bin",
                    1000,
                    (1_700_000_001, 123),
                    400,
                    false,
                ),
            ),
            (
                "partial equals source size",
                validate_resume_meta(
                    &meta,
                    meta.transfer_id,
                    "upload",
                    "fixture",
                    "/tmp/source.bin",
                    "/remote/dest.bin",
                    1000,
                    (1_700_000_000, 123),
                    1000,
                    false,
                ),
            ),
            (
                "partial larger than source",
                validate_resume_meta(
                    &meta,
                    meta.transfer_id,
                    "upload",
                    "fixture",
                    "/tmp/source.bin",
                    "/remote/dest.bin",
                    1000,
                    (1_700_000_000, 123),
                    1200,
                    false,
                ),
            ),
        ];
        for (label, result) in cases {
            let error = result.expect_err(label);
            assert!(
                error.is::<ResumeRejected>(),
                "{label} must be a ResumeRejected, got {error:#}"
            );
            let text = format!("{error:#}");
            assert!(
                text.starts_with("resume_rejected: "),
                "{label} must carry the resume_rejected marker: {text}"
            );
        }
    }

    #[test]
    fn resume_state_distinguishes_fresh_from_existing_zero_offset() {
        assert_eq!(ResumeState::Fresh.offset(), 0);
        let existing = ResumeState::Existing { offset: 0 };
        assert_eq!(existing.offset(), 0);
        assert_ne!(ResumeState::Fresh, existing);
        assert_eq!(ResumeState::Existing { offset: 7 }.offset(), 7);
    }

    #[test]
    fn resume_requires_a_known_source_size() {
        let error = require_resume_size(None).expect_err("unknown size must be rejected");
        assert!(error.is::<ResumeRejected>());
        assert!(format!("{error:#}").contains("source size is unknown"));
        assert_eq!(require_resume_size(Some(7)).unwrap(), 7);
    }
}

/// A desktop client sends bytes instead of asking this server to open a path
/// on its own filesystem. Transfer reservation and SFTP publication are shared
/// with the terminal's existing file path.
#[derive(Deserialize)]
pub(super) struct ClientBytes {
    operation: ClientByteOperation,
    path: String,
    pub(super) transfer_id: Uuid,
    #[serde(default)]
    replace: bool,
    content_base64: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum ClientByteOperation {
    Upload,
    Download,
}

impl ClientBytes {
    pub(super) fn rate_class(&self) -> super::ExecutionClass {
        match self.operation {
            ClientByteOperation::Download => super::ExecutionClass::SftpRead,
            ClientByteOperation::Upload => super::ExecutionClass::SftpWrite,
        }
    }

    pub(super) fn command(&self) -> Result<String> {
        validate_entry(&self.path)?;
        let operation = match self.operation {
            ClientByteOperation::Upload => "upload",
            ClientByteOperation::Download => "download",
        };
        Ok(format!("sftp {operation} {}", self.path))
    }
}

impl Attachment {
    pub(super) fn transfer_client_bytes(
        &self,
        body: ClientBytes,
        reservation: Reservation,
        limit: usize,
        hashes: &HashPolicy,
    ) -> Result<Value> {
        use base64::{engine::general_purpose::STANDARD, Engine as _};
        let track = &reservation.transfer;
        self.check()?;
        check_cancelled(track)?;
        let path = Path::new(&body.path);
        self.with_advanced_sftp(|sftp| match body.operation {
            ClientByteOperation::Upload => {
                let payload =
                    STANDARD.decode(body.content_base64.context("Upload content is required")?)?;
                ensure!(
                    payload.len() <= limit,
                    "client transfer exceeds {limit} bytes"
                );
                let mut stage = tempfile::NamedTempFile::new()?;
                stage.write_all(&payload)?;
                stage.as_file().sync_data()?;
                let chunk = upload_chunk_for_server(self.session.banner().as_deref());
                let bytes = agent2ssh::core::with_sftp_destination_lock(
                    &self.profile,
                    sftp,
                    path,
                    true,
                    60,
                    &track.cancelled,
                    || {
                        upload(
                            self,
                            &hashes.bind(self, sftp),
                            stage.path(),
                            path,
                            body.replace,
                            track,
                            chunk,
                            false,
                            body.transfer_id,
                        )
                    },
                )?;
                Ok(json!({"ok": true, "bytes": bytes}))
            }
            ClientByteOperation::Download => {
                ensure!(
                    sftp.lstat_optional(path)?
                        .is_some_and(|stat| kind(&stat) == EntryKind::Regular),
                    "download source must be a regular file"
                );
                let mut input = sftp.open(path)?;
                let size = input
                    .stat()?
                    .size
                    .context("could not determine remote file size")?;
                ensure!(
                    size <= limit as u64,
                    "client transfer exceeds {limit} bytes"
                );
                *track.total.lock().unwrap() = Some(size);
                let mut data = Vec::with_capacity(size as usize);
                let bytes = copy_cancellable(
                    &mut std::io::Read::by_ref(&mut input).take(size + 1),
                    &mut ProgressWriter {
                        writer: &mut data,
                        transfer: track,
                    },
                    &track.cancelled,
                )?;
                ensure!(
                    bytes == size,
                    "the download source changed size during the transfer"
                );
                check_cancelled(track)?;
                self.check()?;
                Ok(json!({"ok": true, "bytes": bytes, "content_base64": STANDARD.encode(data)}))
            }
        })
    }
}
