use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

struct Profile {
    _root: tempfile::TempDir,
    config: PathBuf,
    home: PathBuf,
}

impl Profile {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let config = root.path().join("profile");
        let home = root.path().join("home");
        fs::create_dir(&config).unwrap();
        fs::create_dir(&home).unwrap();
        Self {
            _root: root,
            config: config.canonicalize().unwrap(),
            home,
        }
    }

    fn command(&self, action: &str, expected: &Path, extra: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_agent2ssh"))
            .env("HOME", &self.home)
            .env("CFFIXED_USER_HOME", &self.home)
            .env("AGENT2SSH_CONFIG_DIR", &self.config)
            .args(["audit-maintenance", action, "--expected-config-dir"])
            .arg(expected)
            .arg("--json")
            .args(extra)
            .output()
            .unwrap()
    }

    fn run(&self, action: &str) -> bool {
        let output = self.command(action, &self.config, &["--confirm"]);
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["ok"], true);
        result["changed"].as_bool().unwrap()
    }

    fn file(&self, name: &str, value: &str) {
        fs::write(self.config.join(name), value).unwrap();
    }

    fn read(&self, name: &str) -> String {
        fs::read_to_string(self.config.join(name)).unwrap()
    }
}

#[test]
fn manual_rotation_archives_a_small_active_log_and_keeps_numbered_retention() {
    let profile = Profile::new();
    profile.file("audit.jsonl", "active synthetic record\n");
    for index in 1..=10 {
        profile.file(&format!("audit.jsonl.{index}"), &format!("archive {index}"));
    }

    assert!(profile.run("rotate"));
    assert!(!profile.config.join("audit.jsonl").exists());
    assert_eq!(profile.read("audit.jsonl.1"), "active synthetic record\n");
    assert_eq!(profile.read("audit.jsonl.2"), "archive 1");
    assert_eq!(profile.read("audit.jsonl.10"), "archive 9");
    assert!(!profile.config.join("audit.jsonl.11").exists());

    assert!(!profile.run("rotate"));
    profile.file("audit.jsonl", "");
    assert!(!profile.run("rotate"));
    assert_eq!(profile.read("audit.jsonl.1"), "active synthetic record\n");
}

#[test]
fn clear_requires_confirmation_and_removes_only_audit_files_in_the_confirmed_profile() {
    let profile = Profile::new();
    let other = Profile::new();
    profile.file("audit.jsonl", "synthetic active");
    profile.file("audit.jsonl.1", "synthetic archived");
    profile.file("audit.jsonl.12", "synthetic older archive");
    profile.file("audit.jsonl.backup", "separate operator copy");
    profile.file("hosts.json", "non-audit fixture");
    other.file("audit.jsonl", "different profile");

    let unconfirmed = profile.command("clear", &profile.config, &[]);
    assert!(!unconfirmed.status.success());
    assert!(String::from_utf8_lossy(&unconfirmed.stderr).contains("--confirm"));
    let mismatch = profile.command("clear", &other.config, &["--confirm"]);
    assert!(!mismatch.status.success());
    assert!(String::from_utf8_lossy(&mismatch.stderr).contains("does not match"));
    let remote = profile.command(
        "clear",
        &profile.config,
        &["--confirm", "--daemon", "localhost"],
    );
    assert!(!remote.status.success());
    assert!(String::from_utf8_lossy(&remote.stderr).contains("local only"));
    assert_eq!(profile.read("audit.jsonl"), "synthetic active");
    assert_eq!(profile.read("audit.jsonl.1"), "synthetic archived");
    assert!(!profile.config.join(".audit.lock").exists());

    assert!(profile.run("clear"));
    assert_eq!(profile.read("audit.jsonl"), "");
    assert!(!profile.config.join("audit.jsonl.1").exists());
    assert!(!profile.config.join("audit.jsonl.12").exists());
    assert_eq!(profile.read("audit.jsonl.backup"), "separate operator copy");
    assert_eq!(profile.read("hosts.json"), "non-audit fixture");
    assert_eq!(other.read("audit.jsonl"), "different profile");
    assert!(!profile.run("clear"));
}

#[cfg(unix)]
#[test]
fn active_audit_symlink_cannot_write_to_another_profile() {
    let profile = Profile::new();
    let other = Profile::new();
    other.file("audit.jsonl", "other profile synthetic record");
    std::os::unix::fs::symlink(
        other.config.join("audit.jsonl"),
        profile.config.join("audit.jsonl"),
    )
    .unwrap();

    for action in ["rotate", "clear"] {
        let output = profile.command(action, &profile.config, &["--confirm"]);
        assert!(!output.status.success());
        assert!(String::from_utf8_lossy(&output.stderr).contains("regular file"));
    }
    assert_eq!(other.read("audit.jsonl"), "other profile synthetic record");
}
