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

#[test]
fn batch4_netcatty_35_source_32_target_reconciles_every_record() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let config = root.join("batch4-reconcile");
    std::fs::create_dir_all(&config).unwrap();
    let mut source = Vec::new();
    let mut target = Vec::new();
    for index in 0..32 {
        let alias = format!("host-{index:02}");
        let address = format!("192.0.2.{}", index + 1);
        source.push(serde_json::json!({"id":format!("source-{index}"),"label":alias,"hostname":address,"username":"fixture"}));
        target.push(serde_json::json!({"name":alias,"host":address,"user":"fixture"}));
    }
    source.extend([
        serde_json::json!({"id":"extra-a","label":"host-01","hostname":"198.51.100.2","username":"fixture"}),
        serde_json::json!({"id":"extra-b","label":"host-02","hostname":"192.0.2.3","username":"different"}),
        serde_json::json!({"id":"extra-c","label":"缺失依赖","hostname":"198.51.100.3","username":"fixture","hostChain":{"hostIds":["not-in-backup"]}}),
    ]);
    let backup = root.join("35.json");
    std::fs::write(
        config.join("hosts.json"),
        serde_json::json!({"hosts":target}).to_string(),
    )
    .unwrap();
    std::fs::write(&backup, serde_json::json!({"hosts":source}).to_string()).unwrap();
    let run = |args: &[&str]| {
        let output = cli(root, "batch4-reconcile")
            .args(["host", "import-netcatty"])
            .arg(&backup)
            .args(["--skip-credentials", "--json"])
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };
    let initial = std::fs::read(config.join("hosts.json")).unwrap();
    let preview = run(&["--dry-run"]);
    assert_eq!(preview["hostsPlanned"], 35);
    assert_eq!(preview["hostsDispositions"].as_array().unwrap().len(), 35);
    assert_eq!(
        preview["hostsSkippedExisting"].as_array().unwrap().len(),
        32
    );
    assert_eq!(preview["hostsImported"].as_array().unwrap().len(), 3);
    assert!(preview["warnings"].to_string().contains("not-in-backup"));
    assert_eq!(std::fs::read(config.join("hosts.json")).unwrap(), initial);
    let apply = run(&["--expected-plan", preview["planToken"].as_str().unwrap()]);
    assert_eq!(apply["hostsDispositions"], preview["hostsDispositions"]);
    let reread: Value =
        serde_json::from_slice(&std::fs::read(config.join("hosts.json")).unwrap()).unwrap();
    assert_eq!(reread["hosts"].as_array().unwrap().len(), 35);
    assert_eq!(run(&[])["hostsImported"], serde_json::json!([]));
}

