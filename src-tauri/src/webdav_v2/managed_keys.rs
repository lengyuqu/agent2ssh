//! Trusted storage adapter for managed SSH keys. Client previews carry only
//! object IDs and reasons. Private bytes cross the envelope boundary in
//! SecretMaterial and reach disk only through a prepared local write.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};

use chrono::{DateTime, Utc};
use russh::keys::{decode_secret_key, Error as KeyError, HashAlg, PrivateKey, PublicKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use uuid::Uuid;
use zeroize::Zeroizing;

#[cfg(test)]
use crate::keys::publish_v2_key_pair_locked;
use crate::keys::{is_portable_managed_key_name, key_path_is_link, open_regular_key};
use crate::types::HostProfile;

use super::contract::{
    ContractError as Error, CredentialPurpose, DatasetId, LocalMaterial, MaterialState, ObjectId,
    ObjectKind, ObjectPayload, ObjectRef, Revision, RevisionId, RevisionState, Scope, SecretHandle,
    SecretMaterial, MAX_PACKAGE_BYTES,
};

type Result<T> = std::result::Result<T, Error>;

/// Persist alongside the local identity catalog, within one dataset and
/// configuration space. Managed filenames never enter a package.
#[derive(Clone, Default, Serialize, Deserialize)]
pub(crate) struct KeyMappings(BTreeMap<String, MappedKey>);

#[derive(Clone, Serialize, Deserialize)]
struct MappedKey {
    object: ObjectRef,
    public_key: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum KeyIssueKind {
    NeedsManagement,
    NeedsAssociation,
    NeedsPassphrase,
    Unreadable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub(crate) struct KeyIssue {
    pub connection: ObjectRef,
    pub reason: KeyIssueKind,
}

pub(crate) struct KeyProjection {
    pub objects: Vec<Revision>,
    pub materials: BTreeMap<ObjectRef, LocalMaterial>,
    pub key_links: BTreeMap<ObjectRef, ObjectRef>,
    pub issues: Vec<KeyIssue>,
    pub mappings: KeyMappings,
}

pub(super) struct KeyDirectory {
    configured: PathBuf,
    canonical: PathBuf,
}

impl KeyDirectory {
    pub(super) fn open(root: &Path) -> Result<Self> {
        if !root.is_absolute() {
            return Err(Error::InvalidRequest);
        }
        let canonical = root
            .canonicalize()
            .map_err(|_| Error::LocalRecoveryRequired)?
            .join("keys");
        Ok(Self {
            configured: root.join("keys"),
            canonical,
        })
    }

    pub(super) fn exists(&self) -> Result<bool> {
        match self.canonical.symlink_metadata() {
            Ok(metadata) if !key_path_is_link(&metadata) && metadata.is_dir() => Ok(true),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
            _ => Err(Error::LocalRecoveryRequired),
        }
    }

    // The configured root and its canonical spelling are both local inputs.
    // Never resolve a path supplied by a host (or by the peer) on disk.
    pub(super) fn local_name<'a>(&self, path: &'a Path) -> Option<&'a str> {
        let (parent, name) = (path.parent()?, path.file_name()?.to_str()?);
        if !same_parent(parent, &self.configured) && !same_parent(parent, &self.canonical) {
            return None;
        }
        candidate_name(name).then_some(name)
    }

    fn inventory(&self) -> Result<BTreeSet<String>> {
        if !self.exists()? {
            return Ok(BTreeSet::new());
        }
        fs::read_dir(&self.canonical)
            .map_err(|_| Error::LocalRecoveryRequired)?
            .map(|entry| {
                entry
                    .map(|entry| entry.file_name().to_string_lossy().into_owned())
                    .map_err(|_| Error::LocalRecoveryRequired)
            })
            .collect()
    }
}

fn same_parent(left: &Path, right: &Path) -> bool {
    #[cfg(windows)]
    {
        left == right || left.as_os_str().eq_ignore_ascii_case(right.as_os_str())
    }
    #[cfg(not(windows))]
    {
        left == right
    }
}

fn candidate_name(name: &str) -> bool {
    !name.is_empty()
        && !name.starts_with('.')
        && !name.contains([':', '\\', '/', '\0'])
        && !name.to_ascii_lowercase().ends_with(".pub")
        && !name.ends_with([' ', '.'])
}

fn collision_name(name: &str) -> String {
    name.trim_end_matches([' ', '.']).to_ascii_lowercase()
}

fn public_name(name: &str) -> String {
    format!("{name}.pub")
}

fn identity_id<T: Serialize>(domain: &str, dataset: DatasetId, value: T) -> Uuid {
    let mut digest = Sha256::new();
    digest.update(domain.as_bytes());
    digest.update(dataset.as_uuid().as_bytes());
    digest.update(serde_json::to_vec(&value).expect("key identity uses serializable values"));
    let bytes: [u8; 32] = digest.finalize().into();
    uuid::Builder::from_custom_bytes(bytes[..16].try_into().expect("16-byte UUID")).into_uuid()
}

fn key_object<T: Serialize>(domain: &str, dataset: DatasetId, value: T) -> ObjectRef {
    ObjectRef {
        kind: ObjectKind::ManagedKey,
        id: ObjectId::try_from(identity_id(domain, dataset, value)).expect("non-nil UUID"),
    }
}

#[derive(PartialEq, Eq)]
struct FileStamp {
    private: [u8; 32],
    public: Option<[u8; 32]>,
    owner_only: bool,
}

struct Pair {
    private: Zeroizing<String>,
    public: Option<Zeroizing<String>>,
    stamp: FileStamp,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum KeyReadError {
    Missing,
    External,
    LocalOnly,
    Unreadable,
    NeedsPassphrase,
}

fn file_text(
    path: &Path,
    limit: usize,
) -> std::result::Result<(Zeroizing<String>, fs::Metadata), KeyReadError> {
    let file = open_regular_key(path).map_err(|error| match error.kind() {
        io::ErrorKind::NotFound => KeyReadError::Missing,
        io::ErrorKind::InvalidInput => KeyReadError::External,
        _ => KeyReadError::Unreadable,
    })?;
    let metadata = file.metadata().map_err(|_| KeyReadError::Unreadable)?;
    let mut text = Zeroizing::new(String::new());
    file.take((limit + 1) as u64)
        .read_to_string(&mut text)
        .map_err(|_| KeyReadError::Unreadable)?;
    if text.len() > limit {
        return Err(KeyReadError::Unreadable);
    }
    Ok((text, metadata))
}

fn read_pair(directory: &KeyDirectory, name: &str) -> std::result::Result<Pair, KeyReadError> {
    if !candidate_name(name) {
        return Err(KeyReadError::LocalOnly);
    }
    directory.exists().map_err(|_| KeyReadError::Unreadable)?;
    let (private, metadata) = file_text(&directory.canonical.join(name), MAX_PACKAGE_BYTES)?;
    let public = match file_text(&directory.canonical.join(public_name(name)), 16 * 1024) {
        Ok((value, _)) => Some(value),
        Err(KeyReadError::Missing) => None,
        Err(_) => return Err(KeyReadError::Unreadable),
    };
    let stamp = FileStamp {
        private: Sha256::digest(private.as_bytes()).into(),
        public: public
            .as_ref()
            .map(|public| Sha256::digest(public.as_bytes()).into()),
        owner_only: owner_only(&metadata),
    };
    Ok(Pair {
        private,
        public,
        stamp,
    })
}

#[cfg(unix)]
fn owner_only(metadata: &fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    metadata.permissions().mode() & 0o077 == 0
}

#[cfg(not(unix))]
fn owner_only(_: &fs::Metadata) -> bool {
    // Existing managed files keep their ACL. New Windows files use the
    // normal key writer, which restricts the ACL before writing bytes.
    true
}

#[derive(Clone, PartialEq, Eq)]
struct VerifiedKey {
    public_key: String,
    protected: bool,
}

fn public_identity(key: &PublicKey) -> Result<String> {
    PublicKey::new(key.key_data().clone(), "")
        .to_openssh()
        .map_err(|_| Error::InvalidPackage)
}

/// Use the same parser as SSH authentication. Verify that the private part
/// can sign for the advertised public identity, including untrusted key
/// formats that carry an embedded copy of the public key.
fn verify_private(
    text: &str,
    passphrase: Option<&str>,
) -> std::result::Result<VerifiedKey, KeyReadError> {
    let text = text.trim();
    if !text.starts_with("PuTTY-User-Key-File-") && !is_one_pem_key(text) {
        return Err(KeyReadError::Unreadable);
    }
    let mut protected = false;
    let private = match decode_secret_key(text, None) {
        Ok(key) => key,
        Err(error) => {
            let encrypted = matches!(error, KeyError::KeyIsEncrypted)
                || text.starts_with("-----BEGIN ENCRYPTED PRIVATE KEY-----")
                || (text.starts_with("PuTTY-User-Key-File-")
                    && text
                        .lines()
                        .nth(1)
                        .is_some_and(|line| line.starts_with("Encryption: aes")));
            if !encrypted {
                return Err(KeyReadError::Unreadable);
            }
            protected = true;
            let passphrase = passphrase.ok_or(KeyReadError::NeedsPassphrase)?;
            decode_secret_key(text, Some(passphrase)).map_err(|_| KeyReadError::NeedsPassphrase)?
        }
    };
    if !is_software_key(&private) {
        return Err(KeyReadError::LocalOnly);
    }

    const NAMESPACE: &str = "agent2ssh-managed-key-verification";
    let challenge = b"Verify this managed SSH key pair";
    let signature = private
        .sign(NAMESPACE, HashAlg::Sha256, challenge)
        .map_err(|_| KeyReadError::Unreadable)?;
    private
        .public_key()
        .verify(NAMESPACE, challenge, &signature)
        .map_err(|_| KeyReadError::Unreadable)?;
    let public_key = public_identity(private.public_key()).map_err(|_| KeyReadError::Unreadable)?;
    Ok(VerifiedKey {
        public_key,
        protected,
    })
}

fn is_one_pem_key(text: &str) -> bool {
    let mut lines = text.lines();
    let Some(label) = lines
        .next()
        .and_then(|line| line.strip_prefix("-----BEGIN ")?.strip_suffix("-----"))
    else {
        return false;
    };
    lines.next_back() == Some(format!("-----END {label}-----").as_str())
        && lines.all(|line| !line.starts_with("-----"))
}

fn is_software_key(key: &PrivateKey) -> bool {
    use russh::keys::ssh_key::private::KeypairData;
    matches!(
        key.key_data(),
        KeypairData::Ed25519(_) | KeypairData::Rsa(_) | KeypairData::Ecdsa(_)
    )
}

fn verify_pair(
    pair: &Pair,
    passphrase: Option<&str>,
) -> std::result::Result<VerifiedKey, KeyReadError> {
    let verified = verify_private(&pair.private, passphrase)?;
    if let Some(text) = &pair.public {
        if companion_identity(text).as_deref() != Some(verified.public_key.as_str()) {
            return Err(KeyReadError::Unreadable);
        }
    }
    Ok(verified)
}

fn companion_identity(text: &str) -> Option<String> {
    let text = text.trim();
    let key = PublicKey::from_openssh(text).ok()?;
    if text.lines().count() != 1 {
        return None;
    }
    public_identity(&key).ok()
}

enum KeyStatus {
    Verified(VerifiedKey, SecretHandle),
    Unavailable(KeyReadError),
}

struct ObservedKey {
    object: ObjectRef,
    name: String,
    path: PathBuf,
    stamp: Option<FileStamp>,
    status: KeyStatus,
    trusted_borrowers: Option<Vec<String>>,
    mapped_public: Option<String>,
}

/// A complete list of aliases is taken from the exact hosts snapshot used by
/// catalog. Only verified connection owners may authorize material transfer.
pub(crate) struct KeySnapshot {
    directory: KeyDirectory,
    dataset: DatasetId,
    keys: BTreeMap<String, ObservedKey>,
    connections: BTreeMap<ObjectRef, Option<String>>,
    credential_scope: bool,
    mappings: KeyMappings,
}

impl KeySnapshot {
    /// The service holds shared .hosts.lock then .keys.lock and supplies the
    /// exact unexpanded hosts from the catalog's preimage and trusted owners.
    pub(crate) fn capture_under_locks(
        root: &Path,
        dataset: DatasetId,
        scope: &Scope,
        hosts: &[HostProfile],
        owners: &BTreeMap<ObjectRef, String>,
        mappings: &KeyMappings,
    ) -> Result<Self> {
        scope.validate()?;
        if owners
            .keys()
            .any(|object| object.kind != ObjectKind::Connection)
        {
            return Err(Error::InvalidRequest);
        }
        let by_alias: BTreeMap<_, _> = hosts.iter().map(|host| (&host.name, host)).collect();
        let trusted: BTreeSet<_> = owners.values().collect();
        if by_alias.len() != hosts.len()
            || trusted.len() != owners.len()
            || !trusted.iter().all(|alias| by_alias.contains_key(*alias))
        {
            return Err(Error::InvalidRequest);
        }
        let directory = KeyDirectory::open(root)?;
        let mut snapshot = Self {
            directory,
            dataset,
            keys: BTreeMap::new(),
            connections: BTreeMap::new(),
            credential_scope: scope.0.contains(&ObjectKind::Credential),
            mappings: mappings.clone(),
        };
        if !scope.0.contains(&ObjectKind::ManagedKey) {
            return Ok(snapshot);
        }
        snapshot.directory.exists()?;
        #[cfg(windows)]
        let inventory = snapshot.directory.inventory()?;
        let host_name = |host: &HostProfile| {
            let path = host
                .key_path
                .as_deref()
                .filter(|path| !path.trim().is_empty())?;
            let name = snapshot.directory.local_name(Path::new(path))?;
            #[cfg(windows)]
            if let Some(actual) = inventory
                .iter()
                .find(|item| item.eq_ignore_ascii_case(name))
            {
                return Some(actual.clone());
            }
            Some(name.to_owned())
        };
        let mut borrowers = BTreeMap::<String, Vec<&HostProfile>>::new();
        for host in hosts {
            if let Some(name) = host_name(host) {
                borrowers.entry(name).or_default().push(host);
            }
        }

        for (object, alias) in owners {
            let host = by_alias[alias];
            let Some(path) = host
                .key_path
                .as_deref()
                .filter(|path| !path.trim().is_empty())
            else {
                continue;
            };
            let name = host_name(host);
            if let Some(name) = &name {
                snapshot.keys.entry(name.clone()).or_insert_with(|| {
                    let users = &borrowers[name];
                    let mut trusted_borrowers = users
                        .iter()
                        .map(|host| host.name.clone())
                        .collect::<Vec<_>>();
                    trusted_borrowers.sort();
                    let trusted_borrowers = users
                        .iter()
                        .all(|host| {
                            trusted.contains(&host.name) && host.key_path.as_deref() == Some(path)
                        })
                        .then_some(trusted_borrowers);
                    observe(
                        &snapshot.directory,
                        dataset,
                        *object,
                        name,
                        PathBuf::from(path),
                        trusted_borrowers,
                        mappings,
                    )
                });
            }
            snapshot.connections.insert(*object, name);
        }
        Ok(snapshot)
    }

    /// Supply this verified location and complete alias set to WDV-07. For a
    /// password-protected file, its public identity is still pending here.
    pub(crate) fn passphrase_borrowers(&self, object: ObjectRef) -> Result<(&Path, &[String])> {
        let key = self.by_object(object)?;
        if !self.credential_scope
            || !matches!(
                key.status,
                KeyStatus::Unavailable(KeyReadError::NeedsPassphrase)
            )
        {
            return Err(Error::NeedsCredentials);
        }
        let borrowers = key
            .trusted_borrowers
            .as_deref()
            .ok_or(Error::NeedsCredentials)?;
        Ok((&key.path, borrowers))
    }

    /// Validate the matching WDV-07 material, then verify the pair locally.
    /// Caller holds .keys.lock and supplies the verified credential revision
    /// and material for the exact borrower binding returned above.
    pub(crate) fn verify_passphrase_under_lock(
        &mut self,
        object: ObjectRef,
        revision: &Revision,
        material: &SecretMaterial,
    ) -> Result<()> {
        self.passphrase_borrowers(object)?;
        let password = checked_passphrase(object, revision, material)?;
        let name = self.by_object(object)?.name.clone();
        let key = self.keys.get_mut(&name).ok_or(Error::InvalidRequest)?;
        let pair = current_pair(&self.directory, key)?;
        let verified = match verify_pair(&pair, Some(password)) {
            Ok(verified) => verified,
            Err(error) => {
                key.status = KeyStatus::Unavailable(error);
                return Err(Error::NeedsCredentials);
            }
        };
        if !verified.protected
            || key
                .mapped_public
                .as_ref()
                .is_some_and(|public| public != &verified.public_key)
        {
            key.status = KeyStatus::Unavailable(KeyReadError::LocalOnly);
            return Err(Error::NeedsCredentials);
        }
        key.status = KeyStatus::Verified(verified, SecretHandle::new());
        Ok(())
    }

    fn by_object(&self, object: ObjectRef) -> Result<&ObservedKey> {
        let mut candidates = self.keys.values().filter(|key| key.object == object);
        let key = candidates.next().ok_or(Error::NeedsCredentials)?;
        if candidates.next().is_some() {
            return Err(Error::NeedsCredentials);
        }
        Ok(key)
    }

    pub(crate) fn local_key(&self, connection: ObjectRef) -> Option<ObjectRef> {
        let name = self.connections.get(&connection)?.as_ref()?;
        self.keys.get(name).map(|key| key.object)
    }

    /// Called under .keys.lock after validating the hosts/credentials
    /// preimage. Only the exact file verified in this snapshot is exportable.
    pub(crate) fn export_under_lock(
        &self,
        object: ObjectRef,
        handle: SecretHandle,
    ) -> Result<SecretMaterial> {
        let key = self
            .keys
            .values()
            .find(|key| {
                key.object == object
                    && matches!(key.status, KeyStatus::Verified(_, expected) if expected == handle)
            })
            .ok_or(Error::InvalidRequest)?;
        let mut pair = current_pair(&self.directory, key)?;
        Ok(SecretMaterial {
            object,
            value: std::mem::take(&mut *pair.private),
        })
    }

    pub(crate) fn project(
        &self,
        previous: &[Revision],
        updated_at: DateTime<Utc>,
    ) -> Result<KeyProjection> {
        let previous: BTreeMap<_, _> = previous
            .iter()
            .map(|revision| (revision.object, revision))
            .collect();
        let mut projection = KeyProjection {
            objects: Vec::new(),
            materials: BTreeMap::new(),
            key_links: BTreeMap::new(),
            issues: Vec::new(),
            mappings: self.mappings.clone(),
        };
        let mut objects = BTreeMap::new();
        for (connection, name) in &self.connections {
            let key = name.as_ref().and_then(|name| self.keys.get(name));
            let object = key
                .map(|key| key.object)
                .unwrap_or_else(|| key_object("external-managed-key", self.dataset, connection));
            let (fields, material, state, issue) = describe(key);
            if let Some(reason) = issue {
                projection.issues.push(KeyIssue {
                    connection: *connection,
                    reason,
                });
            }
            if let Some(key) = key {
                if let KeyStatus::Verified(verified, _) = &key.status {
                    projection.mappings.0.insert(
                        key.name.clone(),
                        MappedKey {
                            object,
                            public_key: Some(verified.public_key.clone()),
                        },
                    );
                }
            }
            if let Some(existing) = projection.materials.get(&object) {
                // An unavailable copy of a previously verified key does not
                // mask an independently verified copy with the same identity.
                if matches!(existing, LocalMaterial::Available(_))
                    || !matches!(material, LocalMaterial::Available(_))
                {
                    projection.key_links.insert(*connection, object);
                    continue;
                }
            }
            let revision_state = RevisionState::Live {
                payload: ObjectPayload::ManagedKey {
                    fields,
                    material_state: state,
                },
                references: vec![],
            };
            let prior = previous.get(&object).copied();
            let row = match prior {
                Some(prior) if prior.state == revision_state => prior.clone(),
                Some(Revision {
                    state: RevisionState::Tombstone { .. },
                    ..
                }) => {
                    return Err(Error::NeedsCredentials);
                }
                prior => {
                    let parents = prior.map(|prior| vec![prior.revision]).unwrap_or_default();
                    Revision {
                        object,
                        revision: RevisionId::try_from(identity_id(
                            "managed-key-revision",
                            self.dataset,
                            (object, &revision_state, &parents),
                        ))?,
                        parent_revisions: parents,
                        updated_at,
                        state: revision_state,
                    }
                }
            };
            objects.insert(object, row);
            projection.materials.insert(object, material);
            projection.key_links.insert(*connection, object);
        }
        projection.objects = objects.into_values().collect();
        Ok(projection)
    }
}

fn observe(
    directory: &KeyDirectory,
    dataset: DatasetId,
    connection: ObjectRef,
    name: &str,
    path: PathBuf,
    trusted_borrowers: Option<Vec<String>>,
    mappings: &KeyMappings,
) -> ObservedKey {
    let mapped = mappings
        .0
        .get(name)
        .filter(|key| key.object.kind == ObjectKind::ManagedKey);
    let (stamp, status) = match read_pair(directory, name) {
        Ok(pair) => {
            let status = match verify_pair(&pair, None) {
                Ok(key) => KeyStatus::Verified(key, SecretHandle::new()),
                Err(error) => KeyStatus::Unavailable(error),
            };
            (Some(pair.stamp), status)
        }
        Err(error) => (None, KeyStatus::Unavailable(error)),
    };
    let object = match &status {
        KeyStatus::Verified(key, _) => mappings
            .0
            .values()
            .find(|mapping| {
                mapping.object.kind == ObjectKind::ManagedKey
                    && mapping.public_key.as_deref() == Some(key.public_key.as_str())
            })
            .map(|mapping| mapping.object)
            .unwrap_or_else(|| key_object("managed-public-key", dataset, &key.public_key)),
        KeyStatus::Unavailable(_) => mapped
            .map(|mapping| mapping.object)
            .unwrap_or_else(|| key_object("managed-key-location", dataset, connection)),
    };
    ObservedKey {
        object,
        name: name.into(),
        path,
        stamp,
        status,
        trusted_borrowers,
        mapped_public: mapped.and_then(|mapped| mapped.public_key.clone()),
    }
}

fn describe(
    key: Option<&ObservedKey>,
) -> (
    BTreeMap<String, serde_json::Value>,
    LocalMaterial,
    MaterialState,
    Option<KeyIssueKind>,
) {
    use KeyIssueKind as Issue;
    use KeyReadError as Read;
    match key.map(|key| &key.status) {
        Some(KeyStatus::Verified(key, handle)) => (
            BTreeMap::from([
                ("publicKey".into(), serde_json::json!(key.public_key)),
                (
                    "requiresPassphrase".into(),
                    serde_json::json!(key.protected),
                ),
            ]),
            LocalMaterial::Available(*handle),
            MaterialState::Present,
            None,
        ),
        Some(KeyStatus::Unavailable(Read::Missing)) => (
            BTreeMap::new(),
            LocalMaterial::Missing,
            MaterialState::Missing,
            Some(Issue::NeedsAssociation),
        ),
        Some(KeyStatus::Unavailable(Read::NeedsPassphrase)) => (
            BTreeMap::new(),
            LocalMaterial::Locked,
            MaterialState::Missing,
            Some(Issue::NeedsPassphrase),
        ),
        Some(KeyStatus::Unavailable(Read::Unreadable)) => (
            BTreeMap::new(),
            LocalMaterial::Unreadable,
            MaterialState::Missing,
            Some(Issue::Unreadable),
        ),
        Some(KeyStatus::Unavailable(Read::LocalOnly)) => (
            BTreeMap::new(),
            LocalMaterial::LocalOnly,
            MaterialState::LocalOnly,
            Some(Issue::NeedsAssociation),
        ),
        Some(KeyStatus::Unavailable(Read::External)) | None => (
            BTreeMap::new(),
            LocalMaterial::LocalOnly,
            MaterialState::LocalOnly,
            Some(Issue::NeedsManagement),
        ),
    }
}

fn current_pair(directory: &KeyDirectory, key: &ObservedKey) -> Result<Pair> {
    let pair = read_pair(directory, &key.name).map_err(|_| Error::PlanStale)?;
    if key.stamp.as_ref() != Some(&pair.stamp) {
        return Err(Error::PlanStale);
    }
    Ok(pair)
}

fn checked_passphrase<'a>(
    key: ObjectRef,
    revision: &Revision,
    material: &'a SecretMaterial,
) -> Result<&'a str> {
    revision.validate()?;
    match &revision.state {
        RevisionState::Live {
            payload:
                ObjectPayload::Credential {
                    purpose: CredentialPurpose::PrivateKeyPassphrase {},
                    owner,
                    material_state: MaterialState::Present,
                },
            ..
        } if *owner == key
            && revision.object.kind == ObjectKind::Credential
            && material.object == revision.object
            && !material.value.is_empty()
            && !crate::secrets::is_secret_ref(&material.value) =>
        {
            Ok(&material.value)
        }
        _ => Err(Error::InvalidPackage),
    }
}

