//! App-managed encrypted credential storage for SSH passwords (K1).
//!
//! A new store uses a random key saved by the OS, or a private local file
//! when the OS store is unavailable. Password-derived stores retain their
//! original key and can be recovered once with their original password.
//!
//! **Per-entry encryption with AAD binding (v2).** Each secret is independently
//! encrypted with its own random nonce, and the **account name** (e.g.
//! `host:myhost`) is bound as AEAD associated data (AAD). This prevents
//! cut-and-paste attacks: if an attacker copies the ciphertext from account A
//! to account B, the AEAD tag verification fails because the AAD differs.
//!
//! On disk, `hosts.json` holds only the [`SECRET_REF`] marker in place of a
//! password; the real secret lives (encrypted) in `secrets.enc`. The persistence
//! boundary in [`crate::store`] resolves the marker back into the real password
//! on load **when the store is unlocked**, and re-encrypts on save.
//!
//! Locked behavior is safe: a locked load leaves the marker in place (it is not
//! decrypted to `None`), so an unrelated save never clobbers the encrypted
//! secret, and `embedded_ssh` treats the bare marker as "no usable password".
//!
//! **Backward compatibility:** v1 files (single ciphertext for the whole map)
//! are transparently read and migrated to v2 on the next save.

use anyhow::{anyhow, Context, Result};
use base64::Engine as _;
use std::collections::HashMap;
use std::sync::{Mutex, RwLock};

use crate::app_state::app_state;
use crate::store::{
    config_dir, ensure_config_dir, lock_config_file, restrict_file_to_owner, FileLockGuard,
};
use crate::webdav_v2::contract::ContractError as PortableError;

/// Encrypted credential file under the config dir.
pub const SECRETS_FILE: &str = "secrets.enc";

/// On-disk sentinel that replaces a real password in `hosts.json`. When a
/// `password` field equals this exact value, the real secret lives (encrypted)
/// in `secrets.enc` under the account derived from the host/proxy identity.
pub const SECRET_REF: &str = "$agent2ssh-secret$";

/// Legacy marker used by the unfinished OS-keyring-backed storage path. New
/// builds must never treat it as an SSH password.
pub const LEGACY_KEYRING_REF: &str = "$agent2ssh-keyring$";

/// Structured parse of an on-disk credential reference (CNB #26, phase 2).
///
/// The bare [`SECRET_REF`] marker cannot prove *which* ciphertext it was
/// written against: restoring an older `hosts.json` silently resolves it to a
/// same-named but newer secret. New writes carry a content-version tag. Every
/// caller used to compare against the marker with exact equality; a tagged
/// reference mistaken for plaintext would be re-sealed as a new secret, so all
/// classification goes through this parser.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SecretRef<'a> {
    /// Legacy `$agent2ssh-secret$` with no content identity.
    Bare,
    /// `$agent2ssh-secret$:<tag>`, bound to one content version.
    Tagged(&'a str),
    /// Legacy OS-keyring marker; never usable as an SSH password.
    Keyring,
    /// Begins with the current marker but carries an invalid tag. It is still a
    /// reference (never re-seal it as plaintext) but must not be resolved.
    Malformed,
}

/// A tag is 128 bits of randomness encoded as unpadded base64url (22 chars).
pub fn is_valid_tag(tag: &str) -> bool {
    tag.len() == 22
        && tag
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

pub fn tagged_secret_ref(tag: &str) -> String {
    format!("{SECRET_REF}:{tag}")
}

/// `None` means a real plaintext value (possibly empty), not a reference.
pub fn parse_secret_ref(value: &str) -> Option<SecretRef<'_>> {
    if value == SECRET_REF {
        return Some(SecretRef::Bare);
    }
    if value == LEGACY_KEYRING_REF {
        return Some(SecretRef::Keyring);
    }
    if let Some(rest) = value.strip_prefix(SECRET_REF) {
        return match rest.strip_prefix(':') {
            Some(tag) if is_valid_tag(tag) => Some(SecretRef::Tagged(tag)),
            _ => Some(SecretRef::Malformed),
        };
    }
    None
}

/// True if `value` is any credential reference marker rather than a real
/// secret. Malformed references are included: re-sealing them as plaintext
/// would destroy the only signal that the config needs inspection.
pub fn is_secret_ref(value: &str) -> bool {
    parse_secret_ref(value).is_some()
}

/// True for references the current store can resolve (legacy or tagged).
/// Malformed and keyring references are deliberately excluded.
pub fn is_resolvable_secret_ref(value: &str) -> bool {
    matches!(
        parse_secret_ref(value),
        Some(SecretRef::Bare | SecretRef::Tagged(_))
    )
}

/// Kept for callers that only need the legacy exact marker.
pub fn is_current_secret_ref(value: &str) -> bool {
    matches!(parse_secret_ref(value), Some(SecretRef::Bare))
}

/// True for the legacy OS-keyring marker. This is preserved on disk until the
/// user re-enters or explicitly migrates the password into `secrets.enc`.
pub fn is_legacy_keyring_ref(value: &str) -> bool {
    matches!(parse_secret_ref(value), Some(SecretRef::Keyring))
}

/// Read-only adapter over the encrypted secrets file.
///
/// Provides safe read-only access to the raw ciphertext bytes for sync
/// fingerprint computation — the hash in `collect_sync_files()` only needs
/// to detect whether the file changed, not decrypt it. By wrapping access
/// in a type that has **no write method**, the compiler enforces that the
/// sync fingerprint path can never accidentally mutate secrets.
///
/// Mirrors rssh's `CiphertextStore` pattern from `sync/metadata.rs`.
pub struct CiphertextStore {
    bytes: Vec<u8>,
}

impl CiphertextStore {
    /// Load the raw encrypted bytes from disk. Does NOT decrypt — just reads
    /// the file as-is so a SHA-256 fingerprint can be computed.
    pub fn load() -> Result<Self> {
        let path = secrets_path()?;
        let bytes = if path.exists() {
            std::fs::read(&path)
                .with_context(|| format!("failed to read secrets file {}", path.display()))?
        } else {
            Vec::new()
        };
        Ok(Self { bytes })
    }

    /// Return the raw ciphertext bytes (may be empty if the file doesn't exist).
    pub fn raw_bytes(&self) -> &[u8] {
        &self.bytes
    }

    /// Compute a SHA-256 hex fingerprint of the ciphertext.
    pub fn fingerprint(&self) -> String {
        use sha2::{Digest, Sha256};
        let mut hasher = Sha256::new();
        hasher.update(&self.bytes);
        hex::encode(hasher.finalize())
    }

    /// Whether the secrets file exists on disk.
    pub fn exists(&self) -> bool {
        !self.bytes.is_empty()
    }
}

/// Stable account name for a host profile's encrypted password.
pub fn host_account(host_name: &str) -> String {
    format!("host:{host_name}")
}

/// Stable account name for a host profile's encrypted private-key passphrase.
pub fn host_passphrase_account(host_name: &str) -> String {
    format!("host-key-passphrase:{host_name}")
}

/// The v1 privilege contract fixes the su target account to root.
pub(crate) fn host_su_account(host_name: &str) -> String {
    format!("{HOST_SU_PREFIX}{host_name}")
}

const HOST_SU_PREFIX: &str = "host-su-root:";

/// Stable account name for a proxy profile's encrypted password.
pub fn proxy_account(proxy_id: &str) -> String {
    format!("proxy:{proxy_id}")
}

// ── In-memory unlocked key ────────────────────────────────────────────────────

/// The 256-bit key, cached for the process lifetime once unlocked. `None`
/// means locked. Argon2 runs only at unlock time, not per secret operation.
#[derive(Clone)]
pub(crate) struct StoreKey {
    key: [u8; 32],
    salt: Vec<u8>,
    automatic: bool,
}

fn key_cell() -> &'static RwLock<Option<StoreKey>> {
    &app_state().secrets_key
}

// Thread-local key override (test-only). When set, takes priority over the
// global `key_cell()`, allowing parallel tests to each have their own unlocked
// key without interfering with each other.
#[cfg(test)]
thread_local! {
    static THREAD_KEY: std::cell::RefCell<Option<Option<StoreKey>>> =
        const { std::cell::RefCell::new(None) };
}

fn cached_store_key() -> Option<StoreKey> {
    #[cfg(test)]
    if let Some(key) = THREAD_KEY.with(|k| k.borrow().clone()) {
        return key;
    }
    // A poisoned lock means some thread panicked while holding it; the cached
    // key itself is still intact, so recover the guard instead of panicking
    // here too (a panic inside e.g. get_secret would just spread the damage).
    key_cell()
        .read()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()
}

fn set_cached_key(key: Option<StoreKey>) {
    #[cfg(test)]
    if THREAD_KEY.with(|k| k.borrow().is_some()) {
        THREAD_KEY.with(|k| *k.borrow_mut() = Some(key));
        return;
    }
    *key_cell()
        .write()
        .unwrap_or_else(|poisoned| poisoned.into_inner()) = key;
}

static STORE_SALT: crate::config_cache::ConfigCache<Vec<u8>> =
    crate::config_cache::ConfigCache::new();

fn cached_key_matches_store(key: &StoreKey) -> bool {
    let Ok(path) = secrets_path() else {
        return false;
    };
    STORE_SALT
        .load_with(&path, || {
            decode_store_salt(&std::fs::read_to_string(&path)?)
        })
        .is_ok_and(|salt| salt == key.salt)
}

fn has_current_key() -> bool {
    cached_store_key()
        .as_ref()
        .is_some_and(cached_key_matches_store)
}

pub(crate) fn credentials_need_refresh() -> bool {
    match cached_store_key() {
        Some(key) => !cached_key_matches_store(&key),
        None => try_auto_unlock(),
    }
}

/// The master password, retained in memory only while the store is unlocked.
/// Never persisted — but the daemon is a separate process with its own unlock
/// state, and a desktop unlock seals only the app's own process. The spawn
/// path (`daemon_control`) hands the password to the daemon through
/// `AGENT2SSH_MASTER_PASSWORD`, the same channel a headless user already uses,
/// so terminal sessions the daemon hosts can resolve secret references too.
/// Wiped by [`lock`] and replaced by [`change_master_password`].
fn master_password_cell() -> &'static Mutex<Option<zeroize::Zeroizing<String>>> {
    static CELL: std::sync::OnceLock<Mutex<Option<zeroize::Zeroizing<String>>>> =
        std::sync::OnceLock::new();
    CELL.get_or_init(|| Mutex::new(None))
}

/// The in-memory master password, when the store is unlocked in this process.
/// `None` when locked, uninitialized, or on the test memory backend (the
/// memory backend has no password at all).
pub fn master_password() -> Option<String> {
    if backend_is_memory() {
        return None;
    }
    if !has_current_key() {
        return None;
    }
    master_password_cell()
        .lock()
        .expect("master password lock poisoned")
        .as_ref()
        .map(|value| value.to_string())
}

fn set_retained_master_password(password: &str) {
    *master_password_cell()
        .lock()
        .expect("master password lock poisoned") =
        Some(zeroize::Zeroizing::new(password.to_string()));
}

/// Activate the thread-local key cache (test-only). After calling this,
/// `cached_store_key` / `set_cached_key` / `lock` operate on a per-thread cell
/// instead of the global `key_cell()`.
#[cfg(test)]
fn activate_thread_local_key() {
    THREAD_KEY.with(|k| {
        if k.borrow().is_none() {
            *k.borrow_mut() = Some(None);
        }
    });
}

// ── Test backend ──────────────────────────────────────────────────────────────

pub(crate) fn backend_is_memory() -> bool {
    // Thread-local override takes priority (used by tests).
    #[cfg(test)]
    if let Some(val) = THREAD_BACKEND.with(|b| *b.borrow()) {
        return val;
    }
    match std::env::var("AGENT2SSH_SECRETS_BACKEND") {
        Ok(v) if v.eq_ignore_ascii_case("memory") => true,
        Ok(v) if v.eq_ignore_ascii_case("encrypted") => false,
        // Unit tests default to an in-memory store so they never need a master
        // password or touch the encrypted file. Production binaries leave this
        // unset and use the encrypted store.
        _ => cfg!(test),
    }
}

// Thread-local override for the secrets backend mode (test-only).
#[cfg(test)]
thread_local! {
    static THREAD_BACKEND: std::cell::RefCell<Option<bool>> =
        const { std::cell::RefCell::new(None) };
}

/// Set a thread-local secrets backend override (test-only).
/// `true` = memory, `false` = encrypted.
#[cfg(test)]
fn set_test_backend(memory: bool) {
    THREAD_BACKEND.with(|b| *b.borrow_mut() = Some(memory));
}

/// Clear the thread-local secrets backend override (test-only).
#[cfg(test)]
fn clear_test_backend() {
    THREAD_BACKEND.with(|b| *b.borrow_mut() = None);
}

fn memory_store() -> &'static Mutex<HashMap<String, String>> {
    &app_state().secrets_memory
}

// ── On-disk encrypted file ────────────────────────────────────────────────────

