#![cfg(feature = "daemon")]

//! An MCP `ssh_exec` reaches the daemon, so an approval policy can ask a person.
//!
//! `ssh_exec` used to run inside the MCP process, which authorizes with no
//! approval handler: a command an approval policy covers was a hard failure that
//! no one was ever asked about, and the gate, the rate limits and the retained
//! connections the daemon holds were all out of reach. Now the MCP server hands
//! the exec to the local daemon when there is one, and does it itself only when
//! the daemon cannot be reached at all.
//!
//! These drive the real `agent2ssh-mcp` against the real `agent2ssh-daemon` and a
//! real sshd, with a person played by the test: it finds the pending approval
//! card over the daemon's own API and answers it.
//!
//! Skipped unless `AGENT2SSH_TEST_SSH_PORT` and `AGENT2SSH_TEST_SSH_KEY` name a
//! reachable sshd (same variables as `exec_retained.rs`).

mod common;

use std::time::{Duration, Instant};

use common::daemon::{result_text, McpSession, TestDaemon};
use common::ssh_proxy::Proxy;
use serde_json::{json, Value};

struct Target {
    host: String,
    port: u16,
    user: String,
    key: String,
}

fn target() -> Option<Target> {
    let port = std::env::var("AGENT2SSH_TEST_SSH_PORT")
        .ok()
        .and_then(|raw| raw.trim().parse::<u16>().ok())
        .filter(|port| *port != 0)?;
    let key = std::env::var("AGENT2SSH_TEST_SSH_KEY")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())?;
    Some(Target {
        host: std::env::var("AGENT2SSH_TEST_SSH_HOST").unwrap_or_else(|_| "127.0.0.1".to_string()),
        port,
        user: std::env::var("AGENT2SSH_TEST_SSH_USER").unwrap_or_else(|_| "root".to_string()),
        key,
    })
}

/// The command text the approval policy below matches.
const NEEDS_APPROVAL: &str = "echo needs-approval-marker";

/// A daemon, an MCP server bound to it, a counting proxy in front of the sshd,
/// and a host profile `fixture` that goes through the proxy.
struct Rig {
    daemon: TestDaemon,
    mcp: McpSession,
    proxy: Proxy,
}

impl Rig {
    fn new(label: &str) -> Option<Self> {
        let Some(target) = target() else {
            assert!(
                std::env::var("AGENT2SSH_TEST_REQUIRE_SSH").as_deref() != Ok("1"),
                "AGENT2SSH_TEST_REQUIRE_SSH=1 but AGENT2SSH_TEST_SSH_PORT / _KEY are not both set"
            );
            eprintln!(
                "skipping: set AGENT2SSH_TEST_SSH_PORT and AGENT2SSH_TEST_SSH_KEY to run against a real sshd"
            );
            return None;
        };
        let proxy = Proxy::start(&target.host, target.port);
        let daemon = TestDaemon::start(label);
        std::fs::write(
            daemon.dir.join("hosts.json"),
            serde_json::to_vec_pretty(&json!({
                "schema_version": 1,
                "hosts": [{
                    "name": "fixture",
                    "host": "127.0.0.1",
                    "port": proxy.port,
                    "user": target.user,
                    "key_path": target.key,
                }],
            }))
            .unwrap(),
        )
        .expect("write hosts.json");
        std::fs::write(
            daemon.dir.join("approval_policies.toml"),
            r#"
[[policies]]
name = "ask before the marker command"
hosts = ["fixture"]
command_pattern = "*needs-approval-marker*"
requires_approval = true
"#,
        )
        .expect("write approval_policies.toml");
        let mcp = McpSession::start(&daemon);
        Some(Self { daemon, mcp, proxy })
    }

    fn api(&self, method: reqwest::Method, path: &str) -> reqwest::blocking::Response {
        self.api_with(method, path, None)
    }

    fn api_with(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Value>,
    ) -> reqwest::blocking::Response {
        let mut request = self
            .daemon
            .client()
            .request(method, self.daemon.url(path))
            .bearer_auth(&self.daemon.token);
        if let Some(body) = body {
            request = request.json(&body);
        }
        request
            .send()
            .unwrap_or_else(|error| panic!("{path}: {error}"))
    }

