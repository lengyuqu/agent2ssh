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
use std::time::{Duration, Instant, UNIX_EPOCH};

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

fn start_encrypted_daemon(locked: bool) -> TestDaemon {
    #[cfg(target_os = "macos")]
    let root = PathBuf::from("/tmp");
    #[cfg(not(target_os = "macos"))]
    let root = std::env::temp_dir();
    let dir = tempfile::Builder::new()
        .prefix("a2s-p1-encrypted-")
        .tempdir_in(root)
        .expect("create config dir")
        .keep();
    let token = format!("native-p1-locked-token-{}", std::process::id());
    fs::write(dir.join("daemon.token"), &token).expect("seed daemon token");

    if locked {
        // Create a legacy store only for the explicit opt-out case.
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
    }

    let addr = free_loopback_addr();
    let stderr = fs::File::create(dir.join("daemon.stderr")).expect("create daemon stderr");
    let child = Command::new(env!("CARGO_BIN_EXE_agent2ssh-daemon"))
        .env(CONFIG_DIR_ENV, &dir)
        .env("AGENT2SSH_DAEMON_ADDR", &addr)
        .env("AGENT2SSH_LOG", "warn")
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", if locked { "0" } else { "1" })
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(stderr))
        .spawn()
        .expect("spawn encrypted agent2ssh-daemon");
    let mut daemon = TestDaemon {
        child,
        dir,
        addr,
        token,
    };
    daemon
        .wait_until_serving()
        .expect("encrypted daemon /health");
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

// Windows uses a per-profile OS-protected key. These fixtures never access a
// real profile or a shared OS keyring.
#[cfg(windows)]
#[test]
fn pa01_netcatty_passwords_refresh_a_live_daemon_after_restore() {
    let daemon = start_encrypted_daemon(false);
    let backup = daemon.dir.join("backup.json");
    let import = |name: &str, expected: u16| {
        let hosts: Vec<_> = (0..2)
            .map(|i| {
                json!({
                    "id": format!("{name}-{i}"), "label": format!("{name}-{i}"),
                    "hostname":"127.0.0.1", "username":"fixture", "password":"test-marker-only"
                })
            })
            .collect();
        fs::write(&backup, json!({"hosts":hosts}).to_string()).unwrap();
        let before = snapshot_config(&daemon.dir);
        let (status, plan) = api(
            &daemon,
            reqwest::Method::POST,
            "/hosts/import-netcatty",
            Some(json!({"path": backup, "dryRun": true, "incremental":true})),
        );
        assert_eq!(status, 200);
        assert!(plan["planToken"].is_string());
        assert!(snapshot_config(&daemon.dir) == before);
        let (status, result) = api(
            &daemon,
            reqwest::Method::POST,
            "/hosts/import-netcatty",
            Some(json!({"path": backup, "incremental":true, "expectedPlan":plan["planToken"]})),
        );
        assert_eq!(status, expected, "unexpected import result for {name}");
        if expected == 200 {
            assert_eq!(result["passwordsSealed"], 2);
            let disk = fs::read_to_string(daemon.dir.join("hosts.json")).unwrap();
            assert!(!disk.contains("test-marker-only"));
            assert!(disk.contains("$agent2ssh-secret$:"));
        } else {
            assert!(snapshot_config(&daemon.dir) == before);
        }
        result
    };
    import("fresh", 200);
    import("existing", 200);
    let restored = tempfile::tempdir().unwrap();
    let seed = Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env(CONFIG_DIR_ENV, restored.path())
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .env_remove("AGENT2SSH_AUTO_UNLOCK")
        .args([
            "host",
            "add",
            "restored",
            "--host",
            "127.0.0.1",
            "--password",
            "synthetic-only",
        ])
        .output()
        .unwrap();
    assert!(seed.status.success());
    for name in ["hosts.json", "secrets.enc"] {
        fs::copy(restored.path().join(name), daemon.dir.join(name)).unwrap();
    }
    assert_eq!(import("missing", 409)["code"], "credential_key_unavailable");
    // Restoring the original protected key must work immediately, despite a
    // cached old key and a recent failed OS lookup. Never restart the daemon.
    for entry in fs::read_dir(restored.path()).unwrap().flatten() {
        let name = entry.file_name();
        let file = name.to_string_lossy();
        if file.starts_with("autounlock-") || file.ends_with(".key") {
            fs::copy(entry.path(), daemon.dir.join(&name)).unwrap();
        }
    }
    import("recovered", 200);
    let path = daemon.dir.join("hosts.json");
    let mut config: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(config["hosts"].as_array().unwrap().len(), 3);
    config["secrets_generation"] = json!(99999);
    fs::write(path, config.to_string()).unwrap();
    assert_eq!(
        import("mismatched", 409)["code"],
        "credential_pair_mismatch"
    );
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
    let locked = start_encrypted_daemon(true);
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
    assert_eq!(error["code"], "credential_automatic_disabled");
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
        "netcatty.incremental",
        "sftp.batch",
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
    start_request_with_cancel_after(addr, token, request_path, body, progress_path, 1)
}

