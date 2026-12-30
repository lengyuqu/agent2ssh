#![cfg(feature = "daemon")]

//! Real-daemon contract tests for the P3 shared contracts (PA14, PA11, PA12,
//! PA10, PA05), the PA06 MCP fixes and the PM14 preview/execute definition
//! binding. Every test spawns its own real `agent2ssh-daemon` with an isolated
//! config directory and HOME; nothing touches the user's daily profile.

mod common;

use std::collections::BTreeMap;
use std::fs;
use std::io::Read;
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use common::daemon::{free_loopback_addr, TestDaemon};
use serde_json::{json, Value};

const CONFIG_DIR_ENV: &str = "AGENT2SSH_CONFIG_DIR";
const DAEMON_BINARY: &str = env!("CARGO_BIN_EXE_agent2ssh-daemon");
const MCP_BINARY: &str = env!("CARGO_BIN_EXE_agent2ssh-mcp");
const CLI_BINARY: &str = env!("CARGO_BIN_EXE_agent2ssh");

#[derive(Clone)]
struct DaemonOptions {
    memory_backend: bool,
    path: Option<String>,
    extra_env: Vec<(String, String)>,
    exe: Option<PathBuf>,
    locked_encrypted: bool,
}

impl Default for DaemonOptions {
    fn default() -> Self {
        Self {
            memory_backend: true,
            path: None,
            extra_env: Vec::new(),
            exe: None,
            locked_encrypted: false,
        }
    }
}

struct IsolatedDaemon {
    daemon: TestDaemon,
    home: PathBuf,
    root: PathBuf,
    options: DaemonOptions,
}

impl IsolatedDaemon {
    fn start(label: &str) -> Self {
        Self::start_with(label, DaemonOptions::default())
    }

    fn start_with(label: &str, options: DaemonOptions) -> Self {
        #[cfg(target_os = "macos")]
        let base = PathBuf::from("/tmp");
        #[cfg(not(target_os = "macos"))]
        let base = std::env::temp_dir();
        let root = tempfile::Builder::new()
            .prefix(&format!("a2s-p3-{label}-"))
            .tempdir_in(base)
            .expect("create temp root")
            .keep();
        let config_dir = root.join("config");
        let home = root.join("home");
        fs::create_dir_all(&config_dir).expect("create config dir");
        fs::create_dir_all(&home).expect("create home");
        let token = format!("native-p3-token-{label}-{}", std::process::id());
        fs::write(config_dir.join("daemon.token"), &token).expect("seed daemon.token");
        if options.locked_encrypted {
            let init = Command::new(CLI_BINARY)
                .env(CONFIG_DIR_ENV, &config_dir)
                .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
                .env("AGENT2SSH_AUTO_UNLOCK", "0")
                .env_remove("AGENT2SSH_MASTER_PASSWORD")
                .args(["secrets", "set-password", "--password", "fixture-master-pw"])
                .output()
                .expect("initialize encrypted secret store");
            assert!(
                init.status.success(),
                "could not initialize encrypted store: {}",
                String::from_utf8_lossy(&init.stderr)
            );
        }
        let addr = free_loopback_addr();
        let child = spawn_daemon(&config_dir, &addr, &home, &options);
        let mut daemon = TestDaemon {
            child,
            dir: config_dir,
            addr,
            token,
        };
        daemon.wait_until_serving().expect("daemon /health");
        Self {
            daemon,
            home,
            root,
            options,
        }
    }

    fn restart(&mut self) {
        let previous_pid = self.daemon.child.id();
        #[cfg(unix)]
        {
            let _ = Command::new("/bin/kill")
                .args(["-TERM", &previous_pid.to_string()])
                .status();
            let deadline = Instant::now() + Duration::from_secs(10);
            loop {
                match self.daemon.child.try_wait() {
                    Ok(Some(_)) => break,
                    _ if Instant::now() >= deadline => {
                        let _ = self.daemon.child.kill();
                        let _ = self.daemon.child.wait();
                        break;
                    }
                    _ => std::thread::sleep(Duration::from_millis(50)),
                }
            }
        }
        // Windows has no SIGTERM handler and a TerminateProcess leaves the
        // versioned instance record behind, so the next daemon correctly
        // refuses to publish over it. Restart the way the product does: ask
        // this exact child to drain with an authenticated /shutdown naming its
        // PID, wait for its own exit status, then start again on the same
        // config directory and credentials. On timeout, kill only the child
        // this test spawned and report what it printed.
        #[cfg(not(unix))]
        {
            let response = self
                .daemon
                .client()
                .post(self.daemon.url("/shutdown"))
                .bearer_auth(&self.daemon.token)
                .json(&serde_json::json!({ "expect_pid": previous_pid }))
                .send()
                .unwrap_or_else(|error| {
                    panic!("POST /shutdown for daemon pid {previous_pid} failed: {error}")
                });
            let status = response.status();
            let body = response.text().unwrap_or_default();
            assert!(
                status.is_success(),
                "POST /shutdown for daemon pid {previous_pid} was refused ({status}): {body}"
            );
            let receipt: Value = serde_json::from_str(&body).unwrap_or_else(|error| {
                panic!(
                    "POST /shutdown returned invalid JSON for pid {previous_pid}: {error}: {body}"
                )
            });
            assert_eq!(receipt["ok"], true, "shutdown receipt: {receipt}");
            assert_eq!(
                receipt["checked_pid"],
                serde_json::json!(previous_pid),
                "shutdown receipt must name the checked PID: {receipt}"
            );
            let deadline = Instant::now() + Duration::from_secs(10);
            let exit = loop {
                match self.daemon.child.try_wait() {
                    Ok(Some(status)) => break status,
                    Ok(None) if Instant::now() < deadline => {
                        std::thread::sleep(Duration::from_millis(50))
                    }
                    Ok(None) => {
                        let _ = self.daemon.child.kill();
                        let _ = self.daemon.child.wait();
                        let stderr = fs::read_to_string(self.daemon.dir.join("daemon.stderr"))
                            .unwrap_or_default();
                        panic!(
                            "daemon pid {previous_pid} did not exit within 10s of an accepted \
                             /shutdown; killed only the test-owned child; stderr: {}",
                            stderr.trim()
                        );
                    }
                    Err(error) => {
                        let stderr = fs::read_to_string(self.daemon.dir.join("daemon.stderr"))
                            .unwrap_or_default();
                        panic!(
                            "could not observe daemon pid {previous_pid} after /shutdown: \
                             {error}; stderr: {}",
                            stderr.trim()
                        );
                    }
                }
            };
            let stderr =
                fs::read_to_string(self.daemon.dir.join("daemon.stderr")).unwrap_or_default();
            assert!(
                exit.success(),
                "daemon pid {previous_pid} did not exit cleanly after /shutdown: \
                 {exit}; stderr: {}",
                stderr.trim()
            );
            let instance = self.daemon.dir.join("daemon.instance.json");
            assert!(
                !instance.exists(),
                "a normal shutdown must remove {} before restart",
                instance.display()
            );
            assert!(
                !self.daemon.dir.join("daemon.pid").exists(),
                "a normal shutdown must remove daemon.pid before restart"
            );
        }
        self.daemon.addr = free_loopback_addr();
        self.daemon.child = spawn_daemon(
            &self.daemon.dir,
            &self.daemon.addr,
            &self.home,
            &self.options,
        );
        assert_ne!(
            self.daemon.child.id(),
            previous_pid,
            "restart must spawn a new daemon process"
        );
        self.daemon
            .wait_until_serving()
            .expect("daemon /health after restart");
    }

    fn seed_scoped_token(&self) -> &'static str {
        let token = "native-p3-scoped-token";
        fs::write(
            self.daemon.dir.join("daemon_tokens.toml"),
            format!(
                "[[tokens]]\ntoken = \"{token}\"\n[tokens.scope]\nallowed_hosts = [\"local\"]\n"
            ),
        )
        .expect("write scoped tokens");
        token
    }
}

