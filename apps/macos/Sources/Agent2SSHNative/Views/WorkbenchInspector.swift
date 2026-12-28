import SwiftUI

enum WorkbenchInspectorSection: Equatable {
    case approvals, tasks
}

struct WorkbenchInspector: View {
    let workspace: Workspace
    let layout: LayoutPreferences
    @Binding var section: WorkbenchInspectorSection
    let openAudit: (String, String?) -> Void
    let close: () -> Void
    let openJobs: () -> Void
    let localNavigation: AnyView

    private var showApprovals: Bool { section == .approvals }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack {
                // Preserve the approval panel's sheets and frozen plans across
                // tab changes. Hidden controls cannot receive input.
                ApprovalPanel(workspace: workspace, layout: layout, openAudit: openAudit,
                              localNavigation: localNavigation, embeddedInInspector: true,
                              inspectorTabVisible: showApprovals)
                    .opacity(showApprovals ? 1 : 0)
                    .allowsHitTesting(showApprovals)
                    .accessibilityHidden(!showApprovals)
                if !showApprovals { tasks }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workbench-inspector")
    }

    private var header: some View {
        HStack(spacing: 6) {
            tab(.approvals, title: L("审批"), symbol: "checkmark.shield",
                id: "workbench-inspector-approvals")
            Text(workspace.approvals.count.formatted())
                .font(.caption.monospacedDigit())
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(.quaternary, in: Capsule())
                .accessibilityLabel(L("待审批数量"))
                .accessibilityValue(workspace.approvals.count.formatted())
                .accessibilityIdentifier("approval-count")
            tab(.tasks, title: L("任务"), symbol: "list.bullet",
                id: "workbench-inspector-tasks")
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: "xmark").frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .help(L("关闭检查器"))
            .accessibilityLabel(L("关闭检查器"))
            .accessibilityIdentifier("workbench-inspector-close")
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }

    private func tab(_ target: WorkbenchInspectorSection, title: String, symbol: String, id: String) -> some View {
        Button { section = target } label: {
            Label(title, systemImage: symbol)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 5)
                .background(section == target ? Color.accentColor.opacity(0.16) : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(section == target ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private var taskCapability: String { SharedJobsSection.exec.capability }

    private var canReadTasks: Bool {
        workspace.isPresentedService && workspace.hostRevision != nil && workspace.supportsShared(taskCapability)
    }

    private var tasks: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label(workspace.remoteServiceName ?? L("本机"), systemImage: "server.rack")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(workspace.remoteServiceName ?? L("本机"))
                    .accessibilityIdentifier("workbench-inspector-task-service")
                Spacer(minLength: 0)
                Button(L("查看全部任务"), systemImage: "arrow.up.right.square") {
                    guard canReadTasks else { return }
                    openJobs()
                }
                .buttonStyle(.borderless).font(.caption)
                .disabled(!canReadTasks)
                .accessibilityIdentifier("workbench-inspector-open-jobs")
            }
            if !workspace.isPresentedService || !workspace.available || workspace.hostRevision == nil {
                Label(workspace.remoteServiceName == nil ? L("本地 daemon 离线或尚未就绪")
                      : L("当前远程服务离线或尚未就绪。"), systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("workbench-inspector-tasks-unavailable")
            } else if !workspace.hasSharedCapability(taskCapability) {
                Label(L("当前服务不支持后台任务。"), systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("workbench-inspector-tasks-unsupported")
            } else {
                let scope = SharedTaskServiceScope(workspace)
                InspectorSharedTasks(workspace: workspace, scope: scope)
                    .id(scope)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The selection is an ID from the current server snapshot and can disappear
/// as the task registry prunes completed work.
struct InspectorTaskSelection {
    private(set) var rows: [SharedTask]?
    private(set) var selectedID: String?
    private(set) var selectionExpired = false

    var selected: SharedTask? { rows?.first { $0.id == selectedID } }

    mutating func update(_ rows: [SharedTask]) {
        self.rows = rows
        if selectedID != nil, selected == nil {
            selectedID = nil
            selectionExpired = true
        }
    }

    mutating func select(_ id: String?) {
        guard id == nil || rows?.contains(where: { $0.id == id }) == true else { return }
        selectedID = id
        selectionExpired = false
    }
}

private struct InspectorSharedTasks: View {
    let workspace: Workspace
    let scope: SharedTaskServiceScope
    @State private var selection = InspectorTaskSelection()
    @State private var readError: String?

    private var canRead: Bool {
        !Task.isCancelled && scope == SharedTaskServiceScope(workspace) &&
            workspace.isPresentedService && workspace.supportsShared(SharedJobsSection.exec.capability)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let readError {
                Label(readError, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("workbench-inspector-tasks-error")
            }
            if let row = selection.selected {
                Button(L("返回任务列表"), systemImage: "chevron.backward") { selection.select(nil) }
                    .buttonStyle(.borderless).font(.caption)
                    .accessibilityIdentifier("workbench-inspector-task-back")
                ScrollView {
                    SharedTaskDetail(workspace: workspace, row: row, readOnly: true)
                        .id(row.id)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workbench-inspector-task-detail")
            } else {
                if selection.selectionExpired {
                    Label(L("此任务已离开列表。"), systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("workbench-inspector-task-expired")
                }
                if let rows = selection.rows, !rows.isEmpty {
                    taskList(rows)
                } else if readError == nil, selection.rows == nil {
                    ProgressView(L("正在读取后台任务…"))
                        .controlSize(.small)
                        .accessibilityIdentifier("workbench-inspector-tasks-loading")
                } else if readError == nil {
                    Text(L("暂无后台执行任务"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("workbench-inspector-tasks-empty")
                }
            }
        }
        .task { await poll() }
    }

    private func taskList(_ rows: [SharedTask]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(rows) { row in
                    Button { selection.select(row.id) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(row.host).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(row.statusTitle).foregroundStyle(row.outcomeUnknown ? .orange : .secondary)
                                Image(systemName: "chevron.forward").foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            Text(row.command).font(.caption.monospaced()).lineLimit(1)
                        }
                        .font(.caption)
                        .padding(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quinary, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("workbench-inspector-task-" + row.id)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workbench-inspector-task-list")
    }

    private func poll() async {
        while canRead {
            do {
                let list = try await workspace.sharedGet(SharedTaskList.self, "/tasks",
                    capability: SharedJobsSection.exec.capability, revision: scope.revision)
                guard canRead else { return }
                selection.update(list.tasks)
                readError = nil
            } catch {
                guard canRead else { return }
                readError = error.localizedDescription
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
