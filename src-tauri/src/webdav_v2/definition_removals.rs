//! Deletion events are written with the business change. A missing file row
//! alone supplies neither authority to remove a peer's definition nor a new
//! lifecycle for an acknowledged local definition.
use super::{
    contract::*,
    identity::{dependencies, stable_id},
    local::Replica,
    state,
    transaction::{self, WriteSet},
};
use crate::{store, types::ProxyProfile};
use chrono::{DateTime, Utc};
use serde_json::{json, Value};
use std::{collections::BTreeSet, fs, path::Path};
use uuid::Uuid;
use ContractError as Error;

pub(crate) fn has_state(root: &Path) -> anyhow::Result<bool> {
    Ok(root.join(state::DIRECTORY).try_exists()?)
}

pub(super) fn tracked(kind: ObjectKind) -> bool {
    matches!(
        kind,
        ObjectKind::Group | ObjectKind::Proxy | ObjectKind::Snippet | ObjectKind::Playbook
    )
}

pub(super) fn proxy_incarnation(proxy: &ProxyProfile, address: &str) -> Uuid {
    stable_id(
        "local-proxy",
        &(proxy.protocol, address, proxy.port, &proxy.username),
    )
}

fn tombstones(
    replica: &Replica,
    owner: ObjectRef,
    at: DateTime<Utc>,
) -> Result<Vec<Revision>, Error> {
    replica
        .baseline
        .common_objects()
        .filter(|row| {
            matches!(row.state, RevisionState::Live { .. })
                && (row.object == owner
                    || matches!(
                        (owner.kind, row.object.kind),
                        (ObjectKind::Proxy, ObjectKind::Credential)
                            | (ObjectKind::Playbook, ObjectKind::BehaviorSetting)
                    ) && dependencies(row).any(|dependency| dependency == owner))
        })
        .map(|row| {
            Ok(Revision {
                object: row.object,
                revision: RevisionId::try_from(stable_id(
                    "explicit-definition-removal",
                    &(replica.dataset, row.object, row.revision, at),
                ))?,
                parent_revisions: vec![row.revision],
                updated_at: at,
                state: RevisionState::Tombstone { deleted_at: at },
            })
        })
        .collect()
}

/// Record the intent for every local replica where this exact lifecycle was
/// previously acknowledged. Different destinations can have different IDs.
fn stage(
    root: &Path,
    writes: &mut WriteSet,
    kind: ObjectKind,
    locator: &str,
    incarnation: Option<Uuid>,
) -> Result<bool, Error> {
    if !tracked(kind) || (kind == ObjectKind::Group && locator == "default") {
        return Err(Error::InvalidRequest);
    }
    let entries = match fs::read_dir(root.join(state::DIRECTORY)) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(_) => return Err(Error::LocalRecoveryRequired),
    };
    let space = ConfigSpaceId::try_from(stable_id(
        "webdav-local-space",
        &root
            .canonicalize()
            .map_err(|_| Error::LocalRecoveryRequired)?
            .to_string_lossy(),
    ))?;
    let at = Utc::now();
    let mut recorded = false;
    for entry in entries {
        let filename = entry.map_err(|_| Error::LocalRecoveryRequired)?.file_name();
        let Some(key) = filename
            .to_str()
            .and_then(|file| file.strip_suffix(".bin"))
            .filter(|key| state::is_key(key))
        else {
            continue;
        };
        let mut replica: Replica = state::read(root, key)?.ok_or(Error::LocalRecoveryRequired)?;
        if replica.space != space
            || replica.confirmed.is_none()
            || replica.baseline.dataset_id != replica.dataset
        {
            continue;
        }
        let Some(owner) = replica
            .catalog
            .definition_identity(kind, locator, incarnation)
        else {
            continue;
        };
        let events = tombstones(&replica, owner, at)?;
        if !events.iter().any(|event| event.object == owner) {
            continue;
        }
        replica.catalog.retire(owner);
        replica.pending_definition_removals.extend(events);
        replica.generation = replica
            .generation
            .checked_add(1)
            .ok_or(Error::LocalRecoveryRequired)?;
        state::stage(writes, key, &replica)?;
        recorded = true;
    }
    Ok(recorded)
}

