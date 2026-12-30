//! Optional test-only loopback routes shared by the real CLI and MCP clients.
//! These routes cannot be compiled into the daemon's production listener.

use super::*;
use crate::exec_tasks::{poll_task, stop_task, task_result, task_status};
use agent2ssh::privilege_contract::{EXEC_CAPABILITY, PRIVILEGED_TASK_PATH};
use axum::{
    extract::{Query, Request},
    http::{header::AUTHORIZATION, StatusCode},
    middleware::{self, Next},
    response::Response,
    routing::{get, post},
    Extension, Router,
};
use serde::Deserialize;
use serde_json::json;
use std::{path::Path, process::Stdio};
use tokio::{io::AsyncWriteExt, net::TcpListener, process::Command};

const TOKEN: &str = "synthetic-auth12a-wire-token";
const SOURCE: &str = "auth12a-wire-fixture";
const BINDING: &str = "synthetic-auth12a-wire-binding";

#[derive(Deserialize)]
struct RequestLookup {
    request_id: String,
}

async fn bearer(request: Request, next: Next) -> Result<Response, StatusCode> {
    let required = format!("Bearer {TOKEN}");
    if request
        .headers()
        .get(AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        != Some(&required)
    {
        return Err(StatusCode::UNAUTHORIZED);
    }
    Ok(next.run(request).await)
}

struct Server(tokio::task::JoinHandle<()>);

impl Drop for Server {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn serve(rig: &Rig, source: &'static str) -> (String, Server) {
    let state = rig.state.clone();
    let auth = rig.agent.clone();
    let coordinator = rig.coordinator.clone();
    let lookup_state = state.clone();
    let lookup_auth = auth.clone();
    let router = Router::new()
        .route(
            "/health",
            get(|| async {
                Json(json!({
                    "capabilities": [EXEC_CAPABILITY, "exec.tasks"],
                    "privilege_methods": ["sudo", "su"],
                }))
            }),
        )
        .route(
            PRIVILEGED_TASK_PATH,
            post(
                move |Json(request): Json<PrivilegedTaskRequestV1>| async move {
                    let context = coordinator.driver.resolve(&request.host).await.unwrap();
                    let preview = ManagedAuthorizer::new(&state.limiter, &coordinator.reviews)
                        .preview(&request, &context)
                        .await
                        .preview;
                    let input = Submission {
                        request,
                        plan: preview.plan,
                        binding_digest: binding_digest(&context),
                        risk: RiskLevel::High,
                        setup_timeout: Duration::from_secs(10),
                        business_timeout: Duration::from_secs(5),
                    };
                    submit(&state, auth, input, coordinator).await
                },
            ),
        )
        .route(
            "/tasks",
            get(move |Query(query): Query<RequestLookup>| async move {
                lookup(&lookup_state.tasks, &lookup_auth, source, &query.request_id)
            }),
        )
        .route("/tasks/{id}", get(task_status))
        .route("/tasks/{id}/result", get(task_result))
        .route("/tasks/{id}/stop", post(stop_task))
        .route("/tasks/{id}/output", post(poll_task))
        .layer(Extension(rig.agent.clone()))
        .layer(middleware::from_fn(bearer))
        .with_state(rig.state.clone());
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    (addr, Server(server))
}

struct Client {
    config: tempfile::TempDir,
    address: String,
}

impl Client {
    fn new(address: String) -> Self {
        let config = tempfile::tempdir().unwrap();
        std::fs::write(config.path().join("daemon.token"), TOKEN).unwrap();
        std::fs::write(
            config.path().join("mcp_bindings.json"),
            json!({"keys": {SOURCE: BINDING}}).to_string(),
        )
        .unwrap();
        Self { config, address }
    }

    fn command(&self, bin: &Path) -> Command {
        let mut command = Command::new(bin);
        command
            .env(agent2ssh::store::CONFIG_DIR_ENV, self.config.path())
            .env("AGENT2SSH_DAEMON_ADDR", &self.address)
            .env("AGENT2SSH_AUTO_UNLOCK", "0")
            .env("AGENT2SSH_SOURCE", SOURCE)
            .env("AGENT2SSH_BINDING_KEY", BINDING)
            .env_remove("AGENT2SSH_MCP_TOOLS")
            .env_remove("AGENT2SSH_MCP_MAX_OUTPUT_BYTES")
            .env_remove("AGENT2SSH_MCP_OUTPUT_DIR")
            .kill_on_drop(true)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        command
    }

    async fn cli(&self, bin: &Path, args: &[&str]) -> Value {
        let process = self.command(bin).args(args).spawn().unwrap();
        Self::output(process).await
    }

    async fn mcp(&self, bin: &Path, tool: &str, args: Value) -> Value {
        let mut process = self.command(bin).stdin(Stdio::piped()).spawn().unwrap();
        let request = json!({
            "jsonrpc": "2.0", "id": 9, "method": "tools/call",
            "params": {"name": tool, "arguments": args},
        });
        let mut stdin = process.stdin.take().unwrap();
        stdin
            .write_all(format!("{request}\n").as_bytes())
            .await
            .unwrap();
        drop(stdin);
        let wire = Self::output(process).await;
        assert_eq!(wire["id"], 9);
        assert!(wire["result"]["structuredContent"].is_object(), "{wire}");
        wire["result"]["structuredContent"].clone()
    }

    async fn output(process: tokio::process::Child) -> Value {
        let result = tokio::time::timeout(Duration::from_secs(10), process.wait_with_output())
            .await
            .unwrap()
            .unwrap();
        let stdout = String::from_utf8(result.stdout).unwrap();
        let stderr = String::from_utf8(result.stderr).unwrap();
        assert!(!stdout.contains(ANSWER_MARKER));
        assert!(!stderr.contains(ANSWER_MARKER));
        assert!(result.status.success(), "{stdout}\n{stderr}");
        serde_json::from_str(&stdout).unwrap_or_else(|error| panic!("{error}: {stdout}\n{stderr}"))
    }
}

pub(super) async fn actual_clients(cli: &Path, mcp: &Path) {
    let mut rig = Rig::new(
        ApprovalPosture::Ask,
        Scenario {
            saved: false,
            ..Default::default()
        },
    );
    rig.change_context(|context| context.source = ManagedSource::Cli);
    let (address, _server) = serve(&rig, "cli").await;
    let client = Client::new(address);
    let started = client
        .cli(
            cli,
            &[
                "exec",
                HOST,
                "printf original",
                "--privileged",
                "--request-id",
                "auth12a-cli",
                "--background",
                "--json",
            ],
        )
        .await;
    let id = started["task_id"].as_str().unwrap();
    let card = rig.next_card().await;
    assert_eq!(card.view.task_id, id);
    let waiting = client.cli(cli, &["task", "status", id, "--json"]).await;
    assert_eq!(waiting["status"], "waiting_approval");
    rig.review(&card, DesktopReviewDecision::Approve);
    let prompt = rig.prompt().await;
    assert_eq!(prompt.binding.task_id, id);
    let lookup = client
        .cli(cli, &["task", "lookup", "auth12a-cli", "--json"])
        .await;
    assert_eq!(lookup["task_id"], id);
    assert!(!lookup.to_string().contains(&prompt.binding.prompt_id));
    rig.respond(&prompt, false);
    let task = rig.state.tasks.get(id, &rig.agent).unwrap();
    assert_eq!(terminal(&task).await["result"]["exit_code"], 0);
    let result = client.cli(cli, &["task", "result", id, "--json"]).await;
    assert_eq!(result["result"]["exit_code"], 0);
    assert_eq!(rig.counts().launches.len(), 1);

    let rig = Rig::new(
        ApprovalPosture::Full,
        Scenario {
            exit: Some(37),
            ..Default::default()
        },
    );
    let (address, _server) = serve(&rig, "mcp").await;
    let client = Client::new(address);
    let result = client
        .mcp(
            mcp,
            "ssh_exec",
            json!({
                "host": HOST, "command": "printf original", "privileged": true,
                "method": "su", "request_id": "auth12a-mcp",
            }),
        )
        .await;
    assert_eq!(result["result"]["exit_code"], 37, "{result}");
    let id = result["task_id"].as_str().unwrap();
    let recovered = client
        .mcp(mcp, "ssh_task_list", json!({"request_id": "auth12a-mcp"}))
        .await;
    assert_eq!(recovered["task_id"], id);
    let counts = rig.counts();
    assert_eq!(counts.sent, 1);
    assert_eq!(counts.cards, 0);
    assert_eq!(counts.launches.len(), 1);
}