impl Drop for IsolatedDaemon {
    fn drop(&mut self) {
        let _ = self.daemon.child.kill();
        let _ = self.daemon.child.wait();
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn spawn_daemon(config_dir: &Path, addr: &str, home: &Path, options: &DaemonOptions) -> Child {
    assert!(
        Path::new(MCP_BINARY).is_file(),
        "agent2ssh-mcp was not built"
    );
    let stderr = fs::File::create(config_dir.join("daemon.stderr")).expect("create daemon stderr");
    let exe = options
        .exe
        .clone()
        .unwrap_or_else(|| PathBuf::from(DAEMON_BINARY));
    let mut command = Command::new(exe);
    command
        .env(CONFIG_DIR_ENV, config_dir)
        .env("AGENT2SSH_DAEMON_ADDR", addr)
        .env("AGENT2SSH_LOG", "warn")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(stderr));
    if options.locked_encrypted {
        command
            .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
            .env("AGENT2SSH_AUTO_UNLOCK", "0")
            .env_remove("AGENT2SSH_MASTER_PASSWORD");
    } else if options.memory_backend {
        command.env("AGENT2SSH_SECRETS_BACKEND", "memory");
    }
    #[cfg(unix)]
    {
        command.env("HOME", home).env("SHELL", "/bin/zsh");
        command.env(
            "PATH",
            options
                .path
                .as_deref()
                .unwrap_or("/usr/bin:/bin:/usr/sbin:/sbin"),
        );
    }
    #[cfg(not(unix))]
    let _ = home;
    for (key, value) in &options.extra_env {
        command.env(key, value);
    }
    command.spawn().expect("spawn agent2ssh-daemon")
}

fn api(
    daemon: &TestDaemon,
    token: &str,
    method: &str,
    path: &str,
    body: Option<Value>,
) -> (u16, Value) {
    let mut request = daemon
        .client()
        .request(method.parse().expect("http method"), daemon.url(path))
        .bearer_auth(token);
    if let Some(body) = body {
        request = request.json(&body);
    }
    let response = request.send().expect("daemon request");
    let status = response.status().as_u16();
    let text = response.text().unwrap_or_default();
    (
        status,
        serde_json::from_str(&text).unwrap_or(Value::String(text)),
    )
}

fn admin(daemon: &TestDaemon, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
    api(daemon, &daemon.token, method, path, body)
}

fn expect_ok(daemon: &TestDaemon, method: &str, path: &str, body: Option<Value>) -> Value {
    let (status, value) = admin(daemon, method, path, body);
    assert_eq!(status, 200, "{method} {path} failed: {value}");
    value
}

fn line_count(path: &Path) -> usize {
    fs::read_to_string(path)
        .map(|text| text.lines().count())
        .unwrap_or(0)
}

#[test]
fn p3_capabilities_are_declared_and_new_routes_require_admin() {
    let isolated = IsolatedDaemon::start("caps");
    let daemon = &isolated.daemon;
    let (status, health) = admin(daemon, "GET", "/health", None);
    assert_eq!(status, 200);
    let capabilities: std::collections::BTreeSet<String> = health["capabilities"]
        .as_array()
        .expect("capabilities array")
        .iter()
        .filter_map(Value::as_str)
        .map(str::to_string)
        .collect();
    for expected in [
        "redact.clipboard",
        "config.snapshots",
        "config.templates",
        "webdav.sync",
        "webdav.expected_target",
        "containers.discover",
        "playbooks.run_expected",
        "playbooks.dry_run_expected",
        "webhook.test",
        "webhook.status",
    ] {
        assert!(
            capabilities.contains(expected),
            "missing capability {expected}: {capabilities:?}"
        );
    }

    // Unauthenticated requests are refused by the middleware.
    let response = daemon
        .client()
        .get(daemon.url("/config/templates"))
        .send()
        .expect("unauthenticated request");
    assert_eq!(response.status().as_u16(), 401);

    let scoped = isolated.seed_scoped_token();
    let cases: [(&str, &str, Option<Value>); 10] = [
        ("GET", "/config/snapshots", None),
        ("POST", "/config/snapshots", Some(json!({"label": "x"}))),
        ("GET", "/config/templates", None),
        (
            "POST",
            "/config/templates/apply",
            Some(json!({"templateId": "development"})),
        ),
        ("GET", "/webdav/config", None),
        ("PUT", "/webdav/config", Some(json!({"enabled": false}))),
        ("GET", "/containers/runtimes", None),
        ("GET", "/containers", None),
        ("GET", "/webhook/status", None),
        (
            "POST",
            "/webhook/test",
            Some(json!({"expected_revision": "x"})),
        ),
    ];
    for (method, path, body) in cases {
        let (status, value) = api(daemon, scoped, method, path, body);
        assert_eq!(status, 403, "{method} {path} must be admin only: {value}");
    }
    let (status, _) = api(
        daemon,
        scoped,
        "POST",
        "/redact/clipboard",
        Some(json!({"text": "secret"})),
    );
    assert_eq!(status, 403, "POST /redact/clipboard must be admin only");
}

#[test]
fn pa14_redact_clipboard_rules_errors_and_limit() {
    let isolated = IsolatedDaemon::start("pa14");
    let daemon = &isolated.daemon;

    // Default rules: a test token is redacted and the result is returned.
    let result = expect_ok(
        daemon,
        "POST",
        "/redact/clipboard",
        Some(json!({"text": "password=hunter2 and sk-abc123def456ghi789jkl012mno345pqr"})),
    );
    let redacted = result["redacted"].as_str().expect("redacted string");
    assert!(redacted.contains("[REDACTED:password]"), "{redacted}");
    assert!(redacted.contains("[REDACTED:api-key]"), "{redacted}");
    assert!(!redacted.contains("hunter2"));
    assert!(!redacted.contains("sk-abc123"));

    // Custom rules file is applied (and is the copy rule set, not /redact/rules).
    fs::write(
        daemon.dir.join("copy_redact_rules.json"),
        r#"[{"pattern":"tok-[0-9]+","replacement":"[REDACTED:tok]"}]"#,
    )
    .unwrap();
    let custom = expect_ok(
        daemon,
        "POST",
        "/redact/clipboard",
        Some(json!({"text": "a tok-42 b\ntok-7"})),
    );
    assert_eq!(custom["redacted"], "a [REDACTED:tok] b\n[REDACTED:tok]");

    // No match, empty string and multi-line Chinese pass through unchanged.
    for text in ["", "普通中文\n第二行\n没有密钥", "nothing to redact"] {
        let result = expect_ok(
            daemon,
            "POST",
            "/redact/clipboard",
            Some(json!({"text": text})),
        );
        assert_eq!(result["redacted"], text);
    }

    // Corrupt rules fail closed with a recognizable unavailable error and do
    // not echo either the input or the redacted result.
    fs::write(daemon.dir.join("copy_redact_rules.json"), "{broken json").unwrap();
    let secret_input = "SUPER_SECRET_INPUT_TOKEN";
    let (status, error) = admin(
        daemon,
        "POST",
        "/redact/clipboard",
        Some(json!({"text": secret_input})),
    );
    assert_eq!(status, 500, "{error}");
    assert_eq!(error["code"], "redact_rules_unavailable");
    assert!(!error.to_string().contains(secret_input));

    // Restore a valid rule set, then verify the explicit 1 MiB limit.
    fs::write(daemon.dir.join("copy_redact_rules.json"), "[]").unwrap();
    let over_limit = "a".repeat(1024 * 1024 + 1);
    let (status, error) = admin(
        daemon,
        "POST",
        "/redact/clipboard",
        Some(json!({"text": over_limit})),
    );
    assert_eq!(status, 413, "{error}");
    assert_eq!(error["code"], "payload_too_large");
    assert!(!error.to_string().contains(&over_limit));
    // Exact limit is accepted.
    let at_limit = "a".repeat(1024 * 1024);
    let result = expect_ok(
        daemon,
        "POST",
        "/redact/clipboard",
        Some(json!({"text": at_limit})),
    );
    assert_eq!(result["redacted"].as_str().map(str::len), Some(1024 * 1024));

    // The original text never reaches logs, error bodies or audit records.
    let stderr = fs::read_to_string(daemon.dir.join("daemon.stderr")).unwrap_or_default();
    assert!(!stderr.contains("SUPER_SECRET_INPUT_TOKEN"));
    assert!(!stderr.contains("hunter2"));
    let audit = fs::read_to_string(daemon.dir.join("audit.jsonl")).unwrap_or_default();
    assert!(!audit.contains("SUPER_SECRET_INPUT_TOKEN"));
    assert!(!audit.contains("hunter2"));
}

#[test]
fn pa11_config_snapshots_crud_restore_rollback_and_errors() {
    let isolated = IsolatedDaemon::start("pa11");
    let daemon = &isolated.daemon;
    fs::write(daemon.dir.join("policy.toml"), "mode = 'old'").unwrap();
    fs::write(
        daemon.dir.join("hosts.json"),
        r#"{"schema_version":1,"hosts":[]}"#,
    )
    .unwrap();
    fs::write(daemon.dir.join("notes.txt"), "outside portable scope").unwrap();

    let created = expect_ok(
        daemon,
        "POST",
        "/config/snapshots",
        Some(json!({"label": "before-edit"})),
    );
    let id = created["id"].as_str().expect("snapshot id").to_string();
    assert_eq!(created["label"], "before-edit");
    assert!(created["created_at"].is_string(), "{created}");
    let files: Vec<&str> = created["files"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .collect();
    assert!(files.contains(&"policy.toml"), "{files:?}");
    assert!(files.contains(&"hosts.json"), "{files:?}");

    // Omitted label becomes "manual".
    let manual = expect_ok(daemon, "POST", "/config/snapshots", Some(json!({})));
    assert_eq!(manual["label"], "manual");
    let blank = expect_ok(
        daemon,
        "POST",
        "/config/snapshots",
        Some(json!({"label": "   "})),
    );
    assert_eq!(blank["label"], "manual");

    // Mutate live config, then restore: rollback snapshot is returned, the
    // snapshot content is restored and files absent from the snapshot removed.
    fs::write(daemon.dir.join("policy.toml"), "mode = 'edited'").unwrap();
    fs::write(daemon.dir.join("execution_limits.toml"), "enabled = false").unwrap();
    let restored = expect_ok(
        daemon,
        "POST",
        &format!("/config/snapshots/{id}/restore"),
        None,
    );
    assert_eq!(restored["restored"]["id"], id.as_str());
    let rollback_id = restored["rollback_snapshot_id"]
        .as_str()
        .expect("rollback snapshot id")
        .to_string();
    assert_ne!(rollback_id, id);
    assert_eq!(restored["rollback_snapshot"]["id"], rollback_id.as_str());
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'old'"
    );
    assert!(!daemon.dir.join("execution_limits.toml").exists());
    assert_eq!(
        fs::read_to_string(daemon.dir.join("notes.txt")).unwrap(),
        "outside portable scope"
    );

    // Undo the restore using the returned rollback id.
    let undone = expect_ok(
        daemon,
        "POST",
        &format!("/config/snapshots/{rollback_id}/restore"),
        None,
    );
    assert_eq!(undone["restored"]["id"], rollback_id.as_str());
    assert!(undone["rollback_snapshot_id"].is_string());
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'edited'"
    );
    assert_eq!(
        fs::read_to_string(daemon.dir.join("execution_limits.toml")).unwrap(),
        "enabled = false"
    );

    // Deleting one snapshot does not affect the others.
    let listed = expect_ok(daemon, "GET", "/config/snapshots", None);
    assert!(listed.as_array().unwrap().len() >= 4);
    assert_eq!(
        expect_ok(daemon, "DELETE", &format!("/config/snapshots/{id}"), None),
        json!({"deleted": true})
    );
    assert_eq!(
        expect_ok(daemon, "DELETE", &format!("/config/snapshots/{id}"), None),
        json!({"deleted": false})
    );
    let after_delete = expect_ok(daemon, "GET", "/config/snapshots", None);
    let remaining_ids: Vec<&str> = after_delete
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|row| row["id"].as_str())
        .collect();
    assert!(!remaining_ids.contains(&id.as_str()));
    assert!(remaining_ids.contains(&rollback_id.as_str()));

    // Traversal ids and missing snapshots are readable refusals.
    let (status, error) = admin(daemon, "POST", "/config/snapshots/bad..id/restore", None);
    assert_eq!(status, 400, "{error}");
    assert_eq!(error["code"], "invalid_snapshot_id");
    let (status, error) = admin(daemon, "DELETE", "/config/snapshots/bad..id", None);
    assert_eq!(status, 400, "{error}");
    let (status, error) = admin(
        daemon,
        "POST",
        "/config/snapshots/no-such-snapshot/restore",
        None,
    );
    assert_eq!(status, 404, "{error}");
    assert_eq!(error["code"], "snapshot_not_found");

    // A corrupt snapshot is refused and leaves live configuration untouched.
    let victim = expect_ok(
        daemon,
        "POST",
        "/config/snapshots",
        Some(json!({"label": "victim"})),
    );
    let victim_id = victim["id"].as_str().unwrap().to_string();
    fs::write(
        daemon
            .dir
            .join("backups")
            .join(&victim_id)
            .join("backup_manifest.json"),
        "{not json",
    )
    .unwrap();
    let before = fs::read(daemon.dir.join("policy.toml")).unwrap();
    let (status, error) = admin(
        daemon,
        "POST",
        &format!("/config/snapshots/{victim_id}/restore"),
        None,
    );
    assert_eq!(status, 400, "{error}");
    assert_eq!(fs::read(daemon.dir.join("policy.toml")).unwrap(), before);
}

#[test]
fn pa12_config_templates_list_apply_undo_unknown_and_rollback() {
    include_str!("../../src/lib/config-templates.json"); // shared source exists
    let shared: Value =
        serde_json::from_str(include_str!("../../src/lib/config-templates.json")).unwrap();
    let shared_templates = shared.as_array().expect("template array");
    assert_eq!(shared_templates.len(), 3);

    let isolated = IsolatedDaemon::start("pa12");
    let daemon = &isolated.daemon;
    let listed = expect_ok(daemon, "GET", "/config/templates", None);
    let rows = listed.as_array().expect("templates array");
    assert_eq!(rows.len(), 3);
    for (row, source) in rows.iter().zip(shared_templates) {
        assert_eq!(row["id"], source["id"]);
        assert_eq!(row["name"], source["name"]);
        assert_eq!(row["description"], source["description"]);
        assert_eq!(
            row["files"],
            json!(["policy.toml", "execution_limits.toml"])
        );
    }

    fs::write(daemon.dir.join("policy.toml"), "mode = 'old'").unwrap();
    fs::write(daemon.dir.join("execution_limits.toml"), "enabled = false").unwrap();
    fs::write(daemon.dir.join("hosts.json"), r#"{"marker":"untouched"}"#).unwrap();

    let development = shared_templates
        .iter()
        .find(|template| template["id"] == "development")
        .unwrap();
    let applied = expect_ok(
        daemon,
        "POST",
        "/config/templates/apply",
        Some(json!({"templateId": "development"})),
    );
    assert_eq!(applied["template_id"], "development");
    assert_eq!(
        applied["applied_files"],
        json!(["policy.toml", "execution_limits.toml"])
    );
    let rollback_id = applied["rollback_snapshot_id"]
        .as_str()
        .expect("rollback snapshot id")
        .to_string();
    assert_eq!(applied["rollback_snapshot"]["id"], rollback_id.as_str());
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        development["policyToml"].as_str().unwrap()
    );
    assert_eq!(
        fs::read_to_string(daemon.dir.join("execution_limits.toml")).unwrap(),
        development["limitsToml"].as_str().unwrap()
    );
    assert_eq!(
        fs::read_to_string(daemon.dir.join("hosts.json")).unwrap(),
        r#"{"marker":"untouched"}"#
    );

    // Undo via the returned pre-template snapshot.
    expect_ok(
        daemon,
        "POST",
        &format!("/config/snapshots/{rollback_id}/restore"),
        None,
    );
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'old'"
    );
    assert_eq!(
        fs::read_to_string(daemon.dir.join("execution_limits.toml")).unwrap(),
        "enabled = false"
    );

    // Aliased snake_case field also works.
    let baseline = expect_ok(
        daemon,
        "POST",
        "/config/templates/apply",
        Some(json!({"template_id": "baseline"})),
    );
    assert_eq!(baseline["template_id"], "baseline");

    // Unknown template: 400, zero writes, no new snapshot.
    let before_policy = fs::read(daemon.dir.join("policy.toml")).unwrap();
    let before_snapshots = expect_ok(daemon, "GET", "/config/snapshots", None)
        .as_array()
        .map(Vec::len)
        .unwrap_or(0);
    let (status, error) = admin(
        daemon,
        "POST",
        "/config/templates/apply",
        Some(json!({"templateId": "does-not-exist"})),
    );
    assert_eq!(status, 400, "{error}");
    assert_eq!(
        fs::read(daemon.dir.join("policy.toml")).unwrap(),
        before_policy
    );
    let after_snapshots = expect_ok(daemon, "GET", "/config/snapshots", None)
        .as_array()
        .map(Vec::len)
        .unwrap_or(0);
    assert_eq!(before_snapshots, after_snapshots);

    // Partial write failure: the first file is rolled back from the automatic
    // pre-template snapshot, and the error says so.
    fs::write(daemon.dir.join("policy.toml"), "mode = 'stable'").unwrap();
    fs::remove_file(daemon.dir.join("execution_limits.toml")).unwrap();
    fs::create_dir(daemon.dir.join("execution_limits.toml")).unwrap();
    let (status, error) = admin(
        daemon,
        "POST",
        "/config/templates/apply",
        Some(json!({"templateId": "production"})),
    );
    assert_eq!(status, 500, "{error}");
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'stable'",
        "partial template write must roll back policy.toml: {error}"
    );
    fs::remove_dir(daemon.dir.join("execution_limits.toml")).unwrap();

    // Backup failure leaves live config untouched (fresh daemon whose backups
    // path cannot be created as a directory).
    let broken = IsolatedDaemon::start("pa12-nobackup");
    fs::write(broken.daemon.dir.join("policy.toml"), "mode = 'keep'").unwrap();
    fs::write(
        broken.daemon.dir.join("execution_limits.toml"),
        "enabled = false",
    )
    .unwrap();
    fs::write(broken.daemon.dir.join("backups"), "not a directory").unwrap();
    let (status, error) = admin(
        &broken.daemon,
        "POST",
        "/config/templates/apply",
        Some(json!({"templateId": "development"})),
    );
    assert_eq!(status, 500, "{error}");
    assert_eq!(
        fs::read_to_string(broken.daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'keep'"
    );
    assert_eq!(
        fs::read_to_string(broken.daemon.dir.join("execution_limits.toml")).unwrap(),
        "enabled = false"
    );
}

