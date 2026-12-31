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
        Self::with_reuse(label, true)
    }

    fn with_reuse(label: &str, reuse: bool) -> Option<Self> {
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
        let daemon = TestDaemon::start_with_reuse(label, None, reuse);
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
    assert_eq!(
        rig.proxy.accepted(),
        2,
        "disconnect requires a fresh connection"
    );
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
    assert_eq!(
        rig.proxy.accepted() - begin,
        32,
        "one handshake per rule, including concurrent clients"
    );
    rig.proxy.sever_all();
    std::thread::sleep(Duration::from_millis(150));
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
    assert_eq!(
        rig.proxy.accepted() - begin,
        33,
        "a severed rule must replace its connection once"
    );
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

fn wait_task(rig: &mut Rig, id: &str, deadline: Duration) -> Value {
    let start = Instant::now();
    loop {
        let result = rig.call(700, "ssh_task_status", json!({"task_id":id}));
        let status = result["result"]["structuredContent"].clone();
        assert_ne!(result["result"]["isError"], true, "{result}");
        if status["finished"] == true {
            return status;
        }
        assert!(start.elapsed() < deadline, "task did not finish: {status}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn batch_lookup_is_read_only_and_duplicate_never_reexecutes() {
    let Some(mut rig) = Rig::new("batch-read-only") else {
        return;
    };
    let before = rig.proxy.accepted();
    let args = json!({"hosts":["fixture"],"command":"printf wa03-batch-once","request_id":"wa03 batch + recovery"});
    let started = rig.call(1, "ssh_task_start_multi", args.clone());
    assert_ne!(started["result"]["isError"], true, "{started}");
    let task_id = started["result"]["structuredContent"]["results"][0]["task"]["task_id"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(
        wait_task(&mut rig, &task_id, Duration::from_secs(15))["status"],
        "succeeded"
    );
    assert_eq!(rig.proxy.accepted(), before + 1);
    for id in 2..=3 {
        let lookup_args = if id == 2 {
            json!({"batch_request_id":"wa03 batch + recovery"})
        } else {
            json!({"batch_request_id":"wa03 batch + recovery","batch_source":"e2e_harness"})
        };
        let lookup = rig.call(id, "ssh_task_list", lookup_args);
        assert_ne!(lookup["result"]["isError"], true, "{lookup}");
        let report = &lookup["result"]["structuredContent"];
        assert_eq!(report["request_id"], "wa03 batch + recovery");
        assert_eq!(report["results"][0]["task"]["task_id"], task_id);
        assert_eq!(report["results"][0]["task"]["status"], "succeeded");
    }
    let duplicate = rig.call(4, "ssh_task_start_multi", args);
    assert_eq!(
        error_code(&duplicate),
        "work_result_unavailable",
        "{duplicate}"
    );
    let text = result_text(&duplicate);
    assert!(
        text.contains("Do not replay") && text.contains("batch_request_id"),
        "{text}"
    );
    assert_eq!(
        rig.proxy.accepted(),
        before + 1,
        "lookup or retry opened a new SSH connection"
    );
    let absent = rig.call(
        5,
        "ssh_task_list",
        json!({"batch_request_id":"not-created"}),
    );
    assert_eq!(error_code(&absent), "batch_result_unavailable", "{absent}");
    assert!(
        result_text(&absent)
            .to_ascii_lowercase()
            .contains("do not replay"),
        "{absent}"
    );
    assert_eq!(rig.proxy.accepted(), before + 1);
}

#[test]
fn batch_lookup_on_older_daemon_stops_at_capability_check() {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("daemon.token"), "synthetic-token").unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let fake = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut data = [0u8; 8192];
        let count = stream.read(&mut data).unwrap();
        let request = String::from_utf8_lossy(&data[..count]);
        assert!(request.starts_with("GET /health "), "{request}");
        let body = r#"{"ok":true,"capabilities":["exec.tasks"]}"#;
        write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
        listener.set_nonblocking(true).unwrap();
        std::thread::sleep(Duration::from_millis(300));
        assert!(
            listener.accept().is_err(),
            "old daemon received a batch lookup or replay"
        );
    });
    let mut mcp = McpSession::start_in(dir.path(), &addr);
    mcp.call(1, "ssh_task_list", json!({"batch_request_id":"old-batch"}));
    let response = mcp.next_response();
    assert_eq!(response["result"]["isError"], true, "{response}");
    assert!(
        result_text(&response)
            .to_ascii_lowercase()
            .contains("do not replay"),
        "{response}"
    );
    fake.join().unwrap();
}

#[test]
fn missing_batch_lookup_reports_unknown_without_replay() {
    let daemon = TestDaemon::start("batch-not-found");
    let mut mcp = McpSession::start(&daemon);
    mcp.call(
        1,
        "ssh_task_list",
        json!({"batch_request_id":"never-created"}),
    );
    let response = mcp.next_response();
    assert_eq!(
        error_code(&response),
        "batch_result_unavailable",
        "{response}"
    );
    assert!(
        result_text(&response)
            .to_ascii_lowercase()
            .contains("do not replay"),
        "{response}"
    );
    let list: Value = daemon
        .client()
        .get(daemon.url("/tasks"))
        .bearer_auth(&daemon.token)
        .send()
        .unwrap()
        .json()
        .unwrap();
    assert_eq!(list["tasks"].as_array().unwrap().len(), 0);
}

#[test]
fn daemon_task_streams_across_mcp_reconnect_and_cancels_confirmed_remote_exit() {
    let Some(mut rig) = Rig::new("task-reconnect") else {
        return;
    };
    let args = json!({"host":"fixture","command":"printf first; sleep 2; printf second","timeout_secs":15,"request_id":"stream-task"});
    let started = Instant::now();
    let start = rig.call(1, "ssh_task_start", args.clone());
    let task = start["result"]["structuredContent"].clone();
    assert!(started.elapsed() < Duration::from_secs(2), "{task}");
    let id = task["task_id"].as_str().unwrap().to_owned();
    let duplicate = rig.call(2, "ssh_task_start", args);
    assert_eq!(duplicate["result"]["structuredContent"]["task_id"], id);
    assert_eq!(duplicate["result"]["structuredContent"]["created"], false);
    let mut first = Value::Null;
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        let page = rig.call(3, "ssh_task_poll", json!({"task_id":id,"max_bytes":5}));
        first = page["result"]["structuredContent"]["stdout"].clone();
        if first["text"] == "first" {
            break;
        }
        std::thread::sleep(Duration::from_millis(30));
    }
    assert_eq!(first["text"], "first");
    assert_eq!(first["next_offset"], 5);
    let short = rig.call(
        4,
        "ssh_exec",
        json!({"host":"fixture","command":"echo concurrent","timeout_secs":5}),
    );
    assert_eq!(
        short["result"]["structuredContent"]["stdout"],
        "concurrent\n"
    );
    rig.mcp = McpSession::start(&rig.daemon);
    let terminal = wait_task(&mut rig, &id, Duration::from_secs(10));
    assert_eq!(terminal["status"], "succeeded");
    let page = rig.call(5, "ssh_task_poll", json!({"task_id":id,"stdout_offset":5}));
    assert_eq!(
        page["result"]["structuredContent"]["stdout"]["text"],
        "second"
    );
    let result = rig.call(6, "ssh_task_result", json!({"task_id":id}));
    let audit = std::fs::read_to_string(rig.daemon.dir.join("audit.jsonl")).unwrap();
    assert!(
        audit.contains(&format!("task_id={id}")),
        "task result must correlate to execution audit"
    );
    assert_eq!(
        result["result"]["structuredContent"]["result"]["stdout"],
        "firstsecond"
    );
    let started = rig.call(
        7,
        "ssh_task_start",
        json!({"host":"fixture","command":"printf '%s\\n' $$; sleep 30","timeout_secs":40}),
    );
    let id = started["result"]["structuredContent"]["task_id"]
        .as_str()
        .unwrap()
        .to_string();
    let deadline = Instant::now() + Duration::from_secs(5);
    let pid = loop {
        let page = rig.call(8, "ssh_task_poll", json!({"task_id":id}));
        let page = &page["result"]["structuredContent"]["stdout"];
        if let Some(pid) = page["text"]
            .as_str()
            .and_then(|p| p.trim().parse::<u32>().ok())
        {
            break pid;
        }
        assert!(Instant::now() < deadline, "{page}");
        std::thread::sleep(Duration::from_millis(30));
    };
    rig.call(9, "ssh_task_stop", json!({"task_id":id}));
    rig.call(10, "ssh_task_stop", json!({"task_id":id}));
    let terminal = wait_task(&mut rig, &id, Duration::from_secs(12));
    let result = rig.call(11, "ssh_task_result", json!({"task_id":id}));
    assert_eq!(terminal["status"], "cancelled", "{result}");
    assert_eq!(
        result["result"]["structuredContent"]["error"]["details"]["process_stopped"],
        true
    );
    let check = rig.call(
        12,
        "ssh_exec",
        json!({"host":"fixture","command":format!("ps -p {pid} -o pid="),"timeout_secs":5}),
    );
    assert!(
        check["result"]["structuredContent"]["stdout"]
            .as_str()
            .unwrap()
            .trim()
            .is_empty(),
        "{check}"
    );
    let listed = rig.call(13, "ssh_task_list", json!({}));
    assert!(listed["result"]["structuredContent"]["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .any(|task| task["task_id"] == id));
}

#[test]
fn task_approval_rejection_and_cancel_before_approval_dispatch_nothing() {
    let Some(mut rig) = Rig::new("task-approval") else {
        return;
    };
    for cancel in [false, true] {
        let started = rig.call(
            1,
            "ssh_task_start",
            json!({"host":"fixture","command":NEEDS_APPROVAL,"timeout_secs":5}),
        );
        let id = started["result"]["structuredContent"]["task_id"]
            .as_str()
            .unwrap()
            .to_string();
        let card = rig.pending_approval();
        if cancel {
            rig.call(2, "ssh_task_stop", json!({"task_id":id}));
        } else {
            assert!(rig
                .api(
                    reqwest::Method::POST,
                    &format!("/approvals/{}/reject", card["id"].as_str().unwrap())
                )
                .status()
                .is_success());
        }
        let status = wait_task(&mut rig, &id, Duration::from_secs(5));
        assert_eq!(
            status["status"],
            if cancel { "cancelled" } else { "rejected" },
            "{status}"
        );
        assert_eq!(rig.proxy.accepted(), 0);
    }
}

#[test]
fn task_ring_reports_evicted_bytes_and_expired_instance() {
    let Some(mut rig) = Rig::new("task-large-output") else {
        return;
    };
    let started = rig.call(
        1,
        "ssh_task_start",
        json!({"host":"fixture","command":"head -c 1200000 /dev/zero","timeout_secs":10}),
    );
    let id = started["result"]["structuredContent"]["task_id"]
        .as_str()
        .unwrap()
        .to_string();
    let terminal = wait_task(&mut rig, &id, Duration::from_secs(15));
    assert_eq!(terminal["status"], "succeeded");
    let page = rig.call(2, "ssh_task_poll", json!({"task_id":id,"max_bytes":8}));
    let page = &page["result"]["structuredContent"]["stdout"];
    assert_eq!(page["total_bytes"], 1200000);
    assert_eq!(page["gap"], true);
    assert_eq!(page["retained_from"], 1200000 - 1024 * 1024);
    let old_id = format!("{}.{}", uuid::Uuid::new_v4(), uuid::Uuid::new_v4());
    let unknown = rig.call(3, "ssh_task_status", json!({"task_id":old_id}));
    assert_eq!(error_code(&unknown), "task_daemon_restarted");
}

#[test]
fn exec_disconnect_preserves_partial_output_and_reports_outcome_unknown() {
    let Some(mut rig) = Rig::new("exec-outcome-unknown") else {
        return;
    };
    let marker = format!("/tmp/a2s-task-marker-{}", uuid::Uuid::new_v4());
    rig.mcp.call(1,"ssh_exec",json!({"host":"fixture","command":format!("echo once >> {marker}; echo output-ready; sleep 10"),"timeout_secs":15}));
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let check = rig.api_with(
            reqwest::Method::POST,
            "/exec",
            Some(json!({"host":"fixture","command":format!("test -f {marker}"),"timeout_secs":3})),
        );
        assert!(check.status().is_success());
        let value: Value = check.json().unwrap();
        if value["exit_code"] == 0 {
            break;
        }
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(60));
    }
    std::thread::sleep(Duration::from_millis(120));
    rig.proxy.sever_all();
    let result = rig.mcp.next_response();
    assert_eq!(error_code(&result), "remote_outcome_unknown", "{result}");
    let details = &result["result"]["structuredContent"];
    assert!(details.to_string().contains("output-ready"), "{details}");
    let audit = std::fs::read_to_string(rig.daemon.dir.join("audit.jsonl")).unwrap();
    assert!(audit
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .any(|entry| entry["reason"]
            .as_str()
            .is_some_and(|reason| reason.contains("outcome unknown"))
            && entry["source"] == common::daemon::MCP_SOURCE));
    let count = rig.call(
        2,
        "ssh_exec",
        json!({"host":"fixture","command":format!("wc -l < {marker}"),"timeout_secs":5}),
    );
    assert_eq!(
        count["result"]["structuredContent"]["stdout"]
            .as_str()
            .unwrap()
            .trim(),
        "1"
    );
    rig.call(3, "ssh_sftp_rm", json!({"host":"fixture","path":marker}));
    let exited = rig.call(
        4,
        "ssh_exec",
        json!({"host":"fixture","command":"exit 7","timeout_secs":3}),
    );
    assert_eq!(exited["result"]["structuredContent"]["exit_code"], 7);
    let offline = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let offline_port = offline.local_addr().unwrap().port();
    drop(offline);
    let hosts_path = rig.daemon.dir.join("hosts.json");
    let mut config: Value = serde_json::from_slice(&std::fs::read(&hosts_path).unwrap()).unwrap();
    config["hosts"][0]["port"] = json!(offline_port);
    std::fs::write(&hosts_path, serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    let failure = rig.call(
        5,
        "ssh_exec",
        json!({"host":"fixture","command":"echo must-not-run","timeout_secs":1}),
    );
    let details = &failure["result"]["structuredContent"];
    assert_eq!(details["dispatched"], false, "{details}");
    assert_eq!(details["outcome_unknown"], false, "{details}");
}

#[test]
fn sftp_metadata_pages_symlinks_and_status_errors() {
    if std::env::var("AGENT2SSH_TEST_FORWARD_LOOPBACK").as_deref() != Ok("1") {
        eprintln!("requires same-namespace SSH fixture");
        return;
    }
    let Some(mut rig) = Rig::new("sftp-metadata") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let dir = rig.daemon.dir.join("metadata");
    std::fs::create_dir(&dir).unwrap();
    for i in 0..2000 {
        std::fs::write(dir.join(format!("文件 {i:04}")), b"").unwrap();
    }
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink("文件 0000", dir.join("link")).unwrap();
        std::os::unix::fs::symlink("missing", dir.join("broken")).unwrap();
    }
    let mut names = Vec::new();
    let mut offset = 0;
    loop {
        let result = rig.call(
            1,
            "ssh_sftp_ls",
            json!({"host":"fixture","path":dir,"output_format":"json","offset":offset,"limit":600}),
        );
        let page = &result["result"]["structuredContent"];
        assert_ne!(result["result"]["isError"], true, "{result}");
        let text: Value = serde_json::from_str(result_text(&result)).unwrap();
        assert_eq!(text, page.clone());
        for entry in page["entries"].as_array().unwrap() {
            names.push(entry["name"].as_str().unwrap().to_owned());
        }
        offset = page["next_offset"].as_u64().unwrap();
        if page["truncated"] != true {
            break;
        }
    }
    assert_eq!(
        names
            .iter()
            .filter(|name| name.starts_with("文件 "))
            .count(),
        2000
    );
    let mut sorted = names.clone();
    sorted.sort();
    assert_eq!(names, sorted);
    #[cfg(unix)]
    {
        let link = rig.call(
            2,
            "ssh_sftp_stat",
            json!({"host":"fixture","path":dir.join("link"),"output_format":"compact"}),
        );
        let metadata = &link["result"]["structuredContent"];
        assert_eq!(metadata["file_type"], "symlink");
        assert_eq!(metadata["link_target"], "文件 0000");
        assert_eq!(metadata["link_target_type"], "file");
        assert_eq!(metadata["link_dangling"], false);
        let broken = rig.call(
            3,
            "ssh_sftp_stat",
            json!({"host":"fixture","path":dir.join("broken"),"output_format":"json"}),
        );
        assert_eq!(broken["result"]["structuredContent"]["link_dangling"], true);
    }
    let missing = rig.call(
        4,
        "ssh_sftp_stat",
        json!({"host":"fixture","path":dir.join("不存在")}),
    );
    assert_eq!(error_code(&missing), "sftp_not_found");
    assert!(result_text(&missing).contains("不存在"));
    let nonempty = rig.call(5, "ssh_sftp_rmdir", json!({"host":"fixture","path":dir}));
    assert_eq!(error_code(&nonempty), "sftp_failure");
    assert!(result_text(&nonempty).contains("metadata"));
    let as_dir = rig.call(
        6,
        "ssh_sftp_mkdir",
        json!({"host":"fixture","path":dir.join("文件 0000")}),
    );
    assert_eq!(error_code(&as_dir), "sftp_not_directory");
    let collide = rig.call(
        7,
        "ssh_sftp_rename",
        json!({"host":"fixture","old_path":dir.join("文件 0000"),"new_path":dir.join("文件 0001")}),
    );
    assert_eq!(error_code(&collide), "sftp_failure");
    let failure = &collide["result"]["structuredContent"]["error"];
    assert!(failure.to_string().contains("文件 0000") && failure.to_string().contains("文件 0001"));
    let file = dir.join("repeated-delete");
    std::fs::write(&file, b"fixture").unwrap();
    let first = rig.call(8, "ssh_sftp_rm", json!({"host":"fixture","path":file}));
    assert_ne!(first["result"]["isError"], true);
    let second = rig.call(9, "ssh_sftp_rm", json!({"host":"fixture","path":file}));
    assert_eq!(error_code(&second), "sftp_not_found");
    let existing_dir = rig.call(10, "ssh_sftp_mkdir", json!({"host":"fixture","path":dir}));
    assert_ne!(existing_dir["result"]["isError"], true);
    #[cfg(unix)]
    if std::env::var("AGENT2SSH_TEST_SSH_USER").as_deref() != Ok("root") {
        use std::os::unix::fs::PermissionsExt;
        let file = dir.join("permission denied");
        std::fs::write(&file, b"fixture").unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o000)).unwrap();
        let denied = rig.call(11, "ssh_sftp_read", json!({"host":"fixture","path":file}));
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(error_code(&denied), "sftp_permission_denied");
    }
}

