use super::*;
use agent2ssh::privilege_contract::{PrivilegeMethodV1, PrivilegeTargetV1};
use agent2ssh::remote::DaemonScope;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::sync::oneshot;

fn owner() -> AuthContext {
    AuthContext {
        scope: None,
        principal: [8; 32],
    }
}

fn submission(request_id: &str) -> Submission {
    Submission {
        request: serde_json::from_value(serde_json::json!({
            "request_id": request_id, "host": "fixture", "command": "printf business", "method": "su",
            "change_id": "fixture-change",
        })).unwrap(),
        plan: OperationPlanV1 {
            host: "fixture".into(), login_account: "login-fixture".into(),
            identity: OperationIdentityV1::Privileged { method: PrivilegeMethodV1::Su, target_account: PrivilegeTargetV1::Root },
            command: "printf business".into(), source: "mcp".into(),
            reason: None, change_id: Some("fixture-change".into()), side_effect: None,
        },
        binding_digest: [4; 32], risk: RiskLevel::High,
        setup_timeout: Duration::from_secs(10), business_timeout: Duration::from_secs(2),
    }
}

fn handle(task: Arc<Task>) -> ManagedTask {
    ManagedTask {
        task,
        auth: owner(),
        changed: Arc::new(Notify::new()),
    }
}

fn new_task(registry: &Registry) -> ManagedTask {
    let (task, created) =
        ManagedState::reserve(registry, &owner(), submission("managed-request")).unwrap();
    assert!(created);
    handle(task)
}

fn hour_later() -> DateTime<Utc> {
    Utc::now() + chrono::Duration::hours(1)
}

fn authenticate(task: &ManagedTask, output_mode: Option<OutputModeV1>) {
    task.connecting(ApprovalBasisV1::ModeSkipped, "printf business")
        .unwrap();
    task.begin_ssh_dispatch(output_mode).unwrap();
}

fn release_business(task: &ManagedTask) {
    authenticate(task, Some(OutputModeV1::Combined));
    task.authenticated().unwrap();
    task.begin_business_dispatch(OutputModeV1::Combined)
        .unwrap();
}

fn view(task: &ManagedTask) -> PrivilegeTaskViewV1 {
    let state = task.task.lock();
    state.managed.as_ref().unwrap().view(&task.task, &state)
}

fn assert_fixture(task: &ManagedTask, name: &str) {
    let fixtures: Value = serde_json::from_str(include_str!(
        "../../../../../tests/fixtures/privilege-v1.json"
    ))
    .unwrap();
    let mut expected: PrivilegeTaskViewV1 =
        serde_json::from_value(fixtures["tasks"][name].clone()).unwrap();
    let actual = view(task);
    expected.task_id.clone_from(&actual.task_id);
    expected.request_id.clone_from(&actual.request_id);
    if expected.waiting_user_until.is_some() {
        assert!(actual.waiting_user_until.is_some());
        expected.waiting_user_until = actual.waiting_user_until;
    }
    assert_eq!(actual, expected, "{name}");
}

fn payload(task: &ManagedTask) -> Value {
    task.task.result_payload(&task.task.lock()).unwrap()
}

#[tokio::test]
async fn managed_contract_tracks_approval_authentication_and_nonzero_business_result() {
    let registry = Registry::new();
    let task = new_task(&registry);
    let approval_id = Uuid::new_v4();
    let audit = run(task.clone(), ShutdownToken::new(), |worker| async move {
        worker.waiting_approval(approval_id, hour_later()).unwrap();
        assert_fixture(&worker, "awaiting_approval");
        worker
            .connecting(ApprovalBasisV1::UserApproved, "printf rewritten")
            .unwrap();
        worker
            .begin_ssh_dispatch(Some(OutputModeV1::Combined))
            .unwrap();
        let pending_until = worker.waiting_user(hour_later()).unwrap();
        assert!(pending_until <= Utc::now() + chrono::Duration::seconds(120));
        assert_eq!(
            payload(&worker)["waiting_user_until"],
            serde_json::json!(pending_until)
        );
        assert_eq!(
            worker.output(false, b"SYNTHETIC_AUTH_RESPONSE"),
            Err(Code::PlanChanged)
        );
        worker.resume_authentication().unwrap();
        assert_eq!(payload(&worker)["waiting_user_until"], Value::Null);
        worker.authenticated().unwrap();
        worker
            .begin_business_dispatch(OutputModeV1::Combined)
            .unwrap();
        worker.business_started().unwrap();
        worker.output(false, b"out").unwrap();
        worker.output(true, b"err").unwrap();
        WorkResult::Exited(1)
    })
    .await;
    assert_fixture(&task, "su_business_nonzero");
    let detail = payload(&task);
    assert_eq!(detail["status"], "failed");
    assert_eq!(detail["command"], "printf rewritten");
    assert_eq!(detail["result"]["stdout"], "outerr");
    assert_eq!(detail["result"]["stderr"], "");
    assert_eq!(detail["stdout_bytes"], 6);
    assert_eq!(detail["stderr_bytes"], 0);
    assert!(detail["error"].is_null());
    assert!(detail.get("error_code").is_none());
    assert!(!detail.to_string().contains("SYNTHETIC_AUTH_RESPONSE"));
    let projected = serde_json::to_value(audit).unwrap();
    assert_eq!(projected["task_id"], task.id());
    assert_eq!(projected["approval_id"], serde_json::json!(approval_id));
    assert_eq!(projected["authentication"], "accepted");
    assert_eq!(projected["exit_code"], 1);
    assert!(!projected.to_string().contains("SYNTHETIC_AUTH_RESPONSE"));
}

