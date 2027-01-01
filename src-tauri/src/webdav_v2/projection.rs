//! Convert accepted logical changes into a single local transaction. No
//! incoming paths, vault references or binding handles are used as authority.
use super::{
    catalog::{self, CatalogCandidate},
    contract::*,
    coordinator::LocalCommit,
    credentials::{CredentialBinding, CredentialEdit, CredentialSnapshot, CredentialWrite},
    identity::{fields, stable_id},
    local::{raw_hosts, Replica, Result, Values},
    managed_keys::KeyImportPlanner,
    merge::MaterialSource,
    transaction::WriteSet,
};
use crate::{
    host_context::identity::portable,
    store::{self, password_clear},
    types::{AppConfig, HostGroup, ProxyProfile},
};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
};
use uuid::Uuid;
use ContractError::{
    InvalidPackage as Bad, LocalRecoveryRequired as Storage, NeedsCredentials as Need,
};

type Rows = BTreeMap<ObjectRef, Revision>;
type Names = BTreeMap<ObjectRef, String>;
fn encode<T: Serialize>(data: &T) -> Result<Vec<u8>> {
    serde_json::to_vec_pretty(data).map_err(|_| Bad)
}
fn parse<T: DeserializeOwned>(value: Value) -> Result<T> {
    serde_json::from_value(value).map_err(|_| Bad)
}
fn text(row: &Revision, name: &str) -> Result<String> {
    fields(row)
        .and_then(|f| f.get(name))
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty() && !s.chars().any(char::is_control))
        .map(str::to_owned)
        .ok_or(Bad)
}
fn read(root: &Path, file: &str, empty: Value) -> Result<Value> {
    match fs::read(root.join(file)) {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| Storage),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(empty),
        Err(_) => Err(Storage),
    }
}
fn link(row: &Revision, kind: LinkKind) -> Option<ObjectRef> {
    if let RevisionState::Live { references, .. } = &row.state {
        references
            .iter()
            .find(|l| l.relation == kind)
            .map(|l| l.target)
    } else {
        None
    }
}
fn relation(row: &Revision, kind: LinkKind, names: &Names) -> Result<Option<String>> {
    link(row, kind)
        .map(|r| names.get(&r).cloned().ok_or(Bad))
        .transpose()
}
fn epoch(row: &Revision) -> Result<Uuid> {
    parse(Value::String(text(row, "epoch")?))
}
fn item(rows: &Rows, object: ObjectRef) -> Result<&Revision> {
    rows.get(&object).ok_or(Bad)
}

fn local_names(replica: &Replica, rows: &Rows, old: &Names) -> Result<Names> {
    let mut names = BTreeMap::new();
    let mut unique = BTreeSet::new();
    for (&object, row) in rows {
        let name = match object.kind {
            ObjectKind::Group if object == catalog::default_group_ref(replica.dataset) => {
                "default".into()
            }
            ObjectKind::Proxy | ObjectKind::Group => old
                .get(&object)
                .cloned()
                .unwrap_or_else(|| object.id.as_uuid().to_string()),
            ObjectKind::Connection => text(row, "alias")?,
            ObjectKind::Snippet | ObjectKind::Playbook => text(row, "name")?,
            _ => continue,
        };
        if !unique.insert((object.kind, name.clone())) {
            return Err(Bad);
        }
        names.insert(object, name);
    }
    Ok(names)
}

fn old_record(raw: &Value, collection: &str, field: &str, old: Option<&String>) -> Option<Value> {
    let name = old?;
    raw[collection]
        .as_array()?
        .iter()
        .find(|v| v[field] == *name)
        .cloned()
}

struct HostProjection {
    raw: Value,
    bindings: Vec<u8>,
    namespace: Uuid,
    key_paths: BTreeMap<ObjectRef, PathBuf>,
}

