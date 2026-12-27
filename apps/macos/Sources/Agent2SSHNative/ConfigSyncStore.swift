import Foundation
import Observation

/// The configuration management routes (PA11 / PA12 + team export/import +
/// SSH config sync), as one protocol so the store can be driven by a test
/// double and by the real daemon through the same code path.
@MainActor
protocol ConfigSyncService: AnyObject {
    func listSnapshots() async throws -> [ConfigSnapshotInfo]
    func createSnapshot(label: String?) async throws -> ConfigSnapshotInfo
    func restoreSnapshot(id: String) async throws -> ConfigSnapshotRestoreResponse
    func deleteSnapshot(id: String) async throws -> Bool
    func listTemplates() async throws -> [ConfigTemplateInfo]
    func applyTemplate(id: String) async throws -> ConfigTemplateApplyResponse
    func exportTeamConfig() async throws -> Data
    func previewTeamImport(_ bundle: Data) async throws -> TeamConfigImportPreview
    var registeredTeamConfigTarget: RemotePaletteScope? { get }
    func importTeamConfig(_ bundle: Data) async throws -> TeamConfigImportResult
    var registeredSyncToolsTarget: RegisteredSyncToolsTarget? { get }
    func sshSyncDiff() async throws -> SshSyncDiff
    func sshSyncExport() async throws -> SshSyncExportResult
    func sshSyncExport(expected target: RegisteredSyncToolsTarget) async throws -> SshSyncExportResult
}

extension ConfigSyncService {
    var registeredSyncToolsTarget: RegisteredSyncToolsTarget? { nil }

    func sshSyncExport(expected target: RegisteredSyncToolsTarget) async throws -> SshSyncExportResult {
        throw DaemonError(message: L("当前登记服务不提供 SSH 配置导出。"))
    }
}

extension ConfigSyncService {
    var registeredTeamConfigTarget: RemotePaletteScope? { nil }
}

/// A confirmation frozen against one daemon instance and one concrete object.
///
/// Confirmations never re-resolve their target when accepted: the snapshot id,
/// template id, file contents and instance epoch are captured here, and
/// `confirmPending()` refuses to send anything if the instance changed or the
/// target vanished from the current list.
struct ConfigSyncConfirmation: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case restore
        case undoRestore
        case delete
        case applyTemplate
        case sshExport
        case registeredSshExport(RegisteredSshSyncDraft)
    }

    let id: UUID
    let kind: Kind
    let epoch: UUID
    let snapshot: ConfigSnapshotInfo?
    let template: ConfigTemplateInfo?

    var title: String {
        switch kind {
        case .restore:
            return L("恢复配置快照？")
        case .undoRestore:
            return L("撤销这次恢复？")
        case .delete:
            return L("删除配置快照？")
        case .applyTemplate:
            return L("应用配置模板？")
        case .sshExport, .registeredSshExport:
            return L("导出 SSH 配置 include 文件？")
        }
    }

    var message: String {
        switch kind {
        case .restore:
            guard let snapshot else { return "" }
            return L("将用快照「\(snapshot.displayLabel)」（\(snapshot.id)）覆盖当前便携配置（主机、分组、代理、审批与风险规则、剧本、策略与执行限额等），并移除快照中不存在的便携配置文件。\n\n恢复前 daemon 会自动创建 pre-restore 快照，可用它撤销这次恢复。SSH 私钥、known_hosts 与终端录制不受影响。")
        case .undoRestore:
            guard let snapshot else { return "" }
            return L("将用自动快照「\(snapshot.displayLabel)」（\(snapshot.id)）回写恢复前的配置，相当于撤销刚才的恢复。\n\n撤销本身也会再次确认；当前配置会变成该快照的内容。")
        case .delete:
            guard let snapshot else { return "" }
            return L("删除快照「\(snapshot.displayLabel)」（\(snapshot.id)）？\n\n删除后无法再用它恢复配置，其他快照不受影响，当前生效配置不会被修改。此操作不可撤销。")
        case .applyTemplate:
            guard let template else { return "" }
            let files = template.files.isEmpty ? L("模板列出的文件") : template.files.joined(separator: L("、"))
            return L("应用模板「\(template.name)」？\n\n将覆盖：\(files)。\n应用前 daemon 会自动创建 pre-template 快照用于撤销。policy.toml 立即生效；execution_limits.toml 需重启 daemon 后才生效。")
        case .registeredSshExport(let draft):
            let path = RegisteredSyncToolsTarget.sshInclude
            let summary = draft.diff.summary
            return L("将为登记服务账户生成 SSH Host 段并替换该服务上的文件 \(path)。\n\n已核对的差异：\(summary)。")
        case .sshExport:
            return L("将把 Agent2SSH 主机写入 SSH 配置 include 文件（默认 ~/.ssh/config.d/agent2ssh.conf，具体路径以 daemon 返回为准）。\n\n按当前策略为每台主机生成 Host 段并替换该 include 文件；不会直接覆盖 ~/.ssh/config 主文件。确认后才会写入。")
        }
    }

    var confirmTitle: String {
        switch kind {
        case .restore: return L("恢复快照")
        case .undoRestore: return L("撤销恢复")
        case .delete: return L("删除快照")
        case .applyTemplate: return L("应用模板")
        case .sshExport, .registeredSshExport: return L("导出 include")
        }
    }
}