    /// The approval card a person would see: wait for it to appear.
    fn pending_approval(&self) -> Value {
        let deadline = Instant::now() + Duration::from_secs(20);
        while Instant::now() < deadline {
            let cards: Vec<Value> = self
                .api(reqwest::Method::GET, "/approvals")
                .json()
                .expect("approvals list");
            if let Some(card) = cards.into_iter().find(|card| card["status"] == "pending") {
                return card;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        panic!("no approval card appeared: the exec never reached the daemon");
    }

    fn call(&mut self, id: u64, tool: &str, arguments: Value) -> Value {
        self.mcp.call(id, tool, arguments);
        self.mcp.next_response()
    }
}

fn exec_args(command: &str) -> Value {
    json!({ "host": "fixture", "command": command, "reason": "mcp via daemon test" })
}

fn error_code(response: &Value) -> &str {
    response["result"]["structuredContent"]["error"]["code"]
        .as_str()
        .unwrap_or_else(|| panic!("not an error result: {response}"))
}

#[test]
fn a_policy_covered_exec_waits_for_a_person_and_runs_when_approved() {
    let Some(mut rig) = Rig::new("approve") else {
        return;
    };

    // The call blocks on the card, so ask without reading the answer yet.
    rig.mcp.call(1, "ssh_exec", exec_args(NEEDS_APPROVAL));
    let card = rig.pending_approval();
    assert_eq!(card["host"], "fixture");
    assert!(
        card["command"]
            .as_str()
            .unwrap()
            .contains("needs-approval-marker"),
        "the card shows another command: {card}"
    );
    let approve = rig.api(
        reqwest::Method::POST,
        &format!("/approvals/{}/approve", card["id"].as_str().unwrap()),
    );
    assert!(
        approve.status().is_success(),
        "approve: {}",
        approve.status()
    );

    let response = rig.mcp.next_response();
    assert!(response["result"].get("isError").is_none(), "{response}");
    let text = result_text(&response);
    assert!(text.starts_with("exit_code: 0 | "), "{text:?}");
    assert!(text.contains("needs-approval-marker"), "{text:?}");
}

#[test]
fn a_rejected_exec_comes_back_as_a_rejection_the_model_can_read() {
    let Some(mut rig) = Rig::new("reject") else {
        return;
    };

    rig.mcp.call(1, "ssh_exec", exec_args(NEEDS_APPROVAL));
    let card = rig.pending_approval();
    let reject = rig.api(
        reqwest::Method::POST,
        &format!("/approvals/{}/reject", card["id"].as_str().unwrap()),
    );
    assert!(reject.status().is_success(), "reject: {}", reject.status());

    let response = rig.mcp.next_response();
    assert_eq!(response["result"]["isError"], true, "{response}");
    assert_eq!(error_code(&response), "approval_rejected", "{response}");
    let text = result_text(&response);
    assert!(
        text.contains("\nHint: A person rejected this command"),
        "{text:?}"
    );
    // And it did not run anyway.
    assert!(!text.contains("needs-approval-marker\n"), "{text:?}");
}

#[test]
fn an_exec_no_policy_covers_runs_without_a_card() {
    let Some(mut rig) = Rig::new("plain") else {
        return;
    };

    let response = rig.call(1, "ssh_exec", exec_args("echo no-card-needed"));
    let text = result_text(&response);
    assert!(text.starts_with("exit_code: 0 | "), "{text:?}");
    assert!(text.contains("no-card-needed"), "{text:?}");
    let cards: Vec<Value> = rig
        .api(reqwest::Method::GET, "/approvals")
        .json()
        .expect("approvals list");
    assert!(
        cards.is_empty(),
        "an unrelated exec raised a card: {cards:?}"
    );
}

#[test]
fn ssh_exec_multi_asks_too() {
    let Some(mut rig) = Rig::new("multi") else {
        return;
    };

    rig.mcp.call(
        1,
        "ssh_exec_multi",
        json!({ "hosts": ["fixture"], "command": NEEDS_APPROVAL }),
    );
    let card = rig.pending_approval();
    let approve = rig.api(
        reqwest::Method::POST,
        &format!("/approvals/{}/approve", card["id"].as_str().unwrap()),
    );
    assert!(approve.status().is_success());

    let response = rig.mcp.next_response();
    assert!(response["result"].get("isError").is_none(), "{response}");
    let results = &response["result"]["structuredContent"];
    assert!(
        results.to_string().contains("needs-approval-marker"),
        "the batch did not run: {results}"
    );
}

#[test]
fn a_paused_gate_stops_an_mcp_exec_with_a_code_and_a_hint() {
    let Some(mut rig) = Rig::new("gate") else {
        return;
    };

    let pause = rig.api_with(
        reqwest::Method::POST,
        "/gate/pause",
        Some(json!({ "reason": "mcp via daemon test" })),
    );
    assert!(pause.status().is_success(), "pause: {}", pause.status());
    let response = rig.call(1, "ssh_exec", exec_args("echo should-not-run"));
    assert_eq!(response["result"]["isError"], true, "{response}");
    assert_eq!(error_code(&response), "gate_paused", "{response}");
    let text = result_text(&response);
    assert!(text.contains("agent2ssh resume"), "{text:?}");
    assert!(!text.contains("should-not-run\n"), "{text:?}");

    let resume = rig.api_with(reqwest::Method::POST, "/gate/resume", Some(json!({})));
    assert!(resume.status().is_success());
    let response = rig.call(2, "ssh_exec", exec_args("echo runs-again"));
    assert!(result_text(&response).contains("runs-again"), "{response}");
}

/// A daemon that is not there must not be the end of `ssh_exec`: a stale
/// `daemon.token` with nothing listening is the everyday case. The exec runs in
/// the MCP process as it always did — and, with no way to ask a person, a command
/// an approval policy covers is refused with a code that says why.
#[test]
fn without_a_daemon_ssh_exec_runs_in_process_and_a_policy_hit_is_refused() {
    let Some(mut rig) = Rig::new("fallback") else {
        return;
    };
    // Kill the daemon but leave its token file: "connection refused", not "no token".
    let _ = rig.daemon.child.kill();
    let _ = rig.daemon.child.wait();

    let response = rig.call(1, "ssh_exec", exec_args("echo ran-in-process"));
    assert!(response["result"].get("isError").is_none(), "{response}");
    assert!(result_text(&response).contains("ran-in-process"));

    let response = rig.call(2, "ssh_exec", exec_args(NEEDS_APPROVAL));
    assert_eq!(response["result"]["isError"], true, "{response}");
    assert_eq!(error_code(&response), "approval_required", "{response}");
}

/// The retained connection is only reused by the process that holds it, so
/// `ssh_connect` has to land where `ssh_exec` does.
#[test]
fn ssh_connect_and_ssh_exec_meet_in_the_daemon() {
    let Some(mut rig) = Rig::new("connect") else {
        return;
    };

    let connected = rig.call(1, "ssh_connect", json!({ "host": "fixture" }));
    assert_eq!(
        connected["result"]["structuredContent"]["backend"], "daemon",
        "{connected}"
    );
    assert_eq!(rig.proxy.accepted(), 1, "the daemon's retained connection");

    for round in 1..=3 {
        let response = rig.call(
            10 + round,
            "ssh_exec",
            exec_args(&format!("echo round-{round}")),
        );
        assert!(
            result_text(&response).contains(&format!("round-{round}")),
            "{response}"
        );
    }
    assert_eq!(
        rig.proxy.accepted(),
        1,
        "three execs must ride the connection the daemon retained"
    );

    // The status the model sees is the daemon's, where the connection is.
    let status = rig.call(20, "ssh_connection_status", json!({}));
    // A list comes back wrapped: `structuredContent` is always an object.
    let hosts = status["result"]["structuredContent"]["result"]
        .as_array()
        .unwrap_or_else(|| panic!("status is not a list: {status}"));
    let fixture = hosts
        .iter()
        .find(|host| host["host"] == "fixture")
        .unwrap_or_else(|| panic!("no fixture in {status}"));
    assert_eq!(fixture["connected"], true, "{status}");

    let disconnected = rig.call(30, "ssh_disconnect", json!({ "host": "fixture" }));
    assert_eq!(
        disconnected["result"]["structuredContent"]["backend"], "daemon",
        "{disconnected}"
    );
    let response = rig.call(31, "ssh_exec", exec_args("echo after-disconnect"));
    assert!(result_text(&response).contains("after-disconnect"));
    assert_eq!(rig.proxy.accepted(), 2, "back to one connection per exec");
}

/// The one way the daemon-first route could make things worse: a daemon that
/// takes the request and then drops the connection may already have run the
/// command, so the MCP server must report that, not quietly run it again in its
/// own process. A refused connection (nothing sent) is the only fallback case.
#[test]
fn a_connection_lost_after_the_request_went_out_is_not_retried_in_process() {
    use std::io::Read;
    use std::net::TcpListener;

    let Some(target) = target() else {
        eprintln!("skipping: set AGENT2SSH_TEST_SSH_PORT and AGENT2SSH_TEST_SSH_KEY");
        return;
    };
    // The sshd sits behind a proxy only to be counted: a fallback to an
    // in-process exec would have to open a connection to it.
    let proxy = Proxy::start(&target.host, target.port);

    // A "daemon" that reads the request and hangs up without answering.
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind the fake daemon");
    let addr = listener.local_addr().unwrap().to_string();
    let fake = std::thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let mut buf = [0u8; 4096];
            let _ = stream.read(&mut buf);
            // Dropped here: the connection closes with no response.
        }
    });

    let dir = tempfile::Builder::new()
        .prefix("a2s-fake-daemon-")
        .tempdir()
        .expect("config dir")
        .keep();
    std::fs::write(dir.join("daemon.token"), "fake-daemon-token").unwrap();
    std::fs::write(
        dir.join("hosts.json"),
        serde_json::to_vec_pretty(&json!({
            "schema_version": 1,
            "hosts": [{
                "name": "fixture",
                "host": "127.0.0.1",
                "port": proxy.port,
                "user": target.user,
                "key_path": target.key,
            }],
        }))
        .unwrap(),
    )
    .unwrap();

    let mut mcp = McpSession::start_in(&dir, &addr);
    mcp.call(1, "ssh_exec", exec_args("echo must-not-run"));
    let response = mcp.next_response();
    let _ = fake.join();

    assert_eq!(response["result"]["isError"], true, "{response}");
    assert_eq!(error_code(&response), "daemon_error", "{response}");
    let text = result_text(&response);
    assert!(
        text.contains("ssh_audit"),
        "the hint must say to check the audit: {text:?}"
    );
    assert_eq!(
        proxy.accepted(),
        0,
        "the exec was run in the MCP process after the daemon had the request"
    );
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn ordinary_sftp_reuses_daemon_connection_and_round_trips_content() {
    use base64::Engine;
    use sha2::{Digest, Sha256};
    let Some(mut rig) = Rig::new("sftp-retained") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let remote = format!("/tmp/a2s-batch1-{}", uuid::Uuid::new_v4());
    let source = rig.daemon.dir.join("synthetic-source");
    let destination = rig.daemon.dir.join("synthetic-destination");
    let bytes = "中文\n abc\n".repeat(100).into_bytes();
    std::fs::write(&source, &bytes).unwrap();
    let first = format!("{remote}/中文 空格.txt");
    let renamed = format!("{remote}/中文 -> 改名.txt");
    let call = |rig: &mut Rig, id, tool, args| {
        let reply = rig.call(id, tool, args);
        assert_ne!(
            reply["result"]["isError"],
            true,
            "{tool}: {}",
            result_text(&reply)
        );
        reply["result"]["structuredContent"].clone()
    };
    call(&mut rig, 1, "ssh_connect", json!({"host":"fixture"}));
    assert_eq!(rig.proxy.accepted(), 1);
    call(
        &mut rig,
        2,
        "ssh_sftp_mkdir",
        json!({"host":"fixture","path":remote}),
    );
    call(
        &mut rig,
        3,
        "ssh_sftp_upload",
        json!({"host":"fixture","local_path":source,"remote_path":first,"timeout_secs":5,"transfer_id":"upload-test"}),
    );
    let mut elapsed = Vec::new();
    for round in 0..20 {
        let start = Instant::now();
        let tool = if round % 2 == 0 {
            "ssh_sftp_ls"
        } else {
            "ssh_sftp_stat"
        };
        let path = if round % 2 == 0 { &remote } else { &first };
        let result = call(
            &mut rig,
            10 + round,
            tool,
            json!({"host":"fixture","path":path,"timeout_secs":5}),
        );
        assert!(result["stdout"].as_str().unwrap().contains("中文 空格.txt"));
        elapsed.push(start.elapsed().as_micros());
    }
    elapsed.sort_unstable();
    eprintln!(
        "SFTP warm 20 samples p50={}us p95={}us handshakes={}",
        elapsed[9],
        elapsed[18],
        rig.proxy.accepted() - 1
    );
    assert_eq!(rig.proxy.accepted(), 1, "warm listing/stat must not dial");
    call(
        &mut rig,
        30,
        "ssh_sftp_rename",
        json!({"host":"fixture","old_path":first,"new_path":renamed,"timeout_secs":5}),
    );
    let cap = rig.call(
        31,
        "ssh_sftp_download",
        json!({"host":"fixture","remote_path":renamed,"local_path":destination,"max_mb":0}),
    );
    assert_eq!(cap["result"]["isError"], true);
    assert!(!destination.exists());
    call(
        &mut rig,
        32,
        "ssh_sftp_download",
        json!({"host":"fixture","remote_path":renamed,"local_path":destination,"max_mb":1,"transfer_id":"download-test"}),
    );
    assert_eq!(std::fs::read(&destination).unwrap(), bytes);
    let page = call(
        &mut rig,
        33,
        "ssh_sftp_read",
        json!({"host":"fixture","path":renamed,"max_bytes":2}),
    );
    assert_eq!(page["truncated"], true);
    assert_eq!(page["next_offset"], 2);
    assert_eq!(page["utf8_text"], false);
    let engine = base64::engine::general_purpose::STANDARD;
    assert_eq!(
        engine
            .decode(page["content_base64"].as_str().unwrap())
            .unwrap(),
        bytes[..2]
    );
    let page = call(
        &mut rig,
        34,
        "ssh_sftp_read",
        json!({"host":"fixture","path":renamed,"offset":2}),
    );
    assert_eq!(page["truncated"], false);
    assert_eq!(
        engine
            .decode(page["content_base64"].as_str().unwrap())
            .unwrap(),
        bytes[2..]
    );
    let conflict = rig.call(
        35,
        "ssh_sftp_write",
        json!({"host":"fixture","path":renamed,"content_base64":"","expected_sha256":"bad"}),
    );
    assert_eq!(conflict["result"]["isError"], true);
    let after = call(
        &mut rig,
        36,
        "ssh_sftp_read",
        json!({"host":"fixture","path":renamed}),
    );
    assert_eq!(
        engine
            .decode(after["content_base64"].as_str().unwrap())
            .unwrap(),
        bytes
    );
    let chmod = rig.call(
        370,
        "ssh_exec",
        json!({"host":"fixture", "command":format!("chmod 640 '{renamed}'"),"timeout_secs":5}),
    );
    assert_eq!(chmod["result"]["structuredContent"]["exit_code"], 0);
    let binary = (0..5 * 1024 * 1024)
        .map(|i| (i % 251) as u8)
        .collect::<Vec<_>>();
    let digest = hex::encode(Sha256::digest(&binary));
    let written = call(
        &mut rig,
        37,
        "ssh_sftp_write",
        json!({"host":"fixture","path":renamed,"content_base64":engine.encode(&binary),"expected_sha256":after["sha256"],"timeout_secs":10}),
    );
    assert_eq!(written["sha256"], digest);
    let read = call(
        &mut rig,
        38,
        "ssh_sftp_read",
        json!({"host":"fixture","path":renamed,"max_bytes":5*1024*1024,"timeout_secs":10}),
    );
    assert_eq!(read["sha256"], digest);
    assert_eq!(read["truncated"], false);
    assert_eq!(
        engine
            .decode(read["content_base64"].as_str().unwrap())
            .unwrap(),
        binary
    );
    let stat = call(
        &mut rig,
        380,
        "ssh_sftp_stat",
        json!({"host":"fixture","path":renamed}),
    );
    assert!(stat["stdout"].as_str().unwrap().contains("-rw-r-----"));
    let empty = format!("{remote}/empty");
    call(
        &mut rig,
        39,
        "ssh_sftp_write",
        json!({"host":"fixture","path":empty,"content_base64":""}),
    );
    let read = call(
        &mut rig,
        40,
        "ssh_sftp_read",
        json!({"host":"fixture","path":empty}),
    );
    assert_eq!(read["size"], 0);
    assert_eq!(read["content_base64"], "");
    assert_eq!(read["truncated"], false);
    call(
        &mut rig,
        41,
        "ssh_sftp_rm",
        json!({"host":"fixture","path":empty}),
    );
    call(
        &mut rig,
        42,
        "ssh_sftp_rm",
        json!({"host":"fixture","path":renamed}),
    );
    call(
        &mut rig,
        43,
        "ssh_sftp_rmdir",
        json!({"host":"fixture","path":remote}),
    );
    assert_eq!(
        rig.proxy.accepted(),
        1,
        "all ordinary SFTP calls reused the connection"
    );
    // Concurrent protocol calls: one exec times out, another capture and an
    // SFTP stat must still finish on the retained connection.
    rig.mcp.call(
        44,
        "ssh_exec",
        json!({"host":"fixture","command":"sleep 3","timeout_secs":1}),
    );
    rig.mcp.call(
        45,
        "ssh_sftp_stat",
        json!({"host":"fixture","path":"/tmp","timeout_secs":5}),
    );
    rig.mcp.call(
        46,
        "ssh_exec",
        json!({"host":"fixture","command":"echo other-channel","timeout_secs":5}),
    );
    let replies = (0..3).map(|_| rig.mcp.next_response()).collect::<Vec<_>>();
    for id in [45, 46] {
        let reply = replies.iter().find(|r| r["id"] == id).unwrap();
        assert_ne!(reply["result"]["isError"], true, "{reply}");
    }
    assert_eq!(rig.proxy.accepted(), 1);
    rig.proxy.sever_all();
    call(
        &mut rig,
        47,
        "ssh_sftp_stat",
        json!({"host":"fixture","path":"/tmp","timeout_secs":5}),
    );
    assert!(
        rig.proxy.accepted() >= 2,
        "dead connection must use a fresh one"
    );
    call(&mut rig, 48, "ssh_disconnect", json!({"host":"fixture"}));
}

