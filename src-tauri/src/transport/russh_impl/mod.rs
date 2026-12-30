//! The russh backend for the transport facade.
//!
//! The only backend. It replaced a libssh2 implementation behind the same
//! synchronous facade, which is why nothing above `src/transport/` had to
//! change when it did.
//!
//! # Shape
//!
//! russh is async and this crate is not, so every method here wraps one
//! `block_on` on a **dedicated** runtime. The async-ness never escapes this
//! module; see the rule in `transport::mod`.
//!
//! Connecting is two-phase because the facade is: `new()` builds state,
//! `set_tcp_stream()` supplies the socket, `handshake()` connects. That order is
//! what lets `ssh_algo::apply_algo_prefs` set preferences before the handshake,
//! exactly as it did against libssh2.
//!
//! # Deliberate gaps in this slice
//!
//! These return a named error rather than pretending to work:
//!
//! - `set_keepalive` — only effective before `handshake()`; russh fixes the
//!   interval at connect time. `keepalive_send()` still works afterwards.
//!
//! `agent` is no longer one of them: see `agent.rs`, including why the note
//! that called for a wrapper `Signer` was reading a grep artifact.

mod agent;
mod channel;
mod forward;
mod sftp;

use std::collections::HashSet;
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

use russh::client::{Config, Handle};
use russh::Disconnect;

pub use agent::{Agent, PublicKey};
pub(crate) use channel::ExecInput;
pub use channel::{Channel, Stderr};
pub use forward::Listener;
pub use sftp::{sftp_channel_lost, File, Sftp};

use super::types::{
    AuthFailure, DisconnectCode, Error, ErrorKind, HashType, HostKeyKind,
    KeyboardInteractivePrompt, MethodType, Prompt,
};

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();

pub(super) fn runtime() -> &'static tokio::runtime::Runtime {
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("agent2ssh-transport")
            .build()
            .expect("the transport runtime could not be built")
    })
}

/// Run `future` on the transport runtime and block until it finishes.
///
/// Called from inside another runtime this would panic (`block_on` refuses to
/// nest), so that case moves the work to a scoped thread. Callers in async
/// contexts are supposed to wrap the facade call in `spawn_blocking`; this is
/// the guard for the ones that have not been converted.
pub(super) fn block_on<F>(future: F) -> F::Output
where
    F: std::future::Future + Send,
    F::Output: Send,
{
    if tokio::runtime::Handle::try_current().is_ok() {
        std::thread::scope(|scope| {
            scope
                .spawn(|| runtime().block_on(future))
                .join()
                .expect("the transport runtime panicked")
        })
    } else {
        runtime().block_on(future)
    }
}

fn other(message: impl Into<String>) -> Error {
    Error::new(ErrorKind::Other, message)
}

/// A private key on disk, used as a `Signer` with the hash the caller chooses.
///
/// Needed because russh's own certificate path signs through
/// `signature::Signer::try_sign`, which for an RSA key means the legacy
/// `ssh-rsa` (SHA-1) signature and cannot be told otherwise. OpenSSH has refused
/// SHA-1 RSA since 8.8, so an RSA certificate has to be signed with
/// rsa-sha2-256 or -512. `authenticate_openssh_cert` takes no hash;
/// `authenticate_certificate_with` takes one and a `Signer`, and this is that
/// signer. For non-RSA keys the hash is ignored, which is why the same type
/// serves ed25519 and ECDSA certificates too.
struct LocalKeySigner {
    key: std::sync::Arc<russh::keys::PrivateKey>,
}

/// What a [`LocalKeySigner`] can fail with.
///
/// `russh::auth::Signer` requires `From<russh::SendError>`; the others are
/// reported through the same string because nothing above the transport
/// distinguishes them.
#[derive(Debug)]
struct SignerFailed(String);

impl std::fmt::Display for SignerFailed {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for SignerFailed {}

impl From<russh::SendError> for SignerFailed {
    fn from(_: russh::SendError) -> Self {
        Self("the session ended while the key was signing".to_string())
    }
}

impl russh::Signer for LocalKeySigner {
    type Error = SignerFailed;

    fn auth_sign(
        &mut self,
        _identity: &russh::keys::agent::AgentIdentity,
        hash_alg: Option<russh::keys::HashAlg>,
        to_sign: Vec<u8>,
    ) -> impl std::future::Future<Output = Result<Vec<u8>, Self::Error>> + Send {
        use signature::Signer as _;

        let key = std::sync::Arc::clone(&self.key);
        async move {
            use russh::keys::ssh_key::encoding::Encode;

            let signature = match key.key_data() {
                russh::keys::ssh_key::private::KeypairData::Rsa(keypair) => {
                    (keypair, hash_alg).try_sign(&to_sign)
                }
                // Every other key type ignores `hash_alg`, exactly as
                // `PrivateKeyWithHashAlg::new` does.
                other => other.try_sign(&to_sign),
            }
            .map_err(|error| SignerFailed(format!("the key could not sign: {error}")))?;

            // `russh` does not take a bare signature here. It takes the whole
            // buffer back and appends `buffer[i..]` to the userauth packet, where
            // `i` is the offset just past the session id — so `to_sign` has to
            // come back with the signature already appended, in its wire form:
            // one SSH `string` holding `string algorithm || string signature`.
            // Returning the signature alone leaves `buffer.len() < i`, the tail
            // slice empty, and the packet without a signature.
            // `keys::agent::client::AgentClient::sign_request` (the other impl of
            // this trait) returns the same shape, by appending to `data`.
            let mut body = Vec::new();
            signature.encode(&mut body).map_err(|error| {
                SignerFailed(format!("the signature could not be encoded: {error}"))
            })?;
            let length = u32::try_from(body.len())
                .map_err(|_| SignerFailed("the signature is too large to encode".to_string()))?;

            let mut signed = to_sign;
            signed.extend_from_slice(&length.to_be_bytes());
            signed.extend_from_slice(&body);
            Ok(signed)
        }
    }
}

/// Load a private key, decrypting a legacy-encrypted PEM first.
///
/// The transport's loader decrypts `Proc-Type: 4,ENCRYPTED` itself but then
/// parses whatever it got as PKCS#1, so an encrypted *EC* key comes back as
/// `Pkcs1: PKCS#1 ASN.1 error`. `legacy_pem` decrypts that container here and
/// hands back a plaintext PEM, which the same loader parses for every key type —
/// so this is a pre-step, not a second code path.
fn load_private_key(
    path: &std::path::Path,
    passphrase: Option<&str>,
) -> Result<std::sync::Arc<russh::keys::PrivateKey>, Error> {
    let text = std::fs::read_to_string(path).map_err(|error| {
        other(format!(
            "the private key at {} could not be read: {error}",
            path.display()
        ))
    })?;
    let decrypted = crate::legacy_pem::decrypt(&text, passphrase).map_err(other)?;
    match decrypted {
        Some(plain) => Ok(std::sync::Arc::new(russh::keys::decode_secret_key(
            &plain, None,
        )?)),
        None => Ok(std::sync::Arc::new(russh::keys::decode_secret_key(
            &text, passphrase,
        )?)),
    }
}

/// Read an OpenSSH user certificate (`<key>-cert.pub`).
///
/// `Certificate::from_openssh` wants one line, and the file `ssh-keygen -s`
/// writes is exactly that; trailing newlines are tolerated by the parser.
fn read_certificate(path: &std::path::Path) -> Result<russh::keys::Certificate, Error> {
    let text = std::fs::read_to_string(path).map_err(|error| {
        other(format!(
            "the certificate at {} could not be read: {error}",
            path.display()
        ))
    })?;
    russh::keys::Certificate::from_openssh(text.trim()).map_err(|error| {
        other(format!(
            "{} is not a user certificate: {error}",
            path.display()
        ))
    })
}

/// Why a certificate the app holds would be refused, when the server says only
/// "no".
///
/// The server never says which rule a certificate broke — that is deliberate on
/// its side (an oracle would let an attacker probe the CA policy), and the result
/// is the message this exists to replace: `the server rejected these credentials`
/// for an expired certificate, a wrong principal and a CA the server does not
/// trust alike. The certificate is on *our* disk, so the two local answers are
/// cheap and exact: an expired certificate and a principal the client did not ask
/// for are both decidable without a second connection.
///
/// The third case — a CA the server does not trust — is what remains when the
/// certificate is valid and names the right principal, and it is reported as a
/// possibility rather than a fact, because a revoked serial looks the same from
/// here.
fn explain_certificate_refusal(cert: &russh::keys::Certificate, username: &str) -> String {
    use std::time::{SystemTime, UNIX_EPOCH};

    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0);
    let valid_after = cert.valid_after();
    let valid_before = cert.valid_before();

