import Foundation
import Observation

enum ServiceMonitorSection: String, CaseIterable, Identifiable, Sendable {
    case current, trend, snapshot, diagnostics

    var id: Self { self }
    var label: String {
        switch self {
        case .current: L("运行指标")
        case .trend: L("指标趋势")
        case .snapshot: L("健康快照")
        case .diagnostics: L("诊断")
        }
    }
}

enum ServiceMonitorPeriod: String, CaseIterable, Identifiable, Encodable, Sendable {
    case day = "24h", week = "7d", month = "30d", all

    var id: Self { self }
    var label: String {
        switch self {
        case .day: L("过去 24 小时")
        case .week: L("过去 7 天")
        case .month: L("过去 30 天")
        case .all: L("全部留存记录")
        }
    }
    var seconds: TimeInterval? {
        switch self {
        case .day: 86_400
        case .week: 7 * 86_400
        case .month: 30 * 86_400
        case .all: nil
        }
    }
    var responseValue: String { self == .all ? rawValue : "last\(rawValue)" }
}

enum ServiceMonitorGranularity: String, CaseIterable, Identifiable, Encodable, Sendable {
    case hourly, daily

    var id: Self { self }
    var label: String { self == .hourly ? L("按小时（UTC）") : L("按天（UTC）") }
    var seconds: TimeInterval { self == .hourly ? 3_600 : 86_400 }

    func start(of date: Date) -> Date {
        let time = date.timeIntervalSince1970
        return Date(timeIntervalSince1970: floor(time / seconds) * seconds)
    }
}

enum ServiceMonitorService: Hashable, Sendable {
    case local, remote(String)

    var label: String {
        switch self {
        case .local: L("本机 daemon")
        case .remote(let alias): alias
        }
    }

    var accessibilitySuffix: String {
        switch self {
        case .local: "local"
        case .remote(let alias): "remote-\(alias)"
        }
    }
}

enum ServiceMonitorIssue: String, Error, Encodable, Sendable {
    case offline, unsupported, refused, changed, invalidResponse

    init(_ error: any Error) {
        if let issue = error as? Self { self = issue; return }
        if error is DecodingError { self = .invalidResponse; return }
        guard let response = error as? DaemonError else { self = .offline; return }
        switch (response.code, response.status) {
        case ("remote_registry_changed", _), ("remote_instance_changed", _), (_, 409): self = .changed
        case ("remote_workflow_unsupported", _), (_, 404), (_, 405), (_, 501): self = .unsupported
        case (_, 401), (_, 403): self = .refused
        default: self = .offline
        }
    }

    var label: String {
        switch self {
        case .offline: L("服务离线或读取失败。")
        case .unsupported: L("当前服务或本机代理版本不支持此读取。")
        case .refused: L("服务拒绝读取。远程总量需要无限制的登记和服务许可。")
        case .changed: L("服务实例或登记已变化。请刷新服务列表并重新选择。")
        case .invalidResponse: L("服务返回了无法识别的监控数据。")
        }
    }
}

enum ServiceMonitorRead<Value: Sendable>: Sendable {
    case value(Value)
    case failed(ServiceMonitorIssue)

    var value: Value? { if case .value(let value) = self { value } else { nil } }
    var issue: ServiceMonitorIssue? { if case .failed(let issue) = self { issue } else { nil } }
}

struct ServiceMonitorProcess: Decodable, Sendable {
    let ok: Bool
    let version: String
    let pid: Int
    let instanceId: String?
    let configDir: String
    let uptimeSecs: UInt64?
    let configDirAvailable: Bool?
    let embeddedSshAvailable: Bool?
    let embeddedKeygenAvailable: Bool?

    func matches(_ health: Health) -> Bool {
        ok && pid == health.pid && instanceId == health.instanceId && configDir == health.configDir
    }

    func matches(_ other: Self) -> Bool {
        ok && pid == other.pid && instanceId == other.instanceId && configDir == other.configDir
    }
}

