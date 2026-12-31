use super::*;
use crate::{
    backup_crypto, secrets,
    store::{self, TestConfigDir},
    types::{AppConfig, HostProfile},
    webdav_sync::{manifest, portable_config_digest},
    webdav_v2::{
        identity::fields,
        merge::{Associations, MergeBaseline, MergeInput, Publication},
        restore,
    },
};
use chrono::TimeZone;
use serde_json::json;
use std::fs;
use uuid::Uuid;

const PASSWORD: &str = "fixture sync phrase";
const LOGIN: &str = "fixture login material";

fn time() -> DateTime<Utc> {
    Utc.with_ymd_and_hms(2026, 12, 31, 1, 2, 3).unwrap()
}

fn desktop(files: &[(&str, &[u8])]) -> Vec<u8> {
    let files: Vec<_> = files.iter().map(|(path, bytes)| {
        json!({"path":path,"bytes":bytes.len(),"content":str::from_utf8(bytes).unwrap()})
    }).collect();
    let raw = serde_json::to_vec(&json!({"version":1,"exportedAt":time(),"files":files})).unwrap();
    backup_crypto::encrypt_backup(PASSWORD.as_bytes(), &raw).unwrap()
}

fn cli(
    version: u32,
    files: &[(&str, &[u8])],
    encryption: bool,
) -> (Vec<u8>, BTreeMap<String, Vec<u8>>) {
    let sync_id = Uuid::new_v4().to_string();
    let prefix = if version == 1 {
        "files/".to_owned()
    } else {
        format!("versions/{sync_id}-")
    };
    let supplied = files
        .iter()
        .map(|(path, bytes)| {
            let data = if encryption {
                backup_crypto::encrypt_backup(PASSWORD.as_bytes(), bytes).unwrap()
            } else {
                bytes.to_vec()
            };
            (format!("{prefix}{path}"), data)
        })
        .collect();
    let files = manifest(
        &files
            .iter()
            .map(|(path, bytes)| (path.to_string(), bytes.to_vec()))
            .collect::<Vec<_>>(),
    );
    let raw = serde_json::to_vec(&json!({
        "schema_version": version,
        "global_version": 2,
        "sync_id": sync_id,
        "updated_at": time(),
        "app_version": "redacted",
        "direction": "push",
        "digest": portable_config_digest(&files),
        "files": files,
        "object_prefix": (version == 2).then_some(prefix)
    }))
    .unwrap();
    (raw, supplied)
}

struct Device(TestConfigDir);
impl Device {
    fn new(label: &str) -> Self {
        let dir = TestConfigDir::new(label);
        secrets::set_up_bound_password_test_store();
        Self(dir)
    }
}
impl Drop for Device {
    fn drop(&mut self) {
        secrets::clear_bound_password_test_store();
    }
}

fn copied_hosts(account: &str, password: &str, path: &Path) -> Vec<u8> {
    store::save_config(&AppConfig {
        hosts: vec![HostProfile {
            name: "shared-alias".into(),
            host: "192.0.2.22".into(),
            user: Some(account.into()),
            password: Some(password.into()),
            ..HostProfile::default()
        }],
        ..AppConfig::default()
    })
    .unwrap();
    fs::read(path.join("hosts.json")).unwrap()
}

fn credential_state(payload: &EncryptedPayload) -> MaterialState {
    payload
        .dataset
        .objects
        .iter()
        .find_map(|row| {
            (row.object.kind == ObjectKind::Credential).then(|| row.material_state().unwrap())
        })
        .unwrap()
}

