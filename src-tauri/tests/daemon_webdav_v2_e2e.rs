#![cfg(feature = "daemon")]

#[allow(dead_code)]
#[path = "common/daemon.rs"]
mod daemon;

use daemon::{free_loopback_addr, TestDaemon};
use reqwest::{blocking::Response, Method};
use serde_json::{json, Value};
use std::{fs, net::TcpListener, process::Command};
use uuid::Uuid;

const INSTANCE: &str = "x-agent2ssh-workflow-instance";
const SCOPED_TOKEN: &str = "wdv14-synthetic-scoped-token";
const SYNC_PASSWORD: &str = "wdv14-synthetic-sync-password";
const HTTP_PASSWORD: &str = "wdv14-synthetic-http-password";

fn start() -> TestDaemon {
    TestDaemon::start_configured("wdv14", None, false, |child, dir| {
        child
            .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
            .env("AGENT2SSH_AUTO_UNLOCK", "0")
            .env(
                "AGENT2SSH_MASTER_PASSWORD",
                "wdv14-synthetic-master-password",
            )
            .env_remove("AGENT2SSH_WEBDAV_URL");
        fs::write(
            dir.join("daemon_tokens.toml"),
            format!("[[tokens]]\ntoken = '{SCOPED_TOKEN}'\n[tokens.scope]\nallowed_hosts = ['elsewhere']\n"),
        ).unwrap();
    })
}

fn health(daemon: &TestDaemon) -> Value {
    daemon
        .client()
        .get(daemon.url("/health"))
        .send()
        .unwrap()
        .json()
        .unwrap()
}

fn call(
    daemon: &TestDaemon,
    method: Method,
    path: &str,
    token: &str,
    instance: Option<&str>,
    body: Option<Value>,
) -> Response {
    let mut request = daemon
        .client()
        .request(method, daemon.url(path))
        .bearer_auth(token);
    if let Some(instance) = instance {
        request = request.header(INSTANCE, instance);
    }
    if let Some(body) = body {
        request = request.json(&body);
    }
    request.send().unwrap()
}

fn expect(response: Response, status: u16, code: Option<&str>) -> Value {
    let actual = response.status().as_u16();
    let body = response.text().unwrap();
    assert_eq!(actual, status, "expected {code:?}, response: {body}");
    assert!(!body.contains(HTTP_PASSWORD));
    assert!(!body.contains(SYNC_PASSWORD));
    let body: Value = serde_json::from_str(&body).unwrap();
    if let Some(code) = code {
        assert_eq!(body["code"], code, "{body}");
    }
    body
}

fn config(url: &str, library: &str) -> Value {
    json!({
        "enabled": false, "url": url, "username": "synthetic-user",
        "remote_path": format!("dataset-v2/{library}/head.a2ssh-v2"),
        "password": HTTP_PASSWORD, "sync_password": SYNC_PASSWORD,
    })
}

