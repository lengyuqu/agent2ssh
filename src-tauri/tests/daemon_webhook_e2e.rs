#![cfg(feature = "daemon")]

//! Real `agent2ssh-daemon` end-to-end tests for the shared Webhook P3 contract
//! (`POST /webhook/test`, `GET /webhook/status`, revision-guarded config
//! views, `/health` capabilities). Every test drives the actual daemon binary
//! over HTTP against a loopback-only receiver; nothing here talks to a real
//! user Webhook target.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

const CONFIG_DIR_ENV: &str = "AGENT2SSH_CONFIG_DIR";
const DAEMON_BINARY: &str = env!("CARGO_BIN_EXE_agent2ssh-daemon");

mod common;

// ── Real daemon harness ─────────────────────────────────────────────────────

struct Daemon {
    child: Child,
    root: PathBuf,
    dir: PathBuf,
    addr: String,
    token: String,
}

impl Daemon {
    fn start(label: &str) -> Self {
        Self::start_with_env(label, Vec::new())
    }

    fn start_with_env(label: &str, extra_env: Vec<(String, String)>) -> Self {
        // The macOS daemon publishes an authenticated Unix socket in its
        // config directory; the system TMPDIR can exceed sockaddr_un limits.
        #[cfg(target_os = "macos")]
        let temp_root = PathBuf::from("/tmp");
        #[cfg(not(target_os = "macos"))]
        let temp_root = std::env::temp_dir();
        let root = tempfile::Builder::new()
            .prefix(&format!("a2s-webhook-{label}-"))
            .tempdir_in(temp_root)
            .expect("create temp root")
            .keep();
        let dir = root.join("config");
        std::fs::create_dir_all(&dir).expect("create config dir");
        let token = format!("webhook-e2e-token-{label}-{}", std::process::id());
        std::fs::write(dir.join("daemon.token"), &token).expect("seed daemon.token");
        let addr = free_loopback_addr();
        let child = spawn_daemon(&dir, &addr, &extra_env);
        let mut daemon = Self {
            child,
            root,
            dir,
            addr,
            token,
        };
        daemon.wait_until_serving().expect("daemon /health");
        daemon
    }

    fn url(&self, path: &str) -> String {
        format!("http://{}{}", self.addr, path)
    }