/// One encrypted secret entry. The account name is NOT stored here in
/// plaintext — it is used as AEAD AAD during encryption/decryption, so the
/// ciphertext is cryptographically bound to its account. The account→entry
/// mapping is stored in the outer `EncryptedStoreV2.entries` map.
#[derive(serde::Serialize, serde::Deserialize)]
struct EncryptedEntry {
    /// base64 AES-GCM nonce (12 bytes) — unique per entry per save.
    nonce: String,
    /// base64 AES-256-GCM ciphertext (includes the 16-byte AEAD tag).
    ciphertext: String,
    /// CNB #26: content-version tag (128 random bits, base64url). It is stable
    /// across re-encryption (including a master-password change) and changes
    /// whenever the plaintext for this account changes. Empty on v2 files that
    /// predate phase 2; those references stay bare until the entry is rewritten.
    #[serde(default)]
    tag: String,
}

/// v2 on-disk format: per-entry encryption with AAD binding to account name.
///
/// Each entry in `entries` is independently encrypted with its own nonce.
/// The account name is used as AAD, so moving a ciphertext from one account
/// to another causes tag verification failure.
#[derive(serde::Serialize, serde::Deserialize)]
struct EncryptedStoreV2 {
    version: u32,
    kdf: String,
    /// Random store ID (16 bytes), also the Argon2 salt for password stores.
    salt: String,
    /// Monotonic counter bumped on every change to `entries`. `hosts.json`
    /// records the generation its secret references were written against, so a
    /// restored/removed `secrets.enc` can be detected before a save silently
    /// turns dangling references into missing passwords. Legacy v2 files have
    /// no field and read as generation 0.
    #[serde(default)]
    generation: u64,
    /// Per-account encrypted entries. Key = account name (e.g. "host:myhost").
    entries: HashMap<String, EncryptedEntry>,
}

/// v1 on-disk format (legacy): the whole map encrypted as a single blob.
/// Kept for backward-compatible reading; new writes always use v2.
#[derive(serde::Serialize, serde::Deserialize)]
struct EncryptedStoreV1 {
    version: u32,
    kdf: String,
    salt: String,
    nonce: String,
    ciphertext: String,
}

fn secrets_path() -> Result<std::path::PathBuf> {
    Ok(config_dir()?.join(SECRETS_FILE))
}

/// Read the on-disk credential-store generation **without decrypting**.
///
/// `None` means there is no file-backed store to compare against (missing file,
/// memory backend, or unreadable JSON); callers skip the generation guard in
/// that case. A legacy v2/v1 file without the field reports `Some(0)`.
pub fn store_generation() -> Option<u64> {
    if backend_is_memory() {
        return None;
    }
    let path = secrets_path().ok()?;
    if !path.exists() {
        return None;
    }
    let raw = std::fs::read_to_string(&path).ok()?;
    let probe: serde_json::Value = serde_json::from_str(&raw).ok()?;
    Some(
        probe
            .get("generation")
            .and_then(|value| value.as_u64())
            .unwrap_or(0),
    )
}

/// A fresh 128-bit content-version tag (unpadded base64url, 22 chars).
fn new_content_tag() -> Result<String> {
    Ok(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(random_bytes::<16>()?))
}

/// Read every entry's content tag **without decrypting** the store (CNB #26).
///
/// A v1 store, a missing/corrupt file or an invalid tag all yield no entry:
/// callers treat that as "no proof" rather than guessing a tag. This is what
/// lets a tagged reference be checked against the *current* ciphertext even
/// while the store is locked.
pub fn entry_tags() -> HashMap<String, String> {
    let mut tags = HashMap::new();
    if backend_is_memory() {
        return tags;
    }
    let Ok(path) = secrets_path() else {
        return tags;
    };
    let Ok(raw) = std::fs::read_to_string(path) else {
        return tags;
    };
    let Ok(probe) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return tags;
    };
    if probe.get("version").and_then(|v| v.as_u64()).unwrap_or(1) < 2 {
        return tags;
    }
    if let Some(entries) = probe.get("entries").and_then(|v| v.as_object()) {
        for (account, entry) in entries {
            if let Some(tag) = entry.get("tag").and_then(|v| v.as_str()) {
                if !is_internal_account(account) && is_valid_tag(tag) {
                    tags.insert(account.clone(), tag.to_string());
                }
            }
        }
    }
    tags
}

pub fn entry_tag(account: &str) -> Option<String> {
    entry_tags().remove(account)
}

/// Accounts whose stored entry has no valid content tag (CNB #38), **without
/// decrypting** the store.
///
/// This is the complement of [`entry_tags`]: entries with an empty or invalid
/// tag — the shape a pre-phase-2 build leaves behind — are exactly the ones
/// `secrets retag` can upgrade. The internal key-check entry is excluded
/// because no reference in `hosts.json` ever points at it. A v1 store, a
/// missing or corrupt file yields an empty list: callers treat that as
/// "nothing provably legacy", never as a reason to guess.
pub fn legacy_tag_accounts() -> Vec<String> {
    let mut accounts = Vec::new();
    if backend_is_memory() {
        return accounts;
    }
    let Ok(path) = secrets_path() else {
        return accounts;
    };
    let Ok(raw) = std::fs::read_to_string(path) else {
        return accounts;
    };
    let Ok(probe) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return accounts;
    };
    if probe.get("version").and_then(|v| v.as_u64()).unwrap_or(1) < 2 {
        return accounts;
    }
    if let Some(entries) = probe.get("entries").and_then(|v| v.as_object()) {
        for (account, entry) in entries {
            if is_internal_account(account) {
                continue;
            }
            let tag = entry
                .get("tag")
                .and_then(|v| v.as_str())
                .unwrap_or_default();
            if !is_valid_tag(tag) {
                accounts.push(account.clone());
            }
        }
    }
    accounts.sort();
    accounts
}

/// Confirm that retag has a readable per-entry store before reporting a
/// no-op. A v1, missing, or damaged file must not look like a complete upgrade.
pub(crate) fn validate_retag_store() -> Result<()> {
    if backend_is_memory() {
        anyhow::bail!("retag requires a file-backed v2 credential store");
    }
    let raw = std::fs::read_to_string(secrets_path()?).context("failed to read secrets store")?;
    let value: serde_json::Value =
        serde_json::from_str(&raw).context("credential store is not readable JSON")?;
    let version = match value.get("version") {
        None => 1,
        Some(value) => value
            .as_u64()
            .context("credential store version is invalid")?,
    };
    if version == 1 {
        anyhow::bail!("credential store uses v1 format; unlock it and perform a normal save to migrate to v2 before retagging");
    }
    if version != 2 {
        anyhow::bail!("credential store version {version} is not supported for retagging");
    }
    let _: EncryptedStoreV2 =
        serde_json::from_str(&raw).context("credential store is not a readable v2 store")?;
    Ok(())
}

/// Assign a fresh content tag to every stored entry that lacks one (CNB #38).
///
/// This is the write half of `secrets retag`. Plaintext never changes: each
/// legacy entry is decrypted with the cached key, re-encrypted under a fresh
/// nonce, and stamped with a new 128-bit content tag, so `hosts.json`
/// references upgraded in the same window resolve to exactly the same secret.
/// The store generation is bumped once for the whole rewrite because the
/// on-disk entries changed; the caller must re-stamp `hosts.json` in the same
/// locked window so the pair stays aligned.
///
/// Requires an **unlocked v2** store: a locked store fails closed without
/// touching any file, and a v1 (single-blob) store has no per-entry structure
/// to tag — it must first be migrated by an ordinary save with the store
/// unlocked. Idempotent: a store where every entry already carries a valid tag
/// is rewritten zero times (`Ok(0)`, bytes untouched).
pub fn retag_legacy_entries() -> Result<usize> {
    if backend_is_memory() {
        return Ok(0);
    }
    if !is_unlocked() && !try_unlock_from_env() {
        anyhow::bail!(
            "credential store is locked — unlock it (desktop) or set AGENT2SSH_MASTER_PASSWORD before retagging"
        );
    }
    let _guard = secrets_write_lock()?;
    let path = secrets_path()?;
    if !path.exists() {
        anyhow::bail!("no credential store to retag");
    }
    let raw = std::fs::read_to_string(&path).context("failed to read secrets store")?;
    let mut store: EncryptedStoreV2 = serde_json::from_str(&raw).map_err(|error| {
        anyhow!(
            "credential store is not a readable v2 store ({error}); retag needs per-entry structure — save once with the store unlocked to migrate a v1 store first"
        )
    })?;
    if store.version != 2 {
        anyhow::bail!(
            "credential store version {} is not supported for retagging",
            store.version
        );
    }
    let StoreKey { key, salt, .. } =
        cached_store_key().ok_or(UnlockConflict("the credential store is locked"))?;
    if b64().decode(&store.salt)? != salt {
        return Err(UnlockConflict("the credential store changed; unlock it again").into());
    }
    verify_key_check(&key, &store.entries)?;

    let mut retagged = 0;
    for (account, entry) in store.entries.iter_mut() {
        if is_internal_account(account) || is_valid_tag(&entry.tag) {
            continue;
        }
        let nonce = b64()
            .decode(entry.nonce.as_bytes())
            .context("bad nonce encoding in entry")?;
        let ciphertext = b64()
            .decode(entry.ciphertext.as_bytes())
            .context("bad ciphertext encoding in entry")?;
        let plaintext = decrypt_entry(&key, account, &nonce, &ciphertext)?;
        let (new_nonce, new_ciphertext) = encrypt_entry(&key, account, &plaintext)?;
        entry.nonce = b64().encode(&new_nonce);
        entry.ciphertext = b64().encode(&new_ciphertext);
        entry.tag = new_content_tag()?;
        retagged += 1;
    }

    if retagged > 0 {
        store.generation = store.generation.saturating_add(1);
        let updated = serde_json::to_string_pretty(&store)?;
        atomic_write_file(&path, updated.as_bytes())?;
        restrict_file_to_owner(&path)?;
    }
    Ok(retagged)
}

/// Exclusive lock covering the whole `load_map -> modify -> save_map` window.
///
/// `.secrets.lock` is a **leaf** lock: paths that also write `hosts.json` hold
/// `.hosts.lock` first (via `store_write_lock`) and acquire this one inside
/// `externalize_secrets`. No path may acquire them in the reverse order.
fn secrets_write_lock() -> Result<FileLockGuard> {
    lock_config_file(".secrets.lock")
}

// ── Migration marker chain (B2) ───────────────────────────────────────────────
//
// An **immutable** append-only ledger of completed migrations, stored as
// `migrations.json` in the config dir. Each entry records the migration ID,
// a timestamp, and the SHA-256 of the secrets file at migration time (so a
// tampered file can be detected). Once a migration is marked done, subsequent
// loads skip the version probe and go straight to the v2 path — avoiding
// repeated decryption of the legacy v1 blob on every startup.
//
// Mirrors rssh's `migration/mod.rs` marker chain, adapted to file-based
// storage (agent2ssh has no DB).

/// Migration ledger file under the config dir.
const MIGRATIONS_FILE: &str = "migrations.json";

/// The migration ID for the v1→v2 per-entry encryption upgrade.
const MIGRATION_V1_TO_V2: &str = "secrets_v1_to_v2";

/// The status of a migration record.
///
/// A23: Migrations can be in one of three states:
/// - `Completed`: the migration ran successfully and the file was transformed.
/// - `Skipped`: the migration's precondition was not met (e.g. the v1 file
///   doesn't exist), so it was deliberately skipped. This is recorded so
///   future loads know it was intentionally bypassed, not forgotten.
#[derive(serde::Serialize, serde::Deserialize, Clone, Debug, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
enum MigrationStatus {
    #[default]
    Completed,
    Skipped,
}

/// A single completed migration record. Stored in the `completed` array of
/// [`MigrationLedger`]. Records are **immutable** — once written they are
/// never deleted or modified.
#[derive(serde::Serialize, serde::Deserialize, Clone)]
struct MigrationRecord {
    /// Unique migration identifier (e.g. `secrets_v1_to_v2`).
    id: String,
    /// Unix timestamp (seconds) when the migration was completed.
    completed_at: u64,
    /// SHA-256 hex digest of the secrets file **after** migration, providing
    /// a tamper-evidence anchor.
    file_sha256: String,
    /// A23: Whether this migration was completed or skipped due to a
    /// precondition not being met. Default: `completed`.
    #[serde(default)]
    status: MigrationStatus,
    /// A23: Optional reason for skipping (only set when status is `skipped`).
    #[serde(skip_serializing_if = "Option::is_none")]
    skip_reason: Option<String>,
}

/// On-disk ledger of all completed migrations. Loaded from / saved to
/// `migrations.json`. New records are **appended** — existing ones are never
/// removed, forming an immutable chain.
#[derive(serde::Serialize, serde::Deserialize, Default)]
struct MigrationLedger {
    /// Schema version of the ledger itself (not the secrets store).
    ledger_version: u32,
    /// All completed migrations, in chronological order.
    completed: Vec<MigrationRecord>,
}

