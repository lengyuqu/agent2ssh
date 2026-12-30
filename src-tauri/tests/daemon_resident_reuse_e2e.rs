#![cfg(feature = "daemon")]

//! Exercise the real daemon registry and real child shells, and drive CLI and
//! MCP processes that share one daemon token without sharing task state.
mod common;

use agent2ssh::resident_session::{IDLE_TTL_ENV, MAX_SESSIONS_ENV, NAMESPACE_HEADER};
use common::daemon::{body_text, McpSession, TestDaemon};
use reqwest::{blocking::Response, Method};
use serde_json::{json, Value};
use std::path::Path;
use std::process::{Command, Output};
use std::time::{Duration, Instant};

const SESSIONS: &str = "/resident-sessions";
const NAMESPACE: &str = "rest:resident-reuse-test";

fn shell() -> &'static str {
    if cfg!(windows) {
        "pwsh"
    } else {
        "sh"
    }
}

fn pid_command() -> &'static str {
    if cfg!(windows) {
        "$PID"
    } else {
        "echo $$"
    }
}

fn open_args() -> Value {
    json!({"host": format!("local:{}", shell()), "reuse_key": "build"})
}

fn request(
    daemon: &TestDaemon,
    method: Method,
    route: &str,
    token: &str,
    namespace: Option<&str>,
    body: Value,
) -> Response {
    let client = daemon.client();
    let mut call = client.request(method, daemon.url(route)).bearer_auth(token);
    if let Some(namespace) = namespace {
        call = call.header(NAMESPACE_HEADER, namespace);
    }
    if !body.is_null() {
        call = call.json(&body);
    }
    call.send().expect("send isolated daemon request")
}

fn open(daemon: &TestDaemon, body: Value) -> Response {
    request(
        daemon,
        Method::POST,
        SESSIONS,
        &daemon.token,
        Some(NAMESPACE),
        body,
    )
}

fn using(daemon: &TestDaemon, method: Method, route: &str, body: Value) -> Response {
    request(daemon, method, route, &daemon.token, Some(NAMESPACE), body)
}

fn value(response: Response) -> Value {
    assert!(response.status().is_success(), "{}", body_text(response));
    response.json().expect("decode daemon response")
}

fn assert_failure(response: Response, status: u16, expected: &str) {
    assert_eq!(response.status(), status, "{}", body_text(response));
    let result: Value = response.json().expect("decode daemon failure");
    assert!(
        result["code"] == expected
            || result["error"]
                .as_str()
                .unwrap_or_default()
                .contains(expected),
        "{result}"
    );
}

fn session_path(session: &Value) -> String {
    format!("{SESSIONS}/{}", session["id"].as_str().expect("session ID"))
}

fn exec(daemon: &TestDaemon, session: &Value, command: &str) -> Response {
    using(
        daemon,
        Method::POST,
        &format!("{}/exec", session_path(session)),
        json!({"command": command, "force": true}),
    )
}

fn close(daemon: &TestDaemon, session: &Value) {
    value(using(
        daemon,
        Method::DELETE,
        &session_path(session),
        Value::Null,
    ));
}

fn environment(prelude: &str) -> String {
    let encoded = toml::Value::String(prelude.to_owned()).to_string();
    format!(
        "[[environment]]\nid = 'reuse-probe'\nbase = '{}'\nprelude = {encoded}\n",
        shell()
    )
}

fn literal(path: &Path) -> String {
    let path = path.to_str().unwrap();
    let escaped = if cfg!(windows) {
        path.replace('\'', "''")
    } else {
        path.replace('\'', "'\\''")
    };
    format!("'{escaped}'")
}

