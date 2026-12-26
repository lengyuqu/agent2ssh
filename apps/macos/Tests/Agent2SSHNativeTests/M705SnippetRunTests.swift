import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M705SnippetRunTests {
    @Test func filtersCombineAndSelectionSurvivesSearch() {
        let workspace = Workspace(daemon: nil)
        let api = Host(name: "api", host: "example.test", tags: ["web"], group: "production")
        let db = Host(name: "db", host: "example.test", tags: ["data"], group: "production")
        let staging = Host(name: "api-staging", host: "example.test", tags: ["web"], group: "staging")
        workspace.seedForTest(hosts: [api, db, staging], capabilities: ["snippets.params", "exec.bound_routes"])
        let model = SnippetRunModel(workspace: workspace, snippet: .init(name: "read", command: "pwd", description: nil))
        model.group = "production"
        model.tag = "web"
        model.query = "api"
        #expect(model.visibleHosts.map(\.name) == ["api"])
        model.selectVisible()
        model.group = nil
        model.query = "staging"
        model.selectVisible()
        #expect(model.selected == ["api", "api-staging"])
        #expect(model.canPreview)
    }

    @Test func olderDaemonKeepsSingleSelectionAndServiceSwitchExpiresDraft() {
        let workspace = Workspace(daemon: nil)
        let hosts = [Host(name: "first", host: "one.test"), Host(name: "second", host: "two.test")]
        workspace.seedForTest(hosts: hosts, capabilities: ["snippets.params"])
        let model = SnippetRunModel(workspace: workspace, snippet: .init(name: "read", command: "pwd", description: nil))
        model.setSelected(true, alias: "first")
        model.setSelected(true, alias: "second")
        #expect(model.selected == ["second"])
        #expect(model.canPreview)
        workspace.seedForTest(hosts: hosts, capabilities: ["snippets.params"])
        #expect(!model.canPreview)
    }

    @Test func retryRequiresExplicitEvidence() {
        let beforeDispatch = ExecFailureEvidence(dispatched: false, outcomeUnknown: false)
        let afterDispatch = ExecFailureEvidence(dispatched: true, outcomeUnknown: true)
        #expect(SnippetHostOutcome.received(.init(host: "poc", result: nil, error: "failed",
                                                 errorDetails: beforeDispatch)).retryable)
        #expect(!SnippetHostOutcome.received(.init(host: "poc", result: nil, error: "lost",
                                                  errorDetails: afterDispatch)).retryable)
        #expect(!SnippetHostOutcome.received(.init(host: "poc", result: nil, error: "ambiguous")).retryable)
        #expect(!SnippetHostOutcome.unconfirmed("lost").retryable)
        #expect(!SnippetHostOutcome.refused("refused").retryable)
    }
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M705_REGISTRY"] != nil,
                "Run scripts/m7-05-live.py --app …"))
