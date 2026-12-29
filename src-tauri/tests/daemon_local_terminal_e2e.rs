#![cfg(feature = "daemon")]
//! Real daemon and WebSocket. The shared core can also be built before its
//! platform adapters land. Set AGENT2SSH_TEST_REQUIRE_LOCAL_PTY=1 in acceptance
//! runs so a missing adapter fails instead of exercising the 501 response.
mod common;

use common::daemon::TestDaemon;
use serde_json::{json, Value};
use std::{
    fs,
    net::TcpStream,
    time::{Duration, Instant},
};
use tokio_tungstenite::tungstenite::{
    client, client::IntoClientRequest, Error, HandshakeError, Message, WebSocket,
};

const INSTANCE: &str = "x-agent2ssh-workflow-instance";
const LOCAL: &str = "/local-terminal?host=local";
type Socket = WebSocket<TcpStream>;

struct Rig {
    daemon: TestDaemon,
    instance: String,
    available: bool,
}

impl Rig {
    fn new() -> Self {
        Self::with_shell(|_, _| {})
    }

    fn with_shell(configure: impl Fn(&mut std::process::Command, &std::path::Path)) -> Self {
        let daemon = TestDaemon::start_configured("terminal", None, false, |cmd, dir| {
            // Keep all command output in the fixture, including on Windows
            // where the known profile folder can differ from USERPROFILE.
            cmd.env("AGENT2SSH_TEST_PTY_DIR", dir)
                .env("HOME", dir)
                .env("USERPROFILE", dir)
                .env("CFFIXED_USER_HOME", dir)
                .env_remove("AGENT2SSH_SOURCE");
            #[cfg(unix)]
            cmd.env("AGENT2SSH_LOCAL_SHELL", "/bin/sh");
            #[cfg(windows)]
            cmd.env("AGENT2SSH_LOCAL_SHELL", "cmd.exe");
            configure(cmd, dir);
        });
        let health: Value = daemon
            .client()
            .get(daemon.url("/health"))
            .send()
            .unwrap()
            .json()
            .unwrap();
        let available = health["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v == "terminal.local");
        Self {
            daemon,
            instance: health["instance_id"].as_str().unwrap().to_owned(),
            available,
        }
    }

    fn open(&self, path: &str, instance: Option<&str>, route: Option<&str>) -> Result<Socket, u16> {
        self.open_with_token(path, instance, route, Some(&self.daemon.token))
    }

    fn open_with_token(
        &self,
        path: &str,
        instance: Option<&str>,
        route: Option<&str>,
        token: Option<&str>,
    ) -> Result<Socket, u16> {
        let mut request = format!("ws://{}{path}", self.daemon.addr)
            .into_client_request()
            .unwrap();
        let headers = request.headers_mut();
        if let Some(token) = token {
            headers.insert("authorization", format!("Bearer {token}").parse().unwrap());
        }
        if let Some(id) = instance {
            headers.insert(INSTANCE, id.parse().unwrap());
        }
        if let Some(name) = route {
            headers.insert(
                name.parse::<tokio_tungstenite::tungstenite::http::HeaderName>()
                    .unwrap(),
                "not-a-route".parse().unwrap(),
            );
        }
        let stream = TcpStream::connect(&self.daemon.addr).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        match client(request, stream) {
            Ok((socket, _)) => Ok(socket),
            Err(HandshakeError::Failure(Error::Http(response))) => Err(response.status().as_u16()),
            Err(error) => panic!("WebSocket handshake failed: {error}"),
        }
    }

    fn supported(&self) -> bool {
        if !self.available {
            assert_eq!(
                self.open(LOCAL, Some(&self.instance), None).unwrap_err(),
                501
            );
            assert_ne!(
                std::env::var("AGENT2SSH_TEST_REQUIRE_LOCAL_PTY").as_deref(),
                Ok("1"),
                "terminal.local capability required"
            );
            eprintln!("verified unavailable adapter (501); real PTY scenario not run");
        }
        self.available
    }

    fn connect(&self) -> (Socket, Value) {
        let mut socket = self.open(LOCAL, Some(&self.instance), None).unwrap();
        let first = socket.read().unwrap().into_text().unwrap();
        let event: Value = serde_json::from_str(first.as_str()).unwrap();
        assert_eq!(event["type"], "connected", "{event}");
        assert_eq!(event["target_kind"], "local");
        assert_eq!(event["host"], "local");
        assert_eq!(event["shell"], if cfg!(windows) { "cmd.exe" } else { "sh" });
        assert!(event["address"].is_string() && event["username"].is_string());
        assert_eq!(event.get("fingerprint_sha256"), Some(&Value::Null));
        assert_eq!(event.get("host_key_algorithm"), Some(&Value::Null));
        uuid::Uuid::parse_str(event["terminal_id"].as_str().unwrap()).unwrap();
        (socket, event)
    }

    fn request(&self, path: &str, body: Option<Value>) -> reqwest::blocking::Response {
        let client = self.daemon.client();
        let url = self.daemon.url(path);
        let req = if let Some(body) = body {
            client.post(url).json(&body)
        } else {
            client.get(url)
        };
        req.bearer_auth(&self.daemon.token).send().unwrap()
    }

    fn get(&self, path: &str) -> Value {
        self.request(path, None)
            .error_for_status()
            .unwrap()
            .json()
            .unwrap()
    }

    fn idle(&self) {
        wait_for(|| self.get("/sessions/usage")["sessions"] == json!([]));
    }

    fn pending(&self) -> Option<Value> {
        self.get("/approvals")
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["status"] == "pending")
            .cloned()
    }

