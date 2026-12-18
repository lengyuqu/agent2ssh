#![cfg(feature = "daemon")]

//! Real-daemon contract tests for the shared native P1 work:
//! F39 forward statistics + minimal POST /forwards body, PA01 Netcatty
//! import, PA02 terminal SFTP read preview, PA03 terminal SFTP resume.
//!
//! PA01 needs no SSH server. F39 and PA02/PA03 spawn a real
//! `agent2ssh-daemon` against the SSH fixture named by
//! `AGENT2SSH_TEST_SSH_PORT` / `AGENT2SSH_TEST_SSH_KEY` and are skipped when
//! it is absent (failing under `AGENT2SSH_TEST_REQUIRE_SSH=1`).

mod common;

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use common::daemon::{free_loopback_addr, TestDaemon};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use uuid::Uuid;

const CONFIG_DIR_ENV: &str = "AGENT2SSH_CONFIG_DIR";

fn api_raw(
    client: &reqwest::blocking::Client,
    addr: &str,
    token: &str,
    method: reqwest::Method,
    path: &str,
    body: Option<Value>,
) -> (u16, Value) {
    let mut request = client
        .request(method, format!("http://{addr}{path}"))
        .bearer_auth(token);
    if let Some(body) = body {
        request = request.json(&body);
    }
    let response = request.send().expect("daemon request");
    let status = response.status().as_u16();
    let text = response.text().unwrap_or_default();
    let value = serde_json::from_str(&text).unwrap_or(Value::String(text));
    (status, value)
}

fn api(
    daemon: &TestDaemon,
    method: reqwest::Method,
    path: &str,
    body: Option<Value>,
) -> (u16, Value) {
    api_raw(
        &daemon.client(),
        &daemon.addr,
        &daemon.token,
        method,
        path,
        body,
    )
}

fn api_thread_client() -> reqwest::blocking::Client {
    reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(180))
        .build()
        .expect("build test client")
}

fn start_daemon_encrypted_locked() -> TestDaemon {
    #[cfg(target_os = "macos")]
    let root = PathBuf::from("/tmp");
    #[cfg(not(target_os = "macos"))]
    let root = std::env::temp_dir();
    let dir = tempfile::Builder::new()
        .prefix("a2s-p1-locked-")
        .tempdir_in(root)
        .expect("create config dir")
        .keep();
    let token = format!("native-p1-locked-token-{}", std::process::id());
    fs::write(dir.join("daemon.token"), &token).expect("seed daemon token");

    // Create a real encrypted store on disk, then start the daemon without the
    // master password (and with OS auto-unlock disabled) so it is locked.
    let init = Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env(CONFIG_DIR_ENV, &dir)
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .args(["secrets", "set-password", "--password", "fixture-master-pw"])
        .output()
        .expect("run agent2ssh secrets set-password");
    assert!(
        init.status.success(),
        "could not initialize encrypted store: {}",
        String::from_utf8_lossy(&init.stderr)
    );
    assert!(dir.join("secrets.enc").exists());

    let addr = free_loopback_addr();
    let stderr = fs::File::create(dir.join("daemon.stderr")).expect("create daemon stderr");
    let child = Command::new(env!("CARGO_BIN_EXE_agent2ssh-daemon"))
        .env(CONFIG_DIR_ENV, &dir)
        .env("AGENT2SSH_DAEMON_ADDR", &addr)
        .env("AGENT2SSH_LOG", "warn")
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(stderr))
        .spawn()
        .expect("spawn locked agent2ssh-daemon");
    let mut daemon = TestDaemon {
        child,
        dir,
        addr,
        token,
    };
    daemon.wait_until_serving().expect("locked daemon /health");
    daemon
}

fn snapshot_config(dir: &Path) -> BTreeMap<String, Vec<u8>> {
    let mut map = BTreeMap::new();
    for name in ["hosts.json", "snippets.json", "secrets.enc"] {
        if let Ok(bytes) = fs::read(dir.join(name)) {
            map.insert(name.to_string(), bytes);
        }
    }
    fn walk(base: &Path, dir: &Path, out: &mut Vec<(String, Vec<u8>)>) {
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                walk(base, &path, out);
            } else if let Ok(bytes) = fs::read(&path) {
                let rel = path
                    .strip_prefix(base)
                    .unwrap_or(&path)
                    .to_string_lossy()
                    .into_owned();
                out.push((rel, bytes));
            }
        }
    }
    let mut keys = Vec::new();
    walk(&dir.join("keys"), &dir.join("keys"), &mut keys);
    for (rel, bytes) in keys {
        map.insert(format!("keys/{rel}"), bytes);
    }
    map
}

fn netcatty_host(label: &str, hostname: &str, user: &str, port: u16) -> Value {
    json!({
        "id": Uuid::new_v4().to_string(),
        "label": label,
        "hostname": hostname,
        "port": port,
        "username": user,
        "group": "ops",
        "tags": ["imported"],
        "protocol": "ssh"
    })
}

