//! Real CLI and stdio MCP clients against isolated host-context HTTP fixtures.
use axum::{body::Bytes, extract::State, http::StatusCode, Json, Router};
use serde_json::{json, Value};
use std::path::Path;
use std::process::{Output, Stdio};
use std::sync::{Arc, Mutex};
use tokio::{io::AsyncWriteExt, process::Command};

const TOKEN: &str = "host-context-test-token";
const BODY: &str = "# 部署笔记\n\n第一行\n第二行\n";

struct Fixture {
    dir: tempfile::TempDir,
    addr: String,
    calls: Arc<Mutex<Vec<(String, Value)>>>,
    server: tokio::task::JoinHandle<()>,
}

impl Fixture {
    async fn start(caps: &[&str]) -> Self {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("daemon.token"), TOKEN).unwrap();
        std::fs::write(
            dir.path().join("hosts.json"),
            json!({"schema_version": 1, "hosts": [
                {"name": "lab-a", "host": "192.0.2.30", "tags": ["test"]},
                {"name": "lab-b", "host": "192.0.2.31", "tags": ["test"]},
                {"name": "skip", "host": "192.0.3.30", "tags": ["other"]}
            ]})
            .to_string(),
        )
        .unwrap();
        std::fs::write(
            dir.path().join("mcp_bindings.json"),
            r#"{"keys":{"hm-test":"mcp-test-key"}}"#,
        )
        .unwrap();

        let caps = json!(caps);
        let calls = Arc::new(Mutex::new(Vec::new()));
        let router = Router::new().fallback(
            |State((caps, calls)): State<(Value, Arc<Mutex<Vec<(String, Value)>>>)>, method: axum::http::Method,
             uri: axum::http::Uri, headers: axum::http::HeaderMap, body: Bytes| async move {
                assert_eq!(headers["authorization"], format!("Bearer {TOKEN}"));
                let path = uri.path();
                let body = serde_json::from_slice(&body).unwrap_or(Value::Null);
                calls.lock().unwrap().push((path.to_owned(), body.clone()));
                let status = |code, value| (code, Json(value));
                let ok = |value| status(StatusCode::OK, value);
                if path == "/health" {
                    assert_eq!(method, "GET");
                    return ok(json!({"capabilities": caps}));
                }
                if path == "/hosts" {
                    assert_eq!(method, "GET");
                    return ok(json!([{"name":"lab-a","host":"192.0.2.99","tags":["test"]}]));
                }
                assert_eq!(method, "POST");
                match path {
                    "/host-context/summaries" => {
                        let rows: Vec<_> = body["hosts"].as_array().unwrap().iter().map(|host| {
                            if host == "lab-a" {
                                json!({"host": host, "profile": {"identity":"unknown","sudo":"unknown","su":"unknown"}, "memory":{"count":0}})
                            } else {
                                json!({"host": host, "profile_error":{"code":"data_unavailable"}, "memory_error":{"code":"not_found"}})
                            }
                        }).collect();
                        ok(json!({"hosts":rows}))
                    }
                    "/host-context/get" => ok(json!({"host":body["host"],"binding":"b1","profile":{"identity":"unknown","sudo":"unknown","su":"unknown","revision":"r1"},"memory":{"count":0}})),
                    "/host-context/patch" if body["request_id"] == "lost" => ok(json!({"invalid":true})),
                    "/host-context/patch" if body["expected_revision"] == "stale" => status(StatusCode::CONFLICT, json!({"error":{"code":"revision_conflict","current_revision":"r1"}})),
                    "/host-context/patch" => ok(json!({"profile":{"identity":"unknown","sudo":"available","su":"unknown","revision":"r2"},"receipt":{"operation":"profile_patch","request_id":body["request_id"],"revision":"r2","outcome":"applied"}})),
                    "/host-context/memory/write" => ok(json!({"operation":"memory_write","request_id":body["request_id"],"revision":"v1","entry_id":"e1","outcome":"applied"})),
                    "/host-context/memory/read" => ok(json!({"entry_id":"e1","revision":"v1","title":"笔记","body":BODY,"tags":[],"pinned":false,"archived":false})),
                    "/host-context/memory/search" => ok(json!({"entries":[],"next_cursor":"opaque"})),
                    "/host-context/memory/history" => ok(json!({"entry_id":"e1","revisions":[]})),
                    "/host-context/receipts/lookup" => ok(json!({"operation":"profile_patch","request_id":body["request_id"],"revision":"r2","outcome":"applied"})),
                    _ => panic!("unexpected request to {path}"),
                }
            },
        ).with_state((caps, Arc::clone(&calls)));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        Self {
            dir,
            addr,
            calls,
            server,
        }
    }

    fn command(&self, bin: &str) -> Command {
        command(bin, self.dir.path(), &self.addr)
    }

    async fn cli(&self, args: &[&str], input: &str) -> (Output, Value) {
        let mut process = self.command(env!("CARGO_BIN_EXE_agent2ssh"));
        process.args(args).arg("--json");
        let output = run(process, input).await;
        let parsed =
            serde_json::from_slice(&output.stdout).unwrap_or_else(|_| panic!("{output:?}"));
        (output, parsed)
    }

    async fn mcp(&self, calls: &[(&str, Value)]) -> Vec<Value> {
        let mut process = self.command(env!("CARGO_BIN_EXE_agent2ssh-mcp"));
        process
            .env("AGENT2SSH_SOURCE", "hm-test")
            .env("AGENT2SSH_BINDING_KEY", "mcp-test-key");
        let mut input = String::new();
        for (id, (tool, args)) in calls.iter().enumerate() {
            input.push_str(&json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":tool,"arguments":args}}).to_string());
            input.push('\n');
        }
        let output = run(process, &input).await;
        assert!(output.status.success(), "{output:?}");
        let mut rows: Vec<Value> = String::from_utf8(output.stdout)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        rows.sort_by_key(|row| row["id"].as_u64());
        rows
    }

    fn calls_to(&self, path: &str) -> Vec<Value> {
        self.calls
            .lock()
            .unwrap()
            .iter()
            .filter_map(|(p, body)| (p == path).then(|| body.clone()))
            .collect()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.server.abort();
    }
}

