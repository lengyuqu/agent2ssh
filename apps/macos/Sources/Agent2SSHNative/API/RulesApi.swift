import Foundation

// MARK: - SSH algorithm preferences (F55)

/// The eight comma-separated algorithm lists the daemon validates and stores
/// in `ssh_algos.json`. All eight are sent whole on every save.
struct SshAlgoPrefs: Codable, Equatable, Sendable {
    var kex: String
    var hostkey: String
    var cipherCs: String
    var cipherSc: String
    var macCs: String
    var macSc: String
    var compCs: String
    var compSc: String
}

struct AlgoPrefsState: Decodable, Equatable, Sendable {
    let prefs: SshAlgoPrefs
    let custom: Bool
    let defaults: SshAlgoPrefs

    struct Difference: Equatable, Sendable {
        let field: String
        let title: String
        let current: String
        let defaultValue: String
    }

    var differences: [Difference] {
        var rows: [Difference] = []
        if prefs.kex != defaults.kex {
            rows.append(.init(field: "kex", title: L("密钥交换（KEX）"), current: prefs.kex, defaultValue: defaults.kex))
        }
        if prefs.hostkey != defaults.hostkey {
            rows.append(.init(field: "hostkey", title: L("主机密钥"), current: prefs.hostkey, defaultValue: defaults.hostkey))
        }
        if prefs.cipherCs != defaults.cipherCs {
            rows.append(.init(field: "cipherCs", title: L("客户端→服务端加密"), current: prefs.cipherCs, defaultValue: defaults.cipherCs))
        }
        if prefs.cipherSc != defaults.cipherSc {
            rows.append(.init(field: "cipherSc", title: L("服务端→客户端加密"), current: prefs.cipherSc, defaultValue: defaults.cipherSc))
        }
        if prefs.macCs != defaults.macCs {
            rows.append(.init(field: "macCs", title: L("客户端→服务端 MAC"), current: prefs.macCs, defaultValue: defaults.macCs))
        }
        if prefs.macSc != defaults.macSc {
            rows.append(.init(field: "macSc", title: L("服务端→客户端 MAC"), current: prefs.macSc, defaultValue: defaults.macSc))
        }
        if prefs.compCs != defaults.compCs {
            rows.append(.init(field: "compCs", title: L("客户端→服务端压缩"), current: prefs.compCs, defaultValue: defaults.compCs))
        }
        if prefs.compSc != defaults.compSc {
            rows.append(.init(field: "compSc", title: L("服务端→客户端压缩"), current: prefs.compSc, defaultValue: defaults.compSc))
        }
        return rows
    }
}

// MARK: - Audit redaction rules (F56)

struct RedactRuleInfo: Decodable, Identifiable, Equatable, Sendable {
    let pattern: String
    let replacement: String
    let isBuiltin: Bool

    var id: String { pattern }
}

struct RedactRuleCreateBody: Encodable, Equatable, Sendable {
    let pattern: String
    let replacement: String
}

struct RedactRuleUpdateBody: Encodable, Equatable, Sendable {
    let pattern: String
    let replacement: String
    let newPattern: String?
}

struct RedactRuleDeleteBody: Encodable, Equatable, Sendable {
    let pattern: String
    let force: Bool
}

// MARK: - Terminal highlight rules (F57)

struct HighlightRule: Codable, Identifiable, Equatable, Sendable {
    let keyword: String
    let name: String
    let color: String
    let enabled: Bool
    let isRegex: Bool
    let isCaseSensitive: Bool

    var id: String { keyword }

    func with(enabled: Bool) -> HighlightRule {
        HighlightRule(keyword: keyword, name: name, color: color, enabled: enabled,
                      isRegex: isRegex, isCaseSensitive: isCaseSensitive)
    }
}

struct HighlightRuleUpdateBody: Encodable, Equatable, Sendable {
    let keyword: String
    let rule: HighlightRule
}

struct HighlightRuleDeleteBody: Encodable, Equatable, Sendable {
    let keyword: String
    let force: Bool
}

// MARK: - Webhook configuration (F57)

/// The daemon's `GET/PUT /webhook/config` view: saved fields plus a stable
/// digest of their exact contents. `revision` is a configuration revision,
/// deliberately distinct from the daemon instance's `/health` revision.
/// `PUT` sends `WebhookConfigUpdate` so the digest is never written back.
struct WebhookConfig: Codable, Equatable, Sendable {
    var url: String?
    var events: [String]
    var secret: String?
    var revision: String?
    var secretConfigured: Bool?
    var retainSecret: Bool?

