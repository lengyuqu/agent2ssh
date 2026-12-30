#![cfg(feature = "daemon")]

//! End-to-end tests for the daemon's `/resident-sessions` routes, driving the
//! real daemon binary over HTTP.
//!
//! `daemon_integration.rs` runs a *mirrored* router, so the resident-session
//! wiring was only covered by source-level checks there. This file closes that
//! gap the same way `daemon_local_exec_e2e.rs` closes it for `/local-exec`: it
//! spawns `agent2ssh-daemon`, waits for `/health`, and drives the routes the
//! way a client would.
//!
//! The default environment (`local`) is a shell reading stdin on any host, so
//! nothing here needs Windows — this suite runs on macOS and Linux too.
//!
//! Every test gets its own daemon, config directory and port, and passes the
//! environment to the child rather than mutating its own, so these run in
//! parallel safely.

use std::net::TcpListener;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use agent2ssh::store::CONFIG_DIR_ENV;

#[cfg(windows)]
mod common;

/// How long the daemon is given to answer `/health` before the test gives up.
const STARTUP_BUDGET: Duration = Duration::from_secs(30);

/// A daemon process under test, torn down with its directory on drop.
struct TestDaemon {
    child: Child,
    dir: PathBuf,
    addr: String,
    token: String,
}

impl TestDaemon {
    fn start(label: &str) -> Self {
        Self::start_with_scopes(label, "")
    }

    fn start_with_scopes(label: &str, scoped_tokens: &str) -> Self {
        Self::start_with_address(label, scoped_tokens, free_loopback_addr())
    }

    fn start_with_address(label: &str, scoped_tokens: &str, addr: String) -> Self {
        let _ = label;
        #[cfg(target_os = "macos")]
        let root = PathBuf::from("/tmp");
        #[cfg(not(target_os = "macos"))]
        let root = std::env::temp_dir();
        let dir = tempfile::Builder::new()
            .prefix("a2sr-")
            .tempdir_in(root)
            .expect("create the throwaway config dir")
            .keep();

        // Written before the daemon starts: the loader keeps an existing
        // non-empty token, so the test knows it without racing the daemon.
        let token = format!("resident-e2e-token-{}", std::process::id());
        std::fs::write(dir.join("daemon.token"), &token).expect("seed daemon.token");
        if !scoped_tokens.is_empty() {
            std::fs::write(dir.join("daemon_tokens.toml"), scoped_tokens)
                .expect("seed isolated scoped-token configuration");
        }

        let child = Self::spawn(&dir, &addr);
        let mut daemon = Self {
            child,
            dir,
            addr,
            token,
        };
        for attempt in 0..5 {
            match daemon.wait_until_serving() {
                Ok(()) => return daemon,
                Err((true, detail)) if attempt < 4 => {
                    eprintln!("retrying daemon after port collision: {detail}");
                    daemon.addr = free_loopback_addr();
                    daemon.child = Self::spawn(&daemon.dir, &daemon.addr);
                }
                Err((_, detail)) => panic!("{detail}"),
            }
        }
        unreachable!()
    }

