//! Local (on-this-machine) command execution — the non-SSH exec target.
//!
//! Every other command this crate runs goes over SSH. This module runs one in a
//! shell on the machine the app itself is running on. It exists because an agent
//! driving agent2ssh sometimes needs the local host, and the alternative was
//! worse: a separate shell MCP server would bypass the risk classifier, the
//! approval policy and the audit log, which is the opposite of what this app is
//! for. The execution lands here; the authorization for it lives in
//! `execution_control`, the same place every SSH exec is authorized.
//!
//! ## Why this is not just `std::process::Command`
//!
//! * **The process tree is actually reclaimed on timeout.** `embedded_ssh`
//!   documents the opposite limitation on its side: a pty-less exec channel
//!   cannot be reaped remotely, so its timeout returns promptly while the remote
//!   command keeps running, and stopping it for real needs a server-side
//!   `timeout(1)` wrapper. Locally that limitation does not exist. The child is
//!   put in its own process group and killed as a *group*, so a timed-out
//!   `sh -c 'sleep 30'` leaves nothing behind — see [`kill_process_tree`].
//! * **Both streams are drained concurrently.** A child that fills the stderr
//!   pipe while its stdout is still open blocks on its own write if only one
//!   stream is being read, so each stream gets its own reader thread.
//! * **What is kept is bounded identically to SSH**, through
//!   [`crate::exec_capture::BoundedCapture`], so `ExecResult::truncated` and
//!   `dropped_bytes` mean the same thing whichever target produced the result.
//!
//! ## Named environments, not just "a shell"
//!
//! The reason this target exists is not "run a command on this machine" but "run
//! a command in the terminal environment the agent asked for". Which environment
//! is asked for matters more than the command does: MSVC cannot compile without
//! its developer shell, a POSIX pipeline needs a POSIX shell's PATH, and the
//! difference between those two is entirely in *how the environment is
//! established*, not in the command string.
//!
//! So an environment is data — an id, the binary to spawn, and an optional
//! prelude that runs inside that same shell first — and every environment shares
//! one execution path, one timeout and process-tree story, and one audit record.
//! See [`LocalEnvironment`] for the set, addressed as `local:<id>`.
//!
//! A container is an environment under the same rule: `local:<runtime>:<id>`
//! (`local:docker:abc123`) runs one command inside that container through the
//! runtime CLI's non-TTY exec, so the capture contract, the authorization chain
//! and the audit record are the ones every other local target already has. See
//! [`container_plan`].
//!
//! ## WSL is an environment, not a shell
//!
//! `wsl.exe` is a launcher. Handing it a command through a shell flag is the
//! mistake this target exists to avoid, and it is not even valid: WSL takes
//! `-e/--exec`, `--shell-type`, `-d` and `--`, and has no `-c` of its own. What
//! the plan asks WSL for instead is the distribution's login *environment*
//! (`--shell-type login`), which is what supplies its `PATH`, profile and
//! toolchains.
//!
//! That flag establishes the environment but does not interpret the command: the
//! remaining arguments are exec'd, not tokenized by a shell, so
//! `--shell-type login "echo hi"` tries to run a program literally named
//! `echo hi`. A shell therefore has to be named explicitly — `--shell-type login
//! sh -c <command>` — and the command reaches that shell as one string.
//!
//! ## Recursion guard
//!
//! An agent can drive agent2ssh, which can run a local command, which can be
//! another agent driving agent2ssh. That is a fork bomb with extra steps, so
//! every local child is handed `AGENT2SSH_LOCAL_EXEC_DEPTH` set to its depth,
//! and a process already at [`MAX_LOCAL_EXEC_DEPTH`] refuses to run one.
//!
//! ## Known limitation (Windows)
//!
//! If a command exits while a *descendant* still holds the inherited output pipe
//! open — `cmd /c "start /b server"` — the readers cannot see EOF. The collector
//! bounds that wait and then kills the process group to release the pipe, which
//! works on Unix. On Windows `taskkill /T` is addressed by the parent's pid, so
//! once the parent has been reaped it can no longer find the tree; the call then
//! returns the output captured so far instead of hanging. Closing that gap needs
//! a Job Object, which has to be assigned at spawn time.
//!
//! Separately, `wsl.exe` writes its *own* diagnostics as UTF-16, so a failure
//! coming from WSL itself — an unknown distribution, say — reaches the caller as
//! lossy text, while output from the Linux command is ordinary UTF-8. Telling the
//! two apart is not reliable (a CJK message carries no NUL bytes to key off), so
//! this is documented rather than guessed at.

use anyhow::{anyhow, Result};
use std::{
    io::{ErrorKind, Read, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

use crate::{
    container_runtime::{ContainerRuntime, CONTAINER_SHELL},
    exec_capture::{BoundedCapture, CapturedExec},
    local_environments::{self, CustomEnvironment, ENVIRONMENTS_FILE},
    shell_list::{default_shell, list_shells, ShellFamily, ShellInfo},
};

mod interactive;
mod launch_environment;
mod programs;
pub use launch_environment::{inspect_local_environment, LocalEnvironmentDiagnostic};
pub use programs::{
    LocalProgramCandidate, LocalProgramError, LocalProgramErrorCode, ProgramSource,
};
#[cfg(windows)]
pub(crate) mod wsl_inventory;
#[cfg(any(target_os = "macos", windows))]
pub(crate) use interactive::interactive_plan;
pub use interactive::{resolve_interactive_plan, InteractiveShellPlan};

/// Reserved target id, re-exported from `types` so the target that emits it and
/// the audit reader that classifies it share one definition.
pub use crate::types::LOCAL_TARGET_ID;

/// Environment variable holding how deep this process already sits in a local
/// exec chain. See the recursion-guard note above.
pub const DEPTH_ENV: &str = "AGENT2SSH_LOCAL_EXEC_DEPTH";

/// Depth at which a process refuses to start another local exec. One level is
/// enough: an agent that drives agent2ssh gets a shell, and a shell that tries
/// to drive agent2ssh again is the loop this exists to stop.
pub const MAX_LOCAL_EXEC_DEPTH: u32 = 1;

/// The shell a `local:wsl` command is run in inside the distribution.
///
/// `wsl.exe` does not tokenize its arguments — a command handed to
/// `--shell-type login` without a shell named is treated as one executable name
/// — so a shell has to be named for the command string to be parsed at all. `sh`
/// is the portable choice for the same reason [`CONTAINER_SHELL`] is: it is the
/// one interpreter a Linux distribution is required to ship (Alpine provides
/// `ash` and no `bash`). Bash-only syntax therefore needs `bash -c '...'` in the
/// command itself; see `docs/guides/configuration-guide.md`.
const WSL_SHELL: &str = "sh";

/// Overrides the shell for the *default* local environment. Accepts a path or a
/// bare name resolved from `PATH`; unset means "whatever the app would open as a
/// terminal", i.e. [`crate::shell_list::default_shell`].
///
/// Deliberately does not apply to a named environment (`local:gitbash`): naming
/// one is an explicit request, and substituting a different shell for it would
/// defeat the point of having named it.
pub const SHELL_ENV: &str = "AGENT2SSH_LOCAL_SHELL";

/// How often the wait loop checks whether the child has exited.
const POLL_INTERVAL: Duration = Duration::from_millis(20);

/// How long a reader may keep waiting for EOF after the command itself is over
/// before the process group is killed to release the pipe. Only reached when a
/// descendant outlives the command, so the common path never pays it.
const STREAM_SETTLE_GRACE: Duration = Duration::from_millis(500);

/// Marks a local command that outlived its own deadline.
///
/// Deliberately separate from `embedded_ssh::ExecTimeout`: that one reports
/// itself as an SSH timeout, and a local command deserves wording that says so.
#[derive(Debug)]
pub(crate) struct LocalExecTimeout {
    pub(crate) timeout_secs: u64,
    /// What the command printed before it was killed.
    pub(crate) partial: crate::exec_capture::PartialCapture,
}

impl std::fmt::Display for LocalExecTimeout {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "local command timed out after {}s", self.timeout_secs)
    }
}

impl std::error::Error for LocalExecTimeout {}

#[derive(Debug)]
pub(crate) struct LocalExecShutdown;

impl std::fmt::Display for LocalExecShutdown {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "local command stopped during daemon shutdown")
    }
}
impl std::error::Error for LocalExecShutdown {}

// ── Recursion guard ─────────────────────────────────────────────────────────

fn depth_from(value: Option<&str>) -> u32 {
    value
        .and_then(|raw| raw.trim().parse::<u32>().ok())
        .unwrap_or(0)
}

/// How deep this process already is in a local exec chain.
pub(crate) fn current_exec_depth() -> u32 {
    depth_from(std::env::var(DEPTH_ENV).ok().as_deref())
}

fn depth_exceeded(depth: u32) -> bool {
    depth >= MAX_LOCAL_EXEC_DEPTH
}

/// The depth to stamp on a child, or an error when this process is already too
/// deep to start one.
pub(crate) fn check_exec_depth() -> Result<u32> {
    let depth = current_exec_depth();
    if depth_exceeded(depth) {
        return Err(anyhow!(
            "local exec refused: this process is already {depth} level(s) deep in a \
             local exec chain (limit {MAX_LOCAL_EXEC_DEPTH})"
        ));
    }
    Ok(depth + 1)
}

// ── Shell selection ─────────────────────────────────────────────────────────

/// Lowercased file name with a trailing `.exe` removed, so `pwsh.exe` and
/// `pwsh` classify the same way.
///
/// Both separators are accepted, and that is deliberate: `Path::file_name`
/// splits on the *host* separator only, so a Windows path reaching a Unix build
/// (a fixture in a test, or a profile written on another machine) would keep its
/// directories in the "file name" and every lookup would miss. The strings here
/// identify a shell binary, never a file this process opens, so treating `\` as
/// a separator everywhere describes them correctly on every host — and makes the
/// Git Bash selection testable without a Windows runner.
fn file_stem_lower(path: &Path) -> String {
    let raw = path.to_string_lossy();
    let name = raw
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    name.strip_suffix(".exe").unwrap_or(&name).to_string()
}

/// Which family a shell belongs to, judged from its binary name. Only used for
/// shells the scanner did not report, so the common path takes the scanner's own
/// classification instead of re-deriving it.
fn family_for(path: &Path) -> ShellFamily {
    match file_stem_lower(path).as_str() {
        "pwsh" | "pwsh-preview" | "powershell" => ShellFamily::PowerShell,
        "cmd" => ShellFamily::Cmd,
        _ => ShellFamily::Posix,
    }
}

#[cfg(windows)]
fn platform_fallback() -> PathBuf {
    PathBuf::from("cmd.exe")
}

#[cfg(unix)]
fn platform_fallback() -> PathBuf {
    PathBuf::from("/bin/sh")
}

fn shell_override() -> Option<PathBuf> {
    let raw = std::env::var(SHELL_ENV).ok()?;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(PathBuf::from(trimmed))
    }
}

/// Describe a requested shell, preferring the scanner's entry when it knows the
/// binary so the recorded path and family match what the terminal feature shows.
fn describe_shell(requested: &Path, installed: &[ShellInfo]) -> ShellInfo {
    let requested_stem = file_stem_lower(requested);
    if let Some(found) = installed.iter().find(|shell| {
        Path::new(&shell.path) == requested
            || file_stem_lower(Path::new(&shell.path)) == requested_stem
    }) {
        return found.clone();
    }
    ShellInfo {
        name: requested
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("shell")
            .to_string(),
        path: requested.to_string_lossy().into_owned(),
        family: family_for(requested),
    }
}

