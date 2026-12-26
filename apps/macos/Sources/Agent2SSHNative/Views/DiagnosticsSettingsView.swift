import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings → 诊断 (PM23 A + E).
///
/// Read-only diagnostics plus safe local actions: log tail refresh/export and
/// confirmed clear, system report copy/export, opening the web console without
/// any token in its URL, and daemon rediscovery / explicit local start. There
/// is deliberately no stop or restart control for the shared daemon.
struct DiagnosticsSettingsView: View {
    let workspace: Workspace
    @State private var notificationsOn = false
    @State private var reportText = ""
    @State private var reportMessage: String?
    @State private var consoleMessage: String?

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    private var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    }

    private var needsManagementUpdate: Bool {
        workspace.available && ![
            workspace.canWriteHosts, workspace.canImportHosts, workspace.canCheckFingerprint,
            workspace.canManageKeys, workspace.canCachePassphrase, workspace.canWriteGroups,
            workspace.canWriteProxies, workspace.canDeleteKeys, workspace.canImportTrust,
            workspace.canForgetSystemTrust, workspace.credentials.supported,
            workspace.credentials.canChangePassword,
        ].allSatisfy { $0 }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                NativeRecoverySection(workspace: workspace)
                NativeFaultDiagnosticsSection(recovery: workspace.recovery)
                versionSection
                RemoteDaemonPanelEntry(workspace: workspace)
                notificationSection
                consoleSection
                logSection
                reportSection
                LocalTelemetrySection(model: workspace.recovery.telemetry)
                DiagnosticsBundleSection(workspace: workspace, appVersion: appVersion, appBuild: appBuild)
            }
            .padding(16)
        }
        .background(.background)
        .task {
            await workspace.diagnostics.loadLog()
            generateReport()
        }
        .task(id: workspace.hostRevision) {
            await workspace.diagnostics.loadLog()
            generateReport()
        }
        .confirmationDialog(
            L("清空 app.log？"),
            isPresented: Binding(
                get: { workspace.diagnostics.pendingClear != nil },
                set: { if !$0 { workspace.diagnostics.cancelPendingClear() } }),
            presenting: workspace.diagnostics.pendingClear
        ) { plan in
            Button(L("清空日志"), role: .destructive) {
                Task { await workspace.diagnostics.confirmClearLog() }
            }
            .accessibilityIdentifier("diag-log-clear-confirm")
            Button(L("取消"), role: .cancel) { workspace.diagnostics.cancelPendingClear() }
                .accessibilityIdentifier("diag-log-clear-cancel")
        } message: { plan in
            Text(L("将清空 \(plan.path)。\n\n当前内容不可恢复（daemon 之后写入的新日志仍会追加保存）。"))
        }
    }

    // MARK: Version & lifecycle

    private var versionSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                infoRow(L("应用版本"), L("\(appVersion)（构建 \(appBuild)）"), identifier: "diag-app-version")
                infoRow(L("daemon 版本"), workspace.daemonVersion ?? (workspace.available ? L("未知") : L("未连接")),
                        identifier: "diag-daemon-version")
                infoRow(L("服务地址"), workspace.daemonAddress, identifier: "diag-daemon-address")
                infoRow("daemon PID", workspace.daemonPID.map(String.init) ?? "—", identifier: "diag-daemon-pid")
                infoRow(L("配置目录"),
                        workspace.daemonConfigDir ?? (try? DaemonSettings())?.directory.path ?? "—",
                        identifier: "diag-config-dir")
                infoRow(L("连接状态"), workspace.available ? L("已连接") : L("未连接 / 离线"),
                        identifier: "diag-connection-state")
                infoRow(L("事件流"), workspace.eventStreamOnline ? L("在线") : L("离线"),
                        identifier: "diag-stream-state")
                infoRow(L("状态说明"), workspace.status, identifier: "diag-status")
                if let syncedAt = workspace.syncedAt {
                    infoRow(L("最近同步"), syncedAt.formatted(date: .omitted, time: .standard),
                            identifier: "diag-synced-at")
                }
                if !workspace.available || !workspace.eventStreamOnline {
                    Label(L("事件流离线或 daemon 未连接：界面数据可能已过期。可点「重新发现」重试或等待自动重连；若写入显示「结果待确认」，请先刷新对应列表核对，客户端不会自动重发。"),
                          systemImage: "wifi.exclamationmark")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("diag-offline-guidance")
                }
                if needsManagementUpdate {
                    Label(L("使用缺少的管理功能前，请手动更新 daemon。重启 daemon 会中断活动终端、保持连接和转发，待审批请求也需先处理。"),
                          systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("daemon-upgrade-guidance")
                }
                Divider()
                HStack(spacing: 8) {
                    Button(L("重新发现")) { Task { await workspace.rediscoverDaemon() } }
                        .disabled(workspace.lifecycleBusy)
                        .help(L("重新查找本地运行中的 daemon（不会自动启动服务）"))
                        .accessibilityIdentifier("daemon-rediscover")
                    Button(L("启动本地服务")) { Task { await workspace.startLocalDaemon() } }
                        .disabled(workspace.lifecycleBusy || workspace.available)
                        .help(workspace.available
                              ? L("本地 daemon 已在线，无需启动")
                              : L("通过 daemon CLI 启动本地服务（需要时）"))
                        .accessibilityIdentifier("daemon-start-local")
                    if workspace.lifecycleBusy {
                        ProgressView().controlSize(.small)
                            .accessibilityIdentifier("daemon-lifecycle-busy")
                    }
                    Spacer()
                }
                if let notice = workspace.lifecycleNotice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("daemon-lifecycle-notice")
                }
                if let error = workspace.lifecycleError {
                    Text(error).font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("daemon-lifecycle-error")
                }
                Text(L("本应用不提供停止或重启共享 daemon 的按钮：daemon 由 CLI/桌面端与其他客户端共同使用，停止它会中断他人的活动终端、转发与待审批请求。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("daemon-lifecycle-note")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func infoRow(_ label: String, _ value: String, identifier: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            Text(value).font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
        }
    }

    // MARK: Notifications (existing switch kept here)

    private var notificationSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(L("用 macOS 通知提示新的审批与异常"), isOn: $notificationsOn)
                    .accessibilityIdentifier("settings-notifications-toggle")
                    .onChange(of: notificationsOn) { _, on in
                        guard on != workspace.notifier.enabled else { return }
                        Task {
                            await workspace.notifier.setEnabled(on)
                            notificationsOn = workspace.notifier.enabled
                        }
                    }
                    .onAppear { notificationsOn = workspace.notifier.enabled }
                if let reason = workspace.notifier.refusalReason {
                    Text(reason)
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings-notifications-refusal")
                } else {
                    Text(L("通知只提示「有新的审批」或「出现异常」，正文不含命令或凭据，也没有批准、拒绝或执行按钮。点按只会打开对应页面，不会做出任何决定。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !workspace.notifier.isAttached {
                    Text(L("当前会话没有可用的通知中心，无法投递系统通知；窗口内的待办与异常提示不受影响。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings-notifications-unavailable")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Web console

    private var consoleSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Label(L("Web 控制台"), systemImage: "globe").font(.callout.weight(.medium))
                if let address = workspace.consoleAddress {
                    Text(address)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("diag-console-url")
                } else {
                    Text(L("无法生成控制台地址：daemon 地址配置无效。"))
                        .font(.caption).foregroundStyle(.red)
                        .accessibilityIdentifier("diag-console-invalid")
                }
                Text(L("控制台地址使用当前实际 daemon 地址（/console），不包含访问令牌。客户端不会把 daemon token 显示、写入日志或复制到地址中。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L("打开 Web 控制台")) { openConsole() }
                        .disabled(workspace.consoleURL == nil)
                        .accessibilityIdentifier("diag-console-open")
                    Button(L("复制控制台地址")) { copyConsoleAddress() }
                        .disabled(workspace.consoleAddress == nil)
                        .accessibilityIdentifier("diag-console-copy")
                    Spacer()
                }
                if let consoleMessage {
                    Text(consoleMessage).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("diag-console-message")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func openConsole() {
        guard let url = workspace.consoleURL else {
            consoleMessage = L("无法打开 Web 控制台：daemon 地址无效。")
            return
        }
        if NSWorkspace.shared.open(url) {
            consoleMessage = L("已打开 Web 控制台：\(url.absoluteString)")
        } else {
            consoleMessage = L("无法打开 Web 控制台：\(url.absoluteString)")
        }
    }

    private func copyConsoleAddress() {
        guard let address = workspace.consoleAddress else {
            consoleMessage = L("无法复制控制台地址：daemon 地址无效。")
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(address, forType: .string) {
            consoleMessage = L("已复制控制台地址（不含 token）：\(address)")
        } else {
            consoleMessage = L("复制控制台地址失败：无法写入剪贴板。")
        }
    }

    // MARK: Log

    private var logSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Label(L("daemon 日志（app.log）"), systemImage: "doc.text").font(.callout.weight(.medium))
                Text(workspace.diagnostics.logURL.path)
                    .font(.caption2).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("diag-log-path")
                HStack(spacing: 8) {
                    Button {
                        Task { await workspace.diagnostics.loadLog() }
                    } label: {
                        Label(L("刷新"), systemImage: "arrow.clockwise")
                    }
                    .disabled(workspace.diagnostics.logLoading)
                    .accessibilityIdentifier("diag-log-refresh")
                    Button(L("导出日志…")) { exportLog() }
                        .disabled(workspace.diagnostics.logTail.isEmpty)
                        .accessibilityIdentifier("diag-log-export")
                    Button(L("清空日志…"), role: .destructive) { workspace.diagnostics.beginClearLog() }
                        .disabled(!workspace.diagnostics.logExists || workspace.diagnostics.logClearing)
                        .accessibilityIdentifier("diag-log-clear")
                    if workspace.diagnostics.logLoading || workspace.diagnostics.logClearing {
                        ProgressView().controlSize(.small)
                            .accessibilityIdentifier("diag-log-loading")
                    }
                    Spacer()
                }
                if workspace.diagnostics.logExists {
                    Text(L("文件大小 \(P3Bytes.human(Int64(workspace.diagnostics.logBytes)))（\(workspace.diagnostics.logBytes) 字节）")
                         + (workspace.diagnostics.logTruncated ? L(" · 仅显示脱敏后的最后 \(DiagnosticsLog.maxTailLines) 行") : ""))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("diag-log-size")
                }
                if let error = workspace.diagnostics.logError {
                    Text(error).font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("diag-log-error")
                }
                if let notice = workspace.diagnostics.logNotice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("diag-log-notice")
                }
                if workspace.diagnostics.logTail.isEmpty {
                    Text(workspace.diagnostics.logExists ? L("app.log 为空。") : L("配置目录下还没有 app.log。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("diag-log-empty")
                } else {
                    ScrollView {
                        Text(workspace.diagnostics.logTail)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                    }
                    .frame(height: 180)
                    .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityIdentifier("diag-log-tail")
                }
                Text(L("日志尾部与导出内容已对常见密钥模式（Bearer、token/password/secret 赋值、URL 凭据）做脱敏；清除前会再次确认。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func exportLog() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "agent2ssh-app.log.txt"
        panel.message = L("保存脱敏后的 app.log 尾部")
        guard panel.runModal() == .OK, let url = panel.url else {
            workspace.diagnostics.noteExportResult(url: nil, written: false)
            return
        }
        do {
            try workspace.diagnostics.exportLog(to: url)
        } catch {
            workspace.diagnostics.noteExportFailed(error.localizedDescription)
        }
    }

    // MARK: System report

    private var reportSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Label(L("系统诊断报告"), systemImage: "list.bullet.rectangle").font(.callout.weight(.medium))
                Text(L("报告包含应用版本、daemon 版本/PID/地址/配置目录、连接与事件流状态、主机数量与日志大小；不包含 daemon token、密码、私钥或终端内容。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L("生成诊断报告")) { generateReport() }
                        .accessibilityIdentifier("diag-report-generate")
                    Button(L("复制报告")) { copyReport() }
                        .disabled(reportText.isEmpty)
                        .accessibilityIdentifier("diag-report-copy")
                    Button(L("导出报告…")) { exportReport() }
                        .disabled(reportText.isEmpty)
                        .accessibilityIdentifier("diag-report-export")
                    Spacer()
                }
                if let reportMessage {
                    Text(reportMessage).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("diag-report-message")
                }
                if !reportText.isEmpty {
                    ScrollView {
                        Text(reportText)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                    }
                    .frame(height: 170)
                    .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityIdentifier("diag-report-text")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func generateReport() {
        let input = DiagnosticsReport.Input(
            appVersion: appVersion, appBuild: appBuild,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            daemonVersion: workspace.daemonVersion, daemonPID: workspace.daemonPID,
            daemonAddress: workspace.daemonAddress, daemonConfigDir: workspace.daemonConfigDir,
            available: workspace.available, eventStreamOnline: workspace.eventStreamOnline,
            status: workspace.status, hostsLoaded: workspace.hostsLoaded,
            hostsReadError: workspace.hostsReadError, hostCount: workspace.hosts.count,
            pendingApprovals: workspace.approvals.count,
            logPath: workspace.diagnostics.logURL.path,
            logBytes: workspace.diagnostics.logBytes)
        reportText = DiagnosticsReport.build(input)
    }

    private func copyReport() {
        guard !reportText.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(reportText, forType: .string) {
            reportMessage = L("已复制诊断报告（不包含凭据与终端内容）。")
        } else {
            reportMessage = L("复制诊断报告失败：无法写入剪贴板。")
        }
    }

    private func exportReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "agent2ssh-diagnostics.txt"
        panel.message = L("保存系统诊断报告")
        guard panel.runModal() == .OK, let url = panel.url else {
            reportMessage = L("已取消导出诊断报告。")
            return
        }
        do {
            try reportText.write(to: url, atomically: true, encoding: .utf8)
            reportMessage = L("已导出诊断报告到 \(url.path)。")
        } catch {
            reportMessage = L("导出诊断报告失败：\(error.localizedDescription)")
        }
    }
}