fn start_request_with_cancel_after(
    addr: &str,
    token: &str,
    request_path: &str,
    body: Value,
    progress_path: String,
    cancel_at_bytes: u64,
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
            if bytes >= cancel_at_bytes {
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
    let (status, history) = api(
        &daemon,
        reqwest::Method::GET,
        &format!("/transfers/{download_id}"),
        None,
    );
    assert_eq!(status, 200, "{history}");
    assert_eq!(history["status"], "succeeded");
    assert_eq!(history["transfer_id"], download_id.to_string());
    assert_eq!(history["bytes"], upload_size as u64);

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

// ── PA03-R1: upload/download resume state matrix ───────────────────────────

fn local_mtime_parts(path: &Path) -> (u64, u32) {
    let delta = fs::metadata(path)
        .expect("source metadata")
        .modified()
        .expect("source mtime")
        .duration_since(UNIX_EPOCH)
        .expect("source mtime after epoch");
    (delta.as_secs(), delta.subsec_nanos())
}

fn resume_meta_json(
    key: Uuid,
    operation: &str,
    source_path: &str,
    destination_path: &str,
    source_size: u64,
    mtime: (u64, u32),
) -> Value {
    json!({
        "version": 1,
        "transfer_id": key,
        "operation": operation,
        "host": "fixture",
        "source_path": source_path,
        "destination_path": destination_path,
        "source_size": source_size,
        "source_mtime_secs": mtime.0,
        "source_mtime_nanos": mtime.1,
    })
}

fn remote_entry(daemon: &TestDaemon, terminal_id: &str, root: &str, name: &str) -> Option<Value> {
    let (status, listing) = sftp_op(
        daemon,
        terminal_id,
        json!({ "operation": "list", "path": root }),
    );
    assert_eq!(status, 200, "list {root} failed: {listing}");
    listing["entries"].as_array().and_then(|entries| {
        entries
            .iter()
            .find(|entry| entry["name"].as_str() == Some(name))
            .cloned()
    })
}

fn remote_modified_unix(daemon: &TestDaemon, terminal_id: &str, root: &str, name: &str) -> u64 {
    remote_entry(daemon, terminal_id, root, name)
        .and_then(|entry| entry["modified_unix"].as_u64())
        .unwrap_or_else(|| panic!("remote entry {name} has no modified_unix"))
}

fn remote_file_bytes(
    daemon: &TestDaemon,
    terminal_id: &str,
    remote: &str,
    scratch: &Path,
) -> Vec<u8> {
    let local = scratch.join(format!("verify-{}.bin", Uuid::new_v4()));
    let (status, reply) = download_file(daemon, terminal_id, remote, &local, false);
    assert_eq!(status, 200, "verify download {remote} failed: {reply}");
    fs::read(&local).expect("read verified download")
}

fn upload_resume_request(
    daemon: &TestDaemon,
    terminal_id: &str,
    local_source: &Path,
    remote_destination: &str,
    key: Uuid,
    replace: bool,
) -> (u16, Value) {
    sftp_op(
        daemon,
        terminal_id,
        json!({
            "operation": "upload",
            "path": remote_destination,
            "local_path": local_source.to_string_lossy(),
            "transfer_id": key,
            "replace": replace,
            "resume": true
        }),
    )
}

fn download_resume_request(
    daemon: &TestDaemon,
    terminal_id: &str,
    remote_source: &str,
    local_destination: &Path,
    key: Uuid,
    replace: bool,
) -> (u16, Value) {
    sftp_op(
        daemon,
        terminal_id,
        json!({
            "operation": "download",
            "path": remote_source,
            "local_path": local_destination.to_string_lossy(),
            "transfer_id": key,
            "replace": replace,
            "resume": true
        }),
    )
}

fn assert_resume_rejected(reply: &Value, needle: &str) {
    let message = reply["error"].as_str().unwrap_or_default();
    assert!(
        message.starts_with("resume_rejected:"),
        "expected resume_rejected, got {message:?}"
    );
    assert!(
        message.contains(needle),
        "expected {needle:?} in resume rejection, got {message:?}"
    );
}

fn assert_terminal_pty_alive(terminal: &mut TerminalWs, marker: &str) {
    send_ws_binary(&mut terminal.stream, format!("echo {marker}\r").as_bytes());
    let deadline = Instant::now() + Duration::from_secs(20);
    let mut seen = String::new();
    while !seen.contains(marker) {
        assert!(
            Instant::now() < deadline,
            "terminal produced no PTY output for {marker}: {seen:?}"
        );
        let (opcode, payload) = read_ws_frame(&mut terminal.stream);
        match opcode {
            0x1 => {
                let value: Value = serde_json::from_slice(&payload)
                    .unwrap_or_else(|_| json!({ "raw": String::from_utf8_lossy(&payload) }));
                assert_ne!(value["type"], "error", "terminal error: {value}");
            }
            0x2 => seen.push_str(&String::from_utf8_lossy(&payload)),
            0x8 => panic!("terminal closed during {marker}: {seen:?}"),
            _ => {}
        }
    }
}

#[test]
fn pa03_r1_upload_resume_matrix() {
    let Some(fixture) = ssh_fixture() else {
        return;
    };
    let daemon = daemon_with_fixture("pa03-r1-upload", &fixture);
    let mut terminal = open_terminal(&daemon, "fixture");
    let id = terminal.terminal_id.clone();
    let remote_root = format!("/tmp/a2s-pa03r1-up-{}", Uuid::new_v4());
    let (status, made) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "mkdir", "path": remote_root }),
    );
    assert_eq!(status, 200, "mkdir {remote_root} failed: {made}");
    let scratch = tempfile::Builder::new()
        .prefix("a2s-pa03r1-up-local-")
        .tempdir()
        .expect("local temp dir");
    let local_root = scratch.path().to_path_buf();

    let source = |name: &str, bytes: &[u8]| -> PathBuf {
        let path = local_root.join(format!("{name}-{}.bin", Uuid::new_v4()));
        fs::write(&path, bytes).expect("write local source");
        path
    };
    let seed_remote = |name: &str, bytes: &[u8]| -> String {
        let local = local_root.join(format!("seed-{}.bin", Uuid::new_v4()));
        fs::write(&local, bytes).expect("write remote seed source");
        let remote = format!("{remote_root}/{name}");
        let (status, reply) = upload_file(&daemon, &id, &local, &remote, false);
        assert_eq!(status, 200, "seed remote {name} failed: {reply}");
        remote
    };
    let upload_clean = |key: Uuid| -> (bool, bool) {
        let entries = remote_entries(&daemon, &id, &remote_root);
        (
            entries.contains_key(&format!(".agent2ssh-{key}.resume.part")),
            entries.contains_key(&format!(".agent2ssh-{key}.resume.json")),
        )
    };

    // 1. Fresh transfer: no partial and no metadata.
    let key = Uuid::new_v4();
    let src = source("fresh", b"hello");
    let dest_name = "fresh-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 200, "fresh resume upload failed: {reply}");
    assert_eq!(reply["bytes"], 5);
    assert_eq!(reply["resumed_from"], 0);
    assert_eq!(
        remote_file_bytes(&daemon, &id, &dest, &local_root),
        b"hello"
    );
    assert_eq!(upload_clean(key), (false, false));

    // 2 & 18. Valid zero-byte partial + matching metadata: verified existing
    // state at offset 0, and cleanup after success.
    let key = Uuid::new_v4();
    let src = source("zero-part", b"hello");
    let src_str = src.to_string_lossy().into_owned();
    let mtime = local_mtime_parts(&src);
    let dest_name = "zero-part-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    seed_remote(&format!(".agent2ssh-{key}.resume.part"), b"");
    let meta_bytes =
        serde_json::to_vec(&resume_meta_json(key, "upload", &src_str, &dest, 5, mtime)).unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 200, "zero-byte partial upload failed: {reply}");
    assert_eq!(reply["bytes"], 5);
    assert_eq!(reply["resumed_from"], 0);
    assert_eq!(
        remote_file_bytes(&daemon, &id, &dest, &local_root),
        b"hello"
    );
    assert_eq!(upload_clean(key), (false, false));

    // A matching size/mtime sidecar alone cannot establish the integrity
    // of an existing partial. The remote prefix has been overwritten.
    let key = Uuid::new_v4();
    let src = source("corrupted-prefix", b"hello");
    let dest_name = "corrupted-prefix-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    seed_remote(&format!(".agent2ssh-{key}.resume.part"), b"XX");
    let meta = serde_json::to_vec(&resume_meta_json(
        key,
        "upload",
        &src.to_string_lossy(),
        &dest,
        5,
        local_mtime_parts(&src),
    ))
    .unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta);
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 409, "{reply}");
    assert_resume_rejected(&reply, "staged content verification failed");
    assert!(remote_entry(&daemon, &id, &remote_root, dest_name).is_none());
    assert_eq!(upload_clean(key), (true, true));

    // 3. Valid one-byte partial.
    let key = Uuid::new_v4();
    let src = source("one-byte", b"hello");
    let src_str = src.to_string_lossy().into_owned();
    let mtime = local_mtime_parts(&src);
    let dest_name = "one-byte-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    seed_remote(&format!(".agent2ssh-{key}.resume.part"), b"h");
    let meta_bytes =
        serde_json::to_vec(&resume_meta_json(key, "upload", &src_str, &dest, 5, mtime)).unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 200, "one-byte partial upload failed: {reply}");
    assert_eq!(reply["bytes"], 4);
    assert_eq!(reply["resumed_from"], 1);
    assert_eq!(
        remote_file_bytes(&daemon, &id, &dest, &local_root),
        b"hello"
    );
    assert_eq!(upload_clean(key), (false, false));

    // 4. Valid large non-zero partial.
    let key = Uuid::new_v4();
    let src = local_root.join(format!("large-upload-{}.bin", Uuid::new_v4()));
    let data = write_pattern_file(&src, 300_000);
    let prefix = 123_456usize;
    let src_str = src.to_string_lossy().into_owned();
    let mtime = local_mtime_parts(&src);
    let dest_name = "large-upload-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    seed_remote(&format!(".agent2ssh-{key}.resume.part"), &data[..prefix]);
    let meta_bytes = serde_json::to_vec(&resume_meta_json(
        key,
        "upload",
        &src_str,
        &dest,
        data.len() as u64,
        mtime,
    ))
    .unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 200, "large partial upload failed: {reply}");
    assert_eq!(reply["resumed_from"], prefix as u64);
    assert_eq!(reply["bytes"], (data.len() - prefix) as u64);
    assert_eq!(remote_file_bytes(&daemon, &id, &dest, &local_root), data);
    assert_eq!(upload_clean(key), (false, false));

    // 5. Partial exists without metadata.
    let key = Uuid::new_v4();
    let src = source("no-meta", b"hello");
    let dest_name = "no-meta-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    let part_name = format!(".agent2ssh-{key}.resume.part");
    seed_remote(&part_name, b"h");
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 409, "missing metadata must be 409: {reply}");
    assert_resume_rejected(&reply, "without its metadata");
    assert!(remote_entry(&daemon, &id, &remote_root, dest_name).is_none());
    assert_eq!(
        remote_file_bytes(
            &daemon,
            &id,
            &format!("{remote_root}/{part_name}"),
            &local_root
        ),
        b"h"
    );
    assert_eq!(upload_clean(key), (true, false));

    // 6. Metadata exists without partial.
    let key = Uuid::new_v4();
    let src = source("no-part", b"hello");
    let src_str = src.to_string_lossy().into_owned();
    let mtime = local_mtime_parts(&src);
    let dest_name = "no-part-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    let meta_bytes =
        serde_json::to_vec(&resume_meta_json(key, "upload", &src_str, &dest, 5, mtime)).unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 409, "missing partial must be 409: {reply}");
    assert_resume_rejected(&reply, "metadata exists without the partial file");
    assert!(remote_entry(&daemon, &id, &remote_root, dest_name).is_none());
    assert_eq!(
        remote_file_bytes(
            &daemon,
            &id,
            &format!("{remote_root}/.agent2ssh-{key}.resume.json"),
            &local_root
        ),
        meta_bytes
    );
    assert_eq!(upload_clean(key), (false, true));

    // 7. transfer_id in metadata does not match the requested transfer id.
    let key = Uuid::new_v4();
    let other = Uuid::new_v4();
    let src = source("wrong-id", b"hello");
    let src_str = src.to_string_lossy().into_owned();
    let mtime = local_mtime_parts(&src);
    let dest_name = "wrong-id-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    seed_remote(&format!(".agent2ssh-{key}.resume.part"), b"h");
    let meta_bytes = serde_json::to_vec(&resume_meta_json(
        other, "upload", &src_str, &dest, 5, mtime,
    ))
    .unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 409, "transfer id mismatch must be 409: {reply}");
    assert_resume_rejected(&reply, "different transfer id");
    assert!(remote_entry(&daemon, &id, &remote_root, dest_name).is_none());

    // 8. Source path or destination path mismatch in metadata.
    for mismatch in ["source", "destination"] {
        let key = Uuid::new_v4();
        let src = source(&format!("path-{mismatch}"), b"hello");
        let src_str = src.to_string_lossy().into_owned();
        let mtime = local_mtime_parts(&src);
        let dest_name = format!("path-{mismatch}-dest.bin");
        let dest = format!("{remote_root}/{dest_name}");
        let recorded_src = if mismatch == "source" {
            format!("{src_str}.other")
        } else {
            src_str.clone()
        };
        let recorded_dest = if mismatch == "destination" {
            format!("{dest}.other")
        } else {
            dest.clone()
        };
        seed_remote(&format!(".agent2ssh-{key}.resume.part"), b"h");
        let meta_bytes = serde_json::to_vec(&resume_meta_json(
            key,
            "upload",
            &recorded_src,
            &recorded_dest,
            5,
            mtime,
        ))
        .unwrap();
        seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
        let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
        assert_eq!(status, 409, "{mismatch} path mismatch must be 409: {reply}");
        assert_resume_rejected(&reply, "different source or destination");
        assert!(remote_entry(&daemon, &id, &remote_root, &dest_name).is_none());
        assert_eq!(upload_clean(key), (true, true));
    }

    // 9. Source size changed after the partial was recorded.
    let key = Uuid::new_v4();
    let src = source("size-changed", b"hello");
    let src_str = src.to_string_lossy().into_owned();
    let mtime = local_mtime_parts(&src);
    let dest_name = "size-changed-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    let part_name = format!(".agent2ssh-{key}.resume.part");
    seed_remote(&part_name, b"he");
    let meta_bytes =
        serde_json::to_vec(&resume_meta_json(key, "upload", &src_str, &dest, 5, mtime)).unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
    {
        let mut file = fs::OpenOptions::new().append(true).open(&src).unwrap();
        file.write_all(b"!").unwrap();
    }
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 409, "source size change must be 409: {reply}");
    assert_resume_rejected(&reply, "source size changed");
    assert!(remote_entry(&daemon, &id, &remote_root, dest_name).is_none());
    assert_eq!(
        remote_file_bytes(
            &daemon,
            &id,
            &format!("{remote_root}/{part_name}"),
            &local_root
        ),
        b"he"
    );
    assert_eq!(upload_clean(key), (true, true));

    // 10. Source modification time changed.
    let key = Uuid::new_v4();
    let src = source("mtime-changed", b"hello");
    let src_str = src.to_string_lossy().into_owned();
    let mtime = local_mtime_parts(&src);
    let dest_name = "mtime-changed-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    seed_remote(&format!(".agent2ssh-{key}.resume.part"), b"he");
    let meta_bytes = serde_json::to_vec(&resume_meta_json(
        key,
        "upload",
        &src_str,
        &dest,
        5,
        (mtime.0 + 1, mtime.1),
    ))
    .unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 409, "source mtime change must be 409: {reply}");
    assert_resume_rejected(&reply, "modification time changed");
    assert!(remote_entry(&daemon, &id, &remote_root, dest_name).is_none());
    assert_eq!(upload_clean(key), (true, true));

    // 11 & 12. Partial length equals or exceeds the source length.
    for (label, partial) in [
        ("equal", b"hello".as_slice()),
        ("longer", b"hello!".as_slice()),
    ] {
        let key = Uuid::new_v4();
        let src = source(&format!("len-{label}"), b"hello");
        let src_str = src.to_string_lossy().into_owned();
        let mtime = local_mtime_parts(&src);
        let dest_name = format!("len-{label}-dest.bin");
        let dest = format!("{remote_root}/{dest_name}");
        seed_remote(&format!(".agent2ssh-{key}.resume.part"), partial);
        let meta_bytes =
            serde_json::to_vec(&resume_meta_json(key, "upload", &src_str, &dest, 5, mtime))
                .unwrap();
        seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
        let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
        assert_eq!(status, 409, "{label} partial must be 409: {reply}");
        assert_resume_rejected(&reply, "not smaller than");
        assert!(remote_entry(&daemon, &id, &remote_root, &dest_name).is_none());
        assert_eq!(
            remote_file_bytes(
                &daemon,
                &id,
                &format!("{remote_root}/.agent2ssh-{key}.resume.part"),
                &local_root
            ),
            partial
        );
        assert_eq!(upload_clean(key), (true, true));
    }

    // 13. Cancelled again while resuming, then final resume succeeds.
    let big_size = 32 * 1024 * 1024usize;
    let big_src = local_root.join(format!("double-cancel-{}.bin", Uuid::new_v4()));
    let big_data = write_pattern_file(&big_src, big_size);
    let big_sha = sha256_bytes(&big_data);
    let big_key = Uuid::new_v4();
    let big_dest_name = "double-cancel-dest.bin";
    let big_dest = format!("{remote_root}/{big_dest_name}");
    let progress_path = format!("/sftp/terminal/{id}/transfers/{big_key}");
    let request_path = format!("/sftp/terminal/{id}");
    let big_body = json!({
        "operation": "upload",
        "path": big_dest,
        "local_path": big_src.to_string_lossy(),
        "transfer_id": big_key,
        "replace": false,
        "resume": true
    });
    let (status, reply, first_progress) = start_request_with_cancel_after(
        &daemon.addr,
        &daemon.token,
        &request_path,
        big_body.clone(),
        progress_path.clone(),
        1,
    );
    assert_eq!(status, 410, "first cancel must be 410: {reply}");
    assert_eq!(first_progress["resumed_from"], 0);
    let first_len = *remote_entries(&daemon, &id, &remote_root)
        .get(&format!(".agent2ssh-{big_key}.resume.part"))
        .expect("partial after first cancel");
    assert!(first_len > 0 && first_len < big_size as u64);
    assert!(remote_entry(&daemon, &id, &remote_root, big_dest_name).is_none());

    let (status, reply, second_progress) = start_request_with_cancel_after(
        &daemon.addr,
        &daemon.token,
        &request_path,
        big_body,
        progress_path,
        first_len + 1,
    );
    assert_eq!(status, 410, "second cancel must be 410: {reply}");
    assert_eq!(second_progress["resumed_from"], first_len);
    assert!(second_progress["bytes"].as_u64().unwrap() > first_len);
    let second_len = *remote_entries(&daemon, &id, &remote_root)
        .get(&format!(".agent2ssh-{big_key}.resume.part"))
        .expect("partial after second cancel");
    assert!(second_len > first_len && second_len < big_size as u64);
    assert!(remote_entry(&daemon, &id, &remote_root, big_dest_name).is_none());

    let (status, resumed) =
        upload_resume_request(&daemon, &id, &big_src, &big_dest, big_key, false);
    assert_eq!(
        status, 200,
        "final resume after second cancel failed: {resumed}"
    );
    assert_eq!(resumed["resumed_from"], second_len);
    assert_eq!(resumed["bytes"], big_size as u64 - second_len);
    let final_bytes = remote_file_bytes(&daemon, &id, &big_dest, &local_root);
    assert_eq!(sha256_bytes(&final_bytes), big_sha);
    assert_eq!(upload_clean(big_key), (false, false));
    drop(big_data);

    // 14. Destination already exists and replace=false: conflict, untouched.
    let key = Uuid::new_v4();
    let src = source("conflict", b"hello");
    let src_str = src.to_string_lossy().into_owned();
    let mtime = local_mtime_parts(&src);
    let dest_name = "conflict-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    seed_remote(dest_name, b"old-target");
    seed_remote(&format!(".agent2ssh-{key}.resume.part"), b"he");
    let meta_bytes =
        serde_json::to_vec(&resume_meta_json(key, "upload", &src_str, &dest, 5, mtime)).unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, false);
    assert_eq!(status, 409, "replace=false conflict must be 409: {reply}");
    assert_eq!(
        remote_file_bytes(&daemon, &id, &dest, &local_root),
        b"old-target"
    );
    assert_eq!(upload_clean(key), (true, true));

    // 15. Destination already exists and replace=true: atomic replacement.
    let key = Uuid::new_v4();
    let src = source("replace", b"hello");
    let src_str = src.to_string_lossy().into_owned();
    let mtime = local_mtime_parts(&src);
    let dest_name = "replace-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    seed_remote(dest_name, b"old-target");
    seed_remote(&format!(".agent2ssh-{key}.resume.part"), b"he");
    let meta_bytes =
        serde_json::to_vec(&resume_meta_json(key, "upload", &src_str, &dest, 5, mtime)).unwrap();
    seed_remote(&format!(".agent2ssh-{key}.resume.json"), &meta_bytes);
    let (status, reply) = upload_resume_request(&daemon, &id, &src, &dest, key, true);
    assert_eq!(status, 200, "replace=true resume failed: {reply}");
    assert_eq!(reply["resumed_from"], 2);
    assert_eq!(reply["bytes"], 3);
    assert_eq!(
        remote_file_bytes(&daemon, &id, &dest, &local_root),
        b"hello"
    );
    assert_eq!(upload_clean(key), (false, false));

    // 16. resume=false keeps the original full-transfer behavior.
    let before_names: BTreeSet<String> = remote_entries(&daemon, &id, &remote_root)
        .into_keys()
        .collect();
    let src = source("default", b"default-flow");
    let dest_name = "default-dest.bin";
    let dest = format!("{remote_root}/{dest_name}");
    let (status, reply) = upload_file(&daemon, &id, &src, &dest, false);
    assert_eq!(status, 200, "resume=false upload failed: {reply}");
    assert_eq!(reply["bytes"], 12);
    assert_eq!(reply["resumed_from"], 0);
    assert_eq!(
        remote_file_bytes(&daemon, &id, &dest, &local_root),
        b"default-flow"
    );
    let after_names: BTreeSet<String> = remote_entries(&daemon, &id, &remote_root)
        .into_keys()
        .collect();
    let added: Vec<&String> = after_names.difference(&before_names).collect();
    assert_eq!(added, vec![&dest_name.to_string()]);

    // 17. Empty source first transfer (resume=true fresh and default path).
    for resume_mode in [true, false] {
        let src = source("empty", b"");
        let dest_name = format!("empty-dest-{resume_mode}.bin");
        let dest = format!("{remote_root}/{dest_name}");
        let key = Uuid::new_v4();
        let (status, reply) = if resume_mode {
            upload_resume_request(&daemon, &id, &src, &dest, key, false)
        } else {
            upload_file(&daemon, &id, &src, &dest, false)
        };
        assert_eq!(
            status, 200,
            "empty upload resume={resume_mode} failed: {reply}"
        );
        assert_eq!(reply["bytes"], 0);
        assert_eq!(reply["resumed_from"], 0);
        let entry =
            remote_entry(&daemon, &id, &remote_root, &dest_name).expect("empty destination exists");
        assert_eq!(entry["size"], 0);
        assert_eq!(upload_clean(key), (false, false));
    }

    // Original terminal PTY stays usable after the resume matrix.
    assert_terminal_pty_alive(&mut terminal, "pty-alive-after-upload-matrix");
}

