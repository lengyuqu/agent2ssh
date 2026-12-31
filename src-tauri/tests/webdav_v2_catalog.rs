use agent2ssh::webdav_v2::{
    catalog::{
        capture, CaptureOptions, CatalogCandidate, CatalogIssueKind, CatalogState,
        MaterialProjection,
    },
    contract::*,
    identity::{associations, discover_associations, AssociationClass, ConfirmedAssociation},
    settings::PreferenceSupport,
};
use chrono::{TimeDelta, Utc};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    fs,
    io::Write,
    path::Path,
    process::{Command, Stdio},
};
use tempfile::TempDir;
use uuid::Uuid;

const ASSOCIATION: &str = include_str!("fixtures/webdav_v2/objects/association.json");
const PROJECTIONS: &str = include_str!("fixtures/webdav_v2/objects/projections.json");

fn write(path: &Path, file: &str, value: Value) {
    fs::write(path.join(file), serde_json::to_vec_pretty(&value).unwrap()).unwrap();
}

struct Fixture {
    dir: TempDir,
    space: ConfigSpaceId,
    dataset: DatasetId,
}

impl Fixture {
    fn new() -> Self {
        Self {
            dir: tempfile::tempdir().unwrap(),
            space: ConfigSpaceId::new(),
            dataset: DatasetId::new(),
        }
    }

    fn options<'a>(&self, root: &'a Path) -> CaptureOptions<'a> {
        CaptureOptions {
            root,
            config_space_id: self.space,
            dataset_id: self.dataset,
            credential_generation: 9,
            observed_at: Utc::now(),
            preference_support: PreferenceSupport::CloseWindowAction,
        }
    }

    fn scan(&self, previous: Option<&CatalogState>) -> CatalogCandidate {
        let empty = CatalogState::empty(self.space, self.dataset);
        capture(self.options(self.dir.path()), previous.unwrap_or(&empty)).unwrap()
    }
}

fn object(
    snapshot: &CatalogCandidate,
    kind: ObjectKind,
    predicate: impl Fn(&BTreeMap<String, Value>) -> bool,
) -> &Revision {
    snapshot
        .view
        .objects
        .iter()
        .find(|row| {
            row.object.kind == kind
                && match &row.state {
                    RevisionState::Live {
                        payload: ObjectPayload::Record { fields },
                        ..
                    } => predicate(fields),
                    _ => false,
                }
        })
        .unwrap()
}

fn expected_graph(snapshot: &CatalogCandidate, dataset_id: DatasetId) {
    let dataset = Dataset {
        schema_version: SCHEMA_VERSION,
        required_features: vec![],
        dataset_id,
        commit: Commit {
            commit_id: CommitId::new(),
            parent_commit_ids: vec![],
            generation: 1,
            operation_id: OperationId::new(),
            created_at: Utc::now(),
        },
        objects: snapshot.view.objects.clone(),
        memory_order: snapshot.view.memory_order.clone(),
    };
    dataset.validate().unwrap();
}

