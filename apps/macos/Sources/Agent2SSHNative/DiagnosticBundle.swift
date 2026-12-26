import Foundation
import Observation

/// The shared bounded log read. A bundle projects its result into known fields
/// before presenting or exporting anything. The existing log-tail view applies
/// its free-text redactor to the same bounded window.
enum DiagnosticTail {
    static let maxBytes = 64 * 1024
    static let maxLines = 200

    enum Read: Sendable {
        case missing
        case unavailable
        case failure(String)
        case content(text: String, totalBytes: Int, truncatedBytes: Bool)
    }

    static func read(_ url: URL, maxBytes: Int = maxBytes) -> Read {
        do {
            let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { return .unavailable }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let size = Int(clamping: try handle.seekToEnd())
            let start = max(0, size - maxBytes)
            try handle.seek(toOffset: UInt64(start))
            let data = try handle.read(upToCount: size - start) ?? Data()
            return .content(text: String(decoding: data, as: UTF8.self), totalBytes: size,
                            truncatedBytes: start > 0)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return .missing
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}

/// A support snapshot contains only an explicit set of fields. Arbitrary log
/// messages are omitted because a command may have no credential-shaped text.
struct DiagnosticBundle: Encodable, Sendable {
    struct Runtime: Encodable, Sendable {
        let appVersion: String?
        let appBuild: String?
        let osVersion: String
        let daemonVersion: String?
        let daemonPID: Int?
        let clientDaemonRevision: UUID?
        let loopbackPort: Int?
        let healthVerified: Bool
        let streamOnline: Bool
        let hostCount: Int?
        let pendingApprovals: Int?
        let recovery: NativeRecovery.Incident?
        let fault: NativeFaultSummary?

        init(appVersion: String, appBuild: String, os: OperatingSystemVersion, daemonVersion: String?,
             daemonPID: Int?, revision: UUID?, loopbackPort: Int?, healthVerified: Bool,
             streamOnline: Bool, hostCount: Int?, pendingApprovals: Int?, recovery: NativeRecovery.Incident?,
             fault: NativeFaultSummary? = nil) {
            self.appVersion = Self.safeVersion(appVersion)
            self.appBuild = Self.safeVersion(appBuild)
            osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            self.daemonVersion = daemonVersion.flatMap(Self.safeVersion)
            self.daemonPID = healthVerified ? daemonPID : nil
            clientDaemonRevision = healthVerified ? revision : nil
            self.loopbackPort = loopbackPort
            self.healthVerified = healthVerified
            self.streamOnline = healthVerified && streamOnline
            self.hostCount = healthVerified ? hostCount : nil
            self.pendingApprovals = healthVerified ? pendingApprovals : nil
            self.recovery = recovery
            self.fault = fault?.hasEvidence == true ? fault : nil
        }

        private static func safeVersion(_ value: String) -> String? {
            guard value.utf8.count <= 32,
                  value.range(of: #"^[0-9]+(?:\.[0-9]+){0,3}(?:-(?:alpha|beta|rc|dev|preview)(?:[.-]?[0-9]+)?)?(?:\+[0-9]+(?:\.[0-9]+)*)?$"#,
                              options: .regularExpression) != nil else { return nil }
            return value
        }
    }

    enum File: String, Codable, CaseIterable, Identifiable, Sendable {
        case app = "app.log"
        case daemon = "daemon.log"
        case audit = "audit.jsonl"
        case hosts = "hosts.json"
        case gate = "execution_gate.json"
        case daemonPID = "daemon.pid"

        var id: String { rawValue }
        var hasTail: Bool { self == .app || self == .daemon || self == .audit }
    }

    struct FileReport: Codable, Identifiable, Sendable {
        enum Status: String, Codable, Sendable { case present, missing, unavailable }

        var id: File { file }
        let file: File
        let status: Status
        var bytes: Int?
        var modifiedAt: Date?
        var truncated = false
        var unrecognizedLines = 0
        var events: [Event] = []
    }

    struct Event: Codable, Sendable {
        let timestamp: String
        var level: String?
        var component: String?
        var action: String?
        var result: String?
        var decision: String?
        var risk: String?
        var exitCode: Int?
        var durationMs: Double?
    }

    let schemaVersion = 1
    let capturedAt: Date
    let runtime: Runtime
    let files: [FileReport]
    let telemetry: LocalTelemetryStore.Summary?

    private enum CodingKeys: String, CodingKey { case schemaVersion, capturedAt, runtime, files, telemetry }

    static func collect(directory: URL, runtime: Runtime) -> DiagnosticBundle {
        let started = Date.now
        let store = LocalTelemetryStore(directory: directory)
        let telemetry = store.enabled() ? store.statistics() : nil
        return DiagnosticBundle(capturedAt: started, runtime: runtime,
                                files: File.allCases.map { inspect($0, in: directory) },
                                telemetry: telemetry?.enabled == true ? telemetry : nil)
    }

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    private static func inspect(_ file: File, in directory: URL) -> FileReport {
        let url = directory.appending(path: file.rawValue)
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                                         .fileSizeKey, .contentModificationDateKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                return FileReport(file: file, status: .unavailable)
            }
            var report = FileReport(file: file, status: .present, bytes: info.fileSize,
                                    modifiedAt: info.contentModificationDate)
            guard file.hasTail else { return report }
            switch DiagnosticTail.read(url) {
            case .missing: return FileReport(file: file, status: .missing)
            case .unavailable, .failure: return FileReport(file: file, status: .unavailable)
            case let .content(text, bytes, byteLimited):
                let allLines = text.split(whereSeparator: \.isNewline)
                let skipped = byteLimited && !allLines.isEmpty ? 1 : 0
                let lines = allLines.dropFirst(skipped).suffix(DiagnosticTail.maxLines)
                let events = lines.compactMap { event(from: String($0), file: file) }
                report.bytes = bytes
                report.truncated = byteLimited || allLines.count > lines.count
                report.unrecognizedLines = lines.count - events.count
                report.events = events
                return report
            }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return FileReport(file: file, status: .missing)
        } catch {
            return FileReport(file: file, status: .unavailable)
        }
    }

