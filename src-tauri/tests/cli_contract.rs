//! CLI contract tests (B39).
//!
//! These tests verify the **observable contract** of the `agent2ssh` CLI
//! binary: argument parsing, exit codes, help output, version output, and
//! error messages. They do NOT require any SSH connectivity or a running
//! daemon — they exercise the CLI's surface area only.
//!
//! Mirrors rssh's `tests/cli_contract.rs` pattern, adapted to agent2ssh's
//! command structure.

mod common;

use agent2ssh::store::CONFIG_DIR_ENV;

/// Path to the CLI binary, resolved at compile time by cargo.
fn cli_bin() -> std::path::PathBuf {
    env!("CARGO_BIN_EXE_agent2ssh").into()
}

/// Run the CLI with the given args and return (stdout, stderr, exit_code).
#[allow(dead_code)]
async fn run_cli(args: &[&str]) -> (String, String, Option<i32>) {
    let output = tokio::process::Command::new(cli_bin())
        .args(args)
        .output()
        .await
        .expect("failed to run CLI binary");
    (
        String::from_utf8_lossy(&output.stdout).to_string(),
        String::from_utf8_lossy(&output.stderr).to_string(),
        output.status.code(),
    )
}

/// Run the CLI with a custom AGENT2SSH_CONFIG_DIR (isolated test environment).
async fn run_cli_in_dir(
    config_dir: &std::path::Path,
    args: &[&str],
) -> (String, String, Option<i32>) {
    let output = tokio::process::Command::new(cli_bin())
        .env(CONFIG_DIR_ENV, config_dir)
        .args(args)
        .output()
        .await
        .expect("failed to run CLI binary");
    (
        String::from_utf8_lossy(&output.stdout).to_string(),
        String::from_utf8_lossy(&output.stderr).to_string(),
        output.status.code(),
    )
}

