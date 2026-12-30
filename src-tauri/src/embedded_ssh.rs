pub mod file_hash;

use crate::transport::{Error, HashType, HostKeyKind, KeyboardInteractivePrompt, Prompt, Session};
use anyhow::{anyhow, Context, Result};
use base64::{
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD},
    Engine as _,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    io::{ErrorKind, Read, Write},
    net::{Shutdown, TcpListener, TcpStream, ToSocketAddrs},
    path::{Component, Path},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use crate::{
    exec_capture::{BoundedCapture, CapturedExec},
    path_resolver::expand_tilde,
    session::resolve_host,
    store::{config_dir, ensure_config_dir, load_config, restrict_file_to_owner},
    types::{HostProfile, ProxyProfile, ProxyProtocol},
};

// ── Jump-host bridge concurrency limit ─────────────────────────────────────
//
// Each `connect_via_jump_to` call spawns a dedicated bridge thread that ferries
// bytes between a TCP socket and the SSH direct-tcpip channel. Without a cap,
// a batch exec targeting many hosts through the same jump host could spawn
// dozens of threads, each holding its own SSH session to the jump host (no
// pooling yet). We limit the concurrent bridge threads globally to prevent
// unbounded growth. Per-jump-host pooling + health checks + reconnect is a
// future improvement tracked separately.
//
// The counter is best-effort: a thread that errors before incrementing (e.g.,
// channel open fails) doesn't count, and decrement happens via Drop on the
// guard. Override with `AGENT2SSH_MAX_JUMP_THREADS` (0 = unlimited, testing).
const MAX_JUMP_THREADS_DEFAULT: usize = 64;

static JUMP_THREAD_COUNT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

fn max_jump_threads() -> usize {
    std::env::var("AGENT2SSH_MAX_JUMP_THREADS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(MAX_JUMP_THREADS_DEFAULT)
}

/// RAII guard that decrements the jump-thread counter on drop. Returned by
/// `JumpThreadGuard::reserve` — call it before spawning the bridge thread.
/// `counted` records whether `reserve` actually incremented, so Drop only
/// decrements if it did — this is robust against `AGENT2SSH_MAX_JUMP_THREADS`
/// changing between reserve and drop (e.g. tests toggling the env var).
struct JumpThreadGuard {
    counted: bool,
}

impl JumpThreadGuard {
    fn reserve() -> Result<Self> {
        let max = max_jump_threads();
        if max == 0 {
            // Unlimited mode — don't touch the counter.
            return Ok(JumpThreadGuard { counted: false });
        }
        // fetch_add returns the previous value; if it was already >= max, we
        // overshot — back off and report the limit.
        let prev = JUMP_THREAD_COUNT.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        if prev >= max {
            JUMP_THREAD_COUNT.fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
            return Err(anyhow!(
                "jump host bridge thread limit reached: {prev} active (max {max}); raise AGENT2SSH_MAX_JUMP_THREADS or reduce concurrency"
            ));
        }
        Ok(JumpThreadGuard { counted: true })
    }
}

impl Drop for JumpThreadGuard {
    fn drop(&mut self) {
        if self.counted {
            JUMP_THREAD_COUNT.fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
        }
    }
}

#[derive(Debug, Clone)]
pub struct EmbeddedSshConnectionInfo {
    pub host: String,
    pub address: String,
    pub username: String,
    pub fingerprint_sha256: Option<String>,
    pub host_key_algorithm: Option<String>,
    pub auth_method: String,
}

#[derive(Debug)]
pub enum TerminalCommand {
    Input(Vec<u8>),
    InputWithAck(Vec<u8>, tokio::sync::oneshot::Sender<Result<(), String>>),
    Resize { cols: u32, rows: u32 },
    Close,
}

#[derive(Debug)]
pub enum TerminalEvent {
    Connected(EmbeddedSshConnectionInfo),
    Output(Vec<u8>),
    Error(String),
    Closed,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrustedHostFingerprint {
    host: String,
    address: String,
    host_key_algorithm: String,
    fingerprint_sha256: String,
    first_seen_unix: u64,
    last_seen_unix: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostFingerprintStatus {
    pub host: String,
    pub address: String,
    pub host_key_algorithm: String,
    pub fingerprint_sha256: String,
    pub trusted: bool,
    pub expected_host_key_algorithm: Option<String>,
    pub expected_fingerprint_sha256: Option<String>,
}

fn validate_key_path(path: &str) -> Result<()> {
    let raw = path.trim();
    if raw.is_empty() {
        return Err(anyhow!("SSH key_path cannot be empty"));
    }
    if Path::new(raw)
        .components()
        .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(anyhow!("SSH key_path must not contain '..' components"));
    }
    Ok(())
}

/// The name a host key is stored and reported under.
///
/// RSA maps to `ssh-rsa` even when the handshake used `rsa-sha2-256` or
/// `rsa-sha2-512`: those are *signature* algorithms, while the key blob — the
/// thing a user compares against `ssh-keyscan` or OpenSSH's own `known_hosts` —
/// is `ssh-rsa`. `HostKeyKind` is derived from the key itself
/// (`russh_impl::ClientHandler::check_server_key`), not from the negotiated
/// signature algorithm, so one RSA key occupies exactly one slot in
/// `known_hosts.json` no matter which SHA-2 variant won. That is deliberate: a
/// key keyed by signature algorithm would have produced a false untrusted-host
/// verdict — and one stale entry per variant — whenever the negotiation moved
/// between `rsa-sha2-512` and `ssh-rsa` for the same key.
fn host_key_algorithm(kind: HostKeyKind) -> &'static str {
    match kind {
        HostKeyKind::Rsa => "ssh-rsa",
        HostKeyKind::Dss => "ssh-dss",
        HostKeyKind::Ecdsa256 => "ecdsa-sha2-nistp256",
        HostKeyKind::Ecdsa384 => "ecdsa-sha2-nistp384",
        HostKeyKind::Ecdsa521 => "ecdsa-sha2-nistp521",
        HostKeyKind::Ed25519 => "ssh-ed25519",
        HostKeyKind::Unknown => "unknown",
    }
}

fn fingerprint_sha256(session: &Session) -> Option<String> {
    if let Some(hash) = session.host_key_hash(HashType::Sha256) {
        return Some(format!("SHA256:{}", STANDARD_NO_PAD.encode(&hash)));
    }
    let (key, _) = session.host_key()?;
    let digest = Sha256::digest(key);
    Some(format!("SHA256:{}", STANDARD_NO_PAD.encode(digest)))
}

fn known_hosts_path() -> Result<std::path::PathBuf> {
    Ok(config_dir()?.join("known_hosts.json"))
}

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

fn known_host_identity(host: &HostProfile) -> String {
    format!("{}:{}", host.host.trim(), host.port.unwrap_or(22))
}

/// The map key for one host *and* one key type.
///
/// OpenSSH's `known_hosts` keeps a line per (host, key type) pair, and this
/// store has to do the same: a server offers several host keys, and which one is
/// used depends on the negotiated algorithm. Keying by `host:port` alone meant
/// that choosing a different `--hostkey` preference — or a server that started
/// advertising a stronger key — looked exactly like a changed fingerprint, and
/// the connection was refused until the user re-trusted by hand.
///
/// The identity stays a readable prefix rather than the key becoming a nested
/// structure, so `known_hosts.json` can still be grepped for a host.
fn known_host_key(identity: &str, host_key_algorithm: &str) -> String {
    format!("{identity}|{host_key_algorithm}")
}

/// Split a stored key back into (identity, algorithm). Entries written before
/// this split existed have no `|` and carry their algorithm in the value.
fn split_known_host_key(key: &str) -> (&str, Option<&str>) {
    match key.split_once('|') {
        Some((identity, algorithm)) => (identity, Some(algorithm)),
        None => (key, None),
    }
}

fn load_known_host_fingerprints_unlocked() -> Result<HashMap<String, TrustedHostFingerprint>> {
    let path = known_hosts_path()?;
    if !path.exists() {
        return Ok(HashMap::new());
    }
    let raw = std::fs::read_to_string(&path)
        .with_context(|| format!("failed to read known host fingerprints {}", path.display()))?;
    if raw.trim().is_empty() {
        return Ok(HashMap::new());
    }
    let stored: HashMap<String, TrustedHostFingerprint> = serde_json::from_str(&raw)
        .with_context(|| format!("failed to parse known host fingerprints {}", path.display()))?;
    // Entries written before keys carried the algorithm are re-keyed in memory.
    // Every write goes through `save_known_host_fingerprints_unlocked`, so the
    // next successful connection migrates the file in place; a host that is
    // never contacted again keeps its old entry and still verifies, because the
    // lookup below tries both shapes.
    Ok(stored
        .into_iter()
        .map(|(key, entry)| {
            let migrated = match split_known_host_key(&key) {
                (_, Some(_)) => key.clone(),
                (identity, None) => known_host_key(identity, &entry.host_key_algorithm),
            };
            (migrated, entry)
        })
        .collect())
}

fn save_known_host_fingerprints_unlocked(
    fingerprints: &HashMap<String, TrustedHostFingerprint>,
) -> Result<()> {
    ensure_config_dir()?;
    let path = known_hosts_path()?;
    let raw = serde_json::to_string_pretty(fingerprints)?;
    std::fs::write(&path, raw)
        .with_context(|| format!("failed to write known host fingerprints {}", path.display()))?;
    restrict_file_to_owner(&path)?;
    Ok(())
}

fn trust_or_verify_host_fingerprint(
    host: &HostProfile,
    address: &str,
    host_key_algorithm: &str,
    fingerprint_sha256: &str,
) -> Result<()> {
    ensure_config_dir()?;
    let _guard = crate::store::lock_config_file(".known_hosts.lock")?;
    let mut trusted = load_known_host_fingerprints_unlocked()?;
    let identity = known_host_identity(host);
    let key = known_host_key(&identity, host_key_algorithm);
    let now = now_unix_secs();

    // Only the entry for *this* key type is compared. A server that offers both
    // an ED25519 and an RSA host key legitimately has two fingerprints, and which
    // one a connection sees follows the negotiated algorithm — so treating the
    // second as a change of the first is the false positive this store used to
    // produce. A same-algorithm difference is still a real change and still
    // refused.
    if let Some(existing) = trusted.get_mut(&key) {
        if existing.fingerprint_sha256 != fingerprint_sha256 {
            return Err(anyhow!(
                "SSH host fingerprint changed for {} ({}): expected {} {}, got {} {}",
                host.name,
                identity,
                existing.host_key_algorithm,
                existing.fingerprint_sha256,
                host_key_algorithm,
                fingerprint_sha256
            ));
        }
        existing.host = host.name.clone();
        existing.address = address.to_string();
        existing.last_seen_unix = now;
        save_known_host_fingerprints_unlocked(&trusted)?;
        return Ok(());
    }

    trusted.insert(
        key,
        TrustedHostFingerprint {
            host: host.name.clone(),
            address: address.to_string(),
            host_key_algorithm: host_key_algorithm.to_string(),
            fingerprint_sha256: fingerprint_sha256.to_string(),
            first_seen_unix: now,
            last_seen_unix: now,
        },
    );
    save_known_host_fingerprints_unlocked(&trusted)
}

fn probe_host_fingerprint(host: &HostProfile, timeout_secs: u64) -> Result<(String, String)> {
    let mut session = Session::new()?;
    let tcp = connect_transport(host, timeout_secs, 0, None)?;
    tcp.set_read_timeout(Some(Duration::from_secs(timeout_secs)))?;
    tcp.set_write_timeout(Some(Duration::from_secs(timeout_secs)))?;
    session.set_tcp_stream(tcp);
    crate::ssh_algo::apply_algo_prefs(&session, crate::ssh_algo::load_algo_prefs().as_ref())?;
    handshake_with_hint(&mut session, host)?;
    match session.host_key() {
        Some((_, kind)) => Ok((
            host_key_algorithm(kind).to_string(),
            fingerprint_sha256(&session)
                .ok_or_else(|| anyhow!("failed to calculate SSH host fingerprint"))?,
        )),
        None => Err(anyhow!("SSH server did not provide a host key")),
    }
}

pub fn get_host_fingerprint_status_core(
    host_name: &str,
    timeout_secs: u64,
) -> Result<HostFingerprintStatus> {
    let host = resolve_host(host_name)?;
    let address = format_host_port(&host.host, host.port.unwrap_or(22));
    let (host_key_algorithm, fingerprint_sha256) = probe_host_fingerprint(&host, timeout_secs)?;
    let _guard = crate::store::lock_config_file(".known_hosts.lock")?;
    let trusted = load_known_host_fingerprints_unlocked()?;
    // The status is about the key type the server just presented, not about the
    // host in general: another key type stored beside it is not a conflict.
    let existing = trusted.get(&known_host_key(
        &known_host_identity(&host),
        &host_key_algorithm,
    ));
    let expected_host_key_algorithm = existing.map(|entry| entry.host_key_algorithm.clone());
    let expected_fingerprint_sha256 = existing.map(|entry| entry.fingerprint_sha256.clone());
    let trusted = existing.is_some_and(|entry| entry.fingerprint_sha256 == fingerprint_sha256);

    Ok(HostFingerprintStatus {
        host: host.name,
        address,
        host_key_algorithm,
        fingerprint_sha256,
        trusted,
        expected_host_key_algorithm,
        expected_fingerprint_sha256,
    })
}

pub fn trust_host_fingerprint_core(
    host_name: &str,
    expected_fingerprint_sha256: Option<&str>,
    host_key_algorithm: &str,
    fingerprint_sha256: &str,
    timeout_secs: u64,
) -> Result<()> {
    trust_host_fingerprint_impl(
        host_name,
        None,
        expected_fingerprint_sha256,
        host_key_algorithm,
        fingerprint_sha256,
        timeout_secs,
    )
    .map(|_| ())
}

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct FingerprintConflict(String);

/// Verify both the target and the exact saved record shown by the confirmation UI.
pub fn confirm_host_fingerprint_core(
    host_name: &str,
    address: &str,
    expected_fingerprint_sha256: Option<&str>,
    host_key_algorithm: &str,
    fingerprint_sha256: &str,
    timeout_secs: u64,
) -> Result<HostFingerprintStatus> {
    trust_host_fingerprint_impl(
        host_name,
        Some(address),
        expected_fingerprint_sha256,
        host_key_algorithm,
        fingerprint_sha256,
        timeout_secs,
    )
}

fn trust_host_fingerprint_impl(
    host_name: &str,
    expected_address: Option<&str>,
    expected_fingerprint_sha256: Option<&str>,
    host_key_algorithm: &str,
    fingerprint_sha256: &str,
    timeout_secs: u64,
) -> Result<HostFingerprintStatus> {
    let host = resolve_host(host_name)?;
    let address = format_host_port(&host.host, host.port.unwrap_or(22));
    if expected_address.is_some_and(|expected| expected != address) {
        return Err(FingerprintConflict("host address changed before confirmation".into()).into());
    }
    let (current_algorithm, current_fingerprint) = probe_host_fingerprint(&host, timeout_secs)?;
    if current_algorithm != host_key_algorithm || current_fingerprint != fingerprint_sha256 {
        return Err(FingerprintConflict(format!(
            "SSH host fingerprint changed while confirming {}: expected {} {}, got {} {}",
            host.name,
            host_key_algorithm,
            fingerprint_sha256,
            current_algorithm,
            current_fingerprint
        ))
        .into());
    }

    let _config_guard = if expected_address.is_some() {
        let guard = crate::store::store_write_lock()?;
        if resolve_host(host_name)?.redacted_for_transport()
            != host.clone().redacted_for_transport()
        {
            return Err(FingerprintConflict(
                "host profile changed while confirming its fingerprint".into(),
            )
            .into());
        }
        Some(guard)
    } else {
        None
    };

    ensure_config_dir()?;
    let _guard = crate::store::lock_config_file(".known_hosts.lock")?;
    let mut trusted = load_known_host_fingerprints_unlocked()?;
    let identity = known_host_identity(&host);
    let key = known_host_key(&identity, host_key_algorithm);
    let existing = trusted
        .get(&key)
        .map(|entry| entry.fingerprint_sha256.as_str());
    let compare_saved =
        expected_address.is_some() || (expected_fingerprint_sha256.is_some() && existing.is_some());
    if compare_saved && existing != expected_fingerprint_sha256 {
        return Err(FingerprintConflict(format!(
            "saved SSH host fingerprint for {} changed before confirmation",
            host.name
        ))
        .into());
    }

    let now = now_unix_secs();
    let first_seen_unix = trusted
        .get(&key)
        .map(|entry| entry.first_seen_unix)
        .unwrap_or(now);
    trusted.insert(
        key,
        TrustedHostFingerprint {
            host: host.name.clone(),
            address: address.clone(),
            host_key_algorithm: current_algorithm.clone(),
            fingerprint_sha256: current_fingerprint.clone(),
            first_seen_unix,
            last_seen_unix: now,
        },
    );
    save_known_host_fingerprints_unlocked(&trusted)?;
    Ok(HostFingerprintStatus {
        host: host.name,
        address,
        trusted: true,
        expected_host_key_algorithm: Some(current_algorithm.clone()),
        expected_fingerprint_sha256: Some(current_fingerprint.clone()),
        host_key_algorithm: current_algorithm,
        fingerprint_sha256: current_fingerprint,
    })
}

/// T2-13: Remove a known_hosts entry by host profile name or address.
///
/// Removes the trusted fingerprint entry matching the given host. The `host_name`
/// can be either a profile name or a `host:port` identity string.
/// Returns `true` if an entry was removed, `false` if no matching entry was found.
pub fn remove_known_host_core(host_name_or_identity: &str) -> Result<bool> {
    ensure_config_dir()?;
    let _guard = crate::store::lock_config_file(".known_hosts.lock")?;

    // Try to resolve as a host profile name first — if found, use its identity
    let identity = match resolve_host(host_name_or_identity) {
        Ok(host) => known_host_identity(&host),
        Err(_) => {
            // Not a profile name — treat the input as a raw identity (host:port)
            host_name_or_identity.to_string()
        }
    };

    let mut trusted = load_known_host_fingerprints_unlocked()?;
    // Forgetting a host drops every key type stored for it. Leaving the others
    // behind would make `forget` look like it worked — the next connection would
    // still be verified against a key the user asked to forget — and which type
    // is offered next time is the server's choice, not the caller's.
    let before = trusted.len();
    trusted.retain(|key, _| split_known_host_key(key).0 != identity);
    let removed = trusted.len() != before;
    if removed {
        save_known_host_fingerprints_unlocked(&trusted)?;
    }
    Ok(removed)
}

/// T2-13: List all known_hosts entries.
pub fn list_known_hosts_core() -> Result<Vec<TrustedHostFingerprint>> {
    let trusted = load_known_host_fingerprints_unlocked()?;
    Ok(trusted.into_values().collect())
}

/// G13: Result of importing trust from the system OpenSSH `known_hosts`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KnownHostImportSummary {
    pub imported: usize,
    pub skipped: usize,
    pub conflicts: usize,
}

