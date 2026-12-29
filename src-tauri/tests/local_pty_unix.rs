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

fn launch(shell: &str, cwd: &Path, prelude: &str) -> platform::InteractiveLaunch {
    let dir = cwd.to_str().unwrap();
    platform::InteractiveLaunch {
        host: "local:project".into(),
        program: Path::new("/bin").join(shell),
        args: vec![],
        cwd: cwd.to_owned(),
        env: vec![
            ("HOME".into(), dir.into()),
            ("ZDOTDIR".into(), dir.into()),
            ("ENV".into(), format!("{dir}/.shrc")),
            ("L2_B_VARIABLE".into(), "private-fixture".into()),
        ],
        prelude: Some(prelude.into()),
        shell: shell.into(),
    }
}

fn named(launch: platform::InteractiveLaunch) -> Shell {
    let (tx, rx) = platform::spawn_interactive(launch, 103, 27);
    Shell { tx, rx }
}

fn connected(sh: &Shell) {
    match sh.rx.recv_timeout(TIMEOUT).unwrap() {
        TerminalEvent::Connected(info) => assert_eq!(info.host, "local:project"),
        event => panic!("expected successful initialization, got {event:?}"),
    }
}

fn posix_shells() -> impl Iterator<Item = &'static str> {
    ["zsh", "bash", "sh"].into_iter().filter(|shell| {
        if Path::new("/bin").join(shell).is_file() {
            return true;
        }
        assert!(!cfg!(target_os = "macos"), "missing required {shell}");
        eprintln!("skipping missing /bin/{shell}");
        false
    })
}

#[test]
fn named_prelude_runs_once_in_each_interactive_shell_after_its_profile() {
    let cwd = std::env::current_dir().unwrap();
    let value = std::env::var_os("L2_B_VARIABLE");
    for shell in posix_shells() {
        let dir = tempfile::Builder::new()
            .prefix("中文 cwd ' ")
            .tempdir()
            .unwrap();
        let root = dir.path();
        std::fs::create_dir(root.join("子 目录")).unwrap();
        std::fs::write(
            root.join(format!(".{shell}rc")),
            "export PROFILE_SEEN=yes\n",
        )
        .unwrap();
        let marker = root.join("count");
        let prelude = r#"test "$PROFILE_SEEN" = yes && test "$L2_B_VARIABLE" = private-fixture || exit 1; echo $$ >> count; echo "$L2_B_VARIABLE"; echo hidden-stderr >&2; export SETUP_PID=$$; cd '子 目录'; from_setup() { printf 'KEEP:%s:%s:%s:%s:%s!\n' "$$" "$SETUP_PID" "$TERM" "$PWD" "$(stty size)"; }"#;
        for count in 1..=2 {
            let sh = named(launch(shell, root, prelude));
            connected(&sh);
            sh.send("from_setup\n");
            let out = sh.until("27 103!");
            let lines = std::fs::read_to_string(&marker).unwrap();
            let pid = lines.lines().last().unwrap();
            assert_eq!(lines.lines().count(), count);
            assert!(
                out.contains(&format!("KEEP:{pid}:{pid}:xterm-256color:")),
                "{shell}: {out:?}"
            );
            assert!(
                out.contains("中文 cwd ' ") && out.contains("/子 目录:"),
                "{shell}: {out:?}"
            );
            for hidden in [
                "private-fixture",
                "hidden-stderr",
                "export SETUP_PID",
                "a2ssh-",
                "\x1e",
                "\x1f",
            ] {
                assert!(!out.contains(hidden), "setup leaked on {shell}");
            }
            sh.send("printf 'FINAL:%s!\\n' tail; exit\n");
            sh.until("FINAL:tail!");
            closed(sh.rx);
            assert_gone(pid.parse().unwrap());
        }
    }
    assert_eq!(std::env::current_dir().unwrap(), cwd);
    assert_eq!(std::env::var_os("L2_B_VARIABLE"), value);
}

fn init_failed(rx: Receiver<TerminalEvent>, reason: &str) {
    match rx.recv_timeout(TIMEOUT).unwrap() {
        TerminalEvent::Error(error) => {
            assert!(error.contains(reason), "{error}");
            assert!(!error.contains("private-fixture"));
        }
        event => panic!("unexpected startup event {event:?}"),
    }
    closed(rx);
}

#[test]
fn failed_or_exited_setup_never_connects_or_discloses_output() {
    for shell in posix_shells() {
        for failure in ["false", "false; echo continued", "exit 0", "echo '"] {
            let dir = tempfile::tempdir().unwrap();
            let sh = named(launch(
                shell,
                dir.path(),
                &format!("echo private-fixture; {failure}"),
            ));
            init_failed(sh.rx, "initialization");
        }
    }
}

fn blocked_setup(root: &Path) -> (Shell, libc::pid_t, libc::pid_t) {
    let sh = named(launch(
        "sh",
        root,
        "echo private-fixture; sleep 30 & echo $$ $! > children; wait",
    ));
    let until = Instant::now() + TIMEOUT;
    loop {
        if let Ok(s) = std::fs::read_to_string(root.join("children")) {
            let ids: Vec<_> = s.split_whitespace().map(|s| s.parse().unwrap()).collect();
            if ids.len() == 2 {
                return (sh, ids[0], ids[1]);
            }
        }
        assert!(Instant::now() < until);
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn setup_timeout_reaps_the_session_without_connecting() {
    let dir = tempfile::tempdir().unwrap();
    let (sh, leader, job) = blocked_setup(dir.path());
    init_failed(sh.rx, "timed out");
    assert_gone(leader);
    assert_gone(job);
}

#[test]
fn setup_cancellation_rejects_early_writes_and_reaps_children() {
    for close in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let (sh, leader, job) = blocked_setup(dir.path());
        let (ack, mut result) = tokio::sync::oneshot::channel();
        sh.tx
            .send(TerminalCommand::InputWithAck(
                b"touch raced\n".to_vec(),
                ack,
            ))
            .unwrap();
        let start = Instant::now();
        if close {
            sh.tx.send(TerminalCommand::Close).unwrap();
        }
        drop(sh.tx);
        closed(sh.rx);
        assert!(result.try_recv().unwrap().is_err());
        assert!(start.elapsed() < Duration::from_secs(3));
        assert!(!dir.path().join("raced").exists());
        assert_gone(leader);
        assert_gone(job);
    }
}

// Queue the writes before releasing the prelude. Even a successful startup
// must not turn these into user commands (or ACKs) after Connected.
#[test]
fn startup_never_replays_queued_input_after_success() {
    let dir = tempfile::tempdir().unwrap();
    let sh = named(launch(
        "sh",
        dir.path(),
        "while [ ! -f ready ]; do sleep 0.01; done",
    ));
    let mut results = Vec::new();
    for _ in 0..32 {
        let (ack, result) = tokio::sync::oneshot::channel();
        sh.tx
            .send(TerminalCommand::InputWithAck(
                b"touch raced\n".to_vec(),
                ack,
            ))
            .unwrap();
        results.push(result);
    }
    std::fs::write(dir.path().join("ready"), "").unwrap();
    connected(&sh);
    for mut result in results {
        assert!(matches!(result.try_recv(), Ok(Err(_))));
    }
    sh.send("printf 'USER:%s!\\n' ready; exit\n");
    sh.until("USER:ready!");
    closed(sh.rx);
    assert!(!dir.path().join("raced").exists());
}
