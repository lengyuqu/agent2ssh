//! Bounded client pages over the terminal's existing SSH transport.
use super::*;
use agent2ssh::route_binding::ExpectedRoute;
use axum::extract::{Extension, Path as ExtractPath, State};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use sha2::{Digest, Sha256};
use tokio::sync::Mutex as AsyncMutex;

pub(crate) const PAGE: usize = 512 * 1024;
pub(crate) const WIRE_LIMIT: usize = PAGE.div_ceil(3) * 4 + 64 * 1024;
const MAX_RECORDS: usize = 128;
const SOURCE: &str = "native-remote";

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
    },
    Status,
    Pause,
    Resume,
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
    preflight: super::super::PreflightResult,
    started_at: Instant,
    total: u64,
    offset: u64,
    resumed_from: u64,
    paused: bool,
    outcome: Outcome,
    contents: Contents,
}

#[derive(Default, PartialEq, Eq)]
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

#[derive(PartialEq, Eq)]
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
    async fn acquire(&self, id: Uuid, begin: bool) -> Result<Arc<Slot>, Failure> {
        let mut records = self.0.lock().await;
        if let Some(record) = records.get(&id) {
            return Ok(record.clone());
        }
        if !begin {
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
        let record = Arc::new(Slot::default());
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
    let slot = attachment
        .client_streams
        .acquire(id, matches!(request.operation, Operation::Begin { .. }))
        .await?;
    if matches!(request.operation, Operation::Pause) {
        slot.track.cancelled.store(true, Ordering::SeqCst);
    }

    // A detached worker keeps a request's offset and publication receipt even
    // when its HTTP client disappears after sending the request.
    tokio::spawn(async move {
        let mut record = slot.record.clone().lock_owned().await;
        if let Operation::Begin {
            direction,
            path,
            replace,
            size,
            expected_route,
            expected_version,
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
                let outcome = attachment.with_advanced_sftp(|sftp| {
                    check_cancelled(&slot.track)?;
                    let (_, canonical) = canonical_path(sftp, &path)?;
                    if let Some(expected) = expected_version {
                        expected.check(source_stat(sftp, Path::new(&canonical))?)?;
                    }
                    begin(sftp, id, direction, &path, size, replace, &slot.track)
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
                let (canonical, total, contents) = outcome.map_err(transfer_error)?;
                let started = Started {
                    requested: path,
                    canonical,
                    expected_route,
                    command,
                    preflight,
                    started_at,
                    total,
                    offset: 0,
                    resumed_from: 0,
                    paused: false,
                    outcome: Outcome::Staged,
                    contents,
                };
                let reply = started.reply();
                record.started = Some(started);
                record.completed_at = None;
                Ok(Json(reply))
            })
            .await;
            drain.unregister().await;
            return outcome.map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?;
        }

        let drain = state.drain_registry.register().await;
        let outcome = tokio::task::spawn_blocking(move || {
            let started = record.started.as_mut().ok_or_else(unavailable)?;
            check_route(&attachment, &started.expected_route)?;
            let was_finished = started.outcome == Outcome::Finished;
            let reply = started.run(&attachment, &slot.track, request.operation);
            if !was_finished && started.outcome == Outcome::Finished {
                append_operation_audit(
                    &started.preflight.source,
                    &attachment.profile.name,
                    &started.command,
                    started.preflight.risk,
                    Some(0),
                    started.started_at.elapsed().as_millis(),
                    None,
                );
                record.completed_at = Some(Instant::now());
            }
            reply.map(Json)
        })
        .await;
        drain.unregister().await;
        outcome.map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
    })
    .await
    .map_err(|error| err(StatusCode::INTERNAL_SERVER_ERROR, error))?
}

fn begin(
    sftp: &Sftp,
    id: Uuid,
    direction: Direction,
    path: &str,
    size: Option<u64>,
    replace: bool,
    track: &Transfer,
) -> Result<(String, u64, Contents)> {
    let (parent, canonical) = canonical_path(sftp, path)?;
    let target = Path::new(&canonical);
    match direction {
        Direction::Upload => {
            let total = size.context("upload size is required")?;
            let destination = remote_destination_version(sftp, target, replace, track)?;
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
    fn reply(&self) -> Value {
        let status = match self.outcome {
            Outcome::Finished => "finished",
            Outcome::PublicationUnknown => "unconfirmed",
            Outcome::Staged if self.paused => "paused",
            Outcome::Staged => "staged",
        };
        json!({
            "ok": true,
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
            super::super::reject_if_gate_paused(
                &self.preflight.source,
                &attachment.profile.name,
                &self.command,
            )?;
        }
        if self.paused && !matches!(operation, Operation::Resume | Operation::Verify) {
            return Err(coded(
                StatusCode::GONE,
                "sftp_stream_paused",
                "The transfer is paused.",
            ));
        }
        if matches!(operation, Operation::Resume) {
            track.cancelled.store(false, Ordering::SeqCst);
        }
        let result = attachment.with_advanced_sftp(|sftp| {
            if !matches!(operation, Operation::Verify) {
                check_cancelled(track)?;
            }
            self.step(attachment, sftp, track, operation)
        });
        if self.outcome == Outcome::PublicationUnknown {
            return Err(outcome_unknown());
        }
        result.map_err(transfer_error)
    }

    fn step(
        &mut self,
        attachment: &Attachment,
        sftp: &Sftp,
        track: &Transfer,
        operation: Operation,
    ) -> Result<Value> {
        let (_, canonical) = canonical_path(sftp, &self.requested)?;
        if canonical != self.canonical {
            return Err(resume_rejected("the remote parent path changed"));
        }
        let target = Path::new(&self.canonical);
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
                let path = Path::new(stage);
                check_stage(sftp, path, offset)?;
                let mut file = sftp.open_mode(path, OpenFlags::WRITE, 0, OpenType::File)?;
                if file.stat()?.size != Some(offset) {
                    return Err(resume_rejected("the staging file changed before upload"));
                }
                file.seek(SeekFrom::Start(offset))?;
                file.write_all(&payload)?;
                file.flush()?;
                file.close()?;
                check_stage(sftp, path, next)?;
                hash.update(&payload);
                self.offset = next;
            }
            (Contents::Download(version), Operation::DownloadChunk { offset }) => {
                if offset > self.offset || offset >= self.total {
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
                self.offset = self.offset.max(next);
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
                        let reader = sftp.open(path)?;
                        if digest_reader(reader, track)? != expected {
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
                            &self.preflight.source,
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
                        self.outcome = Outcome::PublicationUnknown;
                        if *replace {
                            sftp.replace_file(path, target)?;
                        } else {
                            sftp.rename(path, target, false)?;
                        }
                        self.outcome = Outcome::Finished;
                        Ok(())
                    },
                )?;
            }
            (Contents::Download(version), Operation::Finish { .. }) => {
                ensure!(self.offset == self.total, "download is incomplete");
                version.check(&source_stat(sftp, target)?)?;
                self.outcome = Outcome::Finished;
            }
            (Contents::Upload { stage, hash, .. }, Operation::Verify)
                if self.outcome == Outcome::PublicationUnknown =>
            {
                if sftp.lstat_optional(Path::new(stage))?.is_none()
                    && sftp.lstat_optional(target)?.is_some_and(|stat| {
                        kind(&stat) == EntryKind::Regular && stat.size == Some(self.total)
                    })
                    && digest_reader(sftp.open(target)?, &Transfer::default())?
                        == hex::encode(hash.clone().finalize())
                {
                    self.outcome = Outcome::Finished;
                }
            }
            (_, Operation::Verify) => {}
            _ => bail!("the request does not match the transfer direction"),
        }
        Ok(self.reply())
    }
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