#[test]
fn pa01_netcatty_import_dry_run_conflicts_and_locked_store() {
    let daemon = TestDaemon::start("pa01-netcatty");
    let backup = daemon.dir.join("netcatty-backup.json");
    let payload = json!({
        "hosts": [
            netcatty_host("nc-alpha", "10.0.0.1", "alice", 22),
            netcatty_host("nc-alpha", "10.0.0.2", "bob", 2200),
            netcatty_host("nc-beta", "10.0.0.3", "carol", 22),
        ],
        "keys": [],
        "snippets": [{"label": "hello", "command": "echo hi"}],
        "customGroups": [],
        "portForwardingRules": []
    });
    fs::write(&backup, payload.to_string()).expect("write Netcatty backup");

    // Dry-run writes nothing and reports the same plan as the real import.
    let before = snapshot_config(&daemon.dir);
    let (status, dry) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(json!({ "path": backup, "dryRun": true })),
    );
    assert_eq!(status, 200, "dry-run failed: {dry}");
    assert_eq!(dry["dryRun"], true);
    assert_eq!(dry["hostsPlanned"], 3);
    assert_eq!(dry["hostsImported"].as_array().unwrap().len(), 3);
    assert_eq!(dry["hostsRenamed"].as_array().unwrap().len(), 1);
    assert_eq!(dry["snippetsImported"], json!(["hello"]));
    assert_eq!(
        snapshot_config(&daemon.dir),
        before,
        "dry-run must write nothing"
    );

    // Request authentication and path/format validation.
    let unauth = daemon
        .client()
        .post(daemon.url("/hosts/import-netcatty"))
        .json(&json!({ "path": backup }))
        .send()
        .unwrap();
    assert_eq!(unauth.status().as_u16(), 401);
    for (body, label) in [
        (json!({ "path": "relative/backup.json" }), "relative path"),
        (
            json!({ "path": daemon.dir.join("does-not-exist.json") }),
            "missing file",
        ),
    ] {
        let (status, error) = api(
            &daemon,
            reqwest::Method::POST,
            "/hosts/import-netcatty",
            Some(body),
        );
        assert_eq!(status, 400, "{label}: {error}");
        assert!(error["error"].is_string());
    }
    let invalid = daemon.dir.join("invalid-netcatty.json");
    fs::write(&invalid, "not json").unwrap();
    let (status, error) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(json!({ "path": invalid })),
    );
    assert_eq!(status, 400, "invalid backup: {error}");
    assert_eq!(
        snapshot_config(&daemon.dir),
        before,
        "rejected imports must write nothing"
    );

    // Real import.
    let (status, report) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(json!({ "path": backup })),
    );
    assert_eq!(status, 200, "real import failed: {report}");
    assert_eq!(report["dryRun"], false);
    let imported: BTreeSet<&str> = report["hostsImported"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap())
        .collect();
    assert_eq!(
        imported,
        BTreeSet::from(["nc-alpha", "nc-alpha-2", "nc-beta"])
    );
    assert_eq!(report["snippetsImported"], json!(["hello"]));

    let (status, hosts) = api(&daemon, reqwest::Method::GET, "/hosts", None);
    assert_eq!(status, 200);
    let names: Vec<&str> = hosts
        .as_array()
        .unwrap()
        .iter()
        .map(|h| h["name"].as_str().unwrap())
        .collect();
    assert!(names.contains(&"nc-alpha"));
    assert!(names.contains(&"nc-alpha-2"));
    assert!(names.contains(&"nc-beta"));
    let alpha = hosts
        .as_array()
        .unwrap()
        .iter()
        .find(|h| h["name"] == "nc-alpha")
        .unwrap();
    assert_eq!(
        alpha["host"], "10.0.0.1",
        "first duplicate label keeps first host"
    );

    // Re-importing the same backup skips existing aliases and changes no bytes.
    let after_first = snapshot_config(&daemon.dir);
    let (status, second) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(json!({ "path": backup })),
    );
    assert_eq!(status, 200, "repeat import failed: {second}");
    assert!(second["hostsImported"].as_array().unwrap().is_empty());
    assert_eq!(second["hostsSkippedExisting"].as_array().unwrap().len(), 3);
    assert!(second["snippetsImported"].as_array().unwrap().is_empty());
    assert_eq!(second["snippetsSkippedExisting"], json!(["hello"]));
    assert_eq!(
        snapshot_config(&daemon.dir),
        after_first,
        "conflicting aliases must not overwrite existing config"
    );

    // Locked credential store: a backup with passwords is rejected with 409
    // and zero writes; dry-run still plans it, and skipCredentials imports it.
    let locked = start_daemon_encrypted_locked();
    let password_backup = locked.dir.join("netcatty-passwords.json");
    fs::write(
        &password_backup,
        json!({
            "hosts": [{
                "id": "p1",
                "label": "nc-pass",
                "hostname": "10.0.0.9",
                "username": "dave",
                "password": "super-secret-password"
            }],
            "keys": [],
            "snippets": []
        })
        .to_string(),
    )
    .expect("write password backup");
    let locked_before = snapshot_config(&locked.dir);
    let (status, dry) = api(
        &locked,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(json!({ "path": password_backup, "dryRun": true })),
    );
    assert_eq!(
        status, 200,
        "dry-run with passwords must not need the store: {dry}"
    );
    assert_eq!(dry["hostsPlanned"], 1);
    assert_eq!(snapshot_config(&locked.dir), locked_before);

    let (status, error) = api(
        &locked,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(json!({ "path": password_backup })),
    );
    assert_eq!(
        status, 409,
        "locked store must be rejected with 409: {error}"
    );
    let message = error["error"].as_str().unwrap_or_default().to_lowercase();
    assert!(
        message.contains("credential store") && message.contains("locked"),
        "409 must explain the locked credential store: {message}"
    );
    assert_eq!(
        snapshot_config(&locked.dir),
        locked_before,
        "a rejected locked-store import must not write hosts, snippets or keys"
    );

    let (status, skipped) = api(
        &locked,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(json!({ "path": password_backup, "skipCredentials": true })),
    );
    assert_eq!(
        status, 200,
        "skipCredentials must import without the store: {skipped}"
    );
    assert_eq!(skipped["hostsImported"], json!(["nc-pass"]));
    assert_eq!(skipped["passwordsSealed"], 0);
    let on_disk = fs::read_to_string(locked.dir.join("hosts.json")).expect("hosts.json written");
    assert!(
        !on_disk.contains("super-secret-password"),
        "skipped credentials must not be written"
    );
    assert!(on_disk.contains("nc-pass"));
}

// ── Real SSH fixture helpers ────────────────────────────────────────────────

struct SshFixture {
    host: String,
    port: u16,
    user: String,
    key: String,
}