struct ServiceMonitorCounters: Codable, Sendable {
    struct Reuse: Codable, Sendable {
        let established: UInt64
        let reusedChannels: UInt64
        let joined: UInt64
        let fallbacks: UInt64
        let idleReaped: UInt64
        let connectMs: UInt64
        let waitMs: UInt64

        fileprivate var values: [UInt64] {
            [established, reusedChannels, joined, fallbacks, idleReaped, connectMs, waitMs]
        }
    }

    let requestsTotal: UInt64
    let execTotal: UInt64
    let execBlockedTotal: UInt64
    let execTotalDurationMs: UInt64
    let approvalsTotal: UInt64
    let sshAutoReuse: Reuse?

    var averageDuration: Double? {
        execTotal > 0 ? Double(execTotalDurationMs) / Double(execTotal) : nil
    }

    func decreased(from earlier: Self) -> Bool {
        let current = [requestsTotal, execTotal, execBlockedTotal, execTotalDurationMs, approvalsTotal]
        let previous = [earlier.requestsTotal, earlier.execTotal, earlier.execBlockedTotal,
                        earlier.execTotalDurationMs, earlier.approvalsTotal]
        let reuseDecreased = zip(sshAutoReuse?.values ?? [], earlier.sshAutoReuse?.values ?? []).contains { $0 < $1 }
        return reuseDecreased || zip(current, previous).contains { $0 < $1 }
    }
}

struct ServiceMonitorTrend: Decodable, Sendable {
    struct Risk: Codable, Sendable {
        let low: UInt64
        let medium: UInt64
        let high: UInt64
        let blocked: UInt64
    }

    struct Host: Decodable, Sendable {
        let host: String
        let count: UInt64
    }

    struct Hour: Decodable, Sendable {
        let hour: String
        let count: UInt64
        let failures: UInt64
    }

    struct Bucket: Encodable, Identifiable, Sendable {
        let start: Date
        var count: UInt64
        var failures: UInt64
        var id: Date { start }
    }

    let period: String
    let totalExecutions: UInt64
    let successCount: UInt64
    let failureCount: UInt64
    let blockedCount: UInt64
    let failureRate: Double
    let riskDistribution: Risk
    let avgDurationMs: Double
    let topHosts: [Host]
    let hourlyBreakdown: [Hour]

    func buckets(_ granularity: ServiceMonitorGranularity) -> [Bucket] {
        var totals: [Date: Bucket] = [:]
        for hour in hourlyBreakdown {
            guard let date = try? Date(hour.hour, strategy: .iso8601) else { continue }
            let start = granularity.start(of: date)
            var bucket = totals[start, default: Bucket(start: start, count: 0, failures: 0)]
            let (count, countOverflow) = bucket.count.addingReportingOverflow(hour.count)
            let (failures, failureOverflow) = bucket.failures.addingReportingOverflow(hour.failures)
            guard !countOverflow, !failureOverflow else { continue }
            bucket.count = count
            bucket.failures = failures
            totals[start] = bucket
        }
        return totals.values.sorted { $0.start < $1.start }
    }
}

struct ServiceMonitorSnapshot: Decodable, Sendable {
    struct Host: Decodable, Sendable {
        let host: String
        let reachable: Bool
        let latencyMs: UInt64?
        let uptime: String?
        let loadAvg: String?
        let diskUsage: String?
        let memoryUsage: String?
        let error: String?

        var statusLabel: String {
            if reachable { return L("可达") }
            let reason = error?.lowercased() ?? ""
            if reason.hasPrefix("timed out after ")
                || reason.hasPrefix("ssh command timed out after ")
                || reason.hasPrefix("ssh connection timed out")
                || reason.hasPrefix("ssh keyboard-interactive challenge timed out")
                || reason.hasPrefix("failed to connect to ")
                    && (reason.contains(": connection timed out") || reason.contains(": operation timed out")) {
                return L("采集超时")
            }
            return L("不可达")
        }
    }

    let collectedAt: String?
    private let error: String?
    let totalMs: UInt64?
    let hosts: [Host]?