#[tokio::test]
async fn live_phases_project_to_existing_status_and_polling() {
    let registry = Registry::new();
    let task = new_task(&registry);
    assert_eq!(view(&task).status, TaskStatusV1::Queued);
    task.connecting(ApprovalBasisV1::ModeSkipped, "printf business")
        .unwrap();
    assert_fixture(&task, "connecting");
    task.begin_ssh_dispatch(None).unwrap();
    assert_fixture(&task, "authenticating");
    let task = new_task(&Registry::new());
    authenticate(&task, Some(OutputModeV1::Combined));
    task.waiting_user(hour_later()).unwrap();
    assert_fixture(&task, "awaiting_su_password");
    task.resume_authentication().unwrap();
    task.authenticated().unwrap();
    task.begin_business_dispatch(OutputModeV1::Combined)
        .unwrap();
    task.business_started().unwrap();
    assert_fixture(&task, "executing");
    task.output(false, b"1234").unwrap();
    let inner = task.task.lock();
    let page = inner.stdout.page(1, 2);
    assert_eq!(page["text"], "23");
    assert_eq!(page, inner.stdout.page(1, 2));
}

#[tokio::test]
async fn user_cancellation_is_phase_aware_and_idempotent() {
    for stage in 0..=6 {
        let registry = Registry::new();
        let task = new_task(&registry);
        let (ready, at_stage) = oneshot::channel();
        let background = tokio::spawn(run(
            task.clone(),
            ShutdownToken::new(),
            move |worker| async move {
                if stage >= 1 {
                    worker
                        .waiting_approval(Uuid::new_v4(), hour_later())
                        .unwrap();
                }
                if stage >= 2 {
                    worker
                        .connecting(ApprovalBasisV1::UserApproved, "printf business")
                        .unwrap();
                }
                if stage >= 3 {
                    worker.begin_ssh_dispatch(None).unwrap();
                }
                if stage >= 4 {
                    worker.waiting_user(hour_later()).unwrap();
                }
                if stage >= 5 {
                    worker.resume_authentication().unwrap();
                    worker.authenticated().unwrap();
                    worker
                        .begin_business_dispatch(OutputModeV1::Separate)
                        .unwrap();
                }
                if stage >= 6 {
                    worker.business_started().unwrap();
                }
                ready.send(worker).ok().unwrap();
                pending().await
            },
        ));
        let worker = at_stage.await.unwrap();
        task.task.stop().await;
        task.task.stop().await;
        let audit = background.await.unwrap();
        assert_eq!(
            view(&task).command_started,
            match stage {
                5 => CommandStartedV1::Unknown,
                6 => CommandStartedV1::Yes,
                _ => CommandStartedV1::No,
            }
        );
        assert_eq!(view(&task).dispatched, stage >= 3);
        assert_eq!(view(&task).outcome_unknown, stage >= 5);
        assert_eq!(
            view(&task).error_code,
            Some(if stage >= 5 {
                Code::RemoteOutcomeUnknown
            } else {
                Code::OperationCancelled
            })
        );
        assert_eq!(audit.termination, Some(Code::OperationCancelled));
        assert_eq!(view(&task).phase, None);
        assert_eq!(view(&task).waiting_user_until, None);
        assert!(worker.cancellation().is_cancelled_now());
        assert!(!worker
            .begin_business_dispatch(OutputModeV1::Separate)
            .is_ok());
        let before = payload(&task);
        task.task.stop().await;
        assert_eq!(payload(&task), before);
    }
}

#[tokio::test]
async fn revocation_checks_approval_id_and_preserves_uncertainty_after_release() {
    for release in [false, true] {
        let task = new_task(&Registry::new());
        let approval = Uuid::new_v4();
        let (ready, at_stage) = oneshot::channel();
        let running = tokio::spawn(run(
            task.clone(),
            ShutdownToken::new(),
            move |worker| async move {
                worker.waiting_approval(approval, hour_later()).unwrap();
                worker
                    .connecting(ApprovalBasisV1::UserApproved, "printf business")
                    .unwrap();
                if release {
                    worker.begin_ssh_dispatch(None).unwrap();
                    worker.authenticated().unwrap();
                    worker
                        .begin_business_dispatch(OutputModeV1::Separate)
                        .unwrap();
                }
                ready.send(worker).ok().unwrap();
                pending().await
            },
        ));
        let worker = at_stage.await.unwrap();
        assert!(!worker.revoke(Uuid::new_v4()).await);
        assert!(worker.revoke(approval).await);
        assert!(!worker.revoke(approval).await);
        let audit = running.await.unwrap();
        assert_eq!(audit.termination, Some(Code::PlanChanged));
        if release {
            let snapshot = view(&task);
            assert_eq!(snapshot.status, TaskStatusV1::Unknown);
            assert_eq!(snapshot.error_code, Some(Code::RemoteOutcomeUnknown));
            assert_eq!(snapshot.command_started, CommandStartedV1::Unknown);
            assert_eq!(snapshot.output_mode, Some(OutputModeV1::Separate));
            assert!(snapshot.outcome_unknown);
        } else {
            assert_fixture(&task, "plan_changed");
        }
    }
}