#[test]
#[cfg(unix)]
fn task_daemon_restart_cannot_replay_a_previous_job() {
    let Some(mut rig) = Rig::new("task-restart") else {
        return;
    };
    let response=rig.call(1,"ssh_task_start",json!({"host":"fixture","command":"echo restart-marker; sleep 7","timeout_secs":12,"request_id":"before-restart"}));
    let id = response["result"]["structuredContent"]["task_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let start = Instant::now();
    loop {
        let status = rig.call(2, "ssh_task_status", json!({"task_id":id}));
        if status["result"]["structuredContent"]["status"] == "running" {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(30));
    }
    // A normal restart removes the daemon's own identity and socket. A hard
    // kill intentionally leaves stale identity records requiring recovery.
    let pid = rig.daemon.child.id() as i32;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGTERM) }, 0);
    assert!(rig.daemon.child.wait().unwrap().success());
    rig.daemon.child = TestDaemon::spawn(&rig.daemon.dir, &rig.daemon.addr);
    rig.daemon.wait_until_serving().unwrap();
    let missing = rig.call(3, "ssh_task_result", json!({"task_id":id}));
    assert_eq!(error_code(&missing), "task_daemon_restarted");
    let retry = rig.call(31, "ssh_task_start", json!({"host":"fixture","command":"echo restart-marker; sleep 7","timeout_secs":12,"request_id":"before-restart"}));
    assert_eq!(error_code(&retry), "task_daemon_restarted");
    let new_task = rig.call(
        4,
        "ssh_task_start",
        json!({"host":"fixture","command":"echo after-restart","timeout_secs":5}),
    );
    let new_id = new_task["result"]["structuredContent"]["task_id"]
        .as_str()
        .unwrap();
    assert_ne!(id, new_id);
    assert_eq!(
        wait_task(&mut rig, new_id, Duration::from_secs(8))["status"],
        "succeeded"
    );
}

#[test]
fn output_modes_preserve_structured_exec_fields_and_never_claim_lost_capture_is_complete() {
    let Some(mut rig) = Rig::new("output-formats") else {
        return;
    };
    for mode in ["text", "json", "compact", "summary"] {
        let result=rig.call(1,"ssh_exec",json!({"host":"fixture","command":"echo stdout; echo stderr >&2; exit 7","output_format":mode,"timeout_secs":5}));
        let value = &result["result"]["structuredContent"];
        assert_eq!(value["exit_code"], 7, "{result}");
        assert_eq!(value["stdout"], "stdout\n");
        assert_eq!(value["stderr"], "stderr\n");
        match mode {
            "json" | "compact" => assert_eq!(
                serde_json::from_str::<Value>(result_text(&result)).unwrap(),
                value.clone()
            ),
            "summary" => {
                let summary: Value = serde_json::from_str(result_text(&result)).unwrap();
                assert_eq!(summary["exit_code"], 7);
                assert_eq!(summary["stdout_total_bytes"], 7);
                assert_eq!(summary["duration_ms"], value["duration_ms"]);
            }
            _ => assert!(result_text(&result).contains("stdout")),
        }
    }
    let large=rig.call(2,"ssh_exec",json!({"host":"fixture","command":"yes x | head -c 5000000","max_output_bytes":512,"timeout_secs":10,"output_format":"json"}));
    let value = &large["result"]["structuredContent"];
    assert_eq!(value["truncated"], true);
    assert!(value["dropped_bytes"].as_u64().unwrap() > 0);
    assert_eq!(value["stdout_file_complete"], false);
    assert!(value["stdout"]
        .as_str()
        .unwrap()
        .contains("partial captured stdout"));
    assert!(
        std::fs::metadata(value["stdout_file"].as_str().unwrap())
            .unwrap()
            .len()
            <= 4 * 1024 * 1024
    );
}

#[test]
fn task_stop_without_remote_exit_is_unknown_and_timeout_is_distinct() {
    let Some(mut rig) = Rig::new("task-stop-unconfirmed") else {
        return;
    };
    let started=rig.call(1,"ssh_task_start",json!({"host":"fixture","command":"trap '' TERM; printf ready; sleep 8","timeout_secs":15,"force":true}));
    let id = started["result"]["structuredContent"]["task_id"]
        .as_str()
        .unwrap()
        .to_string();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let page = rig.call(2, "ssh_task_poll", json!({"task_id":id}));
        if page["result"]["structuredContent"]["stdout"]["text"] == "ready" {
            break;
        }
        assert!(Instant::now() < deadline, "{page}");
        std::thread::sleep(Duration::from_millis(30));
    }
    rig.call(3, "ssh_task_stop", json!({"task_id":id}));
    let result = wait_task(&mut rig, &id, Duration::from_secs(10));
    assert_eq!(result["status"], "unknown");
    assert_eq!(result["outcome_unknown"], true);
    let failure = rig.call(4, "ssh_task_result", json!({"task_id":id}));
    assert_eq!(
        failure["result"]["structuredContent"]["error"]["details"]["process_stopped"],
        false
    );
    let started = rig.call(
        5,
        "ssh_task_start",
        json!({"host":"fixture","command":"echo before-timeout; sleep 3","timeout_secs":1}),
    );
    let id = started["result"]["structuredContent"]["task_id"]
        .as_str()
        .unwrap()
        .to_string();
    let terminal = wait_task(&mut rig, &id, Duration::from_secs(8));
    assert_eq!(terminal["status"], "timed_out");
    let result = rig.call(6, "ssh_task_result", json!({"task_id":id}));
    assert_eq!(
        result["result"]["structuredContent"]["error"]["timed_out"],
        true
    );
}

#[test]
fn task_stop_after_one_way_eof_does_not_wait_for_the_command_deadline() {
    let Some(mut rig) = Rig::new("task-eof-stop") else {
        return;
    };
    let start = rig.call(1, "ssh_task_start", json!({"host":"fixture","command":"printf ready; exec 1>&- 2>&-; sleep 30","timeout_secs":40,"force":true}));
    let id = start["result"]["structuredContent"]["task_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let page = rig.call(2, "ssh_task_poll", json!({"task_id":id}));
        if page["result"]["structuredContent"]["stdout"]["text"] == "ready" {
            break;
        }
        assert!(Instant::now() < deadline, "{page}");
        std::thread::sleep(Duration::from_millis(30));
    }
    // Give the server time to deliver the EOF before requesting stop.
    std::thread::sleep(Duration::from_millis(250));
    let started = Instant::now();
    rig.call(3, "ssh_task_stop", json!({"task_id":id}));
    let task = wait_task(&mut rig, &id, Duration::from_secs(10));
    assert_eq!(task["status"], "cancelled", "{task}");
    assert!(started.elapsed() < Duration::from_secs(7));
    let result = rig.call(4, "ssh_task_result", json!({"task_id":id}));
    assert_eq!(
        result["result"]["structuredContent"]["error"]["details"]["stdout"],
        "ready"
    );
}

#[test]
fn multi_exec_summary_preserves_per_host_timeout_evidence() {
    let Some(mut rig) = Rig::new("multi-timeout") else {
        return;
    };
    let response = rig.call(1, "ssh_exec_multi", json!({"hosts":["fixture"],"command":"printf ready; sleep 10","timeout_secs":1,"output_format":"summary"}));
    let payload = &response["result"]["structuredContent"];
    let host = &payload["results"][0];
    assert_eq!(host["host"], "fixture", "{response}");
    assert_eq!(host["error_details"]["code"], "exec_timeout");
    assert_eq!(host["error_details"]["outcome_unknown"], true);
    assert_eq!(host["error_details"]["stdout"], "ready");
    let summary: Value = serde_json::from_str(result_text(&response)).unwrap();
    assert_eq!(
        summary["results"][0]["error_details"]["stdout_total_bytes"],
        5
    );
    assert!(summary["results"][0]["error_details"]
        .get("stdout")
        .is_none());
}

fn batch3_value(response: Value) -> Value {
    assert_ne!(response["result"]["isError"], true, "{response}");
    response["result"]["structuredContent"].clone()
}

#[test]
fn list_tools_filter_before_formatting_with_and_without_daemon() {
    let mut daemon = TestDaemon::start("list-aliased");
    let hosts = (0..65)
        .map(|i| {
            json!({
                "name":if i==64 {"fenxiao".to_string()} else {format!("fenxiao-{i}")},
                "host":format!("192.0.2.{}", i+1), "user":"alice", "port":22,
                "group":if i >= 63 {"east"} else {"east-backup"},
                "tags":if i == 64 {vec!["BlueDB"]} else {vec![]},
                "init_command":"private-marker"
            })
        })
        .collect::<Vec<_>>();
    std::fs::write(
        daemon.dir.join("hosts.json"),
        serde_json::to_vec(&json!({"schema_version":1,"hosts":hosts,"groups":[{"id":"east","name":"华东"},{"id":"east-backup","name":"华东备份"}]})).unwrap(),
    )
    .unwrap();
    for online in [true, false] {
        if !online {
            daemon.child.kill().unwrap();
            daemon.child.wait().unwrap();
        }
        let mut mcp = McpSession::start(&daemon);
        for (tool, field) in [
            ("ssh_list_hosts", "name"),
            ("ssh_connection_status", "host"),
        ] {
            mcp.call(1, tool, json!({"host":"fenxiao"}));
            let response = mcp.next_response();
            assert!(!result_text(&response).contains("fenxiao-"));
            let selected = batch3_value(response);
            let rows = selected["result"].as_array().unwrap();
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0][field], "fenxiao");
            mcp.call(2, tool, json!({"host":"Fenxiao"}));
            assert_eq!(batch3_value(mcp.next_response())["result"], json!([]));
            for (args, expected) in [
                (json!({"group":"华东"}), vec!["fenxiao-63", "fenxiao"]),
                (json!({"group":"east"}), vec!["fenxiao-63", "fenxiao"]),
                (json!({"group":"EAST"}), vec![]),
                (json!({"keyword":"  bLuEdB "}), vec!["fenxiao"]),
                (json!({"keyword":"192.0.2.65"}), vec!["fenxiao"]),
                (
                    json!({"keyword":"XIAO-","group":"华东"}),
                    vec!["fenxiao-63"],
                ),
                (
                    json!({"host":"fenxiao","group":"华东","keyword":"db"}),
                    vec!["fenxiao"],
                ),
                (json!({"host":"fenxiao","group":"华东备份"}), vec![]),
                (json!({"keyword":"private-marker"}), vec![]),
            ] {
                mcp.call(5, tool, args.clone());
                let response = mcp.next_response();
                let text: Value = serde_json::from_str(result_text(&response)).unwrap();
                assert_eq!(response["result"]["structuredContent"]["result"], text);
                let aliases: Vec<_> = text
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|row| row[field].as_str().unwrap())
                    .collect();
                assert_eq!(aliases, expected, "{tool} {args} online={online}");
            }
            mcp.call(3, tool, json!({}));
            assert_eq!(
                batch3_value(mcp.next_response())["result"]
                    .as_array()
                    .unwrap()
                    .len(),
                65
            );
            for filter in ["host", "ip", "group", "keyword"] {
                for invalid in [json!(" "), json!(false), json!(null)] {
                    mcp.call(4, tool, json!({(filter):invalid}));
                    assert_eq!(error_code(&mcp.next_response()), "invalid_arguments");
                }
            }
            mcp.call(6, tool, json!(r#"{"host":"fenxiao"}"#));
            let rejected = mcp.next_response();
            assert_eq!(error_code(&rejected), "invalid_arguments");
            assert!(result_text(&rejected).contains("JSON object"));
            assert!(!result_text(&rejected).contains("fenxiao-"));
        }
    }
}

