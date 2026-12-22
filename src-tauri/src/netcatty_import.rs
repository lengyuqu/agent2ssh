//! Import a Netcatty vault backup into this app's configuration.
//!
//! ## What the input actually is
//!
//! Netcatty is an Electron app. Its "vault backup" file is an envelope whose
//! `payloadData` holds the real `SyncPayload` JSON in one of three encodings:
//!
//! - `plain-json-v1` — the JSON verbatim.
//! - `safeStorage-v1` — `safeStorage.encryptString(raw)` from Electron's main
//!   process, base64'd. That is Chromium's OSCrypt, so the ciphertext starts
//!   with a version tag (`v10` on macOS/Windows, `v11` on Linux) and is
//!   encrypted with a key the OS credential store holds, not with anything in
//!   the file.
//! - `safeStorage-gzip-v1` — the same envelope, but the string passed to
//!   safeStorage is base64(gzip(UTF-8 JSON)) rather than raw JSON.
//!
//! A bare `SyncPayload` JSON is accepted too, which is what a user gets after
//! decrypting the envelope elsewhere.
//!
//! ## Why OSCrypt is reimplemented here
//!
//! There is no library to call: the container is Electron's, and the key lives
//! in Keychain/DPAPI/libsecret. Each platform's scheme is fixed and public, so
//! the cost is one small decryptor per OS rather than a dependency on Electron:
//!
//! - **macOS** — Keychain item `"<app> Safe Storage"` holds a password; the key
//!   is PBKDF2-HMAC-SHA1(password, `"saltysalt"`, 1003, 16) and the payload
//!   after the `v10` tag is AES-128-CBC with sixteen 0x20 bytes as the IV.
//! - **Windows** — two generations share the `v10` tag. Legacy Electron builds
//!   DPAPI-protect the JSON directly (the blob leads with the DPAPI magic).
//!   Modern builds (Electron 42 / Chrome 148 verified against a real backup)
//!   use Chromium's full OSCrypt: `[12-byte GCM nonce | AES-256-GCM ciphertext
//!   | tag]`, with the 32-byte key DPAPI-wrapped in the app's `Local State`
//!   (`os_crypt.encrypted_key`). Both open on the account that encrypted them.
//! - **Linux** — the password comes from libsecret via `secret-tool`, the same
//!   KDF as macOS, and the tag is `v11`.
//!
//! Only the macOS and Windows paths have been verified against real backups.
//! The Linux path is written from the documented scheme and compiles for its
//! target, but running it needs a host of that OS; when the key cannot be read
//! the error says so instead of guessing, and `plain-json-v1` remains the
//! portable fallback.
//!
//! ## What the import keeps, and what it drops
//!
//! Kept: name/host/user/port, password, group, tags, jump host (Netcatty host
//! chains are single-hop here; a longer chain is reported rather than
//! truncated), private keys, startup command, and command snippets.
//!
//! Dropped, and reported: terminal appearance (theme/font/size/charset),
//! `sftpSudo`, vault notes, and port-forwarding rules — this app has no
//! persisted rule store for forwards (`app_state.forwards` is a runtime map),
//! so those are listed with the arguments needed to recreate them instead of
//! being silently discarded.

use crate::store::{self, store_write_lock};
use crate::types::{HostGroup, HostProfile};
use anyhow::{anyhow, Context, Result};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::io::Read;
use std::path::{Path, PathBuf};
use zeroize::Zeroizing;

/// Default Keychain/libsecret service name. Electron derives it from
/// `app.getName()`, which for this app is the lowercase package name.
/// Windows never consults it (DPAPI is the key source), so it is only
/// compiled where the credential store is consulted.
#[cfg(unix)]
const DEFAULT_SAFE_STORAGE_SERVICE: &str = "netcatty Safe Storage";

// ── Envelope and payload ─────────────────────────────────────────────────────

