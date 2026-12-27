import SwiftUI

struct RemoteManagementView: View {
    let workspace: Workspace
    let openAudit: () -> Void
    @State private var page: Page = .hosts
    @State private var hostAction: HostAction?
    @State private var importKind: ImportKind?
    @State private var batch: Batch?
    @State private var selected: Set<String> = []
    @State private var query = ""
    @State private var gateMenu = false
    @State private var showingKeys = false
    @State private var netcattyTarget: RemoteServiceManagementTarget?

    private enum Page: Hashable { case hosts, groups, proxies, environments, containers, settings, review }
    private struct Batch: Identifiable {
        let id = UUID()
        let plan: HostBatchPlan
        let revision: UUID?
    }

    private var shownHosts: [Host] { workspace.hosts.filter { $0.matches(query) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let service = workspace.remoteServiceName {
                    Text(L("管理远程服务 · \(service)")).font(.headline)
                }
                Spacer()
                if workspace.canMaintainAudit {
                    Button(L("审计管理"), systemImage: "archivebox", action: openAudit)
                        .accessibilityIdentifier("remote-management-audit")
                }
                if workspace.canManageKeys {
                    Button(L("受管 SSH 密钥"), systemImage: "key") { showingKeys = true }
                        .accessibilityIdentifier("remote-management-keys")
                }
                gateButton
            }
            .padding(12)
            Picker(L("管理"), selection: $page) {
                Text(L("主机")).tag(Page.hosts)
                if workspace.canWriteGroups { Text(L("分组")).tag(Page.groups) }
                if workspace.canWriteProxies { Text(L("代理")).tag(Page.proxies) }
                if workspace.remoteServiceManagementSupported {
                    Text(L("环境")).tag(Page.environments)
                    Text(L("容器")).tag(Page.containers)
                }
                Text(L("设置")).tag(Page.settings)
                if workspace.approvalPolicyTarget != nil { Text(L("审阅")).tag(Page.review) }
            }
            .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12)
            .accessibilityIdentifier("remote-management-section")
            Divider().padding(.top, 8)
            switch page {
            case .hosts:
                hostList
            case .groups:
                ConnectionSettingsView(workspace: workspace, isProxy: false, revision: workspace.hostRevision)
            case .proxies:
                ConnectionSettingsView(workspace: workspace, isProxy: true, revision: workspace.hostRevision)
            case .environments:
                RemoteServiceEnvironmentsView(workspace: workspace)
            case .containers:
                RemoteServiceContainersView(workspace: workspace)
            case .settings:
                RemoteServiceSettingsView(workspace: workspace)
            case .review:
                ApprovalReviewSettingsView(workspace: workspace)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-management-panel")
        .sheet(isPresented: $showingKeys) {
            ManagedKeysView(workspace: workspace)
                .frame(width: 620, height: 490)
        }
        .onChange(of: workspace.remoteApprovalRecoveryRequested, initial: true) { _, requested in
            if requested {
                page = .review
                workspace.remoteApprovalRecoveryRequested = false
            }
        }
        .sheet(isPresented: Binding(get: { netcattyTarget != nil }, set: { if !$0 { netcattyTarget = nil } })) {
            if let netcattyTarget { RemoteServiceNetcattyView(workspace: workspace, target: netcattyTarget) }
        }
        .sheet(item: $hostAction) { action in
            switch action {
            case .create: HostEditor(workspace: workspace, original: nil)
            case .edit(let host): HostEditor(workspace: workspace, original: host)
            case .delete(let host): HostDeleteSheet(workspace: workspace, host: host, revision: workspace.hostRevision)
            case .fingerprint(let host): HostFingerprintSheet(workspace: workspace, host: host, revision: workspace.hostRevision)
            case .importConfig, .importNetcatty: EmptyView()
            }
        }
        .sheet(item: $importKind) { kind in
            RemoteManagementImportSheet(workspace: workspace, kind: kind, revision: workspace.hostRevision)
        }
        .sheet(item: $batch) { batch in
            HostBatchDeleteSheet(workspace: workspace, plan: batch.plan, revision: batch.revision) {
                selected.removeAll()
                workspace.refreshHostsAfterBatch()
            }
        }
        .onChange(of: workspace.hosts.map(\.name)) { _, current in
            selected.formIntersection(Set(current))
        }
    }

    private var gateButton: some View {
        let paused = workspace.gate?.paused == true
        return Button(paused ? L("恢复执行") : L("暂停执行"),
                      systemImage: paused ? "play.circle" : "pause.circle") {
            gateMenu = true
        }
        .disabled(workspace.gate == nil || workspace.gateChanging || !workspace.available)
        .accessibilityIdentifier("remote-management-gate")
        .popover(isPresented: $gateMenu) {
            GateControlPopover(workspace: workspace, paused: paused, isPresented: $gateMenu)
        }
    }