/// G13: Import trust from the system OpenSSH `~/.ssh/known_hosts` into
/// Agent2SSH's `known_hosts.json`, so hosts already trusted by the command-line
/// `ssh` no longer trigger a TOFU prompt in Agent2SSH.
///
/// Only plaintext host entries are imported. Hashed entries (`|1|...`) cannot
/// be resolved back to a hostname and are counted as skipped. For each entry
/// the SHA256 fingerprint is recomputed from the stored public-key blob, which
/// matches the fingerprint Agent2SSH records at connect time. Conflicting
/// fingerprints for an already-trusted identity are skipped (never overwrite).
pub fn import_known_hosts_from_ssh(path: Option<&str>) -> Result<KnownHostImportSummary> {
    inspect_openssh_import(path, false)
}

pub fn inspect_openssh_import(path: Option<&str>, preview: bool) -> Result<KnownHostImportSummary> {
    let ssh_path = match path {
        Some(p) => std::path::PathBuf::from(expand_tilde(p)),
        None => dirs::home_dir()
            .ok_or_else(|| anyhow!("cannot determine home directory"))?
            .join(".ssh")
            .join("known_hosts"),
    };
    if !ssh_path.exists() {
        return Err(anyhow!("{} not found", ssh_path.display()));
    }
    let raw = std::fs::read_to_string(&ssh_path)
        .with_context(|| format!("failed to read {}", ssh_path.display()))?;

    let _guard = crate::store::lock_config_file(".known_hosts.lock")?;
    let mut trusted = load_known_host_fingerprints_unlocked()?;
    let now = now_unix_secs();

    let mut imported = 0usize;
    let mut skipped = 0usize;
    let mut conflicts = 0usize;

    for line in raw.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with(['|', '@']) {
            // Hashed identities and certificate/revocation markers cannot be
            // converted into direct trust in a public key.
            skipped += 1;
            continue;
        }
        let mut parts = line.split_whitespace();
        let (Some(host_field), Some(key_type), Some(key_b64)) =
            (parts.next(), parts.next(), parts.next())
        else {
            skipped += 1;
            continue;
        };
        let key_blob = match STANDARD.decode(key_b64) {
            Ok(blob) => blob,
            Err(_) => {
                skipped += 1;
                continue;
            }
        };
        let fingerprint = format!(
            "SHA256:{}",
            STANDARD_NO_PAD.encode(Sha256::digest(&key_blob))
        );

        // `key_type` is the file's second column, which is a *public key*
        // algorithm (`ssh-rsa`, `ecdsa-sha2-*`, `ssh-ed25519`) and never a
        // signature algorithm — `rsa-sha2-256` does not appear there — so it is
        // the same name `host_key_algorithm` produces for the store.
        //
        for name in host_field.split(',') {
            let (hostname, port) = split_host_port(name);
            if hostname.is_empty() || port == 0 || name.contains(['*', '?', '!', '|']) {
                skipped += 1;
                continue;
            }
            let identity = format!("{hostname}:{port}");
            let key = known_host_key(&identity, key_type);
            if let Some(existing) = trusted.get(&key) {
                skipped += 1;
                if existing.fingerprint_sha256 != fingerprint {
                    conflicts += 1;
                }
                continue;
            }
            let address = format_host_port(&hostname, port);
            trusted.insert(
                key,
                TrustedHostFingerprint {
                    host: hostname,
                    address,
                    host_key_algorithm: key_type.to_string(),
                    fingerprint_sha256: fingerprint.clone(),
                    first_seen_unix: now,
                    last_seen_unix: now,
                },
            );
            imported += 1;
        }
    }

    if imported > 0 && !preview {
        save_known_host_fingerprints_unlocked(&trusted)?;
    }
    Ok(KnownHostImportSummary {
        imported,
        skipped,
        conflicts,
    })
}

// The withdraw to `import_known_hosts_from_ssh`'s grant. Reached from two
// places: `tauri_commands::forget_system_known_host`, which backs the "Forget
// in OpenSSH known_hosts" action in Host Management, and the CLI's
// `known-hosts forget`. The app-managed `known_hosts.json` store stays a
// separate thing — `remove_known_host_core` covers that — and the two are
// deliberately not merged, because this one edits a file OpenSSH also writes.
/// Finding 18: Remove a host entry from the system OpenSSH `~/.ssh/known_hosts`.
///
/// Equivalent to `ssh-keygen -R <hostname>`, modulo spelling: every line whose
/// host field names this host at this port is removed, so a line written
/// `[host]:22` or `host:22` is swept too — shapes `ssh-keygen -R` leaves behind
/// because it matches spellings rather than `(host, port)` pairs. The file is
/// rewritten in-place with a backup (`.bak`).
///
/// Returns the number of entries removed.
pub fn remove_system_known_host(host_name: &str, port: u16) -> Result<usize> {
    let ssh_path = dirs::home_dir()
        .ok_or_else(|| anyhow!("cannot determine home directory"))?
        .join(".ssh")
        .join("known_hosts");
    if !ssh_path.exists() {
        return Err(anyhow!("{} not found", ssh_path.display()));
    }
    remove_known_host_lines(&ssh_path, host_name, port)
}

#[derive(Serialize)]
pub struct SystemKnownHostChange {
    host_name: String,
    port: u16,
    path: std::path::PathBuf,
    backup_path: std::path::PathBuf,
    revision: String,
    matching: usize,
    removed: usize,
}

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct KnownHostScopeConflict(&'static str);

/// Restrict the native management operation to the verified per-user file.
/// A preview supplies the exact file and content revision for confirmation.
pub fn change_system_known_host(
    host_name: &str,
    port: u16,
    expected_path: &Path,
    confirm_revision: Option<&str>,
) -> Result<SystemKnownHostChange> {
    let host_name = host_name.trim().trim_end_matches('.');
    let host_name = host_name
        .strip_prefix('[')
        .and_then(|host| host.strip_suffix(']'))
        .unwrap_or(host_name);
    if port == 0
        || host_name.is_empty()
        || host_name.contains(['*', '?', '!', '/', '\\', ',', '@', '|', '[', ']'])
        || host_name
            .chars()
            .any(|character| character.is_whitespace() || character.is_control())
        || (host_name.contains(':') && host_name.parse::<std::net::Ipv6Addr>().is_err())
    {
        anyhow::bail!("supply an exact host name or IP address and a port between 1 and 65535");
    }
    let home = dirs::home_dir().ok_or(KnownHostScopeConflict(
        "cannot determine the daemon user's home directory",
    ))?;
    let expected_home = expected_path.parent().and_then(Path::parent);
    let path = home.canonicalize()?.join(".ssh/known_hosts");
    if expected_path != home.join(".ssh/known_hosts")
        && !(expected_home.is_some_and(|home| {
            home.canonicalize()
                .is_ok_and(|home| home.join(".ssh/known_hosts") == path)
        }) && expected_path.ends_with(".ssh/known_hosts"))
    {
        return Err(KnownHostScopeConflict(
            "the displayed file differs from the daemon user's known_hosts",
        )
        .into());
    }
    let _lock = crate::store::lock_config_file(".system_known_hosts.lock")?;
    if path.canonicalize()? != path || !path.is_file() {
        return Err(KnownHostScopeConflict(
            "the daemon's known_hosts must be a regular file inside the user's .ssh directory",
        )
        .into());
    }
    let backup_path = path.with_extension("bak");
    if let Ok(metadata) = backup_path.symlink_metadata() {
        if !metadata.is_file() {
            return Err(KnownHostScopeConflict(
                "the known_hosts backup path is not a regular file",
            )
            .into());
        }
    }
    let raw = std::fs::read_to_string(&path)?;
    let mut digest = Sha256::new();
    digest.update(path.as_os_str().as_encoded_bytes());
    digest.update([0]);
    digest.update(host_name.as_bytes());
    digest.update([0]);
    digest.update(port.to_be_bytes());
    digest.update(raw.as_bytes());
    let revision = STANDARD_NO_PAD.encode(digest.finalize());
    let (kept, matching) = remove_exact_known_host_entries(&raw, host_name, port);
    let mut removed = 0;
    if let Some(confirm) = confirm_revision {
        if confirm != revision {
            return Err(KnownHostScopeConflict(
                "known_hosts changed after preview; review it again before confirming",
            )
            .into());
        }
        if matching > 0 {
            let parent = path.parent().expect("known_hosts has a parent");
            let mut backup = tempfile::NamedTempFile::new_in(parent)?;
            let mut updated = tempfile::NamedTempFile::new_in(parent)?;
            use std::io::Write;
            backup.write_all(raw.as_bytes())?;
            backup.as_file().sync_all()?;
            updated.write_all(kept.as_bytes())?;
            updated
                .as_file()
                .set_permissions(path.metadata()?.permissions())?;
            updated.as_file().sync_all()?;
            if path.canonicalize()? != path || std::fs::read_to_string(&path)? != raw {
                return Err(
                    KnownHostScopeConflict("known_hosts changed during confirmation").into(),
                );
            }
            backup.persist(&backup_path)?;
            updated.persist(&path)?;
            removed = matching;
        }
    }
    Ok(SystemKnownHostChange {
        host_name: host_name.into(),
        port,
        path,
        backup_path,
        revision,
        matching,
        removed,
    })
}

fn remove_exact_known_host_entries(raw: &str, host_name: &str, port: u16) -> (String, usize) {
    let openssh_name = if port == 22 {
        host_name.to_string()
    } else {
        format!("[{host_name}]:{port}")
    };
    let mut kept = String::with_capacity(raw.len());
    let mut matching = 0;
    for line in raw.split_inclusive('\n') {
        let trimmed = line.trim_start();
        let mut fields = trimmed.split_whitespace();
        let Some(hosts) = fields.next().filter(|hosts| !hosts.starts_with(['#', '@'])) else {
            kept.push_str(line);
            continue;
        };
        if fields.next().is_none() || fields.next().is_none() {
            kept.push_str(line);
            continue;
        }
        let aliases: Vec<_> = hosts
            .split(',')
            .filter(|entry| {
                if entry.starts_with('|') {
                    return !hashed_known_host_matches(entry, &openssh_name);
                }
                let (name, entry_port) = split_host_port(entry);
                entry_port != port || name.trim_end_matches('.') != host_name
            })
            .collect();
        if aliases.join(",") == hosts {
            kept.push_str(line);
            continue;
        }
        matching += 1;
        if !aliases.is_empty() {
            kept.push_str(&line[..line.len() - trimmed.len()]);
            kept.push_str(&aliases.join(","));
            kept.push_str(&trimmed[hosts.len()..]);
        }
    }
    (kept, matching)
}

fn hashed_known_host_matches(entry: &str, openssh_name: &str) -> bool {
    use hmac::{Hmac, KeyInit, Mac};
    let Some((salt, tag)) = entry
        .strip_prefix("|1|")
        .and_then(|entry| entry.split_once('|'))
    else {
        return false;
    };
    let (Ok(salt), Ok(tag)) = (STANDARD.decode(salt), STANDARD.decode(tag)) else {
        return false;
    };
    let Ok(mut mac) = Hmac::<sha1::Sha1>::new_from_slice(&salt) else {
        return false;
    };
    mac.update(openssh_name.as_bytes());
    mac.verify_slice(&tag).is_ok()
}

/// The rewrite half of `remove_system_known_host`, split out so the matching
/// rules can be tested against a file the test owns.
///
/// The split is not cosmetic. The resolution above goes through
/// `dirs::home_dir()`, which on Windows reads `FOLDERID_Profile` /
/// `USERPROFILE` and never looks at `HOME` — so a case that rewrote only `HOME`
/// left the function pointing at the developer's *real* `~/.ssh/known_hosts`
/// while its assertions compared a temporary fixture nothing had touched. Those
/// cases failed on Windows and passed wherever `HOME` is honoured, and the
/// failure mode was the bad one: a test that edits live data when it happens to
/// match. Taking the path as an argument takes the environment out of the
/// question and keeps the file the test owns identical to the file the product
/// edits.
fn remove_known_host_lines(path: &Path, host_name: &str, port: u16) -> Result<usize> {
    let raw = std::fs::read_to_string(path)
        .with_context(|| format!("failed to read {}", path.display()))?;

    // Compare `(host, port)` pairs, not spellings.
    //
    // A textual comparison builds one spelling per port — the bare name at 22,
    // `[name]:port` elsewhere — and therefore misses every other way the same
    // pair can be written: `[example.internal]:22`, `example.internal:22`, or a
    // bracketed IPv6 literal at 22 (which `ssh-keygen -R` also leaves behind
    // and which `an_ipv6_literal_at_port_22_is_removed` pins). `forget` means
    // "this endpoint is no longer trusted", so the pair is what it should look
    // for. Reading the field with `split_host_port` also keeps the bracketed
    // IPv6 literal distinct from a bare `:`-containing host.
    //
    // The scoping is unchanged and the port is still required to agree: a bare
    // name is port 22 and nothing else, so forgetting `host:2222` cannot take
    // the port-22 line with it
    // (`forgetting_one_port_leaves_the_other_port_alone`).
    //
    // A trailing root dot (`example.internal.` in DNS absolute form) is the
    // same endpoint as the name without it, and a file written by hand or by
    // another tool may hold either. Case is deliberately *not* folded: a
    // known_hosts host field is an address, not a name to be guessed at.
    let normalise = |host: &str| host.trim().trim_end_matches('.').to_string();
    let wanted_host = normalise(host_name);
    let matches_host_field = |field: &str| {
        field.split(',').any(|entry| {
            // A hashed entry (`|1|<salt>|<hmac>`) has no readable host field;
            // it cannot be matched without hashing and is left alone.
            if entry.trim_start().starts_with('|') {
                return false;
            }
            let (host, line_port) = split_host_port(entry);
            line_port == port && normalise(&host) == wanted_host
        })
    };

    let mut kept = String::new();
    let mut removed = 0usize;
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            kept.push_str(line);
            kept.push('\n');
            continue;
        }
        // A known_hosts line is `<host field> <key type> <key>`; the host field
        // can hold a comma-separated list of names, a hashed entry, or one
        // address in any of the bracketed/bare forms `split_host_port` knows.
        let host_field = trimmed.split_whitespace().next().unwrap_or("");
        if matches_host_field(host_field) {
            removed += 1;
        } else {
            kept.push_str(line);
            kept.push('\n');
        }
    }

    if removed > 0 {
        // Write backup.
        let bak_path = path.with_extension("bak");
        std::fs::write(&bak_path, &raw)
            .with_context(|| format!("failed to write backup {}", bak_path.display()))?;
        std::fs::write(path, &kept)
            .with_context(|| format!("failed to rewrite {}", path.display()))?;
    }

    Ok(removed)
}

