//! Open a discovered container target in the user's own terminal.
//!
//! Discovery hands the UI a ready-made argv (`exec_binary` + `exec_args`, e.g.
//! `docker exec -it abc123 /bin/sh`). Running it inside the desktop process
//! would be useless — a GUI app has no console for an interactive shell — so the
//! window is handed to the platform's terminal instead.
//!
//! ## Why this validates before it spawns
//!
//! The argv arrives from a client — the daemon route used by the native
//! clients, or the CLI — and that caller is the least trusted link in the
//! chain: a client bug must not be able to turn this command into "run any
//! binary with any arguments". So the argv is checked against what discovery
//! itself can produce:
//!
//! 1. the binary must be one *this process* resolved (a known container runtime
//!    or kubectl) — not an arbitrary path the caller picked;
//! 2. every argument must be a single safe token. Container ids, names,
//!    namespaces and flags all live in `[A-Za-z0-9._:/@=-]`, which is what
//!    Docker itself restricts container names to, so the rule costs no real
//!    target while making shell metacharacters unrepresentable.
//!
//! What is left is that a caller could ask for a *different* container than the
//! one discovery found. That is the same authority the feature grants by design
//! (the exec argv is shown to the user as a copyable command), so it is not a
//! further escalation.
//!
//! ## Per-platform launch
//!
//! * **Windows** — `cmd /C start "Agent2SSH" <argv>`. `start` needs a window
//!   title before the command, otherwise a quoted first argument is consumed as
//!   the title.
//! * **macOS** — a `0700` `.command` script in the temp dir, opened with
//!   `open -a Terminal`. Terminal.app runs a document, not an argv, so the
//!   command has to exist as a file; the script `exec`s the argv and is deleted
//!   once Terminal has read it.
//! * **Linux** — the first terminal emulator found, each with its own
//!   "run this argv" convention.

use std::path::{Path, PathBuf};

#[cfg(target_os = "macos")]
use std::io::Write;

use crate::container_discovery::{ContainerDiscoveryTarget, ContainerPlatform};
use crate::container_runtime;
use crate::path_resolver::resolve_executable_in;

/// Longest accepted single argument. Container ids, names and namespaces are far
/// shorter; the cap only bounds the damage of a malformed caller.
const MAX_ARG_LEN: usize = 256;

/// Most arguments a target argv may carry. The longest shape this app builds is
/// the Kubernetes one (11 entries).
const MAX_ARGS: usize = 16;

/// Terminal emulators to try on Linux, with the flag that means "run this argv".
///
/// Only the Linux path reads this table, so unlike the argv builders below it is
/// not compiled under `test` — there the two conventions are asserted directly.
#[cfg(all(unix, not(target_os = "macos")))]
const LINUX_EMULATORS: [(&str, LinuxEmulatorArg); 4] = [
    ("x-terminal-emulator", LinuxEmulatorArg::DashE),
    ("gnome-terminal", LinuxEmulatorArg::DoubleDash),
    ("konsole", LinuxEmulatorArg::DashE),
    ("xterm", LinuxEmulatorArg::DashE),
];

#[cfg(any(all(unix, not(target_os = "macos")), test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LinuxEmulatorArg {
    DashE,
    DoubleDash,
}

/// Is this a single safe argv token?
///
/// Deliberately narrower than "anything without a space": no quoting style has
/// to be trusted anywhere in this module if metacharacters cannot get in, and
/// the allowed set covers every character Docker, wslc and Apple allow in the
/// container names, ids, namespaces and flags that appear in a target argv.
fn is_safe_token(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= MAX_ARG_LEN
        && value.chars().all(|c| {
            c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.' | ':' | '/' | '@' | '=')
        })
}

/// The binaries this process is willing to launch: every installed container
/// runtime plus kubectl, each as the absolute path it resolved to.
fn launchable_binaries() -> Vec<PathBuf> {
    let mut binaries: Vec<PathBuf> = container_runtime::available()
        .into_iter()
        .map(|resolved| resolved.binary)
        .collect();
    if let Some(kubectl) = resolve_executable_in("kubectl") {
        binaries.push(kubectl);
    }
    binaries
}

fn normalize_path(path: &str) -> String {
    let unified = path.replace('\\', "/");
    if cfg!(windows) {
        unified.to_ascii_lowercase()
    } else {
        unified
    }
}

/// Validate the argv the frontend asked to launch.
///
/// Returns the resolved binary to spawn with, so the caller cannot accidentally
/// spawn a different (unvalidated) string than the one that was checked.
pub fn validate_target(exec_binary: &str, exec_args: &[String]) -> Result<PathBuf, String> {
    if exec_binary.trim().is_empty() {
        return Err("no exec binary was given for this target".into());
    }
    let matched = launchable_binaries()
        .into_iter()
        .find(|candidate| normalize_path(&candidate.display().to_string()) == normalize_path(exec_binary))
        .ok_or_else(|| {
            format!(
                "{exec_binary} is not a container runtime or kubectl installed on this host, so it will not be launched"
            )
        })?;

    if exec_args.is_empty() {
        return Err("the target has no exec arguments".into());
    }
    if exec_args.len() > MAX_ARGS {
        return Err(format!(
            "the target has {} exec arguments, more than the {MAX_ARGS} this command accepts",
            exec_args.len()
        ));
    }
    for arg in exec_args {
        if !is_safe_token(arg) {
            return Err(format!(
                "refusing to launch: {arg:?} is not a plain container argument"
            ));
        }
    }
    Ok(matched)
}

/// Everything the macOS client captured when the user clicked "Open in
/// Terminal": the platform, context, stable target id and the exec argv that
/// discovery produced. Nothing here is derived from a display name.
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub struct ContainerOpenRequest {
    pub platform: ContainerPlatform,
    pub context: String,
    pub target_id: String,
    pub container_id: String,
    pub namespace: Option<String>,
    pub instance_id: Option<String>,
    pub exec_binary: String,
    pub exec_args: Vec<String>,
}

