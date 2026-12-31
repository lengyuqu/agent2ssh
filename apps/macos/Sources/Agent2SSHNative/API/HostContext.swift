import Foundation

enum HostContextTab: String, CaseIterable, Identifiable, Sendable {
    case profile, memory
    var id: Self { self }

    var title: String {
        switch self {
        case .profile: L("连接档案")
        case .memory: L("共享记忆")
        }
    }
}

enum HostContextIdentity: String, Decodable, Sendable {
    case root, user, unknown

    var title: String {
        switch self {
        case .root: L("root")
        case .user: L("普通用户")
        case .unknown: L("未知")
        }
    }
}

enum HostContextPrivilege: String, Codable, CaseIterable, Identifiable, Sendable {
    case available, unavailable, unknown
    var id: Self { self }

    var title: String {
        switch self {
        case .available: L("可用")
        case .unavailable: L("不可用")
        case .unknown: L("未知")
        }
    }
}

struct HostContextProfileSummary: Decodable, Sendable {
    let identity: HostContextIdentity
    let sudo: HostContextPrivilege
    let su: HostContextPrivilege
}

struct HostContextProfile: Decodable, Sendable {
    struct System: Decodable, Sendable {
        let name: String
        let version: String?
    }

    let revision: String
    let identity: HostContextIdentity
    let sudo: HostContextPrivilege
    let su: HostContextPrivilege
    let system: System?
}

struct HostContextMemoryCount: Decodable, Sendable { let count: UInt64 }

struct HostContextIssue: Decodable, LocalizedError, Equatable, Sendable {
    private struct Failure: Decodable { let error: HostContextIssue }

    let code: String
    var currentRevision: String? = nil

    static func parse(_ data: Data) -> Self? {
        (try? Daemon.decode(Failure.self, from: data))?.error
    }

    var errorDescription: String? {
        switch code {
        case "unsupported": L("当前服务不支持连接档案或共享记忆。")
        case "forbidden": L("当前账号无权访问此档案或记忆。")
        case "not_found": L("主机或条目不可见。")
        case "unbound": L("此连接尚未建立档案关联。")
        case "binding_suspended": L("关联已暂停。请核对当前连接路线。")
        case "binding_conflict", "remote_instance_changed": L("连接或服务已变化。草稿已保留，请重新打开该连接。")
        case "revision_conflict": L("服务中的版本已更新。草稿已保留。")
        case "pinned_entry": L("请先取消固定，再变更此条目。")
        case "limit_exceeded": L("记忆正文最多 32 KiB（UTF-8）。")
        case "request_id_conflict": L("请求编号已用于另一项修改。")
        case "result_unknown": L("写入结果待确认。请查找原请求的回执。")
        case "route_result_unknown": L("路线确认结果待核对。请刷新连接档案。")
        case "invalid_request": L("请检查档案或记忆输入。")
        default: L("暂时无法读取或保存档案与记忆。")
        }
    }
}

struct HostContextList: Decodable, Sendable {
    let hosts: [Row]

    struct Row: Decodable, Sendable {
        let host: String
        let profile: HostContextProfileSummary?
        let memory: HostContextMemoryCount?
        let profileError: HostContextIssue?
        let memoryError: HostContextIssue?
    }
}

struct HostContextInfo: Decodable, Sendable {
    let host: String
    let binding: String
    let profile: HostContextProfile?
    let memory: HostContextMemoryCount?
    let profileError: HostContextIssue?
    let memoryError: HostContextIssue?
}

struct HostContextContent: Codable, Equatable, Sendable {
    var title = ""
    var body = ""
    var category: String? = nil
    var tags: [String] = []

    var isValid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && body.utf8.count <= 32 * 1024
    }
}

struct HostContextEntry: Decodable, Sendable {
    let entryId: String
    let revision: String
    let title: String
    let body: String
    let category: String?
    let tags: [String]
    let pinned: Bool
    let archived: Bool

    var content: HostContextContent {
        .init(title: title, body: body, category: category, tags: tags)
    }
}