#[test]
fn legacy_order_tags_paths_and_reencryption_do_not_change_objects() {
    let f = Fixture::new();
    let path = f.dir.path();
    let raw = json!({
        "schema_version": 1, "secrets_generation": 1,
        "hosts": [
            {"name":"build","host":" BUILD.EXAMPLE.TEST ","user":" build ","key_path":"/Users/build/.ssh/key",
             "password":"synthetic-alpha","passphrase":"synthetic-passphrase","su_password":{"secret":"synthetic-su"},
             "tags":["z","a"], "proxy_id":"out"},
            {"name":"jump","host":"[2001:0db8::1]","user":"jump"}
        ],
        "proxies":[{"id":"out","name":"Outbound","protocol":"socks5","host":"PROXY.EXAMPLE.TEST","port":1080,
            "password":"synthetic-proxy"}],
        "netcatty_origins":{"build":{"credential_digest":"synthetic-digest"}}
    });
    write(path, "hosts.json", raw.clone());
    fs::write(path.join("secrets.enc"), "synthetic-ciphertext-one").unwrap();
    let one = f.scan(None);
    let mut edited = raw;
    edited["hosts"][0]["host"] = json!("build.example.test");
    edited["hosts"][0]["port"] = json!(22);
    edited["hosts"][0]["key_path"] = json!("C:\\Users\\build\\.ssh\\key");
    edited["hosts"][0]["password"] = json!("synthetic-beta");
    edited["hosts"][0]["tags"] = json!(["a", "z"]);
    edited["hosts"][1]["host"] = json!("2001:db8:0:0::1");
    edited["hosts"].as_array_mut().unwrap().reverse();
    edited["secrets_generation"] = json!(7);
    write(path, "hosts.json", edited.clone());
    fs::write(path.join("secrets.enc"), "synthetic-ciphertext-two").unwrap();
    let two = f.scan(Some(&one.next_state));
    assert_eq!(one.view.local_generation, two.view.local_generation);
    assert!(one.view.objects == two.view.objects);
    assert_eq!(two.preview.changed, 0);
    let wire = serde_json::to_string(&two.view.objects).unwrap();
    let preview = serde_json::to_string(&two.preview).unwrap();
    for marker in ["synthetic-", "/Users/", "C:\\\\Users", "secrets_generation"] {
        assert!(!wire.contains(marker));
        assert!(!preview.contains(marker));
    }
    assert_eq!(
        fs::read_to_string(path.join("secrets.enc")).unwrap(),
        "synthetic-ciphertext-two"
    );
    assert!(!path.join(".hosts.lock").exists());
    expected_graph(&two, f.dataset);

    edited["hosts"][1]["role"] = json!("ci");
    write(path, "hosts.json", edited);
    let changed = f.scan(Some(&two.next_state));
    assert_eq!(changed.preview.changed, 1);
    let build = |snapshot: &CatalogCandidate| {
        object(snapshot, ObjectKind::Connection, |fields| {
            fields["alias"] == "build"
        })
        .object
    };
    assert_eq!(build(&two), build(&changed));
    assert_ne!(changed.view.local_generation, two.view.local_generation);
}

#[test]
fn absence_is_not_deletion_and_seen_alias_recreation_rotates_identity() {
    let f = Fixture::new();
    let raw = json!({"hosts":[{"name":"reused","host":"192.0.2.44","user":"admin"}]});
    write(f.dir.path(), "hosts.json", raw.clone());
    let first = f.scan(None);
    assert_eq!(
        f.scan(None).view.local_generation,
        first.view.local_generation
    );
    let id = object(&first, ObjectKind::Connection, |_| true).object;
    write(f.dir.path(), "hosts.json", json!({"hosts":[]}));
    let absent = f.scan(Some(&first.next_state));
    assert!(!absent.view.objects.iter().any(|row| row.object == id));
    assert!(absent.preview.issues.iter().any(
        |issue| issue.object == id && issue.reason == CatalogIssueKind::MissingSinceLastCapture
    ));
    write(f.dir.path(), "hosts.json", raw);
    let recreated = f.scan(Some(&absent.next_state));
    assert_ne!(
        id,
        object(&recreated, ObjectKind::Connection, |_| true).object
    );
    assert!(recreated.material_owners.is_empty());

    let mut corrupt = f.options(f.dir.path());
    corrupt.observed_at += TimeDelta::seconds(5);
    fs::write(f.dir.path().join("hosts.json"), "{").unwrap();
    assert_eq!(
        capture(corrupt, &recreated.next_state).err(),
        Some(ContractError::InvalidPackage)
    );
}

