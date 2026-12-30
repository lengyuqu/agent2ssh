mod common;

use agent2ssh::privilege_contract::*;
use agent2ssh::types::HostProfile;
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::{json, Value};

const SYNTHETIC_MARKER: &str = "AUTH01-SYNTHETIC-MARKER";
const UNAVAILABLE_FIELD: &str = "su_password is unavailable on this host profile interface";

fn fixtures() -> Value {
    let fixtures: Value = serde_json::from_str(include_str!("fixtures/privilege-v1.json")).unwrap();
    assert_eq!(fixtures["version"], VERSION);
    fixtures
}

fn round_trip<T: DeserializeOwned + Serialize + PartialEq + std::fmt::Debug>(value: &Value) -> T {
    let decoded: T = serde_json::from_value(value.clone()).unwrap();
    let encoded = serde_json::to_value(&decoded).unwrap();
    let reparsed: T = serde_json::from_value(encoded).unwrap();
    assert_eq!(decoded, reparsed);
    decoded
}

#[test]
fn legacy_host_field_must_be_absent_until_storage_is_ready() {
    let mut legacy_host = fixtures()["legacy_host"].clone();
    let decoded = round_trip::<HostProfile>(&legacy_host);
    assert!(decoded.su_password.is_none());
    assert!(!serde_json::to_value(decoded)
        .unwrap()
        .as_object()
        .unwrap()
        .contains_key("su_password"));

    for supplied in [Value::Null, json!(""), json!(SYNTHETIC_MARKER)] {
        legacy_host["su_password"] = supplied;
        let error = serde_json::from_value::<HostProfile>(legacy_host.clone()).unwrap_err();
        assert_eq!(error.to_string(), UNAVAILABLE_FIELD);
    }
}

#[test]
fn desktop_host_management_distinguishes_keep_clear_and_replace() {
    let fixtures = fixtures();
    let state = round_trip::<HostPrivilegeStateV1>(&fixtures["host_state"]);
    assert_eq!(state.su_password, CredentialStateV1::Configured);

    let updates = fixtures["host_updates"].as_array().unwrap();
    assert_eq!(updates.len(), 5);
    for update in updates {
        let decoded = round_trip::<HostPrivilegeUpdateV1>(&update["input"]);
        let expected = round_trip::<SuPasswordActionV1>(&update["action"]);
        assert_eq!(decoded.action(), expected, "{}", update["name"]);
        assert_eq!(decoded.expected_revision, state.revision);
    }
    assert!(serde_json::from_value::<HostPrivilegeUpdateV1>(json!({
        "expected_revision": state.revision, "su_password": ""
    }))
    .is_err());
}

#[test]
fn request_and_approval_rewrite_cannot_supply_answers_or_claim_authority() {
    let fixtures = fixtures();
    let sudo = round_trip::<PrivilegedTaskRequestV1>(&fixtures["requests"]["sudo_default"]);
    assert_eq!(sudo.method, PrivilegeMethodV1::Sudo);
    let su = round_trip::<PrivilegedTaskRequestV1>(&fixtures["requests"]["su_explicit"]);
    assert_eq!(su.method, PrivilegeMethodV1::Su);
    assert_eq!(su.required_output_mode, Some(OutputModeV1::Combined));

    for override_value in fixtures["refused_request_overrides"].as_array().unwrap() {
        let mut request = fixtures["requests"]["sudo_default"].clone();
        for (field, value) in override_value.as_object().unwrap() {
            request[field] = value.clone();
            let error = serde_json::from_value::<PrivilegedTaskRequestV1>(request.clone())
                .unwrap_err()
                .to_string();
            assert!(error.contains(&format!("unknown field `{field}`")));
            assert!(!error.contains(SYNTHETIC_MARKER));
        }
    }

    let rewrite = &fixtures["approval_rewrite"];
    let before = round_trip::<OperationPlanV1>(&rewrite["before"]);
    let after = round_trip::<OperationPlanV1>(&rewrite["after"]);
    let allowed = round_trip::<ApprovalRewriteV1>(&rewrite["input"]);
    assert_eq!(
        after,
        OperationPlanV1 {
            command: allowed.command,
            ..before
        }
    );
    for field in ["host", "method", "target_account", "approved", "answer"] {
        let mut forged = rewrite["input"].clone();
        forged[field] = json!(SYNTHETIC_MARKER);
        let error = serde_json::from_value::<ApprovalRewriteV1>(forged)
            .unwrap_err()
            .to_string();
        assert!(error.contains(&format!("unknown field `{field}`")));
        assert!(!error.contains(SYNTHETIC_MARKER));
    }
}