/// One host as Netcatty stores it. Only the fields this importer maps are
/// named; everything else in the record is ignored on purpose, so a Netcatty
/// upgrade that adds fields does not break the import.
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattyHost {
    pub id: String,
    pub label: String,
    pub hostname: String,
    pub port: Option<u16>,
    pub username: String,
    pub password: Option<String>,
    pub group: Option<String>,
    pub tags: Vec<String>,
    pub identity_file_id: Option<String>,
    pub identity_file_paths: Vec<String>,
    pub host_chain: Option<NetcattyHostChain>,
    pub startup_command: Option<String>,
    pub protocol: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattyHostChain {
    pub host_ids: Vec<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattyKey {
    pub id: String,
    pub label: String,
    pub private_key: String,
    pub public_key: Option<String>,
    pub passphrase: Option<String>,
    pub file_path: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattySnippet {
    pub label: String,
    pub command: String,
    pub description: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NetcattyForwardRule {
    pub label: Option<String>,
    /// Netcatty names this field `type`, so it needs an explicit rename.
    #[serde(rename = "type")]
    pub rule_type: Option<String>,
    pub local_port: Option<u16>,
    pub bind_address: Option<String>,
    pub remote_host: Option<String>,
    pub remote_port: Option<u16>,
    pub host_id: Option<String>,
}

/// The subset of Netcatty's `SyncPayload` this importer consumes.
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SyncPayload {
    pub hosts: Vec<NetcattyHost>,
    pub keys: Vec<NetcattyKey>,
    pub snippets: Vec<NetcattySnippet>,
    pub custom_groups: Vec<String>,
    pub port_forwarding_rules: Vec<NetcattyForwardRule>,
}

// ── Options and report ───────────────────────────────────────────────────────

#[derive(Debug, Clone, Default)]
pub struct ImportOptions {
    /// Override the credential-store service name. Needed when the backup was
    /// written by a differently-named build of the app.
    pub service: Option<String>,
    /// Windows OSCrypt only: override the path to Netcatty's `Local State`
    /// file (which carries the DPAPI-wrapped vault key). Defaults to
    /// `%APPDATA%\<Netcatty's user-data dir>\Local State`.
    pub local_state: Option<PathBuf>,
    /// Decode and map everything, write nothing.
    pub dry_run: bool,
    /// Map hosts but leave `password` and `key_path` empty. Keys referenced by
    /// the backup are then not written either.
    pub skip_credentials: bool,
}

/// One planned/applied disposition per source record, including records that
/// share a label or source ID. Contains connection metadata, never key bytes
/// or passwords.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostImportDisposition {
    pub source_id: String,
    pub source_label: String,
    pub hostname: String,
    pub port: u16,
    pub username: Option<String>,
    pub alias: String,
    pub disposition: &'static str,
    pub key_id: Option<String>,
    pub jump_alias: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportReport {
    pub dry_run: bool,
    pub hosts_planned: usize,
    pub hosts_imported: Vec<String>,
    pub hosts_skipped_existing: Vec<String>,
    pub hosts_dispositions: Vec<HostImportDisposition>,
    /// Imported under a suffixed name because the alias was occupied.
    pub hosts_renamed: Vec<(String, String)>,
    pub keys_written: Vec<String>,
    pub keys_skipped_existing: Vec<String>,
    /// Passwords verified as sealed (`SECRET_REF`) in `hosts.json` after the
    /// write. Zero when the backup carried none.
    pub passwords_sealed: usize,
    /// Group ids that had to be registered so the hosts would not be folded
    /// into `default` by the save-time normalizer.
    pub groups_created: Vec<String>,
    pub snippets_imported: Vec<String>,
    pub snippets_skipped_existing: Vec<String>,
    pub jump_hosts_linked: usize,
    /// Non-fatal problems: dropped fields, unreachable key material, chains
    /// that cannot be represented.
    pub warnings: Vec<String>,
    /// Forwarding rules, rendered as the command that recreates each one.
    pub forwards_not_imported: Vec<String>,
}

// ── Entry point ──────────────────────────────────────────────────────────────

/// Read `path`, decode it, and merge it into the configuration.
///
/// Existing hosts win. An alias with the same destination is skipped; a
/// conflicting alias and repeated labels get deterministic suffixes so no
/// distinct source destination is silently omitted.
pub fn import_netcatty_core(path: &Path, options: &ImportOptions) -> Result<ImportReport> {
    let payload = read_backup(path, options)?;

    // Plan first, write second: a dry run must not touch the key directory.
    let mut report = ImportReport {
        dry_run: options.dry_run,
        hosts_planned: payload.hosts.len(),
        ..ImportReport::default()
    };

    // Actual imports plan and apply under the same host/key locks so two
    // concurrent imports cannot claim the same alias or managed key filename.
    // Preview takes no write lock and must not create the config/key directory.
    let config_dir = store::config_dir()?;
    let _config_lock = if options.dry_run {
        None
    } else {
        Some(store_write_lock()?)
    };
    let _keys_lock = if options.dry_run || options.skip_credentials {
        None
    } else {
        Some(store::lock_config_file(".keys.lock")?)
    };
    let existing_config = if config_dir.exists() {
        store::load_config()?
    } else {
        crate::types::AppConfig::default()
    };
    let key_plan = plan_keys(&payload, options, &mut report, &config_dir.join("keys"))?;

    let (hosts, id_to_name) = plan_hosts(
        &payload,
        &key_plan,
        &existing_config.hosts,
        options,
        &mut report,
    );
    let groups = plan_groups(&payload, &hosts, &existing_config.groups);
    report.groups_created = groups.iter().map(|g| g.id.clone()).collect();
    let snippet_plan = plan_snippets(&payload, &mut report);

    collect_dropped(&payload, &id_to_name, &mut report);

    if options.dry_run {
        report.hosts_imported = hosts.iter().map(|h| h.name.clone()).collect();
        report.keys_written = key_plan
            .iter()
            .filter(|key| key.write)
            .map(|key| key.name.clone())
            .collect();
        report.keys_skipped_existing = key_plan
            .iter()
            .filter(|key| !key.write && key.source_path.is_none())
            .map(|key| key.name.clone())
            .collect();
        let snippets = existing_snippet_names();
        for snippet in &snippet_plan {
            if snippets.contains(&snippet.name) {
                report.snippets_skipped_existing.push(snippet.name.clone());
            } else {
                report.snippets_imported.push(snippet.name.clone());
            }
        }
        return Ok(report);
    }

    // Reject early with import-specific guidance before writing any keys.
    // The shared save path also rejects an unencrypted password if locked.
    //
    // An empty automatic store is ready. Preview never initializes it.
    let with_password = hosts.iter().filter(|h| h.password.is_some()).count();
    if with_password > 0 && !crate::secrets::can_store_credentials() {
        let guidance = if crate::secrets::is_initialized() {
            "the credential store exists but is locked — export AGENT2SSH_MASTER_PASSWORD \
             for this command"
        } else {
            "no credential store exists yet — create one with \
             `agent2ssh secrets set-password`, then export AGENT2SSH_MASTER_PASSWORD"
        };
        return Err(anyhow!(
            "{with_password} host(s) in this backup carry passwords, but {guidance}. \
             Importing now would write them into hosts.json in plaintext. \
             Alternatively re-run with --skip-credentials to import everything except \
             the passwords."
        ));
    }

    // Keys are written before the config so a host never points at a file that
    // does not exist yet. A failure here leaves orphan key files at worst —
    // harmless, and re-running the import skips names that already exist.
    for key in &key_plan {
        if key.source_path.is_some() {
            // A reference to an external key is not an embedded private key.
            continue;
        }
        if key.write {
            write_key(key)?;
            report.keys_written.push(key.name.clone());
        } else {
            report.keys_skipped_existing.push(key.name.clone());
        }
    }

    let imported_names: Vec<String> = hosts.iter().map(|h| h.name.clone()).collect();
    {
        let mut config = existing_config;
        // Groups first: the normalizer runs over hosts *and* groups together.
        for group in &groups {
            if !config.groups.iter().any(|existing| existing.id == group.id) {
                config.groups.push(group.clone());
            }
        }
        for host in &hosts {
            config.hosts.push(host.clone());
        }
        config.hosts.sort_by(|a, b| a.name.cmp(&b.name));
        store::save_config_unlocked(&config)?;
    }
    report.hosts_imported = imported_names;

    // Verify against the file, not against `load_config`: that function resolves
    // `SECRET_REF` back to plaintext on load, so it cannot tell a sealed value
    // from a leaked one. Both legacy and content-tagged references are valid.
    if with_password > 0 {
        let path = store::config_dir()?.join("hosts.json");
        let on_disk = std::fs::read_to_string(&path)
            .with_context(|| format!("failed to re-read {}", path.display()))?;
        let disk_config: crate::types::AppConfig = serde_json::from_str(&on_disk)
            .with_context(|| format!("{} is not valid JSON after saving", path.display()))?;
        let leaked = disk_config
            .hosts
            .iter()
            .filter(|h| {
                h.password
                    .as_deref()
                    .is_some_and(|value| !crate::secrets::is_resolvable_secret_ref(value))
            })
            .count();
        if leaked > 0 {
            return Err(anyhow!(
                "{leaked} password(s) landed in hosts.json in plaintext — the credential store \
                 accepted the write but did not seal them. Unlock the store, then re-save the \
                 configuration so the values are migrated."
            ));
        }
        report.passwords_sealed = with_password;
    }

    drop(_keys_lock);
    drop(_config_lock);
    merge_snippets(&snippet_plan, &mut report)?;

    Ok(report)
}

// ── Decoding ─────────────────────────────────────────────────────────────────

// Match the limits of Netcatty's vaultBackupBridge.cjs. A valid backup
// containing history may expand far beyond the compressed size limit.
const MAX_GZIP_BYTES: usize = 25 * 1024 * 1024;
const MAX_JSON_BYTES: usize = 128 * 1024 * 1024;

fn expand_backup(encoded: &[u8], limit: usize) -> Result<Zeroizing<Vec<u8>>> {
    let too_large = || anyhow!("Netcatty compressed payload exceeds 25 MiB");
    if encoded.len() > MAX_GZIP_BYTES.div_ceil(3) * 4 {
        return Err(too_large());
    }
    let compressed = Zeroizing::new(
        base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .context("invalid base64 in compressed Netcatty payload")?,
    );
    if compressed.len() > MAX_GZIP_BYTES {
        return Err(too_large());
    }
    // Read through EOF to check gzip integrity, even if the JSON ends earlier.
    let mut json = Zeroizing::new(Vec::new());
    flate2::read::MultiGzDecoder::new(compressed.as_slice())
        .take(limit as u64 + 1)
        .read_to_end(&mut json)
        .context("invalid or truncated gzip data in Netcatty backup")?;
    if json.len() > limit {
        return Err(anyhow!("expanded Netcatty payload exceeds {limit} bytes"));
    }
    Ok(json)
}

fn read_backup(path: &Path, options: &ImportOptions) -> Result<SyncPayload> {
    read_backup_with(path, |bytes| decode_safe_storage(bytes, options))
}

fn read_backup_with(
    path: &Path,
    decrypt: impl FnOnce(&[u8]) -> Result<Vec<u8>>,
) -> Result<SyncPayload> {
    let raw = std::fs::read_to_string(path)
        .with_context(|| format!("failed to read {}", path.display()))?;
    let value: serde_json::Value = serde_json::from_str(&raw)
        .with_context(|| format!("{} is not valid JSON", path.display()))?;

    // A broken envelope must not be accepted as an empty bare SyncPayload.
    if value.get("payloadData").is_none() && value.get("payloadEncoding").is_none() {
        return serde_json::from_value(value).with_context(|| {
            format!("{} is not a Netcatty backup or SyncPayload", path.display())
        });
    }
    let data = value
        .get("payloadData")
        .and_then(|v| v.as_str())
        .context("Netcatty backup requires a string payloadData")?;

    let encoding = value
        .get("payloadEncoding")
        .and_then(|v| v.as_str())
        .unwrap_or("plain-json-v1");

    let json = match encoding {
        "plain-json-v1" => Zeroizing::new(data.as_bytes().to_vec()),
        "safeStorage-v1" | "safeStorage-gzip-v1" => {
            let ciphertext = base64::engine::general_purpose::STANDARD
                .decode(data)
                .context("payloadData is not valid base64")?;
            let plain = Zeroizing::new(decrypt(&ciphertext)?);
            if encoding == "safeStorage-gzip-v1" {
                expand_backup(&plain, MAX_JSON_BYTES)?
            } else {
                plain
            }
        }
        other => {
            return Err(anyhow!(
                "unsupported payloadEncoding '{other}' (expected plain-json-v1, safeStorage-v1 or safeStorage-gzip-v1)"
            ))
        }
    };

    serde_json::from_slice(&json).context("the decoded payload is not a Netcatty SyncPayload")
}

/// Decrypt Chromium OSCrypt output. Each platform has its own key source but
/// the same call shape, so the tag check lives here and the cipher work is
/// delegated.
fn decode_safe_storage(payload: &[u8], options: &ImportOptions) -> Result<Vec<u8>> {
    #[cfg(target_os = "macos")]
    {
        let service = options
            .service
            .as_deref()
            .unwrap_or(DEFAULT_SAFE_STORAGE_SERVICE);
        let password = keychain_password(service)?;
        let tag = payload
            .get(..3)
            .ok_or_else(|| anyhow!("the encrypted payload is too short to carry a version tag"))?;
        if tag != b"v10" {
            return Err(anyhow!(
                "unsupported OSCrypt tag {:?} (expected v10)",
                String::from_utf8_lossy(tag)
            ));
        }
        return aes_128_cbc_decrypt(&password, &payload[3..]);
    }

    #[cfg(target_os = "windows")]
    {
        // Two generations of Electron safeStorage share the `v10` tag:
        //
        // - Legacy builds DPAPI-protected the JSON directly, so the blob is a
        //   CryptProtectData output (leading `01 00 00 00 D0 8C 9D DF …`).
        // - Modern builds (Electron 42 verified against a real vault backup)
        //   use Chromium's full OSCrypt: the blob is
        //   `[12-byte GCM nonce | AES-256-GCM ciphertext | 16-byte tag]`, and
        //   the 32-byte key is DPAPI-wrapped in the app's `Local State`
        //   (`os_crypt.encrypted_key`, `"DPAPI"`-prefixed base64). Same user +
        //   machine required, which is why a same-account backup still opens.
        let blob = payload.strip_prefix(b"v10").unwrap_or(payload);
        if blob.starts_with(&DPAPI_BLOB_MAGIC) {
            return dpapi_unprotect(blob);
        }
        return oscrypt_windows_unprotect(blob, options.local_state.as_deref());
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let service = options
            .service
            .as_deref()
            .unwrap_or(DEFAULT_SAFE_STORAGE_SERVICE);
        let password = libsecret_password(service)?;
        let tag = payload
            .get(..3)
            .ok_or_else(|| anyhow!("the encrypted payload is too short to carry a version tag"))?;
        if tag != b"v11" && tag != b"v10" {
            return Err(anyhow!(
                "unsupported OSCrypt tag {:?} (expected v10 or v11)",
                String::from_utf8_lossy(tag)
            ));
        }
        return aes_128_cbc_decrypt(&password, &payload[3..]);
    }

    #[allow(unreachable_code)]
    Err(anyhow!(
        "safeStorage decryption is not implemented for this platform; \
         export a plain JSON backup from Netcatty instead"
    ))
}

// ── Cipher primitives ────────────────────────────────────────────────────────

/// PBKDF2-HMAC-SHA1, the derivation Chromium fixes for its OSCrypt key. ~20
/// lines over `hmac` beats adding a KDF crate whose digest major would have to
/// agree with ours.
///
/// `unix` or `test`, because those are its only users: macOS and Linux derive
/// their OSCrypt key this way, while Windows hands the payload to DPAPI and
/// never derives anything. The tests call it directly to pin the RFC 6070
/// vectors, which is the one reason it is still compiled on Windows.
#[cfg(any(unix, test))]
fn pbkdf2_hmac_sha1(password: &[u8], salt: &[u8], iterations: u32, output: &mut [u8]) {
    use hmac::{Hmac, KeyInit, Mac};
    use sha1::Sha1;
    type HmacSha1 = Hmac<Sha1>;

    let iterations = iterations.max(1);
    let mut block: u32 = 1;
    let mut written = 0;
    while written < output.len() {
        let mut mac = HmacSha1::new_from_slice(password).expect("HMAC accepts any key length");
        mac.update(salt);
        mac.update(&block.to_be_bytes());
        let mut u = mac.finalize().into_bytes().to_vec();
        let mut t = u.clone();
        for _ in 1..iterations {
            let mut mac = HmacSha1::new_from_slice(password).expect("HMAC accepts any key length");
            mac.update(&u);
            u = mac.finalize().into_bytes().to_vec();
            for (a, b) in t.iter_mut().zip(u.iter()) {
                *a ^= *b;
            }
        }
        let take = (output.len() - written).min(t.len());
        output[written..written + take].copy_from_slice(&t[..take]);
        written += take;
        block += 1;
    }
}

/// AES-128-CBC with the OSCrypt parameters: key from PBKDF2 over the store
/// password, a fixed sixteen-space IV, PKCS#7 padding. macOS and Linux both
/// use this; Windows hands the payload straight to DPAPI instead.
#[cfg(unix)]
fn aes_128_cbc_decrypt(password: &str, ciphertext: &[u8]) -> Result<Vec<u8>> {
    use aes::cipher::{BlockCipherDecrypt, BlockSizeUser, KeyInit};
    use aes::Aes128;

    const SALT: &[u8] = b"saltysalt";
    const ITERATIONS: u32 = 1003;

    let mut key = [0u8; 16];
    pbkdf2_hmac_sha1(password.as_bytes(), SALT, ITERATIONS, &mut key);
    let iv = [0x20u8; 16];

    let block_size = <Aes128 as BlockSizeUser>::block_size();
    if ciphertext.is_empty() || !ciphertext.len().is_multiple_of(block_size) {
        return Err(anyhow!(
            "the encrypted body is not a whole number of AES blocks"
        ));
    }
    let cipher = Aes128::new_from_slice(&key).map_err(|_| anyhow!("invalid AES key length"))?;

    let mut previous = iv.to_vec();
    let mut plain = Vec::with_capacity(ciphertext.len());
    for chunk in ciphertext.chunks_exact(block_size) {
        let mut block = chunk.to_vec();
        // `chunks_exact(block_size)` guarantees the length, so this cannot fail;
        // the conversion is `TryFrom` because `from_mut_slice` is deprecated.
        let block_ref: &mut aes::cipher::Block<Aes128> = block
            .as_mut_slice()
            .try_into()
            .map_err(|_| anyhow!("AES block has the wrong length"))?;
        cipher.decrypt_block(block_ref);
        for (index, byte) in block.iter().enumerate() {
            plain.push(byte ^ previous[index]);
        }
        previous = chunk.to_vec();
    }

    let pad = *plain
        .last()
        .ok_or_else(|| anyhow!("the decrypted payload is empty"))? as usize;
    if pad == 0
        || pad > block_size
        || pad > plain.len()
        || plain[plain.len() - pad..]
            .iter()
            .any(|b| *b as usize != pad)
    {
        return Err(anyhow!(
            "the store password did not decrypt this payload (padding is invalid) — \
             the backup may come from a different app name or another machine"
        ));
    }
    plain.truncate(plain.len() - pad);
    Ok(plain)
}

// ── Platform key sources ─────────────────────────────────────────────────────

/// How long to wait for the OS credential store before giving up.
///
/// Reading the key can raise an interactive prompt (macOS shows `SecurityAgent`
/// the first time a given binary asks, or after "Allow once" expires). Without a
/// deadline a scripted import would hang forever with nothing on stdout to
/// explain why, so the wait is bounded and the timeout says what to approve.
#[cfg(unix)]
const KEY_LOOKUP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

/// Run `program` with `args`, returning its stdout, and give up after
/// [`KEY_LOOKUP_TIMEOUT`].
#[cfg(unix)]
fn run_with_timeout(program: &str, args: &[&str], hint: &str) -> Result<Vec<u8>> {
    use std::io::Read;
    use std::process::{Command, Stdio};
    use std::time::Instant;

    let mut child = Command::new(program)
        .args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .with_context(|| format!("failed to run `{program}`"))?;

    let deadline = Instant::now() + KEY_LOOKUP_TIMEOUT;
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < deadline => {
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(anyhow!(
                    "`{program}` did not answer within {}s. {hint}",
                    KEY_LOOKUP_TIMEOUT.as_secs()
                ));
            }
            Err(error) => {
                return Err(error).with_context(|| format!("failed to wait for `{program}`"))
            }
        }
    }

    // The child has exited, so draining the pipes cannot block on it.
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    if let Some(mut pipe) = child.stdout.take() {
        pipe.read_to_end(&mut stdout).ok();
    }
    if let Some(mut pipe) = child.stderr.take() {
        pipe.read_to_end(&mut stderr).ok();
    }
    let status = child.wait()?;
    if !status.success() {
        return Err(anyhow!(
            "`{program}` failed ({}): {}",
            status,
            String::from_utf8_lossy(&stderr).trim()
        ));
    }
    Ok(stdout)
}

#[cfg(target_os = "macos")]
fn keychain_password(service: &str) -> Result<String> {
    let stdout = match run_with_timeout(
        "security",
        &["find-generic-password", "-s", service, "-w"],
        "macOS is most likely showing a Keychain access prompt for this binary — approve it \
         (choosing \"Always Allow\" makes later runs silent), then re-run the import. \
         Running `security find-generic-password -s \"<service>\" -w` once in a terminal \
         does the same thing.",
    ) {
        Ok(stdout) => stdout,
        Err(error) => {
            return Err(error.context(format!(
                "no readable Keychain entry named '{service}' — the backup may have been \
                 encrypted on another machine, or by a build with a different app name. \
                 Pass --service <name> to override, or export a plain JSON backup from Netcatty."
            )))
        }
    };
    Ok(String::from_utf8(stdout)
        .context("the Keychain password is not UTF-8")?
        .trim()
        .to_string())
}

#[cfg(all(unix, not(target_os = "macos")))]
fn libsecret_password(service: &str) -> Result<String> {
    let stdout = match run_with_timeout(
        "secret-tool",
        &["lookup", "application", service],
        "the desktop keyring may be prompting for unlock; unlock it and re-run the import.",
    ) {
        Ok(stdout) => stdout,
        Err(error) => {
            return Err(error.context(format!(
                "libsecret has no readable entry for '{service}'. Pass --service <name> to \
                 override, or export a plain JSON backup from Netcatty."
            )))
        }
    };
    if stdout.is_empty() {
        return Err(anyhow!(
            "libsecret returned an empty password for '{service}'"
        ));
    }
    Ok(String::from_utf8(stdout)
        .context("the libsecret password is not UTF-8")?
        .trim()
        .to_string())
}

#[cfg(target_os = "windows")]
fn dpapi_unprotect(blob: &[u8]) -> Result<Vec<u8>> {
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{CryptUnprotectData, CRYPT_INTEGER_BLOB};

    // Not `mut`: the API takes this blob by `*const`, so only the cast to the
    // struct's `*mut u8` field type is needed, not a mutable binding.
    let input = CRYPT_INTEGER_BLOB {
        cbData: blob.len() as u32,
        pbData: blob.as_ptr() as *mut u8,
    };
    let mut output = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: std::ptr::null_mut(),
    };
    // SAFETY: both blobs point at live buffers for the duration of the call;
    // the output buffer is allocated by the API and released with LocalFree.
    let ok = unsafe {
        CryptUnprotectData(
            &input as *const _,
            std::ptr::null_mut(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            0,
            &mut output as *mut _,
        )
    };
    if ok == 0 {
        return Err(anyhow!(
            "DPAPI could not unseal the payload — it was encrypted under another Windows \
             user or machine. Export a plain JSON backup from Netcatty instead."
        ));
    }
    // SAFETY: on success the API set pbData/cbData to a LocalAlloc'd buffer.
    let plain = unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) };
    let owned = plain.to_vec();
    unsafe {
        LocalFree(output.pbData.cast());
    }
    Ok(owned)
}

