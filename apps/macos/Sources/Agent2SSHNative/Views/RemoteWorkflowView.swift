import SwiftUI

struct RemoteWorkflowPicker: View {
    let local: Workspace
    @State private var presented = false

    private var workflow: RemoteWorkflowStore { local.remoteWorkflow }

    var body: some View {
        HStack(spacing: 10) {
            if let alias = workflow.active?.remoteServiceName {
                Label(L("远程服务 · \(alias)"), systemImage: "server.rack")
                    .accessibilityIdentifier("remote-workflow-service")
            } else {
                Label(L("本地服务"), systemImage: "desktopcomputer")
                    .accessibilityIdentifier("remote-workflow-service")
            }
            Button(L("切换服务…")) {
                presented.toggle()
                if presented { Task { await workflow.refreshRegistry() } }
            }
            .accessibilityIdentifier("remote-workflow-picker")
            .popover(isPresented: $presented, arrowEdge: .bottom) {
                serviceList
            }
            if workflow.active != nil {
                Button(L("返回本机")) {
                    workflow.returnToLocal(local, confirmLeaving: confirmLeaving)
                }
                .disabled(workflow.busy)
                .accessibilityIdentifier("remote-workflow-local")
            }
            if let error = workflow.error {
                Text(error).foregroundStyle(.orange)
                    .lineLimit(2)
                    .accessibilityIdentifier("remote-workflow-error")
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(NativeAppColors.chrome)
    }

    private var serviceList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("远程服务")).font(.headline)
                Spacer()
                if workflow.busy { ProgressView().controlSize(.small) }
                Button(L("刷新服务"), systemImage: "arrow.clockwise") {
                    Task { await workflow.refreshRegistry() }
                }
                .disabled(workflow.busy)
                .accessibilityIdentifier("remote-workflow-refresh")
            }
            if let entries = workflow.registry?.entries {
                if entries.isEmpty {
                    Text(L("remotes.toml 中没有配置远程服务。")).foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    Button {
                        Task {
                            await workflow.select(entry, from: local, confirmLeaving: confirmLeaving)
                            if workflow.error == nil { presented = false }
                        }
                    } label: {
                        HStack {
                            Text(entry.alias)
                            Spacer(minLength: 12)
                            Text(entry.origin ?? "").foregroundStyle(.secondary)
                        }
                    }
                    .disabled(workflow.busy)
                    .accessibilityIdentifier("remote-workflow-select-\(entry.alias)")
                }
            }
            if let error = workflow.error {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(minWidth: 330)
    }

    private func confirmLeaving(_ workspace: Workspace) -> Bool {
        TerminalClosePrompt.confirm(workspace, quitting: false, closeLabel: L("切换服务"))
    }
}

struct RemoteWorkflowView: View {
    let workspace: Workspace
    let workflow: RemoteWorkflowStore
    @Bindable var layout: LayoutPreferences
    @State private var tasksShown = false
    @State private var hostQuery = ""
    @FocusState private var searching: Bool

    private var shownHosts: [Host] {
        let query = hostQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? workspace.hosts : workspace.hosts.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.address.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            HStack(spacing: 0) {
                hosts
                Divider()
                ZStack {
                    terminal
                        .opacity(tasksShown ? 0 : 1)
                        .allowsHitTesting(!tasksShown)
                        .accessibilityHidden(tasksShown)
                    if tasksShown {
                        SharedTasksView(workspace: workspace)
                            .accessibilityIdentifier("remote-workflow-task-list")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let notice = workspace.actionError ?? workspace.actionNotice {
                Divider()
                Text(notice).padding(6)
            }
        }
        .background(NativeAppColors.canvas)
        .onChange(of: tasksShown) { _, shown in
            workspace.tabs.displayed = !shown
            if !shown { workspace.terminal?.focus() }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await workflow.refreshActive()
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button(L("终端"), systemImage: "terminal") { tasksShown = false }
                .accessibilityIdentifier("remote-workflow-terminal")
            Button(L("文件"), systemImage: "folder") {
                tasksShown = false
                layout.set(.files, shown: !layout.visible(.files))
            }
            .disabled(!workspace.supportsTerminalFiles || workspace.terminal == nil)
            .accessibilityIdentifier("remote-workflow-files")
            Button(L("执行命令…"), systemImage: "play.rectangle") {
                workspace.execution.launch(host: workspace.selected ?? workspace.hosts.first?.name)
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!workspace.available || workspace.hosts.isEmpty)
            .accessibilityIdentifier("remote-workflow-execution")
            Button(L("后台执行"), systemImage: "list.bullet.rectangle") { tasksShown = true }
                .disabled(!workspace.hasSharedCapability("exec.tasks"))
                .accessibilityIdentifier("remote-workflow-tasks")
            Spacer()
            Button(L("刷新"), systemImage: "arrow.clockwise") {
                Task { await workflow.refreshActive() }
            }
            .disabled(workflow.busy || workflow.needsReselection)
            .accessibilityIdentifier("remote-workflow-refresh-current")
        }
        .padding(8)
        .background(NativeAppColors.chrome)
    }

    private var hosts: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(L("搜索主机"), text: $hostQuery)
                .focused($searching)
                .padding(6)
                .accessibilityIdentifier("remote-workflow-host-search")
            List(shownHosts) { host in
                Button {
                    workspace.selected = host.name
                    if workspace.remoteAllowsTerminal {
                        tasksShown = false
                        workspace.openTerminal(for: host.name)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(host.name)
                            .fontWeight(workspace.selected == host.name ? .semibold : .regular)
                        Text(host.address).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!workspace.available)
                .accessibilityIdentifier("remote-workflow-host-\(host.name)")
            }
            if !workspace.remoteAllowsTerminal {
                Text(L("此服务的命令范围允许受控执行。交互终端需要允许交互的登记及令牌。"))
                    .font(.caption).foregroundStyle(.secondary).padding(6)
            }
        }
        .frame(width: 205)
    }

    @ViewBuilder private var terminal: some View {
        if workspace.tabs.currentTab != nil {
            TerminalPage(workspace: workspace, layout: layout, action: .constant(nil),
                         open: { workspace.openTerminal(for: $0, newTab: $1) },
                         search: { searching = true },
                         newTab: {
                if workspace.terminal?.recoveryIntent != nil {
                    searching = true
                } else if let host = workspace.terminal?.host ?? workspace.selected {
                    workspace.openTerminal(for: host, newTab: true)
                }
            })
            .modifier(FileDraftRecoveryPresentation(store: workspace.remoteEditors))
        } else {
            ContentUnavailableView(L("请选择远程主机"), systemImage: "terminal")
        }
    }
}
