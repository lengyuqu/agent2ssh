//! Resident environment sessions, exercised against real shells.
//!
//! Like `tests/local_exec.rs`, the "server" is this machine: each test opens a
//! real shell process, sends commands through the sentinel protocol and reads
//! the captured output back. No daemon, no SSH.
//!
//! Every test mutates the process-global session cap
//! (`AGENT2SSH_MAX_RESIDENT_SESSIONS`), so they are `#[serial]` per the
//! project's rule for anything that touches process-level environment.

use agent2ssh::resident_session::{
    resident_close_core, resident_exec_core, resident_list_core, resident_open_core,
    ResidentSessionInfo,
};
#[cfg(windows)]
use agent2ssh::resident_session::{
    resident_exec_with_status_core, CommandStatus, CommandStatusSource, ResidentExecResult,
};
use uuid::Uuid;

// Keeps the audit log and config of these tests off the real `~/.agent2ssh`.
mod common;
fn unlock_session_cap() {
    // 0 = unlimited: keep parallel tests from colliding on the default cap of
    // 8. Read per call, like every other AGENT2SSH_* knob.
    std::env::set_var(agent2ssh::resident_session::MAX_SESSIONS_ENV, "0");
}

/// The environment each test lives in. Windows prefers the explicitly named
/// PowerShell; elsewhere the default shell (a POSIX shell reading stdin)
/// exercises the same sentinel protocol through the `PosixDashC` framing.
fn environment() -> &'static str {
    if cfg!(windows) {
        "local:pwsh"
    } else {
        "local"
    }
}

async fn open_session() -> ResidentSessionInfo {
    resident_open_core(environment())
        .await
        .expect("resident session should open in a shell this machine has")
}

