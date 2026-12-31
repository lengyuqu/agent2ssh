//! Keep the shared-key deletion gate exercised through the production store.
//! The V2-specific secret adapters are crate-private and tested in their module.

use std::process::{Command, Stdio};

use agent2ssh::{
    keys::{delete_unreferenced_key_core, generate_key_core, KeyDeleteError},
    store::{self, CONFIG_DIR_ENV},
    types::{AppConfig, HostProfile},
};

const CHILD: &str = "WDV08_KEY_FIXTURE_CHILD";

#[test]
fn removing_one_host_preserves_a_key_borrowed_by_another() {
    let isolated = tempfile::tempdir().unwrap();
    let mut command = Command::new(std::env::current_exe().unwrap());
    for (name, _) in std::env::vars_os() {
        if name
            .to_string_lossy()
            .to_ascii_uppercase()
            .starts_with("AGENT2SSH_")
        {
            command.env_remove(name);
        }
    }
    let result = command
        .args(["--exact", "shared_key_child", "--ignored"])
        .env(CHILD, "1")
        .env("HOME", isolated.path())
        .env("USERPROFILE", isolated.path())
        .env(CONFIG_DIR_ENV, isolated.path().join("config"))
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .current_dir(isolated.path())
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert!(
        result.status.success(),
        "isolated fixture failed: {}",
        String::from_utf8_lossy(&result.stdout)
    );
}

#[test]
#[ignore = "run by the isolated fixture"]
fn shared_key_child() {
    assert_eq!(std::env::var(CHILD).as_deref(), Ok("1"));
    let name = "wdv08-shared";
    let key = generate_key_core(name, None).unwrap();
    let host = |name: &str| HostProfile {
        name: name.to_owned(),
        host: "synthetic.invalid".to_owned(),
        key_path: Some(key.private_path.clone()),
        ..HostProfile::default()
    };
    let mut config = AppConfig {
        hosts: vec![host("first"), host("second")],
        ..AppConfig::default()
    };
    store::save_config(&config).unwrap();
    config.hosts.remove(0);
    store::save_config(&config).unwrap();

    let error = delete_unreferenced_key_core(name).unwrap_err();
    assert!(matches!(
        error.downcast_ref::<KeyDeleteError>(),
        Some(KeyDeleteError::Referenced { hosts, .. }) if hosts == "second"
    ));
    assert!(std::path::Path::new(&key.private_path).is_file());
    assert!(std::path::Path::new(&key.public_path).is_file());
}
