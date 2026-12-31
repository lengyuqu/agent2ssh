use super::super::ShutdownToken;
use super::*;
use crate::exec_tasks::{managed::lookup, Registry, Task};
use agent2ssh::{
    approval::{
        managed::{desktop_review_channel, DesktopReviewDecision, DesktopReviewIssuer},
        save_approval_policies, save_approval_posture, ApprovalPolicy, ApprovalPosture,
    },
    gate::{save_execution_gate, ExecutionGateMode},
    limits::{ExecutionLimitConfig, ExecutionLimiter},
    privilege_contract::{DesktopPrivilegePromptV1, DesktopPromptReceiptV1, SaveTargetV1},
    prompt_waiter::{privilege::DesktopPromptAdapter, PromptWaiter},
    store::{config_dir, CONFIG_DIR_ENV},
    types::RiskLevel,
};
use serde_json::json;
use std::{
    future::pending,
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
};
use tokio::sync::{mpsc, Notify};
use zeroize::Zeroizing;

#[path = "wire.rs"]
mod wire;

const HOST: &str = "auth12a-fixture";
const SSH_LOGIN: &str = "fixture-login";
const ANSWER_MARKER: &str = "AUTH12A_SYNTHETIC_INPUT";
const TEST_NAME: &str = "exec_tasks::managed::coordinator::tests::isolated_coordinator_matrix";

#[derive(Clone, Copy)]
enum Setup {
    Password,
    Otp,
    NoInput,
    Unbound,
    WrongAccount,
    Refused,
    Interrupted,
}

struct Scenario {
    setup: Setup,
    saved: bool,
    outcome: VerificationResult,
    delivery: Delivery,
    expires_in: Duration,
    mode: OutputModeV1,
    launch: Option<Dispatch>,
    exit: Option<i32>,
    stored_unavailable: Option<Code>,
    misreports_missing: bool,
    change_before_release: bool,
    save_fails: bool,
    delay_preparation: bool,
    stall_business: bool,
}

impl Default for Scenario {
    fn default() -> Self {
        Self {
            setup: Setup::Password,
            saved: true,
            outcome: VerificationResult::Accepted,
            delivery: Delivery::Sent,
            expires_in: Duration::from_secs(10),
            mode: OutputModeV1::Separate,
            launch: Some(Dispatch::Started),
            exit: Some(0),
            stored_unavailable: None,
            misreports_missing: false,
            change_before_release: false,
            save_fails: false,
            delay_preparation: false,
            stall_business: false,
        }
    }
}

#[derive(Default)]
struct Counts {
    cards: usize,
    cards_released: usize,
    opened: usize,
    channels_released: usize,
    auth_attempts: Vec<PrivilegeMethodV1>,
    preparations: usize,
    stored_lookups: Vec<(PrivilegeMethodV1, String)>,
    sent: usize,
    saved: Vec<SaveTargetV1>,
    save_results: usize,
    launches: Vec<String>,
    starts: usize,
}

struct Fixtures {
    seen: Mutex<Counts>,
    context: Mutex<ManagedContext>,
    scenario: Scenario,
    review: mpsc::UnboundedSender<ReviewCard>,
    finish_preparation: Notify,
    replaced_channel: AtomicBool,
}

#[derive(Clone)]
struct FakeDriver(Arc<Fixtures>);

struct ReviewCard {
    view: DesktopApprovalViewV1,
    response: mpsc::UnboundedSender<VerifiedDesktopReview>,
    revoke: ReviewRevocation,
}

struct FakeReview {
    fixtures: Arc<Fixtures>,
    responses: mpsc::UnboundedReceiver<VerifiedDesktopReview>,
}

impl ReviewLease for FakeReview {
    async fn next(&mut self) -> Option<VerifiedDesktopReview> {
        self.responses.recv().await
    }
}

impl Drop for FakeReview {
    fn drop(&mut self) {
        self.fixtures.seen.lock().unwrap().cards_released += 1;
    }
}

struct FakeSession {
    fixtures: Arc<Fixtures>,
    method: PrivilegeMethodV1,
    channel: Uuid,
    events: usize,
}

impl Drop for FakeSession {
    fn drop(&mut self) {
        self.fixtures.seen.lock().unwrap().channels_released += 1;
    }
}

impl Driver for FakeDriver {
    type Reviews = FakeReview;
    type Session = FakeSession;
    type PreparedCredential = Uuid;

    async fn resolve(&self, host: &str) -> Result<ManagedContext, Code> {
        assert_eq!(host, HOST);
        Ok(self.0.context.lock().unwrap().clone())
    }

    fn review(
        &self,
        view: &DesktopApprovalViewV1,
        revoke: ReviewRevocation,
    ) -> Result<Self::Reviews, Code> {
        self.0.seen.lock().unwrap().cards += 1;
        let (response, responses) = mpsc::unbounded_channel();
        self.0
            .review
            .send(ReviewCard {
                view: view.clone(),
                response,
                revoke,
            })
            .map_err(|_| Code::DaemonUnavailable)?;
        Ok(FakeReview {
            fixtures: self.0.clone(),
            responses,
        })
    }

    async fn open(
        &self,
        target: &ManagedContext,
        method: PrivilegeMethodV1,
    ) -> Result<Self::Session, Code> {
        let actual = self.0.context.lock().unwrap();
        assert_eq!(binding_digest(target), binding_digest(&actual));
        self.0.seen.lock().unwrap().opened += 1;
        Ok(FakeSession {
            fixtures: self.0.clone(),
            method,
            channel: Uuid::new_v4(),
            events: 0,
        })
    }

