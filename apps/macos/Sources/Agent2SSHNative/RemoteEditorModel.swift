import AppKit
import Foundation
import Observation

enum RemoteSavePhase: String, Equatable, Sendable {
    case idle, saving, conflict, unconfirmed, failed
}

enum RemoteEditorOpenFailure: String, Equatable, Sendable {
    case capabilityMissing, routeInvalid, tooLarge, binary, nonUTF8
    case specialFile, missing, noPermission, disconnected, failed
}

enum RemoteNoticeTone: Equatable, Sendable {
    case neutral, info, warning, error
}

/// One remote file draft. Bound for its whole lifetime to the frozen target
/// (host alias + expected route + daemon revision + resolved absolute path).
/// A draft never retargets when the user switches pane, tab, directory or host.
@MainActor
@Observable
final class RemoteDraftModel: Identifiable {
    let id = UUID()
    let target: RemoteEditorTarget

    var host: String { target.host }
    var path: String { target.path }
    var name: String { target.name }
    var paneID: UUID { target.paneID }
    var originTitle: String { target.originTitle }
    var revision: UUID { target.revision }

    // MARK: Content & baseline

    private(set) var loading = false
    private(set) var loaded = false
    private(set) var openFailure: RemoteEditorOpenFailure?
    var text = ""
    private(set) var baselineText = ""
    private(set) var encoding = RemoteTextEncoding(hasBOM: false, newline: "\n")
    private(set) var baselineSHA256 = ""
    private(set) var baselineSize: UInt64 = 0
    private(set) var baselineModifiedUnix: UInt64?
    /// Monotonic counter bumped only on whole-document replacement (initial
    /// load / confirmed reload). The text view uses it to replace `.string`
    /// and reset undo, rather than treating it as a keystroke echo.
    private(set) var documentRevision: UInt64 = 0

    // MARK: Save / reload / conflict state

    private(set) var savePhase: RemoteSavePhase = .idle {
        didSet { onStateChange() }
    }
    private(set) var isDirty = false {
        didSet { onStateChange() }
    }
    private(set) var currentByteCount: Int = 0
    private(set) var checkingRead = false
    private(set) var lastSavedAt: Date?
    private(set) var remoteMissing = false
    private(set) var statusMessage: String?
    private(set) var statusDetail: String?
    private(set) var statusTone: RemoteNoticeTone = .neutral

    // MARK: Prompts & diff

    var closeConfirmationPending = false
    private(set) var closeConfirmationMessage = ""
    var reloadConfirmationPending = false
    var diffPresented = false
    private(set) var diffLoading = false
    private(set) var diffError: String?
    private(set) var diffSummary: RemoteDiffSummary?
    private(set) var diffRemoteEncoding: RemoteTextEncoding?
    private(set) var diffRemotePage: RemoteEditorReadPage?
    private(set) var diffRemoteText: String?

    var canUndo = false
    var canRedo = false

    @ObservationIgnored var selectedRange = NSRange(location: 0, length: 0)
    @ObservationIgnored weak var textView: NSTextView?

    @ObservationIgnored private let transport: any RemoteEditorTransport
    @ObservationIgnored private let onClose: (UUID) -> Void
    @ObservationIgnored private let originAlive: @MainActor () -> Bool
    @ObservationIgnored private let onStateChange: @MainActor () -> Void
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var diffTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration = UUID()
    @ObservationIgnored private var saveGeneration = UUID()
    @ObservationIgnored private var checkGeneration = UUID()
    @ObservationIgnored private var diffGeneration = UUID()
    @ObservationIgnored private var unconfirmedText: String?
    @ObservationIgnored private var unconfirmedSHA256: String?
    @ObservationIgnored private var unconfirmedBytes: Data?
    @ObservationIgnored private var unconfirmedEncoding: RemoteTextEncoding?
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var closeAfterSave = false

    init(target: RemoteEditorTarget, transport: any RemoteEditorTransport,
         originAlive: @escaping @MainActor () -> Bool,
         onClose: @escaping (UUID) -> Void,
         onStateChange: @escaping @MainActor () -> Void = {}) {
        self.target = target
        self.transport = transport
        self.originAlive = originAlive
        self.onClose = onClose
        self.onStateChange = onStateChange
    }

    // MARK: Derived state

    var isSaving: Bool { savePhase == .saving }
    var isTextEditable: Bool { loaded && !diffPresented }
    var sourcePaneAlive: Bool { originAlive() }
    var instanceCurrent: Bool { transport.isInstanceCurrent(target.revision) }
    var routeCurrent: Bool { transport.isRouteCurrent(target.route) }

