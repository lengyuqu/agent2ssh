//! A missing row is not proof of deletion. Record only explicit successful
//! host removals, under the same hosts lock, for already joined datasets.
use super::transaction;
use super::{
    contract::*,
    identity::{dependencies, stable_id},
    local::Replica,
};
use crate::{
    host_context::identity::portable,
    secrets::{self, PortableSecretSlot, PortableSecretStore},
    store,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
};
use uuid::Uuid;
use ContractError::LocalRecoveryRequired as Storage;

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

/// Called with the host writer lock already held. An unjoined installation
/// or an unbound host uses the ordinary local save path. For a bound host,
/// neither a missing credential nor a failed event write can leave half a
/// deletion visible: recovery replays or rolls back the whole write set.
pub(crate) fn remove_bound_host(name: &str) -> anyhow::Result<bool> {
    if !store::config_dir()?
        .join(super::state::DIRECTORY)
        .try_exists()?
    {
        return Ok(false);
    }
    Ok(transaction::commit_under_hosts_lock(|root, writes| {
        let bytes = fs::read(root.join("hosts.json")).map_err(|_| Storage)?;
        let mut raw: serde_json::Value = serde_json::from_slice(&bytes).map_err(|_| Storage)?;
        let Some(detached) = portable::stage_connection_removal(&raw, name).map_err(|_| Storage)?
        else {
            return Ok(false);
        };
        let mut events = load(root).map_err(|_| Storage)?;
        events.insert(
            detached.connection_id,
            Removal {
                binding: detached.binding,
                at: Utc::now(),
            },
        );
        writes.replace(
            FILE,
            serde_json::to_vec_pretty(&events).map_err(|_| Storage)?,
        )?;
        writes.replace("host_context/bindings.json", detached.directory)?;

        // Edit the disk projection directly. Resolved passwords from the
        // normal configuration cache must never enter the serialized image.
        let rows = raw["hosts"].as_array_mut().ok_or(Storage)?;
        let before = rows.len();
        rows.retain(|row| row["name"] != name);
        if rows.len() + 1 != before {
            return Err(ContractError::PlanStale);
        }
        if let Some(origins) = raw
            .get_mut("netcatty_origins")
            .and_then(|v| v.as_object_mut())
        {
            origins.retain(|_, origin| origin["alias"] != name);
        }
        if [
            secrets::host_account(name),
            secrets::host_passphrase_account(name),
            secrets::host_su_account(name),
        ]
        .iter()
        .any(|slot| secrets::secret_exists(slot))
        {
            let sealed = fs::read(root.join(secrets::SECRETS_FILE)).map_err(|_| Storage)?;
            let mut vault = PortableSecretStore::open(&sealed)?;
            vault.remove(&PortableSecretSlot::Login(name.into()));
            vault.remove(&PortableSecretSlot::Passphrase(name.into()));
            vault.remove(&PortableSecretSlot::Su(name.into()));
            let (generation, bytes) = vault.finish()?.ok_or(Storage)?;
            raw["secrets_generation"] = generation.into();
            writes.replace(secrets::SECRETS_FILE, bytes)?;
        }
        writes.replace(
            "hosts.json",
            serde_json::to_vec_pretty(&raw).map_err(|_| Storage)?,
        )?;
        Ok(true)
    })?)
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
