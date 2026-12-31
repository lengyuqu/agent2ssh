//! Byte-preserving PTY input and the separate text projection used for approval.
//! Only the original WebSocket bytes go to the PTY. Interpreting CR and LF even
//! inside a paste preserves the existing line-by-line approval policy.

#[path = "terminal_credential.rs"]
pub(super) mod credentials;

use regex::bytes::Regex;
use std::collections::VecDeque;
use std::sync::LazyLock;
use std::time::{Duration, Instant};

use agent2ssh::ws_drain::ShutdownToken;
use axum::extract::ws::{Message, WebSocket};
use futures_util::{stream::SplitStream, StreamExt};

/// An interactive terminal belongs to its socket. While a prompt is open, remember
/// subsequent frames in arrival order but notice a close immediately so a
/// late approval cannot write into an abandoned terminal. Limit lookahead
/// and let WebSocket backpressure take over when a client floods the queue.
pub(super) struct SocketInput {
    stream: SplitStream<WebSocket>,
    pending: VecDeque<Message>,
}

impl SocketInput {
    pub(super) fn new(stream: SplitStream<WebSocket>) -> Self {
        Self {
            stream,
            pending: VecDeque::new(),
        }
    }

    pub(super) async fn next(&mut self) -> Option<Result<Message, axum::Error>> {
        if let Some(frame) = self.pending.pop_front() {
            return Some(Ok(frame));
        }
        self.stream.next().await
    }

    pub(super) async fn while_connected<F: std::future::Future>(
        &mut self,
        authorization: F,
        cancel: ShutdownToken,
    ) -> Option<F::Output> {
        let size = |frame: &Message| match frame {
            Message::Text(s) => s.len(),
            Message::Binary(b) | Message::Ping(b) | Message::Pong(b) => b.len(),
            Message::Close(_) => 0,
        };
        let mut bytes: usize = self.pending.iter().map(size).sum();
        tokio::pin!(authorization);
        loop {
            tokio::select! {
                biased;
                result = &mut authorization => return Some(result),
                incoming = self.stream.next(), if self.pending.len() < 128 && bytes < 1024 * 1024 => {
                    match incoming {
                        Some(Ok(Message::Close(_))) | Some(Err(_)) | None => {
                            cancel.cancel().await;
                            // Let request_and_wait_for_approval resolve its own card.
                            let _ = authorization.await;
                            return None;
                        }
                        Some(Ok(message)) => {
                            bytes += size(&message);
                            self.pending.push_back(message);
                        }
                    }
                }
            }
        }
    }
}

const ESC: u8 = 0x1b;
const MAX_CSI: usize = 64;
const QUERY_TTL: Duration = Duration::from_secs(5);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Query {
    Status,
    Cursor,
    ExtendedCursor,
    Attributes(u8),
    Mode(bool, u16),
    Size(u8),
    Version,
    Color(u8),
}

