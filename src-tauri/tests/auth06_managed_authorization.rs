use agent2ssh::{
    approval::{
        approval_poll, approval_request, approval_respond,
        managed::{desktop_review_channel, DesktopReviewDecision, DesktopReviewIssuer},
        save_approval_posture, ApprovalPosture, ApprovalStatus,
    },
    execution_control::{
        authorize_command_with_approval,
        managed::{
            AuthorizedManagedOperation, ManagedAdmission, ManagedAuthorizer, ManagedContext,
            ManagedFailure, ManagedMethodSupport, ManagedReviewResult, ManagedSource,
            PendingManagedApproval,
        },
        CommandAuthorizationInput,
    },
    gate::{save_execution_gate, ExecutionGateMode},
    limits::{ExecutionLimitConfig, ExecutionLimiter},
    privilege_contract::{
        ApprovalBasisV1, ApprovalRewriteV1, OperationPreviewV1, OutputModeV1, PreviewDecisionV1,
        PrivilegeErrorCodeV1 as ErrorCode, PrivilegeMethodV1, PrivilegedTaskRequestV1,
    },
    remote::DaemonScope,
    store::CONFIG_DIR_ENV,
    types::RiskLevel,
};
use chrono::{TimeDelta, Utc};
use serde_json::{json, Value};
use serial_test::serial;
use std::ffi::OsString;
use tempfile::TempDir;
use tokio::sync::Mutex;
use uuid::Uuid;

struct TestConfig {
    path: TempDir,
    previous: Option<OsString>,
}

impl TestConfig {
    fn new() -> Self {
        let path = TempDir::new().unwrap();
        let previous = std::env::var_os(CONFIG_DIR_ENV);
        std::env::set_var(CONFIG_DIR_ENV, path.path());
        Self { path, previous }
    }

    fn write(&self, file: &str, text: &str) {
        std::fs::write(self.path.path().join(file), text).unwrap();
    }
}

impl Drop for TestConfig {
    fn drop(&mut self) {
        match &self.previous {
            Some(previous) => std::env::set_var(CONFIG_DIR_ENV, previous),
            None => std::env::remove_var(CONFIG_DIR_ENV),
        }
    }
}

fn fixtures() -> Value {
    serde_json::from_str(include_str!("fixtures/privilege-v1.json")).unwrap()
}

fn request(name: &str) -> PrivilegedTaskRequestV1 {
    serde_json::from_value(fixtures()["requests"][name].clone()).unwrap()
}

fn context() -> ManagedContext {
    ManagedContext {
        source: ManagedSource::Mcp,
        host: "contract-host".into(),
        login_account: "example-user".into(),
        host_tags: vec!["fixture".into()],
        risk_override: None,
        ai_allowed: true,
        scope: None,
        route_revision: "synthetic-route-v1".into(),
        credential_revision: "synthetic-credential-v1".into(),
        authorization_revision: "synthetic-permission-v1".into(),
        supported_methods: vec![
            ManagedMethodSupport {
                method: PrivilegeMethodV1::Sudo,
                output_modes: vec![OutputModeV1::Separate],
            },
            ManagedMethodSupport {
                method: PrivilegeMethodV1::Su,
                output_modes: vec![OutputModeV1::Combined],
            },
        ],
    }
}

fn limiter() -> Mutex<ExecutionLimiter> {
    Mutex::new(ExecutionLimiter::new(ExecutionLimitConfig::default()))
}

fn pending(admission: ManagedAdmission) -> PendingManagedApproval {
    match admission {
        ManagedAdmission::AwaitingReview(pending) => *pending,
        ManagedAdmission::Rejected(audit) => panic!("unexpected denial: {:?}", audit.failure),
        ManagedAdmission::Authorized(_) => panic!("unexpected mode skip"),
    }
}

fn rejection(admission: ManagedAdmission) -> ManagedFailure {
    match admission {
        ManagedAdmission::Rejected(audit) => audit.failure.expect("rejection code"),
        _ => panic!("expected admission rejection"),
    }
}

