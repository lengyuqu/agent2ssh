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

#[test]
fn netcatty_conflicting_aliases_have_one_disposition_and_repeat_without_duplicates() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    keychain(root);
    let config = root.join("reconcile");
    std::fs::create_dir_all(&config).unwrap();
    let original = serde_json::json!({"schema_version":1,"hosts":[
        {"name":"同名","host":"192.0.2.1","user":"original"},
        {"name":"bastion","host":"192.0.2.2","user":"jump"}
    ]});
    std::fs::write(config.join("hosts.json"), original.to_string()).unwrap();
    let backup = root.join("reconcile.json");
    let payload = serde_json::json!({"hosts":[
        {"id":"one","label":"同名","hostname":"192.0.2.10","username":"worker"},
        {"id":"two","label":"同名","hostname":"192.0.2.10","username":"other"},
        {"id":"jump","label":"bastion","hostname":"192.0.2.2","username":"jump"},
        {"id":"target","label":"目标","hostname":"192.0.2.20","username":"worker","hostChain":{"hostIds":["one"]}},
        {"id":"missing","label":"缺失依赖","hostname":"192.0.2.30","username":"worker","hostChain":{"hostIds":["absent"]}}
    ]});
    std::fs::write(&backup, payload.to_string()).unwrap();
    let run = |dry: bool| -> Value {
        let mut cmd = cli(root, "reconcile");
        cmd.args(["host", "import-netcatty"])
            .arg(&backup)
            .args(["--skip-credentials", "--json"]);
        if dry {
            cmd.arg("--dry-run");
        }
        let output = cmd.output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    };
    let before = std::fs::read(config.join("hosts.json")).unwrap();
    let preview = run(true);
    assert_eq!(std::fs::read(config.join("hosts.json")).unwrap(), before);
    assert_eq!(preview["hostsPlanned"], 5);
    assert_eq!(
        preview["hostsImported"],
        serde_json::json!(["同名-2", "同名-3", "目标", "缺失依赖"])
    );
    assert_eq!(
        preview["hostsSkippedExisting"],
        serde_json::json!(["bastion"])
    );
    assert!(preview["warnings"].to_string().contains("absent"));
    let applied = run(false);
    assert_eq!(applied["hostsImported"], preview["hostsImported"]);
    assert_eq!(
        applied["hostsSkippedExisting"],
        preview["hostsSkippedExisting"]
    );
    let saved: Value =
        serde_json::from_slice(&std::fs::read(config.join("hosts.json")).unwrap()).unwrap();
    let hosts = saved["hosts"].as_array().unwrap();
    assert_eq!(hosts.len(), 6);
    assert_eq!(
        hosts.iter().find(|h| h["name"] == "同名").unwrap()["host"],
        "192.0.2.1"
    );
    assert_eq!(
        hosts.iter().find(|h| h["name"] == "同名-3").unwrap()["user"],
        "other"
    );
    assert_eq!(
        hosts.iter().find(|h| h["name"] == "目标").unwrap()["jump_host"],
        "同名-2"
    );
    let again = run(false);
    assert_eq!(again["hostsImported"], serde_json::json!([]));
    assert_eq!(again["hostsSkippedExisting"].as_array().unwrap().len(), 5);
    let reread: Value =
        serde_json::from_slice(&std::fs::read(config.join("hosts.json")).unwrap()).unwrap();
    assert_eq!(reread["hosts"], saved["hosts"]);
}