    let base = format!("the server rejected the user certificate for '{username}'");

    // Unix seconds are not a message a person can act on: `1577894400` needs a
    // converter, and the certificate names the same instant in a form everyone
    // already reads. `None` only when the value is out of range, in which case the
    // number is still better than nothing.
    let when = |secs: u64| {
        chrono::DateTime::<chrono::Utc>::from_timestamp(i64::try_from(secs).unwrap_or(i64::MAX), 0)
            .map(|moment| moment.to_rfc3339())
            .unwrap_or_else(|| secs.to_string())
    };

    if now < valid_after {
        return format!(
            "{base}: it is not valid yet (valid from {}). Check the clock on this \
             machine and on the CA host before signing again.",
            when(valid_after)
        );
    }
    let never = u64::MAX;
    if valid_before != never && now > valid_before {
        return format!(
            "{base}: it expired at {}. Sign a new one with \
             'ssh-keygen -s <ca> -I <id> -n {username} -V +1h <key>.pub'.",
            when(valid_before)
        );
    }

    // An empty list means *any* principal, not *none*: `all_principals_valid`
    // writes the empty set and OpenSSH reads it that way. Treating it as a
    // mismatch would blame the certificate for what is a CA problem — the exact
    // confusion this message exists to remove. A test caught it doing so.
    let principals = cert.valid_principals();
    let any_principal = principals.is_empty() || principals.iter().any(|p| p == "*");
    if !any_principal && !principals.iter().any(|principal| principal == username) {
        return format!(
            "{base}: the certificate is valid for {principals:?}, not for '{username}'. \
             Re-sign it with '-n {username}', or connect as one of the listed names."
        );
    }

    format!(
        "{base}, although the certificate is valid and names '{username}'. The most \
         likely cause is that the server does not trust the CA that signed it: check \
         TrustedUserCAKeys on the server, and that the certificate is the one signed by \
         that CA. A revoked serial is refused the same way, so check the KRL if one is \
         configured."
    )
}

/// The RSA signature hash to use for this server.
///
/// `best_supported_rsa_hash` returns `Option<Option<HashAlg>>`, and the two
/// levels mean different things: the outer one is "did the server advertise
/// `server-sig-algs` at all", the inner one "is a SHA-2 variant in the list".
///
/// Flattening the two — which the first version of this code did — turns
/// *unknown* into *SHA-1*, and `PrivateKeyWithHashAlg::new(key, None)` really
/// does mean the legacy `ssh-rsa`: its own documentation says so, and
/// `userauth_pubkey: signature algorithm ssh-rsa not in PubkeyAcceptedAlgorithms`
/// in an OpenSSH 10.3 server's log is what that produces. OpenSSH has refused
/// SHA-1 RSA by default since 8.8, so the unknown case has to resolve to SHA-2.
///
/// `None` survives in one place only: a server that advertised the extension
/// *without* any SHA-2 entry, which is a server old enough to need `ssh-rsa`.
async fn rsa_hash_alg(
    handle: &mut Handle<ClientHandler>,
    is_rsa: bool,
) -> Result<Option<russh::keys::HashAlg>, Error> {
    if !is_rsa {
        return Ok(None);
    }
    Ok(match handle.best_supported_rsa_hash().await? {
        Some(Some(alg)) => Some(alg),
        Some(None) => None,
        None => Some(russh::keys::HashAlg::Sha256),
    })
}

fn accepted_auth_factor(result: &russh::client::AuthResult) -> bool {
    matches!(
        result,
        russh::client::AuthResult::Success
            | russh::client::AuthResult::Failure {
                partial_success: true,
                ..
            }
    )
}

/// Whether a successful first attempt used the legacy SHA-1 `ssh-rsa` signature.
///
/// `hash_alg` is `None` for every non-RSA key by construction (`rsa_hash_alg`
/// answers `None` without asking the server), so the key type has to be part of
/// the question: without it, every successful ed25519/ECDSA authentication was
/// recorded as a SHA-1 fallback.
fn used_legacy_sha1_signature(
    first_succeeded: bool,
    is_rsa: bool,
    hash_alg: Option<russh::keys::HashAlg>,
) -> bool {
    first_succeeded && is_rsa && hash_alg.is_none()
}

impl From<russh::Error> for Error {
    fn from(error: russh::Error) -> Self {
        let kind = match &error {
            // "No shared algorithm" is libssh2's -5, and it is what the
            // user-facing key-exchange hint keys off.
            russh::Error::NoCommonAlgo { .. } | russh::Error::KexInit | russh::Error::Kex => {
                ErrorKind::KeyExchange
            }
            _ => ErrorKind::Other,
        };
        Error::new(kind, error.to_string())
    }
}

impl From<russh::keys::Error> for Error {
    fn from(error: russh::keys::Error) -> Self {
        Error::new(ErrorKind::Other, error.to_string())
    }
}

/// The host key captured during the handshake.
///
/// It has to be owned: libssh2 could hand out a borrow into the session, but
/// russh only exposes the key inside the handshake callback, so the facade keeps
/// a copy and `host_key()` reads from it.
struct CapturedKey {
    blob: Vec<u8>,
    kind: HostKeyKind,
}

/// `check_server_key` accepts every key and records it.
///
/// Not a regression: libssh2 never verified either. This crate's trust model is
/// TOFU and runs after the handshake — `connect_embedded_ssh_inner` reads the
/// key, fingerprints it and calls `trust_or_verify_host_fingerprint`, which is
/// what actually refuses a changed host. Refusing here would move that decision
/// before the caller can compare it.
struct ClientHandler {
    host_key: Arc<Mutex<Option<CapturedKey>>>,
    banner: Arc<Mutex<Option<String>>>,
    forwards: Arc<forward::Registry>,
}

impl russh::client::Handler for ClientHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        key: &russh::keys::PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        // A server may present a host certificate rather than a bare key. What
        // the fingerprint on record names is the key the certificate vouches
        // for, so that is what gets captured either way.
        //
        // What is *not* checked: the certificate's CA chain and its validity
        // period. Unwrapping it means a CA-signed host key and the bare key
        // `ssh-keyscan` reported are indistinguishable in `known_hosts.json`, so
        // a certificate from an unexpected CA, or an expired one, is accepted as
        // long as the key it vouches for is the key on record. That is the TOFU
        // trade-off, not an oversight — but it is the half of K7 this file does
        // not cover, and a reader should not infer the check from the comment
        // above.
        let key = match key {
            russh::keys::PublicKeyOrCertificate::PublicKey { key, .. } => key.clone(),
            russh::keys::PublicKeyOrCertificate::Certificate(cert) => {
                cert.public_key().clone().into()
            }
        };
        if let Ok(blob) = key.to_bytes() {
            let kind = match key.algorithm() {
                russh::keys::Algorithm::Ed25519 => HostKeyKind::Ed25519,
                russh::keys::Algorithm::Rsa { .. } => HostKeyKind::Rsa,
                russh::keys::Algorithm::Dsa => HostKeyKind::Dss,
                russh::keys::Algorithm::Ecdsa { curve } => match curve {
                    russh::keys::EcdsaCurve::NistP256 => HostKeyKind::Ecdsa256,
                    russh::keys::EcdsaCurve::NistP384 => HostKeyKind::Ecdsa384,
                    russh::keys::EcdsaCurve::NistP521 => HostKeyKind::Ecdsa521,
                },
                _ => HostKeyKind::Unknown,
            };
            *self.host_key.lock().unwrap() = Some(CapturedKey { blob, kind });
        }
        Ok(true)
    }

    /// The server's pre-authentication banner (RFC 4252 §5.4).
    ///
    /// Captured rather than ignored: `core.rs` feeds it to the SFTP chunk-size
    /// heuristic, which sizes transfers by the server implementation.
    async fn auth_banner(
        &mut self,
        banner: &str,
        _session: &mut russh::client::Session,
    ) -> Result<(), Self::Error> {
        *self.banner.lock().unwrap() = Some(banner.to_string());
        Ok(())
    }

    /// An inbound connection for a forward we asked for.
    ///
    /// Keeping the channel *is* the accept: dropping it would tell the server
    /// the connection was refused. The consumer pulls it out of the registry
    /// from `Listener::accept`.
    async fn server_channel_open_forwarded_tcpip(
        &mut self,
        channel: russh::Channel<russh::client::Msg>,
        _connected_address: &str,
        connected_port: u32,
        _originator_address: &str,
        _originator_port: u32,
        reply: russh::client::ChannelOpenHandle,
        _session: &mut russh::client::Session,
    ) -> Result<(), Self::Error> {
        // The open must be answered explicitly: dropping this handle sends an
        // administrative rejection, which would tell the server the forward is
        // closed while the registry holds the other end.
        reply.accept().await;
        self.forwards.push(connected_port, channel);
        Ok(())
    }
}

