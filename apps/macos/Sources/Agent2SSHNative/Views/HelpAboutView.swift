import AppKit
import SwiftUI

/// Settings → 关于与帮助 (PM23 B).
struct HelpAboutView: View {
    let workspace: Workspace
    @State private var documentMessage: String?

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
            VStack(alignment: .leading, spacing: 6) {
                Label(L("首次使用清单"), systemImage: "checklist").font(.callout.weight(.medium))
                checklistRow(L("在主机栏新增一台主机，或导入 ~/.ssh/config / Netcatty 备份"), done: !workspace.hosts.isEmpty)
                checklistRow(L("在「设置 → SSH 密钥」生成或管理受管密钥，按需引用到主机"), done: workspace.canManageKeys)
                checklistRow(L("双击主机打开终端；⌘T 新标签页，⌘D / ⌘⇧D 分屏"), done: workspace.tabs.tabs.isEmpty == false)
                checklistRow(L("在审批侧栏逐条决定 Agent 请求；⌥⌘A 打开审批"), done: workspace.approvals.isEmpty)
                Text(L("空主机时主机栏也会显示这份引导；它只在主机列表成功读取且为空时出现。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("help-checklist-note")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("help-checklist")
        }
    }

    private func checklistRow(_ text: String, done: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.green : Color.secondary)
                .font(.caption)
            Text(text).font(.caption).fixedSize(horizontal: false, vertical: true)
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
                HStack(spacing: 8) {
                    Button(L("打开项目文档（GitHub）")) {
                        openURL("https://github.com/lengyuqu/agent2ssh#readme")
                    }
                    .accessibilityIdentifier("help-open-docs")
                    Button(L("中文 README")) {
                        openURL("https://github.com/lengyuqu/agent2ssh/blob/main/README-zh_CN.md")
                    }
                    .accessibilityIdentifier("help-open-readme-zh")
                    Spacer()
                }
                Text(L("完整说明见仓库 README、docs/architecture.md 与 docs/api.yaml；界面内各设置页也带有对应契约说明。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let documentMessage {
                    Text(documentMessage).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("help-document-message")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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
