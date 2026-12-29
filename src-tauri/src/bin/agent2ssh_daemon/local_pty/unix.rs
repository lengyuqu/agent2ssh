//! A local shell owns a fresh Unix session and controlling terminal. One worker
//! drives both directions, so a reader never keeps the master open after Close.
use agent2ssh::embedded_ssh::{EmbeddedSshConnectionInfo, TerminalCommand, TerminalEvent};
use std::{
    collections::VecDeque,
    fs::File,
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::process::CommandExt,
    },
    path::PathBuf,
    process::{Child, Command},
    sync::mpsc::{self, Receiver, Sender, SyncSender, TrySendError},
    time::{Duration, Instant},
};

#[path = "unix/startup.rs"]
mod startup;

const TICK: Duration = Duration::from_millis(10);
const STALL: Duration = Duration::from_secs(5);

/// A resolved, single-open snapshot. Never re-read the environment registry
/// here or derive the target from a program shared by multiple environments.
pub(crate) struct InteractiveLaunch {
    pub(crate) host: String,
    pub(crate) program: PathBuf,
    pub(crate) args: Vec<String>,
    pub(crate) cwd: PathBuf,
    pub(crate) env: Vec<(String, String)>,
    pub(crate) prelude: Option<String>,
    pub(crate) shell: String,
}

pub(crate) fn spawn(
    program: PathBuf,
    args: Vec<String>,
    cwd: PathBuf,
    cols: u32,
    rows: u32,
) -> (Sender<TerminalCommand>, Receiver<TerminalEvent>) {
    spawn_interactive(
        InteractiveLaunch {
            host: "local".into(),
            shell: program
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned(),
            program,
            args,
            cwd,
            env: Vec::new(),
            prelude: None,
        },
        cols,
        rows,
    )
}

pub(crate) fn spawn_interactive(
    launch: InteractiveLaunch,
    cols: u32,
    rows: u32,
) -> (Sender<TerminalCommand>, Receiver<TerminalEvent>) {
    let (tx, rx) = mpsc::channel();
    let (events, output) = mpsc::sync_channel(32);
    let worker = events.clone();
    let started = std::thread::Builder::new()
        .name("local-pty".into())
        .spawn(move || {
            let result = run(launch, cols, rows, &rx, &worker);
            for pending in rx.try_iter() {
                reject_input(pending);
            }
            drop(rx);
            if let Err(error) = result {
                finish(&worker, TerminalEvent::Error(error.to_string()));
            }
            finish(&worker, TerminalEvent::Closed);
        });
    if let Err(error) = started {
        let _ = events.send(TerminalEvent::Error(error.to_string()));
        let _ = events.send(TerminalEvent::Closed);
    }
    (tx, output)
}

// A stalled event consumer must not keep a worker alive after its child exits.
fn finish(events: &SyncSender<TerminalEvent>, mut event: TerminalEvent) {
    let end = Instant::now() + Duration::from_millis(250);
    while let Err(TrySendError::Full(unsent)) = events.try_send(event) {
        if Instant::now() >= end {
            break;
        }
        event = unsent;
        std::thread::sleep(TICK);
    }
}

fn reject_input(command: TerminalCommand) {
    if let TerminalCommand::InputWithAck(_, ack) = command {
        let _ = ack.send(Err("Local terminal closed".into()));
    }
}