#[test]
fn pa03_r1_download_resume_matrix() {
    let Some(fixture) = ssh_fixture() else {
        return;
    };
    let daemon = daemon_with_fixture("pa03-r1-download", &fixture);
    let mut terminal = open_terminal(&daemon, "fixture");
    let id = terminal.terminal_id.clone();
    let remote_root = format!("/tmp/a2s-pa03r1-down-{}", Uuid::new_v4());
    let (status, made) = sftp_op(
        &daemon,
        &id,
        json!({ "operation": "mkdir", "path": remote_root }),
    );
    assert_eq!(status, 200, "mkdir {remote_root} failed: {made}");
    let scratch = tempfile::Builder::new()
        .prefix("a2s-pa03r1-down-local-")
        .tempdir()
        .expect("local temp dir");
    let local_root = scratch.path().to_path_buf();

    let remote_source = |name: &str, bytes: &[u8]| -> (String, u64) {
        let local = local_root.join(format!("seed-{}.bin", Uuid::new_v4()));
        fs::write(&local, bytes).expect("write remote source seed");
        let remote = format!("{remote_root}/{name}");
        let (status, reply) = upload_file(&daemon, &id, &local, &remote, false);
        assert_eq!(status, 200, "seed remote source {name} failed: {reply}");
        let modified = remote_modified_unix(&daemon, &id, &remote_root, name);
        (remote, modified)
    };
    let replace_remote = |name: &str, bytes: &[u8]| -> String {
        let local = local_root.join(format!("replace-{}.bin", Uuid::new_v4()));
        fs::write(&local, bytes).expect("write replacement source");
        let remote = format!("{remote_root}/{name}");
        let (status, reply) = upload_file(&daemon, &id, &local, &remote, true);
        assert_eq!(status, 200, "replace remote source {name} failed: {reply}");
        remote
    };
    let local_part_name = |key: Uuid| format!(".agent2ssh-{key}.resume.part");
    let local_meta_name = |key: Uuid| format!(".agent2ssh-{key}.resume.json");
    let local_clean = |key: Uuid| -> (bool, bool) {
        (
            local_root.join(local_part_name(key)).exists(),
            local_root.join(local_meta_name(key)).exists(),
        )
    };
    let seed_local = |key: Uuid, partial: &[u8], meta: &Value| {
        fs::write(local_root.join(local_part_name(key)), partial).unwrap();
        fs::write(
            local_root.join(local_meta_name(key)),
            serde_json::to_vec(meta).unwrap(),
        )
        .unwrap();
    };

    // 1. Fresh transfer: no partial and no metadata.
    let key = Uuid::new_v4();
    let (remote, _) = remote_source("fresh-src.bin", b"hello");
    let dest = local_root.join("fresh-dest.bin");
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 200, "fresh resume download failed: {reply}");
    assert_eq!(reply["bytes"], 5);
    assert_eq!(reply["resumed_from"], 0);
    assert_eq!(fs::read(&dest).unwrap(), b"hello");
    assert_eq!(local_clean(key), (false, false));

    // 2 & 18. Valid zero-byte local partial + matching metadata, then cleanup.
    let key = Uuid::new_v4();
    let (remote, remote_mtime) = remote_source("zero-src.bin", b"hello");
    let dest = local_root.join("zero-dest.bin");
    let dest_str = dest.to_string_lossy().into_owned();
    let meta = resume_meta_json(key, "download", &remote, &dest_str, 5, (remote_mtime, 0));
    seed_local(key, b"", &meta);
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 200, "zero-byte partial download failed: {reply}");
    assert_eq!(reply["bytes"], 5);
    assert_eq!(reply["resumed_from"], 0);
    assert_eq!(fs::read(&dest).unwrap(), b"hello");
    assert_eq!(local_clean(key), (false, false));

    // 3. Valid one-byte local partial.
    let key = Uuid::new_v4();
    let (remote, remote_mtime) = remote_source("one-src.bin", b"hello");
    let dest = local_root.join("one-dest.bin");
    let dest_str = dest.to_string_lossy().into_owned();
    let meta = resume_meta_json(key, "download", &remote, &dest_str, 5, (remote_mtime, 0));
    seed_local(key, b"h", &meta);
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 200, "one-byte partial download failed: {reply}");
    assert_eq!(reply["bytes"], 4);
    assert_eq!(reply["resumed_from"], 1);
    assert_eq!(fs::read(&dest).unwrap(), b"hello");
    assert_eq!(local_clean(key), (false, false));

    // 4. Valid large non-zero local partial.
    let key = Uuid::new_v4();
    let data = write_pattern_file(&local_root.join("large-seed-source.bin"), 300_000);
    let prefix = 123_456usize;
    let (remote, remote_mtime) = remote_source("large-src.bin", &data);
    let dest = local_root.join("large-dest.bin");
    let dest_str = dest.to_string_lossy().into_owned();
    let meta = resume_meta_json(
        key,
        "download",
        &remote,
        &dest_str,
        data.len() as u64,
        (remote_mtime, 0),
    );
    seed_local(key, &data[..prefix], &meta);
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 200, "large partial download failed: {reply}");
    assert_eq!(reply["resumed_from"], prefix as u64);
    assert_eq!(reply["bytes"], (data.len() - prefix) as u64);
    assert_eq!(fs::read(&dest).unwrap(), data);
    assert_eq!(local_clean(key), (false, false));

    // 5. Partial exists without metadata.
    let key = Uuid::new_v4();
    let (remote, _) = remote_source("no-meta-src.bin", b"hello");
    let dest = local_root.join("no-meta-dest.bin");
    fs::write(local_root.join(local_part_name(key)), b"h").unwrap();
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 409, "missing metadata must be 409: {reply}");
    assert_resume_rejected(&reply, "without its metadata");
    assert!(!dest.exists());
    assert_eq!(
        fs::read(local_root.join(local_part_name(key))).unwrap(),
        b"h"
    );
    assert_eq!(local_clean(key), (true, false));

    // 6. Metadata exists without partial.
    let key = Uuid::new_v4();
    let (remote, remote_mtime) = remote_source("no-part-src.bin", b"hello");
    let dest = local_root.join("no-part-dest.bin");
    let dest_str = dest.to_string_lossy().into_owned();
    let meta = resume_meta_json(key, "download", &remote, &dest_str, 5, (remote_mtime, 0));
    let meta_bytes = serde_json::to_vec(&meta).unwrap();
    fs::write(local_root.join(local_meta_name(key)), &meta_bytes).unwrap();
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 409, "missing partial must be 409: {reply}");
    assert_resume_rejected(&reply, "metadata exists without the partial file");
    assert!(!dest.exists());
    assert_eq!(
        fs::read(local_root.join(local_meta_name(key))).unwrap(),
        meta_bytes
    );
    assert_eq!(local_clean(key), (false, true));

    // 7. transfer_id in metadata does not match the requested transfer id.
    let key = Uuid::new_v4();
    let other = Uuid::new_v4();
    let (remote, remote_mtime) = remote_source("wrong-id-src.bin", b"hello");
    let dest = local_root.join("wrong-id-dest.bin");
    let dest_str = dest.to_string_lossy().into_owned();
    let meta = resume_meta_json(other, "download", &remote, &dest_str, 5, (remote_mtime, 0));
    seed_local(key, b"h", &meta);
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 409, "transfer id mismatch must be 409: {reply}");
    assert_resume_rejected(&reply, "different transfer id");
    assert!(!dest.exists());
    assert_eq!(local_clean(key), (true, true));

    // 8. Source path or destination path mismatch in metadata.
    for mismatch in ["source", "destination"] {
        let key = Uuid::new_v4();
        let (remote, remote_mtime) = remote_source(&format!("path-{mismatch}-src.bin"), b"hello");
        let dest = local_root.join(format!("path-{mismatch}-dest.bin"));
        let dest_str = dest.to_string_lossy().into_owned();
        let recorded_src = if mismatch == "source" {
            format!("{remote}.other")
        } else {
            remote.clone()
        };
        let recorded_dest = if mismatch == "destination" {
            format!("{dest_str}.other")
        } else {
            dest_str.clone()
        };
        let meta = resume_meta_json(
            key,
            "download",
            &recorded_src,
            &recorded_dest,
            5,
            (remote_mtime, 0),
        );
        seed_local(key, b"h", &meta);
        let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
        assert_eq!(status, 409, "{mismatch} path mismatch must be 409: {reply}");
        assert_resume_rejected(&reply, "different source or destination");
        assert!(!dest.exists());
        assert_eq!(local_clean(key), (true, true));
    }

    // 9. Remote source size changed after the partial was recorded.
    let key = Uuid::new_v4();
    let (remote, remote_mtime) = remote_source("size-changed-src.bin", b"hello");
    let dest = local_root.join("size-changed-dest.bin");
    let dest_str = dest.to_string_lossy().into_owned();
    let meta = resume_meta_json(key, "download", &remote, &dest_str, 5, (remote_mtime, 0));
    seed_local(key, b"he", &meta);
    let replaced = replace_remote("size-changed-src.bin", b"hello!");
    assert_eq!(replaced, remote);
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 409, "source size change must be 409: {reply}");
    assert_resume_rejected(&reply, "source size changed");
    assert!(!dest.exists());
    assert_eq!(
        fs::read(local_root.join(local_part_name(key))).unwrap(),
        b"he"
    );
    assert_eq!(local_clean(key), (true, true));

    // 10. Source modification time changed.
    let key = Uuid::new_v4();
    let (remote, remote_mtime) = remote_source("mtime-changed-src.bin", b"hello");
    let dest = local_root.join("mtime-changed-dest.bin");
    let dest_str = dest.to_string_lossy().into_owned();
    let meta = resume_meta_json(
        key,
        "download",
        &remote,
        &dest_str,
        5,
        (remote_mtime + 1, 0),
    );
    seed_local(key, b"he", &meta);
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 409, "source mtime change must be 409: {reply}");
    assert_resume_rejected(&reply, "modification time changed");
    assert!(!dest.exists());
    assert_eq!(local_clean(key), (true, true));

    // 11 & 12. Partial length equals or exceeds the source length.
    for (label, partial) in [
        ("equal", b"hello".as_slice()),
        ("longer", b"hello!".as_slice()),
    ] {
        let key = Uuid::new_v4();
        let (remote, remote_mtime) = remote_source(&format!("len-{label}-src.bin"), b"hello");
        let dest = local_root.join(format!("len-{label}-dest.bin"));
        let dest_str = dest.to_string_lossy().into_owned();
        let meta = resume_meta_json(key, "download", &remote, &dest_str, 5, (remote_mtime, 0));
        seed_local(key, partial, &meta);
        let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
        assert_eq!(status, 409, "{label} partial must be 409: {reply}");
        assert_resume_rejected(&reply, "not smaller than");
        assert!(!dest.exists());
        assert_eq!(
            fs::read(local_root.join(local_part_name(key))).unwrap(),
            partial
        );
        assert_eq!(local_clean(key), (true, true));
    }

    // 13. Cancelled again while resuming, then final resume succeeds.
    let big_size = 32 * 1024 * 1024usize;
    let big_local = local_root.join("double-cancel-remote-source.bin");
    let big_data = write_pattern_file(&big_local, big_size);
    let big_sha = sha256_bytes(&big_data);
    let big_remote_name = "double-cancel-src.bin";
    let big_remote = format!("{remote_root}/{big_remote_name}");
    let (status, uploaded) = upload_file(&daemon, &id, &big_local, &big_remote, false);
    assert_eq!(
        status, 200,
        "seed 32 MiB download source failed: {uploaded}"
    );
    let big_key = Uuid::new_v4();
    let big_dest = local_root.join("double-cancel-dest.bin");
    let progress_path = format!("/sftp/terminal/{id}/transfers/{big_key}");
    let request_path = format!("/sftp/terminal/{id}");
    let big_body = json!({
        "operation": "download",
        "path": big_remote,
        "local_path": big_dest.to_string_lossy(),
        "transfer_id": big_key,
        "replace": false,
        "resume": true
    });
    let (status, reply, first_progress) = start_request_with_cancel_after(
        &daemon.addr,
        &daemon.token,
        &request_path,
        big_body.clone(),
        progress_path.clone(),
        1,
    );
    assert_eq!(status, 410, "first download cancel must be 410: {reply}");
    assert_eq!(first_progress["resumed_from"], 0);
    let first_len = fs::metadata(local_root.join(local_part_name(big_key)))
        .expect("local partial after first cancel")
        .len();
    assert!(first_len > 0 && first_len < big_size as u64);
    assert!(!big_dest.exists());

    let (status, reply, second_progress) = start_request_with_cancel_after(
        &daemon.addr,
        &daemon.token,
        &request_path,
        big_body,
        progress_path,
        first_len + 1,
    );
    assert_eq!(status, 410, "second download cancel must be 410: {reply}");
    assert_eq!(second_progress["resumed_from"], first_len);
    assert!(second_progress["bytes"].as_u64().unwrap() > first_len);
    let second_len = fs::metadata(local_root.join(local_part_name(big_key)))
        .expect("local partial after second cancel")
        .len();
    assert!(second_len > first_len && second_len < big_size as u64);
    assert!(!big_dest.exists());

    let (status, resumed) =
        download_resume_request(&daemon, &id, &big_remote, &big_dest, big_key, false);
    assert_eq!(status, 200, "final download resume failed: {resumed}");
    assert_eq!(resumed["resumed_from"], second_len);
    assert_eq!(resumed["bytes"], big_size as u64 - second_len);
    assert_eq!(sha256_bytes(&fs::read(&big_dest).unwrap()), big_sha);
    assert_eq!(local_clean(big_key), (false, false));
    drop(big_data);

    // 14. Destination already exists and replace=false: conflict, untouched.
    let key = Uuid::new_v4();
    let (remote, remote_mtime) = remote_source("conflict-src.bin", b"hello");
    let dest = local_root.join("conflict-dest.bin");
    fs::write(&dest, b"old-target").unwrap();
    let dest_str = dest.to_string_lossy().into_owned();
    let meta = resume_meta_json(key, "download", &remote, &dest_str, 5, (remote_mtime, 0));
    seed_local(key, b"he", &meta);
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, false);
    assert_eq!(status, 409, "replace=false conflict must be 409: {reply}");
    assert_eq!(fs::read(&dest).unwrap(), b"old-target");
    assert_eq!(local_clean(key), (true, true));

    // 15. Destination already exists and replace=true: atomic replacement.
    let key = Uuid::new_v4();
    let (remote, remote_mtime) = remote_source("replace-src.bin", b"hello");
    let dest = local_root.join("replace-dest.bin");
    fs::write(&dest, b"old-target").unwrap();
    let dest_str = dest.to_string_lossy().into_owned();
    let meta = resume_meta_json(key, "download", &remote, &dest_str, 5, (remote_mtime, 0));
    seed_local(key, b"he", &meta);
    let (status, reply) = download_resume_request(&daemon, &id, &remote, &dest, key, true);
    assert_eq!(status, 200, "replace=true resume failed: {reply}");
    assert_eq!(reply["resumed_from"], 2);
    assert_eq!(reply["bytes"], 3);
    assert_eq!(fs::read(&dest).unwrap(), b"hello");
    assert_eq!(local_clean(key), (false, false));

    // 16. resume=false keeps the original full-transfer behavior and cleanup.
    let default_dir = local_root.join("default-download-dir");
    fs::create_dir_all(&default_dir).unwrap();
    let (remote, _) = remote_source("default-src.bin", b"default-flow");
    let dest = default_dir.join("default-dest.bin");
    let (status, reply) = download_file(&daemon, &id, &remote, &dest, false);
    assert_eq!(status, 200, "resume=false download failed: {reply}");
    assert_eq!(reply["bytes"], 12);
    assert_eq!(reply["resumed_from"], 0);
    assert_eq!(fs::read(&dest).unwrap(), b"default-flow");
    let names: BTreeSet<String> = fs::read_dir(&default_dir)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert_eq!(names, BTreeSet::from(["default-dest.bin".to_string()]));

    // 17. Empty source first transfer (resume=true fresh and default path).
    let (empty_remote, _) = remote_source("empty-src.bin", b"");
    for resume_mode in [true, false] {
        let key = Uuid::new_v4();
        let dest = local_root.join(format!("empty-dest-{resume_mode}.bin"));
        let (status, reply) = if resume_mode {
            download_resume_request(&daemon, &id, &empty_remote, &dest, key, false)
        } else {
            download_file(&daemon, &id, &empty_remote, &dest, false)
        };
        assert_eq!(
            status, 200,
            "empty download resume={resume_mode} failed: {reply}"
        );
        assert_eq!(reply["bytes"], 0);
        assert_eq!(reply["resumed_from"], 0);
        assert_eq!(fs::metadata(&dest).unwrap().len(), 0);
        assert_eq!(local_clean(key), (false, false));
    }

    // Original terminal PTY stays usable after the resume matrix.
    assert_terminal_pty_alive(&mut terminal, "pty-alive-after-download-matrix");
}

