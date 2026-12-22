//! Real CLI processes, with an isolated OS store. Never call the user's keychain.
#![cfg(unix)]

use serde_json::Value;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::Command;

fn cli(root: &Path, profile: &str) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_agent2ssh"));
    cmd.env("AGENT2SSH_CONFIG_DIR", root.join(profile))
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env_remove("AGENT2SSH_AUTO_UNLOCK")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .env("MOCK_KEYS", root)
        .env("PATH", root);
    cmd
}

fn keychain(root: &Path) {
    for tool in ["security", "secret-tool"] {
        let path = root.join(tool);
        std::fs::write(
            &path,
            r#"#!/bin/sh
case "$1" in
  add-generic-password) printf '%s' "$7" > "$MOCK_KEYS/os-$5" ;;
  find-generic-password) /bin/cat "$MOCK_KEYS/os-$5" ;;
  store) /bin/cat > "$MOCK_KEYS/os-$6" ;;
  lookup) /bin/cat "$MOCK_KEYS/os-$5" ;;
  *) exit 1 ;;
esac
"#,
        )
        .unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
}

fn status(cmd: &mut Command) -> Value {
    let out = cmd.args(["secrets", "status", "--json"]).output().unwrap();
    assert!(out.status.success());
    serde_json::from_slice(&out.stdout).unwrap()
}

fn add(cmd: &mut Command, alias: &str) -> bool {
    cmd.args([
        "host",
        "add",
        alias,
        "--host",
        "127.0.0.1",
        "--password",
        "synthetic-only",
    ])
    .output()
    .unwrap()
    .status
    .success()
}

#[test]
fn netcatty_import_accepts_tagged_passwords_on_first_save_and_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    keychain(root);
    let backup = root.join("backup.json");
    let marker = "synthetic-import-only";
    for alias in ["first", "second"] {
        let payload = serde_json::json!({
            "hosts": [{"id": alias, "label": alias, "hostname": "127.0.0.1",
                       "username": "fixture", "password": marker}],
            "snippets": [{"id": alias, "label": alias, "command": "echo ok"}]
        });
        std::fs::write(&backup, payload.to_string()).unwrap();
        let out = cli(root, "import")
            .args(["host", "import-netcatty"])
            .arg(&backup)
            .arg("--json")
            .output()
            .unwrap();
        assert!(out.status.success(), "import failed for {alias}");
        let report: Value = serde_json::from_slice(&out.stdout).unwrap();
        assert_eq!(report["passwordsSealed"], 1);
        assert_eq!(report["snippetsImported"], serde_json::json!([alias]));
        assert_eq!(status(&mut cli(root, "import"))["unlocked"], true);
    }
    let disk = std::fs::read_to_string(root.join("import/hosts.json")).unwrap();
    assert!(!disk.contains(marker));
    let config: Value = serde_json::from_str(&disk).unwrap();
    let hosts = config["hosts"].as_array().unwrap();
    assert_eq!(hosts.len(), 2);
    for host in hosts {
        let reference = host["password"].as_str().unwrap();
        assert!(reference.starts_with("$agent2ssh-secret$:"));
    }
}

#[test]
fn os_slots_are_independent_and_read_only_commands_do_not_create_stores() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    keychain(root);
    for profile in ["a", "b"] {
        assert_eq!(status(&mut cli(root, profile))["initialized"], false);
        assert!(!root.join(profile).join("secrets.enc").exists());
        assert!(add(&mut cli(root, profile), "first"));
        assert!(!std::fs::read_dir(root.join(profile))
            .unwrap()
            .flatten()
            .any(|p| p.path().extension().is_some_and(|ext| ext == "key")));
    }
    for profile in ["a", "b"] {
        assert_eq!(status(&mut cli(root, profile))["unlocked"], true);
        assert!(add(&mut cli(root, profile), "second"));
    }
}

#[test]
fn fallback_survives_restart_and_missing_key_never_replaces_store() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let dir = root.join("profile");
    assert!(add(&mut cli(root, "profile"), "one"));
    let key = std::fs::read_dir(&dir)
        .unwrap()
        .flatten()
        .map(|e| e.path())
        .find(|p| p.extension().is_some_and(|ext| ext == "key"))
        .unwrap();
    assert_eq!(
        std::fs::metadata(&key).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(status(&mut cli(root, "profile"))["unlocked"], true);
    assert!(add(&mut cli(root, "profile"), "two"));
    let snapshot =
        || ["hosts.json", "secrets.enc"].map(|f| std::fs::read_to_string(dir.join(f)).unwrap());
    let before = snapshot();
    assert!(before.iter().all(|s| !s.contains("synthetic-only")));
    std::fs::rename(&key, root.join("saved")).unwrap();
    assert_eq!(status(&mut cli(root, "profile"))["unlocked"], false);
    assert!(!add(&mut cli(root, "profile"), "three"));
    assert_eq!(before, snapshot());
    std::fs::rename(root.join("saved"), key).unwrap();
    assert_eq!(status(&mut cli(root, "profile"))["unlocked"], true);
}

#[test]
fn legacy_recovery_requires_the_original_password_only_once() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let command = || cli(root, "old");
    assert!(add(
        command()
            .env("AGENT2SSH_AUTO_UNLOCK", "0")
            .env("AGENT2SSH_MASTER_PASSWORD", "fixture-only"),
        "original"
    ));
    let original = std::fs::read(root.join("old/secrets.enc")).unwrap();
    assert_eq!(status(&mut command())["unlocked"], false);
    assert_eq!(
        status(command().env("AGENT2SSH_MASTER_PASSWORD", "wrong"))["unlocked"],
        false
    );
    assert_eq!(status(&mut command())["unlocked"], false);
    assert_eq!(
        status(command().env("AGENT2SSH_MASTER_PASSWORD", "fixture-only"))["unlocked"],
        true
    );
    assert_eq!(status(&mut command())["unlocked"], true);
    assert_eq!(
        std::fs::read(root.join("old/secrets.enc")).unwrap(),
        original
    );
    assert!(add(&mut command(), "another"));
}

#[test]
fn old_global_key_is_migrated_without_destroying_it_or_requiring_a_password() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    keychain(root);
    assert!(add(
        cli(root, "legacy").env("AGENT2SSH_MASTER_PASSWORD", "fixture-only"),
        "saved"
    ));
    let slot = std::fs::read_dir(root)
        .unwrap()
        .flatten()
        .map(|e| e.path())
        .find(|p| p.file_name().unwrap().to_string_lossy().starts_with("os-"))
        .unwrap();
    let legacy = root.join(if cfg!(target_os = "macos") {
        "os-agent2ssh autounlock"
    } else {
        "os-autounlock"
    });
    std::fs::rename(&slot, &legacy).unwrap();
    assert_eq!(status(&mut cli(root, "legacy"))["unlocked"], true);
    assert!(slot.exists());
    assert!(legacy.exists());
    std::fs::remove_file(legacy).unwrap();
    assert_eq!(status(&mut cli(root, "legacy"))["unlocked"], true);
}
