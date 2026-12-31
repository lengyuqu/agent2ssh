//! G2 handoff check. The devices have different vault keys. No daemon HTTP
//! handlers, cloud account or transaction publisher participate in this test.
use super::{
    catalog::{self, CaptureOptions, CatalogState, MaterialProjection},
    contract::*,
    credentials::{CredentialBinding, CredentialEdit, CredentialSnapshot, CredentialWrite},
    envelope::{decrypt_payload, encrypt_payload},
    merge::{merge, Associations, MaterialSource, MergeBaseline, MergeInput, Publication},
    settings::PreferenceSupport,
};
use crate::{
    secrets, store,
    types::{AppConfig, HostProfile},
};
use chrono::Utc;
use std::{collections::BTreeMap, fs};
use uuid::Uuid;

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

fn observe_source(secret: &str, dataset_id: DatasetId) -> EncryptedPayload {
    let device = Device::new();
    let mut host = profile();
    host.password = Some(secret.to_owned());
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
    let object = ObjectRef {
        kind: ObjectKind::Credential,
        id: ObjectId::new(),
    };
    let credentials = CredentialSnapshot::capture(
        space,
        Operation::Sync,
        &Scope::default(),
        Some(&disk),
        vec![CredentialBinding::login(object, owner, profile().name)],
    )
    .unwrap();
    let material = credentials.material(object);
    let LocalMaterial::Available(handle) = material else {
        panic!("login must be usable")
    };
    let row = Revision {
        object,
        revision: RevisionId::new(),
        parent_revisions: vec![],
        updated_at: Utc::now(),
        state: RevisionState::Live {
            payload: ObjectPayload::Credential {
                purpose: CredentialPurpose::SshLogin {},
                owner,
                material_state: MaterialState::Present,
            },
            references: vec![],
        },
    };
    captured
        .attach_materials(MaterialProjection {
            config_space_id: space,
            local_generation: captured.view.local_generation,
            credential_generation: generation,
            objects: vec![row],
            materials: BTreeMap::from([(object, material)]),
            key_links: BTreeMap::new(),
        })
        .unwrap();
    captured.view.validate().unwrap();
    let metadata = serde_json::to_string(&captured.view.objects).unwrap();
    assert!(!metadata.contains(secret) && !metadata.contains("$agent2ssh-secret$"));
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
        materials: vec![credentials.export(object, handle).unwrap()],
    };
    payload.validate().unwrap();
    payload
}

fn stage_on_empty_peer(payload: EncryptedPayload, secret: &str) {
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
    let credential = result
        .local_operations
        .upsert_objects
        .iter()
        .find(|r| r.object.kind == ObjectKind::Credential)
        .unwrap();
    let RevisionState::Live {
        payload: ObjectPayload::Credential { owner, .. },
        ..
    } = &credential.state
    else {
        panic!("credential")
    };
    assert_eq!(
        result.local_operations.materials.get(&credential.object),
        Some(&MaterialSource::Remote(credential.object))
    );
    let target = CredentialSnapshot::capture(
        space,
        Operation::Join,
        &scope,
        None,
        vec![CredentialBinding::login(
            credential.object,
            *owner,
            profile().name,
        )],
    )
    .unwrap();
    let blank = serde_json::to_vec(&AppConfig {
        hosts: vec![profile()],
        ..AppConfig::default()
    })
    .unwrap();
    let saved = fs::read(device.0.join("secrets.enc")).unwrap();
    let staged = target
        .stage(
            space,
            &blank,
            &[CredentialEdit {
                revision: credential,
                material: Some(&payload.materials[0]),
                write: CredentialWrite::Fill,
            }],
        )
        .unwrap();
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
    assert!(!device.0.join("hosts.json").exists());
    assert!(fs::read(device.0.join("secrets.enc")).unwrap() == saved);
}

#[test]
fn two_independent_stores_exchange_a_login_without_publishing() {
    let secret = Uuid::new_v4().to_string();
    let id = DatasetId::new();
    let password = Uuid::new_v4();
    let original = observe_source(&secret, id);
    let encrypted = encrypt_payload(password.as_bytes(), &original).unwrap();
    assert!(!encrypted
        .windows(secret.len())
        .any(|w| w == secret.as_bytes()));
    let payload = decrypt_payload(
        password.as_bytes(),
        &encrypted,
        PackageKind::SyncHead {},
        Some(id),
    )
    .unwrap();
    assert!(original.dataset == payload.dataset);
    drop(original);
    stage_on_empty_peer(payload, &secret);
}