fn render_hosts(
    root: &Path,
    rows: &Rows,
    names: &Names,
    old: &Names,
    key_paths: BTreeMap<ObjectRef, PathBuf>,
    restoring: bool,
) -> Result<HostProjection> {
    let mut raw = read(root, "hosts.json", json!(AppConfig::default()))?;
    for (kind, collection, key) in [
        (ObjectKind::Connection, "hosts", "name"),
        (ObjectKind::Proxy, "proxies", "id"),
    ] {
        let known: BTreeSet<_> = old
            .iter()
            .filter(|(k, _)| k.kind == kind)
            .map(|(_, v)| v.as_str())
            .collect();
        if raw[collection]
            .as_array()
            .into_iter()
            .flatten()
            .any(|v| v[key].as_str().is_none_or(|n| !known.contains(n)))
        {
            return Err(ContractError::PlanStale);
        }
    }
    let mut hosts = Vec::new();
    let mut proxies = Vec::new();
    let mut groups = Vec::new();
    let mut marks = BTreeMap::new();
    for (&object, name) in names {
        let row = item(rows, object)?;
        let data = fields(row).ok_or(Bad)?;
        match object.kind {
            ObjectKind::Group => {
                let group: HostGroup = parse(
                    json!({"id":name,"name":data.get("name"),"color":data.get("color"),"sort_order":data.get("sortOrder")}),
                )?;
                groups.push(group);
            }
            ObjectKind::Proxy => {
                let mut source = old_record(&raw, "proxies", "id", old.get(&object))
                    .unwrap_or_else(|| json!({}));
                source["id"] = json!(name);
                for key in ["name", "protocol", "port", "username"] {
                    source[key] = json!(data.get(key));
                }
                source["host"] = json!(text(row, "address")?);
                let check: ProxyProfile = parse(source.clone())?;
                if check.port == 0 {
                    return Err(Bad);
                }
                proxies.push(source);
            }
            ObjectKind::Connection => {
                if text(row, "protocol")? != "ssh" {
                    return Err(Bad);
                }
                let mut source = old_record(&raw, "hosts", "name", old.get(&object))
                    .unwrap_or_else(|| json!({"ai_allowed":false}));
                source["name"] = json!(name);
                source["user"] = json!(text(row, "loginAccount")?);
                source["host"] = json!(text(row, "address")?);
                source["port"] = json!(data.get("port"));
                source["group"] = json!(
                    relation(row, LinkKind::Group, names)?.unwrap_or_else(|| "default".into())
                );
                source["proxy_id"] = json!(relation(row, LinkKind::Proxy, names)?);
                source["jump_host"] = json!(relation(row, LinkKind::Jump, names)?);
                for key in ["env", "role", "owner"] {
                    source[key] = json!(data.get(key));
                }
                source["tags"] = data.get("tags").cloned().unwrap_or_else(|| json!([]));
                if let Some(key) = link(row, LinkKind::ManagedKey) {
                    if let Some(path) = key_paths.get(&key) {
                        source["key_path"] = json!(path);
                    }
                }
                if source["port"].as_u64() == Some(0) {
                    return Err(Bad);
                }
                let mut physical_epoch = epoch(row)?;
                // Preserve the local disk marker on the same bound connection.
                // A user rename may have advanced it independently of the wire epoch.
                let mark = &source[crate::host_context::identity::MARK_FIELD];
                if mark["connection_id"] == json!(object.id.as_uuid()) {
                    physical_epoch = parse(mark["epoch"].clone())?;
                }
                marks.insert(name.clone(), (object.id.as_uuid(), physical_epoch));
                hosts.push(source);
            }
            _ => {}
        }
    }
    // Retain the target's ordering for existing entries; append new ones.
    for (collection, key, items) in [
        ("hosts", "name", &mut hosts),
        ("proxies", "id", &mut proxies),
    ] {
        let positions: BTreeMap<_, _> = raw[collection]
            .as_array()
            .into_iter()
            .flatten()
            .enumerate()
            .filter_map(|(i, v)| Some((v[key].as_str()?, i)))
            .collect();
        items.sort_by_key(|row| {
            positions
                .get(row[key].as_str().unwrap_or_default())
                .copied()
                .unwrap_or(usize::MAX)
        });
    }
    raw["hosts"] = json!(hosts);
    raw["groups"] = json!(groups);
    raw["proxies"] = json!(proxies);
    raw["schema_version"] = json!(store::CONFIG_SCHEMA_VERSION);
    let (namespace, bindings) =
        portable::stage_dataset_bindings(&mut raw, &marks, restoring).map_err(|_| Bad)?;
    Ok(HostProjection {
        raw,
        bindings,
        namespace,
        key_paths,
    })
}