#[test]
fn capture_without_stdin_sends_eof_but_retained_connection_stays_open() {
    let Some(mut rig) = Rig::new("stdin-eof") else {
        return;
    };
    rig.call(1, "ssh_connect", json!({"host":"fixture"}));
    for (id, command, stdin, expected) in [
        (2, "cat", None, ""),
        (3, "cat", Some(""), ""),
        (4, "cat", Some("first\n第二\n"), "first\n第二\n"),
        (5, "read value", None, ""),
    ] {
        let mut args = json!({"host":"fixture","command":command,"timeout_secs":5});
        if let Some(input) = stdin {
            args["stdin"] = json!(input);
        }
        let start = Instant::now();
        let reply = rig.call(id, "ssh_exec", args);
        assert_ne!(reply["result"]["isError"], true, "{reply}");
        assert_eq!(reply["result"]["structuredContent"]["stdout"], expected);
        assert_eq!(
            reply["result"]["structuredContent"]["exit_code"],
            if id == 5 { 1 } else { 0 }
        );
        assert!(start.elapsed() < Duration::from_secs(5));
    }
    assert_eq!(rig.proxy.accepted(), 1);
}

/// This case needs the sshd on this same loopback network (rather than a
/// container's separate namespace), because the echo target runs beside it.
#[test]
fn forward_loopback_first_connection_measurement() {
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    };
    if std::env::var("AGENT2SSH_TEST_FORWARD_LOOPBACK").as_deref() != Ok("1") {
        eprintln!("skipping forward measurement: requires sshd in the same loopback namespace");
        return;
    }
    let Some(rig) = Rig::new("forward-first") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let target = TcpListener::bind("127.0.0.1:0").unwrap();
    target.set_nonblocking(true).unwrap();
    let target_port = target.local_addr().unwrap().port();
    let stop = Arc::new(AtomicBool::new(false));
    let target_stop = stop.clone();
    let thread = std::thread::spawn(move || {
        while !target_stop.load(Ordering::Relaxed) {
            if let Ok((mut stream, _)) = target.accept() {
                std::thread::spawn(move || {
                    stream.set_nonblocking(false).unwrap();
                    stream
                        .set_read_timeout(Some(Duration::from_secs(5)))
                        .unwrap();
                    let mut buf = [0; 4];
                    if stream.read_exact(&mut buf).is_ok() {
                        let _ = stream.write_all(&buf);
                    }
                });
            } else {
                std::thread::sleep(Duration::from_millis(2));
            }
        }
    });
    struct Stop(Arc<AtomicBool>, Option<std::thread::JoinHandle<()>>);
    impl Drop for Stop {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Relaxed);
            if let Some(thread) = self.1.take() {
                let _ = thread.join();
            }
        }
    }
    let _stop = Stop(stop, Some(thread));
    let mut setup = Vec::new();
    let mut cold = Vec::new();
    let mut warm = Vec::new();
    let probe = |addr: std::net::SocketAddr| {
        let started = Instant::now();
        let mut socket = TcpStream::connect_timeout(&addr, Duration::from_secs(5)).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        socket.write_all(b"a2s!").unwrap();
        let mut out = [0; 4];
        if let Err(error) = socket.read_exact(&mut out) {
            eprintln!(
                "forward failure {addr}: {error}; log={}",
                std::fs::read_to_string(rig.daemon.dir.join("app.log")).unwrap_or_default()
            );
            panic!("forward first byte failed: {error}");
        }
        assert_eq!(&out, b"a2s!");
        started.elapsed().as_micros()
    };
    let begin = rig.proxy.accepted();
    for round in 0..30 {
        let free = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = free.local_addr().unwrap().port();
        drop(free);
        let started = Instant::now();
        let response=rig.api_with(reqwest::Method::POST,"/forwards",Some(json!({"host":"fixture","direction":"local","bind_port":port,"target_host":"127.0.0.1","target_port":target_port})));
        assert!(
            response.status().is_success(),
            "{}",
            common::daemon::body_text(response)
        );
        let rule: Value = response.json().unwrap();
        setup.push(started.elapsed().as_micros());
        let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
        cold.push(probe(addr));
        warm.push(probe(addr));
        if round == 0 {
            let ipv6 = std::net::SocketAddr::new(std::net::Ipv6Addr::LOCALHOST.into(), port);
            if TcpStream::connect_timeout(&ipv6, Duration::from_millis(100)).is_ok() {
                eprintln!("IPv6 first byte={}us", probe(ipv6));
            }
            std::thread::scope(|scope| {
                let handles = (0..4)
                    .map(|_| scope.spawn(|| probe(addr)))
                    .collect::<Vec<_>>();
                for handle in handles {
                    handle.join().unwrap();
                }
            });
        }
        let deleted = rig.api(
            reqwest::Method::DELETE,
            &format!("/forwards/{}", rule["id"].as_str().unwrap()),
        );
        assert!(deleted.status().is_success());
        // A listener no longer exists on the stopped rule's port.
        assert!(TcpStream::connect_timeout(&addr, Duration::from_millis(100)).is_err());
    }
    // A listening rule can still have an unreachable remote target. Verify
    // the failure, stop the rule, and immediately bind the same local port
    // again with the now-reachable target.
    let unavailable = TcpListener::bind("127.0.0.1:0").unwrap();
    let unavailable_port = unavailable.local_addr().unwrap().port();
    drop(unavailable);
    let free = TcpListener::bind("127.0.0.1:0").unwrap();
    let local_port = free.local_addr().unwrap().port();
    drop(free);
    let create = |target_port| -> Value {
        let response = rig.api_with(reqwest::Method::POST, "/forwards", Some(json!({"host":"fixture","direction":"local","bind_port":local_port,"target_host":"127.0.0.1","target_port":target_port})));
        assert!(
            response.status().is_success(),
            "{}",
            common::daemon::body_text(response)
        );
        response.json().unwrap()
    };
    let unavailable_rule = create(unavailable_port);
    let addr = std::net::SocketAddr::from(([127, 0, 0, 1], local_port));
    let mut socket = TcpStream::connect_timeout(&addr, Duration::from_secs(5)).unwrap();
    socket
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let _ = socket.write_all(b"a2s!");
    let mut out = [0; 4];
    assert!(socket.read_exact(&mut out).is_err());
    drop(socket);
    let removed = rig.api(
        reqwest::Method::DELETE,
        &format!("/forwards/{}", unavailable_rule["id"].as_str().unwrap()),
    );
    assert!(removed.status().is_success());
    let repaired = create(target_port);
    eprintln!(
        "forward inaccessible target distinguished, stop/rebind first byte={}us",
        probe(addr)
    );
    assert!(rig
        .api(
            reqwest::Method::DELETE,
            &format!("/forwards/{}", repaired["id"].as_str().unwrap())
        )
        .status()
        .is_success());
    for (label, samples) in [
        ("setup", &mut setup),
        ("first", &mut cold),
        ("second", &mut warm),
    ] {
        samples.sort_unstable();
        eprintln!(
            "forward {label} 30 samples p50={}us p95={}us",
            samples[14], samples[28]
        );
    }
    eprintln!("forward total handshakes={}", rig.proxy.accepted() - begin);
}

