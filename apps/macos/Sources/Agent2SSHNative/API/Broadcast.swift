import Foundation

/// One target of a broadcast: a live terminal this client itself opened.
///
/// The identity is `terminal_id` — the ephemeral id the daemon's WebSocket
/// handshake returned — plus the alias that connection was actually opened
/// with. Two panes on the same host are two different targets, and a pane that
/// reconnects is a *new* `terminal_id`, not the old one re-used.
struct BroadcastTarget: Codable, Equatable, Hashable, Identifiable, Sendable {
    let terminalId: String
    let host: String

    var id: String { terminalId }
}

struct BroadcastRequest: Encodable, Sendable {
    let targets: [BroadcastTarget]
    let command: String
    /// Always false. `force` exists on the daemon to bypass an approval; a
    /// broadcast UI must never decide that for the user.
    let force = false
    /// Authorization is all-or-nothing: either every target passes or none is
    /// sent. This does **not** make remote execution atomic.
    let allOrNothing = true

    enum CodingKeys: String, CodingKey {
        case targets, command, force
        case allOrNothing = "all_or_nothing"
    }
}

/// One target's verdict, on either route.
struct BroadcastVerdict: Decodable, Equatable, Identifiable, Sendable {
    let terminalId: String
    let host: String
    let riskLevel: String?
    let requiresApproval: Bool?
    let matchedPolicy: String?
    let authorized: Bool?
    /// Only ever true on the run route, when an approver granted this target
    /// during that request.
    let approvalGranted: Bool?
    /// Enqueued to the live terminal. **Not** "the remote command succeeded".
    let sent: Bool?
    let error: String?

    var id: String { terminalId }
}

/// The answer to both `/terminal/broadcast/preview` and `/terminal/broadcast`.
///
/// A 200 says nothing about which targets went: gate pauses, rate limits,
/// rejected approvals and approval timeouts all arrive as per-target verdicts
/// inside this body, with the status staying 200.
struct BroadcastResponse: Decodable, Equatable, Sendable {
    let broadcastId: String
    let enqueuedAny: Bool
    let allOrNothing: Bool
    let targets: [BroadcastVerdict]
}

/// Byte-exact identity for values that the daemon compares as Rust `String`s.
///
/// Swift's `String ==` applies Unicode canonical equivalence, which would treat
/// NFC and NFD spellings as the same command even though the daemon receives
/// different UTF-8 bytes. A broadcast must compare the actual bytes.
enum BroadcastBytes {
    static func equal(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    static func key(_ value: String) -> [UInt8] {
        Array(value.utf8)
    }
}

/// A structural fault in a preview or run response.
///
/// A response that fails any of these cannot be trusted to authorize a run or
/// to describe what happened: a missing or extra target, a duplicated target,
/// a mismatched host, a missing authorization field, or a preview that claims
/// to have sent input or already obtained approval are all rejected.
enum BroadcastResponseIssue: Equatable, Sendable, CustomStringConvertible {
    case invalidBroadcastId
    case allOrNothingNotSet
    case previewEnqueued
    case targetCount(expected: Int, actual: Int)
    case missingTarget(terminalId: String)
    case extraTarget(terminalId: String)
    case duplicateTarget(terminalId: String)
    case hostMismatch(terminalId: String, expected: String, actual: String)
    case missingAuthorization(terminalId: String)
    case missingApprovalRequirement(terminalId: String)
    case previewClaimedApproval(terminalId: String)
    case previewClaimedSent(terminalId: String)
    case reusedPreviewBroadcastId