/// Split an OpenSSH host field into `(hostname, port)`. Handles the
/// `[ipv6]:port` form; a bare hostname defaults to port 22.
fn split_host_port(host_field: &str) -> (String, u16) {
    if let Some(rest) = host_field.strip_prefix('[') {
        if let Some(close) = rest.find(']') {
            let host = &rest[..close];
            // Everything after the bracket is reported as it found it, so a
            // caller comparing ports sees a shape it cannot read as "not this
            // port" rather than as a port-22 line.
            return (host.to_string(), trailing_port(&rest[close + 1..]));
        }
    }
    // Only write the bracket form for a *non-standard* port, so OpenSSH never
    // produces a `:` in the host field; anything there is a written-out port.
    if let Some((host, port_str)) = host_field.rsplit_once(':') {
        let reads_as_port = !port_str.is_empty() && port_str.bytes().all(|b| b.is_ascii_digit());
        if reads_as_port && !host.contains(':') {
            return (host.to_string(), trailing_port(&format!(":{port_str}")));
        }
    }
    (host_field.to_string(), 22)
}

/// The port `after` names — `":2222"` — or, when it names none, 0: there is no
/// standard port that could satisfy a caller asking for one it cannot read.
fn trailing_port(after: &str) -> u16 {
    after
        .strip_prefix(':')
        .and_then(|port| port.parse::<u16>().ok())
        .unwrap_or(0)
}

#[cfg(test)]
mod remove_system_known_host_matching {
    use super::{remove_known_host_lines, split_host_port};
    use std::path::PathBuf;

    /// One `known_hosts` line, far enough from a real key to be unreadable as
    /// one — the function compares host fields and never parses the key.
    fn line(host_field: &str) -> String {
        format!("{host_field} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample\n")
    }

    /// A `known_hosts` file the case owns outright.
    ///
    /// These cases used to point `HOME` at a temporary directory and call
    /// `remove_system_known_host`, exercising the real resolution. That only
    /// works where `dirs::home_dir()` reads `HOME`: on Windows it reads
    /// `USERPROFILE`, so the product edited the developer's actual
    /// `~/.ssh/known_hosts` while the assertions compared a fixture nothing had
    /// touched — three cases failed there, and the failure was the dangerous
    /// direction. Passing the path in tests the same rewrite with no environment
    /// to get wrong, and no `serial` is needed because nothing process-wide is
    /// changed.
    struct KnownHostsFile {
        path: PathBuf,
    }

    impl KnownHostsFile {
        fn with_body(body: &str) -> Self {
            let dir = std::env::temp_dir()
                .join(format!("agent2ssh-known-hosts-{}", uuid::Uuid::new_v4()));
            std::fs::create_dir_all(&dir).unwrap();
            let path = dir.join("known_hosts");
            std::fs::write(&path, body).unwrap();
            Self { path }
        }

        fn forget(&self, host: &str, port: u16) -> usize {
            remove_known_host_lines(&self.path, host, port).unwrap()
        }

        fn contents(&self) -> String {
            std::fs::read_to_string(&self.path).unwrap()
        }
    }

    impl Drop for KnownHostsFile {
        fn drop(&mut self) {
            if let Some(dir) = self.path.parent() {
                let _ = std::fs::remove_dir_all(dir);
            }
        }
    }

    /// `[::1]:22` is a spelling no OpenSSH writes — it brackets only a
    /// non-standard port (`man 8 sshd`) — but a hand-edited or foreign file has
    /// it, and `ssh-keygen -R ::1` leaves it behind too. That is exactly the
    /// case this file's `forget` is for, so the human says "forget ::1" and the
    /// entry goes: the comparison is a `(host, port)` pair, not a spelling.
    ///
    /// The premise this used to be pinned as a *failure* against — that
    /// `ssh-keygen -R` would sweep the bracketed form — was measured and is
    /// false. `forget` removes more spellings than the reference, and says so in
    /// the function's doc comment.
    #[test]
    fn an_ipv6_literal_at_port_22_is_removed() {
        let body = line("[::1]:22") + &line("[::1]:2222") + &line("other.example");
        let hosts = KnownHostsFile::with_body(&body);
        let removed = hosts.forget("::1", 22);
        // Assert on the line, not on a substring: `[::1]:2222` contains
        // `[::1]:22` and would make a `contains` check pass for the wrong
        // reason.
        let left = hosts.contents();
        assert!(
            !left.lines().any(|l| l.starts_with("[::1]:22 ")),
            "the [::1]:22 line survived: {left}"
        );
        assert!(
            left.contains("[::1]:2222"),
            "the other port must survive, left: {left}"
        );
        assert_eq!(removed, 1, "one line matched, not zero");
    }

    /// The other spelling of the same endpoint: a bracketed name at 22, and the
    /// bare name with the port written out. Both have to go — and the 2222 line
    /// beside them has to stay, which is what keeps this from becoming "match
    /// any line mentioning the host".
    #[test]
    fn other_spellings_of_the_same_endpoint_are_removed() {
        let body = line("[example.internal]:22")
            + &line("example.internal:22")
            + &line("mixed.example,example.internal")
            + &line("[example.internal]:2222");
        let hosts = KnownHostsFile::with_body(&body);
        let removed = hosts.forget("example.internal", 22);
        assert_eq!(
            hosts.contents(),
            line("[example.internal]:2222"),
            "only the [example.internal]:2222 line may survive"
        );
        assert_eq!(removed, 3, "three lines name this endpoint");
    }

    /// The other direction of the same asymmetry, and a latent data-loss one: a
    /// *bare* host name is port 22 and nothing else, so forgetting
    /// `example.internal:2222` must not take the port-22 line with it. Removing
    /// it would be the harmless-sounding reading of "match any form of this
    /// host", and it is wrong: the two lines are two different endpoints.
    ///
    /// This is also the constraint that rules out the obvious fix for the case
    /// above: matching "the bare name *and* `[name]:port`" at **every** port
    /// makes this line a casualty, so that version cannot satisfy both cases.
    /// Two shapes can: adding `[name]:22` only under the `port == 22` branch, or
    /// comparing `split_host_port(host_field)` against `(host_name, port)` — the
    /// parse `the_address_forms_this_file_must_handle` already pins.
    #[test]
    fn forgetting_one_port_leaves_the_other_port_alone() {
        let body = line("example.internal") + &line("[example.internal]:2222");
        let hosts = KnownHostsFile::with_body(&body);
        let removed = hosts.forget("example.internal", 2222);
        assert_eq!(
            hosts.contents(),
            line("example.internal"),
            "forgetting :2222 must leave the :22 line byte-identical"
        );
        assert_eq!(removed, 1);
    }

    /// A hashed entry stores `|1|<salt>|<hmac>`, so there is no host field to
    /// compare and no plaintext to compare it against. It cannot be matched
    /// without hashing, so the honest contract is a *reportable* miss: the caller
    /// has to be able to tell "nothing matched" from "the entry exists but this
    /// cannot see it". Today both are `Ok(0)` and the CLI prints the idempotent
    /// miss line, which is true and useless.
    #[test]
    fn a_hashed_entry_is_reported_as_unmatched_rather_than_removed() {
        let hashed = "|1|F1e1Ke1yqYqYqYqYqYqYqY=|AbCdEfGhIjKlMnOpQrStUvWxYz0123456789=\n";
        let hosts = KnownHostsFile::with_body(hashed);
        let removed = hosts.forget("example.internal", 22);
        assert_eq!(hosts.contents(), hashed, "a hashed line must be left alone");
        assert_eq!(removed, 0);
    }

    /// `split_host_port` is the function that already knows the four address
    /// forms; whatever `remove_system_known_host` compares has to agree with it.
    /// Pinned separately so a change to one without the other fails here rather
    /// than only in an end-to-end case.
    #[test]
    fn the_address_forms_this_file_must_handle() {
        assert_eq!(
            split_host_port("example.internal"),
            ("example.internal".into(), 22)
        );
        assert_eq!(
            split_host_port("[example.internal]:2222"),
            ("example.internal".into(), 2222)
        );
        assert_eq!(split_host_port("[::1]:22"), ("::1".into(), 22));
        assert_eq!(split_host_port("127.0.0.1"), ("127.0.0.1".into(), 22));
        // A port written without brackets. OpenSSH brackets a non-standard
        // port, so this shape comes from a hand-edited or foreign file — the
        // same audience as the bracketed form at 22.
        assert_eq!(
            split_host_port("example.internal:2222"),
            ("example.internal".into(), 2222)
        );
        assert_eq!(
            split_host_port("example.internal:22"),
            ("example.internal".into(), 22)
        );
        // A non-standard port written without brackets in the host field is
        // *not* a port to imply, and a port that reads as none is not 22
        // either: the caller has to be able to tell the two apart.
        assert_eq!(
            split_host_port("no-port.example"),
            ("no-port.example".into(), 22)
        );
        assert_eq!(split_host_port("[::1]"), ("::1".into(), 0));
    }
}

fn default_username() -> String {
    std::env::var("USER").unwrap_or_else(|_| "root".to_string())
}

pub fn resolved_username(host: &HostProfile) -> String {
    host.user
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(ToOwned::to_owned)
        .unwrap_or_else(default_username)
}

fn format_host_port(host: &str, port: u16) -> String {
    let host = host.trim();
    if host.starts_with('[') || !host.contains(':') {
        format!("{host}:{port}")
    } else {
        format!("[{host}]:{port}")
    }
}

pub(crate) fn connect_tcp_address(host: &str, port: u16, timeout_secs: u64) -> Result<TcpStream> {
    let address = format_host_port(host, port);
    let socket_addrs =
        crate::connection_diagnostics::measure_address("dns", Some(&address), || {
            let addresses = address
                .to_socket_addrs()
                .with_context(|| format!("failed to resolve {address}"))?
                .collect::<Vec<_>>();
            if addresses.is_empty() {
                return Err(anyhow!("failed to resolve {address}"));
            }
            Ok(addresses)
        })?;
    crate::connection_diagnostics::measure_address("tcp", Some(&address), || {
        // Try every resolved address within one total budget, capped at 30 s so a
        // caller asking for a longer SSH timeout does not spend all of it on a
        // single unreachable address. This handles the common case where an
        // unreachable AAAA record precedes a usable A record.
        let budget = Duration::from_secs(timeout_secs.min(30)).max(Duration::from_millis(1));
        let started = std::time::Instant::now();
        let mut failures = Vec::new();
        let mut skipped = 0usize;
        for socket_addr in socket_addrs {
            let elapsed = started.elapsed();
            if elapsed >= budget {
                skipped += 1;
                continue;
            }
            let remaining = budget - elapsed;
            match TcpStream::connect_timeout(&socket_addr, remaining) {
                Ok(tcp) => {
                    let io_timeout =
                        Duration::from_secs(timeout_secs).max(Duration::from_millis(1));
                    tcp.set_read_timeout(Some(io_timeout))?;
                    tcp.set_write_timeout(Some(io_timeout))?;
                    return Ok(tcp);
                }
                Err(error) => failures.push(format!("{socket_addr}: {error}")),
            }
        }

        // Report every attempt. A host that resolves to both an A and an AAAA
        // record usually fails for a different reason on each, and keeping only the
        // last one hides the address whose error explains the outage.
        let mut detail = if failures.is_empty() {
            "connection timed out".to_string()
        } else {
            failures.join("; ")
        };
        if skipped > 0 {
            detail.push_str(&format!(
                "; {skipped} further address(es) not attempted after the {budget:?} connect budget"
            ));
        }
        Err(anyhow!("failed to connect to {address}: {detail}"))
    })
}

fn connect_direct_tcp(host: &HostProfile, timeout_secs: u64) -> Result<TcpStream> {
    connect_tcp_address(&host.host, host.port.unwrap_or(22), timeout_secs)
}

fn resolve_jump_host(
    name: &str,
    snapshot: Option<&crate::types::AppConfig>,
) -> Result<HostProfile> {
    let loaded;
    let config = match snapshot {
        Some(config) => config,
        None => {
            loaded = load_config()?;
            &loaded
        }
    };
    config
        .hosts
        .iter()
        .find(|host| host.name == name)
        .cloned()
        .ok_or_else(|| anyhow!("unknown jump host profile: {name}"))
}

fn resolve_proxy(id: &str, snapshot: Option<&crate::types::AppConfig>) -> Result<ProxyProfile> {
    let loaded;
    let config = match snapshot {
        Some(config) => config,
        None => {
            loaded = load_config()?;
            &loaded
        }
    };
    config
        .proxies
        .iter()
        .find(|proxy| proxy.id == id)
        .cloned()
        .ok_or_else(|| anyhow!("unknown proxy profile: {id}"))
}

fn proxy_for_host(
    host: &HostProfile,
    snapshot: Option<&crate::types::AppConfig>,
) -> Result<Option<ProxyProfile>> {
    host.proxy_id
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(|id| resolve_proxy(id, snapshot))
        .transpose()
}

