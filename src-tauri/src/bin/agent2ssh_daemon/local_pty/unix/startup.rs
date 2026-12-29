//! Run setup from a native startup file in the actual interactive shell.
//! Never type it through readline/ZLE, put it on argv or relay startup bytes.
//! The final printf delimits startup and prompt output on the same ordered
//! stream, including when both arrive in a single PTY read.
use super::{exited, reject_input, resize, TerminalCommand, STALL, TICK};
use std::{
    fs::{self, File, Permissions},
    io::{self, Read},
    os::unix::fs::PermissionsExt,
    process::{Child, Command},
    sync::mpsc::{Receiver, TryRecvError},
    time::Instant,
};

pub(super) struct Startup {
    _files: tempfile::TempDir,
    ready: Vec<u8>,
}

// Restore the original startup-file setting (including a launch override)
// before sourcing the user's profile. No temporary path in nested shells.
fn restore(command: &Command, key: &str) -> io::Result<String> {
    let value = command
        .get_envs()
        .find(|(k, _)| *k == key)
        .map(|(_, v)| v.map(|s| s.to_owned()))
        .unwrap_or_else(|| std::env::var_os(key));
    match value {
        None => Ok(format!("unset {key}\n")),
        Some(s) => {
            let s = s.to_str().ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Invalid local shell startup path",
                )
            })?;
            Ok(format!("export {key}='{}'\n", s.replace('\'', "'\\''")))
        }
    }
}

