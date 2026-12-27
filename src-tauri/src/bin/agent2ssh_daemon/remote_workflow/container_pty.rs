//! A bound administrator can attach the ordinary terminal transport to a
//! freshly rediscovered interactive container target on a Unix peer.
use super::*;
use agent2ssh::{
    container_discovery::{discover_containers, ContainerDiscoveryTarget as TargetInfo},
    container_terminal::{validate_target, verify_open_request, ContainerOpenRequest},
    embedded_ssh::{EmbeddedSshConnectionInfo, TerminalCommand, TerminalEvent},
};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use std::{
    fs::File,
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::process::CommandExt,
    },
    process::Command,
    sync::mpsc::{self, Receiver, Sender},
};

pub(crate) async fn attach(
    State(state): State<AppState>,
    Extension(auth): Extension<AuthContext>,
    uri: Uri,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Result<Response, Failure> {
    service_management::require_bound_admin(&auth, &headers)?;
    let invalid = || {
        err(
            StatusCode::BAD_REQUEST,
            "Missing or invalid container selection",
        )
    };
    let selection: ContainerOpenRequest = headers
        .get(CONTAINER_HEADER)
        .and_then(|h| STANDARD.decode(h.as_bytes()).ok())
        .and_then(|b| serde_json::from_slice(&b).ok())
        .ok_or_else(invalid)?;
    selection
        .validate_fields()
        .map_err(|e| super::super::container_capture_error(&e))?;
    let name = format!(
        "local:{}:{}",
        selection.platform.id(),
        selection.container_id
    );
    if query_host(&uri)? != name {
        return Err(invalid());
    }
    let source = super::super::source_from_env("daemon_container_terminal");
    super::super::reject_if_gate_paused(&source, &name, "terminal")?;
    let target = tokio::task::spawn_blocking(move || {
        let list = discover_containers(true, Some(selection.platform.id()))
            .map_err(|_| err(StatusCode::SERVICE_UNAVAILABLE, "Runtime unavailable"))?;
        verify_open_request(&selection, &list)
            .map_err(|e| super::super::container_capture_error(&e))
    })
    .await
    .map_err(|_| transport_failed())??;
    super::super::reject_if_gate_paused(&source, &name, "terminal")?;
    let id = super::super::register_limited_session_for_command(
        &state,
        Some(&auth),
        &source,
        &name,
        &[],
        "terminal_open",
    )
    .await?;
    let host = agent2ssh::HostProfile {
        name,
        host: target.container_name.clone(),
        ..Default::default()
    };
    let failed = state.clone();
    Ok(ws
        .on_failed_upgrade(move |_| {
            tokio::spawn(async move {
                failed.limiter.lock().await.unregister_session(&id);
            });
        })
        .on_upgrade(move |socket| {
            super::super::handle_terminal(
                socket,
                host,
                super::super::TerminalBackend::Container(target),
                auth,
                vec![],
                source,
                state,
                id,
            )
        }))
}

pub(crate) fn spawn(
    target: TargetInfo,
    host: String,
) -> (Sender<TerminalCommand>, Receiver<TerminalEvent>) {
    let (tx, rx) = mpsc::channel();
    let (events, receiver) = mpsc::sync_channel(32);
    std::thread::spawn(move || {
        if let Err(error) = run(target, host, rx, &events) {
            let _ = events.send(TerminalEvent::Error(error.to_string()));
        }
        let _ = events.send(TerminalEvent::Closed);
    });
    (tx, receiver)
}

fn resize(file: &File, cols: u32, rows: u32) -> io::Result<()> {
    let size = libc::winsize {
        ws_col: cols as _,
        ws_row: rows as _,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    // SAFETY: the descriptor is borrowed and size lives through the call.
    if unsafe { libc::ioctl(file.as_raw_fd(), libc::TIOCSWINSZ, &size) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn pair() -> io::Result<(File, File)> {
    let (mut master, mut slave) = (-1, -1);
    // SAFETY: both descriptors are initialized by openpty on success and
    // transferred exactly once to the File owners. No name buffer is used.
    unsafe {
        if libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            std::ptr::null_mut(),
        ) != 0
        {
            return Err(io::Error::last_os_error());
        }
        let pair = (File::from_raw_fd(master), File::from_raw_fd(slave));
        for fd in [master, slave] {
            if libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) == -1 {
                return Err(io::Error::last_os_error());
            }
        }
        // A runtime that stops reading must not leave a blocked writer
        // holding the session open after the GUI has disconnected.
        let flags = libc::fcntl(master, libc::F_GETFL);
        if flags < 0 || libc::fcntl(master, libc::F_SETFL, flags | libc::O_NONBLOCK) < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(pair)
    }
}

fn ready(file: &File, events: libc::c_short, timeout_ms: i32) -> io::Result<bool> {
    let mut fd = libc::pollfd {
        fd: file.as_raw_fd(),
        events,
        revents: 0,
    };
    // SAFETY: one initialized pollfd points to a live descriptor.
    let result = unsafe { libc::poll(&mut fd, 1, timeout_ms) };
    if result < 0 {
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::Interrupted {
            return Err(e);
        }
    }
    Ok(result > 0)
}

fn write_input(file: &mut File, mut bytes: &[u8]) -> io::Result<()> {
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while !bytes.is_empty() {
        if std::time::Instant::now() >= deadline {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "Container input stalled",
            ));
        }
        match file.write(bytes) {
            Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
            Ok(n) => bytes = &bytes[n..],
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                ready(file, libc::POLLOUT, 100)?;
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

fn run(
    target: TargetInfo,
    host: String,
    rx: Receiver<TerminalCommand>,
    events: &mpsc::SyncSender<TerminalEvent>,
) -> io::Result<()> {
    let binary =
        validate_target(&target.exec_binary, &target.exec_args).map_err(io::Error::other)?;
    let (mut master, slave) = pair()?;
    resize(&master, 80, 24)?;
    let mut cmd = Command::new(binary);
    cmd.args(&target.exec_args)
        .env("TERM", "xterm-256color")
        .stdin(slave.try_clone()?)
        .stdout(slave.try_clone()?)
        .stderr(slave);
    // SAFETY: child-side setup consists only of setsid and ioctl on the slave.
    unsafe {
        cmd.pre_exec(|| {
            if libc::setsid() < 0 || libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = cmd.spawn()?;
    drop(cmd);
    let result = (|| {
        let mut reader = master.try_clone()?;
        let sender = events.clone();

        if events
            .send(TerminalEvent::Connected(EmbeddedSshConnectionInfo {
                host,
                address: target.container_name,
                username: String::new(),
                fingerprint_sha256: None,
                host_key_algorithm: None,
                auth_method: "container".into(),
            }))
            .is_err()
        {
            return Ok(());
        }
        let thread = std::thread::Builder::new()
            .name("container-output".into())
            .spawn(move || {
                let mut buf = [0; 16384];
                loop {
                    match reader.read(&mut buf) {
                        Ok(0) => break,
                        Ok(n) => {
                            if sender
                                .send(TerminalEvent::Output(buf[..n].to_vec()))
                                .is_err()
                            {
                                break;
                            }
                        }
                        Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                        Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                            if ready(&reader, libc::POLLIN, -1).is_err() {
                                break;
                            }
                        }
                        Err(_) => break,
                    }
                }
            })?;
        while !thread.is_finished() {
            match rx.recv_timeout(Duration::from_millis(50)) {
                Ok(TerminalCommand::InputWithAck(bytes, ack)) => {
                    let result = write_input(&mut master, &bytes);
                    let _ = ack.send(result.as_ref().map(|_| ()).map_err(|e| e.to_string()));
                    result?;
                }
                Ok(TerminalCommand::Input(bytes)) => write_input(&mut master, &bytes)?,
                Ok(TerminalCommand::Resize { cols, rows }) => resize(&master, cols, rows)?,
                Ok(TerminalCommand::Close) | Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
        }
        Ok(())
    })();
    drop(master);
    let _ = child.kill();
    let _ = child.wait();
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn resize_reaches_child_and_input_is_line_buffered() {
        let (mut master, mut slave) = pair().unwrap();
        resize(&master, 93, 32).unwrap();
        let mut sz = libc::winsize {
            ws_col: 0,
            ws_row: 0,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        // SAFETY: valid descriptor and writable terminal-size buffer.
        assert_eq!(
            unsafe { libc::ioctl(slave.as_raw_fd(), libc::TIOCGWINSZ, &mut sz) },
            0
        );
        assert_eq!((sz.ws_col, sz.ws_row), (93, 32));
        write_input(&mut master, b"open\n").unwrap();
        assert!(ready(&slave, libc::POLLIN, 1000).unwrap());
        let mut buf = [0; 5];
        slave.read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"open\n");
    }
}