#[test]
fn pa06_mcp_dsh_keeps_later_rows_and_restores_unchanged_placeholder() {
    let daemon = TestDaemon::start_configured("dsh", None, true, |cmd, dir| {
        cmd.env("DSH_HOME", dir.join("dsh"));
    });
    let patch = daemon.dir.join("dsh/cordis.patch.yml");
    fs::create_dir_all(patch.parent().unwrap()).unwrap();
    let original = "# settings\r\n[] # empty\r\n";
    fs::write(&patch, original).unwrap();
    let route = "/integrations/mcp/dsh";
    for later in [false, true] {
        let configured = expect_ok(&daemon, "POST", route, Some(json!({"action":"configure"})));
        assert_eq!(configured["configured"], true);
        assert_eq!(configured["needs_rebind"], false);
        if later {
            let mut text = fs::read_to_string(&patch).unwrap();
            text.push_str("- id: later\r\n");
            fs::write(&patch, text).unwrap();
            expect_ok(&daemon, "POST", route, Some(json!({"action":"rebind"})));
        }
        let removed = expect_ok(&daemon, "DELETE", route, None);
        assert_eq!(removed["configured"], false);
        let expected = if later {
            "# settings\r\n# empty\r\n- id: later\r\n"
        } else {
            original
        };
        assert!(fs::read_to_string(&patch).unwrap() == expected);
    }
}

#[cfg(unix)]
#[test]
fn pa06_mcp_antigravity_blank_config_round_trips_without_overwriting_invalid_json() {
    let isolated = IsolatedDaemon::start("pa06-agy");
    let daemon = &isolated.daemon;
    let config = isolated.home.join(".gemini/config/mcp_config.json");
    fs::create_dir_all(config.parent().unwrap()).unwrap();
    let route = "/integrations/mcp/agy";
    let configure = || admin(daemon, "POST", route, Some(json!({"action": "configure"})));

    for original in ["", " \r\n\t"] {
        fs::write(&config, original).unwrap();
        let (status, installed) = configure();
        assert_eq!(status, 200, "{installed}");
        assert_eq!(installed["configured"], true);
        assert_eq!(installed["needs_rebind"], false);
        let backup = Path::new(installed["backup_path"].as_str().unwrap());
        assert_eq!(fs::read_to_string(backup).unwrap(), original);
        let written = fs::read(&config).unwrap();
        let value: Value = serde_json::from_slice(&written).unwrap();
        assert_eq!(
            value["mcpServers"]["agent2ssh"]["env"]["AGENT2SSH_SOURCE"],
            "agy"
        );
        assert_eq!(configure().0, 200);
        assert_eq!(fs::read(&config).unwrap(), written);
        let removed = expect_ok(daemon, "DELETE", route, None);
        assert_eq!(removed["configured"], false);
        assert_eq!(fs::read_to_string(&config).unwrap(), original);
        assert!(!backup.exists());
    }

    let truncated = r#"{"mcpServers":"#;
    fs::write(&config, truncated).unwrap();
    let (status, error) = configure();
    assert_eq!(status, 400);
    assert!(error.to_string().contains("EOF while parsing"));
    assert_eq!(fs::read_to_string(&config).unwrap(), truncated);
    assert!(!config.with_extension("json.agent2ssh.bak").exists());
}

#[cfg(unix)]
#[test]
fn pa06_mcp_absent_origin_rebind_uninstall_and_recommended_command() {
    let mut isolated = IsolatedDaemon::start("pa06-absent");
    let daemon = &isolated.daemon;

    // Codex TOML starting from a directory (detected) but no config file.
    let codex_dir = isolated.home.join(".codex");
    fs::create_dir_all(&codex_dir).unwrap();
    let codex_config = codex_dir.join("config.toml");
    let listed = expect_ok(daemon, "GET", "/integrations/mcp", None);
    let codex = listed
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == "codex")
        .expect("codex row");
    assert_eq!(codex["detected"], true);
    assert_eq!(codex["configured"], false);
    assert_eq!(codex["backup_path"], Value::Null);
    let recommended = codex["recommended_command"]
        .as_str()
        .expect("recommended command");
    assert!(recommended.ends_with("agent2ssh-mcp"), "{recommended}");

    let configured = expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codex",
        Some(json!({"action": "configure"})),
    );
    assert_eq!(configured["configured"], true);
    assert_eq!(configured["backup_path"], Value::Null);
    assert!(codex_config.is_file());
    let marker = codex_dir.join("config.toml.agent2ssh.absent");
    assert!(
        marker.is_file(),
        "origin marker must record the absent original"
    );
    assert!(
        !codex_dir.join("config.toml.agent2ssh.bak").exists(),
        "an absent original must not produce a backup of our own file"
    );

    // Persist across a restart and a rebind: no backup of our own entry, still
    // no backup_path.
    isolated.restart();
    let daemon = &isolated.daemon;
    let rebound = expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codex",
        Some(json!({"action": "rebind"})),
    );
    assert_eq!(rebound["configured"], true);
    assert_eq!(rebound["backup_path"], Value::Null);
    assert!(marker.is_file());
    assert!(!codex_dir.join("config.toml.agent2ssh.bak").exists());
    let text = fs::read_to_string(&codex_config).unwrap();
    assert!(text.contains("[mcp_servers.agent2ssh]"), "{text}");
    assert!(
        !rebound.to_string().contains("AGENT2SSH_BINDING_KEY"),
        "status responses must not carry the binding key"
    );

    // Uninstall from an originally-absent file: configured=false and the
    // self-only config file and marker are cleaned up.
    let removed = expect_ok(daemon, "DELETE", "/integrations/mcp/codex", None);
    assert_eq!(removed["configured"], false);
    assert_eq!(removed["backup_path"], Value::Null);
    assert!(!codex_config.exists(), "self-only config should be removed");
    assert!(!marker.exists(), "origin marker should be cleared");

    // CodeBuddy JSON starting without a config file, but another service is
    // added before uninstall: our entry is removed, the foreign service stays.
    let codebuddy_dir = isolated.home.join(".codebuddy");
    fs::create_dir_all(&codebuddy_dir).unwrap();
    let codebuddy_config = codebuddy_dir.join(".mcp.json");
    assert!(!codebuddy_config.exists());
    expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codebuddy",
        Some(json!({"action": "configure"})),
    );
    let marker = codebuddy_dir.join(".mcp.json.agent2ssh.absent");
    assert!(marker.is_file());
    assert!(!codebuddy_dir.join(".mcp.json.agent2ssh.bak").exists());
    isolated.restart();
    let daemon = &isolated.daemon;
    expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codebuddy",
        Some(json!({"action": "rebind"})),
    );
    let mut current: Value = serde_json::from_slice(&fs::read(&codebuddy_config).unwrap()).unwrap();
    current["mcpServers"]["other"] = json!({"command": "other-bin"});
    fs::write(
        &codebuddy_config,
        serde_json::to_vec_pretty(&current).unwrap(),
    )
    .unwrap();
    let removed = expect_ok(daemon, "DELETE", "/integrations/mcp/codebuddy", None);
    assert_eq!(removed["configured"], false);
    let remaining: Value = serde_json::from_slice(&fs::read(&codebuddy_config).unwrap()).unwrap();
    assert!(remaining["mcpServers"].get("agent2ssh").is_none());
    assert_eq!(remaining["mcpServers"]["other"]["command"], "other-bin");
    assert!(!marker.exists());

    // CodeBuddy from absent, self-only and no foreign service: uninstall removes
    // the self-created file.
    fs::remove_file(&codebuddy_config).unwrap();
    expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codebuddy",
        Some(json!({"action": "configure"})),
    );
    isolated.restart();
    let daemon = &isolated.daemon;
    expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codebuddy",
        Some(json!({"action": "rebind"})),
    );
    let removed = expect_ok(daemon, "DELETE", "/integrations/mcp/codebuddy", None);
    assert_eq!(removed["configured"], false);
    assert!(!codebuddy_config.exists());
    assert!(!codebuddy_dir.join(".mcp.json.agent2ssh.absent").exists());

    // Existing original CodeBuddy file, no rebind: configure then uninstall
    // restores the exact original bytes.
    let existing_config = codebuddy_dir.join(".mcp.json");
    let original =
        b"{\"theme\":\"dark\",\"mcpServers\":{\"other\":{\"command\":\"other-bin\"}}}\n".to_vec();
    fs::write(&existing_config, &original).unwrap();
    let configured = expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codebuddy",
        Some(json!({"action": "configure"})),
    );
    assert_eq!(configured["configured"], true);
    let backup = configured["backup_path"].as_str().unwrap().to_string();
    assert_eq!(fs::read(&backup).unwrap(), original);
    isolated.restart();
    let daemon = &isolated.daemon;
    let removed = expect_ok(daemon, "DELETE", "/integrations/mcp/codebuddy", None);
    assert_eq!(removed["configured"], false);
    assert_eq!(fs::read(&existing_config).unwrap(), original);

    // Existing original file with restart + rebind: backup stays original and
    // uninstall still restores it byte-for-byte.
    let configured = expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codebuddy",
        Some(json!({"action": "configure"})),
    );
    let backup = configured["backup_path"].as_str().unwrap().to_string();
    isolated.restart();
    let daemon = &isolated.daemon;
    expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codebuddy",
        Some(json!({"action": "rebind"})),
    );
    assert_eq!(fs::read(&backup).unwrap(), original);
    let removed = expect_ok(daemon, "DELETE", "/integrations/mcp/codebuddy", None);
    assert_eq!(removed["configured"], false);
    assert_eq!(fs::read(&existing_config).unwrap(), original);
    assert!(!Path::new(&backup).exists());
}

