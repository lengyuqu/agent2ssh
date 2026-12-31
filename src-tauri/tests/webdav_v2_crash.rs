//! Exercise the public reopen boundary independently of the unit fault fixture.

use std::{fs, process::Command};

#[test]
fn public_reopen_blocks_uncertain_v2_storage_but_keeps_both_legacy_files() {
    let workspace = tempfile::tempdir().unwrap();
    let root = workspace.path();
    let create = |role: &str| {
        let mut command = Command::new(std::env::current_exe().unwrap());
        command.args(["--exact", "public_reopen_child"]);
        command.env("A2S_WDV_REOPEN_CHILD", role);
        command.env("AGENT2SSH_CONFIG_DIR", root);
        command.env("AGENT2SSH_AUTO_UNLOCK", "0");
        command.env_remove("AGENT2SSH_MASTER_PASSWORD");
        command
    };
    fs::write(root.join("hosts.json"), b"{\"hosts\":[]}").unwrap();
    fs::write(root.join("secrets.enc"), b"{}").unwrap();
    let control = root.join("webdav-v2/local/control.json");
    fs::create_dir_all(control.parent().unwrap()).unwrap();
    fs::write(&control, b"incomplete transaction record").unwrap();
    let blocked = create("blocked").output().unwrap();
    assert!(blocked.status.success(), "{blocked:?}");
    assert_eq!(
        fs::read(root.join("hosts.json")).unwrap(),
        b"{\"hosts\":[]}"
    );
    assert_eq!(fs::read(root.join("secrets.enc")).unwrap(), b"{}");
    assert_eq!(
        fs::read(&control).unwrap(),
        b"incomplete transaction record"
    );
    fs::remove_file(control).unwrap();
    let stable = create("stable").output().unwrap();
    assert!(stable.status.success(), "{stable:?}");
}

#[test]
fn public_reopen_child() {
    use agent2ssh::{
        store,
        webdav_v2::{contract::ContractError, transaction},
    };
    match std::env::var("A2S_WDV_REOPEN_CHILD").as_deref() {
        Ok("blocked") => {
            assert_eq!(
                transaction::recover(),
                Err(ContractError::LocalRecoveryRequired)
            );
            assert!(store::load_config().is_err());
        }
        Ok("stable") => {
            transaction::recover().unwrap();
            assert!(store::load_config().unwrap().hosts.is_empty());
        }
        _ => {}
    }
}