#[test]
fn list_tools_match_ip_literals_and_cidr_with_and_without_daemon() {
    let mut daemon = TestDaemon::start("inventory-networks");
    let inventory = json!({
        "schema_version": 1,
        "groups": [{"id":"blue","name":"蓝组"}],
        "hosts": [
            {"name":"primary","host":"192.0.2.10","user":"alice","port":22,"group":"blue","tags":["Edge"]},
            {"name":"other","host":"192.0.2.10","user":"bob","port":2222},
            {"name":"longer","host":"192.0.2.100"},
            {"name":"boundary","host":"192.0.2.128"},
            {"name":"six","host":"2001:0DB8:0000:0000:0000:0000:0000:0001"},
            {"name":"brackets","host":"[2001:db8::1]","port":2200},
            {"name":"neighbor","host":"2001:db8::2"},
            {"name":"elsewhere","host":"2001:db8:0:1::1"},
            {"name":"192.0.2.10","host":"localhost"}
        ]
    });
    std::fs::write(
        daemon.dir.join("hosts.json"),
        serde_json::to_vec(&inventory).unwrap(),
    )
    .unwrap();
    for online in [true, false] {
        if !online {
            daemon.child.kill().unwrap();
            daemon.child.wait().unwrap();
        }
        let mut mcp = McpSession::start(&daemon);
        for (tool, field) in [
            ("ssh_list_hosts", "name"),
            ("ssh_connection_status", "host"),
        ] {
            for (args, expected) in [
                (json!({"ip":"192.0.2.10"}), vec!["primary", "other"]),
                (json!({"ip":"192.0.2.10/32"}), vec!["primary", "other"]),
                (
                    json!({"ip":"192.0.2.10/25"}),
                    vec!["primary", "other", "longer"],
                ),
                (json!({"ip":"192.0.2.128/25"}), vec!["boundary"]),
                (
                    json!({"ip":"0.0.0.0/0"}),
                    vec!["primary", "other", "longer", "boundary"],
                ),
                (json!({"ip":"127.0.0.1"}), vec![]),
                (json!({"ip":"2001:db8::1"}), vec!["six", "brackets"]),
                (json!({"ip":"[2001:db8::1]"}), vec!["six", "brackets"]),
                (json!({"ip":"2001:db8::1/128"}), vec!["six", "brackets"]),
                (json!({"ip":"2001:db8::/127"}), vec!["six", "brackets"]),
                (
                    json!({"ip":"2001:db8::/64"}),
                    vec!["six", "brackets", "neighbor"],
                ),
                (
                    json!({"ip":"::/0"}),
                    vec!["six", "brackets", "neighbor", "elsewhere"],
                ),
                (
                    json!({"ip":"192.0.2.0/24","host":"primary","keyword":"edge","group":"蓝组"}),
                    vec!["primary"],
                ),
                (json!({"ip":"192.0.2.10","keyword":"bob"}), vec!["other"]),
                (json!({"ip":"192.0.2.10","host":"longer"}), vec![]),
            ] {
                mcp.call(1, tool, args.clone());
                let response = mcp.next_response();
                let text: Value = serde_json::from_str(result_text(&response)).unwrap();
                assert_eq!(batch3_value(response)["result"], text);
                let aliases: Vec<_> = text
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|row| row[field].as_str().unwrap())
                    .collect();
                assert_eq!(aliases, expected, "{tool} {args} online={online}");
            }
            for invalid in [
                "localhost",
                "192.0.2",
                "192.0.2.10:22",
                "192.0.2.0/33",
                "192.0.2.0/",
                "192.0.2.0/-1",
                "2001:db8::/129",
                "::/64/0",
                "[::1]:22",
            ] {
                mcp.call(2, tool, json!({"ip":invalid}));
                assert_eq!(
                    error_code(&mcp.next_response()),
                    "invalid_arguments",
                    "{invalid}"
                );
            }
        }
    }
}

#[test]
fn managed_timeout_is_rejected_before_transfer_dispatch() {
    let daemon = TestDaemon::start("managed-timeout");
    let mut mcp = McpSession::start(&daemon);
    for tool in ["ssh_sftp_upload", "ssh_sftp_download"] {
        mcp.call(1,tool,json!({"managed":true,"timeout_secs":30,"host":"absent","local_path":"x","remote_path":"y"}));
        let reply = mcp.next_response();
        assert_eq!(error_code(&reply), "invalid_arguments");
        assert!(result_text(&reply).contains("timeout_secs"));
    }
}

fn fixture_status(rig: &mut Rig) -> Value {
    let hosts = batch3_value(rig.call(80, "ssh_connection_status", json!({})));
    hosts["result"]
        .as_array()
        .unwrap()
        .iter()
        .find(|host| host["host"] == "fixture")
        .unwrap()
        .clone()
}

fn auto_metrics(rig: &Rig) -> Value {
    let metrics: Value = rig.api(reqwest::Method::GET, "/metrics").json().unwrap();
    metrics["ssh_auto_reuse"].clone()
}

fn wait_for_dial(rig: &Rig) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while rig.proxy.accepted() == 0 {
        assert!(Instant::now() < deadline, "no SSH handshake");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn bound_exec_and_background_tasks_share_only_the_matching_transport() {
    let Some(mut rig) = Rig::new("auto-bound") else {
        return;
    };
    let path = rig.daemon.dir.join("hosts.json");
    let mut config: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let route = json!({"profiles": config["hosts"], "proxies": []});
    let post =
        |rig: &Rig, path: &str, body: Value| rig.api_with(reqwest::Method::POST, path, Some(body));
    let single = json!({"host":"fixture", "command":"printf bound", "expected_route":route});
    let result: Value = post(&rig, "/exec", single.clone())
        .error_for_status()
        .unwrap()
        .json()
        .unwrap();
    assert_eq!(result["stdout"], "bound");

    let batch = json!({"hosts":["fixture"], "command":"printf batch", "expected_routes":[route]});
    let result: Value = post(&rig, "/exec-multi", batch.clone())
        .error_for_status()
        .unwrap()
        .json()
        .unwrap();
    assert_eq!(result["results"][0]["result"]["stdout"], "batch");

    let task: Value = post(&rig, "/tasks", single.clone())
        .error_for_status()
        .unwrap()
        .json()
        .unwrap();
    let id = task["task_id"].as_str().unwrap();
    assert_eq!(
        wait_task(&mut rig, id, Duration::from_secs(15))["status"],
        "succeeded"
    );
    assert_eq!(rig.proxy.accepted(), 1);
    assert_eq!(auto_metrics(&rig)["reused_channels"], 2);

    // An old confirmation must fail even while its former transport is warm.
    let target = target().unwrap();
    let other = Proxy::start(&target.host, target.port);
    config["hosts"][0]["port"] = json!(other.port);
    std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
    for (path, body) in [("/exec", single), ("/exec-multi", batch)] {
        let response = post(&rig, path, body);
        assert_eq!(response.status(), reqwest::StatusCode::CONFLICT, "{path}");
        let error: Value = response.json().unwrap();
        assert_eq!(error["code"], "route_changed", "{error}");
    }
    assert_eq!(rig.proxy.accepted(), 1);
    assert_eq!(other.accepted(), 0);
    batch3_value(rig.call(1, "ssh_exec", exec_args("printf current")));
    assert_eq!(other.accepted(), 1);
}

#[test]
fn automatic_reuse_twenty_execs_and_sftp_across_mcp_processes() {
    let Some(mut rig) = Rig::new("auto-twenty") else {
        return;
    };
    let mut second = McpSession::start_as(&rig.daemon.dir, &rig.daemon.addr, "second_agent");
    let mut durations = Vec::new();
    for n in 0..20 {
        let mcp = if n % 2 == 0 {
            &mut rig.mcp
        } else {
            &mut second
        };
        mcp.call(n, "ssh_exec", exec_args(&format!("printf auto-{n}")));
        let result = batch3_value(mcp.next_response());
        assert_eq!(result["stdout"], format!("auto-{n}"));
        durations.push(result["duration_ms"].as_u64().unwrap());
    }
    let status = fixture_status(&mut rig);
    assert_eq!(status["connected"], false);
    assert_eq!(status["healthy"], false);
    assert_eq!(status["auto_reuse"]["state"], "idle");
    assert_eq!(status["auto_reuse"]["reused_channels"], 19);
    assert_eq!(rig.proxy.accepted(), 1);
    let metrics = auto_metrics(&rig);
    assert_eq!(metrics["established"], 1);
    assert_eq!(metrics["reused_channels"], 19);
    eprintln!(
        "automatic: 20 execs, {} SSH connections, timings in ms: {durations:?}",
        rig.proxy.accepted()
    );
    let audit = std::fs::read_to_string(rig.daemon.dir.join("audit.jsonl")).unwrap();
    let entries: Vec<Value> = audit
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(entries.len(), 20);
    for source in [common::daemon::MCP_SOURCE, "second_agent"] {
        assert_eq!(
            entries
                .iter()
                .filter(|row| row["source"] == source && row["action"] == "exec")
                .count(),
            10
        );
    }

    let file = format!("/tmp/a2s-auto-{}", uuid::Uuid::new_v4());
    batch3_value(rig.call(
        30,
        "ssh_sftp_write",
        json!({"host":"fixture","path":file,"content_base64":"YWJj"}),
    ));
    second.call(31, "ssh_exec", exec_args(&format!("cat {file}")));
    assert_eq!(batch3_value(second.next_response())["stdout"], "abc");
    batch3_value(rig.call(32, "ssh_sftp_rm", json!({"host":"fixture","path":file})));
    assert_eq!(rig.proxy.accepted(), 1);
    assert_eq!(
        fixture_status(&mut rig)["auto_reuse"]["reused_channels"],
        22
    );

    // A warm connection does not bypass the approval card.
    second.call(33, "ssh_exec", exec_args(NEEDS_APPROVAL));
    let card = rig.pending_approval();
    assert!(rig
        .api(
            reqwest::Method::POST,
            &format!("/approvals/{}/reject", card["id"].as_str().unwrap())
        )
        .status()
        .is_success());
    assert_eq!(error_code(&second.next_response()), "approval_rejected");
    assert_eq!(
        fixture_status(&mut rig)["auto_reuse"]["reused_channels"],
        22
    );
}

#[test]
fn automatic_reuse_concurrent_cold_start_and_manual_promotion() {
    let Some(mut rig) = Rig::new("auto-concurrent") else {
        return;
    };
    let mut second = McpSession::start(&rig.daemon);
    rig.proxy.set_delay_ms(60);
    rig.mcp.call(1, "ssh_exec", exec_args("printf first"));
    wait_for_dial(&rig);
    second.call(2, "ssh_exec", exec_args("printf second"));
    assert_eq!(batch3_value(rig.mcp.next_response())["stdout"], "first");
    assert_eq!(batch3_value(second.next_response())["stdout"], "second");
    assert_eq!(rig.proxy.accepted(), 1);
    assert_eq!(auto_metrics(&rig)["joined"], 1);
    assert_eq!(fixture_status(&mut rig)["auto_reuse"]["reused_channels"], 1);
    rig.proxy.set_delay_ms(0);

    batch3_value(rig.call(3, "ssh_connect", json!({"host":"fixture"})));
    let promoted = fixture_status(&mut rig);
    assert_eq!(promoted["connected"], true);
    assert!(promoted.get("auto_reuse").is_none());
    assert_eq!(promoted["reused_channels"], 2);
    assert_eq!(rig.proxy.accepted(), 1);
    batch3_value(rig.call(4, "ssh_disconnect", json!({"host":"fixture"})));
    batch3_value(rig.call(5, "ssh_exec", exec_args("printf new")));
    assert_eq!(rig.proxy.accepted(), 2);
    assert_eq!(fixture_status(&mut rig)["auto_reuse"]["reused_channels"], 0);
    batch3_value(rig.call(6, "ssh_connect", json!({"host":"fixture","reconnect":true})));
    assert_eq!(rig.proxy.accepted(), 3);
}

#[test]
fn automatic_reuse_disabled_keeps_explicit_connections_available() {
    let Some(mut rig) = Rig::with_reuse("auto-disabled", false) else {
        return;
    };
    for n in 0..3 {
        batch3_value(rig.call(n, "ssh_exec", exec_args("printf independent")));
    }
    assert_eq!(rig.proxy.accepted(), 3);
    assert!(fixture_status(&mut rig).get("auto_reuse").is_none());
    batch3_value(rig.call(4, "ssh_connect", json!({"host":"fixture"})));
    for n in 5..8 {
        batch3_value(rig.call(n, "ssh_exec", exec_args("printf retained")));
    }
    assert_eq!(rig.proxy.accepted(), 4);
    assert_eq!(fixture_status(&mut rig)["reused_channels"], 3);
}

#[test]
fn automatic_reuse_recovers_from_a_silent_peer_before_dispatch() {
    let Some(mut rig) = Rig::new("auto-silent") else {
        return;
    };
    batch3_value(rig.call(1, "ssh_exec", exec_args("printf warm")));
    rig.proxy.silence_existing();
    let mut second = McpSession::start(&rig.daemon);
    rig.mcp.call(2, "ssh_exec", exec_args("printf recovered"));
    second.call(3, "ssh_exec", exec_args("printf peer"));
    assert_eq!(batch3_value(rig.mcp.next_response())["stdout"], "recovered");
    assert_eq!(batch3_value(second.next_response())["stdout"], "peer");
    assert_eq!(rig.proxy.accepted(), 2, "only one replacement handshake");
    assert_eq!(fixture_status(&mut rig)["auto_reuse"]["reused_channels"], 1);
}

#[test]
fn automatic_reuse_disconnect_during_handshake_discards_late_result() {
    let Some(mut rig) = Rig::new("auto-disconnect") else {
        return;
    };
    let mut second = McpSession::start(&rig.daemon);
    rig.proxy.set_delay_ms(80);
    rig.mcp
        .call(1, "ssh_exec", exec_args("printf must-not-run"));
    wait_for_dial(&rig);
    second.call(2, "ssh_disconnect", json!({"host":"fixture"}));
    batch3_value(second.next_response());
    let stopped = rig.mcp.next_response();
    assert_eq!(stopped["result"]["isError"], true, "{stopped}");
    assert_eq!(stopped["result"]["structuredContent"]["dispatched"], false);
    rig.proxy.set_delay_ms(0);
    batch3_value(rig.call(3, "ssh_exec", exec_args("printf fresh")));
    assert_eq!(rig.proxy.accepted(), 2);
    assert_eq!(auto_metrics(&rig)["established"], 1);
}

#[test]
fn automatic_reuse_cancelled_job_does_not_interrupt_a_waiting_peer() {
    let Some(mut rig) = Rig::new("auto-cancel") else {
        return;
    };
    let mut second = McpSession::start(&rig.daemon);
    rig.proxy.set_delay_ms(90);
    let job = batch3_value(rig.call(1, "ssh_task_start", exec_args("printf cancelled")));
    let id = job["task_id"].as_str().unwrap();
    wait_for_dial(&rig);
    second.call(2, "ssh_exec", exec_args("printf survives"));
    let deadline = Instant::now() + Duration::from_secs(5);
    while auto_metrics(&rig)["joined"] != 1 {
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(10));
    }
    batch3_value(rig.call(3, "ssh_task_stop", json!({"task_id":id})));
    let result = wait_task(&mut rig, id, Duration::from_secs(5));
    assert_eq!(result["status"], "cancelled", "{result}");
    assert_eq!(result["dispatched"], false);
    assert_eq!(batch3_value(second.next_response())["stdout"], "survives");
    assert_eq!(rig.proxy.accepted(), 1);
}

