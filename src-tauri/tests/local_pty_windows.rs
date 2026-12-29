#![cfg(windows)]
#[path = "../src/bin/agent2ssh_daemon/local_pty/windows.rs"]
mod platform;

use agent2ssh::embedded_ssh::{TerminalCommand as Cmd, TerminalEvent as Event};
use std::{
    path::PathBuf,
    sync::mpsc::{Receiver, Sender},
    thread,
    time::{Duration, Instant},
};
use windows_sys::Win32::{
    Foundation::{CloseHandle, WAIT_OBJECT_0},
    System::Threading::*,
};

const LIMIT: Duration = Duration::from_secs(12);

struct Shell(Sender<Cmd>, Receiver<Event>);
impl Shell {
    fn open(program: &str, args: &[&str], cwd: PathBuf) -> Self {
        let (tx, rx) = platform::spawn(
            program.into(),
            args.iter().map(|v| v.to_string()).collect(),
            cwd,
            80,
            24,
        );
        match rx.recv_timeout(LIMIT).unwrap() {
            Event::Connected(i) => {
                assert_eq!(
                    (i.host.as_str(), i.address.as_str(), i.auth_method.as_str()),
                    ("local", "local", "local")
                );
                assert!(i.fingerprint_sha256.is_none() && i.host_key_algorithm.is_none());
            }
            e => panic!("{e:?}"),
        }
        Self(tx, rx)
    }
    fn cmd() -> Self {
        Self::open(
            r"C:\Windows\System32\cmd.exe",
            &["/D", "/Q"],
            std::env::temp_dir(),
        )
    }
    fn send(&self, s: &str) {
        self.0.send(Cmd::Input(s.as_bytes().to_vec())).unwrap();
    }
    fn until(&self, needle: &str) -> String {
        let end = Instant::now() + LIMIT;
        let mut b = vec![];
        loop {
            match self
                .1
                .recv_timeout(end.saturating_duration_since(Instant::now()))
            {
                Ok(Event::Output(v)) => {
                    let start = b.len().saturating_sub(3);
                    b.extend_from_slice(&v);
                    for q in b[start.max(b.len().saturating_sub(v.len() + 2))..].windows(3) {
                        if q == b"\x1b[c" {
                            self.send("\x1b[?1;2c");
                        }
                    }
                    for q in b[start..].windows(4) {
                        if q == b"\x1b[6n" {
                            self.send("\x1b[1;1R");
                        }
                        if q == b"\x1b[0c" {
                            self.send("\x1b[?1;2c");
                        }
                    }
                    let text = String::from_utf8_lossy(&b);
                    if text.contains(needle) {
                        return text.into_owned();
                    }
                }
                other => panic!(
                    "expected {needle} got {other:?}: {:?}",
                    String::from_utf8_lossy(&b)
                ),
            }
        }
    }
    fn closed(self) {
        let end = Instant::now() + LIMIT;
        loop {
            match self
                .1
                .recv_timeout(end.saturating_duration_since(Instant::now()))
                .unwrap()
            {
                Event::Output(_) => {}
                Event::Closed => break,
                e => panic!("{e:?}"),
            }
        }
        assert!(matches!(
            self.1.recv_timeout(LIMIT),
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected)
        ));
    }
}
fn ack(mut rx: tokio::sync::oneshot::Receiver<Result<(), String>>) -> Result<(), String> {
    let end = Instant::now() + LIMIT;
    loop {
        match rx.try_recv() {
            Ok(value) => return value,
            Err(tokio::sync::oneshot::error::TryRecvError::Empty) if Instant::now() < end => {
                thread::sleep(Duration::from_millis(5))
            }
            e => panic!("missing ACK {e:?}"),
        }
    }
}
#[test]
fn cmd_preserves_state_ack_and_normal_exit() {
    let sh = Shell::cmd();
    sh.until(">");
    let (tx, rx) = tokio::sync::oneshot::channel();
    sh.0.send(Cmd::InputWithAck(b"set A2S=forty\r".to_vec(), tx))
        .unwrap();
    ack(rx).unwrap();
    sh.send("echo %A2S%-two\r");
    sh.until("forty-two");
    sh.send("exit\r");
    sh.closed();
}

#[test]
fn continuous_output_then_consumer_disconnect() {
    let sh = Shell::cmd();
    sh.until(">");
    sh.send("for /L %i in (1,1,3000) do @echo line%i\r");
    thread::sleep(Duration::from_millis(100));
    sh.until("line3000");
    drop(sh.1);
    let end = Instant::now() + LIMIT;
    while sh.0.send(Cmd::Input(b"echo still-here\r".to_vec())).is_ok() {
        assert!(Instant::now() < end);
        thread::sleep(Duration::from_millis(30));
    }
}

#[test]
fn invalid_launch_never_connects() {
    for (program, cwd) in [
        ("does-not-exist-l1.exe", std::env::temp_dir()),
        (
            r"C:\Windows\System32\cmd.exe",
            std::env::temp_dir().join("not-an-a2s-directory"),
        ),
    ] {
        let (tx, rx) = platform::spawn(program.into(), vec![], cwd, 80, 24);
        let (cb, result) = tokio::sync::oneshot::channel();
        if tx.send(Cmd::InputWithAck(vec![1], cb)).is_ok() {
            assert!(ack(result).is_err());
        }
        assert!(matches!(rx.recv_timeout(LIMIT), Ok(Event::Error(_))));
        Shell(tx, rx).closed();
    }
}