/// Leading bytes of every `CryptProtectData` output blob.
#[cfg(target_os = "windows")]
const DPAPI_BLOB_MAGIC: [u8; 20] = [
    0x01, 0x00, 0x00, 0x00, 0xD0, 0x8C, 0x9D, 0xDF, 0x01, 0x15, 0xD1, 0x11, 0x8C, 0x7A, 0x00, 0xC0,
    0x4F, 0xC2, 0x97, 0xEB,
];

/// Decrypt a modern-Electron OSCrypt blob on Windows.
///
/// The blob is `[12-byte GCM nonce | AES-256-GCM ciphertext | 16-byte tag]`;
/// the 32-byte key is DPAPI-wrapped inside the app's `Local State` under
/// `os_crypt.encrypted_key` (`"DPAPI"`-prefixed base64). Verified end-to-end
/// against a real Netcatty vault backup (Electron 42 / Chrome 148).
#[cfg(target_os = "windows")]
fn oscrypt_windows_unprotect(blob: &[u8], local_state: Option<&Path>) -> Result<Vec<u8>> {
    use aes_gcm::aead::{Aead, KeyInit};
    use aes_gcm::{Aes256Gcm, Key, Nonce};

    const NONCE_LEN: usize = 12;
    const TAG_LEN: usize = 16;
    if blob.len() < NONCE_LEN + TAG_LEN + 1 {
        return Err(anyhow!(
            "the safeStorage payload is too short to be either a DPAPI blob or an \
             OSCrypt GCM message ({} bytes after the version tag)",
            blob.len()
        ));
    }
    let (nonce, rest) = blob.split_at(NONCE_LEN);
    let (ciphertext, tag) = rest.split_at(rest.len() - TAG_LEN);
    let mut nonce_bytes = [0u8; NONCE_LEN];
    nonce_bytes.copy_from_slice(nonce);

    let key = oscrypt_windows_key(local_state)?;
    let key = Key::<Aes256Gcm>::from(key);
    let cipher = Aes256Gcm::new(&key);
    let mut message = ciphertext.to_vec();
    message.extend_from_slice(tag);
    cipher
        .decrypt(&Nonce::from(nonce_bytes), message.as_slice())
        .map_err(|_| {
            anyhow!(
                "the OSCrypt payload failed AES-GCM authentication — the backup was most \
                 likely encrypted under another Windows user or machine (or Netcatty has \
                 reinstalled under a rebuilt profile). Export a plain JSON backup from \
                 Netcatty on the machine that owns the data instead."
            )
        })
}