fn connect_via_jump_to(
    host: &HostProfile,
    target_host: &str,
    target_port: u16,
    timeout_secs: u64,
    depth: usize,
    snapshot: Option<&crate::types::AppConfig>,
) -> Result<TcpStream> {
    let jump_name = host
        .jump_host
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| anyhow!("missing jump host profile for '{}'", host.name))?;
    let jump = resolve_jump_host(jump_name, snapshot)?;
    let (jump_session, _) =
        connect_embedded_ssh_inner(&jump, timeout_secs, depth + 1, snapshot, None)
            .with_context(|| format!("failed to connect jump host '{jump_name}'"))?;
    jump_session.set_blocking(true);
    let channel = crate::connection_diagnostics::measure("jump_channel", || {
        jump_session
            .channel_direct_tcpip(target_host, target_port, None)
            .with_context(|| {
                format!(
                    "failed to open direct-tcpip channel via '{jump_name}' to {}:{}",
                    target_host, target_port
                )
            })
    })?;
    // TCP self-connect idiom: bind a loopback listener, connect to it, accept
    // the other side. This looks wasteful (three syscalls + a real handshake)
    // but is the simplest way to get two connected TcpStreams — which we need
    // because libssh2's `Session::set_tcp_stream` requires a `TcpStream`
    // specifically, not a generic FD. `UnixStream::pair()` would be cheaper
    // but can't be passed to libssh2 without unsafe FD wrapping that would
    // break the type abstraction.
    //
    // The original concern about a "race between bind and connect" is real in
    // theory but vanishingly rare in practice: the bound port is not published
    // anywhere, so another process would have to be scanning the ephemeral
    // range to steal it. The failure mode is a clean connect error, not
    // silently wrong behavior.
    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    let local_addr = listener.local_addr()?;
    let client = TcpStream::connect(local_addr)?;
    let (server, _) = listener.accept()?;
    jump_session.set_blocking(false);
    // Reserve a bridge-thread slot before spawning. The guard moves into the
    // thread and decrements on drop (when the bridge loop exits), so the count
    // stays accurate even if the bridge errors out.
    let guard = JumpThreadGuard::reserve()?;
    thread::spawn(move || {
        let _jump_session = jump_session;
        let _guard = guard; // drops when the thread exits
        if let Err(error) = bridge_tcp_and_channel(server, channel, None, None) {
            let _ = crate::diagnostics::append_diagnostic_log(
                "warn",
                "embedded_ssh",
                "jump host proxy channel closed with error",
                Some(serde_json::json!({ "error": error.to_string() })),
            );
        }
    });
    Ok(client)
}

fn connect_via_jump(
    host: &HostProfile,
    timeout_secs: u64,
    depth: usize,
    snapshot: Option<&crate::types::AppConfig>,
) -> Result<TcpStream> {
    connect_via_jump_to(
        host,
        &host.host,
        host.port.unwrap_or(22),
        timeout_secs,
        depth,
        snapshot,
    )
}

fn connect_proxy_endpoint(
    host: &HostProfile,
    proxy: &ProxyProfile,
    timeout_secs: u64,
    depth: usize,
    snapshot: Option<&crate::types::AppConfig>,
) -> Result<TcpStream> {
    let mut stream = if host
        .jump_host
        .as_deref()
        .map(str::trim)
        .is_some_and(|value| !value.is_empty())
    {
        connect_via_jump_to(host, &proxy.host, proxy.port, timeout_secs, depth, snapshot)?
    } else {
        connect_tcp_address(&proxy.host, proxy.port, timeout_secs)?
    };
    match proxy.protocol {
        ProxyProtocol::Http => connect_http_proxy(&mut stream, proxy, host)?,
        ProxyProtocol::Socks5 => connect_socks5_proxy(&mut stream, proxy, host)?,
    }
    Ok(stream)
}

fn connect_transport(
    host: &HostProfile,
    timeout_secs: u64,
    depth: usize,
    snapshot: Option<&crate::types::AppConfig>,
) -> Result<TcpStream> {
    if let Some(proxy) = proxy_for_host(host, snapshot)? {
        return connect_proxy_endpoint(host, &proxy, timeout_secs, depth, snapshot).with_context(
            || {
                format!(
                    "failed to connect '{}' through {} proxy '{}'",
                    host.name, proxy.protocol, proxy.name
                )
            },
        );
    }
    if host
        .jump_host
        .as_deref()
        .map(str::trim)
        .is_some_and(|value| !value.is_empty())
    {
        connect_via_jump(host, timeout_secs, depth, snapshot)
    } else {
        connect_direct_tcp(host, timeout_secs)
    }
}

fn connect_http_proxy(
    stream: &mut TcpStream,
    proxy: &ProxyProfile,
    host: &HostProfile,
) -> Result<()> {
    let target = format_host_port(&host.host, host.port.unwrap_or(22));
    let mut request =
        format!("CONNECT {target} HTTP/1.1\r\nHost: {target}\r\nProxy-Connection: Keep-Alive\r\n");
    if let Some(username) = proxy
        .username
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        let password = proxy.password.as_deref().unwrap_or("");
        let credentials = STANDARD.encode(format!("{username}:{password}"));
        request.push_str(&format!("Proxy-Authorization: Basic {credentials}\r\n"));
    }
    request.push_str("\r\n");
    stream.write_all(request.as_bytes())?;
    stream.flush()?;

    let response = read_http_proxy_response(stream)?;
    let status_line = response
        .lines()
        .next()
        .ok_or_else(|| anyhow!("empty HTTP proxy response"))?;
    let mut parts = status_line.split_whitespace();
    let _version = parts.next();
    let code = parts
        .next()
        .ok_or_else(|| anyhow!("malformed HTTP proxy response: {status_line}"))?;
    if code != "200" {
        return Err(anyhow!("HTTP proxy CONNECT failed: {status_line}"));
    }
    Ok(())
}

fn read_http_proxy_response(stream: &mut TcpStream) -> Result<String> {
    let mut response = Vec::new();
    let mut buf = [0u8; 1];
    while response.len() < 16 * 1024 {
        stream.read_exact(&mut buf)?;
        response.push(buf[0]);
        if response.ends_with(b"\r\n\r\n") {
            return String::from_utf8(response).context("HTTP proxy response is not UTF-8");
        }
    }
    Err(anyhow!("HTTP proxy response header exceeded 16 KiB"))
}

fn connect_socks5_proxy(
    stream: &mut TcpStream,
    proxy: &ProxyProfile,
    host: &HostProfile,
) -> Result<()> {
    let has_auth = proxy
        .username
        .as_deref()
        .map(str::trim)
        .is_some_and(|value| !value.is_empty());
    if has_auth {
        stream.write_all(&[0x05, 0x02, 0x00, 0x02])?;
    } else {
        stream.write_all(&[0x05, 0x01, 0x00])?;
    }
    let mut method = [0u8; 2];
    stream.read_exact(&mut method)?;
    if method[0] != 0x05 {
        return Err(anyhow!("SOCKS5 proxy returned unsupported version"));
    }
    match method[1] {
        0x00 => {}
        0x02 => authenticate_socks5_proxy(stream, proxy)?,
        0xff => return Err(anyhow!("SOCKS5 proxy rejected authentication methods")),
        value => {
            return Err(anyhow!(
                "SOCKS5 proxy selected unsupported method {value:#x}"
            ))
        }
    }

    let target_host = host.host.as_bytes();
    if target_host.len() > u8::MAX as usize {
        return Err(anyhow!("SOCKS5 target host is too long"));
    }
    let target_port = host.port.unwrap_or(22).to_be_bytes();
    let mut request = Vec::with_capacity(7 + target_host.len());
    request.extend_from_slice(&[0x05, 0x01, 0x00, 0x03, target_host.len() as u8]);
    request.extend_from_slice(target_host);
    request.extend_from_slice(&target_port);
    stream.write_all(&request)?;

    let mut header = [0u8; 4];
    stream.read_exact(&mut header)?;
    if header[0] != 0x05 {
        return Err(anyhow!("SOCKS5 connect response has unsupported version"));
    }
    if header[1] != 0x00 {
        return Err(anyhow!(
            "SOCKS5 proxy connect failed with status {:#x}",
            header[1]
        ));
    }
    match header[3] {
        0x01 => read_and_discard(stream, 4)?,
        0x03 => {
            let mut len = [0u8; 1];
            stream.read_exact(&mut len)?;
            read_and_discard(stream, len[0] as usize)?;
        }
        0x04 => read_and_discard(stream, 16)?,
        value => {
            return Err(anyhow!(
                "SOCKS5 response has unsupported address type {value:#x}"
            ))
        }
    }
    read_and_discard(stream, 2)?;
    Ok(())
}

fn authenticate_socks5_proxy(stream: &mut TcpStream, proxy: &ProxyProfile) -> Result<()> {
    let username = proxy
        .username
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| anyhow!("SOCKS5 proxy requested username/password authentication"))?;
    let password = proxy.password.as_deref().unwrap_or("");
    if username.len() > u8::MAX as usize || password.len() > u8::MAX as usize {
        return Err(anyhow!("SOCKS5 proxy credentials are too long"));
    }
    let mut request = Vec::with_capacity(3 + username.len() + password.len());
    request.push(0x01);
    request.push(username.len() as u8);
    request.extend_from_slice(username.as_bytes());
    request.push(password.len() as u8);
    request.extend_from_slice(password.as_bytes());
    stream.write_all(&request)?;

    let mut response = [0u8; 2];
    stream.read_exact(&mut response)?;
    if response != [0x01, 0x00] {
        return Err(anyhow!("SOCKS5 proxy authentication failed"));
    }
    Ok(())
}

fn read_and_discard(stream: &mut TcpStream, len: usize) -> Result<()> {
    let mut buf = vec![0u8; len];
    stream.read_exact(&mut buf)?;
    Ok(())
}

/// Observes the bytes crossing a TCP↔channel bridge.
///
/// The bridge stays ignorant of who cares about throughput: the port forwarder
/// uses this to keep its live per-rule counters, and the jump-host bridge
/// ignores the frames entirely.
pub(crate) trait BridgeCounters {
    /// Bytes read from the local TCP peer and written to the SSH target.
    fn client_to_target(&self, bytes: usize);
    /// Bytes read from the SSH target and written to the local TCP peer.
    fn target_to_client(&self, bytes: usize);
}

/// True when a caller has asked a bridge to stop.
fn bridge_stopped(stop: Option<&AtomicBool>) -> bool {
    stop.is_some_and(|flag| flag.load(Ordering::SeqCst))
}

/// Ferry bytes between a TCP socket and an SSH channel in both directions.
///
/// One implementation serves both tunnel paths — the jump-host `direct-tcpip`
/// bridge and the local/remote port forwarders — so a fix to the read or EOF
/// handling below applies to every tunnel rather than to one of two copies.
///
/// `stop` lets a caller cancel a long-lived tunnel: it is tested before each
/// half-cycle and inside each write, and a write that failed only because the
/// flag was raised is a clean stop rather than an error.
pub(crate) fn bridge_tcp_and_channel(
    mut stream: TcpStream,
    mut channel: crate::transport::Channel,
    stop: Option<&AtomicBool>,
    counters: Option<&dyn BridgeCounters>,
) -> Result<()> {
    stream.set_nonblocking(true)?;
    let mut tcp_closed = false;
    let mut channel_closed = false;
    let mut tcp_buf = [0u8; 8192];
    let mut channel_buf = [0u8; 8192];

    while !tcp_closed || !channel_closed {
        if bridge_stopped(stop) {
            break;
        }
        match stream.read(&mut tcp_buf) {
            Ok(0) => {
                tcp_closed = true;
                let _ = channel.send_eof();
            }
            Ok(n) => {
                if let Some(counters) = counters {
                    counters.client_to_target(n);
                }
                if let Err(error) = write_all_channel(&mut channel, &tcp_buf[..n], stop) {
                    if !bridge_stopped(stop) {
                        return Err(error);
                    }
                    break;
                }
            }
            Err(error) if error.kind() == ErrorKind::WouldBlock => {}
            Err(error) => return Err(error.into()),
        }

        match channel.read(&mut channel_buf) {
            Ok(0) => {
                // `Ok(0)` also means "nothing buffered right now" on a
                // non-blocking libssh2 channel, so EOF has to come from `eof()`.
                if channel.eof() {
                    channel_closed = true;
                    let _ = stream.shutdown(Shutdown::Write);
                }
            }
            Ok(n) => {
                if let Some(counters) = counters {
                    counters.target_to_client(n);
                }
                if let Err(error) = write_all_tcp(&mut stream, &channel_buf[..n], stop) {
                    if !bridge_stopped(stop) {
                        return Err(error);
                    }
                    break;
                }
            }
            Err(error) if error.kind() == ErrorKind::WouldBlock => {}
            Err(error) => return Err(error.into()),
        }

        if tcp_closed && channel_closed {
            break;
        }
        thread::sleep(Duration::from_millis(5));
    }

    let _ = channel.close();
    let _ = channel.wait_close();
    Ok(())
}

fn write_all_tcp(stream: &mut TcpStream, mut data: &[u8], stop: Option<&AtomicBool>) -> Result<()> {
    while !data.is_empty() {
        if bridge_stopped(stop) {
            return Err(anyhow!("forward stopped"));
        }
        match stream.write(data) {
            Ok(0) => return Err(anyhow!("tcp stream closed while writing")),
            Ok(n) => data = &data[n..],
            Err(error) if error.kind() == ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(5));
            }
            Err(error) => return Err(error.into()),
        }
    }
    Ok(())
}

fn write_all_channel(
    channel: &mut crate::transport::Channel,
    mut data: &[u8],
    stop: Option<&AtomicBool>,
) -> Result<()> {
    while !data.is_empty() {
        if bridge_stopped(stop) {
            return Err(anyhow!("forward stopped"));
        }
        match channel.write(data) {
            Ok(0) => return Err(anyhow!("ssh channel closed while writing")),
            Ok(n) => data = &data[n..],
            Err(error) if error.kind() == ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(5));
            }
            Err(error) => return Err(error.into()),
        }
    }
    let _ = channel.flush();
    Ok(())
}

// ── Command capture ────────────────────────────────────────────────────────
//
// Shared by `core::exec_ssh_embedded` and `health::run_health_command`. Both
// need exactly this: send a command, drain both streams, bound what is kept,
// and report the exit status. The exec path is the one that was fixed after the
// deadlock below was measured; the health path had the same latent bug, so it
// calls in here instead of keeping a second, broken copy.

/// Daemon jobs can observe the shared capture loop without introducing another
/// SSH execution implementation. `begin_dispatch` checks cancellation atomically.
pub trait ExecObserver: Send + Sync {
    fn begin_dispatch(&self) -> bool;
    fn stop_requested(&self) -> bool;
    fn cancellation_token(&self) -> Option<crate::ws_drain::ShutdownToken> {
        None
    }
    fn output(&self, stderr: bool, bytes: &[u8]);
}

#[derive(Debug)]
pub(crate) struct ExecTransportFailure {
    pub(crate) reason: String,
    pub(crate) dispatched: bool,
    pub(crate) cancelled: bool,
    pub(crate) shutdown: bool,
    pub(crate) output_complete: bool,
    pub(crate) exit_code: Option<i32>,
    pub(crate) exit_signal: Option<String>,
    pub(crate) partial: crate::exec_capture::PartialCapture,
}
impl std::fmt::Display for ExecTransportFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.reason)
    }
}
impl std::error::Error for ExecTransportFailure {}