fn fixture_revision(row: &Value) -> Revision {
    let object: ObjectRef = serde_json::from_value(
        row.clone()
            .as_object()
            .unwrap()
            .iter()
            .filter(|(key, _)| matches!(key.as_str(), "kind" | "id"))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect::<serde_json::Map<_, _>>()
            .into(),
    )
    .unwrap();
    let state = if let Some(deleted) = row.get("deletedAt") {
        RevisionState::Tombstone {
            deleted_at: serde_json::from_value(deleted.clone()).unwrap(),
        }
    } else {
        let mut references = vec![];
        for (key, relation) in [
            ("groupRef", LinkKind::Group),
            ("jumpRef", LinkKind::Jump),
            ("proxyRef", LinkKind::Proxy),
            ("connectionRef", LinkKind::Connection),
        ] {
            if let Some(target) = row.get(key) {
                references.push(ObjectLink {
                    relation,
                    target: serde_json::from_value(target.clone()).unwrap(),
                });
            }
        }
        let payload = if object.kind == ObjectKind::Credential {
            ObjectPayload::Credential {
                owner: serde_json::from_value(row["ownerRef"].clone()).unwrap(),
                purpose: CredentialPurpose::SshLogin {},
                material_state: MaterialState::Present,
            }
        } else {
            ObjectPayload::Record {
                fields: row
                    .as_object()
                    .unwrap()
                    .iter()
                    .filter(|(key, _)| {
                        key.as_str() != "kind" && key.as_str() != "id" && !key.ends_with("Ref")
                    })
                    .map(|(key, value)| (key.clone(), value.clone()))
                    .collect(),
            }
        };
        RevisionState::Live {
            payload,
            references,
        }
    };
    Revision {
        object,
        revision: RevisionId::new(),
        parent_revisions: vec![RevisionId::new()],
        updated_at: Utc::now(),
        state,
    }
}

#[test]
fn g1_association_matrix_uses_full_route_and_ownership() {
    let fixture: Value = serde_json::from_str(ASSOCIATION).unwrap();
    let dataset = |side: &str| {
        let data = &fixture["datasets"][side];
        (
            serde_json::from_value::<DatasetId>(data["datasetId"].clone()).unwrap(),
            data["objects"]
                .as_array()
                .unwrap()
                .iter()
                .map(fixture_revision)
                .collect::<Vec<_>>(),
        )
    };
    let (left_id, left) = dataset("left");
    let (right_id, right) = dataset("right");
    let mappings = fixture["acceptedMappings"]
        .as_array()
        .unwrap()
        .iter()
        .map(|mapping| {
            ConfirmedAssociation::confirm(
                left_id,
                &left,
                serde_json::from_value(mapping["left"].clone()).unwrap(),
                right_id,
                &right,
                serde_json::from_value(mapping["right"].clone()).unwrap(),
            )
            .unwrap()
        })
        .collect::<Vec<_>>();
    let cases = fixture["cases"].as_array().unwrap();
    let pairs = cases
        .iter()
        .map(|case| {
            (
                serde_json::from_value(case["left"].clone()).unwrap(),
                serde_json::from_value(case["right"].clone()).unwrap(),
            )
        })
        .collect::<Vec<_>>();
    let results = associations(left_id, &left, right_id, &right, &pairs, &mappings).unwrap();
    for (case, actual) in cases.iter().zip(results) {
        let actual = serde_json::to_value(actual).unwrap();
        assert_eq!(
            actual["classification"], case["expected"]["classification"],
            "{}",
            case["id"]
        );
        assert_eq!(
            actual["reason"], case["expected"]["reason"],
            "{}",
            case["id"]
        );
    }
    let discovery = discover_associations(left_id, &left, right_id, &right, &mappings).unwrap();
    assert_eq!(
        discovery
            .iter()
            .filter(|row| row.classification == AssociationClass::Match)
            .count(),
        3
    );
}

