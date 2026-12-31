import SwiftUI

/// Dataset V2 and the desktop's explicit V1 compatibility workflow.
struct WebDAVSyncView: View {
    let workspace: Workspace
    var confirmationMessage: (String) -> String = { $0 }
    private var store: WebDavStore { workspace.webdav }
    @State private var legacy = false

    var body: some View {
        Group {
            if store.dataset.supported {
                VStack(alignment: .leading, spacing: 0) {
                    if store.supportsWebDAV {
                        Picker(L("WebDAV 同步模式"), selection: $legacy) {
                            Text(L("多端同步（V2）")).tag(false)
                            Text(L("旧版备份（V1）")).tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .accessibilityIdentifier("webdav-mode")
                        Divider()
                    }
                    if legacy && store.supportsWebDAV {
                        legacyView
                    } else {
                        WebDavDatasetView(workspace: workspace)
                    }
                }
            } else {
                legacyView
            }
        }
        .onChange(of: store.pendingConfirmation?.id, initial: true) { _, confirmation in
            if confirmation != nil { legacy = true }
        }
        .onChange(of: store.dataset.palettePreviewID, initial: true) { _, request in
            if request != nil { legacy = false }
        }
    }

    @ViewBuilder private var legacyView: some View {
        let instance = workspace.instanceToken
        let revision = workspace.hostRevision
        let confirmation = store.pendingConfirmation
        Group {
            if !store.supportsWebDAV {
                Label(L("当前 daemon 不支持 WebDAV 同步（webdav.sync），WebDAV 设置已隐藏。更新 daemon 后可用，其他配置管理功能不受影响。"),
                      systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("webdav-unsupported")
            } else {
                content
            }
        }
        .task { await store.loadIfNeeded() }
        .onChange(of: workspace.isPresentedService) { _, presented in
            if !presented { store.cancelConfirmation() }
        }
        .onDisappear { store.cancelConfirmation() }
        // An automatic confirmationDialog dismissal can clear the plan
        // before the asynchronous button handler consumes it. A sheet
        // stays bound until confirmPending or explicit cancellation wins.
        .sheet(item: Binding(
            get: { workspace.isPresentedService ? store.pendingConfirmation : nil },
            set: { if $0 == nil, let confirmation { store.cancelConfirmation(id: confirmation.id) } }
        )) { plan in
            VStack(alignment: .leading, spacing: 14) {
                Text(plan.title).font(.headline)
                ScrollView {
                    Text(confirmationMessage(plan.message))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 225)
                HStack {
                    Spacer()
                    Button(L("取消"), role: .cancel) { store.cancelConfirmation(id: plan.id) }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("webdav-confirm-cancel")
                    Button(plan.confirmTitle, role: plan.isDestructive ? .destructive : nil) {
                        Task {
                            guard workspace.instanceToken == instance, workspace.hostRevision == revision,
                                  workspace.isPresentedService else {
                                store.cancelConfirmation(id: plan.id)
                                return
                            }
                            await store.confirmPending(id: plan.id, presentedWorkspace: workspace)
                        }
                    }
                    .accessibilityIdentifier("webdav-confirm")
                }
            }
            .padding(20)
            .frame(width: 480)
        }
    }

    private var content: some View {
        SettingsScrollReader {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if store.loading && store.config == nil {
                        ProgressView().controlSize(.small).accessibilityIdentifier("webdav-loading")
                    }
                    NoticeLineView(text: store.loadError, error: true, identifier: "webdav-load-error")
                    if store.config == nil && !store.loading && store.loadError == nil {
                        Text(L("尚未读取到 WebDAV 配置。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !store.dataset.supported {
                        Text(L("当前服务提供旧版备份。升级服务后可使用 V2 多端同步。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    form
                    if store.hasLocalAutoBackup { autoBackup }
                    actions
                    NoticeLineView(text: store.actionNotice, error: false, identifier: "webdav-notice")
                    NoticeLineView(text: store.actionError, error: true, identifier: "webdav-error")
                    if let pull = store.lastPull {
                        downloadCard(pull)
                    }
                    if let restore = store.lastRestore {
                        restoreCard(restore)
                    }
                    statusSection
                }
                .padding(14)
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L("启用 WebDAV 同步"), isOn: Binding(
                get: { store.draftEnabled }, set: { store.setEnabled($0) }))
                .disabled(store.busy != nil)
                .accessibilityIdentifier("webdav-enabled")
            LabeledContent("WebDAV URL") {
                TextField("https://dav.example/remote.php/dav/files/user", text: Binding(
                    get: { store.draftURL }, set: { store.setURL($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webdav-url")
            }
            .settingsAnchor(.webdav)
            LabeledContent(L("用户名")) {
                TextField(L("可选"), text: Binding(
                    get: { store.draftUsername }, set: { store.setUsername($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webdav-username")
            }
            LabeledContent(L("密码")) {
                SecureField(savedSecretPlaceholder(saveName: L("WebDAV 密码")), text: Binding(
                    get: { store.draftPassword }, set: { store.setPassword($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webdav-password")
            }
            secretCaption(configured: store.hasSavedPassword,
                          identifier: "webdav-password-state",
                          configuredText: L("HTTP 密码已保存在凭据库中，不会回显。留空保持不变；填写则替换。"),
                          missingText: L("尚未保存 HTTP 密码。"))
            if store.hasSavedPassword {
                Toggle(L("保存后清除已保存的 HTTP 密码"), isOn: Binding(
                    get: { store.draftClearPassword }, set: { store.setClearPassword($0) }))
                    .font(.caption)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webdav-clear-password")
            }
            LabeledContent(L("同步加密口令")) {
                SecureField(savedSecretPlaceholder(saveName: L("同步加密口令")), text: Binding(
                    get: { store.draftSyncPassword }, set: { store.setSyncPassword($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webdav-sync-password")
            }
            secretCaption(configured: store.hasSavedSyncPassword,
                          identifier: "webdav-sync-password-state",
                          configuredText: L("同步加密口令已保存在凭据库中，不会回显。留空保持不变；填写则替换。"),
                          missingText: L("尚未保存同步加密口令；启用同步前必须填写。"))
            if store.hasSavedSyncPassword {
                Toggle(L("保存后清除已保存的同步加密口令"), isOn: Binding(
                    get: { store.draftClearSyncPassword }, set: { store.setClearSyncPassword($0) }))
                    .font(.caption)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webdav-clear-sync-password")
            }
            LabeledContent(L("远端路径")) {
                TextField("agent2ssh/agent2ssh-sync.json", text: Binding(
                    get: { store.draftRemotePath }, set: { store.setRemotePath($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webdav-remote-path")
            }
            Text(L("凭据与加密口令只写入 daemon 凭据库，不会出现在界面回显、日志或复制内容中。凭据库锁定时保存凭据会被拒绝（409），未保存任何更改。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if store.formDirty {
                Label(L("有未保存的修改。刷新不会覆盖这些编辑；测试、上传、下载与恢复使用已保存的配置，请先保存。"),
                      systemImage: "pencil.circle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("webdav-dirty")
            }
        }
    }

    private var autoBackup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(L("本机 WebDAV 自动备份"), isOn: Binding(
                get: { store.autoBackupEnabled }, set: { store.setAutoBackupEnabled($0) }))
                .disabled(!store.canToggleAutoBackup)
                .accessibilityIdentifier("webdav-auto-backup")
            NoticeLineView(text: store.autoBackupState.message, error: store.autoBackupState.isError,
                           identifier: "webdav-auto-status")
            if store.supportsContextSync {
                Text(L("自动同步同一连接的档案和记忆（含历史）。普通配置仅备份，不会自动恢复。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.autoBackupNeedsReview {
                Button(L("读取状态以核对上传")) { Task { await store.reviewAutoBackup() } }
                    .disabled(store.busy != nil || store.loading)
                    .accessibilityIdentifier("webdav-auto-review")
            }
        }
    }

    private func savedSecretPlaceholder(saveName: String) -> String {
        let configured = saveName.contains("加密") ? store.hasSavedSyncPassword : store.hasSavedPassword
        return configured ? L("已保存，留空保留") : saveName
    }

    private func secretCaption(configured: Bool, identifier: String, configuredText: String,
                               missingText: String) -> some View {
        Text(configured ? configuredText : missingText)
            .font(.caption2).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(identifier)
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !store.canConfirmRemoteTarget {
                Text(L("当前服务无法核对上传和恢复的目标。请升级服务后再使用这两项操作。"))
                    .font(.caption).foregroundStyle(.orange)
            }
            if let busy = store.busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(busyText(busy)).font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("webdav-busy")
            }
            HStack(spacing: 8) {
                Button(L("保存配置")) { Task { await store.save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webdav-save")
                Button(L("测试连接")) { Task { await store.testConnection() } }
                    .disabled(store.busy != nil || store.formDirty || store.config == nil)
                    .accessibilityIdentifier("webdav-test")
                Button(L("立即上传…")) { store.beginPush() }
                    .disabled(!workspace.isPresentedService || store.pushUnavailableReason != nil)
                    .accessibilityIdentifier("webdav-push")
            }
            HStack(spacing: 8) {
                Button(L("下载备份（不修改本地配置）")) { Task { await store.pullBackup() } }
                    .disabled(store.busy != nil || store.formDirty || store.config?.configured != true)
                    .accessibilityIdentifier("webdav-pull")
                Button(L("恢复云端配置…")) { store.beginRestoreRemote() }
                    .disabled(!store.canConfirmRemoteTarget || store.busy != nil || store.formDirty || store.config?.configured != true)
                    .accessibilityIdentifier("webdav-restore-remote")
            }
            Text(L("「下载备份」只下载、解密并校验备份副本，不修改当前本地配置；「恢复云端配置」才会覆盖本地便携配置（恢复前自动创建本地快照）。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func busyText(_ busy: WebDavStore.Busy) -> String {
        switch busy {
        case .saving: return L("正在保存 WebDAV 配置…")
        case .testing: return L("正在测试连接…")
        case .pulling: return L("正在下载并校验备份…")
        case .pushing: return L("正在加密并上传备份…")
        case .enablingAutoBackup: return L("正在核对已保存的 WebDAV 目标…")
        case .autoBackingUp: return L("正在自动备份…")
        case .restoring: return L("正在恢复云端配置…")
        }
    }

    private func downloadCard(_ pull: DesktopWebDavPullResult) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 5) {
                Label(L("最近下载的备份（未修改本地配置）"), systemImage: "arrow.down.circle")
                    .font(.callout.weight(.medium))
                Text(L("副本 ID：\(pull.id) · \(pull.fileCount) 个文件 · \(P3Bytes.human(Int64(pull.bytes)))"))
                    .font(.caption)
                Text(L("本地路径：\(pull.path)"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L("远端路径：\(pull.remotePath)"))
                    .font(.caption2).foregroundStyle(.secondary)
                Button(L("用这个下载恢复本地配置…")) { store.beginRestoreDownload(pull) }
                    .disabled(store.busy != nil || store.formDirty)
                    .accessibilityIdentifier("webdav-restore-download")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("webdav-download-card")
    }

    private func restoreCard(_ restore: DesktopWebDavRestoreResult) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 5) {
                Label(L("最近一次云端恢复（\(restore.sourceTitle)）"), systemImage: "clock.arrow.circlepath")
                    .font(.callout.weight(.medium))
                Text(L("恢复 \(restore.fileCount) 个文件；自动快照：\(restore.backupId)"))
                    .font(.caption)
                    .textSelection(.enabled)
                Text(L("可在「本地快照」中选择该自动快照并恢复，以撤销这次恢复。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("webdav-restore-card")
    }

    @ViewBuilder private var statusSection: some View {
        Divider()
        VStack(alignment: .leading, spacing: 5) {
            Text(L("最近同步状态")).font(.callout.weight(.semibold))
            if let status = store.status {
                statusRow(L("最近操作"), status.actionTitle, identifier: "webdav-status-action")
                HStack(spacing: 6) {
                    Text(L("结果")).font(.caption).foregroundStyle(.secondary)
                    Text(status.resultTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(status.lastSuccess == false ? Color.red : Color.primary)
                        .accessibilityIdentifier("webdav-status-result")
                    Spacer()
                    Text(status.timeDisplay)
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("webdav-status-time")
                }
                statusRow(L("上传大小"), status.lastUploadedBytes.map { P3Bytes.human(Int64($0)) } ?? "—",
                          identifier: "webdav-status-bytes")
                statusRow(L("远端路径"), status.lastRemotePath ?? "—", identifier: "webdav-status-path")
                if let message = status.lastMessage, !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(status.lastSuccess == false ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("webdav-status-message")
                }
                Text(L("同步状态：\(status.syncState) · \(status.syncSummary)"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("webdav-status-summary")
            } else {
                Text(L("尚无状态。保存并测试连接后会显示最近操作、时间、大小与结果。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func statusRow(_ label: String, _ value: String, identifier: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value).font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
        }
    }
}

struct NoticeLineView: View {
    let text: String?
    let error: Bool
    let identifier: String

    var body: some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(.caption)
                .foregroundStyle(error ? Color.red : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier(identifier)
        }
    }
}
