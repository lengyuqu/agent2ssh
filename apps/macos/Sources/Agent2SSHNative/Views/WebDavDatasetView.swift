import SwiftUI

struct WebDavDatasetView: View {
    let workspace: Workspace
    private var store: WebDavDatasetStore { workspace.webdav.dataset }
    @State private var localVersionID: UUID?
    @State private var historyLimit = 20
    @State private var backupID = ""
    @State private var receiptID = ""
    @State private var showsReplacement = false
    @State private var replacementScope: Set<WebDavDatasetKind> = []

    var body: some View {
        SettingsScrollReader {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    GroupBox {
                        status
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                    } label: {
                        Text(L("同步状态"))
                    }
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            configuration
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    } label: {
                        Text(L("服务器与口令"))
                    }
                    if store.config != nil {
                        GroupBox {
                            syncControls
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        } label: {
                            Text(L("同步与自动同步"))
                        }
                        if store.isLocal {
                            GroupBox {
                                localHistory
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                            } label: {
                                Text(L("本机自动备份"))
                            }
                        }
                        GroupBox {
                            history
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        } label: {
                            Text(L("云端备份历史与恢复"))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
        }
        .accessibilityIdentifier("webdav-v2")
        .task(id: store.palettePreviewID) {
            if let id = store.palettePreviewID {
                await store.openPalettePreview(id)
            } else {
                await store.loadIfNeeded()
            }
        }
        .onChange(of: store.working) { _, working in
            // The parent settings view may have started a load before
            // the palette presented this pane. Retry only unconsumed requests.
            if !working, let id = store.palettePreviewID {
                Task { await store.openPalettePreview(id) }
            }
        }
        .onDisappear { store.cancelConfirmations() }
        .onChange(of: store.download?.downloadId) { _, _ in
            showsReplacement = false
            replacementScope.removeAll()
        }
        .onChange(of: workspace.isPresentedService) { _, presented in
            if !presented { store.cancelConfirmations() }
        }
        .sheet(item: Binding(
            get: { workspace.isPresentedService ? store.preview : nil },
            set: { if $0 == nil { store.cancelConfirmations() } }
        )) { item in
            preview(item.plan)
        }
        .sheet(isPresented: Binding(
            get: { workspace.isPresentedService && store.undoConfirmation != nil },
            set: { if !$0 { store.cancelConfirmations() } }
        )) {
            if let undo = store.undoConfirmation {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L("撤销最近一次本机应用？")).font(.headline)
                    Text(workspace.settingsConfirmation(undo.target.displayDestination)).textSelection(.enabled)
                    Text(undo.id.uuidString).font(.caption.monospaced()).textSelection(.enabled)
                    Text(L("恢复最近一次本机应用前的状态。云端和其他设备不会回退。之后可重新预览同步。"))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button(L("取消"), role: .cancel) { store.cancelConfirmations() }
                            .keyboardShortcut(.cancelAction)
                        Button(L("撤销"), role: .destructive) { Task { await store.confirmUndo(undo) } }
                            .accessibilityIdentifier("webdav-v2-undo-confirm")
                    }
                }
                .padding(18)
                .frame(width: 470)
            }
        }
    }

    @ViewBuilder private var configuration: some View {
        if store.showsConfigurationForm {
            Toggle(L("启用 WebDAV V2"), isOn: field(\.enabled))
                .accessibilityIdentifier("webdav-v2-enabled")
            LabeledContent("WebDAV URL") {
                TextField("https://dav.example/remote.php/dav/files/user", text: field(\.url))
                    .accessibilityIdentifier("webdav-v2-url")
            }
            .settingsAnchor(.webdav)
            LabeledContent(L("用户名")) {
                TextField(L("可选"), text: field(\.username))
                    .accessibilityIdentifier("webdav-v2-username")
            }
            LabeledContent(L("远端路径")) {
                TextField("dataset-v2/default/head.a2ssh-v2", text: field(\.remotePath))
                    .accessibilityIdentifier("webdav-v2-remote-path")
            }
            LabeledContent(L("WebDAV 密码")) {
                SecureField(store.config?.passwordConfigured == true ? L("已保存，留空保留") : L("可选"), text: secret(\.password))
                    .accessibilityIdentifier("webdav-v2-password")
            }
            if store.config?.passwordConfigured == true {
                Toggle(L("保存后清除已保存的 HTTP 密码"), isOn: field(\.clearPassword))
            }
            LabeledContent(L("同步加密口令")) {
                SecureField(store.config?.syncPasswordConfigured == true ? L("已保存，留空保留") : L("同步加密口令"),
                            text: secret(\.syncPassword))
                    .accessibilityIdentifier("webdav-v2-sync-password")
            }
            if store.pending?.isUndo == false {
                Text(L("结果待确认时只能更新原目标的同步口令。验证通过后会回查原操作。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if store.config?.syncPasswordConfigured == true {
                Text(L("其他设备轮换后，可填写新口令重新接入。主动更换口令请使用 V2 专用轮换。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("webdav-v2-sync-password-state")
            }
            HStack {
                Button(L("保存配置")) { Task { await store.save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canSave)
                    .accessibilityIdentifier("webdav-v2-save")
                if store.dirty {
                    Button(L("丢弃修改")) { store.discardDraft() }
                        .disabled(store.working)
                    Text(L("有未保存的修改，自动同步已暂停。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if !store.isLocal, store.config != nil || store.unconfigured {
            if let config = store.config {
                Text(workspace.settingsConfirmation(config.expectedTarget.displayDestination))
                    .font(.callout).textSelection(.enabled)
            }
            Text(L("请在服务所在设备上保存 V2 目标。"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("webdav-v2-remote-target")
        } else if store.working {
            ProgressView().controlSize(.small)
        } else if store.error == nil {
            Text(L("尚未读取到 WebDAV 配置。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func field<Value>(_ path: WritableKeyPath<WebDavDatasetUpdate, Value>) -> Binding<Value> {
        Binding(get: { store.draft[keyPath: path] }, set: { store.edit(path, $0) })
    }

    private func secret(_ path: WritableKeyPath<WebDavDatasetUpdate, String?>) -> Binding<String> {
        Binding(get: { store.draft[keyPath: path] ?? "" }, set: { store.edit(path, $0.isEmpty ? nil : $0) })
    }

    private var syncControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.needsTargetReview {
                Label(L("目标已变化，需要重新确认首次接入。"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            Toggle(L("同步凭据（登录密码、受管私钥及口令、代理和提权凭据）"), isOn: Binding(
                get: { store.includeCredentials }, set: { store.setIncludeCredentials($0) }))
                .disabled(store.working || store.pending != nil)
                .accessibilityIdentifier("webdav-v2-include-credentials")
            HStack {
                if store.joined {
                    Button(L("立即同步")) {
                        Task { await store.syncNow() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canPreviewSync)
                    .accessibilityIdentifier("webdav-v2-sync-now")
                    Button(L("预览同步…")) {
                        Task { await store.prepare(store.primaryAction) }
                    }
                    .disabled(!store.canPreviewSync)
                    .accessibilityIdentifier("webdav-v2-preview")
                } else {
                    Button(L("预览首次接入…")) {
                        Task { await store.prepare(store.primaryAction) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canPreviewSync)
                    .accessibilityIdentifier("webdav-v2-preview")
                }
                Button(L("预览版本备份…")) { Task { await store.prepare(.createBackup) } }
                    .disabled(!store.canAct)
                    .accessibilityIdentifier("webdav-v2-create-backup")
            }
            if store.showsAuto {
                Divider()
                Toggle(L("本机 V2 自动同步"), isOn: Binding(
                    get: { store.autoEnabled }, set: { value in Task { await store.setAutomatic(value) } }))
                    .disabled(!store.canToggleAuto || store.automaticNeedsDeletionReview)
                    .accessibilityIdentifier("webdav-v2-auto")
                Text(L("手动确认同步范围后可启用。启动、变更后和每隔 10 分钟检查，自动合并无冲突的变更。"))
                    .font(.caption).foregroundStyle(.secondary)
                if store.automaticNeedsDeletionReview {
                    HStack {
                        Label(L("计划包含删除。自动同步已暂停，请预览并确认后继续。"),
                              systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                            .accessibilityIdentifier("webdav-v2-auto-deletion-review")
                        Spacer()
                        Button(L("预览并确认…")) { Task { await store.prepare(.sync) } }
                            .disabled(!store.canPreviewSync)
                    }
                } else if store.automaticPendingConflicts > 0 {
                    HStack {
                        Label(L("检测到 \(store.automaticPendingConflicts) 项同步冲突，请预览并处理。"),
                              systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                            .accessibilityIdentifier("webdav-v2-auto-conflicts")
                        Spacer()
                        Button(L("处理冲突…")) { Task { await store.prepare(.sync) } }
                            .disabled(!store.canPreviewSync)
                    }
                }
                if store.automaticRequested && !store.autoEnabled {
                    Button(L("关闭自动同步")) { Task { await store.setAutomatic(false) } }
                        .disabled(!store.canToggleAuto)
                }
            }
        }
    }

    private var localHistory: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("同步有变更时先在本机备份。恢复前可预览差异，确认后暂停自动同步，云端不变。"))
                .font(.caption).foregroundStyle(.secondary)
            Button(L("读取本机历史")) {
                Task {
                    await store.loadLocalHistory()
                    if let list = store.localHistory {
                        historyLimit = list.limit
                        localVersionID = list.backups.first?.id
                    }
                }
            }
            .accessibilityIdentifier("webdav-v2-local-history")
            if let list = store.localHistory {
                HStack {
                    Stepper(L("保留 \(historyLimit) 份"), value: $historyLimit, in: 1...100)
                        .fixedSize()
                    Button(L("保存保留数量")) { Task { await store.loadLocalHistory(limit: historyLimit) } }
                        .disabled(historyLimit == list.limit)
                }
                if historyLimit < list.backups.count {
                    Text(L("保存后将删除最早的 \(list.backups.count - historyLimit) 份本机备份。"))
                        .font(.caption).foregroundStyle(.orange)
                }
                if list.backups.isEmpty { Text(L("暂无本机备份。")).foregroundStyle(.secondary) }
                if let entry = list.backups.first(where: { $0.id == localVersionID }) ?? list.backups.first {
                    Picker(L("本机版本"), selection: Binding(
                        get: { entry.id }, set: { localVersionID = $0 }
                    )) {
                        ForEach(list.backups) { item in
                            Text(Self.localTime(item.createdAt)).tag(item.id)
                        }
                    }
                    .accessibilityIdentifier("webdav-v2-local-versions")
                    Text(L("\(entry.connections) 个连接 · \(entry.objects) 个对象")).font(.caption)
                    Text(entry.scope.map(\.title).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(L("预览合并恢复…")) { Task { await store.previewLocal(entry, replace: false) } }
                            .accessibilityIdentifier("webdav-v2-local-merge")
                        Button(L("预览替换恢复…")) { Task { await store.previewLocal(entry, replace: true) } }
                            .accessibilityIdentifier("webdav-v2-local-replace")
                    }
                    .disabled(!store.selectedScope.contains(where: entry.scope.contains))
                }
            }
        }
        .disabled(!store.canAct)
    }

    private static func localTime(_ raw: String) -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = parser.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        return date?.formatted(date: .abbreviated, time: .standard) ?? raw
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(L("读取备份历史")) { Task { await store.loadBackups() } }
                    .disabled(!store.canAct)
                    .accessibilityIdentifier("webdav-v2-history")
                Button(L("撤销最近一次本机应用…")) { store.prepareUndo() }
                    .disabled(!store.canUndo)
                    .accessibilityIdentifier("webdav-v2-undo")
            }
            if let backups = store.backups {
                if backups.isEmpty {
                    Text(L("没有版本备份。")).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(backups) { backup in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(backup.createdAt).font(.caption)
                            Text(backup.id.uuidString).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        Spacer()
                        Button(L("下载备份")) { Task { await store.getBackup(id: backup.id) } }
                            .disabled(!store.canAct)
                            .accessibilityIdentifier("webdav-v2-download-\(backup.id.uuidString.lowercased())")
                    }
                }
            }
            HStack {
                TextField(L("备份 ID"), text: $backupID)
                    .accessibilityIdentifier("webdav-v2-backup-id")
                Button(L("按 ID 下载")) {
                    if let id = Self.uuid(backupID) { Task { await store.getBackup(id: id) } }
                }
                .disabled(!store.canAct || Self.uuid(backupID) == nil)
                .accessibilityIdentifier("webdav-v2-download-id")
            }
            if let download = store.download {
                Text(L("已校验下载 \(download.downloadId.uuidString) · \(download.objects) 个对象 · \(download.needsCredentials) 项凭据待补录"))
                    .font(.caption).textSelection(.enabled)
                    .accessibilityIdentifier("webdav-v2-download-summary")
                Button(L("预览合并恢复…")) { Task { await store.prepare(.restoreMerge) } }
                    .disabled(!store.canAct)
                    .accessibilityIdentifier("webdav-v2-restore")
                replacementOptions
            }
        }
    }

    private var replacementOptions: some View {
        DisclosureGroup(L("替换选定范围"), isExpanded: $showsReplacement) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("恢复选中的本机数据。预览会列出拟删除项与需要逐项确认的冲突。"))
                    .font(.caption).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), alignment: .leading)], alignment: .leading) {
                    ForEach(WebDavDatasetKind.scope(credentials: true), id: \.self) { kind in
                        Toggle(kind.title, isOn: Binding(
                            get: { replacementScope.contains(kind) },
                            set: {
                                if $0 { replacementScope.insert(kind) }
                                else { replacementScope.remove(kind) }
                            }
                        ))
                        .accessibilityIdentifier("webdav-v2-replace-scope-\(kind.rawValue)")
                    }
                }
                Button(L("预览替换恢复…")) {
                    let selected = replacementScope
                    Task { await store.prepare(.restoreReplaceScope, replacementScope: selected) }
                }
                .disabled(!store.canAct || replacementScope.isEmpty)
                .accessibilityIdentifier("webdav-v2-restore-replace")
            }
            .padding(.top, 4)
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                if let live = store.status {
                    Text(live.title)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(statusTint(live.state).opacity(0.14), in: Capsule())
                        .foregroundStyle(statusTint(live.state))
                        .accessibilityIdentifier("webdav-v2-status")
                }
                Spacer()
                if store.working { ProgressView().controlSize(.small) }
                Button(L("刷新状态")) { Task { await store.reload() } }
                    .disabled(store.working)
                    .accessibilityIdentifier("webdav-v2-refresh")
            }
            NoticeLineView(text: store.error, error: true, identifier: "webdav-v2-error")
            NoticeLineView(text: store.notice, error: false, identifier: "webdav-v2-notice")
            if let live = store.status {
                pendingCounts(live.remaining)
            }
            if let receipt = store.receipt {
                Text(L("\(receipt.status.title) · \(receipt.syncEffect.title)"))
                    .accessibilityIdentifier("webdav-v2-receipt")
                Text(receipt.operationId.uuidString).font(.caption.monospaced()).textSelection(.enabled)
                pendingCounts(receipt.remaining)
            }
            if let pending = store.pending {
                HStack {
                    Text(pending.id.uuidString).font(.caption.monospaced()).textSelection(.enabled)
                    Button(pending.isUndo ? L("回查撤销结果") : L("回查本次操作")) {
                        Task {
                            if pending.isUndo { await store.retryUndo() }
                            else { await store.lookup(pending.id) }
                        }
                    }
                    .disabled(!store.canLookup)
                    .accessibilityIdentifier("webdav-v2-lookup-pending")
                }
            }
            HStack {
                TextField(L("操作编号"), text: $receiptID)
                    .accessibilityIdentifier("webdav-v2-operation-id")
                Button(L("查询回执")) {
                    if let id = Self.uuid(receiptID) { Task { await store.lookup(id) } }
                }
                .disabled(!store.canLookup || Self.uuid(receiptID) == nil)
                .accessibilityIdentifier("webdav-v2-lookup")
            }
        }
    }

    private func pendingCounts(_ count: WebDavDatasetPending) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("冲突 \(count.conflicts) · 凭据待补录 \(count.needsCredentials) · 待确认 \(count.needsConfirmation)"))
            if count.needsCredentials > 0 {
                Text(L("请在该服务的连接编辑或凭据库中补录材料，再重新预览。"))
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func preview(_ plan: WebDavDatasetPlan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(plan.operation.title).font(.headline)
            if let source = store.preview?.localVersion {
                Text(L("本机版本 · \(Self.localTime(source.createdAt))")).font(.subheadline)
            }
            Text(workspace.settingsConfirmation(plan.expectedTarget.displayDestination))
                .font(.callout).textSelection(.enabled)
            if plan.operation == .restoreReplaceScope {
                Text(L("确认后会替换所选本机范围，并暂停自动同步。可撤销本机应用。"))
                    .font(.caption).foregroundStyle(.orange)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("范围：\(plan.scope.map(\.title).joined(separator: "、"))"))
                    let changes = plan.changes
                    Text(L("接收 \(changes.received) · 发布 \(changes.published) · 合并 \(changes.merged) · 相同 \(changes.unchanged) · 删除 \(changes.deletions)"))
                        .accessibilityIdentifier("webdav-v2-plan-counts")
                    pendingCounts(changes.pending)
                    ForEach(plan.conflicts) { conflict in
                        conflictRow(conflict, plan: plan)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 110, maxHeight: 360)
            HStack {
                Spacer()
                Button(L("取消"), role: .cancel) { store.cancelConfirmations() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("webdav-v2-cancel")
                Button(plan.operation == .restoreReplaceScope ? L("确认替换") : L("确认并应用"),
                       role: plan.operation == .restoreReplaceScope ? .destructive : nil) {
                    Task { await store.applyPreview(plan.id) }
                }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("webdav-v2-apply")
            }
        }
        .padding(18)
        .frame(width: 565)
    }

    private func conflictRow(_ conflict: WebDavDatasetConflict, plan: WebDavDatasetPlan) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L("\(conflict.object.kind.title) · \(conflict.label) · \(conflict.reasonTitle)"))
            Picker(L("处理方式"), selection: Binding<WebDavDatasetChoice?>(
                get: { store.preview?.choices[conflict.id] },
                set: { store.choose($0, for: conflict, planId: plan.id) }
            )) {
                Text(L("稍后处理")).tag(nil as WebDavDatasetChoice?)
                ForEach(conflict.decisions.filter { $0.type != .deferred }, id: \.self) { choice in
                    Text(plan.operation.isRestore && choice.type == .useRemote ? L("使用备份版本") : choice.title)
                        .tag(Optional(choice))
                }
            }
            .accessibilityIdentifier("webdav-v2-conflict-\(conflict.id.uuidString.lowercased())")
            if !conflict.dependencies.isEmpty {
                Text(L("关联对象：\(conflict.dependencies.map { "\($0.kind.title) \($0.id.uuidString.prefix(8))" }.joined(separator: "、"))"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func statusTint(_ state: String) -> Color {
        switch state {
        case "in_sync": .green
        case "conflict", "target_changed", "outcome_unknown", "needs_credentials", "locked", "partial": .orange
        case "recovery_required", "unsupported": .red
        default: .accentColor
        }
    }

    private static func uuid(_ value: String) -> UUID? {
        UUID(uuidString: value.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
