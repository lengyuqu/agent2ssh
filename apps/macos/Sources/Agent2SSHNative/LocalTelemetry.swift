import Darwin
import Foundation
import Observation

/// Shares the core's filenames, opt-in and cross-process write lock. The native
/// flag avoids enabling the free-form panic collector in old sidecars.
struct LocalTelemetryStore: Sendable {
    static let byteLimit = 2 * 1024 * 1024
    let directory: URL
    let byteLimit: Int
    private var legacyConfig: URL { directory.appending(path: "telemetry.toml") }
    private var config: URL { directory.appending(path: "native-telemetry.toml") }
    var log: URL { directory.appending(path: "telemetry.jsonl") }

    enum Kind: String, CaseIterable, Codable, Sendable {
        case runStarted = "native_run_started"
        case normalExit = "native_normal_exit"
        case interrupted = "native_interrupted"
        case recoverable = "native_recoverable"
        case rustPanic = "crash"

        var title: String {
            switch self {
            case .runStarted: L("应用启动")
            case .normalExit: L("应用正常退出")
            case .interrupted: L("上次运行异常中断")
            case .recoverable: L("可恢复故障")
            case .rustPanic: L("Rust panic 事件")
            }
        }
    }

    struct Count: Encodable, Equatable, Identifiable, Sendable {
        let kind: Kind
        let count: Int
        var id: Kind { kind }
    }

    struct Summary: Encodable, Equatable, Sendable {
        let enabled: Bool
        let bytes: Int
        let unrecognized: Int
        let counts: [Count]
        let unavailable: Bool
    }

    private struct Record: Codable, Sendable {
        struct Details: Codable, Sendable {
            let issue: NativeRecovery.Kind?
        }

        let ts: String
        let kind: Kind
        let data: Details
    }

    init(directory: URL, byteLimit: Int = Self.byteLimit) {
        self.directory = directory
        self.byteLimit = byteLimit
    }

    func enabled() -> Bool {
        switch DiagnosticTail.read(config, maxBytes: 4096) {
        case .missing:
            if case let .content(text, _, truncated) = DiagnosticTail.read(legacyConfig, maxBytes: 4096),
               !truncated {
                return Self.enabledValue(in: text, legacy: true)
            }
            return false
        case let .content(text, _, truncated):
            return !truncated && Self.enabledValue(in: text, legacy: false)
        case .failure, .unavailable:
            return false
        }
    }

