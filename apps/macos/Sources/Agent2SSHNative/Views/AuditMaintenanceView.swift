import SwiftUI

struct AuditMaintenanceMenu: View {
    let workspace: Workspace
    private var controller: AuditMaintenanceController { workspace.auditMaintenance }

    var body: some View {
        Menu {
            action(.rotate, identifier: "audit-maintenance-rotate")
            action(.clear, identifier: "audit-maintenance-clear")
        } label: {
            Label(L("审计管理"), systemImage: "archivebox")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!workspace.canMaintainAudit || controller.busy)
        .help(workspace.remoteServiceName == nil ? L("管理当前本地配置的审计与归档") : L("管理所选远程服务的审计与归档"))
        .accessibilityIdentifier("audit-maintenance-menu")
    }

    private func action(_ action: AuditMaintenanceAction, identifier: String) -> some View {
        Button(action.title, role: action == .clear ? .destructive : nil) {
            if let plan = workspace.auditMaintenancePlan(action) { controller.prepare(plan) }
        }
        .accessibilityIdentifier(identifier)
    }
}

struct AuditMaintenanceConfirmation: View {
    let plan: AuditMaintenancePlan
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(plan.action.title).font(.headline)
            Text(plan.remoteService.map { L("远程配置 · \($0) · \(plan.configDirectory)") }
                 ?? L("本地配置：\(plan.configDirectory)"))
                .textSelection(.enabled)
                .accessibilityIdentifier("audit-maintenance-scope")
            Text(plan.action.impact)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L("取消"), role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("audit-maintenance-cancel")
                Button(plan.action.confirmationTitle,
                       role: plan.action == .clear ? .destructive : nil, action: confirm)
                    .accessibilityIdentifier("audit-maintenance-confirm")
            }
        }
        .padding(20)
        .frame(width: 420)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audit-maintenance-review")
    }
}