/// Read and DPAPI-unprotect the 32-byte OSCrypt vault key.
#[cfg(target_os = "windows")]
fn oscrypt_windows_key(local_state: Option<&Path>) -> Result<[u8; 32]> {
    let path = match local_state {
        Some(path) => path.to_path_buf(),
        None => default_local_state_path()?,
    };
    let raw = std::fs::read_to_string(&path).with_context(|| {
        format!(
            "failed to read Netcatty's Local State at {} — Netcatty must have run under \
             this Windows account at least once for the key to exist",
            path.display()
        )
    })?;
    let value: serde_json::Value = serde_json::from_str(&raw)
        .with_context(|| format!("{} is not valid JSON", path.display()))?;
    let encoded = value
        .get("os_crypt")
        .and_then(|os| os.get("encrypted_key"))
        .and_then(|key| key.as_str())
        .ok_or_else(|| {
            anyhow!(
                "{} carries no os_crypt.encrypted_key — this Netcatty build predates the \
                 OSCrypt key file, or the profile was created under another account",
                path.display()
            )
        })?;
    let wrapped = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .context("os_crypt.encrypted_key is not valid base64")?;
    let wrapped = wrapped
        .strip_prefix(b"DPAPI")
        .ok_or_else(|| anyhow!("os_crypt.encrypted_key is missing the DPAPI prefix"))?;
    let key = dpapi_unprotect(wrapped)
        .context("the OSCrypt key could not be DPAPI-unprotected under this account")?;
    key.try_into().map_err(|shorter: Vec<u8>| {
        anyhow!(
            "the DPAPI-unprotected OSCrypt key is {} bytes, expected 32",
            shorter.len()
        )
    })
}