#[tokio::test]
async fn worker_checks_approval_expiry_before_connecting_and_prompt_expiry_before_resuming() {
    let approval = new_task(&Registry::new());
    run(
        approval.clone(),
        ShutdownToken::new(),
        |worker| async move {
            worker.waiting_approval(Uuid::new_v4(), Utc::now()).unwrap();
            assert_eq!(
                worker.connecting(ApprovalBasisV1::UserApproved, "printf business"),
                Err(Code::ApprovalExpired)
            );
            pending().await
        },
    )
    .await;
    assert_fixture(&approval, "approval_expired");

    let task = new_task(&Registry::new());
    let audit = run(task.clone(), ShutdownToken::new(), |worker| async move {
        authenticate(&worker, None);
        worker.waiting_user(Utc::now()).unwrap();
        assert_eq!(worker.resume_authentication(), Err(Code::AuthExpired));
        pending().await
    })
    .await;
    assert_fixture(&task, "user_input_expired");
    assert_eq!(audit.authentication, Authentication::Expired);
    assert_eq!(audit.execution_ms, None);
    assert_eq!(audit.dispatch_elapsed_ms, None);
}

#[tokio::test]
async fn execution_deadline_starts_on_confirmed_business_and_preserves_partial_output() {
    let registry = Registry::new();
    let mut input = submission("timing");
    input.business_timeout = Duration::from_millis(50);
    let task = handle(ManagedState::reserve(&registry, &owner(), input).unwrap().0);
    let audit = run(task.clone(), ShutdownToken::new(), |worker| async move {
        authenticate(&worker, Some(OutputModeV1::Separate));
        worker.waiting_user(hour_later()).unwrap();
        tokio::time::sleep(Duration::from_millis(60)).await;
        worker.resume_authentication().unwrap();
        worker.authenticated().unwrap();
        worker
            .begin_business_dispatch(OutputModeV1::Separate)
            .unwrap();
        worker.business_started().unwrap();
        worker.output(false, b"business stdout").unwrap();
        worker.output(true, b"business stderr").unwrap();
        pending().await
    })
    .await;
    let detail = payload(&task);
    assert_eq!(detail["status"], "timed_out");
    assert_eq!(detail["error"]["code"], "exec_timeout");
    assert_eq!(detail["error"]["details"]["process_stopped"], false);
    assert_eq!(detail["command_started"], "yes");
    assert_eq!(detail["outcome_unknown"], true);
    assert_eq!(detail["stdout_bytes"], 15);
    assert_eq!(detail["stderr_bytes"], 15);
    assert!(audit.wait_ms >= 60);
    assert!(audit.execution_ms.unwrap() >= 50);
    assert_eq!(audit.dispatch_elapsed_ms, None);
}

#[tokio::test]
async fn failed_or_interrupted_authentication_keeps_business_unstarted() {
    for failure in [
        Code::ApprovalRejected,
        Code::PolicyDenied,
        Code::GatePaused,
        Code::CommandBlocked,
        Code::SshAuthFailed,
        Code::AuthenticationFailed,
        Code::UnsupportedOperation,
    ] {
        let task = new_task(&Registry::new());
        let audit = run(task.clone(), ShutdownToken::new(), |worker| async move {
            if failure == Code::AuthenticationFailed {
                worker
                    .waiting_approval(Uuid::new_v4(), hour_later())
                    .unwrap();
                worker
                    .connecting(ApprovalBasisV1::UserApproved, "printf business")
                    .unwrap();
                worker.begin_ssh_dispatch(None).unwrap();
            }
            WorkResult::Failed(failure)
        })
        .await;
        let fixture = match failure {
            Code::ApprovalRejected => "approval_rejected",
            Code::PolicyDenied => "policy_denied",
            Code::GatePaused => "gate_paused",
            Code::CommandBlocked => "command_blocked",
            Code::SshAuthFailed => "login_failed",
            Code::AuthenticationFailed => "authentication_failed",
            Code::UnsupportedOperation => "unsupported",
            _ => unreachable!(),
        };
        assert_fixture(&task, fixture);
        assert_eq!(audit.execution_ms, None);
        assert_eq!(audit.dispatch_elapsed_ms, None);
        assert_eq!(audit.exit_code, None);
    }
}

#[tokio::test]
async fn rate_limit_preserves_structured_details() {
    let task = new_task(&Registry::new());
    run(task.clone(), ShutdownToken::new(), |_| async {
        WorkResult::RateLimited(ExecutionLimitRejection {
            scope: "source:mcp".into(),
            limit: 3,
            current: 3,
            retry_after_secs: Some(19),
        })
    })
    .await;
    assert_fixture(&task, "rate_limited");
    let details = &payload(&task)["error"]["details"];
    assert_eq!(details["scope"], "source:mcp");
    assert_eq!(details["limit"], 3);
    assert_eq!(details["retry_after_secs"], 19);
}

