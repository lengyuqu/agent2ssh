import SwiftUI

/// Only offered for a stopped local profile. The CLI rechecks the preview
/// revision while holding the same lock as daemon startup.
struct OfflineTokenRotationView: View {
    @State private var plan: DaemonManagementCLI.RotationPlan?
    @State private var busy = false
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(L("轮换本地服务令牌…")) { perform(nil) }
                .disabled(busy)
                .accessibilityIdentifier("daemon-token-review")
            if let notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("daemon-token-notice")
            }
        }
        .sheet(item: $plan) { review in
            VStack(alignment: .leading, spacing: 12) {
                Text(L("轮换本地服务令牌？")).font(.headline)
                Text(review.configDir).font(.caption.monospaced()).textSelection(.enabled)
                Text(L("原令牌将失效。服务仍保持停止，使用旧令牌的客户端需要更新连接配置。"))
                HStack {
                    Spacer()
                    Button(L("取消"), role: .cancel) { plan = nil }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("daemon-token-cancel")
                    Button(L("确认轮换"), role: .destructive) {
                        plan = nil
                        perform(review)
                    }
                    .accessibilityIdentifier("daemon-token-confirm")
                }
            }
            .frame(width: 420)
            .padding(18)
        }
    }

    private func perform(_ review: DaemonManagementCLI.RotationPlan?) {
        guard !busy, let cli = DaemonManagementCLI.bundled() else { return }
        busy = true
        notice = nil
        Task {
            defer { busy = false }
            do {
                if let review {
                    try await cli.rotate(review)
                    notice = L("已轮换令牌。本地服务尚未启动。")
                } else {
                    plan = try await cli.rotationPlan()
                }
            } catch {
                notice = review == nil
                    ? L("无法读取轮换预览，请检查服务已停止并且令牌文件存在。")
                    : L("无法确认轮换结果，请核对服务和客户端状态。不会自动重试。")
            }
        }
    }
}
