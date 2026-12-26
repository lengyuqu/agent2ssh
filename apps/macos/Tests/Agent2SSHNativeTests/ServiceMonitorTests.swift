import Darwin
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite("Service Monitor")
struct ServiceMonitorTests {
    private static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M6_03_FIXTURE"]
    private static let pickedTime = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func groupsOnlyReportedHoursAtUTCBoundaries() throws {
        let trend = try Daemon.decode(ServiceMonitorTrend.self, from: Data("""
        {"period":"last7d","total_executions":13,"success_count":10,"failure_count":3,"blocked_count":1,
         "failure_rate":0.2307692308,"risk_distribution":{"low":11,"medium":1,"high":0,"blocked":1},
         "avg_duration_ms":12.5,"top_hosts":[{"host":"synthetic-secret-alias","count":13}],"hourly_breakdown":[
         {"hour":"2026-12-02T23:00:00Z","count":3,"failures":1},
         {"hour":"2026-12-03T00:00:00Z","count":4,"failures":2},
         {"hour":"2026-12-03T06:00:00Z","count":6,"failures":0}]}
        """.utf8))
        let hourly = trend.buckets(.hourly)
        let daily = trend.buckets(.daily)
        #expect(hourly.map(\.count) == [3, 4, 6])
        #expect(daily.map(\.count) == [3, 10])
        #expect(daily.map(\.failures) == [1, 2])
        #expect(daily.map { $0.start.ISO8601Format() } == ["2026-12-02T00:00:00Z", "2026-12-03T00:00:00Z"])
        #expect(trend.period == ServiceMonitorPeriod.week.responseValue)
        #expect(trend.topHosts[0].count == 13)
    }

    @Test func marksCounterResetAndRetainsLastSuccessfulSampleWhenOffline() {
        func sample(_ date: Date, instance: String, count: UInt64, uptime: UInt64, pid: Int = 100) -> ServiceMonitorSample {
            let process = ServiceMonitorProcess(ok: true, version: "0.6.0", pid: pid, instanceId: instance,
                                                configDir: "/tmp/synthetic", uptimeSecs: uptime,
                                                configDirAvailable: true, embeddedSshAvailable: true,
                                                embeddedKeygenAvailable: true)
            let counters = ServiceMonitorCounters(requestsTotal: count, execTotal: count, execBlockedTotal: 0,
                                                  execTotalDurationMs: count * 3, approvalsTotal: 0, sshAutoReuse: nil)
            return ServiceMonitorSample(process: process, capturedAt: date, period: .day, counters: .value(counters),
                                        trend: .failed(.unsupported), snapshot: .failed(.unsupported))
        }
        let now = Self.pickedTime
        var record = ServiceMonitorRecord()
        record.update(.value(sample(now, instance: "synthetic-1", count: 8, uptime: 99)))
        #expect(record.resetAt == nil)
        #expect(!record.isStale(at: now.addingTimeInterval(44)))
        #expect(record.isStale(at: now.addingTimeInterval(45)))
        let restarted = now.addingTimeInterval(46)
        record.update(.value(sample(restarted, instance: "synthetic-2", count: 10, uptime: 1)))
        #expect(record.resetAt == restarted)
        let decreased = restarted.addingTimeInterval(1)
        record.update(.value(sample(decreased, instance: "synthetic-2", count: 3, uptime: 2)))
        #expect(record.resetAt == decreased)
        #expect(record.sample?.counters.value?.averageDuration == 3)
        record.update(.failed(.offline))
        #expect(record.sample?.capturedAt == decreased)
        #expect(record.isStale(at: decreased))
    }

    @Test func healthSnapshotTracksSavedTimeAndNoData() throws {
        let saved = try Daemon.decode(ServiceMonitorSnapshot.self, from: Data("""
        {"collected_at":"2026-12-03T19:17:30.345678Z","total_ms":123,"hosts":[]}
        """.utf8))
        let date = try #require(saved.date)
        #expect(saved.hosts?.isEmpty == true)
        #expect(!saved.isAbsent)
        #expect(!saved.isStale(at: date.addingTimeInterval(899)))
        #expect(saved.isStale(at: date.addingTimeInterval(900)))
        let missing = try Daemon.decode(ServiceMonitorSnapshot.self, from: Data("""
        {"error":"no health snapshot available","hint":"POST /health-snapshot to collect a fresh one"}
        """.utf8))
        #expect(missing.isAbsent && missing.date == nil && missing.hosts == nil)
    }

    @Test @MainActor func mcpDirectoryOpensTheExactMonitoringSection() throws {
        let entries: [(String, ServiceMonitorSection)] = [
            ("ssh_metrics", .current), ("ssh_metrics_trend", .trend),
            ("ssh_health_snapshot", .snapshot), ("ssh_doctor", .diagnostics),
        ]
        for (tool, section) in entries {
            let row = try #require(PaletteModel.mcpCommands(query: ">\(tool)").first { $0.id == "mcp:\(tool)" })
            #expect(row.destination == .monitor(section))
        }
    }