fn ssh_fixture() -> Option<SshFixture> {
    let port = std::env::var("AGENT2SSH_TEST_SSH_PORT")
        .ok()
        .and_then(|raw| raw.trim().parse::<u16>().ok())
        .filter(|port| *port != 0);
    let key = std::env::var("AGENT2SSH_TEST_SSH_KEY")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty());
    let (Some(port), Some(key)) = (port, key) else {
        assert!(
            std::env::var("AGENT2SSH_TEST_REQUIRE_SSH").as_deref() != Ok("1"),
            "AGENT2SSH_TEST_REQUIRE_SSH=1 but AGENT2SSH_TEST_SSH_PORT / _KEY are not both set"
        );
        eprintln!(
            "skipping: set AGENT2SSH_TEST_SSH_PORT and AGENT2SSH_TEST_SSH_KEY to run against a real sshd"
        );
        return None;
    };
    Some(SshFixture {
        host: std::env::var("AGENT2SSH_TEST_SSH_HOST").unwrap_or_else(|_| "127.0.0.1".to_string()),
        port,
        user: std::env::var("AGENT2SSH_TEST_SSH_USER").unwrap_or_else(|_| "root".to_string()),
        key,
    })
}

fn daemon_with_fixture(label: &str, fixture: &SshFixture) -> TestDaemon {
    let daemon = TestDaemon::start(label);
    fs::write(
        daemon.dir.join("hosts.json"),
        serde_json::to_vec_pretty(&json!({
            "schema_version": 1,
            "hosts": [{
                "name": "fixture",
                "host": fixture.host,
                "port": fixture.port,
                "user": fixture.user,
                "key_path": fixture.key,
            }],
        }))
        .unwrap(),
    )
    .expect("write hosts.json");
    fs::write(
        daemon.dir.join("execution_limits.toml"),
        "enabled = false\n",
    )
    .expect("disable per-minute limits for this fixture");
    daemon
}

#[test]
fn health_lists_p1_capabilities() {
    let daemon = TestDaemon::start("p1-capabilities");
    let (status, health) = api(&daemon, reqwest::Method::GET, "/health", None);
    assert_eq!(status, 200);
    let capabilities: BTreeSet<&str> = health["capabilities"]
        .as_array()
        .unwrap()
        .iter()
        .map(|value| value.as_str().unwrap())
        .collect();
    for expected in [
        "forwards.stats",
        "netcatty.import",
        "sftp.terminal.read",
        "sftp.terminal.resume",
    ] {
        assert!(
            capabilities.contains(expected),
            "health is missing {expected}: {capabilities:?}"
        );
    }
}

// ── F39: real forwarding statistics and minimal create request ──────────────

fn start_echo_server() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind echo server");
    let port = listener.local_addr().unwrap().port();
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            thread::spawn(move || {
                let mut buffer = [0u8; 4096];
                loop {
                    match stream.read(&mut buffer) {
                        Ok(0) | Err(_) => break,
                        Ok(read) => {
                            if stream.write_all(&buffer[..read]).is_err() {
                                break;
                            }
                        }
                    }
                }
            });
        }
    });
    port
}

fn wait_for_stats(daemon: &TestDaemon, predicate: impl Fn(&Value) -> bool) -> Value {
    let deadline = Instant::now() + Duration::from_secs(10);
    let client = daemon.client();
    loop {
        let (status, stats) = api_raw(
            &client,
            &daemon.addr,
            &daemon.token,
            reqwest::Method::GET,
            "/forwards/stats",
            None,
        );
        assert_eq!(status, 200, "stats failed: {stats}");
        if predicate(&stats) {
            return stats;
        }
        assert!(
            Instant::now() < deadline,
            "timed out waiting for forward stats, last: {stats}"
        );
        thread::sleep(Duration::from_millis(25));
    }
}

fn stats_entry<'a>(stats: &'a Value, id: &str) -> Option<&'a Value> {
    stats
        .as_array()?
        .iter()
        .find(|entry| entry["id"].as_str() == Some(id))
}

