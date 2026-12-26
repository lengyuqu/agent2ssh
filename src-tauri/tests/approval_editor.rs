#![cfg(feature = "daemon")]

mod common;

use common::daemon::TestDaemon;
use serde_json::{json, Value};
use std::fs;

const EDITOR: &str = "/approval/policies/editor";

fn call(daemon: &TestDaemon, method: &str, path: &str, body: Value, status: u16) -> Value {
    let mut req = daemon
        .client()
        .request(method.parse().unwrap(), daemon.url(path))
        .bearer_auth(&daemon.token);
    if !body.is_null() {
        req = req.json(&body);
    }
    let response = req.send().unwrap();
    let actual = response.status().as_u16();
    let value: Value = response.json().unwrap();
    assert_eq!(actual, status, "{method} {path}: {value}");
    value
}

#[test]
fn editor_round_trips_all_policy_sources_without_overwriting_unknown_fields() {
    let daemon = TestDaemon::start("editor");
    for name in ["approval_policies.toml", "policy.json", "policy.toml"] {
        let path = daemon.dir.join(name);
        let file=match name {
            "policy.json" => r#"{"future":null,"approval":{"comment":"keep","policies":[{"name":"A","future":{"flag":1}},{"name":"B"}]}}"#,
            "policy.toml" => "future = true\n[approval]\ncomment = 'keep'\n[[approval.policies]]\nname = 'A'\nfuture = {flag=1}\n[[approval.policies]]\nname = 'B'\n",
            _ => "mode = 'ask'\ncomment = 'keep'\n[[policies]]\nname = 'A'\nfuture = {flag=1}\n[[policies]]\nname = 'B'\n",
        };
        fs::write(&path, file).unwrap();
        let mut doc = call(&daemon, "GET", EDITOR, Value::Null, 200);
        assert_eq!(doc["source"], name);
        assert!(doc["rules"][0]["policy"].get("future").is_none());
        let original = doc.clone();
        doc["rules"][0]["policy"]["name"] = json!("renamed");
        doc["rules"][0]["enabled"] = json!(false);
        doc["rules"].as_array_mut().unwrap().reverse();
        let mut saved = call(&daemon, "PUT", EDITOR, doc, 200);
        assert_eq!(saved["rules"][1]["enabled"], false);
        assert_eq!(saved["rules"][1]["origin"], 1);
        let active = call(&daemon, "GET", "/approval/policies", Value::Null, 200);
        assert_eq!(active.as_array().unwrap().len(), 1);
        assert_eq!(active[0]["name"], "B");
        let bytes = fs::read(&path).unwrap();
        call(&daemon, "PUT", EDITOR, original, 409);
        assert_eq!(fs::read(&path).unwrap(), bytes);
        saved["rules"][1]["enabled"] = json!(true);
        call(&daemon, "PUT", EDITOR, saved, 200);
        let contents = fs::read_to_string(&path).unwrap();
        let doc: Value = if name.ends_with(".toml") {
            serde_json::to_value(contents.parse::<toml::Table>().unwrap()).unwrap()
        } else {
            serde_json::from_str(&contents).unwrap()
        };
        let section = doc.get("approval").unwrap_or(&doc);
        assert_eq!(section["comment"], "keep");
        assert_eq!(section["policies"][1]["future"]["flag"], 1);
        assert_eq!(section["policies"][1]["name"], "renamed");
        if name == "policy.json" {
            assert!(doc.get("future").unwrap().is_null());
        }
    }
}

#[test]
fn preview_observes_first_match_and_never_submits_or_saves() {
    let daemon = TestDaemon::start("dry");
    let dir = &daemon.dir;
    let marker = dir.join("executed");
    let mut input = json!({"host":"local","command":format!("echo test > {}",marker.display()),
        "rules":[{"enabled":true,"policy":{"name":"special","hosts":["LOCAL"],"command_pattern":"echo *","requires_approval":false}},
                 {"enabled":true,"policy":{"name":"fallback","ttl_secs":37}}]});
    let preview = |body: Value| call(&daemon, "POST", "/approval/policies/preview", body, 200);
    let answer = preview(input.clone());
    assert_eq!(answer["matched_policy"], "special");
    assert_eq!(answer["policy_requires_approval"], false);
    input["rules"][0]["enabled"] = json!(false);
    let answer = preview(input.clone());
    assert_eq!(answer["matched_index"], 1);
    assert_eq!(answer["matched_policy"], "fallback");
    assert_eq!(answer["ttl_secs"], 37);
    assert_eq!(answer["requires_approval"], true);
    assert!(!marker.exists());
    assert!(!dir.join("approval_policies.toml").exists());
    assert_eq!(
        call(&daemon, "GET", "/approvals", Value::Null, 200),
        json!([])
    );
    let doc = call(&daemon, "GET", EDITOR, Value::Null, 200);
    input["revision"] = doc["revision"].clone();
    call(&daemon, "PUT", EDITOR, input.clone(), 200);
    let active = call(
        &daemon,
        "POST",
        "/approval/check",
        json!({"host":"local","command":"echo test"}),
        200,
    );
    assert_eq!(active["matched_policy"], "fallback");
    let before = fs::read(dir.join("approval_policies.toml")).unwrap();
    input["rules"][0]["policy"]["name"] = json!(" ");
    call(&daemon, "PUT", EDITOR, input, 400);
    assert_eq!(
        before,
        fs::read(dir.join("approval_policies.toml")).unwrap()
    );
}

#[test]
fn preview_and_save_refuse_a_confirmation_from_a_different_daemon() {
    let daemon = TestDaemon::start("instance");
    let doc = call(&daemon, "GET", EDITOR, Value::Null, 200);
    let previous_instance = "fbbf5620-8761-4bf2-8a19-3f6a86e4cdde";
    for (method, path, body) in [
        ("PUT", EDITOR, doc),
        (
            "POST",
            "/approval/policies/preview",
            json!({"host": "local", "command": "echo fixture", "rules": []}),
        ),
    ] {
        let response = daemon
            .client()
            .request(method.parse().unwrap(), daemon.url(path))
            .bearer_auth(&daemon.token)
            .header("X-Agent2SSH-Approval-Instance", previous_instance)
            .json(&body)
            .send()
            .unwrap();
        assert_eq!(response.status().as_u16(), 409);
        let payload: Value = response.json().unwrap();
        assert_eq!(payload["code"], "approval_instance_changed");
    }
    assert!(!daemon.dir.join("approval_policies.toml").exists());
}
