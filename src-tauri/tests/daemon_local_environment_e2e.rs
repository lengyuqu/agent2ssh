#![cfg(feature = "daemon")]

use std::{path::Path, process::Command};

use serde_json::{json, Value};

mod common;
use common::daemon::{free_loopback_addr, McpSession, TestDaemon};

#[cfg(windows)]
const HOST: &str = "local:cmd";
#[cfg(not(windows))]
const HOST: &str = "local:sh";

fn cli(config: &Path, addr: &str) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_agent2ssh"));
    command
        .env("AGENT2SSH_CONFIG_DIR", config)
        .env("AGENT2SSH_DAEMON_ADDR", addr)
        .env("AGENT2SSH_QUIET", "1");
    command
}

fn marker_command(marker: &Path) -> String {
    let marker = marker.to_str().unwrap();
    if cfg!(windows) {
        format!("echo environment-guard > \"{marker}\"")
    } else {
        format!("echo environment-guard > '{marker}'")
    }
}

#[test]
fn shell_constraints_and_admin_inspection_survive_rest_cli_and_mcp() {
    let daemon = TestDaemon::start_configured("environment", None, true, |_, dir| {
        std::fs::write(
            dir.join("daemon_tokens.toml"),
            format!(
                "[[tokens]]\ntoken = 'scoped-b-env'\n[tokens.scope]\nallowed_hosts = ['{HOST}']\n"
            ),
        )
        .unwrap();
    });
    let inspect = |token: &str| {
        daemon
            .client()
            .get(daemon.url("/local-environments"))
            .query(&[("host", HOST), ("probe_version", "true")])
            .bearer_auth(token)
            .send()
            .unwrap()
    };
    assert_eq!(inspect("scoped-b-env").status(), 403);
    let report: Value = inspect(&daemon.token)
        .error_for_status()
        .unwrap()
        .json()
        .unwrap();
    let program = report["program"].as_str().unwrap();
    assert!(Path::new(program).is_absolute());
    assert_eq!(report["host"], HOST);
    assert!(matches!(
        report["version_status"].as_str(),
        Some("known" | "unknown")
    ));
    let unavailable = daemon
        .dir
        .join("not-a-candidate")
        .to_string_lossy()
        .into_owned();
    let marker = daemon.dir.join("must-not-exist");
    let command = marker_command(&marker);
    let mismatch = daemon.post_local_exec(json!({
        "host": HOST, "expected_program": unavailable, "command": command, "force": true,
    }));
    assert_eq!(mismatch.status(), 409);
    let mismatch: Value = mismatch.json().unwrap();
    assert_eq!(mismatch["code"], "local_program_mismatch");
    assert_eq!(mismatch["details"]["expected_program"], unavailable);
    assert_eq!(mismatch["details"]["actual_program"], program);

    let resident = daemon
        .client()
        .post(daemon.url("/resident-sessions"))
        .bearer_auth(&daemon.token)
        .json(&json!({"host": HOST, "expected_program": unavailable, "force": true}))
        .send()
        .unwrap();
    assert_eq!(resident.status(), 409);
    assert_eq!(
        resident.json::<Value>().unwrap()["code"],
        "local_program_mismatch"
    );

    let inspected = cli(&daemon.dir, &daemon.addr)
        .args(["local-environments", "inspect", "--host", HOST, "--json"])
        .output()
        .unwrap();
    assert!(
        inspected.status.success(),
        "{}",
        String::from_utf8_lossy(&inspected.stderr)
    );
    let inspected: Value = serde_json::from_slice(&inspected.stdout).unwrap();
    assert_eq!(inspected["program"], program);
    assert_eq!(inspected["version_status"], "not_requested");

    let failed = cli(&daemon.dir, &daemon.addr)
        .args([
            "local",
            "exec",
            "--host",
            HOST,
            "--expected-program",
            &unavailable,
            "--force",
            "--json",
            &command,
        ])
        .output()
        .unwrap();
    assert!(!failed.status.success());
    let failed: Value = serde_json::from_slice(&failed.stdout).unwrap();
    assert_eq!(failed["error"]["code"], "local_program_mismatch");
    assert_eq!(failed["error"]["details"]["actual_program"], program);

    let mut mcp = McpSession::start(&daemon);
    mcp.call(1, "local_environment_inspect", json!({"host": HOST}));
    let mcp_report = mcp.next_response();
    assert_eq!(
        mcp_report["result"]["structuredContent"]["program"], program,
        "{mcp_report}"
    );
    mcp.call(
        2,
        "local_exec",
        json!({
            "host": HOST, "expected_program": unavailable, "command": command, "force": true,
        }),
    );
    let mcp_failure = mcp.next_response();
    assert_eq!(mcp_failure["result"]["isError"], true, "{mcp_failure}");
    assert!(
        mcp_failure.to_string().contains("local_program_mismatch"),
        "{mcp_failure}"
    );
    assert!(
        mcp_failure.to_string().contains("actual_program"),
        "{mcp_failure}"
    );
    assert!(!marker.exists(), "a refused request ran the command");

    let success = daemon.post_local_exec(json!({
        "host": HOST, "program": program, "expected_program": program, "command": command, "force": true,
    }));
    assert_eq!(
        success.status(),
        200,
        "{}",
        success.text().unwrap_or_default()
    );
    assert!(
        marker.exists(),
        "the accepted constraint did not reach the command"
    );
}

#[test]
fn no_connection_fallback_preserves_expected_program_without_a_directory() {
    let dir = tempfile::tempdir().unwrap();
    let address = free_loopback_addr();
    std::fs::write(dir.path().join("daemon.token"), "test-unreachable-daemon").unwrap();
    let marker = dir.path().join("must-not-exist");
    let command = marker_command(&marker);
    let unavailable = dir.path().join("not-a-candidate");
    let failed = cli(dir.path(), &address)
        .args(["local", "exec", "--host", HOST, "--expected-program"])
        .arg(&unavailable)
        .args(["--force", "--json", &command])
        .output()
        .unwrap();
    assert!(!failed.status.success());
    let failed: Value = serde_json::from_slice(&failed.stdout).unwrap();
    assert_eq!(failed["error"]["code"], "local_program_mismatch");

    let mut mcp = McpSession::start_in(dir.path(), &address);
    mcp.call(
        1,
        "local_exec",
        json!({
            "host": HOST, "expected_program": unavailable, "command": command, "force": true,
        }),
    );
    let body = mcp.next_response();
    assert_eq!(body["result"]["isError"], true, "{body}");
    assert!(
        body.to_string().contains("local_program_mismatch"),
        "{body}"
    );
    assert!(!marker.exists());
}