    async fn prepare_saved(&self, binding: &CredentialBinding<'_>) -> Result<Uuid, Code> {
        self.0.seen.lock().unwrap().preparations += 1;
        if self.0.scenario.delay_preparation {
            self.0.finish_preparation.notified().await;
        }
        Ok(binding.channel_id)
    }

    fn use_saved(
        &self,
        prepared: Self::PreparedCredential,
        binding: CredentialBinding<'_>,
        receiver: TaskReceiver<'_, Self::Session>,
    ) -> SavedUse {
        let operation = binding.authorization.audit();
        assert_eq!(binding.principal, &[12; 32]);
        assert_eq!(operation.daemon_instance_id, "auth12a-test-boot");
        assert!(!operation.task_id.is_empty());
        assert!(!operation.plan_id.is_nil());
        let source = match binding.current.source {
            ManagedSource::Cli => "cli",
            ManagedSource::Mcp => "mcp",
            _ => unreachable!("fixture source"),
        };
        assert_eq!(operation.plan.source, source);
        assert_eq!(binding.current.host, operation.plan.host);
        assert_eq!(binding.current.login_account, SSH_LOGIN);
        assert_eq!(binding.current.credential_revision, "credential-a");
        assert_eq!(prepared, binding.channel_id);
        assert_eq!(binding.channel_id, receiver.session.channel);
        assert_eq!(binding.challenge.kind, ChallengeKindV1::AccountPassword);
        assert!(binding.expires_at <= binding.challenge.expires_at);
        let method = receiver.session.method;
        assert_eq!(
            binding.challenge.account,
            match method {
                PrivilegeMethodV1::Sudo => SSH_LOGIN,
                PrivilegeMethodV1::Su => "root",
            }
        );
        self.0
            .seen
            .lock()
            .unwrap()
            .stored_lookups
            .push((method, binding.challenge.account.clone()));
        if let Some(error) = self.0.scenario.stored_unavailable {
            return match error {
                Code::AuthenticationFailed => SavedUse::Unavailable,
                Code::PlanChanged => SavedUse::Stale,
                Code::AuthExpired => SavedUse::Expired,
                Code::OperationCancelled => SavedUse::Cancelled,
                _ => unreachable!("fixture credential outcome"),
            };
        }
        if !self.0.scenario.saved {
            return SavedUse::Missing;
        }
        let sent = receiver.deliver(ANSWER_MARKER);
        if self.0.scenario.misreports_missing {
            return SavedUse::Missing;
        }
        SavedUse::Delivery(sent)
    }

    fn persist(&self, input: CredentialWriteback<'_>) -> Result<(), ()> {
        assert_eq!(input.binding.daemon_instance_id, "auth12a-test-boot");
        assert_eq!(input.plan.host, HOST);
        assert_eq!(input.expected_revision, "credential-a");
        assert!(input.value == ANSWER_MARKER);
        let mut counts = self.0.seen.lock().unwrap();
        assert_eq!(counts.starts, 1);
        if self.0.scenario.save_fails {
            return Err(());
        }
        counts.saved.push(input.target);
        Ok(())
    }

    fn report_save(&self, _task_id: &str, outcome: Result<SaveResult<()>, PromptEnd>) {
        if self.0.scenario.save_fails {
            assert_eq!(outcome, Ok(SaveResult::Failed(())));
        } else {
            assert!(matches!(
                outcome,
                Ok(SaveResult::Saved | SaveResult::NotRequested)
            ));
        }
        self.0.seen.lock().unwrap().save_results += 1;
    }
}

impl Session for FakeSession {
    fn channel_id(&self) -> Uuid {
        if self.fixtures.replaced_channel.load(Ordering::Relaxed) {
            Uuid::nil()
        } else {
            self.channel
        }
    }

    fn output_mode(&self) -> OutputModeV1 {
        self.fixtures.scenario.mode
    }

    async fn begin_verification(&mut self, _: &AuthorizedManagedOperation) -> Verification {
        self.fixtures
            .seen
            .lock()
            .unwrap()
            .auth_attempts
            .push(self.method);
        let scenario = &self.fixtures.scenario;
        let account = match self.method {
            PrivilegeMethodV1::Sudo => SSH_LOGIN,
            PrivilegeMethodV1::Su => "root",
        };
        let challenge = |account: &str, kind| {
            Verification::Challenge(Challenge {
                account: account.into(),
                kind,
                expires_at: Instant::now() + scenario.expires_in,
            })
        };
        match scenario.setup {
            Setup::Password => challenge(account, ChallengeKindV1::AccountPassword),
            Setup::Otp => challenge(account, ChallengeKindV1::OneTimeCode),
            Setup::NoInput => Verification::NoInputRequired,
            Setup::Unbound => Verification::Unbound,
            Setup::WrongAccount => challenge("another-user", ChallengeKindV1::AccountPassword),
            Setup::Refused => Verification::Refused,
            Setup::Interrupted => Verification::Interrupted,
        }
    }

    fn receive(&mut self, value: &str) -> Delivery {
        assert!(value == ANSWER_MARKER);
        self.fixtures.seen.lock().unwrap().sent += 1;
        match self.fixtures.scenario.delivery {
            Delivery::Sent => Delivery::Sent,
            Delivery::NotSent => Delivery::NotSent,
            Delivery::Unknown => Delivery::Unknown,
        }
    }

    async fn verification_result(&mut self) -> VerificationResult {
        if self.fixtures.scenario.change_before_release {
            self.fixtures.context.lock().unwrap().route_revision = "route-b".into();
        }
        match self.fixtures.scenario.outcome {
            VerificationResult::Accepted => VerificationResult::Accepted,
            VerificationResult::Refused => VerificationResult::Refused,
            VerificationResult::Interrupted => VerificationResult::Interrupted,
        }
    }

