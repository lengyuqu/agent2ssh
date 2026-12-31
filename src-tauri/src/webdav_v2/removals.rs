//! A missing row is not proof of deletion. Record only explicit successful
//! host removals, under the same hosts lock, for already joined datasets.
use super::{
    contract::*,
    identity::{dependencies, stable_id},
    local::Replica,
};
use crate::store;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
};
use uuid::Uuid;

#[derive(Deserialize, Serialize)]
struct Removal {
    binding: Uuid,
    at: DateTime<Utc>,
}

type Events = BTreeMap<Uuid, Removal>;
const FILE: &str = "webdav-v2/removed-connections.json";

fn load(root: &Path) -> anyhow::Result<Events> {
    match fs::read(root.join(FILE)) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Events::new()),
        Err(e) => Err(e.into()),
    }
}

pub(crate) struct PendingRemoval {
    path: PathBuf,
    events: Events,
}

impl PendingRemoval {
    pub(crate) fn record(self) -> anyhow::Result<()> {
        store::write_private_json(&self.path, &self.events)
    }
}

pub(crate) fn prepare(name: &str) -> anyhow::Result<Option<PendingRemoval>> {
    let root = store::config_dir()?;
    if !root.join(super::state::DIRECTORY).is_dir() {
        return Ok(None);
    }
    let Some((id, binding)) = super::catalog::bound_identity(&root, name) else {
        return Ok(None);
    };
    let mut events = load(&root)?;
    events.insert(
        id,
        Removal {
            binding,
            at: Utc::now(),
        },
    );
    Ok(Some(PendingRemoval {
        path: root.join(FILE),
        events,
    }))
}

pub(super) fn project(
    root: &Path,
    replica: &Replica,
    view: &mut LocalView,
) -> Result<(), ContractError> {
    let events = load(root).map_err(|_| ContractError::LocalRecoveryRequired)?;
    if events.is_empty() {
        return Ok(());
    }
    let present: BTreeSet<_> = view.objects.iter().map(|r| r.object).collect();
    let deleted: BTreeMap<_, _> = events
        .iter()
        .filter_map(|(&id, event)| {
            let owner = ObjectRef {
                kind: ObjectKind::Connection,
                id: ObjectId::try_from(id).ok()?,
            };
            (!present.contains(&owner)
                && replica.catalog.connection_binding(id) == Some(event.binding))
            .then_some((owner, event.at))
        })
        .collect();
    if deleted.is_empty() {
        return Ok(());
    }
    for row in replica.baseline.common_objects() {
        if present.contains(&row.object) || !matches!(row.state, RevisionState::Live { .. }) {
            continue;
        }
        let at = match row.object.kind {
            ObjectKind::Connection => deleted.get(&row.object),
            ObjectKind::Profile
            | ObjectKind::Memory
            | ObjectKind::Credential
            | ObjectKind::BehaviorSetting => {
                dependencies(row).find_map(|owner| deleted.get(&owner))
            }
            _ => None,
        };
        if let Some(&at) = at {
            view.objects.push(Revision {
                object: row.object,
                revision: RevisionId::try_from(stable_id(
                    "explicit-host-removal",
                    &(replica.dataset, row.object, row.revision, at),
                ))?,
                parent_revisions: vec![row.revision],
                updated_at: at,
                state: RevisionState::Tombstone { deleted_at: at },
            });
        }
    }
    view.objects.sort_by_key(|row| row.object);
    Ok(())
}