#[test]
fn both_formats_preserve_tags_at_source_and_treat_an_independent_same_value_as_missing() {
    let scope = Scope::default();
    let space = ConfigSpaceId::new();
    let dataset = DatasetId::new();
    let accounts = BTreeMap::new();
    let options = || {
        LegacyOptions::archive_only(
            space,
            dataset,
            &scope,
            &accounts,
            PreferenceSupport::LocalOnly,
        )
    };
    let backup = BackupId::new();
    let desktop_package;
    let marker;
    let objects;
    let original;
    let source_vault;
    {
        let source = Device::new("wdv11-original");
        original = copied_hosts("alice", LOGIN, &source.0);
        source_vault = fs::read(source.0.join(secrets::SECRETS_FILE)).unwrap();
        desktop_package = desktop(&[("hosts.json", &original)]);
        (marker, objects) = cli(1, &[("hosts.json", &original)], false);
        let vault = PortableSecretStore::open(&source_vault).unwrap();
        let local = Snapshot::capture().unwrap();
        let _hosts = store::lock_config_file_shared(".hosts.lock").unwrap();
        let _vault = store::lock_config_file_shared(".secrets.lock").unwrap();
        let mut projected = Vec::new();
        for input in [
            LegacyInput::Desktop {
                package: &desktop_package,
                password: PASSWORD,
            },
            LegacyInput::Cli {
                marker: &marker,
                objects: &objects,
                password: None,
            },
        ] {
            let candidate = prepare(
                input,
                LegacyOptions {
                    source: Some(LegacySource {
                        hosts: &original,
                        vault: Some(&vault),
                        key_root: None,
                    }),
                    ..options()
                },
            )
            .unwrap();
            assert!(
                !serde_json::to_string(&candidate.compare_with(&local).unwrap())
                    .unwrap()
                    .contains(LOGIN)
            );
            let payload = candidate.into_backup(backup).unwrap();
            assert_eq!(credential_state(&payload), MaterialState::Present);
            assert_eq!(payload.materials.len(), 1);
            assert!(payload.materials[0].value == LOGIN);
            let metadata = serde_json::to_string(&payload.dataset).unwrap();
            assert!(!metadata.contains(LOGIN));
            assert!(!metadata.contains("$agent2ssh-secret$"));
            projected.push(payload.dataset.objects);
        }
        assert!(
            projected[0] == projected[1],
            "desktop and CLI give identical revisions"
        );
        assert_eq!(fs::read(source.0.join("hosts.json")).unwrap(), original);
        assert_eq!(
            fs::read(source.0.join(secrets::SECRETS_FILE)).unwrap(),
            source_vault
        );
    }

    let target = Device::new("wdv11-independent");
    let independent = copied_hosts("alice", LOGIN, &target.0);
    assert_ne!(original, independent);
    let target_vault = fs::read(target.0.join(secrets::SECRETS_FILE)).unwrap();
    let vault = PortableSecretStore::open(&target_vault).unwrap();
    for source in [
        None,
        Some(LegacySource {
            hosts: &original,
            vault: Some(&vault),
            key_root: None,
        }),
        Some(LegacySource {
            hosts: &independent,
            vault: Some(&vault),
            key_root: None,
        }),
    ] {
        let result = prepare(
            LegacyInput::Desktop {
                package: &desktop_package,
                password: PASSWORD,
            },
            LegacyOptions {
                source,
                ..options()
            },
        )
        .unwrap()
        .into_backup(backup)
        .unwrap();
        assert_eq!(credential_state(&result), MaterialState::Missing);
        assert!(result.materials.is_empty());
    }
    let legacy_cli = prepare(
        LegacyInput::Cli {
            marker: &marker,
            objects: &objects,
            password: None,
        },
        options(),
    )
    .unwrap()
    .into_backup(backup)
    .unwrap();
    assert_eq!(credential_state(&legacy_cli), MaterialState::Missing);
    assert_eq!(fs::read(target.0.join("hosts.json")).unwrap(), independent);
    assert_eq!(
        fs::read(target.0.join(secrets::SECRETS_FILE)).unwrap(),
        target_vault
    );
}