fn review_rejection(resolution: ManagedReviewResult) -> ManagedFailure {
    match resolution {
        ManagedReviewResult::Rejected(audit) => audit.failure.expect("rejection code"),
        _ => panic!("expected review rejection"),
    }
}

fn authorized(admission: ManagedAdmission) -> AuthorizedManagedOperation {
    match admission {
        ManagedAdmission::Authorized(authorized) => *authorized,
        _ => panic!("expected mode skip"),
    }
}

#[derive(Default)]
struct FakeExecutor {
    authentications: usize,
    business_commands: Vec<String>,
}

impl FakeExecutor {
    async fn run(
        &mut self,
        grant: AuthorizedManagedOperation,
        context: &ManagedContext,
    ) -> Result<(), ManagedFailure> {
        grant.recheck(context).await?;
        self.authentications += 1;
        let command = grant.release_business_command(context).await?;
        assert_eq!(command.route_revision(), context.route_revision);
        assert_eq!(command.credential_revision(), context.credential_revision);
        self.business_commands.push(command.plan().command.clone());
        Ok(())
    }

    async fn submit(
        &mut self,
        admission: ManagedAdmission,
        context: &ManagedContext,
    ) -> Result<Option<PendingManagedApproval>, ManagedFailure> {
        match admission {
            ManagedAdmission::AwaitingReview(pending) => Ok(Some(*pending)),
            ManagedAdmission::Authorized(grant) => {
                self.run(*grant, context).await?;
                Ok(None)
            }
            ManagedAdmission::Rejected(audit) => Err(audit.failure.expect("rejection code")),
        }
    }

    fn assert_idle(&self) {
        assert_eq!(self.authentications, 0);
        assert!(self.business_commands.is_empty());
    }
}

async fn approve(
    authorizer: &ManagedAuthorizer<'_>,
    issuer: &DesktopReviewIssuer,
    pending: &mut PendingManagedApproval,
    context: &ManagedContext,
    decision: DesktopReviewDecision,
) -> ManagedReviewResult {
    let proof = issuer.record_user_decision(pending.view().unwrap().clone(), decision);
    authorizer
        .apply_review(pending, proof, context, Utc::now())
        .await
}

#[tokio::test]
#[serial]
async fn preview_matches_frozen_examples_and_modes_keep_the_human_requirement() {
    let config = TestConfig::new();
    config.write(
        "approval_policies.toml",
        "[[policies]]\nname = 'automatic for ordinary execution'\nrequires_approval = false\n",
    );
    let mut context = context();
    let limiter = limiter();
    let (issuer, verifier) = desktop_review_channel("daemon-fixture".into());
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);

    for (fixture_request, fixture_preview) in [("sudo_default", "sudo"), ("su_explicit", "su")] {
        let mut request = request(fixture_request);
        let expected: OperationPreviewV1 =
            serde_json::from_value(fixtures()["previews"][fixture_preview].clone()).unwrap();
        request.reason = expected.plan.reason.clone();
        request.change_id = expected.plan.change_id.clone();
        request.side_effect = expected.plan.side_effect.clone();

        for (mode, override_level) in [
            (ApprovalPosture::Ask, Some(RiskLevel::Low)),
            (ApprovalPosture::Auto, Some(RiskLevel::Medium)),
            (ApprovalPosture::Full, Some(RiskLevel::Low)),
        ] {
            save_approval_posture(mode).unwrap();
            context.risk_override = override_level;
            let preview = authorizer.preview(&request, &context).await;
            assert!(preview.failure.is_none());
            let mut expected = expected.clone();
            let mut executor = FakeExecutor::default();
            let admission = authorizer
                .admit("task-fixture", &request, &context, Utc::now())
                .await;
            let grant = if mode == ApprovalPosture::Full {
                expected.decision = PreviewDecisionV1::Allowed;
                assert_eq!(preview.preview, expected);
                let grant = authorized(admission);
                assert_eq!(
                    grant.audit().approval_basis,
                    Some(ApprovalBasisV1::ModeSkipped)
                );
                assert!(grant.audit().approval_id.is_none());
                grant
            } else {
                assert_eq!(preview.preview, expected);
                let mut pending = pending(admission);
                assert_eq!(pending.view().unwrap().preview, expected);
                executor.assert_idle();
                let result = approve(
                    &authorizer,
                    &issuer,
                    &mut pending,
                    &context,
                    DesktopReviewDecision::Approve,
                )
                .await;
                assert!(pending.view().is_none());
                let ManagedReviewResult::Authorized(grant) = result else {
                    panic!("trusted review should authorize this fixture");
                };
                assert_eq!(
                    grant.audit().approval_basis,
                    Some(ApprovalBasisV1::UserApproved)
                );
                assert!(grant.audit().approval_id.is_some());
                *grant
            };
            executor.run(grant, &context).await.unwrap();
            assert_eq!(executor.authentications, 1);
            assert_eq!(executor.business_commands, ["id"]);
        }
    }
}