async fn exec(session: &ResidentSessionInfo, command: &str) -> agent2ssh::types::ExecResult {
    resident_exec_core(
        session.id,
        command.to_string(),
        None,
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .expect("resident exec should succeed")
}

#[cfg(windows)]
async fn exec_with_status(session: &ResidentSessionInfo, command: &str) -> ResidentExecResult {
    resident_exec_with_status_core(
        session.id,
        command.to_string(),
        Some(15),
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .unwrap_or_else(|error| panic!("resident exec {command:?}: {error}"))
}

#[tokio::test]
#[serial_test::serial]
async fn shell_state_persists_across_commands() {
    unlock_session_cap();
    let session = open_session().await;

    if cfg!(windows) {
        exec(&session, "Set-Location $env:TEMP").await;
        let result = exec(&session, "Get-Location").await;
        assert!(
            result.stdout.to_lowercase().contains("temp"),
            "cwd must persist across commands, got: {}",
            result.stdout
        );
    } else {
        exec(&session, "cd /tmp").await;
        let result = exec(&session, "pwd").await;
        assert!(
            result.stdout.contains("tmp"),
            "cwd must persist across commands, got: {}",
            result.stdout
        );
    }

    resident_close_core(session.id).await.expect("close");
}

// `exit 3` inside the shell is the sentinel protocol's honest failure: the
// shell dies before the sentinel line runs, the session is declared dead, and
// the caller learns the shell's own exit code.
#[tokio::test]
#[serial_test::serial]
async fn exiting_the_shell_kills_the_session_and_reports_its_code() {
    unlock_session_cap();
    let session = open_session().await;

    let error = resident_exec_core(
        session.id,
        "exit 3".to_string(),
        None,
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .expect_err("a command that exits the shell must fail the exec");
    let message = error.to_string();
    assert!(
        message.contains("3"),
        "the shell's exit code must reach the caller, got: {message}"
    );
    assert!(
        message.contains("dead"),
        "the caller must learn the session is dead, got: {message}"
    );

    // And the session is really gone: a second command cannot resurrect it.
    let error = resident_exec_core(
        session.id,
        "echo anything".to_string(),
        None,
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .expect_err("the session is dead");
    assert!(error.to_string().contains("dead"));
}

#[tokio::test]
#[serial_test::serial]
async fn a_timed_out_command_kills_the_session() {
    unlock_session_cap();
    let session = open_session().await;

    #[cfg(unix)]
    let shell_pid: libc::pid_t = exec(&session, "echo $$")
        .await
        .stdout
        .trim()
        .parse()
        .unwrap();

    let command = if cfg!(windows) {
        "Start-Sleep -Seconds 30"
    } else {
        "sleep 30"
    };
    let error = resident_exec_core(
        session.id,
        command.to_string(),
        Some(1),
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .expect_err("a command past its deadline must fail");
    let message = error.to_string();
    assert!(
        message.contains("timed out"),
        "the timeout must be named, got: {message}"
    );
    assert!(
        message.contains("killed"),
        "the caller must learn the session was killed, got: {message}"
    );

    // A zombie still responds to signal 0. Check before another session API
    // or the periodic sweep can accidentally do the missing wait for us.
    #[cfg(unix)]
    {
        assert!(shell_pid > 0);
        let result = unsafe { libc::kill(shell_pid, 0) };
        let error = std::io::Error::last_os_error();
        assert_eq!(result, -1, "timed-out shell {shell_pid} was not reaped");
        assert_eq!(error.raw_os_error(), Some(libc::ESRCH));
    }

    let error = resident_exec_core(
        session.id,
        "echo anything".to_string(),
        None,
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .expect_err("the session is dead");
    assert!(error.to_string().contains("dead"));
}

#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn native_command_exit_code_reaches_the_result() {
    unlock_session_cap();
    let session = open_session().await;

    // A native command sets $LASTEXITCODE; the sentinel reports it.
    let result = exec(&session, "cmd /c exit 3").await;
    assert_eq!(result.exit_code, Some(3));

    // A cmdlet-only command has no exit code. The frame resets
    // $LASTEXITCODE first, so the result must be "none" rather than a stale
    // value left behind by the previous command.
    let result = exec(&session, "Write-Output hello").await;
    assert_eq!(result.exit_code, None);
    assert!(result.stdout.contains("hello"));

    resident_close_core(session.id).await.expect("close");
}

#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn powershell_reports_last_statement_separately_from_the_current_frame_native_code() {
    use CommandStatus::{Failed, Succeeded, Unknown};
    use CommandStatusSource::{PowershellInvocation, PowershellLastStatement};

    unlock_session_cap();
    let session = open_session().await;
    let cases = [
        ("Write-Output ok", Succeeded, None, PowershellLastStatement),
        (
            "Write-Error nonterminating",
            Failed,
            None,
            PowershellLastStatement,
        ),
        ("cmd /c exit 0", Succeeded, Some(0), PowershellLastStatement),
        ("cmd /c exit 7", Failed, Some(7), PowershellLastStatement),
        (
            "cmd /c exit -17",
            Failed,
            Some(-17),
            PowershellLastStatement,
        ),
        (
            "cmd /c exit 7; Write-Output ok",
            Succeeded,
            Some(7),
            PowershellLastStatement,
        ),
        (
            "Write-Output fresh",
            Succeeded,
            None,
            PowershellLastStatement,
        ),
        ("throw 'terminating'", Failed, None, PowershellInvocation),
        ("Write-Output (1 + * 3)", Failed, None, PowershellInvocation),
        ("return 'early'", Unknown, None, PowershellInvocation),
    ];
    for (command, status, exit_code, source) in cases {
        let result = exec_with_status(&session, command).await;
        assert_eq!(result.command_status, status, "{command}: {result:?}");
        assert_eq!(
            result.command_status_source, source,
            "{command}: {result:?}"
        );
        assert_eq!(result.exec.exit_code, exit_code, "{command}: {result:?}");
        assert!(result.exec.stderr.is_empty());
    }

    use base64::{engine::general_purpose::STANDARD, Engine as _};

    // Render the state value as ASCII so this checks the input and retained
    // script state independently of the shell's console output code page.
    let result = exec_with_status(
        &session,
        "if ($true) {\n  $saved = '持久状态'\n  function Get-ResidentState {\n    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($saved))\n  }\n}\nGet-ResidentState",
    )
    .await;
    assert_eq!(result.command_status, Succeeded);
    let expected = STANDARD.encode("持久状态");
    assert_eq!(result.exec.stdout.trim(), expected);
    let result = exec_with_status(&session, "Get-ResidentState; Get-Variable __a2s_status_*").await;
    assert_eq!(result.exec.stdout.trim(), expected);

    let output = exec_with_status(
        &session,
        "[Console]::OutputEncoding.WebName; [Console]::OutputEncoding.GetPreamble().Length; Write-Output '中文输出'",
    )
    .await;
    assert_eq!(
        output.exec.stdout.lines().collect::<Vec<_>>(),
        ["utf-8", "0", "中文输出"]
    );
    let directory = tempfile::Builder::new()
        .prefix("会话 目录[")
        .tempdir()
        .unwrap();
    let literal = directory.path().to_string_lossy().replace('\'', "''");
    let result =
        exec_with_status(&session, &format!("Set-Location -LiteralPath '{literal}'")).await;
    assert_eq!(result.command_status, Succeeded);
    let result = exec_with_status(&session, "(Get-Location).Path").await;
    let observed = result.exec.stdout.trim();
    assert!(observed.contains("会话 目录["), "{observed:?}");
    // PowerShell expands a Windows short TEMP path such as ADMINI~1.
    assert_eq!(
        std::path::Path::new(observed).canonicalize().unwrap(),
        directory.path().canonicalize().unwrap()
    );
    assert_eq!(result.command_status, Succeeded);
    resident_close_core(session.id).await.expect("close");
}

#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn merged_output_is_ordered_before_the_frame_and_truncation_is_per_capture() {
    unlock_session_cap();
    let session = open_session().await;
    let result = exec_with_status(
        &session,
        "[Console]::Write('stdout-1'); [Console]::Error.Write('stderr-2'); [Console]::Write('stdout-3')",
    )
    .await;
    assert_eq!(result.command_status, CommandStatus::Succeeded);
    assert_eq!(result.exec.stdout, "stdout-1stderr-2stdout-3");
    assert!(result.exec.stderr.is_empty());

    let large = exec_with_status(
        &session,
        "[Console]::Write('x' * (4MB + 4096)); [Console]::Error.Write('tail')",
    )
    .await;
    assert_eq!(large.command_status, CommandStatus::Succeeded);
    assert!(large.exec.truncated);
    assert!(large.exec.dropped_bytes >= 4096);
    assert!(large.exec.stdout.ends_with("tail"));

    let next = exec_with_status(&session, "Write-Output next").await;
    assert_eq!(next.exec.stdout.trim(), "next");
    assert!(!next.exec.truncated);
    assert_eq!(next.exec.dropped_bytes, 0);
    resident_close_core(session.id).await.expect("close");
}

#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn malformed_completion_kills_the_session_before_another_command_can_run() {
    unlock_session_cap();
    let session = open_session().await;
    let malformed = resident_exec_core(
        session.id,
        "$global:LASTEXITCODE = 'invalid-native-code'".to_string(),
        Some(5),
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .expect_err("the completion frame contains an invalid native code");
    assert!(malformed
        .to_string()
        .contains("invalid resident command completion frame"));
    let dead = resident_exec_core(
        session.id,
        "Write-Output should-not-run".to_string(),
        Some(5),
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .expect_err("refuse the next command after a corrupt frame");
    assert!(dead.to_string().contains("session is dead"));
    resident_close_core(session.id).await.expect("close");
}

#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn quoted_output_survives_the_round_trip() {
    // cmd's MSVCRT quoting trap is a one-shot-path lesson; here the command
    // reaches a live shell through stdin, where quoting is the shell's own
    // business — but pin it anyway.
    unlock_session_cap();
    let session = open_session().await;
    let result = exec(&session, "Write-Output \"hi there\"").await;
    assert!(result.stdout.contains("hi there"), "got: {}", result.stdout);
    resident_close_core(session.id).await.expect("close");
}

// ── cmd.exe: the other Windows shell family ────────────────────────────────
//
// `local:cmd` is the only environment that exercises the `CmdSlashC` framing:
// the frame is joined with CRLF (cmd treats a lone LF as a line end too, but
// the frame stays with the convention), the sentinel reads `%ERRORLEVEL%`, and
// cmd echoes every line it reads back before running it. These tests pin that
// the echoed input is skipped rather than captured, and that `%VAR%`
// expansion — cmd's own syntax, not PowerShell's — reaches the caller.

#[cfg(windows)]
async fn open_cmd_session() -> ResidentSessionInfo {
    unlock_session_cap();
    resident_open_core("local:cmd")
        .await
        .expect("cmd.exe is on every Windows install")
}

#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn cmd_shell_state_persists_across_commands() {
    let session = open_cmd_session().await;

    let result = exec(&session, "cd /d %TEMP%").await;
    assert_eq!(result.exit_code, Some(0), "cd: {}", result.stderr);

    let result = exec(&session, "echo %CD%").await;
    assert!(
        result.stdout.to_lowercase().contains("temp"),
        "cmd's cwd must persist across commands, got: {}",
        result.stdout
    );

    // `set` is cmd's export. The value surviving into the *next* command is
    // what proves one shell is really being reused rather than respawned.
    exec(&session, "set AGENT2SSH_RESIDENT_TEST=hot-path").await;
    let result = exec(&session, "echo %AGENT2SSH_RESIDENT_TEST%").await;
    assert!(
        result.stdout.contains("hot-path"),
        "cmd variables must persist across commands, got: {}",
        result.stdout
    );

    resident_close_core(session.id).await.expect("close");
}

#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn cmd_reports_exit_codes_without_leaking_its_echoed_frame() {
    let session = open_cmd_session().await;

    let result = exec(&session, "echo marker").await;
    assert_eq!(result.exit_code, Some(0), "echo: {}", result.stderr);
    assert!(result.stdout.contains("marker"), "got: {}", result.stdout);
    assert!(
        !result.stdout.contains("__A2S_DONE"),
        "cmd echoes each line it reads, so the sentinel line must be skipped \
         rather than captured; got: {}",
        result.stdout
    );

    // A failing native command reports its code through %ERRORLEVEL% without
    // taking the shell down — the session stays warm for the next command.
    let result = exec(&session, "cmd /c exit 7").await;
    assert_eq!(result.exit_code, Some(7));

    let result = exec(&session, "echo alive").await;
    assert_eq!(result.exit_code, Some(0));
    assert!(result.stdout.contains("alive"), "got: {}", result.stdout);

    resident_close_core(session.id).await.expect("close");
}

#[tokio::test]
#[serial_test::serial]
async fn close_removes_the_session() {
    unlock_session_cap();
    let session = open_session().await;
    let host = resident_close_core(session.id).await.expect("close");
    assert_eq!(host, environment());

    let error = resident_exec_core(
        session.id,
        "echo anything".to_string(),
        None,
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .expect_err("the session no longer exists");
    assert!(error.to_string().contains("unknown"));
}

#[tokio::test]
#[serial_test::serial]
async fn list_reports_open_sessions() {
    unlock_session_cap();
    let session = open_session().await;
    let listed = resident_list_core().await;
    let mine = listed
        .iter()
        .find(|entry| entry.id == session.id)
        .expect("the fresh session is listed");
    assert_eq!(mine.host, environment());
    assert!(!mine.dead);
    resident_close_core(session.id).await.expect("close");
}

#[tokio::test]
#[serial_test::serial]
async fn container_hosts_are_refused() {
    unlock_session_cap();
    let error = resident_open_core("local:docker:abc123")
        .await
        .expect_err("containers are one-shot exec targets");
    assert!(
        error.to_string().contains("container"),
        "the refusal should say why, got: {error}"
    );
}

#[tokio::test]
#[serial_test::serial]
async fn unknown_environments_are_refused_with_the_selectable_list() {
    unlock_session_cap();
    let error = resident_open_core("local:pwsx")
        .await
        .expect_err("an unknown environment is a refusal, never a fallback");
    let message = error.to_string();
    for id in agent2ssh::local_exec::LocalEnvironment::SELECTABLE_IDS {
        assert!(
            message.contains(id),
            "the refusal should list {id} as selectable, got: {message}"
        );
    }
}

#[tokio::test]
#[serial_test::serial]
async fn unknown_session_ids_are_refused() {
    unlock_session_cap();
    let error = resident_exec_core(
        Uuid::new_v4(),
        "echo anything".to_string(),
        None,
        agent2ssh::types::RiskLevel::Low,
        "test",
        None,
        None,
        None,
    )
    .await
    .expect_err("no such session");
    assert!(error.to_string().contains("unknown resident session"));
}

/// A custom environment's variables, directory and prelude reach a resident
/// session too: its shell is spawned once with them and they persist.
#[tokio::test]
#[serial_test::serial]
async fn a_custom_environment_reaches_a_resident_session() {
    use agent2ssh::store::CONFIG_DIR_ENV;

    unlock_session_cap();
    let dir = std::env::temp_dir().join(format!("a2s-resident-env-{}", Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let (prelude, show, base) = if cfg!(windows) {
        (
            "$env:A2S_FROM_PRELUDE = 'pre'",
            // Braced, because `$env:NAME:` is ambiguous to PowerShell's parser:
            // it reads `NAME:` as the variable name and expands to nothing, so
            // the unbraced form silently drops the variable before the colon.
            "\"${env:A2S_CUSTOM}:${env:A2S_FROM_PRELUDE}\"",
            "pwsh",
        )
    } else {
        (
            "export A2S_FROM_PRELUDE=pre",
            "echo \"$A2S_CUSTOM:$A2S_FROM_PRELUDE\"",
            "default",
        )
    };
    std::fs::write(
        dir.join(agent2ssh::local_environments::ENVIRONMENTS_FILE),
        format!(
            "[[environment]]\nid = \"resident-env\"\nbase = \"{base}\"\nprelude = \"{prelude}\"\n\
             [environment.env]\nA2S_CUSTOM = \"from-config\"\n"
        ),
    )
    .unwrap();
    std::env::set_var(CONFIG_DIR_ENV, &dir);
    agent2ssh::local_environments::reload();

    let session = resident_open_core("local:resident-env")
        .await
        .expect("a custom environment should open as a resident session");
    let result = exec(&session, show).await;
    assert!(
        result.stdout.contains("from-config:pre"),
        "the session shell should carry the variable and the prelude: {:?}",
        result.stdout
    );
    resident_close_core(session.id).await.expect("close");

    common::restore_default_config_env();
    agent2ssh::local_environments::reload();
    let _ = std::fs::remove_dir_all(&dir);
}
