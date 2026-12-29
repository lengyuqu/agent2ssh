#![cfg(unix)]

#[path = "../src/bin/agent2ssh_daemon/local_pty/unix.rs"]
mod platform;

use agent2ssh::embedded_ssh::{TerminalCommand, TerminalEvent};
use std::{
    path::Path,
    sync::mpsc::{Receiver, Sender},
    time::{Duration, Instant},
};

const TIMEOUT: Duration = Duration::from_secs(8);

struct Shell {
    tx: Sender<TerminalCommand>,
    rx: Receiver<TerminalEvent>,
}

impl Shell {
    fn open(cwd: &Path) -> Self {
        let (program, args) = if Path::new("/bin/zsh").exists() {
            ("/bin/zsh", vec!["-f".into(), "-i".into()])
        } else {
            ("/bin/sh", vec!["-i".into()])
        };
        let (tx, rx) = platform::spawn(program.into(), args, cwd.to_owned(), 80, 24);
        match rx.recv_timeout(TIMEOUT).unwrap() {
            TerminalEvent::Connected(info) => {
                assert_eq!(
                    (
                        info.host.as_str(),
                        info.address.as_str(),
                        info.auth_method.as_str()
                    ),
                    ("local", "local", "local")
                );
                assert!(info.fingerprint_sha256.is_none() && info.host_key_algorithm.is_none());
            }
            event => panic!("expected connected, got {event:?}"),
        }
        let session = Self { tx, rx };
        session.send("unset PROMPT_COMMAND; PS1=; RPS1=; stty -echo; printf '__%s__\\n' READY\n");
        session.until("__READY__");
        session
    }

    fn send(&self, input: &str) {
        self.tx
            .send(TerminalCommand::Input(input.as_bytes().to_vec()))
            .unwrap();
    }

    fn until(&self, needle: &str) -> String {
        let end = Instant::now() + TIMEOUT;
        let mut output = Vec::new();
        loop {
            match self
                .rx
                .recv_timeout(end.saturating_duration_since(Instant::now()))
            {
                Ok(TerminalEvent::Output(data)) => output.extend(data),
                other => panic!(
                    "expected {needle:?}, got {other:?} after {:?}",
                    String::from_utf8_lossy(&output)
                ),
            }
            if output.windows(needle.len()).any(|s| s == needle.as_bytes()) {
                return String::from_utf8_lossy(&output).into_owned();
            }
        }
    }
}

fn closed(rx: Receiver<TerminalEvent>) {
    let end = Instant::now() + TIMEOUT;
    loop {
        match rx
            .recv_timeout(end.saturating_duration_since(Instant::now()))
            .unwrap()
        {
            TerminalEvent::Closed => break,
            TerminalEvent::Output(_) => (),
            event => panic!("unexpected {event:?}"),
        }
    }
    assert!(matches!(
        rx.recv_timeout(TIMEOUT),
        Err(std::sync::mpsc::RecvTimeoutError::Disconnected)
    ));
}

#[test]
fn interactive_tty_size_utf8_state_and_interrupt() {
    let dir = tempfile::Builder::new()
        .prefix("local 中文 ")
        .tempdir()
        .unwrap();
    let sh = Shell::open(dir.path());
    sh.send("test -t 0 && test -t 1 && test -t 2 && printf 'TTY:%s:%s:%s!\\n' \"$TERM\" \"$PWD\" \"$(stty size)\"\n");
    let result = sh.until("24 80!");
    assert!(
        result.contains("TTY:xterm-256color:") && result.contains("local 中文 "),
        "{result:?}"
    );
    sh.tx
        .send(TerminalCommand::Resize { cols: 99, rows: 37 })
        .unwrap();
    let (ack, result) = tokio::sync::oneshot::channel();
    sh.tx
        .send(TerminalCommand::InputWithAck(
            "value='你好'; printf 'SIZE:%s!\\n' \"$(stty size)\"\n"
                .as_bytes()
                .to_vec(),
            ack,
        ))
        .unwrap();
    sh.until("SIZE:37 99!");
    result.blocking_recv().unwrap().unwrap();
    sh.send("printf 'STATE:%s!\\n' \"$value\"; sleep 30\n");
    sh.until("STATE:你好!");
    std::thread::sleep(Duration::from_millis(150));
    sh.send("\x03");
    sh.send("printf 'INTERRUPTED:%s!\\n' \"$?\"\n");
    sh.until("INTERRUPTED:130!");
    sh.send("exit\n");
    closed(sh.rx);
}

#[test]
fn startup_failure_has_no_connected_event() {
    let dir = tempfile::tempdir().unwrap();
    let (_tx, rx) = platform::spawn(
        dir.path().join("absent"),
        vec![],
        dir.path().to_owned(),
        80,
        24,
    );
    assert!(matches!(
        rx.recv_timeout(TIMEOUT),
        Ok(TerminalEvent::Error(_))
    ));
    closed(rx);
}
