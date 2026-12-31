//! Portable data is a virtual backup member, never a copy of the local database.
//! The caller holds .hosts.lock. No network I/O is allowed while this view is live.
use super::*;
use crate::host_context::{
    memory::model::{Entry, State},
    profile::Profiles,
    HostProfileSnapshot, MAX_BODY_BYTES,
};
use anyhow::{bail, ensure};
use std::collections::HashSet;

pub(crate) const FILE: &str = "host-context.v1.json";

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Document {
    version: u32,
    namespace: Uuid,
    connections: BTreeMap<Uuid, Connection>,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Connection {
    alias: String,
    epoch: Uuid,
    route: String,
    suspended: bool,
    profile: Option<HostProfileSnapshot>,
    entries: Vec<Entry>,
}

// Compare by stable connection and entry identity. Only aggregate counts leave this module.
pub(crate) fn difference_counts(
    local: Option<&Document>,
    remote: Option<&Document>,
) -> (usize, usize) {
    let mut connections = HashSet::new();
    for doc in [local, remote].into_iter().flatten() {
        connections.extend(doc.connections.keys().copied());
    }
    let mut profiles = 0;
    let mut memories = 0;
    for id in connections {
        let left = local.and_then(|doc| doc.connections.get(&id));
        let right = remote.and_then(|doc| doc.connections.get(&id));
        if left.and_then(|c| c.profile.as_ref()) != right.and_then(|c| c.profile.as_ref()) {
            profiles += 1;
        }
        let mut entries: HashMap<_, _> = left
            .into_iter()
            .flat_map(|c| &c.entries)
            .map(|e| (&e.id, e))
            .collect();
        for entry in right.into_iter().flat_map(|c| &c.entries) {
            if entries.remove(&entry.id) != Some(entry) {
                memories += 1;
            }
        }
        memories += entries.len();
    }
    (profiles, memories)
}

// No known-host fingerprint, file path, secret or local service token is transferred.
fn route_digest(route: &Route) -> Result<String> {
    let mut public = route.clone();
    for hop in public.hops.iter_mut().flatten() {
        hop.trust.clear();
    }
    Ok(crate::store_commit::sha256_bytes(&serde_json::to_vec(
        &public,
    )?))
}

fn route_for(
    disk: &DiskConfig,
    index: &RouteIndex<'_>,
    host: &HostProfile,
    trust: &Trust,
) -> Route {
    index.capture(
        host,
        |jump| match disk.marks.state(jump) {
            MarkState::Present(mark) => Some(mark.connection_id),
            _ => None,
        },
        Some(trust),
    )
}

pub(crate) fn export() -> Result<Option<Document>> {
    let _trust = store::lock_config_file_shared(".known_hosts.lock")?;
    let root = absolute_root()?;
    let Some(directory) = Directory::read(&root)? else {
        return Ok(None);
    };
    if directory.records.is_empty() {
        return Ok(None);
    }
    let disk = host_privilege::read_for_save(&root.join("hosts.json"))?;
    let index = RouteIndex::new(&disk.config);
    let storage = root.join(DIRECTORY);
    let mut profiles = Profiles::load(&storage)?;
    let mut memory = State::load(&storage)?;
    let mut connections = BTreeMap::new();
    let trust = context_trust_unlocked()?;
    for (id, row) in &directory.records {
        if directory.matching(&disk.marks, &row.alias) != Some(row) {
            continue;
        }
        let host = index
            .host(&row.alias)
            .context("ambiguous host context alias")?;
        let route = route_for(&disk, &index, host, &trust);
        ensure!(
            route.destination == row.route.destination,
            "host context no longer matches the configured account"
        );
        let key = id.to_string();
        // Search pages walk the append sequence backwards. UUIDs are random,
        // so the stored sequence is part of the portable data.
        let entries = memory.connections.remove(&key).unwrap_or_default();
        connections.insert(
            *id,
            Connection {
                alias: row.alias.clone(),
                epoch: row.mark.epoch,
                route: route_digest(&route)?,
                suspended: row.suspended || route.hops.is_none() || route != row.route,
                profile: profiles.profiles.remove(&key),
                entries,
            },
        );
    }
    if connections.is_empty() {
        return Ok(None);
    }
    let doc = Document {
        version: 1,
        namespace: directory.namespace,
        connections,
    };
    doc.validate(&disk)?;
    Ok(Some(doc))
}

impl Document {
    fn validate(&self, disk: &DiskConfig) -> Result<()> {
        ensure!(
            self.version == 1 && !self.namespace.is_nil() && !self.connections.is_empty(),
            "invalid host context backup version or namespace"
        );
        let index = RouteIndex::new(&disk.config);
        let mut ids = HashSet::new();
        let empty = Trust::new();
        for (id, data) in &self.connections {
            let host = index
                .host(&data.alias)
                .context("host context target missing or ambiguous")?;
            let MarkState::Present(mark) = disk.marks.state(&data.alias) else {
                bail!("invalid host context binding")
            };
            ensure!(
                mark.namespace == self.namespace
                    && mark.connection_id == *id
                    && mark.epoch == data.epoch,
                "host context backup does not belong to this host configuration"
            );
            let route = route_for(disk, &index, host, &empty);
            ensure!(
                data.route == route_digest(&route)? && (route.hops.is_some() || data.suspended),
                "host context account or route mismatch"
            );
            if let Some(profile) = &data.profile {
                ensure!(
                    !profile.revision.is_empty(),
                    "missing host profile revision"
                );
            }
            for entry in &data.entries {
                ensure!(
                    !entry.id.is_empty() && ids.insert(&entry.id),
                    "invalid or duplicate memory entry"
                );
                for rev in std::iter::once(&entry.first).chain(&entry.later) {
                    ensure!(
                        !rev.id.is_empty()
                            && ids.insert(&rev.id)
                            && !rev.content.title.trim().is_empty()
                            && rev.content.body.len() <= MAX_BODY_BYTES,
                        "invalid memory revision in backup"
                    );
                }
            }
        }
        Ok(())
    }

    pub(crate) fn decode(bytes: &[u8], hosts: Option<&[u8]>) -> Result<Self> {
        let doc: Self = serde_json::from_slice(bytes).context("invalid host context backup")?;
        doc.validate(&host_privilege::parse_disk_config(
            hosts.context("host context requires hosts.json")?,
        )?)?;
        Ok(doc)
    }
}

pub(crate) fn decode_files<'a>(
    files: impl IntoIterator<Item = (&'a str, &'a [u8])>,
) -> Result<Option<Document>> {
    let (mut hosts, mut context) = (None, None);
    for (name, bytes) in files {
        match name {
            FILE => ensure!(
                context.replace(bytes).is_none(),
                "duplicate host context backup"
            ),
            "hosts.json" => ensure!(hosts.replace(bytes).is_none(), "duplicate hosts.json"),
            _ => {}
        }
    }
    context.map(|b| Document::decode(b, hosts)).transpose()
}