#[test]
fn batch4_netcatty_http_and_cli_preview_share_the_same_bound_plan() {
    let daemon = TestDaemon::start("batch4-import-http");
    let backup = daemon.dir.join("batch4.json");
    fs::write(
        &backup,
        json!({"hosts":[
            {"id":"a","label":"alpha","hostname":"192.0.2.10","username":"fixture"},
            {"id":"b","label":"beta","hostname":"192.0.2.11","username":"fixture"}
        ]})
        .to_string(),
    )
    .unwrap();
    let request = json!({"path":backup,"dryRun":true,"incremental":true,"skipCredentials":true});
    let (status, http) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(request.clone()),
    );
    assert_eq!(status, 200, "{http}");
    assert!(!daemon.dir.join("hosts.json").exists());
    let out = std::process::Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env("AGENT2SSH_CONFIG_DIR", &daemon.dir)
        .env("AGENT2SSH_SECRETS_BACKEND", "memory")
        .args(["host", "import-netcatty"])
        .arg(&backup)
        .args(["--incremental", "--dry-run", "--skip-credentials", "--json"])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let cli: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(cli, http);
    let token = http["planToken"].as_str().unwrap();
    let (status, applied) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(
            json!({"path":backup,"incremental":true,"skipCredentials":true,"expectedPlan":token,"selectedIndices":[0]}),
        ),
    );
    assert_eq!(status, 200, "{applied}");
    assert_eq!(applied["hostsImported"], json!(["alpha"]));
    assert_eq!(applied["hostsNotSelected"], json!([1]));
    let (status, stale) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(
            json!({"path":backup,"incremental":true,"skipCredentials":true,"expectedPlan":token,"selectedIndices":[1]}),
        ),
    );
    assert_eq!(status, 409, "{stale}");
    assert_eq!(stale["code"], "import_plan_changed");
    let (_, fresh) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(request),
    );
    let (status, applied) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(
            json!({"path":backup,"incremental":true,"skipCredentials":true,"expectedPlan":fresh["planToken"],"selectedIndices":[1]}),
        ),
    );
    assert_eq!(status, 200, "{applied}");
    assert_eq!(applied["hostsImported"], json!(["beta"]));
}