#[test]
fn f39_forward_stats_and_minimal_post_body() {
    let Some(fixture) = ssh_fixture() else {
        return;
    };
    let daemon = daemon_with_fixture("f39-forwards", &fixture);
    let echo_port = start_echo_server();

    // The documented minimal body (no id / name / group_id / via) must work.
    let (status, rule) = api(
        &daemon,
        reqwest::Method::POST,
        "/forwards",
        Some(json!({
            "host": "fixture",
            "direction": "local",
            "bind_port": 0,
            "target_host": "127.0.0.1",
            "target_port": echo_port
        })),
    );
    assert_eq!(status, 200, "minimal POST /forwards failed: {rule}");
    let id = rule["id"].as_str().expect("rule id").to_string();
    assert_eq!(rule["bind_port"], 0);
    assert!(rule["name"].is_null());

    let stats = wait_for_stats(&daemon, |stats| {
        stats_entry(stats, &id).is_some_and(|entry| {
            entry["state"] == "active" && entry["listening"] == true && entry["connected"] == true
        })
    });
    let entry = stats_entry(&stats, &id).unwrap();
    let port = entry["effective_port"]
        .as_u64()
        .expect("live rule reports an actual bound port") as u16;
    assert!(port > 0, "effective_port must be the actual bound port");
    assert_eq!(entry["host"], "fixture");
    assert_eq!(entry["connections"], 0);
    assert_eq!(entry["bytes_tx"], 0);
    assert_eq!(entry["bytes_rx"], 0);

    // Drive real traffic through the tunnel and observe real counters.
    let payload = b"forward-stats-payload-12345\n";
    let mut stream = TcpStream::connect(("127.0.0.1", port)).expect("connect through tunnel");
    stream
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    stream.write_all(payload).unwrap();
    let mut echoed = vec![0u8; payload.len()];
    stream.read_exact(&mut echoed).unwrap();
    assert_eq!(&echoed, payload);
    drop(stream);
    let stats = wait_for_stats(&daemon, |stats| {
        stats_entry(stats, &id).is_some_and(|entry| {
            entry["connections"].as_u64().unwrap_or(0) >= 1
                && entry["bytes_tx"].as_u64().unwrap_or(0) >= payload.len() as u64
                && entry["bytes_rx"].as_u64().unwrap_or(0) >= payload.len() as u64
        })
    });
    let entry = stats_entry(&stats, &id).unwrap();
    assert!(entry["connections"].as_u64().unwrap() >= 1);
    assert!(entry["bytes_tx"].as_u64().unwrap() >= payload.len() as u64);
    assert!(entry["bytes_rx"].as_u64().unwrap() >= payload.len() as u64);
    assert_eq!(entry["effective_port"], port);

    // Older clients may still send the full ForwardRule shape; extra fields
    // are ignored and the daemon assigns its own id.
    let old_id = Uuid::new_v4();
    let (status, legacy) = api(
        &daemon,
        reqwest::Method::POST,
        "/forwards",
        Some(json!({
            "id": old_id,
            "host": "fixture",
            "direction": "local",
            "bind_port": 0,
            "target_host": "127.0.0.1",
            "target_port": echo_port,
            "name": "legacy-label",
            "group_id": null,
            "via": null
        })),
    );
    assert_eq!(
        status, 200,
        "legacy full-body POST /forwards failed: {legacy}"
    );
    let legacy_id = legacy["id"].as_str().unwrap().to_string();
    assert_ne!(
        legacy_id,
        old_id.to_string(),
        "server still assigns the rule id"
    );
    assert!(legacy["name"].is_null(), "body name is ignored as before");
    let (status, _) = api(
        &daemon,
        reqwest::Method::DELETE,
        &format!("/forwards/{legacy_id}"),
        None,
    );
    assert_eq!(status, 200);

    // Stopping clears the live port instead of presenting the old bind as live.
    let (status, _) = api(
        &daemon,
        reqwest::Method::POST,
        &format!("/forwards/{id}/stop"),
        None,
    );
    assert_eq!(status, 200);
    let stats = wait_for_stats(&daemon, |stats| {
        stats_entry(stats, &id).is_some_and(|entry| entry["state"] == "stopped")
    });
    let entry = stats_entry(&stats, &id).unwrap();
    assert_eq!(entry["state"], "stopped");
    assert_eq!(entry["connected"], false);
    assert_eq!(entry["listening"], false);
    assert!(
        entry["effective_port"].is_null(),
        "a stopped rule must not report its last bound port as listening: {entry}"
    );

    // Restarting returns to active with a live bound port under the same id.
    let (status, _) = api(
        &daemon,
        reqwest::Method::POST,
        &format!("/forwards/{id}/start"),
        None,
    );
    assert_eq!(status, 200);
    let stats = wait_for_stats(&daemon, |stats| {
        stats_entry(stats, &id).is_some_and(|entry| {
            entry["state"] == "active"
                && entry["listening"] == true
                && entry["effective_port"].as_u64().unwrap_or(0) > 0
        })
    });
    assert!(
        stats_entry(&stats, &id).unwrap()["effective_port"]
            .as_u64()
            .unwrap()
            > 0
    );

    let (status, _) = api(
        &daemon,
        reqwest::Method::DELETE,
        &format!("/forwards/{id}"),
        None,
    );
    assert_eq!(status, 200);
    let (status, stats) = api(&daemon, reqwest::Method::GET, "/forwards/stats", None);
    assert_eq!(status, 200);
    assert!(
        stats_entry(&stats, &id).is_none(),
        "removed rule leaves stats"
    );
}

// ── Terminal WebSocket + SFTP helpers ───────────────────────────────────────

struct TerminalWs {
    stream: TcpStream,
    terminal_id: String,
}

fn read_ws_frame(stream: &mut TcpStream) -> (u8, Vec<u8>) {
    let mut header = [0u8; 2];
    stream
        .read_exact(&mut header)
        .expect("WebSocket frame header");
    let opcode = header[0] & 0x0f;
    let masked = header[1] & 0x80 != 0;
    let mut length = (header[1] & 0x7f) as usize;
    if length == 126 {
        let mut bytes = [0u8; 2];
        stream.read_exact(&mut bytes).unwrap();
        length = u16::from_be_bytes(bytes) as usize;
    } else if length == 127 {
        let mut bytes = [0u8; 8];
        stream.read_exact(&mut bytes).unwrap();
        length = usize::try_from(u64::from_be_bytes(bytes)).unwrap();
    }
    let mask = if masked {
        let mut bytes = [0u8; 4];
        stream.read_exact(&mut bytes).unwrap();
        Some(bytes)
    } else {
        None
    };
    let mut payload = vec![0u8; length];
    stream.read_exact(&mut payload).expect("WebSocket payload");
    if let Some(mask) = mask {
        for (index, byte) in payload.iter_mut().enumerate() {
            *byte ^= mask[index % 4];
        }
    }
    (opcode, payload)
}

fn send_ws_binary(stream: &mut TcpStream, payload: &[u8]) {
    let mask = [0x12u8, 0x34, 0x56, 0x78];
    let mut frame = vec![0x82u8];
    if payload.len() < 126 {
        frame.push(0x80 | payload.len() as u8);
    } else if payload.len() <= u16::MAX as usize {
        frame.push(0x80 | 126);
        frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    } else {
        frame.push(0x80 | 127);
        frame.extend_from_slice(&(payload.len() as u64).to_be_bytes());
    }
    frame.extend_from_slice(&mask);
    for (index, byte) in payload.iter().enumerate() {
        frame.push(byte ^ mask[index % 4]);
    }
    stream.write_all(&frame).expect("send WebSocket frame");
}

fn open_terminal(daemon: &TestDaemon, host: &str) -> TerminalWs {
    let mut stream = TcpStream::connect(&daemon.addr).expect("connect daemon");
    stream
        .set_read_timeout(Some(Duration::from_secs(30)))
        .unwrap();
    let request = format!(
        "GET /terminal?host={host} HTTP/1.1\r\nHost: {}\r\nAuthorization: Bearer {}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
        daemon.addr, daemon.token
    );
    stream.write_all(request.as_bytes()).unwrap();
    let mut headers = Vec::new();
    let mut byte = [0u8; 1];
    while !headers.ends_with(b"\r\n\r\n") {
        stream.read_exact(&mut byte).expect("WebSocket handshake");
        headers.push(byte[0]);
        assert!(headers.len() < 16_384, "handshake headers too large");
    }
    assert!(
        headers.starts_with(b"HTTP/1.1 101"),
        "terminal upgrade failed: {}",
        String::from_utf8_lossy(&headers)
    );
    loop {
        let (opcode, payload) = read_ws_frame(&mut stream);
        match opcode {
            0x1 => {
                let value: Value = serde_json::from_slice(&payload)
                    .unwrap_or_else(|_| json!({ "raw": String::from_utf8_lossy(&payload) }));
                match value["type"].as_str() {
                    Some("connected") => {
                        let terminal_id = value["terminal_id"]
                            .as_str()
                            .expect("connected frame carries terminal_id")
                            .to_string();
                        return TerminalWs {
                            stream,
                            terminal_id,
                        };
                    }
                    Some("error") => panic!("terminal connection failed: {value}"),
                    _ => {}
                }
            }
            0x2 => continue,
            0x8 => panic!("terminal closed before connecting"),
            0x9 => continue,
            _ => continue,
        }
    }
}

