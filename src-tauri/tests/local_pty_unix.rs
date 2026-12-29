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
        session.send("if [ -n \"$ZSH_VERSION\" ]; then unsetopt zle banghist; fi; unset PROMPT_COMMAND; PS1=; RPS1=; stty -echo; printf '__%s__\\n' READY\n");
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

fn pid_from(output: &str, prefix: &str) -> libc::pid_t {
    output
        .split_once(prefix)
        .unwrap()
        .1
        .split_once('!')
        .unwrap()
        .0
        .parse()
        .unwrap()
}

fn assert_gone(pid: libc::pid_t) {
    let deadline = Instant::now() + Duration::from_secs(3);
    assert!(pid > 1);
    // SAFETY: signal 0 only checks the process id returned by this test shell.
    while unsafe { libc::kill(pid, 0) } == 0 {
        assert!(Instant::now() < deadline, "process {pid} survived");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn closes_foreground_and_background_jobs_without_touching_another_shell() {
    let cwd = tempfile::tempdir().unwrap();
    let other = Shell::open(cwd.path());
    let sh = Shell::open(cwd.path());
    sh.send("printf 'PID:%s!READY\\n' $$\n");
    let leader = pid_from(&sh.until("!READY"), "PID:");
    sh.send("/bin/sh -c 'trap \"\" HUP TERM; echo BG:$$!BACK; exec sleep 30' &\n");
    let background = pid_from(&sh.until("!BACK"), "BG:");
    sh.send("/bin/sh -c 'trap \"\" HUP TERM; echo FG:$$!FRONT; exec sleep 30'\n");
    let foreground = pid_from(&sh.until("!FRONT"), "FG:");
    sh.tx.send(TerminalCommand::Close).unwrap();
    closed(sh.rx);
    for pid in [leader, background, foreground] {
        assert_gone(pid);
    }
    other.send("printf '__%s__\\n' OTHER\n");
    other.until("__OTHER__");
    drop(other.tx);
    closed(other.rx);
}

fn scripted(script: &str, cwd: &Path) -> Shell {
    let (tx, rx) = platform::spawn(
        "/bin/sh".into(),
        vec!["-c".into(), script.into()],
        cwd.to_owned(),
        80,
        24,
    );
    assert!(matches!(
        rx.recv_timeout(TIMEOUT),
        Ok(TerminalEvent::Connected(_))
    ));
    Shell { tx, rx }
}

#[test]
fn blocked_input_is_cancellable_and_never_acknowledged_as_written() {
    let dir = tempfile::tempdir().unwrap();
    let sh = scripted(
        "stty raw -echo; printf 'PID:%s!READY' \"$$\"; exec sleep 30",
        dir.path(),
    );
    let pid = pid_from(&sh.until("!READY"), "PID:");
    let (ack, mut result) = tokio::sync::oneshot::channel();
    sh.tx
        .send(TerminalCommand::InputWithAck(
            vec![b'a'; 4 * 1024 * 1024],
            ack,
        ))
        .unwrap();
    std::thread::sleep(Duration::from_millis(100));
    assert!(matches!(
        result.try_recv(),
        Err(tokio::sync::oneshot::error::TryRecvError::Empty)
    ));
    let start = Instant::now();
    sh.tx.send(TerminalCommand::Close).unwrap();
    closed(sh.rx);
    assert!(result.try_recv().unwrap().is_err());
    assert!(start.elapsed() < Duration::from_secs(3));
    assert_gone(pid);
}

#[test]
fn output_backpressure_does_not_prevent_close_or_receiver_disconnect() {
    let dir = tempfile::tempdir().unwrap();
    for send_close in [true, false] {
        let sh = scripted("printf 'PID:%s!READY' \"$$\"; exec yes", dir.path());
        let pid = pid_from(&sh.until("!READY"), "PID:");
        std::thread::sleep(Duration::from_millis(200));
        if send_close {
            sh.tx.send(TerminalCommand::Close).unwrap();
            assert_gone(pid);
            drop(sh.rx);
        } else {
            drop(sh.rx);
            assert_gone(pid);
        }
    }
}

#[test]
fn idle_close_reaps_the_leader_repeatedly() {
    let dir = tempfile::tempdir().unwrap();
    for _ in 0..8 {
        let sh = scripted("printf 'PID:%s!IDLE' \"$$\"; exec sleep 30", dir.path());
        let pid = pid_from(&sh.until("!IDLE"), "PID:");
        drop(sh.tx);
        closed(sh.rx);
        assert_gone(pid);
    }
}

#[test]
fn close_allows_the_shell_to_finish_its_hangup_handler() {
    let dir = tempfile::tempdir().unwrap();
    let sh = scripted("trap 'echo saved > history; exit 0' HUP; printf 'PID:%s!READY' \"$$\"; while :; do read x; done", dir.path());
    let pid = pid_from(&sh.until("!READY"), "PID:");
    sh.tx.send(TerminalCommand::Close).unwrap();
    closed(sh.rx);
    assert_gone(pid);
    assert_eq!(
        std::fs::read_to_string(dir.path().join("history")).unwrap(),
        "saved\n"
    );
}

#[test]
fn regular_exit_stops_a_background_writer_that_keeps_the_slave_open() {
    let dir = tempfile::tempdir().unwrap();
    let sh = scripted(
        "trap '' HUP; yes background & printf 'BG:%s!READY' \"$!\"; exit 0",
        dir.path(),
    );
    let pid = pid_from(&sh.until("!READY"), "BG:");
    closed(sh.rx);
    assert_gone(pid);
}

#[test]
fn permanently_blocked_input_times_out_with_a_failed_ack() {
    let dir = tempfile::tempdir().unwrap();
    let sh = scripted(
        "stty raw -echo; printf 'PID:%s!READY' \"$$\"; exec sleep 30",
        dir.path(),
    );
    let pid = pid_from(&sh.until("!READY"), "PID:");
    let (ack, mut result) = tokio::sync::oneshot::channel();
    sh.tx
        .send(TerminalCommand::InputWithAck(vec![b'x'; 1024 * 1024], ack))
        .unwrap();
    let error = sh.rx.recv_timeout(TIMEOUT).unwrap();
    assert!(
        matches!(&error, TerminalEvent::Error(message) if message.contains("input stalled")),
        "{error:?}"
    );
    assert!(result.try_recv().unwrap().is_err());
    closed(sh.rx);
    assert_gone(pid);
}

#[test]
fn first_large_write_after_idle_is_fully_delivered() {
    let dir = tempfile::tempdir().unwrap();
    let sh = scripted(
        "stty raw -echo; printf 'READY'; sleep 6; bytes=$(dd bs=1 count=65536 2>/dev/null | wc -c); printf 'READ:%d!' \"$bytes\"",
        dir.path(),
    );
    sh.until("READY");
    // Longer than the write stall deadline. The countdown starts at Input,
    // not Connected, and must account for a temporarily saturated PTY.
    std::thread::sleep(Duration::from_millis(5200));
    let (ack, mut result) = tokio::sync::oneshot::channel();
    sh.tx
        .send(TerminalCommand::InputWithAck(vec![b'x'; 65536], ack))
        .unwrap();
    sh.until("READ:65536!");
    result.try_recv().unwrap().unwrap();
    closed(sh.rx);
}

#[test]
fn raw_terminal_keeps_alternate_screen_and_non_utf8_bytes_intact() {
    let dir = tempfile::tempdir().unwrap();
    let sh = scripted(
        "stty raw -echo; printf '\\033[?1049h'; dd bs=1 count=5 2>/dev/null; printf '\\033[?1049l'",
        dir.path(),
    );
    sh.until("\x1b[?1049h");
    let bytes = vec![0, 0xff, 0x1b, b'[', b'A'];
    sh.tx.send(TerminalCommand::Input(bytes.clone())).unwrap();
    let mut output = vec![];
    loop {
        match sh.rx.recv_timeout(TIMEOUT).unwrap() {
            TerminalEvent::Output(chunk) => output.extend(chunk),
            TerminalEvent::Closed => break,
            event => panic!("unexpected {event:?}"),
        }
    }
    assert_eq!(output, [bytes.as_slice(), b"\x1b[?1049l"].concat());
}
