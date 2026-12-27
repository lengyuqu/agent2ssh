import SwiftUI

enum RemotePaletteRegistryAction: Equatable {
    case list, diagnose, version

    @MainActor
    func isAvailable(in workspace: Workspace) -> Bool {
        workspace.remoteServiceName != nil && workspace.isPresentedService
            && (self == .list || workspace.available)
    }
}

enum RemotePaletteForm: Identifiable {
    case addHost(RemotePaletteScope)
    case removeHost(RemotePaletteHost, RemotePaletteScope)
    case connection(RemoteConnectionAction?, RemotePaletteHost, RemotePaletteScope)
    case addTunnel(RemotePaletteHost?, RemotePaletteScope)
    case tunnel(RemotePaletteRequest.TunnelAction, ForwardRule?, RemotePaletteScope)
    case snippet(RemotePaletteRequest.SnippetAction, Snippet?, RemotePaletteScope)
    case auditExport(RemotePaletteScope)
    case monitor(ServiceMonitorSection, RemotePaletteScope)
    case registry(RemotePaletteRegistryAction, RemotePaletteScope)

    var id: String {
        switch self {
        case .addHost: "host-add"
        case .removeHost: "host-remove"
        case .connection: "connection"
        case .addTunnel: "tunnel-add"
        case .tunnel: "tunnel"
        case .snippet: "snippet"
        case .auditExport: "audit-export"
        case .monitor: "monitor"
        case .registry: "registry"
        }
    }

    @MainActor @ViewBuilder
    func view(workspace: Workspace, layout: LayoutPreferences) -> some View {
        switch self {
        case .addHost(let scope):
            if scope.matches(workspace) {
                HostEditor(workspace: workspace, original: nil)
            }
        case .removeHost(let host, let scope):
            RemotePaletteHostRemoval(workspace: workspace, host: host, scope: scope)
        case .connection(let operation, let host, let scope):
            RemotePaletteConnectionForm(workspace: workspace, operation: operation, host: host, scope: scope)
        case .addTunnel(let host, let scope):
            if scope.matches(workspace), host?.matches(workspace) != false {
                RemotePaletteTunnelEditor(workspace: workspace, host: host?.alias)
            }
        case .tunnel(let operation, let rule, let scope):
            if scope.matches(workspace) {
                RemotePaletteFormFrame(id: "remote-mcp-tunnel-form") {
                    TunnelsView(workspace: workspace, layout: layout, paletteTarget: .init(
                        operation: operation, rule: rule, scope: scope))
                        .frame(minWidth: 680, minHeight: 440)
                }
            }
        case .snippet(let operation, let snippet, let scope):
            if scope.matches(workspace) {
                RemotePaletteFormFrame(id: "remote-mcp-snippet-form") {
                    SnippetsSettingsView(workspace: workspace, paletteAction: operation, paletteSnippet: snippet)
                }
            }
        case .auditExport(let scope):
            if scope.matches(workspace) {
                RemotePaletteFormFrame(id: "remote-mcp-audit-export-form") {
                    AuditView(workspace: workspace, layout: layout, exportOnly: true)
                        .frame(minWidth: 760, minHeight: 470)
                }
            }
        case .monitor(let section, let scope):
            if scope.matches(workspace), let service = workspace.remoteServiceName {
                RemotePaletteFormFrame(id: "remote-mcp-monitor-form") {
                    ServiceMonitorView(workspace: workspace, registered: .init(
                        section: section, service: .remote(service), scope: scope))
                }
            }
        case .registry(let action, let scope):
            if scope.matches(workspace) {
                RemotePaletteRegistryForm(workspace: workspace, action: action, scope: scope)
            }
        }
    }
}

private struct RemotePaletteFormFrame<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let id: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button(L("关闭")) { dismiss() }
                    .accessibilityIdentifier(id + "-close")
            }
            .padding(10)
            Divider()
            content()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }
}

private struct RemotePaletteTunnelEditor: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    let host: String?

    var body: some View {
        TunnelEditor(workspace: workspace, draft: TunnelEditorDraft(host: host ?? "")) { dismiss() }
    }
}

private struct RemotePaletteConnectionForm: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    let operation: RemoteConnectionAction?
    let host: RemotePaletteHost
    let scope: RemotePaletteScope
    @State private var pending: RemoteConnectionPlan?

    private var isCurrent: Bool { scope.matches(workspace) && host.matches(workspace) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(operation?.title ?? L("连接状态")).font(.headline)
            Text("\(scope.service ?? "") · \(host.alias)").textSelection(.enabled)
            if isCurrent {
                Text(workspace.remoteConnectionState.statuses[host.alias]?.title
                     ?? workspace.remoteConnectionState.summary ?? L("连接状态未知"))
                    .accessibilityIdentifier("remote-mcp-connection-state")
                if let feedback = workspace.remoteConnectionFeedback[host.alias] {
                    Text(feedback.message).accessibilityIdentifier("remote-mcp-connection-feedback")
                }
                if let pending {
                    RemoteConnectionConfirmation(plan: pending, cancel: { self.pending = nil }) {
                        guard isCurrent else { return }
                        workspace.submitRemoteConnection(pending)
                        self.pending = nil
                    }
                }
            } else {
                Text(L("导航来源已变化，请重新选择。")).foregroundStyle(.orange)
            }
            HStack {
                Button(L("刷新连接状态")) { workspace.refreshRemoteConnections() }
                    .disabled(!isCurrent)
                    .accessibilityIdentifier("remote-mcp-connection-refresh")
                Spacer()
                Button(L("关闭")) { dismiss() }
                if let operation, let profile = host.route?.host {
                    let plan = workspace.remoteConnectionPlan(operation, matching: profile)
                    Button(operation.title) {
                        guard isCurrent, let plan else { return }
                        if operation == .connect {
                            workspace.submitRemoteConnection(plan)
                        } else {
                            pending = plan
                        }
                    }
                    .disabled(!isCurrent || plan == nil || pending != nil)
                    .accessibilityIdentifier("remote-mcp-connection-action")
                }
            }
        }
        .padding(18)
        .frame(width: 460)
        .task { if isCurrent { workspace.refreshRemoteConnections() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-mcp-connection-form")
    }
}

