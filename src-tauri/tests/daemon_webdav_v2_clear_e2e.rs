#![cfg(feature = "daemon")]

#[allow(dead_code)]
#[path = "common/daemon.rs"]
mod daemon;
#[allow(dead_code)]
#[path = "common/webdav_v2.rs"]
mod webdav_v2;

use agent2ssh::webdav_v2::contract::{
    BackupId, ExpectedTarget, ServiceInstanceId, BACKUP_DIRECTORY, HEAD_FILENAME,
};
use daemon::TestDaemon;
use reqwest::{blocking::Response, Method};
use serde_json::{json, Value};
use std::{fs, path::Path, process::Command};
use uuid::Uuid;
use webdav_v2::{Behavior, Dav};

const HOST: &str = "synthetic-clear-target";
const MASTER: &str = "synthetic-master-for-clear";
const SYNC: &str = "synthetic-sync-for-clear";
const FIRST: &str = "synthetic-initial-credential-for-clear";
const REPLACEMENT: &str = "synthetic-replacement-credential-for-clear";

struct Device {
    daemon: TestDaemon,
    instance: String,
    target: Value,
}

impl Device {
    fn prepare(dav: &Dav) -> Self {
        let mut device = Self {
            daemon: TestDaemon::start_configured("wdv-clear", None, false, daemon_env),
            instance: String::new(),
            target: Value::Null,
        };
        device.read_instance();
        device.open_vault("initialize");
        let target = dav.target();
        device.target = device.request(
            Method::PUT,
            "/webdav/v2/config",
            json!({
                "enabled": true, "url": target.url, "remote_path": target.remote_path,
                "sync_password": SYNC,
            }),
        )["expected_target"]
            .clone();
        device
    }

    fn read_instance(&mut self) {
        let health: Value = self
            .daemon
            .client()
            .get(self.daemon.url("/health"))
            .send()
            .unwrap()
            .json()
            .unwrap();
        self.instance = health["instance_id"].as_str().unwrap().to_owned();
    }

    fn open_vault(&self, intent: &str) {
        self.request(
            Method::POST,
            "/secrets/unlock",
            json!({"intent": intent, "password": MASTER}),
        );
    }

    fn restart_locked(&mut self) {
        let address = self.daemon.addr.clone();
        self.daemon.restart_with(&address, daemon_env);
        self.read_instance();
    }

    fn restart(&mut self) {
        self.restart_locked();
        self.open_vault("unlock");
        self.target =
            self.request(Method::GET, "/webdav/v2/config", Value::Null)["expected_target"].clone();
    }

    fn call(&self, method: Method, path: &str, body: Value) -> Response {
        let mut request = self
            .daemon
            .client()
            .request(method, self.daemon.url(path))
            .bearer_auth(&self.daemon.token)
            .header("X-Agent2SSH-Workflow-Instance", &self.instance);
        if !body.is_null() {
            request = request.json(&body);
        }
        request.send().unwrap()
    }

    fn request(&self, method: Method, path: &str, body: Value) -> Value {
        let response = self.call(method, path, body);
        let status = response.status();
        let text = response.text().unwrap();
        for secret in [MASTER, SYNC, FIRST, REPLACEMENT] {
            assert!(!text.contains(secret));
        }
        assert!(status.is_success(), "{path}: {status} {text}");
        serde_json::from_str(&text).unwrap()
    }

    fn plan(&self, operation: &str) -> Value {
        self.request(
            Method::POST,
            "/webdav/v2/plan",
            json!({
                "expected_target": self.target, "operation": operation,
                "scope": ["connection", "group", "proxy", "credential"],
            }),
        )
    }

    fn apply(&self, plan: &Value, decisions: Value) -> Value {
        self.request(
            Method::POST,
            "/webdav/v2/apply",
            json!({
                "plan_id": plan["plan_id"], "confirmed_scope": plan["scope"],
                "operation_id": Uuid::new_v4(), "decisions": decisions,
            }),
        )
    }

    fn sync(&self) -> Value {
        self.apply(&self.plan("sync"), json!([]))
    }

    fn login_edit(password: &str, create: bool) -> Value {
        let mut body = json!({
            "host": {"name": HOST, "host": "192.0.2.64", "user": "fixture", "password": password},
            "intent": if create { "create" } else { "update" },
        });
        if !create {
            body["original_name"] = json!(HOST);
        }
        body
    }

    fn put_login(&self, password: &str, create: bool) -> Value {
        self.request(Method::PUT, "/hosts", Self::login_edit(password, create))
    }