/// Resolve the shell for this exec.
///
/// Resolved per call rather than cached, on purpose: `AGENT2SSH_LOCAL_SHELL` has
/// to take effect without a restart, and that is also what lets the tests pin a
/// shell whose quoting rules they can assert on.
fn resolve_shell() -> ShellInfo {
    match shell_override() {
        Some(requested) => {
            let installed = list_shells();
            describe_shell(&requested, &installed)
        }
        None => default_shell().unwrap_or_else(|| describe_shell(&platform_fallback(), &[])),
    }
}

/// Resolve the default local shell without constructing a capture invocation.
/// A path explicitly selected by the operator must not silently turn into a
/// different executable with the same filename from the shell inventory.
pub fn interactive_shell_program() -> Result<PathBuf> {
    let program = shell_override().unwrap_or_else(|| PathBuf::from(resolve_shell().path));
    crate::shell_list::executable_path(&program)
        .ok_or_else(|| anyhow!("Local terminal shell unavailable: {}", program.display()))
}

// ── Named terminal environments ─────────────────────────────────────────────

/// A local terminal environment an agent can name by host id.
///
/// Addressed as `local:<id>` on the wire — see [`crate::types::LOCAL_ENV_PREFIX`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LocalEnvironment {
    /// Whatever the app would open as a terminal. Addressed as plain `local`.
    Default,
    /// PowerShell, preferring PowerShell 7 and falling back to Windows
    /// PowerShell. Aliases: `pwsh`, `powershell`.
    Pwsh,
    /// Windows `cmd.exe`.
    Cmd,
    /// The MSYS shell shipped with Git for Windows, so `git`, `grep`, `sed` and
    /// POSIX path handling behave as they do in Git Bash. Addressed as
    /// `gitbash`. On Windows the bare name `bash` is an alias for this; on
    /// macOS and Linux `bash` is the system shell, [`Self::Bash`].
    GitBash,
    /// A Visual Studio developer shell: MSVC's `cl.exe`/`link.exe` on `PATH` and
    /// `INCLUDE`/`LIB`/`LIBPATH` populated, so a compile works without the user
    /// having opened a developer prompt first. Aliases: `vs`, `vsdev`.
    VsDevShell,
    /// A WSL distribution, entered through its own login shell so the caller gets
    /// the distribution's `PATH`, profile and toolchains. Addressed as `local:wsl`
    /// for the default distribution, or `local:wsl:<distribution>` for a named
    /// one. Windows only, in practice.
    Wsl,
    /// The system `zsh`. The macOS login shell, and a named target on Linux.
    Zsh,
    /// The system `bash`. This is not Git Bash — that name is [`Self::GitBash`],
    /// and on Windows `bash` still resolves to it.
    Bash,
    /// The system POSIX `sh`.
    Sh,
    /// Debian and Ubuntu's `/bin/sh`, when it is Dash rather than Bash. A Linux
    /// target; macOS has no Dash.
    Dash,
}

impl LocalEnvironment {
    /// The ids a caller may name after `local:`, in the order an error message
    /// should list them.
    ///
    /// The set for this host's operating system. Windows names its consoles.
    /// macOS names zsh, bash and sh. Linux names bash, sh, dash and zsh.
    /// PowerShell is on every set because it installs on all three. `cmd`,
    /// `gitbash`, `vs` and `wsl` still parse off Windows, so a request for one
    /// fails later with the missing binary named.
    #[cfg(windows)]
    pub const SELECTABLE_IDS: &'static [&'static str] = &["pwsh", "cmd", "gitbash", "vs", "wsl"];

    #[cfg(target_os = "macos")]
    pub const SELECTABLE_IDS: &'static [&'static str] = &["zsh", "bash", "sh", "pwsh"];

    #[cfg(all(unix, not(target_os = "macos")))]
    pub const SELECTABLE_IDS: &'static [&'static str] = &["bash", "sh", "dash", "zsh", "pwsh"];

    /// The id that follows `local:` on the wire.
    pub const fn id(self) -> &'static str {
        match self {
            Self::Default => "local",
            Self::Pwsh => "pwsh",
            Self::Cmd => "cmd",
            Self::GitBash => "gitbash",
            Self::VsDevShell => "vs",
            Self::Wsl => "wsl",
            Self::Zsh => "zsh",
            Self::Bash => "bash",
            Self::Sh => "sh",
            Self::Dash => "dash",
        }
    }

    /// Parse the part after `local:`.
    ///
    /// Returns `None` for anything unrecognized instead of falling back to a
    /// shell: silently running a command in an environment the caller did not ask
    /// for is worse than refusing it, because the caller has no way to notice.
    pub fn from_id(id: &str) -> Option<Self> {
        match id.trim().to_ascii_lowercase().as_str() {
            "pwsh" | "powershell" => Some(Self::Pwsh),
            "cmd" => Some(Self::Cmd),
            "gitbash" => Some(Self::GitBash),
            // On Windows a bare `bash` has always meant Git Bash. On macOS and
            // Linux it is the system bash; Git Bash keeps the explicit name.
            "bash" => Some(bash_environment()),
            "vs" | "vsdev" => Some(Self::VsDevShell),
            "wsl" => Some(Self::Wsl),
            "zsh" => Some(Self::Zsh),
            "sh" => Some(Self::Sh),
            "dash" => Some(Self::Dash),
            _ => None,
        }
    }

    /// Whether a command this environment interprets is bash, so the risk
    /// classifier — which parses bash — reads the same language.
    ///
    /// `local:wsl` counts: the id enters a Unix shell inside the distribution.
    /// `GitBash` counts for the same reason, and so do the system POSIX shells
    /// (`zsh`, `bash`, `sh`, `dash`). The Windows consoles do not, and that is
    /// the whole point of the question.
    pub const fn is_bash_compatible(self) -> bool {
        matches!(
            self,
            Self::Default
                | Self::GitBash
                | Self::Wsl
                | Self::Zsh
                | Self::Bash
                | Self::Sh
                | Self::Dash
        )
    }

    /// How this environment is described in prose and in error messages.
    pub const fn label(self) -> &'static str {
        match self {
            Self::Default => "the default shell",
            Self::Pwsh => "PowerShell",
            Self::Cmd => "cmd.exe",
            Self::GitBash => "Git Bash",
            Self::VsDevShell => "the Visual Studio developer shell",
            Self::Wsl => "a WSL distribution",
            Self::Zsh => "zsh",
            Self::Bash => "bash",
            Self::Sh => "sh",
            Self::Dash => "dash",
        }
    }
}

/// What the bare name `bash` means on this host.
///
/// Windows has no system bash that runs commands: `bash.exe` on PATH is Git
/// Bash or a WSL launcher, and the name has meant Git Bash since the
/// environment existed. macOS and Linux have a real `/bin/bash`.
#[cfg(windows)]
const fn bash_environment() -> LocalEnvironment {
    LocalEnvironment::GitBash
}

#[cfg(not(windows))]
const fn bash_environment() -> LocalEnvironment {
    LocalEnvironment::Bash
}

#[cfg(windows)]
const WSL_HINT: &str = ", a WSL distribution as 'local:wsl:<distribution>'";

#[cfg(not(windows))]
const WSL_HINT: &str = "";

/// A local environment as requested, decoded from a `local[:...]` host id.
///
/// The distribution is carried beside the kind rather than inside the enum,
/// because it is data rather than a variant: every WSL distribution is the same
/// environment under a different name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalEnvironmentRequest {
    pub environment: LocalEnvironment,
    /// The WSL distribution to enter. `None` means WSL's default distribution,
    /// and it is only ever set for [`LocalEnvironment::Wsl`].
    pub distro: Option<String>,
}

impl LocalEnvironmentRequest {
    const fn plain(environment: LocalEnvironment) -> Self {
        Self {
            environment,
            distro: None,
        }
    }
}

/// The environment a local host id names, plus anything the id parameterizes.
///
/// The caller must already have established that `host` is a local id (see
/// [`crate::types::is_local_host`]); this only decodes what follows the colon.
pub fn environment_for_host(host: &str) -> Result<LocalEnvironmentRequest> {
    let Some(id) = host.strip_prefix(crate::types::LOCAL_ENV_PREFIX) else {
        return Ok(LocalEnvironmentRequest::plain(LocalEnvironment::Default));
    };

    let (kind, argument) = match id.split_once(':') {
        Some((kind, argument)) => (kind, Some(argument)),
        None => (id, None),
    };
    let environment = LocalEnvironment::from_id(kind).ok_or_else(|| {
        anyhow!(
            "unknown local environment '{kind}': expected one of {}{WSL_HINT}, or a container \
             as 'local:<runtime>:<container-id>' (runtime: {})",
            LocalEnvironment::SELECTABLE_IDS.join(", "),
            ContainerRuntime::ALL
                .iter()
                .map(|runtime| runtime.id())
                .collect::<Vec<_>>()
                .join("/")
        )
    })?;

    match (environment, argument) {
        (LocalEnvironment::Wsl, None) => Ok(LocalEnvironmentRequest::plain(environment)),
        (LocalEnvironment::Wsl, Some("")) => Err(anyhow!(
            "'local:wsl:' names no distribution: use 'local:wsl' for the default one, or \
             'local:wsl:<distribution>' for a specific one"
        )),
        (LocalEnvironment::Wsl, Some(distro)) => Ok(LocalEnvironmentRequest {
            environment,
            distro: Some(distro.to_string()),
        }),
        // A suffix is only meaningful where something can consume it. Refusing
        // beats ignoring it, which would leave `local:cmd:ls` looking as though it
        // had asked for something.
        (_, Some(argument)) => Err(anyhow!(
            "'{}' takes no argument, but got '{argument}'",
            environment.id()
        )),
        // With no argument it is simply itself. `from_id` never yields `Default` —
        // that environment is addressed by the absence of a suffix, handled before
        // this match — so this arm exists only to keep the match total.
        (_, None) => Ok(LocalEnvironmentRequest::plain(environment)),
    }
}

/// A resolved environment: the binary to spawn, how it wants to be told to run a
/// command, and whatever has to happen inside that environment first.
#[derive(Debug, Clone)]
pub(crate) struct EnvironmentPlan {
    pub(crate) program: PathBuf,
    /// Arguments that come before any command, e.g. WSL's `-d <distribution>`
    /// or a container's `exec <id> <shell>`.
    pub(crate) prefix: Vec<String>,
    pub(crate) style: CommandStyle,
    /// Setup that runs in the same environment before the command, e.g. Visual
    /// Studio's developer-shell bootstrap. `None` for a plain shell.
    pub(crate) prelude: Option<String>,
    /// Whether the runner may forward a request's `stdin` payload. Containers
    /// run without `-i` — its stdin would be bound to a pipe this runner has
    /// no honest contract for — so a container request that carries stdin is
    /// refused by the caller rather than silently dropped.
    pub(crate) forwards_stdin: bool,
    /// Human label used in error messages.
    pub(crate) label: String,
    /// Process environment variables set on the spawned shell. Only a
    /// user-defined environment carries any; applied by [`apply_plan_context`]
    /// *before* the recursion-guard marker, so a definition cannot override it.
    pub(crate) env: Vec<(String, String)>,
    /// Directory the shell is spawned in. `None` inherits the daemon's.
    pub(crate) cwd: Option<PathBuf>,
    pub(crate) wsl_cd: Option<WslDirectory>,
}

impl EnvironmentPlan {
    /// Whether a risk verdict about this plan's command means what it says.
    ///
    /// See [`CommandStyle::classifier_reads_this_language`]. When this is
    /// `false` the classifier's answer is a bash verdict about a cmd.exe or
    /// PowerShell command line; callers must report it as unclassified rather
    /// than pass it off as authoritative.
    pub(crate) fn risk_is_classifiable(&self) -> bool {
        self.style.classifier_reads_this_language()
    }

