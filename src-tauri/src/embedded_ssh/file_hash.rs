//! Fixed, read-only SHA-256 probe on a sibling channel of the SFTP connection.
//! The daemon authorizes COMMAND as an exec before calling this module.
use super::{run_command_capture_observed, ExecChannel, ExecObserver, HostProfile, Session};
use anyhow::{ensure, Context, Result};
use std::sync::atomic::{AtomicBool, Ordering};

// The filename travels as data on stdin, never as shell text. Hash stdin
// so even names containing quotes, backslashes or spaces cannot change the
// utility's output format. Non-POSIX shells can fall back to SFTP.
pub const COMMAND: &str = concat!(
    "IFS= read -r file && ",
    "if command -v sha256sum >/dev/null; then sha256sum < \"$file\"; ",
    "elif command -v shasum >/dev/null; then shasum -a 256 < \"$file\"; ",
    "else openssl dgst -sha256 < \"$file\"; fi"
);

pub fn supports_path(path: &str) -> bool {
    path.starts_with('/') && !path.contains(['\0', '\r', '\n'])
}

struct Cancellation<'a>(&'a AtomicBool);
impl ExecObserver for Cancellation<'_> {
    fn begin_dispatch(&self) -> bool {
        !self.stop_requested()
    }
    fn stop_requested(&self) -> bool {
        self.0.load(Ordering::SeqCst)
    }
    fn output(&self, _: bool, _: &[u8]) {}
}

pub fn compute(
    session: &Session,
    profile: &HostProfile,
    path: &str,
    cancelled: &AtomicBool,
) -> Result<String> {
    ensure!(supports_path(path), "unsupported hash input path");
    // Never mutate the SFTP/terminal timeouts or abort its connection.
    let session = session.lease(5_000);
    let exec = ExecChannel {
        channel: session.channel_session()?,
        session,
        owned: false,
        finished: false,
    };
    let output = run_command_capture_observed(
        profile,
        COMMAND,
        Some(format!("{path}\n").as_bytes()),
        10,
        1024,
        None,
        Ok(exec),
        Some(&Cancellation(cancelled)),
    )?;
    ensure!(
        output.exit_code == Some(0) && !output.truncated,
        "remote hash unavailable"
    );
    parse(&output.stdout).context("unrecognized remote SHA-256 output")
}

fn parse(bytes: &[u8]) -> Option<String> {
    let line = std::str::from_utf8(bytes).ok()?.trim();
    let value = line
        .strip_suffix("  -")
        .or_else(|| line.strip_suffix(" *-"))
        .or_else(|| line.strip_prefix("SHA2-256(stdin)= "))
        .or_else(|| line.strip_prefix("SHA256(stdin)= "))
        .or_else(|| line.strip_prefix("(stdin)= "))
        .unwrap_or(line);
    (value.len() == 64 && value.bytes().all(|c| c.is_ascii_hexdigit()))
        .then(|| value.to_ascii_lowercase())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_one_complete_stdin_digest_is_usable() {
        let hash = "A9".repeat(32);
        for line in [
            format!("{hash}  -\n"),
            format!("SHA2-256(stdin)= {hash}\r\n"),
            format!("SHA256(stdin)= {hash}"),
            format!("(stdin)= {hash}"),
            hash.clone(),
        ] {
            assert_eq!(parse(line.as_bytes()), Some(hash.to_lowercase()));
        }
        for line in [
            format!("{hash}  other"),
            format!("banner\n{hash}  -"),
            format!("{hash}\n{hash}"),
            "x".repeat(64),
            hash[..63].to_owned(),
        ] {
            assert!(parse(line.as_bytes()).is_none());
        }
        assert!(supports_path("/tmp/space ' ` $ x"));
        for path in ["relative", "/tmp/a\nb", "/tmp/a\rb", "/tmp/a\0b"] {
            assert!(!supports_path(path));
        }
    }
}