/// Machine-readable classes for a refused or failed container open request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ContainerOpenErrorCode {
    InvalidTarget,
    RuntimeUnavailable,
    TargetMissing,
    TargetNotRunning,
    TargetChanged,
    TargetRecreated,
    InvalidArgv,
    TerminalFailed,
}

impl ContainerOpenErrorCode {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::InvalidTarget => "invalid_target",
            Self::RuntimeUnavailable => "runtime_unavailable",
            Self::TargetMissing => "target_missing",
            Self::TargetNotRunning => "target_not_running",
            Self::TargetChanged => "target_changed",
            Self::TargetRecreated => "target_recreated",
            Self::InvalidArgv => "invalid_argv",
            Self::TerminalFailed => "terminal_failed",
        }
    }
}

/// Why a container target was not handed to the terminal. `code` is the stable
/// machine contract the macOS client switches on; `message` is a diagnostic.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{message}")]
pub struct ContainerOpenError {
    pub code: ContainerOpenErrorCode,
    pub message: String,
}

impl ContainerOpenError {
    fn new(code: ContainerOpenErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

/// Result of a verified open: the exact target that was re-confirmed and
/// handed to Terminal.app. This is evidence of the request only — the system
/// terminal (not this process) opens the shell inside the container.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContainerOpenReceipt {
    pub target: ContainerDiscoveryTarget,
}

fn target_is_running(target: &ContainerDiscoveryTarget) -> bool {
    let status = target.status.trim().to_ascii_lowercase();
    match target.platform {
        ContainerPlatform::Docker | ContainerPlatform::Wslc => {
            (status == "up"
                || status.starts_with("up ")
                || status.starts_with("up\t")
                || status == "running")
                && !status.contains("paused")
        }
        ContainerPlatform::Apple | ContainerPlatform::K8s => status == "running",
    }
}

fn request_target_prefix(platform: ContainerPlatform) -> &'static str {
    match platform {
        ContainerPlatform::Docker => "docker_exec:",
        ContainerPlatform::Wslc => "wslc_exec:",
        ContainerPlatform::Apple => "apple_exec:",
        ContainerPlatform::K8s => "kubectl_exec:",
    }
}

impl ContainerOpenRequest {
    /// Reject requests that lack a stable identity or that would need a guess
    /// (a Kubernetes namespace default, a display name, or a platform mismatch).
    pub fn validate_fields(&self) -> Result<(), ContainerOpenError> {
        let invalid = |reason: &str| {
            ContainerOpenError::new(
                ContainerOpenErrorCode::InvalidTarget,
                format!("invalid container launch request: {reason}"),
            )
        };
        if self.context.trim().is_empty() || self.context != self.context.trim() {
            return Err(invalid(
                "the context must be the exact non-empty context name",
            ));
        }
        if self.target_id.trim().is_empty() || self.target_id != self.target_id.trim() {
            return Err(invalid("the target id is missing"));
        }
        if !self
            .target_id
            .starts_with(request_target_prefix(self.platform))
        {
            return Err(invalid(
                "the target id does not belong to the requested platform",
            ));
        }
        if self.container_id.trim().is_empty() || self.container_id != self.container_id.trim() {
            return Err(invalid("the container id is missing"));
        }
        if self.exec_binary.trim().is_empty() {
            return Err(invalid("the exec binary is missing"));
        }
        if self.exec_args.is_empty() {
            return Err(invalid("the exec argv is missing"));
        }
        match self.platform {
            ContainerPlatform::K8s => match &self.namespace {
                Some(namespace)
                    if !namespace.trim().is_empty() && namespace == &namespace.trim() => {}
                _ => {
                    return Err(invalid(
                        "a Kubernetes target requires its exact namespace; refusing to fall back to 'default'",
                    ))
                }
            },
            _ => {
                if self.namespace.is_some() {
                    return Err(invalid(
                        "a namespace is only valid for a Kubernetes target",
                    ));
                }
            }
        }
        if matches!(
            &self.instance_id,
            Some(instance) if instance.trim().is_empty() || instance != &instance.trim()
        ) {
            return Err(invalid(
                "the instance identity must be non-empty without surrounding whitespace when present",
            ));
        }
        Ok(())
    }
}

