import Foundation

struct HostSidebarRowPresentation {
    enum RetainedState: Equatable {
        case requesting, connected, reconnecting, disconnected, failed

        init?(connection: Connection?, requesting: Bool) {
            if requesting { self = .requesting }
            else if connection?.reconnecting == true { self = .reconnecting }
            else if connection?.connected == true && connection?.healthy == true { self = .connected }
            else if connection?.connected == true || connection?.lastError != nil
                        || ["failed", "unhealthy", "recovery_failed"].contains(connection?.state ?? "") {
                self = .failed
            } else if connection?.state == "disconnected" { self = .disconnected }
            else { return nil }
        }

        var symbol: String {
            switch self {
            case .requesting: "ellipsis.circle"
            case .connected: "link.circle.fill"
            case .reconnecting: "arrow.clockwise.circle"
            case .disconnected: "xmark.circle"
            case .failed: "exclamationmark.circle"
            }
        }

        var title: String {
            switch self {
            case .requesting: L("正在处理…")
            case .connected: L("已保持连接")
            case .reconnecting: L("正在重新连接…")
            case .disconnected: L("保持连接已断开")
            case .failed: L("保持连接异常")
            }
        }
    }

    let alias: String
    let address: String
    let fields: [HostAttributeDisplayRow]
    let selected: Bool
    let batchSelection: Bool?
    let currentInput: Bool
    let terminalCount: Int
    let terminalDisconnected: Bool
    let manualOnly: Bool
    let retained: RetainedState?

    init(host: Host, display: HostDisplayPreferences, selected: Bool, batchSelection: Bool?,
         terminalCount: Int, terminalDisconnected: Bool, currentInput: Bool, retained: RetainedState?) {
        alias = host.name
        address = host.address
        fields = display.displayRows(for: host)
        self.selected = batchSelection ?? selected
        self.batchSelection = batchSelection
        self.currentInput = currentInput
        self.terminalCount = terminalCount
        self.terminalDisconnected = terminalDisconnected
        manualOnly = host.aiAllowed == false
        self.retained = retained
    }

    var leadingSymbol: String {
        if let batchSelection { return batchSelection ? "checkmark.square.fill" : "square" }
        return currentInput ? "terminal.fill" : "server.rack"
    }

    var sessionBadge: String? {
        guard terminalCount > 1 else { return nil }
        return terminalCount > 99 ? "99+" : terminalCount.formatted()
    }

    // A focused single session already has a terminal symbol in the leading column.
    var showsSessionBadge: Bool {
        terminalCount > 1 || (terminalCount == 1 && (!currentInput || batchSelection != nil))
    }

    var hasStatusLine: Bool {
        showsSessionBadge || terminalDisconnected || retained != nil || manualOnly
    }

    var selectionTitle: String? {
        if let batchSelection { return batchSelection ? L("已选择") : L("未选择") }
        return selected ? L("已选中") : nil
    }

    var details: [String] {
        var parts = [alias, address]
        if let selectionTitle { parts.append(selectionTitle) }
        if currentInput { parts.append(L("当前终端输入目标")) }
        if terminalCount > 0 { parts.append(L("已打开 \(terminalCount) 个终端")) }
        if terminalDisconnected { parts.append(L("终端已断开")) }
        if let retained { parts.append(retained.title) }
        if manualOnly { parts.append(L("仅人工操作")) }
        parts.append(contentsOf: fields.map(\.accessibleText))
        return parts
    }

    var interactionHint: String {
        if batchSelection != nil { return L("点按切换选择；Shift 点按选择一段连续主机") }
        return L("双击打开终端，右键查看更多操作")
    }
}