    var date: Date? {
        guard let collectedAt else { return nil }
        return (try? Date(collectedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(collectedAt, strategy: .iso8601))
    }

    var isAbsent: Bool { error == "no health snapshot available" && collectedAt == nil && hosts == nil }

    func isStale(at now: Date) -> Bool { date.map { now.timeIntervalSince($0) >= 900 } ?? false }
}

struct ServiceMonitorSample: Sendable {
    let process: ServiceMonitorProcess
    let capturedAt: Date
    let period: ServiceMonitorPeriod
    let counters: ServiceMonitorRead<ServiceMonitorCounters>
    let trend: ServiceMonitorRead<ServiceMonitorTrend>
    let snapshot: ServiceMonitorRead<ServiceMonitorSnapshot>
}

struct ServiceMonitorRecord: Sendable {
    var sample: ServiceMonitorSample?
    var issue: ServiceMonitorIssue?
    var resetAt: Date?
    private var lastCounters: ServiceMonitorCounters?

    mutating func update(_ outcome: ServiceMonitorRead<ServiceMonitorSample>) {
        guard let new = outcome.value else { issue = outcome.issue; return }
        issue = [new.counters.issue, new.trend.issue, new.snapshot.issue].first { $0 == .changed } ?? nil
        guard issue == nil else { return }
        if let old = sample?.process, !new.process.matches(old) ||
            (old.uptimeSecs.flatMap { before in new.process.uptimeSecs.map { $0 < before } } ?? false) {
            resetAt = new.capturedAt
            lastCounters = nil
        }
        if let counters = new.counters.value {
            if let lastCounters, counters.decreased(from: lastCounters) { resetAt = new.capturedAt }
            lastCounters = counters
        }
        sample = new
    }

    func isStale(at now: Date) -> Bool {
        issue != nil || (sample.map { now.timeIntervalSince($0.capturedAt) >= 45 } ?? false)
    }
}

enum ServiceMonitorDiagnostic: Sendable {
    case local(LocalDaemonStatus.State)
    case remote(RemoteDaemonDiagnostic)
}

struct ServiceMonitorDiagnosticReport: Sendable {
    let checkedAt: Date
    let data: ServiceMonitorRead<ServiceMonitorDiagnostic>
}

enum HealthCollectionOutcome: Sendable {
    case collected(ServiceMonitorSnapshot)
    case failed(HealthCollectionIssue)
}

@MainActor @Observable
final class ServiceMonitorStore {
    @ObservationIgnored private let management: DaemonManagementCLI?
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private var bindings: [ServiceMonitorService: ServiceMonitorBinding] = [:]
    @ObservationIgnored private var reading: UUID?
    private(set) var registry: RemoteRegistrySnapshot?
    private(set) var registryBusy = false
    private(set) var registryNotice: String?
    private(set) var records: [ServiceMonitorService: ServiceMonitorRecord] = [:]
    private(set) var diagnostics: [ServiceMonitorService: ServiceMonitorDiagnosticReport] = [:]
    private(set) var diagnosing: Set<ServiceMonitorService> = []
    private(set) var collection: [ServiceMonitorService: HealthCollectionOutcome] = [:]
    private(set) var collecting: [ServiceMonitorService: UUID] = [:]
    private(set) var doctorReports: [ServiceMonitorService: ServiceDoctorReport] = [:]
    private(set) var runningDoctor: [ServiceMonitorService: UUID] = [:]
    private(set) var selected: [ServiceMonitorService] = [.local]
    private(set) var busy = false
    var period: ServiceMonitorPeriod = .day
    var granularity: ServiceMonitorGranularity = .hourly
    var autoRefresh = true

    init(management: DaemonManagementCLI? = DaemonManagementCLI.bundled(),
         clock: @escaping @Sendable () -> Date = { .now }) {
        self.management = management
        self.clock = clock
    }

