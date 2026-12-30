use super::*;

const SYNTHETIC_LOGIN: &str = "fixture-login-43";
const SYNTHETIC_SU: &str = "fixture-su-67";

struct Receiver {
    binding: Binding,
    input: super::super::TerminalInput,
    blocked: Option<Block>,
    received: Vec<Vec<u8>>,
    purposes: Vec<Credential>,
    checked_output: Vec<Vec<u8>>,
    observer_output: Vec<Vec<u8>>,
    ack: Delivery,
}

impl Default for Receiver {
    fn default() -> Self {
        Self {
            binding: Binding {
                daemon_instance: Uuid::new_v4(),
                native_session: Uuid::new_v4(),
                window: Uuid::new_v4(),
                pane: Uuid::new_v4(),
                terminal: Uuid::new_v4(),
                connection_generation: 37,
                presentation_generation: 1,
                host: "lab".into(),
                login: "ops".into(),
                host_route: "test-route".into(),
                credential_revision: "rev-a".into(),
            },
            input: Default::default(),
            blocked: None,
            received: Vec::new(),
            purposes: Vec::new(),
            checked_output: Vec::new(),
            observer_output: Vec::new(),
            ack: Delivery::Sent,
        }
    }
}

impl Receiver {
    fn publish(&mut self, data: &[u8]) {
        self.observer_output.push(data.to_vec());
    }
}

impl ProtectedTerminal for Receiver {
    fn state(&self) -> LiveTerminal<'_> {
        let allowed = |b| self.blocked != Some(b);
        LiveTerminal {
            binding: &self.binding,
            ready: allowed(Block::Disconnected),
            local_native_ssh: allowed(Block::UnsupportedTarget),
            foreground: allowed(Block::BackgroundWindow),
            exclusive: allowed(Block::NotExclusive),
            broadcast: !allowed(Block::Broadcast),
            recording: !allowed(Block::Recording),
            approvals_or_queue_busy: !allowed(Block::InputBusy),
            pending_input: &self.input,
            protected_output: allowed(Block::UnprotectedOutput),
        }
    }

    fn write_protected_line(&mut self, credential: Credential, line: &[u8]) -> Delivery {
        if self.ack == Delivery::NotSent {
            return self.ack;
        }
        self.purposes.push(credential);
        self.received.push(line.to_vec());
        // This fixture owns the synthetic remote's entire response interval;
        // no output from that interval can reach a normal observer. It also
        // injects a split echo to exercise the boundary before publication.
        for chunk in line.chunks(2) {
            self.checked_output.push(chunk.to_vec());
        }
        self.checked_output.push(b"\n".to_vec());
        self.ack
    }
}

const OPENED_MS: u64 = 42_000;

fn sample(boot_ms: u64) -> ClockSample {
    ClockSample {
        boot_ms,
        instant: Instant::now(),
    }
}

fn gesture(sequence: u64) -> Gesture {
    Gesture {
        id: Uuid::new_v4(),
        sequence,
        opened_boot_ms: OPENED_MS,
        expires_boot_ms: OPENED_MS + GESTURE_TTL_MS,
    }
}

fn from_delivery(delivery: Delivery) -> Outcome {
    match delivery {
        Delivery::NotSent => Outcome::NotSent(Block::RejectedByReceiver),
        Delivery::Sent => Outcome::Sent,
        Delivery::Unknown => Outcome::Unknown,
    }
}

fn saved(_: Uuid, _: Instant, which: Credential, use_once: UseOnce<'_>) -> Outcome {
    from_delivery(use_once(match which {
        Credential::LoginPassword => SYNTHETIC_LOGIN,
        Credential::SuPassword => SYNTHETIC_SU,
    }))
}

fn never(_: Uuid, _: Instant, _: Credential, _: UseOnce<'_>) -> Outcome {
    panic!("credential consulted for a refused action")
}

fn arm(gate: &mut Gate, step: Gesture, receiver: &Receiver, now: ClockSample) {
    gate.arm(step, &receiver.binding, receiver.state(), Some(now))
        .unwrap();
}