    var canSave: Bool {
        loaded && isDirty && !isSaving && !checkingRead
            && savePhase != .unconfirmed && !closed
            && currentByteCount <= RemoteEditorLimits.maxBytes
            && transport.hasBoundRouteCapability() && instanceCurrent && routeCurrent
    }

    /// ⌘S / Save button action. In `unconfirmed` it performs a read-only check
    /// and never sends a write; in any other state it requests a normal save.
    func performPrimaryAction() {
        if savePhase == .unconfirmed { reconcileReadOnly() }
        else { requestSave() }
    }

    var primaryActionTitle: String {
        savePhase == .unconfirmed ? L("只读核对") : L("保存")
    }

    var primaryActionEnabled: Bool {
        if savePhase == .unconfirmed { return loaded && !isSaving && !checkingRead }
        return canSave
    }

    var limitExceededForDraft: Bool {
        loaded && currentByteCount > RemoteEditorLimits.maxBytes
    }

    var statusLabel: String {
        if loading { return L("正在读取…") }
        if !loaded { return L("不可编辑") }
        switch savePhase {
        case .saving: return L("保存中…")
        case .conflict: return L("保存冲突")
        case .unconfirmed: return L("结果待确认")
        case .failed: return L("保存失败")
        case .idle:
            if isDirty { return L("有未保存修改") }
            return lastSavedAt == nil ? L("未修改") : L("已保存")
        }
    }

    var lineEndingLabel: String { encoding.newline == "\r\n" ? "CRLF" : "LF" }

    // MARK: Open / load / reload

    func startLoad() {
        load(allowReplaceText: false)
    }