#[tokio::test]
#[serial]
async fn force_source_and_stdin_are_refused_on_managed_requests_and_ordinary_force_still_works() {
    let _config = TestConfig::new();
    for (field, value) in [
        ("force", json!(true)),
        ("source", json!("desktop")),
        ("human_approved", json!(true)),
        ("stdin", json!("synthetic-stdin")),
    ] {
        let mut wire_request = fixtures()["requests"]["sudo_default"].clone();
        wire_request[field] = value;
        assert!(
            serde_json::from_value::<PrivilegedTaskRequestV1>(wire_request).is_err(),
            "{field}"
        );
    }

    let ordinary = CommandAuthorizationInput {
        auth_scope: &None,
        source: "mcp",
        host: "ordinary-fixture",
        tags: &[],
        risk_override: None,
        command: "sudo id",
        force: true,
        reason: None,
        change_id: None,
        side_effect: None,
        human_approved: false,
    };
    let result = authorize_command_with_approval(ordinary.clone(), |_| async {
        panic!("ordinary ask force should skip the card")
    })
    .await
    .unwrap();
    assert_eq!(result.risk, RiskLevel::High);
    assert!(!result.approved_by_human);

    let ordinary_id = approval_request(ordinary.host, "id", RiskLevel::Low).await;
    approval_respond(ordinary_id, true).await.unwrap();
    assert_eq!(
        approval_poll(ordinary_id).await,
        Some(ApprovalStatus::Approved)
    );
}