    private static let levels: Set<String> = ["trace", "debug", "info", "warn", "error"]
    private static let components: Set<String> = [
        "approval", "daemon", "cli", "mcp", "tauri", "forward", "store",
        "config_repair", "diagnostics", "secrets", "ssh", "transport", "netcatty",
        "agent2ssh_daemon", "agent2ssh",
    ]
    private static let actions: Set<String> = [
        "exec", "exec_multi", "local_exec", "terminal_send", "terminal_open", "playbook_run",
        "sftp_list", "sftp_upload", "sftp_download", "sftp_write", "sftp_read",
        "connect", "disconnect",
    ]
    private static let results: Set<String> = [
        "success", "error", "failed", "blocked", "timeout", "timed_out", "submitted",
        "unknown", "interrupted", "result_unknown", "skipped",
    ]
    private static let decisions: Set<String> = [
        "approved", "approved_rewritten", "rejected", "blocked", "allowed", "timed_out", "pending",
    ]
    private static let risks: Set<String> = ["low", "medium", "high", "blocked"]

    private struct WireEvent: Decodable {
        let ts: String?
        let timestamp: String?
        let level: String?
        let component: String?
        let action: String?
        let outcome: String?
        let decision: String?
        let risk_level: String?
        let exit_code: Int?
        let duration_ms: Double?
    }

    private static func event(from line: String, file: File) -> Event? {
        if let wire = try? JSONDecoder().decode(WireEvent.self, from: Data(line.utf8)),
           let timestamp = [wire.ts, wire.timestamp].compactMap({ $0 }).first.flatMap(normalizedTime) {
            return Event(timestamp: timestamp,
                         level: known(wire.level, in: levels, caseInsensitive: true),
                         component: known(wire.component, in: components),
                         action: known(wire.action, in: actions),
                         result: known(wire.outcome, in: results),
                         decision: known(wire.decision, in: decisions),
                         risk: known(wire.risk_level, in: risks),
                         exitCode: wire.exit_code,
                         durationMs: wire.duration_ms.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil })
        }
        guard file == .daemon else { return nil }
        // Tracing's text formatter emits a timestamp and severity before its
        // free text. Ignore the rest of the line, including ANSI sequences.
        let prefix = line.prefix(150).replacingOccurrences(of: #"\u001B\[[0-9;]*m"#, with: "",
                                                            options: .regularExpression)
        let fields = prefix.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard fields.count >= 2, let timestamp = normalizedTime(String(fields[0])),
              let level = known(String(fields[1]), in: levels, caseInsensitive: true) else { return nil }
        return Event(timestamp: timestamp, level: level)
    }

    private static func normalizedTime(_ value: String) -> String? {
        guard value.utf8.count <= 40, let date = APITime.date(value) else { return nil }
        return APITime.string(date)
    }

    private static func known(_ value: String?, in choices: Set<String>, caseInsensitive: Bool = false) -> String? {
        guard let value, value.utf8.count <= 40 else { return nil }
        let candidate = caseInsensitive ? value.lowercased() : value
        return choices.contains(candidate) ? candidate : nil
    }
}

@MainActor @Observable
final class DiagnosticBundleController {
    private(set) var preview: DiagnosticBundle?
    private(set) var capturing = false
    private(set) var saving = false
    private(set) var notice: String?
    private(set) var failed = false
    private var captureID = UUID()

    func capture(runtime: DiagnosticBundle.Runtime, directory: URL) async {
        guard !capturing, !saving else { return }
        capturing = true
        notice = nil
        failed = false
        let id = captureID
        let result = await Task.detached(priority: .userInitiated) {
            DiagnosticBundle.collect(directory: directory, runtime: runtime)
        }.value
        guard id == captureID else { return }
        capturing = false
        guard !Task.isCancelled else { return }
        preview = result
    }

    func cancel() {
        captureID = UUID()
        preview = nil
        capturing = false
        notice = nil
        failed = false
    }

    func save(to destination: URL?, writer: @escaping @Sendable (Data, URL) throws -> Void = {
        try $0.write(to: $1, options: .atomic)
    }) async {
        guard let destination, let preview, !saving else { return }
        saving = true
        failed = false
        notice = nil
        defer { saving = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try writer(preview.data(), destination)
            }.value
            self.preview = nil
            notice = L("已保存脱敏诊断包。")
        } catch {
            failed = true
            notice = L("无法保存诊断包，请重新选择保存位置。")
        }
    }
}
