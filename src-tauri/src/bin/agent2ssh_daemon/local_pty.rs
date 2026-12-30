//! Local interactive terminal selection. A platform adapter owns the shell
//! and its PTY. The shared WebSocket pump owns approval, recording and audit.
use agent2ssh::embedded_ssh::{TerminalCommand, TerminalEvent};
use std::path::PathBuf;
use std::sync::mpsc::{Receiver, Sender};

#[cfg(unix)]
#[path = "local_pty/unix.rs"]
mod platform;

#[cfg(windows)]
#[path = "local_pty/windows.rs"]
mod platform;

#[cfg(not(any(unix, windows)))]
mod platform {
    use super::*;

    pub(super) fn spawn(
        _: PathBuf,
        _: Vec<String>,
        _: PathBuf,
        _: u32,
        _: u32,
    ) -> (Sender<TerminalCommand>, Receiver<TerminalEvent>) {
        let (tx, _) = std::sync::mpsc::channel();
        let (events, rx) = std::sync::mpsc::channel();
        let _ = events.send(TerminalEvent::Error(super::UNAVAILABLE.into()));
        let _ = events.send(TerminalEvent::Closed);
        (tx, rx)
    }
}

#[cfg(not(any(unix, windows)))]
const UNAVAILABLE: &str = "This daemon does not support interactive local terminals";

pub(super) fn availability() -> Result<(), String> {
    #[cfg(windows)]
    return platform::check_runtime().map_err(|error| error.to_string());
    #[cfg(unix)]
    return Ok(());
    #[cfg(not(any(unix, windows)))]
    Err(UNAVAILABLE.into())
}

pub(super) enum Plan {
    Default {
        program: PathBuf,
        cwd: PathBuf,
    },
    #[cfg(any(target_os = "macos", windows))]
    Named(platform::InteractiveLaunch),
}

impl Plan {
    pub(super) fn resolve(host: &str) -> anyhow::Result<Self> {
        if host == agent2ssh::types::LOCAL_TARGET_ID {
            let program = agent2ssh::local_exec::interactive_shell_program()?;
            let cwd = dirs::home_dir()
                .filter(|p| p.is_absolute() && p.is_dir())
                .ok_or_else(|| anyhow::anyhow!("Local terminal home directory unavailable"))?;
            return Ok(Self::Default { program, cwd });
        }
        #[cfg(any(target_os = "macos", windows))]
        {
            let plan = agent2ssh::local_exec::resolve_interactive_plan(host)?;
            Ok(Self::Named(platform::InteractiveLaunch {
                host: plan.host,
                program: plan.program,
                args: plan.args,
                cwd: plan.cwd,
                env: plan.env,
                prelude: plan.prelude,
                shell: plan.shell,
            }))
        }
        #[cfg(not(any(target_os = "macos", windows)))]
        anyhow::bail!("Named local terminals are not supported on this platform")
    }

    #[cfg(target_os = "macos")]
    pub(super) fn start_directory(&self) -> &std::path::Path {
        match self {
            Self::Default { cwd, .. } => cwd,
            Self::Named(launch) => &launch.cwd,
        }
    }

    #[cfg(target_os = "macos")]
    pub(super) fn with_start_directory(
        mut self,
        headers: &axum::http::HeaderMap,
    ) -> anyhow::Result<Self> {
        use base64::{engine::general_purpose::STANDARD, Engine as _};
        let mut values = headers.get_all("x-agent2ssh-local-directory").iter();
        if let Some(value) = values.next() {
            anyhow::ensure!(values.next().is_none(), "Multiple local directories");
            let path = PathBuf::from(String::from_utf8(STANDARD.decode(value.as_bytes())?)?);
            anyhow::ensure!(
                path.is_absolute() && path.is_dir(),
                "Local directory unavailable"
            );
            match &mut self {
                Self::Default { cwd, .. } => *cwd = path,
                Self::Named(launch) => launch.cwd = path,
            }
        }
        Ok(self)
    }

    pub(super) fn shell(&self) -> String {
        match self {
            Self::Default { program, .. } => program
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned(),
            #[cfg(any(target_os = "macos", windows))]
            Self::Named(launch) => launch.shell.clone(),
        }
    }

    pub(super) fn spawn(self) -> (Sender<TerminalCommand>, Receiver<TerminalEvent>) {
        match self {
            Self::Default { program, cwd } => platform::spawn(program, vec![], cwd, 80, 24),
            #[cfg(any(target_os = "macos", windows))]
            Self::Named(launch) => platform::spawn_interactive(launch, 80, 24),
        }
    }
}
