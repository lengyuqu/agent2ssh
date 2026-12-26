#![cfg(feature = "daemon")]

//! Real-daemon contract tests for the Mac-side daemon contracts the Windows
//! client is blocked on: PA04 playbook writes, PA06 MCP client integration,
//! PA07 Agent Skill harnesses, PA08 CLI PATH, PA09 approval posture and
//! PA13 local environment listing.
//!
//! Each test spawns its own `agent2ssh-daemon` with an isolated config
//! directory and an isolated `HOME` (and, on Unix, a minimal `PATH`) so the
//! real user's shell profiles and agent configs are never touched.

mod common;

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use common::daemon::{free_loopback_addr, TestDaemon};
use serde_json::{json, Value};

const CONFIG_DIR_ENV: &str = "AGENT2SSH_CONFIG_DIR";

// Referenced so the binary is built next to `agent2ssh-daemon`; the
// integration contract writes this binary's path into agent client configs.
const MCP_BINARY: &str = env!("CARGO_BIN_EXE_agent2ssh-mcp");

fn spawn_daemon(config_dir: &Path, addr: &str, home: &Path) -> Child {
    assert!(
        Path::new(MCP_BINARY).is_file(),
        "agent2ssh-mcp was not built"
    );
    let stderr = fs::File::create(config_dir.join("daemon.stderr")).expect("create daemon stderr");
    let mut command = Command::new(env!("CARGO_BIN_EXE_agent2ssh-daemon"));
    command
        .env(CONFIG_DIR_ENV, config_dir)
        .env("AGENT2SSH_DAEMON_ADDR", addr)
        .env("AGENT2SSH_LOG", "warn")
        .env("AGENT2SSH_SECRETS_BACKEND", "memory")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(stderr));
    #[cfg(unix)]
    {
        command
            .env("HOME", home)
            .env("SHELL", "/bin/zsh")
            .env("PATH", "/usr/bin:/bin");
    }
    #[cfg(not(unix))]
    let _ = home;
    command.spawn().expect("spawn agent2ssh-daemon")
}

struct IsolatedDaemon {
    daemon: TestDaemon,
    home: PathBuf,
    root: PathBuf,
}

impl IsolatedDaemon {
    fn start(label: &str) -> Self {
        let root = tempfile::Builder::new()
            .prefix(&format!("a2s-p2-{label}-"))
            .tempdir_in(std::env::temp_dir())
            .expect("create temp root")
            .keep();
        let config_dir = root.join("config");
        let home = root.join("home");
        fs::create_dir_all(&config_dir).expect("create config dir");
        fs::create_dir_all(&home).expect("create home");
        let token = format!("native-p2-token-{label}-{}", std::process::id());
        fs::write(config_dir.join("daemon.token"), &token).expect("seed daemon.token");
        let addr = free_loopback_addr();
        let child = spawn_daemon(&config_dir, &addr, &home);
        let mut daemon = TestDaemon {
            child,
            dir: config_dir,
            addr,
            token,
        };
        daemon.wait_until_serving().expect("daemon /health");
        Self { daemon, home, root }
    }