static CURSOR: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\[\??[1-9][0-9]{0,4};[1-9][0-9]{0,4}R$").unwrap());
static ATTRIBUTES: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\[[?>][0-9;]{1,48}c$").unwrap());
static MODE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\[(\??)([0-9]{1,5})(?:;[0-4]\$y|\$p)$").unwrap());
static SIZE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\[([4689]);[0-9]{1,5};[0-9]{1,5}t$").unwrap());

static MOUSE_SGR: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\x1b\[<[0-9]{1,3};[0-9]{1,7};[0-9]{1,7}[Mm]$").unwrap());
static IN_BAND_SIZE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\x1b\[48(;[0-9]{1,7}){4}t$").unwrap());

static COLOR: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^\](10|11|12);rgb:[a-fA-F0-9]{1,4}/[a-fA-F0-9]{1,4}/[a-fA-F0-9]{1,4}$").unwrap()
});

impl Query {
    fn from_request(escape: &[u8]) -> Option<Self> {
        match escape.strip_prefix(&[ESC])? {
            b"[5n" => Some(Self::Status),
            b"[6n" => Some(Self::Cursor),
            b"[?6n" => Some(Self::ExtendedCursor),
            b"[c" | b"[0c" => Some(Self::Attributes(b'?')),
            b"[>c" | b"[>0c" => Some(Self::Attributes(b'>')),
            b"[=c" | b"[=0c" => Some(Self::Attributes(b'=')),
            b"[>q" | b"[>0q" => Some(Self::Version),
            b"]10;?\x07" | b"]10;?\x1b\\" => Some(Self::Color(10)),
            b"]11;?\x07" | b"]11;?\x1b\\" => Some(Self::Color(11)),
            b"]12;?\x07" | b"]12;?\x1b\\" => Some(Self::Color(12)),
            b"[14t" => Some(Self::Size(b'4')),
            b"[16t" => Some(Self::Size(b'6')),
            b"[18t" => Some(Self::Size(b'8')),
            b"[19t" => Some(Self::Size(b'9')),
            csi if csi.ends_with(b"$p") => mode(csi),
            _ => None,
        }
    }

    fn from_response(escape: &[u8]) -> Option<Self> {
        match escape.strip_prefix(&[ESC])? {
            b"[0n" => Some(Self::Status),
            b"P!|00000000\x1b\\" => Some(Self::Attributes(b'=')),
            b"P>|libghostty\x1b\\" => Some(Self::Version),
            osc if osc.starts_with(b"]") => {
                let payload = osc
                    .strip_suffix(b"\x07")
                    .or_else(|| osc.strip_suffix(b"\x1b\\"))?;
                let number = std::str::from_utf8(&COLOR.captures(payload)?[1])
                    .ok()?
                    .parse()
                    .ok()?;
                Some(Self::Color(number))
            }
            csi if csi.ends_with(b"R") && CURSOR.is_match(csi) => Some(if csi[1] == b'?' {
                Self::ExtendedCursor
            } else {
                Self::Cursor
            }),
            csi if csi.ends_with(b"c") && ATTRIBUTES.is_match(csi) => {
                Some(Self::Attributes(csi[1]))
            }
            csi if csi.ends_with(b"$y") && csi.contains(&b';') => mode(csi),
            csi if csi.ends_with(b"t") => Some(Self::Size(SIZE.captures(csi)?[1][0])),
            _ => None,
        }
    }
}

fn mode(csi: &[u8]) -> Option<Query> {
    let parts = MODE.captures(csi)?;
    let number = std::str::from_utf8(&parts[2]).ok()?.parse().ok()?;
    Some(Query::Mode(!parts[1].is_empty(), number))
}

#[derive(Default)]
enum OutputEscape {
    #[default]
    Ground,
    Escape,
    Csi(Vec<u8>),
    String {
        osc: bool,
        escape: bool,
        sequence: Option<Vec<u8>>,
    },
}

/// Observes the remote side only. A response-shaped sequence without a recent
/// request on this PTY remains input text. Intent is unknowable for identical
/// legacy bytes (e.g. a modified F3 during an outstanding CPR), so recognition
/// is scoped to one reply per query and expires promptly.
#[derive(Default)]
pub(super) struct TerminalQueries {
    escape: OutputEscape,
    awaiting: VecDeque<(Query, Instant)>,
    bracketed_paste: bool,
    focus_reporting: bool,
    mouse_tracking: Option<u16>,
    mouse_sgr: bool,
    in_band_size: bool,
}

impl TerminalQueries {
    pub(super) fn observe_output(&mut self, data: &[u8], now: Instant) {
        self.expire(now);
        for &byte in data {
            self.escape = match std::mem::take(&mut self.escape) {
                OutputEscape::Ground if byte == ESC => OutputEscape::Escape,
                OutputEscape::Escape if byte == b'[' => OutputEscape::Csi(vec![ESC, b'[']),
                OutputEscape::Escape if matches!(byte, b']' | b'P' | b'_' | b'^' | b'X') => {
                    OutputEscape::String {
                        osc: byte == b']',
                        escape: false,
                        sequence: (byte == b']').then(|| vec![ESC, byte]),
                    }
                }
                OutputEscape::Csi(mut csi) if (0x40..=0x7e).contains(&byte) => {
                    csi.push(byte);
                    self.observe_escape(&csi, now);
                    OutputEscape::Ground
                }
                OutputEscape::Csi(mut csi)
                    if (0x20..=0x3f).contains(&byte) && csi.len() < MAX_CSI =>
                {
                    csi.push(byte);
                    OutputEscape::Csi(csi)
                }
                OutputEscape::Escape if byte == b'c' => {
                    self.bracketed_paste = false;
                    self.focus_reporting = false;
                    self.mouse_tracking = None;
                    self.mouse_sgr = false;
                    self.in_band_size = false;
                    self.awaiting.clear();
                    OutputEscape::Ground
                }
                OutputEscape::String {
                    osc,
                    escape,
                    mut sequence,
                } => {
                    if let Some(buffer) = &mut sequence {
                        if buffer.len() >= MAX_CSI {
                            sequence = None;
                        } else {
                            buffer.push(byte);
                        }
                    }
                    if matches!(byte, 0x18 | 0x1a)
                        || (osc && byte == 7)
                        || (escape && byte == b'\\')
                    {
                        if let Some(complete) = sequence {
                            self.observe_escape(&complete, now);
                        }
                        OutputEscape::Ground
                    } else {
                        OutputEscape::String {
                            osc,
                            escape: byte == ESC,
                            sequence,
                        }
                    }
                }
                _ if byte == ESC => OutputEscape::Escape,
                _ => OutputEscape::Ground,
            };
        }
    }

    fn observe_escape(&mut self, sequence: &[u8], now: Instant) {
        if let Some(query) = Query::from_request(sequence) {
            if self.awaiting.len() == 32 {
                self.awaiting.pop_front();
            }
            self.awaiting.push_back((query, now));
        } else if let Some(params) = sequence.strip_prefix(b"\x1b[?") {
            if let Some((&set_or_reset, modes)) = params.split_last() {
                if matches!(set_or_reset, b'h' | b'l') {
                    for mode in modes.split(|byte| *byte == b';') {
                        let mode = std::str::from_utf8(mode)
                            .ok()
                            .and_then(|mode| mode.parse::<u16>().ok());
                        let set = set_or_reset == b'h';
                        match mode {
                            Some(1004) => self.focus_reporting = set,
                            Some(2004) => self.bracketed_paste = set,
                            Some(2048) => self.in_band_size = set,
                            Some(1006 | 1016) => self.mouse_sgr = set,
                            Some(1005 | 1015) if set => self.mouse_sgr = false,
                            Some(mode @ (9 | 1000 | 1002 | 1003)) if set => {
                                self.mouse_tracking = Some(mode)
                            }
                            Some(mode) if self.mouse_tracking == Some(mode) => {
                                self.mouse_tracking = None
                            }
                            _ => {}
                        }
                    }
                }
            }
        }
    }

    fn expire(&mut self, now: Instant) {
        while self
            .awaiting
            .front()
            .is_some_and(|(_, sent)| now.saturating_duration_since(*sent) >= QUERY_TTL)
        {
            self.awaiting.pop_front();
        }
    }

    pub(super) fn commit(&mut self, matched: &[usize]) {
        // The indices refer to the same queue snapshot, so remove from the end.
        for index in (0..self.awaiting.len()).rev() {
            if matched.contains(&index) {
                self.awaiting.remove(index);
            }
        }
    }
}

#[derive(Clone, Default)]
pub(super) struct TerminalInput {
    line: Vec<u8>,
    escape: Vec<u8>,
    paste: bool,
}

pub(super) struct InputFrame {
    pub(super) next: TerminalInput,
    pub(super) commands: Vec<String>,
    pub(super) matched_queries: Vec<usize>,
}

/// Native shell clients opt in to cancelling a partially typed line on denial.
/// Raw PTY clients keep exact byte delivery. This option grants no authority.
pub(super) fn cancel_line_requested(headers: &axum::http::HeaderMap) -> bool {
    headers
        .get("x-agent2ssh-cancel-line")
        .is_some_and(|value| value == "ctrl-c")
}

impl TerminalInput {
    pub(super) fn has_editable_prefix(&self) -> bool {
        !self.paste && self.escape.is_empty() && !self.line.is_empty()
    }

    pub(super) fn project(
        &self,
        data: &[u8],
        queries: &mut TerminalQueries,
        now: Instant,
    ) -> InputFrame {
        queries.expire(now);
        let mut next = self.clone();
        let mut commands = Vec::new();
        let mut matched_queries = Vec::new();
        for &byte in data {
            if next.escape.as_slice() == [ESC] && matches!(byte, b'[' | b']' | b'P') {
                next.escape.push(byte);
                continue;
            }
            if next.escape.starts_with(&[ESC, b'[']) {
                if (0x20..=0x3f).contains(&byte) && next.escape.len() < MAX_CSI {
                    next.escape.push(byte);
                    continue;
                }
                if (0x40..=0x7e).contains(&byte) {
                    next.escape.push(byte);
                    next.finish_escape(queries, &mut matched_queries);
                    continue;
                }
            } else if next.escape.starts_with(&[ESC, b']']) || next.escape.starts_with(&[ESC, b'P'])
            {
                let ended = (next.escape.last() == Some(&ESC) && byte == b'\\')
                    || (next.escape[1] == b']' && byte == 7);
                if ended {
                    next.escape.push(byte);
                    next.finish_escape(queries, &mut matched_queries);
                    continue;
                }
                if next.escape.len() < MAX_CSI && (byte == ESC || (0x20..=0x7e).contains(&byte)) {
                    next.escape.push(byte);
                    continue;
                }
            }

            next.line.append(&mut next.escape);
            match byte {
                ESC => next.escape.push(byte),
                b'\r' | b'\n' => {
                    // Convert a whole line so a UTF-8 scalar may span any
                    // number of WebSocket messages. Malformed bytes retain
                    // the legacy replacement behavior for readable audit.
                    let line = String::from_utf8_lossy(&next.line);
                    let command = line.trim();
                    if !command.is_empty() {
                        commands.push(command.to_owned());
                    }
                    next.line.clear();
                }
                // The existing UI tells a user to clear a rejected shell line
                // with Ctrl-C. Reflect that when the control is actually sent.
                3 if data == [3] && !next.paste => next.line.clear(),
                _ => next.line.push(byte),
            }
        }
        InputFrame {
            next,
            commands,
            matched_queries,
        }
    }

    fn finish_escape(&mut self, queries: &TerminalQueries, matched_queries: &mut Vec<usize>) {
        match self.escape.as_slice() {
            b"\x1b[200~" if !self.paste && queries.bracketed_paste => self.paste = true,
            b"\x1b[201~" if self.paste => self.paste = false,
            b"\x1b[I" | b"\x1b[O" if !self.paste && queries.focus_reporting => {}
            escape
                if !self.paste
                    && queries.mouse_sgr
                    && queries.mouse_tracking.is_some()
                    && escape.starts_with(b"\x1b[<")
                    && MOUSE_SGR.is_match(escape) => {}
            escape
                if !self.paste
                    && queries.in_band_size
                    && escape.starts_with(b"\x1b[48;")
                    && IN_BAND_SIZE.is_match(escape) => {}
            escape => {
                let matched = if self.paste {
                    None
                } else {
                    Query::from_response(escape).and_then(|reply| {
                        queries
                            .awaiting
                            .iter()
                            .enumerate()
                            .find_map(|(index, (query, _))| {
                                (*query == reply && !matched_queries.contains(&index))
                                    .then_some(index)
                            })
                    })
                };
                if let Some(index) = matched {
                    matched_queries.push(index);
                } else {
                    self.line.extend_from_slice(escape);
                }
            }
        }
        self.escape.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Pty {
        input: TerminalInput,
        queries: TerminalQueries,
    }

    impl Pty {
        fn output(&mut self, bytes: &[u8], now: Instant) {
            for byte in bytes.chunks(1) {
                self.queries.observe_output(byte, now);
            }
        }

        fn input(&mut self, bytes: &[u8], commit: bool, now: Instant) -> Vec<String> {
            let frame = self.input.project(bytes, &mut self.queries, now);
            if commit {
                self.input = frame.next;
                self.queries.commit(&frame.matched_queries);
            }
            frame.commands
        }
    }

    #[test]
    fn fragmented_queries_and_input_preserve_a_line_with_chinese() {
        let now = Instant::now();
        let mut pty = Pty::default();
        pty.output(b"\x1b[6n\x1b[5n\x1b[?2004;1004h", now);
        let bytes = b"\x1b[4;7R\x1b[0n\x1b[I\x1b[200~";
        for chunk in bytes.chunks(1) {
            assert!(pty.input(chunk, true, now).is_empty());
        }
        for chunk in "echo 中文中文".as_bytes().chunks(1) {
            assert!(pty.input(chunk, true, now).is_empty());
        }
        assert_eq!(
            pty.input(b"\x1b[201~\x1b[O\r", true, now),
            ["echo 中文中文"]
        );
        assert!(pty.queries.awaiting.is_empty());
    }

    #[test]
    fn response_requires_an_observed_query_and_matches_only_once() {
        let now = Instant::now();
        let mut pty = Pty::default();
        // The query-shaped bytes are inside a terminal control string.
        pty.output(b"\x1b]2;title \x1b[6n\x07", now);
        assert_eq!(pty.input(b"\x1b[4;7Rtext\r", true, now), ["\x1b[4;7Rtext"]);
        pty.output(b"\x1b[6n", now);
        assert_eq!(
            pty.input(b"\x1b[4;7R\x1b[4;7Rtext\r", true, now),
            ["\x1b[4;7Rtext"]
        );
        pty.output(b"\x1b[6n", now);
        assert_eq!(
            pty.input(b"\x1b[4;7Rtext\r", true, now + QUERY_TTL),
            ["\x1b[4;7Rtext"]
        );
    }

    #[test]
    fn mode_and_color_responses_match_the_exact_request() {
        let now = Instant::now();
        let mut pty = Pty::default();
        pty.output(b"\x1b[?2004$p\x1b]10;?\x07\x1b[>q", now);
        let input = b"\x1b[?1004;1$y\x1b[?2004;1$y\x1b]10;rgb:e0e0/eeee/ffff\x1b\\\x1bP>|libghostty\x1b\\text\r";
        assert_eq!(pty.input(input, true, now), ["\x1b[?1004;1$ytext"]);
    }

    #[test]
    fn paste_lines_are_individually_authorized_and_literal_reply_shape_stays_inside() {
        let now = Instant::now();
        let mut pty = Pty::default();
        let input = b"\x1b[200~first\n\x1b[4;7Rsecond\x1b[201~\r";
        assert_eq!(
            pty.input(input, true, now),
            ["\x1b[200~first", "\x1b[4;7Rsecond\x1b[201~"]
        );
        pty.output(b"\x1b[?2004h\x1b[6n", now);
        assert_eq!(pty.input(input, true, now), ["first", "\x1b[4;7Rsecond"]);
        assert_eq!(pty.queries.awaiting.len(), 1);
    }

    #[test]
    fn rejection_keeps_the_delivered_prefix_and_never_remembers_the_dropped_suffix() {
        let now = Instant::now();
        let mut pty = Pty::default();
        assert!(pty.input(b"sent", true, now).is_empty());
        assert_eq!(pty.input(b" line\rdiscarded", false, now), ["sent line"]);
        assert_eq!(pty.input(b"\r", false, now), ["sent"]);
        // A standalone Ctrl-C is how a user clears a denied interactive line.
        assert!(pty.input(&[3], true, now).is_empty());
        assert_eq!(pty.input(b"next\x03 line\r", true, now), ["next\x03 line"]);
    }
}