fn command(bin: &str, dir: &Path, addr: &str) -> Command {
    let mut process = Command::new(bin);
    process
        .env("AGENT2SSH_CONFIG_DIR", dir)
        .env("AGENT2SSH_DAEMON_ADDR", addr)
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    process
}

async fn run(mut command: Command, input: &str) -> Output {
    let mut child = command.kill_on_drop(true).spawn().unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .await
        .unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(15), child.wait_with_output())
        .await
        .unwrap()
        .unwrap()
}

#[tokio::test]
async fn cli_batches_filtered_hosts_and_keeps_legacy_and_remote_list() {
    let local = Fixture::start(&["hosts.context.v1"]).await;
    let (_, list) = local.cli(&["host", "list", "--tag", "test"], "").await;
    assert_eq!(list.as_array().unwrap().len(), 2);
    assert_eq!(list[0]["name"], "lab-a");
    assert_eq!(list[0]["profile"]["sudo"], "unknown");
    assert!(list[0].get("memory").is_none());
    assert_eq!(list[1]["profile_error"]["code"], "data_unavailable");
    assert!(list[1].get("memory_error").is_none());
    assert_eq!(
        local.calls_to("/host-context/summaries"),
        [json!({"hosts":["lab-a","lab-b"]})]
    );

    let remote = Fixture::start(&[]).await;
    std::fs::write(
        local.dir.path().join("remotes.toml"),
        format!(
            "[[remotes]]\nalias = \"other\"\nurl = \"http://{}\"\ntoken = \"{TOKEN}\"\n",
            remote.addr,
        ),
    )
    .unwrap();
    let (_, remote_list) = local.cli(&["--daemon", "other", "host", "list"], "").await;
    assert_eq!(remote_list[0]["host"], "192.0.2.99");
    assert!(remote_list[0].get("profile").is_none());
    let (output, refused) = local
        .cli(&["--daemon", "other", "host", "info", "lab-a"], "")
        .await;
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(refused, json!({"error":{"code":"unsupported"}}));
    assert_eq!(local.calls_to("/host-context/summaries").len(), 1);
    assert!(remote.calls_to("/health").is_empty());

    let (_, old_list) = remote.cli(&["host", "list"], "").await;
    assert_eq!(old_list[0]["host"], "192.0.2.30");
    assert!(old_list[0].get("profile").is_none());
    assert!(remote.calls_to("/host-context/summaries").is_empty());
}

#[tokio::test]
async fn cli_preserves_markdown_and_recovers_uncertain_profile_writes_by_receipt() {
    let server = Fixture::start(&["hosts.context.v1", "hosts.memory.v1"]).await;
    let (output, receipt) = server
        .cli(
            &[
                "host",
                "memory",
                "write",
                "create",
                "lab-a",
                "--binding",
                "b1",
                "--title",
                "笔记",
                "--body-file",
                "-",
                "--request-id",
                "stdin",
            ],
            BODY,
        )
        .await;
    assert!(output.status.success(), "{output:?}");
    assert_eq!(receipt["entry_id"], "e1");
    let file = server.dir.path().join("notes.md");
    std::fs::write(&file, BODY).unwrap();
    let (output, _) = server
        .cli(
            &[
                "host",
                "memory",
                "write",
                "replace",
                "lab-a",
                "e1",
                "--binding",
                "b1",
                "--title",
                "笔记",
                "--body-file",
                file.to_str().unwrap(),
                "--expected-revision",
                "v1",
                "--request-id",
                "file",
            ],
            "",
        )
        .await;
    assert!(output.status.success(), "{output:?}");
    let writes = server.calls_to("/host-context/memory/write");
    assert_eq!(writes[0]["body"], BODY);
    assert_eq!(writes[1]["body"], BODY);
    assert_eq!(writes[1]["scope"], "connection");

    let (output, conflict) = server
        .cli(
            &[
                "host",
                "profile",
                "set",
                "lab-a",
                "--binding",
                "b1",
                "--sudo",
                "available",
                "--expected-revision",
                "stale",
                "--request-id",
                "conflict",
            ],
            "",
        )
        .await;
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(
        conflict,
        json!({"error":{"code":"revision_conflict","current_revision":"r1"}})
    );
    let (output, uncertain) = server
        .cli(
            &[
                "host",
                "profile",
                "set",
                "lab-a",
                "--binding",
                "b1",
                "--sudo",
                "available",
                "--expected-revision",
                "r1",
                "--request-id",
                "lost",
            ],
            "",
        )
        .await;
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(uncertain, json!({"error":{"code":"result_unknown"}}));
    assert_eq!(server.calls_to("/host-context/patch").len(), 2);

    let (output, receipt) = server
        .cli(
            &[
                "host",
                "info",
                "lab-a",
                "--request-id",
                "lost",
                "--operation",
                "profile_patch",
            ],
            "",
        )
        .await;
    assert!(output.status.success(), "{output:?}");
    assert_eq!(receipt["revision"], "r2");
    assert_eq!(
        server.calls_to("/host-context/receipts/lookup"),
        [json!({"host":"lab-a","operation":"profile_patch","request_id":"lost"})]
    );
}

