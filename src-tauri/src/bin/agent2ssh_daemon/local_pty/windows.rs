//! Local interactive shell. Only the supervisor owns the HPCON and the job.
//! Neither pipe can share a worker with the other pipe or the close path.
#[path = "windows/startup.rs"]
mod startup;
use startup::Startup;

use agent2ssh::embedded_ssh::{EmbeddedSshConnectionInfo, TerminalCommand, TerminalEvent};
use std::{
    ffi::OsStr,
    fs::File,
    io::{self, Read, Write},
    mem::{size_of, zeroed},
    os::windows::{
        ffi::OsStrExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
    },
    path::PathBuf,
    ptr::{null, null_mut},
    sync::{
        mpsc::{self, Receiver, Sender},
        Arc, Mutex,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use windows_sys::Win32::{
    Foundation::{FreeLibrary, HANDLE, HMODULE, WAIT_TIMEOUT},
    System::{
        Console::{COORD, HPCON},
        JobObjects::*,
        LibraryLoader::*,
        Pipes::CreatePipe,
        Threading::*,
        IO::CancelSynchronousIo,
    },
};

/// Already-resolved, immutable-at-dispatch interactive plan. No lookup of
/// hosts, named environments or shell paths is performed by the adapter.
pub(crate) struct InteractiveLaunch {
    pub(crate) host: String,
    pub(crate) program: PathBuf,
    pub(crate) args: Vec<String>,
    pub(crate) cwd: PathBuf,
    pub(crate) env: Vec<(String, String)>,
    pub(crate) prelude: Option<String>,
    pub(crate) shell: String,
}

type Create = unsafe extern "system" fn(COORD, HANDLE, HANDLE, u32, *mut HPCON) -> i32;
type Resize = unsafe extern "system" fn(HPCON, COORD) -> i32;
type Close = unsafe extern "system" fn(HPCON);

struct Library(HMODULE);
impl Drop for Library {
    fn drop(&mut self) {
        unsafe {
            FreeLibrary(self.0);
        }
    }
}

struct Api {
    create: Create,
    resize: Resize,
    close: Close,
    _library: Library,
}

impl Api {
    // The package owns both the API and console host. Always resolve the DLL
    // by its full sibling path, irrespective of the working directory or PATH.
    fn bundled() -> io::Result<Self> {
        let dir = std::env::current_exe()?.with_file_name("conpty.dll");
        Self::load(&dir)
    }

    fn load(path: &std::path::Path) -> io::Result<Self> {
        for file in ["conpty.dll", "OpenConsole.exe"] {
            if !path.with_file_name(file).is_file() {
                return Err(io::Error::new(
                    io::ErrorKind::NotFound,
                    format!("Bundled ConPTY missing {file} beside the daemon"),
                ));
            }
        }
        let dll = wide(path.as_os_str())?;
        unsafe {
            let h = LoadLibraryExW(
                dll.as_ptr(),
                null_mut(),
                LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32,
            );
            if h.is_null() {
                return Err(io::Error::other(format!(
                    "Cannot load bundled conpty.dll: {}",
                    io::Error::last_os_error()
                )));
            }
            let library = Library(h);
            // Signatures from the package's inc/conpty.h. Keep its module
            // reference until after the final ConptyClosePseudoConsole.
            let missing = || io::Error::other("Bundled conpty.dll is missing required API exports");
            Ok(Self {
                create: std::mem::transmute::<_, Create>(
                    GetProcAddress(h, c"ConptyCreatePseudoConsole".as_ptr().cast())
                        .ok_or_else(missing)?,
                ),
                resize: std::mem::transmute::<_, Resize>(
                    GetProcAddress(h, c"ConptyResizePseudoConsole".as_ptr().cast())
                        .ok_or_else(missing)?,
                ),
                close: std::mem::transmute::<_, Close>(
                    GetProcAddress(h, c"ConptyClosePseudoConsole".as_ptr().cast())
                        .ok_or_else(missing)?,
                ),
                _library: library,
            })
        }
    }
}

pub(crate) fn check_runtime() -> io::Result<()> {
    Api::bundled().map(drop)
}

struct Console(Api, HPCON);
impl Drop for Console {
    fn drop(&mut self) {
        unsafe { (self.0.close)(self.1) }
    }
}

fn check(ok: i32) -> io::Result<()> {
    if ok == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}
fn hresult(hr: i32) -> io::Result<()> {
    if hr < 0 {
        Err(io::Error::other(format!("ConPTY HRESULT {hr:#010x}")))
    } else {
        Ok(())
    }
}
fn size(cols: u32, rows: u32) -> COORD {
    let dim = |n: u32| n.clamp(1, i16::MAX as u32) as i16;
    COORD {
        X: dim(cols),
        Y: dim(rows),
    }
}
fn pipe() -> io::Result<(File, File)> {
    let (mut r, mut w) = (null_mut(), null_mut());
    unsafe {
        check(CreatePipe(&mut r, &mut w, null(), 0))?;
        Ok((File::from_raw_handle(r), File::from_raw_handle(w)))
    }
}
fn wide(s: &OsStr) -> io::Result<Vec<u16>> {
    let mut v: Vec<_> = s.encode_wide().collect();
    if v.contains(&0) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "embedded NUL"));
    }
    v.push(0);
    Ok(v)
}