fn wait_until(mut check: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(12);
    while !check() {
        assert!(Instant::now() < deadline, "condition never reached");
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn concurrent_same_key_warms_one_shell_and_preserves_state() {
    let output = tempfile::tempdir().expect("warmup marker dir");
    let markers = output.path().join("warmup-pids");
    let path = literal(&markers);
    let prelude = if cfg!(windows) {
        format!("Add-Content -LiteralPath {path} -Value $PID; Start-Sleep -Milliseconds 350")
    } else {
        format!("printf '%s\\n' \"$$\" >> {path}; sleep 0.35")
    };
    let daemon = TestDaemon::start_configured(
        "reuse-twenty",
        Some(&environment(&prelude)),
        true,
        |child, _| {
            child.env(MAX_SESSIONS_ENV, "1");
        },
    );
    let mut args = open_args();
    args["host"] = json!("local:reuse-probe");
    let barrier = std::sync::Barrier::new(20);
    let sessions = std::thread::scope(|scope| {
        let callers: Vec<_> = (0..20)
            .map(|_| {
                scope.spawn(|| {
                    barrier.wait();
                    value(open(&daemon, args.clone()))
                })
            })
            .collect();
        callers
            .into_iter()
            .map(|caller| caller.join().unwrap())
            .collect::<Vec<_>>()
    });
    let first = &sessions[0];
    assert!(sessions.iter().all(|session| session["id"] == first["id"]));
    assert_eq!(
        sessions
            .iter()
            .filter(|session| session["reused"] == false)
            .count(),
        1
    );
    assert!(sessions
        .iter()
        .filter(|session| session["reused"] == true)
        .all(|session| session["warmup_ms"] == 0));
    let marker = std::fs::read_to_string(&markers).unwrap();
    let pids: Vec<_> = marker.lines().collect();
    assert_eq!(pids.len(), 1, "prelude ran more than once: {marker}");
    let actual = value(exec(&daemon, first, pid_command()));
    assert_eq!(actual["stdout"].as_str().unwrap().trim(), pids[0]);

    let sub = output.path().join("workspace 子");
    std::fs::create_dir(&sub).unwrap();
    let set = if cfg!(windows) {
        format!(
            "Set-Location -LiteralPath {}; $task_state = 'preserved'",
            literal(&sub)
        )
    } else {
        format!("cd {}; task_state=preserved", literal(&sub))
    };
    value(exec(&daemon, first, &set));
    args["expected_session_id"] = first["id"].clone();
    let hot = value(open(&daemon, args));
    let probe = if cfg!(windows) {
        "(Get-Location).Path; $task_state"
    } else {
        "pwd; echo $task_state"
    };
    let result = value(exec(&daemon, &hot, probe));
    let stdout = result["stdout"].as_str().unwrap();
    assert!(
        stdout.contains("workspace 子") && stdout.contains("preserved"),
        "{stdout}"
    );
    eprintln!(
        "20 opens, one session {} and one PID {}",
        first["id"], pids[0]
    );
    close(&daemon, first);
}

#[test]
fn reuse_isolated_by_token_namespace_host_and_startup_project() {
    let daemon = TestDaemon::start_configured("reuse-isolation", None, true, |_, dir| {
        std::fs::write(dir.join("daemon_tokens.toml"), format!(
            "[[tokens]]\ntoken = 'second-resident-token'\n[tokens.scope]\nallowed_hosts = ['local:{}']\n", shell(),
        )).unwrap();
    });
    let left = daemon.dir.join("checkout-a");
    let right = daemon.dir.join("checkout-b");
    for (dir, marker) in [(&left, "left-root"), (&right, "right-root")] {
        std::fs::create_dir(dir).unwrap();
        std::fs::write(dir.join("same.txt"), marker).unwrap();
    }
    let mut args = open_args();
    args["cwd"] = json!(left);
    let first = value(open(&daemon, args.clone()));
    let other_dir = value(open(
        &daemon,
        json!({"cwd": right, "host": args["host"], "reuse_key": args["reuse_key"]}),
    ));
    assert_ne!(first["id"], other_dir["id"]);
    let command = if cfg!(windows) {
        "Get-Content ./same.txt"
    } else {
        "cat ./same.txt"
    };
    for (session, text) in [(&first, "left-root"), (&other_dir, "right-root")] {
        assert_eq!(
            value(exec(&daemon, session, command))["stdout"]
                .as_str()
                .unwrap()
                .trim(),
            text
        );
    }
    args["expected_session_id"] = other_dir["id"].clone();
    assert_failure(open(&daemon, args.clone()), 409, "resident_state_lost");
    args["expected_session_id"] = Value::Null;
    let other_host = value(open(
        &daemon,
        json!({"host": "local", "cwd": left, "reuse_key": args["reuse_key"]}),
    ));
    assert_ne!(first["id"], other_host["id"]);
    close(&daemon, &other_host);

    for (token, namespace) in [
        (&*daemon.token, "rest:other"),
        ("second-resident-token", NAMESPACE),
    ] {
        let isolated = value(request(
            &daemon,
            Method::POST,
            SESSIONS,
            token,
            Some(namespace),
            args.clone(),
        ));
        assert_ne!(isolated["id"], first["id"]);
        let list = value(request(
            &daemon,
            Method::GET,
            SESSIONS,
            token,
            Some(namespace),
            Value::Null,
        ));
        assert_eq!(list.as_array().unwrap().len(), 1, "{list}");
        assert_eq!(list[0]["id"], isolated["id"]);
        for method in [Method::GET, Method::DELETE] {
            assert_failure(
                request(
                    &daemon,
                    method,
                    &session_path(&first),
                    token,
                    Some(namespace),
                    Value::Null,
                ),
                400,
                "unknown resident session",
            );
        }
        assert_failure(
            request(
                &daemon,
                Method::POST,
                &format!("{}/exec", session_path(&first)),
                token,
                Some(namespace),
                json!({"command": pid_command()}),
            ),
            400,
            "unknown resident session",
        );
        value(request(
            &daemon,
            Method::DELETE,
            &session_path(&isolated),
            token,
            Some(namespace),
            Value::Null,
        ));
    }
    assert_failure(
        request(
            &daemon,
            Method::POST,
            SESSIONS,
            &daemon.token,
            None,
            args.clone(),
        ),
        400,
        "requires the",
    );
    let bare = json!({"host": args["host"]});
    let a = value(open(&daemon, bare.clone()));
    let b = value(open(&daemon, bare));
    assert_ne!(a["id"], b["id"]);
    assert_eq!(a["reused"], false);
    for session in [&first, &other_dir, &a, &b] {
        close(&daemon, session);
    }
}

#[test]
fn failed_warmup_releases_admission_and_config_edits_conflict() {
    let failed = if cfg!(windows) {
        "throw 'fixture warmup failure'"
    } else {
        "false"
    };
    let succeeded = if cfg!(windows) {
        "$reuse_fixture = 'one'"
    } else {
        "reuse_fixture=one"
    };
    let other = if cfg!(windows) {
        "$reuse_fixture = 'changed'"
    } else {
        "reuse_fixture=changed"
    };
    let daemon = TestDaemon::start_configured(
        "reuse-failed",
        Some(&environment(failed)),
        true,
        |child, _| {
            child.env(MAX_SESSIONS_ENV, "1");
        },
    );
    let config = daemon
        .dir
        .join(agent2ssh::local_environments::ENVIRONMENTS_FILE);
    let mut args = open_args();
    args["host"] = json!("local:reuse-probe");
    assert_failure(
        open(&daemon, args.clone()),
        400,
        "resident session prelude failed",
    );
    std::fs::write(&config, environment(succeeded)).unwrap();
    let first = value(open(&daemon, args.clone()));
    assert_eq!(first["reused"], false);

    std::fs::write(&config, environment(other)).unwrap();
    assert_failure(open(&daemon, args.clone()), 409, "resident_reuse_conflict");
    args["expected_session_id"] = first["id"].clone();
    assert_failure(open(&daemon, args.clone()), 409, "resident_reuse_conflict");
    close(&daemon, &first);
    assert_failure(open(&daemon, args.clone()), 409, "resident_state_lost");
    args["expected_session_id"] = Value::Null;
    let replacement = value(open(&daemon, args));
    assert_ne!(replacement["id"], first["id"]);
    let command = if cfg!(windows) {
        "$reuse_fixture"
    } else {
        "echo $reuse_fixture"
    };
    assert_eq!(
        value(exec(&daemon, &replacement, command))["stdout"]
            .as_str()
            .unwrap()
            .trim(),
        "changed"
    );
    close(&daemon, &replacement);
}

#[test]
fn resident_close_cancels_queued_commands_and_daemon_restart_loses_state() {
    let mut daemon = TestDaemon::start_configured("reuse-restart", None, true, |child, _| {
        child.env("AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN", "1");
    });
    let args = open_args();
    let session = value(open(&daemon, args.clone()));
    let queued = daemon.dir.join("queued-must-not-write");
    let active = if cfg!(windows) {
        "'worker-entered'; Start-Sleep -Seconds 30"
    } else {
        "echo worker-entered; sleep 30"
    };
    let write = if cfg!(windows) {
        format!(
            "Set-Content -LiteralPath {} -Value queued",
            literal(&queued)
        )
    } else {
        format!("echo queued > {}", literal(&queued))
    };
    std::thread::scope(|scope| {
        let running = scope.spawn(|| exec(&daemon, &session, active));
        wait_until(|| {
            value(using(
                &daemon,
                Method::GET,
                &session_path(&session),
                Value::Null,
            ))["output"]
                .as_str()
                .unwrap()
                .contains("worker-entered")
        });
        let waiting = scope.spawn(|| exec(&daemon, &session, &write));
        std::thread::sleep(Duration::from_millis(150));
        close(&daemon, &session);
        assert_failure(running.join().unwrap(), 400, "closed");
        assert_failure(waiting.join().unwrap(), 400, "closed");
        assert!(!queued.exists());
    });
    let fresh = value(open(&daemon, args.clone()));
    assert_ne!(fresh["id"], session["id"]);
    value(using(
        &daemon,
        Method::POST,
        "/shutdown",
        json!({"expect_pid": daemon.child.id()}),
    ));
    wait_until(|| daemon.child.try_wait().unwrap().is_some());
    daemon.child = TestDaemon::spawn(&daemon.dir, &daemon.addr);
    daemon.wait_until_serving().unwrap();
    let mut expected = args.clone();
    expected["expected_session_id"] = fresh["id"].clone();
    assert_failure(open(&daemon, expected), 409, "resident_state_lost");
    assert_eq!(
        value(using(&daemon, Method::GET, SESSIONS, Value::Null)),
        json!([])
    );
    let replacement = value(open(&daemon, args));
    assert_ne!(replacement["id"], fresh["id"]);
    close(&daemon, &replacement);
}

#[test]
fn expired_idle_slot_rejects_continuity_without_rewarming() {
    let daemon = TestDaemon::start_configured("reuse-idle", None, true, |child, _| {
        child.env(IDLE_TTL_ENV, "1").env(MAX_SESSIONS_ENV, "1");
    });
    let mut args = open_args();
    let session = value(open(&daemon, args.clone()));
    std::thread::sleep(Duration::from_millis(1250));
    args["expected_session_id"] = session["id"].clone();
    assert_failure(open(&daemon, args.clone()), 409, "resident_state_lost");
    args["expected_session_id"] = Value::Null;
    let new = value(open(&daemon, args));
    assert_ne!(new["id"], session["id"]);
    close(&daemon, &new);
}

fn mcp_call(client: &mut McpSession, tool: &str, args: Value) -> Value {
    client.call(1, tool, args);
    client.next_response()
}

fn mcp_value(response: Value) -> Value {
    assert_ne!(response["result"]["isError"], true, "{response}");
    let value = &response["result"]["structuredContent"];
    assert!(!value.is_null(), "{response}");
    value.clone()
}

fn cli(daemon: &TestDaemon, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env(agent2ssh::store::CONFIG_DIR_ENV, &daemon.dir)
        .env("AGENT2SSH_DAEMON_ADDR", &daemon.addr)
        .args(args)
        .output()
        .expect("run real agent2ssh CLI against the fixture")
}

fn cli_value(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).expect("read CLI JSON")
}

#[test]
fn independent_mcp_processes_and_explicit_cli_namespaces() {
    let daemon = TestDaemon::start("reuse-surfaces");
    let mut first = McpSession::start(&daemon);
    let mut second = McpSession::start(&daemon);
    let mut args = open_args();
    let a = mcp_value(mcp_call(&mut first, "resident_session_open", args.clone()));
    let b = mcp_value(mcp_call(&mut second, "resident_session_open", args.clone()));
    assert_ne!(a["id"], b["id"]);
    let crossed = mcp_call(
        &mut second,
        "resident_session_exec",
        json!({"session_id": a["id"], "command": pid_command()}),
    );
    assert_eq!(crossed["result"]["isError"], true, "{crossed}");
    args["expected_session_id"] = a["id"].clone();
    let hot = mcp_value(mcp_call(&mut first, "resident_session_open", args.clone()));
    assert_eq!(hot["id"], a["id"]);
    assert_eq!(hot["reused"], true);
    let lost = mcp_call(&mut second, "resident_session_open", args.clone());
    assert_eq!(
        lost["result"]["structuredContent"]["error"]["code"], "resident_state_lost",
        "{lost}"
    );
    for (client, session) in [(&mut first, a), (&mut second, b)] {
        mcp_value(mcp_call(
            client,
            "resident_session_close",
            json!({"session_id": session["id"]}),
        ));
    }
    let host = args["host"].as_str().unwrap();
    let bare = cli(
        &daemon,
        &["resident", "open", "--host", host, "--reuse-key", "build"],
    );
    assert!(
        !bare.status.success()
            && String::from_utf8_lossy(&bare.stderr).contains("--client-namespace")
    );
    let cold = cli_value(cli(
        &daemon,
        &[
            "resident",
            "open",
            "--host",
            host,
            "--reuse-key",
            "build",
            "--client-namespace",
            "alpha",
            "--json",
        ],
    ));
    let id = cold["id"].as_str().unwrap();
    let hot = cli_value(cli(
        &daemon,
        &[
            "resident",
            "open",
            "--host",
            host,
            "--reuse-key",
            "build",
            "--client-namespace",
            "alpha",
            "--expected-session-id",
            id,
            "--json",
        ],
    ));
    assert_eq!(cold["reused"], false);
    assert_eq!(hot["reused"], true);
    assert_eq!(hot["id"], id);
    let denied = cli(
        &daemon,
        &[
            "resident",
            "exec",
            id,
            pid_command(),
            "--client-namespace",
            "beta",
            "--json",
        ],
    );
    assert!(
        !denied.status.success()
            && String::from_utf8_lossy(&denied.stderr).contains("unknown resident session")
    );
    let result = cli_value(cli(
        &daemon,
        &[
            "resident",
            "exec",
            id,
            pid_command(),
            "--client-namespace",
            "alpha",
            "--force",
            "--json",
        ],
    ));
    assert!(result["stdout"]
        .as_str()
        .unwrap()
        .trim()
        .parse::<u32>()
        .is_ok());
    cli_value(cli(
        &daemon,
        &[
            "resident",
            "close",
            id,
            "--client-namespace",
            "alpha",
            "--json",
        ],
    ));
}

#[test]
fn cancelling_the_only_waiter_releases_a_warming_slot() {
    let temp = tempfile::tempdir().unwrap();
    let marker = temp.path().join("warmup-entered");
    let prelude = if cfg!(windows) {
        format!(
            "Set-Content -LiteralPath {} -Value started; Start-Sleep -Seconds 25",
            literal(&marker)
        )
    } else {
        format!("echo started > {}; sleep 25", literal(&marker))
    };
    let daemon = TestDaemon::start_configured(
        "reuse-cancel",
        Some(&environment(&prelude)),
        true,
        |child, _| {
            child.env(MAX_SESSIONS_ENV, "1");
        },
    );
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap();
    let result = client
        .post(daemon.url(SESSIONS))
        .bearer_auth(&daemon.token)
        .header(NAMESPACE_HEADER, NAMESPACE)
        .json(&json!({"host": "local:reuse-probe", "reuse_key": "cancelled"}))
        .send();
    assert!(result.unwrap_err().is_timeout());
    assert!(
        marker.exists(),
        "the cancelled request never started warming"
    );
    wait_until(|| {
        let result = open(&daemon, open_args());
        if result.status().is_success() {
            close(&daemon, &value(result));
            return true;
        }
        assert_failure(result, 400, "resident session limit reached");
        false
    });
    let sessions = value(using(&daemon, Method::GET, SESSIONS, Value::Null));
    assert_eq!(sessions, json!([]));
}

#[test]
fn hot_open_and_resident_commands_obey_approval_and_never_replay() {
    let daemon = TestDaemon::start("reuse-approval");
    let mut args = open_args();
    let open = value(open(&daemon, args.clone()));
    args["expected_session_id"] = open["id"].clone();
    let hit_file = daemon.dir.join("one-hit.txt");
    let command = if cfg!(windows) {
        format!("Add-Content -LiteralPath {} -Value run", literal(&hit_file))
    } else {
        format!("echo run >> {}", literal(&hit_file))
    };
    let policy = json!([
        {"name": "open approval", "hosts": [args["host"]], "command_pattern": "resident-session open", "requires_approval": true, "ttl_secs": 20},
        {"name": "write approval", "hosts": [args["host"]], "command_pattern": command, "requires_approval": true, "ttl_secs": 20}
    ]);
    value(using(&daemon, Method::PUT, "/approval/policies", policy));
    let handle_request = |action, approve, expected| {
        std::thread::scope(|scope| {
            let pending = scope.spawn(|| {
                if action == "open" {
                    self::open(&daemon, args.clone())
                } else {
                    using(
                        &daemon,
                        Method::POST,
                        &format!("{}/exec", session_path(&open)),
                        json!({"command": command}),
                    )
                }
            });
            let mut id = None;
            wait_until(|| {
                let requests = value(using(&daemon, Method::GET, "/approvals", Value::Null));
                id = requests
                    .as_array()
                    .unwrap()
                    .iter()
                    .find(|approval| {
                        approval["status"] == "pending" && approval["command"] == expected
                    })
                    .and_then(|approval| approval["id"].as_str())
                    .map(str::to_owned);
                id.is_some()
            });
            assert!(!pending.is_finished());
            assert!(
                !hit_file.exists(),
                "a pending approval already ran the command"
            );
            let decision = if approve { "approve" } else { "reject" };
            value(using(
                &daemon,
                Method::POST,
                &format!("/approvals/{}/{decision}", id.unwrap()),
                json!({}),
            ));
            pending.join().unwrap()
        })
    };
    assert_failure(
        handle_request("open", false, "resident-session open"),
        403,
        "command rejected by approver",
    );
    let hot = value(handle_request("open", true, "resident-session open"));
    assert_eq!(hot["id"], open["id"]);
    assert_eq!(hot["reused"], true);
    assert_failure(
        handle_request("exec", false, &command),
        403,
        "command rejected by approver",
    );
    assert!(!hit_file.exists());
    value(handle_request("exec", true, &command));
    assert_eq!(
        std::fs::read_to_string(hit_file)
            .unwrap()
            .lines()
            .collect::<Vec<_>>(),
        ["run"]
    );
    close(&daemon, &open);
}

#[cfg(windows)]
#[test]
#[ignore = "requires installed PowerShell, Ubuntu WSL and Visual Studio Build Tools"]
fn installed_shells_cold_and_hot_reuse() {
    let daemon = TestDaemon::start("reuse-installed-shells");
    for (host, command) in [
        ("local:pwsh", "$PID; $PSVersionTable.PSVersion.ToString()"),
        ("local:vs", "$PID; where.exe cl"),
        ("local:wsl", "echo $$; printf '%s\\n' \"$WSL_DISTRO_NAME\""),
        (
            "local:wsl:Ubuntu",
            "echo $$; printf '%s\\n' \"$WSL_DISTRO_NAME\"",
        ),
    ] {
        let mut args = json!({"host": host, "reuse_key": "installed-probe"});
        let cold_start = Instant::now();
        let cold = value(open(&daemon, args.clone()));
        let cold_elapsed = cold_start.elapsed();
        let initial = value(exec(&daemon, &cold, command));
        assert_eq!(initial["command_status"], "succeeded", "{initial}");
        args["expected_session_id"] = cold["id"].clone();
        let hot_start = Instant::now();
        let hot = value(open(&daemon, args));
        let hot_elapsed = hot_start.elapsed();
        let reused = value(exec(&daemon, &hot, command));
        assert_eq!(hot["id"], cold["id"]);
        assert_eq!(hot["warmup_ms"], 0);
        assert_eq!(hot["reused"], true);
        assert_eq!(reused["stdout"], initial["stdout"]);
        assert!(
            initial["stdout"]
                .as_str()
                .unwrap()
                .lines()
                .any(|line| line.parse::<u32>().is_ok()),
            "{initial}"
        );
        eprintln!(
            "{host} cold open {cold_elapsed:?}; warmup {}; hot open {hot_elapsed:?}; output {}",
            cold["warmup_ms"], reused["stdout"]
        );
        close(&daemon, &cold);
    }
}