#[allow(clippy::too_many_arguments)]
fn exec_transport_failure(
    reason: impl ToString,
    dispatched: bool,
    cancelled: bool,
    shutdown: bool,
    output_complete: bool,
    channel: Option<&crate::transport::Channel>,
    stdout: BoundedCapture,
    stderr: BoundedCapture,
) -> anyhow::Error {
    ExecTransportFailure {
        reason: reason.to_string(),
        dispatched,
        cancelled,
        shutdown,
        output_complete,
        exit_code: channel.and_then(|channel| channel.exit_status().ok()),
        exit_signal: channel.and_then(|channel| channel.exit_signal()),
        partial: crate::exec_capture::PartialCapture::from_captures(stdout, stderr),
    }
    .into()
}

/// Marks a command that outlived its own deadline, so a caller can report a
/// timeout rather than a generic I/O failure.
#[derive(Debug)]
pub(crate) struct ExecTimeout {
    pub(crate) timeout_secs: u64,
    /// What the command printed before the deadline. `None` only between the
    /// drain loop raising the timeout and `run_command_capture` attaching the
    /// accumulators it owns.
    pub(crate) partial: Option<crate::exec_capture::PartialCapture>,
}

impl std::fmt::Display for ExecTimeout {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "SSH command timed out after {}s", self.timeout_secs)
    }
}

impl std::error::Error for ExecTimeout {}

#[derive(Debug, Clone, Copy)]
pub(crate) struct ExecShutdown {
    dispatched: bool,
}

impl ExecShutdown {
    const BEFORE_DISPATCH: Self = Self { dispatched: false };
    const OUTCOME_UNKNOWN: Self = Self { dispatched: true };

    pub(crate) fn outcome_unknown(self) -> bool {
        self.dispatched
    }
}

impl std::fmt::Display for ExecShutdown {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.dispatched {
            write!(
                f,
                "SSH request interrupted during daemon shutdown; remote command outcome unknown"
            )
        } else {
            write!(
                f,
                "SSH request cancelled before the remote command was sent"
            )
        }
    }
}
impl std::error::Error for ExecShutdown {}

fn map_shutdown_error<E: Into<anyhow::Error>>(
    error: E,
    shutdown: Option<&crate::ws_drain::ShutdownToken>,
    session: Option<&Session>,
    dispatched: bool,
) -> anyhow::Error {
    if shutdown.is_some_and(|token| token.is_cancelled_now()) {
        if let Some(session) = session {
            session.abort();
        }
        ExecShutdown { dispatched }.into()
    } else {
        error.into()
    }
}

/// Idle passes tolerated after the channel reports EOF before the drain ends.
/// Covers a trailing extended-data (stderr) packet still in flight.
const DRAIN_IDLE_PASSES_AFTER_EOF: u8 = 2;

/// Sleep between non-productive drain passes.
const DRAIN_IDLE_SLEEP: Duration = Duration::from_millis(5);

/// Bound on closing a channel that is being abandoned on a borrowed connection
/// (a timeout, a cancellation, an error after the command was sent).
const LEASE_RELEASE_TIMEOUT_MS: u32 = 5_000;

/// One exec channel, and whether the connection under it is ours to tear down.
///
/// A connection this exec opened is simply aborted on any failure, as it always
/// was. A borrowed one (see [`crate::connection::open_operation`]) is shared, so
/// a failure must free only this channel: an SSH server caps the channels per
/// connection (`MaxSessions`, 10 by default), and a channel left open on a
/// retained connection is a slot gone for good. `Drop` does that, which is what
/// lets every early `?` below stay a plain `?`.
pub(crate) struct ExecChannel {
    session: Session,
    channel: crate::transport::Channel,
    /// True when this exec opened the connection and may abort it.
    owned: bool,
    /// Set once the channel has closed on its own, so `Drop` has nothing to do.
    finished: bool,
}

impl ExecChannel {
    /// Stop the command's connection on a failure. Only an owned connection is
    /// aborted; a borrowed one is left running for its other users and this
    /// channel is closed by `Drop`.
    fn abandon(&self) {
        if self.owned {
            self.session.abort();
        }
    }
}

impl Drop for ExecChannel {
    fn drop(&mut self) {
        if self.owned || self.finished {
            return;
        }
        // Best effort. If the peer is wedged the leased close times out
        // without aborting another borrower's connection.
        self.session.set_timeout(LEASE_RELEASE_TIMEOUT_MS);
        let _ = self.channel.close();
    }
}

/// Set up the transport before starting the command clock. A stopped job
/// releases its own wait on a shared handshake without cancelling its peers.
pub(crate) async fn open_exec_channel(
    host: &HostProfile,
    timeout_secs: u64,
    shutdown: Option<&crate::ws_drain::ShutdownToken>,
    observer: Option<&dyn ExecObserver>,
    snapshot: Option<std::sync::Arc<crate::types::AppConfig>>,
) -> Result<ExecChannel> {
    if shutdown.is_some_and(|token| token.is_cancelled_now()) {
        return Err(ExecShutdown::BEFORE_DISPATCH.into());
    }
    if observer.is_some_and(|observer| observer.stop_requested()) {
        return Err(anyhow!("cancelled before dispatch"));
    }
    if Instant::now()
        .checked_add(Duration::from_secs(timeout_secs))
        .is_none()
    {
        return Err(anyhow!("timeout_secs is out of range"));
    }
    let open =
        crate::connection::open_operation(host, timeout_secs, snapshot, Session::channel_session);
    let result = if let Some(token) = observer.and_then(ExecObserver::cancellation_token) {
        tokio::select! {
            biased;
            _ = token.cancelled() => return Err(anyhow!("cancelled before dispatch")),
            result = open => result,
        }
    } else {
        open.await
    };
    let (session, channel) =
        result.map_err(|error| map_shutdown_error(error, shutdown, None, false))?;
    Ok(ExecChannel {
        owned: session.loan.is_none(),
        session,
        channel,
        finished: false,
    })
}

/// Run `command` over SSH and capture both output streams.
///
/// `timeout_secs` bounds the command itself, starting once it has been sent —
/// not when the connection was opened — and `max_bytes` bounds each stream
/// independently.
pub(crate) fn run_command_capture(
    host: &HostProfile,
    command: &str,
    stdin: Option<&[u8]>,
    timeout_secs: u64,
    max_bytes: usize,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
    config: Option<&crate::types::AppConfig>,
) -> Result<CapturedExec> {
    // Health probes deliberately establish their own connection.
    let opened = (|| {
        if Instant::now()
            .checked_add(Duration::from_secs(timeout_secs))
            .is_none()
        {
            return Err(anyhow!("timeout_secs is out of range"));
        }
        if shutdown
            .as_ref()
            .is_some_and(|token| token.is_cancelled_now())
        {
            return Err(ExecShutdown::BEFORE_DISPATCH.into());
        }
        let session = match config {
            Some(config) => connect_embedded_ssh_with_config(host, timeout_secs, config),
            None => connect_embedded_ssh(host, timeout_secs),
        }
        .map_err(|error| map_shutdown_error(error, shutdown.as_ref(), None, false))?;
        let channel = session
            .channel_session()
            .map_err(|error| map_shutdown_error(error, shutdown.as_ref(), Some(&session), false))?;
        Ok(ExecChannel {
            session,
            channel,
            owned: true,
            finished: false,
        })
    })();
    run_command_capture_observed(
        host,
        command,
        stdin,
        timeout_secs,
        max_bytes,
        shutdown,
        opened,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn run_command_capture_observed(
    host: &HostProfile,
    command: &str,
    stdin: Option<&[u8]>,
    timeout_secs: u64,
    max_bytes: usize,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
    opened: Result<ExecChannel>,
    observer: Option<&dyn ExecObserver>,
) -> Result<CapturedExec> {
    let mut stdout = BoundedCapture::new(max_bytes);
    let mut stderr = BoundedCapture::new(max_bytes);
    let stopping = || observer.is_some_and(|observer| observer.stop_requested());
    let shutting_down = || {
        shutdown
            .as_ref()
            .is_some_and(|token| token.is_cancelled_now())
    };
    if shutting_down() {
        return Err(ExecShutdown::BEFORE_DISPATCH.into());
    }
    if stopping() {
        return Err(exec_transport_failure(
            "cancelled before dispatch",
            false,
            true,
            false,
            true,
            None,
            stdout,
            stderr,
        ));
    }
    // Reject an unrepresentable deadline before authentication or dispatch.
    let timeout = Duration::from_secs(timeout_secs);
    if Instant::now().checked_add(timeout).is_none() {
        return Err(exec_transport_failure(
            "timeout_secs is out of range",
            false,
            false,
            false,
            true,
            None,
            stdout,
            stderr,
        ));
    }
    let mut exec = match opened.and_then(|exec| {
        crate::connection::check_route(&exec.session, host)?;
        Ok(exec)
    }) {
        Ok(exec) => exec,
        Err(error) if error.is::<ExecShutdown>() => return Err(error),
        Err(error) => {
            return Err(exec_transport_failure(
                error,
                false,
                stopping(),
                shutting_down(),
                true,
                None,
                stdout,
                stderr,
            ))
        }
    };
    if shutting_down() {
        exec.abandon();
        return Err(ExecShutdown::BEFORE_DISPATCH.into());
    }
    let Some(deadline) = Instant::now().checked_add(timeout) else {
        exec.abandon();
        return Err(exec_transport_failure(
            "timeout_secs is out of range",
            false,
            false,
            false,
            true,
            None,
            stdout,
            stderr,
        ));
    };
    if observer.is_some_and(|observer| !observer.begin_dispatch()) {
        exec.abandon();
        return Err(exec_transport_failure(
            "cancelled before dispatch",
            false,
            true,
            false,
            true,
            None,
            stdout,
            stderr,
        ));
    }
    // Pump input and the exec acknowledgement on the transport runtime while
    // draining output here. A server that stops reading stdin or has not yet
    // acknowledged exec must not prevent a stop/deadline from taking effect.
    exec.session.set_blocking(false);
    let mut input = exec.channel.start_exec_input(command, stdin);
    let mut stop_sent = false;
    let drained = drain_channel_output(
        &mut exec.channel,
        &mut input,
        &mut stdout,
        &mut stderr,
        deadline,
        timeout_secs,
        shutdown.as_ref(),
        observer,
        &mut stop_sent,
    );
    input.cancel();
    if let Err(error) = drained {
        // Preserve bytes already buffered at interruption. Do not wait for new
        // output, as the peer may continue writing or never answer at all.
        for _ in 0..128 {
            if !capture_channel_pass(&mut exec.channel, &mut stdout, &mut stderr, observer)
                .unwrap_or(false)
            {
                break;
            }
        }
        let dispatched = !error
            .downcast_ref::<crate::transport::Error>()
            .is_some_and(|error| error.kind() == crate::transport::ErrorKind::RequestRejected);
        let shutdown_interrupted = error.is::<ExecShutdown>() || shutting_down();
        exec.abandon();
        if error.is::<ExecTimeout>()
            && !stop_sent
            && !shutdown_interrupted
            && exec.channel.exit_status().is_err()
            && exec.channel.exit_signal().is_none()
        {
            return Err(ExecTimeout {
                timeout_secs,
                partial: Some(crate::exec_capture::PartialCapture::from_captures(
                    stdout, stderr,
                )),
            }
            .into());
        }
        return Err(exec_transport_failure(
            error,
            dispatched,
            stop_sent || stopping(),
            shutdown_interrupted,
            !dispatched,
            Some(&exec.channel),
            stdout,
            stderr,
        ));
    }
    // The drain now waits for either a channel close or confirmed exit plus
    // drained EOF. It does not block for another 30s after a one-way EOF.
    exec.finished = exec.channel.is_closed();
    if stop_sent || exec.channel.exit_signal().is_some() || exec.channel.exit_status().is_err() {
        let reason = if stop_sent {
            "remote stop requested"
        } else if exec.channel.exit_signal().is_some() {
            "remote command exited by signal"
        } else {
            "no exit status received"
        };
        let confirmed = exec.channel.exit_status().is_ok() || exec.channel.exit_signal().is_some();
        return Err(exec_transport_failure(
            reason,
            true,
            stop_sent,
            false,
            confirmed,
            Some(&exec.channel),
            stdout,
            stderr,
        ));
    }
    Ok(CapturedExec {
        exit_code: Some(exec.channel.exit_status()?),
        truncated: stdout.truncated() || stderr.truncated(),
        dropped_bytes: stdout.dropped_bytes() + stderr.dropped_bytes(),
        stdout: stdout.into_bytes(),
        stderr: stderr.into_bytes(),
    })
}

/// Drains stdout and stderr off one channel until it reports EOF and both
/// streams have gone quiet.
///
/// Two properties matter here and both were missing before:
///
/// * **Both streams are read every pass.** The SSH channel window is shared, so
///   a remote command that fills stderr while its stdout is still open blocks
///   its own writes; reading stdout to EOF first deadlocks. `ssh2` follows
///   libssh2 in returning `Ok(0)` for "nothing buffered right now" rather than
///   for EOF — the same convention `bridge_tcp_and_channel` relies on — so EOF
///   has to come from [`crate::transport::Channel::eof`].
/// * **The deadline is enforced here.** On expiry the caller tears the
///   connection down so the local worker returns promptly. That does not stop
///   a pty-less remote command — see `ExecRequest::timeout_secs`.
fn capture_channel_pass(
    channel: &mut crate::transport::Channel,
    stdout: &mut BoundedCapture,
    stderr: &mut BoundedCapture,
    observer: Option<&dyn ExecObserver>,
) -> Result<bool> {
    let mut stdout_buf = [0u8; 8192];
    let mut stderr_buf = [0u8; 8192];
    let mut progressed = false;
    match channel.read(&mut stdout_buf) {
        Ok(0) => {}
        Ok(read) => {
            stdout.push(&stdout_buf[..read]);
            if let Some(observer) = observer {
                observer.output(false, &stdout_buf[..read]);
            }
            progressed = true;
        }
        Err(error) if error.kind() == ErrorKind::WouldBlock => {}
        Err(error) => return Err(error.into()),
    }
    match channel.stderr().read(&mut stderr_buf) {
        Ok(0) => {}
        Ok(read) => {
            stderr.push(&stderr_buf[..read]);
            if let Some(observer) = observer {
                observer.output(true, &stderr_buf[..read]);
            }
            progressed = true;
        }
        Err(error) if error.kind() == ErrorKind::WouldBlock => {}
        Err(error) => return Err(error.into()),
    }
    Ok(progressed)
}

#[allow(clippy::too_many_arguments)]
fn drain_channel_output(
    channel: &mut crate::transport::Channel,
    input: &mut crate::transport::ExecInput,
    stdout: &mut BoundedCapture,
    stderr: &mut BoundedCapture,
    deadline: Instant,
    timeout_secs: u64,
    shutdown: Option<&crate::ws_drain::ShutdownToken>,
    observer: Option<&dyn ExecObserver>,
    stop_sent: &mut bool,
) -> Result<()> {
    let mut idle_after_eof = 0u8;
    let mut stop_deadline = None;
    let mut delivery_error = None;
    loop {
        if let Some(Err(error)) = input.take_result() {
            if error.kind() == crate::transport::ErrorKind::RequestRejected {
                return Err(error.into());
            }
            // Early-exiting commands can close stdin while a write is pending.
            // Keep collecting output/exit evidence rather than failing early.
            delivery_error = Some(error);
        }
        let progressed = capture_channel_pass(channel, stdout, stderr, observer)?;
        if shutdown.is_some_and(|token| token.is_cancelled_now()) {
            return Err(ExecShutdown::OUTCOME_UNKNOWN.into());
        }
        let confirmed = channel.exit_status().is_ok() || channel.exit_signal().is_some();
        if !*stop_sent
            && observer.is_some_and(|observer| observer.stop_requested())
            && !confirmed
            && !channel.is_closed()
        {
            *stop_sent = true;
            input.cancel();
            stop_deadline = Some(Instant::now() + Duration::from_secs(5));
            if let Err(error) = channel.request_term() {
                delivery_error = Some(error);
            }
        }
        if channel.eof() && (channel.is_closed() || confirmed) && !progressed {
            idle_after_eof += 1;
            if idle_after_eof >= DRAIN_IDLE_PASSES_AFTER_EOF {
                if !confirmed {
                    if let Some(error) = delivery_error {
                        return Err(error.into());
                    }
                }
                return Ok(());
            }
        } else {
            idle_after_eof = 0;
        }
        if stop_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            return Err(anyhow!("remote stop confirmation timed out"));
        }
        if stop_deadline.is_none() && Instant::now() >= deadline {
            return Err(ExecTimeout {
                timeout_secs,
                partial: None,
            }
            .into());
        }
        if !progressed {
            thread::sleep(DRAIN_IDLE_SLEEP);
        }
    }
}

/// libssh2's blocking-mode budget for a session, in milliseconds.
///
/// The transport's `set_timeout` treats `0` as "wait forever", so a zero-second
/// caller budget is clamped to 1 ms rather than disabling the bound.
pub(crate) fn session_timeout_ms(timeout_secs: u64) -> u32 {
    timeout_secs.saturating_mul(1000).clamp(1, u32::MAX as u64) as u32
}

fn connect_embedded_ssh_inner(
    host: &HostProfile,
    timeout_secs: u64,
    depth: usize,
    snapshot: Option<&crate::types::AppConfig>,
    keepalive_secs: Option<u32>,
) -> Result<(Session, String)> {
    let _hop = crate::connection_diagnostics::hop(
        &host.name,
        depth,
        format_host_port(&host.host, host.port.unwrap_or(22)),
    );
    if depth > 4 {
        return Err(anyhow!(
            "too many nested jump hosts while connecting '{}'",
            host.name
        ));
    }

    // T2-12: Resolve jump chain and detect cycles before connecting.
    // Only check at the top-level call (depth 0) to avoid redundant checks
    // for each recursive jump hop — the chain is validated once upfront.
    if depth == 0 && snapshot.is_none() {
        if let Err(e) = crate::jump_chain::resolve_jump_chain(host) {
            return Err(anyhow!("jump chain validation failed: {e}"));
        }
    }

    let via_jump = host
        .jump_host
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(ToOwned::to_owned);

    let mut session = Session::new()?;
    let tcp = crate::connection_diagnostics::measure("transport", || {
        connect_transport(host, timeout_secs, depth, snapshot)
    })?;
    tcp.set_read_timeout(Some(Duration::from_secs(timeout_secs)))?;
    tcp.set_write_timeout(Some(Duration::from_secs(timeout_secs)))?;
    session.set_tcp_stream(tcp);
    // Socket-level timeouts alone do not bound libssh2: its blocking-mode waits
    // loop internally without a deadline, so a peer that accepts the TCP
    // connection and then goes silent leaves `handshake` blocked forever.
    // Measured against a blackhole listener, `connect_embedded_ssh` never
    // returned — callers that wrap the connect in `tokio::time::timeout` gave up
    // on schedule but leaked the blocked worker and its socket (`ping_hosts_core`
    // and `collect_health_snapshot` both did, once per host, per poll). Give the
    // session the same budget the socket has so blocking calls fail instead.
    session.set_timeout(session_timeout_ms(timeout_secs));
    if let Some(interval) = keepalive_secs {
        session.set_keepalive(true, interval);
    }
    crate::ssh_algo::apply_algo_prefs(&session, crate::ssh_algo::load_algo_prefs().as_ref())?;
    crate::connection_diagnostics::measure("handshake", || {
        handshake_with_hint(&mut session, host)
    })?;

    let host_address = format_host_port(&host.host, host.port.unwrap_or(22));
    let (host_key_algorithm, host_key_fingerprint) = match session.host_key() {
        Some((_, kind)) => (
            host_key_algorithm(kind).to_string(),
            fingerprint_sha256(&session)
                .ok_or_else(|| anyhow!("failed to calculate SSH host fingerprint"))?,
        ),
        None => return Err(anyhow!("SSH server did not provide a host key")),
    };
    crate::connection_diagnostics::measure("host_key", || {
        trust_or_verify_host_fingerprint(
            host,
            &host_address,
            &host_key_algorithm,
            &host_key_fingerprint,
        )
    })?;

    let username = resolved_username(host);
    let auth_method = crate::connection_diagnostics::measure("authentication", || {
        authenticate(&session, host, &username, timeout_secs)
    })?;

    if !session.authenticated() {
        return Err(anyhow!("SSH authentication failed for '{}'", host.name));
    }

    let _ = crate::diagnostics::append_diagnostic_log(
        "info",
        "embedded_ssh",
        "ssh connection authenticated",
        Some(serde_json::json!({
            "host": host.name,
            "address": host_address,
            "username": username,
            "auth_method": auth_method,
            "fingerprint_sha256": host_key_fingerprint,
            "host_key_algorithm": host_key_algorithm,
            "jump_host": via_jump,
        })),
    );

    Ok((session, auth_method))
}

pub fn connect_embedded_ssh(host: &HostProfile, timeout_secs: u64) -> Result<Session> {
    crate::connection_diagnostics::record_attempt(
        &host.name,
        format_host_port(&host.host, host.port.unwrap_or(22)),
        || connect_embedded_ssh_inner(host, timeout_secs, 0, None, None),
    )
    .map(|(session, _)| session)
}

/// Retained connections are identified by the same immutable routing profile
/// used by every jump and proxy lookup during their connection establishment.
pub fn connect_embedded_ssh_with_config(
    host: &HostProfile,
    timeout_secs: u64,
    config: &crate::types::AppConfig,
) -> Result<Session> {
    crate::connection_diagnostics::record_attempt(
        &host.name,
        format_host_port(&host.host, host.port.unwrap_or(22)),
        || connect_embedded_ssh_inner(host, timeout_secs, 0, Some(config), None),
    )
    .map(|(session, _)| session)
}

// The daemon publishes challenges from its blocking SSH workers. The transport
// drives each SSH round on its own runtime and invokes this callback after the
// async response has returned, so an operator can answer over HTTP meanwhile.
static PROMPT_WAITER: std::sync::OnceLock<crate::prompt_waiter::PromptWaiter> =
    std::sync::OnceLock::new();

pub fn set_prompt_waiter(waiter: crate::prompt_waiter::PromptWaiter) {
    let _ = PROMPT_WAITER.set(waiter);
}

struct KeyboardInteractivePrompter<'a> {
    username: &'a str,
    password: Option<&'a str>,
    deadline: Instant,
}