pub(super) fn project(replica: &Replica, view: &mut LocalView) {
    let mut present: BTreeSet<_> = view.objects.iter().map(|r| r.object).collect();
    view.objects.extend(
        replica
            .pending_definition_removals
            .iter()
            .filter(|row| present.insert(row.object))
            .cloned(),
    );
    view.objects.sort_by_key(|row| row.object);
}

/// The definition preimage and its serialization are read under the same
/// leaf lock the other business writers use.
pub(crate) fn delete_definition_file(
    kind: ObjectKind,
    locator: &str,
    path: &str,
    remove: impl FnOnce() -> anyhow::Result<Option<Vec<u8>>>,
) -> anyhow::Result<Option<bool>> {
    let mut business_error = None;
    let result = transaction::commit_under_hosts_lock(|root, writes| {
        let bytes = match remove() {
            Ok(Some(bytes)) => bytes,
            Ok(None) => return Ok(Some(false)),
            Err(error) => {
                business_error = Some(error);
                return Err(Error::LocalRecoveryRequired);
            }
        };
        if !stage(root, writes, kind, locator, None)? {
            return Ok(None);
        }
        writes.replace(path, bytes)?;
        Ok(Some(true))
    });
    if let Some(error) = business_error {
        return Err(error);
    }
    Ok(result?)
}

