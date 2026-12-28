import SwiftUI
import UniformTypeIdentifiers

/// Settings → 导入 → Netcatty 备份.
///
/// One sheet, staged: pick a file, set options, preview, confirm, import, read
/// the result. The stages exist because the daemon's importer writes when
/// `dryRun` is false and defaults to a write when the field is missing — so a
/// preview is the only thing standing between a click and a real import.
///
/// The client never decodes a backup. Electron's `safeStorage` vault, the key
/// material and the conflict rules are all the daemon's; this view only carries
/// a path and three options and shows the report it gets back.
struct NetcattyImportSheet: View {
    let workspace: Workspace
    let revision: UUID?
    var onImported: (NetcattyImportReport) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss

    @State private var stage: NetcattyImportStage = .choosing
    @State private var path = ""
    @State private var service = ""
    @State private var skipCredentials = false
    @State private var incremental = true
    @State private var selective = false
    @State private var selectedPreview: NetcattyImportReport?
    @State private var selectedPreviewRequest: NetcattyImportRequest?
    @State private var selectionBusy = false
    @State private var selectedRows: Set<Int> = []
    @State private var conflicts: [Int: String] = [:]
    @State private var choosing = false
    @State private var message: String?
    /// Set when the daemon refuses because the credential store is locked, so
    /// the sheet can offer an unlock and a re-preview instead of a dead end.
    @State private var locked = false
    /// What the visible preview was built from: the options **and** a digest of
    /// the file's bytes at that moment. Options alone cannot see the backup
    /// being rewritten under the same path, which is how a confirmation can
    /// import more hosts than the preview showed.
    @State private var previewed: NetcattyImportPreview?
    /// The unlock sheet, when the daemon refused for a locked store.
    @State private var unlock: UnlockIntent?

    private var options: NetcattyImportOptions {
        NetcattyImportOptions(path: path.trimmingCharacters(in: .whitespacesAndNewlines),
                              service: service.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  ? nil : service.trimmingCharacters(in: .whitespacesAndNewlines),
                              skipCredentials: skipCredentials,
                              incremental: workspace.supportsShared("netcatty.incremental") ? incremental : nil)
    }

    /// Whether the preview on screen still describes what a confirm would send,
    /// judged by the options only. The content check is asynchronous and happens
    /// in `confirm()`; this is what gates the button.
    private var previewIsCurrent: Bool {
        guard stage.hasPlan, previewed?.options == options, workspace.available,
              revision == workspace.hostRevision, !selectionBusy else { return false }
        if options.incremental != nil {
            guard case let .previewed(report) = stage, report.planToken != nil else { return false }
        }
        if incrementalEnabled && (selective || !conflicts.isEmpty) {
            guard !selective || !selectedRows.isEmpty else { return false }
            return selectedPreview != nil && selectedPreviewRequest == selectionPreviewRequest()
        }
        return true
    }

    private var incrementalEnabled: Bool { options.incremental == true }

