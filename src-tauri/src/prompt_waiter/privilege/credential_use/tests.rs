use super::*;
use crate::{
    approval::{managed::desktop_review_channel, save_approval_posture, ApprovalPosture},
    core,
    execution_control::managed::{
        ManagedAdmission, ManagedAuthorizer, ManagedContext, ManagedMethodSupport, ManagedSource,
    },
    limits::{ExecutionLimitConfig, ExecutionLimiter},
    privilege_contract::{
        ChallengeKindV1, CredentialStateV1, DesktopPromptReceiptV1, HostPrivilegeUpdateV1,
        OutputModeV1, PrivilegedTaskRequestV1, SuPasswordActionV1,
    },
    prompt_waiter::privilege::{
        AuthenticationOutcome, PrivilegePromptWaiter, SaveResult, SubmissionError,
    },
    secrets,
    store::TestConfigDir,
    types::HostProfile,
};
use chrono::Utc;
use zeroize::Zeroizing;
use CredentialUseStatus as Status;

const INSTANCE: &str = "auth12b-fixture";
const HOST: &str = "auth12b-host";
const USER: &str = "test-user";
const SSH: &str = "AUTH12B_SYNTHETIC_LOGIN";
const SU: &str = "AUTH12B_SYNTHETIC_SU";
const KEY: &str = "AUTH12B_SYNTHETIC_KEY_PHRASE";
const REPLACEMENT: &str = "AUTH12B_SYNTHETIC_CORRECTION";

struct Fixture(TestConfigDir);

impl Fixture {
    fn new(login: Option<&str>, su: Option<&str>) -> Self {
        let dir = TestConfigDir::new("auth12b");
        secrets::set_up_bound_password_test_store();
        core::create_host_with_privilege_core(
            HostProfile {
                name: HOST.into(),
                host: "auth12b-fixture.invalid".into(),
                user: Some(USER.into()),
                password: login.map(str::to_owned),
                passphrase: Some(KEY.into()),
                group: "default".into(),
                ..HostProfile::default()
            },
            su.map(|value| Zeroizing::new(value.into())),
        )
        .unwrap();
        Self(dir)
    }

    fn bound(&self) -> HostCredentialBinding {
        HostCredentialBinding::capture(HOST, USER).unwrap()
    }

    fn terminal(&self, purpose: SaveTargetV1) -> TerminalCredentialContext {
        TerminalCredentialContext {
            instance_id: INSTANCE.into(),
            native_session: Uuid::new_v4(),
            window: Uuid::new_v4(),
            pane: Uuid::new_v4(),
            terminal_id: Uuid::new_v4(),
            connection_generation: 1,
            host: self.bound(),
            purpose,
        }
    }

    fn replace_su(&self, replacement: &str) {
        let snapshot = core::host_privilege_state_core(HOST).unwrap();
        core::update_host_su_password_core(
            HOST,
            &HostPrivilegeUpdateV1 {
                expected_revision: snapshot.revision,
                su_password: Some(SuPasswordActionV1::Replace),
            },
            Some(Zeroizing::new(replacement.into())),
        )
        .unwrap();
    }

    fn assert_durable_files_redacted(&self) {
        for name in ["hosts.json", "secrets.enc", "audit.jsonl"] {
            let raw = std::fs::read(self.0.join(name)).unwrap();
            assert!([SSH, SU, KEY, REPLACEMENT].iter().all(|marker| !raw
                .windows(marker.len())
                .any(|chunk| chunk == marker.as_bytes())));
            if name == "audit.jsonl" {
                assert!(!String::from_utf8_lossy(&raw).contains(secrets::SECRET_REF));
            }
        }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        secrets::clear_bound_password_test_store();
    }
}

fn deadline() -> Instant {
    Instant::now() + Duration::from_secs(60)
}

fn sink<'a>(
    endpoint: Context,
    value: &'a str,
    count: &'a mut usize,
    result: DeliveryReceipt,
) -> ProtectedCredentialReceiver<'a> {
    ProtectedCredentialReceiver {
        endpoint,
        send: Box::new(move |actual| {
            assert!(actual == value, "sink received the wrong synthetic fixture");
            *count += 1;
            result
        }),
    }
}

fn no_send(endpoint: Context) -> ProtectedCredentialReceiver<'static> {
    ProtectedCredentialReceiver {
        endpoint,
        send: Box::new(|_| panic!("unexpected protected send")),
    }
}