/// Re-confirm the captured request against a fresh discovery snapshot.
///
/// The match is by stable target id and the exact captured identity/argv
/// fields, never by display name. A stopped target is reported separately from
/// one that disappeared; a Kubernetes pod recreated under the same name is
/// detected by its changed `metadata.uid`.
pub fn verify_open_request(
    request: &ContainerOpenRequest,
    discovered: &[ContainerDiscoveryTarget],
) -> Result<ContainerDiscoveryTarget, ContainerOpenError> {
    request.validate_fields()?;
    let mut mismatch: Option<(&ContainerDiscoveryTarget, Vec<&'static str>)> = None;
    let mut recreated: Option<&ContainerDiscoveryTarget> = None;
    for target in discovered {
        if target.id != request.target_id {
            continue;
        }
        let mut differences = Vec::new();
        if target.platform != request.platform {
            differences.push("platform");
        }
        if target.context != request.context {
            differences.push("context");
        }
        if target.container_id != request.container_id {
            differences.push("container id");
        }
        if target.namespace != request.namespace {
            differences.push("namespace");
        }
        if target.exec_binary != request.exec_binary {
            differences.push("exec binary");
        }
        if target.exec_args != request.exec_args {
            differences.push("exec argv");
        }
        let mut instance_changed = false;
        match (&request.instance_id, &target.instance_id) {
            (Some(expected), Some(actual)) if expected != actual => {
                instance_changed = true;
            }
            (Some(_), None) => {
                differences.push("instance identity (missing from fresh discovery)");
            }
            _ => {}
        }
        if differences.is_empty() && !instance_changed {
            if !target_is_running(target) {
                return Err(ContainerOpenError::new(
                    ContainerOpenErrorCode::TargetNotRunning,
                    format!(
                        "target '{}' is not running (status: {})",
                        request.target_id, target.status
                    ),
                ));
            }
            return Ok(target.clone());
        }
        if instance_changed && differences.is_empty() {
            recreated = Some(target);
        } else if mismatch.is_none() {
            mismatch = Some((target, differences));
        }
    }
    if let Some(target) = recreated {
        return Err(ContainerOpenError::new(
            ContainerOpenErrorCode::TargetRecreated,
            format!(
                "target '{}' was recreated under the same name (instance identity changed); refusing to open a different container or pod instance",
                target.id
            ),
        ));
    }
    if let Some((_, differences)) = mismatch {
        return Err(ContainerOpenError::new(
            ContainerOpenErrorCode::TargetChanged,
            format!(
                "target '{}' no longer matches what was shown ({} changed); refresh and select it again",
                request.target_id,
                differences.join(", ")
            ),
        ));
    }
    Err(ContainerOpenError::new(
        ContainerOpenErrorCode::TargetMissing,
        format!(
            "target '{}' is no longer present (stopped, removed, or recreated with a new id)",
            request.target_id
        ),
    ))
}

/// Require the captured container to be the same target covered by the
/// execution policy and the approval card.
pub fn validate_capture_host(
    request: &ContainerOpenRequest,
    host: &str,
) -> Result<(), ContainerOpenError> {
    request.validate_fields()?;
    let runtime = request.platform.runtime().ok_or_else(|| {
        ContainerOpenError::new(
            ContainerOpenErrorCode::InvalidTarget,
            "this runtime supports only interactive container execution",
        )
    })?;
    if host != format!("local:{}:{}", runtime.id(), request.container_id) {
        return Err(ContainerOpenError::new(
            ContainerOpenErrorCode::InvalidTarget,
            "the selected container does not match the requested execution target",
        ));
    }
    if request.platform == ContainerPlatform::Apple && request.instance_id.is_none() {
        return Err(ContainerOpenError::new(
            ContainerOpenErrorCode::InvalidTarget,
            "Apple container discovery did not report a creation identity; refresh to select a verifiable container",
        ));
    }
    Ok(())
}

/// Check the current container immediately before starting a non-interactive
/// command. The process uses the same binary as the fresh discovery result.
pub(crate) fn verify_capture_target(
    request: &ContainerOpenRequest,
    program: &Path,
) -> Result<(), ContainerOpenError> {
    let targets =
        crate::container_discovery::discover_containers(true, Some(request.platform.id()))
            .map_err(|error| {
                ContainerOpenError::new(
                    ContainerOpenErrorCode::RuntimeUnavailable,
                    format!("container runtime is unavailable: {error:#}"),
                )
            })?;
    let target = verify_open_request(request, &targets)?;
    if program != Path::new(&target.exec_binary) {
        return Err(ContainerOpenError::new(
            ContainerOpenErrorCode::TargetChanged,
            "the container runtime executable changed; refresh and select the target again",
        ));
    }
    Ok(())
}

/// Re-discover the requested platform's targets and open the verified one.
///
/// The discovery pass is read-only (`all=true` so stopped targets can be
/// reported distinctly), matches the captured stable identity, and then reuses
/// [`validate_target`] and [`launch`]. This deliberately bypasses the daemon's
/// captured `/local-exec` path: it grants no new approval or audit semantics
/// and only requests the system terminal for an interactive TTY (`-it`) argv
/// that discovery itself produced.
pub fn open_container_target(
    request: &ContainerOpenRequest,
) -> Result<ContainerOpenReceipt, ContainerOpenError> {
    open_container_target_with(
        request,
        |runtime| {
            crate::container_discovery::discover_containers(true, Some(runtime))
                .map_err(|error| format!("{error:#}"))
        },
        |binary, args| validate_target(binary, args).map(|_| ()),
        |binary, args| launch(binary, args),
    )
}

fn open_container_target_with(
    request: &ContainerOpenRequest,
    discover: impl FnOnce(&str) -> Result<Vec<ContainerDiscoveryTarget>, String>,
    validate: impl FnOnce(&str, &[String]) -> Result<(), String>,
    launch_fn: impl FnOnce(&str, &[String]) -> Result<(), String>,
) -> Result<ContainerOpenReceipt, ContainerOpenError> {
    request.validate_fields()?;
    let targets = discover(request.platform.id()).map_err(|detail| {
        ContainerOpenError::new(
            ContainerOpenErrorCode::RuntimeUnavailable,
            format!("container runtime is unavailable: {detail}"),
        )
    })?;
    let target = verify_open_request(request, &targets)?;
    validate(&target.exec_binary, &target.exec_args).map_err(|detail| {
        ContainerOpenError::new(
            ContainerOpenErrorCode::InvalidArgv,
            format!("target argv was rejected: {detail}"),
        )
    })?;
    launch_fn(&target.exec_binary, &target.exec_args).map_err(|detail| {
        ContainerOpenError::new(
            ContainerOpenErrorCode::TerminalFailed,
            format!("failed to request Terminal.app: {detail}"),
        )
    })?;
    Ok(ContainerOpenReceipt { target })
}

/// Quote a string for a POSIX shell, single-quote style.
///
/// Only used for the macOS launcher script. Embedded single quotes are closed,
/// escaped and reopened (`'` → `'\''`), which is the one sequence that cannot be
/// broken out of.
#[cfg(any(target_os = "macos", test))]
fn shell_single_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', r"'\''"))
}

