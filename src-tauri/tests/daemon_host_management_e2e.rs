#![cfg(feature = "daemon")]

#[allow(dead_code)]
#[path = "common/daemon.rs"]
mod fixture;

use fixture::TestDaemon;
use reqwest::blocking::Response;
use serde_json::{json, Value};
use std::sync::Barrier;

fn request(daemon: &TestDaemon, method: &str, path: &str, body: Option<Value>) -> Response {
    let client = daemon.client();
    let mut request = client
        .request(method.parse().unwrap(), daemon.url(path))
        .bearer_auth(&daemon.token);
    if let Some(body) = body {
        request = request.json(&body);
    }
    request.send().unwrap()
}

fn success(response: Response) -> Value {
    assert_eq!(response.status(), 200, "{}", response.text().unwrap());
    response.json().unwrap()
}

fn rejected(response: Response, status: u16, reason: &str) {
    assert_eq!(
        response.status().as_u16(),
        status,
        "{}",
        response.text().unwrap()
    );
    let body: Value = response.json().unwrap();
    assert!(body["error"].as_str().unwrap().contains(reason), "{body}");
}

#[test]
fn explicit_intents_serialize_collisions_and_keep_old_post_upsert() {
    let daemon = TestDaemon::start("atomic-host-create");
    let write = json!({"intent":"create","host":{"name":"gateway","host":"127.0.0.1"}});
    let gate = Barrier::new(2);
    std::thread::scope(|threads| {
        let send = || {
            gate.wait();
            request(&daemon, "PUT", "/hosts", Some(write.clone()))
        };
        let first = threads.spawn(send);
        let second = threads.spawn(send);
        let mut replies = [first.join().unwrap(), second.join().unwrap()];
        replies.sort_by_key(|reply| reply.status());
        let [winner, loser] = replies;
        success(winner);
        rejected(loser, 409, "already exists");
    });
    let stored = daemon.dir.join("hosts.json");
    let original_bytes = std::fs::read(&stored).unwrap();
    for (body, message) in [
        (
            json!({"intent":"create","original_name":"gateway","host":write["host"]}),
            "create requires",
        ),
        (
            json!({"intent":"update","host":write["host"]}),
            "update requires",
        ),
        (
            json!({"intent":"create","host":{"name":"locked","host":"127.0.0.1","password":"synthetic"}}),
            "unlock",
        ),
    ] {
        let status = if message == "unlock" { 409 } else { 400 };
        rejected(
            request(&daemon, "PUT", "/hosts", Some(body)),
            status,
            message,
        );
        assert_eq!(std::fs::read(&stored).unwrap(), original_bytes);
    }

    let before = success(request(&daemon, "GET", "/hosts", None));
    assert_eq!(before.as_array().unwrap().len(), 1);
    success(request(
        &daemon,
        "POST",
        "/hosts",
        Some(json!({"name":"gateway","host":"localhost"})),
    ));
    let changed = success(request(&daemon, "GET", "/hosts", None));
    assert_eq!(changed[0]["host"], "localhost");
    rejected(
        request(
            &daemon,
            "PUT",
            "/hosts",
            Some(json!({
                "intent":"update","original_name":"gateway","expected":before[0],
                "host":{"name":"gateway","host":"127.0.0.1"}
            })),
        ),
        409,
        "changed since",
    );

    success(request(
        &daemon,
        "POST",
        "/hosts",
        Some(json!({
            "name":"dependent","host":"127.0.0.1","jump_host":"gateway"
        })),
    ));
    let rename = json!({
        "intent":"update","original_name":"gateway","expected":changed[0],
        "host":{"name":"a/b +#","host":"localhost"}
    });
    rejected(
        request(&daemon, "PUT", "/hosts", Some(rename.clone())),
        409,
        "dependent",
    );
    rejected(
        request(&daemon, "DELETE", "/hosts/gateway", None),
        409,
        "dependent",
    );
    success(request(&daemon, "DELETE", "/hosts/dependent", None));
    let renamed = success(request(&daemon, "PUT", "/hosts", Some(rename)));
    assert_eq!(renamed["name"], "a/b +#");
    success(request(&daemon, "DELETE", "/hosts/a%2Fb%20%2B%23", None));
    assert_eq!(success(request(&daemon, "GET", "/hosts", None)), json!([]));
}

#[test]
fn import_accepts_only_an_empty_body_or_an_object_and_keeps_existing_profiles() {
    let daemon = TestDaemon::start("host-import");
    let path = daemon.dir.join("client-config");
    std::fs::write(
        daemon.dir.join("jump.inc"),
        "Host via\n    HostName jump.example\n",
    )
    .unwrap();
    std::fs::write(&path, "Include jump.inc\nHost app\n    HostName imported.example\n    ProxyJump via\nHost *.example\n    HostName ignored.example\n").unwrap();
    let old = success(request(
        &daemon,
        "POST",
        "/hosts",
        Some(json!({"name":"via","host":"retained.example"})),
    ));
    let stored = daemon.dir.join("hosts.json");
    let original_bytes = std::fs::read(&stored).unwrap();
    for invalid in [
        "{",
        "null",
        "[null]",
        r#"{"path":8}"#,
        r#"{"paths":"not-path"}"#,
    ] {
        let reply = daemon
            .client()
            .post(daemon.url("/hosts/import"))
            .bearer_auth(&daemon.token)
            .body(invalid)
            .send()
            .unwrap();
        rejected(reply, 400, "JSON object");
        assert_eq!(std::fs::read(&stored).unwrap(), original_bytes);
    }
    let selected = json!({"path":path});
    let imported = success(request(
        &daemon,
        "POST",
        "/hosts/import",
        Some(selected.clone()),
    ));
    assert_eq!(imported.as_array().unwrap().len(), 1);
    assert_eq!(imported[0]["name"], "app");
    assert_eq!(imported[0]["jump_host"], "via");
    assert_eq!(
        success(request(&daemon, "POST", "/hosts/import", Some(selected))),
        json!([])
    );
    let hosts = success(request(&daemon, "GET", "/hosts", None));
    assert!(hosts.as_array().unwrap().contains(&old));
}