    fn spawn(dir: &std::path::Path, addr: &str) -> Child {
        let mut spawn = Command::new(env!("CARGO_BIN_EXE_agent2ssh-daemon"));
        spawn
            .env(CONFIG_DIR_ENV, &dir)
            .env("AGENT2SSH_DAEMON_ADDR", addr)
            .env("AGENT2SSH_LOG", "warn");

        // This suite asserts POSIX shell semantics (`export VAR=...`,
        // `echo $VAR`, `$?` exit codes). On Windows the default `local`
        // environment is PowerShell, where `export` is not a command and a
        // cmdlet-only command has no `$LASTEXITCODE` — those assertions can
        // never hold. Pin the daemon's default shell to an installed POSIX
        // shell (Git Bash) so the suite verifies the same contract on every
        // host; without one the suite still runs and reports the gap.
        #[cfg(windows)]
        {
            if let Some(posix) = agent2ssh::shell_list::list_shells()
                .into_iter()
                .find(|shell| shell.family == agent2ssh::shell_list::ShellFamily::Posix)
            {
                spawn.env(agent2ssh::local_exec::SHELL_ENV, &posix.path);
            }
        }

        let stderr =
            std::fs::File::create(dir.join("daemon.stderr")).expect("create daemon stderr log");
        spawn
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::from(stderr))
            .spawn()
            .expect("spawn agent2ssh-daemon")
    }

    fn url(&self, path: &str) -> String {
        format!("http://{}{}", self.addr, path)
    }

    fn client(&self) -> reqwest::blocking::Client {
        reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(60))
            .build()
            .expect("build the http client")
    }

    /// Block until `/health` answers — no token needed, so this cannot
    /// accidentally pass on a 401.
    fn wait_until_serving(&mut self) -> Result<(), (bool, String)> {
        let probe = reqwest::blocking::Client::builder()
            .timeout(Duration::from_millis(500))
            .build()
            .expect("build the probe client");
        let deadline = Instant::now() + STARTUP_BUDGET;
        while Instant::now() < deadline {
            if let Ok(response) = probe.get(self.url("/health")).send() {
                if response.status().is_success() {
                    if let Ok(body) = response.json::<serde_json::Value>() {
                        if body["pid"].as_u64() == Some(u64::from(self.child.id())) {
                            return Ok(());
                        }
                    }
                }
            }
            if let Some(status) = self.child.try_wait().expect("check daemon process") {
                let stderr =
                    std::fs::read_to_string(self.dir.join("daemon.stderr")).unwrap_or_default();
                // These OS codes are EADDRINUSE on Linux, macOS and Windows.
                // Never retry an unrelated crash or a startup timeout.
                let collision = ["os error 48", "os error 98", "os error 10048"]
                    .iter()
                    .any(|code| stderr.contains(code))
                    && !stderr.contains("private daemon socket");
                return Err((
                    collision,
                    format!(
                        "daemon exited before health check at {}: {status}; stderr: {stderr}",
                        self.addr
                    ),
                ));
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        Err((false, format!("daemon did not answer /health at {} within {STARTUP_BUDGET:?}; child: {:?}; stderr: {}", self.addr,
            self.child.try_wait(), std::fs::read_to_string(self.dir.join("daemon.stderr")).unwrap_or_default())))
    }

    fn get(&self, path: &str) -> reqwest::blocking::Response {
        self.get_with_token(path, &self.token)
    }

    fn get_with_token(&self, path: &str, token: &str) -> reqwest::blocking::Response {
        self.client()
            .get(self.url(path))
            .bearer_auth(token)
            .send()
            .expect("GET {path}")
    }

    fn post(&self, path: &str, body: serde_json::Value) -> reqwest::blocking::Response {
        self.client()
            .post(self.url(path))
            .bearer_auth(&self.token)
            .json(&body)
            .send()
            .expect("POST {path}")
    }

    fn delete(&self, path: &str) -> reqwest::blocking::Response {
        self.delete_with_token(path, &self.token)
    }

    fn delete_with_token(&self, path: &str, token: &str) -> reqwest::blocking::Response {
        self.client()
            .delete(self.url(path))
            .bearer_auth(token)
            .send()
            .expect("DELETE {path}")
    }

    /// Open a resident session in the default `local` shell environment and
    /// assert the essentials every other test relies on.
    fn open_default_session(&self, label: &str) -> serde_json::Value {
        let response = self.post(
            "/resident-sessions",
            serde_json::json!({ "host": "local", "force": true }),
        );
        let status = response.status();
        let body: serde_json::Value = response.json().unwrap_or_else(|error| {
            panic!("{label}: expected a ResidentSessionInfo body, got {error} and status {status}")
        });
        assert_eq!(status, 200, "{label}: {body}");
        assert!(
            body["id"].as_str().is_some(),
            "{label}: the open response must carry the session id: {body}"
        );
        assert_eq!(body["host"], "local", "{label}: {body}");
        body
    }
}

impl Drop for TestDaemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// A port nothing is listening on.
///
/// The daemon binds after this listener is released, so the address can be
/// claimed in between. Startup retries only an observed address-in-use error.
fn free_loopback_addr() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind an ephemeral port");
    let addr = listener.local_addr().expect("read the bound port");
    drop(listener);
    addr.to_string()
}

fn body_text(response: reqwest::blocking::Response) -> String {
    let status = response.status();
    let text = response.text().unwrap_or_default();
    format!("status={status} body={text}")
}

