//! The real CLI and MCP binaries against an isolated HTTP simulation.
use serde_json::{json, Value};
use std::process::{Output, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tempfile::TempDir;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::process::Command;

const SOURCE: &str = "auth09-test";
const PRIVATE_MARKER: &str = "auth09-synthetic-private-marker";

fn fixture() -> Value {
    serde_json::from_str(include_str!("fixtures/privilege-v1.json")).unwrap()
}

fn wire_task(name: &str) -> Value {
    let mut task = fixture()["tasks"][name].clone();
    task["credential_ref"] = json!(PRIVATE_MARKER);
    task["prompt_id"] = json!(PRIVATE_MARKER);
    task["answer"] = json!(PRIVATE_MARKER);
    if let Some(exit) = task["result"]["exit_code"].as_i64() {
        task["result"] = json!({"exit_code":exit,"stdout":"business output\n","stderr":"",
            "duration_ms":17,"risk_level":"high","password":PRIVATE_MARKER});
    }
    if let Some(code) = task["error_code"].as_str() {
        task["error"] = json!({"code":code,"error":PRIVATE_MARKER,
            "details":{"answer":PRIVATE_MARKER}});
    }
    task.as_object_mut().unwrap().remove("error_code");
    task
}

fn health(capabilities: &str, methods: Option<&str>) -> Value {
    let fixture = fixture();
    let mut value = json!({"capabilities":fixture["capabilities"][capabilities]});
    if let Some(methods) = methods {
        value["privilege_methods"] = fixture["method_support"][methods].clone();
    }
    value
}

#[derive(Debug)]
struct Request {
    method: String,
    path: String,
    body: Value,
}

enum Reply {
    Json(u16, Value),
    Lost,
    Redirect,
}

impl From<Value> for Reply {
    fn from(value: Value) -> Self {
        Self::Json(200, value)
    }
}

struct MockDaemon {
    requests: Arc<Mutex<Vec<Request>>>,
    addr: String,
    listener: tokio::task::JoinHandle<()>,
}

impl MockDaemon {
    async fn start(handler: impl Fn(&Request) -> Reply + Send + Sync + 'static) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let requests = Arc::new(Mutex::new(Vec::new()));
        let seen = Arc::clone(&requests);
        let listener = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let (stream, request) = read_request(stream).await;
                let reply = handler(&request);
                seen.lock().unwrap().push(request);
                send_response(stream, reply).await;
            }
        });
        Self {
            requests,
            addr,
            listener,
        }
    }

    fn count(&self, method: &str, path: &str) -> usize {
        self.requests
            .lock()
            .unwrap()
            .iter()
            .filter(|req| req.method == method && req.path == path)
            .count()
    }

    fn managed_submissions(&self) -> usize {
        self.count("POST", "/tasks/privileged")
    }
}

impl Drop for MockDaemon {
    fn drop(&mut self) {
        self.listener.abort();
    }
}

async fn read_request(stream: TcpStream) -> (TcpStream, Request) {
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader.read_line(&mut line).await.unwrap();
    let mut start = line.split_whitespace();
    let method = start.next().unwrap().to_owned();
    let path = start.next().unwrap().to_owned();
    let mut length = 0;
    let mut authenticated = false;
    loop {
        line.clear();
        reader.read_line(&mut line).await.unwrap();
        if line == "\r\n" || line.is_empty() {
            break;
        }
        let normalized = line.trim().to_ascii_lowercase();
        if let Some(value) = normalized.strip_prefix("content-length: ") {
            length = value.parse().unwrap();
        }
        authenticated |= normalized == "authorization: bearer synthetic-mock-token";
    }
    assert!(authenticated, "mock request lacked the test bearer");
    let mut body = vec![0; length];
    reader.read_exact(&mut body).await.unwrap();
    let body = if body.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&body).unwrap()
    };
    (reader.into_inner(), Request { method, path, body })
}

