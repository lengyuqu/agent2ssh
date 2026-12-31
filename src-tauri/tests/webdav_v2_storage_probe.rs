//! WDV-03: independent stores can resolve the same password even though their
//! local content tags differ. The existing restore gate still rejects a
//! foreign reference.

use std::{
    env, fs,
    io::{self, BufRead, Write},
    path::Path,
    process::{Command, Stdio},
};

use agent2ssh::{
    config_pair::{guard_restore, verify_hosts_restore, RestoreVerdict},
    secrets::{self, parse_secret_ref, SecretRef, UnlockIntent},
    store,
    types::{AppConfig, HostProfile},
};
use uuid::Uuid;

const ALIAS: &str = "wdv-03-synthetic";
const CHILD_MODE: &str = "WDV03_PROBE_CHILD_MODE";
const PEER_HOSTS: &str = "WDV03_PROBE_PEER_HOSTS";

#[test]
fn independent_stores_seal_equal_passwords_with_distinct_tags() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let password = Uuid::new_v4().to_string();
    let master_a = Uuid::new_v4().to_string();
    let master_b = Uuid::new_v4().to_string();

    run_child("initialize", a.path(), &master_a, &password, None);
    run_child("initialize", b.path(), &master_b, &password, None);

    let hosts_a = a.path().join("profile/hosts.json");
    let hosts_b = b.path().join("profile/hosts.json");
    let raw_a = fs::read(&hosts_a).unwrap();
    let raw_b = fs::read(&hosts_b).unwrap();
    assert!(
        password_tag(&raw_a) != password_tag(&raw_b),
        "independently saved equal passwords must have distinct local tags"
    );

    run_child("verify", a.path(), &master_a, &password, Some(&hosts_b));
    run_child("verify", b.path(), &master_b, &password, Some(&hosts_a));
}

fn run_child(mode: &str, home: &Path, master: &str, password: &str, peer: Option<&Path>) {
    let mut command = Command::new(env::current_exe().unwrap());
    for (name, _) in env::vars_os().filter(|(name, _)| {
        name.to_string_lossy()
            .to_ascii_uppercase()
            .starts_with("AGENT2SSH_")
    }) {
        command.env_remove(name);
    }
    command
        .args(["--exact", "storage_probe_child", "--ignored"])
        .current_dir(home)
        .env("HOME", home)
        .env("USERPROFILE", home)
        .env(store::CONFIG_DIR_ENV, home.join("profile"))
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env(CHILD_MODE, mode)
        .env_remove(PEER_HOSTS)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if let Some(peer) = peer {
        command.env(PEER_HOSTS, peer);
    }

    let mut child = command.spawn().unwrap();
    writeln!(child.stdin.take().unwrap(), "{master}\n{password}").unwrap();
    let output = child.wait_with_output().unwrap();
    for stream in [&output.stdout, &output.stderr] {
        let text = String::from_utf8_lossy(stream);
        assert!(
            !text.contains(master) && !text.contains(password),
            "the child emitted a synthetic credential"
        );
    }
    assert!(
        String::from_utf8_lossy(&output.stdout).contains("running 1 test"),
        "the requested probe child did not run"
    );
    assert!(
        output.status.success(),
        "storage probe child failed in {mode}: {} {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr),
    );
}

fn password_tag(hosts: &[u8]) -> String {
    let config: AppConfig = serde_json::from_slice(hosts).unwrap();
    let reference = config.hosts[0].password.as_deref().unwrap();
    match parse_secret_ref(reference) {
        Some(SecretRef::Tagged(tag)) => tag.to_owned(),
        _ => panic!("expected a tagged login password"),
    }
}

#[test]
#[ignore = "invoked in an isolated process by the storage probe"]
fn storage_probe_child() {
    let mode = env::var(CHILD_MODE).expect("run the parent storage probe");
    let home = env::current_dir().unwrap().canonicalize().unwrap();
    let dir = store::config_dir().unwrap();
    assert_eq!(dir.file_name(), Some("profile".as_ref()));
    assert_eq!(dir.parent().unwrap().canonicalize().unwrap(), home);
    let mut input = io::stdin().lock().lines();
    let master = input.next().unwrap().unwrap();
    let password = input.next().unwrap().unwrap();
    let secrets_path = dir.join("secrets.enc");
    match mode.as_str() {
        "initialize" => {
            assert!(!secrets_path.exists());
            assert!(!dir.join("hosts.json").exists());
            secrets::unlock_with_intent(&master, UnlockIntent::Initialize)
                .expect("initialize the isolated store");
            store::save_config(&AppConfig {
                hosts: vec![HostProfile {
                    name: ALIAS.to_owned(),
                    host: "127.0.0.1".to_owned(),
                    user: Some("fixture".to_owned()),
                    password: Some(password),
                    ..HostProfile::default()
                }],
                ..AppConfig::default()
            })
            .expect("save the synthetic login");
        }
        "verify" => {
            let hosts_path = dir.join("hosts.json");
            let hosts = fs::read(&hosts_path).unwrap();
            let sealed = fs::read(&secrets_path).unwrap();
            let peer = fs::read(env::var_os(PEER_HOSTS).unwrap()).unwrap();
            assert!(!secrets::is_unlocked());
            assert!(
                !String::from_utf8_lossy(&hosts).contains(&password)
                    && !String::from_utf8_lossy(&sealed).contains(&password),
                "the credential appeared in a persisted file"
            );
            assert!(matches!(
                verify_hosts_restore(&hosts),
                RestoreVerdict::Allowed
            ));
            let RestoreVerdict::Refused(reasons) = verify_hosts_restore(&peer) else {
                panic!("the peer reference must be refused");
            };
            assert_eq!(reasons.len(), 1);
            assert!(reasons[0].contains(&secrets::host_account(ALIAS)));
            assert!(reasons[0].contains("expected tag"));
            assert!(reasons[0].contains("store has "));
            assert!(!reasons[0].contains("no matching entry"));
            let error = guard_restore(&peer, "probe restore").unwrap_err();
            assert!(error
                .to_string()
                .contains("written against a different secrets.enc content version"));

            secrets::unlock_with_intent(&master, UnlockIntent::Unlock)
                .expect("reopen the isolated store");
            let config = store::load_config().expect("load the local profile");
            assert!(
                config.hosts[0].password.as_deref() == Some(password.as_str()),
                "the saved reference must resolve to the original synthetic value"
            );
            assert!(fs::read(hosts_path).unwrap() == hosts);
            assert!(fs::read(secrets_path).unwrap() == sealed);
        }
        _ => panic!("unknown storage probe mode"),
    }
}