/// `%APPDATA%\netcatty\Local State` — Electron's user-data dir for Netcatty.
#[cfg(target_os = "windows")]
fn default_local_state_path() -> Result<PathBuf> {
    let appdata = std::env::var("APPDATA")
        .map_err(|_| anyhow!("APPDATA is not set — cannot locate Netcatty's Local State"))?;
    Ok(PathBuf::from(appdata).join("netcatty").join("Local State"))
}

// ── Planning ─────────────────────────────────────────────────────────────────

struct PlannedKey {
    /// Netcatty's key id, kept so a host's `identityFileId` resolves to the
    /// right plan even when an earlier key was skipped.
    id: String,
    name: String,
    private_key: String,
    public_key: Option<String>,
    /// Set when the backup referenced an on-disk key instead of embedding it.
    source_path: Option<PathBuf>,
    write: bool,
}

/// Existing aliases with numbered suffixes are considered even across gaps.
/// This keeps an unchanged source idempotent after an intermediate alias is removed.
fn suffixed_aliases<'a>(base: &str, names: impl Iterator<Item = &'a str>) -> Vec<&'a str> {
    let mut matches: Vec<_> = names
        .filter_map(|name| {
            if name == base {
                return Some((1, name));
            }
            let suffix = name.strip_prefix(base)?.strip_prefix('-')?;
            let number: usize = suffix.parse().ok()?;
            (number >= 2 && suffix == number.to_string()).then_some((number, name))
        })
        .collect();
    matches.sort_unstable_by_key(|(number, _)| *number);
    matches.into_iter().map(|(_, name)| name).collect()
}

