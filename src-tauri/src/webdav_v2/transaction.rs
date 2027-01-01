//! Crash-recoverable local application. Every durable generation is described
//! by one control record, with a fully authenticated, private before/after
//! image. The control publication is the visibility fence for ordinary readers.

pub mod local_history;
use super::contract::{ContractError as Error, OperationId};
use crate::{config_pair, store, store_commit, webdav_sync::SYNCABLE_FILES};
use aes_gcm::{
    aead::{Aead, KeyInit, Payload},
    Aes256Gcm, Nonce,
};
use anyhow::{anyhow, bail, ensure, Context};
use base64::prelude::{Engine as _, BASE64_STANDARD};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    io::{self, Write},
    path::{Component, Path, PathBuf},
};
use uuid::Uuid;
use zeroize::Zeroizing;

type Result<T> = std::result::Result<T, Error>;

const DIRECTORY: &str = "webdav-v2/local";
const CONTROL: &str = "control.json";
const KEY: &str = "key.bin";
const HOSTS: &str = "hosts.json";
const SECRETS: &str = crate::secrets::SECRETS_FILE;
const LEAF_LOCKS: &[&str] = &[
    ".keys.lock",
    ".snippets.lock",
    ".playbooks.lock",
    ".known_hosts.lock",
    ".secrets.lock",
];

/// A path-keyed application. Only configuration-relative destinations in
/// the V2 projection are accepted. The callback must not use locking entry
/// points, perform network IO, or publish files itself.
#[derive(Default)]
pub(crate) struct WriteSet(BTreeMap<PathBuf, Staged>);

enum Staged {
    Replace(Zeroizing<Vec<u8>>),
    State(Zeroizing<Vec<u8>>),
    Remove,
}

impl WriteSet {
    pub(crate) fn replace(&mut self, path: impl AsRef<Path>, bytes: Vec<u8>) -> Result<()> {
        self.insert(path.as_ref(), Staged::Replace(Zeroizing::new(bytes)))
    }

    pub(crate) fn remove(&mut self, path: impl AsRef<Path>) -> Result<()> {
        self.insert(path.as_ref(), Staged::Remove)
    }

    pub(super) fn replace_state(&mut self, path: PathBuf, bytes: Vec<u8>) -> Result<()> {
        self.insert(&path, Staged::State(Zeroizing::new(bytes)))
    }