/// State that exists before the socket is connected.
#[derive(Default)]
struct Pending {
    stream: Option<TcpStream>,
    prefs: Vec<(MethodType, String)>,
    keepalive: Option<u32>,
}

struct Inner {
    settings: Arc<channel::Settings>,
    host_key: Arc<Mutex<Option<CapturedKey>>>,
    banner: Arc<Mutex<Option<String>>>,
    /// Set when RSA authentication fell back to the SHA-1 `ssh-rsa` signature.
    ///
    /// Kept on the connection because that is where it is discovered: the server
    /// refused a SHA-2 signature, or advertised no SHA-2 algorithm at all, and the
    /// retry with `None` succeeded. The fact has to survive to the caller, which is
    /// the only layer that knows the host name and can write it somewhere a person
    /// will look — otherwise the fallback is silent and an operator cannot find out
    /// which hosts still demand a signature OpenSSH has refused since 8.8.
    legacy_sha1_signature: AtomicBool,
    authenticated: AtomicBool,
    auth_deadline: OnceLock<Instant>,
    pending: Mutex<Pending>,
    forwards: Arc<forward::Registry>,
    /// `Handle` is not `Clone`, and authentication needs `&mut`, so this is a
    /// read/write lock: channel requests borrow concurrently, while authentication
    /// alone needs mutable access.
    handle: Arc<tokio::sync::RwLock<Option<Handle<ClientHandler>>>>,
    // A late leased channel-open acknowledgement must be collected and closed
    // without holding the Session alive or revoking its other live channels.
    lifetime: tokio::sync::watch::Sender<()>,
    retired_for_leasing: AtomicBool,
    /// Set once the handshake has run, so the mutex is not taken on every call.
    connected: AtomicBool,
}

/// A single SSH connection.
///
/// Cloning shares the connection *and* its blocking/timeout settings, which is
/// what every existing caller relies on. [`Session::lease`] is the one way to
/// get the connection with settings of its own.
#[derive(Clone)]
pub struct Session {
    inner: Arc<Inner>,
    // Clones of a borrowed handle share one loan, released with the last clone.
    pub(crate) loan: Option<Arc<crate::connection::Loan>>,
    /// The blocking/timeout state this handle's operations run under. The same
    /// `Arc` as `inner.settings` unless the handle came from [`Session::lease`].
    ops: Arc<channel::Settings>,
}

/// A late confirmation returned after its recipient timed out must send CLOSE
/// instead of silently discarding the raw channel. This also covers the race
/// where the reply is queued in a oneshot at the instant the receiver expires.
struct PendingChannel(Option<russh::Channel<russh::client::Msg>>);

impl Drop for PendingChannel {
    fn drop(&mut self) {
        if let Some(channel) = self.0.take() {
            runtime().spawn(async move {
                let _ =
                    tokio::time::timeout(std::time::Duration::from_millis(500), channel.close())
                        .await;
            });
        }
    }
}

impl Session {
    pub fn new() -> Result<Self, Error> {
        let settings = Arc::new(channel::Settings::new());
        Ok(Self {
            loan: None,
            ops: Arc::clone(&settings),
            inner: Arc::new(Inner {
                forwards: Arc::new(forward::Registry::new(Arc::clone(&settings))),
                settings,
                host_key: Arc::new(Mutex::new(None)),
                banner: Arc::new(Mutex::new(None)),
                legacy_sha1_signature: AtomicBool::new(false),
                authenticated: AtomicBool::new(false),
                auth_deadline: OnceLock::new(),
                pending: Mutex::new(Pending::default()),
                handle: Arc::new(tokio::sync::RwLock::new(None)),
                lifetime: tokio::sync::watch::channel(()).0,
                retired_for_leasing: AtomicBool::new(false),
                connected: AtomicBool::new(false),
            }),
        })
    }

    pub fn set_tcp_stream(&mut self, stream: TcpStream) {
        self.inner.pending.lock().unwrap().stream = Some(stream);
    }

    pub fn handshake(&mut self) -> Result<(), Error> {
        let stream = self
            .inner
            .pending
            .lock()
            .unwrap()
            .stream
            .take()
            .ok_or_else(|| other("no TCP stream was provided"))?;
        self.inner
            .settings
            .set_socket(&stream)
            .map_err(|error| other(format!("could not retain the SSH shutdown handle: {error}")))?;

        let mut config = Config::default();
        {
            let pending = self.inner.pending.lock().unwrap();
            apply_prefs(&mut config, &pending.prefs)?;
            if let Some(interval) = pending.keepalive {
                config.keepalive_interval =
                    Some(std::time::Duration::from_secs(u64::from(interval)));
            }
        }

        let handler = ClientHandler {
            host_key: Arc::clone(&self.inner.host_key),
            banner: Arc::clone(&self.inner.banner),
            forwards: Arc::clone(&self.inner.forwards),
        };

        // The deadline has to bound the handshake itself, not just channel I/O.
        // A peer that accepts TCP and then says nothing leaves `connect_stream`
        // awaiting the banner forever; the callers that wrap a connect in
        // `tokio::time::timeout` (`ping_hosts_core`, `collect_health_snapshot`)
        // then return on schedule while the `spawn_blocking` worker stays parked
        // on this future, holding both a thread and the socket — once per host,
        // per poll. Dropping the future drops the stream, which is what closes
        // it and releases the worker; `connect_deadline.rs` asserts exactly that
        // by watching for EOF on the peer side.
        let settings = Arc::clone(&self.inner.settings);
        let deadline = settings.timeout();

        let handle = block_on(async move {
            // `?` cannot convert these two: the block's error type is the
            // facade's, and only `russh::Error` has a `From` impl for it.
            stream.set_nonblocking(true).map_err(|error| {
                other(format!(
                    "the socket could not be made non-blocking: {error}"
                ))
            })?;
            let stream = tokio::net::TcpStream::from_std(stream).map_err(|error| {
                other(format!("the socket could not be handed to tokio: {error}"))
            })?;
            let connect = russh::client::connect_stream(Arc::new(config), stream, handler);
            let connected: Result<Handle<ClientHandler>, russh::Error> = match deadline {
                Some(limit) => match tokio::time::timeout(limit, connect).await {
                    Ok(result) => result,
                    Err(_) => {
                        settings.abort();
                        return Err(other(format!(
                            "the SSH handshake did not finish within {} ms; the peer accepted \
                             the TCP connection but never completed the exchange",
                            limit.as_millis()
                        )));
                    }
                },
                None => connect.await,
            };
            connected.map_err(Error::from)
        })?;

        *self.inner.handle.blocking_write() = Some(handle);
        self.inner.connected.store(true, Ordering::SeqCst);
        Ok(())
    }