struct ConfigExportPayload: Equatable, Sendable {
    let data: Data
    let hostCount: Int
    let digest: String
}

struct ConfigTemplateApplyRecord: Equatable, Sendable {
    let template: ConfigTemplateInfo
    let response: ConfigTemplateApplyResponse
}

/// PM18: snapshots, templates, team-config import/export and SSH config sync.
///
/// Every write is single-flight, bound to the daemon instance it started on,
/// and followed by a daemon read-back. Confirmations freeze their target and
/// go stale when the instance or the list changes; cancelling sends nothing.
@MainActor @Observable
final class ConfigSyncStore {
    enum BusyAction: Equatable, Sendable {
        case createSnapshot
        case restoreSnapshot(String)
        case deleteSnapshot(String)
        case applyTemplate(String)
        case exportConfig
        case previewImport
        case importConfig
        case sshExport
    }

    @ObservationIgnored private var service: (any ConfigSyncService)?
    private(set) var revision: UUID?
    private(set) var capabilities: Set<String> = []
    @ObservationIgnored private(set) var epoch = UUID()

    /// Called after any write that may have changed hosts, policies or other
    /// daemon state, so the workspace re-reads what the user sees.
    @ObservationIgnored var onConfigChanged: (@MainActor () -> Void)?

    var bound: Bool { service != nil }
    var supportsSnapshots: Bool { bound && capabilities.contains("config.snapshots") }
    var supportsTemplates: Bool { bound && capabilities.contains("config.templates") }

    private(set) var busyAction: BusyAction?
    private(set) var pendingConfirmation: ConfigSyncConfirmation?

    // MARK: Snapshots

    private(set) var snapshots: [ConfigSnapshotInfo] = []
    private(set) var snapshotsLoaded = false
    private(set) var snapshotsLoading = false
    private(set) var snapshotsError: String?
    /// The unsaved label draft. Typing into it survives a refresh.
    var snapshotLabel = ""
    private(set) var snapshotNotice: String?
    private(set) var snapshotError: String?
    private(set) var lastRestore: ConfigSnapshotRestoreResponse?

    // MARK: Templates

    private(set) var templates: [ConfigTemplateInfo] = []
    private(set) var templatesLoaded = false
    private(set) var templatesLoading = false
    private(set) var templatesError: String?
    private(set) var templateNotice: String?
    private(set) var templateError: String?
    private(set) var lastTemplateApply: ConfigTemplateApplyRecord?

    // MARK: Team config export / import

    private(set) var transportNotice: String?
    private(set) var transportError: String?
    private(set) var importPreview: TeamConfigImportPreview?
    private(set) var importPreviewID: UUID?
    private(set) var importTarget: RemotePaletteScope?
    private(set) var importSourceName: String?
    private(set) var importDigest: String?
    private(set) var importResult: TeamConfigImportResult?
    @ObservationIgnored private var importSourceURL: URL?
    @ObservationIgnored private var importData: Data?

    // MARK: SSH config sync

