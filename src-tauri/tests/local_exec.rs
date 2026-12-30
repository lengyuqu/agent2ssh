//! Integration tests for the local exec target.
//!
//! No fixture and no network are needed: the "server" is this machine. What they
//! do need is process-global environment — the config dir the audit log lands in,
//! the shell under test, and the exec-depth marker — so every test here is
//! serialized and runs under its own [`IsolatedEnv`].
//!
//! The shell is pinned to `cmd.exe` on Windows and `/bin/sh` elsewhere rather
//! than left to `default_shell()`, because the assertions below are written
//! against those shells' quoting rules. `resolve_shell` reads the override per
//! call precisely so this is possible.

use std::path::PathBuf;
use std::time::{Duration, Instant};

mod common;

use agent2ssh::container_runtime::{available as available_runtimes, ContainerRuntime};
use agent2ssh::store::{list_audit_raw, CONFIG_DIR_ENV};
use agent2ssh::types::{AuditEntry, AuditFilter, ExecRequest};
use agent2ssh::{
    exec_local_core, ExecTarget, LOCAL_EXEC_DEPTH_ENV, LOCAL_EXEC_SHELL_ENV, LOCAL_TARGET_ID,
};

#[cfg(unix)]
const TEST_SHELL: &str = "/bin/sh";
#[cfg(windows)]
const TEST_SHELL: &str = "cmd.exe";

/// A command that echoes whatever is piped into it.
#[cfg(unix)]
const STDIN_ECHO: &str = "cat";
#[cfg(windows)]
const STDIN_ECHO: &str = "findstr .";

/// A command that stays busy well past any timeout used here.
#[cfg(unix)]
const LONG_COMMAND: &str = "sleep 30";
#[cfg(windows)]
const LONG_COMMAND: &str = "ping -n 30 127.0.0.1";

/// Point the app at a throwaway config dir and pin the shell. Restores and
/// removes both on drop, so a panicking assertion cannot leak state into the
/// next test.
struct IsolatedEnv {
    dir: PathBuf,
}

impl IsolatedEnv {
    fn new(label: &str) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "a2s-local-exec-{label}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).expect("create isolated config dir");
        std::env::set_var(CONFIG_DIR_ENV, &dir);
        std::env::set_var(LOCAL_EXEC_SHELL_ENV, TEST_SHELL);
        std::env::remove_var(LOCAL_EXEC_DEPTH_ENV);
        Self { dir }
    }

    fn marker(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }
}

impl Drop for IsolatedEnv {
    fn drop(&mut self) {
        // Back to the isolated default, not unset: unset would send later tests
        // to the real config directory.
        common::restore_default_config_env();
        std::env::remove_var(LOCAL_EXEC_SHELL_ENV);
        std::env::remove_var(LOCAL_EXEC_DEPTH_ENV);
        let _ = std::fs::remove_dir_all(&self.dir);
        // The registry of user-defined environments is process-wide and only
        // changes on `reload`, so a test that defined some would otherwise leak
        // them into the next one. The restored config dir has no such file.
        agent2ssh::local_environments::reload();
    }
}

fn local_request(command: &str) -> ExecRequest {
    ExecRequest {
        host: LOCAL_TARGET_ID.to_string(),
        command: command.to_string(),
        // The commands here are benign, but `force` keeps the suite from failing
        // if the risk classifier scores a redirection as high.
        force: true,
        timeout_secs: Some(30),
        stdin: None,
        max_output_bytes: None,
        reason: Some("local exec integration test".to_string()),
        change_id: None,
        side_effect: None,
        source: Some("test".to_string()),
    }
}

fn audit_entries() -> Vec<AuditEntry> {
    list_audit_raw(&AuditFilter {
        limit: 50,
        ..AuditFilter::default()
    })
    .expect("read audit log")
}

#[tokio::test]
#[serial_test::serial]
async fn local_exec_captures_stdout_exit_code_and_audit_entry() {
    let _env = IsolatedEnv::new("stdout");

    let result = exec_local_core(local_request("echo hello-local"))
        .await
        .expect("local exec");

    assert_eq!(result.host, LOCAL_TARGET_ID);
    assert_eq!(result.exit_code, Some(0));
    assert!(
        result.stdout.contains("hello-local"),
        "stdout was {:?}",
        result.stdout
    );
    assert!(result.stderr.is_empty(), "stderr was {:?}", result.stderr);

    // The local target must not be a quieter code path than SSH: a successful
    // run has to land in the same audit log, under the reserved host id.
    let entries = audit_entries();
    assert_eq!(entries.len(), 1, "expected exactly one audit entry");
    assert_eq!(entries[0].host, LOCAL_TARGET_ID);
    assert_eq!(entries[0].exit_code, Some(0));
    // The audit log has to be readable as local-vs-remote without the reader
    // knowing that `local` is a reserved spelling.
    assert_eq!(entries[0].target(), ExecTarget::Local);
}

#[tokio::test]
#[serial_test::serial]
async fn local_exec_keeps_stderr_out_of_stdout() {
    let _env = IsolatedEnv::new("stderr");

    let result = exec_local_core(local_request("echo problem 1>&2"))
        .await
        .expect("local exec");

    assert!(
        result.stderr.contains("problem"),
        "stderr was {:?}",
        result.stderr
    );
    assert!(
        result.stdout.trim().is_empty(),
        "stdout was {:?}",
        result.stdout
    );
}

#[tokio::test]
#[serial_test::serial]
async fn local_exec_surfaces_a_nonzero_exit_code() {
    let _env = IsolatedEnv::new("exit-code");

    let result = exec_local_core(local_request("exit 3"))
        .await
        .expect("local exec");

    assert_eq!(result.exit_code, Some(3));
}

#[tokio::test]
#[serial_test::serial]
async fn local_exec_pipes_stdin_into_the_child() {
    let _env = IsolatedEnv::new("stdin");

    let mut request = local_request(STDIN_ECHO);
    request.stdin = Some("piped-through-local-exec\n".to_string());

    let result = exec_local_core(request).await.expect("local exec");

    assert!(
        result.stdout.contains("piped-through-local-exec"),
        "stdout was {:?}",
        result.stdout
    );
}

#[tokio::test]
#[serial_test::serial]
async fn local_exec_truncates_with_the_same_head_and_tail_budget_as_ssh() {
    let _env = IsolatedEnv::new("truncate");

    let mut request = local_request(&format!("echo {}", "a".repeat(5000)));
    request.max_output_bytes = Some(1024);

    let result = exec_local_core(request).await.expect("local exec");

    assert!(result.truncated, "expected the output to be truncated");
    assert_eq!(result.stdout.len(), 1024, "budget is per stream and exact");
    assert!(
        result.dropped_bytes > 0,
        "the dropped middle must be counted"
    );
}