#[test]
fn batch4_incremental_preview_stale_target_selection_and_conflict_resolution() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let config = root.join("batch4-incremental");
    let backup = root.join("incremental.json");
    let mut payload = serde_json::json!({"hosts":[
        {"id":"a","label":"alpha","hostname":"192.0.2.1","username":"fixture"},
        {"id":"b","label":"beta","hostname":"192.0.2.2","username":"fixture"}
    ]});
    let save_source = |payload: &Value| std::fs::write(&backup, payload.to_string()).unwrap();
    save_source(&payload);
    let invoke = |args: &[&str]| {
        cli(root, "batch4-incremental")
            .args(["host", "import-netcatty"])
            .arg(&backup)
            .args(["--incremental", "--json"])
            .args(args)
            .output()
            .unwrap()
    };
    let run = |args: &[&str]| {
        let out = invoke(args);
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        serde_json::from_slice::<Value>(&out.stdout).unwrap()
    };
    let preview = run(&["--dry-run"]);
    assert!(!config.join("hosts.json").exists());
    let out = run(&["--expected-plan", preview["planToken"].as_str().unwrap()]);
    assert_eq!(out["hostsImported"], serde_json::json!(["alpha", "beta"]));
    let reread = || {
        serde_json::from_slice::<Value>(&std::fs::read(config.join("hosts.json")).unwrap()).unwrap()
    };
    let before = reread();
    assert_eq!(before["netcatty_origins"].as_object().unwrap().len(), 2);

    payload["hosts"][0]["hostname"] = serde_json::json!("192.0.2.10");
    save_source(&payload);
    let changed = run(&["--dry-run"]);
    assert_eq!(changed["hostsUpdated"], serde_json::json!(["alpha"]));
    assert_eq!(changed["hostsSkippedExisting"], serde_json::json!(["beta"]));
    let mut edited = reread();
    edited["hosts"][1]["owner"] = serde_json::json!("local-owner");
    std::fs::write(config.join("hosts.json"), edited.to_string()).unwrap();
    let stale = invoke(&["--expected-plan", changed["planToken"].as_str().unwrap()]);
    assert!(!stale.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&stale.stdout).unwrap()["error"]["code"],
        "import_plan_changed"
    );
    assert_eq!(reread(), edited);
    let renewed = run(&["--dry-run"]);
    run(&[
        "--expected-plan",
        renewed["planToken"].as_str().unwrap(),
        "--select",
        "0",
    ]);
    let applied = reread();
    assert_eq!(applied["hosts"][0]["host"], "192.0.2.10");
    assert_eq!(applied["hosts"][1], edited["hosts"][1]);

    // A local edit to a managed field and a source edit are a real conflict.
    let mut local = reread();
    local["hosts"][0]["user"] = serde_json::json!("local-user");
    local["hosts"][0]["ai_allowed"] = serde_json::json!(false);
    std::fs::write(config.join("hosts.json"), local.to_string()).unwrap();
    payload["hosts"][0]["hostname"] = serde_json::json!("192.0.2.11");
    save_source(&payload);
    let conflict = run(&["--dry-run"]);
    assert_eq!(conflict["hostsConflicts"], serde_json::json!([0]));
    let overwrite = run(&[
        "--expected-plan",
        conflict["planToken"].as_str().unwrap(),
        "--select",
        "0",
        "--overwrite-conflict",
        "0",
    ]);
    assert_eq!(overwrite["hostsUpdated"], serde_json::json!(["alpha"]));
    let applied = reread();
    assert_eq!(applied["hosts"][0]["host"], "192.0.2.11");
    assert_eq!(applied["hosts"][0]["user"], "fixture");
    assert_eq!(applied["hosts"][0]["ai_allowed"], false);
    assert_eq!(applied["hosts"][1], local["hosts"][1]);

    // Selecting a child without its new jump dependency must not create a
    // broken direct route, write any key, or create related groups.
    payload["keys"] = serde_json::json!([{"id":"child-key","label":"child-key","privateKey":"synthetic-private-key"}]);
    payload["hosts"].as_array_mut().unwrap().extend([
        serde_json::json!({"id":"c","label":"child","hostname":"192.0.2.3","group":"selected-group","identityFileId":"child-key","hostChain":{"hostIds":["d"]}}),
        serde_json::json!({"id":"d","label":"jump","hostname":"192.0.2.4"})
    ]);
    save_source(&payload);
    let plan = run(&["--dry-run"]);
    let token = plan["planToken"].as_str().unwrap();
    let blocked = run(&["--expected-plan", token, "--select", "2"]);
    assert_eq!(blocked["hostsConflicts"], serde_json::json!([2]));
    assert_eq!(blocked["keysWritten"], serde_json::json!([]));
    assert_eq!(reread(), applied);
    let chosen = run(&["--expected-plan", token, "--select", "2,3"]);
    assert_eq!(
        chosen["hostsImported"],
        serde_json::json!(["child", "jump"])
    );
    assert_eq!(chosen["keysWritten"], serde_json::json!(["child-key"]));
    let saved = reread();
    assert_eq!(
        saved["hosts"]
            .as_array()
            .unwrap()
            .iter()
            .find(|h| h["name"] == "child")
            .unwrap()["jump_host"],
        "jump"
    );
    assert_eq!(
        saved["hosts"]
            .as_array()
            .unwrap()
            .iter()
            .find(|h| h["name"] == "alpha")
            .unwrap()["ai_allowed"],
        false
    );
    assert_eq!(run(&["--dry-run"])["hostsUpdated"], serde_json::json!([]));
}

#[test]
fn batch4_imported_key_passphrase_is_sealed_and_not_in_preview_report() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    keychain(root);
    let backup = root.join("credential-key.json");
    let passphrase = "synthetic-passphrase-marker";
    let payload = serde_json::json!({"keys":[{"id":"key","label":"fixture-key","privateKey":"synthetic-key-material","passphrase":passphrase}],
        "hosts":[{"id":"host","label":"fixture-host","hostname":"192.0.2.42","identityFileId":"key"}]});
    std::fs::write(&backup, payload.to_string()).unwrap();
    let preview = cli(root, "key-passphrase")
        .args(["host", "import-netcatty"])
        .arg(&backup)
        .args(["--incremental", "--dry-run", "--json"])
        .output()
        .unwrap();
    assert!(preview.status.success());
    assert!(!String::from_utf8_lossy(&preview.stdout).contains(passphrase));
    let preview: Value = serde_json::from_slice(&preview.stdout).unwrap();
    let applied = cli(root, "key-passphrase")
        .args(["host", "import-netcatty"])
        .arg(&backup)
        .args([
            "--incremental",
            "--expected-plan",
            preview["planToken"].as_str().unwrap(),
            "--json",
        ])
        .output()
        .unwrap();
    assert!(
        applied.status.success(),
        "{}",
        String::from_utf8_lossy(&applied.stderr)
    );
    assert!(!String::from_utf8_lossy(&applied.stdout).contains(passphrase));
    let report: Value = serde_json::from_slice(&applied.stdout).unwrap();
    assert_eq!(report["passphrasesSealed"], 1);
    let disk = std::fs::read_to_string(root.join("key-passphrase").join("hosts.json")).unwrap();
    assert!(!disk.contains(passphrase));
    let config: Value = serde_json::from_str(&disk).unwrap();
    assert!(config["hosts"][0]["passphrase"]
        .as_str()
        .unwrap()
        .starts_with("$agent2ssh-secret$"));
}

