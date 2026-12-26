import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
@Suite("Isolated remote daemon CLI")
struct RemoteDaemonLiveTests {
    private nonisolated static let fixtureRoot = ProcessInfo.processInfo.environment["AGENT2SSH_F49_ROOT"]

    @Test(.enabled(if: RemoteDaemonLiveTests.fixtureRoot != nil))
    func refreshExecuteAndApplyRemoteApprovalAndScope() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(Self.fixtureRoot), isDirectory: true)
        let address = try #require(env["AGENT2SSH_F49_REMOTE_ADDR"])
        let admin = try #require(env["AGENT2SSH_F49_ADMIN"])
        let cli = try #require(RemoteDaemonCLI.bundled(environment: env))
        let model = RemoteDaemonPanelStore(cli: cli)
        #expect(!model.loaded)
        await model.read(.catalog)
        #expect(model.localService?.connected == true)
        #expect(model.remoteServices.map(\.alias) == ["fixture-remote"])
        model.selectService("fixture-remote")
        #expect(model.service?.canExecute == true)
        await model.read(.summary)
        #expect(model.summary?.connected == true)
        #expect(model.summary?.hostCount == 1)
        await model.read(.diagnostics)
        #expect(model.diagnostics?.checks.contains { $0.name == "TLS handshake" && $0.status == .warning } == true)
        await model.read(.hosts)
        #expect(model.hostProfiles?.map(\.name) == ["poc"])
        model.selectHost("poc")

        let marker = root.appending(path: "exec-count")
        model.command = "printf 'count\\n' >> exec-count; printf 'remote-out\\n'; printf 'remote-err\\n' >&2; exit 7"
        model.preview()
        let plan = try #require(model.pending)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        async let first: Void = model.confirm(plan.id)
        await model.confirm(plan.id)
        await first
        let completed = try #require(model.receipt)
        #expect(completed.result.status == .completed(7))
        #expect(completed.result.stdout == "remote-out\n")
        #expect(completed.result.stderr == "remote-err\n")
        #expect(try String(contentsOf: marker, encoding: .utf8) == "count\n")

        for command in ["echo A2S_SCOPE_CLIENT", "echo A2S_SCOPE_SERVER"] {
            model.command = command
            model.preview()
            await model.confirm(try #require(model.pending).id)
            #expect(model.receipt?.result.status == .refused(.scope))
            #expect(model.receipt?.result.stdout.isEmpty == true)
        }

        model.command = "echo A2S_POC_ALLOW"
        model.preview()
        let approvalPlan = try #require(model.pending)
        let liveSubmission = Task { await model.confirm(approvalPlan.id) }
        let approval = try await pendingApproval(address: address, token: admin, command: approvalPlan.command)
        #expect(approval.host == "poc")
        try await approve(approval, address: address, token: admin)
        await liveSubmission.value
        #expect(model.receipt?.result.status == .completed(0))
        #expect(model.receipt?.result.stdout == "A2S_POC_ALLOW\n")

        model.command = "echo A2S_POC_DENY"
        model.preview()
        let rejectedPlan = try #require(model.pending)
        let rejectedSubmission = Task { await model.confirm(rejectedPlan.id) }
        let rejected = try await pendingApproval(address: address, token: admin, command: rejectedPlan.command)
        try await reject(rejected, address: address, token: admin)
        await rejectedSubmission.value
        #expect(model.receipt?.result.status == .refused(.approvalRejected))

        let localAudit = root.appending(path: "local/audit.jsonl")
        let records = (try? String(contentsOf: localAudit, encoding: .utf8)) ?? ""
        #expect(!records.contains("A2S_POC_"))
        #expect(!records.contains("exec-count"))
    }

    private struct Approval: Decodable {
        let id: UUID
        let command: String
        let host: String
        let status: String
    }

    private func pendingApproval(address: String, token: String, command: String) async throws -> Approval {
        for _ in 0..<50 {
            let data = try await request("GET", "/approvals", address: address, token: token)
            let approvals = try JSONDecoder().decode([Approval].self, from: data)
            if let match = approvals.first(where: { $0.command == command && $0.status == "pending" }) { return match }
            try await Task.sleep(for: .milliseconds(60))
        }
        throw RemoteDaemonIssue.timedOut
    }

    private func approve(_ approval: Approval, address: String, token: String) async throws {
        _ = try await request("POST", "/approvals/\(approval.id)/approve", address: address, token: token)
    }

    private func reject(_ approval: Approval, address: String, token: String) async throws {
        _ = try await request("POST", "/approvals/\(approval.id)/reject", address: address, token: token)
    }

    private func request(_ method: String, _ path: String, address: String, token: String) async throws -> Data {
        let url = try #require(URL(string: "http://\(address)\(path)"))
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        try #require((200..<300).contains(http.statusCode))
        return data
    }
}