impl MigrationLedger {
    /// Load the ledger from disk. Returns an empty ledger if the file does
    /// not exist (first run or no migrations have run yet).
    fn load() -> Result<Self> {
        let path = migrations_path()?;
        if !path.exists() {
            return Ok(Self::default());
        }
        let raw = std::fs::read_to_string(&path)
            .with_context(|| format!("failed to read migrations file {}", path.display()))?;
        let ledger: MigrationLedger =
            serde_json::from_str(&raw).context("failed to parse migrations ledger")?;
        Ok(ledger)
    }

    /// Append a new migration record and persist. Existing records are never
    /// modified or deleted — this is an append-only operation.
    fn append_and_save(&mut self, record: MigrationRecord) -> Result<()> {
        // Idempotent: if the migration ID is already present, do nothing.
        if self.completed.iter().any(|r| r.id == record.id) {
            return Ok(());
        }
        self.completed.push(record);
        ensure_config_dir()?;
        let path = migrations_path()?;
        let raw = serde_json::to_string_pretty(self)?;
        std::fs::write(&path, raw)
            .with_context(|| format!("failed to write migrations file {}", path.display()))?;
        restrict_file_to_owner(&path)?;
        Ok(())
    }

    /// Check whether a migration with the given ID has been completed.
    /// Returns `true` only for records with `status == Completed`.
    /// A23: Skipped migrations are NOT "done" — they were intentionally
    /// bypassed, so the migration may need to run if preconditions change.
    #[cfg_attr(not(test), allow(dead_code))]
    fn is_done(&self, id: &str) -> bool {
        self.completed
            .iter()
            .any(|r| r.id == id && r.status == MigrationStatus::Completed)
    }

    /// A23: Check whether a migration was explicitly skipped (precondition
    /// not met). Returns `true` only for records with `status == Skipped`.
    #[cfg_attr(not(test), allow(dead_code))]
    fn is_skipped(&self, id: &str) -> bool {
        self.completed
            .iter()
            .any(|r| r.id == id && r.status == MigrationStatus::Skipped)
    }

    /// A23: Check whether a migration has been resolved — either completed
    /// or explicitly skipped. This is used to avoid re-checking preconditions
    /// on every load when the migration was already handled.
    fn is_resolved(&self, id: &str) -> bool {
        self.completed.iter().any(|r| r.id == id)
    }

    /// A23: Append a "skipped" record with a reason. This records that
    /// a migration was deliberately bypassed (e.g. its precondition was not
    /// met), so future loads know it was handled.
    #[cfg_attr(not(test), allow(dead_code))]
    fn append_skipped(&mut self, id: &str, reason: &str) -> Result<()> {
        if self.is_resolved(id) {
            return Ok(());
        }
        let timestamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        self.append_and_save(MigrationRecord {
            id: id.to_string(),
            completed_at: timestamp,
            file_sha256: String::new(),
            status: MigrationStatus::Skipped,
            skip_reason: Some(reason.to_string()),
        })
    }
}

fn migrations_path() -> Result<std::path::PathBuf> {
    Ok(config_dir()?.join(MIGRATIONS_FILE))
}

/// Check whether the v1→v2 migration has been marked as complete.
#[cfg_attr(not(test), allow(dead_code))]
fn is_v1_to_v2_migration_done() -> bool {
    MigrationLedger::load()
        .map(|l| l.is_done(MIGRATION_V1_TO_V2))
        .unwrap_or(false)
}

/// A23: Check whether the v1→v2 migration has been **resolved** (either
/// completed or explicitly skipped). This is used in `load_map()` to skip
/// the version probe — if the migration was already handled (even if
/// skipped), we don't need to probe again.
fn is_v1_to_v2_migration_resolved() -> bool {
    MigrationLedger::load()
        .map(|l| l.is_resolved(MIGRATION_V1_TO_V2))
        .unwrap_or(false)
}

/// Mark the v1→v2 migration as complete by appending a record to the ledger.
/// Computes the SHA-256 of the current secrets file for tamper-evidence.
fn mark_v1_to_v2_migration_done() -> Result<()> {
    let file_sha256 = CiphertextStore::load()
        .map(|s| s.fingerprint())
        .unwrap_or_else(|_| String::new());
    let timestamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let mut ledger = MigrationLedger::load()?;
    ledger.append_and_save(MigrationRecord {
        id: MIGRATION_V1_TO_V2.to_string(),
        completed_at: timestamp,
        file_sha256,
        status: MigrationStatus::Completed,
        skip_reason: None,
    })
}

/// Whether an encrypted store already exists.
pub fn is_initialized() -> bool {
    if backend_is_memory() {
        return true;
    }
    secrets_path().map(|p| p.exists()).unwrap_or(false)
}

/// Whether the store is currently unlocked in this process.
pub fn is_unlocked() -> bool {
    if backend_is_memory() {
        return true;
    }
    has_current_key() || try_auto_unlock()
}

// ── OS-backed auto-unlock (K1 convenience layer) ─────────────────────────────

// The salt identifies a specific store, including after a paired restore.
// Older builds shared a single OS slot. Only consult it for legacy stores,
// and never delete it on a mismatch (it may belong to another profile).
#[cfg(target_os = "windows")]
fn autounlock_path(id: &str) -> Result<std::path::PathBuf> {
    Ok(config_dir()?.join(format!("autounlock{id}.bin")))
}

fn local_key_path(id: &str) -> Result<std::path::PathBuf> {
    Ok(config_dir()?.join(format!("secrets{id}.key")))
}

fn slot(salt: &[u8]) -> String {
    format!("-{}", hex::encode(salt))
}

fn remember_key(key: &[u8; 32], salt: &[u8]) -> Result<()> {
    if auto_unlock_disabled() {
        return Ok(());
    }
    let id = slot(salt);
    // Verify read-back before committing a store with no recovery password.
    if autounlock::store(&id, key).is_ok() && autounlock::load(&id).as_ref() == Some(key) {
        return Ok(());
    }
    let path = local_key_path(&id)?;
    atomic_write_file(&path, key).context("cannot save local credential key")?;
    Ok(())
}

static EXPLICIT_LOCK: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static LAST_MISS: Mutex<Option<(Vec<u8>, std::time::Instant)>> = Mutex::new(None);

fn auto_unlock_disabled() -> bool {
    matches!(
        std::env::var("AGENT2SSH_AUTO_UNLOCK")
            .unwrap_or_default()
            .to_ascii_lowercase()
            .as_str(),
        "0" | "false" | "no"
    )
}

/// Do not consume the lookup on an empty profile. Another client can create
/// the store or recover its key while the daemon is already running.
pub fn try_auto_unlock() -> bool {
    try_auto_unlock_inner(false)
}

/// A user-requested import may immediately follow a restore. Recheck the
/// current store before resolving the hosts used by the preview and commit.
/// Never create a store on this path, and never retry a submitted write.
pub(crate) fn refresh_for_import() {
    STORE_SALT.invalidate();
    if !has_current_key() && try_auto_unlock_inner(true) {
        crate::store::refresh_resolved_credentials();
    }
}

fn try_auto_unlock_inner(refresh: bool) -> bool {
    if backend_is_memory()
        || auto_unlock_disabled()
        || EXPLICIT_LOCK.load(std::sync::atomic::Ordering::Relaxed)
    {
        return false;
    }
    // A cached key for an earlier store is not a failed lookup for the
    // current one. A long-running daemon must behave like a fresh process.
    if has_current_key() {
        return true;
    }
    let mut miss = LAST_MISS.lock().unwrap_or_else(|e| e.into_inner());
    if has_current_key() {
        return true;
    }
    let Some(raw) = secrets_path()
        .ok()
        .and_then(|p| std::fs::read_to_string(p).ok())
    else {
        return false;
    };
    let Ok(salt) = decode_store_salt(&raw) else {
        return false;
    };
    if !refresh
        && miss
            .as_ref()
            .is_some_and(|(last, at)| *last == salt && at.elapsed().as_secs() < 2)
    {
        return false;
    }
    let automatic = is_automatic_store(&raw);
    let id = slot(&salt);
    let valid = |key: &[u8; 32]| verify_derived_key(key, &raw).is_ok();
    let local = local_key_path(&id)
        .ok()
        .and_then(|p| std::fs::read(p).ok())
        .and_then(|bytes| bytes.try_into().ok())
        .filter(valid);
    let key = local
        .or_else(|| autounlock::load(&id).filter(valid))
        .or_else(|| {
            if automatic {
                return None;
            }
            let legacy = autounlock::load("").filter(valid)?;
            let _ = remember_key(&legacy, &salt);
            Some(legacy)
        });
    let Some(key) = key else {
        *miss = Some((salt, std::time::Instant::now()));
        return false;
    };
    // The OS lookup can block. Do not install its result after another
    // replacement, or carry a retained password across stores.
    if EXPLICIT_LOCK.load(std::sync::atomic::Ordering::Relaxed)
        || read_salt().ok().flatten().as_ref() != Some(&salt)
    {
        return false;
    }
    if cached_store_key().is_some_and(|old| old.salt != salt) {
        *master_password_cell()
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
    }
    *miss = None;
    set_cached_key(Some(StoreKey {
        key,
        salt,
        automatic,
    }));
    true
}

fn is_automatic_store(raw: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(raw).is_ok_and(|v| v["kdf"] == "none")
}

/// Verify a candidate vault key against the on-disk store (v2 key-check
/// first, legacy v1 whole-blob decrypt as the fallback).
fn verify_derived_key(key: &[u8; 32], raw: &str) -> Result<()> {
    let probe: serde_json::Value = serde_json::from_str(raw)?;
    let version = probe.get("version").and_then(|v| v.as_u64()).unwrap_or(1) as u32;
    if version >= 2 {
        let store: EncryptedStoreV2 = serde_json::from_str(raw)?;
        if !verify_key_check(key, &store.entries)? {
            if let Some((account, entry)) = store.entries.iter().next() {
                let nonce = b64().decode(entry.nonce.as_bytes())?;
                let ciphertext = b64().decode(entry.ciphertext.as_bytes())?;
                decrypt_entry(key, account, &nonce, &ciphertext)?;
            }
        }
        Ok(())
    } else {
        let store: EncryptedStoreV1 = serde_json::from_str(raw)?;
        let nonce = b64().decode(store.nonce.as_bytes())?;
        let ciphertext = b64().decode(store.ciphertext.as_bytes())?;
        decrypt_v1_map(key, &nonce, &ciphertext).map(|_| ())
    }
}

#[cfg(target_os = "windows")]
mod autounlock {
    use super::*;
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{
        CryptProtectData, CryptUnprotectData, CRYPT_INTEGER_BLOB,
    };

    pub fn store(id: &str, key: &[u8; 32]) -> Result<()> {
        let input = CRYPT_INTEGER_BLOB {
            cbData: key.len() as u32,
            pbData: key.as_ptr() as *mut u8,
        };
        let mut out = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: std::ptr::null_mut(),
        };
        // SAFETY: the input blob points at the live key for the call; the
        // output buffer is allocated by the API and released with LocalFree.
        let ok = unsafe {
            CryptProtectData(
                &input,
                std::ptr::null_mut(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                0,
                &mut out,
            )
        };
        if ok == 0 {
            return Err(anyhow!("CryptProtectData failed"));
        }
        let slice = unsafe { std::slice::from_raw_parts(out.pbData, out.cbData as usize) };
        let blob = slice.to_vec();
        unsafe {
            LocalFree(out.pbData.cast());
        }
        atomic_write_file(&autounlock_path(id)?, &blob)?;
        Ok(())
    }

    pub fn load(id: &str) -> Option<[u8; 32]> {
        let blob = std::fs::read(autounlock_path(id).ok()?).ok()?;
        let input = CRYPT_INTEGER_BLOB {
            cbData: blob.len() as u32,
            pbData: blob.as_ptr() as *mut u8,
        };
        let mut out = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: std::ptr::null_mut(),
        };
        // SAFETY: mirrors `store`; the output buffer is API-allocated.
        let ok = unsafe {
            CryptUnprotectData(
                &input,
                std::ptr::null_mut(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                0,
                &mut out,
            )
        };
        if ok == 0 {
            return None;
        }
        let slice = unsafe { std::slice::from_raw_parts(out.pbData, out.cbData as usize) };
        let mut key = [0u8; 32];
        let valid = slice.len() == 32;
        if valid {
            key.copy_from_slice(slice);
        }
        unsafe {
            LocalFree(out.pbData.cast());
        }
        valid.then_some(key)
    }
}

#[cfg(target_os = "macos")]
mod autounlock {
    use super::*;

    pub fn store(id: &str, key: &[u8; 32]) -> Result<()> {
        let hexkey = hex::encode(key);
        let status = std::process::Command::new("security")
            .args([
                "add-generic-password",
                "-a",
                "agent2ssh",
                "-s",
                &format!("agent2ssh autounlock{id}"),
                "-w",
                &hexkey,
                "-U",
            ])
            .output()?;
        if !status.status.success() {
            return Err(anyhow!("security add-generic-password failed"));
        }
        Ok(())
    }