#[test]
fn terminal_uses_the_selected_account_once_and_reports_lost_delivery_without_retry() {
    let fixture = Fixture::new(Some(SSH), Some(SU));
    let service = CredentialUseService::new(INSTANCE.into());
    let mut count = 0;
    for (purpose, expected, delivery, status) in [
        (
            SaveTargetV1::LoginPassword,
            SSH,
            DeliveryReceipt::Sent,
            Status::Sent,
        ),
        (
            SaveTargetV1::SuPassword,
            SU,
            DeliveryReceipt::Unknown,
            Status::Unknown,
        ),
    ] {
        let gesture = Uuid::new_v4();
        let original = fixture.terminal(purpose);
        let expiry = deadline();
        let action = service.issue_terminal(gesture, &original, expiry).unwrap();
        assert_eq!(service.status(&action), Status::Pending);
        assert_eq!(
            service.use_terminal(
                &action,
                &original,
                sink(
                    Context::Terminal(original.clone()),
                    expected,
                    &mut count,
                    delivery
                )
            ),
            status
        );
        let retry = service.issue_terminal(gesture, &original, expiry).unwrap();
        assert_eq!(service.status(&retry), status);
        assert_eq!(
            service.use_terminal(
                &retry,
                &original,
                no_send(Context::Terminal(original.clone()))
            ),
            status
        );
        let wrong_pane = TerminalCredentialContext {
            pane: Uuid::new_v4(),
            ..original
        };
        assert_eq!(
            service.issue_terminal(gesture, &wrong_pane, expiry).err(),
            Some(Status::Stale)
        );
    }
    assert_eq!(count, 2);
    let mut wrong = fixture.terminal(SaveTargetV1::SuPassword);
    wrong.instance_id = "other-instance".into();
    assert_eq!(
        service
            .issue_terminal(Uuid::new_v4(), &wrong, deadline())
            .err(),
        Some(Status::Stale)
    );
    assert_eq!(secrets::get_secret(&secrets::host_su_account(HOST)), None);
    fixture.assert_durable_files_redacted();
}

#[test]
fn terminal_rejects_changed_live_endpoint_expiry_cancellation_and_same_name_recreation() {
    let fixture = Fixture::new(None, None);
    let service = CredentialUseService::new(INSTANCE.into());
    let original = fixture.terminal(SaveTargetV1::LoginPassword);
    let changed = [
        TerminalCredentialContext {
            native_session: Uuid::new_v4(),
            ..original.clone()
        },
        TerminalCredentialContext {
            window: Uuid::new_v4(),
            ..original.clone()
        },
        TerminalCredentialContext {
            pane: Uuid::new_v4(),
            ..original.clone()
        },
        TerminalCredentialContext {
            terminal_id: Uuid::new_v4(),
            ..original.clone()
        },
        TerminalCredentialContext {
            connection_generation: 2,
            ..original.clone()
        },
        TerminalCredentialContext {
            purpose: SaveTargetV1::SuPassword,
            ..original.clone()
        },
    ];
    for current in changed {
        let action = service
            .issue_terminal(Uuid::new_v4(), &original, deadline())
            .unwrap();
        assert_eq!(
            service.use_terminal(
                &action,
                &current,
                no_send(Context::Terminal(current.clone()))
            ),
            Status::Stale
        );
        assert_eq!(
            service.use_terminal(
                &action,
                &original,
                no_send(Context::Terminal(original.clone()))
            ),
            Status::Stale
        );
    }
    let action = service
        .issue_terminal(Uuid::new_v4(), &original, deadline())
        .unwrap();
    let wrong_sink = TerminalCredentialContext {
        pane: Uuid::new_v4(),
        ..original.clone()
    };
    assert_eq!(
        service.use_terminal(&action, &original, no_send(Context::Terminal(wrong_sink))),
        Status::Stale
    );
    let action = service
        .issue_terminal(Uuid::new_v4(), &original, deadline())
        .unwrap();
    let other = CredentialUseService::new(INSTANCE.into());
    assert_eq!(
        other.use_terminal(
            &action,
            &original,
            no_send(Context::Terminal(original.clone()))
        ),
        Status::Stale
    );
    assert_eq!(service.cancel(&action), Status::Cancelled);
    assert_eq!(
        service.use_terminal(
            &action,
            &original,
            no_send(Context::Terminal(original.clone()))
        ),
        Status::Cancelled
    );
    assert_eq!(
        service
            .issue_terminal(Uuid::new_v4(), &original, Instant::now())
            .err(),
        Some(Status::Expired)
    );
    let action = service
        .issue_terminal(Uuid::new_v4(), &original, deadline())
        .unwrap();
    let before = core::list_hosts_core()
        .unwrap()
        .into_iter()
        .find(|host| host.name == HOST)
        .unwrap();
    core::remove_host_core(HOST).unwrap();
    core::create_host_with_privilege_core(before, None).unwrap();
    assert_eq!(
        service.use_terminal(
            &action,
            &original,
            no_send(Context::Terminal(original.clone()))
        ),
        Status::Stale
    );
    assert_eq!(
        HostCredentialBinding::capture(HOST, "different-user").err(),
        Some(HostCredentialError::Stale)
    );
}

