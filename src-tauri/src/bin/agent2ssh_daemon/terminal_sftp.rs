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
    fs::{self, File},
    io::{self, Read, Write},
    path::Path,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex,
    },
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
    },
    Download {
        path: String,
        local_path: String,
        transfer_id: Uuid,
        #[serde(default)]
        replace: bool,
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
    let status = if error.is::<Conflict>() {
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
            let name = path.file_name()?.to_str()?;
            if matches!(name, "." | "..") {
                return None;
            }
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
            replace,
            ..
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
            )?;
            return Ok(json!({"ok": true, "bytes": bytes}));
        }
        Operation::Download {
            path,
            local_path,
            replace,
            ..
        } => {
            let bytes = download(
                attachment,
                sftp,
                Path::new(&path),
                Path::new(&local_path),
                replace,
                transfer.context("no active transfer")?,
            )?;
            return Ok(json!({"ok": true, "bytes": bytes}));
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

fn upload(
    attachment: &Attachment,
    sftp: &Sftp,
    local: &Path,
    remote: &Path,
    replace: bool,
    transfer: &Transfer,
    chunk: usize,
) -> Result<u64> {
    remote_destination_mode(sftp, remote, replace)?;
    ensure!(
        fs::symlink_metadata(local)?.is_file(),
        "upload source must be a regular file"
    );
    let mut input = File::open(local)?;
    let size = input.metadata()?.len();
    *transfer.total.lock().unwrap() = Some(size);
    // Use string joining for the remote side even when the daemon runs on Windows.
    let remote_path = remote.to_str().context("invalid remote path")?;
    let (parent, _) = remote_path
        .rsplit_once('/')
        .context("invalid remote path")?;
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
    copied
}

fn download(
    attachment: &Attachment,
    sftp: &Sftp,
    remote: &Path,
    local: &Path,
    replace: bool,
    transfer: &Transfer,
) -> Result<u64> {
    const MAX_DOWNLOAD: u64 = 100 * 1024 * 1024;
    local_destination_permissions(local, replace)?;
    ensure!(
        sftp.lstat_optional(remote)?
            .is_some_and(|stat| kind(&stat) == EntryKind::Regular),
        "download source must be a regular file"
    );
    let mut input = sftp.open(remote)?;
    let size = input
        .stat()?
        .size
        .context("could not determine remote file size")?;
    ensure!(
        size <= MAX_DOWNLOAD,
        "SFTP download is capped at 100 MiB per file"
    );
    *transfer.total.lock().unwrap() = Some(size);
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
    Ok(bytes)
}