    fn restart(&mut self) {
        // SIGTERM lets the daemon clean up its PID/identity publication, the
        // way a normal service restart does; SIGKILL would leave a retained
        // PID file that the next start intentionally refuses to overwrite.
        #[cfg(unix)]
        {
            let _ = Command::new("/bin/kill")
                .args(["-TERM", &self.daemon.child.id().to_string()])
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
        #[cfg(not(unix))]
        {
            let _ = self.daemon.child.kill();
            let _ = self.daemon.child.wait();
        }
        self.daemon.addr = free_loopback_addr();
        self.daemon.child = spawn_daemon(&self.daemon.dir, &self.daemon.addr, &self.home);
        self.daemon
            .wait_until_serving()
            .expect("daemon /health after restart");
    }

    fn seed_scoped_token(&self) -> &'static str {
        let token = "native-p2-scoped-token";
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

#[test]
fn p2_capabilities_are_declared() {
    let isolated = IsolatedDaemon::start("caps");
    let (status, health) = admin(&isolated.daemon, "GET", "/health", None);
    assert_eq!(status, 200);
    let capabilities: std::collections::BTreeSet<&str> = health["capabilities"]
        .as_array()
        .expect("capabilities array")
        .iter()
        .map(|value| value.as_str().unwrap())
        .collect();
    for expected in [
        "playbooks.write",
        "playbooks.run_expected",
        "playbooks.dry_run_expected",
        "integrations.mcp",
        "integrations.skills",
        "cli.path",
        "approval.mode",
        "local-environments.list",
    ] {
        assert!(
            capabilities.contains(expected),
            "health is missing capability {expected}: {capabilities:?}"
        );
    }
}

#[test]
fn pa09_approval_mode_round_trip_behavior_persistence_and_admin_gate() {
    let mut isolated = IsolatedDaemon::start("pa09");
    let daemon = &isolated.daemon;

    assert_eq!(
        expect_ok(daemon, "GET", "/approval/mode", None),
        json!({"mode": "ask"})
    );
    let (status, error) = admin(
        daemon,
        "PUT",
        "/approval/mode",
        Some(json!({"mode": "bogus"})),
    );
    assert_eq!(status, 400, "{error}");
    assert!(error["error"].is_string());
    assert_eq!(
        expect_ok(daemon, "GET", "/approval/mode", None),
        json!({"mode": "ask"})
    );

    let scoped = isolated.seed_scoped_token();
    for (method, body) in [("GET", None), ("PUT", Some(json!({"mode": "full"})))] {
        let (status, _) = api(daemon, scoped, method, "/approval/mode", body);
        assert_eq!(status, 403, "{method} /approval/mode must be admin only");
    }

    for mode in ["ask", "auto", "full"] {
        let switched = expect_ok(daemon, "PUT", "/approval/mode", Some(json!({"mode": mode})));
        assert_eq!(switched, json!({"mode": mode}));
        assert_eq!(
            expect_ok(daemon, "GET", "/approval/mode", None),
            json!({"mode": mode})
        );
    }

    // Harmless probes classified by temporary rules: no delete command is
    // ever executed or constructed. `echo ...high` is escalated to high risk;
    // `echo ...blocked` is classified blocked.
    fs::write(
        daemon.dir.join("risk_rules.toml"),
        r#"[high]
patterns = ["echo a2s-pa09-high*"]

[blocked]
patterns = ["echo a2s-pa09-blocked*"]
"#,
    )
    .expect("write temporary risk rules");

    // Full posture: a high-risk command executes without creating an approval
    // card.
    let high = "echo a2s-pa09-high-probe";
    let (status, result) = admin(
        daemon,
        "POST",
        "/local-exec",
        Some(json!({"host": "local", "command": high})),
    );
    assert_eq!(status, 200, "full posture still blocked: {result}");
    assert_eq!(result["exit_code"], 0, "{result}");
    assert!(
        result["stdout"]
            .as_str()
            .unwrap_or_default()
            .contains("a2s-pa09-high-probe"),
        "{result}"
    );
    let approvals = expect_ok(daemon, "GET", "/approvals", None);
    assert_eq!(
        approvals.as_array().map(Vec::len),
        Some(0),
        "full posture created an approval card: {approvals}"
    );

    // A blocked command stays refused under every posture.
    for mode in ["ask", "auto", "full"] {
        expect_ok(daemon, "PUT", "/approval/mode", Some(json!({"mode": mode})));
        let (status, error) = admin(
            daemon,
            "POST",
            "/local-exec",
            Some(json!({"host": "local", "command": "echo a2s-pa09-blocked-probe"})),
        );
        assert_eq!(status, 400, "{mode} allowed blocked command: {error}");
        assert!(
            error["error"]
                .as_str()
                .unwrap_or_default()
                .contains("blocked"),
            "{error}"
        );
    }

    // Persistence across a daemon restart.
    expect_ok(
        daemon,
        "PUT",
        "/approval/mode",
        Some(json!({"mode": "full"})),
    );
    isolated.restart();
    let daemon = &isolated.daemon;
    assert_eq!(
        expect_ok(daemon, "GET", "/approval/mode", None),
        json!({"mode": "full"})
    );
    expect_ok(
        daemon,
        "PUT",
        "/approval/mode",
        Some(json!({"mode": "ask"})),
    );
}

// Legacy TOML omits optional fields at all three levels. The native editor
// uses the typed endpoint and must be able to change step kinds and defaults.
#[test]
fn playbook_typed_edits_accept_omitted_defaults_and_preserve_extensions() {
    let isolated = IsolatedDaemon::start("pm14");
    let daemon = &isolated.daemon;
    let path = daemon.dir.join("playbooks.toml");
    fs::write(
        &path,
        r#"[[playbooks]]
name = "plain"
description = "simple"
steps = ["echo hello"]
future = "keep"

[[playbooks]]
name = "advanced"
description = "parameterized"
steps = []
[[playbooks.advanced_steps]]
command = "echo {{x}}"
[[playbooks.advanced_steps.params]]
name = "x"
default = "before"
"#,
    )
    .unwrap();

    let mut advanced = json!({"name":"advanced","description":"parameterized","steps":[],
        "advanced_steps":[{"command":"echo {{x}}","params":[{"name":"x","default":"after"}]}]});
    let edited = expect_ok(daemon, "POST", "/playbooks", Some(advanced.clone()));
    assert_eq!(edited["advanced_steps"][0]["params"][0]["default"], "after");
    advanced["name"] = json!("plain");
    expect_ok(daemon, "POST", "/playbooks", Some(advanced));
    let rows = expect_ok(daemon, "GET", "/playbooks", None);
    let plain = rows
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["name"] == "plain")
        .unwrap();
    assert_eq!(plain["advanced_steps"], edited["advanced_steps"]);
    assert_eq!(plain["future"], "keep");
    assert!(plain.get("tags").is_none());

    let simple = json!({"name":"advanced","description":"replaced","steps":["echo hello"]});
    let replaced = expect_ok(daemon, "POST", "/playbooks", Some(simple));
    assert!(replaced["advanced_steps"].is_null());
    assert_eq!(replaced["steps"], json!(["echo hello"]));
}

#[test]
fn playbook_typed_replacement_refuses_unrepresented_step_or_parameter_fields() {
    let isolated = IsolatedDaemon::start("pm14x");
    let daemon = &isolated.daemon;
    let path = daemon.dir.join("playbooks.toml");
    for (name, step) in [
        ("step", json!({"command":"echo hi","future":null})),
        (
            "parameter",
            json!({"command":"echo {{p}}","params":[{"name":"p","future":false}]}),
        ),
    ] {
        let document =
            json!({"name":name,"description":"extended","steps":[],"advanced_steps":[step]});
        expect_ok(
            daemon,
            "POST",
            "/playbooks/documents",
            Some(json!({"document":document,"expected":null})),
        );
        let before = fs::read(&path).unwrap();
        let (status, error) = admin(
            daemon,
            "POST",
            "/playbooks",
            Some(json!({"name":name,"description":"simple","steps":["echo hi"]})),
        );
        assert!(
            status >= 400
                && error["error"]
                    .as_str()
                    .unwrap()
                    .contains("raw-aware editor"),
            "{status} {error}"
        );
        assert_eq!(fs::read(&path).unwrap(), before);
    }
}

#[test]
fn pa04_playbook_save_overwrite_delete_and_persistence() {
    let mut isolated = IsolatedDaemon::start("pa04");
    let daemon = &isolated.daemon;
    assert_eq!(expect_ok(daemon, "GET", "/playbooks", None), json!([]));

    let scoped = isolated.seed_scoped_token();
    for (method, path, body) in [
        (
            "POST",
            "/playbooks",
            Some(json!({"name":"scoped","description":"x","steps":["echo hi"]})),
        ),
        ("DELETE", "/playbooks/scoped", None),
    ] {
        let (status, _) = api(daemon, scoped, method, path, body);
        assert_eq!(status, 403, "{method} {path} must be admin only");
    }

    let playbook = json!({
        "name": "deploy-web",
        "description": "Deploy the web tier",
        "steps": ["echo step-one", "echo step-two"],
        "tags": ["ops"],
        "risk_override": "high"
    });
    let saved = expect_ok(daemon, "POST", "/playbooks", Some(playbook.clone()));
    assert_eq!(saved["name"], "deploy-web");
    assert_eq!(saved["risk_override"], "high");
    assert_eq!(saved["steps"], json!(["echo step-one", "echo step-two"]));

    let stored = fs::read(daemon.dir.join("playbooks.toml")).expect("playbooks.toml exists");
    let listed = expect_ok(daemon, "GET", "/playbooks", None);
    assert_eq!(listed.as_array().unwrap().len(), 1);
    assert_eq!(listed[0]["name"], "deploy-web");
    assert_eq!(listed[0]["tags"], json!(["ops"]));

    // Invalid definition: 400 and not a single byte of the file changes.
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks",
        Some(json!({"name":"broken","description":"no steps","steps":[]})),
    );
    assert_eq!(status, 400, "{error}");
    assert!(error["error"].is_string());
    assert_eq!(
        fs::read(daemon.dir.join("playbooks.toml")).unwrap(),
        stored,
        "an invalid playbook must not touch playbooks.toml"
    );