#[tokio::test]
#[serial]
async fn every_mode_enforces_gate_limit_ai_scope_and_blocked_rules() {
    let config = TestConfig::new();
    config.write(
        "risk_rules.toml",
        "[blocked]\npatterns = ['sudo whoami', 'false']\n",
    );
    let limiter = limiter();
    let (_, verifier) = desktop_review_channel("daemon-fixture".into());
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);
    let request = request("sudo_default");

    for mode in [
        ApprovalPosture::Ask,
        ApprovalPosture::Auto,
        ApprovalPosture::Full,
    ] {
        save_approval_posture(mode).unwrap();
        let mut changed = context();
        let mut operation = request.clone();
        let cases = [
            ("gate", ErrorCode::GatePaused),
            ("ai", ErrorCode::PolicyDenied),
            ("host", ErrorCode::PolicyDenied),
            ("tag", ErrorCode::PolicyDenied),
            ("business_denied", ErrorCode::PolicyDenied),
            ("managed_denied", ErrorCode::PolicyDenied),
            ("ordinary_only", ErrorCode::PolicyDenied),
            ("business_blocked", ErrorCode::CommandBlocked),
            ("managed_blocked", ErrorCode::CommandBlocked),
            ("override_blocked", ErrorCode::CommandBlocked),
            ("limits", ErrorCode::RateLimited),
        ];
        for (case, expected) in cases {
            match case {
                "gate" => {
                    save_execution_gate(ExecutionGateMode::Paused, None, None).unwrap();
                }
                "ai" => changed.ai_allowed = false,
                "host" => {
                    changed.scope = Some(DaemonScope {
                        allowed_hosts: vec!["another-host".into()],
                        ..DaemonScope::default()
                    })
                }
                "tag" => {
                    changed.scope = Some(DaemonScope {
                        allowed_tags: vec!["another-tag".into()],
                        ..DaemonScope::default()
                    })
                }
                "business_denied" => {
                    changed.scope = Some(DaemonScope {
                        denied_commands: vec!["id".into()],
                        ..DaemonScope::default()
                    })
                }
                "managed_denied" => {
                    changed.scope = Some(DaemonScope {
                        denied_commands: vec!["sudo *".into()],
                        ..DaemonScope::default()
                    })
                }
                "ordinary_only" => {
                    changed.scope = Some(DaemonScope {
                        allowed_commands: vec!["id".into()],
                        ..DaemonScope::default()
                    })
                }
                "business_blocked" => {
                    operation.command = "false".into();
                    changed.risk_override = Some(RiskLevel::Low);
                }
                "managed_blocked" => {
                    operation.command = "whoami".into();
                    changed.risk_override = Some(RiskLevel::Low);
                }
                "override_blocked" => changed.risk_override = Some(RiskLevel::Blocked),
                "limits" => {
                    config.write("execution_limits.toml", "default_source_per_minute = 1\n")
                }
                _ => unreachable!(),
            }
            let preview = authorizer.preview(&operation, &changed).await;
            assert_eq!(preview.preview.decision, PreviewDecisionV1::Rejected);
            let preview_failure = preview.failure.unwrap();
            assert_eq!(preview_failure.code, expected, "{mode:?} {case}");
            let mut executor = FakeExecutor::default();
            let admission = authorizer
                .admit(case, &operation, &changed, Utc::now())
                .await;
            let actual = executor
                .submit(admission, &changed)
                .await
                .err()
                .expect("guard must reject the managed operation");
            assert_eq!(actual.code, expected, "{mode:?} {case}");
            assert_eq!(actual.detail, preview_failure.detail, "{mode:?} {case}");
            let detail = match case {
                "ai" => Some("host_requires_human_operator"),
                "host" | "tag" | "business_denied" => Some("business_command_outside_scope"),
                "managed_denied" | "ordinary_only" => Some("managed_operation_outside_scope"),
                "business_blocked" => Some("business_command_blocked"),
                "managed_blocked" => Some("managed_operation_blocked"),
                "override_blocked" => Some("host_risk_override_blocked"),
                _ => None,
            };
            assert_eq!(actual.detail, detail, "{mode:?} {case}");
            if case == "limits" {
                let details = actual.limit.unwrap();
                assert_eq!(details.scope, "source:mcp rate");
                assert_eq!(details.limit, 1);
                assert!(details.retry_after_secs.is_some());
                std::fs::remove_file(config.path.path().join("execution_limits.toml")).unwrap();
            }
            executor.assert_idle();
            if case == "gate" {
                save_execution_gate(ExecutionGateMode::Active, None, None).unwrap();
            }
            changed = context();
            operation = request.clone();
        }
    }
}

