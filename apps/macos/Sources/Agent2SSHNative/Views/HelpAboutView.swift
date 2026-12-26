import AppKit
import SwiftUI

/// Settings → 关于与帮助 (PM23 B).
struct HelpAboutView: View {
    @Environment(\.openWindow) private var openWindow
    let workspace: Workspace
    @State private var documentMessage: String?
    @State private var copyMessage: String?

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    private var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    }

    private var comparison: (title: String, message: String, differs: Bool) {
        DiagnosticsReport.versionComparison(app: appVersion, daemon: workspace.daemonVersion)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                versionSection
                NativeUpdateView()
                checklistSection
                shortcutsSection
                documentsSection
                examplesSection
                securitySection
            }
            .padding(16)
        }
        .background(.background)
    }

    private var versionSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "terminal.square")
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Agent2SSH Native").font(.headline)
                        Text(L("macOS 原生客户端 · 通过共享本地 daemon 使用同一套主机、终端、审批与审计"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                infoRow(L("应用版本"), L("\(appVersion)（构建 \(appBuild)）"), identifier: "help-app-version")
                infoRow(L("daemon 版本"), workspace.daemonVersion ?? L("未连接 / 未知"), identifier: "help-daemon-version")
                Label(comparison.message, systemImage: comparison.differs ? "exclamationmark.triangle.fill" : "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(comparison.differs ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("help-version-comparison")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func infoRow(_ label: String, _ value: String, identifier: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            Text(value).font(.caption).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
        }
    }

    private var checklistSection: some View {
        GroupBox {
            HStack {
                Label(L("首次使用向导"), systemImage: "map")
                    .font(.callout.weight(.medium))
                Spacer()
                Button(L("打开向导…")) { openWindow(id: FirstRunWizard.windowID) }
                    .accessibilityIdentifier("help-open-wizard")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("help-checklist")
        }
    }

    private var shortcutsSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 5) {
                Label(L("常用功能与命令"), systemImage: "keyboard").font(.callout.weight(.medium))
                shortcut("⌘F", L("搜索主机（别名、地址、标签、分组）"))
                shortcut("⌘T", L("为当前主机新开独立终端标签页"))
                shortcut("⌘D / ⌘⇧D", L("向右 / 向下分屏"))
                shortcut("⌘⇧F", L("打开 / 收起终端文件面板"))
                shortcut("⌥⌘A", L("显示 / 收起审批侧栏"))
                shortcut("⌥⌘L", L("打开布局与工具栏（标准 / 紧凑 / 专注）"))
                shortcut("⌘,", L("打开设置"))
                shortcut("⌘⇧P", L("打开全局命令面板（页面、主机、审批、片段与 MCP 工具名）"))
                shortcut("⌘⌥P", L("打开 Playbooks 窗口"))
                Text(L("工具菜单还提供执行命令、新建隧道与广播到已连接终端等入口；菜单中的「全局命令面板…」与 ⌘⇧P 等价。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("help-shortcuts")
        }
    }

    private func shortcut(_ keys: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(keys)
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .frame(width: 86, alignment: .leading)
            Text(detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var documentsSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Label(L("文档入口"), systemImage: "book").font(.callout.weight(.medium))
                ForEach(HelpCatalog.topics) { topic in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Label(topic.title, systemImage: topic.icon)
                            .frame(width: 134, alignment: .leading)
                        ForEach(topic.documents) { document in
                            Button(document.title) { openURL(document.address) }
                                .buttonStyle(.link)
                        }
                    }
                }
                if let documentMessage {
                    Text(documentMessage).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("help-document-message")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var examplesSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(L("CLI 示例"), systemImage: "terminal").font(.callout.weight(.medium))
                Text(L("使用前请将 example-host 和 example-remote 替换为自己的别名。"))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(HelpCatalog.examples) { example in
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(example.action).font(.caption)
                            Text(verbatim: example.command)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button(L("复制命令")) { copy(example) }
                            .accessibilityIdentifier("help-copy-\(example.id)")
                    }
                }
                if let copyMessage {
                    Text(copyMessage).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("help-copy-status")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copy(_ example: HelpCatalog.Example) {
        let copied = example.copy(to: .general)
        copyMessage = copied ? L("命令已复制。") : L("无法复制命令。")
    }

    private func openURL(_ string: String) {
        guard let url = URL(string: string) else { return }
        if NSWorkspace.shared.open(url) {
            documentMessage = L("已在默认浏览器打开：\(string)")
        } else {
            documentMessage = L("无法打开链接：\(string)")
        }
    }

    private var securitySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 5) {
                Label(L("安全说明"), systemImage: "lock.shield").font(.callout.weight(.medium))
                securityRow(L("Agent 请求的审批必须由你逐条决定；本应用不会自动批准，也没有「全部批准」入口。"))
                securityRow(L("凭据库由 daemon 加密保存；锁定或不可用时不会把密码写入磁盘。复制脱敏失败时不会把终端原文写入剪贴板。"))
                securityRow(L("审计脱敏规则与复制脱敏规则是两套独立规则：前者保护审计/日志，后者保护终端复制。"))
                securityRow(L("终端录制可能包含敏感输出，默认关闭；录制接口需要不受限的管理员令牌，且不参与 WebDAV 同步。"))
                securityRow(L("共享 daemon 不提供停止/重启按钮；请使用 CLI 或现有桌面端管理其生命周期，以免中断他人的会话与审批。"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("help-security")
        }
    }

    private func securityRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Text("·").font(.caption).foregroundStyle(.secondary)
            Text(text).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