    // Same name overwrites in place instead of duplicating.
    let replaced = expect_ok(
        daemon,
        "POST",
        "/playbooks",
        Some(json!({
            "name": "deploy-web",
            "description": "Updated",
            "steps": ["echo updated"]
        })),
    );
    assert_eq!(replaced["description"], "Updated");
    let listed = expect_ok(daemon, "GET", "/playbooks", None);
    assert_eq!(listed.as_array().unwrap().len(), 1);
    assert_eq!(listed[0]["description"], "Updated");

    // Delete existing -> true, then missing -> false with HTTP 200.
    assert_eq!(
        expect_ok(daemon, "DELETE", "/playbooks/deploy-web", None),
        json!({"deleted": true})
    );
    assert_eq!(expect_ok(daemon, "GET", "/playbooks", None), json!([]));
    assert_eq!(
        expect_ok(daemon, "DELETE", "/playbooks/deploy-web", None),
        json!({"deleted": false})
    );

    // Survives a daemon restart.
    expect_ok(
        daemon,
        "POST",
        "/playbooks",
        Some(json!({
            "name": "persisted",
            "description": "written before restart",
            "steps": ["echo kept"]
        })),
    );
    isolated.restart();
    let daemon = &isolated.daemon;
    let listed = expect_ok(daemon, "GET", "/playbooks", None);
    assert_eq!(listed.as_array().unwrap().len(), 1);
    assert_eq!(listed[0]["name"], "persisted");
}

// Run registration resolves the host before checking the expected definition.
// Configure a loopback-only test target. These contract tests inspect the selected
// commands even when transport fails; native_p3_contract runs them on real SSH.
fn seed_playbook_host(daemon: &TestDaemon) {
    let addr: std::net::SocketAddr = free_loopback_addr().parse().unwrap();
    expect_ok(
        daemon,
        "POST",
        "/hosts",
        Some(json!({"name":"poc","host":"127.0.0.1","user":"fixture","port":addr.port()})),
    );
}

#[test]
fn playbook_run_verifies_the_expected_definition_and_runs_one_snapshot() {
    let isolated = IsolatedDaemon::start("pbrun");
    let daemon = &isolated.daemon;
    seed_playbook_host(daemon);

    // Seed an approval policy for one harmless marker command on host "poc".
    fs::write(
        daemon.dir.join("approval_policies.toml"),
        r#"mode = "ask"

[[policies]]
name = "p2 playbook wait marker"
hosts = ["poc"]
command_pattern = "*A2S_P2_WAIT_*"
requires_approval = true
ttl_secs = 30
"#,
    )
    .expect("write approval policies");

    let defined = expect_ok(
        daemon,
        "POST",
        "/playbooks",
        Some(json!({
            "name": "wait-snapshot",
            "description": "expected-definition contract",
            "steps": ["echo A2S_P2_WAIT_SNAPSHOT"]
        })),
    );
    let listed = expect_ok(daemon, "GET", "/playbooks", None);
    let expected = listed[0].clone();
    assert_eq!(expected["name"], "wait-snapshot");

    // 1. A mismatching expected_playbook is refused with 409 before any
    // approval card or execution is created, and the stored copy is untouched.
    let mut stale_expected = expected.clone();
    stale_expected["steps"] = json!(["echo A2S_P2_WAIT_TAMPERED"]);
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/run",
        Some(json!({
            "playbook": "wait-snapshot",
            "host": "poc",
            "expected_playbook": stale_expected
        })),
    );
    assert_eq!(status, 409, "{error}");
    assert!(
        error["error"]
            .as_str()
            .unwrap_or_default()
            .contains("changed since the preview"),
        "409 must explain the definition changed: {error}"
    );
    assert_eq!(
        expect_ok(daemon, "GET", "/approvals", None)
            .as_array()
            .map(Vec::len),
        Some(0),
        "a version mismatch must be refused before requesting approval"
    );
    let after_refusal = expect_ok(daemon, "GET", "/playbooks", None);
    assert_eq!(
        after_refusal[0], defined,
        "a refused run must leave the stored playbook alone"
    );

    // 2. Matching expected_playbook: wait on the approval card, replace the
    // stored playbook while the card is pending, then approve. The run must
    // execute the snapshot it verified, not the replaced definition.
    let url = daemon.url("/playbooks/run");
    let token = daemon.token.clone();
    let body = json!({
        "playbook": "wait-snapshot",
        "host": "poc",
        "expected_playbook": expected
    });
    let handle = std::thread::spawn(move || {
        let response = reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(60))
            .build()
            .expect("build run client")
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
                        .contains("A2S_P2_WAIT_SNAPSHOT")
            })
        }) {
            card = Some(found.clone());
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let card = card.expect("the matching run must raise an approval card");
    assert_eq!(card["command"], "echo A2S_P2_WAIT_SNAPSHOT");

    // Another client replaces the playbook while the approval wait is open.
    expect_ok(
        daemon,
        "POST",
        "/playbooks",
        Some(json!({
            "name": "wait-snapshot",
            "description": "replaced during approval",
            "steps": ["echo A2S_P2_REPLACED"]
        })),
    );
    let approval_id = card["id"].as_str().expect("approval id");
    expect_ok(
        daemon,
        "POST",
        &format!("/approvals/{approval_id}/approve"),
        None,
    );
    let (status, result) = handle.join().expect("run thread");
    let steps = result["steps_completed"]
        .as_array()
        .expect("run result steps_completed");
    assert!(
        steps
            .iter()
            .any(|step| step["command"] == "echo A2S_P2_WAIT_SNAPSHOT"),
        "the verified snapshot command must be the one executed: {result}"
    );
    assert!(
        !steps
            .iter()
            .any(|step| step["command"] == "echo A2S_P2_REPLACED"),
        "the replacement definition must never execute: {result}"
    );
    let _ = status;

    // 3. Invalid expected_playbook is a 400, not silently ignored.
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/run",
        Some(json!({
            "playbook": "wait-snapshot",
            "host": "poc",
            "expected_playbook": "not-an-object"
        })),
    );
    assert_eq!(status, 400, "{error}");
    assert!(
        error["error"]
            .as_str()
            .unwrap_or_default()
            .contains("invalid expected_playbook"),
        "{error}"
    );

    // 4. Backward compatibility: a request without expected_playbook is still
    // accepted by the route and selects the current definition.
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/run",
        Some(json!({"playbook": "wait-snapshot", "host": "poc"})),
    );
    assert_eq!(
        status, 200,
        "an older client omitting expected_playbook must not be rejected: {error}"
    );
    assert_eq!(
        error["steps_completed"][0]["command"],
        "echo A2S_P2_REPLACED"
    );
}

