//! Existing CLI and pairing boundaries used by the V2 credential adapter.
//! Private conversion tests live in the library so no export API is exposed.
use std::{
    fs,
    io::Write as _,
    path::Path,
    process::{Command, Stdio},
};

use agent2ssh::config_pair::{verify_hosts_restore, RestoreVerdict};

use serde_json::Value;

const OLD_MASTER: &str = "synthetic-wdv-local-master-a";
const NEW_MASTER: &str = "synthetic-wdv-local-master-b";
const PASSWORD: &str = "synthetic-wdv-rotation-login";

fn cli(dir: &Path, args: &[&str], unlock: Option<&str>, input: Option<&str>) {
    let mut command = Command::new(env!("CARGO_BIN_EXE_agent2ssh"));
    command
        .env("AGENT2SSH_CONFIG_DIR", dir)
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .args(args);
    if let Some(password) = unlock {
        command.env("AGENT2SSH_MASTER_PASSWORD", password);
    }
    let mut child = command
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    if let Some(input) = input {
        child
            .stdin
            .take()
            .unwrap()
            .write_all(input.as_bytes())
            .unwrap();
    }
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success());
    for value in [OLD_MASTER, NEW_MASTER, PASSWORD] {
        assert!(!result
            .stdout
            .windows(value.len())
            .any(|row| row == value.as_bytes()));
        assert!(!result
            .stderr
            .windows(value.len())
            .any(|row| row == value.as_bytes()));
    }
}

#[test]
fn cli_rotation_preserves_a_valid_pair_and_a_peer_marker_stays_refused() {
    let first = tempfile::tempdir().unwrap();
    let second = tempfile::tempdir().unwrap();
    for profile in [&first, &second] {
        cli(
            profile.path(),
            &["secrets", "set-password", "--password", OLD_MASTER],
            None,
            None,
        );
        cli(
            profile.path(),
            &[
                "host",
                "add",
                "fixture",
                "--host",
                "fixture.invalid",
                "--user",
                "fixture-admin",
                "--password-stdin",
            ],
            Some(OLD_MASTER),
            Some(PASSWORD),
        );
    }
    let primary_hosts = first.path().join("hosts.json");
    let peer_hosts = second.path().join("hosts.json");
    let before = fs::read(&primary_hosts).unwrap();
    let peer_before = fs::read(&peer_hosts).unwrap();
    let get_ref = |raw: &[u8]| {
        let doc: Value = serde_json::from_slice(raw).unwrap();
        doc["hosts"][0]["password"].as_str().unwrap().to_owned()
    };
    assert_ne!(get_ref(&before), get_ref(&peer_before));
    let old_ciphertext = fs::read(first.path().join("secrets.enc")).unwrap();
    cli(
        first.path(),
        &["secrets", "set-password", "--password", NEW_MASTER],
        Some(OLD_MASTER),
        None,
    );
    let new_ciphertext = fs::read(first.path().join("secrets.enc")).unwrap();
    assert_ne!(old_ciphertext, new_ciphertext);
    let after = fs::read(&primary_hosts).unwrap();
    assert_eq!(get_ref(&after), get_ref(&before));

    // This integration binary has one test, and all fixture commands ran in
    // child processes. The parent selects a scratch directory for the guard.
    std::env::set_var(agent2ssh::store::CONFIG_DIR_ENV, first.path());
    assert_eq!(verify_hosts_restore(&after), RestoreVerdict::Allowed);
    assert!(matches!(
        verify_hosts_restore(&peer_before),
        RestoreVerdict::Refused(_)
    ));
    std::env::remove_var(agent2ssh::store::CONFIG_DIR_ENV);
}