/// Batch destination allocator. Hold .keys.lock for the inventory capture and
/// planning calls, or revalidate every prepared preimage after reacquiring it.
pub(crate) struct KeyImportPlanner<'a> {
    directory: KeyDirectory,
    names: BTreeSet<String>,
    claimed: BTreeMap<String, (&'a SecretMaterial, VerifiedKey)>,
    mappings: KeyMappings,
}

impl<'a> KeyImportPlanner<'a> {
    pub(crate) fn new_under_lock(root: &Path, mappings: &KeyMappings) -> Result<Self> {
        let directory = KeyDirectory::open(root)?;
        let names = directory.inventory()?;
        Ok(Self {
            directory,
            names,
            claimed: BTreeMap::new(),
            mappings: mappings.clone(),
        })
    }

    /// Plan a new local key pair or reuse a verified existing one. The
    /// optional preferred name comes from the local UI/settings, never the
    /// package. Only an authenticated envelope may supply the material.
    pub(crate) fn plan_import(
        &mut self,
        revision: &Revision,
        material: &'a SecretMaterial,
        passphrase: Option<(&Revision, &SecretMaterial)>,
        preferred_local_name: Option<&str>,
    ) -> Result<PreparedKey<'a>> {
        let expected = incoming_identity(revision, material)?;
        let password = passphrase
            .map(|(pass_revision, passphrase)| {
                checked_passphrase(revision.object, pass_revision, passphrase)
            })
            .transpose()?;
        if expected.protected != password.is_some() {
            return Err(Error::NeedsCredentials);
        }
        let verified = verify_private(&material.value, password).map_err(|error| match error {
            KeyReadError::NeedsPassphrase => Error::NeedsCredentials,
            _ => Error::InvalidPackage,
        })?;
        if expected != verified {
            return Err(Error::InvalidPackage);
        }

