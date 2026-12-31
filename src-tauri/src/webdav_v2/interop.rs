//! G2 handoff check. The devices have different vault keys. No daemon HTTP
//! handlers, cloud account or transaction publisher participate in this test.
use super::{
    catalog::{self, CaptureOptions, CatalogState, MaterialProjection},
    contract::*,
    credentials::{CredentialBinding, CredentialEdit, CredentialSnapshot, CredentialWrite},
    envelope::{decrypt_payload, encrypt_payload},
    managed_keys::{KeyImportPlanner, KeyMappings, KeySnapshot},
    merge::{merge, Associations, MaterialSource, MergeBaseline, MergeInput, Publication},
    remote::{PublicationIntent, Remote},
    settings::PreferenceSupport,
};
use crate::{
    secrets, store,
    types::{AppConfig, HostProfile},
};
use chrono::Utc;
use std::{collections::BTreeMap, fs};
use uuid::Uuid;

#[path = "../../tests/common/webdav_v2.rs"]
#[allow(dead_code)]
mod fixture;

struct Device(store::TestConfigDir);
impl Device {
    fn new() -> Self {
        let root = store::TestConfigDir::new("webdav-v2-interop");
        secrets::set_up_bound_password_test_store();
        Self(root)
    }
}
impl Drop for Device {
    fn drop(&mut self) {
        secrets::clear_bound_password_test_store();
    }
}

fn profile() -> HostProfile {
    HostProfile {
        name: "synthetic".into(),
        host: "192.0.2.80".into(),
        user: Some("fixture".into()),
        ..HostProfile::default()
    }
}

fn protected_key(root: &std::path::Path, passphrase: &str) -> String {
    use russh::keys::{key::safe_rng, ssh_key::LineEnding, Algorithm, PrivateKey};
    let mut rng = safe_rng();
    let key = PrivateKey::random(&mut rng, Algorithm::Ed25519)
        .unwrap()
        .encrypt(&mut rng, passphrase)
        .unwrap();
    let dir = root.join("keys");
    fs::create_dir_all(&dir).unwrap();
    let _keys = store::lock_config_file(".keys.lock").unwrap();
    crate::keys::publish_v2_key_pair_locked(
        &dir,
        "source",
        &key.to_openssh(LineEnding::LF).unwrap(),
        &key.public_key().to_openssh().unwrap(),
    )
    .unwrap();
    dir.join("source").to_str().unwrap().to_owned()
}

fn credential(owner: ObjectRef, purpose: CredentialPurpose) -> Revision {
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
                purpose,
                owner,
                material_state: MaterialState::Present,
            },
            references: vec![],
        },
    }
}