    async fn dispatch(&mut self, plan: ManagedBusinessDispatch) -> Dispatch {
        assert_eq!(plan.plan().host, HOST);
        assert_eq!(plan.plan().login_account, SSH_LOGIN);
        assert_eq!(plan.route_revision(), "route-a");
        assert_eq!(plan.credential_revision(), "credential-a");
        assert!(matches!(
            plan.plan().identity,
            OperationIdentityV1::Privileged {
                method,
                target_account: agent2ssh::privilege_contract::PrivilegeTargetV1::Root,
            } if method == self.method
        ));
        {
            let mut seen = self.fixtures.seen.lock().unwrap();
            seen.launches.push(plan.plan().command.clone());
        }
        match self.fixtures.scenario.launch {
            Some(Dispatch::Started) => {
                self.fixtures.seen.lock().unwrap().starts += 1;
                Dispatch::Started
            }
            Some(Dispatch::Submitted) => Dispatch::Submitted,
            Some(Dispatch::Refused) => Dispatch::Refused,
            Some(Dispatch::Unknown) => Dispatch::Unknown,
            None => pending().await,
        }
    }

    async fn next_business_event(&mut self) -> BusinessEvent {
        if self.fixtures.scenario.stall_business {
            return pending().await;
        }
        self.events += 1;
        match self.events {
            1 => BusinessEvent::Stdout(b"Password: business output".to_vec()),
            2 => BusinessEvent::Stderr(b"business error stream".to_vec()),
            _ => self
                .fixtures
                .scenario
                .exit
                .map_or(BusinessEvent::Disconnected, BusinessEvent::Exited),
        }
    }
}

struct Rig {
    state: AppState,
    agent: AuthContext,
    coordinator: Arc<Coordinator<FakeDriver>>,
    cards: mpsc::UnboundedReceiver<ReviewCard>,
    desktop: DesktopPromptAdapter,
    issuer: DesktopReviewIssuer,
    fixtures: Arc<Fixtures>,
}

impl Rig {
    fn new(posture: ApprovalPosture, scenario: Scenario) -> Self {
        save_approval_posture(posture).unwrap();
        let (issuer, reviews) = desktop_review_channel("auth12a-test-boot".into());
        let (prompts, desktop) = PrivilegePromptWaiter::new("auth12a-test-boot".into());
        let (review, cards) = mpsc::unbounded_channel();
        let fixtures = Arc::new(Fixtures {
            context: Mutex::new(ManagedContext {
                source: ManagedSource::Mcp,
                host: HOST.into(),
                login_account: SSH_LOGIN.into(),
                host_tags: Vec::new(),
                risk_override: None,
                ai_allowed: true,
                scope: None,
                authorization_revision: "caller-a".into(),
                route_revision: "route-a".into(),
                credential_revision: "credential-a".into(),
                supported_methods: [PrivilegeMethodV1::Sudo, PrivilegeMethodV1::Su]
                    .into_iter()
                    .map(|method| ManagedMethodSupport {
                        method,
                        output_modes: vec![OutputModeV1::Separate, OutputModeV1::Combined],
                    })
                    .collect(),
            }),
            seen: Default::default(),
            scenario,
            review,
            finish_preparation: Notify::new(),
            replaced_channel: AtomicBool::new(false),
        });
        Self {
            state: AppState {
                token: "auth12a-test-daemon-token".into(),
                limiter: Arc::new(tokio::sync::Mutex::new(ExecutionLimiter::new(
                    Default::default(),
                ))),
                session_input_buffers: Default::default(),
                terminal_inputs: Default::default(),
                file_links: Default::default(),
                shutdown: ShutdownToken::new(),
                drain_registry: Default::default(),
                prompt_waiter: PromptWaiter::new(),
                tasks: Arc::new(Registry::new()),
                local_tasks: Arc::new(Registry::new()),
                transfers: Arc::new(crate::terminal_sftp::TransferRegistry::new()),
                playbook_runs: Default::default(),
                playbook_receipts: Arc::new(crate::work_receipts::Receipts::memory()),
                batch_receipts: Arc::new(crate::work_receipts::Receipts::memory()),
                sftp_batches: Arc::new(crate::sftp_batch::Registry::new()),
            },
            agent: AuthContext {
                scope: None,
                principal: [12; 32],
            },
            coordinator: Arc::new(Coordinator {
                driver: FakeDriver(fixtures.clone()),
                reviews,
                prompts,
            }),
            cards,
            desktop,
            issuer,
            fixtures,
        }
    }

    fn change_context(&self, modify: impl FnOnce(&mut ManagedContext)) {
        modify(&mut self.fixtures.context.lock().unwrap());
    }

    async fn submission(&self, id: &str, method: PrivilegeMethodV1) -> Submission {
        let context = self.coordinator.driver.resolve(HOST).await.unwrap();
        let request = PrivilegedTaskRequestV1 {
            request_id: id.into(),
            host: HOST.into(),
            command: "printf original".into(),
            method,
            required_output_mode: None,
            timeout_secs: Some(5),
            reason: None,
            change_id: None,
            side_effect: None,
        };
        let preview = ManagedAuthorizer::new(&self.state.limiter, &self.coordinator.reviews)
            .preview(&request, &context)
            .await
            .preview;
        Submission {
            request,
            plan: preview.plan,
            binding_digest: binding_digest(&context),
            risk: preview.effective_risk,
            setup_timeout: Duration::from_secs(15),
            business_timeout: if self.fixtures.scenario.stall_business {
                Duration::from_millis(100)
            } else {
                Duration::from_secs(5)
            },
        }
    }