    pub(crate) fn startup_directory(
        &self,
        context: &LocalLaunchContext,
    ) -> Option<LocalStartupDirectory> {
        let (path, namespace) = match &self.wsl_cd {
            Some(directory) => (
                directory.path.clone(),
                if directory.host_path { "host" } else { "wsl" },
            ),
            None => (self.cwd.as_ref()?.to_string_lossy().into_owned(), "host"),
        };
        Some(LocalStartupDirectory {
            path,
            namespace,
            source: if context.has_directory() {
                "request"
            } else {
                "environment"
            },
            stage: "before_shell_initialization",
        })
    }

    fn plain(shell: &ShellInfo) -> Self {
        Self {
            program: PathBuf::from(&shell.path),
            prefix: Vec::new(),
            style: CommandStyle::for_family(shell.family),
            prelude: None,
            forwards_stdin: true,
            label: shell.name.clone(),
            env: Vec::new(),
            cwd: None,
            wsl_cd: None,
        }
    }
}

/// A system POSIX shell addressed by its binary stem (`zsh`, `bash`, `sh`, `dash`).
fn posix_shell_plan(installed: &[ShellInfo], stem: &str) -> Result<EnvironmentPlan> {
    shell_with_stem(installed, &[stem])
        .map(|shell| EnvironmentPlan::plain(&shell))
        .ok_or_else(|| anyhow!("{stem} is not installed on this machine"))
}

/// The first installed shell whose binary stem is one of `stems`, in the order
/// `stems` gives them — so callers express preference by ordering, not by
/// hoping the scanner did.
fn shell_with_stem(installed: &[ShellInfo], stems: &[&str]) -> Option<ShellInfo> {
    stems.iter().find_map(|stem| {
        installed
            .iter()
            .find(|shell| file_stem_lower(Path::new(&shell.path)) == *stem)
            .cloned()
    })
}

/// Git Bash, preferred over any other `bash.exe`.
///
/// `bash.exe` also ships with WSL and with standalone MSYS installs, and those
/// are different animals: Git Bash is the one whose PATH carries the Git
/// utilities a caller would be asking for by name.
fn git_bash(installed: &[ShellInfo]) -> Option<ShellInfo> {
    installed
        .iter()
        .find(|shell| {
            file_stem_lower(Path::new(&shell.path)) == "bash"
                && shell.path.to_ascii_lowercase().contains("git")
        })
        .cloned()
        .or_else(|| {
            // A bare `bash.exe` on PATH is not necessarily a shell the caller
            // can run commands through: the app-execution-alias stub under
            // WindowsApps and the legacy `System32\bash.exe` are both WSL
            // launchers that print the "no distribution installed" banner and
            // exit instead of executing anything. Only a bash outside those
            // launchers may serve as a Git Bash substitute.
            shell_with_stem(installed, &["bash"]).filter(|shell| !is_wsl_bash_launcher(&shell.path))
        })
}

/// Whether a `bash.exe` path is one of the WSL launchers that masquerade as
/// POSIX shells on Windows.
///
/// Pure string matching on purpose: the two launcher locations are fixed by
/// Windows itself (`WindowsApps` holds the Store/alias reparse points, the
/// legacy launcher sits in `System32`), so no process spawning or filesystem
/// probing is needed to recognise them.
fn is_wsl_bash_launcher(path: &str) -> bool {
    let lower = path.replace('/', "\\").to_ascii_lowercase();
    lower.contains("\\windowsapps\\")
        || lower.ends_with("\\system32\\bash.exe")
        || lower.ends_with("\\syswow64\\bash.exe")
}

/// The MSVC architecture name for the host this build runs on.
///
/// Used for both `-Arch` and `-HostArch`: a developer shell is for building
/// natively, and choosing a cross target is the caller's decision rather than a
/// sensible default.
fn msvc_arch() -> &'static str {
    match std::env::consts::ARCH {
        "x86_64" => "x64",
        "aarch64" => "arm64",
        "x86" => "x86",
        other => other,
    }
}

/// Locate Visual Studio's developer-shell bootstrap script.
///
/// `vswhere.exe` is the supported way to ask where Visual Studio lives; the
/// version-directory probe behind it exists because a BuildTools-only install is
/// not always reported by an older `vswhere`, and BuildTools is exactly the
/// install a machine that only needs to compile things tends to have.
#[cfg(windows)]
fn find_vs_dev_shell_script() -> Option<PathBuf> {
    let program_files_x86 = std::env::var("ProgramFiles(x86)").ok()?;
    let root = Path::new(&program_files_x86).join("Microsoft Visual Studio");

    if let Some(install) = vs_install_path_from_vswhere(&root) {
        if let Some(script) = vs_dev_shell_script_in(&install) {
            return Some(script);
        }
    }

    // 18 is the version ship name for the release after 17; probe both rather
    // than deriving one from the other.
    for version in ["18", "17"] {
        for edition in ["BuildTools", "Community", "Professional", "Enterprise"] {
            if let Some(script) = vs_dev_shell_script_in(&root.join(version).join(edition)) {
                return Some(script);
            }
        }
    }
    None
}

#[cfg(not(windows))]
fn find_vs_dev_shell_script() -> Option<PathBuf> {
    None
}

