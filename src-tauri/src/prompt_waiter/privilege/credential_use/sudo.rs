//! Private non-PTY session. Only the askpass phase accepts a credential.
//! Business output is never parsed for prompts, even if it resembles a frame.
use super::{
    Context, CredentialUseService, CredentialUseStatus, DeliveryReceipt, HostCredentialBinding,
    ProtectedCredentialReceiver, TaskCredentialContext,
};
use crate::{
    embedded_ssh::connect_embedded_ssh_with_config,
    execution_control::managed::{ManagedBusinessDispatch, ManagedContext},
    privilege_contract::PrivilegeErrorCodeV1 as Code,
    transport::{Channel, Session},
};
use std::{
    io::{ErrorKind, Read, Write},
    time::Duration,
};
use uuid::Uuid;
use zeroize::Zeroizing;

const BRIDGE: &str = include_str!("sudo_bridge.py");

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Frame {
    Ask,
    Ready,
    Refused,
    Started,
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

    pub async fn begin(&mut self) -> Frame {
        if self.phase.is_some() {
            return Frame::Unsupported;
        }
        let quote = |s: &str| format!("'{}'", s.replace('\'', "'\"'\"'"));
        let command = format!(
            "exec /usr/bin/python3 -IS -c {} {} {}",
            quote(BRIDGE),
            self.id,
            quote(self.account())
        );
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
            || self.host.host() != plan.host
            || self.account() != plan.login_account
            || dispatch.route_revision() != self.host.revision()
            || dispatch.credential_revision() != self.host.revision()
        {
            return Frame::Refused;
        }
        self.phase = None;
        if !self
            .send(
                None,
                Zeroizing::new(format!("{}\n", plan.command).into_bytes()),
            )
            .await
        {
            return Frame::Interrupted;
        }
        self.frame().await
    }

    async fn frame(&mut self) -> Frame {
        let mut line = Vec::new();
        let Some(channel) = self.channel.as_mut() else {
            return Frame::Interrupted;
        };
        loop {
            let mut byte = [0; 1];
            match channel.read(&mut byte) {
                Ok(0) => return Frame::Interrupted,
                Ok(_) if byte[0] == b'\n' => break,
                Ok(_) if line.len() < 64 => line.push(byte[0]),
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
                _ => return Frame::Unsupported,
            }
        }
        let prefix = format!("{}:", self.id);
        let event = match line.strip_prefix(prefix.as_bytes()) {
            Some(b"ask") => Frame::Ask,
            Some(b"ready") => Frame::Ready,
            Some(b"refused") => Frame::Refused,
            Some(b"started") => Frame::Started,
            _ => Frame::Unsupported,
        };
        self.phase = Some(event.clone());
        event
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
