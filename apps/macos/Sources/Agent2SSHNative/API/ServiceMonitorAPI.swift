import Foundation

struct ServiceMonitorBinding: Sendable {
    let daemon: Daemon
    let health: Health
    let revision: UUID
    let localRevision: UUID
}

struct ServiceMonitorResult: Sendable {
    let service: ServiceMonitorService
    let binding: ServiceMonitorBinding?
    let sample: ServiceMonitorRead<ServiceMonitorSample>
}

enum ServiceMonitorAPI {
    static func bind(_ service: ServiceMonitorService, local: ServiceMonitorBinding,
                     cached: ServiceMonitorBinding?, registry: String?) async throws -> ServiceMonitorBinding {
        switch service {
        case .local:
            return local
        case .remote(let alias):
            guard local.health.supports("remote.workflow.metrics") else { throw ServiceMonitorIssue.unsupported }
            if let cached {
                guard cached.localRevision == local.revision else { throw ServiceMonitorIssue.changed }
                return cached
            }
            guard let registry else { throw ServiceMonitorIssue.changed }
            let (daemon, binding) = try await local.daemon.bindRemoteWorkflow(alias: alias, registry: registry,
                                                                              revision: local.revision)
            guard let revision = binding.health.revision else { throw ServiceMonitorIssue.changed }
            return ServiceMonitorBinding(daemon: daemon, health: binding.health, revision: revision,
                                         localRevision: local.revision)
        }
    }

    static func sample(_ binding: ServiceMonitorBinding, period: ServiceMonitorPeriod,
                       clock: @escaping @Sendable () -> Date = { .now }) async -> ServiceMonitorRead<ServiceMonitorSample> {
        await read {
            let daemon = binding.daemon
            let revision = binding.revision
            let before = try await daemon.get(ServiceMonitorProcess.self, "/health", revision: revision, timeout: 8)
            guard before.matches(binding.health) else { throw ServiceMonitorIssue.changed }
            let counters = await read {
                try await daemon.get(ServiceMonitorCounters.self, "/metrics", revision: revision, timeout: 8)
            }
            let capturedAt = clock()
            async let trend = read {
                let value = try await daemon.get(ServiceMonitorTrend.self, "/metrics/trend",
                                                 query: [URLQueryItem(name: "period", value: period.rawValue)],
                                                 revision: revision, timeout: 8)
                guard value.period == period.responseValue else { throw ServiceMonitorIssue.invalidResponse }
                return value
            }
            async let snapshot = read {
                let value = try await daemon.get(ServiceMonitorSnapshot.self, "/health-snapshot",
                                                 revision: revision, timeout: 8)
                guard value.isAbsent || (value.date != nil && value.hosts != nil) else {
                    throw ServiceMonitorIssue.invalidResponse
                }
                return value
            }
            let values = await (trend, snapshot)
            try Task.checkCancellation()
            let after = try await daemon.get(ServiceMonitorProcess.self, "/health", revision: revision, timeout: 8)
            guard after.matches(before),
                  !(before.uptimeSecs.flatMap { elapsed in after.uptimeSecs.map { $0 < elapsed } } ?? false)
            else { throw ServiceMonitorIssue.changed }
            return ServiceMonitorSample(process: after, capturedAt: capturedAt, period: period,
                                        counters: counters, trend: values.0, snapshot: values.1)
        }
    }

    private static func read<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async
        -> ServiceMonitorRead<Value> {
        do { return .value(try await operation()) }
        catch { return .failed(.init(error)) }
    }
}