// On explicit restore, reissue service-local handles even when the portable
// connection ID matches. A pre-restore client must reread the restored state.
// During automatic merge only versions change, so open clients can rebase.
pub(crate) fn apply(doc: &Document, restore: bool) -> Result<()> {
    let _trust = store::lock_config_file(".known_hosts.lock")?;
    let root = absolute_root()?;
    let disk = host_privilege::read_for_save(&root.join("hosts.json"))?;
    doc.validate(&disk)?;
    let index = RouteIndex::new(&disk.config);
    let trust = context_trust_unlocked()?;
    let old = Directory::read(&root)?;
    let mut next = Directory::new(&root, Some(doc.namespace));
    let storage = root.join(DIRECTORY);
    let mut profiles = Profiles::load(&storage)?;
    let mut memory = State::load(&storage)?;
    let mut reset_cursors = restore;
    for (id, data) in &doc.connections {
        let host = index
            .host(&data.alias)
            .context("host missing during context restore")?;
        let route = route_for(&disk, &index, host, &trust);
        let prior = old.as_ref().and_then(|d| d.records.get(id));
        let suspended = data.suspended || prior.is_some_and(|r| r.suspended || r.route != route);
        if !restore {
            let record = prior.context("local binding changed during synchronization")?;
            ensure!(
                !suspended && record.mark.epoch == data.epoch && record.alias == data.alias,
                "host context route needs review"
            );
        }
        next.records.insert(
            *id,
            Record {
                alias: data.alias.clone(),
                mark: DiskMark {
                    namespace: doc.namespace,
                    connection_id: *id,
                    epoch: data.epoch,
                },
                binding: Uuid::new_v4(),
                route,
                suspended,
            },
        );
        let key = id.to_string();
        match &data.profile {
            Some(value) => {
                profiles.profiles.insert(key.clone(), value.clone());
            }
            None => {
                profiles.profiles.remove(&key);
            }
        }
        // A concurrent publish may insert entries before our local tail.
        // Invalidate positional cursors only if existing offsets changed.
        let previous = memory.entries(&key);
        reset_cursors |= previous.len() > data.entries.len()
            || previous
                .iter()
                .zip(&data.entries)
                .any(|(a, b)| a.id != b.id);
        memory.connections.insert(key, data.entries.clone());
    }
    if reset_cursors {
        memory.cursor_key = Uuid::new_v4();
    }
    // Retain unrelated local data and local receipt keys. A receipt is usable
    // only for the current binding. Never import the other service's receipts.
    if !storage.exists() {
        let mut builder = fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        builder.create(&storage)?;
    }
    let mut paths = vec![
        storage.join("profiles.json"),
        storage.join("memory-v1.json"),
    ];
    let change_namespace =
        restore && Directory::recovery_namespace(&root)?.is_some_and(|ns| ns != doc.namespace);
    if change_namespace {
        paths.push(root.join(RECOVERY_NAMESPACE));
    }
    if restore {
        paths.push(storage.join(RECORDS_FILE));
    }
    let mut previous = Vec::new();
    for path in &paths {
        previous.push(match fs::read(path) {
            Ok(bytes) => Some(bytes),
            Err(e) if e.kind() == ErrorKind::NotFound => None,
            Err(e) => return Err(e.into()),
        });
    }
    let result = (|| -> Result<()> {
        profiles.save(&storage)?;
        memory.commit(&storage)?;
        if change_namespace {
            store::write_private_json(&root.join(RECOVERY_NAMESPACE), &doc.namespace)?;
        }
        if restore {
            next.publish(&root)?;
        }
        Ok(())
    })();
    if let Err(error) = result {
        for (path, prior) in paths.iter().zip(previous).rev() {
            match prior {
                Some(bytes) if fs::read(path).ok().as_ref() != Some(&bytes) => {
                    store::write_private_bytes(path, &bytes)?
                }
                None if path.exists() => fs::remove_file(path)?,
                _ => {}
            }
        }
        return Err(error);
    }
    Ok(())
}

