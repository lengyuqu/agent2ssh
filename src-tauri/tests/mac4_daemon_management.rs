use serde_json::{json, Value};
use std::{
    fs,
    io::Write,
    net::TcpListener,
    path::PathBuf,
    process::{Command, Output, Stdio},
};

struct Profile {
    _scratch: tempfile::TempDir,
    config: PathBuf,
    home: PathBuf,
    address: String,
}

impl Profile {
    fn new() -> Self {
        let scratch = if cfg!(target_os = "macos") {
            tempfile::Builder::new()
                .prefix("a2m4-")
                .tempdir_in("/private/tmp")
                .unwrap()
        } else {
            tempfile::tempdir().unwrap()
        };
        let config = scratch.path().join("cfg");
        let home = scratch.path().join("home");
        fs::create_dir(&config).unwrap();
        fs::create_dir(&home).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&config, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let socket = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = socket.local_addr().unwrap().to_string();
        Self {
            _scratch: scratch,
            config,
            home,
            address,
        }
    }

    fn run(&self, args: &[&str], body: Option<&Value>) -> Output {
        let mut cli = Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
            .args(args)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", &self.home)
            .env("CFFIXED_USER_HOME", &self.home)
            .env("AGENT2SSH_CONFIG_DIR", &self.config)
            .env("AGENT2SSH_DAEMON_ADDR", &self.address)
            .env("AGENT2SSH_AUTO_UNLOCK", "0")
            .env("AGENT2SSH_QUIET", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        if let Some(body) = body {
            cli.stdin
                .take()
                .unwrap()
                .write_all(body.to_string().as_bytes())
                .unwrap();
        }
        cli.wait_with_output().unwrap()
    }

    fn json(&self, args: &[&str], body: Option<&Value>) -> Value {
        let output = self.run(args, body);
        assert!(
            output.status.success(),
            "management CLI failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    }

    fn registry(&self) -> Value {
        self.json(&["daemon", "registry", "list"], None)
    }

    fn apply(&self, body: &Value) -> Value {
        self.json(&["daemon", "registry", "apply"], Some(body))
    }

    fn remotes_path(&self) -> PathBuf {
        self.config.join("remotes.toml")
    }

    #[cfg(all(target_os = "macos", feature = "daemon"))]
    fn lifecycle(&self, action: &str, binding: Option<&Value>) -> Value {
        self.json(&["daemon", "lifecycle", action], binding)
    }

    #[cfg(all(target_os = "macos", feature = "daemon"))]
    fn start(&self) -> Value {
        let run = self.run(&["daemon", "start"], None);
        assert!(
            run.status.success(),
            "fixture start failed: {}",
            String::from_utf8_lossy(&run.stderr)
        );
        let state = self.lifecycle("status", None);
        assert_eq!(state["state"], "ready", "{state}");
        state["binding"].clone()
    }
}

#[cfg(all(target_os = "macos", feature = "daemon"))]
impl Drop for Profile {
    fn drop(&mut self) {
        let output = self.run(&["daemon", "lifecycle", "status"], None);
        if let Ok(state) = serde_json::from_slice::<Value>(&output.stdout) {
            let binding = &state["binding"];
            if !binding.is_null() {
                let _ = self.run(&["daemon", "lifecycle", "stop"], Some(binding));
            }
        }
    }
}

fn edit(revision: &Value, operation: Value) -> Value {
    let mut body = operation;
    body["expected_revision"] = revision.clone();
    body
}

#[test]
fn registry_preserves_unknown_fields_scopes_and_unmodified_credentials() {
    let profile = Profile::new();
    let initial = r#"custom = "root"
[[remotes]]
alias = "first"
url = "https://fixture.invalid/PRIVATE-PATH?PRIVATE-QUERY"
token = "PRIVATE-TOKEN"
token_env = "PRIVATE_ENV_NAME"
new_field = 42
[remotes.scope]
allowed_hosts = ["fixture-only"]
future_rule = true
"#;
    fs::write(profile.remotes_path(), initial).unwrap();
    let snapshot = profile.registry();
    let display = snapshot.to_string();
    for hidden in [
        "PRIVATE-PATH",
        "PRIVATE-QUERY",
        "PRIVATE-TOKEN",
        "PRIVATE_ENV_NAME",
    ] {
        assert!(!display.contains(hidden), "registry disclosed {hidden}");
    }
    assert_eq!(
        snapshot["snapshot"]["entries"][0]["origin"],
        "https://fixture.invalid"
    );
    assert_eq!(
        snapshot["snapshot"]["entries"][0]["credential"],
        "environment"
    );

    let change = edit(
        &snapshot["snapshot"]["revision"],
        json!({
            "operation": "edit", "original_alias": "first", "alias": "renamed",
            "credential": {"mode": "keep"}
        }),
    );
    assert_eq!(profile.apply(&change)["ok"], true);
    let expected = initial.replace("alias = \"first\"", "alias = \"renamed\"");
    let parsed = |text: &str| toml::from_str::<toml::Table>(text).unwrap();
    assert_eq!(
        parsed(&fs::read_to_string(profile.remotes_path()).unwrap()),
        parsed(&expected)
    );
    assert_eq!(profile.apply(&change)["error"], "changed");

    let fresh = profile.registry();
    let duplicate = edit(
        &fresh["snapshot"]["revision"],
        json!({
            "operation": "add", "alias": "renamed", "url":"http://127.0.0.1:19999",
            "credential": {"mode":"token", "token":"SYNTHETIC-ONLY"}
        }),
    );
    assert_eq!(profile.apply(&duplicate)["error"], "duplicate");
    assert_eq!(
        profile.registry()["snapshot"]["revision"],
        fresh["snapshot"]["revision"]
    );
}

#[test]
fn registry_serializes_writers_and_refuses_external_edits() {
    let profile = Profile::new();
    let snapshot = profile.registry();
    assert_eq!(snapshot["snapshot"]["entries"], json!([]));
    let rev = &snapshot["snapshot"]["revision"];
    let add = |alias: &str| {
        edit(
            rev,
            json!({
                "operation": "add", "alias": alias, "url":"http://127.0.0.1:19999",
                "credential": {"mode":"environment", "variable":"FIXTURE_TOKEN"}
            }),
        )
    };
    let a = add("a");
    let b = add("b");
    let (first, second) = std::thread::scope(|scope| {
        let first = scope.spawn(|| profile.apply(&a));
        let second = profile.apply(&b);
        (first.join().unwrap(), second)
    });
    assert_eq!(
        [&first, &second]
            .iter()
            .filter(|reply| reply["ok"] == true)
            .count(),
        1
    );
    assert_eq!(
        [&first, &second]
            .iter()
            .filter(|reply| reply["error"] == "changed")
            .count(),
        1
    );

    let before = profile.registry();
    let mut external = fs::read_to_string(profile.remotes_path()).unwrap();
    external.insert_str(0, "other = \"edit\"\n");
    fs::write(profile.remotes_path(), &external).unwrap();
    let alias = &before["snapshot"]["entries"][0]["alias"];
    let deletion = edit(
        &before["snapshot"]["revision"],
        json!({"operation":"delete", "alias":alias}),
    );
    assert_eq!(profile.apply(&deletion)["error"], "changed");
    assert_eq!(
        fs::read_to_string(profile.remotes_path()).unwrap(),
        external
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(profile.remotes_path())
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }
}

#[test]
fn registry_never_echoes_malformed_config_or_invalid_input() {
    let profile = Profile::new();
    fs::write(profile.remotes_path(), "token = 'PRIVATE-MARKER").unwrap();
    let output = profile.run(&["daemon", "registry", "list"], None);
    assert!(output.status.success());
    assert!(!String::from_utf8_lossy(&output.stdout).contains("PRIVATE-MARKER"));
    assert!(!String::from_utf8_lossy(&output.stderr).contains("PRIVATE-MARKER"));
    assert_eq!(
        serde_json::from_slice::<Value>(&output.stdout).unwrap()["error"],
        "unreadable"
    );
    let output = profile.run(&["--daemon", "other", "daemon", "registry", "list"], None);
    assert!(!output.status.success());
}

#[cfg(all(target_os = "macos", feature = "daemon"))]
#[test]
fn confirmed_restart_rebinds_one_profile_and_registry_delete_keeps_other_alive() {
    let first = Profile::new();
    let second = Profile::new();
    let original = first.start();
    let untouched = second.start();
    assert_ne!(original["pid"], untouched["pid"]);
    assert_eq!(first.lifecycle("status", None)["binding"], original);
    assert_eq!(second.lifecycle("status", None)["binding"], untouched);

    let mut stale = original.clone();
    stale["instance_id"] = Value::String("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".into());
    assert_eq!(first.lifecycle("stop", Some(&stale))["outcome"], "refused");
    assert_eq!(
        first.lifecycle("stop", Some(&untouched))["outcome"],
        "refused"
    );
    let remote_flag = first.run(
        &["--daemon", "other", "daemon", "lifecycle", "stop"],
        Some(&original),
    );
    assert!(!remote_flag.status.success());
    assert_eq!(first.lifecycle("status", None)["binding"], original);

    let restarted = first.lifecycle("restart", Some(&original));
    assert_eq!(restarted["outcome"], "restarted", "{restarted}");
    let current = &restarted["status"]["binding"];
    assert_ne!(current["pid"], original["pid"]);
    assert_ne!(current["instance_id"], original["instance_id"]);
    assert_eq!(current["config_id"], original["config_id"]);
    assert_eq!(current, &first.lifecycle("status", None)["binding"]);
    assert_eq!(
        first.lifecycle("stop", Some(&original))["outcome"],
        "refused"
    );

    let revision = first.registry();
    let add = edit(
        &revision["snapshot"]["revision"],
        json!({
            "operation": "add", "alias": "other", "url": format!("http://{}", second.address),
            "credential": {"mode": "token","token":"SYNTHETIC-PROBE"}
        }),
    );
    assert_eq!(first.apply(&add)["ok"], true);
    let revision = first.registry();
    let remove = edit(
        &revision["snapshot"]["revision"],
        json!({"operation":"delete","alias":"other"}),
    );
    assert_eq!(first.apply(&remove)["ok"], true);
    assert_eq!(second.lifecycle("status", None)["binding"], untouched);

    let stop = first.lifecycle("stop", Some(current));
    assert_eq!(stop["outcome"], "stopped", "{stop}");
    assert_eq!(stop["status"]["state"], "not_running");
    assert_eq!(second.lifecycle("status", None)["binding"], untouched);
    assert_eq!(
        std::path::Path::new(untouched["config_dir"].as_str().unwrap()),
        second.config
    );
}

#[cfg(all(target_os = "macos", feature = "daemon"))]
#[test]
fn foreign_and_stale_pid_records_do_not_expose_stop_actions() {
    let fixture = Profile::new();
    let mut child = Command::new("/bin/sleep").arg("10").spawn().unwrap();
    fs::write(fixture.config.join("daemon.pid"), child.id().to_string()).unwrap();
    let state = fixture.lifecycle("status", None);
    assert_eq!(state["state"], "unverified");
    assert!(state["binding"].is_null());
    assert!(child.try_wait().unwrap().is_none());
    child.kill().unwrap();
    child.wait().unwrap();
    let status = fixture.lifecycle("status", None);
    assert_eq!(status["state"], "stale", "{status}");
    assert!(status["binding"].is_null());
}
