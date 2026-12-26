import Foundation
import Testing
@testable import Agent2SSHNative

struct LocalMaintenanceTests {
    @Test func restoreReviewUsesOnlyLocalHelperAndOriginalRevision() async throws {
        let cli = try maintenance { arguments in
            let prefix = ["config-repair", "--restore-pair", "2", "--review-json"]
            let confirming = arguments.contains("--confirm")
            #expect(arguments == (confirming ? prefix + ["--confirm", "--expected-revision", "before"] : prefix))
            let value = #"{"index":2,"pair":{"index":2,"created_at":471,"secrets_generation":7},"hosts_pair_exists":true,"secrets_pair_exists":true,"hashes_match":true,"has_pending_commit":false}"#
            return reply(value, applied: confirming)
        }
        let plan = try await cli.preview(.restore(2))
        #expect(plan.preview.canApply)
        try await cli.apply(plan)
    }

    @Test(arguments: [nil, false, true] as [Bool?])
    func discardRequiresPositiveReplayAssessment(_ canDiscard: Bool?) async throws {
        let cli = try maintenance { arguments in
            let confirming = arguments.contains("--confirm")
            if confirming { #expect(canDiscard == true) }
            let field = canDiscard.map { ",\"can_discard\":\($0)" } ?? ""
            return reply(#"{"has_pending":true,"tmp_exists":false,"orphan_accounts":["synthetic"]"# + field + "}",
                         applied: confirming)
        }
        let plan = try await cli.preview(.discard)
        #expect(plan.preview.canApply == (canDiscard == true))
        if canDiscard == true {
            try await cli.apply(plan)
        } else {
            await #expect(throws: LocalMaintenanceIssue.unavailable) { try await cli.apply(plan) }
        }
    }

    @Test func cleanupBindsPreviewAtEqualCountsAndRedactsPrivateDetail() async throws {
        let cli = try maintenance { arguments in
            let prefix = ["approvals", "clean", "--review-json"]
            if arguments.contains("--dry-run") {
                #expect(arguments == prefix + ["--dry-run"])
                return reply(#"{"dropped":1,"kept":4}"#)
            }
            #expect(arguments == prefix + ["--expected-revision", "before"])
            return .init(exitStatus: 1, stdout: Data(),
                         stderr: Data("approvals changed since preview; review again /secret/fixture.txt".utf8))
        }
        let plan = try await cli.preview(.clean)
        #expect(plan.preview.canApply)
        await #expect(throws: LocalMaintenanceIssue.changed) { try await cli.apply(plan) }
        #expect(!LocalMaintenanceIssue.changed.message.contains("fixture.txt"))
    }

    @Test func validationAndUnsupportedHelperDoNotInvokeTheDaemon() async throws {
        let cli = try maintenance { arguments in
            if arguments.first == "config-repair" {
                return .init(exitStatus: 2, stdout: Data(), stderr: Data())
            }
            #expect(arguments == ["policy", "validate", "--json", "--path", "/private/tmp/Policy file.json"])
            return .init(exitStatus: 0, stdout: Data(
                #"{"valid":true,"risk_rules":{"blocked":1,"high":2,"medium":3},"approval_policies":4}"#.utf8),
                         stderr: Data())
        }
        let result = try await cli.validatePolicy(path: URL(fileURLWithPath: "/private/tmp/Policy file.json"))
        #expect(result.approvalPolicies == 4 && result.riskRules.medium == 3)
        await #expect(throws: LocalMaintenanceIssue.unsupported) { _ = try await cli.preview(.discard) }
    }

    private func maintenance(
        _ response: @escaping @Sendable ([String]) -> RemoteDaemonProcessResult
    ) throws -> LocalMaintenanceCLI {
        let environment = ["AGENT2SSH_CONFIG_DIR": "/private/tmp/fixture",
                           "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:19812",
                           "AGENT2SSH_NATIVE_CLI": "/bin/echo", "COMPLETE": "bash"]
        let helper = DaemonManagementCLI(
            settings: try DaemonSettings(environment: environment), environment: environment,
            runner: .init { executable, arguments, environment, _ in
                #expect(executable.path == "/bin/echo")
                #expect(environment["AGENT2SSH_CONFIG_DIR"] == "/private/tmp/fixture")
                #expect(environment["COMPLETE"] == nil)
                #expect(!arguments.contains("--daemon"))
                return response(arguments)
            })
        return LocalMaintenanceCLI(helper: helper)
    }
}

private func reply(_ payload: String, applied: Bool = false) -> RemoteDaemonProcessResult {
    let response = #"{"revision":"before","applied":"# + String(applied) + #","preview":"# + payload + "}"
    return .init(exitStatus: 0, stdout: Data(response.utf8), stderr: Data())
}