    fn client(&self) -> reqwest::blocking::Client {
        reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(60))
            .build()
            .expect("build test http client")
    }

    fn wait_until_serving(&mut self) -> Result<(), String> {
        let probe = reqwest::blocking::Client::builder()
            .timeout(Duration::from_millis(500))
            .build()
            .expect("probe client");
        let deadline = Instant::now() + Duration::from_secs(30);
        while Instant::now() < deadline {
            if let Ok(response) = probe.get(self.url("/health")).send() {
                if response.status().is_success() {
                    if let Ok(body) = response.json::<Value>() {
                        if body["pid"].as_u64() == Some(u64::from(self.child.id())) {
                            return Ok(());
                        }
                    }
                }
            }
            if let Some(status) = self.child.try_wait().expect("check daemon process") {
                let stderr =
                    std::fs::read_to_string(self.dir.join("daemon.stderr")).unwrap_or_default();
                return Err(format!(
                    "daemon exited before healthy ({status}); stderr: {stderr}"
                ));
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        Err("daemon did not answer /health within 30s".to_string())
    }

    fn request_raw(
        &self,
        method: &str,
        path: &str,
        token: Option<&str>,
        body: Option<Value>,
    ) -> reqwest::blocking::Response {
        let mut request = self
            .client()
            .request(method.parse().expect("http method"), self.url(path));
        if let Some(token) = token {
            request = request.bearer_auth(token);
        }
        if let Some(body) = body {
            request = request.json(&body);
        }
        request
            .send()
            .unwrap_or_else(|error| panic!("{method} {path} failed: {error}"))
    }

    fn api(&self, token: &str, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
        let response = self.request_raw(method, path, Some(token), body);
        let status = response.status().as_u16();
        let text = response.text().unwrap_or_default();
        (
            status,
            serde_json::from_str(&text).unwrap_or(Value::String(text)),
        )
    }

    fn admin(&self, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
        self.api(&self.token, method, path, body)
    }

    fn expect_ok(&self, method: &str, path: &str, body: Option<Value>) -> Value {
        let (status, value) = self.admin(method, path, body);
        assert_eq!(status, 200, "{method} {path} failed: {value}");
        value
    }

    fn seed_scoped_token(&self) {
        std::fs::write(
            self.dir.join("daemon_tokens.toml"),
            "[[tokens]]\ntoken = \"webhook-e2e-scoped-token\"\n[tokens.scope]\nallowed_hosts = [\"local\"]\n",
        )
        .expect("write scoped tokens");
    }

    /// Shut down the owned process normally, then respawn on the same config
    /// directory with a fresh port and verify health.
    fn restart(&mut self) {
        let previous_pid = self.child.id();
        #[cfg(target_os = "macos")]
        {
            // macOS disables unbound HTTP shutdown. This test owns the child.
            assert_eq!(
                unsafe { libc::kill(previous_pid as libc::pid_t, libc::SIGTERM) },
                0
            );
        }
        #[cfg(not(target_os = "macos"))]
        {
            let response = self.request_raw(
                "POST",
                "/shutdown",
                Some(&self.token),
                Some(json!({"expect_pid": previous_pid})),
            );
            let status = response.status();
            let body = response.text().unwrap_or_default();
            assert!(
                status.is_success(),
                "POST /shutdown for pid {previous_pid} refused ({status}): {body}"
            );
            let receipt: Value = serde_json::from_str(&body).expect("shutdown JSON receipt");
            assert_eq!(receipt["ok"], true, "{receipt}");
            assert_eq!(receipt["checked_pid"], json!(previous_pid), "{receipt}");
        }

        let deadline = Instant::now() + Duration::from_secs(10);
        let exit = loop {
            match self.child.try_wait().expect("observe daemon exit") {
                Some(status) => break status,
                None if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(50)),
                None => {
                    let _ = self.child.kill();
                    let _ = self.child.wait();
                    let stderr =
                        std::fs::read_to_string(self.dir.join("daemon.stderr")).unwrap_or_default();
                    panic!(
                        "daemon pid {previous_pid} did not exit within 10s of shutdown; stderr: {}",
                        stderr.trim()
                    );
                }
            }
        };
        let stderr = std::fs::read_to_string(self.dir.join("daemon.stderr")).unwrap_or_default();
        assert!(
            exit.success(),
            "daemon pid {previous_pid} did not exit cleanly: {exit}; stderr: {}",
            stderr.trim()
        );
        assert!(
            !self.dir.join("daemon.instance.json").exists(),
            "normal shutdown must remove the instance record"
        );
        assert!(
            !self.dir.join("daemon.pid").exists(),
            "normal shutdown must remove daemon.pid"
        );

        self.addr = free_loopback_addr();
        self.child = spawn_daemon(&self.dir, &self.addr, &[]);
        assert_ne!(self.child.id(), previous_pid, "restart spawns a new PID");
        self.wait_until_serving()
            .expect("daemon /health after restart");
    }

    fn log_text(&self) -> String {
        let mut combined = String::new();
        for name in ["daemon.stderr", "daemon.log", "app.log"] {
            if let Ok(text) = std::fs::read_to_string(self.dir.join(name)) {
                combined.push_str(&text);
                combined.push('\n');
            }
        }
        combined
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn spawn_daemon(dir: &Path, addr: &str, extra_env: &[(String, String)]) -> Child {
    let stderr = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("daemon.stderr"))
        .expect("create daemon stderr");
    let mut command = Command::new(DAEMON_BINARY);
    command
        .env(CONFIG_DIR_ENV, dir)
        .env("AGENT2SSH_DAEMON_ADDR", addr)
        .env("AGENT2SSH_LOG", "warn")
        .env("AGENT2SSH_SECRETS_BACKEND", "memory")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(stderr));
    for (key, value) in extra_env {
        command.env(key, value);
    }
    command.spawn().expect("spawn agent2ssh-daemon")
}

fn free_loopback_addr() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind ephemeral port");
    listener.local_addr().expect("local addr").to_string()
}

// ── Loopback receiver ───────────────────────────────────────────────────────

#[derive(Debug, Clone, PartialEq, Eq)]
struct CapturedRequest {
    path: String,
    headers: HashMap<String, String>,
    body: Vec<u8>,
}

impl CapturedRequest {
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).expect("receiver body is JSON")
    }

    fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .get(&name.to_ascii_lowercase())
            .map(String::as_str)
    }
}

struct ReceiverBehavior {
    status: u16,
    delay: Duration,
    body: String,
}

struct Receiver {
    url: String,
    requests: Arc<Mutex<Vec<CapturedRequest>>>,
    stop: Arc<AtomicBool>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl Receiver {
    fn start(status: u16) -> Self {
        Self::start_with(status, Duration::ZERO, "")
    }

    fn start_with(status: u16, delay: Duration, body: &str) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback receiver");
        let addr = listener.local_addr().expect("receiver addr");
        listener
            .set_nonblocking(true)
            .expect("nonblocking listener");
        let behavior = Arc::new(Mutex::new(ReceiverBehavior {
            status,
            delay,
            body: body.to_string(),
        }));
        let requests = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let thread_behavior = Arc::clone(&behavior);
        let thread_requests = Arc::clone(&requests);
        let thread_stop = Arc::clone(&stop);
        let handle = std::thread::spawn(move || {
            while !thread_stop.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        let behavior = Arc::clone(&thread_behavior);
                        let requests = Arc::clone(&thread_requests);
                        std::thread::spawn(move || {
                            handle_receiver_request(stream, behavior, requests)
                        });
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });
        Self {
            url: format!("http://{addr}/hook"),
            requests,
            stop,
            handle: Some(handle),
        }
    }

