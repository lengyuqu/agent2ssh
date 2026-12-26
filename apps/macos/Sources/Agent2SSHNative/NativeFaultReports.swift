import Darwin
import Foundation
import Observation

struct NativeRunIdentity: Codable, Equatable, Sendable {
    let id: UUID
    let pid: Int32
    let startedAt: Date

    init(pid: Int32 = ProcessInfo.processInfo.processIdentifier, startedAt: Date = .now, id: UUID = UUID()) {
        self.id = id
        self.pid = pid
        self.startedAt = startedAt
    }
}

struct NativeCrashEvidence: Codable, Equatable, Sendable {
    let reportedAt: Date
    let exception: String?
    let signal: String?
}

struct NativeInterruption: Codable, Equatable, Sendable {
    let run: NativeRunIdentity
    let discoveredAt: Date
    var acknowledged = false
    var evidence: NativeCrashEvidence?
}

/// Read modern macOS crash reports to correlate only the current app's previous
/// process. Raw report text and backtraces never leave this reader.
enum NativeCrashEvidenceReader {
    private static let maxReports = 24
    private static let maxReportBytes = 1024 * 1024
    private static let exceptions: Set<String> = [
        "EXC_BAD_ACCESS", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC", "EXC_BREAKPOINT",
        "EXC_CRASH", "EXC_GUARD", "EXC_RESOURCE", "EXC_SOFTWARE",
    ]
    private static let signals: Set<String> = [
        "SIGABRT", "SIGBUS", "SIGFPE", "SIGILL", "SIGKILL", "SIGSEGV", "SIGTERM", "SIGTRAP",
    ]

    private struct Header: Decodable {
        let bug_type: String
        let bundleID: String?
        let timestamp: String?
    }

    private struct Body: Decodable {
        struct Exception: Decodable {
            let type: String?
            let signal: String?
        }
        struct AppBundle: Decodable { let CFBundleIdentifier: String? }

        let pid: Int32
        let procName: String
        let procLaunch: String?
        let captureTime: String?
        let bundleInfo: AppBundle?
        let exception: Exception?
    }

    static var systemDirectory: URL {
        let environment = ProcessInfo.processInfo.environment
        let home = [environment["CFFIXED_USER_HOME"], environment["HOME"]]
            .compactMap { $0 }.first { $0.hasPrefix("/") }
        return (home.map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? FileManager.default.homeDirectoryForCurrentUser)
            .appending(path: "Library/Logs/DiagnosticReports", directoryHint: .isDirectory)
    }

    static func find(in directory: URL, bundleID: String,
                     interrupted: NativeInterruption) -> NativeCrashEvidence? {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return nil }
        let latest = interrupted.discoveredAt.addingTimeInterval(120)
        guard interrupted.run.startedAt <= latest else { return nil }
        let candidates = urls.filter {
            $0.lastPathComponent.hasPrefix("Agent2SSHNative-") && $0.pathExtension == "ips"
        }.sorted { modified($0) > modified($1) }
        for url in candidates.prefix(maxReports) {
            let window = interrupted.run.startedAt...latest
            guard let metadata = try? NativeDiagnosticDisk.regularFile(url),
                  let size = metadata.fileSize, (1...maxReportBytes).contains(size),
                  let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            guard let bytes = try? handle.read(upToCount: maxReportBytes + 1),
                  bytes.count <= maxReportBytes,
                  let evidence = parse(bytes, bundleID: bundleID, run: interrupted.run, window: window)
            else { continue }
            return evidence
        }
        return nil
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private static func parse(_ bytes: Data, bundleID: String, run: NativeRunIdentity,
                              window: ClosedRange<Date>) -> NativeCrashEvidence? {
        guard let newline = bytes.firstIndex(of: 0x0a) else { return nil }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: bytes.prefix(upTo: newline)),
              header.bug_type == "309",
              let body = try? decoder.decode(Body.self, from: bytes.suffix(from: newline + 1)),
              body.pid == run.pid, body.procName == "Agent2SSHNative",
              (header.bundleID ?? body.bundleInfo?.CFBundleIdentifier) == bundleID,
              let launched = date(body.procLaunch),
              abs(launched.timeIntervalSince(run.startedAt)) < 60,
              let reportDate = date(body.captureTime ?? header.timestamp),
              window.contains(reportDate) else { return nil }
        let exception = body.exception?.type
        let signal = body.exception?.signal
        return NativeCrashEvidence(
            reportedAt: reportDate,
            exception: exception.flatMap { exceptions.contains($0) ? $0 : nil },
            signal: signal.flatMap { signals.contains($0) ? $0 : nil })
    }

    private static func date(_ value: String?) -> Date? {
        guard let value, value.utf8.count < 44 else { return nil }
        if let result = APITime.date(value) { return result }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss.SSSS Z", "yyyy-MM-dd HH:mm:ss.SSS Z", "yyyy-MM-dd HH:mm:ss.SS Z", "yyyy-MM-dd HH:mm:ss Z"] {
            formatter.dateFormat = format
            if let result = formatter.date(from: value) { return result }
        }
        return nil
    }
}

