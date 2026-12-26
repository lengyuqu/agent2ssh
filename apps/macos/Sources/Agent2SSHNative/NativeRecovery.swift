import Foundation
import Observation

/// A recovery hint records a known, recoverable application failure. It stores
/// no exception text, command, target, connection details or pending operation.
@MainActor @Observable
final class NativeRecovery {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case writeOutcomeUnknown
        case serviceUnavailable
        case eventStreamDisconnected
        case snapshotReadFailed

        var title: String {
            switch self {
            case .writeOutcomeUnknown: L("操作结果待确认")
            case .serviceUnavailable: L("本地服务连接失败")
            case .eventStreamDisconnected: L("事件订阅已中断")
            case .snapshotReadFailed: L("读取服务状态失败")
            }
        }

        var guidance: String {
            switch self {
            case .writeOutcomeUnknown:
                L("请重新读取服务状态，并核对原操作是否已生效。")
            case .serviceUnavailable:
                L("可重新发现已运行的本地服务。")
            case .eventStreamDisconnected:
                L("可重新订阅事件并刷新待办与连接状态。")
            case .snapshotReadFailed:
                L("可重新读取服务的当前状态。")
            }
        }

        var retryTitle: String {
            switch self {
            case .writeOutcomeUnknown, .snapshotReadFailed: L("重新读取状态")
            case .serviceUnavailable, .eventStreamDisconnected: L("重新连接")
            }
        }
    }

    struct Incident: Codable, Equatable, Identifiable, Sendable {
        let kind: Kind
        let date: Date
        let httpStatus: Int?

        var id: Kind { kind }

        init(kind: Kind, date: Date, httpStatus: Int?) {
            self.kind = kind
            self.date = date
            self.httpStatus = httpStatus.flatMap { (400...599).contains($0) ? $0 : nil }
        }

        func summary() -> String {
            var lines = [
                L("Agent2SSH 恢复诊断"),
                kind.title,
                APITime.string(date),
                kind.guidance,
            ]
            if let httpStatus { lines.append("HTTP \(httpStatus)") }
            return lines.joined(separator: "\n")
        }
    }

    let runs = NativeRunStatus()
    let telemetry = LocalTelemetry()

    var faultSummary: NativeFaultSummary {
        NativeFaultSummary(interruption: runs.interruption, issue: latest)
    }

    private(set) var current: [Kind: Incident] = [:]
    private(set) var previous: [Kind: Incident] = [:]
    private(set) var storageUnavailable = false
    @ObservationIgnored private var marker: URL?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var diagnosticsStarted = false

    var latest: Incident? {
        Kind.allCases.lazy.compactMap { self.current[$0] ?? self.previous[$0] }.first
    }

    func begin(directory: URL) {
        guard !started else { return }
        started = true
        let path = directory.appending(path: "native-recovery.json")
        marker = path
        if case let .content(text, _, truncated) = DiagnosticTail.read(path, maxBytes: 4096),
           !truncated, let saved = try? JSONDecoder().decode([Incident].self, from: Data(text.utf8)) {
            for item in saved {
                previous[item.kind] = Incident(kind: item.kind, date: item.date, httpStatus: item.httpStatus)
            }
        }
    }

    /// Called only for the owning application instance after launch.
    func beginApplicationDiagnostics(directory: URL, bundleID: String?) {
        guard !diagnosticsStarted else { return }
        diagnosticsStarted = true
        let interrupted = runs.begin(directory: directory, reportsDirectory: NativeCrashEvidenceReader.systemDirectory,
                                     bundleID: bundleID)
        telemetry.bind(directory: directory)
        if interrupted { telemetry.record(.interrupted) }
        telemetry.record(.runStarted)
        Task { await runs.refreshCrashEvidence() }
    }

    func capture(_ kind: Kind, status: Int? = nil, at date: Date = .now) {
        guard started, current[kind] == nil else { return }
        current[kind] = Incident(kind: kind, date: date, httpStatus: status)
        persist()
        telemetry.record(.recoverable, issue: kind)
    }

    func resolved(_ kind: Kind) {
        guard current.removeValue(forKey: kind) != nil else { return }
        persist()
    }

    func dismiss(_ item: Incident) {
        guard current[item.kind] == item || previous[item.kind] == item else { return }
        current.removeValue(forKey: item.kind)
        previous.removeValue(forKey: item.kind)
        persist()
    }

    func finish() {
        guard started else { return }
        if diagnosticsStarted {
            runs.finish()
            telemetry.record(.normalExit)
            diagnosticsStarted = false
        }
        current.removeAll()
        previous.removeAll()
        persist()
        started = false
        marker = nil
    }

    private func persist() {
        guard let marker else { return }
        let incidents = Kind.allCases.compactMap { current[$0] ?? previous[$0] }
        do {
            if incidents.isEmpty {
                if FileManager.default.fileExists(atPath: marker.path) {
                    try FileManager.default.removeItem(at: marker)
                }
            } else {
                try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(incidents).write(to: marker, options: .atomic)
            }
            storageUnavailable = false
        } catch {
            storageUnavailable = true
        }
    }
}