/// Only the last shared revisions and comparison digests are retained locally.
/// Neither the sync anchor nor local write receipts are backup members.
#[derive(Default, Serialize, Deserialize)]
pub(crate) struct Anchor {
    profiles: BTreeMap<Uuid, [String; 4]>,
    entries: BTreeMap<Uuid, BTreeMap<String, String>>,
}

fn fingerprint(value: &impl Serialize) -> Result<String> {
    Ok(crate::store_commit::sha256_bytes(&serde_json::to_vec(
        value,
    )?))
}

fn merge_field<T: Serialize + Clone + PartialEq>(local: &T, remote: &T, base: &str) -> Result<T> {
    if local == remote || fingerprint(remote)? == base {
        return Ok(local.clone());
    }
    if fingerprint(local)? == base {
        return Ok(remote.clone());
    }
    bail!("sync conflict: the same profile field changed on both devices")
}

fn merge_profile(
    local: &Option<HostProfileSnapshot>,
    remote: &Option<HostProfileSnapshot>,
    base: Option<&[String; 4]>,
) -> Result<Option<HostProfileSnapshot>> {
    let (Some(a), Some(b)) = (local, remote) else {
        ensure!(
            base.is_none() || local == remote,
            "sync conflict: a profile disappeared"
        );
        return Ok(local.clone().or_else(|| remote.clone()));
    };
    if a == b {
        return Ok(Some(a.clone()));
    }
    ensure!(
        a.revision != b.revision,
        "sync conflict: inconsistent profile revision"
    );
    let initial = HostProfileSnapshot {
        revision: String::new(),
        identity: Default::default(),
        sudo: Default::default(),
        su: Default::default(),
        system: None,
    };
    let initial = profile_anchor(&initial)?;
    let same = base.unwrap_or(&initial);
    let mut merged = HostProfileSnapshot {
        identity: merge_field(&a.identity, &b.identity, &same[0])?,
        sudo: merge_field(&a.sudo, &b.sudo, &same[1])?,
        su: merge_field(&a.su, &b.su, &same[2])?,
        system: merge_field(&a.system, &b.system, &same[3])?,
        revision: b.revision.clone(),
    };
    if merged != *b {
        merged.revision = a.revision.clone();
        if merged != *a {
            merged.revision = Uuid::new_v4().to_string();
        }
    }
    Ok(Some(merged))
}

fn profile_anchor(p: &HostProfileSnapshot) -> Result<[String; 4]> {
    Ok([
        fingerprint(&p.identity)?,
        fingerprint(&p.sudo)?,
        fingerprint(&p.su)?,
        fingerprint(&p.system)?,
    ])
}

