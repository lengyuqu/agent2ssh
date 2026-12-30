use super::*;
use std::{
    cell::RefCell,
    ffi::c_void,
    io,
    mem::{size_of, zeroed},
    os::windows::{
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
        process::CommandExt,
    },
    ptr::{null, null_mut},
    sync::atomic::{AtomicBool, Ordering},
};
use windows_sys::Win32::{
    Foundation::{HANDLE, INVALID_HANDLE_VALUE},
    System::{Diagnostics::ToolHelp::*, JobObjects::*, Threading::*, IO::CancelSynchronousIo},
};

#[derive(Clone)]
struct WslGroup {
    launcher: PathBuf,
    prefix: Vec<String>,
    receipt: String,
}

impl WslGroup {
    fn wrap(&self, script: &str) -> String {
        // This shell is the session leader and remains available to identify
        // the group while the command is running. Write the identity before
        // invoking any caller-supplied setup or command.
        const RUN: &str = r#"
set -f
umask 077
read -r stat < "/proc/$$/stat" || exit 125
fields=${stat##*) }
set -- "$1" "$2" $fields
printf '%s %s\n' "$$" "${22}" > "$1" || exit 125
/bin/sh -c "$2"
status=$?
exit "$status"
"#;
        format!(
            "exec setsid -w /bin/sh -c {} agent2ssh-task {} {}",
            shell_arg(RUN),
            shell_arg(&self.receipt),
            shell_arg(script)
        )
    }

    fn settle(&self, natural_exit: bool) -> bool {
        // /proc stat fields after the final paren start at field 3. Check
        // birth time before signalling; a recycled group must be left alone.
        // A remaining zombie has exited and cannot hold an output pipe.
        const STOP: &str = r#"
set -f
receipt=$1
[ -s "$receipt" ] || exit 3
read -r group born < "$receipt" || exit 4
case "$group" in ''|*[!0-9]*) exit 4;; esac
case "$born" in ''|*[!0-9]*) exit 4;; esac
[ "$group" -gt 1 ] || exit 4
if [ -r "/proc/$group/stat" ] && read -r stat < "/proc/$group/stat"; then
    set -- ${stat##*) }
    [ "${20}" = "$born" ] && [ "$3" = "$group" ] && [ "$4" = "$group" ] || exit 4
fi
live() {
    for file in /proc/[0-9]*/stat; do
        if ! read -r stat < "$file" 2>/dev/null; then continue; fi
        set -- ${stat##*) }
        if [ "$3" = "$group" ] && [ "$4" = "$group" ] && [ "$1" != Z ] && [ "$1" != X ]; then
            [ "${20}" -ge "$born" ] || return 2
            return 0
        fi
    done
    return 1
}
# Globbing is needed only for the /proc enumeration. The stat fields after the
# comm name contain numbers and the one-letter state.
set +f
live
case $? in
    0) kill -KILL "-$group" 2>/dev/null || : ;;
    2) exit 4 ;;
esac
for attempt in 1 2 3 4 5 6 7 8 9 10; do
    live
    case $? in
        1) rm -f -- "$receipt"; exit 0 ;;
        2) exit 4 ;;
    esac
    sleep 0.1
done
exit 4
"#;
        let Ok(mut verifier) = crate::win_proc::no_window(Command::new(&self.launcher))
            .args(&self.prefix)
            .args([
                "--exec",
                "/bin/sh",
                "-c",
                STOP,
                "agent2ssh-task-stop",
                &self.receipt,
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        else {
            return false;
        };
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            match verifier.try_wait() {
                Ok(Some(status)) => {
                    return status.success() || (natural_exit && status.code() == Some(3))
                }
                Ok(None) if Instant::now() < deadline => thread::sleep(POLL_INTERVAL),
                _ => {
                    let _ = verifier.kill();
                    return false;
                }
            }
        }
    }
}

fn shell_arg(arg: &str) -> String {
    format!("'{}'", arg.replace('\'', "'\\''"))
}

pub(super) struct Control {
    job: OwnedHandle,
    wsl: Option<WslGroup>,
}

impl Control {
    pub(super) fn new(plan: &EnvironmentPlan) -> Result<Self> {
        let wsl = (plan.style == CommandStyle::WslLoginShell).then(|| WslGroup {
            launcher: plan.program.clone(),
            prefix: plan.prefix.clone(),
            receipt: format!("/tmp/agent2ssh-task-{}", uuid::Uuid::new_v4()),
        });
        // The handle is never inherited. Closing it on daemon exit also kills
        // the job, even if the worker did not get a chance to settle.
        unsafe {
            let job = owned(CreateJobObjectW(null(), null()))?;
            let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = zeroed();
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            check(SetInformationJobObject(
                job.as_raw_handle(),
                JobObjectExtendedLimitInformation,
                (&raw const limits).cast(),
                size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            ))?;
            Ok(Self { job, wsl })
        }
    }

    pub(super) fn command(&self, plan: &EnvironmentPlan, command: &str) -> Command {
        match &self.wsl {
            None => build_command(plan, command),
            Some(wsl) => {
                let mut wrapped_plan = plan.clone();
                wrapped_plan.prelude = None;
                build_command(&wrapped_plan, &wsl.wrap(&with_prelude(plan, command)))
            }
        }
    }

