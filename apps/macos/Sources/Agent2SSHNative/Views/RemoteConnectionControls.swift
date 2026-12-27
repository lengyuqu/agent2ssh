import SwiftUI

struct RemoteConnectionControls: View {
    let workspace: Workspace
    let host: Host
    let confirming: Bool
    let prepare: (RemoteConnectionPlan) -> Void

    var body: some View {
        if workspace.remoteConnectionControlIssue == nil {
            HStack(spacing: 8) {
                connectionButton(.connect)
                connectionButton(.disconnect)
                connectionButton(.reconnect)
            }
        }
        if let feedback = workspace.remoteConnectionFeedback[host.name] {
            HStack(alignment: .top, spacing: 4) {
                if workspace.remoteConnectionSubmitting.contains(host.name) {
                    ProgressView().controlSize(.mini)
                }
                Text(feedback.message)
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-host-connection-feedback-\(host.name)")
            }
        }
    }

    private func connectionButton(_ action: RemoteConnectionAction) -> some View {
        let plan = workspace.remoteConnectionPlan(action, matching: host)
        return Button(action.title, systemImage: action.icon) {
            if let plan { prepare(plan) }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help(action.title)
        .disabled(plan == nil || confirming)
        .accessibilityIdentifier("remote-host-connection-\(action.rawValue)-\(host.name)")
    }
}

struct RemoteConnectionConfirmation: View {
    let plan: RemoteConnectionPlan
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title = plan.action.confirmationTitle {
                Text(title).fontWeight(.semibold)
            }
            Text("\(plan.service) · \(plan.host)").lineLimit(2)
            Text(L("此操作可能中断该主机上正在使用的 SSH 通道。"))
                .foregroundStyle(.secondary)
            HStack {
                Button(L("取消"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("remote-host-connection-cancel")
                Spacer()
                Button(plan.action.title, role: plan.action == .disconnect ? .destructive : nil, action: confirm)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("remote-host-connection-confirm")
            }
        }
        .font(.caption)
        .padding(6)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-host-connection-confirmation")
    }
}