#[test]
fn portable_settings_fixture_omits_webhook_and_platform_private_fields() {
    let f = Fixture::new();
    let fixture: Value = serde_json::from_str(PROJECTIONS).unwrap();
    let cases = fixture["cases"].as_array().unwrap();
    let preference = cases
        .iter()
        .find(|case| case["kind"] == "preference")
        .unwrap();
    write(
        f.dir.path(),
        "app_preferences.json",
        preference["input"]["fields"].clone(),
    );
    fs::write(f.dir.path().join("webhook.toml"), "url = 'https://example.invalid/synthetic-url'\nsecret = 'synthetic-secret'\nevents = ['approval_required']\n").unwrap();
    fs::write(
        f.dir.path().join("policy.toml"),
        "[approval]\nmode = 'ask'\n",
    )
    .unwrap();
    fs::write(
        f.dir.path().join("risk_rules.toml"),
        "[high]\npatterns = ['synthetic-unused']\n",
    )
    .unwrap();
    let snapshot = f.scan(None);
    let row = object(&snapshot, ObjectKind::Preference, |_| true);
    assert_eq!(
        serde_json::to_value(&row.state).unwrap()["payload"]["fields"],
        json!({"closeWindowAction":"quit_application"})
    );
    let wire = serde_json::to_string(&snapshot.view.objects).unwrap();
    for excluded in [
        "synthetic-url",
        "synthetic-secret",
        "synthetic-unused",
        "windowX",
    ] {
        assert!(!wire.contains(excluded));
    }
    assert!(snapshot
        .preview
        .issues
        .iter()
        .any(|issue| issue.reason == CatalogIssueKind::NeedsBehaviorConfirmation));
    let mut options = f.options(f.dir.path());
    options.preference_support = PreferenceSupport::LocalOnly;
    let local = capture(options, &snapshot.next_state).unwrap();
    assert!(!local
        .view
        .objects
        .iter()
        .any(|row| row.object.kind == ObjectKind::Preference));
    assert!(local
        .preview
        .issues
        .iter()
        .any(|issue| issue.reason == CatalogIssueKind::UnsupportedPreference));
}

fn run_cli(path: &Path, args: &[&str]) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .args(args)
        .env("AGENT2SSH_CONFIG_DIR", path)
        .env("AGENT2SSH_DAEMON_ADDR", "127.0.0.1:0")
        .env_remove("AGENT2SSH_SOURCE")
        .env_remove("AGENT2SSH_BINDING_KEY")
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn actual_cli_writes_and_stdio_mcp_save_both_appear_in_capture() {
    let f = Fixture::new();
    let before = f.scan(None);
    run_cli(
        f.dir.path(),
        &[
            "host",
            "add",
            "build",
            "--host",
            "192.0.2.51",
            "--user",
            "build",
            "--json",
        ],
    );
    let after_cli = f.scan(Some(&before.next_state));
    let host = object(&after_cli, ObjectKind::Connection, |_| true).object;
    assert!(after_cli
        .material_owners
        .iter()
        .any(|owner| owner.object == host));

    write(
        f.dir.path(),
        "mcp_bindings.json",
        json!({"keys":{"catalog-test":"catalog-synthetic-key"}}),
    );
    let mut mcp = Command::new(env!("CARGO_BIN_EXE_agent2ssh-mcp"))
        .env("AGENT2SSH_CONFIG_DIR", f.dir.path())
        .env("AGENT2SSH_DAEMON_ADDR", "127.0.0.1:0")
        .env("AGENT2SSH_SOURCE", "catalog-test")
        .env("AGENT2SSH_BINDING_KEY", "catalog-synthetic-key")
        .env("AGENT2SSH_MCP_TOOLS", "all")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = mcp.stdin.take().unwrap();
    writeln!(stdin, "{}", json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{
        "name":"ssh_snippet_save","arguments":{"name":"hello","command":"printf 'hello'","favorite":true}
    }})).unwrap();
    drop(stdin);
    let output = mcp.wait_with_output().unwrap();
    assert!(output.status.success(), "{output:?}");
    let result: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_ne!(result["result"]["isError"], true, "{result}");
    let after_mcp = f.scan(Some(&after_cli.next_state));
    object(&after_mcp, ObjectKind::Snippet, |fields| {
        fields["name"] == "hello"
    });

    // A real remove/add pair is visible even without a scan between operations.
    run_cli(f.dir.path(), &["host", "rm", "build", "--json"]);
    run_cli(
        f.dir.path(),
        &[
            "host",
            "add",
            "build",
            "--host",
            "192.0.2.51",
            "--user",
            "build",
            "--json",
        ],
    );
    let mut recreated = f.scan(Some(&after_mcp.next_state));
    assert_ne!(
        host,
        object(&recreated, ObjectKind::Connection, |_| true).object
    );
    assert!(!recreated
        .material_owners
        .iter()
        .any(|owner| owner.object == host));
    let credential = ObjectRef {
        kind: ObjectKind::Credential,
        id: ObjectId::new(),
    };
    let invalid_attachment = MaterialProjection {
        config_space_id: f.space,
        local_generation: recreated.view.local_generation,
        credential_generation: recreated.view.credential_generation,
        objects: vec![Revision {
            object: credential,
            revision: RevisionId::new(),
            parent_revisions: vec![],
            updated_at: Utc::now(),
            state: RevisionState::Live {
                payload: ObjectPayload::Credential {
                    purpose: CredentialPurpose::SshLogin {},
                    owner: host,
                    material_state: MaterialState::Present,
                },
                references: vec![],
            },
        }],
        materials: BTreeMap::from([(credential, LocalMaterial::Available(SecretHandle::new()))]),
        key_links: BTreeMap::new(),
    };
    assert_eq!(
        recreated.attach_materials(invalid_attachment),
        Err(ContractError::InvalidPackage)
    );
    assert!(recreated.view.materials.is_empty());
    expected_graph(&recreated, f.dataset);
}