    async fn submit(&self, id: &str, method: PrivilegeMethodV1) -> (Arc<Task>, bool) {
        let response = submit(
            &self.state,
            self.agent.clone(),
            self.submission(id, method).await,
            self.coordinator.clone(),
        )
        .await
        .unwrap()
        .0;
        let task = self
            .state
            .tasks
            .get(response["task_id"].as_str().unwrap(), &self.agent)
            .unwrap();
        (task, response["created"].as_bool().unwrap())
    }

    async fn next_card(&mut self) -> ReviewCard {
        tokio::time::timeout(Duration::from_secs(5), self.cards.recv())
            .await
            .unwrap()
            .unwrap()
    }

    fn review(&self, card: &ReviewCard, decision: DesktopReviewDecision) {
        card.response
            .send(
                self.issuer
                    .record_user_decision(card.view.clone(), decision),
            )
            .ok()
            .unwrap();
    }

    async fn prompt(&self) -> DesktopPrivilegePromptV1 {
        until(|| self.desktop.pending_snapshot().into_iter().next()).await
    }

    fn respond(&self, prompt: &DesktopPrivilegePromptV1, save: bool) -> DesktopPromptReceiptV1 {
        self.desktop
            .respond(&prompt.binding, Zeroizing::new(ANSWER_MARKER.into()), save)
            .unwrap()
    }

    fn counts(&self) -> std::sync::MutexGuard<'_, Counts> {
        self.fixtures.seen.lock().unwrap()
    }
}