#[cfg(unix)]
#[test]
fn pa06_recommended_command_paths_with_spaces_and_missing_field_compat() {
    // Client-side compatibility: an older daemon omits recommended_command and
    // the row still decodes; a new row carries the program path.
    #[derive(serde::Deserialize)]
    struct CompatStatus {
        id: String,
        #[serde(default)]
        recommended_command: Option<String>,
    }
    let old: CompatStatus =
        serde_json::from_value(json!({"id": "codex"})).expect("old row decodes");
    assert_eq!(old.id, "codex");
    assert!(old.recommended_command.is_none());
    let new: CompatStatus = serde_json::from_value(json!({
        "id": "codex",
        "recommended_command": "/Applications/Agent 2SSH.app/Contents/Helpers/agent2ssh-mcp"
    }))
    .unwrap();
    assert!(new.recommended_command.unwrap().contains("Agent 2SSH.app"));

    let mut options = DaemonOptions::default();
    #[cfg(target_os = "macos")]
    let base = PathBuf::from("/tmp");
    #[cfg(not(target_os = "macos"))]
    let base = std::env::temp_dir();
    let bundle = tempfile::Builder::new()
        .prefix("a2s-p3 space-")
        .tempdir_in(base)
        .expect("temp bundle")
        .keep();
    let spaced_dir = bundle.join("Bundle Dir With Spaces");
    fs::create_dir_all(&spaced_dir).unwrap();
    let copied_daemon = spaced_dir.join("agent2ssh-daemon");
    let copied_mcp = spaced_dir.join("agent2ssh-mcp");
    fs::copy(DAEMON_BINARY, &copied_daemon).unwrap();
    fs::copy(MCP_BINARY, &copied_mcp).unwrap();
    options.exe = Some(copied_daemon);
    let isolated = IsolatedDaemon::start_with("pa06-space", options);
    let daemon = &isolated.daemon;
    // Detection via the ~/.claude directory; the config file itself is absent.
    fs::create_dir_all(isolated.home.join(".claude")).unwrap();

    let listed = expect_ok(daemon, "GET", "/integrations/mcp", None);
    let claude = listed
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == "claude_code")
        .expect("claude_code row");
    let expected_command = spaced_dir.join("agent2ssh-mcp").display().to_string();
    assert_eq!(claude["recommended_command"], expected_command);

    let configured = expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/claude_code",
        Some(json!({"action": "configure"})),
    );
    assert_eq!(configured["configured"], true);
    assert_eq!(configured["needs_rebind"], false);
    assert_eq!(configured["recommended_command"], expected_command);
    let text = configured.to_string();
    assert!(!text.contains("AGENT2SSH_BINDING_KEY"));
    let written: Value =
        serde_json::from_slice(&fs::read(isolated.home.join(".claude.json")).unwrap()).unwrap();
    assert_eq!(
        written["mcpServers"]["agent2ssh"]["command"],
        expected_command
    );
    // Read-back after configure: still healthy with the spaced path.
    let read_back = expect_ok(daemon, "GET", "/integrations/mcp", None);
    let claude = read_back
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == "claude_code")
        .unwrap();
    assert_eq!(claude["configured"], true);
    assert_eq!(claude["needs_rebind"], false);
    assert_eq!(claude["recommended_command"], expected_command);
    let _ = fs::remove_dir_all(&bundle);
}

// ── Shared local WebDAV fixture ─────────────────────────────────────────────

#[derive(Clone, Default)]
struct DavState {
    objects: Arc<Mutex<BTreeMap<String, Vec<u8>>>>,
    requests: Arc<Mutex<Vec<(String, String)>>>,
}

struct DavServer {
    base_url: String,
    state: DavState,
}

impl DavServer {
    fn start(user: &str, password: &str) -> Self {
        use axum::body::Bytes;
        use axum::extract::State;
        use axum::http::{HeaderMap, Method, StatusCode, Uri};
        use axum::response::IntoResponse;
        use axum::routing::any;
        use axum::Router;

        let expected_auth = format!(
            "Basic {}",
            base64_encode(format!("{user}:{password}").as_bytes())
        );
        let state = DavState::default();
        let handler_state = state.clone();
        let app = Router::new()
            .fallback(any(
                move |State(_): State<()>,
                      method: Method,
                      headers: HeaderMap,
                      uri: Uri,
                      body: Bytes| {
                    let state = handler_state.clone();
                    let expected_auth = expected_auth.clone();
                    async move {
                        let path = uri.path().to_string();
                        state
                            .requests
                            .lock()
                            .unwrap()
                            .push((method.to_string(), path.clone()));
                        if headers
                            .get("authorization")
                            .and_then(|value| value.to_str().ok())
                            != Some(expected_auth.as_str())
                        {
                            return (StatusCode::UNAUTHORIZED, "unauthorized").into_response();
                        }
                        match method.as_str() {
                            "MKCOL" => (StatusCode::CREATED, "").into_response(),
                            "PROPFIND" => (StatusCode::MULTI_STATUS, "").into_response(),
                            "PUT" => {
                                state.objects.lock().unwrap().insert(path, body.to_vec());
                                (StatusCode::CREATED, "").into_response()
                            }
                            "GET" => match state.objects.lock().unwrap().get(&path).cloned() {
                                Some(bytes) => (StatusCode::OK, bytes).into_response(),
                                None => (StatusCode::NOT_FOUND, "").into_response(),
                            },
                            _ => StatusCode::METHOD_NOT_ALLOWED.into_response(),
                        }
                    }
                },
            ))
            .with_state(());
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind fixture");
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();
        let std_listener = listener;
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("fixture runtime");
            runtime.block_on(async move {
                let listener = tokio::net::TcpListener::from_std(std_listener).unwrap();
                let _ = axum::serve(listener, app).await;
            });
        });
        Self {
            base_url: format!("http://{addr}"),
            state,
        }
    }

    fn put_raw(&self, path: &str, bytes: Vec<u8>) {
        self.state
            .objects
            .lock()
            .unwrap()
            .insert(path.to_string(), bytes);
    }

    fn object(&self, path: &str) -> Option<Vec<u8>> {
        self.state.objects.lock().unwrap().get(path).cloned()
    }
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
        let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((n >> 6) & 63) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(n & 63) as usize] as char
        } else {
            '='
        });
    }
    out
}

#[test]
fn pa10_webdav_config_test_push_pull_restore_and_locked_vault() {
    let server = DavServer::start("user", "pass");
    let isolated = IsolatedDaemon::start("pa10");
    let daemon = &isolated.daemon;
    fs::write(daemon.dir.join("policy.toml"), "mode = 'local'").unwrap();
    fs::write(daemon.dir.join("execution_limits.toml"), "enabled = true").unwrap();
    fs::write(
        daemon.dir.join("hosts.json"),
        r#"{"schema_version":1,"hosts":[],"marker":"HOST_SECRET_MARKER"}"#,
    )
    .unwrap();
    let remote_path = "backup/agent.a2s";
    let target_url = format!("{}/{remote_path}", server.base_url);
    let object_path = format!("/backup/agent.a2s");

    // Initial view.
    let view = expect_ok(daemon, "GET", "/webdav/config", None);
    assert_eq!(view["enabled"], false);
    assert_eq!(view["password_configured"], false);
    assert_eq!(view["sync_password_configured"], false);
    assert_eq!(view["remote_path"], "agent2ssh/agent2ssh-sync.json");

    // Save config with both passwords; secrets never appear in response/file.
    let saved = expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({
            "enabled": true,
            "url": server.base_url,
            "username": "user",
            "password": "pass",
            "sync_password": "sync-secret",
            "remote_path": remote_path
        })),
    );
    assert_eq!(saved["enabled"], true);
    assert_eq!(saved["configured"], true);
    assert_eq!(saved["username"], "user");
    assert_eq!(saved["remote_path"], remote_path);
    assert_eq!(saved["password_configured"], true);
    assert_eq!(saved["sync_password_configured"], true);
    let saved_text = saved.to_string();
    assert!(!saved_text.contains("sync-secret"));
    assert!(!saved_text.contains("\"pass\""));
    let config_text = fs::read_to_string(daemon.dir.join("webdav_sync.json")).unwrap();
    assert!(!config_text.contains("sync-secret"), "{config_text}");
    assert!(!config_text.contains("\"password\""), "{config_text}");
    assert!(!config_text.contains("\"pass\""), "{config_text}");

    // Stale confirmations never contact the newly configured destination,
    // even when the path stays the same but the server or account changes.
    let target = json!({"url": saved["url"], "username":"user",
                        "remote_path":remote_path, "enabled":true});
    for route in ["/webdav/push", "/webdav/restore"] {
        for (field, value) in [
            ("url", json!("http://127.0.0.1:1")),
            ("username", json!("another-user")),
            ("remote_path", json!("backup/stale.a2s")),
            ("enabled", json!(false)),
        ] {
            let mut stale = target.clone();
            stale[field] = value;
            let (status, reply) = admin(
                daemon,
                "POST",
                route,
                Some(json!({"expected_target":stale})),
            );
            assert_eq!(status, 412, "{route} {field}: {reply}");
            assert_eq!(reply["code"], "webdav_target_changed");
        }
        for malformed in [Value::Null, json!({}), json!("bad")] {
            let (status, _) = admin(
                daemon,
                "POST",
                route,
                Some(json!({"expected_target":malformed})),
            );
            assert_eq!(status, 400);
        }
    }
    assert_eq!(
        expect_ok(daemon, "GET", "/webdav/config", None)["status"],
        saved["status"]
    );

    // Blank secret keeps the stored one.
    let kept = expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({"password": "", "sync_password": ""})),
    );
    assert_eq!(kept["password_configured"], true);
    assert_eq!(kept["sync_password_configured"], true);

    // Connection test succeeds; wrong password is a 502 and persists failure.
    let tested = expect_ok(daemon, "POST", "/webdav/test", None);
    assert_eq!(tested["last_success"], true);
    assert_eq!(tested["last_action"], "test");
    expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({"password": "wrong-pass"})),
    );
    let (status, error) = admin(daemon, "POST", "/webdav/test", None);
    assert_eq!(status, 502, "{error}");
    let failed_view = expect_ok(daemon, "GET", "/webdav/config", None);
    assert_eq!(failed_view["status"]["last_success"], false);
    assert_eq!(failed_view["status"]["last_action"], "test");
    // Replace back to the correct password.
    expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({"password": "pass"})),
    );

    // Push uploads the desktop encrypted blob.
    let pushed = expect_ok(daemon, "POST", "/webdav/push", None);
    assert_eq!(pushed["last_success"], true);
    assert_eq!(pushed["last_action"], "upload");
    let uploaded = server.object(&object_path).expect("uploaded object");
    assert!(
        agent2ssh::backup_crypto::is_encrypted_backup(&uploaded),
        "upload must be encrypted"
    );
    assert!(!String::from_utf8_lossy(&uploaded).contains("HOST_SECRET_MARKER"));
    let snapshot = agent2ssh::desktop_sync::decode("sync-secret", &uploaded)
        .expect("desktop_sync decodes the pushed backup (format interop)");
    assert_eq!(snapshot.file_count(), 3);

    // Pull downloads and validates without touching live files.
    let policy_before = fs::read(daemon.dir.join("policy.toml")).unwrap();
    let limits_before = fs::read(daemon.dir.join("execution_limits.toml")).unwrap();
    let hosts_before = fs::read(daemon.dir.join("hosts.json")).unwrap();
    let pulled = expect_ok(daemon, "POST", "/webdav/pull", None);
    let download_id = pulled["id"].as_str().expect("download id").to_string();
    assert_eq!(pulled["file_count"], 3);
    let download_path = PathBuf::from(pulled["path"].as_str().unwrap());
    assert!(download_path.is_file());
    assert_eq!(
        fs::read(daemon.dir.join("policy.toml")).unwrap(),
        policy_before
    );
    assert_eq!(
        fs::read(daemon.dir.join("execution_limits.toml")).unwrap(),
        limits_before
    );
    assert_eq!(
        fs::read(daemon.dir.join("hosts.json")).unwrap(),
        hosts_before
    );

    // Corrupt remote backup: pull refuses with 400 and live files stay put.
    server.put_raw(&object_path, b"not-a-valid-encrypted-backup".to_vec());
    let (status, error) = admin(daemon, "POST", "/webdav/pull", None);
    assert_eq!(status, 400, "{error}");
    assert_eq!(
        fs::read(daemon.dir.join("policy.toml")).unwrap(),
        policy_before
    );
    server.put_raw(&object_path, uploaded.clone());

    // Wrong sync password: backup decryption fails without touching live files.
    expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({"sync_password": "wrong-sync"})),
    );
    let (status, error) = admin(daemon, "POST", "/webdav/pull", None);
    assert_eq!(status, 400, "{error}");
    assert_eq!(
        fs::read(daemon.dir.join("policy.toml")).unwrap(),
        policy_before
    );
    expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({"sync_password": "sync-secret"})),
    );

    // Restore from remote: overwrites portable config, returns rollback id.
    fs::write(daemon.dir.join("policy.toml"), "mode = 'changed'").unwrap();
    let restored = expect_ok(daemon, "POST", "/webdav/restore", Some(json!({})));
    assert_eq!(restored["source"], "remote");
    assert_eq!(restored["download_id"], Value::Null);
    assert_eq!(restored["file_count"], 3);
    let rollback_id = restored["backup_id"]
        .as_str()
        .expect("backup id")
        .to_string();
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'local'"
    );
    // Undo the restore through the returned snapshot id.
    expect_ok(
        daemon,
        "POST",
        &format!("/config/snapshots/{rollback_id}/restore"),
        None,
    );
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'changed'"
    );

    // Restore from the pulled download id: no network needed, live config is
    // overwritten with the snapshot and can be undone again.
    fs::write(daemon.dir.join("policy.toml"), "mode = 'changed-again'").unwrap();
    let restored = expect_ok(
        daemon,
        "POST",
        "/webdav/restore",
        Some(json!({"download_id": download_id})),
    );
    assert_eq!(restored["source"], "download");
    assert_eq!(restored["download_id"], download_id.as_str());
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'local'"
    );
    let rollback_id = restored["backup_id"].as_str().unwrap().to_string();
    expect_ok(
        daemon,
        "POST",
        &format!("/config/snapshots/{rollback_id}/restore"),
        None,
    );
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'changed-again'"
    );
    // Legacy target URL variable was checked by using the configured path.
    assert!(target_url.ends_with("agent.a2s"));

    // Explicit clear removes the credentials.
    let cleared = expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({
            "enabled": false,
            "clear_password": true,
            "clear_sync_password": true
        })),
    );
    assert_eq!(cleared["password_configured"], false);
    assert_eq!(cleared["sync_password_configured"], false);

    // Existing GET /webdav/status remains the CLI/versioned status route.
    let (status, cli_status) = admin(daemon, "GET", "/webdav/status", None);
    assert_eq!(
        status, 502,
        "no CLI case webdav.toml is configured: {cli_status}"
    );
}