#[test]
fn terminal_keeps_missing_locked_mismatched_and_unsafe_values_distinct() {
    let fixture = Fixture::new(None, Some("AUTH12B_SYNTHETIC\nSECOND_LINE"));
    let service = CredentialUseService::new(INSTANCE.into());
    let use_password = |purpose| {
        let terminal = fixture.terminal(purpose);
        let action = service
            .issue_terminal(Uuid::new_v4(), &terminal, deadline())
            .unwrap();
        service.use_terminal(
            &action,
            &terminal,
            no_send(Context::Terminal(terminal.clone())),
        )
    };
    assert_eq!(use_password(SaveTargetV1::LoginPassword), Status::Missing);
    assert_eq!(use_password(SaveTargetV1::SuPassword), Status::Unavailable);
    let path = fixture.0.join("hosts.json");
    let mut hosts: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    hosts["hosts"][0]["su_password"]["credential"]["reference"] =
        serde_json::json!(secrets::tagged_secret_ref(&"e".repeat(22)));
    std::fs::write(&path, serde_json::to_vec(&hosts).unwrap()).unwrap();
    assert_eq!(use_password(SaveTargetV1::SuPassword), Status::Unavailable);
    fixture.replace_su(SU);
    secrets::clear_bound_password_test_store();
    assert_eq!(use_password(SaveTargetV1::SuPassword), Status::Unavailable);
}

async fn permit(
    fixture: &Fixture,
    method: PrivilegeMethodV1,
    task_id: &str,
) -> (AuthorizedManagedOperation, ManagedContext) {
    save_approval_posture(ApprovalPosture::Full).unwrap();
    let (_, verifier) = desktop_review_channel(INSTANCE.into());
    let limiter = tokio::sync::Mutex::new(ExecutionLimiter::new(ExecutionLimitConfig::default()));
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);
    let context = ManagedContext {
        source: ManagedSource::Mcp,
        host: HOST.into(),
        login_account: USER.into(),
        host_tags: Vec::new(),
        risk_override: None,
        ai_allowed: true,
        scope: None,
        route_revision: "auth12b-fixture-route".into(),
        authorization_revision: "auth12b-fixture-authz".into(),
        credential_revision: fixture.bound().revision().into(),
        supported_methods: vec![ManagedMethodSupport {
            method,
            output_modes: vec![OutputModeV1::Separate, OutputModeV1::Combined],
        }],
    };
    let request = PrivilegedTaskRequestV1 {
        request_id: task_id.into(),
        host: HOST.into(),
        command: "whoami".into(),
        method,
        timeout_secs: None,
        required_output_mode: None,
        reason: None,
        change_id: None,
        side_effect: None,
    };
    match authorizer
        .admit(task_id, &request, &context, Utc::now())
        .await
    {
        ManagedAdmission::Authorized(permit) => {
            permit.recheck(&context).await.unwrap();
            (*permit, context)
        }
        _ => panic!("fixture task failed AUTH-06 admission"),
    }
}

async fn task(
    permit: &AuthorizedManagedOperation,
    current: &ManagedContext,
    fixture: &Fixture,
    account: &str,
) -> TaskCredentialContext {
    TaskCredentialContext::authorized(
        permit,
        current,
        "fixture-caller",
        Uuid::new_v4(),
        fixture.bound(),
        account,
        deadline(),
    )
    .await
    .unwrap()
}

