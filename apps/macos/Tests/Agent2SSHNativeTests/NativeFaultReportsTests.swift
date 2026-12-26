import Darwin
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct NativeFaultReportsTests {
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let bundleID = "test.agent2ssh.faults"

    private func profile() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "a2m4fault-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func begin(_ status: NativeRunStatus, at root: URL, pid: Int32, offset: TimeInterval,
                       running: Bool = false) -> Bool {
        status.begin(directory: root, reportsDirectory: root, bundleID: bundleID,
                     run: NativeRunIdentity(pid: pid, startedAt: Self.base.addingTimeInterval(offset)),
                     isRunning: { _ in running })
    }

    @Test func uncleanLaunchIsReportedOnceAndNormalQuitOrUpdateDoesNotMakeASecondInterruption() throws {
        let root = try profile()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = NativeRunStatus()
        #expect(!begin(first, at: root, pid: 123, offset: 0))
        let duplicate = NativeRunStatus()
        #expect(!begin(duplicate, at: root, pid: 321, offset: 10, running: true))
        #expect(duplicate.interruption == nil)

        let reopened = NativeRunStatus()
        #expect(begin(reopened, at: root, pid: 234, offset: 30))
        #expect(reopened.pending && reopened.interruption?.evidence == nil)
        #expect(!begin(reopened, at: root, pid: 234, offset: 31))
        let interruption = try #require(reopened.interruption)
        #expect(interruption.run.pid == 123)
        reopened.acknowledge()

        // The ordinary update-install path uses the same confirmed finish.
        let exit = ExitProtection()
        exit.requestUpdate({ _ in }) { #expect(exit.confirm { true } == .terminateNow) }
        exit.finish { reopened.finish() }
        let updated = NativeRunStatus()
        #expect(!begin(updated, at: root, pid: 345, offset: 60))
        #expect(!updated.pending)
        #expect(updated.interruption?.run.id == interruption.run.id)
        updated.finish()
    }

    @Test func damagedMarkerDoesNotAssertACrashAndCanRecoverAtNextCleanLaunch() throws {
        let root = try profile()
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "native-run-status.json")
        try Data("truncated fixture".utf8).write(to: marker)
        let status = NativeRunStatus()
        #expect(!begin(status, at: root, pid: 123, offset: 0))
        #expect(status.storageError != nil && status.interruption == nil)
        status.finish()
        let fresh = NativeRunStatus()
        #expect(!begin(fresh, at: root, pid: 234, offset: 60))
        #expect(fresh.storageError == nil && fresh.interruption == nil)
    }

    @Test func reportMatchesAppPIDAndRunTimeThenExportsOnlyVerifiedEvidenceFields() async throws {
        let root = try profile()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = NativeRunStatus()
        _ = begin(first, at: root, pid: 123, offset: 0)
        let next = NativeRunStatus()
        #expect(begin(next, at: root, pid: 234, offset: 90))
        func ips(_ suffix: String, bundle: String = "test.agent2ssh.faults",
                 pid: Int = 123, launchedOffset: TimeInterval = 0) throws {
            let launch = APITime.string(Self.base.addingTimeInterval(launchedOffset))
            let crash = APITime.string(Self.base.addingTimeInterval(30))
            let header: [String: Any] = ["bug_type": "309", "bundleID": bundle, "timestamp": crash]
            let body: [String: Any] = [
                "pid": pid, "procName": "Agent2SSHNative", "procLaunch": launch, "captureTime": crash,
                "exception": ["type": "EXC_CRASH", "signal": "SIGABRT", "rawCodes": "fixture-private-stack"],
                "threads": ["fixture-private-commands"], "procPath": "/fixture-private-repository",
            ]
            var result = try JSONSerialization.data(withJSONObject: header)
            result.append(0x0a)
            result.append(try JSONSerialization.data(withJSONObject: body))
            try result.write(to: root.appending(path: "Agent2SSHNative-\(suffix).ips"))
        }
        try ips("unrelated-pid", pid: 777)
        try ips("unrelated-bundle", bundle: "other.fixture")
        try ips("unrelated-run", launchedOffset: -200)
        await next.refreshCrashEvidence()
        #expect(next.interruption?.evidence == nil)

        try ips("matched")
        await next.refreshCrashEvidence()
        let evidence = try #require(next.interruption?.evidence)
        #expect(evidence.signal == "SIGABRT")
        #expect(evidence.exception == "EXC_CRASH")
        let summary = NativeFaultSummary(interruption: next.interruption,
            issue: .init(kind: .serviceUnavailable, date: Self.base, httpStatus: 503))
        let exported = String(decoding: try summary.data(), as: UTF8.self)
        #expect(exported.contains("system_crash_evidence"))
        #expect(exported.contains("SIGABRT"))
        #expect(!exported.contains("fixture-private-"))
        #expect(!exported.contains("\"pid\"") && !exported.contains(root.path))
        #expect(try !summary.write(to: nil))
        let failingPath = root.appending(path: "does-not-exist/report.json")
        #expect(throws: (any Error).self) { try summary.write(to: failingPath) }
        let destination = root.appending(path: "report.json")
        #expect(try summary.write(to: destination))
        #expect(try String(contentsOf: destination, encoding: .utf8) == exported)
    }

    @Test func bundleKeepsSixSourcesAndIncludesTelemetryOnlyWhenEnabled() throws {
        let root = try profile()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalTelemetryStore(directory: root)
        let runtime = DiagnosticBundle.Runtime(appVersion: "0.6.0", appBuild: "1",
            os: ProcessInfo.processInfo.operatingSystemVersion, daemonVersion: nil, daemonPID: nil,
            revision: nil, loopbackPort: nil, healthVerified: false, streamOnline: false,
            hostCount: nil, pendingApprovals: nil, recovery: nil)
        try store.setEnabled(true)
        try store.record(.runStarted)
        let optedIn = DiagnosticBundle.collect(directory: root, runtime: runtime)
        #expect(optedIn.files.count == 6 && optedIn.telemetry?.counts.first?.kind == .runStarted)
        try store.setEnabled(false)
        let optedOut = DiagnosticBundle.collect(directory: root, runtime: runtime)
        #expect(optedOut.files.count == 6 && optedOut.telemetry == nil)
        #expect(!String(decoding: try optedOut.data(), as: UTF8.self).contains("\"telemetry\""))
    }
}

