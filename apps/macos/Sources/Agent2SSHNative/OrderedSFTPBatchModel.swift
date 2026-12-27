import Foundation
import Observation

struct OrderedSFTPBatchPreview {
    let revision: UUID
    let instance: String?
    let service: String?
    let routes: [String: SharedHostRoute]
    let items: [OrderedSFTPItem]
    let actions: [OrderedSFTPAction]
    let stopOnError: Bool?
}

@MainActor @Observable
final class OrderedSFTPBatchModel {
    let workspace: Workspace
    let selection: OrderedSFTPSelection?
    private let refreshSelection: () -> Void
    var host = "" { didSet { preview = nil } }
    var stopOnError = true { didSet { preview = nil } }
    var drafts = [OrderedSFTPDraft()] { didSet { preview = nil } }
    var receiptQuery = ""
    private(set) var preview: OrderedSFTPBatchPreview?
    private(set) var submitted: OrderedSFTPBatchPreview?
    private(set) var batchID: UUID?
    private(set) var report: OrderedSFTPReport?
    private(set) var busy = false
    private(set) var error: String?
    private var receiptService: String?

    init(workspace: Workspace, host: String?, checksumPath: String? = nil,
         selection: OrderedSFTPSelection? = nil, refreshSelection: @escaping () -> Void = {}) {
        self.workspace = workspace
        self.selection = selection
        self.refreshSelection = refreshSelection
        self.host = selection?.scope.route.host.name ?? host ?? workspace.hosts.first?.name ?? ""
        if let selection {
            drafts = selection.drafts
        } else if let checksumPath {
            drafts = [OrderedSFTPDraft(action: .checksum, path: checksumPath)]
        }
    }

    static let boundRoute = "sftp.batch.bound_route"

    private var selectionIsCurrent: Bool {
        guard let selection else { return true }
        return workspace.isPresentedService && selection.scope.isCurrent(in: workspace)
    }

    var supportsStop: Bool { workspace.supportsShared("sftp.batch.stop_on_error") }
    var canStart: Bool {
        workspace.canUseIndependentFileTools
            && workspace.supportsShared(Self.boundRoute) && selectionIsCurrent &&
            !busy && batchID == nil && (1...OrderedSFTPRequest.itemLimit).contains(drafts.count)
    }

    var canQuery: Bool {
        guard !busy, workspace.canUseIndependentFileTools, workspace.supportsShared("sftp.batch") else { return false }
        if selection != nil, !workspace.isPresentedService { return false }
        if batchID != nil { return receiptService == workspace.remoteServiceName }
        return UUID(uuidString: receiptQuery) != nil
    }

    func move(_ index: Int, by delta: Int) {
        let destination = index + delta
        guard drafts.indices.contains(index), drafts.indices.contains(destination) else { return }
        drafts.swapAt(index, destination)
    }

    func clearPreview() { preview = nil }

    func prepare() {
        guard canStart, let revision = workspace.hostRevision else { return }
        preview = nil
        error = nil
        var routes: [String: SharedHostRoute] = [:]
        var items: [OrderedSFTPItem] = []
        var bytes = 0
        for (index, draft) in drafts.enumerated() {
            do {
                let alias = draft.host.isEmpty ? host : draft.host
                guard (selection.map { alias == $0.scope.route.host.name } ?? true),
                      let route = routes[alias] ?? workspace.sharedHostRoute(alias) else {
                    throw DaemonError(message: L("请选择主机"))
                }
                let item = try draft.prepare(host: host, route: route)
                routes[alias] = route
                items.append(item)
                bytes += item.contentSize
                guard bytes <= OrderedSFTPRequest.writeBudget else {
                    throw DaemonError(message: L("批次写入数据合计不得超过 10 MiB。"))
                }
            } catch {
                self.error = L("第 \(index + 1) 项") + " · " + error.localizedDescription
                return
            }
        }
        preview = OrderedSFTPBatchPreview(revision: revision, instance: workspace.daemonHealth?.instanceId,
                                          service: workspace.remoteServiceName, routes: routes, items: items,
                                          actions: drafts.map(\.action), stopOnError: supportsStop ? stopOnError : nil)
    }

    func isCurrent(_ plan: OrderedSFTPBatchPreview) -> Bool {
        workspace.hostRevision == plan.revision && workspace.daemonHealth?.instanceId == plan.instance
            && workspace.remoteServiceName == plan.service && workspace.canUseIndependentFileTools
            && workspace.supportsShared(Self.boundRoute) && selectionIsCurrent
            && (plan.stopOnError == nil || supportsStop)
            && plan.routes.allSatisfy { alias, route in
                workspace.sharedHostRoute(alias).map(RemoteEditorRoutePayload.init(route:)) == .init(route: route)
            }
    }

    func submit() async {
        guard canStart, let plan = preview else { return }
        preview = nil
        error = nil
        busy = true
        defer { busy = false }
        do {
            guard isCurrent(plan) else { throw stalePlan }
            try await workspace.verifySharedHostRoutes(Array(plan.routes.values), revision: plan.revision)
            guard isCurrent(plan) else { throw stalePlan }
            try Task.checkCancellation()
            let id = UUID()
            // Set the ID before dispatch. An ambiguous response leaves query as
            // the only operation on this batch.
            batchID = id
            receiptQuery = id.uuidString
            receiptService = plan.service
            submitted = plan
            let received = try await workspace.sharedPost(
                OrderedSFTPReport.self, "/sftp/batch", capability: Self.boundRoute, revision: plan.revision,
                body: OrderedSFTPRequest(batchId: id, items: plan.items, stopOnError: plan.stopOnError),
                timeout: 600)
            try accept(received, id: id)
            if received.finished { refreshSelection() }
        } catch {
            self.error = (error as? DaemonError)?.policyExplanation ?? error.localizedDescription
        }
    }

    func query() async {
        guard canQuery, let id = batchID ?? UUID(uuidString: receiptQuery),
              let revision = workspace.hostRevision else { return }
        let service = workspace.remoteServiceName
        busy = true
        error = nil
        defer { busy = false }
        do {
            let received = try await workspace.sharedGet(
                OrderedSFTPReport.self, "/sftp/batch/" + id.uuidString,
                capability: "sftp.batch", revision: revision)
            guard revision == workspace.hostRevision, service == workspace.remoteServiceName else { throw stalePlan }
            try accept(received, id: id)
            batchID = id
            receiptService = service
            if received.finished { refreshSelection() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func newBatch() {
        guard !busy else { return }
        batchID = nil
        submitted = nil
        report = nil
        receiptQuery = ""
        error = nil
        drafts = selection?.drafts ?? [OrderedSFTPDraft()]
    }

    private func accept(_ received: OrderedSFTPReport, id: UUID) throws {
        guard received.matches(id: id, items: submitted?.items) else {
            throw DaemonError(message: L("批次回执与请求不一致，请按批次 ID 核对。"), kind: .resultUnknown)
        }
        report = received
    }

    private var stalePlan: DaemonError {
        DaemonError(message: L("服务、主机路由或路径已变化，请重新预览。"), code: "route_changed")
    }
}