fn sftp_op(daemon: &TestDaemon, terminal_id: &str, body: Value) -> (u16, Value) {
    api(
        daemon,
        reqwest::Method::POST,
        &format!("/sftp/terminal/{terminal_id}"),
        Some(body),
    )
}

fn remote_entries(daemon: &TestDaemon, terminal_id: &str, path: &str) -> BTreeMap<String, u64> {
    let (status, listing) = sftp_op(
        daemon,
        terminal_id,
        json!({ "operation": "list", "path": path }),
    );
    assert_eq!(status, 200, "list {path} failed: {listing}");
    listing["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| {
            (
                entry["name"].as_str().unwrap().to_string(),
                entry["size"].as_u64().unwrap_or(0),
            )
        })
        .collect()
}

fn upload_file(
    daemon: &TestDaemon,
    terminal_id: &str,
    local: &Path,
    remote: &str,
    replace: bool,
) -> (u16, Value) {
    sftp_op(
        daemon,
        terminal_id,
        json!({
            "operation": "upload",
            "path": remote,
            "local_path": local.to_string_lossy(),
            "transfer_id": Uuid::new_v4(),
            "replace": replace,
        }),
    )
}

fn download_file(
    daemon: &TestDaemon,
    terminal_id: &str,
    remote: &str,
    local: &Path,
    replace: bool,
) -> (u16, Value) {
    sftp_op(
        daemon,
        terminal_id,
        json!({
            "operation": "download",
            "path": remote,
            "local_path": local.to_string_lossy(),
            "transfer_id": Uuid::new_v4(),
            "replace": replace,
        }),
    )
}

fn write_pattern_file(path: &Path, size: usize) -> Vec<u8> {
    let mut data = Vec::with_capacity(size);
    let mut index = 0u32;
    while data.len() < size {
        let block = format!("{index:08x}-native-p1-resume-payload\n");
        let take = block.len().min(size - data.len());
        data.extend_from_slice(&block.as_bytes()[..take]);
        index = index.wrapping_add(1);
    }
    fs::write(path, &data).expect("write pattern file");
    data
}

fn sha256_bytes(bytes: &[u8]) -> Vec<u8> {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hasher.finalize().to_vec()
}

fn start_request_with_cancel(
    addr: &str,
    token: &str,
    request_path: &str,
    body: Value,
    progress_path: String,
) -> (u16, Value, Value) {
    let addr_owned = addr.to_string();
    let token_owned = token.to_string();
    let path_owned = request_path.to_string();
    let handle = thread::spawn(move || {
        let client = api_thread_client();
        api_raw(
            &client,
            &addr_owned,
            &token_owned,
            reqwest::Method::POST,
            &path_owned,
            Some(body),
        )
    });
    let client = api_thread_client();
    let deadline = Instant::now() + Duration::from_secs(60);
    let mut last_progress = Value::Null;
    let mut cancel_sent = false;
    loop {
        if handle.is_finished() {
            break;
        }
        let (status, progress) = api_raw(
            &client,
            addr,
            token,
            reqwest::Method::GET,
            &progress_path,
            None,
        );
        if status == 200 {
            let bytes = progress["bytes"].as_u64().unwrap_or(0);
            if bytes > 0 {
                last_progress = progress;
                let (cancel_status, cancel_body) = api_raw(
                    &client,
                    addr,
                    token,
                    reqwest::Method::POST,
                    &progress_path,
                    None,
                );
                assert_eq!(cancel_status, 200, "cancel failed: {cancel_body}");
                cancel_sent = true;
                break;
            }
        }
        assert!(
            Instant::now() < deadline,
            "timed out waiting for transfer progress"
        );
        thread::sleep(Duration::from_millis(1));
    }
    let (status, response) = handle.join().expect("transfer thread panicked");
    if !cancel_sent {
        panic!("transfer finished before it could be cancelled: status={status} body={response}");
    }
    (status, response, last_progress)
}

