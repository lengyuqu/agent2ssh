#![cfg(feature = "daemon")]

//! AUTH-13 production routes over a real daemon and isolated synthetic data.
#[path = "common/daemon.rs"]
#[allow(dead_code)]
mod fixture;

use fixture::TestDaemon;
use reqwest::blocking::{RequestBuilder, Response};
use reqwest::{Method, StatusCode};
use serde_json::{json, Value};
use std::{
    fs,
    io::ErrorKind,
    net::TcpListener,
    path::Path,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

const PROFILE: &str = "/desktop/host-privileges";
const STATE: &str = "/desktop/host-privileges/state";
const WORKFLOW: &str = "X-Agent2SSH-Workflow-Instance";
const MASTER: &str = "auth13-fixture-master";
const SU_OLD: &str = "AUTH13_SYNTHETIC_SU_OLD";
const SU_NEW: &str = "AUTH13_SYNTHETIC_SU_NEW";
const LOGIN: &str = "AUTH13_SYNTHETIC_LOGIN";
const PASSPHRASE: &str = "AUTH13_SYNTHETIC_PASSPHRASE";
const INVALID: &str = "AUTH13_SYNTHETIC_INVALID_FIELD";
const SCOPED: &str = "auth13-fixture-scoped-token";
const HOST: &str = "auth13-host";

fn secret_env(command: &mut Command, _dir: &Path) {
    command
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env("AGENT2SSH_MASTER_PASSWORD", MASTER)
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env_remove("DYLD_INSERT_LIBRARIES");
}

fn start() -> TestDaemon {
    TestDaemon::start_configured("auth13", None, true, |command, dir| {
        secret_env(command, dir);
        fs::write(
            dir.join("daemon_tokens.toml"),
            format!(
                "[[tokens]]\ntoken = \"{SCOPED}\"\n[tokens.scope]\nallowed_hosts = [\"{HOST}\"]\n"
            ),
        )
        .unwrap();
    })
}

fn assert_private(bytes: &[u8]) {
    for marker in [MASTER, SU_OLD, SU_NEW, LOGIN, PASSPHRASE, INVALID] {
        assert!(!bytes
            .windows(marker.len())
            .any(|part| part == marker.as_bytes()));
    }
}

fn response(response: Response, status: StatusCode) -> Value {
    let actual = response.status();
    let body = response.bytes().unwrap();
    assert_private(&body);
    assert_eq!(actual, status, "{}", String::from_utf8_lossy(&body));
    serde_json::from_slice(&body).unwrap()
}

fn send(request: RequestBuilder, status: StatusCode) -> Value {
    response(request.send().unwrap(), status)
}

fn request(daemon: &TestDaemon, method: Method, path: &str) -> RequestBuilder {
    daemon
        .client()
        .request(method, daemon.url(path))
        .bearer_auth(&daemon.token)
}

fn read(daemon: &TestDaemon, path: &str) -> Value {
    send(request(daemon, Method::GET, path), StatusCode::OK)
}

fn state(daemon: &TestDaemon, instance: &str, host: &str, status: StatusCode) -> Value {
    send(
        request(daemon, Method::POST, STATE)
            .header(WORKFLOW, instance)
            .json(&json!({"host": host})),
        status,
    )
}

fn write_request(daemon: &TestDaemon, instance: &str, body: &Value) -> RequestBuilder {
    request(daemon, Method::PUT, PROFILE)
        .header(WORKFLOW, instance)
        .json(body)
}

fn create(profile: &Value, action: &str, replacement: Option<&str>) -> Value {
    json!({
        "write": {"intent":"create", "host":profile},
        "action":action, "replacement":replacement
    })
}

fn update(
    old: &Value,
    revision: &Value,
    profile: &Value,
    action: &str,
    replacement: Option<&str>,
) -> Value {
    json!({
        "write": {"intent":"update", "original_name":old["name"], "expected":old, "host":profile},
        "action":action, "expected_revision":revision, "replacement":replacement
    })
}

fn instance(health: &Value) -> &str {
    health["instance_id"].as_str().unwrap()
}

fn has_capability(health: &Value, capability: &str) -> bool {
    health["capabilities"]
        .as_array()
        .unwrap()
        .iter()
        .any(|value| value == capability)
}

fn files(daemon: &TestDaemon) -> (Vec<u8>, Vec<u8>) {
    (
        fs::read(daemon.dir.join("hosts.json")).unwrap(),
        fs::read(daemon.dir.join("secrets.enc")).unwrap(),
    )
}

#[test]
fn profile_and_credentials_share_one_cas_with_a_redacted_receipt() {
    let mut daemon = start();
    let health = read(&daemon, "/health");
    assert!(has_capability(&health, "hosts.privilege.v1"));
    let original_instance = instance(&health);
    assert_eq!(
        state(&daemon, original_instance, HOST, StatusCode::NOT_FOUND)["error"],
        "host does not exist"
    );
    assert!(!daemon.dir.join("secrets.enc").exists());
    let created = send(
        write_request(
            &daemon,
            original_instance,
            &create(
                &json!({"name":HOST, "host":"127.0.0.1", "user":"fixture", "proxy_id":" ", "password":LOGIN, "passphrase":PASSPHRASE}),
                "replace",
                Some(SU_OLD),
            ),
        ),
        StatusCode::OK,
    );
    assert_eq!(created["proxy_id"], Value::Null);
    assert_eq!(created["password"], Value::Null);
    assert_eq!(created["passphrase"], Value::Null);
    assert!(created.get("su_password").is_none());
    assert_eq!(read(&daemon, "/hosts"), json!([created]));
    let initial = state(&daemon, original_instance, HOST, StatusCode::OK);
    assert_eq!(initial.as_object().unwrap().len(), 3);
    assert_eq!(initial["su_password"], "configured");
    let previous = files(&daemon);

    let first_profile = json!({"name":HOST,"host":"127.0.0.1","user":"fixture","tags":["first"]});
    let second_profile = json!({"name":HOST,"host":"127.0.0.1","user":"fixture","tags":["second"]});
    let first = write_request(
        &daemon,
        original_instance,
        &update(
            &created,
            &initial["revision"],
            &first_profile,
            "replace",
            Some(SU_NEW),
        ),
    );
    let second = write_request(
        &daemon,
        original_instance,
        &update(
            &created,
            &initial["revision"],
            &second_profile,
            "clear",
            None,
        ),
    );
    let mut saved = std::thread::scope(|threads| {
        let first = threads.spawn(move || first.send().unwrap());
        let second = threads.spawn(move || second.send().unwrap());
        [first.join().unwrap(), second.join().unwrap()]
    });
    saved.sort_by_key(|item| item.status());
    let [winner, conflict] = saved;
    let winner = response(winner, StatusCode::OK);
    assert_eq!(
        response(conflict, StatusCode::CONFLICT)["error"],
        "host or credential revision changed"
    );
    assert_eq!(read(&daemon, "/hosts"), json!([winner]));
    let current = state(&daemon, original_instance, HOST, StatusCode::OK);
    assert_ne!(current["revision"], initial["revision"]);
    assert_eq!(
        current["su_password"],
        if winner["tags"] == json!(["first"]) {
            "configured"
        } else {
            "not_configured"
        }
    );
    assert_ne!(files(&daemon), previous);

    let stale = update(&winner, &initial["revision"], &first_profile, "keep", None);
    let before_stale = files(&daemon);
    assert_eq!(
        send(
            write_request(&daemon, original_instance, &stale),
            StatusCode::CONFLICT
        )["error"],
        "host or credential revision changed"
    );
    assert_eq!(files(&daemon), before_stale);
    let after_keep = send(
        write_request(
            &daemon,
            original_instance,
            &update(&winner, &current["revision"], &first_profile, "keep", None),
        ),
        StatusCode::OK,
    );
    let current = state(&daemon, original_instance, HOST, StatusCode::OK);
    let before_wrong_snapshot = files(&daemon);
    assert_eq!(
        send(
            write_request(
                &daemon,
                original_instance,
                &update(
                    &created,
                    &current["revision"],
                    &second_profile,
                    "keep",
                    None
                )
            ),
            StatusCode::CONFLICT
        )["error"],
        "host or credential revision changed"
    );
    assert_eq!(files(&daemon), before_wrong_snapshot);

    // Make the reboot check deterministic even if the concurrent clear won.
    let renamed = json!({"name":"auth13-renamed","host":"127.0.0.1","user":"fixture"});
    let renamed = send(
        write_request(
            &daemon,
            original_instance,
            &update(
                &after_keep,
                &current["revision"],
                &renamed,
                "replace",
                Some(SU_NEW),
            ),
        ),
        StatusCode::OK,
    );
    let persisted = state(&daemon, original_instance, "auth13-renamed", StatusCode::OK);
    assert_eq!(persisted["su_password"], "configured");
    let same_addr = daemon.addr.clone();
    daemon.restart_with(&same_addr, secret_env);
    let restarted = read(&daemon, "/health");
    assert_ne!(instance(&restarted), original_instance);
    assert_eq!(
        send(
            request(&daemon, Method::GET, "/hosts").header(WORKFLOW, original_instance),
            StatusCode::CONFLICT,
        )["code"],
        "remote_instance_changed"
    );
    assert_eq!(
        send(
            request(&daemon, Method::GET, "/hosts").header(WORKFLOW, instance(&restarted)),
            StatusCode::OK,
        ),
        json!([renamed])
    );
    assert_eq!(
        state(
            &daemon,
            original_instance,
            "auth13-renamed",
            StatusCode::CONFLICT
        )["code"],
        "remote_instance_changed"
    );
    assert_eq!(
        state(
            &daemon,
            instance(&restarted),
            "auth13-renamed",
            StatusCode::OK
        ),
        persisted
    );
    assert_eq!(
        state(&daemon, instance(&restarted), HOST, StatusCode::NOT_FOUND)["error"],
        "host does not exist"
    );
    let mut moved = renamed.clone();
    moved["user"] = json!("other-user");
    let moved = send(
        write_request(
            &daemon,
            instance(&restarted),
            &update(&renamed, &persisted["revision"], &moved, "keep", None),
        ),
        StatusCode::OK,
    );
    let moved_state = state(
        &daemon,
        instance(&restarted),
        "auth13-renamed",
        StatusCode::OK,
    );
    assert_eq!(moved_state["su_password"], "unavailable");
    let cleared = send(
        write_request(
            &daemon,
            instance(&restarted),
            &update(&moved, &moved_state["revision"], &moved, "clear", None),
        ),
        StatusCode::OK,
    );
    assert_eq!(read(&daemon, "/hosts"), json!([cleared]));
    assert_eq!(
        state(
            &daemon,
            instance(&restarted),
            "auth13-renamed",
            StatusCode::OK
        )["su_password"],
        "not_configured"
    );
    for entry in fs::read_dir(&daemon.dir).unwrap() {
        let path = entry.unwrap().path();
        if path.is_file() {
            assert_private(&fs::read(path).unwrap());
        }
    }
}

#[test]
fn management_requires_loopback_admin_and_current_instance_and_keeps_legacy_host_writes() {
    let mut daemon = start();
    let health = read(&daemon, "/health");
    let current = instance(&health);
    let plain = json!({"name": HOST,"host":"127.0.0.1","user":"fixture"});
    let body = create(&plain, "replace", Some(SU_OLD));
    let client = daemon.client();
    let bare_read = client
        .post(daemon.url(STATE))
        .header(WORKFLOW, current)
        .json(&json!({"host":HOST}));
    let bare_write = client
        .put(daemon.url(PROFILE))
        .header(WORKFLOW, current)
        .json(&body);
    for req in [bare_read, bare_write] {
        assert_eq!(
            send(req.try_clone().unwrap(), StatusCode::UNAUTHORIZED)["error"],
            "unauthorized"
        );
        assert_eq!(
            send(req.bearer_auth(SCOPED), StatusCode::FORBIDDEN)["error"],
            "this endpoint requires the unrestricted admin token"
        );
    }
    assert_eq!(
        send(
            request(&daemon, Method::PUT, PROFILE).json(&body),
            StatusCode::CONFLICT
        )["code"],
        "remote_instance_changed"
    );
    let wrong_instance = "00000000-0000-0000-0000-000000000000";
    assert_eq!(
        send(
            write_request(&daemon, wrong_instance, &body),
            StatusCode::CONFLICT
        )["code"],
        "remote_instance_changed"
    );
    assert_eq!(
        state(&daemon, wrong_instance, HOST, StatusCode::CONFLICT)["code"],
        "remote_instance_changed"
    );

    for malformed in [
        create(&plain, INVALID, None),
        create(&plain, "clear", None),
        create(&plain, "keep", Some(SU_OLD)),
        create(&plain, "replace", Some("")),
        json!({"action":"keep","write":{"intent":"create","host":{"name":HOST,"host":"127.0.0.1","su_password":INVALID}}}),
    ] {
        let response = write_request(&daemon, current, &malformed).send().unwrap();
        let status = response.status();
        assert!(matches!(
            status,
            StatusCode::BAD_REQUEST | StatusCode::UNPROCESSABLE_ENTITY
        ));
        assert!(self::response(response, status)["error"].is_string());
    }
    assert_eq!(read(&daemon, "/hosts"), json!([]));
    assert!(!daemon.dir.join("secrets.enc").exists());
    let old = send(
        request(&daemon, Method::PUT, "/hosts").json(&json!({"intent":"create","host":plain})),
        StatusCode::OK,
    );
    let scoped_hosts = send(
        daemon
            .client()
            .get(daemon.url("/hosts"))
            .bearer_auth(SCOPED)
            .header(WORKFLOW, current),
        StatusCode::OK,
    );
    assert_eq!(scoped_hosts, json!([old]));
    let initial = state(&daemon, current, HOST, StatusCode::OK);
    assert_eq!(initial["su_password"], "not_configured");
    let missing_revision = update(&old, &Value::Null, &old, "keep", None);
    assert_eq!(
        send(
            write_request(&daemon, current, &missing_revision),
            StatusCode::BAD_REQUEST
        )["error"],
        "update requires original_name, expected and expected_revision; create omits them"
    );
    let configured = send(
        write_request(
            &daemon,
            current,
            &update(&old, &initial["revision"], &old, "replace", Some(SU_OLD)),
        ),
        StatusCode::OK,
    );
    let before = files(&daemon);
    for value in [Value::Null, json!(""), json!(INVALID)] {
        let mut host = old.clone();
        host["su_password"] = value;
        let nested = json!({"intent":"update","original_name":HOST,"host":host});
        for req in [
            request(&daemon, Method::POST, "/hosts").json(&host),
            request(&daemon, Method::PUT, "/hosts").json(&nested),
        ] {
            let response = req.send().unwrap();
            assert_eq!(response.status(), StatusCode::UNPROCESSABLE_ENTITY);
            let text = response.text().unwrap();
            assert!(text.contains("su_password"));
            assert_private(text.as_bytes());
        }
    }
    assert_eq!(files(&daemon), before);
    let changed = send(request(&daemon, Method::PUT, "/hosts").json(&json!({"intent":"update","original_name":HOST,"expected":configured,"host":{"name":HOST,"host":"127.0.0.1","user":"fixture","tags":["old-editor"]}})), StatusCode::OK);
    assert_eq!(changed["tags"], json!(["old-editor"]));
    assert_eq!(
        state(&daemon, current, HOST, StatusCode::OK)["su_password"],
        "configured"
    );

    let nonloopback = format!("0.0.0.0:{}", daemon.addr.rsplit_once(':').unwrap().1);
    daemon.restart_with(&nonloopback, secret_env);
    let exposed = read(&daemon, "/health");
    assert!(has_capability(&exposed, "hosts.write"));
    assert!(!has_capability(&exposed, "hosts.privilege.v1"));
    assert_eq!(exposed["privilege_methods"], json!([]));
    let denied = request(&daemon, Method::POST, "/tasks/privileged").json(&json!({
        "host":HOST, "command":"id -u", "request_id":"non-loopback"
    }));
    assert_eq!(
        send(denied, StatusCode::NOT_IMPLEMENTED)["code"],
        "unsupported_operation"
    );
    assert_eq!(
        state(&daemon, instance(&exposed), HOST, StatusCode::FORBIDDEN)["error"],
        "host credential management requires a loopback daemon"
    );
    assert_eq!(
        send(
            write_request(&daemon, instance(&exposed), &body),
            StatusCode::FORBIDDEN
        )["error"],
        "host credential management requires a loopback daemon"
    );
    assert_eq!(read(&daemon, "/hosts"), json!([changed]));
}

#[test]
fn unsupported_output_never_dispatches_or_creates_receipts_for_either_method() {
    let mut daemon = start();
    let target = TcpListener::bind("127.0.0.1:0").unwrap();
    target.set_nonblocking(true).unwrap();
    let host = json!({"name":HOST,"host":"127.0.0.1","port":target.local_addr().unwrap().port()});
    send(
        request(&daemon, Method::PUT, "/hosts").json(&json!({"intent":"create","host":host})),
        StatusCode::OK,
    );
    let health = read(&daemon, "/health");
    assert!(has_capability(&health, "exec.privilege.v1"));
    assert_eq!(health["privilege_methods"], json!(["sudo", "su"]));
    assert!(!has_capability(&health, "prompts.privilege.v1"));
    assert!(!health["capabilities"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .any(|item| item.starts_with("terminal.credential")));
    let initial_tasks = read(&daemon, "/tasks");
    let initial_metrics = read(&daemon, "/metrics");
    let ask = |daemon: &TestDaemon, body: &Value| {
        request(daemon, Method::POST, "/tasks/privileged").json(body)
    };
    let task = json!({"request_id":"auth13-refused","host":HOST,"command":"printf auth13"});
    let mut su = task.clone();
    su["method"] = json!("su");
    su["required_output_mode"] = json!("combined");
    let mut combined = task.clone();
    combined["required_output_mode"] = json!("combined");
    for request in [&su, &combined] {
        for _ in 0..2 {
            assert_eq!(
                send(ask(&daemon, request), StatusCode::NOT_IMPLEMENTED)["code"],
                "unsupported_operation"
            );
        }
    }
    for field in [
        "stdin",
        "answer",
        "source",
        "password",
        "force",
        "target_account",
    ] {
        let mut request = task.clone();
        request[field] = json!(INVALID);
        assert_eq!(
            send(ask(&daemon, &request), StatusCode::UNPROCESSABLE_ENTITY)["error"],
            "invalid privileged task request"
        );
    }
    let fake_query = "/tasks?request_id=auth13-refused&source=cli";
    for token in [&daemon.token, SCOPED] {
        let result = send(
            daemon
                .client()
                .get(daemon.url(fake_query))
                .bearer_auth(token),
            StatusCode::NOT_FOUND,
        );
        assert_eq!(result["code"], "remote_outcome_unknown");
        assert!(result.get("tasks").is_none());
    }
    assert_eq!(read(&daemon, "/tasks"), initial_tasks);
    let after_metrics = read(&daemon, "/metrics");
    assert_eq!(after_metrics["exec_total"], initial_metrics["exec_total"]);
    assert_eq!(
        after_metrics["approvals_total"],
        initial_metrics["approvals_total"]
    );
    assert!(!daemon.dir.join("task_receipts.json").exists());
    assert!(!daemon.dir.join("secrets.enc").exists());
    send(
        request(&daemon, Method::POST, "/gate/pause").json(&json!({})),
        StatusCode::OK,
    );
    let ordinary = send(
        request(&daemon, Method::POST, "/tasks").json(&task),
        StatusCode::OK,
    );
    assert_eq!(ordinary["created"], true);
    let task_id = ordinary["task_id"].as_str().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let status = read(&daemon, &format!("/tasks/{task_id}"));
        if status["finished"] == true {
            assert_eq!(status["dispatched"], false);
            break;
        }
        assert!(Instant::now() < deadline, "ordinary task did not finish");
        std::thread::sleep(Duration::from_millis(25));
    }
    let ordinary = read(&daemon, &format!("/tasks/{task_id}/result"));
    assert_eq!(ordinary["error"]["error"], "execution gate paused");
    assert_eq!(read(&daemon, "/tasks")["tasks"][0]["task_id"], task_id);
    assert_eq!(
        send(
            request(&daemon, Method::GET, fake_query),
            StatusCode::NOT_FOUND
        )["code"],
        "remote_outcome_unknown",
    );
    let same_addr = daemon.addr.clone();
    daemon.restart_with(&same_addr, secret_env);
    assert_eq!(
        send(ask(&daemon, &su), StatusCode::NOT_IMPLEMENTED)["code"],
        "unsupported_operation"
    );
    assert_eq!(
        send(
            request(&daemon, Method::GET, fake_query),
            StatusCode::NOT_FOUND
        )["code"],
        "remote_outcome_unknown"
    );
    assert_eq!(target.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
}

#[test]
fn cli_and_mcp_refuse_unknown_hosts_for_both_methods() {
    let daemon = start();
    let cli = |args: &[&str]| {
        let mut command = Command::new(env!("CARGO_BIN_EXE_agent2ssh"));
        secret_env(&mut command, &daemon.dir);
        let output = command
            .env("AGENT2SSH_CONFIG_DIR", &daemon.dir)
            .env("AGENT2SSH_DAEMON_ADDR", &daemon.addr)
            .stdout(Stdio::piped())
            .args(args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert_private(&output.stdout);
        assert_private(&output.stderr);
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };
    let mut mcp = fixture::McpSession::start(&daemon);
    for method in ["sudo", "su"] {
        let result = cli(&[
            "exec",
            HOST,
            "id",
            "--privileged",
            "--method",
            method,
            "--request-id",
            "auth13-client-refuse",
            "--json",
        ]);
        assert_eq!(result["error"]["code"], "unsupported_operation");
        mcp.call(1, "ssh_exec", json!({"host":HOST,"command":"id","privileged":true,"method":method,"request_id":"auth13-client-refuse"}));
        assert_eq!(
            mcp.next_response()["result"]["structuredContent"]["error"]["code"],
            "unsupported_operation"
        );
    }
    assert_eq!(
        cli(&["task", "lookup", "auth13-client-refuse", "--json"])["error"]["code"],
        "remote_outcome_unknown"
    );
    mcp.call(
        2,
        "ssh_task_list",
        json!({"request_id":"auth13-client-refuse"}),
    );
    assert_eq!(
        mcp.next_response()["result"]["structuredContent"]["error"]["code"],
        "remote_outcome_unknown"
    );
    assert_eq!(read(&daemon, "/tasks")["tasks"], json!([]));
}

#[cfg(target_os = "macos")]
fn host_write_error_hook() -> (tempfile::TempDir, std::path::PathBuf) {
    let hook = tempfile::tempdir().unwrap();
    let dylib = hook.path().join("host-write-error.dylib");
    let built = Command::new("clang")
        .args(["-dynamiclib", "-o"])
        .arg(&dylib)
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/crash_hook.c"))
        .status()
        .unwrap();
    assert!(built.success(), "compile the macOS write fault fixture");
    (hook, dylib)
}

#[cfg(target_os = "macos")]
#[test]
fn a_real_post_commit_error_requires_reconciliation() {
    let (_hook, dylib) = host_write_error_hook();
    let daemon = TestDaemon::start_configured("auth13-write-error", None, true, |command, dir| {
        secret_env(command, dir);
        command
            .env("DYLD_INSERT_LIBRARIES", &dylib)
            .env("A2S_HOOK_STAGE", "fail-host-permissions");
    });
    let health = read(&daemon, "/health");
    let current = instance(&health);
    let body = create(
        &json!({"name":HOST,"host":"127.0.0.1","user":"fixture"}),
        "replace",
        Some(SU_OLD),
    );
    let failure = send(
        write_request(&daemon, current, &body),
        StatusCode::INTERNAL_SERVER_ERROR,
    );
    assert_eq!(failure["code"], "host_write_outcome_unknown");
    assert!(
        daemon.dir.join(".commit.json").exists(),
        "the real store entered the paired commit"
    );
    assert_eq!(read(&daemon, "/hosts")[0]["name"], HOST);
    assert_eq!(
        state(&daemon, current, HOST, StatusCode::OK)["su_password"],
        "configured"
    );
    assert!(
        !daemon.dir.join(".commit.json").exists(),
        "read recovered the completed commit"
    );
    let (host_file, secrets_file) = files(&daemon);
    assert_private(&host_file);
    assert_private(&secrets_file);
}

#[cfg(target_os = "macos")]
#[test]
fn a_committed_write_with_unchanged_file_metadata_refreshes_the_inventory() {
    let (_hook, dylib) = host_write_error_hook();
    let mut daemon = start();
    let one = send(
        request(&daemon, Method::PUT, "/hosts").json(
            &json!({"intent":"create","host":{"name":HOST,"host":"127.0.0.1","tags":["one"]}}),
        ),
        StatusCode::OK,
    );
    let path = daemon.dir.join("hosts.json");
    let before = fs::metadata(&path).unwrap();
    let addr = daemon.addr.clone();
    daemon.restart_with(&addr, |command, dir| {
        secret_env(command, dir);
        command
            .env("DYLD_INSERT_LIBRARIES", &dylib)
            .env("A2S_HOOK_STAGE", "fail-host-permissions");
    });
    assert_eq!(read(&daemon, "/hosts"), json!([one]));
    let health = read(&daemon, "/health");
    let current = instance(&health);
    let revision = state(&daemon, current, HOST, StatusCode::OK);
    let mut two = one.clone();
    two["tags"] = json!(["two"]);
    let failure = send(
        write_request(
            &daemon,
            current,
            &update(&one, &revision["revision"], &two, "keep", None),
        ),
        StatusCode::INTERNAL_SERVER_ERROR,
    );
    assert_eq!(failure["code"], "host_write_outcome_unknown");
    let after = fs::metadata(&path).unwrap();
    assert_eq!(before.len(), after.len());
    assert_eq!(before.modified().unwrap(), after.modified().unwrap());
    let disk: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(disk["hosts"][0]["tags"], json!(["two"]));
    assert_eq!(read(&daemon, "/hosts"), json!([two]));
}

#[test]
fn loopback_sudo_respects_the_gate_and_deduplicates_before_ssh() {
    check_paused_method("sudo")
}

#[test]
fn loopback_su_respects_the_gate_and_deduplicates_before_ssh() {
    check_paused_method("su")
}

fn check_paused_method(method: &str) {
    let daemon = start();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let host = json!({"name":HOST,"host":"127.0.0.1","port":listener.local_addr().unwrap().port(),"user":"fixture"});
    send(
        request(&daemon, Method::PUT, "/hosts").json(&json!({"intent":"create","host":host})),
        StatusCode::OK,
    );
    send(
        request(&daemon, Method::POST, "/gate/pause").json(&json!({})),
        StatusCode::OK,
    );
    let submit = |cmd: &str| {
        request(&daemon, Method::POST, "/tasks/privileged")
            .json(&json!({"host":HOST,"request_id":"same","command":cmd,"method":method}))
    };
    let first = send(submit("id -u"), StatusCode::OK);
    assert_eq!(first["created"], true);
    let id = first["task_id"].as_str().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let status = read(&daemon, &format!("/tasks/{id}"));
        if status["finished"] == true {
            break;
        }
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(25));
    }
    let result = read(&daemon, &format!("/tasks/{id}/result"));
    assert_eq!(result["error"]["code"], "gate_paused");
    assert_eq!(result["command_started"], "no");
    assert_eq!(result["dispatched"], false);
    let again = send(submit("id -u"), StatusCode::OK);
    assert_eq!(again["created"], false);
    assert_eq!(again["task_id"], id);
    assert_eq!(
        send(submit("whoami"), StatusCode::CONFLICT)["code"],
        "request_id_conflict"
    );
    let row = read(&daemon, "/tasks?request_id=same&source=desktop");
    assert_eq!(row["tasks"][0]["task_id"], id);
    assert_eq!(row["tasks"][0]["source"], "daemon");
    assert_eq!(listener.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
}