#[cfg(windows)]
fn vs_install_path_from_vswhere(vs_root: &Path) -> Option<PathBuf> {
    let vswhere = vs_root.join("Installer").join("vswhere.exe");
    if !vswhere.is_file() {
        return None;
    }
    let output = crate::win_proc::no_window(Command::new(&vswhere))
        .args([
            "-latest",
            "-products",
            "*",
            "-requires",
            "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
            "-property",
            "installationPath",
        ])
        .stdin(Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let path = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if path.is_empty() {
        None
    } else {
        Some(PathBuf::from(path))
    }
}

/// Locate `VsDevShell.bat` under one Visual Studio install root.
///
/// Windows-only by construction — every caller is behind `#[cfg(windows)]` —
/// so the function is gated to match and does not compile (and cannot be
/// flagged dead) on other platforms.
#[cfg(windows)]
fn vs_dev_shell_script_in(install: &Path) -> Option<PathBuf> {
    let script = install
        .join("Common7")
        .join("Tools")
        .join("Launch-VsDevShell.ps1");
    script.is_file().then_some(script)
}

/// Build the plan for Visual Studio's developer shell.
///
/// MSVC needs `cl.exe`/`link.exe` on `PATH` plus `INCLUDE`/`LIB`/`LIBPATH`, and
/// Visual Studio's own bootstrap is the only supported way to get them. It sets
/// them as *process* environment variables, which is why calling it with `&`
/// inside the same PowerShell that then runs the command is enough — no
/// dot-sourcing needed — and `-SkipAutomaticLocation` keeps the caller's working
/// directory instead of moving to the install root.
fn vs_dev_shell_plan(installed: &[ShellInfo]) -> Result<EnvironmentPlan> {
    let script = vs_bootstrap_script()?;
    vs_dev_shell_plan_for_script(installed, &script)
}

fn vs_bootstrap_script() -> Result<PathBuf> {
    let script = find_vs_dev_shell_script().ok_or_else(|| {
        anyhow!(
            "Visual Studio developer shell not found: no Launch-VsDevShell.ps1 under a \
             Visual Studio installation (looked via vswhere, then the 18 and 17 \
             version directories)"
        )
    })?;
    Ok(script)
}

fn vs_dev_shell_plan_for_script(installed: &[ShellInfo], script: &Path) -> Result<EnvironmentPlan> {
    // The bootstrap is a PowerShell script, so it needs a PowerShell to run in.
    let shell =
        shell_with_stem(installed, &["pwsh", "pwsh-preview", "powershell"]).ok_or_else(|| {
            anyhow!("the Visual Studio developer shell needs PowerShell, which is not on PATH")
        })?;

    let arch = msvc_arch();
    let escaped = script.display().to_string().replace('\'', "''");
    Ok(EnvironmentPlan {
        program: PathBuf::from(&shell.path),
        prefix: Vec::new(),
        style: CommandStyle::for_family(shell.family),
        prelude: Some(format!(
            "& '{escaped}' -SkipAutomaticLocation -Arch {arch} -HostArch {arch}"
        )),
        forwards_stdin: true,
        label: format!("{} + Visual Studio developer shell", shell.name),
        env: Vec::new(),
        cwd: None,
        wsl_cd: None,
    })
}

/// Build the plan for entering a WSL distribution.
///
/// `--shell-type login` rather than a `/bin/sh -c` this crate picks: the entire
/// value of this environment is that the caller gets the *distribution's* own
/// environment — its `PATH`, its profile, its toolchains — and only WSL knows
/// which shell a given distribution uses or how to start it as a login shell.
///
/// A named distribution is deliberately not verified here. `wsl.exe` reports an
/// unknown one itself, with a better message than this crate could invent, and
/// checking the installed list would mean parsing the UTF-16 output of
/// `wsl.exe -l`.
fn wsl_plan(distro: Option<&str>, installed: &[ShellInfo]) -> Result<EnvironmentPlan> {
    let wsl = shell_with_stem(installed, &["wsl"]).ok_or_else(|| {
        anyhow!("WSL is not available: wsl.exe is not on PATH (install one with 'wsl --install')")
    })?;

    Ok(EnvironmentPlan {
        program: PathBuf::from(&wsl.path),
        prefix: match distro {
            Some(distro) => vec!["-d".to_string(), distro.to_string()],
            None => Vec::new(),
        },
        style: CommandStyle::WslLoginShell,
        prelude: None,
        forwards_stdin: true,
        label: match distro {
            Some(distro) => format!("WSL distribution '{distro}'"),
            None => "the default WSL distribution".to_string(),
        },
        env: Vec::new(),
        cwd: None,
        wsl_cd: None,
    })
}

/// Resolve a requested environment into something spawnable.
///
/// Resolved per call rather than cached: the shell scan has to see `PATH`
/// changes, and a Visual Studio installation can appear or be removed between
/// runs.
pub(crate) fn resolve_environment(request: LocalEnvironmentRequest) -> Result<EnvironmentPlan> {
    let LocalEnvironmentRequest {
        environment,
        distro,
    } = request;

    // The default shell has its own resolution path — the explicit override, then
    // the terminal feature's own preference — so it does not need the scan the
    // named environments do.
    if let LocalEnvironment::Default = environment {
        let shell = resolve_shell();
        // `wsl.exe` is not a shell. It launches a distribution, and a command
        // handed to it through some shell flag this crate chose would never reach
        // that distribution's environment — which is the one thing the caller
        // wanted. Point at the environment that does this properly instead of
        // running something that cannot work.
        if file_stem_lower(Path::new(&shell.path)) == "wsl" {
            return Err(anyhow!(
                "'{}' is not a shell: use 'local:wsl' (or 'local:wsl:<distribution>') so the \
                 command runs in a distribution's own login shell",
                shell.path
            ));
        }
        return Ok(EnvironmentPlan::plain(&shell));
    }

    resolve_environment_from_shells(environment, distro.as_deref(), &list_shells())
}

fn resolve_environment_from_shells(
    environment: LocalEnvironment,
    distro: Option<&str>,
    installed: &[ShellInfo],
) -> Result<EnvironmentPlan> {
    match environment {
        LocalEnvironment::Pwsh => {
            shell_with_stem(installed, &["pwsh", "pwsh-preview", "powershell"])
                .map(|shell| EnvironmentPlan::plain(&shell))
                .ok_or_else(|| anyhow!("no PowerShell found on PATH"))
        }
        LocalEnvironment::Cmd => shell_with_stem(installed, &["cmd"])
            .map(|shell| EnvironmentPlan::plain(&shell))
            .ok_or_else(|| anyhow!("cmd.exe not found on PATH")),
        LocalEnvironment::GitBash => git_bash(installed)
            .map(|shell| EnvironmentPlan::plain(&shell))
            .ok_or_else(|| {
                anyhow!(
                    "Git Bash not found: no usable bash.exe on PATH, in Git's install \
                         locations or in the Git for Windows registry entry"
                )
            }),
        LocalEnvironment::VsDevShell => vs_dev_shell_plan(installed),
        LocalEnvironment::Wsl => wsl_plan(distro, installed),
        LocalEnvironment::Zsh => posix_shell_plan(installed, "zsh"),
        LocalEnvironment::Bash => posix_shell_plan(installed, "bash"),
        LocalEnvironment::Sh => posix_shell_plan(installed, "sh"),
        LocalEnvironment::Dash => posix_shell_plan(installed, "dash"),
        // Returned before the scan. Kept so the match stays total and a future
        // variant cannot silently inherit another environment's behaviour.
        LocalEnvironment::Default => Ok(EnvironmentPlan::plain(&resolve_shell())),
    }
}

// ── Container capture exec ──────────────────────────────────────────────────

/// Decode a `local:<runtime>:<container-id>` host id into the runtime it names.
///
/// `Some` only when the first segment after `local:` is a *runtime* id and a
/// container id follows; everything else — `local`, `local:pwsh`,
/// `local:wsl:Ubuntu` — belongs to the shell environments. A runtime id that
/// is not a runtime (`local:pwsx:abc`) decodes to `None` here and is refused by
/// the environment path with the full list of what *is* selectable.
fn container_target_for_host(host: &str) -> Option<(ContainerRuntime, &str)> {
    let rest = host.strip_prefix(crate::types::LOCAL_ENV_PREFIX)?;
    let (kind, container_id) = rest.split_once(':')?;
    let runtime = ContainerRuntime::from_id(kind)?;
    Some((runtime, container_id))
}

/// Longest accepted container name or id, and the characters one may contain.
///
/// Every runtime here restricts names to `[A-Za-z0-9][A-Za-z0-9_.-]*` (Docker's
/// own rule; Apple ids are UUIDs and wslc follows Docker), so the check costs
/// nothing real while making a container reference unrepresentable as anything
/// but a container reference.
const MAX_CONTAINER_ID_LEN: usize = 128;

fn validate_container_id(container_id: &str) -> Result<()> {
    if container_id.is_empty()
        || container_id.len() > MAX_CONTAINER_ID_LEN
        || !container_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
    {
        return Err(anyhow!(
            "invalid container id '{container_id}': expected at most {MAX_CONTAINER_ID_LEN} \
             characters from [A-Za-z0-9._-]"
        ));
    }
    Ok(())
}

/// Build the plan for running one command inside a container.
///
/// The container CLI is spawned on this machine — `docker exec <id> /bin/sh -c
/// <command>` in the non-TTY capture shape from
/// [`ContainerRuntime::exec_capture_args`] — so a container reuses this
/// module's spawn, timeout, process-tree and bounded-capture machinery
/// unchanged, and the only new logic is resolving which CLI and argv to spawn.
///
/// There is no prelude: a container's environment is whatever the image ships,
/// and inventing setup for it would be a second, unaudited way to establish an
/// environment.
fn container_plan(runtime: ContainerRuntime, container_id: &str) -> Result<EnvironmentPlan> {
    validate_container_id(container_id)?;
    let binary = runtime.resolve().ok_or_else(|| {
        anyhow!(
            "{} is not installed, so there is nothing to exec into: its CLI ({}) was not found \
             on PATH or in the known install locations",
            runtime.display_name(),
            runtime.binary_candidates().join(", ")
        )
    })?;
    Ok(EnvironmentPlan {
        program: binary,
        prefix: runtime.exec_capture_args(container_id, CONTAINER_SHELL),
        style: CommandStyle::PosixDashC,
        prelude: None,
        forwards_stdin: false,
        label: format!("{} container {container_id}", runtime.display_name()),
        env: Vec::new(),
        cwd: None,
        wsl_cd: None,
    })
}

/// Resolve whatever a local host id names — a shell environment or a container
/// — into something spawnable.
///
/// This is the one resolution entry callers should use: it keeps the refusal
/// rules in one place (an unknown name is refused and listed, never defaulted)
/// whether the name selected a shell or a container.
/// Whether a risk verdict about a command for `host` means what it says, using
/// only the host id — for paths that cannot resolve a plan (a refusal that
/// happens *because* the environment is unusable).
///
/// Resolving the plan here would make the caller's error path fail differently
/// from its success path, so this answers from the id and, for a user-defined
/// environment, from its declared base. An id it cannot place is treated as
/// classifiable: the uncertainty is about a name that will be refused anyway,
/// and guessing "unclassified" would put the flag on entries that never named a
/// language at all.
pub fn host_risk_is_classifiable(host: &str) -> bool {
    if container_target_for_host(host).is_some() {
        // A container capture exec runs `/bin/sh -c`, so the classifier reads
        // the right language.
        return true;
    }
    let registry = local_environments::current();
    if let Some(kind) = host
        .strip_prefix(crate::types::LOCAL_ENV_PREFIX)
        .and_then(|rest| {
            rest.split_once(':')
                .map_or(Some(rest), |(kind, _)| Some(kind))
        })
    {
        if let Some(environment) = registry.get(kind) {
            return environment.base.is_bash_compatible();
        }
        if let Some(environment) = LocalEnvironment::from_id(kind) {
            return environment.is_bash_compatible();
        }
        // A `local:` id nothing defines. It will be refused by name when it is
        // used, so the answer here cannot change what runs — but it *is* a local
        // target, and calling it classifiable would be asserting something about
        // a shell that does not exist.
        return true;
    }

    if crate::types::is_local_host(host) {
        // Plain `local`: whatever the app would open as a terminal, which on
        // Unix is a POSIX shell and on Windows is not.
        return !cfg!(windows);
    }

    // Anything else is an SSH host alias, which this function knows nothing
    // about. It must not inherit the Windows answer above: a remote command is
    // classified in whatever language the remote shell reads, and flagging every
    // SSH exec on Windows as unclassified would make the flag meaningless.
    true
}

/// Request-specific startup options for local execution and resident opens.
/// Paths are interpreted on the daemon host unless explicitly marked as WSL.
#[derive(Debug, Clone, Default, serde::Deserialize, serde::Serialize)]
pub struct LocalLaunchContext {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wsl_cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub program: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_program: Option<String>,
}

impl LocalLaunchContext {
    pub fn has_directory(&self) -> bool {
        self.cwd.is_some() || self.wsl_cwd.is_some()
    }

    pub fn has_program_constraint(&self) -> bool {
        self.program.is_some() || self.expected_program.is_some()
    }

    pub fn required_capabilities(&self, cwd_capability: &'static str) -> [Option<&'static str>; 2] {
        [
            self.has_directory().then_some(cwd_capability),
            self.has_program_constraint()
                .then_some(LOCAL_ENVIRONMENT_INFO_CAPABILITY),
        ]
    }
}

/// The selected launch path, before shell profiles or an environment prelude.
/// A WSL launch can be specified in either host or distribution coordinates.
#[derive(Debug, Clone, serde::Serialize)]
pub struct LocalStartupDirectory {
    pub path: String,
    pub namespace: &'static str,
    pub source: &'static str,
    pub stage: &'static str,
}

#[derive(Debug, Clone)]
pub(crate) struct WslDirectory {
    pub(crate) path: String,
    pub(crate) host_path: bool,
}

pub const LOCAL_EXEC_CWD_CAPABILITY: &str = "local.exec.cwd";
pub const RESIDENT_CWD_CAPABILITY: &str = "resident.cwd";
pub const LOCAL_ENVIRONMENT_INFO_CAPABILITY: &str = "local.exec.environment_info";

pub(crate) fn resolve_plan_for_host(host: &str) -> Result<EnvironmentPlan> {
    resolve_plan_for_host_with_context(host, &LocalLaunchContext::default())
}

pub(crate) fn resolve_plan_for_host_with_context(
    host: &str,
    context: &LocalLaunchContext,
) -> Result<EnvironmentPlan> {
    if context.cwd.is_some() && context.wsl_cwd.is_some() {
        anyhow::bail!("cwd and wsl_cwd are mutually exclusive");
    }
    if let Some((runtime, container_id)) = container_target_for_host(host) {
        if context.has_directory() {
            anyhow::bail!("cwd and wsl_cwd are not supported for container execution");
        }
        if context.has_program_constraint() {
            return Err(LocalProgramError::new(
                LocalProgramErrorCode::LocalProgramUnsupported,
                context,
            )
            .into());
        }
        return container_plan(runtime, container_id);
    }
    Ok(resolve_local_launch(host, context)?.plan)
}

pub(crate) use launch_environment::resolve_local_launch;
pub(crate) mod task_capture;
pub use task_capture::{
    resolve_local_task_launch, LocalTaskInterruption, LocalTaskLaunch, LocalTaskStop,
    LOCAL_TASKS_CAPABILITY,
};

fn apply_launch_directory(plan: &mut EnvironmentPlan, context: &LocalLaunchContext) -> Result<()> {
    if context.cwd.is_some() && context.wsl_cwd.is_some() {
        anyhow::bail!("cwd and wsl_cwd are mutually exclusive");
    }
    if let Some(cwd) = &context.cwd {
        let path = PathBuf::from(cwd);
        if !path.is_absolute() {
            anyhow::bail!("cwd '{cwd}' must be an absolute path on the target machine");
        }
        plan.cwd = Some(path);
        if plan.style == CommandStyle::WslLoginShell {
            validate_plan_directory(&plan)?;
            plan.wsl_cd = Some(WslDirectory {
                path: cwd.clone(),
                host_path: true,
            });
            plan.cwd = None;
        }
        #[cfg(windows)]
        if plan.style == CommandStyle::CmdSlashC
            && matches!(
                plan.cwd.as_deref().and_then(|path| path.components().next()),
                Some(std::path::Component::Prefix(prefix))
                    if matches!(prefix.kind(), std::path::Prefix::UNC(..) | std::path::Prefix::VerbatimUNC(..))
            )
        {
            anyhow::bail!("cmd.exe does not support a UNC working directory: '{cwd}'");
        }
    }
    if let Some(directory) = &context.wsl_cwd {
        if plan.style != CommandStyle::WslLoginShell {
            anyhow::bail!("wsl_cwd is only supported for WSL environments");
        }
        if !directory.starts_with('/') || directory.contains('\0') {
            anyhow::bail!("wsl_cwd '{directory}' must be an absolute WSL path");
        }
        plan.wsl_cd = Some(WslDirectory {
            path: directory.clone(),
            host_path: false,
        });
        plan.cwd = None;
    }
    validate_plan_directory(plan)
}

/// Resolve a non-container exec target against the same registry snapshot as
/// its catalog row. A reload during enumeration applies to the next request.
pub(crate) fn resolve_registered_plan(
    host: &str,
    registry: &local_environments::EnvironmentRegistry,
) -> Result<EnvironmentPlan> {
    launch_environment::resolve_registered_launch(
        host,
        registry,
        &LocalLaunchContext::default(),
        false,
    )
    .map(|launch| launch.plan)
}

fn registered_environment<'a>(
    host: &str,
    registry: &'a local_environments::EnvironmentRegistry,
) -> Result<(LocalEnvironmentRequest, Option<&'a CustomEnvironment>)> {
    // `environments.toml` is consulted only for a name no built-in owns:
    // `is_reserved_id` is also what stops a definition from taking one, so a
    // rejected `pwsh` entry can never shadow `local:pwsh`.
    let kind = host
        .strip_prefix(crate::types::LOCAL_ENV_PREFIX)
        .map(|rest| rest.split_once(':').map_or(rest, |(kind, _)| kind));
    if let Some(kind) = kind.filter(|kind| !local_environments::is_reserved_id(kind)) {
        if let Some(reason) = registry.blocking_rejection(kind) {
            return Err(anyhow!(
                "environment '{kind}' is defined in {ENVIRONMENTS_FILE} but was rejected: {reason}"
            ));
        }
        if let Some(environment) = registry.get(kind) {
            // Same rule as the built-ins: a suffix nothing can consume is
            // refused rather than left looking as though it had asked for
            // something.
            if let Some((_, argument)) = host
                .strip_prefix(crate::types::LOCAL_ENV_PREFIX)
                .and_then(|rest| rest.split_once(':'))
            {
                return Err(anyhow!("'{kind}' takes no argument, but got '{argument}'"));
            }
            return Ok((
                LocalEnvironmentRequest {
                    environment: environment.base,
                    distro: environment.distro.clone(),
                },
                Some(environment),
            ));
        }
    }

    environment_for_host(host)
        .map(|request| (request, None))
        .map_err(|error| match kind {
            Some(kind) => registry.annotate_unknown(kind, error),
            None => error,
        })
}