#[test]
fn pa02_pa03_terminal_preview_and_resume() {
    let Some(fixture) = ssh_fixture() else {
        return;
    };
    let daemon = daemon_with_fixture("pa02-pa03-terminal", &fixture);
    let mut terminal = open_terminal(&daemon, "fixture");
    let id = terminal.terminal_id.clone();
    let remote_root = format!("/tmp/a2s-p1-{}", Uuid::new_v4());
    let (status, made) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "mkdir", "path": remote_root }),
    );
    assert_eq!(status, 200, "mkdir {remote_root} failed: {made}");

    let local_root = tempfile::Builder::new()
        .prefix("a2s-p1-local-")
        .tempdir()
        .expect("local temp dir");
    let local_root = local_root.path().to_path_buf();

    // ── PA02: read preview on the live terminal attachment ─────────────
    let text_body: String = (0..5_000)
        .map(|line| format!("line {line:05}: preview text stays intact\n"))
        .collect();
    let text_local = local_root.join("preview-text.txt");
    fs::write(&text_local, &text_body).unwrap();
    let text_remote = format!("{remote_root}/preview-text.txt");
    let (status, uploaded) = upload_file(&daemon, &id, &text_local, &text_remote, false);
    assert_eq!(status, 200, "prepare text upload failed: {uploaded}");
    assert_eq!(uploaded["resumed_from"], 0);
    assert_eq!(uploaded["bytes"], text_body.len() as u64);

    let (status, preview) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "read", "path": text_remote }),
    );
    assert_eq!(status, 200, "read preview failed: {preview}");
    assert_eq!(preview["ok"], true);
    assert_eq!(preview["content"], text_body);
    assert_eq!(preview["size"], text_body.len() as u64);
    assert_eq!(preview["truncated"], false);
    assert_eq!(preview["binary"], false);

    // Text cut by maxBytes: metadata only, no content.
    let (status, cut) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "read", "path": text_remote, "maxBytes": 1000 }),
    );
    assert_eq!(status, 200, "truncated read failed: {cut}");
    assert_eq!(cut["content"], Value::Null);
    assert_eq!(cut["size"], text_body.len() as u64);
    assert_eq!(cut["truncated"], true);
    assert_eq!(cut["binary"], false);

    for (max_bytes, label) in [(0u64, "zero"), (4 * 1024 * 1024 + 1, "over cap")] {
        let (status, error) = sftp_op(
            &daemon,
            &id,
            json!({ "operation": "read", "path": text_remote, "maxBytes": max_bytes }),
        );
        assert_eq!(status, 400, "maxBytes {label} must be 400: {error}");
    }

    // 2 MiB text with default 1 MiB threshold, then the 4 MiB cap boundary.
    let big_text_local = local_root.join("big-text.txt");
    let big_text = "a".repeat(2 * 1024 * 1024);
    fs::write(&big_text_local, &big_text).unwrap();
    let big_text_remote = format!("{remote_root}/big-text.txt");
    let (status, uploaded) = upload_file(&daemon, &id, &big_text_local, &big_text_remote, false);
    assert_eq!(status, 200, "prepare big text failed: {uploaded}");
    let (status, big_preview) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "read", "path": big_text_remote }),
    );
    assert_eq!(status, 200, "big preview failed: {big_preview}");
    assert_eq!(big_preview["content"], Value::Null);
    assert_eq!(big_preview["size"], big_text.len() as u64);
    assert_eq!(big_preview["truncated"], true);
    assert_eq!(big_preview["binary"], false);
    let (status, big_full) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "read", "path": big_text_remote, "maxBytes": 4 * 1024 * 1024 }),
    );
    assert_eq!(status, 200, "4 MiB boundary read failed: {big_full}");
    assert_eq!(big_full["truncated"], false);

    let binary_local = local_root.join("binary.dat");
    let binary_bytes = b"\x00\x01\x02binary-payload\xff";
    fs::write(&binary_local, binary_bytes).unwrap();
    let binary_remote = format!("{remote_root}/binary.dat");
    let (status, uploaded) = upload_file(&daemon, &id, &binary_local, &binary_remote, false);
    assert_eq!(status, 200, "prepare binary failed: {uploaded}");
    let (status, binary_preview) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "read", "path": binary_remote }),
    );
    assert_eq!(status, 200, "binary preview failed: {binary_preview}");
    assert_eq!(binary_preview["content"], Value::Null);
    assert_eq!(binary_preview["binary"], true);
    assert_eq!(binary_preview["truncated"], false);
    assert_eq!(binary_preview["size"], binary_bytes.len() as u64);

    let invalid_utf8_local = local_root.join("invalid-utf8.dat");
    fs::write(&invalid_utf8_local, [0xff, 0xfe, 0xfd, b'a']).unwrap();
    let invalid_utf8_remote = format!("{remote_root}/invalid-utf8.dat");
    let (status, _) = upload_file(
        &daemon,
        &id,
        &invalid_utf8_local,
        &invalid_utf8_remote,
        false,
    );
    assert_eq!(status, 200);
    let (status, invalid_preview) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "read", "path": invalid_utf8_remote }),
    );
    assert_eq!(
        status, 200,
        "invalid utf8 preview failed: {invalid_preview}"
    );
    assert_eq!(invalid_preview["content"], Value::Null);
    assert_eq!(invalid_preview["binary"], true);

    // Directories, missing paths and traversal-style paths are rejected.
    for (path, label) in [
        (remote_root.clone(), "directory"),
        (format!("{remote_root}/missing.txt"), "missing file"),
        (format!("{remote_root}/../etc/passwd"), "path traversal"),
    ] {
        let (status, error) = sftp_op(&daemon, &id, json!({ "operation": "read", "path": path }));
        assert_eq!(status, 400, "read {label} must be 400: {error}");
    }
    let unbound = Uuid::new_v4().to_string();
    let (status, error) = sftp_op(
        &daemon,
        &unbound,
        json!({ "operation": "read", "path": text_remote }),
    );
    assert_eq!(status, 404, "unbound terminal must be 404: {error}");

    // The terminal PTY still accepts input and produces output after previews.
    send_ws_binary(&mut terminal.stream, b"echo pty-alive-after-preview\r");
    let deadline = Instant::now() + Duration::from_secs(20);
    let mut seen = String::new();
    while !seen.contains("pty-alive-after-preview") {
        assert!(
            Instant::now() < deadline,
            "terminal produced no PTY output after previews: {seen:?}"
        );
        let (opcode, payload) = read_ws_frame(&mut terminal.stream);
        match opcode {
            0x1 => {
                let value: Value = serde_json::from_slice(&payload)
                    .unwrap_or_else(|_| json!({ "raw": String::from_utf8_lossy(&payload) }));
                assert_ne!(value["type"], "error", "terminal error: {value}");
            }
            0x2 => seen.push_str(&String::from_utf8_lossy(&payload)),
            0x8 => panic!("terminal closed unexpectedly: {seen:?}"),
            _ => {}
        }
    }
    let (status, _) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "list", "path": remote_root }),
    );
    assert_eq!(status, 200, "terminal attachment must stay usable");

    // ── PA03: upload interruption then non-zero resume ────────────────
    let upload_size = 64 * 1024 * 1024usize;
    let upload_source = local_root.join("upload-resume.bin");
    let upload_bytes = write_pattern_file(&upload_source, upload_size);
    let upload_sha = sha256_bytes(&upload_bytes);
    let upload_remote = format!("{remote_root}/uploaded-resume.bin");
    let upload_id = Uuid::new_v4();
    let progress_path = format!("/sftp/terminal/{id}/transfers/{upload_id}");
    let (status, response, progress) = start_request_with_cancel(
        &daemon.addr,
        &daemon.token,
        &format!("/sftp/terminal/{id}"),
        json!({
            "operation": "upload",
            "path": upload_remote,
            "local_path": upload_source.to_string_lossy(),
            "transfer_id": upload_id,
            "replace": false,
            "resume": true
        }),
        progress_path.clone(),
    );
    assert_eq!(status, 410, "cancelled upload must answer 410: {response}");
    assert!(progress["bytes"].as_u64().unwrap_or(0) > 0);
    assert_eq!(progress["resumed_from"], 0);
    let entries = remote_entries(&daemon, &id, &remote_root);
    let part_name = format!(".agent2ssh-{upload_id}.resume.part");
    let meta_name = format!(".agent2ssh-{upload_id}.resume.json");
    let partial_len = *entries
        .get(&part_name)
        .expect("resumed upload keeps its partial");
    assert!(partial_len > 0 && (partial_len as usize) < upload_size);
    assert!(
        entries.contains_key(&meta_name),
        "resume metadata sidecar exists"
    );
    assert!(
        !entries.contains_key("uploaded-resume.bin"),
        "formal destination is not created on interruption"
    );

    // Continue with the same transfer id and destination: only the remainder
    // is sent, starting at the partial's exact length.
    let (status, resumed) = sftp_op(
        &daemon,
        &id,
        json!({
            "operation": "upload",
            "path": upload_remote,
            "local_path": upload_source.to_string_lossy(),
            "transfer_id": upload_id,
            "replace": false,
            "resume": true
        }),
    );
    assert_eq!(status, 200, "resumed upload failed: {resumed}");
    assert_eq!(resumed["resumed_from"], partial_len);
    assert_eq!(resumed["bytes"], upload_size as u64 - partial_len);
    let entries = remote_entries(&daemon, &id, &remote_root);
    assert_eq!(
        entries.get("uploaded-resume.bin"),
        Some(&(upload_size as u64))
    );
    assert!(
        !entries.contains_key(&part_name),
        "published partial is removed"
    );
    assert!(
        !entries.contains_key(&meta_name),
        "metadata is removed after publish"
    );

    // Verify published bytes by downloading the formal destination cleanly.
    let verify_local = local_root.join("upload-verify.bin");
    let (status, downloaded) = download_file(&daemon, &id, &upload_remote, &verify_local, false);
    assert_eq!(status, 200, "verify download failed: {downloaded}");
    let verify_bytes = fs::read(&verify_local).unwrap();
    assert_eq!(sha256_bytes(&verify_bytes), upload_sha);

    // ── PA03: download interruption then non-zero resume ──────────────
    let download_dest_dir = local_root.join("download-dest");
    fs::create_dir_all(&download_dest_dir).unwrap();
    let download_id = Uuid::new_v4();
    let download_dest = download_dest_dir.join("downloaded-resume.bin");
    let progress_path = format!("/sftp/terminal/{id}/transfers/{download_id}");
    let (status, response, progress) = start_request_with_cancel(
        &daemon.addr,
        &daemon.token,
        &format!("/sftp/terminal/{id}"),
        json!({
            "operation": "download",
            "path": upload_remote,
            "local_path": download_dest.to_string_lossy(),
            "transfer_id": download_id,
            "replace": false,
            "resume": true
        }),
        progress_path,
    );
    assert_eq!(
        status, 410,
        "cancelled download must answer 410: {response}"
    );
    assert!(progress["bytes"].as_u64().unwrap_or(0) > 0);
    assert_eq!(progress["resumed_from"], 0);
    let dl_part = download_dest_dir.join(format!(".agent2ssh-{download_id}.resume.part"));
    let dl_meta = download_dest_dir.join(format!(".agent2ssh-{download_id}.resume.json"));
    let dl_len = fs::metadata(&dl_part)
        .expect("local partial exists after cancel")
        .len();
    assert!(dl_len > 0 && (dl_len as usize) < upload_size);
    assert!(dl_meta.is_file());
    assert!(
        !download_dest.exists(),
        "formal local destination absent after cancel"
    );

    let (status, resumed) = sftp_op(
        &daemon,
        &id,
        json!({
            "operation": "download",
            "path": upload_remote,
            "local_path": download_dest.to_string_lossy(),
            "transfer_id": download_id,
            "replace": false,
            "resume": true
        }),
    );
    assert_eq!(status, 200, "resumed download failed: {resumed}");
    assert_eq!(resumed["resumed_from"], dl_len);
    assert_eq!(resumed["bytes"], upload_size as u64 - dl_len);
    assert!(
        !dl_part.exists() && !dl_meta.exists(),
        "local partial/meta cleaned after publish"
    );
    assert_eq!(sha256_bytes(&fs::read(&download_dest).unwrap()), upload_sha);

    // ── PA03: source changed after interruption is rejected ───────────
    let changed_size = 32 * 1024 * 1024usize;
    let changed_source = local_root.join("changed-source.bin");
    write_pattern_file(&changed_source, changed_size);
    let changed_remote = format!("{remote_root}/changed-source.bin");
    let changed_id = Uuid::new_v4();
    let progress_path = format!("/sftp/terminal/{id}/transfers/{changed_id}");
    let (status, response, _) = start_request_with_cancel(
        &daemon.addr,
        &daemon.token,
        &format!("/sftp/terminal/{id}"),
        json!({
            "operation": "upload",
            "path": changed_remote,
            "local_path": changed_source.to_string_lossy(),
            "transfer_id": changed_id,
            "replace": false,
            "resume": true
        }),
        progress_path,
    );
    assert_eq!(
        status, 410,
        "cancelled source-change upload must answer 410: {response}"
    );
    let entries = remote_entries(&daemon, &id, &remote_root);
    let changed_part = format!(".agent2ssh-{changed_id}.resume.part");
    let before_len = *entries.get(&changed_part).unwrap();
    assert!(before_len > 0 && (before_len as usize) < changed_size);
    // Change the source on the daemon machine (size and mtime both change).
    {
        let mut file = fs::OpenOptions::new()
            .append(true)
            .open(&changed_source)
            .unwrap();
        file.write_all(b"x").unwrap();
    }
    let (status, error) = sftp_op(
        &daemon,
        &id,
        json!({
            "operation": "upload",
            "path": changed_remote,
            "local_path": changed_source.to_string_lossy(),
            "transfer_id": changed_id,
            "replace": false,
            "resume": true
        }),
    );
    assert_eq!(
        status, 409,
        "changed source must be rejected with 409: {error}"
    );
    let message = error["error"].as_str().unwrap_or_default();
    assert!(
        message.starts_with("resume_rejected:"),
        "error must carry marker: {message}"
    );
    let entries = remote_entries(&daemon, &id, &remote_root);
    assert_eq!(entries.get(&changed_part), Some(&before_len));
    assert!(!entries.contains_key("changed-source.bin"));

    // ── PA03: partial length >= source is rejected, destination untouched
    let oversize_size = 32 * 1024 * 1024usize;
    let oversize_source = local_root.join("oversize-source.bin");
    write_pattern_file(&oversize_source, oversize_size);
    let oversize_remote = format!("{remote_root}/oversize-source.bin");
    let oversize_id = Uuid::new_v4();
    let progress_path = format!("/sftp/terminal/{id}/transfers/{oversize_id}");
    let (status, response, _) = start_request_with_cancel(
        &daemon.addr,
        &daemon.token,
        &format!("/sftp/terminal/{id}"),
        json!({
            "operation": "upload",
            "path": oversize_remote,
            "local_path": oversize_source.to_string_lossy(),
            "transfer_id": oversize_id,
            "replace": false,
            "resume": true
        }),
        progress_path,
    );
    assert_eq!(
        status, 410,
        "cancelled oversized upload must answer 410: {response}"
    );
    let entries = remote_entries(&daemon, &id, &remote_root);
    assert!(entries.contains_key(&format!(".agent2ssh-{oversize_id}.resume.part")));

    // Replace the partial with a file exactly the source length while the
    // source and metadata remain unchanged.
    let grown = local_root.join("grown-partial.bin");
    {
        let file = fs::File::create(&grown).unwrap();
        file.set_len(oversize_size as u64).unwrap();
    }
    let grown_remote = format!("{remote_root}/.agent2ssh-{oversize_id}.resume.part");
    let (status, replaced) = upload_file(&daemon, &id, &grown, &grown_remote, true);
    assert_eq!(status, 200, "grow partial failed: {replaced}");
    let (status, error) = sftp_op(
        &daemon,
        &id,
        json!({
            "operation": "upload",
            "path": oversize_remote,
            "local_path": oversize_source.to_string_lossy(),
            "transfer_id": oversize_id,
            "replace": false,
            "resume": true
        }),
    );
    assert_eq!(status, 409, "partial >= source must be rejected: {error}");
    let message = error["error"].as_str().unwrap_or_default();
    assert!(message.starts_with("resume_rejected:"), "{message}");
    let entries = remote_entries(&daemon, &id, &remote_root);
    assert_eq!(
        entries.get(&format!(".agent2ssh-{oversize_id}.resume.part")),
        Some(&(oversize_size as u64))
    );
    assert!(!entries.contains_key("oversize-source.bin"));

    // ── PA03: ownership mismatch (sidecar belongs to another transfer id)
    let renamed_id = Uuid::new_v4();
    for suffix in ["part", "json"] {
        let from = format!("{remote_root}/.agent2ssh-{oversize_id}.resume.{suffix}");
        let to = format!("{remote_root}/.agent2ssh-{renamed_id}.resume.{suffix}");
        let (status, renamed) = sftp_op(
            &daemon,
            &id,
            json!({ "operation": "rename", "path": from, "to": to }),
        );
        assert_eq!(status, 200, "rename {suffix} failed: {renamed}");
    }
    let (status, error) = sftp_op(
        &daemon,
        &id,
        json!({
            "operation": "upload",
            "path": oversize_remote,
            "local_path": oversize_source.to_string_lossy(),
            "transfer_id": renamed_id,
            "replace": false,
            "resume": true
        }),
    );
    assert_eq!(status, 409, "mismatched sidecar must be rejected: {error}");
    let message = error["error"].as_str().unwrap_or_default();
    assert!(
        message.starts_with("resume_rejected:") && message.contains("transfer id"),
        "{message}"
    );
    let entries = remote_entries(&daemon, &id, &remote_root);
    assert_eq!(
        entries.get(&format!(".agent2ssh-{renamed_id}.resume.part")),
        Some(&(oversize_size as u64))
    );
    assert!(!entries.contains_key("oversize-source.bin"));

    // ── PA03: default resume=false keeps one-shot staging + failure cleanup
    let before_names: BTreeSet<String> = remote_entries(&daemon, &id, &remote_root)
        .into_keys()
        .collect();
    let plain_dest = format!("{remote_root}/plain-cancel.bin");
    let plain_id = Uuid::new_v4();
    let progress_path = format!("/sftp/terminal/{id}/transfers/{plain_id}");
    let (status, response, _) = start_request_with_cancel(
        &daemon.addr,
        &daemon.token,
        &format!("/sftp/terminal/{id}"),
        json!({
            "operation": "upload",
            "path": plain_dest,
            "local_path": upload_source.to_string_lossy(),
            "transfer_id": plain_id,
            "replace": false
        }),
        progress_path,
    );
    assert_eq!(
        status, 410,
        "cancelled non-resume upload must answer 410: {response}"
    );
    let after_names: BTreeSet<String> = remote_entries(&daemon, &id, &remote_root)
        .into_keys()
        .collect();
    assert_eq!(
        before_names, after_names,
        "resume=false must delete its staging file and leave no partial/sidecar"
    );
}