    var description: String {
        switch self {
        case .invalidBroadcastId:
            L("广播 ID 缺失或格式无效")
        case .allOrNothingNotSet:
            L("响应未确认全有或全无授权")
        case .previewEnqueued:
            L("预览响应声称已入队")
        case let .targetCount(expected, actual):
            L("目标数量不匹配（请求 \(expected) 个，响应 \(actual) 个）")
        case let .missingTarget(id):
            L("响应缺少目标 \(String(id.prefix(8)))")
        case let .extraTarget(id):
            L("响应包含未请求的目标 \(String(id.prefix(8)))")
        case let .duplicateTarget(id):
            L("响应重复列出目标 \(String(id.prefix(8)))")
        case let .hostMismatch(id, expected, actual):
            L("目标 \(String(id.prefix(8))) 主机不匹配（期望 \(expected)，响应 \(actual)）")
        case let .missingAuthorization(id):
            L("目标 \(String(id.prefix(8))) 缺少授权状态")
        case let .missingApprovalRequirement(id):
            L("目标 \(String(id.prefix(8))) 缺少审批要求")
        case let .previewClaimedApproval(id):
            L("预览响应把目标 \(String(id.prefix(8))) 标成已批准")
        case let .previewClaimedSent(id):
            L("预览响应把目标 \(String(id.prefix(8))) 标成已发送")
        case .reusedPreviewBroadcastId:
            L("正式广播复用了预览的广播 ID")
        }
    }
}

extension BroadcastResponse {
    /// Exact one-to-one check of the response against the frozen request.
    ///
    /// Order is not significant, but every requested `terminal_id` must appear
    /// once with exactly the requested `host`, and nothing else may appear.
    /// `authorized` and `requires_approval` are mandatory because absence is
    /// not a permission grant.
    func correspondenceIssues(expected: [BroadcastTarget],
                              preview: Bool,
                              previewBroadcastId: String? = nil) -> [BroadcastResponseIssue] {
        var issues: [BroadcastResponseIssue] = []
        if UUID(uuidString: broadcastId) == nil {
            issues.append(.invalidBroadcastId)
        }
        if previewBroadcastId.map({ BroadcastBytes.equal($0, broadcastId) }) == true {
            issues.append(.reusedPreviewBroadcastId)
        }
        if !allOrNothing {
            issues.append(.allOrNothingNotSet)
        }
        if preview && enqueuedAny {
            issues.append(.previewEnqueued)
        }
        if targets.count != expected.count {
            issues.append(.targetCount(expected: expected.count, actual: targets.count))
        }
        var expectedByID: [[UInt8]: BroadcastTarget] = [:]
        for target in expected {
            expectedByID[BroadcastBytes.key(target.terminalId)] = target
        }
        var seen = Set<[UInt8]>()
        for verdict in targets {
            let key = BroadcastBytes.key(verdict.terminalId)
            guard seen.insert(key).inserted else {
                issues.append(.duplicateTarget(terminalId: verdict.terminalId))
                continue
            }
            guard let want = expectedByID[key] else {
                issues.append(.extraTarget(terminalId: verdict.terminalId))
                continue
            }
            if !BroadcastBytes.equal(verdict.host, want.host) {
                issues.append(.hostMismatch(terminalId: verdict.terminalId,
                                            expected: want.host, actual: verdict.host))
            }
            if verdict.authorized == nil {
                issues.append(.missingAuthorization(terminalId: verdict.terminalId))
            }
            if verdict.requiresApproval == nil {
                issues.append(.missingApprovalRequirement(terminalId: verdict.terminalId))
            }
            if preview && verdict.approvalGranted == true {
                issues.append(.previewClaimedApproval(terminalId: verdict.terminalId))
            }
            if preview && verdict.sent == true {
                issues.append(.previewClaimedSent(terminalId: verdict.terminalId))
            }
        }
        for target in expected where !seen.contains(BroadcastBytes.key(target.terminalId)) {
            issues.append(.missingTarget(terminalId: target.terminalId))
        }
        return issues
    }

    /// A preview may proceed only when every target passed preflight and none
    /// is refused. `requires_approval: true` is allowed — it means the run will
    /// ask for approval, not that approval has already been granted.
    var isSubmitEligiblePreview: Bool {
        !targets.isEmpty && targets.allSatisfy { verdict in
            verdict.authorized == true
                && (verdict.error ?? "").isEmpty
                && verdict.sent != true
        }
    }