fn plan_keys(
    payload: &SyncPayload,
    options: &ImportOptions,
    report: &mut ImportReport,
    directory: &Path,
) -> Result<Vec<PlannedKey>> {
    if options.skip_credentials {
        return Ok(Vec::new());
    }
    let existing: HashSet<String> = match std::fs::read_dir(directory) {
        Ok(entries) => entries
            .map(|entry| entry.map(|entry| entry.file_name().to_string_lossy().into_owned()))
            .collect::<std::io::Result<_>>()?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => HashSet::new(),
        Err(error) => return Err(error.into()),
    };
    let mut occupied = existing.clone();
    // An orphan public half also occupies its pair's alias.
    for name in &existing {
        if let Some(name) = name.strip_suffix(".pub") {
            occupied.insert(name.to_owned());
        }
    }
    let mut assigned = HashSet::new();
    let mut planned = Vec::new();
    for key in &payload.keys {
        let embedded = !key.private_key.trim().is_empty();
        if !embedded && key.file_path.is_none() {
            report.warnings.push(format!(
                "key '{}' carries neither private key material nor a file path; skipped",
                key.label
            ));
            continue;
        }
        let base = sanitize_name(&key.label, "netcatty-key");
        if !embedded
            && key
                .file_path
                .as_ref()
                .is_some_and(|path| !Path::new(&crate::path_resolver::expand_tilde(path)).is_file())
        {
            report.warnings.push(format!(
                "key '{}' references a file that is unavailable on this machine",
                key.label
            ));
        }
        let (name, write) = if embedded {
            let matching = suffixed_aliases(&base, existing.iter().map(String::as_str))
                .into_iter()
                .find(|name| {
                    !assigned.contains(*name)
                        && std::fs::read_to_string(directory.join(name))
                            .is_ok_and(|current| current.trim() == key.private_key.trim())
                });
            let chosen = matching
                .map(str::to_owned)
                .unwrap_or_else(|| unique_name(&base, &occupied));
            if chosen != base && matching.is_none() {
                report.warnings.push(format!(
                    "key '{}' conflicts with an existing name; imported as '{}'",
                    key.label, chosen
                ));
            }
            occupied.insert(chosen.clone());
            assigned.insert(chosen.clone());
            (chosen, matching.is_none())
        } else {
            (base, false)
        };
        planned.push(PlannedKey {
            id: key.id.clone(),
            name,
            private_key: key.private_key.clone(),
            public_key: key.public_key.clone(),
            source_path: if embedded {
                None
            } else {
                key.file_path.as_ref().map(PathBuf::from)
            },
            write,
        });
    }
    Ok(planned)
}

fn write_key(key: &PlannedKey) -> Result<()> {
    let dir = store::config_dir()?.join("keys");
    std::fs::create_dir_all(&dir)?;
    let private_path = dir.join(&key.name);
    store::write_private_text(&private_path, &key.private_key)
        .with_context(|| format!("failed to write {}", private_path.display()))?;
    if let Some(public) = &key.public_key {
        let public_path = dir.join(format!("{}.pub", key.name));
        std::fs::write(&public_path, format!("{}\n", public.trim()))
            .with_context(|| format!("failed to write {}", public_path.display()))?;
    }
    Ok(())
}

/// Compare the first represented jump hop recursively, as well as a source
/// key reference when present. Distinct connection routes must not be skipped
/// merely because they share an alias, endpoint and login name.
#[allow(clippy::too_many_arguments)]
fn host_route_matches<'a>(
    mut source: &'a NetcattyHost,
    mut existing: &'a HostProfile,
    payload: &'a SyncPayload,
    by_name: &HashMap<&str, &'a HostProfile>,
    options: &ImportOptions,
    keys: &HashMap<&str, &PlannedKey>,
    key_dir: Option<&Path>,
) -> bool {
    let mut seen = HashSet::new();
    loop {
        if existing.host != source.hostname
            || existing.port.unwrap_or(22) != source.port.unwrap_or(22)
            || existing.user != non_empty(&source.username)
            || existing.proxy_id.is_some()
        {
            return false;
        }
        if !options.skip_credentials {
            let source_key = source.identity_file_paths.first().cloned().or_else(|| {
                source
                    .identity_file_id
                    .as_deref()
                    .and_then(|id| keys.get(id))
                    .map(|key| {
                        key.source_path
                            .as_ref()
                            .map(|path| path.display().to_string())
                            .unwrap_or_else(|| {
                                key_dir
                                    .map(|directory| {
                                        directory.join(&key.name).display().to_string()
                                    })
                                    .unwrap_or_else(|| key.name.clone())
                            })
                    })
            });
            if source_key.is_some() && existing.key_path != source_key {
                return false;
            }
        }
        // A cyclic/overlong source route is still the same imported record
        // when re-imported; connection validation rejects unusable chains.
        if !seen.insert((source.id.as_str(), existing.name.as_str())) {
            return true;
        }
        let source_jump = source
            .host_chain
            .as_ref()
            .and_then(|chain| chain.host_ids.first())
            .and_then(|id| {
                payload
                    .hosts
                    .iter()
                    .find(|host| !host.id.is_empty() && host.id == *id)
            });
        match (source_jump, existing.jump_host.as_deref()) {
            (None, None) => return true,
            (Some(jump), Some(alias)) => {
                let Some(existing_jump) = by_name.get(alias) else {
                    return false;
                };
                source = jump;
                existing = existing_jump;
            }
            _ => return false,
        }
    }
}

/// Build the host profiles and the id→final-name map a jump host resolves
/// through.
fn plan_hosts(
    payload: &SyncPayload,
    keys: &[PlannedKey],
    existing: &[HostProfile],
    options: &ImportOptions,
    report: &mut ImportReport,
) -> (Vec<HostProfile>, HashMap<String, String>) {
    let key_by_id: HashMap<&str, &PlannedKey> = keys
        .iter()
        .map(|planned| (planned.id.as_str(), planned))
        .collect();
    let key_dir = store::config_dir().map(|d| d.join("keys")).ok();

    // A matching destination is an existing import; an alias alone is not
    // enough. Reserve each name once per source record so repeated labels
    // and repeated imports get the same deterministic suffixes.
    let mut id_to_name: HashMap<String, String> = HashMap::new();
    let by_name: HashMap<_, _> = existing
        .iter()
        .map(|host| (host.name.as_str(), host))
        .collect();
    let mut assigned = HashSet::new();
    let mut planned_names = Vec::with_capacity(payload.hosts.len());
    for host in &payload.hosts {
        let base = sanitize_name(&host.label, "netcatty-host");
        let matching = suffixed_aliases(&base, by_name.keys().copied())
            .into_iter()
            .find(|name| {
                !assigned.contains(*name)
                    && host_route_matches(
                        host,
                        by_name[*name],
                        payload,
                        &by_name,
                        options,
                        &key_by_id,
                        key_dir.as_deref(),
                    )
            });
        let name = if let Some(existing) = matching {
            existing.to_owned()
        } else {
            let mut taken: HashSet<String> = by_name.keys().map(|name| name.to_string()).collect();
            taken.extend(assigned.iter().cloned());
            unique_name(&base, &taken)
        };
        assigned.insert(name.clone());
        if name != base && !by_name.contains_key(name.as_str()) {
            report
                .hosts_renamed
                .push((host.label.clone(), name.clone()));
        }
        if !host.id.is_empty() {
            if id_to_name.contains_key(&host.id) {
                report.warnings.push(format!(
                    "duplicate source host id '{}' (label '{}'); dependencies use its first record",
                    host.id, host.label
                ));
            } else {
                id_to_name.insert(host.id.clone(), name.clone());
            }
        }
        planned_names.push(name);
    }

    let mut profiles = Vec::new();
    for (host, name) in payload.hosts.iter().zip(planned_names) {
        let existing = by_name.contains_key(name.as_str());
        let mut key_path = None;
        if !options.skip_credentials {
            // An explicit path wins: it is what the user's own ssh setup reads.
            if let Some(path) = host.identity_file_paths.first() {
                key_path = Some(path.clone());
            } else if let Some(id) = &host.identity_file_id {
                match key_by_id.get(id.as_str()) {
                    Some(planned) => {
                        key_path = Some(match &planned.source_path {
                            Some(source) => source.display().to_string(),
                            None => key_dir
                                .as_ref()
                                .map(|d| d.join(&planned.name).display().to_string())
                                .unwrap_or_else(|| planned.name.clone()),
                        });
                    }
                    None => report.warnings.push(format!(
                        "host '{}' references key id '{id}', which the backup does not contain",
                        host.label
                    )),
                }
            }
        }

        let jump_host = host
            .host_chain
            .as_ref()
            .and_then(|chain| chain.host_ids.first())
            .and_then(|id| id_to_name.get(id).cloned());
        if jump_host.is_some() && !existing {
            report.jump_hosts_linked += 1;
        }
        if let Some(chain) = &host.host_chain {
            if let Some(id) = chain.host_ids.first().filter(|_| jump_host.is_none()) {
                report.warnings.push(format!(
                    "host '{}' references missing jump host id '{id}'",
                    host.label
                ));
            }
            if chain.host_ids.len() > 1 {
                report.warnings.push(format!(
                    "host '{}' has a {}-hop chain; only the first hop was kept \
                     (this app's jump_host is a single alias)",
                    host.label,
                    chain.host_ids.len()
                ));
            }
        }

        report.hosts_dispositions.push(HostImportDisposition {
            source_id: host.id.clone(),
            source_label: host.label.clone(),
            hostname: host.hostname.clone(),
            port: host.port.unwrap_or(22),
            username: non_empty(&host.username),
            alias: name.clone(),
            disposition: if existing {
                "skipped_existing"
            } else {
                "imported"
            },
            key_id: host.identity_file_id.clone(),
            jump_alias: jump_host.clone(),
        });
        if existing {
            report.hosts_skipped_existing.push(name);
            continue;
        }
        profiles.push(HostProfile {
            ai_allowed: true,
            name,
            host: host.hostname.clone(),
            user: non_empty(&host.username),
            port: host.port,
            key_path,
            password: if options.skip_credentials {
                None
            } else {
                host.password.clone().filter(|p| !p.is_empty())
            },
            jump_host,
            proxy_id: None,
            risk_override: None,
            tags: host.tags.clone(),
            group: host
                .group
                .clone()
                .filter(|g| !g.trim().is_empty())
                .unwrap_or_else(crate::types::default_host_group),
            env: None,
            role: None,
            owner: None,
            init_command: host
                .startup_command
                .clone()
                .filter(|c| !c.trim().is_empty()),
            passphrase: None,
        });
    }
    (profiles, id_to_name)
}