#[test]
fn binding_rename_keeps_profile_and_full_archived_memory_history() {
    let f = Fixture::new();
    let path = f.dir.path();
    let fixture: Value = serde_json::from_str(PROJECTIONS).unwrap();
    let memory = fixture["cases"]
        .as_array()
        .unwrap()
        .iter()
        .find(|case| case["kind"] == "memory")
        .unwrap();
    let connection = memory["input"]["connectionRef"]["id"].as_str().unwrap();
    let namespace = Uuid::new_v4();
    let epoch = Uuid::new_v4();
    let mark = json!({"namespace":namespace,"connection_id":connection,"epoch":epoch});
    let mut hosts = json!({"hosts":[{
        "name":"build-old","host":"example.invalid","user":"build","_host_context":mark
    }]});
    let destination = json!({"address":"example.invalid","user":"build","port":22});
    let mut bindings = json!({"installation":path.canonicalize().unwrap(), "namespace":namespace, "records": {
        connection: {"alias":"build-old","mark":mark,"binding":Uuid::new_v4(),
            "route":{"destination":destination,"hops":[{"jump_id":null,"destination":destination,"proxy":null}]},
            "suspended":false}
    }});
    fs::create_dir(path.join("host_context")).unwrap();
    write(path, "hosts.json", hosts.clone());
    write(path, "host_context/bindings.json", bindings.clone());
    write(
        path,
        "host_context/profiles.json",
        json!({
            "profiles": {connection: {"revision":Uuid::new_v4(), "identity":"user","sudo":"available","su":"unknown"}},
            "receipts": {"synthetic-receipt": {"binding": "synthetic-binding"}}
        }),
    );
    let sequence = &memory["input"]["sequence"];
    let revisions = &memory["expected"]["retainsRevisions"];
    let entry = |id: &Value, body: &str, archived: bool| {
        json!({
            "id":id,"content":{"title":"runbook","body":body,"category":null,"tags":[]},
            "pinned":false,"archived":archived
        })
    };
    let mut entries = json!({
        "cursor_key":Uuid::new_v4(),"receipts":{},"connections": {connection: [
            {"id":sequence[0],"first":entry(&revisions[0], "# Runbook\n\nDraft\n", false),
              "later":[entry(&revisions[1], "# Runbook\n\nDraft\n", true)]},
            {"id":sequence[1],"first":entry(&json!(Uuid::new_v4()), "Second", false),"later":[]}
        ]}
    });
    write(path, "host_context/memory-v1.json", entries.clone());
    let initial = f.scan(None);
    let before = object(&initial, ObjectKind::Connection, |_| true);
    let before_memory = object(&initial, ObjectKind::Memory, |fields| {
        fields["archived"] == true
    });
    assert_eq!(json!(before.object.id), json!(connection));
    assert_eq!(json!(before_memory.revision), revisions[1]);
    assert_eq!(json!(before_memory.parent_revisions), json!([revisions[0]]));
    assert_eq!(json!(initial.view.memory_order[0].entry_ids), *sequence);
    expected_graph(&initial, f.dataset);

    hosts["hosts"][0]["name"] = json!("build-new");
    bindings["records"][connection]["alias"] = json!("build-new");
    write(path, "hosts.json", hosts);
    write(path, "host_context/bindings.json", bindings);
    entries["cursor_key"] = json!(Uuid::new_v4());
    write(path, "host_context/memory-v1.json", entries);
    let renamed = f.scan(Some(&initial.next_state));
    let after = object(&renamed, ObjectKind::Connection, |_| true);
    assert_eq!(after.object, before.object);
    assert_eq!(after.parent_revisions, vec![before.revision]);
    assert!(
        object(&renamed, ObjectKind::Memory, |fields| fields["archived"]
            == true)
            == before_memory
    );
    assert!(
        object(&renamed, ObjectKind::Profile, |_| true)
            == object(&initial, ObjectKind::Profile, |_| true)
    );
    assert!(initial.view.memory_order == renamed.view.memory_order);
}