    private(set) var sshDiff: SshSyncDiff?
    private(set) var sshDiffTarget: RegisteredSyncToolsTarget?
    private(set) var sshDiffLoaded = false
    private(set) var sshDiffLoading = false
    private(set) var sshDiffError: String?
    private(set) var sshNotice: String?
    private(set) var sshError: String?
    private(set) var lastSshExport: SshSyncExportResult?

    // MARK: Binding

    func bind(_ service: (any ConfigSyncService)?, revision: UUID?, capabilities: Set<String>) {
        guard let service, let revision else {
            if self.service != nil || self.revision != nil { clearInstanceState() }
            self.service = nil
            self.revision = nil
            self.capabilities = []
            return
        }
        if self.revision != revision || self.service == nil {
            clearInstanceState()
            self.revision = revision
        }
        self.service = service
        self.capabilities = capabilities
    }

    func reset() {
        clearInstanceState()
        service = nil
        revision = nil
        capabilities = []
    }

    private func clearInstanceState() {
        epoch = UUID()
        pendingConfirmation = nil
        busyAction = nil
        snapshots = []
        snapshotsLoaded = false
        snapshotsLoading = false
        snapshotsError = nil
        snapshotLabel = ""
        snapshotNotice = nil
        snapshotError = nil
        lastRestore = nil
        templates = []
        templatesLoaded = false
        templatesLoading = false
        templatesError = nil
        templateNotice = nil
        templateError = nil
        lastTemplateApply = nil
        transportNotice = nil
        transportError = nil
        clearImportPreview()
        importResult = nil
        sshDiff = nil
        sshDiffTarget = nil
        sshDiffLoaded = false
        sshDiffLoading = false
        sshDiffError = nil
        sshNotice = nil
        sshError = nil
        lastSshExport = nil
    }

    // MARK: - Loading

    func loadIfNeeded() async {
        async let snapshots: Void = loadSnapshots()
        async let templates: Void = loadTemplates()
        async let diff: Void = loadSshSyncDiff()
        _ = await (snapshots, templates, diff)
    }

    func reloadAfterExternalChange() async {
        guard bound else { return }
        if supportsSnapshots, snapshotsLoaded { await loadSnapshots(force: true) }
        if supportsTemplates, templatesLoaded { await loadTemplates(force: true) }
    }

    func loadSnapshots(force: Bool = false) async {
        guard supportsSnapshots, let service, !snapshotsLoading else { return }
        if snapshotsLoaded && !force { return }
        let current = epoch
        snapshotsLoading = true
        defer { if current == epoch { snapshotsLoading = false } }
        do {
            let rows = try await service.listSnapshots()
            guard current == epoch else { return }
            snapshots = rows
            snapshotsLoaded = true
            snapshotsError = nil
            // A confirmation that names a snapshot which is no longer listed
            // has to be invalidated, not silently acted on later.
            if let plan = pendingConfirmation, let snapshot = plan.snapshot,
               !rows.contains(where: { $0.id == snapshot.id }) {
                pendingConfirmation = nil
                setError(for: plan, L("快照列表已变化（「\(snapshot.displayLabel)」已不存在），旧确认已失效，未发送请求。请重新选择。"))
            }
        } catch {
            guard current == epoch else { return }
            snapshotsError = describe(error, context: L("读取快照列表"))
        }
    }

    func loadTemplates(force: Bool = false) async {
        guard supportsTemplates, let service, !templatesLoading else { return }
        if templatesLoaded && !force { return }
        let current = epoch
        templatesLoading = true
        defer { if current == epoch { templatesLoading = false } }
        do {
            let rows = try await service.listTemplates()
            guard current == epoch else { return }
            templates = rows
            templatesLoaded = true
            templatesError = nil
            if let plan = pendingConfirmation, let template = plan.template,
               !rows.contains(template) {
                pendingConfirmation = nil
                setError(for: plan, L("模板列表已变化，旧确认已失效，未发送请求。请重新选择。"))
            }
        } catch {
            guard current == epoch else { return }
            templatesError = describe(error, context: L("读取模板列表"))
        }
    }

    // MARK: - Snapshots