    fn put_proxy(&self, password: &str) {
        self.request(
            Method::POST,
            "/proxies",
            json!({
                "id": "clear-proxy", "name": "Clear proxy", "protocol": "socks5",
                "host": "192.0.2.65", "port": 1080, "username": "fixture", "password": password,
            }),
        );
    }

    fn put_su(&self, action: &str, replacement: Option<&str>) {
        let state = self.request(
            Method::POST,
            "/desktop/host-privileges/state",
            json!({"host": HOST}),
        );
        let public = self.request(Method::GET, "/hosts", Value::Null);
        let profile = &public[0];
        self.request(Method::PUT, "/desktop/host-privileges", json!({
            "write": {"intent": "update", "original_name": HOST, "expected": profile, "host": profile},
            "action": action, "expected_revision": state["revision"], "replacement": replacement,
        }));
    }

    fn disk(&self) -> Value {
        serde_json::from_slice(&fs::read(self.daemon.dir.join("hosts.json")).unwrap()).unwrap()
    }

    fn vault(&self) -> Value {
        serde_json::from_slice(&fs::read(self.daemon.dir.join("secrets.enc")).unwrap()).unwrap()
    }

    fn assert_slots(&self, login: bool, su: bool, proxy: bool) {
        let disk = self.disk();
        let vault = self.vault();
        let host = &disk["hosts"][0];
        assert_eq!(host["password"].as_str().is_some(), login);
        assert_eq!(
            host["su_password"]["credential"]["reference"]
                .as_str()
                .is_some(),
            su
        );
        assert_eq!(
            vault["entries"].get(format!("host:{HOST}")).is_some(),
            login
        );
        assert_eq!(
            vault["entries"]
                .get(format!("host-su-root:{HOST}"))
                .is_some(),
            su
        );
        if let Some(row) = disk["proxies"][0].as_object() {
            assert_eq!(row["password"].as_str().is_some(), proxy);
            assert_eq!(
                vault["entries"]
                    .get(format!("proxy:{}", row["id"].as_str().unwrap()))
                    .is_some(),
                proxy
            );
        } else {
            assert!(!proxy);
        }
    }
}

fn daemon_env(child: &mut Command, dir: &Path) {
    child
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env("AGENT2SSH_ALLOW_HTTP_WEBDAV", "1")
        .env("AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN", "1")
        .env("NO_PROXY", "127.0.0.1")
        .env("HOME", dir)
        .env("USERPROFILE", dir)
        .env("APPDATA", dir)
        .env("LOCALAPPDATA", dir)
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .env_remove("AGENT2SSH_WEBDAV_URL");
}

fn join(a: &Device, b: &Device) {
    for device in [a, b] {
        assert_eq!(
            device.apply(&device.plan("join"), json!([]))["status"],
            "completed"
        );
    }
}

#[test]
fn clear_publishes_for_login_su_and_proxy_and_survives_both_restarts() {
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let dav = runtime.block_on(Dav::start(Behavior::default()));
    let mut a = Device::prepare(&dav);
    let mut b = Device::prepare(&dav);
    a.put_login(FIRST, true);
    a.put_su("replace", Some(FIRST));
    a.put_proxy(FIRST);
    join(&a, &b);
    a.assert_slots(true, true, true);
    b.assert_slots(true, true, true);

    a.put_login("", false);
    a.put_su("clear", None);
    a.put_proxy("");
    a.assert_slots(false, false, false);
    a.restart();
    let before = dav.head_puts();
    let plan = a.plan("sync");
    assert_eq!(plan["changes"]["published"], 3, "{plan}");
    assert_eq!(plan["changes"]["conflicts"], 0, "{plan}");
    assert_eq!(a.apply(&plan, json!([]))["sync_effect"], "uploaded");
    assert_eq!(dav.head_puts(), before + 1);
    assert_eq!(b.sync()["sync_effect"], "received");
    b.assert_slots(false, false, false);

    b.restart();
    for device in [&a, &b] {
        assert_eq!(device.sync()["sync_effect"], "unchanged");
        device.assert_slots(false, false, false);
    }
    assert_eq!(dav.head_puts(), before + 1);
    a.put_login(REPLACEMENT, false);
    a.put_su("replace", Some(REPLACEMENT));
    a.put_proxy(REPLACEMENT);
    assert_eq!(a.sync()["sync_effect"], "uploaded");
    assert_eq!(b.sync()["sync_effect"], "received");
    a.assert_slots(true, true, true);
    b.assert_slots(true, true, true);
    assert_eq!(dav.head_puts(), before + 2);
}

