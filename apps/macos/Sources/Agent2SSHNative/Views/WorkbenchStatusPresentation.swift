import SwiftUI

enum WorkbenchStatus: Equatable {
    case pending, waitingApproval, active, unconfirmed, failed, completed, stopped, other

    init(task: SharedTask) {
        if task.requiresResultVerification {
            self = .unconfirmed
            return
        }
        switch task.status {
        case "queued": self = .pending
        case "waiting_approval": self = .waitingApproval
        case "running", "cancelling": self = .active
        case "failed": self = .failed
        case "succeeded": self = .completed
        case "rejected", "cancelled": self = .stopped
        default: self = .other
        }
    }

    init(decision: ApprovalDecisionFeedback.Outcome) {
        switch decision {
        case .accepted: self = .completed
        case .unknown: self = .unconfirmed
        case .failed: self = .failed
        }
    }

    var symbol: String {
        switch self {
        case .pending: "clock"
        case .waitingApproval: "hand.raised"
        case .active: "arrow.triangle.2.circlepath"
        case .unconfirmed: "questionmark.diamond"
        case .failed: "xmark.octagon"
        case .completed: "checkmark.circle"
        case .stopped: "minus.circle"
        case .other: "info.circle"
        }
    }

    var tint: Color {
        switch self {
        case .waitingApproval, .unconfirmed: .orange
        case .failed: .red
        case .completed: .green
        default: .secondary
        }
    }
}

struct WorkbenchStatusLabel: View {
    let title: String
    let status: WorkbenchStatus

    var body: some View {
        Label {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: status.symbol)
                .font(.system(size: 12))
                .foregroundStyle(status.tint)
                .accessibilityHidden(true)
        }
        .font(.caption.weight(.medium))
        .help(title)
    }
}

struct WorkbenchPreviewText: View {
    let value: String
    var lines: Int? = 1
    var truncation: Text.TruncationMode = .middle

    var body: some View {
        Text(value)
            .lineLimit(lines)
            .truncationMode(truncation)
            .fixedSize(horizontal: false, vertical: true)
            .help(value)
            .accessibilityLabel(value)
    }
}

enum WorkbenchLocateScroll {
    static func transaction(reduceMotion: Bool) -> Transaction {
        var transaction = Transaction(animation: reduceMotion ? nil : .easeInOut(duration: 0.25))
        transaction.disablesAnimations = reduceMotion
        return transaction
    }
}

enum WorkbenchCommandPreview {
    static func offersExpansion(_ command: String) -> Bool {
        command.prefix(72).count == 72 || command.lazy.filter(\.isNewline).prefix(3).count == 3
    }
}
