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
    platform::check_runtime().expect("the packaged ConPTY pair must be present");
    let dll: Vec<_> = "conpty.dll\0".encode_utf16().collect();
    let loaded = unsafe {
        !windows_sys::Win32::System::LibraryLoader::GetModuleHandleW(dll.as_ptr()).is_null()
    };
    eprintln!("bundled ConPTY loaded = {loaded}");
    assert!(
        loaded,
        "the Windows local terminal requires the bundled runtime"
    );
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

fn launch_plan(
    program: &str,
    host: &str,
    cwd: &std::path::Path,
    prelude: Option<&str>,
) -> platform::InteractiveLaunch {
    let path = PathBuf::from(program);
    let shell = path.file_name().unwrap().to_str().unwrap().to_string();
    let args: &[&str] = match shell.as_str() {
        "cmd.exe" => &["/D", "/Q"],
        "pwsh.exe" | "powershell.exe" => &["-NoLogo", "-NoProfile"],
        "bash.exe" => &["--noprofile", "--norc", "-i"],
        _ => &[],
    };
    platform::InteractiveLaunch {
        host: host.into(),
        shell,
        program: path,
        cwd: cwd.into(),
        args: args.iter().map(|s| s.to_string()).collect(),
        env: vec![
            ("USERPROFILE".into(), cwd.display().to_string()),
            ("HOME".into(), cwd.display().to_string()),
            ("APPDATA".into(), cwd.display().to_string()),
            ("LOCALAPPDATA".into(), cwd.display().to_string()),
            ("HISTFILE".into(), "/dev/null".into()),
        ],
        prelude: prelude.map(str::to_owned),
    }
}

fn named(plan: platform::InteractiveLaunch) -> Shell {
    let host = plan.host.clone();
    let (tx, rx) = platform::spawn_interactive(plan, 80, 24);
    match rx.recv_timeout(Duration::from_secs(40)).unwrap() {
        Event::Connected(info) => {
            assert_eq!(info.host, host);
            assert_eq!(info.auth_method, "local");
            assert!(info.fingerprint_sha256.is_none());
        }
        e => panic!("unexpected startup result {e:?}"),
    }
    Shell(tx, rx)
}

fn pwsh() -> &'static str {
    if std::path::Path::new(r"C:\Program Files\PowerShell\7\pwsh.exe").exists() {
        r"C:\Program Files\PowerShell\7\pwsh.exe"
    } else {
        r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
    }
}
const CMD: &str = r"C:\Windows\System32\cmd.exe";

#[test]
fn named_cmd_keeps_environment_and_rejects_failed_setup() {
    let dir = tempfile::tempdir().unwrap();
    let mut plan = launch_plan(
        CMD,
        "local:toolchain",
        dir.path(),
        Some("set A2S_TOKEN=%A2S_SOURCE%-setup"),
    );
    plan.env.extend([
        ("A2S_source".into(), "wrong".into()),
        ("A2S_SOURCE".into(), "RIGHT".into()),
    ]);
    let shell = named(plan);
    shell.send("echo final=%A2S_TOKEN%\r");
    shell.until("final=RIGHT-setup");
    shell.send("exit\r");
    shell.closed();
    let fail = launch_plan(
        CMD,
        "local:bad",
        dir.path(),
        Some("a2s_bad_cmd_for_test.exe"),
    );
    fails(fail, "initialization failed", LIMIT);
}

#[test]
fn named_pwsh_same_executable_different_plans_and_no_early_input() {
    let dir = tempfile::Builder::new()
        .prefix("中文 目录 ")
        .tempdir()
        .unwrap();
    let mut plan=launch_plan(pwsh(),"local:first",dir.path(),
        Some("Start-Sleep -Milliseconds 200; $token=$env:A2S_VALUE; $p=$PID; 'setup-private'; Add-Content -Path counter -Value yes"));
    plan.env.push(("A2S_VALUE".into(), "甲值".into()));
    let (tx, rx) = platform::spawn_interactive(plan, 80, 24);
    let (cb, result) = tokio::sync::oneshot::channel();
    tx.send(Cmd::InputWithAck(b"Set-Content early YES\r".to_vec(), cb))
        .unwrap();
    tx.send(Cmd::Input(b"Set-Content early YES\r".to_vec()))
        .unwrap();
    assert!(ack(result).is_err());
    match rx.recv_timeout(LIMIT).unwrap() {
        Event::Connected(info) => assert_eq!(info.host, "local:first"),
        e => panic!("{e:?}"),
    }
    let first = Shell(tx, rx);
    let mut other = launch_plan(
        pwsh(),
        "local:second",
        dir.path(),
        Some("$token=$env:A2S_VALUE; $p=$PID"),
    );
    other.env.push(("A2S_VALUE".into(), "乙值".into()));
    let second = named(other);
    for (process, tag) in [(&first, "甲值"), (&second, "乙值")] {
        let banner = process.until(">");
        assert!(!banner.contains("setup-private"), "{banner:?}");
        process.send("Remove-Module PSReadLine -ErrorAction Ignore\r");
        process.until(">");
        process.send("Write-Host ('result'+$token+($p -eq $PID)+[Console]::IsInputRedirected)\r");
        let out = process.until(&format!("result{tag}TrueFalse"));
        assert!(!out.contains("setup-private"));
        process.send("Write-Host ('again'+$token)\r");
        process.until(&format!("again{tag}"));
        process.0.send(Cmd::Close).unwrap();
    }
    first.closed();
    second.closed();
    assert!(!dir.path().join("early").exists());
    assert_eq!(
        std::fs::read_to_string(dir.path().join("counter"))
            .unwrap()
            .trim(),
        "yes"
    );
    assert!(std::env::var_os("A2S_VALUE").is_none());
}

