import SwiftUI

enum TerminalTabStripSizing {
    static let minimumWidth: CGFloat = 92
    static let detailWidth: CGFloat = 142
    static let spacing: CGFloat = 4

    static func width(available: CGFloat, count: Int) -> CGFloat {
        let visibleCount = min(4, max(1, count))
        let share = (available - CGFloat(visibleCount - 1) * spacing) / CGFloat(visibleCount)
        return min(205, max(minimumWidth, share.rounded(.down)))
    }
}

@MainActor
struct TerminalTabPresentation {
    enum Connection: Equatable {
        case failed, opening, closed, connected
    }

    let sessionNumber: Int
    let connection: Connection
    let unread: Bool
    let summary: String

    init(tab: TerminalTab) {
        let sessions = tab.sessions
        sessionNumber = tab.active.number
        if sessions.contains(where: { $0.error != nil }) {
            connection = .failed
        } else if sessions.contains(where: \.isOpening) {
            connection = .opening
        } else if sessions.allSatisfy(\.isClosed) {
            connection = .closed
        } else {
            connection = .connected
        }
        unread = tab.hasUnreadOutput
        let transferring = sessions.filter { $0.files.transferring }.count
        let failures = sessions.filter { $0.error != nil }.count
        summary = [L("会话 \(sessionNumber)"), tab.active.address, tab.active.status,
                   failures > 0 ? L("\(failures) 个窗格出现连接错误") : nil,
                   tab.hasMultipleSlots ? L("\(tab.displayedPaneCount) 个分屏窗格") : nil,
                   transferring > 0 ? L("\(transferring) 个文件传输") : nil,
                   unread ? L("后台有新输出") : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var connectionIcon: String? {
        switch connection {
        case .failed: "exclamationmark.triangle.fill"
        case .opening: "ellipsis.circle"
        case .closed: "bolt.slash"
        case .connected: nil
        }
    }
}

enum TerminalPaneSelection: Equatable {
    case unselected, selected, receivingInput

    static func resolve(selected: Bool, displayed: Bool, attached: Bool, windowIsKey: Bool,
                        firstResponder: Bool) -> Self {
        guard selected else { return .unselected }
        return displayed && attached && windowIsKey && firstResponder ? .receivingInput : .selected
    }

    var detail: String? {
        switch self {
        case .unselected: nil
        case .selected: L("活动分屏")
        case .receivingInput: L("正在接收键盘输入")
        }
    }

    var icon: String {
        switch self {
        case .unselected: "circle"
        case .selected: "circle.inset.filled"
        case .receivingInput: "keyboard"
        }
    }
}

struct TerminalChromeCloseButton: View {
    let title: String
    let identifier: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
                .background(.primary.opacity(hovering ? 0.12 : 0.04), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .help(title)
    }
}