    private func load(allowReplaceText: Bool) {
        guard !closed else { return }
        loadTask?.cancel()
        let gen = UUID()
        loadGeneration = gen
        loading = true
        openFailure = nil
        if !loaded { text = "" }

        guard transport.hasBoundRouteCapability() else {
            loading = false
            openFailure = .capabilityMissing
            statusMessage = L("当前 daemon 未声明 sftp.content.bound_route，无法安全绑定远程编辑与保存。已明确降级为只读预览和下载，未发送任何读写请求。")
            statusTone = .warning
            onStateChange()
            return
        }
        guard transport.isInstanceCurrent(target.revision) else {
            loading = false
            openFailure = .disconnected
            statusMessage = L("daemon 实例已变化，未读取文件。请重新打开编辑器。")
            statusTone = .error
            onStateChange()
            return
        }

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let page = try await self.transport.readFile(self.target)
                guard !self.closed, self.loadGeneration == gen else { return }
                self.applyReadPage(page, allowReplaceText: allowReplaceText)
            } catch {
                guard !self.closed, self.loadGeneration == gen, !Task.isCancelled else { return }
                self.loading = false
                if self.loaded, allowReplaceText {
                    self.statusMessage = L("重新加载失败，原草稿已保留。")
                    self.statusDetail = error.localizedDescription
                    self.statusTone = .error
                } else {
                    self.openFailure = Self.classifyOpenFailure(error)
                    self.statusMessage = self.openFailureHeadline(self.openFailure!)
                    self.statusDetail = error.localizedDescription
                    self.statusTone = .error
                }
            }
            onStateChange()
        }
    }

    func retryLoad() {
        guard !loading, !closed else { return }
        load(allowReplaceText: false)
    }

    private func applyReadPage(_ page: RemoteEditorReadPage, allowReplaceText: Bool) {
        guard page.isComplete else {
            loading = false
            if page.truncated || page.bytes.count > RemoteEditorLimits.maxBytes
                || (page.reportedSize.map { $0 > UInt64(RemoteEditorLimits.maxBytes) } ?? false) {
                openFailure = .tooLarge
                statusMessage = L("文件超过 5 MiB 编辑上限（SFTP 内容上限），无法读取完整字节。为避免覆盖未加载部分，禁止覆盖保存；可下载后本地处理。")
            } else {
                openFailure = .failed
                statusMessage = L("读取不完整或文件大小在读取期间变化，未建立版本基线。请重试，未写入任何内容。")
            }
            statusTone = .warning
            onStateChange()
            return
        }
        switch RemoteTextEncoding.decode(page.bytes) {
        case .success(let pair):
            let (decoded, decodedEncoding) = pair
            loading = false
            loaded = true
            openFailure = nil
            text = decoded
            selectedRange = NSRange(location: 0, length: 0)
            documentRevision &+= 1
            baselineText = decoded
            encoding = decodedEncoding
            baselineSHA256 = page.sha256
            baselineSize = UInt64(page.bytes.count)
            baselineModifiedUnix = page.modifiedUnix
            currentByteCount = page.bytes.count
            isDirty = false
            savePhase = .idle
            remoteMissing = false
            closeConfirmationPending = false
            reloadConfirmationPending = false
            statusMessage = L("已加载完整原始字节并建立 SHA-256 版本基线")
            statusDetail = nil
            statusTone = .neutral
        case .failure(let failure):
            loading = false
            if !loaded {
                switch failure {
                case .binary: openFailure = .binary
                case .nonUTF8: openFailure = .nonUTF8
                case .tooLarge: openFailure = .tooLarge
                }
                statusMessage = openFailureHeadline(openFailure!)
                statusDetail = nil
                statusTone = .warning
            } else {
                statusMessage = L("远端当前内容不是可编辑的 UTF-8 纯文本，原草稿已保留，未做任何写入。")
                statusTone = .error
            }
        }
        onStateChange()
    }

    static func classifyOpenFailure(_ error: any Error) -> RemoteEditorOpenFailure {
        guard let daemon = error as? DaemonError else { return .failed }
        if daemon.code == "route_changed" { return .routeInvalid }
        if daemon.code == "sftp_not_found" || daemon.status == 404 {
            return daemon.message.lowercased().contains("regular") ? .specialFile : .missing
        }
        let lower = daemon.message.lowercased()
        if lower.contains("not a regular remote file") { return .specialFile }
        if daemon.code == "sftp_permission_denied" || lower.contains("permission denied") {
            return .noPermission
        }
        if daemon.status == 403 { return .noPermission }
        if daemon.kind == .resultUnknown || daemon.code == "sftp_connection_lost" { return .disconnected }
        return .failed
    }

    private func openFailureHeadline(_ failure: RemoteEditorOpenFailure) -> String {
        switch failure {
        case .capabilityMissing:
            return L("当前 daemon 不支持路由绑定的远程编辑保存（缺少 sftp.content.bound_route）。已降级保留只读预览和下载。")
        case .routeInvalid:
            return L("主机连接路由与打开时冻结的路由不一致，已拒绝读取或写入。请按当前主机配置重新打开文件。")
        case .tooLarge:
            return L("文件超过 5 MiB 编辑上限，不能覆盖保存。可使用下载或只读信息核对。")
        case .binary:
            return L("文件包含 NUL 字节（二进制文件），不支持文本编辑，未展示或写入任何内容。")
        case .nonUTF8:
            return L("文件不是有效的 UTF-8 文本，本编辑器不做编码猜测，不能覆盖保存。")
        case .specialFile:
            return L("目标不是普通文件（符号链接或特殊文件），不支持编辑保存。")
        case .missing:
            return L("文件不存在（可能已被删除或移动），未创建新文件。")
        case .noPermission:
            return L("没有读取该文件的权限（或审批被拒绝），未加载内容。")
        case .disconnected:
            return L("终端连接已断开或网络不可达，未能读取文件。")
        case .failed:
            return L("读取失败，未建立可覆盖的版本基线。")
        }
    }

    // MARK: Editing

    func updateText(_ newText: String) {
        guard loaded, !closed else { return }
        if closeConfirmationPending { closeConfirmationPending = false }
        text = newText
        currentByteCount = Data(newText.utf8).count + (encoding.hasBOM ? 3 : 0)
        closeAfterSave = false
        isDirty = !newText.utf8.elementsEqual(baselineText.utf8)
        refreshUndoState()
    }

    func refreshUndoState() {
        canUndo = textView?.undoManager?.canUndo ?? false
        canRedo = textView?.undoManager?.canRedo ?? false
    }

    func undo() {
        textView?.undoManager?.undo()
        if let current = textView?.string { updateText(current) }
        refreshUndoState()
    }

    func redo() {
        textView?.undoManager?.redo()
        if let current = textView?.string { updateText(current) }
        refreshUndoState()
    }

    func focusText() {
        if let view = textView, let window = view.window {
            window.makeFirstResponder(view)
        }
    }

    // MARK: Save

    func requestSave() {
        guard loaded, !closed, !isSaving else { return }
        if savePhase == .unconfirmed { reconcileReadOnly(); return }
        guard isDirty else { return }

        // Explicit guards before touching the transport. The daemon still
        // validates expected_route twice and runs full preflight on its side.
        guard transport.hasBoundRouteCapability() else {
            failWithoutSending(L("当前 daemon 不支持路由绑定保存，未发送写入。草稿已保留。"))
            return
        }
        guard instanceCurrent else {
            failWithoutSending(L("daemon 实例已变化，未发送写入。草稿已完整保留。"))
            return
        }
        guard routeCurrent else {
            failWithoutSending(L("主机连接路由已变化，未发送写入。草稿已完整保留。"))
            return
        }
        let bytes = encoding.encode(text)
        if bytes.count > RemoteEditorLimits.maxBytes {
            failWithoutSending(L("草稿超过 5 MiB 编辑上限，未发送写入。草稿已保留，可精简后重试或下载。"))
            return
        }
        if bytes.contains(0) {
            failWithoutSending(L("草稿包含 NUL 字节，不是纯文本，未发送写入。草稿已保留。"))
            return
        }

        let expected = baselineSHA256
        let digest = RemoteTextEncoding.sha256Hex(bytes)
        let textSnapshot = text
        let capturedEncoding = encoding
        let gen = UUID()
        saveGeneration = gen
        savePhase = .saving
        statusMessage = L("正在写入并校验…")
        statusDetail = nil
        statusTone = .info
        closeConfirmationPending = false

        writeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let outcome = try await self.transport.writeFile(
                    self.target, bytes: bytes, expectedSHA256: expected)
                guard !self.closed, self.saveGeneration == gen else { return }
                guard outcome.matches(expectedBytes: bytes, expectedSHA256: digest) else {
                    self.closeAfterSave = false
                    self.enterUnconfirmed(
                        textSnapshot: textSnapshot, bytes: bytes, encoding: capturedEncoding,
                        sha256: digest,
                        detail: outcome.verificationError ?? L("服务端返回的 verified / sha256 / replaced 未通过一致性校验。"))
                    return
                }
                // Prompt contract: verified=true is not enough by itself —
                // re-read the full remote file and compare digests.
                do {
                    let back = try await self.transport.readFile(self.target)
                    guard self.saveGeneration == gen, !self.closed else { return }
                    guard back.isComplete, back.sha256 == digest else {
                        self.closeAfterSave = false
                        self.savePhase = .conflict
                        self.statusMessage = L("保存后重读发现远端内容与本次写入不一致（可能被并发修改）。草稿已保留。")
                        self.statusDetail = L("本次写入 SHA-256：\(digest)；重读 SHA-256：\(back.sha256)")
                        self.statusTone = .warning
                        return
                    }
                    self.baselineText = textSnapshot
                    self.baselineSHA256 = digest
                    self.baselineSize = UInt64(bytes.count)
                    self.baselineModifiedUnix = back.modifiedUnix
                    self.encoding = capturedEncoding
                    // Preserve any keystrokes typed while the save was in flight.
                    self.isDirty = !self.text.utf8.elementsEqual(textSnapshot.utf8)
                    self.savePhase = .idle
                    self.remoteMissing = false
                    self.unconfirmedText = nil
                    self.unconfirmedSHA256 = nil
                    self.unconfirmedBytes = nil
                    self.unconfirmedEncoding = nil
                    self.lastSavedAt = Date()
                    self.statusMessage = self.isDirty
                        ? L("上次提交已写入并核对一致；保存期间的新修改尚未保存")
                        : L("已保存并核对一致")
                    self.statusDetail = nil
                    self.statusTone = .info
                    if !self.isDirty {
                        self.closeConfirmationPending = false
                        if self.closeAfterSave {
                            self.closeAfterSave = false
                            self.closeImmediately()
                            return
                        }
                    }
                    self.closeAfterSave = false
                    self.refreshUndoState()
                    self.onStateChange()
                } catch {
                    guard self.saveGeneration == gen, !self.closed else { return }
                    self.closeAfterSave = false
                    self.enterUnconfirmed(
                        textSnapshot: textSnapshot, bytes: bytes, encoding: capturedEncoding,
                        sha256: digest,
                        detail: L("服务端返回 verified=true，但重读核对失败：\(error.localizedDescription)"))
                }
            } catch {
                guard self.saveGeneration == gen, !self.closed else { return }
                self.closeAfterSave = false
                let kind = RemoteEditorErrorClassifier.classifyWriteError(error, cancelled: Task.isCancelled)
                switch kind {
                case .conflict(let detail):
                    self.savePhase = .conflict
                    self.statusMessage = L("远端文件已被其他修改改变，本次未覆盖。草稿已保留。")
                    self.statusDetail = detail
                    self.statusTone = .warning
                    self.unconfirmedText = nil
                case .missing(let detail):
                    self.savePhase = .conflict
                    self.remoteMissing = true
                    self.statusMessage = L("远端原文件已消失，未自动新建。草稿已保留。")
                    self.statusDetail = detail
                    self.statusTone = .error
                    self.unconfirmedText = nil
                case .refused(let detail):
                    self.savePhase = .failed
                    self.statusMessage = self.refusalHeadline(error as? DaemonError)
                    self.statusDetail = detail
                    self.statusTone = .error
                    self.unconfirmedText = nil
                case .unconfirmed(let detail):
                    self.enterUnconfirmed(textSnapshot: textSnapshot, bytes: bytes,
                                          encoding: capturedEncoding, sha256: digest, detail: detail)
                }
            }
            self.onStateChange()
        }
    }

    private func failWithoutSending(_ message: String) {
        closeAfterSave = false
        savePhase = .failed
        statusMessage = message
        statusDetail = nil
        statusTone = .error
        onStateChange()
    }

    private func refusalHeadline(_ error: DaemonError?) -> String {
        if error?.code == "route_changed" {
            return L("主机路由已变化，远端未写入任何内容。请核对当前主机配置。")
        }
        if error?.code == "sftp_permission_denied" { return L("没有写入权限，保存被拒绝。草稿已保留。") }
        switch error?.status {
        case 403: return L("审批被拒绝或目标超出授权范围，未写入。草稿已保留。")
        case 423: return L("执行门禁已暂停，未写入。草稿已保留。")
        case 408: return L("审批超时，未写入。草稿已保留。")
        case 429: return L("触发执行限额，本次未写入。草稿已保留。")
        default: return L("保存请求被拒绝，未写入。草稿已保留。")
        }
    }

    private func enterUnconfirmed(textSnapshot: String, bytes: Data, encoding: RemoteTextEncoding,
                                  sha256: String, detail: String) {
        savePhase = .unconfirmed
        unconfirmedText = textSnapshot
        unconfirmedSHA256 = sha256
        unconfirmedBytes = bytes
        unconfirmedEncoding = encoding
        statusMessage = L("保存结果待确认。不会自动重发写入；请先只读核对。")
        statusDetail = detail
        statusTone = .warning
    }

    // MARK: Read-only reconcile / keep draft / reload

    func reconcileReadOnly() {
        guard loaded, !closed, !isSaving, !checkingRead else { return }
        let gen = UUID()
        checkGeneration = gen
        checkingRead = true
        statusTone = .info
        statusMessage = L("正在只读核对远端内容（不写文件）…")
        let attemptedSHA = unconfirmedSHA256
        let attemptedText = unconfirmedText
        let attemptedBytes = unconfirmedBytes
        let attemptedEncoding = unconfirmedEncoding

        checkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.checkGeneration == gen { self.checkingRead = false }
            }
            do {
                let page = try await self.transport.readFile(self.target)
                guard !self.closed, self.checkGeneration == gen else { return }
                self.checkingRead = false
                guard page.isComplete else {
                    self.statusMessage = L("远端当前无法完整读取（文件可能超过上限或被替换），草稿已保留，未重发写入。")
                    self.statusTone = .warning
                    self.onStateChange()
                    return
                }
                if let attemptedSHA, page.sha256.caseInsensitiveCompare(attemptedSHA) == .orderedSame,
                   let attemptedText, let attemptedEncoding {
                    self.baselineText = attemptedText
                    self.baselineSHA256 = attemptedSHA
                    self.encoding = attemptedEncoding
                    self.baselineSize = UInt64(attemptedBytes?.count ?? 0)
                    self.baselineModifiedUnix = page.modifiedUnix
                    self.isDirty = !self.text.utf8.elementsEqual(attemptedText.utf8)
                    self.savePhase = .idle
                    self.unconfirmedText = nil
                    self.unconfirmedSHA256 = nil
                    self.unconfirmedBytes = nil
                    self.unconfirmedEncoding = nil
                    self.lastSavedAt = Date()
                    self.statusMessage = self.isDirty
                        ? L("只读核对确认：上次写入已落盘；之后的新修改尚未保存")
                        : L("只读核对确认：上次写入已落盘，草稿与远端一致")
                    self.statusDetail = nil
                    self.statusTone = .info
                } else {
                    self.statusMessage = page.sha256 == self.baselineSHA256
                        ? L("只读核对：远端目前仍是原基线内容（上次写入未体现），草稿已保留。可继续重读核对、重新加载或保留草稿继续编辑。")
                        : L("只读核对：远端当前是另一份内容，既非原基线也非本次提交。草稿已保留，未重发写入。")
                    self.statusDetail = L("当前远端 SHA-256：\(page.sha256)")
                    self.statusTone = .warning
                }
            } catch {
                guard !self.closed, self.checkGeneration == gen else { return }
                self.checkingRead = false
                self.statusMessage = L("只读核对失败（连接不可用），保持结果待确认，未重发写入。草稿已保留。")
                self.statusDetail = error.localizedDescription
                self.statusTone = .warning
            }
            self.onStateChange()
        }
    }

    /// Dismisses conflict/unconfirmed notice while keeping the exact draft text
    /// and the original baseline (so a later manual save still checks CAS).
    func keepDraft() {
        guard loaded else { return }
        checkGeneration = UUID()
        checkingRead = false
        checkTask?.cancel()
        savePhase = .idle
        diffPresented = false
        closeConfirmationPending = false
        statusMessage = L("草稿已保留。下一次保存仍以原版本基线做冲突检查。")
        statusDetail = nil
        statusTone = .neutral
        onStateChange()
    }

    func requestReload() {
        guard !isSaving, !loading, !closed else { return }
        if loaded && (isDirty || savePhase != .idle || closeConfirmationPending) {
            reloadConfirmationPending = true
            closeConfirmationPending = false
            return
        }
        confirmReload()
    }

    func confirmReload() {
        guard !isSaving, !closed else { return }
        checkGeneration = UUID()
        checkingRead = false
        checkTask?.cancel()
        reloadConfirmationPending = false
        closeConfirmationPending = false
        // Cancel pending read/diff tasks; never touch baseline until a complete
        // fresh read succeeds.
        diffTask?.cancel()
        diffPresented = false
        load(allowReplaceText: true)
    }

    func cancelReload() {
        reloadConfirmationPending = false
    }

    /// Explicit "save then close": closes only when the write and read-back
    /// succeed and no newer keystrokes arrived while saving.
    func saveAndClose() {
        guard canSave else { return }
        closeConfirmationPending = false
        closeAfterSave = true
        requestSave()
    }

    /// One Esc entry point shared by text view keyDown and SwiftUI shortcut.
    /// Never stacks confirmations and never closes a second thing at once.
    func handleEscape() {
        if closeConfirmationPending {
            cancelClose()
        } else if reloadConfirmationPending {
            cancelReload()
        } else if diffPresented {
            dismissDiff()
        } else {
            _ = requestClose()
        }
        onStateChange()
    }

    // MARK: Diff & merge onto current remote

    func showDiff() {
        guard loaded, !isSaving, !closed else { return }
        diffTask?.cancel()
        let gen = UUID()
        diffGeneration = gen
        diffPresented = true
        diffLoading = true
        diffError = nil

        diffTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let page = try await self.transport.readFile(self.target)
                guard !self.closed, self.diffGeneration == gen else { return }
                self.diffLoading = false
                guard page.isComplete else {
                    self.diffError = L("远端当前文件无法完整读取（可能超过 5 MiB 或读取期间变化），无法显示文本差异。草稿未受影响。")
                    self.onStateChange()
                    return
                }
                switch RemoteTextEncoding.decode(page.bytes) {
                case .success(let pair):
                    self.diffRemoteText = pair.0
                    self.diffRemoteEncoding = pair.1
                    self.diffRemotePage = page
                    self.diffSummary = RemoteLineDiff.compute(remote: pair.0, draft: self.text)
                case .failure:
                    self.diffError = L("远端当前内容已是二进制、非 UTF-8 或超限，无法逐行文本对比。可下载核对或重新加载。")
                }
            } catch {
                guard !self.closed, self.diffGeneration == gen else { return }
                self.diffLoading = false
                self.diffError = error.localizedDescription
            }
            self.onStateChange()
        }
    }

    /// Explicit action inside the diff view: rebase the optimistic-concurrency
    /// token onto the just-read remote content while keeping local draft text.
    /// Never writes by itself; the next save still needs an explicit ⌘S and is
    /// still protected by expected_sha256 against any further remote change.
    func adoptRemoteBaselineKeepingDraft() {
        guard let remoteText = diffRemoteText, let page = diffRemotePage,
              let enc = diffRemoteEncoding, !isSaving, loaded else { return }
        checkGeneration = UUID()
        checkingRead = false
        checkTask?.cancel()
        baselineText = remoteText
        baselineSHA256 = page.sha256
        baselineSize = UInt64(page.bytes.count)
        baselineModifiedUnix = page.modifiedUnix
        encoding = enc
        isDirty = !text.utf8.elementsEqual(remoteText.utf8)
        savePhase = .idle
        remoteMissing = false
        diffPresented = false
        unconfirmedText = nil
        unconfirmedSHA256 = nil
        unconfirmedBytes = nil
        unconfirmedEncoding = nil
        statusMessage = L("已采用刚读取的远端版本为新基线，本地草稿原样保留。需要保存时请手动确认 ⌘S。")
        statusDetail = nil
        statusTone = .info
        onStateChange()
    }

    func dismissDiff() {
        diffGeneration = UUID()
        diffTask?.cancel()
        diffPresented = false
    }

    // MARK: Close

    @discardableResult
    func requestClose() -> Bool {
        if closed { return true }
        if closeConfirmationPending { return false }
        if !isDirty && !isSaving {
            closeImmediately()
            return true
        }
        closeConfirmationMessage = isSaving
            ? L("正在保存到远端。立即关闭草稿不会撤回已发出的写入，远端可能稍后完成写入。确定放弃草稿并关闭？")
            : L("当前草稿有未保存的修改，关闭后将丢失。确定放弃草稿并关闭？")
        closeConfirmationPending = true
        reloadConfirmationPending = false
        return false
    }

    func cancelClose() {
        closeConfirmationPending = false
    }

    func confirmDiscardAndClose() {
        closeImmediately()
    }

    private func closeImmediately() {
        closed = true
        cancelTasks()
        closeConfirmationPending = false
        onClose(id)
        onStateChange()
    }

    func cancelTasksOnShutdown() {
        closed = true
        cancelTasks()
        closeConfirmationPending = false
    }

    private func cancelTasks() {
        loadGeneration = UUID()
        saveGeneration = UUID()
        checkGeneration = UUID()
        diffGeneration = UUID()
        loadTask?.cancel()
        writeTask?.cancel()
        checkTask?.cancel()
        diffTask?.cancel()
        loadTask = nil
        writeTask = nil
        checkTask = nil
        diffTask = nil
    }

    // MARK: Test synchronization seams

    func waitForLoadForTest() async {
        await loadTask?.value
    }

    func waitForWriteForTest() async {
        await writeTask?.value
    }

    func waitForCheckForTest() async {
        await checkTask?.value
    }

    func waitForDiffForTest() async {
        await diffTask?.value
    }
}