#[test]
fn netcatty_preview_and_import_preserve_key_identity_and_jump_routes() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    keychain(root);
    let config = root.join("key-reconcile");
    let keys = config.join("keys");
    std::fs::create_dir_all(&keys).unwrap();
    std::fs::write(keys.join("shared"), "synthetic-old-private-key\n").unwrap();
    let imported_key = "synthetic-distinct-private-key\n";
    let external = root.join("external-key");
    std::fs::write(&external, "synthetic-referenced-key\n").unwrap();
    let seed = serde_json::json!({"schema_version":1,"hosts":[
        {"name":"old-hop","host":"192.0.2.1","user":"jump"},
        {"name":"service","host":"192.0.2.20","user":"worker","jump_host":"old-hop","key_path":keys.join("shared")},
        {"name":"gap-3","host":"192.0.2.30","user":"worker"}
    ]});
    std::fs::write(config.join("hosts.json"), seed.to_string()).unwrap();
    let backup = root.join("key-reconcile.json");
    let payload = serde_json::json!({"keys":[
        {"id":"k","label":"shared","privateKey":imported_key},
        {"id":"external","label":"external-reference","filePath":external}
    ],"hosts":[
        {"id":"new-hop","label":"new-hop","hostname":"192.0.2.2","username":"jump"},
        {"id":"service","label":"service","hostname":"192.0.2.20","username":"worker","identityFileId":"k","hostChain":{"hostIds":["new-hop"]}},
        {"id":"gap","label":"gap","hostname":"192.0.2.30","username":"worker"},
        {"id":"external","label":"reference","hostname":"192.0.2.40","username":"worker","identityFileId":"external"}
    ]});
    std::fs::write(&backup, payload.to_string()).unwrap();
    let run = |dry: bool| -> Value {
        let mut cmd = cli(root, "key-reconcile");
        cmd.args(["host", "import-netcatty"])
            .arg(&backup)
            .arg("--json");
        if dry {
            cmd.arg("--dry-run");
        }
        let output = cmd.output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    };
    let snapshot = || {
        std::fs::read_dir(&config)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect::<std::collections::BTreeSet<_>>()
    };
    let before = snapshot();
    let preview = run(true);
    assert_eq!(snapshot(), before, "preview created config/key lock files");
    assert_eq!(preview["keysWritten"], serde_json::json!(["shared-2"]));
    let dispositions = preview["hostsDispositions"].as_array().unwrap();
    assert_eq!(dispositions.len(), 4);
    assert_eq!(dispositions[1]["sourceId"], "service");
    assert_eq!(dispositions[1]["jumpAlias"], "new-hop");
    assert_eq!(dispositions[2]["disposition"], "skipped_existing");

    assert_eq!(
        preview["hostsImported"],
        serde_json::json!(["new-hop", "service-2", "reference"])
    );
    assert_eq!(
        preview["hostsSkippedExisting"],
        serde_json::json!(["gap-3"])
    );
    let applied = run(false);
    assert_eq!(applied["hostsImported"], preview["hostsImported"]);
    assert_eq!(applied["keysWritten"], preview["keysWritten"]);
    assert_eq!(applied["hostsDispositions"], preview["hostsDispositions"]);
    assert_eq!(
        std::fs::read_to_string(keys.join("shared")).unwrap(),
        "synthetic-old-private-key\n"
    );
    assert_eq!(
        std::fs::read_to_string(keys.join("shared-2")).unwrap(),
        imported_key
    );
    assert!(!keys.join("external-reference").exists());
    let saved: Value =
        serde_json::from_slice(&std::fs::read(config.join("hosts.json")).unwrap()).unwrap();
    let hosts = saved["hosts"].as_array().unwrap();
    let service = hosts
        .iter()
        .find(|host| host["name"] == "service-2")
        .unwrap();
    assert_eq!(service["jump_host"], "new-hop");
    assert_eq!(
        service["key_path"],
        serde_json::json!(keys.join("shared-2"))
    );
    assert_eq!(
        hosts
            .iter()
            .find(|host| host["name"] == "reference")
            .unwrap()["key_path"],
        serde_json::json!(external)
    );
    let repeated = run(false);
    assert_eq!(repeated["hostsImported"], serde_json::json!([]));
    assert_eq!(repeated["keysWritten"], serde_json::json!([]));
    assert_eq!(
        repeated["keysSkippedExisting"],
        serde_json::json!(["shared-2"])
    );
}

#[test]
fn netcatty_concurrent_imports_do_not_overwrite_the_same_new_alias_or_key() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    keychain(root);
    let mut children = Vec::new();
    for i in [1, 2] {
        let file = root.join(format!("source-{i}.json"));
        std::fs::write(&file,serde_json::json!({"keys":[{"id":"key","label":"shared","privateKey":format!("synthetic-key-{i}\n")}],"hosts":[{"id":"host","label":"shared","hostname":format!("192.0.2.{i}"),"username":"fixture","identityFileId":"key"}]}).to_string()).unwrap();
        let child = cli(root, "concurrent")
            .args(["host", "import-netcatty"])
            .arg(&file)
            .arg("--json")
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        children.push(child);
    }
    for child in children {
        let result = child.wait_with_output().unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
    }
    let config: Value =
        serde_json::from_slice(&std::fs::read(root.join("concurrent/hosts.json")).unwrap())
            .unwrap();
    let hosts = config["hosts"].as_array().unwrap();
    assert_eq!(hosts.len(), 2);
    for host in hosts {
        let i = host["host"].as_str().unwrap().rsplit('.').next().unwrap();
        assert_eq!(
            std::fs::read_to_string(host["key_path"].as_str().unwrap()).unwrap(),
            format!("synthetic-key-{i}\n")
        );
    }
}
