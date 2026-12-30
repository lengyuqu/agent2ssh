//! Bounded client pages over the terminal's existing SSH transport.
use super::*;
#[path = "terminal_stream_checkpoint.rs"]
mod checkpoint;
use agent2ssh::route_binding::ExpectedRoute;
use axum::extract::{Extension, Path as ExtractPath, State};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use checkpoint::{Checkpoint, Durable, PageIntent, SavedContents};
use sha2::{Digest, Sha256};
use std::{sync::LazyLock, time::SystemTime};
use tokio::sync::Mutex as AsyncMutex;

pub(crate) const PAGE: usize = 512 * 1024;
pub(crate) const WIRE_LIMIT: usize = PAGE.div_ceil(3) * 4 + 64 * 1024;
const MAX_RECORDS: usize = 128;
const SOURCE: &str = "native-remote";
static RECOVERY_STREAMS: LazyLock<Streams> = LazyLock::new(Streams::default);

#[derive(Default)]
pub(super) struct Streams(AsyncMutex<HashMap<Uuid, Arc<Slot>>>);

#[derive(Default)]
struct Slot {
    record: Arc<AsyncMutex<Record>>,
    track: Transfer,
}

#[derive(Deserialize)]
pub(crate) struct Request {
    transfer_id: Uuid,
    #[serde(default)]
    recoverable: bool,
    #[serde(flatten)]
    operation: Operation,
}

#[derive(Deserialize)]
#[serde(tag = "operation", rename_all = "snake_case")]
enum Operation {
    Begin {
        direction: Direction,
        path: String,
        replace: bool,
        size: Option<u64>,
        expected_route: ExpectedRoute,
        expected_version: Option<VersionHint>,
        directory_plan: Option<DirectoryPlan>,
    },
    Status,
    Pause,
    Resume,
    Recover {
        offset: u64,
        sha256: String,
    },
    UploadChunk {
        offset: u64,
        content_base64: String,
    },
    DownloadChunk {
        offset: u64,
    },
    Finish {
        sha256: Option<String>,
    },
    Verify,
}

/// A directory preview pins the reviewed parent and the overwritten
/// destination. The Mac path and local filesystem metadata stay on the Mac.
#[derive(Deserialize)]
struct DirectoryPlan {
    overwrite_hash: Option<String>,
}

impl DirectoryPlan {
    fn check(&self, destination: &DestinationVersion) -> Result<()> {
        match (&self.overwrite_hash, destination) {
            (None, DestinationVersion::Missing) => Ok(()),
            (Some(expected), DestinationVersion::Existing { sha256, .. }) if sha256 == expected => {
                Ok(())
            }
            _ => anyhow::bail!("directory destination changed since preview"),
        }
    }
}

#[derive(Deserialize)]
struct VersionHint {
    size: Option<u64>,
    modified_unix: Option<f64>,
}

impl VersionHint {
    fn check(&self, current: FileStat) -> Result<()> {
        let matches = self.size.is_none_or(|size| current.size == Some(size))
            && self
                .modified_unix
                .is_none_or(|mtime| current.mtime.map(|value| value as f64) == Some(mtime));
        if kind(&current) == EntryKind::Regular && matches {
            Ok(())
        } else {
            Err(resume_rejected(
                "the remote file changed after the directory listing",
            ))
        }
    }
}

#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Direction {
    Upload,
    Download,
}

#[derive(Default)]
struct Record {
    started: Option<Started>,
    completed_at: Option<Instant>,
}

struct Started {
    requested: String,
    canonical: String,
    expected_route: ExpectedRoute,
    command: String,
    preflight: Option<super::super::PreflightResult>,
    active_terminal: Option<Uuid>,
    durable: Option<Durable>,
    started_at: Instant,
    total: u64,
    offset: u64,
    resumed_from: u64,
    paused: bool,
    outcome: Outcome,
    contents: Contents,
}

#[derive(Clone, Copy, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Outcome {
    #[default]
    Staged,
    PublicationUnknown,
    Finished,
}

enum Contents {
    Upload {
        stage: String,
        destination: DestinationVersion,
        replace: bool,
        hash: Sha256,
    },
    Download(SourceVersion),
}

#[derive(Clone, Deserialize, Serialize, PartialEq, Eq)]
struct SourceVersion {
    size: u64,
    mtime: u64,
    perm: Option<u32>,
    uid: Option<u32>,
    gid: Option<u32>,
}