#[test]
fn direct_routes_bind_the_instance_keep_legacy_config_and_redact_errors() {
    let daemon = start();
    let health = health(&daemon);
    let instance = health["instance_id"].as_str().unwrap();
    let capabilities = health["capabilities"].as_array().unwrap();
    assert!(capabilities.contains(&json!("webdav.dataset.v2")));
    assert!(capabilities.contains(&json!("webdav.host_context.v1")));
    let admin =
        |method, path, body| call(&daemon, method, path, &daemon.token, Some(instance), body);
    assert_eq!(
        call(
            &daemon,
            Method::GET,
            "/webdav/v2/status",
            "wrong",
            Some(instance),
            None
        )
        .status(),
        401
    );
    expect(
        call(
            &daemon,
            Method::GET,
            "/webdav/v2/status",
            &daemon.token,
            None,
            None,
        ),
        409,
        Some("remote_instance_changed"),
    );
    let operation = format!("/webdav/v2/operations/{}", Uuid::new_v4());
    for (method, path, body) in [
        (Method::GET, "/webdav/v2/config", None),
        (Method::GET, "/webdav/v2/backups", None),
        (Method::GET, "/webdav/v2/local-backups", None),
        (Method::PUT, "/webdav/v2/local-backups", Some(json!({}))),
        (Method::POST, "/webdav/v2/undo", Some(json!({}))),
        (Method::PUT, "/webdav/v2/config", Some(json!({}))),
        (Method::POST, "/webdav/v2/plan", Some(json!({}))),
        (Method::POST, "/webdav/v2/apply", Some(json!({}))),
        (Method::POST, "/webdav/v2/download", Some(json!({}))),
        (Method::POST, "/webdav/v2/rotate", Some(json!({}))),
        (Method::GET, "/webdav/v2/status", None),
        (Method::GET, &operation, None),
    ] {
        expect(
            call(&daemon, method, path, SCOPED_TOKEN, Some(instance), body),
            403,
            Some("access_denied"),
        );
    }
    assert_eq!(
        expect(admin(Method::GET, "/webdav/v2/status", None), 200, None)["state"],
        "unconfigured"
    );
    let old = expect(
        call(
            &daemon,
            Method::GET,
            "/webdav/config",
            &daemon.token,
            None,
            None,
        ),
        200,
        None,
    );
    let dav = TcpListener::bind("127.0.0.1:0").unwrap();
    dav.set_nonblocking(true).unwrap();
    let url = format!("http://{}/", dav.local_addr().unwrap());
    let mut invalid = config(&url, "local-lib");
    invalid["sync_password"] = json!({SYNC_PASSWORD: HTTP_PASSWORD});
    expect(
        admin(Method::PUT, "/webdav/v2/config", Some(invalid)),
        422,
        None,
    );
    let saved = expect(
        admin(
            Method::PUT,
            "/webdav/v2/config",
            Some(config(&url, "local-lib")),
        ),
        200,
        None,
    );
    assert_eq!(saved["expected_target"]["service_id"], "local");
    assert_eq!(saved["expected_target"]["service_instance_id"], instance);
    assert_eq!(saved["password_configured"], true);
    assert_eq!(saved["sync_password_configured"], true);
    assert_eq!(
        expect(admin(Method::GET, "/webdav/v2/config", None), 200, None),
        saved
    );
    let current_old = expect(
        call(
            &daemon,
            Method::GET,
            "/webdav/config",
            &daemon.token,
            None,
            None,
        ),
        200,
        None,
    );
    assert_eq!(current_old, old);
    let target = &saved["expected_target"];
    expect(
        admin(
            Method::POST,
            "/webdav/v2/rotate",
            Some(json!({
                "expected_target": target, "operation_id": Uuid::new_v4(),
                "new_sync_password": {"invalid": SYNC_PASSWORD},
            })),
        ),
        422,
        None,
    );
    expect(
        admin(
            Method::POST,
            "/webdav/v2/plan",
            Some(json!({
                "operation": "sync", "expected_target":target, "scope":["connection"],
            })),
        ),
        412,
        Some("unsupported"),
    );
    expect(
        admin(
            Method::POST,
            "/webdav/v2/download",
            Some(json!({
                "expected_target": target, "backup_id": Uuid::new_v4(),
            })),
        ),
        409,
        Some("target_changed"),
    );
    expect(
        admin(Method::GET, &operation, None),
        404,
        Some("operation_not_found"),
    );
    expect(
        admin(
            Method::POST,
            "/webdav/v2/apply",
            Some(json!({
                "plan_id": Uuid::new_v4(), "operation_id": Uuid::new_v4(), "confirmed_scope":["connection"], "decisions":[],
            })),
        ),
        409,
        Some("plan_stale"),
    );

    // A V1 client can still update its own settings. An overlapping target
    // is refused before the desktop upload opens a WebDAV connection.
    let legacy = expect(
        call(
            &daemon,
            Method::PUT,
            "/webdav/config",
            &daemon.token,
            None,
            Some(json!({
                "enabled": true, "url": url, "remote_path": target["remote_path"],
                "sync_password": "wdv14-legacy-password",
            })),
        ),
        200,
        None,
    );
    assert_eq!(legacy["enabled"], true);
    let error = expect(
        call(
            &daemon,
            Method::POST,
            "/webdav/push",
            &daemon.token,
            None,
            None,
        ),
        502,
        Some("webdav_remote_error"),
    );
    assert!(error["error"].as_str().unwrap().contains("overlaps"));
    assert_eq!(
        dav.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );

    for entry in fs::read_dir(&daemon.dir).unwrap().flatten() {
        if entry.file_type().unwrap().is_file() {
            let bytes = fs::read(entry.path()).unwrap();
            let text = String::from_utf8_lossy(&bytes);
            assert!(
                !text.contains(SYNC_PASSWORD) && !text.contains(HTTP_PASSWORD),
                "plaintext in {:?}",
                entry.file_name()
            );
        }
    }
}