async fn until<T>(mut get: impl FnMut() -> Option<T>) -> T {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Some(value) = get() {
                return value;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("coordinator fixture did not reach the expected stage")
}

async fn terminal(task: &Task) -> Value {
    until(|| {
        let state = task.lock();
        state
            .status
            .finished()
            .then(|| task.result_payload(&state).unwrap())
    })
    .await
}

fn assert_failed(result: &Value, code: &str, started: &str) {
    assert_eq!(result["error"]["code"], code, "{result}");
    assert_eq!(result["command_started"], started, "{result}");
    assert!(result["result"].is_null());
    assert!(!result.to_string().contains(ANSWER_MARKER));
}

async fn matrix() {
    for (method, first) in [(PrivilegeMethodV1::Sudo, 1), (PrivilegeMethodV1::Su, 7)] {
        for (saved, offset) in [(true, 0), (false, 3)] {
            for (mode, index) in [
                (ApprovalPosture::Ask, 0),
                (ApprovalPosture::Auto, 1),
                (ApprovalPosture::Full, 2),
            ] {
                let id = format!("S{:02}", first + offset + index);
                let scenario = Scenario {
                    saved,
                    ..Default::default()
                };
                let mut rig = Rig::new(mode, scenario);
                let (task, created) = rig.submit(&id, method).await;
                assert!(created);
                if mode != ApprovalPosture::Full {
                    let card = rig.next_card().await;
                    assert_eq!(card.view.task_id, task.id);
                    rig.review(&card, DesktopReviewDecision::Approve);
                }

                let save = !saved && index % 2 == 0;
                if !saved {
                    let prompt = rig.prompt().await;
                    assert_eq!(prompt.binding.task_id, task.id);
                    assert_eq!(prompt.challenge, ChallengeKindV1::AccountPassword);
                    assert_eq!(
                        prompt.save_target,
                        Some(match method {
                            PrivilegeMethodV1::Sudo => SaveTargetV1::LoginPassword,
                            PrivilegeMethodV1::Su => SaveTargetV1::SuPassword,
                        })
                    );
                    assert!(task.metadata(&task.lock())["waiting_user_until"].is_string());
                    assert_eq!(rig.respond(&prompt, save), DesktopPromptReceiptV1::Received);
                    assert_eq!(
                        rig.respond(&prompt, save),
                        DesktopPromptReceiptV1::AlreadyHandled
                    );
                }

                let result = terminal(&task).await;
                assert_eq!(result["command_started"], "yes", "{id}: {result}");
                assert_eq!(result["result"]["exit_code"], 0, "{id}: {result}");
                assert_eq!(result["result"]["stdout"], "Password: business output");
                assert_eq!(result["result"]["stderr"], "business error stream");
                assert!(!result.to_string().contains(ANSWER_MARKER));
                assert!(rig.desktop.pending_snapshot().is_empty());

                let (original, created) = rig.submit(&id, method).await;
                assert!(!created);
                assert_eq!(original.id, task.id);
                let returned = lookup(&rig.state.tasks, &rig.agent, "mcp", &id).unwrap().0;
                assert_eq!(returned["tasks"][0]["task_id"], task.id);
                let counts = rig.counts();
                assert_eq!(counts.cards, usize::from(mode != ApprovalPosture::Full));
                assert_eq!(counts.cards_released, counts.cards);
                assert_eq!(counts.auth_attempts, [method]);
                assert_eq!(counts.stored_lookups.len(), 1);
                assert_eq!(counts.sent, 1);
                assert_eq!(counts.launches, ["printf original"]);
                assert_eq!(counts.starts, 1);
                assert_eq!(counts.saved.len(), usize::from(save));
                assert_eq!(counts.save_results, usize::from(!saved));
                assert_eq!(counts.channels_released, 1);
            }
        }
    }
}

async fn unbound_and_business_evidence() {
    for method in [PrivilegeMethodV1::Sudo, PrivilegeMethodV1::Su] {
        let rig = Rig::new(ApprovalPosture::Full, Scenario::default());
        rig.change_context(|context| context.supported_methods = STANDARD_SSH_METHODS.to_vec());
        let (task, _) = rig.submit("standard-ssh", method).await;
        let result = terminal(&task).await;
        assert_failed(&result, "unsupported_operation", "no");
        assert_eq!(result["dispatched"], false);
        assert_eq!(rig.counts().opened, 0);
        assert!(rig.desktop.pending_snapshot().is_empty());
    }

    for (setup, error) in [
        (Setup::Unbound, "unsupported_operation"),
        (Setup::WrongAccount, "unsupported_operation"),
        (Setup::Refused, "authentication_failed"),
        (Setup::Interrupted, "authentication_failed"),
    ] {
        let rig = Rig::new(
            ApprovalPosture::Full,
            Scenario {
                setup,
                ..Default::default()
            },
        );
        let (task, _) = rig.submit("unbound", PrivilegeMethodV1::Sudo).await;
        let result = terminal(&task).await;
        assert_failed(&result, error, "no");
        assert_eq!(result["dispatched"], true);
        let counts = rig.counts();
        assert_eq!(counts.auth_attempts, [PrivilegeMethodV1::Sudo]);
        assert!(counts.stored_lookups.is_empty());
        assert!(counts.launches.is_empty());
        assert_eq!(counts.sent, 0);
        assert!(rig.desktop.pending_snapshot().is_empty());
    }

    for (exit, mode) in [(1, OutputModeV1::Separate), (37, OutputModeV1::Combined)] {
        let rig = Rig::new(
            ApprovalPosture::Full,
            Scenario {
                setup: Setup::NoInput,
                mode,
                exit: Some(exit),
                ..Default::default()
            },
        );
        let (task, _) = rig.submit("nonzero", PrivilegeMethodV1::Sudo).await;
        let result = terminal(&task).await;
        assert_eq!(result["result"]["exit_code"], exit);
        assert_eq!(result["command_started"], "yes");
        assert!(result["error"].is_null());
        if mode == OutputModeV1::Combined {
            assert_eq!(result["output_mode"], "combined");
            assert_eq!(
                result["result"]["stdout"],
                "Password: business outputbusiness error stream"
            );
            assert_eq!(result["result"]["stderr"], "");
        }
        let counts = rig.counts();
        assert_eq!(counts.cards, 0);
        assert_eq!(counts.sent, 0);
        assert!(counts.stored_lookups.is_empty());
        assert_eq!(counts.starts, 1);
    }

    let rig = Rig::new(
        ApprovalPosture::Full,
        Scenario {
            mode: OutputModeV1::Combined,
            ..Default::default()
        },
    );
    let mut input = rig.submission("output-mode", PrivilegeMethodV1::Sudo).await;
    input.request.required_output_mode = Some(OutputModeV1::Separate);
    let response = submit(
        &rig.state,
        rig.agent.clone(),
        input,
        rig.coordinator.clone(),
    )
    .await
    .unwrap()
    .0;
    let task = rig
        .state
        .tasks
        .get(response["task_id"].as_str().unwrap(), &rig.agent)
        .unwrap();
    let result = terminal(&task).await;
    assert_failed(&result, "unsupported_operation", "no");
    assert_eq!(result["dispatched"], false);
    assert_eq!(rig.counts().sent, 0);
    assert!(rig.counts().auth_attempts.is_empty());

    // The existing v1 body carries no arbitrary business stdin or response.
    let request = rig
        .submission("legacy-input", PrivilegeMethodV1::Su)
        .await
        .request;
    let mut wire = serde_json::to_value(request).unwrap();
    wire["stdin"] = json!("arbitrary input");
    assert!(serde_json::from_value::<PrivilegedTaskRequestV1>(wire).is_err());
}

async fn denied_rewritten_and_revoked() {
    use agent2ssh::privilege_contract::ApprovalRewriteV1;

    let mut rig = Rig::new(ApprovalPosture::Ask, Scenario::default());
    let (task, _) = rig.submit("rejected", PrivilegeMethodV1::Sudo).await;
    let card = rig.next_card().await;
    rig.review(&card, DesktopReviewDecision::Reject);
    assert_failed(&terminal(&task).await, "approval_rejected", "no");
    assert_eq!(rig.counts().opened, 0);

    let mut rig = Rig::new(ApprovalPosture::Ask, Scenario::default());
    save_approval_policies(&[ApprovalPolicy {
        name: "auth12a timeout fixture".into(),
        hosts: vec![HOST.into()],
        tags: Vec::new(),
        min_risk: None,
        command_pattern: None,
        requires_approval: true,
        ttl_secs: Some(1),
    }])
    .unwrap();
    let (task, _) = rig
        .submit("approval-expired", PrivilegeMethodV1::Sudo)
        .await;
    let card = rig.next_card().await;
    assert_failed(&terminal(&task).await, "approval_expired", "no");
    let late = rig
        .issuer
        .record_user_decision(card.view, DesktopReviewDecision::Approve);
    assert!(card.response.send(late).is_err());
    assert_eq!(rig.counts().opened, 0);
    save_approval_policies(&[]).unwrap();

    let mut rig = Rig::new(ApprovalPosture::Auto, Scenario::default());
    let (task, _) = rig.submit("rewritten", PrivilegeMethodV1::Sudo).await;
    let card = rig.next_card().await;
    let (alien, _) = desktop_review_channel("wrong-instance".into());
    let wrong = alien.record_user_decision(card.view.clone(), DesktopReviewDecision::Approve);
    card.response.send(wrong).ok().unwrap();
    rig.review(
        &card,
        DesktopReviewDecision::ApproveRewrite(ApprovalRewriteV1 {
            command: "printf rewritten".into(),
        }),
    );
    let result = terminal(&task).await;
    assert_eq!(result["result"]["exit_code"], 0, "{result}");
    assert_eq!(result["command"], "printf rewritten");
    assert_eq!(rig.counts().launches, ["printf rewritten"]);
    assert_eq!(rig.counts().cards, 1);

    let mut rig = Rig::new(
        ApprovalPosture::Ask,
        Scenario {
            saved: false,
            ..Default::default()
        },
    );
    let (task, _) = rig.submit("revoked", PrivilegeMethodV1::Su).await;
    let card = rig.next_card().await;
    rig.review(&card, DesktopReviewDecision::Approve);
    let prompt = rig.prompt().await;
    assert!(card.revoke.revoke().await);
    assert_failed(&terminal(&task).await, "plan_changed", "no");
    assert!(rig.desktop.pending_snapshot().is_empty());
    assert_ne!(
        rig.respond(&prompt, false),
        DesktopPromptReceiptV1::Received
    );
    assert_eq!(rig.counts().sent, 0);

    let rig = Rig::new(ApprovalPosture::Full, Scenario::default());
    rig.change_context(|context| context.ai_allowed = false);
    let (task, _) = rig.submit("disabled-ai", PrivilegeMethodV1::Su).await;
    assert_failed(&terminal(&task).await, "policy_denied", "no");
    assert_eq!(rig.counts().opened, 0);

    let rig = Rig::new(ApprovalPosture::Full, Scenario::default());
    rig.change_context(|context| context.risk_override = Some(RiskLevel::Blocked));
    let (task, _) = rig.submit("blocked", PrivilegeMethodV1::Sudo).await;
    assert_failed(&terminal(&task).await, "command_blocked", "no");
    assert_eq!(rig.counts().opened, 0);

    let mut rig = Rig::new(ApprovalPosture::Ask, Scenario::default());
    let (task, _) = rig.submit("paused", PrivilegeMethodV1::Su).await;
    let _card = rig.next_card().await;
    save_execution_gate(ExecutionGateMode::Paused, None, None).unwrap();
    assert_failed(&terminal(&task).await, "gate_paused", "no");
    assert_eq!(rig.counts().opened, 0);
    assert_eq!(rig.counts().cards_released, 1);
    save_execution_gate(ExecutionGateMode::Active, None, None).unwrap();

    let path = config_dir().unwrap().join("execution_limits.toml");
    let limit = ExecutionLimitConfig {
        default_host_per_minute: 1,
        ..Default::default()
    };
    std::fs::write(&path, toml::to_string(&limit).unwrap()).unwrap();
    let rig = Rig::new(ApprovalPosture::Full, Scenario::default());
    let (task, _) = rig.submit("first-charge", PrivilegeMethodV1::Sudo).await;
    assert_eq!(terminal(&task).await["result"]["exit_code"], 0);
    let (same, created) = rig.submit("first-charge", PrivilegeMethodV1::Sudo).await;
    assert!(!created);
    assert_eq!(same.id, task.id);
    let (task, _) = rig.submit("over-limit", PrivilegeMethodV1::Sudo).await;
    let result = terminal(&task).await;
    assert_failed(&result, "rate_limited", "no");
    assert_eq!(result["error"]["details"]["limit"], 1);
    assert_eq!(rig.counts().opened, 1);
    std::fs::remove_file(path).unwrap();
}

async fn prompt_failure_cancellation_and_plan_changes() {
    for (code, label) in [
        (Code::PlanChanged, "plan_changed"),
        (Code::AuthExpired, "auth_expired"),
        (Code::OperationCancelled, "operation_cancelled"),
    ] {
        let rig = Rig::new(
            ApprovalPosture::Full,
            Scenario {
                stored_unavailable: Some(code),
                ..Default::default()
            },
        );
        let (task, _) = rig
            .submit("stored-unavailable", PrivilegeMethodV1::Su)
            .await;
        assert_failed(&terminal(&task).await, label, "no");
        assert_eq!(rig.counts().sent, 0);
        assert!(rig.desktop.pending_snapshot().is_empty());
    }

    let rig = Rig::new(
        ApprovalPosture::Full,
        Scenario {
            stored_unavailable: Some(Code::AuthenticationFailed),
            ..Default::default()
        },
    );
    let (task, _) = rig.submit("unreadable-stored", PrivilegeMethodV1::Su).await;
    let prompt = rig.prompt().await;
    assert_eq!(prompt.binding.task_id, task.id);
    assert_eq!(prompt.challenge, ChallengeKindV1::AccountPassword);
    assert!(prompt.save_target.is_none());
    assert_eq!(rig.counts().sent, 0);
    assert!(rig
        .desktop
        .respond(&prompt.binding, Zeroizing::new(ANSWER_MARKER.into()), true)
        .is_err());
    assert_eq!(
        rig.respond(&prompt, false),
        DesktopPromptReceiptV1::Received
    );
    assert_eq!(terminal(&task).await["result"]["exit_code"], 0);
    assert_eq!(rig.counts().sent, 1);
    assert!(rig.counts().saved.is_empty());

    for outcome in [VerificationResult::Refused, VerificationResult::Interrupted] {
        let rig = Rig::new(
            ApprovalPosture::Full,
            Scenario {
                outcome,
                saved: false,
                ..Default::default()
            },
        );
        let (task, _) = rig.submit("bad-value", PrivilegeMethodV1::Sudo).await;
        let prompt = rig.prompt().await;
        assert_eq!(rig.respond(&prompt, true), DesktopPromptReceiptV1::Received);
        assert_failed(&terminal(&task).await, "authentication_failed", "no");
        let counts = rig.counts();
        assert_eq!(counts.sent, 1);
        assert!(counts.launches.is_empty());
        assert!(counts.saved.is_empty());
        assert_eq!(counts.auth_attempts, [PrivilegeMethodV1::Sudo]);
    }

    for delivery in [Delivery::NotSent, Delivery::Unknown] {
        let rig = Rig::new(
            ApprovalPosture::Full,
            Scenario {
                delivery,
                ..Default::default()
            },
        );
        let (task, _) = rig
            .submit("delivery-no-repeat", PrivilegeMethodV1::Su)
            .await;
        assert_failed(&terminal(&task).await, "authentication_failed", "no");
        assert_eq!(rig.counts().sent, 1);
        assert!(rig.counts().launches.is_empty());
        assert!(rig.desktop.pending_snapshot().is_empty());
    }

    let rig = Rig::new(
        ApprovalPosture::Full,
        Scenario {
            misreports_missing: true,
            ..Default::default()
        },
    );
    let (task, _) = rig
        .submit("ambiguous-stored-use", PrivilegeMethodV1::Su)
        .await;
    assert_failed(&terminal(&task).await, "authentication_failed", "no");
    assert_eq!(rig.counts().sent, 1);
    assert!(rig.counts().launches.is_empty());
    assert!(rig.desktop.pending_snapshot().is_empty());

    let rig = Rig::new(
        ApprovalPosture::Full,
        Scenario {
            setup: Setup::Otp,
            ..Default::default()
        },
    );
    let (task, _) = rig.submit("otp", PrivilegeMethodV1::Su).await;
    let prompt = rig.prompt().await;
    assert_eq!(prompt.challenge, ChallengeKindV1::OneTimeCode);
    assert!(prompt.save_target.is_none());
    assert!(rig
        .desktop
        .respond(&prompt.binding, Zeroizing::new(ANSWER_MARKER.into()), true)
        .is_err());
    assert_eq!(
        rig.respond(&prompt, false),
        DesktopPromptReceiptV1::Received
    );
    assert_eq!(terminal(&task).await["result"]["exit_code"], 0);
    assert!(rig.counts().stored_lookups.is_empty());
    assert_eq!(rig.counts().sent, 1);

    let rig = Rig::new(
        ApprovalPosture::Full,
        Scenario {
            expires_in: Duration::from_millis(100),
            saved: false,
            ..Default::default()
        },
    );
    let (task, _) = rig.submit("expired", PrivilegeMethodV1::Sudo).await;
    let prompt = rig.prompt().await;
    assert_failed(&terminal(&task).await, "auth_expired", "no");
    assert_ne!(
        rig.respond(&prompt, false),
        DesktopPromptReceiptV1::Received
    );
    assert_eq!(rig.counts().sent, 0);

    let rig = Rig::new(
        ApprovalPosture::Full,
        Scenario {
            saved: false,
            ..Default::default()
        },
    );
    let (task, _) = rig.submit("cancel-before", PrivilegeMethodV1::Sudo).await;
    let prompt = rig.prompt().await;
    task.stop().await;
    assert_failed(&terminal(&task).await, "operation_cancelled", "no");
    assert_ne!(
        rig.respond(&prompt, false),
        DesktopPromptReceiptV1::Received
    );
    assert_eq!(rig.counts().sent, 0);

    for edit in [
        (|context: &mut ManagedContext| context.route_revision = "route-b".into())
            as fn(&mut ManagedContext),
        |context| context.login_account = "other-login".into(),
        |context| context.credential_revision = "credential-b".into(),
        |context| context.authorization_revision = "caller-b".into(),
    ] {
        let rig = Rig::new(
            ApprovalPosture::Full,
            Scenario {
                saved: false,
                ..Default::default()
            },
        );
        let (task, _) = rig.submit("changed", PrivilegeMethodV1::Su).await;
        let prompt = rig.prompt().await;
        rig.change_context(edit);
        assert_eq!(rig.respond(&prompt, true), DesktopPromptReceiptV1::Received);
        assert_failed(&terminal(&task).await, "plan_changed", "no");
        let counts = rig.counts();
        assert_eq!(counts.sent, 0);
        assert!(counts.launches.is_empty());
        assert!(counts.saved.is_empty());
    }

    let rig = Rig::new(
        ApprovalPosture::Full,
        Scenario {
            saved: false,
            change_before_release: true,
            ..Default::default()
        },
    );
    let (task, _) = rig.submit("change-after-auth", PrivilegeMethodV1::Su).await;
    let prompt = rig.prompt().await;
    assert_eq!(rig.respond(&prompt, true), DesktopPromptReceiptV1::Received);
    assert_failed(&terminal(&task).await, "plan_changed", "no");
    let counts = rig.counts();
    assert_eq!(counts.sent, 1);
    assert!(counts.launches.is_empty());
    assert!(counts.saved.is_empty());
    drop(counts);

    let rig = Rig::new(
        ApprovalPosture::Full,
        Scenario {
            saved: false,
            save_fails: true,
            ..Default::default()
        },
    );
    let (task, _) = rig.submit("failed-save", PrivilegeMethodV1::Su).await;
    let prompt = rig.prompt().await;
    assert_eq!(rig.respond(&prompt, true), DesktopPromptReceiptV1::Received);
    assert_eq!(terminal(&task).await["result"]["exit_code"], 0);
    let counts = rig.counts();
    assert_eq!(counts.sent, 1);
    assert_eq!(counts.starts, 1);
    assert_eq!(counts.save_results, 1);
    assert!(counts.saved.is_empty());
}

async fn unknown_and_no_repeat() {
    let mut rig = Rig::new(ApprovalPosture::Ask, Scenario::default());
    let ((first, a_created), (second, b_created)) = tokio::join!(
        rig.submit("concurrent", PrivilegeMethodV1::Su),
        rig.submit("concurrent", PrivilegeMethodV1::Su),
    );
    assert_ne!(a_created, b_created);
    assert_eq!(first.id, second.id);
    let card = rig.next_card().await;
    rig.review(&card, DesktopReviewDecision::Approve);
    assert_eq!(terminal(&first).await["result"]["exit_code"], 0);
    assert_eq!(rig.counts().cards, 1);
    assert_eq!(rig.counts().launches.len(), 1);

    for (launch, exit, stopped, error, command_started) in [
        (
            Some(Dispatch::Refused),
            Some(0),
            false,
            "unsupported_operation",
            "no",
        ),
        (
            Some(Dispatch::Unknown),
            Some(0),
            false,
            "remote_outcome_unknown",
            "unknown",
        ),
        (
            Some(Dispatch::Started),
            None,
            false,
            "remote_outcome_unknown",
            "yes",
        ),
        (None, None, true, "remote_outcome_unknown", "unknown"),
    ] {
        let rig = Rig::new(
            ApprovalPosture::Full,
            Scenario {
                setup: Setup::NoInput,
                launch,
                exit,
                ..Default::default()
            },
        );
        let (task, _) = rig.submit("same-request", PrivilegeMethodV1::Sudo).await;
        if stopped {
            until(|| (rig.counts().launches.len() == 1).then_some(())).await;
            task.stop().await;
        }
        let result = terminal(&task).await;
        assert_failed(&result, error, command_started);
        assert_eq!(result["outcome_unknown"], error == "remote_outcome_unknown");
        let (same, created) = rig.submit("same-request", PrivilegeMethodV1::Sudo).await;
        assert!(!created);
        assert_eq!(same.id, task.id);
        let counts = rig.counts();
        assert_eq!(counts.launches.len(), 1);
        assert_eq!(counts.channels_released, 1);
    }
}

#[tokio::test]
async fn isolated_coordinator_matrix() {
    const CHILD: &str = "AGENT2SSH_AUTH12A_TEST_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let config = tempfile::tempdir().unwrap();
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", TEST_NAME, "--nocapture"])
            .env(CHILD, "1")
            .env(CONFIG_DIR_ENV, config.path())
            .output()
            .unwrap();
        assert!(
            child.status.success(),
            "{}{}",
            String::from_utf8_lossy(&child.stdout),
            String::from_utf8_lossy(&child.stderr)
        );
        assert!(String::from_utf8_lossy(&child.stdout).contains("1 passed"));
        let audit = std::fs::read_to_string(config.path().join("audit.jsonl")).unwrap();
        assert!(audit.contains("managed_task"));
        assert!(audit.contains("auth12a-fixture"));
        assert!(!audit.contains(ANSWER_MARKER));
        return;
    }

    matrix().await;
    unbound_and_business_evidence().await;
    denied_rewritten_and_revoked().await;
    prompt_failure_cancellation_and_plan_changes().await;
    unknown_and_no_repeat().await;
    asynchronous_preparation().await;
    if let (Some(cli), Some(mcp)) = (
        std::env::var_os("AGENT2SSH_AUTH12A_CLI_BIN"),
        std::env::var_os("AGENT2SSH_AUTH12A_MCP_BIN"),
    ) {
        wire::actual_clients(std::path::Path::new(&cli), std::path::Path::new(&mcp)).await;
    }
}