/// A bounded ledger distinguishes a missing clean-exit marker from a verified
/// system crash. This is also what makes a normal update quit unremarkable.
@MainActor @Observable
final class NativeRunStatus {
    private struct Ledger: Codable {
        var active: NativeRunIdentity?
        var last: NativeInterruption?
    }

    private(set) var interruption: NativeInterruption?
    private(set) var storageError: String?
    private(set) var checking = false
    @ObservationIgnored private var active: NativeRunIdentity?
    @ObservationIgnored private var ledgerURL: URL?
    @ObservationIgnored private var reportsDirectory: URL?
    @ObservationIgnored private var bundleID: String?

    var pending: Bool { interruption.map { !$0.acknowledged } ?? false }

    @discardableResult
    func begin(directory: URL, reportsDirectory: URL, bundleID: String?,
               run: NativeRunIdentity = .init(), isRunning: (Int32) -> Bool = { pid in
                   Darwin.kill(pid, 0) == 0 || errno == EPERM
               }) -> Bool {
        guard ledgerURL == nil else { return false }
        let path = directory.appending(path: "native-run-status.json")
        let previous: Ledger?
        var damaged = false
        switch DiagnosticTail.read(path, maxBytes: 4096) {
        case let .content(text, _, truncated):
            previous = truncated ? nil : try? JSONDecoder().decode(Ledger.self, from: Data(text.utf8))
            damaged = previous == nil
        case .missing:
            previous = nil
        case .failure, .unavailable:
            storageError = L("无法读取应用运行记录。")
            return false
        }
        if let earlier = previous?.active, earlier.pid <= 0 || earlier.startedAt > run.startedAt {
            damaged = true
        } else if let earlier = previous?.active, earlier.pid != run.pid, isRunning(earlier.pid) {
            // The profile lock normally excludes this. If ownership cannot be
            // proved, leave the other process's ledger in place.
            return false
        }
        ledgerURL = path
        active = run
        self.bundleID = bundleID
        self.reportsDirectory = reportsDirectory
        let interrupted = !damaged && previous?.active != nil
        if interrupted, let earlier = previous?.active {
            interruption = NativeInterruption(run: earlier, discoveredAt: run.startedAt)
        } else if !damaged {
            interruption = previous?.last
        }
        persist()
        if damaged, storageError == nil { storageError = L("上次的应用运行记录已损坏。") }
        return interrupted
    }

    func acknowledge() {
        guard var report = interruption, !report.acknowledged else { return }
        report.acknowledged = true
        interruption = report
        persist()
    }

    func refreshCrashEvidence() async {
        guard !checking, let report = interruption, report.evidence == nil,
              let reportsDirectory, let bundleID else { return }
        checking = true
        defer { checking = false }
        let source = await Task.detached(priority: .utility) {
            NativeCrashEvidenceReader.find(in: reportsDirectory, bundleID: bundleID, interrupted: report)
        }.value
        guard let source, var current = interruption, current.run.id == report.run.id else { return }
        current.evidence = source
        interruption = current
        persist()
    }

    func finish() {
        guard ledgerURL != nil else { return }
        active = nil
        persist()
        ledgerURL = nil
    }

    private func persist() {
        guard let ledgerURL else { return }
        do {
            let bytes = try JSONEncoder().encode(Ledger(active: active, last: interruption))
            try NativeDiagnosticDisk.writePrivate(bytes, to: ledgerURL)
            storageError = nil
        } catch {
            storageError = L("无法保存应用运行记录。")
        }
    }
}

struct NativeFaultSummary: Encodable, Sendable {
    struct PreviousRun: Encodable, Sendable {
        let startedAt: Date
        let noticedAt: Date
        let systemCrashEvidence: NativeCrashEvidence?
    }

    let previousRun: PreviousRun?
    let recoverableIssue: NativeRecovery.Incident?

    init(interruption: NativeInterruption?, issue: NativeRecovery.Incident?) {
        previousRun = interruption.map {
            PreviousRun(startedAt: $0.run.startedAt, noticedAt: $0.discoveredAt, systemCrashEvidence: $0.evidence)
        }
        recoverableIssue = issue
    }

    var hasEvidence: Bool { previousRun != nil || recoverableIssue != nil }

    @discardableResult
    func write(to destination: URL?) throws -> Bool {
        guard let destination, hasEvidence else { return false }
        try data().write(to: destination, options: .atomic)
        return true
    }

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
