//! Exercise the mapping vectors against the shared G1 identity types. These
//! are source catalogs, not authenticated envelopes or a matching algorithm.
use agent2ssh::webdav_v2::contract::{DatasetId, ObjectKind, ObjectRef, Scope};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

fn reference(row: &Value) -> ObjectRef {
    ObjectRef {
        kind: serde_json::from_value(row["kind"].clone()).unwrap(),
        id: serde_json::from_value(row["id"].clone()).unwrap(),
    }
}

fn catalog(source: &Value) -> BTreeMap<ObjectRef, &Value> {
    let rows = source["objects"].as_array().unwrap();
    let index: BTreeMap<_, _> = rows.iter().map(|row| (reference(row), row)).collect();
    assert_eq!(rows.len(), index.len(), "duplicate source identity");
    for row in rows {
        for (name, target) in row.as_object().unwrap() {
            if name.ends_with("Ref") {
                assert!(index.contains_key(&reference(target)), "dangling {name}");
            }
        }
    }
    index
}

fn cases(input: &Value) -> &[Value] {
    assert_eq!(input["fixtureVersion"], 1);
    let rows = input["cases"].as_array().unwrap();
    let mut names = BTreeSet::new();
    for case in rows {
        let id = case["id"].as_str().unwrap();
        assert!(!id.is_empty() && names.insert(id), "invalid case ID {id}");
    }
    rows
}

#[test]
fn independent_catalogs_only_share_confirmed_identities() {
    let input: Value =
        serde_json::from_str(include_str!("fixtures/webdav_v2/objects/association.json")).unwrap();
    let sources = &input["datasets"];
    let dataset_id = |side: &str| {
        serde_json::from_value::<DatasetId>(sources[side]["datasetId"].clone()).unwrap()
    };
    assert_ne!(dataset_id("left"), dataset_id("right"));
    assert_ne!(sources["left"]["namespace"], sources["right"]["namespace"]);
    let left = catalog(&sources["left"]);
    let right = catalog(&sources["right"]);
    let mut confirmed = BTreeSet::new();
    for mapping in input["acceptedMappings"].as_array().unwrap() {
        assert_eq!(mapping["targetDatasetId"], sources["right"]["datasetId"]);
        assert!(confirmed.insert((reference(&mapping["left"]), reference(&mapping["right"]))));
    }
    let mut matches = BTreeSet::new();
    let mut classes = BTreeSet::new();
    for case in cases(&input) {
        let expected = &case["expected"];
        let class = expected["classification"].as_str().unwrap();
        classes.insert(class);
        let a = serde_json::from_value::<Option<ObjectRef>>(case["left"].clone()).unwrap();
        let b = serde_json::from_value::<Option<ObjectRef>>(case["right"].clone()).unwrap();
        assert!(a.is_none_or(|k| left.contains_key(&k)));
        assert!(b.is_none_or(|k| right.contains_key(&k)));
        if class == "unmatched" {
            assert_ne!(a.is_some(), b.is_some());
            continue;
        }
        let (a, b) = (a.unwrap(), b.unwrap());
        assert_eq!(a.kind, b.kind);
        assert_eq!(confirmed.contains(&(a, b)), class == "match");
        if class == "match" {
            assert!(matches.insert((a, b)));
        }
        if expected["reason"] == "different_owner_account" {
            let field = if a.kind == ObjectKind::Credential {
                "ownerRef"
            } else {
                "connectionRef"
            };
            let l = left[&reference(&left[&a][field])];
            let r = right[&reference(&right[&b][field])];
            assert_eq!(l["address"], r["address"]);
            assert_ne!(l["loginAccount"], r["loginAccount"]);
            assert_eq!(class, "forbidden");
        }
    }
    assert_eq!(matches, confirmed);
    assert_eq!(
        classes,
        BTreeSet::from(["match", "candidate", "forbidden", "unmatched"])
    );
}

#[test]
fn all_default_kinds_and_review_only_settings_have_vectors() {
    let input: Value =
        serde_json::from_str(include_str!("fixtures/webdav_v2/objects/association.json")).unwrap();
    let projections: Value =
        serde_json::from_str(include_str!("fixtures/webdav_v2/objects/projections.json")).unwrap();
    let mut covered = BTreeSet::new();
    for side in ["left", "right"] {
        covered.extend(catalog(&input["datasets"][side]).keys().map(|r| r.kind));
    }
    for case in cases(&projections) {
        covered.insert(serde_json::from_value::<ObjectKind>(case["kind"].clone()).unwrap());
        assert!(case["expected"]["classification"].is_string());
    }
    let scope = Scope::default();
    scope.validate().unwrap();
    assert!(scope.0.contains(&ObjectKind::Credential));
    assert!(scope.0.contains(&ObjectKind::ManagedKey));
    assert!(!scope.0.contains(&ObjectKind::BehaviorSetting));
    assert!(covered.remove(&ObjectKind::BehaviorSetting));
    assert_eq!(covered, scope.0.into_iter().collect());
}