// Quote each argument for the Windows CRT, including trailing backslashes.
fn command_line(program: &[u16], args: &[String]) -> io::Result<Vec<u16>> {
    let mut line = vec![34];
    line.extend_from_slice(&program[..program.len() - 1]);
    line.push(34);
    for arg in args {
        // wsl.exe parses its own raw option prefix. Quoting "-d" turns
        // that option into a Linux command, even though CRT apps accept it.
        if !arg.is_empty() && !arg.contains([' ', '\t', '"']) {
            line.push(32);
            let raw = wide(OsStr::new(arg))?;
            line.extend_from_slice(&raw[..raw.len() - 1]);
            continue;
        }
        line.extend([32, 34]);
        let mut slashes = 0;
        for c in wide(OsStr::new(arg))? {
            if c == 92 {
                slashes += 1;
                continue;
            }
            let count = match c {
                34 => slashes * 2 + 1,
                0 => slashes * 2,
                _ => slashes,
            };
            line.extend(std::iter::repeat_n(92, count));
            slashes = 0;
            line.push(if c == 0 { 34 } else { c });
        }
    }
    line.push(0);
    Ok(line)
}

struct Attributes(Vec<usize>);
impl Drop for Attributes {
    fn drop(&mut self) {
        unsafe { DeleteProcThreadAttributeList(self.0.as_mut_ptr().cast()) }
    }
}

