//! One native gesture against one live SSH input owner. AUTH-13 must construct
//! this from the authenticated native channel and run it inside that terminal's
//! input owner. No serde types, socket handler, or ordinary input sender here.
#![cfg_attr(not(test), allow(dead_code))]

use std::time::{Duration, Instant};
use uuid::Uuid;
use zeroize::Zeroizing;

const GESTURE_TTL: Duration = Duration::from_secs(20);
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
    /// Created at the native input source. Repeated delivery keeps both fields.
    pub(crate) id: Uuid,
    pub(crate) sequence: u64,
}

struct Armed {
    gesture: Gesture,
    binding: Binding,
    deadline: Instant,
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
        now: Instant,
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
        live.check()?;
        self.armed = Some(Armed {
            gesture,
            binding: original.clone(),
            deadline: now + GESTURE_TTL,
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
        now: Instant,
        use_credential: impl FnOnce(Uuid, Instant, Credential, UseOnce<'_>) -> Outcome,
    ) -> Outcome {
        let Some(armed) = self.take(gesture) else {
            return Outcome::Stale;
        };
        if now >= armed.deadline {
            return Outcome::Expired;
        }
        let live = terminal.state();
        if &armed.binding != live.binding {
            return Outcome::Stale;
        }
        if let Err(outcome) = live.check() {
            return outcome;
        }
        let mut attempted = false;
        let outcome = use_credential(
            gesture.id,
            armed.deadline,
            credential,
            Box::new(|value| {
                attempted = true;
                write_password(terminal, credential, value)
            }),
        );
        if outcome != Outcome::Missing {
            return outcome;
        }
        if attempted {
            // An inconsistent adapter must never permit an additional send.
            return Outcome::Unknown;
        }
        self.missing = Some((armed, credential));
        Outcome::Missing
    }

    /// AUTH-13 may call this only from the original native secure-entry
    /// continuation. It is unavailable until the saved action returns Missing.
    /// No purpose, endpoint, or save option can be changed by this continuation.
    pub(crate) fn submit_missing(
        &mut self,
        gesture: Gesture,
        value: Zeroizing<String>,
        terminal: &mut impl ProtectedTerminal,
        now: Instant,
    ) -> Outcome {
        let Some((armed, credential)) = self.take_missing(gesture) else {
            return Outcome::Stale;
        };
        if now >= armed.deadline {
            return Outcome::Expired;
        }
        let live = terminal.state();
        if &armed.binding != live.binding {
            return Outcome::Stale;
        }
        if let Err(outcome) = live.check() {
            return outcome;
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