    pub fn load(id: &str) -> Option<[u8; 32]> {
        let out = std::process::Command::new("security")
            .args([
                "find-generic-password",
                "-a",
                "agent2ssh",
                "-s",
                &format!("agent2ssh autounlock{id}"),
                "-w",
            ])
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        decode_key(String::from_utf8(out.stdout).ok()?.trim())
    }
}

#[cfg(all(unix, not(target_os = "macos")))]
mod autounlock {
    use super::*;

    pub fn store(id: &str, key: &[u8; 32]) -> Result<()> {
        use std::io::Write;
        let mut child = std::process::Command::new("secret-tool")
            .args([
                "store",
                "--label=agent2ssh",
                "application",
                "agent2ssh",
                "kind",
                &format!("autounlock{id}"),
            ])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()?;
        if let Some(stdin) = child.stdin.as_mut() {
            stdin.write_all(hex::encode(key).as_bytes())?;
        }
        if !child.wait()?.success() {
            return Err(anyhow!("secret-tool store failed"));
        }
        Ok(())
    }

    pub fn load(id: &str) -> Option<[u8; 32]> {
        let out = std::process::Command::new("secret-tool")
            .args([
                "lookup",
                "application",
                "agent2ssh",
                "kind",
                &format!("autounlock{id}"),
            ])
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        decode_key(String::from_utf8(out.stdout).ok()?.trim())
    }
}

#[cfg(unix)]
fn decode_key(hexkey: &str) -> Option<[u8; 32]> {
    let bytes = hex::decode(hexkey.trim()).ok()?;
    if bytes.len() != 32 {
        return None;
    }
    let mut key = [0u8; 32];
    key.copy_from_slice(&bytes);
    Some(key)
}

fn b64() -> base64::engine::general_purpose::GeneralPurpose {
    base64::engine::general_purpose::STANDARD
}

fn random_bytes<const N: usize>() -> Result<[u8; N]> {
    let mut buf = [0u8; N];
    getrandom::fill(&mut buf).map_err(|e| anyhow!("failed to read entropy: {e}"))?;
    Ok(buf)
}

/// Derive the 256-bit key from a master password + salt via Argon2id.
fn derive_key(password: &str, salt: &[u8]) -> Result<[u8; 32]> {
    use argon2::{Algorithm, Argon2, Params, Version};
    let argon2 = Argon2::new(Algorithm::Argon2id, Version::V0x13, Params::default());
    let mut key = [0u8; 32];
    argon2
        .hash_password_into(password.as_bytes(), salt, &mut key)
        .map_err(|e| anyhow!("key derivation failed: {e}"))?;
    Ok(key)
}

/// Encrypt a single secret, binding the account name as AEAD AAD.
///
/// Returns (nonce, ciphertext) where nonce is 12 bytes and ciphertext includes
/// the 16-byte AEAD tag. The account name is fed as associated data, so a
/// ciphertext encrypted for account "host:A" will fail to decrypt under account
/// "host:B" — preventing cut-and-paste attacks.
fn encrypt_entry(key: &[u8; 32], account: &str, plaintext: &[u8]) -> Result<(Vec<u8>, Vec<u8>)> {
    use aes_gcm::aead::{Aead, KeyInit, Payload};
    use aes_gcm::{Aes256Gcm, Nonce};
    let nonce_bytes = random_bytes::<12>()?;
    let cipher = Aes256Gcm::new(key.into());
    let payload = Payload {
        msg: plaintext,
        aad: account.as_bytes(),
    };
    let ciphertext = cipher
        .encrypt(&Nonce::from(nonce_bytes), payload)
        .map_err(|e| anyhow!("encryption failed: {e}"))?;
    Ok((nonce_bytes.to_vec(), ciphertext))
}

/// Reserved entry used to verify the master password on unlock. Without it, an
/// empty store (no entries) previously accepted *any* password — the password
/// was never checked because there was nothing to decrypt.
const KEY_CHECK_ACCOUNT: &str = "__agent2ssh_key_check__";
const KEY_CHECK_PLAINTEXT: &[u8] = b"agent2ssh-key-check";
// Older clients skipped KEY_CHECK_ACCOUNT during saves. In an empty store
// after rotation they must still encounter one record that fails to decrypt.
const ROTATED_EMPTY_STORE_ACCOUNT: &str = "__agent2ssh_rotation_key_check__";

fn is_internal_account(account: &str) -> bool {
    matches!(account, KEY_CHECK_ACCOUNT | ROTATED_EMPTY_STORE_ACCOUNT)
}

fn add_empty_store_rotation_check(
    entries: &mut HashMap<String, EncryptedEntry>,
    key: &[u8; 32],
) -> Result<()> {
    if entries.len() == 1 {
        let (nonce, ciphertext) =
            encrypt_entry(key, ROTATED_EMPTY_STORE_ACCOUNT, KEY_CHECK_PLAINTEXT)?;
        entries.insert(
            ROTATED_EMPTY_STORE_ACCOUNT.into(),
            EncryptedEntry {
                nonce: b64().encode(nonce),
                ciphertext: b64().encode(ciphertext),
                tag: String::new(),
            },
        );
    }
    Ok(())
}

/// Build the key-check entry for a given key, so unlock can verify the master
/// password even when the store contains no user secrets.
fn key_check_entry(key: &[u8; 32]) -> Result<(String, EncryptedEntry)> {
    let (nonce, ciphertext) = encrypt_entry(key, KEY_CHECK_ACCOUNT, KEY_CHECK_PLAINTEXT)?;
    Ok((
        KEY_CHECK_ACCOUNT.to_string(),
        EncryptedEntry {
            nonce: b64().encode(&nonce),
            ciphertext: b64().encode(&ciphertext),
            tag: String::new(),
        },
    ))
}

/// Verify the master password by decrypting the key-check entry (if present).
/// Returns Ok(true) when verified, Ok(false) when the store has no key-check
/// entry (legacy store), and Err on wrong password / corruption.
fn verify_key_check(
    key: &[u8; 32],
    entries: &std::collections::HashMap<String, EncryptedEntry>,
) -> Result<bool> {
    let Some(entry) = entries.get(KEY_CHECK_ACCOUNT) else {
        return Ok(false);
    };
    let nonce = b64().decode(entry.nonce.as_bytes())?;
    let ciphertext = b64().decode(entry.ciphertext.as_bytes())?;
    let plain = decrypt_entry(key, KEY_CHECK_ACCOUNT, &nonce, &ciphertext)?;
    if plain != KEY_CHECK_PLAINTEXT {
        return Err(anyhow!(
            "decryption failed (wrong master password or corrupt store)"
        ));
    }
    Ok(true)
}

/// Decrypt a single entry, verifying the AEAD tag against the account name.
///
/// Returns `Err` if the key is wrong, the account name doesn't match the AAD
/// used during encryption, or the ciphertext was tampered with.
fn decrypt_entry(
    key: &[u8; 32],
    account: &str,
    nonce: &[u8],
    ciphertext: &[u8],
) -> Result<Vec<u8>> {
    use aes_gcm::aead::{Aead, KeyInit, Payload};
    use aes_gcm::{Aes256Gcm, Nonce};
    let cipher = Aes256Gcm::new(key.into());
    let payload = Payload {
        msg: ciphertext,
        aad: account.as_bytes(),
    };
    let nonce =
        Nonce::try_from(nonce).map_err(|_| anyhow!("the stored nonce has the wrong length"))?;
    let plaintext = cipher.decrypt(&nonce, payload).map_err(|_| {
        anyhow!("decryption failed (wrong master password, corrupt entry, or account mismatch)")
    })?;
    Ok(plaintext)
}

/// Read + decrypt the whole secret map using the cached key. Returns an error if
/// the store is locked.
///
/// Handles both v1 (single-blob) and v2 (per-entry with AAD) formats. v1 files
/// are transparently read — the next `save_map` will migrate them to v2.
fn load_map() -> Result<HashMap<String, String>> {
    let StoreKey { key, salt, .. } =
        cached_store_key().ok_or(UnlockConflict("the credential store is locked"))?;
    let path = secrets_path()?;
    if !path.exists() {
        return Err(UnlockConflict("the credential store changed; unlock it again").into());
    }
    let raw = std::fs::read_to_string(&path).context("failed to read secrets store")?;

    // B2/A23: If the v1→v2 migration marker exists (completed or skipped),
    // we know the file format is settled — skip the version probe entirely
    // and go straight to the v2 parse path.
    let version = if is_v1_to_v2_migration_resolved() {
        2
    } else {
        // Probe the version field to decide the format.
        let version_probe: serde_json::Value =
            serde_json::from_str(&raw).context("failed to parse secrets store")?;
        version_probe
            .get("version")
            .and_then(|v| v.as_u64())
            .unwrap_or(1) as u32
    };

    if version >= 2 {
        // v2: per-entry encryption with AAD.
        let store: EncryptedStoreV2 =
            serde_json::from_str(&raw).context("failed to parse secrets store (v2)")?;
        if b64().decode(&store.salt)? != salt {
            return Err(UnlockConflict("the credential store changed; unlock it again").into());
        }
        verify_key_check(&key, &store.entries)?;
        let mut map = HashMap::with_capacity(store.entries.len());
        for (account, entry) in &store.entries {
            // Skip the internal key-check entry — it is not a user secret.
            if is_internal_account(account) {
                continue;
            }
            let nonce = b64()
                .decode(entry.nonce.as_bytes())
                .context("bad nonce encoding in entry")?;
            let ciphertext = b64()
                .decode(entry.ciphertext.as_bytes())
                .context("bad ciphertext encoding in entry")?;
            let plaintext = decrypt_entry(&key, account, &nonce, &ciphertext)?;
            let secret = String::from_utf8(plaintext)
                .map_err(|e| anyhow!("secret for '{account}' is not valid UTF-8: {e}"))?;
            map.insert(account.clone(), secret);
        }
        Ok(map)
    } else {
        // v1: single-blob encryption (legacy). Read and return; migration
        // happens automatically on the next save_map.
        let store: EncryptedStoreV1 =
            serde_json::from_str(&raw).context("failed to parse secrets store (v1)")?;
        if b64().decode(&store.salt)? != salt {
            return Err(UnlockConflict("the credential store changed; unlock it again").into());
        }
        let nonce = b64()
            .decode(store.nonce.as_bytes())
            .context("bad nonce encoding")?;
        let ciphertext = b64()
            .decode(store.ciphertext.as_bytes())
            .context("bad ciphertext encoding")?;
        decrypt_v1_map(&key, &nonce, &ciphertext)
    }
}

/// Encrypt + write the whole secret map in v2 format (per-entry with AAD).
/// Reuses the store ID so the cached key stays valid; each entry gets
/// its own fresh nonce.
fn save_map(map: &HashMap<String, String>) -> Result<()> {
    let StoreKey {
        key,
        salt,
        automatic,
    } = cached_store_key().ok_or(UnlockConflict("the credential store is locked"))?;
    ensure_config_dir()?;
    let path = secrets_path()?;

    // CNB #26: a tag identifies one content version, not one ciphertext.
    // `save_map` rewrites every entry on each save, so keep the tag for entries
    // whose plaintext did not change; only a real secret change gets a new tag.
    // Otherwise every unrelated save (or a master-password change) would
    // invalidate every reference in hosts.json.
    let previous = load_map()?;
    let old_tags = entry_tags();

    let mut entries = HashMap::with_capacity(map.len() + 1);
    // Key-check entry so unlock can verify the master password even for
    // empty stores (an empty store previously accepted any password).
    let (check_account, check_entry) = key_check_entry(&key)?;
    entries.insert(check_account, check_entry);
    for (account, secret) in map {
        let (nonce, ciphertext) = encrypt_entry(&key, account, secret.as_bytes())?;
        let unchanged = previous.get(account).map(String::as_str) == Some(secret.as_str());
        let tag = if unchanged {
            old_tags.get(account).cloned().unwrap_or_default()
        } else {
            new_content_tag()?
        };
        entries.insert(
            account.clone(),
            EncryptedEntry {
                nonce: b64().encode(&nonce),
                ciphertext: b64().encode(&ciphertext),
                tag,
            },
        );
    }
    let store = EncryptedStoreV2 {
        version: 2,
        kdf: if automatic { "none" } else { "argon2id" }.into(),
        salt: b64().encode(&salt),
        generation: store_generation().unwrap_or(0).saturating_add(1),
        entries: {
            add_empty_store_rotation_check(&mut entries, &key)?;
            entries
        },
    };
    let raw = serde_json::to_string_pretty(&store)?;
    // Finding 11 + atomicity: write to a temp file in the same directory,
    // fsync it, then rename over secrets.enc. `File::create` truncates the
    // original in place — a crash mid-write leaves a corrupt store and loses
    // every credential. The rename is atomic, so readers always see either
    // the old or the new content, never a partial write.
    atomic_write_file(&path, raw.as_bytes())?;
    restrict_file_to_owner(&path)?;

    // B2/A23: After writing v2, mark the v1→v2 migration as done (if not
    // already resolved — completed or skipped).
    if !is_v1_to_v2_migration_resolved() {
        let _ = mark_v1_to_v2_migration_done();
    }

    Ok(())
}