#[test]
fn each_explicit_pick_submits_its_own_value_and_one_cr() {
    let mut receiver = Receiver::default();
    let mut unrelated = Receiver::default();
    unrelated.binding.host.clone_from(&receiver.binding.host);
    let mut gate = Gate::default();
    let now = sample(OPENED_MS);
    let login = gesture(1);
    arm(&mut gate, login, &receiver, now);
    assert_eq!(
        gate.submit(
            login,
            Credential::LoginPassword,
            &mut unrelated,
            || Some(now),
            never
        ),
        Outcome::Stale
    );
    assert!(unrelated.received.is_empty());
    let login = gesture(2);
    let su = gesture(3);
    for (step, kind) in [
        (login, Credential::LoginPassword),
        (su, Credential::SuPassword),
    ] {
        arm(&mut gate, step, &receiver, now);
        let receipt = gate.submit(step, kind, &mut receiver, || Some(now), saved);
        assert_eq!(receipt, Outcome::Sent);
        assert_eq!(
            gate.submit(step, kind, &mut receiver, || Some(now), never),
            Outcome::Stale
        );
        assert_eq!(
            gate.arm(step, &receiver.binding, receiver.state(), Some(now)),
            Err(Outcome::Stale)
        );
    }
    assert_eq!(
        receiver.received,
        [
            format!("{SYNTHETIC_LOGIN}\r").into_bytes(),
            format!("{SYNTHETIC_SU}\r").into_bytes()
        ]
    );
    assert_eq!(
        receiver.purposes,
        [Credential::LoginPassword, Credential::SuPassword]
    );
    assert!(receiver.input.line.is_empty());
}

#[test]
fn every_frozen_binding_field_and_deadline_are_checked_at_consumption() {
    let now = sample(OPENED_MS);
    let mutations: [fn(&mut Binding); 11] = [
        |b| b.daemon_instance = Uuid::new_v4(),
        |b| b.native_session = Uuid::new_v4(),
        |b| b.window = Uuid::new_v4(),
        |b| b.pane = Uuid::new_v4(),
        |b| b.terminal = Uuid::new_v4(),
        |b| b.connection_generation += 1,
        |b| b.presentation_generation += 1,
        |b| b.host.push('2'),
        |b| b.login.push('2'),
        |b| b.host_route.push('2'),
        |b| b.credential_revision.push('2'),
    ];
    for mutate in mutations {
        let mut receiver = Receiver::default();
        let mut gate = Gate::default();
        let step = gesture(1);
        arm(&mut gate, step, &receiver, now);
        mutate(&mut receiver.binding);
        assert_eq!(
            gate.submit(
                step,
                Credential::SuPassword,
                &mut receiver,
                || Some(now),
                never
            ),
            Outcome::Stale
        );
        assert!(receiver.received.is_empty());
    }
    let mut receiver = Receiver::default();
    let mut gate = Gate::default();
    let step = gesture(1);
    arm(&mut gate, step, &receiver, now);
    assert_eq!(
        gate.submit(
            step,
            Credential::SuPassword,
            &mut receiver,
            || Some(sample(OPENED_MS + GESTURE_TTL_MS)),
            never
        ),
        Outcome::Expired
    );
    assert!(receiver.received.is_empty());
}

#[test]
fn no_receiver_access_on_busy_or_unprotected_combinations() {
    let now = sample(OPENED_MS);
    for restriction in [
        Block::Disconnected,
        Block::UnsupportedTarget,
        Block::BackgroundWindow,
        Block::NotExclusive,
        Block::Broadcast,
        Block::Recording,
        Block::InputBusy,
        Block::UnprotectedOutput,
    ] {
        let mut receiver = Receiver::default();
        let mut gate = Gate::default();
        let step = gesture(1);
        arm(&mut gate, step, &receiver, now);
        receiver.blocked = Some(restriction);
        assert_eq!(
            gate.submit(
                step,
                Credential::LoginPassword,
                &mut receiver,
                || Some(now),
                never
            ),
            Outcome::NotSent(restriction)
        );
        let second = gesture(2);
        assert_eq!(
            gate.arm(second, &receiver.binding, receiver.state(), Some(now)),
            Err(Outcome::NotSent(restriction))
        );
        assert!(receiver.received.is_empty());
    }
    let mut receiver = Receiver::default();
    let mut gate = Gate::default();
    let step = gesture(1);
    arm(&mut gate, step, &receiver, now);
    receiver.input.line.extend_from_slice(b"unfinished command");
    assert_eq!(
        gate.submit(
            step,
            Credential::LoginPassword,
            &mut receiver,
            || Some(now),
            never
        ),
        Outcome::NotSent(Block::InputBusy)
    );
    assert!(receiver.received.is_empty());
}