fn slot(
    row: &Revision,
    namespace: Uuid,
    rows: &Rows,
    names: &Names,
) -> Result<(String, Option<Uuid>)> {
    let obj = row.object;
    let value = match obj.kind {
        ObjectKind::Group | ObjectKind::Playbook | ObjectKind::Snippet => {
            (names[&obj].clone(), None)
        }
        ObjectKind::Proxy => {
            let data = fields(row).ok_or(Bad)?;
            let inc = stable_id(
                "local-proxy",
                &(
                    data.get("protocol"),
                    data.get("address"),
                    data.get("port"),
                    data.get("username"),
                ),
            );
            (names[&obj].clone(), Some(inc))
        }
        ObjectKind::Connection => (
            format!("binding/{namespace}/{}", obj.id.as_uuid()),
            Some(epoch(row)?),
        ),
        ObjectKind::Profile | ObjectKind::Memory => {
            let owner = link(row, LinkKind::Connection).ok_or(Bad)?;
            let mut n = owner.id.as_uuid().to_string();
            if obj.kind == ObjectKind::Memory {
                n.push('/');
                n.push_str(&obj.id.as_uuid().to_string());
            }
            (n, Some(epoch(item(rows, owner)?)?))
        }
        ObjectKind::Preference => ("closeWindowAction".into(), None),
        ObjectKind::BehaviorSetting => {
            let RevisionState::Live {
                payload: ObjectPayload::BehaviorSetting { setting, .. },
                ..
            } = &row.state
            else {
                return Err(Bad);
            };
            use BehaviorSettingKind::*;
            let name = match setting {
                ConnectionRisk => "risk_override",
                ConnectionAi => "ai_allowed",
                ConnectionInit => "init_command",
                PlaybookRisk => "playbook_risk",
                ExecutionLimits => "execution_limits",
                Policy => "policy",
                RiskRules => "risk_rules",
                Anomaly => "anomaly",
                Webhook => "webhook",
            };
            (
                if let Some(owner) =
                    link(row, LinkKind::Connection).or_else(|| link(row, LinkKind::Playbook))
                {
                    format!("{}/{name}", owner.id.as_uuid())
                } else {
                    name.into()
                },
                None,
            )
        }
        _ => return Err(Bad),
    };
    Ok(value)
}

fn memory_entry(row: &Revision) -> Result<Value> {
    let data = fields(row).ok_or(Bad)?;
    let history = data.get("history").and_then(Value::as_array).ok_or(Bad)?;
    let mut revisions = Vec::new();
    let mut seen = BTreeSet::new();
    for raw in history {
        let id: RevisionId = parse(raw["revision"].clone())?;
        if !seen.insert(id) {
            return Err(Bad);
        }
        let content = json!({"title":raw["title"],"body":raw["body"],"category":raw["category"],"tags":raw["tags"]});
        if content["title"]
            .as_str()
            .is_none_or(|s| s.trim().is_empty())
            || content["body"]
                .as_str()
                .is_none_or(|s| s.len() > crate::host_context::MAX_BODY_BYTES)
            || (raw["archived"] == true && raw["pinned"] == true)
        {
            return Err(Bad);
        }
        revisions.push(
            json!({"id":id,"content":content,"archived":raw["archived"],"pinned":raw["pinned"]}),
        );
    }
    let (first, later) = revisions.split_first().ok_or(Bad)?;
    if history.last().ok_or(Bad)?["revision"] != json!(row.revision) {
        return Err(Bad);
    }
    Ok(json!({"id":row.object.id,"first":first,"later":later}))
}

fn contexts(
    root: &Path,
    rows: &Rows,
    order: &[MemoryOrder],
    writes: &mut WriteSet,
    rotate: bool,
    retired: &BTreeSet<ObjectRef>,
    prior: &LocalView,
) -> Result<()> {
    let mut profiles = read(
        root,
        "host_context/profiles.json",
        json!({"profiles":{},"receipts":{}}),
    )?;
    let mut memory = read(
        root,
        "host_context/memory-v1.json",
        json!({"connections":{},"cursor_key":Uuid::new_v4(),"receipts":{}}),
    )?;
    if rotate {
        memory["cursor_key"] = json!(Uuid::new_v4())
    }
    // A tombstone carries no owner reference. Resolve the old owner before
    // replacing a profile or rebuilding the remaining ordered memory entries.
    // Never clear unrelated records, including suspended connections.
    for row in prior
        .objects
        .iter()
        .filter(|r| retired.contains(&r.object) && matches!(r.state, RevisionState::Live { .. }))
    {
        let kind = row.object.kind;
        let owner = match kind {
            ObjectKind::Connection => row.object,
            ObjectKind::Profile | ObjectKind::Memory => {
                link(row, LinkKind::Connection).ok_or(Bad)?
            }
            _ => continue,
        };
        let id = owner.id.as_uuid().to_string();
        if kind != ObjectKind::Memory {
            profiles["profiles"].as_object_mut().ok_or(Bad)?.remove(&id);
        }
        if kind != ObjectKind::Profile {
            memory["connections"]
                .as_object_mut()
                .ok_or(Bad)?
                .remove(&id);
        }
    }
    for row in rows
        .values()
        .filter(|r| r.object.kind == ObjectKind::Profile)
    {
        let owner = link(row, LinkKind::Connection).ok_or(Bad)?;
        let data = fields(row).ok_or(Bad)?;
        let profile: crate::host_context::HostProfileSnapshot = parse(
            json!({"identity":data.get("identity"),"sudo":data.get("sudo"),"su":data.get("su"),"system":data.get("system"),"revision":row.revision}),
        )?;
        profiles["profiles"][owner.id.as_uuid().to_string()] = json!(profile);
    }
    for sequence in order {
        let entries = sequence
            .entry_ids
            .iter()
            .map(|&id| {
                memory_entry(item(
                    rows,
                    ObjectRef {
                        kind: ObjectKind::Memory,
                        id,
                    },
                )?)
            })
            .collect::<Result<Vec<_>>>()?;
        memory["connections"][sequence.connection_id.as_uuid().to_string()] = Value::Array(entries);
    }
    writes.replace("host_context/profiles.json", encode(&profiles)?)?;
    writes.replace("host_context/memory-v1.json", encode(&memory)?)?;
    Ok(())
}