#[test]
fn immutable_cli_versions_validate_all_portable_members_before_projection() {
    let hosts = br#"{"hosts":[{"name":"one","host":"192.0.2.1","user":"alice"}]}"#;
    let setting = b"[limits]\nmax = 1";
    let (marker, mut files) = cli(
        2,
        &[("hosts.json", hosts), ("risk_rules.toml", setting)],
        true,
    );
    let paths = cli_object_paths(&marker).unwrap();
    assert_eq!(paths.len(), 2);
    assert!(paths.iter().all(|path| path.starts_with("versions/")));
    let decoded = HistoricalMarker::decode(&marker).unwrap();
    assert!(matches!(
        decoded.read(&files, Some("incorrect")),
        Err(Error::AuthenticationFailed)
    ));
    assert!(decoded.read(&files, Some(PASSWORD)).is_ok());
    let policy_object = paths
        .iter()
        .find(|path| path.ends_with("risk_rules.toml"))
        .unwrap();
    let original = files.remove(policy_object).unwrap();
    assert!(matches!(
        decoded.read(&files, Some(PASSWORD)),
        Err(Error::InvalidPackage)
    ));
    let (newer_marker, newer) = cli(2, &[("risk_rules.toml", b"[limits]\nmax = 2")], true);
    let newer_path = cli_object_paths(&newer_marker).unwrap().pop().unwrap();
    files.insert(policy_object.clone(), newer[&newer_path].clone());
    assert!(matches!(
        decoded.read(&files, Some(PASSWORD)),
        Err(Error::InvalidPackage)
    ));
    files.insert(policy_object.clone(), original);
    let mut modified: Value = serde_json::from_slice(&marker).unwrap();
    modified["object_prefix"] = json!("versions/wrong/");
    assert!(matches!(
        cli_object_paths(&serde_json::to_vec(&modified).unwrap()),
        Err(Error::InvalidPackage)
    ));
    assert!(matches!(
        cli_object_paths(ENVELOPE_MAGIC),
        Err(Error::UnsupportedSchema)
    ));
    assert!(matches!(
        Snapshot::decode_history(PASSWORD, ENVELOPE_MAGIC),
        Err(Error::UnsupportedSchema)
    ));
    assert!(matches!(
        Snapshot::decode_history("incorrect", &desktop(&[("hosts.json", hosts)])),
        Err(Error::AuthenticationFailed)
    ));
    assert!(backup_crypto::decrypt_backup(PASSWORD.as_bytes(), ENVELOPE_MAGIC).is_err());
}

#[test]
fn accounts_and_paths_cannot_be_inferred_from_the_destination() {
    let hosts = br#"{"hosts":[
        {"name":"defaults","host":"192.0.2.7","password":"plaintext-marker"},
        {"name":"jumped","host":"192.0.2.8","user":"fixed","jump_host":"defaults"},
        {"name":"outside-key","host":"192.0.2.9","user":"fixed","key_path":"/untrusted/private"}]}"#;
    let (marker, objects) = cli(1, &[("hosts.json", hosts)], false);
    let input = || LegacyInput::Cli {
        marker: &marker,
        objects: &objects,
        password: None,
    };
    let scope = Scope::default();
    let empty = BTreeMap::new();
    let defaults = LegacyOptions::archive_only(
        ConfigSpaceId::new(),
        DatasetId::new(),
        &scope,
        &empty,
        PreferenceSupport::LocalOnly,
    );
    let candidate = prepare(input(), LegacyOptions { ..defaults }).unwrap();
    assert_eq!(candidate.needs_accounts, ["defaults"]);
    assert_eq!(
        candidate
            .catalog
            .view
            .objects
            .iter()
            .filter(|row| row.object.kind == ObjectKind::Connection)
            .count(),
        1
    );
    let answers = BTreeMap::from([("defaults".into(), "confirmed".into())]);
    let resolved = prepare(
        input(),
        LegacyOptions {
            accounts: &answers,
            ..defaults
        },
    )
    .unwrap()
    .into_backup(BackupId::new())
    .unwrap();
    assert!(resolved.dataset.objects.iter().any(|row| fields(row)
        .and_then(|fields| fields.get("loginAccount"))
        .and_then(Value::as_str)
        == Some("confirmed")));
    assert!(resolved.materials.is_empty());
    let content = serde_json::to_string(&resolved.dataset).unwrap();
    assert!(!content.contains("plaintext-marker"));
    assert!(!content.contains("/untrusted/private"));
    assert!(resolved
        .dataset
        .objects
        .iter()
        .any(|row| row.object.kind == ObjectKind::ManagedKey
            && row.material_state() == Some(MaterialState::Missing)));
}