#[tokio::test]
#[serial]
async fn ordinary_approval_and_unbound_desktop_replays_cannot_approve_a_managed_task() {
    let _config = TestConfig::new();
    let context = context();
    let limiter = limiter();
    let (issuer, verifier) = desktop_review_channel("daemon-fixture".into());
    let (foreign, _) = desktop_review_channel("daemon-fixture".into());
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);
    let request = request("sudo_default");
    let mut pending = pending(
        authorizer
            .admit("task", &request, &context, Utc::now())
            .await,
    );
    let view = pending.view().unwrap().clone();

    let ordinary_id = Uuid::parse_str(&view.approval_id).unwrap();
    assert!(approval_poll(ordinary_id).await.is_none());
    assert!(approval_respond(ordinary_id, true).await.is_err());

    let different_bindings = [
        (
            "another-daemon",
            "task",
            view.plan_id.as_str(),
            view.approval_id.as_str(),
        ),
        (
            "daemon-fixture",
            "another-task",
            view.plan_id.as_str(),
            view.approval_id.as_str(),
        ),
        (
            "daemon-fixture",
            "task",
            "another-plan",
            view.approval_id.as_str(),
        ),
        (
            "daemon-fixture",
            "task",
            view.plan_id.as_str(),
            "another-approval",
        ),
    ];
    for (instance, task, plan, approval) in different_bindings {
        let mut altered = view.clone();
        altered.daemon_instance_id = instance.into();
        altered.task_id = task.into();
        altered.plan_id = plan.into();
        altered.approval_id = approval.into();
        let spoof = issuer.record_user_decision(altered, DesktopReviewDecision::Approve);
        assert!(matches!(
            authorizer
                .apply_review(&mut pending, spoof, &context, Utc::now())
                .await,
            ManagedReviewResult::Unmatched
        ));
    }
    let fake = foreign.record_user_decision(view.clone(), DesktopReviewDecision::Approve);
    assert!(matches!(
        authorizer
            .apply_review(&mut pending, fake, &context, Utc::now())
            .await,
        ManagedReviewResult::Unmatched
    ));
    let mut altered = view.clone();
    altered.preview.plan.command = "id -u".into();
    let fake = issuer.record_user_decision(altered, DesktopReviewDecision::Approve);
    assert!(matches!(
        authorizer
            .apply_review(&mut pending, fake, &context, Utc::now())
            .await,
        ManagedReviewResult::Unmatched
    ));
    assert_eq!(pending.view(), Some(&view));

    let replay = issuer.record_user_decision(view.clone(), DesktopReviewDecision::Approve);
    let result = approve(
        &authorizer,
        &issuer,
        &mut pending,
        &context,
        DesktopReviewDecision::Reject,
    )
    .await;
    assert_eq!(review_rejection(result).code, ErrorCode::ApprovalRejected);
    assert!(matches!(
        authorizer
            .apply_review(&mut pending, replay, &context, Utc::now())
            .await,
        ManagedReviewResult::Unmatched
    ));
    FakeExecutor::default().assert_idle();
}

#[tokio::test]
#[serial]
async fn rewrite_rechecks_both_layers_and_one_admission_is_the_only_charge() {
    let config = TestConfig::new();
    config.write("execution_limits.toml", "default_source_per_minute = 1\n");
    config.write(
        "approval_policies.toml",
        r#"
[[policies]]
name = "existing sudo policy"
command_pattern = "sudo id *"
ttl_secs = 90

[[policies]]
name = "low-risk auto-approval"
command_pattern = "sudo id"
requires_approval = false
"#,
    );
    let mut context = context();
    context.risk_override = Some(RiskLevel::Low);
    context.scope = Some(DaemonScope {
        allowed_commands: vec!["id*".into(), "sudo id*".into()],
        ..DaemonScope::default()
    });
    let (issuer, verifier) = desktop_review_channel("daemon-fixture".into());
    let limiter = limiter();
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);
    let mut request = request("sudo_default");
    let fixture = fixtures()["approval_rewrite"].clone();
    let expected = serde_json::from_value::<agent2ssh::privilege_contract::OperationPlanV1>(
        fixture["after"].clone(),
    )
    .unwrap();
    request.reason.clone_from(&expected.reason);
    request.change_id.clone_from(&expected.change_id);
    request.side_effect.clone_from(&expected.side_effect);
    let rewrite: ApprovalRewriteV1 = serde_json::from_value(fixture["input"].clone()).unwrap();

    for _ in 0..2 {
        let preview = authorizer.preview(&request, &context).await;
        assert_eq!(
            preview.preview.decision,
            PreviewDecisionV1::ApprovalRequired
        );
    }
    let mut pending = pending(
        authorizer
            .admit("task-fixture", &request, &context, Utc::now())
            .await,
    );
    let view = pending.view().unwrap().clone();
    assert_eq!(view.preview.effective_risk, RiskLevel::High);
    assert!(pending.recheck(&context).await.is_none());
    let result = approve(
        &authorizer,
        &issuer,
        &mut pending,
        &context,
        DesktopReviewDecision::ApproveRewrite(rewrite),
    )
    .await;
    let ManagedReviewResult::Authorized(grant) = result else {
        panic!("the fixture rewrite should be authorized");
    };
    let audit = grant.audit().clone();
    assert_eq!(audit.plan, expected);
    assert_ne!(audit.plan_id.to_string(), view.plan_id);
    assert_eq!(
        audit.reviewed_plan_id.as_deref(),
        Some(view.plan_id.as_str())
    );
    assert_eq!(
        audit.approval_id.as_deref(),
        Some(view.approval_id.as_str())
    );
    assert_eq!(audit.matched_approval_policies, ["existing sudo policy"]);
    let audit_json = serde_json::to_string(&audit).unwrap();
    for revision in [
        &context.route_revision,
        &context.credential_revision,
        &context.authorization_revision,
    ] {
        assert!(!audit_json.contains(revision));
    }

    let mut executor = FakeExecutor::default();
    executor.run(*grant, &context).await.unwrap();
    assert_eq!(executor.authentications, 1);
    assert_eq!(executor.business_commands, ["id -u"]);
    let limit = rejection(
        authorizer
            .admit("second-task", &request, &context, Utc::now())
            .await,
    )
    .limit
    .unwrap();
    assert_eq!(limit.current, 1);
}