extension Notification.Name {
    static let remoteEditorDraftsChanged = Notification.Name("agent2ssh.remoteEditorDraftsChanged")
}

/// Workspace-owned registry of remote editor drafts. Lives outside any view's
/// `@State`, so hiding the main window, collapsing the file panel, switching
/// tabs/panes and even closing a source pane never lose an in-memory draft.
@MainActor
@Observable
final class RemoteEditorStore {
    private(set) var drafts: [UUID: RemoteDraftModel] = [:]
    @ObservationIgnored private var order: [UUID] = []
    var activeDraftID: UUID?
    private(set) var isShuttingDown = false

    @ObservationIgnored private weak var workspace: Workspace?
    @ObservationIgnored private let transportFactory: (@MainActor () -> any RemoteEditorTransport)?
    @ObservationIgnored private let layoutSetter: @MainActor (LayoutRegion, Bool) -> Void

    init(transportFactory: (@MainActor () -> any RemoteEditorTransport)? = nil,
         layoutSetter: (@MainActor (LayoutRegion, Bool) -> Void)? = nil) {
        self.transportFactory = transportFactory
        self.layoutSetter = layoutSetter ?? { LayoutPreferences.shared.set($0, shown: $1) }
    }

    /// Test seam on Workspace's own `remoteEditors` so `TerminalClosePrompt.summarize`
    /// exercises the real store wiring with fake transports.
    func registerForTest(target: RemoteEditorTarget, transport: any RemoteEditorTransport,
                         originAlive: @escaping @MainActor () -> Bool = { true }) -> RemoteDraftModel {
        register(target: target, transport: transport, originAlive: originAlive)
    }