fn observe_source(secret: &str, passphrase: &str, dataset_id: DatasetId) -> EncryptedPayload {
    let device = Device::new();
    let mut host = profile();
    host.password = Some(secret.to_owned());
    host.key_path = Some(protected_key(device.0.path(), passphrase));
    host.passphrase = Some(passphrase.into());
    store::save_config(&AppConfig {
        hosts: vec![host],
        ..AppConfig::default()
    })
    .unwrap();
    let disk = fs::read(device.0.join("hosts.json")).unwrap();
    let generation = serde_json::from_slice::<AppConfig>(&disk)
        .unwrap()
        .secrets_generation;
    let space = ConfigSpaceId::new();
    let options = CaptureOptions {
        root: device.0.path(),
        config_space_id: space,
        dataset_id,
        credential_generation: generation,
        observed_at: Utc::now(),
        preference_support: PreferenceSupport::LocalOnly,
    };
    let mut captured = catalog::capture(options, &CatalogState::empty(space, dataset_id)).unwrap();
    let owner = captured
        .material_owners
        .iter()
        .find(|o| o.object.kind == ObjectKind::Connection)
        .unwrap()
        .object;
    let scope = Scope::default();
    let mut keys = {
        let _hosts = store::lock_config_file_shared(".hosts.lock").unwrap();
        let _keys = store::lock_config_file_shared(".keys.lock").unwrap();
        KeySnapshot::capture_under_locks(
            device.0.path(),
            dataset_id,
            &scope,
            &serde_json::from_slice::<AppConfig>(&disk).unwrap().hosts,
            &BTreeMap::from([(owner, profile().name)]),
            &KeyMappings::default(),
        )
        .unwrap()
    };
    let key = keys.local_key(owner).unwrap();
    let login = credential(owner, CredentialPurpose::SshLogin {});
    let unlock = credential(key, CredentialPurpose::PrivateKeyPassphrase {});
    let (path, borrowers) = keys.passphrase_borrowers(key).unwrap();
    let credentials = CredentialSnapshot::capture(
        space,
        Operation::Sync,
        &scope,
        Some(&disk),
        vec![
            CredentialBinding::login(login.object, owner, profile().name),
            CredentialBinding::passphrase(unlock.object, key, path.to_owned(), borrowers.to_vec()),
        ],
    )
    .unwrap();
    let export = |id| {
        let LocalMaterial::Available(handle) = credentials.material(id) else {
            panic!("missing credential")
        };
        credentials.export(id, handle).unwrap()
    };
    let login_material = export(login.object);
    let unlock_material = export(unlock.object);
    let (mut projection, key_material) = {
        let _keys = store::lock_config_file_shared(".keys.lock").unwrap();
        keys.verify_passphrase_under_lock(key, &unlock, &unlock_material)
            .unwrap();
        let projection = keys.project(&[], Utc::now()).unwrap();
        let LocalMaterial::Available(handle) = projection.materials[&key] else {
            panic!("unverified key")
        };
        (projection, keys.export_under_lock(key, handle).unwrap())
    };
    for row in [login, unlock] {
        projection
            .materials
            .insert(row.object, credentials.material(row.object));
        projection.objects.push(row);
    }
    captured
        .attach_materials(MaterialProjection {
            config_space_id: space,
            local_generation: captured.view.local_generation,
            credential_generation: generation,
            objects: projection.objects,
            materials: projection.materials,
            key_links: projection.key_links,
        })
        .unwrap();
    captured.view.validate().unwrap();
    let metadata = serde_json::to_string(&captured.view.objects).unwrap();
    assert!(
        !metadata.contains(secret)
            && !metadata.contains(passphrase)
            && !metadata.contains("$agent2ssh-secret$")
            && !metadata.contains("PRIVATE KEY")
    );
    let dataset = Dataset {
        schema_version: SCHEMA_VERSION,
        required_features: vec!["portable-material.v1".into(), "object-revisions.v1".into()],
        dataset_id,
        commit: Commit {
            commit_id: CommitId::new(),
            parent_commit_ids: vec![],
            generation: 1,
            operation_id: OperationId::new(),
            created_at: Utc::now(),
        },
        objects: captured.view.objects,
        memory_order: captured.view.memory_order,
    };
    let payload = EncryptedPayload {
        package_kind: PackageKind::SyncHead {},
        dataset,
        materials: vec![key_material, unlock_material, login_material],
    };
    payload.validate().unwrap();
    payload
}