#[test]
fn lost_sftp_write_response_is_not_replayed_and_source_is_audited() {
    ambiguous_sftp_write_response_is_not_replayed(false);
}

#[test]
fn malformed_successful_sftp_response_is_not_replayed() {
    ambiguous_sftp_write_response_is_not_replayed(true);
}

fn ambiguous_sftp_write_response_is_not_replayed(wrong_body: bool) {
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    let Some(mut rig) = Rig::new("sftp-lost-response") else {
        return;
    };
    let remote = format!("/tmp/a2s-lost-write-{}", uuid::Uuid::new_v4());
    let connected = rig.call(1, "ssh_connect", json!({"host":"fixture"}));
    assert_eq!(
        connected["result"]["structuredContent"]["backend"],
        "daemon"
    );
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let proxy_addr = listener.local_addr().unwrap().to_string();
    let url = rig.daemon.url("/sftp/write");
    let token = rig.daemon.token.clone();
    let fake = std::thread::spawn(move || {
        for _ in 0..2 {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(10)))
                .unwrap();
            let mut reader = BufReader::new(&mut stream);
            let mut request = String::new();
            reader.read_line(&mut request).unwrap();
            let mut len = 0;
            loop {
                let mut header = String::new();
                reader.read_line(&mut header).unwrap();
                if header == "\r\n" || header.is_empty() {
                    break;
                }
                if let Some(value) = header.to_ascii_lowercase().strip_prefix("content-length:") {
                    len = value.trim().parse().unwrap();
                }
            }
            if request.starts_with("GET /health ") {
                let body = r#"{"capabilities":["sftp.retained","sftp.content"]}"#;
                write!(stream,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).unwrap();
            } else {
                assert!(request.starts_with("POST /sftp/write "), "{request}");
                let mut body = vec![0; len];
                reader.read_exact(&mut body).unwrap();
                let response = reqwest::blocking::Client::new()
                    .post(&url)
                    .bearer_auth(&token)
                    .header("Content-Type", "application/json")
                    .body(body)
                    .send()
                    .unwrap();
                assert!(
                    response.status().is_success(),
                    "{}",
                    common::daemon::body_text(response)
                );
                // Read the daemon response to prove the write completed, then
                // deliberately close the client HTTP connection without reply.
                let result: Value = response.json().unwrap();
                assert_eq!(result["size"], 1);
                if wrong_body {
                    // Valid JSON, but no usable write outcome. An HTTP status
                    // alone must not become a successful file result.
                    write!(stream,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}").unwrap();
                }
            }
        }
    });
    let mut client = McpSession::start_in(&rig.daemon.dir, &proxy_addr);
    client.call(
        3,
        "ssh_sftp_write",
        json!({"host":"fixture","path":remote,"content_base64":"eA=="}),
    );
    let failure = client.next_response();
    fake.join().unwrap();
    assert_eq!(failure["result"]["isError"], true);
    assert_eq!(error_code(&failure), "daemon_error");
    assert_eq!(
        rig.proxy.accepted(),
        1,
        "no process-local retry after lost write response"
    );
    let read = rig.call(4, "ssh_sftp_read", json!({"host":"fixture","path":remote}));
    assert_eq!(
        read["result"]["structuredContent"]["content_base64"],
        "eA=="
    );
    let audit = std::fs::read_to_string(rig.daemon.dir.join("audit.jsonl")).unwrap();
    let writes = audit
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .filter(|entry| {
            entry["command"]
                .as_str()
                .is_some_and(|command| command.starts_with("sftp write "))
        })
        .collect::<Vec<_>>();
    assert_eq!(writes.len(), 1, "audit: {audit}");
    assert_eq!(writes[0]["source"], common::daemon::MCP_SOURCE);
    assert_eq!(writes[0]["exit_code"], 0);
    let removed = rig.call(5, "ssh_sftp_rm", json!({"host":"fixture","path":remote}));
    assert_ne!(removed["result"]["isError"], true);
}

