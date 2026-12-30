//! Fresh library processes exercise the same storage calls the native daemon
//! adapter will use. The current release has no wire method for these writes.
#![cfg(unix)]

use std::{fs, path::Path, process::Command};

use agent2ssh::{
    config_pair::{self, RestoreVerdict},
    config_repair,
    connection::connection_identity,
    core::{self, HostWriteError},
    privilege_contract::{
        CredentialStateV1, HostPrivilegeStateV1, HostPrivilegeUpdateV1, SuPasswordActionV1,
    },
    secrets, store,
    types::HostProfile,
    webdav_sync,
};
use serde_json::Value;
use zeroize::Zeroizing;

const FIRST_SU: &str = "AUTH05_SYNTHETIC_SU_INITIAL";
const NEXT_SU: &str = "AUTH05_SYNTHETIC_SU_REPLACEMENT";
const LOGIN: &str = "AUTH05_SYNTHETIC_LOGIN_INITIAL";
const NEXT_LOGIN: &str = "AUTH05_SYNTHETIC_LOGIN_REPLACEMENT";
const ALIAS: &str = "auth05-fixture";
const SU_ACCOUNT: &str = "host-su-root:auth05-fixture";

fn isolated<'a>(command: &'a mut Command, dir: &Path) -> &'a mut Command {
    // The empty PATH makes native secret-store commands unavailable. The
    // automatic key uses its real owner-only local fallback in this directory.
    command
        .env("AGENT2SSH_CONFIG_DIR", dir)
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("PATH", dir)
        .env_remove("AGENT2SSH_AUTO_UNLOCK")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .env_remove("DYLD_INSERT_LIBRARIES")
}

fn worker(dir: &Path, stage: &str) -> Command {
    let mut command = Command::new(std::env::current_exe().unwrap());
    isolated(&mut command, dir)
        .env("AGENT2SSH_AUTH05_TEST_STAGE", stage)
        .args(["--exact", "storage_worker", "--nocapture"]);
    command
}

