import AppKit
import Darwin

enum TerminalCredentialKind: Equatable {
    case loginPassword, suPassword

    var title: String {
        switch self {
        case .loginPassword: L("登录账户密码")
        case .suPassword: L("su 密码（root）")
        }
    }

    static func shortcut(_ event: NSEvent) -> Self? {
        guard event.modifierFlags.intersection([.command, .shift, .control, .option]) == [.command, .control, .option] else {
            return nil
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "p": return .loginPassword
        case "u": return .suPassword
        default: return nil
        }
    }
}

struct TerminalCredentialBinding: Equatable {
    let nativeSession: UUID
    let daemonInstance: UUID
    let window: UUID
    let pane: UUID
    let terminal: UUID
    let connectionGeneration: UInt64
    let presentationGeneration: UInt64
    let host: String
    let login: String
    let route: String
    let credentialRevision: String
}

enum TerminalCredentialAvailability: Equatable {
    case ready(TerminalCredentialBinding)
    case disconnected, unsupportedTarget, unsupportedService, blocked, recording, inputBusy

    var message: String? {
        switch self {
        case .ready: nil
        case .disconnected: L("终端已断开，密码未发送。")
        case .unsupportedTarget: L("仅本人独占的本机原生 SSH 终端可使用密码。")
        case .unsupportedService: L("此服务无法保护终端密码输入。")
        case .blocked: L("当前窗格状态不允许发送密码。")
        case .recording: L("录制期间无法发送密码。")
        case .inputBusy: L("终端输入或验证仍在处理，密码未发送。")
        }
    }
}

enum TerminalCredentialReceipt: Equatable {
    case pending, missing, unavailable, stale, expired, cancelled, notSent, sent, unknown

    var message: String {
        switch self {
        case .pending: L("正在发送密码…")
        case .missing: L("未保存所选密码。")
        case .unavailable: L("所选密码不可用，未发送。")
        case .stale: L("原终端或凭据已变化，密码未发送。")
        case .expired: L("此次操作已过期，密码未发送。")
        case .cancelled: L("已取消，密码未发送。")
        case .notSent: L("密码未发送。")
        case .sent: L("已发送，请查看终端结果。")
        case .unknown: L("发送结果未知，请查看原终端。")
        }
    }
}

/// The trusted native bridge attaches this adapter per pane after capability and
/// output isolation are proved. There is no wire transport for it in this card.
@MainActor
struct TerminalCredentialAdapter {
    let current: () -> TerminalCredentialAvailability
    let send: (TerminalCredentialIntent) async -> TerminalCredentialReceipt
    var sendManual: ((TerminalCredentialIntent, String) async -> TerminalCredentialReceipt)? = nil
    var cancelManual: ((TerminalCredentialIntent) -> Void)? = nil
}

struct TerminalCredentialIntent: Equatable {
    let binding: TerminalCredentialBinding
    let gesture: UUID
    let sequence: UInt64
    let openedBootMillis: UInt64
    let expiresBootMillis: UInt64
    let kind: TerminalCredentialKind
}

@MainActor
final class TerminalCredentialActions {
    struct Choice {
        fileprivate let binding: TerminalCredentialBinding
        fileprivate let gesture: UUID
        fileprivate let sequence: UInt64
        fileprivate let openedBootMillis: UInt64
        fileprivate let expiresBootMillis: UInt64
    }

    var current: () -> TerminalCredentialAvailability = { .unsupportedService }
    var send: (TerminalCredentialIntent) async -> TerminalCredentialReceipt = { _ in .notSent }
    var show: (String) -> Void = { _ in }
    var allowsGesture: () -> Bool = { false }
    var sendManual: ((TerminalCredentialIntent, String) async -> TerminalCredentialReceipt)?
    var cancelManual: ((TerminalCredentialIntent) -> Void)?
    var showMissing: (Bool) -> Void = { _ in }

    private var nextSequence: UInt64 = 0
    private var armed: UUID?
    private var inFlight: UUID?
    private var missing: TerminalCredentialIntent?

    var canEnterOnce: Bool { sendManual != nil }
    private let now: () -> UInt64

