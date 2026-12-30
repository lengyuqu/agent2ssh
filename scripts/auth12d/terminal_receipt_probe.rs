use super::*;

/// An adapter can lose its own outcome after the protected writer has
/// observed an uncertain delivery. None of the conflicting results may
/// conceal the uncertainty or open a second submission path.
#[test]
fn auth12d_conflicting_terminal_ack_does_not_enable_resend() {
    let now = Instant::now();
    let clock = || now;
    let mut observed = Vec::new();
    for reported in [
        Outcome::Missing,
        Outcome::NotSent(Block::RejectedByReceiver),
        Outcome::Sent,
    ] {
        let mut receiver = Receiver {
            ack: Delivery::Unknown,
            ..Receiver::default()
        };
        let mut gate = Gate::default();
        let step = gesture(1);
        arm(&mut gate, step, &receiver, now);

        let receipt = gate.submit(
            step,
            Credential::LoginPassword,
            &mut receiver,
            clock(),
            |_, _, _, submit| {
                assert_eq!(submit(SYNTHETIC_LOGIN), Delivery::Unknown);
                reported
            },
        );
        observed.push(receipt);
        assert_eq!(receiver.received.len(), 1);
        assert_eq!(
            gate.submit(
                step,
                Credential::LoginPassword,
                &mut receiver,
                clock(),
                never
            ),
            Outcome::Stale
        );
        assert_eq!(
            gate.submit_missing(
                step,
                Zeroizing::new(SYNTHETIC_LOGIN.to_owned()),
                &mut receiver,
                clock()
            ),
            Outcome::Stale
        );
        assert_eq!(receiver.received.len(), 1);
    }
    assert_eq!(observed, [Outcome::Unknown; 3]);
}