fn launch(
    plan: &InteractiveLaunch,
    startup: Option<&Startup>,
    console: &Console,
) -> io::Result<(OwnedHandle, OwnedHandle)> {
    let app = wide(plan.program.as_os_str())?;
    let mut line = command_line(&app, &plan.args)?;
    if let Some(suffix) = startup.and_then(|s| s.cmd_suffix.as_ref()) {
        line.pop();
        line.extend(wide(OsStr::new(suffix))?);
    }
    let cwd = wide(plan.cwd.as_os_str())?;
    let env = if plan.env.is_empty() {
        None
    } else {
        Some(startup::environment(&plan.env)?)
    };
    unsafe {
        let job = CreateJobObjectW(null(), null());
        if job.is_null() {
            return Err(io::Error::last_os_error());
        }
        let job = OwnedHandle::from_raw_handle(job);
        let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = zeroed();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        check(SetInformationJobObject(
            job.as_raw_handle(),
            JobObjectExtendedLimitInformation,
            (&raw const limits).cast(),
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        ))?;

        // Assign atomically at creation, before the shell can start children.
        let jobs = [job.as_raw_handle()];
        let mut bytes = 0;
        InitializeProcThreadAttributeList(null_mut(), 2, 0, &mut bytes);
        if bytes == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut storage = vec![0usize; bytes.div_ceil(size_of::<usize>())];
        let list = storage.as_mut_ptr().cast();
        check(InitializeProcThreadAttributeList(list, 2, 0, &mut bytes))?;
        let _attributes = Attributes(storage);
        check(UpdateProcThreadAttribute(
            list,
            0,
            PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize,
            console.1 as *const _,
            size_of::<HPCON>(),
            null_mut(),
            null(),
        ))?;
        check(UpdateProcThreadAttribute(
            list,
            0,
            PROC_THREAD_ATTRIBUTE_JOB_LIST as usize,
            jobs.as_ptr().cast(),
            size_of::<HANDLE>(),
            null_mut(),
            null(),
        ))?;
        let mut startup: STARTUPINFOEXW = zeroed();
        startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
        // A daemon may itself have redirected streams. Request null handles
        // explicitly so the shell attaches to ConPTY instead of those streams.
        startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        startup.lpAttributeList = list;
        let mut pi: PROCESS_INFORMATION = zeroed();
        check(CreateProcessW(
            app.as_ptr(),
            line.as_mut_ptr(),
            null(),
            null(),
            0,
            EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
            env.as_ref().map_or(null(), |v| v.as_ptr().cast()),
            cwd.as_ptr(),
            &startup.StartupInfo,
            &mut pi,
        ))?;
        drop(OwnedHandle::from_raw_handle(pi.hThread));
        Ok((job, OwnedHandle::from_raw_handle(pi.hProcess)))
    }
}

type Ack = tokio::sync::oneshot::Sender<Result<(), String>>;
struct Input(Vec<u8>, Option<Ack>);

impl Drop for Input {
    fn drop(&mut self) {
        // Includes queued requests discarded after a failed or cancelled write.
        if let Some(ack) = self.1.take() {
            let _ = ack.send(Err("ConPTY input closed".into()));
        }
    }
}

fn reject(cmd: TerminalCommand) {
    if let TerminalCommand::InputWithAck(_, ack) = cmd {
        let _ = ack.send(Err("local terminal closed".into()));
    }
}

type WriteStart = Arc<Mutex<Option<Instant>>>;

fn write_loop(mut pipe: File, rx: Receiver<Input>, active: WriteStart) -> io::Result<()> {
    for mut input in rx {
        let result = input.0.chunks(16384).try_for_each(|chunk| {
            *active.lock().unwrap() = Some(Instant::now());
            pipe.write_all(chunk)
        });
        *active.lock().unwrap() = None;
        if let Some(ack) = input.1.take() {
            let _ = ack.send(result.as_ref().map(|_| ()).map_err(ToString::to_string));
        }
        result?;
    }
    Ok(())
}

fn read_loop(mut pipe: File, events: Sender<TerminalEvent>) -> io::Result<()> {
    let mut buf = [0; 16384];
    loop {
        match pipe.read(&mut buf) {
            Ok(0) => return Ok(()),
            Ok(n) => {
                if events
                    .send(TerminalEvent::Output(buf[..n].to_vec()))
                    .is_err()
                {
                    return Ok(());
                }
            }
            Err(e) if e.kind() == io::ErrorKind::BrokenPipe => return Ok(()),
            Err(e) => return Err(e),
        }
    }
}

const TICK: Duration = Duration::from_millis(10);
fn join(worker: JoinHandle<io::Result<()>>, cancel: bool) -> io::Result<()> {
    // Cancel can race with the worker entering ReadFile/WriteFile. Repeat
    // until completion. The worker alone closes its own handle.
    while !worker.is_finished() {
        unsafe {
            CancelSynchronousIo(worker.as_raw_handle());
        }
        thread::sleep(TICK);
    }
    let result = worker
        .join()
        .map_err(|_| io::Error::other("ConPTY worker panicked"))?;
    if cancel {
        Ok(())
    } else {
        result
    }
}