    fn count(&self) -> usize {
        self.requests.lock().expect("requests").len()
    }

    fn request(&self, index: usize) -> CapturedRequest {
        self.requests
            .lock()
            .expect("requests")
            .get(index)
            .cloned()
            .unwrap_or_else(|| panic!("no captured request at index {index}"))
    }

    fn wait_for_count(&self, expected: usize, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if self.count() >= expected {
                return true;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        self.count() >= expected
    }
}

impl Drop for Receiver {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

fn handle_receiver_request(
    mut stream: TcpStream,
    behavior: Arc<Mutex<ReceiverBehavior>>,
    requests: Arc<Mutex<Vec<CapturedRequest>>>,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
    let mut raw = Vec::new();
    let mut buffer = [0u8; 4096];
    let mut header_end: Option<usize> = None;
    let mut content_length: usize = 0;
    loop {
        match stream.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => {
                raw.extend_from_slice(&buffer[..n]);
                if header_end.is_none() {
                    if let Some(pos) = find_bytes(&raw, b"\r\n\r\n") {
                        header_end = Some(pos);
                        let header_text = String::from_utf8_lossy(&raw[..pos]);
                        for line in header_text.split("\r\n").skip(1) {
                            if let Some((key, value)) = line.split_once(':') {
                                if key.trim().eq_ignore_ascii_case("content-length") {
                                    content_length = value.trim().parse().unwrap_or(0);
                                }
                            }
                        }
                    }
                }
                if let Some(pos) = header_end {
                    if raw.len() >= pos + 4 + content_length {
                        break;
                    }
                }
                if raw.len() > 4 * 1024 * 1024 {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    let Some(pos) = header_end else {
        return;
    };
    let header_text = String::from_utf8_lossy(&raw[..pos]);
    let mut lines = header_text.split("\r\n");
    let path = lines
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .unwrap_or("")
        .to_string();
    let mut headers = HashMap::new();
    for line in lines {
        if let Some((key, value)) = line.split_once(':') {
            headers.insert(key.trim().to_ascii_lowercase(), value.trim().to_string());
        }
    }
    let body_start = pos + 4;
    let body_end = (body_start + content_length).min(raw.len());
    let body = raw[body_start..body_end].to_vec();
    requests.lock().expect("requests").push(CapturedRequest {
        path,
        headers,
        body,
    });

    let (status, delay, response_body) = {
        let behavior = behavior.lock().expect("receiver behavior");
        (behavior.status, behavior.delay, behavior.body.clone())
    };
    if status == 0 {
        // Fixture for "outcome unknown": the request was received, then the
        // connection is dropped without any HTTP response.
        drop(stream);
        return;
    }
    if !delay.is_zero() {
        std::thread::sleep(delay);
    }
    let reason = match status {
        200 => "OK",
        204 => "No Content",
        500 => "Internal Server Error",
        _ => "Status",
    };
    let body_bytes = if status == 204 {
        Vec::new()
    } else {
        response_body.into_bytes()
    };
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body_bytes.len()
    );
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(&body_bytes);
    let _ = stream.flush();
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

fn hmac_sha256_hex(secret: &str, body: &[u8]) -> String {
    use hmac::{Hmac, KeyInit, Mac};
    use sha2::Sha256;
    type HmacSha256 = Hmac<Sha256>;
    let mut mac = HmacSha256::new_from_slice(secret.as_bytes()).expect("HMAC key");
    mac.update(body);
    hex::encode(mac.finalize().into_bytes())
}

fn assert_logs_do_not_contain(daemon: &Daemon, forbidden: &[&str]) {
    let logs = daemon.log_text();
    for needle in forbidden {
        assert!(
            !needle.is_empty() && !logs.contains(needle),
            "log leaked forbidden text {needle:?}: {logs}"
        );
    }
}

// ── Tests ───────────────────────────────────────────────────────────────────

#[test]
fn webhook_status_read_save_and_unconfigured_attempt_send_nothing() {
    let receiver = Receiver::start(204);
    let daemon = Daemon::start("webhook-empty");

    let health = daemon.expect_ok("GET", "/health", None);
    let capabilities: Vec<&str> = health["capabilities"]
        .as_array()
        .expect("capabilities")
        .iter()
        .filter_map(Value::as_str)
        .collect();
    assert!(capabilities.contains(&"webhook.test"), "{health}");
    assert!(capabilities.contains(&"webhook.status"), "{health}");

    // No saved config: status is readable, side-effect free and has no records.
    let status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(status["configured"], false, "{status}");
    assert_eq!(status["last_test"], Value::Null, "{status}");
    assert_eq!(status["last_business"], Value::Null, "{status}");
    let initial_revision = status["revision"].as_str().expect("revision").to_string();
    assert_eq!(initial_revision.len(), 32, "{status}");
    assert!(
        !status.to_string().contains(&receiver.url),
        "status must not echo a URL: {status}"
    );

    // Testing without a saved URL is a controlled refusal and sends nothing.
    let (code, error) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": initial_revision})),
    );
    assert_eq!(code, 400, "{error}");
    assert_eq!(error["code"], "webhook_not_configured", "{error}");
    assert_eq!(receiver.count(), 0);

    // Missing revision is refused before any config read/outbound attempt.
    let (code, error) = daemon.admin("POST", "/webhook/test", Some(json!({})));
    assert_eq!(code, 400, "{error}");
    assert_eq!(
        error["code"], "webhook_expected_revision_required",
        "{error}"
    );
    assert_eq!(receiver.count(), 0);

    // Saving config never triggers a delivery and returns the new revision.
    let secret = "whsec-save-only-secret";
    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({
            "url": receiver.url,
            "events": ["approval_required"],
            "secret": secret
        })),
    );
    let revision = saved["revision"].as_str().expect("saved revision");
    assert_eq!(revision.len(), 32, "{saved}");
    assert_ne!(revision, initial_revision);
    assert_eq!(receiver.count(), 0, "saving must not deliver");

    // Reading config and status makes no outbound request.
    let loaded = daemon.expect_ok("GET", "/webhook/config", None);
    assert_eq!(loaded["revision"], revision, "{loaded}");
    assert_eq!(loaded["url"], receiver.url, "{loaded}");
    let status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(status["configured"], true, "{status}");
    assert_eq!(status["revision"], revision, "{status}");
    assert_eq!(status["last_test"], Value::Null, "{status}");
    assert_eq!(status["last_business"], Value::Null, "{status}");
    assert_eq!(receiver.count(), 0, "reads must not deliver");
    let status_text = status.to_string();
    assert!(
        !status_text.contains(secret),
        "status leaked secret: {status}"
    );
    assert!(
        !status_text.contains(&receiver.url),
        "status leaked target URL: {status}"
    );

    // Empty URL is the disabled state: no test, no business delivery.
    let disabled = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": "", "events": [], "secret": null})),
    );
    let disabled_revision = disabled["revision"].as_str().expect("revision");
    assert_ne!(disabled_revision, revision);
    let status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(status["configured"], false, "{status}");
    assert_eq!(status["last_test"], Value::Null, "{status}");
    let (code, error) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": disabled_revision})),
    );
    assert_eq!(code, 400, "{error}");
    assert_eq!(error["code"], "webhook_not_configured", "{error}");