#[test]
fn business_prompt_and_output_fragmentation_do_not_publish_the_markers() {
    let mut receiver = Receiver::default();
    let mut gate = Gate::default();
    let now = sample(OPENED_MS);
    receiver.publish(b"Password:");
    assert!(receiver.received.is_empty());
    let step = gesture(1);
    arm(&mut gate, step, &receiver, now);
    assert_eq!(
        gate.submit(
            step,
            Credential::LoginPassword,
            &mut receiver,
            || Some(now),
            saved
        ),
        Outcome::Sent
    );
    receiver.publish(b"fixture open-boundary complete");
    assert_eq!(
        receiver.checked_output.concat(),
        format!("{SYNTHETIC_LOGIN}\r\n").into_bytes()
    );
    assert_eq!(
        receiver.observer_output.concat(),
        b"Password:fixture open-boundary complete"
    );
}

#[test]
fn pending_missing_unavailable_and_cancelled_send_zero_and_cannot_retry() {
    let mut receiver = Receiver::default();
    let mut gate = Gate::default();
    let now = sample(OPENED_MS);
    for (index, result) in [Outcome::Pending, Outcome::Missing, Outcome::Unavailable]
        .into_iter()
        .enumerate()
    {
        let step = gesture(index as u64 + 1);
        arm(&mut gate, step, &receiver, now);
        assert_eq!(
            gate.submit(
                step,
                Credential::SuPassword,
                &mut receiver,
                || Some(now),
                |_, _, _, _| result
            ),
            result
        );
        assert_eq!(
            gate.submit(
                step,
                Credential::SuPassword,
                &mut receiver,
                || Some(now),
                never
            ),
            Outcome::Stale
        );
    }
    let cancelled = gesture(4);
    arm(&mut gate, cancelled, &receiver, now);
    assert_eq!(gate.cancel(cancelled), Outcome::Cancelled);
    assert_eq!(
        gate.submit(
            cancelled,
            Credential::SuPassword,
            &mut receiver,
            || Some(now),
            never
        ),
        Outcome::Stale
    );
    assert!(receiver.received.is_empty());
}

#[test]
fn uncertain_write_is_not_replayed_and_an_old_click_does_not_consume_a_new_one() {
    let mut receiver = Receiver::default();
    receiver.ack = Delivery::Unknown;
    let mut gate = Gate::default();
    let now = sample(OPENED_MS);
    let step = gesture(1);
    arm(&mut gate, step, &receiver, now);
    assert_eq!(
        gate.submit(
            step,
            Credential::SuPassword,
            &mut receiver,
            || Some(now),
            saved
        ),
        Outcome::Unknown
    );
    let next = gesture(2);
    arm(&mut gate, next, &receiver, now);
    assert_eq!(
        gate.submit(
            step,
            Credential::SuPassword,
            &mut receiver,
            || Some(now),
            never
        ),
        Outcome::Stale
    );
    assert_eq!(receiver.received.len(), 1);
    assert_eq!(gate.cancel(next), Outcome::Cancelled);
}

#[test]
fn injected_line_breaks_controls_and_size_do_not_reach_the_sink() {
    let mut receiver = Receiver::default();
    let mut gate = Gate::default();
    let now = sample(OPENED_MS);
    let oversized = "x".repeat(MAX_SECRET_BYTES + 1);
    for (i, invalid) in [
        "",
        "line\nsecond",
        "line\rsecond",
        "line\x1b",
        "line\u{2028}",
        &oversized,
    ]
    .into_iter()
    .enumerate()
    {
        let step = gesture(i as u64 + 1);
        arm(&mut gate, step, &receiver, now);
        assert_eq!(
            gate.submit(
                step,
                Credential::LoginPassword,
                &mut receiver,
                || Some(now),
                |_, _, _, use_once| from_delivery(use_once(invalid))
            ),
            Outcome::NotSent(Block::RejectedByReceiver)
        );
    }
    assert!(receiver.received.is_empty());
}

