import Foundation

/// One target of a broadcast: a live terminal this client itself opened.
///
/// The identity is `terminal_id` — the ephemeral id the daemon's WebSocket
/// handshake returned — plus the alias that connection was actually opened
/// with. Two panes on the same host are two different targets, and a pane that
/// reconnects is a *new* `terminal_id`, not the old one re-used.
struct BroadcastTarget: Codable, Equatable, Identifiable, Sendable {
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
    case staleTargets([String])

    var text: String {
        switch self {
        case .emptyCommand: "请输入一条命令。"
        case .multiline: "广播只支持单行命令，不能包含换行。"
        case .controlCharacters: "命令不能包含制表符或其他控制字符。"
        case .tooFewTargets(let count): "至少选择 2 个终端，当前 \(count) 个。"
        case .tooManyTargets(let count): "最多 32 个终端，当前 \(count) 个。请缩小范围。"
        case .duplicateTargets: "同一个终端只能出现一次。"
        case .staleTargets(let hosts): "这些终端已断开：\(hosts.joined(separator: "、"))。请重新选择。"
        }
    }

    /// The daemon's rules, applied here so the sheet can explain them.
    ///
    /// `command` is checked byte-for-byte: the client never trims, because
    /// trimming would change what the user asked to run.
    static func check(command: String, targets: [BroadcastTarget],
                      live: Set<String>) -> BroadcastValidation? {
        if command.isEmpty { return .emptyCommand }
        if command.contains("\n") || command.contains("\r") { return .multiline }
        if command.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) { return .controlCharacters }
        if targets.count < 2 { return .tooFewTargets(targets.count) }
        if targets.count > 32 { return .tooManyTargets(targets.count) }
        if Set(targets.map(\.terminalId)).count != targets.count { return .duplicateTargets }
        let stale = targets.filter { !live.contains($0.terminalId) }
        if !stale.isEmpty { return .staleTargets(stale.map(\.host)) }
        return nil
    }
}
