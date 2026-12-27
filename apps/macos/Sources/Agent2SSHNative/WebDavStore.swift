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
    func pull() async throws -> DesktopWebDavPullResult
    func pull(expected: DesktopWebDavTarget) async throws -> DesktopWebDavPullResult
    func restore(downloadId: String?, expected: DesktopWebDavTarget?) async throws -> DesktopWebDavRestoreResult
}

extension WebDavService {
    func test(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus { try await test() }
    func pull(expected: DesktopWebDavTarget) async throws -> DesktopWebDavPullResult { try await pull() }
}

struct WebDavConfirmation: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case push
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

    var title: String {
        switch kind {
        case .push: return L("上传并覆盖远端备份？")
        case .restoreRemote: return L("恢复云端配置？")
        case .restoreDownload: return L("用下载的备份恢复本地配置？")
        }
    }

    var message: String {
        switch kind {
        case .push:
            return destination + L("将把当前本地便携配置加密后上传，覆盖远端已有备份。\n\n不会修改本地配置。上传失败时远端备份可能保持原样或只写入了一部分，状态区会显示最近结果。")
        case .restoreRemote:
            return destination + L("将下载并解密上面的远端备份，用它覆盖当前本地便携配置（主机、分组、代理、规则、策略、剧本等），并移除备份中不存在的便携配置文件。\n\n恢复前 daemon 会自动创建 pre-cloud-restore 快照，可用它撤销这次恢复。SSH 私钥、known_hosts 与终端录制不在备份范围内，不受影响。")
        case .restoreDownload(let download):
            return L("将用已下载并验证的备份副本（\(download.id)，\(download.fileCount) 个文件）覆盖当前本地便携配置，并移除备份中不存在的便携配置文件。\n\n恢复前 daemon 会自动创建 pre-cloud-restore 快照，可用它撤销这次恢复。SSH 私钥、known_hosts 与终端录制不在备份范围内，不受影响。")
        }
    }

    var confirmTitle: String {
        switch kind {
        case .push: return L("上传备份")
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
        case restoring
    }

    @ObservationIgnored private var service: (any WebDavService)?
    private(set) var revision: UUID?
    private(set) var capabilities: Set<String> = []
    @ObservationIgnored private(set) var epoch = UUID()

    @ObservationIgnored var onConfigChanged: (@MainActor () -> Void)?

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

    // MARK: Binding

    func bind(_ service: (any WebDavService)?, revision: UUID?, capabilities: Set<String>,
              requiresExpectedTarget: Bool = false) {
        self.requiresExpectedTarget = requiresExpectedTarget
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
        guard config == nil, !loading else { return }
        await loadConfig(force: false)
    }

    func loadConfig(force: Bool = true) async {
        guard supportsWebDAV, let service, !loading else { return }
        let current = epoch
        loading = true
        defer { if current == epoch { loading = false } }
        do {
            let view = try await service.config()
            guard current == epoch else { return }
            config = view
            status = view.status
            loadError = nil
            if !formDirty { applyToDraft(view) }
        } catch {
            guard current == epoch else { return }
            loadError = P3RequestFailure.classify(error).message(context: L("读取 WebDAV 配置"))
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
            config = saved
            status = saved.status
            applyToDraft(saved)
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
        guard busy == nil else { return L("请等待当前 WebDAV 操作完成。") }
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
    }

    @discardableResult
    func confirmPending(id: UUID? = nil, presentedWorkspace: Workspace? = nil) async -> Bool {
        guard busy == nil else { return false }
        guard let plan = pendingConfirmation, id == nil || id == plan.id else { return false }
        pendingConfirmation = nil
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
            actionError = failure.isUnknown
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

    // MARK: Helpers

    private func begin(_ action: Busy) -> UUID? {
        guard busy == nil else { return nil }
        busy = action
        return epoch
    }

    private func finish(_ started: UUID, _ action: Busy) {
        guard started == epoch else { return }
        if busy == action { busy = nil }
    }
}