    // A non-http target is also refused without touching the network.
    let invalid = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": "ftp://127.0.0.1/not-http", "events": [], "secret": null})),
    );
    let (code, error) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": invalid["revision"]})),
    );
    assert_eq!(code, 400, "{error}");
    assert_eq!(error["code"], "webhook_invalid_target", "{error}");
    assert_eq!(receiver.count(), 0);
}

#[test]
fn webhook_test_204_is_signed_synthetic_and_only_updates_last_test() {
    let receiver = Receiver::start(204);
    let daemon = Daemon::start("webhook-204");
    let secret = "whsec-204-signing-secret";

    // Subscribe to no business events: the explicit test still targets the
    // saved receiver and ignores the subscription filter.
    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver.url, "events": [], "secret": secret})),
    );
    let revision = saved["revision"].as_str().expect("revision");

    let (code, response) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({
            "expected_revision": revision,
            "url": "http://127.0.0.1:1/attacker-supplied"
        })),
    );
    assert_eq!(code, 200, "{response}");
    assert_eq!(response["revision"], revision, "{response}");
    let delivery = &response["delivery"];
    assert_eq!(delivery["kind"], "test", "{response}");
    assert_eq!(delivery["event"], "webhook_test", "{response}");
    assert_eq!(delivery["result"], "delivered", "{response}");
    assert_eq!(delivery["http_status"], 204, "{response}");
    assert_eq!(delivery["reason"], Value::Null, "{response}");
    assert!(delivery["at"].as_str().is_some_and(|at| !at.is_empty()));

    assert_eq!(receiver.count(), 1, "exactly one request was sent");
    let captured = receiver.request(0);
    assert_eq!(captured.path, "/hook");
    assert_eq!(captured.header("content-type"), Some("application/json"));
    let signature = captured
        .header("x-agent2ssh-signature")
        .expect("signature header");
    assert_eq!(
        signature,
        format!("sha256={}", hmac_sha256_hex(secret, &captured.body))
    );
    let payload = captured.json();
    assert_eq!(payload["event"], "webhook_test", "{payload}");
    assert_eq!(payload["test"], true, "{payload}");
    assert_eq!(payload["host"], "agent2ssh", "{payload}");
    assert!(payload["command"]
        .as_str()
        .expect("command")
        .contains("synthetic; no command was executed"));
    assert!(payload.get("approval_id").is_none(), "{payload}");
    assert!(payload.get("risk_level").is_none(), "{payload}");
    assert!(payload.get("exit_code").is_none(), "{payload}");

    // Response and status never carry the secret, URL or receiver body.
    let response_text = response.to_string();
    assert!(!response_text.contains(secret), "{response_text}");
    assert!(!response_text.contains(&receiver.url), "{response_text}");
    let status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(status["revision"], revision, "{status}");
    assert_eq!(status["configured"], true, "{status}");
    assert_eq!(&status["last_test"], delivery, "{status}");
    assert_eq!(status["last_business"], Value::Null, "{status}");
    let status_text = status.to_string();
    assert!(!status_text.contains(secret), "{status_text}");
    assert!(!status_text.contains(&receiver.url), "{status_text}");
    assert_eq!(receiver.count(), 1, "status read must not send");
    assert_logs_do_not_contain(&daemon, &[secret, receiver.url.as_str()]);
}

