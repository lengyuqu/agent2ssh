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
    @Environment(\.dismiss) private var dismiss

    @State private var stage: NetcattyImportStage = .choosing
    @State private var path = ""
    @State private var service = ""
    @State private var skipCredentials = false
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
                              skipCredentials: skipCredentials)
    }

    /// Whether the preview on screen still describes what a confirm would send,
    /// judged by the options only. The content check is asynchronous and happens
    /// in `confirm()`; this is what gates the button.
    private var previewIsCurrent: Bool {
        stage.hasPlan && previewed?.options == options
    }

    private var canPreview: Bool {
        !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && path.hasPrefix("/") && !stage.isBusy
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
            if let message { HostOperationMessage(text: message) }
            footer
        }
        .padding(20).frame(width: 620)
        .interactiveDismissDisabled(stage.isBusy)
        .sheet(item: $unlock) { intent in
            SecretEntrySheet(title: intent.title, detail: L("导入含密码的备份需要先解锁凭据库。"),
                             fieldLabel: L("主密码"),
                             confirmation: intent == .initialize, submitLabel: intent.title) {
                workspace.credentials.unlock(intent, password: $0)
            }
            .onDisappear {
                // Whatever happened, the previous plan was made under the old
                // store state: require a fresh preview before any write.
                previewed = nil
                if case .previewed = stage { stage = .options }
                message = L("凭据库状态可能已变化，请重新预览后再确认导入。")
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            guard case let .success(url) = result else { return }
            // The daemon reads the path, so it must be a plain filesystem path it
            // can open; a security-scoped URL's path is what it can use.
            path = url.path
            previewed = nil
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
                    .disabled(stage.isBusy)
                    .accessibilityIdentifier("netcatty-pick")
                if !path.isEmpty {
                    Button(L("清除")) { path = ""; previewed = nil; stage = .choosing; message = nil }
                        .disabled(stage.isBusy)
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
                    .disabled(stage.isBusy)
                    .onChange(of: service) { _, _ in invalidatePreview() }
                    .accessibilityIdentifier("netcatty-service")
                Spacer()
            }
            Toggle(L("跳过凭据（密码与备份引用的密钥都不导入）"), isOn: $skipCredentials)
                .disabled(stage.isBusy)
                .onChange(of: skipCredentials) { _, _ in invalidatePreview() }
                .accessibilityIdentifier("netcatty-skip-credentials")
            Text(L("导入的密码会在本机加密保存。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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

    private var footer: some View {
        HStack(spacing: 8) {
            if locked, workspace.credentials.status?.intent != nil {
                Button(L("解锁凭据库…")) { requestUnlock() }
                    .accessibilityIdentifier("netcatty-unlock")
            }
            Spacer()
            Button(stage.isBusy ? L("请稍候") : L("关闭"), role: .cancel) { dismiss() }
                .disabled(stage.isBusy)
                .accessibilityIdentifier("netcatty-cancel")
            if case .imported = stage {
                Button(L("完成")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("netcatty-done")
            } else {
                Button(L("预览")) { preview() }
                    .disabled(!canPreview)
                    .accessibilityIdentifier("netcatty-preview")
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
        if case .previewed = stage { stage = .options }
    }

    private func preview() {
        let request = options.request
        let options = options
        let revision = revision
        stage = .previewing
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
                guard revision == self.revision else {
                    stage = .options
                    previewed = nil
                    message = L("本地服务实例已变化，请重新预览。")
                    return
                }
                previewed = NetcattyImportPreview(
                    options: options, contentDigest: content.digest,
                    contentBytes: content.bytes, revision: revision ?? UUID())
                stage = .previewed(report)
            } catch {
                stage = .options
                previewed = nil
                message = error.localizedDescription
                locked = (error as? DaemonError)?.status == 409
            }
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
        let request = options.confirmRequest
        let revision = revision
        stage = .importing
        message = nil
        locked = false
        Task {
            do {
                // Re-read the bytes before writing. Options being equal is not
                // enough: the backup can be rewritten under the same path, and
                // then a confirmation would import hosts the user never saw.
                let content = try await NetcattyContentDigest.read(path: options.path)
                guard plan.matches(options: options, digest: content.digest,
                                   bytes: content.bytes, revision: revision ?? UUID()) else {
                    stage = .options
                    previewed = nil
                    message = L("备份内容或选项在预览后发生了变化，请重新预览后再确认。")
                    return
                }
                let report = try await workspace.importNetcatty(request, revision: revision)
                stage = .imported(report)
            } catch {
                stage = .previewed(NetcattyImportReport.empty)
                // Re-preview is required: a failed import may have written part
                // of the backup, so the old plan is no longer the truth.
                previewed = nil
                stage = .options
                message = error.localizedDescription
                locked = (error as? DaemonError)?.status == 409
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

extension NetcattyImportReport {
    /// A placeholder for the failure path, so `stage` can be reset without a
    /// second optional. Never shown: the stage moves to `.options` instead.
    static let empty = NetcattyImportReport(
        dryRun: true, hostsPlanned: 0, hostsImported: [], hostsSkippedExisting: [],
        hostsRenamed: [], keysWritten: [], keysSkippedExisting: [], passwordsSealed: 0,
        groupsCreated: [], snippetsImported: [], snippetsSkippedExisting: [],
        jumpHostsLinked: 0, warnings: [], forwardsNotImported: [])
}