impl SourceVersion {
    fn new(stat: &FileStat) -> Result<Self> {
        ensure!(
            kind(stat) == EntryKind::Regular,
            "download requires a regular file"
        );
        Ok(Self {
            size: stat.size.context("download source size unavailable")?,
            mtime: stat
                .mtime
                .context("download source modification time unavailable")?,
            perm: stat.perm,
            uid: stat.uid,
            gid: stat.gid,
        })
    }

    fn check(&self, stat: &FileStat) -> Result<()> {
        if Self::new(stat).is_ok_and(|current| current == *self) {
            Ok(())
        } else {
            Err(resume_rejected("the remote source changed"))
        }
    }
}

fn coded(status: StatusCode, code: &str, message: impl std::fmt::Display) -> Failure {
    (status, Json(ErrorBody::coded(code, message.to_string())))
}

fn conflict(message: impl std::fmt::Display) -> Failure {
    coded(StatusCode::CONFLICT, "sftp_conflict", message)
}

fn unavailable() -> Failure {
    coded(
        StatusCode::NOT_FOUND,
        "sftp_stream_missing",
        "The transfer is no longer held by this terminal.",
    )
}

fn outcome_unknown() -> Failure {
    coded(
        StatusCode::BAD_GATEWAY,
        "sftp_publication_unknown",
        "File publication has no confirmed receipt. Verify the original target before proceeding.",
    )
}

fn transfer_error(error: anyhow::Error) -> Failure {
    if error.is::<Conflict>() || error.is::<ResumeRejected>() {
        conflict(format!("{error:#}"))
    } else if error
        .downcast_ref::<io::Error>()
        .is_some_and(|error| error.kind() == io::ErrorKind::Interrupted)
    {
        coded(
            StatusCode::GONE,
            "sftp_stream_paused",
            "The transfer is paused.",
        )
    } else {
        super::super::sftp_err(error)
    }
}

pub(crate) fn check_route(
    attachment: &Attachment,
    expected: &ExpectedRoute,
) -> Result<(), Failure> {
    let validate = || -> Result<()> {
        attachment.check()?;
        let config = agent2ssh::store::load_config()?;
        ensure!(
            agent2ssh::route_binding::route_from_config(&config, &attachment.profile.name)?
                == *expected,
            "terminal host route does not match expected_route"
        );
        Ok(())
    };
    validate().map_err(|error| coded(StatusCode::CONFLICT, "route_changed", format!("{error:#}")))
}

pub(crate) fn canonical_path(sftp: &Sftp, path: &str) -> Result<(String, String)> {
    validate_entry(path)?;
    let (parent, name) = path.rsplit_once('/').context("invalid file path")?;
    let parent = sftp.canonicalize(Path::new(if parent.is_empty() { "/" } else { parent }))?;
    let file = format!("{}/{name}", parent.trim_end_matches('/'));
    Ok((parent, file))
}

impl Streams {
    async fn acquire(&self, id: Uuid, can_load: bool) -> Result<Arc<Slot>, Failure> {
        let mut records = self.0.lock().await;
        if let Some(record) = records.get(&id) {
            return Ok(record.clone());
        }
        if !can_load {
            return Err(unavailable());
        }
        if records.len() >= MAX_RECORDS {
            let oldest = records
                .iter()
                .filter_map(|(id, record)| {
                    let value = record.record.try_lock().ok()?;
                    value.completed_at.map(|finished| (*id, finished))
                })
                .min_by_key(|(_, finished)| *finished);
            let Some((id, _)) = oldest else {
                return Err(coded(
                    StatusCode::TOO_MANY_REQUESTS,
                    "sftp_stream_limit",
                    "This terminal has too many incomplete file transfers.",
                ));
            };
            records.remove(&id);
        }
        let record = Arc::new(Slot {
            track: Transfer {
                id,
                ..Default::default()
            },
            ..Default::default()
        });
        records.insert(id, record.clone());
        Ok(record)
    }
}