    func createSnapshot() async {
        guard supportsSnapshots, let service, let current = begin(.createSnapshot) else { return }
        snapshotNotice = nil
        snapshotError = nil
        let label = snapshotLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { finish(current, .createSnapshot) }
        do {
            let created = try await service.createSnapshot(label: label.isEmpty ? nil : label)
            guard current == epoch else { return }
            snapshotLabel = ""
            snapshotNotice = L("已创建快照「\(created.displayLabel)」（\(created.id)），包含 \(created.files.count) 个文件。")
            await loadSnapshots(force: true)
        } catch {
            guard current == epoch else { return }
            let failure = P3RequestFailure.classify(error)
            snapshotError = failure.message(context: L("创建快照"))
            if failure.isUnknown {
                await loadSnapshots(force: true)
                snapshotNotice = L("创建结果待确认：已重新读取快照列表供核对，未自动重发。")
            }
        }
    }

    func beginRestore(_ snapshot: ConfigSnapshotInfo, undo: Bool = false) {
        guard supportsSnapshots, bound, busyAction == nil, pendingConfirmation == nil else { return }
        guard snapshots.contains(where: { $0.id == snapshot.id }) else {
            snapshotError = L("快照「\(snapshot.displayLabel)」不在当前列表中，请刷新后再试。")
            return
        }
        pendingConfirmation = ConfigSyncConfirmation(
            id: UUID(), kind: undo ? .undoRestore : .restore, epoch: epoch,
            snapshot: snapshot, template: nil)
    }

    func beginUndoLastRestore() {
        guard let restore = lastRestore else { return }
        guard snapshots.contains(where: { $0.id == restore.rollbackSnapshot.id }) else {
            snapshotError = L("自动快照「\(restore.rollbackSnapshotId)」尚未出现在列表中，请刷新快照列表后再试。")
            return
        }
        beginRestore(restore.rollbackSnapshot, undo: true)
    }

    func beginDelete(_ snapshot: ConfigSnapshotInfo) {
        guard supportsSnapshots, bound, busyAction == nil, pendingConfirmation == nil else { return }
        guard snapshots.contains(where: { $0.id == snapshot.id }) else {
            snapshotError = L("快照「\(snapshot.displayLabel)」不在当前列表中，请刷新后再试。")
            return
        }
        pendingConfirmation = ConfigSyncConfirmation(
            id: UUID(), kind: .delete, epoch: epoch, snapshot: snapshot, template: nil)
    }

    // MARK: - Templates

    func beginApplyTemplate(_ template: ConfigTemplateInfo) {
        guard supportsTemplates, bound, busyAction == nil, pendingConfirmation == nil else { return }
        guard templates.contains(template) else {
            templateError = L("模板「\(template.name)」不在当前列表中，请刷新后再试。")
            return
        }
        pendingConfirmation = ConfigSyncConfirmation(
            id: UUID(), kind: .applyTemplate, epoch: epoch, snapshot: nil, template: template)
    }

    // MARK: - Confirmation

    func cancelConfirmation() {
        pendingConfirmation = nil
    }

    @discardableResult
    func confirmPending(id: UUID? = nil) async -> Bool {
        guard busyAction == nil else { return false }
        guard let plan = pendingConfirmation, id == nil || id == plan.id else { return false }
        pendingConfirmation = nil
        guard plan.epoch == epoch else {
            setError(for: plan, L("daemon 实例已变化，旧确认已失效，未发送请求。请刷新后重新选择。"))
            return false
        }
        switch plan.kind {
        case .restore, .undoRestore:
            guard let snapshot = plan.snapshot else { return false }
            guard supportsSnapshots, let service else {
                setError(for: plan, L("当前 daemon 不支持本地配置快照，未发送请求。"))
                return false
            }
            guard snapshots.contains(where: { $0.id == snapshot.id }) else {
                setError(for: plan, L("快照列表已变化（目标不存在或已被删除），旧确认已失效，未发送请求。请刷新后重新选择。"))
                return false
            }
            await performRestore(snapshot, undo: plan.kind == .undoRestore, service: service)
            return true
        case .delete:
            guard let snapshot = plan.snapshot else { return false }
            guard supportsSnapshots, let service else {
                setError(for: plan, L("当前 daemon 不支持本地配置快照，未发送请求。"))
                return false
            }
            guard snapshots.contains(where: { $0.id == snapshot.id }) else {
                setError(for: plan, L("快照列表已变化（目标不存在或已被删除），旧确认已失效，未发送请求。请刷新后重新选择。"))
                return false
            }
            await performDelete(snapshot, service: service)
            return true
        case .applyTemplate:
            guard let template = plan.template else { return false }
            guard supportsTemplates, let service else {
                setError(for: plan, L("当前 daemon 不支持配置模板，未发送请求。"))
                return false
            }
            guard templates.contains(template) else {
                setError(for: plan, L("模板列表已变化，旧确认已失效，未发送请求。请刷新后重新选择。"))
                return false
            }
            await performApplyTemplate(template, service: service)
            return true
        case .sshExport:
            await performSshExport()
            return true
        case .registeredSshExport(let draft):
            return await performRegisteredSshExport(draft)
        }
    }