#[tokio::test]
async fn approved_task_uses_right_account_and_cannot_spend_another_tasks_or_terminals_action() {
    let fixture = Fixture::new(Some(SSH), Some(SU));
    let service = CredentialUseService::new(INSTANCE.into());
    let (sudo, sudo_current) = permit(&fixture, PrivilegeMethodV1::Sudo, "task-1").await;
    let (su, su_current) = permit(&fixture, PrivilegeMethodV1::Su, "task-2").await;
    assert_eq!(
        TaskCredentialContext::authorized(
            &sudo,
            &sudo_current,
            "fixture-caller",
            Uuid::new_v4(),
            fixture.bound(),
            "root",
            deadline(),
        )
        .await
        .err(),
        Some(Status::Stale),
    );
    assert_eq!(
        TaskCredentialContext::authorized(
            &su,
            &su_current,
            "fixture-caller",
            Uuid::new_v4(),
            fixture.bound(),
            USER,
            deadline(),
        )
        .await
        .err(),
        Some(Status::Stale),
    );
    let sudo = task(&sudo, &sudo_current, &fixture, USER).await;
    let su = task(&su, &su_current, &fixture, "root").await;
    let stale = service.issue_task(&sudo).unwrap();
    assert_eq!(
        service.use_task(&stale, &su, no_send(Context::Task(su.clone()))),
        Status::Stale
    );
    let action = service.issue_task(&su).unwrap();
    let terminal = fixture.terminal(SaveTargetV1::SuPassword);
    let term_action = service
        .issue_terminal(Uuid::new_v4(), &terminal, deadline())
        .unwrap();
    assert_eq!(
        service.use_task(&term_action, &su, no_send(Context::Task(su.clone()))),
        Status::Stale
    );
    let mut count = 0;
    assert_eq!(
        service.use_task(
            &action,
            &su,
            sink(
                Context::Task(su.clone()),
                SU,
                &mut count,
                DeliveryReceipt::Sent
            )
        ),
        Status::Sent
    );
    assert_eq!(
        service.use_task(&action, &su, no_send(Context::Task(su.clone()))),
        Status::Sent
    );
    assert_eq!(
        service.use_task(&stale, &sudo, no_send(Context::Task(sudo.clone()))),
        Status::Stale
    );
    assert_eq!(count, 1);
}

#[tokio::test]
async fn desktop_saved_intent_is_one_shot_and_otp_is_manual_only() {
    let fixture = Fixture::new(Some(SSH), Some(SU));
    let (sudo, sudo_current) = permit(&fixture, PrivilegeMethodV1::Sudo, "task-1").await;
    let context = task(&sudo, &sudo_current, &fixture, USER).await;
    let (waiter, desk) = PrivilegePromptWaiter::new(INSTANCE.into());
    let task_id = sudo.audit().task_id.clone();
    let plan_id = sudo.audit().plan_id.to_string();
    let plan = sudo.audit().plan.clone();
    let pending = waiter
        .register_bound_password(
            task_id.clone(),
            plan_id.clone(),
            plan.clone(),
            context.clone(),
            true,
        )
        .unwrap();
    let item = desk.credential_snapshot().pop().unwrap();
    assert_eq!(item.saved_choice, Some(SaveTargetV1::LoginPassword));
    assert_eq!(
        desk.use_saved(&item.prompt.binding),
        Ok(DesktopPromptReceiptV1::Received)
    );
    assert_eq!(
        desk.use_saved(&item.prompt.binding),
        Ok(DesktopPromptReceiptV1::AlreadyHandled)
    );
    assert_eq!(
        desk.respond(
            &item.prompt.binding,
            Zeroizing::new(REPLACEMENT.into()),
            false
        ),
        Ok(DesktopPromptReceiptV1::AlreadyHandled)
    );
    let mut answer = pending.wait().await.unwrap();
    assert!(answer.requested_saved());
    let service = CredentialUseService::new(INSTANCE.into());
    let mut count = 0;
    assert_eq!(
        answer.use_saved_once(
            &service,
            &context,
            sink(
                Context::Task(context.clone()),
                SSH,
                &mut count,
                DeliveryReceipt::Sent
            )
        ),
        Ok(Status::Sent)
    );
    assert_eq!(
        answer
            .finish_bound(AuthenticationOutcome::Confirmed, &context)
            .unwrap(),
        SaveResult::NotRequested
    );
    assert_eq!(count, 1);

    let otp = waiter
        .register(
            task_id,
            plan_id,
            plan,
            ChallengeKindV1::OneTimeCode,
            deadline(),
            None,
        )
        .unwrap();
    let binding = desk.pending_snapshot().pop().unwrap().binding;
    assert!(desk.credential_snapshot().is_empty());
    assert_eq!(
        desk.use_saved(&binding),
        Err(SubmissionError::SavedNotAllowed)
    );
    assert_eq!(
        desk.respond(&binding, Zeroizing::new("123456".into()), true),
        Err(SubmissionError::SaveNotAllowed)
    );
    desk.cancel(&binding).unwrap();
    assert!(otp.wait().await.is_err());
}