    var refusedTargets: [BroadcastVerdict] {
        targets.filter { verdict in
            verdict.authorized == false || !(verdict.error ?? "").isEmpty
        }
    }
}

/// What the client refuses before a request is ever built.
///
/// These mirror the daemon's own 400 conditions so the user gets the reason in
/// the sheet rather than as a round-trip failure — and so nothing is silently
/// trimmed or split to make an invalid command valid.
enum BroadcastValidation: Equatable, Sendable {
    case emptyCommand
    case multiline
    case controlCharacters
    case tooFewTargets(Int)
    case tooManyTargets(Int)
    case duplicateTargets
    case emptyTarget
    case staleTargets([String])
    case hostMismatch([String])

    var text: String {
        switch self {
        case .emptyCommand: L("请输入一条命令。")
        case .multiline: L("广播只支持单行命令，不能包含换行。")
        case .controlCharacters: L("命令不能包含制表符或其他控制字符。")
        case .tooFewTargets(let count): L("至少选择 2 个终端，当前 \(count) 个。")
        case .tooManyTargets(let count): L("最多 32 个终端，当前 \(count) 个。请缩小范围。")
        case .duplicateTargets: L("同一个终端只能出现一次。")
        case .emptyTarget: L("目标终端缺少有效 ID。请重新选择。")
        case .staleTargets(let hosts): L("这些终端已断开：\(hosts.joined(separator: L("、")))。请重新选择。")
        case .hostMismatch(let ids):
            L("这些终端的主机与当前连接不一致：\(ids.joined(separator: L("、")))。请重新选择。")
        }
    }

    /// The daemon's rules, applied here so the sheet can explain them.
    ///
    /// `command` is checked byte-for-byte: the client never trims, because
    /// trimming would change what the user asked to run.
    static func check(command: String, targets: [BroadcastTarget],
                      live: Set<String>) -> BroadcastValidation? {
        checkCommandAndTargets(command: command, targets: targets,
                               liveIDs: Set(live.map(BroadcastBytes.key)),
                               liveHosts: nil)
    }

    /// Stricter form used by the live sheet: every target must still exist
    /// with exactly the host its live candidate carries.
    static func check(command: String, targets: [BroadcastTarget],
                      liveTargets: [BroadcastTarget]) -> BroadcastValidation? {
        var liveHosts: [[UInt8]: String] = [:]
        for target in liveTargets {
            liveHosts[BroadcastBytes.key(target.terminalId)] = target.host
        }
        return checkCommandAndTargets(command: command, targets: targets,
                                      liveIDs: Set(liveHosts.keys),
                                      liveHosts: liveHosts)
    }

    private static func checkCommandAndTargets(command: String, targets: [BroadcastTarget],
                                               liveIDs: Set<[UInt8]>?,
                                               liveHosts: [[UInt8]: String]?) -> BroadcastValidation? {
        if command.isEmpty || command.unicodeScalars.allSatisfy({
            CharacterSet.whitespacesAndNewlines.contains($0)
        }) {
            return .emptyCommand
        }
        if command.contains(where: { $0.isNewline }) {
            return .multiline
        }
        if command.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) {
            return .controlCharacters
        }
        if targets.count < 2 { return .tooFewTargets(targets.count) }
        if targets.count > 32 { return .tooManyTargets(targets.count) }
        var seen = Set<[UInt8]>()
        for target in targets {
            if target.terminalId.isEmpty { return .emptyTarget }
            guard seen.insert(BroadcastBytes.key(target.terminalId)).inserted else {
                return .duplicateTargets
            }
        }
        if let liveIDs {
            let stale = targets.filter { !liveIDs.contains(BroadcastBytes.key($0.terminalId)) }
            if !stale.isEmpty { return .staleTargets(stale.map(\.host)) }
        }
        if let liveHosts {
            var mismatched: [String] = []
            for target in targets {
                guard let host = liveHosts[BroadcastBytes.key(target.terminalId)] else {
                    continue
                }
                if !BroadcastBytes.equal(host, target.host) {
                    mismatched.append(target.host)
                }
            }
            if !mismatched.isEmpty { return .hostMismatch(mismatched) }
        }
        return nil
    }
}
