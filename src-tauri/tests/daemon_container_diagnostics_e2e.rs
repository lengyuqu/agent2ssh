#![cfg(feature = "daemon")]

//! Real `agent2ssh-daemon` HTTP + `app.log` evidence for container discovery
//! diagnostics (U2/O2). Uses isolated fake runtime executables on an isolated
//! PATH; it never stops the user's Docker service or changes global config.

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

const CONFIG_DIR_ENV: &str = "AGENT2SSH_CONFIG_DIR";
const DAEMON_BINARY: &str = env!("CARGO_BIN_EXE_agent2ssh-daemon");

mod common;

struct Daemon {
    child: Child,
    root: PathBuf,
    dir: PathBuf,
    addr: String,
    token: String,
}

impl Daemon {
    fn start(label: &str, extra_env: &[(String, String)]) -> Self {
        let root = tempfile::Builder::new()
            .prefix(&format!("a2s-cdiag-{label}-"))
            .tempdir_in(std::env::temp_dir())
            .expect("create temp root")
            .keep();
        let dir = root.join("config");
        std::fs::create_dir_all(&dir).expect("create config dir");
        let token = format!("cdiag-e2e-token-{label}-{}", std::process::id());
        std::fs::write(dir.join("daemon.token"), &token).expect("seed daemon.token");
        let addr = free_loopback_addr();
        let child = spawn_daemon(&dir, &addr, extra_env);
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
            .expect("http client")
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
            if let Some(status) = self.child.try_wait().expect("check daemon") {
                let stderr =
                    std::fs::read_to_string(self.dir.join("daemon.stderr")).unwrap_or_default();
                return Err(format!("daemon exited early ({status}): {stderr}"));
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        Err("daemon did not answer /health within 30s".to_string())
    }

    fn get(&self, path: &str) -> (u16, String, Value) {
        let response = self
            .client()
            .get(self.url(path))
            .bearer_auth(&self.token)
            .send()
            .unwrap_or_else(|error| panic!("GET {path} failed: {error}"));
        let status = response.status().as_u16();
        let text = response.text().unwrap_or_default();
        let value = serde_json::from_str(&text).unwrap_or(Value::String(text.clone()));
        (status, text, value)
    }

    fn app_log_entries(&self) -> Vec<Value> {
        std::fs::read_to_string(self.dir.join("app.log"))
            .unwrap_or_default()
            .lines()
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .collect()
    }

    fn discovery_failures(&self) -> Vec<Value> {
        self.app_log_entries()
            .into_iter()
            .filter(|entry| entry["component"] == "container_discovery")
            .collect()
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
    let stderr = std::fs::File::create(dir.join("daemon.stderr")).expect("create stderr");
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
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind ephemeral port");
    listener.local_addr().expect("local addr").to_string()
}

fn minimal_path(fixture_dir: &Path) -> String {
    let system: Vec<PathBuf> = if cfg!(windows) {
        vec![
            PathBuf::from(r"C:\Windows\System32"),
            PathBuf::from(r"C:\Windows"),
        ]
    } else {
        vec![PathBuf::from("/usr/bin"), PathBuf::from("/bin")]
    };
    let joined = std::iter::once(fixture_dir.to_path_buf()).chain(system);
    std::env::join_paths(joined)
        .expect("join PATH")
        .to_string_lossy()
        .into_owned()
}

/// Install fake `docker`, `wslc` and `kubectl` executables that branch on
/// per-runtime environment modes. On Unix these are shell scripts; on Windows
/// a tiny Rust fixture binary is compiled once per fixture directory.
fn install_fixture(fixture_dir: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;

        fn write_script(dir: &Path, name: &str) {
            let upper = name.to_ascii_uppercase();
            let long = "x".repeat(600);
            let script = format!(
                r#"#!/bin/sh
mode="${{A2S_FIXTURE_{upper}_MODE:-empty}}"
case "$mode" in
  healthy)
    echo '{{"ID":"healthy-c1","Names":"ok","Image":"alpine:latest","State":"running","Status":"Up 1 minute"}}'
    ;;
  fail)
    printf 'fixture-%s password=hunter2 %s\n' "${{A2S_FIXTURE_MARKER:-marker}}" "{long}" >&2
    exit 7
    ;;
  badctx)
    printf 'unable to resolve docker context "fixture-%s": context is not readable password=hunter2\n' "${{A2S_FIXTURE_MARKER:-marker}}" >&2
    exit 1
    ;;
  slow)
    sleep 30
    ;;
esac
exit 0
"#
            );
            let path = dir.join(name);
            std::fs::write(&path, script).expect("write fixture script");
            let mut permissions = std::fs::metadata(&path).unwrap().permissions();
            permissions.set_mode(0o755);
            std::fs::set_permissions(&path, permissions).unwrap();
        }
        for name in ["docker", "wslc", "kubectl", "container"] {
            write_script(fixture_dir, name);
        }
    }

    #[cfg(windows)]
    {
        let source = fixture_dir.join("fixture.rs");
        std::fs::write(
            &source,
            r#"
use std::{env, process, thread, time::Duration};

fn main() {
    let exe = env::current_exe()
        .ok()
        .and_then(|p| p.file_stem().and_then(|s| s.to_str()).map(|s| s.to_ascii_uppercase()))
        .unwrap_or_default();
    let mode = env::var(format!("A2S_FIXTURE_{exe}_MODE")).unwrap_or_else(|_| "empty".to_string());
    match mode.as_str() {
        "healthy" => println!("{{\"ID\":\"healthy-c1\",\"Names\":\"ok\",\"Image\":\"alpine:latest\",\"State\":\"running\",\"Status\":\"Up 1 minute\"}}"),
        "fail" => {
            let marker = env::var("A2S_FIXTURE_MARKER").unwrap_or_default();
            eprintln!("fixture-{} password=hunter2 {}", marker, "x".repeat(600));
            process::exit(7);
        }
        "badctx" => {
            let marker = env::var("A2S_FIXTURE_MARKER").unwrap_or_default();
            eprintln!("unable to resolve docker context \"fixture-{}\": context is not readable password=hunter2", marker);
            process::exit(1);
        }
        "slow" => thread::sleep(Duration::from_secs(30)),
        _ => {}
    }
}
"#,
        )
        .expect("write fixture source");
        let built = fixture_dir.join("fixture-built.exe");
        let status = Command::new("rustc")
            .env_remove("CL")
            .args(["--edition=2021", "-O", "-o"])
            .arg(&built)
            .arg(&source)
            .status()
            .expect("run rustc for container fixture");
        assert!(status.success(), "compile windows container fixture");
        let bytes = std::fs::read(&built).expect("read fixture exe");
        for name in ["docker", "wslc", "kubectl", "container"] {
            std::fs::write(fixture_dir.join(format!("{name}.exe")), &bytes)
                .expect("install fixture exe");
        }
    }
}

