use anyhow::{Context, Result};
use fs2::FileExt;
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard},
};

use crate::app_state::app_state;
use crate::host_context::identity::{self, Publication, SaveIntent};
use crate::types::{
    default_host_group, default_host_groups, AppConfig, AuditDecision, AuditEntry, AuditFilter,
    ExecResult, HostProfile, RiskLevel,
};

pub(crate) mod host_privilege;
pub(crate) mod password_clear;

// Process-local config file write lock, delegated to AppState (P2 #5).
pub fn hosts_lock() -> &'static Mutex<()> {
    &app_state().store_lock
}

type HostLabelMap =
    std::collections::HashMap<String, (Option<String>, Option<String>, Option<String>)>;

pub struct StoreWriteGuard {
    _process_guard: MutexGuard<'static, ()>,
    _file_guard: FileLockGuard,
}

pub struct FileLockGuard {
    _file: File,
}

/// Acquire `.hosts.lock` and resolve any commit left behind by a crashed
/// writer before another write proceeds.
///
/// This is the cross-process half of [`store_write_lock`]. Async paths (WebDAV
/// pull) call it directly: a `std::sync::MutexGuard` cannot be held across an
/// await, but the advisory file lock still serializes them with every other
/// writer because all writers use this same `.hosts.lock` file.
pub fn hosts_file_lock() -> Result<FileLockGuard> {
    let guard = lock_config_file_raw(".hosts.lock", false)?;
    let recovery = crate::store_commit::recover_all_under_hosts_lock()
        .context("failed to recover a pending local configuration commit")?;
    if recovery.replayed {
        HOSTS_CACHE.invalidate();
    }
    Ok(guard)
}

pub fn store_write_lock() -> Result<StoreWriteGuard> {
    let process_guard = hosts_lock()
        .lock()
        .map_err(|_| anyhow::anyhow!("store lock poisoned"))?;
    let file_guard = hosts_file_lock()?;
    Ok(StoreWriteGuard {
        _process_guard: process_guard,
        _file_guard: file_guard,
    })
}

fn audit_write_lock() -> Result<FileLockGuard> {
    lock_config_file(".audit.lock")
}

/// Acquire an exclusive cross-process advisory lock backed by a dedicated lock
/// file under the config dir (e.g. `.hosts.lock`, `.audit.lock`, `.app_log.lock`).
/// Held by the returned guard until it drops. Use this — not only a process-local
/// `Mutex` — whenever a file under `~/.agent2ssh/` is written by more than one of
/// the CLI/MCP/daemon/desktop processes, so concurrent writers cannot interleave
/// or race a rotation.
pub fn lock_config_file(name: &str) -> Result<FileLockGuard> {
    lock_with_v2_recovery(name, false)
}

/// Shared readers wait for a V2 generation already publishing or recover it
/// before they can open its files. Legacy recovery retains its own entry rules.
pub fn lock_config_file_shared(name: &str) -> Result<FileLockGuard> {
    lock_with_v2_recovery(name, true)
}

fn lock_with_v2_recovery(name: &str, shared: bool) -> Result<FileLockGuard> {
    use crate::webdav_v2::transaction;
    loop {
        let guard = lock_config_file_raw(name, shared)?;
        if name != ".hosts.lock" && !transaction::is_leaf_lock(name) {
            return Ok(guard);
        }
        let root = config_dir()?;
        if !transaction::pending(&root)? {
            return Ok(guard);
        }
        if name == ".hosts.lock" && !shared {
            transaction::recover_under_hosts_lock(&root)?;
            return Ok(guard);
        }
        // The V2 writer takes all leaf locks before creating its journal. If
        // this lock succeeded while a journal is pending, publication has
        // stopped. Drop the reader/leaf lock before taking the hosts lock.
        drop(guard);
        let hosts = lock_config_file_raw(".hosts.lock", false)?;
        transaction::recover_under_hosts_lock(&root)?;
        drop(hosts);
    }
}

/// Recovery takes locks without recursively entering the recovery gate.
pub(crate) fn lock_config_file_raw(name: &str, shared: bool) -> Result<FileLockGuard> {
    let (file, path) = open_lock_file(name)?;
    if shared {
        file.lock_shared()
    } else {
        file.lock_exclusive()
    }
    .with_context(|| format!("failed to lock {}", path.display()))?;
    Ok(FileLockGuard { _file: file })
}

fn open_lock_file(name: &str) -> Result<(File, PathBuf)> {
    ensure_config_dir()?;
    let path = config_dir()?.join(name);
    let file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&path)
        .with_context(|| format!("failed to open lock file {}", path.display()))?;
    restrict_file_to_owner(&path)?;
    Ok((file, path))
}

/// Environment variable that overrides the configuration directory.
///
/// Read by [`config_dir`]. Tests set it through `std::env::set_var` to point the
/// CLI, daemon and library at an isolated directory, so the name is shared here
/// rather than spelled out at each call site.
pub const CONFIG_DIR_ENV: &str = "AGENT2SSH_CONFIG_DIR";

pub fn config_dir() -> Result<PathBuf> {
    // Thread-local override takes priority (used by tests to avoid env-var
    // race conditions when running in parallel).
    #[cfg(test)]
    if let Some(path) = THREAD_CONFIG_DIR.with(|d| d.borrow().clone()) {
        return Ok(path);
    }

    if let Some(path) = config_dir_override(std::env::var(CONFIG_DIR_ENV).ok()) {
        return Ok(path);
    }

    let base =
        dirs::home_dir().ok_or_else(|| anyhow::anyhow!("unable to locate home directory"))?;
    Ok(base.join(".agent2ssh"))
}

// Thread-local override for the config directory. Tests should use
// `set_test_config_dir` / `clear_test_config_dir` instead of mutating the
// process environment to avoid races between parallel tests.
#[cfg(test)]
thread_local! {
    pub(crate) static THREAD_CONFIG_DIR: std::cell::RefCell<Option<PathBuf>> =
        const { std::cell::RefCell::new(None) };
}

/// Set a thread-local config directory override (test-only).
#[cfg(test)]
pub fn set_test_config_dir(path: impl Into<PathBuf>) {
    THREAD_CONFIG_DIR.with(|d| *d.borrow_mut() = Some(path.into()));
}

/// Clear the thread-local config directory override (test-only).
#[cfg(test)]
pub fn clear_test_config_dir() {
    THREAD_CONFIG_DIR.with(|d| *d.borrow_mut() = None);
}

/// A scratch config directory for one test, removed when it goes out of scope.
///
/// Constructing one creates a private directory, points the thread-local
/// override at it, and deletes it on drop — including when the test panics.
/// That replaces the hand-written "make a temp dir, call `set_test_config_dir`,
/// remember to call `cleanup` at the end" pattern, where every `assert!` that
/// fired early also skipped the cleanup.
///
/// The name carries a fresh UUID, so two tests in the same process never share
/// a directory. Naming it after the process id, as one test did, does not.
///
/// It derefs to [`Path`], so callers keep writing `dir.join("hosts.json")`.
#[cfg(test)]
pub struct TestConfigDir {
    path: PathBuf,
}