#[test]
fn startup_retries_when_the_selected_port_is_already_bound() {
    let occupied = TcpListener::bind("127.0.0.1:0").expect("bind occupied port");
    let addr = occupied.local_addr().unwrap().to_string();
    let daemon = TestDaemon::start_with_address("occupied-port", "", addr.clone());
    assert_ne!(daemon.addr, addr);
}

#[test]
fn resident_session_lifecycle_runs_exec_list_and_close() {
    let daemon = TestDaemon::start("lifecycle");
    let session = daemon.open_default_session("open");
    let id = session["id"].as_str().expect("session id").to_string();

    // exec: one command, echoed back as a full ExecResult keyed on the
    // session's own host id.
    let response = daemon.post(
        &format!("/resident-sessions/{id}/exec"),
        serde_json::json!({ "command": "echo resident-e2e-marker", "force": true }),
    );
    let status = response.status();
    let result: serde_json::Value = response.json().unwrap_or_else(|error| {
        panic!("expected an ExecResult body, got {error} and status {status}")
    });
    assert_eq!(status, 200, "exec: {result}");
    assert_eq!(result["host"], "local", "exec: {result}");
    assert_eq!(result["exit_code"], 0, "exec: {result}");
    assert_eq!(result["command_status"], "succeeded", "exec: {result}");
    assert_eq!(
        result["command_status_source"], "shell_exit_code",
        "exec: {result}"
    );
    assert!(
        result["stdout"]
            .as_str()
            .unwrap_or_default()
            .contains("resident-e2e-marker"),
        "exec stdout was {:?}",
        result["stdout"]
    );

    // list: the open session must be visible with its own id.
    let listed = daemon.get("/resident-sessions");
    assert_eq!(listed.status(), 200, "{}", body_text(listed));
    // (re-issue as JSON — status already asserted)
    let listed: serde_json::Value = daemon.get("/resident-sessions").json().unwrap();
    let found = listed
        .as_array()
        .expect("the list response is an array")
        .iter()
        .any(|entry| entry["id"] == serde_json::Value::String(id.clone()));
    assert!(found, "the open session was not listed: {listed}");

    // close: the delete route answers, and the session is then gone.
    let closed = daemon.delete(&format!("/resident-sessions/{id}"));
    assert_eq!(closed.status(), 200, "{}", body_text(closed));
    let after = daemon.post(
        &format!("/resident-sessions/{id}/exec"),
        serde_json::json!({ "command": "echo again", "force": true }),
    );
    assert_eq!(after.status(), 400, "{}", body_text(after));
    let body = after.text().unwrap_or_default();
    assert!(
        body.contains("unknown resident session"),
        "expected the unknown-session refusal, got {body}"
    );
}