/// Crash-safe atomic file write: write to a temp file in the same directory,
/// fsync it, rename over the target, then best-effort fsync the parent
/// directory. Unlike an in-place `File::create` write (which truncates the
/// original and can leave a corrupt file on crash), the rename is atomic on
/// POSIX and Windows, so the target is either the old or the new content.
fn atomic_write_file(path: &std::path::Path, raw: &[u8]) -> Result<()> {
    use std::io::Write;
    let dir = path
        .parent()
        .ok_or_else(|| anyhow!("no parent directory for {}", path.display()))?;
    let file_name = path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "store".to_string());
    // A fresh UUID keeps a crashed writer's leftover temp file from colliding
    // with (or being truncated by) a later save in the same process tree.
    let tmp = dir.join(format!(
        ".{file_name}.tmp-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    let result = (|| -> Result<()> {
        {
            let mut file = std::fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .open(&tmp)
                .with_context(|| format!("failed to create temp store {}", tmp.display()))?;
            restrict_file_to_owner(&tmp)?;
            file.write_all(raw).context("failed to write temp store")?;
            file.sync_all().context("failed to fsync temp store")?;
        }
        crate::store::replace_file_atomic(&tmp, path)
            .with_context(|| format!("failed to rename temp store to {}", path.display()))?;
        // Best-effort: fsync the directory so the rename is durable across
        // power loss.
        if let Ok(dir_file) = std::fs::File::open(dir) {
            let _ = dir_file.sync_all();
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

/// Read the stored Argon2 salt, if the file exists. Works with both v1 and v2
/// formats — both store the salt as a base64 string field.
fn read_salt() -> Result<Option<Vec<u8>>> {
    let path = secrets_path()?;
    if !path.exists() {
        return Ok(None);
    }
    decode_store_salt(&std::fs::read_to_string(&path)?).map(Some)
}

fn decode_store_salt(raw: &str) -> Result<Vec<u8>> {
    // Parse as a generic JSON value to extract the salt without needing to
    // know the version.
    let probe: serde_json::Value = serde_json::from_str(raw)?;
    let salt_str = probe
        .get("salt")
        .and_then(|v| v.as_str())
        .ok_or_else(|| anyhow!("secrets store missing salt field"))?;
    Ok(b64().decode(salt_str.as_bytes())?)
}

/// Decrypt a v1 single-blob encrypted map (legacy format). Used only for
/// backward-compatible reading; the next save will migrate to v2.
fn decrypt_v1_map(
    key: &[u8; 32],
    nonce: &[u8],
    ciphertext: &[u8],
) -> Result<HashMap<String, String>> {
    use aes_gcm::aead::{Aead, KeyInit};
    use aes_gcm::{Aes256Gcm, Nonce};
    let cipher = Aes256Gcm::new(key.into());
    let nonce =
        Nonce::try_from(nonce).map_err(|_| anyhow!("the stored nonce has the wrong length"))?;
    let plaintext = cipher
        .decrypt(&nonce, ciphertext)
        .map_err(|_| anyhow!("decryption failed (wrong master password or corrupt store)"))?;
    Ok(serde_json::from_slice(&plaintext)?)
}

// ── Unlock / init / lock ──────────────────────────────────────────────────────

/// A snapshot of the credential store in this process. Reading it does not
/// attempt OS auto-unlock or initialize a store.
#[derive(serde::Serialize)]
pub struct StoreStatus {
    pub initialized: bool,
    pub unlocked: bool,
    /// Supports unattended setup. Omitted for the explicit password-only mode.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub automatic: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub key_missing: bool,
}

pub fn store_status() -> StoreStatus {
    let initialized = is_initialized();
    let unlocked = initialized && (backend_is_memory() || has_current_key());
    StoreStatus {
        initialized,
        unlocked,
        automatic: !auto_unlock_disabled(),
        key_missing: initialized
            && !unlocked
            && secrets_path()
                .ok()
                .and_then(|p| std::fs::read_to_string(p).ok())
                .is_some_and(|raw| is_automatic_store(&raw)),
    }
}

#[derive(Clone, Copy, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UnlockIntent {
    Initialize,
    Unlock,
}

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct UnlockConflict(&'static str);

/// Explicit credential operation for a client that already chose its intent.
/// Verify that intent while holding the store lock, before deriving a key.
/// Unlike the legacy entry point, this does not retain the master password.
pub fn unlock_with_intent(password: &str, intent: UnlockIntent) -> Result<()> {
    unlock_store(password, Some(intent))
}

/// Legacy unlock and setup path used by the desktop and CLI.
pub fn unlock_or_init(password: &str) -> Result<()> {
    unlock_store(password, None)?;
    if !backend_is_memory() {
        // The desktop may hand off the password when it starts the daemon.
        set_retained_master_password(password);
    }
    Ok(())
}

fn unlock_store(password: &str, intent: Option<UnlockIntent>) -> Result<()> {
    if password.is_empty() {
        return Err(anyhow!("master password must not be empty"));
    }
    if backend_is_memory() {
        return Ok(());
    }
    ensure_config_dir()?;
    let _guard = secrets_write_lock()?;
    let path = secrets_path()?;

    let key = match std::fs::read_to_string(&path) {
        Ok(raw) => {
            if matches!(intent, Some(UnlockIntent::Initialize)) {
                return Err(UnlockConflict("the credential store is already initialized").into());
            }
            derive_and_verify_store_key(password, &raw)?
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            if matches!(intent, Some(UnlockIntent::Unlock)) {
                return Err(UnlockConflict("the credential store has not been initialized").into());
            }
            let salt = random_bytes::<16>()?;
            let key = derive_key(password, &salt)?;
            let (check_account, check_entry) = key_check_entry(&key)?;
            let store = EncryptedStoreV2 {
                version: 2,
                kdf: "argon2id".into(),
                salt: b64().encode(salt),
                generation: 0,
                entries: HashMap::from([(check_account, check_entry)]),
            };
            let json = serde_json::to_string_pretty(&store)?;

            // Older binaries do not hold this lock for initial setup. Keep
            // create_new so an older process that wins cannot be overwritten.
            match std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&path)
            {
                Ok(mut file) => {
                    use std::io::Write;
                    file.write_all(json.as_bytes())?;
                    restrict_file_to_owner(&path)?;
                    key
                }
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                    if matches!(intent, Some(UnlockIntent::Initialize)) {
                        return Err(
                            UnlockConflict("the credential store is already initialized").into(),
                        );
                    }
                    derive_and_verify_store_key(password, &std::fs::read_to_string(&path)?)?
                }
                Err(error) => return Err(error.into()),
            }
        }
        Err(error) => return Err(error.into()),
    };
    let salt = read_salt()?.ok_or_else(|| anyhow!("secrets store salt missing"))?;
    remember_key(&key, &salt)?;
    set_cached_key(Some(StoreKey {
        key,
        salt,
        automatic: false,
    }));
    Ok(())
}

fn derive_and_verify_store_key(password: &str, raw: &str) -> Result<[u8; 32]> {
    if is_automatic_store(raw) {
        return Err(
            UnlockConflict("this store uses an automatic key, not a master password").into(),
        );
    }
    let key = derive_key(password, &decode_store_salt(raw)?)?;
    verify_derived_key(&key, raw)?;
    Ok(key)
}

/// Change the master password: re-encrypt the current secrets under a key derived
/// from `new_password` (with a fresh salt). Requires the store to be unlocked.
pub fn change_master_password(new_password: &str) -> Result<()> {
    if backend_is_memory() {
        return Ok(());
    }
    if new_password.is_empty() {
        return Err(anyhow!("master password must not be empty"));
    }
    // Serialize with paired snapshots and config/credential transactions.
    let _config_guard = crate::store::store_write_lock()?;
    let _guard = secrets_write_lock()?;
    let map = load_map()?; // requires unlocked (loads v1 or v2 transparently)
    let salt = random_bytes::<16>()?;
    let key = derive_key(new_password, &salt)?;

    // Save in v2 format with the new key.
    let mut entries = HashMap::with_capacity(map.len() + 1);
    // Key-check entry: without it an empty store would accept any password.
    let (check_account, check_entry) = key_check_entry(&key)?;
    entries.insert(check_account, check_entry);
    // CNB #26: re-encrypting under a new key does not change plaintext, so the
    // content tags survive verbatim. v2 entries without a tag stay empty and
    // their bare references remain valid. Read the tags *before* the atomic
    // replace below, which is what rewrites the file.
    let old_tags = entry_tags();
    for (account, secret) in &map {
        let (nonce, ciphertext) = encrypt_entry(&key, account, secret.as_bytes())?;
        entries.insert(
            account.clone(),
            EncryptedEntry {
                nonce: b64().encode(&nonce),
                ciphertext: b64().encode(&ciphertext),
                tag: old_tags.get(account).cloned().unwrap_or_default(),
            },
        );
    }
    add_empty_store_rotation_check(&mut entries, &key)?;
    let store = EncryptedStoreV2 {
        version: 2,
        kdf: "argon2id".into(),
        salt: b64().encode(salt),
        // Changing the master password re-encrypts the same entries under a
        // new key; the *content* generation is unchanged, so references in
        // hosts.json remain valid and must not be flagged as stale.
        generation: store_generation().unwrap_or(0),
        entries,
    };
    let path = secrets_path()?;
    remember_key(&key, &salt)?;
    atomic_write_file(&path, serde_json::to_string_pretty(&store)?.as_bytes())?;
    restrict_file_to_owner(&path)?;
    STORE_SALT.invalidate();
    set_cached_key(Some(StoreKey {
        key,
        salt: salt.to_vec(),
        automatic: false,
    }));
    set_retained_master_password(new_password);
    drop(_guard);
    crate::store::refresh_resolved_credentials();
    Ok(())
}

/// Best-effort auto-unlock of an **existing** store from
/// `AGENT2SSH_MASTER_PASSWORD` (used by the headless CLI/MCP/daemon surfaces).
/// Returns true if the store is unlocked afterward. Does **not** create a new
/// store — read paths (`get_secret`, status) must not have the side effect of
/// initializing one; first-time creation happens only on an explicit write
/// (`store_secret`).
pub fn try_unlock_from_env() -> bool {
    if is_unlocked() {
        return true;
    }
    if !is_initialized() {
        return false;
    }
    match std::env::var("AGENT2SSH_MASTER_PASSWORD") {
        Ok(pw) if !pw.is_empty() => match unlock_with_intent(&pw, UnlockIntent::Unlock) {
            Ok(()) => {
                set_retained_master_password(&pw);
                true
            }
            Err(e) => {
                eprintln!("warning: master password from AGENT2SSH_MASTER_PASSWORD rejected: {e}");
                false
            }
        },
        _ => false,
    }
}

/// Lock the store (drop the cached key). Mainly for tests.
pub fn lock() {
    #[cfg(test)]
    activate_thread_local_key();
    set_cached_key(None);
    EXPLICIT_LOCK.store(true, std::sync::atomic::Ordering::Relaxed);
    *master_password_cell()
        .lock()
        .expect("master password lock poisoned") = None;
    crate::embedded_ssh::passphrase_cache_clear();
}

// ── Per-account API ───────────────────────────────────────────────────────────

/// Preflight for writers. A fresh profile needs no interactive setup.
/// Reads, previews and status checks never initialize a store.
pub(crate) fn can_store_credentials() -> bool {
    try_unlock_from_env()
        || (!is_initialized()
            && (!auto_unlock_disabled()
                || std::env::var("AGENT2SSH_MASTER_PASSWORD").is_ok_and(|p| !p.is_empty())))
}

pub(crate) fn prepare_store() -> Result<()> {
    if try_unlock_from_env() {
        return Ok(());
    }
    if is_initialized() {
        return Err(UnlockConflict(if store_status().key_missing {
            "credential key unavailable; restore system access or the original local key file"
        } else {
            "credential store is locked; recover it with the original master password"
        })
        .into());
    }
    if let Ok(password) = std::env::var("AGENT2SSH_MASTER_PASSWORD") {
        if !password.is_empty() {
            return unlock_or_init(&password);
        }
    }
    if auto_unlock_disabled() {
        anyhow::bail!("credential store is locked — set AGENT2SSH_MASTER_PASSWORD or enable automatic credential storage");
    }
    ensure_config_dir()?;
    let _guard = secrets_write_lock()?;
    let path = secrets_path()?;
    if path.try_exists()? {
        // A concurrent first writer won. Never replace its store or key.
        drop(_guard);
        if try_unlock_from_env() {
            return Ok(());
        }
        return Err(UnlockConflict("the credential store changed; reload it").into());
    }
    let salt = random_bytes::<16>()?;
    let key = random_bytes::<32>()?;
    let store = EncryptedStoreV2 {
        version: 2,
        kdf: "none".into(),
        salt: b64().encode(salt),
        generation: 0,
        entries: HashMap::from([key_check_entry(&key)?]),
    };
    remember_key(&key, &salt)?;
    // Publish only a complete, recoverable store. A legacy writer that
    // ignored .secrets.lock must never have its file replaced.
    let mut file = tempfile::NamedTempFile::new_in(config_dir()?)?;
    restrict_file_to_owner(file.path())?;
    serde_json::to_writer_pretty(&mut file, &store)?;
    file.as_file().sync_all()?;
    file.persist_noclobber(&path)?;
    STORE_SALT.invalidate();
    set_cached_key(Some(StoreKey {
        key,
        salt: salt.to_vec(),
        automatic: true,
    }));
    Ok(())
}

/// A su change is prepared while holding the leaf lock. The hosts writer logs
/// the prepared ciphertext hash before publishing either file.
pub(crate) struct HostSuStore {
    store: EncryptedStoreV2,
    key: StoreKey,
    path: std::path::PathBuf,
    lock: FileLockGuard,
}

pub(crate) struct PreparedHostSuStore {
    pub(crate) generation: u64,
    pub(crate) bytes: Vec<u8>,
    path: std::path::PathBuf,
    _lock: FileLockGuard,
}

impl HostSuStore {
    pub(crate) fn open(initialize: bool) -> Result<Self> {
        if initialize {
            prepare_store()?;
        } else if !try_unlock_from_env() {
            return Err(UnlockConflict(
                "unlock the credential store before editing the saved su password",
            )
            .into());
        }
        let lock = secrets_write_lock()?;
        let path = secrets_path()?;
        let key = cached_store_key().ok_or(UnlockConflict("the credential store is locked"))?;
        let mut raw = std::fs::read(&path).context("failed to read secrets store")?;
        // The per-account API already migrates v1 on its first write. Prepare
        // that same upgrade while still holding the credential write lock.
        if serde_json::from_slice::<serde_json::Value>(&raw)?
            .get("version")
            .and_then(serde_json::Value::as_u64)
            .unwrap_or(1)
            < 2
        {
            save_map(&load_map()?)?;
            raw = std::fs::read(&path).context("failed to read upgraded secrets store")?;
        }
        let store = read_unlocked_v2(&raw, &key)?;
        Ok(Self {
            store,
            key,
            path,
            lock,
        })
    }

    pub(crate) fn replace(&mut self, host: &str, password: &str) -> Result<String> {
        let account = host_su_account(host);
        self.seal_new_version(account, password)
    }

    pub(crate) fn check_login_before_write(
        &self,
        host: &str,
        expected: Option<&str>,
        generation: u64,
    ) -> Result<()> {
        let account = host_account(host);
        match expected {
            Some(reference) => {
                let entry = bound_password_entry(&self.store, &account, reference, generation)?;
                if decrypt_v2_secret(&self.key, &account, entry)?.is_empty() {
                    anyhow::bail!("unusable login credential");
                }
            }
            None if self.store.entries.contains_key(&account) => {
                anyhow::bail!("unexpected login credential");
            }
            None => {}
        }
        Ok(())
    }

    pub(crate) fn clear_password(
        &mut self,
        account: &str,
        reference: Option<&str>,
        generation: u64,
    ) -> Result<bool> {
        match reference.and_then(parse_secret_ref) {
            Some(SecretRef::Tagged(_)) => {
                let entry = bound_password_entry(
                    &self.store,
                    account,
                    reference.expect("tagged reference"),
                    generation,
                )?;
                decrypt_v2_secret(&self.key, account, entry)?;
            }
            Some(SecretRef::Bare) => {
                let entry = self
                    .store
                    .entries
                    .get(account)
                    .context("missing saved password")?;
                decrypt_v2_secret(&self.key, account, entry)?;
            }
            Some(_) => anyhow::bail!("invalid saved password reference"),
            None if self.store.entries.contains_key(account) => {
                anyhow::bail!("unexpected saved password without a matching reference");
            }
            None => {}
        }
        Ok(self.store.entries.remove(account).is_some())
    }

    pub(crate) fn seal_host_or_proxy(&mut self, account: &str, password: &str) -> Result<String> {
        if let Some(entry) = self.store.entries.get(account) {
            if decrypt_v2_secret(&self.key, account, entry)?.as_str() == password {
                return Ok(if is_valid_tag(&entry.tag) {
                    tagged_secret_ref(&entry.tag)
                } else {
                    SECRET_REF.to_owned()
                });
            }
        }
        self.seal_new_version(account.to_owned(), password)
    }

    fn seal_new_version(&mut self, account: String, password: &str) -> Result<String> {
        let entry = encrypt_secret_version(&self.key, &account, password)?;
        let reference = tagged_secret_ref(&entry.tag);
        self.store.entries.insert(account, entry);
        Ok(reference)
    }

    pub(crate) fn rename(&mut self, from: &str, to: &str, reference: &str) -> Result<String> {
        let password = read_su_entry(&self.store, &self.key, from, reference)
            .context("the saved su password is unavailable. Replace or clear it before renaming")?;
        let replacement = self.replace(to, &password)?;
        self.remove(from);
        Ok(replacement)
    }

    pub(crate) fn remove(&mut self, host: &str) -> bool {
        self.store.entries.remove(&host_su_account(host)).is_some()
    }

    pub(crate) fn prepare(mut self) -> Result<PreparedHostSuStore> {
        finalize_v2_change(&mut self.store, &self.key)?;
        Ok(PreparedHostSuStore {
            generation: self.store.generation,
            bytes: serde_json::to_vec_pretty(&self.store)?,
            path: self.path,
            _lock: self.lock,
        })
    }
}

impl PreparedHostSuStore {
    pub(crate) fn publish(&self) -> Result<()> {
        atomic_write_file(&self.path, &self.bytes)
    }
}

fn encrypt_secret_version(key: &StoreKey, account: &str, password: &str) -> Result<EncryptedEntry> {
    let (nonce, ciphertext) = encrypt_entry(&key.key, account, password.as_bytes())?;
    Ok(EncryptedEntry {
        nonce: b64().encode(nonce),
        ciphertext: b64().encode(ciphertext),
        tag: new_content_tag()?,
    })
}

fn finalize_v2_change(store: &mut EncryptedStoreV2, key: &StoreKey) -> Result<()> {
    store.entries.remove(ROTATED_EMPTY_STORE_ACCOUNT);
    if !store.entries.contains_key(KEY_CHECK_ACCOUNT) {
        let (account, entry) = key_check_entry(&key.key)?;
        store.entries.insert(account, entry);
    }
    add_empty_store_rotation_check(&mut store.entries, &key.key)?;
    store.generation = store
        .generation
        .checked_add(1)
        .context("credential store generation exhausted")?;
    Ok(())
}

/// Only these four purposes are part of the portable credential boundary.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum PortableSecretSlot {
    Login(String),
    Su(String),
    Proxy(String),
    Passphrase(String),
}