#[tokio::test]
async fn network_loss_retains_only_proven_business_state() {
    for stage in 0..=3 {
        let task = new_task(&Registry::new());
        let audit = run(task.clone(), ShutdownToken::new(), |worker| async move {
            if stage == 0 {
                worker
                    .connecting(ApprovalBasisV1::ModeSkipped, "printf business")
                    .unwrap();
            } else if stage == 1 {
                authenticate(&worker, None);
            } else {
                release_business(&worker);
                if stage == 3 {
                    worker.business_started().unwrap();
                }
            }
            WorkResult::Disconnected
        })
        .await;
        let snapshot = view(&task);
        assert_eq!(
            snapshot.command_started,
            match stage {
                0 | 1 => CommandStartedV1::No,
                2 => CommandStartedV1::Unknown,
                _ => CommandStartedV1::Yes,
            }
        );
        assert_eq!(snapshot.outcome_unknown, stage >= 2);
        assert_eq!(audit.dispatch_elapsed_ms.is_some(), stage == 2);
        assert_eq!(audit.execution_ms.is_some(), stage == 3);
    }
}

#[tokio::test]
async fn explicit_business_dispatch_refusal_proves_no_business_start() {
    let task = new_task(&Registry::new());
    let audit = run(task.clone(), ShutdownToken::new(), |worker| async move {
        release_business(&worker);
        assert_eq!(view(&worker).command_started, CommandStartedV1::Unknown);
        WorkResult::DispatchRefused
    })
    .await;
    assert_eq!(view(&task).command_started, CommandStartedV1::No);
    assert_eq!(view(&task).error_code, Some(Code::UnsupportedOperation));
    assert!(!view(&task).outcome_unknown);
    assert_eq!(audit.execution_ms, None);
    assert!(audit.dispatch_elapsed_ms.is_some());
}

#[tokio::test]
async fn shutdown_never_calls_a_queued_worker_and_closes_active_work() {
    let shutdown = ShutdownToken::new();
    shutdown.cancel().await;
    let queued = new_task(&Registry::new());
    run(queued.clone(), shutdown, |_| async {
        panic!("shutdown must not start the worker");
    })
    .await;
    assert_eq!(view(&queued).error_code, Some(Code::OperationCancelled));

    let task = new_task(&Registry::new());
    let shutdown = ShutdownToken::new();
    let (ready, started) = oneshot::channel();
    let running = tokio::spawn(run(task.clone(), shutdown.clone(), |worker| async move {
        release_business(&worker);
        ready.send(()).unwrap();
        pending().await
    }));
    started.await.unwrap();
    shutdown.cancel().await;
    let audit = running.await.unwrap();
    assert!(task.cancellation().is_cancelled_now());
    assert!(view(&task).outcome_unknown);
    assert_eq!(audit.termination, Some(Code::OperationCancelled));
}

#[tokio::test]
async fn stopped_channel_preserves_another_task_on_the_same_mock_connection() {
    struct MockChannel(Arc<AtomicUsize>);
    impl Drop for MockChannel {
        fn drop(&mut self) {
            self.0.fetch_sub(1, Ordering::SeqCst);
        }
    }
    let registry = Registry::new();
    let first = new_task(&registry);
    let second = handle(
        ManagedState::reserve(&registry, &owner(), submission("sibling"))
            .unwrap()
            .0,
    );
    let channels = Arc::new(AtomicUsize::new(2));
    let first_channel = MockChannel(channels.clone());
    let second_channel = MockChannel(channels.clone());
    let (first_ready, first_wait) = oneshot::channel();
    let (second_ready, second_wait) = oneshot::channel();
    let (second_complete, finish_second) = oneshot::channel();
    let one = tokio::spawn(run(
        first.clone(),
        ShutdownToken::new(),
        |worker| async move {
            let _channel = first_channel;
            release_business(&worker);
            first_ready.send(()).unwrap();
            pending().await
        },
    ));
    let two = tokio::spawn(run(
        second.clone(),
        ShutdownToken::new(),
        |worker| async move {
            let _channel = second_channel;
            release_business(&worker);
            worker.business_started().unwrap();
            second_ready.send(()).unwrap();
            finish_second.await.unwrap();
            worker.output(false, b"other task completed").unwrap();
            WorkResult::Exited(0)
        },
    ));
    first_wait.await.unwrap();
    second_wait.await.unwrap();
    first.task.stop().await;
    one.await.unwrap();
    assert_eq!(channels.load(Ordering::SeqCst), 1);
    assert!(!second.cancellation().is_cancelled_now());
    second_complete.send(()).unwrap();
    two.await.unwrap();
    assert_eq!(channels.load(Ordering::SeqCst), 0);
    assert_eq!(payload(&second)["result"]["stdout"], "other task completed");
}