fn credential(row: &Revision) -> Option<(ObjectRef, &CredentialPurpose, MaterialState)> {
    match &row.state {
        RevisionState::Live {
            payload:
                ObjectPayload::Credential {
                    owner,
                    purpose,
                    material_state,
                },
            ..
        } => Some((*owner, purpose, *material_state)),
        _ => None,
    }
}

fn obtain_materials(
    commit: &LocalCommit<'_>,
    capture: &CatalogCandidate,
    values: &Values,
) -> Result<BTreeMap<ObjectRef, SecretMaterial>> {
    let mut materials = BTreeMap::new();
    for (&object, source) in &commit.operations.materials {
        let material = match source {
            MaterialSource::Local(local) => match capture.view.materials.get(local) {
                Some(LocalMaterial::Available(handle)) => values.get(handle),
                _ => None,
            },
            MaterialSource::Remote(_) => commit.materials.get(&object),
        }
        .ok_or(Need)?;
        materials.insert(
            object,
            SecretMaterial {
                object,
                value: material.to_string(),
            },
        );
    }
    Ok(materials)
}

fn key_paths(
    root: &Path,
    rows: &Rows,
    replica: &mut Replica,
    materials: &BTreeMap<ObjectRef, SecretMaterial>,
    writes: &mut WriteSet,
) -> Result<BTreeMap<ObjectRef, PathBuf>> {
    let mut planner = KeyImportPlanner::new_under_lock(root, &replica.keys)?;
    let mut paths = BTreeMap::new();
    for (key, material) in materials
        .iter()
        .filter(|(k, _)| k.kind == ObjectKind::ManagedKey)
    {
        let pass=rows.values().find(|r|matches!(credential(r),Some((owner,CredentialPurpose::PrivateKeyPassphrase{},MaterialState::Present)) if owner==*key))
            .map(|r|Ok((r,materials.get(&r.object).ok_or(Need)?))).transpose()?;
        let prepared = planner.plan_import(item(rows, *key)?, material, pass, None)?;
        prepared.validate_preimage_under_lock(root)?;
        if let Some(result) = prepared.with_new_pair(|path, private, public| {
            let name = path.file_name().and_then(|n| n.to_str()).ok_or(Bad)?;
            writes.replace(format!("keys/{name}"), private.as_bytes().to_vec())?;
            writes.replace(format!("keys/{name}.pub"), public.as_bytes().to_vec())
        }) {
            result?;
        }
        prepared.record_mapping(&mut replica.keys);
        paths.insert(*key, prepared.local_path());
    }
    Ok(paths)
}

fn key_users(rows: &Rows, names: &Names, key: ObjectRef) -> Vec<String> {
    let mut aliases: Vec<_> = rows
        .values()
        .filter(|r| link(r, LinkKind::ManagedKey) == Some(key))
        .filter_map(|r| names.get(&r.object).cloned())
        .collect();
    aliases.sort();
    aliases
}
fn ref_tags(raw: &Value, rows: &Rows, names: &Names, row: &Revision) -> Result<Vec<String>> {
    let (owner, purpose, _) = credential(row).ok_or(Bad)?;
    let mut refs = vec![];
    let mut push = |v: &Value| {
        if let Some(s) = v.as_str().filter(|v| {
            matches!(
                crate::secrets::parse_secret_ref(v),
                Some(crate::secrets::SecretRef::Tagged(_))
            )
        }) {
            refs.push(s.to_owned());
        }
    };
    let host = |name: &String| old_record(raw, "hosts", "name", Some(name)).ok_or(Bad);
    match purpose {
        CredentialPurpose::SshLogin {} => push(&host(names.get(&owner).ok_or(Bad)?)?["password"]),
        CredentialPurpose::Su { .. } => {
            push(&host(names.get(&owner).ok_or(Bad)?)?["su_password"]["credential"]["reference"])
        }
        CredentialPurpose::ProxyPassword {} => {
            push(&old_record(raw, "proxies", "id", names.get(&owner)).ok_or(Bad)?["password"])
        }
        CredentialPurpose::PrivateKeyPassphrase {} => {
            for name in key_users(rows, names, owner) {
                push(&host(&name)?["passphrase"])
            }
        }
    }
    Ok(refs)
}