impl Document {
    // Archive is an explicit revision. A missing local record is not proof
    // that the user intended to delete the remote history.
    pub(crate) fn check_retention(&self, prior: &Self) -> Result<()> {
        ensure!(
            self.namespace == prior.namespace,
            "sync conflict: different host collections"
        );
        let mut missing = 0;
        for (id, old) in &prior.connections {
            let Some(new) = self.connections.get(id) else {
                ensure!(
                    old.profile.is_none() && old.entries.is_empty(),
                    "sync conflict: a connection with remote data is missing locally"
                );
                missing += 1;
                continue;
            };
            ensure!(
                new.profile.is_some() || old.profile.is_none(),
                "sync conflict: local profile missing"
            );
            let index: HashMap<_, _> = new.entries.iter().map(|e| (&e.id, e)).collect();
            for entry in &old.entries {
                ensure!(
                    index.get(&entry.id).is_some_and(
                        |e| e.first == entry.first && e.later.starts_with(&entry.later)
                    ),
                    "sync conflict: local memory is missing or older than the backup"
                );
            }
        }
        ensure!(
            missing < 10 && (missing < 3 || missing * 2 < prior.connections.len()),
            "sync conflict: large host removal needs manual confirmation"
        );
        Ok(())
    }

    pub(crate) fn anchor(&self) -> Result<Anchor> {
        let mut anchor = Anchor::default();
        for (id, row) in &self.connections {
            if let Some(p) = &row.profile {
                anchor.profiles.insert(*id, profile_anchor(p)?);
            }
            anchor.entries.insert(
                *id,
                row.entries
                    .iter()
                    .map(|e| (e.id.clone(), e.current().id.clone()))
                    .collect(),
            );
        }
        Ok(anchor)
    }

    /// Revisions are append-only (including pin/archive/restore). Never pick
    /// a winner by clock or silently turn a fork into a new linear history.
    pub(crate) fn merge(&self, remote: &Document, base: &Anchor) -> Result<Self> {
        ensure!(
            self.namespace == remote.namespace,
            "sync conflict: different host collections"
        );
        let mut merged = self.clone();
        for (id, peer) in &remote.connections {
            let row = merged
                .connections
                .get_mut(id)
                .context("sync conflict: host removed or replaced")?;
            ensure!(
                row.route == peer.route && row.alias == peer.alias && row.epoch == peer.epoch,
                "sync conflict: connection target changed"
            );
            if row == peer {
                continue;
            }
            ensure!(
                !row.suspended && !peer.suspended,
                "sync conflict: connection requires route review"
            );
            row.profile = merge_profile(&row.profile, &peer.profile, base.profiles.get(id))?;
            let mut entries: HashMap<_, _> = row.entries.iter().map(|e| (&e.id, e)).collect();
            if let Some(prior) = base.entries.get(id) {
                let other: HashMap<_, _> = peer.entries.iter().map(|e| (&e.id, e)).collect();
                for (entry_id, revision) in prior {
                    ensure!(
                        entries
                            .get(entry_id)
                            .is_some_and(|e| e.revision(revision).is_ok())
                            && other
                                .get(entry_id)
                                .is_some_and(|e| e.revision(revision).is_ok()),
                        "sync conflict: memory history removed or rolled back"
                    );
                }
            }
            for incoming in &peer.entries {
                if let Some(current) = entries.get(&incoming.id) {
                    ensure!(
                        current.first == incoming.first,
                        "sync conflict: memory ID reused"
                    );
                    if current.later.starts_with(&incoming.later) {
                        continue;
                    }
                    ensure!(
                        incoming.later.starts_with(&current.later),
                        "sync conflict: concurrent edits of memory {}",
                        incoming.id
                    );
                }
                entries.insert(&incoming.id, incoming);
            }
            // Keep the published sequence, then append unpublished entries
            // in their local order. Editing a revision never moves its entry.
            row.entries = peer
                .entries
                .iter()
                .chain(&row.entries)
                .filter_map(|e| entries.remove(&e.id).cloned())
                .collect();
        }
        Ok(merged)
    }
}