#[test]
fn automatic_reuse_profile_change_during_dial_rejects_stale_transport() {
    let Some(mut rig) = Rig::new("auto-profile") else {
        return;
    };
    let target = target().unwrap();
    let other = Proxy::start(&target.host, target.port);
    rig.proxy.set_delay_ms(70);
    rig.mcp.call(1, "ssh_exec", exec_args("printf stale"));
    wait_for_dial(&rig);
    let path = rig.daemon.dir.join("hosts.json");
    let mut config: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    config["hosts"][0]["port"] = json!(other.port);
    std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
    let result = rig.mcp.next_response();
    assert_eq!(
        result["result"]["structuredContent"]["dispatched"], false,
        "{result}"
    );
    assert!(result_text(&result).contains("profile changed"), "{result}");
    assert_eq!(auto_metrics(&rig)["established"], 0);
    assert_eq!(other.accepted(), 0);
    batch3_value(rig.call(2, "ssh_exec", exec_args("printf current")));
    batch3_value(rig.call(3, "ssh_exec", exec_args("printf current")));
    assert_eq!(other.accepted(), 1);

    // Replacing a warm profile also invalidates its transport.
    config["hosts"][0]["port"] = json!(rig.proxy.port);
    std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
    rig.proxy.set_delay_ms(0);
    batch3_value(rig.call(4, "ssh_exec", exec_args("printf updated")));
    assert_eq!(rig.proxy.accepted(), 2);
    assert_eq!(other.accepted(), 1);
}

#[test]
fn automatic_reuse_short_caller_deadline_leaves_other_waiter_alive() {
    let Some(mut rig) = Rig::new("auto-deadline") else {
        return;
    };
    let mut second = McpSession::start(&rig.daemon);
    rig.proxy.set_delay_ms(180);
    rig.mcp.call(
        1,
        "ssh_exec",
        json!({"host":"fixture","command":"printf short","timeout_secs":1}),
    );
    wait_for_dial(&rig);
    second.call(2, "ssh_exec", exec_args("printf long"));
    let stopped = rig.mcp.next_response();
    assert_eq!(
        stopped["result"]["structuredContent"]["dispatched"], false,
        "{stopped}"
    );
    assert!(result_text(&stopped).contains("timed out"), "{stopped}");
    assert_eq!(batch3_value(second.next_response())["stdout"], "long");
    assert_eq!(rig.proxy.accepted(), 1);
    assert_eq!(auto_metrics(&rig)["joined"], 1);
}

#[test]
fn automatic_reuse_first_command_timeout_only_closes_its_channel() {
    let Some(mut rig) = Rig::new("auto-first-timeout") else {
        return;
    };
    let mut second = McpSession::start(&rig.daemon);
    rig.mcp.call(
        1,
        "ssh_exec",
        json!({"host":"fixture","command":"sleep 3","timeout_secs":1}),
    );
    wait_for_dial(&rig);
    second.call(2, "ssh_exec", exec_args("sleep 2; printf peer"));
    let stopped = rig.mcp.next_response();
    assert_eq!(
        stopped["result"]["structuredContent"]["timed_out"], true,
        "{stopped}"
    );
    assert_eq!(batch3_value(second.next_response())["stdout"], "peer");
    batch3_value(rig.call(3, "ssh_exec", exec_args("printf after")));
    assert_eq!(rig.proxy.accepted(), 1);
}

#[test]
fn automatic_reuse_reset_replaces_transport_once_and_reuses_the_replacement() {
    let Some(mut rig) = Rig::new("auto-reset") else {
        return;
    };
    batch3_value(rig.call(1, "ssh_exec", exec_args("printf warm")));
    rig.proxy.sever_all();
    for n in 2..=3 {
        let result = batch3_value(rig.call(n, "ssh_exec", exec_args("printf again")));
        assert_eq!(result["stdout"], "again");
    }
    assert_eq!(rig.proxy.accepted(), 2);
    assert_eq!(fixture_status(&mut rig)["auto_reuse"]["reused_channels"], 1);
}

#[test]
fn automatic_reuse_manual_connect_joins_a_pending_handshake() {
    let Some(mut rig) = Rig::new("auto-promotion") else {
        return;
    };
    let mut second = McpSession::start(&rig.daemon);
    rig.proxy.set_delay_ms(60);
    rig.mcp.call(1, "ssh_exec", exec_args("printf first"));
    wait_for_dial(&rig);
    second.call(2, "ssh_connect", json!({"host":"fixture"}));
    assert_eq!(batch3_value(second.next_response())["backend"], "daemon");
    assert_eq!(batch3_value(rig.mcp.next_response())["stdout"], "first");
    assert_eq!(fixture_status(&mut rig)["connected"], true);
    assert_eq!(rig.proxy.accepted(), 1);
}

#[test]
fn automatic_reuse_disconnect_does_not_interrupt_a_dispatched_task() {
    let Some(mut rig) = Rig::new("auto-drain") else {
        return;
    };
    let job = batch3_value(rig.call(
        1,
        "ssh_task_start",
        exec_args("printf started; sleep 2; printf finished"),
    ));
    let id = job["task_id"].as_str().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let current = batch3_value(rig.call(2, "ssh_task_status", json!({"task_id":id})));
        if current["stdout_bytes"].as_u64().unwrap() > 0 {
            break;
        }
        assert!(Instant::now() < deadline, "{current}");
        std::thread::sleep(Duration::from_millis(20));
    }
    batch3_value(rig.call(3, "ssh_disconnect", json!({"host":"fixture"})));
    batch3_value(rig.call(4, "ssh_exec", exec_args("printf new")));
    let status = wait_task(&mut rig, id, Duration::from_secs(5));
    assert_eq!(status["status"], "succeeded", "{status}");
    assert_eq!(rig.proxy.accepted(), 2);
    assert_eq!(fixture_status(&mut rig)["auto_reuse"]["reused_channels"], 0);
}

fn batch3_loopback() -> bool {
    std::env::var("AGENT2SSH_TEST_FORWARD_LOOPBACK").as_deref() == Ok("1")
}

#[test]
fn rate_windows_are_isolated_across_real_mcp_routes() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("mixed-rates") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "default_host_per_minute = 1\n",
    )
    .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("sample");
    let args = json!({"host":"fixture","path":file});
    let calls = [
        (
            "ssh_sftp_write",
            json!({"host":"fixture","path":file,"content_base64":"YQ=="}),
            "sftp_write",
        ),
        ("ssh_sftp_stat", args.clone(), "sftp_read"),
        ("ssh_exec", exec_args("echo ready"), "exec"),
    ];
    for (index, (tool, request, class)) in calls.into_iter().enumerate() {
        let first = rig.call(index as u64 * 2 + 1, tool, request.clone());
        assert_ne!(first["result"]["isError"], true, "{first}");
        let denied = rig.call(index as u64 * 2 + 2, tool, request);
        assert_eq!(error_code(&denied), "rate_limited");
        let fields = &denied["result"]["structuredContent"];
        assert_eq!(fields["class"], class);
        assert_eq!(fields["current"], 1);
        assert!(matches!(fields["retry_after_secs"].as_u64(), Some(1..=60)));
    }
}

#[test]
fn batch3_sftp_line_tail_append_copy_and_file_operations() {
    use base64::Engine;
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("b3-file-ops") else {
        return;
    };
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("中文 lines.txt");
    let copy = dir.path().join("copy.txt");
    let encode = |text: &str| base64::engine::general_purpose::STANDARD.encode(text);
    let decode = |result: &Value| {
        String::from_utf8(
            base64::engine::general_purpose::STANDARD
                .decode(result["content_base64"].as_str().unwrap())
                .unwrap(),
        )
        .unwrap()
    };
    let first = batch3_value(rig.call(1,"ssh_sftp_write",json!({"host":"fixture","path":path,"content_base64":encode("一\nsecond\nthird\n"),"verify":true})));
    assert_eq!(first["verified"], true);
    let range = batch3_value(rig.call(
        2,
        "ssh_sftp_read",
        json!({"host":"fixture","path":path,"start_line":2,"line_count":1}),
    ));
    assert_eq!(decode(&range), "second\n");
    let tail = batch3_value(rig.call(
        3,
        "ssh_sftp_read",
        json!({"host":"fixture","path":path,"tail_lines":1}),
    ));
    assert_eq!(decode(&tail), "third\n");
    let append = json!({"host":"fixture","path":path,"content_base64":encode("fourth"),"append":true,"expected_sha256":first["sha256"],"verify":true});
    let appended = batch3_value(rig.call(4, "ssh_sftp_write", append.clone()));
    assert_eq!(appended["verified"], true);
    let conflict = rig.call(5, "ssh_sftp_write", append);
    assert_eq!(error_code(&conflict), "sftp_conflict");
    assert!(result_text(&conflict).contains("expected_sha256"));
    let copied = batch3_value(rig.call(
        6,
        "ssh_sftp_file",
        json!({"host":"fixture","action":"copy","path":path,"target_path":copy}),
    ));
    assert_eq!(copied["sha256"], appended["sha256"]);
    assert_eq!(copied["verified"], true);
    let chmod = batch3_value(rig.call(
        7,
        "ssh_sftp_file",
        json!({"host":"fixture","action":"chmod","path":copy,"mode":384}),
    ));
    assert_eq!(chmod["mode"], 384);
    let dedicated = batch3_value(rig.call(
        70,
        "ssh_sftp_chmod",
        json!({"host":"fixture","path":copy,"mode":"0640"}),
    ));
    assert_eq!(dedicated["mode"], 0o640);
    let invalid = rig.call(
        71,
        "ssh_sftp_chmod",
        json!({"host":"fixture","path":copy,"mode":"0680"}),
    );
    assert_eq!(error_code(&invalid), "invalid_arguments");
    let found = batch3_value(rig.call(
        8,
        "ssh_sftp_file",
        json!({"host":"fixture","action":"search","path":dir.path(),"pattern":"*.txt"}),
    ));
    assert_eq!(found["entries"].as_array().unwrap().len(), 2);
    let home = batch3_value(rig.call(
        9,
        "ssh_sftp_file",
        json!({"host":"fixture","action":"home"}),
    ));
    assert!(home["path"].as_str().unwrap().starts_with('/'));
    #[cfg(unix)]
    {
        let link = dir.path().join("link");
        std::os::unix::fs::symlink("copy.txt", &link).unwrap();
        let linked = batch3_value(rig.call(
            10,
            "ssh_sftp_file",
            json!({"host":"fixture","action":"readlink","path":link}),
        ));
        assert_eq!(linked["link_target"], "copy.txt");
        assert_eq!(linked["link_target_type"], "file");
        std::os::unix::fs::symlink("absent", dir.path().join("dangling")).unwrap();
        let ls = rig.call(
            11,
            "ssh_sftp_ls",
            json!({"host":"fixture","path":dir.path()}),
        );
        let listing = result_text(&ls);
        assert!(
            listing.contains("link -> copy.txt") && listing.contains("dangling -> absent"),
            "{listing}"
        );
        let stat = rig.call(12, "ssh_sftp_stat", json!({"host":"fixture","path":link}));
        assert!(result_text(&stat).contains("Link target: copy.txt"));
    }
}

#[test]
fn batch3_grouped_exec_preflight_and_multi_task_progress() {
    let Some(mut rig) = Rig::new("b3-batch") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let config = rig.daemon.dir.join("hosts.json");
    let mut hosts: Value = serde_json::from_slice(&std::fs::read(&config).unwrap()).unwrap();
    let mut alias = hosts["hosts"][0].clone();
    alias["name"] = json!("fixture2");
    hosts["hosts"].as_array_mut().unwrap().push(alias);
    std::fs::write(&config, serde_json::to_vec(&hosts).unwrap()).unwrap();
    let before = rig.proxy.accepted();
    let invalid = rig.call(
        1,
        "ssh_exec_multi",
        json!({"hosts":["fixture","absent"],"command":"echo marker","strict_preflight":true}),
    );
    assert_eq!(invalid["result"]["isError"], true);
    assert_eq!(rig.proxy.accepted(), before);
    let grouped=batch3_value(rig.call(2,"ssh_exec_multi",json!({"hosts":["fixture","fixture2","fixture"],"command":"printf grouped","strict_preflight":true,"grouped":true})));
    assert_eq!(grouped["total_hosts"], 2);
    assert_eq!(grouped["groups"][0]["stdout"], "grouped");
    assert_eq!(grouped["groups"][0]["members"].as_array().unwrap().len(), 2);
    let started=batch3_value(rig.call(3,"ssh_task_start_multi",json!({"hosts":["fixture","fixture2"],"command":"printf start; sleep 1; printf end","request_id":"multi-fixture"})));
    for entry in started["results"].as_array().unwrap() {
        let id = entry["task"]["task_id"].as_str().unwrap();
        assert_eq!(
            wait_task(&mut rig, id, Duration::from_secs(8))["status"],
            "succeeded"
        );
    }
    let nonzero=batch3_value(rig.call(4,"ssh_exec_multi",json!({"hosts":["fixture","fixture2"],"command":"exit 7","strategy":{"batch_size":1,"max_failures":1}})));
    assert_eq!(nonzero["failed"], 1);
    assert_eq!(nonzero["skipped"], 1);
}