    pub fn set_timeout(&self, timeout_ms: u32) {
        self.ops.set_timeout(timeout_ms);
    }

    /// Abort the owned connection socket without waiting for the peer.
    ///
    /// This ends the connection for every handle to it, leased or not.
    pub(crate) fn abort(&self) {
        self.ops.abort();
    }

    pub fn set_blocking(&self, blocking: bool) {
        self.ops.set_blocking(blocking);
    }

    /// The same live connection, with blocking and timeout state of its own.
    ///
    /// For lending one retained connection to several operations at once: what
    /// one of them sets with [`set_blocking`](Self::set_blocking) or
    /// [`set_timeout`](Self::set_timeout) is invisible to the others. Only the
    /// settings are separate — an explicit [`abort`](Self::abort) remains
    /// shared, while a leased request timing out does not abort the link.
    pub(crate) fn lease(&self, timeout_ms: u32) -> Session {
        Session {
            loan: self.loan.clone(),
            inner: Arc::clone(&self.inner),
            ops: Arc::new(self.inner.settings.view(timeout_ms)),
        }
    }

    pub(crate) fn reused_channels(&self) -> u64 {
        self.ops.reused_channels()
    }

    pub(crate) fn active_channels(&self) -> usize {
        self.ops.active_channels()
    }

    pub(crate) fn has_other_handles(&self) -> bool {
        Arc::strong_count(&self.inner) > 1
    }

    /// A connection with an abandoned open can still have active borrowers,
    /// but must be replaced before it is lent to another operation.
    pub(crate) fn accepts_new_leases(&self) -> bool {
        self.authenticated()
            && !self.inner.retired_for_leasing.load(Ordering::SeqCst)
            && self
                .inner
                .handle
                .try_read()
                .is_ok_and(|handle| handle.as_ref().is_some_and(|handle| !handle.is_closed()))
    }

    pub fn authenticated(&self) -> bool {
        !self.ops.aborted() && self.inner.authenticated.load(Ordering::SeqCst)
    }

    fn ensure_connected(&self) -> Result<(), Error> {
        if self.ops.aborted() {
            Err(other(
                "SSH connection was closed after an operation timed out",
            ))
        } else if self.inner.connected.load(Ordering::SeqCst) {
            Ok(())
        } else {
            Err(other("handshake has not run"))
        }
    }

    pub(super) fn run<T, F>(&self, operation: &str, future: F) -> Result<T, Error>
    where
        T: Send,
        F: std::future::Future<Output = Result<T, Error>> + Send,
    {
        self.ops.run(operation, future)
    }
}

fn apply_prefs(config: &mut Config, prefs: &[(MethodType, String)]) -> Result<(), Error> {
    // `Preferred` lives in a private module, so the fields are assigned in
    // place instead of naming the type.
    for (method, wanted) in prefs {
        let names: Vec<&str> = wanted
            .split(',')
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .collect();
        if names.is_empty() {
            continue;
        }
        // Each category has its own name type with a fallible `TryFrom<&str>`,
        // which is what gives us libssh2's fail-closed behaviour for a typo
        // instead of silently ignored preferences.
        match method {
            MethodType::Kex => {
                let parsed = names
                    .iter()
                    .map(|name| russh::kex::Name::try_from(*name))
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|_| other(format!("unsupported kex algorithm in '{wanted}'")))?;
                config.preferred.kex = parsed.into();
            }
            MethodType::HostKey => {
                let parsed = names
                    .iter()
                    .map(|name| name.parse::<russh::keys::Algorithm>())
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|_| other(format!("unsupported host key algorithm in '{wanted}'")))?;
                config.preferred.key = parsed.into();
            }
            MethodType::CryptCs | MethodType::CryptSc => {
                let parsed = names
                    .iter()
                    .map(|name| russh::cipher::Name::try_from(*name))
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|_| other(format!("unsupported cipher in '{wanted}'")))?;
                config.preferred.cipher = parsed.into();
            }
            MethodType::MacCs | MethodType::MacSc => {
                let parsed = names
                    .iter()
                    .map(|name| russh::mac::Name::try_from(*name))
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|_| other(format!("unsupported mac in '{wanted}'")))?;
                config.preferred.mac = parsed.into();
            }
            MethodType::CompCs | MethodType::CompSc => {
                let parsed = names
                    .iter()
                    .map(|name| russh::compression::Name::try_from(*name))
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|_| other(format!("unsupported compression in '{wanted}'")))?;
                config.preferred.compression = parsed.into();
            }
            // Not negotiated as a list: signature algorithms are chosen per
            // authentication attempt, languages are never configured.
            MethodType::SignAlgo | MethodType::LangCs | MethodType::LangSc => {}
        }
    }
    Ok(())
}

impl Session {
    pub(crate) fn set_auth_deadline(&self, deadline: Instant) {
        let _ = self.inner.auth_deadline.set(deadline);
    }

    pub(crate) fn ensure_auth_connection_live(&self) -> Result<(), Error> {
        self.ensure_connected()?;
        if self
            .inner
            .handle
            .try_read()
            .is_ok_and(|guard| guard.as_ref().is_some_and(Handle::is_closed))
        {
            return Err(other("SSH connection closed during authentication"));
        }
        Ok(())
    }

    fn run_auth<T, F>(&self, operation: &str, uses_ssh: bool, future: F) -> Result<T, Error>
    where
        T: Send,
        F: std::future::Future<Output = Result<T, Error>> + Send,
    {
        if uses_ssh {
            self.ensure_auth_connection_live()?;
        }
        let bounded = async {
            let Some(&deadline) = self.inner.auth_deadline.get() else {
                return future.await;
            };
            if Instant::now() < deadline {
                if let Ok(result) = tokio::time::timeout_at(deadline.into(), future).await {
                    return result;
                }
            }
            if uses_ssh {
                self.ops.abort();
            }
            Err(other(format!(
                "SSH {operation} timed out at the connection deadline"
            )))
        };
        if uses_ssh {
            self.run(operation, bounded)
        } else {
            self.inner.settings.run_independent(operation, bounded)
        }
    }

    fn auth_result(
        &self,
        result: russh::client::AuthResult,
        refusal: impl FnOnce() -> String,
    ) -> Result<(), Error> {
        match result {
            russh::client::AuthResult::Success => {
                self.inner.authenticated.store(true, Ordering::SeqCst);
                Ok(())
            }
            russh::client::AuthResult::Failure {
                remaining_methods,
                partial_success,
            } => {
                // russh also reports an empty method set when its auth reply
                // receiver closes. Either way, there is no next method to try.
                if remaining_methods.is_empty() {
                    self.ensure_auth_connection_live()?;
                }
                let message = if partial_success {
                    "the server accepted this factor and requires further authentication".into()
                } else {
                    refusal()
                };
                Err(
                    Error::new(ErrorKind::PublicKeyRefused, message).with_auth_failure(
                        AuthFailure {
                            methods: remaining_methods.iter().map(Into::into).collect(),
                            partial_success,
                        },
                    ),
                )
            }
        }
    }

    pub(crate) fn userauth_none(&self, username: &str) -> Result<(), Error> {
        self.ensure_auth_connection_live()?;
        let result = self.run_auth("authentication method discovery", true, async {
            let mut guard = self.inner.handle.write().await;
            let handle = guard
                .as_mut()
                .ok_or_else(|| other("handshake has not run"))?;
            Ok(handle.authenticate_none(username).await?)
        })?;
        self.auth_result(result, || "the server requires authentication".into())
    }

    pub fn userauth_pubkey_file(
        &self,
        username: &str,
        pubkey: Option<&std::path::Path>,
        privatekey: &std::path::Path,
        passphrase: Option<&str>,
    ) -> Result<(), Error> {
        self.authenticate_file(username, pubkey, privatekey, passphrase, None)
            .map(|_| ())
    }