#[test]
fn playbook_dry_run_verifies_expected_definition_and_resolves_one_snapshot() {
    let isolated = IsolatedDaemon::start("pbdr");
    let daemon = &isolated.daemon;
    seed_playbook_host(daemon);

    let defined = expect_ok(
        daemon,
        "POST",
        "/playbooks",
        Some(json!({
            "name": "dry-probe",
            "description": "R1b dry-run contract 中文",
            "steps": [],
            "tags": ["探针"],
            "risk_override": "low",
            "advanced_steps": [
                {
                    "command": "echo step-one {{name}}",
                    "description": "第一步",
                    "params": [
                        {"name": "name", "description": "目标", "default": "alpha", "required": true}
                    ]
                },
                {
                    "command": "echo step-two {{mode}}",
                    "description": "第二步",
                    "params": [
                        {"name": "mode", "description": "模式", "default": "safe", "required": false}
                    ]
                }
            ]
        })),
    );
    assert_eq!(defined["name"], "dry-probe");
    let listed = expect_ok(daemon, "GET", "/playbooks", None);
    let expected = listed[0].clone();

    // 1. Matching expected_playbook resolves from that snapshot with defaults
    // and caller overrides; nothing executes.
    let (status, dry) = admin(
        daemon,
        "POST",
        "/playbooks/dry-probe/dry-run",
        Some(json!({
            "params": {"name": "from-param"},
            "expected_playbook": expected
        })),
    );
    assert_eq!(status, 200, "matching dry-run failed: {dry}");
    let steps = dry["steps"].as_array().expect("dry-run steps");
    assert_eq!(steps.len(), 2, "{dry}");
    assert_eq!(steps[0]["command_resolved"], "echo step-one from-param");
    assert_eq!(steps[0]["params_used"], json!(["name"]));
    assert_eq!(steps[1]["command_resolved"], "echo step-two safe");

    // 2. Any definition change after the client loaded it is refused with 409,
    // before resolving steps. Covers command, step order, parameter default,
    // parameter definition and risk_override.
    let mut variants: Vec<(&str, Value)> = Vec::new();

    let mut command_changed = expected.clone();
    command_changed["advanced_steps"][0]["command"] = json!("echo tampered {{name}}");
    variants.push(("command", command_changed));

    let mut order_changed = expected.clone();
    let reversed = order_changed["advanced_steps"]
        .as_array()
        .unwrap()
        .iter()
        .rev()
        .cloned()
        .collect::<Vec<_>>();
    order_changed["advanced_steps"] = Value::Array(reversed);
    variants.push(("step order", order_changed));

    let mut default_changed = expected.clone();
    default_changed["advanced_steps"][0]["params"][0]["default"] = json!("beta");
    variants.push(("parameter default", default_changed));

    let mut param_definition_changed = expected.clone();
    param_definition_changed["advanced_steps"][0]["params"][0]["required"] = json!(false);
    variants.push(("parameter definition", param_definition_changed));

    // Even a change invisible to the typed Playbook must invalidate a preview.
    let mut extension_changed = expected.clone();
    extension_changed["advanced_steps"][0]["future"] = Value::Null;
    variants.push(("unknown step field", extension_changed));

    let mut risk_changed = expected.clone();
    risk_changed["risk_override"] = json!("high");
    variants.push(("risk_override", risk_changed));

    for (label, changed) in &variants {
        let (status, error) = admin(
            daemon,
            "POST",
            "/playbooks/dry-probe/dry-run",
            Some(json!({
                "params": {"name": "from-param"},
                "expected_playbook": changed
            })),
        );
        assert_eq!(status, 409, "{label} must be refused: {error}");
        assert!(
            error["error"]
                .as_str()
                .unwrap_or_default()
                .contains("changed since it was loaded"),
            "{label}: {error}"
        );
        assert!(
            error.get("steps").is_none(),
            "{label}: a refused preview must not return steps: {error}"
        );
        assert_eq!(
            expect_ok(daemon, "GET", "/playbooks", None)[0],
            expected,
            "{label}: a refused preview must leave the stored playbook untouched"
        );
    }
    assert_eq!(
        expect_ok(daemon, "GET", "/approvals", None)
            .as_array()
            .map(Vec::len),
        Some(0),
        "a refused preview must not create approval cards"
    );

    // The run route uses the same definition equality: every one of those
    // variants is refused with 409 before authorization, approval or execution.
    for (label, changed) in &variants {
        let (status, error) = admin(
            daemon,
            "POST",
            "/playbooks/run",
            Some(json!({
                "playbook": "dry-probe",
                "host": "poc",
                "params": {"name": "from-param"},
                "expected_playbook": changed
            })),
        );
        assert_eq!(status, 409, "run {label} must be refused: {error}");
        assert!(
            error["error"]
                .as_str()
                .unwrap_or_default()
                .contains("changed since the preview"),
            "run {label}: {error}"
        );
        assert_eq!(
            expect_ok(daemon, "GET", "/approvals", None)
                .as_array()
                .map(Vec::len),
            Some(0),
            "run {label}: a definition mismatch must not create approval cards"
        );
    }

    // 3. Malformed expected_playbook is an explicit 400, not silently ignored.
    let (status, error) = admin(
        daemon,
        "POST",
        "/playbooks/dry-probe/dry-run",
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

    // 4. Backward compatibility: an older client omitting expected_playbook
    // still gets the legacy resolve-current preview.
    let (status, legacy) = admin(
        daemon,
        "POST",
        "/playbooks/dry-probe/dry-run",
        Some(json!({"params": {"name": "legacy"}})),
    );
    assert_eq!(status, 200, "legacy dry-run failed: {legacy}");
    assert_eq!(
        legacy["steps"][0]["command_resolved"],
        "echo step-one legacy"
    );
}

#[test]
fn pa13_local_environments_listing_custom_invalid_reload_and_exec() {
    let isolated = IsolatedDaemon::start("pa13");
    let daemon = &isolated.daemon;

    let scoped = isolated.seed_scoped_token();
    let (status, _) = api(daemon, scoped, "GET", "/local-environments", None);
    assert_eq!(status, 403, "listing must be admin only");

    let listing = expect_ok(daemon, "GET", "/local-environments", None);
    let rows = listing["environments"]
        .as_array()
        .expect("environments array");
    let default = rows
        .iter()
        .find(|row| row["id"] == "local")
        .expect("built-in local entry");
    assert_eq!(default["source"], "builtin");
    assert_eq!(default["base"], "default");
    assert_eq!(default["valid"], true);
    assert_eq!(default["env_count"], 0);
    assert_eq!(default["problem"], Value::Null);
    assert!(
        (default["description"]).as_str().unwrap().contains("macOS")
            || (default["description"]).as_str().unwrap().contains("Linux")
            || (default["description"])
                .as_str()
                .unwrap()
                .contains("Windows")
    );
    assert!(rows
        .iter()
        .filter(|row| row["source"] == "builtin")
        .all(|row| row["valid"] == true && row["problem"].is_null()));

    // Custom valid + invalid definitions, picked up without a restart.
    let environments = r#"[[environment]]
id = "myenv"
description = "My shell"
base = "sh"

[environment.env]
FOO = "bar"

[[environment]]
id = "bad-env"
description = "Broken wsl env"
base = "wsl"

[environment.env]
X = "1"
"#;
    fs::write(daemon.dir.join("environments.toml"), environments).unwrap();
    let listing = expect_ok(daemon, "GET", "/local-environments", None);
    let text = listing.to_string();
    assert!(
        !text.contains("\"bar\""),
        "env values must not be listed: {text}"
    );
    assert!(
        !text.contains("\"FOO\""),
        "env names must not be listed: {text}"
    );
    let rows = listing["environments"].as_array().unwrap();
    let custom = rows
        .iter()
        .find(|row| row["id"] == "local:myenv")
        .expect("custom environment listed");
    assert_eq!(custom["source"], "user");
    assert_eq!(custom["base"], "sh");
    assert_eq!(custom["description"], "My shell");
    assert_eq!(custom["env_count"], 1);
    assert_eq!(custom["valid"], true);
    assert_eq!(custom["problem"], Value::Null);
    let invalid = rows
        .iter()
        .find(|row| row["id"] == "local:bad-env")
        .expect("invalid definition listed, not hidden");
    assert_eq!(invalid["source"], "user");
    assert_eq!(invalid["valid"], false);
    assert_eq!(invalid["env_count"], 1);
    assert!(
        invalid["problem"]
            .as_str()
            .unwrap_or_default()
            .contains("wsl"),
        "{invalid}"
    );

    // A valid custom id executes through /local-exec with the right exit code.
    #[cfg(unix)]
    {
        let result = expect_ok(
            daemon,
            "POST",
            "/local-exec",
            Some(json!({"host": "local:myenv", "command": "echo hello-from-myenv"})),
        );
        assert_eq!(result["exit_code"], 0, "{result}");
        assert!(
            result["stdout"]
                .as_str()
                .unwrap_or_default()
                .contains("hello-from-myenv"),
            "{result}"
        );
    }
    // An invalid definition is refused with its reason rather than executed.
    let (status, error) = admin(
        daemon,
        "POST",
        "/local-exec",
        Some(json!({"host": "local:bad-env", "command": "echo nope"})),
    );
    assert_eq!(status, 400, "{error}");
    assert!(
        error["error"]
            .as_str()
            .unwrap_or_default()
            .contains("rejected"),
        "{error}"
    );

    // Editing the file changes its bytes and the next GET reflects it, still
    // without restarting the daemon.
    let edited = environments.replace("My shell", "My shell renamed");
    assert_ne!(edited.len(), environments.len());
    fs::write(daemon.dir.join("environments.toml"), edited).unwrap();
    let listing = expect_ok(daemon, "GET", "/local-environments", None);
    let updated = listing["environments"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == "local:myenv")
        .expect("custom environment still listed");
    assert_eq!(updated["description"], "My shell renamed");
}

#[cfg(unix)]
fn json_keys(value: &Value) -> Vec<&str> {
    let mut keys: Vec<&str> = value
        .as_object()
        .expect("object")
        .keys()
        .map(String::as_str)
        .collect();
    keys.sort_unstable();
    keys
}

#[cfg(unix)]
#[test]
fn pa06_mcp_integration_status_configure_idempotence_restore_and_admin_gate() {
    let isolated = IsolatedDaemon::start("pa06");
    let daemon = &isolated.daemon;
    let config = isolated.home.join(".claude.json");
    let original = br#"{"theme":"dark","mcpServers":{"other":{"command":"other-bin"}}}"#.to_vec();
    fs::write(&config, &original).unwrap();

    let listing = expect_ok(daemon, "GET", "/integrations/mcp", None);
    let rows = listing.as_array().expect("array");
    let claude = rows
        .iter()
        .find(|row| row["id"] == "claude_code")
        .expect("claude_code row");
    assert_eq!(
        json_keys(claude),
        vec![
            "backup_path",
            "config_path",
            "configured",
            "detected",
            "id",
            "name",
            "needs_rebind",
            "recommended_command"
        ]
    );
    assert_eq!(claude["name"], "Claude Code");
    assert_eq!(claude["detected"], true);
    assert_eq!(claude["configured"], false);
    assert_eq!(claude["needs_rebind"], false);
    assert_eq!(claude["config_path"], config.display().to_string());
    assert_eq!(claude["backup_path"], Value::Null);

    let scoped = isolated.seed_scoped_token();
    for (method, path, body) in [
        ("GET", "/integrations/mcp", None),
        (
            "POST",
            "/integrations/mcp/claude_code",
            Some(json!({"action": "configure"})),
        ),
        ("DELETE", "/integrations/mcp/claude_code", None),
    ] {
        let (status, _) = api(daemon, scoped, method, path, body);
        assert_eq!(status, 403, "{method} {path} must be admin only");
    }

    // Unknown action and unknown client are readable refusals, not 500s.
    let (status, error) = admin(
        daemon,
        "POST",
        "/integrations/mcp/claude_code",
        Some(json!({"action": "bogus"})),
    );
    assert_eq!(status, 400, "{error}");
    assert_eq!(fs::read(&config).unwrap(), original);
    let (status, error) = admin(
        daemon,
        "POST",
        "/integrations/mcp/no-such-client",
        Some(json!({})),
    );
    assert_eq!(status, 404, "{error}");
    assert!(error["error"].is_string());

    // Configure writes the entry, preserves foreign keys, and backs the file up.
    let configured = expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/claude_code",
        Some(json!({"action": "configure"})),
    );
    assert_eq!(configured["configured"], true);
    assert_eq!(configured["needs_rebind"], false);
    assert_eq!(configured["detected"], true);
    let backup_path = configured["backup_path"]
        .as_str()
        .expect("backup_path is returned after configure")
        .to_string();
    assert_eq!(
        fs::read(&backup_path).unwrap(),
        original,
        "backup holds the original bytes"
    );
    let written: Value = serde_json::from_slice(&fs::read(&config).unwrap()).unwrap();
    assert_eq!(written["theme"], "dark");
    assert_eq!(written["mcpServers"]["other"]["command"], "other-bin");
    let entry = &written["mcpServers"]["agent2ssh"];
    assert_eq!(
        entry["command"].as_str().unwrap(),
        MCP_BINARY,
        "entry must point at the agent2ssh-mcp binary"
    );
    assert_eq!(entry["env"]["AGENT2SSH_SOURCE"], "claude_code");
    let first_key = entry["env"]["AGENT2SSH_BINDING_KEY"]
        .as_str()
        .expect("binding key written")
        .to_string();
    assert!(!first_key.is_empty());

    // Repeating configure is byte-for-byte idempotent.
    let after_configure = fs::read(&config).unwrap();
    let again = expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/claude_code",
        Some(json!({"action": "configure"})),
    );
    assert_eq!(again["configured"], true);
    assert_eq!(again["backup_path"], json!(backup_path));
    assert_eq!(
        fs::read(&config).unwrap(),
        after_configure,
        "a repeated configure must not rewrite the file"
    );

    // Rebind regenerates the binding key and still keeps the original backup.
    let rebound = expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/claude_code",
        Some(json!({"action": "rebind"})),
    );
    assert_eq!(rebound["configured"], true);
    assert_eq!(rebound["needs_rebind"], false);
    let rebound_config: Value = serde_json::from_slice(&fs::read(&config).unwrap()).unwrap();
    let rebound_key = rebound_config["mcpServers"]["agent2ssh"]["env"]["AGENT2SSH_BINDING_KEY"]
        .as_str()
        .unwrap()
        .to_string();
    assert_ne!(rebound_key, first_key);
    assert_eq!(
        rebound_config["mcpServers"]["other"]["command"],
        "other-bin"
    );
    assert_eq!(fs::read(&backup_path).unwrap(), original);
    let listed = expect_ok(daemon, "GET", "/integrations/mcp", None);
    let claude = listed
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == "claude_code")
        .unwrap();
    assert_eq!(claude["configured"], true);
    assert_eq!(claude["needs_rebind"], false);

    // Uninstall restores the original bytes exactly and removes the backup.
    let removed = expect_ok(daemon, "DELETE", "/integrations/mcp/claude_code", None);
    assert_eq!(removed["configured"], false);
    assert_eq!(removed["needs_rebind"], false);
    assert_eq!(removed["backup_path"], Value::Null);
    assert_eq!(
        fs::read(&config).unwrap(),
        original,
        "uninstall must restore the original file bytes"
    );
    assert!(
        !Path::new(&backup_path).exists(),
        "backup is cleaned up after restore"
    );

    // TOML client (Codex): configure then uninstall restores its bytes too.
    let codex_dir = isolated.home.join(".codex");
    fs::create_dir_all(&codex_dir).unwrap();
    let codex_config = codex_dir.join("config.toml");
    let codex_original = b"model = \"gpt\"\n".to_vec();
    fs::write(&codex_config, &codex_original).unwrap();
    let configured = expect_ok(
        daemon,
        "POST",
        "/integrations/mcp/codex",
        Some(json!({"action": "configure"})),
    );
    assert_eq!(configured["configured"], true);
    let codex_text = fs::read_to_string(&codex_config).unwrap();
    assert!(
        codex_text.contains("[mcp_servers.agent2ssh]"),
        "{codex_text}"
    );
    assert!(codex_text.contains("model = \"gpt\""), "{codex_text}");
    let removed = expect_ok(daemon, "DELETE", "/integrations/mcp/codex", None);
    assert_eq!(removed["configured"], false);
    assert_eq!(fs::read(&codex_config).unwrap(), codex_original);

    // A client whose config does not exist and whose CLI is not on PATH is
    // reported as not detected, and operating on it is a readable 400.
    let listing = expect_ok(daemon, "GET", "/integrations/mcp", None);
    let undetected = listing
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["detected"] == false)
        .expect("at least one client is absent in the isolated HOME");
    let undetected_id = undetected["id"].as_str().unwrap().to_string();
    assert_eq!(undetected["configured"], false);
    assert_eq!(undetected["needs_rebind"], false);
    let (status, error) = admin(
        daemon,
        "POST",
        &format!("/integrations/mcp/{undetected_id}"),
        Some(json!({"action": "configure"})),
    );
    assert_eq!(status, 400, "{error}");
    assert!(
        error["error"]
            .as_str()
            .unwrap_or_default()
            .contains("not detected"),
        "{error}"
    );
}

