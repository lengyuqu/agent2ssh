import Foundation

/// The submitting workspace and daemon, independent of which service is visible later.
struct ExecutionServiceBinding: Equatable, Sendable {
    let alias: String?
    let workspaceInstance: UUID
    let daemonInstance: String?
    let revision: UUID?

    @MainActor init(_ workspace: Workspace) {
        alias = workspace.remoteServiceName
        workspaceInstance = workspace.instanceToken
        daemonInstance = workspace.daemonHealth?.instanceId
        revision = workspace.hostRevision
    }
}

struct ExecutionRunTrace: Equatable, Sendable {
    let service: ExecutionServiceBinding?
    let source: String?
    let routes: [String: RemoteEditorRoutePayload]

    static let unbound = Self(service: nil, source: nil, routes: [:])

    var serviceAlias: String? { service?.alias }

    func reference(id: UUID, host: String) -> AgentOperationReference {
        AgentOperationReference(kind: .localRun, id: id.uuidString, service: serviceAlias,
                                host: host, source: source)
    }

    func batchReference(id: UUID, targets: [String]) -> AgentOperationReference {
        AgentOperationReference(kind: .localRun, id: id.uuidString, service: serviceAlias,
                                host: "", source: source, hosts: targets)
    }
}

enum ExecutionBatchEvidence {
    /// Association comes from this response's explicit target IDs. An ambiguous
    /// row contributes neither a command result nor evidence that a target was skipped.
    static func reconcile(_ response: ExecMultiBatchResult, targets: [String]) -> ExecMultiBatchResult {
        let selected = Set(targets)
        let byHost = Dictionary(grouping: response.results, by: \.host)
        let results = response.results.filter { item in
            guard selected.contains(item.host), byHost[item.host]?.count == 1 else { return false }
            guard let result = item.result else { return true }
            return item.error == nil && result.host == item.host
        }
        let skipped = results.count == response.results.count
            && response.totalHosts == targets.count
            && response.skipped == targets.count - results.count ? response.skipped : 0
        let successful = results.filter { $0.result?.exitedZero == true }.count
        return ExecMultiBatchResult(results: results, totalHosts: targets.count,
                                    successful: successful, failed: targets.count - successful - skipped,
                                    skipped: skipped, stoppedEarly: response.stoppedEarly,
                                    batchesExecuted: response.batchesExecuted,
                                    totalDurationMs: response.totalDurationMs)
    }

    enum Outcome: Equatable {
        case success
        case nonZeroExit(Int)
        case notExecuted
        case noExitCode
        case unknown

        init(_ row: BatchResultRow) {
            if row.skipped || row.failureEvidence?.dispatched == false {
                self = .notExecuted
            } else if let result = row.result {
                self = result.exitCode.map { $0 == 0 ? .success : .nonZeroExit($0) } ?? .noExitCode
            } else {
                self = .unknown
            }
        }

        var hasNonZeroExit: Bool {
            if case .nonZeroExit = self { return true }
            return false
        }

        var isUnknown: Bool { self == .unknown || self == .noExitCode }
    }
}
