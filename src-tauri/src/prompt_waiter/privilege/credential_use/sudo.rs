//! Task-owned non-PTY session. Only sudo list mode can request a credential.
//! Business output is never parsed for prompts, even if it resembles a frame.
use super::{
    Context, CredentialUseService, CredentialUseStatus, DeliveryReceipt, HostCredentialBinding,
    ProtectedCredentialReceiver, TaskCredentialContext,
};
use crate::{
    embedded_ssh::connect_embedded_ssh_with_config,
    execution_control::managed::{
        AuthorizedManagedOperation, ManagedBusinessDispatch, ManagedContext,
    },
    privilege_contract::{OperationIdentityV1, PrivilegeErrorCodeV1 as Code, PrivilegeMethodV1},
    risk_extra::{shell_quote, shell_words},
    transport::{Channel, Session},
};
use std::{
    io::{ErrorKind, Read, Write},
    time::Duration,
};
use uuid::Uuid;
use zeroize::Zeroizing;

// The parent shell must remain alive for both sudo invocations: non-PTY
// timestamps may be scoped to the parent PID. Never exec the second sudo.
// -l checks the exact argv without executing it. Only its diagnostics reach
// the control stream. The business command gets /dev/null, never SSH stdin.
const NATIVE_SUDO: &str = r#"key=$1
shift
if [ ! -x /usr/bin/sudo ]; then
    printf '%s:unsupported\n' "$key"
    exit 1
fi
if ! /usr/bin/sudo -S -p "$key:ask:%p
" -l -u root -- "$@" 2>&1 >/dev/null; then
    printf '\n%s:refused\n' "$key"
    exit 1
fi
printf '\n%s:ready\n' "$key"
IFS= read -r grant || exit 1
[ "$grant" = "$key:run" ] || exit 1
/usr/bin/sudo -n -u root -- "$@" </dev/null
exit "$?"
"#;

fn native_command(id: Uuid, approved: &str) -> String {
    let args = shell_words(approved)
        .iter()
        .map(|arg| shell_quote(arg))
        .collect::<Vec<_>>()
        .join(" ");
    format!(
        "exec /bin/sh -c {} agent2ssh {id} {args}",
        shell_quote(NATIVE_SUDO)
    )
}

