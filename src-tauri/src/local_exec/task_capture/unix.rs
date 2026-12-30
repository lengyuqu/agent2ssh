use super::*;
use std::{
    io,
    os::fd::AsRawFd,
    sync::atomic::{AtomicBool, Ordering},
};

pub(super) struct Control;

impl Control {
    pub(super) fn new(_plan: &EnvironmentPlan) -> Result<Self> {
        Ok(Self)
    }

    pub(super) fn command(&self, plan: &EnvironmentPlan, command: &str) -> Command {
        build_command(plan, command)
    }

    pub(super) fn spawn(self, command: &mut Command) -> io::Result<(Child, Self)> {
        Ok((command.spawn()?, self))
    }

    pub(super) fn is_finished(&mut self, child: &mut Child) -> io::Result<bool> {
        // Leave the task leader unreaped until group cleanup, reserving the
        // group ID even when the leader exited before its last descendant.
        loop {
            let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
            let result = unsafe {
                libc::waitid(
                    libc::P_PID,
                    child.id() as libc::id_t,
                    &mut info,
                    libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
                )
            };
            if result == 0 {
                return Ok(unsafe { info.si_pid() } != 0);
            }
            let error = io::Error::last_os_error();
            if error.kind() != ErrorKind::Interrupted {
                return Err(error);
            }
        }
    }

    pub(super) fn settle(&mut self, child: &mut Child, _natural_exit: bool) -> bool {
        let group = -(child.id() as i32);
        // build_command put this child into a dedicated process group.
        unsafe { libc::kill(group, libc::SIGKILL) };
        let deadline = Instant::now() + Duration::from_secs(1);
        loop {
            if matches!(child.try_wait(), Ok(Some(_))) {
                let group_gone = unsafe { libc::kill(group, 0) } == -1
                    && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
                if group_gone || zombies_only(-group) {
                    return true;
                }
            }
            if Instant::now() >= deadline {
                return false;
            }
            thread::sleep(POLL_INTERVAL);
        }
    }
}

#[cfg(target_os = "linux")]
fn zombies_only(group: i32) -> bool {
    // Containers can leave zombies unreaped for much longer than this task's
    // cleanup window. They have exited and no longer hold task streams.
    let Ok(processes) = std::fs::read_dir("/proc") else {
        return false;
    };
    for process in processes {
        let Ok(process) = process else { return false };
        if process
            .file_name()
            .to_str()
            .and_then(|name| name.parse::<u32>().ok())
            .is_none()
        {
            continue;
        }
        let stat = match std::fs::read(process.path().join("stat")) {
            Ok(stat) => stat,
            Err(error)
                if error.kind() == io::ErrorKind::NotFound
                    || error.raw_os_error() == Some(libc::ESRCH) =>
            {
                continue
            }
            Err(_) => return false,
        };
        let stat = String::from_utf8_lossy(&stat);
        let Some((_, tail)) = stat.rsplit_once(") ") else {
            return false;
        };
        let mut fields = tail.split_whitespace();
        let state = fields.next();
        if fields.nth(1).and_then(|field| field.parse::<i32>().ok()) == Some(group)
            && !matches!(state, Some("Z" | "X"))
        {
            return false;
        }
    }
    true
}

#[cfg(not(target_os = "linux"))]
fn zombies_only(_group: i32) -> bool {
    false
}

pub(super) trait Pipe: Read + AsRawFd + Send + 'static {}
impl<T: Read + AsRawFd + Send + 'static> Pipe for T {}

#[derive(Default)]
pub(super) struct Readers(Arc<AtomicBool>);

impl Readers {
    pub(super) fn prepare<R: Pipe>(&self, pipe: R) -> impl Read + Send + 'static {
        let flag = self.0.clone();
        let fd = pipe.as_raw_fd();
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        let configured =
            flags >= 0 && unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } == 0;
        Reader {
            pipe,
            flag,
            configured,
        }
    }

    pub(super) fn track(&self, _reader: thread::JoinHandle<()>) {}
}

impl Drop for Readers {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
    }
}

struct Reader<R> {
    pipe: R,
    flag: Arc<AtomicBool>,
    configured: bool,
}

impl<R: Read> Read for Reader<R> {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        if !self.configured {
            return Err(io::Error::other(
                "could not configure nonblocking task pipe",
            ));
        }
        while !self.flag.load(Ordering::Acquire) {
            match self.pipe.read(bytes) {
                Err(error) if error.kind() == ErrorKind::WouldBlock => thread::sleep(POLL_INTERVAL),
                other => return other,
            }
        }
        Err(io::Error::other("task output collection ended"))
    }
}