#[test]
fn sftp_write_approval_rejection_leaves_no_file() {
    let Some(mut rig) = Rig::new("sftp-approval") else {
        return;
    };
    let dir = format!("/tmp/a2s-approval-{}", uuid::Uuid::new_v4());
    let path = format!("{dir}/needs-approval-marker");
    let mkdir = rig.call(1, "ssh_sftp_mkdir", json!({"host":"fixture","path":dir}));
    assert_ne!(mkdir["result"]["isError"], true);
    rig.mcp.call(
        2,
        "ssh_sftp_write",
        json!({"host":"fixture","path":path,"content_base64":"eA=="}),
    );
    let approval = rig.pending_approval();
    assert_eq!(approval["command"], format!("sftp write {path}"));
    assert!(rig
        .api(
            reqwest::Method::POST,
            &format!("/approvals/{}/reject", approval["id"].as_str().unwrap())
        )
        .status()
        .is_success());
    let rejected = rig.mcp.next_response();
    assert_eq!(rejected["result"]["isError"], true);
    let listing = rig.call(3, "ssh_sftp_ls", json!({"host":"fixture","path":dir}));
    assert_eq!(listing["result"]["structuredContent"]["stdout"], "");
    let removed = rig.call(4, "ssh_sftp_rmdir", json!({"host":"fixture","path":dir}));
    assert_ne!(removed["result"]["isError"], true);
}