#[test]
fn trusted_one_time_manual_fallback_requires_missing_and_same_live_target() {
    let now = sample(OPENED_MS);
    let mut receiver = Receiver::default();
    let mut gate = Gate::default();
    let answer = || Zeroizing::new("fixture-manual-84".to_owned());
    let first = gesture(1);
    arm(&mut gate, first, &receiver, now);
    assert_eq!(
        gate.submit_missing(first, answer(), &mut receiver, || Some(now)),
        Outcome::Stale
    );
    assert_eq!(
        gate.submit(
            first,
            Credential::LoginPassword,
            &mut receiver,
            || Some(now),
            |_, _, _, _| Outcome::Missing
        ),
        Outcome::Missing
    );
    assert_eq!(
        gate.submit_missing(first, answer(), &mut receiver, || Some(now)),
        Outcome::Sent
    );
    assert_eq!(
        gate.submit_missing(first, answer(), &mut receiver, || Some(now)),
        Outcome::Stale
    );
    assert_eq!(receiver.received, [b"fixture-manual-84\r".to_vec()]);

    let second = gesture(2);
    arm(&mut gate, second, &receiver, now);
    assert_eq!(
        gate.submit(
            second,
            Credential::SuPassword,
            &mut receiver,
            || Some(now),
            |_, _, _, _| Outcome::Missing
        ),
        Outcome::Missing
    );
    assert_eq!(gate.cancel(second), Outcome::Cancelled);
    assert_eq!(
        gate.submit_missing(second, answer(), &mut receiver, || Some(now)),
        Outcome::Stale
    );

    let third = gesture(3);
    arm(&mut gate, third, &receiver, now);
    assert_eq!(
        gate.submit(
            third,
            Credential::SuPassword,
            &mut receiver,
            || Some(now),
            |_, _, _, _| Outcome::Missing
        ),
        Outcome::Missing
    );
    receiver.binding.connection_generation += 1;
    assert_eq!(
        gate.submit_missing(third, answer(), &mut receiver, || Some(now)),
        Outcome::Stale
    );
    assert_eq!(receiver.received.len(), 1);
}

#[test]
fn concurrent_dispatches_to_the_original_owner_share_one_consumption() {
    let now = sample(OPENED_MS);
    let receiver = Receiver::default();
    let mut gate = Gate::default();
    let step = gesture(1);
    arm(&mut gate, step, &receiver, now);
    let owner = std::sync::Mutex::new((gate, receiver));
    let receipts = std::thread::scope(|scope| {
        let submit = || {
            let mut owner = owner.lock().unwrap();
            let (gate, receiver) = &mut *owner;
            gate.submit(
                step,
                Credential::LoginPassword,
                receiver,
                || Some(now),
                saved,
            )
        };
        let first = scope.spawn(submit);
        let second = scope.spawn(submit);
        [first.join().unwrap(), second.join().unwrap()]
    });
    assert_eq!(receipts.iter().filter(|&&r| r == Outcome::Sent).count(), 1);
    assert_eq!(receipts.iter().filter(|&&r| r == Outcome::Stale).count(), 1);
    assert_eq!(owner.into_inner().unwrap().1.received.len(), 1);
}

#[test]
fn local_clock_uses_the_native_platform_or_refuses_an_unknown_domain() {
    let first = ClockSample::local();
    #[cfg(any(target_os = "macos", windows))]
    assert!(ClockSample::local().unwrap().boot_ms >= first.unwrap().boot_ms);
    #[cfg(not(any(target_os = "macos", windows)))]
    assert!(first.is_none());
}