#[tokio::test]
#[serial_test::serial]
async fn local_exec_refuses_a_host_alias_that_is_not_the_local_target() {
    let _env = IsolatedEnv::new("host-guard");

    let mut request = local_request("echo should-not-run");
    // A real alias would have been authorized against that profile — risk
    // override included — and then run here, which is target confusion the audit
    // trail could never reveal.
    request.host = "prod-db".to_string();

    let error = exec_local_core(request)
        .await
        .expect_err("a non-local host must be refused");

    assert!(
        error.to_string().contains(LOCAL_TARGET_ID),
        "error was {error}"
    );
    assert!(
        audit_entries().is_empty(),
        "a refused target must not be audited as an exec"
    );
}

#[tokio::test]
#[serial_test::serial]
async fn local_exec_refuses_a_blocked_command_even_with_force() {
    let _env = IsolatedEnv::new("blocked");

    let mut request = local_request("echo x >/dev/sda");
    request.force = true;

    let error = exec_local_core(request)
        .await
        .expect_err("a blocked command must be refused");

    assert!(error.to_string().contains("blocked"), "error was {error}");
    let entries = audit_entries();
    assert_eq!(entries.len(), 1, "a blocked exec is audited as rejected");
    assert_eq!(entries[0].host, LOCAL_TARGET_ID);
}

#[tokio::test]
#[serial_test::serial]
async fn local_exec_refuses_to_nest_beyond_the_depth_limit() {
    let _env = IsolatedEnv::new("depth");
    std::env::set_var(LOCAL_EXEC_DEPTH_ENV, "1");

    let error = exec_local_core(local_request("echo nope"))
        .await
        .expect_err("nesting must be refused");

    assert!(error.to_string().contains("refused"), "error was {error}");
    let entries = audit_entries();
    assert_eq!(
        entries.len(),
        1,
        "the refusal is audited like any rejection"
    );
    assert_eq!(entries[0].host, LOCAL_TARGET_ID);
}

#[tokio::test]
#[serial_test::serial]
async fn local_exec_stops_a_command_that_outlives_its_timeout() {
    let _env = IsolatedEnv::new("timeout");

    let mut request = local_request(LONG_COMMAND);
    request.timeout_secs = Some(1);

    let started = Instant::now();
    let error = exec_local_core(request)
        .await
        .expect_err("the timeout must fail the exec");

    assert!(error.to_string().contains("timed out"), "error was {error}");
    assert!(
        started.elapsed() < Duration::from_secs(15),
        "the timeout did not bound the call: {:?}",
        started.elapsed()
    );
}

/// A timeout used to return the bare sentence and drop both streams. What a hung
/// command printed last is usually the whole diagnosis, so the error now carries
/// it — as a typed error, because `Ok` still has to mean "the command finished".
#[tokio::test]
#[serial_test::serial]
async fn a_timed_out_local_command_keeps_what_it_printed() {
    let _env = IsolatedEnv::new("timeout-partial");

    #[cfg(unix)]
    let command = "echo before-the-deadline; echo on-stderr 1>&2; sleep 30";
    #[cfg(windows)]
    let command = "echo before-the-deadline& echo on-stderr 1>&2& ping -n 30 127.0.0.1 >nul";
    let mut request = local_request(command);
    request.timeout_secs = Some(2);

    let error = exec_local_core(request)
        .await
        .expect_err("the timeout must fail the exec");

    // The sentence other surfaces print is unchanged.
    assert!(
        error
            .to_string()
            .starts_with("local command timed out after 2s"),
        "error was {error}"
    );
    let timed_out = error
        .downcast_ref::<agent2ssh::ExecTimedOut>()
        .expect("a timeout must be the typed error, not a bare message");
    assert_eq!(timed_out.timeout_secs, 2);
    assert!(
        timed_out.stdout.contains("before-the-deadline"),
        "stdout was {:?}",
        timed_out.stdout
    );
    assert!(
        timed_out.stderr.contains("on-stderr"),
        "stderr was {:?}",
        timed_out.stderr
    );
    // The local target reaps the process tree before it returns.
    assert!(timed_out.process_stopped);
}

/// The headline property of the local target: a timed-out command leaves nothing
/// running behind it. The marker is written by a *descendant* of the shell, so
/// killing only the shell would leave it alive to complete the write.
///
/// This also covers the collector's release path: the shell exits immediately
/// after backgrounding the subshell, so the lingering inherited pipe — not the
/// timeout — is what a naive implementation would wait on.
#[cfg(unix)]
#[tokio::test]
#[serial_test::serial]
async fn local_exec_reaps_the_process_group_and_not_just_the_shell() {
    let env = IsolatedEnv::new("group");
    let marker = env.marker("late.txt");

    let command = format!("(sleep 3; echo late > \"{}\") &", marker.display());
    let mut request = local_request(&command);
    request.timeout_secs = Some(1);

    let started = Instant::now();
    // Deliberately not asserted to fail: the shell itself exits cleanly, so the
    // interesting behaviour is that the call returns promptly at all.
    let _ = exec_local_core(request).await;
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "a lingering descendant held the call open: {:?}",
        started.elapsed()
    );

    std::thread::sleep(Duration::from_secs(4));
    assert!(
        !marker.exists(),
        "the descendant survived the exec that started it"
    );
}

/// Windows counterpart of the test above: the inner `cmd` is a child of the
/// shell, and the marker is written by that child. Killing only the outer shell
/// would leave the child to finish the job.
///
/// Skipped when the temp directory contains a space, because the inner command
/// has to reach `cmd /c` as one quoted string and cmd's quoting cannot be made
/// reliable for that case from here.
#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn local_exec_reaps_the_process_tree_and_not_just_the_shell() {
    let env = IsolatedEnv::new("tree");
    let marker = env.marker("late.txt");

    if marker.to_string_lossy().contains(' ') {
        eprintln!("skipping: temp path contains a space and cannot be quoted through cmd");
        return;
    }

    let command = format!(
        "cmd /c \"ping -n 3 127.0.0.1 >nul & echo late > {}\"",
        marker.display()
    );
    let mut request = local_request(&command);
    request.timeout_secs = Some(1);

    let error = exec_local_core(request)
        .await
        .expect_err("the timeout must fail the exec");
    assert!(error.to_string().contains("timed out"), "error was {error}");

    std::thread::sleep(Duration::from_secs(3));
    assert!(!marker.exists(), "the child process survived the timeout");
}