/// Validate the final directory after applying request overrides. A configured
/// directory can disappear between requests and an explicit directory can
/// replace it even when the configured one is unavailable.
fn validate_plan_directory(plan: &EnvironmentPlan) -> Result<()> {
    if let Some(cwd) = &plan.cwd {
        if !cwd.is_dir() {
            anyhow::bail!(
                "{}: working directory '{}' does not exist or is not a directory",
                plan.label,
                cwd.display()
            );
        }
    }
    Ok(())
}

/// Layer a definition over its resolved base. Pure, so the composition rules can
/// be tested without a shell installed.
///
/// The definition's prelude runs *after* the base's own setup: the Visual Studio
/// bootstrap has to put `cl.exe` on `PATH` before a prelude that calls it.
fn layer_custom_environment(
    mut plan: EnvironmentPlan,
    environment: &CustomEnvironment,
) -> EnvironmentPlan {
    plan.prelude = match (plan.prelude.take(), environment.prelude.as_deref()) {
        (Some(base), Some(own)) => Some(format!("{base}{}{own}", plan.style.prelude_separator())),
        (Some(base), None) => Some(base),
        (None, own) => own.map(str::to_string),
    };
    plan.env = environment.env.clone();
    plan.cwd = environment.cwd.clone();
    plan.label = format!("environment '{}' ({})", environment.id, plan.label);
    plan
}

/// Apply a plan's working directory and variables to a command about to be
/// spawned. Shared by the one-shot path and `resident_session`.
///
/// Callers set [`DEPTH_ENV`] *after* this, so the recursion guard always wins
/// over anything a definition carries.
pub(crate) fn apply_plan_context(process: &mut Command, plan: &EnvironmentPlan) {
    process.envs(plan.env.iter().map(|(name, value)| (name, value)));
    if let Some(cwd) = &plan.cwd {
        process.current_dir(cwd);
    }
}

/// How a binary wants to be told to run one command string.
///
/// Separate from [`ShellFamily`] because they answer different questions: a
/// family says what a shell *is*, this says how to invoke the thing being
/// spawned. WSL is what forces the distinction — `wsl.exe` is not a shell, and
/// the command has to reach the distribution's own login shell instead of a `-c`
/// flag this crate picked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CommandStyle {
    /// `-c <command>` — a POSIX shell.
    PosixDashC,
    /// `/D /C <command>`, appended verbatim: cmd.exe does not parse its command
    /// line by the MSVCRT rules `Command` quotes for.
    CmdSlashC,
    /// `-Command <command>`, behind the flags that keep a user profile out of it.
    PowerShellCommand,
    /// `--shell-type login sh -c <command>` — WSL establishes the distribution's
    /// login environment and then runs the command string in the distribution's
    /// `/bin/sh`.
    ///
    /// The shell has to be named explicitly. `wsl.exe` does not run its
    /// arguments through a shell: with no shell named, `--shell-type login
    /// "echo hi"` hands the *whole string* to the login shell as one executable
    /// name, so it fails with `echo hi: command not found` — every multi-word
    /// command, which is to say nearly all of them. `--shell-type login` stays
    /// because it is what establishes the profile (`/etc/profile.d`, the
    /// distribution's `PATH`), and the shell it starts is an outer one whose
    /// environment this command inherits.
    ///
    /// `/bin/sh` rather than `bash`: it is the one interpreter a Linux
    /// distribution is required to provide (Alpine ships `ash`, not `bash`), and
    /// it is the same shell [`Self::PosixDashC`] reaches for on a Unix host. The
    /// cost is that bash-only syntax has to be spelled `bash -c '...'` by the
    /// caller, which is documented in `docs/guides/configuration-guide.md`.
    WslLoginShell,
}

impl CommandStyle {
    /// The flags between the environment's prefix and the command, and whether
    /// the command must be appended verbatim rather than as a quoted argument.
    fn invocation(self, command: &str) -> (Vec<String>, bool) {
        match self {
            Self::PosixDashC => (vec!["-c".into(), command.into()], false),
            // `/D` skips the AutoRun script, so a machine-wide `cmd /AutoRun`
            // hook cannot inject into a command this app authorized.
            Self::CmdSlashC => (vec!["/D".into(), "/C".into()], true),
            Self::PowerShellCommand => (
                vec![
                    "-NoLogo".into(),
                    "-NoProfile".into(),
                    "-NonInteractive".into(),
                    "-Command".into(),
                    command.into(),
                ],
                false,
            ),
            Self::WslLoginShell => (
                vec![
                    "--shell-type".into(),
                    "login".into(),
                    // The shell is named so the command string reaches a shell at
                    // all; see the variant's doc for why omitting it breaks every
                    // multi-word command.
                    WSL_SHELL.into(),
                    "-c".into(),
                    command.into(),
                ],
                false,
            ),
        }
    }

    /// How a setup step is chained in front of the command.
    fn prelude_separator(self) -> &'static str {
        match self {
            // `;` is not a separator in cmd, so a cmd setup has to be chained.
            Self::CmdSlashC => " && ",
            Self::PosixDashC | Self::PowerShellCommand | Self::WslLoginShell => "; ",
        }
    }

    fn for_family(family: ShellFamily) -> Self {
        match family {
            ShellFamily::Posix => Self::PosixDashC,
            ShellFamily::Cmd => Self::CmdSlashC,
            ShellFamily::PowerShell => Self::PowerShellCommand,
        }
    }

    /// Whether the risk classifier reads the language this style interprets.
    ///
    /// `core::classify_risk` parses **bash**. Run over another language it
    /// answers about that other language, and it is wrong in both directions:
    /// measured, `$env:FOO = 'bar'` comes back `high` while
    /// `Remove-Item -Recurse -Force` and `del /s /q` come back `low`. A verdict
    /// that is wrong both ways is worse than none, because it is acted on — the
    /// approval policy, the execution gate and the audit trail all treat it as a
    /// fact about the command.
    ///
    /// `local:wsl` is the non-obvious case: the id selects a *Unix* shell
    /// (`sh -c` inside the distribution), so the classifier reads the right
    /// language there even though the host is Windows. What decides this is the
    /// interpreter the command reaches, not the OS the daemon runs on.
    pub(crate) fn classifier_reads_this_language(self) -> bool {
        matches!(self, Self::PosixDashC | Self::WslLoginShell)
    }
}

/// Join an environment's setup with the command so both run in one shell.
///
/// The separator keeps the caller's command running even if the setup only
/// warned — the setup itself is resolved and checked before we get here, so an
/// environment that cannot be built is a refusal rather than a silently
/// unapplied shell.
fn with_prelude(plan: &EnvironmentPlan, command: &str) -> String {
    match &plan.prelude {
        None => command.to_string(),
        Some(prelude) => format!("{prelude}{}{command}", plan.style.prelude_separator()),
    }
}

fn build_command(plan: &EnvironmentPlan, command: &str) -> Command {
    let command = with_prelude(plan, command);
    if let Some(mut process) = wsl_startup_process(plan, Some(&command)) {
        configure_process_group(&mut process);
        apply_plan_context(&mut process, plan);
        return process;
    }
    let (args, raw_command) = plan.style.invocation(&command);
    let mut process = Command::new(&plan.program);
    // WSL's `-d <distribution>` and anything like it lands here, ahead of the
    // style's own flags.
    process.args(&plan.prefix);
    process.args(&args);
    if raw_command {
        // cmd.exe does not parse its command line by the MSVCRT rules `Command`
        // applies when it quotes an argument, so an embedded quote — `echo "hi
        // there"` — would reach cmd as `\"` and be echoed literally. Handing cmd
        // the command verbatim is what keeps such commands byte-exact.
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            process.raw_arg(&command);
        }
        #[cfg(not(windows))]
        process.arg(&command);
    }
    configure_process_group(&mut process);
    apply_plan_context(&mut process, plan);
    process
}

/// WSL's native --cd warns and proceeds when chdir fails. Gate the startup
/// inside the selected distribution instead. The directory and optional
/// command cross the launch boundary as arguments, and login initialization
/// begins only after entering the directory.
pub(crate) fn wsl_startup_process(
    plan: &EnvironmentPlan,
    command: Option<&str>,
) -> Option<Command> {
    let directory = plan.wsl_cd.as_ref()?;
    let starter = r#"
directory=$2
fail() { printf "Agent2SSH could not enter WSL working directory '%s'\n" "$2" >&2; exit 125; }
if [ "$1" = host ]; then
    directory=$(wslpath -a -u "$2") || fail "$@"
fi
CDPATH= cd -- "$directory" || fail "$@"
shift 2
if [ "$#" -eq 0 ]; then
    exec "${SHELL:-/bin/sh}" -l
fi
export AGENT2SSH_WSL_START_COMMAND="$1"
exec "${SHELL:-/bin/sh}" -l -c 'exec sh -c '\''command=$AGENT2SSH_WSL_START_COMMAND; unset AGENT2SSH_WSL_START_COMMAND; exec sh -c "$command"'\'''
"#;
    let mut process = Command::new(&plan.program);
    process
        .args(&plan.prefix)
        .args(["--exec", "/bin/sh", "-c", starter, "agent2ssh-wsl-start"])
        .arg(if directory.host_path { "host" } else { "wsl" })
        .arg(&directory.path)
        .args(command);
    Some(process)
}

/// Put the child in its own process group so [`kill_process_tree`] can signal
/// the whole tree at once instead of just the shell.
///
/// Shared with `resident_session`, whose long-lived shells need the same
/// reclamation story.
#[cfg(unix)]
pub(crate) fn configure_process_group(process: &mut Command) {
    use std::os::unix::process::CommandExt;
    // `0` means "new group whose id is this child's pid".
    process.process_group(0);
}

#[cfg(windows)]
pub(crate) fn configure_process_group(process: &mut Command) {
    use std::os::windows::process::CommandExt;
    /// Children of this process must not inherit its console group, so a tree
    /// kill does not reach back into the app.
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    /// Keeps a console window from flashing up when the desktop app runs a
    /// command; stdio is piped in every case, so nothing is lost by it.
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    process.creation_flags(CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW);
}