fn handles() -> u32 {
    let mut count = 0;
    unsafe {
        assert_ne!(GetProcessHandleCount(GetCurrentProcess(), &mut count), 0);
    }
    count
}
#[test]
fn close_under_pressure_and_drop() {
    // Account separately for the process-wide console and thread runtime
    // initialized by the first use. Each subsequent cycle must be stable.
    let cold = handles();
    let warm = Shell::cmd();
    warm.until(">");
    warm.0.send(Cmd::Close).unwrap();
    warm.closed();
    thread::sleep(Duration::from_millis(100));
    let before = handles();
    eprintln!("cold={cold}, warm={before}");
    for n in 0..16 {
        let sh = Shell::cmd();
        sh.until(">");
        if n % 2 == 0 {
            sh.send("ping -n 30 127.0.0.1\r");
            sh.until("TTL=");
            let (tx, rx) = tokio::sync::oneshot::channel();
            sh.0.send(Cmd::InputWithAck(vec![b'x'; 4_000_000], tx))
                .unwrap();
            thread::sleep(Duration::from_millis(40));
            sh.0.send(Cmd::Close).unwrap();
            assert!(ack(rx).is_err());
            sh.closed();
        } else {
            let Shell(tx, rx) = sh;
            drop(tx);
            while !matches!(rx.recv_timeout(LIMIT).unwrap(), Event::Closed) {}
            eprintln!("round {} handles {}", n + 1, handles());
        }
    }
    thread::sleep(Duration::from_millis(100));
    let after = handles();
    eprintln!("runner={} handles {before} -> {after}", std::process::id());
    assert!(after <= before + 2);
}

#[test]
fn powershell_console_resize_interrupt_and_tree() {
    let temp = tempfile::Builder::new()
        .prefix("终端 测试 ")
        .tempdir()
        .unwrap();
    let program = if std::path::Path::new(r"C:\Program Files\PowerShell\7\pwsh.exe").exists() {
        r"C:\Program Files\PowerShell\7\pwsh.exe"
    } else {
        r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
    };
    eprintln!("shell = {program}");
    let sh = Shell::open(program, &["-NoLogo", "-NoProfile"], temp.path().into());
    sh.until(">");
    let dll: Vec<_> = "conpty.dll\0".encode_utf16().collect();
    let loaded = unsafe {
        !windows_sys::Win32::System::LibraryLoader::GetModuleHandleW(dll.as_ptr()).is_null()
    };
    eprintln!("bundled ConPTY loaded = {loaded}");
    if std::env::current_exe()
        .unwrap()
        .with_file_name("OpenConsole.exe")
        .exists()
    {
        assert!(loaded);
    }
    sh.send("Remove-Module PSReadLine -ErrorAction Ignore\r");
    sh.until(">");
    let dimensions="Write-Host ('SIZE'+[Console]::WindowWidth+'x'+[Console]::WindowHeight+'-'+[Console]::IsInputRedirected+'-'+[Console]::IsOutputRedirected)\r";
    sh.send(dimensions);
    sh.until("SIZE80x24-False-False");
    sh.0.send(Cmd::Resize {
        cols: 103,
        rows: 31,
    })
    .unwrap();
    thread::sleep(Duration::from_millis(100));
    sh.send(dimensions);
    sh.until("SIZE103x31-False-False");
    sh.send("Write-Host ('路径'+$PWD.Path.Contains('终端 测试 ')); Write-Host ('中'+'断开始'); Start-Sleep 60\r");
    let out = sh.until("中断开始");
    assert!(out.contains("路径True"));
    sh.send("\x03");
    sh.until(">");
    sh.send("Write-Host ('after'+(4*9))\r");
    sh.until("after36");
    sh.send("[Console]::Write(([char]27).ToString()+'[?1049h'+'ALT'+(7*8)+([char]27)+'[?1049l')\r");
    sh.until("ALT56");
    sh.send("$p=Start-Process ping -ArgumentList '-n 60 127.0.0.1' -NoNewWindow -PassThru; [IO.File]::WriteAllText((Join-Path $pwd 'pids'),\"$PID $($p.Id)\"); Write-Host ('tree'+(3*7))\r");
    sh.until("tree21");
    let ids = std::fs::read_to_string(temp.path().join("pids")).unwrap();
    eprintln!("parent child: {ids}");
    let procs: Vec<_> = ids
        .split_whitespace()
        .map(|s| unsafe {
            let p = OpenProcess(PROCESS_SYNCHRONIZE, 0, s.parse().unwrap());
            assert!(!p.is_null());
            p
        })
        .collect();
    assert_eq!(procs.len(), 2);
    sh.0.send(Cmd::Close).unwrap();
    sh.closed();
    for p in procs {
        unsafe {
            assert_eq!(WaitForSingleObject(p, 3000), WAIT_OBJECT_0);
            CloseHandle(p);
        }
    }
}