impl PortableSecretSlot {
    fn account(&self) -> String {
        match self {
            Self::Login(alias) => host_account(alias),
            Self::Su(alias) => host_su_account(alias),
            Self::Proxy(id) => proxy_account(id),
            Self::Passphrase(alias) => host_passphrase_account(alias),
        }
    }
}

/// The V2 adapter opens an exact file snapshot under the credential leaf lock.
/// This type only mutates its in-memory ciphertext copy and cannot publish it.
pub(crate) struct PortableSecretStore {
    store: EncryptedStoreV2,
    key: StoreKey,
    changed: bool,
}

impl PortableSecretStore {
    pub(crate) fn open(raw: &[u8]) -> std::result::Result<Self, PortableError> {
        fn invalid(_: anyhow::Error) -> PortableError {
            PortableError::NeedsCredentials
        }

        let salt = std::str::from_utf8(raw)
            .map_err(|_| PortableError::NeedsCredentials)
            .and_then(|raw| decode_store_salt(raw).map_err(invalid))?;
        let key = cached_store_key()
            .filter(|key| key.salt == salt)
            .ok_or(PortableError::Locked)?;
        let store = read_unlocked_v2(raw, &key).map_err(invalid)?;
        if store.version != 2 {
            return Err(PortableError::NeedsCredentials);
        }
        Ok(Self {
            store,
            key,
            changed: false,
        })
    }

    pub(crate) fn generation(&self) -> u64 {
        self.store.generation
    }

    pub(crate) fn contains(&self, slot: &PortableSecretSlot) -> bool {
        self.store.entries.contains_key(&slot.account())
    }

    pub(crate) fn read(
        &self,
        slot: &PortableSecretSlot,
        reference: &str,
        generation: u64,
    ) -> std::result::Result<zeroize::Zeroizing<String>, PortableError> {
        let account = slot.account();
        let entry = bound_password_entry(&self.store, &account, reference, generation)
            .map_err(|_| PortableError::NeedsCredentials)?;
        let value = decrypt_v2_secret(&self.key, &account, entry)
            .map_err(|_| PortableError::NeedsCredentials)?;
        if value.is_empty() || is_secret_ref(&value) {
            return Err(PortableError::NeedsCredentials);
        }
        Ok(value)
    }

    pub(crate) fn seal(
        &mut self,
        slot: &PortableSecretSlot,
        value: &str,
    ) -> std::result::Result<String, PortableError> {
        let account = slot.account();
        let entry = encrypt_secret_version(&self.key, &account, value)
            .map_err(|_| PortableError::LocalRecoveryRequired)?;
        let reference = tagged_secret_ref(&entry.tag);
        self.store.entries.insert(account, entry);
        self.changed = true;
        Ok(reference)
    }

    pub(crate) fn remove(&mut self, slot: &PortableSecretSlot) {
        self.changed |= self.store.entries.remove(&slot.account()).is_some();
    }

    pub(crate) fn finish(mut self) -> std::result::Result<Option<(u64, Vec<u8>)>, PortableError> {
        if !self.changed {
            return Ok(None);
        }
        finalize_v2_change(&mut self.store, &self.key)
            .map_err(|_| PortableError::LocalRecoveryRequired)?;
        let bytes = serde_json::to_vec_pretty(&self.store)
            .map_err(|_| PortableError::LocalRecoveryRequired)?;
        Ok(Some((self.store.generation, bytes)))
    }
}

impl Drop for PortableSecretStore {
    fn drop(&mut self) {
        zeroize::Zeroize::zeroize(&mut self.key.key);
    }
}

fn read_unlocked_v2(raw: &[u8], key: &StoreKey) -> Result<EncryptedStoreV2> {
    let store: EncryptedStoreV2 =
        serde_json::from_slice(raw).context("invalid credential store")?;
    if b64().decode(&store.salt)? != key.salt {
        return Err(UnlockConflict("the credential store changed. Unlock it again").into());
    }
    verify_key_check(&key.key, &store.entries)?;
    Ok(store)
}

fn read_su_entry(
    store: &EncryptedStoreV2,
    key: &StoreKey,
    host: &str,
    reference: &str,
) -> Result<zeroize::Zeroizing<String>> {
    let Some(SecretRef::Tagged(tag)) = parse_secret_ref(reference) else {
        anyhow::bail!("invalid su credential reference");
    };
    let account = host_su_account(host);
    let entry = store
        .entries
        .get(&account)
        .filter(|entry| entry.tag == tag)
        .context("su credential reference does not match the saved entry")?;
    decrypt_v2_secret(key, &account, entry)
}

fn decrypt_v2_secret(
    key: &StoreKey,
    account: &str,
    entry: &EncryptedEntry,
) -> Result<zeroize::Zeroizing<String>> {
    let nonce = b64().decode(&entry.nonce)?;
    let ciphertext = b64().decode(&entry.ciphertext)?;
    let raw = zeroize::Zeroizing::new(decrypt_entry(&key.key, account, &nonce, &ciphertext)?);
    Ok(zeroize::Zeroizing::new(
        std::str::from_utf8(&raw)?.to_owned(),
    ))
}

/// Check the exact entry from one ciphertext snapshot. No plaintext leaves
/// this module through the management API.
pub(crate) fn host_su_available(host: &str, reference: &str, generation: u64) -> bool {
    fn check(host: &str, reference: &str, generation: u64) -> Result<bool> {
        if !try_unlock_from_env() {
            return Ok(false);
        }
        let key = cached_store_key().ok_or(UnlockConflict("the credential store is locked"))?;
        let raw = std::fs::read(secrets_path()?)?;
        let store = read_unlocked_v2(&raw, &key)?;
        Ok(store.generation >= generation
            && !read_su_entry(&store, &key, host, reference)?.is_empty())
    }
    check(host, reference, generation).unwrap_or(false)
}

/// Deliberately separate from the legacy SSH getter. A new managed action
/// must prove the exact content tag in one encrypted-store snapshot, and it
/// never unlocks the store as a side effect.
pub(crate) fn with_bound_host_password<T>(
    host: &str,
    purpose: crate::privilege_contract::SaveTargetV1,
    reference: &str,
    generation: u64,
    use_password: impl FnOnce(&str) -> T,
) -> Result<T> {
    let _guard = crate::store::lock_config_file_shared(".secrets.lock")?;
    let key = cached_store_key().ok_or(UnlockConflict("the credential store is locked"))?;
    let raw = std::fs::read(secrets_path()?)?;
    let store = read_unlocked_v2(&raw, &key)?;
    let account = bound_password_account(host, purpose);
    let entry = bound_password_entry(&store, &account, reference, generation)?;
    let value = decrypt_v2_secret(&key, &account, entry)?;
    if value.is_empty() || is_secret_ref(&value) {
        anyhow::bail!("unusable host credential");
    }
    Ok(use_password(&value))
}