fn fails(plan: platform::InteractiveLaunch, reason: &str, timeout: Duration) {
    let (tx, rx) = platform::spawn_with_timeout(plan, 80, 24, timeout);
    let event = rx.recv_timeout(LIMIT + timeout).unwrap();
    match event {
        Event::Error(e) => {
            assert!(e.contains(reason), "{e}");
            assert!(!e.contains("setup-private"));
        }
        e => panic!("unexpected ready {e:?}"),
    }
    assert!(matches!(rx.recv_timeout(LIMIT), Ok(Event::Closed)));
    assert!(tx.send(Cmd::Close).is_err());
}

#[test]
fn named_pwsh_errors_timeout_and_abandon() {
    let dir = tempfile::tempdir().unwrap();
    for error in [
        "throw 'setup-private'",
        "Write-Error 'setup-private'",
        "cmd /d /c exit 7",
    ] {
        fails(
            launch_plan(pwsh(), "local:bad", dir.path(), Some(error)),
            "initialization failed",
            LIMIT,
        );
    }
    fails(
        launch_plan(pwsh(), "local:hung", dir.path(), Some("Start-Sleep 60")),
        "timed out",
        Duration::from_millis(500),
    );
    let plan = launch_plan(pwsh(), "local:closed", dir.path(), Some("Start-Sleep 60"));
    let (tx, rx) = platform::spawn_interactive(plan, 80, 24);
    thread::sleep(Duration::from_millis(350));
    tx.send(Cmd::Close).unwrap();
    assert!(matches!(rx.recv_timeout(LIMIT), Ok(Event::Closed)));
}

#[test]
fn named_git_bash() {
    let bash = r"C:\Program Files\Git\bin\bash.exe";
    if !std::path::Path::new(bash).exists() {
        eprintln!("Git Bash absent");
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let sh = named(launch_plan(
        bash,
        "local:git-test",
        dir.path(),
        Some("export A2S_P=$$"),
    ));
    sh.send("test $A2S_P = $$ && test -t 0 && echo ready$((9*7))\r");
    sh.until("ready63");
    sh.0.send(Cmd::Close).unwrap();
    sh.closed();
    fails(
        launch_plan(bash, "local:bad", dir.path(), Some("false")),
        "initialization failed",
        LIMIT,
    );
}

#[test]
fn first_input_immediately_after_connected_and_resize() {
    for host in ["local", "local:pwsh"] {
        let dir = tempfile::tempdir().unwrap();
        let sh = named(launch_plan(pwsh(), host, dir.path(), None));
        sh.0.send(Cmd::Resize {
            cols: 100,
            rows: 32,
        })
        .unwrap();
        let (cb, result) = tokio::sync::oneshot::channel();
        sh.0.send(Cmd::InputWithAck(
            b"Write-Host ('FIRST'+(123*2))\r".to_vec(),
            cb,
        ))
        .unwrap();
        ack(result).unwrap();
        eprintln!("testing immediate first input on {host}");
        sh.until("FIRST246");
        sh.0.send(Cmd::Close).unwrap();
        sh.closed();
    }
}

#[test]
fn named_vs_bootstraps_same_powershell() {
    let Some(script) = std::env::var_os("AGENT2SSH_TEST_VS_BOOTSTRAP") else {
        eprintln!("VS verification requires AGENT2SSH_TEST_VS_BOOTSTRAP");
        return;
    };
    let script = PathBuf::from(script);
    assert_eq!(script.file_name().unwrap(), "Launch-VsDevShell.ps1");
    assert!(script.is_file() && script.is_absolute());
    let dir = tempfile::tempdir().unwrap();
    let setup=format!("& '{}' -SkipAutomaticLocation -Arch x64 -HostArch x64; $vsPid=$PID; Add-Content -Path counter -Value yes",script.display().to_string().replace('\'',"''"));
    let sh = named(launch_plan(pwsh(), "local:vs", dir.path(), Some(&setup)));
    for n in 1..=2 {
        sh.send(&format!(
            "$cl=where.exe cl; Write-Host ('TOOL{n}'+($vsPid -eq $PID)+[bool]$cl)\r"
        ));
        sh.until(&format!("TOOL{n}TrueTrue"));
    }
    assert_eq!(
        std::fs::read_to_string(dir.path().join("counter"))
            .unwrap()
            .trim(),
        "yes"
    );
    sh.0.send(Cmd::Close).unwrap();
    sh.closed();
}

#[test]
fn named_wsl_distribution() {
    let Ok(distro) = std::env::var("AGENT2SSH_TEST_WSL_DISTRO") else {
        eprintln!("WSL verification requires AGENT2SSH_TEST_WSL_DISTRO");
        return;
    };
    let dir = tempfile::tempdir().unwrap();
    let mut plan = launch_plan(
        r"C:\Windows\System32\wsl.exe",
        &format!("local:wsl:{distro}"),
        dir.path(),
        Some("export A2S_READY=$$"),
    );
    plan.args = vec![
        "-d".into(),
        distro.clone(),
        "--shell-type".into(),
        "login".into(),
    ];
    plan.env.extend([
        ("XDG_CONFIG_HOME".into(), dir.path().display().to_string()),
        (
            "WSLENV".into(),
            "HISTFILE/u:HISTCONTROL/u:XDG_CONFIG_HOME/up".into(),
        ),
        ("HISTCONTROL".into(), "ignorespace".into()),
    ]);
    let sh = named(plan);
    sh.send(" test -t 0 && test $A2S_READY = $$ && test \"$HISTFILE\" = /dev/null && printf 'DIST:%s:%s\\n' \"$WSL_DISTRO_NAME\" \"$((7*9))\"\r");
    sh.until(&format!("DIST:{distro}:63"));
    sh.send(" exit\r");
    sh.closed();
}