#[test]
fn restores_keep_same_name_different_account_and_only_offer_selected_deletions() {
    let archived = br#"{"hosts":[
        {"name":"same","host":"192.0.2.44","user":"alice"},
        {"name":"remote-only","host":"192.0.2.45","user":"remote"}]}"#;
    let live = br#"{"hosts":[
        {"name":"same","host":"192.0.2.44","user":"amy"},
        {"name":"local-only","host":"192.0.2.46","user":"local"}],
        "groups":[{"id":"default","name":"Default"}, {"id":"keep","name":"Keep"}]}"#;
    let target = TestConfigDir::new("wdv11-restore-target");
    fs::write(target.join("hosts.json"), live).unwrap();
    let (marker, objects) = cli(1, &[("hosts.json", archived)], false);
    let scope = Scope(vec![ObjectKind::Connection, ObjectKind::Group]);
    let accounts = BTreeMap::new();
    let dataset = DatasetId::new();
    let space = ConfigSpaceId::new();
    let payload = prepare(
        LegacyInput::Cli {
            marker: &marker,
            objects: &objects,
            password: None,
        },
        LegacyOptions::archive_only(
            ConfigSpaceId::new(),
            dataset,
            &scope,
            &accounts,
            PreferenceSupport::LocalOnly,
        ),
    )
    .unwrap()
    .into_backup(BackupId::new())
    .unwrap();
    let local = catalog::capture(
        CaptureOptions {
            root: target.path(),
            config_space_id: space,
            dataset_id: dataset,
            credential_generation: 0,
            observed_at: time(),
            preference_support: PreferenceSupport::LocalOnly,
        },
        &CatalogState::empty(space, dataset),
    )
    .unwrap();
    let local_only = local
        .view
        .objects
        .iter()
        .find(|row| {
            row.object.kind == ObjectKind::Group
                && fields(row)
                    .and_then(|fields| fields.get("name"))
                    .and_then(Value::as_str)
                    == Some("Keep")
        })
        .unwrap()
        .object;
    let common = MergeBaseline::empty(dataset);
    let publication = Publication {
        commit_id: CommitId::new(),
        operation_id: OperationId::new(),
        created_at: time(),
    };
    let associations = Associations::default();
    let evidence = BTreeMap::new();
    let plan = |operation, decisions| {
        restore::plan(
            operation,
            MergeInput {
                base: &common,
                local: &local.view,
                remote: &payload.dataset,
                scope: &scope,
                associations: &associations,
                material_evidence: &evidence,
                decisions,
                publication,
            },
        )
        .unwrap()
    };
    let merge = plan(Operation::RestoreMerge, &[]);
    assert!(merge.candidate_remote.is_none());
    assert!(merge.next_baseline == common);
    assert_eq!(merge.changes.deletions, 0);
    assert!(merge
        .conflicts
        .iter()
        .any(|conflict| conflict.reason == ConflictReason::NameCollision));
    assert!(merge
        .local_operations
        .upsert_objects
        .iter()
        .any(|row| fields(row)
            .and_then(|fields| fields.get("alias"))
            .and_then(Value::as_str)
            == Some("remote-only")));
    let replace = plan(Operation::RestoreReplaceScope, &[]);
    let deletion = replace
        .conflicts
        .iter()
        .find(|conflict| {
            conflict.reason == ConflictReason::DeleteVersusEdit && conflict.object == local_only
        })
        .unwrap();
    assert_eq!(deletion.object, local_only);
    let answer = [Decision {
        conflict_id: deletion.conflict_id,
        choice: DecisionChoice::UseRemote {},
    }];
    let accepted = plan(Operation::RestoreReplaceScope, &answer);
    assert_eq!(accepted.changes.deletions, 1);
    assert!(accepted.local_operations.upsert_objects.iter().any(
        |row| row.object == local_only && matches!(row.state, RevisionState::Tombstone { .. })
    ));
    assert!(accepted
        .local_operations
        .upsert_objects
        .iter()
        .all(|row| matches!(row.object.kind, ObjectKind::Connection | ObjectKind::Group)));
    assert_eq!(fs::read(target.join("hosts.json")).unwrap(), live);
}

