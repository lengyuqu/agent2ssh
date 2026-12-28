import SwiftUI

extension View {
    /// Keep the presented operation alive until the button claims it. A native
    /// confirmationDialog can clear its binding before a button's Task starts.
    @MainActor
    func settingsConfirmationSheet<Plan: Identifiable>(
        _ plan: Plan?,
        title: String, message: String, confirmTitle: String,
        destructive: Bool = false, confirmID: String, cancelID: String,
        cancel: @escaping (Plan) -> Void, submit: @escaping (Plan) -> Void
    ) -> some View {
        sheet(item: Binding(
            get: { plan },
            set: { if $0 == nil, let plan { cancel(plan) } }
        )) { presented in
            VStack(alignment: .leading, spacing: 16) {
                Text(title).font(.headline)
                Text(message).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(L("取消"), role: .cancel) { cancel(presented) }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier(cancelID)
                    Button(confirmTitle, role: destructive ? .destructive : nil) { submit(presented) }
                        .accessibilityIdentifier(confirmID)
                }
            }
            .padding(22)
            .frame(width: 440)
        }
    }

    @MainActor
    func ruleConfirmationSheet(
        _ section: RulesConfirmation.Section, workspace: Workspace,
        confirmID: String, cancelID: String
    ) -> some View {
        let store = workspace.rules
        let plan = store.pendingConfirmation.flatMap { $0.section == section ? $0 : nil }
        return settingsConfirmationSheet(
            plan, title: plan?.title ?? "", message: workspace.settingsConfirmation(plan?.message ?? ""),
            confirmTitle: plan?.confirmTitle ?? "", destructive: plan?.isDestructive ?? false,
            confirmID: confirmID, cancelID: cancelID,
            cancel: { if store.pendingConfirmation?.id == $0.id { store.cancelConfirmation() } },
            submit: { store.confirmRuleChange($0, in: section) }
        )
    }
}
