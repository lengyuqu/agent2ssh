import Foundation

// MARK: - Terminal recordings (F66)
//
// `RecordingInfo` and `RecordingContent` are serialised by the daemon with
// `rename_all = "camelCase"` — `createdAt`, `durationSeconds`, `sizeBytes` —
// so the property names below match the wire exactly.

struct RecordingConfig: Codable, Equatable, Sendable {
    let enabled: Bool
}

struct RecordingInfo: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let host: String
    let createdAt: String
    let durationSeconds: Double
    let width: Int
    let height: Int
    let sizeBytes: Int
    var localShell: String? = nil

    // Older casts and SSH recordings may both have a host called "local".
    // Only the daemon's explicit shell metadata identifies a local PTY.
    var targetLabel: String {
        guard LocalEnvironment.isTerminalID(host), let localShell, !localShell.isEmpty else { return host }
        return [L("本机终端"), host == "local" ? nil : host, localShell].compactMap { $0 }.joined(separator: " · ")
    }

    var createdDisplay: String { P3Date.display(createdAt) }

    var durationDisplay: String {
        let total = max(0, durationSeconds)
        let minutes = Int(total) / 60
        let seconds = total - Double(minutes * 60)
        return minutes > 0 ? String(format: "%d:%04.1f", minutes, seconds)
                           : String(format: L("%.1f 秒"), seconds)
    }

    var sizeDisplay: String { P3Bytes.human(Int64(sizeBytes)) }

    var dimensionDisplay: String { "\(width)×\(height)" }
}

struct RecordingContent: Decodable, Equatable, Sendable {
    let info: RecordingInfo
    let content: String
}

@MainActor
protocol RecordingService: AnyObject {
    func recordingConfig() async throws -> RecordingConfig
    func setRecordingEnabled(_ enabled: Bool) async throws -> RecordingConfig
    func listRecordings() async throws -> [RecordingInfo]
    func readRecording(id: String) async throws -> RecordingContent
    func deleteRecording(id: String) async throws -> RecordingInfo
}
