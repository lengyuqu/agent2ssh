//! Real `agent2ssh-daemon` + real local OpenSSH SFTP tests for F27's route-bound
//! `/sftp/read` and `/sftp/write` contract.
//!
//! Opt-in via `AGENT2SSH_TEST_SSH_PORT` (same convention as `exec_fixture.rs`)
//! and wired into `scripts/e2e-container.sh` with `AGENT2SSH_TEST_REQUIRE_SSH=1`.
//! The tests spawn their own throwaway loopback `sshd` instances on high ports
//! (with `Subsystem sftp internal-sftp -d <root>`) so two instances can serve
//! the exact same relative path string with different bytes without chroot/root.

#![cfg(feature = "daemon")]

use base64::Engine;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::io::Read;
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

#[allow(dead_code)]
#[path = "common/daemon.rs"]
mod common_daemon;
use common_daemon::TestDaemon;

struct TargetEnv {
    user: String,
}

fn target_env() -> Option<TargetEnv> {
    if std::env::var("AGENT2SSH_TEST_SSH_PORT").is_err() {
        if std::env::var("AGENT2SSH_TEST_REQUIRE_SSH").as_deref() == Ok("1") {
            panic!("AGENT2SSH_TEST_REQUIRE_SSH=1 but AGENT2SSH_TEST_SSH_PORT is not set");
        }
        eprintln!(
            "skipping: set AGENT2SSH_TEST_SSH_PORT to run sftp_bound_route_e2e against real sshd"
        );
        return None;
    }
    // The port flag only opts into this suite. Its sshds run as the local
    // test process, while AGENT2SSH_TEST_SSH_USER names the container account.
    let identity = Command::new("id").arg("-un").output().expect("run id -un");
    assert!(identity.status.success(), "resolve local sshd fixture user");
    let user = String::from_utf8(identity.stdout)
        .expect("UTF-8 fixture username")
        .trim()
        .to_owned();
    assert!(!user.is_empty(), "missing local sshd fixture user");
    Some(TargetEnv { user })
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn unb64(text: &str) -> Vec<u8> {
    base64::engine::general_purpose::STANDARD
        .decode(text)
        .expect("valid base64")
}

struct SshdInstance {
    child: Child,
    root: PathBuf,
    served: PathBuf,
    port: u16,
    key_path: PathBuf,
}

impl Drop for SshdInstance {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

impl SshdInstance {
    fn start(user: &str, initial_files: &[(&str, &[u8], u32)]) -> Self {
        let root = PathBuf::from("/tmp").join(format!(
            "a2ssf-{}",
            uuid::Uuid::new_v4().simple().to_string().get(..8).unwrap()
        ));
        let served = root.join("served");
        std::fs::create_dir_all(&served).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&served, std::fs::Permissions::from_mode(0o755)).unwrap();
        }

        for (key_name, path) in [
            ("host", root.join("host_key")),
            ("client", root.join("client_key")),
        ] {
            let out = Command::new("/usr/bin/ssh-keygen")
                .args(["-q", "-t", "ed25519", "-N", "", "-f"])
                .arg(&path)
                .output()
                .unwrap_or_else(|_| {
                    Command::new("ssh-keygen")
                        .args(["-q", "-t", "ed25519", "-N", "", "-f"])
                        .arg(&path)
                        .output()
                        .expect("run ssh-keygen")
                });
            assert!(
                out.status.success(),
                "{key_name} keygen: {}",
                String::from_utf8_lossy(&out.stderr)
            );
        }
        let client_pub = std::fs::read_to_string(root.join("client_key.pub")).unwrap();
        std::fs::write(root.join("authorized_keys"), &client_pub).unwrap();

        for (name, content, mode) in initial_files {
            let file = served.join(name);
            std::fs::write(&file, content).unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&file, std::fs::Permissions::from_mode(*mode)).unwrap();
            }
        }

        let port = free_port();
        let config_path = root.join("sshd_config");
        let config = format!(
            "Port {port}\n\
             ListenAddress 127.0.0.1\n\
             HostKey {}\n\
             PidFile {}\n\
             AuthorizedKeysFile {}\n\
             StrictModes no\n\
             PasswordAuthentication no\n\
             KbdInteractiveAuthentication no\n\
             UsePAM no\n\
             PermitRootLogin yes\n\
             PermitUserRC no\n\
             AllowUsers {user}\n\
             AllowAgentForwarding no\n\
             AllowTcpForwarding no\n\
             X11Forwarding no\n\
             Subsystem sftp internal-sftp -d {}\n",
            root.join("host_key").display(),
            root.join("sshd.pid").display(),
            root.join("authorized_keys").display(),
            served.display(),
        );
        std::fs::write(&config_path, config).unwrap();

        let stderr = std::fs::File::create(root.join("sshd.log")).unwrap();
        let sshd_bin = if Path::new("/usr/sbin/sshd").exists() {
            "/usr/sbin/sshd"
        } else {
            "/usr/local/sbin/sshd"
        };
        let child = Command::new(sshd_bin)
            .args(["-D", "-e", "-f"])
            .arg(&config_path)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::from(stderr))
            .spawn()
            .expect("spawn test sshd");

        let mut instance = Self {
            child,
            root: root.clone(),
            served,
            port,
            key_path: root.join("client_key"),
        };
        instance.wait_ready();
        instance
    }

    fn wait_ready(&mut self) {
        let deadline = Instant::now() + Duration::from_secs(15);
        while Instant::now() < deadline {
            if let Some(status) = self.child.try_wait().unwrap() {
                let log = std::fs::read_to_string(self.root.join("sshd.log")).unwrap_or_default();
                panic!("test sshd exited early ({status}): {log}");
            }
            if let Ok(mut stream) = TcpStream::connect(("127.0.0.1", self.port)) {
                let mut banner = [0u8; 64];
                stream
                    .set_read_timeout(Some(Duration::from_millis(500)))
                    .unwrap();
                if stream.read(&mut banner).unwrap_or(0) > 0 {
                    return;
                }
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        panic!("test sshd did not become ready on port {}", self.port);
    }

    fn file(&self, name: &str) -> PathBuf {
        self.served.join(name)
    }
}

fn route_json(alias: &str, instance: &SshdInstance, user: &str) -> Value {
    json!({
        "profiles": [{
            "name": alias,
            "host": "127.0.0.1",
            "user": user,
            "port": instance.port,
            "key_path": instance.key_path.to_string_lossy(),
            "jump_host": null,
            "proxy_id": null,
        }],
        "proxies": []
    })
}

fn host_json(alias: &str, instance: &SshdInstance, user: &str) -> Value {
    json!({
        "name": alias,
        "host": "127.0.0.1",
        "port": instance.port,
        "user": user,
        "key_path": instance.key_path.to_string_lossy(),
    })
}

fn write_hosts_atomic(dir: &Path, hosts: Value) {
    let path = dir.join("hosts.json");
    let tmp = dir.join(format!(".hosts-{}.json", uuid::Uuid::new_v4()));
    std::fs::write(
        &tmp,
        serde_json::to_vec_pretty(&json!({
            "schema_version": 1,
            "hosts": hosts,
        }))
        .unwrap(),
    )
    .unwrap();
    std::fs::rename(tmp, path).unwrap();
}

fn api(
    daemon: &TestDaemon,
    method: reqwest::Method,
    path: &str,
    body: Option<Value>,
) -> reqwest::blocking::Response {
    let mut req = daemon
        .client()
        .request(method, daemon.url(path))
        .bearer_auth(&daemon.token);
    if let Some(body) = body {
        req = req.json(&body);
    }
    req.send().expect("HTTP request to test daemon")
}

fn pending_card(daemon: &TestDaemon, command_fragment: &str) -> Value {
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        let cards: Vec<Value> = api(daemon, reqwest::Method::GET, "/approvals", None)
            .json()
            .expect("approvals list");
        if let Some(card) = cards.into_iter().find(|card| {
            card["status"] == "pending"
                && card["command"]
                    .as_str()
                    .unwrap_or("")
                    .contains(command_fragment)
        }) {
            return card;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("approval card for {command_fragment} did not appear");
}

#[test]
fn health_declares_bound_route_and_legacy_unbound_content_still_works() {
    let Some(env) = target_env() else { return };
    let bytes = b"legacy plain\n";
    let sshd = SshdInstance::start(&env.user, &[("legacy.txt", bytes, 0o644)]);
    let daemon = TestDaemon::start("f27-legacy");

    let health_resp = daemon.client().get(daemon.url("/health")).send().unwrap();
    let health: Value = health_resp.json().unwrap();
    let caps: Vec<&str> = health["capabilities"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|v| v.as_str())
        .collect();
    assert!(caps.contains(&"sftp.content.bound_route"), "{caps:?}");
    assert!(caps.contains(&"sftp.content"), "{caps:?}");

    write_hosts_atomic(&daemon.dir, json!([host_json("fixture", &sshd, &env.user)]));
    let resp = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/read",
        Some(json!({
            "host": "fixture",
            "path": "legacy.txt",
            "offset": 0,
            "max_bytes": 1024,
        })),
    );
    assert!(
        resp.status().is_success(),
        "legacy read: {}",
        common_daemon::body_text(resp)
    );
}

#[test]
fn legacy_read_still_reads_and_reports_semantics() {
    let Some(env) = target_env() else { return };
    let bytes = b"legacy plain\n";
    let sshd = SshdInstance::start(&env.user, &[("legacy.txt", bytes, 0o644)]);
    let daemon = TestDaemon::start("f27-legacy-2");
    write_hosts_atomic(&daemon.dir, json!([host_json("fixture", &sshd, &env.user)]));

    let resp = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/read",
        Some(json!({
            "host": "fixture",
            "path": format!("{}/legacy.txt", sshd.served.display()),
            "offset": 0,
            "max_bytes": 1024,
        })),
    );
    let status = resp.status();
    let value: Value = resp.json().unwrap();
    assert!(status.is_success(), "legacy read {status}: {value}");
    assert_eq!(value["encoding"], "base64");
    assert_eq!(value["truncated"], false);
    assert_eq!(unb64(value["content_base64"].as_str().unwrap()), bytes);
    assert_eq!(value["sha256"], sha256_hex(bytes));
    assert_eq!(value["utf8_text"], true);
}