#[test]
fn pa10_webdav_first_save_and_restart_without_master_password() {
    let server = DavServer::start("user", "pass");
    let options = DaemonOptions {
        memory_backend: false,
        // Do not consult the real keychain on Unix. Windows uses a per-profile DPAPI file.
        path: Some(String::new()),
        extra_env: vec![
            ("AGENT2SSH_SECRETS_BACKEND".into(), "encrypted".into()),
            ("AGENT2SSH_AUTO_UNLOCK".into(), "1".into()),
            ("AGENT2SSH_MASTER_PASSWORD".into(), String::new()),
        ],
        ..Default::default()
    };
    let mut isolated = IsolatedDaemon::start_with("pa10-auto", options);
    let daemon = &isolated.daemon;
    let first_pid = daemon.child.id();
    let store = daemon.dir.join("secrets.enc");
    expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({"clear_password":true})),
    );
    assert!(!store.exists());
    let saved = expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({
            "enabled": true, "url": server.base_url, "username": "user",
            "password": "pass", "sync_password": "sync-secret"
        })),
    );
    assert_eq!(saved["password_configured"], true);
    assert_eq!(saved["sync_password_configured"], true);
    assert!(store.is_file());

    // Restart through the normal stop path, then prove a new process serves
    // the same configuration: a new PID answers /health, the saved destination
    // is still configured, and reading the encrypted credentials needs no
    // master password (the test never supplies one to any daemon process).
    isolated.restart();
    let daemon = &isolated.daemon;
    assert_ne!(daemon.child.id(), first_pid);
    let health = expect_ok(daemon, "GET", "/health", None);
    assert_eq!(health["pid"], json!(daemon.child.id()), "{health}");
    let after_restart = expect_ok(daemon, "GET", "/webdav/config", None);
    assert_eq!(after_restart["enabled"], true, "{after_restart}");
    assert_eq!(after_restart["configured"], true, "{after_restart}");
    assert_eq!(
        after_restart["password_configured"], true,
        "{after_restart}"
    );
    assert_eq!(
        after_restart["sync_password_configured"], true,
        "{after_restart}"
    );
    assert!(store.is_file());
    let tested = expect_ok(daemon, "POST", "/webdav/test", None);
    assert_eq!(tested["configured"], true, "{tested}");
    assert_eq!(tested["last_success"], true, "{tested}");
}

#[test]
fn pa10_webdav_locked_vault_refuses_credential_write_without_partial_save() {
    let mut options = DaemonOptions::default();
    options.locked_encrypted = true;
    options.memory_backend = false;
    let isolated = IsolatedDaemon::start_with("pa10-locked", options);
    let daemon = &isolated.daemon;
    let config_path = daemon.dir.join("webdav_sync.json");
    assert!(!config_path.exists());

    // A non-secret-only update succeeds even while the vault is locked.
    let saved = expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({
            "enabled": false,
            "url": "http://127.0.0.1:9/dav",
            "remote_path": "agent2ssh/agent2ssh-sync.json"
        })),
    );
    assert_eq!(saved["url"], "http://127.0.0.1:9/dav");
    let before = fs::read(&config_path).unwrap();

    // A request carrying a credential write fails 409 and changes nothing.
    let (status, error) = admin(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({
            "url": "http://127.0.0.1:10/changed",
            "password": "new-password"
        })),
    );
    assert_eq!(status, 409, "{error}");
    assert_eq!(error["code"], "credential_store_locked");
    assert_eq!(fs::read(&config_path).unwrap(), before);
}

#[test]
fn pa10_webdav_timeout_is_reported_and_live_files_stay_untouched() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_thread = stop.clone();
    std::thread::spawn(move || {
        listener.set_nonblocking(true).unwrap();
        let deadline = Instant::now() + Duration::from_secs(40);
        while !stop_thread.load(Ordering::SeqCst) && Instant::now() < deadline {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    let mut buffer = [0u8; 2048];
                    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
                    let _ = stream.read(&mut buffer);
                    std::thread::sleep(Duration::from_secs(30));
                }
                Err(_) => std::thread::sleep(Duration::from_millis(20)),
            }
        }
    });

    let isolated = IsolatedDaemon::start("pa10-timeout");
    let daemon = &isolated.daemon;
    fs::write(daemon.dir.join("policy.toml"), "mode = 'keep'").unwrap();
    expect_ok(
        daemon,
        "PUT",
        "/webdav/config",
        Some(json!({
            "enabled": true,
            "url": format!("http://{addr}"),
            "sync_password": "sync-secret",
            "remote_path": "backup.a2s"
        })),
    );
    let (status, error) = admin(daemon, "POST", "/webdav/test", None);
    assert_eq!(status, 502, "{error}");
    let message = error["error"].as_str().unwrap_or_default().to_lowercase();
    assert!(
        message.contains("timed out") || message.contains("timeout"),
        "expected timeout error, got {error}"
    );
    assert_eq!(
        fs::read_to_string(daemon.dir.join("policy.toml")).unwrap(),
        "mode = 'keep'"
    );
    stop.store(true, Ordering::SeqCst);
}

// ── PA05 container discovery ────────────────────────────────────────────────

#[cfg(unix)]
fn write_executable(dir: &Path, name: &str, content: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join(name);
    fs::write(&path, content).unwrap();
    let mut permissions = fs::metadata(&path).unwrap().permissions();
    permissions.set_mode(0o755);
    fs::set_permissions(&path, permissions).unwrap();
    path
}

#[cfg(unix)]
#[test]
fn pa05_container_fixture_runtimes_filters_no_runtime_and_timeout() {
    // Fixture docker: reports one running container, plus one stopped with -a.
    let bin = tempfile::tempdir_in(std::env::temp_dir()).unwrap();
    write_executable(
        bin.path(),
        "docker",
        r#"#!/bin/sh
if [ "$1" = "ps" ]; then
  if [ "$2" = "-a" ]; then
    echo '{"ID":"run111","Names":"web","Image":"nginx:latest","State":"running","Status":"Up 2 hours"}'
    echo '{"ID":"stop222","Names":"old","Image":"alpine:3","State":"exited","Status":"Exited (0) 3 minutes ago"}'
  else
    echo '{"ID":"run111","Names":"web","Image":"nginx:latest","State":"running","Status":"Up 2 hours"}'
  fi
  exit 0
fi
echo "unexpected docker call: $*" >&2
exit 1
"#,
    );
    write_executable(
        bin.path(),
        "container",
        r#"#!/bin/sh
if [ "$1" = "system" ] && [ "$2" = "status" ]; then exit 0; fi
if [ "$1" = "list" ]; then
  echo '[{"id":"apple-c1","configuration":{"image":{"reference":"alpine:latest"}},"status":{"state":"running"}}]'
  exit 0
fi
echo "unexpected container call: $*" >&2
exit 1
"#,
    );
    let mut options = DaemonOptions::default();
    options.path = Some(format!("{}:/usr/bin:/bin", bin.path().display()));
    let isolated = IsolatedDaemon::start_with("pa05", options);
    let daemon = &isolated.daemon;

    let runtimes = expect_ok(daemon, "GET", "/containers/runtimes", None);
    let rows = runtimes["runtimes"].as_array().expect("runtimes");
    let docker = rows.iter().find(|row| row["runtime"] == "docker").unwrap();
    assert_eq!(docker["available"], true);
    assert_eq!(docker["selected"], true);
    assert!(docker["binary"].as_str().unwrap().ends_with("/docker"));
    assert_eq!(runtimes["selected"], "docker");
    assert_eq!(runtimes["reason"], Value::Null);
    let apple = rows.iter().find(|row| row["runtime"] == "apple").unwrap();
    assert_eq!(apple["available"], true);
    // macOS supports Apple container; the fixture covers its JSON array shape.
    #[cfg(target_os = "macos")]
    assert_eq!(apple["supported"], true);
    let wslc = rows.iter().find(|row| row["runtime"] == "wslc").unwrap();
    #[cfg(not(windows))]
    assert_eq!(wslc["supported"], false);

    // Default: every available runtime, running targets only (both fixture
    // runtimes are installed here, so both contribute).
    let running = expect_ok(daemon, "GET", "/containers", None);
    assert_eq!(running["reason"], Value::Null);
    let containers = running["containers"].as_array().expect("containers");
    assert_eq!(containers.len(), 2, "{running}");
    assert!(containers
        .iter()
        .all(|target| target["container_id"] != "stop222"));
    // Filtering to docker selects the docker target only.
    let running = expect_ok(daemon, "GET", "/containers?runtime=docker", None);
    let containers = running["containers"].as_array().expect("containers");
    assert_eq!(containers.len(), 1, "{running}");
    let web = &containers[0];
    assert_eq!(web["platform"], "docker");
    assert_eq!(web["context"], "local");
    assert_eq!(web["container_id"], "run111");
    assert_eq!(web["container_name"], "web");
    assert_eq!(web["image"], "nginx:latest");
    assert_eq!(web["status"], "Up 2 hours");
    assert_eq!(web["namespace"], Value::Null);
    assert_eq!(
        web["exec_args"],
        json!(["exec", "-it", "run111", "/bin/sh"])
    );
    assert!(web["exec_binary"].as_str().unwrap().ends_with("/docker"));

    // includeStopped=true includes the stopped container.
    let all = expect_ok(
        daemon,
        "GET",
        "/containers?includeStopped=true&runtime=docker",
        None,
    );
    let containers = all["containers"].as_array().unwrap();
    assert_eq!(containers.len(), 2, "{all}");
    assert!(containers
        .iter()
        .any(|target| target["container_id"] == "stop222"
            && target["status"] == "Exited (0) 3 minutes ago"));

    // Runtime filter: apple fixture (JSON array dialect) and docker only.
    let apple_only = expect_ok(daemon, "GET", "/containers?runtime=apple", None);
    let containers = apple_only["containers"].as_array().unwrap();
    assert_eq!(containers.len(), 1);
    assert_eq!(containers[0]["platform"], "apple");
    assert_eq!(containers[0]["container_id"], "apple-c1");
    assert_eq!(containers[0]["container_name"], "apple-c1");
    assert_eq!(containers[0]["exec_args"][0], "exec");
    let docker_only = expect_ok(daemon, "GET", "/containers?runtime=docker", None);
    assert!(docker_only["containers"]
        .as_array()
        .unwrap()
        .iter()
        .all(|target| target["platform"] == "docker"));

    // A runtime that is installed but has no containers returns an empty list
    // with no reason (the empty result is genuine, not missing runtime).
    let empty_list_bin = tempfile::tempdir_in(std::env::temp_dir()).unwrap();
    write_executable(
        empty_list_bin.path(),
        "docker",
        "#!/bin/sh\nif [ \"$1\" = \"ps\" ]; then exit 0; fi\nexit 1\n",
    );
    let mut empty_options = DaemonOptions::default();
    empty_options.path = Some(format!("{}:/usr/bin:/bin", empty_list_bin.path().display()));
    let empty_daemon = IsolatedDaemon::start_with("pa05-empty-list", empty_options);
    let empty = expect_ok(
        &empty_daemon.daemon,
        "GET",
        "/containers?runtime=docker",
        None,
    );
    assert_eq!(empty["containers"], json!([]));
    assert_eq!(empty["reason"], Value::Null);

    // Unknown filter is 400.
    let (status, error) = admin(daemon, "GET", "/containers?runtime=podman", None);
    assert_eq!(status, 400, "{error}");
    let (status, error) = admin(daemon, "GET", "/containers?runtime=wslc", None);
    #[cfg(not(windows))]
    assert_eq!(status, 400, "{error}");

    // No runtime available: empty list, null selected and a displayable reason.
    let empty_bin = tempfile::tempdir_in(std::env::temp_dir()).unwrap();
    let mut options = DaemonOptions::default();
    options.path = Some(format!("{}:/usr/bin:/bin", empty_bin.path().display()));
    let none = IsolatedDaemon::start_with("pa05-none", options);
    let runtimes = expect_ok(&none.daemon, "GET", "/containers/runtimes", None);
    if runtimes["selected"].is_null() {
        let reason = runtimes["reason"].as_str().expect("reason when no runtime");
        assert!(!reason.is_empty(), "{runtimes}");
        assert!(runtimes["runtimes"]
            .as_array()
            .unwrap()
            .iter()
            .all(|row| row["available"] == false));
        let listed = expect_ok(&none.daemon, "GET", "/containers", None);
        assert_eq!(listed["containers"], json!([]));
        let reason = listed["reason"].as_str().expect("reason when no runtime");
        assert!(!reason.is_empty(), "{listed}");
    } else {
        // This host has a runtime in a fixed fallback directory that no PATH
        // override can hide; the empty-runtime response builder is covered by
        // the daemon unit test container_responses_report_a_reason_when_nothing_is_available.
        eprintln!("host has an installed container runtime; empty-runtime route case covered by unit test");
    }

    // Probe timeout: a hung list command is killed by the 15s bound and the
    // route answers 400 with an explanation instead of hanging.
    let slow_bin = tempfile::tempdir_in(std::env::temp_dir()).unwrap();
    write_executable(
        slow_bin.path(),
        "docker",
        "#!/bin/sh\nif [ \"$1\" = \"ps\" ]; then sleep 30; fi\nexit 0\n",
    );
    let mut options = DaemonOptions::default();
    options.path = Some(format!("{}:/usr/bin:/bin", slow_bin.path().display()));
    let slow = IsolatedDaemon::start_with("pa05-slow", options);
    let started = Instant::now();
    let (status, error) = admin(&slow.daemon, "GET", "/containers?runtime=docker", None);
    assert_eq!(status, 400, "{error}");
    let message = error["error"].as_str().unwrap_or_default().to_lowercase();
    assert!(
        message.contains("timed out") || message.contains("timeout"),
        "{error}"
    );
    assert!(started.elapsed() < Duration::from_secs(25));
}

