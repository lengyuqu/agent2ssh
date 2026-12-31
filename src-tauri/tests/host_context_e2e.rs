#![cfg(feature = "daemon")]
//! Real loopback daemon. Host visibility precedes summaries, search and receipt lookup.
#[path = "common/daemon.rs"]
#[allow(dead_code)]
mod fixture;

use fixture::TestDaemon;
use serde_json::{json, Value};
use std::fs;

const INSTANCE: &str = "X-Agent2SSH-Workflow-Instance";
const LIMITED: &str = "fixture-blue-client";
const READER: &str = "fixture-read-only-client";

fn start() -> TestDaemon {
    TestDaemon::start_configured("context", None, true, |cmd, dir| {
        cmd.env("AGENT2SSH_AUTO_UNLOCK", "0")
            .env_remove("AGENT2SSH_MASTER_PASSWORD");
        fs::write(
            dir.join("daemon_tokens.toml"),
            format!(
                r#"
[[tokens]]
token = "{LIMITED}"
[tokens.scope]
allowed_tags = ["blue"]
[[tokens]]
token = "{READER}"
[tokens.scope]
allowed_hosts = ["blue"]
allowed_commands = ["host-context host_info", "host-context summaries"]
"#
            ),
        )
        .unwrap();
        let hosts: Vec<_> = [
            ("blue", "blue", true),
            ("red", "red", true),
            ("private", "blue", false),
        ]
        .into_iter()
        .map(|(name, tag, allowed)| {
            json!({
                "name":name, "user":name, "host":"192.0.2.9","tags":[tag],"ai_allowed":allowed
            })
        })
        .collect();
        fs::write(dir.join("hosts.json"), json!({"hosts":hosts}).to_string()).unwrap();
    })
}

fn call(
    d: &TestDaemon,
    token: &str,
    path: &str,
    body: Value,
    instance: Option<&str>,
    status: u16,
) -> Value {
    let mut req = d.client().post(d.url(path)).bearer_auth(token).json(&body);
    if let Some(id) = instance {
        req = req.header(INSTANCE, id);
    }
    let response = req.send().unwrap();
    let code = response.status().as_u16();
    let result: Value = response.json().unwrap();
    assert_eq!(code, status, "{path} {result}");
    result
}

#[test]
fn visibility_is_filtered_before_metadata_and_receipt_lookup() {
    let d = start();
    let send = |token: &str, path: &str, body, status| call(&d, token, path, body, None, status);
    let aliases = json!({"hosts":["blue","red","private","missing","blue"]});
    for token in [LIMITED, READER] {
        let summary = send(token, "/host-context/summaries", aliases.clone(), 200);
        assert_eq!(summary["hosts"].as_array().unwrap().len(), 1);
        assert_eq!(summary["hosts"][0]["host"], "blue");
        for name in ["red", "private", "missing"] {
            assert_eq!(
                send(token, "/host-context/get", json!({"host":name}), 404),
                json!({"error":{"code":"not_found"}})
            );
        }
    }
    let info = send(READER, "/host-context/get", json!({"host":"blue"}), 200);
    let patch = json!({"host":"blue","binding":info["binding"],"expected_revision":info["profile"]["revision"],
        "patch":{"su":"available"},"request_id":"patch-1"});
    assert_eq!(
        send(READER, "/host-context/patch", patch.clone(), 404)["error"]["code"],
        "not_found"
    );
    let written = send(LIMITED, "/host-context/patch", patch.clone(), 200);
    assert_eq!(written["profile"]["su"], "available");
    let query = json!({"host":"blue","operation":"profile_patch","request_id":"patch-1"});
    let lookup = "/host-context/receipts/lookup";
    assert_eq!(
        send(LIMITED, lookup, query.clone(), 200),
        written["receipt"]
    );
    assert_eq!(
        send(&d.token, lookup, query, 409)["error"]["code"],
        "result_unknown"
    );
    let mut invalid = patch;
    invalid["patch"]["source"] = json!("forbidden");
    assert_eq!(
        send(LIMITED, "/host-context/patch", invalid, 422)["error"]["code"],
        "invalid_request"
    );
    let other = send(&d.token, "/host-context/get", json!({"host":"red"}), 200);
    let binding = &other["binding"];
    let write = json!({"action":"create","host":"red","binding":binding,"scope":"connection","request_id":"red-1","title":"fixture","body":"private fixture text"});
    let receipt = send(&d.token, "/host-context/memory/write", write, 200);
    for (route, body) in [
        (
            "memory/search",
            json!({"host":"red","binding":binding,"scope":"connection","query":"fixture"}),
        ),
        (
            "memory/read",
            json!({"host":"red","binding":binding,"scope":"connection","entry_id":receipt["entry_id"]}),
        ),
        (
            "memory/history",
            json!({"host":"red","binding":binding,"scope":"connection","entry_id":receipt["entry_id"]}),
        ),
        (
            "receipts/lookup",
            json!({"host":"red","operation":"memory_write","request_id":"red-1"}),
        ),
    ] {
        assert_eq!(
            send(LIMITED, &format!("/host-context/{route}"), body, 404),
            json!({"error":{"code":"not_found"}})
        );
    }
}

#[test]
fn pin_requires_bound_management_and_component_errors_stay_distinct() {
    let d = start();
    let health: Value = d
        .client()
        .get(d.url("/health"))
        .send()
        .unwrap()
        .json()
        .unwrap();
    let instance = health["instance_id"].as_str().unwrap();
    let read = || {
        call(
            &d,
            LIMITED,
            "/host-context/get",
            json!({"host":"blue"}),
            None,
            200,
        )
    };
    let info = read();
    assert_eq!(info["memory"]["count"], 0);
    let receipt = call(
        &d,
        LIMITED,
        "/host-context/memory/write",
        json!({
        "host":"blue","binding":info["binding"],"scope":"connection","action":"create",
        "request_id":"test","title":"fixture","body":"visible"}),
        None,
        200,
    );
    let pin = json!({"host":"blue","binding":info["binding"],"entry_id":receipt["entry_id"],
        "expected_revision":receipt["revision"],"request_id":"pin","pinned":true});
    let route = "/desktop/host-context/memory/pin";
    assert_eq!(
        call(&d, LIMITED, route, pin.clone(), Some(instance), 403)["error"]["code"],
        "forbidden"
    );
    for stale in [None, Some("00000000-0000-4000-8000-000000000000")] {
        assert_eq!(
            call(&d, &d.token, route, pin.clone(), stale, 409)["error"]["code"],
            "binding_conflict"
        );
    }
    call(&d, &d.token, route, pin, Some(instance), 200);
    fs::write(d.dir.join("host_context/profiles.json"), b"{").unwrap();
    let partial = read();
    assert_eq!(partial["profile_error"]["code"], "data_unavailable");
    assert!(partial.get("profile").is_none());
    assert_eq!(partial["memory"]["count"], 1);
    fs::write(d.dir.join("host_context/memory-v1.json"), b"{").unwrap();
    assert_eq!(read()["memory_error"]["code"], "data_unavailable");
}
