import Foundation

struct SharedTask: Decodable, Sendable, Identifiable, Equatable {
    let taskId: String
    var requestId: String? = nil
    var batchRequestId: String? = nil
    let host: String
    let source: String
    let command: String
    let status: String
    let finished: Bool
    let dispatched: Bool
    let outcomeUnknown: Bool
    let stdoutBytes: UInt64
    let stderrBytes: UInt64

    var id: String { taskId }

    var statusTitle: String {
        switch status {
        case "queued": L("等待执行")
        case "waiting_approval": L("等待审批")
        case "running": L("运行中")
        case "cancelling": L("正在请求停止")
        case "succeeded": L("成功")
        case "failed": L("失败")
        case "rejected": L("已拒绝")
        case "cancelled": L("已取消")
        case "timed_out", "unknown": L("结果待确认")
        default: status
        }
    }
}

struct SharedTaskList: Decodable, Sendable { let tasks: [SharedTask] }

struct SharedBatchLookup: Decodable, Sendable {
    struct Row: Decodable, Sendable {
        let host: String
        let state: String
        let task: SharedTask?
        let taskId: String?
        let outcomeUnknown: Bool?
    }
    let requestId: String
    let results: [Row]
}

struct SharedTaskOutputQuery: Encodable, Sendable {
    let stdoutOffset: UInt64
    let stderrOffset: UInt64
    let maxBytes = 65536
}

struct SharedTaskOutput: Decodable, Sendable {
    struct Page: Decodable, Sendable {
        let offset: UInt64
        let nextOffset: UInt64
        let retainedFrom: UInt64
        let gap: Bool
        let hasMore: Bool
        let contentBase64: String
    }
    let stdout: Page
    let stderr: Page
}

struct SharedTaskResult: Decodable, Sendable {
    let result: ExecResult?
    let error: SharedOperationError?
}

struct SharedOperationError: Decodable, Sendable, Equatable {
    let code: String?
    let message: String?
    let error: String?

    var text: String { [code, message ?? error].compactMap { $0 }.joined(separator: " · ") }
}

/// Preserve offsets independently; rolling server gaps and a local display cap
/// are both disclosed. Decode UTF-8 after appending bytes so split characters
/// are reconstructed across pages.
struct SharedOutputBuffer: Sendable {
    private(set) var data = Data()
    private(set) var offset: UInt64 = 0
    private(set) var incomplete = false

    mutating func append(_ page: SharedTaskOutput.Page) throws {
        guard let bytes = Data(base64Encoded: page.contentBase64),
              page.offset >= offset, page.gap == (page.offset > offset),
              page.offset >= page.retainedFrom, page.nextOffset >= page.offset,
              page.nextOffset - page.offset == UInt64(bytes.count) else {
            throw DaemonError(message: L("任务输出页无效。"))
        }
        if page.gap {
            if !data.isEmpty { data.append(contentsOf: "\n[…]\n".utf8) }
            incomplete = true
        }
        data.append(bytes)
        offset = page.nextOffset
        if data.count > 1024 * 1024 {
            data.removeFirst(data.count - 1024 * 1024)
            incomplete = true
        }
    }

    var text: String { String(decoding: data, as: UTF8.self) }
}

struct SharedMultiTaskResult: Decodable, Sendable {
    struct Row: Decodable, Sendable {
        let host: String
        let task: SharedTask?
        let error: SharedOperationError?
    }
    let results: [Row]
}

struct ManagedTransfer: Decodable, Sendable, Identifiable, Equatable {
    let transferId: UUID
    let host: String
    let source: String
    struct Operation: Decodable, Sendable, Equatable {
        let operation: String
        let path: String
        let localPath: String?
        let destinationHost: String?
        let destinationPath: String?
    }
    let operation: Operation
    var phase: String? = nil
    var recoveredAfterRestart: Bool? = nil
    let terminalId: UUID?
    let status: String
    let pauseRequested: Bool
    let bytes: UInt64
    let total: UInt64?
    let resumedFrom: UInt64
    let bytesPerSecond: Double
    let etaSecs: Double?
    let sha256: String?
    let error: String?

    var id: UUID { transferId }
    var canPause: Bool { terminalId == nil && status == "running" && !pauseRequested }
    var canResume: Bool { terminalId == nil && ["paused", "failed"].contains(status) }
    var statusTitle: String {
        if pauseRequested { return L("正在请求暂停") }
        switch status {
        case "running": return L("传输中")
        case "paused": return L("已暂停")
        case "failed": return L("失败")
        case "succeeded": return L("成功")
        case "unknown": return L("结果待确认")
        default: return status
        }
    }
}