/// Spawn the target in a new terminal window.
pub fn launch(exec_binary: &str, exec_args: &[String]) -> Result<(), String> {
    let binary = validate_target(exec_binary, exec_args)?;
    let binary = binary.display().to_string();

    #[cfg(windows)]
    {
        let argv = windows_start_argv(&binary, exec_args);
        spawn_detached("cmd", &argv)
    }

    #[cfg(target_os = "macos")]
    {
        let script = write_macos_launcher(&binary, exec_args)?;
        // `open` is a short-lived helper: it exits once LaunchServices has the
        // document, and Terminal reads the script afterwards. Two ordering
        // rules follow. First, wait for `open` to exit — spawning it detached
        // and deleting the file right away raced the helper's own path
        // resolution and Terminal silently never appeared. Second, keep the
        // file alive for a grace period after `open` succeeds, because the
        // Terminal-side read is asynchronous. A failed `open` needs no grace
        // period; the script is removed immediately.
        let opened = std::process::Command::new("open")
            .args(["-a".to_string(), "Terminal".to_string()])
            .arg(&script)
            .status()
            .map_err(|e| format!("failed to start open: {e}"))
            .and_then(|status| {
                if status.success() {
                    Ok(())
                } else {
                    Err(format!("open -a Terminal failed: {status}"))
                }
            });
        if opened.is_ok() {
            let cleanup = script.clone();
            std::thread::spawn(move || {
                std::thread::sleep(std::time::Duration::from_secs(10));
                let _ = std::fs::remove_file(&cleanup);
            });
        } else {
            let _ = std::fs::remove_file(&script);
        }
        opened
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let Some((emulator, flag)) = LINUX_EMULATORS
            .iter()
            .find_map(|(name, flag)| resolve_executable_in(name).map(|path| (path, *flag)))
        else {
            return Err(
                "no terminal emulator was found; copy the command and run it in your terminal instead"
                    .into(),
            );
        };
        let argv = linux_emulator_argv(flag, &binary, exec_args);
        spawn_detached(&emulator.display().to_string(), &argv)
    }

    #[cfg(not(any(unix, windows)))]
    {
        Err("launching a terminal is not supported on this platform".into())
    }
}

/// Start a detached child, reporting a spawn failure as a readable message.
///
/// Only the Windows and Linux branches use it: on macOS the launcher is the
/// short-lived `open` helper, whose completion `launch` must wait for.
#[cfg(any(windows, all(unix, not(target_os = "macos"))))]
fn spawn_detached(program: &str, args: &[String]) -> Result<(), String> {
    std::process::Command::new(program)
        .args(args)
        .spawn()
        .map(|_| ())
        .map_err(|e| format!("failed to start {program}: {e}"))
}

/// `cmd /C start <title> <argv>` — the title keeps a quoted first argument from
/// being swallowed as the window title.
#[cfg(any(windows, test))]
fn windows_start_argv(binary: &str, args: &[String]) -> Vec<String> {
    let mut argv = vec![
        "/C".to_string(),
        "start".to_string(),
        "Agent2SSH".to_string(),
        binary.to_string(),
    ];
    argv.extend(args.iter().cloned());
    argv
}

/// `[emulator flag, argv…]` for a Linux terminal emulator.
#[cfg(any(all(unix, not(target_os = "macos")), test))]
fn linux_emulator_argv(flag: LinuxEmulatorArg, binary: &str, args: &[String]) -> Vec<String> {
    let mut argv = vec![match flag {
        LinuxEmulatorArg::DashE => "-e".to_string(),
        LinuxEmulatorArg::DoubleDash => "--".to_string(),
    }];
    argv.push(binary.to_string());
    argv.extend(args.iter().cloned());
    argv
}

/// The body of the macOS launcher script.
///
/// Compiled off macOS too (under `test`): this is the one place the module
/// builds a shell string, so its quoting is asserted wherever the suite runs,
/// not only on the platform that ships it.
#[cfg(any(target_os = "macos", test))]
fn macos_script_contents(binary: &str, args: &[String]) -> String {
    let mut command = format!("exec {}", shell_single_quote(binary));
    for arg in args {
        command.push(' ');
        command.push_str(&shell_single_quote(arg));
    }
    // `exec` replaces the shell, so closing the Terminal window ends the shell
    // inside the container rather than leaving a stray login shell behind.
    format!("#!/bin/sh\n{command}\n")
}

/// Write the macOS launcher script with owner-only permissions.
#[cfg(target_os = "macos")]
fn write_macos_launcher(binary: &str, args: &[String]) -> Result<PathBuf, String> {
    use std::os::unix::fs::PermissionsExt;

    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let path = std::env::temp_dir().join(format!(
        "agent2ssh-container-{}-{stamp}.command",
        std::process::id()
    ));
    let mut file = std::fs::File::create(&path)
        .map_err(|e| format!("failed to create the launcher script: {e}"))?;
    file.write_all(macos_script_contents(binary, args).as_bytes())
        .map_err(|e| format!("failed to write the launcher script: {e}"))?;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700))
        .map_err(|e| format!("failed to secure the launcher script: {e}"))?;
    Ok(path)
}