        let prepared = |name: &str, target| PreparedKey {
            directory: self.directory.canonical.clone(),
            configured: self.directory.configured.clone(),
            name: name.to_owned(),
            object: revision.object,
            public_key: verified.public_key.clone(),
            target,
        };

        for (name, (private, key)) in &self.claimed {
            if *key == verified
                && verify_private(&private.value, password).ok().as_ref() == Some(key)
            {
                return Ok(prepared(name, ImportTarget::Shared));
            }
        }
        // Respect a previously confirmed local association. A different
        // passphrase, mismatched identity, or missing file needs a new plan.
        if let Some((name, mapped)) =
            self.mappings.0.iter().find(|(name, mapped)| {
                mapped.object == revision.object && self.names.contains(*name)
            })
        {
            if mapped.public_key.as_deref() != Some(&verified.public_key) {
                return Err(Error::NeedsCredentials);
            }
            let stamp = reusable_pair(&self.directory, name, password, &verified)
                .ok_or(Error::NeedsCredentials)?;
            return Ok(prepared(name, ImportTarget::Existing(stamp)));
        }
        for name in &self.names {
            if let Some(stamp) = reusable_pair(&self.directory, name, password, &verified) {
                return Ok(prepared(name, ImportTarget::Existing(stamp)));
            }
        }

