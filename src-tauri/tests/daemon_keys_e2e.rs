#![cfg(feature = "daemon")]

#[allow(dead_code)]
#[path = "common/daemon.rs"]
mod fixture;

use fixture::TestDaemon;
use reqwest::blocking::Response;
use serde_json::{json, Value};
use std::fs;
use std::sync::Barrier;

fn request(
    daemon: &TestDaemon,
    method: &str,
    path: &str,
    token: Option<&str>,
    body: Value,
) -> Response {
    let mut request = daemon
        .client()
        .request(method.parse().unwrap(), daemon.url(path));
    if let Some(token) = token {
        request = request.bearer_auth(token);
    }
    if !body.is_null() {
        request = request.json(&body);
    }
    request.send().unwrap()
}

fn admin(daemon: &TestDaemon, method: &str, path: &str, body: Value) -> Response {
    request(daemon, method, path, Some(&daemon.token), body)
}

fn response(reply: Response, status: u16) -> Value {
    assert_eq!(reply.status().as_u16(), status);
    reply.json().unwrap()
}

#[test]
fn managed_inventory_uses_public_metadata_and_never_overwrites_a_destination() {
    let daemon = TestDaemon::start("managed-keys");
    assert_eq!(
        response(admin(&daemon, "GET", "/keys", Value::Null), 200),
        json!([])
    );
    assert_eq!(
        response(
            admin(&daemon, "GET", "/keys/default-algorithm", Value::Null),
            200
        ),
        json!({"algorithm": agent2ssh::keys::KeyAlgorithm::default_for_build()})
    );

    let name = "公钥夹具 key.v1";
    let generate = || {
        admin(
            &daemon,
            "POST",
            "/keys/generate",
            json!({"name":name,"comment":"test fixture"}),
        )
    };
    let start = Barrier::new(2);
    std::thread::scope(|threads| {
        let send = || {
            start.wait();
            generate()
        };
        let first = threads.spawn(send);
        let second = threads.spawn(send);
        let mut replies = [first.join().unwrap(), second.join().unwrap()];
        replies.sort_by_key(|reply| reply.status());
        let [winner, loser] = replies;
        let key = response(winner, 200);
        assert_eq!(key["name"], name);
        assert_eq!(key["key_type"], "ed25519");
        assert!(key["public_key"]
            .as_str()
            .unwrap()
            .ends_with(" test fixture"));
        assert!(response(loser, 409)["error"]
            .as_str()
            .unwrap()
            .contains("already exists"));
    });

    let keys = daemon.dir.join("keys");
    let key = keys.join(name);
    let key_public = keys.join(format!("{name}.pub"));
    let original = fs::read(&key).unwrap();
    let original_public = fs::read(&key_public).unwrap();
    let copy = json!({"source_path":key,"name":name});
    assert!(
        response(admin(&daemon, "POST", "/keys/import", copy), 409)["error"]
            .as_str()
            .unwrap()
            .contains("already exists")
    );
    assert!(original == fs::read(&key).unwrap());
    assert!(original_public == fs::read(&key_public).unwrap());

    let orphan = keys.join("orphan.pub");
    fs::write(&orphan, "existing companion").unwrap();
    assert!(response(
        admin(&daemon, "POST", "/keys/generate", json!({"name":"orphan"})),
        409
    )["error"]
        .as_str()
        .unwrap()
        .contains("already exists"));
    assert!(!keys.join("orphan").exists());
    assert_eq!(fs::read_to_string(orphan).unwrap(), "existing companion");

    let invalid_name = response(
        admin(
            &daemon,
            "POST",
            "/keys/import",
            json!({"source_path":key,"name":"alternate.PUB"}),
        ),
        400,
    );
    assert!(invalid_name["error"].as_str().unwrap().contains(".pub"));

    let source = daemon.dir.join("incoming");
    fs::copy(&key, &source).unwrap();
    fs::copy(&key, daemon.dir.join("incoming.pub")).unwrap();
    let import = response(
        admin(
            &daemon,
            "POST",
            "/keys/import",
            json!({"source_path":source}),
        ),
        200,
    );
    assert_eq!(import["public_key"], "");
    assert!(!keys.join("incoming.pub").exists());
    assert!(original == fs::read(&source).unwrap());
    assert!(original == fs::read(daemon.dir.join("incoming.pub")).unwrap());
    fs::copy(&key, &key_public).unwrap();
    let inventory = response(admin(&daemon, "GET", "/keys", Value::Null), 200);
    assert!(inventory
        .as_array()
        .unwrap()
        .iter()
        .all(|entry| entry["public_key"] == ""));
    assert!(inventory
        .as_array()
        .unwrap()
        .iter()
        .all(|entry| entry.get("private_key").is_none()));
}