#[test]
fn preview_identifies_login_and_each_managed_method() {
    let fixtures = fixtures();
    let login = round_trip::<OperationPreviewV1>(&fixtures["previews"]["login"]);
    assert_eq!(login.plan.identity, OperationIdentityV1::Login);
    assert_eq!(login.decision, PreviewDecisionV1::Allowed);

    for (sample, method) in [
        ("sudo", PrivilegeMethodV1::Sudo),
        ("su", PrivilegeMethodV1::Su),
    ] {
        let managed = round_trip::<OperationPreviewV1>(&fixtures["previews"][sample]);
        assert_eq!(
            managed.plan.identity,
            OperationIdentityV1::Privileged {
                method,
                target_account: PrivilegeTargetV1::Root
            }
        );
        assert_eq!(managed.decision, PreviewDecisionV1::ApprovalRequired);
        assert!(managed.may_require_user_input);
    }
}

#[test]
fn daemon_protocol_and_method_support_are_independent() {
    let fixtures = fixtures();
    let decode = |key: &str| {
        serde_json::from_value::<Vec<String>>(fixtures["capabilities"][key].clone()).unwrap()
    };
    let current = decode("current");
    let candidate = decode("candidate");
    let incompatible = decode("incompatible");

    assert_eq!(
        require_exec_capability(None),
        Err(PrivilegeErrorCodeV1::DaemonUnavailable)
    );
    for capabilities in [&current, &incompatible] {
        assert_eq!(
            require_exec_capability(Some(capabilities)),
            Err(PrivilegeErrorCodeV1::PrivilegeVersionUnsupported)
        );
    }
    for error in fixtures["pre_submission_errors"].as_array().unwrap() {
        round_trip::<PrivilegeErrorCodeV1>(error);
    }
    for capability in [EXEC_CAPABILITY, HOSTS_CAPABILITY, PROMPTS_CAPABILITY] {
        assert!(candidate.iter().any(|value| value == capability));
    }

    let decode_methods = |key: &str| {
        serde_json::from_value::<Vec<PrivilegeMethodV1>>(fixtures["method_support"][key].clone())
            .unwrap()
    };
    let no_methods = decode_methods("protocol_only");
    let sudo_only = decode_methods("sudo_only");
    let both = decode_methods("candidate_both");
    assert_eq!(require_exec_capability(Some(&candidate)), Ok(()));
    assert_eq!(
        require_method_support(Some(&candidate), None, PrivilegeMethodV1::Su),
        Err(PrivilegeErrorCodeV1::UnsupportedOperation)
    );
    assert_eq!(
        require_method_support(Some(&candidate), Some(&no_methods), PrivilegeMethodV1::Sudo),
        Err(PrivilegeErrorCodeV1::UnsupportedOperation)
    );
    assert_eq!(
        require_method_support(Some(&candidate), Some(&sudo_only), PrivilegeMethodV1::Sudo),
        Ok(())
    );
    assert_eq!(
        require_method_support(Some(&candidate), Some(&sudo_only), PrivilegeMethodV1::Su),
        Err(PrivilegeErrorCodeV1::UnsupportedOperation)
    );
    assert_eq!(
        require_method_support(Some(&candidate), Some(&both), PrivilegeMethodV1::Su),
        Ok(())
    );
}