        let fallback = format!("key-{}", revision.object.id.as_uuid());
        let stem = preferred_local_name
            .filter(|name| is_portable_managed_key_name(name))
            .unwrap_or(&fallback);
        let occupied: BTreeSet<_> = self
            .names
            .iter()
            .chain(self.claimed.keys())
            .map(|name| collision_name(name))
            .collect();
        let mut name = stem.to_owned();
        for suffix in 2.. {
            if !occupied.contains(&collision_name(&name))
                && !occupied.contains(&collision_name(&public_name(&name)))
            {
                break;
            }
            // Destination names are ASCII. Leave room for the suffix.
            name = format!(
                "{}-{suffix}",
                stem[..stem.len().min(54)].trim_end_matches(['.', ' '])
            );
        }
        let result = prepared(&name, ImportTarget::New(material));
        self.claimed.insert(name, (material, verified));
        Ok(result)
    }
}

fn incoming_identity(revision: &Revision, material: &SecretMaterial) -> Result<VerifiedKey> {
    if revision.object.kind != ObjectKind::ManagedKey || revision.object != material.object {
        return Err(Error::InvalidPackage);
    }
    if material.value.len() > MAX_PACKAGE_BYTES {
        return Err(Error::PackageTooLarge);
    }
    revision.validate()?;
    let RevisionState::Live {
        payload:
            ObjectPayload::ManagedKey {
                fields,
                material_state: MaterialState::Present,
            },
        ..
    } = &revision.state
    else {
        return Err(Error::NeedsCredentials);
    };
    if fields.len() != 2 {
        return Err(Error::InvalidPackage);
    }
    let public_key = fields
        .get("publicKey")
        .and_then(serde_json::Value::as_str)
        .ok_or(Error::InvalidPackage)?;
    let parsed = PublicKey::from_openssh(public_key).map_err(|_| Error::InvalidPackage)?;
    if public_identity(&parsed)? != public_key {
        return Err(Error::InvalidPackage);
    }
    let protected = fields
        .get("requiresPassphrase")
        .and_then(serde_json::Value::as_bool)
        .ok_or(Error::InvalidPackage)?;
    Ok(VerifiedKey {
        public_key: public_key.to_string(),
        protected,
    })
}