#[tokio::test]
#[serial]
async fn unsafe_rewrites_consume_the_review_without_releasing_the_old_command() {
    let _config = TestConfig::new();
    let limiter = limiter();
    let (issuer, verifier) = desktop_review_channel("daemon-fixture".into());
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);
    let request = request("sudo_default");

    for (new_command, denial, scope) in [
        (
            "id -u",
            ErrorCode::PolicyDenied,
            Some(DaemonScope {
                denied_commands: vec!["sudo id -u".into()],
                ..DaemonScope::default()
            }),
        ),
        (
            "id -G",
            ErrorCode::PolicyDenied,
            Some(DaemonScope {
                denied_commands: vec!["id -G".into()],
                ..DaemonScope::default()
            }),
        ),
        ("rm -rf /tmp/a2s-fixture", ErrorCode::CommandBlocked, None),
        ("rm -rf /", ErrorCode::CommandBlocked, None),
        ("id && whoami", ErrorCode::UnsupportedOperation, None),
    ] {
        let mut context = context();
        context.scope = scope;
        let mut pending = pending(
            authorizer
                .admit("task", &request, &context, Utc::now())
                .await,
        );
        let old = pending.view().unwrap().clone();
        let rewrite = ApprovalRewriteV1 {
            command: new_command.into(),
        };
        let result = approve(
            &authorizer,
            &issuer,
            &mut pending,
            &context,
            DesktopReviewDecision::ApproveRewrite(rewrite),
        )
        .await;
        assert_eq!(review_rejection(result).code, denial, "{new_command}");
        assert!(pending.view().is_none());
        let retry = issuer.record_user_decision(old, DesktopReviewDecision::Approve);
        assert!(matches!(
            authorizer
                .apply_review(&mut pending, retry, &context, Utc::now())
                .await,
            ManagedReviewResult::Unmatched
        ));
        FakeExecutor::default().assert_idle();
    }
}

