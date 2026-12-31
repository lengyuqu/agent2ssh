//! Exercise the real profile and binding stores against synthetic, offline aliases.
use agent2ssh::{
    core::{add_host_core, remove_host_core},
    host_context::{identity, profile::LocalProfiles, HostContextErrorCode as Code, *},
    privilege_contract::PrivilegeMethodV1,
    types::HostProfile,
};
use std::{fs, path::Path, process::Command, sync::Barrier, thread};
use PrivilegeState::*;

fn add(name: &str) {
    add_host_core(HostProfile {
        name: name.into(),
        host: "192.0.2.17".into(),
        user: Some(name.into()),
        group: "default".into(),
        ..Default::default()
    })
    .unwrap();
}

fn isolated(name: &str, test: impl FnOnce(&Path)) {
    if std::env::var("HM03_CASE").as_deref() == Ok(name) {
        let dir = std::env::var_os("AGENT2SSH_CONFIG_DIR").unwrap();
        add("root");
        add("other");
        identity::initialize().unwrap();
        test(Path::new(&dir));
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    assert!(Command::new(std::env::current_exe().unwrap())
        .args(["--exact", name, "--nocapture"])
        .env("HM03_CASE", name)
        .env("AGENT2SSH_CONFIG_DIR", dir.path())
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .status()
        .unwrap()
        .success());
}

fn request(
    target: &ProfileWriteTarget,
    id: &str,
    state: PrivilegeState,
) -> HostProfilePatchRequest {
    HostProfilePatchRequest {
        host: "root".into(),
        binding: target.connection.binding.clone(),
        request_id: id.into(),
        expected_revision: target.expected_revision.clone(),
        patch: PrivilegePatch {
            sudo: Some(state),
            su: None,
        },
    }
}

fn managed(target: ProfileWriteTarget, outcome: ManagedPrivilegeOutcome) -> HostContextResult<()> {
    LocalProfiles::default().record_managed_result(ManagedPrivilegeResult {
        target,
        method: PrivilegeMethodV1::Su,
        outcome,
    })
}

#[test]
fn profile_merge_and_receipts() {
    isolated("profile_merge_and_receipts", |dir| {
        let original = fs::read(dir.join("hosts.json")).unwrap();
        let secrets = fs::read(dir.join("secrets.enc")).ok();
        let a = LocalProfiles::default().target("root").unwrap();
        let b = LocalProfiles::default().target("other").unwrap();
        let c = &a.connection;
        assert_eq!(
            LocalProfiles::default().read_profile(c).unwrap().identity,
            LoginIdentity::Unknown
        );
        managed(a.clone(), ManagedPrivilegeOutcome::Inconclusive).unwrap();
        assert!(!dir.join("host_context/profiles.json").exists());
        let subject = WriteSubject("caller".into());
        let req = request(&a, "first", Unavailable);
        let first = LocalProfiles::default()
            .patch_profile(&subject, c, &req)
            .unwrap();
        assert_eq!(
            (first.profile.sudo, first.profile.su),
            (Unavailable, Unknown)
        );
        assert_eq!(
            managed(
                a.clone(),
                ManagedPrivilegeOutcome::TargetConfirmedAndBusinessStarted
            )
            .unwrap_err()
            .code,
            Code::RevisionConflict
        );
        let current = LocalProfiles::default().target("root").unwrap();
        let same = LocalProfiles::default()
            .patch_profile(&subject, c, &request(&current, "same", Unavailable))
            .unwrap();
        assert_eq!(same.profile, first.profile);
        assert_eq!(same.receipt.outcome, WriteOutcome::Unchanged);
        LocalProfiles::default()
            .observe_first_connection(FirstConnectionObservation {
                target: current,
                effective_uid: Some(1001),
                sudo: SudoObservation::Allowed,
            })
            .unwrap();
        managed(
            b.clone(),
            ManagedPrivilegeOutcome::TargetConfirmedAndBusinessStarted,
        )
        .unwrap();
        let now = LocalProfiles::default().read_profile(c).unwrap();
        assert_eq!(
            (now.identity, now.sudo, now.su),
            (LoginIdentity::User, Unavailable, Unknown)
        );
        let other = LocalProfiles::default()
            .read_profile(&b.connection)
            .unwrap();
        assert_eq!((other.su, other.sudo), (Available, Unknown));
        let replay = LocalProfiles::default()
            .patch_profile(&subject, c, &req)
            .unwrap();
        assert_eq!(replay.receipt, first.receipt);
        assert_eq!(replay.profile, now);
        let current = LocalProfiles::default().target("root").unwrap();
        assert_eq!(
            LocalProfiles::default()
                .patch_profile(&subject, c, &request(&current, "first", Unknown))
                .unwrap_err()
                .code,
            Code::RequestIdConflict
        );
        let lookup = ReceiptLookupRequest {
            host: "root".into(),
            operation: WriteOperation::ProfilePatch,
            request_id: "first".into(),
        };
        assert_eq!(
            LocalProfiles::default()
                .lookup_receipt(&subject, c, &lookup)
                .unwrap(),
            WriteReceipt::ProfilePatch(first.receipt)
        );
        assert_eq!(
            LocalProfiles::default()
                .lookup_receipt(&WriteSubject("another".into()), c, &lookup)
                .unwrap_err()
                .code,
            Code::ResultUnknown
        );
        let reset = LocalProfiles::default()
            .patch_profile(&subject, c, &request(&current, "reset", Unknown))
            .unwrap();
        assert_eq!(reset.profile.sudo, Unknown);
        assert_eq!(reset.profile.identity, LoginIdentity::User);
        let file = dir.join("host_context/profiles.json");
        let disk: serde_json::Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
        assert_eq!(
            disk["profiles"][&c.connection_id],
            serde_json::json!({
                "revision":reset.profile.revision,"sudo":"unknown","su":"unknown","identity":"user"
            })
        );
        let receipts = disk["receipts"].to_string();
        for key in ["sudo", "su", "source", "evidence", "history", "updated_at"] {
            assert!(!receipts.contains(&format!("\"{key}\"")));
        }
        assert_eq!(fs::read(dir.join("hosts.json")).unwrap(), original);
        assert_eq!(fs::read(dir.join("secrets.enc")).ok(), secrets);
        fs::write(&file, "{").unwrap();
        assert_eq!(
            LocalProfiles::default().read_profile(c).unwrap_err().code,
            Code::DataUnavailable
        );
        assert_eq!(
            LocalProfiles::default()
                .lookup_receipt(&subject, c, &lookup)
                .unwrap_err()
                .code,
            Code::ResultUnknown
        );
        assert_eq!(fs::read(&file).unwrap(), b"{");
    });
}

#[test]
fn race_and_recreation() {
    isolated("race_and_recreation", |_| {
        let a = LocalProfiles::default().target("root").unwrap();
        let gate = Barrier::new(2);
        let write = |id: &str, state| {
            gate.wait();
            LocalProfiles::default().patch_profile(
                &WriteSubject(id.into()),
                &a.connection,
                &request(&a, id, state),
            )
        };
        thread::scope(|s| {
            let one = s.spawn(|| write("one", Available));
            let two = s.spawn(|| write("two", Unavailable));
            let results = [one.join().unwrap(), two.join().unwrap()];
            assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
            let conflict = results.iter().find_map(|r| r.as_ref().err()).unwrap();
            assert_eq!(conflict.code, Code::RevisionConflict);
            assert_eq!(
                conflict.current_revision.as_ref(),
                Some(
                    &LocalProfiles::default()
                        .read_profile(&a.connection)
                        .unwrap()
                        .revision
                )
            );
        });
        let stale = LocalProfiles::default().target("root").unwrap();
        remove_host_core("root").unwrap();
        add("root");
        assert_eq!(
            managed(stale, ManagedPrivilegeOutcome::HostWideDenied)
                .unwrap_err()
                .code,
            Code::BindingConflict
        );
        let fresh = LocalProfiles::default().target("root").unwrap();
        assert_ne!(a.connection, fresh.connection);
        assert_eq!(
            LocalProfiles::default()
                .read_profile(&fresh.connection)
                .unwrap()
                .su,
            Unknown
        );
    });
}

#[test]
fn permission_snapshot_excludes_host_writes_and_rechecks_next_request() {
    use agent2ssh::core::update_host_core;
    use identity::{LockedView, StoreView};
    isolated(
        "permission_snapshot_excludes_host_writes_and_rechecks_next_request",
        |dir| {
            let mut host = identity::visible_profiles()
                .unwrap()
                .into_iter()
                .find(|h| h.name == "root")
                .unwrap();
            host.tags = vec!["visible".into()];
            host.ai_allowed = true;
            update_host_core("root", host.clone()).unwrap();
            let can_view = |name: &str, tags: &[String], ai: bool| {
                ai && name == "root" && tags.iter().any(|s| s == "visible")
            };
            let subject = WriteSubject("blue".into());
            let view = LockedView::open().unwrap();
            assert_eq!(view.visible_aliases(can_view).count(), 1);
            let store = LocalProfiles(StoreView::Locked(&view));
            let target = store.target("root").unwrap();
            let mut req = request(&target, "stable", Available);
            let probe = fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(dir.join(".hosts.lock"))
                .unwrap();
            // A distinct file descriptor is the same barrier a competing host
            // save must cross, without any timing-dependent sleeps.
            assert!(fs2::FileExt::try_lock_exclusive(&probe).is_err());
            let response = store
                .patch_profile(&subject, &target.connection, &req)
                .unwrap();
            assert!(fs2::FileExt::try_lock_exclusive(&probe).is_err());
            drop(view);
            fs2::FileExt::try_lock_exclusive(&probe).unwrap();
            drop(probe);
            for (ai, tag) in [(false, "visible"), (true, "excluded")] {
                host.tags = vec![tag.into()];
                host.ai_allowed = ai;
                update_host_core("root", host.clone()).unwrap();
                let next = LockedView::open().unwrap();
                assert_eq!(next.resolve_binding("root").unwrap(), target.connection);
                assert_eq!(next.visible_aliases(can_view).count(), 0);
            }
            host.name = "renamed".into();
            update_host_core("root", host).unwrap();
            req.host = "renamed".into();
            let replay = LocalProfiles::default()
                .patch_profile(&subject, &target.connection, &req)
                .unwrap();
            assert_eq!(response, replay);
        },
    );
}

#[test]
fn normalized_first_connection_only_commits_once_and_does_not_infer_su() {
    isolated(
        "normalized_first_connection_only_commits_once_and_does_not_infer_su",
        |dir| {
            let profiles = LocalProfiles::default();
            let target = profiles.target("other").unwrap();
            let observation = |uid, sudo| FirstConnectionObservation {
                target: target.clone(),
                effective_uid: uid,
                sudo,
            };
            profiles
                .observe_first_connection(observation(
                    None,
                    SudoObservation::AuthenticationRequired,
                ))
                .unwrap();
            assert!(!dir.join("host_context/profiles.json").exists());
            let gate = Barrier::new(2);
            let submit = || {
                gate.wait();
                profiles
                    .observe_first_connection(observation(Some(0), SudoObservation::Inconclusive))
            };
            thread::scope(|scope| {
                let first = scope.spawn(submit);
                let second = scope.spawn(submit);
                let results = [first.join().unwrap(), second.join().unwrap()];
                assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
                assert_eq!(
                    results.iter().find_map(|r| r.as_ref().err()).unwrap().code,
                    Code::RevisionConflict
                );
            });
            let profile = profiles.read_profile(&target.connection).unwrap();
            assert_eq!(
                (profile.identity, profile.sudo, profile.su),
                (LoginIdentity::Root, Unknown, Unknown)
            );
            assert_eq!(
                profiles
                    .read_profile(&profiles.target("root").unwrap().connection)
                    .unwrap()
                    .identity,
                LoginIdentity::Unknown
            );
        },
    );
}