#[cfg(windows)]
#[test]
fn resident_powershell_status_crosses_real_daemon_cli_and_mcp() {
    use common::daemon::{McpSession, TestDaemon};
    use serde_json::{json, Value};

    let daemon = TestDaemon::start("resident command status");
    let health: Value = daemon
        .client()
        .get(daemon.url("/health"))
        .send()
        .unwrap()
        .json()
        .unwrap();
    assert!(health["capabilities"]
        .as_array()
        .unwrap()
        .iter()
        .any(|cap| cap == "resident.command_status"));

    let cli = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
            .env(CONFIG_DIR_ENV, &daemon.dir)
            .env("AGENT2SSH_DAEMON_ADDR", &daemon.addr)
            .env("AGENT2SSH_QUIET", "1")
            .arg("resident")
            .args(args)
            .output()
            .expect("run the real CLI")
    };
    let opened = cli(&["open", "--host", "local:pwsh", "--force", "--json"]);
    assert!(
        opened.status.success(),
        "{}",
        String::from_utf8_lossy(&opened.stderr)
    );
    let opened: Value = serde_json::from_slice(&opened.stdout).unwrap();
    let id = opened["id"].as_str().unwrap();

    let result = cli(&["exec", id, "Write-Error cli-failed", "--force", "--json"]);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let result: Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(result["exit_code"], Value::Null);
    assert_eq!(result["command_status"], "failed");
    assert_eq!(result["command_status_source"], "powershell_last_statement");
    assert!(result["stdout"].as_str().unwrap().contains("cli-failed"));
    assert_eq!(result["stderr"], "");

    let mixed = cli(&["exec", id, "cmd /c exit 7; Write-Output cli-ok", "--force"]);
    assert_eq!(mixed.status.code(), Some(1), "preserve CLI exit convention");
    assert_eq!(String::from_utf8_lossy(&mixed.stdout).trim(), "cli-ok");
    let text = String::from_utf8_lossy(&mixed.stderr);
    assert!(text.contains("command_status: succeeded"), "{text}");
    assert!(text.contains("exit_code: 7"), "{text}");

    let mut mcp = McpSession::start(&daemon);
    mcp.call(
        1,
        "resident_session_exec",
        json!({"session_id": id, "command": "Write-Error mcp-failed", "force": true}),
    );
    let reply = mcp.next_response();
    assert!(
        reply.get("error").is_none() && reply["result"].get("isError").is_none(),
        "{reply}"
    );
    let result = &reply["result"]["structuredContent"];
    assert_eq!(result["command_status"], "failed", "{reply}");
    assert_eq!(
        result["command_status_source"], "powershell_last_statement",
        "{reply}"
    );
    assert_eq!(result["exit_code"], Value::Null, "{reply}");
    let text = reply["result"]["content"][0]["text"].as_str().unwrap();
    assert!(
        text.contains("command_status: failed")
            && text.contains("[merged output]")
            && text.contains("mcp-failed"),
        "{text}"
    );

    mcp.call(
        2,
        "resident_session_exec",
        json!({"session_id": id, "command": "exit 3", "force": true}),
    );
    let reply = mcp.next_response();
    assert_eq!(reply["result"]["isError"], true, "{reply}");
    assert!(
        reply["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("shell exited with code 3"),
        "{reply}"
    );
    let closed = cli(&["close", id]);
    assert!(
        closed.status.success(),
        "{}",
        String::from_utf8_lossy(&closed.stderr)
    );
}

#[test]
fn resident_session_shell_state_persists_across_commands() {
    let daemon = TestDaemon::start("state");
    let session = daemon.open_default_session("state");
    let id = session["id"].as_str().expect("session id").to_string();

    let export = daemon.post(
        &format!("/resident-sessions/{id}/exec"),
        serde_json::json!({ "command": "export RESIDENT_E2E_VAR=hello-state", "force": true }),
    );
    assert_eq!(export.status(), 200, "{}", body_text(export));

    let read = daemon.post(
        &format!("/resident-sessions/{id}/exec"),
        serde_json::json!({ "command": "echo $RESIDENT_E2E_VAR", "force": true }),
    );
    let status = read.status();
    let result: serde_json::Value = read
        .json()
        .unwrap_or_else(|error| panic!("expected an ExecResult, got {error} and status {status}"));
    assert_eq!(
        result["stdout"].as_str().unwrap_or_default().trim(),
        "hello-state",
        "the exported variable did not survive into the next command: {result}"
    );

    daemon.delete(&format!("/resident-sessions/{id}"));
}