#[cfg(unix)]
#[test]
fn pa07_skill_harness_install_update_uninstall_and_admin_gate() {
    let isolated = IsolatedDaemon::start("pa07");
    let daemon = &isolated.daemon;
    let claude_dir = isolated.home.join(".claude");
    fs::create_dir_all(&claude_dir).unwrap();

    let listing = expect_ok(daemon, "GET", "/integrations/skills", None);
    let rows = listing.as_array().expect("array");
    let claude = rows
        .iter()
        .find(|row| row["harness_id"] == "claude_code")
        .expect("claude_code harness");
    assert_eq!(
        json_keys(claude),
        vec![
            "bundled_version",
            "detected",
            "harness_id",
            "install_path",
            "installed_version",
            "name",
            "updatable"
        ]
    );
    assert_eq!(claude["name"], "Claude Code");
    assert_eq!(claude["detected"], true);
    let bundled = claude["bundled_version"]
        .as_str()
        .expect("bundled version")
        .to_string();
    assert!(!bundled.is_empty());
    assert_eq!(claude["installed_version"], Value::Null);
    assert_eq!(claude["updatable"], false);
    assert_eq!(claude["install_path"], Value::Null);

    let scoped = isolated.seed_scoped_token();
    for (method, path, body) in [
        ("GET", "/integrations/skills", None),
        (
            "POST",
            "/integrations/skills/install",
            Some(json!({"harness_id": "claude_code"})),
        ),
        ("DELETE", "/integrations/skills/claude_code", None),
    ] {
        let (status, _) = api(daemon, scoped, method, path, body);
        assert_eq!(status, 403, "{method} {path} must be admin only");
    }

    // Empty id is 400; unknown harness is 404 on both install and uninstall.
    let (status, _) = admin(
        daemon,
        "POST",
        "/integrations/skills/install",
        Some(json!({"harness_id": ""})),
    );
    assert_eq!(status, 400);
    let (status, error) = admin(
        daemon,
        "POST",
        "/integrations/skills/install",
        Some(json!({"harness_id": "nope"})),
    );
    assert_eq!(status, 404, "{error}");
    let (status, error) = admin(daemon, "DELETE", "/integrations/skills/nope", None);
    assert_eq!(status, 404, "{error}");

    // Install writes the complete bundled set.
    let installed = expect_ok(
        daemon,
        "POST",
        "/integrations/skills/install",
        Some(json!({"harness_id": "claude_code"})),
    );
    let install_dir = isolated.home.join(".claude/skills/agent2ssh");
    assert_eq!(installed["harness_id"], "claude_code");
    assert_eq!(installed["installed_version"], json!(bundled));
    assert_eq!(installed["bundled_version"], json!(bundled));
    assert_eq!(installed["updatable"], false);
    assert_eq!(
        installed["install_path"],
        json!(install_dir.display().to_string())
    );
    for (relative, content) in agent2ssh::integrate::EMBEDDED_SKILL_FILES {
        let path = install_dir.join(relative);
        assert!(path.is_file(), "missing bundled skill file {relative}");
        assert_eq!(
            fs::read(&path).unwrap(),
            content.as_bytes(),
            "{relative} differs"
        );
    }

    // Repeating install leaves every file byte-identical.
    let before: Vec<Vec<u8>> = agent2ssh::integrate::EMBEDDED_SKILL_FILES
        .iter()
        .map(|(relative, _)| fs::read(install_dir.join(relative)).unwrap())
        .collect();
    let installed = expect_ok(
        daemon,
        "POST",
        "/integrations/skills/install",
        Some(json!({"harnessId": "claude_code"})),
    );
    assert_eq!(installed["installed_version"], json!(bundled));
    for ((relative, _), previous) in agent2ssh::integrate::EMBEDDED_SKILL_FILES
        .iter()
        .zip(&before)
    {
        assert_eq!(
            &fs::read(install_dir.join(relative)).unwrap(),
            previous,
            "{relative} changed on a repeated install"
        );
    }

    // An older installed version flips `updatable` on; install repairs it.
    let skill_md = install_dir.join("SKILL.md");
    let bundled_text = fs::read_to_string(&skill_md).unwrap();
    let old_version_text =
        bundled_text.replacen(&format!("version: {bundled}"), "version: 0.0.1", 1);
    assert_ne!(
        old_version_text, bundled_text,
        "fixture version line not found"
    );
    fs::write(&skill_md, old_version_text).unwrap();
    let listing = expect_ok(daemon, "GET", "/integrations/skills", None);
    let claude = listing
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["harness_id"] == "claude_code")
        .unwrap();
    assert_eq!(claude["installed_version"], "0.0.1");
    assert_eq!(claude["updatable"], true);
    let repaired = expect_ok(
        daemon,
        "POST",
        "/integrations/skills/install",
        Some(json!({"harness_id": "claude_code"})),
    );
    assert_eq!(repaired["installed_version"], json!(bundled));
    assert_eq!(repaired["updatable"], false);

    // User files inside the skill directory survive uninstall.
    let references = install_dir.join("references");
    fs::write(references.join("my-notes.md"), "keep me").unwrap();
    fs::write(install_dir.join("user-notes.md"), "keep me too").unwrap();
    let uninstalled = expect_ok(daemon, "DELETE", "/integrations/skills/claude_code", None);
    assert_eq!(uninstalled["installed_version"], Value::Null);
    assert_eq!(uninstalled["install_path"], Value::Null);
    assert_eq!(uninstalled["updatable"], false);
    assert!(!skill_md.exists());
    assert!(!references.join("exec.md").exists());
    assert_eq!(
        fs::read_to_string(references.join("my-notes.md")).unwrap(),
        "keep me"
    );
    assert_eq!(
        fs::read_to_string(install_dir.join("user-notes.md")).unwrap(),
        "keep me too"
    );
}