#[test]
fn large_loopback_listing_preserves_sorted_names_and_timestamps() {
    if std::env::var("AGENT2SSH_TEST_FORWARD_LOOPBACK").as_deref() != Ok("1") {
        eprintln!("skipping: needs sshd in the same loopback namespace");
        return;
    }
    let Some(mut rig) = Rig::new("large-listing") else {
        return;
    };
    let dir = rig.daemon.dir.join("large-listing");
    std::fs::create_dir(&dir).unwrap();
    for i in (0..2000).rev() {
        let file = std::fs::File::create(dir.join(format!("文件 {i:04}"))).unwrap();
        if i == 0 || i == 1999 {
            let timestamp = if i == 0 { 1704067199 } else { 1704067200 };
            file.set_modified(std::time::UNIX_EPOCH + Duration::from_secs(timestamp))
                .unwrap();
        }
    }
    let listing = rig.call(
        1,
        "ssh_sftp_ls",
        json!({"host":"fixture","path":dir,"max_output_bytes":512}),
    );
    let structured = &listing["result"]["structuredContent"];
    assert!(structured["stdout"]
        .as_str()
        .unwrap()
        .contains("bytes omitted"));
    let full = std::fs::read_to_string(structured["stdout_file"].as_str().unwrap()).unwrap();
    let rows = full.lines().collect::<Vec<_>>();
    assert_eq!(rows.len(), 2000);
    for (i, row) in rows.iter().enumerate() {
        assert!(row.ends_with(&format!("文件 {i:04}")));
    }
    assert!(rows[0].contains("2023-12-31T23:59:59Z"));
    assert!(rows[1999].contains("2024-01-01T00:00:00Z"));
    for (i, timestamp) in [(0, "2023-12-31T23:59:59Z"), (1999, "2024-01-01T00:00:00Z")] {
        let stat = rig.call(
            i + 2,
            "ssh_sftp_stat",
            json!({"host":"fixture","path":dir.join(format!("文件 {i:04}"))}),
        );
        assert!(stat["result"]["structuredContent"]["stdout"]
            .as_str()
            .unwrap()
            .contains(timestamp));
    }
}

