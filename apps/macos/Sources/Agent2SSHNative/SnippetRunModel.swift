import Foundation
import Observation

struct SnippetRunRequest: Encodable, Sendable, Equatable {
    let name: String
    let hosts: [String]
    let params: [String: String]
    let preview: Bool
    let expectedSnippet: Snippet
    let source = "native"
    var force = false
    var expectedRoutes: [RemoteEditorRoutePayload]? = nil
}

struct SnippetResolution: Decodable, Sendable {
    let snippet: Snippet
    let command: String
}

struct SnippetRunResult: Decodable, Sendable {
    let runId: UUID
    let result: ExecMultiBatchResult
}

struct SnippetRunPlan: Identifiable {
    let id = UUID()
    let input: SnippetRunRequest
    let routes: [SharedHostRoute]
    let command: String
}

enum SnippetHostOutcome {
    case received(ExecMultiResult)
    case unconfirmed(String)
    case refused(String)

    var retryable: Bool {
        guard case .received(let row) = self else { return false }
        if row.errorDetails?.outcomeUnknown == true { return false }
        if let exitCode = row.result?.exitCode { return exitCode != 0 }
        return row.error != nil && row.errorDetails?.dispatched == false
            && row.errorDetails?.outcomeUnknown == false
    }
}

@MainActor @Observable
final class SnippetRunModel {
    let workspace: Workspace
    let snippet: Snippet
    let revision: UUID?
    let instance: UUID
    let service: String?
    var selected: Set<String> { didSet { if selected != oldValue { plan = nil } } }
    var params: [String: String] { didSet { if params != oldValue { plan = nil } } }
    var force = false { didSet { if force != oldValue { plan = nil } } }
    var query = ""
    var group: String?
    var tag: String?
    private(set) var plan: SnippetRunPlan?
    private(set) var busy = false
    private(set) var attempted: [SharedHostRoute] = []
    var retrySelection: Set<String> = [] { didSet { if retrySelection != oldValue { plan = nil } } }
    private(set) var outcomes: [String: SnippetHostOutcome] = [:]
    private(set) var error: String?