#[test]
fn repeated_submissions_reserve_once_and_bind_the_original_plan() {
    let dir = tempfile::tempdir().unwrap();
    let registry = Arc::new(Registry::persistent(dir.path()));
    let threads: Vec<_> = (0..8)
        .map(|_| {
            let registry = registry.clone();
            std::thread::spawn(move || {
                ManagedState::reserve(&registry, &owner(), submission("one-request")).unwrap()
            })
        })
        .collect();
    let reservations: Vec<_> = threads
        .into_iter()
        .map(|thread| thread.join().unwrap())
        .collect();
    let task_id = &reservations[0].0.id;
    assert!(reservations.iter().all(|(task, _)| &task.id == task_id));
    assert_eq!(
        reservations.iter().filter(|(_, created)| *created).count(),
        1
    );

    for changed in 0..=4 {
        let mut other = submission("one-request");
        match changed {
            0 => other.binding_digest = [5; 32],
            1 => other.plan.login_account = "other-login".into(),
            2 => {
                other.request.method = PrivilegeMethodV1::Sudo;
                other.plan.identity = OperationIdentityV1::Privileged {
                    method: PrivilegeMethodV1::Sudo,
                    target_account: PrivilegeTargetV1::Root,
                };
            }
            3 => {
                other.plan.command = "true".into();
                other.request.command = "true".into();
            }
            _ => other.business_timeout += Duration::from_secs(1),
        }
        let error = ManagedState::reserve(&registry, &owner(), other)
            .err()
            .unwrap();
        assert_eq!(error.0, StatusCode::CONFLICT);
        assert_eq!(error.1.code.as_deref(), Some("request_id_conflict"));
    }
    let receipts = std::fs::read_to_string(dir.path().join("task_receipts.json")).unwrap();
    assert!(receipts.contains(task_id));
    assert!(!receipts.contains("printf business"));
    assert!(!receipts.contains("login-fixture"));
}

#[test]
fn mismatched_plan_attributes_are_rejected_before_persisting_a_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let registry = Registry::persistent(dir.path());
    for changed in 0..=5 {
        let mut input = submission("plan-check");
        match changed {
            0 => input.plan.host = "different-fixture".into(),
            1 => input.plan.command = "different-command".into(),
            2 => input.plan.identity = OperationIdentityV1::Login,
            3 => input.plan.reason = Some("different-reason".into()),
            4 => input.plan.change_id = None,
            _ => input.plan.side_effect = Some("different-side-effect".into()),
        }
        let error = ManagedState::reserve(&registry, &owner(), input)
            .err()
            .unwrap();
        assert_eq!(error.0, StatusCode::BAD_REQUEST);
        assert_eq!(error.1.code.as_deref(), Some("plan_changed"));
        assert!(registry.lock().is_empty());
        assert!(!dir.path().join("task_receipts.json").exists());
    }
    assert!(
        ManagedState::reserve(&registry, &owner(), submission("plan-check"))
            .unwrap()
            .1
    );
}

#[test]
fn expired_and_restarted_tasks_have_only_the_original_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let registry = Registry::persistent(dir.path());
    let task = new_task(&registry);
    release_business(&task);
    finish(&task.task, WorkResult::Disconnected);
    task.task.lock().finished_at = Some(Instant::now() - RETENTION);
    for registry in [registry, Registry::persistent(dir.path())] {
        let error = ManagedState::reserve(&registry, &owner(), submission("managed-request"))
            .err()
            .unwrap();
        assert_eq!(error.0, StatusCode::CONFLICT);
        assert_eq!(error.1.code.as_deref(), Some("remote_outcome_unknown"));
        let details = error.1.details.as_ref().unwrap();
        assert_eq!(details["task_id"], task.id());
        assert_eq!(details["outcome_unknown"], true);
        let recovered = lookup(&registry, &owner(), "mcp", "managed-request")
            .unwrap()
            .0;
        assert_eq!(recovered["request_id"], "managed-request");
        assert_eq!(recovered["tasks"], serde_json::json!([]));
        assert!(registry.get(task.id(), &owner()).is_err());
        assert!(registry.lock().is_empty());
    }
}

#[test]
fn lookup_is_read_only_and_requires_the_exact_caller_source_and_current_scope() {
    let registry = Registry::new();
    let task = new_task(&registry);
    let different_owner = AuthContext {
        scope: None,
        principal: [7; 32],
    };
    let denied_owner = AuthContext {
        scope: Some(DaemonScope {
            denied_commands: vec!["printf*".into()],
            ..Default::default()
        }),
        ..owner()
    };
    assert!(
        registry.get(task.id(), &different_owner).is_ok(),
        "ordinary admin behavior remains available by task ID"
    );
    for (caller, source) in [
        (different_owner, "mcp"),
        (denied_owner, "mcp"),
        (owner(), "cli"),
    ] {
        assert_eq!(
            lookup(&registry, &caller, source, "managed-request")
                .unwrap()
                .0["tasks"],
            serde_json::json!([])
        );
    }
    assert!(lookup(&registry, &owner(), "", "managed-request").is_err());
    let found = lookup(&registry, &owner(), "mcp", "managed-request")
        .unwrap()
        .0;
    assert_eq!(found["request_id"], "managed-request");
    assert_eq!(found["tasks"].as_array().unwrap().len(), 1);
    assert_eq!(found["tasks"][0]["task_id"], task.id());
    assert_eq!(found["tasks"][0]["source"], "mcp");
    assert_eq!(found["tasks"][0]["status"], "queued");
    assert!(found["tasks"][0].get("approval_id").is_none());
    assert_eq!(registry.lock().len(), 1);
}