    private func setError(for plan: ConfigSyncConfirmation, _ message: String) {
        switch plan.kind {
        case .restore, .undoRestore, .delete:
            snapshotError = message
        case .applyTemplate:
            templateError = message
        case .sshExport, .registeredSshExport:
            sshError = message
        }
    }

    private func performRestore(_ snapshot: ConfigSnapshotInfo, undo: Bool,
                                service: any ConfigSyncService) async {
        guard let current = begin(.restoreSnapshot(snapshot.id)) else { return }
        snapshotNotice = nil
        snapshotError = nil
        defer { finish(current, .restoreSnapshot(snapshot.id)) }
        do {
            let response = try await service.restoreSnapshot(id: snapshot.id)
            guard current == epoch else { return }
            lastRestore = response
            let prefix = undo ? L("已撤销恢复，当前配置已回退到快照") : L("已恢复快照")
            snapshotNotice = L("\(prefix)「\(response.restored.displayLabel)」。已生成自动快照「\(response.rollbackSnapshot.displayLabel)」（\(response.rollbackSnapshotId)），可用「撤销这次恢复」回退。配置已重新读取。")
            onConfigChanged?()
            await loadSnapshots(force: true)
        } catch {
            guard current == epoch else { return }
            let failure = P3RequestFailure.classify(error)
            snapshotError = failure.message(context: L("恢复快照"))
            if failure.isUnknown {
                snapshotNotice = L("恢复结果待确认：已重新读取快照与配置供核对，未自动重发。")
                onConfigChanged?()
                await loadSnapshots(force: true)
            } else if failure.isUnsupported {
                await loadSnapshots(force: true)
            }
        }
    }

    private func performDelete(_ snapshot: ConfigSnapshotInfo,
                               service: any ConfigSyncService) async {
        guard let current = begin(.deleteSnapshot(snapshot.id)) else { return }
        snapshotNotice = nil
        snapshotError = nil
        defer { finish(current, .deleteSnapshot(snapshot.id)) }
        do {
            let deleted = try await service.deleteSnapshot(id: snapshot.id)
            guard current == epoch else { return }
            if deleted {
                snapshotNotice = L("已删除快照「\(snapshot.displayLabel)」（\(snapshot.id)）。")
            } else {
                snapshotNotice = L("快照「\(snapshot.id)」已不存在（可能已被删除），列表已刷新，配置未改变。")
            }
            if lastRestore?.rollbackSnapshot.id == snapshot.id { lastRestore = nil }
            await loadSnapshots(force: true)
        } catch {
            guard current == epoch else { return }
            let failure = P3RequestFailure.classify(error)
            snapshotError = failure.message(context: L("删除快照"))
            if failure.isUnknown {
                await loadSnapshots(force: true)
                if snapshots.contains(where: { $0.id == snapshot.id }) {
                    snapshotNotice = L("删除结果待确认：回查列表中仍能找到该快照，未自动重发。请刷新核对。")
                } else {
                    snapshotNotice = L("删除结果待确认：回查列表已找不到该快照。未自动重发。")
                }
            }
        }
    }

