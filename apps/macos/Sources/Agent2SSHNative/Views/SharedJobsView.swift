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
    @State private var rows: [SharedTask] = []
    @State private var locatedRow: SharedTask?
    @State private var locateError: String?
    @State private var locateTask: Task<Void, Never>?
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

    private var displayedRows: [SharedTask] {
        guard let locatedRow, !rows.contains(where: { $0.id == locatedRow.id }) else { return rows }
        return [locatedRow] + rows
    }


    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(L("后台执行"), systemImage: "terminal").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Text(L("\(rows.count) 项任务")).foregroundStyle(.secondary).font(.caption)
            }
            if let submission, !submitted {
                VStack(alignment: .leading, spacing: 5) {
                    Text(submission.routes.map { $0.host.name + " · " + $0.host.address }.joined(separator: "\n")).font(.caption)
                    Text(submission.command).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button(L("启动后台任务")) { start(submission) }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || !workspace.available || submission.revision != workspace.hostRevision ||
                            !submission.routes.allSatisfy { $0.matches(hosts: workspace.hosts, proxies: workspace.proxies) })
                        .accessibilityIdentifier("shared-task-start")
                }
            }
            if let submissionMessage { Text(submissionMessage).foregroundStyle(.orange).font(.caption) }
            if let locateError {
                Text(locateError).foregroundStyle(.orange).font(.caption)
                    .accessibilityIdentifier("shared-task-location-message")
            }
            if let readError { Text(readError).foregroundStyle(.orange).font(.caption) }
            HStack {
                TextField(L("批次请求 ID"), text: Binding(get: { batchLookupId }, set: { setBatchLookupId($0) }))
                    .accessibilityIdentifier("shared-batch-id")
                Button(L("只读查询")) { lookupBatch() }
                    .disabled(batchLookupBusy || batchLookupId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("shared-batch-lookup")
            }
            if let batchLookupMessage { Text(batchLookupMessage).foregroundStyle(.orange).font(.caption).textSelection(.enabled) }
            if let batchLookup {
                ForEach(Array(batchLookup.results.enumerated()), id: \.offset) { _, row in
                    let status = row.task?.statusTitle ?? L("结果不可用，可能已执行")
                    let suffix = (row.task?.id ?? row.taskId).map { " · " + $0 } ?? ""
                    Text("\(row.host) · \(status)\(suffix)")
                        .font(.caption).textSelection(.enabled)
                }
                Text(L("只读查询；不可用不代表未执行，请勿重发。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if displayedRows.isEmpty {
                Text(L("暂无后台执行任务")).foregroundStyle(.secondary).font(.caption)
            } else {
                List(displayedRows, selection: $selected) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(row.host).fontWeight(.medium)
                            Spacer()
                            Text(row.statusTitle)
                                .foregroundStyle(row.outcomeUnknown ? .orange : .secondary)
                        }
                        Text(row.command).lineLimit(1).font(.system(.caption, design: .monospaced))
                        Text(row.source + " · " + row.id).font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .tag(row.id)
                    .accessibilityIdentifier("shared-task-" + row.id)
                }
                .frame(minHeight: 120, idealHeight: 200)
                if let selected, let row = displayedRows.first(where: { $0.id == selected }) {
                    Divider()
                    SharedTaskDetail(workspace: workspace, row: row)
                        .id(row.id)
                }
            }
        }
        .padding(12)
        .task(id: workspace.hostRevision) {
            batchLookupGeneration &+= 1
            batchLookupBusy = false
            batchLookup = nil
            if case let .some(.batch(_, id, _, _)) = submission, batchLookupId.isEmpty { setBatchLookupId(id.uuidString) }
            rows = []
            selected = nil
            locatedRow = nil
            locateError = nil
            let revision = workspace.hostRevision
            while !Task.isCancelled && workspace.hasSharedCapability("exec.tasks") {
                await refresh(revision: revision)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onDisappear { locateTask?.cancel() }
        .onChange(of: locateFromMCP ? workspace.mcpTaskLocation : nil, initial: true) { _, request in
            guard let request else { return }
            workspace.mcpTaskLocation = nil
            selected = nil
            locatedRow = nil
            locateError = nil
            locate(request)
        }
        .onChange(of: submission?.id) { _, _ in
            if case let .some(.batch(_, id, _, _)) = submission { setBatchLookupId(id.uuidString) }
        }
    }

    private func locate(_ request: McpTaskLocation) {
        locateTask?.cancel()
        guard request.revision == workspace.hostRevision else {
            locateError = L("任务定位来自上一个服务实例，请重新选择。")
            return
        }
        guard McpTaskLocation.accepts(request.id) else {
            locateError = L("请输入完整的后台任务 ID。")
            return
        }
        if let row = rows.first(where: { $0.id == request.id }) {
            selected = row.id
            return
        }
        locateTask = Task {
            do {
                let row = try await workspace.sharedGet(SharedTask.self,
                    "/tasks/" + DaemonSettings.pathSegment(request.id),
                    capability: "exec.tasks", revision: request.revision)
                guard !Task.isCancelled, workspace.hostRevision == request.revision, selected == nil, row.id == request.id else { return }
                locatedRow = row
                selected = row.id
            } catch {
                guard !Task.isCancelled, workspace.hostRevision == request.revision else { return }
                locateError = L("无法定位任务 \(request.id)。")
                    + " " + error.localizedDescription
            }
        }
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
        let revision = workspace.hostRevision
        batchLookupBusy = true
        batchLookup = nil
        batchLookupMessage = L("正在只读查询，结果尚未确认。")
        Task {
            defer { if batchLookupGeneration == generation { batchLookupBusy = false } }
            do {
                let report = try await workspace.sharedGet(SharedBatchLookup.self,
                    "/tasks/batches/" + DaemonSettings.pathSegment(id), capability: "exec.tasks.batch_lookup",
                    revision: revision, query: [URLQueryItem(name: "source", value: "native")])
                guard generation == batchLookupGeneration, revision == workspace.hostRevision,
                      batchLookupId.trimmingCharacters(in: .whitespacesAndNewlines) == id else { return }
                batchLookup = report
                batchLookupMessage = nil
            } catch {
                guard generation == batchLookupGeneration, revision == workspace.hostRevision else { return }
                batchLookupMessage = L("查询失败，结果可能未知，请勿重发。") + " · " + error.localizedDescription
            }
        }
    }

    private func refresh(revision: UUID?) async {
        do {
            let report = try await workspace.sharedGet(SharedTaskList.self, "/tasks",
                                                        capability: "exec.tasks", revision: revision)
            guard !Task.isCancelled, workspace.hostRevision == revision else { return }
            rows = report.tasks
            if awaitingReceipt, let submission, submission.revision == revision,
               let match = report.tasks.first(where: { $0.requestId == submission.id.uuidString }) {
                selected = match.id
                awaitingReceipt = false
                submissionMessage = L("已通过请求 ID 找到后台任务。")
            }
            readError = nil
        } catch {
            guard !Task.isCancelled, workspace.hostRevision == revision else { return }
            readError = error.localizedDescription
        }
    }

    private func start(_ submission: TaskSubmission) {
        guard !busy, !submitted, workspace.hostRevision == submission.revision else { return }
        let revision = submission.revision
        busy = true
        submitted = true
        Task {
            defer { busy = false }
            do {
                try await workspace.verifySharedHostRoutes(submission.routes, revision: revision)
                switch submission {
                case let .single(original, id, _, route):
                    var request = original
                    request.requestId = id.uuidString
                    if workspace.remoteServiceName != nil { request.expectedRoute = RemoteEditorRoutePayload(route: route) }
                    let row = try await workspace.sharedPost(SharedTask.self, "/tasks",
                        capability: "exec.tasks", revision: revision, body: request)
                    if workspace.hostRevision == revision { selected = row.id }
                case let .batch(original, id, _, routes):
                    var request = original
                    request.requestId = id.uuidString
                    if workspace.remoteServiceName != nil { request.expectedRoutes = routes.map(RemoteEditorRoutePayload.init) }
                    let report = try await workspace.sharedPost(SharedMultiTaskResult.self, "/tasks/multi",
                        capability: "exec.multi_tasks", revision: revision, body: request)
                    if workspace.hostRevision == revision {
                        selected = report.results.compactMap(\.task).first?.id
                        submissionMessage = report.results.compactMap { row in
                            row.error.map { row.host + ": " + $0.text }
                        }.joined(separator: "\n")
                    }
                }
            } catch {
                // The durable request ID and list are the way back to an
                // uncertain submission. Never manufacture a second start.
                guard revision == workspace.hostRevision else { return }
                submissionMessage = error.localizedDescription + " · " + submission.id.uuidString
                if case .single = submission, (error as? DaemonError)?.kind == .resultUnknown {
                    awaitingReceipt = true
                }
                if case .batch = submission {
                    setBatchLookupId(submission.id.uuidString)
                    submissionMessage = (submissionMessage ?? "") + " · " + L("请使用只读批次查询；结果可能未知，请勿重发。")
                }
            }
            await refresh(revision: revision)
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
    @State private var stdout = SharedOutputBuffer()
    @State private var stderr = SharedOutputBuffer()
    @State private var result: SharedTaskResult?
    @State private var error: String?
    @State private var stopping = false

    var body: some View {
        let scope = SharedTaskServiceScope(workspace)
        VStack(alignment: .leading, spacing: 6) {
            if readOnly {
                Text(row.host).font(.headline).textSelection(.enabled)
                    .accessibilityIdentifier("workbench-inspector-task-host")
                Text(row.statusTitle)
                    .fontWeight(.medium)
                    .foregroundStyle(row.outcomeUnknown ? .orange : .primary)
                    .accessibilityIdentifier("workbench-inspector-task-status")
                Text(row.source).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text(row.command).font(.caption.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("workbench-inspector-task-command")
                Text(row.dispatched ? L("已派发") : L("未派发"))
                    .font(.caption).foregroundStyle(.secondary)
                if let execution = result?.result {
                    if let code = execution.exitCode { Text(L("退出码 \(code)")).font(.caption) }
                    Text(L("耗时 \(execution.durationMs) 毫秒")).font(.caption)
                }
            } else {
                HStack {
                    Text(row.statusTitle).fontWeight(.medium)
                    if let code = result?.result?.exitCode { Text(L("退出码 \(code)")).font(.caption) }
                    if row.outcomeUnknown { Text(L("结果待确认")).font(.caption).foregroundStyle(.orange) }
                    Spacer()
                    if !row.finished {
                        Button(L("请求停止")) { stop() }
                            .disabled(stopping || row.status == "cancelling")
                            .accessibilityIdentifier("shared-task-stop")
                    }
                }
            }
            Text(row.id).font(.caption2.monospaced()).textSelection(.enabled)
            if let request = row.requestId {
                Text(L("请求 ID \(request)")).font(.caption2.monospaced()).textSelection(.enabled)
            }
            if let batch = row.batchRequestId {
                Text(L("批次请求 ID \(batch)")).font(.caption2.monospaced()).textSelection(.enabled)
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
        .task(id: scope) {
            await loadOutput(scope: scope)
        }
    }

    private var output: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(stdout.text).frame(maxWidth: .infinity, alignment: .leading)
            if !stderr.text.isEmpty {
                Text("stderr").fontWeight(.semibold)
                Text(stderr.text).foregroundStyle(.orange)
            }
        }
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
    }

    private func loadOutput(scope: SharedTaskServiceScope) async {
        guard canRead(scope) else { return }
        stdout = SharedOutputBuffer()
        stderr = SharedOutputBuffer()
        result = nil
        error = nil
        while canRead(scope) {
            do {
                let page = try await workspace.sharedPost(SharedTaskOutput.self, route + "/output",
                    capability: "exec.tasks", revision: scope.revision,
                    body: SharedTaskOutputQuery(stdoutOffset: stdout.offset, stderrOffset: stderr.offset))
                guard canRead(scope) else { return }
                try stdout.append(page.stdout)
                try stderr.append(page.stderr)
                let status = try await workspace.sharedGet(SharedTask.self, route,
                    capability: "exec.tasks", revision: scope.revision)
                guard canRead(scope) else { return }
                if status.finished && !page.stdout.hasMore && !page.stderr.hasMore &&
                    stdout.offset >= status.stdoutBytes && stderr.offset >= status.stderrBytes {
                    let snapshot = try await workspace.sharedGet(SharedTaskResult.self, route + "/result",
                        capability: "exec.tasks", revision: scope.revision)
                    guard canRead(scope) else { return }
                    result = snapshot
                    error = nil
                    return
                }
                error = nil
            } catch {
                guard canRead(scope) else { return }
                self.error = error.localizedDescription
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func canRead(_ scope: SharedTaskServiceScope) -> Bool {
        !Task.isCancelled && scope == SharedTaskServiceScope(workspace) &&
            (!readOnly || (workspace.isPresentedService && workspace.supportsShared("exec.tasks")))
    }

    private var route: String { "/tasks/" + DaemonSettings.pathSegment(row.id) }

    private func stop() {
        guard !readOnly, !stopping, !row.finished else { return }
        let revision = workspace.hostRevision
        stopping = true
        Task {
            defer { stopping = false }
            do {
                _ = try await workspace.sharedPost(SharedTask.self, route + "/stop",
                    capability: "exec.tasks", revision: revision)
            } catch { self.error = error.localizedDescription }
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
                if let phase = row.phase {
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
                        if let phase = transfer.phase {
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