    /// Values written by either settings surface are standard TOML booleans.
    /// Unknown legacy sections remain untouched. An ambiguous multiline value
    /// fails closed in this read-only legacy fallback.
    private static func enabledValue(in text: String, legacy: Bool) -> Bool {
        var value: Bool?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if legacy, line.hasPrefix("[") { break }
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { return false }
            if ["enabled", "'enabled'", "\"enabled\""].contains(parts[0]) {
                guard value == nil, ["true", "false"].contains(parts[1]) else { return false }
                value = parts[1] == "true"
            } else if !legacy || parts[1].hasPrefix("[") || parts[1].hasPrefix("{")
                        || parts[1].hasPrefix("\"\"\"") || parts[1].hasPrefix("'''") {
                return false
            }
        }
        return value == true
    }

    func setEnabled(_ enabled: Bool) throws {
        try locked {
            let value = enabled ? "true" : "false"
            try NativeDiagnosticDisk.writePrivate(Data("enabled = \(value)\n".utf8), to: config)
        }
    }

    func record(_ kind: Kind, issue: NativeRecovery.Kind? = nil, date: Date = .now) throws {
        guard enabled() else { return }
        let record = Record(ts: APITime.string(date), kind: kind, data: .init(issue: issue))
        var data = try JSONEncoder().encode(record)
        data.append(0x0a)
        guard data.count <= byteLimit else { return }
        try locked {
            guard enabled() else { return }
            let metadata = try NativeDiagnosticDisk.regularFile(log)
            let count = metadata?.fileSize ?? 0
            if metadata == nil || count > byteLimit - data.count {
                try NativeDiagnosticDisk.writePrivate(data, to: log)
            } else {
                let handle = try FileHandle(forWritingTo: log)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            }
        }
    }

    func statistics() -> Summary {
        let consent = enabled()
        switch DiagnosticTail.read(log, maxBytes: byteLimit) {
        case .missing:
            return Summary(enabled: consent, bytes: 0, unrecognized: 0, counts: [], unavailable: false)
        case .unavailable, .failure:
            return Summary(enabled: consent, bytes: 0, unrecognized: 0, counts: [], unavailable: true)
        case let .content(text, size, truncated):
            let lines = text.split(whereSeparator: \.isNewline)
            let decoder = JSONDecoder()
            var counts = [Kind: Int]()
            var unrecognized = truncated ? 1 : 0
            for line in lines.dropFirst(truncated ? 1 : 0) {
                guard let row = try? decoder.decode(Record.self, from: Data(line.utf8)),
                      row.ts.utf8.count <= 40, APITime.date(row.ts) != nil else {
                    unrecognized += 1
                    continue
                }
                counts[row.kind, default: 0] += 1
            }
            return Summary(enabled: consent, bytes: size, unrecognized: unrecognized,
                           counts: Kind.allCases.compactMap { kind in
                               counts[kind].map { Count(kind: kind, count: $0) }
                           }, unavailable: false)
        }
    }

    func clear() throws {
        try locked {
            if try NativeDiagnosticDisk.regularFile(log) != nil {
                try FileManager.default.removeItem(at: log)
            }
        }
    }

    private func locked(_ body: () throws -> Void) throws {
        try NativeDiagnosticDisk.ensureDirectory(directory)
        let path = directory.appending(path: ".telemetry.lock").path
        let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NativeDiagnosticDisk.ioError() }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw NativeDiagnosticDisk.ioError() }
        try body()
    }
}

enum NativeDiagnosticDisk {
    static func ensureDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    static func regularFile(_ url: URL) throws -> URLResourceValues? {
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            return info
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return nil
        }
    }

    static func writePrivate(_ bytes: Data, to destination: URL) throws {
        _ = try regularFile(destination)
        let directory = destination.deletingLastPathComponent()
        try ensureDirectory(directory)
        let temporary = directory.appending(path: ".native-diag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: bytes,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard Darwin.rename(temporary.path, destination.path) == 0 else { throw ioError() }
    }

    static func ioError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

@MainActor @Observable
final class LocalTelemetry {
    private(set) var enabled = false
    private(set) var summary: LocalTelemetryStore.Summary?
    private(set) var error: String?
    private(set) var busy = false
    @ObservationIgnored private var store: LocalTelemetryStore?

    func bind(directory: URL) {
        let store = LocalTelemetryStore(directory: directory)
        self.store = store
        enabled = store.enabled()
    }

    func record(_ kind: LocalTelemetryStore.Kind, issue: NativeRecovery.Kind? = nil) {
        guard let store else { return }
        do { try store.record(kind, issue: issue) }
        catch { self.error = L("无法写入本机统计。") }
    }

    func refresh() async {
        await change { _ in }
    }

    func toggle(_ on: Bool) async {
        await change { try $0.setEnabled(on) }
    }

    func clear() async {
        await change { try $0.clear() }
    }

    private func change(_ action: @escaping @Sendable (LocalTelemetryStore) throws -> Void) async {
        guard let store, !busy else { return }
        busy = true
        defer { busy = false }
        let (summary, failed) = await Task.detached(priority: .utility) {
            let failed: Bool
            do { try action(store); failed = false }
            catch { failed = true }
            return (store.statistics(), failed)
        }.value
        self.summary = summary
        enabled = summary.enabled
        error = (failed || summary.unavailable) ? L("无法完成本机统计操作。") : nil
    }
}
