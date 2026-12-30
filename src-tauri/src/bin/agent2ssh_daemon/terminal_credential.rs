//! One native gesture against one live SSH input owner. AUTH-13 must construct
//! this from the authenticated native channel and run it inside that terminal's
//! input owner. No serde types, socket handler, or ordinary input sender here.
#![cfg_attr(not(test), allow(dead_code))]

use std::time::{Duration, Instant};
use uuid::Uuid;
use zeroize::Zeroizing;

const GESTURE_TTL_MS: u64 = 20_000;
const MAX_SECRET_BYTES: usize = 4096;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Binding {
    pub(crate) daemon_instance: Uuid,
    pub(crate) native_session: Uuid,
    pub(crate) window: Uuid,
    pub(crate) pane: Uuid,
    pub(crate) terminal: Uuid,
    pub(crate) connection_generation: u64,
    pub(crate) presentation_generation: u64,
    pub(crate) host: String,
    pub(crate) login: String,
    pub(crate) host_route: String,
    pub(crate) credential_revision: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Credential {
    LoginPassword,
    SuPassword,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Outcome {
    Pending,
    Missing,
    Unavailable,
    Stale,
    Expired,
    Cancelled,
    NotSent(Block),
    Sent,
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Block {
    Disconnected,
    UnsupportedTarget,
    BackgroundWindow,
    NotExclusive,
    Broadcast,
    Recording,
    InputBusy,
    UnprotectedOutput,
    RejectedByReceiver,
}

pub(crate) struct LiveTerminal<'a> {
    pub(crate) binding: &'a Binding,
    pub(crate) ready: bool,
    pub(crate) local_native_ssh: bool,
    pub(crate) foreground: bool,
    pub(crate) exclusive: bool,
    pub(crate) broadcast: bool,
    pub(crate) recording: bool,
    pub(crate) approvals_or_queue_busy: bool,
    pub(crate) pending_input: &'a super::TerminalInput,
    pub(crate) protected_output: bool,
}

impl LiveTerminal<'_> {
    fn check(&self) -> Result<(), Outcome> {
        let reason = if !self.ready {
            Block::Disconnected
        } else if !self.local_native_ssh {
            Block::UnsupportedTarget
        } else if !self.foreground {
            Block::BackgroundWindow
        } else if !self.exclusive {
            Block::NotExclusive
        } else if self.broadcast {
            Block::Broadcast
        } else if self.recording {
            Block::Recording
        } else if self.approvals_or_queue_busy
            || self.pending_input.paste
            || !self.pending_input.line.is_empty()
            || !self.pending_input.escape.is_empty()
        {
            Block::InputBusy
        } else if !self.protected_output {
            Block::UnprotectedOutput
        } else {
            return Ok(());
        };
        Err(Outcome::NotSent(reason))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Delivery {
    NotSent,
    Sent,
    Unknown,
}

/// The privileged writer owns the same live terminal as `state`. An
/// implementation has to establish output isolation before handing bytes to
/// the remote and keep it through a trusted end boundary, including on an
/// uncertain write. Raw PTY streams do not supply that boundary.
pub(crate) trait ProtectedTerminal {
    fn state(&self) -> LiveTerminal<'_>;

    /// This borrowed buffer contains one nonempty line and one trailing CR.
    /// Never copy it to TerminalInput, WS input, recording, audit, or logs.
    fn write_protected_line(&mut self, credential: Credential, line: &[u8]) -> Delivery;
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Gesture {
    /// Created at the native input source. Repeated delivery keeps every field.
    pub(crate) id: Uuid,
    pub(crate) sequence: u64,
    pub(crate) opened_boot_ms: u64,
    pub(crate) expires_boot_ms: u64,
}

/// An authenticated local desktop and its daemon sample the same platform
/// clock in boot-relative milliseconds. Instance binding rejects clock domains
/// from other daemon boots. The process-local Instant is only for AUTH-12B.
#[derive(Clone, Copy)]
pub(crate) struct ClockSample {
    boot_ms: u64,
    instant: Instant,
}

impl ClockSample {
    pub(crate) fn local() -> Option<Self> {
        let instant = Instant::now();
        Some(Self {
            boot_ms: local_boot_millis()?,
            instant,
        })
    }
}

#[cfg(target_os = "macos")]
fn local_boot_millis() -> Option<u64> {
    let mut ts = std::mem::MaybeUninit::<libc::timespec>::uninit();
    // CLOCK_MONOTONIC_RAW is the same Darwin clock sampled in Swift.
    if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC_RAW, ts.as_mut_ptr()) } != 0 {
        return None;
    }
    let ts = unsafe { ts.assume_init() };
    let seconds = u64::try_from(ts.tv_sec).ok()?;
    let nanos = u64::try_from(ts.tv_nsec).ok()?;
    seconds.checked_mul(1000)?.checked_add(nanos / 1_000_000)
}

#[cfg(windows)]
fn local_boot_millis() -> Option<u64> {
    #[link(name = "kernel32")]
    extern "system" {
        fn GetTickCount64() -> u64;
    }
    // The WinUI bridge calls the same API, whose output is already milliseconds.
    Some(unsafe { GetTickCount64() })
}

#[cfg(not(any(target_os = "macos", windows)))]
fn local_boot_millis() -> Option<u64> {
    None
}

impl Gesture {
    fn remaining(self, clock: Option<ClockSample>) -> Result<(Instant, Duration), Outcome> {
        let Some(clock) = clock else {
            return Err(Outcome::Unavailable);
        };
        if self.opened_boot_ms.checked_add(GESTURE_TTL_MS) != Some(self.expires_boot_ms)
            || clock.boot_ms < self.opened_boot_ms
        {
            return Err(Outcome::Stale);
        }
        if clock.boot_ms >= self.expires_boot_ms {
            return Err(Outcome::Expired);
        }
        Ok((
            clock.instant,
            Duration::from_millis(self.expires_boot_ms - clock.boot_ms),
        ))
    }
}

struct Armed {
    gesture: Gesture,
    binding: Binding,
}

/// Owned per terminal generation. Mutating the gate, rechecking conditions,
/// resolving the credential and attempting the write are one serialized action.
#[derive(Default)]
pub(crate) struct Gate {
    last_sequence: u64,
    armed: Option<Armed>,
    missing: Option<(Armed, Credential)>,
}

type UseOnce<'a> = Box<dyn FnOnce(&str) -> Delivery + 'a>;

impl Gate {
    pub(crate) fn arm(
        &mut self,
        gesture: Gesture,
        original: &Binding,
        live: LiveTerminal<'_>,
        now: Option<ClockSample>,
    ) -> Result<(), Outcome> {
        if gesture.id.is_nil() || gesture.sequence <= self.last_sequence {
            return Err(Outcome::Stale);
        }
        self.last_sequence = gesture.sequence;
        self.armed = None;
        self.missing = None;
        if original != live.binding {
            return Err(Outcome::Stale);
        }
        gesture.remaining(now)?;
        live.check()?;
        self.armed = Some(Armed {
            gesture,
            binding: original.clone(),
        });
        Ok(())
    }

    pub(crate) fn cancel(&mut self, gesture: Gesture) -> Outcome {
        if self.take(gesture).is_some() || self.take_missing(gesture).is_some() {
            Outcome::Cancelled
        } else {
            Outcome::Stale
        }
    }

    pub(crate) fn submit(
        &mut self,
        gesture: Gesture,
        credential: Credential,
        terminal: &mut impl ProtectedTerminal,
        clock: impl Fn() -> Option<ClockSample>,
        use_credential: impl FnOnce(Uuid, Instant, Credential, UseOnce<'_>) -> Outcome,
    ) -> Outcome {
        let Some(armed) = self.take(gesture) else {
            return Outcome::Stale;
        };
        let (instant, remaining) = match gesture.remaining(clock()) {
            Ok(window) => window,
            Err(reason) => return reason,
        };
        let live = terminal.state();
        if &armed.binding != live.binding {
            return Outcome::Stale;
        }
        if let Err(outcome) = live.check() {
            return outcome;
        }
        let mut observation = None;
        let outcome = use_credential(
            gesture.id,
            instant + remaining,
            credential,
            Box::new(|value| match gesture.remaining(clock()) {
                Ok(_) => {
                    let receipt = write_password(terminal, credential, value);
                    observation = Some(Ok(receipt));
                    receipt
                }
                Err(reason) => {
                    observation = Some(Err(reason));
                    Delivery::NotSent
                }
            }),
        );
        match observation {
            Some(Err(reason)) => reason,
            Some(Ok(Delivery::NotSent)) => Outcome::NotSent(Block::RejectedByReceiver),
            Some(Ok(Delivery::Sent)) if outcome == Outcome::Sent => Outcome::Sent,
            // A possible write cannot be reported as unsent, and a positive
            // writer receipt requires a consistent service receipt.
            Some(Ok(Delivery::Sent | Delivery::Unknown)) => Outcome::Unknown,
            None if outcome == Outcome::Missing => {
                if let Err(reason) = gesture.remaining(clock()) {
                    return reason;
                }
                self.missing = Some((armed, credential));
                Outcome::Missing
            }
            None if matches!(outcome, Outcome::Sent | Outcome::Unknown) => {
                Outcome::NotSent(Block::RejectedByReceiver)
            }
            None => outcome,
        }
    }

    /// AUTH-13 may call this only from the original native secure-entry
    /// continuation. It is unavailable until the saved action returns Missing.
    /// No purpose, endpoint, or save option can be changed by this continuation.
    pub(crate) fn submit_missing(
        &mut self,
        gesture: Gesture,
        value: Zeroizing<String>,
        terminal: &mut impl ProtectedTerminal,
        clock: impl Fn() -> Option<ClockSample>,
    ) -> Outcome {
        let Some((armed, credential)) = self.take_missing(gesture) else {
            return Outcome::Stale;
        };
        if let Err(reason) = gesture.remaining(clock()) {
            return reason;
        }
        let live = terminal.state();
        if &armed.binding != live.binding {
            return Outcome::Stale;
        }
        if let Err(outcome) = live.check() {
            return outcome;
        }
        if let Err(reason) = gesture.remaining(clock()) {
            return reason;
        }
        match write_password(terminal, credential, &value) {
            Delivery::NotSent => Outcome::NotSent(Block::RejectedByReceiver),
            Delivery::Sent => Outcome::Sent,
            Delivery::Unknown => Outcome::Unknown,
        }
    }

    fn take_missing(&mut self, gesture: Gesture) -> Option<(Armed, Credential)> {
        if self.missing.as_ref()?.0.gesture == gesture {
            self.missing.take()
        } else {
            None
        }
    }

    fn take(&mut self, gesture: Gesture) -> Option<Armed> {
        if self.armed.as_ref()?.gesture == gesture {
            self.armed.take()
        } else {
            None
        }
    }
}

fn write_password(
    terminal: &mut impl ProtectedTerminal,
    credential: Credential,
    value: &str,
) -> Delivery {
    if value.is_empty()
        || value.len() > MAX_SECRET_BYTES
        || value
            .chars()
            .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
    {
        return Delivery::NotSent;
    }
    let mut bytes = Zeroizing::new(Vec::with_capacity(value.len() + 1));
    bytes.extend_from_slice(value.as_bytes());
    bytes.push(b'\r');
    terminal.write_protected_line(credential, &bytes)
}

#[cfg(test)]
#[path = "terminal_credential_tests.rs"]
mod tests;