    func loadRegistry() async {
        guard !registryBusy else { return }
        registryBusy = true
        defer { registryBusy = false }
        do {
            guard let management else { throw DaemonManagementIssue.missingHelper }
            let latest = try await management.registry()
            try Task.checkCancellation()
            registryNotice = nil
            if let registry, registry.revision != latest.revision {
                let remotes = selected.filter { $0 != .local }
                for remote in remotes {
                    select(remote, enabled: false)
                }
                bindings.removeAll()
                records = records.filter { $0.key == .local }
                registryNotice = L("远程登记已变化，请重新选择要监控的服务。")
            }
            registry = latest
        } catch {
            guard !Task.isCancelled else { return }
            registryNotice = (error as? DaemonManagementIssue)?.message ?? ServiceMonitorIssue.offline.label
        }
    }

    func select(_ service: ServiceMonitorService, enabled: Bool) {
        if enabled {
            if case .remote(let alias) = service,
               registry?.entries.contains(where: { $0.alias == alias }) != true { return }
            if !selected.contains(service) { selected.append(service) }
        } else {
            selected.removeAll { $0 == service }
            bindings.removeValue(forKey: service)
            diagnostics.removeValue(forKey: service)
            collection.removeValue(forKey: service)
            collecting.removeValue(forKey: service)
            doctorReports.removeValue(forKey: service)
            runningDoctor.removeValue(forKey: service)
        }
    }

    func refreshRegistered(_ service: ServiceMonitorService, binding: ServiceMonitorBinding?,
                           isCurrent: @MainActor () -> Bool) async {
        guard isCurrent() else { return }
        let id = UUID()
        reading = id
        selected = [service]
        busy = true
        defer { if reading == id { busy = false } }
        let window = period
        let result: ServiceMonitorRead<ServiceMonitorSample>
        if let binding {
            result = await ServiceMonitorAPI.sample(binding, period: window, clock: clock)
        } else {
            result = .failed(.offline)
        }
        guard !Task.isCancelled, reading == id, window == period, isCurrent() else { return }
        records[service, default: ServiceMonitorRecord()].update(result)
    }

    func refresh(_ local: ServiceMonitorBinding?) async {
        let id = UUID()
        reading = id
        busy = true
        defer { if reading == id { busy = false } }
        let selection = selected
        let window = period
        let clock = clock
        let registryRevision = registry?.revision
        await withTaskGroup(of: ServiceMonitorResult.self) { group in
            for service in selection {
                let cached = bindings[service]
                group.addTask {
                    do {
                        guard let local else { throw ServiceMonitorIssue.offline }
                        let binding = try await ServiceMonitorAPI.bind(service, local: local,
                                                                      cached: cached, registry: registryRevision)
                        let result = await ServiceMonitorAPI.sample(binding, period: window, clock: clock)
                        return ServiceMonitorResult(service: service, binding: binding, sample: result)
                    } catch {
                        return ServiceMonitorResult(service: service, binding: nil, sample: .failed(.init(error)))
                    }
                }
            }
            for await result in group {
                guard !Task.isCancelled, reading == id, selection == selected, window == period,
                      registryRevision == registry?.revision else { continue }
                if result.service != .local, let binding = result.binding { bindings[result.service] = binding }
                let previous = records[result.service]?.sample?.process
                records[result.service, default: ServiceMonitorRecord()].update(result.sample)
                if let previous, let current = records[result.service]?.sample?.process, !current.matches(previous) {
                    diagnostics.removeValue(forKey: result.service)
                }
            }
        }
    }

    func diagnose(_ service: ServiceMonitorService, local: ServiceMonitorBinding?) async {
        guard selected.contains(service), diagnosing.insert(service).inserted else { return }
        defer { diagnosing.remove(service) }
        let bound = bindings[service]
        let result: ServiceMonitorRead<ServiceMonitorDiagnostic>
        do {
            switch service {
            case .local:
                guard let management else { throw DaemonManagementIssue.missingHelper }
                let status = try await management.localStatus()
                result = .value(.local(status.state))
            case .remote(let alias):
                guard let local, let bound else { throw ServiceMonitorIssue.offline }
                let report = try await ServiceMonitorAPI.diagnose(alias, local: local, peer: bound)
                result = .value(.remote(report))
            }
        } catch {
            result = .failed(.init(error))
        }
        guard !Task.isCancelled, selected.contains(service), bindings[service]?.revision == bound?.revision else { return }
        diagnostics[service] = ServiceMonitorDiagnosticReport(checkedAt: clock(), data: result)
    }

