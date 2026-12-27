import AppKit
import XCTest
@testable import Agent2SSHNative

final class SystemConnectionRecoveryTests: XCTestCase {
    func testOnlyNewSubscriptionReadsCanVerifyState() {
        var recovery = SystemConnectionRecovery<Int>(trigger: .wake)
        XCTAssertEqual(recovery.phase, .reconnecting)
        recovery.record(1, pass: nil, succeeded: true)
        XCTAssertEqual(recovery.phase, .reconnecting)

        recovery.begin([1, 2])
        let oldPass = recovery.pass
        recovery.record(1, pass: oldPass, succeeded: true)
        recovery.reconnect()
        recovery.begin([1, 2])
        let newPass = recovery.pass
        XCTAssertNotEqual(oldPass, newPass)
        recovery.record(1, pass: oldPass, succeeded: true)
        recovery.record(2, pass: newPass, succeeded: false)
        XCTAssertEqual(recovery.phase, .incomplete)
        recovery.record(2, pass: newPass, succeeded: true)
        XCTAssertEqual(recovery.phase, .incomplete)
        recovery.record(1, pass: newPass, succeeded: true)
        XCTAssertEqual(recovery.phase, .verified)
        XCTAssertNil(recovery.pass)
    }

    @MainActor
    func testSimulatedWakeAndPathChangeCoalesceAndStopClearsPendingWork() async throws {
        let notifications = NotificationCenter()
        let monitor = SystemConnectionMonitor(notifications: notifications, settle: .milliseconds(15))
        var received = [SystemConnectionTrigger]()
        monitor.start(observeNetwork: false) { received.append($0) }
        defer { monitor.stop() }

        monitor.schedule(.network)
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        monitor.schedule(.network)
        let deadline = ContinuousClock.now + .seconds(1)
        while received.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(received, [.wake])

        monitor.schedule(.network)
        monitor.stop()
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(received, [.wake])
    }
    @MainActor
    func testNetworkRecoveryWaitsForAUsablePathAndDoesNotCancelWake() async throws {
        let monitor = SystemConnectionMonitor(notifications: NotificationCenter(), settle: .milliseconds(25))
        var received = [SystemConnectionTrigger]()
        monitor.start(observeNetwork: false) { received.append($0) }
        defer { monitor.stop() }

        monitor.networkPathChanged(usable: true)
        monitor.networkPathChanged(usable: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(received, [])

        monitor.networkPathChanged(usable: true)
        let deadline = ContinuousClock.now + .seconds(1)
        while received.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(received, [.network])

        monitor.schedule(.wake)
        monitor.networkPathChanged(usable: false)
        let wakeDeadline = ContinuousClock.now + .seconds(1)
        while received.count == 1 && ContinuousClock.now < wakeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(received, [.network, .wake])
    }

}