#[test]
fn bound_read_measures_offset_truncated_page_sha256_and_full_byte_baseline() {
    let Some(env) = target_env() else { return };
    let mut content = vec![0xEF, 0xBB, 0xBF];
    content.extend_from_slice("中文🚀\r\nsecond\tline\n".as_bytes());
    let sshd = SshdInstance::start(&env.user, &[("abs.txt", &content, 0o640)]);
    let daemon = TestDaemon::start("f27-read-semantics");
    write_hosts_atomic(&daemon.dir, json!([host_json("fixture", &sshd, &env.user)]));
    let full_path = sshd.file("abs.txt").to_string_lossy().to_string();
    let route = route_json("fixture", &sshd, &env.user);

    let resp = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/read",
        Some(json!({
            "host": "fixture", "path": full_path, "offset": 0,
            "max_bytes": 5_242_880, "expected_route": route,
        })),
    );
    let status = resp.status();
    let value: Value = resp.json().unwrap();
    assert!(status.is_success(), "bound full read {status}: {value}");
    assert_eq!(value["offset"], 0);
    assert_eq!(value["truncated"], false);
    assert_eq!(value["size"].as_u64(), Some(content.len() as u64));
    assert_eq!(value["next_offset"].as_u64(), Some(content.len() as u64));
    assert_eq!(value["encoding"], "base64");
    assert_eq!(value["utf8_text"], true);
    let bytes = unb64(value["content_base64"].as_str().unwrap());
    assert_eq!(bytes, content, "BOM and CRLF must survive byte-identically");
    assert_eq!(value["sha256"], sha256_hex(&content));

    // Page sha256 is the digest of the returned page, not of the whole file.
    let page = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/read",
        Some(json!({
            "host": "fixture", "path": full_path, "offset": 0,
            "max_bytes": 5, "expected_route": route,
        })),
    );
    assert!(page.status().is_success());
    let page: Value = page.json().unwrap();
    assert_eq!(page["truncated"], true);
    assert_eq!(page["next_offset"], 5);
    assert_eq!(page["size"].as_u64(), Some(content.len() as u64));
    assert_eq!(unb64(page["content_base64"].as_str().unwrap()).len(), 5);
    assert_ne!(page["sha256"], value["sha256"]);

    // Non-regular (symlink) is refused by lstat and never returned as text.
    #[cfg(unix)]
    std::os::unix::fs::symlink(&full_path, sshd.served.join("link.txt")).unwrap();
    let link_resp = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/read",
        Some(json!({
            "host": "fixture", "path": sshd.served.join("link.txt").to_string_lossy(),
            "offset": 0, "max_bytes": 1024, "expected_route": route,
        })),
    );
    assert_eq!(link_resp.status(), 400, "symlink read must fail");
}

