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

/// One file draft. Bound for its whole lifetime to a local URL or to a remote
/// host alias, expected route, daemon revision and resolved absolute path.
/// A draft never retargets when the user switches pane, tab, directory or host.
@MainActor
@Observable
final class RemoteDraftModel: Identifiable {
    let id: UUID
    let openedFromRecovery: Bool
    enum Source {
        case restored(FileDraftRecord)
        case local(LocalEditorTarget)
        case remote(RemoteEditorTarget, any RemoteEditorTransport)
    }

    private var source: Source

    var restoredRecord: FileDraftRecord? {
        if case .restored(let record) = source { return record }
        return nil
    }

    private(set) var recoveryNotice: String?
    private(set) var recoveryChecking = false
    private(set) var recoveryIssue: String?
    @ObservationIgnored private var recovery: FileDraftRecovery?
    @ObservationIgnored private var checkpointGeneration = UUID()
    @ObservationIgnored private var recoveryWritten = false
    @ObservationIgnored private var recoveryAttempt: String?

    var needsRecoveryDecision: Bool { isDirty || recoveryAttempt != nil || restoredRecord != nil }
    var canKeepForLater: Bool { recovery != nil && needsRecoveryDecision }


    var localTarget: LocalEditorTarget? {
        if case .local(let target) = source { return target }
        return nil
    }

    var remoteTarget: RemoteEditorTarget? {
        if case .remote(let target, _) = source { return target }
        return nil
    }

    var fileSide: FileSide {
        localTarget != nil || (restoredRecord != nil && restoredRecord?.target.host == nil) ? .local : .remote
    }
    var locationLabel: String { restoredRecord?.location ?? remoteTarget?.host ?? FileSide.local.title }
    var path: String { restoredRecord?.target.path ?? localTarget?.url.path ?? remoteTarget?.path ?? "" }
    var name: String { restoredRecord?.name ?? localTarget?.url.lastPathComponent ?? remoteTarget?.name ?? "" }
    var paneID: UUID {
        switch source {
        case .restored(let record): record.paneID
        case .local(let target): target.paneID
        case .remote(let target, _): target.paneID
        }
    }
    var originTitle: String {
        switch source {
        case .restored(let record): record.originTitle
        case .local(let target): target.originTitle
        case .remote(let target, _): target.originTitle
        }
    }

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
    /// load / confirmed reload with no edits during the read). The text view
    /// uses it to replace `.string` and reset undo, rather than treating it as
    /// a keystroke echo.
    private(set) var documentRevision: UInt64 = 0
    /// Bumped on every accepted `updateText` so a read started earlier never
    /// overwrites keystrokes typed while it was in flight.
    @ObservationIgnored private var editRevision: UInt64 = 0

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

    private(set) var editorPosition = RemoteEditorPosition(line: 1, column: 1)
    @ObservationIgnored var selectedRange = NSRange(location: 0, length: 0)
    @ObservationIgnored weak var textView: NSTextView?

    private var localBaseline: LocalEditorFileVersion?
    private var localWritable = false
    @ObservationIgnored private let onLocalSave: @MainActor (URL) -> Void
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
    @ObservationIgnored private var unconfirmedLocalFile: LocalEditorFileVersion.Identity?
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var closeAfterSave = false

    convenience init(target: RemoteEditorTarget, transport: any RemoteEditorTransport,
                     originAlive: @escaping @MainActor () -> Bool,
                     onClose: @escaping (UUID) -> Void,
                     onStateChange: @escaping @MainActor () -> Void = {}) {
        self.init(source: .remote(target, transport), originAlive: originAlive,
                  onClose: onClose, onStateChange: onStateChange)
    }

    convenience init(localTarget: LocalEditorTarget,
                     originAlive: @escaping @MainActor () -> Bool,
                     onClose: @escaping (UUID) -> Void,
                     onLocalSave: @escaping @MainActor (URL) -> Void,
                     onStateChange: @escaping @MainActor () -> Void = {}) {
        self.init(source: .local(localTarget), originAlive: originAlive,
                  onClose: onClose, onLocalSave: onLocalSave, onStateChange: onStateChange)
    }

    convenience init(restored record: FileDraftRecord, decoded: String, encoding: RemoteTextEncoding,
                     onClose: @escaping (UUID) -> Void, onLocalSave: @escaping @MainActor (URL) -> Void,
                     onStateChange: @escaping @MainActor () -> Void) {
        self.init(source: .restored(record), originAlive: { false }, onClose: onClose,
                  onLocalSave: onLocalSave, onStateChange: onStateChange)
        self.text = decoded
        self.encoding = encoding
        self.currentByteCount = record.bytes.count
        self.baselineSHA256 = record.baselineSHA256
        self.baselineSize = record.baselineSize
        self.baselineModifiedUnix = record.baselineModifiedUnix
        self.recoveryAttempt = record.attemptedSHA256
        self.recoveryWritten = true
        self.loaded = true
        self.isDirty = true
        self.recoveryNotice = record.attemptedSHA256 == nil ? L("恢复的草稿以只读方式打开。核对原文件后可继续编辑。")
            : L("上次保存结果待确认。可只读核对原文件、复制草稿或另存为。")
    }