fn batch4_review_import(root: &Path, profile: &str, backup: &Path, args: &[&str]) -> Value {
    let result = cli(root, profile)
        .args(["host", "import-netcatty"])
        .arg(backup)
        .args(["--incremental", "--json"])
        .args(args)
        .output()
        .unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    serde_json::from_slice(&result.stdout).unwrap()
}

#[test]
fn batch4_review_resolves_inherited_routes_and_identity_or_reports_unrepresentable_records() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    keychain(root);
    let backup = root.join("routes.json");
    let payload = serde_json::json!({
        "keys":[
            {"id":"attached","label":"fixture-key","privateKey":"synthetic-private-material","passphrase":"synthetic-phrase"},
            {"id":"blocked","label":"blocked-key","privateKey":"synthetic-blocked-material"}
        ],
        "identities":[{"id":"identity","username":"identity-user","authMethod":"key","keyId":"attached"}],
        "groupConfigs":[
            {"path":"route", "hostChain":{"hostIds":["gateway","second"]},"port":2201,"identityId":"identity"},
            {"path":"route/child","startupCommand":"echo fixture"},
            {"path":"proxy","proxyProfileId":"unsupported-proxy"}
        ],
        "hosts":[
            {"id":"gateway","label":"gateway","hostname":"192.0.2.1"},
            {"id":"second","label":"second","hostname":"192.0.2.2","hostChain":{"hostIds":["gateway"]}},
            {"id":"target","label":"target","hostname":"192.0.2.3","group":"route/child"},
            {"id":"flat","label":"flat","hostname":"192.0.2.4"},
            {"id":"bad-chain","label":"bad-chain","hostname":"192.0.2.5","hostChain":{"hostIds":["gateway","flat"]}},
            {"id":"proxied","label":"proxied","hostname":"192.0.2.6","group":"proxy","identityFileId":"blocked"},
            {"id":"direct","label":"direct","hostname":"192.0.2.7","group":"proxy","directProxy":true},
            {"id":"missing-key","label":"missing-key","hostname":"192.0.2.8","identityFileId":"unknown"},
            {"id":"bad-port","label":"bad-port","hostname":"192.0.2.9","port":65536},
            {"id":"cycle-a","label":"cycle-a","hostname":"192.0.2.10","hostChain":{"hostIds":["cycle-b"]}},
            {"id":"cycle-b","label":"cycle-b","hostname":"192.0.2.11","hostChain":{"hostIds":["cycle-a"]}},
            {"label":"no-id","hostname":"192.0.2.12"},
            {"id":"duplicate","label":"dupe1","hostname":"192.0.2.13"},
            {"id":"duplicate","label":"dupe2","hostname":"192.0.2.14"}
        ]
    });
    std::fs::write(&backup, payload.to_string()).unwrap();
    let review = |args: &[&str]| batch4_review_import(root, "routes", &backup, args);
    let preview = review(&["--dry-run"]);
    assert_eq!(
        preview["hostsImported"],
        serde_json::json!(["gateway", "second", "target", "flat", "direct"])
    );
    assert_eq!(preview["hostsConflicts"], serde_json::json!([4, 9, 10]));
    assert_eq!(
        preview["hostsFailed"],
        serde_json::json!([5, 7, 8, 11, 12, 13])
    );
    let rows = &preview["hostsDispositions"];
    assert_eq!(rows[2]["target"]["jumpAlias"], "second");
    assert_eq!(rows[2]["target"]["port"], 2201);
    assert_eq!(rows[2]["target"]["username"], "identity-user");
    assert_eq!(rows[2]["keyId"], "attached");
    assert_eq!(rows[5]["proxyProfileId"], "unsupported-proxy");
    assert!(rows[4]["target"].is_null());
    assert_eq!(preview["keysWritten"], serde_json::json!(["fixture-key"]));
    assert!(!root.join("routes/hosts.json").exists());
    let applied = review(&["--expected-plan", preview["planToken"].as_str().unwrap()]);
    assert_eq!(applied["hostsDispositions"], preview["hostsDispositions"]);
    let disk: Value =
        serde_json::from_slice(&std::fs::read(root.join("routes/hosts.json")).unwrap()).unwrap();
    let target = disk["hosts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|host| host["name"] == "target")
        .unwrap();
    assert_eq!(target["jump_host"], "second");
    assert_eq!(target["user"], "identity-user");
    assert!(root.join("routes/keys/fixture-key").exists());
    assert!(!root.join("routes/keys/blocked-key").exists());
    assert!(!applied.to_string().contains("synthetic-phrase"));
    let repeat = review(&["--dry-run"]);
    assert_eq!(repeat["hostsImported"], serde_json::json!([]));
    assert_eq!(repeat["hostsUpdated"], serde_json::json!([]));
    assert_eq!(repeat["keysWritten"], serde_json::json!([]));
}