struct HostContextEntrySummary: Decodable, Identifiable, Sendable {
    let entryId: String
    let revision: String
    let title: String
    let summary: String
    let category: String?
    let tags: [String]
    let pinned: Bool
    let archived: Bool
    var id: String { revision }
}

struct HostContextSearchPage: Decodable, Sendable {
    let entries: [HostContextEntrySummary]
    let nextCursor: String?
}

struct HostContextHistoryPage: Decodable, Sendable {
    let entryId: String
    let revisions: [HostContextEntrySummary]
    let nextCursor: String?
}

struct HostContextReceipt: Decodable, Sendable {
    enum Operation: String, Codable, Sendable {
        case profilePatch = "profile_patch"
        case memoryWrite = "memory_write"
    }

    let operation: Operation
    let requestId: String
    let outcome: String
    let revision: String
    let entryId: String?
}

struct HostContextProfileResponse: Decodable, Sendable {
    let profile: HostContextProfile
    let receipt: HostContextReceipt
}

struct HostContextProfileWrite: Encodable, Sendable {
    struct Patch: Encodable, Sendable {
        let sudo: HostContextPrivilege?
        let su: HostContextPrivilege?
    }
    let host: String
    let binding: String
    let expectedRevision: String
    let requestId: String
    let patch: Patch
}

struct HostContextMemoryWrite: Encodable, Sendable {
    enum Action: String, Sendable {
        case create, replace, archive, restore
    }

    let action: Action
    let host: String
    let binding: String
    let requestId: String
    let entry: HostContextEntry?
    var content: HostContextContent? = nil
    var restoreRevision: String? = nil

    private enum CodingKeys: String, CodingKey {
        case action, host, binding, scope, requestId, entryId, expectedRevision
        case title, body, category, tags, restoreRevision
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(action.rawValue, forKey: .action)
        try fields.encode(host, forKey: .host)
        try fields.encode(binding, forKey: .binding)
        try fields.encode("connection", forKey: .scope)
        try fields.encode(requestId, forKey: .requestId)
        if action != .create, let entry {
            try fields.encode(entry.entryId, forKey: .entryId)
            try fields.encode(entry.revision, forKey: .expectedRevision)
        }
        if let content, action == .create || action == .replace {
            try fields.encode(content.title, forKey: .title)
            try fields.encode(content.body, forKey: .body)
            try fields.encodeIfPresent(content.category, forKey: .category)
            try fields.encode(content.tags, forKey: .tags)
        }
        if action == .restore {
            try fields.encodeIfPresent(restoreRevision, forKey: .restoreRevision)
        }
    }
}

struct HostContextRouteReview: Decodable, Sendable {
    struct Route: Decodable, Sendable {
        // This is the same public projection as Rust ExpectedRoute. Host and
        // HostProxy already decode these fields without accepting credentials.
        let profiles: [Host]
        let proxies: [HostProxy]
    }

    let host: String
    let reviewToken: String
    let route: Route
}

struct HostContextScope: Hashable, Sendable {
    static let contextCapability = "hosts.context.v1"
    static let memoryCapability = "hosts.memory.v1"
    let workspace: UUID
    let revision: UUID
    let instance: String
    let context: Bool
    let memory: Bool

    func supports(_ tab: HostContextTab) -> Bool { tab == .profile ? context : memory }
}

enum HostContextRoute: String, Sendable {
    case summaries = "/host-context/summaries"
    case info = "/host-context/get"
    case profile = "/host-context/patch"
    case search = "/host-context/memory/search"
    case read = "/host-context/memory/read"
    case write = "/host-context/memory/write"
    case history = "/host-context/memory/history"
    case receipt = "/host-context/receipts/lookup"
    case pin = "/desktop/host-context/memory/pin"
    case routeReview = "/desktop/host-context/route/review"
    case routeConfirm = "/desktop/host-context/route/confirm"

    var management: Bool { self == .pin || self == .routeReview || self == .routeConfirm }
    var changesState: Bool { self == .profile || self == .write || self == .pin || self == .routeConfirm }