struct ManagedTransferList: Decodable, Sendable { let transfers: [ManagedTransfer] }

struct ManagedTransferRequest: Encodable, Sendable, Equatable {
    struct DestinationHint: Codable, Sendable, Equatable {
        let size: UInt64?
        let modifiedUnix: UInt64?

        init(_ entry: FileEntry) {
            size = entry.size
            modifiedUnix = entry.modifiedUnix.flatMap { UInt64(exactly: $0) }
        }
    }

    let host: String
    let operation: String
    let path: String
    let localPath: String?
    let transferId: UUID
    let replace: Bool
    var destinationHost: String? = nil
    var destinationPath: String? = nil
    var expectedRoutes: [RemoteEditorRoutePayload]? = nil
    var expectedDestination: DestinationHint? = nil
    var directoryCopy: DirectoryCopyCondition? = nil
    let source = "native"
}

struct SessionOccupancy: Decodable, Sendable {
    struct Row: Decodable, Sendable, Identifiable {
        let id: UUID
        let host: String
        let source: String
        let tags: [String]
        let kind: String
        let pending: Bool
        let ageSecs: UInt64
        let idleSecs: UInt64
    }

    struct Limits: Decodable, Sendable {
        struct Rule: Decodable, Sendable { let maxSessions: Int? }
        let enabled: Bool
        let defaultSourceMaxSessions: Int
        let defaultHostMaxSessions: Int
        let defaultTagMaxSessions: Int
        let source: [String: Rule]
        let host: [String: Rule]
        let tag: [String: Rule]
    }

    let sessions: [Row]
    let limits: Limits

    struct Count: Identifiable, Sendable {
        let id: String
        let title: String
        let count: Int
        let limit: Int
    }

    var counts: [Count] {
        // The daemon counts each session once for every matching configured
        // scope, even if its profile repeats a tag with different casing.
        func counts(_ values: [String], rules: [String: Limits.Rule], fallback: Int,
                    prefix: String, title: (String) -> String = { $0 }) -> [Count] {
            let groups = Dictionary(grouping: values, by: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            return groups.keys.filter { !$0.isEmpty }.sorted().map { key in
                let exact = rules[key]?.maxSessions
                return Count(id: "\(prefix): \(key)", title: "\(prefix): \(title(key))",
                             count: groups[key]?.count ?? 0, limit: exact ?? fallback)
            }
        }
        return counts(sessions.map(\.source), rules: limits.source, fallback: limits.defaultSourceMaxSessions,
                      prefix: L("来源"), title: SessionOccupancyLabels.source)
            + counts(sessions.map(\.host), rules: limits.host, fallback: limits.defaultHostMaxSessions, prefix: L("主机"))
            + counts(sessions.flatMap { row in
                Set(row.tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            }, rules: limits.tag, fallback: limits.defaultTagMaxSessions, prefix: L("标签"))
    }
}

struct ForwardControlRequest: Encodable, Sendable {
    let action: String
    let ids: [UUID]?
    var rule: ForwardRule? = nil
    var autoStart: Bool? = nil
}

struct ForwardSaveResult: Decodable, Sendable {
    let rule: ForwardRule
    let autoStart: Bool
}

struct ForwardControlReport: Decodable, Sendable {
    struct Row: Decodable, Sendable, Identifiable {
        struct Result: Decodable, Sendable {
            let ok: Bool
            let targetProbe: Probe?
        }
        struct Probe: Decodable, Sendable {
            let listening: Bool?
            let reachable: Bool?
            let error: String?
        }
        let id: UUID
        let result: Result?
        let status: Int?
        let error: SharedOperationError?
    }
    let results: [Row]
}

struct SFTPBatchRequest: Encodable, Sendable {
    struct Item: Encodable, Sendable {
        let host: String
        let operation: String
        let path: String
        var action: String? = nil
        var maxBytes: Int? = nil
    }
    let source = "native"
    let batchId: UUID
    let items: [Item]
}

struct SFTPBatchReport: Decodable, Sendable {
    struct Row: Decodable, Sendable, Identifiable {
        let index: Int
        let host: String
        let status: Int
        let ok: Bool
        let result: JSONValue?
        let error: SharedOperationError?
        var id: Int { index }
    }
    let finished: Bool
    let results: [Row]
}