#[test]
fn webhook_test_reports_non_2xx_and_connect_failure_without_leaking_details() {
    let receiver = Receiver::start_with(500, Duration::ZERO, "raw-receiver-secret-body");
    let daemon = Daemon::start("webhook-500");
    let secret = "whsec-500-signing-secret";

    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver.url, "events": ["exec_completed"], "secret": secret})),
    );
    let (code, response) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": saved["revision"]})),
    );
    assert_eq!(code, 200, "{response}");
    let delivery = &response["delivery"];
    assert_eq!(delivery["kind"], "test", "{response}");
    assert_eq!(delivery["result"], "http_error", "{response}");
    assert_eq!(delivery["http_status"], 500, "{response}");
    assert!(delivery["reason"]
        .as_str()
        .is_some_and(|reason| reason.contains("500")));
    assert_eq!(receiver.count(), 1);
    let response_text = response.to_string();
    for forbidden in [secret, &receiver.url, "raw-receiver-secret-body"] {
        assert!(
            !response_text.contains(forbidden),
            "response leaked {forbidden:?}: {response_text}"
        );
    }
    let status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(&status["last_test"], delivery, "{status}");
    assert_logs_do_not_contain(
        &daemon,
        &[secret, receiver.url.as_str(), "raw-receiver-secret-body"],
    );

    // Connection refused: use an ephemeral port with nothing listening.
    let closed = {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind closed port");
        listener.local_addr().expect("addr").to_string()
    };
    let closed_url = format!("http://{closed}/hook");
    let closed_secret = "whsec-closed-signing-secret";
    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": closed_url, "events": [], "secret": closed_secret})),
    );
    let (code, response) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": saved["revision"]})),
    );
    assert_eq!(code, 200, "{response}");
    let delivery = &response["delivery"];
    assert_eq!(delivery["result"], "connect_failed", "{response}");
    assert_eq!(delivery["http_status"], Value::Null, "{response}");
    assert!(delivery["reason"]
        .as_str()
        .is_some_and(|reason| !reason.is_empty()));
    let existing_status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(&existing_status["last_test"], delivery, "{existing_status}");
    let response_text = response.to_string();
    assert!(!response_text.contains(closed_secret), "{response_text}");
    assert!(!response_text.contains(&closed_url), "{response_text}");
    assert_logs_do_not_contain(&daemon, &[closed_secret, closed_url.as_str()]);
}

