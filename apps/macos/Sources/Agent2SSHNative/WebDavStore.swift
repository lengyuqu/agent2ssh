import CryptoKit
import Foundation
import Observation

/// Desktop encrypted WebDAV backup routes (PA10).
@MainActor
protocol WebDavService: AnyObject {
    func config() async throws -> DesktopWebDavConfigView
    func update(_ request: DesktopWebDavUpdateRequest) async throws -> DesktopWebDavConfigView
    func test() async throws -> DesktopWebDavStatus
    func test(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus
    func push(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus
    func syncContext(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus
    func pull() async throws -> DesktopWebDavPullResult
    func pull(expected: DesktopWebDavTarget) async throws -> DesktopWebDavPullResult
    func restore(downloadId: String?, expected: DesktopWebDavTarget?) async throws -> DesktopWebDavRestoreResult
}

extension WebDavService {
    func syncContext(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus {
        try await push(expected: expected)
    }
    func test(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus { try await test() }
    func pull(expected: DesktopWebDavTarget) async throws -> DesktopWebDavPullResult { try await pull() }
}

struct WebDavConfirmation: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case push
        case enableAutoBackup
        case restoreRemote
        case restoreDownload(DesktopWebDavPullResult)
    }

    let id: UUID
    let kind: Kind
    let epoch: UUID
    let target: DesktopWebDavTarget?
    var registeredShortcut: WebDavPaletteRequest? = nil

    private var destination: String {
        guard let target else { return "" }
        let account = target.username.isEmpty ? L("匿名") : target.username
        return L("服务器：\(target.url)\n账号：\(account)\n远端路径：\(target.remotePath)\n\n")
    }

    var isDestructive: Bool {
        switch kind {
        case .push, .enableAutoBackup: false
        case .restoreRemote, .restoreDownload: true
        }
    }

    var title: String {
        switch kind {
        case .push: return L("上传并覆盖远端备份？")
        case .enableAutoBackup: return L("开启本机 WebDAV 自动备份？")
        case .restoreRemote: return L("恢复云端配置？")
        case .restoreDownload: return L("用下载的备份恢复本地配置？")
        }
    }

    var message: String {
        switch kind {
        case .push:
            return destination + L("将把当前本地便携配置加密后上传，覆盖远端已有备份。\n\n不会修改本地配置。上传失败时远端备份可能保持原样或只写入了一部分，状态区会显示最近结果。")
        case .enableAutoBackup:
            return destination + L("本机配置变更后和每隔 10 分钟，将自动上传加密备份并覆盖此路径的已有备份。")
        case .restoreRemote:
            return destination + L("将下载并解密上面的远端备份，用它覆盖当前本地便携配置（主机、分组、代理、规则、策略、剧本等），并移除备份中不存在的便携配置文件。\n\n恢复前 daemon 会自动创建 pre-cloud-restore 快照，可用它撤销这次恢复。SSH 私钥、known_hosts 与终端录制不在备份范围内，不受影响。")
        case .restoreDownload(let download):
            return L("将用已下载并验证的备份副本（\(download.id)，\(download.fileCount) 个文件）覆盖当前本地便携配置，并移除备份中不存在的便携配置文件。\n\n恢复前 daemon 会自动创建 pre-cloud-restore 快照，可用它撤销这次恢复。SSH 私钥、known_hosts 与终端录制不在备份范围内，不受影响。")
        }
    }

    var confirmTitle: String {
        switch kind {
        case .push: return L("上传备份")
        case .enableAutoBackup: return L("开启自动备份")
        case .restoreRemote, .restoreDownload: return L("恢复配置")
        }
    }
}

/// PM19: the desktop WebDAV sync surface.
///
/// Two rules shape this store more than anything else:
///
/// 1. `GET /webdav/status` is **not** used. That route belongs to the CLI's
///    versioned multi-file sync; the desktop encrypted backup has its own
///    config and embedded status on `GET /webdav/config`.
/// 2. Saved secrets are never echoed. The form never receives a password from
///    the daemon; leaving a password field blank keeps the stored secret, a
///    non-empty value replaces it and an explicit clear toggle deletes it.
@MainActor @Observable
final class WebDavStore {
    enum Busy: Equatable, Sendable {
        case saving
        case testing
        case pulling
        case pushing
        case enablingAutoBackup
        case autoBackingUp
        case restoring
    }

    @ObservationIgnored private var service: (any WebDavService)?
    private(set) var revision: UUID?
    private(set) var capabilities: Set<String> = []
    @ObservationIgnored private(set) var epoch = UUID()

    @ObservationIgnored var onConfigChanged: (@MainActor () -> Void)?

    let dataset: WebDavDatasetStore

    var bound: Bool { service != nil }
    var supportsWebDAV: Bool { bound && capabilities.contains("webdav.sync") }

    private(set) var config: DesktopWebDavConfigView?
    private(set) var status: DesktopWebDavStatus?
    private(set) var loading = false
    private(set) var loadError: String?
    private(set) var busy: Busy?
    private(set) var actionNotice: String?
    private(set) var actionError: String?
    private(set) var pendingConfirmation: WebDavConfirmation?
    private(set) var downloads: [DesktopWebDavPullResult] = []
    private(set) var lastPull: DesktopWebDavPullResult?
    private(set) var lastRestore: DesktopWebDavRestoreResult?

    // Draft fields. Only the user edits these; a refresh never replaces a
    // dirty draft, so switching tabs or closing the window loses nothing.
    private(set) var draftEnabled = false
    private(set) var draftURL = ""
    private(set) var draftUsername = ""
    private(set) var draftRemotePath = ""
    private(set) var draftPassword = ""
    private(set) var draftSyncPassword = ""
    private(set) var draftClearPassword = false
    private(set) var draftClearSyncPassword = false
    private(set) var formDirty = false

    var hasSavedPassword: Bool { config?.passwordConfigured == true }
    var hasSavedSyncPassword: Bool { config?.syncPasswordConfigured == true }

    var supportsContextSync: Bool { capabilities.contains("webdav.host_context.v1") }

    var canConfirmRemoteTarget: Bool {
        supportsWebDAV && capabilities.contains("webdav.expected_target")
    }

    private func checkRemoteCapability() -> Bool {
        guard canConfirmRemoteTarget else {
            actionError = L("当前服务无法校验 WebDAV 目标，请升级后再上传或恢复云端配置。")
            return false
        }
        return true
    }

    var isActing: Bool { busy != nil }

    private var requiresExpectedTarget = false

    private struct AutoBackupConsent: Codable {
        enum Suspension: String, Codable {
            case targetChanged
            case outcomeUnknown
        }

        let targetFingerprint: String
        var suspension: Suspension?
    }

    @ObservationIgnored private let autoBackupDefaults: UserDefaults
    @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private var canUseLocalBinding: (@MainActor () -> Bool)?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var intervalTask: Task<Void, Never>?
    @ObservationIgnored private var autoBackupQueued = false
    private var autoBackupKey: String?
    private var autoBackupConsent: AutoBackupConsent?
    private var autoBackupReviewRead = false
    private var autoBackupResult: AutoBackupState?

    init(autoBackupDefaults: UserDefaults = .standard,
         sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.autoBackupDefaults = autoBackupDefaults
        self.sleep = sleep
        self.dataset = WebDavDatasetStore(defaults: autoBackupDefaults)
        dataset.legacyWriting = { [weak self] in self?.busy != nil || self?.pendingConfirmation != nil }
        dataset.legacyAutoEnabled = { [weak self] in self?.autoBackupEnabled == true }
        dataset.onScheduleChange = { [weak self] in self?.updateAutoBackupTimer() }
    }

    deinit {
        debounceTask?.cancel()
        intervalTask?.cancel()
    }

    enum AutoBackupState: Equatable {
        case off
        case ready
        case running
        case saved(Date)
        case failed
        case conflict
        case draft
        case unsupported
        case targetChanged
        case outcomeUnknown

        var message: String {
            switch self {
            case .off: L("自动备份已关闭。")
            case .ready: L("配置变更后和每隔 10 分钟自动备份。")
            case .running: L("正在自动备份…")
            case .saved(let time): L("最近一次自动备份成功：\(time.formatted())")
            case .failed: L("自动备份失败。请检查连接及 WebDAV 状态。")
            case .conflict: L("WebDAV 同步冲突。已保留两端数据，请先下载并核对远端备份。")
            case .draft: L("有未保存的修改，自动备份已暂停。")
            case .unsupported: L("当前本机服务无法校验 WebDAV 目标。升级服务后可用。")
            case .targetChanged: L("保存的 WebDAV 目标已变化。请核对并重新开启自动备份。")
            case .outcomeUnknown: L("自动备份已暂停。上传可能已送达，请核对状态和远端备份后再开启。")
            }
        }

        var isError: Bool {
            self == .failed || self == .conflict || self == .targetChanged || self == .outcomeUnknown
        }
    }

    var hasLocalAutoBackup: Bool { autoBackupKey != nil }

    var autoBackupEnabled: Bool {
        autoBackupConsent != nil && autoBackupConsent?.suspension == nil
    }

    var autoBackupNeedsReview: Bool {
        autoBackupConsent?.suspension == .outcomeUnknown && !autoBackupReviewRead
    }

    var autoBackupState: AutoBackupState {
        if busy == .autoBackingUp { return .running }
        if autoBackupConsent?.suspension == .outcomeUnknown { return .outcomeUnknown }
        if autoBackupConsent?.suspension == .targetChanged { return .targetChanged }
        if !canConfirmRemoteTarget { return .unsupported }
        if !autoBackupEnabled { return .off }
        if formDirty { return .draft }
        return autoBackupResult ?? .ready
    }

    // MARK: Binding

    func bind(_ service: (any WebDavService)?, revision: UUID?, capabilities: Set<String>,
              requiresExpectedTarget: Bool = false, autoBackupDirectory: String? = nil,
              canUseLocalBinding: (@MainActor () -> Bool)? = nil) {
        self.requiresExpectedTarget = requiresExpectedTarget
        let backupKey = autoBackupDirectory.flatMap(Self.autoBackupPreferenceKey)
        guard let service, let revision else {
            if self.service != nil || self.revision != nil { clearInstanceState() }
            self.service = nil
            self.revision = nil
            self.capabilities = []
            return
        }
        if self.revision != revision || self.service == nil || autoBackupKey != backupKey {
            clearInstanceState()
            self.revision = revision
            autoBackupKey = backupKey
            if let backupKey, let data = autoBackupDefaults.data(forKey: backupKey) {
                autoBackupConsent = try? JSONDecoder().decode(AutoBackupConsent.self, from: data)
            }
        }
        self.service = service
        self.capabilities = capabilities
        self.canUseLocalBinding = canUseLocalBinding
        updateAutoBackupTimer()
    }

    func bindDataset(_ service: (any WebDavDatasetService)?, revision: UUID?, identity: String?,
                     isLocal: Bool, available: (@MainActor () -> Bool)? = nil) {
        dataset.bind(service, revision: revision, identity: identity, isLocal: isLocal, available: available)
        updateAutoBackupTimer()
    }

    func reset() {
        clearInstanceState()
        dataset.reset(preserveDraft: true)
        service = nil
        revision = nil
        capabilities = []
    }

    private func clearInstanceState() {
        debounceTask?.cancel()
        debounceTask = nil
        intervalTask?.cancel()
        intervalTask = nil
        autoBackupQueued = false
        autoBackupKey = nil
        autoBackupConsent = nil
        autoBackupReviewRead = false
        autoBackupResult = nil
        canUseLocalBinding = nil
        epoch = UUID()
        config = nil
        status = nil
        loading = false
        loadError = nil
        busy = nil
        actionNotice = nil
        actionError = nil
        pendingConfirmation = nil
        downloads = []
        lastPull = nil
        lastRestore = nil
        draftEnabled = false
        draftURL = ""
        draftUsername = ""
        draftRemotePath = ""
        draftPassword = ""
        draftSyncPassword = ""
        draftClearPassword = false
        draftClearSyncPassword = false
        formDirty = false
    }

    // MARK: Draft editing

    func setEnabled(_ value: Bool) {
        guard draftEnabled != value else { return }
        draftEnabled = value
        formDirty = true
    }

    func setURL(_ value: String) {
        guard draftURL != value else { return }
        draftURL = value
        formDirty = true
    }

    func setUsername(_ value: String) {
        guard draftUsername != value else { return }
        draftUsername = value
        formDirty = true
    }

    func setRemotePath(_ value: String) {
        guard draftRemotePath != value else { return }
        draftRemotePath = value
        formDirty = true
    }

    func setPassword(_ value: String) {
        guard draftPassword != value else { return }
        draftPassword = value
        formDirty = true
    }

    func setSyncPassword(_ value: String) {
        guard draftSyncPassword != value else { return }
        draftSyncPassword = value
        formDirty = true
    }

    func setClearPassword(_ value: Bool) {
        guard draftClearPassword != value else { return }
        draftClearPassword = value
        formDirty = true
    }

    func setClearSyncPassword(_ value: Bool) {
        guard draftClearSyncPassword != value else { return }
        draftClearSyncPassword = value
        formDirty = true
    }

    // MARK: Loading

    func loadIfNeeded() async {
        await dataset.loadIfNeeded()
        guard config == nil, !loading else { return }
        await loadConfig(force: false)
    }

    func loadConfig(force: Bool = true) async {
        guard supportsWebDAV, let service, !loading,
              busy != .autoBackingUp, busy != .enablingAutoBackup else { return }
        let current = epoch
        loading = true
        defer {
            if current == epoch {
                loading = false
                scheduleAutoBackupIfReady()
            }
        }
        do {
            let view = try await service.config()
            guard current == epoch else { return }
            adoptConfig(view)
        } catch {
            guard current == epoch else { return }
            loadError = P3RequestFailure.classify(error).message(context: L("读取 WebDAV 配置"))
        }
    }

    private func adoptConfig(_ view: DesktopWebDavConfigView) {
        config = view
        status = view.status
        loadError = nil
        if !formDirty { applyToDraft(view) }
        if let consent = autoBackupConsent, consent.suspension == nil,
           view.enabled == false || view.configured == false || view.syncPasswordConfigured == false
            || Self.fingerprint(DesktopWebDavTarget(view)) != consent.targetFingerprint {
            suspendAutoBackup(.targetChanged)
        }
    }

    private func applyToDraft(_ view: DesktopWebDavConfigView) {
        draftEnabled = view.enabled
        draftURL = view.url
        draftUsername = view.username ?? ""
        draftRemotePath = view.remotePath
        draftPassword = ""
        draftSyncPassword = ""
        draftClearPassword = false
        draftClearSyncPassword = false
        formDirty = false
    }

    // MARK: Save

    @discardableResult
    func save() async -> Bool {
        guard supportsWebDAV, let service, let current = begin(.saving) else { return false }
        actionNotice = nil
        actionError = nil
        defer { finish(current, .saving) }

        let urlText = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !urlText.isEmpty {
            guard let components = URLComponents(string: urlText),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil,
                  components.query == nil, components.fragment == nil else {
                actionError = L("WebDAV URL 必须是 http/https 地址，且不能包含用户名、密码、查询串或片段。")
                return false
            }
        }
        let pathText = draftRemotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if draftEnabled && (urlText.isEmpty || pathText.isEmpty) {
            actionError = L("启用 WebDAV 同步前必须填写 URL 与远端路径。")
            return false
        }
        if draftClearPassword && !draftPassword.isEmpty {
            actionError = L("不能同时替换并清除 WebDAV 密码。")
            return false
        }
        if draftClearSyncPassword && !draftSyncPassword.isEmpty {
            actionError = L("不能同时替换并清除同步加密口令。")
            return false
        }
        if draftEnabled && !hasSavedSyncPassword && draftSyncPassword.isEmpty {
            actionError = L("启用同步前需要填写同步加密口令（留空保留只适用于已保存的口令）。")
            return false
        }
        if draftEnabled && hasSavedSyncPassword && draftClearSyncPassword && draftSyncPassword.isEmpty {
            actionError = L("已启用同步时不能清除同步加密口令；请先关闭启用开关并保存。")
            return false
        }

        var request = DesktopWebDavUpdateRequest()
        request.enabled = draftEnabled
        request.url = urlText
        request.username = draftUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        request.remotePath = pathText
        if !draftPassword.isEmpty { request.password = draftPassword }
        if draftClearPassword { request.clearPassword = true }
        if !draftSyncPassword.isEmpty { request.syncPassword = draftSyncPassword }
        if draftClearSyncPassword { request.clearSyncPassword = true }

        do {
            let saved = try await service.update(request)
            guard current == epoch else { return true }
            applyToDraft(saved)
            adoptConfig(saved)
            actionNotice = L("WebDAV 配置已保存。密码与加密口令不会回显；留空保存表示保持原值。")
            return true
        } catch {
            guard current == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            actionError = failure.message(
                context: L("保存 WebDAV 配置"),
                locked: L("凭据库已锁定：未保存任何更改。请先在「凭据」页解锁凭据库，然后重试。"))
            if failure.isUnknown {
                // The write may have landed. Re-read the stored config; the
                // dirty draft is kept because it was never confirmed saved.
                await loadConfig(force: true)
                actionNotice = L("保存结果待确认：已重新读取服务端配置供核对，未自动重发。")
            }
            return false
        }
    }

    // MARK: Test / push / pull

    func testConnection() async {
        guard supportsWebDAV, let service, let current = begin(.testing) else { return }
        actionNotice = nil
        actionError = nil
        defer { finish(current, .testing) }
        if formDirty {
            actionError = L("有未保存的修改。请先保存配置，再测试连接（测试使用已保存的配置）。")
            return
        }
        guard let config else {
            actionError = L("尚未读取到 WebDAV 配置，请先刷新。")
            return
        }
        guard config.configured else {
            actionError = L("WebDAV 配置不完整，请先保存 URL 与远端路径。")
            return
        }
        do {
            let result = try await (requiresExpectedTarget
                ? service.test(expected: DesktopWebDavTarget(config)) : service.test())
            guard current == epoch else { return }
            status = result
            actionNotice = L("连接测试成功。\(result.syncSummary)")
            await loadConfig(force: true)
        } catch {
            guard current == epoch else { return }
            let failure = P3RequestFailure.classify(error)
            actionError = failure.isUnknown
                ? L("测试结果待确认：请求可能已送达，未自动重发。已重新读取状态供核对。")
                : failure.message(context: L("测试连接"),
                                  locked: L("凭据库已锁定：无法读取已保存的 WebDAV 密码。请先解锁凭据库后重试。"))
            await loadConfig(force: true)
        }
    }

    var pushUnavailableReason: String? {
        guard canConfirmRemoteTarget else {
            return L("当前服务无法校验 WebDAV 目标，请升级后再上传或恢复云端配置。")
        }
        guard busy == nil, !dataset.working, !dataset.hasModal, dataset.pending == nil else {
            return L("请等待当前 WebDAV 操作完成。")
        }
        guard pendingConfirmation == nil else { return L("请先完成当前 WebDAV 确认。") }
        guard !formDirty else { return L("有未保存的修改。请先保存配置，再上传备份。") }
        guard let config, !loading else { return L("尚未读取到 WebDAV 配置。") }
        guard config.enabled else { return L("WebDAV 同步未启用，请先启用并保存配置。") }
        guard config.configured else { return L("WebDAV 配置不完整，请检查 URL 与远端路径。") }
        return nil
    }

    @discardableResult
    func beginPush(registeredShortcut: WebDavPaletteRequest? = nil) -> Bool {
        guard supportsWebDAV, busy == nil, pendingConfirmation == nil, let config else { return false }
        if let reason = pushUnavailableReason {
            actionError = reason
            return false
        }
        actionNotice = nil
        actionError = nil
        pendingConfirmation = WebDavConfirmation(
            id: UUID(), kind: .push, epoch: epoch, target: DesktopWebDavTarget(config),
            registeredShortcut: registeredShortcut)
        return true
    }

    func pullBackup() async {
        guard supportsWebDAV, let service, let current = begin(.pulling) else { return }
        actionNotice = nil
        actionError = nil
        defer { finish(current, .pulling) }
        if formDirty {
            actionError = L("有未保存的修改。请先保存配置，再下载备份。")
            return
        }
        guard let config, config.configured else {
            actionError = L("WebDAV 配置不完整，请先保存 URL 与远端路径。")
            return
        }
        do {
            let result = try await (requiresExpectedTarget
                ? service.pull(expected: DesktopWebDavTarget(config)) : service.pull())
            guard current == epoch else { return }
            lastPull = result
            if !downloads.contains(where: { $0.id == result.id }) { downloads.insert(result, at: 0) }
            actionNotice = L("已下载并验证备份：\(result.fileCount) 个文件，\(P3Bytes.human(Int64(result.bytes)))，副本 \(result.id)。本地配置未被修改；如需应用请使用「恢复」。")
            await loadConfig(force: true)
        } catch {
            guard current == epoch else { return }
            let failure = P3RequestFailure.classify(error)
            actionError = failure.isUnknown
                ? L("下载结果待确认：请求可能已送达，未自动重发。已重新读取状态供核对。")
                : failure.message(context: L("下载备份"),
                                  locked: L("凭据库已锁定：无法使用同步加密口令下载备份。请先解锁凭据库后重试。"))
            await loadConfig(force: true)
        }
    }

    func beginRestoreRemote() {
        guard supportsWebDAV, bound, busy == nil, pendingConfirmation == nil, let config else { return }
        guard checkRemoteCapability() else { return }
        if formDirty {
            actionError = L("有未保存的修改。请先保存配置，再恢复云端配置。")
            return
        }
        guard config.configured else {
            actionError = L("WebDAV 配置不完整，请先保存 URL 与远端路径。")
            return
        }
        pendingConfirmation = WebDavConfirmation(
            id: UUID(), kind: .restoreRemote, epoch: epoch, target: DesktopWebDavTarget(config))
    }

    func beginRestoreDownload(_ download: DesktopWebDavPullResult) {
        guard supportsWebDAV, bound, busy == nil, pendingConfirmation == nil else { return }
        guard downloads.contains(where: { $0.id == download.id }) else {
            actionError = L("该下载副本已不在当前列表中，请重新下载。")
            return
        }
        if formDirty {
            actionError = L("有未保存的修改。请先保存配置（或重新加载），再恢复配置。")
            return
        }
        let target = requiresExpectedTarget ? config.map(DesktopWebDavTarget.init) : nil
        if requiresExpectedTarget {
            guard checkRemoteCapability(), target != nil else { return }
        }
        pendingConfirmation = WebDavConfirmation(
            id: UUID(), kind: .restoreDownload(download), epoch: epoch, target: target)
    }

    func cancelConfirmation(id: UUID? = nil) {
        guard id == nil || pendingConfirmation?.id == id else { return }
        pendingConfirmation = nil
        scheduleAutoBackupIfReady()
    }

    @discardableResult
    func confirmPending(id: UUID? = nil, presentedWorkspace: Workspace? = nil) async -> Bool {
        guard busy == nil else { return false }
        guard let plan = pendingConfirmation, id == nil || id == plan.id else { return false }
        pendingConfirmation = nil
        defer { scheduleAutoBackupIfReady() }
        if let request = plan.registeredShortcut {
            guard let presentedWorkspace, presentedWorkspace.webdav === self,
                  request.canConfirmRegistered(in: presentedWorkspace) else {
                actionError = L("导航来源已变化，请重新选择。")
                return false
            }
        }
        guard plan.epoch == epoch else {
            actionError = L("daemon 实例已变化，旧确认已失效，未发送请求。请刷新后重新选择。")
            return false
        }
        guard supportsWebDAV, let service else {
            actionError = L("daemon 未连接或不支持 WebDAV 同步，未发送请求。")
            return false
        }
        guard !formDirty else {
            actionError = L("配置有未保存的修改，旧确认已失效，未发送请求。请先保存后再操作。")
            return false
        }
        switch plan.kind {
        case .enableAutoBackup:
            guard let target = plan.target else { return false }
            return await enableAutoBackup(target: target, service: service)
        case .push, .restoreRemote:
            guard checkRemoteCapability() else { return false }
            guard let target = plan.target, let config, target == DesktopWebDavTarget(config) else {
                actionError = L("WebDAV 目标已变化，未发送请求。请核对后重新确认。")
                return false
            }
            if plan.kind == .push {
                await performPush(target: target, service: service)
            } else {
                await performRestore(downloadId: nil, target: target, service: service)
            }
            return true
        case .restoreDownload(let download):
            guard downloads.contains(where: { $0.id == download.id }) else {
                actionError = L("下载副本已不在当前列表中，旧确认已失效，未发送请求。")
                return false
            }
            if let target = plan.target, config.map(DesktopWebDavTarget.init) != target {
                actionError = L("WebDAV 目标已变化，未发送请求。请核对后重新确认。")
                return false
            }
            await performRestore(downloadId: download.id, target: plan.target, service: service)
            return true
        }
    }

    // A completed HTTP exchange with the daemon does not prove whether the
    // DAV server accepted its PUT. A lost upstream response must pause the
    // scheduler just like a lost response from the daemon itself.
    private func uploadUncertain(_ error: any Error) -> Bool {
        if P3RequestFailure.classify(error).isUnknown || error is URLError || error is CancellationError { return true }
        guard let failure = error as? DaemonError, failure.status == 502,
              failure.code == "webdav_remote_error" else { return false }
        return !failure.message.hasPrefix("WebDAV upload failed: HTTP ")
            && !failure.message.hasPrefix("WebDAV upload failed: connection failed")
    }

    private func performPush(target: DesktopWebDavTarget, service: any WebDavService) async {
        guard let current = begin(.pushing) else { return }
        actionNotice = nil
        actionError = nil
        defer { finish(current, .pushing) }
        do {
            let result = try await service.push(expected: target)
            guard current == epoch else { return }
            status = result
            if result.lastSuccess == true {
                let remote = result.lastRemotePath ?? target.remotePath
                let size = result.lastUploadedBytes.map { P3Bytes.human(Int64($0)) } ?? L("大小未知")
                actionNotice = L("已上传加密备份到 \(remote)（密文 \(size)）。")
            } else {
                actionError = result.lastMessage ?? L("未能确认 WebDAV 上传结果。")
            }
            await loadConfig(force: true)
        } catch {
            guard current == epoch else { return }
            if (error as? DaemonError)?.status == 412 {
                actionError = L("WebDAV 目标已变化，本次操作已取消。请核对最新配置后重新确认。")
                await loadConfig(force: true)
                return
            }
            let failure = P3RequestFailure.classify(error)
            if uploadUncertain(error) && autoBackupEnabled { suspendAutoBackup(.outcomeUnknown) }
            actionError = uploadUncertain(error)
                ? L("上传结果待确认：请求可能已送达，未自动重发。已重新读取状态供核对。")
                : failure.message(context: L("上传备份"),
                                  locked: L("凭据库已锁定：无法读取同步加密口令。请先解锁凭据库后重试。"))
            await loadConfig(force: true)
        }
    }

    private func performRestore(downloadId: String?, target: DesktopWebDavTarget?, service: any WebDavService) async {
        guard let current = begin(.restoring) else { return }
        actionNotice = nil
        actionError = nil
        defer { finish(current, .restoring) }
        do {
            let result = try await service.restore(downloadId: downloadId, expected: target)
            guard current == epoch else { return }
            lastRestore = result
            actionNotice = L("已恢复\(result.sourceTitle)中的 \(result.fileCount) 个文件。恢复前自动快照：\(result.backupId)，可在「本地快照」中恢复它以撤销。配置已重新读取。")
            onConfigChanged?()
            await loadConfig(force: true)
        } catch {
            guard current == epoch else { return }
            if (error as? DaemonError)?.status == 412 {
                actionError = L("WebDAV 目标已变化，本次操作已取消。请核对最新配置后重新确认。")
                await loadConfig(force: true)
                return
            }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                if autoBackupEnabled { suspendAutoBackup(.outcomeUnknown) }
                actionError = L("恢复结果待确认：请求可能已写入本地配置，未自动重发。已重新读取配置状态供核对。")
                onConfigChanged?()
            } else {
                actionError = failure.message(
                    context: L("恢复云端配置"),
                    locked: L("凭据库已锁定：无法解密云端备份，未修改本地配置。请先解锁凭据库后重试。"))
            }
            await loadConfig(force: true)
        }
    }

    // MARK: Local automatic backup

    private static func autoBackupPreferenceKey(_ directory: String) -> String? {
        guard directory.hasPrefix("/") else { return nil }
        let path = URL(fileURLWithPath: directory, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().path
        return "agent2ssh.webdav.auto-backup.v1." + digest(path)
    }

    private static func fingerprint(_ target: DesktopWebDavTarget) -> String {
        digest([target.url, target.username, target.remotePath, String(target.enabled)]
            .map { "\($0.utf8.count):\($0)" }.joined())
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func writeAutoBackupConsent(_ consent: AutoBackupConsent) -> Bool {
        guard let autoBackupKey, let data = try? JSONEncoder().encode(consent) else { return false }
        autoBackupDefaults.set(data, forKey: autoBackupKey)
        return true
    }

    var canToggleAutoBackup: Bool {
        guard hasLocalAutoBackup, busy == nil, pendingConfirmation == nil,
              !dataset.working, !dataset.hasModal else { return false }
        if dataset.automaticRequested || dataset.pending != nil { return false }
        if autoBackupEnabled { return true }
        return !autoBackupNeedsReview && pushUnavailableReason == nil
            && config?.syncPasswordConfigured == true && canUseLocalBinding?() == true
    }

    func setAutoBackupEnabled(_ enabled: Bool) {
        guard canToggleAutoBackup else { return }
        if enabled {
            guard !autoBackupEnabled, let config else { return }
            actionNotice = nil
            actionError = nil
            pendingConfirmation = WebDavConfirmation(
                id: UUID(), kind: .enableAutoBackup, epoch: epoch, target: DesktopWebDavTarget(config))
        } else if let autoBackupKey, autoBackupEnabled {
            autoBackupDefaults.removeObject(forKey: autoBackupKey)
            autoBackupConsent = nil
            autoBackupResult = nil
            stopQueuedAutoBackup()
            updateAutoBackupTimer()
        }
    }

    private func enableAutoBackup(target: DesktopWebDavTarget, service: any WebDavService) async -> Bool {
        guard canToggleAutoBackup, let config, DesktopWebDavTarget(config) == target,
              let current = begin(.enablingAutoBackup) else {
            actionError = L("WebDAV 目标已变化，未发送请求。请核对后重新确认。")
            return false
        }
        defer { finish(current, .enablingAutoBackup) }
        do {
            let latest = try await service.config()
            guard current == epoch, !formDirty, canConfirmRemoteTarget, canUseLocalBinding?() == true else {
                return false
            }
            adoptConfig(latest)
            guard latest.enabled, latest.configured, latest.syncPasswordConfigured,
                  DesktopWebDavTarget(latest) == target else {
                actionError = L("WebDAV 目标已变化，未发送请求。请核对后重新确认。")
                return false
            }
            let consent = AutoBackupConsent(targetFingerprint: Self.fingerprint(target))
            guard writeAutoBackupConsent(consent) else { return false }
            autoBackupConsent = consent
            autoBackupReviewRead = false
            autoBackupResult = nil
            updateAutoBackupTimer()
            return true
        } catch {
            guard current == epoch else { return false }
            actionError = L("无法读取已保存的 WebDAV 配置，请刷新后重试。")
            return false
        }
    }

    func reviewAutoBackup() async {
        guard hasLocalAutoBackup, autoBackupNeedsReview, !loading, busy == nil,
              canUseLocalBinding?() == true else { return }
        let current = epoch
        await loadConfig(force: true)
        guard current == epoch, loadError == nil, config != nil else { return }
        autoBackupReviewRead = true
    }

    private func suspendAutoBackup(_ reason: AutoBackupConsent.Suspension) {
        guard var consent = autoBackupConsent else { return }
        consent.suspension = reason
        _ = writeAutoBackupConsent(consent)
        autoBackupConsent = consent
        autoBackupReviewRead = false
        stopQueuedAutoBackup()
        updateAutoBackupTimer()
    }

    private func stopQueuedAutoBackup() {
        autoBackupQueued = false
        debounceTask?.cancel()
        debounceTask = nil
    }

    private var autoScheduleEnabled: Bool {
        dataset.autoEnabled || (autoBackupEnabled && canConfirmRemoteTarget && dataset.pending == nil)
    }

    private func updateAutoBackupTimer() {
        guard autoScheduleEnabled else {
            intervalTask?.cancel()
            intervalTask = nil
            return
        }
        guard intervalTask == nil else { scheduleAutoBackupIfReady(); return }
        // On enable/rebind inspect the remote before the first local edit.
        // A pending load or confirmation will release the queued check.
        if dataset.autoEnabled || supportsContextSync { noteAutoBackupChange() }
        let sleep = self.sleep
        intervalTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await sleep(.seconds(600))
                    guard !Task.isCancelled, let self else { return }
                    self.noteAutoBackupChange()
                }
            } catch { return }
        }
    }

    func noteAutoBackupChange() {
        guard autoScheduleEnabled else { return }
        autoBackupQueued = true
        debounceTask?.cancel()
        debounceTask = nil
        scheduleAutoBackupIfReady()
    }

    private var autoBackupMayStart: Bool {
        guard busy == nil, pendingConfirmation == nil, !dataset.working, !dataset.hasModal else { return false }
        if dataset.autoEnabled { return dataset.autoReady }
        return autoScheduleEnabled && canUseLocalBinding?() == true
            && !formDirty && !loading && config != nil
    }

    private func scheduleAutoBackupIfReady() {
        guard autoBackupQueued, debounceTask == nil, autoBackupMayStart else { return }
        let sleep = self.sleep
        debounceTask = Task { [weak self] in
            do { try await sleep(.seconds(2)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.debounceTask = nil
            await self.runAutoBackup()
        }
    }

    private func runAutoBackup() async {
        if autoBackupQueued, autoBackupMayStart, dataset.autoEnabled {
            autoBackupQueued = false
            await dataset.runAutomatic()
            return
        }
        guard autoBackupQueued, autoBackupMayStart, let consent = autoBackupConsent,
              let service, let current = begin(.autoBackingUp) else { return }
        autoBackupQueued = false
        defer { finish(current, .autoBackingUp) }

        let latest: DesktopWebDavConfigView
        do {
            latest = try await service.config()
        } catch {
            if current == epoch { autoBackupResult = .failed }
            return
        }
        guard current == epoch, canConfirmRemoteTarget, canUseLocalBinding?() == true, !formDirty else { return }
        adoptConfig(latest)
        guard autoBackupEnabled else { return }

        // Keep the pause across a daemon restart or app exit during a write.
        // Only a definitive response clears this record.
        var inFlight = consent
        inFlight.suspension = .outcomeUnknown
        guard writeAutoBackupConsent(inFlight) else {
            autoBackupResult = .failed
            return
        }
        do {
            let target = DesktopWebDavTarget(latest)
            let result: DesktopWebDavStatus
            if supportsContextSync {
                result = try await service.syncContext(expected: target)
            } else {
                result = try await service.push(expected: target)
            }
            guard current == epoch else { return }
            status = result
            if result.lastSuccess == nil {
                suspendAutoBackup(.outcomeUnknown)
            } else {
                _ = writeAutoBackupConsent(consent)
                autoBackupResult = result.lastSuccess == true ? .saved(.now) : .failed
            }
        } catch {
            guard current == epoch else { return }
            if (error as? DaemonError)?.status == 412 {
                suspendAutoBackup(.targetChanged)
                do {
                    let changed = try await service.config()
                    if current == epoch { adoptConfig(changed) }
                } catch { return }
            } else if uploadUncertain(error) {
                suspendAutoBackup(.outcomeUnknown)
            } else {
                _ = writeAutoBackupConsent(consent)
                autoBackupResult = (error as? DaemonError)?.code == "webdav_sync_conflict" ? .conflict : .failed
            }
        }
    }

    // MARK: Helpers

    private func begin(_ action: Busy) -> UUID? {
        guard busy == nil, !dataset.working, !dataset.hasModal else { return nil }
        busy = action
        return epoch
    }

    private func finish(_ started: UUID, _ action: Busy) {
        guard started == epoch else { return }
        if busy == action { busy = nil }
        scheduleAutoBackupIfReady()
    }
}
