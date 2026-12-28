import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M071ConnectionFailureTests {
    @Test func usesCauseSpecificGuidanceAndKeepsTheOriginalError() {
        let samples: [(String, SSHConnectionFailure.Kind)] = [
            ("failed to connect to 127.0.0.1:2222: 127.0.0.1:2222: Connection refused (os error 61)", .refused),
            ("failed to connect to 127.0.0.1:2222: os error 61", .refused),
            ("timed out after 5s", .timeout),
            ("the SSH handshake did not finish within 4000 ms; the peer accepted the TCP connection but never completed the exchange", .timeout),
            ("SSH password authentication failed for 'fixture'", .authentication),
            ("the server rejected these credentials", .authentication),
            ("SSH host fingerprint changed for 127.0.0.1:2222: expected SHA256:old, got SHA256:new", .fingerprint),
            ("failed to connect to 127.0.0.1:2222: os error 610", .unknown),
            ("SOCKS5 proxy authentication failed", .unknown),
            ("unexpected EOF", .unknown)
        ]
        var instructions = Set<String>()
        for (raw, expected) in samples {
            let error = SSHConnectionFailure(raw: raw, traceID: "fixture-request")
            #expect(error.kind == expected)
            #expect(error.title.contains("127.0.0.1") == false)
            #expect(error.details == raw + "\n\n" + L("追踪 ID \("fixture-request")"))
            instructions.insert(error.nextStep)
        }
        #expect(instructions.count == 5)
    }

    @Test func toleratesAbsentTracingAndKeepsServiceFailureDistinct() {
        #expect(SSHConnectionFailure(raw: "fixture").details == "fixture")
        #expect(SSHConnectionFailure(raw: nil).details == nil)
        #expect(SSHConnectionFailure(raw: nil).kind == .unknown)
        #expect(SSHConnectionFailure(raw: "connection refused", serviceUnavailable: true).kind == .serviceUnavailable)
    }

    @Test func editUsesTheFailedPaneAndRejectsAChangedHostOrJump() throws {
        let workspace = Workspace()
        let target = Host(name: "broken", host: "192.0.2.10", jumpHost: "jump")
        let selected = Host(name: "selected", host: "192.0.2.20")
        let jump = Host(name: "jump", host: "192.0.2.30")
        workspace.seedForTest(hosts: [target, selected, jump], capabilities: ["hosts.write"])
        workspace.tabs.viewport = CGSize(width: 900, height: 540)
        let pane = workspace.tabs.insert(target)
        let route = try #require(workspace.sharedHostRoute(target.name))
        pane.recoveryRouteDigest = FileDraftRecord.routeSHA256(route)
        let active = try #require(workspace.tabs.split(selected, direction: .right))
        workspace.selected = selected.name
        pane.close()
        #expect(workspace.tabs.current === active)
        #expect(pane.localTroubleshootingHost(in: workspace) == target)

        var replaced = target
        replaced.port = 2222
        workspace.seedForTest(hosts: [replaced, selected, jump], capabilities: ["hosts.write"])
        #expect(pane.localTroubleshootingHost(in: workspace) == nil)

        var changedJump = jump
        changedJump.host = "192.0.2.40"
        workspace.seedForTest(hosts: [target, selected, changedJump], capabilities: ["hosts.write"])
        #expect(pane.localTroubleshootingHost(in: workspace) == nil)
    }

    @Test func recoveryAndRegisteredServiceCannotEditLocalHosts() throws {
        let workspace = Workspace()
        let host = Host(name: "fixture", host: "192.0.2.10")
        workspace.seedForTest(hosts: [host], capabilities: ["hosts.write"])
        let route = try #require(workspace.sharedHostRoute(host.name))
        let digest = FileDraftRecord.routeSHA256(route)
        let source = Workspace()
        source.tabs.insert(host).recoveryRouteDigest = digest
        let saved = try #require(source.tabs.workDraft())
        try #require(workspace.tabs.restoreWorkDraft(saved))
        let recovered = try #require(workspace.tabs.current)
        #expect(recovered.recoveryIntent != nil)
        #expect(recovered.localTroubleshootingHost(in: workspace) == nil)

        let pane = workspace.tabs.insert(host)
        pane.recoveryRouteDigest = digest
        #expect(pane.localTroubleshootingHost(in: workspace) == host)
        let owner = RemoteWorkflowStore(management: nil)
        workspace.seedRegisteredPresentationForTest(alias: "registered", workflow: owner,
                                                    settingsAllowed: true, trustedTransport: true)
        #expect(workspace.canWriteHosts)
        #expect(pane.localTroubleshootingHost(in: workspace) == nil)
    }
}