#[tokio::test]
#[serial]
async fn live_route_scope_authorization_credentials_and_policy_invalidate_a_waiting_plan() {
    let config = TestConfig::new();
    let limiter = limiter();
    let (issuer, verifier) = desktop_review_channel("daemon-fixture".into());
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);
    let request = request("sudo_default");
    for change in [
        "route",
        "host",
        "account",
        "credentials",
        "permission",
        "scope",
        "source",
        "ai",
        "limits",
        "blocked",
        "full",
        "gate",
    ] {
        save_approval_posture(ApprovalPosture::Ask).unwrap();
        let mut context = context();
        let mut pending = pending(
            authorizer
                .admit("task", &request, &context, Utc::now())
                .await,
        );
        match change {
            "route" => context.route_revision.push('2'),
            "host" => context.host = "moved-host".into(),
            "account" => context.login_account = "changed-user".into(),
            "credentials" => context.credential_revision.push('2'),
            "permission" => context.authorization_revision.push('2'),
            "scope" => {
                context.scope = Some(DaemonScope {
                    denied_commands: vec!["id".into()],
                    ..DaemonScope::default()
                })
            }
            "source" => context.source = ManagedSource::Desktop,
            "ai" => context.ai_allowed = false,
            "limits" => config.write("execution_limits.toml", "default_source_per_minute = 1\n"),
            "blocked" => config.write("risk_rules.toml", "[blocked]\npatterns = ['id']\n"),
            "full" => save_approval_posture(ApprovalPosture::Full).unwrap(),
            "gate" => {
                save_execution_gate(ExecutionGateMode::Paused, None, None).unwrap();
            }
            _ => unreachable!(),
        }
        let expected = if change == "gate" {
            ErrorCode::GatePaused
        } else {
            ErrorCode::PlanChanged
        };
        if change == "scope" {
            let audit = pending.recheck(&context).await.unwrap();
            assert_eq!(audit.failure.unwrap().code, expected);
        } else {
            let result = approve(
                &authorizer,
                &issuer,
                &mut pending,
                &context,
                DesktopReviewDecision::Approve,
            )
            .await;
            assert_eq!(review_rejection(result).code, expected, "{change}");
        }
        assert!(pending.view().is_none());
        match change {
            "limits" => {
                std::fs::remove_file(config.path.path().join("execution_limits.toml")).unwrap()
            }
            "blocked" => std::fs::remove_file(config.path.path().join("risk_rules.toml")).unwrap(),
            "gate" => {
                save_execution_gate(ExecutionGateMode::Active, None, None).unwrap();
            }
            _ => (),
        }
        FakeExecutor::default().assert_idle();
    }
}

#[tokio::test]
#[serial]
async fn already_authorized_plan_rechecks_before_authentication_and_business_dispatch() {
    let _config = TestConfig::new();
    save_approval_posture(ApprovalPosture::Full).unwrap();
    let limiter = limiter();
    let (_, verifier) = desktop_review_channel("daemon-fixture".into());
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);
    let request = request("sudo_default");
    let context = context();
    let first = authorized(
        authorizer
            .admit("task", &request, &context, Utc::now())
            .await,
    );
    let second = authorized(
        authorizer
            .admit("task-next", &request, &context, Utc::now())
            .await,
    );
    second.recheck(&context).await.unwrap();

    let mut changed = context;
    changed.credential_revision.push('2');
    let mut executor = FakeExecutor::default();
    assert_eq!(
        executor.run(first, &changed).await.unwrap_err().code,
        ErrorCode::PlanChanged
    );
    executor.assert_idle();
    assert_eq!(
        second
            .release_business_command(&changed)
            .await
            .err()
            .expect("changed revision must prevent business dispatch")
            .code,
        ErrorCode::PlanChanged
    );
}