/// A synced group or proxy updates only the targeted raw rows. This keeps
/// host identity marks, unused fields and the exact credential references on
/// all surviving rows. A proxy with borrowers has to be unlinked first.
pub(crate) fn delete_host_definition(
    kind: ObjectKind,
    locator: &str,
    proxy: Option<&ProxyProfile>,
    has_proxy_references: bool,
) -> anyhow::Result<bool> {
    let root = store::config_dir()?;
    if !has_state(&root)? {
        return Ok(false);
    }
    let incarnation = proxy.and_then(|proxy| {
        super::identity::normalize_address(&proxy.host)
            .map(|address| proxy_incarnation(proxy, &address))
    });
    let mut referenced = false;
    let result = transaction::commit_under_hosts_lock(|root, writes| {
        if !stage(root, writes, kind, locator, incarnation)? {
            return Ok(false);
        }
        if has_proxy_references {
            referenced = true;
            return Err(Error::InvalidRequest);
        }
        let bytes = super::local::raw_hosts(root)?.ok_or(Error::LocalRecoveryRequired)?;
        let mut raw: Value =
            serde_json::from_slice(&bytes).map_err(|_| Error::LocalRecoveryRequired)?;
        let collection = if kind == ObjectKind::Group {
            "groups"
        } else {
            "proxies"
        };
        let rows = raw[collection]
            .as_array_mut()
            .ok_or(Error::LocalRecoveryRequired)?;
        let mut matches = rows.iter().enumerate().filter(|(_, row)| {
            row["id"].as_str().is_some_and(|id| {
                (if kind == ObjectKind::Group {
                    id.trim()
                } else {
                    id
                }) == locator
            })
        });
        let (index, _) = matches.next().ok_or(Error::LocalRecoveryRequired)?;
        if matches.next().is_some() {
            return Err(Error::LocalRecoveryRequired);
        }
        rows.remove(index);
        if kind == ObjectKind::Group {
            for host in raw["hosts"].as_array_mut().into_iter().flatten() {
                if host["group"]
                    .as_str()
                    .is_some_and(|group| group.trim() == locator)
                {
                    host["group"] = json!(crate::types::default_host_group());
                }
            }
        } else {
            super::credentials::stage_proxy_password_removal(
                root, writes, &bytes, &mut raw, locator,
            )?;
        }
        writes.replace(
            "hosts.json",
            serde_json::to_vec_pretty(&raw).map_err(|_| Error::LocalRecoveryRequired)?,
        )?;
        Ok(true)
    });
    if referenced {
        return Err(crate::core::HostWriteError::Conflict(
            "unlink connections from the synced proxy before deleting it".into(),
        )
        .into());
    }
    Ok(result?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        core::{delete_host_group_by_id_core, delete_proxy_with_credentials_core},
        playbook::{delete_playbook_core, save_playbook_core, Playbook},
        snippets::{add_snippet, remove_snippet},
        store::TestConfigDir,
        types::{AppConfig, HostGroup, HostProfile, ProxyProtocol},
        webdav_v2::{
            catalog::{capture, CaptureOptions, CatalogCandidate, CatalogState},
            merge::{self, MergeBaseline, MergeInput, Publication},
            settings::PreferenceSupport,
        },
    };
    use std::collections::BTreeMap;

    const KEY: &str = "0000000000000000000000000000000000000000000000000000000000000001";
    const GROUP: &str = "fixture-group";
    const PROXY: &str = "fixture-proxy";
    const SNIPPET: &str = "fixture-snippet";
    const PLAYBOOK: &str = "fixture-playbook";

    fn inventory(root: &Path, replica: &Replica) -> CatalogCandidate {
        capture(
            CaptureOptions {
                root,
                config_space_id: replica.space,
                dataset_id: replica.dataset,
                credential_generation: 0,
                observed_at: Utc::now(),
                preference_support: PreferenceSupport::CloseWindowAction,
            },
            &replica.catalog,
        )
        .unwrap()
    }

    fn plan(base: &MergeBaseline, local: &LocalView, remote: &Dataset) -> merge::MergeOutput {
        merge::merge(MergeInput {
            base,
            local,
            remote,
            scope: &Scope::default(),
            associations: &Default::default(),
            material_evidence: &Default::default(),
            decisions: &[],
            publication: Publication {
                commit_id: CommitId::new(),
                operation_id: OperationId::new(),
                created_at: Utc::now(),
            },
        })
        .unwrap()
    }

    fn setup() -> (TestConfigDir, Dataset) {
        let root = TestConfigDir::new("wdv-definition-removal");
        store::save_config(&AppConfig {
            hosts: vec![HostProfile {
                name: "fixture-member".into(),
                host: "192.0.2.22".into(),
                group: GROUP.into(),
                ..Default::default()
            }],
            groups: vec![HostGroup {
                id: GROUP.into(),
                name: GROUP.into(),
                color: "#AABBCC".into(),
                sort_order: 2,
            }],
            proxies: vec![ProxyProfile {
                id: PROXY.into(),
                name: PROXY.into(),
                protocol: ProxyProtocol::Http,
                host: "192.0.2.25".into(),
                port: 8080,
                username: None,
                password: None,
            }],
            ..Default::default()
        })
        .unwrap();
        add_snippet(SNIPPET, "echo old", None).unwrap();
        save_playbook_core(
            serde_json::from_value::<Playbook>(json!({
                "name": PLAYBOOK,
                "description": "fixture",
                "steps": ["echo old"]
            }))
            .unwrap(),
        )
        .unwrap();
        let dataset = DatasetId::new();
        let space = ConfigSpaceId::try_from(stable_id(
            "webdav-local-space",
            &root.canonicalize().unwrap().to_string_lossy(),
        ))
        .unwrap();
        let mut replica = Replica {
            dataset,
            space,
            generation: 1,
            catalog: CatalogState::empty(space, dataset),
            keys: Default::default(),
            baseline: MergeBaseline::empty(dataset),
            materials: vec![],
            markers: BTreeMap::new(),
            tombstones: vec![],
            pending_definition_removals: vec![],
            confirmed: None,
            applied: Default::default(),
        };
        let candidate = inventory(&root, &replica);
        let remote = Dataset {
            schema_version: SCHEMA_VERSION,
            required_features: vec![],
            dataset_id: dataset,
            commit: Commit {
                commit_id: CommitId::new(),
                parent_commit_ids: vec![],
                generation: 1,
                operation_id: OperationId::new(),
                created_at: Utc::now(),
            },
            objects: candidate.view.objects.clone(),
            memory_order: vec![],
        };
        replica.baseline = plan(&replica.baseline, &candidate.view, &remote).next_baseline;
        replica.catalog = candidate.next_state;
        replica.confirmed = Some(remote.commit.commit_id);
        transaction::commit(|_, writes| state::stage(writes, KEY, &replica)).unwrap();
        (root, remote)
    }

    fn saved(root: &Path) -> Replica {
        transaction::with_local_snapshot(|current| {
            assert_eq!(current, root);
            state::read(current, KEY)
        })
        .unwrap()
        .unwrap()
    }

    #[test]
    fn business_deletes_stage_four_stable_tombstones_and_reassign_group_members() {
        let (root, remote) = setup();
        assert!(delete_host_group_by_id_core(GROUP).unwrap());
        assert!(delete_proxy_with_credentials_core(PROXY).unwrap());
        assert!(remove_snippet(SNIPPET).unwrap());
        assert!(delete_playbook_core(PLAYBOOK).unwrap());
        assert!(!remove_snippet(SNIPPET).unwrap());
        let replica = saved(&root);
        assert_eq!(replica.generation, 5);
        let mut local = inventory(&root, &replica).view;
        project(&replica, &mut local);
        let removed = [
            ObjectKind::Group,
            ObjectKind::Proxy,
            ObjectKind::Snippet,
            ObjectKind::Playbook,
        ];
        assert_eq!(replica.pending_definition_removals.len(), removed.len());
        for kind in removed {
            let row = local
                .objects
                .iter()
                .find(|row| {
                    row.object.kind == kind && matches!(row.state, RevisionState::Tombstone { .. })
                })
                .unwrap();
            assert_eq!(
                Some(row.parent_revisions[0]),
                replica.baseline.revision(row.object)
            );
        }
        assert_eq!(store::load_config().unwrap().hosts[0].group, "default");
        let merged = plan(&replica.baseline, &local, &remote);
        assert!(merged.conflicts.is_empty());
        assert_eq!(merged.changes.deletions, 4);
        let published = merged.candidate_remote.unwrap();
        let connection = published
            .objects
            .iter()
            .find(|row| row.object.kind == ObjectKind::Connection)
            .unwrap();
        assert!(dependencies(connection)
            .any(|target| target == super::super::catalog::default_group_ref(replica.dataset)));
    }

    #[test]
    fn unexplained_absence_has_no_tombstone() {
        let (root, remote) = setup();
        fs::write(root.join("snippets.json"), b"[]").unwrap();
        let replica = saved(&root);
        let mut local = inventory(&root, &replica).view;
        project(&replica, &mut local);
        let merged = plan(&replica.baseline, &local, &remote);
        assert_eq!(merged.changes.deletions, 0);
        assert!(merged.candidate_remote.is_none());
        assert!(merged
            .local_operations
            .upsert_objects
            .iter()
            .any(|row| row.object.kind == ObjectKind::Snippet));
    }

    #[test]
    fn recreating_a_name_preserves_the_pending_tombstone_of_the_previous_identity() {
        let (root, mut remote) = setup();
        assert!(remove_snippet(SNIPPET).unwrap());
        add_snippet(SNIPPET, "echo new", None).unwrap();
        let replica = saved(&root);
        let mut local = inventory(&root, &replica).view;
        project(&replica, &mut local);
        let old = remote
            .objects
            .iter_mut()
            .find(|row| row.object.kind == ObjectKind::Snippet)
            .unwrap();
        let old_id = old.object;
        let new = local
            .objects
            .iter()
            .find(|row| {
                row.object.kind == ObjectKind::Snippet
                    && matches!(row.state, RevisionState::Live { .. })
            })
            .unwrap();
        assert_ne!(old_id, new.object);
        let original = old.revision;
        if let RevisionState::Live {
            payload: ObjectPayload::Record { fields },
            ..
        } = &mut old.state
        {
            fields.insert("command".into(), json!("echo edited by peer"));
        }
        old.revision = RevisionId::new();
        old.parent_revisions = vec![original];
        let conflict = plan(&replica.baseline, &local, &remote);
        assert!(conflict
            .conflicts
            .iter()
            .any(|item| item.reason == ConflictReason::DeleteVersusEdit));
        assert_eq!(conflict.changes.deletions, 0);
    }
}