pub(crate) async fn handle(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    ExtractPath(terminal): ExtractPath<Uuid>,
    Json(request): Json<Request>,
) -> Result<Json<Value>, Failure> {
    use super::super::{
        append_operation_audit, host_tags, preflight_guarded_request, require_admin,
    };
    require_admin(&auth)?;
    let attachment = attachment(&state, &auth, terminal).await?;
    let id = request.transfer_id;
    let hashes = HashPolicy::new(&state, &auth, SOURCE);
    let streams = if request.recoverable {
        &*RECOVERY_STREAMS
    } else {
        &attachment.client_streams
    };
    let slot = streams
        .acquire(
            id,
            request.recoverable || matches!(request.operation, Operation::Begin { .. }),
        )
        .await?;
    if !request.recoverable && matches!(request.operation, Operation::Pause) {
        slot.track.cancelled.store(true, Ordering::SeqCst);
    }

    // A detached worker keeps a request's offset and publication receipt even
    // when its HTTP client disappears after sending the request.
    tokio::spawn(async move {
        let mut record = slot.record.clone().lock_owned().await;
        // An ID known to a previous attachment or daemon must never begin again.
        if request.recoverable && record.started.is_none() {
            record.completed_at = Some(Instant::now());
            if let Some(durable) = Durable::open(id).map_err(transfer_error)? {
                record.started = Some(Started::restore(durable));
            }
        }
        if let Operation::Begin {
            direction,
            path,
            replace,
            size,
            expected_route,
            expected_version,
            directory_plan,
        } = request.operation
        {
            if record.started.is_some() {
                return Err(conflict("The transfer already exists; read its status."));
            }
            record.completed_at = Some(Instant::now());
            validate_entry(&path).map_err(transfer_error)?;
            check_route(&attachment, &expected_route)?;
            if direction == Direction::Upload && size.is_none() {
                return Err(err(StatusCode::BAD_REQUEST, "Upload size is required."));
            }
            let host = &attachment.profile.name;
            let verb = if direction == Direction::Upload {
                "upload"
            } else {
                "download"
            };
            let command = format!("sftp {verb} {path}");
            let preflight = preflight_guarded_request(
                &state,
                if direction == Direction::Upload {
                    agent2ssh::limits::ExecutionClass::SftpWrite
                } else {
                    agent2ssh::limits::ExecutionClass::SftpRead
                },
                &auth,
                host,
                host_tags(host),
                SOURCE.into(),
                &command,
                None,
                false,
                None,
                None,
            )
            .await
            .map_err(managed_preflight_error)?;
            let drain = state.drain_registry.register().await;
            let outcome = tokio::task::spawn_blocking(move || {
                let started_at = Instant::now();
                check_route(&attachment, &expected_route)?;
                super::super::reject_if_gate_paused(
                    &preflight.source,
                    &attachment.profile.name,
                    &command,
                )?;
                let binding = if request.recoverable {
                    Some(attachment.stream_identity().map_err(transfer_error)?)
                } else {
                    None
                };
                let outcome = attachment.with_advanced_sftp(|sftp| {
                    check_cancelled(&slot.track)?;
                    let (_, canonical) = canonical_path(sftp, &path)?;
                    if let Some(expected) = expected_version {
                        expected.check(source_stat(sftp, Path::new(&canonical))?)?;
                    }
                    let sftp = &hashes.bind(&attachment, sftp);
                    let (canonical, total, contents) = begin(
                        sftp,
                        id,
                        direction,
                        &path,
                        size,
                        replace,
                        &slot.track,
                        directory_plan.as_ref(),
                    )?;
                    let durable = if let Some((host_key, connection)) = binding {
                        let saved = match &contents {
                            Contents::Upload {
                                stage,
                                destination,
                                replace,
                                ..
                            } => SavedContents::Upload {
                                stage: stage.clone(),
                                destination: destination.clone(),
                                replace: *replace,
                                prefix: hex::encode(Sha256::digest([])),
                                pending: None,
                            },
                            Contents::Download(source) => SavedContents::Download {
                                source: source.clone(),
                                sha256: source_digest(
                                    sftp,
                                    Path::new(&canonical),
                                    source,
                                    total,
                                    &slot.track,
                                )?,
                            },
                        };
                        let result = Durable::create(
                            id,
                            Checkpoint {
                                version: 1,
                                principal: auth.principal,
                                host_key,
                                connection,
                                updated: SystemTime::now(),
                                route: expected_route.clone(),
                                requested: path.clone(),
                                canonical: canonical.clone(),
                                total,
                                offset: 0,
                                outcome: Outcome::Staged,
                                contents: saved,
                            },
                        );
                        if result.is_err() {
                            if let Contents::Upload { stage, .. } = &contents {
                                let _ = sftp.unlink(Path::new(stage));
                            }
                        }
                        Some(result?)
                    } else {
                        None
                    };
                    Ok((canonical, total, contents, durable))
                });
                if let Err(error) = &outcome {
                    append_operation_audit(
                        &preflight.source,
                        &attachment.profile.name,
                        &command,
                        preflight.risk,
                        None,
                        started_at.elapsed().as_millis(),
                        Some(&format!("{error:#}")),
                    );
                }
                let (canonical, total, contents, durable) = outcome.map_err(transfer_error)?;
                let started = Started {
                    requested: path,
                    canonical,
                    expected_route,
                    command,
                    preflight: Some(preflight),
                    active_terminal: Some(terminal),
                    durable,
                    started_at,
                    total,
                    offset: 0,
                    resumed_from: 0,
                    paused: false,
                    outcome: Outcome::Staged,
                    contents,
                };
                let mut reply = started.reply();
                slot.track.report_verification(&mut reply);
                record.started = Some(started);
                record.completed_at = None;
                Ok(Json(reply))
            })
            .await;
            drain.unregister().await;
            return outcome.map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?;
        }

        let started = record.started.as_mut().ok_or_else(unavailable)?;
        check_route(&attachment, &started.expected_route)?;
        let recovering = matches!(request.operation, Operation::Recover { .. });
        if let Some(durable) = &started.durable {
            let bound = &durable.checkpoint;
            let (host_key, connection) = attachment.stream_identity().map_err(transfer_error)?;
            if bound.principal != auth.principal
                || bound.connection != connection
                || bound.host_key != host_key
            {
                return Err(conflict(
                    "The transfer belongs to a different SSH endpoint or source.",
                ));
            }
            let read_only = matches!(request.operation, Operation::Status | Operation::Verify);
            if !read_only && durable.expired() {
                return Err(conflict(
                    "The checkpoint expired; verify the original paths.",
                ));
            }
            if !read_only && !recovering && started.active_terminal != Some(terminal) {
                return Err(conflict(
                    "Check the saved transfer and explicitly resume it on this terminal.",
                ));
            }
        } else if recovering {
            return Err(unavailable());
        }
        let recovered_preflight = if recovering && started.outcome == Outcome::Staged {
            let host = &attachment.profile.name;
            Some(
                preflight_guarded_request(
                    &state,
                    agent2ssh::limits::ExecutionClass::SftpWrite,
                    &auth,
                    host,
                    host_tags(host),
                    SOURCE.into(),
                    &started.command,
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
        let drain = state.drain_registry.register().await;
        let outcome = tokio::task::spawn_blocking(move || {
            let started = record.started.as_mut().ok_or_else(unavailable)?;
            let was_finished = started.outcome == Outcome::Finished;
            if recovering && recovered_preflight.is_some() {
                started.preflight = recovered_preflight;
            }
            let reply = started.run(&attachment, &slot.track, request.operation, &hashes);
            let rebound = recovering && reply.is_ok();
            if rebound {
                started.active_terminal = Some(terminal);
            }
            if !was_finished && started.outcome == Outcome::Finished {
                if let Some(preflight) = &started.preflight {
                    append_operation_audit(
                        &preflight.source,
                        &attachment.profile.name,
                        &started.command,
                        preflight.risk,
                        Some(0),
                        started.started_at.elapsed().as_millis(),
                        None,
                    );
                }
                record.completed_at = Some(Instant::now());
            } else if rebound {
                record.completed_at = None;
            }
            reply.map(|mut value| {
                slot.track.report_verification(&mut value);
                Json(value)
            })
        })
        .await;
        drain.unregister().await;
        outcome.map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
    })
    .await
    .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
}

#[allow(clippy::too_many_arguments)]
fn begin(
    sftp: &TransferSftp<'_>,
    id: Uuid,
    direction: Direction,
    path: &str,
    size: Option<u64>,
    replace: bool,
    track: &Transfer,
    plan: Option<&DirectoryPlan>,
) -> Result<(String, u64, Contents)> {
    let (parent, canonical) = canonical_path(sftp, path)?;
    if let Some(plan) = plan {
        ensure!(
            canonical == path,
            "directory location changed since preview"
        );
        ensure!(
            plan.overwrite_hash.is_some() == (direction == Direction::Upload && replace),
            "upload replacement requires the reviewed destination digest"
        );
    }
    let target = Path::new(&canonical);
    match direction {
        Direction::Upload => {
            let total = size.context("upload size is required")?;
            let destination = remote_destination_version(sftp, target, replace, track)?;
            if let Some(plan) = plan {
                plan.check(&destination)?;
            }
            check_cancelled(track)?;
            let stage = format!(
                "{}/.agent2ssh-client-{id}.part",
                parent.trim_end_matches('/')
            );
            let file = sftp.open_mode(
                Path::new(&stage),
                OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::EXCLUSIVE,
                0o600,
                OpenType::File,
            )?;
            file.close()?;
            Ok((
                canonical,
                total,
                Contents::Upload {
                    stage,
                    destination,
                    replace,
                    hash: Sha256::new(),
                },
            ))
        }
        Direction::Download => {
            let version = SourceVersion::new(&source_stat(sftp, target)?)?;
            Ok((canonical, version.size, Contents::Download(version)))
        }
    }
}

impl Started {
    fn restore(durable: Durable) -> Self {
        let saved = &durable.checkpoint;
        let (verb, contents) = match &saved.contents {
            SavedContents::Upload {
                stage,
                destination,
                replace,
                ..
            } => (
                "upload",
                Contents::Upload {
                    stage: stage.clone(),
                    destination: destination.clone(),
                    replace: *replace,
                    hash: Sha256::new(),
                },
            ),
            SavedContents::Download { source, .. } => {
                ("download", Contents::Download(source.clone()))
            }
        };
        Self {
            requested: saved.requested.clone(),
            canonical: saved.canonical.clone(),
            expected_route: saved.route.clone(),
            command: format!("sftp {verb} {}", saved.requested),
            preflight: None,
            active_terminal: None,
            started_at: Instant::now(),
            total: saved.total,
            offset: saved.offset,
            resumed_from: 0,
            paused: true,
            outcome: saved.outcome,
            contents,
            durable: Some(durable),
        }
    }

    fn reply(&self) -> Value {
        let status = match self.outcome {
            Outcome::Finished => "finished",
            Outcome::PublicationUnknown => "unconfirmed",
            Outcome::Staged if self.paused => "paused",
            Outcome::Staged => "staged",
        };
        let recoverable = self
            .durable
            .as_ref()
            .is_some_and(|durable| !durable.expired());
        let sha256 = self
            .durable
            .as_ref()
            .and_then(|durable| match &durable.checkpoint.contents {
                SavedContents::Upload { prefix, .. } => Some(prefix),
                SavedContents::Download { sha256, .. } => Some(sha256),
            });
        json!({
            "ok": true,
            "recoverable": recoverable,
            "sha256": sha256,
            "status": status,
            "bytes": self.offset,
            "total": self.total,
            "resumed_from": self.resumed_from,
        })
    }

    fn run(
        &mut self,
        attachment: &Attachment,
        track: &Transfer,
        operation: Operation,
        hashes: &HashPolicy,
    ) -> Result<Value, Failure> {
        if matches!(operation, Operation::Status) {
            return Ok(self.reply());
        }
        if matches!(operation, Operation::Pause) {
            track.cancelled.store(true, Ordering::SeqCst);
            self.paused = true;
            return Ok(self.reply());
        }
        if self.outcome == Outcome::PublicationUnknown && !matches!(operation, Operation::Verify) {
            return Err(outcome_unknown());
        }
        if self.outcome == Outcome::Finished {
            return match operation {
                Operation::Verify => Ok(self.reply()),
                _ => Err(conflict("The file has already finished; read its receipt.")),
            };
        }
        if !matches!(operation, Operation::Verify) {
            let preflight = self.preflight.as_ref().ok_or_else(unavailable)?;
            super::super::reject_if_gate_paused(
                &preflight.source,
                &attachment.profile.name,
                &self.command,
            )?;
        }
        if self.paused
            && !matches!(
                operation,
                Operation::Resume | Operation::Recover { .. } | Operation::Verify
            )
        {
            return Err(coded(
                StatusCode::GONE,
                "sftp_stream_paused",
                "The transfer is paused.",
            ));
        }
        if matches!(operation, Operation::Resume | Operation::Recover { .. }) {
            track.cancelled.store(false, Ordering::SeqCst);
        }
        let result = attachment.with_advanced_sftp(|sftp| {
            // Read-only verification is also allowed for paused transfers.
            // Keep its own cancellation flag, but report the actual method
            // and transfer ID on the original receipt.
            let verification;
            let track = if matches!(operation, Operation::Verify) {
                verification = Transfer {
                    id: track.id,
                    verification: track.verification.clone(),
                    ..Default::default()
                };
                &verification
            } else {
                check_cancelled(track)?;
                track
            };
            self.step(attachment, &hashes.bind(attachment, sftp), track, operation)
        });
        if self.outcome == Outcome::PublicationUnknown {
            return Err(outcome_unknown());
        }
        result.map_err(transfer_error)
    }

    fn step(
        &mut self,
        attachment: &Attachment,
        sftp: &TransferSftp<'_>,
        track: &Transfer,
        operation: Operation,
    ) -> Result<Value> {
        let (_, canonical) = canonical_path(sftp, &self.requested)?;
        if canonical != self.canonical {
            return Err(resume_rejected("the remote parent path changed"));
        }
        let target = Path::new(&self.canonical);
        if let Some(durable) = &self.durable {
            if matches!(operation, Operation::Resume) {
                return Err(resume_rejected(
                    "persistent streams require explicit recovery",
                ));
            }
            if matches!(
                &durable.checkpoint.contents,
                SavedContents::Upload {
                    pending: Some(_),
                    ..
                }
            ) && !matches!(operation, Operation::Recover { .. } | Operation::Verify)
            {
                return Err(resume_rejected("the last upload page needs verification"));
            }
        }
        match (&mut self.contents, operation) {
            (
                Contents::Upload { stage, hash, .. },
                Operation::UploadChunk {
                    offset,
                    content_base64,
                },
            ) => {
                if offset != self.offset {
                    return Err(resume_rejected(
                        "upload offset does not match the staged receipt",
                    ));
                }
                ensure!(
                    content_base64.len() <= PAGE.div_ceil(3) * 4,
                    "upload page exceeds the byte limit"
                );
                let payload = STANDARD.decode(content_base64)?;
                ensure!(
                    !payload.is_empty() && payload.len() <= PAGE,
                    "invalid upload page length"
                );
                let next = offset
                    .checked_add(payload.len() as u64)
                    .context("upload offset overflow")?;
                ensure!(
                    next <= self.total,
                    "upload page exceeds the declared file size"
                );
                let mut next_hash = hash.clone();
                next_hash.update(&payload);
                let path = Path::new(stage);
                check_stage(sftp, path, offset)?;
                if let Some(durable) = &mut self.durable {
                    let prefix = hex::encode(next_hash.clone().finalize());
                    durable.update(|saved| {
                        if let SavedContents::Upload { pending, .. } = &mut saved.contents {
                            *pending = Some(PageIntent {
                                offset: next,
                                prefix,
                            });
                        }
                    })?;
                }
                let mut file = sftp.open_mode(path, OpenFlags::WRITE, 0, OpenType::File)?;
                if file.stat()?.size != Some(offset) {
                    return Err(resume_rejected("the staging file changed before upload"));
                }
                file.seek(SeekFrom::Start(offset))?;
                file.write_all(&payload)?;
                file.flush()?;
                file.close()?;
                check_stage(sftp, path, next)?;
                if let Some(durable) = &mut self.durable {
                    confirm_page(durable, next, hex::encode(next_hash.clone().finalize()))?;
                }
                *hash = next_hash;
                self.offset = next;
            }
            (Contents::Download(version), Operation::DownloadChunk { offset }) => {
                if offset > self.offset
                    || offset >= self.total
                    || (self.durable.is_some() && offset != self.offset)
                {
                    return Err(resume_rejected(
                        "download offset does not match the transfer",
                    ));
                }
                version.check(&source_stat(sftp, target)?)?;
                let mut file = sftp.open(target)?;
                version.check(&file.stat()?)?;
                let mut bytes = vec![0; (self.total - offset).min(PAGE as u64) as usize];
                file.seek(SeekFrom::Start(offset))?;
                file.read_exact(&mut bytes)?;
                version.check(&file.stat()?)?;
                file.close()?;
                version.check(&source_stat(sftp, target)?)?;
                let next = offset + bytes.len() as u64;
                if next > self.offset {
                    if let Some(durable) = &mut self.durable {
                        durable.update(|saved| saved.offset = next)?;
                    }
                    self.offset = next;
                }
                let mut reply = self.reply();
                reply["offset"] = json!(offset);
                reply["next_offset"] = json!(next);
                reply["content_base64"] = json!(STANDARD.encode(&bytes));
                reply["sha256"] = json!(hex::encode(Sha256::digest(&bytes)));
                return Ok(reply);
            }
            (
                Contents::Upload {
                    stage,
                    destination,
                    replace,
                    ..
                },
                Operation::Resume,
            ) => {
                check_stage(sftp, Path::new(stage), self.offset)?;
                ensure_destination(
                    destination,
                    remote_destination_version(sftp, target, *replace, track)?,
                )?;
                self.paused = false;
                self.resumed_from = self.offset;
            }
            (
                Contents::Upload {
                    stage,
                    destination,
                    replace,
                    hash,
                },
                Operation::Recover { offset, sha256 },
            ) => {
                let durable = self
                    .durable
                    .as_mut()
                    .context("transfer checkpoint is missing")?;
                let SavedContents::Upload { prefix, .. } = &durable.checkpoint.contents else {
                    bail!("upload checkpoint is missing");
                };
                if offset != self.offset || &sha256 != prefix {
                    return Err(resume_rejected(
                        "Mac upload source does not match the confirmed prefix",
                    ));
                }
                ensure_destination(
                    destination,
                    remote_destination_version(sftp, target, *replace, track)?,
                )?;
                let (size, staged_hash) =
                    inspect_stage(sftp, Path::new(stage), &durable.checkpoint, track)?;
                confirm_page(durable, size, hex::encode(staged_hash.clone().finalize()))?;
                *hash = staged_hash;
                self.offset = size;
                self.resumed_from = size;
                self.paused = false;
            }
            (Contents::Download(version), Operation::Recover { offset, sha256 }) => {
                let durable = self
                    .durable
                    .as_mut()
                    .context("transfer checkpoint is missing")?;
                let SavedContents::Download {
                    sha256: expected, ..
                } = &durable.checkpoint.contents
                else {
                    bail!("download checkpoint is missing");
                };
                if offset > self.offset
                    || source_digest(sftp, target, version, self.total, track)? != *expected
                    || source_digest(sftp, target, version, offset, track)? != sha256
                {
                    return Err(resume_rejected(
                        "the remote source or the Mac staged prefix changed",
                    ));
                }
                durable.update(|saved| saved.offset = offset)?;
                self.offset = offset;
                self.resumed_from = offset;
                self.paused = false;
            }
            (Contents::Download(version), Operation::Resume) => {
                version.check(&source_stat(sftp, target)?)?;
                self.paused = false;
                self.resumed_from = self.offset;
            }
            (
                Contents::Upload {
                    stage,
                    destination,
                    replace,
                    hash,
                },
                Operation::Finish { sha256 },
            ) => {
                ensure!(self.offset == self.total, "upload is incomplete");
                let expected = hex::encode(hash.clone().finalize());
                ensure!(
                    sha256.as_deref() == Some(&expected),
                    "upload digest does not match the staged receipt"
                );
                agent2ssh::core::with_sftp_destination_lock(
                    &attachment.profile,
                    sftp,
                    target,
                    true,
                    60,
                    &track.cancelled,
                    || {
                        let path = Path::new(stage);
                        check_stage(sftp, path, self.total)?;
                        if sftp.digest(path, track)? != expected {
                            return Err(resume_rejected("staged upload content changed"));
                        }
                        ensure_destination(
                            destination,
                            remote_destination_version(sftp, target, *replace, track)?,
                        )?;
                        let mut output =
                            sftp.open_mode(path, OpenFlags::WRITE, 0, OpenType::File)?;
                        if let Some(metadata) = remote_destination_mode(sftp, target, *replace)? {
                            metadata.preserve_on(&mut output)?;
                        }
                        output.close()?;
                        attachment.check()?;
                        if canonical_path(sftp, &self.requested)?.1 != self.canonical {
                            return Err(resume_rejected("the remote parent path changed"));
                        }
                        if super::super::reject_if_gate_paused(
                            SOURCE,
                            &attachment.profile.name,
                            &self.command,
                        )
                        .is_err()
                        {
                            return Err(resume_rejected(
                                "execution gate paused before publication",
                            ));
                        }
                        check_cancelled(track)?;
                        if let Some(durable) = &mut self.durable {
                            durable.update(|saved| saved.outcome = Outcome::PublicationUnknown)?;
                        }
                        self.outcome = Outcome::PublicationUnknown;
                        if *replace {
                            sftp.replace_file(path, target)?;
                        } else {
                            sftp.rename(path, target, false)?;
                        }
                        if let Some(durable) = &mut self.durable {
                            durable.update(|saved| saved.outcome = Outcome::Finished)?;
                        }
                        self.outcome = Outcome::Finished;
                        Ok(())
                    },
                )?;
            }
            (Contents::Download(version), Operation::Finish { sha256 }) => {
                ensure!(self.offset == self.total, "download is incomplete");
                version.check(&source_stat(sftp, target)?)?;
                if let Some(durable) = &mut self.durable {
                    let SavedContents::Download {
                        sha256: expected, ..
                    } = &durable.checkpoint.contents
                    else {
                        bail!("download checkpoint is missing");
                    };
                    if sha256.as_ref() != Some(expected) {
                        return Err(resume_rejected(
                            "the download digest does not match the original source",
                        ));
                    }
                    durable.update(|saved| saved.outcome = Outcome::Finished)?;
                }
                self.outcome = Outcome::Finished;
            }
            (Contents::Upload { stage, hash, .. }, Operation::Verify)
                if self.outcome == Outcome::PublicationUnknown =>
            {
                if sftp.lstat_optional(Path::new(stage))?.is_none()
                    && sftp.lstat_optional(target)?.is_some_and(|stat| {
                        kind(&stat) == EntryKind::Regular && stat.size == Some(self.total)
                    })
                    && sftp.digest(target, track)?
                        == self
                            .durable
                            .as_ref()
                            .and_then(|durable| match &durable.checkpoint.contents {
                                SavedContents::Upload { prefix, .. } => Some(prefix.clone()),
                                _ => None,
                            })
                            .unwrap_or_else(|| hex::encode(hash.clone().finalize()))
                {
                    self.outcome = Outcome::Finished;
                }
            }
            (
                Contents::Upload {
                    stage,
                    destination,
                    replace,
                    ..
                },
                Operation::Verify,
            ) if self.durable.is_some() => {
                ensure_destination(
                    destination,
                    remote_destination_version(sftp, target, *replace, track)?,
                )?;
                let durable = self
                    .durable
                    .as_ref()
                    .context("transfer checkpoint is missing")?;
                inspect_stage(sftp, Path::new(stage), &durable.checkpoint, track)?;
            }
            (Contents::Download(version), Operation::Verify) if self.durable.is_some() => {
                let durable = self
                    .durable
                    .as_ref()
                    .context("transfer checkpoint is missing")?;
                if let SavedContents::Download { sha256, .. } = &durable.checkpoint.contents {
                    if source_digest(sftp, target, version, self.total, track)? != *sha256 {
                        return Err(resume_rejected("the remote source content changed"));
                    }
                }
            }
            (_, Operation::Verify) => {}
            _ => bail!("the request does not match the transfer direction"),
        }
        Ok(self.reply())
    }
}

fn inspect_stage(
    sftp: &Sftp,
    path: &Path,
    checkpoint: &Checkpoint,
    track: &Transfer,
) -> Result<(u64, Sha256)> {
    let SavedContents::Upload {
        prefix, pending, ..
    } = &checkpoint.contents
    else {
        bail!("upload checkpoint is missing");
    };
    let size = sftp
        .lstat_optional(path)?
        .filter(|stat| kind(stat) == EntryKind::Regular)
        .and_then(|stat| stat.size)
        .ok_or_else(|| resume_rejected("the staging file is missing"))?;
    let expected = if size == checkpoint.offset {
        prefix
    } else if let Some(pending) = pending.as_ref().filter(|pending| pending.offset == size) {
        &pending.prefix
    } else {
        return Err(resume_rejected(
            "the last upload page has an unconfirmed size",
        ));
    };
    let staged_hash = hash_prefix(sftp.open(path)?, size, track)?;
    check_stage(sftp, path, size)?;
    if &hex::encode(staged_hash.clone().finalize()) != expected {
        return Err(resume_rejected("the staged prefix changed"));
    }
    Ok((size, staged_hash))
}

fn confirm_page(durable: &mut Durable, offset: u64, digest: String) -> Result<()> {
    durable.update(|saved| {
        saved.offset = offset;
        if let SavedContents::Upload {
            prefix, pending, ..
        } = &mut saved.contents
        {
            *prefix = digest;
            *pending = None;
        }
    })
}

fn hash_prefix(mut reader: impl Read, count: u64, track: &Transfer) -> Result<Sha256> {
    let mut hash = Sha256::new();
    let mut remaining = count;
    let mut buffer = vec![0; PAGE];
    while remaining > 0 {
        check_cancelled(track)?;
        let length = remaining.min(PAGE as u64) as usize;
        reader.read_exact(&mut buffer[..length])?;
        hash.update(&buffer[..length]);
        remaining -= length as u64;
    }
    Ok(hash)
}

fn source_digest(
    sftp: &TransferSftp<'_>,
    path: &Path,
    version: &SourceVersion,
    count: u64,
    track: &Transfer,
) -> Result<String> {
    version.check(&source_stat(sftp, path)?)?;
    let mut file = sftp.open(path)?;
    version.check(&file.stat()?)?;
    if count == version.size {
        if let Some(hash) = sftp.try_remote(path, track)? {
            version.check(&file.stat()?)?;
            file.close()?;
            version.check(&source_stat(sftp, path)?)?;
            return Ok(hash);
        }
    }
    let hash = hash_prefix(&mut file, count, track)?;
    version.check(&file.stat()?)?;
    file.close()?;
    version.check(&source_stat(sftp, path)?)?;
    Ok(hex::encode(hash.finalize()))
}

fn source_stat(sftp: &Sftp, path: &Path) -> Result<FileStat> {
    sftp.lstat_optional(path)?
        .ok_or_else(|| resume_rejected("the remote source no longer exists"))
}

fn check_stage(sftp: &Sftp, path: &Path, offset: u64) -> Result<()> {
    if sftp
        .lstat_optional(path)?
        .is_some_and(|stat| kind(&stat) == EntryKind::Regular && stat.size == Some(offset))
    {
        Ok(())
    } else {
        Err(resume_rejected(
            "staging file is missing or no longer matches its acknowledged offset",
        ))
    }
}
