//! H03 links the real authorization coordinator to persistent profile storage.
//! Only the synthetic desktop and transport fixtures ever see a review or login.
use super::*;
use agent2ssh::host_context::{
    identity,
    profile::LocalProfiles,
    HostProfilePatchRequest, PrivilegePatch,
    PrivilegeState::{Available, Unavailable, Unknown},
    ProfileStore, WriteSubject,
};

#[derive(Debug, Copy, Clone)]
enum Case {
    Denied,
    Expired,
    Cancelled,
    AuthFailed,
    Lost,
    RefusedDispatch,
    Timeout,
    Succeeded(i32),
}

#[tokio::test]
async fn managed_results_preserve_unrelated_state() {
    const CHILD: &str = "AGENT2SSH_HM03_COORDINATOR_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let config = tempfile::tempdir().unwrap();
        let name = format!(
            "{}::managed_results_preserve_unrelated_state",
            module_path!().split_once("::").unwrap().1
        );
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", &name, "--nocapture"])
            .env(CHILD, "1")
            .env(CONFIG_DIR_ENV, config.path())
            .env("AGENT2SSH_AUTO_UNLOCK", "0")
            .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
            .env_remove("AGENT2SSH_MASTER_PASSWORD")
            .output()
            .unwrap();
        assert!(
            child.status.success() && String::from_utf8_lossy(&child.stdout).contains("1 passed"),
            "{}{}",
            String::from_utf8_lossy(&child.stdout),
            String::from_utf8_lossy(&child.stderr)
        );
        return;
    }

    agent2ssh::core::add_host_core(agent2ssh::types::HostProfile {
        name: HOST.into(),
        user: Some(SSH_LOGIN.into()),
        host: "192.0.2.27".into(),
        group: "default".into(),
        ..Default::default()
    })
    .unwrap();
    identity::initialize().unwrap();
    for method in [PrivilegeMethodV1::Sudo, PrivilegeMethodV1::Su] {
        for mode in [
            ApprovalPosture::Ask,
            ApprovalPosture::Auto,
            ApprovalPosture::Full,
        ] {
            for case in [
                Case::Denied,
                Case::Expired,
                Case::Cancelled,
                Case::AuthFailed,
                Case::Lost,
                Case::RefusedDispatch,
                Case::Timeout,
                Case::Succeeded(0),
                Case::Succeeded(1),
            ] {
                if matches!(case, Case::Denied | Case::Expired) && mode == ApprovalPosture::Full {
                    continue; // No review card exists in Full.
                }
                check_case(method, mode, case).await;
            }
        }
    }
}

async fn check_case(method: PrivilegeMethodV1, mode: ApprovalPosture, case: Case) {
    let id = Uuid::new_v4().to_string();
    let profiles = LocalProfiles::default();
    let target = profiles.target(HOST).unwrap();
    let connection = &target.connection;
    let patch = match method {
        PrivilegeMethodV1::Sudo => PrivilegePatch {
            sudo: Some(Unknown),
            su: Some(Unavailable),
        },
        PrivilegeMethodV1::Su => PrivilegePatch {
            sudo: Some(Unavailable),
            su: Some(Unknown),
        },
    };
    let before = profiles
        .patch_profile(
            &WriteSubject("matrix".into()),
            connection,
            &HostProfilePatchRequest {
                host: HOST.into(),
                binding: connection.binding.clone(),
                expected_revision: target.expected_revision,
                patch,
                request_id: id.clone(),
            },
        )
        .unwrap()
        .profile;
    save_approval_policies(&[ApprovalPolicy {
        name: "isolated deadline".into(),
        hosts: vec![HOST.into()],
        tags: vec![],
        min_risk: None,
        command_pattern: None,
        requires_approval: true,
        ttl_secs: Some(if matches!(case, Case::Expired) { 1 } else { 60 }),
    }])
    .unwrap();
    let mut rig = Rig::new(
        mode,
        Scenario {
            setup: match case {
                Case::AuthFailed => Setup::Refused,
                Case::Cancelled => Setup::Otp,
                _ => Setup::NoInput,
            },
            stall_business: matches!(case, Case::Timeout),
            launch: Some(if matches!(case, Case::RefusedDispatch) {
                Dispatch::Refused
            } else {
                Dispatch::Started
            }),
            exit: match case {
                Case::Lost => None,
                Case::Succeeded(exit) => Some(exit),
                _ => Some(0),
            },
            ..Default::default()
        },
    );
    let (task, created) = rig.submit(&id, method).await;
    assert!(created);
    let mut held_card = None;
    if mode != ApprovalPosture::Full {
        let card = rig.next_card().await;
        assert_eq!(profiles.read_profile(connection).unwrap(), before);
        match case {
            Case::Expired => held_card = Some(card),
            Case::Denied => rig.review(&card, DesktopReviewDecision::Reject),
            _ => rig.review(&card, DesktopReviewDecision::Approve),
        }
    }
    if matches!(case, Case::Cancelled) {
        let _prompt = rig.prompt().await;
        task.stop().await;
    }
    let result = terminal(&task).await;
    drop(held_card);
    assert!(
        rig.state
            .drain_registry
            .wait_until_empty(Duration::from_secs(5))
            .await
    );
    let after = profiles.read_profile(connection).unwrap();
    match case {
        Case::Denied => assert_failed(&result, "approval_rejected", "no"),
        Case::Expired => assert_failed(&result, "approval_expired", "no"),
        Case::Cancelled => assert_failed(&result, "operation_cancelled", "no"),
        Case::AuthFailed => assert_failed(&result, "authentication_failed", "no"),
        Case::Timeout => assert_failed(&result, "exec_timeout", "yes"),
        Case::RefusedDispatch => assert_failed(&result, "unsupported_operation", "no"),
        Case::Lost => assert_failed(&result, "remote_outcome_unknown", "yes"),
        Case::Succeeded(exit) => {
            assert_eq!(result["result"]["exit_code"], exit);
            assert_ne!(after.revision, before.revision);
            let mut expected = before.clone();
            expected.revision = after.revision.clone();
            match method {
                PrivilegeMethodV1::Sudo => expected.sudo = Available,
                PrivilegeMethodV1::Su => expected.su = Available,
            }
            assert_eq!(after, expected);
        }
    }
    if !matches!(case, Case::Succeeded(_)) {
        assert_eq!(before, after, "{mode:?} {method:?} {case:?}");
    }
    let (same, created) = rig.submit(&id, method).await;
    assert!(!created);
    assert_eq!(task.id, same.id);
    assert_eq!(profiles.read_profile(connection).unwrap(), after);
    let counts = rig.counts();
    assert_eq!(counts.cards, usize::from(mode != ApprovalPosture::Full));
    assert_eq!(counts.sent, 0);
    assert_eq!(
        counts.launches.len(),
        usize::from(matches!(
            case,
            Case::RefusedDispatch | Case::Succeeded(_) | Case::Lost | Case::Timeout
        ))
    );
    assert_eq!(
        counts.starts,
        usize::from(matches!(
            case,
            Case::Succeeded(_) | Case::Lost | Case::Timeout
        ))
    );
    if matches!(case, Case::Denied | Case::Expired) {
        assert_eq!(counts.opened, 0);
        assert!(counts.stored_lookups.is_empty());
        assert!(counts.auth_attempts.is_empty());
    }
}