#[test]
fn webhook_test_timeout_is_reported_as_timeout() {
    let receiver = Receiver::start_with(204, Duration::from_secs(12), "");
    let daemon = Daemon::start("webhook-timeout");
    let secret = "whsec-timeout-signing-secret";
    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver.url, "events": [], "secret": secret})),
    );
    let started = Instant::now();
    let (code, response) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": saved["revision"]})),
    );
    let elapsed = started.elapsed();
    assert_eq!(code, 200, "{response}");
    let delivery = &response["delivery"];
    assert_eq!(delivery["result"], "timeout", "{response}");
    assert_eq!(delivery["http_status"], Value::Null, "{response}");
    assert!(delivery["reason"]
        .as_str()
        .is_some_and(|reason| reason.contains("timed out")));
    assert!(elapsed >= Duration::from_secs(9), "elapsed {elapsed:?}");
    assert!(elapsed < Duration::from_secs(20), "elapsed {elapsed:?}");
    assert_eq!(receiver.count(), 1, "request reached the receiver once");
    let status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(&status["last_test"], delivery, "{status}");
    assert_eq!(status["last_business"], Value::Null, "{status}");
    let response_text = response.to_string();
    assert!(!response_text.contains(secret), "{response_text}");
    assert!(!response_text.contains(&receiver.url), "{response_text}");
}

#[test]
fn webhook_test_conflict_sends_nothing_and_ignores_caller_supplied_url() {
    let receiver_a = Receiver::start(204);
    let receiver_b = Receiver::start(204);
    let daemon = Daemon::start("webhook-conflict");
    let secret_a = "whsec-conflict-a";
    let secret_b = "whsec-conflict-b";

    let saved_a = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver_a.url, "events": [], "secret": secret_a})),
    );
    let revision_a = saved_a["revision"].as_str().expect("revision A");
    let saved_b = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver_b.url, "events": [], "secret": secret_b})),
    );
    let revision_b = saved_b["revision"].as_str().expect("revision B");
    assert_ne!(revision_a, revision_b);

    // Confirmed against A, but another client saved B: refused, zero requests.
    let (code, error) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({
            "expected_revision": revision_a,
            "url": receiver_a.url
        })),
    );
    assert_eq!(code, 409, "{error}");
    assert_eq!(error["code"], "webhook_config_changed", "{error}");
    assert_eq!(receiver_a.count(), 0, "stale confirm must send nothing");
    assert_eq!(receiver_b.count(), 0, "stale confirm must send nothing");
    let status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(status["revision"], revision_b, "{status}");
    assert_eq!(status["last_test"], Value::Null, "{status}");

    // Re-confirmed against B: only B is contacted even if the body asks for A.
    let (code, response) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({
            "expected_revision": revision_b,
            "url": receiver_a.url
        })),
    );
    assert_eq!(code, 200, "{response}");
    assert_eq!(response["revision"], revision_b, "{response}");
    assert_eq!(response["delivery"]["result"], "delivered", "{response}");
    assert_eq!(receiver_a.count(), 0, "caller-supplied URL must be ignored");
    assert_eq!(receiver_b.count(), 1);
    let captured = receiver_b.request(0);
    assert_eq!(
        captured.header("x-agent2ssh-signature"),
        Some(format!("sha256={}", hmac_sha256_hex(secret_b, &captured.body)).as_str())
    );
    assert_ne!(
        captured.header("x-agent2ssh-signature"),
        Some(format!("sha256={}", hmac_sha256_hex(secret_a, &captured.body)).as_str())
    );
}

#[test]
fn webhook_test_reports_unknown_when_receiver_drops_before_response() {
    let receiver = Receiver::start(0);
    let daemon = Daemon::start("webhook-unknown");
    let secret = "whsec-unknown-secret";
    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver.url, "events": [], "secret": secret})),
    );
    let (code, response) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": saved["revision"]})),
    );
    assert_eq!(code, 200, "{response}");
    let delivery = &response["delivery"];
    assert_eq!(delivery["result"], "unknown", "{response}");
    assert_eq!(delivery["http_status"], Value::Null, "{response}");
    assert!(delivery["reason"]
        .as_str()
        .is_some_and(|reason| reason.contains("outcome unknown")));
    assert_eq!(receiver.count(), 1, "request reached receiver exactly once");
    let status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(&status["last_test"], delivery, "{status}");
    let response_text = response.to_string();
    assert!(!response_text.contains(secret), "{response_text}");
    assert!(!response_text.contains(&receiver.url), "{response_text}");
    assert_logs_do_not_contain(&daemon, &[secret, receiver.url.as_str()]);
}