/// The accepted graph and both sides of the locator mapping are needed
/// together: retiring a proxy uses its old local ID, while clearing or
/// replacing a value uses the newly projected owner.
struct ProjectedOwners<'a> {
    catalog: &'a catalog::CatalogState,
    rows: &'a Rows,
    names: &'a Names,
    old: &'a Names,
}

fn seal(
    root: &Path,
    commit: &LocalCommit<'_>,
    output: &mut HostProjection,
    owners: ProjectedOwners<'_>,
    materials: &BTreeMap<ObjectRef, SecretMaterial>,
    writes: &mut WriteSet,
) -> Result<()> {
    let ProjectedOwners {
        catalog,
        rows,
        names,
        old,
    } = owners;
    let mut bindings = vec![];
    let mut edits = vec![];
    for row in &commit.operations.upsert_objects {
        let Some((owner, purpose, state)) = credential(row) else {
            continue;
        };
        if matches!(state, MaterialState::Missing | MaterialState::LocalOnly) {
            continue;
        }
        let name = || names.get(&owner).cloned().ok_or(Bad);
        let binding = match purpose {
            CredentialPurpose::SshLogin {} => CredentialBinding::login(row.object, owner, name()?),
            CredentialPurpose::Su { target_account } => {
                CredentialBinding::su(row.object, owner, target_account.clone(), name()?)
            }
            CredentialPurpose::ProxyPassword {} => {
                CredentialBinding::proxy(row.object, owner, name()?)
            }
            CredentialPurpose::PrivateKeyPassphrase {} => {
                let users = key_users(rows, names, owner);
                let path = output
                    .key_paths
                    .get(&owner)
                    .cloned()
                    .or_else(|| {
                        let record = old_record(&output.raw, "hosts", "name", users.first())?;
                        Some(PathBuf::from(record["key_path"].as_str()?))
                    })
                    .ok_or(Need)?;
                CredentialBinding::passphrase(row.object, owner, path, users)
            }
        };
        bindings.push(binding);
        let material = materials.get(&row.object);
        let write = if state == MaterialState::Cleared {
            CredentialWrite::Clear
        } else if commit.view.objects.iter().any(|r| {
            r.object == row.object
                && matches!(
                    r.material_state(),
                    Some(MaterialState::Present | MaterialState::Cleared)
                )
        }) {
            CredentialWrite::Replace
        } else {
            CredentialWrite::Fill
        };
        edits.push(CredentialEdit {
            revision: row,
            material,
            write,
        });
    }
    let bytes = raw_hosts(root)?;
    let inventory = CredentialSnapshot::capture_under_locks(
        commit.view.config_space_id,
        commit.operation,
        commit.scope,
        bytes.as_deref(),
        bindings,
    )?;
    let retired_proxies: Vec<_> = commit
        .operations
        .upsert_objects
        .iter()
        .filter(|row| {
            row.object.kind == ObjectKind::Proxy
                && matches!(row.state, RevisionState::Tombstone { .. })
        })
        .filter_map(|row| old.get(&row.object).map(String::as_str))
        .collect();
    let staged = inventory.stage_under_locks(
        commit.view.config_space_id,
        &encode(&output.raw)?,
        &edits,
        commit.operations,
        &retired_proxies,
    )?;
    staged.validate_preimage_under_locks(commit.view.config_space_id)?;
    output.raw = serde_json::from_slice(&staged.hosts).map_err(|_| Bad)?;
    for edit in &edits {
        let (owner, purpose, state) = credential(edit.revision).ok_or(Bad)?;
        let (collection, key) = match purpose {
            CredentialPurpose::SshLogin {} => ("hosts", "name"),
            CredentialPurpose::ProxyPassword {} => ("proxies", "id"),
            _ => continue,
        };
        let name = names.get(&owner).ok_or(Bad)?;
        let row = output.raw[collection]
            .as_array_mut()
            .and_then(|rows| rows.iter_mut().find(|row| row[key] == *name))
            .ok_or(Bad)?;
        let binding = if state == MaterialState::Cleared {
            Some(match purpose {
                CredentialPurpose::SshLogin {} => password_clear::Binding::Login(
                    catalog.connection_binding(owner.id.as_uuid()).ok_or(Need)?,
                ),
                CredentialPurpose::ProxyPassword {} => {
                    let proxy = parse::<ProxyProfile>(row.clone())?;
                    password_clear::Binding::proxy(&proxy).ok_or(Need)?
                }
                _ => return Err(Bad),
            })
        } else {
            None
        };
        password_clear::write(row, binding);
    }
    if let Some(cipher) = staged.ciphertext {
        writes.replace("secrets.enc", cipher)?;
    }
    writes.replace("hosts.json", encode(&output.raw)?)?;
    writes.replace("host_context/bindings.json", output.bindings.clone())?;
    Ok(())
}