#[tokio::test]
async fn stdio_validates_inputs_and_returns_g1_dtos() {
    let server = Fixture::start(&["hosts.context.v1", "hosts.memory.v1"]).await;
    let calls = [
        ("ssh_list_hosts", json!({"ip":"192.0.2.0/24"})),
        ("ssh_host_info", json!({"host":"lab-a"})),
        (
            "ssh_host_update",
            json!({"host":"lab-a","binding":"b1","expected_revision":"r1","request_id":"invalid","patch":{"su":"unknown","source":"mcp"}}),
        ),
        (
            "ssh_host_update",
            json!({"host":"lab-a","binding":"b1","expected_revision":"stale","request_id":"conflict","patch":{"su":"unknown"}}),
        ),
        (
            "ssh_memory_search",
            json!({"host":"lab-a","binding":"b1","scope":"connection"}),
        ),
        (
            "ssh_memory_read",
            json!({"host":"lab-a","binding":"b1","scope":"connection","entry_id":"e1"}),
        ),
        (
            "ssh_memory_write",
            json!({"host":"lab-a","binding":"b1","scope":"connection","action":"create","request_id":"create","title":"笔记","body":BODY}),
        ),
        (
            "ssh_memory_history",
            json!({"host":"lab-a","binding":"b1","scope":"connection","entry_id":"e1"}),
        ),
        (
            "ssh_host_info",
            json!({"host":"lab-a","request_id":"missing-pair"}),
        ),
    ];
    let rows = server.mcp(&calls).await;
    let body = |i: usize| &rows[i]["result"]["structuredContent"];
    assert_eq!(rows.len(), calls.len());
    assert_eq!(body(0)["result"][0]["memory"]["count"], 0);
    assert_eq!(body(0)["result"][1]["memory_error"]["code"], "not_found");
    assert_eq!(body(1)["binding"], "b1");
    assert_eq!(rows[2]["result"]["isError"], true);
    assert_eq!(body(2), &json!({"error":{"code":"invalid_request"}}));
    assert_eq!(rows[3]["result"]["isError"], true);
    assert_eq!(
        body(3),
        &json!({"error":{"code":"revision_conflict","current_revision":"r1"}})
    );
    assert_eq!(body(4)["next_cursor"], "opaque");
    assert_eq!(body(5)["body"], BODY);
    assert_eq!(body(6)["entry_id"], "e1");
    assert_eq!(body(7)["revisions"], json!([]));
    assert_eq!(body(8), &json!({"error":{"code":"invalid_request"}}));
    assert_eq!(server.calls_to("/host-context/patch").len(), 1);
    assert_eq!(
        server.calls_to("/host-context/summaries"),
        [json!({"hosts":["lab-a","lab-b"]})]
    );
}

#[tokio::test]
async fn offline_write_fails_with_no_local_memory_file() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("daemon.token"), TOKEN).unwrap();
    let mut cli = command(env!("CARGO_BIN_EXE_agent2ssh"), dir.path(), "127.0.0.1:0");
    cli.args([
        "host",
        "memory",
        "write",
        "create",
        "lab-a",
        "--binding",
        "b1",
        "--title",
        "笔记",
        "--body-file",
        "-",
        "--request-id",
        "offline",
        "--json",
    ]);
    let output = run(cli, BODY).await;
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(
        serde_json::from_slice::<Value>(&output.stdout).unwrap(),
        json!({"error":{"code":"data_unavailable"}}),
    );
    for file in std::fs::read_dir(dir.path()).unwrap() {
        assert!(!std::fs::read(file.unwrap().path())
            .is_ok_and(|bytes| { String::from_utf8_lossy(&bytes).contains("部署笔记") }));
    }
}