#[test]
fn webhook_business_filtering_and_test_slots_do_not_overwrite_each_other() {
    let receiver = Receiver::start(204);
    let daemon = Daemon::start("webhook-business");
    let secret = "whsec-business-secret";
    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver.url, "events": ["exec_completed"], "secret": secret})),
    );
    let revision = saved["revision"].as_str().expect("revision");

    // A real local-exec emits a real business exec_completed event.
    let exec_body = json!({
        "host": "local",
        "command": "echo a2s-webhook-business-marker",
        "force": true
    });
    let (code, exec) = daemon.admin("POST", "/local-exec", Some(exec_body.clone()));
    assert_eq!(code, 200, "{exec}");
    assert_eq!(exec["exit_code"], 0, "{exec}");
    assert!(
        receiver.wait_for_count(1, Duration::from_secs(10)),
        "business webhook did not arrive"
    );
    let captured = receiver.request(0);
    assert_eq!(
        captured.header("x-agent2ssh-signature"),
        Some(format!("sha256={}", hmac_sha256_hex(secret, &captured.body)).as_str())
    );
    let payload = captured.json();
    assert_eq!(payload["event"], "exec_completed", "{payload}");
    assert_eq!(payload["host"], "local", "{payload}");
    assert!(payload["command"]
        .as_str()
        .unwrap_or_default()
        .contains("a2s-webhook-business-marker"));
    assert!(payload.get("test").is_none(), "{payload}");

    let after_business = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(after_business["revision"], revision, "{after_business}");
    let business_record = after_business["last_business"].clone();
    assert_eq!(business_record["kind"], "business", "{after_business}");
    assert_eq!(
        business_record["event"], "exec_completed",
        "{after_business}"
    );
    assert_eq!(business_record["result"], "delivered", "{after_business}");
    assert_eq!(business_record["http_status"], 204, "{after_business}");
    assert_eq!(after_business["last_test"], Value::Null, "{after_business}");

    // Explicit test updates last_test only.
    let (code, test_response) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": revision})),
    );
    assert_eq!(code, 200, "{test_response}");
    assert_eq!(receiver.count(), 2);
    let after_test = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(
        after_test["last_test"], test_response["delivery"],
        "{after_test}"
    );
    assert_eq!(
        after_test["last_business"], business_record,
        "test must not overwrite last_business: {after_test}"
    );

    // Another real event updates last_business and leaves last_test alone.
    let (code, exec) = daemon.admin("POST", "/local-exec", Some(exec_body));
    assert_eq!(code, 200, "{exec}");
    assert!(receiver.wait_for_count(3, Duration::from_secs(10)));
    let after_second_business = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(
        after_second_business["last_test"], test_response["delivery"],
        "business delivery must not overwrite last_test: {after_second_business}"
    );
    assert_eq!(
        after_second_business["last_business"]["event"], "exec_completed",
        "{after_second_business}"
    );

    // Unsubscribed event: switch subscription to approval_required only, then
    // run the same local exec; no request is made and no business record appears.
    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({
            "url": receiver.url,
            "events": ["approval_required"],
            "secret": secret
        })),
    );
    let new_revision = saved["revision"].as_str().expect("revision");
    assert_ne!(new_revision, revision);
    let (code, exec) = daemon.admin(
        "POST",
        "/local-exec",
        Some(json!({
            "host": "local",
            "command": "echo a2s-unsubscribed-marker",
            "force": true
        })),
    );
    assert_eq!(code, 200, "{exec}");
    std::thread::sleep(Duration::from_millis(500));
    assert_eq!(
        receiver.count(),
        3,
        "unsubscribed event must not contact the receiver"
    );
    let unsubscribed_status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(
        unsubscribed_status["revision"], new_revision,
        "{unsubscribed_status}"
    );
    assert_eq!(
        unsubscribed_status["last_test"],
        Value::Null,
        "{unsubscribed_status}"
    );
    assert_eq!(
        unsubscribed_status["last_business"],
        Value::Null,
        "{unsubscribed_status}"
    );
}