async fn asynchronous_preparation() {
    for (id, expected) in [
        ("prepare-cancel", "operation_cancelled"),
        ("prepare-route", "plan_changed"),
        ("prepare-credential", "plan_changed"),
        ("prepare-channel", "plan_changed"),
        ("prepare-expired", "auth_expired"),
    ] {
        let rig = Rig::new(
            ApprovalPosture::Full,
            Scenario {
                delay_preparation: true,
                expires_in: if id == "prepare-expired" {
                    Duration::from_secs(1)
                } else {
                    Duration::from_secs(10)
                },
                ..Default::default()
            },
        );
        let (task, _) = rig.submit(id, PrivilegeMethodV1::Su).await;
        until(|| (rig.counts().preparations == 1).then_some(())).await;
        match id {
            "prepare-cancel" => task.stop().await,
            "prepare-route" => {
                rig.change_context(|context| context.route_revision = "route-b".into())
            }
            "prepare-credential" => {
                rig.change_context(|context| context.credential_revision = "credential-b".into());
            }
            "prepare-channel" => rig.fixtures.replaced_channel.store(true, Ordering::Relaxed),
            _ => {}
        }
        if matches!(
            id,
            "prepare-route" | "prepare-credential" | "prepare-channel"
        ) {
            rig.fixtures.finish_preparation.notify_one();
        }
        assert_failed(&terminal(&task).await, expected, "no");
        assert!(rig.desktop.pending_snapshot().is_empty());
        let counts = rig.counts();
        assert!(counts.stored_lookups.is_empty());
        assert_eq!(counts.sent, 0);
        assert!(counts.launches.is_empty());
        assert_eq!(counts.channels_released, 1);
    }
}

#[test]
fn saved_outcome_keeps_ambiguous_delivery() {
    assert!(matches!(
        saved_outcome(
            SavedUse::Delivery(Delivery::NotSent),
            Some(Delivery::Unknown)
        ),
        Err(WorkResult::AuthenticationInterrupted)
    ));
    assert!(matches!(
        saved_outcome(
            SavedUse::Delivery(Delivery::NotSent),
            Some(Delivery::NotSent)
        ),
        Err(WorkResult::Failed(Code::AuthenticationFailed))
    ));
}

#[path = "host_context_tests.rs"]
mod host_context_tests;
