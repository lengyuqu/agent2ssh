//! G0 offline reference checks for HM-05. No SSH or profile-store wiring.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum LoginIdentity {
    Root,
    User,
    #[default]
    Unknown,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum PrivilegeState {
    Available,
    Unavailable,
    #[default]
    Unknown,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Profile {
    identity: LoginIdentity,
    sudo: PrivilegeState,
    su: PrivilegeState,
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
enum SudoObservation {
    Allowed,
    HostWideDenied,
    AuthenticationRequired,
    Inconclusive,
}

// JSON decoding here is solely for the offline input table. In G1 these facts
// cross an internal Rust boundary from the authenticated final connection.
#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(deny_unknown_fields)]
struct Observation {
    effective_uid: Option<u32>,
    sudo: SudoObservation,
}

fn fill_unknown(current: Profile, observation: Observation) -> Profile {
    let identity = match (current.identity, observation.effective_uid) {
        (LoginIdentity::Unknown, Some(0)) => LoginIdentity::Root,
        (LoginIdentity::Unknown, Some(_)) => LoginIdentity::User,
        (known, _) => known,
    };
    let sudo = match (current.sudo, observation.sudo) {
        (PrivilegeState::Unknown, SudoObservation::Allowed) => PrivilegeState::Available,
        (PrivilegeState::Unknown, SudoObservation::HostWideDenied) => PrivilegeState::Unavailable,
        (known, _) => known,
    };
    Profile {
        identity,
        sudo,
        su: current.su,
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    id: String,
    note: String,
    observation: Observation,
    expected: Profile,
}

#[test]
fn normalized_facts_match_the_first_login_table() {
    let cases: Vec<Case> = serde_json::from_str(include_str!(
        "fixtures/host_context_observation/first_login.json"
    ))
    .unwrap();
    assert!(!cases.is_empty());
    for case in cases {
        assert_eq!(
            fill_unknown(Profile::default(), case.observation),
            case.expected,
            "{}: {}",
            case.id,
            case.note,
        );
    }
}

#[test]
fn first_connection_only_fills_gaps_without_modifying_su() {
    for su in [
        PrivilegeState::Unknown,
        PrivilegeState::Unavailable,
        PrivilegeState::Available,
    ] {
        let current = Profile {
            identity: LoginIdentity::User,
            sudo: PrivilegeState::Unavailable,
            su,
        };
        let first = Observation {
            effective_uid: Some(0),
            sudo: SudoObservation::Allowed,
        };
        assert_eq!(fill_unknown(current, first), current);
        assert_eq!(
            fill_unknown(
                Profile {
                    sudo: PrivilegeState::Unknown,
                    ..current
                },
                first,
            ),
            Profile {
                sudo: PrivilegeState::Available,
                ..current
            },
        );
        assert_eq!(
            fill_unknown(
                Profile {
                    identity: LoginIdentity::Unknown,
                    ..current
                },
                first,
            ),
            Profile {
                identity: LoginIdentity::Root,
                ..current
            },
        );
    }
}

#[test]
fn non_root_uid_and_host_wide_denial_preserve_known_root_and_sudo_available() {
    let current = Profile {
        identity: LoginIdentity::Root,
        sudo: PrivilegeState::Available,
        su: PrivilegeState::Unknown,
    };
    let observation = Observation {
        effective_uid: Some(201),
        sudo: SudoObservation::HostWideDenied,
    };
    assert_eq!(fill_unknown(current, observation), current);
}

#[test]
fn offline_input_accepts_only_normalized_facts() {
    let normalized = serde_json::json!({"effective_uid": null, "sudo": "inconclusive"});
    assert!(serde_json::from_value::<Observation>(normalized.clone()).is_ok());

    for (field, value) in [
        ("login_name", serde_json::json!("root")),
        ("groups", serde_json::json!(["sudo"])),
        ("exit_code", serde_json::json!(1)),
        ("credential_saved", serde_json::json!(true)),
        ("output", serde_json::json!("sudo: password required")),
        ("su", serde_json::json!("allowed")),
    ] {
        let mut raw = normalized.clone();
        raw[field] = value;
        assert!(
            serde_json::from_value::<Observation>(raw).is_err(),
            "{field}"
        );
    }
}

// A single in-memory test cell exercises the conditional update expected of
// HM-03. The handle belongs to the final target at observation start.
#[derive(Clone, Copy, PartialEq, Eq)]
struct Target {
    binding: &'static str,
    revision: u64,
}

struct Cell {
    target: Target,
    profile: Profile,
}

#[derive(Debug, PartialEq, Eq)]
enum Commit {
    Applied,
    Unchanged,
    BindingConflict,
    RevisionConflict,
}

impl Cell {
    fn commit(&mut self, target: Target, next: impl FnOnce(Profile) -> Profile) -> Commit {
        if target.binding != self.target.binding {
            return Commit::BindingConflict;
        }
        if target.revision != self.target.revision {
            return Commit::RevisionConflict;
        }
        let updated = next(self.profile);
        if updated == self.profile {
            return Commit::Unchanged;
        }
        self.profile = updated;
        self.target.revision += 1;
        Commit::Applied
    }
}

#[test]
fn explicitly_resetting_a_known_value_invalidates_the_in_flight_observation() {
    let original = Target {
        binding: "synthetic-binding",
        revision: 1,
    };
    let mut cell = Cell {
        target: original,
        profile: Profile {
            identity: LoginIdentity::User,
            sudo: PrivilegeState::Available,
            su: PrivilegeState::Unavailable,
        },
    };
    let ambiguous = Observation {
        effective_uid: None,
        sudo: SudoObservation::AuthenticationRequired,
    };
    assert_eq!(
        cell.commit(original, |current| fill_unknown(current, ambiguous)),
        Commit::Unchanged,
    );
    assert_eq!(cell.profile.sudo, PrivilegeState::Available);
    assert_eq!(cell.target.revision, original.revision);
    assert_eq!(
        cell.commit(original, |current| Profile {
            sudo: PrivilegeState::Unknown,
            ..current
        }),
        Commit::Applied,
    );
    let late = Observation {
        effective_uid: None,
        sudo: SudoObservation::HostWideDenied,
    };
    assert_eq!(
        cell.commit(original, |current| fill_unknown(current, late)),
        Commit::RevisionConflict,
    );
    assert_eq!(cell.profile.sudo, PrivilegeState::Unknown);
    assert_eq!(cell.profile.su, PrivilegeState::Unavailable);
    assert_eq!(cell.target.revision, original.revision + 1);
}

#[test]
fn same_revision_cannot_relink_an_observation_to_a_recreated_connection() {
    let original = Target {
        binding: "synthetic-old-binding",
        revision: 1,
    };
    let mut cell = Cell {
        target: Target {
            binding: "synthetic-new-binding",
            ..original
        },
        profile: Profile::default(),
    };
    let first = Observation {
        effective_uid: Some(0),
        sudo: SudoObservation::Allowed,
    };
    assert_eq!(
        cell.commit(original, |current| fill_unknown(current, first)),
        Commit::BindingConflict,
    );
    assert_eq!(cell.profile, Profile::default());
    assert_eq!(cell.target.revision, original.revision);
}

#[test]
fn concurrent_deliveries_and_a_duplicate_only_produce_one_write() {
    use std::sync::{Arc, Barrier, Mutex};
    use std::thread;

    let target = Target {
        binding: "synthetic-shared-binding",
        revision: 1,
    };
    let first = Observation {
        effective_uid: Some(201),
        sudo: SudoObservation::Allowed,
    };
    let cell = Arc::new(Mutex::new(Cell {
        target,
        profile: Profile::default(),
    }));
    let barrier = Arc::new(Barrier::new(2));
    let deliveries: Vec<_> = (0..2)
        .map(|_| {
            let cell = Arc::clone(&cell);
            let barrier = Arc::clone(&barrier);
            thread::spawn(move || {
                barrier.wait();
                cell.lock()
                    .unwrap()
                    .commit(target, |current| fill_unknown(current, first))
            })
        })
        .collect();
    let outcomes: Vec<_> = deliveries
        .into_iter()
        .map(|delivery| delivery.join().unwrap())
        .collect();
    assert!(outcomes.contains(&Commit::Applied), "{outcomes:?}");
    assert!(outcomes.contains(&Commit::RevisionConflict), "{outcomes:?}");
    let mut cell = cell.lock().unwrap();
    assert_eq!(
        cell.commit(target, |current| fill_unknown(current, first)),
        Commit::RevisionConflict,
    );
    assert_eq!(cell.target.revision, target.revision + 1);
    assert_eq!(cell.profile.identity, LoginIdentity::User);
    assert_eq!(cell.profile.sudo, PrivilegeState::Available);
    assert_eq!(cell.profile.su, PrivilegeState::Unknown);
}

#[test]
fn synthetic_profile_contains_only_identity_and_three_state_values() {
    let profile = fill_unknown(
        Profile::default(),
        Observation {
            effective_uid: Some(201),
            sudo: SudoObservation::Allowed,
        },
    );
    assert_eq!(
        serde_json::to_value(profile).unwrap(),
        serde_json::json!({"identity": "user", "sudo": "available", "su": "unknown"}),
    );
    for field in ["source", "author", "updated_at", "evidence", "history"] {
        let mut invalid = serde_json::to_value(profile).unwrap();
        invalid[field] = serde_json::json!("synthetic");
        assert!(
            serde_json::from_value::<Profile>(invalid).is_err(),
            "{field}"
        );
    }
}
