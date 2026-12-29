//! The daemon owns the WSL picker. Probe once per catalog, and again on
//! opening a WSL target. Listing does not start a distribution or its profile.
use std::{
    io::Read,
    process::{Command, Stdio},
    sync::mpsc,
    time::Duration,
};

pub(crate) fn distributions() -> Vec<String> {
    let Ok(mut child) = crate::win_proc::no_window(Command::new("wsl.exe"))
        .args(["--list", "--quiet"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return vec![];
    };
    let mut stdout = child.stdout.take().unwrap();
    let (tx, rx) = mpsc::channel();
    let reader = std::thread::Builder::new().spawn(move || {
        let mut bytes = Vec::new();
        if stdout.read_to_end(&mut bytes).is_ok() {
            let _ = tx.send(bytes);
        }
    });
    if reader.is_ok() {
        if let Ok(bytes) = rx.recv_timeout(Duration::from_secs(4)) {
            // The CLI normally closes stdout at exit. Avoid an unbounded wait
            // even if it closes the pipe but fails to exit.
            for _ in 0..50 {
                match child.try_wait() {
                    Ok(Some(status)) if status.success() => return parse(&bytes),
                    Ok(Some(_)) => return vec![],
                    Ok(None) => std::thread::sleep(Duration::from_millis(10)),
                    Err(_) => break,
                }
            }
        }
    }
    let _ = child.kill();
    let _ = child.wait();
    vec![]
}

pub(crate) fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.trim() == name
        && !name.starts_with('-')
        && !name.contains(':')
        && !name.chars().any(char::is_control)
}

fn parse(bytes: &[u8]) -> Vec<String> {
    let text = if bytes.starts_with(&[0xff, 0xfe]) || bytes.contains(&0) {
        if !bytes.len().is_multiple_of(2) {
            return vec![];
        }
        let units = bytes
            .chunks_exact(2)
            .map(|v| u16::from_le_bytes([v[0], v[1]]))
            .collect::<Vec<_>>();
        String::from_utf16(&units).unwrap_or_default()
    } else {
        String::from_utf8(bytes.to_vec()).unwrap_or_default()
    };
    let mut result = Vec::new();
    for s in text.trim_start_matches('\u{feff}').lines() {
        if !valid_name(s) || result.iter().any(|name| name == s) {
            continue;
        }
        result.push(s.to_owned());
    }
    result
}

#[test]
fn distribution_names_are_exact_and_do_not_include_extra_arguments() {
    let utf16 = "\u{feff}Ubuntu\r\nDev 中文\r\nUbuntu\r\n--exec\r\nx:y\r\n"
        .encode_utf16()
        .flat_map(u16::to_le_bytes)
        .collect::<Vec<_>>();
    assert_eq!(parse(&utf16), ["Ubuntu", "Dev 中文"]);
    assert_eq!(parse(b"Debian\n"), ["Debian"]);
    assert!(parse(&[0xff, 0xfe, 0]).is_empty());
}