    private init(source: Source, originAlive: @escaping @MainActor () -> Bool,
                 onClose: @escaping (UUID) -> Void,
                 onLocalSave: @escaping @MainActor (URL) -> Void = { _ in },
                 onStateChange: @escaping @MainActor () -> Void) {
        if case .restored(let record) = source {
            id = record.id
            openedFromRecovery = true
        } else {
            id = UUID()
            openedFromRecovery = false
        }
        self.source = source
        self.onLocalSave = onLocalSave
        self.originAlive = originAlive
        self.onClose = onClose
        self.onStateChange = onStateChange
    }

    // MARK: Derived state

    var isSaving: Bool { savePhase == .saving }
    var isReadOnly: Bool { restoredRecord != nil || (fileSide == .local && !localWritable) }
    var isTextEditable: Bool { loaded && !diffPresented && !isReadOnly }
    var sourcePaneAlive: Bool { originAlive() }
    var instanceCurrent: Bool {
        guard case .remote(let target, let transport) = source else { return true }
        return transport.isInstanceCurrent(target.revision)
    }
    var routeCurrent: Bool {
        guard case .remote(let target, let transport) = source else { return true }
        return transport.isRouteCurrent(target.route)
    }

    private var hasEditingCapability: Bool {
        guard case .remote(_, let transport) = source else { return true }
        return transport.hasBoundRouteCapability()
    }

    private func readFile() async throws -> RemoteEditorReadPage {
        switch source {
        case .restored:
            throw FileDraftRecoveryError.unavailable
        case .local(let target):
            return try await LocalEditorFile.read(target.url)
        case .remote(let target, let transport):
            return try await transport.readFile(target)
        }
    }

    var canSave: Bool {
        loaded && isDirty && !loading && !isSaving && !checkingRead
            && savePhase != .unconfirmed && !closed
            && currentByteCount <= RemoteEditorLimits.maxBytes
            && !isReadOnly && hasEditingCapability && instanceCurrent && routeCurrent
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
        if let record = restoredRecord {
            return record.attemptedSHA256 == nil ? L("已恢复") : L("结果待确认")
        }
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
        guard !closed, restoredRecord == nil else { return }
        loadTask?.cancel()
        let gen = UUID()
        loadGeneration = gen
        let startedEditRevision = editRevision
        loading = true
        openFailure = nil
        if !loaded { text = "" }

        guard hasEditingCapability else {
            loading = false
            openFailure = .capabilityMissing
            statusMessage = L("当前 daemon 未声明 sftp.content.bound_route，无法安全绑定远程编辑与保存。已明确降级为只读预览和下载，未发送任何读写请求。")
            statusTone = .warning
            onStateChange()
            return
        }
        guard instanceCurrent else {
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
                let page = try await self.readFile()
                guard !self.closed, self.loadGeneration == gen else { return }
                self.applyReadPage(page, allowReplaceText: allowReplaceText,
                                   startedEditRevision: startedEditRevision)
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

    private func applyReadPage(_ page: RemoteEditorReadPage, allowReplaceText: Bool,
                               startedEditRevision: UInt64) {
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
            if editRevision != startedEditRevision {
                // Keystrokes typed while this read was in flight belong to the
                // draft, same rule as finishSave: re-baseline onto what was
                // just read, keep `text` (and its undo history) untouched.
                // documentRevision is deliberately not bumped so the view
                // does not replace `.string` and clear undo.
                baselineText = decoded
                encoding = decodedEncoding
                baselineSHA256 = page.sha256
                baselineSize = UInt64(page.bytes.count)
                baselineModifiedUnix = page.modifiedUnix
                captureLocalVersion(page)
                currentByteCount = Data(text.utf8).count + (encoding.hasBOM ? 3 : 0)
                isDirty = !text.utf8.elementsEqual(baselineText.utf8)
                savePhase = .idle
                remoteMissing = false
                closeConfirmationPending = false
                reloadConfirmationPending = false
                statusMessage = isDirty
                    ? L("已重新读取；读取期间的新编辑已保留，尚未保存")
                    : L("已重新读取，内容与版本基线一致")
                statusDetail = nil
                statusTone = isDirty ? .info : .neutral
                recoveryAttempt = nil
                checkpoint(durable: true)
                onStateChange()
                return
            }
            text = decoded
            selectedRange = NSRange(location: 0, length: 0)
            documentRevision &+= 1
            baselineText = decoded
            encoding = decodedEncoding
            baselineSHA256 = page.sha256
            baselineSize = UInt64(page.bytes.count)
            baselineModifiedUnix = page.modifiedUnix
            captureLocalVersion(page)
            currentByteCount = page.bytes.count
            isDirty = false
            savePhase = .idle
            remoteMissing = false
            closeConfirmationPending = false
            reloadConfirmationPending = false
            statusMessage = isReadOnly
                ? L("本机文件或所在目录没有写入权限，当前为只读。")
                : L("已加载完整原始字节并建立 SHA-256 版本基线")
            statusDetail = nil
            statusTone = .neutral
            recoveryAttempt = nil
            checkpoint(durable: true)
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
                statusMessage = fileSide == .local
                    ? L("本机当前内容不是可编辑的 UTF-8 纯文本，原草稿已保留。")
                    : L("远端当前内容不是可编辑的 UTF-8 纯文本，原草稿已保留，未做任何写入。")
                statusTone = .error
            }
        }
        onStateChange()
    }

