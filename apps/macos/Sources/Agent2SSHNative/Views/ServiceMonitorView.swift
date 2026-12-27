import AppKit
import Charts
import SwiftUI
import UniformTypeIdentifiers

struct ServiceMonitorView: View {
    static let windowID = "service-monitor"

    struct Registered {
        let section: ServiceMonitorSection
        let service: ServiceMonitorService
        let scope: RemotePaletteScope
    }

    private struct CollectionSheet: Identifiable {
        let service: ServiceMonitorService
        var id: ServiceMonitorService { service }
    }

    private struct RefreshKey: Equatable {
        let visible: Bool
        let services: [ServiceMonitorService]
        let period: ServiceMonitorPeriod
        let automatic: Bool
        let localRevision: UUID?
        let demand: UUID
    }

    @Environment(\.openSettings) private var openSettings
    let workspace: Workspace
    var registered: Registered?
    @State private var store = ServiceMonitorStore()
    @State private var visible = false
    @State private var refreshID = UUID()
    @State private var exportNotice: String?
    @State private var graphFailures = false
    @State private var collectionSheet: CollectionSheet?
    @State private var copiedDoctor: ServiceMonitorService?

    var body: some View {
        @Bindable var store = store
        @Bindable var workspace = workspace
        let refresh = RefreshKey(visible: visible, services: registered.map { [$0.service] } ?? store.selected, period: store.period,
                                 automatic: store.autoRefresh, localRevision: workspace.hostRevision,
                                 demand: refreshID)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(L("服务监控"), systemImage: "waveform.path.ecg")
                    .font(.title2.weight(.semibold))
                    .accessibilityIdentifier("monitor-window")
                Spacer()
                if store.busy { ProgressView().controlSize(.small) }
                Toggle(L("自动刷新"), isOn: $store.autoRefresh)
                    .help(L("窗口可见时每 15 秒刷新。"))
                    .accessibilityIdentifier("monitor-auto-refresh")
                Button(L("刷新指标"), systemImage: "arrow.clockwise") { refreshID = UUID() }
                    .disabled(store.selected.isEmpty)
                    .accessibilityIdentifier("monitor-refresh")
            }
            .padding(14)
            Divider()
            HStack(spacing: 0) {
                if registered == nil {
                    sidebar.frame(width: 190)
                    Divider()
                }
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        if let registered {
                            Text(registered.section.label)
                                .accessibilityIdentifier("monitor-section")
                        } else {
                        Picker(L("服务监控"), selection: $workspace.monitoringSection) {
                            ForEach(ServiceMonitorSection.allCases) { section in
                                Text(section.label).tag(section)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityIdentifier("monitor-section")
                        }
                        Spacer()
                        Button(L("复制监控数据"), systemImage: "doc.on.doc") { renderExport(copy: true) }
                            .labelStyle(.iconOnly)
                            .help(L("复制脱敏监控数据（JSON）"))
                            .accessibilityIdentifier("monitor-copy")
                        Button(L("导出监控数据…"), systemImage: "square.and.arrow.up") { renderExport(copy: false) }
                            .labelStyle(.iconOnly)
                            .help(L("导出脱敏监控数据（JSON）"))
                            .accessibilityIdentifier("monitor-export")
                    }
                    .padding(12)
                    .disabled(store.selected.isEmpty && workspace.monitoringSection != .diagnostics)
                    Divider()
                    content(section: registered?.section ?? workspace.monitoringSection)
                }
            }
            if let exportNotice {
                Divider()
                Text(exportNotice).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .accessibilityIdentifier("monitor-export-notice")
            }
        }
        .frame(minWidth: 760, idealWidth: 970, minHeight: 465, idealHeight: 685)
        .background(OverviewWindowVisibility { visible = $0 })
        .onChange(of: workspace.hostRevision) { _, _ in store.resetCollection() }
        .sheet(item: $collectionSheet) { item in
            HealthCollectionSheet(service: item.service) {
                if let registered {
                    return try workspace.paletteHealthCollectionOptions(registered.scope, service: registered.service)
                }
                return try await store.collectionOptions(item.service, local: workspace.monitorLocalBinding())
            } submit: { plan in
                Task {
                    if let registered {
                        let current = try? workspace.paletteHealthCollectionOptions(registered.scope, service: registered.service)
                        await store.collectRegistered(plan, current: current) { registered.scope.matches(workspace) }
                    } else {
                        await store.collect(plan, local: workspace.monitorLocalBinding())
                    }
                }
            }
        }
        .task { if registered == nil { await store.loadRegistry() } }
        .task(id: refresh) {
            guard refresh.visible, !refresh.services.isEmpty else { return }
            repeat {
                if let registered {
                    guard registered.scope.matches(workspace) else { return }
                    await store.refreshRegistered(registered.service, binding: workspace.paletteMonitorBinding(registered.scope)) {
                        registered.scope.matches(workspace)
                    }
                } else {
                    await store.refresh(workspace.monitorLocalBinding())
                }
                guard refresh.automatic, !Task.isCancelled else { return }
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
            } while !Task.isCancelled
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("对比服务")).font(.headline)
            selection(.local)
            Divider()
            Button(L("刷新服务列表"), systemImage: "arrow.clockwise") {
                Task { await store.loadRegistry() }
            }
            .disabled(store.registryBusy)
            .accessibilityIdentifier("monitor-service-refresh")
            if let error = store.registryNotice {
                Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if store.registry?.entries.isEmpty == true {
                Text(L("暂无已登记远程服务")).font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(store.registry?.entries ?? []) { entry in selection(.remote(entry.alias)) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("monitor-service-list")
    }

    private func selection(_ service: ServiceMonitorService) -> some View {
        Toggle(isOn: Binding(get: { store.selected.contains(service) }, set: { store.select(service, enabled: $0) })) {
            Text(service.label).lineLimit(1).truncationMode(.middle)
        }
        .help(service.label)
        .accessibilityIdentifier("monitor-service-\(service.accessibilitySuffix)")
    }

    private func content(section: ServiceMonitorSection) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if section == .trend { trendControls }
                if section == .diagnostics { diagnosticLinks }
                if store.selected.isEmpty {
                    Text(L("选择至少一项服务以查看监控数据。")).foregroundStyle(.secondary)
                }
                if section == .trend { chart }
                if section == .current, store.selected.count > 1 { comparison }
                ForEach(store.selected, id: \.self) { service in
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        result(service, section: section, now: context.date)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    private var trendControls: some View {
        @Bindable var store = store
        return HStack {
            Picker(L("时间范围"), selection: $store.period) {
                ForEach(ServiceMonitorPeriod.allCases) { period in Text(period.label).tag(period) }
            }
            .accessibilityIdentifier("monitor-period")
            Picker(L("粒度"), selection: $store.granularity) {
                ForEach(ServiceMonitorGranularity.allCases) { value in Text(value.label).tag(value) }
            }
            .accessibilityIdentifier("monitor-granularity")
            Spacer()
            Toggle(L("绘制失败数"), isOn: $graphFailures)
                .accessibilityIdentifier("monitor-chart-failures")
        }
    }

    private struct ChartPoint: Identifiable {
        let service: ServiceMonitorService
        let series: String
        let bucket: ServiceMonitorTrend.Bucket
        let capturedAt: Date
        var id: String { "\(service.accessibilitySuffix)-\(bucket.start.timeIntervalSince1970)" }
    }

    private var chart: some View {
        let series = store.selected.enumerated().flatMap { index, service -> [ChartPoint] in
            guard let record = store.records[service], record.issue == nil,
                  let sample = record.sample, sample.period == store.period,
                  let trend = sample.trend.value else { return [] }
            let label = "\(index + 1) · \(service.label)"
            return trend.buckets(store.granularity).map {
                ChartPoint(service: service, series: label, bucket: $0, capturedAt: sample.capturedAt)
            }
        }
        return Group {
            if let domain = chartDomain(series) {
                let title = graphFailures ? L("审计失败数") : L("审计记录数")
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    Chart(series) { point in
                        BarMark(x: .value(L("时间（UTC）"), point.bucket.start,
                                          unit: store.granularity == .hourly ? .hour : .day),
                                y: .value(title, graphFailures ? point.bucket.failures : point.bucket.count))
                            .position(by: .value(L("对比服务"), point.series))
                            .foregroundStyle(by: .value(L("对比服务"), point.series))
                            .accessibilityLabel(Text("\(point.series) · \(point.bucket.start.ISO8601Format())"))
                            .accessibilityValue(Text(L("共 \(point.bucket.count) 条，失败 \(point.bucket.failures) 条")))
                    }
                    .chartXScale(domain: domain)
                    .frame(height: 180)
                    .environment(\.calendar, Self.utcCalendar)
                    .environment(\.timeZone, Self.utcCalendar.timeZone)
                    .accessibilityIdentifier("monitor-trend-chart")
                    Text(L("仅绘制留存审计中的时间桶，首尾时间桶可能只覆盖部分时段。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func chartDomain(_ points: [ChartPoint]) -> ClosedRange<Date>? {
        guard let first = points.map(\.bucket.start).min(), let last = points.map(\.bucket.start).max(),
              let observation = points.map(\.capturedAt).max() else { return nil }
        let end = store.period == .all ? last : max(last, store.granularity.start(of: observation))
        let start = store.period.seconds.map { duration in
            min(first, store.granularity.start(of: observation.addingTimeInterval(-duration)))
        } ?? first
        return start...end.addingTimeInterval(store.granularity.seconds)
    }

    private var diagnosticLinks: some View {
        HStack {
            Button(L("本机服务诊断"), systemImage: "stethoscope") {
                workspace.settingsSection = .diagnostics
                openSettings()
            }
            .accessibilityIdentifier("monitor-local-diagnostics")
            Button(L("诊断远程服务"), systemImage: "network") {
                RemoteDaemonPanelNavigation.request(for: workspace)
                openSettings()
            }
            .accessibilityIdentifier("monitor-remote-diagnostics")
        }
    }

    private var comparison: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow {
                Text(L("对比服务"))
                Text(L("请求"))
                Text(L("执行"))
                Text(L("执行拦截"))
                Text(L("审批请求"))
                Text(L("复用通道"))
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            ForEach(store.selected, id: \.self) { service in
                let record = store.records[service]
                let counters = record?.issue == nil ? record?.sample?.counters.value : nil
                GridRow {
                    Text(service.label).lineLimit(1)
                    Text(number(counters?.requestsTotal))
                    Text(number(counters?.execTotal))
                    Text(number(counters?.execBlockedTotal))
                    Text(number(counters?.approvalsTotal))
                    Text(number(counters?.sshAutoReuse?.reusedChannels))
                }
                .font(.callout.monospacedDigit())
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("monitor-current-comparison")
    }

    private func result(_ service: ServiceMonitorService, section: ServiceMonitorSection, now: Date) -> some View {
        let record = store.records[service]
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if section == .snapshot { collectionControls(service, now: now) }
                if let issue = record?.issue { warning(issue.label, icon: "exclamationmark.triangle") }
                if let sample = record?.sample {
                    let timestamp = sample.capturedAt.formatted(date: .abbreviated, time: .standard)
                    Text(record?.isStale(at: now) == true ? L("上次读取 \(timestamp) · 数据已陈旧") : L("读取于 \(timestamp)"))
                        .font(.caption).foregroundStyle(.secondary)
                    switch section {
                    case .current: current(sample, resetAt: record?.resetAt)
                    case .trend: trend(sample)
                    case .snapshot:
                        if showsSavedSnapshot(service, saved: sample.snapshot.value) {
                            savedSnapshot(sample, now: now)
                        }
                    case .diagnostics: diagnostics(sample)
                    }
                } else if record?.issue == nil {
                    Text(L("等待读取监控数据…")).foregroundStyle(.secondary)
                }
                if section == .diagnostics {
                    diagnosticProbe(service)
                    doctor(service)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(service.label, systemImage: service == .local ? "desktopcomputer" : "server.rack")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("monitor-result-\(service.accessibilitySuffix)")
    }

    @ViewBuilder private func current(_ sample: ServiceMonitorSample, resetAt: Date?) -> some View {
        details([("daemon PID", String(sample.process.pid)), (L("daemon 版本"), sample.process.version),
                 (L("运行时间（秒）"), number(sample.process.uptimeSecs))])
        Text(L("进程启动以来的累计值。服务重启或计数器归零会开始新一轮统计；趋势保留审计历史。"))
            .font(.caption).foregroundStyle(.secondary)
        Text(L("读取趋势和健康快照会增加服务的请求计数。"))
            .font(.caption).foregroundStyle(.secondary)
        if let resetAt {
            let timestamp = resetAt.formatted(date: .abbreviated, time: .standard)
            warning(L("于 \(timestamp) 检测到计数器重置。"), icon: "arrow.counterclockwise")
        }
        if let counters = sample.counters.value {
            details([(L("请求"), number(counters.requestsTotal)), (L("执行"), number(counters.execTotal)),
                     (L("执行拦截"), number(counters.execBlockedTotal)), (L("审批请求"), number(counters.approvalsTotal)),
                     (L("执行累计耗时（毫秒）"), number(counters.execTotalDurationMs)),
                     (L("执行平均耗时（毫秒）"), decimal(counters.averageDuration))])
            DisclosureGroup(L("SSH 自动复用")) {
                if let reuse = counters.sshAutoReuse {
                    details([(L("新建连接"), number(reuse.established)), (L("复用通道"), number(reuse.reusedChannels)),
                             (L("合并连接请求"), number(reuse.joined)), (L("回退次数"), number(reuse.fallbacks)),
                             (L("回收空闲连接"), number(reuse.idleReaped)),
                             (L("连接累计耗时（毫秒）"), number(reuse.connectMs)),
                             (L("等待累计耗时（毫秒）"), number(reuse.waitMs))])
                } else { warning(ServiceMonitorIssue.unsupported.label) }
            }
        } else if let issue = sample.counters.issue { warning(issue.label) }
    }

    @ViewBuilder private func trend(_ sample: ServiceMonitorSample) -> some View {
        if sample.period != store.period {
            Text(L("等待读取所选时间范围…")).foregroundStyle(.secondary)
        } else if let trend = sample.trend.value {
            if let seconds = sample.period.seconds {
                let end = sample.capturedAt.ISO8601Format()
                let start = sample.capturedAt.addingTimeInterval(-seconds).ISO8601Format()
                Text(L("约 \(start) 至 \(end) · 服务按请求到达时间统计"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(L("来源为当前留存审计记录"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if trend.totalExecutions == 0 {
                Text(L("所选时段没有留存的审计记录。")).foregroundStyle(.secondary)
            } else {
                let rate = trend.failureRate.formatted(.percent.precision(.fractionLength(1)))
                details([(L("审计记录数"), number(trend.totalExecutions)), (L("成功"), number(trend.successCount)),
                         (L("失败"), number(trend.failureCount)), (L("拦截"), number(trend.blockedCount)),
                         (L("失败率"), rate), (L("平均耗时（毫秒）"), decimal(trend.avgDurationMs))])
                Text(L("审计失败包括退出码非零和无退出码的记录。拦截数可与失败数重叠。"))
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup(L("风险分布")) {
                    details([(L("低风险"), number(trend.riskDistribution.low)),
                             (L("中风险"), number(trend.riskDistribution.medium)),
                             (L("高风险"), number(trend.riskDistribution.high)),
                             (L("拦截"), number(trend.riskDistribution.blocked))])
                }
                DisclosureGroup(L("主机排名")) {
                    details(trend.topHosts.map { ($0.host, number($0.count)) })
                }
                DisclosureGroup(L("时间桶明细")) {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(trend.buckets(store.granularity)) { bucket in
                            LabeledContent(bucket.start.ISO8601Format(),
                                           value: L("共 \(bucket.count) 条，失败 \(bucket.failures) 条"))
                                .font(.callout.monospacedDigit())
                        }
                    }
                }
            }
        } else if let issue = sample.trend.issue { warning(issue.label) }
    }

    @ViewBuilder private func collectionControls(_ service: ServiceMonitorService, now: Date) -> some View {
        let binding = registered.map { workspace.paletteMonitorBinding($0.scope) }
            ?? workspace.monitorLocalBinding()
        let suffix = service.accessibilitySuffix
        HStack {
            Button(L("采集 SSH 健康快照"), systemImage: "waveform.path") {
                collectionSheet = CollectionSheet(service: service)
            }
            .disabled(binding?.health.supports(ServiceMonitorAPI.healthCollectionCapability) != true
                      || store.collecting[service] != nil)
            .accessibilityIdentifier("monitor-collect-\(suffix)")
            if store.collecting[service] != nil {
                ProgressView(L("正在采集 SSH 健康快照…"))
                    .controlSize(.small)
                    .accessibilityIdentifier("monitor-collect-progress-\(suffix)")
            }
        }
        if let binding, !binding.health.supports(ServiceMonitorAPI.healthCollectionCapability) {
            warning(HealthCollectionIssue.unsupported.label)
        }
        switch store.collection[service] {
        case .collected(let collected):
            VStack(alignment: .leading, spacing: 8) {
                snapshotDetails(collected, heading: L("本次 SSH 健康采集"), now: now)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("monitor-collect-result-\(suffix)")
        case .failed(let issue):
            warning(issue.label)
                .accessibilityIdentifier("monitor-collect-error-\(suffix)")
        case nil:
            EmptyView()
        }
    }

    private func showsSavedSnapshot(_ service: ServiceMonitorService, saved: ServiceMonitorSnapshot?) -> Bool {
        guard case .collected(let active) = store.collection[service], let activeDate = active.date else { return true }
        return (saved?.date).map { $0 > activeDate } == true
    }

    @ViewBuilder private func savedSnapshot(_ sample: ServiceMonitorSample, now: Date) -> some View {
        if let snapshot = sample.snapshot.value {
            if snapshot.date != nil {
                snapshotDetails(snapshot, heading: L("服务保存的 SSH 健康快照"), now: now)
            } else {
                Text(L("此服务暂无已保存的健康快照。刷新只读取服务已保存的结果。"))
                    .foregroundStyle(.secondary)
            }
        } else if let issue = sample.snapshot.issue { warning(issue.label) }
    }

    @ViewBuilder private func snapshotDetails(_ snapshot: ServiceMonitorSnapshot, heading: String, now: Date) -> some View {
        if let date = snapshot.date, let hosts = snapshot.hosts {
            let timestamp = date.formatted(date: .abbreviated, time: .standard)
            Text(L("\(heading) · 采集于 \(timestamp)"))
                .font(.caption).foregroundStyle(.secondary)
            if snapshot.isStale(at: now) { warning(L("此快照已超过 15 分钟。")) }
            details([(L("采集耗时（毫秒）"), number(snapshot.totalMs))])
            if hosts.isEmpty { Text(L("此快照没有主机记录。")).foregroundStyle(.secondary) }
            ForEach(Array(hosts.enumerated()), id: \.offset) { _, host in
                DisclosureGroup {
                    details([(L("SSH 延迟（毫秒）"), number(host.latencyMs)), (L("运行时间"), host.uptime ?? "—"),
                             (L("系统负载"), host.loadAvg ?? "—"), (L("磁盘用量"), host.diskUsage ?? "—"),
                             (L("内存用量"), host.memoryUsage ?? "—")])
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(host.host, value: host.statusLabel)
                        if let error = host.error { warning(error) }
                    }
                }
                .accessibilityIdentifier("monitor-snapshot-host-\(host.host)")
            }
        }
    }

    private func diagnostics(_ sample: ServiceMonitorSample) -> some View {
        details([(L("健康端点响应"), flag(sample.process.ok)), (L("配置目录可用"), flag(sample.process.configDirAvailable)),
                 (L("内嵌 SSH 可用"), flag(sample.process.embeddedSshAvailable)),
                 (L("内嵌密钥生成可用"), flag(sample.process.embeddedKeygenAvailable)),
                 (L("运行指标"), sample.counters.issue?.label ?? L("通过")),
                 (L("指标趋势"), sample.trend.issue?.label ?? L("通过")),
                 (L("健康快照"), sample.snapshot.issue?.label ?? (sample.snapshot.value?.date == nil
                                                                    ? L("暂无已保存的快照") : L("通过")))])
    }

    @ViewBuilder private func diagnosticProbe(_ service: ServiceMonitorService) -> some View {
        HStack {
            Button(service == .local ? L("核对本机进程") : L("运行服务诊断")) {
                Task { await store.diagnose(service, local: workspace.monitorLocalBinding()) }
            }
            .disabled(store.diagnosing.contains(service))
            .accessibilityIdentifier("monitor-probe-\(service.accessibilitySuffix)")
            if store.diagnosing.contains(service) { ProgressView().controlSize(.small) }
        }
        if let report = store.diagnostics[service] {
            let timestamp = report.checkedAt.formatted(date: .abbreviated, time: .standard)
            Text(L("诊断检查于 \(timestamp)")).font(.caption).foregroundStyle(.secondary)
            switch report.data.value {
            case .local(let state): Text(state.label)
            case .remote(let remote):
                details(remote.checks.compactMap { check in check.label.map { ($0, check.status.label) } })
            case nil:
                if let issue = report.data.issue { warning(issue.label) }
            }
        }
    }

    @ViewBuilder private func doctor(_ service: ServiceMonitorService) -> some View {
        let suffix = service.accessibilitySuffix
        HStack {
            Button(L("运行 CLI Doctor")) {
                copiedDoctor = nil
                Task { await store.runDoctor(service) }
            }
            .disabled(store.runningDoctor[service] != nil)
            .accessibilityIdentifier("monitor-doctor-\(suffix)")
            if store.runningDoctor[service] != nil {
                ProgressView(L("正在运行 CLI Doctor…"))
                    .controlSize(.small)
                    .accessibilityIdentifier("monitor-doctor-progress-\(suffix)")
            }
        }
        if let report = store.doctorReports[service] {
            VStack(alignment: .leading, spacing: 8) {
                if let failure = report.failure { warning(failure) }
                if let summary = report.summary {
                    Text(summary)
                    Button(L("复制诊断摘要"), systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(summary, forType: .string)
                        copiedDoctor = service
                    }
                    .accessibilityIdentifier("monitor-doctor-copy-\(suffix)")
                    if copiedDoctor == service { Text(L("已复制诊断摘要。")).font(.caption) }
                }
                if !report.output.isEmpty {
                    DisclosureGroup(L("完整诊断结果")) {
                        Text(report.output)
                            .font(.system(.caption, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityIdentifier("monitor-doctor-full-\(suffix)")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("monitor-doctor-result-\(suffix)")
        }
    }

    private func details(_ rows: [(String, String)]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 5) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.0).foregroundStyle(.secondary)
                    Text(row.1).monospacedDigit().textSelection(.enabled)
                }
            }
        }
        .font(.callout)
    }

    private func flag(_ value: Bool?) -> String {
        value.map { $0 ? L("通过") : L("失败") } ?? L("当前服务未报告")
    }

    private func number(_ value: UInt64?) -> String { value?.formatted() ?? "—" }
    private func decimal(_ value: Double?) -> String {
        value?.formatted(.number.precision(.fractionLength(0...2))) ?? "—"
    }

    private func warning(_ text: String, icon: String = "info.circle") -> some View {
        Label(text, systemImage: icon).font(.caption).foregroundStyle(.orange)
    }

    private func renderExport(copy: Bool) {
        guard store.selected.contains(where: { store.records[$0] != nil }) else {
            exportNotice = L("暂无可导出的监控数据。")
            return
        }
        do {
            let data = try store.export()
            if copy {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
                exportNotice = L("已复制脱敏监控数据。")
            } else {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                panel.nameFieldStringValue = "agent2ssh-monitor.json"
                guard panel.runModal() == .OK, let target = panel.url else { return }
                try data.write(to: target, options: .atomic)
                exportNotice = L("已导出脱敏监控数据。")
            }
        } catch {
            exportNotice = L("无法保存监控数据。")
        }
    }
}