    func supported(_ scope: HostContextScope) -> Bool {
        switch self {
        case .profile: scope.context
        case .search, .read, .write, .history, .pin: scope.memory
        case .info, .summaries, .receipt, .routeReview, .routeConfirm: scope.context || scope.memory
        }
    }
}

struct HostContextAPI: Sendable {
    let daemon: Daemon
    let scope: HostContextScope

    private struct Alias: Encodable { let host: String }
    private struct Batch: Encodable { let hosts: [String] }
    private struct Search: Encodable {
        let host: String
        let binding: String
        let scope = "connection"
        let query: String
        let includeArchived: Bool
        let cursor: String?
    }
    private struct Entry: Encodable {
        let host: String
        let binding: String
        let scope = "connection"
        let entryId: String
        var revision: String? = nil
        var cursor: String? = nil
    }
    private struct ReceiptLookup: Encodable {
        let host: String
        let operation: HostContextReceipt.Operation
        let requestId: String
    }
    private struct Pin: Encodable {
        let host: String
        let binding: String
        let entryId: String
        let expectedRevision: String
        let requestId: String
        let pinned: Bool
    }
    private struct Confirm: Encodable { let host: String; let reviewToken: String }
    private struct Confirmed: Decodable { let host: String; let binding: String }

    func summaries(_ hosts: [String]) async throws -> HostContextList {
        try await daemon.hostContext(.summaries, Batch(hosts: hosts), scope: scope)
    }

    func info(_ host: String) async throws -> HostContextInfo {
        try await daemon.hostContext(.info, Alias(host: host), scope: scope)
    }

    func patch(_ request: HostContextProfileWrite) async throws -> HostContextProfileResponse {
        try await daemon.hostContext(.profile, request, scope: scope)
    }

    func search(_ host: String, binding: String, query: String, archived: Bool,
                cursor: String?) async throws -> HostContextSearchPage {
        try await daemon.hostContext(.search, Search(host: host, binding: binding, query: query,
                                                      includeArchived: archived, cursor: cursor), scope: scope)
    }

    func read(_ host: String, binding: String, entryId: String,
              revision: String? = nil) async throws -> HostContextEntry {
        try await daemon.hostContext(.read, Entry(host: host, binding: binding, entryId: entryId,
                                                  revision: revision), scope: scope)
    }

    func write(_ request: HostContextMemoryWrite) async throws -> HostContextReceipt {
        try await daemon.hostContext(.write, request, scope: scope)
    }

    func history(_ host: String, binding: String, entryId: String,
                 cursor: String?) async throws -> HostContextHistoryPage {
        try await daemon.hostContext(.history, Entry(host: host, binding: binding, entryId: entryId,
                                                     cursor: cursor), scope: scope)
    }

    func receipt(_ host: String, operation: HostContextReceipt.Operation,
                 requestId: String) async throws -> HostContextReceipt {
        guard operation == .profilePatch ? scope.context : scope.memory else {
            throw HostContextIssue(code: "unsupported")
        }
        return try await daemon.hostContext(.receipt, ReceiptLookup(host: host, operation: operation,
                                                                     requestId: requestId), scope: scope)
    }

    func pin(_ host: String, binding: String, entry: HostContextEntry,
             requestId: String) async throws -> HostContextReceipt {
        try await daemon.hostContext(.pin, Pin(host: host, binding: binding, entryId: entry.entryId,
            expectedRevision: entry.revision, requestId: requestId, pinned: !entry.pinned), scope: scope)
    }

    func review(_ host: String) async throws -> HostContextRouteReview {
        try await daemon.hostContext(.routeReview, Alias(host: host), scope: scope)
    }

    func confirm(_ review: HostContextRouteReview) async throws {
        let response: Confirmed = try await daemon.hostContext(.routeConfirm,
            Confirm(host: review.host, reviewToken: review.reviewToken), scope: scope)
        guard response.host == review.host, !response.binding.isEmpty else {
            throw HostContextIssue(code: "result_unknown")
        }
    }
}