#[test]
fn bound_write_cas_preserves_mode_rejects_conflict_and_never_recreates_missing() {
    let Some(env) = target_env() else { return };
    let initial = b"initial\n";
    let sshd = SshdInstance::start(&env.user, &[("edit.txt", initial, 0o640)]);
    let daemon = TestDaemon::start("f27-write-cas");
    write_hosts_atomic(&daemon.dir, json!([host_json("fixture", &sshd, &env.user)]));
    let path = sshd.file("edit.txt").to_string_lossy().to_string();
    let route = route_json("fixture", &sshd, &env.user);

    // Valid CAS save with append=false and verify=true.
    let mut draft1 = vec![0xEF, 0xBB, 0xBF];
    draft1.extend_from_slice("修改后\r\nemoji 🚀\ttab\n".as_bytes());
    let saved = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/write",
        Some(json!({
            "host": "fixture", "path": path,
            "content_base64": b64(&draft1),
            "expected_sha256": sha256_hex(initial),
            "append": false, "verify": true, "expected_route": route,
        })),
    );
    let status = saved.status();
    let body: Value = saved.json().unwrap();
    assert!(status.is_success(), "CAS save {status}: {body}");
    assert_eq!(body["replaced"], true);
    assert_eq!(body["verified"], true);
    assert!(body["verification_error"].is_null());
    assert_eq!(body["sha256"], sha256_hex(&draft1));
    assert_eq!(body["size"].as_u64(), Some(draft1.len() as u64));
    assert_eq!(std::fs::read(sshd.file("edit.txt")).unwrap(), draft1);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(sshd.file("edit.txt"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o640, "mode must be preserved across replace_file");
    }

    // External rewrite -> stale expected_sha256 conflicts, never overwrites.
    let external = b"external rewrite\n";
    std::fs::write(sshd.file("edit.txt"), external).unwrap();
    let conflict = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/write",
        Some(json!({
            "host": "fixture", "path": path,
            "content_base64": b64(b"local draft"),
            "expected_sha256": sha256_hex(&draft1),
            "append": false, "verify": true, "expected_route": route,
        })),
    );
    assert_eq!(conflict.status(), 400);
    let conflict: Value = conflict.json().unwrap();
    assert_eq!(conflict["code"], "sftp_conflict", "{conflict}");
    assert_eq!(std::fs::read(sshd.file("edit.txt")).unwrap(), external);

    // External delete -> expected_sha256 overwrite refuses and does not create.
    std::fs::remove_file(sshd.file("edit.txt")).unwrap();
    let missing = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/write",
        Some(json!({
            "host": "fixture", "path": path,
            "content_base64": b64(b"must not be created"),
            "expected_sha256": sha256_hex(external),
            "append": false, "verify": true, "expected_route": route,
        })),
    );
    assert_eq!(missing.status(), 400);
    let missing: Value = missing.json().unwrap();
    assert_eq!(missing["code"], "sftp_conflict", "{missing}");
    assert!(
        !sshd.file("edit.txt").exists(),
        "missing original file must not be recreated"
    );

    // Unmodified file round-trip: sending identical bytes with matching digest
    // is accepted by API (client itself blocks clean saves), verifying API semantics.
    std::fs::write(sshd.file("edit.txt"), external).unwrap();
    let untouched = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/write",
        Some(json!({
            "host": "fixture", "path": path,
            "content_base64": b64(external),
            "expected_sha256": sha256_hex(external),
            "append": false, "verify": true, "expected_route": route,
        })),
    );
    assert!(untouched.status().is_success());
}

