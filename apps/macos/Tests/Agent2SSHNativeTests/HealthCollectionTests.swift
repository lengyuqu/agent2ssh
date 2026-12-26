import Foundation
import Testing
@testable import Agent2SSHNative

@Suite("Bound SSH health collection")
struct HealthCollectionTests {
    private static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M7_03_FIXTURE"]

    @Test func doctorSummaryDoesNotIncludeReportText() throws {
        let raw = """
        [{"name":"synthetic-private-name","status":"warn","detail":"/synthetic/private-profile"}]
        """
        let report = ServiceDoctorReport(process: .init(exitStatus: 0, stdout: Data(raw.utf8), stderr: Data()), alias: nil)
        #expect(report.output == raw)
        let summary = try #require(report.summary)
        #expect(!summary.contains("private"))
        #expect(report.failure == nil)
        let stderr = "synthetic failure from bundled CLI"
        let failure = ServiceDoctorReport(process: .init(exitStatus: 1, stdout: Data(), stderr: Data(stderr.utf8)), alias: nil)
        #expect(failure.output == stderr)
        #expect(failure.failure != nil)
        #expect(failure.summary == nil)
    }

    @Test(.enabled(if: HealthCollectionTests.fixture != nil)) @MainActor
    func collectsReviewedHostsAndRunsDoctorAgainstLiveServices() async throws {
        struct Fixture: Decodable {
            let localMarkers: String
            let peerMarkers: String
            let peerConfig: String
            let localPort: Int
            let peerPort: Int
        }
        let input = URL(fileURLWithPath: try #require(Self.fixture))
        let fixture = try Daemon.decode(Fixture.self, from: Data(contentsOf: input))

        func count(_ path: String) -> Int {
            (try? String(contentsOfFile: path, encoding: .utf8))?.split(whereSeparator: \.isNewline).count ?? 0
        }

        let daemon = Daemon(settings: try DaemonSettings())
        let health = try await daemon.prepare()
        let revision = try #require(health.revision)
        let local = ServiceMonitorBinding(daemon: daemon, health: health, revision: revision, localRevision: revision)
        let store = ServiceMonitorStore()
        let peer = ServiceMonitorService.remote("qa-peer")
        let limited = ServiceMonitorService.remote("qa-limited")
        let down = ServiceMonitorService.remote("qa-down")
        await store.loadRegistry()
        #expect(Set(store.registry?.entries.map(\.alias) ?? []) == ["qa-peer", "qa-limited", "qa-down"])

        store.select(peer, enabled: true)
        store.select(limited, enabled: true)
        await store.refresh(local)
        #expect(store.records[.local]?.sample?.snapshot.value?.isAbsent == true)
        #expect(store.records[peer]?.sample?.snapshot.value?.isAbsent == true)
        let localTargets = try await store.collectionOptions(.local, local: local)
        let peerTargets = try await store.collectionOptions(peer, local: local)
        #expect(localTargets.targets.first(where: { $0.id == "poc" })?.route.host.port == fixture.localPort)
        #expect(peerTargets.targets.first(where: { $0.id == "poc" })?.route.host.port == fixture.peerPort)
        do {
            _ = try await store.collectionOptions(limited, local: local)
            Issue.record("A host-restricted registry can prepare collection")
        } catch HealthCollectionIssue.refused {
            // Read access does not authorize collection.
        }
        #expect(throws: HealthCollectionIssue.self) { try localTargets.plan(hosts: [], timeout: 5) }
        #expect(throws: HealthCollectionIssue.self) { try localTargets.plan(hosts: ["poc"], timeout: 0) }
        #expect(throws: HealthCollectionIssue.self) { try localTargets.plan(hosts: ["poc"], timeout: 121) }
        #expect(throws: HealthCollectionIssue.self) { try localTargets.plan(hosts: ["absent"], timeout: 5) }
        let localPlan = try localTargets.plan(hosts: ["poc", "auth-failure-timeout-alias"], timeout: 5)
        let peerPlan = try peerTargets.plan(hosts: ["poc", "poc-b"], timeout: 1)

        // Reading, editing selections and reviewing plans must not dispatch SSH.
        await store.refresh(local)
        #expect(count(fixture.localMarkers) == 0)
        #expect(count(fixture.peerMarkers) == 0)
        await store.collect(localPlan, local: local)
        guard case .collected(let localResult)? = store.collection[.local] else {
            Issue.record("No local collection receipt: \(String(describing: store.collection[.local]))")
            return
        }
        #expect(localResult.hosts?.first(where: { $0.host == "poc" })?.reachable == true)
        let failure = try #require(localResult.hosts?.first(where: { $0.host == "auth-failure-timeout-alias" }))
        #expect(!failure.reachable && failure.error != nil)
        #expect(failure.statusLabel == L("不可达"), Comment(rawValue: failure.error ?? ""))
        #expect(count(fixture.localMarkers) == 1)
        #expect(count(fixture.peerMarkers) == 0)

        // Deselecting the target before confirmation discards its action.
        store.select(peer, enabled: false)
        await store.collect(peerPlan, local: local)
        #expect(store.collection[peer] == nil && count(fixture.peerMarkers) == 0)
        store.select(peer, enabled: true)

        // Change one route at the selected service after reviewing its plan.
        let configPath = URL(fileURLWithPath: fixture.peerConfig)
        let original = try Data(contentsOf: configPath)
        var config = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var hosts = try #require(config["hosts"] as? [[String: Any]])
        let index = try #require(hosts.firstIndex(where: { $0["name"] as? String == "poc-b" }))
        hosts[index]["port"] = fixture.localPort
        config["hosts"] = hosts
        try JSONSerialization.data(withJSONObject: config).write(to: configPath, options: .atomic)
        await store.collect(peerPlan, local: local)
        try original.write(to: configPath, options: .atomic)
        guard case .failed(.changed)? = store.collection[peer] else {
            Issue.record("Stale route was not rejected: \(String(describing: store.collection[peer]))")
            return
        }
        #expect(count(fixture.peerMarkers) == 0)

        let reviewed = try await store.collectionOptions(peer, local: local)
        await store.collect(try reviewed.plan(hosts: ["poc", "poc-b"], timeout: 1), local: local)
        guard case .collected(let remoteResult)? = store.collection[peer] else {
            Issue.record("No remote collection receipt: \(String(describing: store.collection[peer]))")
            return
        }
        let failures = try #require(remoteResult.hosts)
        #expect(failures.count == 2)
        #expect(failures.allSatisfy { !$0.reachable && $0.error != nil && $0.statusLabel == L("采集超时") })
        #expect(remoteResult.totalMs.map { (500..<4_000).contains($0) } == true)
        #expect(count(fixture.localMarkers) == 1)
        #expect(count(fixture.peerMarkers) == 2)
        await store.refresh(local)
        #expect(store.records[.local]?.sample?.snapshot.value?.date == localResult.date)
        #expect(store.records[peer]?.sample?.snapshot.value?.date == remoteResult.date)

        // Full Doctor details stay in the in-memory report. Read-only monitor
        // export and the status-count summary must omit private fixture data.
        store.select(down, enabled: true)
        for service in [ServiceMonitorService.local, peer, down] {
            await store.runDoctor(service)
            let report = try #require(store.doctorReports[service])
            let summary = try #require(report.summary)
            #expect(report.failure == nil)
            #expect(!summary.contains("qa-") && !summary.contains("/private") && !summary.contains("127.0.0.1"))
            #expect(!report.output.isEmpty)
        }
        let localDoctor = try #require(store.doctorReports[.local])
        let remoteDoctor = try #require(store.doctorReports[peer])
        let downDoctor = try #require(store.doctorReports[down])
        #expect(localDoctor.output.contains("config directory"))
        #expect(remoteDoctor.output.contains("TCP connectivity") && remoteDoctor.output.contains("qa-peer"))
        #expect(downDoctor.output.contains("\"error\""))
        let export = try store.export()
        let text = String(decoding: export, as: UTF8.self)
        #expect(!text.contains("config directory") && !text.contains("qa-peer") && !text.contains("127.0.0.1"))
        #expect(count(fixture.localMarkers) == 1)
        #expect(count(fixture.peerMarkers) == 2)
    }
}