@Suite @MainActor
struct NativeFaultSubprocessTests {
    private func directory() throws -> URL {
        let raw = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_M4_FAULT_FIXTURE"])
        let directory = URL(fileURLWithPath: raw, isDirectory: true).resolvingSymlinksInPath()
        try #require(directory.lastPathComponent.hasPrefix("a2m4-fault-live-"))
        try #require(["/tmp", "/private/tmp"].contains(directory.deletingLastPathComponent().path))
        return directory
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M4_FAULT_STEP"] == "interrupt"))
    func isolatedWorkerIsActuallyInterrupted() throws {
        let root = try directory()
        let status = NativeRunStatus()
        #expect(!status.begin(directory: root, reportsDirectory: root, bundleID: "test.agent2ssh.faults"))
        let marker = root.appending(path: "native-run-status.json")
        guard FileManager.default.fileExists(atPath: marker.path) else {
            Issue.record("The fixture did not write its run marker")
            return
        }
        Darwin.kill(Darwin.getpid(), SIGKILL)
        Issue.record("The fixture worker did not terminate")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M4_FAULT_STEP"] == "reopen"))
    func newProcessRecognizesInterruptionAndRemovesItsOwnActiveMarkerOnExit() throws {
        let root = try directory()
        let status = NativeRunStatus()
        #expect(status.begin(directory: root, reportsDirectory: root, bundleID: "test.agent2ssh.faults"))
        let report = try #require(status.interruption)
        #expect(report.run.pid != ProcessInfo.processInfo.processIdentifier)
        #expect(status.pending && report.evidence == nil)
        status.acknowledge()
        status.finish()
        let next = NativeRunStatus()
        #expect(!next.begin(directory: root, reportsDirectory: root, bundleID: "test.agent2ssh.faults"))
        #expect(!next.pending)
        next.finish()
    }
}
