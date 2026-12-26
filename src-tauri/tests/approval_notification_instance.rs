#![cfg(feature = "daemon")]

#[path = "common/daemon.rs"]
#[allow(dead_code)]
mod daemon;

use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use daemon::{free_loopback_addr, TestDaemon};
use serde_json::{json, Value};

const EXPECTED_INSTANCE: &str = "X-Agent2SSH-Approval-Instance";

fn spawn(profile: &Path, addr: &str) -> Child {
    let home = profile.join("home");
    let stderr = std::fs::File::create(profile.join("daemon.stderr")).unwrap();
    Command::new(env!("CARGO_BIN_EXE_agent2ssh-daemon"))
        .env("AGENT2SSH_CONFIG_DIR", profile)
        .env("AGENT2SSH_DAEMON_ADDR", addr)
        .env("AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN", "1")
        .env("AGENT2SSH_SECRETS_BACKEND", "memory")
        .env("HOME", &home)
        .env("CFFIXED_USER_HOME", &home)
        .env("USERPROFILE", &home)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(stderr))
        .spawn()
        .unwrap()
}

#[test]
fn a_previous_process_cannot_approve_or_reject_restored_pending_requests() {
    #[cfg(target_os = "macos")]
    let root = std::path::PathBuf::from("/private/tmp");
    #[cfg(not(target_os = "macos"))]
    let root = std::env::temp_dir();
    let temp = tempfile::Builder::new()
        .prefix("a2sn-")
        .tempdir_in(root)
        .unwrap();
    let dir = temp.path().to_path_buf();
    let token = uuid::Uuid::new_v4().to_string();
    std::fs::create_dir(dir.join("home")).unwrap();
    std::fs::write(dir.join("daemon.token"), &token).unwrap();
    let first = uuid::Uuid::new_v4().to_string();
    let second = uuid::Uuid::new_v4().to_string();
    let requested_at = chrono::Utc::now().to_rfc3339();
    let fixture = |id: &str| {
        json!({
            "id": id, "host": "fixture-host", "command": "echo fixture",
            "risk_level": "high", "requested_at": requested_at, "ttl_secs": 600,
            "status": "pending",
        })
    };
    std::fs::write(
        dir.join("approvals.jsonl"),
        format!("{}\n{}\n", fixture(&first), fixture(&second)),
    )
    .unwrap();
    let addr = free_loopback_addr();
    let child = spawn(&dir, &addr);
    let mut daemon = TestDaemon {
        child,
        dir,
        addr,
        token,
    };
    daemon.wait_until_serving().unwrap();
    let client = daemon.client();
    let health = |daemon: &TestDaemon| -> Value {
        client
            .get(daemon.url("/health"))
            .send()
            .unwrap()
            .json()
            .unwrap()
    };
    let old_health = health(&daemon);
    assert!(old_health["capabilities"]
        .as_array()
        .unwrap()
        .contains(&json!("approval.notification_instance")));
    let old = old_health["instance_id"].as_str().unwrap();
    uuid::Uuid::parse_str(old).unwrap();

    let response = client
        .post(daemon.url("/shutdown"))
        .bearer_auth(&daemon.token)
        .send()
        .unwrap();
    assert!(response.status().is_success());
    let deadline = Instant::now() + Duration::from_secs(10);
    while daemon.child.try_wait().unwrap().is_none() {
        assert!(
            Instant::now() < deadline,
            "isolated daemon did not exit after shutdown"
        );
        std::thread::sleep(Duration::from_millis(25));
    }
    daemon.child = spawn(&daemon.dir, &daemon.addr);
    daemon.wait_until_serving().unwrap();
    let new_health = health(&daemon);
    let current = new_health["instance_id"].as_str().unwrap();
    assert_ne!(old, current);

    let request = |id, verb| {
        client
            .post(daemon.url(&format!("/approvals/{id}/{verb}")))
            .bearer_auth(&daemon.token)
    };
    for (id, verb) in [(&first, "approve"), (&second, "reject")] {
        let refusal = request(id, verb)
            .header(EXPECTED_INSTANCE, old)
            .send()
            .unwrap();
        assert_eq!(refusal.status(), 409);
        assert_eq!(
            refusal.json::<Value>().unwrap()["code"],
            "approval_instance_changed"
        );
    }
    let approvals = || -> Vec<Value> {
        client
            .get(daemon.url("/approvals"))
            .bearer_auth(&daemon.token)
            .send()
            .unwrap()
            .json()
            .unwrap()
    };
    assert!(approvals().iter().all(|row| row["status"] == "pending"));

    let accepted = request(&first, "approve")
        .header(EXPECTED_INSTANCE, current)
        .send()
        .unwrap();
    assert!(accepted.status().is_success());
    let repeated = request(&first, "approve")
        .header(EXPECTED_INSTANCE, current)
        .send()
        .unwrap();
    assert_eq!(repeated.status(), 400);
    let legacy = request(&second, "reject").send().unwrap();
    assert!(legacy.status().is_success());
    let final_rows = approvals();
    assert!(final_rows
        .iter()
        .any(|row| row["id"] == first && row["status"] == "approved"));
    assert!(final_rows
        .iter()
        .any(|row| row["id"] == second && row["status"] == "rejected"));
}