#[tokio::test]
async fn desktop_writeback_requires_confirmation_intent_and_the_original_revision() {
    let fixture = Fixture::new(None, Some(SU));
    let (sudo, sudo_current) = permit(&fixture, PrivilegeMethodV1::Sudo, "task-1").await;
    let (waiter, desk) = PrivilegePromptWaiter::new(INSTANCE.into());

    for outcome in [
        AuthenticationOutcome::Unknown,
        AuthenticationOutcome::Confirmed,
    ] {
        let context = task(&sudo, &sudo_current, &fixture, USER).await;
        let pending = waiter
            .register_bound_password(
                sudo.audit().task_id.clone(),
                sudo.audit().plan_id.to_string(),
                sudo.audit().plan.clone(),
                context.clone(),
                true,
            )
            .unwrap();
        let item = desk.credential_snapshot().pop().unwrap();
        assert_eq!(item.saved_choice, None);
        assert_eq!(item.credential_state, CredentialStateV1::NotConfigured);
        assert_eq!(
            desk.respond(
                &item.prompt.binding,
                Zeroizing::new(REPLACEMENT.into()),
                true
            ),
            Ok(DesktopPromptReceiptV1::Received)
        );
        let mut answer = pending.wait().await.unwrap();
        answer
            .use_once(|value| assert!(value == REPLACEMENT))
            .unwrap();
        let saved = answer.finish_bound(outcome, &context).unwrap();
        if outcome == AuthenticationOutcome::Unknown {
            assert_eq!(saved, SaveResult::AuthenticationUnconfirmed);
            assert_eq!(
                fixture.bound().state(SaveTargetV1::LoginPassword),
                Ok(CredentialStateV1::NotConfigured)
            );
        } else {
            assert_eq!(saved, SaveResult::Saved);
            fixture
                .bound()
                .with_password(SaveTargetV1::LoginPassword, |value| {
                    assert!(value == REPLACEMENT)
                })
                .unwrap();
        }
    }

    let (su, su_current) = permit(&fixture, PrivilegeMethodV1::Su, "task-2").await;
    let context = task(&su, &su_current, &fixture, "root").await;
    let pending = waiter
        .register_bound_password(
            su.audit().task_id.clone(),
            su.audit().plan_id.to_string(),
            su.audit().plan.clone(),
            context.clone(),
            false,
        )
        .unwrap();
    let item = desk.credential_snapshot().pop().unwrap();
    assert_eq!(item.saved_choice, None);
    assert_eq!(
        desk.respond(
            &item.prompt.binding,
            Zeroizing::new(REPLACEMENT.into()),
            true
        ),
        Err(SubmissionError::ReplacementNotAllowed)
    );
    assert_eq!(
        desk.respond_with_replacement(
            &item.prompt.binding,
            Zeroizing::new(REPLACEMENT.into()),
            true,
            true
        ),
        Ok(DesktopPromptReceiptV1::Received)
    );
    let mut answer = pending.wait().await.unwrap();
    answer
        .use_once(|value| assert!(value == REPLACEMENT))
        .unwrap();
    fixture.replace_su("AUTH12B_SYNTHETIC_NEWER");
    assert_eq!(
        answer
            .finish_bound(AuthenticationOutcome::Confirmed, &context)
            .unwrap(),
        SaveResult::Failed(HostCredentialError::Stale)
    );
    fixture
        .bound()
        .with_password(SaveTargetV1::SuPassword, |value| {
            assert!(value == "AUTH12B_SYNTHETIC_NEWER")
        })
        .unwrap();
}
