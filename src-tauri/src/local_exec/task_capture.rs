//! Observed capture for independent daemon tasks. The synchronous local-exec
//! entry point keeps its existing launch and completion contract.
use super::*;
use crate::{embedded_ssh::ExecObserver, ws_drain::ShutdownToken};
use anyhow::Context;
use std::{process::ExitStatus, sync::Arc};

#[cfg(unix)]
#[path = "task_capture/unix.rs"]
mod platform;
#[cfg(windows)]
#[path = "task_capture/windows.rs"]
mod platform;

pub const LOCAL_TASKS_CAPABILITY: &str = "local.tasks";

pub struct LocalTaskLaunch {
    pub(crate) plan: EnvironmentPlan,
    pub(crate) context: LocalLaunchContext,
    fingerprint: [u8; 32],
}

impl LocalTaskLaunch {
    pub fn fingerprint(&self) -> [u8; 32] {
        self.fingerprint
    }
}

pub fn resolve_local_task_launch(
    host: &str,
    context: LocalLaunchContext,
) -> Result<LocalTaskLaunch> {
    if container_target_for_host(host).is_some() {
        anyhow::bail!("local tasks require a local shell environment");
    }
    let launch = resolve_local_launch(host, &context)?;
    if launch.plan.style == CommandStyle::WslLoginShell && launch.plan.prefix.is_empty() {
        anyhow::bail!(
            "cannot determine the WSL distribution for this task; select local:wsl:<distribution>"
        );
    }
    Ok(LocalTaskLaunch {
        fingerprint: launch.fingerprint()?,
        plan: launch.plan,
        context,
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LocalTaskStop {
    Cancelled,
    TimedOut,
    Unknown,
    StartFailed,
}

#[derive(Debug, thiserror::Error)]
#[error("{message}")]
pub struct LocalTaskInterruption {
    pub reason: LocalTaskStop,
    pub dispatched: bool,
    pub process_stopped: bool,
    pub output_complete: bool,
    message: String,
}

impl LocalTaskInterruption {
    fn before_dispatch(reason: LocalTaskStop, message: impl ToString) -> Self {
        Self {
            reason,
            dispatched: false,
            process_stopped: true,
            output_complete: true,
            message: message.to_string(),
        }
    }
}

type ReaderOutput = (ReaderStream, BoundedCapture, bool);

pub(crate) fn capture(
    plan: &EnvironmentPlan,
    command: &str,
    stdin: Option<&[u8]>,
    timeout_secs: u64,
    max_bytes: usize,
    shutdown: Option<ShutdownToken>,
    observer: Arc<dyn ExecObserver>,
) -> Result<CapturedExec> {
    let cancelled = || {
        observer.stop_requested()
            || shutdown
                .as_ref()
                .is_some_and(ShutdownToken::is_cancelled_now)
    };
    let child_depth = check_exec_depth()?;
    let timeout = Duration::from_secs(timeout_secs);
    Instant::now()
        .checked_add(timeout)
        .context("local task timeout is too large")?;
    let control = platform::Control::new(plan)?;
    let mut process = control.command(plan, command);
    process
        .env(DEPTH_ENV, child_depth.to_string())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if cancelled() || !observer.begin_dispatch() {
        return Err(LocalTaskInterruption::before_dispatch(
            LocalTaskStop::Cancelled,
            "local task cancelled before dispatch",
        )
        .into());
    }
    let (mut child, mut control) = control.spawn(&mut process).map_err(|error| {
        LocalTaskInterruption::before_dispatch(
            LocalTaskStop::StartFailed,
            format!("failed to start {}: {error}", plan.label),
        )
    })?;
    let deadline = Instant::now() + timeout;
    let (tx, rx) = mpsc::channel();
    let reader_control = platform::Readers::default();
    if let Some(pipe) = child.stdout.take() {
        start_reader(
            &reader_control,
            pipe,
            max_bytes,
            ReaderStream::Stdout,
            &tx,
            observer.clone(),
        );
    }
    if let Some(pipe) = child.stderr.take() {
        start_reader(
            &reader_control,
            pipe,
            max_bytes,
            ReaderStream::Stderr,
            &tx,
            observer.clone(),
        );
    }
    drop(tx);
    write_child_input(&mut child, stdin);

    let completion = loop {
        match control.is_finished(&mut child) {
            Ok(true) => break Ok(()),
            Err(_) => break Err(LocalTaskStop::Unknown),
            Ok(false) if cancelled() => break Err(LocalTaskStop::Cancelled),
            Ok(false) if Instant::now() >= deadline => break Err(LocalTaskStop::TimedOut),
            Ok(false) => thread::sleep(POLL_INTERVAL),
        }
    };
    let mut streams = Streams::new(max_bytes);
    // Give the readers a chance to drain a normally exiting process. If a
    // descendant is still holding stdout/stderr, cleanup below releases it.
    if completion.is_ok() {
        streams.collect(&rx, STREAM_SETTLE_GRACE);
    }
    let stopped = control.settle(&mut child, completion.is_ok());
    streams.collect(&rx, STREAM_SETTLE_GRACE);
    drop(reader_control);
    let completion = completion.and_then(|()| {
        child
            .try_wait()
            .ok()
            .flatten()
            .ok_or(LocalTaskStop::Unknown)
    });
    finish(completion, streams, stopped, timeout_secs)
}

fn start_reader<R: platform::Pipe>(
    control: &platform::Readers,
    pipe: R,
    max_bytes: usize,
    stream: ReaderStream,
    tx: &mpsc::Sender<ReaderOutput>,
    observer: Arc<dyn ExecObserver>,
) {
    let tx = tx.clone();
    let reader = control.prepare(pipe);
    control.track(spawn_observed_reader(
        reader,
        max_bytes,
        stream,
        Some(observer),
        move |capture, complete| {
            let _ = tx.send((stream, capture, complete));
        },
    ));
}

struct Streams {
    stdout: BoundedCapture,
    stderr: BoundedCapture,
    complete: bool,
    closed: usize,
}

impl Streams {
    fn new(max_bytes: usize) -> Self {
        Self {
            stdout: BoundedCapture::new(max_bytes),
            stderr: BoundedCapture::new(max_bytes),
            complete: true,
            closed: 0,
        }
    }

    fn collect(&mut self, rx: &mpsc::Receiver<ReaderOutput>, grace: Duration) {
        let deadline = Instant::now() + grace;
        while self.closed < 2 {
            let Ok((stream, capture, complete)) =
                rx.recv_timeout(deadline.saturating_duration_since(Instant::now()))
            else {
                break;
            };
            match stream {
                ReaderStream::Stdout => self.stdout = capture,
                ReaderStream::Stderr => self.stderr = capture,
            }
            self.closed += 1;
            self.complete &= complete;
        }
    }
}

fn finish(
    completion: std::result::Result<ExitStatus, LocalTaskStop>,
    streams: Streams,
    group_stopped: bool,
    timeout_secs: u64,
) -> Result<CapturedExec> {
    let output_complete = streams.closed == 2 && streams.complete;
    // A live descendant that escaped the group can still hold a pipe. Lack of
    // EOF keeps the stop unconfirmed even when the original group is gone.
    let process_stopped = group_stopped && output_complete;
    let reason = match completion {
        Ok(status) if process_stopped => {
            return Ok(CapturedExec {
                exit_code: status.code(),
                truncated: streams.stdout.truncated() || streams.stderr.truncated(),
                dropped_bytes: streams.stdout.dropped_bytes() + streams.stderr.dropped_bytes(),
                stdout: streams.stdout.into_bytes(),
                stderr: streams.stderr.into_bytes(),
            });
        }
        Err(reason) if process_stopped => reason,
        _ => LocalTaskStop::Unknown,
    };
    let message = match reason {
        LocalTaskStop::Cancelled => "local task cancelled".into(),
        LocalTaskStop::TimedOut => format!("local task timed out after {timeout_secs}s"),
        _ => "could not confirm local task completion or process-tree cleanup".into(),
    };
    Err(LocalTaskInterruption {
        reason,
        dispatched: true,
        process_stopped,
        output_complete,
        message,
    }
    .into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cancellation_without_tree_confirmation_is_an_unknown_outcome() {
        for group_stopped in [false, true] {
            let error = finish(
                Err(LocalTaskStop::Cancelled),
                Streams::new(32),
                group_stopped,
                60,
            )
            .err()
            .expect("unconfirmed stop cannot be reported as success");
            let failure = error.downcast_ref::<LocalTaskInterruption>().unwrap();
            assert_eq!(failure.reason, LocalTaskStop::Unknown);
            assert!(failure.dispatched);
            assert!(!failure.process_stopped);
            assert!(!failure.output_complete);
        }
    }
}