    private func performApplyTemplate(_ template: ConfigTemplateInfo,
                                      service: any ConfigSyncService) async {
        guard let current = begin(.applyTemplate(template.id)) else { return }
        templateNotice = nil
        templateError = nil
        defer { finish(current, .applyTemplate(template.id)) }
        do {
            let response = try await service.applyTemplate(id: template.id)
            guard current == epoch else { return }
            lastTemplateApply = ConfigTemplateApplyRecord(template: template, response: response)
            let files = response.appliedFiles.isEmpty ? L("（无文件）") : response.appliedFiles.joined(separator: L("、"))
            templateNotice = L("已应用模板「\(template.name)」：写入 \(files)。自动快照「\(response.rollbackSnapshot.displayLabel)」（\(response.rollbackSnapshotId)）可用于撤销。policy.toml 即时生效；execution_limits.toml 需重启 daemon 后生效。配置与快照已回读。")
            onConfigChanged?()
            await loadSnapshots(force: true)
            await loadTemplates(force: true)
        } catch {
            guard current == epoch else { return }
            let failure = P3RequestFailure.classify(error)
            templateError = failure.message(context: L("应用模板"))
            if failure.isUnknown {
                templateNotice = L("模板应用结果待确认：已重新读取配置、模板与快照供核对，未自动重发。")
                onConfigChanged?()
                await loadSnapshots(force: true)
                await loadTemplates(force: true)
            } else if failure.isUnsupported {
                await loadTemplates(force: true)
            }
        }
    }

    // MARK: - Export

    func exportConfig() async -> ConfigExportPayload? {
        guard bound, let service, let current = begin(.exportConfig) else { return nil }
        transportNotice = nil
        transportError = nil
        defer { finish(current, .exportConfig) }
        do {
            let data = try await service.exportTeamConfig()
            guard current == epoch else { return nil }
            try TeamConfigExportSafety.validate(data)
            guard current == epoch else { return nil }
            let count = TeamConfigExportSafety.hostCount(data)
            transportNotice = L("已读取导出内容（\(count) 台主机）。请选择保存位置；导出不包含密码、私钥或 known_hosts。")
            return ConfigExportPayload(data: data, hostCount: count, digest: P3Digest.sha256(data))
        } catch {
            guard current == epoch else { return nil }
            if let unsafe = error as? TeamConfigExportSafety.UnsafeExport {
                transportError = unsafe.reason
            } else {
                transportError = describe(error, context: L("导出配置"))
            }
            return nil
        }
    }

    func noteExportSaved(to url: URL) {
        transportNotice = L("已导出到 \(url.path)（不含密码、私钥及 known_hosts）。")
        transportError = nil
    }

    func noteExportWriteFailed(_ message: String) {
        transportError = L("写入导出文件失败：\(message)")
        transportNotice = nil
    }

    func noteExportCancelled() {
        transportNotice = L("已取消保存导出文件，未写入任何文件。")
        transportError = nil
    }

    // MARK: - Import

    func previewImport(at url: URL, target: RemotePaletteScope? = nil) async {
        guard let service, target == service.registeredTeamConfigTarget,
              let current = begin(.previewImport) else { return }
        transportNotice = nil
        transportError = nil
        clearImportPreview()
        importResult = nil
        defer { finish(current, .previewImport) }
        do {
            let data = try readImportFile(at: url)
            let hostCount = try TeamConfigExportSafety.validateImport(data)
            if target != nil {
                do {
                    try TeamConfigExportSafety.validate(data)
                } catch {
                    throw TeamConfigExportSafety.UnsafeExport(
                        reason: L("登记服务仅接受不含凭据的团队配置包。请选择由团队配置导出生成的文件。"))
                }
            }
            let digest = P3Digest.sha256(data)
            let preview = try await service.previewTeamImport(data)
            guard current == epoch, target == service.registeredTeamConfigTarget else { return }
            importPreview = preview
            importPreviewID = UUID()
            importTarget = target
            importSourceName = url.lastPathComponent
            importDigest = digest
            importSourceURL = url
            importData = data
            transportNotice = L("已生成导入预览（文件含 \(hostCount) 台主机）。确认后才会写入；取消不会修改配置。")
        } catch {
            guard current == epoch else { return }
            if let unsafe = error as? TeamConfigExportSafety.UnsafeExport {
                transportError = unsafe.reason
            } else {
                let failure = P3RequestFailure.classify(error)
                if failure.isUnknown {
                    transportError = L("读取导入预览时连接中断，未写入任何配置，请重试。")
                } else {
                    transportError = describe(error, context: L("读取导入预览"))
                }
            }
        }
    }