/// Register the groups the imported hosts refer to.
///
/// `normalize_config` resets any host whose `group` is not a registered
/// `HostGroup` id, so writing hosts without their groups would silently move
/// every one of them into `default` — `hosts.json` would look imported while
/// the organization the backup encoded was gone.
fn plan_groups(
    payload: &SyncPayload,
    hosts: &[HostProfile],
    existing: &[HostGroup],
) -> Vec<HostGroup> {
    let default_group = crate::types::default_host_group();
    let mut wanted: Vec<String> = payload.custom_groups.clone();
    wanted.extend(hosts.iter().map(|h| h.group.clone()));
    wanted.retain(|group| {
        let trimmed = group.trim();
        !trimmed.is_empty() && trimmed != default_group
    });
    wanted.sort();
    wanted.dedup();

    let taken: HashSet<String> = existing.iter().map(|g| g.id.clone()).collect();
    let mut order = existing.iter().map(|g| g.sort_order).max().unwrap_or(0);
    let mut planned = Vec::new();
    for id in wanted {
        if taken.contains(&id) {
            continue;
        }
        order += 1;
        planned.push(HostGroup {
            id: id.clone(),
            name: id,
            color: crate::types::default_group_color(),
            sort_order: order,
        });
    }
    planned
}

fn plan_snippets(
    payload: &SyncPayload,
    report: &mut ImportReport,
) -> Vec<crate::snippets::Snippet> {
    let mut used: HashSet<String> = HashSet::new();
    let mut planned = Vec::new();
    for snippet in &payload.snippets {
        if snippet.command.trim().is_empty() {
            report.warnings.push(format!(
                "snippet '{}' has an empty command; skipped",
                snippet.label
            ));
            continue;
        }
        let name = unique_name(&sanitize_name(&snippet.label, "netcatty-snippet"), &used);
        used.insert(name.clone());
        planned.push(crate::snippets::Snippet {
            name,
            command: snippet.command.clone(),
            description: snippet.description.clone().filter(|d| !d.trim().is_empty()),
            favorite: None,
            params: None,
        });
    }
    planned
}

fn merge_snippets(planned: &[crate::snippets::Snippet], report: &mut ImportReport) -> Result<()> {
    if planned.is_empty() {
        return Ok(());
    }
    let mut existing = crate::snippets::load_snippets()?;
    let mut names: HashSet<String> = existing.iter().map(|s| s.name.clone()).collect();
    for snippet in planned {
        if names.contains(&snippet.name) {
            report.snippets_skipped_existing.push(snippet.name.clone());
            continue;
        }
        names.insert(snippet.name.clone());
        existing.push(snippet.clone());
        report.snippets_imported.push(snippet.name.clone());
    }
    crate::snippets::save_snippets(&existing)?;
    Ok(())
}

fn existing_snippet_names() -> HashSet<String> {
    crate::snippets::load_snippets()
        .map(|list| list.into_iter().map(|s| s.name).collect())
        .unwrap_or_default()
}

fn collect_dropped(
    payload: &SyncPayload,
    id_to_name: &HashMap<String, String>,
    report: &mut ImportReport,
) {
    for rule in &payload.port_forwarding_rules {
        let host = rule
            .host_id
            .as_ref()
            .and_then(|id| id_to_name.get(id))
            .cloned()
            .unwrap_or_else(|| "<unknown host>".to_string());
        let bind = rule.bind_address.as_deref().unwrap_or("127.0.0.1");
        let local = rule
            .local_port
            .map(|p| p.to_string())
            .unwrap_or_else(|| "?".to_string());
        let remote = format!(
            "{}:{}",
            rule.remote_host.as_deref().unwrap_or("?"),
            rule.remote_port
                .map(|p| p.to_string())
                .unwrap_or_else(|| "?".to_string())
        );
        report.forwards_not_imported.push(format!(
            "{}: agent2ssh forward start {host} --local {bind}:{local} --remote {remote}",
            rule.label.as_deref().unwrap_or("forward")
        ));
    }
    if !payload.port_forwarding_rules.is_empty() {
        report.warnings.push(format!(
            "{} port-forwarding rule(s) were not imported: this app keeps forwards in \
             runtime state, not in configuration. Run the printed commands to recreate them.",
            payload.port_forwarding_rules.len()
        ));
    }
}

// ── Helpers ──────────────────────────────────────────────────────────────────

fn non_empty(value: &str) -> Option<String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// Keep names usable as both a host alias and (for keys) a filename.
fn sanitize_name(raw: &str, fallback: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .map(|c| {
            if c == '/' || c == '\\' || c.is_control() {
                '-'
            } else {
                c
            }
        })
        .collect();
    let cleaned = cleaned.trim().trim_matches('.').to_string();
    if cleaned.is_empty() {
        fallback.to_string()
    } else {
        cleaned
    }
}

