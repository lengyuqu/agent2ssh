//! SFTP over `russh-sftp`.
//!
//! The facade is synchronous and `russh-sftp` is not, so every call is one
//! `block_on` on the transport runtime. File handles are the same deal: the
//! wrapper implements `Read`/`Write`/`Seek` by driving the async halves to
//! completion, one call at a time.
//!
//! Two mapping details worth knowing:
//!
//! - `FileAttributes::permissions` already carries the file-type bits
//!   (`russh-sftp` tests `S_IFDIR` against it), so it maps straight onto
//!   [`FileStat::perm`] with no translation. The legacy listing code reads the
//!   same bits.
//! - `FileAttributes::atime`/`mtime` are `u32` seconds, while [`FileStat`] holds
//!   `u64`; the widening is explicit here rather than at every call site.

use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use russh_sftp::client::error::Error as RhError;
use russh_sftp::client::fs::File as RhFile;
use russh_sftp::client::SftpSession;
use russh_sftp::protocol::{FileAttributes, OpenFlags as RhOpenFlags, StatusCode};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};

use super::block_on;
use crate::transport::types::{Error, ErrorKind, FileStat, OpenFlags, OpenType};

// russh-sftp 4 drops pending reply senders when its reader terminates.
// Match only transport errors, never arbitrary status text from the server.
pub fn sftp_channel_lost(error: &anyhow::Error) -> bool {
    let closed = |message: &str| matches!(message, "sender dropped" | "session closed");
    error.chain().any(|cause| {
        if let Some(err) = cause.downcast_ref::<Error>() {
            return match err.kind() {
                ErrorKind::SftpStatus(6 | 7) => true,
                ErrorKind::Other => closed(err.message()),
                _ => false,
            };
        }
        let inner = cause
            .downcast_ref::<std::io::Error>()
            .and_then(std::io::Error::get_ref)
            .and_then(|e| e.downcast_ref::<RhError>());
        matches!(inner, Some(RhError::UnexpectedBehavior(message)) if closed(message))
    })
}

impl From<RhError> for Error {
    fn from(error: RhError) -> Self {
        // `russh-sftp` reports both protocol-level status codes and transport
        // failures through one type; neither maps onto the facade's four named
        // kinds, so the message carries the detail.
        match error {
            RhError::Status(status) => {
                let code = status.status_code as u32;
                Error::new(
                    ErrorKind::SftpStatus(code),
                    format!(
                        "SFTP status {code} ({}): {}",
                        status.status_code, status.error_message
                    ),
                )
            }
            RhError::Timeout => Error::new(ErrorKind::Other, "SFTP request timed out"),
            other => Error::new(ErrorKind::Other, other.to_string()),
        }
    }
}