#[test]
fn resident_session_read_reports_detached_output() {
    let daemon = TestDaemon::start("collect");
    let session = daemon.open_default_session("collect");
    let id = session["id"].as_str().expect("session id").to_string();

    // Start-then-collect: the command is backgrounded inside the shell, so the
    // exec's sentinel arrives immediately and the detached job keeps writing
    // into the session buffer after the POST has returned.
    let start = daemon.post(
        &format!("/resident-sessions/{id}/exec"),
        serde_json::json!({
            "command": "(sleep 1; echo collect-me-marker) &",
            "force": true,
        }),
    );
    assert_eq!(start.status(), 200, "{}", body_text(start));

    // The read route must surface the detached job's output from the session's
    // own buffer — no second capture path exists, so a retry loop absorbs the
    // one-second sleep rather than asserting on a race.
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut collected = false;
    while Instant::now() < deadline {
        let response = daemon.get(&format!("/resident-sessions/{id}"));
        assert_eq!(response.status(), 200, "{}", body_text(response));
        let detail: serde_json::Value = response.json().unwrap();
        assert_eq!(detail["host"], "local", "read: {detail}");
        if detail["output"]
            .as_str()
            .unwrap_or_default()
            .contains("collect-me-marker")
        {
            collected = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    assert!(
        collected,
        "the read endpoint never surfaced the detached command's output"
    );

    daemon.delete(&format!("/resident-sessions/{id}"));
}

#[test]
fn resident_session_open_rejects_a_non_local_host() {
    let daemon = TestDaemon::start("host-guard");

    let response = daemon.post(
        "/resident-sessions",
        serde_json::json!({ "host": "prod-db", "force": true }),
    );
    assert_eq!(response.status(), 400, "{}", body_text(response));
    let body = response.text().unwrap_or_default();
    assert!(
        body.contains("require host"),
        "expected the reserved-host guard to reject this, got {body}"
    );
}

#[test]
fn resident_session_routes_are_behind_the_auth_middleware() {
    let daemon = TestDaemon::start("auth");

    let response = daemon
        .client()
        .post(daemon.url("/resident-sessions"))
        .json(&serde_json::json!({ "host": "local", "force": true }))
        .send()
        .expect("POST /resident-sessions without a token");
    assert_eq!(response.status(), 401, "{}", body_text(response));

    let read = daemon
        .client()
        .get(daemon.url("/resident-sessions/00000000-0000-0000-0000-000000000000"))
        .send()
        .expect("GET /resident-sessions/{id} without a token");
    assert_eq!(read.status(), 401, "{}", body_text(read));
}

#[test]
fn resident_session_read_rejects_an_unknown_session() {
    let daemon = TestDaemon::start("unknown");

    let response = daemon.get("/resident-sessions/00000000-0000-0000-0000-000000000000");
    assert_eq!(response.status(), 400, "{}", body_text(response));
    let body = response.text().unwrap_or_default();
    assert!(
        body.contains("unknown resident session"),
        "expected the unknown-session refusal, got {body}"
    );
}

// Synthetic tokens are accepted only by each test's temporary daemon. The
// local session has no tags, so a tag-only scope must also hide/refuse it.
const RESIDENT_SCOPED_TOKENS: &str = r#"
[[tokens]]
token = "resident-test-other-host"
[tokens.scope]
allowed_hosts = ["other-host"]

[[tokens]]
token = "resident-test-other-tag"
[tokens.scope]
allowed_tags = ["production"]

[[tokens]]
token = "resident-test-local"
[tokens.scope]
allowed_hosts = ["local"]

[[tokens]]
token = "resident-test-reader"
[tokens.scope]
allowed_hosts = ["local"]
allowed_commands = ["resident-session read"]

[[tokens]]
token = "resident-test-closer"
[tokens.scope]
allowed_hosts = ["local"]
allowed_commands = ["resident-session close"]

[[tokens]]
token = "resident-test-denied-actions"
[tokens.scope]
allowed_hosts = ["local"]
allowed_commands = ["resident-session *"]
denied_commands = ["resident-session read", "resident-session close"]
"#;

fn assert_scope_denied(response: reqwest::blocking::Response, reason: &str) {
    let status = response.status();
    let body = response.text().expect("read scope refusal");
    assert_eq!(status, 403, "expected scoped refusal: {body}");
    assert!(body.contains(reason), "expected {reason:?}, got {body}");
}

#[test]
fn resident_session_observation_and_close_enforce_host_and_tag_scopes() {
    let daemon = TestDaemon::start_with_scopes("host-scope", RESIDENT_SCOPED_TOKENS);
    let session = daemon.open_default_session("host-scope");
    let id = session["id"].as_str().expect("session id");
    let path = format!("/resident-sessions/{id}");

    for (token, reason) in [
        ("resident-test-other-host", "not in the allowed hosts list"),
        ("resident-test-other-tag", "no tags matching allowed tags"),
    ] {
        let listed = daemon.get_with_token("/resident-sessions", token);
        assert_eq!(listed.status(), 200, "{}", body_text(listed));
        let listed: serde_json::Value = listed.json().expect("read scoped session list");
        assert_eq!(listed, serde_json::json!([]));
        assert_scope_denied(daemon.get_with_token(&path, token), reason);
        assert_scope_denied(daemon.delete_with_token(&path, token), reason);
    }

    // A rejected close must leave the original session present and usable.
    let read = daemon.get_with_token(&path, "resident-test-local");
    assert_eq!(read.status(), 200, "{}", body_text(read));
    let detail: serde_json::Value = read.json().expect("read allowed session");
    assert_eq!(detail["id"], id);
    assert_eq!(detail["dead"], false);
    let listed: serde_json::Value = daemon
        .get_with_token("/resident-sessions", "resident-test-local")
        .json()
        .expect("read allowed list");
    assert_eq!(listed.as_array().expect("session list").len(), 1);
    assert_eq!(listed[0]["id"], id);
    let exec = daemon.post(
        &format!("{path}/exec"),
        serde_json::json!({ "command": "echo scope-positive-control", "force": true }),
    );
    assert_eq!(exec.status(), 200, "{}", body_text(exec));
    let result: serde_json::Value = exec.json().expect("read positive-control command");
    assert_eq!(result["exit_code"], 0);
    assert!(result["stdout"]
        .as_str()
        .unwrap_or_default()
        .contains("scope-positive-control"));

    let closed = daemon.delete_with_token(&path, "resident-test-local");
    assert_eq!(closed.status(), 200, "{}", body_text(closed));
}

#[test]
fn resident_session_read_and_close_enforce_action_scopes() {
    let daemon = TestDaemon::start_with_scopes("action-scope", RESIDENT_SCOPED_TOKENS);
    let session = daemon.open_default_session("action-scope");
    let id = session["id"].as_str().expect("session id");
    let path = format!("/resident-sessions/{id}");

    let read = daemon.get_with_token(&path, "resident-test-reader");
    assert_eq!(read.status(), 200, "{}", body_text(read));
    assert_scope_denied(
        daemon.delete_with_token(&path, "resident-test-reader"),
        "command 'resident-session close' does not match any allowed command pattern",
    );
    assert_scope_denied(
        daemon.get_with_token(&path, "resident-test-closer"),
        "command 'resident-session read' does not match any allowed command pattern",
    );
    for (response, command) in [
        (
            daemon.get_with_token(&path, "resident-test-denied-actions"),
            "read",
        ),
        (
            daemon.delete_with_token(&path, "resident-test-denied-actions"),
            "close",
        ),
    ] {
        assert_scope_denied(
            response,
            &format!("command 'resident-session {command}' is denied by pattern"),
        );
    }

    // Listing is observation scoped by host/tags; it has no command to run.
    let listed: serde_json::Value = daemon
        .get_with_token("/resident-sessions", "resident-test-reader")
        .json()
        .expect("list visible sessions with a read-only token");
    assert_eq!(listed[0]["id"], id);
    let closed = daemon.delete_with_token(&path, "resident-test-closer");
    assert_eq!(closed.status(), 200, "{}", body_text(closed));
    let after = daemon.get(&path);
    assert_eq!(after.status(), 400, "{}", body_text(after));
    assert!(after
        .text()
        .unwrap_or_default()
        .contains("unknown resident session"));
}

#[test]
fn resident_session_close_respects_the_gate_while_reads_remain_available() {
    let daemon = TestDaemon::start("close-gate");
    let session = daemon.open_default_session("close-gate");
    let id = session["id"].as_str().expect("session id");
    let path = format!("/resident-sessions/{id}");
    let paused = daemon.post("/gate/pause", serde_json::json!({}));
    assert_eq!(paused.status(), 200, "{}", body_text(paused));

    let close = daemon.delete(&path);
    assert_eq!(close.status(), 423, "{}", body_text(close));
    assert!(close
        .text()
        .unwrap_or_default()
        .contains("execution gate paused"));
    let read = daemon.get(&path);
    assert_eq!(read.status(), 200, "{}", body_text(read));
    let detail: serde_json::Value = read.json().expect("read while paused");
    assert_eq!(detail["dead"], false);
    let listed: serde_json::Value = daemon
        .get("/resident-sessions")
        .json()
        .expect("list while paused");
    assert_eq!(listed[0]["id"], id);

    let resumed = daemon.post("/gate/resume", serde_json::json!({}));
    assert_eq!(resumed.status(), 200, "{}", body_text(resumed));
    let close = daemon.delete(&path);
    assert_eq!(close.status(), 200, "{}", body_text(close));
}

#[test]
fn resident_session_open_and_exec_respect_the_gate() {
    // The close path is covered above; open and exec go through the same
    // `preflight_guarded_request`, so a paused gate must refuse them too. Only
    // reads are supposed to stay available, and a refactor that dropped the
    // preflight from either handler would leave `delete` still answering 423 —
    // the suite would stay green while `open` spawned a shell into a paused
    // gate. That is exactly the shape of gap this asserts against.
    let daemon = TestDaemon::start("open-exec-gate");
    let session = daemon.open_default_session("open-exec-gate");
    let id = session["id"].as_str().expect("session id");
    let exec_path = format!("/resident-sessions/{id}/exec");

    let paused = daemon.post("/gate/pause", serde_json::json!({}));
    assert_eq!(paused.status(), 200, "{}", body_text(paused));

    let open = daemon.post(
        "/resident-sessions",
        serde_json::json!({ "host": "local", "force": true }),
    );
    assert_eq!(open.status(), 423, "{}", body_text(open));
    assert!(open
        .text()
        .unwrap_or_default()
        .contains("execution gate paused"));

    let exec = daemon.post(
        &exec_path,
        serde_json::json!({ "command": "echo gate-should-refuse", "force": true }),
    );
    assert_eq!(exec.status(), 423, "{}", body_text(exec));
    assert!(exec
        .text()
        .unwrap_or_default()
        .contains("execution gate paused"));

    let resumed = daemon.post("/gate/resume", serde_json::json!({}));
    assert_eq!(resumed.status(), 200, "{}", body_text(resumed));
    let close = daemon.delete(&format!("/resident-sessions/{id}"));
    assert_eq!(close.status(), 200, "{}", body_text(close));
}

#[test]
fn resident_session_close_waits_for_approval_before_killing_the_shell() {
    let daemon = TestDaemon::start("close-approval");
    let session = daemon.open_default_session("close-approval");
    let id = session["id"].as_str().expect("session id");
    let path = format!("/resident-sessions/{id}");
    let policy = daemon
        .client()
        .put(daemon.url("/approval/policies"))
        .bearer_auth(&daemon.token)
        .json(&serde_json::json!([{
            "name": "approve-resident-close",
            "hosts": ["local"],
            "command_pattern": "resident-session close",
            "requires_approval": true,
            "ttl_secs": 20,
        }]))
        .send()
        .expect("configure an isolated close approval policy");
    assert_eq!(policy.status(), 200, "{}", body_text(policy));

    // First reject, then approve. Each request must remain pending while the
    // session is still alive; rejection must leave it usable for another try.
    for approved in [false, true] {
        std::thread::scope(|scope| {
            let close = scope.spawn(|| daemon.delete(&path));
            let deadline = Instant::now() + Duration::from_secs(10);
            let approval_id = loop {
                let response = daemon.get("/approvals");
                assert_eq!(response.status(), 200, "{}", body_text(response));
                let pending: serde_json::Value = response.json().expect("read approvals");
                if let Some(request) =
                    pending
                        .as_array()
                        .expect("approval list")
                        .iter()
                        .find(|request| {
                            request["host"] == "local"
                                && request["command"] == "resident-session close"
                                && request["status"] == "pending"
                        })
                {
                    break request["id"].as_str().expect("approval id").to_string();
                }
                assert!(Instant::now() < deadline, "close never requested approval");
                std::thread::sleep(Duration::from_millis(100));
            };
            let read = daemon.get(&path);
            assert_eq!(read.status(), 200, "{}", body_text(read));
            let detail: serde_json::Value = read.json().expect("read before approval");
            assert_eq!(detail["dead"], false);
            assert!(!close.is_finished(), "close completed before approval");

            let action = if approved { "approve" } else { "reject" };
            let decision = daemon.post(
                &format!("/approvals/{approval_id}/{action}"),
                serde_json::json!({}),
            );
            assert_eq!(decision.status(), 200, "{}", body_text(decision));
            let close = close.join().expect("close worker finished");
            if approved {
                assert_eq!(close.status(), 200, "{}", body_text(close));
            } else {
                assert_scope_denied(close, "command rejected by approver");
                let read = daemon.get(&path);
                assert_eq!(read.status(), 200, "{}", body_text(read));
            }
        });
    }

    let after = daemon.get(&path);
    assert_eq!(after.status(), 400, "{}", body_text(after));
    assert!(after
        .text()
        .unwrap_or_default()
        .contains("unknown resident session"));
}