    init(url: String?, events: [String], secret: String?, revision: String? = nil,
         secretConfigured: Bool? = nil, retainSecret: Bool? = nil) {
        self.url = url
        self.events = events
        self.secret = secret
        self.revision = revision
        self.secretConfigured = secretConfigured
        self.retainSecret = retainSecret
    }

    var updateBody: WebhookConfigUpdate {
        WebhookConfigUpdate(url: url, events: events, secret: secret,
                            expectedRevision: retainSecret == nil ? nil : revision, retainSecret: retainSecret)
    }

    static var knownEvents: [(id: String, title: String, detail: String)] {
        [
            ("approval_required", L("审批请求"), L("出现需要人工决定的审批请求时发送")),
            ("exec_completed", L("命令执行结束"), L("受控执行结束（含结果未知）时发送")),
            ("exec_blocked", L("执行被阻止"), L("受控执行被策略或门禁阻止时发送")),
            ("anomaly_detected", L("异常检测"), L("daemon 检测到异常时发送")),
            ("diagnostic_error", L("诊断错误"), L("daemon 记录错误级诊断时发送")),
        ]
    }

    static func isKnownEvent(_ id: String) -> Bool {
        knownEvents.contains { $0.id == id }
    }

    static func eventTitle(_ id: String) -> String {
        knownEvents.first(where: { $0.id == id })?.title ?? id
    }
}

struct WebhookConfigUpdate: Encodable, Equatable, Sendable {
    let url: String?
    let events: [String]
    let secret: String?
    var expectedRevision: String?
    var retainSecret: Bool?
}

struct WebhookDeliveryRecord: Decodable, Equatable, Sendable {
    let kind: String
    let event: String
    let at: String
    let result: String
    let httpStatus: Int?
    let reason: String?
}

struct WebhookStatusView: Decodable, Equatable, Sendable {
    let revision: String
    let configured: Bool
    let lastTest: WebhookDeliveryRecord?
    let lastBusiness: WebhookDeliveryRecord?

    func with(lastTest: WebhookDeliveryRecord?) -> WebhookStatusView {
        WebhookStatusView(revision: revision, configured: configured,
                          lastTest: lastTest, lastBusiness: lastBusiness)
    }
}

struct WebhookTestResponse: Decodable, Equatable, Sendable {
    let revision: String
    let delivery: WebhookDeliveryRecord
}

struct WebhookTestBody: Encodable, Equatable, Sendable {
    let expectedRevision: String
}

// MARK: - Clipboard redaction (PA14, contract `redact.clipboard`)

struct ClipboardRedactBody: Encodable, Equatable, Sendable {
    let text: String
}

struct ClipboardRedactResponse: Decodable, Equatable, Sendable {
    let redacted: String
}

// MARK: - Services

@MainActor
protocol RulesService: AnyObject {
    func algoPrefs() async throws -> AlgoPrefsState
    func saveAlgoPrefs(_ prefs: SshAlgoPrefs) async throws -> AlgoPrefsState
    func resetAlgoPrefs() async throws -> AlgoPrefsState

    func redactRules() async throws -> [RedactRuleInfo]
    func addRedactRule(pattern: String, replacement: String) async throws -> [RedactRuleInfo]
    func updateRedactRule(pattern: String, replacement: String, newPattern: String?) async throws -> [RedactRuleInfo]
    func deleteRedactRule(pattern: String) async throws -> [RedactRuleInfo]
    func resetRedactRules() async throws -> [RedactRuleInfo]

    func highlightRules() async throws -> [HighlightRule]
    func addHighlightRule(_ rule: HighlightRule) async throws -> [HighlightRule]
    func updateHighlightRule(keyword: String, rule: HighlightRule) async throws -> [HighlightRule]
    func deleteHighlightRule(keyword: String) async throws -> [HighlightRule]
    func resetHighlightRules() async throws -> [HighlightRule]

    func webhookConfig() async throws -> WebhookConfig
    func saveWebhookConfig(_ config: WebhookConfig) async throws -> WebhookConfig
    func webhookStatus() async throws -> WebhookStatusView
    func testWebhook(expectedRevision: String) async throws -> WebhookTestResponse
}

@MainActor
protocol ClipboardRedactionService: AnyObject {
    /// Returns the redacted text. Throws `DaemonError` for 413, 500
    /// `redact_rules_unavailable`, 401/403, a missing route or transport
    /// failure; the caller must fail closed on every throw.
    func redactClipboard(_ text: String) async throws -> String
}
