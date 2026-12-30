//! Backend-neutral types for the SSH transport facade.
//!
//! Nothing here mentions `russh`. That was the point when the facade was
//! introduced — it let the libssh2 backend be replaced without touching 9.5k
//! lines of session code — and it is still worth keeping, because the boundary
//! is where the transport's async model stops.
//!
//! The shapes were originally chosen to mirror `ssh2`'s exactly, so that
//! introducing the seam could not move behaviour. Those spellings are kept even
//! though the crate they mirrored is gone: every call site above already speaks
//! them, and renaming on the way out would be churn with no reader.

use std::fmt;

/// Which broad category a transport failure falls into.
///
/// The named variants are the ones call sites actually discriminate on;
/// everything else is [`ErrorKind::Other`], which keeps [`Error::message`] as the
/// only thing a user sees.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    /// Key exchange failed: no common KEX, cipher or MAC algorithm. This is the
    /// one the user-facing "your server is too new" hint keys off.
    KeyExchange,
    /// The server rejected the offered credentials.
    PublicKeyRefused,
    /// A local key could not be read, decoded or used to sign.
    AuthIdentityUnavailable,
    /// Nothing is waiting in a forwarded-connection queue.
    ///
    /// This is the only thing that constructs it (`russh_impl::forward::Registry::take`).
    /// A non-blocking *channel* read that has no data is a different value: it
    /// returns [`std::io::ErrorKind::WouldBlock`] wrapped in `io::Error`, which
    /// never passes through this enum.
    WouldBlock,
    /// The peer explicitly refused a channel request; no command was accepted.
    RequestRejected,
    /// Original SFTP v3 status code, when the server supplied one.
    SftpStatus(u32),
    /// Anything the facade does not need to name.
    Other,
}

/// The latest SSH USERAUTH_FAILURE as reported by the peer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AuthFailure {
    pub(crate) methods: Vec<&'static str>,
    pub(crate) partial_success: bool,
}

/// A transport error: a category plus the transport's own description.
///
/// The message is the transport's `Display` verbatim, so what a user reads comes
/// from the code that actually failed rather than from a translation table here.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error {
    kind: ErrorKind,
    message: String,
    auth_failure: Option<Box<AuthFailure>>,
}

impl Error {
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
            auth_failure: None,
        }
    }

    pub(crate) fn with_auth_failure(mut self, failure: AuthFailure) -> Self {
        self.auth_failure = Some(Box::new(failure));
        self
    }

    pub(crate) fn auth_failure(&self) -> Option<&AuthFailure> {
        self.auth_failure.as_deref()
    }

    pub fn kind(&self) -> ErrorKind {
        self.kind
    }

    pub fn message(&self) -> &str {
        &self.message
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Error {}

/// The host key algorithm the server presented.
///
/// The spelling of each variant mirrors `ssh2::HostKeyType`. The *strings* are
/// what matter downstream: `embedded_ssh::host_key_algorithm` turns these into
/// the exact names written to `known_hosts.json`, so they must not change with
/// the backend.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostKeyKind {
    Rsa,
    Dss,
    Ecdsa256,
    Ecdsa384,
    Ecdsa521,
    Ed25519,
    Unknown,
}

/// Which host-key hash to compute. Mirrors `ssh2::HashType`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HashType {
    Md5,
    Sha1,
    Sha256,
}

/// A negotiable method family. The variant set is the one the removed libssh2
/// facade exposed, minus the numeric discriminants — the backend maps them.
///
/// `LangCs`/`LangSc`/`SignAlgo` are never configured: `SshAlgoPrefs` has no field
/// for them. They are kept for shape, not so a query can be answered —
/// `ssh_algo::supported_algorithms` returns `None` for all three before any
/// backend is consulted, and `russh_impl::supported_names` answers them with an
/// empty list and a comment saying the empty list is the shape, not a capability.
/// Nothing in the tree asks either question, so a reader should not go looking
/// for a language-algorithm list to compare against.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MethodType {
    Kex,
    HostKey,
    CryptCs,
    CryptSc,
    MacCs,
    MacSc,
    CompCs,
    CompSc,
    LangCs,
    LangSc,
    SignAlgo,
}