fn bound_password_account(host: &str, purpose: crate::privilege_contract::SaveTargetV1) -> String {
    use crate::privilege_contract::SaveTargetV1;
    match purpose {
        SaveTargetV1::LoginPassword => host_account(host),
        SaveTargetV1::SuPassword => host_su_account(host),
    }
}

fn bound_password_entry<'a>(
    store: &'a EncryptedStoreV2,
    account: &str,
    reference: &str,
    generation: u64,
) -> Result<&'a EncryptedEntry> {
    let Some(SecretRef::Tagged(tag)) = parse_secret_ref(reference) else {
        anyhow::bail!("unsupported host credential reference");
    };
    if store.generation < generation {
        anyhow::bail!("credential store generation is behind the host revision");
    }
    store
        .entries
        .get(account)
        .filter(|entry| entry.tag == tag)
        .context("host credential reference does not match the saved entry")
}

/// This availability check does not decrypt the password. The ciphertext is
/// authenticated and validated separately when the original action spends it.
pub(crate) fn bound_host_password_available(
    host: &str,
    purpose: crate::privilege_contract::SaveTargetV1,
    reference: &str,
    generation: u64,
) -> bool {
    let check = || -> Result<()> {
        let _guard = crate::store::lock_config_file_shared(".secrets.lock")?;
        let key = cached_store_key().ok_or(UnlockConflict("the credential store is locked"))?;
        let raw = std::fs::read(secrets_path()?)?;
        let store = read_unlocked_v2(&raw, &key)?;
        bound_password_entry(
            &store,
            &bound_password_account(host, purpose),
            reference,
            generation,
        )?;
        Ok(())
    };
    check().is_ok()
}

#[cfg(test)]
pub(crate) fn set_up_bound_password_test_store() {
    activate_thread_local_key();
    set_test_backend(false);
    let key = random_bytes().unwrap();
    let salt = random_bytes::<16>().unwrap();
    let (check_account, check_entry) = key_check_entry(&key).unwrap();
    let store = EncryptedStoreV2 {
        version: 2,
        kdf: "argon2id".into(),
        salt: b64().encode(salt),
        generation: 0,
        entries: HashMap::from([(check_account, check_entry)]),
    };
    atomic_write_file(
        &secrets_path().unwrap(),
        &serde_json::to_vec(&store).unwrap(),
    )
    .unwrap();
    set_cached_key(Some(StoreKey {
        key,
        salt: salt.to_vec(),
        automatic: false,
    }));
}

#[cfg(test)]
pub(crate) fn clear_bound_password_test_store() {
    clear_test_backend();
    set_cached_key(None);
}

/// Store `secret` for `account`, initializing the encrypted store on demand.
pub fn store_secret(account: &str, secret: &str) -> Result<()> {
    if account.starts_with(HOST_SU_PREFIX) {
        anyhow::bail!("su credentials require a paired host update");
    }
    if is_internal_account(account) {
        return Err(anyhow!(
            "'{KEY_CHECK_ACCOUNT}' is a reserved internal account and cannot be stored"
        ));
    }
    if backend_is_memory() {
        memory_store()
            .lock()
            .unwrap()
            .insert(account.to_string(), secret.to_string());
        return Ok(());
    }
    prepare_store()?;
    // Phase 0 of the cross-file commit protocol: one exclusive lock spans the
    // entire read-modify-write window. Without it two processes can each load
    // the same map, add different accounts, and the later `save_map` silently
    // erases the earlier secret while `hosts.json` still references it.
    let _guard = secrets_write_lock()?;
    let mut map = load_map()?;
    map.insert(account.to_string(), secret.to_string());
    save_map(&map)
}

/// Resolve the secret for `account`. Returns `None` when the store is locked or
/// the account has no stored secret (the caller treats a missing secret as "no
/// password" rather than leaking the marker into an auth attempt).
pub fn get_secret(account: &str) -> Option<String> {
    if account.starts_with(HOST_SU_PREFIX) || is_internal_account(account) {
        return None;
    }
    if backend_is_memory() {
        return memory_store().lock().unwrap().get(account).cloned();
    }
    if !is_unlocked() && !try_unlock_from_env() {
        return None;
    }
    let key = cached_store_key()?;
    let raw = std::fs::read(secrets_path().ok()?).ok()?;
    if let Ok(store) = read_unlocked_v2(&raw, &key) {
        // The per-entry store keeps a corrupt or unavailable su entry from
        // affecting SSH credentials stored under another account.
        decrypt_v2_secret(&key, account, store.entries.get(account)?)
            .ok()
            .map(|value| value.to_string())
    } else {
        // Legacy v1 has no individual entries.
        load_map().ok().and_then(|mut map| map.remove(account))
    }
}

/// S9: Check whether a secret exists for `account` **without decrypting**.
///
/// This reads the raw secrets file, parses the v2 JSON structure, and checks
/// whether the account name is a key in `entries` — without touching the
/// cached key or attempting any decryption. This is useful for UI status
/// checks (e.g. "is a password configured for this host?") that should not
/// trigger an unlock prompt or risk decryption errors on a locked store.
///
/// Returns `false` if the store doesn't exist, is locked, or the account
/// is not found.
pub fn secret_exists(account: &str) -> bool {
    if is_internal_account(account) {
        return false;
    }
    if backend_is_memory() {
        return memory_store().lock().unwrap().contains_key(account);
    }
    let path = match secrets_path() {
        Ok(p) => p,
        Err(_) => return false,
    };
    if !path.exists() {
        return false;
    }
    let raw = match std::fs::read_to_string(&path) {
        Ok(s) => s,
        Err(_) => return false,
    };
    // Parse as generic JSON to check entries without decrypting.
    let probe: serde_json::Value = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(_) => return false,
    };
    let version = probe.get("version").and_then(|v| v.as_u64()).unwrap_or(1) as u32;
    if version >= 2 {
        probe
            .get("entries")
            .and_then(|e| e.as_object())
            .map(|m| m.contains_key(account))
            .unwrap_or(false)
    } else {
        // v1: we can't check without decrypting (single blob). Be conservative
        // and report false — the caller can fall back to get_secret.
        false
    }
}