    func collectionOptions(_ service: ServiceMonitorService, local: ServiceMonitorBinding?) async throws
        -> HealthCollectionOptions {
        guard selected.contains(service), let local else { throw HealthCollectionIssue.unavailable }
        let revision = registryRevision(for: service)
        let options = try await ServiceMonitorAPI.collectionOptions(service, local: local, registry: revision)
        guard selected.contains(service), revision == registryRevision(for: service) else {
            throw HealthCollectionIssue.changed
        }
        return options
    }

    func collect(_ plan: HealthCollectionPlan, local: ServiceMonitorBinding?) async {
        let service = plan.options.service
        guard selected.contains(service), collecting[service] == nil else { return }
        guard let local, plan.options.binding.localRevision == local.revision,
              plan.options.registry == registryRevision(for: service) else {
            collection[service] = .failed(.changed)
            return
        }
        await collect(plan, service: service) { true }
    }

    func collectRegistered(_ plan: HealthCollectionPlan, current: HealthCollectionOptions?,
                           isCurrent: @MainActor () -> Bool) async {
        let service = plan.options.service
        guard isCurrent(), selected.contains(service), collecting[service] == nil,
              let current, current.service == service else { return }
        guard current.binding.revision == plan.options.binding.revision,
              current.registry == plan.options.registry,
              plan.targets.allSatisfy({ target in
                  current.targets.contains { $0.id == target.id
                    && RemoteEditorRoutePayload(route: $0.route) == RemoteEditorRoutePayload(route: target.route) }
              }) else {
            collection[service] = .failed(.changed)
            return
        }
        await collect(plan, service: service, isCurrent: isCurrent)
    }

    private func collect(_ plan: HealthCollectionPlan, service: ServiceMonitorService,
                         isCurrent: @MainActor () -> Bool) async {
        let id = UUID()
        collecting[service] = id
        collection.removeValue(forKey: service)
        let outcome: HealthCollectionOutcome
        do {
            outcome = .collected(try await ServiceMonitorAPI.collect(plan))
        } catch {
            outcome = .failed(.init(error))
        }
        guard collecting[service] == id else { return }
        collecting.removeValue(forKey: service)
        if isCurrent() { collection[service] = outcome }
    }

    func resetCollection() {
        collecting.removeAll()
        collection.removeAll()
    }

    func runDoctor(_ service: ServiceMonitorService) async {
        guard selected.contains(service), runningDoctor[service] == nil else { return }
        let id = UUID()
        runningDoctor[service] = id
        doctorReports.removeValue(forKey: service)
        let report: ServiceDoctorReport
        do {
            guard let management else { throw DaemonManagementIssue.missingHelper }
            let alias = if case .remote(let value) = service { Optional(value) } else { nil as String? }
            report = try await management.doctor(alias: alias, registryRevision: registryRevision(for: service))
        } catch {
            report = .init(error: error)
        }
        guard runningDoctor[service] == id else { return }
        runningDoctor.removeValue(forKey: service)
        doctorReports[service] = report
    }

    private func registryRevision(for service: ServiceMonitorService) -> String? {
        if case .remote = service { return registry?.revision }
        return nil
    }

