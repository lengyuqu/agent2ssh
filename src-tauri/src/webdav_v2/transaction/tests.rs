use super::*;
use crate::{
    secrets::{self, PortableSecretSlot, PortableSecretStore},
    types::{AppConfig, HostProfile},
    webdav_v2::state,
};
use serde_json::{json, Value};
use std::{
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

const ROLE: &str = "A2S_WDV_CRASH_ROLE";
const KILL_POINT: &str = "A2S_WDV_TEST_CHECKPOINT";
const MASTER: &str = "wdv-fixture-only-master";
const OLD_PASSWORD: &str = "wdv-fixture-credential-before";
const NEW_PASSWORD: &str = "wdv-fixture-credential-after";
const NEW_PRIVATE: &[u8] = b"wdv-fixture-secret-key-bytes-after";
const OLD_PRIVATE: &[u8] = b"wdv-fixture-secret-key-bytes-before";
const BEFORE: &[u8] = b"{\"label\":\"fixture-before\"}";
const AFTER: &[u8] = b"{\"label\":\"fixture-after\"}";
const STATE_KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const STATE_VALUE: &str = "wdv-fixture-private-target-state";

pub(super) fn checkpoint(stage: &str) -> anyhow::Result<()> {
    // The fixture runs in its own process. Fail just one staged write so
    // the durable rollback can proceed, including on a second writer start.
    if stage == "staged-hosts.json" {
        use std::sync::atomic::{AtomicBool, Ordering};
        static FAILED: AtomicBool = AtomicBool::new(false);
        let fault = match std::env::var(ROLE).as_deref() {
            Ok("disk-full") => Some(std::io::ErrorKind::StorageFull),
            Ok("permission-denied") => Some(std::io::ErrorKind::PermissionDenied),
            _ => None,
        };
        if let Some(kind) = fault {
            if !FAILED.swap(true, Ordering::SeqCst) {
                return Err(std::io::Error::from(kind).into());
            }
        }
    }
    if std::env::var(KILL_POINT).as_deref() == Ok(stage) {
        let root = store::config_dir()?;
        fs::write(root.join("checkpoint.tmp"), stage)?;
        fs::rename(root.join("checkpoint.tmp"), root.join("checkpoint"))?;
        loop {
            thread::park();
        }
    }
    Ok(())
}

fn operation() -> OperationId {
    OperationId::try_from(Uuid::from_u128(12)).unwrap()
}

fn read(path: &Path) -> Option<Vec<u8>> {
    fs::read(path).ok()
}

fn seed(root: &Path) {
    secrets::unlock_or_init(MASTER).unwrap();
    store::save_config(&AppConfig {
        hosts: vec![HostProfile {
            name: "probe".to_owned(),
            host: "192.0.2.19".to_owned(),
            password: Some(OLD_PASSWORD.to_owned()),
            ..HostProfile::default()
        }],
        ..AppConfig::default()
    })
    .unwrap();
    for name in ["host_context/profiles.json", "host_context/memory-v1.json"] {
        fs::write(root.join(name), BEFORE).unwrap();
    }
    fs::create_dir_all(root.join("keys")).unwrap();
    fs::write(root.join("keys/probe"), OLD_PRIVATE).unwrap();
    fs::write(root.join("keys/probe.pub"), BEFORE).unwrap();
    fs::write(root.join("snippets.json"), BEFORE).unwrap();
}

fn apply() -> Result<()> {
    secrets::unlock_or_init(MASTER).unwrap();
    commit_with_id(operation(), |root, writes| {
        let hosts = fs::read(root.join(HOSTS)).unwrap();
        let mut config: Value = serde_json::from_slice(&hosts).unwrap();
        let raw = fs::read(root.join(SECRETS)).unwrap();
        let mut credentials = PortableSecretStore::open(&raw).unwrap();
        let reference = credentials
            .seal(&PortableSecretSlot::Login("probe".to_owned()), NEW_PASSWORD)
            .unwrap();
        let (generation, sealed) = credentials.finish().unwrap().unwrap();
        config["hosts"][0]["password"] = json!(reference);
        config["hosts"][0]["host"] = json!("192.0.2.20");
        config["secrets_generation"] = json!(generation);
        writes.replace(HOSTS, serde_json::to_vec(&config).unwrap())?;
        writes.replace(SECRETS, sealed)?;
        writes.replace("keys/probe", NEW_PRIVATE.to_vec())?;
        writes.replace("keys/probe.pub", AFTER.to_vec())?;
        writes.replace("host_context/profiles.json", AFTER.to_vec())?;
        writes.replace("host_context/memory-v1.json", AFTER.to_vec())?;
        writes.remove("snippets.json")?;
        state::stage(writes, STATE_KEY, &STATE_VALUE)
    })
}

fn observe(root: &Path, new: bool) {
    fs::write(root.join("reader-entered"), b"1").unwrap();
    // Exercise the normally lock-free host reader before the credential
    // unlock or explicit snapshot can recover the transaction through a leaf.
    let first = store::load_config().unwrap();
    let endpoint = if new { "192.0.2.20" } else { "192.0.2.19" };
    assert_eq!(first.hosts[0].host, endpoint);
    secrets::unlock_or_init(MASTER).unwrap();
    store::refresh_resolved_credentials();
    let after_unlock = store::load_config().unwrap();
    assert_eq!(
        after_unlock.hosts[0].password.as_deref(),
        Some(if new { NEW_PASSWORD } else { OLD_PASSWORD })
    );
    with_local_snapshot(|root| {
        let config = read(&root.join(HOSTS)).unwrap();
        assert_eq!(
            config_pair::verify_hosts_restore(&config),
            config_pair::RestoreVerdict::Allowed
        );
        let primary = if new { NEW_PRIVATE } else { OLD_PRIVATE };
        let config = if new { AFTER } else { BEFORE };
        assert_eq!(read(&root.join("keys/probe")).as_deref(), Some(primary));
        for name in [
            "keys/probe.pub",
            "host_context/profiles.json",
            "host_context/memory-v1.json",
        ] {
            assert_eq!(read(&root.join(name)).as_deref(), Some(config));
        }
        assert_eq!(read(&root.join("snippets.json")).is_none(), new);
        assert_eq!(
            state::read::<String>(root, STATE_KEY)?.as_deref(),
            new.then_some(STATE_VALUE)
        );
        Ok(())
    })
    .unwrap();
}

#[test]
fn child() {
    let Ok(role) = std::env::var(ROLE) else {
        return;
    };
    let root = store::config_dir().unwrap();
    match role.as_str() {
        "seed" => seed(&root),
        "apply" => apply().unwrap(),
        "remove-bound" => {
            secrets::unlock_or_init(MASTER).unwrap();
            crate::core::remove_unreferenced_host_core("probe").unwrap();
        }
        "removed" => {
            recover().unwrap();
            secrets::unlock_or_init(MASTER).unwrap();
            assert!(store::load_config().unwrap().hosts.is_empty());
            assert!(!secrets::secret_exists(&secrets::host_account("probe")));
            let bindings: Value =
                serde_json::from_slice(&fs::read(root.join("host_context/bindings.json")).unwrap())
                    .unwrap();
            let events: Value = serde_json::from_slice(
                &fs::read(root.join("webdav-v2/removed-connections.json")).unwrap(),
            )
            .unwrap();
            assert!(bindings["records"].as_object().unwrap().is_empty());
            assert_eq!(events.as_object().unwrap().len(), 1);
        }
        "disk-full" | "permission-denied" => assert_eq!(apply(), Err(Error::LocalRecoveryRequired)),
        "old" => observe(&root, false),
        "new" => observe(&root, true),
        "recover" => recover().unwrap(),
        "undo" => undo(operation()).unwrap(),
        "stale-undo" => assert_eq!(undo(operation()), Err(Error::PlanStale)),
        "bad-tag" => {
            let result = commit(|root, writes| {
                let raw = fs::read(root.join(HOSTS)).unwrap();
                let mut hosts: Value = serde_json::from_slice(&raw).unwrap();
                hosts["hosts"][0]["password"] =
                    json!(secrets::tagged_secret_ref("AAAAAAAAAAAAAAAAAAAAAA"));
                writes.replace(HOSTS, serde_json::to_vec(&hosts).unwrap())
            });
            assert_eq!(result, Err(Error::LocalRecoveryRequired));
        }
        _ => panic!("unknown test role"),
    }
}

fn command(root: &Path, role: &str) -> Command {
    let mut command = Command::new(std::env::current_exe().unwrap());
    command
        .args([
            "--exact",
            "webdav_v2::transaction::tests::child",
            "--nocapture",
        ])
        .env(ROLE, role)
        .env_remove(KILL_POINT)
        .env(store::CONFIG_DIR_ENV, root)
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    command
}

fn run(root: &Path, role: &str) {
    let output = command(root, role).output().unwrap();
    assert!(
        output.status.success() && String::from_utf8_lossy(&output.stdout).contains("1 passed"),
        "{role}: {}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

fn wait_for(root: &Path, marker: &str, process: &mut Child) {
    let deadline = Instant::now() + Duration::from_secs(30);
    while !root.join(marker).exists() {
        if process.try_wait().unwrap().is_some() || Instant::now() >= deadline {
            let _ = process.kill();
            let _ = process.wait();
            panic!("subprocess did not reach {marker}");
        }
        thread::sleep(Duration::from_millis(10));
    }
}

fn interrupt(root: &Path, role: &str, stage: &str) -> Child {
    let mut process = command(root, role).env(KILL_POINT, stage).spawn().unwrap();
    wait_for(root, "checkpoint", &mut process);
    assert_eq!(fs::read_to_string(root.join("checkpoint")).unwrap(), stage);
    process
}

fn kill(process: &mut Child) {
    process.kill().unwrap();
    assert!(!process.wait().unwrap().success());
}

fn fixture() -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    run(root.path(), "seed");
    root
}

fn assert_no_cleartext_in_journal(root: &Path) {
    for entry in fs::read_dir(root.join(DIRECTORY)).unwrap() {
        let bytes = fs::read(entry.unwrap().path()).unwrap();
        for marker in [
            NEW_PASSWORD.as_bytes(),
            NEW_PRIVATE,
            OLD_PRIVATE,
            STATE_VALUE.as_bytes(),
        ] {
            assert!(!bytes.windows(marker.len()).any(|window| window == marker));
        }
    }
}

#[test]
fn killed_after_each_resource_replays_once() {
    for stage in [
        "journal",
        "staged-probe",
        "published-0",
        "published-1",
        "published-2",
        "published-3",
        "published-4",
        "published-5",
        "published-6",
        "published-7",
        "visible",
    ] {
        let fixture = fixture();
        let root = fixture.path();
        let mut writer = interrupt(root, "apply", stage);
        kill(&mut writer);
        assert_no_cleartext_in_journal(root);
        #[cfg(unix)]
        if stage == "staged-probe" {
            use std::os::unix::fs::PermissionsExt;
            let staged = fs::read_dir(root.join("keys"))
                .unwrap()
                .map(|entry| entry.unwrap())
                .find(|entry| entry.file_name().to_string_lossy().starts_with(".wdv2-"))
                .unwrap();
            assert_eq!(
                staged.metadata().unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        run(root, "new");
        assert!(fs::read_dir(root.join("keys")).unwrap().all(|entry| {
            !entry
                .unwrap()
                .file_name()
                .to_string_lossy()
                .starts_with(".wdv2-")
        }));
        let first = fs::read(root.join(DIRECTORY).join(CONTROL)).unwrap();
        run(root, "new");
        assert_eq!(fs::read(root.join(DIRECTORY).join(CONTROL)).unwrap(), first);
    }
}

#[test]
fn rollover_uses_independent_prior_image_when_candidate_is_lost() {
    let fixture = fixture();
    let root = fixture.path();
    let mut writer = interrupt(root, "apply", "published-3");
    kill(&mut writer);
    fs::remove_file(root.join("checkpoint")).unwrap();
    let pending = read_control(root).unwrap().pending.unwrap();
    fs::remove_file(root.join(pack_path(pending.pack, "after"))).unwrap();
    let mut recovery = interrupt(root, "recover", "rollback-journal");
    kill(&mut recovery);
    run(root, "old");
    let completed = fs::read(root.join(DIRECTORY).join(CONTROL)).unwrap();
    run(root, "old");
    assert_eq!(
        fs::read(root.join(DIRECTORY).join(CONTROL)).unwrap(),
        completed
    );
}

#[test]
fn concurrent_reader_waits_and_then_sees_a_complete_generation() {
    let fixture = fixture();
    let root = fixture.path();
    let mut writer = interrupt(root, "apply", "published-2");
    let mut reader = command(root, "new").spawn().unwrap();
    wait_for(root, "reader-entered", &mut reader);
    thread::sleep(Duration::from_millis(150));
    assert!(reader.try_wait().unwrap().is_none());
    kill(&mut writer);
    let result = reader.wait_with_output().unwrap();
    assert!(result.status.success(), "{:?}", result);
}

#[test]
fn undo_revalidates_every_written_resource_and_rolls_back_privately() {
    let fixture = fixture();
    let root = fixture.path();
    run(root, "apply");
    let cached = fs::read(root.join("keys/probe")).unwrap();
    fs::write(root.join("keys/probe"), b"new local edit").unwrap();
    run(root, "stale-undo");
    assert_eq!(
        fs::read(root.join("keys/probe")).unwrap(),
        b"new local edit"
    );
    fs::write(root.join("keys/probe"), cached).unwrap();
    let mut undo = interrupt(root, "undo", "published-3");
    kill(&mut undo);
    run(root, "old");
    run(root, "stale-undo");
}

#[test]
fn mismatched_pair_never_gets_a_publication_journal() {
    let fixture = fixture();
    let root = fixture.path();
    run(root, "bad-tag");
    assert!(!root.join(DIRECTORY).join(CONTROL).exists());
    run(root, "old");
}

#[test]
fn staged_storage_errors_restore_the_old_pair_and_allow_a_retry() {
    for role in ["disk-full", "permission-denied"] {
        let fixture = fixture();
        let root = fixture.path();
        run(root, role);
        run(root, "recover");
        run(root, "old");
        run(root, "apply");
        run(root, "new");
    }
}

#[test]
fn bound_deletion_recovers_credential_host_binding_and_removal_together() {
    for point in [
        "published-0",
        "published-1",
        "staged-removed-connections.json",
    ] {
        let fixture = fixture();
        let root = fixture.path();
        // Match a joined installation: the journal key precedes the state directory.
        local_key(root, true).unwrap();
        fs::create_dir_all(root.join(state::DIRECTORY)).unwrap();
        let before: Value =
            serde_json::from_slice(&read(&root.join("host_context/bindings.json")).unwrap())
                .unwrap();
        let (id, record) = before["records"]
            .as_object()
            .unwrap()
            .iter()
            .next()
            .unwrap();
        let mut writer = interrupt(root, "remove-bound", point);
        kill(&mut writer);
        run(root, "removed");
        let file = root.join("webdav-v2/removed-connections.json");
        let once = fs::read(&file).unwrap();
        let events: Value = serde_json::from_slice(&once).unwrap();
        assert_eq!(events[id]["binding"], record["binding"]);
        run(root, "removed");
        assert_eq!(fs::read(file).unwrap(), once);
    }
}