    pub(super) fn spawn(self, command: &mut Command) -> io::Result<(Child, Self)> {
        // Start suspended so no code (including a shell prelude) can launch
        // descendants before the process is assigned to the job. Rust's Child
        // exposes the process handle; ToolHelp gives us its sole initial thread.
        let mut child = command
            .creation_flags(CREATE_SUSPENDED | CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW)
            .spawn()?;
        let assigned = unsafe {
            check(AssignProcessToJobObject(
                self.job.as_raw_handle(),
                child.as_raw_handle(),
            ))
        }
        .and_then(|()| resume_initial_thread(child.id()));
        if let Err(error) = assigned {
            let _ = child.kill();
            let _ = child.wait();
            return Err(error);
        }
        Ok((child, self))
    }

    pub(super) fn is_finished(&mut self, child: &mut Child) -> io::Result<bool> {
        child.try_wait().map(|status| status.is_some())
    }

    pub(super) fn settle(&mut self, child: &mut Child, natural_exit: bool) -> bool {
        // Linux descendants are outside the Windows job. Confirm their group
        // exit separately before reclaiming the wsl.exe bridge.
        let wsl_stopped = self.wsl.as_ref().is_none_or(|wsl| wsl.settle(natural_exit));
        unsafe { TerminateJobObject(self.job.as_raw_handle(), 1) };
        let deadline = Instant::now() + Duration::from_secs(1);
        loop {
            if matches!(child.try_wait(), Ok(Some(_))) && self.job_empty() {
                return wsl_stopped;
            }
            if Instant::now() >= deadline {
                return false;
            }
            thread::sleep(POLL_INTERVAL);
        }
    }

    fn job_empty(&self) -> bool {
        unsafe {
            let mut stats: JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = zeroed();
            let result = QueryInformationJobObject(
                self.job.as_raw_handle(),
                JobObjectBasicAccountingInformation,
                (&raw mut stats).cast(),
                size_of::<JOBOBJECT_BASIC_ACCOUNTING_INFORMATION>() as u32,
                null_mut(),
            );
            result != 0 && stats.ActiveProcesses == 0
        }
    }
}

fn resume_initial_thread(pid: u32) -> io::Result<()> {
    unsafe {
        let snapshot = owned(CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0))?;
        let mut entry: THREADENTRY32 = zeroed();
        entry.dwSize = size_of::<THREADENTRY32>() as u32;
        check(Thread32First(snapshot.as_raw_handle(), &mut entry))?;
        loop {
            if entry.th32OwnerProcessID == pid {
                let thread = owned(OpenThread(THREAD_SUSPEND_RESUME, 0, entry.th32ThreadID))?;
                return if ResumeThread(thread.as_raw_handle()) == u32::MAX {
                    Err(io::Error::last_os_error())
                } else {
                    Ok(())
                };
            }
            entry.dwSize = size_of::<THREADENTRY32>() as u32;
            if Thread32Next(snapshot.as_raw_handle(), &mut entry) == 0 {
                return Err(io::Error::other("could not find suspended task thread"));
            }
        }
    }
}

unsafe fn owned(handle: HANDLE) -> io::Result<OwnedHandle> {
    if handle.is_null() || handle == INVALID_HANDLE_VALUE {
        Err(io::Error::last_os_error())
    } else {
        Ok(unsafe { OwnedHandle::from_raw_handle(handle) })
    }
}

fn check(success: i32) -> io::Result<()> {
    if success == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

pub(super) trait Pipe: Read + Send + 'static {}
impl<T: Read + Send + 'static> Pipe for T {}

#[derive(Default)]
pub(super) struct Readers {
    closed: Arc<AtomicBool>,
    handles: RefCell<Vec<thread::JoinHandle<()>>>,
}

impl Readers {
    pub(super) fn prepare<R: Pipe>(&self, pipe: R) -> impl Read + Send + 'static {
        Reader {
            pipe,
            closed: self.closed.clone(),
        }
    }

    pub(super) fn track(&self, reader: thread::JoinHandle<()>) {
        self.handles.borrow_mut().push(reader);
    }
}

impl Drop for Readers {
    fn drop(&mut self) {
        self.closed.store(true, Ordering::Release);
        let handles = self.handles.get_mut();
        // A read can be on its way into the kernel when cancellation starts.
        // Retry briefly, and only ever address reader-owned thread handles.
        for _ in 0..4 {
            handles.retain(|handle| !handle.is_finished());
            if handles.is_empty() {
                break;
            }
            for handle in handles.iter() {
                unsafe { CancelSynchronousIo(handle.as_raw_handle().cast::<c_void>()) };
            }
            thread::sleep(Duration::from_millis(5));
        }
    }
}

struct Reader<R> {
    pipe: R,
    closed: Arc<AtomicBool>,
}

impl<R: Read> Read for Reader<R> {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        if self.closed.load(Ordering::Acquire) {
            return Err(io::Error::other("task output collection ended"));
        }
        self.pipe.read(bytes)
    }
}