private struct RemotePaletteHostRemoval: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    let host: RemotePaletteHost
    let scope: RemotePaletteScope
    @State private var confirm = false
    @State private var busy = false
    @State private var result: String?

    private var isCurrent: Bool {
        scope.matches(workspace) && RemotePaletteModel.availability(of: .host(.remove, host), in: workspace).isEnabled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("删除主机")).font(.headline)
            Text("\(scope.service ?? "") · \(host.alias)").textSelection(.enabled)
            if let result { Text(result).textSelection(.enabled) }
            HStack {
                Button(L("关闭")) { dismiss() }.disabled(busy)
                Spacer()
                Button(L("删除"), role: .destructive) { confirm = true }
                    .disabled(!isCurrent || busy || result != nil)
                    .accessibilityIdentifier("remote-mcp-host-remove")
            }
        }
        .padding(18)
        .frame(width: 460)
        .confirmationDialog(L("删除主机"), isPresented: $confirm) {
            Button(L("删除"), role: .destructive) {
                guard isCurrent, !busy, let profile = host.route?.host else { return }
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        try await workspace.deleteHost(profile, revision: scope.revision)
                        dismiss()
                    } catch {
                        result = error.localizedDescription
                    }
                }
            }
            .accessibilityIdentifier("remote-mcp-host-remove-confirm")
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text("\(scope.service ?? "") · \(host.alias)")
        }
        .interactiveDismissDisabled(busy)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-mcp-host-remove-form")
    }
}

private struct RemotePaletteRegistryForm: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    let action: RemotePaletteRegistryAction
    let scope: RemotePaletteScope
    @State private var services: [RemoteDaemonService] = []
    @State private var diagnostic: RemoteDaemonDiagnostic?
    @State private var version: RemoteDaemonService.Compatibility?
    @State private var error: String?
    @State private var busy = false

    private var title: String {
        switch action {
        case .list: L("远程服务")
        case .diagnose: L("诊断远程服务")
        case .version: L("检查 daemon 版本兼容性")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(action == .list ? L("刷新服务") : title) { Task { await read() } }
                    .disabled(busy || !scope.matches(workspace))
                    .accessibilityIdentifier("remote-mcp-registry-read")
                Button(L("关闭")) { dismiss() }
            }
            if action != .list { Text(scope.service ?? "").textSelection(.enabled) }
            if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(services) { service in
                        LabeledContent(service.isLocal ? L("本地服务") : service.alias,
                                       value: service.connected ? L("已连接") : L("不可达"))
                            .accessibilityIdentifier("remote-mcp-registry-service-\(service.alias)")
                    }
                    if let diagnostic {
                        Text(diagnostic.overallStatus.label).font(.headline)
                        ForEach(Array(diagnostic.checks.enumerated()), id: \.offset) { _, check in
                            LabeledContent(check.label ?? check.name, value: check.status.label)
                        }
                    }
                    if let version {
                        Text(version.decision).font(.headline)
                        Text(version.difference).textSelection(.enabled)
                        Text(version.nextStep).textSelection(.enabled)
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 620, height: 360)
        .task { if action == .list { await read() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-mcp-registry-form")
    }

    private func read() async {
        guard !busy, scope.matches(workspace) else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            guard let cli = RemoteDaemonCLI.bundled() else { throw RemoteDaemonIssue.missingHelper }
            if action != .list { try await workspace.verifyPaletteMonitorService(scope) }
            let catalog = try await cli.catalog()
            guard !Task.isCancelled, scope.matches(workspace) else { return }
            if action == .list {
                services = catalog.services
                return
            }
            guard let target = catalog.services.first(where: { !$0.isLocal && $0.alias == scope.service })
            else { throw RemoteDaemonIssue.targetChanged }
            if action == .diagnose {
                let result = try await cli.diagnostics(for: target, revision: catalog.revision)
                try await workspace.verifyPaletteMonitorService(scope)
                diagnostic = result
            } else {
                let result = try await cli.version(for: target, revision: catalog.revision)
                try await workspace.verifyPaletteMonitorService(scope)
                version = result
            }
        } catch {
            guard !Task.isCancelled, scope.matches(workspace) else { return }
            self.error = (error as? RemoteDaemonIssue)?.message ?? error.localizedDescription
        }
    }
}