#[cfg(unix)]
#[test]
fn pa05_real_docker_matches_native_command_when_available() {
    let docker = "/usr/local/bin/docker";
    if !Path::new(docker).is_file() {
        eprintln!("skipping real docker comparison: {docker} not installed");
        return;
    }
    let output = Command::new(docker)
        .args(["ps", "--format", "{{json .}}"])
        .output();
    let Ok(output) = output else {
        eprintln!("skipping real docker comparison: docker could not run");
        return;
    };
    if !output.status.success() {
        eprintln!("skipping real docker comparison: docker daemon unavailable");
        return;
    }
    let native: Vec<(String, String)> = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .filter_map(|row| {
            Some((
                row["ID"].as_str()?.to_string(),
                row["Names"].as_str()?.to_string(),
            ))
        })
        .collect();

    let mut options = DaemonOptions::default();
    options.path = Some("/usr/local/bin:/usr/bin:/bin".to_string());
    let isolated = IsolatedDaemon::start_with("pa05-real", options);
    let listed = expect_ok(&isolated.daemon, "GET", "/containers?runtime=docker", None);
    let containers = listed["containers"].as_array().unwrap();
    let daemon_ids: Vec<String> = containers
        .iter()
        .filter_map(|target| target["container_id"].as_str().map(str::to_string))
        .collect();
    let daemon_names: Vec<String> = containers
        .iter()
        .filter_map(|target| target["container_name"].as_str().map(str::to_string))
        .collect();
    assert_eq!(daemon_ids.len(), native.len(), "count mismatch: {listed}");
    for (id, name) in &native {
        assert!(daemon_ids.contains(id), "missing {id} in {daemon_ids:?}");
        assert!(daemon_names.contains(name), "missing {name}");
    }
    // Targets carry the exec shape built from the same runtime table.
    for target in containers {
        assert_eq!(target["exec_binary"], docker);
        let args = target["exec_args"].as_array().unwrap();
        assert_eq!(args[0], "exec");
        assert_eq!(args[1], "-it");
        assert_eq!(args[3], "/bin/sh");
    }

    // includeStopped never returns fewer containers than the running-only list.
    let all = expect_ok(
        &isolated.daemon,
        "GET",
        "/containers?runtime=docker&includeStopped=true",
        None,
    );
    assert!(
        all["containers"].as_array().unwrap().len() >= containers.len(),
        "includeStopped lost containers: {all}"
    );
}

// ── PM14 · preview / execute definition binding over a real loopback SSH ────

#[cfg(unix)]
struct SshdFixture {
    child: Child,
    port: u16,
    user: String,
    key_path: PathBuf,
    root: PathBuf,
}

#[cfg(unix)]
impl SshdFixture {
    fn start() -> Option<Self> {
        let sshd = if Path::new("/usr/sbin/sshd").is_file() {
            "/usr/sbin/sshd"
        } else if Path::new("/usr/sbin/sshd").is_file() {
            "/usr/sbin/sshd"
        } else {
            eprintln!("skipping PM14 live test: /usr/sbin/sshd not available");
            return None;
        };
        let keygen = if Path::new("/usr/bin/ssh-keygen").is_file() {
            "/usr/bin/ssh-keygen"
        } else {
            eprintln!("skipping PM14 live test: ssh-keygen not available");
            return None;
        };
        #[cfg(target_os = "macos")]
        let base = PathBuf::from("/tmp");
        #[cfg(not(target_os = "macos"))]
        let base = std::env::temp_dir();
        let root = tempfile::Builder::new()
            .prefix("a2s-p3-sshd-")
            .tempdir_in(base)
            .expect("sshd temp root")
            .keep();
        let host_key = root.join("host_key");
        let client_key = root.join("client_key");
        for key in [&host_key, &client_key] {
            let status = Command::new(keygen)
                .args(["-q", "-t", "ed25519", "-N", "", "-f"])
                .arg(key)
                .status()
                .expect("run ssh-keygen");
            assert!(status.success(), "ssh-keygen failed");
        }
        fs::copy(root.join("client_key.pub"), root.join("authorized_keys"))
            .expect("authorized_keys");
        let addr = free_loopback_addr();
        let port: u16 = addr
            .rsplit(':')
            .next()
            .and_then(|value| value.parse().ok())
            .expect("port from free_loopback_addr");
        let config = format!(
            "Port {port}\nListenAddress 127.0.0.1\nHostKey {}\nPidFile {}\nAuthorizedKeysFile {}\nStrictModes no\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPubkeyAuthentication yes\nChallengeResponseAuthentication no\nLogLevel ERROR\n",
            host_key.display(),
            root.join("sshd.pid").display(),
            root.join("authorized_keys").display(),
        );
        let config_path = root.join("sshd_config");
        fs::write(&config_path, config).unwrap();
        let stderr = fs::File::create(root.join("sshd.log")).unwrap();
        let child = Command::new(sshd)
            .arg("-D")
            .arg("-f")
            .arg(&config_path)
            .arg("-e")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::from(stderr))
            .spawn()
            .expect("spawn sshd");
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            if TcpStream::connect_timeout(
                &format!("127.0.0.1:{port}").parse().unwrap(),
                Duration::from_millis(200),
            )
            .is_ok()
            {
                let output = Command::new("id").arg("-un").output().expect("id -un");
                let user = String::from_utf8_lossy(&output.stdout).trim().to_string();
                return Some(Self {
                    child,
                    port,
                    user,
                    key_path: client_key,
                    root,
                });
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        let log = fs::read_to_string(root.join("sshd.log")).unwrap_or_default();
        eprintln!("skipping PM14 live test: sshd did not start: {log}");
        None
    }
}

#[cfg(unix)]
impl Drop for SshdFixture {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_dir_all(&self.root);
    }
}

#[cfg(unix)]
fn define_playbook(daemon: &TestDaemon, definition: &Value) -> Value {
    expect_ok(daemon, "POST", "/playbooks", Some(definition.clone()))
}