    func export() throws -> Data {
        let now = clock()
        let rows = selected.enumerated().compactMap { index, service -> ServiceMonitorExport.Service? in
            guard let record = records[service] else { return nil }
            return .init(index: index + 1, local: service == .local, record: record, period: period,
                         granularity: granularity, now: now, report: diagnostics[service])
        }
        let data = ServiceMonitorExport(exportedAt: now, period: period, granularity: granularity, services: rows)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(data)
    }
}

private struct ServiceMonitorExport: Encodable {
    struct Service: Encodable {
        let service: Int
        let local: Bool
        let sampledAt: Date?
        let stale: Bool
        let issue: ServiceMonitorIssue?
        let countersResetObservedAt: Date?
        let uptimeSeconds: UInt64?
        let counters: ServiceMonitorCounters?
        let countersIssue: ServiceMonitorIssue?
        let trend: Trend?
        let trendIssue: ServiceMonitorIssue?
        let savedSnapshot: Snapshot?
        let snapshotIssue: ServiceMonitorIssue?
        let diagnostics: Diagnostic?

        init(index: Int, local: Bool, record: ServiceMonitorRecord, period: ServiceMonitorPeriod,
             granularity: ServiceMonitorGranularity, now: Date, report: ServiceMonitorDiagnosticReport?) {
            let sample = record.sample
            service = index
            self.local = local
            sampledAt = sample?.capturedAt
            stale = record.isStale(at: now)
            issue = record.issue
            countersResetObservedAt = record.resetAt
            uptimeSeconds = sample?.process.uptimeSecs
            counters = sample?.counters.value
            countersIssue = sample?.counters.issue
            trend = sample?.period == period ? sample?.trend.value.map { Trend($0, granularity: granularity) } : nil
            trendIssue = sample?.period == period ? sample?.trend.issue : nil
            savedSnapshot = sample?.snapshot.value.flatMap { Snapshot($0, now: now) }
            snapshotIssue = sample?.snapshot.issue
            diagnostics = report.map(Diagnostic.init)
        }
    }

    struct Diagnostic: Encodable {
        struct Check: Encodable {
            let check: String
            let status: String
        }
        let checkedAt: Date
        let status: String?
        let checks: [Check]?
        let issue: ServiceMonitorIssue?

        init(_ report: ServiceMonitorDiagnosticReport) {
            checkedAt = report.checkedAt
            issue = report.data.issue
            switch report.data.value {
            case .local(let state):
                status = state.rawValue
                checks = nil
            case .remote(let result):
                status = result.overallStatus.rawValue
                checks = result.checks.compactMap { check in
                    guard check.label != nil else { return nil }
                    return Check(check: check.name, status: check.status.rawValue)
                }
            case nil:
                status = nil
                checks = nil
            }
        }
    }

    struct Trend: Encodable {
        let total: UInt64
        let success: UInt64
        let failures: UInt64
        let blocked: UInt64
        let failureRate: Double
        let averageDurationMs: Double
        let risk: ServiceMonitorTrend.Risk
        let topHostCounts: [UInt64]
        let timeline: [ServiceMonitorTrend.Bucket]

        init(_ trend: ServiceMonitorTrend, granularity: ServiceMonitorGranularity) {
            total = trend.totalExecutions
            success = trend.successCount
            failures = trend.failureCount
            blocked = trend.blockedCount
            failureRate = trend.failureRate
            averageDurationMs = trend.avgDurationMs
            risk = trend.riskDistribution
            topHostCounts = trend.topHosts.map(\.count)
            timeline = trend.buckets(granularity)
        }
    }

    struct Snapshot: Encodable {
        struct Host: Encodable {
            let reachable: Bool
            let latencyMs: UInt64?
        }
        let collectedAt: Date
        let durationMs: UInt64?
        let stale: Bool
        let hosts: [Host]

        init?(_ snapshot: ServiceMonitorSnapshot, now: Date) {
            guard let date = snapshot.date else { return nil }
            collectedAt = date
            durationMs = snapshot.totalMs
            stale = snapshot.isStale(at: now)
            hosts = (snapshot.hosts ?? []).map { Host(reachable: $0.reachable, latencyMs: $0.latencyMs) }
        }
    }

    let exportedAt: Date
    let period: ServiceMonitorPeriod
    let granularity: ServiceMonitorGranularity
    let services: [Service]
}