fn is_ssh_password_prompt(prompt: &Prompt<'_>, username: &str) -> bool {
    if prompt.echo {
        return false;
    }
    let text = prompt
        .text
        .trim()
        .trim_end_matches(':')
        .trim_end()
        .to_ascii_lowercase();
    let username = username.to_ascii_lowercase();
    let recognizes_account = |account: &str| {
        account.split('@').next() == Some(username.as_str())
            && !account.chars().any(char::is_whitespace)
    };
    text == "password"
        || text
            .strip_prefix("password for ")
            .is_some_and(recognizes_account)
        || text
            .strip_suffix("'s password")
            .is_some_and(recognizes_account)
}

impl KeyboardInteractivePrompt for KeyboardInteractivePrompter<'_> {
    fn prompt<'a>(
        &mut self,
        _username: &str,
        _instructions: &str,
        prompts: &[Prompt<'a>],
    ) -> std::result::Result<Vec<String>, Error> {
        let timeout = || {
            Error::new(
                crate::transport::ErrorKind::Other,
                "SSH keyboard-interactive challenge timed out",
            )
        };
        if Instant::now() >= self.deadline {
            return Err(timeout());
        }

        let mut answers = vec![String::new(); prompts.len()];
        let mut pending = Vec::new();
        for (index, prompt) in prompts.iter().enumerate() {
            // An OTP can be labeled "One-time password". Recognize only a
            // conventional password prompt for the account we are connecting as.
            if is_ssh_password_prompt(prompt, self.username) {
                if let Some(password) = self.password.take() {
                    answers[index] = password.to_owned();
                    continue;
                }
            }
            let waiter = PROMPT_WAITER.get().ok_or_else(|| {
                Error::new(
                    crate::transport::ErrorKind::Other,
                    "SSH keyboard-interactive challenge requires an answer from the daemon",
                )
            })?;
            let (guard, receiver) =
                waiter
                    .register_blocking(prompt.text.as_ref())
                    .map_err(|_| {
                        Error::new(
                            crate::transport::ErrorKind::Other,
                            "SSH challenge could not be registered",
                        )
                    })?;
            pending.push((index, guard, receiver));
        }

        // Publish every challenge before waiting. The operator may answer the
        // fields in any order, while SSH must receive them in server order.
        for (index, _guard, receiver) in pending {
            answers[index] = receiver
                .recv_timeout(self.deadline.saturating_duration_since(Instant::now()))
                .map_err(|_| timeout())?;
        }
        Ok(answers)
    }
}

/// B43: Retrieve a cached passphrase from the in-memory store.
/// Returns `None` if no passphrase is cached for the given key.
pub fn passphrase_cache_get(cache_key: &str) -> Option<zeroize::Zeroizing<String>> {
    let state = crate::app_state::app_state();
    state
        .passphrase_cache
        .lock()
        .ok()
        .and_then(|cache| cache.get(cache_key).cloned())
}

/// B43: Store a passphrase in the in-memory cache. The value is wrapped in
/// `Zeroizing<String>` so it is wiped from memory when evicted.
pub fn passphrase_cache_set(cache_key: &str, passphrase: &str) {
    if let Ok(mut cache) = crate::app_state::app_state().passphrase_cache.lock() {
        cache.insert(
            cache_key.to_string(),
            zeroize::Zeroizing::new(passphrase.to_string()),
        );
    }
}

/// B43: Evict a single passphrase from the cache (e.g. on auth failure
/// indicating the cached value is stale).
pub fn passphrase_cache_evict(cache_key: &str) {
    if let Ok(mut cache) = crate::app_state::app_state().passphrase_cache.lock() {
        cache.remove(cache_key);
    }
}

/// B43: Clear the entire passphrase cache. Called when the secrets store is
/// locked (master password lock) to prevent stale passphrases from being
/// used after a lock event.
pub fn passphrase_cache_clear() {
    if let Ok(mut cache) = crate::app_state::app_state().passphrase_cache.lock() {
        cache.clear();
    }
}

/// Only explicit writes populate the temporary cache. An SSH attempt uses a
/// snapshot and can discard its own failed entry. A successful handshake
/// cannot reinsert a value that was cleared while it was authenticating.
struct PassphraseAttempt {
    cached: Option<zeroize::Zeroizing<String>>,
}

impl PassphraseAttempt {
    fn new(cache_key: &str) -> Self {
        Self {
            cached: passphrase_cache_get(cache_key),
        }
    }

    fn value<'a>(&'a self, configured: Option<&'a str>) -> Option<&'a str> {
        self.cached
            .as_ref()
            .map(|value| value.as_str())
            .or_else(|| configured.filter(|value| !crate::secrets::is_secret_ref(value)))
    }

    fn failed(&self, cache_key: &str) {
        if let Some(attempted) = &self.cached {
            if let Ok(mut cache) = crate::app_state::app_state().passphrase_cache.lock() {
                if cache
                    .get(cache_key)
                    .is_some_and(|value| value.as_str() == attempted.as_str())
                {
                    cache.remove(cache_key);
                }
            }
        }
    }
}

#[cfg(test)]
#[test]
fn old_handshake_does_not_evict_a_replaced_passphrase_or_another_alias() {
    let key = format!("host:{}", uuid::Uuid::new_v4());
    let other = format!("host:{}", uuid::Uuid::new_v4());
    passphrase_cache_set(&key, "synthetic-first");
    passphrase_cache_set(&other, "synthetic-other");
    let first = PassphraseAttempt::new(&key);

    passphrase_cache_set(&key, "synthetic-replacement");
    first.failed(&key);
    assert_eq!(
        passphrase_cache_get(&key).as_deref().map(String::as_str),
        Some("synthetic-replacement")
    );

    let replacement = PassphraseAttempt::new(&key);
    replacement.failed(&key);
    assert!(passphrase_cache_get(&key).is_none());
    assert!(passphrase_cache_get(&other).is_some());
    passphrase_cache_evict(&other);
}