fn fixture_env(fixture_dir: &Path, extra: &[(&str, &str)]) -> Vec<(String, String)> {
    let mut env = vec![
        ("PATH".to_string(), minimal_path(fixture_dir)),
        ("A2S_FIXTURE_KUBECTL_MODE".to_string(), "empty".to_string()),
    ];
    for (key, value) in extra {
        env.push(((*key).to_string(), (*value).to_string()));
    }
    env
}

#[test]
fn container_discovery_real_daemon_http_and_logs_cover_empty_fail_context_auto_and_timeout() {
    let fixture = tempfile::Builder::new()
        .prefix("a2s-cdiag-fixture-")
        .tempdir_in(std::env::temp_dir())
        .expect("fixture dir");
    install_fixture(fixture.path());

    // 1. Normal empty table: a successful empty list is 200 with reason null
    //    and writes no failure diagnostic.
    let empty = Daemon::start(
        "empty",
        &fixture_env(fixture.path(), &[("A2S_FIXTURE_DOCKER_MODE", "empty")]),
    );
    let (status, text, body) = empty.get("/containers?runtime=docker");
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["containers"], json!([]), "{body}");
    assert_eq!(body["reason"], Value::Null, "{body}");
    assert!(
        empty.discovery_failures().is_empty(),
        "empty success must not log a failure: {}",
        empty.discovery_failures().len()
    );
    assert!(!text.contains("failed"), "{text}");

    // 2. Unreadable/bad context (non-zero exit, controlled redacted stderr):
    //    explicit filter reports the error and logs structured fields.
    let badctx_marker = "badctx-fixture-marker";
    let badctx = Daemon::start(
        "badctx",
        &fixture_env(
            fixture.path(),
            &[
                ("A2S_FIXTURE_DOCKER_MODE", "badctx"),
                ("A2S_FIXTURE_MARKER", badctx_marker),
            ],
        ),
    );
    let (status, text, body) = badctx.get("/containers?runtime=docker");
    assert_eq!(status, 400, "{body}");
    let message = body["error"].as_str().unwrap_or_default();
    assert!(message.contains("list"), "{message}");
    assert!(
        message.contains("Context") || message.contains("context"),
        "{message}"
    );
    assert!(message.contains(badctx_marker), "{message}");
    assert!(message.contains("exited with code 1"), "{message}");
    assert!(!message.contains("hunter2"), "{message}");
    assert!(!text.contains("hunter2"), "{text}");
    let entries = badctx.discovery_failures();
    assert_eq!(entries.len(), 1, "{entries:?}");
    let fields = &entries[0]["fields"];
    assert_eq!(fields["runtime"], "docker", "{fields}");
    assert_eq!(fields["stage"], "list", "{fields}");
    assert_eq!(fields["exit_code"], 1, "{fields}");
    assert_eq!(fields["timed_out"], false, "{fields}");
    assert_eq!(fields["timeout_ms"], Value::Null, "{fields}");
    let reason = fields["reason"].as_str().expect("reason");
    assert!(reason.contains(badctx_marker), "{reason}");
    assert!(reason.contains("exited with code 1"), "{reason}");
    assert!(reason.chars().count() <= 1024, "{reason}");
    assert!(
        !reason.contains("hunter2") && !reason.contains('\n'),
        "{reason}"
    );
    let stderr = fields["stderr_summary"].as_str().expect("stderr summary");
    assert!(stderr.contains(badctx_marker), "{stderr}");
    assert!(stderr.contains("password=[REDACTED]"), "{stderr}");
    assert!(stderr.chars().count() <= 400, "{stderr}");
    let raw_log = std::fs::read_to_string(badctx.dir.join("app.log")).unwrap_or_default();
    assert!(
        !raw_log.contains("hunter2"),
        "app.log leaked secret: {raw_log}"
    );

    // 3. Non-zero exit (7) with long multi-line stderr: bounded summary and
    //    structured exit code, no secret leak.
    let fail_marker = "nonzero-fixture-marker";
    let failed = Daemon::start(
        "fail",
        &fixture_env(
            fixture.path(),
            &[
                ("A2S_FIXTURE_DOCKER_MODE", "fail"),
                ("A2S_FIXTURE_MARKER", fail_marker),
            ],
        ),
    );
    let (status, _text, body) = failed.get("/containers?runtime=docker");
    assert_eq!(status, 400, "{body}");
    let message = body["error"].as_str().unwrap_or_default();
    assert!(message.contains(fail_marker), "{message}");
    assert!(message.contains("exited with code 7"), "{message}");
    assert!(!message.contains("hunter2"), "{message}");
    let entries = failed.discovery_failures();
    assert_eq!(entries.len(), 1, "{entries:?}");
    let fields = &entries[0]["fields"];
    assert_eq!(fields["runtime"], "docker", "{fields}");
    assert_eq!(fields["stage"], "list", "{fields}");
    assert_eq!(fields["exit_code"], 7, "{fields}");
    assert_eq!(fields["timed_out"], false, "{fields}");
    let stderr = fields["stderr_summary"].as_str().expect("stderr summary");
    assert!(stderr.contains(fail_marker), "{stderr}");
    assert!(stderr.contains("password=[REDACTED]"), "{stderr}");
    assert!(stderr.chars().count() <= 400, "{stderr}");
    assert!(!stderr.contains('\n') && !stderr.contains('\r'), "{stderr}");
    let raw_log = std::fs::read_to_string(failed.dir.join("app.log")).unwrap_or_default();
    assert!(
        !raw_log.contains("hunter2"),
        "app.log leaked secret: {raw_log}"
    );

    // 4. Auto discovery: one failing runtime is logged and skipped; the
    //    healthy runtime still contributes its targets. On hosts without a
    //    second supported fake runtime (Linux), only the explicit cases apply.
    if cfg!(windows) {
        let mixed_marker = "mixed-auto-marker";
        let mixed = Daemon::start(
            "mixed",
            &fixture_env(
                fixture.path(),
                &[
                    ("A2S_FIXTURE_DOCKER_MODE", "fail"),
                    ("A2S_FIXTURE_WSLC_MODE", "healthy"),
                    ("A2S_FIXTURE_MARKER", mixed_marker),
                ],
            ),
        );
        let (status, _text, body) = mixed.get("/containers");
        assert_eq!(status, 200, "{body}");
        let containers = body["containers"].as_array().expect("containers array");
        assert_eq!(containers.len(), 1, "{body}");
        assert_eq!(containers[0]["platform"], "wslc", "{body}");
        assert_eq!(containers[0]["container_id"], "healthy-c1", "{body}");
        assert_eq!(body["reason"], Value::Null, "{body}");

        let entries = mixed.discovery_failures();
        let docker_fail = entries
            .iter()
            .find(|entry| entry["fields"]["runtime"] == "docker")
            .expect("docker failure logged");
        assert_eq!(docker_fail["fields"]["stage"], "list", "{docker_fail}");
        assert_eq!(docker_fail["fields"]["exit_code"], 7, "{docker_fail}");
        assert!(docker_fail["fields"]["reason"]
            .as_str()
            .is_some_and(|reason| reason.contains(mixed_marker)));
        assert!(
            !entries
                .iter()
                .any(|entry| entry["fields"]["runtime"] == "wslc"),
            "healthy runtime must not be logged as a failure: {entries:?}"
        );
        // Explicit filter still distinguishes the failing runtime.
        let (status, _text, explicit_fail) = mixed.get("/containers?runtime=docker");
        assert_eq!(status, 400, "{explicit_fail}");
        assert!(explicit_fail["error"]
            .as_str()
            .is_some_and(|message| message.contains(mixed_marker)));
        let (status, _text, explicit_ok) = mixed.get("/containers?runtime=wslc");
        assert_eq!(status, 200, "{explicit_ok}");
        assert_eq!(
            explicit_ok["containers"].as_array().unwrap().len(),
            1,
            "{explicit_ok}"
        );
    } else {
        eprintln!(
            "skipping mixed-runtime auto case: no second supported local runtime on this host"
        );
    }

    // 5. Probe timeout: the 15s bound classifies timeout, kills the hung
    //    fixture, returns 400 and logs timeout fields.
    let slow = Daemon::start(
        "slow",
        &fixture_env(fixture.path(), &[("A2S_FIXTURE_DOCKER_MODE", "slow")]),
    );
    let started = Instant::now();
    let (status, _text, body) = slow.get("/containers?runtime=docker");
    let elapsed = started.elapsed();
    assert_eq!(status, 400, "{body}");
    let message = body["error"].as_str().unwrap_or_default().to_lowercase();
    assert!(
        message.contains("timed out") || message.contains("timeout"),
        "{body}"
    );
    assert!(elapsed >= Duration::from_secs(14), "elapsed {elapsed:?}");
    assert!(elapsed < Duration::from_secs(25), "elapsed {elapsed:?}");
    let entries = slow.discovery_failures();
    assert_eq!(entries.len(), 1, "{entries:?}");
    let fields = &entries[0]["fields"];
    assert_eq!(fields["runtime"], "docker", "{fields}");
    assert_eq!(fields["stage"], "list", "{fields}");
    assert_eq!(fields["timed_out"], true, "{fields}");
    assert_eq!(fields["timeout_ms"], 15000, "{fields}");
    assert_eq!(fields["exit_code"], Value::Null, "{fields}");
    assert!(fields["reason"]
        .as_str()
        .is_some_and(|reason| reason.contains("timed out after 15000 ms")));
}