// Projection is keyed by UUID. Keep the user's existing definition order
// and append newly received items without reordering unrelated entries.
fn definitions(
    rows: &Rows,
    old_names: &Names,
    scope: &Scope,
    writes: &mut WriteSet,
    changed: &BTreeSet<ObjectKind>,
    root: &Path,
) -> Result<()> {
    let records = |kind| rows.values().filter(move |r| r.object.kind == kind);
    if changed.contains(&ObjectKind::Snippet) {
        let previous: Vec<crate::snippets::Snippet> =
            parse(read(root, "snippets.json", json!([]))?)?;
        let positions: BTreeMap<_, _> = previous
            .iter()
            .enumerate()
            .map(|(i, s)| (s.name.as_str(), i))
            .collect();
        let mut snippets = records(ObjectKind::Snippet)
            .map(|r| {
                crate::snippets::validate_snippet(parse(json!(fields(r).ok_or(Bad)?))?)
                    .map_err(|_| Bad)
            })
            .collect::<Result<Vec<_>>>()?;
        snippets.sort_by_key(|s| {
            positions
                .get(s.name.as_str())
                .copied()
                .unwrap_or(usize::MAX)
        });
        writes.replace("snippets.json", encode(&snippets)?)?;
    }
    if changed.contains(&ObjectKind::Playbook) {
        let previous = match fs::read(root.join("playbooks.toml")) {
            Ok(bytes) => super::settings::playbooks(&bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(_) => return Err(Storage),
        };
        let positions: BTreeMap<_, _> = previous
            .iter()
            .enumerate()
            .map(|(i, b)| (b.name.as_str(), i))
            .collect();
        let mut books = Vec::new();
        for row in records(ObjectKind::Playbook) {
            let mut book: crate::playbook::Playbook = parse(json!(fields(row).ok_or(Bad)?))?;
            book.risk_override = if scope.0.contains(&ObjectKind::BehaviorSetting) {
                None
            } else {
                old_names
                    .get(&row.object)
                    .and_then(|name| positions.get(name.as_str()))
                    .and_then(|i| previous[*i].risk_override.clone())
            };
            for setting in records(ObjectKind::BehaviorSetting) {
                if link(setting, LinkKind::Playbook) == Some(row.object) {
                    if let RevisionState::Live {
                        payload:
                            ObjectPayload::BehaviorSetting {
                                setting: BehaviorSettingKind::PlaybookRisk,
                                fields,
                            },
                        ..
                    } = &setting.state
                    {
                        book.risk_override = parse(fields.get("value").ok_or(Bad)?.clone())?;
                    }
                }
            }
            books.push(crate::playbook::validate_playbook(book).map_err(|_| Bad)?);
        }
        books.sort_by_key(|b| {
            positions
                .get(b.name.as_str())
                .copied()
                .unwrap_or(usize::MAX)
        });
        let data = toml::to_string_pretty(&crate::playbook::PlaybookFile { playbooks: books })
            .map_err(|_| Bad)?;
        super::settings::playbooks(data.as_bytes())?;
        writes.replace("playbooks.toml", data.into_bytes())?;
    }
    if changed.contains(&ObjectKind::Preference) {
        let mut current = read(root, "app_preferences.json", json!({}))?;
        let action = records(ObjectKind::Preference)
            .next()
            .map(|r| text(r, "closeWindowAction"))
            .transpose()?;
        current["closeWindowAction"] = json!(action.unwrap_or_else(|| "minimize_to_tray".into()));
        let data = encode(&current)?;
        super::settings::preference(&data)?;
        writes.replace("app_preferences.json", data)?;
    }
    Ok(())
}

pub(super) fn stage(
    root: &Path,
    writes: &mut WriteSet,
    replica: &mut Replica,
    capture: CatalogCandidate,
    values: Values,
    commit: &LocalCommit<'_>,
) -> Result<()> {
    let ops = commit.operations;
    // A partial inventory deliberately represents hidden credentials as
    // local-only. Keep the last observed revision and tag until this scope
    // can actually inspect the slot again.
    let visible_material = |row: &Revision| {
        commit.scope.0.contains(&row.object.kind)
            && credential(row).is_none_or(|(owner, _, _)| commit.scope.0.contains(&owner.kind))
            && !matches!(
                capture.view.materials.get(&row.object),
                Some(LocalMaterial::LocalOnly | LocalMaterial::Locked | LocalMaterial::Unreadable)
            )
    };
    let mut old = capture.next_state.locators();
    let mut rows: Rows = capture
        .view
        .objects
        .iter()
        .map(|r| (r.object, r.clone()))
        .collect();
    let mut orders: BTreeMap<_, _> = capture
        .view
        .memory_order
        .iter()
        .map(|o| (o.connection_id, o.clone()))
        .collect();
    let mut retired = BTreeSet::new();
    for (from, to) in &ops.associations {
        if let Some(name) = old.remove(from) {
            old.insert(*to, name);
        }
        rows.remove(from);
        retired.insert(*from);
        if from.kind == ObjectKind::Connection {
            orders.remove(&from.id);
        }
    }
    for r in &ops.upsert_objects {
        if !commit.scope.0.contains(&r.object.kind) {
            return Err(ContractError::AccessDenied);
        }
        rows.insert(r.object, r.clone());
    }
    for id in &ops.remove_memory_order {
        orders.remove(id);
    }
    for o in &ops.upsert_memory_order {
        orders.insert(o.connection_id, o.clone());
    }
    let order: Vec<_> = orders.into_values().collect();
    Dataset::validate_graph(&rows.values().cloned().collect::<Vec<_>>(), &order)?;
    replica.catalog = capture.next_state.clone();
    replica.tombstones = rows
        .values()
        .filter(|r| matches!(r.state, RevisionState::Tombstone { .. }))
        .cloned()
        .collect();
    for r in &replica.tombstones {
        retired.insert(r.object);
        rows.remove(&r.object);
    }
    for &obj in &retired {
        replica.catalog.retire(obj);
    }
    let names = local_names(replica, &rows, &old)?;
    let mut changed: BTreeSet<_> = ops.upsert_objects.iter().map(|r| r.object.kind).collect();
    let materials = obtain_materials(commit, &capture, &values)?;
    let business = changed.iter().any(|k| {
        matches!(
            k,
            ObjectKind::Connection
                | ObjectKind::Group
                | ObjectKind::Proxy
                | ObjectKind::ManagedKey
                | ObjectKind::Credential
                | ObjectKind::BehaviorSetting
        )
    });
    let namespace = if business {
        let paths = key_paths(root, &rows, replica, &materials, writes)?;
        let mut output = render_hosts(
            root,
            &rows,
            &names,
            &old,
            paths,
            matches!(
                commit.operation,
                Operation::RestoreMerge | Operation::RestoreReplaceScope
            ),
        )?;
        apply_behavior(
            commit,
            &rows,
            &names,
            &mut output.raw,
            &mut changed,
            writes,
            root,
        )?;
        replica.catalog.record_bindings(&output.bindings)?;
        seal(
            root,
            commit,
            &mut output,
            ProjectedOwners {
                catalog: &replica.catalog,
                rows: &rows,
                names: &names,
                old: &old,
            },
            &materials,
            writes,
        )?;
        for row in rows
            .values()
            .filter(|r| r.object.kind == ObjectKind::Credential && visible_material(r))
        {
            replica
                .markers
                .insert(row.object.id, ref_tags(&output.raw, &rows, &names, row)?);
        }
        output.namespace
    } else {
        Uuid::nil()
    };
    for row in &ops.upsert_objects {
        if retired.contains(&row.object) || row.material_state().is_some() {
            continue;
        }
        let (name, inc) = slot(row, namespace, &rows, &names)?;
        replica.catalog.adopt(row, name, inc);
    }
    // Retained deletion records for snippets and other unrelated objects
    // must not rewrite the profile store or rotate memory search cursors.
    let context_retired = capture.view.objects.iter().any(|r| {
        retired.contains(&r.object)
            && matches!(r.state, RevisionState::Live { .. })
            && matches!(
                r.object.kind,
                ObjectKind::Profile | ObjectKind::Memory | ObjectKind::Connection
            )
    });
    if changed.contains(&ObjectKind::Profile)
        || changed.contains(&ObjectKind::Memory)
        || !ops.upsert_memory_order.is_empty()
        || !ops.remove_memory_order.is_empty()
        || context_retired
    {
        contexts(
            root,
            &rows,
            &order,
            writes,
            !ops.invalidate_memory_cursors.is_empty() || context_retired,
            &retired,
            &capture.view,
        )?;
    }
    definitions(&rows, &old, commit.scope, writes, &changed, root)?;
    replica.catalog.set_orders(order);
    let mut previous = std::mem::take(&mut replica.materials);
    previous.retain(|row| {
        !visible_material(row)
            && !retired.contains(&row.object)
            && credential(row).is_none_or(|(owner, _, _)| !retired.contains(&owner))
    });
    previous.extend(
        rows.into_values()
            .filter(|r| r.material_state().is_some() && visible_material(r)),
    );
    previous.sort_by_key(|r| r.object);
    replica.materials = previous;
    Ok(())
}

fn selector(value: &Value, names: &Names) -> Result<String> {
    if let Some(p) = value.get("pattern").and_then(Value::as_str) {
        return Ok(p.to_owned());
    }
    let target: ObjectRef = parse(value["connection"].clone())?;
    if target.kind != ObjectKind::Connection {
        return Err(Bad);
    }
    names.get(&target).cloned().ok_or(Bad)
}

// Only consume explicitly accepted setting changes. Preserve dormant files,
// web hook endpoints and all unaffected behavior from the destination.
fn apply_behavior(
    commit: &LocalCommit<'_>,
    rows: &Rows,
    names: &Names,
    hosts: &mut Value,
    changed: &mut BTreeSet<ObjectKind>,
    writes: &mut WriteSet,
    root: &Path,
) -> Result<()> {
    for update in commit
        .operations
        .upsert_objects
        .iter()
        .filter(|r| r.object.kind == ObjectKind::BehaviorSetting)
    {
        let deleted = matches!(update.state, RevisionState::Tombstone { .. });
        let row = if deleted {
            commit
                .view
                .objects
                .iter()
                .find(|r| r.object == update.object)
                .ok_or(Bad)?
        } else {
            update
        };
        let RevisionState::Live {
            payload: ObjectPayload::BehaviorSetting { setting, fields },
            ..
        } = &row.state
        else {
            return Err(Bad);
        };
        let mut value = json!(fields);
        use BehaviorSettingKind::*;
        let file = match setting {
            ConnectionRisk | ConnectionAi | ConnectionInit => {
                let owner = link(row, LinkKind::Connection).ok_or(Bad)?;
                let name = text(item(rows, owner)?, "alias")?;
                let object = hosts["hosts"]
                    .as_array_mut()
                    .ok_or(Bad)?
                    .iter_mut()
                    .find(|v| v["name"] == name)
                    .ok_or(Bad)?;
                let field = match setting {
                    ConnectionRisk => "risk_override",
                    ConnectionAi => "ai_allowed",
                    _ => "init_command",
                };
                object[field] = if deleted {
                    if *setting == ConnectionAi {
                        json!(false)
                    } else {
                        Value::Null
                    }
                } else {
                    value.get("value").cloned().ok_or(Bad)?
                };
                continue;
            }
            PlaybookRisk => {
                changed.insert(ObjectKind::Playbook);
                continue;
            }
            Policy => {
                if let Some(policies) = value["approval"]["policies"].as_array_mut() {
                    for policy in policies {
                        if let Some(list) = policy["hosts"].as_array_mut() {
                            for value in list {
                                *value = json!(selector(value, names)?);
                            }
                        }
                    }
                }
                if root.join("policy.json").exists() && !root.join("policy.toml").exists() {
                    "policy.json"
                } else {
                    "policy.toml"
                }
            }
            ExecutionLimits => {
                if let Some(rules) = value["host"].as_array() {
                    let mut indexed = BTreeMap::new();
                    for rule in rules {
                        if indexed
                            .insert(selector(&rule["selector"], names)?, rule["rule"].clone())
                            .is_some()
                        {
                            return Err(Bad);
                        }
                    }
                    value["host"] = json!(indexed);
                }
                "execution_limits.toml"
            }
            Anomaly => "anomaly.toml",
            RiskRules => "risk_rules.toml",
            Webhook => {
                let path = root.join("webhook.toml");
                let mut config: toml::Table =
                    toml::from_str(&fs::read_to_string(path).map_err(|_| Need)?)
                        .map_err(|_| Bad)?;
                if deleted {
                    config.remove("events");
                } else {
                    let events: Vec<String> = parse(value["events"].clone())?;
                    config.insert(
                        "events".into(),
                        toml::Value::Array(events.into_iter().map(toml::Value::String).collect()),
                    );
                }
                writes.replace(
                    "webhook.toml",
                    toml::to_string(&config).map_err(|_| Bad)?.into_bytes(),
                )?;
                continue;
            }
        };
        if deleted {
            writes.remove(file)?;
            continue;
        }
        let bytes = if file.ends_with(".json") {
            encode(&value)?
        } else {
            toml::to_string_pretty(&value)
                .map_err(|_| Bad)?
                .into_bytes()
        };
        super::settings::configuration_setting(file, &bytes, &BTreeMap::new())?;
        writes.replace(file, bytes)?;
    }
    Ok(())
}