#[test]
fn approval_rewrite_preserves_the_target_and_lookup_checks_the_effective_command() {
    let registry = Registry::new();
    let task = new_task(&registry);
    let narrowed_scope = AuthContext {
        scope: Some(DaemonScope {
            allowed_commands: vec!["printf business".into()],
            ..Default::default()
        }),
        ..owner()
    };
    let query = |caller| {
        lookup(&registry, caller, "mcp", "managed-request")
            .unwrap()
            .0
    };
    assert_eq!(
        query(&narrowed_scope)["tasks"][0]["command"],
        "printf business"
    );
    task.waiting_approval(Uuid::new_v4(), hour_later()).unwrap();
    task.connecting(ApprovalBasisV1::UserApproved, "printf rewritten")
        .unwrap();
    assert_eq!(query(&narrowed_scope)["tasks"], serde_json::json!([]));
    let found = query(&owner());
    assert_eq!(found["tasks"][0]["host"], "fixture");
    assert_eq!(found["tasks"][0]["task_id"], task.id());
    assert_eq!(found["tasks"][0]["command"], "printf rewritten");
    let (same, created) =
        ManagedState::reserve(&registry, &owner(), submission("managed-request")).unwrap();
    assert_eq!(same.id, task.id());
    assert!(!created);
}

#[test]
fn ordinary_reservations_do_not_project_managed_fields_or_match_lookup() {
    let registry = Registry::new();
    let request: ExecRequest = serde_json::from_value(
        serde_json::json!({"host":"fixture", "command":"printf business", "source":"mcp"}),
    )
    .unwrap();
    let (task, _) = registry
        .insert(&owner(), &request, Some("ordinary".into()), None, None)
        .unwrap();
    assert!(task.metadata(&task.lock()).get("command_started").is_none());
    assert_eq!(
        lookup(&registry, &owner(), "mcp", "ordinary").unwrap().0["tasks"],
        serde_json::json!([])
    );
    let conflict = ManagedState::reserve(&registry, &owner(), submission("ordinary"))
        .err()
        .unwrap();
    assert_eq!(conflict.1.code.as_deref(), Some("request_id_conflict"));
}

#[tokio::test]
async fn business_dispatch_is_single_use_and_requires_compatible_output() {
    let registry = Registry::new();
    let mut input = submission("output-mode");
    input.request.required_output_mode = Some(OutputModeV1::Separate);
    let task = handle(ManagedState::reserve(&registry, &owner(), input).unwrap().0);
    assert_eq!(
        task.begin_business_dispatch(OutputModeV1::Separate),
        Err(Code::PlanChanged)
    );
    task.connecting(ApprovalBasisV1::ModeSkipped, "printf business")
        .unwrap();
    assert_eq!(
        task.begin_ssh_dispatch(Some(OutputModeV1::Combined)),
        Err(Code::UnsupportedOperation)
    );
    assert!(!view(&task).dispatched);
    task.begin_ssh_dispatch(None).unwrap();
    task.authenticated().unwrap();
    assert_eq!(
        task.begin_business_dispatch(OutputModeV1::Combined),
        Err(Code::UnsupportedOperation)
    );
    task.begin_business_dispatch(OutputModeV1::Separate)
        .unwrap();
    assert_eq!(
        task.begin_business_dispatch(OutputModeV1::Separate),
        Err(Code::PlanChanged)
    );
}