    var activeDraft: RemoteDraftModel? {
        activeDraftID.flatMap { drafts[$0] }
    }

    /// A draft can outlive its drawer, its source tab and the daemon connection.
    /// Use the same visibility rule for rendering and for the window's ⌘W route.
    func visibleDraft(in layout: LayoutPreferences) -> RemoteDraftModel? {
        guard let workspace, workspace.tabs.displayed, let draft = activeDraft else { return nil }
        if workspace.tabs.currentTab == nil { return draft }
        return workspace.supportsTerminalFiles && layout.visible(.files) ? draft : nil
    }

    /// Dirty drafts not currently in flight; `savingDraftCount` holds the in-flight
    /// ones so close/quit messaging never counts the same draft twice.
    var dirtyDraftCount: Int { drafts.values.filter { $0.isDirty && !$0.isSaving }.count }
    var savingDraftCount: Int { drafts.values.filter(\.isSaving).count }
    var unconfirmedDraftCount: Int { drafts.values.filter { $0.savePhase == .unconfirmed }.count }

    func attach(_ workspace: Workspace) {
        self.workspace = workspace
    }

    /// Whether the "编辑" entry can open a real remote editor for this row.
    /// Without the bound-route capability it returns false so callers can still
    /// show an explicit downgrade reason (or open the model to display it).
    func supportsBoundEditing(_ workspace: Workspace) -> Bool {
        workspace.supportsShared("sftp.content") && workspace.supportsShared("sftp.content.bound_route")
    }