    /// An identity may appear on disk and in an agent. Compare the actual
    /// offered wire identity (including the certificate, when present).
    pub(crate) fn userauth_pubkey_file_once(
        &self,
        username: &str,
        pubkey: Option<&std::path::Path>,
        privatekey: &std::path::Path,
        passphrase: Option<&str>,
        attempted: &mut HashSet<Vec<u8>>,
    ) -> Result<bool, Error> {
        self.authenticate_file(username, pubkey, privatekey, passphrase, Some(attempted))
    }

    fn authenticate_file(
        &self,
        username: &str,
        pubkey: Option<&std::path::Path>,
        privatekey: &std::path::Path,
        passphrase: Option<&str>,
        attempted: Option<&mut HashSet<Vec<u8>>>,
    ) -> Result<bool, Error> {
        self.ensure_auth_connection_live()?;
        let unavailable =
            |error: Error| Error::new(ErrorKind::AuthIdentityUnavailable, error.message());
        // russh derives the public half from the private key, so a mismatched
        // separate `.pub` file is ignored rather than rejected.
        let key = load_private_key(privatekey, passphrase).map_err(unavailable)?;
        let cert = pubkey
            .map(read_certificate)
            .transpose()
            .map_err(unavailable)?;
        let blob = attempted.as_ref().and_then(|_| {
            match &cert {
                Some(cert) => cert.to_bytes(),
                None => key.public_key().to_bytes(),
            }
            .ok()
        });
        if let (Some(attempted), Some(blob)) = (&attempted, &blob) {
            if attempted.contains(blob) {
                return Ok(false);
            }
        }

        // `pubkey` is the `-cert.pub` sibling when the app found one
        // (`embedded_ssh::user_certificate_for`). It is a *certificate*, not a
        // plain public key, and the server only accepts the certificate form
        // when the key itself is not authorized — which is exactly the
        // `TrustedUserCAKeys` setup this exists for.
        let result = if let Some(cert) = &cert {
            let is_rsa = key.algorithm().is_rsa();
            let mut signer = LocalKeySigner {
                key: std::sync::Arc::clone(&key),
            };
            self.run_auth("certificate authentication", true, async {
                let mut guard = self.inner.handle.write().await;
                let Some(handle) = guard.as_mut() else {
                    return Err(other("handshake has not run"));
                };
                // A certificate is never signed with SHA-1. OpenSSH 8.8+ does not
                // offer the legacy `ssh-rsa-cert-v01` type at all, so an RSA
                // certificate gets SHA-2 even when the server advertised
                // nothing; `rsa_hash_alg`'s `None` means exactly that legacy
                // signature, which is right for a bare key and wrong here.
                let hash_alg = match rsa_hash_alg(handle, is_rsa).await? {
                    Some(algorithm) => Some(algorithm),
                    None if is_rsa => Some(russh::keys::HashAlg::Sha512),
                    None => None,
                };
                handle
                    .authenticate_certificate_with(username, cert.clone(), hash_alg, &mut signer)
                    .await
                    .map_err(|error| {
                        let message = format!("the key could not sign the certificate: {error}");
                        if handle.is_closed() {
                            other(message)
                        } else {
                            Error::new(ErrorKind::AuthIdentityUnavailable, message)
                        }
                    })
            })?
        } else {
            // The file-backed key signs directly when no certificate is supplied.
            self.run_auth("public-key authentication", true, async {
                let mut guard = self.inner.handle.write().await;
                let Some(handle) = guard.as_mut() else {
                    return Err(other("handshake has not run"));
                };
                let is_rsa = key.algorithm().is_rsa();
                let hash_alg = rsa_hash_alg(handle, is_rsa).await?;
                let signer = russh::keys::PrivateKeyWithHashAlg::new(key.clone(), hash_alg);
                let first = handle.authenticate_publickey(username, signer).await?;
                if !is_rsa
                    || hash_alg.is_none()
                    || handle.is_closed()
                    || !matches!(
                        &first,
                        russh::client::AuthResult::Failure {
                            remaining_methods,
                            partial_success: false,
                        } if remaining_methods.contains(&russh::MethodKind::PublicKey)
                    )
                {
                    // `hash_alg.is_none()` on a successful *RSA* auth means the server
                    // advertised no SHA-2 algorithm, so this connection went out with
                    // the legacy signature rather than being downgraded to it. A
                    // non-RSA key never gets here with a hash at all.
                    if used_legacy_sha1_signature(accepted_auth_factor(&first), is_rsa, hash_alg) {
                        self.inner
                            .legacy_sha1_signature
                            .store(true, Ordering::Relaxed);
                    }
                    return Ok(first);
                }
                // A server old enough that `server-sig-algs` lists only `ssh-rsa`,
                // or one that never sent the extension, may refuse the SHA-2
                // attempt. One legacy retry is what a pre-7.2 server needs, and it
                // is attempted only after the modern signature was refused.
                let signer = russh::keys::PrivateKeyWithHashAlg::new(key.clone(), None);
                let retried = handle.authenticate_publickey(username, signer).await?;
                // Only when the fallback is what succeeded: the first attempt was
                // already recorded as clean, and a second failure leaves nothing to
                // report.
                if accepted_auth_factor(&retried) {
                    self.inner
                        .legacy_sha1_signature
                        .store(true, Ordering::Relaxed);
                }
                Ok(retried)
            })?
        };
        // Record a wire result. A failed local signer leaves another source
        // free to use the same identity if it can produce the signature.
        if let (Some(attempted), Some(blob)) = (attempted, blob) {
            attempted.insert(blob);
        }
        self.auth_result(result, || {
            cert.as_ref().map_or_else(
                || "the server rejected this public key".into(),
                |cert| explain_certificate_refusal(cert, username),
            )
        })
        .map(|()| true)
    }

    pub fn userauth_password(&self, username: &str, password: &str) -> Result<(), Error> {
        self.ensure_connected()?;
        let result = self.run_auth("password authentication", true, async {
            let mut guard = self.inner.handle.write().await;
            let handle = guard
                .as_mut()
                .ok_or_else(|| other("handshake has not run"))?;
            Ok::<_, Error>(handle.authenticate_password(username, password).await?)
        })?;
        self.auth_result(result, || "the server rejected the account password".into())
    }

    pub fn userauth_keyboard_interactive<P: KeyboardInteractivePrompt>(
        &self,
        username: &str,
        prompter: &mut P,
    ) -> Result<(), Error> {
        use russh::client::KeyboardInteractiveAuthResponse as Response;

        self.ensure_connected()?;
        let mut response = self.run_auth("keyboard-interactive authentication", true, async {
            let mut guard = self.inner.handle.write().await;
            let handle = guard
                .as_mut()
                .ok_or_else(|| other("handshake has not run"))?;
            Ok::<_, Error>(
                handle
                    .authenticate_keyboard_interactive_start(username, None::<String>)
                    .await?,
            )
        })?;

        loop {
            match response {
                Response::Success => {
                    self.inner.authenticated.store(true, Ordering::SeqCst);
                    return Ok(());
                }
                Response::Failure {
                    remaining_methods,
                    partial_success,
                } => {
                    return self.auth_result(
                        russh::client::AuthResult::Failure {
                            remaining_methods,
                            partial_success,
                        },
                        || "keyboard-interactive authentication was refused".into(),
                    );
                }
                Response::InfoRequest {
                    name,
                    instructions,
                    prompts,
                } => {
                    let converted: Vec<Prompt<'_>> = prompts
                        .iter()
                        .map(|prompt| Prompt {
                            text: std::borrow::Cow::Owned(prompt.prompt.clone()),
                            echo: prompt.echo,
                        })
                        .collect();
                    let answers = prompter
                        .prompt(&name, &instructions, &converted)
                        .inspect_err(|_| {
                            self.ops.abort();
                        })?;
                    response = self.run_auth(
                        "keyboard-interactive authentication response",
                        true,
                        async {
                            let mut guard = self.inner.handle.write().await;
                            let handle = guard
                                .as_mut()
                                .ok_or_else(|| other("handshake has not run"))?;
                            Ok::<_, Error>(
                                handle
                                    .authenticate_keyboard_interactive_respond(answers)
                                    .await?,
                            )
                        },
                    )?;
                }
            }
        }
    }