#[test]
fn task_samples_distinguish_ssh_dispatch_business_start_and_result() {
    let fixtures = fixtures();
    let tasks = &fixtures["tasks"];
    for task in tasks.as_object().unwrap().values() {
        round_trip::<PrivilegeTaskViewV1>(task);
    }

    let load =
        |name: &str| serde_json::from_value::<PrivilegeTaskViewV1>(tasks[name].clone()).unwrap();
    for name in ["login_ok", "sudo_ok", "su_ok"] {
        let task = load(name);
        assert_eq!(task.status, TaskStatusV1::Succeeded);
        assert_eq!(task.command_started, CommandStartedV1::Yes);
        assert_eq!(task.result.unwrap().exit_code, 0);
    }
    let nonzero = load("su_business_nonzero");
    assert_eq!(nonzero.status, TaskStatusV1::Failed);
    assert_eq!(nonzero.result.unwrap().exit_code, 1);
    assert_eq!(nonzero.output_mode, Some(OutputModeV1::Combined));
    assert!(nonzero.error_code.is_none());

    assert_eq!(
        load("awaiting_approval").status,
        TaskStatusV1::WaitingApproval
    );
    for (sample, phase, started) in [
        ("connecting", TaskPhaseV1::Connecting, CommandStartedV1::No),
        (
            "authenticating",
            TaskPhaseV1::Authenticating,
            CommandStartedV1::No,
        ),
        ("executing", TaskPhaseV1::Executing, CommandStartedV1::Yes),
    ] {
        let task = load(sample);
        assert_eq!(task.status, TaskStatusV1::Running);
        assert_eq!(task.phase, Some(phase));
        assert_eq!(task.command_started, started);
    }
    let wait = load("awaiting_su_password");
    assert_eq!(wait.status, TaskStatusV1::Running);
    assert_eq!(wait.phase, Some(TaskPhaseV1::WaitingUser));
    assert_eq!(wait.approval, Some(ApprovalBasisV1::ModeSkipped));
    assert!(wait.waiting_user_until.is_some());
    assert!(wait.dispatched);
    assert_eq!(wait.command_started, CommandStartedV1::No);
    assert!(wait.result.is_none());

    for (sample, status, code) in [
        (
            "policy_denied",
            TaskStatusV1::Rejected,
            PrivilegeErrorCodeV1::PolicyDenied,
        ),
        (
            "gate_paused",
            TaskStatusV1::Rejected,
            PrivilegeErrorCodeV1::GatePaused,
        ),
        (
            "rate_limited",
            TaskStatusV1::Rejected,
            PrivilegeErrorCodeV1::RateLimited,
        ),
        (
            "command_blocked",
            TaskStatusV1::Rejected,
            PrivilegeErrorCodeV1::CommandBlocked,
        ),
        (
            "approval_rejected",
            TaskStatusV1::Rejected,
            PrivilegeErrorCodeV1::ApprovalRejected,
        ),
        (
            "approval_expired",
            TaskStatusV1::Rejected,
            PrivilegeErrorCodeV1::ApprovalExpired,
        ),
        (
            "cancelled_before_business",
            TaskStatusV1::Cancelled,
            PrivilegeErrorCodeV1::OperationCancelled,
        ),
        (
            "user_input_expired",
            TaskStatusV1::TimedOut,
            PrivilegeErrorCodeV1::AuthExpired,
        ),
        (
            "authentication_failed",
            TaskStatusV1::Failed,
            PrivilegeErrorCodeV1::AuthenticationFailed,
        ),
        (
            "login_failed",
            TaskStatusV1::Failed,
            PrivilegeErrorCodeV1::SshAuthFailed,
        ),
        (
            "unsupported",
            TaskStatusV1::Failed,
            PrivilegeErrorCodeV1::UnsupportedOperation,
        ),
        (
            "plan_changed",
            TaskStatusV1::Rejected,
            PrivilegeErrorCodeV1::PlanChanged,
        ),
    ] {
        let task = load(sample);
        assert_eq!(task.status, status);
        assert_eq!(task.error_code, Some(code));
        assert_eq!(task.command_started, CommandStartedV1::No);
        assert!(!task.outcome_unknown);
        assert!(task.result.is_none());
    }

    let unknown = load("unknown_outcome");
    assert_eq!(unknown.status, TaskStatusV1::Unknown);
    assert_eq!(
        unknown.error_code,
        Some(PrivilegeErrorCodeV1::RemoteOutcomeUnknown)
    );
    assert_eq!(unknown.command_started, CommandStartedV1::Unknown);
    assert!(unknown.outcome_unknown);
}

#[test]
fn desktop_prompt_is_distinct_from_agent_task_view() {
    let fixtures = fixtures();
    let prompt_samples = &fixtures["desktop_prompts"];
    let su = round_trip::<DesktopPrivilegePromptV1>(&prompt_samples["su_password"]);
    let sudo = round_trip::<DesktopPrivilegePromptV1>(&prompt_samples["sudo_password"]);
    let otp = round_trip::<DesktopPrivilegePromptV1>(&prompt_samples["one_time_code"]);
    let approval = round_trip::<DesktopApprovalViewV1>(&fixtures["desktop_approval"]);
    let agent_task = &fixtures["tasks"]["awaiting_su_password"];
    let waiting = round_trip::<PrivilegeTaskViewV1>(agent_task);
    assert_eq!(waiting.task_id, su.binding.task_id);
    assert_eq!(waiting.waiting_user_until, Some(su.expires_at));
    assert_eq!(
        approval.task_id,
        fixtures["tasks"]["awaiting_approval"]["task_id"]
    );
    assert_eq!(su.save_target, Some(SaveTargetV1::SuPassword));
    assert_eq!(sudo.save_target, Some(SaveTargetV1::LoginPassword));
    assert_eq!(otp.challenge, ChallengeKindV1::OneTimeCode);
    assert!(otp.save_target.is_none());

    for field in [
        "binding",
        "prompt_id",
        "challenge",
        "save_target",
        "su_password",
    ] {
        assert!(!agent_task.as_object().unwrap().contains_key(field));
        let mut with_desktop_field = agent_task.clone();
        with_desktop_field[field] = json!(SYNTHETIC_MARKER);
        let error = serde_json::from_value::<PrivilegeTaskViewV1>(with_desktop_field)
            .unwrap_err()
            .to_string();
        assert!(error.contains(&format!("unknown field `{field}`")));
        assert!(!error.contains(SYNTHETIC_MARKER));
    }
    for receipt in fixtures["desktop_receipts"].as_array().unwrap() {
        round_trip::<DesktopPromptReceiptV1>(receipt);
    }
}