@MainActor
struct M705SnippetLiveTests {
    @Test func sameAliasesOnlyRunOnTheSelectedDaemonAndRetryOnlyTheFailure() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = try #require(env["AGENT2SSH_M705_ROOT"])
        let registry = try #require(env["AGENT2SSH_M705_REGISTRY"])
        let settings = try DaemonSettings(environment: env)
        let base = URL(fileURLWithPath: root, isDirectory: true)
        guard root.hasPrefix("/private/tmp/a5-"), settings.baseURL.host == "127.0.0.1",
              settings.baseURL.port != 7722,
              settings.directory.resolvingSymlinksInPath().path
                == base.appending(path: "local/profile").resolvingSymlinksInPath().path
        else { throw DaemonError(message: "M7-05 live tests require both isolated loopback services.") }

        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        let deadline = ContinuousClock.now + .seconds(12)
        while !workspace.supportsShared("snippets.params") || !workspace.hostsLoaded {
            guard ContinuousClock.now < deadline else {
                throw DaemonError(message: "The local fixture workspace was unavailable: \(workspace.status)")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let remote = try await workspace.remoteWorkspace(alias: "qa-peer", registry: registry)
        defer { remote.stop() }
        let localFiles = base.appending(path: "local/files")
        let peerFiles = base.appending(path: "peer/files")
        try await exercise(workspace, files: localFiles, other: peerFiles, existingOther: 0, label: "local")
        try await exercise(remote, files: peerFiles, other: localFiles, existingOther: 3, label: "peer")
        print("PASS Swift snippet model on local and bound remote services: zero-write preview, stale parameter and host guards, two dispatches and one confirmed failure retry")
        let lost = try await workspace.remoteWorkspace(alias: "qa-lost", registry: registry)
        defer { lost.stop() }
        let snippets = try await lost.sharedGet([Snippet].self, "/snippets", capability: "snippets.params",
                                                revision: lost.hostRevision)
        let snippet = try #require(snippets.first { $0.name == "M7 lost receipt" })
        let model = SnippetRunModel(workspace: lost, snippet: snippet)
        model.setSelected(true, alias: "poc")
        await model.preview()
        let lostPlan = try #require(model.currentPlan)
        await model.submit(lostPlan)
        guard case .unconfirmed = model.outcomes["poc"] else {
            Issue.record("The missing reply must not be classified as a confirmed failure.")
            return
        }
        #expect(!model.canPreview)
        #expect(model.retryable.isEmpty)
        await model.submit(lostPlan)
        let lostMarkers = try String(contentsOf: peerFiles.appending(path: "lost-events"), encoding: .utf8)
        #expect(lostMarkers == "lost-once\n")
    }

    private func exercise(_ workspace: Workspace, files: URL, other: URL,
                          existingOther: Int, label: String) async throws {
        let snippets = try await workspace.sharedGet([Snippet].self, "/snippets", capability: "snippets.params",
                                                    revision: workspace.hostRevision)
        let snippet = try #require(snippets.first { $0.name == "M7 shared snippet" })
        let model = SnippetRunModel(workspace: workspace, snippet: snippet)
        model.group = "qa"
        model.query = "poc"
        model.selectVisible()
        #expect(model.selected == ["poc", "poc-b"])
        #expect(model.canPreview)
        let risk = try await workspace.checkRisk(.init(command: snippet.command, host: "poc"))
        #expect(!risk.riskLevel.isEmpty)
        await model.preview()
        let obsoleteParameters = try #require(model.currentPlan, "Preview failed on \(label): \(model.error ?? "")")
        #expect(obsoleteParameters.command.contains("\(label)-default"))
        #expect(markers(files).isEmpty)
        model.params["marker"] = "\(label)-override"
        await model.submit(obsoleteParameters)
        #expect(markers(files).isEmpty)

        await model.preview()
        let obsoleteHosts = try #require(model.currentPlan)
        model.setSelected(false, alias: "poc-b")
        await model.submit(obsoleteHosts)
        #expect(markers(files).isEmpty)

        model.setSelected(true, alias: "poc-b")
        await model.preview()
        let plan = try #require(model.currentPlan)
        #expect(plan.routes.map(\.host.name) == ["poc", "poc-b"])
        #expect(plan.command.contains("\(label)-override"))
        #expect(markers(files).isEmpty && markers(other).count == existingOther)
        try await refuseChangedRoute(model: model, plan: plan, files: files)
        #expect(markers(files).isEmpty && model.attempted.isEmpty)
        await model.preview()
        let verified = try #require(model.currentPlan)
        await model.submit(verified)
        #expect(markers(files) == ["\(label)-override", "\(label)-override"], Comment(rawValue: model.error ?? ""))
        #expect(markers(other).count == existingOther)
        #expect(model.outcomes.count == 2)
        let failed = try #require(model.retryable.first)
        #expect(model.retryable.count == 1)
        switch model.outcomes[failed] {
        case .received(let row): #expect(row.result?.exitCode == 1)
        default: Issue.record("An explicit exit code is required for a confirmed failure.")
        }
        try FileManager.default.removeItem(at: files.appending(path: "won"))
        await model.preview()
        let retry = try #require(model.currentPlan)
        #expect(retry.routes.map(\.host.name) == [failed])
        #expect(markers(files).count == 2)
        await model.submit(retry)
        #expect(markers(files) == Array(repeating: "\(label)-override", count: 3))
        #expect(markers(other).count == existingOther)
        #expect(model.retryable.isEmpty)
        await model.submit(retry)
        #expect(markers(files).count == 3)
    }

    private func refuseChangedRoute(model: SnippetRunModel, plan: SnippetRunPlan, files: URL) async throws {
        let config = files.deletingLastPathComponent().appending(path: "profile/hosts.json")
        let original = try Data(contentsOf: config)
        let raw = try JSONSerialization.jsonObject(with: original)
        var document = try #require(raw as? [String: Any])
        var hosts = try #require(document["hosts"] as? [[String: Any]])
        let index = try #require(hosts.firstIndex { $0["name"] as? String == "poc-b" })
        hosts[index]["port"] = 1
        document["hosts"] = hosts
        try JSONSerialization.data(withJSONObject: document).write(to: config, options: .atomic)
        do {
            await model.submit(plan)
            try original.write(to: config, options: .atomic)
        } catch {
            try? original.write(to: config, options: .atomic)
            throw error
        }
    }

    private func markers(_ files: URL) -> [String] {
        let data = try? String(contentsOf: files.appending(path: "events"), encoding: .utf8)
        return data?.split(separator: "\n").map(String.init) ?? []
    }
}