#[test]
fn batch4_review_origin_follows_rename_but_does_not_claim_a_reused_deleted_alias() {
    let daemon = TestDaemon::start("origin-rename");
    let file = daemon.dir.join("source.json");
    let mut payload = json!({"hosts":[{"id":"a","label":"original","hostname":"192.0.2.1"}]});
    let save = |payload: &Value| fs::write(&file, payload.to_string()).unwrap();
    save(&payload);
    let preview = || {
        let (status, value) = api(
            &daemon,
            reqwest::Method::POST,
            "/hosts/import-netcatty",
            Some(json!({"path":file,"dryRun":true,"incremental":true,"skipCredentials":true})),
        );
        assert_eq!(status, 200, "{value}");
        value
    };
    let apply = |token: &Value| {
        api(
            &daemon,
            reqwest::Method::POST,
            "/hosts/import-netcatty",
            Some(
                json!({"path":file,"incremental":true,"skipCredentials":true,"expectedPlan":token}),
            ),
        )
    };
    let first = preview();
    assert_eq!(apply(&first["planToken"]).0, 200);
    let (_, before) = api(&daemon, reqwest::Method::GET, "/hosts", None);
    let mut updated = before[0].clone();
    updated["name"] = json!("renamed");
    let (status, value) = api(
        &daemon,
        reqwest::Method::PUT,
        "/hosts",
        Some(
            json!({"intent":"update","original_name":"original","expected":before[0],"host":updated}),
        ),
    );
    assert_eq!(status, 200, "{value}");
    payload["hosts"][0]["hostname"] = json!("192.0.2.2");
    save(&payload);
    let changed = preview();
    assert_eq!(changed["hostsUpdated"], json!(["renamed"]));
    assert_eq!(
        changed["hostsDispositions"][0]["target"]["alias"],
        "renamed"
    );
    // An edit to the source after preview must fail without changing the target.
    payload["hosts"][0]["hostname"] = json!("192.0.2.3");
    save(&payload);
    let (status, error) = apply(&changed["planToken"]);
    assert_eq!(status, 409);
    assert_eq!(error["code"], "import_plan_changed");
    let (_, hosts) = api(&daemon, reqwest::Method::GET, "/hosts", None);
    assert_eq!(hosts[0]["host"], "192.0.2.1");
    let fresh = preview();
    assert_eq!(apply(&fresh["planToken"]).0, 200);
    assert_eq!(
        api(&daemon, reqwest::Method::DELETE, "/hosts/renamed", None).0,
        200
    );
    let (_, config): (u16, Value) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts",
        Some(json!({"name":"original","host":"198.51.100.9"})),
    );
    assert_eq!(config["host"], "198.51.100.9", "{config}");
    let again = preview();
    assert_eq!(again["hostsConflicts"], json!([0]));
    assert_eq!(
        again["hostsDispositions"][0]["target"]["hostname"],
        "198.51.100.9"
    );
    let (status, copied) = api(
        &daemon,
        reqwest::Method::POST,
        "/hosts/import-netcatty",
        Some(
            json!({"path":file,"incremental":true,"skipCredentials":true,
                    "expectedPlan":again["planToken"],"selectedIndices":[0],"copyConflicts":[0]}),
        ),
    );
    assert_eq!(status, 200, "{copied}");
    assert_eq!(copied["hostsImported"], json!(["original-2"]));
    let repeat = preview();
    assert_eq!(repeat["hostsImported"], json!([]));
    assert_eq!(repeat["hostsSkippedExisting"], json!(["original-2"]));
}

