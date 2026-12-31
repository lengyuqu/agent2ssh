import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings → 同步与配置 (PM18 + PM19).
///
/// Five sections share one tab because they all manage the daemon's portable
/// configuration. Snapshots, templates and WebDAV appear only when the daemon
/// advertises their capability; team import/export and SSH config sync existed
/// before those markers, so they stay available and report route-level errors
/// (404/403/offline) themselves instead of guessing from a version number.
struct ConfigSyncSettingsView: View {
    let workspace: Workspace
    @State private var localSection: Section
    private let selection: Binding<Section>?

    init(workspace: Workspace, initialSection: Section = .snapshots, selection: Binding<Section>? = nil) {
        self.workspace = workspace
        self.selection = selection
        _localSection = State(initialValue: initialSection)
    }

    private var sectionBinding: Binding<Section> { selection ?? $localSection }
    private var section: Section {
        get { sectionBinding.wrappedValue }
        nonmutating set { sectionBinding.wrappedValue = newValue }
    }

    enum Section: String, CaseIterable, Identifiable {
        case snapshots, templates, transport, sshSync, webdav

        var id: String { rawValue }
        var title: String {
            switch self {
            case .snapshots: L("本地快照")
            case .templates: L("配置模板")
            case .transport: L("导入导出")
            case .sshSync: L("SSH 同步")
            case .webdav: "WebDAV"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            RelatedNavigation(source: section == .snapshots || section == .templates ? .config : .sync,
                              workspace: workspace) { destination in
                guard workspace.configSync.pendingConfirmation == nil,
                      ModuleNavigationInput.allowsNavigation() else { return }
                section = destination == .config ? .snapshots : .sshSync
            }
            Picker("", selection: sectionBinding) {
                ForEach(Section.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .accessibilityIdentifier("config-sync-section")
            Divider()
            Group {
                switch section {
                case .snapshots: SnapshotSectionView(store: workspace.configSync)
                case .templates: TemplateSectionView(store: workspace.configSync)
                case .transport: TransportSectionView(store: workspace.configSync)
                case .sshSync: SshSyncSectionView(store: workspace.configSync)
                case .webdav: WebDAVSyncView(workspace: workspace)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.background)
        .onChange(of: workspace.webdav.pendingConfirmation?.id, initial: true) { _, confirmation in
            if confirmation != nil, workspace.isPresentedService { section = .webdav }
        }
        .onChange(of: workspace.webdav.dataset.palettePreviewID, initial: true) { _, request in
            if request != nil, workspace.isPresentedService { section = .webdav }
        }
        .task(id: workspace.instanceToken) {
            await workspace.configSync.loadIfNeeded()
            await workspace.webdav.loadIfNeeded()
        }
        .modifier(ConfigSyncConfirmationView(workspace: workspace))
    }
}

struct ConfigSnapshotSettingsView: View {
    let workspace: Workspace

    var body: some View {
        SnapshotSectionView(store: workspace.configSync, onSelectedService: workspace.remoteServiceName != nil)
            .task(id: workspace.instanceToken) {
                await workspace.configSync.loadSnapshots()
            }
            .modifier(ConfigSyncConfirmationView(workspace: workspace))
    }
}

struct ConfigSyncConfirmationView: ViewModifier {
    let workspace: Workspace

    func body(content: Content) -> some View {
        let store = workspace.configSync
        let presented = store.pendingConfirmation?.id
        let instance = workspace.instanceToken
        let revision = workspace.hostRevision
        return content.sheet(item: Binding(
            get: { store.pendingConfirmation },
            set: { value in
                if value == nil, presented == store.pendingConfirmation?.id { store.cancelConfirmation() }
            }
        )) { plan in
            VStack(alignment: .leading, spacing: 14) {
                Text(plan.title).font(.headline)
                ScrollView {
                    Text(workspace.settingsConfirmation(plan.message))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 220)
                HStack {
                    Spacer()
                    Button(L("取消"), role: .cancel) {
                        if store.pendingConfirmation?.id == plan.id { store.cancelConfirmation() }
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("config-sync-confirm-cancel")
                    Button(plan.confirmTitle, role: plan.kind == .delete ? .destructive : nil) {
                        Task {
                            guard store.pendingConfirmation?.id == plan.id else { return }
                            guard instance == workspace.instanceToken, workspace.hostRevision == revision,
                                  workspace.isPresentedService else {
                                store.cancelConfirmation()
                                return
                            }
                            await store.confirmPending(id: plan.id)
                        }
                    }
                    .accessibilityIdentifier("config-sync-confirm")
                }
            }
            .padding(20).frame(width: 490)
        }
        .onDisappear {
            if presented == store.pendingConfirmation?.id { store.cancelConfirmation() }
        }
    }
}

// MARK: - Shared bits

private struct NoticeLine: View {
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

private struct CapabilityNote: View {
    let capability: AgentCapability

    var body: some View {
        Label(L("当前 daemon 不支持\(capability.sectionTitle)（\(capability.rawValue)），该区块已隐藏。更新 daemon 后可用，其余配置管理功能不受影响。"),
              systemImage: "info.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .accessibilityIdentifier("config-sync-unsupported-\(capability.rawValue)")
    }
}

// MARK: - Snapshots

private struct SnapshotSectionView: View {
    let store: ConfigSyncStore
    var onSelectedService = false

    var body: some View {
        if !store.supportsSnapshots {
            CapabilityNote(capability: .configSnapshots)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(onSelectedService
                         ? L("快照存放在所选服务的配置目录中。恢复前会自动创建一份回退快照。")
                         : L("本地配置快照不依赖 WebDAV。恢复前 daemon 会自动创建 pre-restore 快照；快照保存在配置目录的备份区，不影响 SSH 私钥、known_hosts 与终端录制。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        TextField(L("快照名称（可选，留空为 manual）"), text: Binding(
                            get: { store.snapshotLabel },
                            set: { store.snapshotLabel = $0 }))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("config-snapshot-label")
                        Button(L("创建快照")) {
                            Task { await store.createSnapshot() }
                        }
                        .disabled(store.busyAction != nil)
                        .accessibilityIdentifier("config-snapshot-create")
                        Button {
                            Task { await store.loadSnapshots(force: true) }
                        } label: {
                            Label(L("刷新"), systemImage: "arrow.clockwise")
                        }
                        .disabled(store.snapshotsLoading)
                        .accessibilityIdentifier("config-snapshot-refresh")
                    }
                    if store.snapshotsLoading {
                        ProgressView().controlSize(.small).accessibilityIdentifier("config-snapshot-loading")
                    }
                    NoticeLine(text: store.snapshotNotice, error: false, identifier: "config-snapshot-notice")
                    NoticeLine(text: store.snapshotError, error: true, identifier: "config-snapshot-error")
                    NoticeLine(text: store.snapshotsError, error: true, identifier: "config-snapshot-list-error")

                    if let restore = store.lastRestore {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 6) {
                                Label(L("最近一次恢复"), systemImage: "arrow.uturn.backward.circle")
                                    .font(.callout.weight(.medium))
                                Text(L("已恢复快照：\(restore.restored.displayLabel)（\(restore.restored.id)）"))
                                    .font(.caption)
                                Text(L("恢复前自动快照：\(restore.rollbackSnapshot.displayLabel)（\(restore.rollbackSnapshotId)）"))
                                    .font(.caption).foregroundStyle(.secondary)
                                Button(L("撤销这次恢复…")) { store.beginUndoLastRestore() }
                                    .disabled(store.busyAction != nil)
                                    .accessibilityIdentifier("config-snapshot-undo")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityIdentifier("config-snapshot-last-restore")
                    }

                    if store.snapshotsLoaded && store.snapshots.isEmpty {
                        Text(L("还没有配置快照。创建的快照与恢复、应用模板时生成的自动快照会列在这里。"))
                            .font(.callout).foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                            .accessibilityIdentifier("config-snapshot-empty")
                    } else {
                        ForEach(store.snapshots) { snapshot in
                            snapshotRow(snapshot)
                        }
                    }
                }
                .padding(14)
            }
        }
    }

    private func snapshotRow(_ snapshot: ConfigSnapshotInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(snapshot.displayLabel).font(.callout.weight(.medium))
                if let automatic = snapshot.automaticTitle {
                    Text(automatic)
                        .font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                        .accessibilityIdentifier("config-snapshot-auto")
                }
                Spacer()
                Button(L("恢复…")) { store.beginRestore(snapshot) }
                    .disabled(store.busyAction != nil)
                    .accessibilityIdentifier("config-snapshot-restore")
                Button(L("删除…"), role: .destructive) { store.beginDelete(snapshot) }
                    .disabled(store.busyAction != nil)
                    .accessibilityIdentifier("config-snapshot-delete")
            }
            Text("\(snapshot.id) · \(snapshot.createdDisplay)")
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(L("捕获 \(snapshot.files.count) 个文件：\(snapshot.files.joined(separator: L("、")))"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("config-snapshot-\(snapshot.id)")
    }
}

// MARK: - Templates

struct TemplateSectionView: View {
    let store: ConfigSyncStore
    var onSelectedService = false

    var body: some View {
        if !store.supportsTemplates {
            CapabilityNote(capability: .configTemplates)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L("模板定义由 daemon 提供（单一来源）；客户端不另存模板内容。应用前会自动创建 pre-template 快照，可恢复该快照撤销。policy.toml 即时生效；execution_limits.toml 需重启 daemon 后生效。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button {
                            Task { await store.loadTemplates(force: true) }
                        } label: {
                            Label(L("刷新模板"), systemImage: "arrow.clockwise")
                        }
                        .disabled(store.templatesLoading)
                        .accessibilityIdentifier("config-template-refresh")
                        if store.templatesLoading { ProgressView().controlSize(.small) }
                        Spacer()
                    }
                    NoticeLine(text: store.templateNotice, error: false, identifier: "config-template-notice")
                    NoticeLine(text: store.templateError, error: true, identifier: "config-template-error")
                    NoticeLine(text: store.templatesError, error: true, identifier: "config-template-list-error")
                    if onSelectedService {
                        NoticeLine(text: store.snapshotNotice, error: false, identifier: "config-template-rollback-notice")
                        NoticeLine(text: store.snapshotError, error: true, identifier: "config-template-rollback-error")
                    }

                    if let applied = store.lastTemplateApply {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 5) {
                                Label(L("最近一次模板应用：\(applied.template.name)"), systemImage: "checkmark.seal")
                                    .font(.callout.weight(.medium))
                                Text(L("daemon 回报写入：\(applied.response.appliedFiles.joined(separator: L("、")))"))
                                    .font(.caption)
                                Text(L("自动快照：\(applied.response.rollbackSnapshot.displayLabel)（\(applied.response.rollbackSnapshotId)）"))
                                    .font(.caption).foregroundStyle(.secondary)
                                if let rollback = store.snapshots.first(where: { $0.id == applied.response.rollbackSnapshotId }) {
                                    Button(L("用自动快照撤销模板应用…")) {
                                        store.beginRestore(rollback, undo: true)
                                    }
                                    .disabled(store.busyAction != nil)
                                    .accessibilityIdentifier("config-template-undo")
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityIdentifier("config-template-last-apply")
                    }

                    if store.templatesLoaded && store.templates.isEmpty {
                        Text(L("daemon 没有返回任何配置模板。"))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("config-template-empty")
                    } else {
                        ForEach(store.templates) { template in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(template.name).font(.callout.weight(.medium))
                                    Text(template.id)
                                        .font(.caption2)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(.quaternary, in: Capsule())
                                    Spacer()
                                    Button(L("应用模板…")) { store.beginApplyTemplate(template) }
                                        .disabled(store.busyAction != nil)
                                        .accessibilityIdentifier("config-template-apply-\(template.id)")
                                }
                                Text(template.description)
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(L("将覆盖 \(template.files.count) 个文件：\(template.files.joined(separator: L("、")))"))
                                    .font(.caption).foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("config-template-\(template.id)")
                        }
                    }
                }
                .padding(14)
            }
        }
    }
}

// MARK: - Team export / import

struct TransportSectionView: View {
    let store: ConfigSyncStore
    var workspace: Workspace? = nil

    var body: some View {
        let target = workspace?.registeredTeamConfigTarget
        let epoch = store.epoch
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(L("导出团队配置"), systemImage: "square.and.arrow.up")
                            .font(.callout.weight(.medium))
                        Text(L("导出主机、风险规则与剧本为 JSON 分享包。密码、私钥路径、口令与 known_hosts 不会包含在导出中；保存位置由你选择。"))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L("导出配置…")) {
                            Task {
                                guard isCurrent(target, epoch: epoch),
                                      let payload = await store.exportConfig(),
                                      isCurrent(target, epoch: epoch) else { return }
                                saveExport(payload, target: target, epoch: epoch)
                            }
                        }
                        .disabled(store.busyAction != nil)
                        .accessibilityIdentifier("config-export")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(L("导入团队配置"), systemImage: "square.and.arrow.down")
                            .font(.callout.weight(.medium))
                        Text(L("先选择 JSON 文件并预览新增、覆盖、跳过与规则变化；确认后才写入。预览后文件内容变化会要求重新预览。"))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L("选择文件并预览…")) {
                            chooseImport(target: target, epoch: epoch)
                        }
                        .disabled(store.busyAction != nil)
                        .accessibilityIdentifier("config-import-choose")

                        if let preview = store.importPreview, let id = store.importPreviewID,
                           store.importTarget == target {
                            Divider()
                            previewView(preview, id: id, target: target, epoch: epoch)
                        }
                        if let result = store.importResult {
                            Divider()
                            resultView(result)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                NoticeLine(text: store.transportNotice, error: false, identifier: "config-transport-notice")
                NoticeLine(text: store.transportError, error: true, identifier: "config-transport-error")
            }
            .padding(14)
        }
    }