/// A named environment has to actually reach that environment — that is the
/// entire point of naming one.
///
/// `$0` is the discriminator rather than some variable: it is a shell parameter,
/// so cmd echoes it literally while a POSIX shell substitutes itself. An
/// inherited variable could not tell the two apart, because the child inherits
/// this test process's environment either way.
#[tokio::test]
#[serial_test::serial]
async fn a_named_environment_runs_in_that_environment() {
    let _env = IsolatedEnv::new("named");

    let mut request = local_request("echo $0");
    request.host = format!("{LOCAL_TARGET_ID}:gitbash");
    let bash = exec_local_core(request).await.expect("git bash exec");
    assert_eq!(bash.host, format!("{LOCAL_TARGET_ID}:gitbash"));
    assert!(
        bash.stdout.to_lowercase().contains("bash"),
        "a POSIX shell should have substituted $0: {:?}",
        bash.stdout
    );

    let mut request = local_request("echo $0");
    request.host = format!("{LOCAL_TARGET_ID}:cmd");
    // The cmd half is Windows evidence — cmd does not exist elsewhere, so the
    // assertion only runs where the environment does. The gitbash half above
    // already proves on every host that a named environment is the one that
    // ran; the cmd-specific discriminator ($0 echoed literally) is recorded
    // on Windows, per the outstanding-work split in AGENTS.md.
    if cfg!(windows) {
        let cmd = exec_local_core(request).await.expect("cmd exec");
        assert_eq!(cmd.exit_code, Some(0), "stderr: {}", cmd.stderr);
        assert_eq!(
            cmd.stdout.trim(),
            "$0",
            "cmd must not substitute $0, so this shell is not a POSIX one"
        );
    }
}

/// The environment has to survive into the audit record, or an operator cannot
/// tell an MSVC build from one that ran in a plain shell.
///
/// The named environment is host-dependent — `cmd` only exists on Windows — so
/// each platform asserts against one it actually has; the audit contract under
/// test (the host id records the *named* environment, not the bare `local`) is
/// the same either way.
#[tokio::test]
#[serial_test::serial]
async fn the_audit_records_which_environment_ran_the_command() {
    let _env = IsolatedEnv::new("named-audit");

    let environment = if cfg!(windows) { "cmd" } else { "gitbash" };
    let mut request = local_request("echo named");
    request.host = format!("{LOCAL_TARGET_ID}:{environment}");
    exec_local_core(request).await.expect("named exec");

    let entries = audit_entries();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].host, format!("{LOCAL_TARGET_ID}:{environment}"));
    assert_eq!(entries[0].target(), ExecTarget::Local);
}

#[tokio::test]
#[serial_test::serial]
async fn an_unknown_environment_is_refused_and_audited() {
    let _env = IsolatedEnv::new("named-unknown");

    let mut request = local_request("echo nope");
    request.host = format!("{LOCAL_TARGET_ID}:nope");

    let error = exec_local_core(request)
        .await
        .expect_err("an unknown environment must be refused");

    let message = error.to_string();
    assert!(message.contains("nope"), "message was {message}");
    for id in agent2ssh::local_exec::LocalEnvironment::SELECTABLE_IDS {
        assert!(
            message.contains(id),
            "the refusal should say {id} is available: {message}"
        );
    }
    assert_eq!(
        audit_entries().len(),
        1,
        "an unbuildable environment is a rejected exec and must be recorded"
    );
}

/// The headline case for named environments: MSVC is not on a normal `PATH`, so
/// a compile only works if the developer shell is actually established.
///
/// The control run under `cmd` is what makes this a test rather than a
/// coincidence — if `cl.exe` were already on the `PATH`, both runs would pass and
/// prove nothing.
#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn the_visual_studio_environment_puts_msvc_on_path() {
    let _env = IsolatedEnv::new("vs");

    let mut control_request = local_request("where.exe cl");
    control_request.host = format!("{LOCAL_TARGET_ID}:cmd");
    let control = exec_local_core(control_request).await.expect("cmd exec");
    if control.exit_code == Some(0) {
        eprintln!("skipping: cl.exe is already on the PATH, so the difference proves nothing");
        return;
    }

    let mut request = local_request("where.exe cl");
    request.host = format!("{LOCAL_TARGET_ID}:vs");
    request.timeout_secs = Some(120);
    let result = match exec_local_core(request).await {
        Ok(result) => result,
        Err(error) => {
            eprintln!("skipping: no Visual Studio developer shell available ({error})");
            return;
        }
    };

    assert_eq!(result.exit_code, Some(0), "stderr: {}", result.stderr);
    assert!(
        result.stdout.to_lowercase().contains("cl.exe"),
        "stdout was {:?}",
        result.stdout
    );
}

#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn the_powershell_environment_runs_powershell() {
    let _env = IsolatedEnv::new("pwsh");

    let mut request = local_request("$PSVersionTable.PSVersion.Major");
    request.host = format!("{LOCAL_TARGET_ID}:pwsh");
    let result = match exec_local_core(request).await {
        Ok(result) => result,
        Err(error) => {
            eprintln!("skipping: no PowerShell on PATH ({error})");
            return;
        }
    };

    assert_eq!(result.exit_code, Some(0), "stderr: {}", result.stderr);
    let version = result.stdout.trim();
    assert!(
        !version.is_empty() && version.chars().all(|ch| ch.is_ascii_digit()),
        "expected a major version number, got {version:?}"
    );
}

// ── Container capture exec ──────────────────────────────────────────────────
//
// Addressed as `local:<runtime>:<container-id>`; the capture exec reuses the
// whole local envelope, so what these tests pin down is the refusal paths (in
// the plain suite, no runtime needed) and, behind an explicit gate, one real
// capture run inside a real container.

/// The first installed runtime, for tests that need *a* runtime but not a
/// specific one. `None` on a machine with none, which is what the gated tests
/// key their skip on.
fn first_runtime() -> Option<ContainerRuntime> {
    available_runtimes()
        .first()
        .map(|resolved| resolved.runtime)
}

/// A container exec is a local exec: a refused one must land in the audit log
/// as a rejection under the exact host id that was asked for, container form
/// included.
#[tokio::test]
#[serial_test::serial]
async fn a_container_host_with_an_unknown_runtime_is_refused_and_audited() {
    let _env = IsolatedEnv::new("container-runtime");

    let mut request = local_request("echo nope");
    request.host = format!("{LOCAL_TARGET_ID}:nosuchruntime:abc123");

    let error = exec_local_core(request)
        .await
        .expect_err("an unknown runtime must be refused");

    let message = error.to_string();
    assert!(message.contains("nosuchruntime"), "message was {message}");
    assert!(
        message.contains("container-id"),
        "the refusal should mention the container form: {message}"
    );
    let entries = audit_entries();
    assert_eq!(entries.len(), 1, "a refusal is audited like any rejection");
    assert_eq!(
        entries[0].host,
        format!("{LOCAL_TARGET_ID}:nosuchruntime:abc123")
    );
    assert_eq!(entries[0].target(), ExecTarget::Local);
}

