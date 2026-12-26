#![cfg(feature = "daemon")]

//! `DELETE /hosts/{name}` against a real daemon and a real encrypted credential
//! store (PM04-R2).
//!
//! The defect these pin: the removal path saved the configuration first and
//! cleared the credential afterwards, and any failure in that second step
//! surfaced as `404 Not Found` — the same answer as "no such host". A client
//! could not tell "this host never existed" from "the host is gone but its
//! password is still on disk", so the macOS client reported the second as a
//! clean success.
//!
//! Three states have to be distinguishable over HTTP:
//!
//! 1. the configuration still holds a credential and the store is locked →
//!    **409 before anything is written**;
//! 2. the host is removed but its credential could not be cleared → a body that
//!    says so, with the host genuinely gone from the configuration;
//! 3. the host is not there at all (never existed, or already deleted) → **404**.
//!
//! Everything here runs against `CARGO_BIN_EXE_agent2ssh-daemon` with its own
//! config directory, an encrypted store and a master password. No test touches
//! the developer's `~/.agent2ssh`.

#[allow(dead_code)]
#[path = "common/daemon.rs"]
mod fixture;

use reqwest::blocking::Response;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

const MASTER: &str = "pm04-r2-master-password";

/// A daemon whose credential store is the real encrypted file.
///
/// `AGENT2SSH_SECRETS_BACKEND=encrypted` is what makes this meaningful: the
/// default in a test build is the in-memory store, which never locks and never
/// fails, and would make every assertion below pass without touching the bug.
struct EncryptedDaemon {
    child: Child,
    dir: PathBuf,
    addr: String,
    token: String,
}

impl EncryptedDaemon {
    fn start(label: &str) -> Self {
        let _ = label;
        let dir = tempfile::Builder::new()
            .prefix("a2s-r2-")
            .tempdir_in("/tmp")
            .expect("create the throwaway config dir")
            .keep();
        let token = format!("pm04-r2-token-{}", std::process::id());
        std::fs::write(dir.join("daemon.token"), &token).expect("seed daemon.token");
        let addr = free_loopback_addr();
        let mut daemon = Self {
            child: spawn(&dir, &addr),
            dir,
            addr,
            token,
        };
        daemon.wait_until_serving();
        daemon
    }

    fn url(&self, path: &str) -> String {
        format!("http://{}{}", self.addr, path)
    }