    fn insert(&mut self, path: &Path, staged: Staged) -> Result<()> {
        let kind = destination(path).ok_or(Error::InvalidRequest)?;
        if (kind == Destination::State) != matches!(staged, Staged::State(_))
            || matches!(staged, Staged::Remove) && kind == Destination::Pair
        {
            return Err(Error::InvalidRequest);
        }
        let normalized = path.components().collect::<PathBuf>();
        if self.0.keys().any(|old| {
            old.to_string_lossy()
                .eq_ignore_ascii_case(&normalized.to_string_lossy())
        }) {
            return Err(Error::InvalidRequest);
        }
        self.0.insert(normalized, staged);
        Ok(())
    }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Destination {
    Key,
    Pair,
    Business,
    State,
}

fn destination(path: &Path) -> Option<Destination> {
    let names = path
        .components()
        .map(|component| match component {
            Component::Normal(name) => name
                .to_str()
                .filter(|name| !name.contains(['\\', ':']) && !name.ends_with([' ', '.'])),
            _ => None,
        })
        .collect::<Option<Vec<_>>>()?;
    match names.as_slice() {
        ["keys", name] if !name.starts_with('.') => Some(Destination::Key),
        [HOSTS | SECRETS] => Some(Destination::Pair),
        ["webdav-v2", "removed-connections.json"] => Some(Destination::Business),
        [".host-context-namespace" | "snippets.json"]
        | ["host_context", "bindings.json" | "profiles.json" | "memory-v1.json"] => {
            Some(Destination::Business)
        }
        [name] if SYNCABLE_FILES.contains(name) => Some(Destination::Business),
        ["webdav-v2", "state", file]
            if file.strip_suffix(".bin").is_some_and(super::state::is_key) =>
        {
            Some(Destination::State)
        }
        _ => None,
    }
}

#[derive(Clone, Copy, Deserialize, Serialize)]
struct Applied {
    pack: Uuid,
    operation: Option<OperationId>,
}

#[derive(Clone, Copy, Deserialize, Serialize)]
struct Pending {
    pack: Uuid,
    operation: Option<OperationId>,
    undo: bool,
    rollback: bool,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Control {
    version: u32,
    epoch: Uuid,
    last: Option<Applied>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_undo: Option<OperationId>,
    pending: Option<Pending>,
}

impl Default for Control {
    fn default() -> Self {
        Self {
            version: 1,
            epoch: Uuid::nil(),
            last: None,
            last_undo: None,
            pending: None,
        }
    }
}

struct Bytes(Zeroizing<Vec<u8>>);

impl Serialize for Bytes {
    fn serialize<S: serde::Serializer>(
        &self,
        serializer: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        serializer.serialize_str(&Zeroizing::new(BASE64_STANDARD.encode(&*self.0)))
    }
}

impl<'de> Deserialize<'de> for Bytes {
    fn deserialize<D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> std::result::Result<Self, D::Error> {
        let encoded = Zeroizing::new(String::deserialize(deserializer)?);
        let bytes = BASE64_STANDARD
            .decode(encoded.as_bytes())
            .map_err(serde::de::Error::custom)?;
        Ok(Self(Zeroizing::new(bytes)))
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Image {
    path: PathBuf,
    before: Option<Bytes>,
    after: Option<Bytes>,
}

impl Image {
    fn bytes(&self, old: bool) -> Option<&[u8]> {
        let content = if old { &self.before } else { &self.after };
        content.as_ref().map(|value| value.0.as_slice())
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct PriorImage {
    path: PathBuf,
    bytes: Option<Bytes>,
    candidate_hash: Option<String>,
}

fn contract<T>(result: anyhow::Result<T>) -> Result<T> {
    result.map_err(|_| Error::LocalRecoveryRequired)
}

/// Daemon startup and explicit recovery use the same gate as normal local writes.
pub fn recover() -> Result<()> {
    let _hosts = contract(store::hosts_file_lock())?;
    Ok(())
}

pub(crate) fn with_local_snapshot<T>(read: impl FnOnce(&Path) -> Result<T>) -> Result<T> {
    let _hosts = contract(store::store_write_lock())?;
    let _leaves = contract(lock_leaves())?;
    read(&contract(store::config_dir())?)
}

/// Apply an internal write set without a service operation ID.
#[cfg(test)]
pub(crate) fn commit<T>(prepare: impl FnOnce(&Path, &mut WriteSet) -> Result<T>) -> Result<T> {
    commit_inner(None, prepare)
}

/// Apply a write set for a service operation. The service also stages its
/// durable idempotency marker through `state::stage`, in the same write set.
pub(crate) fn commit_with_id<T>(
    id: OperationId,
    prepare: impl FnOnce(&Path, &mut WriteSet) -> Result<T>,
) -> Result<T> {
    commit_inner(Some(id), prepare)
}

fn commit_inner<T>(
    operation: Option<OperationId>,
    prepare: impl FnOnce(&Path, &mut WriteSet) -> Result<T>,
) -> Result<T> {
    let _hosts = contract(store::store_write_lock())?;
    commit_locked(operation, prepare)
}

/// Local mutations already own the host writer lock. Take the remaining
/// leaves in the same order as sync and use the same recovery barrier.
pub(crate) fn commit_under_hosts_lock<T>(
    prepare: impl FnOnce(&Path, &mut WriteSet) -> Result<T>,
) -> Result<T> {
    commit_locked(None, prepare)
}

fn commit_locked<T>(
    operation: Option<OperationId>,
    prepare: impl FnOnce(&Path, &mut WriteSet) -> Result<T>,
) -> Result<T> {
    let _leaves = contract(lock_leaves())?;
    let root = contract(store::config_dir())?;
    let mut writes = WriteSet::default();
    let output = prepare(&root, &mut writes)?;
    if !writes.0.is_empty() {
        let mut control = contract(read_control(&root))?;
        let images = contract(prepare_images(&root, writes))?;
        if images
            .iter()
            .any(|image| image.bytes(true) != image.bytes(false))
        {
            contract(begin(&root, &mut control, &images, operation, false))?;
        }
    }
    Ok(output)
}

/// Revert only the latest named local application, with a fresh visibility
/// epoch. Every tracked file, including the local paired credential store,
/// must still match the postimage. The cloud operation is out of scope.
pub fn undo(id: OperationId) -> Result<()> {
    undo_checked(id, false)
}

pub(super) fn undo_checked(id: OperationId, allow_replay: bool) -> Result<()> {
    with_local_snapshot(|root| {
        let mut control = contract(read_control(root))?;
        if allow_replay && control.last_undo == Some(id) {
            return Ok(());
        }
        let last = control
            .last
            .filter(|last| last.operation == Some(id))
            .ok_or(Error::PlanStale)?;
        let mut images = read_prior(root, last.pack, true).map_err(|error| {
            if error.downcast_ref::<StalePostimage>().is_some() {
                Error::PlanStale
            } else {
                Error::LocalRecoveryRequired
            }
        })?;
        for image in &mut images {
            std::mem::swap(&mut image.before, &mut image.after);
        }
        contract(validate_pair(&images, false))?;
        contract(begin(root, &mut control, &images, Some(id), true))
    })
}

fn lock_leaves() -> anyhow::Result<Vec<store::FileLockGuard>> {
    LEAF_LOCKS
        .iter()
        .map(|name| store::lock_config_file_raw(name, false))
        .collect()
}

pub(crate) fn is_leaf_lock(name: &str) -> bool {
    LEAF_LOCKS.contains(&name)
}

/// Called by store entry points under the raw exclusive hosts lock.
pub(crate) fn recover_under_hosts_lock(root: &Path) -> anyhow::Result<()> {
    let mut control = read_control(root)?;
    if control.pending.is_some() {
        ensure!(
            !root.join(store_commit::COMMIT_FILE).try_exists()?,
            "overlapping legacy and WebDAV V2 local commits"
        );
        let _leaves = lock_leaves()?;
        finish_pending(root, &mut control, true)?;
    }
    Ok(())
}

/// A stable, lock-free generation check. Pending transactions are recovered
/// before the caller can read; a concurrent publication changes the epoch.
pub(crate) fn visible_epoch(root: &Path) -> anyhow::Result<Uuid> {
    let control = read_control(root)?;
    if control.pending.is_none() {
        return Ok(control.epoch);
    }
    let _hosts = store::hosts_file_lock()?;
    Ok(read_control(root)?.epoch)
}

pub(crate) fn pending(root: &Path) -> anyhow::Result<bool> {
    Ok(read_control(root)?.pending.is_some())
}

fn read_control(root: &Path) -> anyhow::Result<Control> {
    let path = Path::new(DIRECTORY).join(CONTROL);
    let Some(raw) = read_file(root, &path)? else {
        return Ok(Control::default());
    };
    let control: Control =
        serde_json::from_slice(&raw).context("invalid V2 local transaction record")?;
    ensure!(
        control.version == 1
            && !control.epoch.is_nil()
            && control.last.is_none_or(|last| !last.pack.is_nil())
            && control.pending.is_none_or(|pending| !pending.pack.is_nil()),
        "invalid V2 local transaction record"
    );
    Ok(control)
}

fn save_control(root: &Path, control: &Control) -> anyhow::Result<()> {
    put_file(
        root,
        &Path::new(DIRECTORY).join(CONTROL),
        &serde_json::to_vec(control)?,
        ".control-staging",
    )
}

fn prepare_images(root: &Path, mut writes: WriteSet) -> anyhow::Result<Vec<Image>> {
    // Always record and validate the pair first, so undo cannot roll
    // credentials or host references back across an unrelated edit.
    let mut images = Vec::with_capacity(writes.0.len() + 2);
    for name in [HOSTS, SECRETS] {
        let path = PathBuf::from(name);
        let before = read_file(root, &path)?.map(Bytes);
        let after = match writes.0.remove(&path) {
            Some(Staged::Replace(content)) => Some(Bytes(content)),
            None => before.as_ref().map(|bytes| Bytes(bytes.0.clone())),
            Some(_) => bail!("invalid staging operation for the host pair"),
        };
        images.push(Image {
            path,
            before,
            after,
        });
    }
    validate_pair(&images, true)?;
    validate_pair(&images, false)?;

    for (path, staged) in writes.0 {
        let before = read_file(root, &path)?.map(Bytes);
        let after = match staged {
            Staged::Replace(content) => Some(Bytes(content)),
            Staged::State(content) => {
                let key = local_key(root, true)?;
                if let Some(sealed) = &before {
                    if open(&key, &state_aad(&path), &sealed.0)?.as_slice() == content.as_slice() {
                        continue;
                    }
                }
                Some(Bytes(Zeroizing::new(seal(
                    &key,
                    &state_aad(&path),
                    &content,
                )?)))
            }
            Staged::Remove => None,
        };
        images.push(Image {
            path,
            before,
            after,
        });
    }
    // Keys precede the pair, which precedes context and side tables.
    images.sort_by(|left, right| {
        let order = |image: &Image| (destination(&image.path), image.path != Path::new(SECRETS));
        order(left)
            .cmp(&order(right))
            .then_with(|| left.path.cmp(&right.path))
    });
    Ok(images)
}

fn validate_pair(images: &[Image], old: bool) -> anyhow::Result<()> {
    let bytes = |name| {
        images
            .iter()
            .find(|image| image.path == Path::new(name))
            .and_then(|image| image.bytes(old))
    };
    config_pair::validate_staged_pair(bytes(HOSTS), bytes(SECRETS))
}

#[cfg(feature = "daemon")]
fn projects_data(operation: Option<OperationId>, images: &[Image]) -> bool {
    operation.is_some()
        && images.iter().any(|image| {
            destination(&image.path) != Some(Destination::State)
                && image.bytes(true) != image.bytes(false)
        })
}

fn begin(
    root: &Path,
    control: &mut Control,
    images: &[Image],
    operation: Option<OperationId>,
    undo: bool,
) -> anyhow::Result<()> {
    #[cfg(feature = "daemon")]
    if projects_data(operation, images) {
        super::changes::observe_locked(root, true);
    }
    let pack = Uuid::new_v4();
    let key = local_key(root, true)?;
    let prior: Vec<_> = images
        .iter()
        .map(|image| PriorImage {
            path: image.path.clone(),
            bytes: image.before.as_ref().map(|bytes| Bytes(bytes.0.clone())),
            candidate_hash: image.bytes(false).map(store_commit::sha256_bytes),
        })
        .collect();
    write_pack(root, &key, pack, "before", &prior)?;
    write_pack(root, &key, pack, "after", images)?;

    control.epoch = Uuid::new_v4();
    control.pending = Some(Pending {
        pack,
        operation,
        undo,
        rollback: false,
    });
    save_control(root, control)?;
    #[cfg(test)]
    tests::checkpoint("journal")?;
    finish_pending(root, control, false)
}

fn finish_pending(root: &Path, control: &mut Control, reopening: bool) -> anyhow::Result<()> {
    let mut pending = control.pending.context("missing V2 pending transaction")?;
    if pending.rollback {
        let images = read_prior(root, pending.pack, false)?;
        validate_pair(&images, true)?;
        apply_images(root, pending, &images)?;
        return complete(root, control, pending);
    }
    let forward = (|| -> anyhow::Result<()> {
        let images: Vec<Image> = read_pack(root, pending.pack, "after")?;
        validate_image_paths(images.iter().map(|image| image.path.as_path()))?;
        validate_pair(&images, false)?;
        apply_images(root, pending, &images)
    })();
    if let Err(error) = forward {
        // Check that the prior image can be restored before making rollback
        // durable. Divergent data from a writer outside the lock protocol
        // must be preserved for inspection.
        let images = read_prior(root, pending.pack, false)?;
        validate_pair(&images, true)?;
        pending.rollback = true;
        control.pending = Some(pending);
        save_control(root, control)?;
        #[cfg(test)]
        tests::checkpoint("rollback-journal")?;
        apply_images(root, pending, &images)?;
        complete(root, control, pending)?;
        return if reopening { Ok(()) } else { Err(error) };
    }
    complete(root, control, pending)
}

fn complete(root: &Path, control: &mut Control, pending: Pending) -> anyhow::Result<()> {
    if !pending.rollback {
        control.last_undo = if pending.undo {
            pending.operation
        } else {
            None
        };
        control.last = (!pending.undo).then_some(Applied {
            pack: pending.pack,
            operation: pending.operation,
        });
    }
    control.pending = None;
    control.epoch = Uuid::new_v4();
    save_control(root, control)?;
    #[cfg(test)]
    tests::checkpoint("visible")?;
    crate::embedded_ssh::passphrase_cache_clear();
    cleanup_packs(root, control.last.map(|last| last.pack));
    Ok(())
}

fn apply_images(root: &Path, pending: Pending, images: &[Image]) -> anyhow::Result<()> {
    for image in images {
        let current = read_file(root, &image.path)?;
        ensure!(
            current.as_ref().map(|value| value.as_slice()) == image.bytes(true)
                || current.as_ref().map(|value| value.as_slice()) == image.bytes(false),
            "local file changed outside the V2 transaction"
        );
    }
    for (index, image) in images.iter().enumerate() {
        let before = read_file(root, &image.path)?;
        let after = image.bytes(pending.rollback);
        let temporary = format!(".wdv2-{}-{index}.tmp", pending.pack);
        let parent = checked_parent(root, &image.path, false)?;
        if let Some(parent) = parent {
            remove_file(&parent.join(&temporary))?;
        }
        if before.as_ref().map(|value| value.as_slice()) != after {
            match after {
                Some(data) => put_file(root, &image.path, data, &temporary)?,
                None => {
                    let parent = checked_parent(root, &image.path, false)?
                        .context("missing V2 destination directory")?;
                    remove_file(
                        &parent.join(
                            image
                                .path
                                .file_name()
                                .context("missing V2 destination name")?,
                        ),
                    )?;
                    sync_dir(&parent)?;
                }
            }
            #[cfg(test)]
            tests::checkpoint(&format!("published-{index}"))?;
        }
    }
    for image in images {
        ensure!(
            read_file(root, &image.path)?
                .as_ref()
                .map(|value| value.as_slice())
                == image.bytes(pending.rollback),
            "local file does not match the V2 destination image"
        );
    }
    #[cfg(feature = "daemon")]
    if projects_data(pending.operation, images) {
        super::changes::observe_locked(root, false);
    }
    Ok(())
}

fn pack_path(pack: Uuid, side: &str) -> PathBuf {
    Path::new(DIRECTORY).join(format!("{pack}.{side}.pack"))
}

fn pack_aad(pack: Uuid, side: &str) -> Vec<u8> {
    format!("Agent2SSH WebDAV V2 local images: {pack}/{side}").into_bytes()
}

fn write_pack(
    root: &Path,
    key: &[u8; 32],
    pack: Uuid,
    side: &str,
    value: &(impl Serialize + ?Sized),
) -> anyhow::Result<()> {
    let data = Zeroizing::new(serde_json::to_vec(value)?);
    let ciphertext = seal(key, &pack_aad(pack, side), &data)?;
    put_file(root, &pack_path(pack, side), &ciphertext, ".pack-staging")
}

fn read_pack<T: serde::de::DeserializeOwned>(
    root: &Path,
    pack: Uuid,
    side: &str,
) -> anyhow::Result<T> {
    let key = local_key(root, false)?;
    let raw = read_file(root, &pack_path(pack, side))?.context("missing V2 transaction images")?;
    let data = open(&key, &pack_aad(pack, side), &raw)?;
    Ok(serde_json::from_slice(&data)?)
}

#[derive(Debug, thiserror::Error)]
#[error("local file changed outside the V2 transaction")]
struct StalePostimage;

fn read_prior(root: &Path, pack: Uuid, require_postimage: bool) -> anyhow::Result<Vec<Image>> {
    let prior: Vec<PriorImage> = read_pack(root, pack, "before")?;
    validate_image_paths(prior.iter().map(|image| image.path.as_path()))?;
    prior
        .into_iter()
        .map(|image| {
            let current = read_file(root, &image.path)?;
            let old = image.bytes.as_ref().map(|value| value.0.as_slice());
            let bytes = current.as_ref().map(|value| value.as_slice());
            if (require_postimage || old != bytes)
                && bytes.map(store_commit::sha256_bytes) != image.candidate_hash
            {
                return Err(StalePostimage.into());
            }
            Ok(Image {
                path: image.path,
                before: image.bytes,
                after: current.map(Bytes),
            })
        })
        .collect()
}

fn validate_image_paths<'a>(mut images: impl Iterator<Item = &'a Path>) -> anyhow::Result<()> {
    let mut paths = std::collections::HashSet::new();
    ensure!(
        images.all(|path| {
            destination(path).is_some() && paths.insert(path.to_string_lossy().to_ascii_lowercase())
        }) && paths.contains(HOSTS)
            && paths.contains(SECRETS),
        "invalid V2 transaction images"
    );
    Ok(())
}

fn cleanup_packs(root: &Path, retain: Option<Uuid>) {
    if let Ok(entries) = fs::read_dir(root.join(DIRECTORY)) {
        for entry in entries.flatten() {
            let path = entry.path();
            let pack = path
                .file_name()
                .and_then(|name| name.to_str())
                .and_then(|name| name.split_once('.'))
                .filter(|(_, suffix)| matches!(*suffix, "before.pack" | "after.pack"))
                .and_then(|(id, _)| Uuid::parse_str(id).ok());
            if pack.is_some() && pack != retain {
                let _ = fs::remove_file(path);
            }
        }
    }
}

pub(super) fn read_state(root: &Path, relative: &Path) -> Result<Option<Zeroizing<Vec<u8>>>> {
    let Some(raw) = contract(read_file(root, relative))? else {
        return Ok(None);
    };
    let key = contract(local_key(root, false))?;
    contract(open(&key, &state_aad(relative), &raw)).map(Some)
}

fn state_aad(relative: &Path) -> Vec<u8> {
    // The state key is the filename, which is stable across path separators.
    let mut aad = b"Agent2SSH WebDAV V2 local state: ".to_vec();
    aad.extend_from_slice(
        relative
            .file_name()
            .expect("validated state name")
            .as_encoded_bytes(),
    );
    aad
}

fn local_key(root: &Path, create: bool) -> anyhow::Result<Zeroizing<[u8; 32]>> {
    let relative = Path::new(DIRECTORY).join(KEY);
    if let Some(bytes) = read_file(root, &relative)? {
        let value = bytes
            .as_slice()
            .try_into()
            .map_err(|_| anyhow!("invalid V2 local encryption key"))?;
        return Ok(Zeroizing::new(value));
    }
    ensure!(
        create
            && !root.join(DIRECTORY).join(CONTROL).try_exists()?
            && !root.join(super::state::DIRECTORY).try_exists()?,
        "missing V2 local encryption key"
    );
    let mut key = Zeroizing::new([0; 32]);
    getrandom::fill(key.as_mut()).map_err(|_| anyhow!("cannot generate V2 local key"))?;
    put_file(root, &relative, key.as_ref(), ".key-staging")?;
    Ok(key)
}

fn seal(key: &[u8; 32], aad: &[u8], data: &[u8]) -> anyhow::Result<Vec<u8>> {
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| anyhow!("invalid V2 local key"))?;
    let mut nonce = [0; 12];
    getrandom::fill(&mut nonce).map_err(|_| anyhow!("cannot generate V2 local nonce"))?;
    let mut result = nonce.to_vec();
    result.extend(
        cipher
            .encrypt(&Nonce::from(nonce), Payload { msg: data, aad })
            .map_err(|_| anyhow!("cannot seal V2 local state"))?,
    );
    Ok(result)
}

fn open(key: &[u8; 32], aad: &[u8], data: &[u8]) -> anyhow::Result<Zeroizing<Vec<u8>>> {
    ensure!(data.len() >= 12 + 16, "invalid V2 local ciphertext");
    let (nonce, msg) = data.split_at(12);
    let nonce = Nonce::from(<[u8; 12]>::try_from(nonce)?);
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| anyhow!("invalid V2 local key"))?;
    cipher
        .decrypt(&nonce, Payload { msg, aad })
        .map(Zeroizing::new)
        .map_err(|_| anyhow!("cannot open V2 local state"))
}

fn read_file(root: &Path, relative: &Path) -> anyhow::Result<Option<Zeroizing<Vec<u8>>>> {
    let Some(parent) = checked_parent(root, relative, false)? else {
        return Ok(None);
    };
    let path = parent.join(
        relative
            .file_name()
            .context("missing V2 destination name")?,
    );
    match fs::symlink_metadata(&path) {
        Ok(metadata) if metadata.is_file() => Ok(Some(Zeroizing::new(fs::read(path)?))),
        Ok(_) => bail!("V2 destination is not a regular file"),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn checked_parent(root: &Path, relative: &Path, create: bool) -> anyhow::Result<Option<PathBuf>> {
    let mut current = root.to_owned();
    for component in relative
        .parent()
        .context("missing V2 destination parent")?
        .components()
    {
        let Component::Normal(name) = component else {
            bail!("invalid V2 destination parent");
        };
        let parent = current.clone();
        current.push(name);
        match fs::symlink_metadata(&current) {
            Ok(metadata) => ensure!(
                metadata.is_dir(),
                "V2 destination parent is not a directory"
            ),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                if !create {
                    return Ok(None);
                }
                let mut builder = fs::DirBuilder::new();
                #[cfg(unix)]
                {
                    use std::os::unix::fs::DirBuilderExt;
                    builder.mode(0o700);
                }
                builder.create(&current)?;
                sync_dir(&parent)?;
            }
            Err(error) => return Err(error.into()),
        }
    }
    Ok(Some(current))
}

fn put_file(root: &Path, relative: &Path, bytes: &[u8], staging: &str) -> anyhow::Result<()> {
    let parent = checked_parent(root, relative, true)?.context("missing V2 destination parent")?;
    let target = parent.join(
        relative
            .file_name()
            .context("missing V2 destination name")?,
    );
    let temporary = parent.join(staging);
    remove_file(&temporary)?;
    let mut options = OpenOptions::new();
    options.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let result = (|| {
        let mut file = options.open(&temporary)?;
        store::restrict_file_to_owner(&temporary)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        #[cfg(test)]
        if let Some(name) = relative.file_name().and_then(|name| name.to_str()) {
            tests::checkpoint(&format!("staged-{name}"))?;
        }
        store::replace_file_atomic(&temporary, &target)?;
        sync_dir(&parent)
    })();
    if result.is_err() {
        let _ = remove_file(&temporary);
    }
    result
}

fn remove_file(path: &Path) -> anyhow::Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error.into()),
    }
}

#[cfg(unix)]
fn sync_dir(path: &Path) -> anyhow::Result<()> {
    fs::File::open(path)?.sync_all()?;
    Ok(())
}

#[cfg(not(unix))]
fn sync_dir(_path: &Path) -> anyhow::Result<()> {
    // The same file replacement and fsync semantics used by the credential
    // store apply. Windows does not support opening directories as files here.
    Ok(())
}

#[cfg(test)]
#[path = "transaction/tests.rs"]
mod tests;
