//! File operations on an authenticated terminal's own SSH transport.
use super::{err, AppState, AuthContext, ErrorBody};
use agent2ssh::{
    session::resolve_host,
    sftp_transfer::{copy_cancellable, copy_cancellable_with_chunk, upload_chunk_for_server},
    transport::{FileStat, OpenFlags, OpenType, Session, Sftp},
    HostProfile,
};
use anyhow::{bail, ensure, Context, Result};
use axum::{http::StatusCode, Json};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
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
    closed: AtomicBool,
    transferring: Mutex<Option<Arc<Transfer>>>,
}

impl Attachment {
    pub(super) fn new(profile: HostProfile, session: Session) -> Self {
        Self {
            profile,
            session,
            closed: AtomicBool::new(false),
            transferring: Mutex::new(None),
        }
    }

    pub(super) fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        if let Some(transfer) = self.transferring.lock().unwrap().as_ref() {
            transfer.cancelled.store(true, Ordering::SeqCst);
        }
    }

    pub(super) fn check(&self) -> Result<()> {
        ensure!(!self.closed.load(Ordering::SeqCst), "terminal has closed");
        let current = resolve_host(&self.profile.name)?;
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

    pub(super) fn run(&self, body: Operation, reservation: Option<Reservation>) -> Result<Value> {
        let track = reservation.as_ref().map(|r| r.transfer.as_ref());
        self.check()?;
        if let Some(track) = track {
            check_cancelled(track)?;
        }
        let sftp = self.session.open_sftp_attachment()?;
        let result = run(self, &sftp, body, track);
        let _ = sftp.close();
        result
    }
}

#[derive(Deserialize)]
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
    },
    Read {
        path: String,
        #[serde(default, rename = "maxBytes", alias = "max_bytes")]
        max_bytes: Option<u64>,
    },
}

impl Operation {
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
                path, local_path, ..
            } => {
                validate_entry(path)?;
                ensure!(
                    Path::new(local_path).is_absolute(),
                    "expected an absolute local path"
                );
                format!("sftp download {path} -> {local_path}")
            }
            Self::Read { path, .. } => {
                validate_entry(path)?;
                format!("sftp read {path}")
            }
        })
    }

    pub(super) fn transfer_id(&self) -> Option<Uuid> {
        match self {
            Self::Upload { transfer_id, .. } | Self::Download { transfer_id, .. } => {
                Some(*transfer_id)
            }
            _ => None,
        }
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
    pub(super) bytes: AtomicU64,
    pub(super) total: Mutex<Option<u64>>,
    pub(super) cancelled: AtomicBool,
    /// Non-zero when a resumed transfer continued from an existing partial.
    pub(super) resumed_from: AtomicU64,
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
        self.writer.flush()
    }
}

pub(super) async fn attachment(
    s: &AppState,
    auth: &AuthContext,
    id: Uuid,
) -> Result<Arc<Attachment>, Failure> {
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
    sftp: &Sftp,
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
            let bytes = upload(
                attachment,
                sftp,
                Path::new(&local_path),
                Path::new(&path),
                replace,
                track,
                chunk,
                resume,
                transfer_id,
            )?;
            return Ok(json!({
                "ok": true,
                "bytes": bytes,
                "resumed_from": track.resumed_from.load(Ordering::Relaxed),
            }));
        }
        Operation::Download {
            path,
            local_path,
            transfer_id,
            replace,
            resume,
        } => {
            let track = transfer.context("no active transfer")?;
            let bytes = download(
                attachment,
                sftp,
                Path::new(&path),
                Path::new(&local_path),
                replace,
                track,
                resume,
                transfer_id,
            )?;
            return Ok(json!({
                "ok": true,
                "bytes": bytes,
                "resumed_from": track.resumed_from.load(Ordering::Relaxed),
            }));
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

fn remote_destination_mode(sftp: &Sftp, path: &Path, replace: bool) -> Result<Option<u32>> {
    match sftp.lstat_optional(path)? {
        Some(stat) if replace && kind(&stat) == EntryKind::Regular => {
            Ok(stat.perm.map(|mode| mode & 0o777))
        }
        None if !replace => Ok(None),
        _ => Err(Conflict.into()),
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
    if existing_len >= current_size {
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

fn require_resume_size(size: Option<u64>) -> Result<u64> {
    size.ok_or_else(|| resume_rejected("the source size is unknown"))
}

#[allow(clippy::too_many_arguments)]
fn upload(
    attachment: &Attachment,
    sftp: &Sftp,
    local: &Path,
    remote: &Path,
    replace: bool,
    transfer: &Transfer,
    chunk: usize,
    resume: bool,
    transfer_id: Uuid,
) -> Result<u64> {
    remote_destination_mode(sftp, remote, replace)?;
    let source_meta = fs::symlink_metadata(local)?;
    ensure!(
        source_meta.is_file(),
        "upload source must be a regular file"
    );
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
            let mode = remote_destination_mode(sftp, remote, replace)?;
            check_cancelled(transfer)?;
            if let Some(mode) = mode {
                output
                    .set_mode(mode)
                    .context("could not apply the destination file permissions")?;
            }
            output.close()?;
            attachment.check()?;
            check_cancelled(transfer)?;
            if replace {
                sftp.replace_file(stage, remote)?;
            } else {
                sftp.rename(stage, remote, false)?;
            }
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
        (None, None) => ResumeState::Fresh,
        (Some(part_stat), Some(meta)) => {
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
            };
            if let Err(error) = write_remote_resume_meta(sftp, &meta_name, &meta) {
                let _ = sftp.unlink(part);
                return Err(error);
            }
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
    )?;
    let after = fs::symlink_metadata(local)?;
    if after.len() != size || local_mtime(&after) != Some(source_mtime) || copied != size - offset {
        return Err(resume_rejected(
            "the upload source changed during the transfer",
        ));
    }
    let mode = remote_destination_mode(sftp, remote, replace)?;
    check_cancelled(transfer)?;
    if let Some(mode) = mode {
        output
            .set_mode(mode)
            .context("could not apply the destination file permissions")?;
    }
    output.close()?;
    attachment.check()?;
    check_cancelled(transfer)?;
    if replace {
        sftp.replace_file(part, remote)?;
    } else {
        sftp.rename(part, remote, false)?;
    }
    let _ = sftp.unlink(Path::new(&meta_name));
    Ok(copied)
}

#[allow(clippy::too_many_arguments)]
fn download(
    attachment: &Attachment,
    sftp: &Sftp,
    remote: &Path,
    local: &Path,
    replace: bool,
    transfer: &Transfer,
    resume: bool,
    transfer_id: Uuid,
) -> Result<u64> {
    const MAX_DOWNLOAD: u64 = 100 * 1024 * 1024;
    local_destination_permissions(local, replace)?;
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
        size <= MAX_DOWNLOAD,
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
        if replace {
            stage.persist(local)?;
        } else {
            stage.persist_noclobber(local)?;
        }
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
        (None, None) => ResumeState::Fresh,
        (Some(stat), Some(meta)) => {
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
    let permissions = local_destination_permissions(local, replace)?;
    check_cancelled(transfer)?;
    if let Some(permissions) = permissions {
        stage
            .set_permissions(permissions)
            .context("could not apply the destination file permissions")?;
    }
    drop(stage);
    attachment.check()?;
    check_cancelled(transfer)?;
    if replace {
        agent2ssh::store::replace_file_atomic(&part, local)?;
    } else {
        publish_local_noclobber(&part, local)?;
    }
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
        }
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