#[test]
fn validated_v1_context_keeps_profile_and_memory_revision_order() {
    use crate::host_context::{
        identity::initialize, profile::LocalProfiles, PrivilegePatch, PrivilegeState,
        ProfileChange, ProfileStore,
    };
    let dir = TestConfigDir::new("wdv11-context");
    let hosts = br#"{"hosts":[{"name":"context","host":"192.0.2.87","user":"alice"}]}"#;
    fs::write(dir.join("hosts.json"), hosts).unwrap();
    initialize().unwrap();
    let profiles = LocalProfiles::default();
    let binding = profiles.target("context").unwrap();
    let profile = profiles
        .merge_profile(
            &binding,
            ProfileChange::Manual(PrivilegePatch {
                sudo: Some(PrivilegeState::Available),
                su: None,
            }),
        )
        .unwrap();
    let connection = binding.connection.connection_id.to_string();
    let entries = [Uuid::new_v4(), Uuid::new_v4()];
    let revisions = [Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4()];
    let revision = |id, title| {
        json!({
            "id":id, "content":{"title":title,"body":"body","category":null,"tags":[]},
            "pinned":false,"archived":false
        })
    };
    fs::write(dir.join("host_context/memory-v1.json"), serde_json::to_vec(&json!({
        "cursor_key": Uuid::new_v4(),
        "connections": { (connection): [
            {"id":entries[0],"first":revision(revisions[0], "first"),"later":[revision(revisions[1],"edited")]},
            {"id":entries[1],"first":revision(revisions[2], "second"),"later":[]}
        ]},
        "receipts": {}
    })).unwrap()).unwrap();
    let snapshot = Snapshot::capture().unwrap();
    let files = snapshot.files().collect::<Vec<_>>();
    assert!(files.iter().any(|(path, _)| *path == portable::FILE));
    let package = desktop(&files);
    let scope = Scope::default();
    let accounts = BTreeMap::new();
    let payload = prepare(
        LegacyInput::Desktop {
            package: &package,
            password: PASSWORD,
        },
        LegacyOptions::archive_only(
            ConfigSpaceId::new(),
            DatasetId::new(),
            &scope,
            &accounts,
            PreferenceSupport::LocalOnly,
        ),
    )
    .unwrap()
    .into_backup(BackupId::new())
    .unwrap();
    let projected = payload
        .dataset
        .objects
        .iter()
        .find(|row| row.object.kind == ObjectKind::Profile)
        .unwrap();
    assert_eq!(projected.revision.as_uuid().to_string(), profile.revision);
    let order = &payload.dataset.memory_order[0];
    assert_eq!(
        order
            .entry_ids
            .iter()
            .map(|id| id.as_uuid())
            .collect::<Vec<_>>(),
        entries
    );
    let edited = payload
        .dataset
        .objects
        .iter()
        .find(|row| row.object.id.as_uuid() == entries[0])
        .unwrap();
    assert_eq!(edited.revision.as_uuid(), revisions[1]);
    assert_eq!(edited.parent_revisions[0].as_uuid(), revisions[0]);

    let invalid_hosts = String::from_utf8(fs::read(dir.join("hosts.json")).unwrap())
        .unwrap()
        .replace("alice", "another-account");
    let tampered_files = files
        .iter()
        .map(|(name, bytes)| {
            (
                *name,
                if *name == "hosts.json" {
                    invalid_hosts.as_bytes()
                } else {
                    *bytes
                },
            )
        })
        .collect::<Vec<_>>();
    let unpaired = desktop(&tampered_files);
    assert!(matches!(
        prepare(
            LegacyInput::Desktop {
                package: &unpaired,
                password: PASSWORD
            },
            LegacyOptions::archive_only(
                ConfigSpaceId::new(),
                DatasetId::new(),
                &scope,
                &accounts,
                PreferenceSupport::LocalOnly
            ),
        ),
        Err(Error::InvalidPackage)
    ));
}