#[cfg(unix)]
#[test]
fn m4_05_advanced_sftp_on_real_terminal_and_local_shell_inventory() {
    use std::os::unix::fs::PermissionsExt;
    let Some(root) = std::env::var_os("AGENT2SSH_TEST_ADVANCED_ROOT") else {
        eprintln!("skipping: use advanced-sftp-fixture.py to create an isolated loopback profile");
        return;
    };
    let root = std::path::PathBuf::from(root).canonicalize().unwrap();
    assert!(root.starts_with("/private/tmp") || root.starts_with("/tmp"));
    assert!(root
        .parent()
        .unwrap()
        .file_name()
        .unwrap()
        .to_string_lossy()
        .starts_with("a2adv-"));
    let fixture = ssh_fixture().expect("isolated SSH fixture");
    assert_eq!(fixture.host, "127.0.0.1");
    let daemon = daemon_with_fixture("m4-05-advanced", &fixture);
    let ssh = open_terminal(&daemon, "fixture");
    let route = format!("/sftp/terminal/{}/advanced", ssh.terminal_id);
    let file = root.join("with space 文本.txt");
    let sibling = root.join("second.txt");
    let link = root.join("link 中文");
    let current_mode =
        |path: &std::path::Path| fs::metadata(path).unwrap().permissions().mode() & 0o7777;
    let post = |body| api(&daemon, reqwest::Method::POST, &route, Some(body));

    let (status, health) = api(&daemon, reqwest::Method::GET, "/health", None);
    assert_eq!(status, 200);
    for capability in ["sftp.terminal.advanced", "local-environments.shells"] {
        assert!(health["capabilities"]
            .as_array()
            .unwrap()
            .contains(&json!(capability)));
    }
    let (status, environments) = api(&daemon, reqwest::Method::GET, "/local-environments", None);
    assert_eq!(status, 200);
    assert_eq!(environments["default_execution_shell"], "/bin/sh");
    assert!(environments["login_shell"]
        .as_str()
        .is_some_and(|path| path.starts_with('/')));
    assert!(environments["shells"]
        .as_array()
        .unwrap()
        .iter()
        .any(|shell| shell["path"] == "/bin/sh"));
    assert!(environments["environments"]
        .as_array()
        .unwrap()
        .iter()
        .any(|row| {
            row["id"] == "local:sh" && row["available"] == true && row["program"] == "/bin/sh"
        }));
    let (status, executed) = api(
        &daemon,
        reqwest::Method::POST,
        "/local-exec",
        Some(json!({
            "host":"local:sh", "command":"printf '%s' 'fixture-shell-selected'"
        })),
    );
    assert_eq!(status, 200, "{executed}");
    assert_eq!(executed["stdout"], "fixture-shell-selected");

    let selected = || {
        let (status, stats) = post(json!({"operation":"stat","paths":[file,sibling]}));
        assert_eq!(status, 200, "{stats}");
        let entries = stats["entries"].as_array().unwrap();
        assert_eq!(entries[0]["metadata"]["name"], "with space 文本.txt");
        assert_eq!(entries[0]["target"]["mode"], current_mode(&file));
        assert_eq!(entries[1]["target"]["mode"], current_mode(&sibling));
        entries
            .iter()
            .map(|item| item["target"].clone())
            .collect::<Vec<Value>>()
    };
    let (status, found) = post(json!({"operation":"search","path":root,"pattern":"*.txt"}));
    assert_eq!(status, 200, "{found}");
    assert_eq!(found["entries"].as_array().unwrap().len(), 3);
    assert!(found["entries"]
        .as_array()
        .unwrap()
        .iter()
        .any(|row| row["path"] == json!(file)));
    let (status, linked) = post(json!({"operation":"readlink","path":link}));
    assert_eq!(status, 200, "{linked}");
    assert_eq!(linked["link_target"], "with space 文本.txt");
    let (status, resolved) = post(json!({"operation":"resolve","path":link}));
    assert_eq!(status, 200, "{resolved}");
    assert_eq!(resolved["path"], json!(file));

    fs::write(
        daemon.dir.join("approval_policies.toml"),
        "[[policies]]\nname = 'advanced chmod fixture'\nhosts = ['fixture']\ncommand_pattern = 'sftp chmod *'\nrequires_approval = true\nttl_secs = 30\n",
    ).unwrap();
    let prepare = |route: &str, targets: Vec<Value>, mode: u32| {
        let addr = daemon.addr.clone();
        let token = daemon.token.clone();
        let route = route.to_owned();
        thread::spawn(move || {
            api_raw(
                &api_thread_client(),
                &addr,
                &token,
                reqwest::Method::POST,
                &route,
                Some(json!({
                    "operation":"prepare_chmod","targets":targets,"mode":mode
                })),
            )
        })
    };
    let decide = |name: &str, verb: &str| {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let (status, rows) = api(&daemon, reqwest::Method::GET, "/approvals", None);
            assert_eq!(status, 200);
            if let Some(row) = rows.as_array().unwrap().iter().find(|row| {
                row["status"] == "pending"
                    && row["command"]
                        .as_str()
                        .is_some_and(|command| command.contains(name))
            }) {
                let id = row["id"].as_str().unwrap();
                let (status, body) = api(
                    &daemon,
                    reqwest::Method::POST,
                    &format!("/approvals/{id}/{verb}"),
                    None,
                );
                assert_eq!(status, 200, "{body}");
                break;
            }
            assert!(
                Instant::now() < deadline,
                "missing chmod approval for {name}"
            );
            thread::sleep(Duration::from_millis(35));
        }
    };
    let first_targets = selected();
    let denied = prepare(&route, first_targets.clone(), 0o640);
    decide("with space 文本", "reject");
    let (status, denied) = denied.join().unwrap();
    assert!((400..500).contains(&status), "{denied}");
    assert!(denied["grant"].is_null());
    assert_eq!(
        (current_mode(&file), current_mode(&sibling)),
        (0o644, 0o644)
    );

    let stale = prepare(&route, first_targets, 0o640);
    decide("with space 文本", "approve");
    decide("second.txt", "approve");
    let (status, stale) = stale.join().unwrap();
    assert_eq!(status, 200, "{stale}");
    assert_eq!(
        (current_mode(&file), current_mode(&sibling)),
        (0o644, 0o644)
    );
    fs::set_permissions(&sibling, fs::Permissions::from_mode(0o600)).unwrap();
    let (status, refused) = post(json!({"operation":"commit_chmod","grant":stale["grant"]}));
    assert_eq!(status, 409, "{refused}");
    assert_eq!(
        (current_mode(&file), current_mode(&sibling)),
        (0o644, 0o600)
    );

    let prepared = prepare(&route, selected(), 0o640);
    decide("with space 文本", "approve");
    decide("second.txt", "approve");
    let (status, grant) = prepared.join().unwrap();
    assert_eq!(status, 200, "{grant}");
    let commit = json!({"operation":"commit_chmod","grant":grant["grant"]});
    let (status, changed) = post(commit.clone());
    assert_eq!(status, 200, "{changed}");
    assert_eq!(changed["items"].as_array().unwrap().len(), 2);
    assert!(changed["items"]
        .as_array()
        .unwrap()
        .iter()
        .all(|item| item["verified"] == true));
    assert_eq!(post(commit).0, 409, "single-use grant");
    assert_eq!(
        (current_mode(&file), current_mode(&sibling)),
        (0o640, 0o640)
    );

    let route_targets = selected();
    let changed_route = prepare(&route, route_targets.clone(), 0o600);
    let host_path = daemon.dir.join("hosts.json");
    let original = fs::read(&host_path).unwrap();
    let mut config: Value = serde_json::from_slice(&original).unwrap();
    config["hosts"][0]["port"] = json!(1u16);
    // Wait for the first approval to exist before changing the alias route.
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let (_, rows) = api(&daemon, reqwest::Method::GET, "/approvals", None);
        if rows
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["status"] == "pending")
        {
            break;
        }
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(35));
    }
    let replacement = daemon.dir.join("hosts-replaced.json");
    fs::write(&replacement, serde_json::to_vec(&config).unwrap()).unwrap();
    fs::rename(&replacement, &host_path).unwrap();
    decide("with space 文本", "approve");
    let (status, stopped) = changed_route.join().unwrap();
    assert_eq!(status, 410, "{stopped}");
    assert!(stopped["grant"].is_null());
    assert_eq!(
        (current_mode(&file), current_mode(&sibling)),
        (0o640, 0o640)
    );
    drop(ssh);
    let deadline = Instant::now() + Duration::from_secs(3);
    while post(json!({"operation":"stat","paths":[file]})).0 != 404 {
        assert!(
            Instant::now() < deadline,
            "terminal attachment was not retired"
        );
        thread::sleep(Duration::from_millis(30));
    }

    fs::write(&replacement, original).unwrap();
    fs::rename(&replacement, &host_path).unwrap();
    let reopened = open_terminal(&daemon, "fixture");
    let fresh_route = format!("/sftp/terminal/{}/advanced", reopened.terminal_id);
    let pending = prepare(&fresh_route, route_targets, 0o600);
    decide("with space 文本", "approve");
    decide("second.txt", "approve");
    let (status, old_grant) = pending.join().unwrap();
    assert_eq!(status, 200, "{old_grant}");
    assert_eq!(
        (current_mode(&file), current_mode(&sibling)),
        (0o640, 0o640)
    );
    drop(reopened);
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        let (status, _) = api(
            &daemon,
            reqwest::Method::POST,
            &fresh_route,
            Some(json!({"operation":"stat","paths":[file]})),
        );
        if status == 404 {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "terminal attachment was not retired"
        );
        thread::sleep(Duration::from_millis(30));
    }
    let (status, failure) = api(
        &daemon,
        reqwest::Method::POST,
        &fresh_route,
        Some(json!({"operation":"commit_chmod","grant":old_grant["grant"]})),
    );
    assert_eq!(status, 404, "{failure}");
    assert_eq!(
        (current_mode(&file), current_mode(&sibling)),
        (0o640, 0o640)
    );
}
