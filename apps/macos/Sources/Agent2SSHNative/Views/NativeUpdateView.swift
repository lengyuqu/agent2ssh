import NativeUpdateKit
import SwiftUI

struct NativeUpdateView: View {
    @Bindable var updater = NativeUpdater.shared
    @State private var confirm = false
    private let installedBuild = NativeBuildInfo.current

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("已安装版本：\(installedBuild.version)（构建 \(installedBuild.build)）")).font(.caption)
                    .accessibilityIdentifier("update-installed-version")
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(L("源码提交")).foregroundStyle(.secondary)
                    Text(verbatim: installedBuild.revisionLabel).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("update-installed-revision")
                }
                .font(.caption)
                Toggle(L("启动时自动检查更新"), isOn: $updater.automatic)
                    .accessibilityIdentifier("update-auto")
                Text(status).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("update-status")
                if let update = updater.offer?.manifest {
                    Text(L("版本 \(update.release.version)（构建 \(update.release.build)） · \(ByteCountFormatter.string(fromByteCount: update.size, countStyle: .file))"))
                        .font(.headline)
                    ScrollView {
                        Text(verbatim: update.notes).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 120)
                    .accessibilityIdentifier("update-notes")
                    if updater.state == .downloading {
                        ProgressView(value: Double(updater.received), total: Double(update.size))
                            .accessibilityIdentifier("update-progress")
                    }
                }
                HStack {
                    switch updater.state {
                    case .checking, .downloading, .verifying:
                        Button(L("取消")) { updater.cancel() }.accessibilityIdentifier("update-cancel")
                    case .ready:
                        Button(L("安装并重启…")) { confirm = true }.accessibilityIdentifier("update-install")
                        Button(L("稍后安装")) { updater.cancel() }.accessibilityIdentifier("update-later")
                    case .quitting:
                        ProgressView().controlSize(.small)
                    default:
                        Button(L("检查更新")) { updater.check() }.accessibilityIdentifier("update-check")
                        if updater.offer != nil {
                            Button(L("下载")) { updater.download() }.accessibilityIdentifier("update-download")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { updater.start() }
        .alert(L("安装更新并重启 Agent2SSH？"), isPresented: $confirm) {
            Button(L("取消"), role: .cancel) {}
            Button(L("安装并重启")) { updater.install() }
        } message: {
            Text(L("将退出应用并替换完整应用包。请先保存工作。正在运行的 daemon 和 MCP 会继续使用旧版，请在会话和审批结束后分别重启服务和客户端。"))
        }
    }

    private var status: String {
        switch updater.state {
        case .idle:
            switch updater.restartResult {
            case "installed": return L("更新已安装。请在工作结束后重新加载旧版服务和 MCP 客户端。")
            case "restored": return L("安装失败，已重新启动原版本。")
            default: return L("原生应用更新")
            }
        case .checking: return L("正在检查更新…")
        case .current: return L("已是最新版本")
        case .available: return L("有可用更新")
        case .downloading: return L("正在下载更新…")
        case .verifying: return L("正在验证完整应用包…")
        case .ready: return L("验证通过，可以安装。")
        case .quitting: return L("等待退出确认…")
        case .cancelled: return L("已取消更新")
        case .failed(.unconfigured): return L("未配置原生更新源或公钥。")
        case .failed(.network): return L("无法连接更新源，请稍后重试。")
        case .failed(.incompatible): return L("版本、系统或平台不兼容。")
        case .failed(.invalid): return L("更新签名或应用包验证失败。")
        case .failed(.destination): return L("安装位置不可写。请将应用移到可写目录再试。")
        case .failed(.installer): return L("无法启动安装器，请稍后重试。")
        }
    }
}