    pub fn agent(&self) -> Result<Agent, Error> {
        // No fallible step here: the connection to the agent happens in
        // `Agent::connect`, because libssh2's two-step shape is what the
        // caller in `embedded_ssh` follows.
        Ok(Agent::new(self.clone()))
    }

    pub fn banner(&self) -> Option<String> {
        self.inner.banner.lock().unwrap().clone()
    }

    /// Whether this connection authenticated with the legacy SHA-1 `ssh-rsa`
    /// signature. Reported once, by the layer that knows the host name.
    ///
    /// False covers both "SHA-2 worked" and "no RSA key was used", which are the
    /// same thing to a caller deciding whether to warn.
    pub fn used_legacy_sha1_signature(&self) -> bool {
        self.inner.legacy_sha1_signature.load(Ordering::Relaxed)
    }

    pub fn host_key(&self) -> Option<(Vec<u8>, HostKeyKind)> {
        let captured = self.inner.host_key.lock().unwrap();
        captured
            .as_ref()
            .map(|captured| (captured.blob.clone(), captured.kind))
    }

    pub fn host_key_hash(&self, hash: HashType) -> Option<Vec<u8>> {
        use sha2::Digest as _;
        let captured = self.inner.host_key.lock().unwrap();
        let captured = captured.as_ref()?;
        match hash {
            // Only SHA-256 is used by this crate (`fingerprint_sha256`). The
            // other two would need extra digest crates for no caller.
            HashType::Sha256 => Some(sha2::Sha256::digest(&captured.blob).to_vec()),
            HashType::Md5 | HashType::Sha1 => None,
        }
    }

    pub fn disconnect(
        &self,
        _reason: Option<DisconnectCode>,
        description: &str,
        _lang: Option<&str>,
    ) -> Result<(), Error> {
        if !self.inner.connected.load(Ordering::SeqCst) {
            return Ok(());
        }
        self.run("disconnect", async {
            let guard = self.inner.handle.read().await;
            let Some(handle) = guard.as_ref() else {
                return Err(other("handshake has not run"));
            };
            handle
                .disconnect(Disconnect::ByApplication, description, "")
                .await?;
            Ok(())
        })
    }

    /// Open a subsystem channel while leaving the terminal's operation
    /// settings alone. A failed SFTP open does not abort the SSH connection.
    pub fn open_sftp_attachment(&self) -> Result<Sftp, Error> {
        self.lease(15_000).open_transfer_sftp()
    }

    /// Terminal and managed transfers both read back staged files before publication.
    /// With 16 concurrent reads a slow link can queue megabytes of replies ahead of
    /// a request whose timer is already running. Bound that queue and allow 30s per
    /// request without changing the caller's connection or channel-open deadline.
    pub(crate) fn open_transfer_sftp(&self) -> Result<Sftp, Error> {
        self.sftp_with_options(30, Some(2))
    }

    pub fn sftp(&self) -> Result<Sftp, Error> {
        self.sftp_with_timeout(10)
    }

    pub(crate) fn sftp_with_timeout(&self, timeout_secs: u64) -> Result<Sftp, Error> {
        self.sftp_with_options(timeout_secs, None)
    }

    fn sftp_with_options(
        &self,
        timeout_secs: u64,
        max_concurrent_reads: Option<usize>,
    ) -> Result<Sftp, Error> {
        self.ensure_connected()?;
        let mut channel = self.open_raw_session_channel()?;
        let requested = self.run("SFTP subsystem request", async {
            channel.request_subsystem(true, "sftp").await?;
            loop {
                match channel.wait().await {
                    Some(russh::ChannelMsg::Success) => return Ok(()),
                    Some(russh::ChannelMsg::Failure) => return Err(other("the SSH server rejected the SFTP subsystem request")),
                    Some(russh::ChannelMsg::Eof | russh::ChannelMsg::Close) | None => return Err(other("SSH channel closed before the server replied to the SFTP subsystem request")),
                    Some(russh::ChannelMsg::Data { .. } | russh::ChannelMsg::ExtendedData { .. }) => return Err(other("SSH server sent SFTP data before acknowledging the subsystem request")),
                    _ => (),
                }
            }
        });
        if let Err(error) = requested {
            // Before into_stream the raw channel has no close-on-drop writer.
            // A rejected/timed-out subsystem must release only its own channel.
            let _ = self.ops.run_independent("SFTP channel close", async {
                channel.close().await.map_err(Error::from)
            });
            return Err(error);
        }
        let session = self.run("SFTP initialization", async {
            Ok::<_, Error>(
                russh_sftp::client::SftpSession::new_with_config(
                    channel.into_stream(),
                    russh_sftp::client::Config {
                        request_timeout_secs: timeout_secs.max(1),
                        max_concurrent_reads: max_concurrent_reads.unwrap_or_else(|| {
                            russh_sftp::client::Config::default().max_concurrent_reads
                        }),
                        ..Default::default()
                    },
                )
                .await?,
            )
        })?;
        Ok(Sftp::new(session, self.ops.track_channel()))
    }

    fn open_raw_session_channel(&self) -> Result<russh::Channel<russh::client::Msg>, Error> {
        self.ensure_connected()?;
        if Arc::ptr_eq(&self.ops, &self.inner.settings) {
            return self.run("session channel open", async {
                let guard = self.inner.handle.read().await;
                let handle = guard
                    .as_ref()
                    .ok_or_else(|| other("handshake has not run"))?;
                Ok(handle.channel_open_session().await?)
            });
        }
        self.open_leased_channel(None)
    }

    fn open_leased_channel(
        &self,
        forward: Option<(String, u16)>,
    ) -> Result<russh::Channel<russh::client::Msg>, Error> {
        let kind = if forward.is_some() {
            "direct-tcpip"
        } else {
            "session"
        };
        // Both russh open methods send OPEN before awaiting confirmation.
        // Cancelling that future can strand a remote channel. Keep collecting
        // the reply until the connection owner disappears, and close late opens.
        let handle = Arc::clone(&self.inner.handle);
        let mut lifetime = self.inner.lifetime.subscribe();
        let (sender, receiver) = tokio::sync::oneshot::channel();
        runtime().spawn(async move {
            let result = tokio::select! {
                _ = lifetime.changed() => return,
                result = async {
                    let guard = handle.read().await;
                    let handle = guard.as_ref().ok_or_else(|| other("handshake has not run"))?;
                    let channel = match forward {
                        Some((host, port)) => handle.channel_open_direct_tcpip(
                            host, u32::from(port), "127.0.0.1", 0
                        ).await?,
                        None => handle.channel_open_session().await?,
                    };
                    Ok::<_, Error>(PendingChannel(Some(channel)))
                } => result,
            };
            // PendingChannel closes itself if the recipient disappeared.
            let _ = sender.send(result);
        });
        let timeout = self
            .ops
            .timeout()
            .unwrap_or(std::time::Duration::from_secs(60));
        match block_on(async { tokio::time::timeout(timeout, receiver).await }) {
            Ok(Ok(Ok(mut channel))) => Ok(channel.0.take().expect("pending channel owns its open")),
            Ok(Ok(Err(error))) => Err(error),
            Ok(Err(_)) => Err(other("SSH connection closed while opening channel")),
            Err(_) => {
                self.inner.retired_for_leasing.store(true, Ordering::SeqCst);
                Err(other(format!(
                    "SSH {kind} channel open timed out after {} ms",
                    timeout.as_millis()
                )))
            }
        }
    }

    pub fn channel_session(&self) -> Result<Channel, Error> {
        let channel = self.open_raw_session_channel()?;
        Ok(channel::open(channel, Arc::clone(&self.ops)))
    }