/// Kill the child and everything it spawned.
///
/// SIGKILL rather than SIGTERM on Unix: the command has already blown its own
/// deadline, so asking politely would only add a second deadline to bound, and
/// the SSH path never had the choice at all.
///
/// Safe to call once the child has already been reaped — the process group
/// outlives its leader, so the group kill still reaches survivors.
///
/// Shared with `resident_session`: an exec that outlives its deadline there
/// kills the whole session, which is the same process-group problem.
#[cfg(unix)]
pub(crate) fn kill_process_tree(child: &mut Child) {
    let pid = child.id() as i32;
    // Negative pid targets the process group set up by `configure_process_group`.
    unsafe {
        libc::kill(-pid, libc::SIGKILL);
    }
    let _ = child.kill();
}

#[cfg(windows)]
pub(crate) fn kill_process_tree(child: &mut Child) {
    // `/T` walks the child tree, `/F` forces it. A Job Object would be the more
    // precise tool but has to be assigned at spawn time; this is the same
    // pid-based form the container path already uses.
    let _ = crate::win_proc::no_window(Command::new("taskkill"))
        .args(["/T", "/F", "/PID", &child.id().to_string()])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    let _ = child.kill();
}

// ── Execution ───────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Copy)]
enum ReaderStream {
    Stdout,
    Stderr,
}

/// Drain one stream to EOF on its own thread and hand the bounded result back.
///
/// The thread is deliberately detached — there is nothing useful to do with its
/// handle, because a reader that never sees EOF because a descendant is holding
/// the pipe open is released by the caller killing the process group, not by
/// anything this thread can decide on its own.
fn spawn_reader<R: Read + Send + 'static>(
    source: R,
    max_bytes: usize,
    stream: ReaderStream,
    sender: mpsc::Sender<(ReaderStream, BoundedCapture)>,
) {
    spawn_observed_reader(source, max_bytes, stream, None, move |capture, _| {
        let _ = sender.send((stream, capture));
    });
}

fn spawn_observed_reader<R: Read + Send + 'static>(
    mut source: R,
    max_bytes: usize,
    stream: ReaderStream,
    observer: Option<std::sync::Arc<dyn crate::embedded_ssh::ExecObserver>>,
    finish: impl FnOnce(BoundedCapture, bool) + Send + 'static,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        let mut capture = BoundedCapture::new(max_bytes);
        let mut buffer = [0u8; 8192];
        let complete = loop {
            match source.read(&mut buffer) {
                Ok(0) => break true,
                Ok(read) => {
                    let bytes = &buffer[..read];
                    capture.push(bytes);
                    if let Some(observer) = observer.as_ref() {
                        observer.output(matches!(stream, ReaderStream::Stderr), bytes);
                    }
                }
                Err(error) if error.kind() == ErrorKind::Interrupted => continue,
                Err(_) => break false,
            }
        };
        finish(capture, complete);
    })
}

fn write_child_input(child: &mut Child, stdin: Option<&[u8]>) {
    if let Some(mut sink) = child.stdin.take() {
        let payload = stdin.map(|data| data.to_vec());
        // A writer ends when the process closes its input or its tree is killed.
        thread::spawn(move || {
            if let Some(payload) = payload {
                let _ = sink.write_all(&payload);
            }
            let _ = sink.flush();
        });
    }
}