fn registry(broker: &TestDaemon, entries: &[(&str, &str, &str)]) -> String {
    let data = entries
        .iter()
        .map(|(alias, url, token)| {
            format!("[[remotes]]\nalias = '{alias}'\nurl = '{url}'\ntoken = '{token}'\n")
        })
        .collect::<String>();
    fs::write(broker.dir.join("remotes.toml"), data).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
        .env("AGENT2SSH_CONFIG_DIR", &broker.dir)
        .env("AGENT2SSH_SECRETS_BACKEND", "memory")
        .args(["daemon", "registry", "list"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let snapshot: Value = serde_json::from_slice(&output.stdout).unwrap();
    snapshot["snapshot"]["revision"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[test]
fn registered_routes_keep_the_peer_selected_and_require_peer_capability() {
    let broker = start();
    let peer = start();
    let instance = health(&peer)["instance_id"].as_str().unwrap().to_owned();
    let local_url = format!("http://{}/", free_loopback_addr());
    expect(
        call(
            &peer,
            Method::PUT,
            "/webdav/v2/config",
            &peer.token,
            Some(&instance),
            Some(config(&local_url, "peer-lib")),
        ),
        200,
        None,
    );
    let offline = format!("http://{}", free_loopback_addr());

    // Exercise the capability exchange of a V1 peer without needing an old
    // executable. Every other path will fail this fixture if the broker sends it.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let old = format!("http://{}", listener.local_addr().unwrap());
    let (done, stop) = tokio::sync::oneshot::channel::<()>();
    let old_peer = std::thread::spawn(move || {
        listener.set_nonblocking(true).unwrap();
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let app = axum::Router::new().route(
                    "/remote-workflow/access",
                    axum::routing::get(|| async { axum::Json(json!({"service_settings":true})) }),
                );
                axum::serve(tokio::net::TcpListener::from_std(listener).unwrap(), app)
                    .with_graceful_shutdown(async {
                        let _ = stop.await;
                    })
                    .await
                    .unwrap();
            });
    });
    let peer_url = peer.url("");
    let revision = registry(
        &broker,
        &[
            ("peer", &peer_url, &peer.token),
            ("scoped", &peer_url, SCOPED_TOKEN),
            ("offline", &offline, &peer.token),
            ("old", &old, "wdv14-old-fixture"),
        ],
    );
    let prefix =
        |alias: &str, id: &str| format!("/remote-workflow/{alias}/{revision}/{id}/webdav/v2");
    let proxy = |method, path: &str, body| call(&broker, method, path, &broker.token, None, body);
    let binding = expect(
        proxy(
            Method::POST,
            "/remote-workflow/bind",
            Some(json!({"alias":"peer", "registry":revision})),
        ),
        200,
        None,
    );
    assert_eq!(binding["webdav_dataset_v2"], true);
    let bound = prefix("peer", &instance);
    let view = expect(
        proxy(Method::GET, &format!("{bound}/config"), None),
        200,
        None,
    );
    assert_eq!(
        view["expected_target"]["remote_path"],
        "dataset-v2/peer-lib/head.a2ssh-v2"
    );
    expect(
        proxy(
            Method::PUT,
            &format!("{bound}/config"),
            Some(config(&local_url, "blocked")),
        ),
        403,
        Some("access_denied"),
    );
    expect(
        proxy(
            Method::POST,
            &format!("{bound}/rotate"),
            Some(json!({"new_sync_password": SYNC_PASSWORD})),
        ),
        403,
        Some("access_denied"),
    );
    let broker_instance = health(&broker)["instance_id"].as_str().unwrap().to_owned();
    for (alias, id, status, code) in [
        (
            "peer",
            Uuid::nil().to_string(),
            409,
            "remote_instance_changed",
        ),
        ("scoped", instance.clone(), 403, "remote_workflow_scoped"),
        ("offline", instance.clone(), 502, "remote_unavailable"),
        ("old", instance, 412, "unsupported"),
    ] {
        expect(
            proxy(Method::GET, &format!("{}/config", prefix(alias, &id)), None),
            status,
            Some(code),
        );
    }
    expect(
        call(
            &broker,
            Method::GET,
            "/webdav/v2/config",
            &broker.token,
            Some(&broker_instance),
            None,
        ),
        412,
        Some("unsupported"),
    );
    done.send(()).unwrap();
    old_peer.join().unwrap();
}
