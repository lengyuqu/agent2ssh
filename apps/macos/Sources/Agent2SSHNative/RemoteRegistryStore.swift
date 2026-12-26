import Foundation
import Observation

@MainActor @Observable
final class RemoteRegistryStore {
    struct Plan: Identifiable {
        let id = UUID()
        let revision: String
        let operation: RemoteRegistryEdit.Operation
        let entry: RemoteRegistrySnapshot.Entry?
    }

    private let cli: DaemonManagementCLI?
    private(set) var snapshot: RemoteRegistrySnapshot?
    private(set) var plan: Plan?
    private(set) var busy = false
    private(set) var issue: DaemonManagementIssue?
    private(set) var notice: String?
    private var requiresRefresh = false

    init(cli: DaemonManagementCLI? = DaemonManagementCLI.bundled()) {
        self.cli = cli
    }

    var canEdit: Bool { snapshot != nil && !busy && !requiresRefresh && plan == nil }

    func refresh() async {
        guard !busy else { return }
        plan = nil
        busy = true
        defer { busy = false }
        await readRegistry()
    }

    func prepare(_ operation: RemoteRegistryEdit.Operation, entry: RemoteRegistrySnapshot.Entry? = nil) {
        guard canEdit, let snapshot else { return }
        guard operation == .add || snapshot.entries.contains(where: { $0 == entry }) else { return }
        issue = nil
        notice = nil
        plan = Plan(revision: snapshot.revision, operation: operation, entry: entry)
    }

    func cancel() { plan = nil }

    @discardableResult
    func submit(_ planID: UUID, alias: String, url: String?,
                credential: RemoteRegistryEdit.Credential?, invalidating: () -> Void) -> Task<Void, Never>? {
        guard let plan, planID == plan.id, !busy, let cli, !requiresRefresh,
              snapshot?.revision == plan.revision else { return nil }
        self.plan = nil
        busy = true
        issue = nil
        notice = nil
        let edit = RemoteRegistryEdit(expectedRevision: plan.revision, operation: plan.operation,
                                      originalAlias: plan.entry?.alias, alias: alias,
                                      url: url, credential: credential)
        invalidating()
        return Task {
            defer { busy = false }
            do {
                try await cli.apply(edit)
                await readRegistry()
                if snapshot != nil { notice = L("远程服务配置已保存。刷新服务可查看连接状态。") }
                else { notice = L("配置已写入。请刷新配置列表核对。") }
            } catch let failure as DaemonManagementIssue {
                issue = failure
                if failure == .changed {
                    snapshot = nil
                    requiresRefresh = true
                } else if failure == .unavailable || failure == .writeFailed {
                    await readRegistry()
                    notice = L("远程配置保存结果待确认。请刷新配置列表核对。")
                    requiresRefresh = true
                }
            } catch {
                await readRegistry()
                notice = L("远程配置保存结果待确认。请刷新配置列表核对。")
                requiresRefresh = true
            }
        }
    }

    private func readRegistry() async {
        issue = nil
        notice = nil
        do {
            guard let cli else { throw DaemonManagementIssue.missingHelper }
            snapshot = try await cli.registry()
            requiresRefresh = false
        } catch {
            issue = error as? DaemonManagementIssue ?? .unavailable
            snapshot = nil
            requiresRefresh = true
        }
    }
}