    /// Match the daemon's Darwin clock. Boot-relative time is comparable
    /// across this device's processes without depending on the wall clock.
    init(now: @escaping () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000 }) {
        self.now = now
    }

    var availability: TerminalCredentialAvailability {
        guard inFlight == nil, missing == nil else { return .inputBusy }
        return current()
    }

    func prepare() -> Choice? {
        guard allowsGesture(), case .ready(let binding) = availability else { return nil }
        let opened = now()
        let (expires, overflow) = opened.addingReportingOverflow(20_000)
        guard !overflow else { return nil }
        nextSequence += 1
        let gesture = UUID()
        armed = gesture
        return Choice(binding: binding, gesture: gesture, sequence: nextSequence,
                      openedBootMillis: opened, expiresBootMillis: expires)
    }

    func invalidate() {
        armed = nil
    }

    func cancelMissing() {
        guard let original = consumeMissing() else { return }
        cancelManual?(original)
        show(TerminalCredentialReceipt.cancelled.message)
    }

    func editMissing(_ edit: (TerminalCredentialBinding) -> Bool) {
        guard let original = consumeMissing() else { return }
        cancelManual?(original)
        guard valid(original) else { return }
        guard edit(original.binding) else {
            show(TerminalCredentialReceipt.stale.message)
            return
        }
        show(TerminalCredentialReceipt.notSent.message)
    }

    func submitMissing(_ value: String) {
        guard !value.isEmpty, let sendManual, let original = consumeMissing() else { return }
        guard valid(original) else {
            cancelManual?(original)
            return
        }
        inFlight = original.gesture
        show(TerminalCredentialReceipt.pending.message)
        Task { [weak self] in
            guard let self else { return }
            guard valid(original) else {
                inFlight = nil
                cancelManual?(original)
                return
            }
            let result = await sendManual(original, value)
            inFlight = nil
            show((result == .pending || result == .missing ? TerminalCredentialReceipt.unknown : result).message)
        }
    }

    private func consumeMissing() -> TerminalCredentialIntent? {
        guard let original = missing else { return nil }
        missing = nil
        showMissing(false)
        return original
    }

    private func valid(_ intent: TerminalCredentialIntent) -> Bool {
        let tick = now()
        guard tick < intent.expiresBootMillis else { show(TerminalCredentialReceipt.expired.message); return false }
        guard tick >= intent.openedBootMillis, allowsGesture(), current() == .ready(intent.binding) else {
            show(TerminalCredentialReceipt.stale.message)
            return false
        }
        return true
    }

    func submit(_ choice: Choice, kind: TerminalCredentialKind) {
        guard armed == choice.gesture else { return }
        invalidate()
        let tick = now()
        guard tick < choice.expiresBootMillis else { show(TerminalCredentialReceipt.expired.message); return }
        guard tick >= choice.openedBootMillis, allowsGesture() else { show(TerminalCredentialReceipt.stale.message); return }
        let live = availability
        guard case .ready(let binding) = live else {
            if let message = live.message { show(message) }
            return
        }
        guard choice.binding == binding else { show(TerminalCredentialReceipt.stale.message); return }
        let request = TerminalCredentialIntent(binding: choice.binding, gesture: choice.gesture,
                                               sequence: choice.sequence, openedBootMillis: choice.openedBootMillis,
                                               expiresBootMillis: choice.expiresBootMillis, kind: kind)
        inFlight = choice.gesture
        let exchange = send
        show(TerminalCredentialReceipt.pending.message)
        Task { [weak self] in
            guard let self else { return }
            // Recheck after entering the asynchronous exchange. The adapter must
            // also validate the original identity at its own receive boundary.
            guard valid(request) else {
                inFlight = nil
                return
            }
            let result = await exchange(request)
            inFlight = nil
            let final = result == .pending ? TerminalCredentialReceipt.unknown : result
            if final == .missing {
                guard valid(request) else {
                    cancelManual?(request)
                    return
                }
                missing = request
                showMissing(true)
            }
            show(final.message)
        }
    }
}