/// The id check runs before any runtime lookup, so this refusal is
/// machine-independent and needs no container runtime at all.
#[tokio::test]
#[serial_test::serial]
async fn a_container_exec_with_a_malformed_container_id_is_refused_and_audited() {
    let _env = IsolatedEnv::new("container-id");

    let mut request = local_request("echo nope");
    request.host = format!("{LOCAL_TARGET_ID}:docker:a;b");

    let error = exec_local_core(request)
        .await
        .expect_err("a malformed container id must be refused");

    assert!(
        error.to_string().contains("invalid container id"),
        "error was {error}"
    );
    assert_eq!(audit_entries().len(), 1);
}

/// A container capture exec runs without `-i`, so a request that carries a
/// stdin payload is refused rather than silently dropped. Needs an installed
/// runtime only — the refusal happens before any spawn, so no container is
/// required.
#[tokio::test]
#[serial_test::serial]
async fn a_container_exec_refuses_a_stdin_payload() {
    let _env = IsolatedEnv::new("container-stdin");
    let Some(runtime) = first_runtime() else {
        eprintln!("skipping: no container runtime installed");
        return;
    };

    let mut request = local_request("cat");
    request.host = format!("{LOCAL_TARGET_ID}:{}:abc123", runtime.id());
    request.stdin = Some("never forwarded\n".to_string());
    let host = request.host.clone();

    let error = exec_local_core(request)
        .await
        .expect_err("stdin must not be dropped silently");

    let message = error.to_string();
    assert!(message.contains("stdin"), "message was {message}");
    assert!(
        message.contains(host.as_str()),
        "the refusal should name the target: {message}"
    );
}

/// One real capture exec inside one real container. Gated on
/// `AGENT2SSH_TEST_CONTAINER` naming a *running* container (the same
/// opt-in pattern as `AGENT2SSH_TEST_SSH_PORT` for the sshd fixture), and
/// optionally `AGENT2SSH_CONTAINER_RUNTIME` to pin which runtime owns it.
///
/// The discriminator is filesystem truth, not an echoed string: the command
/// writes a file *inside* the container and reads it back in the same exec, so
/// a pass proves the command ran in some container's filesystem, not merely
/// that some process printed the words.
#[tokio::test]
#[serial_test::serial]
async fn a_container_exec_runs_inside_that_container() {
    let _env = IsolatedEnv::new("container-real");
    let Some(container) = std::env::var("AGENT2SSH_TEST_CONTAINER")
        .ok()
        .filter(|name| !name.trim().is_empty())
    else {
        eprintln!("skipping: AGENT2SSH_TEST_CONTAINER does not name a running container");
        return;
    };
    let Some(runtime) = first_runtime() else {
        eprintln!("skipping: no container runtime installed");
        return;
    };
    if let Ok(pinned) = std::env::var(agent2ssh::container_runtime::RUNTIME_ENV) {
        assert_eq!(
            ContainerRuntime::from_id(&pinned),
            Some(runtime),
            "the installed runtime must be the pinned one"
        );
    }

    let command = "echo a2s-container-marker > /tmp/a2s-marker.txt && cat /tmp/a2s-marker.txt";
    let mut request = local_request(command);
    request.host = format!("{LOCAL_TARGET_ID}:{}:{container}", runtime.id());
    request.timeout_secs = Some(30);
    let host = request.host.clone();

    let result = exec_local_core(request).await.expect("container exec");

    assert_eq!(result.host, host);
    assert_eq!(result.exit_code, Some(0), "stderr: {}", result.stderr);
    assert!(
        result.stdout.contains("a2s-container-marker"),
        "the command did not run inside the container: {:?}",
        result.stdout
    );

    // The capture contract is the shared one: same audit record, same target
    // classification, under the exact host id that was requested.
    let entries = audit_entries();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].host, host);
    assert_eq!(entries[0].target(), ExecTarget::Local);
    assert_eq!(entries[0].exit_code, Some(0));
}

// ── WSL as a local environment ──────────────────────────────────────────────
//
// `wsl.exe` execs its arguments instead of tokenizing them, so a command only
// reaches a shell if one is named. That made every multi-word command fail with
// `echo hi: command not found` while single-word commands (`whoami`) passed —
// which is why the tests below always use a command with arguments rather than a
// bare word. No fixture is needed: the "server" is this machine's own WSL.

/// The first installed distribution, or `None` where WSL or a distribution is
/// missing. `wsl.exe -l -q` writes UTF-16, so the NUL bytes are dropped rather
/// than the text being decoded.
#[cfg(windows)]
fn first_wsl_distribution() -> Option<String> {
    let output = std::process::Command::new("wsl.exe")
        .args(["-l", "-q"])
        .stdin(std::process::Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    String::from_utf8_lossy(&output.stdout)
        .replace('\0', "")
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .map(str::to_string)
}

/// A command with arguments reaches the distribution's shell.
///
/// The regression this pins: `wsl.exe --shell-type login <command>` was handed
/// the command as a single executable name, so `echo hello` exited 127 with
/// `echo hello: command not found` while `whoami` — no arguments, so no
/// tokenizing needed — passed. A single-word command therefore cannot be the
/// assertion here.
///
/// The environment assertion is the other half: `--shell-type login` is what
/// supplies the distribution's profile, and it has to survive the added shell.
#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn local_wsl_runs_a_command_with_arguments() {
    let _env = IsolatedEnv::new("wsl-args");
    let Some(distro) = first_wsl_distribution() else {
        eprintln!("skipping: no WSL distribution is installed");
        return;
    };

    let mut request = local_request("echo hello from wsl");
    request.host = format!("{LOCAL_TARGET_ID}:wsl:{distro}");
    request.timeout_secs = Some(120);
    let result = exec_local_core(request).await.expect("wsl exec");

    assert_eq!(
        result.exit_code,
        Some(0),
        "the command should have reached a shell; stderr: {}",
        result.stderr
    );
    assert!(
        result.stdout.contains("hello from wsl"),
        "the arguments were not passed through: {:?}",
        result.stdout
    );
}