    fn approval(&self, command: &str) -> String {
        wait_for(|| self.pending().is_some());
        let card = self.pending().unwrap();
        assert_eq!(card["host"], "local");
        assert_eq!(card["command"], command);
        // The alias "local" can also name a legacy SSH profile. The user
        // deciding this PTY request must never see that machine's details.
        let context = &card["context"];
        assert!(context["host_address"].is_null(), "{context}");
        assert!(context["host_env"].is_null() && context["host_role"].is_null());
        assert!(context["risk_details"]["user_risk_override"].is_null());
        assert_eq!(
            context["risk_details"]["matched_policy"],
            "ask before writing"
        );
        assert_eq!(context["recent_commands"], json!([]));
        card["id"].as_str().unwrap().to_owned()
    }

    fn audit(&self) -> Vec<Value> {
        fs::read_to_string(self.daemon.dir.join("audit.jsonl"))
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }
}

#[track_caller]
fn wait_for(mut check: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(10);
    while !check() {
        assert!(Instant::now() < end, "timeout waiting for real daemon");
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn marker(value: &str, name: &str) -> String {
    #[cfg(windows)]
    let path = format!(r#""%AGENT2SSH_TEST_PTY_DIR%\{name}.txt""#);
    #[cfg(unix)]
    let path = format!(r#""$AGENT2SSH_TEST_PTY_DIR/{name}.txt""#);
    format!("echo {value} >> {path}")
}

fn send(socket: &mut Socket, command: &str) {
    socket
        .send(Message::Binary(format!("{command}\r").into_bytes().into()))
        .unwrap();
}

#[test]
fn local_terminals_require_a_supported_target_and_bound_admin() {
    let rig = Rig::new();
    let instance = Some(rig.instance.as_str());
    let query_token = format!("{LOCAL}&token={}", rig.daemon.token);
    assert_eq!(
        rig.open_with_token(&query_token, instance, None, None)
            .unwrap_err(),
        401
    );
    fs::write(
        rig.daemon.dir.join("daemon_tokens.toml"),
        r#"
[[tokens]]
name = "limited"
token = "scoped-token"
[tokens.scope]
allowed_hosts = ["local", "local:zsh"]
"#,
    )
    .unwrap();
    assert_eq!(
        rig.open_with_token(LOCAL, instance, None, Some("scoped-token"))
            .unwrap_err(),
        403
    );
    if !cfg!(target_os = "macos") {
        assert_eq!(
            rig.open("/local-terminal?host=local%3Azsh", instance, None)
                .unwrap_err(),
            400
        );
    }
    for host in [
        "Local",
        "local:vs",
        "local:docker:demo",
        "web",
        "",
        "local:",
        "local:unknown",
        "local:Zsh",
        "local:wsl:Ubuntu",
        "local%253Azsh",
        "local&argv=sh",
        "local&host=local",
    ] {
        assert_eq!(
            rig.open(
                &format!("/local-terminal?host={host}"),
                Some(&rig.instance),
                None
            )
            .unwrap_err(),
            400
        );
    }
    for header in ["x-agent2ssh-terminal-route", "x-agent2ssh-container-target"] {
        assert_eq!(
            rig.open(LOCAL, Some(&rig.instance), Some(header))
                .unwrap_err(),
            400
        );
    }
    assert_eq!(rig.open(LOCAL, None, None).unwrap_err(), 409);
    assert_eq!(
        rig.open(LOCAL, Some(&uuid::Uuid::new_v4().to_string()), None)
            .unwrap_err(),
        409
    );
    if rig.supported() {
        rig.request("/gate/pause", Some(json!({"reason":"local PTY test"})))
            .error_for_status()
            .unwrap();
        assert_eq!(rig.open(LOCAL, Some(&rig.instance), None).unwrap_err(), 423);
    }
    rig.idle();
}

#[test]
fn local_open_audit_recording_limits_and_reconnect_follow_the_session() {
    let rig = Rig::new();
    if !rig.supported() {
        return;
    }
    let dir = &rig.daemon.dir;
    fs::write(
        dir.join("execution_limits.toml"),
        "default_host_max_sessions = 1\n",
    )
    .unwrap();
    let (mut socket, event) = rig.connect();
    let id = event["terminal_id"].as_str().unwrap();
    assert_eq!(event.get("recording_id"), Some(&Value::Null));
    assert_eq!(rig.open(LOCAL, Some(&rig.instance), None).unwrap_err(), 429);
    let resp = rig.request(
        &format!("/sftp/terminal/{id}"),
        Some(json!({"operation":"list","path":"."})),
    );
    assert_eq!(resp.status(), 404);
    assert!(resp.text().unwrap().contains("no longer connected"));
    socket.close(None).unwrap();
    rig.idle();
    fs::write(dir.join("recording.json"), r#"{"enabled":true}"#).unwrap();
    let (mut socket, next) = rig.connect();
    assert_ne!(event["terminal_id"], next["terminal_id"]);
    let recording = next["recording_id"].as_str().unwrap();
    socket
        .send(Message::Text(
            json!({"type":"resize","cols":100,"rows":32})
                .to_string()
                .into(),
        ))
        .unwrap();
    send(&mut socket, &marker("record-me", "marker"));
    wait_for(|| dir.join("marker.txt").exists());
    socket.close(None).unwrap();
    rig.idle();
    let cast =
        fs::read_to_string(dir.join("recordings").join(format!("{recording}.cast"))).unwrap();
    assert!(cast.contains("100x32"), "{cast}");
    let info = &rig.get(&format!("/recordings/{recording}"))["info"];
    assert_eq!(info["localShell"], next["shell"]);
    assert_eq!(rig.get("/recordings")[0]["localShell"], next["shell"]);
    let audit = rig.audit();
    for session in [&event, &next] {
        assert_eq!(
            audit
                .iter()
                .filter(|a| a["action"] == "terminal_open"
                    && a["outcome"] == "success"
                    && a["change_id"] == session["terminal_id"])
                .count(),
            1
        );
    }
}

#[test]
fn denied_frames_never_run_approved_input_runs_once_and_close_cancels_a_pending_card() {
    let rig = Rig::new();
    if !rig.supported() {
        return;
    }
    let dir = &rig.daemon.dir;
    seed_same_name_host(&rig);
    fs::write(
        dir.join("approval_policies.toml"),
        r#"
[[policies]]
name = "ask before writing"
hosts = ["local"]
command_pattern = "*ask-pty*"
requires_approval = true
"#,
    )
    .unwrap();
    let (mut socket, _) = rig.connect();
    assert_eq!(rig.get("/sessions/usage")["sessions"][0]["tags"], json!([]));
    let denied = marker("ask-pty-deny", "denied");
    send(
        &mut socket,
        &format!("{}\r{denied}", marker("sibling", "denied")),
    );
    let id = rig.approval(&denied);
    rig.request(&format!("/approvals/{id}/reject"), Some(json!({})))
        .error_for_status()
        .unwrap();
    loop {
        if let Message::Text(text) = socket.read().unwrap() {
            assert!(text.contains("command rejected by approver"), "{text}");
            break;
        }
    }
    let accepted = marker("ask-pty-accept", "accepted");
    send(&mut socket, &accepted);
    let id = rig.approval(&accepted);
    rig.request(&format!("/approvals/{id}/approve"), Some(json!({})))
        .error_for_status()
        .unwrap();
    wait_for(|| dir.join("accepted.txt").exists());
    let late = marker("ask-pty-late", "late");
    send(&mut socket, &late);
    rig.approval(&late);
    socket.close(None).unwrap();
    rig.idle();
    assert!(rig.pending().is_none());
    assert!(!dir.join("denied.txt").exists());
    assert!(!dir.join("late.txt").exists());
    assert_eq!(
        fs::read_to_string(dir.join("accepted.txt")).unwrap().trim(),
        "ask-pty-accept"
    );
    let submitted = rig
        .audit()
        .into_iter()
        .filter(|v| v["action"] == "terminal_send")
        .collect::<Vec<_>>();
    assert_eq!(submitted.len(), 1, "{submitted:?}");
    assert_eq!(submitted[0]["outcome"], "submitted");
    assert_eq!(submitted[0]["decided_by"], "human");
    assert!(submitted[0]["command"]
        .as_str()
        .unwrap()
        .contains(&accepted));
}

fn seed_same_name_host(rig: &Rig) {
    // This legacy SSH profile must not authorize or block the local PTY.
    let config = json!({"schema_version":1,"hosts":[{
        "name":"local","host":"127.0.0.1","tags":["remote-only"],
        "risk_override":"blocked","ai_allowed":false
    }]});
    fs::write(rig.daemon.dir.join("hosts.json"), config.to_string()).unwrap();
}

#[test]
fn broadcast_targets_two_distinct_local_sessions_and_does_not_follow_a_reopened_id() {
    let rig = Rig::new();
    if !rig.supported() {
        return;
    }
    seed_same_name_host(&rig);
    let (mut left, first) = rig.connect();
    let (mut right, second) = rig.connect();
    assert_ne!(first["terminal_id"], second["terminal_id"]);
    for (socket, name) in [(&mut left, "left"), (&mut right, "right")] {
        #[cfg(unix)]
        let select = format!("window={name}");
        #[cfg(windows)]
        let select = format!("set window={name}");
        send(socket, &select);
        send(socket, &marker("ready", &format!("{name}-ready")));
        wait_for(|| rig.daemon.dir.join(format!("{name}-ready.txt")).exists());
    }
    let command = marker(
        "sent",
        if cfg!(windows) {
            "%window%"
        } else {
            "${window}"
        },
    );
    let payload = json!({
      "command":command,
      "targets":[{"terminal_id":first["terminal_id"],"host":"local"},
                 {"terminal_id":second["terminal_id"],"host":"local"}],
    });
    let broadcast = |path| {
        rig.request(path, Some(payload.clone()))
            .error_for_status()
            .unwrap()
            .json::<Value>()
            .unwrap()
    };
    let preview = broadcast("/terminal/broadcast/preview");
    assert_eq!(preview["enqueued_any"], false);
    for target in preview["targets"].as_array().unwrap() {
        assert_eq!(target["authorized"], true, "{preview}");
    }
    let sent = broadcast("/terminal/broadcast");
    assert!(
        sent["targets"]
            .as_array()
            .unwrap()
            .iter()
            .all(|t| t["sent"] == true),
        "{sent}"
    );
    let left_file = rig.daemon.dir.join("left.txt");
    let right_file = rig.daemon.dir.join("right.txt");
    wait_for(|| left_file.exists() && right_file.exists());
    left.close(None).unwrap();
    wait_for(|| {
        rig.get("/sessions/usage")["sessions"]
            .as_array()
            .unwrap()
            .len()
            == 1
    });
    let (mut reopened, _) = rig.connect();
    let stale = broadcast("/terminal/broadcast");
    assert_eq!(stale["enqueued_any"], false, "{stale}");
    assert!(stale["targets"][0]["error"]
        .as_str()
        .unwrap()
        .contains("not connected"));
    right.close(None).unwrap();
    reopened.close(None).unwrap();
    rig.idle();
    for file in [left_file, right_file] {
        assert_eq!(fs::read_to_string(file).unwrap().trim(), "sent");
    }
}

#[cfg(unix)]
#[test]
fn failed_start_never_publishes_connected_or_a_successful_open() {
    use std::os::unix::fs::PermissionsExt;
    let rig = Rig::with_shell(|cmd, dir| {
        let path = dir.join("missing-interpreter");
        fs::write(&path, "#!/a2s-test-no-such-interpreter\n").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(dir.join("recording.json"), r#"{"enabled":true}"#).unwrap();
        cmd.env("AGENT2SSH_LOCAL_SHELL", path);
    });
    if !rig.supported() {
        return;
    }
    let mut socket = rig.open(LOCAL, Some(&rig.instance), None).unwrap();
    let first = socket.read().unwrap().into_text().unwrap();
    let event: Value = serde_json::from_str(first.as_str()).unwrap();
    assert_eq!(event["type"], "error", "{event}");
    rig.idle();
    let opens = rig
        .audit()
        .into_iter()
        .filter(|a| a["action"] == "terminal_open")
        .collect::<Vec<_>>();
    assert_eq!(opens.len(), 1, "{opens:?}");
    assert_eq!(opens[0]["outcome"], "error");
    assert_eq!(
        rig.get("/recordings"),
        json!([]),
        "failed launch left a phantom recording"
    );
}

#[cfg(unix)]
#[test]
fn unacknowledged_input_is_not_audited_as_submitted() {
    let rig = Rig::new();
    if !rig.supported() {
        return;
    }
    let (mut socket, _) = rig.connect();
    send(
        &mut socket,
        "stty raw -echo && echo ready > ready.txt && exec sleep 30",
    );
    wait_for(|| rig.daemon.dir.join("ready.txt").exists());
    // The first line is authorized, but the PTY cannot accept the rest of
    // this same frame because sleep never reads it.
    let mut data = b"echo must-not-be-submitted\r".to_vec();
    data.resize(1024 * 1024, b'x');
    socket.send(Message::Binary(data.into())).unwrap();
    loop {
        if let Message::Text(text) = socket.read().unwrap() {
            assert!(
                text.contains("Local terminal closed") || text.contains("input stalled"),
                "{text}"
            );
            break;
        }
    }
    rig.idle();
    let submitted = rig
        .audit()
        .into_iter()
        .filter(|v| v["action"] == "terminal_send")
        .collect::<Vec<_>>();
    assert_eq!(submitted.len(), 1, "{submitted:?}");
    assert!(submitted[0]["command"]
        .as_str()
        .unwrap()
        .contains("stty raw"));
}