#[test]
fn batch3_snippet_and_playbook_runtime_output_workflow() {
    let Some(mut rig) = Rig::new("b3-playbook") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let snippet = json!({"name":"example","command":"printf '%s' {{arg}}","favorite":true,"params":[{"name":"arg","required":true}]});
    batch3_value(rig.call(1, "ssh_snippet_save", snippet.clone()));
    let before = rig.proxy.accepted();
    let missing = rig.call(
        2,
        "ssh_snippet_run",
        json!({"name":"example","hosts":["fixture"],"preview":true}),
    );
    assert_eq!(missing["result"]["isError"], true);
    assert_eq!(rig.proxy.accepted(), before);
    let preview = batch3_value(rig.call(
        3,
        "ssh_snippet_run",
        json!({"name":"example","params":{"arg":"hello"},"preview":true}),
    ));
    assert_eq!(preview["command"], "printf '%s' hello");
    let actual=batch3_value(rig.call(4,"ssh_snippet_run",json!({"name":"example","hosts":["fixture"],"params":{"arg":"hello"},"expected_snippet":preview["snippet"]})));
    assert_eq!(actual["result"]["results"][0]["result"]["stdout"], "hello");
    let definition = json!({"name":"output-chain","description":"test","steps":[],"advanced_steps":[
        {"command":"printf 'hello world'","capture_stdout_as":"value"},
        {"command":"printf '%s' {{value}}; exit 7"},
        {"command":"printf should-not-run"}
    ]});
    let saved = batch3_value(rig.call(5, "ssh_playbook_save", json!({"definition":definition})));
    let preview = batch3_value(rig.call(
        6,
        "ssh_playbook_dry_run",
        json!({"playbook":"output-chain","expected_playbook":saved}),
    ));
    assert_eq!(preview["steps"][1]["runtime_variables"][0], "value");
    let result = batch3_value(rig.call(
        7,
        "ssh_playbook_run",
        json!({"playbook":"output-chain","host":"fixture","expected_playbook":saved}),
    ));
    assert_eq!(result["success"], false);
    assert_eq!(result["steps_completed"].as_array().unwrap().len(), 2);
    assert_eq!(
        result["steps_completed"][1]["result"]["stdout"],
        "hello world"
    );
    assert_eq!(result["steps_completed"][1]["result"]["exit_code"], 7);
    let audit = batch3_value(rig.call(
        8,
        "ssh_audit",
        json!({"search":result["run_id"],"limit":20}),
    ));
    assert!(audit.to_string().contains("hello world"), "{audit}");
    let started = batch3_value(rig.call(81, "ssh_playbook_run", json!({"playbook":"output-chain","host":"fixture","expected_playbook":saved,"background":true})));
    let id = started["run_id"].as_str().unwrap().to_owned();
    rig.mcp = McpSession::start(&rig.daemon);
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        let status = batch3_value(rig.call(82, "ssh_playbook_status", json!({"run_id":id})));
        if status["finished"] == true {
            assert_eq!(
                status["outcome"]["result"]["steps_completed"]
                    .as_array()
                    .unwrap()
                    .len(),
                2
            );
            assert!(status["progress"].as_array().unwrap().len() >= 2);
            break;
        }
        assert!(Instant::now() < deadline, "{status}");
        std::thread::sleep(Duration::from_millis(30));
    }
    batch3_value(rig.call(9, "ssh_playbook_delete", json!({"name":"output-chain"})));
    batch3_value(rig.call(10, "ssh_snippet_delete", json!({"name":"example"})));
    batch3_value(rig.call(11,"ssh_playbook_save",json!({"definition":{"name":"approval-test","description":"test","steps":["printf before","echo needs-approval-marker","printf after"]}})));
    let before = rig.proxy.accepted();
    rig.mcp.call(
        12,
        "ssh_playbook_run",
        json!({"playbook":"approval-test","host":"fixture"}),
    );
    let approval = rig.pending_approval();
    assert!(rig
        .api(
            reqwest::Method::POST,
            &format!("/approvals/{}/reject", approval["id"].as_str().unwrap())
        )
        .status()
        .is_success());
    let denied = rig.mcp.next_response();
    assert_eq!(denied["result"]["isError"], true, "{denied}");
    assert_eq!(rig.proxy.accepted(), before);
}

fn wait_managed(rig: &mut Rig, id: &Value, until: impl Fn(&Value) -> bool) -> Value {
    let deadline = Instant::now() + Duration::from_secs(25);
    loop {
        let status = batch3_value(rig.call(
            2,
            "ssh_transfer",
            json!({"action":"status","transfer_id":id}),
        ));
        if status["status"] != "running" || until(&status) {
            return status;
        }
        assert!(Instant::now() < deadline, "{status}");
        std::thread::sleep(Duration::from_millis(30));
    }
}

// Make the full readback observable and cancellable, even on hosts that
// have all three hashing utilities. A probe must never raise its own card.
fn require_hash_approval(rig: &Rig) {
    std::fs::write(
        rig.daemon.dir.join("approval_policies.toml"),
        r#"
[[policies]]
name = "remote verification needs approval"
hosts = ["fixture"]
command_pattern = "*sha256sum*"
requires_approval = true
"#,
    )
    .unwrap();
}

#[test]
fn managed_remote_hash_avoids_payload_readback_and_respects_approval() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("managed-wire") else {
        return;
    };
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("input");
    let dest = dir.path().join("中文 ' spaces $ file");
    let payload = vec![b'x'; 4 * 1024 * 1024 + 23];
    std::fs::write(&src, &payload).unwrap();
    std::fs::write(&dest, vec![b'y'; payload.len()]).unwrap();
    for fallback in [false, true] {
        if fallback {
            require_hash_approval(&rig);
        }
        let before = rig.proxy.received_bytes();
        let start = batch3_value(rig.call(
            1,
            "ssh_sftp_upload",
            json!({
                "host":"fixture","local_path":src,"remote_path":dest,"managed":true,"replace":true
            }),
        ));
        let done = wait_managed(&mut rig, &start["transfer_id"], |_| false);
        let received = rig.proxy.received_bytes() - before;
        eprintln!(
            "verification={} SSH bytes received={received}",
            done["verification_method"]
        );
        assert_eq!(done["status"], "succeeded", "{done}");
        let method = if fallback {
            "sftp_readback"
        } else {
            "remote_sha256"
        };
        assert_eq!(done["verification_method"], method, "{done}");
        assert_eq!(done["destination_verification_method"], method, "{done}");
        assert_eq!(std::fs::read(&dest).unwrap(), payload);
        if fallback {
            // Old destination before + after the copy and the staged upload.
            assert!(received >= 3 * payload.len(), "{received}");
            let cards: Vec<Value> = rig.api(reqwest::Method::GET, "/approvals").json().unwrap();
            assert!(cards.is_empty(), "{cards:?}");
        } else {
            assert!(received < payload.len() / 4, "{received}");
            assert_eq!(rig.proxy.accepted(), 1);
        }
    }
}

#[test]
fn managed_replace_creates_missing_and_only_overwrites_regular_files() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("managed-replace") else {
        return;
    };
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("source");
    std::fs::write(&src, b"new").unwrap();
    for op in ["upload", "download"] {
        let dest = dir.path().join(op);
        let (remote, local) = if op == "upload" {
            (&dest, &src)
        } else {
            (&src, &dest)
        };
        let mut run = |replace| {
            let start = batch3_value(rig.call(
                1,
                "ssh_transfer",
                json!({
                    "action":"start","operation":op,"host":"fixture","path":remote,
                    "local_path":local,"replace":replace
                }),
            ));
            wait_managed(&mut rig, &start["transfer_id"], |_| false)
        };
        let created = run(true);
        assert_eq!(created["status"], "succeeded", "{created}");
        assert_eq!(created["phase"], "completed");
        assert_eq!(created["phase_bytes"], created["total"]);
        assert_eq!(created["phase_total"], created["total"]);
        assert_eq!(created["verification_method"], "remote_sha256", "{created}");
        assert_eq!(std::fs::read(&dest).unwrap(), b"new");
        std::fs::write(&dest, b"old").unwrap();
        let conflict = run(false);
        assert_eq!(conflict["status"], "failed");
        assert_ne!(conflict["phase"], "completed");
        assert_eq!(std::fs::read(&dest).unwrap(), b"old");
        let replaced = run(true);
        assert_eq!(replaced["status"], "succeeded", "{replaced}");
        assert_eq!(std::fs::read(&dest).unwrap(), b"new");
        std::fs::remove_file(&dest).unwrap();
        std::fs::create_dir(&dest).unwrap();
        assert_eq!(run(true)["status"], "failed");
        assert!(dest.is_dir());
    }
    let list = batch3_value(rig.call(6, "ssh_transfer", json!({"action":"list"})));
    let rows = list["transfers"].as_array().unwrap();
    assert_eq!(rows.len(), 8);
    for row in rows {
        assert_eq!(
            row["status"] == "succeeded",
            row["phase"] == "completed",
            "{row}"
        );
    }
}

#[test]
fn managed_complete_partial_can_resume_verification_but_cannot_bypass_it() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("managed-full-part") else {
        return;
    };
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("source");
    let data = vec![b'a'; 4 * 1024 * 1024 + 37];
    std::fs::write(&src, &data).unwrap();
    for scenario in ["resume", "disconnect", "download", "corrupt", "appeared"] {
        let dest = dir.path().join(scenario);
        require_hash_approval(&rig);
        rig.proxy.set_delay_ms(2);
        let (tool, local, remote) = if scenario == "download" {
            ("ssh_sftp_download", &dest, &src)
        } else {
            ("ssh_sftp_upload", &src, &dest)
        };
        let start = batch3_value(rig.call(
            1,
            tool,
            json!({
                "host":"fixture","local_path":local,"remote_path":remote,"managed":true,"replace":true
            }),
        ));
        let id = &start["transfer_id"];
        let part = dir
            .path()
            .join(format!(".agent2ssh-{}.resume.part", id.as_str().unwrap()));
        let checking = wait_managed(&mut rig, id, |v| {
            v["phase"] == "verifying" && v["phase_bytes"].as_u64().unwrap_or(0) > 0
        });
        assert_eq!(checking["status"], "running", "{checking}");
        assert_eq!(checking["verification_method"], "sftp_readback");
        assert_eq!(checking["bytes"], data.len());
        assert_eq!(checking["phase_total"], data.len());
        assert!(checking["sha256"].is_null() && checking["eta_secs"].is_null());
        assert!(!dest.exists());
        if scenario == "disconnect" {
            let count = rig.proxy.accepted();
            rig.proxy.sever_all();
            rig.proxy.set_delay_ms(0);
            let done = wait_managed(&mut rig, id, |_| false);
            assert_eq!(done["status"], "succeeded", "{done}");
            assert_eq!(rig.proxy.accepted(), count + 1);
            assert_eq!(done["resumed_from"], data.len());
            assert_eq!(done["result"]["bytes"], 0);
            assert_eq!(std::fs::read(&dest).unwrap(), data);
            continue;
        }
        batch3_value(rig.call(
            3,
            "ssh_transfer",
            json!({"action":"pause","transfer_id":id}),
        ));
        let paused = wait_managed(&mut rig, id, |_| false);
        assert_eq!(paused["status"], "paused", "{paused}");
        assert_eq!(std::fs::metadata(&part).unwrap().len(), data.len() as u64);
        std::fs::remove_file(rig.daemon.dir.join("approval_policies.toml")).unwrap();
        match scenario {
            "corrupt" => std::fs::write(&part, vec![b'x'; data.len()]).unwrap(),
            "appeared" => std::fs::write(&dest, b"other").unwrap(),
            _ => {}
        }
        rig.proxy.set_delay_ms(0);
        batch3_value(rig.call(
            4,
            "ssh_transfer",
            json!({"action":"resume","transfer_id":id}),
        ));
        let done = wait_managed(&mut rig, id, |_| false);
        if matches!(scenario, "resume" | "download") {
            assert_eq!(done["verification_method"], "remote_sha256", "{done}");
            assert_eq!(done["status"], "succeeded", "{done}");
            assert_eq!(done["resumed_from"], data.len());
            assert_eq!(done["result"]["bytes"], 0);
            assert_eq!(std::fs::read(&dest).unwrap(), data);
            assert!(!part.exists());
        } else {
            assert_eq!(done["status"], "failed", "{done}");
            let error = done["error"].as_str().unwrap();
            if scenario == "corrupt" {
                assert_eq!(done["verification_method"], "remote_sha256", "{done}");
                assert!(error.contains("verification failed"), "{error}");
                assert!(!dest.exists());
            } else {
                assert!(error.contains("destination changed"), "{error}");
                assert_eq!(std::fs::read(&dest).unwrap(), b"other");
            }
        }
    }
}