fn authenticate(
    session: &Session,
    host: &HostProfile,
    username: &str,
    timeout_secs: u64,
) -> Result<String> {
    let auth_methods = session.auth_methods(username).unwrap_or("").to_string();
    let _ = crate::diagnostics::append_diagnostic_log(
        "info",
        "embedded_ssh",
        "ssh auth methods advertised",
        Some(serde_json::json!({
            "host": host.name,
            "username": username,
            "auth_methods": auth_methods,
        })),
    );

    if let Some(marker) = host
        .password
        .as_deref()
        .filter(|value| crate::secrets::is_secret_ref(value))
    {
        let guidance = if crate::secrets::is_legacy_keyring_ref(marker) {
            "legacy OS keyring reference; re-enter the password so it can be stored in secrets.enc"
        } else {
            // A kept reference can mean a locked store, a CNB #26 content-tag
            // mismatch, or a malformed marker. None of them may be sent as a
            // password; say what to do instead of claiming it is only "locked".
            "unresolved app-managed secret reference; unlock the credential store with the master password, or re-enter the credential if it was changed or an older hosts.json was restored"
        };
        return Err(anyhow!("SSH password for '{}' is a {guidance}", host.name));
    }

    if let Some(password) = host
        .password
        .as_deref()
        .filter(|value| !value.trim().is_empty())
    {
        let methods = auth_methods
            .split(',')
            .map(str::trim)
            .collect::<std::collections::HashSet<_>>();
        let mut failures = Vec::new();
        let password_advertised = auth_methods.is_empty() || methods.contains("password");

        if password_advertised {
            match session.userauth_password(username, password) {
                Ok(()) if session.authenticated() => return Ok("password".into()),
                Ok(()) => failures.push("password returned without authenticating".to_string()),
                Err(error) => failures.push(format!("password: {error}")),
            }
        }

        let mut prompter = KeyboardInteractivePrompter {
            username,
            password: Some(password),
            deadline: Instant::now() + Duration::from_secs(timeout_secs),
        };
        match session.userauth_keyboard_interactive(username, &mut prompter) {
            Ok(()) => return Ok("keyboard-interactive".into()),
            Err(error) => failures.push(format!("keyboard-interactive: {error}")),
        }

        if !failures.is_empty() {
            return Err(anyhow!(
                "SSH password authentication failed for '{}' using advertised methods [{}]: {}",
                host.name,
                if auth_methods.is_empty() {
                    "unknown"
                } else {
                    auth_methods.as_str()
                },
                failures.join("; ")
            ));
        }
    }

    if let Some(key_path) = host
        .key_path
        .as_deref()
        .filter(|value| !value.trim().is_empty())
    {
        validate_key_path(key_path)?;
        let path = expand_tilde(key_path);
        let cache_key = format!("host:{}", host.name);
        let attempt = PassphraseAttempt::new(&cache_key);
        let passphrase = attempt.value(host.passphrase.as_deref());
        // No "key format inspected" diagnostic any more: it existed to explain
        // failures caused by the backend not understanding a key's encoding, and
        // the current transport reads every format this crate writes.
        // An OpenSSH user certificate sits next to its key as `<key>-cert.pub`.
        // Handing it to the transport as the public-key file makes the handshake
        // offer the certificate instead of the bare key, which is what a server
        // that only trusts a CA (`TrustedUserCAKeys`) will accept.
        let cert = user_certificate_for(Path::new(&path));
        let pubkey = cert.as_deref();
        if let Some(cert) = &cert {
            let _ = crate::diagnostics::append_diagnostic_log(
                "info",
                "embedded_ssh",
                "ssh user certificate found next to key",
                Some(
                    serde_json::json!({ "host": host.name, "certificate": cert.display().to_string() }),
                ),
            );
        }
        match session.userauth_pubkey_file(username, pubkey, Path::new(&path), passphrase) {
            Ok(()) => {
                // The transport retries SHA-1 internally and says so afterwards;
                // this is the first of the two places the fact reaches a caller
                // that knows the host name.
                if session.used_legacy_sha1_signature() {
                    note_legacy_sha1_signature(host, "transport fallback");
                }
                return Ok("publickey_file".into());
            }
            Err(e) => {
                // A server old enough to accept only the SHA-1 `ssh-rsa` signature
                // (OpenSSH before 7.2, many embedded devices) rejects the
                // rsa-sha2-* signature this transport prefers; the key looks
                // unauthorized although it is not.
                //
                // This branch cannot rescue it. User authentication runs after the
                // handshake, and `method_pref` refuses a preference once the
                // handshake is done (`russh_impl::Session::method_pref`), so
                // `retry_with_legacy_rsa_signature` returns `false` without
                // offering anything. The fallback that works is inside the
                // transport: `userauth_pubkey_file` retries with
                // `PrivateKeyWithHashAlg::new(key, None)` after a refused SHA-2
                // attempt, which is why the only reachable `detected_by` value is
                // "transport fallback". Removing the dead branch is a behaviour
                // decision, recorded as L2-13.
                if is_publickey_refused(&e)
                    && retry_with_legacy_rsa_signature(
                        session,
                        username,
                        pubkey,
                        Path::new(&path),
                        passphrase,
                    )
                {
                    // The second way a connection lands on SHA-1: this layer
                    // forced `ssh-rsa` with `method_pref` after the modern
                    // signature was refused.
                    note_legacy_sha1_signature(host, "legacy retry");
                    return Ok("publickey_file".into());
                }
                attempt.failed(&cache_key);
                // If the key is encrypted and no passphrase was provided,
                // try the host.passphrase directly (first-use cache miss).
                if passphrase.is_none() {
                    if let Some(pw) = host.passphrase.as_deref() {
                        if session
                            .userauth_pubkey_file(username, None, Path::new(&path), Some(pw))
                            .is_ok()
                            && session.authenticated()
                        {
                            return Ok("publickey_file".into());
                        }
                    }
                }
                return Err(e.into());
            }
        }
    }

    // T2-9: Try SSH agent first. "First" is this function's order, not the
    // connector's: the transport's agent facade opens the OpenSSH named pipe
    // before Pageant on Windows (`russh_impl::agent::connect_stream`), so a
    // running-but-useless Pageant is not consulted first either.
    // Finding 1: Iterate ALL agent identities, not just the first one.
    if let Ok(mut agent) = session.agent() {
        if agent.connect().is_ok() && agent.list_identities().is_ok() {
            for identity in agent.identities().ok().into_iter().flatten() {
                if agent.userauth(username, &identity).is_ok() && session.authenticated() {
                    return Ok("agent".into());
                }
                // Try next identity — the agent may hold multiple keys and
                // only one may be authorized for this host.
            }
        }
    }

    // T2-9: Fallback to default key files (~/.ssh/id_rsa, id_ed25519, id_ecdsa)
    if let Some(home) = dirs::home_dir() {
        let ssh_dir = home.join(".ssh");
        let default_keys = [
            ("id_ed25519", "publickey_default_ed25519"),
            ("id_rsa", "publickey_default_rsa"),
            ("id_ecdsa", "publickey_default_ecdsa"),
            // Finding 2: FIDO/U2F security key variants.
            ("id_ed25519_sk", "publickey_default_ed25519_sk"),
            ("id_ecdsa_sk", "publickey_default_ecdsa_sk"),
        ];
        for (filename, label) in &default_keys {
            let key_file = ssh_dir.join(filename);
            if key_file.exists() {
                let cache_key = format!("host:{}", host.name);
                let attempt = PassphraseAttempt::new(&cache_key);
                let passphrase = attempt.value(host.passphrase.as_deref());
                if session
                    .userauth_pubkey_file(username, None, &key_file, passphrase)
                    .is_ok()
                    && session.authenticated()
                {
                    return Ok((*label).into());
                }
                attempt.failed(&cache_key);
            }
        }
    }

    if PROMPT_WAITER.get().is_some() {
        let mut prompter = KeyboardInteractivePrompter {
            username,
            password: None,
            deadline: Instant::now() + Duration::from_secs(timeout_secs),
        };
        session.userauth_keyboard_interactive(username, &mut prompter)?;
        return Ok("keyboard-interactive".into());
    }

    Err(anyhow!(
        "SSH authentication failed for '{}': no key_path, password, ssh-agent identity, or default key (~/.ssh/id_rsa, id_ed25519, id_ecdsa) succeeded",
        host.name
    ))
}

/// `session.handshake()`, with the one failure that has an actionable cause
/// spelled out. The transport reports "no algorithm both sides support" as
/// [`crate::transport::ErrorKind::KeyExchange`], which says nothing about *why*.
/// The built-in defaults are deliberately modern (see `ssh_algo::safe_defaults`), so
/// an old server or device that only offers SHA-1 key exchange, CBC ciphers or
/// SHA-1 MACs lands here, and the way out is a named override.
fn handshake_with_hint(session: &mut Session, host: &HostProfile) -> Result<()> {
    session.handshake().map_err(|error| {
        if error.kind() == crate::transport::ErrorKind::KeyExchange {
            anyhow!(
                "SSH key exchange with {} ({}:{}) failed: {error}. No key-exchange, cipher or MAC \
                 algorithm is common to both sides; the server may only offer legacy algorithms. \
                 Compare `agent2ssh algo get` with the server's `sshd -T`, and allow what it needs \
                 with `agent2ssh algo set`.",
                host.name,
                host.host,
                host.port.unwrap_or(22)
            )
        } else {
            error.into()
        }
    })
}

/// "The server said no to this key".
///
/// The numeric libssh2 codes this used to test went with that backend (-18 and
/// -19 both arrived as `ssh2::Error`, which no longer exists); the transport
/// reports the same condition as [`ErrorKind::PublicKeyRefused`], set where a
/// pubkey attempt comes back refused.
fn is_publickey_refused(error: &Error) -> bool {
    error.kind() == crate::transport::ErrorKind::PublicKeyRefused
}

/// Retry public-key authentication with `ssh-rsa` (RSA over SHA-1) as the
/// signature algorithm. Returns whether it authenticated.
///
/// It cannot today, and the reason is structural rather than a missing server:
/// `method_pref` rejects any preference set after the handshake
/// (`russh_impl::Session::method_pref`), and this runs during user
/// authentication, which is later. Even if it got through, `apply_prefs` has an
/// empty arm for `SignAlgo` — signature algorithms are chosen per attempt, not
/// negotiated as a list — so the preference would be dropped in silence.
///
/// The comment this used to carry ("harmless for non-RSA keys, which ignore the
/// preference") was wrong on both counts: the preference is never applied, so
/// nothing gets the chance to ignore it, and `apply_prefs` would drop it for RSA
/// keys just the same. Kept, together with the caller's branch, because deleting
/// it is a behaviour decision, not a drive-by deletion.
///
/// If it could return `true` it would be the second way a connection lands on
/// SHA-1, and the caller would record it for the same reason it records the
/// transport's own fallback: an operator who cannot find out which hosts still
/// demand `ssh-rsa` cannot plan an upgrade. That sentence is the reason the dead
/// branch is worth a decision rather than silent deletion.
fn retry_with_legacy_rsa_signature(
    session: &Session,
    username: &str,
    pubkey: Option<&Path>,
    private_key: &Path,
    passphrase: Option<&str>,
) -> bool {
    if session
        .method_pref(crate::transport::MethodType::SignAlgo, "ssh-rsa")
        .is_err()
    {
        return false;
    }
    session
        .userauth_pubkey_file(username, pubkey, private_key, passphrase)
        .is_ok()
        && session.authenticated()
}

/// Record that `host` authenticated with the legacy SHA-1 `ssh-rsa` signature.
///
/// Written at `warn` and once per connection: the signature works, so this is not
/// an error, but OpenSSH has refused SHA-1 by default since 8.8 and an operator
/// needs to know which hosts still require it before tightening anything.
fn note_legacy_sha1_signature(host: &HostProfile, how: &str) {
    let _ = crate::diagnostics::append_diagnostic_log(
        "warn",
        "embedded_ssh",
        "ssh authenticated with the legacy ssh-rsa (SHA-1) signature",
        Some(serde_json::json!({
            "host": host.name,
            "address": format_host_port(&host.host, host.port.unwrap_or(22)),
            "signature": "ssh-rsa",
            "detected_by": how,
        })),
    );
}

/// `<key>-cert.pub`, the file name `ssh-keygen -s` writes and OpenSSH looks for.
fn user_certificate_for(key: &Path) -> Option<std::path::PathBuf> {
    let mut name = key.file_name()?.to_os_string();
    name.push("-cert.pub");
    let cert = key.with_file_name(name);
    cert.is_file().then_some(cert)
}

fn connection_info(
    host: &HostProfile,
    session: &Session,
    auth_method: &str,
) -> EmbeddedSshConnectionInfo {
    let (host_key_algorithm, fingerprint_sha256) = match session.host_key() {
        Some((_, kind)) => (
            Some(host_key_algorithm(kind).to_string()),
            fingerprint_sha256(session),
        ),
        None => (None, None),
    };

    EmbeddedSshConnectionInfo {
        host: host.name.clone(),
        address: format_host_port(&host.host, host.port.unwrap_or(22)),
        username: resolved_username(host),
        fingerprint_sha256,
        host_key_algorithm,
        auth_method: auth_method.to_string(),
    }
}

pub fn spawn_terminal(
    host: HostProfile,
    initial_cols: u32,
    initial_rows: u32,
) -> (mpsc::Sender<TerminalCommand>, mpsc::Receiver<TerminalEvent>) {
    spawn_terminal_with_attachment(host, initial_cols, initial_rows, None)
}

/// Lend the daemon a handle to the same authenticated connection after the
/// remote shell has opened. Other terminal callers only need the PTY channels.
pub fn spawn_terminal_with_attachment(
    host: HostProfile,
    initial_cols: u32,
    initial_rows: u32,
    attachment: Option<tokio::sync::oneshot::Sender<Session>>,
) -> (mpsc::Sender<TerminalCommand>, mpsc::Receiver<TerminalEvent>) {
    spawn_terminal_bound(host, initial_cols, initial_rows, attachment, None)
}

/// Open the transport and its jump/proxy chain using the same reviewed snapshot.
pub fn spawn_terminal_bound(
    host: HostProfile,
    initial_cols: u32,
    initial_rows: u32,
    attachment: Option<tokio::sync::oneshot::Sender<Session>>,
    snapshot: Option<crate::types::AppConfig>,
) -> (mpsc::Sender<TerminalCommand>, mpsc::Receiver<TerminalEvent>) {
    let (cmd_tx, cmd_rx) = mpsc::channel::<TerminalCommand>();
    let (event_tx, event_rx) = mpsc::channel::<TerminalEvent>();

    thread::spawn(move || {
        if let Err(error) = run_terminal(
            host,
            initial_cols,
            initial_rows,
            &cmd_rx,
            &event_tx,
            attachment,
            snapshot.as_ref(),
        ) {
            let _ = event_tx.send(TerminalEvent::Error(error.to_string()));
        }
        let _ = event_tx.send(TerminalEvent::Closed);
    });

    (cmd_tx, event_rx)
}

/// The terminal owns a dedicated transport, shared only with its file attachment.
struct TerminalTransport(Session);

impl Drop for TerminalTransport {
    fn drop(&mut self) {
        // Close the whole transport even if a channel task still holds a socket clone.
        self.0.abort();
    }
}

const TERMINAL_KEEPALIVE_SECS: u32 = 5;
const TERMINAL_CLOSE_TIMEOUT_MS: u32 = 500;