    @discardableResult
    func openEditor(session: TerminalSession, directory: String, entry: FileEntry) -> RemoteDraftModel? {
        guard !isShuttingDown, entry.kind == .regular, let workspace else { return nil }
        let path = FilePath.join(directory, entry.name)
        guard path.hasPrefix("/"), FilePath.shellQuoted(path) != nil else { return nil }
        // Re-clicking Edit on the same pane's same file focuses the existing draft.
        // A different pane editing the same path gets its own draft (CAS decides).
        if let existing = drafts.values.first(where: {
            $0.paneID == session.id && $0.path == path && $0.revision == workspace.hostRevision
        }) {
            activeDraftID = existing.id
            reveal(draftID: existing.id)
            return existing
        }
        guard let revision = workspace.hostRevision,
              let route = workspace.sharedHostRoute(session.host) else { return nil }
        let target = RemoteEditorTarget(
            paneID: session.id, attachmentID: session.files.sessionID,
            originTitle: session.title, host: session.host, path: path,
            name: entry.name, revision: revision, route: route)
        let transport = transportFactory?() ?? WorkspaceRemoteEditorTransport(workspace: workspace)
        let paneID = target.paneID
        let attachmentID = target.attachmentID
        return register(target: target, transport: transport, originAlive: { [weak workspace] in
            guard let workspace,
                  let session = workspace.tabs.sessions.first(where: { $0.id == paneID }),
                  workspace.tabs.containing(session) != nil else { return false }
            if let attachmentID, session.files.sessionID != attachmentID { return false }
            return !session.isClosed
        })
    }