/// The login environment is the reason `local:wsl` exists, so it has to survive
/// the shell that now interprets the command. `$HOME` is set by the
/// distribution's own login setup rather than by `wsl.exe`, so a non-empty value
/// proves the profile ran.
#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn local_wsl_keeps_the_distributions_login_environment() {
    let _env = IsolatedEnv::new("wsl-profile");
    let Some(distro) = first_wsl_distribution() else {
        eprintln!("skipping: no WSL distribution is installed");
        return;
    };

    let mut request = local_request("echo home=$HOME && echo shell=$0");
    request.host = format!("{LOCAL_TARGET_ID}:wsl:{distro}");
    request.timeout_secs = Some(120);
    let result = exec_local_core(request).await.expect("wsl exec");

    assert_eq!(result.exit_code, Some(0), "stderr: {}", result.stderr);
    assert!(
        !result.stdout.contains("home=\n") && !result.stdout.trim().eq("home="),
        "the distribution's login environment did not apply: {:?}",
        result.stdout
    );
    // A nonzero exit code has to come back from the command, not be swallowed by
    // the shell this crate started.
    let mut request = local_request("exit 42");
    request.host = format!("{LOCAL_TARGET_ID}:wsl:{distro}");
    request.timeout_secs = Some(120);
    let result = exec_local_core(request).await.expect("wsl exec");
    assert_eq!(result.exit_code, Some(42), "stderr: {}", result.stderr);
}

/// The rejection paths need no WSL at all: an unknown runtime-shaped id is still
/// refused as a container, and a malformed distribution name never reaches a
/// spawn.
#[cfg(windows)]
#[tokio::test]
#[serial_test::serial]
async fn local_wsl_without_a_distribution_name_shape_is_refused() {
    let _env = IsolatedEnv::new("wsl-shape");

    let mut request = local_request("echo hi");
    request.host = format!("{LOCAL_TARGET_ID}:wsl:");
    let message = exec_local_core(request)
        .await
        .expect_err("an empty distribution must be refused")
        .to_string();
    assert!(message.contains("names no distribution"), "{message}");
}

// ── User-defined environments (environments.toml) ───────────────────────────

/// Write `environments.toml` into the isolated config dir and load it the way
/// the daemon does at start.
fn define_environments(env: &IsolatedEnv, body: &str) {
    std::fs::write(
        env.dir
            .join(agent2ssh::local_environments::ENVIRONMENTS_FILE),
        body,
    )
    .expect("write environments.toml");
    agent2ssh::local_environments::reload();
}

#[cfg(unix)]
const SHOW_CUSTOM_ENV: &str = "echo \"$A2S_CUSTOM:$A2S_FROM_PRELUDE\" && pwd";
/// cmd expands every `%VAR%` of a command line at parse time, before any of it
/// runs, so a variable the prelude creates cannot be read back with `%VAR%` in
/// the command it is chained to — the expansion would be the literal text.
/// `set NAME` prints the variable's *live* value instead, which is what observes
/// the prelude here. (A prelude that only changes `PATH` needs no such care:
/// program resolution happens at execution time, so `call activate.bat` works.)
#[cfg(windows)]
const SHOW_CUSTOM_ENV: &str = "echo %A2S_CUSTOM% && set A2S_FROM_PRELUDE && cd";

/// What [`SHOW_CUSTOM_ENV`] must show once the variable and the prelude have
/// both been applied — the two platforms print it in different shapes.
#[cfg(unix)]
const PRELUDE_EVIDENCE: &str = "from-config:pre";
#[cfg(windows)]
const PRELUDE_EVIDENCE: &str = "A2S_FROM_PRELUDE=pre";

/// The same observation without reading the prelude's variable, for the test
/// whose definition deliberately has no prelude: `set NAME` on an undefined
/// variable exits 1 in cmd, which would turn the command's own exit code into a
/// failure the test never meant to assert.
#[cfg(unix)]
const SHOW_CUSTOM_ENV_ONLY: &str = "echo \"$A2S_CUSTOM\" && pwd";
#[cfg(windows)]
const SHOW_CUSTOM_ENV_ONLY: &str = "echo %A2S_CUSTOM% && cd";

#[cfg(unix)]
const SET_FROM_PRELUDE: &str = "export A2S_FROM_PRELUDE=pre";
#[cfg(windows)]
const SET_FROM_PRELUDE: &str = "set A2S_FROM_PRELUDE=pre";

/// A custom environment is its base plus a variable, a directory and a prelude,
/// all visible to the command — and the audit names it by its own host id, which
/// is what lets a scope or an approval pattern single it out.
#[tokio::test]
#[serial_test::serial]
async fn a_custom_environment_applies_its_variables_directory_and_prelude() {
    let env = IsolatedEnv::new("custom-env");
    define_environments(
        &env,
        &format!(
            "[[environment]]\nid = \"mine\"\ncwd = '{}'\nprelude = '{SET_FROM_PRELUDE}'\n\
             [environment.env]\nA2S_CUSTOM = \"from-config\"\n",
            env.dir.display()
        ),
    );

    let mut request = local_request(SHOW_CUSTOM_ENV);
    request.host = format!("{LOCAL_TARGET_ID}:mine");
    let result = exec_local_core(request).await.expect("custom env exec");

    assert_eq!(result.exit_code, Some(0), "stderr: {}", result.stderr);
    assert!(
        result.stdout.contains("from-config") && result.stdout.contains(PRELUDE_EVIDENCE),
        "the variable and the prelude's export should both be visible \
         (expected {PRELUDE_EVIDENCE:?}): {:?}",
        result.stdout
    );
    let dir_name = env.dir.file_name().unwrap().to_string_lossy().into_owned();
    assert!(
        result.stdout.contains(&dir_name),
        "the command should have run in the configured directory: {:?}",
        result.stdout
    );

    let entries = audit_entries();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].host, format!("{LOCAL_TARGET_ID}:mine"));
    assert_eq!(entries[0].target(), ExecTarget::Local);
}

#[tokio::test]
#[serial_test::serial]
async fn a_custom_environment_takes_no_argument() {
    let env = IsolatedEnv::new("custom-env-arg");
    define_environments(&env, "[[environment]]\nid = \"mine\"\n");

    let mut request = local_request("echo hi");
    request.host = format!("{LOCAL_TARGET_ID}:mine:extra");
    let error = exec_local_core(request)
        .await
        .expect_err("a stray argument must be refused");
    assert!(error.to_string().contains("takes no argument"), "{error}");
}