#[test]
fn uploads_resume_after_one_real_channel_loss_without_sending_a_second_tool_call() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("upload-reconnect") else {
        return;
    };
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("build.jar");
    let data = (0..8 * 1024 * 1024)
        .map(|i| (i % 251) as u8)
        .collect::<Vec<_>>();
    std::fs::write(&src, &data).unwrap();
    for managed in [false, true] {
        let dest = dir.path().join(if managed { "managed" } else { "plain" });
        let id = uuid::Uuid::new_v4().to_string();
        let partial = if managed {
            dir.path().join(format!(".agent2ssh-{id}.resume.part"))
        } else {
            dest.clone()
        };
        rig.proxy.set_delay_ms(2);
        rig.mcp.call(1,"ssh_sftp_upload",json!({"host":"fixture","local_path":src,"remote_path":dest,"managed":managed,"transfer_id":id}));
        if managed {
            let start = batch3_value(rig.mcp.next_response());
            assert_eq!(start["transfer_id"], id);
        }
        let deadline = Instant::now() + Duration::from_secs(25);
        while !std::fs::metadata(&partial).is_ok_and(|m| m.len() >= 1024 * 1024) {
            assert!(Instant::now() < deadline, "no partial written");
            std::thread::sleep(Duration::from_millis(10));
        }
        if managed {
            assert!(!dest.exists());
        }
        let count = rig.proxy.accepted();
        rig.proxy.sever_all();
        rig.proxy.set_delay_ms(if managed { 2 } else { 0 });
        let result = if managed {
            loop {
                let v = batch3_value(rig.call(
                    2,
                    "ssh_transfer",
                    json!({"action":"status","transfer_id":id}),
                ));
                if v["status"] != "running" {
                    assert_eq!(v["status"], "succeeded", "{v}");
                    assert!(v["resumed_from"].as_u64().unwrap() > 0);
                    assert!(v["sha256"].is_string());
                    assert_eq!(v["verification_method"], "remote_sha256", "{v}");
                    break v;
                }
                assert!(Instant::now() < deadline);
                std::thread::sleep(Duration::from_millis(50));
            }
        } else {
            batch3_value(rig.mcp.next_response())
        };
        assert_eq!(result["bytes"], data.len() as u64);
        assert_eq!(rig.proxy.accepted(), count + 1);
        assert!(std::fs::read(&dest).unwrap() == data);
    }
}

#[test]
fn batch3_transfer_can_pause_and_resume_after_real_transport_loss() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("b3-transfer") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let remote = dir.path().join("remote-data");
    let bytes = vec![b'X'; 4 * 1024 * 1024];
    std::fs::write(&remote, &bytes).unwrap();
    for reset in [false, true] {
        let local = dir.path().join(if reset {
            "resumed-reset"
        } else {
            "resumed-pause"
        });
        // Keep the transport slow until a nonzero partial definitely exists.
        rig.proxy.set_delay_ms(2);
        let start=batch3_value(rig.call(1,"ssh_transfer",json!({"action":"start","operation":"download","host":"fixture","path":remote,"local_path":local})));
        let id = start["transfer_id"].as_str().unwrap().to_owned();
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let progress = batch3_value(rig.call(
                2,
                "ssh_transfer",
                json!({"action":"status","transfer_id":id}),
            ));
            if progress["bytes"].as_u64().unwrap_or(0) > 0 && progress["status"] == "running" {
                break;
            }
            assert!(
                Instant::now() < deadline && progress["status"] == "running",
                "{progress}"
            );
            std::thread::sleep(Duration::from_millis(20));
        }
        if reset {
            rig.proxy.sever_all();
        } else {
            batch3_value(rig.call(
                3,
                "ssh_transfer",
                json!({"action":"pause","transfer_id":id}),
            ));
        }
        let failed = loop {
            let p = batch3_value(rig.call(
                4,
                "ssh_transfer",
                json!({"action":"status","transfer_id":id}),
            ));
            if p["status"] != "running" {
                break p;
            }
            assert!(Instant::now() < deadline, "{p}");
            std::thread::sleep(Duration::from_millis(30));
        };
        assert_eq!(
            failed["status"],
            if reset { "failed" } else { "paused" },
            "{failed}"
        );
        assert!(!local.exists(), "partial must not publish");
        rig.proxy.set_delay_ms(0);
        rig.mcp = McpSession::start(&rig.daemon);
        batch3_value(rig.call(
            5,
            "ssh_transfer",
            json!({"action":"resume","transfer_id":id}),
        ));
        let deadline = Instant::now() + Duration::from_secs(20);
        let done = loop {
            let p = batch3_value(rig.call(
                6,
                "ssh_transfer",
                json!({"action":"status","transfer_id":id}),
            ));
            if p["status"] != "running" {
                break p;
            }
            assert!(Instant::now() < deadline, "{p}");
            std::thread::sleep(Duration::from_millis(30));
        };
        assert_eq!(done["status"], "succeeded", "{done}");
        assert!(done["resumed_from"].as_u64().unwrap() > 0, "{done}");
        assert!(done["sha256"].as_str().is_some());
        assert_eq!(std::fs::read(&local).unwrap(), bytes);
        assert!(!dir
            .path()
            .join(format!(".agent2ssh-{id}.resume.part"))
            .exists());
    }
}

#[test]
#[cfg(unix)]
fn batch3_saved_forward_manual_stop_and_target_probe() {
    let Some(mut rig) = Rig::new("b3-forward") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let target = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = target.local_addr().unwrap().port();
    let saved=batch3_value(rig.call(1,"ssh_forward_control",json!({"action":"save","auto_start":true,"rule":{"host":"fixture","direction":"local","bind_port":0,"target_host":"127.0.0.1","target_port":port}})));
    let id = saved["rule"]["id"].as_str().unwrap().to_owned();
    let started = batch3_value(rig.call(
        2,
        "ssh_forward_control",
        json!({"action":"start","ids":[id]}),
    ));
    assert_eq!(started["results"][0]["result"]["ok"], true, "{started}");
    let status = batch3_value(rig.call(3, "ssh_forward_control", json!({"action":"status"})));
    assert_eq!(status["result"][0]["listening"], true);
    if batch3_loopback() {
        let probe = batch3_value(rig.call(
            4,
            "ssh_forward_control",
            json!({"action":"probe","ids":[id]}),
        ));
        assert_eq!(
            probe["results"][0]["result"]["target_probe"]["reachable"], true,
            "{probe}"
        );
    }
    batch3_value(rig.call(
        5,
        "ssh_forward_control",
        json!({"action":"stop","ids":[id]}),
    ));
    let pid = rig.daemon.child.id() as i32;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGTERM) }, 0);
    assert!(rig.daemon.child.wait().unwrap().success());
    rig.daemon.child = TestDaemon::spawn(&rig.daemon.dir, &rig.daemon.addr);
    rig.daemon.wait_until_serving().unwrap();
    rig.mcp = McpSession::start(&rig.daemon);
    let status = batch3_value(rig.call(6, "ssh_forward_control", json!({"action":"status"})));
    let stopped = &status["result"][0];
    assert_eq!(stopped["id"], id);
    assert_eq!(stopped["saved"]["desired_running"], false);
    assert_eq!(stopped["listening"], false);
    let started = batch3_value(rig.call(
        7,
        "ssh_forward_control",
        json!({"action":"start","ids":[id]}),
    ));
    assert_eq!(started["results"][0]["result"]["ok"], true);
    let pid = rig.daemon.child.id() as i32;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGTERM) }, 0);
    assert!(rig.daemon.child.wait().unwrap().success());
    rig.daemon.child = TestDaemon::spawn(&rig.daemon.dir, &rig.daemon.addr);
    rig.daemon.wait_until_serving().unwrap();
    rig.mcp = McpSession::start(&rig.daemon);
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        let status = batch3_value(rig.call(8, "ssh_forward_control", json!({"action":"status"})));
        if status["result"][0]["listening"] == true {
            assert_eq!(status["result"][0]["saved"]["desired_running"], true);
            break;
        }
        assert!(Instant::now() < deadline, "{status}");
        std::thread::sleep(Duration::from_millis(30));
    }
    drop(target);
    if batch3_loopback() {
        let probe = batch3_value(rig.call(
            9,
            "ssh_forward_control",
            json!({"action":"probe","ids":[id]}),
        ));
        assert_eq!(
            probe["results"][0]["result"]["target_probe"]["reachable"], false,
            "{probe}"
        );
        let status = batch3_value(rig.call(10, "ssh_forward_control", json!({"action":"status"})));
        assert_eq!(status["result"][0]["listening"], true);
        assert_eq!(status["result"][0]["target_probe"]["reachable"], false);
    }
    batch3_value(rig.call(
        11,
        "ssh_forward_control",
        json!({"action":"remove","ids":[id]}),
    ));
}

#[test]
fn batch3_middle_jump_reset_reopens_the_current_chain() {
    let Some(mut rig) = Rig::new("b3-middle-jump") else {
        return;
    };
    let fixture = target().unwrap();
    let middle = Proxy::start(&fixture.host, fixture.port);
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    std::fs::write(rig.daemon.dir.join("hosts.json"),serde_json::to_vec(&json!({"hosts":[
        {"name":"jump1","host":"127.0.0.1","port":rig.proxy.port,"user":fixture.user,"key_path":fixture.key},
        {"name":"jump2","host":"127.0.0.1","port":middle.port,"user":fixture.user,"key_path":fixture.key,"jump_host":"jump1"},
        {"name":"fixture","host":"127.0.0.1","port":fixture.port,"user":fixture.user,"key_path":fixture.key,"jump_host":"jump2"}
    ]})).unwrap()).unwrap();
    // A double chain reaches the target on the SSH server's loopback namespace.
    if !batch3_loopback() {
        return;
    }
    batch3_value(rig.call(1, "ssh_connect", json!({"host":"fixture"})));
    let status = batch3_value(rig.call(2, "ssh_connection_status", json!({})));
    let first = status["result"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["host"] == "fixture")
        .unwrap();
    let phases = first["attempt"]["phases"].as_array().unwrap();
    assert_eq!(
        phases.iter().filter(|p| p["phase"] == "handshake").count(),
        3
    );
    let accepted = middle.accepted();
    for _ in 0..2 {
        assert_eq!(
            batch3_value(rig.call(
                3,
                "ssh_exec",
                json!({"host":"fixture","command":"printf retained"})
            ))["stdout"],
            "retained"
        );
    }
    assert_eq!(middle.accepted(), accepted);
    let status = batch3_value(rig.call(31, "ssh_connection_status", json!({})));
    let retained = status["result"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["host"] == "fixture")
        .unwrap();
    assert_eq!(retained["reused_channels"], 2, "{retained}");
    middle.sever_all();
    // A dead lease may be retired, but a request that has dispatched is never replayed.
    let after = rig.call(
        4,
        "ssh_exec",
        json!({"host":"fixture","command":"printf recovered","timeout_secs":10}),
    );
    if after["result"]["isError"] == true {
        batch3_value(rig.call(5, "ssh_connect", json!({"host":"fixture"})));
        assert_eq!(
            batch3_value(rig.call(
                6,
                "ssh_exec",
                json!({"host":"fixture","command":"printf recovered"})
            ))["stdout"],
            "recovered"
        );
    } else {
        assert_eq!(after["result"]["structuredContent"]["stdout"], "recovered");
    }
    assert!(middle.accepted() > accepted);
    let before_reconnect = middle.accepted();
    batch3_value(rig.call(7, "ssh_connect", json!({"host":"fixture","reconnect":true})));
    assert!(middle.accepted() > before_reconnect);
}

#[test]
fn review_batch_targets_stay_frozen_after_waiting_for_human_approval() {
    let Some(mut rig) = Rig::new("review-batch-targets") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let path = rig.daemon.dir.join("hosts.json");
    let mut config: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    config["hosts"][0]["tags"] = json!(["batch"]);
    let mut second = config["hosts"][0].clone();
    second["name"] = json!("fixture2");
    second["tags"] = json!(["other"]);
    config["hosts"].as_array_mut().unwrap().push(second);
    std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
    rig.mcp.call(
        1,
        "ssh_exec_multi",
        json!({"hosts":[],"tags":["batch"],"strict_preflight":true,"command":NEEDS_APPROVAL}),
    );
    let approval = rig.pending_approval();
    let before = rig.proxy.accepted();
    config["hosts"][1]["tags"] = json!(["batch"]);
    std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
    assert!(rig
        .api(
            reqwest::Method::POST,
            &format!("/approvals/{}/approve", approval["id"].as_str().unwrap())
        )
        .status()
        .is_success());
    let finished = batch3_value(rig.mcp.next_response());
    assert_eq!(finished["total_hosts"], 1);
    assert_eq!(finished["results"][0]["host"], "fixture");
    assert_eq!(rig.proxy.accepted(), before + 1);
    let batch = batch3_value(rig.call(
        2,
        "ssh_task_start_multi",
        json!({"hosts":["fixture"],"command":"printf reserved","request_id":"stable-batch"}),
    ));
    let id = batch["results"][0]["task"]["task_id"].as_str().unwrap();
    assert_eq!(
        wait_task(&mut rig, id, Duration::from_secs(8))["status"],
        "succeeded"
    );
    let before = rig.proxy.accepted();
    let different=rig.call(3,"ssh_task_start_multi",json!({"hosts":["fixture","fixture2"],"command":"printf reserved","request_id":"stable-batch"}));
    assert_eq!(different["result"]["isError"], true);
    assert_eq!(rig.proxy.accepted(), before);
}

#[test]
#[cfg(unix)]
fn review_playbook_run_id_survives_mcp_loss_and_daemon_restart_without_replay() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("review-playbook-id") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("marker");
    let definition = json!({"name":"once","description":"test","steps":[format!("echo once >> '{}'; sleep 1",marker.display()),"printf end"]});
    batch3_value(rig.call(1, "ssh_playbook_save", json!({"definition":definition})));
    let id = uuid::Uuid::new_v4().to_string();
    let args = json!({"playbook":"once","host":"fixture","background":true,"run_id":id});
    let started = batch3_value(rig.call(2, "ssh_playbook_run", args.clone()));
    assert_eq!(started["run_id"], id);
    rig.mcp = McpSession::start(&rig.daemon);
    let duplicate = batch3_value(rig.call(3, "ssh_playbook_run", args.clone()));
    assert_eq!(duplicate["created"], false);
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let status = batch3_value(rig.call(4, "ssh_playbook_status", json!({"run_id":id})));
        if status["finished"] == true {
            assert_eq!(status["outcome"]["result"]["success"], true, "{status}");
            break;
        }
        assert!(Instant::now() < deadline, "{status}");
        std::thread::sleep(Duration::from_millis(30));
    }
    assert_eq!(std::fs::read(&marker).unwrap(), b"once\n");
    let sync_id = uuid::Uuid::new_v4().to_string();
    let sync_args = json!({"playbook":"once","host":"fixture","run_id":sync_id});
    rig.mcp.call(41, "ssh_playbook_run", sync_args.clone());
    let deadline = Instant::now() + Duration::from_secs(8);
    while std::fs::read(&marker).unwrap() != b"once\nonce\n" {
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(20));
    }
    // Disconnect before receiving the synchronous result. The next session
    // joins the existing daemon-owned run rather than executing its steps again.
    rig.mcp = McpSession::start(&rig.daemon);
    let result = batch3_value(rig.call(42, "ssh_playbook_run", sync_args));
    assert_eq!(result["run_id"], sync_id);
    assert_eq!(result["success"], true);
    let before = std::fs::read(&marker).unwrap();
    assert_eq!(before, b"once\nonce\n");
    let pid = rig.daemon.child.id() as i32;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGTERM) }, 0);
    assert!(rig.daemon.child.wait().unwrap().success());
    rig.daemon.child = TestDaemon::spawn(&rig.daemon.dir, &rig.daemon.addr);
    rig.daemon.wait_until_serving().unwrap();
    rig.mcp = McpSession::start(&rig.daemon);
    let replay = rig.call(5, "ssh_playbook_run", args);
    assert_eq!(error_code(&replay), "playbook_run_unavailable");
    assert_eq!(std::fs::read(&marker).unwrap(), before);
}

