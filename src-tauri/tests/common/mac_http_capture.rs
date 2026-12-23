//! Capture a complete request header from a synthetic daemon endpoint.
//! A nonblocking listener can yield a nonblocking accepted socket, and a
//! TCP read can return only a fragment even when the client used write_all.
use std::{
    io::{self, Read},
    net::TcpStream,
    time::{Duration, Instant},
};

pub fn capture_request(stream: &mut TcpStream) -> io::Result<Option<String>> {
    stream.set_nonblocking(false)?;
    let deadline = Instant::now() + Duration::from_secs(2);
    let mut request = Vec::new();
    let mut buffer = [0u8; 1024];
    while !request.windows(4).any(|window| window == b"\r\n\r\n") {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            break;
        }
        stream.set_read_timeout(Some(remaining))?;
        match stream.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) => {
                request.extend_from_slice(&buffer[..count]);
                if request.len() > 16 * 1024 {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "oversized fake HTTP request",
                    ));
                }
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                break
            }
            Err(error) => return Err(error),
        }
    }
    // A connection-only probe is not an HTTP request. Retain nonempty
    // incomplete headers so the caller can fail rather than hide a fragment.
    Ok((!request.is_empty()).then(|| String::from_utf8_lossy(&request).into_owned()))
}