#[test]
fn two_sshds_same_path_route_switch_during_approval_writes_neither_host() {
    let Some(env) = target_env() else { return };
    let bytes_a = b"server A original\n";
    let bytes_b = b"server B original\n";
    let sshd_a = SshdInstance::start(&env.user, &[("shared.txt", bytes_a, 0o644)]);
    let sshd_b = SshdInstance::start(&env.user, &[("shared.txt", bytes_b, 0o644)]);
    let daemon = TestDaemon::start("f27-dual-sshd");
    write_hosts_atomic(
        &daemon.dir,
        json!([
            host_json("target", &sshd_a, &env.user),
            host_json("other", &sshd_b, &env.user),
        ]),
    );
    std::fs::write(
        daemon.dir.join("approval_policies.toml"),
        "[[policies]]\nname = \"ask before content write\"\nhosts = [\"target\"]\ncommand_pattern = \"*sftp write*\"\nrequires_approval = true\n",
    )
    .unwrap();

    let route_a = route_json("target", &sshd_a, &env.user);
    let draft_new = b"draft trying to reach one server only\n";

    // 1) Alias switches to server B *while approval is pending*. Even with a
    //    human approving, post-approval route check must refuse 409 with zero
    //    writes on BOTH server A and server B.
    let url = daemon.url("/sftp/write");
    let token = daemon.token.clone();
    let body = json!({
        "host": "target",
        // Identical relative path string on both servers: internal-sftp -d roots differ.
        "path": "./shared.txt",
        "content_base64": b64(draft_new),
        "expected_sha256": sha256_hex(bytes_a),
        "append": false, "verify": true, "expected_route": route_a,
    });
    let handle = std::thread::spawn(move || {
        let client = reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(30))
            .build()
            .unwrap();
        client
            .post(url)
            .bearer_auth(token)
            .json(&body)
            .send()
            .unwrap()
    });

    let card = pending_card(&daemon, "sftp write ./shared.txt");
    assert_eq!(std::fs::read(sshd_a.file("shared.txt")).unwrap(), bytes_a);
    assert_eq!(std::fs::read(sshd_b.file("shared.txt")).unwrap(), bytes_b);

    write_hosts_atomic(
        &daemon.dir,
        json!([
            host_json("target", &sshd_b, &env.user),
            host_json("other", &sshd_b, &env.user),
        ]),
    );

    let approve = api(
        &daemon,
        reqwest::Method::POST,
        &format!("/approvals/{}/approve", card["id"].as_str().unwrap()),
        None,
    );
    assert!(
        approve.status().is_success(),
        "approve status {}",
        approve.status()
    );

    let resp = handle.join().unwrap();
    let status = resp.status();
    let payload: Value = resp.json().unwrap();
    assert_eq!(
        status, 409,
        "post-approval route change must return 409: {payload}"
    );
    assert_eq!(payload["code"], "route_changed", "{payload}");
    assert_eq!(
        std::fs::read(sshd_a.file("shared.txt")).unwrap(),
        bytes_a,
        "old host A must not be written"
    );
    assert_eq!(
        std::fs::read(sshd_b.file("shared.txt")).unwrap(),
        bytes_b,
        "new host B must not be written"
    );

    // 2) Pre-approval mismatch with `expected_route` A while config points to B:
    //    immediate 409 and NO new approval card raised.
    let approvals_before: Vec<Value> = api(&daemon, reqwest::Method::GET, "/approvals", None)
        .json()
        .unwrap();
    let pending_before = approvals_before
        .iter()
        .filter(|c| c["status"] == "pending")
        .count();
    let stale = api(
        &daemon,
        reqwest::Method::POST,
        "/sftp/write",
        Some(json!({
            "host": "target", "path": "./shared.txt",
            "content_base64": b64(draft_new),
            "expected_sha256": sha256_hex(bytes_b),
            "append": false, "verify": true, "expected_route": route_a,
        })),
    );
    assert_eq!(stale.status(), 409);
    let stale_body: Value = stale.json().unwrap();
    assert_eq!(stale_body["code"], "route_changed");
    let approvals_after: Vec<Value> = api(&daemon, reqwest::Method::GET, "/approvals", None)
        .json()
        .unwrap();
    assert_eq!(
        approvals_after
            .iter()
            .filter(|c| c["status"] == "pending")
            .count(),
        pending_before,
        "stale expected_route must be refused before creating an approval card"
    );

    // 3) Rejected approval on a *valid* current route to B: 403 and zero write.
    let route_b = route_json("target", &sshd_b, &env.user);
    let url = daemon.url("/sftp/write");
    let token = daemon.token.clone();
    let body = json!({
        "host": "target", "path": "./shared.txt",
        "content_base64": b64(draft_new),
        "expected_sha256": sha256_hex(bytes_b),
        "append": false, "verify": true, "expected_route": route_b,
    });
    let handle2 = std::thread::spawn(move || {
        let client = reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(30))
            .build()
            .unwrap();
        client
            .post(url)
            .bearer_auth(token)
            .json(&body)
            .send()
            .unwrap()
    });
    let card2 = pending_card(&daemon, "sftp write ./shared.txt");
    let reject = api(
        &daemon,
        reqwest::Method::POST,
        &format!("/approvals/{}/reject", card2["id"].as_str().unwrap()),
        None,
    );
    assert!(reject.status().is_success());
    let rejected = handle2.join().unwrap();
    assert!(
        !rejected.status().is_success(),
        "rejected write must not succeed"
    );
    assert_eq!(
        std::fs::read(sshd_b.file("shared.txt")).unwrap(),
        bytes_b,
        "rejected write must not touch server B"
    );

    // 4) After explicit re-confirmation with current route B and approval, a write
    //    bound to B lands on B (and still not A), preserving CAS & audit.
    let url = daemon.url("/sftp/write");
    let token = daemon.token.clone();
    let body = json!({
        "host": "target", "path": "./shared.txt",
        "content_base64": b64(draft_new),
        "expected_sha256": sha256_hex(bytes_b),
        "append": false, "verify": true, "expected_route": route_b,
    });
    let handle3 = std::thread::spawn(move || {
        let client = reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(30))
            .build()
            .unwrap();
        client
            .post(url)
            .bearer_auth(token)
            .json(&body)
            .send()
            .unwrap()
    });
    let card3 = pending_card(&daemon, "sftp write ./shared.txt");
    assert!(api(
        &daemon,
        reqwest::Method::POST,
        &format!("/approvals/{}/approve", card3["id"].as_str().unwrap()),
        None
    )
    .status()
    .is_success());
    let approved = handle3.join().unwrap();
    let approved_status = approved.status();
    let approved_body: Value = approved.json().unwrap();
    assert!(
        approved_status.is_success(),
        "approved current-route write failed {approved_status}: {approved_body}"
    );
    assert_eq!(approved_body["verified"], true);
    assert_eq!(std::fs::read(sshd_b.file("shared.txt")).unwrap(), draft_new);
    assert_eq!(
        std::fs::read(sshd_a.file("shared.txt")).unwrap(),
        bytes_a,
        "server A must remain untouched"
    );

    // Audit recorded writes and the route-change refusal.
    let audit = std::fs::read_to_string(daemon.dir.join("audit.jsonl")).unwrap_or_default();
    assert!(
        audit.contains("sftp write ./shared.txt"),
        "audit must contain the sftp write command"
    );
}