    pub fn channel_direct_tcpip(
        &self,
        host: &str,
        port: u16,
        _src: Option<(&str, u16)>,
    ) -> Result<Channel, Error> {
        self.ensure_connected()?;
        if !Arc::ptr_eq(&self.ops, &self.inner.settings) {
            let channel = self.open_leased_channel(Some((host.to_owned(), port)))?;
            return Ok(channel::open(channel, Arc::clone(&self.ops)));
        }
        let channel = self.run("direct-tcpip channel open", async {
            let guard = self.inner.handle.read().await;
            let Some(handle) = guard.as_ref() else {
                return Err(other("handshake has not run"));
            };
            Ok::<_, Error>(
                handle
                    .channel_open_direct_tcpip(host, u32::from(port), "127.0.0.1", 0)
                    .await?,
            )
        })?;
        Ok(channel::open(channel, Arc::clone(&self.ops)))
    }

    pub fn channel_forward_listen(
        &self,
        remote_port: u16,
        host: Option<&str>,
        _queue_maxsize: Option<u32>,
    ) -> Result<(Listener, u16), Error> {
        self.ensure_connected()?;
        let address = host.unwrap_or("0.0.0.0").to_string();
        let bound = self.run("remote forwarding request", async {
            let guard = self.inner.handle.read().await;
            let Some(handle) = guard.as_ref() else {
                return Err(other("handshake has not run"));
            };
            Ok::<_, Error>(
                handle
                    .tcpip_forward(address, u32::from(remote_port))
                    .await?,
            )
        })?;
        // russh's `tcpip_forward` reports the server's port **only when we asked
        // for 0** (dynamic allocation); for an explicit port it returns 0. Taking
        // that literally binds the listener to port 0, so every arriving channel
        // is filed under 0 and `accept()` never sees it -- the connection hangs
        // open with no data. Prefer a non-zero answer, otherwise trust the port
        // we asked for.
        let effective = if bound != 0 {
            bound
        } else if remote_port != 0 {
            u32::from(remote_port)
        } else {
            return Err(other("the server did not report a bound port"));
        };
        let port = u16::try_from(effective).map_err(|_| {
            other(format!(
                "the server reported an unrepresentable bound port {effective}"
            ))
        })?;
        Ok((
            Listener::new(u32::from(port), Arc::clone(&self.inner.forwards)),
            port,
        ))
    }

    pub fn set_keepalive(&self, _want_reply: bool, interval: u32) {
        let mut pending = self.inner.pending.lock().unwrap();
        if !self.inner.connected.load(Ordering::SeqCst) {
            pending.keepalive = Some(interval);
        }
        // After the handshake russh's interval is fixed; `keepalive_send` is the
        // path the liveness checks use.
    }

    pub fn keepalive_send(&self) -> Result<u32, Error> {
        self.ensure_connected()?;
        self.ops.run_independent("SSH keepalive reply", async {
            let guard = self.inner.handle.read().await;
            let handle = guard
                .as_ref()
                .ok_or_else(|| other("handshake has not run"))?;
            // send_keepalive only enqueues the message. Ping waits for a reply.
            handle.send_ping().await?;
            if handle.is_closed() {
                return Err(other("SSH connection closed during keepalive"));
            }
            Ok(0)
        })
    }

    pub fn supported_algs(&self, method: MethodType) -> Result<Vec<&'static str>, Error> {
        Ok(supported_names(method))
    }

    pub fn method_pref(&self, method: MethodType, prefs: &str) -> Result<(), Error> {
        let mut pending = self.inner.pending.lock().unwrap();
        if self.inner.connected.load(Ordering::SeqCst) {
            return Err(other(
                "algorithm preferences must be set before the handshake",
            ));
        }
        pending.prefs.push((method, prefs.to_string()));
        Ok(())
    }
}