#[cfg(unix)]
#[test]
fn pa08_cli_path_install_idempotent_remove_restore_and_failure_safety() {
    let isolated = IsolatedDaemon::start("pa08");
    let daemon = &isolated.daemon;
    let rc = isolated.home.join(".zshrc");
    let original = b"export EDITOR=vim\nalias ll='ls -la'".to_vec();
    fs::write(&rc, &original).unwrap();

    let initial = expect_ok(daemon, "GET", "/cli/path", None);
    assert_eq!(initial["installed"], false);
    assert_eq!(initial["shell_config_path"], rc.display().to_string());
    assert_eq!(initial["needs_restart"], false);
    assert_eq!(initial["backup_path"], Value::Null);
    let path_entry = initial["path_entry"]
        .as_str()
        .expect("path_entry")
        .to_string();
    assert!(!path_entry.is_empty());
    assert!(
        Path::new(&path_entry).join("agent2ssh-mcp").is_file(),
        "path_entry {path_entry} should be the CLI binary directory"
    );
    assert_eq!(
        json_keys(&initial),
        vec![
            "backup_path",
            "installed",
            "needs_restart",
            "path_entry",
            "shell_config_path"
        ]
    );

    let scoped = isolated.seed_scoped_token();
    for (method, body) in [("GET", None), ("POST", None), ("DELETE", None)] {
        let (status, _) = api(daemon, scoped, method, "/cli/path", body);
        assert_eq!(status, 403, "{method} /cli/path must be admin only");
    }

    // Install adds exactly one line and backs the original up.
    let installed = expect_ok(daemon, "POST", "/cli/path", None);
    assert_eq!(installed["installed"], true);
    assert_eq!(installed["needs_restart"], true);
    let backup_path = installed["backup_path"]
        .as_str()
        .expect("backup_path is returned after install")
        .to_string();
    assert_eq!(fs::read(&backup_path).unwrap(), original);
    let after_install = fs::read(&rc).unwrap();
    let text = String::from_utf8(after_install.clone()).unwrap();
    assert!(text.starts_with(&String::from_utf8(original.clone()).unwrap()));
    let added = &text[String::from_utf8(original.clone()).unwrap().len()..];
    let added_lines: Vec<&str> = added
        .lines()
        .filter(|line| !line.trim().is_empty())
        .collect();
    assert_eq!(
        added_lines.len(),
        1,
        "expected one added line, got {added:?}"
    );
    assert!(added_lines[0].contains("agent2ssh-cli-path"), "{added:?}");
    assert!(added_lines[0].contains(&path_entry), "{added:?}");

    // Repeating install is byte-for-byte idempotent.
    let again = expect_ok(daemon, "POST", "/cli/path", None);
    assert_eq!(again["installed"], true);
    assert_eq!(again["backup_path"], json!(backup_path));
    assert_eq!(fs::read(&rc).unwrap(), after_install);

    // Remove restores the exact original bytes (including the missing trailing
    // newline) and drops the backup.
    let removed = expect_ok(daemon, "DELETE", "/cli/path", None);
    assert_eq!(removed["installed"], false);
    assert_eq!(removed["needs_restart"], false);
    assert_eq!(removed["backup_path"], Value::Null);
    assert_eq!(fs::read(&rc).unwrap(), original);
    assert!(!Path::new(&backup_path).exists());
    assert_eq!(
        fs::read(&rc).unwrap(),
        original,
        "repeated remove is a no-op"
    );

    // A read-only profile fails with a readable error and is not modified.
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&rc, fs::Permissions::from_mode(0o444)).unwrap();
    }
    let (status, error) = admin(daemon, "POST", "/cli/path", None);
    assert_ne!(status, 200, "{error}");
    assert!(status >= 400, "{error}");
    assert!(error["error"].is_string(), "{error}");
    assert_eq!(
        fs::read(&rc).unwrap(),
        original,
        "read-only profile was modified"
    );
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&rc, fs::Permissions::from_mode(0o644)).unwrap();
    }

    // With no profile file at all: install creates it, remove deletes it again.
    fs::remove_file(&rc).unwrap();
    let missing = expect_ok(daemon, "GET", "/cli/path", None);
    assert_eq!(missing["installed"], false);
    assert_eq!(missing["backup_path"], Value::Null);
    let installed = expect_ok(daemon, "POST", "/cli/path", None);
    assert_eq!(installed["installed"], true);
    assert_eq!(installed["backup_path"], Value::Null);
    assert!(fs::read_to_string(&rc)
        .unwrap()
        .contains("agent2ssh-cli-path"));
    let removed = expect_ok(daemon, "DELETE", "/cli/path", None);
    assert_eq!(removed["installed"], false);
    assert!(
        !rc.exists(),
        "a profile created only for the entry is removed again"
    );
}