#[cfg(unix)]
#[test]
fn pm14_preview_and_run_bind_one_definition_snapshot() {
    let Some(sshd) = SshdFixture::start() else {
        return;
    };
    #[cfg(target_os = "macos")]
    let base = PathBuf::from("/tmp");
    #[cfg(not(target_os = "macos"))]
    let base = std::env::temp_dir();
    let scratch = tempfile::Builder::new()
        .prefix("a2s-p3-pm14-")
        .tempdir_in(base)
        .expect("pm14 scratch")
        .keep();
    let one = scratch.join("one.count");
    let two = scratch.join("two.count");
    let wait_count = scratch.join("wait.count");
    let tamper_file = scratch.join("tamper.count");
    let three = scratch.join("three.count");

    let isolated = IsolatedDaemon::start("pm14");
    let daemon = &isolated.daemon;
    expect_ok(
        daemon,
        "POST",
        "/hosts",
        Some(json!({
            "name": "poc",
            "host": "127.0.0.1",
            "user": sshd.user,
            "port": sshd.port,
            "key_path": sshd.key_path.display().to_string()
        })),
    );
    // Approval policy for the wait marker only.
    fs::write(
        daemon.dir.join("approval_policies.toml"),
        r#"mode = "ask"

[[policies]]
name = "p3 playbook wait marker"
hosts = ["poc"]
command_pattern = "*A2S_P3_WAIT*"
requires_approval = true
ttl_secs = 30
"#,
    )
    .unwrap();

    let a_definition = json!({
        "name": "probe",
        "description": "A: two append steps",
        "steps": [
            format!("echo one >> {}", one.display()),
            format!("echo one >> {}", two.display())
        ]
    });
    define_playbook(daemon, &a_definition);
    let listed = expect_ok(daemon, "GET", "/playbooks", None);
    let expected_a = listed[0].clone();
    assert_eq!(expected_a["name"], "probe");

    // Preview A against the authoritative definition succeeds and runs nothing.
    let preview_a = expect_ok(
        daemon,
        "POST",
        "/playbooks/probe/dry-run",
        Some(json!({"params": {}, "expected_playbook": expected_a})),
    );
    assert_eq!(
        preview_a["steps"][0]["command_resolved"],
        a_definition["steps"][0]
    );
    assert_eq!(line_count(&one), 0);
    assert_eq!(line_count(&two), 0);

    // A → B → A: another client replaces the playbook with B; the original
    // window, still holding A, previews with expected A and is refused with
    // 409. It does not submit a run; A's counters stay at zero.
    let b_definition = json!({
        "name": "probe",
        "description": "B: preview-only steps",
        "steps": ["echo preview-only", "echo preview-only"]
    });
    define_playbook(daemon, &b_definition);
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/probe/dry-run",
        Some(json!({"params": {}, "expected_playbook": expected_a})),
    );
    assert_eq!(status, 409, "preview with stale A must be refused: {error}");
    assert!(
        error["error"]
            .as_str()
            .unwrap_or_default()
            .contains("changed since it was loaded"),
        "{error}"
    );
    assert_eq!(line_count(&one), 0, "refused preview must execute nothing");
    assert_eq!(line_count(&two), 0, "refused preview must execute nothing");

    // Another client restores A; a client still holding B cannot run now.
    define_playbook(daemon, &expected_a);
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/run",
        Some(json!({
            "playbook": "probe",
            "host": "poc",
            "expected_playbook": b_definition
        })),
    );
    assert_eq!(status, 409, "run with stale B must be refused: {error}");
    assert_eq!(line_count(&one), 0);
    assert_eq!(line_count(&two), 0);

    // Reload A, preview A, confirm and run A: each counter increases by one.
    let reloaded = expect_ok(daemon, "GET", "/playbooks", None);
    let fresh_a = reloaded
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["name"] == "probe")
        .unwrap()
        .clone();
    assert_eq!(fresh_a, expected_a);
    let preview = expect_ok(
        daemon,
        "POST",
        "/playbooks/probe/dry-run",
        Some(json!({"params": {}, "expected_playbook": fresh_a})),
    );
    assert_eq!(
        preview["steps"][0]["command_resolved"],
        a_definition["steps"][0]
    );
    let run = expect_ok(
        daemon,
        "POST",
        "/playbooks/run",
        Some(json!({
            "playbook": "probe",
            "host": "poc",
            "expected_playbook": fresh_a
        })),
    );
    assert_eq!(run["success"], true, "{run}");
    assert_eq!(line_count(&one), 1, "{run}");
    assert_eq!(line_count(&two), 1, "{run}");

    // Preview then external edit: run with the stale definition is refused.
    let preview = expect_ok(
        daemon,
        "POST",
        "/playbooks/probe/dry-run",
        Some(json!({"params": {}, "expected_playbook": fresh_a})),
    );
    assert_eq!(preview["steps"].as_array().unwrap().len(), 2);
    define_playbook(daemon, &b_definition);
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/run",
        Some(json!({
            "playbook": "probe",
            "host": "poc",
            "expected_playbook": fresh_a
        })),
    );
    assert_eq!(status, 409, "{error}");
    assert_eq!(line_count(&one), 1);
    assert_eq!(line_count(&two), 1);
    define_playbook(daemon, &fresh_a);

    // Preview then delete: run is refused and executes nothing.
    expect_ok(
        daemon,
        "POST",
        "/playbooks/probe/dry-run",
        Some(json!({"params": {}, "expected_playbook": fresh_a})),
    );
    expect_ok(daemon, "DELETE", "/playbooks/probe", None);
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/run",
        Some(json!({
            "playbook": "probe",
            "host": "poc",
            "expected_playbook": fresh_a
        })),
    );
    assert!(status == 400 || status == 404, "{status} {error}");
    assert_eq!(line_count(&one), 1);
    define_playbook(daemon, &fresh_a);

    // Name mismatch, invalid expected definition and deleted playbook on the
    // preview route: all refused with zero execution.
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/probe/dry-run",
        Some(json!({"playbook": "other", "expected_playbook": fresh_a})),
    );
    assert_eq!(status, 400, "{error}");
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/probe/dry-run",
        Some(json!({"expected_playbook": "not-an-object"})),
    );
    assert_eq!(status, 400, "{error}");
    assert!(
        error["error"]
            .as_str()
            .unwrap_or_default()
            .contains("invalid expected_playbook"),
        "{error}"
    );
    assert_eq!(line_count(&one), 1);
    assert_eq!(line_count(&two), 1);

    // Parameter definition: daemon binds the definition, while the client
    // binds params locally. Changing a param default changes the definition
    // (409); passing different request params with the same definition runs
    // the requested params.
    let param_definition = json!({
        "name": "param-probe",
        "description": "parameterised",
        "steps": [],
        "advanced_steps": [{
            "command": format!("echo {{{{who}}}} >> {}", three.display()),
            "description": null,
            "params": [{
                "name": "who",
                "description": null,
                "default": "alpha",
                "required": false
            }]
        }]
    });
    define_playbook(daemon, &param_definition);
    let listed = expect_ok(daemon, "GET", "/playbooks", None);
    let expected_param = listed
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["name"] == "param-probe")
        .unwrap()
        .clone();
    let preview = expect_ok(
        daemon,
        "POST",
        "/playbooks/param-probe/dry-run",
        Some(json!({"params": {}, "expected_playbook": expected_param})),
    );
    assert_eq!(
        preview["steps"][0]["command_resolved"],
        format!("echo alpha >> {}", three.display())
    );
    // Changed default -> stale definition refused.
    let mut changed_default = param_definition.clone();
    changed_default["advanced_steps"][0]["params"][0]["default"] = json!("gamma");
    define_playbook(daemon, &changed_default);
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/param-probe/dry-run",
        Some(json!({"params": {}, "expected_playbook": expected_param})),
    );
    assert_eq!(status, 409, "{error}");
    assert_eq!(line_count(&three), 0);
    define_playbook(daemon, &param_definition);
    // Same definition, run with a different param value: executes beta.
    let run = expect_ok(
        daemon,
        "POST",
        "/playbooks/run",
        Some(json!({
            "playbook": "param-probe",
            "host": "poc",
            "params": {"who": "beta"},
            "expected_playbook": expected_param
        })),
    );
    assert_eq!(run["success"], true, "{run}");
    assert_eq!(
        run["steps_completed"][0]["command"],
        format!("echo beta >> {}", three.display())
    );
    assert_eq!(line_count(&three), 1);
    let content = fs::read_to_string(&three).unwrap();
    assert!(content.contains("beta"), "{content}");

    // Approval wait: the verified snapshot is what executes even if the stored
    // playbook is replaced while the approval card is pending.
    let wait_definition = json!({
        "name": "wait-probe",
        "description": "approval snapshot",
        "steps": [format!("echo A2S_P3_WAIT_MARK >> {}", wait_count.display())]
    });
    define_playbook(daemon, &wait_definition);
    let listed = expect_ok(daemon, "GET", "/playbooks", None);
    let expected_wait = listed
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["name"] == "wait-probe")
        .unwrap()
        .clone();
    let url = daemon.url("/playbooks/run");
    let token = daemon.token.clone();
    let body = json!({
        "playbook": "wait-probe",
        "host": "poc",
        "expected_playbook": expected_wait
    });
    let handle = std::thread::spawn(move || {
        let response = reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(60))
            .build()
            .unwrap()
            .post(&url)
            .bearer_auth(&token)
            .json(&body)
            .send()
            .expect("POST /playbooks/run");
        let status = response.status().as_u16();
        let text = response.text().unwrap_or_default();
        (
            status,
            serde_json::from_str::<Value>(&text).unwrap_or(Value::String(text)),
        )
    });
    let mut card = None;
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        let approvals = expect_ok(daemon, "GET", "/approvals", None);
        if let Some(found) = approvals.as_array().and_then(|rows| {
            rows.iter().find(|row| {
                row["status"] == "pending"
                    && row["command"]
                        .as_str()
                        .unwrap_or_default()
                        .contains("A2S_P3_WAIT_MARK")
            })
        }) {
            card = Some(found.clone());
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let card = card.expect("wait-probe must raise an approval card");
    assert!(
        card["command"]
            .as_str()
            .unwrap_or_default()
            .contains("A2S_P3_WAIT_MARK"),
        "{card}"
    );
    // Another client swaps the stored definition while the card is pending.
    define_playbook(
        daemon,
        &json!({
            "name": "wait-probe",
            "description": "replaced while waiting",
            "steps": [format!("echo A2S_P3_TAMPER >> {}", tamper_file.display())]
        }),
    );
    let approval_id = card["id"].as_str().expect("approval id");
    expect_ok(
        daemon,
        "POST",
        &format!("/approvals/{approval_id}/approve"),
        None,
    );
    let (status, result) = handle.join().expect("run thread");
    assert_eq!(status, 200, "{result}");
    assert_eq!(result["success"], true, "{result}");
    assert_eq!(
        result["steps_completed"][0]["command"],
        wait_definition["steps"][0]
    );
    assert_eq!(line_count(&wait_count), 1, "{result}");
    assert_eq!(line_count(&tamper_file), 0, "{result}");

    // Legacy clients omitting expected_playbook keep working (current stored
    // definition runs) on both preview and run.
    define_playbook(daemon, &a_definition);
    let legacy_preview = expect_ok(
        daemon,
        "POST",
        "/playbooks/probe/dry-run",
        Some(json!({"params": {}})),
    );
    assert_eq!(
        legacy_preview["steps"][0]["command_resolved"],
        a_definition["steps"][0]
    );
    let legacy_run = expect_ok(
        daemon,
        "POST",
        "/playbooks/run",
        Some(json!({"playbook": "probe", "host": "poc"})),
    );
    assert_eq!(legacy_run["success"], true, "{legacy_run}");
    assert_eq!(line_count(&one), 2);
    assert_eq!(line_count(&two), 2);

    let _ = fs::remove_dir_all(&scratch);
}

fn register_connection_peer(
    broker: &TestDaemon,
    alias: &str,
    peer: &TestDaemon,
    token: &str,
) -> String {
    let cli = || {
        let mut command = Command::new(CLI_BINARY);
        command
            .env(CONFIG_DIR_ENV, &broker.dir)
            .env("AGENT2SSH_SECRETS_BACKEND", "memory")
            .env_remove("AGENT2SSH_DAEMON_ADDR")
            .args(["daemon", "registry"]);
        command
    };
    let snapshot = || {
        let output = cli().arg("list").output().expect("list local registry");
        assert!(output.status.success());
        let reply: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(reply["ok"], true, "{reply}");
        reply["snapshot"]["revision"].as_str().unwrap().to_owned()
    };
    let mut child = cli()
        .arg("apply")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("edit local registry");
    serde_json::to_writer(
        child.stdin.take().unwrap(),
        &json!({
            "expected_revision": snapshot(), "operation": "add",
            "alias": alias, "url": peer.url(""), "credential": {"mode":"token","token":token}
        }),
    )
    .unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    let receipt: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(receipt["ok"], true, "{receipt}");
    snapshot()
}

#[test]
fn m14_registered_connection_guards_keep_the_legacy_endpoint() {
    let broker = IsolatedDaemon::start("m14-broker");
    let peer = IsolatedDaemon::start("m14-peer");
    let broker = &broker.daemon;
    let scoped_token = peer.seed_scoped_token();
    let peer = &peer.daemon;
    for service in [broker, peer] {
        expect_ok(
            service,
            "POST",
            "/hosts",
            Some(json!({"name":"same alias","host":"127.0.0.1"})),
        );
    }
    let registry = register_connection_peer(broker, "peer", peer, &peer.token);
    let binding = expect_ok(
        broker,
        "POST",
        "/remote-workflow/bind",
        Some(json!({"alias":"peer","registry":registry})),
    );
    let health = &binding["health"];
    assert!(health["capabilities"]
        .as_array()
        .unwrap()
        .iter()
        .any(|capability| capability == "remote.workflow.connection_control"));
    let instance = health["instance_id"].as_str().unwrap();
    let prefix = format!("/remote-workflow/peer/{registry}/{instance}");
    let path = format!("{prefix}/connections/same%20alias/disconnect");
    let route = &binding["routes"][0];
    let expected =
        json!({"expected_route":{"profiles":route["profiles"],"proxies":route["proxies"]}});
    let wrong = json!({"expected_route":{"profiles":[{"name":"same alias","host":"another"}],"proxies":[]}});
    let stale_instance = format!(
        "/remote-workflow/peer/{registry}/00000000-0000-0000-0000-000000000000/connections/same%20alias/connect"
    );

    let (code, error) = admin(broker, "POST", &stale_instance, Some(expected.clone()));
    assert_eq!(
        (code, error["code"].as_str()),
        (409, Some("remote_instance_changed")),
        "{error}"
    );
    let (code, error) = admin(broker, "POST", &path, Some(wrong));
    assert_eq!(
        (code, error["code"].as_str()),
        (409, Some("route_changed")),
        "{error}"
    );
    let (code, error) = admin(broker, "POST", &path, None);
    assert_eq!(code, 400, "{error}");
    assert!(error["error"]
        .as_str()
        .unwrap()
        .contains("confirmed SSH route"));
    expect_ok(
        peer,
        "POST",
        "/gate/pause",
        Some(json!({"reason":"m14 probe"})),
    );
    let (code, error) = admin(broker, "POST", &path, Some(expected.clone()));
    assert_ne!(code, 200, "{error}");
    assert!(error.to_string().contains("paused"), "{error}");
    expect_ok(
        peer,
        "POST",
        "/gate/resume",
        Some(json!({"reason":"m14 probe"})),
    );
    let broker_audit = line_count(&broker.dir.join("audit.jsonl"));
    let peer_audit = line_count(&peer.dir.join("audit.jsonl"));
    assert_eq!(
        expect_ok(broker, "POST", &path, Some(expected.clone()))["ok"],
        true
    );
    assert_eq!(line_count(&broker.dir.join("audit.jsonl")), broker_audit);
    assert_eq!(line_count(&peer.dir.join("audit.jsonl")), peer_audit + 1);

    // Existing CLI/API callers use the same endpoint without a request body.
    assert_eq!(
        expect_ok(peer, "POST", "/connections/same%20alias/disconnect", None)["ok"],
        true
    );
    let scoped_registry = register_connection_peer(broker, "scoped", peer, scoped_token);
    let scoped_path = format!(
        "/remote-workflow/scoped/{scoped_registry}/{instance}/connections/same%20alias/disconnect"
    );
    let (code, error) = admin(broker, "POST", &scoped_path, Some(expected));
    assert_eq!(
        (code, error["code"].as_str()),
        (403, Some("remote_workflow_scoped")),
        "{error}"
    );
}

