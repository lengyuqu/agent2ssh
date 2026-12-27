import Testing

/// A fake service can hold its first response until the test has exercised
/// a competing action. A second call stays observable instead of deadlocking.
@MainActor
final class TestReplyGate {
    private var pending: CheckedContinuation<Void, Never>?
    private var released = false

    func pause() async {
        guard pending == nil, !released else { return }
        await withCheckedContinuation { pending = $0 }
    }

    func waitForRequest() async throws {
        try await waitForTestState { self.pending != nil }
    }

    func release() {
        released = true
        pending?.resume()
        pending = nil
    }
}

@MainActor
func waitForTestState(_ ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !ready() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(ready(), "Expected state was not reached within five seconds")
}
