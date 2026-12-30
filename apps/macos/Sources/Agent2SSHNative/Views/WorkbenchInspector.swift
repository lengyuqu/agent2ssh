import SwiftUI

enum WorkbenchInspectorSection: Equatable {
    case approvals, tasks
}

struct WorkbenchInspector: View {
    let workspace: Workspace
    let layout: LayoutPreferences
    @Binding var section: WorkbenchInspectorSection
    let openAudit: (AuditPrefill) -> Void
    let close: () -> Void
    let openJobs: () -> Void
    let localNavigation: AnyView
    var locateJob: ((SharedTask, SharedTaskServiceScope) -> Void)? = nil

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

    private var density: LayoutDensity { layout.mode.density }

    private var header: some View {
        HStack(spacing: 6) {
            tab(.approvals, title: L("审批"), symbol: "checkmark.shield",
                id: "workbench-inspector-approvals", count: workspace.reviewPendingCount.formatted())
            tab(.tasks, title: L("任务"), symbol: "list.bullet",
                id: "workbench-inspector-tasks")
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(L("关闭检查器"))
            .accessibilityLabel(L("关闭检查器"))
            .accessibilityIdentifier("workbench-inspector-close")
        }
        .padding(.horizontal, 8)
        .frame(minHeight: density.stripHeight)
    }