fn stage_on_empty_peer(payload: EncryptedPayload, secret: &str, passphrase: &str) {
    let device = Device::new();
    let space = ConfigSpaceId::new();
    let local = LocalView {
        config_space_id: space,
        local_generation: 0,
        credential_generation: 0,
        objects: vec![],
        memory_order: vec![],
        materials: BTreeMap::new(),
    };
    let scope = Scope::default();
    let result = merge(MergeInput {
        base: &MergeBaseline::empty(payload.dataset.dataset_id),
        local: &local,
        remote: &payload.dataset,
        scope: &scope,
        associations: &Associations::default(),
        material_evidence: &BTreeMap::new(),
        decisions: &[],
        publication: Publication {
            commit_id: CommitId::new(),
            operation_id: OperationId::new(),
            created_at: Utc::now(),
        },
    })
    .unwrap();
    assert!(result.conflicts.is_empty() && result.candidate_remote.is_none());
    let rows = &result.local_operations.upsert_objects;
    let login = rows
        .iter()
        .find(|r| {
            matches!(
                &r.state,
                RevisionState::Live {
                    payload: ObjectPayload::Credential {
                        purpose: CredentialPurpose::SshLogin {},
                        ..
                    },
                    ..
                }
            )
        })
        .unwrap();
    let unlock = rows
        .iter()
        .find(|r| {
            matches!(
                &r.state,
                RevisionState::Live {
                    payload: ObjectPayload::Credential {
                        purpose: CredentialPurpose::PrivateKeyPassphrase {},
                        ..
                    },
                    ..
                }
            )
        })
        .unwrap();
    let key = rows
        .iter()
        .find(|r| r.object.kind == ObjectKind::ManagedKey)
        .unwrap();
    let owner = rows
        .iter()
        .find(|r| r.object.kind == ObjectKind::Connection)
        .unwrap()
        .object;
    let incoming = |row: &Revision| {
        assert_eq!(
            result.local_operations.materials.get(&row.object),
            Some(&MaterialSource::Remote(row.object))
        );
        payload
            .materials
            .iter()
            .find(|m| m.object == row.object)
            .unwrap()
    };
    let k = {
        let _keys = store::lock_config_file_shared(".keys.lock").unwrap();
        let mut planner =
            KeyImportPlanner::new_under_lock(device.0.path(), &KeyMappings::default()).unwrap();
        planner
            .plan_import(
                key,
                incoming(key),
                Some((unlock, incoming(unlock))),
                Some("destination"),
            )
            .unwrap()
    };
    assert!(!k.local_path().exists());
    let target = CredentialSnapshot::capture(
        space,
        Operation::Join,
        &scope,
        None,
        vec![
            CredentialBinding::login(login.object, owner, profile().name),
            CredentialBinding::passphrase(
                unlock.object,
                key.object,
                k.local_path(),
                vec![profile().name],
            ),
        ],
    )
    .unwrap();
    let mut host = profile();
    host.key_path = Some(k.local_path().to_str().unwrap().to_owned());
    let blank = serde_json::to_vec(&AppConfig {
        hosts: vec![host],
        ..AppConfig::default()
    })
    .unwrap();
    let saved = fs::read(device.0.join("secrets.enc")).unwrap();
    let edits = [login, unlock].map(|row| CredentialEdit {
        revision: row,
        material: Some(incoming(row)),
        write: CredentialWrite::Fill,
    });
    let staged = target.stage(space, &blank, &edits).unwrap();
    let host = &serde_json::from_slice::<AppConfig>(&staged.hosts)
        .unwrap()
        .hosts[0];
    let reference = host.password.as_deref().unwrap();
    assert!(matches!(
        secrets::parse_secret_ref(reference),
        Some(secrets::SecretRef::Tagged(_))
    ));
    let vault = secrets::PortableSecretStore::open(staged.ciphertext.as_deref().unwrap()).unwrap();
    let value = vault
        .read(
            &secrets::PortableSecretSlot::Login(host.name.clone()),
            reference,
            staged.generation,
        )
        .unwrap();
    assert!(value.as_str() == secret);
    let key_password = vault
        .read(
            &secrets::PortableSecretSlot::Passphrase(host.name.clone()),
            host.passphrase.as_deref().unwrap(),
            staged.generation,
        )
        .unwrap();
    assert!(key_password.as_str() == passphrase);
    assert!(!k.local_path().exists());
    assert!(!device.0.join("hosts.json").exists());
    assert!(fs::read(device.0.join("secrets.enc")).unwrap() == saved);
}

#[tokio::test]
async fn two_independent_stores_exchange_credentials_over_loopback_without_local_publication() {
    let secret = Uuid::new_v4().to_string();
    let id = DatasetId::new();
    let password = Uuid::new_v4();
    let passphrase = Uuid::new_v4().to_string();
    let original = observe_source(&secret, &passphrase, id);
    let encrypted = encrypt_payload(password.as_bytes(), &original).unwrap();
    assert!(!encrypted
        .windows(secret.len())
        .any(|w| w == secret.as_bytes()));
    let verify = super::envelope::verifier(password.as_bytes());
    let dav = fixture::Dav::start(fixture::Behavior::default()).await;
    let target = dav.target();
    let bind = || {
        Remote::bind(
            &target,
            &target,
            ConfigSpaceId::new(),
            None,
            std::time::Duration::from_secs(5),
        )
        .unwrap()
    };
    let sender = bind();
    let sent = original.dataset.commit.operation_id;
    let prepared = sender
        .prepare_publication(
            sent,
            PublicationIntent::Head(RemoteHead::NewTarget),
            encrypted,
            &verify,
        )
        .unwrap();
    let attempt = prepared.record().clone();
    let proof = sender.publish(prepared, &verify).await.unwrap();
    assert_eq!(
        proof,
        RemoteProgress::VerifiedHead {
            commit_id: original.dataset.commit.commit_id
        }
    );
    assert_eq!(
        sender
            .query_publication(sent, &attempt, &verify)
            .await
            .unwrap(),
        proof
    );
    // A different local configuration must read the remote content itself.
    let received = bind().read_head(Some(id), &verify).await.unwrap().unwrap();
    assert_eq!(dav.head_puts(), 1);
    let payload = decrypt_payload(
        password.as_bytes(),
        &received.bytes,
        PackageKind::SyncHead {},
        Some(id),
    )
    .unwrap();
    assert!(original.dataset == payload.dataset);
    drop(original);
    stage_on_empty_peer(payload, &secret, &passphrase);
}