fn reusable_pair(
    directory: &KeyDirectory,
    name: &str,
    password: Option<&str>,
    verified: &VerifiedKey,
) -> Option<FileStamp> {
    if !candidate_name(name) {
        return None;
    }
    let (public, _) = file_text(&directory.canonical.join(public_name(name)), 16 * 1024).ok()?;
    if companion_identity(&public).as_deref() != Some(verified.public_key.as_str()) {
        return None;
    }
    let pair = read_pair(directory, name).ok()?;
    // A matching public companion and matching protection are required for
    // reuse. New destinations will generate a companion when needed.
    if !pair.stamp.owner_only
        || pair.public.is_none()
        || verify_pair(&pair, password).ok().as_ref() != Some(verified)
    {
        return None;
    }
    Some(pair.stamp)
}

enum ImportTarget<'a> {
    New(&'a SecretMaterial),
    Existing(FileStamp),
    /// The same verified pair is already in this batch's write set.
    Shared,
}

/// A destination pair candidate. WDV-12 coordinates file publication and host
/// references with the credential write, journal, and cache invalidation.
pub(crate) struct PreparedKey<'a> {
    directory: PathBuf,
    configured: PathBuf,
    name: String,
    object: ObjectRef,
    public_key: String,
    target: ImportTarget<'a>,
}