#[test]
#[cfg(unix)]
fn review_transfer_receipt_blocks_completed_replay_after_restart() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("review-transfer-id") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let source = dir.path().join("source");
    let dest = dir.path().join("dest");
    std::fs::write(&source, b"original").unwrap();
    let id = uuid::Uuid::new_v4().to_string();
    let body = json!({"action":"start","operation":"download","host":"fixture","path":source,"local_path":dest,"transfer_id":id});
    batch3_value(rig.call(1,"ssh_sftp_download",json!({"host":"fixture","remote_path":source,"local_path":dest,"transfer_id":id,"managed":true})));
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let result = batch3_value(rig.call(
            2,
            "ssh_transfer",
            json!({"action":"status","transfer_id":id}),
        ));
        if result["status"] != "running" {
            assert_eq!(result["status"], "succeeded", "{result}");
            break;
        }
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(30));
    }
    let pid = rig.daemon.child.id() as i32;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGTERM) }, 0);
    assert!(rig.daemon.child.wait().unwrap().success());
    rig.daemon.child = TestDaemon::spawn(&rig.daemon.dir, &rig.daemon.addr);
    rig.daemon.wait_until_serving().unwrap();
    rig.mcp = McpSession::start(&rig.daemon);
    let mut changed = body;
    changed["replace"] = json!(true);
    std::fs::write(&source, b"changed").unwrap();
    let replay = rig.call(3, "ssh_transfer", changed);
    assert_eq!(error_code(&replay), "work_result_unavailable");
    assert_eq!(std::fs::read(&dest).unwrap(), b"original");
}

#[test]
fn review_resume_rejects_changed_destination_even_with_same_size() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("review-destination") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let source = dir.path().join("source");
    let dest = dir.path().join("dest");
    std::fs::write(&source, vec![b'x'; 4 * 1024 * 1024]).unwrap();
    std::fs::write(&dest, b"AAAA").unwrap();
    rig.proxy.set_delay_ms(2);
    let result=batch3_value(rig.call(1,"ssh_transfer",json!({"action":"start","operation":"download","host":"fixture","path":source,"local_path":dest,"replace":true})));
    let id = result["transfer_id"].as_str().unwrap().to_owned();
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let status = batch3_value(rig.call(
            2,
            "ssh_transfer",
            json!({"action":"status","transfer_id":id}),
        ));
        if status["bytes"].as_u64().unwrap_or(0) > 0 && status["status"] == "running" {
            break;
        }
        assert!(
            Instant::now() < deadline && status["status"] == "running",
            "{status}"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
    batch3_value(rig.call(
        3,
        "ssh_transfer",
        json!({"action":"pause","transfer_id":id}),
    ));
    loop {
        let status = batch3_value(rig.call(
            4,
            "ssh_transfer",
            json!({"action":"status","transfer_id":id}),
        ));
        if status["status"] != "running" {
            assert_eq!(status["status"], "paused", "{status}");
            break;
        }
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(20));
    }
    std::fs::write(&dest, b"BBBB").unwrap();
    rig.proxy.set_delay_ms(0);
    batch3_value(rig.call(
        5,
        "ssh_transfer",
        json!({"action":"resume","transfer_id":id}),
    ));
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let status = batch3_value(rig.call(
            6,
            "ssh_transfer",
            json!({"action":"status","transfer_id":id}),
        ));
        if status["status"] != "running" {
            assert_eq!(status["status"], "failed", "{status}");
            assert!(
                status["error"]
                    .as_str()
                    .unwrap()
                    .contains("destination changed"),
                "{status}"
            );
            break;
        }
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(std::fs::read(&dest).unwrap(), b"BBBB");
}

#[test]
#[cfg(unix)]
fn review_forward_startup_approval_cannot_override_newer_manual_stop() {
    let Some(mut rig) = Rig::new("review-forward-startup") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let target = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = target.local_addr().unwrap().port();
    let saved=batch3_value(rig.call(1,"ssh_forward_control",json!({"action":"save","auto_start":true,"rule":{"host":"fixture","direction":"local","bind_port":0,"target_host":"127.0.0.1","target_port":port}})));
    let id = saved["rule"]["id"].as_str().unwrap().to_owned();
    let started = batch3_value(rig.call(
        2,
        "ssh_forward_control",
        json!({"action":"start","ids":[id]}),
    ));
    assert_eq!(started["results"][0]["result"]["ok"], true, "{started}");
    std::fs::write(
        rig.daemon.dir.join("approval_policies.toml"),
        r#"[[policies]]
name = "restart check"
hosts = ["fixture"]
command_pattern = "forward start *"
requires_approval = true
"#,
    )
    .unwrap();
    let pid = rig.daemon.child.id() as i32;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGTERM) }, 0);
    assert!(rig.daemon.child.wait().unwrap().success());
    rig.daemon.child = TestDaemon::spawn(&rig.daemon.dir, &rig.daemon.addr);
    rig.daemon.wait_until_serving().unwrap();
    rig.mcp = McpSession::start(&rig.daemon);
    let card = rig.pending_approval();
    let stopped = batch3_value(rig.call(
        3,
        "ssh_forward_control",
        json!({"action":"stop","ids":[id]}),
    ));
    assert_eq!(stopped["results"][0]["result"]["ok"], true, "{stopped}");
    let before = rig.proxy.accepted();
    assert!(rig
        .api(
            reqwest::Method::POST,
            &format!("/approvals/{}/approve", card["id"].as_str().unwrap())
        )
        .status()
        .is_success());
    std::thread::sleep(Duration::from_millis(500));
    let status = batch3_value(rig.call(4, "ssh_forward_control", json!({"action":"status"})));
    let rule = &status["result"][0];
    assert_eq!(rule["listening"], false);
    assert_eq!(rule["saved"]["desired_running"], false);
    assert_eq!(
        rig.proxy.accepted(),
        before,
        "obsolete startup must not authenticate"
    );
    batch3_value(rig.call(
        5,
        "ssh_forward_control",
        json!({"action":"remove","ids":[id]}),
    ));
}

