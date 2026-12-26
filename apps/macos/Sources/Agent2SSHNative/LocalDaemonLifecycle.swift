import Foundation
import Observation

@MainActor @Observable
final class LocalDaemonLifecycle {
    struct Confirmation: Identifiable {
        let id = UUID()
        let action: LocalDaemonAction
        let binding: LocalDaemonBinding
        let workspaceInstance: UUID
    }

    private let cli: DaemonManagementCLI?
    private(set) var status: LocalDaemonStatus?
    private(set) var confirmation: Confirmation?
    private(set) var outcome: LocalDaemonReceipt.Outcome?
    private(set) var error: DaemonManagementIssue?
    private(set) var busy = false
    private var needsExplicitRefresh = false

    init(cli: DaemonManagementCLI? = DaemonManagementCLI.bundled()) {
        self.cli = cli
    }

    var canControl: Bool {
        !busy && !needsExplicitRefresh && confirmation == nil && status?.binding != nil
    }

    func refresh() async {
        guard !busy else { return }
        confirmation = nil
        outcome = nil
        busy = true
        defer { busy = false }
        await readStatus()
        needsExplicitRefresh = status == nil
    }

    func prepare(_ action: LocalDaemonAction, workspaceInstance: UUID) {
        guard canControl, let binding = status?.binding else { return }
        confirmation = Confirmation(action: action, binding: binding, workspaceInstance: workspaceInstance)
    }

    func cancel() {
        confirmation = nil
    }

    func submit(_ planID: UUID, workspaceInstance: UUID) -> Task<LocalDaemonReceipt?, Never>? {
        guard !busy, let plan = confirmation, plan.id == planID else { return nil }
        confirmation = nil
        guard plan.workspaceInstance == workspaceInstance, status?.binding == plan.binding, let cli else {
            error = .changed
            return nil
        }
        busy = true
        error = nil
        outcome = nil
        return Task { await apply(plan, cli: cli) }
    }

    private func apply(_ plan: Confirmation, cli: DaemonManagementCLI) async -> LocalDaemonReceipt? {
        defer { busy = false }
        do {
            let receipt = try await cli.localApply(plan.action, binding: plan.binding)
            status = receipt.status
            outcome = receipt.outcome
            needsExplicitRefresh = receipt.outcome == .unknown || receipt.status == nil
            return receipt
        } catch let issue as DaemonManagementIssue where issue == .unsupported || issue == .missingHelper {
            error = issue
            status = nil
        } catch {
            // The request may have reached the instance. Re-read state once.
            await readStatus()
            outcome = .unknown
            self.error = nil
            needsExplicitRefresh = true
        }
        return nil
    }

    private func readStatus() async {
        do {
            guard let cli else { throw DaemonManagementIssue.missingHelper }
            status = try await cli.localStatus()
            error = nil
        } catch {
            status = nil
            self.error = error as? DaemonManagementIssue ?? .unavailable
        }
    }
}