/// Wait outside the async daemon and keep cancellation responsive. A resize
/// during setup is applied before Connected. Early input is never buffered for
/// later delivery, even if the shell finished while it was queued.
fn await_startup(
    result: Receiver<io::Result<()>>,
    commands: &Receiver<TerminalCommand>,
    active: impl Fn() -> bool,
    initial: COORD,
    timeout: Duration,
) -> io::Result<Option<COORD>> {
    let deadline = Instant::now() + timeout;
    let mut requested = None;
    loop {
        if Instant::now() >= deadline {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "shell initialization timed out",
            ));
        }
        match commands.try_recv() {
            Ok(TerminalCommand::Close) | Err(mpsc::TryRecvError::Disconnected) => return Ok(None),
            Ok(TerminalCommand::Resize { cols, rows }) => requested = Some(size(cols, rows)),
            Ok(TerminalCommand::InputWithAck(_, ack)) => {
                let _ = ack.send(Err("local terminal is not ready".into()));
            }
            Ok(TerminalCommand::Input(_)) => {}
            Err(mpsc::TryRecvError::Empty) => {
                match result.try_recv() {
                    Ok(verdict) => {
                        verdict?;
                        if active() {
                            return Ok(Some(requested.unwrap_or(initial)));
                        }
                    }
                    Err(mpsc::TryRecvError::Empty) if active() => {
                        thread::sleep(TICK);
                        continue;
                    }
                    _ => {}
                }
                return Err(io::Error::other("shell exited during initialization"));
            }
        }
    }
}