#[cfg(test)]
impl TestConfigDir {
    pub fn new(label: &str) -> Self {
        let path = std::env::temp_dir().join(format!("agent2ssh-{label}-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&path).expect("failed to create test config dir");
        set_test_config_dir(&path);
        Self { path }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

#[cfg(test)]
impl std::ops::Deref for TestConfigDir {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.path
    }
}

#[cfg(test)]
impl AsRef<Path> for TestConfigDir {
    fn as_ref(&self) -> &Path {
        &self.path
    }
}

#[cfg(test)]
impl Drop for TestConfigDir {
    fn drop(&mut self) {
        clear_test_config_dir();
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

fn config_dir_override(path: Option<String>) -> Option<PathBuf> {
    path.filter(|value| !value.trim().is_empty())
        .map(PathBuf::from)
}

fn config_path() -> Result<PathBuf> {
    Ok(config_dir()?.join("hosts.json"))
}

/// Current `hosts.json` schema version. Bump this whenever the on-disk shape
/// changes in a way that needs an explicit migration step in [`migrate_config`].
/// Version 0 means "legacy / unversioned" (files written before K8). Version 1
/// is the first explicitly-versioned schema.
pub const CONFIG_SCHEMA_VERSION: u32 = 1;

/// Upgrade a freshly-parsed config from its persisted `schema_version` up to the
/// current one. Migrations run in order and must be idempotent; a config already
/// at (or ahead of) the current version is left untouched so a newer app's file
/// is never silently downgraded. The version is *not* stamped here — that happens
/// in [`normalize_config`] on save — so loading alone never rewrites the file.
fn migrate_config(mut config: AppConfig) -> AppConfig {
    // Forward-compat: a file written by a newer build (version > current) is left
    // as-is. We still serve it; on next save we keep its higher version number so
    // we don't advertise a downgrade.
    if config.schema_version >= CONFIG_SCHEMA_VERSION {
        return config;
    }

    // 0 -> 1: baseline. Pre-K8 files had no `schema_version`. There is no field
    // rename to perform (legacy defaults were already handled by serde + the
    // structural fix-ups in `normalize_config`), so this step only advances the
    // version marker. Future steps slot in here as additional
    // `if config.schema_version < N { ... }` blocks.
    if config.schema_version < 1 {
        config.schema_version = 1;
    }

    config
}

/// Cache for the parsed `hosts.json` (I5). `load_config` is on a hot path — every
/// host lookup for exec/list/SFTP/sessions resolves through it — yet the file
/// changes only on explicit host edits. The `(mtime, len)` signature picks up
/// cross-process edits (CLI/desktop) automatically, and `save_config_unlocked`
/// invalidates after every in-process write so a save is observed immediately.
static HOSTS_CACHE: crate::config_cache::ConfigCache<(uuid::Uuid, AppConfig)> =
    crate::config_cache::ConfigCache::new();

pub fn audit_path() -> Result<PathBuf> {
    Ok(config_dir()?.join("audit.jsonl"))
}

/// Erase the audit trail: truncate `audit.jsonl` (and any rotated
/// `audit.jsonl.N` siblings) under the write lock. The audit log is
/// append-only by design, so clearing is an explicit operator action — the
/// UI must confirm before calling this.
pub fn clear_audit() -> Result<()> {
    clear_audit_with_result().map(|_| ())
}

/// Whether the clear removed history from the active file or a numbered archive.
pub fn clear_audit_with_result() -> Result<bool> {
    ensure_config_dir()?;
    let _guard = audit_write_lock()?;
    let path = audit_path()?;
    let active = audit_file_len(&path)?.unwrap_or(0);
    let mut archives = Vec::new();
    let directory = path
        .parent()
        .ok_or_else(|| anyhow::anyhow!("audit path has no parent"))?;
    for entry in fs::read_dir(directory)? {
        let entry = entry?;
        let name = entry.file_name();
        if let Some(index) = name
            .to_str()
            .and_then(|name| name.strip_prefix("audit.jsonl."))
        {
            if index
                .parse::<u64>()
                .is_ok_and(|number| number > 0 && index == number.to_string())
            {
                anyhow::ensure!(!entry.file_type()?.is_dir(), "audit archive is a directory");
                archives.push(entry.path());
            }
        }
    }
    if active > 0 {
        // Replace the directory entry so other readers retain their open
        // file, and a hard link elsewhere keeps its own history.
        tempfile::NamedTempFile::new_in(directory)?.persist(&path)?;
    }
    for archive in &archives {
        fs::remove_file(archive)?;
    }
    Ok(active > 0 || !archives.is_empty())
}

fn audit_file_len(path: &Path) -> Result<Option<u64>> {
    match fs::symlink_metadata(path) {
        Ok(file) if file.is_file() => Ok(Some(file.len())),
        Ok(_) => anyhow::bail!("the active audit path must be a regular file"),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

pub fn ensure_config_dir() -> Result<()> {
    fs::create_dir_all(config_dir()?).context("failed to create ~/.agent2ssh")
}

/// Atomically replace `target` with the already-synced `tmp`.
///
/// Windows refuses `fs::rename` over a file another process still has open and
/// over a file carrying `FILE_ATTRIBUTE_READONLY`; both are ordinary states for
/// a config file another CLI is reading. Clear the read-only bit and retry the
/// rename with a bounded backoff (at most 6 attempts, ~630 ms total). POSIX
/// rename is atomic over an existing target and needs neither workaround.
pub fn replace_file_atomic(tmp: &Path, target: &Path) -> Result<()> {
    clear_readonly_attribute(target);
    replace_file_atomic_impl(tmp, target)
}

#[cfg(windows)]
fn clear_readonly_attribute(target: &Path) {
    if let Ok(metadata) = fs::metadata(target) {
        if metadata.permissions().readonly() {
            let mut permissions = metadata.permissions();
            // Windows-only: `set_readonly(false)` clears
            // FILE_ATTRIBUTE_READONLY, which is the only way `rename` may
            // replace the file. The lint fires because the same call on Unix
            // would widen `mode` to 0666, and this branch never compiles there.
            #[allow(clippy::permissions_set_readonly_false)]
            permissions.set_readonly(false);
            let _ = fs::set_permissions(target, permissions);
        }
    }
}

#[cfg(not(windows))]
fn clear_readonly_attribute(_target: &Path) {}

#[cfg(windows)]
fn replace_file_atomic_impl(tmp: &Path, target: &Path) -> Result<()> {
    let mut last_error = None;
    for attempt in 0..6u32 {
        match fs::rename(tmp, target) {
            Ok(()) => return Ok(()),
            Err(error) => {
                last_error = Some(error);
                std::thread::sleep(std::time::Duration::from_millis(10u64 << attempt));
            }
        }
    }
    Err(last_error.expect("rename attempted at least once")).with_context(|| {
        format!(
            "failed to replace {} after 6 retries (another process may still hold it open)",
            target.display()
        )
    })
}

#[cfg(not(windows))]
fn replace_file_atomic_impl(tmp: &Path, target: &Path) -> Result<()> {
    fs::rename(tmp, target).with_context(|| format!("failed to replace {}", target.display()))
}

/// Write sensitive bytes with owner-only permissions and crash-safe replacement.
///
/// The temporary file is created beside the destination, flushed before the
/// rename, and removed when the operation fails. Readers therefore see either
/// the previous complete file or the new complete file, never a truncated
/// intermediate value. Replacing a destination also removes an existing
/// symlink instead of following it.
pub fn write_private_bytes(path: &Path, bytes: &[u8]) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .with_context(|| format!("failed to create {}", parent.display()))?;
    }

    let file_name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "file".to_string());
    let tmp_path = path.with_file_name(format!(
        ".{file_name}.tmp-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));

    let result = (|| -> Result<()> {
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&tmp_path)
            .with_context(|| format!("failed to open temp file {}", tmp_path.display()))?;
        file.write_all(bytes)
            .with_context(|| format!("failed to write temp file {}", tmp_path.display()))?;
        file.sync_all()
            .with_context(|| format!("failed to sync temp file {}", tmp_path.display()))?;
        drop(file);
        restrict_file_to_owner(&tmp_path)?;
        replace_file_atomic(&tmp_path, path)?;
        restrict_file_to_owner(path)?;

        // Best-effort directory fsync makes the rename durable across power
        // loss on platforms that support syncing directories.
        if let Some(parent) = path.parent() {
            if let Ok(dir) = File::open(parent) {
                let _ = dir.sync_all();
            }
        }
        Ok(())
    })();

    if result.is_err() {
        let _ = fs::remove_file(&tmp_path);
    }
    result
}

/// Write sensitive UTF-8 text using [`write_private_bytes`].
pub fn write_private_text(path: &Path, text: &str) -> Result<()> {
    write_private_bytes(path, text.as_bytes())
}

/// Write a small config-adjacent JSON file with the owner-only permissions every
/// other file under `~/.agent2ssh/` already gets.
///
/// This is the shared write path for the independent rule files —
/// `highlight_rules.json`, `redact_rules.json`, `copy_redact_rules.json` and
/// `ssh_algos.json`. Each of them used to spell out create-dir, serialize and
/// write on its own, and one never called `restrict_file_to_owner` at all, so
/// its rule file landed at whatever the umask allowed. Keeping that step inside
/// this function is the point: a rule file cannot be written world-readable by
/// forgetting to ask for hardening.
///
/// It deliberately takes no lock and keeps no backup. `save_config` owns those
/// concerns for `hosts.json`, where several processes may write and a recoverable
/// previous version matters; a rule file is written by one user action at a time.
pub fn write_private_json<T: Serialize + ?Sized>(path: &Path, value: &T) -> Result<()> {
    let json = serde_json::to_string_pretty(value)?;
    write_private_text(path, &json)
}

/// Restrict a sensitive file (tokens, keys, host config) to owner-only access.
///
/// On Unix this sets mode `0600`. On Windows it strips inherited ACEs and grants
/// the current user sole Full control via `icacls`, so other local accounts —
/// which would otherwise inherit read access from the parent directory — cannot
/// read `daemon.token`, `keys/`, or `hosts.json`. Without this, Windows had no
/// protection at all (the old code was `#[cfg(unix)]`-only).
pub fn restrict_file_to_owner(path: impl AsRef<std::path::Path>) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let perms = fs::Permissions::from_mode(0o600);
        fs::set_permissions(path.as_ref(), perms).with_context(|| {
            format!(
                "failed to restrict permissions for {}",
                path.as_ref().display()
            )
        })?;
    }
    #[cfg(windows)]
    {
        restrict_file_to_owner_windows(path.as_ref())?;
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = path;
    }
    Ok(())
}

/// Windows owner-only ACL via `icacls`. We `/reset` then disable inheritance with
/// `/inheritance:r` (drops all inherited ACEs) and `/grant:r` Full control to the
/// current user only. The user principal is resolved from the `USERNAME`
/// environment variable (qualified with `USERDOMAIN` when present). If the env
/// var is missing or contains characters outside the safe set (defense against
/// a polluted environment redirecting the ACL grant to an unintended principal),
/// we fall back to `whoami`, then to a literal `%USERNAME%` only as a last
/// resort. Mirrors Unix `0600` (owner read/write, no group/other access).
#[cfg(windows)]
fn restrict_file_to_owner_windows(path: &std::path::Path) -> Result<()> {
    use std::process::Command;

    let user = resolve_windows_user_principal()?;

    let path_str = path
        .to_str()
        .ok_or_else(|| anyhow::anyhow!("path is not valid UTF-8: {}", path.display()))?;

    let output = crate::win_proc::no_window(Command::new("icacls"))
        .arg(path_str)
        .arg("/inheritance:r")
        .arg("/grant:r")
        .arg(format!("{user}:(F)"))
        .output()
        .with_context(|| format!("failed to invoke icacls for {}", path.display()))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        anyhow::bail!(
            "icacls failed to restrict {} ({}): {}",
            path.display(),
            output.status,
            stderr.trim()
        );
    }
    Ok(())
}

/// Resolve the current Windows user principal for ACL grant, hardening against
/// a polluted `USERNAME` environment variable. The previous implementation
/// trusted `USERNAME` directly — on Windows this is user-settable, so a
/// tampered environment could redirect the `0600`-equivalent grant to an
/// unintended account. We validate the env-var form first (alphanumerics,
/// `_`, `-`, `.` only, max 104 chars) and fall back to `whoami` if it fails.
#[cfg(windows)]
fn resolve_windows_user_principal() -> Result<String> {
    fn is_safe_name(s: &str) -> bool {
        !s.is_empty()
            && s.len() <= 104
            && s.chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
    }

    if let (Ok(domain), Ok(name)) = (std::env::var("USERDOMAIN"), std::env::var("USERNAME")) {
        if is_safe_name(&domain) && is_safe_name(&name) {
            return Ok(format!("{domain}\\{name}"));
        }
    } else if let Ok(name) = std::env::var("USERNAME") {
        if is_safe_name(&name) {
            return Ok(name);
        }
    }

    // Env var missing or unsafe — ask the OS via `whoami`.
    // `whoami` returns `DOMAIN\username` (or just `username` in workgroup).
    // CREATE_NO_WINDOW: this runs during store initialization on the desktop;
    // a bare spawn allocates a visible console per call.
    let output = crate::win_proc::no_window(std::process::Command::new("whoami"))
        .output()
        .context("failed to invoke whoami for ACL principal lookup")?;
    if output.status.success() {
        let raw = String::from_utf8_lossy(&output.stdout).trim().to_string();
        // whoami output form is `DOMAIN\user` or `user` — both safe-by-construction
        // since they came from the OS, not the environment. Still reject empty.
        if !raw.is_empty() {
            return Ok(raw);
        }
    }

    // Both env var and whoami failed — bail closed. Callers of
    // restrict_file_to_owner treat failure as fatal, so the file won't be
    // written without an owner-only ACL. This is safer than guessing a
    // principal that might grant access to the wrong account.
    Err(anyhow::anyhow!(
        "could not resolve current Windows user principal (USERNAME env var invalid and whoami failed)"
    ))
}

// A disk publication can change a credential or passphrase without changing
// the hosts file's mtime or length. Track the visible V2 epoch per config root.
static HOSTS_V2_EPOCH: Mutex<Option<(PathBuf, uuid::Uuid)>> = Mutex::new(None);

pub fn load_config() -> Result<AppConfig> {
    use crate::webdav_v2::transaction;
    ensure_config_dir()?;
    let root = config_dir()?;
    let path = config_path()?;
    loop {
        let epoch = transaction::visible_epoch(&root)?;
        let changed = {
            let mut observed = HOSTS_V2_EPOCH.lock().unwrap_or_else(|err| err.into_inner());
            if observed
                .as_ref()
                .is_some_and(|(dir, known)| dir == &root && *known == epoch)
            {
                false
            } else {
                *observed = Some((root.clone(), epoch));
                true
            }
        };
        if changed || crate::secrets::credentials_need_refresh() {
            HOSTS_CACHE.invalidate();
        }
        if changed && !epoch.is_nil() {
            crate::embedded_ssh::passphrase_cache_clear();
        }
        let loaded = HOSTS_CACHE.load_with(&path, || {
            if !path.exists() {
                return Ok((epoch, normalize_config(AppConfig::default())));
            }
            // An external editor may truncate instead of atomically replacing.
            let config = match load_config_from_disk(&path) {
                Ok(config) => config,
                Err(first_err) => {
                    std::thread::sleep(std::time::Duration::from_millis(50));
                    load_config_from_disk(&path).map_err(|_| first_err)?
                }
            };
            Ok((epoch, config))
        });
        if transaction::visible_epoch(&root)? == epoch {
            match loaded {
                Ok((cached, config)) if cached == epoch => return Ok(config),
                Err(error) => return Err(error),
                _ => {}
            }
        }
        HOSTS_CACHE.invalidate();
    }
}

/// A cached profile may contain unresolved references from before an in-process unlock.
pub fn refresh_resolved_credentials() {
    HOSTS_CACHE.invalidate();
}

pub(crate) fn load_config_from_disk(path: &Path) -> Result<AppConfig> {
    let mut config = load_config_without_resolving(path)?;
    internalize_secrets(&mut config, false);
    Ok(config)
}

/// Validate the current file before retag mutates the credential store. Read
/// it without resolving references or using the shared cache.
pub(crate) fn load_config_for_retag() -> Result<AppConfig> {
    load_config_without_resolving(&config_path()?)
}

/// Resolve after retagging so ordinary saving retains the newly assigned tags.
/// Unlike ordinary loads, keep unresolved bare references intact.
pub(crate) fn resolve_config_for_retag(config: &mut AppConfig) {
    internalize_secrets(config, true);
}

/// Validate a host configuration using the normal schema without creating a
/// profile, resolving credentials, or populating the runtime cache.
pub fn validate_hosts_config_file(path: &Path) -> Result<()> {
    load_config_without_resolving(path).map(|_| ())
}

fn load_config_without_resolving(path: &Path) -> Result<AppConfig> {
    Ok(host_privilege::read_disk_config(path)?.config)
}

/// Resolve encrypted-secret references back into real passwords after loading
/// (K1). On disk a stored password is the [`crate::secrets::SECRET_REF`] marker;
/// when the credential store is **unlocked** we decrypt the real secret so every
/// downstream consumer keeps reading `HostProfile.password` as the actual
/// password. When **locked**, the marker is left in place (not blanked to
/// `None`), so a later save preserves the encrypted secret rather than orphaning
/// it; `embedded_ssh` treats a bare marker as "no usable password".
///
/// Legacy `$agent2ssh-keyring$` references are also left intact. They point at
/// the removed OS-keyring storage path, so they are not resolvable here; keeping
/// the marker prevents an unrelated save from destroying the only migration
/// signal.
fn internalize_secrets(config: &mut AppConfig, preserve_unresolved: bool) {
    enum Resolution {
        Keep,
        Clear,
        Replace(String),
    }

    /// Resolve one on-disk credential reference (CNB #26, phase 2).
    ///
    /// A tagged reference whose tag no longer matches `secrets.enc` is
    /// **kept**: replacing it with the current plaintext would silently use the
    /// wrong credential, and blanking it would let the next save erase the only
    /// reference. `embedded_ssh` filters every marker out of auth attempts, so
    /// keeping it blocks login without guessing.
    fn resolve(
        value: &str,
        account: &str,
        label: &str,
        tags: &std::collections::HashMap<String, String>,
        unlocked: bool,
        store_is_behind: bool,
        preserve_unresolved: bool,
    ) -> Resolution {
        use crate::secrets::SecretRef::{Bare, Keyring, Malformed, Tagged};
        match crate::secrets::parse_secret_ref(value) {
            Some(Bare) => match crate::secrets::get_secret(account) {
                Some(real) => Resolution::Replace(real),
                None if unlocked && !store_is_behind && !preserve_unresolved => Resolution::Clear,
                None => Resolution::Keep,
            },
            Some(Tagged(tag)) => {
                let current = tags.get(account).map(String::as_str);
                if current != Some(tag) {
                    eprintln!(
                        "warning: credential reference for {label} was written against content tag {tag}, but secrets.enc now has {}; the stored secret is NOT used. Re-enter the credential or restore a paired hosts.json/secrets.enc snapshot.",
                        current.unwrap_or("no matching entry")
                    );
                    Resolution::Keep
                } else if !unlocked {
                    Resolution::Keep
                } else if let Some(real) = crate::secrets::get_secret(account) {
                    Resolution::Replace(real)
                } else {
                    eprintln!(
                        "warning: credential entry for {label} disappeared while loading; keeping the reference intact"
                    );
                    Resolution::Keep
                }
            }
            Some(Keyring) | Some(Malformed) | None => Resolution::Keep,
        }
    }

    fn apply(
        field: &mut Option<String>,
        account: &str,
        label: &str,
        tags: &std::collections::HashMap<String, String>,
        unlocked: bool,
        store_is_behind: bool,
        preserve_unresolved: bool,
    ) {
        let Some(value) = field.take() else {
            return;
        };
        match resolve(
            &value,
            account,
            label,
            tags,
            unlocked,
            store_is_behind,
            preserve_unresolved,
        ) {
            Resolution::Keep => *field = Some(value),
            Resolution::Clear => {}
            Resolution::Replace(real) => *field = Some(real),
        }
    }

    let store_gen = crate::secrets::store_generation();
    // A config whose generation is ahead of the store was written against a
    // newer credential file that has since been restored or removed. Blank a
    // marker to `None` in that state and the next save erases the only
    // remaining reference — the failure looks exactly like "password deleted".
    let store_is_behind = store_gen
        .map(|generation| config.secrets_generation > generation)
        .unwrap_or(false);
    if store_is_behind {
        eprintln!(
            "warning: credential store is behind hosts.json (config generation {}, store generation {}); secret references are preserved, not resolved",
            config.secrets_generation,
            store_gen.unwrap_or(0)
        );
    }
    let unlocked = crate::secrets::is_unlocked() || crate::secrets::try_unlock_from_env();
    let tags = crate::secrets::entry_tags();

    for host in &mut config.hosts {
        let name = host.name.clone();
        apply(
            &mut host.password,
            &crate::secrets::host_account(&name),
            &format!("host '{name}' password"),
            &tags,
            unlocked,
            store_is_behind,
            preserve_unresolved,
        );
        apply(
            &mut host.passphrase,
            &crate::secrets::host_passphrase_account(&name),
            &format!("host '{name}' passphrase"),
            &tags,
            unlocked,
            store_is_behind,
            preserve_unresolved,
        );
    }
    for proxy in &mut config.proxies {
        let id = proxy.id.clone();
        apply(
            &mut proxy.password,
            &crate::secrets::proxy_account(&id),
            &format!("proxy '{id}' password"),
            &tags,
            unlocked,
            store_is_behind,
            preserve_unresolved,
        );
    }
}

/// Encrypt real credentials into the app-managed store before persisting (K1),
/// replacing each with the [`crate::secrets::SECRET_REF`] marker on disk. An
/// existing marker is left untouched.
///
/// All credentials fail closed if they cannot be encrypted. Existing plaintext
/// must be migrated by unlocking the vault before the configuration can be saved.
fn externalize_secrets(
    config: &mut AppConfig,
    mut prepared: Option<&mut crate::secrets::HostSuStore>,
) -> Result<()> {
    use crate::secrets::SecretRef::{Bare, Keyring, Malformed, Tagged};
    use crate::secrets::{
        host_account, host_passphrase_account, parse_secret_ref, proxy_account, store_secret,
        tagged_secret_ref, SECRET_REF,
    };

    /// Seal a plaintext credential and return the reference to write to
    /// `hosts.json`. CNB #26: prefer a tagged reference so that restoring an
    /// older `hosts.json` cannot silently resolve to a different ciphertext.
    fn seal(account: &str, value: &str, what: &str) -> Result<String> {
        store_secret(account, value)
            .with_context(|| format!("refusing to persist an unencrypted {what}"))?;
        Ok(match crate::secrets::entry_tag(account) {
            Some(tag) => tagged_secret_ref(&tag),
            None => SECRET_REF.to_string(),
        })
    }

    /// P1: lazily upgrade a legacy bare marker when the store can prove a tag.
    /// A locked store keeps the bare marker; nothing is rewritten blindly.
    fn upgraded_bare(account: &str) -> Option<String> {
        crate::secrets::entry_tag(account).map(|tag| tagged_secret_ref(&tag))
    }

    fn handle(
        field: &mut Option<String>,
        account: &str,
        what: &str,
        prepared: Option<&mut crate::secrets::HostSuStore>,
    ) -> Result<()> {
        let Some(value) = field.take() else {
            return Ok(());
        };
        match parse_secret_ref(&value) {
            Some(Bare) => *field = Some(upgraded_bare(account).unwrap_or(value)),
            Some(Tagged(_)) | Some(Keyring) | Some(Malformed) => *field = Some(value),
            None if value.is_empty() => *field = Some(value),
            None => {
                *field = Some(match prepared {
                    Some(store) => store
                        .seal_host_or_proxy(account, &value)
                        .with_context(|| format!("refusing to persist an unencrypted {what}"))?,
                    None => seal(account, &value, what)?,
                });
            }
        }
        Ok(())
    }

    for host in &mut config.hosts {
        let name = host.name.clone();
        handle(
            &mut host.password,
            &host_account(&name),
            &format!("password for host '{name}'"),
            prepared.as_deref_mut(),
        )?;
        handle(
            &mut host.passphrase,
            &host_passphrase_account(&name),
            &format!("key passphrase for host '{name}'"),
            prepared.as_deref_mut(),
        )?;
    }
    for proxy in &mut config.proxies {
        let id = proxy.id.clone();
        // P2 (of #6): proxy passwords used to be the one branch that still
        // wrote plaintext with a warning while the passphrase branch failed
        // closed. Keep one policy for the same locked store.
        handle(
            &mut proxy.password,
            &proxy_account(&id),
            &format!("password for proxy '{id}'"),
            prepared.as_deref_mut(),
        )?;
    }
    Ok(())
}

/// Encrypt any plaintext passwords still living in `hosts.json` into the
/// app-managed store (K1 migration). Safe to call repeatedly and at startup. Only
/// runs when the store is unlocked (directly or via `AGENT2SSH_MASTER_PASSWORD`);
/// when locked it is a no-op so plaintext is left intact until a master password
/// is available. Returns the number of hosts/proxies migrated this call.
pub fn migrate_plaintext_secrets() -> Result<usize> {
    let path = config_path()?;
    if !path.exists() {
        return Ok(0);
    }
    // Count plaintext secrets present on disk *before* migration.
    let on_disk = load_config_without_resolving(&path)?;
    let plaintext_count = on_disk
        .hosts
        .iter()
        .filter_map(|h| h.password.as_deref())
        .filter(|pw| !pw.is_empty() && !crate::secrets::is_secret_ref(pw))
        .count()
        + on_disk
            .hosts
            .iter()
            .filter_map(|h| h.passphrase.as_deref())
            .filter(|value| !value.is_empty() && !crate::secrets::is_secret_ref(value))
            .count()
        + on_disk
            .proxies
            .iter()
            .filter_map(|p| p.password.as_deref())
            .filter(|pw| !pw.is_empty() && !crate::secrets::is_secret_ref(pw))
            .count();

    if plaintext_count == 0 {
        return Ok(0);
    }
    if !crate::secrets::can_store_credentials() {
        return Ok(0);
    }

    // Phase 0: this migration is a read-modify-write over two files. Hold the
    // same `.hosts.lock` as every other writer across both halves, and use the
    // unlocked save so the lock is not taken twice (the process-local mutex is
    // not reentrant). The count above is only a cheap early-out; this write is
    // the authoritative, serialized one.
    let _guard = store_write_lock()?;
    HOSTS_CACHE.invalidate();
    let config = load_config()?;
    save_config_unlocked(&config)?;
    Ok(plaintext_count)
}

pub fn save_config(config: &AppConfig) -> Result<()> {
    let _guard = store_write_lock()?;
    let replaced: Vec<_> = config.hosts.iter().map(|host| host.name.clone()).collect();
    save_imported_config_unlocked(config, &replaced)
}

pub(crate) fn save_config_unlocked(config: &AppConfig) -> Result<()> {
    save_config_inner(config, None, None, SaveIntent::Preserve, || Ok(()))
}

pub(crate) fn save_imported_config_unlocked(config: &AppConfig, replaced: &[String]) -> Result<()> {
    save_config_inner(config, None, None, SaveIntent::Replace(replaced), || Ok(()))
}

/// Validate the host write and prepare its binding while both locks are held,
/// then run legacy login cleanup. The caller already holds the host lock.
pub(crate) fn save_after_host_cleanup_unlocked(
    config: &AppConfig,
    cleanup: impl FnOnce() -> Result<()>,
) -> Result<()> {
    save_config_inner(config, None, None, SaveIntent::Preserve, cleanup)
}

/// Startup migration stamps only the private references. The recovered host
/// file remains authoritative for credential references and unknown fields.
/// The credential transaction is untouched because no credential bytes change.
pub(crate) fn initialize_host_context() -> Result<()> {
    let _guard = store_write_lock()?;
    let path = config_path()?;
    let existing = match fs::read(&path) {
        Ok(bytes) => Some(bytes),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => {
            return Err(error).context("failed to read hosts config for binding initialization")
        }
    };
    let previous = match &existing {
        Some(bytes) => host_privilege::parse_disk_config(bytes)?,
        None => host_privilege::read_for_save(&path)?,
    };
    let mut publication =
        Publication::prepare(&previous, &previous.config, SaveIntent::Initialize)?;
    publication.publish()?;
    let updated = existing
        .as_ref()
        .map(|bytes| -> Result<_> {
            let raw: serde_json::Value = serde_json::from_slice(bytes)?;
            let mut marked = raw.clone();
            identity::write_marks(&mut marked, &publication.marks)?;
            Ok((marked != raw).then_some(marked))
        })
        .transpose()?
        .flatten();
    if let Some(updated) = updated {
        write_private_json(&path, &updated)?;
        HOSTS_CACHE.invalidate();
    }
    Ok(())
}

pub(crate) fn save_config_with_su_unlocked(
    config: &AppConfig,
    edit: host_privilege::SuEdit<'_>,
) -> Result<()> {
    save_host_edit_unlocked(config, edit, false)
}

pub(crate) fn save_host_edit_unlocked(
    config: &AppConfig,
    edit: host_privilege::SuEdit<'_>,
    clear_password: bool,
) -> Result<()> {
    let from = edit.original_name.unwrap_or(edit.name);
    let intent = SaveIntent::Edit {
        from,
        to: edit.name,
    };
    let clear = clear_password.then_some(password_clear::Edit::Login {
        from,
        to: edit.name,
    });
    save_config_inner(config, Some(edit), clear, intent, || Ok(()))
}

pub(crate) fn save_proxy_clear_unlocked(config: &AppConfig, id: &str) -> Result<()> {
    save_config_inner(
        config,
        None,
        Some(password_clear::Edit::Proxy(id)),
        SaveIntent::Preserve,
        || Ok(()),
    )
}

/// Removes the prepared temp file on every ordinary exit path except a
/// successful rename. A `kill -9` runs no destructor — that is exactly the gap
/// the commit log covers — but errors and panics no longer leave a
/// config-shaped file behind.
struct TempConfigGuard {
    path: PathBuf,
    created: bool,
    keep: bool,
}

impl TempConfigGuard {
    fn new(path: PathBuf) -> Self {
        Self {
            path,
            created: false,
            keep: false,
        }
    }
}

impl Drop for TempConfigGuard {
    fn drop(&mut self) {
        if self.created && !self.keep {
            let _ = fs::remove_file(&self.path);
        }
    }
}

fn save_config_inner(
    config: &AppConfig,
    edit: Option<host_privilege::SuEdit<'_>>,
    clear: Option<password_clear::Edit<'_>>,
    intent: SaveIntent<'_>,
    cleanup: impl FnOnce() -> Result<()>,
) -> Result<()> {
    ensure_config_dir()?;
    let path = config_path()?;
    let tmp_path = path.with_extension(format!("json.tmp.{}", std::process::id()));
    let mut temp = TempConfigGuard::new(tmp_path.clone());

    // A config whose generation is ahead of the store was written against a
    // newer secrets.enc that has since been restored or removed. Writing it
    // back would certify dangling references as current.
    if let Some(store_generation) = crate::secrets::store_generation() {
        if config.secrets_generation > store_generation {
            anyhow::bail!(
                "credential store is behind hosts.json (config generation {}, store generation {}); refusing to save until secrets.enc is restored",
                config.secrets_generation,
                store_generation
            );
        }
    }

    let mut normalized = normalize_config(config.clone());
    let mut previous = host_privilege::read_for_save(&path)?;
    let mut identity = Publication::prepare(&previous, &normalized, intent)?;
    let mut log_started = false;
    let mut su_published = false;
    let write_result = (|| -> Result<()> {
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&tmp_path)
            .with_context(|| format!("failed to open temp config {}", tmp_path.display()))?;
        temp.created = true;
        // Reserve the configuration output and settle binding recovery before
        // touching the credential store. If binding storage stays unavailable,
        // the legacy write can continue with the old namespace retired.
        cleanup()?;
        let generation_before = crate::secrets::store_generation();
        let mut su_store = previous.prepare_su(&normalized, edit)?;
        let mut memory_clear = None;
        if let Some(clear) = clear {
            let (account, reference) = clear.slot(&previous.config);
            if crate::secrets::backend_is_memory() {
                memory_clear = Some(account);
            } else if reference.is_some_and(crate::secrets::is_secret_ref)
                || crate::secrets::secret_exists(&account)
            {
                if su_store.is_none() {
                    su_store =
                        Some(crate::secrets::HostSuStore::open(false).context(
                            "unlock the credential store before clearing a saved password",
                        )?);
                }
                su_store
                    .as_mut()
                    .expect("prepared credential store")
                    .clear_password(&account, reference, previous.config.secrets_generation)?;
            }
        }
        externalize_secrets(&mut normalized, su_store.as_mut())?;
        let su_store = su_store
            .map(crate::secrets::HostSuStore::prepare)
            .transpose()?;

        // Stamp the generation the references in this file were written
        // against. `externalize_secrets` bumps it once per sealed secret.
        let generation_after = su_store.as_ref().map_or_else(
            || crate::secrets::store_generation().unwrap_or(0),
            |store| store.generation,
        );
        normalized.secrets_generation = generation_after;
        let secrets_changed = generation_after != generation_before.unwrap_or(0);

        // The prepared host bytes and recovery log must use the marks that
        // survived binding publication.
        identity.publish()?;
        let raw = previous.encode(&normalized, &identity, clear)?;
        file.write_all(raw.as_bytes())
            .with_context(|| format!("failed to write temp config {}", tmp_path.display()))?;
        file.sync_all()
            .with_context(|| format!("failed to sync temp config {}", tmp_path.display()))?;
        drop(file);
        restrict_file_to_owner(&tmp_path)?;

        // Only a save that actually changed the credential store needs a
        // two-file commit record. A hosts-only save is already covered by the
        // single atomic rename below.
        if secrets_changed {
            let secrets_hash = if let Some(store) = &su_store {
                crate::store_commit::sha256_bytes(&store.bytes)
            } else {
                let secrets_path = crate::store_commit::secrets_file_path()?;
                crate::store_commit::sha256_file(&secrets_path)?
                    .context("credential store changed but is missing")?
            };
            crate::store_commit::begin(&crate::store_commit::CommitLog {
                version: 1,
                hosts_sha256: crate::store_commit::sha256_bytes(raw.as_bytes()),
                secrets_sha256: secrets_hash,
                secrets_generation: generation_after,
                tmp_name: tmp_path
                    .file_name()
                    .map(|name| name.to_string_lossy().into_owned())
                    .ok_or_else(|| anyhow::anyhow!("config temp file has no name"))?,
            })?;
            log_started = true;
        }
        if let Some(store) = &su_store {
            store.publish()?;
            su_published = true;
            // If the hosts rename fails, recover() still has the matching
            // prepared hosts file and the exact ciphertext hash.
            temp.keep = true;
        }

        // Write-before backup: snapshot the last-good file so a bad write (or a
        // hand-edit gone wrong) can be rolled back from `hosts.json.bak`. The
        // rename below is already atomic, so this protects against bad *content*,
        // not torn writes. Backup failures are non-fatal — we don't block a save
        // because the previous file couldn't be copied.
        if path.exists() {
            let backup = path.with_extension("json.bak");
            if let Err(e) = fs::copy(&path, &backup) {
                eprintln!(
                    "warning: failed to back up {} before save: {e}",
                    path.display()
                );
            } else {
                let _ = restrict_file_to_owner(&backup);
            }
        }
        replace_file_atomic(&tmp_path, &path)?;
        temp.keep = true;
        // The new config is visible now, even if final file permissions
        // cannot be confirmed. A subsequent read must observe the rename
        // independently of filesystem mtime granularity.
        HOSTS_CACHE.invalidate();
        if let Some(account) = memory_clear {
            crate::secrets::delete_secret(&account)?;
        }
        // Phase 2 C (CNB #26): record a paired snapshot of the state just
        // committed. Only two-file commits produce a new pair — a hosts-only
        // save leaves secrets.enc untouched. This is best-effort by design:
        // the index is diagnostic evidence, never a write blocker.
        if log_started {
            crate::config_pair::record_current_pair();
        }
        restrict_file_to_owner(&path)?;
        Ok(())
    })();

    if write_result.is_err() && log_started && !su_published {
        // Drop is about to remove the prepared temp file; the log must not
        // outlive it or recovery would refuse every later write.
        let _ = crate::store_commit::finish();
    }
    if write_result.is_ok() && log_started {
        // Best-effort: hosts.json is already committed. A leftover log
        // whose target hash matches is cleared by the next lock holder.
        let _ = crate::store_commit::finish();
    }
    write_result
}

fn normalize_config(mut config: AppConfig) -> AppConfig {
    // Stamp the schema version. Never downgrade: if a newer build wrote a higher
    // version, preserve it (forward-compat) rather than claiming this build's
    // older schema.
    config.schema_version = config.schema_version.max(CONFIG_SCHEMA_VERSION);
    if config.groups.is_empty() {
        config.groups = default_host_groups();
    }
    if !config
        .groups
        .iter()
        .any(|group| group.id == default_host_group())
    {
        config.groups.insert(0, default_host_groups().remove(0));
    }
    for group in &mut config.groups {
        group.id = group.id.trim().to_string();
        group.name = group.name.trim().to_string();
        if group.id.is_empty() {
            group.id = default_host_group();
        }
        if group.name.is_empty() {
            group.name = group.id.clone();
        }
    }
    config.groups.sort_by(|a, b| {
        if a.id == default_host_group() {
            std::cmp::Ordering::Less
        } else if b.id == default_host_group() {
            std::cmp::Ordering::Greater
        } else {
            a.name.to_lowercase().cmp(&b.name.to_lowercase())
        }
    });

    let default_group = default_host_group();
    let valid_groups: std::collections::HashSet<String> =
        config.groups.iter().map(|group| group.id.clone()).collect();
    for proxy in &mut config.proxies {
        proxy.trim_fields();
    }
    config.proxies.retain(|proxy| {
        !proxy.id.is_empty() && !proxy.name.is_empty() && !proxy.host.is_empty() && proxy.port > 0
    });
    config
        .proxies
        .sort_by_key(|proxy| proxy.name.to_lowercase());
    for host in &mut config.hosts {
        host.group = host.group.trim().to_string();
        if host.group.is_empty() || !valid_groups.contains(&host.group) {
            host.group = default_group.clone();
        }
        normalize_host_proxy(host);
    }

    config
}

pub(crate) fn normalize_host_proxy(host: &mut HostProfile) {
    host.proxy_id = host
        .proxy_id
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(ToOwned::to_owned);
}

/// Human approvals granted but not yet matched to the audit entry of the
/// command they unlocked. Authorization and audit writing are separate steps
/// owned by different call sites, so this is how an executed entry learns it
/// ran on a human's say-so rather than on policy alone.
/// One human approval waiting for its audit entry. `original` is the command
/// that was requested when the approver substituted another one.
struct GrantedApproval {
    host: String,
    command: String,
    original: Option<String>,
    at: std::time::Instant,
}

static GRANTED_APPROVALS: std::sync::Mutex<Vec<GrantedApproval>> =
    std::sync::Mutex::new(Vec::new());

// Jobs authorize and execute in the same owned asynchronous task. Keep their
// approval evidence with that task, so identical concurrent requests (including
// one cancelled after approval) cannot consume each other's audit verdict.
#[derive(Clone)]
pub struct ExecAuditContext {
    // Never consult the global audit queue for authorization. Only workers
    // descended from this invocation may consume its one-shot permissions.
    blocked_commands: std::sync::Arc<std::sync::Mutex<Vec<(String, String)>>>,
    note: Option<String>,
    approvals: std::sync::Arc<std::sync::Mutex<Vec<GrantedApproval>>>,
}

impl ExecAuditContext {
    pub fn new(note: Option<String>) -> Self {
        Self {
            note,
            blocked_commands: Default::default(),
            approvals: std::sync::Arc::new(std::sync::Mutex::new(Vec::new())),
        }
    }
}

tokio::task_local! { static EXEC_TASK_AUDIT: ExecAuditContext; }

pub(crate) fn grant_blocked_command(host: &str, command: &str) {
    let _ = EXEC_TASK_AUDIT.try_with(|scope| {
        scope
            .blocked_commands
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push((host.to_owned(), command.to_owned()));
    });
}

pub(crate) fn take_blocked_command(host: &str, command: &str) -> bool {
    EXEC_TASK_AUDIT
        .try_with(|scope| {
            let mut permits = scope
                .blocked_commands
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let Some(i) = permits.iter().position(|(h, c)| h == host && c == command) else {
                return false;
            };
            permits.swap_remove(i);
            true
        })
        .unwrap_or(false)
}

pub async fn with_exec_audit_context<F: std::future::Future>(
    context: ExecAuditContext,
    future: F,
) -> F::Output {
    EXEC_TASK_AUDIT.scope(context, future).await
}

pub async fn with_exec_task_audit<F: std::future::Future>(id: String, future: F) -> F::Output {
    with_exec_audit_context(ExecAuditContext::new(Some(format!("task_id={id}"))), future).await
}

/// Tokio task locals do not propagate through spawn. Capture the invocation's
/// approval evidence before spawning a worker, and scope that worker to it.
pub fn inherit_exec_audit<F: std::future::Future>(
    future: F,
) -> impl std::future::Future<Output = F::Output> {
    let context = EXEC_TASK_AUDIT.try_with(Clone::clone).ok();
    async move {
        if let Some(context) = context {
            with_exec_audit_context(context, future).await
        } else {
            future.await
        }
    }
}

/// An approval nobody audited within this window is dropped, so a command that
/// was approved but never ran cannot label a later identical command.
const GRANTED_APPROVAL_TTL: std::time::Duration = std::time::Duration::from_secs(600);

/// Remember that a human approved `command` on `host`; the next executed audit
/// entry for the same pair is recorded as `approved` by `human`.
pub fn note_human_approval(host: &str, command: &str) {
    note_granted(host, command, None);
}

/// Like [`note_human_approval`], for an approver who substituted `command` for
/// the requested `original`: the executed entry records both.
pub fn note_human_rewrite(host: &str, command: &str, original: &str) {
    note_granted(host, command, Some(original.to_string()));
}

fn note_granted(host: &str, command: &str, original: Option<String>) {
    let mut entry = Some(GrantedApproval {
        host: host.to_string(),
        command: command.to_string(),
        original,
        at: std::time::Instant::now(),
    });
    if EXEC_TASK_AUDIT
        .try_with(|scope| {
            scope
                .approvals
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .push(entry.take().expect("approval entry"))
        })
        .is_ok()
    {
        return;
    }
    let mut granted = GRANTED_APPROVALS.lock().unwrap_or_else(|e| e.into_inner());
    granted.retain(|entry| entry.at.elapsed() < GRANTED_APPROVAL_TTL);
    granted.push(entry.expect("no task audit scope"));
}

/// Consume the approval for `command` on `host`: `Some(original)` when one was
/// waiting (`original` is the requested command if it was rewritten).
fn take_human_approval(host: &str, command: &str) -> Option<Option<String>> {
    if let Ok(approval) = EXEC_TASK_AUDIT.try_with(|scope| {
        let mut grants = scope.approvals.lock().unwrap_or_else(|e| e.into_inner());
        let index = grants
            .iter()
            .position(|entry| entry.host == host && entry.command == command)?;
        Some(grants.remove(index).original)
    }) {
        return approval;
    }
    let mut granted = GRANTED_APPROVALS.lock().unwrap_or_else(|e| e.into_inner());
    granted.retain(|entry| entry.at.elapsed() < GRANTED_APPROVAL_TTL);
    let index = granted
        .iter()
        .position(|entry| entry.host == host && entry.command == command)?;
    Some(granted.remove(index).original)
}

pub fn append_audit(
    result: &ExecResult,
    risk_level: RiskLevel,
    reason: Option<&str>,
    change_id: Option<&str>,
    source: Option<&str>,
) -> Result<()> {
    append_audit_with_decision(result, risk_level, reason, change_id, source, None)
}

/// Like [`append_audit`], but with an explicit authorization verdict. With
/// `None` the verdict is derived: only a command that actually ran gets one,
/// `approved` if a human approval is waiting for it and `auto_allowed` if not.
pub fn append_audit_with_decision(
    result: &ExecResult,
    risk_level: RiskLevel,
    reason: Option<&str>,
    change_id: Option<&str>,
    source: Option<&str>,
    decision: Option<(AuditDecision, &str)>,
) -> Result<()> {
    append_audit_record(
        result, risk_level, reason, change_id, source, decision, None,
    )
}

fn append_audit_record(
    result: &ExecResult,
    risk_level: RiskLevel,
    reason: Option<&str>,
    change_id: Option<&str>,
    source: Option<&str>,
    decision: Option<(AuditDecision, &str)>,
    delivery: Option<(&str, &str)>,
) -> Result<()> {
    use chrono::Utc;
    use uuid::Uuid;

    ensure_config_dir()?;
    let _guard = audit_write_lock()?;
    rotate_audit_if_needed_unlocked(10 * 1024 * 1024)?; // 10 MB default
                                                        // Finding 16: Derive action and outcome from the ExecResult.
    let (action, outcome) = match delivery {
        Some((action, outcome)) => (Some(action.to_owned()), Some(outcome.to_owned())),
        None => (
            derive_audit_action(&result.command),
            derive_audit_outcome(result.exit_code, risk_level),
        ),
    };
    let mut original_command = None;
    let (decision, decided_by) = match decision {
        Some((decision, by)) => (Some(decision), Some(by.to_string())),
        None if result.exit_code.is_some() || EXEC_TASK_AUDIT.try_with(|_| ()).is_ok() => {
            match take_human_approval(&result.host, &result.command) {
                Some(original) => {
                    // A waiting approval that carried the requested command means
                    // the approver edited it into something else. Recording that as
                    // plain `Approved` would read as "a person approved this", when
                    // what happened is that a person replaced it.
                    let rewritten = original.is_some();
                    original_command = original.map(|command| redact_sensitive_text(&command));
                    let decision = if rewritten {
                        AuditDecision::ApprovedRewritten
                    } else {
                        AuditDecision::Approved
                    };
                    (Some(decision), Some("human".to_string()))
                }
                None if result.exit_code.is_some() => {
                    (Some(AuditDecision::AutoAllowed), Some("rule".to_string()))
                }
                None => (None, None),
            }
        }
        None => (None, None),
    };
    let entry = AuditEntry {
        id: Uuid::new_v4(),
        ts: Utc::now(),
        host: result.host.clone(),
        command: redact_sensitive_text(&result.command),
        exit_code: result.exit_code,
        duration_ms: result.duration_ms,
        risk_level,
        reason: EXEC_TASK_AUDIT
            .try_with(|scope| {
                scope.note.as_ref().map(|note| match reason {
                    Some(reason) if reason.contains(note) => reason.to_owned(),
                    Some(reason) if !reason.is_empty() => format!("{reason}; {note}"),
                    _ => note.clone(),
                })
            })
            .ok()
            .flatten()
            .or_else(|| reason.map(str::to_string)),
        change_id: change_id.map(str::to_string),
        side_effect: result.side_effect.clone(),
        source: source.map(str::to_string),
        action,
        outcome,
        decision,
        decided_by,
        original_command,
        risk_unclassified: result.risk_unclassified,
    };
    let mut file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(audit_path()?)
        .context("failed to open audit log")?;
    writeln!(file, "{}", serde_json::to_string(&entry)?)?;
    detect_and_publish_audit_anomalies(&entry);
    Ok(())
}

/// Append an audit entry for a command whose result was not captured as an
/// [`ExecResult`] — typically an operation that was rejected before execution,
/// or a control-plane action such as an SFTP transfer or a session open.
///
/// `reason` carries the rejection/failure text and is also mirrored into
/// `stderr` so the audit reader sees it in both places. This is the single
/// implementation shared by `tauri_commands` and the daemon; both previously
/// kept a private copy.
pub fn append_operation_audit(
    source: &str,
    host: &str,
    command: &str,
    risk: RiskLevel,
    exit_code: Option<i32>,
    duration_ms: u128,
    reason: Option<&str>,
) {
    let result = ExecResult {
        host: host.to_string(),
        command: command.to_string(),
        exit_code,
        stdout: String::new(),
        stderr: reason.unwrap_or_default().to_string(),
        duration_ms,
        risk_level: risk,
        truncated: false,
        dropped_bytes: 0,
        side_effect: None,
        risk_unclassified: false,
    };
    let _ = append_audit(&result, risk, reason, None, Some(source));
}

/// Opening a terminal is a lifecycle event, not a shell command with a
/// known exit code. Use the terminal UUID for correlation across the session.
pub fn append_terminal_open_audit(source: &str, host: &str, id: uuid::Uuid, error: Option<&str>) {
    let result = ExecResult {
        host: host.to_owned(),
        command: "terminal_open".into(),
        exit_code: None,
        stdout: String::new(),
        stderr: String::new(),
        duration_ms: 0,
        risk_level: RiskLevel::Low,
        truncated: false,
        dropped_bytes: 0,
        side_effect: None,
        risk_unclassified: false,
    };
    let outcome = if error.is_some() { "error" } else { "success" };
    let _ = append_audit_record(
        &result,
        result.risk_level,
        error,
        Some(&id.to_string()),
        Some(source),
        None,
        Some(("terminal_open", outcome)),
    );
}

/// Record the successful submission of bytes to a PTY. The
/// channel has no shell exit status and this record carries its own decision.
pub fn append_terminal_input_audit(
    source: &str,
    host: &str,
    command: &str,
    risk: RiskLevel,
    approved_by_human: bool,
    risk_unclassified: bool,
) {
    let result = ExecResult {
        host: host.to_string(),
        command: format!("terminal command {command}"),
        exit_code: None,
        stdout: String::new(),
        stderr: String::new(),
        duration_ms: 0,
        risk_level: risk,
        truncated: false,
        dropped_bytes: 0,
        side_effect: None,
        risk_unclassified,
    };
    let decision = if approved_by_human {
        (AuditDecision::Approved, "human")
    } else {
        (AuditDecision::AutoAllowed, "rule")
    };
    let _ = append_audit_record(
        &result,
        risk,
        None,
        None,
        Some(source),
        Some(decision),
        Some(("terminal_send", "submitted")),
    );
}

/// Finding 16: Derive the action category from the command string.
fn derive_audit_action(command: &str) -> Option<String> {
    let lower = command.to_lowercase();
    if lower.starts_with("sftp upload") {
        Some("sftp_upload".into())
    } else if lower.starts_with("sftp download") {
        Some("sftp_download".into())
    } else if lower.starts_with("sftp mkdir") {
        Some("sftp_mkdir".into())
    } else if lower.starts_with("sftp rename") {
        Some("sftp_rename".into())
    } else if lower.starts_with("sftp rm")
        || lower.starts_with("sftp rmdir")
        || lower.starts_with("sftp rm-rf")
    {
        Some("sftp_remove".into())
    } else if lower.starts_with("sftp ls") {
        Some("sftp_list".into())
    } else if lower.starts_with("sftp stat") {
        Some("sftp_stat".into())
    } else if lower.starts_with("sftp read") {
        Some("sftp_read".into())
    } else if lower.starts_with("sftp write") {
        Some("sftp_write".into())
    } else if lower.starts_with("sftp walk") {
        Some("sftp_walk".into())
    } else if lower.starts_with("forward add") || lower.starts_with("forward add-multi") {
        Some("forward_add".into())
    } else if lower.starts_with("forward remove") || lower.starts_with("forward del") {
        Some("forward_remove".into())
    } else if lower.starts_with("forward stop") {
        Some("forward_stop".into())
    } else if lower.starts_with("forward start") {
        Some("forward_start".into())
    } else if lower.starts_with("forward list") {
        Some("forward_list".into())
    } else if lower.starts_with("config update")
        || lower.starts_with("host add")
        || lower.starts_with("host update")
        || lower.starts_with("host remove")
        || lower.starts_with("host delete")
    {
        Some("config_update".into())
    } else {
        Some("exec".into())
    }
}

/// Finding 16: Derive the outcome from exit_code and risk_level.
fn derive_audit_outcome(exit_code: Option<i32>, risk_level: RiskLevel) -> Option<String> {
    if risk_level == RiskLevel::Blocked && exit_code.is_none() {
        Some("blocked".into())
    } else {
        match exit_code {
            Some(0) => Some("success".into()),
            Some(_) => Some("error".into()),
            None => Some("error".into()),
        }
    }
}

fn detect_and_publish_audit_anomalies(entry: &AuditEntry) {
    let Ok(config) = crate::anomaly::load_anomaly_config() else {
        return;
    };
    if !config.enabled {
        return;
    }
    let filter = AuditFilter {
        since: Some((entry.ts - chrono::Duration::seconds(config.window_secs.max(1))).to_rfc3339()),
        until: Some(entry.ts.to_rfc3339()),
        limit: 1000,
        ..Default::default()
    };
    let Ok(entries) = list_audit_raw(&filter) else {
        return;
    };
    let findings = crate::anomaly::detect_anomalies(&entries, entry, &config);
    crate::anomaly::publish_anomalies(&findings);
}

/// Rotate audit log if it exceeds `max_size_bytes`.
///
/// Keeps a bounded number of rotated files (`audit.jsonl.1...`), so high-volume
/// operations retain more history before dropping the oldest entry.
pub fn rotate_audit_if_needed(max_size_bytes: u64) -> Result<()> {
    let _guard = audit_write_lock()?;
    rotate_audit_if_needed_unlocked(max_size_bytes)
}

fn rotate_audit_if_needed_unlocked(max_size_bytes: u64) -> Result<()> {
    let path = audit_path()?;
    if path.exists() && fs::metadata(&path)?.len() > max_size_bytes {
        rotate_active_audit_unlocked(&path)?;
    }
    Ok(())
}

fn rotate_active_audit_unlocked(path: &Path) -> Result<()> {
    const AUDIT_ROTATION_COUNT: usize = 10;
    // Shift existing rotations: `.n-1` -> `.n`, dropping the oldest if needed.
    for i in (2..=AUDIT_ROTATION_COUNT).rev() {
        let src = path.with_extension(format!("jsonl.{}", i - 1));
        let dst = path.with_extension(format!("jsonl.{i}"));
        if src.exists() {
            if dst.exists() {
                std::fs::remove_file(&dst)?;
            }
            std::fs::rename(&src, &dst)?;
        }
    }
    // Remove the overflow file when it would exceed the configured rotation count.
    let overflow = path.with_extension(format!("jsonl.{}", AUDIT_ROTATION_COUNT + 1));
    if overflow.exists() {
        let _ = std::fs::remove_file(&overflow);
    }

    // Current → .1
    let rotated = path.with_extension("jsonl.1");
    if rotated.exists() {
        std::fs::remove_file(&rotated)?;
    }
    std::fs::rename(path, &rotated)?;

    // Publish audit rotated event
    crate::events::publish_event(
        crate::events::EventType::AuditRotated,
        serde_json::json!({"file": rotated.display().to_string()}),
    );

    Ok(())
}

/// Rotate any nonempty active audit log under the same lock as append.
pub fn rotate_audit_now() -> Result<bool> {
    let _guard = audit_write_lock()?;
    let path = audit_path()?;
    if audit_file_len(&path)?.unwrap_or(0) == 0 {
        return Ok(false);
    }
    rotate_active_audit_unlocked(&path)?;
    Ok(true)
}

/// Public wrapper for audit rotation with the default 10 MB limit.
pub fn rotate_audit_core() -> Result<()> {
    rotate_audit_if_needed(10 * 1024 * 1024)
}

// ── Metrics Trends (F6-3) ───────────────────────────────────────────────────

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MetricsTrend {
    pub period: TrendPeriod,
    pub total_executions: usize,
    pub success_count: usize,
    pub failure_count: usize,
    pub blocked_count: usize,
    pub failure_rate: f64,
    pub risk_distribution: RiskDistribution,
    pub avg_duration_ms: f64,
    pub top_hosts: Vec<HostExecutionCount>,
    pub hourly_breakdown: Vec<HourlyBucket>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum TrendPeriod {
    Last24h,
    Last7d,
    Last30d,
    All,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RiskDistribution {
    pub low: usize,
    pub medium: usize,
    pub high: usize,
    pub blocked: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostExecutionCount {
    pub host: String,
    pub count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HourlyBucket {
    pub hour: String, // ISO-8601 truncated to hour
    pub count: usize,
    pub failures: usize,
}

/// Compute metrics trends from audit data.
pub fn compute_metrics_trend(period: TrendPeriod) -> Result<MetricsTrend> {
    let now = chrono::Utc::now();
    let since = match period {
        TrendPeriod::Last24h => Some((now - chrono::Duration::hours(24)).to_rfc3339()),
        TrendPeriod::Last7d => Some((now - chrono::Duration::days(7)).to_rfc3339()),
        TrendPeriod::Last30d => Some((now - chrono::Duration::days(30)).to_rfc3339()),
        TrendPeriod::All => None,
    };

    let filter = crate::types::AuditFilter {
        host: None,
        risk_level: None,
        exit_code: None,
        since,
        until: None,
        limit: usize::MAX,
        search: None,
        command_pattern: None,
        host_env: None,
        host_role: None,
        host_owner: None,
        decision: None,
        agent: None,
        host_scope: None,
    };

    let entries = list_audit_raw(&filter)?;

    let total_executions = entries.len();
    let failure_count = entries
        .iter()
        .filter(|e| e.exit_code.map(|c| c != 0).unwrap_or(true))
        .count();
    let success_count = total_executions.saturating_sub(failure_count);
    let blocked_count = entries
        .iter()
        .filter(|e| e.risk_level == RiskLevel::Blocked)
        .count();

    let failure_rate = if total_executions > 0 {
        failure_count as f64 / total_executions as f64
    } else {
        0.0
    };

    let risk_distribution = RiskDistribution {
        low: entries
            .iter()
            .filter(|e| e.risk_level == RiskLevel::Low)
            .count(),
        medium: entries
            .iter()
            .filter(|e| e.risk_level == RiskLevel::Medium)
            .count(),
        high: entries
            .iter()
            .filter(|e| e.risk_level == RiskLevel::High)
            .count(),
        blocked: entries
            .iter()
            .filter(|e| e.risk_level == RiskLevel::Blocked)
            .count(),
    };

    let avg_duration_ms = if total_executions > 0 {
        entries.iter().map(|e| e.duration_ms as f64).sum::<f64>() / total_executions as f64
    } else {
        0.0
    };

    // Top 10 hosts by execution count
    let mut host_counts: std::collections::HashMap<String, usize> =
        std::collections::HashMap::new();
    for e in &entries {
        *host_counts.entry(e.host.clone()).or_insert(0) += 1;
    }
    let mut top_hosts: Vec<HostExecutionCount> = host_counts
        .into_iter()
        .map(|(host, count)| HostExecutionCount { host, count })
        .collect();
    top_hosts.sort_by_key(|host| std::cmp::Reverse(host.count));
    top_hosts.truncate(10);

    // Hourly breakdown
    let mut hourly: std::collections::BTreeMap<String, (usize, usize)> =
        std::collections::BTreeMap::new();
    for e in &entries {
        let hour_key = e.ts.format("%Y-%m-%dT%H:00:00Z").to_string();
        let entry = hourly.entry(hour_key).or_insert((0, 0));
        entry.0 += 1;
        if e.exit_code.map(|c| c != 0).unwrap_or(true) {
            entry.1 += 1;
        }
    }
    let hourly_breakdown: Vec<HourlyBucket> = hourly
        .into_iter()
        .map(|(hour, (count, failures))| HourlyBucket {
            hour,
            count,
            failures,
        })
        .collect();

    Ok(MetricsTrend {
        period,
        total_executions,
        success_count,
        failure_count,
        blocked_count,
        failure_rate,
        risk_distribution,
        avg_duration_ms,
        top_hosts,
        hourly_breakdown,
    })
}

pub fn redact_sensitive_text(input: &str) -> String {
    // Anti-bypass: no whole-text skip here. Existing markers are protected
    // inside `redact_with_rules` (placeholder swap), so a marker-looking
    // substring in remote output must not disable redaction for the rest of
    // the text (e.g. `echo '<REDACTED:ip> 10.0.0.1'` must still redact the IP).

    // First pass: the rule set from `redact_rules.json`, seeded from
    // `redaction::default_rules()` (IP, API keys, JWT, hex blobs). If that
    // file is missing or malformed, the redaction module returns a fixed safe
    // marker instead of allowing the input through without custom rules.
    //
    // This reads the file rather than calling `redact_default` directly, which
    // is what makes the rule set user-editable at all: the file is the source
    // of truth for every redaction the app performs — audit records,
    // notifications, playbook results and the diagnostic export.
    let regex_redacted = crate::redaction::redact_with_user_rules(input);

    // Credential-shaped patterns the generic rules miss: URL inline credentials
    // (`scheme://user:secret@host`) and `sshpass -p <pw>`. Applied on the
    // regex output before the token walk.
    let url_creds_redacted = regex::Regex::new(r"(?i)([a-z][a-z0-9+.-]*://[^/\s:@]+:)([^/\s@]+)@")
        .map(|re| re.replace(&regex_redacted, "$1[REDACTED]@"))
        .unwrap_or_else(|_| regex_redacted.clone().into());
    let sshpass_redacted = match regex::Regex::new(r"(?i)(sshpass\s+-p\s+)(\S+)") {
        Ok(re) => re.replace(&url_creds_redacted, "$1[REDACTED]").into_owned(),
        Err(_) => url_creds_redacted.to_string(),
    };
    let regex_redacted = sshpass_redacted;

    // Second pass: existing token-based heuristics (keyword=value, bearer,
    // private keys, high-entropy strings).
    let upper = regex_redacted.to_ascii_uppercase();
    if upper.contains("BEGIN ") && upper.contains("PRIVATE KEY") {
        return "[REDACTED PRIVATE KEY]".to_string();
    }

    let mut out = Vec::new();
    let mut redact_next = false;
    let lower_context_wants_attached_password = {
        let lowered = regex_redacted.to_ascii_lowercase();
        ["mysql", "mysqldump", "mongosh", "mongo "]
            .iter()
            .any(|tool| lowered.contains(tool))
    };
    for token in regex_redacted.split_whitespace() {
        let lower = token.to_ascii_lowercase();
        if redact_next {
            if matches!(lower.as_str(), "bearer" | "basic") {
                redact_next = true;
                continue;
            }
            out.push("[REDACTED]".to_string());
            redact_next = false;
            continue;
        }
        // Separated password options: `--password <pw>`, `--pass <pw>`,
        // `--pwd <pw>`. Bare `-p` is NOT a trigger — `ssh -p 2222` is a port.
        if matches!(lower.as_str(), "--password" | "--pass" | "--pwd") {
            out.push(token.to_string());
            redact_next = true;
            continue;
        }
        // Attached password options: mysql-family glued `-p<pw>`. Applied only
        // when the command mentions the tools whose `-p` convention this is —
        // a bare `-p<pw>` heuristic would eat unrelated flags (`-prod`,
        // `-profile`). A pure number (`-p2222`) is a port — keep it.
        if token.len() > 2
            && token.starts_with("-p")
            && !token[2..].starts_with('-')
            && !token[2..].chars().all(|c| c.is_ascii_digit())
            && lower_context_wants_attached_password
        {
            out.push("-p[REDACTED]".to_string());
            continue;
        }
        if let Some((key, _)) = token.split_once('=') {
            let key_lower = key.to_ascii_lowercase();
            if is_sensitive_key(&key_lower) {
                out.push(format!("{key}=[REDACTED]"));
                continue;
            }
        }
        if is_sensitive_key(&lower) {
            out.push(token.to_string());
            redact_next = true;
            continue;
        }
        out.push(redact_token_fallback(token));
    }
    out.join(" ")
}

fn redact_token_fallback(token: &str) -> String {
    let url_redacted = redact_url_userinfo(token);
    if looks_like_high_entropy_secret(&url_redacted) {
        "[REDACTED]".to_string()
    } else {
        url_redacted
    }
}

fn redact_url_userinfo(token: &str) -> String {
    let Some(scheme_end) = token.find("://") else {
        return token.to_string();
    };
    let authority_start = scheme_end + 3;
    let authority_end = token[authority_start..]
        .find(['/', '?', '#'])
        .map(|idx| authority_start + idx)
        .unwrap_or(token.len());
    let authority = &token[authority_start..authority_end];
    let Some(at_idx) = authority.rfind('@') else {
        return token.to_string();
    };
    let host_start = authority_start + at_idx + 1;
    format!(
        "{}[REDACTED]@{}",
        &token[..authority_start],
        &token[host_start..]
    )
}

fn looks_like_high_entropy_secret(token: &str) -> bool {
    let trimmed = token.trim_matches(|ch: char| {
        matches!(
            ch,
            '"' | '\'' | '`' | ',' | ';' | ')' | '(' | '[' | ']' | '{' | '}' | '<' | '>'
        )
    });
    let value = trimmed
        .strip_prefix("sha256:")
        .or_else(|| trimmed.strip_prefix("SHA256:"))
        .unwrap_or(trimmed);
    if value.len() >= 32 && value.chars().all(|ch| ch.is_ascii_hexdigit()) {
        return true;
    }
    if value.len() < 40 {
        return false;
    }
    let mut has_alpha = false;
    let mut has_digit = false;
    let mut has_secret_alphabet = false;
    let mut valid = true;
    for ch in value.chars() {
        if ch.is_ascii_alphabetic() {
            has_alpha = true;
        } else if ch.is_ascii_digit() {
            has_digit = true;
        } else if matches!(ch, '+' | '/' | '_' | '-' | '=') {
            has_secret_alphabet = true;
        } else {
            valid = false;
            break;
        }
    }
    valid && has_alpha && has_digit && has_secret_alphabet
}

fn is_sensitive_key(key: &str) -> bool {
    matches!(
        key.trim_start_matches('-').trim_end_matches(':'),
        "password"
            | "passwd"
            | "pwd"
            | "pgpassword"
            | "mysql_pwd"
            | "mysql_password"
            | "token"
            | "secret"
            | "api-key"
            | "apikey"
            | "access-token"
            | "authorization"
            | "bearer"
            | "cookie"
            | "set-cookie"
    )
}

pub fn list_audit_raw(filter: &AuditFilter) -> Result<Vec<AuditEntry>> {
    ensure_config_dir()?;
    let path = audit_path()?;
    if !path.exists() {
        return Ok(Vec::new());
    }
    if filter.limit == 0 {
        return Ok(Vec::new());
    }

    let since = filter
        .since
        .as_deref()
        .and_then(|s| s.parse::<chrono::DateTime<chrono::Utc>>().ok());
    let until = filter
        .until
        .as_deref()
        .and_then(|s| s.parse::<chrono::DateTime<chrono::Utc>>().ok());

    // Build a lookup map from host name to labels for host group filtering.
    let host_label_map: Option<HostLabelMap> =
        if filter.host_env.is_some() || filter.host_role.is_some() || filter.host_owner.is_some() {
            let config = load_config().unwrap_or_default();
            let mut map = std::collections::HashMap::new();
            for h in &config.hosts {
                map.insert(
                    h.name.clone(),
                    (h.env.clone(), h.role.clone(), h.owner.clone()),
                );
            }
            Some(map)
        } else {
            None
        };

    // Compute the set of host names matching the host group filters.
    let matching_hosts: Option<std::collections::HashSet<String>> = host_label_map.map(|map| {
        map.into_iter()
            .filter(|(_, (env, role, owner))| {
                let env_ok = match &filter.host_env {
                    Some(v) => env
                        .as_deref()
                        .map(|e| e.eq_ignore_ascii_case(v))
                        .unwrap_or(false),
                    None => true,
                };
                let role_ok = match &filter.host_role {
                    Some(v) => role
                        .as_deref()
                        .map(|r| r.eq_ignore_ascii_case(v))
                        .unwrap_or(false),
                    None => true,
                };
                let owner_ok = match &filter.host_owner {
                    Some(v) => owner
                        .as_deref()
                        .map(|o| o.eq_ignore_ascii_case(v))
                        .unwrap_or(false),
                    None => true,
                };
                env_ok && role_ok && owner_ok
            })
            .map(|(name, _)| name)
            .collect()
    });

    let search_lower = filter.search.as_deref().map(|s| s.to_lowercase());

    let matches = |e: &AuditEntry| -> bool {
        if let Some(host_scope) = &filter.host_scope {
            if !host_scope
                .iter()
                .any(|host| host.eq_ignore_ascii_case(&e.host))
            {
                return false;
            }
        }
        if let Some(h) = &filter.host {
            if !e.host.eq_ignore_ascii_case(h) {
                return false;
            }
        }
        if let Some(r) = filter.risk_level {
            if e.risk_level != r {
                return false;
            }
        }
        if let Some(code) = filter.exit_code {
            if e.exit_code != Some(code) {
                return false;
            }
        }
        if let Some(decision) = filter.decision {
            if e.decision != Some(decision) {
                return false;
            }
        }
        if let Some(agent) = &filter.agent {
            if !e
                .source
                .as_deref()
                .is_some_and(|source| source.eq_ignore_ascii_case(agent))
            {
                return false;
            }
        }
        if let Some(since) = since {
            if e.ts < since {
                return false;
            }
        }
        if let Some(until) = until {
            if e.ts > until {
                return false;
            }
        }
        // F6-1: full-text search (case-insensitive substring on command and host)
        if let Some(ref needle) = search_lower {
            if !e.command.to_lowercase().contains(needle)
                && !e.host.to_lowercase().contains(needle)
                && !e
                    .reason
                    .as_deref()
                    .unwrap_or("")
                    .to_lowercase()
                    .contains(needle)
                && !e
                    .change_id
                    .as_deref()
                    .unwrap_or("")
                    .to_lowercase()
                    .contains(needle)
                && !e
                    .source
                    .as_deref()
                    .unwrap_or("")
                    .to_lowercase()
                    .contains(needle)
            {
                return false;
            }
        }
        // F6-1: command pattern (glob-style match)
        if let Some(ref pattern) = filter.command_pattern {
            if !glob_match(pattern, &e.command) {
                return false;
            }
        }
        // F6-1: host group filtering
        if let Some(ref hosts_set) = matching_hosts {
            if !hosts_set.contains(&e.host) {
                return false;
            }
        }
        true
    };

    // J2: scan newest-first and stop early. The result is the newest `limit`
    // matching entries (newest-first), identical to the previous
    // collect-all → reverse → truncate, but without parsing the whole file in
    // the common "recent N" case.
    let mut entries: Vec<AuditEntry> = Vec::new();
    visit_lines_reverse(&path, |line| {
        if entries.len() >= filter.limit {
            return Ok(false);
        }
        let Ok(entry) = serde_json::from_str::<AuditEntry>(line) else {
            return Ok(true);
        };
        // Entries are appended with `ts = Utc::now()`, so file order is
        // non-decreasing in time. Reading backward, once we pass `since` every
        // earlier line is older too — bounding metrics/trend (since-window)
        // scans without parsing ancient history. `matches` still rechecks the
        // bound, so this only ever stops work earlier, never changes the result.
        if let Some(since) = since {
            if entry.ts < since {
                return Ok(false);
            }
        }
        if matches(&entry) {
            entries.push(entry);
        }
        Ok(true)
    })?;
    Ok(entries)
}

fn visit_lines_reverse(path: &Path, mut visit: impl FnMut(&str) -> Result<bool>) -> Result<()> {
    const CHUNK_SIZE: u64 = 64 * 1024;

    let mut file =
        File::open(path).with_context(|| format!("failed to open audit log {}", path.display()))?;
    let mut pos = file
        .seek(SeekFrom::End(0))
        .with_context(|| format!("failed to seek audit log {}", path.display()))?;
    let mut carry: Vec<u8> = Vec::new();

    while pos > 0 {
        let read_len = CHUNK_SIZE.min(pos) as usize;
        pos -= read_len as u64;
        file.seek(SeekFrom::Start(pos))
            .with_context(|| format!("failed to seek audit log {}", path.display()))?;
        let mut buf = vec![0; read_len];
        file.read_exact(&mut buf)
            .with_context(|| format!("failed to read audit log {}", path.display()))?;
        buf.extend_from_slice(&carry);

        let mut end = buf.len();
        while let Some(idx) = buf[..end].iter().rposition(|byte| *byte == b'\n') {
            let line = &buf[idx + 1..end];
            if !line.is_empty() {
                let line = std::str::from_utf8(line)
                    .with_context(|| format!("audit log is not valid UTF-8: {}", path.display()))?;
                if !visit(line)? {
                    return Ok(());
                }
            }
            end = idx;
        }
        carry = buf[..end].to_vec();
    }

    if !carry.is_empty() {
        let line = std::str::from_utf8(&carry)
            .with_context(|| format!("audit log is not valid UTF-8: {}", path.display()))?;
        let _ = visit(line)?;
    }

    Ok(())
}

/// Simple glob-style pattern matching supporting `*` (any sequence) and `?` (any single char).
/// Case-insensitive.
pub fn glob_match(pattern: &str, text: &str) -> bool {
    let pat: Vec<char> = pattern.to_lowercase().chars().collect();
    let txt: Vec<char> = text.to_lowercase().chars().collect();
    let mut prev = vec![false; txt.len() + 1];
    prev[0] = true;

    for pattern_char in pat {
        let mut next = vec![false; txt.len() + 1];
        if pattern_char == '*' {
            next[0] = prev[0];
            for i in 1..=txt.len() {
                next[i] = prev[i] || next[i - 1];
            }
        } else {
            for i in 1..=txt.len() {
                next[i] = prev[i - 1] && (pattern_char == '?' || pattern_char == txt[i - 1]);
            }
        }
        prev = next;
    }
    prev[txt.len()]
}

// ── Audit Export (F6-2) ─────────────────────────────────────────────────────

/// Export audit entries as JSONL (one JSON object per line).
/// Redaction is already applied at write time, so entries are emitted as-is.
pub fn export_audit_jsonl(filter: &AuditFilter) -> Result<String> {
    let entries = list_audit_raw(filter)?;
    let mut output = String::new();
    for entry in &entries {
        output.push_str(&serde_json::to_string(entry)?);
        output.push('\n');
    }
    Ok(output)
}

/// Export audit entries as CSV with headers.
/// Fields: id, timestamp, host, command, exit_code, duration_ms, risk_level, reason, change_id, source
/// Fields containing commas, quotes, or newlines are properly quoted/escaped per RFC 4180.
pub fn export_audit_csv(filter: &AuditFilter) -> Result<String> {
    let entries = list_audit_raw(filter)?;
    let mut output = String::new();
    // Header row
    output.push_str(
        "id,timestamp,host,command,exit_code,duration_ms,risk_level,reason,change_id,source\n",
    );
    for entry in &entries {
        output.push_str(&format!(
            "{},{},{},{},{},{},{},{},{},{}\n",
            entry.id,
            entry.ts.to_rfc3339(),
            csv_escape(&entry.host),
            csv_escape(&entry.command),
            entry.exit_code.map(|c| c.to_string()).unwrap_or_default(),
            entry.duration_ms,
            entry.risk_level,
            csv_escape(entry.reason.as_deref().unwrap_or("")),
            csv_escape(entry.change_id.as_deref().unwrap_or("")),
            csv_escape(entry.source.as_deref().unwrap_or("")),
        ));
    }
    Ok(output)
}

/// Escape a field value for CSV output per RFC 4180.
/// If the value contains a comma, double-quote, or newline, wrap it in
/// double-quotes and double any internal quotes.
fn csv_escape(value: &str) -> String {
    if value.contains(',') || value.contains('"') || value.contains('\n') {
        format!("\"{}\"", value.replace('"', "\"\""))
    } else {
        value.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn identical_tasks_have_independent_approval_evidence() {
        let host = "task-audit-test-host";
        let command = "echo task-audit-test";
        let ((), ()) = tokio::join!(
            with_exec_task_audit("first".into(), async {
                note_human_approval(host, command);
                tokio::task::yield_now().await;
                assert_eq!(take_human_approval(host, command), Some(None));
            }),
            with_exec_task_audit("second".into(), async {
                note_human_rewrite(host, command, "echo original");
                tokio::task::yield_now().await;
                assert_eq!(
                    take_human_approval(host, command),
                    Some(Some("echo original".into()))
                );
            }),
        );
        with_exec_task_audit("cancelled".into(), async {
            note_human_approval(host, command);
        })
        .await;
        assert_eq!(take_human_approval(host, command), None);
        with_exec_task_audit("unapproved".into(), async {
            assert_eq!(take_human_approval(host, command), None);
        })
        .await;
    }

    #[tokio::test]
    async fn batch_approval_evidence_is_inherited_by_workers_and_never_leaks() {
        let context = ExecAuditContext::new(None);
        with_exec_audit_context(context, async {
            note_human_rewrite("review-one", "echo identical", "first");
            note_human_rewrite("review-two", "echo identical", "second");
            let one = tokio::spawn(inherit_exec_audit(async {
                take_human_approval("review-one", "echo identical")
            }));
            let two = tokio::spawn(inherit_exec_audit(async {
                take_human_approval("review-two", "echo identical")
            }));
            assert_eq!(one.await.unwrap(), Some(Some("first".into())));
            assert_eq!(two.await.unwrap(), Some(Some("second".into())));
            note_human_approval("review-one", "echo unused");
        })
        .await;
        assert_eq!(take_human_approval("review-one", "echo unused"), None);
    }

    #[test]
    fn redaction_covers_credential_shaped_commands() {
        // The live path reads `redact_rules.json` out of the config dir and
        // seeds it on first use, so this test owns a directory: without one it
        // races with every test that points the process-wide
        // `AGENT2SSH_CONFIG_DIR` at a scratch directory and deletes it on drop,
        // which surfaced as `[REDACTION UNAVAILABLE]`.
        let _config = TestConfigDir::new("redact-credential-shaped");
        // mysql glued -p<pw>: redacted only in the mysql/mongo context.
        assert_eq!(
            redact_sensitive_text("mysql -uroot -pS3cret db"),
            "mysql -uroot -p[REDACTED] db"
        );
        // ...and NOT outside that context: -production survives.
        assert_eq!(
            redact_sensitive_text("deploy -production all"),
            "deploy -production all"
        );
        // A bare -p with a number is a port — kept verbatim.
        assert_eq!(redact_sensitive_text("ssh -p 2222 zos"), "ssh -p 2222 zos");
        // sshpass -p <pw>, glued by the dedicated regex.
        assert!(redact_sensitive_text("sshpass -p hunter2 ssh host").contains("[REDACTED]"));
        assert!(!redact_sensitive_text("sshpass -p hunter2 ssh host").contains("hunter2"));
        // Separated long options keep the flag, lose the value.
        let out = redact_sensitive_text("backup --password hunter2 --all");
        assert!(out.contains("--password [REDACTED]"), "{out}");
        // URL inline credentials: the secret must not survive (the built-in
        // rule set may drop the whole userinfo — stricter, still acceptable).
        let out = redact_sensitive_text("backup mysql://root:pw123@db1/app");
        assert!(!out.contains("pw123"), "{out}");
        assert!(out.contains("db1/app"), "{out}");
        // Plain keyword=value still covered (existing heuristic).
        assert_eq!(
            redact_sensitive_text("export PGpassword=zzz"),
            "export PGpassword=[REDACTED]"
        );
    }

    #[test]
    fn test_config_dir_uses_env_override() {
        let expected =
            std::env::temp_dir().join(format!("agent2ssh-config-{}", uuid::Uuid::new_v4()));

        assert_eq!(
            config_dir_override(Some(expected.display().to_string())).unwrap(),
            expected
        );
        assert!(config_dir_override(Some("   ".to_string())).is_none());
        assert!(config_dir_override(None).is_none());
    }

    #[cfg(unix)]
    #[test]
    fn test_restrict_file_to_owner_sets_0600() {
        use std::os::unix::fs::PermissionsExt;

        let path = std::env::temp_dir().join(format!("agent2ssh-perms-{}", uuid::Uuid::new_v4()));
        fs::write(&path, "secret").unwrap();

        restrict_file_to_owner(&path).unwrap();

        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        let _ = fs::remove_file(&path);
        assert_eq!(mode, 0o600);
    }

    /// Pins the step the rule files used to be able to skip: a file written
    /// through the shared path comes out owner-only, and a parent directory that
    /// does not exist yet is created rather than failing the write.
    #[cfg(unix)]
    #[test]
    fn test_write_private_json_hardens_and_creates_parents() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!("agent2ssh-wpj-{}", uuid::Uuid::new_v4()));
        let path = dir.join("nested").join("rules.json");

        write_private_json(&path, &["a", "b"]).unwrap();

        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        let written: Vec<String> =
            serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        let _ = fs::remove_dir_all(&dir);

        assert_eq!(mode, 0o600);
        assert_eq!(written, vec!["a".to_string(), "b".to_string()]);
    }

    #[cfg(unix)]
    #[test]
    fn test_write_private_text_replaces_atomically_and_cleans_temp_file() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!("agent2ssh-wpt-{}", uuid::Uuid::new_v4()));
        let path = dir.join("config.toml");

        write_private_text(&path, "first\n").unwrap();
        write_private_text(&path, "second\n").unwrap();

        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        let content = fs::read_to_string(&path).unwrap();
        let temp_files = fs::read_dir(&dir)
            .unwrap()
            .filter_map(Result::ok)
            .filter(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .contains(".config.toml.tmp-")
            })
            .count();
        let _ = fs::remove_dir_all(&dir);

        assert_eq!(mode, 0o600);
        assert_eq!(content, "second\n");
        assert_eq!(temp_files, 0);
    }

    #[test]
    fn migrate_config_stamps_legacy_version() {
        // A legacy file has no `schema_version`, so serde defaults it to 0.
        let legacy: AppConfig =
            serde_json::from_str(r#"{"hosts":[],"proxies":[],"groups":[]}"#).unwrap();
        assert_eq!(legacy.schema_version, 0);

        let migrated = migrate_config(legacy);
        assert_eq!(migrated.schema_version, CONFIG_SCHEMA_VERSION);
    }

    #[test]
    fn migrate_config_is_idempotent_and_does_not_downgrade() {
        // Already-current config is unchanged.
        let mut current = AppConfig {
            secrets_generation: 0,
            schema_version: CONFIG_SCHEMA_VERSION,
            ..Default::default()
        };
        current = migrate_config(current);
        assert_eq!(current.schema_version, CONFIG_SCHEMA_VERSION);

        // A file written by a hypothetical newer build is never downgraded.
        let future = AppConfig {
            secrets_generation: 0,
            schema_version: CONFIG_SCHEMA_VERSION + 5,
            ..Default::default()
        };
        let preserved = migrate_config(future);
        assert_eq!(preserved.schema_version, CONFIG_SCHEMA_VERSION + 5);
    }

    #[test]
    fn normalize_stamps_current_version_and_preserves_future() {
        // normalize bumps a legacy/zero version up to current...
        let stamped = normalize_config(AppConfig::default());
        assert_eq!(stamped.schema_version, CONFIG_SCHEMA_VERSION);

        // ...but never below an existing higher version.
        let future = AppConfig {
            secrets_generation: 0,
            schema_version: CONFIG_SCHEMA_VERSION + 2,
            ..Default::default()
        };
        let normalized = normalize_config(future);
        assert_eq!(normalized.schema_version, CONFIG_SCHEMA_VERSION + 2);
    }

    #[test]
    #[serial_test::serial]
    fn save_config_writes_backup_of_previous_file() {
        // Isolate the config dir for this test process.
        let dir = std::env::temp_dir().join(format!("agent2ssh-bak-{}", uuid::Uuid::new_v4()));
        std::env::set_var(CONFIG_DIR_ENV, &dir);

        let first = AppConfig {
            secrets_generation: 0,
            hosts: vec![crate::types::HostProfile {
                ai_allowed: true,
                name: "alpha".into(),
                host: "alpha.example".into(),
                user: None,
                port: None,
                key_path: None,
                su_password: None,
                password: None,
                jump_host: None,
                proxy_id: None,
                risk_override: None,
                tags: vec![],
                group: default_host_group(),
                env: None,
                role: None,
                owner: None,
                init_command: None,
                passphrase: None,
            }],
            ..Default::default()
        };
        save_config(&first).unwrap();
        assert!(
            !dir.join("hosts.json.bak").exists(),
            "no backup on first write"
        );

        // Second save snapshots the first file into hosts.json.bak.
        let mut second = first.clone();
        second.hosts[0].host = "beta.example".into();
        save_config(&second).unwrap();

        let backup = dir.join("hosts.json.bak");
        assert!(backup.exists(), "backup created on overwrite");
        let backup_raw = fs::read_to_string(&backup).unwrap();
        assert!(
            backup_raw.contains("alpha.example"),
            "backup holds the previous version, got: {backup_raw}"
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn passwords_persist_as_marker_not_plaintext() {
        // cfg(test) routes secrets to the in-memory backend.
        let dir = std::env::temp_dir().join(format!("agent2ssh-kc-{}", uuid::Uuid::new_v4()));
        std::env::set_var(CONFIG_DIR_ENV, &dir);

        let host = crate::types::HostProfile {
            ai_allowed: true,
            name: "kc-host".into(),
            host: "10.0.0.9".into(),
            user: Some("root".into()),
            port: Some(22),
            key_path: None,
            su_password: None,
            password: Some("super-secret".into()),
            jump_host: None,
            proxy_id: None,
            risk_override: None,
            tags: vec![],
            group: default_host_group(),
            env: None,
            role: None,
            owner: None,
            init_command: None,
            passphrase: Some("key-passphrase".into()),
        };
        save_config(&AppConfig {
            secrets_generation: 0,
            hosts: vec![host],
            ..Default::default()
        })
        .unwrap();

        // On disk: the marker, never the plaintext.
        let raw = fs::read_to_string(dir.join("hosts.json")).unwrap();
        assert!(
            !raw.contains("super-secret"),
            "plaintext password must not be on disk: {raw}"
        );
        assert!(
            !raw.contains("key-passphrase"),
            "plaintext key passphrase must not be on disk: {raw}"
        );
        assert!(
            raw.contains(crate::secrets::SECRET_REF),
            "on-disk password must be the reference marker: {raw}"
        );

        // On load: the real password is resolved back from the store.
        let loaded = load_config().unwrap();
        assert_eq!(loaded.hosts[0].password.as_deref(), Some("super-secret"));
        assert_eq!(
            loaded.hosts[0].passphrase.as_deref(),
            Some("key-passphrase")
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn migrate_secrets_moves_legacy_plaintext() {
        let dir = std::env::temp_dir().join(format!("agent2ssh-kc-mig-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);

        // Hand-write a legacy config with a plaintext password (as pre-K1 builds did).
        let legacy = r#"{
            "schema_version": 0,
            "groups": [],
            "proxies": [],
            "hosts": [{"name":"legacy","host":"1.2.3.4","password":"plain-pw","group":"default","tags":[]}]
        }"#;
        fs::write(dir.join("hosts.json"), legacy).unwrap();

        let migrated = migrate_plaintext_secrets().unwrap();
        assert_eq!(migrated, 1);

        let raw = fs::read_to_string(dir.join("hosts.json")).unwrap();
        assert!(
            !raw.contains("plain-pw"),
            "plaintext gone after migration: {raw}"
        );
        assert!(raw.contains(crate::secrets::SECRET_REF));

        // Idempotent: a second run finds nothing to migrate.
        assert_eq!(migrate_plaintext_secrets().unwrap(), 0);

        // The secret is still resolvable.
        let loaded = load_config().unwrap();
        assert_eq!(loaded.hosts[0].password.as_deref(), Some("plain-pw"));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn legacy_keyring_marker_is_preserved_and_not_migrated_as_plaintext() {
        let dir =
            std::env::temp_dir().join(format!("agent2ssh-legacy-kc-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);

        let legacy = format!(
            r#"{{
            "schema_version": 0,
            "groups": [],
            "proxies": [],
            "hosts": [{{"name":"legacy","host":"1.2.3.4","password":"{}","group":"default","tags":[]}}]
        }}"#,
            crate::secrets::LEGACY_KEYRING_REF
        );
        fs::write(dir.join("hosts.json"), legacy).unwrap();

        assert_eq!(migrate_plaintext_secrets().unwrap(), 0);
        let loaded = load_config().unwrap();
        assert_eq!(
            loaded.hosts[0].password.as_deref(),
            Some(crate::secrets::LEGACY_KEYRING_REF)
        );

        save_config(&loaded).unwrap();
        let raw = fs::read_to_string(dir.join("hosts.json")).unwrap();
        assert!(raw.contains(crate::secrets::LEGACY_KEYRING_REF));
        assert!(!raw.contains(crate::secrets::SECRET_REF));

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_redact_sensitive_text() {
        // The regex pass reads `redact_rules.json`, so this test pins the
        // thread-local config dir. Without it the expectations below would
        // depend on the developer's own rules file — deleting the hex rule
        // would fail the `generic` case — and every run would seed the real
        // `~/.agent2ssh/redact_rules.json`.
        let _dir = TestConfigDir::new("redacttext");
        let redacted = redact_sensitive_text(
            "deploy --token abc password=hunter2 --api-key key123 --safe value",
        );
        assert_eq!(
            redacted,
            "deploy --token [REDACTED] password=[REDACTED] --api-key [REDACTED] --safe value"
        );

        let auth = redact_sensitive_text("Authorization: Bearer abc123\ncookie=session-id");
        assert_eq!(auth, "Authorization: [REDACTED] cookie=[REDACTED]");

        let private_key = redact_sensitive_text(
            "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----",
        );
        assert_eq!(private_key, "[REDACTED PRIVATE KEY]");

        let generic = redact_sensitive_text(
            "curl https://user:pass@example.com/hook key 0123456789abcdef0123456789abcdef eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9_1234567890",
        );
        assert_eq!(
            generic,
            "curl https://[REDACTED]@example.com/hook key <REDACTED:hex> [REDACTED]"
        );

        let safe = redact_sensitive_text(
            "session 550e8400-e29b-41d4-a716-446655440000 /tmp/agent2ssh-run output.txt",
        );
        assert_eq!(
            safe,
            "session 550e8400-e29b-41d4-a716-446655440000 /tmp/agent2ssh-run output.txt"
        );
    }

    #[test]
    fn test_glob_match_exact() {
        assert!(glob_match("hello", "hello"));
        assert!(!glob_match("hello", "world"));
    }

    #[test]
    fn test_glob_match_star() {
        assert!(glob_match("*", "anything"));
        assert!(glob_match("sudo *", "sudo rm -rf /"));
        assert!(glob_match("*.sh", "deploy.sh"));
        assert!(!glob_match("*.sh", "deploy.py"));
        assert!(glob_match(
            "kubectl delete *",
            "kubectl delete namespace default"
        ));
    }

    #[test]
    fn test_glob_match_question() {
        assert!(glob_match("h?llo", "hello"));
        assert!(glob_match("h?llo", "hallo"));
        assert!(!glob_match("h?llo", "heello"));
    }

    #[test]
    fn test_glob_match_case_insensitive() {
        assert!(glob_match("SUDO *", "sudo whoami"));
        assert!(glob_match("sudo *", "SUDO REBOOT"));
    }

    #[test]
    fn test_glob_match_many_stars_is_linear_safe() {
        let pattern = format!("{}z", "*a".repeat(128));
        assert!(!glob_match(&pattern, &"a".repeat(128)));
    }

    #[test]
    fn test_audit_filter_search() {
        // Test the search/glob logic directly without relying on env vars
        // (env vars have race conditions in parallel tests)
        use crate::types::{AuditEntry, RiskLevel};

        let entry1 = AuditEntry {
            host: "prod-server".into(),
            command: "sudo apt update".into(),
            exit_code: Some(0),
            duration_ms: 100,
            risk_level: RiskLevel::High,
            reason: None,
            change_id: None,
            source: None,
            ..AuditEntry::test_fixture()
        };
        let entry2 = AuditEntry {
            host: "dev-box".into(),
            command: "ls -la".into(),
            exit_code: Some(0),
            duration_ms: 50,
            risk_level: RiskLevel::Low,
            reason: None,
            change_id: None,
            source: None,
            ..AuditEntry::test_fixture()
        };

        // Test search: "apt" should match entry1's command
        let needle = "apt".to_lowercase();
        let entries = [&entry1, &entry2];
        let matches: Vec<_> = entries
            .iter()
            .filter(|e| {
                e.command.to_lowercase().contains(&needle)
                    || e.host.to_lowercase().contains(&needle)
            })
            .collect();
        assert_eq!(matches.len(), 1);
        assert!(matches[0].command.contains("apt"));

        // Test search: "prod" should match entry1's host
        let needle = "prod".to_lowercase();
        let entries = [&entry1, &entry2];
        let matches: Vec<_> = entries
            .iter()
            .filter(|e| {
                e.command.to_lowercase().contains(&needle)
                    || e.host.to_lowercase().contains(&needle)
            })
            .collect();
        assert_eq!(matches.len(), 1);
        assert_eq!(matches[0].host, "prod-server");
    }

    #[test]
    fn test_audit_filter_command_pattern() {
        use crate::types::{AuditEntry, RiskLevel};

        let entry1 = AuditEntry {
            host: "server".into(),
            command: "kubectl delete namespace default".into(),
            exit_code: Some(0),
            duration_ms: 200,
            risk_level: RiskLevel::High,
            reason: None,
            change_id: None,
            source: None,
            ..AuditEntry::test_fixture()
        };
        let entry2 = AuditEntry {
            host: "server".into(),
            command: "ls -la".into(),
            exit_code: Some(0),
            duration_ms: 50,
            risk_level: RiskLevel::Low,
            reason: None,
            change_id: None,
            source: None,
            ..AuditEntry::test_fixture()
        };

        // Test command_pattern: "kubectl delete *" should match entry1
        let pattern = "kubectl delete *";
        let entries = [&entry1, &entry2];
        let matches: Vec<_> = entries
            .iter()
            .filter(|e| glob_match(pattern, &e.command))
            .collect();
        assert_eq!(matches.len(), 1);
        assert!(matches[0].command.starts_with("kubectl delete"));

        // Test command_pattern: "ls *" should match entry2
        let pattern = "ls *";
        let entries = [&entry1, &entry2];
        let matches: Vec<_> = entries
            .iter()
            .filter(|e| glob_match(pattern, &e.command))
            .collect();
        assert_eq!(matches.len(), 1);
        assert_eq!(matches[0].command, "ls -la");
    }

    // ── F6-3: Metrics trend tests ───────────────────────────────────────────

    #[test]
    fn test_metrics_trend_empty() {
        // compute_metrics_trend should work even if there is no audit data.
        // We don't set AGENT2SSH_CONFIG_DIR to avoid parallel test race conditions.
        // Just verify it returns a valid MetricsTrend with correct structure.
        let trend = super::compute_metrics_trend(super::TrendPeriod::All);
        // It should succeed regardless of whether audit data exists
        assert!(trend.is_ok(), "compute_metrics_trend should not fail");
        let trend = trend.unwrap();
        assert_eq!(trend.period, super::TrendPeriod::All);
        // Verify structural integrity
        assert!(trend.failure_rate >= 0.0 && trend.failure_rate <= 1.0);
        assert!(trend.avg_duration_ms >= 0.0);
        assert_eq!(
            trend.risk_distribution.low
                + trend.risk_distribution.medium
                + trend.risk_distribution.high
                + trend.risk_distribution.blocked,
            trend.total_executions
        );
    }

    #[test]
    fn test_risk_distribution_serialization() {
        let dist = super::RiskDistribution {
            low: 10,
            medium: 5,
            high: 2,
            blocked: 1,
        };
        let json = serde_json::to_string(&dist).unwrap();
        let de: super::RiskDistribution = serde_json::from_str(&json).unwrap();
        assert_eq!(de.low, 10);
        assert_eq!(de.medium, 5);
        assert_eq!(de.high, 2);
        assert_eq!(de.blocked, 1);
    }

    #[test]
    fn test_trend_period_values() {
        let periods = vec![
            super::TrendPeriod::Last24h,
            super::TrendPeriod::Last7d,
            super::TrendPeriod::Last30d,
            super::TrendPeriod::All,
        ];
        for p in &periods {
            let json = serde_json::to_string(p).unwrap();
            let de: super::TrendPeriod = serde_json::from_str(&json).unwrap();
            assert_eq!(*p, de);
        }
        // Verify serialized names
        assert_eq!(
            serde_json::to_string(&super::TrendPeriod::Last24h).unwrap(),
            "\"last24h\""
        );
        assert_eq!(
            serde_json::to_string(&super::TrendPeriod::Last7d).unwrap(),
            "\"last7d\""
        );
        assert_eq!(
            serde_json::to_string(&super::TrendPeriod::Last30d).unwrap(),
            "\"last30d\""
        );
        assert_eq!(
            serde_json::to_string(&super::TrendPeriod::All).unwrap(),
            "\"all\""
        );
    }

    // ── F6-2: Audit export tests ────────────────────────────────────────────

    #[test]
    #[serial_test::serial]
    fn test_export_audit_jsonl_empty() {
        // With a temp config dir (no audit data), JSONL export should be empty
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-export-jsonl-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        let filter = AuditFilter::default();
        let output = super::export_audit_jsonl(&filter).unwrap();
        assert!(output.is_empty(), "empty audit should return empty string");

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    #[serial_test::serial]
    fn test_export_audit_csv_headers() {
        // CSV output should always contain the correct header row
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-export-csv-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        let filter = AuditFilter::default();
        let output = super::export_audit_csv(&filter).unwrap();
        assert!(output.starts_with(
            "id,timestamp,host,command,exit_code,duration_ms,risk_level,reason,change_id,source\n"
        ));
        // Should only contain the header row (no data)
        assert_eq!(output.lines().count(), 1);

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    #[serial_test::serial]
    fn list_audit_raw_reverse_early_stop_is_correct() {
        // J2: the reverse early-stop scan must return the same newest-first,
        // limit-bounded results as the previous full parse, including under
        // host and since filters.
        let dir =
            std::env::temp_dir().join(format!("agent2ssh-auditscan-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &dir);

        let n: usize = 5000;
        let base = chrono::DateTime::<chrono::Utc>::from_timestamp(1_700_000_000, 0).unwrap();
        let mut body = String::new();
        for i in 0..n {
            let entry = super::AuditEntry {
                ts: base + chrono::Duration::seconds(i as i64),
                host: if i % 2 == 0 {
                    "alpha".into()
                } else {
                    "beta".into()
                },
                command: format!("cmd {i}"),
                exit_code: Some(0),
                duration_ms: 1,
                risk_level: super::RiskLevel::Low,
                reason: None,
                change_id: None,
                source: None,
                ..super::AuditEntry::test_fixture()
            };
            body.push_str(&serde_json::to_string(&entry).unwrap());
            body.push('\n');
        }
        std::fs::write(super::audit_path().unwrap(), body).unwrap();

        let commands = |filter: &AuditFilter| -> Vec<String> {
            super::list_audit_raw(filter)
                .unwrap()
                .into_iter()
                .map(|e| e.command)
                .collect()
        };

        // Newest 3, no filter -> highest indices, newest first.
        let recent = commands(&AuditFilter {
            limit: 3,
            ..Default::default()
        });
        assert_eq!(recent, vec!["cmd 4999", "cmd 4998", "cmd 4997"]);

        // Host filter: only even indices are "alpha".
        let alpha = commands(&AuditFilter {
            host: Some("alpha".into()),
            limit: 3,
            ..Default::default()
        });
        assert_eq!(alpha, vec!["cmd 4998", "cmd 4996", "cmd 4994"]);

        // Since window: entries with ts >= base+4997s -> indices 4997..4999.
        let since = (base + chrono::Duration::seconds(4997)).to_rfc3339();
        let windowed = commands(&AuditFilter {
            since: Some(since),
            limit: usize::MAX,
            ..Default::default()
        });
        assert_eq!(windowed, vec!["cmd 4999", "cmd 4998", "cmd 4997"]);

        // A daemon scope must be applied during the reverse scan, before the
        // result limit, or a burst of entries for another host could hide the
        // scoped host's older entries.
        let scoped = commands(&AuditFilter {
            host_scope: Some(vec!["beta".into()]),
            limit: 2,
            ..Default::default()
        });
        assert_eq!(scoped, vec!["cmd 4999", "cmd 4997"]);

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[serial_test::serial]
    fn load_config_reflects_saved_hosts_via_cache() {
        // I5: load_config is cached, but a save must invalidate it so the write
        // is never served stale within the same process.
        let config_dir =
            std::env::temp_dir().join(format!("agent2ssh-hostscache-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&config_dir).unwrap();
        std::env::set_var(CONFIG_DIR_ENV, &config_dir);

        // Drop any cache state leaked from an earlier test in this process.
        super::HOSTS_CACHE.invalidate();

        // Fresh dir: no hosts. This also populates the cache with the default.
        assert!(super::load_config().unwrap().hosts.is_empty());

        // Saving a host must be visible to the very next load (cache invalidated).
        let cfg: AppConfig = serde_json::from_value(serde_json::json!({
            "hosts": [{ "name": "alpha", "host": "10.0.0.1" }]
        }))
        .unwrap();
        super::save_config(&cfg).unwrap();

        let after_add = super::load_config().unwrap();
        assert_eq!(after_add.hosts.len(), 1, "saved host must be observed");
        assert_eq!(after_add.hosts[0].name, "alpha");

        // Removing it again must also be reflected immediately.
        super::save_config(&AppConfig::default()).unwrap();
        assert!(
            super::load_config().unwrap().hosts.is_empty(),
            "removal must invalidate the cache too"
        );

        std::env::remove_var(CONFIG_DIR_ENV);
        let _ = std::fs::remove_dir_all(&config_dir);
    }

    #[test]
    fn test_export_audit_csv_escaping() {
        // Test that csv_escape handles commas, quotes, and newlines
        assert_eq!(super::csv_escape("simple"), "simple");
        assert_eq!(super::csv_escape("has,comma"), "\"has,comma\"");
        assert_eq!(super::csv_escape("has\"quote"), "\"has\"\"quote\"");
        assert_eq!(super::csv_escape("has\nnewline"), "\"has\nnewline\"");
        assert_eq!(
            super::csv_escape("both,\"comma and quote\""),
            "\"both,\"\"comma and quote\"\"\""
        );
    }

    #[test]
    fn test_export_audit_jsonl_with_data() {
        // Test the JSONL and CSV formatting logic directly without relying on
        // env vars (which have race conditions in parallel tests).

        let entry1 = AuditEntry {
            host: "test-host".into(),
            command: "ls -la".into(),
            exit_code: Some(0),
            duration_ms: 100,
            risk_level: RiskLevel::Low,
            reason: None,
            change_id: None,
            source: None,
            ..AuditEntry::test_fixture()
        };
        let entry2 = AuditEntry {
            host: "prod-host".into(),
            command: "sudo apt update".into(),
            exit_code: Some(0),
            duration_ms: 5000,
            risk_level: RiskLevel::High,
            reason: Some("weekly update".into()),
            change_id: Some("CHG-001".into()),
            source: Some("cli".into()),
            ..AuditEntry::test_fixture()
        };

        let entries = vec![entry1, entry2];

        // Test JSONL formatting (same logic as export_audit_jsonl)
        let mut jsonl_output = String::new();
        for entry in &entries {
            jsonl_output.push_str(&serde_json::to_string(entry).unwrap());
            jsonl_output.push('\n');
        }
        let lines: Vec<&str> = jsonl_output.lines().collect();
        assert_eq!(lines.len(), 2, "should have 2 JSONL lines");
        for line in &lines {
            let parsed: serde_json::Value = serde_json::from_str(line).unwrap();
            assert!(parsed.get("host").is_some());
        }

        // Test CSV formatting (same logic as export_audit_csv)
        let mut csv_output = String::new();
        csv_output.push_str(
            "id,timestamp,host,command,exit_code,duration_ms,risk_level,reason,change_id\n",
        );
        for entry in &entries {
            csv_output.push_str(&format!(
                "{},{},{},{},{},{},{},{},{}\n",
                entry.id,
                entry.ts.to_rfc3339(),
                super::csv_escape(&entry.host),
                super::csv_escape(&entry.command),
                entry.exit_code.map(|c| c.to_string()).unwrap_or_default(),
                entry.duration_ms,
                entry.risk_level,
                super::csv_escape(entry.reason.as_deref().unwrap_or("")),
                super::csv_escape(entry.change_id.as_deref().unwrap_or("")),
            ));
        }
        let csv_lines: Vec<&str> = csv_output.lines().collect();
        assert_eq!(csv_lines.len(), 3, "header + 2 data rows");
        assert!(csv_lines[0].starts_with("id,"));
        // Verify data row contains expected values
        assert!(csv_lines[1].contains("test-host"));
        assert!(csv_lines[2].contains("prod-host"));
        assert!(csv_lines[2].contains("CHG-001"));
    }

    // ── S1-1: exec-multi audit context tests ───────────────────────────────

    #[test]
    fn test_exec_multi_audit_entries_reason_and_change_id() {
        // Verify that audit entries constructed for an exec-multi scenario
        // correctly carry reason and change_id through the full JSONL
        // serialisation round-trip — one entry per target host.
        //
        // Isolated because the entries are redacted through
        // `redact_sensitive_text`, which reads `redact_rules.json`.
        let _dir = TestConfigDir::new("execmulti");

        let reason = "deploy v2.3.1";
        let change_id = "CHG-20240614-001";
        let hosts = vec!["web-1", "web-2", "web-3"];

        // Simulate what append_audit does for each host in an exec-multi
        let mut jsonl_lines = Vec::new();
        for host in &hosts {
            let result = ExecResult {
                host: host.to_string(),
                command: "systemctl restart app".into(),
                exit_code: Some(0),
                stdout: "ok".into(),
                stderr: String::new(),
                duration_ms: 150,
                risk_level: RiskLevel::Medium,
                truncated: false,
                dropped_bytes: 0,
                side_effect: None,
                risk_unclassified: false,
            };
            // Mirror the AuditEntry construction in append_audit
            let entry = AuditEntry {
                host: result.host.clone(),
                command: redact_sensitive_text(&result.command),
                exit_code: result.exit_code,
                duration_ms: result.duration_ms,
                risk_level: RiskLevel::Medium,
                reason: Some(reason.to_string()),
                change_id: Some(change_id.to_string()),
                source: Some("mcp".into()),
                ..AuditEntry::test_fixture()
            };
            jsonl_lines.push(serde_json::to_string(&entry).unwrap());
        }

        assert_eq!(jsonl_lines.len(), 3, "one audit entry per host");

        let mut seen_hosts = Vec::new();
        for line in &jsonl_lines {
            let entry: AuditEntry = serde_json::from_str(line).unwrap();
            assert_eq!(
                entry.reason,
                Some(reason.into()),
                "audit entry for {} should have reason",
                entry.host
            );
            assert_eq!(
                entry.change_id,
                Some(change_id.into()),
                "audit entry for {} should have change_id",
                entry.host
            );
            assert_eq!(entry.command, "systemctl restart app");
            assert_eq!(entry.exit_code, Some(0));
            assert_eq!(entry.risk_level, RiskLevel::Medium);
            seen_hosts.push(entry.host);
        }

        for host in &hosts {
            assert!(
                seen_hosts.contains(&host.to_string()),
                "host {} should appear in audit entries",
                host
            );
        }
    }

    fn executed(host: &str, command: &str) -> ExecResult {
        ExecResult {
            host: host.into(),
            command: command.into(),
            exit_code: Some(0),
            stdout: String::new(),
            stderr: String::new(),
            duration_ms: 1,
            risk_level: RiskLevel::Medium,
            truncated: false,
            dropped_bytes: 0,
            side_effect: None,
            risk_unclassified: false,
        }
    }

    #[test]
    fn audit_records_decision_and_filters_by_decision_and_agent() {
        let _dir = TestConfigDir::new("auditdecision");

        // A command a human approved: the approval is matched to its entry once.
        note_human_approval("web-1", "systemctl restart app");
        append_audit(
            &executed("web-1", "systemctl restart app"),
            RiskLevel::Medium,
            None,
            None,
            Some("claude-code"),
        )
        .unwrap();
        // The same command again has no approval waiting, so it ran on policy.
        append_audit(
            &executed("web-1", "systemctl restart app"),
            RiskLevel::Medium,
            None,
            None,
            Some("cursor"),
        )
        .unwrap();
        // A command that never ran carries only an explicit verdict.
        let mut rejected = executed("web-1", "rm -rf /srv");
        rejected.exit_code = None;
        append_audit_with_decision(
            &rejected,
            RiskLevel::High,
            Some("command rejected by approver"),
            None,
            Some("claude-code"),
            Some((AuditDecision::Rejected, "human")),
        )
        .unwrap();
        // ...and without a verdict it records none rather than guessing.
        append_audit(
            &rejected,
            RiskLevel::High,
            Some("scope denied"),
            None,
            Some("cursor"),
        )
        .unwrap();

        let all = list_audit_raw(&AuditFilter {
            limit: 10,
            ..Default::default()
        })
        .unwrap();
        // Newest first: scope-denied, rejected, auto-allowed, approved.
        assert_eq!(all.len(), 4);
        assert_eq!(all[0].decision, None);
        assert_eq!(all[0].decided_by, None);
        assert_eq!(all[1].decision, Some(AuditDecision::Rejected));
        assert_eq!(all[1].decided_by.as_deref(), Some("human"));
        assert_eq!(all[2].decision, Some(AuditDecision::AutoAllowed));
        assert_eq!(all[2].decided_by.as_deref(), Some("rule"));
        assert_eq!(all[3].decision, Some(AuditDecision::Approved));
        assert_eq!(all[3].decided_by.as_deref(), Some("human"));

        let approved = list_audit_raw(&AuditFilter {
            decision: Some(AuditDecision::Approved),
            limit: 10,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(approved.len(), 1);
        assert_eq!(approved[0].source.as_deref(), Some("claude-code"));

        let cursor = list_audit_raw(&AuditFilter {
            agent: Some("CURSOR".into()),
            limit: 10,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(cursor.len(), 2);

        let both = list_audit_raw(&AuditFilter {
            agent: Some("claude-code".into()),
            decision: Some(AuditDecision::Rejected),
            limit: 10,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(both.len(), 1);
    }

    #[test]
    fn test_exec_multi_audit_entries_without_reason() {
        // Verify exec-multi without reason/change_id produces entries with None

        let entry = AuditEntry {
            host: "db-1".into(),
            command: "pg_dump mydb".into(),
            exit_code: Some(0),
            duration_ms: 3000,
            risk_level: RiskLevel::Low,
            reason: None,
            change_id: None,
            source: None,
            ..AuditEntry::test_fixture()
        };
        let json = serde_json::to_string(&entry).unwrap();
        let parsed: AuditEntry = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed.reason, None);
        assert_eq!(parsed.change_id, None);
        assert_eq!(parsed.host, "db-1");
    }

    #[test]
    fn test_audit_entry_jsonl_roundtrip_multi_host() {
        // Simulate a full exec-multi audit trail: write JSONL entries for
        // multiple hosts, read them back, and verify reason/change_id survive
        // the round-trip — including search-style filtering.

        let entries = [
            AuditEntry {
                host: "alpha".into(),
                command: "uptime".into(),
                exit_code: Some(0),
                duration_ms: 50,
                risk_level: RiskLevel::Low,
                reason: Some("health check".into()),
                change_id: Some("CHG-100".into()),
                source: Some("cli".into()),
                ..AuditEntry::test_fixture()
            },
            AuditEntry {
                host: "beta".into(),
                command: "df -h".into(),
                exit_code: Some(0),
                duration_ms: 80,
                risk_level: RiskLevel::Low,
                reason: None,
                change_id: None,
                source: None,
                ..AuditEntry::test_fixture()
            },
            AuditEntry {
                host: "gamma".into(),
                command: "free -m".into(),
                exit_code: Some(1),
                duration_ms: 120,
                risk_level: RiskLevel::Medium,
                reason: Some("health check".into()),
                change_id: Some("CHG-100".into()),
                source: Some("mcp".into()),
                ..AuditEntry::test_fixture()
            },
        ];

        // Write JSONL and read back
        let jsonl: String = entries
            .iter()
            .map(|e| serde_json::to_string(e).unwrap())
            .collect::<Vec<_>>()
            .join("\n");

        let parsed: Vec<AuditEntry> = jsonl
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();

        assert_eq!(parsed.len(), 3);

        // alpha and gamma share the same change_id
        let with_change: Vec<_> = parsed
            .iter()
            .filter(|e| e.change_id == Some("CHG-100".into()))
            .collect();
        assert_eq!(with_change.len(), 2);
        assert!(with_change.iter().any(|e| e.host == "alpha"));
        assert!(with_change.iter().any(|e| e.host == "gamma"));

        // beta has no reason/change_id
        let beta = parsed.iter().find(|e| e.host == "beta").unwrap();
        assert_eq!(beta.reason, None);
        assert_eq!(beta.change_id, None);

        // Search for "health" in reason context identifies the right entries
        let health_entries: Vec<_> = parsed
            .iter()
            .filter(|e| e.reason.as_deref() == Some("health check"))
            .collect();
        assert_eq!(health_entries.len(), 2);
    }
}