    func cancelImportPreview(id: UUID? = nil) {
        guard busyAction == nil, id == nil || id == importPreviewID else { return }
        clearImportPreview()
        transportNotice = L("已取消导入预览，未写入任何配置。")
        transportError = nil
    }

    @discardableResult
    func confirmImport(id: UUID? = nil) async -> Bool {
        guard busyAction == nil, pendingConfirmation == nil,
              let preview = importPreview, let previewID = importPreviewID,
              id == nil || id == previewID,
              let url = importSourceURL, let digest = importDigest, let frozen = importData else { return false }
        guard let service, importTarget == service.registeredTeamConfigTarget else { return false }
        let target = importTarget
        guard let current = begin(.importConfig) else { return false }
        transportNotice = nil
        transportError = nil
        importResult = nil
        defer { finish(current, .importConfig) }

        guard importFileMatches(at: url, digest: digest) else { return false }
        if let target {
            do {
                let latest = try await service.previewTeamImport(frozen)
                guard current == epoch, !Task.isCancelled,
                      target == service.registeredTeamConfigTarget else { return false }
                guard latest == preview else {
                    clearImportPreview()
                    transportError = L("登记服务的导入预览已变化。请重新选择文件并核对预览。")
                    return false
                }
                guard importFileMatches(at: url, digest: digest) else { return false }
            } catch {
                guard current == epoch, target == service.registeredTeamConfigTarget else { return false }
                let failure = P3RequestFailure.classify(error)
                transportError = failure.isUnknown
                    ? L("读取导入预览时连接中断，未写入任何配置，请重试。")
                    : failure.message(context: L("读取导入预览"))
                return false
            }
        }

        do {
            let result = try await service.importTeamConfig(frozen)
            guard current == epoch else { return true }
            importResult = result
            clearImportPreview()
            let rules = result.riskRulesImported ? L("风险规则已导入") : L("风险规则未变更")
            let playbooks = result.playbooksImported ? L("剧本已导入") : L("剧本未变更")
            transportNotice = L("导入完成：新增 \(result.hostsAdded) 台，覆盖 \(result.hostsUpdated) 台，跳过 \(result.hostsSkipped) 台；\(rules)，\(playbooks)。配置已重新读取。")
            onConfigChanged?()
        } catch {
            guard current == epoch else { return true }
            // The write was sent. Drop the preview so the same confirmation
            // cannot be repeated blindly.
            clearImportPreview()
            let failure = P3RequestFailure.classify(error)
            transportError = failure.message(context: L("导入配置"))
            if failure.isUnknown {
                transportNotice = L("导入结果待确认：已重新读取主机与配置状态供核对，未自动重发。如需再次导入请重新选择文件并预览。")
                onConfigChanged?()
            }
        }
        return true
    }

    private func importFileMatches(at url: URL, digest: String) -> Bool {
        do {
            if P3Digest.sha256(try readImportFile(at: url)) == digest { return true }
            transportError = L("导入文件在预览后发生变化，旧预览已作废，未写入任何配置。请重新选择文件并预览。")
        } catch {
            transportError = L("无法重新读取导入文件：\(error.localizedDescription)。旧预览已作废，未写入任何配置。请重新选择并预览。")
        }
        clearImportPreview()
        return false
    }