/// File metadata, as SFTP reports it.
///
/// Field-for-field the same as `ssh2::FileStat`, including `atime` — the
/// long-format listing prints it as the access column.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FileStat {
    pub size: Option<u64>,
    pub uid: Option<u32>,
    pub gid: Option<u32>,
    pub perm: Option<u32>,
    pub atime: Option<u64>,
    pub mtime: Option<u64>,
}

/// SFTP open flags.
///
/// A hand-rolled bitset rather than the `bitflags` crate: S0 may not add a
/// dependency, and the crate only ever combines `WRITE | APPEND`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct OpenFlags(u32);

impl OpenFlags {
    pub const READ: Self = Self(1 << 0);
    pub const WRITE: Self = Self(1 << 1);
    pub const APPEND: Self = Self(1 << 2);
    pub const CREATE: Self = Self(1 << 3);
    pub const TRUNCATE: Self = Self(1 << 4);
    pub const EXCLUSIVE: Self = Self(1 << 5);

    pub const fn bits(self) -> u32 {
        self.0
    }

    pub const fn contains(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }

    pub const fn is_empty(self) -> bool {
        self.0 == 0
    }
}

impl std::ops::BitOr for OpenFlags {
    type Output = Self;

    fn bitor(self, rhs: Self) -> Self {
        Self(self.0 | rhs.0)
    }
}

impl std::ops::BitOrAssign for OpenFlags {
    fn bitor_assign(&mut self, rhs: Self) {
        self.0 |= rhs.0;
    }
}

/// Whether an SFTP open targets a file or a directory. Mirrors `ssh2::OpenType`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpenType {
    File,
    Dir,
}

/// The reason code sent with a disconnect. Values are the SSH_MSG_DISCONNECT
/// codes from RFC 4253 §11.1.
///
/// No call site passes anything but `None` today; the enum exists so the
/// signature stays faithful and a future caller has somewhere to go.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DisconnectCode {
    HostNotAllowedToConnect = 1,
    ProtocolError = 2,
    KeyExchangeFailed = 3,
    Reserved = 4,
    MacError = 5,
    CompressionError = 6,
    ServiceNotAvailable = 7,
    ProtocolVersionNotSupported = 8,
    HostKeyNotVerifiable = 9,
    ConnectionLost = 10,
    ByApplication = 11,
    TooManyConnections = 12,
    AuthCancelledByUser = 13,
    NoMoreAuthMethodsAvailable = 14,
    IllegalUserName = 15,
}

impl DisconnectCode {
    pub const fn code(self) -> u32 {
        self as u32
    }
}

/// One keyboard-interactive challenge.
///
/// Identical to `ssh2::Prompt`: `text` is what to show, `echo` decides whether
/// the answer is displayed as it is typed.
pub struct Prompt<'a> {
    pub text: std::borrow::Cow<'a, str>,
    pub echo: bool,
}

/// The callback keyboard-interactive authentication drives.
///
/// Return one answer per prompt, in server order, or stop authentication with an error.
pub trait KeyboardInteractivePrompt {
    fn prompt<'a>(
        &mut self,
        username: &str,
        instructions: &str,
        prompts: &[Prompt<'a>],
    ) -> Result<Vec<String>, Error>;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn open_flags_compose_and_report() {
        let flags = OpenFlags::WRITE | OpenFlags::APPEND;
        assert!(flags.contains(OpenFlags::WRITE));
        assert!(flags.contains(OpenFlags::APPEND));
        assert!(!flags.contains(OpenFlags::READ));
        assert!(!flags.is_empty());
        assert_eq!(flags.bits(), 0b110);
        assert!(OpenFlags::default().is_empty());
    }

    #[test]
    fn error_keeps_kind_and_verbatim_message() {
        // The sample is the message `WouldBlock` is actually built with
        // (`russh_impl::forward::Registry::take`). It used to be the libssh2-era
        // "[Session(-37)] would block", which is a `std::io::Error` from a
        // non-blocking channel read -- a value that never reaches this type.
        let error = Error::new(ErrorKind::WouldBlock, "no forwarded connection is pending");
        assert_eq!(error.kind(), ErrorKind::WouldBlock);
        assert_eq!(error.to_string(), "no forwarded connection is pending");
        assert_eq!(error.message(), "no forwarded connection is pending");
    }

    #[test]
    fn disconnect_codes_are_the_rfc_values() {
        assert_eq!(DisconnectCode::ByApplication.code(), 11);
        assert_eq!(DisconnectCode::KeyExchangeFailed.code(), 3);
    }
}