impl PreparedKey<'_> {
    pub(crate) fn local_path(&self) -> PathBuf {
        self.configured.join(&self.name)
    }

    #[cfg(test)]
    pub(crate) fn object(&self) -> ObjectRef {
        self.object
    }

    pub(crate) fn record_mapping(&self, mappings: &mut KeyMappings) {
        // A shared incoming copy points to the chosen write's mapping.
        if !matches!(self.target, ImportTarget::Shared) {
            mappings.0.insert(
                self.name.clone(),
                MappedKey {
                    object: self.object,
                    public_key: Some(self.public_key.clone()),
                },
            );
        }
    }

    /// Consume bytes only within a protected transaction write-set builder.
    /// Shared and reusable references require no file write.
    pub(crate) fn with_new_pair<T>(
        &self,
        prepare: impl FnOnce(&Path, &str, &str) -> T,
    ) -> Option<T> {
        match self.target {
            ImportTarget::New(material) => Some(prepare(
                &self.local_path(),
                &material.value,
                &self.public_key,
            )),
            _ => None,
        }
    }

    pub(crate) fn validate_preimage_under_lock(&self, root: &Path) -> Result<()> {
        let directory = KeyDirectory::open(root)?;
        if self.directory != directory.canonical || self.configured != directory.configured {
            return Err(Error::PlanStale);
        }
        match &self.target {
            ImportTarget::Existing(stamp) => {
                let pair = read_pair(&directory, &self.name).map_err(|_| Error::PlanStale)?;
                if &pair.stamp != stamp {
                    return Err(Error::PlanStale);
                }
            }
            ImportTarget::New(_) | ImportTarget::Shared => {
                let expected = collision_name(&self.name);
                let companion = collision_name(&public_name(&self.name));
                if directory
                    .inventory()?
                    .iter()
                    .map(|name| collision_name(name))
                    .any(|name| name == expected || name == companion)
                {
                    return Err(Error::PlanStale);
                }
            }
        }
        Ok(())
    }

    /// Use only inside the registered transaction, after validating all
    /// candidates in the write set. This helper publishes the pair, not host
    /// references or credentials.
    #[cfg(test)]
    pub(crate) fn publish_new_under_lock(&self, root: &Path) -> Result<()> {
        let ImportTarget::New(material) = &self.target else {
            return Ok(());
        };
        self.validate_preimage_under_lock(root)?;
        let directory = KeyDirectory::open(root)?;
        if !directory.exists()? {
            fs::create_dir(&directory.canonical).map_err(|_| Error::LocalRecoveryRequired)?;
        }
        publish_v2_key_pair_locked(
            &directory.configured,
            &self.name,
            &material.value,
            &self.public_key,
        )
        .map_err(|_| Error::LocalRecoveryRequired)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use russh::keys::{key::safe_rng, ssh_key::LineEnding, Algorithm};

    fn connection() -> ObjectRef {
        ObjectRef {
            kind: ObjectKind::Connection,
            id: ObjectId::new(),
        }
    }

    fn pair(root: &Path, name: &str, password: Option<&str>) -> PathBuf {
        let mut rng = safe_rng();
        let mut key = PrivateKey::random(&mut rng, Algorithm::Ed25519).unwrap();
        if let Some(password) = password {
            key = key.encrypt(&mut rng, password).unwrap();
        }
        let dir = root.join("keys");
        fs::create_dir_all(&dir).unwrap();
        let private = key.to_openssh(LineEnding::LF).unwrap();
        let public = public_identity(key.public_key()).unwrap();
        publish_v2_key_pair_locked(&dir, name, &private, &public).unwrap();
        dir.join(name)
    }

    fn host(name: &str, key: &Path) -> HostProfile {
        HostProfile {
            name: name.to_owned(),
            host: "synthetic.invalid".to_owned(),
            key_path: Some(key.to_str().unwrap().to_owned()),
            ..HostProfile::default()
        }
    }

    fn capture(
        root: &Path,
        dataset: DatasetId,
        hosts: &[HostProfile],
        connections: &[ObjectRef],
        mappings: &KeyMappings,
    ) -> KeySnapshot {
        let owners = connections
            .iter()
            .zip(hosts)
            .map(|(id, host)| (*id, host.name.clone()))
            .collect();
        KeySnapshot::capture_under_locks(root, dataset, &Scope::default(), hosts, &owners, mappings)
            .unwrap()
    }

    fn available(projection: &KeyProjection, key: ObjectRef) -> SecretHandle {
        let LocalMaterial::Available(handle) = projection.materials[&key] else {
            panic!("expected a verified key handle");
        };
        handle
    }

    fn credential(owner: ObjectRef) -> Revision {
        Revision {
            object: ObjectRef {
                kind: ObjectKind::Credential,
                id: ObjectId::new(),
            },
            revision: RevisionId::new(),
            parent_revisions: vec![],
            updated_at: Utc::now(),
            state: RevisionState::Live {
                payload: ObjectPayload::Credential {
                    purpose: CredentialPurpose::PrivateKeyPassphrase {},
                    owner,
                    material_state: MaterialState::Present,
                },
                references: vec![],
            },
        }
    }

    #[test]
    fn shared_key_moves_into_independent_root_with_case_and_companion_conflicts() {
        let origin = tempfile::tempdir().unwrap();
        let target = tempfile::tempdir().unwrap();
        let path = pair(origin.path(), "source", None);
        let conflict = pair(target.path(), "SHARED", None);
        let original_conflict = Zeroizing::new(fs::read(&conflict).unwrap());
        fs::write(target.path().join("keys/Shared-2.PUB"), b"occupied").unwrap();

        let dataset = DatasetId::new();
        let hosts = [host("first", &path), host("second", &path)];
        let connections = [connection(), connection()];
        let mappings = KeyMappings::default();
        let source = capture(origin.path(), dataset, &hosts, &connections, &mappings);
        let projection = source.project(&[], Utc::now()).unwrap();
        let object = projection.key_links[&connections[0]];
        assert_eq!(projection.key_links[&connections[1]], object);
        assert_eq!(projection.objects.len(), 1);
        assert!(projection.issues.is_empty());
        assert!(!serde_json::to_string(&projection.objects)
            .unwrap()
            .contains(path.to_str().unwrap()));
        let material = source
            .export_under_lock(object, available(&projection, object))
            .unwrap();
        let mut duplicate = projection.objects[0].clone();
        duplicate.object.id = ObjectId::new();
        duplicate.revision = RevisionId::new();
        let duplicate_material = SecretMaterial {
            object: duplicate.object,
            value: material.value.clone(),
        };
        let mut allocator = KeyImportPlanner::new_under_lock(target.path(), &mappings).unwrap();
        let prepared = allocator
            .plan_import(&projection.objects[0], &material, None, Some("Shared"))
            .unwrap();
        assert_eq!(prepared.object(), object);
        assert_eq!(prepared.local_path(), target.path().join("keys/Shared-3"));
        assert!(!prepared.local_path().exists());
        let shared = allocator
            .plan_import(&duplicate, &duplicate_material, None, Some("different"))
            .unwrap();
        assert_eq!(shared.local_path(), prepared.local_path());
        assert!(shared.with_new_pair(|_, _, _| ()).is_none());
        assert!(prepared
            .with_new_pair(|path, _, public| {
                path == prepared.local_path() && public.starts_with("ssh-ed25519 ")
            })
            .unwrap());
        prepared.publish_new_under_lock(target.path()).unwrap();
        assert!(fs::read(&conflict).unwrap() == *original_conflict);
        assert_eq!(
            fs::read(target.path().join("keys/Shared-2.PUB")).unwrap(),
            b"occupied"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                prepared
                    .local_path()
                    .metadata()
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o600
            );
        }
        let mut target_mappings = KeyMappings::default();
        prepared.record_mapping(&mut target_mappings);
        let target_path = prepared.local_path();
        let target_hosts = [host("second", &target_path)];
        let target = capture(
            target.path(),
            dataset,
            &target_hosts,
            &connections[1..],
            &target_mappings,
        );
        let after_removal = target.project(&projection.objects, Utc::now()).unwrap();
        assert_eq!(
            after_removal.key_links,
            BTreeMap::from([(connections[1], object)])
        );
        assert_eq!(
            after_removal.objects[0].revision,
            projection.objects[0].revision
        );
        assert!(target_path.exists());

        let mut allocator = KeyImportPlanner::new_under_lock(
            target_path.parent().unwrap().parent().unwrap(),
            &target_mappings,
        )
        .unwrap();
        let reusable = allocator
            .plan_import(&projection.objects[0], &material, None, None)
            .unwrap();
        assert_eq!(reusable.local_path(), target_path);
        assert!(reusable.with_new_pair(|_, _, _| ()).is_none());
    }

    #[test]
    fn protected_key_only_transfers_with_verified_bound_passphrase() {
        let origin = tempfile::tempdir().unwrap();
        let target = tempfile::tempdir().unwrap();
        let password = Zeroizing::new(Uuid::new_v4().to_string());
        let path = pair(origin.path(), "locked", Some(&password));
        let dataset = DatasetId::new();
        let hosts = [host("first", &path), host("second", &path)];
        let connections = [connection(), connection()];
        let mappings = KeyMappings::default();
        let restricted = capture(origin.path(), dataset, &hosts, &connections[..1], &mappings);
        let object = restricted.local_key(connections[0]).unwrap();
        assert!(matches!(
            restricted.passphrase_borrowers(object),
            Err(Error::NeedsCredentials)
        ));

        let mut source = capture(origin.path(), dataset, &hosts, &connections, &mappings);
        let object = source.local_key(connections[0]).unwrap();
        let pre_unlock = source.project(&[], Utc::now()).unwrap();
        assert!(matches!(
            pre_unlock.materials[&object],
            LocalMaterial::Locked
        ));
        let RevisionState::Live {
            payload: ObjectPayload::ManagedKey { fields, .. },
            ..
        } = &pre_unlock.objects[0].state
        else {
            panic!()
        };
        assert!(fields.get("publicKey").is_none());
        assert_eq!(
            source.passphrase_borrowers(object).unwrap(),
            (
                path.as_path(),
                &["first".to_owned(), "second".to_owned()][..]
            )
        );
        let pass_revision = credential(object);
        let wrong = SecretMaterial {
            object: pass_revision.object,
            value: Uuid::new_v4().to_string(),
        };
        assert_eq!(
            source.verify_passphrase_under_lock(object, &pass_revision, &wrong),
            Err(Error::NeedsCredentials)
        );
        let value = SecretMaterial {
            object: pass_revision.object,
            value: password.to_string(),
        };
        assert_eq!(
            source.verify_passphrase_under_lock(object, &credential(connection()), &value),
            Err(Error::InvalidPackage)
        );
        assert!(source
            .export_under_lock(object, SecretHandle::new())
            .is_err());
        source
            .verify_passphrase_under_lock(object, &pass_revision, &value)
            .unwrap();

        let projection = source.project(&[], Utc::now()).unwrap();
        let handle = available(&projection, object);
        let material = source.export_under_lock(object, handle).unwrap();
        assert!(matches!(
            decode_secret_key(&material.value, None),
            Err(KeyError::KeyIsEncrypted)
        ));
        let rev = &projection.objects[0];
        let mut allocator = KeyImportPlanner::new_under_lock(target.path(), &mappings).unwrap();
        assert!(matches!(
            allocator.plan_import(rev, &material, None, None),
            Err(Error::NeedsCredentials)
        ));
        assert!(matches!(
            allocator.plan_import(rev, &material, Some((&pass_revision, &wrong)), None),
            Err(Error::NeedsCredentials)
        ));
        let prepared = allocator
            .plan_import(
                rev,
                &material,
                Some((&pass_revision, &value)),
                Some("NUL.txt"),
            )
            .unwrap();
        assert!(prepared
            .local_path()
            .file_name()
            .unwrap()
            .to_string_lossy()
            .starts_with("key-"));
        assert!(!target.path().join("keys").exists());
        prepared.publish_new_under_lock(target.path()).unwrap();
        let imported = Zeroizing::new(fs::read_to_string(prepared.local_path()).unwrap());
        assert!(imported.as_str() == material.value);
        assert!(decode_secret_key(&imported, Some(&password)).is_ok());

        let other = pair(origin.path(), "different", None);
        let other_pub = other.with_extension("pub");
        fs::copy(other_pub, path.with_extension("pub")).unwrap();
        assert!(matches!(
            source.export_under_lock(object, handle),
            Err(Error::PlanStale)
        ));
        let mut mismatched = capture(origin.path(), dataset, &hosts, &connections, &mappings);
        assert_eq!(
            mismatched.verify_passphrase_under_lock(object, &pass_revision, &value),
            Err(Error::NeedsCredentials)
        );
    }

    #[test]
    fn missing_external_and_hardware_keys_have_no_available_material() {
        use russh::keys::ssh_key::{private, public};
        let local = tempfile::tempdir().unwrap();
        let external = tempfile::tempdir().unwrap();
        let external_path = pair(external.path(), "external", None);
        let hardware_path = local.path().join("keys/hardware");
        fs::create_dir(local.path().join("keys")).unwrap();
        let regular = PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519).unwrap();
        let sk = private::SkEd25519::new(
            public::SkEd25519::new(*regular.public_key().key_data().ed25519().unwrap(), "ssh:"),
            1,
            vec![1, 2, 3],
        )
        .unwrap();
        let hardware = PrivateKey::new(private::KeypairData::SkEd25519(sk), "").unwrap();
        fs::write(
            &hardware_path,
            hardware.to_openssh(LineEnding::LF).unwrap().as_bytes(),
        )
        .unwrap();

        let hosts = [
            host("missing", &local.path().join("keys/missing")),
            host("external", &external_path),
            host("hardware", &hardware_path),
        ];
        let connections = [connection(), connection(), connection()];
        let initial = KeyMappings::default();
        let source = capture(
            local.path(),
            DatasetId::new(),
            &hosts,
            &connections,
            &initial,
        );
        let projection = source.project(&[], Utc::now()).unwrap();
        let reasons: BTreeMap<_, _> = projection
            .issues
            .into_iter()
            .map(|issue| (issue.connection, issue.reason))
            .collect();
        assert_eq!(reasons[&connections[0]], KeyIssueKind::NeedsAssociation);
        assert_eq!(reasons[&connections[1]], KeyIssueKind::NeedsManagement);
        assert_eq!(reasons[&connections[2]], KeyIssueKind::NeedsAssociation);
        for revision in projection.objects {
            revision.validate().unwrap();
        }
        assert!(projection
            .materials
            .values()
            .all(|material| !matches!(material, LocalMaterial::Available(_))));
    }

    #[test]
    fn incoming_path_fields_rejected_and_concurrent_occupant_is_preserved() {
        let origin = tempfile::tempdir().unwrap();
        let target = tempfile::tempdir().unwrap();
        let path = pair(origin.path(), "source", None);
        let first = connection();
        let mappings = KeyMappings::default();
        let source = capture(
            origin.path(),
            DatasetId::new(),
            &[host("first", &path)],
            &[first],
            &mappings,
        );
        let mut projection = source.project(&[], Utc::now()).unwrap();
        let object = projection.key_links[&first];
        let material = source
            .export_under_lock(object, available(&projection, object))
            .unwrap();
        let mut planner = KeyImportPlanner::new_under_lock(target.path(), &mappings).unwrap();
        let rev = &mut projection.objects[0];
        let RevisionState::Live {
            payload: ObjectPayload::ManagedKey { fields, .. },
            ..
        } = &mut rev.state
        else {
            panic!()
        };
        fields.insert("path".into(), serde_json::json!("../other"));
        assert!(matches!(
            planner.plan_import(rev, &material, None, None),
            Err(Error::InvalidPackage)
        ));
        let RevisionState::Live {
            payload: ObjectPayload::ManagedKey { fields, .. },
            ..
        } = &mut rev.state
        else {
            panic!()
        };
        fields.remove("path");
        let prepared = planner
            .plan_import(rev, &material, None, Some("../other"))
            .unwrap();
        assert_eq!(
            prepared.local_path().parent().unwrap(),
            target.path().join("keys")
        );
        let foreign = pair(
            target.path(),
            prepared.local_path().file_name().unwrap().to_str().unwrap(),
            None,
        );
        let preserved = Zeroizing::new(fs::read(&foreign).unwrap());
        assert_eq!(
            prepared.publish_new_under_lock(target.path()),
            Err(Error::PlanStale)
        );
        assert!(fs::read(foreign).unwrap() == *preserved);
    }

    #[cfg(unix)]
    #[test]
    fn managed_symlinks_and_companion_redirects_are_not_read() {
        use std::os::unix::fs::symlink;
        let local = tempfile::tempdir().unwrap();
        let external = tempfile::tempdir().unwrap();
        let local_path = pair(local.path(), "local", None);
        let external_path = pair(external.path(), "external", None);
        let link = local.path().join("keys/link");
        symlink(&external_path, &link).unwrap();
        fs::remove_file(local_path.with_extension("pub")).unwrap();
        symlink(
            external_path.with_extension("pub"),
            local_path.with_extension("pub"),
        )
        .unwrap();
        let hosts = [host("linked", &link), host("bad-companion", &local_path)];
        let connections = [connection(), connection()];
        let mappings = KeyMappings::default();
        let source = capture(
            local.path(),
            DatasetId::new(),
            &hosts,
            &connections,
            &mappings,
        );
        let projection = source.project(&[], Utc::now()).unwrap();
        assert!(projection.issues.iter().any(|issue| {
            issue.connection == connections[0] && issue.reason == KeyIssueKind::NeedsManagement
        }));
        assert!(projection
            .materials
            .values()
            .all(|material| !matches!(material, LocalMaterial::Available(_))));

        let linked_root = tempfile::tempdir().unwrap();
        symlink(
            external.path().join("keys"),
            linked_root.path().join("keys"),
        )
        .unwrap();
        assert!(matches!(
            KeyImportPlanner::new_under_lock(linked_root.path(), &mappings),
            Err(Error::LocalRecoveryRequired)
        ));
    }
}