fn unique_name(base: &str, taken: &HashSet<String>) -> String {
    if !taken.contains(base) {
        return base.to_string();
    }
    for suffix in 2usize.. {
        let candidate = format!("{base}-{suffix}");
        if !taken.contains(&candidate) {
            return candidate;
        }
    }
    unreachable!("a finite set cannot occupy every alias suffix")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// RFC 6070 vector 1: P="password", S="salt", c=1, dkLen=20.
    #[test]
    fn pbkdf2_matches_rfc6070() {
        let mut out = [0u8; 20];
        pbkdf2_hmac_sha1(b"password", b"salt", 1, &mut out);
        assert_eq!(
            out.to_vec(),
            vec![
                0x0c, 0x60, 0xc8, 0x0f, 0x96, 0x1f, 0x0e, 0x71, 0xf3, 0xa9, 0xb5, 0x24, 0xaf, 0x60,
                0x12, 0x06, 0x2f, 0xe0, 0x37, 0xa6
            ]
        );
    }

    /// RFC 6070 vector 2: c=2.
    #[test]
    fn pbkdf2_matches_rfc6070_with_two_iterations() {
        let mut out = [0u8; 20];
        pbkdf2_hmac_sha1(b"password", b"salt", 2, &mut out);
        assert_eq!(
            out.to_vec(),
            vec![
                0xea, 0x6c, 0x01, 0x4d, 0xc7, 0x2d, 0x6f, 0x8c, 0xcd, 0x1e, 0xd9, 0x2a, 0xce, 0x1d,
                0x41, 0xf0, 0xd8, 0xde, 0x89, 0x57
            ]
        );
    }

    #[test]
    fn sanitize_strips_path_separators_and_falls_back() {
        assert_eq!(sanitize_name("a/b\\c", "fallback"), "a-b-c");
        assert_eq!(sanitize_name("   ", "fallback"), "fallback");
        assert_eq!(sanitize_name("../etc/passwd", "f"), "-etc-passwd");
    }

    #[test]
    fn unique_name_suffixes_within_a_batch() {
        let mut taken = HashSet::new();
        taken.insert("web".to_string());
        assert_eq!(unique_name("web", &taken), "web-2");
        taken.insert("web-2".to_string());
        assert_eq!(unique_name("web", &taken), "web-3");
        assert_eq!(unique_name("db", &taken), "db");
    }

    #[test]
    fn bare_payload_without_envelope_is_accepted() {
        let dir = std::env::temp_dir().join(format!("netcatty-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("payload.json");
        std::fs::write(
            &path,
            r#"{"hosts":[{"id":"1","label":"web","hostname":"example.test","username":"root","port":2222}],"keys":[],"snippets":[]}"#,
        )
        .unwrap();
        let payload = read_backup(&path, &ImportOptions::default()).unwrap();
        assert_eq!(payload.hosts.len(), 1);
        assert_eq!(payload.hosts[0].port, Some(2222));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn plain_json_envelope_is_decoded_without_any_credential_store() {
        let dir = std::env::temp_dir().join(format!("netcatty-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("backup.json");
        let payload = r#"{"hosts":[{"id":"9","label":"db","hostname":"db.test","username":"admin"}],"keys":[],"snippets":[]}"#;
        std::fs::write(
            &path,
            serde_json::json!({
                "formatVersion": 1,
                "payloadEncoding": "plain-json-v1",
                "payloadData": payload,
            })
            .to_string(),
        )
        .unwrap();
        let decoded = read_backup(&path, &ImportOptions::default()).unwrap();
        assert_eq!(decoded.hosts.len(), 1);
        assert_eq!(decoded.hosts[0].label, "db");
        std::fs::remove_dir_all(&dir).ok();
    }

    fn gzip(data: &[u8]) -> Vec<u8> {
        use std::io::Write;
        let mut writer = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        writer.write_all(data).unwrap();
        writer.finish().unwrap()
    }

    #[test]
    fn encrypted_envelopes_use_the_same_payload_mapping() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("backup.json");
        let payload = serde_json::json!({
            "hosts": [{"label": "测试机", "hostname": "127.0.0.1", "port": 2222}],
            "snippets": [{"label": "检查", "command": "echo ok"}],
            "customGroups": ["测试"]
        })
        .to_string();
        let b64 = base64::engine::general_purpose::STANDARD;
        for encoding in ["safeStorage-v1", "safeStorage-gzip-v1"] {
            let record = serde_json::json!({
                "payloadEncoding": encoding,
                "payloadData": b64.encode(b"synthetic-envelope")
            });
            std::fs::write(&path, record.to_string()).unwrap();
            let decoded = read_backup_with(&path, |ciphertext| {
                assert_eq!(ciphertext, b"synthetic-envelope");
                Ok(if encoding == "safeStorage-gzip-v1" {
                    b64.encode(gzip(payload.as_bytes())).into_bytes()
                } else {
                    payload.as_bytes().to_vec()
                })
            })
            .unwrap();
            assert_eq!(decoded.hosts[0].label, "测试机");
            assert_eq!(decoded.hosts[0].port, Some(2222));
            assert_eq!(decoded.custom_groups, ["测试"]);
            assert_eq!(decoded.snippets[0].command, "echo ok");
        }
    }

    #[test]
    fn gzip_checks_the_trailer_and_limits_actual_output() {
        let b64 = base64::engine::general_purpose::STANDARD;
        let mut bytes = gzip(b"12345678");
        assert_eq!(
            expand_backup(b64.encode(&bytes).as_bytes(), 8)
                .unwrap()
                .as_slice(),
            b"12345678"
        );
        assert!(expand_backup(b64.encode(&bytes).as_bytes(), 7).is_err());
        assert!(expand_backup(b"bad base64!", 8).is_err());
        assert!(expand_backup(b64.encode(b"not gzip").as_bytes(), 8).is_err());
        bytes.pop();
        assert!(expand_backup(b64.encode(&bytes).as_bytes(), 8).is_err());
    }

    #[test]
    fn malformed_compressed_envelope_cannot_import_as_empty() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("backup.json");
        for data in [serde_json::Value::Null, serde_json::json!("not!base64")] {
            let record =
                serde_json::json!({"payloadEncoding":"safeStorage-gzip-v1","payloadData":data});
            std::fs::write(&path, record.to_string()).unwrap();
            assert!(
                read_backup_with(&path, |_| panic!("invalid envelope reached safeStorage"))
                    .is_err()
            );
        }
    }

    #[test]
    fn unknown_encoding_is_named_in_the_error() {
        let dir = std::env::temp_dir().join(format!("netcatty-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("backup.json");
        std::fs::write(
            &path,
            serde_json::json!({
                "payloadEncoding": "future-v9",
                "payloadData": "AAAA",
            })
            .to_string(),
        )
        .unwrap();
        let err = read_backup(&path, &ImportOptions::default()).unwrap_err();
        assert!(
            err.to_string().contains("future-v9"),
            "the error should name the unsupported encoding: {err}"
        );
        std::fs::remove_dir_all(&dir).ok();
    }
}