#[tokio::test]
async fn launch_read_and_audit_use_real_daemon_components_with_mock_worker() {
    const CHILD: &str = "AGENT2SSH_AUTH08_AUDIT_TEST_CHILD";
    if std::env::var_os(CHILD).is_none() {
        // The shared audit API takes its config location from the environment.
        // Isolate it in a child process so the daemon's other tests can change
        // their fixture environment without touching this task's audit.
        let config = tempfile::tempdir().unwrap();
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "exec_tasks::managed::tests::launch_read_and_audit_use_real_daemon_components_with_mock_worker", "--nocapture"])
            .env(CHILD, "1")
            .env(agent2ssh::store::CONFIG_DIR_ENV, config.path())
            .output().unwrap();
        assert!(
            child.status.success(),
            "{}{}",
            String::from_utf8_lossy(&child.stdout),
            String::from_utf8_lossy(&child.stderr)
        );
        assert!(String::from_utf8_lossy(&child.stdout).contains("1 passed"));
        let restarted = Registry::persistent(config.path());
        let error = ManagedState::reserve(&restarted, &owner(), submission("wire-task"))
            .err()
            .unwrap();
        assert_eq!(error.1.code.as_deref(), Some("remote_outcome_unknown"));
        assert!(restarted.lock().is_empty());
        return;
    }

    use agent2ssh::host_context::{identity, PrivilegeState, ProfileStore};
    let config = agent2ssh::store::config_dir().unwrap();
    agent2ssh::core::add_host_core(agent2ssh::types::HostProfile {
        name: "fixture".into(),
        host: "192.0.2.8".into(),
        user: Some("login-fixture".into()),
        group: "default".into(),
        ..Default::default()
    })
    .unwrap();
    identity::initialize().unwrap();
    let profiles = LocalProfiles::default();
    let target = profiles.target("fixture").unwrap();
    let state = AppState {
        token: "synthetic-daemon-token".into(),
        limiter: Arc::new(tokio::sync::Mutex::new(
            agent2ssh::limits::ExecutionLimiter::new(Default::default()),
        )),
        session_input_buffers: Default::default(),
        terminal_inputs: Default::default(),
        file_links: Default::default(),
        shutdown: ShutdownToken::new(),
        drain_registry: Default::default(),
        prompt_waiter: agent2ssh::prompt_waiter::PromptWaiter::new(),
        tasks: Arc::new(Registry::persistent(&config)),
        local_tasks: Arc::new(Registry::new()),
        transfers: Arc::new(crate::terminal_sftp::TransferRegistry::new()),
        playbook_runs: Default::default(),
        playbook_receipts: Arc::new(crate::work_receipts::Receipts::memory()),
        batch_receipts: Arc::new(crate::work_receipts::Receipts::memory()),
        sftp_batches: Arc::new(crate::sftp_batch::Registry::new()),
    };
    let (wait, user_waiting) = oneshot::channel();
    let (proceed, resume) = oneshot::channel();
    let dispatched = Arc::new(AtomicUsize::new(0));
    let worker_dispatches = dispatched.clone();
    let approval = Uuid::new_v4();
    let started = start(
        &state,
        owner(),
        submission("wire-task"),
        move |worker| async move {
            worker.waiting_approval(approval, hour_later()).unwrap();
            worker
                .connecting(ApprovalBasisV1::UserApproved, "printf business")
                .unwrap();
            worker
                .begin_ssh_dispatch(Some(OutputModeV1::Separate))
                .unwrap();
            worker.waiting_user(hour_later()).unwrap();
            wait.send(()).unwrap();
            let mock_user_answer = resume.await.unwrap();
            assert_eq!(mock_user_answer, "SYNTHETIC_AUTH08_ANSWER_MARKER");
            worker.resume_authentication().unwrap();
            worker.authenticated().unwrap();
            worker
                .begin_business_dispatch(OutputModeV1::Separate)
                .unwrap();
            worker_dispatches.fetch_add(1, Ordering::SeqCst);
            worker.business_started().unwrap();
            worker.output(false, b"chunk").unwrap();
            worker.output(true, b"business stderr").unwrap();
            WorkResult::Exited(7)
        },
    )
    .await
    .unwrap()
    .0;
    assert_eq!(started["created"], true);
    drop(started); // simulate a lost submission acknowledgement
    user_waiting.await.unwrap();
    let recovered = lookup(&state.tasks, &owner(), "mcp", "wire-task")
        .unwrap()
        .0;
    let task_id = recovered["tasks"][0]["task_id"]
        .as_str()
        .unwrap()
        .to_string();
    let retried = start(&state, owner(), submission("wire-task"), |_| async {
        panic!("duplicate task entered a second worker");
    })
    .await
    .unwrap()
    .0;
    assert_eq!(retried["created"], false);
    assert_eq!(retried["task_id"], task_id);
    let waiting = task_status(
        State(state.clone()),
        Extension(owner()),
        Path(task_id.clone()),
    )
    .await
    .unwrap()
    .0;
    assert_eq!(waiting["phase"], "waiting_user");
    assert_eq!(waiting["command_started"], "no");
    assert!(waiting.get("approval_id").is_none());
    assert_eq!(dispatched.load(Ordering::SeqCst), 0);
    assert_eq!(profiles.target("fixture").unwrap(), target);
    proceed.send("SYNTHETIC_AUTH08_ANSWER_MARKER").unwrap();
    assert!(
        state
            .drain_registry
            .wait_until_empty(Duration::from_secs(5))
            .await
    );
    assert_eq!(dispatched.load(Ordering::SeqCst), 1);
    let result = task_result(
        State(state.clone()),
        Extension(owner()),
        Path(task_id.clone()),
    )
    .await
    .unwrap()
    .0;
    assert_eq!(result["result"]["exit_code"], 7);
    assert_eq!(result["result"]["stderr"], "business stderr");
    assert_eq!(result["output_mode"], "separate");
    assert!(result["error"].is_null());
    let query = || {
        Json(PollQuery {
            stdout_offset: 1,
            stderr_offset: 0,
            max_bytes: Some(4),
        })
    };
    let first = poll_task(
        State(state.clone()),
        Extension(owner()),
        Path(task_id.clone()),
        query(),
    )
    .await
    .unwrap()
    .0;
    let second = poll_task(
        State(state.clone()),
        Extension(owner()),
        Path(task_id.clone()),
        query(),
    )
    .await
    .unwrap()
    .0;
    assert_eq!(first, second);
    assert_eq!(first["stdout"]["text"], "hunk");
    let stopped = stop_task(
        State(state.clone()),
        Extension(owner()),
        Path(task_id.clone()),
    )
    .await
    .unwrap()
    .0;
    assert_eq!(stopped["status"], "failed");
    let audit = std::fs::read_to_string(agent2ssh::store::audit_path().unwrap()).unwrap();
    assert!(!audit.contains("SYNTHETIC_AUTH08_ANSWER_MARKER"));
    assert!(!audit.contains("business stderr"));
    let entries: Vec<agent2ssh::types::AuditEntry> = audit
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(entries.len(), 1);
    let entry = &entries[0];
    let metadata: Value = serde_json::from_str(
        entry
            .reason
            .as_deref()
            .unwrap()
            .strip_prefix("managed_task ")
            .unwrap(),
    )
    .unwrap();
    assert_eq!(entry.exit_code, Some(7));
    assert_eq!(entry.decision, Some(AuditDecision::Approved));
    assert_eq!(
        entry.duration_ms,
        metadata["execution_ms"].as_u64().unwrap() as u128
    );
    assert_eq!(metadata["task_id"], task_id);
    assert_eq!(metadata["approval_id"], serde_json::json!(approval));
    assert_eq!(metadata["authentication"], "accepted");
    assert!(metadata["wait_ms"].is_number());
    let updated = profiles.read_profile(&target.connection).unwrap();
    assert_eq!(updated.su, PrivilegeState::Available);
    assert_eq!(updated.sudo, PrivilegeState::Unknown);
    let before = profiles.target("fixture").unwrap();
    assert_ne!(target.expected_revision, before.expected_revision);
    let replay = start(&state, owner(), submission("wire-task"), |_| async {
        panic!("terminal receipt launched a worker");
    })
    .await
    .unwrap()
    .0;
    assert_eq!(replay["created"], false);
    assert_eq!(profiles.target("fixture").unwrap(), before);

    // A writeback failure after the reservation cannot change the business result.
    let path = config.join("host_context/profiles.json");
    let failed_write = start(
        &state,
        owner(),
        submission("failed-profile-write"),
        move |worker| async move {
            release_business(&worker);
            worker.business_started().unwrap();
            std::fs::write(path, b"{").unwrap();
            WorkResult::Exited(0)
        },
    )
    .await
    .unwrap()
    .0;
    assert!(
        state
            .drain_registry
            .wait_until_empty(Duration::from_secs(5))
            .await
    );
    let result = task_result(
        State(state),
        Extension(owner()),
        Path(failed_write["task_id"].as_str().unwrap().to_owned()),
    )
    .await
    .unwrap()
    .0;
    assert_eq!(result["result"]["exit_code"], 0);
    assert!(result["error"].is_null());
    assert!(profiles.read_profile(&target.connection).is_err());
}