#[test]
fn equivalent_remote_paths_have_one_conditional_publish_and_one_execution_audit() {
    let Some(mut rig) = Rig::new("sftp-conflict-canonical") else {
        return;
    };
    let dir = format!("/tmp/a2s-review-{}", uuid::Uuid::new_v4());
    let path = format!("{dir}/中文 file");
    let alias = format!("{dir}/./中文 file");
    let created = rig.call(1, "ssh_sftp_mkdir", json!({"host":"fixture","path":dir}));
    assert_ne!(created["result"]["isError"], true);
    let created = rig.call(
        2,
        "ssh_sftp_write",
        json!({"host":"fixture","path":path,"content_base64":"eA=="}),
    );
    let digest = created["result"]["structuredContent"]["sha256"]
        .as_str()
        .unwrap()
        .to_owned();
    // A valid but wrong precondition differs from an invalid digest syntax.
    let conflict = rig.call(3, "ssh_sftp_write", json!({"host":"fixture","path":path,"content_base64":"eg==","expected_sha256":"0".repeat(64)}));
    assert_eq!(conflict["result"]["isError"], true);
    assert!(result_text(&conflict).contains("content conflict"));
    rig.mcp.call(
        4,
        "ssh_sftp_write",
        json!({"host":"fixture","path":path,"content_base64":"YQ==","expected_sha256":digest}),
    );
    rig.mcp.call(5,"ssh_sftp_write",json!({"host":"fixture","path":alias,"content_base64":"Yg==","expected_sha256":digest.to_ascii_uppercase()}));
    let replies = [rig.mcp.next_response(), rig.mcp.next_response()];
    assert_eq!(
        replies
            .iter()
            .filter(|r| r["result"]["isError"] == true)
            .count(),
        1,
        "{replies:?}"
    );
    let read = rig.call(6, "ssh_sftp_read", json!({"host":"fixture","path":path}));
    assert!(matches!(
        read["result"]["structuredContent"]["content_base64"].as_str(),
        Some("YQ==" | "Yg==")
    ));
    let audit = std::fs::read_to_string(rig.daemon.dir.join("audit.jsonl")).unwrap();
    let rows = audit
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .collect::<Vec<_>>();
    for action in ["sftp_mkdir", "sftp_read"] {
        let matching = rows
            .iter()
            .filter(|entry| entry["action"] == action)
            .collect::<Vec<_>>();
        assert_eq!(matching.len(), 1, "one execution audit per {action}");
        assert_eq!(matching[0]["source"], common::daemon::MCP_SOURCE);
    }
    assert_eq!(
        rows.iter()
            .filter(|entry| entry["action"] == "sftp_write" && entry["exit_code"] == 0)
            .count(),
        2
    );
    let removed = rig.call(7, "ssh_sftp_rm", json!({"host":"fixture","path":path}));
    assert_ne!(removed["result"]["isError"], true);
    let removed = rig.call(8, "ssh_sftp_rmdir", json!({"host":"fixture","path":dir}));
    assert_ne!(removed["result"]["isError"], true);
}