async fn send_response(mut stream: TcpStream, reply: Reply) {
    let bytes = match reply {
        Reply::Lost => return,
        Reply::Redirect => "HTTP/1.1 307 Temporary Redirect\r\nLocation: /exec\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_owned(),
        Reply::Json(status, value) => {
            let body = value.to_string();
            format!("HTTP/1.1 {status} Mock\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len())
        }
    };
    let _ = stream.write_all(bytes.as_bytes()).await;
}

struct Clients {
    dir: TempDir,
    addr: String,
}

impl Clients {
    fn new(addr: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("daemon.token"), "synthetic-mock-token").unwrap();
        std::fs::write(
            dir.path().join("mcp_bindings.json"),
            json!({"keys":{SOURCE:"synthetic-mcp-binding"}}).to_string(),
        )
        .unwrap();
        Self {
            dir,
            addr: addr.to_owned(),
        }
    }

    fn command(&self, bin: &str) -> Command {
        let mut command = Command::new(bin);
        command
            .env("AGENT2SSH_CONFIG_DIR", self.dir.path())
            .env("AGENT2SSH_DAEMON_ADDR", &self.addr)
            .env("AGENT2SSH_SOURCE", SOURCE)
            .env("AGENT2SSH_BINDING_KEY", "synthetic-mcp-binding")
            .env("AGENT2SSH_AUTO_UNLOCK", "0")
            .env_remove("AGENT2SSH_MCP_MAX_OUTPUT_BYTES")
            .env_remove("AGENT2SSH_MCP_OUTPUT_DIR")
            .env_remove("AGENT2SSH_MCP_TOOLS")
            .kill_on_drop(true);
        command
    }

    async fn cli(&self, args: &[&str]) -> Output {
        let output = tokio::time::timeout(
            Duration::from_secs(15),
            self.command(env!("CARGO_BIN_EXE_agent2ssh"))
                .args(args)
                .output(),
        )
        .await
        .expect("CLI timed out")
        .expect("CLI process");
        check_redaction(&output);
        output
    }

    async fn mcp(&self, tool: &str, args: Value) -> Value {
        let request = json!({"jsonrpc":"2.0","id":1,"method":"tools/call",
            "params":{"name":tool,"arguments":args}});
        let mut process = self
            .command(env!("CARGO_BIN_EXE_agent2ssh-mcp"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut stdin = process.stdin.take().unwrap();
        stdin
            .write_all(format!("{request}\n").as_bytes())
            .await
            .unwrap();
        drop(stdin);
        let output = tokio::time::timeout(Duration::from_secs(15), process.wait_with_output())
            .await
            .expect("MCP timed out")
            .unwrap();
        check_redaction(&output);
        assert!(output.status.success());
        let response = read_json(&output);
        assert_eq!(response["id"], 1);
        assert!(response["result"].is_object());
        response["result"].clone()
    }

    fn check_logs(&self) {
        let log = std::fs::read_to_string(self.dir.path().join("app.log")).unwrap_or_default();
        assert!(!log.contains(PRIVATE_MARKER));
    }
}

fn check_redaction(output: &Output) {
    assert!(!String::from_utf8_lossy(&output.stdout).contains(PRIVATE_MARKER));
    assert!(!String::from_utf8_lossy(&output.stderr).contains(PRIVATE_MARKER));
}

fn read_json(output: &Output) -> Value {
    serde_json::from_slice(&output.stdout).unwrap_or_else(|err| {
        panic!(
            "missing JSON: {err}, status: {:?}, stderr: {}",
            output.status,
            String::from_utf8_lossy(&output.stderr)
        )
    })
}

fn managed_args(name: &str) -> Value {
    let mut body = fixture()["requests"][name].clone();
    body["privileged"] = json!(true);
    body
}

fn cli_error(output: &Output, code: &str) -> Value {
    assert_eq!(output.status.code(), Some(1));
    let result = read_json(output);
    assert_eq!(result["ok"], false);
    assert_eq!(result["error"]["code"], code);
    result["error"]["details"].clone()
}

fn mcp_error(result: &Value, code: &str) -> Value {
    assert_eq!(result["isError"], true);
    assert_eq!(result["structuredContent"]["error"]["code"], code);
    result["structuredContent"].clone()
}

#[tokio::test]
async fn clients_check_the_exact_version_and_the_selected_method_before_posting() {
    for (capabilities, methods, code) in [
        ("current", Some("current"), "privilege_version_unsupported"),
        (
            "incompatible",
            Some("candidate_both"),
            "privilege_version_unsupported",
        ),
        ("candidate", None, "unsupported_operation"),
        ("candidate", Some("protocol_only"), "unsupported_operation"),
        ("candidate", Some("sudo_only"), "unsupported_operation"),
    ] {
        let daemon = MockDaemon::start(move |request| {
            assert_eq!(request.path, "/health");
            health(capabilities, methods).into()
        })
        .await;
        let clients = Clients::new(&daemon.addr);
        cli_error(
            &clients
                .cli(&[
                    "exec",
                    "contract-host",
                    "id",
                    "--privileged",
                    "--method",
                    "su",
                    "--request-id",
                    "request-su-wait",
                    "--json",
                ])
                .await,
            code,
        );
        mcp_error(
            &clients
                .mcp("ssh_task_start", managed_args("su_explicit"))
                .await,
            code,
        );
        assert_eq!(daemon.count("GET", "/health"), 2);
        assert_eq!(daemon.managed_submissions(), 0);
    }
}

#[tokio::test]
async fn missing_daemon_refuses_managed_and_preserves_the_ordinary_fallback() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    drop(listener);
    let clients = Clients::new(&addr);
    cli_error(
        &clients
            .cli(&[
                "exec",
                "contract-host",
                "id",
                "--privileged",
                "--request-id",
                "request-sudo-ok",
                "--json",
            ])
            .await,
        "daemon_unavailable",
    );
    mcp_error(
        &clients.mcp("ssh_exec", managed_args("sudo_default")).await,
        "daemon_unavailable",
    );
    cli_error(
        &clients
            .cli(&["exec", "contract-host", "id", "--json"])
            .await,
        "host_not_found",
    );
    mcp_error(
        &clients
            .mcp("ssh_exec", json!({"host":"contract-host","command":"id"}))
            .await,
        "host_not_found",
    );
    std::fs::remove_file(clients.dir.path().join("daemon.token")).unwrap();
    mcp_error(
        &clients.mcp("ssh_exec", managed_args("sudo_default")).await,
        "daemon_unavailable",
    );
}

#[tokio::test]
async fn unknown_or_conflicting_input_is_rejected_before_any_dispatch() {
    let daemon = MockDaemon::start(|_| panic!("invalid request reached the daemon")).await;
    let clients = Clients::new(&daemon.addr);
    for overrides in fixture()["refused_request_overrides"].as_array().unwrap() {
        let mut args = managed_args("sudo_default");
        args.as_object_mut()
            .unwrap()
            .extend(overrides.as_object().unwrap().clone());
        mcp_error(&clients.mcp("ssh_exec", args).await, "invalid_arguments");
    }
    for extra in [
        json!({"privileged":null}),
        json!({"method":"su"}),
        json!({"unknown":PRIVATE_MARKER}),
        json!({"required_output_mode":"combined"}),
    ] {
        let mut args = json!({"host":"contract-host","command":"id"});
        args.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        mcp_error(&clients.mcp("ssh_exec", args).await, "invalid_arguments");
    }
    mcp_error(
        &clients
            .mcp(
                "ssh_task_start_multi",
                json!({"hosts":["contract-host"],
        "command":"id","privileged":true}),
            )
            .await,
        "invalid_arguments",
    );
    let mut args = managed_args("sudo_default");
    args["daemon_alias"] = json!("another-daemon");
    mcp_error(
        &clients.mcp("ssh_exec", args).await,
        "unsupported_operation",
    );
    let args = ["exec", "contract-host", "id"];
    for extra in [
        vec!["--method", "su"],
        vec!["--privileged"],
        vec!["--privileged", "--request-id", "request-sudo-ok", "--force"],
        vec![
            "--privileged",
            "--request-id",
            "request-sudo-ok",
            "--stdin",
            "input",
        ],
        vec![
            "--privileged",
            "--request-id",
            "request-sudo-ok",
            "--stdin-file",
            "-",
        ],
        vec!["--privileged", "--request-id", "request-sudo-ok", "--plan"],
        vec![
            "--privileged",
            "--request-id",
            "request-sudo-ok",
            "--password",
            PRIVATE_MARKER,
        ],
    ] {
        let output = clients.cli(&[args.as_slice(), &extra].concat()).await;
        assert_eq!(output.status.code(), Some(2));
    }
    cli_error(
        &clients
            .cli(&[
                "--daemon",
                "remote-alias",
                "exec",
                "contract-host",
                "id",
                "--privileged",
                "--request-id",
                "request-sudo-ok",
                "--json",
            ])
            .await,
        "unsupported_operation",
    );
    clients.check_logs();
    assert!(daemon.requests.lock().unwrap().is_empty());
}

#[tokio::test]
async fn both_sync_clients_keep_nonzero_business_exit_separate_from_tool_failure() {
    let daemon = MockDaemon::start(|request| match request.path.as_str() {
        "/health" => health("candidate", Some("candidate_both")).into(),
        "/tasks/privileged" => {
            let expected: agent2ssh::privilege_contract::PrivilegedTaskRequestV1 =
                serde_json::from_value(fixture()["requests"]["su_explicit"].clone()).unwrap();
            assert_eq!(request.method, "POST");
            assert_eq!(request.body, serde_json::to_value(expected).unwrap());
            let mut task = wire_task("su_business_nonzero");
            task["request_id"] = request.body["request_id"].clone();
            task["result"] = Value::Null;
            task.into()
        }
        "/tasks/task-su-business/result" => {
            let mut task = wire_task("su_business_nonzero");
            task["request_id"] = json!("request-su-wait");
            task.into()
        }
        _ => panic!("unexpected route: {}", request.path),
    })
    .await;
    let clients = Clients::new(&daemon.addr);
    let cli = [
        "exec",
        "contract-host",
        "id",
        "--privileged",
        "--method",
        "su",
        "--required-output-mode",
        "combined",
        "--request-id",
        "request-su-wait",
    ];
    let json_output = clients.cli(&[cli.as_slice(), &["--json"]].concat()).await;
    assert!(json_output.status.success());
    let value = read_json(&json_output);
    assert_eq!(value["result"]["exit_code"], 1);
    assert_eq!(value["output_mode"], "combined");
    let text_output = clients.cli(&cli).await;
    assert_eq!(text_output.status.code(), Some(1));
    assert_eq!(text_output.stdout, b"business output\n");
    assert!(text_output.stderr.is_empty());
    let mcp = clients.mcp("ssh_exec", managed_args("su_explicit")).await;
    assert_ne!(mcp["isError"], true);
    assert_eq!(mcp["structuredContent"]["result"]["exit_code"], 1);
    assert_eq!(daemon.managed_submissions(), 3);
    assert_eq!(daemon.count("GET", "/tasks/task-su-business/result"), 3);
}

#[tokio::test]
async fn background_and_bounded_wait_reuse_the_original_task_for_poll_and_cancel() {
    let daemon = MockDaemon::start(|request| match request.path.as_str() {
        "/health" => health("candidate", Some("sudo_only")).into(),
        "/tasks/privileged" => {
            let expected: agent2ssh::privilege_contract::PrivilegedTaskRequestV1 =
                serde_json::from_value(fixture()["requests"]["sudo_default"].clone()).unwrap();
            assert_eq!(request.body, serde_json::to_value(expected).unwrap());
            let mut task = wire_task("awaiting_approval");
            task["request_id"] = request.body["request_id"].clone();
            task.into()
        }
        "/tasks/task-sudo-approval" | "/tasks/task-sudo-approval/result" => {
            let mut task = wire_task("awaiting_su_password");
            task["task_id"] = json!("task-sudo-approval");
            task["request_id"] = json!("request-sudo-ok");
            task.into()
        }
        "/tasks/task-sudo-approval/output" => {
            assert_eq!(
                request.body,
                json!({"stdout_offset":0,"stderr_offset":0,"max_bytes":5})
            );
            let mut task = wire_task("awaiting_su_password");
            task["task_id"] = json!("task-sudo-approval");
            task["request_id"] = json!("request-sudo-ok");
            task["stdout"] =
                json!({"offset":0,"next_offset":5,"text":"bytes","answer":PRIVATE_MARKER});
            task["stderr"] = json!({"offset":0,"next_offset":3,"text":PRIVATE_MARKER});
            task.into()
        }
        "/tasks/task-sudo-approval/stop" => {
            let mut task = wire_task("cancelled_before_business");
            task["task_id"] = json!("task-sudo-approval");
            task["request_id"] = json!("request-sudo-ok");
            task.into()
        }
        _ => panic!("unexpected route: {}", request.path),
    })
    .await;
    let clients = Clients::new(&daemon.addr);
    let args = [
        "exec",
        "contract-host",
        "id",
        "--privileged",
        "--request-id",
        "request-sudo-ok",
        "--json",
    ];
    let cli_sync = clients.cli(&args).await;
    let cli_start = clients
        .cli(&[args.as_slice(), &["--background"]].concat())
        .await;
    let cli_wait = read_json(&cli_sync);
    assert_eq!(cli_wait["phase"], "waiting_user");
    assert_eq!(cli_wait["in_progress"], true);
    assert_eq!(cli_wait["waiting_user_until"], "2026-12-30T00:02:00Z");
    assert_eq!(read_json(&cli_start)["status"], "waiting_approval");
    let mcp_sync = clients.mcp("ssh_exec", managed_args("sudo_default")).await;
    let mcp_start = clients
        .mcp("ssh_task_start", managed_args("sudo_default"))
        .await;
    let wait = &mcp_sync["structuredContent"];
    assert_eq!(wait["phase"], "waiting_user");
    assert_eq!(mcp_start["structuredContent"]["status"], "waiting_approval");
    let id = wait["task_id"].as_str().unwrap();
    assert_eq!(id, cli_wait["task_id"]);
    let cli_status = clients.cli(&["task", "status", id, "--json"]).await;
    assert_eq!(read_json(&cli_status)["phase"], "waiting_user");
    let poll = clients
        .mcp("ssh_task_poll", json!({"task_id":id,"max_bytes":5}))
        .await;
    assert_eq!(poll["structuredContent"]["stdout"]["next_offset"], 5);
    assert_eq!(poll["structuredContent"]["stderr"]["text"], "");
    let cli_poll = clients.cli(&["task", "poll", id, "--max-bytes", "5"]).await;
    assert_eq!(read_json(&cli_poll)["stdout"]["text"], "bytes");
    let cancel = clients.mcp("ssh_task_stop", json!({"task_id":id})).await;
    assert_eq!(cancel["structuredContent"]["status"], "cancelled");
    assert_eq!(
        cancel["structuredContent"]["error"]["code"],
        "operation_cancelled"
    );
    let cli_stop = clients.cli(&["task", "stop", id, "--json"]).await;
    assert_eq!(read_json(&cli_stop)["command_started"], "no");
    assert_eq!(daemon.managed_submissions(), 4);
    assert!(daemon.count("GET", "/tasks/task-sudo-approval/result") >= 2);
    assert_eq!(daemon.count("POST", "/tasks/task-sudo-approval/output"), 2);
    assert_eq!(daemon.count("POST", "/tasks/task-sudo-approval/stop"), 2);
    clients.check_logs();
}

#[tokio::test]
async fn terminal_errors_and_unknown_outcomes_are_structured_and_redacted() {
    for (name, code) in [
        ("approval_rejected", "approval_rejected"),
        ("approval_expired", "approval_expired"),
        ("user_input_expired", "auth_expired"),
        ("authentication_failed", "authentication_failed"),
        ("unknown_outcome", "remote_outcome_unknown"),
        ("unsupported", "unsupported_operation"),
    ] {
        let daemon = MockDaemon::start(move |request| {
            if request.path == "/health" {
                return health("candidate", Some("sudo_only")).into();
            }
            let mut task = wire_task(name);
            task["request_id"] = json!("request-sudo-ok");
            assert!(
                request.path == "/tasks/privileged"
                    || request.path
                        == format!("/tasks/{}/result", task["task_id"].as_str().unwrap())
            );
            if request.method == "POST" {
                task.as_object_mut().unwrap().remove("error");
            }
            task.into()
        })
        .await;
        let clients = Clients::new(&daemon.addr);
        let cli = cli_error(
            &clients
                .cli(&[
                    "exec",
                    "contract-host",
                    "id",
                    "--privileged",
                    "--request-id",
                    "request-sudo-ok",
                    "--json",
                ])
                .await,
            code,
        );
        let mcp = mcp_error(
            &clients.mcp("ssh_exec", managed_args("sudo_default")).await,
            code,
        );
        assert_eq!(cli["task_id"], mcp["task_id"]);
        assert_eq!(cli["outcome_unknown"], name == "unknown_outcome");
        assert_eq!(mcp["outcome_unknown"], cli["outcome_unknown"]);
        assert_eq!(daemon.managed_submissions(), 2);
        clients.check_logs();
    }
}

#[tokio::test]
async fn lost_acknowledgement_is_recovered_read_only_or_stays_unknown() {
    for state in [
        "retained",
        "wrong_transport",
        "custom_label",
        "ambiguous",
        "old_list",
        "unavailable",
    ] {
        let daemon = MockDaemon::start(move |request| match request.path.as_str() {
            "/health" => health("candidate", Some("sudo_only")).into(),
            "/tasks/privileged" => {
                assert!(request.body.get("source").is_none());
                Reply::Lost
            }
            "/tasks?request_id=request-sudo-ok" | "/tasks?request_id=request-cli-ok" => {
                let request_id = request.path.split_once('=').unwrap().1;
                let (source, other_source) = if request_id == "request-cli-ok" {
                    ("cli", "mcp")
                } else {
                    ("mcp", "cli")
                };
                let mut task = wire_task("sudo_ok");
                task.as_object_mut().unwrap().remove("result");
                task["request_id"] = json!(request_id);
                task["source"] = json!(match state {
                    "wrong_transport" => other_source,
                    "custom_label" => SOURCE,
                    _ => source,
                });
                match state {
                    "ambiguous" => json!({"request_id":request_id,"tasks":[task,task]}).into(),
                    "old_list" => json!({"tasks":[task]}).into(),
                    "unavailable" => json!({"request_id":request_id,"tasks":[]}).into(),
                    _ => json!({"request_id":request_id,"tasks":[task]}).into(),
                }
            }
            _ => panic!("unexpected route: {}", request.path),
        })
        .await;
        let clients = Clients::new(&daemon.addr);
        let lost = clients.mcp("ssh_exec", managed_args("sudo_default")).await;
        assert_eq!(
            mcp_error(&lost, "remote_outcome_unknown")["request_id"],
            "request-sudo-ok"
        );
        let cli_lost = clients
            .cli(&[
                "exec",
                "contract-host",
                "id",
                "--privileged",
                "--request-id",
                "request-cli-ok",
                "--json",
            ])
            .await;
        assert_eq!(
            cli_error(&cli_lost, "remote_outcome_unknown")["request_id"],
            "request-cli-ok"
        );
        let mcp = clients
            .mcp("ssh_task_list", json!({"request_id":"request-sudo-ok"}))
            .await;
        let cli = clients
            .cli(&["task", "lookup", "request-cli-ok", "--json"])
            .await;
        if state == "retained" {
            assert_eq!(mcp["structuredContent"]["task_id"], "task-sudo-ok");
            assert!(cli.status.success());
            assert_eq!(read_json(&cli)["task_id"], "task-sudo-ok");
        } else {
            assert_eq!(
                mcp_error(&mcp, "remote_outcome_unknown")["outcome_unknown"],
                true
            );
            assert_eq!(
                cli_error(&cli, "remote_outcome_unknown")["outcome_unknown"],
                true
            );
        }
        assert_eq!(daemon.managed_submissions(), 2);
        assert_eq!(daemon.count("GET", "/tasks?request_id=request-sudo-ok"), 1);
        assert_eq!(daemon.count("GET", "/tasks?request_id=request-cli-ok"), 1);
        assert_eq!(daemon.count("POST", "/exec"), 0);
    }
}

#[tokio::test]
async fn ordinary_task_reads_preserve_daemon_lifecycle_errors_without_replay() {
    for code in ["task_daemon_restarted", "task_expired_or_unknown"] {
        let daemon = MockDaemon::start(move |request| {
            match (request.method.as_str(), request.path.as_str()) {
                ("GET", "/tasks/original-task")
                | ("GET", "/tasks/original-task/result")
                | ("GET", "/tasks?request_id=original-request") => Reply::Json(
                    404,
                    json!({"code":code,"error":PRIVATE_MARKER,"details":{"answer":PRIVATE_MARKER}}),
                ),
                _ => panic!(
                    "unexpected task recovery request: {} {}",
                    request.method, request.path
                ),
            }
        })
        .await;
        let clients = Clients::new(&daemon.addr);
        for (command, tool) in [("status", "ssh_task_status"), ("result", "ssh_task_result")] {
            let cli = clients
                .cli(&["task", command, "original-task", "--json"])
                .await;
            let details = cli_error(&cli, code);
            assert_eq!(details["task_id"], "original-task");
            assert_eq!(details["outcome_unknown"], true);
            let mcp = clients.mcp(tool, json!({"task_id":"original-task"})).await;
            let details = mcp_error(&mcp, code);
            assert_eq!(details["task_id"], "original-task");
            assert_eq!(details["outcome_unknown"], true);
        }
        let cli = clients
            .cli(&["task", "lookup", "original-request", "--json"])
            .await;
        let details = cli_error(&cli, "remote_outcome_unknown");
        assert_eq!(details["request_id"], "original-request");
        assert_eq!(details["outcome_unknown"], true);
        let mcp = clients
            .mcp("ssh_task_list", json!({"request_id":"original-request"}))
            .await;
        let details = mcp_error(&mcp, "remote_outcome_unknown");
        assert_eq!(details["request_id"], "original-request");
        assert_eq!(details["outcome_unknown"], true);
        assert_eq!(daemon.count("GET", "/tasks/original-task"), 2);
        assert_eq!(daemon.count("GET", "/tasks/original-task/result"), 2);
        assert_eq!(daemon.count("GET", "/tasks?request_id=original-request"), 2);
        assert_eq!(daemon.requests.lock().unwrap().len(), 6);
        clients.check_logs();
    }
}

#[tokio::test]
async fn ordinary_exec_keeps_the_configured_source_label() {
    let daemon = MockDaemon::start(|request| {
        assert_eq!(request.path, "/exec");
        assert_eq!(request.method, "POST");
        assert_eq!(request.body["source"], SOURCE);
        json!({"host":"contract-host","command":"id","exit_code":0,
            "stdout":"business output","stderr":"","duration_ms":1,"risk_level":"low"})
        .into()
    })
    .await;
    let clients = Clients::new(&daemon.addr);
    std::fs::write(
        clients.dir.path().join("remotes.toml"),
        format!("[[remotes]]\nalias = \"mock\"\nurl = \"http://{}\"\ntoken = \"synthetic-mock-token\"\n", daemon.addr),
    ).unwrap();
    let cli = clients
        .cli(&["--daemon", "mock", "exec", "contract-host", "id", "--json"])
        .await;
    assert!(cli.status.success());
    assert_eq!(read_json(&cli)["exit_code"], 0);
    let mcp = clients
        .mcp("ssh_exec", json!({"host":"contract-host","command":"id"}))
        .await;
    assert_eq!(mcp["structuredContent"]["exit_code"], 0);
    assert_eq!(daemon.count("POST", "/exec"), 2);
    assert_eq!(daemon.managed_submissions(), 0);
}

#[tokio::test]
async fn managed_http_errors_keep_limit_details_and_never_follow_redirects() {
    for mode in ["rate", "redirect"] {
        let daemon = MockDaemon::start(move |request| match request.path.as_str() {
            "/health" => health("candidate", Some("sudo_only")).into(),
            "/tasks/privileged" if mode == "rate" => Reply::Json(429, json!({
                "code":"rate_limited","error":PRIVATE_MARKER,"details":{"class":"exec","current":3,
                "limit":3,"scope":"host:contract-host rate","retry_after_secs":7,"password":PRIVATE_MARKER}
            })),
            "/tasks/privileged" => Reply::Redirect,
            _ => panic!("unexpected route: {}", request.path),
        }).await;
        let clients = Clients::new(&daemon.addr);
        let code = if mode == "rate" {
            "rate_limited"
        } else {
            "remote_outcome_unknown"
        };
        let cli = cli_error(
            &clients
                .cli(&[
                    "exec",
                    "contract-host",
                    "id",
                    "--privileged",
                    "--request-id",
                    "request-sudo-ok",
                    "--json",
                ])
                .await,
            code,
        );
        let mcp = mcp_error(
            &clients
                .mcp("ssh_task_start", managed_args("sudo_default"))
                .await,
            code,
        );
        if mode == "rate" {
            for value in [cli, mcp] {
                assert_eq!(value["retry_after_secs"], 7);
                assert_eq!(value["scope"], "host:contract-host rate");
                assert_eq!(value["class"], "exec");
            }
        }
        assert_eq!(daemon.managed_submissions(), 2);
        assert_eq!(daemon.count("POST", "/exec"), 0);
        clients.check_logs();
    }
}