fn run_terminal(
    host: HostProfile,
    initial_cols: u32,
    initial_rows: u32,
    cmd_rx: &mpsc::Receiver<TerminalCommand>,
    event_tx: &mpsc::Sender<TerminalEvent>,
    attachment: Option<tokio::sync::oneshot::Sender<Session>>,
    snapshot: Option<&crate::types::AppConfig>,
) -> Result<()> {
    // Detect a silently lost link even when the PTY receives no user input.
    let (session, auth_method) =
        connect_embedded_ssh_inner(&host, 60, 0, snapshot, Some(TERMINAL_KEEPALIVE_SECS))?;
    let transport = TerminalTransport(session);
    let session = &transport.0;
    let username = resolved_username(&host);
    let info = connection_info(&host, session, &auth_method);
    if attachment.is_none() {
        let _ = event_tx.send(TerminalEvent::Connected(info.clone()));
    }
    let _ = crate::diagnostics::append_diagnostic_log(
        "info",
        "embedded_ssh_terminal",
        "terminal connected",
        Some(serde_json::json!({
            "host": info.host,
            "address": info.address,
            "username": username,
            "fingerprint_sha256": info.fingerprint_sha256,
            "host_key_algorithm": info.host_key_algorithm,
            "auth_method": info.auth_method,
        })),
    );

    let mut channel = session.channel_session()?;
    channel.request_pty(
        "xterm-256color",
        None,
        Some((initial_cols.max(1), initial_rows.max(1), 0, 0)),
    )?;
    channel.shell()?;
    if let Some(sender) = attachment {
        let _ = sender.send(session.clone());
        let _ = event_tx.send(TerminalEvent::Connected(info));
    }

    // T1-1: execute init_command on the remote shell right after connect.
    if let Some(init_cmd) = host
        .init_command
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let _ = crate::diagnostics::append_diagnostic_log(
            "info",
            "embedded_ssh_terminal",
            "executing init_command",
            Some(serde_json::json!({
                "host": host.name,
                "init_command": init_cmd,
            })),
        );
        let line = format!("{}\n", init_cmd);
        let _ = channel.write_all(line.as_bytes());
        let _ = channel.flush();
    }

    session.set_blocking(false);

    let mut buffer = [0u8; 8192];
    loop {
        while let Ok(command) = cmd_rx.try_recv() {
            match command {
                TerminalCommand::Input(data) => {
                    if let Err(error) = channel.write_all(&data) {
                        if error.kind() != ErrorKind::WouldBlock {
                            return Err(error.into());
                        }
                    }
                    let _ = channel.flush();
                }
                TerminalCommand::InputWithAck(data, written) => {
                    let result = channel.write_all(&data).and_then(|()| channel.flush());
                    let failed = result.is_err();
                    let _ = written.send(result.map_err(|error| {
                        format!("terminal input delivery could not be confirmed: {error}")
                    }));
                    if failed {
                        return Ok(());
                    }
                }
                TerminalCommand::Resize { cols, rows } => {
                    channel.request_pty_size(cols.max(1), rows.max(1), None, None)?;
                }
                TerminalCommand::Close => {
                    session.set_timeout(TERMINAL_CLOSE_TIMEOUT_MS);
                    let _ = channel.close();
                    let _ = channel.wait_close();
                    return Ok(());
                }
            }
        }

        match channel.read(&mut buffer) {
            Ok(0) => {
                if channel.eof() {
                    break;
                }
            }
            Ok(n) => {
                if event_tx
                    .send(TerminalEvent::Output(buffer[..n].to_vec()))
                    .is_err()
                {
                    break;
                }
            }
            Err(error) if error.kind() == ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(10));
            }
            Err(error) => return Err(error.into()),
        }

        if channel.eof() {
            break;
        }
    }

    session.set_timeout(TERMINAL_CLOSE_TIMEOUT_MS);
    let _ = channel.wait_close();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::CONFIG_DIR_ENV;

    #[tokio::test]
    async fn setup_errors_preserve_original_or_report_shutdown_phase() {
        let shutdown = crate::ws_drain::ShutdownToken::new();
        let original =
            map_shutdown_error(anyhow!("original failure"), Some(&shutdown), None, false);
        assert_eq!(original.to_string(), "original failure");
        shutdown.cancel().await;
        let before = map_shutdown_error(anyhow!("socket failure"), Some(&shutdown), None, false);
        assert!(before.is::<ExecShutdown>());
        assert!(before
            .to_string()
            .contains("before the remote command was sent"));
        let after = map_shutdown_error(anyhow!("socket failure"), Some(&shutdown), None, true);
        assert!(after.is::<ExecShutdown>());
        assert!(after.to_string().contains("remote command outcome unknown"));
    }
    /// A fresh connection has not used the legacy signature, and asking does not
    /// change that. The negative case matters more than the positive one: a flag
    /// that defaulted to true would put a warning on every connection and be
    /// trained away by the reader within a day.
    #[test]
    fn a_new_connection_has_not_used_the_legacy_signature() {
        let session = Session::new().expect("a session needs no connection to exist");
        assert!(!session.used_legacy_sha1_signature());
    }

    #[test]
    fn a_user_certificate_is_found_next_to_its_key_by_the_openssh_name() {
        let dir = std::env::temp_dir().join(format!("agent2ssh-cert-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let key = dir.join("id_ed25519");
        // No certificate yet: the key is offered on its own.
        assert_eq!(user_certificate_for(&key), None);
        // A `.pub` next to the key is not a certificate.
        std::fs::write(dir.join("id_ed25519.pub"), "ssh-ed25519 AAAA").unwrap();
        assert_eq!(user_certificate_for(&key), None);
        // `ssh-keygen -s` writes `<key>-cert.pub`; that is what OpenSSH looks for.
        let cert = dir.join("id_ed25519-cert.pub");
        std::fs::write(&cert, "ssh-ed25519-cert-v01@openssh.com AAAA").unwrap();
        assert_eq!(user_certificate_for(&key), Some(cert));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// `retry_with_legacy_rsa_signature` cannot succeed, and the code does not
    /// say so.
    ///
    /// It asks the transport for `method_pref(SignAlgo, "ssh-rsa")` and treats
    /// `Err` as "no retry". The facade documents that a preference may only be
    /// set *before* the handshake — by the time a public key is refused, the
    /// handshake has succeeded — and the backend refuses it there
    /// (`russh_impl/mod.rs`, "algorithm preferences must be set before the
    /// handshake"). So the call always returns `Err`, the function always returns
    /// false, and the SHA-1 fallback a pre-7.2 server needs is the transport's own
    /// internal one — the comment above the call site says so, and it stopped
    /// naming `libssh2` when that backend was removed.
    ///
    /// A source assertion, because the alternative is a fixture sshd restricted to
    /// `ssh-rsa` and an `algo set` that should be refused — and this pins the whole
    /// shape in three lines: the call site exists, it still returns `false` on
    /// `Err`, and the backend still rejects a preference after connect.
    #[test]
    fn the_legacy_rsa_retry_is_dead_because_the_preference_cannot_be_set() {
        let caller = include_str!("embedded_ssh.rs");
        // Matched as source text rather than as one long literal, so rustfmt's
        // wrapping cannot make the assertion pass or fail by accident.
        assert!(
            caller.contains("fn retry_with_legacy_rsa_signature("),
            "the retry seam moved; re-read this assertion before deleting it"
        );
        assert!(
            caller.contains("SignAlgo") && caller.contains("\"ssh-rsa\""),
            "the retry no longer names the legacy signature algorithm; if it was replaced by a \
             working fallback, this assertion is the thing to delete"
        );
        let backend = include_str!("transport/russh_impl/mod.rs");
        assert!(
            backend.contains("algorithm preferences must be set before the handshake"),
            "the backend guard this depends on is gone; the retry may now be reachable"
        );
    }

    fn test_host() -> HostProfile {
        HostProfile {
            ai_allowed: true,
            name: "target".into(),
            host: "example.internal".into(),
            user: None,
            port: Some(22),
            key_path: None,
            su_password: None,
            password: None,
            jump_host: None,
            proxy_id: None,
            risk_override: None,
            tags: vec![],
            group: crate::types::default_host_group(),
            env: None,
            role: None,
            owner: None,
            init_command: None,
            passphrase: None,
        }
    }

    fn test_proxy(protocol: ProxyProtocol) -> ProxyProfile {
        ProxyProfile {
            id: "proxy".into(),
            name: "Proxy".into(),
            protocol,
            host: "127.0.0.1".into(),
            port: 8080,
            username: None,
            password: None,
        }
    }

    #[test]
    fn format_host_port_brackets_ipv6_literals() {
        assert_eq!(format_host_port("::1", 22), "[::1]:22");
        assert_eq!(format_host_port("[::1]", 2222), "[::1]:2222");
        assert_eq!(format_host_port("127.0.0.1", 22), "127.0.0.1:22");
    }

    #[test]
    #[serial_test::serial]
    fn host_fingerprint_is_auto_trusted_then_verified() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-known-hosts-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);
        let host = test_host();

        trust_or_verify_host_fingerprint(
            &host,
            "example.internal:22",
            "ssh-ed25519",
            "SHA256:first",
        )
        .unwrap();
        let trusted = load_known_host_fingerprints_unlocked().unwrap();
        let entry = trusted
            .get(&known_host_key("example.internal:22", "ssh-ed25519"))
            .unwrap();
        assert_eq!(entry.fingerprint_sha256, "SHA256:first");
        assert_eq!(entry.host_key_algorithm, "ssh-ed25519");

        trust_or_verify_host_fingerprint(
            &host,
            "example.internal:22",
            "ssh-ed25519",
            "SHA256:first",
        )
        .unwrap();

        let mismatch = trust_or_verify_host_fingerprint(
            &host,
            "example.internal:22",
            "ssh-ed25519",
            "SHA256:changed",
        )
        .unwrap_err()
        .to_string();
        assert!(
            mismatch.contains("SSH host fingerprint changed"),
            "unexpected mismatch error: {mismatch}"
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    /// A server that offers two host key types has two fingerprints, and which
    /// one a connection sees depends on which key the server presents for the
    /// negotiated algorithm. Keying by `host:port` alone made the second type
    /// look like a change of the first, so switching `algo set --hostkey` locked
    /// the user out until they re-trusted by hand.
    ///
    /// The type strings below are the ones `host_key_algorithm` produces, and
    /// the first assertion pins that. This test covers how the store keys its
    /// entries -- it does not exercise the RSA -> `ssh-rsa` mapping, so it must
    /// not be cited as evidence for it, and it must not substitute a signature
    /// algorithm name (`rsa-sha2-256`) for a key type.
    #[test]
    #[serial_test::serial]
    fn two_host_key_types_for_one_host_coexist() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-known-types-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);
        let host = test_host();

        assert_eq!(host_key_algorithm(HostKeyKind::Rsa), "ssh-rsa");

        trust_or_verify_host_fingerprint(&host, "example.internal:22", "ssh-ed25519", "SHA256:ed")
            .unwrap();
        // A different key type is a new entry, not a conflict.
        trust_or_verify_host_fingerprint(&host, "example.internal:22", "ssh-rsa", "SHA256:rsa")
            .unwrap();
        // And both keep verifying afterwards, in either order.
        trust_or_verify_host_fingerprint(&host, "example.internal:22", "ssh-ed25519", "SHA256:ed")
            .unwrap();
        trust_or_verify_host_fingerprint(&host, "example.internal:22", "ssh-rsa", "SHA256:rsa")
            .unwrap();

        let trusted = load_known_host_fingerprints_unlocked().unwrap();
        assert_eq!(trusted.len(), 2, "one entry per key type: {trusted:?}");

        // A different fingerprint for the *same* type is still a real change.
        let mismatch = trust_or_verify_host_fingerprint(
            &host,
            "example.internal:22",
            "ssh-ed25519",
            "SHA256:other",
        )
        .unwrap_err()
        .to_string();
        assert!(
            mismatch.contains("SSH host fingerprint changed"),
            "{mismatch}"
        );

        // Forgetting the host drops all of its key types, so the next connection
        // is trusted afresh instead of matching a key the user asked to forget.
        assert!(remove_known_host_core("example.internal:22").unwrap());
        assert!(load_known_host_fingerprints_unlocked().unwrap().is_empty());

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    /// Entries written before keys carried the algorithm must keep working: the
    /// loader re-keys them, so the first connection after an upgrade verifies
    /// against the entry the previous version wrote.
    #[test]
    #[serial_test::serial]
    fn a_legacy_entry_without_an_algorithm_still_verifies() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-known-legacy-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        // Exactly what the previous version wrote: keyed by identity alone.
        let legacy = serde_json::json!({
            "example.internal:22": {
                "host": "legacy",
                "address": "example.internal:22",
                "host_key_algorithm": "ssh-ed25519",
                "fingerprint_sha256": "SHA256:legacy",
                "first_seen_unix": 1,
                "last_seen_unix": 1
            }
        });
        std::fs::write(
            known_hosts_path().unwrap(),
            serde_json::to_string(&legacy).unwrap(),
        )
        .unwrap();

        let host = test_host();
        trust_or_verify_host_fingerprint(
            &host,
            "example.internal:22",
            "ssh-ed25519",
            "SHA256:legacy",
        )
        .expect("a legacy entry must still verify for the same key type");

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    fn key_path_rejects_parent_components() {
        assert!(validate_key_path("~/.ssh/id_ed25519").is_ok());
        assert!(validate_key_path("/tmp/../secret_key").is_err());
        assert!(validate_key_path("../secret_key").is_err());
    }

    #[test]
    fn http_proxy_connect_handshake_succeeds() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let addr = listener.local_addr().unwrap();
        let (done_tx, done_rx) = mpsc::channel();
        thread::spawn(move || {
            let (mut server, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            let mut byte = [0u8; 1];
            while !request.ends_with(b"\r\n\r\n") {
                server.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
            }
            let request = String::from_utf8(request).unwrap();
            assert!(request.starts_with("CONNECT example.internal:22 HTTP/1.1"));
            server
                .write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                .unwrap();
            let mut payload = [0u8; 4];
            server.read_exact(&mut payload).unwrap();
            assert_eq!(&payload, b"ping");
            done_tx.send(()).unwrap();
        });

        let mut stream = TcpStream::connect(addr).unwrap();
        connect_http_proxy(&mut stream, &test_proxy(ProxyProtocol::Http), &test_host()).unwrap();
        stream.write_all(b"ping").unwrap();
        done_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    }

    #[test]
    fn socks5_proxy_connect_handshake_succeeds() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let addr = listener.local_addr().unwrap();
        let (done_tx, done_rx) = mpsc::channel();
        thread::spawn(move || {
            let (mut server, _) = listener.accept().unwrap();
            let mut greeting = [0u8; 3];
            server.read_exact(&mut greeting).unwrap();
            assert_eq!(greeting, [0x05, 0x01, 0x00]);
            server.write_all(&[0x05, 0x00]).unwrap();

            let mut header = [0u8; 5];
            server.read_exact(&mut header).unwrap();
            assert_eq!(&header[..4], &[0x05, 0x01, 0x00, 0x03]);
            let host_len = header[4] as usize;
            let mut host = vec![0u8; host_len];
            server.read_exact(&mut host).unwrap();
            assert_eq!(String::from_utf8(host).unwrap(), "example.internal");
            let mut port = [0u8; 2];
            server.read_exact(&mut port).unwrap();
            assert_eq!(u16::from_be_bytes(port), 22);
            server
                .write_all(&[0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x1f, 0x90])
                .unwrap();
            let mut payload = [0u8; 4];
            server.read_exact(&mut payload).unwrap();
            assert_eq!(&payload, b"ping");
            done_tx.send(()).unwrap();
        });

        let mut stream = TcpStream::connect(addr).unwrap();
        connect_socks5_proxy(
            &mut stream,
            &test_proxy(ProxyProtocol::Socks5),
            &test_host(),
        )
        .unwrap();
        stream.write_all(b"ping").unwrap();
        done_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    }

    #[test]
    #[serial_test::serial]
    fn t2_13_remove_known_host_by_identity() {
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-known-hosts-rm-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        let host = test_host();
        trust_or_verify_host_fingerprint(&host, "example.internal:22", "ssh-ed25519", "SHA256:abc")
            .unwrap();

        // Verify it exists, under the per-key-type form the store now writes.
        let trusted = load_known_host_fingerprints_unlocked().unwrap();
        assert!(trusted.contains_key(&known_host_key("example.internal:22", "ssh-ed25519")));

        // T2-13: Remove by identity string
        let removed = remove_known_host_core("example.internal:22").unwrap();
        assert!(removed, "should return true when entry was removed");

        // Verify it's gone
        let trusted = load_known_host_fingerprints_unlocked().unwrap();
        assert!(!trusted.contains_key(&known_host_key("example.internal:22", "ssh-ed25519")));

        // Removing again returns false
        let removed_again = remove_known_host_core("example.internal:22").unwrap();
        assert!(
            !removed_again,
            "should return false when no entry was found"
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    #[serial_test::serial]
    fn t2_13_list_known_hosts() {
        let config_dir = std::env::temp_dir().join(format!(
            "agent2ssh-known-hosts-list-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        let host = test_host();
        trust_or_verify_host_fingerprint(&host, "example.internal:22", "ssh-ed25519", "SHA256:xyz")
            .unwrap();

        let entries = list_known_hosts_core().unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].fingerprint_sha256, "SHA256:xyz");

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }
}

#[cfg(test)]
#[test]
fn keyboard_interactive_uses_a_saved_password_only_for_password_questions() {
    let recognized = |text, echo| {
        is_ssh_password_prompt(
            &Prompt {
                text: std::borrow::Cow::Borrowed(text),
                echo,
            },
            "TestUser",
        )
    };
    for prompt in [
        "Password:",
        "Password for testuser@lab: ",
        "TestUser's password:",
        "testuser@lab's password:",
    ] {
        assert!(recognized(prompt, false), "{prompt}");
    }
    for prompt in [
        "One-time password:",
        "One-time password for TestUser:",
        "Password for other:",
        "Passphrase:",
        "Enter your OTP:",
    ] {
        assert!(!recognized(prompt, false), "{prompt}");
    }
    assert!(!recognized("Password:", true));
}