    private func readImportFile(at url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    private func clearImportPreview() {
        importPreview = nil
        importPreviewID = nil
        importTarget = nil
        importSourceName = nil
        importDigest = nil
        importSourceURL = nil
        importData = nil
    }

    // MARK: - SSH config sync

    func loadSshSyncDiff(force: Bool = false) async {
        guard bound, let service, !sshDiffLoading else { return }
        let target = service.registeredSyncToolsTarget
        if sshDiffLoaded && !force && sshDiffTarget == target { return }
        let current = epoch
        sshDiffLoading = true
        defer { if current == epoch { sshDiffLoading = false } }
        do {
            let diff = try await service.sshSyncDiff()
            guard current == epoch, target == service.registeredSyncToolsTarget else { return }
            sshDiff = diff
            sshDiffTarget = target
            sshDiffLoaded = true
            sshDiffError = nil
        } catch {
            guard current == epoch, target == service.registeredSyncToolsTarget else { return }
            sshDiffError = describe(error, context: L("读取 SSH 配置差异"))
        }
    }

    func beginSshExport(registeredTarget: RegisteredSyncToolsTarget? = nil) {
        guard bound, let service, busyAction == nil, pendingConfirmation == nil,
              registeredTarget == service.registeredSyncToolsTarget else { return }
        let kind: ConfigSyncConfirmation.Kind
        if let registeredTarget {
            guard let sshDiff, sshDiffTarget == registeredTarget, sshDiffError == nil, !sshDiffLoading else { return }
            kind = .registeredSshExport(.init(target: registeredTarget, diff: sshDiff))
        } else {
            kind = .sshExport
        }
        pendingConfirmation = ConfigSyncConfirmation(
            id: UUID(), kind: kind, epoch: epoch, snapshot: nil, template: nil)
    }

    private func performRegisteredSshExport(_ draft: RegisteredSshSyncDraft) async -> Bool {
        guard let service, let current = begin(.sshExport) else { return false }
        sshNotice = nil
        sshError = nil
        defer { finish(current, .sshExport) }
        guard draft.target == service.registeredSyncToolsTarget else {
            sshError = L("登记服务或主机配置已变化。请重新读取 SSH 差异并确认。")
            return false
        }
        do {
            let latest = try await service.sshSyncDiff()
            guard current == epoch else { return false }
            guard !Task.isCancelled, draft.target == service.registeredSyncToolsTarget else {
                sshError = L("登记服务或主机配置已变化。请重新读取 SSH 差异并确认。")
                return false
            }
            sshDiff = latest
            sshDiffTarget = draft.target
            sshDiffError = nil
            guard draft.diff.matchesReviewedDiff(latest) else {
                sshError = L("SSH 差异已变化。请核对最新差异并重新确认。")
                return false
            }
        } catch {
            guard current == epoch else { return false }
            sshError = describe(error, context: L("复查 SSH 配置差异"))
            return false
        }
        await sendSshExport(current: current, service: service, target: draft.target)
        return true
    }

    private func performSshExport() async {
        guard let service, let current = begin(.sshExport) else { return }
        sshNotice = nil
        sshError = nil
        defer { finish(current, .sshExport) }
        await sendSshExport(current: current, service: service, target: nil)
    }

    private func sendSshExport(current: UUID, service: any ConfigSyncService,
                               target: RegisteredSyncToolsTarget?) async {
        do {
            let result: SshSyncExportResult
            if let target {
                result = try await service.sshSyncExport(expected: target)
            } else {
                result = try await service.sshSyncExport()
            }
            guard current == epoch, target == service.registeredSyncToolsTarget else { return }
            lastSshExport = result
            if target != nil {
                sshNotice = L("已在登记服务上导出 \(result.hostsExported) 台主机。")
            } else {
                sshNotice = L("已导出 \(result.hostsExported) 台主机到 SSH include 文件：\(result.path)。未改写 ~/.ssh/config 主文件。")
            }
            await loadSshSyncDiff(force: true)
        } catch {
            guard current == epoch, target == service.registeredSyncToolsTarget else { return }
            let failure = P3RequestFailure.classify(error)
            sshError = failure.message(context: L("导出 SSH 配置"))
            if failure.isUnknown {
                sshNotice = L("导出结果待确认：未自动重发，请检查目标 include 文件或重新读取差异核对。")
                await loadSshSyncDiff(force: true)
            }
        }
    }

    // MARK: - Helpers

    private func begin(_ action: BusyAction) -> UUID? {
        guard busyAction == nil else { return nil }
        busyAction = action
        return epoch
    }

    private func finish(_ started: UUID, _ action: BusyAction) {
        guard started == epoch else { return }
        if busyAction == action { busyAction = nil }
    }

    private func describe(_ error: any Error, context: String) -> String {
        P3RequestFailure.classify(error).message(context: context)
    }
}

extension TeamConfigExportSafety {
    /// Number of hosts in an already validated export bundle.
    static func hostCount(_ data: Data) -> Int {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let hosts = value["hosts"]?.arrayValue else { return 0 }
        return hosts.count
    }
}
