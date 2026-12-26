import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor struct AuditMaintenanceTests {
    @Test func frozenDirectoryUsesTheSamePhysicalPathAsTheCLI() {
        #expect(AuditMaintenancePlan.canonicalDirectory("/tmp") == "/private/tmp")
        #expect(AuditMaintenancePlan.canonicalDirectory("/private/tmp/") == "/private/tmp")
        #expect(AuditMaintenancePlan.canonicalDirectory("relative") == nil)
        #expect(AuditMaintenancePlan.canonicalDirectory("/tmp/absent-" + UUID().uuidString) == nil)
    }

    private func plan(_ action: AuditMaintenanceAction) -> AuditMaintenancePlan {
        AuditMaintenancePlan(action: action, configDirectory: "/private/tmp/synthetic audit profile",
                             revision: UUID(), workspaceInstance: UUID())
    }

    @Test func cancelAndAnUnrecognizedConfirmationPerformZeroWrites() async {
        let controller = AuditMaintenanceController()
        let clear = plan(.clear)
        controller.prepare(clear)
        controller.cancel()
        await controller.confirm(clear.id) { _ in
            Issue.record("Cancellation wrote to the audit profile")
            return AuditMaintenanceReply(ok: true, changed: true)
        }
        controller.prepare(clear)
        await controller.confirm(UUID()) { _ in
            Issue.record("Another confirmation ID wrote to the audit profile")
            return AuditMaintenanceReply(ok: true, changed: true)
        }
        #expect(controller.plan == clear)
        #expect(controller.notice == nil)
    }

    @Test func actionsUseDistinctFixedArgumentsAndReportEmptyActiveLogAsANoOp() async {
        let controller = AuditMaintenanceController()
        let rotate = plan(.rotate)
        let clear = plan(.clear)
        #expect(Array(rotate.arguments.prefix(2)) == ["audit-maintenance", "rotate"])
        #expect(Array(clear.arguments.prefix(2)) == ["audit-maintenance", "clear"])
        #expect(Array(rotate.arguments.dropFirst(2)) == [
            "--expected-config-dir", rotate.configDirectory, "--confirm", "--json",
        ])
        controller.prepare(rotate)
        await controller.confirm(rotate.id) {
            #expect($0 == rotate)
            return AuditMaintenanceReply(ok: true, changed: false)
        }
        #expect(controller.notice == AuditMaintenanceAction.rotate.result(changed: false))
        #expect(!controller.failed)
        #expect(!controller.busy)
    }

    @Test func unknownOutcomeConsumesTheConfirmationAndNeverReplays() async {
        let controller = AuditMaintenanceController()
        let clear = plan(.clear)
        controller.prepare(clear)
        var applications = 0
        await controller.confirm(clear.id) { _ in
            applications += 1
            throw DaemonError(message: "fixture dropped reply", kind: .resultUnknown)
        }
        await controller.confirm(clear.id) { _ in
            applications += 1
            return AuditMaintenanceReply(ok: true, changed: true)
        }
        #expect(applications == 1)
        #expect(controller.plan == nil)
        #expect(controller.failed)
        #expect(controller.notice != nil)
    }
}