#[test]
fn review_cli_exposes_third_batch_sftp_file_and_selection_operations() {
    use base64::Engine;
    use std::io::Write;
    use std::process::{Command, Stdio};
    if !batch3_loopback() {
        return;
    }
    let Some(rig) = Rig::new("review-cli-file") else {
        return;
    };
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("review.txt");
    std::fs::write(&path, "一\nsecond\nthird").unwrap();
    let cli = || {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_agent2ssh"));
        cmd.env("AGENT2SSH_CONFIG_DIR", &rig.daemon.dir)
            .env("AGENT2SSH_SECRETS_BACKEND", "memory");
        cmd
    };
    let path = path.to_str().unwrap();
    let tail = cli()
        .args(["sftp", "read", "fixture", path, "--tail-lines", "1"])
        .output()
        .unwrap();
    assert!(
        tail.status.success(),
        "{}",
        String::from_utf8_lossy(&tail.stderr)
    );
    let tail: Value = serde_json::from_slice(&tail.stdout).unwrap();
    assert_eq!(
        base64::engine::general_purpose::STANDARD
            .decode(tail["content_base64"].as_str().unwrap())
            .unwrap(),
        b"third"
    );
    let digest = cli()
        .args(["sftp", "file", "fixture", "checksum", path])
        .output()
        .unwrap();
    assert!(
        digest.status.success(),
        "{}",
        String::from_utf8_lossy(&digest.stderr)
    );
    let digest: Value = serde_json::from_slice(&digest.stdout).unwrap();
    let mut append = cli()
        .args([
            "sftp",
            "write",
            "fixture",
            path,
            "--append",
            "--expected-sha256",
            digest["sha256"].as_str().unwrap(),
            "--verify",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    append.stdin.take().unwrap().write_all(b"\nfourth").unwrap();
    let output = append.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let written: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(written["verified"], true);
    assert_eq!(
        std::fs::read_to_string(path).unwrap(),
        "一\nsecond\nthird\nfourth"
    );
}

#[test]
fn review_unused_static_playbook_approval_cannot_label_a_later_exec() {
    let Some(mut rig) = Rig::new("review-playbook-approval") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let second = "echo needs-approval-marker-second";
    let definition =
        json!({"name":"two-approvals","description":"test","steps":[NEEDS_APPROVAL,second]});
    batch3_value(rig.call(1, "ssh_playbook_save", json!({"definition":definition})));
    let before = rig.proxy.accepted();
    rig.mcp.call(
        2,
        "ssh_playbook_run",
        json!({"playbook":"two-approvals","host":"fixture"}),
    );
    let first = rig.pending_approval();
    assert!(rig
        .api(
            reqwest::Method::POST,
            &format!("/approvals/{}/approve", first["id"].as_str().unwrap())
        )
        .status()
        .is_success());
    let second = rig.pending_approval();
    assert_ne!(first["id"], second["id"]);
    assert!(rig
        .api(
            reqwest::Method::POST,
            &format!("/approvals/{}/reject", second["id"].as_str().unwrap())
        )
        .status()
        .is_success());
    let denied = rig.mcp.next_response();
    assert_eq!(denied["result"]["isError"], true, "{denied}");
    assert_eq!(rig.proxy.accepted(), before);
    std::fs::write(rig.daemon.dir.join("approval_policies.toml"), "").unwrap();
    batch3_value(rig.call(
        3,
        "ssh_exec",
        json!({"host":"fixture","command":NEEDS_APPROVAL}),
    ));
    let audit = batch3_value(rig.call(
        4,
        "ssh_audit",
        json!({"host":"fixture","search":"needs-approval-marker","limit":20}),
    ));
    let ran = audit["result"]
        .as_array()
        .unwrap()
        .iter()
        .find(|entry| entry["exit_code"] == 0)
        .unwrap();
    assert_eq!(ran["decision"], "auto_allowed", "{ran}");
}

#[test]
#[cfg(unix)]
fn batch4_sftp_mixed_results_are_ordered_budgeted_and_retry_safe() {
    use base64::Engine;
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("batch4-files") else {
        return;
    };
    std::fs::write(
        rig.daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .unwrap();
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("中文 batch");
    let file = dir.join("hello.txt");
    let renamed = dir.join("renamed.txt");
    let absent = tmp.path().join("missing");
    let id = uuid::Uuid::new_v4().to_string();
    let args = json!({"batch_id":id,"host":"fixture","max_read_bytes":5,"max_list_entries":2,"items":[
        {"id":"create","operation":"mkdir","path":dir},
        {"id":"missing","operation":"read","path":absent},
        {"id":"write","operation":"write","path":file,"content_base64":base64::engine::general_purpose::STANDARD.encode("abcdefgh")},
        {"id":"conflict","operation":"write","path":file,"content_base64":base64::engine::general_purpose::STANDARD.encode("overwrite")},
        {"id":"page","operation":"read","path":file,"max_bytes":100},
        {"id":"budget","operation":"read","path":file},
        {"id":"rename","operation":"rename","old_path":file,"new_path":renamed},
        {"id":"ls","operation":"ls","path":dir},
        {"id":"unknown","operation":"stat","host":"fixtuer","path":file},
        {"id":"malformed","operation":"rename","old_path":file},
        {"id":"wrong-host-type","operation":"rm","host":123,"path":renamed},
        {"id":"null-host","operation":"rm","host":null,"path":renamed},
        {"id":{"bad":true},"operation":"rm","path":renamed}
    ]});
    let result = batch3_value(rig.call(1, "ssh_sftp_batch", args.clone()));
    assert_eq!(result["finished"], true);
    assert_eq!(result["total"], 13);
    assert_eq!(result["completed"], 13);
    assert_eq!(result["successful"], 5, "{result}");
    assert_eq!(result["failed"], 8);
    let rows = result["results"].as_array().unwrap();
    for (index, row) in rows.iter().enumerate() {
        assert_eq!(row["index"], index);
    }
    assert_eq!(rows[1]["error"]["code"], "sftp_not_found");
    assert_eq!(rows[4]["result"]["next_offset"], 5);
    assert_eq!(rows[4]["result"]["truncated"], true);
    assert_eq!(rows[5]["error"]["code"], "batch_output_budget");
    assert_eq!(rows[8]["error"]["code"], "host_not_found");
    assert_eq!(
        rows[8]["error"]["details"]["host_suggestions"]["candidates"],
        json!(["fixture"])
    );
    for row in &rows[10..] {
        assert_eq!(row["error"]["code"], "invalid_arguments", "{row}");
    }
    assert!(rows[12]["id"].is_null());
    assert_eq!(std::fs::read(&renamed).unwrap(), b"abcdefgh");
    assert_eq!(result["read_bytes"], 5);
    let accepted = rig.proxy.accepted();
    rig.mcp = McpSession::start(&rig.daemon);
    assert_eq!(
        batch3_value(rig.call(2, "ssh_sftp_batch", json!({"batch_id":id}))),
        result
    );
    assert_eq!(
        batch3_value(rig.call(3, "ssh_sftp_batch", args.clone())),
        result
    );
    assert_eq!(rig.proxy.accepted(), accepted);
    let mut changed = args.clone();
    changed["items"][0]["path"] = json!("/tmp/another-dir");
    assert_eq!(
        error_code(&rig.call(4, "ssh_sftp_batch", changed)),
        "sftp_batch_conflict"
    );
    let audit = batch3_value(rig.call(5, "ssh_audit", json!({"search":id,"limit":30})));
    assert!(audit.to_string().contains("item_index=0"), "{audit}");
    let pid = rig.daemon.child.id() as i32;
    assert_eq!(unsafe { libc::kill(pid, libc::SIGTERM) }, 0);
    assert!(rig.daemon.child.wait().unwrap().success());
    rig.daemon.child = TestDaemon::spawn(&rig.daemon.dir, &rig.daemon.addr);
    rig.daemon.wait_until_serving().unwrap();
    rig.mcp = McpSession::start(&rig.daemon);
    let denied = rig.call(6, "ssh_sftp_batch", args);
    assert_eq!(error_code(&denied), "work_result_unavailable");
    assert_eq!(std::fs::read(renamed).unwrap(), b"abcdefgh");
}

#[test]
fn batch4_host_suggestions_use_bearer_and_remote_scope() {
    let Some(mut rig) = Rig::new("batch4-suggestions") else {
        return;
    };
    let path = rig.daemon.dir.join("hosts.json");
    let mut config: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    for alias in ["prod-web", "prod-wbe2", "backup"] {
        let mut host = config["hosts"][0].clone();
        host["name"] = json!(alias);
        host["tags"] = if alias == "prod-wbe2" {
            json!(["hidden"])
        } else {
            json!(["visible"])
        };
        config["hosts"].as_array_mut().unwrap().push(host);
    }
    std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
    std::fs::write(rig.daemon.dir.join("daemon_tokens.toml"),"[[tokens]]\ntoken = \"batch4-scoped\"\n[tokens.scope]\nallowed_hosts = [\"prod-wbe\",\"prod-web\",\"backup\"]\n").unwrap();
    let response = rig
        .daemon
        .client()
        .post(rig.daemon.url("/exec"))
        .bearer_auth("batch4-scoped")
        .json(&json!({"host":"prod-wbe","command":"uptime"}))
        .send()
        .unwrap();
    assert!(!response.status().is_success());
    let failure: Value = response.json().unwrap();
    assert_eq!(failure["code"], "host_not_found", "{failure}");
    assert_eq!(
        failure["details"]["host_suggestions"]["candidates"],
        json!(["prod-web"])
    );
    assert_eq!(failure["details"]["host_suggestions"]["visible_total"], 2);
    assert!(!failure.to_string().contains("prod-wbe2"));
    // The remote uses an admin bearer, yet the local remote alias scope
    // deliberately narrows its visible hosts. No unscoped server hints leak.
    let remotes=format!("[[remotes]]\nalias = \"narrow\"\nurl = \"http://{}\"\ntoken = \"{}\"\n[remotes.scope]\nallowed_hosts = [\"prod-wbe\",\"prod-web\",\"backup\"]\n",rig.daemon.addr,rig.daemon.token);
    std::fs::write(rig.daemon.dir.join("remotes.toml"), remotes).unwrap();
    let response = rig.call(
        2,
        "ssh_exec",
        json!({"host":"prod-wbe","command":"uptime","daemon_alias":"narrow"}),
    );
    assert_eq!(error_code(&response), "host_not_found");
    let value = &response["result"]["structuredContent"];
    assert_eq!(
        value["host_suggestions"]["candidates"],
        json!(["prod-web"]),
        "{response}"
    );
    assert_eq!(value["host_suggestions"]["visible_total"], 2);
    assert!(!response.to_string().contains("prod-wbe2"));

    let cli = std::process::Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env("AGENT2SSH_CONFIG_DIR", &rig.daemon.dir)
        .env("AGENT2SSH_SECRETS_BACKEND", "memory")
        .args(["--daemon", "narrow", "exec", "prod-wbe", "uptime", "--json"])
        .output()
        .unwrap();
    assert_eq!(cli.status.code(), Some(1));
    let result: Value = serde_json::from_slice(&cli.stdout)
        .unwrap_or_else(|error| panic!("{error}: {}", String::from_utf8_lossy(&cli.stderr)));
    assert_eq!(result["error"]["code"], "host_not_found");
    assert_eq!(
        result["error"]["host_suggestions"]["candidates"],
        json!(["prod-web"])
    );
    assert_eq!(result["error"]["host_suggestions"]["visible_total"], 2);
    assert!(!result.to_string().contains("prod-wbe2"));

    let proxy = rig
        .daemon
        .client()
        .post(rig.daemon.url("/daemons/narrow/exec"))
        .bearer_auth(&rig.daemon.token)
        .json(&json!({"host":"prod-wbe","command":"uptime"}))
        .send()
        .unwrap();
    assert!(!proxy.status().is_success());
    let result: Value = proxy.json().unwrap();
    assert_eq!(result["code"], "host_not_found", "{result}");
    assert_eq!(
        result["details"]["host_suggestions"]["candidates"],
        json!(["prod-web"])
    );
    assert_eq!(result["details"]["host_suggestions"]["visible_total"], 2);
    assert!(!result.to_string().contains("prod-wbe2"));

    // A configured tag scope discovers a missing host before command
    // dispatch. All surfaces must preserve the scoped error and make the
    // actual remote host lookup available to the caller.
    let remotes = format!("[[remotes]]\nalias = \"narrow\"\nurl = \"http://{}\"\ntoken = \"{}\"\n[remotes.scope]\nallowed_tags = [\"visible\"]\n", rig.daemon.addr, rig.daemon.token);
    std::fs::write(rig.daemon.dir.join("remotes.toml"), remotes).unwrap();
    let response = rig.call(
        3,
        "ssh_exec",
        json!({"host":"prod-wbe","command":"uptime","daemon_alias":"narrow"}),
    );
    assert_eq!(error_code(&response), "host_not_found", "{response}");
    let value = &response["result"]["structuredContent"];
    assert_eq!(value["host_suggestions"]["candidates"], json!(["prod-web"]));
    assert_eq!(value["host_suggestions"]["visible_total"], 2);
    assert!(!response.to_string().contains("prod-wbe2"));
    assert!(response.to_string().contains("daemon_alias"));
    let list = batch3_value(rig.call(4, "ssh_list_hosts", json!({"daemon_alias":"narrow"})));
    assert_eq!(list["result"].as_array().unwrap().len(), 2);
    assert!(!list.to_string().contains("prod-wbe2"));
    let selected = batch3_value(rig.call(
        5,
        "ssh_list_hosts",
        json!({"daemon_alias":"narrow","host":"prod-web"}),
    ));
    assert_eq!(selected["result"].as_array().unwrap().len(), 1);
    assert_eq!(selected["result"][0]["name"], "prod-web");
    let hidden = batch3_value(rig.call(
        6,
        "ssh_list_hosts",
        json!({"daemon_alias":"narrow","host":"prod-wbe2"}),
    ));
    assert_eq!(hidden["result"], json!([]));
    let scoped = batch3_value(rig.call(
        7,
        "ssh_list_hosts",
        json!({
            "daemon_alias":"narrow","group":"default","keyword":"PROD"
        }),
    ));
    assert_eq!(scoped["result"], selected["result"]);
    let network = batch3_value(rig.call(
        8,
        "ssh_list_hosts",
        json!({"daemon_alias":"narrow","ip":"127.0.0.0/8","keyword":"prod"}),
    ));
    assert_eq!(network["result"], selected["result"]);
    let hidden = batch3_value(rig.call(
        9,
        "ssh_list_hosts",
        json!({"daemon_alias":"narrow","ip":"127.0.0.1","host":"prod-wbe2"}),
    ));
    assert_eq!(hidden["result"], json!([]));
    let cli = std::process::Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env("AGENT2SSH_CONFIG_DIR", &rig.daemon.dir)
        .env("AGENT2SSH_SECRETS_BACKEND", "memory")
        .args(["--daemon", "narrow", "exec", "prod-wbe", "uptime", "--json"])
        .output()
        .unwrap();
    assert_eq!(cli.status.code(), Some(1));
    let result: Value = serde_json::from_slice(&cli.stdout).unwrap();
    assert_eq!(result["error"]["code"], "host_not_found");
    assert_eq!(result["error"]["host_suggestions"]["visible_total"], 2);
    let cli = std::process::Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env("AGENT2SSH_CONFIG_DIR", &rig.daemon.dir)
        .env("AGENT2SSH_SECRETS_BACKEND", "memory")
        .args(["--daemon", "narrow", "host", "list", "--json"])
        .output()
        .unwrap();
    assert!(cli.status.success());
    let result: Value = serde_json::from_slice(&cli.stdout).unwrap();
    assert_eq!(result.as_array().unwrap().len(), 2);
    assert!(!result.to_string().contains("prod-wbe2"));
    let proxy = rig
        .daemon
        .client()
        .post(rig.daemon.url("/daemons/narrow/exec"))
        .bearer_auth(&rig.daemon.token)
        .json(&json!({"host":"prod-wbe","command":"uptime"}))
        .send()
        .unwrap();
    let result: Value = proxy.json().unwrap();
    assert_eq!(result["code"], "host_not_found");
    assert_eq!(result["details"]["host_suggestions"]["visible_total"], 2);
    assert!(!result.to_string().contains("prod-wbe2"));
}

#[test]
#[cfg(unix)]
fn batch4_review_pending_approval_survives_client_disconnect_and_rejection_is_per_item() {
    if !batch3_loopback() {
        return;
    }
    let Some(mut rig) = Rig::new("batch4-review-reconnect") else {
        return;
    };
    let tmp = tempfile::tempdir().unwrap();
    let blocked = tmp.path().join("needs-approval-marker");
    let allowed = tmp.path().join("allowed");
    let id = uuid::Uuid::new_v4().to_string();
    let args = json!({"batch_id":id,"host":"fixture","items":[
        {"id":"ask","operation":"write","path":blocked,"content_base64":"YQ=="},
        {"id":"write","operation":"write","path":allowed,"content_base64":"YWJj"},
        {"id":"read","operation":"read","path":allowed,"max_bytes":null},
        {"id":"list","operation":"ls","path":tmp.path(),"limit":null}
    ]});
    rig.mcp.call(1, "ssh_sftp_batch", args.clone());
    let approval = rig.pending_approval();
    assert!(approval["command"]
        .as_str()
        .unwrap()
        .contains("needs-approval-marker"));
    assert!(!blocked.exists());
    let accepted = rig.proxy.accepted();
    rig.mcp = McpSession::start(&rig.daemon);
    let pending = batch3_value(rig.call(2, "ssh_sftp_batch", json!({"batch_id":id})));
    assert_eq!(pending["completed"], 0);
    assert_eq!(pending["finished"], false);
    rig.mcp.call(3, "ssh_sftp_batch", args);
    assert!(rig
        .api(
            reqwest::Method::POST,
            &format!("/approvals/{}/reject", approval["id"].as_str().unwrap())
        )
        .status()
        .is_success());
    let result = batch3_value(rig.mcp.next_response());
    assert_eq!(result["successful"], 3, "{result}");
    assert_eq!(result["failed"], 1);
    assert_eq!(result["results"][0]["error"]["code"], "approval_rejected");
    assert!(!blocked.exists());
    assert_eq!(std::fs::read(allowed).unwrap(), b"abc");
    assert_eq!(result["read_bytes"], 3);
    assert_eq!(result["list_entries"], 1);
    assert!(rig.proxy.accepted() > accepted);
    let accepted = rig.proxy.accepted();
    assert_eq!(
        batch3_value(rig.call(4, "ssh_sftp_batch", json!({"batch_id":id}))),
        result
    );
    assert_eq!(rig.proxy.accepted(), accepted);
}

/// Authentication alone and arbitrary output provide no attested login facts.
/// Use a normally saved alias so the service can check its durable profile.
#[test]
fn host_context_does_not_treat_an_ordinary_login_or_output_as_identity() {
    let Some(mut rig) = Rig::new("context-no-inference") else {
        return;
    };
    let target = target().unwrap();
    let name = "context-login";
    let saved = rig.api_with(
        reqwest::Method::PUT,
        "/hosts",
        Some(json!({
            "intent":"create","host":{"name":name,"host":"127.0.0.1","port":rig.proxy.port,
            "user":target.user,"key_path":target.key}
        })),
    );
    assert!(saved.status().is_success(), "{}", saved.text().unwrap());
    let info = |rig: &Rig| -> Value {
        rig.api_with(
            reqwest::Method::POST,
            "/host-context/get",
            Some(json!({"host":name})),
        )
        .json()
        .unwrap()
    };
    let initial = info(&rig);
    for field in ["identity", "sudo", "su"] {
        assert_eq!(initial["profile"][field], "unknown", "{initial}");
    }
    assert_eq!(rig.proxy.accepted(), 0);
    let connected = rig.call(1, "ssh_connect", json!({"host":name}));
    assert_eq!(
        connected["result"]["structuredContent"]["backend"], "daemon",
        "{connected}"
    );
    assert_eq!(info(&rig), initial);
    let response = rig.call(
        2,
        "ssh_exec",
        json!({"host":name,"command":"printf '0\\nroot\\n'","reason":"ordinary output fixture"}),
    );
    assert!(result_text(&response).contains("root"), "{response}");
    assert_eq!(info(&rig), initial);
    assert_eq!(rig.proxy.accepted(), 1);
    assert!(!rig.daemon.dir.join("host_context/profiles.json").exists());
}

#[test]
fn builtin_danger_approval_is_required_on_ssh_and_compare_before_dispatch() {
    let Some(mut rig) = Rig::new("builtin-danger") else {
        return;
    };
    // Harmless marker with a nonexistent fixture program in a branch
    // that cannot run, classified by its basename.
    let command = "false && mkfs.agent2ssh-fixture; echo confirmed-ssh";
    assert_eq!(
        agent2ssh::core::classify_risk(command),
        agent2ssh::types::RiskLevel::Blocked
    );
    let preview: Value = rig
        .api_with(
            reqwest::Method::POST,
            "/exec/preview",
            Some(exec_args(command)),
        )
        .json()
        .unwrap();
    assert_eq!(preview["overall_risk"], "blocked");
    assert_eq!(preview["targets"][0]["blocked"], false);
    assert_eq!(preview["requires_approval"], true);
    for (id, tool, args, decision) in [
        (
            1,
            "ssh_exec_compare",
            json!({"hosts":["fixture"],"command":command,"force":true}),
            "reject",
        ),
        (2, "ssh_exec", exec_args(command), "approve"),
        (
            3,
            "ssh_exec_multi",
            json!({"hosts":["fixture"],"command":command}),
            "approve",
        ),
    ] {
        rig.mcp.call(id, tool, args);
        let card = rig.pending_approval();
        assert_eq!(card["command"], command);
        assert_eq!(card["risk_level"], "blocked");
        let route = format!("/approvals/{}/{}", card["id"].as_str().unwrap(), decision);
        rig.api(reqwest::Method::POST, &route)
            .error_for_status()
            .unwrap();
        let response = rig.mcp.next_response();
        if decision == "reject" {
            assert_eq!(error_code(&response), "approval_rejected");
        } else {
            assert!(response["result"].get("isError").is_none(), "{response}");
            assert!(
                response.to_string().contains("confirmed-ssh\\n"),
                "{response}"
            );
        }
    }
}
