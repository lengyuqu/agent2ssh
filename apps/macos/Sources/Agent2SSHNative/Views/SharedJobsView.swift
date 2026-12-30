import SwiftUI
import AppKit

enum TaskSubmission: Identifiable {
    case single(ExecutionRequest, UUID, UUID, SharedHostRoute)
    case batch(ExecMultiRequest, UUID, UUID, [SharedHostRoute])

    var id: UUID {
        switch self {
        case let .single(_, id, _, _), let .batch(_, id, _, _): id
        }
    }

    var revision: UUID {
        switch self {
        case let .single(_, _, revision, _), let .batch(_, _, revision, _): revision
        }
    }

    var command: String {
        switch self {
        case let .single(request, _, _, _): request.command
        case let .batch(request, _, _, _): request.command
        }
    }

    var routes: [SharedHostRoute] {
        switch self {
        case let .single(_, _, _, route): [route]
        case let .batch(_, _, _, routes): routes
        }
    }
}

enum SharedJobsSection: String, CaseIterable, Identifiable, Sendable {
    case exec, transfer, playbook

    var id: String { rawValue }

    var capability: String {
        switch self {
        case .exec: "exec.tasks"
        case .transfer: "sftp.managed_transfers"
        case .playbook: "playbooks.runs"
        }
    }

    var title: String {
        switch self {
        case .exec: L("后台执行")
        case .transfer: L("文件传输")
        case .playbook: L("剧本")
        }
    }
}

struct McpTaskLocation: Equatable {
    let id: String
    let revision: UUID?
    private let instance = UUID()

    static func accepts(_ id: String) -> Bool {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        return (1...2).contains(parts.count) && parts.allSatisfy { UUID(uuidString: String($0)) != nil }
    }
}

/// Live views over the daemon's job registries. Leaving the surface only stops
/// observation; start/resume/stop are always explicit, single submissions.
struct SharedJobsView: View {
    @Bindable var workspace: Workspace