#[cfg(unix)]
#[test]
fn m14_registered_connection_lifecycle_stays_on_the_selected_service() {
    let Some(sshd) = SshdFixture::start() else {
        assert_ne!(
            std::env::var("AGENT2SSH_TEST_REQUIRE_SSH").as_deref(),
            Ok("1")
        );
        return;
    };
    let broker = IsolatedDaemon::start("m14-live-broker");
    let peer = IsolatedDaemon::start("m14-live-peer");
    let broker = &broker.daemon;
    let peer = &peer.daemon;
    let host = json!({
        "name":"fixture", "host":"127.0.0.1", "port":sshd.port,
        "user":sshd.user, "key_path":sshd.key_path,
    });
    for service in [broker, peer] {
        expect_ok(service, "POST", "/hosts", Some(host.clone()));
    }
    let registry = register_connection_peer(broker, "peer", peer, &peer.token);
    let binding = expect_ok(
        broker,
        "POST",
        "/remote-workflow/bind",
        Some(json!({"alias":"peer","registry":registry})),
    );
    let instance = binding["health"]["instance_id"].as_str().unwrap();
    let base = format!("/remote-workflow/peer/{registry}/{instance}/connections");
    let route = &binding["routes"][0];
    let body = json!({"expected_route":{"profiles":route["profiles"],"proxies":route["proxies"]}});
    for (action, connected) in [
        ("connect", true),
        ("reconnect", true),
        ("disconnect", false),
    ] {
        let path = format!("{base}/fixture/{action}");
        let receipt = expect_ok(broker, "POST", &path, Some(body.clone()));
        assert_eq!(receipt["ok"], true);
        let remote = expect_ok(broker, "GET", &base, None);
        assert_eq!(remote[0]["host"], "fixture", "{remote}");
        assert_eq!(remote[0]["connected"], connected, "{remote}");
        let local = expect_ok(broker, "GET", "/connections", None);
        assert_eq!(local[0]["connected"], false, "{local}");
    }

    fs::write(
        peer.dir.join("approval_policies.toml"),
        "mode = \"ask\"\n[[policies]]\nname = \"m14 disconnect\"\nhosts = [\"fixture\"]\ncommand_pattern = \"disconnect\"\nrequires_approval = true\nttl_secs = 30\n",
    ).unwrap();
    expect_ok(
        broker,
        "POST",
        &format!("{base}/fixture/connect"),
        Some(body.clone()),
    );
    std::thread::scope(|scope| {
        let operation = scope.spawn(|| {
            admin(
                broker,
                "POST",
                &format!("{base}/fixture/disconnect"),
                Some(body.clone()),
            )
        });
        let deadline = Instant::now() + Duration::from_secs(10);
        let id = loop {
            let rows = expect_ok(peer, "GET", "/approvals", None);
            if let Some(id) = rows
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["status"] == "pending")
                .and_then(|row| row["id"].as_str())
            {
                break id.to_owned();
            }
            assert!(
                Instant::now() < deadline,
                "the peer never presented the approval"
            );
            std::thread::sleep(Duration::from_millis(50));
        };
        let mut changed = host.clone();
        changed["host"] = json!("localhost");
        fs::write(
            peer.dir.join("hosts.json"),
            json!({"schema_version":1,"hosts":[changed]}).to_string(),
        )
        .unwrap();
        expect_ok(peer, "POST", &format!("/approvals/{id}/approve"), None);
        let (status, error) = operation.join().unwrap();
        assert_eq!(
            (status, error["code"].as_str()),
            (409, Some("route_changed")),
            "{error}"
        );
        let remote = expect_ok(broker, "GET", &base, None);
        assert_eq!(
            remote[0]["connected"], true,
            "stale confirmation disconnected the transport: {remote}"
        );
    });
}

#[test]
fn m15_live_activity_stays_on_the_bound_peer_and_closes_on_registry_change() {
    use std::io::{BufRead, BufReader};
    let broker = IsolatedDaemon::start("m15-events-broker");
    let peer = IsolatedDaemon::start("m15-events-peer");
    let scoped = peer.seed_scoped_token();
    let (broker, peer) = (&broker.daemon, &peer.daemon);
    let registry = register_connection_peer(broker, "peer", peer, &peer.token);
    let binding = expect_ok(
        broker,
        "POST",
        "/remote-workflow/bind",
        Some(json!({"alias":"peer","registry":registry})),
    );
    let instance = binding["health"]["instance_id"].as_str().unwrap();
    let usage = format!("/remote-workflow/peer/{registry}/{instance}/sessions/usage");
    let occupied = expect_ok(broker, "GET", &usage, None);
    assert_eq!(occupied["sessions"], json!([]));
    assert_eq!(
        admin(broker, "GET", &format!("{usage}?host=a"), None).0,
        400
    );
    let path = format!("/remote-workflow/peer/{registry}/{instance}/events/stream");
    let bad = path.replace(instance, "00000000-0000-0000-0000-000000000000");
    let (status, error) = admin(broker, "GET", &bad, None);
    assert_eq!(
        (status, error["code"].as_str()),
        (409, Some("remote_instance_changed"))
    );
    assert_eq!(admin(broker, "GET", &format!("{path}?from=1"), None).0, 400);
    let response = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(8))
        .build()
        .unwrap()
        .get(broker.url(&path))
        .bearer_auth(&broker.token)
        .send()
        .unwrap()
        .error_for_status()
        .unwrap();
    assert_eq!(response.headers()["content-type"], "text/event-stream");
    let mut frames = BufReader::new(response).lines().filter_map(|line| {
        let line = line.unwrap();
        line.strip_prefix("data:")
            .map(|v| serde_json::from_str::<Value>(v).unwrap())
    });
    assert_eq!(frames.next().unwrap()["event_type"], "stream_connected");
    for (service, reason) in [(broker, "local-only"), (peer, "peer-only")] {
        expect_ok(
            service,
            "POST",
            "/gate/pause",
            Some(json!({"reason":reason})),
        );
    }
    let change = frames.find(|e| e["event_type"] == "gate_changed").unwrap();
    assert_eq!(change["data"]["reason"], "peer-only");
    let next = register_connection_peer(broker, "restricted", peer, &scoped);
    expect_ok(peer, "POST", "/gate/resume", Some(json!({})));
    assert!(frames.next().is_none());
    let usage = format!("/remote-workflow/restricted/{next}/{instance}/sessions/usage");
    assert_eq!(admin(broker, "GET", &usage, None).0, 403);
    let restricted = format!("/remote-workflow/restricted/{next}/{instance}/events/stream");
    let (status, error) = admin(broker, "GET", &restricted, None);
    assert_eq!(
        (status, error["code"].as_str()),
        (403, Some("remote_workflow_scoped"))
    );
}

#[test]
fn m16_registered_settings_reject_scoped_stale_and_unlisted_operations() {
    let broker = IsolatedDaemon::start("m16-broker");
    let peer = IsolatedDaemon::start("m16-peer");
    let scoped = peer.seed_scoped_token();
    let (broker, peer) = (&broker.daemon, &peer.daemon);
    let restricted = register_connection_peer(broker, "scoped", peer, &scoped);
    let instance = expect_ok(peer, "GET", "/health", None)["instance_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let original = format!("/remote-workflow/scoped/{restricted}/{instance}");
    for (method, op) in [
        ("GET", "config/export"),
        ("GET", "ssh-sync/diff"),
        ("GET", "doctor"),
        ("GET", "prompts/pending"),
        ("GET", "secrets/status"),
        ("DELETE", "passphrase-cache"),
    ] {
        let (status, error) = admin(broker, method, &format!("{original}/{op}"), None);
        assert_eq!(
            (status, error["code"].as_str()),
            (403, Some("remote_workflow_scoped")),
            "{op}"
        );
    }
    let registry = register_connection_peer(broker, "peer", peer, &peer.token);
    let prefix = format!("/remote-workflow/peer/{registry}/{instance}");
    assert_eq!(
        admin(broker, "GET", &format!("{original}/doctor"), None).0,
        409
    );
    let stale = format!("/remote-workflow/peer/{registry}/00000000-0000-0000-0000-000000000000");
    assert_eq!(
        admin(
            broker,
            "POST",
            &format!("{stale}/config/import"),
            Some(json!({"hosts":[]}))
        )
        .0,
        409
    );
    for op in [
        "secrets/unlock",
        "secrets/change-password",
        "doctor",
        "config/export",
        "passphrase-cache",
    ] {
        assert!(
            admin(broker, "POST", &format!("{prefix}/{op}"), Some(json!({}))).0 >= 400,
            "{op}"
        );
    }
    assert_eq!(
        admin(broker, "GET", &format!("{prefix}/doctor?alias=other"), None).0,
        400
    );
    assert!(!peer.dir.join("policy.toml").exists());
}

#[cfg(unix)]
#[test]
fn m16_configuration_imports_and_sync_write_only_the_selected_profile() {
    let broker = IsolatedDaemon::start("m16-config-broker");
    let remote = IsolatedDaemon::start("m16-config-peer");
    let (local, peer) = (&broker.daemon, &remote.daemon);
    fs::create_dir_all(remote.home.join(".ssh")).unwrap();
    let config = remote.home.join(".ssh/config");
    fs::write(&config, "Host untouched\n    HostName 192.0.2.2\n").unwrap();
    let registry = register_connection_peer(local, "peer", peer, &peer.token);
    let binding = expect_ok(
        local,
        "POST",
        "/remote-workflow/bind",
        Some(json!({"alias":"peer","registry":registry})),
    );
    let instance = binding["health"]["instance_id"].as_str().unwrap();
    let prefix = format!("/remote-workflow/peer/{registry}/{instance}");
    let read = |path: &str| expect_ok(local, "GET", &format!("{prefix}/{path}"), None);
    let write = |path: &str, body| expect_ok(local, "POST", &format!("{prefix}/{path}"), body);
    let bundle = json!({"hosts":[{"name":"new-peer","host":"192.0.2.3","port":22}]});
    let preview = write("config/import/preview", Some(bundle.clone()));
    assert_eq!(preview["hosts_to_add"], json!(["new-peer"]));
    assert_eq!(read("config/export")["hosts"], json!([]));
    assert_eq!(write("config/import", Some(bundle))["hosts_added"], 1);
    assert_eq!(read("config/export")["hosts"][0]["name"], "new-peer");
    assert!(!read("config/templates").as_array().unwrap().is_empty());
    let result = write(
        "config/templates/apply",
        Some(json!({"templateId":"development"})),
    );
    assert!(result["rollback_snapshot_id"].is_string());
    assert!(peer.dir.join("policy.toml").exists());
    assert!(!local.dir.join("policy.toml").exists());
    assert!(read("ssh-sync/diff").to_string().contains("new-peer"));
    let result = write("ssh-sync/export", None);
    let saved = Path::new(result["path"].as_str().unwrap());
    assert!(saved
        .canonicalize()
        .unwrap()
        .starts_with(remote.home.canonicalize().unwrap()));
    assert!(fs::read_to_string(saved).unwrap().contains("new-peer"));
    assert_eq!(
        fs::read_to_string(&config).unwrap(),
        "Host untouched\n    HostName 192.0.2.2\n"
    );
    assert_eq!(
        expect_ok(local, "GET", "/config/export", None)["hosts"],
        json!([])
    );
    assert_eq!(read("doctor")["checks"][1]["id"], "config_directory");
    assert!(read("secrets/status")["unlocked"].is_boolean());
    assert_eq!(read("prompts/pending")["count"], 0);
    assert_eq!(
        admin(
            local,
            "POST",
            &format!("{prefix}/prompts/respond"),
            Some(json!({"nonce":"expired","answer":"fixture"}))
        )
        .0,
        404
    );
    let cache = format!("{prefix}/passphrase-cache/new-peer");
    assert_eq!(
        expect_ok(
            local,
            "PUT",
            &cache,
            Some(json!({"passphrase":"fixture-only"}))
        )["ok"],
        true
    );
    assert_eq!(expect_ok(local, "DELETE", &cache, None)["ok"], true);
    assert_eq!(
        expect_ok(local, "DELETE", &format!("{prefix}/passphrase-cache"), None)["ok"],
        true
    );
}