#[test]
fn webhook_late_old_config_result_cannot_overwrite_new_config_state() {
    let receiver_a = Receiver::start_with(500, Duration::from_millis(1200), "old-body");
    let receiver_b = Receiver::start(204);
    let daemon = Daemon::start("webhook-late");

    let saved_a = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver_a.url, "events": [], "secret": "whsec-late-a"})),
    );
    let revision_a = saved_a["revision"]
        .as_str()
        .expect("revision A")
        .to_string();

    // Start a test against A on another thread; A receives it but stalls its
    // 500 response for 1.2 seconds.
    let client = daemon.client();
    let url = daemon.url("/webhook/test");
    let token = daemon.token.clone();
    let late = std::thread::spawn(move || {
        let response = client
            .post(url)
            .bearer_auth(token)
            .json(&json!({"expected_revision": revision_a}))
            .send()
            .expect("late test request");
        let status = response.status().as_u16();
        let body: Value = response.json().expect("late test JSON");
        (status, body)
    });
    assert!(
        receiver_a.wait_for_count(1, Duration::from_secs(5)),
        "old test never reached receiver A"
    );

    // While A is in flight, save B and run a fast successful test against B.
    let saved_b = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver_b.url, "events": [], "secret": "whsec-late-b"})),
    );
    let revision_b = saved_b["revision"].as_str().expect("revision B");
    let (code, response_b) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": revision_b})),
    );
    assert_eq!(code, 200, "{response_b}");
    assert_eq!(
        response_b["delivery"]["result"], "delivered",
        "{response_b}"
    );
    let status_after_b = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(status_after_b["revision"], revision_b, "{status_after_b}");
    assert_eq!(
        status_after_b["last_test"], response_b["delivery"],
        "{status_after_b}"
    );

    // The old request finishes late with a 500 under revision A. It must not
    // overwrite B's delivered 204 result.
    let (late_status, late_body) = late.join().expect("late test thread");
    assert_eq!(late_status, 200, "{late_body}");
    assert_eq!(late_body["revision"], saved_a["revision"], "{late_body}");
    assert_eq!(late_body["delivery"]["result"], "http_error", "{late_body}");
    assert_eq!(late_body["delivery"]["http_status"], 500, "{late_body}");

    let final_status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(final_status["revision"], revision_b, "{final_status}");
    assert_eq!(
        final_status["last_test"], response_b["delivery"],
        "late old-config result overwrote new state: {final_status}"
    );
    assert_eq!(
        final_status["last_test"]["result"], "delivered",
        "{final_status}"
    );
    assert_eq!(
        final_status["last_test"]["http_status"], 204,
        "{final_status}"
    );
    assert_eq!(receiver_a.count(), 1);
    assert_eq!(receiver_b.count(), 1);
}

#[test]
fn webhook_status_is_in_memory_only_and_config_survives_normal_restart() {
    let receiver = Receiver::start(204);
    let mut daemon = Daemon::start("webhook-restart");
    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver.url, "events": [], "secret": "whsec-restart"})),
    );
    let revision = saved["revision"].as_str().expect("revision").to_string();
    let (code, response) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": revision})),
    );
    assert_eq!(code, 200, "{response}");
    assert_eq!(response["delivery"]["result"], "delivered", "{response}");
    let before = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(before["last_test"], response["delivery"], "{before}");
    assert_eq!(receiver.count(), 1);

    daemon.restart();

    // Saved config survives; revision is stable; delivery records are memory-only.
    let config = daemon.expect_ok("GET", "/webhook/config", None);
    assert_eq!(config["revision"], revision, "{config}");
    assert_eq!(config["url"], receiver.url, "{config}");
    let status = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(status["revision"], revision, "{status}");
    assert_eq!(status["configured"], true, "{status}");
    assert_eq!(status["last_test"], Value::Null, "{status}");
    assert_eq!(status["last_business"], Value::Null, "{status}");
    assert_eq!(
        receiver.count(),
        1,
        "status read after restart sends nothing"
    );

    // A new test after restart is recorded normally.
    let (code, response) = daemon.admin(
        "POST",
        "/webhook/test",
        Some(json!({"expected_revision": revision})),
    );
    assert_eq!(code, 200, "{response}");
    assert_eq!(response["delivery"]["result"], "delivered", "{response}");
    assert_eq!(receiver.count(), 2);
    let after = daemon.expect_ok("GET", "/webhook/status", None);
    assert_eq!(after["last_test"], response["delivery"], "{after}");
}

#[test]
fn webhook_test_and_status_require_unrestricted_admin_token() {
    let receiver = Receiver::start(204);
    let daemon = Daemon::start("webhook-auth");
    let saved = daemon.expect_ok(
        "PUT",
        "/webhook/config",
        Some(json!({"url": receiver.url, "events": ["approval_required"], "secret": "whsec-auth"})),
    );
    let revision = saved["revision"].as_str().expect("revision");
    daemon.seed_scoped_token();
    let scoped = "webhook-e2e-scoped-token";

    for (method, path, body) in [
        ("GET", "/webhook/status", None),
        (
            "POST",
            "/webhook/test",
            Some(json!({"expected_revision": revision})),
        ),
    ] {
        let response = daemon.request_raw(method, path, None, body.clone());
        assert_eq!(response.status().as_u16(), 401, "{method} {path} no token");
        let (status, error) = daemon.api(scoped, method, path, body);
        assert_eq!(status, 403, "{method} {path} scoped: {error}");
    }
    // Scoped config save is also refused by the existing admin check.
    let (status, error) = daemon.api(
        scoped,
        "PUT",
        "/webhook/config",
        Some(json!({"url": "http://127.0.0.1:1/x", "events": [], "secret": null})),
    );
    assert_eq!(status, 403, "{error}");
    assert_eq!(receiver.count(), 0, "refused callers sent no request");
    let config = daemon.expect_ok("GET", "/webhook/config", None);
    assert_eq!(config["revision"], revision, "config unchanged: {config}");
}
