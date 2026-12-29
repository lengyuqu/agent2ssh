//! Windows interactive shell startup. Only the resolver decides *which* program
//! to launch. This module handles that program's startup syntax and readiness.
use super::{wide, Input, InteractiveLaunch};
use base64::{engine::general_purpose::STANDARD, Engine};
use std::{
    collections::BTreeMap,
    ffi::OsString,
    io::{self, Read},
    sync::mpsc::SyncSender,
};

/// Per-child environment, with case-insensitive replacement and a double-NUL
/// terminator. In particular, never mutate the daemon's environment around a
/// concurrent CreateProcessW.
pub(super) fn environment(overrides: &[(String, String)]) -> io::Result<Vec<u16>> {
    let mut vars = BTreeMap::new();
    for (key, value) in std::env::vars_os() {
        vars.insert(key.to_string_lossy().to_uppercase(), (key, value));
    }
    for (key, value) in overrides {
        if key.is_empty() || key.contains('=') {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid environment name",
            ));
        }
        vars.insert(
            key.to_uppercase(),
            (OsString::from(key), OsString::from(value)),
        );
    }
    let mut block = Vec::new();
    for (_, (mut name, value)) in vars {
        name.push("=");
        name.push(value);
        block.extend(wide(&name)?);
    }
    if block.is_empty() {
        block.push(0);
    }
    block.push(0);
    Ok(block)
}

pub(super) struct Startup {
    pub(super) cmd_suffix: Option<String>,
    pub(super) input: Option<Vec<u8>>,
    token: String,
}