/// The names this backend accepts, for `ssh_algo::narrow` to filter against.
///
/// Deliberately **permissive**: a name listed here but unknown to russh still
/// fails closed in `apply_prefs`, while a name missing here would be dropped
/// silently — so the error is on the generous side. It is a snapshot, not a
/// query; russh exposes no runtime capability list.
fn supported_names(method: MethodType) -> Vec<&'static str> {
    const KEX: &[&str] = &[
        "curve25519-sha256",
        "curve25519-sha256@libssh.org",
        "ecdh-sha2-nistp256",
        "ecdh-sha2-nistp384",
        "ecdh-sha2-nistp521",
        "diffie-hellman-group16-sha512",
        "diffie-hellman-group18-sha512",
        "diffie-hellman-group14-sha256",
    ];
    const HOSTKEY: &[&str] = &[
        "ssh-ed25519",
        "ecdsa-sha2-nistp256",
        "ecdsa-sha2-nistp384",
        "ecdsa-sha2-nistp521",
        "rsa-sha2-512",
        "rsa-sha2-256",
        "ssh-rsa",
    ];
    const CIPHER: &[&str] = &[
        "chacha20-poly1305@openssh.com",
        "aes256-gcm@openssh.com",
        "aes128-gcm@openssh.com",
        "aes256-ctr",
        "aes192-ctr",
        "aes128-ctr",
    ];
    const MAC: &[&str] = &[
        "hmac-sha2-256-etm@openssh.com",
        "hmac-sha2-512-etm@openssh.com",
        "hmac-sha2-256",
        "hmac-sha2-512",
    ];
    // russh is built without the `flate2` feature here, so compression is `none`.
    const COMP: &[&str] = &["none"];

    match method {
        MethodType::Kex => KEX.to_vec(),
        MethodType::HostKey => HOSTKEY.to_vec(),
        MethodType::CryptCs | MethodType::CryptSc => CIPHER.to_vec(),
        MethodType::MacCs | MethodType::MacSc => MAC.to_vec(),
        MethodType::CompCs | MethodType::CompSc => COMP.to_vec(),
        // Never configured and never queried: `SshAlgoPrefs` has no field for
        // these three, and `ssh_algo::supported_algorithms` returns `None` before
        // reaching this function. The empty list is the shape of the match, not a
        // claim that the build supports no language algorithm — a reader who took
        // it that way would go looking for a query that does not exist.
        MethodType::LangCs | MethodType::LangSc | MethodType::SignAlgo => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use russh::keys::ssh_key::certificate::{Builder, CertType};
    use russh::keys::ssh_key::{private::Ed25519Keypair, PrivateKey};

    #[test]
    fn a_late_leased_channel_confirmation_is_closed_without_aborting_the_connection() {
        check_late_confirmation(false);
    }

    #[test]
    fn a_late_forward_confirmation_is_closed_and_the_connection_is_retired() {
        check_late_confirmation(true);
    }

    fn check_late_confirmation(forward: bool) {
        use std::time::Duration;
        struct DelayedServer {
            first: bool,
            closed: Option<std::sync::mpsc::Sender<()>>,
        }
        impl russh::server::Handler for DelayedServer {
            type Error = russh::Error;
            async fn auth_password(
                &mut self,
                _: &str,
                _: &str,
            ) -> Result<russh::server::Auth, Self::Error> {
                Ok(russh::server::Auth::Accept)
            }
            async fn channel_open_session(
                &mut self,
                _: russh::Channel<russh::server::Msg>,
                reply: russh::server::ChannelOpenHandle,
                _: &mut russh::server::Session,
            ) -> Result<(), Self::Error> {
                if self.first {
                    self.first = false;
                    tokio::time::sleep(Duration::from_millis(200)).await;
                }
                reply.accept().await;
                Ok(())
            }
            async fn channel_open_direct_tcpip(
                &mut self,
                channel: russh::Channel<russh::server::Msg>,
                _: &str,
                _: u32,
                _: &str,
                _: u32,
                reply: russh::server::ChannelOpenHandle,
                session: &mut russh::server::Session,
            ) -> Result<(), Self::Error> {
                self.channel_open_session(channel, reply, session).await
            }
            async fn channel_close(
                &mut self,
                _: russh::ChannelId,
                _: &mut russh::server::Session,
            ) -> Result<(), Self::Error> {
                if let Some(closed) = self.closed.take() {
                    let _ = closed.send(());
                }
                Ok(())
            }
        }
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        listener.set_nonblocking(true).unwrap();
        let (closed_tx, closed_rx) = std::sync::mpsc::channel();
        let server = runtime().spawn(async move {
            let listener = tokio::net::TcpListener::from_std(listener).unwrap();
            let (stream, _) = listener.accept().await.unwrap();
            let cfg = Arc::new(russh::server::Config {
                keys: vec![Ed25519Keypair::from_seed(&[17; 32]).into()],
                auth_rejection_time: Duration::ZERO,
                ..Default::default()
            });
            let running = russh::server::run_stream(
                cfg,
                stream,
                DelayedServer {
                    first: true,
                    closed: Some(closed_tx),
                },
            )
            .await
            .unwrap();
            let _ = running.await;
        });
        let mut owner = Session::new().unwrap();
        owner.set_tcp_stream(TcpStream::connect(addr).unwrap());
        owner.set_timeout(5000);
        owner.handshake().unwrap();
        owner.userauth_password("fixture", "synthetic").unwrap();
        let borrower = owner.lease(50);
        let open = if forward {
            borrower.channel_direct_tcpip("127.0.0.1", 22, None)
        } else {
            borrower.channel_session()
        };
        let error = match open {
            Ok(_) => panic!("delayed open did not time out"),
            Err(error) => error,
        };
        assert!(error.to_string().contains("timed out"));
        closed_rx
            .recv_timeout(Duration::from_secs(3))
            .expect("late-open channel must be explicitly closed");
        assert!(owner.authenticated());
        assert!(!owner.accepts_new_leases());
        // An existing owner/borrower can still open and close its own channel.
        let mut sibling = owner.lease(1000).channel_session().unwrap();
        sibling.close().unwrap();
        owner.abort();
        server.abort();
    }

    #[test]
    fn disconnect_obeys_timeout_when_connection_lock_stalls() {
        use std::sync::mpsc;
        use std::time::Duration;

        let session = Session::new().unwrap();
        session.inner.connected.store(true, Ordering::SeqCst);
        session.set_timeout(100);
        let inner = session.inner.clone();
        let (ready_tx, ready_rx) = mpsc::channel();
        let (release_tx, release_rx) = tokio::sync::oneshot::channel::<()>();
        let holder = runtime().spawn(async move {
            let _guard = inner.handle.write().await;
            ready_tx.send(()).unwrap();
            let _ = release_rx.await;
        });
        ready_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        let (result_tx, result_rx) = mpsc::channel();
        let worker = std::thread::spawn(move || {
            let _ = result_tx.send(session.disconnect(None, "test", None));
        });
        let result = result_rx.recv_timeout(Duration::from_millis(500));
        let _ = release_tx.send(());
        worker.join().unwrap();
        block_on(holder).unwrap();
        let error = result.expect("disconnect ignored its timeout").unwrap_err();
        assert!(error.to_string().contains("timed out"), "{error}");
    }

    #[test]
    fn abort_closes_the_owned_socket_without_waiting_for_peer() {
        use std::io::Read;
        use std::net::TcpListener;
        use std::time::Duration;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let socket = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (mut peer, _) = listener.accept().unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
        let session = Session::new().unwrap();
        session.inner.settings.set_socket(&socket).unwrap();
        session.abort();
        assert_eq!(peer.read(&mut [0u8; 1]).unwrap(), 0);
        assert!(session.inner.settings.aborted());
    }

    /// A certificate naming `principals`, valid between two instants.
    ///
    /// Built through the crate the transport already parses with, so the test
    /// needs no `ssh-keygen` and no fixture. What is asserted is our reading of
    /// the fields; generating the input some other way would test the generator.
    fn certificate_for(
        principals: &[&str],
        valid_after: u64,
        valid_before: u64,
    ) -> russh::keys::Certificate {
        let ca = key_from_seed(7);
        let subject = key_from_seed(9);
        let mut builder = Builder::new(
            b"nonce-nonce-non".to_vec(),
            subject.public_key().key_data().clone(),
            valid_after,
            valid_before,
        )
        .expect("a valid window");
        builder.cert_type(CertType::User).expect("user cert");
        builder.key_id("test").expect("key id");
        for principal in principals {
            builder.valid_principal(*principal).expect("principal");
        }
        builder.sign(&ca).expect("signed")
    }

    /// A deterministic Ed25519 key: no entropy source, no ssh-keygen.
    fn key_from_seed(seed: u8) -> PrivateKey {
        let keypair = Ed25519Keypair::from_seed(&[seed; 32]);
        PrivateKey::from(keypair)
    }

    fn now() -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("a clock after 1970")
            .as_secs()
    }

    /// A healthy ed25519/ECDSA login must not be reported as a SHA-1 fallback.
    ///
    /// `hash_alg` is `None` for those key types by construction, so the first
    /// version of this check — `first.success() && hash_alg.is_none()` — warned
    /// on every non-RSA connection. Measured against OpenSSH 10.3: an ed25519
    /// key produced "ssh authenticated with the legacy ssh-rsa (SHA-1)
    /// signature" in `app.log` twice in a row.
    #[test]
    fn only_rsa_without_a_sha2_choice_counts_as_legacy() {
        use russh::keys::HashAlg;
        assert!(
            !used_legacy_sha1_signature(true, false, None),
            "a non-RSA key has no hash choice; that is not a fallback"
        );
        assert!(
            used_legacy_sha1_signature(true, true, None),
            "RSA with no SHA-2 offered really is the legacy signature"
        );
        assert!(
            !used_legacy_sha1_signature(true, true, Some(HashAlg::Sha256)),
            "a SHA-2 signature is not legacy"
        );
        assert!(
            !used_legacy_sha1_signature(false, true, None),
            "a failed attempt reports nothing"
        );
    }

    /// The three refusals a server will not distinguish. If any two of these read
    /// the same, this is the message it replaced.
    #[test]
    fn a_refusal_says_why_the_certificate_could_not_be_used() {
        let now = now();

        let expired = certificate_for(&["alice"], now - 7200, now - 3600);
        let message = explain_certificate_refusal(&expired, "alice");
        assert!(message.contains("expired at"), "{message}");
        assert!(
            message.contains("ssh-keygen -s"),
            "must say how to fix it: {message}"
        );

        let future = certificate_for(&["alice"], now + 3600, now + 7200);
        let message = explain_certificate_refusal(&future, "alice");
        assert!(message.contains("not valid yet"), "{message}");
        assert!(
            message.contains("clock"),
            "a future window is usually a clock: {message}"
        );

        let wrong = certificate_for(&["bob"], now - 60, now + 3600);
        let message = explain_certificate_refusal(&wrong, "alice");
        assert!(message.contains("bob"), "{message}");
        assert!(message.contains("alice"), "{message}");

        // The remaining case: valid, right principal, still refused.
        let fine = certificate_for(&["alice"], now - 60, now + 3600);
        let message = explain_certificate_refusal(&fine, "alice");
        assert!(message.contains("TrustedUserCAKeys"), "{message}");
        assert!(
            message.contains("revoked"),
            "a revoked serial looks the same: {message}"
        );
    }

    /// An all-principals certificate is valid for any user, so the principal check
    /// must not blame the certificate for what is a CA problem.
    #[test]
    fn an_all_principals_certificate_does_not_report_a_principal_mismatch() {
        let now = now();
        let ca = key_from_seed(7);
        let subject = key_from_seed(9);
        let mut builder = Builder::new(
            b"nonce-nonce-non".to_vec(),
            subject.public_key().key_data().clone(),
            now - 60,
            now + 3600,
        )
        .expect("a valid window");
        builder.cert_type(CertType::User).expect("user cert");
        builder.key_id("test").expect("key id");
        builder.all_principals_valid().expect("any principal");
        let certificate = builder.sign(&ca).expect("signed");

        let message = explain_certificate_refusal(&certificate, "anyone");
        assert!(
            message.contains("TrustedUserCAKeys"),
            "a valid any-principal certificate is a CA problem, not a principal one: {message}"
        );
    }
}