    private var sections: [SharedJobsSection] {
        SharedJobsSection.allCases.filter { workspace.hasSharedCapability($0.capability) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if sections.count > 1 {
                Picker("", selection: $workspace.sharedJobsSection) {
                    ForEach(sections) { section in
                        Text(section.title).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                .accessibilityIdentifier("shared-jobs-section")
            }
            switch sections.contains(workspace.sharedJobsSection) ? workspace.sharedJobsSection : sections.first {
            case .transfer: ManagedTransfersView(workspace: workspace)
            case .playbook: BackgroundPlaybooksView(workspace: workspace)
            case .exec: SharedTasksView(workspace: workspace, locateFromMCP: true)
            case nil: EmptyView()
            }
        }
        .onChange(of: sections, initial: true) { _, new in
            if !new.contains(workspace.sharedJobsSection) { workspace.sharedJobsSection = new.first ?? .exec }
        }
    }
}

struct BackgroundPlaybooksView: View {
    let workspace: Workspace
    var initialRun: UUID? = nil
    var paletteScope: RemotePaletteScope? = nil
    @State private var rows: [BackgroundPlaybookSummary]?
    @State private var selected: UUID?
    @State private var followInitial = true
    @State private var detail: BackgroundPlaybookRun?
    @State private var error: String?

    private var canOpenEditor: Bool {
        workspace.available && workspace.isPresentedService
            && (workspace.remoteServiceName == nil || workspace.remoteOperationsSupported)
            && paletteScope?.matches(workspace) != false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("剧本运行历史")).font(.headline)
                Spacer()
                Button(L("管理剧本…"), systemImage: "text.book.closed") {
                    guard canOpenEditor else { return }
                    workspace.playbooks.launch()
                }
                .disabled(!canOpenEditor)
                .accessibilityIdentifier("playbook-run-history-editor")
            }
            Text(L("编辑器显示本次正式运行的结果。这里显示当前服务保留的运行记录，预演不会生成记录。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("playbook-run-history-explanation")
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            historyList
            if let detail {
                Text(detail.runId.uuidString).font(.caption2.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("playbook-run-history-id")
                ScrollView {
                    VStack(alignment: .leading) {
                        if let result = detail.outcome?.result { PlaybookRunResultView(result: result) }
                        else {
                            if let failure = detail.outcome?.error {
                                Text(failure.text).foregroundStyle(.orange)
                            }
                            ForEach(detail.progress ?? []) { entry in
                                Text(entry.command + " · " + entry.result).font(.caption.monospaced())
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 260)
            }
        }
        .padding(12)
        .task(id: workspace.hostRevision) {
            let revision = workspace.hostRevision
            rows = nil
            selected = nil
            detail = nil
            error = nil
            guard paletteScope?.matches(workspace) != false else {
                error = L("导航来源已变化，请重新选择。")
                return
            }
            while !Task.isCancelled && workspace.supportsShared("playbooks.runs")
                && paletteScope?.matches(workspace) != false {
                do {
                    let list = try await workspace.sharedGet(BackgroundPlaybookList.self, "/playbooks/runs",
                        capability: "playbooks.runs", revision: revision)
                    guard !Task.isCancelled, revision == workspace.hostRevision,
                          paletteScope?.matches(workspace) != false else { return }
                    rows = list.runs
                    if let id = followInitial ? initialRun : selected {
                        let snapshot = try await workspace.sharedGet(BackgroundPlaybookRun.self, "/playbooks/runs/" + id.uuidString,
                            capability: "playbooks.runs", revision: revision)
                        guard !Task.isCancelled, revision == workspace.hostRevision,
                              paletteScope?.matches(workspace) != false else { return }
                        if (followInitial ? initialRun : selected) == id, snapshot.runId == id { detail = snapshot }
                    }
                    error = nil
                } catch {
                    guard !Task.isCancelled, revision == workspace.hostRevision else { return }
                    self.error = error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @ViewBuilder private var historyList: some View {
        if let rows {
            if rows.isEmpty {
                ContentUnavailableView(L("暂无剧本运行记录"), systemImage: "clock")
                    .accessibilityIdentifier("playbook-run-history-empty")
            } else {
                List(rows, selection: Binding(get: { selected }, set: {
                    followInitial = false
                    selected = $0
                    detail = nil
                })) { row in
                    VStack(alignment: .leading) {
                        Text(row.playbook).fontWeight(.medium)
                        Text(row.host + " · " + (row.finished ? L("已结束") : L("运行中"))).font(.caption)
                    }
                    .accessibilityIdentifier("playbook-run-row-\(row.id.uuidString.lowercased())")
                    .tag(row.id)
                }
                .accessibilityIdentifier("playbook-run-history")
            }
        } else if error == nil && workspace.supportsShared("playbooks.runs") {
            ProgressView(L("正在读取运行记录…"))
                .controlSize(.small)
                .accessibilityIdentifier("playbook-run-history-loading")
        }
    }
}

struct SharedTasksView: View {
    let workspace: Workspace
    var submission: TaskSubmission? = nil
    var locateFromMCP = false
    @State private var observationScope: SharedTaskServiceScope?
    @State private var rows: [SharedTask]?
    @State private var filter = SharedTaskFilter()
    @State private var locatedRow: SharedTask?
    @State private var locateError: String?
    @State private var locateTask: Task<Void, Never>?
    @State private var pendingLocation: McpTaskLocation?
    @State private var revealToken = UUID()
    @State private var listGeneration: UInt64 = 0
    @State private var selected: String?
    @State private var busy = false
    @State private var submitted = false
    @State private var submissionMessage: String?
    @State private var awaitingReceipt = false
    @State private var readError: String?
    @State private var batchLookupId = ""
    @State private var batchLookup: SharedBatchLookup?
    @State private var batchLookupMessage: String?
    @State private var batchLookupBusy = false
    @State private var batchLookupGeneration: UInt64 = 0

    private var sourceRows: [SharedTask] {
        let rows = rows ?? []
        guard let locatedRow else { return rows }
        if rows.contains(where: { $0.id == locatedRow.id }) {
            return rows.map { $0.id == locatedRow.id ? locatedRow : $0 }
        }
        return [locatedRow] + rows
    }

    var body: some View {
        let scope = SharedTaskServiceScope(workspace)
        let isCurrent = observationScope == scope && workspace.isPresentedService
        let visibleRows = isCurrent ? sourceRows.filter(filter.includes) : []
        let snapshotIsStale = isCurrent && rows != nil && (readError != nil || !workspace.available)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(L("后台执行"), systemImage: "terminal").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if isCurrent, rows != nil {
                    Text(L("\(visibleRows.count) 项任务")).foregroundStyle(.secondary).font(.caption)
                }
            }
            if let submission, !submitted {
                VStack(alignment: .leading, spacing: 5) {
                    Text(submission.routes.map { $0.host.name + " · " + $0.host.address }.joined(separator: "\n")).font(.caption)
                    Text(submission.command).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button(L("启动后台任务")) { start(submission) }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || !isCurrent || !workspace.available || submission.revision != workspace.hostRevision ||
                            !submission.routes.allSatisfy { $0.matches(hosts: workspace.hosts, proxies: workspace.proxies) })
                        .accessibilityIdentifier("shared-task-start")
                }
            }
            if isCurrent, let submissionMessage { Text(submissionMessage).foregroundStyle(.orange).font(.caption) }
            if isCurrent, let locateError {
                Text(locateError).foregroundStyle(.orange).font(.caption)
                    .accessibilityIdentifier("shared-task-location-message")
            }
            if isCurrent, let readError { Text(readError).foregroundStyle(.orange).font(.caption) }
            if snapshotIsStale {
                Text(L("任务列表可能已过期。")).foregroundStyle(.orange).font(.caption)
                    .accessibilityIdentifier("shared-task-list-stale")
            } else if !isCurrent || rows == nil {
                Text(isCurrent && workspace.available && readError == nil
                     ? L("正在读取后台任务…") : L("任务列表尚未加载。"))
                    .foregroundStyle(.secondary).font(.caption)
                    .accessibilityIdentifier("shared-task-list-unloaded")
            }
            HStack {
                TextField(L("批次请求 ID"), text: Binding(get: { batchLookupId }, set: { setBatchLookupId($0) }))
                    .accessibilityIdentifier("shared-batch-id")
                Button(L("只读查询")) { lookupBatch() }
                    .disabled(!isCurrent || batchLookupBusy ||
                        batchLookupId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("shared-batch-lookup")
            }
            if isCurrent, let batchLookupMessage {
                Text(batchLookupMessage).foregroundStyle(.orange).font(.caption).textSelection(.enabled)
            }
            if isCurrent, let batchLookup {
                ForEach(Array(batchLookup.results.enumerated()), id: \.offset) { _, row in
                    let status = row.task?.presentationStatusTitle ?? L("结果不可用，可能已执行")
                    let suffix = (row.task?.id ?? row.taskId).map { " · " + $0 } ?? ""
                    Text("\(row.host) · \(status)\(suffix)")
                        .font(.caption).textSelection(.enabled)
                }
                Text(L("只读查询；不可用不代表未执行，请勿重发。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if submission == nil { filters }
            if visibleRows.isEmpty {
                if isCurrent, rows != nil, !snapshotIsStale {
                    Text(filter.isActive ? L("找不到符合筛选条件的任务。") : L("暂无后台执行任务"))
                        .foregroundStyle(.secondary).font(.caption)
                        .accessibilityIdentifier("shared-task-list-empty")
                }
            } else {
                // Explicit location can reveal a previously filtered-out row.
                // Use a new table for that navigation, so AppKit never applies a
                // new selection inside its previous table's removal callback.
                let tableID = revealToken
                ScrollViewReader { proxy in
                    List(visibleRows, selection: Binding(get: { selected }, set: { selection in
                        guard tableID == revealToken, selected != selection else { return }
                        if selection != nil {
                            cancelLocation()
                            locateError = nil
                        }
                        selected = selection
                    })) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(row.host).fontWeight(.medium)
                                Spacer()
                                Text(row.presentationStatusTitle)
                                    .foregroundStyle(row.requiresResultVerification ? .orange : .secondary)
                            }
                            Text(row.command).lineLimit(1).font(.system(.caption, design: .monospaced))
                            Text(row.source + " · " + row.id).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .tag(row.id)
                        .id(row.id)
                        .accessibilityIdentifier("shared-task-" + row.id)
                    }
                    .task {
                        guard let target = selected else { return }
                        // Wait for layout to commit, as in the approval locator.
                        do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                        guard !Task.isCancelled, tableID == revealToken, isBound(to: scope),
                              selected == target, let row = SharedTask.exactTask(target, in: sourceRows),
                              filter.includes(row) else { return }
                        proxy.scrollTo(target)
                    }
                }
                .id(tableID)
                .frame(minHeight: 120, idealHeight: 200)
                if let selected, let row = SharedTask.exactTask(selected, in: visibleRows) {
                    Divider()
                    SharedTaskDetail(workspace: workspace, row: row)
                        .id(row.id)
                }
            }
        }
        .padding(12)
        .task(id: workspace.isPresentedService ? scope : nil) {
            guard isBound(to: scope) else { return }
            prepareObservation(scope)
            while !Task.isCancelled && isBound(to: scope) && workspace.hasSharedCapability("exec.tasks") {
                await refresh(scope)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onDisappear { cancelLocation() }
        .onChange(of: locateFromMCP ? workspace.mcpTaskLocation : nil, initial: true) { _, request in
            guard let request, workspace.mcpTaskLocation == request else { return }
            workspace.mcpTaskLocation = nil
            locate(request, scope: scope)
        }
        .onChange(of: submission?.id) { _, _ in
            if case let .some(.batch(_, id, revision, _)) = submission, revision == workspace.hostRevision {
                setBatchLookupId(id.uuidString)
            }
        }
    }

    private var filters: some View {
        HStack {
            TextField(L("搜索任务、请求或批次 ID、主机、来源"), text: $filter.search)
                .accessibilityIdentifier("shared-task-search")
            Picker(L("任务状态"), selection: $filter.status) {
                ForEach(SharedTaskStatusFilter.allCases) { state in
                    Text(state.title).tag(state)
                }
            }
            .labelsHidden()
            .accessibilityIdentifier("shared-task-status-filter")
            Button(L("清空")) { filter = SharedTaskFilter() }
                .disabled(!filter.isActive)
                .accessibilityIdentifier("shared-task-clear-filters")
        }
    }

    private func isBound(to scope: SharedTaskServiceScope) -> Bool {
        scope == SharedTaskServiceScope(workspace) && workspace.isPresentedService
    }

    private func prepareObservation(_ scope: SharedTaskServiceScope) {
        // Both the polling task and the first navigation can arrive at mount.
        // Initializing once per service binding preserves whichever arrives first.
        guard observationScope != scope else { return }
        if observationScope != nil {
            awaitingReceipt = false
            submissionMessage = nil
            setBatchLookupId("")
        }
        cancelLocation()
        observationScope = scope
        listGeneration &+= 1
        batchLookupMessage = nil
        if case let .some(.batch(_, id, revision, _)) = submission, scope.revision == revision,
           !submitted, batchLookupId.isEmpty {
            setBatchLookupId(id.uuidString)
        }
        rows = nil
        selected = nil
        locatedRow = nil
        locateError = nil
        readError = nil
        filter = SharedTaskFilter()
    }

    private func cancelLocation() {
        locateTask?.cancel()
        locateTask = nil
        pendingLocation = nil
    }

    private func show(_ row: SharedTask) {
        listGeneration &+= 1
        filter.reveal(row)
        locatedRow = SharedTask.exactTask(row.id, in: rows ?? []) == row ? nil : row
        selected = row.id
        revealToken = UUID()
    }

    private func locate(_ request: McpTaskLocation, scope: SharedTaskServiceScope) {
        guard isBound(to: scope) else { return }
        prepareObservation(scope)
        cancelLocation()
        selected = nil
        locatedRow = nil
        locateError = nil
        guard request.revision == scope.revision else {
            locateError = L("任务定位来自上一个服务实例，请重新选择。")
            return
        }
        guard McpTaskLocation.accepts(request.id) else {
            locateError = L("请输入完整的后台任务 ID。")
            return
        }
        if workspace.available, readError == nil,
           let row = SharedTask.exactTask(request.id, in: rows ?? []) {
            show(row)
            return
        }
        pendingLocation = request
        locateTask = Task {
            defer {
                if pendingLocation == request {
                    pendingLocation = nil
                    locateTask = nil
                }
            }
            do {
                let row = try await workspace.sharedGet(SharedTask.self,
                    "/tasks/" + DaemonSettings.pathSegment(request.id),
                    capability: "exec.tasks", revision: request.revision)
                guard canFinishLocation(request, scope: scope) else { return }
                guard row.id == request.id else { throw DaemonError(message: L("服务返回的任务标识不匹配。")) }
                show(row)
            } catch {
                guard canFinishLocation(request, scope: scope) else { return }
                locateError = L("无法定位任务 \(request.id)。")
                    + " " + error.localizedDescription
            }
        }
    }

    private func canFinishLocation(_ request: McpTaskLocation, scope: SharedTaskServiceScope) -> Bool {
        !Task.isCancelled && isBound(to: scope) && pendingLocation == request && workspace.mcpTaskLocation == nil
    }

    private func setBatchLookupId(_ value: String) {
        guard value != batchLookupId else { return }
        batchLookupGeneration &+= 1
        batchLookupBusy = false
        batchLookup = nil
        batchLookupMessage = nil
        batchLookupId = value
    }

    private func lookupBatch() {
        let id = batchLookupId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.utf8.count <= 128 else {
            batchLookupMessage = L("批次请求 ID 必须为 1–128 字节。")
            return
        }
        guard workspace.available else {
            batchLookupMessage = L("daemon 不可用；结果可能未知，请勿重发。")
            return
        }
        guard workspace.hasSharedCapability("exec.tasks.batch_lookup") else {
            batchLookupMessage = L("当前 daemon 不支持只读批次查询；结果可能未知，请勿重发。")
            return
        }
        batchLookupGeneration &+= 1
        let generation = batchLookupGeneration
        let scope = SharedTaskServiceScope(workspace)
        guard isBound(to: scope) else { return }
        batchLookupBusy = true
        batchLookup = nil
        batchLookupMessage = L("正在只读查询，结果尚未确认。")
        Task {
            defer { if batchLookupGeneration == generation { batchLookupBusy = false } }
            do {
                let report = try await workspace.sharedGet(SharedBatchLookup.self,
                    "/tasks/batches/" + DaemonSettings.pathSegment(id), capability: "exec.tasks.batch_lookup",
                    revision: scope.revision, query: [URLQueryItem(name: "source", value: "native")])
                guard generation == batchLookupGeneration, isBound(to: scope),
                      batchLookupId.trimmingCharacters(in: .whitespacesAndNewlines) == id else { return }
                batchLookup = report
                batchLookupMessage = nil
            } catch {
                guard generation == batchLookupGeneration, isBound(to: scope) else { return }
                batchLookupMessage = L("查询失败，结果可能未知，请勿重发。") + " · " + error.localizedDescription
            }
        }
    }

    private func refresh(_ scope: SharedTaskServiceScope) async {
        guard !Task.isCancelled, isBound(to: scope) else { return }
        listGeneration &+= 1
        let generation = listGeneration
        do {
            let report = try await workspace.sharedGet(SharedTaskList.self, "/tasks",
                                                        capability: "exec.tasks", revision: scope.revision)
            guard !Task.isCancelled, isBound(to: scope), generation == listGeneration else { return }
            guard Set(report.tasks.map(\.id)).count == report.tasks.count else {
                throw DaemonError(message: L("服务返回了重复的任务标识。"))
            }
            rows = report.tasks
            if let locatedRow, report.tasks.contains(where: { $0.id == locatedRow.id }) {
                self.locatedRow = nil
            }
            if pendingLocation == nil, awaitingReceipt,
               case let .some(.single(request, id, revision, _)) = submission, revision == scope.revision,
               let match = SharedTask.submissionReceipt(id.uuidString, host: request.host,
                   source: request.source ?? "daemon", in: report.tasks) {
                show(match)
                awaitingReceipt = false
                submissionMessage = L("已通过请求 ID 找到后台任务。")
            }
            readError = nil
        } catch {
            guard !Task.isCancelled, isBound(to: scope), generation == listGeneration else { return }
            readError = error.localizedDescription
        }
    }

    private func start(_ submission: TaskSubmission) {
        let scope = SharedTaskServiceScope(workspace)
        guard !busy, !submitted, isBound(to: scope), scope.revision == submission.revision else { return }
        prepareObservation(scope)
        let revision = submission.revision
        busy = true
        submitted = true
        Task {
            defer { busy = false }
            do {
                try await workspace.verifySharedHostRoutes(submission.routes, revision: revision)
                guard isBound(to: scope) else { return }
                switch submission {
                case let .single(original, id, _, route):
                    var request = original
                    request.requestId = id.uuidString
                    if workspace.remoteServiceName != nil { request.expectedRoute = RemoteEditorRoutePayload(route: route) }
                    let row = try await workspace.sharedPost(SharedTask.self, "/tasks",
                        capability: "exec.tasks", revision: revision, body: request)
                    if isBound(to: scope) { show(row) }
                case let .batch(original, id, _, routes):
                    var request = original
                    request.requestId = id.uuidString
                    if workspace.remoteServiceName != nil { request.expectedRoutes = routes.map(RemoteEditorRoutePayload.init) }
                    let report = try await workspace.sharedPost(SharedMultiTaskResult.self, "/tasks/multi",
                        capability: "exec.multi_tasks", revision: revision, body: request)
                    if isBound(to: scope) {
                        if let first = report.results.compactMap(\.task).first { show(first) }
                        submissionMessage = report.results.compactMap { row in
                            row.error.map { row.host + ": " + $0.text }
                        }.joined(separator: "\n")
                    }
                }
            } catch {
                // The durable request ID and list are the way back to an
                // uncertain submission. Never manufacture a second start.
                guard isBound(to: scope) else { return }
                submissionMessage = error.localizedDescription + " · " + submission.id.uuidString
                if case .single = submission, (error as? DaemonError)?.kind == .resultUnknown {
                    awaitingReceipt = true
                }
                if case .batch = submission {
                    setBatchLookupId(submission.id.uuidString)
                    submissionMessage = (submissionMessage ?? "") + " · " + L("请使用只读批次查询；结果可能未知，请勿重发。")
                }
            }
            await refresh(scope)
        }
    }
}

struct SharedTaskServiceScope: Hashable {
    let workspaceID: ObjectIdentifier
    let instance: UUID
    let revision: UUID?

    @MainActor init(_ workspace: Workspace) {
        workspaceID = ObjectIdentifier(workspace)
        instance = workspace.instanceToken
        revision = workspace.hostRevision
    }
}

struct SharedTaskDetail: View {
    let workspace: Workspace
    let row: SharedTask
    var readOnly = false
    @State private var observation: Binding?
    @State private var status: SharedTask?
    @State private var stdout = SharedOutputBuffer()
    @State private var stderr = SharedOutputBuffer()
    @State private var result: SharedTaskResult?
    @State private var error: String?
    @State private var stopping = false

    private struct Binding: Equatable {
        let scope: SharedTaskServiceScope
        let reference: AgentOperationReference
    }

    var body: some View {
        let binding = Binding(scope: SharedTaskServiceScope(workspace),
                              reference: .task(row, service: workspace.remoteServiceName))
        VStack(alignment: .leading, spacing: 6) {
            if workspace.isPresentedService, observation == nil || observation == binding {
                detail(binding, task: status ?? row)
            } else {
                Text(L("任务上下文已失效，请重新选择。")).font(.caption).foregroundStyle(.orange)
            }
        }
        .task(id: binding) {
            await loadOutput(binding)
        }
    }

    @ViewBuilder
    private func detail(_ binding: Binding, task: SharedTask) -> some View {
        let reference = binding.reference
        let service = reference.service.map { L("远程服务 · \($0)") } ?? L("本机服务")
        Text(service).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        if readOnly {
            Text(row.host).font(.headline).textSelection(.enabled)
                .accessibilityIdentifier("workbench-inspector-task-host")
        } else {
            Text(L("目标 · \(row.host)")).font(.caption).textSelection(.enabled)
        }
        Text(L("来源 \(row.source)")).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        HStack {
            Text(L("任务 ID \(reference.id)")).font(.caption2.monospaced()).textSelection(.enabled)
            AgentReferenceButton(reference: reference, identifier: readOnly
                ? "workbench-inspector-task-copy-reference" : "shared-task-copy-reference")
        }
        if let request = reference.requestID {
            Text(L("请求 ID \(request)")).font(.caption2.monospaced()).textSelection(.enabled)
        }
        if let batch = reference.batchRequestID {
            Text(L("批次请求 ID \(batch)")).font(.caption2.monospaced()).textSelection(.enabled)
        }
        if readOnly {
            Text(row.command).font(.caption.monospaced())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("workbench-inspector-task-command")
        }
        HStack {
            taskStatus(task)
            if !readOnly && !task.finished {
                Spacer()
                Button(L("请求停止")) { stop(binding) }
                    .disabled(stopping || task.status == "cancelling" || !workspace.available)
                    .accessibilityIdentifier("shared-task-stop")
            }
        }
        let dispatch = task.dispatched ? L("已派发") : L("未派发")
        Text(L("派发状态 · \(dispatch)")).font(.caption).foregroundStyle(.secondary)
        if task.requiresResultVerification {
            Text(L("请先在原服务核对执行结果。")).font(.caption).foregroundStyle(.orange)
        }
        if let execution = result?.result {
            HStack {
                if let code = execution.exitCode { Text(L("退出码 \(code)")) }
                Text(L("耗时 \(execution.durationMs) 毫秒"))
            }
            .font(.caption)
        }
        if let error { Text(error).font(.caption).foregroundStyle(.orange) }
        if let failure = result?.error { Text(failure.text).font(.caption).foregroundStyle(.orange) }
        if stdout.incomplete || stderr.incomplete {
            Text(L("部分历史输出已截断。")).font(.caption).foregroundStyle(.orange)
        }
        if readOnly {
            output.accessibilityElement(children: .contain)
                .accessibilityIdentifier("workbench-inspector-task-output")
        } else {
            ScrollView { output }
                .frame(minHeight: 64, maxHeight: 220)
                .accessibilityIdentifier("shared-task-output")
        }
    }

    @ViewBuilder
    private func taskStatus(_ task: SharedTask) -> some View {
        let label = Text(L("任务状态 · \(task.presentationStatusTitle)"))
            .fontWeight(.medium)
            .foregroundStyle(task.requiresResultVerification ? .orange : .primary)
        if readOnly {
            label.accessibilityIdentifier("workbench-inspector-task-status")
        } else {
            label
        }
    }

    private var output: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(stdout.text).frame(maxWidth: .infinity, alignment: .leading)
            if !stderr.text.isEmpty {
                Text(L("标准错误")).fontWeight(.semibold)
                Text(stderr.text).foregroundStyle(.orange)
            }
        }
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
    }

    private func loadOutput(_ binding: Binding) async {
        guard !Task.isCancelled, isBound(to: binding), observation == nil || observation == binding else { return }
        observation = binding
        stdout = SharedOutputBuffer()
        stderr = SharedOutputBuffer()
        status = nil
        result = nil
        error = nil
        let revision = binding.scope.revision
        let route = taskRoute(binding)
        while !Task.isCancelled && isBound(to: binding) && workspace.hasSharedCapability("exec.tasks") {
            do {
                let reply = try await workspace.sharedPost(SharedTaskDetailResponse<SharedTaskOutput>.self, route + "/output",
                    capability: "exec.tasks", revision: revision,
                    body: SharedTaskOutputQuery(stdoutOffset: stdout.offset, stderrOffset: stderr.offset))
                guard !Task.isCancelled, isBound(to: binding) else { return }
                try verify(reply.task, binding)
                let page = reply.payload
                try stdout.append(page.stdout)
                try stderr.append(page.stderr)
                status = reply.task
                if reply.task.finished && !page.stdout.hasMore && !page.stderr.hasMore &&
                    stdout.offset >= reply.task.stdoutBytes && stderr.offset >= reply.task.stderrBytes {
                    let snapshot = try await workspace.sharedGet(SharedTaskDetailResponse<SharedTaskResult>.self, route + "/result",
                        capability: "exec.tasks", revision: revision)
                    guard !Task.isCancelled, isBound(to: binding) else { return }
                    try verify(snapshot.task, binding)
                    status = snapshot.task
                    result = snapshot.payload
                    error = nil
                    return
                }
                error = nil
            } catch {
                guard !Task.isCancelled, isBound(to: binding) else { return }
                self.error = error.localizedDescription
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func isBound(to binding: Binding) -> Bool {
        binding.scope == SharedTaskServiceScope(workspace) && workspace.isPresentedService &&
            binding.reference == .task(row, service: workspace.remoteServiceName)
    }

    private func taskRoute(_ binding: Binding) -> String {
        "/tasks/" + DaemonSettings.pathSegment(binding.reference.id)
    }

    private func verify(_ returnedTask: SharedTask, _ binding: Binding) throws {
        guard binding.reference == .task(returnedTask, service: workspace.remoteServiceName) else {
            throw DaemonError(message: L("服务返回的任务标识不匹配。"))
        }
    }

    private func stop(_ binding: Binding) {
        guard !readOnly, !stopping, !(status ?? row).finished,
              observation == binding, isBound(to: binding) else { return }
        stopping = true
        Task {
            defer { stopping = false }
            do {
                guard isBound(to: binding) else { return }
                let stopped = try await workspace.sharedPost(SharedTask.self, taskRoute(binding) + "/stop",
                    capability: "exec.tasks", revision: binding.scope.revision)
                guard isBound(to: binding) else { return }
                try verify(stopped, binding)
                status = stopped
            } catch {
                guard isBound(to: binding) else { return }
                self.error = error.localizedDescription
            }
        }
    }
}

struct ManagedTransferSubmission: Identifiable {
    let request: ManagedTransferRequest
    let route: SharedHostRoute
    let revision: UUID
    var id: UUID { request.transferId }
}

struct ManagedTransfersView: View {
    let workspace: Workspace
    var submission: ManagedTransferSubmission? = nil
    var batchSubmission: ManagedFileBatchPlan? = nil
    var remoteSource: ManagedFileBatchSource? = nil
    var onBatchPreviewEnd: (() -> Void)? = nil
    @State private var remotePlan: ManagedFileBatchPlan?
    @State private var submitted = false
    @State private var batchSubmitted = false
    @State private var parallelism = 3
    @State private var rows: [ManagedTransfer] = []
    @State private var snapshotRevision: UUID?
    @State private var error: String?
    @State private var readError: String?
    @State private var busy: Set<UUID> = []
    @State private var creating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(L("文件传输"), systemImage: "arrow.up.arrow.down").font(.headline)
                Spacer()
                if !busy.isEmpty {
                    ProgressView().controlSize(.small)
                    Text(L("等待服务确认…")).font(.caption).foregroundStyle(.secondary)
                }
                Button(L("新建后台传输…")) { creating = true }
                    .disabled(workspace.remoteServiceName == nil ? workspace.hosts.isEmpty : workspace.hosts.count < 2)
                    .accessibilityIdentifier("managed-transfer-new")
            }
            if let submission, !submitted {
                let request = submission.request
                VStack(alignment: .leading, spacing: 5) {
                    Text(request.host + " · " + submission.route.host.address + " · " + request.operation).fontWeight(.medium)
                    Text(request.localPath ?? "").font(.caption.monospaced())
                    Text(request.path).font(.caption.monospaced())
                    if request.replace { Text(L("允许覆盖目标文件")).foregroundStyle(.orange).font(.caption) }
                    Button(L("开始传输")) {
                        submitted = true
                        start(submission)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(submission.revision != workspace.hostRevision || !workspace.available ||
                        !submission.route.matches(hosts: workspace.hosts, proxies: workspace.proxies))
                }
            }
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).foregroundStyle(.secondary)
                    .accessibilityIdentifier("managed-transfer-service")
                Text(L("传输在两个 SSH 主机之间进行。重新打开此服务可查看或继续已提交的传输。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let plan = remotePlan ?? (batchSubmitted ? nil : batchSubmission) {
                batchPreview(plan)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            if let readError { Text(readError).font(.caption).foregroundStyle(.orange) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ManagedDirectoryRecoveryView(workspace: workspace)
                    ForEach(workspace.managedFileBatches.runs, id: \.plan.id) { run in
                        ManagedFileBatchCard(workspace: workspace, run: run)
                        Divider()
                    }
                    let batchIDs = Set(workspace.managedFileBatches.runs.flatMap { $0.rows.map(\.id) })
                    ForEach(rows.filter { !batchIDs.contains($0.id) }) { row in
                        transferRow(row)
                        Divider()
                    }
                    if rows.isEmpty && workspace.managedFileBatches.runs.isEmpty {
                        Text(L("暂无传输任务")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .sheet(isPresented: $creating) {
            if workspace.remoteServiceName != nil {
                RemoteManagedTransferForm(workspace: workspace, source: remoteSource) { plan in
                    creating = false
                    remotePlan = plan
                }
            } else {
                ManagedTransferForm(workspace: workspace) { submission in
                    creating = false
                    start(submission)
                }
            }
        }
        .onAppear { if remoteSource != nil { creating = true } }
        .task(id: workspace.hostRevision) {
            rows = []
            let revision = workspace.hostRevision
            snapshotRevision = revision
            error = nil
            readError = nil
            while !Task.isCancelled && workspace.hasSharedCapability("sftp.managed_transfers") {
                await refresh(revision)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func batchPreview(_ plan: ManagedFileBatchPlan) -> some View {
        ManagedBatchPreviewSection(workspace: workspace, plan: plan, parallelism: $parallelism,
            cancel: {
                if remotePlan != nil { remotePlan = nil }
                else {
                    batchSubmitted = true
                    onBatchPreviewEnd?()
                }
            }, start: { confirmed in
                batchSubmitted = true
                remotePlan = nil
                workspace.managedFileBatches.start(confirmed, concurrency: parallelism, workspace: workspace)
                onBatchPreviewEnd?()
            })
            .id(plan.id)
    }

    private func transferRow(_ row: ManagedTransfer) -> some View {
        let operation = row.operation
        let isExchange = operation.operation == "exchange"
        let icon = isExchange ? "arrow.left.arrow.right" : (operation.operation == "upload" ? "arrow.up" : "arrow.down")
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(row.host, systemImage: icon)
                Spacer()
                Text(row.statusTitle).foregroundStyle(row.status == "unknown" ? .orange : .secondary)
                if row.canPause {
                    Button(L("暂停")) { control(row, action: "pause") }
                        .accessibilityIdentifier("managed-transfer-pause-" + row.id.uuidString)
                        .disabled(busy.contains(row.id) || snapshotRevision != workspace.hostRevision || !workspace.available)
                } else if row.canResume {
                    Button(L("继续")) { control(row, action: "resume") }
                        .accessibilityIdentifier("managed-transfer-resume-" + row.id.uuidString)
                        .disabled(busy.contains(row.id) || snapshotRevision != workspace.hostRevision || !workspace.available)
                }
            }
            if row.recoveredAfterRestart == true {
                Label(row.canResume ? L("服务已重启。请核对两端主机和路径，点击继续后重新验证。")
                          : L("发布结果待核对。请先检查目标文件，不能直接重试。"),
                      systemImage: "arrow.clockwise.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("managed-transfer-recovered-" + row.id.uuidString)
            }
            if let total = row.total, total > 0 {
                ProgressView(value: min(Double(row.bytes), Double(total)), total: Double(total))
            }
            Text("\(row.bytes.formatted()) / \(row.total?.formatted() ?? "?") B · \(L("续传偏移")) \(row.resumedFrom)")
                .font(.caption).foregroundStyle(.secondary)
            if row.status == "running" {
                Text("\(Int(row.bytesPerSecond).formatted()) B/s").font(.caption)
            }
            if isExchange {
                let origin = "\(row.host) · \(operation.path)"
                let destination = "\(operation.destinationHost ?? "") · \(operation.destinationPath ?? "")"
                Text("\(origin) → \(destination)")
                    .font(.caption.monospaced()).textSelection(.enabled)
                if let phase = row.phase, phase == "downloading" || phase == "uploading" {
                    Text(phase == "downloading" ? L("源端下载") : L("目标端上传"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(row.operation.path).font(.caption.monospaced()).textSelection(.enabled)
                if let localPath = row.operation.localPath {
                    Text(localPath).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            Text(row.source + " · " + row.id.uuidString).font(.caption2)
                .foregroundStyle(.secondary).textSelection(.enabled)
            if let hash = row.sha256 { Text("SHA-256 " + hash).font(.caption2.monospaced()).textSelection(.enabled) }
            if let error = row.error { Text(error).font(.caption).foregroundStyle(.orange) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("managed-transfer-" + row.id.uuidString)
    }

    private func refresh(_ revision: UUID?) async {
        do {
            let report = try await workspace.sharedGet(ManagedTransferList.self, "/transfers",
                capability: "sftp.managed_transfers", revision: revision)
            guard !Task.isCancelled, workspace.hostRevision == revision else { return }
            rows = workspace.remoteServiceName == nil ? report.transfers : report.transfers.sorted {
                if $0.canResume != $1.canResume { return $0.canResume }
                return $0.id.uuidString < $1.id.uuidString
            }
            readError = nil
        } catch {
            guard !Task.isCancelled, workspace.hostRevision == revision else { return }
            readError = error.localizedDescription
        }
    }

    private func start(_ submission: ManagedTransferSubmission) {
        let revision = submission.revision
        let request = submission.request
        guard revision == workspace.hostRevision, busy.insert(request.transferId).inserted else { return }
        Task {
            defer { busy.remove(request.transferId) }
            do {
                try await workspace.verifySharedHostRoutes([submission.route], revision: revision)
                _ = try await workspace.sharedPost(ManagedTransfer.self, "/transfers",
                    capability: "sftp.managed_transfers", revision: revision, body: request, timeout: 600)
                if workspace.hostRevision == revision { error = nil }
            } catch {
                if workspace.hostRevision == revision { self.error = error.localizedDescription + " · " + request.transferId.uuidString }
            }
            await refresh(revision)
        }
    }

    private func control(_ row: ManagedTransfer, action: String) {
        guard let revision = snapshotRevision, revision == workspace.hostRevision,
              workspace.supportsShared("sftp.managed_transfers"), busy.insert(row.id).inserted else { return }
        Task {
            defer { busy.remove(row.id) }
            do {
                _ = try await workspace.sharedPost(ManagedTransfer.self, "/transfers/\(row.id.uuidString)/\(action)",
                    capability: "sftp.managed_transfers", revision: revision, timeout: 600)
                if workspace.hostRevision == revision { error = nil }
            } catch {
                if workspace.hostRevision == revision { self.error = error.localizedDescription }
            }
            await refresh(revision)
        }
    }
}

private struct ManagedBatchPreviewSection: View {
    let workspace: Workspace
    let plan: ManagedFileBatchPlan
    @Binding var parallelism: Int
    let cancel: () -> Void
    let start: (ManagedFileBatchPlan) -> Void

    @State private var choices: [Int: DirectoryTransferPreview.Decision] = [:]
    @State private var pending: Task<Void, Never>?
    @State private var error: String?

    private var conflicts: [DirectoryTransferPreview.Conflict] { plan.preview?.tree.conflicts ?? [] }
    private var hasUnboundOverwrite: Bool { plan.replacements.contains { $0.request.directoryCopy?.overwriteHash == nil } }
    private var current: Bool {
        plan.revision == workspace.hostRevision && workspace.available && plan.routes.allSatisfy { route in
            workspace.sharedHostRoute(route.host.name).map(RemoteEditorRoutePayload.init) == RemoteEditorRoutePayload(route: route)
        }
    }

    var body: some View {
        let resolution = try? plan.preview?.tree.resolve(choices).steps
        let fileCount = resolution?.filter { $0.kind == .file }.count ?? plan.files.count
        let directoryCount = resolution?.filter { $0.kind == .createDirectory }.count ?? plan.directories.count
        let replacements = resolution?.filter { $0.overwriteSHA256 != nil }.count ?? plan.replacements.count
        let batches = (fileCount + ManagedFileBatchPlan.dispatchGroupSize - 1) / ManagedFileBatchPlan.dispatchGroupSize
        VStack(alignment: .leading, spacing: 8) {
            Text(plan.isSameHostCopy ? L("同主机复制") : plan.isExchange ? L("跨主机复制") : L("并行传输")).font(.headline)
            Text(plan.source.title + " · " + plan.sourceDirectory)
                .font(.caption.monospaced()).textSelection(.enabled)
            Text("→ " + plan.destination.title + " · " + plan.destinationDirectory)
                .font(.caption.monospaced()).textSelection(.enabled)
            Text(L("\(fileCount) 个文件，\(directoryCount) 个目录")).font(.caption)
            if batches > 1 {
                Text(L("文件将分成 \(batches) 批，每批最多 32 个。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !conflicts.isEmpty { conflictList }
            if hasUnboundOverwrite {
                Text(L("升级服务后可覆盖普通文件。现在可跳过或保留两份。"))
                    .font(.caption).foregroundStyle(.orange)
            }
            if let resolution, !resolution.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(resolution, id: \.id) { step in
                            Label((plan.preview?.tree.hasMultipleSourceDirectories == true ? step.source : step.relativePath)
                                + " → " + step.destination,
                                  systemImage: step.kind == .file ? "doc" : "folder")
                                .font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 80)
            }
            if replacements > 0 {
                Text(L("将覆盖 \(replacements) 个目标文件"))
                    .font(.caption.weight(.semibold)).foregroundStyle(.orange)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("managed-batch-preview-error")
            }
            Picker(L("并发数"), selection: $parallelism) {
                ForEach(1...3, id: \.self) { Text(String($0)).tag($0) }
            }.pickerStyle(.segmented).disabled(pending != nil)
            HStack {
                Button(L("取消")) {
                    pending?.cancel()
                    cancel()
                }
                .accessibilityIdentifier("managed-batch-preview-cancel")
                if pending != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(replacements == 0 ? L("开始批次") : L("确认覆盖并开始"), action: confirm)
                    .buttonStyle(.borderedProminent)
                    .disabled(!current || pending != nil || hasUnboundOverwrite || fileCount + directoryCount == 0)
                    .accessibilityIdentifier("managed-batch-start")
            }
            Divider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("managed-batch-preview")
        .onDisappear { pending?.cancel() }
    }

    private var conflictList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                bulk(.skip, id: "skip", title: L("全部跳过"))
                bulk(.overwrite, id: "overwrite", title: L("覆盖可覆盖项"))
                bulk(.keepBoth, id: "keep-both", title: L("为可复制项保留两份"))
            }
            if plan.preview?.bindsVersions == false, conflicts.contains(where: { $0.source == .regular && $0.destination == .regular }) {
                Text(L("升级服务后可覆盖普通文件。现在可跳过或保留两份。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(conflicts) { conflict in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(conflict.sourcePath ?? conflict.path).textSelection(.enabled)
                                if let existing = conflict.duplicateSource {
                                    Text(existing).font(.caption.monospaced()).textSelection(.enabled)
                                    Text(L("多个来源使用同一个目标文件名。")).font(.caption).foregroundStyle(.secondary)
                                }
                                if let path = conflict.destinationPath {
                                    Text(path).font(.caption.monospaced()).textSelection(.enabled)
                                }
                                if let destination = conflict.destination, conflict.source == .regular || conflict.source == .directory {
                                    Text(L("源：\(kind(conflict.source)) · 目标：\(kind(destination))"))
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if conflict.duplicateSource == nil {
                                    Text(L("源符号链接与特殊文件会跳过")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if conflict.options.count > 1 {
                                Picker(L("处理 \(conflict.path)"), selection: Binding(
                                    get: { choices[conflict.id, default: .skip] },
                                    set: { choices[conflict.id] = $0 })) {
                                    ForEach(conflict.options, id: \.self) { decision in
                                        Text(decision.title).tag(decision)
                                    }
                                }
                                .labelsHidden().fixedSize()
                                .accessibilityLabel(L("处理 \(conflict.path)"))
                                .accessibilityIdentifier("managed-batch-conflict-\(conflict.id)")
                            } else {
                                Text(L("跳过")).accessibilityIdentifier("managed-batch-conflict-\(conflict.id)")
                            }
                        }
                    }
                }
            }.frame(maxHeight: 180)
        }.disabled(pending != nil)
    }

    private func bulk(_ decision: DirectoryTransferPreview.Decision, id: String, title: String) -> some View {
        Button(title) {
            for conflict in conflicts where conflict.options.contains(decision) { choices[conflict.id] = decision }
        }
        .disabled(!conflicts.contains { $0.options.contains(decision) })
        .accessibilityIdentifier("managed-batch-all-" + id)
    }

    private func kind(_ type: FileEntry.Kind) -> String {
        switch type {
        case .directory: L("目录")
        case .regular: L("文件")
        case .symlink: L("符号链接")
        case .other: L("其他")
        }
    }

    private func confirm() {
        guard pending == nil, current, !hasUnboundOverwrite else { return }
        let decisions = choices
        error = nil
        pending = Task { @MainActor in
            defer { pending = nil }
            do {
                let confirmed = try await ManagedFilePlanner.confirm(workspace: workspace, plan: plan, choices: decisions)
                try Task.checkCancellation()
                guard current, confirmed.itemCount > 0 else { return }
                start(confirmed)
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct ManagedFileBatchCard: View {
    let workspace: Workspace
    let run: ManagedFileBatchRun

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(run.plan.isSameHostCopy ? L("同主机复制") : run.plan.isExchange ? L("跨主机复制") : L("并行传输"), systemImage: "square.stack.3d.up")
                    .font(.headline)
                Spacer()
                if run.running {
                    Button(L("暂停批次")) { run.pause() }
                        .disabled(run.pauseRequested)
                        .accessibilityIdentifier("managed-batch-pause")
                    Button(L("取消未开始项")) { run.cancelRemaining() }
                        .disabled(run.cancelRequested)
                        .accessibilityIdentifier("managed-batch-cancel-remaining")
                } else {
                    if run.hasUnknown {
                        Button(L("查询状态")) { Task { await run.reconcile(workspace: workspace) } }
                            .disabled(run.reconciling || workspace.hostRevision != run.plan.revision || !workspace.available)
                    }
                    if run.canContinue {
                        Button(L("继续未完成")) { run.start(workspace: workspace) }
                            .disabled(workspace.hostRevision != run.plan.revision || !workspace.available)
                            .accessibilityIdentifier("managed-batch-continue")
                    }
                    Button(L("移除记录")) { workspace.managedFileBatches.remove(run, workspace: workspace) }
                        .disabled(run.reconciling)
                }
            }
            Text(run.plan.source.title + " → " + run.plan.destination.title).font(.caption)
            Text(run.plan.destinationDirectory).font(.caption.monospaced()).textSelection(.enabled)
            if run.plan.itemCount > 0 {
                ProgressView(value: Double(run.completed), total: Double(run.plan.itemCount))
            }
            Text(L("完成 \(run.completed)/\(run.plan.itemCount) · 并发 \(run.activeCount)/\(run.concurrency)"))
                .font(.caption).foregroundStyle(.secondary)
            if run.dispatchGroup > 0 && run.plan.dispatchGroupCount > 1 {
                Text(L("文件批次 \(run.dispatchGroup)/\(run.plan.dispatchGroupCount)"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("managed-batch-group")
            }
            if run.pauseRequested && run.running { Text(L("正在请求暂停")).font(.caption).foregroundStyle(.orange) }
            if let error = run.error { Text(error).font(.caption).foregroundStyle(.orange) }
            ForEach(run.rows) { row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(row.unit.relativePath).lineLimit(1).truncationMode(.middle)
                            .font(.caption.monospaced())
                        Spacer()
                        Text(run.pausingFiles.contains(row.id) ? L("正在请求暂停") : row.state.title).font(.caption)
                            .foregroundStyle(row.state == .unknown || row.state == .failed ? .orange : .secondary)
                        if run.running && [.running, .submitting].contains(row.state) {
                            Button(L("暂停")) { run.pauseFile(row.id) }
                                .disabled(run.pauseRequested || run.pausingFiles.contains(row.id))
                        } else if [.paused, .failed].contains(row.state) {
                            Button(L("继续")) { run.resumeFile(row.id, workspace: workspace) }
                                .disabled(run.hasUnknown || run.reconciling || run.pauseRequested || run.cancelRequested ||
                                    workspace.hostRevision != run.plan.revision || !workspace.available)
                        }
                    }
                    if let transfer = row.transfer {
                        if let phase = transfer.phase, phase == "downloading" || phase == "uploading" {
                            Text(phase == "downloading" ? L("源端下载") : L("目标端上传"))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if let total = transfer.total, total > 0 {
                            ProgressView(value: min(Double(transfer.bytes), Double(total)), total: Double(total))
                            Text("\(transfer.bytes.formatted()) / \(total.formatted()) B · \(L("续传偏移")) \(transfer.resumedFrom)")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if transfer.status == "running" {
                            Text("\(Int(transfer.bytesPerSecond).formatted()) B/s").font(.caption2)
                        }
                        if let sha = transfer.sha256, row.state == .succeeded {
                            Text("SHA-256 " + sha).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                    }
                    if let error = row.error {
                        Text(error + " · " + row.id.uuidString).font(.caption2).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }
                .accessibilityIdentifier("managed-batch-file-" + row.id.uuidString)
            }
        }
        .padding(8)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("managed-batch-" + run.plan.id.uuidString)
    }
}

private struct ManagedTransferForm: View {
    let workspace: Workspace
    let submit: (ManagedTransferSubmission) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var upload = true
    @State private var path = ""
    @State private var localPath = ""
    @State private var replace = false
    @State private var revision: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("新建后台传输")).font(.title2.bold())
            Picker(L("主机"), selection: $host) {
                Text(L("请选择")).tag("")
                ForEach(workspace.hosts, id: \.name) { Text($0.name).tag($0.name) }
            }
            if let route = workspace.sharedHostRoute(host) {
                Text(route.host.address).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Picker(L("方向"), selection: $upload) {
                Text(L("上传")).tag(true)
                Text(L("下载")).tag(false)
            }.pickerStyle(.segmented)
            TextField(L("远程文件绝对路径"), text: $path)
            HStack {
                TextField(L("本地文件绝对路径"), text: $localPath)
                Button(L("选择…")) { choose() }
            }
            Toggle(L("允许覆盖目标文件"), isOn: $replace)
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }
                Button(L("开始传输")) {
                    guard let revision, let route = workspace.sharedHostRoute(host), revision == workspace.hostRevision else { return }
                    let request = ManagedTransferRequest(host: host, operation: upload ? "upload" : "download",
                        path: path, localPath: localPath, transferId: UUID(), replace: replace)
                    submit(ManagedTransferSubmission(request: request, route: route, revision: revision))
                }
                .buttonStyle(.borderedProminent)
                .disabled(revision == nil || revision != workspace.hostRevision ||
                    workspace.sharedHostRoute(host) == nil ||
                    !path.hasPrefix("/") || !localPath.hasPrefix("/"))
                .accessibilityIdentifier("managed-transfer-start")
            }
        }
        .padding(20).frame(width: 500)
        .onAppear {
            revision = workspace.hostRevision
            host = workspace.selected ?? ""
        }
    }

    private func choose() {
        if upload {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            if panel.runModal() == .OK, let url = panel.url { localPath = url.path }
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = (path as NSString).lastPathComponent
            if panel.runModal() == .OK, let url = panel.url { localPath = url.path }
        }
    }
}