#[test]
fn key_and_cache_management_require_admin_and_cache_writes_expose_no_secrets() {
    let daemon = TestDaemon::start("key-admin");
    let scoped = "key-management-observer";
    fs::write(daemon.dir.join("daemon_tokens.toml"),
        format!("[[tokens]]\ntoken = \"{scoped}\"\n[tokens.scope]\nallowed_hosts = [\"cache-target\"]\n")).unwrap();

    let secret = "m4-isolated-cache-canary";
    let alias = "/passphrase-cache/cache%2Ftarget%20%2B";
    let target_body =
        json!({"host":{"name":"cache/target +","host":"127.0.0.1"},"intent":"create"});
    response(admin(&daemon, "PUT", "/hosts", target_body), 200);
    let hosts = daemon.dir.join("hosts.json");
    let before = fs::read(&hosts).unwrap();
    for (method, path, body) in [
        ("GET", "/keys", Value::Null),
        ("GET", "/keys/default-algorithm", Value::Null),
        ("POST", "/keys/generate", json!({"name":"scoped"})),
        ("POST", "/keys/import", json!({"source_path":"/nowhere"})),
        ("PUT", alias, json!({"passphrase":secret})),
        ("DELETE", alias, Value::Null),
        ("DELETE", "/passphrase-cache", Value::Null),
    ] {
        assert_eq!(
            request(&daemon, method, path, None, body.clone())
                .status()
                .as_u16(),
            401
        );
        let denied = response(request(&daemon, method, path, Some(scoped), body), 403);
        assert!(denied["error"]
            .as_str()
            .unwrap()
            .contains("unrestricted admin token"));
        assert!(!denied.to_string().contains(secret));
    }
    assert_eq!(
        response(admin(&daemon, "GET", "/keys", Value::Null), 200),
        json!([])
    );
    let missing = response(
        admin(
            &daemon,
            "PUT",
            "/passphrase-cache/missing",
            json!({"passphrase":secret}),
        ),
        404,
    );
    assert!(missing["error"]
        .as_str()
        .unwrap()
        .contains("unknown host profile"));
    let empty = response(admin(&daemon, "PUT", alias, json!({"passphrase":""})), 400);
    assert!(empty["error"]
        .as_str()
        .unwrap()
        .contains("must not be empty"));
    let malformed = response(admin(&daemon, "PUT", alias, json!({secret: secret})), 400);
    assert!(!malformed.to_string().contains(secret));
    for (method, path, body) in [
        ("PUT", alias, json!({"passphrase":secret})),
        ("DELETE", alias, Value::Null),
        ("DELETE", "/passphrase-cache", Value::Null),
    ] {
        assert_eq!(
            response(admin(&daemon, method, path, body), 200),
            json!({"ok":true})
        );
    }
    assert_eq!(fs::read(hosts).unwrap(), before);
    assert!(!daemon.dir.join("secrets.enc").exists());
    let log = fs::read_to_string(daemon.dir.join("app.log")).unwrap();
    assert!(!log.contains(secret));
    for message in [
        "SSH key passphrase remembered for daemon",
        "SSH key passphrase removed from daemon cache",
        "daemon SSH key passphrase cache cleared",
    ] {
        assert!(log.contains(message));
    }
}