#[cfg(feature = "daemon")]
#[test]
fn live_daemon_and_mcp_preserve_legacy_host_writes_without_echoing_the_reserved_field() {
    use common::daemon::{McpSession, TestDaemon};
    use reqwest::StatusCode;

    let daemon = TestDaemon::start("privilege-contract-legacy");
    let client = daemon.client();
    let health: Value = client
        .get(daemon.url("/health"))
        .send()
        .unwrap()
        .json()
        .unwrap();
    let capabilities = health["capabilities"].as_array().unwrap();
    for capability in [EXEC_CAPABILITY, HOSTS_CAPABILITY] {
        assert!(capabilities.contains(&json!(capability)));
    }
    assert!(!capabilities.contains(&json!(PROMPTS_CAPABILITY)));
    assert!(!capabilities
        .iter()
        .filter_map(Value::as_str)
        .any(|capability| { capability.starts_with("terminal.credential") }));
    assert_eq!(health["privilege_methods"], json!(["sudo", "su"]));
    for fixture in ["sudo_default", "su_explicit"] {
        let unavailable = client
            .post(daemon.url(PRIVILEGED_TASK_PATH))
            .bearer_auth(&daemon.token)
            .json(&fixtures()["requests"][fixture])
            .send()
            .unwrap();
        assert_eq!(unavailable.status(), StatusCode::NOT_IMPLEMENTED);
        assert_eq!(
            unavailable.json::<Value>().unwrap()["code"],
            "unsupported_operation"
        );
    }

    let legacy = fixtures()["legacy_host"].clone();
    let hosts_url = daemon.url("/hosts");
    let accepted = client
        .post(&hosts_url)
        .bearer_auth(&daemon.token)
        .json(&legacy)
        .send()
        .unwrap();
    assert_eq!(accepted.status(), StatusCode::OK);
    assert!(accepted
        .json::<Value>()
        .unwrap()
        .get("su_password")
        .is_none());
    let path = daemon.dir.join("hosts.json");
    let before = std::fs::read_to_string(&path).unwrap();

    for supplied in [Value::Null, json!(""), json!(SYNTHETIC_MARKER)] {
        let mut host = legacy.clone();
        host["su_password"] = supplied;
        let post = client.post(&hosts_url).json(&host);
        let put = client.put(&hosts_url).json(&json!({
            "intent": "update", "original_name": legacy["name"], "host": host
        }));
        for request in [post, put] {
            let response = request.bearer_auth(&daemon.token).send().unwrap();
            assert_eq!(response.status(), StatusCode::UNPROCESSABLE_ENTITY);
            let body = response.text().unwrap();
            assert!(body.contains(UNAVAILABLE_FIELD));
            assert!(!body.contains(SYNTHETIC_MARKER));
        }
    }

    let mut mcp = McpSession::start(&daemon);
    let mut unsupported_host = legacy.clone();
    unsupported_host["su_password"] = json!(SYNTHETIC_MARKER);
    mcp.call(1, "ssh_add_host", unsupported_host);
    let mcp_result = mcp.next_response().to_string();
    assert!(mcp_result.contains(UNAVAILABLE_FIELD));
    assert!(!mcp_result.contains(SYNTHETIC_MARKER));

    let public_hosts: Value = client
        .get(&hosts_url)
        .bearer_auth(&daemon.token)
        .send()
        .unwrap()
        .json()
        .unwrap();
    let public_hosts = public_hosts.as_array().unwrap();
    assert_eq!(public_hosts.len(), 1);
    assert_eq!(public_hosts[0]["name"], legacy["name"]);
    assert!(public_hosts[0].get("su_password").is_none());

    let persisted = std::fs::read_to_string(&path).unwrap();
    assert_eq!(before, persisted);
    assert!(!persisted.contains("su_password"));
    for name in ["app.log", "daemon.stderr"] {
        let path = daemon.dir.join(name);
        if path.exists() {
            assert!(!std::fs::read_to_string(path)
                .unwrap()
                .contains(SYNTHETIC_MARKER));
        }
    }
}