    static func classifyOpenFailure(_ error: any Error) -> RemoteEditorOpenFailure {
        if let local = error as? LocalEditorFileError {
            switch local {
            case .missing: return .missing
            case .specialFile: return .specialFile
            case .noPermission: return .noPermission
            case .tooLarge: return .tooLarge
            default: return .failed
            }
        }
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
            return fileSide == .local
                ? L("文件超过 5 MiB 编辑上限，不能覆盖保存。")
                : L("文件超过 5 MiB 编辑上限，不能覆盖保存。可使用下载或只读信息核对。")
        case .binary:
            return L("文件包含 NUL 字节（二进制文件），不支持文本编辑，未展示或写入任何内容。")
        case .nonUTF8:
            return L("文件不是有效的 UTF-8 文本，本编辑器不做编码猜测，不能覆盖保存。")
        case .specialFile:
            return L("目标不是普通文件（符号链接或特殊文件），不支持编辑保存。")
        case .missing:
            return L("文件不存在（可能已被删除或移动），未创建新文件。")
        case .noPermission:
            return fileSide == .local
                ? L("没有读取本机文件的权限，未加载内容。")
                : L("没有读取该文件的权限（或审批被拒绝），未加载内容。")
        case .disconnected:
            return L("终端连接已断开或网络不可达，未能读取文件。")
        case .failed:
            return L("读取失败，未建立可覆盖的版本基线。")
        }
    }

    // MARK: Editing

    func updateText(_ newText: String) {
        guard loaded, !closed, !isReadOnly else { return }
        editRevision &+= 1
        if closeConfirmationPending { closeConfirmationPending = false }
        text = newText
        currentByteCount = Data(newText.utf8).count + (encoding.hasBOM ? 3 : 0)
        closeAfterSave = false
        isDirty = !newText.utf8.elementsEqual(baselineText.utf8)
        refreshUndoState()
        checkpoint()
    }

    func updateEditorPosition(_ position: RemoteEditorPosition) {
        if editorPosition != position { editorPosition = position }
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
        guard loaded, !loading, !closed, !isSaving else { return }
        if savePhase == .unconfirmed { reconcileReadOnly(); return }
        guard isDirty else { return }

        guard !isReadOnly else { return }
        // Explicit guards before touching the transport. The daemon still
        // validates expected_route twice and runs full preflight on its side.
        guard hasEditingCapability else {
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
            failWithoutSending(fileSide == .local
                ? L("草稿超过 5 MiB 编辑上限，未写入本机文件。草稿已保留。")
                : L("草稿超过 5 MiB 编辑上限，未发送写入。草稿已保留，可精简后重试或下载。"))
            return
        }
        if bytes.contains(0) {
            failWithoutSending(L("草稿包含 NUL 字节，不是纯文本，未发送写入。草稿已保留。"))
            return
        }

        let expected = baselineSHA256
        let digest = RemoteTextEncoding.sha256Hex(bytes)
        let previousAttempt = recoveryAttempt
        recoveryAttempt = digest
        if !checkpoint(durable: true) {
            recoveryAttempt = previousAttempt
            failWithoutSending(L("无法写入草稿恢复副本，本次保存尚未发出。"))
            return
        }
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
                if case .local(let target) = self.source, let version = self.localBaseline {
                    let page = try await LocalEditorFile.write(
                        target.url, bytes: bytes, expected: version, expectedSHA256: expected)
                    guard !self.closed, self.saveGeneration == gen else { return }
                    self.onLocalSave(target.directory)
                    self.finishSave(textSnapshot: textSnapshot, encoding: capturedEncoding, page: page)
                    return
                }
                guard case .remote(let target, let transport) = self.source else {
                    self.failWithoutSending(L("无法核对本机文件版本，草稿已保留。"))
                    return
                }
                let outcome = try await transport.writeFile(target, bytes: bytes, expectedSHA256: expected)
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
                    let back = try await self.readFile()
                    guard self.saveGeneration == gen, !self.closed else { return }
                    guard back.isComplete, back.sha256 == digest else {
                        self.closeAfterSave = false
                        self.savePhase = .conflict
                        self.statusMessage = L("保存后重读发现远端内容与本次写入不一致（可能被并发修改）。草稿已保留。")
                        self.statusDetail = L("本次写入 SHA-256：\(digest)；重读 SHA-256：\(back.sha256)")
                        self.statusTone = .warning
                        return
                    }
                    self.finishSave(textSnapshot: textSnapshot, encoding: capturedEncoding, page: back)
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
                if self.fileSide == .local {
                    self.handleLocalWriteError(error, textSnapshot: textSnapshot, bytes: bytes,
                                               encoding: capturedEncoding, digest: digest)
                    return
                }
                let kind = RemoteEditorErrorClassifier.classifyWriteError(error, cancelled: Task.isCancelled)
                switch kind {
                case .conflict(let detail):
                    self.recoveryAttempt = nil
                    self.savePhase = .conflict
                    self.statusMessage = L("远端文件已被其他修改改变，本次未覆盖。草稿已保留。")
                    self.statusDetail = detail
                    self.statusTone = .warning
                    self.unconfirmedText = nil
                case .missing(let detail):
                    self.recoveryAttempt = nil
                    self.savePhase = .conflict
                    self.remoteMissing = true
                    self.statusMessage = L("远端原文件已消失，未自动新建。草稿已保留。")
                    self.statusDetail = detail
                    self.statusTone = .error
                    self.unconfirmedText = nil
                case .refused(let detail):
                    self.recoveryAttempt = nil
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
            self.checkpoint(durable: true)
            self.onStateChange()
        }
    }

    private func captureLocalVersion(_ page: RemoteEditorReadPage) {
        localBaseline = page.localVersion
        localWritable = page.localWritable
    }

    private func finishSave(textSnapshot: String, encoding: RemoteTextEncoding,
                            page: RemoteEditorReadPage) {
        baselineText = textSnapshot
        baselineSHA256 = page.sha256
        baselineSize = UInt64(page.bytes.count)
        baselineModifiedUnix = page.modifiedUnix
        self.encoding = encoding
        captureLocalVersion(page)
        // Keystrokes typed during I/O remain part of the draft.
        isDirty = !text.utf8.elementsEqual(textSnapshot.utf8)
        savePhase = .idle
        remoteMissing = false
        unconfirmedText = nil
        unconfirmedSHA256 = nil
        unconfirmedBytes = nil
        unconfirmedEncoding = nil
        unconfirmedLocalFile = nil
        lastSavedAt = Date()
        recoveryAttempt = nil
        checkpoint(durable: true)
        statusMessage = isDirty
            ? L("上次提交已写入并核对一致；保存期间的新修改尚未保存")
            : L("已保存并核对一致")
        statusDetail = nil
        statusTone = .info
        if !isDirty {
            closeConfirmationPending = false
            if closeAfterSave && recoveryIssue == nil {
                closeAfterSave = false
                closeImmediately()
                return
            }
        }
        closeAfterSave = false
        refreshUndoState()
        onStateChange()
    }

    private func handleLocalWriteError(_ error: any Error, textSnapshot: String, bytes: Data,
                                       encoding: RemoteTextEncoding, digest: String) {
        statusDetail = error.localizedDescription
        switch error as? LocalEditorFileError {
        case .missing:
            recoveryAttempt = nil
            savePhase = .conflict
            statusMessage = L("本机原文件已消失，未自动新建。草稿已保留。")
            statusTone = .warning
        case .specialFile:
            recoveryAttempt = nil
            savePhase = .conflict
            statusMessage = L("本机目标已变为目录、符号链接或特殊文件。草稿已保留。")
            statusTone = .warning
        case .changed, .tooLarge:
            recoveryAttempt = nil
            savePhase = .conflict
            statusMessage = L("本机原文件或所在目录已被修改或替换。草稿已保留。")
            statusTone = .warning
        case .noPermission:
            recoveryAttempt = nil
            savePhase = .failed
            statusMessage = L("没有权限保存本机文件。草稿已保留。")
            statusTone = .error
        case .unconfirmed(_, let staged):
            unconfirmedLocalFile = staged
            enterUnconfirmed(textSnapshot: textSnapshot, bytes: bytes,
                             encoding: encoding, sha256: digest, detail: error.localizedDescription)
        default:
            recoveryAttempt = nil
            savePhase = .failed
            statusMessage = L("本机文件保存失败。草稿已保留。")
            statusTone = .error
        }
        checkpoint(durable: true)
        onStateChange()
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
        guard loaded, !closed, !isSaving, !checkingRead, restoredRecord == nil else { return }
        let gen = UUID()
        checkGeneration = gen
        checkingRead = true
        statusTone = .info
        statusMessage = fileSide == .local
            ? L("正在只读核对本机文件…") : L("正在只读核对远端内容（不写文件）…")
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
                let page = try await self.readFile()
                guard !self.closed, self.checkGeneration == gen else { return }
                self.checkingRead = false
                guard page.isComplete else {
                    self.statusMessage = L("远端当前无法完整读取（文件可能超过上限或被替换），草稿已保留，未重发写入。")
                    self.statusTone = .warning
                    self.onStateChange()
                    return
                }
                let sameLocalFile = self.fileSide == .remote || (
                    page.localVersion?.file == self.unconfirmedLocalFile
                    && page.localVersion?.directory == self.localBaseline?.directory)
                if sameLocalFile, let attemptedSHA,
                   page.sha256.caseInsensitiveCompare(attemptedSHA) == .orderedSame,
                   let attemptedText, let attemptedEncoding {
                    self.baselineText = attemptedText
                    self.baselineSHA256 = attemptedSHA
                    self.encoding = attemptedEncoding
                    self.baselineSize = UInt64(attemptedBytes?.count ?? 0)
                    self.baselineModifiedUnix = page.modifiedUnix
                    self.captureLocalVersion(page)
                    if let local = self.localTarget { self.onLocalSave(local.directory) }
                    self.isDirty = !self.text.utf8.elementsEqual(attemptedText.utf8)
                    self.savePhase = .idle
                    self.unconfirmedText = nil
                    self.unconfirmedSHA256 = nil
                    self.unconfirmedBytes = nil
                    self.unconfirmedEncoding = nil
                    self.unconfirmedLocalFile = nil
                    self.lastSavedAt = Date()
                    self.recoveryAttempt = nil
                    self.checkpoint(durable: true)
                    self.statusMessage = self.isDirty
                        ? L("只读核对确认：上次写入已落盘；之后的新修改尚未保存")
                        : (self.fileSide == .local
                           ? L("只读核对确认：草稿和本机文件一致")
                           : L("只读核对确认：上次写入已落盘，草稿与远端一致"))
                    self.statusDetail = nil
                    self.statusTone = .info
                } else if self.fileSide == .local {
                    self.statusMessage = L("本机文件内容与上次提交不一致。草稿已保留。")
                    self.statusDetail = nil
                    self.statusTone = .warning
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
                self.statusMessage = self.fileSide == .local
                    ? L("本机文件只读核对失败，保持结果待确认。草稿已保留。")
                    : L("只读核对失败（连接不可用），保持结果待确认，未重发写入。草稿已保留。")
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
        guard loaded, !isSaving, !closed, restoredRecord == nil else { return }
        diffTask?.cancel()
        let gen = UUID()
        diffGeneration = gen
        diffPresented = true
        diffLoading = true
        diffError = nil
        diffRemoteText = nil
        diffRemotePage = nil
        diffRemoteEncoding = nil
        diffSummary = nil

        diffTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let page = try await self.readFile()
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
                    self.diffError = self.fileSide == .local
                        ? L("本机当前内容无法逐行对比。")
                        : L("远端当前内容已是二进制、非 UTF-8 或超限，无法逐行文本对比。可下载核对或重新加载。")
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
    var canAdoptDiffBaseline: Bool {
        guard !diffLoading, diffError == nil, diffRemoteText != nil, !isSaving else { return false }
        guard fileSide == .local else { return true }
        guard let version = diffRemotePage?.localVersion, let localBaseline else { return false }
        return version.file == localBaseline.file && version.directory == localBaseline.directory
            && diffRemotePage?.localWritable == true
    }

    func adoptRemoteBaselineKeepingDraft() {
        guard canAdoptDiffBaseline, let remoteText = diffRemoteText, let page = diffRemotePage,
              let enc = diffRemoteEncoding, !isSaving, loaded else { return }
        checkGeneration = UUID()
        checkingRead = false
        checkTask?.cancel()
        baselineText = remoteText
        baselineSHA256 = page.sha256
        baselineSize = UInt64(page.bytes.count)
        baselineModifiedUnix = page.modifiedUnix
        captureLocalVersion(page)
        encoding = enc
        currentByteCount = text.utf8.count + (enc.hasBOM ? 3 : 0)
        isDirty = !text.utf8.elementsEqual(remoteText.utf8)
        savePhase = .idle
        remoteMissing = false
        diffPresented = false
        unconfirmedText = nil
        unconfirmedSHA256 = nil
        unconfirmedBytes = nil
        unconfirmedEncoding = nil
        unconfirmedLocalFile = nil
        statusMessage = fileSide == .local
            ? L("已采用刚读取的本机文件版本，草稿原样保留。按 ⌘S 保存。")
            : L("已采用刚读取的远端版本为新基线，本地草稿原样保留。需要保存时请手动确认 ⌘S。")
        statusDetail = nil
        statusTone = .info
        checkpoint(durable: true)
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
        if !needsRecoveryDecision && !isSaving {
            guard discardRecovery() else { return false }
            closeImmediately()
            return true
        }
        closeConfirmationMessage = isSaving
            ? (fileSide == .local
               ? L("正在保存本机文件。关闭草稿后写入仍可能完成。确定放弃草稿并关闭？")
               : L("正在保存到远端。立即关闭草稿不会撤回已发出的写入，远端可能稍后完成写入。确定放弃草稿并关闭？"))
            : (canKeepForLater ? L("此草稿尚未保存到原文件。可以保留草稿供稍后恢复，或明确放弃。")
               : L("当前草稿有未保存的修改，关闭后将丢失。确定放弃草稿并关闭？"))
        closeConfirmationPending = true
        reloadConfirmationPending = false
        return false
    }

    func cancelClose() {
        closeConfirmationPending = false
    }

    func confirmDiscardAndClose() {
        guard discardRecovery() else { return }
        closeImmediately()
    }

    func keepAndClose() {
        guard checkpoint(durable: true, list: true) else { return }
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

    // MARK: File draft recovery

    func attachRecovery(_ recovery: FileDraftRecovery?) { self.recovery = recovery }

    private var remoteCanonicalPath: String? {
        guard case .remote(_, let transport) = source else { return nil }
        return transport.canonicalPath
    }

    private func recoveryRecord() -> FileDraftRecord? {
        if let restoredRecord { return restoredRecord }
        guard loaded, needsRecoveryDecision else { return nil }
        let target: FileDraftRecord.Target
        if let localTarget, let localBaseline {
            target = .local(path: localTarget.url.path, version: localBaseline)
        } else if let remoteTarget {
            target = .remote(path: remoteTarget.path, host: remoteTarget.host, revision: remoteTarget.revision,
                             instanceID: remoteTarget.daemonInstanceID,
                             routeSHA256: FileDraftRecord.routeSHA256(remoteTarget.route))
        } else { return nil }
        return FileDraftRecord(id: id, target: target, paneID: paneID, originTitle: originTitle,
                               baselineSHA256: baselineSHA256, baselineSize: baselineSize,
                               baselineModifiedUnix: baselineModifiedUnix, attemptedSHA256: recoveryAttempt,
                               bytes: encoding.encode(text), updatedAt: Date(),
                               remoteServiceBinding: remoteTarget?.serviceBinding,
                               remoteCanonicalPath: remoteCanonicalPath)
    }

    var hasRetainableExitDraft: Bool {
        guard recovery?.hasStorage == true, recoveryIssue == nil,
              let record = recoveryRecord() else { return false }
        return (try? record.validated()) != nil
    }

    @discardableResult
    func checkpoint(durable: Bool = false, list: Bool = false) -> Bool {
        guard let recovery else { return true }
        let token = UUID()
        checkpointGeneration = token
        guard let record = recoveryRecord() else { return discardRecovery() }
        // Reject an oversized draft before retaining it on the writer queue.
        guard record.bytes.count <= RemoteEditorLimits.maxBytes else {
            recoveryIssue = FileDraftRecoveryError.tooLarge.localizedDescription
            return false
        }
        recoveryWritten = true
        if durable {
            recoveryIssue = recovery.keep(record, list: list)
            return recoveryIssue == nil
        }
        recovery.checkpoint(record) { [weak self] issue in
            Task { @MainActor [weak self] in
                guard let self, self.checkpointGeneration == token else { return }
                self.recoveryIssue = issue
            }
        }
        return true
    }

    @discardableResult
    func discardRecovery() -> Bool {
        checkpointGeneration = UUID()
        guard let recovery, recoveryWritten else {
            recoveryIssue = nil
            return true
        }
        recoveryIssue = recovery.remove(id)
        if recoveryIssue == nil { recoveryWritten = false }
        return recoveryIssue == nil
    }

    func verifyRestoredFile(_ read: @MainActor (FileDraftRecord) async throws -> (Source, RemoteEditorReadPage)) async {
        guard let record = restoredRecord, !recoveryChecking, !closed else { return }
        recoveryChecking = true
        defer { recoveryChecking = false }
        do {
            let (source, page) = try await read(record)
            guard !closed else { return }
            if let attempted = record.attemptedSHA256 {
                recoveryNotice = page.isComplete && page.sha256 == attempted
                    ? L("原文件当前内容与上次提交相同。恢复的草稿仍为只读。")
                    : L("原文件当前内容与上次提交不一致。恢复的草稿仍为只读。")
                return
            }
            guard record.matches(page), case .success(let baseline) = RemoteTextEncoding.decode(page.bytes) else {
                recoveryNotice = L("原文件已变化。可以复制草稿或另存为新文件。")
                return
            }
            if record.target.host == nil, !page.localWritable {
                recoveryNotice = L("原文件是只读的。可以复制草稿或另存为新文件。")
                return
            }
            self.source = source
            baselineText = baseline.0
            captureLocalVersion(page)
            recoveryNotice = L("已核对原文件。按 ⌘S 可保存草稿。")
            isDirty = !text.utf8.elementsEqual(baselineText.utf8)
            checkpoint(durable: true)
        } catch let failure as FileDraftVerificationError {
            recoveryNotice = failure.localizedDescription
        } catch {
            recoveryNotice = L("无法只读核对原文件。已保留恢复的草稿。")
        }
    }

    func saveRecoveredCopy(to url: URL) async {
        guard let record = restoredRecord, !recoveryChecking, !closed else { return }
        recoveryChecking = true
        defer { recoveryChecking = false }
        do {
            try await LocalEditorFile.saveRecoveryCopy(record, to: url)
            guard !closed else { return }
            recoveryNotice = L("已另存草稿。")
            if discardRecovery() { closeImmediately() }
        } catch {
            guard !closed else { return }
            recoveryNotice = L("无法另存草稿。请选择一条尚不存在的本机路径。")
        }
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

/// Workspace-owned registry of file editor drafts. Lives outside any view's
/// `@State`, so hiding the main window, collapsing the file panel, switching
/// tabs/panes and even closing a source pane never lose an in-memory draft.
@MainActor
@Observable
final class RemoteEditorStore {
    private(set) var drafts: [UUID: RemoteDraftModel] = [:]
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private var browserDrafts = Set<UUID>()
    var activeDraftID: UUID?
    private(set) var isShuttingDown = false

    @ObservationIgnored private weak var workspace: Workspace?
    private(set) var recovery: FileDraftRecovery?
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
        return layout.visible(.files)
            && (draft.openedFromRecovery || draft.fileSide == .local || workspace.supportsTerminalFiles) ? draft : nil
    }

    /// Dirty drafts not currently in flight; `savingDraftCount` holds the in-flight
    /// ones so close/quit messaging never counts the same draft twice.
    var dirtyDraftCount: Int { drafts.values.filter { $0.needsRecoveryDecision && !$0.isSaving }.count }
    var savingDraftCount: Int { drafts.values.filter(\.isSaving).count }
    var unconfirmedDraftCount: Int { drafts.values.filter { $0.savePhase == .unconfirmed }.count }

    func attach(_ workspace: Workspace) {
        self.workspace = workspace
    }

    /// Whether the "编辑" entry can open a real remote editor for this row.
    /// Without the bound-route capability it returns false so callers can still
    /// show an explicit downgrade reason (or open the model to display it).
    func supportsBoundEditing(_ workspace: Workspace) -> Bool {
        if workspace.remoteServiceName != nil { return workspace.supportsShared("sftp.terminal.editor") }
        return workspace.supportsShared("sftp.content") && workspace.supportsShared("sftp.content.bound_route")
    }

    @discardableResult
    func openEditor(session: TerminalSession, directory: String, entry: FileEntry) -> RemoteDraftModel? {
        guard !isShuttingDown, entry.kind == .regular, let workspace else { return nil }
        let path = FilePath.join(directory, entry.name)
        guard path.hasPrefix("/"), FilePath.shellQuoted(path) != nil else { return nil }
        // Re-clicking Edit on the same pane's same file focuses the existing draft.
        // A different pane editing the same path gets its own draft (CAS decides).
        if let existing = drafts.values.first(where: {
            $0.remoteTarget?.paneID == session.id && $0.remoteTarget?.path == path
                && $0.remoteTarget?.revision == workspace.hostRevision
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
            name: entry.name, revision: revision, route: route,
            daemonInstanceID: workspace.daemonHealth?.instanceId,
            serviceBinding: workspace.remoteFileServiceBinding)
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

    @discardableResult
    func openLocalEditor(session: TerminalSession, directory: String, entry: FileEntry) -> RemoteDraftModel? {
        guard !isShuttingDown, let workspace, entry.kind == .regular,
              directory.hasPrefix("/"), FilePath.validName(entry.name) else { return nil }
        let url = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(entry.name)
        if let existing = drafts.values.first(where: {
            $0.localTarget?.url.path.utf8.elementsEqual(url.path.utf8) == true
        }) {
            activeDraftID = existing.id
            reveal(draftID: existing.id)
            return existing
        }

        let target = LocalEditorTarget(paneID: session.id, originTitle: session.title, url: url)
        let model = RemoteDraftModel(
            localTarget: target,
            originAlive: { [weak workspace, weak session] in
                guard let workspace, let session else { return false }
                return workspace.tabs.containing(session) != nil
            },
            onClose: { [weak self] closedID in self?.removeDraft(closedID) },
            onLocalSave: { [weak self] directory in self?.refreshLocalDirectories(directory) },
            onStateChange: { [weak self] in self?.notifyChanged() })
        return register(model)
    }

    func openBrowserDraft(local target: LocalEditorTarget, originAlive: @escaping @MainActor () -> Bool,
                          refresh: @escaping @MainActor (URL) -> Void) -> RemoteDraftModel? {
        guard !isShuttingDown else { return nil }
        let draft = RemoteDraftModel(localTarget: target, originAlive: originAlive,
            onClose: { [weak self] id in self?.removeDraft(id) },
            onLocalSave: { [weak self] directory in
                self?.refreshLocalDirectories(directory)
                refresh(directory)
            }, onStateChange: { [weak self] in self?.notifyChanged() })
        return register(draft, inBrowser: true)
    }

    func openBrowserDraft(remote target: RemoteEditorTarget, originAlive: @escaping @MainActor () -> Bool)
        -> RemoteDraftModel? {
        guard !isShuttingDown, let workspace else { return nil }
        let transport = transportFactory?() ?? WorkspaceRemoteEditorTransport(workspace: workspace,
                                                                                browserIsCurrent: originAlive)
        let draft = RemoteDraftModel(target: target, transport: transport, originAlive: originAlive,
            onClose: { [weak self] id in self?.removeDraft(id) },
            onStateChange: { [weak self] in self?.notifyChanged() })
        return register(draft, inBrowser: true)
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
        return register(model)
    }

    private func register(_ model: RemoteDraftModel, readTarget: Bool = true, inBrowser: Bool = false)
        -> RemoteDraftModel {
        model.attachRecovery(recovery)
        drafts[model.id] = model
        order.append(model.id)
        if inBrowser { browserDrafts.insert(model.id) }
        else { activeDraftID = model.id }
        if readTarget { model.startLoad() }
        notifyChanged()
        return model
    }

    private func removeDraft(_ id: UUID) {
        guard drafts.removeValue(forKey: id) != nil else { return }
        order.removeAll { $0 == id }
        if browserDrafts.remove(id) != nil { workspace?.fileBrowser.editorDidClose(id) }
        if activeDraftID == id {
            activeDraftID = order.last { !browserDrafts.contains($0) }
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
        guard let workspace, let draft = drafts[draftID] else { return }
        if browserDrafts.contains(draftID) {
            workspace.fileBrowser.revealEditor(draft, workspace: workspace)
            return
        }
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

    func configureRecovery(directory: URL?) {
        inheritRecovery(FileDraftRecovery(profile: directory))
    }

    func inheritRecovery(_ recovery: FileDraftRecovery?) {
        guard self.recovery == nil else { return }
        self.recovery = recovery
        for draft in drafts.values {
            draft.attachRecovery(recovery)
            draft.checkpoint()
        }
    }

    var restorableRecords: [FileDraftRecord] {
        recovery?.records.filter { drafts[$0.id] == nil } ?? []
    }

    func openRecoveryList() { recovery?.presented = true }

    func restore(_ record: FileDraftRecord) {
        guard !isShuttingDown, recovery?.records.contains(where: { $0.id == record.id }) == true else { return }
        if drafts[record.id] == nil {
            guard case .success(let (text, encoding)) = RemoteTextEncoding.decode(record.bytes) else { return }
            let model = RemoteDraftModel(
                restored: record, decoded: text, encoding: encoding,
                onClose: { [weak self] id in self?.removeDraft(id) },
                onLocalSave: { [weak self] directory in self?.refreshLocalDirectories(directory) },
                onStateChange: { [weak self] in self?.notifyChanged() })
            _ = register(model, readTarget: false)
        }
        recovery?.presented = false
        reveal(draftID: record.id)
    }

    private func refreshLocalDirectories(_ directory: URL) {
        guard let workspace else { return }
        for session in workspace.tabs.sessions where session.files.local.isSettled(at: directory.path) {
            session.files.navigate(.local, directory.path)
        }
    }

    func verifyRestored(_ draft: RemoteDraftModel) async {
        await draft.verifyRestoredFile { record in
            switch record.target {
            case .local(let path, _):
                let url = URL(fileURLWithPath: path)
                let target = LocalEditorTarget(paneID: record.paneID, originTitle: record.originTitle, url: url)
                return (.local(target), try await LocalEditorFile.read(url))
            case .remote(let path, let host, _, let instanceID, let expectedRoute):
                guard let workspace, workspace.available else { throw FileDraftVerificationError.offline }
                guard supportsBoundEditing(workspace) else { throw FileDraftVerificationError.unsupported }
                guard let revision = workspace.hostRevision, let instanceID,
                      let health = workspace.daemonHealth, health.instanceId == instanceID,
                      record.remoteServiceBinding == workspace.remoteFileServiceBinding,
                      let route = workspace.sharedHostRoute(host),
                      FileDraftRecord.routeSHA256(route) == expectedRoute else {
                    throw FileDraftVerificationError.routeChanged
                }
                let session: TerminalSession?
                if record.remoteServiceBinding != nil {
                    guard record.remoteCanonicalPath != nil,
                          let attached = workspace.tabs.live.first(where: { $0.host == host && $0.canUseFiles })
                    else { throw FileDraftVerificationError.routeChanged }
                    session = attached
                } else {
                    guard recovery?.matchesProfile(health.configDir) == true else {
                        throw FileDraftVerificationError.routeChanged
                    }
                    session = nil
                }
                let target = RemoteEditorTarget(
                    paneID: session?.id ?? record.paneID, attachmentID: session?.files.sessionID,
                    originTitle: record.originTitle, host: host, path: path, name: record.name,
                    revision: revision, route: route, daemonInstanceID: instanceID,
                    serviceBinding: record.remoteServiceBinding, expectedCanonicalPath: record.remoteCanonicalPath)
                let transport = transportFactory?() ?? WorkspaceRemoteEditorTransport(workspace: workspace)
                guard transport.hasBoundRouteCapability(), transport.isInstanceCurrent(revision),
                      transport.isRouteCurrent(route) else { throw FileDraftVerificationError.routeChanged }
                let page = try await transport.readFile(target)
                guard workspace.daemonHealth?.instanceId == instanceID,
                      transport.isInstanceCurrent(revision), transport.isRouteCurrent(route) else {
                    throw FileDraftVerificationError.routeChanged
                }
                return (.remote(target, transport), page)
            }
        }
    }

    func prepareFileDraftExit(keep: Bool) -> Bool {
        var accepted = true
        for model in drafts.values where model.needsRecoveryDecision || model.isSaving {
            let done = keep ? model.checkpoint(durable: true) : model.discardRecovery()
            accepted = done && accepted
        }
        return accepted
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
