import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
final class M1601Clock {
    private struct Alarm {
        let delay: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var alarms: [UUID: Alarm] = [:]
    private(set) var scheduled: [Duration] = []

    func sleep(_ delay: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                scheduled.append(delay)
                alarms[id] = Alarm(delay: delay, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in
                self.alarms.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func has(_ delay: Duration) -> Bool {
        alarms.values.contains { $0.delay == delay }
    }

    func fire(_ delay: Duration) {
        for id in alarms.keys.filter({ alarms[$0]?.delay == delay }) {
            alarms.removeValue(forKey: id)?.continuation.resume()
        }
    }
}
