#![cfg(feature = "daemon")]

#[path = "common/daemon.rs"]
#[allow(dead_code)]
mod daemon;

use daemon::TestDaemon;
use reqwest::StatusCode;
use serde_json::{json, Value};
use std::fs;

fn doctor(daemon: &TestDaemon) -> (String, Value) {
    let response = daemon
        .client()
        .get(daemon.url("/doctor"))
        .bearer_auth(&daemon.token)
        .send()
        .expect("GET /doctor");
    assert_eq!(response.status(), StatusCode::OK);
    let text = response.text().expect("read report");
    let report = serde_json::from_str(&text).expect("decode report");
    (text, report)
}

fn check<'a>(report: &'a Value, id: &str) -> &'a Value {
    report["checks"]
        .as_array()
        .expect("checks array")
        .iter()
        .find(|check| check["id"] == id)
        .expect("expected diagnostic check")
}

#[test]
fn reports_the_serving_daemon_and_rechecks_its_config_read_only() {
    let daemon = TestDaemon::start("m1603-doctor");
    let hosts = daemon.dir.join("hosts.json");
    let (_, report) = doctor(&daemon);
    assert_eq!(report["version"], env!("CARGO_PKG_VERSION"));
    assert!(report["uptime_secs"].is_u64());
    assert_eq!(report["overall_status"], "warning");
    assert_eq!(check(&report, "daemon")["detail"], "serving");
    assert_eq!(check(&report, "config_directory")["detail"], "available");
    assert_eq!(check(&report, "hosts_config")["detail"], "defaults");
    assert_eq!(check(&report, "embedded_ssh")["detail"], "built_in");
    assert_eq!(check(&report, "embedded_keygen")["detail"], "built_in");
    assert!(!hosts.exists());
    assert!(!daemon.dir.join(".doctor_probe").exists());

    let config = json!({"hosts": [{"name": "m1603-host-marker", "host": "fixture.invalid",
                         "password": "m1603-credential-marker"}]})
    .to_string();
    fs::write(&hosts, &config).expect("seed daemon-owned config");
    let (text, report) = doctor(&daemon);
    assert_eq!(report["overall_status"], "ok");
    assert_eq!(check(&report, "hosts_config")["detail"], "loaded");
    assert_eq!(fs::read_to_string(&hosts).unwrap(), config);
    for marker in [
        "m1603-host-marker",
        "fixture.invalid",
        "m1603-credential-marker",
        daemon.token.as_str(),
        daemon.dir.to_str().unwrap(),
    ] {
        assert!(!text.contains(marker));
    }

    let malformed = r#"{"hosts":"m1603-bad-schema-marker"}"#;
    fs::write(&hosts, malformed).expect("write invalid host schema");
    let (text, report) = doctor(&daemon);
    assert_eq!(report["overall_status"], "error");
    assert_eq!(check(&report, "hosts_config")["detail"], "invalid");
    assert!(!text.contains("m1603-bad-schema-marker"));
    assert_eq!(fs::read_to_string(&hosts).unwrap(), malformed);
}

#[test]
fn requires_the_unrestricted_daemon_token() {
    let daemon = TestDaemon::start("m1603-doctor-auth");
    let client = daemon.client();
    let url = daemon.url("/doctor");
    let absent = client
        .get(&url)
        .send()
        .expect("unauthenticated GET /doctor");
    assert_eq!(absent.status(), StatusCode::UNAUTHORIZED);

    fs::write(
        daemon.dir.join("daemon_tokens.toml"),
        "[[tokens]]\ntoken = \"m1603-scoped-token\"\n[tokens.scope]\nallowed_hosts = [\"local\"]\n",
    )
    .expect("seed restricted token");
    let scoped = client
        .get(&url)
        .bearer_auth("m1603-scoped-token")
        .send()
        .expect("scoped GET /doctor");
    assert_eq!(scoped.status(), StatusCode::FORBIDDEN);
    assert!(scoped.text().unwrap().contains("unrestricted admin token"));
}