    private var canPreview: Bool {
        !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && path.hasPrefix("/") && !stage.isBusy && !selectionBusy
            && workspace.available && revision == workspace.hostRevision
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("导入 Netcatty 备份")).font(.title2.bold())
            Text(L("由本地服务读取并解密备份，本窗口不解析备份内容。先预览，确认后才写入。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            fileSection
            optionsSection
            Divider()
            stageSection
            if stage.hasPlan, let selectedPreview, selectedPreviewRequest == selectionPreviewRequest() {
                Text(L("所选操作预览")).font(.caption.bold())
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(selectedPreview.detailLines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption)
                        }
                        ForEach(selectedPreview.hostsDispositions ?? []) { row in
                            dispositionRow(row, editable: false)
                        }
                    }
                }.frame(maxHeight: 160)
            }
            if let message { HostOperationMessage(text: message) }
            footer
        }
        .padding(20).frame(width: 620)
        .interactiveDismissDisabled(stage.isBusy || selectionBusy)
        .sheet(item: $unlock) { intent in
            SecretEntrySheet(title: intent.title, detail: L("导入含密码的备份需要先解锁凭据库。"),
                             fieldLabel: L("主密码"),
                             confirmation: intent == .initialize, submitLabel: intent.title) {
                workspace.credentials.unlock(intent, password: $0)
            }
            .onDisappear {
                // Whatever happened, the previous plan was made under the old
                // store state: require a fresh preview before any write.
                invalidatePreview()
                message = L("凭据库状态可能已变化，请重新预览后再确认导入。")
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            guard case let .success(url) = result else { return }
            // The daemon reads the path, so it must be a plain filesystem path it
            // can open; a security-scoped URL's path is what it can use.
            path = url.path
            invalidatePreview()
            stage = .options
            message = nil
        }
    }

    // MARK: Sections

    private var fileSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(L("备份文件")) {
                Text(path.isEmpty ? L("尚未选择") : path)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2).truncationMode(.middle)
            }
            .accessibilityIdentifier("netcatty-path")
            HStack {
                Button(L("选择备份文件…")) { choosing = true }
                    .disabled(stage.isBusy || selectionBusy)
                    .accessibilityIdentifier("netcatty-pick")
                if !path.isEmpty {
                    Button(L("清除")) { path = ""; invalidatePreview(); stage = .choosing; message = nil }
                        .disabled(stage.isBusy || selectionBusy)
                }
                Spacer()
            }
        }
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("服务名")).font(.caption.weight(.medium)).frame(width: 78, alignment: .leading)
                TextField(L("可选，例如 default"), text: $service)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                    .disabled(stage.isBusy || selectionBusy)
                    .onChange(of: service) { _, _ in invalidatePreview() }
                    .accessibilityIdentifier("netcatty-service")
                Spacer()
            }
            Toggle(L("跳过凭据（密码与备份引用的密钥都不导入）"), isOn: $skipCredentials)
                .disabled(stage.isBusy || selectionBusy)
                .onChange(of: skipCredentials) { _, _ in invalidatePreview() }
                .accessibilityIdentifier("netcatty-skip-credentials")
            if workspace.supportsShared("netcatty.incremental") {
                Toggle(L("增量迁移（选择主机及冲突处理）"), isOn: $incremental)
                    .disabled(stage.isBusy || selectionBusy)
                    .onChange(of: incremental) { _, _ in invalidatePreview() }
                    .accessibilityIdentifier("netcatty-incremental")
                if incremental {
                    Toggle(L("仅迁移所选主机"), isOn: $selective)
                        .disabled(stage.isBusy || selectionBusy)
                        .onChange(of: selective) { _, _ in selectedPreview = nil }
                    if selective {
                        Text(L("选择性迁移只导入所选主机及其依赖。")).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if !skipCredentials {
                Text(L("导入的密码会在本机加密保存。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var stageSection: some View {
        switch stage {
        case .choosing, .options:
            EmptyView()
        case .previewing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("正在预览…")).foregroundStyle(.secondary)
            }
        case .importing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("正在导入…")).foregroundStyle(.secondary)
            }
        case let .previewed(report):
            reportBody(report, preview: true)
        case let .imported(report):
            reportBody(report, preview: false)
        }
    }

    private func reportBody(_ report: NetcattyImportReport, preview: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(report.headline).font(.callout.weight(.semibold))
                .accessibilityIdentifier(preview ? "netcatty-preview-headline" : "netcatty-result-headline")
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(report.detailLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let rows = report.hostsDispositions {
                        Divider()
                        ForEach(rows) { row in
                            dispositionRow(row, editable: preview && incrementalEnabled)
                        }
                    }
                    if report.detailLines.isEmpty {
                        Text(L("备份中没有可导入的内容。")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxHeight: 210)
            .accessibilityIdentifier(preview ? "netcatty-preview-detail" : "netcatty-result-detail")
            if preview {
                Text(L("预览不写入任何内容。确认后按上述选项正式导入；导入完成后会刷新主机、分组、密钥与命令片段。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func dispositionRow(_ row: NetcattyImportReport.Disposition, editable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                if editable && selective && row.selectable {
                    Toggle("", isOn: Binding(get: { selectedRows.contains(row.id) }, set: { selected in
                        if selected { selectedRows.insert(row.id) } else { selectedRows.remove(row.id) }
                        selectedPreview = nil
                    }))
                    .labelsHidden().disabled(selectionBusy)
                    .accessibilityIdentifier("netcatty-row-\(row.id)")
                }
                Text(row.sourceLabel + " → " + row.alias).fontWeight(.medium)
                Spacer()
                Text(row.disposition).foregroundStyle(row.disposition == "conflict" ? .orange : .secondary)
            }
            if let target = row.target {
                Text(verbatim: "\(target.alias) · \(target.username.map { $0 + "@" } ?? "")\(target.hostname):\(target.port) · \(target.group)")
                    .foregroundStyle(.secondary)
                if let jump = target.jumpAlias { Text(L("跳板：\(jump)")).foregroundStyle(.secondary) }
                if let proxy = target.proxyId { Text(L("代理：\(proxy)")).foregroundStyle(.secondary) }
                if let key = target.keyPath { Text(L("密钥：\(key)")).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            Text(row.reason + (row.changes.isEmpty ? "" : " · " + row.changes.joined(separator: ", ")))
                .foregroundStyle(.secondary)
            if editable && row.disposition == "conflict" && (!selective || selectedRows.contains(row.id)) {
                Picker(L("冲突处理"), selection: Binding(get: { conflicts[row.id] ?? "skip" }, set: {
                    if $0 == "skip" { conflicts.removeValue(forKey: row.id) } else { conflicts[row.id] = $0 }
                    selectedPreview = nil
                })) {
                    Text(L("跳过")).tag("skip")
                    Text(L("覆盖现有主机")).tag("overwrite")
                    Text(L("保留副本")).tag("copy")
                }
                .pickerStyle(.segmented).disabled(selectionBusy)
                .accessibilityIdentifier("netcatty-conflict-\(row.id)")
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if locked, workspace.credentials.status?.intent != nil {
                Button(L("解锁凭据库…")) { requestUnlock() }
                    .disabled(stage.isBusy || selectionBusy)
                    .accessibilityIdentifier("netcatty-unlock")
            }
            Spacer()
            Button(stage.isBusy || selectionBusy ? L("请稍候") : L("关闭"), role: .cancel) { dismiss() }
                .disabled(stage.isBusy || selectionBusy)
                .accessibilityIdentifier("netcatty-cancel")
            if case .imported = stage {
                Button(L("完成")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("netcatty-done")
            } else {
                Button(L("预览")) { preview() }
                    .disabled(!canPreview)
                    .accessibilityIdentifier("netcatty-preview")
                if stage.hasPlan && incrementalEnabled && (selective || !conflicts.isEmpty) {
                    Button(L("预览所选")) { previewSelection() }
                        .disabled(selectionBusy || (selective && selectedRows.isEmpty))
                    if selectionBusy { ProgressView().controlSize(.mini) }
                }
                Button(L("确认导入")) { confirm() }
                    .keyboardShortcut(.defaultAction)
                    // Only a current preview may write: a changed path, service
                    // or option means the plan on screen is no longer what would
                    // be imported.
                    .disabled(!previewIsCurrent || stage.isBusy)
                    .accessibilityIdentifier("netcatty-confirm")
            }
        }
    }

    // MARK: Actions

    /// Any change to the inputs drops the plan: confirming afterwards would
    /// import something the user never saw.
    private func invalidatePreview() {
        previewed = nil
        selectedPreview = nil
        selectedPreviewRequest = nil
        if case .previewed = stage { stage = .options }
    }

    private func preview() {
        guard canPreview else { return }
        let request = options.request
        let options = options
        let revision = revision
        stage = .previewing
        selectedPreview = nil
        selectedPreviewRequest = nil
        message = nil
        locked = false
        Task {
            do {
                // The digest is taken **before** the daemon reads the file, and
                // over the same path. If the file changes between the two reads
                // the confirmation will notice; if it changed before this read,
                // the preview already reflects the new content.
                let content = try await NetcattyContentDigest.read(path: options.path)
                let report = try await workspace.importNetcatty(request, revision: revision)
                guard revision == workspace.hostRevision, options == self.options else {
                    stage = .options
                    previewed = nil
                    message = L("本地服务实例已变化，请重新预览。")
                    return
                }
                previewed = NetcattyImportPreview(
                    options: options, contentDigest: content.digest,
                    contentBytes: content.bytes, revision: revision ?? UUID())
                selectedRows = Set((report.hostsDispositions ?? []).filter {
                    $0.disposition == "imported" || $0.disposition == "updated"
                }.map(\.id))
                conflicts = [:]
                stage = .previewed(report)
            } catch {
                stage = .options
                previewed = nil
                message = error.localizedDescription
                locked = NetcattyImportOptions.isCredentialConflict(error)
            }
        }
    }

    private func selectionFields(_ request: inout NetcattyImportRequest) {
        request.selectedIndices = selective ? selectedRows.sorted() : nil
        let considered = conflicts.keys.filter { !selective || selectedRows.contains($0) }
        request.overwriteConflicts = considered.filter { conflicts[$0] == "overwrite" }.sorted()
        request.copyConflicts = considered.filter { conflicts[$0] == "copy" }.sorted()
    }

    private func selectionPreviewRequest() -> NetcattyImportRequest {
        var request = options.request
        selectionFields(&request)
        return request
    }

    private func previewSelection() {
        guard !selectionBusy, case let .previewed(original) = stage,
              let plan = previewed, plan.options == options, let token = original.planToken,
              revision == workspace.hostRevision, (!selective || !selectedRows.isEmpty) else { return }
        let options = options
        let request = selectionPreviewRequest()
        selectionBusy = true
        selectedPreview = nil
        selectedPreviewRequest = nil
        message = nil
        Task {
            defer { selectionBusy = false }
            do {
                let digest = try await NetcattyContentDigest.read(path: options.path)
                guard plan.matches(options: options, digest: digest.digest, bytes: digest.bytes,
                                   revision: revision ?? UUID()) else {
                    invalidatePreview()
                    message = L("预览已过期，请重新预览后再确认。")
                    return
                }
                let result = try await workspace.importNetcatty(request, revision: revision)
                guard revision == workspace.hostRevision, result.planToken == token,
                      request == selectionPreviewRequest() else {
                    invalidatePreview()
                    message = L("预览已过期，请重新预览后再确认。")
                    return
                }
                selectedPreview = result
                selectedPreviewRequest = request
            } catch { self.message = error.localizedDescription }
        }
    }

    private func confirm() {
        // The guard is repeated here rather than trusted from the button's
        // `disabled`: a stale dialog or a keyboard shortcut can still call this.
        guard previewIsCurrent, let plan = previewed, plan.options == options else {
            message = L("预览已过期，请重新预览后再确认。")
            stage = .options
            return
        }
        let confirmedOptions = options
        var request = confirmedOptions.confirmRequest
        if confirmedOptions.incremental != nil {
            guard case let .previewed(report) = stage, let token = report.planToken else {
                message = L("预览已过期，请重新预览后再确认。")
                return
            }
            request.expectedPlan = token
            if incrementalEnabled { selectionFields(&request) }
        }
        let revision = revision
        stage = .importing
        message = nil
        locked = false
        Task {
            do {
                // Re-read the bytes before writing. Options being equal is not
                // enough: the backup can be rewritten under the same path, and
                // then a confirmation would import hosts the user never saw.
                let content = try await NetcattyContentDigest.read(path: confirmedOptions.path)
                guard revision == workspace.hostRevision, confirmedOptions == options,
                      plan.matches(options: confirmedOptions, digest: content.digest,
                                   bytes: content.bytes, revision: revision ?? UUID()) else {
                    stage = .options
                    previewed = nil
                    message = L("备份内容或选项在预览后发生了变化，请重新预览后再确认。")
                    return
                }
                let report = try await workspace.importNetcatty(request, revision: revision)
                selectedPreview = nil
                selectedPreviewRequest = nil
                stage = .imported(report)
                onImported(report)
            } catch {
                // A failed import may have written part of the backup.
                invalidatePreview()
                stage = .options
                message = error.localizedDescription
                locked = NetcattyImportOptions.isCredentialConflict(error)
            }
        }
    }

    /// Opens the same master-password sheet the host editor uses. After it
    /// succeeds the user must preview again: the store's state is one of the
    /// inputs the previous plan was built under.
    private func requestUnlock() {
        unlock = workspace.credentials.status?.intent
    }
}