fn resize(master: &File, cols: u32, rows: u32) -> io::Result<()> {
    let size = libc::winsize {
        ws_col: cols.clamp(1, u16::MAX.into()) as u16,
        ws_row: rows.clamp(1, u16::MAX.into()) as u16,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    // SAFETY: the master and size are live for this ioctl.
    if unsafe { libc::ioctl(master.as_raw_fd(), libc::TIOCSWINSZ, &size) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn pair() -> io::Result<(File, File)> {
    let (mut master, mut slave) = (-1, -1);
    // SAFETY: openpty initializes both descriptors on success. Each is
    // transferred to an owning File exactly once, including on fcntl failure.
    unsafe {
        if libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
        ) < 0
        {
            return Err(io::Error::last_os_error());
        }
        let pair = (File::from_raw_fd(master), File::from_raw_fd(slave));
        for fd in [master, slave] {
            if libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) < 0 {
                return Err(io::Error::last_os_error());
            }
        }
        let flags = libc::fcntl(master, libc::F_GETFL);
        if flags < 0 || libc::fcntl(master, libc::F_SETFL, flags | libc::O_NONBLOCK) < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(pair)
    }
}

fn run(
    launch: InteractiveLaunch,
    cols: u32,
    rows: u32,
    rx: &Receiver<TerminalCommand>,
    events: &SyncSender<TerminalEvent>,
) -> io::Result<()> {
    let mut command = Command::new(launch.program);
    command
        .current_dir(launch.cwd)
        .envs(launch.env)
        .env("TERM", "xterm-256color");
    let startup = match launch.prelude {
        Some(prelude) => Some(startup::Startup::prepare(
            &mut command,
            &launch.shell,
            launch.args,
            &prelude,
        )?),
        None => {
            command.args(launch.args);
            None
        }
    };
    let (mut master, slave) = pair()?;
    resize(&master, cols, rows)?;
    command
        .stdin(slave.try_clone()?)
        .stdout(slave.try_clone()?)
        .stderr(slave);
    // SAFETY: no allocator or locks between fork and exec. stdin is the slave.
    unsafe {
        command.pre_exec(|| {
            if libc::setsid() < 0 || libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = command.spawn()?;
    drop(command);
    // All post-spawn paths, including timeout and cancellation during startup,
    // must pass through the same session cleanup.
    let result = (|| {
        let initial = match startup {
            Some(startup) => match startup.wait(&mut master, &mut child, rx)? {
                Some(bytes) => bytes,
                None => return Ok(()),
            },
            None => Vec::new(),
        };
        pump(&mut master, &mut child, rx, events, launch.host, initial)
    })();
    terminate_session(&mut child);
    drop(master);
    child.wait()?;
    result
}

// Observe the leader without reaping it: its pid must stay reserved until
// cleanup, even if a background job is still holding the slave open.
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn exited(child: &mut Child) -> io::Result<bool> {
    // SAFETY: waitid writes a siginfo for this child only. A zeroed si_pid
    // means no exit was reported by the nonblocking call.
    unsafe {
        let mut info = std::mem::zeroed::<libc::siginfo_t>();
        if libc::waitid(
            libc::P_PID,
            child.id() as _,
            &mut info,
            libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
        ) < 0
        {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                return Ok(false);
            }
            return Err(error);
        }
        Ok(info.si_pid() != 0)
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn exited(child: &mut Child) -> io::Result<bool> {
    Ok(child.try_wait()?.is_some())
}

fn terminate_session(child: &mut Child) {
    let leader = child.id() as libc::pid_t;
    // Give an interactive shell a chance to flush history and hang up jobs.
    // Do not wait indefinitely for shells that trap or ignore SIGHUP.
    if matches!(exited(child), Ok(false)) {
        // SAFETY: the child is still owned and in its own session.
        unsafe {
            libc::kill(leader, libc::SIGHUP);
        }
        let end = Instant::now() + Duration::from_millis(250);
        while Instant::now() < end && matches!(exited(child), Ok(false)) {
            std::thread::sleep(TICK);
        }
    }
    // SAFETY: setsid succeeded before exec. Negative pid addresses this
    // shell's group only. Interactive job control creates additional groups;
    // signal only processes whose kernel session still matches this leader.
    unsafe {
        libc::kill(-leader, libc::SIGKILL);
    }
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    for pid in process_ids() {
        if pid > 1 && pid != leader && unsafe { libc::getsid(pid) } == leader {
            unsafe {
                libc::kill(pid, libc::SIGKILL);
            }
        }
    }
    let _ = child.kill();
}

#[cfg(target_os = "macos")]
fn process_ids() -> Vec<libc::pid_t> {
    // SAFETY: first query the count, then pass a writable pid array in bytes.
    unsafe {
        let count = libc::proc_listallpids(std::ptr::null_mut(), 0).max(0) as usize;
        let mut ids = vec![0; count + 128];
        let written = libc::proc_listallpids(
            ids.as_mut_ptr().cast(),
            std::mem::size_of_val(ids.as_slice()) as _,
        );
        ids.truncate(written.max(0) as usize);
        ids
    }
}

#[cfg(target_os = "linux")]
fn process_ids() -> impl Iterator<Item = libc::pid_t> {
    std::fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .filter_map(|entry| entry.ok()?.file_name().to_str()?.parse().ok())
}

fn pump(
    master: &mut File,
    child: &mut Child,
    rx: &Receiver<TerminalCommand>,
    events: &SyncSender<TerminalEvent>,
    host: String,
    initial: Vec<u8>,
) -> io::Result<()> {
    if events
        .send(TerminalEvent::Connected(EmbeddedSshConnectionInfo {
            host,
            address: "local".into(),
            username: String::new(),
            auth_method: "local".into(),
            fingerprint_sha256: None,
            host_key_algorithm: None,
        }))
        .is_err()
    {
        return Ok(());
    }
    let mut queued = VecDeque::new();
    let mut pending = (!initial.is_empty()).then_some(TerminalEvent::Output(initial));
    let mut stalled = None;
    let mut written = 0;
    let mut last_write = Instant::now();
    let mut buffer = [0; 16384];
    let mut next_check = Instant::now() + Duration::from_millis(100);
    let mut drain_until = None;
    let result = (|| loop {
        // A job can outlive the shell and keep writing to the slave forever.
        // Drain the leader's final output without tying lifetime to slave EOF.
        let now = Instant::now();
        if let Some(deadline) = drain_until {
            if now >= deadline {
                return Ok(());
            }
        } else if now >= next_check {
            if exited(child)? {
                drain_until = Some(now + Duration::from_millis(100));
            }
            next_check = now + Duration::from_millis(100);
        }
        let mut progress = false;
        if pending.is_none() {
            match master.read(&mut buffer) {
                Ok(0) => return Ok(()),
                Ok(n) => pending = Some(TerminalEvent::Output(buffer[..n].to_vec())),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    if drain_until.is_some() {
                        return Ok(());
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                // Linux signals the last slave close as EIO.
                Err(e) if e.raw_os_error() == Some(libc::EIO) => return Ok(()),
                Err(e) => return Err(e),
            }
        }
        if let Some(event) = pending.take() {
            match events.try_send(event) {
                Ok(()) => {
                    progress = true;
                    stalled = None;
                }
                Err(TrySendError::Disconnected(_)) => return Ok(()),
                Err(TrySendError::Full(event)) => {
                    pending = Some(event);
                    if stalled.get_or_insert_with(Instant::now).elapsed() >= STALL {
                        return Err(io::Error::new(
                            io::ErrorKind::TimedOut,
                            "Local output stalled",
                        ));
                    }
                }
            }
        }

        if let Some(front) = queued.front() {
            match front {
                TerminalCommand::Resize { cols, rows } => {
                    resize(master, *cols, *rows)?;
                }
                TerminalCommand::Input(bytes) | TerminalCommand::InputWithAck(bytes, _) => {
                    if written < bytes.len() {
                        match master.write(&bytes[written..]) {
                            Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                            Ok(n) => {
                                written += n;
                                last_write = Instant::now();
                                progress = true;
                            }
                            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                                if last_write.elapsed() >= STALL {
                                    return Err(io::Error::new(
                                        io::ErrorKind::TimedOut,
                                        "Local input stalled",
                                    ));
                                }
                            }
                            Err(e) => return Err(e),
                        }
                    }
                }
                TerminalCommand::Close => return Ok(()),
            }
            if !matches!(front, TerminalCommand::Input(b) | TerminalCommand::InputWithAck(b, _) if written < b.len())
            {
                if let Some(TerminalCommand::InputWithAck(_, ack)) = queued.pop_front() {
                    let _ = ack.send(Ok(()));
                }
                written = 0;
                progress = true;
                last_write = Instant::now();
            }
        }
        // Continue taking commands during backpressure so Close can cancel
        // an outstanding write instead of waiting for the PTY to become ready.
        match rx.recv_timeout(if progress { Duration::ZERO } else { TICK }) {
            Ok(TerminalCommand::Close) | Err(mpsc::RecvTimeoutError::Disconnected) => return Ok(()),
            Ok(command) => {
                if queued.is_empty() {
                    last_write = Instant::now();
                }
                queued.push_back(command);
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
    })();
    for command in queued {
        reject_input(command);
    }
    result
}