    private func tab(_ target: WorkbenchInspectorSection, title: String, symbol: String,
                     id: String, count: String? = nil) -> some View {
        let selected = section == target
        let shape = RoundedRectangle(cornerRadius: 5)
        return HStack(spacing: 4) {
            Button { section = target } label: {
                ViewThatFits(in: .horizontal) {
                    Label(title, systemImage: symbol).fixedSize()
                    Text(title).fixedSize()
                    Image(systemName: symbol)
                }
                .frame(maxWidth: .infinity, minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(id)
            if let count {
                Text(count)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                    .accessibilityLabel(workspace.privilegePendingCount > 0 ? L("待审批或验证数量") : L("待审批数量"))
                    .accessibilityValue(count)
                    .accessibilityIdentifier("approval-count")
            }
        }
        .font(.callout.weight(selected ? .semibold : .regular))
        .padding(.horizontal, 6)
        .background(selected ? NativeAppColors.selected(fallback: .accentColor.opacity(0.14)) : .clear, in: shape)
        .overlay { shape.strokeBorder(selected ? NativeAppColors.accent.opacity(0.7) : NativeAppColors.line).allowsHitTesting(false) }
    }

    private var taskCapability: String { SharedJobsSection.exec.capability }

    private var canReadTasks: Bool {
        workspace.isPresentedService && workspace.hostRevision != nil && workspace.supportsShared(taskCapability)
    }

    private var tasks: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                let service = workspace.remoteServiceName ?? L("本机")
                Label {
                    WorkbenchPreviewText(value: service)
                } icon: {
                    Image(systemName: "server.rack").accessibilityHidden(true)
                }
                .font(.caption.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("workbench-inspector-task-service")
                Button {
                    guard canReadTasks else { return }
                    openJobs()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Label(L("查看全部任务"), systemImage: "arrow.up.right.square").fixedSize()
                        Image(systemName: "arrow.up.right.square")
                    }
                }
                .buttonStyle(.borderless).font(.caption)
                .disabled(!canReadTasks)
                .help(L("查看全部任务"))
                .accessibilityLabel(L("查看全部任务"))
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
                InspectorSharedTasks(workspace: workspace, scope: scope, openAudit: openAudit, locateJob: locateJob, density: density)
                    .id(scope)
            }
        }
        .padding(density == .compact ? 8 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Keep the original task identity while its status and output counts change.
struct InspectorTaskSelection {
    private(set) var rows: [SharedTask]?
    private(set) var selectionExpired = false
    private(set) var hasCurrentSnapshot = false
    private var selectedRow: SharedTask?
    private var snapshotScope: SharedTaskServiceScope?

    var selectedID: String? { selectedRow?.id }

    var selected: SharedTask? {
        guard let selectedRow, let current = snapshotTask(id: selectedRow.id), matches(current, selectedRow)
        else { return nil }
        return current
    }

    mutating func update(_ rows: [SharedTask], scope: SharedTaskServiceScope? = nil) {
        if snapshotScope != scope {
            if selectedID != nil { selectionExpired = true }
            selectedRow = nil
        }
        snapshotScope = scope
        self.rows = rows
        hasCurrentSnapshot = true
        if selectedID != nil, selected == nil {
            selectedRow = nil
            selectionExpired = true
        }
    }

    mutating func invalidateSnapshot() {
        hasCurrentSnapshot = false
    }

    mutating func select(_ id: String?) {
        if let id {
            guard let row = snapshotTask(id: id) else { return }
            selectedRow = row
        } else {
            selectedRow = nil
        }
        selectionExpired = false
    }

    func navigate(_ row: SharedTask, from scope: SharedTaskServiceScope, currentScope: SharedTaskServiceScope,
                  canRead: Bool, action: (SharedTask, SharedTaskServiceScope) -> Void) -> Bool {
        guard canRead, scope == currentScope, scope == snapshotScope, hasCurrentSnapshot,
              let current = selected, matches(current, row) else { return false }
        action(current, scope)
        return true
    }

    private func snapshotTask(id: String) -> SharedTask? {
        guard !id.isEmpty, let matchingRows = rows?.filter({ $0.id == id }), matchingRows.count == 1 else { return nil }
        return matchingRows.first
    }

    private func matches(_ lhs: SharedTask, _ rhs: SharedTask) -> Bool {
        lhs.id == rhs.id && lhs.host == rhs.host && lhs.source == rhs.source &&
            lhs.requestId == rhs.requestId && lhs.batchRequestId == rhs.batchRequestId
    }
}

struct InspectorTaskSummary {
    private(set) var pending: [SharedTask] = []
    private(set) var active: [SharedTask] = []
    private(set) var unconfirmed: [SharedTask] = []
    private(set) var completed: [SharedTask] = []

    init(_ rows: [SharedTask]) {
        for row in rows {
            if row.requiresResultVerification {
                unconfirmed.append(row)
            } else if row.finished {
                completed.append(row)
            } else if row.status == "waiting_approval" || row.status == "queued" {
                pending.append(row)
            } else {
                active.append(row)
            }
        }
    }

    var ordered: [SharedTask] { pending + active + unconfirmed + completed }
}

private struct InspectorSharedTasks: View {
    let workspace: Workspace
    let scope: SharedTaskServiceScope
    let openAudit: (AuditPrefill) -> Void
    let locateJob: ((SharedTask, SharedTaskServiceScope) -> Void)?
    let density: LayoutDensity
    @State private var selection = InspectorTaskSelection()
    @State private var readError: String?
    @State private var navigationError: String?

    private var canRead: Bool {
        !Task.isCancelled && scope == SharedTaskServiceScope(workspace) && scope.revision != nil &&
            workspace.isPresentedService && workspace.supportsShared(SharedJobsSection.exec.capability)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let readError {
                VStack(alignment: .leading, spacing: 3) {
                    Label(selection.rows == nil ? L("无法读取后台任务。") : L("任务列表未能更新，暂时无法定位。"),
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    WorkbenchPreviewText(value: readError, lines: 2, truncation: .tail)
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("workbench-inspector-tasks-error")
            }
            if let navigationError {
                Label(navigationError, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("workbench-inspector-task-navigation-error")
            }
            if let row = selection.selected {
                taskDetail(row)
            } else {
                if selection.selectionExpired {
                    Label(L("此任务已离开列表。"), systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("workbench-inspector-task-expired")
                }
                if let rows = selection.rows, !rows.isEmpty {
                    let summary = InspectorTaskSummary(rows)
                    taskSummary(summary)
                    taskList(summary.ordered)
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

    private func taskDetail(_ row: SharedTask) -> some View {
        let canNavigate = canRead && selection.hasCurrentSnapshot
        return VStack(alignment: .leading, spacing: 8) {
            Button(L("返回任务列表"), systemImage: "chevron.backward") { selectTask(nil) }
                .buttonStyle(.borderless).font(.caption)
                .accessibilityIdentifier("workbench-inspector-task-back")
            VStack(alignment: .leading, spacing: 6) {
                if let locateJob {
                    Button(L("在完整任务中定位"), systemImage: "arrow.up.right.square") {
                        navigate(row, action: locateJob)
                    }
                    .accessibilityIdentifier("workbench-inspector-task-locate")
                }
                Button(L("查看相关审计"), systemImage: "list.bullet.rectangle") {
                    navigate(row) { current, scope in
                        let origin = AgentOperationReference.task(current, service: workspace.remoteServiceName)
                        openAudit(AuditPrefill(host: current.host, source: current.source,
                                               origin: origin, originScope: scope))
                    }
                }
                .accessibilityIdentifier("workbench-inspector-task-audit")
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .disabled(!canNavigate)
            ScrollView {
                SharedTaskDetail(workspace: workspace, row: row, readOnly: true)
                    .id(row.id)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workbench-inspector-task-detail")
        }
    }

    private func selectTask(_ id: String?) {
        navigationError = nil
        selection.select(id)
    }

    private func navigate(_ row: SharedTask, action: (SharedTask, SharedTaskServiceScope) -> Void) {
        guard selection.navigate(row, from: scope, currentScope: SharedTaskServiceScope(workspace),
                                 canRead: canRead, action: action) else {
            navigationError = L("所选任务已失效，请重新选择。")
            return
        }
        navigationError = nil
    }

    private func taskSummary(_ summary: InspectorTaskSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L("待处理 \(summary.pending.count.formatted()) · 进行中 \(summary.active.count.formatted()) · 已结束 \(summary.completed.count.formatted())"))
                .foregroundStyle(.secondary)
            if !summary.unconfirmed.isEmpty {
                Text(L("\(summary.unconfirmed.count.formatted()) 项结果待确认"))
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("workbench-inspector-task-summary")
    }

    private func taskList(_ rows: [SharedTask]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(rows) { row in
                    Button { selectTask(row.id) } label: {
                        taskRow(row)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("workbench-inspector-task-" + row.id)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workbench-inspector-task-list")
    }

    private func taskRow(_ row: SharedTask) -> some View {
        let status = WorkbenchStatus(task: row)
        let source = row.source.isEmpty ? L("来源未记录") : L("来源：\(row.source)")
        let shape = RoundedRectangle(cornerRadius: 8)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                WorkbenchPreviewText(value: row.host)
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            WorkbenchStatusLabel(title: row.presentationStatusTitle, status: status)
            WorkbenchPreviewText(value: source).foregroundStyle(.secondary)
            WorkbenchPreviewText(value: row.command, truncation: .tail)
                .font(.caption.monospaced())
        }
        .font(.caption)
        .padding(density == .compact ? 6 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NativeAppColors.card, in: shape)
        .overlay { shape.strokeBorder(NativeAppColors.line).allowsHitTesting(false) }
        .contentShape(Rectangle())
    }

    private func poll() async {
        while canRead {
            do {
                let list = try await workspace.sharedGet(SharedTaskList.self, "/tasks",
                    capability: SharedJobsSection.exec.capability, revision: scope.revision)
                guard canRead else { return }
                selection.update(list.tasks, scope: scope)
                readError = nil
            } catch {
                guard canRead else { return }
                selection.invalidateSnapshot()
                readError = error.localizedDescription
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
