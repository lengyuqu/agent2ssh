#![cfg(feature = "daemon")]

mod common;

use common::daemon::TestDaemon;
use reqwest::blocking::Response;
use reqwest::StatusCode;
use serde_json::{json, Value};

#[test]
fn credential_routes_enforce_admin_and_serialize_explicit_setup() {
    // The test binary contains only this test. Set the environment before the
    // fixture daemon is spawned so no caller can reach a live OS credential
    // item. DPAPI writes its wrap inside the fixture config directory.
    let home = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let bin = home.path().join("bin");
        std::fs::create_dir(&bin).unwrap();
        for name in ["security", "secret-tool"] {
            let stub = bin.join(name);
            std::fs::write(&stub, "#!/bin/sh\nexit 1\n").unwrap();
            std::fs::set_permissions(stub, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let path = std::env::var_os("PATH").unwrap_or_default();
        std::env::set_var(
            "PATH",
            std::env::join_paths(std::iter::once(bin).chain(std::env::split_paths(&path))).unwrap(),
        );
    }
    std::env::set_var("HOME", home.path());
    std::env::set_var("AGENT2SSH_AUTO_UNLOCK", "0");
    std::env::remove_var("AGENT2SSH_MASTER_PASSWORD");
    std::env::remove_var("AGENT2SSH_SECRETS_BACKEND");
    let fixture = TestDaemon::start("credentials");
    std::fs::write(
        fixture.dir.join("daemon_tokens.toml"),
        r#"
[[tokens]]
name = "credential-test"
token = "test-scoped"

[tokens.scope]
allowed_hosts = ["*"]
allowed_commands = ["*"]
"#,
    )
    .unwrap();
    let client = fixture.client();
    let status = |token| {
        let request = client.get(fixture.url("/secrets/status"));
        match token {
            Some(token) => request.bearer_auth(token),
            None => request,
        }
        .send()
        .unwrap()
    };
    let post = |token, intent| {
        let request = client.post(fixture.url("/secrets/unlock"));
        match token {
            Some(token) => request.bearer_auth(token),
            None => request,
        }
        .json(&json!({"intent": intent, "password": "synthetic-test-password"}))
        .send()
        .unwrap()
    };
    let read = |response: Response, code| {
        assert_eq!(response.status(), code);
        response.json::<Value>().unwrap()
    };

    for (token, code) in [
        (None, StatusCode::UNAUTHORIZED),
        (Some("test-scoped"), StatusCode::FORBIDDEN),
    ] {
        let status_error = read(status(token), code);
        let unlock_error = read(post(token, "initialize"), code);
        assert_eq!(status_error["error"], unlock_error["error"]);
        if code == StatusCode::FORBIDDEN {
            assert!(unlock_error["error"]
                .as_str()
                .unwrap()
                .contains("unrestricted admin token"));
        }
    }
    let token = Some(fixture.token.as_str());
    let absent = read(status(token), StatusCode::OK);
    assert_eq!(absent, json!({"initialized": false, "unlocked": false}));
    let wrong_intent = read(post(token, "unlock"), StatusCode::CONFLICT);
    assert_eq!(
        wrong_intent["error"],
        "the credential store has not been initialized"
    );
    let store = fixture.dir.join("secrets.enc");
    assert!(!store.exists());

    let mut responses = std::thread::scope(|scope| {
        let a = scope.spawn(|| post(token, "initialize"));
        let b = scope.spawn(|| post(token, "initialize"));
        [a.join().unwrap(), b.join().unwrap()]
    });
    responses.sort_by_key(Response::status);
    let [success, conflict] = responses;
    let initialized = read(success, StatusCode::OK);
    assert_eq!(initialized, json!({"initialized": true, "unlocked": true}));
    let conflict = read(conflict, StatusCode::CONFLICT);
    assert_eq!(
        conflict["error"],
        "the credential store is already initialized"
    );
    let sealed = std::fs::read(&store).unwrap();
    assert!(!sealed.is_empty());
    assert_eq!(read(status(token), StatusCode::OK), initialized);
    assert_eq!(read(post(token, "unlock"), StatusCode::OK), initialized);
    assert_eq!(std::fs::read(store).unwrap(), sealed);
}