fn path_string(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

fn file_stat(attributes: FileAttributes) -> FileStat {
    FileStat {
        size: attributes.size,
        uid: attributes.uid,
        gid: attributes.gid,
        perm: attributes.permissions,
        atime: attributes.atime.map(u64::from),
        mtime: attributes.mtime.map(u64::from),
    }
}

fn rh_flags(flags: OpenFlags) -> RhOpenFlags {
    let mut out = RhOpenFlags::empty();
    if flags.contains(OpenFlags::READ) {
        out |= RhOpenFlags::READ;
    }
    if flags.contains(OpenFlags::WRITE) {
        out |= RhOpenFlags::WRITE;
    }
    if flags.contains(OpenFlags::APPEND) {
        out |= RhOpenFlags::APPEND;
    }
    if flags.contains(OpenFlags::CREATE) {
        out |= RhOpenFlags::CREATE;
    }
    if flags.contains(OpenFlags::TRUNCATE) {
        out |= RhOpenFlags::TRUNCATE;
    }
    if flags.contains(OpenFlags::EXCLUSIVE) {
        out |= RhOpenFlags::EXCLUDE;
    }
    out
}

/// Only the permission bits, with everything else left absent.
///
/// `FileAttributes::default()` is *not* usable here: it fills in size 0 and
/// uid/gid 0, which an OPEN would then apply to the file.
fn attributes_with_mode(mode: i32) -> FileAttributes {
    FileAttributes {
        size: None,
        uid: None,
        user: None,
        gid: None,
        group: None,
        permissions: Some(mode as u32),
        atime: None,
        mtime: None,
    }
}

/// An SFTP session.
pub struct Sftp {
    session: Arc<SftpSession>,
    _count: super::channel::ChannelCount,
}

impl Sftp {
    pub(super) fn new(session: SftpSession, count: super::channel::ChannelCount) -> Self {
        Self {
            session: Arc::new(session),
            _count: count,
        }
    }

    pub fn open(&self, path: &Path) -> Result<File, Error> {
        let session = Arc::clone(&self.session);
        let path = path_string(path);
        Ok(File {
            inner: block_on(async move { session.open(path).await })?,
        })
    }

    pub fn create(&self, path: &Path) -> Result<File, Error> {
        let session = Arc::clone(&self.session);
        let path = path_string(path);
        Ok(File {
            inner: block_on(async move { session.create(path).await })?,
        })
    }

    pub fn open_mode(
        &self,
        path: &Path,
        flags: OpenFlags,
        mode: i32,
        _open_type: OpenType,
    ) -> Result<File, Error> {
        // `OpenType` is ignored rather than rejected, and that is the one place
        // this file does so without saying why: `russh-sftp` has no directory
        // handle, every open is a file open, so the enum's only distinction
        // (`Dir` vs `File`) cannot be expressed. No caller passes anything but
        // `File`. Compare `channel.rs::request_pty`, which takes the opposite
        // call for the same kind of gap and refuses — a PTY mode string would
        // silently change terminal behaviour, while this cannot change anything.
        let session = Arc::clone(&self.session);
        let path = path_string(path);
        let flags = rh_flags(flags);
        let attributes = attributes_with_mode(mode);
        Ok(File {
            inner: block_on(async move {
                session
                    .open_with_flags_and_attributes(path, flags, attributes)
                    .await
            })?,
        })
    }

    pub fn canonicalize(&self, path: &Path) -> Result<String, Error> {
        let path = path_string(path);
        Ok(block_on(self.session.canonicalize(path))?)
    }

    /// Distinguish an absent path from a server or permission failure. This
    /// checks the entry itself, so a dangling symlink counts as a conflict.
    pub fn lstat_optional(&self, path: &Path) -> Result<Option<FileStat>, Error> {
        let path = path_string(path);
        match block_on(self.session.symlink_metadata(path)) {
            Ok(value) => Ok(Some(file_stat(value))),
            Err(RhError::Status(status)) if status.status_code == StatusCode::NoSuchFile => {
                Ok(None)
            }
            Err(error) => Err(error.into()),
        }
    }

    pub fn replace_file(&self, src: &Path, dst: &Path) -> Result<(), Error> {
        let replaced = block_on(
            self.session
                .posix_rename(path_string(src), path_string(dst)),
        )?;
        if !replaced {
            return Err(Error::new(
                ErrorKind::Other,
                "the SFTP server does not support atomic replacement",
            ));
        }
        Ok(())
    }

    pub fn close(self) -> Result<(), Error> {
        Ok(block_on(self.session.close())?)
    }

    pub fn set_mode(&self, path: &Path, mode: u32) -> Result<(), Error> {
        Ok(block_on(self.session.set_metadata(
            path_string(path),
            attributes_with_mode(mode as i32),
        ))?)
    }

    pub fn readlink(&self, path: &Path) -> Result<String, Error> {
        Ok(block_on(self.session.read_link(path_string(path)))?)
    }

    pub fn stat(&self, path: &Path) -> Result<FileStat, Error> {
        let session = Arc::clone(&self.session);
        let path = path_string(path);
        let attributes = block_on(async move { session.metadata(path).await })?;
        Ok(file_stat(attributes))
    }

    pub fn readdir(&self, path: &Path) -> Result<Vec<(PathBuf, FileStat)>, Error> {
        let session = Arc::clone(&self.session);
        let path = path_string(path);
        let entries = block_on(async move { session.read_dir(path).await })?;
        // `DirEntry::path` composes the parent and the name, which is what the
        // legacy backend returned and what the listing formatter expects.
        Ok(entries
            .map(|entry| (PathBuf::from(entry.path()), file_stat(entry.metadata())))
            .collect())
    }

    pub fn mkdir(&self, path: &Path, _mode: i32) -> Result<(), Error> {
        // `russh-sftp` sends SFTP `mkdir` without attributes; the server applies
        // its own mode. The legacy backend passed `mode` explicitly, so a
        // strict-permission caller would see a difference here.
        let session = Arc::clone(&self.session);
        let path = path_string(path);
        block_on(async move { session.create_dir(path).await })?;
        Ok(())
    }

    pub fn rmdir(&self, path: &Path) -> Result<(), Error> {
        let session = Arc::clone(&self.session);
        let path = path_string(path);
        block_on(async move { session.remove_dir(path).await })?;
        Ok(())
    }

    pub fn rename(&self, src: &Path, dst: &Path, _overwrite: bool) -> Result<(), Error> {
        // `overwrite` has no equivalent: SFTP v3 `rename` fails when the target
        // exists, and asking for POSIX semantics needs an extension this crate
        // does not negotiate. The one call site passes `false`.
        let session = Arc::clone(&self.session);
        let src = path_string(src);
        let dst = path_string(dst);
        block_on(async move { session.rename(src, dst).await })?;
        Ok(())
    }

    pub fn unlink(&self, path: &Path) -> Result<(), Error> {
        let session = Arc::clone(&self.session);
        let path = path_string(path);
        block_on(async move { session.remove_file(path).await })?;
        Ok(())
    }
}

/// An open SFTP file handle.
pub struct File {
    inner: RhFile,
}

impl File {
    pub fn close(self) -> std::io::Result<()> {
        block_on(self.inner.close())
    }

    pub fn set_mode(&self, mode: u32) -> Result<(), Error> {
        Ok(block_on(
            self.inner.set_metadata(attributes_with_mode(mode as i32)),
        )?)
    }

    pub fn set_owner_group(&self, uid: u32, gid: u32) -> Result<(), Error> {
        let mut attributes = attributes_with_mode(0);
        attributes.permissions = None;
        attributes.uid = Some(uid);
        attributes.gid = Some(gid);
        Ok(block_on(self.inner.set_metadata(attributes))?)
    }

    pub fn stat(&mut self) -> Result<FileStat, Error> {
        let attributes = block_on(async { self.inner.metadata().await })?;
        Ok(file_stat(attributes))
    }
}

impl Read for File {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        // `russh-sftp`'s async reads already report `std::io::Error`, so no
        // translation is needed on this path.
        block_on(async { self.inner.read(buf).await })
    }
}

impl Write for File {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        block_on(async { self.inner.write(buf).await })
    }

    fn flush(&mut self) -> std::io::Result<()> {
        block_on(async { self.inner.flush().await })
    }
}

impl Seek for File {
    fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
        block_on(async { self.inner.seek(pos).await })
    }
}

#[cfg(test)]
mod disconnect_tests {
    use super::*;

    #[test]
    fn lost_reply_sender_is_distinct_from_status_text_and_timeouts() {
        let closed = RhError::UnexpectedBehavior("sender dropped".into());
        let io = std::io::Error::from(closed.clone());
        assert!(sftp_channel_lost(&anyhow::Error::new(io).context("write")));
        assert!(sftp_channel_lost(&Error::from(closed).into()));
        assert!(!sftp_channel_lost(
            &std::io::Error::other("sender dropped").into()
        ));
        assert!(!sftp_channel_lost(
            &Error::new(ErrorKind::SftpStatus(3), "session closed").into()
        ));
        assert!(!sftp_channel_lost(&Error::from(RhError::Timeout).into()));
    }
}