fn run(
    mut plan: InteractiveLaunch,
    timeout: Duration,
    initial: COORD,
    commands: &Receiver<TerminalCommand>,
    events: &Sender<TerminalEvent>,
) -> io::Result<()> {
    let mut startup = if plan.host == "local" && plan.prelude.is_none() {
        None
    } else {
        Some(Startup::prepare(&mut plan)?)
    };
    let (input, writer) = pipe()?;
    let (mut reader, output) = pipe()?;
    let api = Api::bundled()?;
    let mut hpc = 0;
    hresult(unsafe {
        (api.create)(
            initial,
            input.as_raw_handle(),
            output.as_raw_handle(),
            0,
            &mut hpc,
        )
    })?;
    let console = Console(api, hpc);
    drop((input, output));
    let (job, process) = launch(&plan, startup.as_ref(), &console)?;
    let (tx, rx) = mpsc::sync_channel(128);
    let active = WriteStart::default();
    let monitor = active.clone();
    let write = thread::Builder::new().spawn(move || write_loop(writer, rx, active))?;
    let sink = events.clone();
    let (ready, start) = mpsc::channel();
    let (verified, result) = mpsc::channel();
    let responses = tx.clone();
    let probe = startup.as_mut().and_then(|s| s.input.take());
    let starting = startup.is_some();
    let read = thread::Builder::new().spawn(move || {
        let tail = if let Some(boot) = startup {
            let verdict = boot.wait(&mut reader, &responses);
            match verdict {
                Ok(tail) => {
                    let _ = verified.send(Ok(()));
                    tail
                }
                Err(err) => {
                    let _ = verified.send(Err(err));
                    return Ok(());
                }
            }
        } else {
            vec![]
        };
        drop(responses);
        if start.recv().is_err() {
            return Ok(());
        }
        if !tail.is_empty() && sink.send(TerminalEvent::Output(tail)).is_err() {
            return Ok(());
        }
        read_loop(reader, sink)
    });
    let read = match read {
        Ok(handle) => handle,
        Err(e) => {
            drop(tx);
            join(write, true)?;
            return Err(e);
        }
    };
    let alive = || {
        !read.is_finished()
            && !write.is_finished()
            && unsafe { WaitForSingleObject(process.as_raw_handle(), 0) } == WAIT_TIMEOUT
    };
    let connect = || -> io::Result<bool> {
        if let Some(bytes) = probe {
            tx.try_send(Input(bytes, None))
                .map_err(|_| io::Error::other("shell initialization input failed"))?;
        }
        if starting {
            let Some(requested) = await_startup(result, commands, alive, initial, timeout)? else {
                return Ok(false);
            };
            if requested.X != initial.X || requested.Y != initial.Y {
                hresult(unsafe { (console.0.resize)(console.1, requested) })?;
            }
        }
        let connected = events
            .send(TerminalEvent::Connected(EmbeddedSshConnectionInfo {
                host: plan.host,
                address: "local".into(),
                username: String::new(),
                auth_method: "local".into(),
                fingerprint_sha256: None,
                host_key_algorithm: None,
            }))
            .is_ok();
        let _ = ready.send(());
        Ok(connected)
    };
    let connected = connect();
    let mut status = Ok(());
    while matches!(connected, Ok(true)) && alive() {
        // The WS loop awaits ACK before it can observe a remote close. Do not
        // rely on a Close command to escape a console that stops consuming input.
        if monitor
            .lock()
            .unwrap()
            .is_some_and(|t| t.elapsed() > Duration::from_secs(8))
        {
            status = Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "ConPTY input stalled",
            ));
            break;
        }
        let input = match commands.recv_timeout(TICK) {
            Ok(TerminalCommand::Input(bytes)) => Input(bytes, None),
            Ok(TerminalCommand::InputWithAck(bytes, ack)) => Input(bytes, Some(ack)),
            Ok(TerminalCommand::Resize { cols, rows }) => {
                status = hresult(unsafe { (console.0.resize)(console.1, size(cols, rows)) });
                if status.is_err() {
                    break;
                }
                continue;
            }
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            _ => break,
        };
        if let Err(e) = tx.try_send(input) {
            status = Err(io::Error::other(format!("ConPTY input: {e}")));
            break;
        }
    }
    let failed_write = write.is_finished();
    drop(tx);
    drop(job);
    // Keep draining until ConptyClosePseudoConsole has flushed its final frame.
    drop(console);
    unsafe {
        WaitForSingleObject(process.as_raw_handle(), 2000);
    }
    let written = join(write, !failed_write);
    for _ in 0..100 {
        if read.is_finished() {
            break;
        }
        thread::sleep(TICK);
    }
    let cancel = !read.is_finished();
    let drained = join(read, cancel);
    connected.and(status).and(written).and(drained)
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
            program,
            args,
            cwd,
            env: vec![],
            prelude: None,
            shell: String::new(),
        },
        cols,
        rows,
    )
}

pub(crate) fn spawn_interactive(
    plan: InteractiveLaunch,
    cols: u32,
    rows: u32,
) -> (Sender<TerminalCommand>, Receiver<TerminalEvent>) {
    spawn_with_timeout(plan, cols, rows, Duration::from_secs(120))
}

pub(super) fn spawn_with_timeout(
    plan: InteractiveLaunch,
    cols: u32,
    rows: u32,
    timeout: Duration,
) -> (Sender<TerminalCommand>, Receiver<TerminalEvent>) {
    let (tx, commands) = mpsc::channel();
    let (events, rx) = mpsc::channel();
    let sink = events.clone();
    if let Err(e) = thread::Builder::new()
        .name("local-conpty".into())
        .spawn(move || {
            if let Err(e) = run(plan, timeout, size(cols, rows), &commands, &sink) {
                let _ = sink.send(TerminalEvent::Error(format!("Local ConPTY: {e}")));
            }
            for cmd in commands.try_iter() {
                reject(cmd);
            }
            drop(commands);
            let _ = sink.send(TerminalEvent::Closed);
        })
    {
        let _ = events.send(TerminalEvent::Error(e.to_string()));
        let _ = events.send(TerminalEvent::Closed);
    }
    (tx, rx)
}