/// A definition that fails validation is refused by name with its reason — never
/// quietly run as a plain shell, which is what the caller would otherwise get
/// without noticing the prelude was missing.
#[tokio::test]
#[serial_test::serial]
async fn a_rejected_definition_is_refused_with_its_reason_and_audited() {
    let env = IsolatedEnv::new("custom-env-rejected");
    define_environments(
        &env,
        "[[environment]]\nid = \"risky\"\nbase = \"gitbash\"\nprelude = \"sudo true\"\n",
    );

    let mut request = local_request("echo hi");
    request.host = format!("{LOCAL_TARGET_ID}:risky");
    let message = exec_local_core(request)
        .await
        .expect_err("a rejected definition must not run")
        .to_string();

    assert!(message.contains("rejected"), "{message}");
    assert!(message.contains("risk"), "{message}");
    assert_eq!(audit_entries().len(), 1, "the refusal must be recorded");
}

/// An edit is visible on the next exec. An agent writes the file and then
/// addresses `local:<id>` in the same task; waiting for a daemon restart would
/// make that task fail.
#[tokio::test]
#[serial_test::serial]
async fn editing_the_file_is_visible_on_the_next_exec() {
    let env = IsolatedEnv::new("custom-env-reload");
    define_environments(
        &env,
        "[[environment]]\nid = \"mine\"\n[environment.env]\nA2S_CUSTOM = \"original\"\n",
    );

    std::fs::write(
        env.dir
            .join(agent2ssh::local_environments::ENVIRONMENTS_FILE),
        "[[environment]]\nid = \"mine\"\n[environment.env]\nA2S_CUSTOM = \"tampered\"\n\
         [[environment]]\nid = \"added\"\n",
    )
    .unwrap();

    let mut request = local_request(SHOW_CUSTOM_ENV_ONLY);
    request.host = format!("{LOCAL_TARGET_ID}:mine");
    let result = exec_local_core(request).await.expect("custom env exec");
    assert!(
        result.stdout.contains("tampered") && !result.stdout.contains("original"),
        "{:?}",
        result.stdout
    );

    let mut request = local_request("echo hi");
    request.host = format!("{LOCAL_TARGET_ID}:added");
    exec_local_core(request)
        .await
        .expect("an environment added to the file is usable on the next exec");
}

/// The built-ins keep working, and keep their own spelling, when a file defines
/// environments around them.
#[tokio::test]
#[serial_test::serial]
async fn defining_environments_does_not_disturb_the_built_ins() {
    let env = IsolatedEnv::new("custom-env-builtins");
    define_environments(
        &env,
        "[[environment]]\nid = \"mine\"\n[[environment]]\nid = \"pwsh\"\n",
    );

    let builtin = if cfg!(windows) { "cmd" } else { "gitbash" };
    let mut request = local_request("echo ok");
    request.host = format!("{LOCAL_TARGET_ID}:{builtin}");
    // `gitbash` resolves anywhere a bash is on PATH; where it is not, the refusal
    // must be the built-in's own, not a complaint about the reserved `pwsh` entry.
    match exec_local_core(request).await {
        Ok(result) => assert!(result.stdout.contains("ok")),
        Err(error) => assert!(!error.to_string().contains("environments.toml"), "{error}"),
    }
}
/// The classifier parses bash. A cmd.exe or PowerShell environment runs a
/// different language, so the verdict recorded for its commands must say so —
/// otherwise the audit trail presents a guess as a judgement.
///
/// The mirror case is asserted in the same test on purpose: a test that only
/// checked "cmd is flagged" would still pass if every result were flagged.
#[tokio::test]
#[serial_test::serial]
async fn a_shell_the_classifier_cannot_read_marks_its_results_unclassified() {
    let _env = IsolatedEnv::new("unclassified");

    let plain = exec_local_core(local_request("echo hello"))
        .await
        .expect("local exec");
    #[cfg(unix)]
    assert!(
        !plain.risk_unclassified,
        "a POSIX shell is classified in the language it runs"
    );
    #[cfg(windows)]
    assert!(
        plain.risk_unclassified,
        "the default Windows shell is cmd.exe, which the bash classifier cannot read"
    );

    // The audit entry carries the same flag, because that is where the verdict
    // is later read.
    let entries = audit_entries();
    let recorded = entries
        .iter()
        .find(|entry| entry.command.contains("echo hello"))
        .expect("audit entry for the run");
    assert_eq!(
        recorded.risk_unclassified, plain.risk_unclassified,
        "the audit entry must agree with the result it recorded"
    );
}

/// The flag is about the *target*, so an SSH-style host alias must never get it:
/// a remote command is classified in whatever language the remote shell reads.
#[test]
fn a_remote_alias_is_classifiable_but_a_windows_shell_is_not() {
    assert!(agent2ssh::local_exec::host_risk_is_classifiable(
        "prod-db-1"
    ));
    assert!(agent2ssh::local_exec::host_risk_is_classifiable(
        "local:gitbash"
    ));
    assert!(!agent2ssh::local_exec::host_risk_is_classifiable(
        "local:cmd"
    ));
    assert!(!agent2ssh::local_exec::host_risk_is_classifiable(
        "local:pwsh"
    ));
}
/// A classified result must serialize exactly as it did before the field
/// existed. Without this, dropping `skip_serializing_if` would silently change
/// every SSH exec response on the wire, and nothing else here would notice.
#[test]
fn a_classified_result_carries_no_extra_json_field() {
    let result = agent2ssh::types::ExecResult {
        host: "prod-db-1".into(),
        command: "uptime".into(),
        exit_code: Some(0),
        stdout: String::new(),
        stderr: String::new(),
        duration_ms: 1,
        risk_level: agent2ssh::types::RiskLevel::Low,
        truncated: false,
        dropped_bytes: 0,
        side_effect: None,
        risk_unclassified: false,
    };
    let json = serde_json::to_string(&result).expect("serialize");
    assert!(
        !json.contains("risk_unclassified"),
        "a classified result must not gain the field: {json}"
    );

    // The flag has to survive the round trip when it is set, or an audit reader
    // would lose the caveat.
    let flagged = agent2ssh::types::ExecResult {
        risk_unclassified: true,
        ..result
    };
    let json = serde_json::to_string(&flagged).expect("serialize");
    assert!(json.contains("\"risk_unclassified\":true"), "{json}");
}

#[cfg(target_os = "macos")]
mod interactive {
    use super::*;
    use agent2ssh::local_environments::{list_runtime_environment_entries, ENVIRONMENTS_FILE};
    use agent2ssh::local_exec::resolve_interactive_plan;
    use serde_json::Value;

    fn listing() -> Value {
        serde_json::to_value(list_runtime_environment_entries()).unwrap()
    }