impl Startup {
    pub(super) fn prepare(plan: &mut InteractiveLaunch) -> io::Result<Self> {
        let shell = plan
            .program
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or_default();
        if !shell.eq_ignore_ascii_case(&plan.shell)
            || !plan.program.is_absolute()
            || !plan.cwd.is_absolute()
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "unresolved interactive shell plan",
            ));
        }
        // The startup command never contains the user's prelude. Deliver that
        // value through a private, short-lived child environment entry instead.
        let token = uuid::Uuid::new_v4().simple().to_string();
        let key = format!("A2S_{}", uuid::Uuid::new_v4().simple());
        let prelude = plan.prelude.take();
        if prelude
            .as_ref()
            .is_some_and(|p| p.trim().is_empty() || p.contains(['\r', '\n', '\0']))
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid shell initialization",
            ));
        }
        let mut result = Self {
            cmd_suffix: None,
            input: None,
            token: token.clone(),
        };
        match shell.to_ascii_lowercase().as_str() {
            "pwsh.exe" | "powershell.exe" | "pwsh-preview.exe" => {
                // -NoExit runs setup in the interactive runspace itself.
                // Dot sourcing preserves variables and functions as well as env.
                let init = if prelude.is_some() {
                    format!(
                        r#"
                        $script_{key} = [scriptblock]::Create($env:{key})
                        Remove-Item Env:{key}
                        $pref_{key} = $ErrorActionPreference
                        try {{
                            $ErrorActionPreference = 'Stop'
                            $global:LASTEXITCODE = 0
                            . $script_{key} *> $null
                            if (!$? -or $global:LASTEXITCODE -ne 0) {{throw 'initialization failed'}}
                        }} finally {{
                            $ErrorActionPreference = $pref_{key}
                            Remove-Variable script_{key},pref_{key}
                        }}
                    "#
                    )
                } else {
                    String::new()
                };
                let script = format!(
                    r#"try {{ {init}
                    [Console]::Clear()
                    $title_{key} = [Console]::Title
                    [Console]::Title = '{token}Y'
                    [void][Console]::ReadLine()
                    [Console]::Title = $title_{key}
                    Remove-Variable title_{key}
                }} catch {{ [Console]::Title = '{token}N' }}"#
                );
                let utf16: Vec<_> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
                plan.args.extend([
                    "-NoExit".into(),
                    "-EncodedCommand".into(),
                    STANDARD.encode(utf16),
                ]);
            }
            "cmd.exe" => {
                // cmd parses everything following /K with its own grammar, not
                // the CRT's argv rules. CALL evaluates the original %VAR% uses.
                let setup = if prelude.is_some() {
                    format!("call %{key}%&&set {key}=&&")
                } else {
                    String::new()
                };
                // PAUSE can flush queued input (including the first user
                // character). Read one complete line and wait for title reset.
                result.cmd_suffix=Some(format!(
                    " /K @{setup}cls&&title {token}Y&&set /P {key}=&&set {key}=&&cls&&title cmd.exe||title {token}N"
                ));
            }
            "bash.exe" | "sh.exe" | "wsl.exe" => {
                let wsl = shell.eq_ignore_ascii_case("wsl.exe");
                if wsl && prelude.is_some() {
                    // Only this startup value crosses into the distribution.
                    let mut list = plan
                        .env
                        .iter()
                        .rev()
                        .find(|(name, _)| name.eq_ignore_ascii_case("WSLENV"))
                        .map(|(_, s)| s.clone())
                        .or_else(|| std::env::var("WSLENV").ok())
                        .unwrap_or_default();
                    if !list.is_empty() {
                        list.push(':');
                    }
                    list.push_str(&key);
                    plan.env.push(("WSLENV".into(), list));
                }
                // Keep the supplied login shell and its profile. Construct the
                // token only on output: the echoed input can never signal ready.
                let (a, b) = token.split_at(16);
                let success = format!(
                    r"printf '\033[2J\033[H\033[3J\033]0;%s%sY\007' {a} {b}; read -r {key}; unset {key}; printf '\033]0;Shell\007'"
                );
                let probe = if prelude.is_some() {
                    format!(" if [ -n \"${key}\" ] && eval \"${key}\"; then unset {key}; {success}; else printf '\\033]0;%s%sN\\007' {a} {b}; fi\r")
                } else {
                    format!(" {success}\r")
                };
                result.input = Some(probe.into_bytes());
            }
            _ => {
                return Err(io::Error::new(
                    io::ErrorKind::Unsupported,
                    "unsupported interactive shell",
                ))
            }
        }
        if let Some(text) = prelude {
            plan.env.push((key, text));
        }
        Ok(result)
    }

    /// Drain startup privately. Console titles are OSC 0 on ConPTY. Use a
    /// challenge, then a line acknowledgement, then wait for title restoration.
    /// A printable marker would be replayed by ConPTY on the first resize,
    /// and releasing the user before the bootstrap read risks losing input.
    pub(super) fn wait(
        &self,
        pipe: &mut impl Read,
        writer: &SyncSender<Input>,
    ) -> io::Result<Vec<u8>> {
        let reply = |bytes: &[u8]| {
            writer
                .try_send(Input(bytes.to_vec(), None))
                .map_err(|_| io::Error::other("initialization response failed"))
        };
        let mut acknowledged = false;
        let mut pending = Vec::new();
        let mut buf = [0; 16384];
        let ok = format!("{}Y", self.token);
        let fail = format!("{}N", self.token);
        loop {
            let n = pipe.read(&mut buf)?;
            if n == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "shell exited during initialization",
                ));
            }
            for (index, byte) in buf[..n].iter().copied().enumerate() {
                // Bound even an application that streams without line breaks.
                if pending.len() >= 8192 {
                    pending.drain(..4096);
                }
                pending.push(byte);
                if pending.ends_with(b"\x1b[6n") {
                    reply(b"\x1b[1;1R")?;
                } else if pending.ends_with(b"\x1b[c") || pending.ends_with(b"\x1b[0c") {
                    reply(b"\x1b[?1;2c")?;
                }

                // Accept both OSC terminators (BEL and ST) and consume each
                // completed frame once. CMD can suffix
                // a busy title with " - <current builtin>".
                let end = if byte == 7 {
                    pending.len() - 1
                } else if pending.ends_with(b"\x1b\\") {
                    pending.len() - 2
                } else {
                    continue;
                };
                if let Some(start) = pending[..end]
                    .windows(4)
                    .rposition(|w| w == b"\x1b]0;" || w == b"\x1b]2;")
                {
                    let title = &pending[start + 4..end];
                    if let Some(pos) = title
                        .windows(self.token.len())
                        .position(|w| w == self.token.as_bytes())
                    {
                        let status = &title[pos..];
                        if status.starts_with(fail.as_bytes()) {
                            return Err(io::Error::other("shell initialization failed"));
                        }
                        if !acknowledged && status.starts_with(ok.as_bytes()) {
                            reply(b"1\r")?;
                            acknowledged = true;
                        }
                    } else if acknowledged {
                        // ConPTY can flush the first real prompt *before* the
                        // restored title, even across two reads. Keep that text,
                        // dropping only the private line acknowledgement.
                        let before = &pending[..start];
                        let text = before
                            .windows(3)
                            .position(|w| w == b"1\r\n")
                            .map_or(before, |pos| &before[pos + 3..]);
                        let mut tail = text.to_vec();
                        tail.extend_from_slice(&buf[index + 1..n]);
                        return Ok(tail);
                    }
                }
                pending.clear();
            }
        }
    }
}

#[cfg(test)]
#[test]
fn first_prompt_can_precede_the_restored_title() {
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let startup = Startup {
        cmd_suffix: None,
        input: None,
        token: "challenge".into(),
    };
    let mut input = &b"private\x1b]0;challengeY\x071\r\nPS C:\\work> \x1b]0;pwsh\x07tail"[..];
    assert_eq!(startup.wait(&mut input, &tx).unwrap(), b"PS C:\\work> tail");
    assert_eq!(rx.recv().unwrap().0, b"1\r");
}