#[test]
fn managed_key_swaps_change_generation_and_preserve_effective_revision_lineage() {
    let f = Fixture::new();
    run_cli(
        f.dir.path(),
        &[
            "host",
            "add",
            "keys",
            "--host",
            "192.0.2.20",
            "--user",
            "keys",
            "--json",
        ],
    );
    let a = ObjectRef {
        kind: ObjectKind::ManagedKey,
        id: ObjectId::new(),
    };
    let b = ObjectRef {
        kind: ObjectKind::ManagedKey,
        id: ObjectId::new(),
    };
    let key_a_revision = RevisionId::new();
    let key_b_revision = RevisionId::new();
    let attach = |snapshot: &mut CatalogCandidate, key, revision| {
        let owner = object(snapshot, ObjectKind::Connection, |_| true).object;
        let projection = MaterialProjection {
            config_space_id: f.space,
            local_generation: snapshot.view.local_generation,
            credential_generation: snapshot.view.credential_generation,
            objects: vec![Revision {
                object: key,
                revision,
                parent_revisions: vec![],
                updated_at: Utc::now(),
                state: RevisionState::Live {
                    payload: ObjectPayload::ManagedKey {
                        fields: BTreeMap::new(),
                        material_state: MaterialState::Missing,
                    },
                    references: vec![],
                },
            }],
            materials: BTreeMap::new(),
            key_links: BTreeMap::from([(owner, key)]),
        };
        snapshot.attach_materials(projection).unwrap();
        assert!(matches!(
            snapshot.view.materials.get(&key),
            Some(LocalMaterial::Missing)
        ));
    };
    let mut initial = f.scan(None);
    attach(&mut initial, a, key_a_revision);
    let mut repeated = f.scan(Some(&initial.next_state));
    attach(&mut repeated, a, key_a_revision);
    assert_eq!(
        repeated.view.local_generation,
        initial.view.local_generation
    );
    let mut swapped = f.scan(Some(&repeated.next_state));
    attach(&mut swapped, b, key_b_revision);
    let mut back = f.scan(Some(&swapped.next_state));
    attach(&mut back, a, key_a_revision);
    let initial_row = object(&initial, ObjectKind::Connection, |_| true);
    let swapped_row = object(&swapped, ObjectKind::Connection, |_| true);
    let back_row = object(&back, ObjectKind::Connection, |_| true);
    assert_ne!(swapped.view.local_generation, initial.view.local_generation);
    assert_ne!(back.view.local_generation, initial.view.local_generation);
    assert_eq!(swapped_row.parent_revisions, vec![initial_row.revision]);
    assert_eq!(back_row.parent_revisions, vec![swapped_row.revision]);
    expected_graph(&back, f.dataset);
}