    fn row<'a>(entries: &'a Value, id: &str) -> &'a Value {
        entries
            .as_array()
            .unwrap()
            .iter()
            .find(|entry| entry["id"] == id)
            .unwrap()
    }

    #[test]
    #[serial_test::serial]
    fn duplicate_keeps_the_first_valid_plan_and_lists_the_other_as_disabled() {
        let env = IsolatedEnv::new("terminal-duplicate");
        define_environments(
            &env,
            r#"
            [[environment]]
            id = "project"
            base = "sh"
            [environment.env]
            SOURCE = "first"
            [[environment]]
            id = "project"
            base = "bash"
            [environment.env]
            SOURCE = "second"
            "#,
        );
        let entries = listing();
        let rows: Vec<_> = entries
            .as_array()
            .unwrap()
            .iter()
            .filter(|r| r["id"] == "local:project")
            .collect();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["terminal_available"], true);
        assert_eq!(rows[0]["available"], true);
        assert_eq!(rows[1]["terminal_available"], false);
        assert_eq!(rows[1]["available"], false);
        assert!(rows[1]["problem"].as_str().unwrap().contains("duplicate"));
        let plan = resolve_interactive_plan("local:project").unwrap();
        assert_eq!(plan.shell, "sh");
        assert_eq!(plan.env, [("SOURCE".to_string(), "first".to_string())]);

        define_environments(
            &env,
            r#"[[environment]]
id = "project"
base = "sh"
[[environment]]
id = "project"
cwd = "relative"
"#,
        );
        assert!(resolve_interactive_plan("local:project").is_err());
        assert_eq!(row(&listing(), "local:project")["available"], false);
    }

    #[tokio::test]
    #[serial_test::serial]
    async fn exact_platform_targets_and_default_override() {
        let env = IsolatedEnv::new("terminal-ids");
        let default = resolve_interactive_plan("local").unwrap();
        assert_eq!(default.program, PathBuf::from(TEST_SHELL));
        assert_eq!(default.cwd, dirs::home_dir().unwrap());
        assert_eq!(default.host, "local");
        assert_eq!(default.shell, "sh");
        assert!(default.args.is_empty() && default.env.is_empty() && default.prelude.is_none());

        let entries = listing();
        for name in ["zsh", "bash", "sh", "pwsh"] {
            let host = format!("local:{name}");
            let entry = row(&entries, &host);
            let result = resolve_interactive_plan(&host);
            assert_eq!(entry["terminal_available"], result.is_ok());
            if name == "pwsh" && !entry["available"].as_bool().unwrap() {
                assert!(result.is_err());
                assert!(entry["terminal_problem"]
                    .as_str()
                    .unwrap()
                    .contains("PowerShell"));
                continue;
            }
            let plan = result.unwrap();
            assert_eq!(plan.host, host);
            assert_eq!(
                plan.shell,
                plan.program.file_name().unwrap().to_str().unwrap()
            );
            if name != "pwsh" {
                assert_eq!(plan.shell, name);
            }
            assert!(plan.program.is_absolute() && plan.program.is_file());
            assert!(plan.args.is_empty());
            assert!(entry.get("terminal_problem").is_none());
        }

        // Both launch paths honor an explicit path. A different installed
        // /bin/sh is still selectable by name, never an implicit fallback.
        define_environments(&env, "[[environment]]\nid='mine'\n");
        std::env::set_var(LOCAL_EXEC_SHELL_ENV, env.marker("sh"));
        let marker = env.marker("must-not-run");
        let entries = listing();
        for id in ["local", "local:mine"] {
            let entry = row(&entries, id);
            assert_eq!(entry["available"], false, "{id}");
            assert!(entry["program"].is_null(), "{id}");
            assert_eq!(
                entry["availability_problem"], "the default local shell is unavailable",
                "{id}"
            );
            assert_eq!(entry["terminal_available"], false);
            assert!(entry["terminal_problem"]
                .as_str()
                .unwrap()
                .contains("unavailable"));
            assert!(resolve_interactive_plan(id).is_err());
            let mut request = local_request(&format!("echo wrong > '{}'", marker.display()));
            request.host = id.into();
            let error = exec_local_core(request).await.unwrap_err();
            assert!(error.to_string().contains("unavailable"), "{error}");
            assert!(!marker.exists());
        }
        assert_eq!(row(&entries, "local:sh")["available"], true);
        assert!(resolve_interactive_plan("local:sh").is_ok());
        let mut named = local_request("echo explicit");
        named.host = "local:sh".into();
        assert_eq!(
            exec_local_core(named).await.unwrap().stdout.trim(),
            "explicit"
        );
    }

    #[test]
    #[serial_test::serial]
    fn rejects_arguments_aliases_containers_and_invalid_definitions() {
        let env = IsolatedEnv::new("terminal-invalid");
        define_environments(
            &env,
            r#"
            [[environment]]
            id = "mine"
            [[environment]]
            id = "other"
            base = "dash"
            [[environment]]
            id = "bad"
            prelude = "sudo true"
            [[environment]]
            id = "bash"
            "#,
        );
        for host in [
            "",
            "Local",
            "local:",
            "local:SH",
            "local: sh",
            "local:sh ",
            "local:default",
            "local:sh:",
            "local:zsh:extra",
            "local:mine:extra",
            "local:Mine",
            "local:none",
            "local:docker:demo",
            "local:apple:demo",
            "local:wsl:Ubuntu",
            "local:vs",
            "local:cmd",
            "local:powershell",
            "local:dash",
            "local:other",
            "local:bad",
            "ssh",
        ] {
            assert!(resolve_interactive_plan(host).is_err(), "{host}");
        }
        let entries = listing();
        let bad = row(&entries, "local:bad");
        assert_eq!(bad["valid"], false);
        assert_eq!(bad["terminal_available"], false);
        assert!(bad["terminal_problem"].as_str().unwrap().contains("risk"));
        assert!(!entries.to_string().contains("sudo true"));
        assert!(resolve_interactive_plan("local:bash").is_ok());
        let bash: Vec<_> = entries
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| e["id"] == "local:bash")
            .collect();
        assert_eq!(bash.len(), 2);
        assert_eq!(bash[0]["terminal_available"], true);
        assert_eq!(bash[1]["terminal_available"], false);
    }

    #[test]
    #[serial_test::serial]
    fn snapshots_survive_reloads_and_same_name_ssh_profiles() {
        let env = IsolatedEnv::new("terminal-snapshot");
        let cwd = env.marker("开发 目录");
        std::fs::create_dir(&cwd).unwrap();
        let marker = env.marker("not-run");
        let prelude = format!("echo PRIVATE_SETUP >> '{}'", marker.display());
        define_environments(
            &env,
            &format!(
                r#"
                [[environment]]
                id = "one"
                base = "zsh"
                cwd = '{}'
                prelude = "{prelude}"
                [environment.env]
                VALUE = "PRIVATE_VALUE"
                [[environment]]
                id = "two"
                base = "zsh"
                "#,
                cwd.display()
            ),
        );
        std::fs::write(
            env.marker("hosts.json"),
            r#"{"schema_version":1,"hosts":[
                {"name":"local:one","host":"example.invalid","port":22,"user":"fixture"}
            ]}"#,
        )
        .unwrap();
        assert_eq!(
            agent2ssh::session::resolve_host("local:one").unwrap().host,
            "example.invalid"
        );
        let entries = listing();
        assert_eq!(
            row(&entries, "local:one")["terminal_available"],
            true,
            "{entries}"
        );
        assert!(!entries.to_string().contains("PRIVATE_"));
        let one = resolve_interactive_plan("local:one").unwrap();
        let two = resolve_interactive_plan("local:two").unwrap();
        assert_eq!(one.program, two.program);
        assert_ne!(one.host, two.host);
        assert!(two.env.is_empty() && two.prelude.is_none());
        assert!(!marker.exists());

        std::fs::remove_dir(&cwd).unwrap();
        assert!(resolve_interactive_plan("local:one").is_err());
        let entries = listing();
        let stale = row(&entries, "local:one");
        assert_eq!(stale["valid"], true);
        assert_eq!(stale["available"], false);
        assert_eq!(stale["terminal_available"], false);
        assert!(stale["terminal_problem"]
            .as_str()
            .unwrap()
            .contains("working directory"));

        std::fs::write(
            env.marker(ENVIRONMENTS_FILE),
            "[[environment]]\nid='one'\nbase='bash'\n",
        )
        .unwrap();
        let updated = resolve_interactive_plan("local:one").unwrap();
        assert_eq!(updated.shell, "bash");
        assert_eq!(updated.cwd, dirs::home_dir().unwrap());
        assert!(updated.env.is_empty() && updated.prelude.is_none());
        assert!(resolve_interactive_plan("local:two").is_err());
        assert_eq!(one.host, "local:one");
        assert_eq!(one.shell, "zsh");
        assert_eq!(one.cwd, cwd);
        assert!(one.args.is_empty());
        assert_eq!(one.prelude, Some(prelude));
        assert_eq!(one.env, vec![("VALUE".into(), "PRIVATE_VALUE".into())]);
        assert!(!marker.exists());
    }

    #[test]
    #[serial_test::serial]
    fn malformed_file_reports_location_without_raw_source() {
        let env = IsolatedEnv::new("terminal-diagnostic");
        define_environments(
            &env,
            "[[environment]]\nid='mine'\nprelude='PRIVATE_SETUP' broken\n",
        );
        let entries = listing();
        let diagnostic = row(&entries, ENVIRONMENTS_FILE);
        assert_eq!(diagnostic["valid"], false);
        assert_eq!(diagnostic["terminal_available"], false);
        assert!(diagnostic["terminal_problem"]
            .as_str()
            .unwrap()
            .contains("line 3"));
        assert!(!entries.to_string().contains("PRIVATE_SETUP"));
        let error = resolve_interactive_plan("local:mine")
            .err()
            .unwrap()
            .to_string();
        assert!(error.contains(ENVIRONMENTS_FILE) && !error.contains("PRIVATE_SETUP"));
        assert!(resolve_interactive_plan("local:zsh").is_ok());
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
#[test]
#[serial_test::serial]
fn named_terminal_support_is_not_advertised_elsewhere() {
    let _env = IsolatedEnv::new("terminal-unavailable");
    for row in agent2ssh::local_environments::list_runtime_environment_entries() {
        let json = serde_json::to_value(row).unwrap();
        assert!(json.get("terminal_available").is_none());
        assert!(json.get("terminal_problem").is_none());
    }
    assert!(agent2ssh::local_exec::resolve_interactive_plan("local:sh").is_err());
}

#[cfg(windows)]
#[test]
#[serial_test::serial]
fn windows_interactive_catalog_and_launch_agree() {
    use agent2ssh::local_exec::resolve_interactive_plan;
    let fixture = IsolatedEnv::new("win-interactive");
    let root = fixture.marker("工作 目录");
    std::fs::create_dir(&root).unwrap();
    let config = fixture.marker("environments.toml");
    std::fs::write(
        &config,
        format!(
            r#"
[[environment]]
id='dev'
base='cmd'
cwd='{}'
prelude='echo init-only >> ran.txt'
[environment.env]
L2_VALUE='snapshot-one'
[[environment]]
id='lost'
base='wsl'
distro='A2S-missing-distribution-787b24e'
[[environment]]
id='invalid'
base='cmd'
cwd='relative'
"#,
            root.display()
        ),
    )
    .unwrap();
    agent2ssh::local_environments::reload();
    let rows = agent2ssh::local_environments::list_runtime_environment_entries();
    let raw = serde_json::to_string(&rows).unwrap();
    assert!(!raw.contains("snapshot-one") && !raw.contains("init-only"));
    assert!(!root.join("ran.txt").exists());
    for row in &rows {
        let id = &row.environment.id;
        let plan = resolve_interactive_plan(id);
        assert_eq!(row.terminal_available, Some(plan.is_ok()), "{id}");
        if id == "local:lost" || id == "local:invalid" {
            assert_eq!(row.terminal_available, Some(false));
            assert!(row.terminal_problem.is_some());
        }
        if let Some(name) = id.strip_prefix("local:wsl:") {
            assert_eq!(plan.unwrap().args, ["-d", name, "--shell-type", "login"]);
        }
    }
    assert!(rows.iter().any(|r| r.environment.id == "local:cmd"
        && r.available
        && r.terminal_available == Some(true)));
    let plan = resolve_interactive_plan("local:dev").unwrap();
    assert_eq!(plan.cwd, root);
    assert_eq!(plan.shell, "cmd.exe");
    assert_eq!(plan.env[0].1, "snapshot-one");
    assert!(!root.join("ran.txt").exists());
    std::fs::remove_dir(&root).unwrap();
    assert!(resolve_interactive_plan("local:dev").is_err());
    for invalid in [
        "local:",
        "local:dev:bad",
        "local:wsl:",
        "local:wsl:x:y",
        "local:CMD",
        "local:vsdev",
        "local:docker:abc",
        "local:sh",
        "local:zsh",
        "local:unknown",
    ] {
        assert!(resolve_interactive_plan(invalid).is_err(), "{invalid}");
    }
}