fn control(line: &[u8], id: Uuid, account: &str, answered: bool) -> Option<Frame> {
    let body = line.strip_prefix(format!("{id}:").as_bytes())?;
    Some(match body {
        b"ready" => Frame::Ready,
        b"refused" => Frame::Refused,
        _ if body.starts_with(b"ask:") && answered => Frame::Refused,
        _ if body.strip_prefix(b"ask:") == Some(account.as_bytes()) => Frame::Ask,
        _ => Frame::Unsupported,
    })
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Frame {
    Ask,
    Ready,
    Refused,
    Submitted,
    Interrupted,
    Unsupported,
}
pub enum Output {
    Stdout(Vec<u8>),
    Stderr(Vec<u8>),
    Exit(i32),
    Lost,
}

pub struct SudoChannel {
    id: Uuid,
    host: HostCredentialBinding,
    connection: Session,
    channel: Option<Channel>,
    phase: Option<Frame>,
    answer: Option<Zeroizing<Vec<u8>>>,
    stderr_first: bool,
    approved: Option<String>,
    stderr_prefix: Vec<u8>,
    saw_stdout: bool,
}

impl Drop for SudoChannel {
    fn drop(&mut self) {
        // This socket belongs to exactly one operation. In particular, a
        // cancelled task must not leave a verifier awaiting an answer.
        self.connection.abort();
    }
}

impl SudoChannel {
    pub fn open(target: &ManagedContext) -> Result<Self, Code> {
        let host = HostCredentialBinding::capture(&target.host, &target.login_account)
            .map_err(|_| Code::PlanChanged)?;
        if host.revision() != target.credential_revision || host.revision() != target.route_revision
        {
            return Err(Code::PlanChanged);
        }
        let config = host.checked_login_config().map_err(|_| Code::PlanChanged)?;
        let profile = config
            .hosts
            .iter()
            .find(|h| h.name == target.host)
            .ok_or(Code::PlanChanged)?;
        let connection = connect_embedded_ssh_with_config(profile, 10, &config)
            .map_err(|_| Code::SshAuthFailed)?;
        connection.set_timeout(5000);
        let channel = connection
            .channel_session()
            .map_err(|_| Code::SshAuthFailed)?;
        Ok(Self {
            id: Uuid::new_v4(),
            host,
            connection,
            channel: Some(channel),
            phase: None,
            answer: None,
            stderr_first: false,
            approved: None,
            stderr_prefix: Vec::new(),
            saw_stdout: false,
        })
    }

    pub fn id(&self) -> Uuid {
        self.id
    }
    pub fn account(&self) -> &str {
        self.host.login_account()
    }

    async fn send(&mut self, exec: Option<String>, bytes: Zeroizing<Vec<u8>>) -> bool {
        let Some(mut channel) = self.channel.take() else {
            return false;
        };
        let result = tokio::task::spawn_blocking(move || {
            if let Some(command) = exec {
                channel.exec(&command).ok()?;
            }
            if !bytes.is_empty() {
                channel.write_all(&bytes).ok()?;
            }
            Some(channel)
        })
        .await;
        self.channel = result.ok().flatten();
        self.channel.is_some()
    }

    pub async fn begin(&mut self, approval: &AuthorizedManagedOperation) -> Frame {
        let plan = &approval.audit().plan;
        if self.approved.is_some()
            || self.host.host() != plan.host
            || self.account() != plan.login_account
            || !matches!(
                plan.identity,
                OperationIdentityV1::Privileged {
                    method: PrivilegeMethodV1::Sudo,
                    ..
                }
            )
        {
            return Frame::Unsupported;
        }
        self.approved = Some(plan.command.clone());
        let command = native_command(self.id, &plan.command);
        if !self.send(Some(command), Zeroizing::default()).await {
            return Frame::Interrupted;
        }
        self.connection.set_blocking(false);
        self.frame().await
    }

    // A task credential can only reach this channel's bound verifier. No
    // general-purpose closure returning the password is exposed to callers.
    pub fn use_saved(
        &mut self,
        service: &CredentialUseService,
        ctx: &TaskCredentialContext,
    ) -> CredentialUseStatus {
        if ctx.execution_channel != self.id
            || ctx.host != self.host
            || self.phase != Some(Frame::Ask)
            || self.answer.is_some()
        {
            return CredentialUseStatus::Stale;
        }
        let action = match service.issue_task(ctx) {
            Ok(a) => a,
            Err(status) => return status,
        };
        let receiver = ProtectedCredentialReceiver {
            endpoint: Context::Task(ctx.clone()),
            send: Box::new(|value| {
                if !valid_password(value) {
                    return DeliveryReceipt::NotSent;
                }
                let mut line = Zeroizing::new(Vec::with_capacity(value.len() + 1));
                line.extend_from_slice(value.as_bytes());
                line.push(b'\n');
                self.answer = Some(line);
                DeliveryReceipt::Sent
            }),
        };
        service.use_task(&action, ctx, receiver)
    }

    pub async fn verify(&mut self) -> Frame {
        let Some(answer) = self.answer.take() else {
            return Frame::Refused;
        };
        if self.phase != Some(Frame::Ask) || !self.send(None, answer).await {
            return Frame::Interrupted;
        }
        self.frame().await
    }

    pub async fn dispatch(&mut self, dispatch: ManagedBusinessDispatch) -> Frame {
        let plan = dispatch.plan();
        if self.phase != Some(Frame::Ready)
            || self.approved.as_ref() != Some(&plan.command)
            || self.host.host() != plan.host
            || self.account() != plan.login_account
            || dispatch.route_revision() != self.host.revision()
            || dispatch.credential_revision() != self.host.revision()
        {
            return Frame::Refused;
        }
        self.phase = Some(Frame::Submitted);
        let grant = Zeroizing::new(format!("{}:run\n", self.id).into_bytes());
        if !self.send(None, grant).await {
            return Frame::Interrupted;
        }
        Frame::Submitted
    }

    // The prompt may be split across arbitrary SSH packets. Consume only
    // complete, task-specific lines and discard all pre-execution messages.
    async fn frame(&mut self) -> Frame {
        let answered = self.phase == Some(Frame::Ask);
        let mut line = Vec::new();
        let mut remaining = 16384;
        let Some(channel) = self.channel.as_mut() else {
            return Frame::Interrupted;
        };
        loop {
            let mut byte = [0; 1];
            match channel.read(&mut byte) {
                Ok(0) => return Frame::Interrupted,
                Ok(_) => {
                    remaining -= 1;
                    if remaining == 0 {
                        return Frame::Unsupported;
                    }
                    if byte[0] != b'\n' {
                        line.push(byte[0]);
                        continue;
                    }
                    if let Some(event) =
                        control(&line, self.id, self.host.login_account(), answered)
                    {
                        self.phase = Some(event.clone());
                        return event;
                    }
                    line.clear();
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
                _ => return Frame::Interrupted,
            }
        }
    }

    pub async fn output(&mut self) -> Output {
        let Some(channel) = self.channel.as_mut() else {
            return Output::Lost;
        };
        let mut block = vec![0; 32768];
        loop {
            for stderr in [self.stderr_first, !self.stderr_first] {
                let read = if stderr {
                    channel.stderr().read(&mut block)
                } else {
                    channel.read(&mut block)
                };
                match read {
                    Ok(0) => {}
                    Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                    Err(_) => return Output::Lost,
                    Ok(n) => {
                        block.truncate(n);
                        if stderr {
                            let n = (5 - self.stderr_prefix.len()).min(block.len());
                            self.stderr_prefix.extend_from_slice(&block[..n]);
                        } else {
                            self.saw_stdout = true;
                        }
                        self.stderr_first = !stderr;
                        return if stderr {
                            Output::Stderr(block)
                        } else {
                            Output::Stdout(block)
                        };
                    }
                }
            }
            if channel.eof() {
                if let Ok(status) = channel.exit_status() {
                    // A changed policy, an expired timestamp and a program
                    // printing sudo diagnostics may look the same. Never
                    // claim a confirmed business start or replay on ambiguity.
                    if status == 1 && !self.saw_stdout && self.stderr_prefix == b"sudo:" {
                        return Output::Lost;
                    }
                    return Output::Exit(status);
                }
                if channel.is_closed() {
                    return Output::Lost;
                }
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }
}

fn valid_password(value: &str) -> bool {
    !value.is_empty() && value.len() < 1024 && !value.chars().any(char::is_control)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_bound_account_can_request_one_answer() {
        let id = Uuid::new_v4();
        let ask = format!("{id}:ask:alice");
        assert_eq!(
            control(ask.as_bytes(), id, "alice", false),
            Some(Frame::Ask)
        );
        assert_eq!(
            control(ask.as_bytes(), id, "alice", true),
            Some(Frame::Refused)
        );
        assert_eq!(
            control(ask.as_bytes(), id, "bob", false),
            Some(Frame::Unsupported)
        );
        assert_eq!(
            control(ask.as_bytes(), Uuid::new_v4(), "alice", false),
            None
        );
        assert_eq!(control(b"Password:", id, "alice", false), None);
        assert!(!valid_password("two\nlines"));
    }

    #[cfg(unix)]
    #[test]
    fn list_and_run_use_identical_literal_arguments_and_isolated_stdin() {
        use std::os::unix::fs::PermissionsExt;
        use std::process::{Command, Stdio};
        let dir = tempfile::tempdir().unwrap();
        let stub = dir.path().join("fixture");
        std::fs::write(
            &stub,
            r#"#!/bin/sh
case "$1" in
  -S)
    test "$2" = -p && test "$4" = -l || exit 70
    shift 4
    printf '%s\n' "$@" > checked
    test "$MODE" != deny || exit 1
    if test "$MODE" = ask; then
      IFS= read -r value && test "$value" = synthetic || exit 71
    fi
    ;;
  -n)
    shift
    printf '%s\n' "$@" > executed
    if IFS= read -r value; then exit 72; fi
    printf 'Password: '
    exit 9
    ;;
  *) exit 73 ;;
esac
"#,
        )
        .unwrap();
        std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o700)).unwrap();
        let id = Uuid::new_v4();
        let command = native_command(id, r#"printf '%s' "a b" '' '$(false)'"#);
        assert!(!command.contains("python"));
        let script = command.replace("/usr/bin/sudo", "./fixture");
        for (mode, input, executed) in [
            ("deny", format!("{id}:run\n"), false),
            ("ask", "synthetic\nwrong-grant\n".to_string(), false),
            ("ask", format!("synthetic\n{id}:run\nunused\n"), true),
            ("cached", format!("{id}:run\nunused\n"), true),
        ] {
            let mut child = Command::new("/bin/sh")
                .args(["-c", &script])
                .env("MODE", mode)
                .current_dir(dir.path())
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap();
            child
                .stdin
                .take()
                .unwrap()
                .write_all(input.as_bytes())
                .unwrap();
            let out = child.wait_with_output().unwrap();
            let checked = std::fs::read_to_string(dir.path().join("checked")).unwrap();
            assert_eq!(checked, "-u\nroot\n--\nprintf\n%s\na b\n\n$(false)\n");
            let path = dir.path().join("executed");
            assert_eq!(path.exists(), executed);
            if executed {
                assert_eq!(out.status.code(), Some(9));
                assert!(out.stdout.ends_with(b"Password: "));
                assert_eq!(std::fs::read_to_string(&path).unwrap(), checked);
                std::fs::remove_file(path).unwrap();
            }
        }
    }
}
