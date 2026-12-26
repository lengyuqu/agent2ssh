#![cfg(feature = "daemon")]

mod common;
use common::daemon::TestDaemon;
use serde_json::{json, Value};

#[test]
fn stop_is_opt_in_and_the_original_batch_receipt_keeps_skipped_items_distinct() {
    let server = TestDaemon::start("stop");
    let call = |body: &Value| {
        server
            .client()
            .post(server.url("/sftp/batch"))
            .bearer_auth(&server.token)
            .json(body)
            .send()
            .unwrap()
    };
    let mut request = json!({"batch_id":uuid::Uuid::new_v4(),"host":"unused","stop_on_error":true,
                           "items":[{"id":"first","operation":"unknown"},{"id":"next","operation":"unknown"}]});
    let stopped: Value = call(&request).error_for_status().unwrap().json().unwrap();
    assert_eq!(stopped["finished"], true);
    assert_eq!(stopped["total"], 2);
    assert_eq!(stopped["completed"], 1);
    assert_eq!(stopped["failed"], 1);
    assert_eq!(stopped["skipped"], 1);
    assert_eq!(stopped["results"][0]["id"], "first");
    assert_eq!(stopped["results"][0]["error"]["code"], "invalid_arguments");
    let status = server
        .client()
        .get(server.url(&format!(
            "/sftp/batch/{}",
            stopped["batch_id"].as_str().unwrap()
        )))
        .bearer_auth(&server.token)
        .send()
        .unwrap()
        .error_for_status()
        .unwrap()
        .json::<Value>()
        .unwrap();
    assert_eq!(status, stopped);
    request.as_object_mut().unwrap().remove("stop_on_error");
    assert_eq!(call(&request).status(), 409);
    request["batch_id"] = json!(uuid::Uuid::new_v4());
    let legacy: Value = call(&request).error_for_status().unwrap().json().unwrap();
    assert_eq!(legacy["completed"], 2);
    assert_eq!(legacy["failed"], 2);
    assert_eq!(legacy["skipped"], 0);
}

#[test]
fn a_bound_structural_item_rechecks_the_route_after_approval() {
    let server = TestDaemon::start("bound-route");
    let fixture_host = json!({"name":"fixture", "host":"127.0.0.1", "port":43127});
    let write_host = |host: &Value| {
        let hosts = json!({"schema_version":1,"hosts":[host]});
        std::fs::write(server.dir.join("hosts.json"), hosts.to_string()).unwrap();
    };
    write_host(&fixture_host);
    std::fs::write(
        server.dir.join("approval_policies.toml"),
        r#"
[[policies]]
name = "Approve the bound mkdir"
hosts = ["fixture"]
command_pattern = "*route-change-probe*"
requires_approval = true
ttl_secs = 30
"#,
    )
    .unwrap();

    let health: Value = server
        .client()
        .get(server.url("/health"))
        .send()
        .unwrap()
        .json()
        .unwrap();
    assert!(health["capabilities"]
        .as_array()
        .unwrap()
        .contains(&json!("sftp.batch.bound_route")));
    let batch_url = server.url("/sftp/batch");
    let token = server.token.clone();
    let client = server.client();
    let mut changed_host = fixture_host.clone();
    changed_host["port"] = json!(43128);
    let request = |route: &Value| {
        json!({
            "batch_id":uuid::Uuid::new_v4(),"host":"fixture","stop_on_error":true,
            "items":[{"operation":"mkdir","path":"/tmp/route-change-probe",
                      "expected_route":{"profiles":[route],"proxies":[]}},
                     {"operation":"stat","path":"/tmp"}]
        })
    };

    let before: Value = client
        .post(&batch_url)
        .bearer_auth(&token)
        .json(&request(&changed_host))
        .send()
        .unwrap()
        .error_for_status()
        .unwrap()
        .json()
        .unwrap();
    assert_eq!(before["results"][0]["error"]["code"], "route_changed");
    assert_eq!(before["skipped"], 1);

    let pending = request(&fixture_host);
    let worker = std::thread::spawn(move || {
        client
            .post(batch_url)
            .bearer_auth(token)
            .json(&pending)
            .send()
            .unwrap()
            .error_for_status()
            .unwrap()
            .json::<Value>()
            .unwrap()
    });
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(12);
    let approval_id = loop {
        let cards: Vec<Value> = server
            .client()
            .get(server.url("/approvals"))
            .bearer_auth(&server.token)
            .send()
            .unwrap()
            .json()
            .unwrap();
        if let Some(card) = cards.iter().find(|card| {
            card["command"]
                .as_str()
                .is_some_and(|command| command.contains("route-change-probe"))
        }) {
            break card["id"].as_str().unwrap().to_owned();
        }
        assert!(
            std::time::Instant::now() < deadline,
            "expected approval card"
        );
        std::thread::sleep(std::time::Duration::from_millis(50));
    };

    write_host(&changed_host);
    server
        .client()
        .post(server.url(&format!("/approvals/{approval_id}/approve")))
        .bearer_auth(&server.token)
        .send()
        .unwrap()
        .error_for_status()
        .unwrap();
    let after = worker.join().unwrap();
    assert_eq!(after["results"][0]["status"], 409, "{after}");
    assert_eq!(after["results"][0]["error"]["code"], "route_changed");
    assert_eq!(after["skipped"], 1);
}