#[test]
fn original_expiry_is_enforced_when_dispatched_late_or_on_a_missing_continuation() {
    let mut receiver = Receiver::default();
    let mut gate = Gate::default();
    let waiting = gesture(1);
    let expired = sample(waiting.expires_boot_ms);
    assert_eq!(
        gate.arm(waiting, &receiver.binding, receiver.state(), Some(expired)),
        Err(Outcome::Expired)
    );
    let new_window = gesture(2);
    assert_eq!(
        gate.arm(
            new_window,
            &receiver.binding,
            receiver.state(),
            Some(sample(OPENED_MS - 1))
        ),
        Err(Outcome::Stale)
    );
    let wrong_span = Gesture {
        expires_boot_ms: OPENED_MS + GESTURE_TTL_MS + 1,
        ..gesture(3)
    };
    assert_eq!(
        gate.arm(
            wrong_span,
            &receiver.binding,
            receiver.state(),
            Some(sample(OPENED_MS))
        ),
        Err(Outcome::Stale)
    );

    let arriving = gesture(4);
    let almost_expired = sample(arriving.expires_boot_ms - 1);
    let clock = std::cell::Cell::new(almost_expired);
    arm(&mut gate, arriving, &receiver, almost_expired);
    assert_eq!(
        gate.submit(
            arriving,
            Credential::LoginPassword,
            &mut receiver,
            || Some(clock.get()),
            |_, deadline, _, use_once| {
                assert_eq!(deadline, almost_expired.instant + Duration::from_millis(1));
                clock.set(expired);
                assert_eq!(use_once(SYNTHETIC_LOGIN), Delivery::NotSent);
                Outcome::Sent
            }
        ),
        Outcome::Expired
    );
    let missing = gesture(5);
    arm(&mut gate, missing, &receiver, almost_expired);
    assert_eq!(
        gate.submit(
            missing,
            Credential::SuPassword,
            &mut receiver,
            || Some(almost_expired),
            |_, _, _, _| Outcome::Missing
        ),
        Outcome::Missing
    );
    assert_eq!(
        gate.submit_missing(
            missing,
            Zeroizing::new(SYNTHETIC_SU.into()),
            &mut receiver,
            || Some(expired)
        ),
        Outcome::Expired
    );
    assert_eq!(
        gate.submit_missing(
            missing,
            Zeroizing::new(SYNTHETIC_SU.into()),
            &mut receiver,
            || Some(almost_expired)
        ),
        Outcome::Stale
    );
    assert!(receiver.received.is_empty());
}

#[test]
fn conflicting_adapter_status_cannot_override_the_actual_writer() {
    use Outcome::{
        Cancelled, Expired, Missing, NotSent, Pending, Sent, Stale, Unavailable, Unknown,
    };
    let mut receiver = Receiver::default();
    let mut gate = Gate::default();
    let sample = sample(OPENED_MS);
    let not_sent = NotSent(Block::RejectedByReceiver);
    let cases = [
        (Some(Delivery::Unknown), Pending, Unknown),
        (Some(Delivery::Unknown), Missing, Unknown),
        (Some(Delivery::Unknown), Unavailable, Unknown),
        (Some(Delivery::Unknown), Stale, Unknown),
        (Some(Delivery::Unknown), Expired, Unknown),
        (Some(Delivery::Unknown), Cancelled, Unknown),
        (Some(Delivery::Unknown), not_sent, Unknown),
        (Some(Delivery::Unknown), Sent, Unknown),
        (Some(Delivery::Unknown), Unknown, Unknown),
        (Some(Delivery::Sent), not_sent, Unknown),
        (Some(Delivery::Sent), Sent, Sent),
        (Some(Delivery::NotSent), Sent, not_sent),
        (None, Sent, not_sent),
        (None, Unknown, not_sent),
    ];
    let mut writes = 0;
    for (index, (actual, reported, expected)) in cases.into_iter().enumerate() {
        let step = gesture(index as u64 + 1);
        arm(&mut gate, step, &receiver, sample);
        receiver.ack = actual.unwrap_or(Delivery::NotSent);
        let result = gate.submit(
            step,
            Credential::LoginPassword,
            &mut receiver,
            || Some(sample),
            |_, _, _, use_once| {
                if let Some(actual) = actual {
                    assert_eq!(use_once(SYNTHETIC_LOGIN), actual);
                }
                reported
            },
        );
        assert_eq!(result, expected, "receiver {actual:?} adapter {reported:?}");
        writes += usize::from(matches!(actual, Some(Delivery::Sent | Delivery::Unknown)));
        assert_eq!(receiver.received.len(), writes);
        assert_eq!(
            gate.submit(
                step,
                Credential::LoginPassword,
                &mut receiver,
                || Some(sample),
                never
            ),
            Stale
        );
        assert_eq!(
            gate.submit_missing(
                step,
                Zeroizing::new(SYNTHETIC_LOGIN.into()),
                &mut receiver,
                || Some(sample)
            ),
            Stale
        );
    }
}
