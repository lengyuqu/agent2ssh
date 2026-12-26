import SwiftUI

struct RemoteServiceNetcattyView: View {
    private enum ConflictAction: String {
        case skip, overwrite, copy
    }

    private struct Plan {
        let request: NetcattyImportRequest
        let report: NetcattyImportReport
    }

    let workspace: Workspace
    let target: RemoteServiceManagementTarget
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var service = ""
    @State private var skipCredentials = true
    @State private var plan: Plan?
    @State private var result: NetcattyImportReport?
    @State private var selective = false
    @State private var selectedRows: Set<Int> = []
    @State private var conflictActions: [Int: ConflictAction] = [:]
    @State private var reviewedSelection: Plan?
    @State private var busy = false
    @State private var unknown = false
    @State private var message: String?

    private var current: Bool { workspace.remoteServiceManagementTarget == target }

    private var needsSelectionPreview: Bool { selective || !conflictActions.isEmpty }
    private var confirmed: Plan? { needsSelectionPreview ? reviewedSelection : plan }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("导入 Netcatty 备份 · \(target.service)")).font(.headline)
            Text(L("填写远程服务设备上的绝对路径。解密和导入在该设备进行。"))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading) {
                TextField(L("远程服务上的绝对路径"), text: $path)
                    .accessibilityIdentifier("remote-service-netcatty-path")
                TextField(L("Netcatty 服务名称（可选）"), text: $service)
                    .accessibilityIdentifier("remote-service-netcatty-service")
                Toggle(L("跳过密码、私钥和口令"), isOn: $skipCredentials)
                    .disabled(!target.trusted)
                    .accessibilityIdentifier("remote-service-netcatty-skip-credentials")
            }.disabled(busy || result != nil || unknown)
            if !target.trusted {
                Text(L("在服务设备上导入凭据，或使用 HTTPS 或回环连接。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let report = result ?? reviewedSelection?.report ?? plan?.report {
                VStack(alignment: .leading, spacing: 5) {
                    Text(report.headline).font(.subheadline.bold())
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(report.detailLines.enumerated()), id: \.offset) { _, line in
                                Text(line).textSelection(.enabled)
                            }
                            if let rows = plan?.report.hostsDispositions, !rows.isEmpty {
                                Divider()
                                Toggle(L("仅导入所选主机"), isOn: $selective)
                                    .accessibilityIdentifier("remote-service-netcatty-selective")
                                    .disabled(busy)
                                    .onChange(of: selective) { _, _ in reviewedSelection = nil }
                                ForEach(rows) { dispositionRow($0) }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 220)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("remote-service-netcatty-report")
            }
            if let message {
                Text(message).foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("remote-service-netcatty-status")
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(result == nil && !unknown ? L("取消") : L("完成"), role: .cancel) { dismiss() }
                    .disabled(busy)
                if result == nil && !unknown {
                    Button(L("预览")) { Task { await preview() } }
                        .disabled(!current || busy || path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("remote-service-netcatty-preview")
                    if let plan, needsSelectionPreview {
                        Button(L("预览所选")) { Task { await previewSelection(plan) } }
                            .disabled(!current || busy || (selective && selectedRows.isEmpty))
                            .accessibilityIdentifier("remote-service-netcatty-preview-selection")
                    }
                    if plan != nil {
                        Button(L("确认导入")) {
                            guard let confirmed else { return }
                            Task { await apply(confirmed) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!current || busy || confirmed == nil)
                        .accessibilityIdentifier("remote-service-netcatty-confirm")
                    }
                }
            }
        }
        .padding(16).frame(width: 545)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-service-netcatty-sheet")
        .interactiveDismissDisabled(busy)
        .onChange(of: path) { _, _ in invalidate() }
        .onChange(of: service) { _, _ in invalidate() }
        .onChange(of: skipCredentials) { _, _ in invalidate() }
    }

    private func dispositionRow(_ row: NetcattyImportReport.Disposition) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                if selective && row.selectable {
                    Toggle("", isOn: Binding(get: { selectedRows.contains(row.id) }, set: { selected in
                        if selected { selectedRows.insert(row.id) } else { selectedRows.remove(row.id) }
                        reviewedSelection = nil
                    }))
                    .labelsHidden()
                    .accessibilityLabel(row.alias)
                    .accessibilityIdentifier("remote-service-netcatty-row-\(row.id)")
                }
                Text("\(row.sourceLabel) → \(row.alias) · \(row.disposition)")
            }
            if row.disposition == "conflict" && (!selective || selectedRows.contains(row.id)) {
                Picker(L("冲突处理"), selection: Binding(get: { conflictActions[row.id] ?? .skip }, set: { action in
                    conflictActions[row.id] = action == .skip ? nil : action
                    reviewedSelection = nil
                })) {
                    Text(L("跳过")).tag(ConflictAction.skip)
                    Text(L("覆盖现有主机")).tag(ConflictAction.overwrite)
                    Text(L("保留副本")).tag(ConflictAction.copy)
                }
                .accessibilityIdentifier("remote-service-netcatty-conflict-\(row.id)")
            }
        }
        .disabled(busy)
    }

    private func invalidate() {
        plan = nil
        reviewedSelection = nil
        selective = false
        selectedRows = []
        conflictActions = [:]
        message = nil
    }

    private func preview() async {
        let serviceName = service.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = NetcattyImportRequest(path: path.trimmingCharacters(in: .whitespacesAndNewlines),
            dryRun: true, service: serviceName.isEmpty ? nil : serviceName,
            skipCredentials: skipCredentials, incremental: true)
        await perform {
            invalidate()
            let report = try await workspace.remoteNetcatty(request, target: target)
            guard report.dryRun, let token = report.planToken, !token.isEmpty else {
                throw DaemonError(message: L("服务未返回可确认的导入预览。"))
            }
            var confirmed = request
            confirmed.dryRun = false
            confirmed.expectedPlan = token
            selectedRows = Set((report.hostsDispositions ?? []).filter { $0.selectable && $0.disposition != "conflict" }.map(\.id))
            plan = Plan(request: confirmed, report: report)
        }
    }

    private func previewSelection(_ original: Plan) async {
        var revision = original.request
        if selective { revision.selectedIndices = selectedRows.sorted() }
        let rows = conflictActions.keys.filter { !selective || selectedRows.contains($0) }
        revision.overwriteConflicts = rows.filter { conflictActions[$0] == .overwrite }.sorted()
        revision.copyConflicts = rows.filter { conflictActions[$0] == .copy }.sorted()
        var preview = revision
        preview.dryRun = true
        preview.expectedPlan = nil
        await perform {
            reviewedSelection = nil
            let report = try await workspace.remoteNetcatty(preview, target: target)
            guard report.dryRun, report.planToken == original.report.planToken else {
                invalidate()
                message = L("备份或服务配置已变化，请重新预览。")
                return
            }
            reviewedSelection = Plan(request: revision, report: report)
        }
    }

    private func apply(_ confirmed: Plan) async {
        await perform {
            invalidate()
            let report = try await workspace.remoteNetcatty(confirmed.request, target: target)
            guard !report.dryRun else {
                throw DaemonError(message: L("服务未确认本次导入，请在原服务核对结果。"), kind: .resultUnknown)
            }
            result = report
        }
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard current, !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        do { try await operation() }
        catch {
            let failure = error as? DaemonError
            unknown = failure?.kind == .resultUnknown
            message = failure?.code == "import_plan_changed" ? L("备份或服务配置已变化，请重新预览。") : error.localizedDescription
        }
    }
}