/// Check a path without requiring it to exist (used by the tests).
#[cfg(test)]
fn same_path(a: &str, b: &str) -> bool {
    normalize_path(a) == normalize_path(b)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn docker_args() -> Vec<String> {
        vec![
            "exec".into(),
            "-it".into(),
            "abc123def456".into(),
            "/bin/sh".into(),
        ]
    }

    fn k8s_args() -> Vec<String> {
        vec![
            "--context".into(),
            "prod".into(),
            "exec".into(),
            "-n".into(),
            "default".into(),
            "-it".into(),
            "my-pod".into(),
            "-c".into(),
            "app".into(),
            "--".into(),
            "/bin/sh".into(),
        ]
    }

    #[test]
    fn safe_tokens_cover_every_shape_discovery_produces() {
        for token in [
            "exec",
            "-it",
            "--context",
            "--",
            "-n",
            "/bin/sh",
            "abc123def456",
            "488611800bc0",
            "a1b2c3d4-0000-4000-8000-000000000001",
            "my-pod.v2",
            "default",
            "docker.io/library/alpine:latest",
            "user=root",
        ] {
            assert!(is_safe_token(token), "{token} should be accepted");
        }
    }

    #[test]
    fn unsafe_tokens_are_rejected() {
        for token in [
            "",
            "a b",
            "$(rm -rf /)",
            "`id`",
            "a;b",
            "a|b",
            "a&b",
            "a>b",
            "'quoted'",
            "\"quoted\"",
            "new\nline",
            // Over the length cap.
            "x".repeat(MAX_ARG_LEN + 1).as_str(),
        ] {
            assert!(
                !is_safe_token(token),
                "{token:?} must not be accepted as an argv token"
            );
        }
    }

    #[test]
    fn validate_rejects_an_empty_argv_and_an_empty_binary() {
        assert!(validate_target("", &docker_args()).is_err());
        // The binary check runs before the argv check, so use a real binary for
        // the empty-argv case.
        if let Some(resolved) = container_runtime::available().first() {
            let binary = resolved.binary.display().to_string();
            assert!(validate_target(&binary, &[]).is_err());
        }
    }

    #[test]
    fn validate_rejects_a_binary_this_process_did_not_resolve() {
        // A path that is certainly not a container runtime or kubectl.
        let error = validate_target("C:\\Windows\\System32\\cmd.exe", &docker_args())
            .unwrap_err()
            .to_string();
        assert!(error.contains("cmd.exe"), "{error}");
        assert!(error.contains("will not be launched"), "{error}");
    }

    #[test]
    fn validate_accepts_a_real_runtime_when_one_is_installed() {
        if let Some(resolved) = container_runtime::available().first() {
            let binary = resolved.binary.display().to_string();
            let path = validate_target(&binary, &docker_args()).expect("installed runtime");
            assert_eq!(
                normalize_path(&path.display().to_string()),
                normalize_path(&binary)
            );
            // Case differences on the same path must still match on Windows.
            assert!(
                validate_target(&binary.to_uppercase(), &docker_args()).is_ok() == cfg!(windows)
            );
        }
    }

    #[test]
    fn validate_rejects_a_dangerous_argument_on_a_real_runtime() {
        if let Some(resolved) = container_runtime::available().first() {
            let binary = resolved.binary.display().to_string();
            let mut args = docker_args();
            args[2] = "abc; rm -rf /".into();
            let error = validate_target(&binary, &args).unwrap_err().to_string();
            assert!(error.contains("refusing to launch"), "{error}");
        }
    }

    #[test]
    fn validate_bounds_the_argument_count() {
        if let Some(resolved) = container_runtime::available().first() {
            let binary = resolved.binary.display().to_string();
            let args = vec!["exec".to_string(); MAX_ARGS + 1];
            assert!(validate_target(&binary, &args).is_err());
            assert!(validate_target(&binary, &vec!["exec".to_string(); MAX_ARGS]).is_ok());
        }
    }

    #[test]
    fn single_quote_escaping_cannot_be_broken_out_of() {
        assert_eq!(shell_single_quote("plain"), "'plain'");
        assert_eq!(shell_single_quote("it's"), r"'it'\''s'");
        // A path with a quote and a command substitution stays one literal word.
        assert_eq!(
            shell_single_quote("a'; rm -rf /; echo '"),
            r"'a'\''; rm -rf /; echo '\'''"
        );
    }

    #[test]
    fn windows_argv_puts_a_title_before_the_command() {
        let argv = windows_start_argv("C:\\Program Files\\WSL\\wslc.exe", &docker_args());
        assert_eq!(argv[0], "/C");
        assert_eq!(argv[1], "start");
        assert_eq!(argv[2], "Agent2SSH", "start needs a title argument");
        assert_eq!(argv[3], "C:\\Program Files\\WSL\\wslc.exe");
        assert_eq!(&argv[4..], &["exec", "-it", "abc123def456", "/bin/sh"]);
    }

    #[test]
    fn linux_argv_matches_each_emulator_convention() {
        let dash_e = linux_emulator_argv(LinuxEmulatorArg::DashE, "docker", &docker_args());
        assert_eq!(dash_e[0], "-e");
        assert_eq!(
            &dash_e[1..],
            &["docker", "exec", "-it", "abc123def456", "/bin/sh"]
        );

        let double_dash =
            linux_emulator_argv(LinuxEmulatorArg::DoubleDash, "docker", &docker_args());
        assert_eq!(double_dash[0], "--");
        assert_eq!(double_dash[1], "docker");
    }

    #[test]
    fn macos_script_execs_the_argv_and_ends_in_one_line() {
        let script = macos_script_contents(
            "/usr/local/bin/container",
            &[
                "exec".into(),
                "-it".into(),
                "a1b2c3d4-0000-4000-8000-000000000001".into(),
                "/bin/sh".into(),
            ],
        );
        assert_eq!(
            script,
            "#!/bin/sh\nexec '/usr/local/bin/container' 'exec' '-it' 'a1b2c3d4-0000-4000-8000-000000000001' '/bin/sh'\n"
        );
        assert!(script.starts_with("#!/bin/sh\n"));
        assert!(script.ends_with('\n'));
        assert_eq!(script.lines().count(), 2);
    }

    #[test]
    fn k8s_argv_is_representable() {
        // The Kubernetes shape has more flags than the docker one; none of them
        // may trip the token rule.
        for arg in k8s_args() {
            assert!(is_safe_token(&arg), "{arg} should be accepted");
        }
        let script = macos_script_contents("/usr/local/bin/kubectl", &k8s_args());
        assert!(script.contains("'--context' 'prod'"));
        assert!(script.contains("'--' '/bin/sh'"));
    }

    #[test]
    fn same_path_ignores_separator_direction_and_case_on_windows() {
        assert!(same_path("/usr/bin/docker", "/usr/bin/docker"));
        assert!(!same_path("/usr/bin/docker", "/usr/bin/docker2"));
        if cfg!(windows) {
            assert!(same_path(
                "C:\\Program Files\\WSL\\wslc.exe",
                "c:/program files/wsl/wslc.exe"
            ));
        } else {
            assert!(!same_path("/usr/bin/Docker", "/usr/bin/docker"));
        }
    }

    #[test]
    fn launchable_binaries_are_absolute_paths() {
        for binary in launchable_binaries() {
            assert!(binary.is_absolute(), "{binary:?} should be absolute");
        }
    }

    // ── Verified container open (F43) ────────────────────────────────────────

    fn docker_target(id: &str, name: &str, status: &str) -> ContainerDiscoveryTarget {
        ContainerDiscoveryTarget {
            id: format!("docker_exec:local:{id}"),
            platform: ContainerPlatform::Docker,
            context: "local".into(),
            container_id: id.into(),
            container_name: name.into(),
            image: "alpine:3.20".into(),
            status: status.into(),
            exec_args: vec!["exec".into(), "-it".into(), id.into(), "/bin/sh".into()],
            exec_binary: "/usr/local/bin/docker".into(),
            namespace: None,
            instance_id: None,
        }
    }

    fn apple_target(id: &str, status: &str) -> ContainerDiscoveryTarget {
        ContainerDiscoveryTarget {
            id: format!("apple_exec:local:{id}"),
            platform: ContainerPlatform::Apple,
            context: "local".into(),
            container_id: id.into(),
            container_name: id.into(),
            image: "alpine:3.20".into(),
            status: status.into(),
            exec_args: vec!["exec".into(), "-it".into(), id.into(), "/bin/sh".into()],
            exec_binary: "/usr/local/bin/container".into(),
            namespace: None,
            instance_id: None,
        }
    }

    fn k8s_target(
        context: &str,
        namespace: &str,
        pod: &str,
        container: &str,
        uid: Option<&str>,
        status: &str,
    ) -> ContainerDiscoveryTarget {
        let multi = container != "app";
        ContainerDiscoveryTarget {
            id: format!("kubectl_exec:{context}:{namespace}:{pod}:{container}"),
            platform: ContainerPlatform::K8s,
            context: context.into(),
            container_id: pod.into(),
            container_name: if multi {
                format!("{pod}/{container}")
            } else {
                container.into()
            },
            image: "app:1".into(),
            status: status.into(),
            exec_args: vec![
                "--context".into(),
                context.into(),
                "exec".into(),
                "-n".into(),
                namespace.into(),
                "-it".into(),
                pod.into(),
                "-c".into(),
                container.into(),
                "--".into(),
                "/bin/sh".into(),
            ],
            exec_binary: "/usr/local/bin/kubectl".into(),
            namespace: Some(namespace.into()),
            instance_id: uid.map(str::to_string),
        }
    }

    fn open_request_from(target: &ContainerDiscoveryTarget) -> ContainerOpenRequest {
        ContainerOpenRequest {
            platform: target.platform,
            context: target.context.clone(),
            target_id: target.id.clone(),
            container_id: target.container_id.clone(),
            namespace: target.namespace.clone(),
            instance_id: target.instance_id.clone(),
            exec_binary: target.exec_binary.clone(),
            exec_args: target.exec_args.clone(),
        }
    }

    fn open_error(
        request: &ContainerOpenRequest,
        discovered: Vec<ContainerDiscoveryTarget>,
    ) -> ContainerOpenError {
        verify_open_request(request, &discovered).expect_err("request must be refused")
    }

    #[test]
    fn verify_accepts_exact_running_docker_target_and_preserves_argv() {
        let target = docker_target("abc123", "web", "Up 12 minutes");
        let request = open_request_from(&target);
        let verified = verify_open_request(&request, std::slice::from_ref(&target))
            .expect("exact target should verify");
        assert_eq!(verified, target);
    }

    #[test]
    fn verify_docker_stopped_missing_and_changed_are_distinct() {
        let target = docker_target("abc123", "web", "Up 12 minutes");
        let request = open_request_from(&target);

        // Stopped: the exact target is still listed with a stopped status.
        let stopped = docker_target("abc123", "web", "Exited (0) 2 minutes ago");
        let error = open_error(&request, vec![stopped]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetNotRunning);
        assert!(error.message.contains("not running"), "{}", error.message);

        // Paused is not an interactive target either.
        let paused = docker_target("abc123", "web", "Up 2 minutes (Paused)");
        assert_eq!(
            open_error(&request, vec![paused]).code,
            ContainerOpenErrorCode::TargetNotRunning
        );

        // Disappeared.
        let error = open_error(&request, vec![]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetMissing);

        // Context changed (no fallback to another/default context).
        let mut changed = target.clone();
        changed.context = "other".into();
        let error = open_error(&request, vec![changed]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetChanged);
        assert!(error.message.contains("context"), "{}", error.message);

        // Exec argv changed on the same stable id.
        let mut changed = target.clone();
        changed.exec_args.push("-c".into());
        changed.exec_args.push("id".into());
        let error = open_error(&request, vec![changed]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetChanged);
        assert!(error.message.contains("exec argv"), "{}", error.message);

        // Exec binary changed on the same stable id.
        let mut changed = target.clone();
        changed.exec_binary = "/opt/homebrew/bin/docker".into();
        let error = open_error(&request, vec![changed]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetChanged);
        assert!(error.message.contains("exec binary"), "{}", error.message);

        // Container id changed on the same stable id (should never be trusted).
        let mut changed = target.clone();
        changed.container_id = "other".into();
        let error = open_error(&request, vec![changed]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetChanged);
        assert!(error.message.contains("container id"), "{}", error.message);
    }

    #[test]
    fn docker_same_name_recreated_container_is_never_entered() {
        // Same display name and image, new container id -> new stable target id.
        let original = docker_target("old111", "probe", "Up 5 minutes");
        let request = open_request_from(&original);
        let recreated = docker_target("new222", "probe", "Up 1 second");
        let error = open_error(&request, vec![recreated]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetMissing);
        assert!(
            error.message.contains("no longer present"),
            "{}",
            error.message
        );
    }

    #[test]
    fn apple_target_requires_local_context_and_running_status() {
        let target = apple_target("a1b2c3d4-0000-4000-8000-000000000001", "running");
        let request = open_request_from(&target);
        assert_eq!(
            verify_open_request(&request, std::slice::from_ref(&target)).unwrap(),
            target
        );
        // Apple container list --all reports non-running states as strings.
        for status in ["stopped", "created", "exited"] {
            let stopped = apple_target(&target.container_id, status);
            assert_eq!(
                open_error(&request, vec![stopped]).code,
                ContainerOpenErrorCode::TargetNotRunning
            );
        }
        // Display name equals the id on Apple; a recreated container gets a new
        // UUID, so the old request cannot match it even with the same name.
        let recreated = apple_target("ffffffff-0000-4000-8000-000000000002", "running");
        assert_eq!(
            open_error(&request, vec![recreated]).code,
            ContainerOpenErrorCode::TargetMissing
        );
    }

    #[test]
    fn k8s_match_preserves_context_namespace_pod_and_multi_container_choice() {
        let app = k8s_target(
            "prod",
            "payments",
            "api-7f9c",
            "app",
            Some("uid-1"),
            "Running",
        );
        let sidecar = k8s_target(
            "prod",
            "payments",
            "api-7f9c",
            "sidecar",
            Some("uid-1"),
            "Running",
        );
        let request = open_request_from(&app);
        let fresh = vec![sidecar.clone(), app.clone()];
        let verified = verify_open_request(&request, &fresh).expect("exact container matches");
        assert_eq!(verified, app);
        assert_eq!(verified.namespace.as_deref(), Some("payments"));
        assert_eq!(verified.context, "prod");
        assert!(verified.exec_args.contains(&"-c".to_string()));
        assert!(verified.exec_args.contains(&"app".to_string()));

        // The sidecar is a different target with the same pod name.
        let sidecar_request = open_request_from(&sidecar);
        assert_eq!(
            verify_open_request(&sidecar_request, &fresh).unwrap(),
            sidecar
        );

        // A stale namespace with the same stable id is refused, not redirected.
        let mut wrong_ns = request.clone();
        wrong_ns.namespace = Some("default".into());
        let error = open_error(&wrong_ns, vec![app.clone()]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetChanged);
        assert!(error.message.contains("namespace"), "{}", error.message);

        // A different context on the same stable id is refused.
        let mut wrong_context = app.clone();
        wrong_context.context = "staging".into();
        let error = open_error(&request, vec![wrong_context]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetChanged);
        assert!(error.message.contains("context"), "{}", error.message);

        // A staging target with the same pod/container names has a different
        // stable id and must never be matched by display name or pod name.
        let staging = k8s_target(
            "staging",
            "payments",
            "api-7f9c",
            "app",
            Some("uid-1"),
            "Running",
        );
        let error = open_error(&request, vec![staging]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetMissing);

        // Wrong kubeconfig context in the argv is refused even with matching id.
        let mut wrong_ctx_args = app.clone();
        wrong_ctx_args.exec_args[1] = "staging".into();
        let error = open_error(&request, vec![wrong_ctx_args]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetChanged);
        assert!(error.message.contains("exec argv"), "{}", error.message);
    }

    #[test]
    fn k8s_same_name_pod_recreated_is_detected_by_instance_id() {
        let old = k8s_target(
            "prod",
            "payments",
            "api-7f9c",
            "app",
            Some("uid-old"),
            "Running",
        );
        let request = open_request_from(&old);
        let new = k8s_target(
            "prod",
            "payments",
            "api-7f9c",
            "app",
            Some("uid-new"),
            "Running",
        );
        let error = open_error(&request, vec![new]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetRecreated);
        assert!(error.message.contains("recreated"), "{}", error.message);

        // Older payloads without instance identity cannot prove the pod; a
        // request captured from such a discovery stays compatible when the
        // live pod carries one, but a request that *did* carry one must see it.
        let mut old_without_uid = request.clone();
        old_without_uid.instance_id = None;
        let live = k8s_target(
            "prod",
            "payments",
            "api-7f9c",
            "app",
            Some("uid-new"),
            "Running",
        );
        assert!(verify_open_request(&old_without_uid, &[live]).is_ok());
        let live_without_uid = k8s_target("prod", "payments", "api-7f9c", "app", None, "Running");
        let error = open_error(&request, vec![live_without_uid]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetChanged);
        assert!(
            error.message.contains("instance identity"),
            "{}",
            error.message
        );
    }

    #[test]
    fn apple_same_name_recreated_container_is_detected_by_instance_identity() {
        // Apple's container id/name is reusable: a `container rm` + recreate
        // with the same name keeps the target id and exec argv, so only the
        // captured instance identity (creationDate) can tell them apart.
        let old = apple_target("a1b2c3d4-0000-4000-8000-000000000001", "running");
        let mut old_with_instance = old.clone();
        old_with_instance.instance_id = Some("2026-12-26T05:56:56Z".into());
        let request = open_request_from(&old_with_instance);

        let mut recreated = old.clone();
        recreated.instance_id = Some("2026-12-26T06:00:01Z".into());
        let error = open_error(&request, vec![recreated]);
        assert_eq!(error.code, ContainerOpenErrorCode::TargetRecreated);
        assert!(error.message.contains("recreated"), "{}", error.message);

        // Same creation timestamp means the same instance even after a stop or
        // restart; a stopped same-instance target is reported as not running.
        let mut same = old;
        same.instance_id = Some("2026-12-26T05:56:56Z".into());
        assert!(verify_open_request(&request, std::slice::from_ref(&same)).is_ok());
        same.status = "stopped".into();
        assert_eq!(
            open_error(&request, vec![same]).code,
            ContainerOpenErrorCode::TargetNotRunning
        );

        // Legacy discovery without the field cannot compare it; a request
        // captured without it remains compatible.
        let mut no_instance = request.clone();
        no_instance.instance_id = None;
        let plain = apple_target("a1b2c3d4-0000-4000-8000-000000000001", "running");
        assert!(verify_open_request(&no_instance, &[plain]).is_ok());
    }

    #[test]
    fn request_validation_refuses_guesses_and_missing_identity() {
        let docker = docker_target("abc123", "web", "Up 2 minutes");
        let valid = open_request_from(&docker);

        let mutations: [fn(&mut ContainerOpenRequest); 9] = [
            |r| r.platform = ContainerPlatform::Apple,
            |r| r.context.clear(),
            |r| r.context = " local".into(),
            |r| r.target_id.clear(),
            |r| r.container_id.clear(),
            |r| r.exec_binary.clear(),
            |r| r.exec_args.clear(),
            |r| r.namespace = Some("default".into()),
            |r| r.instance_id = Some(" uid ".into()),
        ];
        for mutate in mutations {
            let mut request = valid.clone();
            mutate(&mut request);
            let error = verify_open_request(&request, std::slice::from_ref(&docker))
                .expect_err("invalid request must be refused");
            assert_eq!(error.code, ContainerOpenErrorCode::InvalidTarget);
        }

        // Kubernetes without an exact namespace must never fall back to default.
        let k8s = k8s_target(
            "prod",
            "payments",
            "api-7f9c",
            "app",
            Some("uid"),
            "Running",
        );
        let mut missing_ns = open_request_from(&k8s);
        missing_ns.namespace = None;
        assert_eq!(
            open_error(&missing_ns, vec![k8s.clone()]).code,
            ContainerOpenErrorCode::InvalidTarget
        );
        let mut empty_ns = k8s.clone();
        empty_ns.namespace = Some(String::new());
        let empty_request = open_request_from(&empty_ns);
        let error = open_error(&empty_request, vec![k8s]);
        assert!(error.message.contains("namespace"), "{}", error.message);
    }

    #[test]
    fn open_flow_dispatches_once_with_fresh_discovery_argv_and_no_fallback() {
        use std::cell::RefCell;

        let target = apple_target("a1b2c3d4-0000-4000-8000-000000000001", "running");
        let request = open_request_from(&target);
        let runtime_filter = RefCell::new(String::new());
        let launched = RefCell::new(Vec::<(String, Vec<String>)>::new());
        let validated = RefCell::new(Vec::<(String, Vec<String>)>::new());
        let receipt = open_container_target_with(
            &request,
            |runtime| {
                *runtime_filter.borrow_mut() = runtime.to_string();
                Ok(vec![target.clone()])
            },
            |binary, args| {
                validated
                    .borrow_mut()
                    .push((binary.to_string(), args.to_vec()));
                Ok(())
            },
            |binary, args| {
                launched
                    .borrow_mut()
                    .push((binary.to_string(), args.to_vec()));
                Ok(())
            },
        )
        .expect("verified request opens once");
        assert_eq!(*runtime_filter.borrow(), "apple");
        assert_eq!(receipt.target, target);
        assert_eq!(validated.borrow().len(), 1);
        assert_eq!(launched.borrow().len(), 1);
        assert_eq!(launched.borrow()[0].0, target.exec_binary);
        assert_eq!(launched.borrow()[0].1, target.exec_args);
        assert_eq!(
            launched.borrow()[0].1,
            vec!["exec", "-it", target.container_id.as_str(), "/bin/sh"]
        );
    }

    #[test]
    fn open_flow_never_launches_on_runtime_missing_stale_or_invalid_target() {
        use std::cell::Cell;

        let target = docker_target("abc123", "web", "Up 2 minutes");
        let request = open_request_from(&target);
        let launched = Cell::new(0u32);

        // Runtime unavailable (e.g. Apple service stopped / binary missing).
        let error = open_container_target_with(
            &request,
            |_| Err("Apple container service is not running".into()),
            |_, _| Ok(()),
            |_, _| {
                launched.set(launched.get() + 1);
                Ok(())
            },
        )
        .unwrap_err();
        assert_eq!(error.code, ContainerOpenErrorCode::RuntimeUnavailable);
        assert!(error.message.contains("not running"), "{}", error.message);

        // Stopped target in fresh discovery.
        let stopped = docker_target("abc123", "web", "Exited (0) 1 minute ago");
        let error = open_container_target_with(
            &request,
            |_| Ok(vec![stopped]),
            |_, _| Ok(()),
            |_, _| {
                launched.set(launched.get() + 1);
                Ok(())
            },
        )
        .unwrap_err();
        assert_eq!(error.code, ContainerOpenErrorCode::TargetNotRunning);

        // Same-name recreated container: no dispatch to the new target.
        let recreated = docker_target("new222", "web", "Up 1 second");
        let error = open_container_target_with(
            &request,
            |_| Ok(vec![recreated]),
            |_, _| Ok(()),
            |_, _| {
                launched.set(launched.get() + 1);
                Ok(())
            },
        )
        .unwrap_err();
        assert_eq!(error.code, ContainerOpenErrorCode::TargetMissing);

        // Invalid argv caught by validate_target before any launch.
        let mut validate_called = 0;
        let error = open_container_target_with(
            &request,
            |_| Ok(vec![target.clone()]),
            |_, _| {
                validate_called += 1;
                Err("refusing to launch".into())
            },
            |_, _| {
                launched.set(launched.get() + 1);
                Ok(())
            },
        )
        .unwrap_err();
        assert_eq!(validate_called, 1);
        assert_eq!(error.code, ContainerOpenErrorCode::InvalidArgv);

        // Local request pre-validation failure never even runs discovery.
        let mut bad = request.clone();
        bad.container_id.clear();
        let mut discovery_called = false;
        let error = open_container_target_with(
            &bad,
            |_| {
                discovery_called = true;
                Ok(vec![target.clone()])
            },
            |_, _| Ok(()),
            |_, _| Ok(()),
        )
        .unwrap_err();
        assert_eq!(error.code, ContainerOpenErrorCode::InvalidTarget);
        assert!(!discovery_called);

        assert_eq!(launched.get(), 0, "no path above may spawn a terminal");
    }

    #[test]
    fn open_flow_surfaces_terminal_launch_failure_when_launch_returns_err() {
        let target = apple_target("a1b2c3d4-0000-4000-8000-000000000001", "running");
        let request = open_request_from(&target);
        let error = open_container_target_with(
            &request,
            |_| Ok(vec![target.clone()]),
            |_, _| Ok(()),
            |_, _| Err("open -a Terminal failed: exit status: 1".into()),
        )
        .unwrap_err();
        assert_eq!(error.code, ContainerOpenErrorCode::TerminalFailed);
        assert!(error.message.contains("Terminal.app"), "{}", error.message);
        assert!(
            error.message.contains("open -a Terminal"),
            "{}",
            error.message
        );
    }

    #[test]
    fn copy_style_command_tampering_never_matches_fresh_argv() {
        // A display command or clipboard string containing shell syntax is not
        // a token-shaped argv and must not match the fresh validated target.
        let target = docker_target("abc123", "web", "Up 2 minutes");
        let mut tampered = open_request_from(&target);
        tampered.exec_args = vec![
            "exec".into(),
            "-it".into(),
            "abc123".into(),
            "sh".into(),
            "-c".into(),
            "echo pwned".into(),
        ];
        assert_eq!(
            open_error(&tampered, vec![target]).code,
            ContainerOpenErrorCode::TargetChanged
        );
    }
}