    init(workspace: Workspace, snippet: Snippet) {
        self.workspace = workspace
        self.snippet = snippet
        revision = workspace.hostRevision
        instance = workspace.instanceToken
        service = workspace.remoteServiceName
        selected = Set([workspace.selected].compactMap { $0 })
        params = Dictionary((snippet.params ?? []).compactMap { parameter in
            parameter.default.map { (parameter.name, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    var groups: [String] { Set(workspace.hosts.map { $0.group ?? "default" }).sorted() }
    var tags: [String] { Set(workspace.hosts.flatMap { $0.tags ?? [] }).sorted() }
    var visibleHosts: [Host] {
        ExecutionHostFilter.filter(hosts: workspace.hosts, groups: workspace.hostGroups,
                                   query: query, group: group, tag: tag)
    }

    func groupName(_ id: String) -> String {
        let name = workspace.hostGroups.first { $0.id == id }?.name
        return id == "default" && (name == nil || name == "Default") ? L("默认分组") : (name ?? id)
    }

    var supportsBoundRoutes: Bool {
        service != nil ? workspace.remoteOperationsSupported
            : workspace.hasSharedCapability("exec.bound_routes")
    }

    var canSelectMultiple: Bool { supportsBoundRoutes }

    var isCurrentService: Bool {
        revision != nil && revision == workspace.hostRevision && instance == workspace.instanceToken
            && service == workspace.remoteServiceName && workspace.supportsShared("snippets.params")
    }

    var canEdit: Bool { !busy && attempted.isEmpty && isCurrentService }
    var retryable: [String] {
        attempted.map(\.host.name).filter { outcomes[$0]?.retryable == true }
    }

    private var input: (request: SnippetRunRequest, routes: [SharedHostRoute])? {
        let hosts = attempted.isEmpty ? selected.sorted() : retryable.filter { retrySelection.contains($0) }
        guard isCurrentService, !hosts.isEmpty, supportsBoundRoutes || hosts.count == 1,
              (snippet.params ?? []).allSatisfy({ parameter in
                  !parameter.required || params[parameter.name]?.isEmpty == false
              })
        else { return nil }
        let routes = hosts.compactMap(workspace.sharedHostRoute)
        guard routes.count == hosts.count, routes.allSatisfy({ current in
            attempted.isEmpty || attempted.contains { sameRoute($0, current) }
        }) else { return nil }
        let request = SnippetRunRequest(name: snippet.name, hosts: hosts, params: params,
                                        preview: true, expectedSnippet: snippet, force: service == nil && force,
                                        expectedRoutes: supportsBoundRoutes ? routes.map(RemoteEditorRoutePayload.init) : nil)
        return (request, routes)
    }

    var canPreview: Bool { !busy && input != nil }
    var currentPlan: SnippetRunPlan? {
        guard let plan, let input, plan.input == input.request,
              zip(plan.routes, input.routes).allSatisfy(sameRoute) else { return nil }
        return plan
    }

    func isSelected(_ alias: String) -> Bool { selected.contains(alias) }

    func setSelected(_ isSelected: Bool, alias: String) {
        guard canEdit else { return }
        if isSelected {
            if canSelectMultiple { selected.insert(alias) }
            else { selected = [alias] }
        } else {
            selected.remove(alias)
        }
    }

    func selectVisible() {
        guard canEdit, canSelectMultiple else { return }
        selected.formUnion(visibleHosts.map(\.name).filter { workspace.sharedHostRoute($0) != nil })
    }

    private func sameRoute(_ first: SharedHostRoute, _ second: SharedHostRoute) -> Bool {
        first.profiles == second.profiles && first.proxies == second.proxies
    }

    func preview() async {
        guard !busy, let input else { return }
        busy = true
        plan = nil
        error = nil
        defer { busy = false }
        do {
            try await workspace.verifySharedHostRoutes(input.routes, revision: revision, strict: true)
            let response = try await workspace.sharedPost(SnippetResolution.self, "/snippets/run",
                capability: "snippets.params", revision: revision, body: input.request)
            guard let current = self.input, current.request == input.request,
                  zip(current.routes, input.routes).allSatisfy(sameRoute), response.snippet == snippet
            else { throw DaemonError(message: L("片段预览已失效，请重新核对目标、服务和参数。")) }
            plan = SnippetRunPlan(input: input.request, routes: input.routes, command: response.command)
        } catch { self.error = error.localizedDescription }
    }

    func submit(_ confirmed: SnippetRunPlan) async {
        guard !busy, currentPlan?.id == confirmed.id else {
            if !busy { error = L("片段预览已失效，请重新核对目标、服务和参数。") }
            return
        }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await workspace.verifySharedHostRoutes(confirmed.routes, revision: revision, strict: true)
            guard currentPlan?.id == confirmed.id else {
                throw DaemonError(message: L("片段预览已失效，请重新核对目标、服务和参数。"))
            }
        } catch {
            plan = nil
            self.error = error.localizedDescription
            return
        }

        plan = nil
        if attempted.isEmpty { attempted = confirmed.routes }
        let input = confirmed.input
        let request = SnippetRunRequest(name: input.name, hosts: input.hosts, params: input.params,
                                        preview: false, expectedSnippet: input.expectedSnippet,
                                        force: input.force, expectedRoutes: input.expectedRoutes)
        defer {
            retrySelection.subtract(request.hosts)
            retrySelection.formUnion(request.hosts.filter { outcomes[$0]?.retryable == true })
        }
        do {
            let receipt = try await workspace.sharedPost(SnippetRunResult.self, "/snippets/run",
                capability: "snippets.params", revision: revision, body: request, timeout: 600,
                bindLocalInstance: true)
            let rows = Dictionary(grouping: receipt.result.results, by: \.host)
            for host in request.hosts {
                if let matches = rows[host], matches.count == 1, let row = matches.first {
                    outcomes[host] = .received(row)
                } else {
                    outcomes[host] = .unconfirmed(L("服务未返回此主机的唯一结果，执行状态待确认。"))
                }
            }
        } catch {
            self.error = error.localizedDescription
            let refused = (error as? DaemonError)?.kind == .response
            for host in request.hosts {
                outcomes[host] = refused ? .refused(error.localizedDescription) : .unconfirmed(error.localizedDescription)
            }
        }
    }
}