#[test]
fn original_managed_key_proxy_and_su_are_translated_to_distinct_slots() {
    use crate::{
        store::host_privilege::{SuChange, SuEdit},
        types::{ProxyProfile, ProxyProtocol},
    };
    use russh::keys::{key::safe_rng, ssh_key::LineEnding, Algorithm, PrivateKey};
    let device = Device::new("wdv11-material");
    let mut rng = safe_rng();
    let secret = "fixture key passphrase";
    let key = PrivateKey::random(&mut rng, Algorithm::Ed25519)
        .unwrap()
        .encrypt(&mut rng, secret)
        .unwrap();
    let keys = device.0.join("keys");
    fs::create_dir(&keys).unwrap();
    {
        let _keys = store::lock_config_file(".keys.lock").unwrap();
        crate::keys::publish_v2_key_pair_locked(
            &keys,
            "checked",
            &key.to_openssh(LineEnding::LF).unwrap(),
            &key.public_key().to_openssh().unwrap(),
        )
        .unwrap();
    }
    let host = HostProfile {
        name: "material".into(),
        host: "192.0.2.100".into(),
        user: Some("alice".into()),
        password: Some(LOGIN.into()),
        key_path: Some(keys.join("checked").to_str().unwrap().to_owned()),
        passphrase: Some(secret.into()),
        proxy_id: Some("p".into()),
        ..HostProfile::default()
    };
    {
        let _guard = store::store_write_lock().unwrap();
        store::save_config_with_su_unlocked(
            &AppConfig {
                hosts: vec![host],
                proxies: vec![ProxyProfile {
                    id: "p".into(),
                    name: "p".into(),
                    protocol: ProxyProtocol::Socks5,
                    host: "192.0.2.101".into(),
                    port: 1080,
                    username: Some("proxy-user".into()),
                    password: Some("fixture proxy password".into()),
                }],
                ..AppConfig::default()
            },
            SuEdit {
                original_name: None,
                name: "material",
                change: SuChange::Replace("fixture privilege password"),
            },
        )
        .unwrap();
    }
    let hosts = fs::read(device.0.join("hosts.json")).unwrap();
    let bytes = fs::read(device.0.join(secrets::SECRETS_FILE)).unwrap();
    let (marker, objects) = cli(1, &[("hosts.json", &hosts)], false);
    let scope = Scope::default();
    let accounts = BTreeMap::new();
    let vault = PortableSecretStore::open(&bytes).unwrap();
    let _hosts = store::lock_config_file_shared(".hosts.lock").unwrap();
    let _keys = store::lock_config_file_shared(".keys.lock").unwrap();
    let _vault = store::lock_config_file_shared(".secrets.lock").unwrap();
    let payload = prepare(
        LegacyInput::Cli {
            marker: &marker,
            objects: &objects,
            password: None,
        },
        LegacyOptions {
            source: Some(LegacySource {
                hosts: &hosts,
                vault: Some(&vault),
                key_root: Some(device.0.path()),
            }),
            ..LegacyOptions::archive_only(
                ConfigSpaceId::new(),
                DatasetId::new(),
                &scope,
                &accounts,
                PreferenceSupport::LocalOnly,
            )
        },
    )
    .unwrap()
    .into_backup(BackupId::new())
    .unwrap();
    for (purpose, expected) in [
        (CredentialPurpose::SshLogin {}, LOGIN),
        (
            CredentialPurpose::Su {
                target_account: "root".into(),
            },
            "fixture privilege password",
        ),
        (
            CredentialPurpose::ProxyPassword {},
            "fixture proxy password",
        ),
        (CredentialPurpose::PrivateKeyPassphrase {}, secret),
    ] {
        let row = payload.dataset.objects.iter().find(|row| matches!(
            &row.state, RevisionState::Live { payload: ObjectPayload::Credential { purpose: kind, .. }, .. } if *kind == purpose
        )).unwrap();
        assert!(payload
            .materials
            .iter()
            .any(|material| material.object == row.object && material.value == expected));
    }
    let managed = payload
        .dataset
        .objects
        .iter()
        .find(|row| row.object.kind == ObjectKind::ManagedKey)
        .unwrap();
    assert_eq!(managed.material_state(), Some(MaterialState::Present));
    assert!(payload
        .materials
        .iter()
        .any(|material| material.object == managed.object));
    assert!(!serde_json::to_string(&payload.dataset)
        .unwrap()
        .contains(keys.to_str().unwrap()));
    assert_eq!(fs::read(device.0.join("hosts.json")).unwrap(), hosts);
    assert_eq!(
        fs::read(device.0.join(secrets::SECRETS_FILE)).unwrap(),
        bytes
    );
}
