//! Local interactive terminal selection. A platform adapter owns the shell
//! and its PTY. The shared WebSocket pump owns approval, recording and audit.
use agent2ssh::embedded_ssh::{TerminalCommand, TerminalEvent};
use std::path::PathBuf;
use std::sync::mpsc::{Receiver, Sender};

// The independently buildable shared core must not advertise a missing PTY.
// Integration replaces only this adapter with cfg-gated unix/windows modules.
mod platform {
    use super::*;

    pub(super) const AVAILABLE: bool = false;

    pub(super) fn spawn(
        _: PathBuf,
        _: Vec<String>,
        _: PathBuf,
        _: u32,
        _: u32,
    ) -> (Sender<TerminalCommand>, Receiver<TerminalEvent>) {
        let (tx, _) = std::sync::mpsc::channel();
        let (events, rx) = std::sync::mpsc::channel();
        let _ = events.send(TerminalEvent::Error(UNAVAILABLE.into()));
        let _ = events.send(TerminalEvent::Closed);
        (tx, rx)
    }
}

pub(super) const AVAILABLE: bool = platform::AVAILABLE;
pub(super) const UNAVAILABLE: &str = "This daemon does not support interactive local terminals";

pub(super) struct Plan {
    program: PathBuf,
    cwd: PathBuf,
}

impl Plan {
    pub(super) fn resolve() -> anyhow::Result<Self> {
        let program = agent2ssh::local_exec::interactive_shell_program()?;
        let cwd = dirs::home_dir()
            .filter(|p| p.is_absolute() && p.is_dir())
            .ok_or_else(|| anyhow::anyhow!("Local terminal home directory unavailable"))?;
        Ok(Self { program, cwd })
    }

    pub(super) fn shell(&self) -> String {
        self.program
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned()
    }

    pub(super) fn spawn(self) -> (Sender<TerminalCommand>, Receiver<TerminalEvent>) {
        // With a real controlling terminal, the shell reads interactively.
        // Never reuse the capture (-c) or resident-session command protocol.
        platform::spawn(self.program, vec![], self.cwd, 80, 24)
    }
}