/// Collect both streams, killing the process group if a reader is stuck holding
/// a pipe that a descendant inherited.
fn collect_streams(
    receiver: mpsc::Receiver<(ReaderStream, BoundedCapture)>,
    reader_count: usize,
    max_bytes: usize,
    child: &mut Child,
) -> (BoundedCapture, BoundedCapture) {
    let mut stdout = BoundedCapture::new(max_bytes);
    let mut stderr = BoundedCapture::new(max_bytes);
    let mut received = 0;
    let mut released_pipes = false;

    while received < reader_count {
        match receiver.recv_timeout(STREAM_SETTLE_GRACE) {
            Ok((ReaderStream::Stdout, capture)) => {
                stdout = capture;
                received += 1;
            }
            Ok((ReaderStream::Stderr, capture)) => {
                stderr = capture;
                received += 1;
            }
            Err(mpsc::RecvTimeoutError::Timeout) if !released_pipes => {
                // The command is over but its output is still being held open by
                // a descendant (`sh -c 'server &'`). The command's output ended
                // when the command ended, so release the pipe instead of waiting
                // on a process the caller never asked to outlive the exec.
                released_pipes = true;
                kill_process_tree(child);
            }
            // Either a second grace elapsed or both senders are gone: report
            // what was captured rather than block the caller indefinitely.
            Err(mpsc::RecvTimeoutError::Timeout) => break,
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }

    (stdout, stderr)
}

/// Run `command` in a resolved local environment and capture both output
/// streams.
///
/// The plan is passed in rather than resolved here so that an environment which
/// cannot be built — no Git Bash installed, no Visual Studio found — is reported
/// where the caller can audit it, instead of surfacing as an I/O error from
/// inside this function.
///
/// `timeout_secs` bounds the command itself, starting once it has been spawned,
/// and `max_bytes` bounds each stream independently — the same contract
/// `embedded_ssh::run_command_capture` offers, so callers cannot tell the two
/// apart by their result shape.
pub(crate) fn run_local_command_capture(
    plan: &EnvironmentPlan,
    command: &str,
    stdin: Option<&[u8]>,
    timeout_secs: u64,
    max_bytes: usize,
    shutdown: Option<crate::ws_drain::ShutdownToken>,
) -> Result<CapturedExec> {
    if shutdown
        .as_ref()
        .is_some_and(|token| token.is_cancelled_now())
    {
        return Err(LocalExecShutdown.into());
    }
    let child_depth = check_exec_depth()?;

    let mut process = build_command(plan, command);
    process
        .env(DEPTH_ENV, child_depth.to_string())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = process.spawn().map_err(|error| {
        anyhow!(
            "failed to start {} for '{}': {error}",
            plan.label,
            plan.program.display()
        )
    })?;

    let (sender, receiver) = mpsc::channel();
    let mut readers = 0;
    if let Some(stream) = child.stdout.take() {
        spawn_reader(stream, max_bytes, ReaderStream::Stdout, sender.clone());
        readers += 1;
    }
    if let Some(stream) = child.stderr.take() {
        spawn_reader(stream, max_bytes, ReaderStream::Stderr, sender.clone());
        readers += 1;
    }
    // Dropping the last sender is what lets the receiver report `Disconnected`
    // once both readers are done.
    drop(sender);

    write_child_input(&mut child, stdin);

    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    let mut timed_out = false;
    let mut cancelled = false;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if shutdown
            .as_ref()
            .is_some_and(|token| token.is_cancelled_now())
        {
            cancelled = true;
            kill_process_tree(&mut child);
            break child.wait()?;
        }
        if Instant::now() >= deadline {
            timed_out = true;
            kill_process_tree(&mut child);
            break child.wait()?;
        }
        thread::sleep(POLL_INTERVAL);
    };

    let (stdout, stderr) = collect_streams(receiver, readers, max_bytes, &mut child);

    if cancelled {
        return Err(LocalExecShutdown.into());
    }
    if timed_out {
        return Err(LocalExecTimeout {
            timeout_secs,
            partial: crate::exec_capture::PartialCapture::from_captures(stdout, stderr),
        }
        .into());
    }

    Ok(CapturedExec {
        // A signalling death has no exit code on Unix, which is exactly what
        // `Option<i32>` is for — the SSH path reports `None` in the same case.
        exit_code: status.code(),
        truncated: stdout.truncated() || stderr.truncated(),
        dropped_bytes: stdout.dropped_bytes() + stderr.dropped_bytes(),
        stdout: stdout.into_bytes(),
        stderr: stderr.into_bytes(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn posix_shells_take_the_command_after_dash_c() {
        let (args, raw) = CommandStyle::PosixDashC.invocation("ls -la");
        assert_eq!(args, vec!["-c".to_string(), "ls -la".to_string()]);
        assert!(!raw);
    }

    #[test]
    fn powershell_suppresses_profile_and_logo_before_the_command() {
        let (args, raw) = CommandStyle::PowerShellCommand.invocation("Get-Date");
        assert_eq!(
            args,
            vec![
                "-NoLogo".to_string(),
                "-NoProfile".to_string(),
                "-NonInteractive".to_string(),
                "-Command".to_string(),
                "Get-Date".to_string(),
            ]
        );
        assert!(!raw);
    }

    #[test]
    fn cmd_takes_the_command_raw_after_slash_c() {
        // The command must not travel as an argument: cmd does not understand
        // MSVCRT quote escaping, so `echo "hi"` would arrive mangled.
        let (args, raw) = CommandStyle::CmdSlashC.invocation("echo \"hi there\"");
        assert_eq!(args, vec!["/D".to_string(), "/C".to_string()]);
        assert!(raw);
    }

    #[test]
    fn a_shell_family_still_maps_to_the_style_that_drives_it() {
        // The family answers "what is this shell", the style answers "how do I
        // invoke it". They agree for real shells, and diverge only for WSL, which
        // has no family of its own.
        assert_eq!(
            CommandStyle::for_family(ShellFamily::Posix),
            CommandStyle::PosixDashC
        );
        assert_eq!(
            CommandStyle::for_family(ShellFamily::Cmd),
            CommandStyle::CmdSlashC
        );
        assert_eq!(
            CommandStyle::for_family(ShellFamily::PowerShell),
            CommandStyle::PowerShellCommand
        );
    }

    #[test]
    fn binary_names_classify_across_platform_spellings() {
        // Forward slashes on purpose: `Path::file_name` treats them as
        // separators on Windows too, so these assertions hold on both platforms.
        assert_eq!(family_for(Path::new("pwsh.exe")), ShellFamily::PowerShell);
        assert_eq!(family_for(Path::new("/bin/sh")), ShellFamily::Posix);
        assert_eq!(
            family_for(Path::new("C:/Windows/System32/cmd.exe")),
            ShellFamily::Cmd
        );
        assert_eq!(family_for(Path::new("bash")), ShellFamily::Posix);
    }

    #[test]
    fn unknown_shells_are_classified_by_name_not_rejected() {
        let described = describe_shell(Path::new("/opt/custom/zsh"), &[]);
        assert_eq!(described.family, ShellFamily::Posix);
        assert_eq!(described.name, "zsh");
        assert_eq!(described.path, "/opt/custom/zsh");
    }

    #[test]
    fn known_shells_keep_the_scanners_own_description() {
        let installed = vec![ShellInfo {
            name: "PowerShell 7".into(),
            path: "/usr/bin/pwsh".into(),
            family: ShellFamily::PowerShell,
        }];
        let described = describe_shell(Path::new("pwsh"), &installed);
        assert_eq!(described.name, "PowerShell 7");
        assert_eq!(described.family, ShellFamily::PowerShell);
    }

    #[test]
    fn wsl_bash_launchers_are_recognised_by_path_shape() {
        // The two launcher locations Windows itself fixes: the Store
        // app-execution-alias reparse point and the legacy System32 launcher.
        // Both print "no distribution installed" instead of running a command.
        assert!(is_wsl_bash_launcher(
            r"C:\Users\So_Hi\AppData\Local\Microsoft\WindowsApps\bash.exe"
        ));
        assert!(is_wsl_bash_launcher(r"C:\Windows\System32\bash.exe"));
        // Real POSIX bashes must not be rejected: Git Bash lives under Program
        // Files, its portable sibling wherever the user unpacked it, and MSYS
        // installs under their own roots.
        assert!(!is_wsl_bash_launcher(r"C:\Program Files\Git\bin\bash.exe"));
        assert!(!is_wsl_bash_launcher(
            r"D:\tools\PortableGit\usr\bin\bash.exe"
        ));
        assert!(!is_wsl_bash_launcher("/usr/bin/bash"));
    }

    #[test]
    fn git_bash_prefers_the_git_flavoured_bash_over_a_path_stub() {
        let installed = vec![
            ShellInfo {
                name: "Bash".into(),
                path: r"C:\Users\So_Hi\AppData\Local\Microsoft\WindowsApps\bash.exe".into(),
                family: ShellFamily::Posix,
            },
            ShellInfo {
                name: "Git Bash".into(),
                path: r"C:\Program Files\Git\bin\bash.exe".into(),
                family: ShellFamily::Posix,
            },
        ];
        let picked = git_bash(&installed).expect("Git Bash must be picked");
        assert_eq!(picked.path, r"C:\Program Files\Git\bin\bash.exe");
    }

    #[test]
    fn git_bash_fallback_rejects_the_wsl_stub() {
        // Regression: the only bash.exe on PATH used to win the fallback even
        // when it was a WSL launcher that cannot execute anything.
        let installed = vec![ShellInfo {
            name: "Bash".into(),
            path: r"C:\Users\So_Hi\AppData\Local\Microsoft\WindowsApps\bash.exe".into(),
            family: ShellFamily::Posix,
        }];
        assert!(
            git_bash(&installed).is_none(),
            "a WSL launcher stub must not be served as Git Bash"
        );
    }

    #[test]
    fn git_bash_fallback_accepts_a_real_bash() {
        let installed = vec![ShellInfo {
            name: "Bash".into(),
            path: r"D:\msys64\usr\bin\bash.exe".into(),
            family: ShellFamily::Posix,
        }];
        let picked = git_bash(&installed).expect("a non-launcher bash must be served");
        assert_eq!(picked.path, r"D:\msys64\usr\bin\bash.exe");
    }

    #[test]
    fn depth_parsing_tolerates_junk_and_absence() {
        assert_eq!(depth_from(None), 0);
        assert_eq!(depth_from(Some("")), 0);
        assert_eq!(depth_from(Some("  ")), 0);
        assert_eq!(depth_from(Some("not-a-number")), 0);
        assert_eq!(depth_from(Some(" 2 ")), 2);
    }

    #[test]
    fn only_the_first_level_of_nesting_is_allowed() {
        assert!(!depth_exceeded(0));
        assert!(depth_exceeded(MAX_LOCAL_EXEC_DEPTH));
        assert!(depth_exceeded(MAX_LOCAL_EXEC_DEPTH + 5));
    }

    #[test]
    fn the_id_this_module_emits_classifies_as_local() {
        // The audit reader classifies a host string; this module is what writes
        // that string. If the two ever drifted, every local exec would be filed
        // as an SSH one.
        assert_eq!(
            crate::types::ExecTarget::from_host(LOCAL_TARGET_ID),
            crate::types::ExecTarget::Local
        );
    }

    #[test]
    fn environment_ids_round_trip_with_their_aliases() {
        for id in LocalEnvironment::SELECTABLE_IDS.iter().copied() {
            let environment = LocalEnvironment::from_id(id).expect("a selectable id must parse");
            assert_eq!(environment.id(), id, "id and parsing must agree");
        }
        assert_eq!(
            LocalEnvironment::from_id("powershell"),
            Some(LocalEnvironment::Pwsh)
        );
        // `bash` is Git Bash only on Windows. Elsewhere it is the system shell,
        // and Git Bash keeps the explicit id.
        #[cfg(windows)]
        assert_eq!(
            LocalEnvironment::from_id("bash"),
            Some(LocalEnvironment::GitBash)
        );
        #[cfg(not(windows))]
        assert_eq!(
            LocalEnvironment::from_id("bash"),
            Some(LocalEnvironment::Bash)
        );
        assert_eq!(
            LocalEnvironment::from_id("vsdev"),
            Some(LocalEnvironment::VsDevShell)
        );
        assert_eq!(
            LocalEnvironment::from_id("VS"),
            Some(LocalEnvironment::VsDevShell)
        );
    }

    /// macOS and Linux `local:bash` runs the system bash. Git Bash stays the
    /// explicit `local:gitbash` id, and that id still parses here so a request
    /// for it is refused by name rather than treated as an unknown environment.
    #[cfg(unix)]
    #[test]
    fn bash_on_unix_is_the_system_shell() {
        assert_eq!(
            LocalEnvironment::from_id("gitbash"),
            Some(LocalEnvironment::GitBash)
        );
        let plan = resolve_environment(LocalEnvironmentRequest::plain(LocalEnvironment::Bash))
            .expect("this host has a system bash");
        assert_eq!(file_stem_lower(&plan.program), "bash");
        assert!(plan.risk_is_classifiable());
        assert!(
            !plan.label.to_ascii_lowercase().contains("git"),
            "system bash was labeled as Git Bash: {}",
            plan.label
        );
    }

    #[test]
    fn an_unknown_environment_is_refused_and_lists_the_known_ones() {
        // Refused rather than defaulted to a shell: a caller that asked for an
        // environment it cannot have must not be handed a different one silently.
        assert_eq!(LocalEnvironment::from_id("nope"), None);
        assert_eq!(LocalEnvironment::from_id(""), None);

        let error = environment_for_host("local:nope").expect_err("must be refused");
        let message = error.to_string();
        assert!(message.contains("nope"), "message was {message}");
        for id in LocalEnvironment::SELECTABLE_IDS.iter().copied() {
            assert!(message.contains(id), "message omits '{id}': {message}");
        }
    }

    #[test]
    fn a_plain_local_host_is_the_default_environment() {
        assert_eq!(
            environment_for_host(LOCAL_TARGET_ID).unwrap(),
            LocalEnvironmentRequest::plain(LocalEnvironment::Default)
        );
        assert_eq!(
            environment_for_host("local:gitbash").unwrap(),
            LocalEnvironmentRequest::plain(LocalEnvironment::GitBash)
        );
    }

    #[test]
    fn a_distribution_is_only_accepted_where_something_can_use_it() {
        assert_eq!(
            environment_for_host("local:wsl").unwrap(),
            LocalEnvironmentRequest::plain(LocalEnvironment::Wsl)
        );
        assert_eq!(
            environment_for_host("local:wsl:Ubuntu-22.04").unwrap(),
            LocalEnvironmentRequest {
                environment: LocalEnvironment::Wsl,
                distro: Some("Ubuntu-22.04".to_string()),
            }
        );

        // An empty distribution names nothing, and a trailing argument on an
        // environment with no use for one has to be refused rather than ignored —
        // otherwise `local:cmd:ls` looks as though it asked for something.
        let empty = environment_for_host("local:wsl:").expect_err("must be refused");
        assert!(
            empty.to_string().contains("names no distribution"),
            "{empty}"
        );
        let stray = environment_for_host("local:cmd:ls").expect_err("must be refused");
        assert!(stray.to_string().contains("takes no argument"), "{stray}");
        assert!(stray.to_string().contains("cmd"), "{stray}");
    }

    #[test]
    fn the_wsl_plan_enters_the_distribution_through_its_login_shell() {
        let installed = vec![ShellInfo {
            name: "WSL".into(),
            path: "C:/Windows/System32/wsl.exe".into(),
            family: ShellFamily::Posix,
        }];

        let default = wsl_plan(None, &installed).expect("a plan");
        assert_eq!(default.prefix, Vec::<String>::new());
        // `--shell-type login` establishes the distribution's own profile and
        // `PATH`. The shell is named after it because `wsl.exe` execs its
        // remaining arguments instead of tokenizing them: without a shell, the
        // command string is looked up as one executable name and every
        // multi-word command dies with "echo hi: command not found".
        let (args, raw) = default.style.invocation("echo $PATH");
        assert_eq!(
            args,
            vec!["--shell-type", "login", "sh", "-c", "echo $PATH"]
        );
        assert!(!raw);

        let named = wsl_plan(Some("Ubuntu-22.04"), &installed).expect("a plan");
        assert_eq!(named.prefix, vec!["-d", "Ubuntu-22.04"]);
        assert!(named.label.contains("Ubuntu-22.04"));
    }

    /// The command has to stay a *single* argument behind `-c`. If the shell's
    /// own flags swallowed it as separate words, `echo hi` would reach `sh` as
    /// two arguments and `sh` would take `hi` as a script file to read.
    #[test]
    fn a_wsl_command_reaches_the_shell_as_one_argument() {
        let (args, _) = CommandStyle::WslLoginShell.invocation("echo hi; pwd");

        let separator = args
            .iter()
            .position(|arg| arg == "-c")
            .expect("a WSL command is passed through -c");
        assert_eq!(
            &args[separator + 1..],
            ["echo hi; pwd"],
            "everything after -c must be the one command string, got {args:?}"
        );
        // `-d <distribution>` is the prefix's job, so it must not be baked in
        // here where a named distribution would end up with two.
        assert!(!args.iter().any(|arg| arg == "-d"), "{args:?}");
    }

    /// A prelude is chained with `;` for this style, which `sh` reads as a
    /// statement separator — the same rule as a POSIX shell, unlike cmd's `&&`.
    #[test]
    fn a_wsl_prelude_is_chained_the_way_sh_reads_it() {
        assert_eq!(CommandStyle::WslLoginShell.prelude_separator(), "; ");
    }

    fn custom(prelude: Option<&str>, env: &[(&str, &str)]) -> CustomEnvironment {
        CustomEnvironment {
            id: "mine".into(),
            description: None,
            base: LocalEnvironment::Default,
            distro: None,
            cwd: Some(PathBuf::from("/work")),
            prelude: prelude.map(str::to_string),
            env: env
                .iter()
                .map(|(name, value)| (name.to_string(), value.to_string()))
                .collect(),
        }
    }

    fn base_plan(style: CommandStyle, prelude: Option<&str>) -> EnvironmentPlan {
        EnvironmentPlan {
            program: PathBuf::from("shell"),
            prefix: Vec::new(),
            style,
            prelude: prelude.map(str::to_string),
            forwards_stdin: true,
            label: "base".into(),
            env: Vec::new(),
            cwd: None,
            wsl_cd: None,
        }
    }

    #[test]
    fn a_custom_prelude_runs_after_the_bases_own_setup() {
        let layered = layer_custom_environment(
            base_plan(CommandStyle::PowerShellCommand, Some("& 'vs.ps1'")),
            &custom(Some("$env:X = '1'"), &[]),
        );
        // The bootstrap has to put the toolchain on PATH before anything of ours
        // calls it.
        assert_eq!(layered.prelude.as_deref(), Some("& 'vs.ps1'; $env:X = '1'"));

        let cmd = layer_custom_environment(
            base_plan(CommandStyle::CmdSlashC, None),
            &custom(Some("call venv\\activate.bat"), &[]),
        );
        assert_eq!(cmd.prelude.as_deref(), Some("call venv\\activate.bat"));

        let only_base = layer_custom_environment(
            base_plan(CommandStyle::PosixDashC, Some(". ./base.sh")),
            &custom(None, &[]),
        );
        assert_eq!(only_base.prelude.as_deref(), Some(". ./base.sh"));
    }

    #[test]
    fn a_custom_environment_carries_its_directory_variables_and_a_label() {
        let layered = layer_custom_environment(
            base_plan(CommandStyle::PosixDashC, None),
            &custom(None, &[("A", "1")]),
        );
        assert_eq!(layered.env, vec![("A".to_string(), "1".to_string())]);
        assert_eq!(layered.cwd, Some(PathBuf::from("/work")));
        assert!(layered.label.contains("mine") && layered.label.contains("base"));
    }

    #[test]
    fn plan_context_sets_variables_and_directory_on_the_command() {
        let mut plan = base_plan(CommandStyle::PosixDashC, None);
        plan.env = vec![("A2S_TEST_VAR".into(), "v".into())];
        plan.cwd = Some(PathBuf::from("/work"));
        let command = build_command(&plan, "true");
        let envs: Vec<_> = command.get_envs().collect();
        assert!(
            envs.iter()
                .any(|(name, value)| *name == "A2S_TEST_VAR" && *value == Some("v".as_ref())),
            "{envs:?}"
        );
        assert_eq!(command.get_current_dir(), Some(Path::new("/work")));
    }

    #[test]
    fn a_plain_environment_sets_neither() {
        let command = build_command(&base_plan(CommandStyle::PosixDashC, None), "true");
        assert_eq!(command.get_envs().count(), 0);
        assert_eq!(command.get_current_dir(), None);
    }

    #[test]
    fn a_prelude_is_joined_with_the_separator_its_shell_understands() {
        let plan = |style, prelude: Option<&str>| EnvironmentPlan {
            program: PathBuf::from("shell"),
            prefix: Vec::new(),
            style,
            prelude: prelude.map(str::to_string),
            forwards_stdin: true,
            label: "test".into(),
            env: Vec::new(),
            cwd: None,
            wsl_cd: None,
        };

        assert_eq!(
            with_prelude(&plan(CommandStyle::PowerShellCommand, None), "echo hi"),
            "echo hi"
        );
        // `;` for PowerShell, which is what the Visual Studio bootstrap needs so
        // the command still runs if the bootstrap only warned.
        assert_eq!(
            with_prelude(
                &plan(CommandStyle::PowerShellCommand, Some("& 'vs.ps1'")),
                "cl /?"
            ),
            "& 'vs.ps1'; cl /?"
        );
        // `;` is not a separator in cmd, so a cmd prelude has to be chained.
        assert_eq!(
            with_prelude(
                &plan(CommandStyle::CmdSlashC, Some("call vcvars64.bat")),
                "cl /?"
            ),
            "call vcvars64.bat && cl /?"
        );
        assert_eq!(
            with_prelude(&plan(CommandStyle::PosixDashC, Some(". ./env.sh")), "make"),
            ". ./env.sh; make"
        );
    }

    #[test]
    fn msvc_arch_maps_the_rust_names_to_the_ones_visual_studio_accepts() {
        // Getting this wrong means `-Arch` is rejected by the bootstrap script,
        // which surfaces as a developer shell that silently is not one.
        match std::env::consts::ARCH {
            "x86_64" => assert_eq!(msvc_arch(), "x64"),
            "aarch64" => assert_eq!(msvc_arch(), "arm64"),
            "x86" => assert_eq!(msvc_arch(), "x86"),
            other => assert_eq!(msvc_arch(), other),
        }
    }

    #[cfg(windows)]
    #[test]
    fn a_discovered_visual_studio_bootstrap_is_a_real_script() {
        // Tolerates a machine with no Visual Studio. When one *is* found it has
        // to be the real file: the prelude is built from this path unquoted-by-
        // accident, so a wrong guess would fail at run time, not here.
        if let Some(script) = find_vs_dev_shell_script() {
            assert!(script.is_file(), "{} is not a file", script.display());
            assert_eq!(
                script.file_name().and_then(|name| name.to_str()),
                Some("Launch-VsDevShell.ps1")
            );
        }
    }

    #[cfg(windows)]
    #[test]
    fn only_the_developer_shell_carries_a_prelude() {
        let installed = list_shells();
        if let Ok(plan) = vs_dev_shell_plan(&installed) {
            let prelude = plan
                .prelude
                .expect("the developer shell must have a prelude");
            assert!(
                prelude.contains("-SkipAutomaticLocation"),
                "the prelude must keep the caller's working directory: {prelude}"
            );
            assert!(
                prelude.contains("-Arch") && prelude.contains("-HostArch"),
                "the prelude must pin the architecture: {prelude}"
            );
        }
        // A plain environment must never carry one.
        for environment in [LocalEnvironment::Pwsh, LocalEnvironment::Cmd] {
            if let Ok(plan) = resolve_environment(LocalEnvironmentRequest::plain(environment)) {
                assert!(
                    plan.prelude.is_none(),
                    "{environment:?} should have no prelude"
                );
            }
        }
    }

    /// A container host id has to resolve to the runtime's non-TTY exec: the
    /// runtime's own binary, the exec prefix, and a POSIX `-c` style that
    /// carries the command into the container's shell. Asserted per *installed*
    /// runtime; the missing ones are covered by the refusal test below.
    #[test]
    fn a_container_host_resolves_to_a_non_tty_exec_plan() {
        for runtime in ContainerRuntime::ALL {
            let Some(binary) = runtime.resolve() else {
                continue;
            };
            let plan =
                resolve_plan_for_host(&format!("local:{}:abc123", runtime.id())).expect("a plan");
            assert_eq!(plan.program, binary, "{}", runtime.id());
            assert_eq!(
                plan.prefix,
                vec![
                    "exec".to_string(),
                    "abc123".to_string(),
                    CONTAINER_SHELL.to_string()
                ],
                "{} capture argv",
                runtime.id()
            );
            assert_eq!(plan.style, CommandStyle::PosixDashC, "{}", runtime.id());
            assert!(plan.prelude.is_none(), "{}", runtime.id());
            assert!(
                !plan.forwards_stdin,
                "{} capture exec has no -i to carry stdin",
                runtime.id()
            );
            assert!(plan.label.contains("abc123"), "{}", runtime.id());
        }
    }

    /// An installed runtime id with no container behind the colon names
    /// nothing: the id check runs before the binary lookup, so the refusal does
    /// not depend on what is installed.
    #[test]
    fn an_empty_container_id_is_refused_before_the_runtime_lookup() {
        let error = resolve_plan_for_host("local:docker:")
            .expect_err("an empty container id names nothing");
        assert!(
            error.to_string().contains("invalid container id"),
            "{error}"
        );
    }

    /// Anything that is not a plain container name or id is refused — the id
    /// travels as a single argv element, but keeping it inside the same
    /// character set the runtimes themselves enforce means a malformed caller
    /// is a refusal rather than a question of how the CLI would parse it.
    #[test]
    fn an_invalid_container_id_is_refused() {
        let overlong = "x".repeat(MAX_CONTAINER_ID_LEN + 1);
        for bad in [
            "",
            "a b",
            "a;b",
            "a/b",
            "a:b",
            "$(id)",
            "`id`",
            overlong.as_str(),
        ] {
            let host = format!("local:docker:{bad}");
            let error =
                resolve_plan_for_host(&host).expect_err("a malformed container id is refused");
            let message = error.to_string();
            assert!(
                message.contains("invalid container id"),
                "host {host:?} was not refused as an id: {message}"
            );
        }
        for good in ["abc123def456", "my-app_1.2", "AaBb09._-"] {
            validate_container_id(good).expect("a well-formed container id");
        }
    }

    /// A runtime id that parses but whose binary is missing is a refusal that
    /// names the runtime — never a silent fallback to some shell.
    #[test]
    fn a_container_host_with_a_missing_runtime_is_refused() {
        for runtime in ContainerRuntime::ALL {
            if runtime.resolve().is_some() {
                continue;
            }
            let host = format!("local:{}:abc123", runtime.id());
            let error = resolve_plan_for_host(&host).expect_err("the runtime is not installed");
            let message = error.to_string();
            assert!(
                message.contains("not installed"),
                "host {host:?} must be refused as uninstalled: {message}"
            );
            assert!(
                message.contains(runtime.display_name()),
                "the refusal should name the runtime: {message}"
            );
        }
    }

    /// A name that is neither a runtime nor an environment is refused by the
    /// environment path, and the refusal says what a container id looks like.
    #[test]
    fn an_unknown_container_kind_lists_the_container_form() {
        let error =
            resolve_plan_for_host("local:pwsx:abc123").expect_err("an unknown kind is refused");
        let message = error.to_string();
        assert!(message.contains("pwsx"), "{message}");
        assert!(
            message.contains("container-id"),
            "the refusal should mention the container form: {message}"
        );
    }

    /// `wsl.exe` is a launcher, not a shell: a command handed to it through a `-c`
    /// this crate picked would never reach the distribution's environment — which
    /// is the only thing a caller naming WSL wanted. The default environment
    /// therefore refuses it and points at the one that works.
    #[test]
    #[serial_test::serial]
    fn the_default_environment_refuses_wsl_exe_as_a_shell() {
        let previous = std::env::var(SHELL_ENV).ok();
        // Only the binary *name* matters to the refusal, so the path does not have
        // to exist for this to still be the right answer.
        std::env::set_var(SHELL_ENV, "C:/Windows/System32/wsl.exe");

        let result = resolve_environment(LocalEnvironmentRequest::plain(LocalEnvironment::Default));

        match previous {
            Some(value) => std::env::set_var(SHELL_ENV, value),
            None => std::env::remove_var(SHELL_ENV),
        }

        let error = result.expect_err("wsl.exe must not be accepted as a shell");
        let message = error.to_string();
        assert!(message.contains("not a shell"), "{message}");
        assert!(message.contains("local:wsl"), "{message}");
    }

    /// The classifier parses bash, so only the interpreters that read bash can
    /// be called classified. The two that do not are exactly the two this was
    /// written for.
    #[test]
    fn only_bash_readable_environments_are_classifiable() {
        assert!(CommandStyle::PosixDashC.classifier_reads_this_language());
        assert!(CommandStyle::WslLoginShell.classifier_reads_this_language());
        assert!(!CommandStyle::CmdSlashC.classifier_reads_this_language());
        assert!(!CommandStyle::PowerShellCommand.classifier_reads_this_language());
    }

    /// The *base* decides, not the platform the test runs on. `local:gitbash` is
    /// bash on Windows too, and `local:cmd` is not bash on any host.
    #[test]
    fn the_environment_base_decides_not_the_operating_system() {
        assert!(LocalEnvironment::GitBash.is_bash_compatible());
        assert!(LocalEnvironment::Wsl.is_bash_compatible());
        assert!(LocalEnvironment::Zsh.is_bash_compatible());
        assert!(LocalEnvironment::Bash.is_bash_compatible());
        assert!(LocalEnvironment::Sh.is_bash_compatible());
        assert!(LocalEnvironment::Dash.is_bash_compatible());
        assert!(!LocalEnvironment::Cmd.is_bash_compatible());
        assert!(!LocalEnvironment::Pwsh.is_bash_compatible());
        assert!(!LocalEnvironment::VsDevShell.is_bash_compatible());
    }

    /// A host id nobody defined — an SSH alias — must not be flagged. The flag
    /// says "this ran in a language the classifier does not read", and a remote
    /// host is classified by the command it actually runs.
    #[test]
    fn a_host_alias_is_never_reported_as_unclassified() {
        assert!(host_risk_is_classifiable("prod-web-1"));
        assert!(host_risk_is_classifiable("local:gitbash"));
        assert!(host_risk_is_classifiable("local:wsl:Ubuntu"));
        assert!(!host_risk_is_classifiable("local:cmd"));
        assert!(!host_risk_is_classifiable("local:pwsh"));
        assert!(!host_risk_is_classifiable("local:vs"));
    }
    /// The Windows answer for a bare `local` must not leak onto remote hosts.
    /// It did once: the helper fell through to `!cfg!(windows)` for every id it
    /// could not place, so on Windows *every* SSH exec was flagged unclassified.
    /// macOS could not see it — the fallback is `true` there — which is exactly
    /// why the discriminator is asserted on both sides rather than one.
    #[test]
    fn a_bare_local_follows_the_platform_but_a_remote_host_never_does() {
        assert_eq!(host_risk_is_classifiable("local"), !cfg!(windows));
        assert!(host_risk_is_classifiable("prod-web-1"));
    }
}