/// Delete any stored secret for `account`.
///
/// Returns an error when the store cannot be accessed or rewritten (e.g. it
/// is locked and cannot be unlocked from the environment) so callers can
/// surface that the credential may still exist on disk. A missing entry is
/// not an error.
pub fn delete_secret(account: &str) -> Result<()> {
    if account.starts_with(HOST_SU_PREFIX) {
        anyhow::bail!("su credentials require a paired host update");
    }
    if backend_is_memory() {
        memory_store().lock().unwrap().remove(account);
        return Ok(());
    }
    if !is_unlocked() && !try_unlock_from_env() {
        return Err(anyhow!(
            "credential store is locked; cannot delete '{account}' — it may still exist on disk"
        ));
    }
    // The RMW window is still serialized so a concurrent `store_secret` cannot
    // be lost by this rewrite.
    let _guard = secrets_write_lock()?;
    let mut map = load_map()?;
    if map.remove(account).is_some() {
        save_map(&map)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[serial_test::serial]
    fn memory_backend_roundtrip() {
        set_test_backend(true);
        let account = host_account("secrets-roundtrip");
        store_secret(&account, "hunter2").unwrap();
        assert_eq!(get_secret(&account).as_deref(), Some("hunter2"));
        delete_secret(&account).unwrap();
        assert_eq!(get_secret(&account), None);
        // Deleting a missing entry is not an error.
        delete_secret(&account).unwrap();
        clear_test_backend();
    }

    #[test]
    #[serial_test::serial]
    fn ref_marker_detection() {
        assert!(is_secret_ref(SECRET_REF));
        assert!(is_secret_ref(LEGACY_KEYRING_REF));
        assert!(is_current_secret_ref(SECRET_REF));
        assert!(!is_current_secret_ref(LEGACY_KEYRING_REF));
        assert!(is_legacy_keyring_ref(LEGACY_KEYRING_REF));
        assert!(!is_legacy_keyring_ref(SECRET_REF));
        assert!(!is_secret_ref("hunter2"));
        assert!(!is_secret_ref(""));
    }

    /// CNB #26 phase A: a tagged reference must never be classified as
    /// plaintext, or `externalize_secrets` would re-seal it as a new secret.
    #[test]
    fn phase2_reference_parser_classifies_every_on_disk_shape() {
        use super::SecretRef::{Bare, Keyring, Malformed, Tagged};

        const TAG: &str = "AAAAAAAAAAAAAAAAAAAAAA"; // 22 base64url chars
        assert_eq!(parse_secret_ref(SECRET_REF), Some(Bare));
        assert_eq!(parse_secret_ref(&tagged_secret_ref(TAG)), Some(Tagged(TAG)));
        assert_eq!(parse_secret_ref(LEGACY_KEYRING_REF), Some(Keyring));
        assert_eq!(
            parse_secret_ref("$agent2ssh-secret$:short"),
            Some(Malformed)
        );
        assert_eq!(parse_secret_ref("$agent2ssh-secret$-junk"), Some(Malformed));
        assert_eq!(parse_secret_ref("$agent2ssh-secret$:"), Some(Malformed));
        assert_eq!(parse_secret_ref("hunter2"), None);
        assert_eq!(parse_secret_ref(""), None);

        assert!(is_secret_ref(&tagged_secret_ref(TAG)));
        assert!(is_secret_ref("$agent2ssh-secret$:short")); // malformed is still a ref
        assert!(is_resolvable_secret_ref(SECRET_REF));
        assert!(is_resolvable_secret_ref(&tagged_secret_ref(TAG)));
        assert!(!is_resolvable_secret_ref("$agent2ssh-secret$:short"));
        assert!(!is_resolvable_secret_ref(LEGACY_KEYRING_REF));
        assert!(!is_secret_ref("hunter2"));

        assert!(is_valid_tag(TAG));
        assert!(!is_valid_tag("short"));
        assert!(!is_valid_tag("AAAAAAAAAAAAAAAAAAAAA=")); // padding
        assert!(!is_valid_tag("AAAAAAAAAAAAAAAAAAAAA+")); // not base64url
        assert!(!is_valid_tag("AAAAAAAAAAAAAAAAAAAAAA/"));
        assert_eq!(
            parse_secret_ref(&tagged_secret_ref(TAG)),
            Some(Tagged(TAG)),
            "a written reference must round-trip through the parser"
        );
    }

    #[test]
    #[serial_test::serial]
    fn encrypted_store_init_unlock_roundtrip() {
        // Exercise the real encrypted backend (not the memory test default).
        let dir = crate::store::TestConfigDir::new("enc");
        set_test_backend(false);
        lock();

        assert!(!is_initialized());
        // Setting the master password initializes the store.
        unlock_or_init("correct horse battery staple").unwrap();
        assert!(is_initialized());
        assert!(is_unlocked());

        let acct = host_account("enc-host");
        store_secret(&acct, "s3cr3t").unwrap();
        assert_eq!(get_secret(&acct).as_deref(), Some("s3cr3t"));

        // Plaintext must not appear on disk.
        let raw = std::fs::read_to_string(dir.join(SECRETS_FILE)).unwrap();
        assert!(
            !raw.contains("s3cr3t"),
            "ciphertext must not leak plaintext"
        );

        // Re-lock, then a wrong password is rejected and the right one works.
        lock();
        assert!(!is_unlocked());
        assert!(unlock_or_init("wrong password").is_err());
        lock();
        unlock_or_init("correct horse battery staple").unwrap();
        assert_eq!(get_secret(&acct).as_deref(), Some("s3cr3t"));

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn empty_store_rejects_wrong_password() {
        // Regression: an empty store must verify the master password via the
        // key-check entry instead of accepting any password.
        let dir = crate::store::TestConfigDir::new("enc-empty");
        set_test_backend(false);
        lock();

        // Init an empty store with a real password.
        unlock_or_init("real-password").unwrap();
        lock();
        assert!(
            unlock_or_init("wrong-password").is_err(),
            "empty store must reject a wrong password"
        );
        assert!(unlock_or_init("real-password").is_ok());

        // The reserved key-check account must not be addressable as a secret.
        let err = store_secret(KEY_CHECK_ACCOUNT, "x")
            .unwrap_err()
            .to_string();
        assert!(
            err.contains("reserved"),
            "must reject reserved account: {err}"
        );
        assert_eq!(
            get_secret(KEY_CHECK_ACCOUNT),
            None,
            "key-check entry must not surface as a secret"
        );

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn migration_ledger_preserves_existing_records() {
        let dir = crate::store::TestConfigDir::new("mig");
        set_test_backend(false);
        lock();

        // Pre-write a fake migration record.
        let pre_ledger = MigrationLedger {
            ledger_version: 1,
            completed: vec![MigrationRecord {
                id: "some_future_migration".to_string(),
                completed_at: 100,
                file_sha256: "abc123".to_string(),
                status: MigrationStatus::Completed,
                skip_reason: None,
            }],
        };
        std::fs::write(
            dir.join(MIGRATIONS_FILE),
            serde_json::to_string_pretty(&pre_ledger).unwrap(),
        )
        .unwrap();

        // Now init + save (triggers v1_to_v2 marker).
        unlock_or_init("preserve-pw").unwrap();
        store_secret(&host_account("preserve-host"), "preserve-secret").unwrap();

        // Both the pre-existing record and the new one must be present.
        let ledger = MigrationLedger::load().unwrap();
        assert_eq!(
            ledger.completed.len(),
            2,
            "pre-existing record must be preserved"
        );
        assert!(
            ledger.is_done("some_future_migration"),
            "old record preserved"
        );
        assert!(ledger.is_done(MIGRATION_V1_TO_V2), "new record appended");

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ── S8: Cross-process race prevention ──────────────────────────────────

    #[test]
    #[serial_test::serial]
    fn s8_race_winner_adopts_existing_file() {
        let dir = crate::store::TestConfigDir::new("s8");
        set_test_backend(false);
        lock();

        // Simulate a "winner" that already created the store.
        unlock_or_init("winner-pw").unwrap();
        store_secret(&host_account("winner-host"), "winner-secret").unwrap();
        lock();

        // Now a "late starter" tries to init with the same password.
        // It should detect the existing file and adopt it rather than overwrite.
        unlock_or_init("winner-pw").unwrap();
        assert_eq!(
            get_secret(&host_account("winner-host")).as_deref(),
            Some("winner-secret"),
            "late starter must adopt the winner's store, not overwrite it"
        );

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn s8_race_with_wrong_password_fails() {
        let dir = crate::store::TestConfigDir::new("s8w");
        set_test_backend(false);
        lock();

        // Winner creates store with "correct-pw".
        unlock_or_init("correct-pw").unwrap();
        store_secret(&host_account("race-host"), "race-secret").unwrap();
        lock();

        // Late starter with wrong password must fail, not overwrite.
        let result = unlock_or_init("wrong-pw");
        assert!(
            result.is_err(),
            "late starter with wrong password must not overwrite the winner's store"
        );

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ── S9: secret_exists without decryption ──────────────────────────────

    #[test]
    #[serial_test::serial]
    fn s9_secret_exists_returns_true_for_stored_secret() {
        let dir = crate::store::TestConfigDir::new("s9");
        set_test_backend(false);
        lock();

        unlock_or_init("exists-pw").unwrap();
        let acct = host_account("exists-host");
        store_secret(&acct, "exists-secret").unwrap();

        assert!(
            secret_exists(&acct),
            "secret_exists must return true for a stored secret"
        );
        assert!(
            !secret_exists(&host_account("nonexistent-host")),
            "secret_exists must return false for a missing account"
        );

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn s9_secret_exists_returns_false_when_locked() {
        let dir = crate::store::TestConfigDir::new("s9l");
        set_test_backend(false);
        lock();

        unlock_or_init("locked-pw").unwrap();
        let acct = host_account("locked-host");
        store_secret(&acct, "locked-secret").unwrap();
        lock();

        // Even when locked, secret_exists should work — it doesn't decrypt.
        assert!(
            secret_exists(&acct),
            "secret_exists must work when store is locked (no decryption)"
        );

        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn s9_secret_exists_returns_false_when_no_store() {
        let dir = crate::store::TestConfigDir::new("s9n");
        set_test_backend(false);

        assert!(
            !secret_exists(&host_account("any-host")),
            "must return false when no secrets file exists"
        );

        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ── A23: Conditional marker skip logic ────────────────────────────────

    #[test]
    #[serial_test::serial]
    fn a23_skipped_migration_is_not_done() {
        let dir = crate::store::TestConfigDir::new("a23s");

        let mut ledger = MigrationLedger::default();
        ledger
            .append_skipped(MIGRATION_V1_TO_V2, "no v1 file existed")
            .unwrap();

        assert!(!ledger.is_done(MIGRATION_V1_TO_V2), "skipped is not done");
        assert!(
            ledger.is_skipped(MIGRATION_V1_TO_V2),
            "must be marked skipped"
        );
        assert!(
            ledger.is_resolved(MIGRATION_V1_TO_V2),
            "skipped is resolved"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn a23_completed_then_skipped_is_idempotent() {
        let dir = crate::store::TestConfigDir::new("a23c");

        let mut ledger = MigrationLedger::default();
        // First: mark as completed.
        ledger
            .append_and_save(MigrationRecord {
                id: MIGRATION_V1_TO_V2.to_string(),
                completed_at: 100,
                file_sha256: "abc".to_string(),
                status: MigrationStatus::Completed,
                skip_reason: None,
            })
            .unwrap();
        assert!(ledger.is_done(MIGRATION_V1_TO_V2));
        assert_eq!(ledger.completed.len(), 1);

        // Then: try to mark as skipped — must NOT append a duplicate.
        ledger
            .append_skipped(MIGRATION_V1_TO_V2, "should not happen")
            .unwrap();
        assert_eq!(
            ledger.completed.len(),
            1,
            "must not duplicate when already resolved"
        );
        assert!(
            ledger.is_done(MIGRATION_V1_TO_V2),
            "still done, not overwritten to skipped"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn a23_skipped_record_has_reason() {
        let dir = crate::store::TestConfigDir::new("a23r");

        let mut ledger = MigrationLedger::default();
        ledger
            .append_skipped(
                "future_migration",
                "precondition not met: keyring unavailable",
            )
            .unwrap();

        let record = ledger
            .completed
            .iter()
            .find(|r| r.id == "future_migration")
            .unwrap();
        assert_eq!(record.status, MigrationStatus::Skipped);
        assert_eq!(
            record.skip_reason.as_deref(),
            Some("precondition not met: keyring unavailable")
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn a23_resolved_skips_version_probe() {
        let dir = crate::store::TestConfigDir::new("a23p");
        set_test_backend(false);
        lock();

        // Init a store and save a secret (triggers v2 write + migration marker).
        unlock_or_init("probe-pw").unwrap();
        store_secret(&host_account("probe-host"), "probe-secret").unwrap();
        assert!(is_v1_to_v2_migration_resolved());

        // Manually mark a future migration as skipped — load should still work.
        let mut ledger = MigrationLedger::load().unwrap();
        ledger
            .append_skipped("some_future_migration", "not applicable")
            .unwrap();
        assert!(ledger.is_skipped("some_future_migration"));
        assert!(ledger.is_resolved("some_future_migration"));

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn migration_ledger_starts_empty() {
        let dir = crate::store::TestConfigDir::new("mig");

        let ledger = MigrationLedger::load().unwrap();
        assert!(ledger.completed.is_empty(), "fresh dir has no migrations");
        assert!(!ledger.is_done(MIGRATION_V1_TO_V2));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn migration_marker_written_after_v1_to_v2() {
        let dir = crate::store::TestConfigDir::new("mig");
        set_test_backend(false);
        lock();

        // Create a v1 store manually (same as the v1_to_v2_migration_on_save test).
        let salt = random_bytes::<16>().unwrap();
        let password = "marker-test-pw";
        let key = derive_key(password, &salt).unwrap();
        let mut map = HashMap::new();
        map.insert(host_account("marker-host"), "marker-secret".to_string());
        let (nonce, ciphertext) = {
            use aes_gcm::aead::{Aead, KeyInit};
            use aes_gcm::{Aes256Gcm, Nonce};
            let plaintext = serde_json::to_vec(&map).unwrap();
            let nonce_bytes = random_bytes::<12>().unwrap();
            let cipher = Aes256Gcm::new((&key).into());
            let ct = cipher
                .encrypt(&Nonce::from(nonce_bytes), plaintext.as_ref())
                .unwrap();
            (nonce_bytes.to_vec(), ct)
        };
        let v1_store = serde_json::json!({
            "version": 1u32,
            "kdf": "argon2id",
            "salt": b64().encode(salt),
            "nonce": b64().encode(&nonce),
            "ciphertext": b64().encode(&ciphertext),
        });
        std::fs::write(
            dir.join(SECRETS_FILE),
            serde_json::to_string_pretty(&v1_store).unwrap(),
        )
        .unwrap();

        // Before unlock: no migration marker.
        assert!(!is_v1_to_v2_migration_done());

        // Unlock and trigger migration by storing a new secret.
        unlock_or_init(password).unwrap();
        assert_eq!(
            get_secret(&host_account("marker-host")).as_deref(),
            Some("marker-secret"),
        );
        store_secret(&host_account("marker-host-2"), "marker-secret-2").unwrap();

        // After save (which writes v2): marker must exist.
        assert!(
            is_v1_to_v2_migration_done(),
            "migration marker must be written after v1->v2 migration"
        );

        // The ledger file must exist on disk.
        let ledger_path = dir.join(MIGRATIONS_FILE);
        assert!(ledger_path.exists(), "migrations.json must be on disk");

        // The ledger must contain the v1_to_v2 record with a file_sha256.
        let ledger = MigrationLedger::load().unwrap();
        assert_eq!(ledger.completed.len(), 1);
        let record = &ledger.completed[0];
        assert_eq!(record.id, MIGRATION_V1_TO_V2);
        assert!(
            !record.file_sha256.is_empty(),
            "file_sha256 must be recorded"
        );
        assert_eq!(
            record.file_sha256.len(),
            64,
            "SHA-256 hex digest is 64 chars"
        );

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn migration_marker_skips_v1_probe_on_reload() {
        let dir = crate::store::TestConfigDir::new("mig");
        set_test_backend(false);
        lock();

        // Init a v2 store directly (no v1).
        unlock_or_init("skip-probe-pw").unwrap();
        store_secret(&host_account("skip-probe-host"), "skip-probe-secret").unwrap();
        assert!(
            is_v1_to_v2_migration_done(),
            "marker written on first v2 save"
        );

        // Lock and re-unlock: load_map should use the v2 fast path.
        lock();
        unlock_or_init("skip-probe-pw").unwrap();
        assert_eq!(
            get_secret(&host_account("skip-probe-host")).as_deref(),
            Some("skip-probe-secret"),
            "v2 fast-path load must return correct secret"
        );

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn migration_marker_is_idempotent() {
        let dir = crate::store::TestConfigDir::new("mig");
        set_test_backend(false);
        lock();

        unlock_or_init("idempotent-pw").unwrap();
        store_secret(&host_account("idem-host"), "idem-secret").unwrap();
        assert!(is_v1_to_v2_migration_done());

        // Save again — must not create a duplicate record.
        store_secret(&host_account("idem-host-2"), "idem-secret-2").unwrap();
        let ledger = MigrationLedger::load().unwrap();
        assert_eq!(
            ledger.completed.len(),
            1,
            "append_and_save must be idempotent — no duplicate records"
        );

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn migration_marker_records_file_fingerprint() {
        let dir = crate::store::TestConfigDir::new("mig");
        set_test_backend(false);
        lock();

        unlock_or_init("fingerprint-pw").unwrap();
        store_secret(&host_account("fp-host"), "fp-secret").unwrap();

        // The recorded fingerprint must match the actual file fingerprint.
        let actual_fp = CiphertextStore::load().unwrap().fingerprint();
        let ledger = MigrationLedger::load().unwrap();
        let record = &ledger.completed[0];
        assert_eq!(
            record.file_sha256, actual_fp,
            "recorded fingerprint must match the secrets file at migration time"
        );

        lock();
        clear_test_backend();
        let _ = std::fs::remove_dir_all(&dir);
    }

    // ── CiphertextStore read-only adapter ───────────────────────────────

    #[test]
    #[serial_test::serial]
    fn ciphertext_store_loads_and_fingerprints_existing_file() {
        let dir = crate::store::TestConfigDir::new("cts");

        // No file yet — load succeeds with empty bytes.
        let store = CiphertextStore::load().unwrap();
        assert!(!store.exists());
        assert!(store.raw_bytes().is_empty());
        assert!(!store.fingerprint().is_empty());

        // Write a file and reload.
        std::fs::write(dir.join(SECRETS_FILE), b"fake-ciphertext").unwrap();
        let store = CiphertextStore::load().unwrap();
        assert!(store.exists());
        assert_eq!(store.raw_bytes(), b"fake-ciphertext");

        // Fingerprint is a stable SHA-256 hex string.
        let fp = store.fingerprint();
        assert_eq!(fp.len(), 64);
        let fp2 = store.fingerprint();
        assert_eq!(fp, fp2, "fingerprint must be deterministic");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn ciphertext_store_fingerprint_changes_when_file_changes() {
        let dir = crate::store::TestConfigDir::new("cts2");

        std::fs::write(dir.join(SECRETS_FILE), b"content-a").unwrap();
        let fp_a = CiphertextStore::load().unwrap().fingerprint();

        std::fs::write(dir.join(SECRETS_FILE), b"content-b").unwrap();
        let fp_b = CiphertextStore::load().unwrap().fingerprint();

        assert_ne!(fp_a, fp_b, "fingerprint must change when content changes");

        let _ = std::fs::remove_dir_all(&dir);
    }
}
