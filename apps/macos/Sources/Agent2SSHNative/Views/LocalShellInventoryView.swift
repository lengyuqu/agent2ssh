import SwiftUI

struct LocalShellInventoryView: View {
    let inventory: LocalEnvironmentsResponse
    let shells: [DiscoveredLocalShell]

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("账户登录 Shell · \(inventory.loginShell ?? L("未知"))"))
                    .accessibilityIdentifier("exec-local-shell-login")
                Text(L("本机执行 Shell · \(inventory.defaultExecutionShell ?? L("不可用"))"))
                    .accessibilityIdentifier("exec-local-shell-default")
                Text(L("下方是发现的程序。可执行目标请从本机环境列表选择。"))
                    .foregroundStyle(.secondary)
                if shells.isEmpty {
                    Text(L("没有发现可用的 Shell 程序。"))
                }
                ForEach(shells) { shell in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(shell.name)
                        Text(shell.path).font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
            .padding(.vertical, 4)
        } label: {
            Text(L("本机 Shell 程序（\(shells.count)）")).font(.caption.weight(.semibold))
        }
        .font(.caption2)
        .padding(.horizontal, 12).padding(.vertical, 3)
        .accessibilityIdentifier("exec-local-shell-inventory")
    }
}