    /// Direct entry used by tests that do not require a live TerminalSession.
    @discardableResult
    func openDraft(target: RemoteEditorTarget,
                   originAlive: @escaping @MainActor () -> Bool = { true }) -> RemoteDraftModel {
        guard let transport = transportFactory?() else {
            preconditionFailure("openDraft(target:) requires transportFactory or a live workspace")
        }
        return register(target: target, transport: transport, originAlive: originAlive)
    }

    private func register(target: RemoteEditorTarget, transport: any RemoteEditorTransport,
                          originAlive: @escaping @MainActor () -> Bool) -> RemoteDraftModel {
        let model = RemoteDraftModel(
            target: target, transport: transport, originAlive: originAlive,
            onClose: { [weak self] closedID in self?.removeDraft(closedID) },
            onStateChange: { [weak self] in self?.notifyChanged() })
        drafts[model.id] = model
        order.append(model.id)
        activeDraftID = model.id
        model.startLoad()
        notifyChanged()
        return model
    }

    private func removeDraft(_ id: UUID) {
        guard drafts.removeValue(forKey: id) != nil else { return }
        order.removeAll { $0 == id }
        if activeDraftID == id {
            activeDraftID = order.last
        }
        notifyChanged()
    }

    func closeActiveFromShortcut(in layout: LayoutPreferences = .shared) -> Bool {
        guard let active = visibleDraft(in: layout) else { return false }
        // The confirmation bar lives in the text view, outside the diff.
        if active.diffPresented { active.dismissDiff() }
        _ = active.requestClose()
        return true
    }

    /// Recovery locating entry point for F83 (menu bar / palette / quit help)
    /// and tests: navigates back to terminal page, opens the file drawer and
    /// selects this draft without writing or discarding anything.
    func reveal(draftID: UUID) {
        guard let workspace, drafts[draftID] != nil else { return }
        activeDraftID = draftID
        layoutSetter(.files, true)
        workspace.tabs.displayed = true
        workspace.mainPageRequest = .terminal
        if let session = workspace.tabs.sessions.first(where: { $0.id == drafts[draftID]?.paneID }),
           workspace.tabs.containing(session) != nil, !session.isClosed {
            workspace.selectTerminal(session)
        }
        activeDraft?.focusText()
    }

    func revealActive() {
        if let activeDraftID { reveal(draftID: activeDraftID) }
    }

    func shutdown() {
        isShuttingDown = true
        for model in drafts.values { model.cancelTasksOnShutdown() }
        activeDraftID = nil
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: .remoteEditorDraftsChanged, object: self)
    }
}