    @Test(.enabled(if: ServiceMonitorTests.fixture != nil)) @MainActor
    func readsIndependentLiveDaemonsAndExportsRedactedDataAcrossAnOutage() async throws {
        struct Expected: Decodable {
            let execTotal: UInt64
            let sshReused: UInt64
            let total: UInt64
            let failures: UInt64
            let firstBucket: String
            let snapshot: Bool
        }
        let fixture = URL(fileURLWithPath: try #require(Self.fixture))
        let expected = try Daemon.decode([String: Expected].self, from: Data(contentsOf: fixture))
        let settings = try DaemonSettings()
        let daemon = Daemon(settings: settings)
        let health = try await daemon.prepare()
        let revision = try #require(health.revision)
        let local = ServiceMonitorBinding(daemon: daemon, health: health, revision: revision, localRevision: revision)
        let now = Date.now
        let store = ServiceMonitorStore(clock: { now })
        await store.loadRegistry()
        let peer = ServiceMonitorService.remote("qa-peer")
        let limited = ServiceMonitorService.remote("qa-limited")
        #expect(Set(store.registry?.entries.map(\.alias) ?? []) == ["qa-peer", "qa-limited"])
        store.select(limited, enabled: true)
        store.select(peer, enabled: true)
        await store.refresh(local)
        #expect(store.records[limited]?.sample?.counters.issue == .refused)
        #expect(store.records[limited]?.sample?.trend.issue == .refused)
        store.select(limited, enabled: false)
        let localSample = try #require(store.records[.local]?.sample)
        let peerSample = try #require(store.records[peer]?.sample)
        #expect(localSample.process.pid != peerSample.process.pid)
        #expect(localSample.process.instanceId != peerSample.process.instanceId)
        for (key, sample) in [("local", localSample), ("peer", peerSample)] {
            let target = try #require(expected[key])
            let counters = try #require(sample.counters.value)
            let trend = try #require(sample.trend.value)
            #expect(sample.capturedAt == now)
            #expect(counters.execTotal == target.execTotal)
            #expect(counters.sshAutoReuse?.reusedChannels == target.sshReused)
            #expect(trend.totalExecutions == target.total)
            #expect(trend.failureCount == target.failures)
            #expect(trend.hourlyBreakdown.first?.hour == target.firstBucket)
            #expect(trend.buckets(.hourly).map(\.count).reduce(0, +) == target.total)
            if target.snapshot {
                let snapshot = try #require(sample.snapshot.value)
                #expect(snapshot.date != nil)
                #expect(snapshot.hosts?.map(\.host) == ["poc"])
            } else {
                #expect(sample.snapshot.issue == .unsupported)
            }
        }
        store.period = .week
        store.granularity = .daily
        await store.refresh(local)
        #expect(store.records[peer]?.sample?.trend.value?.period == "last7d")
        #expect(store.records[.local]?.sample?.trend.value?.period == "last7d")
        await store.diagnose(.local, local: local)
        await store.diagnose(peer, local: local)
        guard case .local(let lifecycle)? = store.diagnostics[.local]?.data.value else {
            Issue.record("Local lifecycle diagnostics were not loaded")
            return
        }
        #expect(lifecycle == .ready)
        guard case .remote(let probe)? = store.diagnostics[peer]?.data.value else {
            Issue.record("Remote service diagnostics were not loaded")
            return
        }
        #expect(probe.checks.contains { $0.name == "TCP connectivity" && $0.status == .ok })
        let sanitized = String(decoding: try store.export(), as: UTF8.self)
        #expect(sanitized.contains("top_host_counts") && sanitized.contains("reused_channels"))
        #expect(sanitized.contains("TCP connectivity"))
        #expect(sanitized.contains("\"period\" : \"7d\""))
        for forbidden in ["qa-peer", "qa-limited", "poc", fixture.deletingLastPathComponent().path, "synthetic-monitor", "config_dir"] {
            #expect(!sanitized.contains(forbidden))
        }

        // The harness owns both processes. Only stop the authenticated peer
        // whose profile lives inside this test's fixture directory.
        let peerPath = fixture.deletingLastPathComponent().appending(path: "peer").path
        try #require(peerSample.process.configDir.hasPrefix(peerPath + "/"))
        try #require(peerSample.process.pid > 1 && peerSample.process.pid != health.pid)
        #expect(kill(pid_t(peerSample.process.pid), SIGTERM) == 0)
        for _ in 0..<60 {
            if kill(pid_t(peerSample.process.pid), 0) != 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        await store.refresh(local)
        #expect(store.records[peer]?.issue == .offline)
        #expect(store.records[peer]?.sample?.process.pid == peerSample.process.pid)
        #expect(store.records[peer]?.isStale(at: now) == true)
        #expect(store.records[.local]?.issue == nil)
        #expect(store.records[.local]?.sample?.process.pid == localSample.process.pid)
        let fixtureDirectory = fixture.deletingLastPathComponent()
        try Data().write(to: fixtureDirectory.appending(path: "monitor-restart"))
        let ready = fixtureDirectory.appending(path: "monitor-peer-ready")
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: ready.path) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(FileManager.default.fileExists(atPath: ready.path))
        await store.refresh(local)
        #expect(store.records[peer]?.issue == .changed)
        #expect(store.records[peer]?.sample?.process.instanceId == peerSample.process.instanceId)
        store.select(peer, enabled: false)
        store.select(peer, enabled: true)
        await store.refresh(local)
        let restarted = try #require(store.records[peer]?.sample)
        #expect(restarted.process.instanceId != peerSample.process.instanceId)
        #expect(restarted.counters.value?.execTotal == 0)
        #expect(restarted.trend.value?.totalExecutions == peerSample.trend.value?.totalExecutions)
        #expect(store.records[peer]?.resetAt == now)
        #expect(store.diagnostics[peer] == nil)
        store.select(peer, enabled: false)
        await store.refresh(local)
        #expect(store.selected == [.local])
        let secondExport = String(decoding: try store.export(), as: UTF8.self)
        #expect(secondExport.contains("\"service\" : 1") && !secondExport.contains("\"service\" : 2"))
    }
}