#[tokio::test]
async fn native_submission_requires_start_evidence_and_cannot_restart_the_timer() {
    for stdout in [false, true] {
        let task = new_task(&Registry::new());
        run(task.clone(), ShutdownToken::new(), |worker| async move {
            release_business(&worker);
            assert_eq!(
                worker.output(false, b"before release"),
                Err(Code::PlanChanged)
            );
            worker.business_submitted().unwrap();
            assert_eq!(worker.business_submitted(), Err(Code::PlanChanged));
            worker.output(true, b"sudo: diagnostic").unwrap();
            assert_eq!(view(&worker).command_started, CommandStartedV1::Unknown);
            if stdout {
                worker.output(false, b"0\n").unwrap();
            }
            WorkResult::Disconnected
        })
        .await;
        let status = view(&task);
        assert!(status.outcome_unknown);
        assert_eq!(
            status.command_started,
            if stdout {
                CommandStartedV1::Yes
            } else {
                CommandStartedV1::Unknown
            }
        );
    }
}

#[tokio::test]
async fn profile_updates_need_confirmed_business_execution_not_an_approval_or_prompt() {
    use agent2ssh::host_context::ConnectionBinding;
    let target = ProfileWriteTarget {
        connection: ConnectionBinding {
            connection_id: "test".into(),
            binding: "b1".into(),
        },
        expected_revision: "r1".into(),
    };
    for code in [
        Code::ApprovalRejected,
        Code::ApprovalExpired,
        Code::AuthenticationFailed,
        Code::OperationCancelled,
        Code::ExecTimeout,
        Code::RemoteOutcomeUnknown,
    ] {
        let task = new_task(&Registry::new());
        let record = run(task, ShutdownToken::new(), |worker| async move {
            if code != Code::ApprovalRejected && code != Code::ApprovalExpired {
                authenticate(&worker, Some(OutputModeV1::Separate));
            }
            WorkResult::Failed(code)
        })
        .await;
        assert!(record.profile_event(target.clone()).is_none(), "{code:?}");
    }
    for method in [PrivilegeMethodV1::Sudo, PrivilegeMethodV1::Su] {
        for exit in [0, 1] {
            let mut input = submission("profile-exit");
            input.request.method = method;
            input.plan.identity = OperationIdentityV1::Privileged {
                method,
                target_account: PrivilegeTargetV1::Root,
            };
            let registry = Registry::new();
            let task = handle(ManagedState::reserve(&registry, &owner(), input).unwrap().0);
            let record = run(task, ShutdownToken::new(), |worker| async move {
                release_business(&worker);
                worker.business_started().unwrap();
                WorkResult::Exited(exit)
            })
            .await;
            let event = record.profile_event(target.clone()).unwrap();
            assert_eq!(event.method, method);
            assert_eq!(event.target, target);
            assert_eq!(
                event.outcome,
                ManagedPrivilegeOutcome::TargetConfirmedAndBusinessStarted
            );
        }
    }
}