#[test]
fn batch4_review_preserves_key_pairs_and_dispositions_after_local_edits() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let backup = root.join("keys.json");
    let mut payload = serde_json::json!({
        "keys":[
            {"id":"k1","label":"Key","privateKey":"synthetic-private-one","publicKey":"synthetic-public-one"},
            {"id":"k2","label":"Key.pub","privateKey":"synthetic-private-two"},
            {"id":"k3","label":"key","privateKey":"synthetic-private-three"}
        ],
        "hosts":[
            {"id":"h1","label":"one","hostname":"192.0.2.1","identityFileId":"k1","identityFilePaths":["/synthetic-unavailable/legacy-path"],"group":"original"},
            {"id":"h2","label":"two","hostname":"192.0.2.2","identityFileId":"k2"},
            {"id":"h3","label":"three","hostname":"192.0.2.3","identityFileId":"k3"}
        ]
    });
    std::fs::write(&backup, payload.to_string()).unwrap();
    let review = |args: &[&str]| batch4_review_import(root, "keys", &backup, args);
    let preview = review(&["--dry-run"]);
    let names = preview["keysWritten"].as_array().unwrap();
    assert_eq!(names.len(), 3);
    let paths: Vec<_> = preview["hostsDispositions"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["keyPath"].as_str().unwrap().to_owned())
        .collect();
    let folded: std::collections::HashSet<_> =
        paths.iter().map(|path| path.to_lowercase()).collect();
    assert_eq!(folded.len(), 3);
    assert!(paths
        .iter()
        .all(|path| !path.to_lowercase().ends_with(".pub")));
    review(&["--expected-plan", preview["planToken"].as_str().unwrap()]);
    assert_eq!(
        std::fs::read_to_string(format!("{}.pub", paths[0]))
            .unwrap()
            .trim(),
        "synthetic-public-one"
    );
    for (path, value) in paths.iter().zip([
        "synthetic-private-one",
        "synthetic-private-two",
        "synthetic-private-three",
    ]) {
        assert_eq!(std::fs::read_to_string(path).unwrap().trim(), value);
    }
    let file = root.join("keys/hosts.json");
    let mut disk: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    disk["groups"]
        .as_array_mut()
        .unwrap()
        .push(serde_json::json!({"id":"local","name":"local","color":"gray","sort_order":4}));
    disk["hosts"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|host| host["name"] == "one")
        .unwrap()["group"] = serde_json::json!("local");
    std::fs::write(&file, disk.to_string()).unwrap();
    let unchanged = review(&["--dry-run"]);
    let row = &unchanged["hostsDispositions"][0];
    assert_eq!(row["disposition"], "skipped_existing");
    assert_eq!(row["group"], "local");
    assert_eq!(row["target"]["group"], "local");
    assert_eq!(row["changes"], serde_json::json!([]));
    // An unapplied conflicting host must not publish the rotated key.
    payload["keys"][0]["privateKey"] = serde_json::json!("synthetic-rotated");
    std::fs::write(&backup, payload.to_string()).unwrap();
    let conflict = review(&["--dry-run"]);
    assert_eq!(conflict["hostsConflicts"], serde_json::json!([0]));
    assert_eq!(conflict["keysWritten"], serde_json::json!([]));
    review(&["--expected-plan", conflict["planToken"].as_str().unwrap()]);
    assert_eq!(
        std::fs::read_to_string(&paths[0]).unwrap().trim(),
        "synthetic-private-one"
    );
    assert_eq!(
        std::fs::read_dir(root.join("keys/keys")).unwrap().count(),
        4
    );
    // Restore the metadata but edit only the private key at the same path.
    // A simultaneous source rotation still requires explicit resolution.
    disk["hosts"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|host| host["name"] == "one")
        .unwrap()["group"] = serde_json::json!("original");
    std::fs::write(&file, disk.to_string()).unwrap();
    std::fs::write(&paths[0], "synthetic-locally-rotated").unwrap();
    let key_conflict = review(&["--dry-run"]);
    assert_eq!(key_conflict["hostsConflicts"], serde_json::json!([0]));
    assert_eq!(key_conflict["keysWritten"], serde_json::json!([]));
}