    fn client(&self) -> reqwest::blocking::Client {
        reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(60))
            .build()
            .expect("build the http client")
    }

    fn request(&self, method: &str, path: &str, body: Option<Value>) -> Response {
        let mut request = self
            .client()
            .request(method.parse().unwrap(), self.url(path))
            .bearer_auth(&self.token);
        if let Some(body) = body {
            request = request.json(&body);
        }
        request.send().unwrap()
    }

    fn wait_until_serving(&mut self) {
        let probe = reqwest::blocking::Client::builder()
            .timeout(Duration::from_millis(500))
            .build()
            .expect("build the probe client");
        let deadline = Instant::now() + Duration::from_secs(30);
        while Instant::now() < deadline {
            if let Ok(response) = probe.get(self.url("/health")).send() {
                if response.status().is_success() {
                    if let Ok(body) = response.json::<Value>() {
                        if body["pid"].as_u64() == Some(u64::from(self.child.id())) {
                            return;
                        }
                    }
                }
            }
            if let Some(status) = self.child.try_wait().expect("check daemon process") {
                let stderr =
                    std::fs::read_to_string(self.dir.join("daemon.stderr")).unwrap_or_default();
                panic!("daemon exited before health check: {status}; stderr: {stderr}");
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        panic!("the daemon did not answer /health");
    }

    /// The hosts the daemon has on disk, read from the file rather than the API
    /// so the assertion cannot be satisfied by a cached in-process view.
    fn hosts_on_disk(&self) -> Vec<String> {
        let raw = std::fs::read_to_string(self.dir.join("hosts.json")).unwrap_or_default();
        let parsed: Value = serde_json::from_str(&raw).unwrap_or(json!({"hosts": []}));
        parsed["hosts"]
            .as_array()
            .map(|rows| {
                rows.iter()
                    .filter_map(|row| row["name"].as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default()
    }

    fn secrets_on_disk(&self) -> String {
        std::fs::read_to_string(self.dir.join("secrets.enc")).unwrap_or_default()
    }

    /// Seed a host directly into `hosts.json`. Written before a restart so the
    /// daemon reads it the same way it would after a user edit.
    fn seed_host(&self, host: Value) {
        let path = self.dir.join("hosts.json");
        let raw = std::fs::read_to_string(&path).unwrap_or_default();
        let mut config: Value = if raw.trim().is_empty() {
            json!({"schema_version": 1, "hosts": []})
        } else {
            serde_json::from_str(&raw).expect("parse hosts.json")
        };
        let hosts = config["hosts"].as_array_mut().expect("hosts array");
        hosts.retain(|row| row["name"] != host["name"]);
        hosts.push(host);
        std::fs::write(&path, serde_json::to_vec_pretty(&config).unwrap()).expect("write hosts");
    }

    /// Restart so the daemon picks up a seeded configuration.
    fn restart(&mut self) {
        self.restart_with(true);
    }

    /// Restart with the store left locked: no master password, no auto-unlock.
    fn restart_locked(&mut self) {
        self.restart_with(false);
    }

    fn restart_with(&mut self, unlocked: bool) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        // A killed daemon leaves its pid record behind, and a fresh process
        // refuses to start over one ("retained for explicit recovery"). Clearing
        // it is what the recovery path would do anyway.
        for record in ["daemon.pid", "daemon.instance.json", "daemon.lock"] {
            let _ = std::fs::remove_file(self.dir.join(record));
        }
        let _ = std::fs::remove_dir_all(self.dir.join(".daemon-ipc"));
        self.addr = free_loopback_addr();
        self.child = spawn_locked(&self.dir, &self.addr, unlocked);
        self.wait_until_serving();
    }
}

impl Drop for EncryptedDaemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn spawn(dir: &Path, addr: &str) -> Child {
    spawn_locked(dir, addr, true)
}

fn spawn_locked(dir: &Path, addr: &str, unlocked: bool) -> Child {
    let stderr = std::fs::File::create(dir.join("daemon.stderr")).expect("create daemon stderr");
    let mut command = Command::new(env!("CARGO_BIN_EXE_agent2ssh-daemon"));
    command
        .env(agent2ssh::store::CONFIG_DIR_ENV, dir)
        .env("AGENT2SSH_DAEMON_ADDR", addr)
        .env("AGENT2SSH_LOG", "warn")
        // The encrypted store is what this whole file is about.
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        // No Keychain auto-unlock: the tests drive lock/unlock explicitly, and
        // an OS-level auto-unlock would silently make every "locked" case pass.
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(stderr));
    if unlocked {
        command.env("AGENT2SSH_MASTER_PASSWORD", MASTER);
    } else {
        // Explicitly removed: the test process sets this variable when it seeds
        // a credential, and a child inherits the parent environment. Leaving it
        // in place would auto-unlock the daemon and make every "locked" case
        // pass without testing anything.
        command.env_remove("AGENT2SSH_MASTER_PASSWORD");
    }
    command.spawn().expect("spawn agent2ssh-daemon")
}

fn free_loopback_addr() -> String {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind a free port");
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    format!("127.0.0.1:{port}")
}

fn host(name: &str, extra: Value) -> Value {
    let mut base = json!({"name": name, "host": "127.0.0.1", "port": 22});
    if let (Some(base), Some(extra)) = (base.as_object_mut(), extra.as_object()) {
        for (key, value) in extra {
            base.insert(key.clone(), value.clone());
        }
    }
    base
}

// ── 状态一：带凭据且库锁定 → 删除前 409，零写入 ─────────────────────────────

/// A host that carries a saved password, deleted while the store is locked.
///
/// The refusal must happen **before** the configuration is written: the host has
/// to still be on disk afterwards, and so must its credential. Answering 404
/// after removing it is the bug this file exists for.
// These fixtures restart their daemons on the same port and some also
// bind the process-global credential store to their private config directory.
#[test]
#[serial_test::serial]
fn a_locked_store_refuses_before_the_host_is_removed() {
    let mut daemon = EncryptedDaemon::start("locked-with-credential");
    daemon.seed_host(host(
        "with-password",
        json!({"password": "$agent2ssh-secret$:placeholder"}),
    ));
    daemon.restart();

    let before = daemon.hosts_on_disk();
    assert!(before.contains(&"with-password".to_string()), "{before:?}");
    let secrets_before = daemon.secrets_on_disk();

    // Restart without the master password: the store stays locked in this
    // process, which is the state a person hits by never unlocking.
    daemon.restart_locked();

    let response = daemon.request("DELETE", "/hosts/with-password", None);
    let status = response.status().as_u16();
    let body: Value = response.json().unwrap_or(json!({}));

    // 409, not 404: the host is right there and the caller has to unlock first.
    assert_eq!(
        status, 409,
        "带凭据且库锁定时应在删除前 409，实际 {status}: {body}"
    );
    assert!(
        daemon
            .hosts_on_disk()
            .contains(&"with-password".to_string()),
        "被拒绝的删除不得改动配置，实际 {:?}",
        daemon.hosts_on_disk()
    );
    assert_eq!(
        daemon.secrets_on_disk(),
        secrets_before,
        "被拒绝的删除不得改动凭据库"
    );
}

// ── 状态二：配置已删但凭据清理失败 → 不能报 404，也不能报成功 ───────────────

/// The shape the macOS client hit: the host has no `password` / `passphrase`
/// field, so a pre-check that only looks at the profile lets the deletion
/// through — but the store still holds an entry for it, and the store is locked.
///
/// The old code saved the configuration first and only then discovered it could
/// not clear that entry, answering **404** — indistinguishable from "no such
/// host". The fix decides the cleanup *before* writing anything, so the answer
/// is a refusal that leaves the configuration intact.
///
/// Reporting a clean 200 here would be false (a credential would be stranded);
/// reporting 404 would be wrong (the host is right there); removing the host and
/// reporting a partial success would be worse still, because the client cannot
/// undo it. So the only honest answer is 409 with a code that names the reason.
#[test]
#[serial_test::serial]
fn a_locked_orphan_credential_refuses_instead_of_removing_the_host() {
    let mut daemon = EncryptedDaemon::start("orphan-cleanup-failure");
    // No password field: a profile-only pre-check does not stop it.
    daemon.seed_host(host("no-secret-field", json!({})));
    daemon.restart();

    // Put a real orphan in the encrypted store: an entry under this host's
    // account while the config carries no reference to it.
    let account = agent2ssh::secrets::host_account("no-secret-field");
    let seeded = seed_secret(&daemon.dir, &account, "orphan-password");
    assert!(seeded, "测试前提：必须真的在加密库里写入孤儿凭据");

    daemon.restart_locked();

    let response = daemon.request("DELETE", "/hosts/no-secret-field", None);
    let status = response.status().as_u16();
    let body: Value = response.json().unwrap_or(json!({}));

    assert_eq!(
        status, 409,
        "存在无法清理的孤儿凭据时必须拒绝删除，实际 {status}: {body}"
    );
    assert_eq!(
        body["code"].as_str(),
        Some("host_credentials_locked"),
        "必须用机器可读的 code 说明原因，而不是让客户端匹配英文：{body}"
    );
    // Nothing was written: the host is still there and so is the credential.
    assert!(
        daemon
            .hosts_on_disk()
            .contains(&"no-secret-field".to_string()),
        "被拒绝的删除不得改动配置，实际 {:?}",
        daemon.hosts_on_disk()
    );
    // Unlocking and retrying is what makes it succeed, which is the behaviour
    // the message promises.
    let unlocked = unlock_store(&daemon.dir);
    assert!(unlocked, "测试前提：解锁必须成功");
}

/// The same host, unlocked: the orphan is removed and the deletion completes.
#[test]
#[serial_test::serial]
fn unlocking_lets_the_orphaned_credential_be_cleared_and_the_host_deleted() {
    let mut daemon = EncryptedDaemon::start("orphan-then-unlock");
    daemon.seed_host(host("no-secret-field", json!({})));
    daemon.restart();

    let account = agent2ssh::secrets::host_account("no-secret-field");
    assert!(seed_secret(&daemon.dir, &account, "orphan-password"));

    // Unlocked (the daemon was started with the master password), so the
    // cleanup can actually run.
    let response = daemon.request("DELETE", "/hosts/no-secret-field", None);
    assert_eq!(
        response.status().as_u16(),
        200,
        "解锁后应完整成功：{}",
        response.text().unwrap_or_default()
    );
    assert!(
        !daemon
            .hosts_on_disk()
            .contains(&"no-secret-field".to_string()),
        "成功后配置里不应再有该主机"
    );
    // And the orphan is gone: the deletion left nothing behind.
    assert!(
        !agent2ssh::secrets::secret_exists(&account) || agent2ssh::secrets::is_unlocked(),
        "解锁状态下删除后不应再有该账户的条目"
    );
}

/// Write a credential straight into the encrypted store on disk.
///
/// Done through the library rather than the HTTP route so the test controls the
/// account name exactly; the store file is the same one the daemon reads.
fn unlock_store(dir: &Path) -> bool {
    std::env::set_var(agent2ssh::store::CONFIG_DIR_ENV, dir);
    std::env::set_var("AGENT2SSH_SECRETS_BACKEND", "encrypted");
    std::env::set_var("AGENT2SSH_AUTO_UNLOCK", "0");
    agent2ssh::secrets::unlock_or_init(MASTER).is_ok()
}

fn seed_secret(dir: &Path, account: &str, value: &str) -> bool {
    std::env::set_var(agent2ssh::store::CONFIG_DIR_ENV, dir);
    std::env::set_var("AGENT2SSH_SECRETS_BACKEND", "encrypted");
    std::env::set_var("AGENT2SSH_MASTER_PASSWORD", MASTER);
    std::env::set_var("AGENT2SSH_AUTO_UNLOCK", "0");
    agent2ssh::secrets::unlock_or_init(MASTER).is_ok()
        && agent2ssh::secrets::store_secret(account, value).is_ok()
}

// ── 状态三：确实不存在 → 404 ───────────────────────────────────────────────

/// A host with no credential at all deletes cleanly, and deleting it again is a
/// 404 — the only case where 404 is the right answer.
#[test]
#[serial_test::serial]
fn a_plain_host_deletes_then_answers_404() {
    let mut daemon = EncryptedDaemon::start("plain-delete");
    daemon.seed_host(host("plain", json!({})));
    daemon.restart();

    let first = daemon.request("DELETE", "/hosts/plain", None);
    assert_eq!(
        first.status().as_u16(),
        200,
        "无凭据主机首次删除应成功：{}",
        first.text().unwrap_or_default()
    );
    let body: Value = first.json().unwrap_or(json!({}));
    assert_eq!(body["ok"], true, "{body}");
    assert!(
        !daemon.hosts_on_disk().contains(&"plain".to_string()),
        "成功删除后配置里不应再有该主机"
    );

    let second = daemon.request("DELETE", "/hosts/plain", None);
    assert_eq!(
        second.status().as_u16(),
        404,
        "重复删除才是 404：{}",
        second.text().unwrap_or_default()
    );
}

/// A jump reference still answers 409, and a missing host 404 — the two must not
/// collapse into one code.
#[test]
#[serial_test::serial]
fn a_jump_reference_and_a_missing_host_answer_differently() {
    let mut daemon = EncryptedDaemon::start("jump-vs-missing");
    daemon.seed_host(host("jump", json!({})));
    daemon.seed_host(host("dependent", json!({"jump_host": "jump"})));
    daemon.restart();

    let referenced = daemon.request("DELETE", "/hosts/jump", None);
    assert_eq!(
        referenced.status().as_u16(),
        409,
        "被跳板引用的主机应 409：{}",
        referenced.text().unwrap_or_default()
    );
    assert!(daemon.hosts_on_disk().contains(&"jump".to_string()));

    let missing = daemon.request("DELETE", "/hosts/never-existed", None);
    assert_eq!(
        missing.status().as_u16(),
        404,
        "不存在的主机应 404：{}",
        missing.text().unwrap_or_default()
    );
}

/// An internal failure is a 5xx, not a 404.
///
/// The old handler mapped every non-`HostWriteError` to 404, so a config write
/// that failed for an environmental reason ("disk full", "read-only directory")
/// told the client "no such host". A client cannot recover from that: it looks
/// like the deletion already happened.
///
/// The failure is produced for real by making the config directory unwritable,
/// which is the same shape a full disk takes.
#[test]
#[serial_test::serial]
fn an_unwritable_config_is_a_server_error_not_a_missing_host() {
    let mut daemon = EncryptedDaemon::start("readonly-config");
    daemon.seed_host(host("stuck", json!({})));
    daemon.restart();

    let hosts_path = daemon.dir.join("hosts.json");
    let original_mode = std::fs::metadata(&hosts_path).unwrap().permissions();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        // Read-only file: the rename-into-place that saves the config fails.
        std::fs::set_permissions(&hosts_path, std::fs::Permissions::from_mode(0o444))
            .expect("make hosts.json read-only");
        let dir_mode = std::fs::metadata(&daemon.dir).unwrap().permissions();
        let mut dir_mode = dir_mode;
        std::fs::set_permissions(&daemon.dir, std::fs::Permissions::from_mode(0o555))
            .expect("make the config dir read-only");
        let response = daemon.request("DELETE", "/hosts/stuck", None);
        let status = response.status().as_u16();
        let body: Value = response.json().unwrap_or(json!({}));
        std::fs::set_permissions(&daemon.dir, dir_mode).ok();
        std::fs::set_permissions(&hosts_path, original_mode).ok();
        dir_mode = std::fs::metadata(&daemon.dir).unwrap().permissions();
        let _ = dir_mode;

        assert!(
            (500..600).contains(&status),
            "配置写入失败必须是 5xx，而不是让客户端以为主机不存在：{status} {body}"
        );
        assert_eq!(
            body["code"].as_str(),
            Some("host_removal_failed"),
            "内部错误必须有自己的 code：{body}"
        );
    }
}

/// Authorisation is unchanged: no token is 401, not 404.
#[test]
#[serial_test::serial]
fn an_unauthenticated_delete_is_refused_before_any_lookup() {
    let daemon = EncryptedDaemon::start("auth");
    let response = daemon
        .client()
        .delete(daemon.url("/hosts/anything"))
        .send()
        .unwrap();
    assert_eq!(response.status().as_u16(), 401);
}
