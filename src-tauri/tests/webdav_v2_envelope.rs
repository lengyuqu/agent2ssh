//! Exercise the real legacy CLI with interoperable V1 and V2 wire data.

use std::{
    env, fs,
    path::Path,
    process::{Command, Output},
};

use aes_gcm::{
    aead::{Aead, KeyInit, Payload},
    Aes256Gcm, Nonce,
};
use agent2ssh::{
    desktop_sync, encrypt_backup, webdav_v2::contract::ENVELOPE_MAGIC, ENCRYPTED_MAGIC,
};
use argon2::{Algorithm, Argon2, Params, Version};
use serde_json::{json, Value};
use uuid::Uuid;
use zeroize::Zeroizing;

const SYNC_PASSWORD: &str = "wdv-05-cli-fixture";

#[test]
fn legacy_decrypt_never_exports_v2_material() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path();
    let secret = Uuid::new_v4().to_string();
    let encrypted = wire_v2_fixture(&secret);
    let input = home.join("dataset.a2ssh-v2");
    let output = home.join("export.json");
    fs::write(&input, &encrypted).unwrap();

    // A direct call must fail at the legacy magic check. Replacing the
    // prefix alone must still fail authentication because the AAD differs.
    let failed = decrypt_with_cli(home, &input, &output, SYNC_PASSWORD);
    assert!(!failed.status.success());
    assert!(String::from_utf8_lossy(&failed.stderr).contains("magic prefix"));
    assert_no_material_emitted(&failed, &secret);
    assert!(!output.exists());
    assert_eq!(fs::read(&input).unwrap(), encrypted);

    let relabeled = [ENCRYPTED_MAGIC, &encrypted[ENVELOPE_MAGIC.len()..]].concat();
    let mislabeled_input = home.join("relabeled-v1");
    fs::write(&mislabeled_input, &relabeled).unwrap();
    let failed = decrypt_with_cli(home, &mislabeled_input, &output, SYNC_PASSWORD);
    assert!(!failed.status.success());
    assert!(String::from_utf8_lossy(&failed.stderr).contains("wrong password or tampered data"));
    assert_no_material_emitted(&failed, &secret);
    assert!(!output.exists());
    assert_eq!(fs::read(&mislabeled_input).unwrap(), relabeled);
    assert!(!home.join("profile").exists());
}

#[test]
fn legacy_decrypt_and_desktop_reader_still_open_v1() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path();
    let plaintext = br#"{"version":1,"exportedAt":"2030-01-01T12:00:00Z","files":[{"path":"hosts.json","content":"{}","bytes":2}]}"#;
    let input = home.join("desktop-v1.backup");
    let output = home.join("desktop-v1.json");
    let encrypted = encrypt_backup(SYNC_PASSWORD.as_bytes(), plaintext).unwrap();
    fs::write(&input, &encrypted).unwrap();
    assert!(desktop_sync::decode(SYNC_PASSWORD, &encrypted).is_ok());

    let failed = decrypt_with_cli(home, &input, &output, "wrong");
    assert!(!failed.status.success());
    assert!(String::from_utf8_lossy(&failed.stderr).contains("wrong password or tampered data"));
    assert!(!output.exists());

    let success = decrypt_with_cli(home, &input, &output, SYNC_PASSWORD);
    assert!(success.status.success());
    assert_eq!(fs::read(&output).unwrap(), plaintext);
    assert_eq!(fs::read(&input).unwrap(), encrypted);
    assert!(!home.join("profile").exists());
}

fn assert_no_material_emitted(output: &Output, secret: &str) {
    for stream in [&output.stdout, &output.stderr] {
        let text = String::from_utf8_lossy(stream);
        assert!(!text.contains(secret));
        assert!(!text.contains(SYNC_PASSWORD));
    }
}

fn decrypt_with_cli(home: &Path, input: &Path, output: &Path, password: &str) -> Output {
    // When supplied, also run these tests with the pre-V2 executable. The
    // default exercises the current build's unchanged legacy command.
    let binary =
        env::var_os("WDV05_LEGACY_CLI").unwrap_or_else(|| env!("CARGO_BIN_EXE_agent2ssh").into());
    let mut command = Command::new(binary);
    for (name, _) in env::vars_os().filter(|(name, _)| {
        name.to_string_lossy()
            .to_ascii_uppercase()
            .starts_with("AGENT2SSH_")
    }) {
        command.env_remove(name);
    }
    command
        .current_dir(home)
        .env("HOME", home)
        .env("USERPROFILE", home)
        .env("AGENT2SSH_CONFIG_DIR", home.join("profile"))
        .env("AGENT2SSH_SECRETS_BACKEND", "encrypted")
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env("AGENT2SSH_SYNC_PASSWORD", password)
        .args(["webdav", "decrypt"])
        .arg(input)
        .arg(output)
        .output()
        .unwrap()
}

// Produce a valid wire fixture with the published layout independently of
// the crate-private V2 API. No plaintext V2 file is created.
fn wire_v2_fixture(secret: &str) -> Vec<u8> {
    let mut sample: Value = serde_json::from_str(include_str!(
        "fixtures/webdav_v2/contract/partial-conflict.json"
    ))
    .unwrap();
    let dataset = sample["remote"].take();
    let credential = dataset["objects"]
        .as_array()
        .unwrap()
        .iter()
        .find(|revision| revision["object"]["kind"] == "credential")
        .unwrap();
    let payload = json!({
        "packageKind": {"type": "sync_head"},
        "dataset": dataset,
        "materials": [{"object": credential["object"], "value": secret}],
    });
    let plaintext = Zeroizing::new(serde_json::to_vec(&payload).unwrap());

    let mut salt = [0; 16];
    let mut nonce = [0; 12];
    getrandom::fill(&mut salt).unwrap();
    getrandom::fill(&mut nonce).unwrap();
    let mut key = Zeroizing::new([0; 32]);
    let params = Params::new(65536, 3, 4, Some(32)).unwrap();
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
        .hash_password_into(SYNC_PASSWORD.as_bytes(), &salt, key.as_mut())
        .unwrap();
    let cipher = Aes256Gcm::new_from_slice(key.as_ref()).unwrap();
    let ciphertext = cipher
        .encrypt(
            &Nonce::from(nonce),
            Payload {
                msg: &plaintext,
                aad: ENVELOPE_MAGIC,
            },
        )
        .unwrap();
    [ENVELOPE_MAGIC, &salt, &nonce, &ciphertext].concat()
}