impl Startup {
    pub(super) fn prepare(
        command: &mut Command,
        shell: &str,
        mut args: Vec<String>,
        prelude: &str,
    ) -> io::Result<Self> {
        // Keep both script contents and any redirected setup output private.
        // Use a fixed ASCII parent for the paths embedded in shell syntax.
        let files = tempfile::Builder::new()
            .prefix("a2ssh-")
            .permissions(Permissions::from_mode(0o700))
            .tempdir_in("/tmp")?;
        let dir = files.path().display();
        let token = uuid::Uuid::new_v4().simple().to_string();
        let ready = format!("\x1e{token}\x1f").into_bytes();
        let signal = format!("command printf '\\036%s\\037' '{token}'\n");
        // Dot-source at top level. A non-zero status, 'exit' or syntax error
        // must not be masked by the success notification.
        let posix = format!(
            "case $- in *e*) _a2ssh_e=1;; *) _a2ssh_e=0;; esac\n\
             set -e\n. '{dir}/setup' >/dev/null 2>&1\n\
             [ \"$?\" -eq 0 ] || exit 1\n\
             if [ \"$_a2ssh_e\" = 0 ]; then set +e; fi\nunset _a2ssh_e\n{signal}"
        );
        let mut script = String::new();
        let rc = match shell {
            "zsh" => {
                script = restore(command, "ZDOTDIR")?;
                command.env("ZDOTDIR", files.path());
                let no_rc = args.iter().any(|a| a == "-f");
                let rc = if no_rc {
                    // -f also suppresses our hook. Restore its effect before
                    // zsh gets to the other startup files.
                    args.retain(|a| a != "-f");
                    script.push_str("unsetopt rcs\n");
                    ".zshenv"
                } else {
                    // .zshenv may itself change ZDOTDIR. Preserve that change
                    // for .zshrc, the running shell and any nested shells.
                    script.push_str(
                        r#"
if [[ -r "${ZDOTDIR-$HOME}/.zshenv" ]]; then
    source "${ZDOTDIR-$HOME}/.zshenv"
fi
_a2ssh_zd=("${(@)ZDOTDIR}")
if [[ ! -v ZDOTDIR ]]; then _a2ssh_zd=(); fi
"#,
                    );
                    script.push_str(&format!("ZDOTDIR='{dir}'\n"));
                    fs::write(files.path().join(".zshenv"), script)?;
                    script = r#"
if (( $#_a2ssh_zd )); then ZDOTDIR=$_a2ssh_zd[1]; else unset ZDOTDIR; fi
unset _a2ssh_zd
if [[ -r "${ZDOTDIR-$HOME}/.zshrc" ]]; then
    source "${ZDOTDIR-$HOME}/.zshrc"
fi
"#
                    .into();
                    ".zshrc"
                };
                // Interactive zsh ignores errexit at top level. ERR_RETURN in
                // an anonymous function propagates failure in this same PID.
                script.push_str(&format!(
                    "() {{\nsetopt localoptions errreturn\nsource '{dir}/setup' >/dev/null 2>&1\n}}\n\
                     [ \"$?\" -eq 0 ] || exit 1\n{signal}"
                ));
                rc
            }
            "bash" => {
                if !args.iter().any(|a| a == "--norc") {
                    script.push_str("if [ -r \"$HOME/.bashrc\" ]; then . \"$HOME/.bashrc\"; fi\n");
                }
                args.retain(|a| a != "--norc");
                command.arg("--rcfile").arg(files.path().join("bashrc"));
                script.push_str(&posix);
                "bashrc"
            }
            "sh" => {
                script = restore(command, "ENV")?;
                command.env("ENV", files.path().join("shrc"));
                script.push_str("if [ -n \"$ENV\" ] && [ -r \"$ENV\" ]; then . \"$ENV\"; fi\n");
                script.push_str(&posix);
                "shrc"
            }
            "pwsh" | "pwsh-preview" | "powershell" => {
                args.extend([
                    "-NoExit".into(),
                    "-File".into(),
                    format!("{dir}/startup.ps1"),
                ]);
                script = format!(
                    r#"
$_a2ssh_saved = $ErrorActionPreference
try {{
    $ErrorActionPreference = 'Stop'
    . '{dir}/setup.ps1' *> $null
    if (-not $?) {{ exit 1 }}
}} catch {{ exit 1 }} finally {{
    $ErrorActionPreference = $_a2ssh_saved
    Remove-Variable _a2ssh_saved
}}
[Console]::Write("$([char]30){token}$([char]31)")
"#
                );
                "startup.ps1"
            }
            _ => {
                return Err(io::Error::new(
                    io::ErrorKind::Unsupported,
                    "Unsupported local terminal initialization shell",
                ))
            }
        };
        let setup = if rc == "startup.ps1" {
            "setup.ps1"
        } else {
            "setup"
        };
        fs::write(files.path().join(setup), format!("{prelude}\n"))?;
        fs::write(files.path().join(rc), script)?;
        command.args(args);
        Ok(Self {
            _files: files,
            ready,
        })
    }

    pub(super) fn wait(
        self,
        master: &mut File,
        child: &mut Child,
        rx: &Receiver<TerminalCommand>,
    ) -> io::Result<Option<Vec<u8>>> {
        let end = Instant::now() + STALL;
        let mut bytes = [0; 16384];
        let mut matched = 0;
        let mut prompt = None;
        let failed = || io::Error::other("Local terminal initialization failed or shell exited");
        loop {
            if Instant::now() >= end {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "Local terminal initialization timed out",
                ));
            }
            // Drain queued commands again after the delimiter, so a burst
            // received during setup cannot become input after Connected.
            match rx.try_recv() {
                Ok(TerminalCommand::Close) | Err(TryRecvError::Disconnected) => return Ok(None),
                Ok(TerminalCommand::Resize { cols, rows }) => {
                    resize(master, cols, rows)?;
                    continue;
                }
                Ok(cmd) => {
                    reject_input(cmd);
                    continue;
                }
                Err(TryRecvError::Empty) => {}
            }
            if exited(child)? {
                return Err(failed());
            }
            if prompt.is_some() {
                return Ok(prompt);
            }
            match master.read(&mut bytes) {
                Ok(0) => return Err(failed()),
                Ok(n) => {
                    for (index, &byte) in bytes[..n].iter().enumerate() {
                        // Only the first byte can begin a new delimiter.
                        if byte == self.ready[matched] {
                            matched += 1;
                        } else {
                            matched = usize::from(byte == self.ready[0]);
                        }
                        if matched == self.ready.len() {
                            prompt = Some(bytes[index + 1..n].to_vec());
                            break;
                        }
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => std::thread::sleep(TICK),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) if e.raw_os_error() == Some(libc::EIO) => return Err(failed()),
                Err(e) => return Err(e),
            }
        }
    }
}
