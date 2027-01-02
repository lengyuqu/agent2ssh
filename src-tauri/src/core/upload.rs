//! Ordinary uploads write the requested destination directly. A lost WRITE
//! acknowledgement is not permission to replay CREATE/TRUNCATE or assume the
//! number of bytes queued by the client is the remote file's length.
use crate::{
    connection,
    session::resolve_host,
    sftp_transfer::{copy_cancellable_with_chunk, resume_offset, stall_guard},
    transport::{sftp_channel_lost, OpenFlags, OpenType, Sftp},
    HostProfile,
};
use anyhow::{ensure, Context, Result};
use std::{
    fs::File,
    io::{self, Read, Seek, SeekFrom},
    path::Path,
    sync::atomic::{AtomicBool, Ordering},
};

fn ready(cancel: &AtomicBool) -> Result<()> {
    if cancel.load(Ordering::SeqCst) {
        return Err(io::Error::new(io::ErrorKind::Interrupted, "transfer cancelled").into());
    }
    Ok(())
}

fn check_prefix(
    input: &mut impl Read,
    remote: &mut impl Read,
    mut remaining: u64,
    cancel: &AtomicBool,
) -> Result<()> {
    let mut left = vec![0; 64 * 1024];
    let mut right = vec![0; left.len()];
    while remaining > 0 {
        ready(cancel)?;
        let n = remaining.min(left.len() as u64) as usize;
        input.read_exact(&mut left[..n])?;
        remote.read_exact(&mut right[..n])?;
        ensure!(
            left[..n] == right[..n],
            "remote file content conflict: partial differs from upload source; refusing to append"
        );
        remaining -= n as u64;
    }
    Ok(())
}

/// Called on a blocking worker with the destination lock, source descriptor
/// and cancellation registration retained across the single recovery attempt.
#[allow(clippy::too_many_arguments)]
pub(super) fn copy(
    host: &HostProfile,
    sftp: &Sftp,
    local: &str,
    remote: &Path,
    resume: bool,
    timeout: u64,
    cancel: &AtomicBool,
    chunk: usize,
) -> Result<u64> {
    let mut input =
        File::open(local).with_context(|| format!("failed to open local file {local}"))?;
    let meta = input.metadata()?;
    let route = connection::connection_identity(host)?;
    let existing = if resume {
        // Follow the same target as the subsequent APPEND. A failed STAT
        // must not silently turn an explicit resume into a truncating create.
        match sftp.stat(remote) {
            Ok(stat) => stat.size.context("remote size unavailable for resume")?,
            Err(e) if e.kind() == crate::transport::ErrorKind::SftpStatus(2) => 0,
            Err(e) => return Err(e.into()),
        }
    } else {
        0
    };
    let offset = resume_offset(resume, existing, Some(meta.len()));
    ready(cancel)?;
    let mut output = if offset > 0 {
        // Resume appends to a remote file this transfer did not write. Hold the
        // handle and verify its existing bytes equal the local source prefix
        // before changing anything; a mismatch leaves the remote file as-is.
        let mut file = sftp
            .open_mode(
                remote,
                OpenFlags::READ | OpenFlags::WRITE,
                0o644,
                OpenType::File,
            )
            .with_context(|| {
                format!("failed to open remote file for resume {}", remote.display())
            })?;
        let length = file
            .stat()?
            .size
            .context("remote size unavailable for resume")?;
        ensure!(
            length == offset,
            "remote file changed while preparing resume: expected {offset} bytes, found {length}"
        );
        check_prefix(&mut input, &mut file, offset, cancel)?;
        input.seek(SeekFrom::Start(offset))?;
        file.seek(SeekFrom::Start(offset))?;
        file
    } else {
        sftp.create(remote)
            .with_context(|| format!("failed to create remote file {}", remote.display()))?
    };

    let interruption = match copy_cancellable_with_chunk(
        &mut input,
        &mut stall_guard(&mut output, chunk),
        cancel,
        chunk,
    ) {
        Ok(n) => {
            // A CLOSE failure has an uncertain outcome. Do not resend it.
            output.close()?;
            return Ok(offset + n);
        }
        Err(error) => anyhow::Error::from(error),
    };
    if !sftp_channel_lost(&interruption) || !meta.is_file() {
        return Err(interruption);
    }
    drop(output);
    let sent = input.stream_position()?;
    let mut recover = || -> Result<u64> {
        ready(cancel)?;
        let current = resolve_host(&host.name)?;
        ensure!(
            connection::connection_identity(&current)? == route,
            "upload route changed during reconnect"
        );
        let (session, fresh) = tokio::runtime::Handle::current()
            .block_on(super::open_operation_sftp(&current, timeout))?;
        connection::check_route(&session, &current)?;
        ready(cancel)?;
        let partial = fresh
            .lstat_optional(remote)?
            .context("remote partial is missing")?;
        ensure!(
            super::sftp_file_type(&partial) == "file",
            "remote partial is not a regular file"
        );
        let length = partial.size.context("remote partial size unavailable")?;
        ensure!(
            length > 0 && length >= offset && length <= sent && length <= meta.len(),
            "unexpected remote partial length {length} for {sent} source bytes read"
        );
        let modified = meta.modified()?;
        let unchanged = |input: &File| -> Result<()> {
            let now = input.metadata()?;
            ensure!(
                now.len() == meta.len() && now.modified()? == modified,
                "local source changed during upload recovery"
            );
            Ok(())
        };
        unchanged(&input)?;
        // Check and continue through the very same handle, without CREATE.
        let mut file = fresh.open_mode(
            remote,
            OpenFlags::READ | OpenFlags::WRITE,
            0o600,
            OpenType::File,
        )?;
        input.rewind()?;
        check_prefix(&mut input, &mut file, length, cancel)?;
        let after = file.stat()?;
        ensure!(
            after.size == Some(length) && after.mtime == partial.mtime,
            "remote file content conflict: partial changed during verification"
        );
        unchanged(&input)?;
        ready(cancel)?;
        file.seek(SeekFrom::Start(length))?;
        let n = copy_cancellable_with_chunk(
            &mut input,
            &mut stall_guard(&mut file, chunk),
            cancel,
            chunk,
        )?;
        file.close()?;
        unchanged(&input)?;
        ensure!(
            length + n == meta.len() && fresh.stat(remote)?.size == Some(meta.len()),
            "remote length mismatch after upload recovery"
        );
        Ok(length + n)
    };
    recover().with_context(|| {
        format!("SFTP channel disconnected after reading {sent} source bytes ({interruption}); verified upload recovery failed")
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn interrupted_upload_requires_an_exact_prefix_and_respects_cancellation() {
        let bytes = vec![7; 70_003];
        let n = bytes.len() as u64 - 1;
        let mut input = Cursor::new(&bytes);
        let mut partial = bytes.clone();
        let cancelled = AtomicBool::new(false);
        check_prefix(&mut input, &mut &partial[..], n, &cancelled).unwrap();
        assert_eq!(input.position(), n);

        partial[66_000] = 8;
        let error = check_prefix(&mut &bytes[..], &mut &partial[..], n, &cancelled).unwrap_err();
        assert!(error.to_string().contains("content conflict"));
        assert!(check_prefix(&mut &bytes[..], &mut &bytes[..42], n, &cancelled).is_err());
        cancelled.store(true, Ordering::SeqCst);
        let error = check_prefix(&mut &bytes[..], &mut &bytes[..], n, &cancelled).unwrap_err();
        assert_eq!(
            error.downcast_ref::<io::Error>().unwrap().kind(),
            io::ErrorKind::Interrupted
        );
    }
}