#[test]
fn explicit_login_clear_and_concurrent_password_change_require_a_decision() {
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let dav = runtime.block_on(Dav::start(Behavior::default()));
    let a = Device::prepare(&dav);
    let b = Device::prepare(&dav);
    a.put_login(FIRST, true);
    join(&a, &b);

    a.put_login("", false);
    b.put_login(REPLACEMENT, false);
    let b_reference = b.disk()["hosts"][0]["password"].clone();
    assert_eq!(b.sync()["sync_effect"], "uploaded");
    let before = dav.head_puts();
    let plan = a.plan("sync");
    let conflicts = plan["conflicts"].as_array().unwrap();
    assert_eq!(conflicts.len(), 1, "{plan}");
    assert_eq!(conflicts[0]["reason"], "credential_changed");
    assert_eq!(a.apply(&plan, json!([]))["status"], "partial");
    a.assert_slots(false, false, false);
    assert_eq!(b.disk()["hosts"][0]["password"], b_reference);
    assert_eq!(dav.head_puts(), before);

    let retry = a.plan("sync");
    let conflict = &retry["conflicts"][0]["conflict_id"];
    let result = a.apply(
        &retry,
        json!([{
            "conflict_id": conflict, "choice": {"type": "keep_local"},
        }]),
    );
    assert_eq!(result["status"], "completed", "{result}");
    assert_eq!(b.sync()["sync_effect"], "received");
    a.assert_slots(false, false, false);
    b.assert_slots(false, false, false);
    assert_eq!(dav.head_puts(), before + 1);
}

#[test]
fn missing_corrupt_or_locked_login_and_failed_writes_do_not_publish_a_clear() {
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let dav = runtime.block_on(Dav::start(Behavior::default()));
    let mut a = Device::prepare(&dav);
    let b = Device::prepare(&dav);
    a.put_login(FIRST, true);
    join(&a, &b);
    let before = dav.head_puts();
    let hosts = a.daemon.dir.join("hosts.json");
    let vault = a.daemon.dir.join("secrets.enc");
    let state = || (fs::read(&hosts).unwrap(), fs::read(&vault).unwrap());
    let original = state();

    // Fail reserving the business write's output. Both sides of the pair
    // must be intact, and the same ordinary edit must succeed once retried.
    let obstruction = a
        .daemon
        .dir
        .join(format!("hosts.json.tmp.{}", a.daemon.child.id()));
    fs::write(&obstruction, []).unwrap();
    let clear = || Device::login_edit("", false);
    let rejected = a.call(Method::PUT, "/hosts", clear());
    assert!(!rejected.status().is_success());
    assert_eq!(state(), original);
    fs::remove_file(obstruction).unwrap();
    a.put_login("", false);
    a.assert_slots(false, false, false);

    // Simulate a configuration with neither reference nor explicit intent.
    // An empty slot alone should accept the unchanged remote value.
    let mut missing = a.disk();
    missing["hosts"][0]
        .as_object_mut()
        .unwrap()
        .remove("_password_cleared_for");
    fs::write(&hosts, serde_json::to_vec_pretty(&missing).unwrap()).unwrap();
    let plan = a.plan("sync");
    assert_eq!(plan["changes"]["published"], 0, "{plan}");
    assert_eq!(a.apply(&plan, json!([]))["sync_effect"], "received");
    a.assert_slots(true, false, false);
    assert_eq!(dav.head_puts(), before);

    let valid_hosts = fs::read(&hosts).unwrap();
    let mut corrupt = a.disk();
    corrupt["hosts"][0]["password"] = json!("$agent2ssh-secret$:malformed");
    fs::write(&hosts, serde_json::to_vec_pretty(&corrupt).unwrap()).unwrap();
    let corrupted = state();
    let plan = a.plan("sync");
    assert_eq!(plan["changes"]["published"], 0, "{plan}");
    assert!(!a.call(Method::PUT, "/hosts", clear()).status().is_success());
    assert_eq!(state(), corrupted);
    fs::write(&hosts, valid_hosts).unwrap();

    a.restart_locked();
    let locked = state();
    assert_eq!(a.call(Method::PUT, "/hosts", clear()).status(), 409);
    assert_eq!(state(), locked);
    assert_eq!(dav.head_puts(), before);
    a.restart();
    a.put_login("", false);
    assert_eq!(a.sync()["sync_effect"], "uploaded");
    assert_eq!(b.sync()["sync_effect"], "received");
    a.assert_slots(false, false, false);
    b.assert_slots(false, false, false);
    assert_eq!(dav.head_puts(), before + 1);
}