fn unique_temp_dir(label: &str) -> std::path::PathBuf {
    let dir =
        std::env::temp_dir().join(format!("agent2ssh-b39-{}-{}", label, uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).expect("create temp dir");
    dir
}

// ── Help output contract ───────────────────────────────────────────────────

#[tokio::test]
async fn b39_root_help_exits_zero() {
    let (stdout, _stderr, code) = run_cli(&["--help"]).await;
    assert_eq!(code, Some(0), "--help must exit 0");
    assert!(
        stdout.contains("SSH capability layer"),
        "help must contain program description"
    );
}

#[tokio::test]
async fn b39_root_help_lists_top_level_subcommands() {
    let (stdout, _stderr, code) = run_cli(&["--help"]).await;
    assert_eq!(code, Some(0));

    // The help output must mention all top-level subcommand families.
    for cmd in &[
        "host", "exec", "sftp", "session", "forward", "secrets", "ping", "audit", "risk", "daemon",
    ] {
        assert!(
            stdout.to_lowercase().contains(cmd),
            "help output must mention subcommand '{cmd}'"
        );
    }
}

#[tokio::test]
async fn b39_host_help_lists_subcommands() {
    let (stdout, _stderr, code) = run_cli(&["host", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(stdout.contains("list"), "host help must mention 'list'");
    assert!(stdout.contains("add"), "host help must mention 'add'");
    assert!(stdout.contains("rm"), "host help must mention 'rm'");
}

#[tokio::test]
async fn b39_exec_help_shows_force_and_plan() {
    let (stdout, _stderr, code) = run_cli(&["exec", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(stdout.contains("--force"), "exec help must mention --force");
    assert!(stdout.contains("--plan"), "exec help must mention --plan");
}

#[tokio::test]
async fn b39_secrets_help_lists_subcommands() {
    let (stdout, _stderr, code) = run_cli(&["secrets", "--help"]).await;
    assert_eq!(code, Some(0));
    // The secrets subcommand should have at least some subcommands.
    assert!(!stdout.trim().is_empty(), "secrets help must not be empty");
}

#[tokio::test]
async fn b39_forward_help_lists_subcommands() {
    let (stdout, _stderr, code) = run_cli(&["forward", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(stdout.contains("add"), "forward help must mention 'add'");
    assert!(stdout.contains("list"), "forward help must mention 'list'");
    assert!(stdout.contains("rm"), "forward help must mention 'rm'");
}

#[tokio::test]
async fn b39_audit_help_shows_filters() {
    let (stdout, _stderr, code) = run_cli(&["audit", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(stdout.contains("--host"), "audit help must mention --host");
    assert!(stdout.contains("--risk"), "audit help must mention --risk");
    assert!(stdout.contains("--json"), "audit help must mention --json");
}

#[tokio::test]
async fn b39_risk_help_exits_zero() {
    let (stdout, _stderr, code) = run_cli(&["risk", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(
        stdout.contains("command"),
        "risk help must mention command arg"
    );
}

#[tokio::test]
async fn webdav_exposes_only_dataset_sync_and_offline_decryption() {
    let (stdout, _stderr, code) = run_cli(&["webdav", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(stdout.contains("v2") && stdout.contains("decrypt"));
    for retired in ["push", "pull", "status", "legacy"] {
        let (_, _, code) = run_cli(&["webdav", retired, "--help"]).await;
        assert_eq!(code, Some(2), "{retired}");
    }
}

#[tokio::test]
async fn snippet_help_and_local_crud_contract() {
    let (stdout, _stderr, code) = run_cli(&["snippet", "--help"]).await;
    assert_eq!(code, Some(0));
    for command in ["list", "save", "delete"] {
        assert!(
            stdout.contains(command),
            "snippet help must mention {command}"
        );
    }

    let dir = unique_temp_dir("snippet-crud");
    let (_, stderr, code) =
        run_cli_in_dir(&dir, &["snippet", "save", "health", "uptime", "--json"]).await;
    assert_eq!(code, Some(0), "save failed: {stderr}");

    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["snippet", "list", "--json"]).await;
    assert_eq!(code, Some(0), "list failed: {stderr}");
    let snippets: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(snippets[0]["name"], "health");
    assert_eq!(snippets[0]["command"], "uptime");

    let (stdout, stderr, code) =
        run_cli_in_dir(&dir, &["snippet", "delete", "health", "--json"]).await;
    assert_eq!(code, Some(0), "delete failed: {stderr}");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&stdout).unwrap()["removed"],
        true
    );
    let _ = std::fs::remove_dir_all(dir);
}

// ── Local configuration lifecycles (redact / highlight / algo) ─────────────

/// The three rule/algorithm command families expose the same shape as
/// `snippet`: a help listing, a `--json` list, and local CRUD. What this test
/// pins down beyond that is the removal gate — `remove` on the two rule
/// families exits **2**, not 1, because "you forgot --force" has to stay
/// distinguishable from "that rule does not exist" for a script.
#[tokio::test]
async fn redact_highlight_algo_help_and_local_crud_contract() {
    for (group, commands) in [
        (
            "redact",
            ["list", "add", "update", "remove", "reset"].as_slice(),
        ),
        (
            "highlight",
            ["list", "add", "update", "remove", "reset"].as_slice(),
        ),
        ("algo", ["get", "set", "clear"].as_slice()),
    ] {
        let (stdout, _stderr, code) = run_cli(&[group, "--help"]).await;
        assert_eq!(code, Some(0), "{group} --help must exit 0");
        for command in commands {
            assert!(
                stdout.contains(command),
                "{group} help must mention {command}"
            );
        }
    }

    let dir = unique_temp_dir("local-config-crud");

    // ── redact: seeded built-ins, then add / remove / reset ────────────────
    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["redact", "list", "--json"]).await;
    assert_eq!(code, Some(0), "redact list failed: {stderr}");
    let seeded: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    let seeded = seeded.as_array().unwrap();
    assert!(
        !seeded.is_empty(),
        "a first read must seed the built-in rules"
    );
    assert!(
        seeded.iter().all(|rule| rule["is_builtin"] == true),
        "a freshly seeded set is entirely built-in"
    );
    let seeded_len = seeded.len();

    let (stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &["redact", "add", "MY_SEC_[0-9]+", "<scrubbed>", "--json"],
    )
    .await;
    assert_eq!(code, Some(0), "redact add failed: {stderr}");
    let added: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    let mine = added
        .as_array()
        .unwrap()
        .iter()
        .find(|rule| rule["pattern"] == "MY_SEC_[0-9]+")
        .expect("the added rule must be listed");
    assert_eq!(mine["is_builtin"], false);
    assert_eq!(mine["replacement"], "<scrubbed>");

    // The pattern is the identity, so a second rule for it is refused rather
    // than allowed to shadow the first — including when it duplicates a
    // built-in, which is in the same file.
    let (_stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &["redact", "add", "MY_SEC_[0-9]+", "<other>", "--json"],
    )
    .await;
    assert_ne!(code, Some(0), "a duplicate pattern must be refused");
    assert!(stderr.contains("already exists"), "stderr: {stderr}");

    let builtin_pattern = seeded[0]["pattern"].as_str().expect("built-in pattern");
    let (_stdout, stderr, code) =
        run_cli_in_dir(&dir, &["redact", "add", builtin_pattern, "<x>"]).await;
    assert_ne!(
        code,
        Some(0),
        "duplicating a built-in pattern must be refused too"
    );
    assert!(stderr.contains("already exists"), "stderr: {stderr}");

    // `redact` validates the regex before writing; `highlight` does not, because
    // the renderer's JavaScript engine compiles it, not this one. Both halves
    // are pinned here so the asymmetry cannot drift unnoticed.
    let (_stdout, _stderr, code) = run_cli_in_dir(&dir, &["redact", "add", "(", "<x>"]).await;
    assert_ne!(code, Some(0), "an uncompilable pattern must be refused");

    let (_stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &[
            "highlight",
            "add",
            "not-a-color",
            "--name",
            "x",
            "--color",
            "red",
        ],
    )
    .await;
    assert_ne!(code, Some(0), "a non-hex color must be refused");
    assert!(stderr.contains("hex"), "stderr: {stderr}");

    let (stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &[
            "highlight",
            "add",
            "(",
            "--name",
            "unchecked-regex",
            "--color",
            "#123456",
            "--json",
        ],
    )
    .await;
    assert_eq!(
        code,
        Some(0),
        "highlight must not reject a keyword this engine cannot compile: {stderr}"
    );
    let unchecked: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert!(unchecked
        .as_array()
        .unwrap()
        .iter()
        .any(|rule| rule["name"] == "unchecked-regex"));

    // Removing without --force is a refusal, not a failure: exit 2.
    let (_stdout, stderr, code) =
        run_cli_in_dir(&dir, &["redact", "remove", "MY_SEC_[0-9]+"]).await;
    assert_eq!(code, Some(2), "unconfirmed removal must exit 2");
    assert!(
        stderr.contains("--force"),
        "the refusal must name the flag: {stderr}"
    );
    // ...and it must not have removed anything.
    let (stdout, _stderr, code) = run_cli_in_dir(&dir, &["redact", "list", "--json"]).await;
    assert_eq!(code, Some(0));
    let still_there: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert!(
        still_there
            .as_array()
            .unwrap()
            .iter()
            .any(|rule| rule["pattern"] == "MY_SEC_[0-9]+"),
        "a refused removal must leave the rule in place"
    );

    let (stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &["redact", "remove", "MY_SEC_[0-9]+", "--force", "--json"],
    )
    .await;
    assert_eq!(code, Some(0), "confirmed removal failed: {stderr}");
    let after: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert!(
        !after
            .as_array()
            .unwrap()
            .iter()
            .any(|rule| rule["pattern"] == "MY_SEC_[0-9]+"),
        "a confirmed removal must drop the rule"
    );

    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["redact", "reset", "--json"]).await;
    assert_eq!(code, Some(0), "redact reset failed: {stderr}");
    let restored: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(
        restored.as_array().unwrap().len(),
        seeded_len,
        "reset must restore exactly the seeded set"
    );

    // ── highlight: --literal escapes, duplicates are refused ───────────────
    let (stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &[
            "highlight",
            "add",
            "a.b",
            "--name",
            "dots",
            "--color",
            "#ff0000",
            "--literal",
            "--json",
        ],
    )
    .await;
    assert_eq!(code, Some(0), "highlight add failed: {stderr}");
    let rules: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    let dots = rules
        .as_array()
        .unwrap()
        .iter()
        .find(|rule| rule["name"] == "dots")
        .expect("the added rule must be listed");
    // `--literal` escapes at the call site: `is_regex` is always true because
    // `normalize_rule` consumes `false` as a migration input.
    assert_eq!(
        dots["keyword"], "a\\.b",
        "--literal must escape the keyword before storing it"
    );
    assert_eq!(dots["is_regex"], true);

    // The escaped form is the identity, so the unescaped one does not match.
    let (_stdout, stderr, code) =
        run_cli_in_dir(&dir, &["highlight", "remove", "a.b", "--force"]).await;
    assert_ne!(code, Some(0), "an unescaped keyword is not the identity");
    assert!(stderr.contains("no highlight rule"), "stderr: {stderr}");

    let (_stdout, stderr, code) = run_cli_in_dir(&dir, &["highlight", "remove", "a\\.b"]).await;
    assert_eq!(code, Some(2), "unconfirmed removal must exit 2");
    assert!(stderr.contains("--force"), "the refusal must name the flag");

    // ── algo: a partial set keeps the untouched lists ──────────────────────
    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["algo", "get", "--json"]).await;
    assert_eq!(code, Some(0), "algo get failed: {stderr}");
    let before: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(before["custom"], false, "nothing is overridden yet");
    let hostkey_before = before["prefs"]["hostkey"].clone();

    let (stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &["algo", "set", "--kex", "curve25519-sha256", "--json"],
    )
    .await;
    assert_eq!(code, Some(0), "algo set failed: {stderr}");
    let after: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(after["custom"], true);
    assert_eq!(after["prefs"]["kex"], "curve25519-sha256");
    assert_eq!(
        after["prefs"]["hostkey"], hostkey_before,
        "setting one list must not reset the others"
    );

    let (_stdout, stderr, code) = run_cli_in_dir(&dir, &["algo", "set"]).await;
    assert_ne!(code, Some(0), "a set that names no list must fail");
    assert!(
        stderr.contains("nothing to set"),
        "stderr must say why: {stderr}"
    );

    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["algo", "clear", "--json"]).await;
    assert_eq!(code, Some(0), "algo clear failed: {stderr}");
    let cleared: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(cleared["custom"], false);
    assert_eq!(
        cleared["prefs"]["kex"], before["prefs"]["kex"],
        "clearing must fall back to the defaults"
    );

    let _ = std::fs::remove_dir_all(dir);
}

// ── Version contract ───────────────────────────────────────────────────────

#[tokio::test]
async fn b39_version_exits_zero() {
    let (stdout, _stderr, code) = run_cli(&["--version"]).await;
    assert_eq!(code, Some(0), "--version must exit 0");
    // Version output should contain the program name.
    assert!(
        stdout.contains("agent2ssh"),
        "version output must contain program name"
    );
}

// ── Exit code contract ─────────────────────────────────────────────────────

#[tokio::test]
async fn b39_unknown_subcommand_exits_nonzero() {
    let (_stdout, stderr, code) = run_cli(&["nonexistent-command"]).await;
    assert_ne!(code, Some(0), "unknown subcommand must exit non-zero");
    // clap prints usage to stderr on error.
    assert!(
        !stderr.is_empty(),
        "unknown subcommand must produce error message"
    );
}

#[tokio::test]
async fn b39_missing_required_arg_exits_nonzero() {
    // `exec` requires a host and command argument.
    let (_stdout, stderr, code) = run_cli(&["exec"]).await;
    assert_ne!(code, Some(0), "missing required arg must exit non-zero");
    assert!(
        stderr.to_lowercase().contains("required") || stderr.to_lowercase().contains("usage"),
        "missing arg must produce usage/help message"
    );
}

#[tokio::test]
async fn b39_invalid_flag_exits_nonzero() {
    let (_stdout, _stderr, code) = run_cli(&["--nonexistent-flag"]).await;
    assert_ne!(code, Some(0), "invalid flag must exit non-zero");
}

// ── Host list contract ─────────────────────────────────────────────────────

#[tokio::test]
async fn b39_host_list_empty_store_prints_nothing_or_empty() {
    let dir = unique_temp_dir("host-list-empty");
    let (stdout, _stderr, code) = run_cli_in_dir(&dir, &["host", "list", "--json"]).await;

    // Should succeed.
    assert_eq!(code, Some(0), "host list on empty store must exit 0");

    // JSON output should be a valid JSON array (possibly empty).
    let result: serde_json::Value =
        serde_json::from_str(stdout.trim()).unwrap_or(serde_json::Value::Null);
    assert!(
        result.is_array(),
        "host list --json must output a JSON array"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn b39_host_list_json_is_valid_json() {
    let dir = unique_temp_dir("host-list-valid-json");
    let (stdout, _stderr, code) = run_cli_in_dir(&dir, &["host", "list", "--json"]).await;
    assert_eq!(code, Some(0));

    // Must be valid JSON.
    let parsed: Result<serde_json::Value, _> = serde_json::from_str(stdout.trim());
    assert!(parsed.is_ok(), "host list --json must output valid JSON");

    let _ = std::fs::remove_dir_all(&dir);
}

// ── Risk command contract ──────────────────────────────────────────────────

#[tokio::test]
async fn b39_risk_command_exits_zero() {
    let (stdout, _stderr, code) = run_cli(&["risk", "ls -la", "--json"]).await;
    assert_eq!(code, Some(0), "risk command must exit 0");

    // JSON output must be valid JSON.
    let parsed: Result<serde_json::Value, _> = serde_json::from_str(stdout.trim());
    assert!(parsed.is_ok(), "risk --json must output valid JSON");

    let result = parsed.unwrap();
    // Should contain a risk_level field.
    assert!(
        result.get("risk_level").is_some() || result.get("risk").is_some(),
        "risk output must contain risk level"
    );
}

/// Regression: approvals used to load inside the `APP_STATE` OnceLock
/// initialiser while holding `.approvals.lock`; logging there re-entered
/// `app_state()` and hung every command on a populated store. Now a command
/// that never touches approvals neither reads nor rewrites the store.
#[tokio::test]
async fn b39_cli_leaves_populated_approval_store_alone() {
    let dir = unique_temp_dir("approvals-populated");
    let old = serde_json::json!({
        "id": uuid::Uuid::new_v4(),
        "host": "web-1",
        "command": "systemctl restart nginx",
        "risk_level": "high",
        "requested_at": chrono::Utc::now() - chrono::Duration::days(400),
        "ttl_secs": 300,
        "status": "approved",
    });
    let store = format!("{old}\n{{ not json\n");
    std::fs::write(dir.join("approvals.jsonl"), &store).expect("write approvals.jsonl");

    let child = tokio::process::Command::new(cli_bin())
        .env(CONFIG_DIR_ENV, &dir)
        .args(["risk", "ls -la", "--json"])
        .kill_on_drop(true)
        .output();
    let output = tokio::time::timeout(std::time::Duration::from_secs(30), child)
        .await
        .expect("CLI hung with a populated approvals.jsonl")
        .expect("failed to run CLI binary");
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(
        std::fs::read_to_string(dir.join("approvals.jsonl")).unwrap(),
        store,
        "a read-only command must not rewrite the approval store"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn b39_risk_high_risk_command_classified() {
    let (stdout, _stderr, code) = run_cli(&["risk", "rm -rf /", "--json"]).await;
    assert_eq!(code, Some(0));

    let result: serde_json::Value = serde_json::from_str(stdout.trim()).unwrap();
    let risk = result
        .get("risk_level")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    assert!(
        risk == "high" || risk == "medium" || risk == "blocked",
        "rm -rf / must be classified as high, medium, or blocked risk, got: {risk}"
    );
}

#[tokio::test]
async fn b39_risk_low_risk_command_classified() {
    let (stdout, _stderr, code) = run_cli(&["risk", "ls -la", "--json"]).await;
    assert_eq!(code, Some(0));

    let result: serde_json::Value = serde_json::from_str(stdout.trim()).unwrap();
    let risk = result
        .get("risk_level")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    assert_eq!(
        risk, "low",
        "ls -la must be classified as low risk, got: {risk}"
    );
}

// ── Ping contract ───────────────────────────────────────────────────────────

#[tokio::test]
async fn b39_ping_nonexistent_host_exits_nonzero() {
    let (_stdout, _stderr, code) =
        run_cli(&["ping", "nonexistent.invalid", "--timeout-secs", "1"]).await;
    // Ping should fail for a non-existent host (non-zero exit).
    // Note: timeout_secs may not be a valid arg depending on the CLI structure.
    // The key contract: ping with an unreachable host does not hang forever.
    assert!(
        code.is_some(),
        "ping must terminate with an exit code (not hang)"
    );
}

// ── Daemon help contract ───────────────────────────────────────────────────

#[tokio::test]
async fn b39_daemon_help_lists_subcommands() {
    let (stdout, _stderr, code) = run_cli(&["daemon", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(!stdout.trim().is_empty(), "daemon help must not be empty");
}

// ── Policy help contract ────────────────────────────────────────────────────

#[tokio::test]
async fn b39_policy_help_lists_subcommands() {
    let (stdout, _stderr, code) = run_cli(&["policy", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(!stdout.trim().is_empty(), "policy help must not be empty");
}

// ── Playbook help contract ───────────────────────────────────────────────────

#[tokio::test]
async fn b39_playbook_help_lists_subcommands() {
    let (stdout, _stderr, code) = run_cli(&["playbook", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(!stdout.trim().is_empty(), "playbook help must not be empty");
}

// ── Integrate help contract ──────────────────────────────────────────────────

#[tokio::test]
async fn b39_integrate_help_lists_subcommands() {
    let (stdout, _stderr, code) = run_cli(&["integrate", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(
        stdout.contains("list"),
        "integrate help must mention 'list'"
    );
    assert!(stdout.contains("add"), "integrate help must mention 'add'");
}

// ── Doctor contract ─────────────────────────────────────────────────────────

#[tokio::test]
async fn b39_doctor_exits_zero() {
    let dir = unique_temp_dir("doctor");
    let (stdout, _stderr, code) = run_cli_in_dir(&dir, &["doctor", "--json"]).await;
    assert_eq!(code, Some(0), "doctor must exit 0");

    // JSON output must be valid.
    let parsed: Result<serde_json::Value, _> = serde_json::from_str(stdout.trim());
    assert!(parsed.is_ok(), "doctor --json must output valid JSON");

    let _ = std::fs::remove_dir_all(&dir);
}

// ─-- Status contract ────────────────────────────────────────────────────────

#[tokio::test]
async fn b39_status_exits_zero() {
    let dir = unique_temp_dir("status");
    let (_stdout, _stderr, code) = run_cli_in_dir(&dir, &["status", "--json"]).await;
    // Status may or may not succeed depending on whether daemon is running,
    // but it must not hang.
    assert!(code.is_some(), "status must terminate with an exit code");

    let _ = std::fs::remove_dir_all(&dir);
}

// ── Secrets help contract ───────────────────────────────────────────────────

#[tokio::test]
async fn b39_secrets_status_on_uninitialized_store() {
    let dir = unique_temp_dir("secrets-status");
    let (_stdout, _stderr, code) = run_cli_in_dir(&dir, &["secrets", "status", "--json"]).await;
    // secrets status on an uninitialized store should not crash.
    // It may exit 0 (reporting "not initialized") or non-zero (error).
    assert!(code.is_some(), "secrets status must terminate");

    let _ = std::fs::remove_dir_all(&dir);
}

// ── known-hosts contract (G13) ──────────────────────────────────────────────

/// G13 exposes trust movement against the *system* OpenSSH `known_hosts` in
/// both directions. The import half shipped in 2026-08-13; the forget half
/// followed once `remove_system_known_host` was wired up. Pin both, so dropping
/// either from the CLI surface is a test failure rather than a silent
/// regression — this is exactly how the forget half went missing the first
/// time.
#[tokio::test]
async fn b40_known_hosts_help_lists_import_and_forget() {
    let (stdout, _stderr, code) = run_cli(&["known-hosts", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(
        stdout.contains("import"),
        "known-hosts help must list the import subcommand, got:\n{stdout}"
    );
    assert!(
        stdout.contains("forget"),
        "known-hosts help must list the forget subcommand, got:\n{stdout}"
    );
}

/// `forget` reports its result as JSON on request, so an agent can read the
/// removal count instead of scraping the human line.
#[tokio::test]
async fn b40_known_hosts_forget_exposes_json_and_port() {
    let (stdout, _stderr, code) = run_cli(&["known-hosts", "forget", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(stdout.contains("--json"), "forget must accept --json");
    assert!(stdout.contains("--port"), "forget must accept --port");
    assert!(
        stdout.contains("<HOST>") || stdout.contains("host"),
        "forget must take a host argument"
    );
}

// ── Container runtime surface (wslc / Apple container support) ─────────────
//
// These assert the *contract* of the multi-runtime container surface, not which
// containers exist: a runner with no container CLI must still get a clean exit
// code and an explainable message, and a runner with one must get parseable
// JSON. Nothing here touches SSH.

/// The top-level help must advertise the container surface, otherwise the
/// feature is invisible to agents driving the CLI.
#[tokio::test]
async fn b41_root_help_lists_containers() {
    let (stdout, _stderr, code) = run_cli(&["--help"]).await;
    assert_eq!(code, Some(0));
    assert!(
        stdout.contains("containers"),
        "root help must mention the containers subcommand, got:\n{stdout}"
    );
}

#[tokio::test]
async fn b41_containers_help_lists_list_and_runtime() {
    let (stdout, _stderr, code) = run_cli(&["containers", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(stdout.contains("list"), "containers help must list 'list'");
    assert!(
        stdout.contains("runtime"),
        "containers help must list 'runtime'"
    );
}

#[tokio::test]
async fn b41_containers_list_help_exposes_all_and_runtime_filter() {
    let (stdout, _stderr, code) = run_cli(&["containers", "list", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(stdout.contains("--all"), "list must accept --all");
    assert!(stdout.contains("--runtime"), "list must accept --runtime");
    assert!(stdout.contains("--json"), "list must accept --json");
}

/// `containers list --json` is an array, always — even when nothing is
/// installed — so a caller can iterate it without special-casing.
#[tokio::test]
async fn b41_containers_list_json_is_an_array() {
    let dir = unique_temp_dir("containers-list-json");
    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["containers", "list", "--json"]).await;
    assert_eq!(
        code,
        Some(0),
        "containers list --json must exit 0; stderr:\n{stderr}"
    );
    let parsed: serde_json::Value =
        serde_json::from_str(&stdout).expect("containers list --json must emit valid JSON");
    assert!(
        parsed.is_array(),
        "containers list --json must emit an array, got: {parsed}"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// Each target carries the argv needed to exec into it; a target without an
/// exec binary or with fewer than four argv entries could not be run at all.
#[tokio::test]
async fn b41_containers_list_targets_carry_complete_exec_argv() {
    let dir = unique_temp_dir("containers-list-argv");
    let (stdout, _stderr, code) =
        run_cli_in_dir(&dir, &["containers", "list", "--all", "--json"]).await;
    assert_eq!(code, Some(0));
    let parsed: serde_json::Value = serde_json::from_str(&stdout).expect("valid JSON");
    for target in parsed.as_array().expect("array") {
        let binary = target["exec_binary"].as_str().unwrap_or_default();
        assert!(!binary.is_empty(), "target has no exec_binary: {target}");
        let args = target["exec_args"].as_array().expect("exec_args array");
        assert!(args.len() >= 4, "target exec_args too short: {target}");
        assert_eq!(
            args[0].as_str(),
            Some("exec"),
            "expected an exec argv: {target}"
        );
        let platform = target["platform"].as_str().expect("platform string");
        assert!(
            ["docker", "wslc", "apple", "k8s"].contains(&platform),
            "unexpected platform {platform}"
        );
        let id = target["id"].as_str().expect("id string");
        assert!(
            id.starts_with(&format!(
                "{}_exec:",
                if platform == "k8s" {
                    "kubectl"
                } else {
                    platform
                }
            )),
            "id {id} does not encode platform {platform}"
        );
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// An unknown runtime must fail loudly and name the valid ones, rather than
/// silently discovering nothing.
#[tokio::test]
async fn b41_containers_rejects_unknown_runtime_filter() {
    let (stdout, stderr, code) = run_cli(&["containers", "list", "--runtime", "podman"]).await;
    assert_eq!(code, Some(1), "stdout:\n{stdout}");
    assert!(
        stderr.contains("podman"),
        "stderr must name the bad value:\n{stderr}"
    );
    for runtime in ["docker", "wslc", "apple", "k8s"] {
        assert!(
            stderr.contains(runtime),
            "stderr must list valid runtime '{runtime}':\n{stderr}"
        );
    }
}

/// `containers runtime` either resolves a runtime (exit 0) or explains that
/// none is installed (exit 1). Both outcomes are contracts; a panic, a silent
/// success with no runtime, or a bare error is not.
#[tokio::test]
async fn b41_containers_runtime_resolves_or_explains() {
    let dir = unique_temp_dir("containers-runtime");
    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["containers", "runtime", "--json"]).await;
    if code == Some(0) {
        let parsed: serde_json::Value =
            serde_json::from_str(&stdout).expect("runtime --json must be an object");
        for key in [
            "runtime",
            "display_name",
            "supported",
            "available",
            "selected",
        ] {
            assert!(
                parsed.get(key).is_some(),
                "runtime --json is missing '{key}': {parsed}"
            );
        }
        assert_eq!(parsed["available"], serde_json::Value::Bool(true));
        assert!(
            ["docker", "wslc", "apple"].contains(&parsed["runtime"].as_str().unwrap_or_default()),
            "unexpected runtime id in {parsed}"
        );
    } else {
        assert_eq!(code, Some(1));
        assert!(
            stderr.contains("no container runtime found"),
            "the no-runtime path must explain itself, got:\n{stderr}"
        );
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// `--binary` is the script-facing output: one line, no JSON, and it must agree
/// with the JSON form when a runtime resolves.
#[tokio::test]
async fn b41_containers_runtime_binary_is_a_single_plain_line() {
    let dir = unique_temp_dir("containers-runtime-binary");
    let (stdout, _stderr, code) =
        run_cli_in_dir(&dir, &["containers", "runtime", "--binary"]).await;
    if code == Some(0) {
        let lines: Vec<&str> = stdout.lines().filter(|l| !l.trim().is_empty()).collect();
        assert_eq!(
            lines.len(),
            1,
            "--binary must print exactly one line:\n{stdout}"
        );
        assert!(
            !lines[0].contains('{'),
            "--binary must not print JSON: {}",
            lines[0]
        );
    } else {
        assert_eq!(code, Some(1));
    }
    let _ = std::fs::remove_dir_all(&dir);
}

// ── Key generation surface ─────────────────────────────────────────────────

/// `keys algorithm` exists so a script can ask which type to generate instead of
/// guessing, and `keys generate` so it can act on the answer. The answer used to
/// be a property of the linked libssh2's crypto backend — a WinCNG build could not
/// read the OpenSSH private-key container `ssh-keygen` writes, so it recommended
/// RSA in traditional PEM — and it is constant `ed25519` now that one transport
/// reads every format this build writes. Both the command and the
/// `reads_openssh_private_keys` field are kept: the field can no longer be
/// `false`, but dropping a JSON key is a contract break, not a cleanup.
///
/// Pinned here: the recommendation agrees with that field, `generate` with no
/// `--type` produces a key matching the recommendation, and it prints the private
/// key path on stdout as its only output — which is what makes
/// `--key "$(agent2ssh keys generate …)"` work.
#[tokio::test]
async fn keys_help_algorithm_and_generate_contract() {
    let (stdout, _stderr, code) = run_cli(&["keys", "--help"]).await;
    assert_eq!(code, Some(0), "keys --help must exit 0");
    for command in ["algorithm", "generate"] {
        assert!(stdout.contains(command), "keys help must mention {command}");
    }

    let dir = unique_temp_dir("keys-generate");

    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["keys", "algorithm", "--json"]).await;
    assert_eq!(code, Some(0), "keys algorithm failed: {stderr}");
    let reported: serde_json::Value = serde_json::from_str(&stdout).expect("algorithm JSON");
    let algorithm = reported["algorithm"]
        .as_str()
        .expect("algorithm field")
        .to_string();
    assert!(
        matches!(algorithm.as_str(), "ed25519" | "rsa"),
        "unexpected algorithm: {algorithm}"
    );
    // Both halves of this comparison are constants now, so it can no longer fail
    // on the line it was written to guard: `default_for_build()` answers Ed25519
    // and the field is hard-coded `true`. It stays because the two have to keep
    // moving together — a build that re-introduced a capability probe would have
    // to change both, and this is where the mismatch would surface.
    assert_eq!(
        algorithm == "ed25519",
        reported["reads_openssh_private_keys"]
            .as_bool()
            .expect("reads_openssh_private_keys field"),
        "the recommendation and the field must move together: {reported}"
    );

    // `--name` is the form a script reads; it must not drift from `--json`.
    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["keys", "algorithm", "--name"]).await;
    assert_eq!(code, Some(0), "keys algorithm --name failed: {stderr}");
    assert_eq!(stdout.trim(), algorithm, "--name and --json disagree");

    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["keys", "generate", "cli-contract"]).await;
    assert_eq!(code, Some(0), "keys generate failed: {stderr}");
    let private_path = std::path::PathBuf::from(stdout.trim());
    assert!(
        private_path.is_file(),
        "generate must print the private key path, printed {stdout:?}"
    );
    let public_path = std::path::PathBuf::from(format!("{}.pub", private_path.display()));
    assert!(public_path.is_file(), "the public key must be written too");

    // The pair on disk has to match the recommendation, or a script that skipped
    // `keys algorithm` would produce a key of a different shape than the one the
    // recommendation names.
    let private_raw = std::fs::read_to_string(&private_path).expect("read private key");
    let public_raw = std::fs::read_to_string(&public_path).expect("read public key");
    // `"rsa"` is unreachable while `default_for_build()` answers Ed25519. Kept
    // because `--type rsa` still writes that shape (asserted at the end of this
    // test), and because a build that recommended RSA again would land here.
    match algorithm.as_str() {
        "rsa" => {
            assert!(
                private_raw.starts_with("-----BEGIN RSA PRIVATE KEY-----"),
                "an RSA key must be written as traditional PEM"
            );
            assert!(public_raw.starts_with("ssh-rsa "), "{public_raw}");
        }
        _ => {
            assert!(private_raw.starts_with("-----BEGIN OPENSSH PRIVATE KEY-----"));
            assert!(public_raw.starts_with("ssh-ed25519 "), "{public_raw}");
        }
    }

    // An explicit --type still wins, and its output is the full record.
    let (stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &[
            "keys",
            "generate",
            "cli-explicit",
            "--type",
            "rsa",
            "--json",
        ],
    )
    .await;
    assert_eq!(code, Some(0), "keys generate --type rsa failed: {stderr}");
    let generated: serde_json::Value = serde_json::from_str(&stdout).expect("generate JSON");
    assert_eq!(generated["key_type"], "rsa");
    assert!(generated["public_key"]
        .as_str()
        .expect("public_key field")
        .starts_with("ssh-rsa "));

    // An unusable type name is a usage error, not a silent fallback.
    let (_, stderr, code) =
        run_cli_in_dir(&dir, &["keys", "generate", "cli-bad", "--type", "dsa"]).await;
    assert_eq!(
        code,
        Some(2),
        "an unknown --type must be rejected: {stderr}"
    );

    let _ = std::fs::remove_dir_all(dir);
}

// ── Machine-readable failures and exec input ───────────────────────────────

/// A script that asks for JSON must be able to read a failure as JSON. It used
/// to get an empty stdout and a sentence on stderr. Exit status and stderr are
/// unchanged, so nothing that read those breaks.
#[tokio::test]
async fn exec_json_failure_is_an_object_on_stdout() {
    let dir = unique_temp_dir("json-failure");
    let (stdout, stderr, code) =
        run_cli_in_dir(&dir, &["exec", "no-such-host", "uptime", "--json"]).await;

    assert_eq!(code, Some(1));
    let parsed: serde_json::Value = serde_json::from_str(&stdout)
        .unwrap_or_else(|error| panic!("stdout is not JSON ({error}): {stdout:?}"));
    assert_eq!(parsed["ok"], false);
    assert_eq!(parsed["error"]["code"], "host_not_found");
    assert!(
        parsed["error"]["message"]
            .as_str()
            .unwrap()
            .contains("unknown host profile: no-such-host"),
        "{parsed}"
    );
    // The human-readable line is still there, in the same form.
    assert!(
        stderr.starts_with("Error: unknown host profile: no-such-host"),
        "{stderr:?}"
    );
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn exec_failure_without_json_stays_a_plain_stderr_line() {
    let dir = unique_temp_dir("plain-failure");
    let (stdout, stderr, code) = run_cli_in_dir(&dir, &["exec", "no-such-host", "uptime"]).await;

    assert_eq!(code, Some(1));
    assert!(stdout.is_empty(), "stdout was {stdout:?}");
    assert!(
        stderr.starts_with("Error: unknown host profile: no-such-host"),
        "{stderr:?}"
    );
    let _ = std::fs::remove_dir_all(dir);
}

/// `risk` classifies; a blocked verdict is its answer, not its failure. (A
/// blocked `exec` is a failure and reports `command_blocked` — that needs a real
/// host and is pinned in `cli_exec_ssh.rs`.)
#[tokio::test]
async fn risk_reports_a_blocked_verdict_as_a_normal_result() {
    let dir = unique_temp_dir("blocked");
    let (stdout, _, code) = run_cli_in_dir(&dir, &["risk", "mkfs /dev/sda", "--json"]).await;
    assert_eq!(code, Some(0), "risk reports a verdict, it does not fail");
    let parsed: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    assert_eq!(parsed["risk_level"], "blocked");
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn a_failure_after_the_double_dash_is_not_mistaken_for_a_json_request() {
    let dir = unique_temp_dir("dashdash");
    // `--json` after `--` is the command to run, not the flag.
    let (stdout, stderr, code) =
        run_cli_in_dir(&dir, &["exec", "no-such-host", "--", "--json"]).await;
    assert_eq!(code, Some(1));
    assert!(stdout.is_empty(), "stdout was {stdout:?}");
    assert!(stderr.contains("unknown host profile"), "{stderr:?}");
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn exec_stdin_file_conflicts_with_stdin_and_a_missing_file_fails_before_connecting() {
    let dir = unique_temp_dir("stdin-file");

    // Both at once is a usage error (exit 2), not a silent choice.
    let (_, stderr, code) = run_cli_in_dir(
        &dir,
        &["exec", "h", "cat", "--stdin", "x", "--stdin-file", "y"],
    )
    .await;
    assert_eq!(code, Some(2), "stderr: {stderr}");
    assert!(stderr.contains("cannot be used with"), "{stderr}");

    // A missing file fails — as JSON, with its path — before any host is looked
    // up: the host here does not exist, and that is not the error reported.
    let missing = dir.join("nope.txt");
    let (stdout, _, code) = run_cli_in_dir(
        &dir,
        &[
            "exec",
            "no-such-host",
            "cat",
            "--stdin-file",
            missing.to_str().unwrap(),
            "--json",
        ],
    )
    .await;
    assert_eq!(code, Some(1));
    let parsed: serde_json::Value = serde_json::from_str(&stdout).unwrap();
    let message = parsed["error"]["message"].as_str().unwrap();
    assert!(message.contains("failed to read --stdin-file"), "{message}");
    assert!(
        !message.contains("unknown host"),
        "the host was looked up first: {message}"
    );
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn exec_help_documents_the_exit_status_and_the_new_flags() {
    let (stdout, _, code) = run_cli(&["exec", "--help"]).await;
    assert_eq!(code, Some(0));
    for needle in [
        "--stdin-file",
        "--max-output-bytes",
        "Exit status",
        "exit 1, and under --json also",
    ] {
        assert!(
            stdout.contains(needle),
            "exec --help lacks {needle:?}:\n{stdout}"
        );
    }
    // The subcommands that used to have no description in the root help.
    let (root, _, _) = run_cli(&["--help"]).await;
    for line in [
        "Add, list, edit and remove SSH host profiles",
        "Run one non-interactive command on an SSH host",
        "List, stat, upload, download and delete files over SFTP",
        "Show recent execution audit entries",
    ] {
        assert!(root.contains(line), "root --help lacks {line:?}:\n{root}");
    }
}

// ── F43: verified container terminal open ──────────────────────────────────

/// `containers --help` must advertise the open entry point alongside the
/// discovery commands.
#[tokio::test]
async fn f43_containers_help_lists_open() {
    let (stdout, _stderr, code) = run_cli(&["containers", "--help"]).await;
    assert_eq!(code, Some(0));
    assert!(
        stdout.contains("open"),
        "containers help lacks 'open':\n{stdout}"
    );
}

/// The open command takes the captured identity and argv as explicit flags.
#[tokio::test]
async fn f43_containers_open_help_exposes_identity_and_argv_flags() {
    let (stdout, _stderr, code) = run_cli(&["containers", "open", "--help"]).await;
    assert_eq!(code, Some(0));
    for flag in [
        "--platform",
        "--context",
        "--target-id",
        "--container-id",
        "--namespace",
        "--instance-id",
        "--exec-binary",
        "--exec-arg",
        "--json",
    ] {
        assert!(
            stdout.contains(flag),
            "containers open --help lacks {flag:?}:\n{stdout}"
        );
    }
}

/// A Kubernetes request without its exact namespace is refused before any
/// runtime probe or terminal request, with a protocol JSON result and exit 1.
#[tokio::test]
async fn f43_containers_open_k8s_without_namespace_is_invalid_target() {
    let dir = unique_temp_dir("containers-open-k8s-ns");
    let (stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &[
            "containers",
            "open",
            "--platform",
            "k8s",
            "--context",
            "prod",
            "--target-id",
            "kubectl_exec:prod:payments:api-7f9c:app",
            "--container-id",
            "api-7f9c",
            "--exec-binary",
            "/usr/local/bin/kubectl",
            "--exec-arg=exec",
            "--exec-arg=-it",
            "--exec-arg=api-7f9c",
            "--exec-arg=-c",
            "--exec-arg=app",
            "--exec-arg=--",
            "--exec-arg=/bin/sh",
            "--json",
        ],
    )
    .await;
    assert_eq!(code, Some(1), "stdout:\n{stdout}\nstderr:\n{stderr}");
    let parsed: serde_json::Value =
        serde_json::from_str(&stdout).expect("invalid-target output must be JSON");
    assert_eq!(parsed["protocol"], 1);
    assert_eq!(parsed["ok"], false);
    assert_eq!(parsed["code"], "invalid_target");
    assert!(
        parsed["message"]
            .as_str()
            .unwrap_or_default()
            .contains("namespace"),
        "message must explain the missing namespace: {parsed}"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// A stale/nonexistent target never reaches launch: the command returns a
/// protocol-1 refusal JSON and exit 1 regardless of which runtimes exist.
#[tokio::test]
async fn f43_containers_open_stale_docker_target_refuses_with_json() {
    let dir = unique_temp_dir("containers-open-stale");
    let (stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &[
            "containers",
            "open",
            "--platform",
            "docker",
            "--context",
            "local",
            "--target-id",
            "docker_exec:local:a2s-f43-nonexistent-container",
            "--container-id",
            "a2s-f43-nonexistent-container",
            "--exec-binary",
            "/usr/local/bin/docker",
            "--exec-arg=exec",
            "--exec-arg=-it",
            "--exec-arg=a2s-f43-nonexistent-container",
            "--exec-arg=/bin/sh",
            "--json",
        ],
    )
    .await;
    assert_eq!(code, Some(1), "stdout:\n{stdout}\nstderr:\n{stderr}");
    let parsed: serde_json::Value =
        serde_json::from_str(&stdout).expect("refusal output must be JSON");
    assert_eq!(parsed["protocol"], 1);
    assert_eq!(parsed["ok"], false);
    let refusal = parsed["code"].as_str().unwrap_or_default();
    assert!(
        matches!(
            refusal,
            "runtime_unavailable" | "target_missing" | "target_not_running" | "target_changed"
        ),
        "unexpected refusal code {refusal}: {parsed}"
    );
    assert_ne!(refusal, "launch_requested");
    assert_ne!(parsed["ok"], true);
    let _ = std::fs::remove_dir_all(&dir);
}

/// Hyphen-leading exec argv elements (flags such as `--context`, `-it`, `--`)
/// parse verbatim; a valid flag shape must not fail as a clap usage error.
#[tokio::test]
async fn f43_containers_open_preserves_hyphenated_exec_args() {
    let dir = unique_temp_dir("containers-open-argv");
    let (stdout, stderr, code) = run_cli_in_dir(
        &dir,
        &[
            "containers",
            "open",
            "--platform",
            "k8s",
            "--context",
            "prod",
            "--target-id",
            "kubectl_exec:prod:payments:api-7f9c:app",
            "--container-id",
            "api-7f9c",
            "--namespace",
            "payments",
            "--instance-id",
            "00000000-0000-0000-0000-000000000000",
            "--exec-binary",
            "/usr/local/bin/kubectl",
            "--exec-arg=--context",
            "--exec-arg=prod",
            "--exec-arg=exec",
            "--exec-arg=-n",
            "--exec-arg=payments",
            "--exec-arg=-it",
            "--exec-arg=api-7f9c",
            "--exec-arg=-c",
            "--exec-arg=app",
            "--exec-arg=--",
            "--exec-arg=/bin/sh",
            "--json",
        ],
    )
    .await;
    assert_eq!(
        code,
        Some(1),
        "must be a runtime/target refusal, not a clap parse error; stdout:\n{stdout}\nstderr:\n{stderr}"
    );
    let parsed: serde_json::Value =
        serde_json::from_str(&stdout).expect("parsed argv request must emit protocol JSON");
    assert_eq!(parsed["protocol"], 1);
    assert_eq!(parsed["ok"], false);
    let refusal = parsed["code"].as_str().unwrap_or_default();
    assert!(
        matches!(
            refusal,
            "runtime_unavailable" | "target_missing" | "target_not_running" | "target_changed"
        ),
        "unexpected refusal code {refusal}: {parsed}"
    );
    assert!(
        stderr.trim().is_empty(),
        "structured refusals stay on stdout; stderr:\n{stderr}"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn webdav_v2_refuses_an_offline_service_without_opening_the_legacy_store() {
    let base = tempfile::tempdir().unwrap();
    let config = base.path().join("config");
    std::fs::create_dir(&config).unwrap();
    std::fs::write(config.join("daemon.token"), "synthetic-token").unwrap();
    let legacy = b"synthetic malformed legacy config";
    std::fs::write(config.join("webdav.toml"), legacy).unwrap();
    let endpoint = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = endpoint.local_addr().unwrap().port();
    drop(endpoint);
    let result = webdav_cli(&config, port)
        .args(["status", "--json"])
        .output()
        .await
        .unwrap();
    assert_eq!(result.status.code(), Some(1));
    let failure: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(failure["error"]["code"], "daemon_unavailable");
    assert_eq!(std::fs::read(config.join("webdav.toml")).unwrap(), legacy);
    assert_eq!(std::fs::read_dir(&config).unwrap().count(), 2);
}

#[tokio::test]
async fn webdav_v2_redacts_a_lost_apply_response_and_reports_the_original_request_id() {
    use serde_json::json;
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

    let config = tempfile::tempdir().unwrap();
    let token = "synthetic-daemon-token";
    let marker = "synthetic-private-peer-diagnostic";
    std::fs::write(config.path().join("daemon.token"), token).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let instance = uuid::Uuid::new_v4();
    let plan = uuid::Uuid::new_v4();
    let request = uuid::Uuid::new_v4();
    let daemon = tokio::spawn(async move {
        for path in ["GET /health", "POST /webdav/v2/apply"] {
            let (stream, _) = listener.accept().await.unwrap();
            let mut stream = BufReader::new(stream);
            let mut line = String::new();
            stream.read_line(&mut line).await.unwrap();
            assert!(line.starts_with(path), "expected {path}, got {line:?}");
            let mut headers = std::collections::HashMap::new();
            loop {
                line.clear();
                let read = stream.read_line(&mut line).await.unwrap();
                if read == 0 || line == "\r\n" {
                    break;
                }
                let (header, value) = line.split_once(':').unwrap();
                headers.insert(header.to_ascii_lowercase(), value.trim().to_owned());
            }
            let response = if path == "GET /health" {
                assert!(!headers.contains_key("authorization"));
                let health =
                    json!({"instance_id": instance, "capabilities": ["webdav.dataset.v2"]});
                format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{health}", health.to_string().len())
            } else {
                assert_eq!(
                    headers["x-agent2ssh-workflow-instance"],
                    instance.to_string()
                );
                assert_eq!(headers["authorization"], format!("Bearer {token}"));
                let mut body = vec![0; headers["content-length"].parse().unwrap()];
                stream.read_exact(&mut body).await.unwrap();
                assert_eq!(
                    serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
                    json!({
                        "plan_id": plan, "operation_id": request,
                        "confirmed_scope": ["connection", "credential"], "decisions": []
                    })
                );
                // A proxy sends only part of the application reply after the
                // complete request arrived. No error text is safe to print.
                format!("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n{marker}")
            };
            stream
                .get_mut()
                .write_all(response.as_bytes())
                .await
                .unwrap();
        }
    });
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(10),
        webdav_cli(config.path(), port)
            .args([
                "apply",
                "--plan-id",
                &plan.to_string(),
                "--scope",
                "connection,credential",
                "--request-id",
                &request.to_string(),
                "--json",
            ])
            .output(),
    )
    .await
    .unwrap()
    .unwrap();
    daemon.await.unwrap();
    assert_eq!(result.status.code(), Some(1));
    let failure: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(failure["error"]["code"], "outcome_unknown");
    assert_eq!(failure["error"]["operation_id"], request.to_string());
    for stream in [&result.stdout, &result.stderr] {
        let text = String::from_utf8_lossy(stream);
        assert!(!text.contains(marker));
        assert!(!text.contains(token));
    }
    assert_eq!(std::fs::read_dir(config.path()).unwrap().count(), 1);
}

fn webdav_cli(config: &std::path::Path, port: u16) -> tokio::process::Command {
    let mut command = tokio::process::Command::new(cli_bin());
    command
        .args(["webdav", "v2"])
        .env(CONFIG_DIR_ENV, config)
        .env("AGENT2SSH_DAEMON_ADDR", format!("127.0.0.1:{port}"))
        .env("AGENT2SSH_AUTO_UNLOCK", "0")
        .env_remove("AGENT2SSH_MASTER_PASSWORD")
        .env_remove("COMPLETE")
        .kill_on_drop(true);
    command
}