/// Old backups carry no portable context. Preserve only records for which
/// both the previous and the incoming hosts file prove the same binding.
/// In particular, an alias or IP match alone can never reactivate old data.
pub(crate) fn reconcile_legacy(previous: Option<&[u8]>) -> Result<()> {
    let _trust = store::lock_config_file(".known_hosts.lock")?;
    let root = absolute_root()?;
    let Some(mut directory) = Directory::read(&root)? else {
        return Ok(());
    };
    if directory.records.is_empty() {
        return Ok(());
    }
    let old = previous.and_then(|bytes| host_privilege::parse_disk_config(bytes).ok());
    let incoming = host_privilege::read_for_save(&root.join("hosts.json"))?;
    let index = RouteIndex::new(&incoming.config);
    let trust = context_trust_unlocked()?;
    let mut kept = BTreeMap::new();
    for (id, row) in &directory.records {
        let Some(host) = index.host(&row.alias) else {
            continue;
        };
        if old
            .as_ref()
            .and_then(|d| directory.matching(&d.marks, &row.alias))
            != Some(row)
            || directory.matching(&incoming.marks, &row.alias) != Some(row)
            || route_for(&incoming, &index, host, &trust) != row.route
        {
            continue;
        }
        let mut retained = Record {
            alias: row.alias.clone(),
            mark: row.mark,
            route: row.route.clone(),
            binding: Uuid::new_v4(),
            suspended: row.suspended,
        };
        retained.suspended |= retained.route.hops.is_none();
        kept.insert(*id, retained);
    }
    directory.records = kept;
    directory.publish(&root)
}

/// Project only local identity data. Input IDs and epochs have been validated
/// by the caller; trust and binding handles never come from a peer. The caller
/// owns the hosts and trust locks and journals both returned files together.
pub(crate) fn stage_dataset_bindings(
    hosts: &mut Value,
    requested: &BTreeMap<String, (Uuid, Uuid)>,
    restoring: bool,
) -> Result<(Uuid, Vec<u8>)> {
    let root = absolute_root()?;
    let old = Directory::read(&root)?;
    let namespace = old
        .as_ref()
        .map(|d| d.namespace)
        .or(Directory::recovery_namespace(&root)?)
        .unwrap_or_else(Uuid::new_v4);
    let mut next = Directory::new(&root, Some(namespace));
    let mut marks = MarksToWrite::new();
    for (alias, &(connection_id, epoch)) in requested {
        ensure!(
            !connection_id.is_nil() && !epoch.is_nil(),
            "invalid connection identity"
        );
        marks.insert(
            alias.clone(),
            DiskMark {
                namespace,
                connection_id,
                epoch,
            },
        );
    }
    write_marks(hosts, &marks)?;
    let disk = host_privilege::parse_disk_config(&serde_json::to_vec(hosts)?)?;
    let index = RouteIndex::new(&disk.config);
    let trust = context_trust_unlocked()?;
    ensure!(
        disk.config.hosts.len() == marks.len(),
        "ambiguous local projection"
    );
    for host in &disk.config.hosts {
        let mark = *marks.get(&host.name).context("missing identity")?;
        let route = route_for(&disk, &index, host, &trust);
        ensure!(route.hops.is_some(), "incomplete route");
        let prior = old
            .as_ref()
            .and_then(|d| d.records.get(&mark.connection_id));
        let reuse = prior.filter(|r| r.mark == mark && r.route == route);
        ensure!(
            prior.is_none() || reuse.is_some(),
            "connection identity changed"
        );
        let binding = reuse
            .filter(|_| !restoring)
            .map(|r| r.binding)
            .unwrap_or_else(Uuid::new_v4);
        let suspended = reuse.is_some_and(|r| r.suspended);
        ensure!(
            next.records
                .insert(
                    mark.connection_id,
                    Record {
                        alias: host.name.clone(),
                        mark,
                        binding,
                        route,
                        suspended
                    }
                )
                .is_none(),
            "duplicate connection identity"
        );
    }
    Ok((namespace, serde_json::to_vec_pretty(&next)?))
}

/// Detach exactly one locally bound connection. The caller holds the host
/// and trust locks and commits the returned directory with the host pair.
pub(crate) struct DetachedConnection {
    pub connection_id: Uuid,
    pub binding: Uuid,
    pub directory: Vec<u8>,
}

pub(crate) fn stage_connection_removal(
    raw: &Value,
    name: &str,
) -> Result<Option<DetachedConnection>> {
    let Some(mut directory) = Directory::read(&absolute_root()?)? else {
        return Ok(None);
    };
    let Some(record) = directory.matching(&HostMarks::read(raw), name) else {
        return Ok(None);
    };
    if record.suspended {
        return Ok(None);
    }
    let connection_id = record.mark.connection_id;
    let binding = record.binding;
    directory.records.remove(&connection_id);
    Ok(Some(DetachedConnection {
        connection_id,
        binding,
        directory: serde_json::to_vec_pretty(&directory)?,
    }))
}