    private var hostList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(L("搜索主机"), text: $query)
                    .accessibilityIdentifier("remote-management-search")
                Button(L("新增主机"), systemImage: "plus") { hostAction = .create }
                    .disabled(!workspace.canWriteHosts)
                    .accessibilityIdentifier("remote-management-new")
                Menu(L("导入…"), systemImage: "square.and.arrow.down") {
                    if workspace.canImportHosts {
                        Button(L("导入 SSH 配置")) { importKind = .config }
                            .accessibilityIdentifier("remote-management-import-config")
                    }
                    if workspace.canImportNetcatty {
                        Button(L("导入 Netcatty 备份")) { netcattyTarget = workspace.remoteServiceManagementTarget }
                            .accessibilityIdentifier("remote-service-netcatty-open")
                    }
                    if workspace.canImportTrust {
                        Button(L("导入应用信任")) { importKind = .knownHosts }
                            .accessibilityIdentifier("remote-management-import-trust")
                    }
                }
                .disabled(!workspace.canImportHosts && !workspace.canImportTrust && !workspace.canImportNetcatty)
                .accessibilityIdentifier("remote-management-import")
                Button(L("删除所选主机"), systemImage: "trash") {
                    batch = Batch(plan: workspace.planBatchDelete(selected: selected,
                                                                    visible: Set(shownHosts.map(\.name))),
                                  revision: workspace.hostRevision)
                }
                .disabled(selected.isEmpty || !workspace.canWriteHosts)
                .accessibilityIdentifier("remote-management-batch-delete")
            }
            Text(workspace.canEditCredentials
                 ? L("密钥和导入文件的路径属于所选服务。凭据不会回传到 Mac。")
                 : L("凭据和密钥管理需要新版服务、完整管理权限及 HTTPS 或本机回环地址。"))
                .font(.caption).foregroundStyle(.secondary)
            if !workspace.remoteServiceManagementSupported {
                Text(L("请在服务设备上管理环境、容器和 Netcatty 备份，或更新连接两端的 daemon。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            List(shownHosts) { host in
                HStack {
                    Toggle(isOn: Binding(get: { selected.contains(host.name) }, set: { active in
                        if active { selected.insert(host.name) } else { selected.remove(host.name) }
                    })) { Text(host.name) }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("remote-management-select-\(host.name)")
                    Text(host.address).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("编辑…")) { hostAction = .edit(host) }
                        .disabled(!workspace.canWriteHosts)
                        .accessibilityIdentifier("remote-management-edit-\(host.name)")
                    Button(L("主机指纹")) { hostAction = .fingerprint(host) }
                        .disabled(!workspace.canCheckFingerprint || !host.canUsePath)
                        .accessibilityIdentifier("remote-management-fingerprint-\(host.name)")
                    Button(L("删除…")) { hostAction = .delete(host) }
                        .disabled(!workspace.canWriteHosts)
                        .accessibilityIdentifier("remote-management-delete-\(host.name)")
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(12)
    }

    fileprivate enum ImportKind: String, Identifiable {
        case config, knownHosts

        var id: Self { self }
        var title: String {
            switch self {
            case .config: L("导入 SSH 配置")
            case .knownHosts: L("导入应用信任")
            }
        }
        var defaultPath: String {
            switch self {
            case .config: "~/.ssh/config"
            case .knownHosts: "~/.ssh/known_hosts"
            }
        }
    }
}

private struct RemoteManagementImportSheet: View {
    let workspace: Workspace
    let kind: RemoteManagementView.ImportKind
    let revision: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var busy = false
    @State private var finished = false
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind.title).font(.title2.bold())
            if let service = workspace.remoteServiceName {
                Text(L("文件由远程服务「\(service)」读取。填写该服务上的绝对路径，留空使用其 \(kind.defaultPath)。"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField(L("远程服务上的绝对路径"), text: $path)
                .disabled(busy || finished)
                .accessibilityIdentifier("remote-management-import-path")
            if let notice { HostOperationMessage(text: notice) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(finished ? L("完成") : L("取消"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("remote-management-import-cancel")
                if !finished {
                    Button(L("导入")) { submit() }
                        .disabled(busy || !workspace.available)
                        .accessibilityIdentifier("remote-management-import-confirm")
                }
            }
        }
        .padding(20).frame(width: 490).interactiveDismissDisabled(busy)
    }

    private func submit() {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = trimmed.isEmpty ? nil : trimmed
        busy = true
        Task {
            defer { busy = false }
            do {
                switch kind {
                case .config:
                    let hosts = try await workspace.importPeerHosts(path: source, revision: revision)
                    notice = hosts.isEmpty ? L("没有新别名。")
                        : L("新增 \(hosts.count) 台主机 · \(hosts.map(\.name).joined(separator: L("、")))")
                case .knownHosts:
                    let result = try await workspace.importPeerTrust(path: source, preview: false, revision: revision)
                    notice = L("新增 \(result.imported) 条，跳过 \(result.skipped) 条（含 \(result.conflicts) 条指纹冲突）。")
                }
                finished = true
            } catch {
                notice = error.localizedDescription
                finished = (error as? DaemonError)?.kind == .resultUnknown
            }
        }
    }
}