#[tokio::test]
#[serial]
async fn ttl_and_cancellation_close_the_review_and_leave_no_executable_grant() {
    let config = TestConfig::new();
    config.write(
        "approval_policies.toml",
        r#"
[[policies]]
name = "existing sudo policy"
command_pattern = "sudo *"
min_risk = "high"
ttl_secs = 21
"#,
    );
    let context = context();
    let limiter = limiter();
    let (issuer, verifier) = desktop_review_channel("daemon-fixture".into());
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);
    let request = request("sudo_default");
    let opened = Utc::now();
    let mut late = pending(authorizer.admit("late", &request, &context, opened).await);
    let view = late.view().unwrap().clone();
    assert_eq!(view.expires_at, opened + TimeDelta::seconds(21));
    assert!(late.expire(opened + TimeDelta::seconds(20)).is_none());
    let proof = issuer.record_user_decision(view.clone(), DesktopReviewDecision::Approve);
    assert_eq!(
        review_rejection(
            authorizer
                .apply_review(&mut late, proof, &context, view.expires_at)
                .await
        )
        .code,
        ErrorCode::ApprovalExpired
    );
    let mut abandoned = pending(
        authorizer
            .admit("abandoned", &request, &context, opened)
            .await,
    );
    assert_eq!(
        abandoned
            .expire(view.expires_at)
            .unwrap()
            .failure
            .unwrap()
            .code,
        ErrorCode::ApprovalExpired
    );
    let mut cancelled = pending(
        authorizer
            .admit("cancelled", &request, &context, opened)
            .await,
    );
    let proof = issuer.record_user_decision(
        cancelled.view().unwrap().clone(),
        DesktopReviewDecision::Approve,
    );
    assert_eq!(
        cancelled.cancel().unwrap().failure.unwrap().code,
        ErrorCode::OperationCancelled
    );
    assert!(cancelled.cancel().is_none());
    assert!(matches!(
        authorizer
            .apply_review(&mut cancelled, proof, &context, opened)
            .await,
        ManagedReviewResult::Unmatched
    ));
    FakeExecutor::default().assert_idle();
}

#[tokio::test]
#[serial]
async fn shape_host_method_and_output_require_support_before_execution() {
    let _config = TestConfig::new();
    save_approval_posture(ApprovalPosture::Full).unwrap();
    let mut context = context();
    let limiter = limiter();
    let (_, verifier) = desktop_review_channel("daemon-fixture".into());
    let authorizer = ManagedAuthorizer::new(&limiter, &verifier);
    let mut request = request("sudo_default");

    for text in [
        "sudo id",
        "su -c 'id'",
        "/usr/bin/sudo id",
        "env id",
        "sh -c 'id'",
        "xargs id",
        "id | cat",
        "id; whoami",
        "id &",
        "(id)",
        "id > file",
        "id $(whoami)",
        "echo \"$PATH\"",
        "echo *",
        "VAR=1 id",
        "id\nwhoami",
        "top",
        "id # comment",
        "",
        "-u root id",
    ] {
        request.command = text.into();
        let failure = rejection(
            authorizer
                .admit("task", &request, &context, Utc::now())
                .await,
        );
        assert_eq!(failure.code, ErrorCode::UnsupportedOperation, "{text:?}");
    }
    for text in [
        "id -u",
        "/usr/bin/id -u",
        "printf '%s' 'a && b'",
        "printf \"hello world\"",
    ] {
        request.command = text.into();
        let mut executor = FakeExecutor::default();
        let grant = authorized(
            authorizer
                .admit("literal", &request, &context, Utc::now())
                .await,
        );
        executor.run(grant, &context).await.unwrap();
        assert_eq!(executor.business_commands, [text]);
    }
    request.command = "id".into();
    request.required_output_mode = Some(OutputModeV1::Combined);
    assert_eq!(
        rejection(
            authorizer
                .admit("output", &request, &context, Utc::now())
                .await
        )
        .code,
        ErrorCode::UnsupportedOperation
    );
    request.required_output_mode = None;
    request.method = PrivilegeMethodV1::Su;
    context
        .supported_methods
        .retain(|support| support.method == PrivilegeMethodV1::Sudo);
    assert_eq!(
        rejection(
            authorizer
                .admit("unsupported-su", &request, &context, Utc::now())
                .await
        )
        .code,
        ErrorCode::UnsupportedOperation
    );
    request.method = PrivilegeMethodV1::Sudo;
    context.supported_methods.clear();
    assert_eq!(
        rejection(
            authorizer
                .admit("unsupported-sudo", &request, &context, Utc::now())
                .await
        )
        .code,
        ErrorCode::UnsupportedOperation
    );
    context = self::context();
    request.host = "local".into();
    context.host = request.host.clone();
    assert_eq!(
        rejection(
            authorizer
                .admit("local", &request, &context, Utc::now())
                .await
        )
        .code,
        ErrorCode::UnsupportedOperation
    );
}