fn finish(command: &mut Command) {
    let out = command.output().unwrap();
    for marker in [FIRST_SU, NEXT_SU, LOGIN, NEXT_LOGIN] {
        assert!(!String::from_utf8_lossy(&out.stderr).contains(marker));
        assert!(!String::from_utf8_lossy(&out.stdout).contains(marker));
    }
    assert!(
        out.status.success(),
        "{}\n{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
}

fn run(dir: &Path, stage: &str) {
    finish(&mut worker(dir, stage));
}

fn fixture(name: &str) -> HostProfile {
    HostProfile {
        name: name.into(),
        host: "auth05-fixture.invalid".into(),
        user: Some("fixture-user".into()),
        group: "default".into(),
        ..HostProfile::default()
    }
}

fn current(name: &str) -> HostProfile {
    core::list_hosts_core()
        .unwrap()
        .into_iter()
        .find(|host| host.name == name)
        .unwrap()
}

fn state(name: &str) -> HostPrivilegeStateV1 {
    core::host_privilege_state_core(name).unwrap()
}

fn update(state: &HostPrivilegeStateV1, action: SuPasswordActionV1) -> HostPrivilegeUpdateV1 {
    HostPrivilegeUpdateV1 {
        expected_revision: state.revision.clone(),
        su_password: Some(action),
    }
}

fn disk(dir: &Path) -> Value {
    serde_json::from_slice(&fs::read(dir.join("hosts.json")).unwrap()).unwrap()
}

fn replace(name: &str, replacement: &str) -> HostPrivilegeStateV1 {
    core::update_host_su_password_core(
        name,
        &update(&state(name), SuPasswordActionV1::Replace),
        Some(Zeroizing::new(replacement.to_owned())),
    )
    .unwrap()
}

fn assert_no_markers(bytes: &[u8]) {
    for marker in [FIRST_SU, NEXT_SU, LOGIN, NEXT_LOGIN] {
        assert!(!bytes
            .windows(marker.len())
            .any(|window| window == marker.as_bytes()));
    }
}

#[test]
fn first_save_restart_revision_and_legacy_operations() {
    let dir = tempfile::tempdir().unwrap();
    run(dir.path(), "create");
    run(dir.path(), "edit");
    finish(worker(dir.path(), "locked").env("AGENT2SSH_AUTO_UNLOCK", "0"));
    run(dir.path(), "lifecycle");
    for entry in fs::read_dir(dir.path()).unwrap().flatten() {
        if entry.file_type().unwrap().is_file() {
            assert_no_markers(&fs::read(entry.path()).unwrap());
        }
    }
}

#[test]
fn mismatch_cross_profile_check_and_explicit_paired_recovery() {
    let source = tempfile::tempdir().unwrap();
    let other = tempfile::tempdir().unwrap();
    run(source.path(), "create");
    run(other.path(), "create");
    let prior = fs::read(source.path().join("hosts.json")).unwrap();
    // Include the same alias and endpoint, but a different independently
    // generated local tag. Sync and host lookup must never guess by alias.
    fs::write(other.path().join("foreign-hosts.json"), &prior).unwrap();
    run(other.path(), "foreign");
    run(source.path(), "replace");
    fs::write(source.path().join("hosts.json"), prior).unwrap();
    run(source.path(), "restore");
    run(source.path(), "available");
}

#[test]
fn legacy_whole_file_rewrite_needs_explicit_recovery() {
    let dir = tempfile::tempdir().unwrap();
    run(dir.path(), "create");
    // Model the previous version's serde whole-file write, which discards
    // unfamiliar keys. A previously deployed client cannot round-trip this key.
    let mut old_file = disk(dir.path());
    old_file["hosts"][0]
        .as_object_mut()
        .unwrap()
        .remove("su_password");
    fs::write(
        dir.path().join("hosts.json"),
        serde_json::to_vec(&old_file).unwrap(),
    )
    .unwrap();
    run(dir.path(), "restore");
    run(dir.path(), "available");
}

#[test]
fn two_processes_with_the_same_revision_cannot_both_replace() {
    let dir = tempfile::tempdir().unwrap();
    run(dir.path(), "create");
    let first = worker(dir.path(), "race-first").spawn().unwrap();
    let second = worker(dir.path(), "race-second").spawn().unwrap();
    for child in [first, second] {
        assert!(child.wait_with_output().unwrap().status.success());
    }
    let results = ["race-first", "race-second"]
        .map(|stage| fs::read_to_string(dir.path().join(format!("{stage}.result"))).unwrap());
    assert_eq!(
        results.iter().filter(|result| *result == "saved").count(),
        1
    );
    assert_eq!(
        results
            .iter()
            .filter(|result| *result == "conflict")
            .count(),
        1
    );
    run(dir.path(), "available");
}

#[cfg(target_os = "macos")]
#[test]
fn interrupted_su_replacement_recovers_the_matching_pair() {
    use std::{
        os::unix::process::ExitStatusExt,
        time::{Duration, Instant},
    };

    let hook = tempfile::tempdir().unwrap();
    let dylib = hook.path().join("interpose.dylib");
    let status = Command::new("clang")
        .args(["-dynamiclib", "-o"])
        .arg(&dylib)
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/crash_hook.c"))
        .status()
        .unwrap();
    assert!(status.success());
    for (stage, committed) in [("before-restore-secrets", false), ("before-rename", true)] {
        let dir = tempfile::tempdir().unwrap();
        run(dir.path(), "create");
        let before = disk(dir.path());
        let mut child = worker(dir.path(), "replace")
            .env("DYLD_INSERT_LIBRARIES", &dylib)
            .env("A2S_HOOK_STAGE", stage)
            .env("A2S_HOOK_DIR", hook.path())
            .spawn()
            .unwrap();
        let fired = hook.path().join(format!("{stage}.fired"));
        let deadline = Instant::now() + Duration::from_secs(20);
        while !fired.exists() && Instant::now() < deadline && child.try_wait().unwrap().is_none() {
            std::thread::sleep(Duration::from_millis(20));
        }
        let _ = child.kill();
        assert_eq!(child.wait().unwrap().signal(), Some(9));
        assert!(fired.exists(), "fault injection did not reach {stage}");
        assert_eq!(
            disk(dir.path()),
            before,
            "hosts file changed before recovery"
        );
        assert!(dir.path().join(".commit.json").exists());
        run(
            dir.path(),
            if committed {
                "webdav-recover"
            } else {
                "available"
            },
        );
        assert!(!dir.path().join(".commit.json").exists());
        assert_eq!(disk(dir.path()) != before, committed);
    }
}

#[test]
fn storage_worker() {
    let Ok(stage) = std::env::var("AGENT2SSH_AUTH05_TEST_STAGE") else {
        return;
    };
    let dir = store::config_dir().unwrap();
    match stage.as_str() {
        "create" => {
            assert!(!secrets::is_initialized());
            let mut host = fixture(ALIAS);
            host.password = Some(LOGIN.into());
            let created =
                core::create_host_with_privilege_core(host, Some(Zeroizing::new(FIRST_SU.into())))
                    .unwrap();
            assert_eq!(created.su_password, CredentialStateV1::Configured);
            let snapshots =
                ["hosts.json", "secrets.enc"].map(|file| fs::read(dir.join(file)).unwrap());
            let conflict = core::create_host_with_privilege_core(
                fixture(ALIAS),
                Some(Zeroizing::new(NEXT_SU.into())),
            )
            .unwrap_err();
            assert!(matches!(
                conflict.downcast_ref::<HostWriteError>(),
                Some(HostWriteError::Conflict(_))
            ));
            assert_eq!(
                snapshots,
                ["hosts.json", "secrets.enc"].map(|file| fs::read(dir.join(file)).unwrap())
            );
            for snapshot in &snapshots {
                assert_no_markers(snapshot);
            }
            assert!(secrets::secret_exists(SU_ACCOUNT));
            assert!(secrets::get_secret(SU_ACCOUNT).is_none());
            assert!(!dir.join(".commit.json").exists());
            assert!(config_repair::discard_preview()
                .unwrap()
                .orphan_accounts
                .is_empty());
            assert!(agent2ssh::retag::scan().unwrap().legacy_entries.is_empty());
        }
        "edit" => {
            let before = state(ALIAS);
            assert_eq!(before.su_password, CredentialStateV1::Configured);
            let host = current(ALIAS);
            let identity = connection_identity(&host).unwrap();
            let public = host.clone().redacted_for_transport();
            assert_no_markers(&serde_json::to_vec(&public).unwrap());
            assert!(serde_json::to_value(public.clone())
                .unwrap()
                .get("su_password")
                .is_none());
            assert!(host.su_password.is_none());
            let disk_before = disk(&dir);
            let updated = replace(ALIAS, NEXT_SU);
            assert_ne!(updated.revision, before.revision);
            assert_eq!(identity, connection_identity(&current(ALIAS)).unwrap());
            let disk_after = disk(&dir);
            assert_eq!(
                disk_before["hosts"][0]["password"],
                disk_after["hosts"][0]["password"]
            );
            assert_ne!(
                disk_before["hosts"][0]["su_password"],
                disk_after["hosts"][0]["su_password"]
            );
            let stale = update(&before, SuPasswordActionV1::Clear);
            assert!(matches!(
                core::update_host_su_password_core(ALIAS, &stale, None)
                    .unwrap_err()
                    .downcast_ref::<HostWriteError>(),
                Some(HostWriteError::Conflict(_))
            ));
            let replace_update = update(&updated, SuPasswordActionV1::Replace);
            for invalid in ["", "$agent2ssh-secret$:invalid"] {
                assert!(core::update_host_su_password_core(
                    ALIAS,
                    &replace_update,
                    Some(Zeroizing::new(invalid.into()))
                )
                .is_err());
            }
            assert_eq!(state(ALIAS), updated);
            let mut legacy = public.clone();
            legacy.password = Some(NEXT_LOGIN.into());
            core::write_host_core(Some(ALIAS), Some(&public), legacy).unwrap();
            assert_ne!(state(ALIAS).revision, updated.revision);
            assert_ne!(identity, connection_identity(&current(ALIAS)).unwrap());
            assert!(current(ALIAS).password.as_deref() == Some(NEXT_LOGIN));
            assert_eq!(
                secrets::entry_tags().len(),
                2,
                "one login source plus one su entry"
            );
            assert_eq!(
                disk(&dir)["hosts"][0]["su_password"],
                disk_after["hosts"][0]["su_password"]
            );
            let export = serde_json::to_vec(&core::export_team_config().unwrap()).unwrap();
            assert_no_markers(&export);
            assert!(!String::from_utf8_lossy(&export).contains("su_password"));
            let files = webdav_sync::collect_sync_files().unwrap();
            assert!(files.iter().any(|file| file.path == "hosts.json"));
            assert!(!files.iter().any(|file| file.path == "secrets.enc"));
            let snapshot = webdav_sync::create_named_snapshot("auth05 synthetic").unwrap();
            assert!(snapshot.files.contains(&"hosts.json".into()));
            assert!(!snapshot.files.contains(&"secrets.enc".into()));
            webdav_sync::restore_config_snapshot(&snapshot.id).unwrap();
        }
        "locked" => {
            let before = disk(&dir)["hosts"][0]["su_password"].clone();
            assert_eq!(state(ALIAS).su_password, CredentialStateV1::Unavailable);
            let mut profile = current(ALIAS).redacted_for_transport();
            profile.tags.push("legacy edit".into());
            core::update_host_core(ALIAS, profile).unwrap();
            assert_eq!(disk(&dir)["hosts"][0]["su_password"], before);
            assert!(core::remove_host_core(ALIAS)
                .unwrap_err()
                .to_string()
                .contains("unlock"));
            assert_eq!(disk(&dir)["hosts"][0]["su_password"], before);
        }
        "lifecycle" => {
            let before = state(ALIAS);
            let original = current(ALIAS).redacted_for_transport();
            let mut clone = original.clone();
            clone.name = "auth05-clone".into();
            core::write_host_core(None, None, clone).unwrap();
            assert_eq!(
                state("auth05-clone").su_password,
                CredentialStateV1::NotConfigured
            );
            let mut renamed = original.clone();
            renamed.name = "auth05-renamed".into();
            let saved = core::update_host_with_privilege_core(
                ALIAS,
                &original,
                renamed,
                &update(&before, SuPasswordActionV1::Keep),
                None,
            )
            .unwrap();
            assert_eq!(saved.su_password, CredentialStateV1::Configured);
            assert!(!secrets::secret_exists(SU_ACCOUNT));
            assert!(secrets::secret_exists("host-su-root:auth05-renamed"));
            let mut rebound = current("auth05-renamed").redacted_for_transport();
            rebound.user = Some("new-login-account".into());
            core::update_host_core("auth05-renamed", rebound).unwrap();
            assert_eq!(
                state("auth05-renamed").su_password,
                CredentialStateV1::Unavailable
            );
            let replaced = replace("auth05-renamed", NEXT_SU);
            assert_eq!(replaced.su_password, CredentialStateV1::Configured);
            let cleared = core::update_host_su_password_core(
                "auth05-renamed",
                &update(&replaced, SuPasswordActionV1::Clear),
                None,
            )
            .unwrap();
            assert_eq!(cleared.su_password, CredentialStateV1::NotConfigured);
            assert!(!secrets::secret_exists("host-su-root:auth05-renamed"));
            replace("auth05-renamed", FIRST_SU);
            core::remove_host_core("auth05-renamed").unwrap();
            assert!(!secrets::secret_exists("host-su-root:auth05-renamed"));
            assert_eq!(
                core::create_host_with_privilege_core(fixture("auth05-renamed"), None)
                    .unwrap()
                    .su_password,
                CredentialStateV1::NotConfigured
            );
        }
        "replace" => {
            replace(ALIAS, NEXT_SU);
        }
        "available" => {
            assert_eq!(state(ALIAS).su_password, CredentialStateV1::Configured);
        }
        "webdav-recover" => {
            use agent2ssh::desktop_webdav::{desktop_apply_config_update, WebDavConfigUpdate};

            let config = desktop_apply_config_update(WebDavConfigUpdate {
                sync_password: Some("synthetic-webdav-password".into()),
                ..WebDavConfigUpdate::default()
            })
            .unwrap();
            assert!(config.sync_password_configured);
            assert_eq!(state(ALIAS).su_password, CredentialStateV1::Configured);
        }
        "foreign" => {
            let foreign = fs::read(dir.join("foreign-hosts.json")).unwrap();
            assert!(
                matches!(config_pair::verify_hosts_restore(&foreign), RestoreVerdict::Refused(reasons) if reasons.iter().any(|reason| reason.contains("su password")))
            );
            fs::write(dir.join("hosts.json"), foreign).unwrap();
            assert_eq!(state(ALIAS).su_password, CredentialStateV1::Unavailable);
        }
        "restore" => {
            assert_eq!(state(ALIAS).su_password, CredentialStateV1::Unavailable);
            let pair = config_repair::list_pairs().unwrap().pop().unwrap();
            let preview = config_repair::restore_preview(pair.index).unwrap();
            config_repair::apply_restore(&preview).unwrap();
            assert_eq!(state(ALIAS).su_password, CredentialStateV1::Configured);
        }
        "race-first" | "race-second" => {
            let before = state(ALIAS);
            fs::write(dir.join(format!("{stage}.ready")), []).unwrap();
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
            while !(dir.join("race-first.ready").exists() && dir.join("race-second.ready").exists())
            {
                assert!(
                    std::time::Instant::now() < deadline,
                    "credential edit race did not rendezvous"
                );
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            let result = core::update_host_su_password_core(
                ALIAS,
                &update(&before, SuPasswordActionV1::Replace),
                Some(Zeroizing::new(NEXT_SU.into())),
            );
            let outcome = match result {
                Ok(_) => "saved",
                Err(error)
                    if matches!(
                        error.downcast_ref::<HostWriteError>(),
                        Some(HostWriteError::Conflict(_))
                    ) =>
                {
                    "conflict"
                }
                Err(error) => panic!("unexpected edit error: {error:#}"),
            };
            fs::write(dir.join(format!("{stage}.result")), outcome).unwrap();
        }
        _ => panic!("unknown storage test stage"),
    }
}