    @ViewBuilder private func previewView(_ preview: TeamConfigImportPreview, id: UUID,
                                         target: RemotePaletteScope?, epoch: UUID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("导入预览")).font(.callout.weight(.semibold))
                if let name = store.importSourceName {
                    Text("· \(name)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .accessibilityIdentifier("config-import-preview")
            if let service = target?.service {
                Text(L("导入将写入登记服务「\(service)」。"))
                    .font(.caption.weight(.medium))
                    .accessibilityIdentifier("remote-team-import-target")
            }
            Text(preview.summary)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            if let digest = store.importDigest {
                Text(L("文件指纹 SHA-256：\(digest.prefix(16))…"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            hostList(L("新增（\(preview.hostsToAdd.count)）"), preview.hostsToAdd,
                     identifier: "config-import-add")
            hostList(L("覆盖（\(preview.hostsToUpdate.count)）"), preview.hostsToUpdate,
                     identifier: "config-import-update")
            hostList(L("跳过（\(preview.hostsToSkip.count)）"), preview.hostsToSkip,
                     identifier: "config-import-skip")
            changeRow(L("风险规则变化"), preview.riskRulesChange, identifier: "config-import-risk-change")
            changeRow(L("剧本变化"), preview.playbooksChange, identifier: "config-import-playbooks-change")
            HStack(spacing: 8) {
                Button(L("确认导入")) {
                    Task {
                        guard isCurrent(target, epoch: epoch) else { return }
                        await store.confirmImport(id: id)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.busyAction != nil)
                .accessibilityIdentifier("config-import-confirm")
                Button(L("取消预览")) {
                    guard isCurrent(target, epoch: epoch) else { return }
                    store.cancelImportPreview(id: id)
                }
                    .disabled(store.busyAction != nil)
                    .accessibilityIdentifier("config-import-cancel")
            }
            if store.busyAction == .previewImport || store.busyAction == .importConfig {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func hostList(_ title: String, _ names: [String], identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.medium))
            if names.isEmpty {
                Text(L("无")).font(.caption).foregroundStyle(.secondary)
            } else {
                Text(names.joined(separator: L("、")))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    private func changeRow(_ title: String, _ value: String?, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.medium))
            Text(value ?? L("无变化"))
                .font(.caption).foregroundStyle(value == nil ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private func resultView(_ result: TeamConfigImportResult) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L("导入结果")).font(.callout.weight(.semibold))
                .accessibilityIdentifier("config-import-result")
            Text(L("新增 \(result.hostsAdded) 台 · 覆盖 \(result.hostsUpdated) 台 · 跳过 \(result.hostsSkipped) 台"))
                .font(.caption)
            Text(L("风险规则：\(result.riskRulesImported ? L("已导入") : L("未变更")) · 剧本：\(result.playbooksImported ? L("已导入") : L("未变更"))"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func isCurrent(_ target: RemotePaletteScope?, epoch: UUID) -> Bool {
        guard store.epoch == epoch else { return false }
        guard let workspace else { return target == nil }
        return target != nil && target == workspace.registeredTeamConfigTarget
    }

    private func chooseImport(target: RemotePaletteScope?, epoch: UUID) {
        guard isCurrent(target, epoch: epoch) else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = L("选择 Agent2SSH 团队配置导出文件（JSON）")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            guard isCurrent(target, epoch: epoch) else { return }
            await store.previewImport(at: url, target: target)
        }
    }

    private func saveExport(_ payload: ConfigExportPayload, target: RemotePaletteScope?, epoch: UUID) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "agent2ssh-team-config.json"
        let message = L("保存团队配置导出（不含密码、私钥与 known_hosts）")
        panel.message = workspace?.settingsConfirmation(message) ?? message
        let response = panel.runModal()
        guard isCurrent(target, epoch: epoch) else { return }
        guard response == .OK, let url = panel.url else {
            store.noteExportCancelled()
            return
        }
        do {
            try payload.data.write(to: url, options: .atomic)
            store.noteExportSaved(to: url)
        } catch {
            store.noteExportWriteFailed(error.localizedDescription)
        }
    }
}

// MARK: - SSH config sync

struct SshSyncSectionView: View {
    let store: ConfigSyncStore
    var registeredTarget: RegisteredSyncToolsTarget? = nil

    private var canShowDiff: Bool { store.sshDiffTarget == registeredTarget }

    private var canExport: Bool {
        guard store.busyAction == nil, store.pendingConfirmation == nil else { return false }
        if registeredTarget == nil { return true }
        return canShowDiff && store.sshDiffLoaded && store.sshDiffError == nil && !store.sshDiffLoading
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(registeredTarget == nil
                         ? L("比较 Agent2SSH 主机与 ~/.ssh/config 的差异。差异视图只读，不会修改任何文件。")
                         : L("比较登记服务中的 Agent2SSH 主机和该服务账户的 \(RegisteredSyncToolsTarget.sshConfig)。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button {
                        Task { await store.loadSshSyncDiff(force: true) }
                    } label: {
                        Label(L("刷新差异"), systemImage: "arrow.clockwise")
                    }
                    .disabled(store.sshDiffLoading || store.busyAction != nil)
                    .accessibilityIdentifier("ssh-sync-refresh")
                }
                if store.sshDiffLoading { ProgressView().controlSize(.small) }
                NoticeLine(text: store.sshDiffError, error: true, identifier: "ssh-sync-error")
                NoticeLine(text: store.sshError, error: true, identifier: "ssh-sync-export-error")
                NoticeLine(text: store.sshNotice, error: false, identifier: "ssh-sync-notice")

                if canShowDiff, let diff = store.sshDiff {
                    Text(diff.summary)
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("ssh-sync-summary")
                    diffSection(L("仅在 Agent2SSH"), diff.onlyInAgent2Ssh, identifier: "ssh-sync-only-agent2ssh")
                    diffSection(L("仅在 SSH 配置"), diff.onlyInSshConfig, identifier: "ssh-sync-only-ssh")
                    conflictsSection(diff.conflicts)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("一致（\(diff.matching.count)）")).font(.caption.weight(.medium))
                        Text(diff.matching.isEmpty ? L("无") : diff.matching.joined(separator: L("、")))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("ssh-sync-matching")
                } else if canShowDiff && store.sshDiffLoaded {
                    Text(L("没有可显示的差异数据。")).font(.caption).foregroundStyle(.secondary)
                }

                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Label(L("导出 SSH 配置 include 文件"), systemImage: "doc.badge.arrow.up")
                        .font(.callout.weight(.medium))
                    Text(registeredTarget == nil
                         ? L("导出写入 daemon 主机的 ~/.ssh/config.d/agent2ssh.conf（具体路径以返回为准），为每台主机生成 Host 段。不会直接覆盖 ~/.ssh/config 主文件；写入前需要确认。")
                         : L("目标文件位于登记服务账户下：\(RegisteredSyncToolsTarget.sshInclude)"))
                        .accessibilityIdentifier("ssh-sync-export-path")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L("导出 include 文件…")) { store.beginSshExport(registeredTarget: registeredTarget) }
                        .disabled(!canExport)
                        .accessibilityIdentifier("ssh-sync-export")
                    if let result = store.lastSshExport {
                        Text(L("最近导出：\(result.path)（\(result.hostsExported) 台主机）"))
                            .font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("ssh-sync-last-export")
                    }
                }
            }
            .padding(14)
        }
    }

    private func diffSection(_ title: String, _ rows: [SshSyncHostDiff], identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L("\(title)（\(rows.count)）")).font(.caption.weight(.medium))
            if rows.isEmpty {
                Text(L("无")).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(rows, id: \.name) { row in
                    HStack(spacing: 6) {
                        Text(row.name).font(.caption.weight(.medium))
                        Text(row.addressLine).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    private func conflictsSection(_ conflicts: [SshSyncHostConflict]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L("冲突（\(conflicts.count)）")).font(.caption.weight(.medium))
            if conflicts.isEmpty {
                Text(L("无")).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(conflicts.enumerated()), id: \.offset) { _, row in
                    Text(L("\(row.name) · \(row.field)：Agent2SSH「\(row.agent2sshValue)」/ SSH 配置「\(row.sshConfigValue)」"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ssh-sync-conflicts")
    }
}
